resource "proxmox_virtual_environment_vm" "k3s" {
  for_each  = var.nodes
  name      = each.key
  node_name = var.node_name
  tags      = ["k3s", "homelab-k8s"]

  clone {
    vm_id = var.template_id
    full  = true
  }

  cpu {
    cores = 4
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = 8192
  }

  agent {
    enabled = true
    timeout = "10m"
  }

  disk {
    datastore_id = "local-zfs"
    interface    = "scsi0"
    size         = 40
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge   = "vmbr0"
    firewall = false
  }

  initialization {
    datastore_id        = "local-zfs"
    vendor_data_file_id = "local:snippets/qga-vendor.yaml"
    dns {
      servers = [var.gateway]
    }
    ip_config {
      ipv4 {
        address = "${each.value}/24"
        gateway = var.gateway
      }
    }
    # user + ssh key are inherited from the template's cloud-init settings
  }

  started = true
  on_boot = true
}

output "k3s_nodes" {
  value = var.nodes
}
