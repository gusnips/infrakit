# pgBackRest verify, restore drill and receipt check

Two jobs prove that a pgBackRest repository on S3 can be read back:

- `jobs/pgbackrest-verify.sh` runs once on a throwaway cloud instance in the bucket's region. It
  either verifies every backup and WAL file (`MODE=verify`) or restores the newest backup to a
  point in time and reads every table (`MODE=drill`). It writes one JSON receipt to the bucket and
  powers the instance off, pass or fail.
- `jobs/pgbackrest-receipts.sh` runs daily on the database host. It mails when a receipt is
  missing or failed, and when backups, archived WAL or logical dumps are older than their limits.

Reading from S3 inside the same region costs no transfer fee. Running the same verify on a host
outside the region downloads the whole repository each time.

## The instance runner

```sh
bash pgbackrest-verify.sh /etc/pgbackrest-verify.conf
```

It is meant to start from instance user data, with no SSH access, and it stands alone: it does not
read `lib.sh`, because user data carries one file. The script is under 16 KiB. With a cloud-config
wrapper the whole user data is larger, so gzip it; cloud-init unpacks gzip user data by itself.

It needs:

- Ubuntu 24.04 on arm64 or amd64, IMDSv2, and outbound HTTP and HTTPS for the package mirrors, the
  pinned pgBackRest package and the PostgreSQL image.
- An instance role that can list the bucket, read objects under the repository path, write
  objects under the receipt prefix and read the one SecureString parameter that holds the cipher
  passphrase. It needs no delete and no EC2 permission. With the AWS-managed `aws/ssm` key, no
  KMS permission is needed.
- For the drill, a local NVMe instance store larger than the restored database plus its WAL and
  `SPARE_GB`. The drill refuses to start without that room.

The config is Bash, written by cloud-init as a root-only file:

| Field                   | Default           | Meaning                                                             |
| ----------------------- | ----------------- | ------------------------------------------------------------------- |
| `MODE`                  | Required          | `verify` or `drill`.                                                |
| `STANZA`                | Required          | pgBackRest stanza name.                                             |
| `BUCKET` / `REGION`     | Required          | S3 bucket and its AWS region.                                       |
| `REPO_PATH`             | `/pgbackrest`     | The repository's `repo-path` inside the bucket.                     |
| `CIPHER_PARAMETER`      | Required          | SSM parameter name that holds the repository cipher passphrase.     |
| `CIPHER_TYPE`           | `aes-256-cbc`     | The repository's cipher type.                                       |
| `PGBACKREST_DEB_URL`    | Required          | URL of the pinned pgBackRest `.deb`, matching the writer's version. |
| `PGBACKREST_DEB_SHA256` | Required          | SHA-256 of that package. A mismatch stops the run.                  |
| `RECEIPT_PREFIX`        | `verify-receipts` | Bucket prefix for receipts.                                         |
| `PROCESS_MAX`           | `8`               | pgBackRest processes for verify, restore and WAL fetch.             |
| `HARD_MINUTES`          | `180`             | The power-off timer set in `bootcmd`. Steps stop 12 minutes before. |
| `IMAGE`                 | Drill only        | PostgreSQL image for the restored copy, pinned by digest.           |
| `DB_USER`               | `postgres`        | Superuser that reads every table in the copy.                       |
| `TARGET_HOURS_BEFORE`   | `3`               | The drill restores to this many hours before it started.            |
| `READ_JOBS`             | `4`               | Tables read at once.                                                |
| `SPARE_GB`              | `150`             | Free space the drill keeps beyond the data and its WAL.             |

The passphrase is read from SSM into a private file on the instance's `/run` memory disk. It never
enters a command line or the console output. pgBackRest prints it as `<redacted>`. Each step
writes a private log there and prints its last 15 lines to the console, without the drill's
`Mock authentication nonce` line from `pg_controldata`.

### A user data wrapper

Put the power-off first, before any download, so a stuck run still ends. `bootcmd` runs before
`sysinit.target`, and `systemd-run` waits for the timer to start, so both units must drop their
default dependencies or the boot hangs for good. `shutdown -h +180` does not work this early: the
system bus is not up yet, so it fails. If the timer cannot be set, the line powers off at once:

```yaml
#cloud-config
bootcmd:
  - [
      sh,
      -c,
      "systemd-run --unit=hard-poweroff -p DefaultDependencies=no --timer-property=DefaultDependencies=no --on-active=180min /usr/bin/systemctl poweroff --force || systemctl poweroff --force",
    ]
write_files:
  - path: /etc/pgbackrest-verify.conf
    permissions: "0600"
    content: |
      MODE=verify
      HARD_MINUTES=180
      STANZA=main
      ...
```

Then add the runner as a second `text/x-shellscript` part of a MIME multipart message, gzip it
and set it as the launch template's user data. Set the instance's shutdown behavior to
`terminate`, so power-off ends the instance and deletes its disks. Use no key pair and a security
group with no inbound rules.

### What verify checks

`pgbackrest verify` reads every file of every backup and every archived WAL file, checks its size
and checksum, and decrypts it. It exits 0 even when it finds bad files, so the runner reads its
output and fails on any of these:

- a status other than `ok`, or no status at all
- a backup that is not `valid`, or a file that is missing or has a wrong checksum or size
- a WAL file that does not verify, or a gap in an archive's WAL ranges
- a warning or error line, no backup checked or no WAL checked

