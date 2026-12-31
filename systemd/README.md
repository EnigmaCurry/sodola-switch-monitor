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

# 4. Create env file with credentials (edit password if changed from factory)
sudo tee /etc/sodola-switch-monitor/sw1.env > /dev/null <<'ENVEOF'
SODOLA_URL=http://192.168.2.1
SODOLA_USER=admin
SODOLA_PASS=admin
ENVEOF
sudo chown root:sodola /etc/sodola-switch-monitor/sw1.env
sudo chmod 640 /etc/sodola-switch-monitor/sw1.env

# 5. Install and start the unit
sudo install -m 644 /var/tmp/sodola-service/systemd/sodola-switch-monitor@.service /etc/systemd/system/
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

## IPAddressAllow (per-instance firewall)

The unit does not set `IPAddressAllow` by default because each switch
instance may need a different address. To restrict an instance to only its
switch IP, create a drop-in:

```bash
sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@sw1.service.d
sudo tee /etc/systemd/system/sodola-switch-monitor@sw1.service.d/10-network.conf > /dev/null <<'EOF'
[Service]
IPAddressDeny=any
IPAddressAllow=192.168.2.1
IPAddressAllow=localhost
EOF
sudo systemctl daemon-reload
sudo systemctl restart sodola-switch-monitor@sw1
```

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

## Adding a second switch

The second Sodola switch is physically connected to sw1 via the SFP+ port
(port 9). Both switches ship with the same factory IP (192.168.2.1), so
only one answers at that address. Before the second switch can be monitored,
it needs its own management IP.

### Giving the second switch a unique IP

The switch's web UI has an IP settings page (System > IP Address, or
`/ip.cgi`). Once you can reach it:

1. Disconnect sw1's SFP+ cable (or temporarily connect a laptop directly
   to sw2 on a known port).
2. Open `http://192.168.2.1` in a browser and change its IP to e.g.
   `192.168.2.3` (keep the same /24 subnet and gateway).
3. Save and reconnect the SFP+ cable.

Alternatively, if the web UI exposes an IP-change CGI, the CLI could be
extended with a `set-ip` command. **Do not attempt this on the live
sw1** — it carries m2mini's uplink.

### Adding the instance

```bash
# On m2mini, 192.168.2.3 is already reachable (same /24 on end0).

# Config
sudo cp /etc/sodola-switch-monitor/sw1.hcl /etc/sodola-switch-monitor/sw2.hcl
# Edit sw2.hcl with the desired VLAN layout for the second switch.

sudo tee /etc/sodola-switch-monitor/sw2.env > /dev/null <<'ENVEOF'
SODOLA_URL=http://192.168.2.3
SODOLA_USER=admin
SODOLA_PASS=admin
ENVEOF
sudo chown root:sodola /etc/sodola-switch-monitor/sw2.env
sudo chmod 640 /etc/sodola-switch-monitor/sw2.env

# Optional: IP firewall drop-in
sudo mkdir -p /etc/systemd/system/sodola-switch-monitor@sw2.service.d
cat <<'EOF' | sudo tee /etc/systemd/system/sodola-switch-monitor@sw2.service.d/10-network.conf
[Service]
IPAddressDeny=any
IPAddressAllow=192.168.2.3
IPAddressAllow=localhost
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now sodola-switch-monitor@sw2
```
