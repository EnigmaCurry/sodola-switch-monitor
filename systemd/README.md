# systemd service for sodola-switch-monitor

Template service that monitors one or more Sodola SL-SWTGW218AS switches.
Each instance (`sw1`, `sw2`, ...) has its own HCL config, env file, and
state snapshot.

The service runs in **monitor-only** (`--dry-run`) mode by default: it
reads the switch state every 60 seconds, compares it against the desired
config, logs any discrepancies, and writes a JSON snapshot. It never
writes to the switch.

## Prerequisites

The management subnet (192.168.2.0/24) must be reachable on the interface
connected to the switch. On m2mini, `end0` carries both the main DHCP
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

**WARNING: factory password.** Both switches ship with `admin`/`admin`.
Anyone on the management subnet can administer them until the password is
changed through each switch's web UI (System > User Account).

Build in the worktree:

```bash
cd /var/tmp/sodola-service
build-in-scope cargo build --release
```

Then run these commands as root:

```bash
# 1. Install binary
sudo install -m 755 /var/tmp/sodola-service/target/release/sodola-switch-monitor /usr/local/bin/

# 2. Create system user
sudo install -m 644 /var/tmp/sodola-service/systemd/sodola-switch-monitor.sysusers /usr/lib/sysusers.d/sodola-switch-monitor.conf
sudo systemd-sysusers

# 3. Create config directory and files
sudo install -d -m 755 /etc/sodola-switch-monitor
sudo install -m 644 /var/tmp/sodola-service/systemd/sw1.hcl /etc/sodola-switch-monitor/sw1.hcl

# 4. Create env file with credentials and expected MAC
#    Set SODOLA_MAC to the switch's MAC address (from `info`) so the
#    service can detect address conflicts (see "The two-switch problem").
sudo tee /etc/sodola-switch-monitor/sw1.env > /dev/null <<'ENVEOF'
SODOLA_URL=http://192.168.2.1
SODOLA_USER=admin
SODOLA_PASS=admin
SODOLA_MAC=1c:2a:a3:1a:47:42
ENVEOF
sudo chown root:sodola /etc/sodola-switch-monitor/sw1.env
sudo chmod 640 /etc/sodola-switch-monitor/sw1.env

# 5. Install the unit
sudo install -m 644 /var/tmp/sodola-service/systemd/sodola-switch-monitor@.service /etc/systemd/system/

# 6. Lock the instance to its switch's IP (recommended)
#    Each instance may talk to a different address, so IPAddressAllow is
#    not in the unit itself — set it per instance here.
sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@sw1.service.d
sudo tee /etc/systemd/system/sodola-switch-monitor@sw1.service.d/10-network.conf > /dev/null <<'EOF'
[Service]
IPAddressDeny=any
IPAddressAllow=192.168.2.1
IPAddressAllow=localhost
EOF

# 7. Start
sudo systemctl daemon-reload
sudo systemctl enable --now sodola-switch-monitor@sw1
```

## Check

```bash
systemctl status sodola-switch-monitor@sw1
journalctl -u sodola-switch-monitor@sw1 -f
jq . /run/sodola-switch-monitor/sw1.json
```

The journal should show `supervise: OK — 1 VLANs [...]` every 60 seconds.
If the switch state diverges from the config, the journal logs each
discrepancy (but takes no action in dry-run mode).

If the MAC identity guard detects the wrong switch answering at the
configured IP, the journal logs `identity mismatch: expected MAC ... but
got ...` and skips that interval. The state file is still written, with
an `identity_mismatch` flag set to `true`. See "The two-switch problem"
below.

## Disable and remove

```bash
sudo systemctl disable --now sodola-switch-monitor@sw1
sudo rm /etc/systemd/system/sodola-switch-monitor@.service
sudo rm -rf /etc/systemd/system/sodola-switch-monitor@sw1.service.d
sudo systemctl daemon-reload
sudo rm -rf /etc/sodola-switch-monitor
sudo rm /usr/local/bin/sodola-switch-monitor
sudo rm /usr/lib/sysusers.d/sodola-switch-monitor.conf
# The user can be left (harmless) or removed:
sudo userdel sodola
```

## Switch from monitor-only to enforcing

