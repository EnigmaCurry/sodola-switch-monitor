#!/usr/bin/env bash
# cutover-mgmt-vlan.sh — Segment management to VLAN 1 (tagged) on both switches.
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
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FIXTURE_DIR="${FIXTURE_DIR:-$SCRIPT_DIR/cutover-fixtures}"
LOG="/var/tmp/cutover-$(date +%Y%m%d-%H%M%S).log"

# State-detection constants (jq signature and expected PVID strings)
_JQ_SIG='([.vlans | sort_by(.vid)[] | "\(.vid):\(.member_ports):\(.tagged_ports):\(.untagged_ports)"] | join(";")) as $v | ([.pvid | sort_by(.port)[] | "\(.port):\(.pvid):\(.accepted_frame_type)"] | join(";")) as $p | "\($v)|\($p)"'
_PV1="1:1:All;2:1:All;3:1:All;4:1:All;5:1:All;6:1:All;7:1:All;8:1:All;9:1:Tagged Only"
_PVS_ALL="1:10:All;2:10:All;3:10:All;4:10:All;5:10:All;6:10:All;7:10:All;8:10:All;9:1:Tagged Only"
_PVS1="1:10:All;2:10:Untagged Only;3:10:Untagged Only;4:10:Untagged Only;5:10:Untagged Only;6:10:Untagged Only;7:10:Untagged Only;8:10:Untagged Only;9:1:Tagged Only"
_PVS2="1:10:Untagged Only;2:10:Untagged Only;3:10:Untagged Only;4:10:Untagged Only;5:10:Untagged Only;6:10:Untagged Only;7:10:Untagged Only;8:10:Untagged Only;9:1:Tagged Only"

# Isolation: VLAN 20 on nogn-1; router port 6 carries VLAN 20 tagged;
# isolated port 7 is untagged VLAN 20 only.
ISO_VLAN=20; ISO_NAME=isolated; ISO_ROUTER_PORT=6; ISO_PORT=7
_PVS1_ISO="1:10:All;2:10:Untagged Only;3:10:Untagged Only;4:10:Untagged Only;5:10:Untagged Only;6:10:All;7:20:Untagged Only;8:10:Untagged Only;9:1:Tagged Only"

stage=init; switch_touched=false; MODE=cutover; YES=false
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
power_cycle_msg() {
  printf '\n!!! %s !!!\n' "$1"
  printf '!!! Power-cycle nogn-1; if nogn-2 also unreachable, power-cycle it too !!!\n'
  printf '!!! Both return to their saved state at their saved IPs and passwords !!!\n\n'
}