The receipt names the newest backup and the newest WAL checked, the counts, and the bytes the
instance received.

### What the drill checks

1. Formats the local NVMe disk and picks the newest backup that finished before the target time,
   `TARGET_HOURS_BEFORE` hours before the run.
2. Restores it with `--type=time`, maps every tablespace under `/drill/tablespaces`, and turns off
   archiving in the copy.
3. Fetches every WAL segment from the backup's start to the newest archived one, in order of
   name. `archive-get` needs the restored `pg_control`, so this happens after the restore. A
   missing segment fails the drill as a WAL gap.
4. Starts PostgreSQL from `IMAGE` with `--network none`, no TCP listener, no preloaded libraries,
   `hot_standby=on`, `archive_mode=off`, `ssl=off` and `huge_pages=off`. The `max_*` settings
   are twice what `pg_control` records, because a hot standby refuses lower values.
5. Waits until replay pauses at the target. PostgreSQL logs `recovery stopping before` when it
   reaches the target. It stops just before the first commit after the target, so the last
   replayed commit is at or a little before it. The drill fails if that commit is more than an
   hour before the target.
6. Counts the rows of every table, materialized view and TOAST table in every database, with
   index scans off so every heap page is read. Only permanent tables count. Unlogged tables are
   skipped because a physical backup does not hold their data. Temporary tables are skipped
   because they belong to sessions that were open on the primary, and PostgreSQL refuses to read
   them during recovery.

The receipt records the backup label, the target, the time reached, how long each part took, the
number of tables and rows, and whether page checksums are on. Without page checksums, the restore's
per-file checksums prove the bytes and the full read proves every table opens. No row data leaves
the instance. The data lives only on the instance store, which is erased when the instance ends.

### Receipts

Each run writes `<RECEIPT_PREFIX>/<UTC start date>-<mode>.json`:

```json
{
  "kind": "verify",
  "ok": true,
  "started": "2026-12-14T03:01:12Z",
  "finished": "2026-12-14T04:20:05Z",
  "duration_s": 4733
}
```

A failed run has `"ok": false` and an `error` that names the step and what to do. A run that
cannot write its receipt leaves none, and the receipt check reports it missing.

## The receipt check

```sh
bash "$(npm root -g)/@gusnips/infra/jobs/pgbackrest-receipts.sh" /etc/infrakit/receipts.conf
```

It reads receipts and object listings with the bucket credentials in `S3_ENV`, the same private
file format the backup jobs use. With `DB_CONTAINER` set, it also runs
`pgbackrest info --output=json` inside that container, which reads only the repository's info
files and listings. It writes nothing to the bucket.

| Field               | Default           | Meaning                                                                  |
| ------------------- | ----------------- | ------------------------------------------------------------------------ |
| `STATE_DIR`         | Required          | Private directory for the lock and scratch files.                        |
| `ALERT_CONFIG`      | Required          | Shared SMTP config for the alert mail.                                   |
| `S3_ENV`            | Required          | Private bucket file, read only.                                          |
| `CHECK_LABEL`       | Hostname          | Name in the mail subject.                                                |
| `RECEIPT_PREFIX`    | `verify-receipts` | Where the runner writes receipts.                                        |
| `VERIFY_MAX_DAYS`   | `8`               | Mail when no verify passed in this many days.                            |
| `DRILL_MAX_DAYS`    | `40`              | Mail when no drill passed in this many days.                             |
| `RECEIPTS_SINCE`    | Unset             | A kind with no receipt yet is not due until this date plus its limit.    |
| `DB_CONTAINER`      | Unset             | Database container that runs pgBackRest. Unset skips the freshness part. |
| `STANZA` / `REPO`   | None / `1`        | Stanza and repository number to read.                                    |
| `REPO_PREFIX`       | Empty             | The repository path inside the bucket, without slashes at either end.    |
| `BACKUP_MAX_HOURS`  | `26`              | Mail when the newest good backup finished longer ago.                    |
| `WAL_MAX_MINUTES`   | `60`              | Mail when the newest archived WAL object is older.                       |
| `LOGICAL_PREFIX`    | Unset             | Bucket prefix of daily logical dumps to watch.                           |
| `LOGICAL_MAX_HOURS` | `26`              | Mail when the newest object under it is older.                           |

The newest receipt of a kind failing always mails, even when an older one passed. Every problem
says what failed and what to do. For a failed verify that means: treat the repository as unproven,
force a new full backup and run the verify again. The check mails every day while a problem stays,
and exits 1. It sends nothing when all is well.

A cron line, after a run by hand passes:

```cron
20 7 * * * root flock -n /var/lock/pgbackrest-receipts.lock bash /opt/infrakit/jobs/pgbackrest-receipts.sh /etc/infrakit/receipts.conf >>/var/log/pgbackrest-receipts.log 2>&1
```

## Local checks

```sh
bash tests/pgbackrest-verify.test.sh
bash tests/pgbackrest-receipts.test.sh
```

The first sources the runner for its functions and feeds its verify reading planted faults: a WAL
gap, bad files, a missing status, a warning, an empty repository. It also checks WAL segment names
across log files, and that a step keeps the nonce in its log but off the console. The second runs
the receipt check against a local rclone remote, a fake Docker and a fake mail sender, with a
passing setup as the positive control. Neither installs anything, calls a cloud API or sends mail.
Neither proves a cloud run; the first scheduled run is that proof.
