# GitOps foundations: Sealed Secrets and Argo CD

Phase 1 of the GitOps plan installs two things on the k3s cluster. Neither one
manages any workload yet (no Argo CD `Application` exists).

| Component | Helm chart | Chart version | App version | Namespace |
|---|---|---|---|---|
| Sealed Secrets controller | `sealed-secrets/sealed-secrets` | 2.22.0 | 0.41.2 | `kube-system` |
| Argo CD | `argo/argo-cd` | 10.20.9 | v3.6.6 | `argocd` |

Values live in `clusters/homelab/sealed-secrets/values.yaml` and
`clusters/homelab/argocd/values.yaml`. The Sealed Secrets chart repo is
`https://bitnami.github.io/sealed-secrets` (the older `bitnami-labs.github.io`
address now returns 404).

## Pick the cluster

Before running anything below, make sure `kubectl` talks to the homelab and not
to some other cluster (for example an old EKS cluster left in your kubeconfig).
Pick the homelab context once:

```bash
kubectl config use-context homelab
```

Or, without changing your default kubeconfig, point this shell at the homelab file:

```bash
export KUBECONFIG=~/.kube/homelab-k3s.yaml
```

Check which cluster you are on:

```bash
kubectl config current-context   # should print: homelab
kubectl get nodes                # should list k3s-1, k3s-2, k3s-3
```

If `KUBECONFIG` is set in your shell it overrides `~/.kube/config`, so
`unset KUBECONFIG` if a context switch seems to do nothing.

## Install (what was run)

```bash
export KUBECONFIG=~/.kube/homelab-k3s.yaml
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

helm install sealed-secrets sealed-secrets/sealed-secrets --version 2.22.0 \
  -n kube-system -f clusters/homelab/sealed-secrets/values.yaml --wait

helm install argocd argo/argo-cd --version 10.20.9 \
  -n argocd --create-namespace -f clusters/homelab/argocd/values.yaml --wait
```

Upgrade by editing the values file (or bumping `--version`) and running
`helm upgrade` with the same arguments. Roll back with `helm rollback <name> <rev> -n <ns>`
or remove with `helm uninstall argocd -n argocd` / `helm uninstall sealed-secrets -n kube-system`.

## Open the Argo CD UI

There is deliberately no Ingress. `server.insecure: true` is only acceptable
because the UI is reachable through a port-forward from your own machine:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:80
# then browse to http://localhost:8080  (user: admin)
```

### Read the admin password yourself

Run one of these in your own terminal. Do not paste the output anywhere.

```bash
argocd admin initial-password -n argocd
# or
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

### After you change the admin password

Once you have logged in and set your own password, remove the initial
password so the bootstrap credential can no longer be used:

```bash
kubectl -n argocd delete secret argocd-initial-admin-secret
```

This only deletes the bootstrap secret. Your new password lives in Argo CD's
own config and is not affected.

## Seal a secret

A SealedSecret is a Secret encrypted with the controller's public key
(`secrets/pub-cert.pem`, safe to commit). Only the controller in this cluster
can decrypt it. The plaintext never touches git.

```bash
# 1. Build the Secret locally with --dry-run so nothing is created on the cluster
kubectl -n my-namespace create secret generic my-secret \
  --from-literal=API_KEY="$(pbpaste)" \
  --dry-run=client -o yaml \
| kubeseal --cert secrets/pub-cert.pem --scope strict -o yaml \
  > secrets/my-namespace-my-secret.sealed.yaml

# 2. Commit the .sealed.yaml file. Applying it makes the controller create the Secret.
kubectl apply -f secrets/my-namespace-my-secret.sealed.yaml
```

`--scope strict` (the default) binds the sealed data to the exact namespace and
name, so it cannot be copied somewhere else. To refresh the cert later:
`kubeseal --fetch-cert > secrets/pub-cert.pem`.

Check that the controller decrypted it (key names only, never the values):

```bash
kubectl -n my-namespace get secret my-secret -o jsonpath='{.data}' \
  | python3 -c 'import json,sys; print(list(json.load(sys.stdin)))'
```

## Back up and restore the sealed-secrets key

If the controller's private key is lost (cluster rebuilt), every SealedSecret in
git becomes undecryptable. The key is backed up to
`~/.config/homelab-k8s/sealed-secrets-key-backup.yaml` (mode 600). Copy it to a
password manager or an encrypted offline volume too. Never commit it.

Back up again (for example after a key rotation, which happens every 30 days
and adds a new key):

```bash
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml \
  > ~/.config/homelab-k8s/sealed-secrets-key-backup.yaml
chmod 600 ~/.config/homelab-k8s/sealed-secrets-key-backup.yaml
```

Restore on a fresh cluster, before (or right after) installing the controller:

```bash
kubectl apply -f ~/.config/homelab-k8s/sealed-secrets-key-backup.yaml
kubectl -n kube-system delete pod -l app.kubernetes.io/name=sealed-secrets   # reload keys
```

## Monitoring

Argo CD's metrics are scraped through ServiceMonitors in the `argocd` namespace.
The kube-prometheus-stack release `kps` has an empty `serviceMonitorSelector`,
so it picks them up without extra labels. In Prometheus, the `argocd-*-metrics`
jobs should all be `up`.
