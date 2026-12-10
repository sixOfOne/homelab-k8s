# homelab-k8s

A small, public, from-scratch Kubernetes lab: **Proxmox VE**, **Terraform**, **Ansible**, and a three-node **k3s** cluster with a **kube-vip** control-plane address.

It is also run as **GitOps**: Argo CD deploys monitoring, Dutch Blitz and the Cloudflare Tunnel from git, with Sealed Secrets for credentials and a private companion repo for LAN-specific values.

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
- **GitOps with manual approval.** Argo CD delivers the workloads from git. Syncing is a deliberate step after reading the diff, and safety annotations stop a sync from pruning the database volume.
- **Encrypted secrets in git.** Sealed Secrets lets encrypted credentials live in a public repo, because only the cluster can decrypt them.
- **Public repo, private values.** Generic manifests are public. Real LAN values and the image tag sit in a private repo that Argo CD reads with a read-only deploy key.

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
terraform-state-bootstrap/   creates the S3 state bucket (local state)
terraform/                   Proxmox k3s VMs (S3 backend)
ansible/                     k3s HA + kube-vip
pve-setup/                   one-time Proxmox role, token, template

clusters/homelab/
  argocd/values.yaml         Argo CD Helm values (pinned chart)
  sealed-secrets/values.yaml Sealed Secrets controller Helm values
  apps/                      Argo CD Application manifests
    monitoring-kps.yaml        kube-prometheus-stack (multi-source Helm)
    monitoring-manifests.yaml  extra rules, dashboards, Traefik PodMonitor
    dutch-blitz.yaml           Dutch Blitz app + backup CronJob
    cloudflared.yaml           Cloudflare Tunnel connectors

workloads/
  dutch-blitz/base/          Dutch Blitz Namespace, ConfigMap, PVC, Deployment, Service, Ingress
  dutch-blitz/backup/        S3 backup CronJob (placeholder bucket)
  cloudflared/               tunnel connectors, PDB, PodMonitor

monitoring/                  kube-prometheus-stack values, alert rules, dashboards
scripts/                     homelab-sleep / homelab-wake (on-call power scripts)
secrets/                     SealedSecrets (encrypted) + the public sealing cert
docs/
  gitops.md                  Argo CD and Sealed Secrets how-to
  monitoring.md              monitoring stack, alerting, on-call
```

## GitOps with Argo CD

The cluster is delivered with **Argo CD v3.6.6** (Helm chart `argo-cd` 10.20.9).
Git is the source of truth: Argo CD compares the cluster with the repos and
shows the difference. **Every sync is manual.** No Application has an
`automated` sync, self-heal or prune. You read the diff, then sync by hand.

```mermaid
flowchart LR
  subgraph app [dutch-blitz repo]
    CODE[app code] --> IMG[Image workflow]
    IMG --> GHCR[(ghcr.io image)]
    IMG -.on success.-> BUMP[Deploy bump workflow<br/>GitHub App token]
  end

  subgraph pub [homelab-k8s - public]
    WL[workloads/ generic manifests]
    MON[monitoring/ values]
    SS[secrets/ SealedSecrets]
    APPS[clusters/homelab/apps]
  end

  subgraph priv [homelab-k8s-private]
    LAN[monitoring/values-lan.yaml]
    OVL[dutch-blitz/overlay<br/>image tag newTag]
  end

  BUMP -->|opens PR that bumps newTag| OVL

  subgraph k3s [k3s cluster]
    ARGO[Argo CD]
    SEAL[Sealed Secrets controller]
    M[monitoring: Prometheus, Grafana, Alertmanager]
    DB[dutch-blitz]
    CF[cloudflared]
  end

  APPS --> ARGO
  WL -->|remote kustomize base, pinned commit| OVL
  OVL --> ARGO
  MON --> ARGO
  LAN -->|$lan values ref| ARGO
  SS --> SEAL
  ARGO --> M
  ARGO --> DB
  ARGO --> CF
  GHCR --> DB
