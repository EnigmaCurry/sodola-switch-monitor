# systemd service for sodola-switch-monitor

Template service that monitors two Sodola SL-SWTGW218AS switches.
Each instance (`nogn-1`, `nogn-2`) has its own HCL config, env file,
and state snapshot.

The service runs in **monitor-only** (`--dry-run`) mode by default: it
reads the switch state every 60 seconds, compares it against the desired
config, logs any discrepancies, and writes a JSON snapshot. It never
writes to the switch.

## The switches

| Instance | Address | MAC | Firmware | State |
|----------|---------|-----|----------|-------|
| `nogn-1` | `192.168.2.3` | `1c:2a:a3:1a:47:42` | V1.9 | Factory defaults (VLAN 1 only) |
| `nogn-2` | `192.168.2.4` | `1c:2a:a3:1a:47:06` | V0.6 | Factory defaults (VLAN 1 only) |

Both are connected via port 9 (SFP+). They shipped with the same factory
IP (`192.168.2.1`) and have been moved to their own addresses.

**Rule: never leave a managed switch on 192.168.2.1.** Anything answering
there is unconfigured and must be given its own address before the service
is enabled for it.

**WARNING: factory password.** Both switches ship with `admin`/`admin`.
Anyone on the management subnet can administer them until the password is
changed through each switch's web UI (System > User Account).

## MAC identity guard

Each env file sets `SODOLA_MAC` (or the HCL `switch` block sets `mac`) to
the expected MAC address. At the start of each interval, `supervise` calls
`info` and compares the response's MAC. On mismatch it logs a warning,
marks the state file with `identity_mismatch: true`, and skips the interval.
If `info` fails and the MAC cannot be verified, writes are skipped for that
interval (fail closed); the state file is marked `identity_unverified: true`.
Dry-run mode still reads and reports when unverified.

The comparison ignores case and separators: `1C:2A:A3:1A:47:42`,
`1c-2a-a3-1a-47-42`, and `1c2aa31a4742` all match.

## Firmware differences

The V0.6 switch (`nogn-2`) uses "Device Type" in its info page instead of
"Device Model" (V1.9). The parser handles both. If other firmware-dependent
quirks appear, check which switch answered by its MAC in the state file.

## Prerequisites

The management subnet (192.168.2.0/24) must be reachable on the interface
connected to the switches. On m2mini, `end0` carries both the main DHCP
address and the management address.

### Make the management address permanent

Add a second static address to the existing NetworkManager connection
(works alongside DHCP, survives reboot):

```bash
sudo nmcli connection modify "Wired connection 1" +ipv4.addresses 192.168.2.2/24
sudo nmcli connection up "Wired connection 1"
```

Verify: `ip -4 addr show end0` should list both 10.13.14.20 and 192.168.2.2.

To remove it later:
```bash
sudo nmcli connection modify "Wired connection 1" -ipv4.addresses 192.168.2.2/24
sudo nmcli connection up "Wired connection 1"
```

## Install

Build in the worktree, then run the install script:

```bash
cd /var/tmp/sodola-service
build-in-scope cargo build --release
sudo systemd/install.sh
```

The script:
- Migrates from old instance names (`sw-factory`, `sw-vlan`) if present:
  stops them, carries env files to the new names (preserving changed
  passwords), and removes their drop-ins and state files
- Installs the binary to `/usr/local/bin/`
- Creates the `sodola` system user
- Copies HCL configs and env files to `/etc/sodola-switch-monitor/`
  (existing env files that differ are left alone with a warning)
- Installs the unit and per-instance IPAddressAllow drop-ins
- Adds the management address `192.168.2.2/24` to `end0` via
  NetworkManager if not already present (`nmcli device reapply`, no link bounce)
- Enables and starts both instances, then verifies they are active

To remove everything: `sudo systemd/uninstall.sh` (leaves the `sodola`
user and the management address; prints manual commands for those).

<details>
<summary>Manual install steps (reference)</summary>

```bash
# 1. Install binary
sudo install -m 755 /var/tmp/sodola-service/target/release/sodola-switch-monitor /usr/local/bin/

# 2. Create system user
sudo install -m 644 /var/tmp/sodola-service/systemd/sodola-switch-monitor.sysusers /etc/sysusers.d/sodola-switch-monitor.conf
sudo systemd-sysusers

# 3. Create config directory
sudo install -d -m 755 /etc/sodola-switch-monitor

# 4. Install HCL configs
sudo install -m 644 /var/tmp/sodola-service/systemd/nogn-1.hcl /etc/sodola-switch-monitor/
sudo install -m 644 /var/tmp/sodola-service/systemd/nogn-2.hcl /etc/sodola-switch-monitor/

# 5. Create env files with credentials and expected MACs
sudo install -m 640 -o root -g sodola /var/tmp/sodola-service/systemd/nogn-1.env /etc/sodola-switch-monitor/
sudo install -m 640 -o root -g sodola /var/tmp/sodola-service/systemd/nogn-2.env /etc/sodola-switch-monitor/

# 6. Install the unit
sudo install -m 644 /var/tmp/sodola-service/systemd/sodola-switch-monitor@.service /etc/systemd/system/

# 7. Lock each instance to its switch's IP (recommended)
sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@nogn-1.service.d
sudo tee /etc/systemd/system/sodola-switch-monitor@nogn-1.service.d/10-network.conf > /dev/null <<'EOF'
[Service]
IPAddressDeny=any
IPAddressAllow=192.168.2.3
IPAddressAllow=localhost
EOF

sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@nogn-2.service.d
sudo tee /etc/systemd/system/sodola-switch-monitor@nogn-2.service.d/10-network.conf > /dev/null <<'EOF'
[Service]
IPAddressDeny=any
IPAddressAllow=192.168.2.4
IPAddressAllow=localhost
EOF

# 8. Start both instances
sudo systemctl daemon-reload
sudo systemctl enable --now sodola-switch-monitor@nogn-1 sodola-switch-monitor@nogn-2
```

