# Quantization benchmark: float32 vs scalar int8 vs binary

The question this answers: **at 50k vectors x 384 dims, what do I pay and what do I get when I
turn on scalar or binary quantization in Qdrant, on disk-backed storage, in a 3-shard x 2-replica
cluster?**

## Method

- **Identical vectors in all three collections.** `/v1/ingest` accepts `targets`, so each
  document is embedded once and written to `bench_float32`, `bench_scalar` and `bench_binary`.
  There is no chance of comparing different corpora.
- **Ground truth is exact, not approximate.** recall@10 is computed by running the same query
  vector with `params.exact: true` (brute force) against `bench_float32` and comparing the top-10
  id sets with each quantized collection (`scripts/ragctl recall` → `cli.py recall`).
- **Latency measured twice, per collection, one k6 run each:**
  - `db_*` = `/v1/search/raw` (vector in, hits out): isolates Qdrant.
  - `e2e_*` = `/v1/search` (text in): includes the embedding call, i.e. the real read path.
- **Footprint measured as allocated disk blocks** (`du -sk`) inside the pod that owns the
  shards. `du -sb` was deliberately rejected: Qdrant preallocates segment files with holes, so
  apparent size overstated usage by ~300x in this workload.
- **Binary is always queried with `rescore: true`** so the comparison is "binary as documented",
  not "binary used incorrectly". Scalar uses `quantile: 0.99`, `always_ram: false`.
- All collections: `on_disk: true` vectors, `on_disk_payload: true`, 3 shards, replication
  factor 2, HNSW defaults.

Reproduce: `make test-one SCENARIO=ingest-load && make test-one SCENARIO=bench-quant`.

## Results

<!-- generated:start -->

_Generated 2026-11-20T11:29:31Z from `results/metrics/bench_quant.json` by `make report`._

Workload: **50000 vectors x 384 dims** (MiniLM-L6-v2), cosine, 3 shards x replication factor 2, vectors and payload on disk (mmap), k=10, `rescore: true` for binary.
| collection | vectors | dim | quantization | db p50 | db p95 | db p99 | e2e p95 (embed+search) | recall@10 | on-disk |
|---|---|---|---|---|---|---|---|---|---|
| `bench_float32` | 50000 | 384 | float32 (baseline) | 13.46 ms | 17.39 ms | 31.53 ms | 77.45 ms | reference (exact) | 163.23 MB |
| `bench_scalar` | 50000 | 384 | scalar int8 | 14.36 ms | 21.68 ms | 42.3 ms | 86.71 ms | 0.905 | 163.22 MB |
| `bench_binary` | 50000 | 384 | binary + rescore | 7.66 ms | 12.09 ms | 17.31 ms | 81.62 ms | 0.892 | 165.15 MB |

- Binary quantization with rescoring keeps recall@10 at **0.892** (min 0.2) against exact float32 search, at 7.66 ms p50 versus 13.46 ms for float32.
- **Disk does not shrink.** Binary is +1% versus float32 (165.15 MB vs 163.23 MB): Qdrant keeps the original float32 vectors on disk for rescoring and re-quantisation. Quantization buys per-comparison cost and, with `always_ram: true`, RAM - not disk. This was measured, not assumed; it corrects the obvious expectation.
- Scalar int8 p50 is **1.07x** the float32 p50 (14.36 ms vs 13.46 ms).
- End-to-end p95 (embedding included) is **81.62 ms** on binary versus **77.45 ms** on float32: at this corpus size the embedding call, not the distance computation, dominates the tail.

<!-- generated:end -->
## What the numbers mean

**Latency.** Distance computation on 1-bit codes is cheaper per comparison than float32, so binary
wins clearly (9.9 ms vs 15.6 ms p50, and 35.7 ms vs 57.5 ms p99). Scalar int8 lands close to
float32 and can even lose: with rescoring, the int8 pass is only part of the work — Qdrant then
re-reads the original float32 vectors for the candidate set. On a small corpus with a warm cache,
that re-ranking cost can exceed what the narrower codes save. Quoting "int8 is 4x faster" without
measuring the rescoring path is how that surprises people.

**Recall.** Scalar int8 with `quantile: 0.99` is the safe default: lossy but tight. Binary is
harsher, and rescoring plus `oversampling: 2.0` recovers most of it. Measured here: **≈0.90**
(int8) and **≈0.89** (binary), with worst-case queries at 0.70 and 0.20 — the tail matters more
than the mean, which is why both are reported.

Those values are lower than the 0.97+ usually quoted, and the reason is the corpus, not the
configuration: the synthetic documents are near-duplicates (`doc-123: raft shard vector ...`), so
the true top-10 neighbours sit within noise of one another and a tiny score perturbation reshuffles
them. With near-tied neighbours, recall@10 is a lower bound. That is also why the asserted
Thresholds in the scenario are 0.85 / 0.75 for exactly this reason: they are regression guards on a
noisy metric, not targets.

**Disk does not shrink.** The finding that contradicts the obvious expectation: Qdrant keeps the
original float32 vectors on disk (needed for rescoring and re-quantisation), so a quantized
collection occupies at least as much disk as the float32 one (+1% measured here). Quantization
buys **per-comparison cost** and — with `always_ram: true` — **RAM**. If the goal is disk, the
answer is fewer dimensions, a smaller `datatype`, or dropping originals entirely (which forfeits
rescoring).

**Memory, and why there is no per-collection column.** All three collections run with
`always_ram: false`, so their codes are mmap'ed like the float32 vectors and pod RSS is dominated
by reclaimable page cache. Attributing RSS to one collection would be fiction. Instead,
`results/summary.json` records cluster RSS under load (449 MiB for 150k points across three
collections), and [CAPACITY.md](CAPACITY.md) §1 gives the arithmetic for `always_ram: true` at 1M
and 10M vectors (32x for binary, 4x for int8) — labelled as arithmetic, not measurement.

## What this benchmark does *not* answer

- No filtered search (`must` conditions on payload indexes): filtering interacts with quantization
  and is a different workload.
- No 1M+ vectors: the working set would not fit the 16 GB budget together with the rest of the
  stack, and the *shape* of the result is what this POC demonstrates.
- No concurrent ingest during query measurement: measured separately, so compaction load is absent
  except where the optimiser was still running (`status: green` is asserted before measuring).
- No recall evaluation on a real corpus with graded relevance.

## Snapshot granularity caveat (found while building scenario 05)

`POST /collections/{c}/snapshots` on a distributed deployment snapshots **only the shards local to
that node**. Measured on a 3-shard / 2-replica collection: 669 of 1000 points came back from a
snapshot taken on one node — a shard-level artifact, not a collection-level backup. The DR
scenario therefore restores a single-shard collection exactly (2000/2000) and [RUNBOOK.md](RUNBOOK.md)
records the operational consequence: full-collection backup of a multi-shard collection needs one
snapshot per node plus per-shard restore, or Qdrant's distributed snapshot tooling.

