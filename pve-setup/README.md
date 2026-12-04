# One-time Proxmox setup

Recorded so a lab node can be rebuilt. Run as root on the Proxmox host,
and replace names and paths to match your node.

    pvesm set local --content iso,vztmpl,backup,snippets
    cp qga-vendor.yaml /var/lib/vz/snippets/
    pveum role add TerraformProv -privs "VM.Allocate,VM.Audit,VM.Clone,VM.Config.CDROM,VM.Config.CPU,VM.Config.Cloudinit,VM.Config.Disk,VM.Config.HWType,VM.Config.Memory,VM.Config.Network,VM.Config.Options,VM.Console,VM.GuestAgent.Audit,VM.GuestAgent.Unrestricted,VM.Migrate,VM.PowerMgmt,Datastore.Allocate,Datastore.AllocateSpace,Datastore.AllocateTemplate,Datastore.Audit,Pool.Allocate,Sys.Audit,Sys.Modify,SDN.Use"
    pveum user add terraform@pve
    pveum aclmod / -user terraform@pve -role TerraformProv
    pveum user token add terraform@pve homelab --privsep 1
    # Save the token value in a chmod 600 env file that is not in git, for example:
    #   export PROXMOX_VE_ENDPOINT="https://proxmox.lab.example:8006/"
    #   export PROXMOX_VE_API_TOKEN="terraform@pve!homelab=..."
    pveum aclmod / -token 'terraform@pve!homelab' -role TerraformProv

Cloud-init template (Ubuntu 24.04, example VMID 9000):

    qm create 9000 --name ubuntu-2404-cloudinit --memory 2048 --cores 2 --cpu x86-64-v2-AES --ostype l26 \
      --scsihw virtio-scsi-single --net0 virtio,bridge=vmbr0 --agent enabled=1 --serial0 socket --vga serial0
    qm set 9000 --scsi0 local-zfs:0,import-from=/var/lib/vz/template/iso/noble-server-cloudimg-amd64.img,discard=on,ssd=1
    qm set 9000 --ide2 local-zfs:cloudinit --boot order=scsi0 --ciuser ubuntu --sshkeys ~/.ssh/id_ed25519.pub --ipconfig0 ip=dhcp
    qm template 9000

## GPU passthrough (optional)

Binding a GPU to `vfio-pci` for a guest is a later, host-specific step.
If the card exposes no readable VBIOS, QEMU can be given a vendor option
ROM as a `romfile` only (never flash the card). Those firmware files are
gitignored (`*.rom`) and are not part of this repository.
