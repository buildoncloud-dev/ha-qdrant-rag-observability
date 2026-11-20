# ha-qdrant-rag-observability

A highly available vector database platform with a traced RAG pipeline — built to be **run and
measured**, not described. Three-node Qdrant Raft cluster on snapshot-capable CSI storage, a CPU
embedding service and RAG API whose requests are traced end to end, k6 load and fault injection,
and an evidence pipeline that turns every run into `results/summary.md`.

| | |
|---|---|
| **Stack** | Qdrant 1.20.2 (3 Raft voters, 3 shards × replication 2) · ONNX MiniLM-L6-v2 (384d, CPU) · FastAPI · k6 0.54 · Prometheus 3.0 · Grafana 11.3 · Tempo 2.6 · OTel Collector 0.115 |
| **Host** | Windows 11 + WSL2 Ubuntu, Docker Desktop, kind 0.24.0 (k8s 1.31), 16 GB RAM budget |
| **Prove it** | `make up` → `make demo` → read [`results/summary.md`](results/summary.md) |

---

## The problem

"3-node vector DB, HA RAG pipeline, survives a node drain" is easy to claim and hard to prove.
The usual evidence is a screenshot of `kubectl get pods` — which proves *scheduling*, not
availability, and which nobody can re-run.

This repo turns each claim into a falsifiable assertion measured by a load generator:

| Claim | Assertion | Where |
|---|---|---|
| The vector DB is highly available | 3 replicas on 3 distinct nodes (required anti-affinity), PDB `maxUnavailable=1`, 3 Raft peers | `scenarios/smoke.sh` |
| Losing a node does not lose queries | 20 rps for 150 s while a worker is drained → **0 client failures**, quorum retained, replica returns on uncordon | `scenarios/node-drain.sh` |
| Losing the leader is a non-event | leader killed with SIGKILL under load → new leader elected, 0 failures, peers back to 3 | `scenarios/pod-kill.sh` |
| Data can be restored | Qdrant collection snapshot → CSI `VolumeSnapshot` → restored PVC → **new collection with identical point count** | `scenarios/snapshot-restore.sh` |
| Quantization is a trade, not free | recall@10 vs exact float32, latency p50/p95/p99, on-disk bytes — same vectors in three collections | `scenarios/bench-quant.sh` |
| The RAG path is observable | one trace with `embed → search → generate` spans across **two services** | `scenarios/smoke.sh` + `scripts/trace_check.py` |

## Architecture

```mermaid
flowchart LR
    k6["k6 jobs<br/>ingest · query · resilience"] --> api
    subgraph rag["ns: rag"]
      api["rag-api ×2"] --> emb["embedding ×2<br/>ONNX 384d"]
    end
    api --> q0 & q1 & q2
    subgraph qd["ns: qdrant — Raft"]
      q0["qdrant-0"] <--> q1["qdrant-1"]
      q1 <--> q2["qdrant-2"]
    end
    api --> col["otel-collector"] --> tempo["Tempo"]
    col -.-> prom["Prometheus"] -.-> graf["Grafana"]
    prom --- tempo
```

Full version with CSI volumes, scrape paths and the request sequence:
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) ·
[`docs/diagrams/`](docs/diagrams/).

## Prerequisites

- Windows 11 with **WSL2 Ubuntu** (all `make` targets must run there — kind and the CSI driver
  need a real Linux node; the Makefile refuses to run on Windows for that reason).
- Docker Desktop with the WSL2 backend, **≥ 12 GB free RAM** (16 GB recommended; the stack peaks
  around 6-8 GB).
- In WSL: `kind` 0.24.0, `kubectl` 1.31+, `helm` 3.16+, `docker`, `make`, `python3`, `jq`, `curl`,
  `git`. `make preflight` checks all of this in under 2 minutes and tells you what is missing.
- Network access on first run (charts, pinned images, the ONNX model baked into the embedding
  image). Afterwards everything is local.

## Quick start

```bash
git clone <this repo> && cd ha-qdrant-rag-observability
make preflight        # host + tool check, <= 2 min
make up               # kind cluster, CSI + snapshots, Qdrant, observability, apps (~5 min cold, ~30 s warm)
make demo             # all six scenarios with evidence capture (~12-15 min)
make report           # regenerate summary/charts/benchmark table from raw data
```

Then:

```bash
open results/summary.md        # verdict table, timings, benchmark table, limitations
make test-one SCENARIO=pod-kill   # re-run a single scenario
make fast-reset               # drop benchmark data, keep the cluster (< 30 s)
make clean                    # delete the cluster, keep results/
make clean-all                # delete cluster, images, caches, results
```

UIs (each in its own shell):

```bash
kubectl -n observability port-forward svc/grafana 3000:80            # admin/admin
kubectl -n observability port-forward svc/tempo 3200:3200
kubectl -n qdrant port-forward svc/qdrant 6333:6333
kubectl -n rag port-forward svc/rag-api 8080:8080                    # /docs for Swagger
```

