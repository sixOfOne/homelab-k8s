variable "node_name" {
  type        = string
  description = "Proxmox node name that will host the k3s VMs"
}

variable "template_id" {
  type        = number
  description = "VMID of the Ubuntu cloud-init template"
}

variable "gateway" {
  type        = string
  description = "IPv4 default gateway for the lab network"
}

variable "nodes" {
  description = "Map of k3s node hostname to IPv4 address"
  type        = map(string)
}
