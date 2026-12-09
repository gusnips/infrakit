#!/usr/bin/env bash
# Reads only: receipt objects, pgBackRest info and object listings. It never writes to the bucket.
# Values are loaded from private configuration; validation chains fail closed.
# shellcheck disable=SC2015
set +x +v
set -euo pipefail
umask 077
export LC_ALL=C
INFRA_JOBS=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
source "$INFRA_JOBS/lib.sh"
if [[ ${1:-} == --help ]]; then
    printf 'Usage: bash pgbackrest-receipts.sh <private-check-file>\nMails when a verify or restore drill receipt is missing or failed, or when backups,\narchived WAL or logical dumps are older than their limits. Reads only. See docs/pgbackrest-verify.md.\n'
    exit 0
fi
[[ $# == 1 ]] || { infra_error 'Pass one private check file. Run with --help for usage.'; exit 2; }
infra_runtime
infra_require rclone jq flock
unset STATE_DIR ALERT_CONFIG S3_ENV REMOTE_LOCAL_DIR RECEIPTS_SINCE DB_CONTAINER LOGICAL_PREFIX
CHECK_LABEL=$(hostname) RECEIPT_PREFIX=verify-receipts VERIFY_MAX_DAYS=8 DRILL_MAX_DAYS=40
STANZA='' REPO=1 REPO_PREFIX='' BACKUP_MAX_HOURS=26 WAL_MAX_MINUTES=60 LOGICAL_MAX_HOURS=26
infra_source "$1"
[[ -n ${STATE_DIR:-} && -n ${ALERT_CONFIG:-} ]] || { infra_error 'Set STATE_DIR and ALERT_CONFIG. A check that cannot mail is not a check.'; exit 1; }
[[ -n ${S3_ENV:-}${REMOTE_LOCAL_DIR:-} ]] || { infra_error 'Set S3_ENV to the private bucket file. REMOTE_LOCAL_DIR is only for local checks.'; exit 1; }
infra_single_line "$CHECK_LABEL" || { infra_error 'CHECK_LABEL must be one line.'; exit 1; }
for field in VERIFY_MAX_DAYS DRILL_MAX_DAYS BACKUP_MAX_HOURS WAL_MAX_MINUTES LOGICAL_MAX_HOURS REPO; do
    infra_uint "${!field}" || { infra_error "$field must be a positive whole number."; exit 1; }
done
infra_prefix "$RECEIPT_PREFIX" && { [[ -z ${LOGICAL_PREFIX:-} ]] || infra_prefix "$LOGICAL_PREFIX"; } || {
    infra_error 'RECEIPT_PREFIX and LOGICAL_PREFIX must be clean bucket prefixes.'; exit 1;
}
[[ -z ${RECEIPTS_SINCE:-} ]] || date -u -d "$RECEIPTS_SINCE" +%s >/dev/null 2>&1 || { infra_error 'RECEIPTS_SINCE must be a date such as 2026-12-14.'; exit 1; }
if [[ -n ${DB_CONTAINER:-} ]]; then
    infra_require docker
    infra_name "$DB_CONTAINER" && infra_name "$STANZA" && { [[ -z $REPO_PREFIX ]] || infra_prefix "$REPO_PREFIX"; } || {
        infra_error 'Set DB_CONTAINER, STANZA and REPO_PREFIX (the repository path inside the bucket) to plain names.'; exit 1;
    }
fi
case $STATE_DIR in /root|/home|/var|/var/lib|/etc|/usr|/opt|/srv) infra_error 'STATE_DIR is a shared root. Choose a dedicated subdirectory.'; exit 1 ;; esac
infra_dir "$STATE_DIR"
infra_lock "$STATE_DIR/check.lock"
RUN=$(mktemp -d "$STATE_DIR/.check.XXXXXX")
trap 'rm -rf -- "$RUN"' EXIT
for field in ${!RCLONE_@}; do unset "$field"; done
export RCLONE_CONFIG=/dev/null
if [[ -n ${REMOTE_LOCAL_DIR:-} ]]; then
    infra_remote_config REMOTE remote local '' '' "$REMOTE_LOCAL_DIR"
else
    infra_remote_config REMOTE remote s3 '' "$S3_ENV"
fi
ROOT=$INFRA_REMOTE_ROOT
NOW=$(date +%s)
PROBLEMS=()
PASSED=()
problem() { PROBLEMS+=("$*"); }
newest_time() { # <path> [rclone filters]; newest upload time in Unix seconds, empty when there is none
    local newest
    rclone lsjson --files-only --use-server-modtime "${@:2}" "$ROOT/$1" >"$RUN/list.json" 2>"$RUN/list.err" || return 1
    newest=$(jq -r '[.[].ModTime] | sort | last // empty' "$RUN/list.json")
    [[ -z $newest ]] || date -u -d "$newest" +%s
}

check_receipts() { # <kind> <max days> <what to do on failure> <what to do when missing>
    local kind=$1 days=$2 failed=$3 missing=$4 name newest_failed=0 finished ok error
    local -a names=()
    mapfile -t names < <(jq -r --arg k "$kind" '.[].Name | select(test("^[0-9]{4}-[0-9]{2}-[0-9]{2}-" + $k + "\\.json$"))' "$RUN/receipts.json" | sort -r)
    for name in "${names[@]}"; do
        (( $(date -u -d "${name:0:10}" +%s) >= NOW - (days + 1) * 86400 )) || break
        rclone cat "$ROOT/$RECEIPT_PREFIX/$name" >"$RUN/receipt.json" 2>"$RUN/receipt.err" &&
            jq -e 'type == "object"' "$RUN/receipt.json" >/dev/null 2>&1 || { problem "The $kind receipt $name could not be read. Check bucket access, then run this check again."; return; }
        ok=$(jq -r '.ok == true' "$RUN/receipt.json")
        finished=$(jq -r '.finished // empty' "$RUN/receipt.json")
        error=$(jq -r '.error // "no error recorded"' "$RUN/receipt.json" | tr -d '\000-\037' | cut -c1-400)
        if [[ $name == "${names[0]}" && $ok != true ]]; then
            newest_failed=1
            problem "The newest $kind ($name) failed: $error. $failed"
        fi
        if [[ $ok == true && $finished =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] && (( $(date -u -d "$finished" +%s) >= NOW - days * 86400 )); then
            PASSED+=("$kind $name")
            return
        fi
    done
    if [[ ${#names[@]} == 0 && -n ${RECEIPTS_SINCE:-} ]] && (( NOW < $(date -u -d "$RECEIPTS_SINCE" +%s) + days * 86400 )); then
        PASSED+=("$kind not due until $days days after $RECEIPTS_SINCE")
        return
    fi
    (( ! newest_failed )) || return 0 # Already reported as failed.
    problem "No passing $kind receipt in the last $days days (newest: ${names[0]:-none}). $missing"
}

if rclone lsjson --files-only "$ROOT/$RECEIPT_PREFIX" >"$RUN/receipts.json" 2>"$RUN/receipts.err"; then
    check_receipts verify "$VERIFY_MAX_DAYS" \
        "Treat repository $REPO as unproven until a verify passes: force a new full backup (pgbackrest --stanza=${STANZA:-<stanza>} --repo=$REPO --type=full backup), then run the verify again." \
        'Check that the weekly schedule started an instance and read its console output, then run the verify by hand.'
    check_receipts drill "$DRILL_MAX_DAYS" \
        'Fix the step the error names, then run the drill again by hand.' \
        'Check that the monthly schedule started an instance and read its console output, then run the drill by hand.'
else
    problem "The receipts under $RECEIPT_PREFIX/ could not be listed. Check the bucket credentials in S3_ENV, then run this check again."
fi

if [[ -n ${DB_CONTAINER:-} ]]; then
    if docker exec -u postgres "$DB_CONTAINER" pgbackrest --stanza="$STANZA" --repo="$REPO" info --output=json >"$RUN/info.json" 2>"$RUN/info.err" &&
        jq -e 'type == "array"' "$RUN/info.json" >/dev/null 2>&1; then
        stop=$(jq -r --argjson r "$REPO" '[.[0].backup[]? | select(.error != true and .database["repo-key"] == $r) | .timestamp.stop] | max // empty' "$RUN/info.json")
        if [[ -z $stop ]]; then
            problem "Repository $REPO has no good backup. Read the backup job's log and run a full backup."
        elif (( NOW - stop > BACKUP_MAX_HOURS * 3600 )); then
            problem "The newest backup in repository $REPO finished $(( (NOW - stop) / 3600 )) hours ago (limit $BACKUP_MAX_HOURS). Read the backup job's log and run it again."
        else
            PASSED+=("backup $(( (NOW - stop) / 3600 ))h old")
        fi
        read -r archive_id archive_max < <(jq -r --argjson r "$REPO" '[.[0].archive[]? | select(.database["repo-key"] == $r)] | last | "\(.id) \(.max)"' "$RUN/info.json")
        if [[ ! $archive_id =~ ^[0-9]+-[0-9]+$ || ! $archive_max =~ ^[0-9A-F]{24}$ ]]; then
            problem "Repository $REPO lists no archived WAL. Check archive_command and pg_stat_archiver in the database."
        elif ! wal=$(newest_time "${REPO_PREFIX:+$REPO_PREFIX/}archive/$STANZA/$archive_id/${archive_max:0:16}" --include "$archive_max*"); then
            problem "The newest archived WAL could not be listed. Check the bucket credentials and REPO_PREFIX, then run this check again."
        elif [[ -z $wal ]]; then
            problem "The newest archived WAL $archive_max is not in the bucket. Check REPO_PREFIX and the repository path."
        elif (( NOW - wal > WAL_MAX_MINUTES * 60 )); then
            problem "The newest archived WAL in repository $REPO is $(( (NOW - wal) / 60 )) minutes old (limit $WAL_MAX_MINUTES). Check archive-push in the database log and pg_stat_archiver."
        else
            PASSED+=("WAL $(( (NOW - wal) / 60 ))m old")
        fi
    else
        problem "pgbackrest info for repository $REPO could not be read from $DB_CONTAINER. Check the container and run this check again."
    fi
fi

if [[ -n ${LOGICAL_PREFIX:-} ]]; then
    if ! logical=$(newest_time "$LOGICAL_PREFIX"); then
        problem "The logical dumps under $LOGICAL_PREFIX/ could not be listed. Check the bucket credentials, then run this check again."
    elif [[ -z $logical ]]; then
        problem "There is no logical dump under $LOGICAL_PREFIX/. Read the dump job's log and run it again."
    elif (( NOW - logical > LOGICAL_MAX_HOURS * 3600 )); then
        problem "The newest logical dump under $LOGICAL_PREFIX/ is $(( (NOW - logical) / 3600 )) hours old (limit $LOGICAL_MAX_HOURS). Read the dump job's log and run it again."
    else
        PASSED+=("logical dump $(( (NOW - logical) / 3600 ))h old")
    fi
fi

if (( ${#PROBLEMS[@]} == 0 )); then
    infra_log "Backup proof ok: $(IFS=,; printf '%s' "${PASSED[*]}" | sed 's/,/, /g')."
    exit 0
fi
body=$(printf '%s needs attention:\n\n' "$CHECK_LABEL"; printf -- '- %s\n' "${PROBLEMS[@]}"; printf '\nThis check runs every day and mails while a problem stays.\n')
infra_error "${#PROBLEMS[@]} backup proof problems. Sending mail."
infra_alert "$CHECK_LABEL: backup proof needs attention" "$body" || { infra_error 'The alert mail failed. Fix ALERT_CONFIG and run this check again.'; exit 1; }
exit 1
