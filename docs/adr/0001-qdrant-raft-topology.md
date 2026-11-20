# ADR-0001: 3-node Qdrant Raft cluster with 3 shards x replication factor 2

- **Status**: accepted
- **Date**: 2026-11-20
- **Deciders**: platform/SRE (POC)

## Context

The POC has to demonstrate a *highly available* vector database on a single 16 GB laptop,
including "kill a pod, drain a node, keep serving". Qdrant's distributed mode is Raft for
metadata plus per-shard replication for data. Both knobs interact: with too few voters the
cluster loses quorum during a drain; with replication factor 3 every write pays 3 acks.

Constraints:
- 4 kind nodes (1 control plane + 3 workers), 16 GB RAM budget for the whole stack.
- Required podAntiAffinity (a "HA" claim with co-located replicas is meaningless).
- Benchmark must still finish quickly: writes cannot be needlessly amplified.

## Decision

- Run the official Helm chart (`qdrant/qdrant` 1.20.2, app v1.20.2) with `replicaCount: 3`
  in Raft mode (`cluster.enabled: true`, p2p port 6335). Pod 0 is the initial peer; pods 1-2
  join with `--bootstrap`.
- `requiredDuringSchedulingIgnoredDuringExecution` podAntiAffinity on
  `kubernetes.io/hostname` — 3 replicas on 3 distinct nodes, asserted by `smoke`.
- `podDisruptionBudget.maxUnavailable: 1` so a drain evicts one peer at a time.
- Collections: `shard_number: 3`, `replication_factor: 2`, `write_consistency_factor: 2`.
- 3 voters tolerate exactly one node loss (quorum 2/3). This is deliberate: 5 voters would
  not fit the memory budget and would not change the test outcome.

## Consequences

- A single node failure keeps quorum and keeps serving reads *and* writes: 3 shards, each
  present on 2 of 3 nodes, and 2 live replicas satisfy `write_consistency_factor: 2`.
- A two-node loss stops writes. That is the correct trade-off at this size and is documented
  in [CAPACITY.md](../CAPACITY.md) rather than papered over.
- Write amplification is 2x per collection. Ingest of 50k docs into 3 collections therefore
  pays 6x on the write path; measured throughput reflects that (see `results/summary.md`).
- Memory: 3 Qdrant pods with a 2 GiB limit each; observed RSS is far below it because vectors
  and payloads live on disk (mmap), which is the point of the quantization benchmark.

## Alternatives considered

| Alternative | Why not |
|---|---|
| Single Qdrant node | cannot demonstrate pod kill / node drain; no Raft to observe |
| Qdrant Kubernetes operator | adds CRDs and a controller to debug; the chart already encodes the Raft bootstrap |
| 5 voters, replication factor 3 | +2 pods and 3x write amplification for no additional demonstrated property |
| `preferredDuringScheduling` anti-affinity | silently allows co-location, which invalidates the HA claim |
