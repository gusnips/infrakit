#!/usr/bin/env bash
# Local stand-ins only: a local rclone remote, a fake docker and a fake curl. No bucket is read
# and no mail is sent.
set -euo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK=$(mktemp -d "$ROOT/tests/.pgbackrest-receipts-test.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
mkdir -m 700 "$WORK/bin" "$WORK/remote" "$WORK/conf"
export TEST_WORK=$WORK
export PATH="$WORK/bin:$PATH"
fail() { printf 'pgbackrest-receipts check failed: %s\n' "$*" >&2; exit 1; }
contains() { grep -F -- "$2" "$1" >/dev/null || fail "Expected '$2' in ${1##*/}"; }
cat >"$WORK/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == exec && " $* " == *' info --output=json '* ]] || exit 90
cat "$TEST_WORK/info.json"
SH
cat >"$WORK/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 3 && $1 == -q && $2 == --config ]] || exit 90
upload=''
while IFS= read -r line; do
    case $line in 'upload-file = '*) upload=${line#*\"}; upload=${upload%\"} ;; esac
done <"$3"
cp -- "$upload" "$TEST_WORK/last-message"
SH
chmod 700 "$WORK/bin/docker" "$WORK/bin/curl"
printf "SMTP_HOST='smtp.example.com'\nSMTP_USER='test'\nSMTP_PASS='fixture-secret'\nSMTP_FROM='ops@example.com'\nSMTP_TO=('oncall@example.com')\n" >"$WORK/conf/alert.conf"
chmod 600 "$WORK/conf/alert.conf"
now=$(date -u +%s)
ago() { date -u -d "@$((now - $1))" +%FT%TZ; }
day() { date -u -d "@$((now - $1 * 86400))" +%F; }
receipt() { # <days ago> <kind> <ok> [error]
    mkdir -p "$WORK/remote/verify-receipts"
    printf '{"kind":"%s","ok":%s,"finished":"%s","error":"%s"}\n' "$2" "$3" "$(ago $(($1 * 86400 - 3600)))" "${4:-}" \
        >"$WORK/remote/verify-receipts/$(day "$1")-$2.json"
}
wal() { # <seconds ago>
    rm -rf "$WORK/remote/pgbackrest/archive"
    mkdir -p "$WORK/remote/pgbackrest/archive/demo/17-1/0000000100001B9E"
    touch -d "@$((now - $1))" "$WORK/remote/pgbackrest/archive/demo/17-1/0000000100001B9E/0000000100001B9E000000D2-0123456789abcdef0123456789abcdef01234567.gz"
}
info() { # <backup stop seconds ago>
    printf '[{"archive":[{"database":{"id":1,"repo-key":2},"id":"17-1","max":"0000000100001B9E000000D2"}],' >"$WORK/info.json"
    printf '"backup":[{"label":"x","error":false,"database":{"id":1,"repo-key":2},"timestamp":{"stop":%s}}]}]\n' "$((now - $1))" >>"$WORK/info.json"
}
mkdir -p "$WORK/remote/logical/daily"
touch -d "@$((now - 7200))" "$WORK/remote/logical/daily/today.dump"
{
    printf 'STATE_DIR=%q\nALERT_CONFIG=%q\nREMOTE_LOCAL_DIR=%q\n' "$WORK/state" "$WORK/conf/alert.conf" "$WORK/remote"
    printf "CHECK_LABEL='demo database'\nDB_CONTAINER=db\nSTANZA=demo\nREPO=2\nREPO_PREFIX=pgbackrest\nLOGICAL_PREFIX=logical/daily\n"
} >"$WORK/conf/check.conf"
chmod 600 "$WORK/conf/check.conf"
run() { # <pass|fail>
    local result=0
    rm -f "$WORK/last-message"
    bash "$ROOT/jobs/pgbackrest-receipts.sh" "$WORK/conf/check.conf" >"$WORK/stdout" 2>"$WORK/stderr" || result=$?
    if [[ $1 == pass ]]; then
        ((result == 0)) || { cat "$WORK/stderr" >&2; fail 'The check should pass.'; }
        [[ ! -e $WORK/last-message ]] || fail 'A passing check sent mail.'
    else
        ((result != 0)) || fail 'The check should fail.'
        [[ -e $WORK/last-message ]] || { cat "$WORK/stderr" >&2; fail 'A failing check sent no mail.'; }
    fi
}

receipt 2 verify true
receipt 9 verify true
receipt 20 drill true
info 7200
wal 300
run pass
contains "$WORK/stdout" 'Backup proof ok: verify'
contains "$WORK/stdout" 'drill'

receipt 1 verify false 'Verify found problems: backup x is invalid'
run fail
contains "$WORK/last-message" 'The newest verify'
contains "$WORK/last-message" 'backup x is invalid'
contains "$WORK/last-message" 'force a new full backup (pgbackrest --stanza=demo --repo=2 --type=full backup)'
contains "$WORK/last-message" 'Subject: demo database: backup proof needs attention'
rm "$WORK/remote/verify-receipts/$(day 1)-verify.json"

rm "$WORK/remote/verify-receipts/$(day 2)-verify.json"
run fail
contains "$WORK/last-message" 'No passing verify receipt in the last 8 days'
receipt 2 verify true

rm "$WORK/remote/verify-receipts/$(day 20)-drill.json"
run fail
contains "$WORK/last-message" 'No passing drill receipt in the last 40 days (newest: none)'
printf 'RECEIPTS_SINCE=%s\n' "$(day 3)" >>"$WORK/conf/check.conf"
run pass
contains "$WORK/stdout" 'drill not due'
receipt 20 drill true

wal 7200
run fail
contains "$WORK/last-message" 'minutes old (limit 60)'
wal 300

info $((30 * 3600))
run fail
contains "$WORK/last-message" 'finished 30 hours ago (limit 26)'
info 7200

touch -d "@$((now - 30 * 3600))" "$WORK/remote/logical/daily/today.dump"
run fail
contains "$WORK/last-message" 'is 30 hours old (limit 26)'
printf 'pgbackrest-receipts checks passed\n'
