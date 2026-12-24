# Papita Proxmox Lab — Architecture

Operator-facing description of the **current** end state for cluster `pvecm-oldtimers`: Proxmox VE nodes, HA/QDevice, OpenWrt (LAN / Tailscale subnet router), and TrueNAS NFS shared storage.

Runbooks and troubleshooting live in [TIPSNTRICKS.md](./TIPSNTRICKS.md). Network diagram: [Diagrams.drawio](./Diagrams.drawio). Deploy automation: `deploy/` (see `.cursor/rules/repo-map.mdc`).

---

## 1. Overview

```
Workstation (Tailscale / LAN)
        │
        ├─► Proxmox UI :8006  (cluster pvecm-oldtimers)
        ├─► OpenWrt openwrt-pi  (LAN gw + Tailscale subnet router for 172.16.0.0/16)
        ├─► Grafana :3000 on QDevice Pi 172.16.0.99
        └─► TrueNAS SCALE 172.16.0.236  (NFS → PVE shared storage)

LAN 172.16.0.0/16  ◄── OpenWrt LAN (gateway 172.16.0.1)
```

| Role                      | Host / ID                                  | Notes                                                                                                                     |
| ------------------------- | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------- |
| PVE cluster               | `pvecm-oldtimers`                          | Corosync on LAN `ring0`                                                                                                   |
| PVE nodes                 | `pve-001`, `pve-002`, `pve-003`, `pve-004` | LAN `.101`, `.102`, `.103`, `.104`                                                                                        |
| LAN / Tailscale router    | OpenWrt `openwrt-pi`                       | Advertises `172.16.0.0/16`; managed via `openwrt-mcp`                                                                     |
| Shared storage            | TrueNAS `172.16.0.236`                     | Pool `main_data_storage` → NFS                                                                                            |
| QDevice                   | `172.16.0.99`                              | `corosync-qnetd` + Grafana (guardrailed) — **not** TrueNAS                                                                |
| Postgres (core)           | CT `230` `172.16.20.10`                    | `misc-core-postgres` (`2c / 4 GiB`, `truenas-nfs-main` on `pve-001`)                                                      |
| Metrics                   | CT `231` `172.16.20.11`                    | Prometheus `:9090`, Alertmanager `:9093` (`4c / 8 GiB`, `pve-001`)                                                        |
| CI runner                 | CT `232` `172.16.20.12`                    | `papita-lab-runner` self-hosted GHA runner (`2c / 2 GiB`, `local-lvm` on `pve-001`)                                       |
| AI inference (bare metal) | `barely-ai-agent` `172.16.0.105`           | FinSentQwen-14B (`Qwen3-14B` + LoRA) llama.cpp `:8080` (GPU) + Kev-0.8B `:8009` (CPU); see `deploy/setup/misc/barely-ai/` |

---

## 2. Network

### 2.1 Addressing

| Segment               | CIDR / range      | Purpose                                                                |
| --------------------- | ----------------- | ---------------------------------------------------------------------- |
| Homelab LAN           | `172.16.0.0/16`   | PVE management, corosync `ring0`, NFS clients, guest LAN               |
| Upstream / WAN bridge | `192.168.78.0/24` | Physical uplink (legacy pfSense WAN path; OpenWrt may use its own WAN) |
| Tailscale CGNAT       | `100.64.0.0/10`   | Remote admin; OpenWrt advertises `172.16.0.0/16`                       |

### 2.2 Proxmox bridges (typical node)

Verified on `pve-001`:

| Bridge  | Ports  | Address                                    | Role                                |
| ------- | ------ | ------------------------------------------ | ----------------------------------- |
| `vmbr0` | `nic1` | node `/16` on `172.16.0.0/16`              | Cluster LAN / management / corosync |
| `vmbr1` | `nic0` | e.g. `192.168.78.137/24` gw `192.168.78.1` | Upstream toward ISP/router          |

Node LAN IPs (corosync `ring0_addr`):

| Node      | `ring0` / LAN IP |
| --------- | ---------------- |
| `pve-001` | `172.16.0.101`   |
| `pve-002` | `172.16.0.102`   |
| `pve-003` | `172.16.0.103`   |
| `pve-004` | `172.16.0.104`   |
| `pve-005` | `172.16.0.105`   |

