#!/usr/bin/env python3
"""Generate the Grafana dashboard JSON (checked in under manifests/grafana/dashboards).

Hand-writing four dashboards means four places to drift; this keeps panel style, units and
datasource references consistent. Run via `make dashboards`.
"""
from __future__ import annotations

import json
import pathlib

OUT = pathlib.Path(__file__).resolve().parent.parent / "manifests" / "grafana" / "dashboards"
PROM = {"type": "prometheus", "uid": "prometheus"}
TEMPO = {"type": "tempo", "uid": "tempo"}
K6_COLLECTIONS = ["bench_float32", "bench_scalar", "bench_binary"]


def target(expr: str, legend: str = "", ref: str = "A", instant: bool = False) -> dict:
    return {
        "datasource": PROM,
        "expr": expr,
        "legendFormat": legend or expr,
        "refId": ref,
        "instant": instant,
        "range": not instant,
    }


def ts(title: str, targets: list[dict], grid: tuple[int, int, int, int], unit: str = "s",
       desc: str = "", thresholds: list | None = None, stacked: bool = False) -> dict:
    x, y, w, h = grid
    panel = {
        "type": "timeseries",
        "title": title,
        "description": desc,
        "datasource": PROM,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "fieldConfig": {
            "defaults": {
                "unit": unit,
                "custom": {"lineWidth": 2, "fillOpacity": 8, "showPoints": "never", "spanNulls": True,
                           "stacking": {"mode": "normal" if stacked else "none", "group": "A"}},
            },
            "overrides": [],
        },
        "options": {
            "legend": {"displayMode": "table", "placement": "bottom", "calcs": ["lastNotNull", "max", "mean"]},
            "tooltip": {"mode": "multi", "sort": "desc"},
        },
        "targets": targets,
    }
    if thresholds:
        panel["fieldConfig"]["defaults"]["thresholds"] = {"mode": "absolute", "steps": thresholds}
    return panel


def stat(title: str, expr: str, grid: tuple[int, int, int, int], unit: str = "short", desc: str = "",
         thresholds: list | None = None) -> dict:
    x, y, w, h = grid
    steps = thresholds or [{"color": "green", "value": None}, {"color": "red", "value": 80}]
    return {
        "type": "stat",
        "title": title,
        "description": desc,
        "datasource": PROM,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "fieldConfig": {"defaults": {"unit": unit, "thresholds": {"mode": "absolute", "steps": steps}}, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"]}, "colorMode": "value", "graphMode": "area",
                    "textMode": "auto"},
        "targets": [target(expr, title, instant=True)],
    }


def text_panel(title: str, markdown: str, grid: tuple[int, int, int, int]) -> dict:
    x, y, w, h = grid
    return {
        "type": "text",
        "title": title,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "options": {"mode": "markdown", "content": markdown},
    }


def dashboard(uid: str, title: str, panels: list[dict], tags: list[str], desc: str = "") -> dict:
    return {
        "uid": uid,
        "title": title,
        "description": desc,
        "tags": ["rag", "qdrant"] + tags,
        "timezone": "browser",
        "editable": True,
        "graphTooltip": 1,
        "refresh": "10s",
        "time": {"from": "now-15m", "to": "now"},
        "timepicker": {},
        "templating": {"list": []},
        "annotations": {"list": []},
        "schemaVersion": 39,
        "version": 1,
        "panels": panels,
    }