# --- Cleanup trap: state-aware rollback when exiting while asymmetric ---
cleanup() {
  local rc=$?
  if [[ $stage != asymmetric ]]; then exit "$rc"; fi
  warn "Exiting while asymmetric — reading nogn-1 to decide rollback"
  local cj cs
  if cj=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
    cs=$(state_of_nogn1 "$cj")
  else
    cs=unreachable
  fi
  case $cs in
    factory|phase2)
      info "nogn-1 is $cs — untagged management is correct"
      rollback_m2mini || warn "m2mini rollback incomplete"
      info "Result: m2mini untagged, switches at $cs"
      ;;
    phase3)
      warn "nogn-1 has PVIDs=10 — reverting PVIDs to 1"
      garp
      if sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
        local vj vs
        if vj=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
          vs=$(state_of_nogn1 "$vj")
          if [[ $vs == phase2 || $vs == factory ]]; then
            info "nogn-1 reverted to $vs"
            rollback_m2mini || warn "m2mini rollback incomplete"
            info "Result: m2mini untagged, nogn-1 at $vs"
          else
            warn "Result: nogn-1 is $vs after revert — m2mini left tagged (permanent neighbors in place)"
            printf 'Re-run: sudo bash %s\n' "$0"
          fi
        else
          warn "Result: cannot verify nogn-1 — m2mini left tagged (permanent neighbors in place)"
          printf 'Re-run: sudo bash %s\n' "$0"
        fi
      else
        warn "Result: cannot reach nogn-1 to revert PVIDs — m2mini left tagged (permanent neighbors in place)"
        printf 'Re-run: sudo bash %s\n' "$0"
      fi
      ;;
    phase4|phase5|target)
      info "nogn-1 is $cs — keeping m2mini tagged"
      ip neigh del "$NOGN1" dev "$VLAN_IFACE" 2>/dev/null || true
      ip neigh del "$NOGN2" dev "$VLAN_IFACE" 2>/dev/null || true
      if get_json "$NOGN1" "$NOGN1_MAC" >/dev/null 2>&1 \
         && get_json "$NOGN2" "$NOGN2_MAC" >/dev/null 2>&1; then
        info "Result: symmetric tagged management confirmed; m2mini stays on $VLAN_IFACE"
      else
        warn "Result: symmetric management not fully verified; m2mini stays on $VLAN_IFACE"
      fi
      ;;
    *)
      rollback_m2mini || warn "m2mini rollback incomplete"
      local uj us
      if uj=$(get_json "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
        us=$(state_of_nogn1 "$uj")
        info "Result: m2mini back to untagged; switches reachable via untagged (nogn-1: $us). No power-cycle needed."
        if [[ $switch_touched == false ]]; then
          info "nogn-1 did not answer tagged management on port 1, or the asymmetric path does not work on this host"
        fi
      else
        power_cycle_msg "NOGN-1 ${cs^^} DURING CLEANUP"
        info "Result: m2mini rolled back to untagged"
      fi
      ;;
  esac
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

# --- State detection (exact jq signature match) ---
state_of_nogn1() {
  local sig
  sig=$(jq -r "$_JQ_SIG" <<< "$1") || { echo unknown; return; }
  case $sig in
    "1:1-9:9:1-8|$_PV1")                       echo factory ;;
    "1:1-9:9:1-8;10:1-9:9:1-8|$_PV1")          echo phase2 ;;
    "1:1-9:9:1-8;10:1-9:9:1-8|$_PVS_ALL")      echo phase3 ;;
    "1:1,9:1,9:-;10:1-9:9:1-8|$_PVS_ALL")      echo phase4 ;;
    "1:1,9:1,9:-;10:1-9:9:1-8|$_PVS1")         echo phase5 ;;
    "1:1,9:1,9:-;10:1-6,8-9:9:1-6,8;20:6-7:6:7|$_PVS1_ISO") echo target ;;
    *)                                           echo unknown ;;
  esac
}
state_of_nogn2() {
  local sig
  sig=$(jq -r "$_JQ_SIG" <<< "$1") || { echo unknown; return; }
  case $sig in
    "1:1-9:9:1-8|$_PV1")                       echo factory ;;
    "1:9:9:-;10:1-8:-:1-8|$_PVS_ALL")          echo pre ;;
    "1:9:9:-;10:1-9:9:1-8|$_PVS_ALL")          echo phase4 ;;
    "1:9:9:-;10:1-9:9:1-8|$_PVS2")             echo target ;;
    *)                                           echo unknown ;;
  esac
}

# --- Preflight ---
preflight() {
  for cmd in jq arping nmcli ip runuser; do
    command -v "$cmd" >/dev/null || die "$cmd not found"
  done
  runuser -u ryan -- sh -c "command -v '$MON'" >/dev/null 2>&1 \
    || die "$MON not found for user ryan"
  local rp_all rp_end0 eff
  rp_all=$(< /proc/sys/net/ipv4/conf/all/rp_filter)
  rp_end0=$(< /proc/sys/net/ipv4/conf/end0/rp_filter)
  eff=$(( rp_all > rp_end0 ? rp_all : rp_end0 ))
  (( eff == 2 )) || die "rp_filter effective=$eff (need 2): all=$rp_all end0=$rp_end0"
  ping -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1 || die "Cannot ping gateway $GATEWAY"
  local active
  active=$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
    | grep ":${IFACE}$" | head -1 | cut -d: -f1) || true
  [[ $active == "$NM_CONN" ]] \
    || die "'$NM_CONN' not active on $IFACE (active: ${active:-none})"
}

