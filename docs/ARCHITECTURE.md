# Architecture

## What this is

A local, reproducible model of a production vector-search platform: a 3-node Qdrant Raft
cluster on CSI-backed storage, a RAG service whose request path is fully traced, and a
benchmark harness that compares quantization modes on the same data.

The interesting part is not the happy path. It is that the failure modes are exercised:
a Raft leader killed under load, a node drained under load, and a collection restored from
a CSI `VolumeSnapshot` into a new collection without touching the original.

## Topology

```mermaid
flowchart TB
    subgraph client["Load & fault injection (host)"]
        k6["k6 Jobs<br/>ingest · query · resilience"]
        harness["scripts/scenarios/*.sh<br/>kill · drain · snapshot"]
    end
    subgraph rag["namespace: rag"]
        api["rag-api (2)<br/>/v1/ingest /v1/search /v1/answer"]
        emb["embedding (2)<br/>ONNX MiniLM-L6-v2 · 384d"]
    end
    subgraph qd["namespace: qdrant (Raft, 3 voters)"]
        q0["qdrant-0"]
        q1["qdrant-1"]
        q2["qdrant-2"]
    end
    subgraph obs["namespace: observability"]
        col["OTel collector"]
        tempo["Tempo"]
        prom["Prometheus"]
        graf["Grafana"]
    end
    k6 --> api
    harness -.-> qd
    api --> emb
    api --> q0 & q1 & q2
    q0 <--> q1
    q1 <--> q2
    api --> col
    emb --> col
    col --> tempo
    prom --> api & emb & q0
    graf --> prom & tempo
```

Sources: [`docs/diagrams/architecture.mmd`](diagrams/architecture.mmd) and
[`docs/diagrams/request-trace.mmd`](diagrams/request-trace.mmd). Render with
`mmdc -i docs/diagrams/architecture.mmd -o results/diagrams/architecture.svg`
(`make report` does this automatically when `mmdc` is installed).

## Components and why they exist

| Component | Replicas | Why it is here | Where it is configured |
|---|---|---|---|
| Qdrant | 3 (Raft, 3 shards, repl 2) | vector store: quantization, on-disk mmap, sharding, replication | `helm/qdrant-values.yaml` |
| CSI hostpath driver (DaemonSet) | 1 per node | gives real `VolumeSnapshot` semantics on kind | `manifests/csi/hostpath-driver.yaml` |
| snapshot-controller + csi-snapshotter | 1 + per node | turns a PVC into a restorable snapshot | `manifests/csi/snapshot-controller.yaml` |
| embedding | 2 | CPU ONNX MiniLM-L6-v2, 384 dims; the expensive part of a RAG request | `src/embedding/`, `manifests/app/embedding.yaml` |
| rag-api | 2 | ingest / search / answer; owns the trace shape and the metric names | `src/rag/`, `manifests/app/rag-api.yaml` |
| OTel collector | 1 | OTLP in, Tempo out; single place to change sampling or add exporters | `manifests/observability/otel-collector.yaml` |
| Tempo | 1 | trace store for `embed → search → generate` | `manifests/observability/tempo.yaml` |
| Prometheus | 1 | scrapes pods (Qdrant, both services, collector) | `helm/prometheus-values.yaml` |
| Grafana | 1 | 4 dashboards + Tempo datasource | `helm/grafana-values.yaml`, `manifests/grafana/dashboards/` |
| k6 | Job per scenario | load for ingest, query and resilience scenarios | `src/loadgen/` |

## Data model

One embedding space: 384-dim `float32`, cosine distance, L2-normalised. Three collections
hold *the same 50k vectors* so the only variable is quantization:

| collection | quantization | storage | purpose |
|---|---|---|---|
| `bench_float32` | none | vectors on disk (mmap), payload on disk | latency/recall reference (exact search = ground truth) |
| `bench_scalar` | scalar int8 (quantile 0.99, `always_ram: false`) | quantized vectors on disk | 4x smaller, tiny recall loss |
| `bench_binary` | binary (1 bit/dim, `always_ram: false`, rescoring) | quantized on disk | 32x smaller, needs rescoring |

Every collection: `shard_number: 3`, `replication_factor: 2`,
`write_consistency_factor: 2`. That is the minimum topology in which a single node loss is
survivable and measurable: 3 shards spread over 3 nodes, each shard on 2 replicas.

## Request paths

**Ingest** (`POST /v1/ingest`): batch of docs → one embedding call per batch (`embed` span) →
N upserts, one per target collection (`qdrant.upsert` spans). Embedding once and fanning out
is what makes "50k docs into 3 collections" a 50k-embedding job, not 150k.

**Search** (`POST /v1/search`): query → `embed` span → `qdrant.search` span → hits.
Every 20th search also runs the same query *exactly* against `bench_float32` and publishes
`rag_recall_proxy{collection}` — an online recall proxy, not a lab-only number.

**Answer** (`POST /v1/answer`): `rag.answer` → `rag.search` (embed + qdrant) → `generate`
(mock LLM, ~40 ms) → answer + citations. This is the trace shown in the dashboards.

## Cluster and storage decisions

- **kind with 1 control plane + 3 workers.** 3 workers are required, not decorative: the
  required podAntiAffinity means 3 Qdrant replicas cannot co-locate. A 2-worker cluster
  would leave one pod Pending forever.
- **hostpath CSI in its "distributed" form** (one plugin per node, per-node provisioning,
  `--node-deployment=true`) because a single-plugin-node CSI would pin every PVC to one node
  and make the anti-affinity impossible.
- **`WaitForFirstConsumer` + strict topology** so a node-local volume is created on the node
  that will run the pod — and so a *restored* volume lands on the node that holds the data.
- **Snapshot volume separate from the data volume** (`snapshotPersistence.enabled: true`).
  Qdrant writes collection snapshots to `/qdrant/snapshots`; keeping that on its own PVC
  means the `VolumeSnapshot` captures a self-contained artifact, not a live database file.

## Observability design

- **Traces**: manual spans (no auto-instrumentation) so the span names match the domain:
  `rag.answer` → `rag.search` → `embed` (→ remote `embed.batch`) → `qdrant.search` → `generate`.
  W3C `traceparent` is propagated explicitly across the service boundary, which is why one
  trace contains spans from two services.
- **Metrics**: `/metrics` on every pod; Prometheus discovers pods by label
  (`kubernetes_sd_configs` with `role: pod`), so a rescheduled pod is scraped automatically.
- **Dashboards**: query latency (where the time goes), recall proxy, Raft health, embedding
  latency. Generated from `scripts/gen_dashboards.py` so panel queries cannot drift.

## What breaks first (and what the tests show)

| Failure | Expectation | Where it is proven |
|---|---|---|
| Raft leader killed | new leader elected in seconds, zero client errors | `pod-kill` scenario |
| Worker drained | 2/3 replicas serve, zero client errors | `node-drain` scenario |
| Data volume lost | restore from `VolumeSnapshot` into a new collection | `snapshot-restore` scenario |
| Quantization too aggressive | recall@10 measured against exact search | `bench-quant` scenario |

Node-local storage has one consequence that is called out instead of hidden: an evicted
replica cannot be rescheduled to another node, because its PV is bound to the drained node.
Service continuity is unaffected (replication factor 2), and the replica returns on uncordon.
On a production cluster with network-attached CSI (EBS/PD/Disk), the pod would reschedule
immediately — see [ADR-0003](adr/0003-csi-hostpath-for-snapshots.md).