</details>

## Check

```bash
systemctl status sodola-switch-monitor@nogn-1 sodola-switch-monitor@nogn-2
journalctl -u 'sodola-switch-monitor@*' -f
jq . /run/sodola-switch-monitor/nogn-1.json
jq . /run/sodola-switch-monitor/nogn-2.json
```

Both should show `supervise: OK — 1 VLANs [1:]` every 60 seconds (factory
defaults). Once a switch is configured with VLANs, update its HCL file and
restart its instance.

If the MAC identity guard detects the wrong switch or cannot verify, the
journal logs a clear message and skips that interval.

## Disable and remove

```bash
sudo systemd/uninstall.sh
```

This stops and disables both instances (including the old `sw-factory` /
`sw-vlan` names if still present), removes the unit, drop-in dirs,
config directory, binary, and sysusers file. It leaves the `sodola` user
and the management address in place, printing manual commands for those.

<details>
<summary>Manual removal steps (reference)</summary>

```bash
sudo systemctl disable --now sodola-switch-monitor@nogn-1 sodola-switch-monitor@nogn-2
sudo rm /etc/systemd/system/sodola-switch-monitor@.service
sudo rm -rf /etc/systemd/system/sodola-switch-monitor@nogn-1.service.d
sudo rm -rf /etc/systemd/system/sodola-switch-monitor@nogn-2.service.d
sudo systemctl daemon-reload
sudo rm -rf /etc/sodola-switch-monitor
sudo rm /usr/local/bin/sodola-switch-monitor
sudo rm /etc/sysusers.d/sodola-switch-monitor.conf
# The user can be left (harmless) or removed:
sudo userdel sodola
```

</details>

## Switch from monitor-only to enforcing

