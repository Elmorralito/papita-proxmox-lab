# CT-PG restore from base backup and WAL

Operator runbook for `CT 230` (`misc-core-postgres`). This is the P4 substitute
for a streaming replica. The owner accepted that risk on 2026-12-23: restore from
the latest base backup plus archived WAL. There is no hot standby and no promote
step.

Every CT restart, guest write, or restore onto the live data directory needs its
own yes.

## What is live

- Nightly `pg_basebackup` at 01:15 UTC writes `dump/pg-basebackup/pg-230-*.tar.zst`
  on the logs NFS store. The node that is running CT 230 takes the backup.
- `archive_mode=on`. Completed WAL segments are copied to
  `/var/lib/postgresql/wal-archive` inside the CT. `archive_timeout` is 300 seconds.
- Every 10 minutes the same node copies new WAL files to `dump/pg-wal` on the logs
  store and keeps 8 days.
- At 01:45 UTC, `pve-002` copies the newest base backup and the WAL directory to
  `/var/lib/vz/pg-offbox`.
- Scripts live in the Terraform repo under `modules/misc-core/scripts/`.
  `install-pg-backup.sh` installs the node jobs. `papita-pg-wal-enable.sh` turns
  archiving on and restarts the CT once.

If `archive_command` fails, WAL stays in `pg_wal` on the 128 GiB data mount.
Check `pg_stat_archiver` and free space before that mount fills.

## Restore drill (scratch, does not touch live PGDATA)

Use the off-box copy on `pve-002`. Postgres 18 tools are inside CT 230, so the
scratch server runs there on port 5433 with its own Unix socket. Leave the live
server on 5432 alone.

1. Extract the newest `/var/lib/vz/pg-offbox/pg-230-*.tar.zst` and copy
   `/var/lib/vz/pg-offbox/wal` next to it.
2. Copy that tree into CT 230 `/tmp/pg-drill` and give it to `postgres`.
3. Run `pg_verifybackup` on the extracted data directory.
4. Append these settings to the scratch `postgresql.auto.conf`, then create
   `recovery.signal`:

   ```conf
   archive_mode = off
   archive_command = ''
   restore_command = 'cp /tmp/pg-drill/wal/%f %p'
   recovery_target_action = 'promote'
   ```

   `archive_mode=off` keeps the scratch server from writing into the live archive.
5. Start the scratch server:

   ```bash
   pg_ctl -D /tmp/pg-drill/data -o "-p 5433 -c listen_addresses='' -c unix_socket_directories=/tmp/pg-drill/run -c archive_mode=off" start
   ```

6. Confirm the log restored WAL from the archive, reached a consistent state, and
   finished recovery. Then list `hatchet`, `piggies`, and `postgres`.
7. Stop the scratch server and delete `/tmp/pg-drill`. Confirm live
   `pg_isready` and `archive_mode=on`.

A missing next WAL file at the end of recovery is expected. That is the archive
running out, not a failed restore.

## Live recovery

Use this only after the live data directory is unusable and the owner has
approved replacing it.

1. Stop writes. Record the newest base backup and the WAL files copied after it.
2. Restore that base backup into a scratch directory first and replay WAL, using
   the drill steps above.
3. Only after the scratch server lists the expected databases, stop CT 230,
   replace PGDATA with the recovered directory, and start the CT.
4. Point clients at CT 230 again and confirm `hatchet` and `piggies`.

Do not promote anything. This path has one Postgres.

## 2026-12-24 drill

Base backup `pg-230-20261224T000522Z.tar.zst` passed `pg_verifybackup`. Scratch
recovery restored WAL through `0000000100000005000000BF`, reached consistency,
and listed `hatchet`, `piggies`, and `postgres`. Live CT 230 stayed on
`archive_mode=on`.
