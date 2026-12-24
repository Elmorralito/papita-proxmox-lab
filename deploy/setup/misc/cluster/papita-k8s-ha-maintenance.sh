#!/usr/bin/env bash
# Papita: Daily K8s + PVE HA Manager maintenance, cleanup, and keep-alive.
# Supports two execution modes (auto-detected):
#   - local: on a PVE cluster node (uses pvesh, ha-manager, qm, pct).
#   - api:   on an external host such as the QDevice Raspberry Pi (uses PVE REST :8006).
#
# Installed to /usr/local/sbin/papita-k8s-ha-maintenance.sh and scheduled via
# /etc/cron.d/papita-k8s-maintenance.
set -euo pipefail

ENV_FILE="${PAPITA_K8S_MAINT_ENV:-/etc/default/papita-k8s-maintenance}"
if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
fi

# Auto-detect local (PVE node) vs api (e.g., QDevice Raspberry Pi)
if [[ -z "${PVE_EXEC_MODE:-}" ]]; then
    if command -v pvesh >/dev/null 2>&1; then
        PVE_EXEC_MODE="local"
    else
        PVE_EXEC_MODE="api"
    fi
fi

PVE_API_HOSTS="${PVE_API_HOSTS:-172.16.0.101,172.16.0.103,172.16.0.104,172.16.0.105}"
PVE_API_PORT="${PVE_API_PORT:-8006}"
PVE_TOKEN_FILE="${PVE_TOKEN_FILE:-/etc/papita/pve-api.token}"
PVE_INSECURE_TLS="${PVE_INSECURE_TLS:-1}"
PVE_ACTIVE_HOST=""
PVE_API_TOKEN=""

K8S_API_URL="${K8S_API_URL:-https://172.16.30.10:6443}"
K8S_TOKEN_FILE="${K8S_TOKEN_FILE:-/etc/papita/k8s-maintenance.token}"
K8S_MONITOR_CT_VMID="${K8S_MONITOR_CT_VMID:-231}"
K8S_MONITOR_TOKEN_PATH="${K8S_MONITOR_TOKEN_PATH:-/opt/k8s-monitor/secrets/k8s-bearer.token}"
K8S_INSECURE_TLS="${K8S_INSECURE_TLS:-1}"
K8S_HA_SID_REGEX="${K8S_HA_SID_REGEX:-^vm:24[2-9]$}"

ENABLE_PVE_LOCAL_CLEANUP="${ENABLE_PVE_LOCAL_CLEANUP:-1}"
PVE_JOURNAL_VACUUM_TIME="${PVE_JOURNAL_VACUUM_TIME:-7d}"
PVE_DISK_WARN_PCT="${PVE_DISK_WARN_PCT:-85}"

ENABLE_HA_RECOVERY="${ENABLE_HA_RECOVERY:-1}"
# Default off: api-mode tokens often lack VM.Monitor; noisy false WARN otherwise.
ENABLE_VM_GUEST_PING="${ENABLE_VM_GUEST_PING:-0}"
ENABLE_VM_GUEST_CLEANUP="${ENABLE_VM_GUEST_CLEANUP:-0}"

ENABLE_K8S_CHECKS="${ENABLE_K8S_CHECKS:-1}"
ENABLE_K8S_POD_CLEANUP="${ENABLE_K8S_POD_CLEANUP:-1}"
POD_CLEANUP_MIN_AGE_HOURS="${POD_CLEANUP_MIN_AGE_HOURS:-24}"
ENABLE_K8S_UNCORDON_READY="${ENABLE_K8S_UNCORDON_READY:-1}"
STUCK_POD_AGE_MINUTES="${STUCK_POD_AGE_MINUTES:-30}"
ENABLE_FORCE_DELETE_TERMINATING="${ENABLE_FORCE_DELETE_TERMINATING:-0}"

LOG_FILE="${PAPITA_K8S_MAINT_LOG:-/var/log/papita-k8s-maintenance.log}"
LOG_JSONL_FILE="${PAPITA_K8S_MAINT_JSONL:-/var/log/papita-k8s-maintenance.jsonl}"
LAST_OK_FILE="${PAPITA_K8S_MAINT_LAST_OK:-/var/lib/papita/k8s-maintenance.last-ok}"
ENABLE_TRUENAS_LOG_SHIP="${ENABLE_TRUENAS_LOG_SHIP:-1}"
TRUENAS_LOGS_DIR="${TRUENAS_LOGS_DIR:-/mnt/truenas-logs}"
TRUENAS_LOG_RETENTION_DAYS="${TRUENAS_LOG_RETENTION_DAYS:-30}"

