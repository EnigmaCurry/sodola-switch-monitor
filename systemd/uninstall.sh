#!/usr/bin/env bash
set -euo pipefail

step() { echo "==> $1"; }

if [[ $EUID -ne 0 ]]; then
    echo "Error: run with sudo." >&2
    exit 1
fi

INSTANCES=(sw-factory sw-vlan)

step "Disabling and stopping instances"
for inst in "${INSTANCES[@]}"; do
    systemctl disable --now "sodola-switch-monitor@${inst}" 2>/dev/null || true
done

step "Removing unit and drop-in directories"
rm -f /etc/systemd/system/sodola-switch-monitor@.service
for inst in "${INSTANCES[@]}"; do
    rm -rf "/etc/systemd/system/sodola-switch-monitor@${inst}.service.d"
done
systemctl daemon-reload

step "Removing config directory"
rm -rf /etc/sodola-switch-monitor

step "Removing binary"
rm -f /usr/local/bin/sodola-switch-monitor

step "Removing sysusers file"
rm -f /etc/sysusers.d/sodola-switch-monitor.conf

echo ""
echo "Done. The 'sodola' user and the management address are left in place."
echo "To remove them by hand:"
echo "  sudo userdel sodola"
echo "  sudo nmcli connection modify \"CONN_NAME\" -ipv4.addresses 192.168.2.2/24"
echo "  sudo nmcli device reapply end0"
