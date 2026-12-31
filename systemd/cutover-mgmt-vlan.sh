#!/usr/bin/env bash
# cutover-mgmt-vlan.sh — Segment management to VLAN 1 (tagged) on nogn-1.
#
# Run as root under tmux or systemd-run --scope:
#   sudo systemd-run --scope --unit=cutover bash systemd/cutover-mgmt-vlan.sh
#
# Modes: (default) cutover | --status | --selftest | --save | --rollback [--yes]
# NEVER saves to flash unless --save is given explicitly.
set -euo pipefail

# --- Constants ---
NOGN1=192.168.2.3; NOGN2=192.168.2.4
NOGN1_MAC="1C:2A:A3:1A:47:42"; NOGN2_MAC="1C:2A:A3:1A:47:06"
MGMT=192.168.2.2; MASK=24
IFACE=end0; VLAN_IFACE=end0.1
NM_CONN="Wired connection 1"; VLAN_CONN=end0-vlan1-mgmt
GATEWAY=10.13.14.1
MON=${SODOLA_MONITOR:-sodola-switch-monitor}
RYAN_HOME=/home/ryan
FIXTURE_DIR="${FIXTURE_DIR:-$(dirname "$0")/cutover-fixtures}"
LOG="/var/tmp/cutover-$(date +%Y%m%d-%H%M%S).log"

stage=init; MODE=cutover; YES=false
for arg in "$@"; do
  case $arg in
    --rollback) MODE=rollback ;; --save) MODE=save ;;
    --status) MODE=status ;; --selftest) MODE=selftest ;;
    --yes) YES=true ;;
    *) printf 'Usage: %s [--status|--selftest|--save|--rollback] [--yes]\n' "$0"; exit 1 ;;
  esac
done

