#!/usr/bin/env bash
# Programmatic lab power-on / power-off / k8s-start / k8s-stabilize orchestrator designed to run on the always-on QDevice host (172.16.0.99).
# Usage: papita-lab-power.sh {on|off|cycle|k8s-start|k8s-stabilize|status} [--dry-run] [--with-truenas] [--skip-k8s] [--skip-k8s-stabilize]
set -euo pipefail

ACTION="${1:-}"
shift || true
DRY_RUN=false
SHUTDOWN_TRUENAS="${PAPITA_SHUTDOWN_TRUENAS:-false}"
START_K8S="${PAPITA_START_K8S:-true}"
STABILIZE_K8S="${PAPITA_STABILIZE_K8S:-true}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --with-truenas) SHUTDOWN_TRUENAS=true ;;
    --skip-k8s) START_K8S=false ;;
    --skip-k8s-stabilize) STABILIZE_K8S=false ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 {on|off|cycle|k8s-start|k8s-stabilize|status} [--dry-run] [--with-truenas] [--skip-k8s] [--skip-k8s-stabilize]" >&2
      exit 2
      ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_WOL_FILE="/root/papita-k8s-maintenance/default.wol.macs"
[[ -f "$DEFAULT_WOL_FILE" ]] || DEFAULT_WOL_FILE="${SCRIPT_DIR}/default.wol.macs"
WOL_MACS_FILE="${PAPITA_WOL_MACS_FILE:-$DEFAULT_WOL_FILE}"

TRUENAS_ENV_FILE="${TRUENAS_ENV_FILE:-/etc/papita/truenas.env}"
SSH_KEY="${PAPITA_SSH_KEY:-/root/.ssh/id_ed25519_lab}"
WOL_WAIT_SEC="${PAPITA_WOL_WAIT_SEC:-300}"
OFF_RETRIES="${PAPITA_OFF_RETRIES:-3}"
OFF_RETRY_DELAY_SEC="${PAPITA_OFF_RETRY_DELAY_SEC:-15}"
PVE_SHUTDOWN_WAIT_SEC="${PAPITA_PVE_SHUTDOWN_WAIT_SEC:-180}"
AI_SUSPEND_WAIT_SEC="${PAPITA_AI_SUSPEND_WAIT_SEC:-45}"
TRUENAS_SHUTDOWN_WAIT_SEC="${PAPITA_TRUENAS_SHUTDOWN_WAIT_SEC:-180}"
TRUENAS_POWER_ON_CMD="${PAPITA_TRUENAS_POWER_ON_CMD:-}"
TRUENAS_ALLOW_OFFLINE_ON_WAKE="${PAPITA_TRUENAS_ALLOW_OFFLINE_ON_WAKE:-false}"

PVE_API_HOSTS="${PVE_API_HOSTS:-172.16.0.101,172.16.0.103,172.16.0.104,172.16.0.105}"
PVE_API_PORT="${PVE_API_PORT:-8006}"
PVE_TOKEN_FILE="${PVE_TOKEN_FILE:-/etc/papita/pve-api.token}"
PVE_INSECURE_TLS="${PVE_INSECURE_TLS:-1}"
PVE_ACTIVE_HOST=""
PVE_API_TOKEN=""

K8S_CP_VMIDS="${PAPITA_K8S_CP_VMIDS:-242}"
K8S_WORKER_VMIDS="${PAPITA_K8S_WORKER_VMIDS:-245,246}"
K8S_API_HOST="${PAPITA_K8S_API_HOST:-172.16.30.10}"
K8S_API_PORT="${PAPITA_K8S_API_PORT:-6443}"
K8S_API_URL="${PAPITA_K8S_API_URL:-https://${K8S_API_HOST}:${K8S_API_PORT}}"
K8S_TOKEN_FILE="${PAPITA_K8S_TOKEN_FILE:-/etc/papita/k8s-maintenance.token}"
K8S_INSECURE_TLS="${PAPITA_K8S_INSECURE_TLS:-1}"
K8S_REQUIRED_STORAGE="${PAPITA_K8S_REQUIRED_STORAGE:-truenas-nfs-main}"
K8S_MIN_ACTIVE_LRMS="${PAPITA_K8S_MIN_ACTIVE_LRMS:-2}"
K8S_HA_WAIT_SEC="${PAPITA_K8S_HA_WAIT_SEC:-180}"
K8S_API_WAIT_SEC="${PAPITA_K8S_API_WAIT_SEC:-180}"
K8S_EXPECTED_NODES="${PAPITA_K8S_EXPECTED_NODES:-}"
K8S_NODES_WAIT_SEC="${PAPITA_K8S_NODES_WAIT_SEC:-240}"
K8S_POD_SETTLE_SEC="${PAPITA_K8S_POD_SETTLE_SEC:-20}"
K8S_TERMINATING_GRACE_SEC="${PAPITA_K8S_TERMINATING_GRACE_SEC:-60}"
K8S_STABILIZE_WAIT_SEC="${PAPITA_K8S_STABILIZE_WAIT_SEC:-300}"
K8S_STABILIZE_PASSES="${PAPITA_K8S_STABILIZE_PASSES:-2}"
K8S_CRITICAL_NAMESPACES="${PAPITA_K8S_CRITICAL_NAMESPACES:-metallb-system,ingress-nginx,argocd,piggies-vetpharma}"
K8S_INGRESS_VIP="${PAPITA_K8S_INGRESS_VIP:-172.16.30.50}"
K8S_INGRESS_PORT="${PAPITA_K8S_INGRESS_PORT:-443}"
K8S_INGRESS_WAIT_SEC="${PAPITA_K8S_INGRESS_WAIT_SEC:-120}"
K8S_API_TOKEN=""

TRUENAS_NAME="" TRUENAS_MAC="" TRUENAS_IP="" TRUENAS_PORT=""
AI_NAME="" AI_MAC="" AI_IP="" AI_PORT=""
PVE_ENTRIES=()

