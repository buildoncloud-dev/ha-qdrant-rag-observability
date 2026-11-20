# Runbook

Operational procedures for the POC stack: how to look at it, how to prove it works, how to
recover it when it does not. Commands assume you are inside WSL2 Ubuntu, in the repo root.

## 1. Sanity check (30 seconds)

```bash
bash scripts/status.sh          # nodes, qdrant pods, replicas, counts, raft leader
make up                         # idempotent: no-op when healthy, repairs when not
```

`make up` is safe to run any time. It skips phases that are already healthy and re-applies
anything that is missing.

## 2. Open the UIs

```bash
kubectl -n observability port-forward svc/grafana 3000:80     # http://localhost:3000  admin/admin
kubectl -n observability port-forward svc/prometheus-server 9090:80
kubectl -n observability port-forward svc/tempo 3200:3200
kubectl -n qdrant port-forward svc/qdrant 6333:6333           # Qdrant REST
kubectl -n rag port-forward svc/rag-api 8080:8080             # RAG API (Swagger at /docs)
```

Grafana dashboards: *RAG · Query latency*, *RAG · Recall proxy & ingestion*,
*Qdrant · Raft & replica health*, *RAG · Embedding latency*.

## 3. Prove the interesting behaviours

```bash
make test-one SCENARIO=smoke             # topology + telemetry assertions (~15s)
make test-one SCENARIO=ingest-load       # 50k docs x 3 collections
make test-one SCENARIO=bench-quant       # latency/recall/disk table
make test-one SCENARIO=pod-kill          # kill the Raft leader under load
make test-one SCENARIO=node-drain        # drain a worker under load
make test-one SCENARIO=snapshot-restore  # VolumeSnapshot -> new collection
make report                              # regenerate summary + charts from raw data
```

Each scenario writes to `results/logs/<scenario>/` (pods/events before and after) and
`results/metrics/` (measurements). Read `results/summary.md` for the verdict table.

## 4. Common failures

### A scenario fails with "rag-api is not ready"

```bash
kubectl -n rag get pods
kubectl -n rag logs deploy/rag-api --tail=50
kubectl -n rag describe pod -l app=rag-api | tail -30
```

Most likely: the image was rebuilt but not loaded (`bash scripts/images.sh load`), or the
node image lost the layer after a cluster recreate (`make up` re-loads it).

### Qdrant pod Pending

```bash
kubectl -n qdrant describe pod qdrant-0 | tail -20     # usually "did not have enough free storage"
kubectl get csistoragecapacities -n default            # should list 3 x 100Gi for qdrant-ssd
kubectl -n default get ds csi-hostpathplugin           # 3/3 ready?
```

If `CSIStorageCapacity` is empty, the CSI DaemonSet lost `--enable-capacity` (see
[ADR-0003](adr/0003-csi-hostpath-for-snapshots.md)).

### VolumeSnapshot stuck at `readyToUse: false`

```bash
kubectl -n jqdrant get volumesnapshot
kubectl get volumesnapshotcontent -o wide              # check LABELS: managed-by=<node>
kubectl -n kube-system logs deploy/snapshot-controller --tail=30
kubectl -n default logs ds/csi-hostpathplugin -c csi-snapshotter --tail=30
```

Symptoms map to causes in ADR-0003: missing `--enable-distributed-snapshotting`, missing
`nodes` RBAC, or a snapshot whose PVC never bound to a node.

### Writes start failing during/after a drain

```bash
kubectl -n qdrant get pods -o wide
kubectl -n rag exec deploy/rag-api -- python cli.py cluster
```

With 3 voters, 2 down means no quorum. Uncordon and wait:

```bash
kubectl uncordon rag-ha-worker3
kubectl -n qdrant rollout status sts/qdrant --timeout=300s
```

### Grafana shows "No data"

```bash
kubectl -n observability get pods
# is the target up?
kubectl -n observability port-forward svc/prometheus-server 9090:80 &
curl -s 'localhost:9090/api/v1/query?query=up{job=~"qdrant|rag-api|embedding"}' | jq '.data.result[].labels'
```

Scrapes are pod-based; if a pod's label `app` changed, the relabel rules will not match it.

### Traces are missing

```bash
kubectl -n observability logs deploy/otel-collector --tail=40   # exporter errors?
kubectl -n observability logs deploy/tempo --tail=40            # ingester started?
kubectl -n rag exec deploy/rag-api -- env | grep OTEL           # endpoint configured?
```

The collector retries for a while if Tempo is not ready yet; a `connection refused` burst at
startup is expected and self-heals.

## 5. Reset / recover

| Goal | Command | Time |
|---|---|---|
| Re-run a scenario from clean data | `make fast-reset && make test-one SCENARIO=ingest-load` | ~30s + scenario |
| Recreate the cluster | `make clean && make up` | ~6-9 min cold |
| Delete everything including evidence | `make clean-all` | ~1 min |
| Re-apply platform only | `bash scripts/platform.sh all` | ~2-3 min |

## 6. Where the evidence lives

```
results/
  summary.md          verdict table, timings, benchmark table (generated)
  summary.json        same data, machine-readable
  metrics/            measurements.jsonl, scenarios.jsonl, timings.tsv, k6-*.json, bench_quant.json
  logs/               per-scenario stdout/stderr + before/after cluster state
  charts/             PNG charts rendered from metrics/
  dashboards/         Grafana dashboard JSON (+ served.txt)
```

To answer "did the drain really keep serving?", read `results/metrics/k6-resilient.json`
(`http_req_failed` rate and `query_failures`) and
`results/logs/node-drain/before.txt` vs `after.txt`.

## 7. Known operational limits of this POC

- Prometheus retention 6h, no persistence: restarting the pod loses history.
- Tempo local backend, 6h: same.
- Grafana admin/admin, no TLS: local only, never expose it.
- Node-local storage: an evicted replica waits for its node (see ADR-0003).
- Qdrant has no API key here (`apiKey: false`); production must enable it and store it in a
  Secret, not in values.yaml.