die()  { printf 'FATAL: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
info() { printf '>>> %s\n' "$*"; }
confirm() {
  if [[ $YES == true ]]; then return 0; fi
  printf '%s Type YES: ' "$1"
  local c; read -r c
  [[ $c == YES ]] || { echo "Aborted."; exit 1; }
}

# --- Cleanup trap: asymmetric stage ⇒ rollback m2mini ---
cleanup() {
  local rc=$?
  if [[ $stage == asymmetric ]]; then
    warn "Exiting while asymmetric — rolling back m2mini"
    rollback_m2mini || warn "m2mini rollback incomplete"
  fi
  exit "$rc"
}
trap cleanup EXIT

# --- Switch helpers ---
sw() { local url=$1; shift; runuser -u ryan -- env HOME="$RYAN_HOME" "$MON" --url "$url" "$@"; }

get_json() {
  local addr=$1 mac=$2 json actual
  json=$(sw "http://$addr" json) || die "Cannot reach $addr"
  actual=$(jq -r '.info.mac_address' <<< "$json")
  [[ ${actual^^} == "${mac^^}" ]] || die "MAC mismatch at $addr: want $mac got $actual"
  printf '%s' "$json"
}

garp() { arping -U -c 1 -I "$VLAN_IFACE" "$MGMT" >/dev/null 2>&1 || true; }
get_json_asym() { garp; get_json "$@"; }

# --- State detection (jq on `sodola-switch-monitor json` output) ---
state_of_nogn1() {
  local j=$1 v10 v1u p1 p8 p9
  v10=$(jq '[.vlans[] | select(.vid==10)] | length' <<< "$j")
  v1u=$(jq -r '.vlans[] | select(.vid==1) | .untagged_ports' <<< "$j")
  p1=$(jq '.pvid[] | select(.port==1) | .pvid' <<< "$j")
  p8=$(jq '.pvid[] | select(.port==8) | .pvid' <<< "$j")
  p9=$(jq '.pvid[] | select(.port==9) | .pvid' <<< "$j")
  if [[ $v10 == 0 && $p1 == 1 ]]; then echo factory; return; fi
  if [[ $v10 -ge 1 && $p1 == 1 && $p8 == 1 ]]; then echo phase2; return; fi
  if [[ $v10 -ge 1 && $p1 == 10 && $p8 == 10 && $p9 == 1 ]]; then
    if [[ $v1u == "-" || -z $v1u ]]; then echo target; else echo phase3; fi
    return
  fi
  echo unknown
}

state_of_nogn2() {
  local j=$1 v10 v1u p1 p9
  v10=$(jq '[.vlans[] | select(.vid==10)] | length' <<< "$j")
  v1u=$(jq -r '.vlans[] | select(.vid==1) | .untagged_ports' <<< "$j")
  p1=$(jq '.pvid[] | select(.port==1) | .pvid' <<< "$j")
  p9=$(jq '.pvid[] | select(.port==9) | .pvid' <<< "$j")
  if [[ $v10 == 0 && $p1 == 1 ]]; then echo factory; return; fi
  if [[ $v10 -ge 1 && $p1 == 10 && $p9 == 1 ]]; then
    if [[ $v1u == "-" || -z $v1u ]]; then echo target; return; fi
  fi
  echo unknown
}

# --- m2mini network: tagged VLAN 1 + asymmetric helpers ---
setup_m2mini() {
  info "Preflight: rp_filter"
  local rp_all rp_end0 eff
  rp_all=$(< /proc/sys/net/ipv4/conf/all/rp_filter)
  rp_end0=$(< /proc/sys/net/ipv4/conf/end0/rp_filter)
  eff=$(( rp_all > rp_end0 ? rp_all : rp_end0 ))
  (( eff == 2 )) || die "rp_filter effective=$eff (need 2): all=$rp_all end0=$rp_end0"

  info "Creating NM VLAN connection $VLAN_CONN"
  if ! grep -qx "$VLAN_CONN" < <(nmcli -t -f NAME connection show 2>/dev/null); then
    nmcli connection add type vlan con-name "$VLAN_CONN" \
      ifname "$VLAN_IFACE" dev "$IFACE" id 1 \
      ipv4.method manual ipv4.addresses "$MGMT/$MASK" \
      ipv4.never-default yes ipv6.method disabled \
      connection.autoconnect yes >/dev/null
  fi
  nmcli connection up "$VLAN_CONN" >/dev/null 2>&1 || true
  sleep 1
  ip link show "$VLAN_IFACE" >/dev/null 2>&1 || die "$VLAN_IFACE did not come up"

  if grep -q "$MGMT" < <(ip -4 addr show dev "$IFACE" 2>/dev/null); then
    info "Moving $MGMT from $IFACE to $VLAN_IFACE"
    nmcli connection modify "$NM_CONN" -ipv4.addresses "$MGMT/$MASK" 2>/dev/null || true
    if ! nmcli device reapply "$IFACE" 2>/dev/null; then
      warn "reapply failed; using ip addr del"
      ip addr del "$MGMT/$MASK" dev "$IFACE" 2>/dev/null || true
    fi
  fi

  info "Permanent neighbors on $VLAN_IFACE"
  ip neigh replace "$NOGN1" lladdr "${NOGN1_MAC,,}" dev "$VLAN_IFACE" nud permanent
  ip neigh replace "$NOGN2" lladdr "${NOGN2_MAC,,}" dev "$VLAN_IFACE" nud permanent
  stage=asymmetric
  garp
}

rollback_m2mini() {
  info "Rolling back m2mini: $MGMT back to $IFACE"
  nmcli connection modify "$NM_CONN" +ipv4.addresses "$MGMT/$MASK" 2>/dev/null || true
  if ! nmcli device reapply "$IFACE" 2>/dev/null; then
    warn "reapply failed; ip addr add as stopgap"
    ip addr add "$MGMT/$MASK" dev "$IFACE" 2>/dev/null || true
  fi
  nmcli connection delete "$VLAN_CONN" 2>/dev/null || true
  stage=init
}

# --- Selftest: validate state detection against fixture JSON ---
do_selftest() {
  local pass=0 fail=0 j
  _chk() {
    local n=$1 exp=$2 got=$3
    if [[ $got == "$exp" ]]; then printf 'PASS: %-35s = %s\n' "$n" "$got"; ((++pass))
    else printf 'FAIL: %-35s exp=%s got=%s\n' "$n" "$exp" "$got"; ((++fail)); fi
  }
  for spec in nogn1-current:factory nogn1-phase2:phase2 nogn1-phase3:phase3 nogn1-target:target; do
    local f=${spec%%:*} exp=${spec##*:}
    if [[ ! -f $FIXTURE_DIR/$f.json ]]; then printf 'SKIP: %s\n' "$f"; continue; fi
    j=$(< "$FIXTURE_DIR/$f.json"); _chk "state_of_nogn1($f)" "$exp" "$(state_of_nogn1 "$j")"
  done
  for spec in nogn2-current:target nogn2-factory:factory; do
    local f=${spec%%:*} exp=${spec##*:}
    if [[ ! -f $FIXTURE_DIR/$f.json ]]; then printf 'SKIP: %s\n' "$f"; continue; fi
    j=$(< "$FIXTURE_DIR/$f.json"); _chk "state_of_nogn2($f)" "$exp" "$(state_of_nogn2 "$j")"
  done
  printf '\n%d passed, %d failed\n' "$pass" "$fail"
  (( fail == 0 ))
}

# --- Status ---
do_status() {
  [[ $EUID -eq 0 ]] || die "Must run as root"
  local j1 j2 s1 s2
  j1=$(get_json "$NOGN1" "$NOGN1_MAC"); s1=$(state_of_nogn1 "$j1")
  j2=$(get_json "$NOGN2" "$NOGN2_MAC"); s2=$(state_of_nogn2 "$j2")
  printf 'nogn-1 (%s): %s\nnogn-2 (%s): %s\nm2mini: ' "$NOGN1" "$s1" "$NOGN2" "$s2"
  if grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null); then
    printf '%s on %s (tagged)\n' "$MGMT" "$VLAN_IFACE"
  elif grep -q "$MGMT" < <(ip -4 addr show dev "$IFACE" 2>/dev/null); then
    printf '%s on %s (untagged)\n' "$MGMT" "$IFACE"
  else
    printf 'address not found\n'
  fi
}

# --- Save: verify target state, save to flash ---
do_save() {
  [[ $EUID -eq 0 ]] || die "Must run as root"
  local j1 j2 s1 s2
  j1=$(get_json "$NOGN1" "$NOGN1_MAC"); s1=$(state_of_nogn1 "$j1")
  j2=$(get_json "$NOGN2" "$NOGN2_MAC"); s2=$(state_of_nogn2 "$j2")
  [[ $s1 == target ]] || die "nogn-1: $s1 (need target)"
  [[ $s2 == target ]] || die "nogn-2: $s2 (need target)"
  grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null) \
    || die "m2mini not on VLAN interface"
  confirm "Save to flash on BOTH switches (irreversible without factory reset)."
  sw "http://$NOGN1" save || die "save nogn-1 failed"
  sw "http://$NOGN2" save || die "save nogn-2 failed"
  info "Both switches saved to flash"
}

# --- Rollback: reverse nogn-1 (leave VLAN 10), don't touch nogn-2 ---
do_rollback() {
  [[ $EUID -eq 0 ]] || die "Must run as root"
  if grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null); then
    ip neigh replace "$NOGN1" lladdr "${NOGN1_MAC,,}" dev "$VLAN_IFACE" nud permanent 2>/dev/null || true
    stage=asymmetric
  fi
  local gj=get_json
  if [[ $stage == asymmetric ]]; then gj=get_json_asym; fi
  local j s
  j=$("$gj" "$NOGN1" "$NOGN1_MAC"); s=$(state_of_nogn1 "$j")
  info "nogn-1: $s"
  confirm "Rollback nogn-1 (leave VLAN 10 in place)."
  case $s in
    factory) info "Already factory-like" ;;
    target)
      info "VLAN 1 -> untagged on ports 1-8"
      garp; sw "http://$NOGN1" set-vlan 1 --ports U,U,U,U,U,U,U,U,T 2>/dev/null || true
      sleep 2
      ;&
    phase3)
      info "PVIDs -> 1 on ports 1-8"
      garp
      if ! sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
        printf '\n!!! PVID REVERT FAILED — POWER-CYCLE NOGN-1 !!!\n\n'
        die "Cannot revert PVIDs"
      fi
      ;;
    phase2) info "PVIDs already 1" ;;
    *) die "Cannot rollback from state: $s" ;;
  esac
  if j=$("$gj" "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
    info "After rollback: $(state_of_nogn1 "$j") (VLAN 10 left)"
  else
    warn "Cannot verify post-rollback state"
  fi
  if [[ $stage == asymmetric ]]; then rollback_m2mini; fi
}

