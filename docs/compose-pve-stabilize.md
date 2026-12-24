# Compose-on-PVE — P-1 / H0 stabilize checklist

Operator checklist for Phase 2 of the Compose-on-PVE migration. Guests stay on
node-local disks; CT-PG, the runner, NFS backups, and quorum must be steady before
any Compose app guest. Every apply, guest power, or NAS change needs its own yes.

Placeholders: `<LAB_DOMAIN>`, `192.0.2.0/24`, node short names `pve-001`…`pve-005`.

## Live baseline (re-check before each gate)

| Check                           | Expected                                                                           | Last read                                                                                                                                                               |
| ------------------------------- | ---------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Cluster nodes                   | 5/5 online                                                                         | Confirmed 2026-12-24 01:07 UTC                                                                                                                                          |
| Quorum / QDevice                | Quorate; QDevice connected; one vote per node                                      | Confirmed 2026-12-24 01:07 UTC: five members, `quorum_votes=1` each, QDevice Connected                                                                                  |
| HA `shutdown_policy`            | `freeze`                                                                           | Confirmed 2026-12-24 01:07 UTC                                                                                                                                          |
| HA LRM members                  | HA affinity includes the five-node ring; idle LRMs on nodes with no HA guests      | Confirmed 2026-12-24 01:07 UTC: `pve-002` and `pve-005` idle; HA guests on `pve-001`/`pve-003`/`pve-004`                                                                |
| Guests 230–234, 242, 245, 246   | Running                                                                            | Confirmed 2026-12-24 01:07 UTC: core CTs, CT 234, and the three K8s VMs running                                                                                         |
| Compose app / edge / Hatchet CT | Absent                                                                             | Confirmed 2026-12-24 01:07 UTC                                                                                                                                          |
| NAS pools                       | ONLINE; HA NFS guest disks on `main_data_storage/pve`; USB pool is `usb_snapshots` | Confirmed 2026-12-24 01:07 UTC: three pools ONLINE; shares 5, 8-12 present and include `pve-005`; `config-export` and unmanaged `config-restore-drill` datasets present |

## Gate items

### 1. Node-2 rejoin

Live read 2026-12-23 01:05 UTC after hub PR #154 apply: `pve-002` is a full HA member.
Affinity rings include it. No HA guests currently run there, so LRM stays idle.

- [x] apt lists refresh clean on `pve-002` — `apt-get update` succeeded; security/updates indexes dated the same day
- [x] Wake-on-LAN MAC set and `nic0` Wake-on `g` — `pvenode` WoL MAC matches `nic0`
- [x] HA affinity decision recorded: `pve-002` is a full HA member on the sorted four-node ring
- [x] Hub facts PR + approved apply — PR #154 merged and Atlantis apply succeeded

### 2. NAS tier 0

Live read 2026-12-23 03:50 UTC. Pools `core-components`, `main_data_storage`, and `usb_snapshots` ONLINE. The TrueNAS stack is applied. `main_data_storage/pve` exists and is exported as share 12. Shares 5-12 use host allow-lists. PVE media and ISO now mount USB. Guest disks still sit on the pool root export `truenas-nfs-main`. Scrub tasks 1/3/4 stay weekly Sunday 00:00 UTC, threshold 35. Staging dataset `core-components/nas-recreate-20261222` is still present. Scrutiny is RUNNING.

Storage roles: `usb_snapshots` is non-critical snapshot and media storage. The internal `main_data_storage` mirror supports critical operations.

