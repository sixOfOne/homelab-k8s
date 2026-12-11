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

## Phase 2: hand-made Secrets are now SealedSecrets

The five Secrets that used to be created by hand (or by `monitoring/install.sh`)
now come from git:

| Secret | Sealed file |
|---|---|
| `cloudflared/cloudflared-token` | `secrets/cloudflared/cloudflared-token.sealed.yaml` |
| `dutch-blitz/dutch-blitz-clerk` | `secrets/dutch-blitz/dutch-blitz-clerk.sealed.yaml` |
| `dutch-blitz/dutch-blitz-backup-aws` | `secrets/dutch-blitz/dutch-blitz-backup-aws.sealed.yaml` |
| `monitoring/alertmanager-credentials` | `secrets/monitoring/alertmanager-credentials.sealed.yaml` |
| `monitoring/grafana-admin` | `secrets/monitoring/grafana-admin.sealed.yaml` |

### How the adoption worked

The controller refuses to overwrite a Secret it did not create (you would see
`Resource "x" already exists and is not managed by SealedSecret`). To let it
take over an existing Secret, the Secret must carry the annotation
`sealedsecrets.bitnami.com/managed: "true"`. Each adoption was:

```bash
NS=monitoring; NAME=grafana-admin

# 1. Seal the live Secret's data. The plaintext only travels through the pipe.
#    Only name, namespace, type and data are kept; uid, resourceVersion and the
#    last-applied annotation are dropped.
kubectl -n $NS get secret $NAME -o json \
| python3 -c 'import json,sys
s=json.load(sys.stdin); m=s["metadata"]
json.dump({"apiVersion":"v1","kind":"Secret","type":s["type"],
  "metadata":{"name":m["name"],"namespace":m["namespace"],
    "annotations":{"sealedsecrets.bitnami.com/managed":"true"}},
  "data":s["data"]}, sys.stdout)' \
| kubeseal --cert secrets/pub-cert.pem --scope strict -o yaml \
  > secrets/$NS/$NAME.sealed.yaml

# 2. Allow the controller to adopt the existing Secret, then apply.
kubectl -n $NS annotate secret $NAME sealedsecrets.bitnami.com/managed=true
kubectl apply -f secrets/$NS/$NAME.sealed.yaml

# 3. Check: Synced, owned by the SealedSecret.
kubectl -n $NS get sealedsecret $NAME          # SYNCED should be True
kubectl -n $NS get secret $NAME -o jsonpath='{.metadata.ownerReferences[0].kind}'; echo
```

Before each apply, a sha256 of every key was recorded and compared afterwards.
All keys matched byte for byte, so no workload saw a change. The controller
also replaced the old `kubectl.kubernetes.io/last-applied-configuration`
annotation (which contained a plaintext copy of the data) with its own metadata.

The Secret now has an ownerReference to its SealedSecret. **Deleting the
SealedSecret deletes the Secret** (Kubernetes garbage collection).

`monitoring/install.sh` checks for the SealedSecret and no longer rewrites
`alertmanager-credentials` when it exists.

### Change ("re-seal") a value

You never edit a `.sealed.yaml` by hand. Build a new Secret locally, seal it,
apply, commit. Example: a new Cloudflare tunnel token copied to the clipboard:

```bash
kubectl -n cloudflared create secret generic cloudflared-token \
  --from-literal=token="$(pbpaste)" \
  --dry-run=client -o json \
| kubeseal --cert secrets/pub-cert.pem --scope strict -o yaml \
  > secrets/cloudflared/cloudflared-token.sealed.yaml
kubectl apply -f secrets/cloudflared/cloudflared-token.sealed.yaml
kubectl -n cloudflared rollout restart deploy/cloudflared   # env vars are read at start
git add secrets/cloudflared/cloudflared-token.sealed.yaml && git commit -m "Rotate cloudflared token"
```

For a Secret with several keys, pass every key (`--from-literal` or
`--from-file`), because the new SealedSecret replaces the whole Secret. To
change one key and keep the rest, merge it into the existing file instead:

