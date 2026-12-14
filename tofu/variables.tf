variable "cloudflare_api_token" {
  type      = string
  sensitive = true
}

variable "tailscale_api_key" {
  type      = string
  sensitive = true
}

variable "cloudflare_account_id" {
  type = string
}

variable "cloudflare_zone_id" {
  type = string
}

variable "minecraft_subdomain" {
  default = "minecraft"
  type    = string
}

variable "domain" {
  type    = string
  default = "cglavin50.com"
}

variable "minecraft_service_url" {
  type        = string
  description = "Local URL of minecraft server to point cloudflare tunnel at"
}

variable "kubeconfig_path" {
  type    = string
  default = "../kubeconfig.yaml"
}
