# Monitoring: Prometheus + Grafana on the homelab k3s cluster

LAN only: **http://grafana.10.42.0.11.nip.io** (user `admin`, password in
`~/.config/homelab-k8s/grafana-admin-password.txt` on the Mac). Grafana is
deliberately not in the Cloudflare tunnel or public DNS.

> The `10.42.0.x` addresses and `nip.io` hostnames in this repo are the same
> placeholders used in the README. Replace `10.42.0.11` with the address of your
> own Traefik LoadBalancer before installing.

Everything lives in `monitoring/`:

| File | What it is |
| --- | --- |
| `values.yaml` | Settings for the kube-prometheus-stack Helm chart |
| `install.sh` | Installs or upgrades everything (chart pinned to 94.5.0); builds the Alertmanager credentials Secret from key files |
| `kustomization.yaml` | Applies the extra manifests and turns dashboard JSON into ConfigMaps |
| `manifests/traefik-podmonitor.yaml` | Tells Prometheus to scrape Traefik |
| `manifests/dutch-blitz-rules.yaml` | Alert rules (backups, site down, tunnel) with severities |
| `dashboards/dutch-blitz-mission-control.json` | The custom dashboard |

`scripts/homelab-sleep` and `scripts/homelab-wake` (symlinked into
`~/.local/bin`) power the lab down and up safely, see "On call".

The cloudflared PodMonitor lives with the cloudflared manifests in this
repo, in `workloads/cloudflared` (`workloads/cloudflared/podmonitor.yaml`).
Argo CD manages it through the `cloudflared` Application.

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

**Alerts.** Prometheus evaluates alert rules; Alertmanager decides who hears
about them. See "On call" below. Rules also show in Grafana under
*Alerting -> Alert rules* and on the Mission Control "Red alert board".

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

## On call: pages to your phone

The goal: if something breaks, your phone buzzes; if the *alerting itself*
breaks, your phone buzzes too.

```
Prometheus rules --firing--> Alertmanager --> Pushover  --> phone (critical = emergency, warning = normal)
Watchdog (always firing) --> Alertmanager --every 5m--> Healthchecks.io --silence for too long--> Pushover --> phone
```

### Severity map

| Severity | Alerts (ours) | Pushover | Behaviour |
| --- | --- | --- | --- |
| `critical` | `DutchBlitzDown` (no ready pod 10m), `DutchBlitzTunnelDown` (no Cloudflare edge connections 10m), `DutchBlitzBackupFailingForHours` (no successful backup for 3h); plus the chart's own critical rules (API server/kubelet down, disks nearly full, certs about to expire, ...) | priority **2** (emergency) | Sound `siren`, re-notifies every 60s for up to 1h until you tap *Acknowledge* in the Pushover app. Bypasses quiet hours and silent mode. |
| `warning` | `DutchBlitzBackupStale` (no backup for 45m), `DutchBlitzBackupMissing`, `DutchBlitzBackupJobFailed`, `CloudflareTunnelDegraded` (fewer than 8 edge connections); plus the chart's warning rules (pod crash-looping, node memory/disk getting tight, ...) | priority **0** (normal) | One notification, repeated at most every 12h while it keeps firing. |
| `info`, none | e.g. `CPUThrottlingHigh`, `InfoInhibitor` | none | Dropped (they still show in Grafana). |

Resolved notifications go to Pushover too, always at priority 0 (a resolved
message at priority 2 would start a *new* emergency). Note that a resolved
alert does not cancel a Pushover emergency that is already retrying; tap
*Acknowledge* in the app. A critical alert suppresses the warning with the
same `alertname` and `namespace` (inhibit rule), so you get one page, not two.
Alerts are grouped by `alertname` + `namespace`, waiting 30s to batch up
related ones.

Pushover facts: retry must be at least 30s and expire at most 3h; emergency
alerts need `retry` and `expire`, which is why the critical receiver sets
`retry: 60s`, `expire: 1h`.

### Where the config lives, and the secrets

- Routing, receivers and the inhibit rule: `alertmanager.config` in
  `monitoring/values.yaml`. It contains **no keys**.
- Keys come from four single-line files on the Mac, each `chmod 600`, never
  committed: `~/.config/homelab-k8s/pushover-user-key`, `pushover-app-token`,
  `healthchecks-ping-url` (the full `https://hc-ping.com/<uuid>`) and
  `healthchecks-api-key` (read-write project key; used only by the scripts).
- `install.sh` always copies the two Pushover keys into the Kubernetes Secret
  `alertmanager-credentials`. The chart mounts it into Alertmanager at
  `/etc/alertmanager/secrets/alertmanager-credentials/`, and the config points
  at those files with `user_key_file` and `token_file`.
- Until `healthchecks-ping-url` is a real `https://hc-ping.com/<uuid>` URL,
  Watchdog is routed to the `null` receiver (no webhook, no errors). The
  Healthchecks receiver lives in `values-healthchecks.yaml`.
- **To turn the dead man's switch on:** fix both Healthchecks files
  (`healthchecks-ping-url` and `healthchecks-api-key`), then re-run
  `KUBECONFIG=~/.kube/homelab-k3s.yaml ./monitoring/install.sh`. That is the
  only step: the script adds the ping URL to the Secret and applies the overlay.
