#!/usr/bin/env bash
set -euo pipefail

# --- Configuration -----------------------------------------------------------
IFACE=end0
MGMT_ADDR=192.168.2.2/24
INSTANCES=(sw-factory sw-vlan)
declare -A INSTANCE_IPS=([sw-factory]=192.168.2.3 [sw-vlan]=192.168.2.4)

# --- Resolve source directory from the script's own location -----------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- Helpers -----------------------------------------------------------------
step() { echo "==> $1"; }

trap 'echo "FAILED at line $LINENO — nothing further was done." >&2' ERR

# --- Root check --------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
    echo "Error: run with sudo." >&2
    exit 1
fi

# --- Preflight ---------------------------------------------------------------
step "Preflight checks"

BINARY="$REPO/target/release/sodola-switch-monitor"
if [[ ! -x "$BINARY" ]]; then
    echo "Error: release binary not found at $BINARY" >&2
    echo "  Build it first as ryan:  cd $REPO && build-in-scope cargo build --release" >&2
    exit 1
fi

SOURCE_FILES=(
    "$SCRIPT_DIR/sodola-switch-monitor@.service"
    "$SCRIPT_DIR/sodola-switch-monitor.sysusers"
    "$SCRIPT_DIR/sw-factory.hcl"
    "$SCRIPT_DIR/sw-factory.env"
    "$SCRIPT_DIR/sw-vlan.hcl"
    "$SCRIPT_DIR/sw-vlan.env"
)
for f in "${SOURCE_FILES[@]}"; do
    if [[ ! -f "$f" ]]; then
        echo "Error: missing source file: $f" >&2
        exit 1
    fi
done

for cmd in nmcli systemd-sysusers systemctl; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "Error: $cmd not found" >&2
        exit 1
    fi
done

CONN="$(nmcli -t -f GENERAL.CONNECTION device show "$IFACE" 2>/dev/null | cut -d: -f2-)"
if [[ -z "$CONN" ]]; then
    echo "Error: no active NetworkManager connection on $IFACE" >&2
    exit 1
fi
echo "    NM connection: $CONN"

# --- Install files -----------------------------------------------------------
step "Installing binary to /usr/local/bin"
install -m 755 "$BINARY" /usr/local/bin/sodola-switch-monitor

step "Installing sysusers config"
install -m 644 "$SCRIPT_DIR/sodola-switch-monitor.sysusers" /etc/sysusers.d/sodola-switch-monitor.conf
systemd-sysusers

step "Creating /etc/sodola-switch-monitor"
install -d -m 755 /etc/sodola-switch-monitor

step "Installing HCL configs"
install -m 644 "$SCRIPT_DIR/sw-factory.hcl" /etc/sodola-switch-monitor/
install -m 644 "$SCRIPT_DIR/sw-vlan.hcl" /etc/sodola-switch-monitor/

step "Installing env files (credentials)"
for inst in "${INSTANCES[@]}"; do
    dest="/etc/sodola-switch-monitor/${inst}.env"
    src="$SCRIPT_DIR/${inst}.env"
    if [[ -f "$dest" ]] && ! diff -q "$src" "$dest" &>/dev/null; then
        echo "    NOTICE: $dest already exists and differs — keeping existing (password may have been changed)"
    else
        install -m 640 -o root -g sodola "$src" "$dest"
    fi
done

step "Installing systemd unit"
install -m 644 "$SCRIPT_DIR/sodola-switch-monitor@.service" /etc/systemd/system/

step "Installing IPAddressAllow drop-ins"
for inst in "${INSTANCES[@]}"; do
    dir="/etc/systemd/system/sodola-switch-monitor@${inst}.service.d"
    mkdir -p "$dir"
    cat > "$dir/10-network.conf" <<EOF
[Service]
IPAddressDeny=any
IPAddressAllow=${INSTANCE_IPS[$inst]}
IPAddressAllow=localhost
EOF
done

step "Reloading systemd"
systemctl daemon-reload

# --- Management address ------------------------------------------------------
step "Ensuring management address $MGMT_ADDR on $IFACE"

CURRENT_ADDRS="$(nmcli -t -f ipv4.addresses connection show "$CONN" 2>/dev/null)"
MGMT_IP="${MGMT_ADDR%/*}"

if [[ "$CURRENT_ADDRS" != *"$MGMT_ADDR"* ]]; then
    echo "    Adding $MGMT_ADDR to connection '$CONN'"
    nmcli connection modify "$CONN" +ipv4.addresses "$MGMT_ADDR"
else
    echo "    $MGMT_ADDR already in connection"
fi

nmcli device reapply "$IFACE"

sleep 1
ADDR_OUT="$(ip -4 addr show dev "$IFACE")"
if ! grep -q "$MGMT_IP" <<< "$ADDR_OUT"; then
    echo "FAILED: $MGMT_IP not present on $IFACE after reapply" >&2
    exit 1
fi
if ! grep -q "dynamic" <<< "$ADDR_OUT"; then
    echo "WARNING: DHCP address may have been lost on $IFACE — check manually" >&2
fi
echo "    $MGMT_IP confirmed on $IFACE"

# --- Start services ----------------------------------------------------------
step "Enabling and (re)starting both instances"
for inst in "${INSTANCES[@]}"; do
    systemctl enable "sodola-switch-monitor@${inst}" 2>/dev/null
    systemctl restart "sodola-switch-monitor@${inst}"
done

echo "    Waiting 8 seconds for first intervals..."
sleep 8

# --- Verify ------------------------------------------------------------------
step "Checking service status"
ALL_OK=true
for inst in "${INSTANCES[@]}"; do
    unit="sodola-switch-monitor@${inst}"
    state="$(systemctl is-active "$unit" 2>/dev/null || true)"
    echo ""
    echo "  $unit: $state"
    journalctl -u "$unit" -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
    json="/run/sodola-switch-monitor/${inst}.json"
    if [[ -f "$json" ]]; then
        echo "    State file: $json (exists)"
    else
        echo "    State file: $json (NOT YET WRITTEN)"
    fi
    if [[ "$state" != "active" ]]; then
        ALL_OK=false
    fi
done

echo ""
if $ALL_OK; then
    echo "Done. Both instances are active and monitoring."
else
    echo "ERROR: one or more instances are not active." >&2
    exit 1
fi
echo "To uninstall: sudo $SCRIPT_DIR/uninstall.sh (see README, 'Disable and remove')"
