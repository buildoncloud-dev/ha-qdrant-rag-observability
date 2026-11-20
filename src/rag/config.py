"""Runtime configuration - everything comes from env vars set by manifests/app/*.yaml."""
from __future__ import annotations

import os


def _int(name: str, default: int) -> int:
    try:
        return int(os.getenv(name, str(default)))
    except ValueError:
        return default


QDRANT_URL = os.getenv("QDRANT_URL", "http://qdrant.qdrant.svc.cluster.local:6333").rstrip("/")
QDRANT_API_KEY = os.getenv("QDRANT_API_KEY", "")
EMBEDDING_URL = os.getenv("EMBEDDING_URL", "http://embedding.rag.svc.cluster.local:8080").rstrip("/")
OTEL_ENDPOINT = os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector.observability.svc.cluster.local:4318")

TOP_K = _int("TOP_K", 5)
HTTP_TIMEOUT_S = float(os.getenv("HTTP_TIMEOUT_S", "10"))
QDRANT_RETRIES = _int("QDRANT_RETRIES", 2)
EMBED_BATCH = _int("EMBED_BATCH", 64)

# Online recall proxy: for a sample of searches against an approximate collection we also
# run an exact search on the float32 reference collection and compare top-k id overlap.
RECALL_REF_COLLECTION = os.getenv("RECALL_PROXY_REF", "bench_float32")
RECALL_SAMPLE_EVERY = _int("RECALL_PROXY_SAMPLE_EVERY", 20)

# Mock LLM: deterministic, latency simulated so the generate span is visible in traces.
LLM_LATENCY_MS = _int("LLM_LATENCY_MS", 40)
LLM_MODEL = os.getenv("LLM_MODEL", "mock-llm-v1")

ENVIRONMENT = os.getenv("ENVIRONMENT", "poc-local")
APP_VERSION = os.getenv("APP_VERSION", "0.1.0")
