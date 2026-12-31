#!/usr/bin/env bash
set -euo pipefail

# --- Configuration -----------------------------------------------------------
IFACE=end0
MGMT_ADDR=192.168.2.2/24
INSTANCES=(nogn-1 nogn-2)
declare -A INSTANCE_IPS=([nogn-1]=192.168.2.3 [nogn-2]=192.168.2.4)

# Migration: old instance names -> new instance names
declare -A MIGRATE_MAP=([sw-factory]=nogn-1 [sw-vlan]=nogn-2)

# --- Resolve source directory from the script's own location -----------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- Arguments ----------------------------------------------------------------
BASELINES_DIR="$SCRIPT_DIR"
while [[ $# -gt 0 ]]; do
    case $1 in
        --baselines) BASELINES_DIR="$(cd "$2" && pwd)" || exit 1; shift 2 ;;
        *) echo "Usage: $0 [--baselines DIR]" >&2; exit 1 ;;
    esac
done
for inst in "${INSTANCES[@]}"; do
    [[ -f "$BASELINES_DIR/${inst}.hcl" ]] \
        || { echo "Error: missing baseline: $BASELINES_DIR/${inst}.hcl" >&2; exit 1; }
done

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
    "$BASELINES_DIR/nogn-1.hcl"
    "$SCRIPT_DIR/nogn-1.env"
    "$BASELINES_DIR/nogn-2.hcl"
    "$SCRIPT_DIR/nogn-2.env"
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

# --- Migrate old instance names ----------------------------------------------
step "Migrating old instance names (if any)"
for old_name in "${!MIGRATE_MAP[@]}"; do
    new_name="${MIGRATE_MAP[$old_name]}"
    unit="sodola-switch-monitor@${old_name}"

    # Stop and disable the old instance (tolerate not-found)
    if systemctl is-enabled "$unit" &>/dev/null || systemctl is-active "$unit" &>/dev/null; then
        echo "    Stopping old instance: $old_name"
        systemctl disable --now "$unit" 2>/dev/null || true
    fi

    # Remove old drop-in directory
    old_dropin="/etc/systemd/system/sodola-switch-monitor@${old_name}.service.d"
    if [[ -d "$old_dropin" ]]; then
        echo "    Removing old drop-in: $old_dropin"
        rm -rf "$old_dropin"
    fi

    # Carry env file: if old exists and new does not, move it (preserves changed password)
    old_env="/etc/sodola-switch-monitor/${old_name}.env"
    new_env="/etc/sodola-switch-monitor/${new_name}.env"
    if [[ -f "$old_env" ]] && [[ ! -f "$new_env" ]]; then
        echo "    Carrying env file: $old_name.env -> $new_name.env"
        mv "$old_env" "$new_env"
    elif [[ -f "$old_env" ]]; then
        echo "    Removing old env file: $old_name.env (new already exists)"
        rm -f "$old_env"
    fi

    # Remove old HCL config
    old_hcl="/etc/sodola-switch-monitor/${old_name}.hcl"
    if [[ -f "$old_hcl" ]]; then
        echo "    Removing old HCL: $old_name.hcl"
        rm -f "$old_hcl"
    fi

    # Remove stale state file
    old_state="/run/sodola-switch-monitor/${old_name}.json"
    if [[ -f "$old_state" ]]; then
        echo "    Removing stale state file: $old_state"
        rm -f "$old_state"
    fi
done

# --- Install files -----------------------------------------------------------
step "Installing binary to /usr/local/bin"
install -m 755 "$BINARY" /usr/local/bin/sodola-switch-monitor

step "Installing sysusers config"
install -m 644 "$SCRIPT_DIR/sodola-switch-monitor.sysusers" /etc/sysusers.d/sodola-switch-monitor.conf
systemd-sysusers

step "Creating /etc/sodola-switch-monitor"
install -d -m 755 /etc/sodola-switch-monitor