load_targets() {
  if [[ ! -f "$WOL_MACS_FILE" ]]; then
    echo "ERROR: WoL target file not found: $WOL_MACS_FILE" >&2
    exit 1
  fi
  local name mac ip port
  while read -r name mac ip port _; do
    [[ -z "${name:-}" || "$name" == \#* ]] && continue
    case "$name" in
      truenas*)
        TRUENAS_NAME="$name"; TRUENAS_MAC="$mac"; TRUENAS_IP="$ip"; TRUENAS_PORT="$port" ;;
      barely-ai*)
        AI_NAME="$name"; AI_MAC="$mac"; AI_IP="$ip"; AI_PORT="$port" ;;
      pve-*)
        PVE_ENTRIES+=("${name}|${mac}|${ip}|${port}") ;;
    esac
  done < "$WOL_MACS_FILE"
}

log() { printf '%s :: papita-lab-power :: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

run() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] $*"
  else
    "$@"
  fi
}

port_open() {
  local host="$1" port="$2"
  timeout 2 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null
}

wait_for_port() {
  local name="$1" host="$2" port="$3" timeout_s="$4"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_port ${name} ${host}:${port} (timeout=${timeout_s}s)"
    return 0
  fi
  local start_s=$SECONDS elapsed=0
  while ! port_open "$host" "$port"; do
    elapsed=$((SECONDS - start_s))
    if (( elapsed >= timeout_s )); then
      log "WARN: ${name} (${host}:${port}) did not respond within ${timeout_s}s"
      return 1
    fi
    sleep 5
  done
  elapsed=$((SECONDS - start_s))
  log "OK: ${name} (${host}:${port}) is reachable (${elapsed}s)"
}

wait_for_port_down() {
  local name="$1" host="$2" port="$3" timeout_s="$4"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_port_down ${name} ${host}:${port} (timeout=${timeout_s}s)"
    return 0
  fi
  local start_s=$SECONDS elapsed=0
  while port_open "$host" "$port"; do
    elapsed=$((SECONDS - start_s))
    if (( elapsed >= timeout_s )); then
      log "WARN: ${name} (${host}:${port}) still reachable after ${timeout_s}s"
      return 1
    fi
    sleep 5
  done
  elapsed=$((SECONDS - start_s))
  log "OK: ${name} (${host}:${port}) is down (${elapsed}s)"
}

ssh_exec() {
  local host="$1"; shift
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${host}" "$@"
}

retry_cmd() {
  local max_attempts="$1" delay_s="$2" desc="$3"
  shift 3
  local attempt=1
  while (( attempt <= max_attempts )); do
    if run "$@"; then
      return 0
    fi
    if (( attempt < max_attempts )); then
      log "WARN: ${desc} failed (attempt ${attempt}/${max_attempts}); retrying in ${delay_s}s..."
      sleep "$delay_s"
    fi
    attempt=$((attempt + 1))
  done
  log "ERROR: ${desc} failed after ${max_attempts} attempts"
  return 1
}

suspend_ai_host() {
  [[ -n "$AI_IP" ]] || return 0
  if ! port_open "$AI_IP" 22; then
    log "${AI_NAME} (${AI_IP}) already unreachable"
    return 0
  fi
  local attempt=1 wake_epoch
  while (( attempt <= OFF_RETRIES )); do
    wake_epoch="$(next_wake_epoch)"
    log "Suspending ${AI_NAME} (${AI_IP}) via rtcwake -m mem until epoch ${wake_epoch} (attempt ${attempt}/${OFF_RETRIES})..."
    run ssh_exec "$AI_IP" "nohup rtcwake -m mem -t ${wake_epoch} >/var/log/papita-rtcwake.log 2>&1 </dev/null &" || true
    if wait_for_port_down "${AI_NAME} SSH" "$AI_IP" 22 "$AI_SUSPEND_WAIT_SEC"; then
      return 0
    fi
    if (( attempt < OFF_RETRIES )); then
      log "WARN: ${AI_NAME} (${AI_IP}) still reachable; retrying in ${OFF_RETRY_DELAY_SEC}s..."
      sleep "$OFF_RETRY_DELAY_SEC"
    fi
    attempt=$((attempt + 1))
  done
  log "ERROR: ${AI_NAME} (${AI_IP}) stayed up after ${OFF_RETRIES} suspend attempts"
  return 1
}

poweroff_pve_node() {
  local name="$1" ip="$2" port="$3" stopall_first="${4:-false}"
  if ! port_open "$ip" 22 && ! port_open "$ip" "$port"; then
    log "PVE ${name} (${ip}) already unreachable"
    return 0
  fi
  local attempt=1 poweroff_cmd
  while (( attempt <= OFF_RETRIES )); do
    if [[ "$attempt" -eq 1 && "$stopall_first" == "true" ]]; then
      log "Stopping guests and powering off PVE ${name} (${ip}) (attempt ${attempt}/${OFF_RETRIES})..."
      poweroff_cmd="pvenode stopall || true; nohup systemctl poweroff >/dev/null 2>&1 </dev/null &"
    elif (( attempt == OFF_RETRIES )); then
      log "Retrying poweroff on PVE ${name} (${ip}) with shutdown -h now (attempt ${attempt}/${OFF_RETRIES})..."
      poweroff_cmd="nohup shutdown -h now >/dev/null 2>&1 </dev/null &"
    else
      log "Powering off PVE ${name} (${ip}) (attempt ${attempt}/${OFF_RETRIES})..."
      poweroff_cmd="nohup systemctl poweroff >/dev/null 2>&1 </dev/null &"
    fi
    run ssh_exec "$ip" "$poweroff_cmd" || true
    if wait_for_port_down "PVE ${name}" "$ip" "$port" "$PVE_SHUTDOWN_WAIT_SEC" && \
       wait_for_port_down "PVE ${name} SSH" "$ip" 22 30; then
      return 0
    fi
    if (( attempt < OFF_RETRIES )); then
      log "WARN: PVE ${name} (${ip}) still reachable; retrying in ${OFF_RETRY_DELAY_SEC}s..."
      sleep "$OFF_RETRY_DELAY_SEC"
    fi
    attempt=$((attempt + 1))
  done
  log "ERROR: PVE ${name} (${ip}) stayed up after ${OFF_RETRIES} poweroff attempts"
  return 1
}

