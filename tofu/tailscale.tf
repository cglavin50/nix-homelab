# ---------------------------------------------------------------------------
# Nodes (lookup by tailnet hostname)
# ---------------------------------------------------------------------------
data "tailscale_device" "alpha" {
  hostname = "alpha"
}

data "tailscale_device" "bravo" {
  hostname = "bravo"
}

data "tailscale_device" "charlie" {
  hostname = "charlie"
}

resource "tailscale_dns_preferences" "magic_dns" {
  magic_dns = true
}

// route internal (denoted by home subdomain) routes to pihole
resource "tailscale_dns_split_nameservers" "home" {
  domain      = "home.cglavin50.com"
  nameservers = ["10.0.0.50"]
}
