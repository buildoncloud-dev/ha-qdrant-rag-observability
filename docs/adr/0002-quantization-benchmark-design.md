# ADR-0002: Benchmark quantization with three collections and exact float32 as ground truth

- **Status**: accepted
- **Date**: 2026-11-20

## Context

The brief asks for "float32 vs scalar vs binary quantization: recall, latency, memory".
Doing that credibly needs three things that are easy to get wrong:

1. **Same data, same query set.** If the collections hold different vectors, differences in
   recall are meaningless.
2. **A ground truth that is not itself approximate.** Comparing HNSW+scalar against
   HNSW+float32 measures two approximations against each other.
3. **A footprint number that is not a guess.** RSS of the whole pod mixes in caches and
   allocator behaviour.

## Decision

- Three collections created from the same ingest stream (`/v1/ingest` with `targets`), so the
  embedding is computed once per document and written to all three: identical vectors.
- `bench_float32` is the reference. Recall@10 is computed by running the query with
  `params.exact: true` on it (brute force, no HNSW) and comparing id sets with the
  approximate results of `bench_scalar` / `bench_binary`.
- Latency is measured twice: `/v1/search/raw` (Qdrant only, k6, tagged per collection) and
  `/v1/search` (embed + search) so the table shows both the database and the end-to-end cost.
- Footprint is measured as bytes on disk per collection (`du -sb` in the pod that owns the
  shards) plus cluster RSS from Prometheus. On-disk size is exactly what quantization shrinks;
  RSS is reported as context, not as the headline.
- Binary quantization is always queried with `rescore: true`, otherwise the comparison would
  be "binary as implemented badly" rather than "binary as documented".

## Consequences

- The benchmark answers a specific question ("what does quantization cost in recall and
  bytes at 50k x 384d") and refuses to answer others (no 1M-vector, no multi-tenant filter
  workload). That boundary is in `docs/BENCHMARKS.md`.
- 50k x 384 float32 is ~77 MB raw; the whole three-collection benchmark fits in ~300 MB of
  disk. Small on purpose: the shape of the result, not the absolute numbers, is the artifact.
- Recall is measured on synthetic text, whose nearest neighbours are less structured than
  real documents. Real corpora typically show *higher* recall for the same quantization.

## Alternatives considered

| Alternative | Why not |
|---|---|
| One collection, switch quantization config between runs | Qdrant requires recreating the collection anyway; three collections is simpler and lets one query set hit all three |
| Qdrant's own recall estimate / `optimizer` stats | not comparable across modes, and not a ground truth |
| `qdrant-client` SDK | hides the exact query params (`exact`, `rescore`, `oversampling`) that this benchmark is about |
| RSS per collection | not attributable; on-disk bytes are |
