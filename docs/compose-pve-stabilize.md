# Compose-on-PVE — P-1 / H0 stabilize checklist

Operator checklist for Phase 2 of the Compose-on-PVE migration. Guests stay on
node-local disks; CT-PG, the runner, NFS backups, and quorum must be steady before
any Compose app guest. Every apply, guest power, or NAS change needs its own yes.

Placeholders: `<LAB_DOMAIN>`, `192.0.2.0/24`, node short names `pve-001`…`pve-004`.

## Live baseline (re-check before each gate)

| Check | Expected | Last read (2026-12-21) |
| --- | --- | --- |
| Cluster nodes | 4/4 online | Confirmed |
| Quorum / QDevice | Quorate; QDevice connected | Confirmed |
| HA `shutdown_policy` | `freeze` | Confirmed |
| HA LRM members | `pve-001`, `pve-003`, `pve-004` active; `pve-002` idle until rejoin closes | Confirmed |
| Guests 230–233, 242, 245, 246 | Running | Confirmed |
| Compose app / edge / Hatchet CT | Absent | Confirmed |
| NAS pools | ONLINE | Confirmed |

## Gate items

### 1. Node-2 rejoin (keep out of HA placement until done)

- [ ] apt lists refresh clean on `pve-002`
- [ ] Wake-on-LAN MAC set and `nic0` Wake-on `g`
- [ ] HA affinity decisions recorded; **do not** add `pve-002` to `ha_member_nodes` in hub `cluster-facts` until the items above close
- [ ] Hub facts PR + approved apply only when ready

### 2. NAS tier 0

- [ ] USB topology and alerting documented
- [ ] Snapshots + scrub/SMART schedule reviewed
- [ ] Unused `oci-images` export reviewed
- [ ] CT-RUNNER rootfs move to `local-lvm` only after an approved Terraform plan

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

Signed when: backups restorable in a drill, baseline started, node-2 still excluded from HA placement, and the owner accepts the degraded K8s prod path for decommission.

## Out of scope here

- Compose guest create, edge-gw, CT-HATCHET
- Argo/ESO expansion (decommission only at P5)
- Framework release and app cutovers
