# TrueNAS MCP Server

[Model Context Protocol](https://modelcontextprotocol.io/) server for **TrueNAS SCALE** (25.04+) using the **WebSocket JSON-RPC API** (`wss://host/websocket`).

Designed for the papita-proxmox-lab homelab: NFS storage for Proxmox HA on `pvecm-oldtimers`, **Scrutiny** on the NAS, and **Uptime Kuma** on the PVE cluster.

## Quick start

From the **repo root**:

```bash
./deploy/mcp.sh install --server truenas-mcp
./deploy/mcp.sh cursor-sync
```

Edit `~/.cursor/mcp.json` → set `TRUENAS_API_KEY` (TrueNAS UI → user icon → **My API Keys**).

Reload Cursor. In Settings → MCP, confirm `truenas` is green.

```bash
./deploy/mcp.sh smoke --server truenas-mcp
./deploy/mcp.sh smoke --server truenas-mcp --extended
```

**Basic smoke (~18 checks):** config, auth, system, pools, alerts, NFS, SMART, alert policies, apps (Scrutiny), datasets, disks, jobs, scrubs.

**Extended (`--extended`, +9 checks):** disk temperature, reporting graph, MCP tool wrappers.

See [docs/SMOKE_TESTS.md](./docs/SMOKE_TESTS.md) for the full matrix.

## Configuration

| Variable                        | Default                                         | Description                                            |
| ------------------------------- | ----------------------------------------------- | ------------------------------------------------------ |
| `TRUENAS_HOST`                  | _(required)_                                    | Hostname or IP (e.g. `192.0.2.10` or Tailscale DNS)  |
| `TRUENAS_PORT`                  | `443`                                           | HTTPS/WSS port                                         |
| `TRUENAS_API_KEY`               | _(required)_                                    | API key from TrueNAS UI                                |
| `TRUENAS_VERIFY_SSL`            | `true`                                          | Set `false` only for trusted-LAN self-signed certs     |

> **Upgrade note:** older releases defaulted `TRUENAS_VERIFY_SSL` to `false`. If your
> Cursor `mcp.json` omits the variable, TLS verification is now **on**. Keep
> `"TRUENAS_VERIFY_SSL": "false"` explicitly while the NAS still uses a self-signed cert.
| `TRUENAS_WS_PATH`               | `/websocket`                                    | WebSocket path (`/api/v2.0/websocket` on older builds) |
| `TRUENAS_WS_PING_INTERVAL_SEC`  | `30`                                            | WebSocket keepalive ping interval (`0` disables)       |
| `TRUENAS_LAB_HA_POOL_NAME`      | `main_data_storage`                             | Expected HA ZFS pool                                   |
| `TRUENAS_LAB_NFS_EXPORT`        | `/mnt/main_data_storage`                        | NFS export path                                        |
| `TRUENAS_LAB_SCRUTINY_APP_NAME` | `scrutiny`                                      | Scrutiny app name in `app.query`                       |
| `TRUENAS_LAB_PVE_NODES`         | `pve-001=192.0.2.11,…,pve-004=192.0.2.14`     | `node=IP` pairs to name NFS clients                    |
| `TRUENAS_LAB_CONFIG_FILE`       | _(optional)_                                    | Path to `default.truenas.nfs.env` overlay              |
| `TRUENAS_LOG_LEVEL`             | `INFO`                                          | stderr JSON log level                                  |
| `TRUENAS_SSH_USER`              | _(optional)_                                    | NAS SSH username; set with `TRUENAS_SSH_IDENTITY_FILE` |
| `TRUENAS_SSH_IDENTITY_FILE`     | _(optional)_                                    | Private key path; never logged                         |
| `TRUENAS_SSH_HITL`              | `true`                                          | Human approval for SSH exec; `false` disables extra gate |
| `TRUENAS_SSH_STRICT_HOST_KEY`   | `true`                                          | Require a pinned `known_hosts` entry                   |

**Security:** Always use `wss://`. TrueNAS revokes API keys sent over plain HTTP.

## Read tools (v1 + v1.1)

| Tool                          | TrueNAS method(s)                               | Purpose                                          |
| ----------------------------- | ----------------------------------------------- | ------------------------------------------------ |
| `truenas_get_system_info`     | `system.info`, `system.state`                   | Version, uptime, middleware state                |
| `truenas_check_api_key`       | `system.state`, `system.info`                   | Auth validation + session metadata               |
| `truenas_list_alerts`         | `alert.list`                                    | Active alerts                                    |
| `truenas_list_alert_policies` | `alert.list_policies`                           | Alert notification policies                      |
| `truenas_list_pools`          | `pool.query`                                    | ZFS pool health                                  |
| `truenas_list_datasets`       | `pool.dataset.query`                            | Dataset space / mount points                     |
| `truenas_list_disks`          | `disk.query`, `disk.temperature_alerts`, `disk.temperatures` | Disk inventory + thermal alerts             |
| `truenas_list_smart_results`  | `smart.test.results`, or DHM fallback on SCALE 25.10 | SMART tests / DHM fallback                    |
| `truenas_get_reporting_data`  | `reporting.get_data`                            | CPU/memory/disk graphs                           |
| `truenas_list_apps`           | `app.query`                                     | Scrutiny + Tailscale inventory                   |
| `truenas_list_jobs`           | `core.get_jobs`                                 | Scrubs, replication, updates                     |
| `truenas_list_nfs_shares`     | `sharing.nfs.query`                             | NFS exports; lab HA path validation              |
| `truenas_list_nfs_clients`    | `nfs.get_nfs3_clients` / `nfs.get_nfs4_clients` | Connected clients → PVE nodes; NAS shutdown gate |
| `truenas_list_scrub_tasks`    | `pool.scrub.query`                              | Scrub schedules                                  |
| `truenas_system_summary`      | _(aggregate)_                                   | Operator dashboard                               |
| `truenas_run_smoke_tests`     | _(smoke)_                                       | Post-install verification                        |

## Write tools (v2, gated)

All write tools require **`confirm=true`**.

| Tool                       | TrueNAS method        | Purpose                  |
| -------------------------- | --------------------- | ------------------------ |
| `truenas_create_dataset`   | `pool.dataset.create` | Create ZFS dataset       |
| `truenas_delete_dataset`   | `pool.dataset.delete` | Delete ZFS dataset (`confirm=true`; refuses pool roots and NFS-exported datasets) |
| `truenas_update_nfs_share` | `sharing.nfs.update`  | Enable/disable NFS share |
| `truenas_dismiss_alert`    | `alert.dismiss`       | Dismiss active alert     |
| `truenas_start_scrub`      | `pool.scrub.scrub`    | Start a pool scrub (`START` only; does not wait) |

## Power tools (destructive — [MCP_POWER_PLAN.md](../../docs/MCP_POWER_PLAN.md))

| Tool               | TrueNAS method    | Guards                                                                                                                                                                                                                                                   |
| ------------------ | ----------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `truenas_shutdown` | `system.shutdown` | `confirm` + `reason`; refuses on NFS clients outside `expected_clients` or a running scrub/resilver/replication/OS-update job (`force` overrides); `delay_s`; `plan_only`; on a dropped connection it reconnects to confirm the pending job (`verified`) |
| `truenas_reboot`   | `system.reboot`   | Same as `truenas_shutdown`                                                                                                                                                                                                                               |

## Supervised SSH tools

SSH is optional. Commands are allowlisted, parsed without a shell, and executed with BatchMode key auth.

| Tool                 | Class       | Guards |
| -------------------- | ----------- | ------ |
| `truenas_ssh_status` | read        | Reports whether SSH is configured; does not connect |
| `truenas_ssh_plan`   | read        | Classifies the command and returns `plan_digest`; does not connect |
| `truenas_ssh_exec`   | destructive | `plan_only` or `confirm=true` + `reason` + matching one-time `plan_digest` (5 min TTL); Cursor hooks ask unless `TRUENAS_SSH_HITL=false` |

Call `truenas_ssh_plan` first. Each `plan_digest` is valid for one exec and expires after 5 minutes. SSH ignores user OpenSSH config (`-F /dev/null`). Raw shell SSH to the NAS is blocked by `.cursor/hooks/truenas-ssh-guard.py`. The hook recognizes the NAS from `TRUENAS_HOST`, `TRUENAS_SSH_USER`, `TRUENAS_SSH_IDENTITY_FILE`, or a remote hostname containing `truenas`. PVE NFS mount paths such as `truenas-nfs-main` are not treated as NAS SSH. If the hook process has no `TRUENAS_HOST`, it reads that value from gitignored local MCP config or `.env`.

TrueNAS is reachable only through the LAN router guest on the entry PVE node, so in a full-lab shutdown call `truenas_shutdown(delay_s≈300, expected_clients=["192.0.2.11"])` **before** `pve_shutdown_node(<entry>, allow_entry_host=true)`. A dropped connection during the call is reported as success (`connection_dropped=true`). The API key needs a role that allows `system.shutdown` ([API_KEY_SETUP.md](./docs/API_KEY_SETUP.md)).

## Lab monitoring split

| Service         | Host                      | MCP / automation                                                                 |
| --------------- | ------------------------- | -------------------------------------------------------------------------------- |
| **Scrutiny**    | TrueNAS app (`scrutiny`)  | `truenas_list_apps`, `truenas_list_smart_results`; WebUI via runbook             |
| **Uptime Kuma** | Proxmox `pvecm-oldtimers` | `proxmox-ve` MCP; `deploy/setup/misc/monitoring/papita_uptime_kuma_bootstrap.py` |

Requirements traceability: [docs/REQUIREMENTS.md](./docs/REQUIREMENTS.md). API key setup: [docs/API_KEY_SETUP.md](./docs/API_KEY_SETUP.md).

## API key setup

1. Log into TrueNAS WebUI.
2. User icon (top-right) → **My API Keys** → **Add**.
3. Name it (e.g. `mcp-cursor-agent`); prefer a dedicated service user with least privilege.
4. Copy the key immediately (shown once).
5. Paste into `~/.cursor/mcp.json` under `mcpServers.truenas.env.TRUENAS_API_KEY`.

## Related lab docs

- [TIPSNTRICKS — TrueNAS NFS + HA](../../docs/TIPSNTRICKS.md)
- [default.truenas.nfs.env](../../deploy/setup/misc/cluster/default.truenas.nfs.env)

## Official alternatives

TrueNAS Labs publishes [truenas/truenas-mcp](https://github.com/truenas/truenas-mcp) (research preview). This package is a papita-native, repo-integrated server aligned with `proxmox-ve-mcp` and `pfsense-mcp` conventions. Do not register both under the same Cursor server id `truenas`.
