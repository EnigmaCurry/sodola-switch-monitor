# Sodola SL-SWTGW218AS factory-state baseline (monitor-only)
#
# URL and credentials come from the EnvironmentFile (sw1.env);
# uncomment and set here to override:
#
# switch {
#   url  = "http://192.168.2.1"
#   user = "admin"
#   pass = "admin"
#   mac  = "1c:2a:a3:1a:47:42"
# }

switch {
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
