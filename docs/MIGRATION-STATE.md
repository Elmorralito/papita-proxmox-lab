# Proxmox Ops & MCP Migration State

**Snapshot:** `2026-12-06 ~22:32 UTC` (`17:32 ET`)
**Tracking epic:** [`papita-terraform-proxmox-lab#127`](https://github.com/Elmorralito/papita-terraform-proxmox-lab/issues/127)
**Hub migration state:** [`papita-terraform-proxmox-lab/docs/MIGRATION-STATE.md`](https://github.com/Elmorralito/papita-terraform-proxmox-lab/blob/main/docs/MIGRATION-STATE.md)
**Architecture baseline:** [docs/ARCHITECTURE.md](./ARCHITECTURE.md)

---

## 1. Current Phase & Ops Summary

- **Phase 0 (Topology Redesign & Recovery): In progress (~60%)** — `k8s-cp-03` (`244`), `k8s-cp-02` (`243`), and `k8s-worker-03` (`247`) have been removed from Kubernetes/`etcd`, while `k8s-worker-04` (`248`) and `k8s-worker-05` (`249`) are drained/cordoned in K8s. **None of the target VMs have been destroyed or resized in Proxmox yet**, because the Dec 4 `atlantis-apply` runs (`47371737239`/`47372038590`) failed on `misc-core` before `k8s-ha` ran.
- **Phase 1–3 (Monitoring sync + ESO/Argo CD cutover): Not started.** `deploy/setup/misc/monitoring/k8s-monitor/prometheus/prometheus.yml` has not yet removed retired `pve-002` (`172.16.0.102:9100`) or added `hatchet-lite` and the 3 `argocd-*` API-proxy scrape jobs.

---

## 2. Live Proxmox Inventory (`pvecm-oldtimers`, PVE `9.2.2`)

Verified via `proxmox-ve` MCP (`pve_list_nodes`, `pve_cluster_health`, `pve_list_guests`, `pve_get_ha_status`):

- **Nodes:** `pve-001` (`.101`), `pve-003` (`.103`), `pve-004` (`.104`) — all `online`, `quorate=true`, QDevice `172.16.0.99:5403` `Connected`, HA `shutdown_policy=freeze`.
- **Keepers (`pve-001`):** `CT 230` (`misc-core-postgres`, `truenas-nfs-main`, `running`), `CT 231` (`k8s-monitor`, `truenas-nfs-main`, `running`), `CT 232` (`papita-lab-runner`, `local-lvm`, `running`). Template `VM 9000` on `pve-001`.
- **Stale guest:** `VM 1001` (`stopped` on `pve-004`, awaiting cleanup).

|  VMID | Guest           | Node (Live)                | PVE Status / Alloc                    | HA State (`pve_get_ha_status`) | K8s / Migration State                                                                                                          |
| ----: | --------------- | -------------------------- | ------------------------------------- | ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------ |
| `242` | `k8s-cp-01`     | `pve-001`                  | `running`, `2c / 4 GiB` (`local-lvm`) | `started`, `max_relocate=0`    | Sole `etcd` + K8s CP; holds `/var/lib/etcd/pre-phase0-20261206.db` (`18.7 MB`, SHA-256 `c5d3ba5c…01e0`) — off-box copy pending |
| `243` | `k8s-cp-02`     | `pve-003`                  | `running`, `2c / 4 GiB`               | `started`, `max_relocate=0`    | Removed from `etcd` & K8s (`kubelet` stopped); pending TF destroy                                                              |
| `244` | `k8s-cp-03`     | `pve-001` (rule `pve-004`) | `stopped`                             | **`error`** (`max_relocate=0`) | Removed from `etcd` & K8s; pending TF destroy                                                                                  |
| `245` | `k8s-worker-01` | `pve-001`                  | `running`, `4c / 8 GiB`               | `started`, `max_relocate=3`    | K8s `Ready`; pending rolling move `pve-001 → pve-003` + resize `8c / 20 GiB`                                                   |
| `246` | `k8s-worker-02` | `pve-003`                  | `running`, `4c / 8 GiB`               | `started`, `max_relocate=3`    | K8s `Ready`; pending rolling move `pve-003 → pve-004` + resize `6c / 20 GiB`                                                   |
| `247` | `k8s-worker-03` | `pve-004`                  | `running`, `6c / 12 GiB`              | `started`, `max_relocate=3`    | Retired from K8s (`kubelet` stopped, Node deleted); pending TF destroy                                                         |
| `248` | `k8s-worker-04` | `pve-004`                  | `running`, `6c / 12 GiB`              | `started`, `max_relocate=3`    | K8s `SchedulingDisabled` (drained); needs `kubeadm reset` + Node delete before TF destroy                                      |
| `249` | `k8s-worker-05` | `pve-003`                  | `running`, `6c / 12 GiB`              | `started`, `max_relocate=3`    | K8s `SchedulingDisabled` (drained); needs `kubeadm reset` + Node delete before TF destroy                                      |

---

## 3. PVE Token ACL & MCP Changes (`2026-12-06`)

1. **Cleared `/vms/242`–`/vms/246` ACL overrides:** Removed per-VM `MCPGuestAgentFileRead` entries on `svcpve@pve` and `svcpve@pve!cursor` that masked inherited `VM.Audit`. `pve_list_guests` now returns all `13` guests.
2. **Added `pve_guest_exec` in `mcp/proxmox-ve-mcp`:** Bounded write-class tool (`POST /nodes/{node}/qemu/{vmid}/agent/exec` + `exec-status` polling) with `confirm=true`, `reason`, argv-only input (no shell), and a shell/interpreter/destructive-binary denylist. Verified host-key check on `VM 242` (`SHA256:6T55tXo/…`).
3. **Scoped `MCPGuestAgentExec` + enabled privilege separation:**
   - Created role `MCPGuestAgentExec` with `VM.GuestAgent.Unrestricted` only.
   - Granted `MCPGuestAgentExec` on `/vms/242` (`propagate=0`) to both `svcpve@pve` and `svcpve@pve!cursor` (required because Proxmox computes privilege-separated token rights as the intersection of user and token ACLs).
   - Enabled `privsep=1` on `svcpve@pve!cursor` and `svcpve@pve!antigravity` (pinning `antigravity` to `MCPAgent` + `MCPAgentRead` at `/`, with zero permissions on `/vms/242`).
   - Backups saved on `pve-001`: `/root/acl-backup-20261206-*` and `/root/roles-backup-20261206-*`.

---

## 4. Ops Blockers & Pending Work

1. **Off-box `etcd` snapshot copy:** SSH to `172.16.30.21` (`k8s-cp-01`, `ubuntu`) currently fails `Permission denied (publickey)`; once a public key is added on `VM 242`, copy `/var/lib/etcd/pre-phase0-20261206.db` to `truenas-nfs-logs` (expected SHA-256 `c5d3ba5cf90aaf08f6c75cf89cc93c7f12214f588c76b11c88dfac35066801e0`) and add a recurring snapshot cron.
2. **Worker `04`/`05` reset & rolling `01`/`02` move+resize:** Note `pve_migrate_guest` is still unimplemented in `mcp/proxmox-ve-mcp` (`docs/TODO.md`), so `qm migrate` / node resize runs via PVE SSH/UI (`pve-001` reachable over Tailscale `pve-cluster-endpoint.tailf1ad0d.ts.net` when direct `172.16.30.101` is unreachable).
3. **Monitoring sync (Phase 1):** Update `deploy/setup/misc/monitoring/k8s-monitor/prometheus/prometheus.yml` to drop `172.16.0.102:9100` and mirror hub `hatchet-lite` + `argocd-*` scrape jobs when Phase 1 lands.