LOCK_FILE="${PAPITA_K8S_MAINT_LOCK:-/run/lock/papita-k8s-maintenance.lock}"
FORCE_CLUSTER=0
DRY_RUN=0
WARNINGS=0
ERRORS=0
TRACK_QUORATE="false"
TRACK_HA_COUNT=0
TRACK_K8S_OK="false"
TRACK_DELETED_PODS=0
TRACK_NOT_READY=0
TRACK_UNCORDONED=0
TRACK_STUCK_PODS=0
RUN_STARTED_EPOCH=0

for arg in "$@"; do
    case "$arg" in
        --force-cluster) FORCE_CLUSTER=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help)
            echo "Usage: $0 [--force-cluster] [--dry-run]"
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done

_ts() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

log_info() {
    printf '[%s] [INFO] %s\n' "$(_ts)" "$*"
}

log_warn() {
    WARNINGS=$((WARNINGS + 1))
    printf '[%s] [WARN] %s\n' "$(_ts)" "$*" >&2
}

log_error() {
    ERRORS=$((ERRORS + 1))
    printf '[%s] [ERROR] %s\n' "$(_ts)" "$*" >&2
}

_require_cmd() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error "Required command not found: ${cmd}"
        return 1
    fi
}

_acquire_lock() {
    if command -v flock >/dev/null 2>&1; then
        mkdir -p "$(dirname "$LOCK_FILE")"
        exec 9>"$LOCK_FILE"
        if ! flock -n 9; then
            log_warn "Another maintenance run holds ${LOCK_FILE}; exiting."
            exit 0
        fi
    fi
}

# -----------------------------------------------------------------------------
# PVE transport abstraction (local pvesh vs remote REST :8006)
# -----------------------------------------------------------------------------
_init_pve_api() {
    if [[ "$PVE_EXEC_MODE" == "local" ]]; then
        return 0
    fi
    if [[ ! -s "$PVE_TOKEN_FILE" ]]; then
        log_error "PVE API token file missing or empty: ${PVE_TOKEN_FILE}"
        return 1
    fi
    PVE_API_TOKEN="$(tr -d '\r\n' <"$PVE_TOKEN_FILE")"
    local -a tls_opts=()
    [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)

    local host resp
    IFS=',' read -ra hosts <<<"$PVE_API_HOSTS"
    for host in "${hosts[@]}"; do
        host="${host//[[:space:]]/}"
        [[ -z "$host" ]] && continue
        resp="$(curl -sS --max-time 8 "${tls_opts[@]}" \
            -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
            "https://${host}:${PVE_API_PORT}/api2/json/version" 2>/dev/null || true)"
        if jq -e '.data.version' >/dev/null 2>&1 <<<"$resp"; then
            PVE_ACTIVE_HOST="$host"
            log_info "Connected to PVE API via ${PVE_ACTIVE_HOST}:${PVE_API_PORT}."
            return 0
        fi
    done

    log_error "Could not reach any PVE API host in PVE_API_HOSTS (${PVE_API_HOSTS})."
    return 1
}

_pve_get_json() {
    local api_path="$1"
    if [[ "$PVE_EXEC_MODE" == "local" ]]; then
        pvesh get "$api_path" --output-format json 2>/dev/null || true
        return 0
    fi
    local -a tls_opts=()
    [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
    local resp
    resp="$(curl -sS --max-time 15 "${tls_opts[@]}" \
        -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
        "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path}" 2>/dev/null || true)"
    jq -c '.data // empty' <<<"$resp" 2>/dev/null || true
}

_pve_post() {
    local api_path="$1"
    if [[ "$PVE_EXEC_MODE" == "local" ]]; then
        pvesh create "$api_path" >/dev/null 2>&1
        return $?
    fi
    local -a tls_opts=()
    [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
    local http_code
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "${tls_opts[@]}" \
        -X POST \
        -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
        "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path}" 2>/dev/null || echo "000")"
    [[ "$http_code" == "200" ]]
}

_pve_ha_recover_sid() {
    local sid="$1"
    if [[ "$PVE_EXEC_MODE" == "local" ]]; then
        ha-manager set "$sid" --state started >/dev/null 2>&1
        return $?
    fi
    local -a tls_opts=()
    [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
    local http_code
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "${tls_opts[@]}" \
        -X PUT \
        -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
        --data-urlencode "state=started" \
        "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json/cluster/ha/resources/${sid}" 2>/dev/null || echo "000")"
    [[ "$http_code" == "200" ]]
}