- [x] USB topology and alerting documented — USB disks now form `usb_snapshots` (`sdf`+`sdg`), not a vdev inside `main_data_storage`. `PoolUSBDisks` is still absent after 25.10. Keep USB topology checks until tier 1. Scrutiny app RUNNING.
- [x] Pool roles reviewed — keep HA NFS off `core-components`. HA NFS stays on `main_data_storage`. `usb_snapshots` is the on-box snapshot/replication target, distinct from off-box copies.
- [x] HA NFS reconfigure — destroy/recreate ran after a NAS-write yes on 2026-12-22. Online vdev remove failed with EZFS_BUSY. Live: `main_data_storage` is the internal 1.8 TiB mirror; `usb_snapshots` is the USB 3.6 TiB mirror. HA capacity is ~1.8 TiB. Does not replace NAS tier 1.
- [x] USB landing zone datasets — live 2026-12-23: `usb_snapshots/iso`, `ct-templates`, `oci-images`; replica datasets `core-components`, `main_data_storage`, `main_data_storage/logs`; shares 9-11; replication tasks `usb-core-components`, `usb-main-data-storage`, `usb-logs` succeeded. `k8s-csi` is not replicated. Logs NFS stays on `main_data_storage/logs`.
- [x] PVE remount onto USB — 2026-12-23 03:50 UTC. `truenas-nfs-media` exports `/mnt/usb_snapshots/ct-templates` with `vztmpl,import,snippets` on all four nodes. `truenas-nfs-iso` exports `/mnt/usb_snapshots/iso`. No `truenas-nfs-oci`; OCI pulls stay on media. Shares 6-7 remain enabled for soak.
- [x] Snapshots restored — core weekly, main 8-hour/daily/weekly, logs daily/weekly are live and replicating to USB. Scrubs 1/3/4 confirmed. Threshold is still 35 days.
- [ ] SMART + alerting — 2026-12-24 01:07 UTC: Scrutiny is RUNNING. TrueNAS MCP `smart.test.results` is missing on SCALE 25.10 and `smartctl` is not on the SSH allowlist, so this read could not refresh SMART counters. Last recorded watch: `sdc` Scrutiny status 2 and SMART 199 raw value 20. External delivery is still waiting for SMTP relay credentials. `main_data_storage/config-export` exists (180 KiB). Unmanaged `config-restore-drill` remains (180 KiB); destroy needs a NAS-write yes.
- [x] Old main media datasets — PR 165 apply destroyed `main_data_storage/ct-templates` and `main_data_storage/oci-images`. Shares 6-7 are gone. Live root export shows `dump`, `images`, `k8s-csi`, `logs`, `private`, `pve`.
- [x] Guest disk moves onto `truenas-nfs-pve` — 2026-12-23 04:12 UTC: CT 230–233, template 9000, and the K8s cloud-init drives are on `truenas-nfs-pve`. The unused rollback volumes on `truenas-nfs-main` were deleted on 2026-12-23. About 13 MiB of old cloud-init images remain as NFS silly-rename files while VMs 242, 245, and 246 still have those drives open. The stuck CT 230 vzdump was cleared before that move.
- [x] NFS ACL cleanup — shares 5, 8-12 allow listed PVE hosts only, including `pve-005` after PR 177 apply. Share 5 also allows the K8s worker hosts. The lab `/16` is gone.
- [x] CT-RUNNER rootfs moved — CT 232 rootfs is on `truenas-nfs-pve`, the internal critical mirror, rather than node-local `local-lvm`.
- [x] Physical USB cable work — 2026-12-23 decision: leave the USB cabling as is. The cables cannot be replaced now, and the USB mirror has been consistent for the last 3 months.
- [x] Internal data-disk cable — 2026-12-23 decision: complete while the drive stays reachable. `sdc` (Seagate ST2000LM007) is ONLINE in `main_data_storage` and serving I/O. SMART 199 UDMA CRC raw count is 20 and has stayed 20 since 2026-11-01. `sdb` SMART 199 is 0. Reallocated, pending, and uncorrectable sectors are 0. ZFS reports zero read, write, and checksum errors.
- [x] Staging copies cleanup — PR 167 apply destroyed `core-components/nas-recreate-20261222`. Keep the pve-002 off-box copy `/var/lib/vz/nas-offbox-20261222` (39 GiB).

### 3. Off-box copies