TrueNAS NFS server: **`172.16.0.236`** (`default.truenas.nfs.env`). Lab LAN gateway for clients is **`172.16.0.1`** (OpenWrt) — see Tailscale / OpenWrt notes in TIPSNTRICKS.

### 2.3 LAN router

**Current:** OpenWrt `openwrt-pi` is the sole LAN gateway (`172.16.0.1`) and Tailscale subnet router advertising `172.16.0.0/16`. Agents change its firewall only via `openwrt-mcp`.

_(Retired: VM `100` `pfSense-FW001` and VM `101` `Fedora-Testing` were decommissioned and removed from `pve-001`.)_

Tailscale: **OpenWrt** joins the tailnet as the **subnet router** advertising `172.16.0.0/16`. Details: TIPSNTRICKS § Tailscale / OpenWrt.

---

## 3. Proxmox cluster

| Property          | Value                                                                        |
| ----------------- | ---------------------------------------------------------------------------- |
| Cluster name      | `pvecm-oldtimers`                                                            |
| Members           | 5 (`pve-001`–`pve-005`; `pve-005` hosts GTX 1050 CUDA + CT 234 `kev-005`)    |
| Quorum / votes    | 5 node votes + 4 QDevice votes (`172.16.0.99:5403`) = 9 total, **quorum 5**  |
| Quorum transport  | Corosync over LAN (`vmbr0` / `ring0`)                                        |
| Main / entry node | `pve-001` (`172.16.0.101`) — common target for `deploy/proxmox.sh`           |

#### `pve-005` (`172.16.0.105`) GPU & `Kev-0.8B` node

- **Hardware / OS:** i7-7700HQ (8 threads), 31 GiB RAM, NVIDIA GeForce GTX 1050 Mobile (`10de:1c8d`, 4096 MiB VRAM), Proxmox VE 9.3.1.
- **Kernel / Driver:** Pinned to **`6.14.11-9-pve`** (`proxmox-boot-tool kernel pin 6.14.11-9-pve`) because Debian Trixie's `nvidia-current/550.163.01` does not build against kernel `7.0.2-6-pve`. `nvidia-persistenced.service` and `nvidia-gpu-perf.service` (`nvidia-smi -pm 1`) are enabled.
- **Guest:** CT **`234`** (`kev-005`, `172.16.20.14/16`, unprivileged Debian 13, 4 vCPU, 8 GiB RAM, 32 GiB `local-lvm`, `onboot: 1`) with `/dev/nvidia*` + `/dev/nvidia-caps` passthrough and matching `550.163.01-2` userland libs (CUDA `12.4`). Runs `kev.service` (`jaredpalmer/kev@2074cc44256200bb37540103fa4572901faa10f3`, `jaredpalmer/kev-0.8b@bf75a6a8848ea6960ff2ed108d9ed44c2941174f`, `--device cuda`, `float16`, `:8009`, warm avg `153.7 ms`).
- **HA placement:** Reserve `pve-005` for `Kev-0.8B` + light utility guests; keep heavy HA failover rules pinned to core nodes.

#### 3-to-5 node demand / maintenance scaling policy

- **Quorum math:** With all 5 nodes + QDevice (`4` votes) online, total votes = `9` (odd), quorum = `5`. With 3 core nodes + QDevice online, total votes = `7` (odd), quorum = `4` — tolerating 3 offline/failed votes cleanly. If a new node joins after QDevice was set up, sync `/etc/corosync/qdevice/net/nssdb` from `pve-001` and enable `corosync-qdevice.service`.
- **Power-on order:** Ensure TrueNAS (`172.16.0.236`) NFS exports are reachable **before** starting HA guests on woken nodes (booting PVE ahead of NFS can push HA resources to `error`, requiring `ha-manager set <sid> --state disabled` → `started`).
- **Shutdown policy:** Keep HA `shutdown_policy=freeze`; drain or stop non-HA guests (`pve-005` hosts CT `234` on `local-lvm`) before powering off a node via WoL/maintenance scripts (`deploy/setup/misc/cluster/default.wol.macs`).

Orchestration entrypoints:

