#!/usr/bin/env bash
set -euo pipefail

step() { echo "==> $1"; }

if [[ $EUID -ne 0 ]]; then
    echo "Error: run with sudo." >&2
    exit 1
fi

# Current and legacy instance names
ALL_INSTANCES=(nogn-1 nogn-2 sw-factory sw-vlan)

step "Disabling and stopping instances"
for inst in "${ALL_INSTANCES[@]}"; do
    systemctl disable --now "sodola-switch-monitor@${inst}" 2>/dev/null || true
done

step "Removing unit and drop-in directories"
rm -f /etc/systemd/system/sodola-switch-monitor@.service
for inst in "${ALL_INSTANCES[@]}"; do
    rm -rf "/etc/systemd/system/sodola-switch-monitor@${inst}.service.d"
done
systemctl daemon-reload

step "Removing config directory"
rm -rf /etc/sodola-switch-monitor

step "Removing binary"
rm -f /usr/local/bin/sodola-switch-monitor

step "Removing sysusers file"
rm -f /etc/sysusers.d/sodola-switch-monitor.conf

step "Removing stale state files"
rm -f /run/sodola-switch-monitor/nogn-1.json /run/sodola-switch-monitor/nogn-2.json
rm -f /run/sodola-switch-monitor/sw-factory.json /run/sodola-switch-monitor/sw-vlan.json

echo ""
echo "Done. The 'sodola' user and the management address are left in place."
echo "To remove them by hand:"
echo "  sudo userdel sodola"
if nmcli -t -f NAME connection show 2>/dev/null | grep -qx "end0-vlan1-mgmt"; then
    echo ""
    echo "Management address is on end0.1 (NM connection end0-vlan1-mgmt, segmented setup)."
    echo "The VLAN connection is NOT removed by this script."
    echo "To remove it and move the address back to end0:"
    echo "  sudo nmcli connection delete end0-vlan1-mgmt"
    echo "  sudo nmcli connection modify \"Wired connection 1\" +ipv4.addresses 192.168.2.2/24"
    echo "  sudo nmcli device reapply end0"
else
    echo "  sudo nmcli connection modify \"Wired connection 1\" -ipv4.addresses 192.168.2.2/24"
    echo "  sudo nmcli device reapply end0"
fi
