# Compose-on-PVE — P-1 / H0 stabilize checklist

Operator checklist for Phase 2 of the Compose-on-PVE migration. Guests stay on
node-local disks; CT-PG, the runner, NFS backups, and quorum must be steady before
any Compose app guest. Every apply, guest power, or NAS change needs its own yes.

Placeholders: `<LAB_DOMAIN>`, `192.0.2.0/24`, node short names `pve-001`…`pve-004`.

## Live baseline (re-check before each gate)

| Check                           | Expected                                                              | Last read (2026-12-21)                                                                   |
| ------------------------------- | --------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| Cluster nodes                   | 4/4 online                                                            | Confirmed                                                                                |
| Quorum / QDevice                | Quorate; QDevice connected                                            | Confirmed                                                                                |
| HA `shutdown_policy`            | `freeze`                                                              | Confirmed                                                                                |
| HA LRM members                  | all four nodes in HA affinity; LRM idle on a node with no HA guests   | Confirmed after PR #154 apply                                                            |
| Guests 230–233, 242, 245, 246   | Running                                                               | Confirmed                                                                                |
| Compose app / edge / Hatchet CT | Absent                                                                | Confirmed                                                                                |
| NAS pools                       | ONLINE; HA NFS stays on `main_data_storage` until a gated reconfigure | Confirmed 2026-12-21: `main_data_storage` ~5.4 TiB free; `core-components` ~452 GiB free |

## Gate items

### 1. Node-2 rejoin

Live read 2026-12-21 after hub PR #154 apply: `pve-002` is a full HA member.
Affinity rings include it. No HA guests currently run there, so LRM stays idle.

- [x] apt lists refresh clean on `pve-002` — `apt-get update` succeeded; security/updates indexes dated the same day
- [x] Wake-on-LAN MAC set and `nic0` Wake-on `g` — `pvenode` WoL MAC matches `nic0`
- [x] HA affinity decision recorded: `pve-002` is a full HA member on the sorted four-node ring
- [x] Hub facts PR + approved apply — PR #154 merged and Atlantis apply succeeded

### 2. NAS tier 0

Live read 2026-12-21. Pools `core-components` and `main_data_storage` ONLINE, last scrub errors 0.

Capacity read the same day: `main_data_storage` 5.44 TiB raw / ~23 GiB used / ~5.4 TiB free (two striped mirrors). `core-components` 456 GiB raw / ~3.7 GiB used / ~452 GiB free (stripe `sdc`+`sdd`, no mirror). Current NFS exports stay on `/mnt/main_data_storage`.

- [x] USB topology and alerting documented — `main_data_storage` mirror-0 is USB (`sdf`+`sdg`); TrueNAS has raised WARNING `PoolUSBDisks` for that pair. Keep that alert. `mirror-1` is ATA/internal (`sdb`+`sde`). `core-components` is two disks (`sdc`+`sdd`) with no mirror. Scrutiny app RUNNING.
- [x] Pool roles reviewed — keep HA NFS off `core-components` (no redundancy, ~12× less free space, apps pool). Do not pin NFS to one vdev of the live striped `main_data_storage` pool.
- [ ] HA NFS reconfigure (gated, not applied) — shrink `main_data_storage` to ATA/internal `mirror-1` only (`sdb`+`sde`, ~1.8 TiB). Create a separate USB pool on the freed `mirror-0` disks (`sdf`+`sdg`, ~3.6 TiB) and use it as the on-box snapshot/replication target for the main pool. USB is still a vdev inside the live stripe, not its own pool. Requires off-box copy, then vdev remove or destroy/recreate; cannot pin the live pool. HA capacity drops from ~5.4 TiB to ~1.8 TiB. Do this only after a separate NAS-write yes. Does not replace NAS tier 1 (internal CMR pool). Live read 2026-12-21: pool still ONLINE and striped; ~23 GiB used.
- [ ] Snapshots + scrub/SMART schedule reviewed — SMART short tests SUCCESS on listed disks. Scrubs enabled weekly; last finished scrub 2026-11-22, none seen on the Sundays since. Snapshot task schedule is not exposed by TrueNAS MCP v1.
- [x] Unused `oci-images` export reviewed — dataset ~104K, NFS share enabled, no PVE storage ID mounts it. Leave in place until an approved disable.
- [ ] CT-RUNNER rootfs move to `local-lvm` only after an approved Terraform plan — live CT 232 rootfs is still on `truenas-nfs-main`. Docs that say `local-lvm` are stale.

### 3. Off-box copies

- [ ] LAN replication target identified
- [ ] TrueNAS Cloud Backup to S3 in the selected Region (IAM additions are hub Phase 5)
- [ ] Postgres WAL / base backups on CT-PG
- [ ] Streaming replica plan for CT-PG before prod cutover

### 4. Seven-day baseline

- [ ] Start latency / error / resource capture (edge + CT-PG + runner)
- [ ] Nightly sleep stays suspended until gate G0: core pair + QDevice still holds quorum
- [ ] Restore drill scheduled before app cutover

### 5. Secrets inventory (read-only until copy)

- [ ] List every K8s secret the apps use (names/paths only in docs)
- [ ] Copy missing values to SSM or GitHub Environments only with per-secret approval

## G0 exit

Signed when: backups restorable in a drill, baseline started, and the owner accepts the degraded K8s prod path for decommission. Node-2 HA membership is already applied.

## Out of scope here

- Compose guest create, edge-gw, CT-HATCHET
- Argo/ESO expansion (decommission only at P5)
- Framework release and app cutovers