# --- m2mini network: tagged VLAN 1 + asymmetric helpers ---
setup_m2mini() {
  stage=asymmetric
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
  grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null) \
    || die "$MGMT not on $VLAN_IFACE after connection up"

  if grep -q "$MGMT" < <(ip -4 addr show dev "$IFACE" 2>/dev/null); then
    info "Moving $MGMT from $IFACE to $VLAN_IFACE"
    nmcli connection modify "$NM_CONN" -ipv4.addresses "$MGMT/$MASK" 2>/dev/null || true
    if ! nmcli device reapply "$IFACE" 2>/dev/null; then
      warn "reapply failed; using ip addr del"
      ip addr del "$MGMT/$MASK" dev "$IFACE" 2>/dev/null || true
    fi
    if grep -q "$MGMT" < <(ip -4 addr show dev "$IFACE" 2>/dev/null); then
      die "$MGMT still on $IFACE after move; tagged tests would be unreliable"
    fi
    grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null) \
      || die "$MGMT lost from $VLAN_IFACE during move"
  fi
  info "Permanent neighbors on $VLAN_IFACE"
  ip neigh replace "$NOGN1" lladdr "${NOGN1_MAC,,}" dev "$VLAN_IFACE" nud permanent
  ip neigh replace "$NOGN2" lladdr "${NOGN2_MAC,,}" dev "$VLAN_IFACE" nud permanent
  garp
  local rt
  rt=$(ip -o route get "$NOGN1" 2>/dev/null) || die "No route to $NOGN1"
  [[ $rt == *"dev $VLAN_IFACE"* ]] || die "Route to $NOGN1 not via $VLAN_IFACE: $rt"
  rt=$(ip -o route get "$NOGN2" 2>/dev/null) || die "No route to $NOGN2"
  [[ $rt == *"dev $VLAN_IFACE"* ]] || die "Route to $NOGN2 not via $VLAN_IFACE: $rt"
}

rollback_m2mini() {
  info "Rolling back m2mini: $MGMT back to $IFACE"
  ip neigh del "$NOGN1" dev "$VLAN_IFACE" 2>/dev/null || true
  ip neigh del "$NOGN2" dev "$VLAN_IFACE" 2>/dev/null || true
  nmcli connection modify "$NM_CONN" +ipv4.addresses "$MGMT/$MASK" 2>/dev/null || true
  if ! nmcli device reapply "$IFACE" 2>/dev/null; then
    warn "reapply failed; ip addr add as stopgap"
    ip addr add "$MGMT/$MASK" dev "$IFACE" 2>/dev/null || true
  fi
  nmcli connection delete "$VLAN_CONN" 2>/dev/null || true
  stage=init
}

