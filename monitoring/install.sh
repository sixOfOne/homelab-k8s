#!/usr/bin/env bash
# Install or upgrade the monitoring stack. Idempotent.
# Usage: KUBECONFIG=~/.kube/homelab-k3s.yaml ./monitoring/install.sh
set -euo pipefail
cd "$(dirname "$0")"

CHART_VERSION=94.5.0
NS=monitoring
CFG="$HOME/.config/homelab-k8s"
PW_FILE="$CFG/grafana-admin-password.txt"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -

# Grafana admin password: generated once, kept only in the cluster Secret and
# a 600 file on this Mac. Never printed, never committed.
if ! kubectl -n "$NS" get secret grafana-admin >/dev/null 2>&1; then
  mkdir -p "$CFG"
  if [[ ! -s "$PW_FILE" ]]; then
    (umask 077; openssl rand -base64 24 | tr -d '\n/+=' > "$PW_FILE")
  fi
  chmod 600 "$PW_FILE"
  kubectl -n "$NS" create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-file=admin-password="$PW_FILE"
fi

# Alertmanager credentials: Pushover keys and the Healthchecks ping URL come
# from single-line 600 files on this Mac and go straight into one Secret that
# Alertmanager mounts. Whitespace is stripped; nothing is printed.
for f in pushover-user-key pushover-app-token healthchecks-ping-url; do
  [[ -s "$CFG/$f" ]] || { echo "missing $CFG/$f (see docs/monitoring.md, On call)" >&2; exit 1; }
done
tmp=$(umask 077; mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for f in pushover-user-key pushover-app-token healthchecks-ping-url; do
  tr -d '[:space:]' < "$CFG/$f" > "$tmp/$f"
done
kubectl -n "$NS" create secret generic alertmanager-credentials \
  --from-file=pushover-user-key="$tmp/pushover-user-key" \
  --from-file=pushover-app-token="$tmp/pushover-app-token" \
  --from-file=healthchecks-ping-url="$tmp/healthchecks-ping-url" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "alertmanager-credentials secret applied"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --version "$CHART_VERSION" -n "$NS" -f values.yaml --wait --timeout 10m

# Traefik PodMonitor, alert rules and the custom dashboards.
kubectl apply -k .