# -----------------------------------------------------------------------------
# Phase 1: Local host cleanup (runs on PVE nodes or QDevice Raspberry Pi)
# -----------------------------------------------------------------------------
run_local_host_cleanup() {
    if [[ "$ENABLE_PVE_LOCAL_CLEANUP" != "1" ]]; then
        log_info "Phase 1 skipped (ENABLE_PVE_LOCAL_CLEANUP=${ENABLE_PVE_LOCAL_CLEANUP})."
        return 0
    fi

    log_info "Phase 1: Local host cleanup on $(hostname -s) (mode=${PVE_EXEC_MODE})..."
    if [[ "$DRY_RUN" == "1" ]]; then
        log_info "[dry-run] Would run journalctl --vacuum-time=${PVE_JOURNAL_VACUUM_TIME} and apt-get clean"
    else
        if command -v journalctl >/dev/null 2>&1; then
            journalctl --vacuum-time="${PVE_JOURNAL_VACUUM_TIME}" >/dev/null 2>&1 || \
                log_warn "journalctl vacuum returned non-zero."
        fi
        if command -v apt-get >/dev/null 2>&1; then
            apt-get clean >/dev/null 2>&1 || log_warn "apt-get clean returned non-zero."
        fi
    fi

    if [[ "$PVE_EXEC_MODE" == "api" ]] && systemctl list-unit-files corosync-qnetd.service >/dev/null 2>&1; then
        if ! systemctl is-active --quiet corosync-qnetd; then
            log_warn "corosync-qnetd is NOT active on $(hostname -s)!"
        else
            log_info "corosync-qnetd service: active (OK)."
        fi
    fi

    local root_pct
    root_pct="$(df -P / | awk 'NR==2 {gsub(/%/, "", $5); print $5}')"
    if [[ -n "$root_pct" && "$root_pct" -ge "$PVE_DISK_WARN_PCT" ]]; then
        log_warn "Root filesystem usage on $(hostname -s) is ${root_pct}% (>= ${PVE_DISK_WARN_PCT}%)."
    else
        log_info "Root filesystem usage on $(hostname -s): ${root_pct:-unknown}%."
    fi
}

# -----------------------------------------------------------------------------
# Phase 2: Cluster quorum & HA manager leader gate
# -----------------------------------------------------------------------------
_cluster_is_quorate() {
    local status_json
    status_json="$(_pve_get_json "/cluster/status")"
    if [[ -z "$status_json" ]] || ! jq -e . >/dev/null 2>&1 <<<"$status_json"; then
        log_error "Failed to query /cluster/status."
        return 1
    fi
    local quorate
    quorate="$(jq -r '([.[] | select(.type == "cluster") | .quorate] | first) // 0' <<<"$status_json")"
    if [[ "$quorate" != "1" ]]; then
        log_error "Proxmox cluster is NOT quorate (quorate=${quorate}); aborting HA/K8s cluster actions."
        return 1
    fi
    TRACK_QUORATE="true"
    local qdev_online
    qdev_online="$(jq -r '([.[] | select(.type == "qdevice") | .online] | first) // "none"' <<<"$status_json")"
    if [[ "$qdev_online" == "0" ]]; then
        log_warn "QDevice is configured but currently offline."
    fi
    log_info "Cluster quorum: OK (qdevice_online=${qdev_online})."
    return 0
}

_should_run_cluster_phases() {
    if [[ "$PVE_EXEC_MODE" == "api" ]]; then
        log_info "Running cluster phases from external host ($(hostname -s)) via PVE API."
        return 0
    fi

    local local_node ha_json active_mgr
    local_node="$(hostname -s)"

    if [[ "$FORCE_CLUSTER" == "1" ]]; then
        log_info "Running cluster phases on ${local_node} (--force-cluster)."
        return 0
    fi

    ha_json="$(_pve_get_json "/cluster/ha/status/current")"
    active_mgr="$(jq -r '([.[] | select(.type == "manager") | .node] | first) // empty' <<<"$ha_json" 2>/dev/null || true)"

    if [[ -z "$active_mgr" ]]; then
        active_mgr="$(_pve_get_json "/cluster/resources?type=node" | \
            jq -r '[.[] | select(.type == "node" and .status == "online") | .node] | sort | first // empty' || true)"
    fi

    if [[ -z "$active_mgr" ]]; then
        log_warn "Could not determine active HA manager node; running cluster phases on ${local_node}."
        return 0
    fi

    if [[ "$active_mgr" != "$local_node" ]]; then
        log_info "Active HA manager is '${active_mgr}' (local='${local_node}'); skipping cluster phases on standby node."
        return 1
    fi

    log_info "Local node '${local_node}' is the active HA manager; proceeding with cluster phases."
    return 0
}

