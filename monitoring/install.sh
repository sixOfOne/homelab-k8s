#!/usr/bin/env bash
# Install or upgrade the monitoring stack. Idempotent.
# Usage: KUBECONFIG=~/.kube/homelab-k3s.yaml ./monitoring/install.sh
set -euo pipefail
cd "$(dirname "$0")"

CHART_VERSION=94.5.0
NS=monitoring
PW_FILE="$HOME/.config/homelab-k8s/grafana-admin-password.txt"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -

# Grafana admin password: generated once, kept only in the cluster Secret and
# a 600 file on this Mac. Never printed, never committed.
if ! kubectl -n "$NS" get secret grafana-admin >/dev/null 2>&1; then
  mkdir -p "$(dirname "$PW_FILE")"
  if [[ ! -s "$PW_FILE" ]]; then
    (umask 077; openssl rand -base64 24 | tr -d '\n/+=' > "$PW_FILE")
  fi
  chmod 600 "$PW_FILE"
  kubectl -n "$NS" create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-file=admin-password="$PW_FILE"
fi

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --version "$CHART_VERSION" -n "$NS" -f values.yaml --wait --timeout 10m

# Traefik PodMonitor, backup alert rule and the custom dashboards.
kubectl apply -k .
