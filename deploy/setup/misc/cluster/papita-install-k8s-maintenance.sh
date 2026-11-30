#!/usr/bin/env bash
# Install /usr/local/sbin/papita-k8s-ha-maintenance.sh, daily cron, and logrotate on a PVE node.
set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "$0")")"
SRC_SCRIPT="${SCRIPT_DIR}/papita-k8s-ha-maintenance.sh"
SRC_ENV_EXAMPLE="${SCRIPT_DIR}/default.k8s-maintenance.env.example"

DEST_SCRIPT="/usr/local/sbin/papita-k8s-ha-maintenance.sh"
ENV_FILE="/etc/default/papita-k8s-maintenance"
CRON_FILE="/etc/cron.d/papita-k8s-maintenance"
LOGROTATE_FILE="/etc/logrotate.d/papita-k8s-maintenance"
LOG_FILE="/var/log/papita-k8s-maintenance.log"
CRON_SCHEDULE="${PAPITA_K8S_MAINT_CRON:-15 3 * * *}"

if [[ ! -f "$SRC_SCRIPT" ]]; then
    echo "[ERROR] Missing ${SRC_SCRIPT}" >&2
    exit 1
fi

install -m 0755 "$SRC_SCRIPT" "$DEST_SCRIPT"
mkdir -p /etc/papita
chmod 0700 /etc/papita

if [[ ! -f "$ENV_FILE" && -f "$SRC_ENV_EXAMPLE" ]]; then
    install -m 0644 "$SRC_ENV_EXAMPLE" "$ENV_FILE"
    echo "[INFO] Created ${ENV_FILE} from example defaults."
else
    echo "[INFO] Preserved existing ${ENV_FILE}."
fi

CRON_PREFIX=""
if ! command -v pvesh >/dev/null 2>&1 && command -v nice >/dev/null 2>&1; then
    # Keep corosync-qnetd / Grafana priority intact on QDevice Raspberry Pi
    CRON_PREFIX="nice -n 10 "
    if command -v ionice >/dev/null 2>&1; then
        CRON_PREFIX="ionice -c3 ${CRON_PREFIX}"
    fi
fi

cat <<EOF >"${CRON_FILE}.tmp"
# Papita: Daily K8s + PVE HA Manager maintenance and cleanup.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
${CRON_SCHEDULE} root ${CRON_PREFIX}${DEST_SCRIPT} >>${LOG_FILE} 2>&1
EOF
chmod 0644 "${CRON_FILE}.tmp"
mv -f "${CRON_FILE}.tmp" "$CRON_FILE"

cat <<EOF >"${LOGROTATE_FILE}.tmp"
${LOG_FILE}
/var/log/papita-k8s-maintenance.jsonl {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    create 0640 root adm
}
EOF
chmod 0644 "${LOGROTATE_FILE}.tmp"
mv -f "${LOGROTATE_FILE}.tmp" "$LOGROTATE_FILE"

touch "$LOG_FILE" /var/log/papita-k8s-maintenance.jsonl
chmod 0640 "$LOG_FILE" /var/log/papita-k8s-maintenance.jsonl
mkdir -p /var/lib/papita
chmod 0700 /var/lib/papita

echo "[INFO] Installed ${DEST_SCRIPT}, ${CRON_FILE} (${CRON_SCHEDULE}), and ${LOGROTATE_FILE}."
echo "[INFO] Ensure /etc/papita/k8s-maintenance.token is from k8s-maintenance-rbac.yaml (not prometheus-external)."
