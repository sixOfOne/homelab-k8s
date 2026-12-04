# homelab-k8s

A small, public, from-scratch Kubernetes lab: **Proxmox VE**, **Terraform**, **Ansible**, and a three-node **k3s** cluster with a **kube-vip** control-plane address.

The goal is not a unique architecture. It is a clean, repeatable path that maps onto the same habits used in production EKS work: remote Terraform state, least-privilege credentials, inventory kept out of git, and a VIP in front of the API so clients do not pin to a single node.

This repository is a sanitized template. Example addresses live on `10.42.0.0/24`. Replace them with your own lab network. **Secrets never belong in git.**

## What it teaches

- **Remote state first.** A bootstrap stack creates a versioned, encrypted, public-access-blocked S3 bucket. The proxmox stack then stores its state there with S3 native locking (`use_lockfile`, Terraform 1.10+).
- **The chicken-and-egg exception.** The bootstrap stack cannot use the bucket it is creating, so its own state stays local and gitignored. Back that file up outside this repo.
- **Provider credentials from the environment**, never from `.tf` files. The Proxmox provider reads `PROXMOX_VE_ENDPOINT` and `PROXMOX_VE_API_TOKEN`.
- **Declarative VMs, imperative cluster join.** Terraform clones three Ubuntu cloud-init VMs. Ansible installs k3s HA with embedded etcd, then kube-vip.
- **A stable API address.** kube-vip holds a VIP on the control plane with ARP leader election. k3s `tls-san` includes the VIP so certificates match. A systemd `ExecStopPost` hook drops the VIP if k3s stops, so ARP does not keep pointing at a dead API.
- **Join one node at a time.** etcd needs a majority. The join play is `throttle: 1`; the kube-vip rolling restart is `serial: 1`.
- **Least privilege on the hypervisor.** A dedicated Proxmox token with a custom role, not the root password.

## Architecture

```mermaid
flowchart LR
  subgraph workstation [Workstation]
    TF[Terraform]
    ANS[Ansible]
    KC[kubectl]
  end

  subgraph aws [AWS]
    S3[S3 state bucket]
  end

  subgraph pve [Proxmox node]
    TMP[Ubuntu cloud-init template]
    VM1[k3s-1]
    VM2[k3s-2]
    VM3[k3s-3]
    VIP[kube-vip address]
  end

  TF -->|API token| pve
  TF -->|state| S3
  TMP --> VM1
  TMP --> VM2
  TMP --> VM3
  ANS -->|SSH| VM1
  ANS -->|SSH| VM2
  ANS -->|SSH| VM3
  VM1 --- VIP
  VM2 --- VIP
  VM3 --- VIP
  KC -->|API 6443| VIP
```

Example lab network (change this):

| Role | Address |
| --- | --- |
| Gateway / DNS | `10.42.0.1` |
| kube-vip (API) | `10.42.0.10` |
| k3s-1 (init) | `10.42.0.11` |
| k3s-2 | `10.42.0.12` |
| k3s-3 | `10.42.0.13` |

## Repository layout

```
terraform-state-bootstrap/   # creates the S3 bucket (local state)
terraform/                   # Proxmox k3s VMs (S3 backend)
ansible/                     # k3s HA + kube-vip
pve-setup/                   # one-time Proxmox role, token, template
```

## Secrets never in git

Live values are gitignored. Commit only the `.example` files:

| Commit this | Copy to this (gitignored) |
| --- | --- |
| `terraform/terraform.tfvars.example` | `terraform/terraform.tfvars` |
| `terraform/backend.hcl.example` | `terraform/backend.hcl` |
| `terraform-state-bootstrap/terraform.tfvars.example` | `terraform-state-bootstrap/terraform.tfvars` |
| `ansible/inventory.ini.example` | `ansible/inventory.ini` |
| `ansible/group_vars/all.yml.example` | `ansible/group_vars/all.yml` |

Also gitignored, and never committed:

- `*.tfstate` and `.terraform/`
- Ansible-generated `ansible/.k3s-token` and kubeconfig
- Proxmox token env files (`*.env`)
- GPU option-ROM files (`*.rom`)

The k3s join token is created by Ansible's `password` lookup on first run and written to `ansible/.k3s-token`. Keep that file at mode `0600`. Point `kubectl` at a kubeconfig that is also mode `0600` and lives outside git (for example `~/.kube/homelab-k3s.yaml`).

Report a vulnerability privately. See [SECURITY.md](SECURITY.md).

## Quick start

You need Terraform 1.10+, Ansible, and an AWS account that can create one S3 bucket. You also need a Proxmox node with an Ubuntu 24.04 cloud-init template.

### 1. One-time Proxmox setup

Follow [pve-setup/README.md](pve-setup/README.md): enable snippets, copy `qga-vendor.yaml`, create the `TerraformProv` role and a token, and build the template. Export the token in your shell (or a `chmod 600` env file that is not in git):

```bash
export PROXMOX_VE_ENDPOINT="https://proxmox.lab.example:8006/"
export PROXMOX_VE_API_TOKEN="terraform@pve!homelab=..."
```

### 2. Create the state bucket

```bash
cd terraform-state-bootstrap
cp terraform.tfvars.example terraform.tfvars   # set a globally unique bucket_name
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

Back up the local `terraform.tfstate` somewhere that is not this repository.

### 3. Clone the k3s VMs

```bash
cd ../terraform
cp terraform.tfvars.example terraform.tfvars   # node name, gateway, VM IPs
cp backend.hcl.example backend.hcl             # bucket_name from step 2
terraform init -backend-config=backend.hcl
terraform plan -out=tfplan
terraform apply tfplan
```

### 4. Install k3s and kube-vip

```bash
cd ../ansible
cp inventory.ini.example inventory.ini
cp group_vars/all.yml.example group_vars/all.yml
# edit both files for your addresses and TLS SANs
ansible-playbook site.yml
ansible-playbook kube-vip.yml
```

`site.yml` writes a kubeconfig that points at the first server. `kube-vip.yml` then rewrites it to the VIP and leaves a timestamped backup next to it.

```bash
export KUBECONFIG=~/.kube/homelab-k3s.yaml
kubectl get nodes
```

All three nodes should be `Ready`, and `https://<vip>:6443` should serve the API.

## GPU passthrough (optional)

A later, host-specific step can bind a GPU to `vfio-pci` for a guest. If the card's hardware VBIOS is unreadable, QEMU can use a vendor option ROM as a `romfile` only. **Never flash the card.** Those `.rom` files are gitignored and are not in this repository.

## License

MIT. Copyright 2026 Jeremy Benson / sixOfOne. See [LICENSE](LICENSE).
