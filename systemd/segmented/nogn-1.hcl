# nogn-1: Sodola SL-SWTGW218AS at 192.168.2.3
# MAC 1c:2a:a3:1a:47:42, firmware V1.9
# Segmented: management on VLAN 1 (tagged), LAN on VLAN 10 (untagged)
# Port 7 isolated: VLAN 20 "isolated", port 6 tagged (router uplink), port 7 untagged

switch {
  mac = "1c:2a:a3:1a:47:42"

  port "1" {
    pvid   = 10
    accept = "all"
    vlans {
      tagged   = [1]
      untagged = [10]
    }
  }
  port "2" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [10] }
  }
  port "3" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [10] }
  }
  port "4" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [10] }
  }
  port "5" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [10] }
  }
  port "6" {
    pvid   = 10
    accept = "all"
    vlans {
      tagged   = [20]
      untagged = [10]
    }
  }
  port "7" {
    pvid   = 20
    accept = "untag-only"
    vlans { untagged = [20] }
  }
  port "8" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [10] }
  }
  port "9" {
    pvid   = 1
    accept = "tag-only"
    vlans { tagged = [1, 10] }
  }
}

vlan "lan" {
  id = 10
}

vlan "isolated" {
  id = 20
}