## Measured results

All numbers below are produced by `make report` from `results/summary.json` — nothing is typed by
hand. The authoritative version, including per-assertion counts and phase timings, is
[`results/summary.md`](results/summary.md).

<!-- RESULTS_TABLE -->
| Measurement | Value |
|---|---|
| **cold `make up`** (kind + CSI + Qdrant + observability + apps) | **309 s** (58 s of it is the CSI snapshot self-test); a re-run on a healthy cluster takes **30 s** |
| nodes / Qdrant topology | 4 nodes, 3 replicas on 3 distinct nodes, 3 shards × repl 2, 3 Raft peers |
| ingest throughput (50 000 docs → 3 collections) | **198 docs/s**, 150 000 points written, 0 failed requests, 257 s |
| search, database only (p50 / p95 / p99) | float32 13.8 / 17.6 / 44.6 ms · int8 14.1 / 19.8 / 38.1 ms · binary 12.4 / 19.4 / **30.5** ms |
| search, end-to-end p95 (embedding included) | float32 85.1 ms · int8 79.3 ms · binary 82.1 ms |
| recall@10 vs exact float32 | int8 **0.907**, binary **0.890** (synthetic near-duplicate corpus — see caveat) |
| on-disk bytes (50k × 384d) | float32 128.4 MB · int8 128.4 MB · binary 139.5 MB (**quantization does not shrink disk**) |
| Qdrant cluster RSS (3 pods, 150k points) | **464 MiB** (vectors mmap'ed from disk) |
| Raft leader killed under 20 rps | 2201 requests, **0 failures, 0 retries**, new leader elected, 3/3 peers again in **18.8 s** |
| worker drained under 20 rps | 3001 requests, **0 failures**, quorum kept, replica back **170 s** after uncordon |
| CSI `VolumeSnapshot` → restored PVC → new collection | snapshot ready **2.6 s**, upload+restore **6.4 s**, **2000/2000 points** identical, RTO **15.3 s** |
| trace of one answer request | **6 spans, 2 services**: `rag.answer → rag.search → embed → embed.batch → qdrant.search → generate` |
| peak container memory / CPU (app namespaces) | 3.5 GiB / 3.3 cores |

Run-to-run variance on a shared laptop is real: binary's p50 moved between 7.7 ms and 12.4 ms across
runs with page-cache state, while its **p99 and recall stayed stable** — which is why the assertions
target p99, recall, counts and failure rates rather than p50.

## The demo, scenario by scenario

| # | Scenario | What it does | Verdict criterion |
|---|---|---|---|
| 01 | `smoke` | asserts topology, Raft, collection config (3 shards × repl 2, quantization per collection), ingest/search/answer, 8 Prometheus targets, trace shape | all assertions pass |
| 02 | `ingest-load` | 50 000 documents → embedded once, written to 3 collections via k6 (8 VUs, 64-doc batches) | 50 000 points per collection, < 1 % failed requests, all collections green |
| 03 | `bench-quant` | float32 vs scalar int8 vs binary: DB latency, end-to-end latency, recall@10 vs exact search, on-disk bytes | recall thresholds met, disk not blown up |
| 04 | `pod-kill` | SIGKILL the Raft **leader** at 20 rps | 0 client failures, new leader, 3 peers again |
| 05 | `node-drain` | drain a worker that holds a replica, at 20 rps; then uncordon | 0 client failures, quorum kept, replica returns |
| 06 | `snapshot-restore` | collection snapshot → CSI `VolumeSnapshot` → restored PVC → new collection | identical point count, queryable |

## Benchmark headline

The full table with method, tool versions and caveats is [`docs/BENCHMARKS.md`](docs/BENCHMARKS.md).
Two findings worth knowing before you read it:

- **Quantization does not shrink disk in Qdrant.** The original float32 vectors stay on disk for
  rescoring, so the quantized collections are *not* smaller. It buys per-comparison cost and
  (with `always_ram: true`) RAM. Measured, not assumed.
- **At 50k vectors the end-to-end tail is the embedder, not the database.** Optimising HNSW when
  the p95 is dominated by a ~5 ms embedding call plus queueing is optimising the wrong component.
- **Binary is the only mode that wins consistently**: lowest p99 in every run; its p50 depends on
  page-cache state, which is why the benchmark reports three percentiles instead of one.

## Design trade-offs

| Decision | Consequence | Record |
|---|---|---|
| 3 Raft voters, replication 2, `write_consistency_factor: 2` | survives 1 node loss; writes stop at 2 losses; 2× write amplification | [ADR-0001](docs/adr/0001-qdrant-raft-topology.md) |
| Three collections with identical vectors, exact float32 as ground truth | comparable numbers, no "approximation vs approximation" | [ADR-0002](docs/adr/0002-quantization-benchmark-design.md) |
| Per-node hostpath CSI + distributed snapshotter | real `VolumeSnapshot` on kind; node-local volumes cannot move between nodes | [ADR-0003](docs/adr/0003-csi-hostpath-for-snapshots.md) |
| Manual OTel spans, W3C propagation, metrics scraped | domain-shaped traces across 2 services; no operator, no ServiceMonitor CRDs | [ADR-0004](docs/adr/0004-tracing-and-metrics.md) |
| Evidence generated from measurements | numbers are re-derivable and failures leave evidence | [ADR-0005](docs/adr/0005-evidence-from-data.md) |

## Mapping to a managed cloud cluster

| This POC | AWS | GCP | Azure |
|---|---|---|---|
| kind 1 CP + 3 workers | EKS + 3 × m6i.2xlarge | GKE + 3 × e2-standard-8 | AKS + 3 × Standard_D8s_v5 |
| `qdrant-ssd` (hostpath CSI) | `ebs.csi.aws.com` (gp3) | `pd.csi.storage.gke.io` | `disk.csi.azure.com` |
| `VolumeSnapshotClass qdrant-ssd-snap` | EBS snapshot class | PD snapshot class | Azure Disk snapshot class |
| Prometheus + Grafana + Tempo | self-managed or AMP/AMG | GMP or self-managed | Azure Monitor managed Prometheus |
| k6 Jobs | k6 operator | k6 operator | k6 operator |

Only the StorageClass, the VolumeSnapshotClass and the node labels change; the manifests and the
scenarios are identical. Network-attached storage also removes the node-local drain caveat.

## Limitations (honest list)

- **Node-local storage**: an evicted Qdrant replica cannot be rescheduled while its node is
  drained; service continues on 2/3 replicas and the replica returns on uncordon. With EBS/PD/Disk
  CSI it would reschedule immediately.
- **Snapshot granularity**: on a distributed deployment, a collection snapshot contains only the
  shards local to the node that served the request (measured: 669/1000 points for a 3-shard
  collection). Full-collection backup needs per-node snapshots.
- **Synthetic corpus**: 50k generated documents, not a real corpus; recall numbers are indicative.
- **Mock LLM**: deterministic extractive "generation" with simulated ~40 ms latency, labelled
  `mock-llm-v1` everywhere. The trace shape is real; the model is not.
- **Single laptop**: CPU shared with the host, Prometheus/Tempo retention 6 h, no persistence for
  Grafana, `admin/admin`, no TLS, Qdrant API key disabled. This is a POC, not a service.
- **Dashboard PNGs are not rendered**: the stack ships no `grafana-image-renderer` (≈1 GB of
  images), so `/render` returns a small placeholder. The four dashboards are validated through the
  Grafana API (`results/dashboards/served.txt`) and the same series are rendered to PNG by
  `results/charts/`. Stated in `results/summary.md` too.

## Repository layout

```
.
├── Makefile                    # up · demo · test · test-one · report · fast-reset · clean
├── manifests/
│   ├── kind/cluster.yaml       # 1 control plane + 3 workers
│   ├── csi/                    # hostpath driver (DaemonSet) + snapshotter + SC/VSClass
│   ├── observability/          # otel-collector, tempo
│   ├── app/                    # embedding, rag-api
│   └── grafana/dashboards/     # 4 dashboards, generated by scripts/gen_dashboards.py
├── helm/                       # qdrant, prometheus, grafana values (all versions pinned)
├── src/
│   ├── embedding/              # FastAPI + onnxruntime + tokenizers, model baked in
│   ├── rag/                    # API, Qdrant REST client, mock LLM, ragctl CLI
│   └── loadgen/                # k6 scripts: ingest, query, resilience
├── scripts/
│   ├── preflight.sh  cluster.sh  csi.sh  images.sh  platform.sh  app.sh  up.sh
│   ├── scenarios/              # 01..06 + shared harness (_lib.sh)
│   ├── report.py  report.sh    # summary.json/md, charts, BENCHMARKS.md
│   ├── trace_check.py          # asserts the span tree in Tempo
│   └── versions.env            # single source of truth for every pinned version
├── tests/unit/                 # pytest: LLM, CLI contract, dashboard JSON, static invariants
├── docs/                       # architecture, benchmarks, capacity, runbook, ADRs, interview Q&A
└── results/                    # generated evidence (summary, metrics, logs, charts, dashboards)
```

## Cleanup

```bash
make clean        # delete the kind cluster; results/ is kept
make clean-all    # also remove local images, .cache and results/
```

## Licence

MIT. Vendored upstream manifests (CSI driver, snapshotter CRDs) keep their Apache-2.0 provenance —
see the headers of the files in `manifests/csi/` and `docs/adr/0003-csi-hostpath-for-snapshots.md`.