```bash
printf '%s' "$(pbpaste)" \
| kubectl create secret generic dutch-blitz-clerk -n dutch-blitz \
    --from-file=CLERK_SECRET_KEY=/dev/stdin --dry-run=client -o json \
| kubeseal --cert secrets/pub-cert.pem --scope strict --merge-into \
    secrets/dutch-blitz/dutch-blitz-clerk.sealed.yaml
```

Rotate the real credential at its source first (Clerk, AWS, Pushover,
Cloudflare), then re-seal. Re-sealing does not make an old leaked value invalid.

### Rotate the sealing key

The controller adds a new sealing key every 30 days and keeps the old ones,
so existing files keep working. After a new key appears:

```bash
kubeseal --fetch-cert > secrets/pub-cert.pem                       # new public cert
for f in secrets/*/*.sealed.yaml; do
  kubeseal --re-encrypt < "$f" > "$f.new" && mv "$f.new" "$f"      # re-encrypt with the newest key
done
# then back up the keys again (see "Back up and restore the sealed-secrets key")
```

`--re-encrypt` runs on the controller, so the plaintext never reaches your Mac.

## Phase 2: monitoring in Argo CD

`clusters/homelab/apps/` holds two Applications:

- `monitoring-kps`: kube-prometheus-stack 94.5.0 as release `kps`, with values
  from `monitoring/values.yaml` and `monitoring/values-healthchecks.yaml` on
  `main` (multi-source with a `$values` ref).
- `monitoring-manifests`: `monitoring/kustomization.yaml` (Traefik PodMonitor,
  Dutch Blitz rules, Mission Control dashboard).

They have **no `automated` sync**, and no `resources-finalizer`, so Argo CD never
syncs them on its own: you sync them by hand after reading the diff. Deleting an
Application does not delete the stack. Both were first synced by hand in Phase 2
and are now managed by Argo CD.

```bash
kubectl apply -f clusters/homelab/apps/                         # create or update the Applications
kubectl -n argocd get applications                              # SYNC STATUS / HEALTH
kubectl config set-context --current --namespace argocd        # --core uses the current namespace
argocd app diff monitoring-kps --core                           # what a sync would change
kubectl config set-context --current --namespace default
```

Read the diff before every sync, and only sync when it shows the change you
expect.

## Phase 2b: real LAN values live in a private repo

The public repo only has placeholder addresses (`10.42.0.x`). The real LAN
hostnames are in the private repo `sixOfOne/homelab-k8s-private`
(`monitoring/values-lan.yaml`). The `monitoring-kps` Application lists three
sources: the chart, this repo (`ref: values`), and the private repo
(`ref: lan`). `values-lan.yaml` is the last value file, so it wins. Helm
replaces lists instead of merging them, so that file restates the full
Alertmanager `receivers` list. If you change receivers in
`monitoring/values-healthchecks.yaml`, mirror the change in the private repo.

How Argo CD reads the private repo: a **read-only deploy key** (ed25519).
The public half is registered on the private repo; the private half exists
only inside the SealedSecret `secrets/argocd/homelab-k8s-private-repo.sealed.yaml`
(an Argo CD "repository" Secret, recognised by its label
`argocd.argoproj.io/secret-type: repository`).

### Check the connection

```bash
kubectl config set-context --current --namespace argocd
argocd repo list --core        # STATUS should say Successful
kubectl config set-context --current --namespace default
```

### Rotate the deploy key

```bash
K=$(umask 077; mktemp -d)
ssh-keygen -t ed25519 -N '' -C argocd-readonly-homelab-k8s-private -f "$K/key"
gh repo deploy-key add "$K/key.pub" -R sixOfOne/homelab-k8s-private --title "argocd-homelab-k3s (read-only)"   # no --allow-write
kubectl -n argocd create secret generic homelab-k8s-private-repo \
  --from-literal=type=git \
  --from-literal=url=git@github.com:sixOfOne/homelab-k8s-private.git \
  --from-file=sshPrivateKey="$K/key" --dry-run=client -o json \
| python3 -c 'import json,sys; s=json.load(sys.stdin); s["metadata"].setdefault("labels",{})["argocd.argoproj.io/secret-type"]="repository"; json.dump(s,sys.stdout)' \
| kubeseal --cert secrets/pub-cert.pem --scope strict -o yaml \
  > secrets/argocd/homelab-k8s-private-repo.sealed.yaml
rm -rf "$K"                                                       # the private key never stays on disk
kubectl apply -f secrets/argocd/homelab-k8s-private-repo.sealed.yaml
gh repo deploy-key list -R sixOfOne/homelab-k8s-private           # then delete the old key by id
```

