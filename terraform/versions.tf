terraform {
  required_version = ">= 1.10"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "= 0.125.0"
    }
  }
}

# Credentials come from the environment (never in code):
#   PROXMOX_VE_ENDPOINT, PROXMOX_VE_API_TOKEN
provider "proxmox" {
  insecure = true # many lab nodes use a private CA or self-signed certificate
}
