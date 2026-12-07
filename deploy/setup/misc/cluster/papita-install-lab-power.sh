#!/usr/bin/env bash
# Install/update scheduled lab power-off/on scripts and systemd timers on the QDevice host (172.16.0.99).
# Run from the repo's cluster bundle directory on the QDevice host, or via:
#   ssh root@172.16.0.99 'bash -s' < deploy/setup/misc/cluster/papita-install-lab-power.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OFF_CALENDAR="${PAPITA_OFF_CALENDAR:-*-*-* 23:00:00 America/Bogota}"
ON_CALENDAR="${PAPITA_ON_CALENDAR:-*-*-* 07:00:00 America/Bogota}"

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wakeonlan python3-websockets

install -d -m 0755 /usr/local/sbin /root/papita-k8s-maintenance /etc/papita
install -m 0755 "${SCRIPT_DIR}/papita-lab-power.sh" /usr/local/sbin/papita-lab-power.sh
install -m 0755 "${SCRIPT_DIR}/papita-truenas-shutdown.py" /usr/local/sbin/papita-truenas-shutdown.py
if [[ -f "${SCRIPT_DIR}/default.wol.macs" && "${SCRIPT_DIR}" != "/root/papita-k8s-maintenance" ]]; then
  install -m 0644 "${SCRIPT_DIR}/default.wol.macs" /root/papita-k8s-maintenance/default.wol.macs
fi

cat > /etc/systemd/system/papita-lab-power-off.service <<'EOF'
[Unit]
Description=Papita Lab Scheduled Power-Off
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/papita-lab-power.sh off
EOF

cat > /etc/systemd/system/papita-lab-power-off.timer <<EOF
[Unit]
Description=Scheduled Papita Lab Power-Off (${OFF_CALENDAR})

[Timer]
OnCalendar=${OFF_CALENDAR}
Persistent=false

[Install]
WantedBy=timers.target
EOF

cat > /etc/systemd/system/papita-lab-power-on.service <<'EOF'
[Unit]
Description=Papita Lab Scheduled Power-On
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/papita-lab-power.sh on
EOF

cat > /etc/systemd/system/papita-lab-power-on.timer <<EOF
[Unit]
Description=Scheduled Papita Lab Power-On (${ON_CALENDAR})

[Timer]
OnCalendar=${ON_CALENDAR}
Persistent=false

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now papita-lab-power-off.timer papita-lab-power-on.timer
systemctl list-timers --no-pager 'papita-lab-power-*'