- `deploy/toolkit.sh` → `deploy/proxmox.sh` (setup-node, setup-cluster-ha, setup-monitoring, start/stop-cluster, …)
- Node bootstrap: `deploy/setup/setup-pve-node.sh` (**19** steps; QDevice client + softdog in step 18; node-exporter in step 19)
- Monitoring: `./deploy/proxmox.sh setup-monitoring` → CT 231; Grafana via `papita-qdevice-grafana.sh` on `.99`

Cursor MCP: `proxmox-ve`, `pfsense`, `truenas`, `openwrt` under `mcp/` — not for `pvecm` / WoL / sensors.

---

## 4. HA, QDevice, and fencing

### 4.1 Design goals

- Shared-disk HA for guests whose disks live on **TrueNAS NFS** (`truenas-nfs-main`).
- Quorum tie-breaker via **external QDevice** (not a PVE node, not TrueNAS).
- Watchdog fencing (`softdog`) prepared on nodes (setup step 18) before HA resources.

Config overlays:

- `deploy/setup/misc/cluster/default.qdevice.host` → **`172.16.0.99`**
- `deploy/setup/misc/cluster/default.truenas.nfs.env` → NFS IDs, `HA_GROUP_NAME`, `HA_NODES`
- Apply: `./deploy/proxmox.sh setup-cluster-ha --ip-address <online-node>` → `papita-cluster-quorum-ha.sh`

### 4.2 QDevice

| Item      | Value                                                   |
| --------- | ------------------------------------------------------- |
| Host      | `172.16.0.99`                                           |
| Service   | `corosync-qnetd`                                        |
| Bootstrap | `deploy/setup/misc/cluster/qdevice-server-bootstrap.sh` |
| Clients   | `corosync-qdevice` on each PVE node                     |

**Do not** run QDevice on TrueNAS (`172.16.0.236`). TrueNAS is NFS (and Scrutiny) only. The QDevice Pi may also host Grafana with cgroup/nice guardrails so `corosync-qnetd` stays privileged.

Quorum math (3 PVE + QDevice): 4 votes → quorum 3 → cluster stays quorate with **2 PVE nodes + QDevice**. Confirm live with SSH `pvecm status` (REST `pve_cluster_health` is approximate only).

### 4.3 HA group

| Setting                     | Value (from `default.truenas.nfs.env`)                                                                                      |
| --------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| Rule / group name           | `papita-ha`                                                                                                                 |
| `HA_NODES`                  | `pve-001,pve-002,pve-003,pve-004`                                                                                           |
| `HA_AUTO_ENROLL_NFS_GUESTS` | `0`                                                                                                                         |
| `HA_SHUTDOWN_POLICY`        | `freeze` — HA guests are not recovered elsewhere on node shutdown/reboot; required by MCP power tools (`pve_get_ha_status`) |

Auto-enroll is **off**: guests on `local` / `local-lvm` (`CT 232` `papita-lab-runner`, `VM 242` `k8s-cp-01`) must **not** be HA-enrolled while disks remain node-local.

---

## 5. Guests (non-k8s keepers & inventory)

| VMID | Name                 | Type | Node      | Storage            | HA                     | Notes                                                                                    |
| ---- | -------------------- | ---- | --------- | ------------------ | ---------------------- | ---------------------------------------------------------------------------------------- |
| 230  | `misc-core-postgres` | LXC  | `pve-001` | `truenas-nfs-main` | Yes (`max_relocate=3`) | Core Postgres 18 (`2c / 4 GiB`, `172.16.20.10`, Terraform `stacks/misc-core`)            |
| 231  | `k8s-monitor`        | LXC  | `pve-001` | `truenas-nfs-main` | Yes (`max_relocate=3`) | Prometheus + Alertmanager (`4c / 8 GiB`, `172.16.20.11`, Terraform `stacks/k8s-monitor`) |
| 232  | `papita-lab-runner`  | LXC  | `pve-001` | `local-lvm`        | No                     | Self-hosted GitHub Actions runner (`2c / 2 GiB`, `172.16.20.12`, unmanaged)              |

_(Retired and removed: VM `100` `pfSense-FW001`, VM `101` `Fedora-Testing`, and unused VM `1001`. Kubernetes guests `242+` are managed via Terraform in `papita-terraform-proxmox-lab` `stacks/k8s-ha`.)_

---

## 6. TrueNAS and PVE storage

### 6.1 TrueNAS pools