shutdown_truenas() {
  [[ -n "$TRUENAS_IP" ]] || return 0
  if ! port_open "$TRUENAS_IP" 443; then
    log "TrueNAS (${TRUENAS_IP}) already unreachable"
    return 0
  fi
  if [[ ! -f "$TRUENAS_ENV_FILE" ]]; then
    log "ERROR: ${TRUENAS_ENV_FILE} missing; cannot shut down TrueNAS"
    return 1
  fi
  log "Scheduling TrueNAS shutdown (${TRUENAS_IP})..."
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] source ${TRUENAS_ENV_FILE} && python3 ${SCRIPT_DIR}/papita-truenas-shutdown.py --delay 60"
    wait_for_port_down "TrueNAS" "$TRUENAS_IP" 443 "$TRUENAS_SHUTDOWN_WAIT_SEC"
    return 0
  fi
  set -a
  # shellcheck disable=SC1090
  source "$TRUENAS_ENV_FILE"
  set +a
  retry_cmd "$OFF_RETRIES" "$OFF_RETRY_DELAY_SEC" "TrueNAS shutdown" \
    python3 "${SCRIPT_DIR}/papita-truenas-shutdown.py" --delay 60 --reason "Scheduled 23:00 lab power-off" || return 1
  wait_for_port_down "TrueNAS" "$TRUENAS_IP" 443 "$((60 + TRUENAS_SHUTDOWN_WAIT_SEC))"
}

cmd_status() {
  log "Checking lab power status (source: ${WOL_MACS_FILE})..."
  if [[ -n "$TRUENAS_IP" ]]; then
    if port_open "$TRUENAS_IP" "$TRUENAS_PORT"; then log "TrueNAS (${TRUENAS_IP}:${TRUENAS_PORT}): UP"; else log "TrueNAS (${TRUENAS_IP}:${TRUENAS_PORT}): DOWN"; fi
  fi
  local entry name mac ip port
  for entry in "${PVE_ENTRIES[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if port_open "$ip" "$port"; then log "PVE ${name} (${ip}:${port}): UP"; else log "PVE ${name} (${ip}:${port}): DOWN"; fi
  done
  if [[ -n "$AI_IP" ]]; then
    if curl -fsS --max-time 3 "http://${AI_IP}:${AI_PORT}/health" >/dev/null 2>&1; then
      log "${AI_NAME} (http://${AI_IP}:${AI_PORT}/health): UP"
    else
      log "${AI_NAME} (http://${AI_IP}:${AI_PORT}/health): DOWN"
    fi
  fi
}