# --- Cutover ---
do_cutover() {
  [[ $EUID -eq 0 ]] || die "Must run as root"
  for cmd in jq arping nmcli; do command -v "$cmd" >/dev/null || die "$cmd not found"; done

  info "Reading switch state"
  local j1 j2 s1 s2
  j1=$(get_json "$NOGN1" "$NOGN1_MAC"); s1=$(state_of_nogn1 "$j1")
  j2=$(get_json "$NOGN2" "$NOGN2_MAC"); s2=$(state_of_nogn2 "$j2")
  info "nogn-1: $s1  nogn-2: $s2"
  [[ $s2 == target ]] || die "nogn-2 must be target (got $s2)"
  [[ $s1 != unknown ]] || die "Cannot determine nogn-1 state"
  if [[ $s1 == target ]]; then info "Already target"; exit 0; fi

  printf '\nPlan: VLAN 1 tagged + VLAN 10 untagged on nogn-1. Not saved to flash.\n'
  confirm "Proceed with cutover."

  # Phase 1: asymmetric management path
  setup_m2mini
  info "Testing tagged management path"
  get_json_asym "$NOGN1" "$NOGN1_MAC" >/dev/null
  info "Tagged management works"

  # Phase 2: VLAN 10 on nogn-1
  if [[ $s1 == factory ]]; then
    info "Phase 2: VLAN 10 on nogn-1 (ports 1-8 untagged, 9 tagged)"
    garp; sw "http://$NOGN1" set-vlan 10 --name lan --ports U,U,U,U,U,U,U,U,T \
      || die "set-vlan 10 failed"
    j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC"); s1=$(state_of_nogn1 "$j1")
    [[ $s1 == phase2 ]] || die "Expected phase2, got $s1"
    info "Phase 2 OK"
  fi

  # Phase 3: PVIDs to 10 on ports 1-8
  if [[ $s1 == phase2 ]]; then
    info "Phase 3: PVID 10 on ports 1-8"
    garp; sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 10 --accept all \
      || die "set-pvid failed"
    if ! ping -c 3 -W 2 "$GATEWAY" >/dev/null 2>&1; then
      warn "Gateway lost — reverting PVIDs"
      garp
      if sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
        info "PVIDs reverted"
      else
        printf '\n!!! CANNOT REVERT PVIDs — POWER-CYCLE NOGN-1 !!!\n\n'
      fi
      die "Phase 3: gateway lost"
    fi
    if ! j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
      warn "Management lost (gateway OK) — reverting PVIDs"
      garp
      if ! sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
        printf '\n!!! CANNOT REVERT — POWER-CYCLE NOGN-1 !!!\n\n'
      fi
      die "Phase 3: management lost"
    fi
    s1=$(state_of_nogn1 "$j1")
    [[ $s1 == phase3 ]] || die "Expected phase3, got $s1"
    info "Phase 3 OK"
  fi

  # Phase 4: prune VLAN 1 to tagged-only on ports 1,9
  if [[ $s1 == phase3 ]]; then
    info "Phase 4: VLAN 1 -> tagged-only (port 1,9)"
    garp; sw "http://$NOGN1" set-vlan 1 --ports T,X,X,X,X,X,X,X,T 2>/dev/null || true
    sleep 2
    if ! j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
      printf '\n!!! NOGN-1 UNREACHABLE AFTER VLAN 1 PRUNE !!!\n'
      printf '!!! Power-cycle nogn-1 (not saved to flash) !!!\n\n'
      die "Phase 4: unreachable"
    fi
    s1=$(state_of_nogn1 "$j1")
    [[ $s1 == target ]] || die "Expected target, got $s1"
    if j2=$(get_json_asym "$NOGN2" "$NOGN2_MAC" 2>/dev/null); then
      s2=$(state_of_nogn2 "$j2")
      if [[ $s2 != target ]]; then warn "nogn-2: $s2 (expected target)"; fi
    else
      warn "nogn-2 unreachable during verification"
    fi
    stage=finished
    info "Phase 4 OK — target reached"
  fi

  # Clean up asymmetric helpers (no longer needed in target state)
  ip neigh del "$NOGN1" dev "$VLAN_IFACE" 2>/dev/null || true
  ip neigh del "$NOGN2" dev "$VLAN_IFACE" 2>/dev/null || true

  printf '\n=== CUTOVER COMPLETE (not saved to flash) ===\n'
  printf 'Test connectivity, then: sudo bash %s --save\n' "$0"
}

# --- Main ---
if [[ $MODE != selftest ]]; then
  exec > >(tee -a "$LOG") 2>&1
  printf '=== cutover-mgmt-vlan %s %s ===\nLog: %s\n' "$MODE" "$(date -Iseconds)" "$LOG"
fi
case $MODE in
  selftest) do_selftest ;; status) do_status ;; save) do_save ;;
  rollback) do_rollback ;; cutover) do_cutover ;;
esac