| Pool                | Role                         | Topology (data)                                                                                             | Approx raw size |
| ------------------- | ---------------------------- | ----------------------------------------------------------------------------------------------------------- | --------------- |
| `main_data_storage` | PVE NFS / shared HA capacity | **`mirror-0`** USB `sdf`+`sdg` (≈3.6 TiB) **+** **`mirror-1`** ATA/internal `sdb`+`sde` (≈1.8 TiB), striped | ≈5.4 TiB        |
| `core-components`   | NAS system / apps            | Two-disk stripe `sdc`+`sdd`, no mirror                                                                      | ≈0.45 TiB       |

**History (brief):** former pool `misc_data_storage` was destroyed; its disks became `mirror-1` on `main_data_storage`. CT template data was migrated under `main_data_storage/ct-templates`.

### 6.2 NFS exports (TrueNAS → PVE)

Server: **`172.16.0.236`**. Options (PVE): `vers=4.1,hard,nconnect=4`.

| Export path                           | PVE storage ID      | Content                      | Purpose                                             |
| ------------------------------------- | ------------------- | ---------------------------- | --------------------------------------------------- |
| `/mnt/main_data_storage`              | `truenas-nfs-main`  | `images,rootdir`             | VM / LXC disks (HA-capable)                         |
| `/mnt/main_data_storage/ct-templates` | `truenas-nfs-media` | `iso,vztmpl,import,snippets` | ISOs, CT templates, OCI import, cloud-init snippets |
| `/mnt/main_data_storage/logs`         | `truenas-nfs-logs`  | `backup`                     | Backup / dump target                                |

Source of truth for IDs and content types: `deploy/setup/misc/cluster/default.truenas.nfs.env`.

**NFS client ACL (live 2026-09-23):** `pve-003` (`172.16.0.103`) can mount and write `truenas-nfs-main` (verified). Prefer allowing the full LAN `172.16.0.0/16` (or explicit `.101`–`.104`) on TrueNAS NFS shares.

### 6.3 Node-local storage

| Storage     | Type              | Content                    | Shared |
| ----------- | ----------------- | -------------------------- | ------ |
| `local-lvm` | LVM-thin          | `images,rootdir`           | No     |
| `local`     | dir `/var/lib/vz` | `iso,vztmpl,import,backup` | No     |

Use local for OS install scratch and for guests that must not migrate (`CT 232` `papita-lab-runner`, `VM 242` `k8s-cp-01`). Prefer `truenas-nfs-media` for ISO/CT/OCI library; prefer `truenas-nfs-main` for HA volume disks.

### 6.4 Cursor MCP (TrueNAS)

Package `mcp/truenas-mcp` — pool/dataset/NFS reads and gated writes. Does **not** register `pvesm` storage; cluster attach remains `papita-cluster-quorum-ha.sh` / `pvesm add nfs`.

---

## 7. How the pieces connect

1. **LAN** (`vmbr0` / `172.16.0.0/16`): PVE nodes, TrueNAS NFS, corosync, OpenWrt gateway.
2. **Shared storage path:** TrueNAS ZFS `main_data_storage` → NFS exports → PVE storage IDs → guest disks / media.
3. **HA path:** QDevice (`172.16.0.99`) + softdog + NFS on `truenas-nfs-main` + HA rule `papita-ha`.
4. **Remote access:** Tailscale via OpenWrt subnet routes (and/or node Tailscale from setup steps 8–9 / 17).
5. **Metrics:** Prometheus/Alertmanager on CT 231; Grafana on QDevice Pi; PVE node-exporter `:9100` (setup step 19).

---

## 8. Last verified state (live)

Re-checked against Proxmox REST APIs on **2026-12-04** (`proxmox-ve-mcp`), with live migration & ACL updates on **2026-12-06** tracked in **[MIGRATION-STATE.md](./MIGRATION-STATE.md)**. Historical storage cutover log from `2026-09-19` is preserved in §9.

### 8.1 Cluster / guests

| Check                | Result                                                                                                                                             |
| -------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| Cluster              | `pvecm-oldtimers`, **3** nodes, **quorate** (`quorate=1` via `/cluster/status`)                                                                    |
| Nodes online         | `pve-001` `.101` (`12c / 31.04 GiB`), `pve-002` `.102` (`16c / 31 GiB`), `pve-003` `.103` (`16c / 31.09 GiB`), `pve-004` `.104` (`8c / 31.03 GiB`) |
| Keepers on `pve-001` | `CT 230` (`misc-core-postgres`), `CT 231` (`k8s-monitor`), `CT 232` (`papita-lab-runner`)                                                          |
| Retired guests       | `VM 100` (`pfSense-FW001`), `VM 101` (`Fedora-Testing`) absent                                                                                     |

