#!/usr/bin/env bash
# Checks the instance runner's pass or fail reading of pgBackRest verify output and its WAL
# segment arithmetic. It sources the runner for its functions only: nothing is installed, no
# cloud call is made and nothing powers off.
set -euo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK=$(mktemp -d "$ROOT/tests/.pgbackrest-verify-test.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
fail() { printf 'pgbackrest-verify check failed: %s\n' "$*" >&2; exit 1; }
# shellcheck source=../jobs/pgbackrest-verify.sh
source "$ROOT/jobs/pgbackrest-verify.sh"
set +e +o pipefail
set -eu
field() { grep -m1 "^$2=" <<<"$1" | cut -d= -f2-; }
expect() { # <name> <log> <expected problems substring, or empty for a pass>
    local out problems
    out=$(verify_judge "$2")
    problems=$(field "$out" problems)
    if [[ -z $3 ]]; then
        [[ -z $problems ]] || fail "$1 should pass, got: $problems"
    else
        [[ $problems == *"$3"* ]] || fail "$1 should report '$3', got: ${problems:-a pass}"
    fi
    printf '%s\n' "$out"
}
# Shape of pgBackRest 2.54 console output: the result is logged at INFO with indented
# continuation lines, then printed again by --output=text.
result() { # <status> <archive line> <archive counters> <backup lines...>
    local status=$1 archive=$2 counters=$3 line
    shift 3
    printf '2026-12-14 04:10:00.000 P00   INFO: stanza: demo\n                                    status: %s\n' "$status"
    printf '                                      %s\n                                        %s\n' "$archive" "$counters"
    for line in "$@"; do printf '                                      %s\n' "$line"; done
    printf 'stanza: demo\nstatus: %s\n  %s\n    %s\n' "$status" "$archive" "$counters"
    for line in "$@"; do printf '  %s\n' "$line"; done
}
ZERO='missing: 0, checksum invalid: 0, size invalid: 0, other: 0'
FULL='backup: 20261206-131702F, status: valid, total files checked: 4657, total valid files: 4657'
INCR='backup: 20261206-131702F_20261209-131702I, status: valid, total files checked: 812, total valid files: 812'
{
    printf '2026-12-14 03:00:01.000 P00   INFO: verify command begin 2.54.0: --repo1-cipher-pass=<redacted> --stanza=demo --verbose\n'
    printf '2026-12-14 04:09:59.000 P00 DETAIL: archiveId: 17-1, wal start: 0000000100001B22000000AC, wal stop: 0000000100001B9E000000D2\n'
    result ok 'archiveId: 17-1, total WAL checked: 31574, total valid WAL: 31574' "$ZERO" "$FULL" "$ZERO" "$INCR" "$ZERO"
    printf '2026-12-14 04:10:00.100 P00   INFO: verify command end: completed successfully\n'
} >"$WORK/ok.log"
out=$(expect pass "$WORK/ok.log" '')
[[ $(field "$out" newest_backup) == 20261206-131702F_20261209-131702I ]] || fail 'Wrong newest backup.'
[[ $(field "$out" backups_checked) == 2 && $(field "$out" wal_checked) == 31574 ]] || fail 'Wrong counts.'
[[ $(field "$out" newest_wal) == 0000000100001B9E000000D2 ]] || fail 'Wrong newest WAL.'

# Positive controls: each planted fault must fail.
sed 's/wal stop: 0000000100001B9E000000D2/wal stop: 0000000100001B40000000FF/' "$WORK/ok.log" >"$WORK/gap.log"
printf '2026-12-14 04:09:59.000 P00 DETAIL: archiveId: 17-1, wal start: 0000000100001B4100000001, wal stop: 0000000100001B9E000000D2\n' >>"$WORK/gap.log"
expect gap "$WORK/gap.log" '17-1 has 1 WAL gaps' >/dev/null
{
    result error 'archiveId: 17-1, total WAL checked: 31574, total valid WAL: 31573' 'checksum invalid: 1' \
        'backup: 20261206-131702F, status: invalid, total files checked: 4657, total valid files: 4656' 'missing: 1'
} >"$WORK/bad.log"
out=$(expect bad "$WORK/bad.log" 'verify status is error')
for want in 'has 1 invalid WAL files' 'checksum invalid: 1' 'backup 20261206-131702F is invalid' 'missing: 1'; do
    [[ $(field "$out" problems) == *"$want"* ]] || fail "Bad output should report '$want'."
done
grep -v 'status: ok' "$WORK/ok.log" >"$WORK/nostatus.log"
expect 'missing status' "$WORK/nostatus.log" 'verify status is missing' >/dev/null
{
    cat "$WORK/ok.log"
    printf "2026-12-14 03:30:00.000 P02   WARN: file missing 'archive/demo/17-1/0000000100001B30/0000000100001B3000000001'\n"
} >"$WORK/warn.log"
expect warn "$WORK/warn.log" 'WARN: file missing' >/dev/null
printf 'stanza: demo\nstatus: ok\n    no archives or backups exist in the repo\n' >"$WORK/empty.log"
expect empty "$WORK/empty.log" 'no backup was checked' >/dev/null
: >"$WORK/blank.log"
expect blank "$WORK/blank.log" 'verify status is missing' >/dev/null

[[ $(wal_next 0000000100001B9E000000D2 256) == 0000000100001B9E000000D3 ]] || fail 'WAL step within a log file.'
[[ $(wal_next 0000000100001B9E000000FF 256) == 0000000100001B9F00000000 ]] || fail 'WAL step across log files.'
[[ $(wal_next 00000002000000000000003F 64) == 000000020000000100000000 ]] || fail 'WAL step with 64 MiB segments.'

# A step prints its log's tail, which reaches the EC2 console: pg_controldata's auth nonce must not.
RUN=$WORK DEADLINE=$(($(date +%s) + 600))
out=$(step control printf 'Mock authentication nonce:  %s\nBytes per WAL segment:  16777216\n' 5f3c)
[[ $out == *'Bytes per WAL segment'* && $out != *nonce* ]] || fail "A step printed the nonce or lost its tail: $out"
grep -q '^Mock authentication nonce: .*5f3c$' "$WORK/control.log" || fail 'A step dropped the nonce from its private log.'
printf 'pgbackrest-verify checks passed\n'