# --- Selftest ---
do_selftest() {
  local pass=0 fail=0 j
  _chk() {
    local n=$1 exp=$2 got=$3
    if [[ $got == "$exp" ]]; then printf 'PASS: %-40s = %s\n' "$n" "$got"; ((++pass))
    else printf 'FAIL: %-40s exp=%s got=%s\n' "$n" "$exp" "$got"; ((++fail)); fi
  }
  for spec in nogn1-current:factory nogn1-phase2:phase2 nogn1-phase3:phase3 \
              nogn1-phase4:phase4 nogn1-phase5:phase5 nogn1-target:target \
              nogn1-bad-pvid:unknown; do
    local f=${spec%%:*} exp=${spec##*:}
    if [[ ! -f $FIXTURE_DIR/$f.json ]]; then printf 'SKIP: %s (missing)\n' "$f"; continue; fi
    j=$(< "$FIXTURE_DIR/$f.json"); _chk "state_of_nogn1($f)" "$exp" "$(state_of_nogn1 "$j")"
  done
  for spec in nogn2-pre:pre nogn2-factory:factory nogn2-phase4:phase4 \
              nogn2-target:target nogn2-bad-accept:unknown; do
    local f=${spec%%:*} exp=${spec##*:}
    if [[ ! -f $FIXTURE_DIR/$f.json ]]; then printf 'SKIP: %s (missing)\n' "$f"; continue; fi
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
  else printf 'address not found\n'; fi
}

# --- Save ---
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

# --- Rollback (nogn-1 only, leaves VLAN 10, does not touch nogn-2) ---
do_rollback() {
  [[ $EUID -eq 0 ]] || die "Must run as root"
  preflight
  if grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null); then
    ip neigh replace "$NOGN1" lladdr "${NOGN1_MAC,,}" dev "$VLAN_IFACE" nud permanent 2>/dev/null || true
    stage=asymmetric
  fi
  local gj=get_json
  if [[ $stage == asymmetric ]]; then gj=get_json_asym; fi
  local j s
  j=$("$gj" "$NOGN1" "$NOGN1_MAC"); s=$(state_of_nogn1 "$j")
  info "nogn-1: $s"
  confirm "Rollback nogn-1 (leave VLAN 10 in place, do not touch nogn-2)."
  case $s in
    factory) info "Already factory-like" ;;
    target)
      info "Undoing port $ISO_PORT isolation"
      garp; sw "http://$NOGN1" set-pvid --ports $ISO_PORT --pvid 10 --accept untag-only 2>/dev/null || true
      garp; sw "http://$NOGN1" set-vlan 10 --name lan --ports U,U,U,U,U,U,U,U,T 2>/dev/null || true
      garp; sw "http://$NOGN1" delete-vlan $ISO_VLAN 2>/dev/null || true
      garp; sw "http://$NOGN1" set-pvid --ports $ISO_ROUTER_PORT --pvid 10 --accept untag-only 2>/dev/null || true
      ;&
    phase5)
      info "Reverting untag-only to All on nogn-1 ports 2-8"
      garp; sw "http://$NOGN1" set-pvid --ports 2,3,4,5,6,7,8 --pvid 10 --accept all 2>/dev/null || true
      ;&
    phase4)
      info "VLAN 1 -> untagged on ports 1-8"
      garp; sw "http://$NOGN1" set-vlan 1 --ports U,U,U,U,U,U,U,U,T 2>/dev/null || true
      sleep 2
      ;&
    phase3)
      info "PVIDs -> 1 on ports 1-8"
      garp
      if ! sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
        power_cycle_msg "PVID REVERT FAILED"
        die "Cannot revert PVIDs"
      fi
      ;;
    phase2) info "PVIDs already 1" ;;
    *) die "Cannot rollback from state: $s" ;;
  esac
  if j=$("$gj" "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
    info "After rollback: $(state_of_nogn1 "$j") (VLAN 10 left)"
  else warn "Cannot verify post-rollback state"; fi
  if [[ $stage == asymmetric ]]; then rollback_m2mini; fi
}

