# Results

Generated 2026-11-20T11:56:50Z by `make report` from `results/metrics/*` - **do not hand-edit numbers here**.

**6/6 scenarios passed.**

## Run metadata

| item | value |
|---|---|
| host | `DESKTOP-OU1GD19` (kernel 5.15.153.1-microsoft-standard-WSL2) |
| CPU / RAM | 20 vCPU / 31 GiB |
| kind / node image | v0.24.0 / `kindest/node:v1.31.0` |
| kubectl / helm / docker | v1.36.1 / v3.16.4+g7877b45 / 29.9.3 |
| peak container memory (app namespaces) | n/a |
| peak CPU | n/a (Prometheus range data aged out) |

## Scenarios

| # | scenario | expected | actual | verdict | duration |
|---|---|---|---|---|---|
| 1 | `smoke` | 4 nodes Ready, 3 Qdrant replicas on 3 nodes, PDB maxUnavailable=1, 3 shards x repl=2, ingest/search/answer work, 8 Prometheus targets up, one trace with embed+search+generate | 28 assertions passed (6 spans in trace) | **PASS** | 12.2s |
| 2 | `ingest-load` | 50k docs ingested into 3 collections, <1% failed requests, all collections green | 8 assertions passed (198 docs/s, p95 3117 ms) | **PASS** | 256.9s |
| 3 | `bench-quant` | float32 vs int8 vs binary latency/recall/disk compared, recall@10 int8>=0.85, binary>=0.75 | 3 assertions passed (recall@10 0.890/0.907; db p50 float32 13.8 ms, scalar 14.12 ms, binary 12.38 ms) | **PASS** | 68.4s |
| 4 | `pod-kill` | Raft leader killed under 20 rps: <0.1% client failures, new leader elected, 3 peers again | 8 assertions passed (recovery 18.8s, failure rate 0.00%) | **PASS** | 118.3s |
| 5 | `node-drain` | worker drained under load: <0.1% failures, quorum kept, replica returns after uncordon | 8 assertions passed (drain 5.4s, failure rate 0.00%) | **PASS** | 194.9s |
| 6 | `snapshot-restore` | CSI VolumeSnapshot -> restored PVC -> new collection with identical point count | 10 assertions passed (snapshot 2.6s, restore 6.4s, 2000 points) | **PASS** | 17.0s |

## Phase timings

| phase | seconds | budget | status |
|---|---|---|---|
| cluster | 38.8 | 180s | ok |
| images | 14.4 | 300s | ok |
| storage | 96.1 | 180s | ok |
| qdrant | 36.3 | 240s | ok |
| observability | 112.0 | 300s | ok |
| apps | 6.9 | 180s | ok |
| collections | 4.4 | 60s | ok |
| up-total | 309.0 | - | ok |
| fast-reset | 20.5 | - | ok |
| **cold start (make up)** | **309.0** | 900s | ok |

## Key measurements

| metric | value | unit |
|---|---|---|
| raft peers | 3.00 |  |
| ingest throughput | 197.50 | docs/s |
| ingest p95 | 3116.51 | ms |
| search end-to-end (smoke) | 10.74 | ms |
| pod kill -> 3 peers ready | 18.80 | s |
| client failure rate during pod kill | 0.000% | ratio |
| node drain duration | 5.40 | s |
| node drain -> full capacity | 169.70 | s |
| client failure rate during drain | 0.000% | ratio |
| CSI VolumeSnapshot ready | 2.60 | s |
| restore into new collection | 6.40 | s |
| snapshot -> verified restore (RTO) | 15.30 | s |
| Qdrant cluster RSS (3 pods) | 464.3 MiB | bytes |
| spans in one answer trace | 6.00 |  |

## Quantization benchmark

| collection | quantization | db p50 | db p95 | db p99 | e2e p95 | recall@10 | on-disk |
|---|---|---|---|---|---|---|---|
| `bench_float32` | float32 (baseline) | 13.8 ms | 17.57 ms | 44.62 ms | 85.12 ms | reference | 128.41 MB |
| `bench_scalar` | scalar int8 | 14.12 ms | 19.77 ms | 38.1 ms | 79.33 ms | 0.907 | 128.42 MB |
| `bench_binary` | binary + rescore | 12.38 ms | 19.44 ms | 30.52 ms | 82.06 ms | 0.89 | 139.51 MB |

Full methodology and trade-offs: [docs/BENCHMARKS.md](../docs/BENCHMARKS.md).

## Evidence artefacts

| path | contents |
|---|---|
| `results/logs/scenario-*.log` | full stdout/stderr per scenario run |
| `results/logs/<scenario>/before.txt`, `after.txt` | pods, PDB and events before/after each scenario |
| `results/logs/<scenario>/k6-*.log` | raw k6 output |
| `results/metrics/*.json|jsonl|tsv` | machine-readable measurements, k6 summaries, phase timings |
| `results/charts/*.png` | charts generated from the measurements above |
| `results/dashboards/*.json` | Grafana dashboards shipped to the cluster |
| `results/diagrams/*.svg` | Mermaid architecture diagram |

## Grafana / dashboards

- `qdrant-raft-health`: served
- `rag-embedding-latency`: served
- `rag-query-latency`: served
- `rag-recall-proxy`: served
- `render_endpoint_http`: 200 (placeholder or unavailable, 9095 bytes)

PNG rendering of dashboards is **not** available in this stack: Grafana is installed without the `grafana-image-renderer` plugin (which would add ~1 GB of images), so `/render` answers 200 with a small placeholder. The dashboards themselves are validated end to end (all four are served by Grafana through its API, see `results/dashboards/served.txt`), and the same series are rendered to PNG by matplotlib in `results/charts/`.

## Known limitations of this run

- Single laptop (WSL2 + Docker Desktop): CPU is shared with the host, so latency numbers are relative, not absolute.
- Synthetic corpus of 50k short documents (384-dim MiniLM embeddings), not a real corpus.
- The LLM is a deterministic mock; `generate` latency is simulated (~40 ms) and labelled as such.
- Node-local CSI storage: an evicted replica cannot move to another node (see `node-drain`).
- Prometheus retention is 6h and Grafana has no persistent volume: this is a demo, not a service.

