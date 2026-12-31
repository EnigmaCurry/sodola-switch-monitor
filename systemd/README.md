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
| `nogn-1` | `192.168.2.3` | `1c:2a:a3:1a:47:42` | V1.9 | Segmented + port 7 isolated (VLAN 1 mgmt tagged, VLAN 10 lan, VLAN 20 isolated, untag-only on access ports) |
| `nogn-2` | `192.168.2.4` | `1c:2a:a3:1a:47:06` | V0.6 | Segmented (VLAN 1 mgmt tagged port 9, VLAN 10 lan, untag-only on access ports), saved |

Both are connected via port 9 (SFP+). They shipped with the same factory
IP (`192.168.2.1`) and have been moved to their own addresses.

**Rule: never leave a managed switch on 192.168.2.1.** Anything answering
there is unconfigured and must be given its own address before the service
is enabled for it.

The admin passwords have been changed from the factory default on both
switches (System > User Account in each switch's web UI).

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
connected to the switches. After segmentation, m2mini reaches the management
subnet via `end0.1` (VLAN 1 sub-interface on `end0`). The main DHCP address
stays on `end0` itself.

### Management address (segmented setup)

After the cutover, `192.168.2.2/24` is on `end0.1` via the NetworkManager
connection `end0-vlan1-mgmt` (created by `cutover-mgmt-vlan.sh`, persistent
across reboot). `install.sh` detects this and verifies the address is there.

Verify: `ip -4 addr show end0.1` should show 192.168.2.2.

### Management address (factory/flat setup)

Before the cutover, the management address is a second static address on the
existing NetworkManager connection on `end0`:

```bash
sudo nmcli connection modify "Wired connection 1" +ipv4.addresses 192.168.2.2/24
sudo nmcli connection up "Wired connection 1"
```

Verify: `ip -4 addr show end0` should list both 10.13.14.20 and 192.168.2.2.

`install.sh` adds this automatically when no VLAN connection is found.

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
- Ensures the management address `192.168.2.2/24` is reachable: on `end0.1`
  if the VLAN connection exists (segmented), otherwise adds it to `end0`.
  Removes a stale copy from `end0` after segmentation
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

With the segmented baselines installed, nogn-1 should show
`supervise: OK — 3 VLANs [1:, 10:lan, 20:isolated]` and nogn-2
`supervise: OK — 2 VLANs [1:, 10:lan]` every 60 seconds. If still at
factory baselines, they show `1 VLANs [1:]` instead.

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

Both switches run the segmented layout (applied 2026-12-31, saved to
flash). Management traffic (VLAN 1) is separated from LAN traffic
(VLAN 10). Only m2mini's port (nogn-1 port 1) and the inter-switch trunk
(port 9) carry management, as tagged frames. m2mini reaches management
through its `end0.1` VLAN sub-interface.

### Target state

| | VLAN 1 (mgmt) | VLAN 10 "lan" | VLAN 20 "isolated" | PVID | Accept |
|-|---------------|---------------|--------------------|------|--------|
| **nogn-1 port 1** (m2mini) | Tagged | Untagged | — | 10 | All |
| **nogn-1 ports 2-5, 8** | — | Untagged | — | 10 | Untag-only |
| **nogn-1 port 6** (router uplink) | — | Untagged | Tagged | 10 | All |
| **nogn-1 port 7** (isolated device) | — | — | Untagged | 20 | Untag-only |
| **nogn-1 port 9** (SFP+ to nogn-2) | Tagged | Tagged | — | 1 | Tag-only |
| **nogn-2 ports 1-8** | — | Untagged | — | 10 | Untag-only |
| **nogn-2 port 9** (SFP+ to nogn-1) | Tagged | Tagged | — | 1 | Tag-only |

m2mini: `192.168.2.2/24` on `end0.1` (VLAN 1 on `end0`), persistent in
NetworkManager as the `end0-vlan1-mgmt` connection. No `192.168.2.x` on
`end0` itself.

### What the segmentation does and does not give

Port 1 is the only port where m2mini is connected, so it must carry both
LAN and management. LAN is untagged (PVID 10) for zero-configuration
devices. Management is tagged (VLAN 1 on `end0.1`).

**What it gives:** management and LAN traffic are separated at layer 2;
m2mini reaches the switches only through its VLAN 1 sub-interface;
untag-only on access ports stops a device on those ports from sending its
own VLAN-tagged frames (a device cannot inject tagged VLAN 1 frames to
reach management that way — confirmed from m6mini on an access port:
tagged VLAN 1 traffic got no connection, while untagged traffic reached
the switches); and the layout is a base for further segmentation (work,
IoT, etc.).

**What it does not give:** the switch CPU listens in every VLAN. Both
switches' web UIs (TCP 80) still answer **untagged** traffic from any
device with a 192.168.2.x address on the LAN — untag-only does not stop
untagged access to management. Confirmed from m2mini on nogn-1 port 1
and from m6mini on an ordinary access port (HTTP 200 from both switches
using an untagged spare address). The earlier test that appeared to show
management isolated was an artefact of m2mini's `arp_ignore=1` while
`192.168.2.2` was only on `end0.1` — m2mini would not answer the
switch's ARP on `end0`, but the switch itself was reachable.

**The admin password is the real protection.** Until the switches support
a management-VLAN setting (if they do), anyone on the management subnet
who knows the password can administer them from any port with an
untagged frame.

### Port-7 isolation (VLAN 20)

A device on nogn-1 port 7 is on its own VLAN (20, `10.13.20.0/24`) and
cannot reach anything on the LAN. The upstream router (holocloak,
`opt1.20`) serves DHCP, provides the gateway at `10.13.20.1`, and
enforces isolation with nftables:

- **Input from VLAN 20**: DHCP and ping to gateway only; everything else
  dropped.
- **Forward**: both directions dropped before established/related. One
  exception: flux (10.13.14.3) may open connections to the device at
  10.13.20.101; only established/related replies return (tested; the
  device itself cannot start connections to flux or anywhere else).
- **No internet**: the device cannot reach the internet (confirmed from
  glinet1 itself).
- **No DNS**: dnsmasq on opt1.20 has `port=0` and `dhcp-option=6`
  (suppresses DNS server in DHCP offers).
- **No masquerade**: traffic between opt1 and opt1.20 is routed directly
  by the router; no NAT rule catches `oifname opt1.20`.

The device (glinet1, MAC `94:83:c4:f8:c2:5b`) gets a static lease at
`10.13.20.101`. Port 6 carries VLAN 20 tagged to the router uplink
(accept All so it passes both VLAN 10 untagged and VLAN 20 tagged).

**The isolated device CAN reach nogn-1's management UI from VLAN 20**
(tested 2026-12-31 from holocloak's opt1.20 with a temporary
192.168.2.x address: nogn-1 HTTP 200; nogn-2 did not answer because
VLAN 20 is not carried to nogn-2). The device would need to give itself
a 192.168.2.x address first. The admin password is the protection.

**Testing limits:** untagged management access was confirmed from m2mini
on nogn-1 port 1 (spare `192.168.2.5` on `end0`: HTTP 200 from both
switches) and from m6mini on an ordinary access port (spare
`192.168.2.6` on `end0`: HTTP 200 from both switches, 2026-12-31 after
the untag-only change). Tagged VLAN 1 traffic from m6mini on that access
port got no connection — it is not known whether by untag-only or by
VLAN membership, since it was not tried before the change.
Management from VLAN 20 (port 7) tested: nogn-1 reachable (HTTP 200),
nogn-2 not (VLAN 20 not carried there).
`--rollback` has never been run live. The updated `install.sh` address
logic has not been run as root.

### Cutover procedure

```bash
# Review current state first
sudo bash systemd/cutover-mgmt-vlan.sh --status

# Run the cutover (under tmux or systemd-run --scope)
sudo systemd-run --scope --unit=cutover bash systemd/cutover-mgmt-vlan.sh

# After verification, save to flash
sudo bash systemd/cutover-mgmt-vlan.sh --save

# Update monitor to segmented baselines
sudo systemd/install.sh --baselines systemd/segmented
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
   ports 1,9. Verifies management still reachable.
5. **Phase 5** (untag-only): Set accepted frame type to untag-only on
   access ports (nogn-1 ports 2-8, nogn-2 ports 1-8). Port 1 on nogn-1
   stays All because m2mini sends tagged VLAN 1 frames there. Then
   removes all asymmetric helpers and verifies pure symmetric tagged
   management on both switches.
6. **Phase 6** (port-7 isolation): Set port 6 accept all, create VLAN 20
   with port 6 tagged / port 7 untagged, set port 7 PVID 20 untag-only,
   remove port 7 from VLAN 10. Requires the router side (holocloak
   opt1.20) to be configured first, or the device on port 7 is simply
   cut off.

Cleanup is state-aware: if the script exits while m2mini is in asymmetric
mode, it reads nogn-1's state to decide whether to roll back (factory/phase2),
revert PVIDs first (phase3), keep m2mini tagged (phase4/phase5/target), or
advise a power cycle (unreachable). The script can be re-run safely: it
detects which phases are already done and resumes from the right point.
It never saves to flash (use `--save` separately).

### Recovery

| Situation | Recovery |
|-----------|----------|
| Power cycle (saved to flash) | Both switches return to their saved state (including VLAN 20 isolation if saved) at their saved IPs and passwords. m2mini's `end0-vlan1-mgmt` connection comes up on boot — management works immediately |
| Factory reset | Factory-reset button on each switch, then re-configure IPs at `192.168.2.3`/`.4` and re-run the cutover |
| m2mini only | `sudo bash systemd/cutover-mgmt-vlan.sh --rollback` |
| Full rollback | `sudo bash systemd/cutover-mgmt-vlan.sh --rollback` (reverses nogn-1 + m2mini; leaves VLAN 10; does not touch nogn-2) |

### Monitor baselines

The factory baselines (`systemd/nogn-1.hcl`, `systemd/nogn-2.hcl`) match
the pre-cutover state. The segmented baselines are in
`systemd/segmented/`. Both switches are currently running the segmented
layout, saved to flash.

```bash
# Install with segmented baselines (current state)
sudo bash systemd/install.sh --baselines systemd/segmented

# Or factory baselines (if rolled back)
sudo bash systemd/install.sh
```

`--baselines DIR` tells `install.sh` to take `nogn-1.hcl` and `nogn-2.hcl`
from DIR instead of its own directory; everything else (binary, units, env
files) is installed as before. `install.sh` cross-checks: it warns if the
baselines are segmented but no VLAN connection exists, or vice versa.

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
