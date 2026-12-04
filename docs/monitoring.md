# Monitoring: Prometheus + Grafana on the homelab k3s cluster

LAN only: **http://grafana.10.42.0.11.nip.io** (user `admin`, password in
`~/.config/homelab-k8s/grafana-admin-password.txt` on the Mac). Grafana is
deliberately not in the Cloudflare tunnel or public DNS.

Everything lives in `monitoring/`:

| File | What it is |
| --- | --- |
| `values.yaml` | Settings for the kube-prometheus-stack Helm chart |
| `install.sh` | Installs or upgrades everything (chart pinned to 94.5.0) |
| `kustomization.yaml` | Applies the extra manifests and turns dashboard JSON into ConfigMaps |
| `manifests/traefik-podmonitor.yaml` | Tells Prometheus to scrape Traefik |
| `manifests/dutch-blitz-rules.yaml` | Alert rules (backup stale, site down, tunnel degraded) |
| `dashboards/dutch-blitz-mission-control.json` | The custom dashboard |

The cloudflared PodMonitor lives with the cloudflared manifests in the
dutch-blitz repo (`k8s/cloudflared/podmonitor.yaml`).

## The pieces

**Prometheus** is a time-series database that *pulls*. Every 30 seconds it
sends an HTTP GET to each target's `/metrics` page, which is plain text like

```
traefik_service_requests_total{code="401",service="dutch-blitz-dutch-blitz-8000@kubernetes"} 42
```

and stores each number with a timestamp. Here it keeps 7 days (or 9 GB,
whichever comes first) on a 10 GiB local-path PVC.

**Exporters** are small programs that turn something that doesn't speak
Prometheus into a `/metrics` page:

- *node-exporter* (DaemonSet, one per node): CPU, memory, disk, network of each VM.
- *kube-state-metrics*: the Kubernetes API as numbers. Pods ready, restarts,
  CronJob last success time, Job failures, PVC sizes.
- *kubelet / cAdvisor* (built into k3s): per-container CPU and memory, volume stats.
- Some apps export natively: Traefik (`:9100`), cloudflared (`:2000`), CoreDNS, Prometheus itself.

**The Prometheus Operator** watches custom resources and rewrites Prometheus's
config for you, so you never edit `prometheus.yml` by hand:

- A **ServiceMonitor** says "scrape the pods behind Services with these labels,
  on this named port". Use it when a Service already exposes the metrics port.