- Rotating a key: overwrite the file, run `./monitoring/install.sh` again, then
  `kubectl -n monitoring rollout restart statefulset alertmanager-kps-alertmanager`.

### The dead man's switch

If Prometheus, Alertmanager, the cluster or your internet dies, *nothing*
alerts, because the alerter is dead. The fix is an alert that is **always**
firing: the chart's `Watchdog` rule. Alertmanager routes it to a webhook that
POSTs to your Healthchecks.io ping URL every ~5 minutes (`repeat_interval: 5m`).
Healthchecks expects a ping within its schedule; if pings stop it marks the
check *down* and its own Pushover integration pages you from outside your house.

In Healthchecks, set the check to **period 10 minutes, grace 10 minutes**
(pings every 5, so one or two can be lost), and add a **Pushover integration**
(Integrations -> Add -> Pushover) at *Emergency* or *High* priority, so a dead
pipeline is just as loud as a critical alert. This integration is inside
Healthchecks itself; it is separate from Alertmanager's Pushover routing and
is what pages you if the Watchdog pings stop.

### Pause and auto-resume (planned downtime)

Turning the lab off also stops the pings, which would page you. So:

```
homelab-sleep            # pause the check, verify, shut pve1 down, wait for the iDRAC to say OFF
homelab-sleep --dry-run  # show what it would do; changes nothing
homelab-sleep --force    # shut down even if the pause could not be confirmed
homelab-wake             # iDRAC power-up, wait for ssh + 3 Ready nodes, show the check status
```

- `homelab-sleep` calls the Healthchecks API (`POST /api/v3/checks/<uuid>/pause`,
  uuid taken from the ping URL) and checks that the status really is `paused`.
  If it cannot, it refuses to shut down (unless `--force`).
- There is no "resume" step. Healthchecks automatically un-pauses a check when
  a ping arrives, so the first Watchdog ping after Prometheus is back resumes it.
  After a wake, rules that could trip during boot are held back
  (`DutchBlitzDown` needs 10 minutes, backup rules wait 20 minutes after
  Prometheus starts).
- Manual: `homelab-wake --status` prints the check's status and last ping.

The scripts live in `scripts/` and are symlinked into `~/.local/bin` (already
on your PATH). They read the two Healthchecks key files and never print them.

### Silencing alerts (Alertmanager)

A silence mutes matching alerts for a while without changing any rules. Use it
before planned work.

- Grafana: *Alerting -> Silences -> Add silence* (uses the Alertmanager data source).
- Alertmanager UI: `kubectl -n monitoring port-forward svc/kps-alertmanager 9093:9093`, open
  http://localhost:9093 -> *Silences* -> *New Silence*.
- CLI (from inside the cluster, no port-forward needed):

```
kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- \
  amtool silence add alertname=KubePodCrashLooping namespace=dutch-blitz \
  --duration=2h --comment="deploying" --author=jeremy --alertmanager.url=http://localhost:9093
kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- \
  amtool silence query --alertmanager.url=http://localhost:9093
```

Silences live on Alertmanager's 1 GiB local-path volume, so they survive restarts.
Do **not** silence `Watchdog`; pause the check with `homelab-sleep` instead.

### Tuning choices for k3s

- The controller-manager/scheduler/proxy/etcd rules are off (nothing to scrape).
- The chart's `KubeJobFailed` is off: the backup CronJob keeps its last 3 failed
  Jobs, so it would keep firing after a backup recovered. `DutchBlitzBackupJobFailed`
  replaces it and clears on the next successful backup.
- Alertmanager's own send-failure alerts (`AlertmanagerFailedToSendAlerts`, `AlertmanagerClusterFailedToSendAlerts`) are routed to the normal-priority Pushover receiver, not emergency: paging because it couldn't page is silly, and a real outage is covered by the Healthchecks dead man's switch.
- Chart `critical` alerts are paging-worthy but rare on a healthy 3-node
  cluster. If one turns out to be noisy, either add a silence or lower it in
  `values.yaml` by routing that `alertname` to the warning receiver.

### How to test

1. **Normal-priority Pushover** (never test emergencies): fire a short-lived warning.
   ```
   kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- \
     amtool alert add PagingTest severity=warning namespace=monitoring \
     --annotation=summary="Test page, ignore" --end=$(date -u -v+3M +%Y-%m-%dT%H:%M:%SZ) \
     --alertmanager.url=http://localhost:9093
   ```
   Within about 30 seconds Pushover shows "Warning: PagingTest". It ends itself
   after 3 minutes and you get a "Resolved" note. (`date -v` is the macOS form.)
2. **Routing without sending anything:** `amtool config routes test --config.file=<rendered config> severity=critical alertname=X`
   prints the receiver that would be used.
3. **Dead man's switch:** `homelab-wake --status` should show `status=up` and a
   `last_ping` under ~6 minutes ago. To see it page, stop Alertmanager for >20
   minutes with the check un-paused (`kubectl -n monitoring scale statefulset alertmanager-kps-alertmanager --replicas=0`,
   then back to 1) and watch Healthchecks mark it down.
4. **Scripts:** `homelab-sleep --dry-run` and `homelab-wake --dry-run` read the
   iDRAC power state and the check status and change nothing.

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
kubectl -n monitoring delete secret alertmanager-credentials grafana-admin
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