step "Installing HCL configs (from $BASELINES_DIR)"
for inst in "${INSTANCES[@]}"; do
    install -m 644 "$BASELINES_DIR/${inst}.hcl" /etc/sodola-switch-monitor/
done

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
VLAN_CONN=end0-vlan1-mgmt
VLAN_IFACE=end0.1
MGMT_IP="${MGMT_ADDR%/*}"

# Detect segmented baselines (PVID 10 in any HCL)
SEGMENTED_BASELINES=false
for inst in "${INSTANCES[@]}"; do
    if grep -q 'pvid.*=.*10' "$BASELINES_DIR/${inst}.hcl" 2>/dev/null; then
        SEGMENTED_BASELINES=true
        break
    fi
done

VLAN_CONN_EXISTS=false
if nmcli -t -f NAME connection show 2>/dev/null | grep -qx "$VLAN_CONN"; then
    VLAN_CONN_EXISTS=true
fi

# Cross-check baselines vs VLAN connection
if [[ $SEGMENTED_BASELINES == true && $VLAN_CONN_EXISTS == false ]]; then
    echo "WARNING: segmented baselines but NM connection '$VLAN_CONN' does not exist" >&2
    echo "    Run the cutover first: sudo bash $SCRIPT_DIR/cutover-mgmt-vlan.sh" >&2
fi
if [[ $SEGMENTED_BASELINES == false && $VLAN_CONN_EXISTS == true ]]; then
    echo "WARNING: factory baselines but NM connection '$VLAN_CONN' exists (segmented setup)" >&2
    echo "    Consider: sudo bash $SCRIPT_DIR/install.sh --baselines $SCRIPT_DIR/segmented" >&2
fi

if [[ $VLAN_CONN_EXISTS == true ]]; then
    step "Ensuring management address $MGMT_ADDR on $VLAN_IFACE (segmented)"
    if ! nmcli -t -f GENERAL.STATE connection show "$VLAN_CONN" 2>/dev/null | grep -q activated; then
        echo "    Bringing up $VLAN_CONN"
        nmcli connection up "$VLAN_CONN" 2>/dev/null || true
        sleep 1
    fi
    if ! ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null | grep -q "$MGMT_IP"; then
        echo "FAILED: $MGMT_IP not on $VLAN_IFACE after bringing up $VLAN_CONN" >&2
        exit 1
    fi
    echo "    $MGMT_IP confirmed on $VLAN_IFACE"
    # Remove stale address from end0 if still there
    END0_ADDRS="$(nmcli -t -f ipv4.addresses connection show "$CONN" 2>/dev/null)"
    if [[ "$END0_ADDRS" == *"$MGMT_ADDR"* ]]; then
        echo "    Removing stale $MGMT_ADDR from '$CONN' on $IFACE"
        nmcli connection modify "$CONN" -ipv4.addresses "$MGMT_ADDR"
        nmcli device reapply "$IFACE" 2>/dev/null || echo "    WARNING: reapply $IFACE failed — remove address manually" >&2
    fi
else
    step "Ensuring management address $MGMT_ADDR on $IFACE"
    CURRENT_ADDRS="$(nmcli -t -f ipv4.addresses connection show "$CONN" 2>/dev/null)"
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
fi

# --- Start services ----------------------------------------------------------
step "Enabling and (re)starting instances (one at a time)"
for inst in "${INSTANCES[@]}"; do
    unit="sodola-switch-monitor@${inst}"
    systemctl enable "$unit" 2>/dev/null
    systemctl restart "$unit"
    for _try in 1 2 3 4 5; do
        state="$(systemctl is-active "$unit" 2>/dev/null || true)"
        [[ "$state" == "active" ]] && break
        sleep 2
    done
done

echo "    Waiting 5 seconds for first intervals..."
sleep 5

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

    # Check if the switch is not yet reachable (login failed in journal)
    RECENT="$(journalctl -u "$unit" -n 3 --no-pager 2>/dev/null)"
    if grep -q "login failed" <<< "$RECENT"; then
        echo "    NOTE: $inst cannot reach its switch yet — the daemon will keep retrying"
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
