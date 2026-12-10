# workloads/

Kubernetes manifests for apps that run on the homelab cluster. Argo CD deploys them
(see `clusters/homelab/apps/` and `docs/gitops.md`).

| Path | Argo CD Application | Notes |
|---|---|---|
| `dutch-blitz/base/` | `dutch-blitz` | Namespace, ConfigMap, PVC, Deployment, Service, Ingress. Placeholder host and image tag. |
| `dutch-blitz/backup/` | `dutch-blitz` | S3 backup CronJob. Placeholder bucket name. |
| `cloudflared/` | `cloudflared` | Cloudflare Tunnel connectors for the public site. |

The real values (LAN ingress host, backup bucket, image tag) are in the private
repo `sixOfOne/homelab-k8s-private` under `dutch-blitz/overlay/`. That overlay
pulls these bases with a remote kustomize URL pinned to a commit of this repo.

Moved here from the `sixOfOne/dutch-blitz` repo's `k8s/` directory in Phase 3.
Secrets are SealedSecrets in `secrets/`, not here.

The PVC `dutch-blitz-data` and both Namespaces carry
`argocd.argoproj.io/sync-options: Prune=false,Delete=false`: the SQLite
database must never be pruned or deleted by a sync.
