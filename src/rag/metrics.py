"""Prometheus metrics for the RAG API (scraped by Prometheus, not pushed)."""
from prometheus_client import Counter, Gauge, Histogram

LAT_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.35, 0.5, 0.75, 1, 2, 5)

REQUEST_LATENCY = Histogram(
    "rag_http_request_duration_seconds", "RAG API request latency", ["endpoint", "status"], buckets=LAT_BUCKETS
)
EMBED_LATENCY = Histogram(
    "rag_embed_request_duration_seconds", "client-side latency of the embedding service call", ["phase"], buckets=LAT_BUCKETS
)
QDRANT_LATENCY = Histogram(
    "rag_qdrant_request_duration_seconds", "client-side latency of Qdrant REST calls", ["op"], buckets=LAT_BUCKETS
)
LLM_LATENCY = Histogram("rag_llm_duration_seconds", "mock LLM generate latency", ["model"], buckets=LAT_BUCKETS)
SEARCH_RESULTS = Histogram(
    "rag_search_results", "number of hits returned per search", ["collection"], buckets=(0, 1, 3, 5, 10, 20, 50)
)
INGESTED = Counter("rag_ingested_points_total", "points written to Qdrant", ["collection"])
INGEST_BATCH = Histogram("rag_ingest_batch_docs", "docs per ingest request", buckets=(1, 8, 16, 32, 64, 128, 256))
ERRORS = Counter("rag_errors_total", "application errors", ["endpoint", "kind"])
QDRANT_RETRIES = Counter("rag_qdrant_retries_total", "retried Qdrant calls", ["op"])
RECALL_PROXY = Gauge(
    "rag_recall_proxy", "online recall proxy: approx top-k overlap with exact float32 top-k", ["collection", "k"]
)
