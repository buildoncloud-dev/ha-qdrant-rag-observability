# Capacity planning notes

These are the numbers behind the sizing decisions, and the arithmetic a reviewer can redo.
All figures come from the run captured in `results/summary.md` unless marked otherwise.

## 1. Vector storage arithmetic

One point: 384 dims, `float32`, payload ≈ 120 B (text + source + doc_id).

| representation | bytes/vector | 50k vectors | 1M vectors | 10M vectors |
|---|---|---|---|---|
| float32 (32 bit/dim) | 1 536 | 76.8 MB | 1.54 GB | 15.4 GB |
| scalar int8 (8 bit/dim) | 384 | 19.2 MB | 384 MB | 3.8 GB |
| binary (1 bit/dim) | 48 | 2.4 MB | 48 MB | 480 MB |
| payload (on disk) | ~120 | 6 MB | 120 MB | 1.2 GB |

Plus HNSW graph overhead ≈ 1.1x the vector size for the full-precision copy, and segment
copies while optimisation runs. Multiply by **replication factor 2** for cluster footprint:
10M float32 vectors on this topology is ~31 GB of raw vectors, i.e. per-node ~10 GB — which
is exactly why the POC runs 3 shards x 2 replicas with on-disk vectors rather than in-RAM.

The measured on-disk sizes in `docs/BENCHMARKS.md` are consistently a bit larger than the
raw arithmetic because Qdrant stores both the original float32 vectors (needed for rescoring
and re-quantisation) and the quantized copy. Plan for **~1.05x float32 + quantized size**,
not "quantized only".

## 2. Memory

Measured on this stack (see `results/summary.md`): the three Qdrant pods together sit around
**0.4-0.6 GB RSS** after ingesting 150k points, because vectors and payloads are mmap'ed from
disk. Rules of thumb that follow:

| component | request | limit | observed | notes |
|---|---|---|---|---|
| Qdrant pod | 300m CPU / 640 Mi | 2 GiB | ~150 MB RSS at 50k pts/collection | RSS grows with segments and `always_ram` vectors |
| embedding pod | 700m CPU / 700 Mi | 1.2 GiB | ~450 MB (onnxruntime + model) | CPU-bound: batch size is the throughput knob |
| rag-api pod | 150m CPU / 256 Mi | 1 GiB | ~90 MB | async I/O only, no model in-process |
| Prometheus | 150m / 448 Mi | 1.2 GiB | ~380 MB with 6h retention | dominates the observability namespace |
| Tempo | 100m / 320 Mi | 1 GiB | ~180 MB at demo volume | local backend |
| Grafana | 50m / 192 Mi | 640 Mi | ~120 MB | |

Total requests ≈ 4.2 vCPU / 4.6 GiB; the stack fits comfortably in 16 GB with headroom for
the kind nodes themselves (~0.5 GB each).

**Where the limit comes from:** Qdrant's `always_ram: false` on both quantized and original
vectors is the single biggest lever. Setting `always_ram: true` on 10M int8 vectors would add
~3.8 GB of resident memory per replica.

## 3. Throughput

Measured on 20 vCPU / 31 GiB (WSL2), 2 embedding replicas, 4 ORT threads each:

| path | observed | bottleneck |
|---|---|---|
| ingest, 64-doc batches, 8 VUs, 3 target collections | see `results/summary.md` (`ingest_docs_per_second`) | Qdrant write path (2 acks x 3 collections), not the embedder |
| search, vector-only, k=10 | see `bench_quant.json` (`db_p95_ms`) | HNSW search + payload read |
| search, end-to-end | `e2e_p95_ms` | embedding call (~5 ms) dominates small corpora |
| answer | +~40 ms | mock LLM latency (by design) |

Scaling rules that hold for this shape of workload:

- **Embedding is horizontally scalable and stateless**: +1 replica ≈ +linear throughput until
  the node CPU is saturated. It is the first thing to scale during ingest backfills.
- **Qdrant write throughput scales with shards, not replicas.** Replicas buy availability and
  read fan-out; `replication_factor: 2` doubles the write cost.
- **Reads scale with replicas**: Qdrant serves from the local copy, so a 3-node cluster with
  repl 2 gives 2 read copies per shard.

## 4. Sizing the cluster for a real corpus

For 10M vectors, 384d, repl 2, int8 quantization, targeting p95 < 100 ms:

1. **Nodes**: 6 x (4 vCPU, 16 GiB, 200 GB SSD) → 2 shards per node pair, ~10 GB vectors/node.
2. **Shards**: 6-12 (≈1-2M vectors/shard is the comfortable band for HNSW on 4 vCPU).
3. **Replicas**: 2. Do not go to 3 without measuring write latency; it is a 50% ingest tax.
4. **Vectors on disk**: yes (`on_disk: true`) once the working set exceeds RAM; expect
   ~10-20% p95 latency increase versus RAM-resident on NVMe, far less on tmpfs.
5. **Separate snapshot PVC** with the same size as the data PV (Qdrant writes full-collection
   tars there before the CSI snapshot captures them).
6. **Prometheus**: 10s scrape, 6h local retention is a demo setting; production would remote-write
   and keep 15-30 days.

## 5. Cost mapping (local -> managed)

| This POC | AWS | GCP | Azure |
|---|---|---|---|
| kind 1 CP + 3 workers | EKS + 3 x m6i.2xlarge | GKE + 3 x e2-standard-8 | AKS + 3 x Standard_D8s_v5 |
| `qdrant-ssd` (hostpath CSI) | gp3 EBS via `ebs.csi.aws.com` | `pd.csi.storage.gke.io` | `disk.csi.azure.com` |
| `VolumeSnapshotClass qdrant-ssd-snap` | EBS snapshot class | PD snapshot class | Azure disk snapshot class |
| Prometheus + Grafana + Tempo | AMP/AMG or self-managed | GMP/Grafana or self-managed | Azure Monitor managed Prometheus |
| k6 Jobs | k6 operator / Distributed k6 | same | same |

The manifests do not change structurally: swap the StorageClass name, the
VolumeSnapshotClass, and the node topology labels.