- [x] LAN replication target identified — `pve-002` local disk. 2026-12-23: `papita-pg-offbox.sh` is installed and copied the CT 230 base backup to `/var/lib/vz/pg-offbox`.
- [ ] TrueNAS Cloud Backup to S3 in the selected Region — hub `main` declares a Sunday 04:30 config Cloud Backup of `main_data_storage/config-export`. PR 177 TrueNAS plan refreshed `truenas_cloud_backup.critical["config"]`. First S3 copy is still time-gated until Sunday. Recent middleware jobs listed no Cloud Backup run.
- [x] Postgres WAL / base backups on CT-PG — Installed 2026-12-23 on the PVE nodes: `tmpdir: /var/tmp/vzdump` and a 01:15 UTC `pg_basebackup`. 2026-12-24: `archive_mode=on` on CT 230. WAL copies to `dump/pg-wal` and to `/var/lib/vz/pg-offbox/wal` on `pve-002`. Runbook: [ct-pg-restore.md](./ct-pg-restore.md).
- [x] Kubernetes CSI volumes — 2026-12-23 decision: leave `main_data_storage/k8s-csi` out of sync. The Kubernetes cluster is being decommissioned, so the missing PVC directories are not restored. The pve-002 off-box copy `/var/lib/vz/nas-offbox-20261222/main_data_storage/k8s-csi` still has the hatchet and public-gateway PVC directories.
- [x] Streaming replica plan for CT-PG before prod cutover — 2026-12-23 owner decision: no streaming replica. P4 uses the base backup plus WAL archive and [ct-pg-restore.md](./ct-pg-restore.md). A missing replica is accepted risk.

### 4. Seven-day baseline

- [x] Start latency / error / resource capture (edge + CT-PG + runner) — Seven-day capture started 2026-12-23 18:10 UTC. Prometheus retains 15 days. Capture is still inside the 7-day window.
- [ ] Nightly sleep stays suspended until gate G0: core pair + QDevice still holds quorum — 2026-12-24 01:07 UTC: quorate, QDevice connected, HA freeze, one vote per node. G0 is unsigned.
- [x] Restore drill scheduled before app cutover — 2026-12-24: base backup `pg-230-20261224T000522Z` passed `pg_verifybackup`. Scratch recovery replayed archived WAL and listed `hatchet`, `piggies`, and `postgres`.

### 5. Secrets inventory (read-only until copy)

- [ ] List every K8s secret the apps use (names/paths only in docs) — 2026-12-23 live ExternalSecrets in `piggies-vetpharma` are Ready and map to `/papita/lab/ghcr-pull`, `/papita/lab/piggies/prod/app`, `/papita/lab/piggies/prod/hatchet`, `/papita/lab/piggies/prod/cognito-invite`, `/papita/lab/piggies/prod/barely-ai`, `/papita/lab/piggies/prod/oauth-state`. Pods in `piggies-vetpharma-preprod` reference `ghcr-pull`, `piggies-barely-ai`, `piggies-hatchet`, `piggies-oauth-state`, `piggies-vetpharma-app`, and `piggies-vetpharma-postgres`, with no ExternalSecret in that namespace. Other pod Secret names: `argocd/argocd-dex-server-tls`, `argocd/argocd-redis`, `argocd/argocd-repo-server-tls`, `envoy-gateway-system/envoy`, `envoy-gateway-system/envoy-gateway`, `external-secrets/external-secrets-webhook`, `ingress-nginx/ingress-nginx-admission`, `metallb-system/memberlist`, `metallb-system/metallb-webhook-cert`, `orchestrator/hatchet-lite`, `tailscale/k8s-public-gw-auth`, `tailscale/piggies-preprod-ts-auth`. save-ma-money Helm names from Git: `papita-backend-secrets`, `papita-hatchet`, `papita-ingestor-gmail`. No ExternalSecret paths are in that repo. kubectl secret listing stayed blocked. Secret values were not read.
- [ ] Copy missing values to SSM or GitHub Environments only with per-secret approval

## G0 exit

Signed when: backups restorable in a drill, baseline started, and the owner accepts the degraded K8s prod path for decommission. Node-2 HA membership is already applied.

## Out of scope here

- Compose guest create, edge-gw, CT-HATCHET
- Argo/ESO expansion (decommission only at P5)
- Framework release and app cutovers