True `pvecm` / QDevice vote detail still requires SSH (`pvecm status`) — not fully exposed on REST.

### 8.2 PVE storage (active)

| Storage ID          | Type    | Export / path                           | Content                    | Shared | `pve-001` status                                              |
| ------------------- | ------- | --------------------------------------- | -------------------------- | ------ | ------------------------------------------------------------- |
| `truenas-nfs-main`  | nfs     | `172.16.0.236:/mnt/main_data_storage`   | `images,rootdir`           | yes    | active; ≈**5.31 TiB** free (capacity snapshot; re-check live) |
| `truenas-nfs-media` | nfs     | `…:/mnt/main_data_storage/ct-templates` | `iso,vztmpl,import`        | yes    | active; ≈124 MiB used (CT template)                           |
| `truenas-nfs-logs`  | nfs     | `…:/mnt/main_data_storage/logs`         | `backup`                   | yes    | active                                                        |
| `local-lvm`         | lvmthin | (per node)                              | `images,rootdir`           | no     | —                                                             |
| `local`             | dir     | `/var/lib/vz`                           | `iso,vztmpl,import,backup` | no     | —                                                             |

**Retired IDs confirmed absent:** `truenas-nfs-misc-*`, `truenas-nfs-templates`, `truenas-nfs-oci`.

### 8.3 TrueNAS pools / NFS

| Check               | Result                                                                                     |
| ------------------- | ------------------------------------------------------------------------------------------ |
| `misc_data_storage` | **Gone** (destroyed)                                                                       |
| `main_data_storage` | ONLINE / healthy; **mirror-0** USB (`sdf`+`sdg`) + **mirror-1** ATA/internal (`sdb`+`sde`) |
| `core-components`   | ONLINE / healthy; two-disk stripe (`sdc`+`sdd`), no mirror                                 |
| Pool size           | ≈5.44 TiB raw (API `size` ≈ 5.98×10¹² bytes)                                               |
| Datasets            | `ct-templates` (~124 MiB), `logs`, `oci-images` (empty placeholder)                        |
| NFS exports         | `/mnt/main_data_storage`, `…/ct-templates`, `…/logs`                                       |
| NFS hosts ACL       | `.101`–`.104` usable (write verified on `.103` 2026-09-23)                                 |

Repo overlay matches live IDs: `deploy/setup/misc/cluster/default.truenas.nfs.env`.

---

## 9. Change log (storage / HA cutover)

Work performed to reach the state in §8. Guests **100/101 were not migrated**; no HA enroll of local-lvm VMs.

### 9.1 Before → after

| Area                             | Before                                                                                                       | After (current)                                                                                    |
| -------------------------------- | ------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------- |
| TrueNAS data pools for PVE       | `main_data_storage` (~3.5 TiB usable, single 4 TB mirror) **+** `misc_data_storage` (~1.76 TiB, 2 TB mirror) | **Only** `main_data_storage` with **two** striped mirrors (~5.3 TiB usable on PVE)                 |
| Misc pool disks                  | `sde` + `sdc` in `misc_data_storage`                                                                         | Same pair as **`mirror-1`** on `main_data_storage` (live names 2026-12-22: `sdb`+`sde`)            |
| PVE volume NFS                   | `truenas-nfs-main` + separate misc volume store (`truenas-nfs-misc-images`, content later `images,rootdir`)  | **`truenas-nfs-main` only** for VM/LXC volumes (grown with pool)                                   |
| PVE media NFS                    | Split: misc ISO / templates / OCI / logs IDs; then temporary `truenas-nfs-templates` + `truenas-nfs-oci`     | **`truenas-nfs-media`** (`iso,vztmpl,import`) + **`truenas-nfs-logs`**                             |
| CT template                      | On `misc_data_storage/ct-templates`                                                                          | On `main_data_storage/ct-templates` (ZFS local replication); still visible via `truenas-nfs-media` |
| `truenas-nfs-main` free (approx) | ~3.5 TiB                                                                                                     | **~5.31 TiB** (validated)                                                                          |