def query_latency() -> dict:
    p95 = 'histogram_quantile(0.95, sum by (le, endpoint) (rate(rag_http_request_duration_seconds_bucket{endpoint!~"/healthz|/readyz|/metrics"}[1m])))'
    panels = [
        stat("Search p95 (end-to-end)", 'histogram_quantile(0.95, sum(rate(rag_http_request_duration_seconds_bucket{endpoint="/v1/search"}[5m])) by (le))', (0, 0, 4, 4), "s",
             "embed + search, measured at the API middleware"),
        stat("Requests/s", 'sum(rate(rag_http_request_duration_seconds_count{endpoint!~"/healthz|/readyz|/metrics"}[1m]))', (4, 0, 4, 4), "reqps"),
        stat("5xx ratio", 'sum(rate(rag_http_request_duration_seconds_count{status=~"5.."}[5m])) / clamp_min(sum(rate(rag_http_request_duration_seconds_count[5m])), 1e-9)', (8, 0, 4, 4), "percentunit",
             "must stay 0 during pod kill / node drain"),
        stat("Qdrant retries", "sum(rate(rag_qdrant_retries_total[5m]))", (12, 0, 4, 4), "reqps",
             "client-side retries; a HA cluster should need close to none"),
        ts("Latency by endpoint (p95)", [target(p95, "{{endpoint}}")], (0, 4, 12, 8),
           desc="One line per route; /v1/answer is expected to sit above /v1/search (mock LLM adds ~40ms)."),
        ts("Latency distribution (p50 / p95 / p99)",
           [target('histogram_quantile(0.50, sum(rate(rag_http_request_duration_seconds_bucket[1m])) by (le))', "p50"),
            target('histogram_quantile(0.95, sum(rate(rag_http_request_duration_seconds_bucket[1m])) by (le))', "p95"),
            target('histogram_quantile(0.99, sum(rate(rag_http_request_duration_seconds_bucket[1m])) by (le))', "p99")],
           (12, 4, 12, 8)),
        ts("Where the time goes (avg per phase)",
           [target('sum(rate(rag_qdrant_request_duration_seconds_sum{op="query"}[1m])) / clamp_min(sum(rate(rag_qdrant_request_duration_seconds_count{op="query"}[1m])), 1e-9)', "qdrant.query"),
            target('sum(rate(rag_embed_request_duration_seconds_sum[1m])) / clamp_min(sum(rate(rag_embed_request_duration_seconds_count[1m])), 1e-9)', "embedding call"),
            target('sum(rate(rag_llm_duration_seconds_sum[1m])) / clamp_min(sum(rate(rag_llm_duration_seconds_count[1m])), 1e-9)', "generate (mock llm)")],
           (0, 12, 12, 8), desc="Client-side view: this is the breakdown the trace waterfall shows per request."),
        ts("Hits per search (p50 / p95)",
           [target('histogram_quantile(0.50, sum(rate(rag_search_results_bucket[5m])) by (le, collection))', "p50 {{collection}}"),
            target('histogram_quantile(0.95, sum(rate(rag_search_results_bucket[5m])) by (le, collection))', "p95 {{collection}}")],
           (12, 12, 12, 8), unit="short"),
    ]
    return dashboard("rag-query-latency", "RAG · Query latency", panels, ["latency"])


def recall() -> dict:
    panels = [
        stat("Recall proxy (binary, top-10)", 'max(rag_recall_proxy{collection="bench_binary"})', (0, 0, 6, 4), "percentunit",
             "Online proxy: sampled searches compared against exact float32 top-10"),
        stat("Recall proxy (scalar, top-10)", 'max(rag_recall_proxy{collection="bench_scalar"})', (6, 0, 6, 4), "percentunit"),
        stat("Ingest rate", "sum(rate(rag_ingested_points_total[5m]))", (12, 0, 6, 4), "short",
             "points/s written across all target collections"),
        stat("Points stored", "max(collection_active_replicas_max) or vector(0)", (18, 0, 6, 4), "short"),
        ts("Recall proxy over time",
           [target('rag_recall_proxy{collection=~"bench_scalar|bench_binary"}', "{{collection}}")],
           (0, 4, 12, 9), unit="percentunit",
           desc="Every 20th search re-runs the same query exactly on bench_float32 and measures top-k overlap."),
        ts("Embedded texts/s (ingest pipeline)",
           [target("sum(rate(embed_texts_total[1m]))", "texts/s")], (12, 4, 12, 9), unit="short"),
        ts("Ingest batch size",
           [target('histogram_quantile(0.50, sum(rate(rag_ingest_batch_docs_bucket[5m])) by (le))', "p50 docs"),
            target('histogram_quantile(0.95, sum(rate(rag_ingest_batch_docs_bucket[5m])) by (le))', "p95 docs")],
           (0, 13, 12, 7), unit="short"),
        ts("Points written by collection",
           [target("sum by (collection) (rate(rag_ingested_points_total[1m]))", "{{collection}}")],
           (12, 13, 12, 7), unit="short", stacked=True),
    ]
    return dashboard("rag-recall-proxy", "RAG · Recall proxy & ingestion", panels, ["recall", "ingest"])


