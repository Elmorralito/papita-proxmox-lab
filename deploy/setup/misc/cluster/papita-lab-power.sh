#!/usr/bin/env bash
# Programmatic lab power-on / power-off orchestrator designed to run on the always-on QDevice host (172.16.0.99).
# Usage: papita-lab-power.sh {on|off|cycle|status} [--dry-run]
set -euo pipefail

ACTION="${1:-}"
DRY_RUN=false
if [[ "${2:-}" == "--dry-run" ]]; then
  DRY_RUN=true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_WOL_FILE="/root/papita-k8s-maintenance/default.wol.macs"
[[ -f "$DEFAULT_WOL_FILE" ]] || DEFAULT_WOL_FILE="${SCRIPT_DIR}/default.wol.macs"
WOL_MACS_FILE="${PAPITA_WOL_MACS_FILE:-$DEFAULT_WOL_FILE}"

TRUENAS_ENV_FILE="${TRUENAS_ENV_FILE:-/etc/papita/truenas.env}"
SSH_KEY="${PAPITA_SSH_KEY:-/root/.ssh/id_ed25519_lab}"
WOL_WAIT_SEC="${PAPITA_WOL_WAIT_SEC:-300}"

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
  local elapsed=0
  while ! port_open "$host" "$port"; do
    if (( elapsed >= timeout_s )); then
      log "WARN: ${name} (${host}:${port}) did not respond within ${timeout_s}s"
      return 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  log "OK: ${name} (${host}:${port}) is reachable (${elapsed}s)"
}

wait_for_port_down() {
  local name="$1" host="$2" port="$3" timeout_s="$4"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] wait_for_port_down ${name} ${host}:${port} (timeout=${timeout_s}s)"
    return 0
  fi
  local elapsed=0
  while port_open "$host" "$port"; do
    if (( elapsed >= timeout_s )); then
      log "WARN: ${name} (${host}:${port}) still reachable after ${timeout_s}s"
      return 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  log "OK: ${name} (${host}:${port}) is down (${elapsed}s)"
}

ssh_exec() {
  local host="$1"; shift
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${host}" "$@"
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
  log "Starting lab power-on sequence (dry_run=${DRY_RUN})..."
  if [[ -n "$TRUENAS_IP" ]]; then
    if port_open "$TRUENAS_IP" "$TRUENAS_PORT"; then
      log "TrueNAS (${TRUENAS_IP}) already up"
    else
      log "Waking TrueNAS (${TRUENAS_MAC})..."
      run wakeonlan "$TRUENAS_MAC"
      wait_for_port "TrueNAS NFS" "$TRUENAS_IP" "$TRUENAS_PORT" "$WOL_WAIT_SEC"
    fi
  fi

  local entry name mac ip port
  for entry in "${PVE_ENTRIES[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if port_open "$ip" "$port"; then
      log "PVE ${name} (${ip}) already up"
    else
      log "Waking PVE ${name} (${mac})..."
      run wakeonlan "$mac"
    fi
  done
  for entry in "${PVE_ENTRIES[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    wait_for_port "PVE ${name}" "$ip" "$port" "$WOL_WAIT_SEC" || true
  done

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

next_wake_epoch() {
  local wake_time="${PAPITA_AI_WAKE_TIME:-07:00:00}"
  local wake_tz="${PAPITA_WAKE_TZ:-America/New_York}"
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
  log "Starting lab power-off sequence (dry_run=${DRY_RUN})..."
  if [[ -n "$AI_IP" ]]; then
    if port_open "$AI_IP" 22; then
      local wake_epoch
      wake_epoch="$(next_wake_epoch)"
      log "Suspending ${AI_NAME} (${AI_IP}) via rtcwake -m mem until epoch ${wake_epoch}..."
      run ssh_exec "$AI_IP" "nohup rtcwake -m mem -t ${wake_epoch} >/var/log/papita-rtcwake.log 2>&1 </dev/null &" || true
    else
      log "${AI_NAME} (${AI_IP}) already unreachable"
    fi
  fi

  # Ordered PVE cluster shutdown via direct SSH:
  # 1. Stop guests & power off first peer (pve-003) while pve-001 + pve-004 + QDevice keep 3/4 quorum.
  # 2. Stop all guests (`pvenode stopall`) on remaining nodes (pve-004, pve-001) while still quorate,
  #    so no guest shutdowns remain when pve-001 loses quorum or watchdog-mux exits.
  # 3. Power off pve-004, then pve-001 last (ignoring SSH exit 255 on socket close).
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
    if port_open "$ip" 22; then
      log "Stopping guests and powering off PVE ${name} (${ip})..."
      run ssh_exec "$ip" "pvenode stopall || true; nohup systemctl poweroff >/dev/null 2>&1 </dev/null &" || true
      wait_for_port_down "PVE ${name}" "$ip" "$port" 180 || true
    else
      log "PVE ${name} (${ip}) already unreachable"
    fi
  fi

  local remaining=("${peers[@]:1}")
  [[ -n "$entry_pve" ]] && remaining+=("$entry_pve")

  for entry in "${remaining[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if port_open "$ip" 22; then
      log "Stopping guests on PVE ${name} (${ip}) while quorate..."
      run ssh_exec "$ip" "pvenode stopall || true" || true
    fi
  done

  for entry in "${remaining[@]}"; do
    IFS='|' read -r name mac ip port <<<"$entry"
    if port_open "$ip" 22; then
      log "Powering off PVE ${name} (${ip})..."
      run ssh_exec "$ip" "nohup systemctl poweroff >/dev/null 2>&1 </dev/null &" || true
      wait_for_port_down "PVE ${name}" "$ip" "$port" 180 || true
    else
      log "PVE ${name} (${ip}) already unreachable"
    fi
  done

  if [[ -n "$TRUENAS_IP" ]]; then
    if port_open "$TRUENAS_IP" 443; then
      if [[ ! -f "$TRUENAS_ENV_FILE" ]]; then
        log "ERROR: ${TRUENAS_ENV_FILE} missing; cannot shut down TrueNAS"
        return 1
      fi
      log "Scheduling TrueNAS shutdown (${TRUENAS_IP})..."
      if [[ "$DRY_RUN" == "true" ]]; then
        log "[DRY-RUN] source ${TRUENAS_ENV_FILE} && python3 ${SCRIPT_DIR}/papita-truenas-shutdown.py --delay 60"
      else
        set -a
        # shellcheck disable=SC1090
        source "$TRUENAS_ENV_FILE"
        set +a
        python3 "${SCRIPT_DIR}/papita-truenas-shutdown.py" --delay 60 --reason "Scheduled 23:00 lab power-off"
      fi
    else
      log "TrueNAS (${TRUENAS_IP}) already unreachable"
    fi
  fi
  log "Lab power-off sequence complete."
}

cmd_cycle() {
  local wait_s="${PAPITA_CYCLE_WAIT_SEC:-90}"
  log "Starting full lab power-cycle (dry_run=${DRY_RUN}, wait=${wait_s}s)..."
  cmd_off
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] sleep ${wait_s}s for TrueNAS power-off before power-on"
  else
    log "Waiting ${wait_s}s for TrueNAS power-off before power-on..."
    sleep "$wait_s"
  fi
  cmd_on
  log "Full lab power-cycle complete."
}

load_targets

case "$ACTION" in
  on)     cmd_on ;;
  off)    cmd_off ;;
  cycle)  cmd_cycle ;;
  status) cmd_status ;;
  *)
    echo "Usage: $0 {on|off|cycle|status} [--dry-run]" >&2
    exit 2
    ;;
esac
