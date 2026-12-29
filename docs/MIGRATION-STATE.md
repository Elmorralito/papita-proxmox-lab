# Proxmox Ops & MCP Migration State

> **Superseded (2026-12-21).** Epic [#127](https://github.com/Elmorralito/papita-terraform-proxmox-lab/issues/127) is replaced by Compose-on-PVE. **Current state (2026-12-29):** **P2 complete (`Piggies` prod `v2.4.2` live at `https://piggies.agroinversionesrbsas.com/login`, `HTTP/2 200`); P5 infra destroyed & reconciled.** Cluster 5/5 online, quorate, HA `freeze`. Compose guests running & HA `started`: `CT 260` (`edge-a`, `pve-001`), `CT 261` (`edge-b`, `pve-003`, Caddy active), `CT 262` (`hatchet`, `pve-004`), `CT 263` (`smm`, `pve-003`, deferred LAN/Tailscale-only), `CT 264` (`piggies-prod`, `pve-002`). K8s (`VM 242`/`245`/`246`), `CT 231` (`k8s-monitor`), and `CT 233` (`argocd-sync-runner`) are destroyed. See hub `papita-terraform-proxmox-lab/docs/MIGRATION-STATE.md` for remaining out-of-band hygiene (TrueNAS/AWS/Tailscale).

**Archival snapshot:** `2026-12-06 ~22:50 UTC` (`17:50 ET`) — Argo / `k8s-ha` notes below are historical.
**Tracking epic:** [#127](https://github.com/Elmorralito/papita-terraform-proxmox-lab/issues/127) — **superseded**
**Hub migration state:** [`papita-terraform-proxmox-lab/docs/MIGRATION-STATE.md`](https://github.com/Elmorralito/papita-terraform-proxmox-lab/blob/main/docs/MIGRATION-STATE.md)
**Architecture baseline:** [docs/ARCHITECTURE.md](./ARCHITECTURE.md)

---

## 1. Current Phase & Ops Summary

- **Phase 0 (Topology Redesign & Recovery): In progress (~60%)** — `k8s-cp-03` (`244`), `k8s-cp-02` (`243`), and `k8s-worker-03` (`247`) have been removed from Kubernetes/`etcd`, while `k8s-worker-04` (`248`) and `k8s-worker-05` (`249`) are drained/cordoned in K8s. **None of the target VMs have been destroyed or resized in Proxmox yet**, because the Dec 4 `atlantis-apply` runs (`47371737239`/`47372038590`) failed on `misc-core` before `k8s-ha` ran.
- **Phase 1–3 (Monitoring sync + ESO/Argo CD cutover): Not started.** `deploy/setup/misc/monitoring/k8s-monitor/prometheus/prometheus.yml` has not yet removed retired `pve-002` (`172.16.0.102:9100`) or added `hatchet-lite` and the 3 `argocd-*` API-proxy scrape jobs.

---

## 2. Live Proxmox Inventory (`pvecm-oldtimers`, PVE `9.2.2`)

Verified via `proxmox-ve` MCP (`pve_list_nodes`, `pve_cluster_health`, `pve_list_guests`, `pve_get_ha_status`):

- **Nodes & host RAM headroom (`pve_get_node_status`):**
  - `pve-001` (`.101`): `online`, `31.04 GiB` physical (`10.97 GiB` used, **`20.07 GiB` available**).
  - `pve-003` (`.103`): `online`, `31.09 GiB` physical (`11.07 GiB` used, **`20.02 GiB` available**). Currently hosts running `243`, `246`, and `249`.
  - `pve-004` (`.104`): `online`, `31.03 GiB` physical (`6.61 GiB` used, **`24.42 GiB` available**). Currently hosts running `247` and `248`.
  - All three nodes are `quorate=true`, QDevice `172.16.0.99:5403` `Connected`, HA `shutdown_policy=freeze`.
- **Keepers (`pve-001`):** `CT 230` (`misc-core-postgres`, `truenas-nfs-main`, `running`), `CT 231` (`k8s-monitor`, `truenas-nfs-main`, `running`), `CT 232` (`papita-lab-runner`, `local-lvm`, `running`). Template `VM 9000` on `pve-001`.
- **Backup mount (`pve-001`):** `truenas-nfs-logs` (`172.16.0.236:/mnt/main_data_storage/logs`) is mounted at `/mnt/pve/truenas-nfs-logs` (including `papita-k8s-maintenance/`).
- **Stale guest:** `VM 1001` (`stopped` on `pve-004`, awaiting cleanup).

|  VMID | Guest           | Node (Live)                | PVE Status / Alloc                                     | HA State (`pve_get_ha_status`) | K8s / Migration State                                                                                                                             |
| ----: | --------------- | -------------------------- | ------------------------------------------------------ | ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `242` | `k8s-cp-01`     | `pve-001`                  | `running`, `2c / 4 GiB` (`local-lvm`)                  | `started`, `max_relocate=0`    | Sole `etcd` + K8s CP; holds `/var/lib/etcd/pre-phase0-20261206.db` (`18.7 MB`, SHA-256 `c5d3ba5c…01e0`) — off-box copy pending                    |
| `243` | `k8s-cp-02`     | `pve-003`                  | `running`, `2c / 4 GiB`                                | `started`, `max_relocate=0`    | Removed from `etcd` & K8s (`kubelet` stopped); stop in PVE HA before worker resize, then TF destroy                                               |
| `244` | `k8s-cp-03`     | `pve-001` (rule `pve-004`) | `stopped`                                              | **`error`** (`max_relocate=0`) | Removed from `etcd` & K8s; pending TF destroy                                                                                                     |
| `245` | `k8s-worker-01` | `pve-001`                  | `running`, `4c / 8 GiB` (`truenas-nfs-main`, `ubuntu`) | `started`, `max_relocate=3`    | K8s `Ready` (`1714 MiB` req; holds prod singletons); move **second** `pve-001 → pve-003` + resize `8c / 20 GiB` (update HA rule `k8s-worker-245`) |
| `246` | `k8s-worker-02` | `pve-003`                  | `running`, `4c / 8 GiB` (`truenas-nfs-main`, `ubuntu`) | `started`, `max_relocate=3`    | K8s `Ready` (`1850 MiB` req); move **first** `pve-003 → pve-004` + resize `6c / 20 GiB` (update HA rule `k8s-worker-246`)                         |
| `247` | `k8s-worker-03` | `pve-004`                  | `running`, `6c / 12 GiB`                               | `started`, `max_relocate=3`    | Retired from K8s (`kubelet` stopped, Node deleted); stop in PVE HA before worker resize, then TF destroy                                          |
| `248` | `k8s-worker-04` | `pve-004`                  | `running`, `6c / 12 GiB`                               | `started`, `max_relocate=3`    | K8s `SchedulingDisabled` (drained); needs `kubeadm reset` + Node delete + HA stop before worker resize, then TF destroy                           |
| `249` | `k8s-worker-05` | `pve-003`                  | `running`, `6c / 12 GiB`                               | `started`, `max_relocate=3`    | K8s `SchedulingDisabled` (drained); needs `kubeadm reset` + Node delete + HA stop before worker resize, then TF destroy                           |

---

## 3. PVE Token ACL & MCP Changes (`2026-12-06`)

1. **Cleared `/vms/242`–`/vms/246` ACL overrides:** Removed per-VM `MCPGuestAgentFileRead` entries on `svcpve@pve` and `svcpve@pve!cursor` that masked inherited `VM.Audit` (`243`–`246` and `CT 230` are now visible to `pve_list_guests`).
2. **Added `pve_guest_exec` in `mcp/proxmox-ve-mcp`:** Bounded write-class tool (`POST /nodes/{node}/qemu/{vmid}/agent/exec` + `exec-status` polling) with `confirm=true`, `reason`, argv-only input (no shell), and a shell/interpreter/destructive-binary denylist. Verified host-key check on `VM 242` (`SHA256:6T55tXo/…`).
3. **Scoped `MCPGuestAgentExec` + enabled privilege separation:**
   - Created role `MCPGuestAgentExec` with `VM.GuestAgent.Unrestricted` only.
   - Granted `MCPGuestAgentExec` on `/vms/242` (`propagate=0`) to both `svcpve@pve` and `svcpve@pve!cursor` (required because Proxmox computes privilege-separated token rights as the intersection of user and token ACLs).
   - **Caught ACL masking side-effect:** Because user `svcpve@pve` has an explicit `/vms/242` ACL entry (`MCPGuestAgentExec` only), it masks `MCPAgentRead` inherited from `/` on `/vms/242` for all `privsep=1` tokens on `svcpve@pve`: `pve_get_guest_config` on `242` returns `HTTP 403 (/vms/242, VM.Audit)` and `pve_list_guests` via `svcpve@pve!antigravity` returns `12` guests (`242` hidden). Grant `MCPAgentRead` on `/vms/242` to user `svcpve@pve` (and to `svcpve@pve!cursor` if `pve_get_guest_config` on `242` is needed).
   - Enabled `privsep=1` on `svcpve@pve!cursor` and `svcpve@pve!antigravity` (pinning `antigravity` to `MCPAgent` + `MCPAgentRead` at `/`, with zero permissions on `/vms/242`).
   - Backups saved on `pve-001`: `/root/acl-backup-20261206-*` and `/root/roles-backup-20261206-*`.

---

## 4. Ops Blockers & Pending Work

1. **Off-box `etcd` snapshot copy:** `truenas-nfs-logs` is mounted on `pve-001` at `/mnt/pve/truenas-nfs-logs/papita-k8s-maintenance/`, while Mac keys fail `Permission denied (publickey)` for `ubuntu@172.16.30.21` and `ubuntu@172.16.30.32` (and `stacks/k8s-ha/infra/main.tf` references `k8sadmin` / `/home/nkwn/.ssh/id_ed25519.pub` on `CT 232`). Once SSH auth on `VM 242` is resolved, copy `/var/lib/etcd/pre-phase0-20261206.db` to `/mnt/pve/truenas-nfs-logs/papita-k8s-maintenance/` (expected SHA-256 `c5d3ba5cf90aaf08f6c75cf89cc93c7f12214f588c76b11c88dfac35066801e0`) and add a recurring snapshot cron.
2. **Retire/stop `243`/`247`/`248`/`249` before rolling `246`→`245` move+resize:** `pve-003` (`20.0 GiB` free) and `pve-004` (`24.4 GiB` free) cannot host `20 GiB` workers without overcommit until `243`/`247`/`248`/`249` are stopped. Both `245` and `246` use `truenas-nfs-main` and PVE HA rules (`k8s-worker-245`, `k8s-worker-246`); because `pve_migrate_guest` is still unimplemented (`docs/TODO.md`), coordinate `ha-manager` + `qm migrate` + offline resize via PVE SSH/UI (`pve-001` via Tailscale `pve-cluster-endpoint.tailf1ad0d.ts.net`), moving **`worker-02` (`246`) → `pve-004` first** so `worker-01` (`245`, prod singletons) drains onto a `20 GiB` node.
3. **Monitoring sync (Phase 1):** Update `deploy/setup/misc/monitoring/k8s-monitor/prometheus/prometheus.yml` to drop `172.16.0.102:9100` and mirror hub `hatchet-lite` + `argocd-*` scrape jobs when Phase 1 lands.