# -----------------------------------------------------------------------------
# Phase 3: PVE HA Manager & K8s VM keep-alive
# -----------------------------------------------------------------------------
run_ha_and_vm_maintenance() {
    log_info "Phase 3: PVE HA Manager & K8s VM keep-alive..."

    local opts_json shutdown_policy
    opts_json="$(_pve_get_json "/cluster/options")"
    shutdown_policy="$(jq -r '.ha.shutdown_policy // "unknown"' <<<"$opts_json" 2>/dev/null || echo "unknown")"
    if [[ "$shutdown_policy" != "freeze" ]]; then
        log_warn "Cluster ha.shutdown_policy is '${shutdown_policy}' (expected 'freeze')."
    else
        log_info "Cluster ha.shutdown_policy: freeze (OK)."
    fi

    local ha_res_json ha_cur_json
    ha_res_json="$(_pve_get_json "/cluster/ha/resources")"
    [[ -z "$ha_res_json" ]] && ha_res_json='[]'
    ha_cur_json="$(_pve_get_json "/cluster/ha/status/current")"
    [[ -z "$ha_cur_json" ]] && ha_cur_json='[]'

    mapfile -t k8s_sids < <(jq -r --arg re "$K8S_HA_SID_REGEX" \
        '.[] | select((.sid | test($re)) or ((.comment // "") | test("k8s|kubernetes"; "i"))) | .sid' \
        <<<"$ha_res_json")

    if [[ ${#k8s_sids[@]} -eq 0 ]]; then
        log_warn "No K8s HA resources matched in /cluster/ha/resources."
        return 0
    fi
    TRACK_HA_COUNT=${#k8s_sids[@]}

    local sid res_req cur_state cur_node crm_state vmid
    local guest_ping_fail=0
    for sid in "${k8s_sids[@]}"; do
        res_req="$(jq -r --arg s "$sid" '.[] | select(.sid == $s) | .state // "started"' <<<"$ha_res_json")"
        cur_state="$(jq -r --arg s "$sid" '.[] | select(.sid == $s) | .state // "unknown"' <<<"$ha_cur_json")"
        crm_state="$(jq -r --arg s "$sid" '.[] | select(.sid == $s) | .crm_state // "unknown"' <<<"$ha_cur_json")"
        cur_node="$(jq -r --arg s "$sid" '.[] | select(.sid == $s) | .node // "unknown"' <<<"$ha_cur_json")"

        log_info "HA ${sid}: node=${cur_node} request=${res_req} state=${cur_state} crm=${crm_state}"

        if [[ "$res_req" == "started" ]] && [[ "$cur_state" == "error" || "$cur_state" == "fence" || "$cur_state" == "stopped" ]]; then
            log_warn "HA ${sid} is in '${cur_state}' (expected started)."
            if [[ "$ENABLE_HA_RECOVERY" == "1" ]]; then
                if [[ "$DRY_RUN" == "1" ]]; then
                    log_info "[dry-run] Would request HA recovery for ${sid} -> started"
                else
                    if _pve_ha_recover_sid "$sid"; then
                        log_info "Requested HA recovery for ${sid} -> started"
                    else
                        log_error "Failed to recover HA resource ${sid}."
                    fi
                fi
            fi
        elif [[ "$res_req" == "started" && "$cur_state" != "started" ]]; then
            log_warn "HA ${sid} non-started state: state=${cur_state} crm=${crm_state}"
        fi

        if [[ "$sid" == vm:* && "$cur_node" != "unknown" ]]; then
            vmid="${sid#vm:}"
            if [[ "$ENABLE_VM_GUEST_PING" == "1" && "$cur_state" == "started" ]]; then
                if ! _pve_post "/nodes/${cur_node}/qemu/${vmid}/agent/ping"; then
                    guest_ping_fail=$((guest_ping_fail + 1))
                fi
            fi

            if [[ "$PVE_EXEC_MODE" == "local" && "$ENABLE_VM_GUEST_CLEANUP" == "1" && "$cur_node" == "$(hostname -s)" && "$cur_state" == "started" ]]; then
                if [[ "$DRY_RUN" == "1" ]]; then
                    log_info "[dry-run] Would prune container images & journal inside local ${sid}"
                else
                    qm guest exec "$vmid" -- /bin/sh -c \
                        'command -v crictl >/dev/null 2>&1 && crictl rmi --prune >/dev/null 2>&1 || true; journalctl --vacuum-time=7d >/dev/null 2>&1 || true' \
                        >/dev/null 2>&1 || log_warn "Guest cleanup exec failed on ${sid}."
                fi
            fi
        fi
    done
    if [[ "$guest_ping_fail" -gt 0 ]]; then
        log_warn "QEMU guest agent ping failed for ${guest_ping_fail}/${TRACK_HA_COUNT} K8s VMs (often missing qemu-guest-agent or VM.Monitor ACL)."
    fi
}
# -----------------------------------------------------------------------------
# Phase 4: Kubernetes cluster health & pod cleanup
# -----------------------------------------------------------------------------
_resolve_k8s_token() {
    if [[ -s "$K8S_TOKEN_FILE" ]]; then
        tr -d '\r\n' <"$K8S_TOKEN_FILE"
        return 0
    fi
    if [[ "$PVE_EXEC_MODE" == "local" ]] && command -v pct >/dev/null 2>&1 && [[ "$(pct status "$K8S_MONITOR_CT_VMID" 2>/dev/null || true)" == *running* ]]; then
        local ct_tok
        ct_tok="$(pct exec "$K8S_MONITOR_CT_VMID" -- cat "$K8S_MONITOR_TOKEN_PATH" 2>/dev/null | tr -d '\r\n' || true)"
        if [[ -n "$ct_tok" ]]; then
            printf '%s' "$ct_tok"
            return 0
        fi
    fi
    return 1
}

_k8s_curl() {
    local method="$1"
    local path="$2"
    local token="$3"
    local -a tls_opts=()
    if [[ "$K8S_INSECURE_TLS" == "1" ]]; then
        tls_opts=(-k)
    fi
    curl -sS --max-time 15 "${tls_opts[@]}" \
        -X "$method" \
        -H "Authorization: Bearer ${token}" \
        -H "Accept: application/json" \
        "${K8S_API_URL}${path}"
}

run_k8s_maintenance() {
    if [[ "$ENABLE_K8S_CHECKS" != "1" ]]; then
        log_info "Phase 4 skipped (ENABLE_K8S_CHECKS=${ENABLE_K8S_CHECKS})."
        return 0
    fi

    log_info "Phase 4: Kubernetes cluster health & cleanup (${K8S_API_URL})..."

    local token=""
    if ! token="$(_resolve_k8s_token)"; then
        log_warn "No K8s bearer token found (${K8S_TOKEN_FILE}); skipping K8s API checks."
        return 0
    fi

    local healthz readyz etcdz
    healthz="$(_k8s_curl GET "/healthz" "$token" || true)"
    readyz="$(_k8s_curl GET "/readyz" "$token" || true)"
    etcdz="$(_k8s_curl GET "/healthz/etcd" "$token" || true)"

    if [[ "$healthz" != "ok" ]]; then
        log_error "K8s API /healthz is NOT ok (response='${healthz:-unreachable}')."
        return 1
    fi
    if [[ "$readyz" != "ok" ]]; then
        log_warn "K8s API /readyz is '${readyz:-unknown}'."
    fi
    if [[ "$etcdz" == "ok" ]]; then
        log_info "K8s API healthz=ok readyz=${readyz} etcd=ok."
    elif [[ "$etcdz" == *'"code": 403'* || "$etcdz" == *'"code":403'* || "$etcdz" == *Forbidden* ]]; then
        log_warn "K8s /healthz/etcd forbidden for this token (need papita-k8s-maintenance RBAC, not prometheus-external)."
    else
        log_warn "K8s /healthz/etcd is '${etcdz:-unknown}'."
    fi

    local nodes_json not_ready_nodes pressure_nodes cordoned_nodes ready_cordoned
    nodes_json="$(_k8s_curl GET "/api/v1/nodes" "$token" || true)"
    if ! jq -e '.items' >/dev/null 2>&1 <<<"$nodes_json"; then
        log_error "Failed to list K8s nodes from ${K8S_API_URL}/api/v1/nodes."
        return 1
    fi

    local total_nodes
    total_nodes="$(jq '.items | length' <<<"$nodes_json")"
    not_ready_nodes="$(jq -r '.items[] | select((.status.conditions[]? | select(.type=="Ready") | .status) != "True") | .metadata.name' <<<"$nodes_json")"
    pressure_nodes="$(jq -r '.items[] | select(any(.status.conditions[]?; (.type=="DiskPressure" or .type=="MemoryPressure" or .type=="PIDPressure") and .status=="True")) | .metadata.name' <<<"$nodes_json")"
    cordoned_nodes="$(jq -r '.items[] | select(.spec.unschedulable == true) | .metadata.name' <<<"$nodes_json")"
    ready_cordoned="$(jq -r '.items[] | select(.spec.unschedulable == true) | select((.status.conditions[]? | select(.type=="Ready") | .status) == "True") | .metadata.name' <<<"$nodes_json")"

    TRACK_NOT_READY=0
    if [[ -n "$not_ready_nodes" ]]; then
        TRACK_NOT_READY="$(grep -c . <<<"$not_ready_nodes" || true)"
        log_error "K8s NotReady nodes detected (${TRACK_NOT_READY}): $(tr '\n' ' ' <<<"$not_ready_nodes")"
    else
        TRACK_K8S_OK="true"
        log_info "All ${total_nodes} K8s nodes are Ready."
    fi
    if [[ -n "$pressure_nodes" ]]; then
        log_warn "K8s nodes under resource pressure: $(tr '\n' ' ' <<<"$pressure_nodes")"
    fi
    if [[ -n "$cordoned_nodes" ]]; then
        log_warn "K8s cordoned (unschedulable) nodes: $(tr '\n' ' ' <<<"$cordoned_nodes")"
    fi

    # Safe remediation: uncordon Ready workers left scheduling-disabled (e.g. after a deploy pin).
    if [[ "$ENABLE_K8S_UNCORDON_READY" == "1" && -n "$ready_cordoned" ]]; then
        local node_name http_code
        local -a tls_opts=()
        [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
        while IFS= read -r node_name; do
            [[ -z "$node_name" ]] && continue
            if [[ "$DRY_RUN" == "1" ]]; then
                log_info "[dry-run] Would uncordon Ready node ${node_name}"
                TRACK_UNCORDONED=$((TRACK_UNCORDONED + 1))
                continue
            fi
            http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "${tls_opts[@]}" \
                -X PATCH \
                -H "Authorization: Bearer ${token}" \
                -H "Content-Type: application/strategic-merge-patch+json" \
                -H "Accept: application/json" \
                --data '{"spec":{"unschedulable":null}}' \
                "${K8S_API_URL}/api/v1/nodes/${node_name}" || echo "000")"
            if [[ "$http_code" == "200" ]]; then
                log_info "Uncordoned Ready node ${node_name}."
                TRACK_UNCORDONED=$((TRACK_UNCORDONED + 1))
            elif [[ "$http_code" == "403" ]]; then
                log_warn "Cannot uncordon ${node_name}: token lacks nodes/patch (apply updated k8s-maintenance-rbac.yaml)."
                break
            else
                log_warn "Failed to uncordon ${node_name} (HTTP ${http_code})."
            fi
        done <<<"$ready_cordoned"
    fi

    local pods_json
    pods_json="$(_k8s_curl GET "/api/v1/pods" "$token" || true)"
    if ! jq -e '.items' >/dev/null 2>&1 <<<"$pods_json"; then
        log_warn "Failed to list K8s pods."
        return 0
    fi

    local bad_pods
    bad_pods="$(jq -r '
        .items[]
        | select(
            any(.status.containerStatuses[]?;
                .state.waiting.reason? == "CrashLoopBackOff" or
                .state.waiting.reason? == "ImagePullBackOff" or
                .state.waiting.reason? == "ErrImagePull"
            )
        )
        | "\(.metadata.namespace)/\(.metadata.name)"
    ' <<<"$pods_json")"
    if [[ -n "$bad_pods" ]]; then
        log_warn "Pods in CrashLoop/ImagePull backoff: $(tr '\n' ' ' <<<"$bad_pods")"
    fi

    local stuck_cutoff_epoch stuck_pods
    stuck_cutoff_epoch=$(( $(date -u +%s) - (STUCK_POD_AGE_MINUTES * 60) ))
    stuck_pods="$(jq -r --argjson cutoff "$stuck_cutoff_epoch" '
        .items[]
        | (.metadata.deletionTimestamp // "") as $del
        | (.status.containerStatuses // [] | map(.state.waiting.reason // empty) | join(",")) as $wait
        | select(
            ($del != "") or
            ($wait | test("ContainerCreating|PodInitializing|ErrImagePull|ImagePullBackOff"))
          )
        | (.metadata.creationTimestamp // "") as $ts
        | select($ts != "")
        | select(($ts | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) <= $cutoff)
        | "\(.metadata.namespace)/\(.metadata.name)\t\(if $del != "" then "Terminating" else $wait end)"
    ' <<<"$pods_json")"
    if [[ -n "$stuck_pods" ]]; then
        TRACK_STUCK_PODS="$(grep -c . <<<"$stuck_pods" || true)"
        log_warn "Stuck pods (>${STUCK_POD_AGE_MINUTES}m): $(tr '\n' ' ' <<<"$stuck_pods")"
        if [[ "$ENABLE_FORCE_DELETE_TERMINATING" == "1" ]]; then
            local -a tls_opts=()
            [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
            local sp_ns_name sp_ns sp_name sp_reason http_code
            while IFS=$'\t' read -r sp_ns_name sp_reason; do
                [[ "$sp_reason" != "Terminating" ]] && continue
                sp_ns="${sp_ns_name%%/*}"
                sp_name="${sp_ns_name#*/}"
                if [[ "$DRY_RUN" == "1" ]]; then
                    log_info "[dry-run] Would force-delete Terminating pod ${sp_ns_name}"
                    continue
                fi
                http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "${tls_opts[@]}" \
                    -X DELETE \
                    -H "Authorization: Bearer ${token}" \
                    "${K8S_API_URL}/api/v1/namespaces/${sp_ns}/pods/${sp_name}?gracePeriodSeconds=0" || echo "000")"
                if [[ "$http_code" == "200" || "$http_code" == "202" ]]; then
                    log_info "Force-deleted Terminating pod ${sp_ns_name}."
                    TRACK_DELETED_PODS=$((TRACK_DELETED_PODS + 1))
                else
                    log_warn "Force-delete ${sp_ns_name} failed (HTTP ${http_code})."
                fi
            done <<<"$stuck_pods"
        fi
    fi

    if [[ "$ENABLE_K8S_POD_CLEANUP" != "1" ]]; then
        log_info "K8s pod cleanup disabled (ENABLE_K8S_POD_CLEANUP=${ENABLE_K8S_POD_CLEANUP})."
        return 0
    fi

    local cutoff_epoch deleted_count=0 forbidden_seen=0
    cutoff_epoch=$(( $(date -u +%s) - (POD_CLEANUP_MIN_AGE_HOURS * 3600) ))

    mapfile -t stale_pods < <(jq -r --argjson cutoff "$cutoff_epoch" '
        .items[]
        | select((.metadata.annotations["kubernetes.io/config.mirror"] // "") == "")
        | (.status.phase // "") as $phase
        | (.status.reason // "") as $reason
        | ([.status.containerStatuses[]?, .status.initContainerStatuses[]?]
           | any(.state.terminated.reason? == "ContainerStatusUnknown" or .state.waiting.reason? == "ContainerStatusUnknown")) as $csu
        | (.status.startTime // .metadata.creationTimestamp // "") as $ts
        | select(
            (
              ($phase == "Unknown" or $reason == "NodeLost" or $csu)
              and ((.metadata.ownerReferences // [] | length) > 0)
            )
            or (
              ($phase == "Succeeded" or $phase == "Failed" or $reason == "Evicted")
              and $ts != ""
              and (($ts | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) <= $cutoff)
            )
          )
        | (if ($phase == "Unknown" or $reason == "NodeLost" or $csu) then "force" else "graceful" end) as $mode
        | "\(.metadata.namespace)\t\(.metadata.name)\t\(if $csu then "ContainerStatusUnknown" else $phase end)\t\($mode)"
    ' <<<"$pods_json")

    local ns name phase mode qs http_code
    for entry in "${stale_pods[@]}"; do
        IFS=$'\t' read -r ns name phase mode <<<"$entry"
        if [[ "$DRY_RUN" == "1" ]]; then
            log_info "[dry-run] Would delete ${phase} pod ${ns}/${name} (mode=${mode})"
            deleted_count=$((deleted_count + 1))
            continue
        fi
        local -a tls_opts=()
        [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
        qs=""
        [[ "$mode" == "force" ]] && qs="?gracePeriodSeconds=0"
        http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "${tls_opts[@]}" \
            -X DELETE \
            -H "Authorization: Bearer ${token}" \
            "${K8S_API_URL}/api/v1/namespaces/${ns}/pods/${name}${qs}" || echo "000")"
        if [[ "$http_code" == "200" || "$http_code" == "202" || "$http_code" == "404" ]]; then
            deleted_count=$((deleted_count + 1))
        elif [[ "$http_code" == "403" ]]; then
            if [[ "$forbidden_seen" == "0" ]]; then
                log_warn "K8s token lacks pods/delete RBAC (HTTP 403). Apply k8s-maintenance-rbac.yaml and set ${K8S_TOKEN_FILE}."
                forbidden_seen=1
            fi
            break
        else
            log_warn "Failed to delete ${phase} pod ${ns}/${name} (HTTP ${http_code})."
        fi
    done

    TRACK_DELETED_PODS=$deleted_count
    log_info "K8s pod cleanup: deleted=${deleted_count} stale/zombie (Unknown/NodeLost/ContainerStatusUnknown or Succeeded/Failed/Evicted > ${POD_CLEANUP_MIN_AGE_HOURS}h) pods."
}

_record_tracking_and_ship_logs() {
    local host_short ts_now json_line dest_dir runs_dir duration_s=0
    host_short="$(hostname -s)"
    ts_now="$(_ts)"
    if [[ "$RUN_STARTED_EPOCH" -gt 0 ]]; then
        duration_s=$(( $(date -u +%s) - RUN_STARTED_EPOCH ))
    fi

    if [[ "$DRY_RUN" != "1" ]]; then
        json_line="$(jq -nc \
            --arg ts "$ts_now" \
            --arg host "$host_short" \
            --arg mode "$PVE_EXEC_MODE" \
            --argjson quorate "$TRACK_QUORATE" \
            --argjson ha_resources "$TRACK_HA_COUNT" \
            --argjson k8s_ok "$TRACK_K8S_OK" \
            --argjson deleted_pods "$TRACK_DELETED_PODS" \
            --argjson not_ready "$TRACK_NOT_READY" \
            --argjson uncordoned "$TRACK_UNCORDONED" \
            --argjson stuck_pods "$TRACK_STUCK_PODS" \
            --argjson duration_s "$duration_s" \
            --argjson warnings "$WARNINGS" \
            --argjson errors "$ERRORS" \
            '{ts:$ts,host:$host,mode:$mode,quorate:$quorate,ha_resources:$ha_resources,k8s_ready:$k8s_ok,deleted_pods:$deleted_pods,not_ready:$not_ready,uncordoned:$uncordoned,stuck_pods:$stuck_pods,duration_s:$duration_s,warnings:$warnings,errors:$errors}')"
        printf '%s\n' "$json_line" >>"$LOG_JSONL_FILE" 2>/dev/null || log_warn "Could not append to ${LOG_JSONL_FILE}."

        if [[ "$ERRORS" -eq 0 ]]; then
            mkdir -p "$(dirname "$LAST_OK_FILE")" 2>/dev/null || true
            printf '%s duration_s=%s\n' "$ts_now" "$duration_s" >"$LAST_OK_FILE" 2>/dev/null || true
        fi
    fi

    if [[ "$ENABLE_TRUENAS_LOG_SHIP" != "1" ]]; then
        return 0
    fi

    # Trigger automount (if systemd.automount) with a short timeout so an offline NAS never blocks
    if ! timeout 5 ls "$TRUENAS_LOGS_DIR" >/dev/null 2>&1 || ! mountpoint -q "$TRUENAS_LOGS_DIR" 2>/dev/null; then
        log_warn "TrueNAS logs share not mounted at ${TRUENAS_LOGS_DIR}; skipping log ship."
        return 0
    fi

    dest_dir="${TRUENAS_LOGS_DIR}/papita-k8s-maintenance/${host_short}"
    runs_dir="${dest_dir}/runs"
    if [[ "$DRY_RUN" == "1" ]]; then
        log_info "[dry-run] Would ship logs to ${dest_dir}"
        return 0
    fi

    if mkdir -p "$runs_dir" 2>/dev/null; then
        if [[ -f "$LOG_FILE" ]]; then
            cp -f "$LOG_FILE" "${dest_dir}/papita-k8s-maintenance.log" 2>/dev/null || true
            tail -n 200 "$LOG_FILE" >"${runs_dir}/$(date -u '+%Y-%m-%d').log" 2>/dev/null || true
        fi
        if [[ -f "$LOG_JSONL_FILE" ]]; then
            cp -f "$LOG_JSONL_FILE" "${dest_dir}/papita-k8s-maintenance.jsonl" 2>/dev/null || true
        fi
        find "$runs_dir" -type f -name '*.log' -mtime "+${TRUENAS_LOG_RETENTION_DAYS}" -delete 2>/dev/null || true
        log_info "Shipped maintenance logs & JSONL tracking to TrueNAS (${dest_dir})."
    else
        log_warn "Failed to write to TrueNAS logs directory (${dest_dir})."
    fi
}

main() {
    _acquire_lock
    _require_cmd jq
    _require_cmd curl
    RUN_STARTED_EPOCH="$(date -u +%s)"

    log_info "Starting daily PVE + K8s maintenance (mode=${PVE_EXEC_MODE}, dry_run=${DRY_RUN})..."
    if [[ -f "$LAST_OK_FILE" ]]; then
        log_info "Last successful run marker: $(tr -d '\n' <"$LAST_OK_FILE")"
    fi
    run_local_host_cleanup

    if ! _init_pve_api; then
        log_info "[SUMMARY] warnings=${WARNINGS} errors=${ERRORS}"
        exit 1
    fi

    if ! _cluster_is_quorate; then
        log_info "[SUMMARY] warnings=${WARNINGS} errors=${ERRORS}"
        exit 1
    fi

    if _should_run_cluster_phases; then
        run_ha_and_vm_maintenance
        run_k8s_maintenance || true
    fi

    log_info "[SUMMARY] warnings=${WARNINGS} errors=${ERRORS}"
    _record_tracking_and_ship_logs
    if [[ "$ERRORS" -gt 0 ]]; then
        exit 1
    fi
    return 0
}

main "$@"