```

### Applications

| Application | Source | Notes |
| --- | --- | --- |
| `monitoring-kps` | kube-prometheus-stack chart 94.5.0, Helm release name `kps`; values from this repo (`monitoring/values*.yaml`, `$values` ref) and the private repo (`$lan` ref) | Multi-source. |
| `monitoring-manifests` | `monitoring/` kustomization in this repo | Alert rules, Traefik PodMonitor, Mission Control dashboard. |
| `dutch-blitz` | private repo `dutch-blitz/overlay` | App plus the S3 backup CronJob. The overlay pulls the public base with a remote kustomize URL pinned to a commit. |
| `cloudflared` | `workloads/cloudflared` in this repo | Its own app, so the public entry point is synced and rolled back separately. |

All four are Synced and Healthy. The Applications live in `clusters/homelab/apps/`.

### Safety

- Sync is manual, and there is no `resources-finalizer` on any Application, so deleting an Application never deletes what it manages.
- Every Application carries the annotation `argocd.argoproj.io/sync-options: Prune=false,Delete=false`.
- The PVC `dutch-blitz-data` (the SQLite database) and the `dutch-blitz` and `cloudflared` Namespaces carry the same annotation, so Argo CD never prunes or deletes them.
- The Dutch Blitz Deployment uses `strategy: Recreate` (SQLite has one writer). A sync that changes it causes a short outage, so sync between games.
- Argo CD has no Ingress. You reach the UI with `kubectl -n argocd port-forward svc/argocd-server 8080:80`.

### Public and private repo split

This repo is public and holds only generic manifests, with placeholder addresses
(`10.42.0.x`). The real LAN hostnames and the deployed Dutch Blitz image tag are
in the **private** repo `sixOfOne/homelab-k8s-private`. Nothing secret is in
either repo.

| Private repo path | Used by |
| --- | --- |
| `monitoring/values-lan.yaml` | `monitoring-kps`, as the last Helm values file through the `$lan` ref |
| `dutch-blitz/overlay/` | `dutch-blitz`, including `newTag`, the only place the image tag lives |

- **Helm values:** `monitoring-kps` lists three sources: the chart, this repo (`ref: values`) and the private repo (`ref: lan`). The LAN file is last, so it wins. Helm replaces lists instead of merging them, so the LAN file restates the whole Alertmanager `receivers` list.
- **Kustomize:** the private Dutch Blitz overlay names the public base with a remote URL pinned to a commit: `https://github.com/sixOfOne/homelab-k8s//workloads/dutch-blitz/base?ref=<commit>`. A change to the base reaches the cluster only after a separate, reviewable bump of that `ref`. Merge PRs in this repo with a merge commit so the pinned commit stays reachable.
- **Access:** Argo CD reads the private repo with a read-only deploy key. The private half of the key exists only inside the SealedSecret `secrets/argocd/homelab-k8s-private-repo.sealed.yaml`.

### Secrets: Sealed Secrets

The [Sealed Secrets](https://github.com/bitnami/sealed-secrets) controller (0.41.2, chart 2.22.0) runs in `kube-system`. A SealedSecret is a Secret encrypted with the controller's public key, so it is safe to commit. Only the controller in this cluster can decrypt it.

- `secrets/pub-cert.pem` is that public key. It is committed on purpose, and `.gitignore` has a narrow exception for it.
- `secrets/<namespace>/<name>.sealed.yaml` holds the encrypted Secrets: the tunnel token, the Clerk keys, the backup AWS keys, the Alertmanager credentials and the Grafana admin password.
- The five hand-made Secrets were adopted by the controller without changing their data (checked by hash before and after).
- The controller's private key is backed up outside git. Losing it makes every SealedSecret undecryptable.

### Deploy flow for Dutch Blitz

1. Merge a PR in the `dutch-blitz` repo. Its **Image** workflow publishes `ghcr.io/sixofone/dutch-blitz:sha-xxxxxxx`.
2. That triggers the **Deploy bump** workflow. It uses a GitHub App installation token limited to the private repo, and checks that the image tag exists in ghcr.
3. It opens a PR in `homelab-k8s-private` titled "Deploy dutch-blitz sha-xxxxxxx" that changes `newTag`.
4. You review and merge that PR.
5. Argo CD shows `dutch-blitz` OutOfSync. You read the diff and sync it by hand.

### Learn more

- [docs/gitops.md](docs/gitops.md): picking the cluster, installing Argo CD and Sealed Secrets, sealing and rotating secrets, the key backup, the private values repo, and the deploy flow.
- [docs/monitoring.md](docs/monitoring.md): the monitoring stack, Pushover paging, and the Healthchecks dead man's switch.
- [workloads/README.md](workloads/README.md): the app manifests and which Argo CD app uses them.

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