def raft_health() -> dict:
    panels = [
        stat("Raft peers", "max(cluster_peers_total)", (0, 0, 4, 4), "short", "must stay 3",
             [{"color": "red", "value": None}, {"color": "green", "value": 3}]),
        stat("Pending operations", "max(cluster_pending_operations_total)", (4, 0, 4, 4), "short", "consensus backlog",
             [{"color": "green", "value": None}, {"color": "orange", "value": 5}, {"color": "red", "value": 20}]),
        stat("Collections", "max(collections_total)", (8, 0, 4, 4)),
        stat("Dead replicas", "max(collection_dead_replicas)", (12, 0, 4, 4), "short",
             "replicas the cluster considers unavailable",
             [{"color": "green", "value": None}, {"color": "red", "value": 1}]),
        stat("Commit index", "max(cluster_commit)", (16, 0, 4, 4), "short"),
        stat("Qdrant pods up", 'sum(up{job="qdrant"})', (20, 0, 4, 4), "short", "scraped targets",
             [{"color": "red", "value": None}, {"color": "green", "value": 3}]),
        ts("Raft peers per pod", [target('cluster_peers_total', "{{pod}}")], (0, 4, 8, 8), unit="short",
           desc="A pod that lost quorum reports 1-2 peers; 3 means the Raft group is complete."),
        ts("Consensus commit rate", [target("rate(cluster_commit[1m])", "{{pod}}")], (8, 4, 8, 8), unit="ops",
           desc="Commit index growth: drops to 0 during leader election, which is the signal a pod kill caused."),
        ts("Pending operations", [target("cluster_pending_operations_total", "{{pod}}")], (16, 4, 8, 8), unit="short"),
        ts("Restarts per Qdrant pod",
           [target('sum by (pod) (increase(kube_pod_container_status_restarts_total{namespace="qdrant"}[15m]))', "{{pod}}")],
           (0, 12, 8, 7), unit="short", desc="kube-state-metrics: visible effect of the pod-kill scenario."),
        ts("Resident memory per pod",
           [target("memory_resident_bytes", "{{pod}}")], (8, 12, 8, 7), unit="bytes",
           desc="Flat RSS while on-disk (mmap) storage is used is the expected shape."),
        ts("Pod ready state",
           [target('kube_pod_status_ready{namespace="qdrant",condition="true"}', "{{pod}}")],
           (16, 12, 8, 7), unit="short"),
    ]
    return dashboard("qdrant-raft-health", "Qdrant · Raft & replica health", panels, ["raft", "ha"])


def embedding() -> dict:
    panels = [
        stat("Embed p95 (service-side)", 'histogram_quantile(0.95, sum(rate(embed_latency_seconds_bucket[5m])) by (le, provider))', (0, 0, 6, 4), "s"),
        stat("Texts/s embedded", "sum(rate(embed_texts_total[1m]))", (6, 0, 6, 4), "short"),
        stat("Ingest p95 (API side)", 'histogram_quantile(0.95, sum(rate(rag_http_request_duration_seconds_bucket{endpoint="/v1/ingest"}[5m])) by (le))', (12, 0, 6, 4), "s"),
        stat("Batches over 128", 'sum(increase(embed_batch_size_bucket{le="256"}[10m])) - sum(increase(embed_batch_size_bucket{le="128"}[10m]))', (18, 0, 6, 4), "short",
             "watch this when raising MAX_BATCH"),
        ts("Embedding latency by provider (p50/p95)",
           [target('histogram_quantile(0.50, sum(rate(embed_latency_seconds_bucket[1m])) by (le, provider))', "p50 {{provider}}"),
            target('histogram_quantile(0.95, sum(rate(embed_latency_seconds_bucket[1m])) by (le, provider))', "p95 {{provider}}")],
           (0, 4, 12, 8), desc="provider=hash means the ONNX model failed to load - a fallback, not the normal path."),
        ts("Client vs service latency",
           [target('histogram_quantile(0.95, sum(rate(rag_embed_request_duration_seconds_bucket[1m])) by (le))', "client p95"),
            target('histogram_quantile(0.95, sum(rate(embed_latency_seconds_bucket[1m])) by (le))', "service p95")],
           (12, 4, 12, 8), desc="The gap is network + queueing: that is what replicas and batching buy you."),
        ts("Batch size distribution",
           [target('histogram_quantile(0.50, sum(rate(embed_batch_size_bucket[1m])) by (le))', "p50"),
            target('histogram_quantile(0.95, sum(rate(embed_batch_size_bucket[1m])) by (le))', "p95")],
           (0, 12, 12, 7), unit="short"),
        ts("Embed requests by status",
           [target("sum by (status) (rate(embed_requests_total[1m]))", "{{status}}")],
           (12, 12, 12, 7), unit="reqps"),
        text_panel("Traces", "embed → search → generate spans live in **Tempo** (`Explore → Tempo → Search`).\n\n"
                             "Service names: `rag-api`, `rag-embed`. Look for span `rag.answer` with children "
                             "`embed`, `qdrant.search` and `generate`.", (0, 19, 24, 5)),
    ]
    return dashboard("rag-embedding-latency", "RAG · Embedding latency", panels, ["embedding"])


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    for dash in (query_latency(), recall(), raft_health(), embedding()):
        path = OUT / f"{dash['uid']}.json"
        path.write_text(json.dumps(dash, indent=2) + "\n", encoding="utf-8")
        print(f"wrote {path.relative_to(OUT.parent.parent.parent)}")


if __name__ == "__main__":
    main()
