# sw-vlan: Sodola SL-SWTGW218AS at 192.168.2.4
# MAC 1c:2a:a3:1a:47:06, firmware V0.6
# Configured with VLANs 10-13; port 9 (SFP+) is the tagged trunk to sw-factory.

vlan "lan"  { id = 10 }
vlan "work" { id = 11 }
vlan "apps" { id = 12 }
vlan "iot"  { id = 13 }

switch {
  mac = "1c:2a:a3:1a:47:06"

  port "1" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "2" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [1, 10] }
  }
  port "3" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [1, 10] }
  }
  port "4" {
    pvid   = 10
    accept = "untag-only"
    vlans { untagged = [1, 10] }
  }
  port "5" {
    pvid   = 11
    accept = "untag-only"
    vlans { untagged = [1, 11] }
  }
  port "6" {
    pvid   = 12
    accept = "untag-only"
    vlans { untagged = [1, 12] }
  }
  port "7" {
    pvid   = 12
    accept = "untag-only"
    vlans { untagged = [1, 12] }
  }
  port "8" {
    pvid   = 13
    accept = "untag-only"
    vlans { untagged = [1, 13] }
  }
  port "9" {
    pvid   = 1
    accept = "tag-only"
    vlans {
      untagged = [1]
      tagged   = [10, 11, 12, 13]
    }
  }
}
