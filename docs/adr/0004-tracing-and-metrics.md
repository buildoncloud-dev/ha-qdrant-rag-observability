# ADR-0004: Hand-written OTel spans to Tempo, metrics scraped (not pushed)

- **Status**: accepted
- **Date**: 2026-11-20

## Context

Two signals must line up for the dashboards and the trace assertions to be meaningful:

- a trace whose span tree is `rag.answer → rag.search → embed → qdrant.search → generate`,
  spanning **two services** (rag-api and the embedding service);
- metrics that can be sliced per endpoint and per collection without a metrics pipeline
  becoming another component to operate.

Options for tracing: Jaeger vs Tempo; auto-instrumentation (`opentelemetry-instrument`) vs
manual spans. Options for metrics: OTLP push into a collector with a Prometheus exporter, vs
the classic `/metrics` scrape.

## Decision

- **Tempo** (single binary, `grafana/tempo:2.6.1`, local filesystem backend, 6h retention).
  Grafana already ships a Tempo datasource; Jaeger would add a second UI and a second storage
  configuration for the same information.
- **Manual spans**, no auto-instrumentation. Span names and attributes are domain terms
  (`db.collection`, `search.hits`, `search.embed_ms`, `llm.model`), which is what makes the
  trace readable and assertable. Auto-instrumentation would produce `POST /v1/answer` and
  `HTTP POST` and none of the phase split.
- **W3C `traceparent` propagated explicitly** on the rag-api → embedding call, so the
  embedding service's `embed.batch` span lands inside the caller's trace instead of starting
  a new one. This is the single most useful detail in the whole trace.
- **Metrics are scraped** from `/metrics` (prometheus_client in Python), not pushed over OTLP.
  Scraping survives pod restarts without duplicate counters and needs no collector pipeline.
- The collector (`otel-collector-contrib:0.115.1`) only does OTLP → Tempo, with batching and
  a memory limiter. It is the seam where sampling or a real backend would be added.

## Consequences

- One trace contains 6 spans across 2 services (asserted by `scripts/trace_check.py`), and the
  chart "Where the time goes" lines up with the trace waterfall because both come from the
  same phase boundaries.
- Manual spans mean new endpoints need explicit instrumentation. Accepted: the API has five
  routes, and the trace shape is a deliberate product decision here.
- Tempo with a local backend and 6h retention is a demo configuration; production would use
  object storage (S3/GCS) and a distributor/querier split.
- Metrics endpoints are annotated-free: Prometheus discovers pods by label, so no
  ServiceMonitor CRDs and no Prometheus operator are required.

## Alternatives considered

| Alternative | Why not |
|---|---|
| Jaeger all-in-one | second UI, no native Grafana datasource, same information |
| `opentelemetry-instrument` auto-instrumentation | generic span names, no phase breakdown, more moving parts in the image |
| OTLP metrics into the collector | duplicates the scrape path, loses `up{job}` semantics that the HA dashboards rely on |
| Datadog/Honeycomb SaaS | the POC is explicitly local and offline-capable |
