#!/usr/bin/env bash
# One run on a throwaway Ubuntu 24.04 instance: verify or restore-drill an S3 pgBackRest repository,
# write a JSON receipt, power off. Standalone (no lib.sh) because it ships as user data.
set +x +v
set -euo pipefail
umask 077
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
RUN=/run/pgbackrest-verify
STEP=start ERROR='' DONE=0 STARTED=$(date +%s) DEADLINE=0 SLOW='Raise the time limit or use a faster instance type.'

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { ERROR=$*; exit 1; }
imds() {
    local token
    token=$(curl -fsS --max-time 5 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 300' http://169.254.169.254/latest/api/token)
    curl -fsS --max-time 5 -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/$1"
}
aws_curl() { # <service> <curl args...>; role keys go in a private curl config, never argv
    local role service=$1
    shift
    role=$(imds meta-data/iam/security-credentials/)
    imds "meta-data/iam/security-credentials/$role" | jq -er --arg s "aws:amz:$REGION:$service" \
        '"aws-sigv4 = \"\($s)\"\nuser = \"\(.AccessKeyId):\(.SecretAccessKey)\"\nheader = \"x-amz-security-token: \(.Token)\""' >"$RUN/aws.curl"
    curl -q -K "$RUN/aws.curl" -fsS --retry 3 --max-time 120 "$@"
}
fact() { jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$RUN/facts.json" >"$RUN/f" && mv "$RUN/f" "$RUN/facts.json"; }
factn() { jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "$RUN/facts.json" >"$RUN/f" && mv "$RUN/f" "$RUN/facts.json"; }
left() { echo $((DEADLINE - $(date +%s))); }
step() { # <name> <command...>: run under the deadline, output in a private log
    STEP=$1
    shift
    local rc=0
    (($(left) > 60)) || die "No time left for $STEP. $SLOW"
    log "Step $STEP."
    timeout -k 60 "$(left)" "$@" >>"$RUN/$STEP.log" 2>&1 || rc=$?
    tail -n 15 "$RUN/$STEP.log"
    ((rc == 0)) && return 0
    ((rc != 124)) || die "$STEP ran out of time. $SLOW"
    die "$STEP failed (exit $rc): $(grep -m1 -E 'ERROR|FATAL|rror' "$RUN/$STEP.log" | cut -c1-300)"
}

# pgBackRest verify exits 0 even with bad files: this reads its output and prints key=value lines.
verify_judge() {
    local warn
    warn=$(grep -E '(^| )P[0-9]+ +(WARN|ERROR):' "$1" | sed -E 's/^.*P[0-9]+ +//' | head -n 2 | tr '\n' ' ' || true)
    sed -E 's/^.*P[0-9]+ +(INFO|DETAIL): //; s/^ +//' "$1" | sort -u | awk -F', ' -v warn="$warn" '
    function val(f, x) { split(f, x, ": "); return x[2] }
    /^status: / { st = val($0) }
    /^archiveId: .*, total WAL checked: / { w += val($2); if (val($2) != val($3)) p = p "; " $1 " has " val($2) - val($3) " invalid WAL files" }
    /^archiveId: .*, wal start: / { r[$1]++; if (val($3) "" > nw "") nw = val($3) }
    /^backup: / && !/none found/ {
        b = substr($1, 9); s = val($2)
        if (s == "in-progress") next
        n++
        if (s != "valid") p = p "; backup " b " is " s
        else if (val($3) != val($4)) p = p "; backup " b " has " val($3) - val($4) " invalid files"
        k = b; sub(/.*_/, "", k); if (k > nk) { nk = k; nb = b }
    }
    /^(missing|checksum invalid|size invalid|other): / { for (i = 1; i <= NF; i++) if (val($i) + 0 > 0) p = p "; " $i }
    /no archives or backups exist/ { p = p "; the repository has no backups" }
    END {
        for (a in r) if (r[a] > 1) p = p "; " a " has " r[a] - 1 " WAL gaps"
        if (st != "ok") p = p "; verify status is " (st == "" ? "missing" : st)
        if (!n) p = p "; no backup was checked"
        if (!w) p = p "; no WAL was checked"
        if (warn != "") p = p "; " warn
        printf "problems=%s\nnewest_backup=%s\nbackups_checked=%d\nnewest_wal=%s\nwal_checked=%d\n", substr(p, 3), nb, n, nw, w
    }'
}
wal_next() { # <segment> <segments per log file>
    local tl=$((16#${1:0:8})) lg=$((16#${1:8:8})) sg=$((16#${1:16:8} + 1))
    ((sg < $2)) || { sg=0; lg=$((lg + 1)); }
    printf '%08X%08X%08X\n' "$tl" "$lg" "$sg"
}

finish() {
    local rc=$? ok=false key
    trap - EXIT
    set +e
    ((DONE)) && ok=true
    [[ $ok == true ]] || ERROR=${ERROR:-"$STEP failed with exit code $rc"}
    log "Result: ok=$ok${ERROR:+. $ERROR}"
    key="$RECEIPT_PREFIX/$(date -u -d "@$STARTED" +%F)-$MODE.json"
    if jq --argjson ok "$ok" --arg e "${ERROR:0:600}" --argjson d $(($(date +%s) - STARTED)) --arg f "$(date -u +%FT%TZ)" \
        '. + {ok: $ok, finished: $f, duration_s: $d} + (if $ok then {} else {error: $e} end)' "$RUN/facts.json" >"$RUN/receipt.json" &&
        aws_curl s3 -o /dev/null -X PUT -H 'Content-Type: application/json' --data-binary "@$RUN/receipt.json" \
            "https://$BUCKET.s3.$REGION.amazonaws.com/$key"; then
        log "Receipt written to $key."
    else
        log 'Receipt upload failed.'
    fi
    systemctl --no-block poweroff || poweroff -f
}

verify_mode() {
    local nic rx key value problems=''
    nic=$(ip -o route show default | awk '{print $5; exit}')
    rx=$(<"/sys/class/net/$nic/statistics/rx_bytes")
    step verify "${PGBR[@]}" --log-level-console=detail --output=text --verbose verify
    factn bytes_read $(($(<"/sys/class/net/$nic/statistics/rx_bytes") - rx))
    while IFS='=' read -r key value; do
        case $key in
            problems) problems=$value ;;
            backups_checked | wal_checked) factn "$key" "$value" ;;
            *) fact "$key" "$value" ;;
        esac
    done < <(verify_judge "$RUN/verify.log")
    [[ -z $problems ]] || die "Verify found problems: $problems"
}

drill_mode() {
    local disk uid gid label size start max target t0 per need avail wal reached state line name
    STEP=disk
    disk=$(lsblk -dpno NAME,MODEL | awk '/Instance Storage/ {print $1; exit}')
    [[ -n $disk ]] || die 'No local NVMe instance store found. Use an instance type with local NVMe disks.'
    mkfs.ext4 -q -F -m 0 -E nodiscard "$disk"
    mkdir -p /drill && mount -o noatime "$disk" /drill && mkdir -p /drill/wal /drill/run /drill/conf
    install -d -m 700 /drill/pgdata
    step image docker pull -q "$IMAGE"
    uid=$(docker run --rm --entrypoint id "$IMAGE" -u postgres)
    gid=$(docker run --rm --entrypoint id "$IMAGE" -g postgres)
    fact image "$IMAGE"

    STEP=plan
    target=$(((STARTED - TARGET_HOURS_BEFORE * 3600) / 60 * 60))
    "${PGBR[@]}" info --output=json >"$RUN/info.json"
    read -r label size start max < <(jq -r --argjson t "$target" '.[0] | ([.backup[] | select(.error != true and .timestamp.stop < $t)]
        | last) as $b | "\($b.label) \($b.info.size) \($b.archive.start) \(.archive | last | .max)"' "$RUN/info.json")
    [[ $label =~ ^[0-9]{8}-[0-9]{6}F && $start =~ ^[0-9A-F]{24}$ && $max =~ ^[0-9A-F]{24}$ ]] ||
        die 'No backup finished before the target.'
    target=$(date -u -d "@$target" '+%F %T+00')
    fact backup_label "$label"
    fact target "$target"
    factn restore_bytes "$size"
    # WAL estimate: 16 MiB segments.
    need=$((size + SPARE_GB * 1000000000 + ((16#${max:8:8} - 16#${start:8:8} + 9) * 256) * 16777216))
    avail=$(df -B1 --output=avail /drill | tail -n 1)
    ((avail >= need)) || die "Not enough disk: $avail bytes free, $need needed. Use a larger local disk."

    t0=$(date +%s)
    step restore "${PGBR[@]}" --pg1-path=/drill/pgdata --set="$label" --type=time --target="$target" \
        --target-action=pause --archive-mode=off --tablespace-map-all=/drill/tablespaces restore
    factn restore_seconds $(($(date +%s) - t0))
    chown -R "$uid:$gid" /drill/pgdata /drill/run /drill/conf
    [[ ! -d /drill/tablespaces ]] || chown -R "$uid:$gid" /drill/tablespaces
    step control docker run --rm --network none -v /drill:/drill --entrypoint pg_controldata "$IMAGE" /drill/pgdata
    per=$((4294967296 / $(awk -F': *' '/^Bytes per WAL segment/ {print $2}' "$RUN/control.log")))
    if awk -F': *' '/^Data page checksum version/ {exit !($2 > 0)}' "$RUN/control.log"; then fact data_checksums on; else fact data_checksums off; fi

    STEP=wal
    max=$("${PGBR[@]}" info --output=json | jq -r '.[0].archive | last | .max')
    wal=$start
    while [[ $wal != "$max" ]]; do printf '%s\n' "$wal"; wal=$(wal_next "$wal" "$per"); done >"$RUN/wal.list"
    printf '%s\n' "$max" >>"$RUN/wal.list"
    # archive-get needs the restored pg_control, so WAL comes only now.
    # shellcheck disable=SC2016
    step wal-get bash -c 'list=$1 jobs=$2; shift 2; xargs -P "$jobs" -I{} "$@" archive-get {} /drill/wal/{} <"$list" || true' \
        _ "$RUN/wal.list" "$PROCESS_MAX" "${PGBR[@]}" --pg1-path=/drill/pgdata --log-level-console=warn
    while read -r wal; do
        [[ -s /drill/wal/$wal ]] || "${PGBR[@]}" --pg1-path=/drill/pgdata --log-level-console=warn archive-get "$wal" "/drill/wal/$wal" ||
            die "WAL gap: segment $wal is missing between the backup start $start and the newest WAL $max."
    done <"$RUN/wal.list"
    factn wal_segments "$(wc -l <"$RUN/wal.list")"
    fact wal_last "$max"

    STEP=start
    printf '# Settings come from the command line.\n' >/drill/conf/postgresql.conf
    printf 'local all all trust\n' >/drill/conf/pg_hba.conf
    : >/drill/conf/pg_ident.conf
    chown "$uid:$gid" /drill/conf/*
    # Hot standby needs these at or above the primary's values in pg_control.
    local -a gucs=()
    for name in max_connections max_worker_processes max_wal_senders max_prepared_xacts:max_prepared_transactions \
        max_locks_per_xact:max_locks_per_transaction; do
        gucs+=(-c "${name#*:}=$((2 * $(awk -F': *' -v n="${name%%:*} setting" '$1 == n {print $2}' "$RUN/control.log")))")
    done
    docker run -d --name drill --network none --shm-size=2g --user "$uid:$gid" -v /drill:/drill --entrypoint postgres "$IMAGE" \
        -D /drill/pgdata -c config_file=/drill/conf/postgresql.conf -c hba_file=/drill/conf/pg_hba.conf \
        -c ident_file=/drill/conf/pg_ident.conf -c listen_addresses= -c unix_socket_directories=/drill/run -c ssl=off \
        -c huge_pages=off -c archive_mode=off -c hot_standby=on -c jit=off -c shared_preload_libraries= \
        -c session_preload_libraries= -c local_preload_libraries= -c logging_collector=off -c log_destination=stderr \
        -c log_min_messages=warning -c "shared_buffers=$(awk '/^MemTotal/ {printf "%dMB", $2 / 4096}' /proc/meminfo)" \
        -c 'restore_command=cp /drill/wal/%f %p' -c "recovery_target_time=$target" -c recovery_target_action=pause \
        "${gucs[@]}" >/dev/null

    STEP=replay
    t0=$(date +%s)
    while :; do
        [[ $(docker inspect -f '{{.State.Running}}' drill) == true ]] ||
            die "Postgres stopped during recovery: $(pglog)"
        state=$(sql postgres "select pg_get_wal_replay_pause_state() || '|' ||
            coalesce(extract(epoch from pg_last_xact_replay_timestamp())::bigint::text, '')" 2>/dev/null || true)
        [[ $state == paused\|* ]] && break
        (($(left) > 600)) || die "Replay did not reach the target in time. $SLOW"
        sleep 30
    done
    factn replay_seconds $(($(date +%s) - t0))
    reached=${state#paused|}
    line=$(docker logs drill 2>&1 | grep -m1 'recovery stopping before' | sed -E 's/^.*(recovery stopping)/\1/' || true)
    [[ -n $line && -n $reached ]] ||
        die "Replay paused without reaching the target: $(pglog)"
    fact reached "$(date -u -d "@$reached" '+%F %T+00')"
    fact stop_record "${line:0:200}"
    (($(date -u -d "$target" +%s) - reached <= 3600)) ||
        die 'The last replayed commit is over an hour before the target. Check WAL archiving then.'
    read_all
    fact checksums_note 'Checksums off: restore checks prove the bytes; the read proves tables open.'
}
pglog() { docker logs --tail 3 drill 2>&1 | tr '\n' ' ' | cut -c1-300; }
sql() { docker exec -e PGOPTIONS="$PGOPTS" drill psql -X -A -t -q -h /drill/run -U "$DB_USER" -d "$1" -c "$2"; }
read_one() { # <database> <statement>; prints name|rows, or ERR|name|message
    local out
    if out=$(sql "$1" "$2" 2>&1); then printf '%s\n' "$out"; else printf 'ERR|%s|%s\n' "$(cut -d"'" -f2 <<<"$2")" "$(tr '\n' ' ' <<<"$out" | cut -c1-150)"; fi
}
read_all() {
    local t0 db tables
    STEP='read'
    t0=$(date +%s)
    : >"$RUN/read.out"
    sql postgres 'select datname from pg_database where datallowconn and not datistemplate order by 1' >"$RUN/dbs"
    while read -r db; do
        sql "$db" "select format('select %L, count(*) from %I.%I', n.nspname || '.' || c.relname, n.nspname, c.relname)
            from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.relkind in ('r', 'm', 't')
            and c.relpersistence <> 'u' and (c.relkind <> 'm' or c.relispopulated) order by c.relpages desc" >"$RUN/read.sql"
        # shellcheck disable=SC2016
        timeout "$(left)" xargs -d '\n' -P "$READ_JOBS" -I{} bash -c 'read_one "$0" "$1"' "$db" {} <"$RUN/read.sql" >>"$RUN/read.out" || true
    done <"$RUN/dbs"
    (($(left) > 0)) || die "The full read ran out of time. $SLOW"
    tables=$(grep -vc '^ERR|' "$RUN/read.out" || true)
    factn read_seconds $(($(date +%s) - t0))
    factn tables_read "$tables"
    factn rows_total "$(awk -F'|' '$1 != "ERR" {s += $NF} END {printf "%d", s}' "$RUN/read.out")"
    factn read_errors "$(grep -c '^ERR|' "$RUN/read.out" || true)"
    ! grep -q '^ERR|' "$RUN/read.out" || die "Tables failed to read: $(grep '^ERR|' "$RUN/read.out" | head -n 3 | cut -d'|' -f2,3 | tr '\n' ' ')"
    ((tables > 0)) || die 'The full read found no tables.'
}

if [[ ${1:-} == --help ]]; then
    printf 'Usage: bash pgbackrest-verify.sh [config]\nSee docs/pgbackrest-verify.md.\n'
    exit 0
fi
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0 # Sourced by tests.

PROCESS_MAX=8 READ_JOBS=4 TARGET_HOURS_BEFORE=3 SPARE_GB=150 HARD_MINUTES=180 RECEIPT_PREFIX=verify-receipts
REPO_PATH=/pgbackrest CIPHER_TYPE=aes-256-cbc DB_USER=postgres IMAGE=''
# shellcheck disable=SC1090
source "${1:-/etc/pgbackrest-verify.conf}"
install -d -m 700 "$RUN"
printf '{}\n' >"$RUN/facts.json"
trap finish EXIT
trap 'ERROR="Stopped by a signal during $STEP."; exit 1' TERM INT HUP
[[ $MODE == verify || $MODE == drill ]] || die 'MODE must be verify or drill.'
[[ $BUCKET =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ && $REGION =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ && $STANZA =~ ^[A-Za-z0-9_.-]+$ ]] ||
    die 'Set BUCKET, REGION and STANZA in the config.'
[[ $CIPHER_PARAMETER =~ ^/[A-Za-z0-9_./-]+$ && $RECEIPT_PREFIX =~ ^[A-Za-z0-9_-]+$ && $REPO_PATH =~ ^/[A-Za-z0-9_./-]*$ ]] ||
    die 'Set CIPHER_PARAMETER, RECEIPT_PREFIX and REPO_PATH to plain paths.'
[[ $MODE == verify || $IMAGE =~ ^[a-z0-9./:@_-]+$ ]] || die 'Set IMAGE to the PostgreSQL image for the drill.'
printf '{"kind":"%s","started":"%s","stanza":"%s"}\n' "$MODE" "$(date -u -d "@$STARTED" +%FT%TZ)" "$STANZA" >"$RUN/facts.json"
DEADLINE=$((STARTED + (HARD_MINUTES - 12) * 60))
PGOPTS='-c enable_indexscan=off -c enable_indexonlyscan=off -c enable_bitmapscan=off -c statement_timeout=0'
export -f read_one sql
export PGOPTS DB_USER

STEP=install
packages=(jq)
[[ $MODE == verify ]] || packages+=(docker.io)
apt-get update -q >/dev/null
apt-get install -y -q "${packages[@]}" >/dev/null
fact instance "$(imds meta-data/instance-id) $(imds meta-data/instance-type)"
curl -fsS --retry 3 -o "$RUN/pgbackrest.deb" "$PGBACKREST_DEB_URL"
sha256sum -c --quiet <<<"$PGBACKREST_DEB_SHA256  $RUN/pgbackrest.deb" || die 'The pgBackRest package does not match its pinned SHA-256.'
apt-get install -y -q "$RUN/pgbackrest.deb" >/dev/null
fact pgbackrest "$(pgbackrest version | awk '{print $2}') ($(dpkg-query -W -f '${Version}' pgbackrest))"

STEP=passphrase
{
    printf '[global]\nrepo1-type=s3\nrepo1-path=%s\nrepo1-s3-bucket=%s\nrepo1-s3-endpoint=s3.%s.amazonaws.com\n' "$REPO_PATH" "$BUCKET" "$REGION"
    printf 'repo1-s3-region=%s\nrepo1-s3-key-type=auto\nrepo1-s3-uri-style=host\nrepo1-cipher-type=%s\n' "$REGION" "$CIPHER_TYPE"
    printf 'process-max=%s\nlog-level-console=info\nlog-level-stderr=off\nlog-level-file=off\nlock-path=%s/lock\n' "$PROCESS_MAX" "$RUN"
    aws_curl ssm -H 'X-Amz-Target: AmazonSSM.GetParameter' -H 'Content-Type: application/x-amz-json-1.1' \
        --data "{\"Name\":\"$CIPHER_PARAMETER\",\"WithDecryption\":true}" "https://ssm.$REGION.amazonaws.com/" |
        jq -er '.Parameter.Value | strings | select(length > 0) | "repo1-cipher-pass=" + rtrimstr("\n")'
} >"$RUN/pgbackrest.conf" || die 'Could not read the cipher passphrase. Check the parameter and the instance role.'
PGBR=(pgbackrest --config="$RUN/pgbackrest.conf" --stanza="$STANZA")

"${MODE}_mode"
DONE=1