# --- Cutover ---
do_cutover() {
  [[ $EUID -eq 0 ]] || die "Must run as root"
  preflight
  info "Reading switch state"
  local j1 j2 s1 s2
  j1=$(get_json "$NOGN1" "$NOGN1_MAC"); s1=$(state_of_nogn1 "$j1")
  j2=$(get_json "$NOGN2" "$NOGN2_MAC"); s2=$(state_of_nogn2 "$j2")
  info "nogn-1: $s1  nogn-2: $s2"
  [[ $s1 != unknown ]] || die "Cannot determine nogn-1 state"
  [[ $s2 != unknown ]] || die "Cannot determine nogn-2 state"
  [[ $s2 == pre || $s2 == phase4 || $s2 == target ]] \
    || die "nogn-2 must be pre, phase4, or target (got $s2)"

  if [[ $s1 == target || $s1 == phase5 || $s1 == phase4 ]]; then
    # Already past Phase 4 — ensure m2mini is on tagged VLAN
    if ! grep -q "$MGMT" < <(ip -4 addr show dev "$VLAN_IFACE" 2>/dev/null); then
      info "nogn-1 $s1, moving m2mini to $VLAN_IFACE"
      setup_m2mini
    fi
    # Fix nogn-2 trunk if still pre
    if [[ $s2 == pre ]]; then
      info "VLAN 10 trunk on nogn-2 port 9"
      local gj=get_json
      if [[ $stage == asymmetric ]]; then gj=get_json_asym; fi
      garp 2>/dev/null || true
      switch_touched=true
      sw "http://$NOGN2" set-vlan 10 --name lan --ports U,U,U,U,U,U,U,U,T \
        || die "set-vlan 10 on nogn-2 failed"
      j2=$("$gj" "$NOGN2" "$NOGN2_MAC"); s2=$(state_of_nogn2 "$j2")
      [[ $s2 == phase4 ]] || die "nogn-2 expected phase4, got $s2"
      info "nogn-2 now phase4"
    fi
  else
    printf '\nPlan: VLAN 1 tagged + VLAN 10 untagged on nogn-1.'
    if [[ $s2 == pre ]]; then printf ' VLAN 10 trunk on nogn-2 port 9.'; fi
    printf ' Not saved to flash.\n'
    confirm "Proceed with cutover."

    # Phase 1: asymmetric management path
    setup_m2mini
    info "Testing tagged management path"
    get_json_asym "$NOGN1" "$NOGN1_MAC" >/dev/null
    get_json_asym "$NOGN2" "$NOGN2_MAC" >/dev/null
    info "Tagged management works for both switches"

    # Phase 2: VLAN 10 on nogn-1
    if [[ $s1 == factory ]]; then
      info "Phase 2: VLAN 10 on nogn-1 (ports 1-8 untagged, 9 tagged)"
      switch_touched=true
      garp; sw "http://$NOGN1" set-vlan 10 --name lan --ports U,U,U,U,U,U,U,U,T \
        || die "set-vlan 10 on nogn-1 failed"
      j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC"); s1=$(state_of_nogn1 "$j1")
      [[ $s1 == phase2 ]] || die "Expected phase2, got $s1"
      info "Phase 2 OK"
    fi

    # Fix nogn-2 trunk if still pre (before Phase 3, harmless here)
    if [[ $s2 == pre ]]; then
      info "VLAN 10 trunk on nogn-2 port 9"
      switch_touched=true
      garp; sw "http://$NOGN2" set-vlan 10 --name lan --ports U,U,U,U,U,U,U,U,T \
        || die "set-vlan 10 on nogn-2 failed"
      j2=$(get_json_asym "$NOGN2" "$NOGN2_MAC"); s2=$(state_of_nogn2 "$j2")
      [[ $s2 == phase4 ]] || die "nogn-2 expected phase4, got $s2"
      info "nogn-2 now phase4"
    fi

    # Phase 3: PVIDs to 10 on nogn-1 ports 1-8
    if [[ $s1 == phase2 ]]; then
      info "Phase 3: PVID 10 on nogn-1 ports 1-8"
      switch_touched=true
      garp; sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 10 --accept all \
        || die "set-pvid failed"
      if ! ping -c 3 -W 2 "$GATEWAY" >/dev/null 2>&1; then
        warn "Gateway lost — reverting PVIDs"
        garp
        if sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
          info "PVIDs reverted"
        else power_cycle_msg "CANNOT REACH NOGN-1 TO REVERT PVIDs"; fi
        die "Phase 3: gateway lost"
      fi
      if ! j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
        warn "Management lost (gateway OK) — reverting PVIDs"
        garp
        if ! sw "http://$NOGN1" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 1 --accept all 2>/dev/null; then
          power_cycle_msg "CANNOT REACH NOGN-1 TO REVERT PVIDs"
        fi
        die "Phase 3: management lost"
      fi
      s1=$(state_of_nogn1 "$j1")
      [[ $s1 == phase3 ]] || die "Expected phase3, got $s1"
      info "Phase 3 OK"
    fi

    # Phase 4: prune VLAN 1 to tagged-only on nogn-1 ports 1,9
    if [[ $s1 == phase3 ]]; then
      info "Phase 4: VLAN 1 -> tagged-only (port 1,9) on nogn-1"
      switch_touched=true
      garp; sw "http://$NOGN1" set-vlan 1 --ports T,X,X,X,X,X,X,X,T 2>/dev/null || true
      sleep 2
      if ! j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
        die "Phase 4: cannot reach nogn-1 after VLAN 1 prune"
      fi
      s1=$(state_of_nogn1 "$j1")
      [[ $s1 == phase4 ]] || die "Expected phase4, got $s1"
      info "Phase 4 OK"
    fi
  fi

  # Phase 5: untag-only on access ports (port 1 on nogn-1 stays All: m2mini sends tagged VLAN 1)
  if [[ $s1 == phase4 ]]; then
    info "Phase 5: untag-only on nogn-1 ports 2-8"
    switch_touched=true
    garp 2>/dev/null || true
    sw "http://$NOGN1" set-pvid --ports 2,3,4,5,6,7,8 --pvid 10 --accept untag-only \
      || die "set-pvid untag-only on nogn-1 failed"
    j1=$(get_json_asym "$NOGN1" "$NOGN1_MAC" 2>/dev/null) \
      || die "Phase 5: cannot reach nogn-1 after untag-only"
    s1=$(state_of_nogn1 "$j1")
    [[ $s1 == phase5 ]] || die "nogn-1 expected phase5 after untag-only, got $s1"
    info "nogn-1 now phase5"
  fi
  if [[ $s2 == phase4 ]]; then
    info "Phase 5: untag-only on nogn-2 ports 1-8"
    switch_touched=true
    garp 2>/dev/null || true
    sw "http://$NOGN2" set-pvid --ports 1,2,3,4,5,6,7,8 --pvid 10 --accept untag-only \
      || die "set-pvid untag-only on nogn-2 failed"
    j2=$(get_json_asym "$NOGN2" "$NOGN2_MAC" 2>/dev/null) \
      || die "Phase 5: cannot reach nogn-2 after untag-only"
    s2=$(state_of_nogn2 "$j2")
    [[ $s2 == target ]] || die "nogn-2 expected target after untag-only, got $s2"
    info "nogn-2 now target"
  fi

  # Symmetric management test: remove all asymmetric helpers
  ip neigh del "$NOGN1" dev "$VLAN_IFACE" 2>/dev/null || true
  ip neigh del "$NOGN2" dev "$VLAN_IFACE" 2>/dev/null || true
  ip neigh flush dev "$VLAN_IFACE" 2>/dev/null || true
  if j1=$(get_json "$NOGN1" "$NOGN1_MAC" 2>/dev/null) \
     && j2=$(get_json "$NOGN2" "$NOGN2_MAC" 2>/dev/null); then
    stage=symmetric
    s1=$(state_of_nogn1 "$j1"); s2=$(state_of_nogn2 "$j2")
    if [[ $s1 != phase5 && $s1 != target ]]; then
      local sig; sig=$(jq -r "$_JQ_SIG" <<< "$j1")
      printf '\nWARNING: nogn-1 is %s (expected phase5 or target)\nSignature: %s\n' "$s1" "$sig" >&2
      exit 1
    fi
    if [[ $s2 != target ]]; then
      local sig; sig=$(jq -r "$_JQ_SIG" <<< "$j2")
      printf '\nWARNING: nogn-2 is %s (expected target)\nSignature: %s\n' "$s2" "$sig" >&2
      exit 1
    fi
    info "Symmetric tagged management confirmed for both switches"
  else
    warn "Symmetric management failed — restoring asymmetric helpers"
    ip neigh replace "$NOGN1" lladdr "${NOGN1_MAC,,}" dev "$VLAN_IFACE" nud permanent
    ip neigh replace "$NOGN2" lladdr "${NOGN2_MAC,,}" dev "$VLAN_IFACE" nud permanent
    die "Symmetric management not achieved"
  fi

  # Phase 6: isolate port on nogn-1 into its own VLAN
  if [[ $s1 == phase5 ]]; then
    info "Phase 6: isolating port $ISO_PORT into VLAN $ISO_VLAN on nogn-1"
    switch_touched=true
    # Port 6 must accept all frame types to carry VLAN 20 tagged
    sw "http://$NOGN1" set-pvid --ports $ISO_ROUTER_PORT --pvid 10 --accept all \
      || die "Phase 6: set port $ISO_ROUTER_PORT accept all failed"
    # Create VLAN 20: port 6 tagged (router uplink), port 7 untagged (isolated device)
    sw "http://$NOGN1" set-vlan $ISO_VLAN --name $ISO_NAME --ports X,X,X,X,X,T,U,X,X \
      || die "Phase 6: set-vlan $ISO_VLAN failed"
    # Port 7 PVID -> VLAN 20, untag-only
    sw "http://$NOGN1" set-pvid --ports $ISO_PORT --pvid $ISO_VLAN --accept untag-only \
      || die "Phase 6: set port $ISO_PORT PVID $ISO_VLAN failed"
    # Remove port 7 from VLAN 10
    sw "http://$NOGN1" set-vlan 10 --name lan --ports U,U,U,U,U,U,X,U,T \
      || die "Phase 6: remove port $ISO_PORT from VLAN 10 failed"
    j1=$(get_json "$NOGN1" "$NOGN1_MAC" 2>/dev/null) \
      || die "Phase 6: cannot reach nogn-1 after isolation"
    s1=$(state_of_nogn1 "$j1")
    [[ $s1 == target ]] || die "nogn-1 expected target after isolation, got $s1"
    info "nogn-1 now target (port $ISO_PORT isolated to VLAN $ISO_VLAN)"
  fi
  stage=finished

  # Final report
  printf '\n=== CUTOVER COMPLETE (not saved to flash) ===\n'
  printf 'Gateway: '
  if ping -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1; then printf 'reachable\n'; else printf 'UNREACHABLE\n'; fi
  printf 'nogn-1 (%s): ' "$NOGN1"
  if j1=$(get_json "$NOGN1" "$NOGN1_MAC" 2>/dev/null); then
    printf '%s — %s\n' "$(state_of_nogn1 "$j1")" \
      "$(jq -r '.info | "\(.device_type) \(.firmware_version) MAC \(.mac_address)"' <<< "$j1")"
  else printf 'unreachable\n'; fi
  printf 'nogn-2 (%s): ' "$NOGN2"
  if j2=$(get_json "$NOGN2" "$NOGN2_MAC" 2>/dev/null); then
    printf '%s — %s\n' "$(state_of_nogn2 "$j2")" \
      "$(jq -r '.info | "\(.device_type) \(.firmware_version) MAC \(.mac_address)"' <<< "$j2")"
  else printf 'unreachable\n'; fi
  printf '\nNext steps:\n'
  printf '  1. Test connectivity: ssh, web traffic, all VLANs\n'
  printf '  2. Save to flash: sudo bash %s --save\n' "$0"
  printf '  3. Update baselines: sudo bash %s/install.sh --baselines %s/segmented\n' "$SCRIPT_DIR" "$SCRIPT_DIR"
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
