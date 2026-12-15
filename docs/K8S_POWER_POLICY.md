# Lab Shutdown Workaround (TrueNAS) & Kubernetes Startup Policy

This document defines the operational policy for:

1. **TrueNAS shutdown workaround** in the scheduled power-off/on cycle (`papita-lab-power.sh`).
2. **Kubernetes (k8s) cluster startup policy** once Proxmox VE (PVE) and HA are enabled.

---

## 1. TrueNAS No-Autostart Workaround

### Problem

TrueNAS (`172.16.0.236`) cannot start automatically (Wake-on-LAN / unattended power-on is unavailable or unreliable on the NAS hardware). In the previous scheduled power-off policy (`papita-lab-power.sh off`), TrueNAS was shut down at 23:00 (`America/Bogota`), causing the 07:00 `papita-lab-power.sh on` run to stall or fail waiting for `172.16.0.236:2049` before waking PVE nodes.

### Policy & Workaround

1. **Keep TrueNAS online during scheduled nightly power-off (default)**:
   - `PAPITA_SHUTDOWN_TRUENAS` defaults to `false` in `deploy/setup/misc/cluster/papita-lab-power.sh`.
   - At 23:00, `papita-lab-power.sh off` suspends `barely-ai`, cleanly stops all guests (`pvenode stopall`) while quorate, powers off `pve-003`, `pve-004`, and `pve-001`, and **skips** `shutdown_truenas`.
   - With all PVE nodes off, TrueNAS has zero active NFS clients and remains idle (allowing overnight ZFS scrubs/snapshots).
   - At 07:00, `papita-lab-power.sh on` detects `172.16.0.236:2049` is already up and immediately wakes the PVE nodes so `truenas-nfs-main` mounts cleanly at boot.
2. **Explicit cold shutdown (`--with-truenas`)**:
   - When a full cold-off is required (e.g., maintenance or power outage), pass `--with-truenas` (or set `PAPITA_SHUTDOWN_TRUENAS=true`).
   - On subsequent power-on, `cmd_on` supports an optional out-of-band hook `PAPITA_TRUENAS_POWER_ON_CMD` (e.g., smart plug or IPMI command). If unset and WoL fails, `cmd_on` aborts with a clear error unless `PAPITA_TRUENAS_ALLOW_OFFLINE_ON_WAKE=true` is explicitly set.

---

## 2. Kubernetes Cluster Startup Policy (Post-PVE & HA)

### Goal

Ensure the k8s cluster (`k8s-cp-01` VMID `242`, workers `245`, `246`, API VIP `172.16.30.10:6443`) starts **only after** shared storage, PVE quorum, and PVE HA are healthy, and in dependency order (control plane before workers).

### Preconditions (Gates)

`papita-lab-power.sh k8s-start` (also invoked automatically at the end of `papita-lab-power.sh on` unless `--skip-k8s` or `PAPITA_START_K8S=false` is set) enforces:

1. **TrueNAS NFS reachable**: `172.16.0.236:2049` must answer TCP checks (prevents NFS-backed PV/CSI mounts from hanging).
2. **PVE REST API reachable**: Connects to the first available host in `PVE_API_HOSTS` (`172.16.0.101,172.16.0.103,172.16.0.104`) using `/etc/papita/pve-api.token`.
3. **PVE Quorum & HA Active**: Polls `/cluster/status` (`quorate == 1`) and `/cluster/ha/status/current` (at least `PAPITA_K8S_MIN_ACTIVE_LRMS` active LRMs, default `2`) up to `PAPITA_K8S_HA_WAIT_SEC` (default `180s`), and verifies `ha.shutdown_policy == freeze`.
4. **Shared Storage Available**: Polls `/cluster/resources?type=storage` until `PAPITA_K8S_REQUIRED_STORAGE` (`truenas-nfs-main`) reports `status == "available"`.

### Ordered Startup Sequence

1. **Control Plane (`PAPITA_K8S_CP_VMIDS`, default `242`)**:
   - If the VM is HA-managed (`vm:<id>` in `/cluster/ha/resources`), ensures its requested HA state is `started` (`PUT /cluster/ha/resources/vm:<id> state=started`).
   - If non-HA, starts it via `POST /nodes/{node}/qemu/{vmid}/status/start`.