**WARNING**: a wrong VLAN or PVID change on the uplink port (port 9 or
whichever carries m2mini's traffic) will cut this machine off from the
network. Triple-check the config before removing `--dry-run`.

1. Create a drop-in that removes `--dry-run` from `ExecStart`:
   ```bash
   sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@nogn-1.service.d
   sudo tee /etc/systemd/system/sodola-switch-monitor@nogn-1.service.d/20-enforce.conf > /dev/null <<'EOF'
   [Service]
   ExecStart=
   ExecStart=/usr/local/bin/sodola-switch-monitor supervise \
       --interval 60 \
       --config /etc/sodola-switch-monitor/%i.hcl \
       --state-file /run/sodola-switch-monitor/%i.json
   EOF
   ```
2. Add `--save` to `ExecStart` if changes should be persisted to flash.
3. `sudo systemctl daemon-reload && sudo systemctl restart sodola-switch-monitor@nogn-1`

## Adding a future switch

A new switch on 192.168.2.0/24 needs:

1. Its own management IP (not 192.168.2.1). The switch's web UI has the IP
   settings at System > IP Address (`POST /ip.cgi` with `dhcp_state`,
   `ip`, `netmask`, `gateway`, `cmd=ip`). A future `set-ip` CLI command
   could automate this.
2. An HCL config (`/etc/sodola-switch-monitor/<name>.hcl`) with the
   desired VLAN layout and `mac` set to the switch's MAC.
3. An env file (`/etc/sodola-switch-monitor/<name>.env`, mode 0640
   root:sodola) with `SODOLA_URL`, `SODOLA_USER`, `SODOLA_PASS`, and
   `SODOLA_MAC`.
4. An IPAddressAllow drop-in for the instance.
5. `sudo systemctl enable --now sodola-switch-monitor@<name>`.

## Management segmentation

After the cutover (`cutover-mgmt-vlan.sh`), management traffic (VLAN 1)
is separated from LAN traffic (VLAN 10) on both switches. Only m2mini's
port (nogn-1 port 1) carries management, and only as tagged frames on
the `end0.1` VLAN sub-interface.

### Target state

| | VLAN 1 (management) | VLAN 10 "lan" | PVID | Accept |
|-|---------------------|---------------|------|--------|
| **nogn-1 port 1** (m2mini) | Tagged | Untagged | 10 | All |
| **nogn-1 ports 2-8** | Not member | Untagged | 10 | All |
| **nogn-1 port 9** (SFP+ to nogn-2) | Tagged | Tagged | 1 | Tag-only |
| **nogn-2 ports 1-8** | Not member | Untagged | 10 | All |
| **nogn-2 port 9** (SFP+ to nogn-1) | Tagged | Tagged | 1 | Tag-only |

m2mini: `192.168.2.2/24` on `end0.1` (VLAN 1 on `end0`), persistent in
NetworkManager as the `end0-vlan1-mgmt` connection. No `192.168.2.x` on
`end0` itself.

### Why port 1 carries management tagged

Port 1 is the only port where m2mini is connected, so it must carry both
LAN and management. LAN is untagged (PVID 10) for zero-configuration
devices. Management is tagged so that devices on the LAN cannot reach
the switches' web UIs — only a machine with a VLAN 1 sub-interface can.

**Limitation:** anything running as root on m2mini (or with access to
`end0.1`) can still reach `192.168.2.x`. This is not network-level
isolation from m2mini itself; it only isolates other devices on the LAN.

### Cutover procedure

```bash
# Review current state first
sudo bash systemd/cutover-mgmt-vlan.sh --status

# Run the cutover (under tmux or systemd-run --scope)
sudo systemd-run --scope --unit=cutover bash systemd/cutover-mgmt-vlan.sh

# After verification, save to flash
sudo bash systemd/cutover-mgmt-vlan.sh --save

# Update monitor baselines
cp systemd/segmented/nogn-1.hcl systemd/nogn-1.hcl
cp systemd/segmented/nogn-2.hcl systemd/nogn-2.hcl
sudo systemd/install.sh
```

The cutover proceeds in phases, each verifiable before the next:
1. **Phase 1** (m2mini only): Create `end0.1`, move management address,
   set permanent neighbor entries, verify routes via `end0.1`. Rolled back
   on failure.
2. **Phase 2** (switch writes): Create VLAN 10 on nogn-1. Fix nogn-2
   trunk (port 9 tagged) if still pre. No traffic change yet.
3. **Phase 3** (PVID change): Set PVIDs to 10 on nogn-1 ports 1-8.
   Gateway tested; PVIDs reverted on failure.
4. **Phase 4** (tagged-only): Set VLAN 1 to tagged-only on nogn-1
   ports 1,9. Then removes all asymmetric helpers and verifies pure
   symmetric tagged management on both switches.

Cleanup is state-aware: if the script exits while m2mini is in asymmetric
mode, it reads nogn-1's state to decide whether to roll back (factory/phase2),
revert PVIDs first (phase3), keep m2mini tagged (target), or advise a power
cycle (unreachable). The script can be re-run safely: it detects which phases
are already done and resumes from the right point. It never saves to flash
(use `--save` separately).

### Recovery

| Situation | Recovery |
|-----------|----------|
| Before `--save` | Power-cycle nogn-1; if nogn-2 also unreachable, power-cycle it too. Both return to factory VLANs (all ports untagged VLAN 1) at their saved IPs and passwords — the current port-9 tagging is unsaved too |
| After `--save` | Factory-reset button on each switch, then re-configure IPs at `192.168.2.3`/`.4` |
| m2mini only | `sudo bash systemd/cutover-mgmt-vlan.sh --rollback` |
| Full rollback | `sudo bash systemd/cutover-mgmt-vlan.sh --rollback` (reverses nogn-1 + m2mini; leaves VLAN 10; does not touch nogn-2) |

### Monitor baselines

The current baselines (`systemd/nogn-1.hcl`, `systemd/nogn-2.hcl`) match
the factory/pre-cutover state. The segmented baselines are in
`systemd/segmented/`. After the cutover and `--save`, install the segmented
baselines:

```bash
sudo bash systemd/install.sh --baselines systemd/segmented
```

`--baselines DIR` tells `install.sh` to take `nogn-1.hcl` and `nogn-2.hcl`
from DIR instead of its own directory; everything else (binary, units, env
files) is installed as before.

## History

Both switches shipped with the factory IP `192.168.2.1` and identical
credentials. While they shared that address, ARP flipped between the two
MACs unpredictably. A `supervise` interval could talk to either switch, and
an enforcing run on the wrong one would have applied the wrong VLAN layout.
The MAC identity guard was added for this reason. They were moved to .3 and
.4 on 2026-12-30.

`nogn-2` (1c:2a:a3:1a:47:06, V0.6) had VLANs 10 lan, 11 work, 12 apps,
13 iot with port 9 as a tagged trunk from an earlier setup. It was
factory-reset on 2026-12-30; a backup of its old config is in
`~/.local/state/sodola-switch-monitor/`. The instances were originally
named `sw-factory` and `sw-vlan`; renamed to `nogn-1` and `nogn-2` on
2026-12-30 after both reached factory config.
