# claude-worker monitoring — in-guest metrics + memory/disk alerts

Closes the blind spot where the **claude-worker VMs** (192.168.0.141–144) were
not scraped by Prometheus: the kube-prometheus-stack node-exporter DaemonSet
only covers the rdxa *hosts*, and the Incus `/1.0/metrics` endpoint
(`incus-monitoring/`) only gives hypervisor-side per-VM stats. Neither exposes
the in-guest signals that matter for the OOM class of incident.

Realized on **2026-06-05**, when `claude-worker-2` OOM-thrashed unseen until
sshd stopped answering its banner. See memory `project_claude_worker_oom`.

## Architecture

```
┌────────────┐  HTTP :9100   ┌──────────────────────────────┐
│ Prometheus │ ────────────► │ claude-worker-{1..4} VMs     │
│ monitoring │  /metrics     │  node_exporter (bootstrap §8.5)│
└─────┬──────┘               │  ufw allow 9100 from LAN      │
      │                      └──────────────────────────────┘
      ▼
 Alertmanager / Grafana
```

The node_exporter is installed **on each VM** by
`platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` (Section 8.5) — it
runs as a systemd service bound to `:9100`, gated by `ufw` to the LAN. The
key metrics this unlocks: `node_vmstat_oom_kill` (direct OOM counter),
`node_pressure_memory_*` (PSI), `node_memory_MemAvailable_bytes`, swap, and
per-mount `node_filesystem_*`.

## Files

| File | Applied as |
|---|---|
| `scrapeconfig.yaml` | `ScrapeConfig` in `monitoring/` (picked up via `release: kube-prometheus-stack`) — static targets `192.168.0.141..144:9100`, job `claude-worker-node`, relabeled to `worker=claude-worker-N` |
| `alerts.yaml` | `PrometheusRule` `claude-worker-memory` — OOM-kill, low-memory, swap-exhausted, memory-PSI, disk-full, exporter-down |

## Apply

```bash
kubectl --kubeconfig ../../kubeconfig apply -f scrapeconfig.yaml -f alerts.yaml
```

(No Secret/cert needed — unlike the Incus mTLS scrape, node_exporter is plain
HTTP on the LAN behind ufw.)

## Verify

```bash
# Targets UP (4 under job=claude-worker-node):
kubectl -n monitoring exec -ti prometheus-kube-prometheus-stack-prometheus-0 -c prometheus -- \
  wget -qO- 'http://localhost:9090/api/v1/targets?state=active' \
  | grep -o '"job":"claude-worker-node"[^}]*"health":"[^"]*"'

# Rules loaded:
kubectl -n monitoring exec -ti prometheus-kube-prometheus-stack-prometheus-0 -c prometheus -- \
  wget -qO- 'http://localhost:9090/api/v1/rules' | grep -o 'ClaudeWorker[A-Za-z]*'

# Spot-check an exporter directly from a cluster host:
curl -s http://192.168.0.142:9100/metrics | grep -E '^node_vmstat_oom_kill|^node_memory_SwapTotal_bytes'
```

## Notifications (follow-up, not yet wired)

Alertmanager has no external receiver configured, so these alerts are currently
visible only in the Alertmanager UI / Grafana. To get pushed (email / Slack /
ntfy), add a receiver + route to the kube-prometheus-stack
`alertmanager.config` values and re-apply the chart.