2. **API Readiness Gate**:
   - Waits for the k8s API VIP (`PAPITA_K8S_API_HOST=172.16.30.10`, `PAPITA_K8S_API_PORT=6443`, `/readyz == ok`) up to `PAPITA_K8S_API_WAIT_SEC` (default `180s`) before starting workers.
3. **Worker Nodes (`PAPITA_K8S_WORKER_VMIDS`, default `245,246`)**:
   - Ensures each worker VM is `started` (via HA requested state or QEMU start).
4. **Post-Boot Pod Stabilization (`k8s-stabilize`, automatic unless `--skip-k8s-stabilize` or `PAPITA_STABILIZE_K8S=false`)**:
   - Uses pure `curl` + `jq` against `PAPITA_K8S_API_URL` (`https://172.16.30.10:6443`) with `/etc/papita/k8s-maintenance.token` (from `k8s-maintenance-rbac.yaml`, no `kubectl` required on the QDevice Pi).
   - **Node readiness gate**: Polls `/api/v1/nodes` up to `PAPITA_K8S_NODES_WAIT_SEC` (`240s`) until all expected nodes (`k8s-cp-01` + workers) report `Ready=True`.
   - **Uncordon Ready nodes**: Patches any `Ready` node left `unschedulable: true` back to schedulable.
   - **Wave-ordered zombie pod purge**: After `PAPITA_K8S_POD_SETTLE_SEC` (`20s`), purges controller-owned (non-static-mirror) pods stuck in `Unknown`, `NodeLost`, `Shutdown`, `UnexpectedAdmissionError`, `ContainerStatusUnknown`, or `Terminating` older than `PAPITA_K8S_TERMINATING_GRACE_SEC` (`60s`), using `?gracePeriodSeconds=0` for dead/zombie states so StatefulSets (e.g. `argocd-application-controller-0`) and ReplicaSets recreate immediately. Waves execute in dependency order:
     1. `kube-system`, `metallb-system`, `ingress-nginx`
     2. `argocd`, `external-secrets`, `cert-manager`
     3. Remaining workload namespaces (`piggies-vetpharma`, `monitoring`, etc.)
   - **Critical namespace readiness gate**: Polls `PAPITA_K8S_CRITICAL_NAMESPACES` (`metallb-system,ingress-nginx,argocd,piggies-vetpharma`) up to `PAPITA_K8S_STABILIZE_WAIT_SEC` (`300s`) until all non-Job pods are `Running` with every container `ready == true` (running a second purge pass if late-booting workers surface additional `Unknown` pods).
   - **Ingress VIP gate**: Verifies TCP reachability on `PAPITA_K8S_INGRESS_VIP:PAPITA_K8S_INGRESS_PORT` (`172.16.30.50:443`) up to `PAPITA_K8S_INGRESS_WAIT_SEC` (`120s`).

> [!TIP]
> **Preventive hardening on K8s nodes**: `kubelet-config` currently has `shutdownGracePeriod: 0s` and `shutdownGracePeriodCriticalPods: 0s`, which leaves pods in `Unknown` on ACPI power-off. Setting `shutdownGracePeriod: 30s` and `shutdownGracePeriodCriticalPods: 10s` on kubelet reduces (and `k8s-stabilize` self-heals any remaining) post-boot zombie pods.

---

## 3. Usage & Verification

```bash
# Dry-run the morning power-on + k8s startup + pod stabilization sequence
/usr/local/sbin/papita-lab-power.sh on --dry-run

# Dry-run the nightly power-off (TrueNAS stays up)
/usr/local/sbin/papita-lab-power.sh off --dry-run

# Start k8s cluster standalone once PVE & HA are already up
/usr/local/sbin/papita-lab-power.sh k8s-start --dry-run

# Run post-boot pod stabilization standalone (requires /etc/papita/k8s-maintenance.token)
/usr/local/sbin/papita-lab-power.sh k8s-stabilize --dry-run

# Force full cold-off including TrueNAS
/usr/local/sbin/papita-lab-power.sh off --with-truenas
```

> [!NOTE]
> Deploy updates to the QDevice host (`172.16.0.99`) with:
> `ssh root@172.16.0.99 'bash -s' < deploy/setup/misc/cluster/papita-install-lab-power.sh`
