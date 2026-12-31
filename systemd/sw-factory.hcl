# sw-factory: Sodola SL-SWTGW218AS at 192.168.2.3
# MAC 1c:2a:a3:1a:47:42, firmware V1.9
# Factory-state baseline (VLAN 1 only, all ports untagged, PVID 1, accept all)

switch {
  mac = "1c:2a:a3:1a:47:42"

  port "1" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "2" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "3" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "4" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "5" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "6" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "7" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "8" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
  port "9" {
    pvid   = 1
    accept = "all"
    vlans { untagged = [1] }
  }
}