**WARNING**: a wrong VLAN or PVID change on the uplink port (port 9 or
whichever carries m2mini's traffic) will cut this machine off from the
network. Triple-check the config before removing `--dry-run`.

1. Edit the unit file or create a drop-in that removes `--dry-run` from
   `ExecStart`. For example:
   ```bash
   sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@sw1.service.d
   sudo tee /etc/systemd/system/sodola-switch-monitor@sw1.service.d/20-enforce.conf > /dev/null <<'EOF'
   [Service]
   ExecStart=
   ExecStart=/usr/local/bin/sodola-switch-monitor supervise \
       --interval 60 \
       --config /etc/sodola-switch-monitor/%i.hcl \
       --state-file /run/sodola-switch-monitor/%i.json
   EOF
   ```
2. Add `--save` to `ExecStart` if changes should be persisted to flash.
3. `sudo systemctl daemon-reload && sudo systemctl restart sodola-switch-monitor@sw1`

## The two-switch problem

There are two identical Sodola SL-SWTGW218AS switches connected via port 9
(SFP+). Both ship with the same factory management IP, `192.168.2.1`, and
the same factory credentials (`admin`/`admin`). They are told apart only by
their MAC addresses:

| Switch | MAC | Firmware | State |
|--------|-----|----------|-------|
| sw1 (factory) | `1c:2a:a3:1a:47:42` | V1.9 | Factory defaults (VLAN 1 only) |
| sw2 (configured) | `1c:2a:a3:1a:47:06` | V0.6 | VLANs 10-13, port 9 tagged trunk |

When both sit at `192.168.2.1`, the ARP table flips between the two MACs
unpredictably. A `supervise` interval may talk to either switch, and an
enforcing run on the wrong one would apply the wrong VLAN layout.

### MAC identity guard

Set `SODOLA_MAC` in the env file (or `mac` in the HCL `switch` block) to
the expected MAC address. At the start of each interval, `supervise` calls
`info` and compares the response's MAC against the expected one. On
mismatch it logs a warning, marks the state file, and skips the interval.

The comparison ignores case and separator characters, so `1C:2A:A3:1A:47:42`,
`1c-2a-a3-1a-47-42`, and `1c2aa31a4742` all match.

### Resolving the conflict

**Do not enable the service until the switches have distinct management
addresses.** To give sw2 its own IP:

1. Isolate sw2: disconnect the SFP+ cable from port 9 (or connect a
   laptop directly to one of sw2's copper ports).
2. Open `http://192.168.2.1` in a browser and navigate to System > IP
   Address. Change the IP to e.g. `192.168.2.3`, keeping the /24 subnet
   and gateway.
3. Save, reconnect the SFP+ cable.

The CGI behind that page is `POST /ip.cgi` with fields `dhcp_state` (0=static,
1=DHCP), `ip`, `netmask`, `gateway`, and `cmd=ip`. A future `set-ip` CLI
command could automate this. **Do not change sw1's IP remotely** — it carries
m2mini's uplink, and a mistake would cut off the management path.

Once each switch has its own IP, create a second instance:

```bash
sudo cp /etc/sodola-switch-monitor/sw1.hcl /etc/sodola-switch-monitor/sw2.hcl
# Edit sw2.hcl with the desired VLAN layout for the second switch.

sudo tee /etc/sodola-switch-monitor/sw2.env > /dev/null <<'ENVEOF'
SODOLA_URL=http://192.168.2.3
SODOLA_USER=admin
SODOLA_PASS=admin
SODOLA_MAC=1c:2a:a3:1a:47:06
ENVEOF
sudo chown root:sodola /etc/sodola-switch-monitor/sw2.env
sudo chmod 640 /etc/sodola-switch-monitor/sw2.env

# IP firewall drop-in for sw2
sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@sw2.service.d
sudo tee /etc/systemd/system/sodola-switch-monitor@sw2.service.d/10-network.conf > /dev/null <<'EOF'
[Service]
IPAddressDeny=any
IPAddressAllow=192.168.2.3
IPAddressAllow=localhost
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now sodola-switch-monitor@sw2
```

### Firmware differences

The two switches run different firmware versions. The V0.6 switch (sw2)
uses "Device Type" in its info page instead of "Device Model" (V1.9).
The parser handles both. If other firmware-dependent quirks appear, check
which switch answered by its MAC in the state file.