### Current status

All four Applications (`monitoring-kps`, `monitoring-manifests`, `dutch-blitz`
and `cloudflared`) are managed by Argo CD. Each is synced **manually**: there is
no automated sync, no prune and no `resources-finalizer`, and the PVC and
Namespaces are protected with `Prune=false,Delete=false`. Before the first
sync, `argocd app diff monitoring-kps --core` showed only the
`argocd.argoproj.io/tracking-id` annotation that Argo CD adds to every resource,
and `monitoring-manifests` also showed the Mission Control dashboard's
description text, which is now generic in the public repo (it used to contain a
LAN hostname).

## Phase 3: Dutch Blitz and cloudflared in Argo CD

### Where things live

| Piece | Repo / path |
|---|---|
| Dutch Blitz base (Namespace, ConfigMap, PVC, Deployment, Service, Ingress), placeholders | this repo, `workloads/dutch-blitz/base` |
| Backup CronJob, placeholder bucket | this repo, `workloads/dutch-blitz/backup` |
| cloudflared (tunnel connectors) | this repo, `workloads/cloudflared` |
| Real LAN host, bucket name, `CLERK_DEV_BYPASS` patch, **image tag** | private repo, `dutch-blitz/overlay/{app,backup}` |
| Applications | `clusters/homelab/apps/dutch-blitz.yaml`, `cloudflared.yaml` |

The private overlay pulls the public bases with a **remote kustomize URL pinned
to a commit** of this repo:

```yaml
resources:
  - https://github.com/sixOfOne/homelab-k8s//workloads/dutch-blitz/base?ref=<commit sha>
```

Why this and not an Argo CD multi-source app: Argo CD's `$ref` sources only
work for Helm value files. A kustomize overlay cannot reach into another
source's files, so the overlay has to fetch its base itself. Pinning `ref` to a
commit means a change to the public base only reaches the cluster after a
separate, reviewable bump of that `ref` in the private repo. Merge PRs in this
repo with a **merge commit** (not squash) so the pinned commit stays reachable.

`app/` and `backup/` are separate kustomizations because the `images:`
transformer in `app/` would otherwise also rewrite the backup CronJob's own
pinned image (`sha-c2c5056`).

`newTag` in `dutch-blitz/overlay/app/kustomization.yaml` is the only place
the deployed tag lives.

### Safety

- The PVC `dutch-blitz-data` (the SQLite database) and both Namespaces carry
  `argocd.argoproj.io/sync-options: Prune=false,Delete=false`. Argo CD will
  never prune or delete them, even if they disappear from git.
- Both Applications: manual sync, no `resources-finalizer` (deleting the
  Application deletes nothing), `Prune=false,Delete=false` on the Application.
- Secrets are not part of these apps. They are SealedSecrets in `secrets/`.
- The Deployment uses `Recreate` (one SQLite writer). A sync that changes the
  pod template stops the old pod before starting the new one: a short outage.

Check what a sync would do before every sync:

```bash
kubectl config set-context --current --namespace argocd
argocd app diff dutch-blitz --core
argocd app diff cloudflared --core
argocd app sync dutch-blitz --core --prune=false     # only after reading the diff
kubectl config set-context --current --namespace default
```

### The deploy flow

1. Merge a PR in `sixOfOne/dutch-blitz`. The **Image** workflow publishes `sha-xxxxxxx`.
2. Its **Deploy bump** workflow opens "Deploy dutch-blitz sha-xxxxxxx" in
   `homelab-k8s-private` (one-line `newTag` change).
3. Merge that PR.
4. Argo CD shows `dutch-blitz` OutOfSync. Read the diff (only the image line
   should change), then sync it by hand.

Roll back by reverting the bump PR and syncing again.