cmd_on() {
  log "Starting lab power-on sequence (dry_run=${DRY_RUN}, start_k8s=${START_K8S})..."
  if [[ -n "$TRUENAS_IP" ]]; then
    if port_open "$TRUENAS_IP" "$TRUENAS_PORT"; then
      log "TrueNAS (${TRUENAS_IP}) already up"
    else
      if [[ -n "$TRUENAS_POWER_ON_CMD" ]]; then
        log "Triggering TrueNAS power-on hook..."
        run bash -c "$TRUENAS_POWER_ON_CMD"
      else
        log "TrueNAS (${TRUENAS_IP}) is down; attempting WoL (${TRUENAS_MAC})..."
        run wakeonlan "$TRUENAS_MAC"
      fi
      if ! wait_for_port "TrueNAS NFS" "$TRUENAS_IP" "$TRUENAS_PORT" "$WOL_WAIT_SEC"; then
        if [[ "$TRUENAS_ALLOW_OFFLINE_ON_WAKE" == "true" ]]; then
          log "WARN: TrueNAS (${TRUENAS_IP}:${TRUENAS_PORT}) is unreachable; continuing because PAPITA_TRUENAS_ALLOW_OFFLINE_ON_WAKE=true"
        else
          log "ERROR: TrueNAS (${TRUENAS_IP}:${TRUENAS_PORT}) is down and cannot auto-start; power it on manually before starting PVE/HA/k8s."
          return 1
        fi
      fi
    fi
  fi

  local entry name mac ip port
  local -a pending_pve=()
  for entry in "${PVE_ENTRIES[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if port_open "$ip" "$port"; then
      log "PVE ${name} (${ip}) already up"
    else
      log "Waking PVE ${name} (${mac})..."
      run wakeonlan "$mac"
      pending_pve+=("$entry")
    fi
  done
  if (( ${#pending_pve[@]} > 0 )); then
    if [[ "$DRY_RUN" == "true" ]]; then
      log "[DRY-RUN] wait_for_pve_nodes_up (${#pending_pve[@]} node(s), timeout=${WOL_WAIT_SEC}s)"
    else
      local start_s=$SECONDS elapsed=0 still_pending=()
      while (( ${#pending_pve[@]} > 0 )); do
        still_pending=()
        for entry in "${pending_pve[@]}"; do
          IFS='|' read -r name mac ip port <<<"$entry"
          if port_open "$ip" "$port"; then
            log "OK: PVE ${name} (${ip}:${port}) is reachable ($((SECONDS - start_s))s)"
          else
            still_pending+=("$entry")
          fi
        done
        pending_pve=("${still_pending[@]}")
        (( ${#pending_pve[@]} == 0 )) && break
        elapsed=$((SECONDS - start_s))
        if (( elapsed >= WOL_WAIT_SEC )); then
          for entry in "${pending_pve[@]}"; do
            IFS='|' read -r name mac ip port <<<"$entry"
            log "WARN: PVE ${name} (${ip}:${port}) did not respond within ${WOL_WAIT_SEC}s"
          done
          break
        fi
        sleep 5
      done
    fi
  fi

  if [[ "$START_K8S" == "true" ]]; then
    cmd_k8s_start
  else
    log "Skipping k8s cluster startup (--skip-k8s / PAPITA_START_K8S=false)"
  fi

  if [[ -n "$AI_IP" ]]; then
    if curl -fsS --max-time 3 "http://${AI_IP}:${AI_PORT}/health" >/dev/null 2>&1; then
      log "${AI_NAME} (${AI_IP}) already up"
    else
      log "Waiting for ${AI_NAME} (${AI_IP}:${AI_PORT}, RTC wake)..."
      wait_for_port "$AI_NAME" "$AI_IP" "$AI_PORT" 90 || log "WARN: ${AI_NAME} is not reachable yet"
    fi
  fi
  log "Lab power-on sequence complete."
}

init_pve_api() {
  if [[ "$DRY_RUN" == "true" ]]; then
    PVE_ACTIVE_HOST="${PVE_API_HOSTS%%,*}"
    log "[DRY-RUN] init_pve_api using ${PVE_ACTIVE_HOST}:${PVE_API_PORT}"
    return 0
  fi
  if [[ ! -s "$PVE_TOKEN_FILE" ]]; then
    log "ERROR: PVE API token file missing or empty: ${PVE_TOKEN_FILE}"
    return 1
  fi
  PVE_API_TOKEN="$(tr -d '\r\n' <"$PVE_TOKEN_FILE")"
  local -a tls_opts=()
  [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)

  local host resp
  local -a hosts=()
  IFS=',' read -ra hosts <<<"$PVE_API_HOSTS"
  for host in "${hosts[@]}"; do
    host="${host//[[:space:]]/}"
    [[ -z "$host" ]] && continue
    resp="$(curl -sS --max-time 8 "${tls_opts[@]}" \
      -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
      "https://${host}:${PVE_API_PORT}/api2/json/version" 2>/dev/null || true)"
    if jq -e '.data.version' >/dev/null 2>&1 <<<"$resp"; then
      PVE_ACTIVE_HOST="$host"
      log "Connected to PVE API via ${PVE_ACTIVE_HOST}:${PVE_API_PORT}"
      return 0
    fi
  done
  log "ERROR: Could not reach any PVE API host in PVE_API_HOSTS (${PVE_API_HOSTS})"
  return 1
}

pve_get_json() {
  local api_path="$1"
  local -a tls_opts=()
  [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
  local resp
  resp="$(curl -sS --max-time 15 "${tls_opts[@]}" \
    -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
    "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path}" 2>/dev/null || true)"
  if [[ -z "$resp" ]] && init_pve_api >/dev/null 2>&1; then
    resp="$(curl -sS --max-time 15 "${tls_opts[@]}" \
      -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
      "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path}" 2>/dev/null || true)"
  fi
  jq -c '.data // empty' <<<"$resp" 2>/dev/null || true
}

pve_api_write() {
  local method="$1" api_path="$2"
  shift 2
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] ${method} https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path} $*"
    return 0
  fi
  local -a tls_opts=()
  [[ "$PVE_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
  local http_code
  http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "${tls_opts[@]}" \
    -X "$method" \
    -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
    "$@" \
    "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path}" 2>/dev/null || echo "000")"
  if [[ "$http_code" == "000" ]] && init_pve_api >/dev/null 2>&1; then
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "${tls_opts[@]}" \
      -X "$method" \
      -H "Authorization: PVEAPIToken=${PVE_API_TOKEN}" \
      "$@" \
      "https://${PVE_ACTIVE_HOST}:${PVE_API_PORT}/api2/json${api_path}" 2>/dev/null || echo "000")"
  fi
  [[ "$http_code" =~ ^2[0-9][0-9]$ ]]
}

wait_for_pve_quorum_and_ha() {
  local min_lrms="$K8S_MIN_ACTIVE_LRMS"
  if (( ${#PVE_ENTRIES[@]} > 0 && ${#PVE_ENTRIES[@]} < min_lrms )); then
    min_lrms="${#PVE_ENTRIES[@]}"
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_pve_quorum_and_ha (min_lrms=${min_lrms}, timeout=${K8S_HA_WAIT_SEC}s)"
    return 0
  fi
  local start_s=$SECONDS status_json quorate ha_json active_lrms opts_json shutdown_policy
  while (( SECONDS - start_s < K8S_HA_WAIT_SEC )); do
    status_json="$(pve_get_json "/cluster/status")"
    quorate="$(jq -r '[.[] | select(.type=="cluster") | .quorate] | .[0] // 0' <<<"${status_json:-[]}" 2>/dev/null || echo 0)"
    ha_json="$(pve_get_json "/cluster/ha/status/current")"
    active_lrms="$(jq -r '[.[] | select(.type=="lrm" and ((.status // "") | test("active"; "i")))] | length' <<<"${ha_json:-[]}" 2>/dev/null || echo 0)"
    if [[ "$quorate" == "1" ]] && (( active_lrms >= min_lrms )); then
      opts_json="$(pve_get_json "/cluster/options")"
      shutdown_policy="$(jq -r '.ha.shutdown_policy // "unknown"' <<<"${opts_json:-{}}" 2>/dev/null || echo "unknown")"
      log "PVE quorum=1, active_lrms=${active_lrms}/${min_lrms}, ha.shutdown_policy=${shutdown_policy} ($((SECONDS - start_s))s)"
      if [[ "$shutdown_policy" != "freeze" ]]; then
        log "WARN: ha.shutdown_policy is '${shutdown_policy}' (expected 'freeze')"
      fi
      return 0
    fi
    sleep 5
  done
  log "ERROR: PVE quorum/HA did not become ready within ${K8S_HA_WAIT_SEC}s (quorate=${quorate:-0}, active_lrms=${active_lrms:-0}/${min_lrms})"
  return 1
}

wait_for_pve_storage() {
  [[ -n "$K8S_REQUIRED_STORAGE" ]] || return 0
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_pve_storage ${K8S_REQUIRED_STORAGE} (timeout=${K8S_HA_WAIT_SEC}s)"
    return 0
  fi
  local start_s=$SECONDS storage_json avail_count
  while (( SECONDS - start_s < K8S_HA_WAIT_SEC )); do
    storage_json="$(pve_get_json "/cluster/resources?type=storage")"
    avail_count="$(jq -r --arg s "$K8S_REQUIRED_STORAGE" '[.[] | select(.storage==$s and .status=="available")] | length' <<<"${storage_json:-[]}" 2>/dev/null || echo 0)"
    if (( avail_count > 0 )); then
      log "PVE storage ${K8S_REQUIRED_STORAGE} is available on ${avail_count} node(s) ($((SECONDS - start_s))s)"
      return 0
    fi
    sleep 5
  done
  log "ERROR: PVE storage ${K8S_REQUIRED_STORAGE} not available within ${K8S_HA_WAIT_SEC}s"
  return 1
}

wait_for_k8s_api_ready() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_k8s_api_ready ${K8S_API_URL}/readyz (timeout=${K8S_API_WAIT_SEC}s)"
    return 0
  fi
  local start_s=$SECONDS body token=""
  local -a tls_opts=() auth_opts=()
  [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
  if [[ -s "$K8S_TOKEN_FILE" ]]; then
    token="$(tr -d '\r\n' <"$K8S_TOKEN_FILE")"
    auth_opts=(-H "Authorization: Bearer ${token}")
  fi
  while (( SECONDS - start_s < K8S_API_WAIT_SEC )); do
    body="$(curl -sS --max-time 3 "${tls_opts[@]}" "${auth_opts[@]}" "${K8S_API_URL}/readyz" 2>/dev/null || true)"
    if [[ "$body" == "ok" ]]; then
      log "OK: k8s API ${K8S_API_URL}/readyz is ok ($((SECONDS - start_s))s)"
      return 0
    fi
    sleep 5
  done
  log "ERROR: k8s API (${K8S_API_URL}/readyz) did not return 'ok' within ${K8S_API_WAIT_SEC}s"
  return 1
}

ensure_k8s_vm_started() {
  local vmid="$1"
  local sid="vm:${vmid}"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] ensure_k8s_vm_started ${sid} (HA started/recover or QEMU start)"
    return 0
  fi
  local ha_res_json ha_state ha_cur_json cur_state vm_json node status
  ha_res_json="$(pve_get_json "/cluster/ha/resources")"
  ha_state="$(jq -r --arg s "$sid" '.[] | select(.sid==$s) | .state // empty' <<<"${ha_res_json:-[]}" 2>/dev/null || true)"
  if [[ -n "$ha_state" ]]; then
    ha_cur_json="$(pve_get_json "/cluster/ha/status/current")"
    cur_state="$(jq -r --arg s "$sid" '.[] | select(.sid==$s) | .state // "unknown"' <<<"${ha_cur_json:-[]}" 2>/dev/null || echo "unknown")"
    if [[ "$cur_state" == "error" || "$cur_state" == "fence" ]]; then
      log "HA ${sid} is in '${cur_state}'; resetting requested state stopped -> started..."
      pve_api_write PUT "/cluster/ha/resources/${sid}" --data-urlencode "state=stopped" || true
      sleep 2
      pve_api_write PUT "/cluster/ha/resources/${sid}" --data-urlencode "state=started" || return 1
    elif [[ "$ha_state" == "started" ]]; then
      log "HA ${sid} requested=started (current=${cur_state})"
    else
      log "Setting HA ${sid} state=started (was requested=${ha_state}, current=${cur_state})..."
      pve_api_write PUT "/cluster/ha/resources/${sid}" --data-urlencode "state=started" || return 1
    fi
    return 0
  fi

  vm_json="$(pve_get_json "/cluster/resources?type=vm")"
  node="$(jq -r --argjson id "$vmid" '.[] | select(.vmid==$id) | .node // empty' <<<"${vm_json:-[]}" 2>/dev/null || true)"
  status="$(jq -r --argjson id "$vmid" '.[] | select(.vmid==$id) | .status // empty' <<<"${vm_json:-[]}" 2>/dev/null || true)"
  if [[ -z "$node" ]]; then
    log "WARN: VMID ${vmid} not found in PVE cluster resources"
    return 1
  fi
  if [[ "$status" == "running" ]]; then
    log "VM ${vmid} on ${node} is already running"
  else
    log "Starting non-HA VM ${vmid} on ${node}..."
    pve_api_write POST "/nodes/${node}/qemu/${vmid}/status/start"
  fi
}

cmd_k8s_start() {
  log "Starting k8s cluster startup policy (dry_run=${DRY_RUN})..."
  if [[ -n "$TRUENAS_IP" ]] && ! port_open "$TRUENAS_IP" "$TRUENAS_PORT"; then
    if [[ "$DRY_RUN" == "true" ]]; then
      log "[DRY-RUN] verify TrueNAS NFS (${TRUENAS_IP}:${TRUENAS_PORT})"
    else
      log "ERROR: TrueNAS NFS (${TRUENAS_IP}:${TRUENAS_PORT}) is unreachable; refusing to start k8s cluster."
      return 1
    fi
  fi

  init_pve_api || return 1
  wait_for_pve_quorum_and_ha || return 1
  wait_for_pve_storage || return 1

  local vmid
  local -a cp_vmids=() worker_vmids=()
  IFS=',' read -ra cp_vmids <<<"$K8S_CP_VMIDS"
  for vmid in "${cp_vmids[@]}"; do
    vmid="${vmid//[[:space:]]/}"
    [[ -z "$vmid" ]] && continue
    ensure_k8s_vm_started "$vmid" || log "WARN: Failed to start control-plane VMID ${vmid}"
  done

  wait_for_k8s_api_ready || {
    log "ERROR: k8s API did not become ready; skipping worker start."
    return 1
  }

  IFS=',' read -ra worker_vmids <<<"$K8S_WORKER_VMIDS"
  for vmid in "${worker_vmids[@]}"; do
    vmid="${vmid//[[:space:]]/}"
    [[ -z "$vmid" ]] && continue
    ensure_k8s_vm_started "$vmid" || log "WARN: Failed to start worker VMID ${vmid}"
  done

  if [[ "$STABILIZE_K8S" == "true" ]]; then
    cmd_k8s_stabilize
  else
    log "Skipping k8s pod stabilization (--skip-k8s-stabilize / PAPITA_STABILIZE_K8S=false)"
  fi
  log "K8s cluster startup policy complete."
}

init_k8s_api() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] init_k8s_api using ${K8S_API_URL} (token=${K8S_TOKEN_FILE})"
    return 0
  fi
  if [[ ! -s "$K8S_TOKEN_FILE" ]]; then
    log "ERROR: K8s maintenance token missing or empty: ${K8S_TOKEN_FILE} (apply k8s-maintenance-rbac.yaml)"
    return 1
  fi
  K8S_API_TOKEN="$(tr -d '\r\n' <"$K8S_TOKEN_FILE")"
  return 0
}

k8s_api_get() {
  local api_path="$1"
  local -a tls_opts=()
  [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
  curl -sS --max-time 15 "${tls_opts[@]}" \
    -H "Authorization: Bearer ${K8S_API_TOKEN}" \
    -H "Accept: application/json" \
    "${K8S_API_URL}${api_path}" 2>/dev/null || true
}

k8s_expected_node_count() {
  if [[ -n "$K8S_EXPECTED_NODES" ]]; then
    echo "$K8S_EXPECTED_NODES"
    return 0
  fi
  local count=0 vmid
  local -a all_vmids=()
  IFS=',' read -ra all_vmids <<<"${K8S_CP_VMIDS},${K8S_WORKER_VMIDS}"
  for vmid in "${all_vmids[@]}"; do
    vmid="${vmid//[[:space:]]/}"
    [[ -n "$vmid" ]] && count=$((count + 1))
  done
  echo "$count"
}

wait_for_k8s_nodes_ready() {
  local expected
  expected="$(k8s_expected_node_count)"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_k8s_nodes_ready expected=${expected} (timeout=${K8S_NODES_WAIT_SEC}s)"
    return 0
  fi
  local start_s=$SECONDS elapsed=0 nodes_json total_nodes ready_nodes not_ready_names
  while (( SECONDS - start_s < K8S_NODES_WAIT_SEC )); do
    elapsed=$((SECONDS - start_s))
    nodes_json="$(k8s_api_get "/api/v1/nodes")"
    if jq -e '.items' >/dev/null 2>&1 <<<"$nodes_json"; then
      total_nodes="$(jq '.items | length' <<<"$nodes_json")"
      ready_nodes="$(jq '[.items[] | select((.status.conditions[]? | select(.type=="Ready") | .status) == "True")] | length' <<<"$nodes_json")"
      if (( ready_nodes >= expected && ready_nodes == total_nodes )); then
        log "OK: All ${ready_nodes}/${expected} K8s nodes are Ready ($((SECONDS - start_s))s)"
        return 0
      fi
      not_ready_names="$(jq -r '.items[] | select((.status.conditions[]? | select(.type=="Ready") | .status) != "True") | .metadata.name' <<<"$nodes_json" | tr '\n' ' ')"
      log "Waiting for K8s nodes Ready (${ready_nodes}/${expected}; not_ready=${not_ready_names:-none}; ${elapsed}s/${K8S_NODES_WAIT_SEC}s)..."
    fi
    sleep 5
  done
  log "ERROR: K8s nodes did not all reach Ready within ${K8S_NODES_WAIT_SEC}s (ready=${ready_nodes:-0}/${expected})"
  return 1
}

uncordon_ready_k8s_nodes() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] uncordon_ready_k8s_nodes"
    return 0
  fi
  local nodes_json ready_cordoned node_name http_code
  local -a tls_opts=()
  [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
  nodes_json="$(k8s_api_get "/api/v1/nodes")"
  jq -e '.items' >/dev/null 2>&1 <<<"$nodes_json" || return 0
  ready_cordoned="$(jq -r '.items[] | select(.spec.unschedulable == true) | select((.status.conditions[]? | select(.type=="Ready") | .status) == "True") | .metadata.name' <<<"$nodes_json")"
  [[ -n "$ready_cordoned" ]] || return 0
  while IFS= read -r node_name; do
    [[ -z "$node_name" ]] && continue
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "${tls_opts[@]}" \
      -X PATCH \
      -H "Authorization: Bearer ${K8S_API_TOKEN}" \
      -H "Content-Type: application/strategic-merge-patch+json" \
      -H "Accept: application/json" \
      --data '{"spec":{"unschedulable":null}}' \
      "${K8S_API_URL}/api/v1/nodes/${node_name}" 2>/dev/null || echo "000")"
    if [[ "$http_code" == "200" ]]; then
      log "Uncordoned Ready K8s node ${node_name}"
    else
      log "WARN: Failed to uncordon K8s node ${node_name} (HTTP ${http_code})"
    fi
  done <<<"$ready_cordoned"
}

purge_unhealthy_k8s_pods() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] purge_unhealthy_k8s_pods (Unknown / NodeLost / ContainerStatusUnknown / Terminating > ${K8S_TERMINATING_GRACE_SEC}s in wave order)"
    return 0
  fi
  local pods_json now_epoch term_cutoff
  pods_json="$(k8s_api_get "/api/v1/pods")"
  if ! jq -e '.items' >/dev/null 2>&1 <<<"$pods_json"; then
    log "WARN: Failed to list K8s pods for stabilization purge"
    return 1
  fi

  now_epoch="$(date -u +%s)"
  term_cutoff=$(( now_epoch - K8S_TERMINATING_GRACE_SEC ))

  # Select controller-owned (non-static-mirror) pods stuck in post-reboot zombie states,
  # ordered by wave: 1=core/networking, 2=gitops/secrets, 3=workloads.
  local -a candidates=()
  mapfile -t candidates < <(jq -r --argjson cutoff "$term_cutoff" '
    .items[]
    | select((.metadata.ownerReferences // [] | length) > 0)
    | select((.metadata.annotations["kubernetes.io/config.mirror"] // "") == "")
    | (.metadata.namespace) as $ns
    | (.metadata.name) as $name
    | (.status.phase // "") as $phase
    | (.status.reason // "") as $reason
    | (.metadata.deletionTimestamp // "") as $del
    | ([.status.containerStatuses[]?, .status.initContainerStatuses[]?]
       | any(.state.terminated.reason? == "ContainerStatusUnknown" or .state.waiting.reason? == "ContainerStatusUnknown")) as $csu
    | (($del != "") and (($del | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) <= $cutoff)) as $stuck_term
    | select(
        $phase == "Unknown"
        or $reason == "NodeLost"
        or $reason == "Shutdown"
        or $reason == "UnexpectedAdmissionError"
        or $csu
        or $stuck_term
      )
    | (if ($ns == "kube-system" or $ns == "metallb-system" or $ns == "ingress-nginx") then 1
       elif ($ns == "argocd" or $ns == "external-secrets" or $ns == "cert-manager") then 2
       else 3 end) as $wave
    | (if $stuck_term then "Terminating"
       elif $phase == "Unknown" then "Unknown"
       elif $csu then "ContainerStatusUnknown"
       else $reason end) as $cause
    | (if ($stuck_term or $phase == "Unknown" or $reason == "NodeLost" or $csu) then "force" else "graceful" end) as $mode
    | "\($wave)\t\($ns)\t\($name)\t\($cause)\t\($mode)"
  ' <<<"$pods_json" | sort -t$'\t' -k1,1n -k2,2 -k3,3)

  if (( ${#candidates[@]} == 0 )); then
    log "No Unknown/zombie pods detected."
    return 0
  fi

  local -a tls_opts=()
  [[ "$K8S_INSECURE_TLS" == "1" ]] && tls_opts=(-k)
  local deleted=0 entry wave ns name cause mode qs http_code prev_wave=""
  for entry in "${candidates[@]}"; do
    IFS=$'\t' read -r wave ns name cause mode <<<"$entry"
    if [[ -n "$prev_wave" && "$wave" != "$prev_wave" ]]; then
      sleep 3
    fi
    prev_wave="$wave"
    qs=""
    [[ "$mode" == "force" ]] && qs="?gracePeriodSeconds=0"
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "${tls_opts[@]}" \
      -X DELETE \
      -H "Authorization: Bearer ${K8S_API_TOKEN}" \
      "${K8S_API_URL}/api/v1/namespaces/${ns}/pods/${name}${qs}" 2>/dev/null || echo "000")"
    if [[ "$http_code" == "200" || "$http_code" == "202" || "$http_code" == "404" ]]; then
      log "Purged wave=${wave} ${cause} pod ${ns}/${name} (mode=${mode}, HTTP ${http_code})"
      deleted=$((deleted + 1))
    elif [[ "$http_code" == "403" ]]; then
      log "ERROR: K8s token lacks pods/delete RBAC (HTTP 403). Apply k8s-maintenance-rbac.yaml."
      return 1
    else
      log "WARN: Failed to purge ${ns}/${name} (HTTP ${http_code})"
    fi
  done
  log "Purged ${deleted} unhealthy post-boot pod(s)."
}

wait_for_k8s_pods_stable() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_k8s_pods_stable namespaces=${K8S_CRITICAL_NAMESPACES} (timeout=${K8S_STABILIZE_WAIT_SEC}s)"
    return 0
  fi
  local ns_json start_s=$SECONDS elapsed=0 pods_json unready_list zombie_count pass=1
  ns_json="$(jq -Rc 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))' <<<"$K8S_CRITICAL_NAMESPACES")"

  while (( SECONDS - start_s < K8S_STABILIZE_WAIT_SEC )); do
    elapsed=$((SECONDS - start_s))
    pods_json="$(k8s_api_get "/api/v1/pods")"
    if jq -e '.items' >/dev/null 2>&1 <<<"$pods_json"; then
      zombie_count="$(jq --argjson nss "$ns_json" '
        [.items[]
         | select(.metadata.namespace as $ns | $nss | index($ns))
         | select((.metadata.ownerReferences // [] | length) > 0)
         | select((.metadata.annotations["kubernetes.io/config.mirror"] // "") == "")
         | select(
             (.status.phase == "Unknown")
             or (.status.reason == "NodeLost")
             or (.status.reason == "Shutdown")
             or (.status.reason == "UnexpectedAdmissionError")
             or ([.status.containerStatuses[]?, .status.initContainerStatuses[]?]
                 | any(.state.terminated.reason? == "ContainerStatusUnknown" or .state.waiting.reason? == "ContainerStatusUnknown"))
           )] | length
      ' <<<"$pods_json")"
      if (( zombie_count > 0 && pass < K8S_STABILIZE_PASSES )); then
        pass=$((pass + 1))
        log "Detected ${zombie_count} remaining zombie pod(s) in critical namespaces; running purge pass ${pass}/${K8S_STABILIZE_PASSES}..."
        purge_unhealthy_k8s_pods || true
        sleep 5
        continue
      fi

      unready_list="$(jq -r --argjson nss "$ns_json" '
        .items[]
        | select(.metadata.namespace as $ns | $nss | index($ns))
        | select(.status.phase != "Succeeded")
        | select((.metadata.ownerReferences // [] | any(.kind == "Job")) | not)
        | select(
            (.metadata.deletionTimestamp != null)
            or (.status.phase != "Running")
            or ((.status.containerStatuses // [] | length) == 0)
            or ((.status.containerStatuses // []) | any(.ready != true))
          )
        | "\(.metadata.namespace)/\(.metadata.name)(\(.status.phase // "Unknown"))"
      ' <<<"$pods_json" | tr '\n' ' ')"

      if [[ -z "$unready_list" ]]; then
        log "OK: All critical namespaces (${K8S_CRITICAL_NAMESPACES}) stabilized ($((SECONDS - start_s))s)"
        return 0
      fi
      log "Waiting for critical pods Ready (${elapsed}s/${K8S_STABILIZE_WAIT_SEC}s): ${unready_list}"
    fi
    sleep 10
  done
  log "WARN: Critical pods did not fully stabilize within ${K8S_STABILIZE_WAIT_SEC}s: ${unready_list:-unknown}"
  return 1
}

cmd_k8s_stabilize() {
  log "Starting k8s post-boot pod stabilization (dry_run=${DRY_RUN})..."
  wait_for_k8s_api_ready || return 1
  init_k8s_api || return 1
  wait_for_k8s_nodes_ready || return 1
  uncordon_ready_k8s_nodes || true

  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] sleep ${K8S_POD_SETTLE_SEC}s for kubelet pod status settle"
  elif (( K8S_POD_SETTLE_SEC > 0 )); then
    log "Waiting ${K8S_POD_SETTLE_SEC}s for kubelet pod status settle..."
    sleep "$K8S_POD_SETTLE_SEC"
  fi

  purge_unhealthy_k8s_pods || true
  wait_for_k8s_pods_stable || return 1

  if [[ -n "$K8S_INGRESS_VIP" ]]; then
    wait_for_port "K8s Ingress VIP" "$K8S_INGRESS_VIP" "$K8S_INGRESS_PORT" "$K8S_INGRESS_WAIT_SEC" || return 1
  fi
  log "K8s post-boot pod stabilization complete."
}

next_wake_epoch() {
  local wake_time="${PAPITA_AI_WAKE_TIME:-07:00:00}"
  local wake_tz="${PAPITA_WAKE_TZ:-America/Bogota}"
  local now_hm today_target
  now_hm="$(TZ="$wake_tz" date +%H%M)"
  if (( 10#$now_hm >= 10#${wake_time:0:2}${wake_time:3:2} )); then
    today_target="tomorrow ${wake_time}"
  else
    today_target="today ${wake_time}"
  fi
  TZ="$wake_tz" date -d "$today_target" +%s
}

cmd_off() {
  log "Starting lab power-off sequence (dry_run=${DRY_RUN}, retries=${OFF_RETRIES})..."
  local failures=0
  suspend_ai_host || failures=$((failures + 1))

  # Ordered PVE cluster shutdown via direct SSH:
  # 1. Stop guests & power off first peer (pve-003) while pve-001 + pve-004 + QDevice keep 3/4 quorum.
  # 2. Stop all guests (`pvenode stopall`) on remaining nodes (pve-004, pve-001) while still quorate,
  #    so no guest shutdowns remain when pve-001 loses quorum or watchdog-mux exits.
  # 3. Power off pve-004, then pve-001 last (with retries & port-down verification).
  local entry name mac ip port
  local peers=()
  local entry_pve=""
  for entry in "${PVE_ENTRIES[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if [[ "$name" == "pve-001" ]]; then
      entry_pve="$entry"
    else
      peers+=("$entry")
    fi
  done

  if (( ${#peers[@]} > 0 )); then
    IFS='|' read -r name mac ip port <<<"${peers[0]}"
    poweroff_pve_node "$name" "$ip" "$port" "true" || failures=$((failures + 1))
  fi

  local remaining=("${peers[@]:1}")
  [[ -n "$entry_pve" ]] && remaining+=("$entry_pve")

  local -a stopall_pids=()
  for entry in "${remaining[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if port_open "$ip" 22; then
      log "Stopping guests on PVE ${name} (${ip}) while quorate..."
      ( retry_cmd 2 5 "pvenode stopall on ${name}" ssh_exec "$ip" "pvenode stopall" || true ) &
      stopall_pids+=($!)
    fi
  done
  local pid
  for pid in "${stopall_pids[@]}"; do
    wait "$pid" || true
  done

  for entry in "${remaining[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    poweroff_pve_node "$name" "$ip" "$port" "false" || failures=$((failures + 1))
  done

  if [[ "$SHUTDOWN_TRUENAS" == "true" ]]; then
    shutdown_truenas || failures=$((failures + 1))
  else
    log "Skipping TrueNAS shutdown (PAPITA_SHUTDOWN_TRUENAS=false; TrueNAS cannot auto-start). Pass --with-truenas to force."
  fi

  if (( failures > 0 )); then
    log "ERROR: Lab power-off sequence finished with ${failures} failed host(s)."
    return 1
  fi
  log "Lab power-off sequence complete."
}

cmd_cycle() {
  local default_wait=15 wait_label="PVE power-off settle"
  if [[ "$SHUTDOWN_TRUENAS" == "true" ]]; then
    default_wait=90
    wait_label="TrueNAS power-off"
  fi
  local wait_s="${PAPITA_CYCLE_WAIT_SEC:-$default_wait}"
  log "Starting full lab power-cycle (dry_run=${DRY_RUN}, wait=${wait_s}s)..."
  cmd_off
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] sleep ${wait_s}s for ${wait_label} before power-on"
  else
    log "Waiting ${wait_s}s for ${wait_label} before power-on..."
    sleep "$wait_s"
  fi
  cmd_on
  log "Full lab power-cycle complete."
}

check_deps() {
  local -a deps=(jq curl ssh timeout)
  [[ "$ACTION" == "on" || "$ACTION" == "cycle" ]] && deps+=(wakeonlan)
  local cmd missing=()
  for cmd in "${deps[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if (( ${#missing[@]} > 0 )); then
    log "ERROR: Missing required command(s): ${missing[*]}"
    exit 1
  fi
}

acquire_lock() {
  [[ "$DRY_RUN" == "true" || "$ACTION" == "status" ]] && return 0
  command -v flock >/dev/null 2>&1 || return 0
  local lock_file="${PAPITA_LOCK_FILE:-/run/papita-lab-power.lock}"
  if [[ ! -w "$(dirname "$lock_file")" ]]; then
    lock_file="/tmp/papita-lab-power.lock"
  fi
  exec 9>"$lock_file"
  if ! flock -n 9; then
    log "ERROR: Another papita-lab-power.sh instance is already running (lock: ${lock_file})"
    exit 1
  fi
}

case "$ACTION" in
  on|off|cycle|k8s-start|k8s-stabilize|status) ;;
  *)
    echo "Usage: $0 {on|off|cycle|k8s-start|k8s-stabilize|status} [--dry-run] [--with-truenas] [--skip-k8s] [--skip-k8s-stabilize]" >&2
    exit 2
    ;;
esac

check_deps
acquire_lock
load_targets

case "$ACTION" in
  on)            cmd_on ;;
  off)           cmd_off ;;
  cycle)         cmd_cycle ;;
  k8s-start)     cmd_k8s_start ;;
  k8s-stabilize) cmd_k8s_stabilize ;;
  status)        cmd_status ;;
esac
