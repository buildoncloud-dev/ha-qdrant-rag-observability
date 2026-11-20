# Blog outline: "I stopped trusting my HA demo until the numbers came from the data"

Target: platform/SRE engineering blog, ~1800 words. Every number references
`results/summary.md` (generated), never a hand-typed value.

## Working title options

1. **Highly available vectors: what actually breaks when you kill the leader**
2. **The quantization benchmark that contradicted my expectation** (disk does not shrink)
3. **Six scenarios, one evidence file: running a RAG platform like a production service**

## Hook (150 words)

- The claim: "3-node vector DB, HA RAG pipeline, survives a node drain."
- The problem with that claim in every demo repo: the only proof is a screenshot.
- Rewrite the claim as a falsifiable statement: *"3001 requests at 20 rps across a node drain,
  zero client-side failures, quorum retained, replica back in N seconds — measured by the load
  generator, not by `kubectl get pods`."*
- Thesis: the difference between a demo and an engineering artefact is that the artefact can
  fail, and shows you where.

## Section 1 — The topology is a set of constraints, not a diagram (300 words)

- 1 control plane + 3 workers because required podAntiAffinity + 3 replicas needs 3 nodes.
- 3 Raft voters, 3 shards, replication factor 2: quorum 2/3, each shard on 2 nodes, writes need
  2 acks. Draw the write path.
- Why `preferredDuringScheduling` anti-affinity quietly invalidates the whole claim.
- Reference: `docs/adr/0001-qdrant-raft-topology.md`.

## Section 2 — Storage lies to you on a laptop (350 words)

- kind has no CSI; you need one to make `VolumeSnapshot` real.
- The distributed hostpath driver (per-node DaemonSet) vs the single-node one: node-local volumes
  are the reason a drain does not reschedule a replica.
- Three bugs that cost an afternoon, each with the symptom a reader will recognise:
  1. missing `CSIDriver` → `FailedAttachVolume: timed out waiting for external-attacher`;
  2. `storageCapacity: true` without `--enable-capacity` → "did not have enough free storage";
  3. node-deployment snapshotter needs `--enable-distributed-snapshotting`, `nodes` RBAC and PV/PVC
     read — otherwise `VolumeSnapshot` stays `readyToUse: false` with no error anywhere.
- Reference: ADR-0003.

## Section 3 — The trace is the product (250 words)

- One request = 6 spans across 2 services: `rag.answer → rag.search → embed → embed.batch →
  qdrant.search → generate`.
- W3C `traceparent` propagated by hand; without it you get two traces and no attribution.
- Why the phase split (not auto-instrumentation) is what makes the dashboard "where the time
  goes" line up with the waterfall.
- Assert it: `scripts/trace_check.py` fails the suite if the shape changes.
- Reference: ADR-0004.

## Section 4 — Benchmarks that are allowed to embarrass you (350 words)

- Setup: identical vectors in three collections, exact float32 as ground truth, one k6 run per
  collection, binary always with rescoring.
- The expectation: binary is 32x smaller on disk.
- The measurement: binary is *larger* on disk, because Qdrant keeps the originals for rescoring.
  Quantization is a compute/RAM win, not a disk win.
- The second surprise: at 50k vectors the end-to-end p95 is dominated by the embedding call, not
  the distance computation — so an "optimise the vector DB" project can be optimising the wrong
  5 milliseconds.
- Reference: `docs/BENCHMARKS.md`.

## Section 5 — Fault injection needs a client-side verdict (300 words)

- Pod kill: leader removed with SIGKILL, new leader elected, 0 failures, 0 retries.
- Node drain: first attempt had 7 failures out of 3001 (0.23%). Not a cluster problem — a
  missing `preStop` (endpoint removal race) and a 2x10s retry budget exceeding the client timeout.
  Fixed both; second run: 0 failures. *Tell this failure story — it is the most credible part.*
- Snapshot restore: 2000/2000 points into a new collection; snapshot granularity follows shard
  placement, so a multi-shard collection snapshot from one node is ~2/3 of the data.

## Section 6 — Evidence, not screenshots (250 words)

- Every scenario writes `measurements.jsonl`, k6 summaries, before/after cluster state, and a
  verdict with assertion counts.
- `make report` derives summary.md, summary.json, charts and the benchmark table from those
  files; numbers in the README are links, not copies.
- Phase budgets: cold start, per-scenario, and "over budget" flags.
- Reference: ADR-0005.

## Section 7 — What I would do differently on a real cluster (200 words)

- Network-attached CSI (EBS/PD/Disk) removes the node-local drain caveat.
- Prometheus remote-write + 15-30 day retention; Tempo on object storage.
- Qdrant API key in a Secret; network policies; Grafana behind SSO.
- Per-shard snapshot orchestration or Qdrant Cloud backups.

## Close (100 words)

- The measurable version of "it's highly available".
- Link to repo, `make up`, `make demo`, `results/summary.md`.

## Reusable snippets / pull quotes

- "Replication is not a backup: it propagates the delete."
- "If your HA proof is a screenshot of `kubectl get pods`, you have a proof of scheduling."
- "Quantization bought me latency and RAM. The disk bill did not move."
- "The failure I left in the post: 7 requests out of 3001. That is where the engineering is."
