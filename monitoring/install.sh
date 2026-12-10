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
# (Skipped when grafana-admin already exists, including as a SealedSecret.)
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

# Since Phase 2 (GitOps), alertmanager-credentials is a SealedSecret in
# secrets/monitoring/. If the controller owns it, leave it alone: rewriting it
# here would fight the controller. Only check whether the ping URL key exists.
if kubectl -n "$NS" get sealedsecret alertmanager-credentials >/dev/null 2>&1; then
  echo "alertmanager-credentials is managed by a SealedSecret; not rewriting it"
  HC_OK=0
  if [[ -n "$(kubectl -n "$NS" get secret alertmanager-credentials -o jsonpath='{.data.healthchecks-ping-url}')" ]]; then
    HC_OK=1
  fi
else
  # Alertmanager credentials: Pushover keys (and, when valid, the Healthchecks
  # ping URL) come from single-line 600 files on this Mac and go straight into
  # one Secret that Alertmanager mounts. Whitespace is stripped; nothing is printed.
  for f in pushover-user-key pushover-app-token; do
    [[ -s "$CFG/$f" ]] || { echo "missing $CFG/$f (see docs/monitoring.md, On call)" >&2; exit 1; }
  done
  tmp=$(umask 077; mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  from_files=(
    --from-file=pushover-user-key="$tmp/pushover-user-key"
    --from-file=pushover-app-token="$tmp/pushover-app-token"
  )
  for f in pushover-user-key pushover-app-token; do
    tr -d '[:space:]' < "$CFG/$f" > "$tmp/$f"
  done

  # A valid ping URL is https://hc-ping.com/<uuid>. Anything else (missing,
  # empty, or a leftover key) keeps Watchdog on the null receiver.
  HC_OK=0
  if [[ -s "$CFG/healthchecks-ping-url" ]]; then
    tr -d '[:space:]' < "$CFG/healthchecks-ping-url" > "$tmp/healthchecks-ping-url"
    if grep -qE '^https://hc-ping\.com/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' \
        "$tmp/healthchecks-ping-url"; then
      from_files+=(--from-file=healthchecks-ping-url="$tmp/healthchecks-ping-url")
      HC_OK=1
    fi
  fi

  kubectl -n "$NS" create secret generic alertmanager-credentials \
    "${from_files[@]}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # kubectl apply may keep a stale ping-URL key; drop it until the file is valid.
  if [[ "$HC_OK" != 1 ]]; then
    kubectl -n "$NS" get secret alertmanager-credentials -o json \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); d.get("data",{}).pop("healthchecks-ping-url", None); d.pop("resourceVersion", None); json.dump(d, sys.stdout)' \
      | kubectl apply -f - >/dev/null
    echo "alertmanager-credentials secret applied (Pushover only)"
    echo "Healthchecks dead man's switch: OFF (Watchdog -> null)."
    echo "When healthchecks-ping-url is a full https://hc-ping.com/<uuid> URL"
    echo "and healthchecks-api-key is a project API key, re-run this script."
  else
    echo "alertmanager-credentials secret applied (Pushover + Healthchecks)"
    echo "Healthchecks dead man's switch: ON"
  fi
fi

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm_args=(-f values.yaml)
if [[ "$HC_OK" = 1 ]]; then
  helm_args+=(-f values-healthchecks.yaml)
fi
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --version "$CHART_VERSION" -n "$NS" "${helm_args[@]}" --wait --timeout 10m

# The config reloader did not pick up the new route on 2026-12-04 (Watchdog
# stayed on "null" until a restart), so restart Alertmanager to be sure the
# current config and credential files are live. Silences persist on its PVC.
kubectl -n "$NS" rollout restart statefulset/alertmanager-kps-alertmanager
kubectl -n "$NS" rollout status statefulset/alertmanager-kps-alertmanager --timeout=180s

# Traefik PodMonitor, alert rules and the custom dashboards.
kubectl apply -k .