- A **PodMonitor** says "scrape pods with these labels directly". We use it for
  Traefik (k3s's Traefik Service only exposes 80/443, not 9100) and cloudflared
  (no Service at all).
- A **PrometheusRule** holds alert and recording rules.

`values.yaml` sets `*SelectorNilUsesHelmValues: false`, which means Prometheus
picks up monitors and rules from any namespace, not only ones labelled for
this Helm release.

**Grafana** draws the graphs. Nothing in it is set up by clicking:

- The *data source* (Prometheus, uid `prometheus`) is provisioned by the chart.
- *Dashboards* are ConfigMaps with the label `grafana_dashboard: "1"`. A sidecar
  container in the Grafana pod watches for those ConfigMaps in every namespace
  and loads them; the `grafana_folder` annotation picks the folder. The chart
  ships the standard Kubernetes / Node Exporter / CoreDNS dashboards this way,
  and `kustomization.yaml` builds ours from the JSON file.
- To change a dashboard: edit in the UI, then *Share → Export → Save to file*,
  replace the JSON in `dashboards/`, and `kubectl apply -k monitoring/`.
  UI edits alone vanish when the pod restarts (Grafana has no PVC on purpose).

**Alerts.** There is no Alertmanager and no notifications. Rules still
evaluate in Prometheus; see them in Grafana under *Alerting → Alert rules*
and on the Mission Control "Red alert board".

## k3s quirks

k3s runs the controller-manager, scheduler and kube-proxy inside one binary,
listening on 127.0.0.1, and embedded etcd doesn't serve metrics by default. The
chart would scrape them and show four red targets forever, plus alerts like
`KubeSchedulerDown`. `values.yaml` turns those scrapes and their rules off.
(To get them back you'd set `kube-controller-manager-arg: bind-address=0.0.0.0`
etc. and `etcd-expose-metrics: true` in the k3s config and restart k3s on each
node. Not worth it here.)

## Two paths into Dutch Blitz

```
internet -> Cloudflare -> cloudflared pods -> Service dutch-blitz:8000   (public)
LAN      -> Traefik (10.42.0.11-13) -> Service dutch-blitz:8000         (nip.io)
```

The tunnel goes straight to the Service, so **public** traffic shows up in the
cloudflared metrics and **LAN** traffic in the Traefik metrics. Traefik
latency panels therefore only reflect LAN requests. (If you ever want one set of
request/latency numbers for everything, point the tunnel's public hostname at
`http://traefik.kube-system.svc.cluster.local:80` in the Cloudflare dashboard
instead; the Ingress already has the `blitz.sixofonedev.com` host.)

## PromQL behind the main panels

`rate(x[5m])` turns an ever-increasing counter into "per second, averaged over
5 minutes". `sum by (label)` adds series together, keeping one line per label value.

| Panel | Query |
| --- | --- |
| Tunnel requests/s | `sum by (pod) (rate(cloudflared_tunnel_total_requests[5m]))` |
| Tunnel responses by status | `sum by (status_code) (rate(cloudflared_tunnel_response_by_code[5m]))` |
| Tunnel errors/s | `sum(rate(cloudflared_tunnel_request_errors[5m]))` |
| Edge connections | `sum by (pod) (cloudflared_tunnel_ha_connections)` (healthy: 4 per pod) |
| LAN requests/s by code | `sum by (code) (rate(traefik_service_requests_total{service=~"dutch-blitz-dutch-blitz-.*"}[5m]))` |
| LAN 5xx/s | same with `code=~"5.."` |
| p95 latency | `histogram_quantile(0.95, sum by (le) (rate(traefik_service_request_duration_seconds_bucket{service=~"dutch-blitz-dutch-blitz-.*"}[5m])))` |
| Pod CPU (cores) | `sum(rate(container_cpu_usage_seconds_total{namespace="dutch-blitz",container="dutch-blitz"}[5m]))` |
| Pod memory | `sum(container_memory_working_set_bytes{namespace="dutch-blitz",container="dutch-blitz"})` |
| Restarts | `sum(kube_pod_container_status_restarts_total{namespace="dutch-blitz",container="dutch-blitz"})` |
| Time since last backup | `time() - kube_cronjob_status_last_successful_time{namespace="dutch-blitz",cronjob="dutch-blitz-backup"}` |
| Failed backup Jobs | `sum(kube_job_status_failed{namespace="dutch-blitz",job_name=~"dutch-blitz-backup-.*"})` |
| PVC disk used | `kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes` for `dutch-blitz-data` |

Note on PVC usage: local-path volumes are just folders on the node's root
disk, so the kubelet reports *that disk's* usage (about 5 GB of 38 GB), not the
size of the SQLite file. The 1 Gi "size" is only a request; local-path doesn't
enforce it.

Try queries yourself in Grafana under *Explore*, or in the Prometheus UI:

```
kubectl -n monitoring port-forward svc/kps-prometheus 9090:9090
# then open http://localhost:9090  (Status -> Targets shows every scrape)
```

## Install / upgrade

```
export KUBECONFIG=~/.kube/homelab-k3s.yaml
./monitoring/install.sh
kubectl apply -k ~/Developer/dutch-blitz/k8s/cloudflared   # cloudflared PodMonitor
```

## Rollback

```
export KUBECONFIG=~/.kube/homelab-k3s.yaml
# Remove our extras, then the chart
kubectl delete -k monitoring/
kubectl -n cloudflared delete podmonitor cloudflared
helm uninstall kps -n monitoring
# Helm leaves the CRDs and the Prometheus PVC behind on purpose:
kubectl -n monitoring delete pvc -l app.kubernetes.io/name=prometheus
kubectl delete namespace monitoring
kubectl get crd -o name | grep monitoring.coreos.com | xargs kubectl delete
```

cloudflared revert: the metrics endpoint (`--metrics 0.0.0.0:2000`) was
already there for the readiness probe, so the only cloudflared changes are the
PodMonitor and an explicit one-at-a-time rollout strategy. To revert in the
dutch-blitz repo:

```
cd ~/Developer/dutch-blitz
git revert <monitoring commit>        # or: git checkout main -- k8s/cloudflared
kubectl -n cloudflared delete podmonitor cloudflared
kubectl apply -k k8s/cloudflared      # strategy change does not restart pods
kubectl -n cloudflared rollout status deploy/cloudflared
```
