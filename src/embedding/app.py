"""CPU embedding service: ONNX MiniLM-L6-v2 (384d) behind a tiny HTTP API.

Why a separate service: the embedding step is the most expensive part of a RAG
request on CPU, so it gets its own deployment, its own HPA-able replica count and
its own span/metric so the trace shows where time went.

Fallback: if the ONNX artifacts are missing from the image, the service starts with
a deterministic hash embedder so the platform still comes up (provider=hash is
reported by /healthz and tagged on every metric).
"""
from __future__ import annotations

import hashlib
import os
import time
from typing import Any, Dict, List

import numpy as np
from fastapi import FastAPI, Header, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from otel import init_tracing, traced_span

MODEL_DIR = os.getenv("MODEL_DIR", "/models")
MODEL_ID = os.getenv("MODEL_ID", "sentence-transformers/all-MiniLM-L6-v2")
MODEL_REVISION = os.getenv("MODEL_REVISION", "unknown")
DIM = int(os.getenv("EMBED_DIM", "384"))
MAX_BATCH = int(os.getenv("MAX_BATCH", "256"))
ORT_THREADS = int(os.getenv("ORT_INTRA_THREADS", "4"))

REQUESTS = Counter("embed_requests_total", "embed requests", ["status"])
TEXTS = Counter("embed_texts_total", "texts embedded")
LATENCY = Histogram(
    "embed_latency_seconds",
    "embedding latency for one HTTP request",
    ["provider"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2, 5),
)
BATCH_SIZE = Histogram(
    "embed_batch_size",
    "texts per embed request",
    buckets=(1, 4, 8, 16, 32, 64, 128, 256),
)

app = FastAPI(title="rag-embed", version="0.1.0")
tracer = init_tracing("rag-embed")


class OnnxEmbedder:
    provider = "onnx"

    def __init__(self) -> None:
        import onnxruntime as ort
        from tokenizers import Tokenizer

        self.tokenizer = Tokenizer.from_file(os.path.join(MODEL_DIR, "tokenizer.json"))
        self.tokenizer.enable_truncation(max_length=256)
        self.tokenizer.enable_padding(length=None)
        so = ort.SessionOptions()
        so.intra_op_num_threads = ORT_THREADS
        so.inter_op_num_threads = 1
        so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
        self.session = ort.InferenceSession(
            os.path.join(MODEL_DIR, "model.onnx"), sess_options=so, providers=["CPUExecutionProvider"]
        )
        self.input_names = {i.name for i in self.session.get_inputs()}
        self.dim = DIM

    def encode(self, texts: List[str]) -> np.ndarray:
        enc = self.tokenizer.encode_batch(texts)
        ids = np.array([e.ids for e in enc], dtype=np.int64)
        mask = np.array([e.attention_mask for e in enc], dtype=np.int64)
        feeds: Dict[str, Any] = {}
        if "input_ids" in self.input_names:
            feeds["input_ids"] = ids
            feeds["attention_mask"] = mask
            if "token_type_ids" in self.input_names:
                feeds["token_type_ids"] = np.zeros_like(ids)
        else:  # some exports name the inputs differently
            names = [i.name for i in self.session.get_inputs()]
            feeds[names[0]] = ids
            if len(names) > 1:
                feeds[names[1]] = mask
        token_embeddings = self.session.run(None, feeds)[0]  # (batch, seq, dim)
        m = mask[..., None].astype(np.float32)
        pooled = (token_embeddings * m).sum(axis=1) / np.clip(m.sum(axis=1), 1e-9, None)
        norms = np.linalg.norm(pooled, axis=1, keepdims=True)
        return (pooled / np.clip(norms, 1e-12, None)).astype(np.float32)


class HashEmbedder:
    """Deterministic fallback: hashed bag-of-words projected into DIM dims."""

    provider = "hash"
    dim = DIM

    def encode(self, texts: List[str]) -> np.ndarray:
        out = np.zeros((len(texts), self.dim), dtype=np.float32)
        for row, text in enumerate(texts):
            tokens = text.lower().split()
            for tok in tokens:
                h = int.from_bytes(hashlib.blake2b(tok.encode(), digest_size=8).digest(), "little")
                out[row, h % self.dim] += 1.0
                out[row, (h >> 13) % self.dim] += 0.5
        norms = np.linalg.norm(out, axis=1, keepdims=True)
        return out / np.clip(norms, 1e-12, None)


def load_embedder():
    if os.path.exists(os.path.join(MODEL_DIR, "model.onnx")) and os.path.exists(
        os.path.join(MODEL_DIR, "tokenizer.json")
    ):
        try:
            model = OnnxEmbedder()
            print(f"loaded onnx model {MODEL_ID}@{MODEL_REVISION[:8]} dim={model.dim}", flush=True)
            return model
        except Exception as exc:  # pragma: no cover - defensive
            print(f"onnx load failed ({exc}); falling back to hash embedder", flush=True)
    return HashEmbedder()


embedder = load_embedder()


@app.get("/healthz")
def healthz() -> Dict[str, Any]:
    return {
        "status": "ok",
        "provider": embedder.provider,
        "model": MODEL_ID,
        "revision": MODEL_REVISION,
        "dim": embedder.dim,
        "max_batch": MAX_BATCH,
    }


@app.get("/readyz")
def readyz() -> Dict[str, Any]:
    return {"status": "ready", "provider": embedder.provider}


@app.get("/metrics")
def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.post("/embed")
def embed(payload: Dict[str, Any], traceparent: str | None = Header(default=None)) -> JSONResponse:
    texts = payload.get("texts") or []
    if not isinstance(texts, list) or not texts:
        REQUESTS.labels(status="bad_request").inc()
        return JSONResponse({"error": "texts must be a non-empty list"}, status_code=400)
    if len(texts) > MAX_BATCH:
        REQUESTS.labels(status="bad_request").inc()
        return JSONResponse({"error": f"batch too large (>{MAX_BATCH})"}, status_code=413)

    with traced_span(tracer, "embed.batch", {"embed.texts": len(texts), "embed.provider": embedder.provider},
                     parent_header=traceparent) as span:
        start = time.perf_counter()
        vectors = embedder.encode(texts)
        elapsed = time.perf_counter() - start
        span.set_attribute("embed.dim", int(vectors.shape[1]))
        span.set_attribute("embed.ms", round(elapsed * 1000, 2))

    LATENCY.labels(provider=embedder.provider).observe(elapsed)
    BATCH_SIZE.observe(len(texts))
    TEXTS.inc(len(texts))
    REQUESTS.labels(status="ok").inc()
    return JSONResponse(
        {
            "vectors": vectors.tolist(),
            "dim": int(vectors.shape[1]),
            "model": MODEL_ID,
            "provider": embedder.provider,
            "ms": round(elapsed * 1000, 3),
        }
    )