### 9.2 Steps executed (ordered)

1. **Mirror attach (misc):** attached unused 2 TB disk to single-disk `misc_data_storage` → 2-way mirror (`sde`+`sdc`).
2. **Enable volumes on misc NFS:** PVE `truenas-nfs-misc-images` content `iso` → `images,rootdir` (later superseded by pool merge).
3. **Pool merge into main:**
   - Replicated `misc_data_storage/ct-templates` → `main_data_storage/ct-templates` (`replication.run_onetime` / local push).
   - Removed PVE storages `truenas-nfs-misc-{images,templates,oci,logs}`.
   - Deleted misc NFS shares; **destroyed** `misc_data_storage`.
   - Extended `main_data_storage` with new **MIRROR** vdev (`sde`,`sdc`) via `pool.update`.
4. **Repoint media under main:** created NFS + PVE storages for templates/OCI/logs on `main_data_storage`; fixed `maproot_user=root` / `maproot_group=wheel` for nested shares.
5. **Combine media stores:** removed `truenas-nfs-templates` + `truenas-nfs-oci`; added **`truenas-nfs-media`** on `/mnt/main_data_storage/ct-templates` with `iso,vztmpl,import`; dropped unused OCI NFS share.
6. **Repo sync:** updated `default.truenas.nfs.env` share table to `truenas-nfs-main` / `truenas-nfs-media` / `truenas-nfs-logs`.

### 9.3 Intentionally unchanged

- Cluster membership (still 4 nodes).
- pfSense / Fedora disk placement (`local-lvm`).
- `HA_AUTO_ENROLL_NFS_GUESTS=0`.
- QDevice host file (`172.16.0.99`).
- NFS host ACL: `.103` (`pve-003`) write-verified on `truenas-nfs-main` (2026-09-23).
- Cloud-init QEMU template: VMID **9000** `debian-13-genericcloud` on `truenas-nfs-main`; snippets enabled on `truenas-nfs-media`.

---

## 10. Operational notes

| Topic                    | Guidance                                                                                                                                                                                                                                                                                           |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Apply NFS/HA overlays    | `./deploy/proxmox.sh setup-cluster-ha --ip-address 172.16.0.101`                                                                                                                                                                                                                                   |
| True quorum              | SSH `pvecm status` — not REST alone                                                                                                                                                                                                                                                                |
| Enroll HA guest          | Disks on `truenas-nfs-main` first; leave `HA_AUTO_ENROLL_NFS_GUESTS=0` unless intentional                                                                                                                                                                                                          |
| Expand capacity          | Grow `main_data_storage` (larger disks / add vdevs); do not split “free space” across pools via quotas                                                                                                                                                                                             |
| QDevice vs NFS           | Separate hosts: `.99` (qnetd + Grafana) vs `.236` (TrueNAS NFS)                                                                                                                                                                                                                                    |
| barely-ai-agent          | `172.16.0.105` — Qwen `:8080` + Kev `:8009` (Bearer). Host nftables: LAN `172.16.0.0/16` + Tailscale `100.64.0.0/10` only; outbound WAN OK. OpenWrt: no WAN DNAT, TS↔LAN forward; `openwrt-mcp` agent on `openwrt-pi`. Vendored: `deploy/setup/misc/barely-ai/`. Snapshots on `/mnt/ai-snapshots`. |
| Diagrams / deep runbooks | [Diagrams.drawio](./Diagrams.drawio), [TIPSNTRICKS.md](./TIPSNTRICKS.md), [MIGRATION-STATE.md](./MIGRATION-STATE.md)                                                                                                                                                                               |

---

## 11. Out of scope for this document

- Full pfSense firewall rule inventory (use pfSense UI / `pfsense-mcp` policy docs).
- Ceph OSD layout (not the HA shared path for this lab’s NFS design).
- Step-by-step node bootstrap (see `deploy/docs/setup-pve-node.usage.txt` and setup script).
- Secret material (`mcp.json` tokens, API keys) — never commit.

---

_Last live validation: 2026-12-04 via Proxmox REST (`proxmox-ve-mcp`). Re-check `pvecm status` and NFS host ACLs after membership or share changes._
