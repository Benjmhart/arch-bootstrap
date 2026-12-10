# The tailnet's control plane as code (fleet 68, Ben 2026-12-06: "lets do both"). Run it through tools/tailnet-tf
# (plan / apply / import), from micro only: the OAuth client lives there (fleet 70 step 2). No secrets in this dir;
# state is local, outside the repo (~/.local/state/tailnet-tf).
terraform {
  required_providers {
    tailscale = { source = "tailscale/tailscale", version = "~> 0.21" }
  }
  backend "local" {}
}

locals {
  oauth = split("\n", trimspace(file(pathexpand("~/.config/tailscale/terraform-oauth"))))
}

provider "tailscale" {
  oauth_client_id     = local.oauth[0]
  oauth_client_secret = local.oauth[1]
}

# The policy file stays in secrets (it names hosts and ports); edit it there, then plan.
resource "tailscale_acl" "policy" {
  acl = file(pathexpand(coalesce(var.policy_file, "~/secrets/tailnet_access.json")))
}

variable "policy_file" {
  type    = string
  default = null
}

resource "tailscale_dns_preferences" "dns" {
  magic_dns = true
}
