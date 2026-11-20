"""RAG API: ingest, search, answer - instrumented with OTel traces and Prometheus metrics."""
from __future__ import annotations

import time
from typing import Any, Dict, List, Optional

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest

import config
import llm
from embed import Embedder
from metrics import (
    ERRORS,
    INGESTED,
    INGEST_BATCH,
    QDRANT_LATENCY,
    RECALL_PROXY,
    REQUEST_LATENCY,
    SEARCH_RESULTS,
)
from otel import init_tracing
from qdrant import Qdrant, QdrantError

app = FastAPI(title="rag-api", version=config.APP_VERSION, docs_url="/docs")
qdrant = Qdrant(config.QDRANT_URL, config.QDRANT_API_KEY, config.HTTP_TIMEOUT_S, config.QDRANT_RETRIES)
embedder = Embedder(config.EMBEDDING_URL, config.EMBED_BATCH, config.HTTP_TIMEOUT_S)
tracer = init_tracing("rag-api")

_search_seq = 0


def _endpoint_name(request: Request) -> str:
    route = request.scope.get("route")
    return getattr(route, "path", request.url.path)


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        if request.url.path not in ("/metrics", "/healthz", "/readyz"):
            REQUEST_LATENCY.labels(endpoint=_endpoint_name(request), status=str(status)).observe(
                time.perf_counter() - start
            )


@app.get("/healthz")
def healthz() -> Dict[str, Any]:
    return {"status": "ok", "version": config.APP_VERSION}


@app.get("/readyz")
async def readyz() -> Response:
    try:
        info = await qdrant.cluster_info()
        body = {"status": "ready", "qdrant": info.get("result", {})}
        return JSONResponse(body)
    except Exception as exc:  # noqa: BLE001 - readiness must never raise
        return JSONResponse({"status": "not-ready", "error": str(exc)}, status_code=503)


@app.get("/metrics")
def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


# ---------------------------------------------------------------------------- collections
@app.post("/v1/collections")
async def create_collection(payload: Dict[str, Any]) -> JSONResponse:
    name = payload["name"]
    quantization = None
    qtype = (payload.get("quantization") or {}).get("type", "none")
    if qtype == "scalar":
        quantization = {"scalar": {"type": "int8", "quantile": 0.99, "always_ram": False}}
    elif qtype == "binary":
        quantization = {"binary": {"always_ram": False}}
    try:
        res = await qdrant.create_collection(
            name,
            int(payload.get("dim", 384)),
            shards=int(payload.get("shards", 3)),
            replicas=int(payload.get("replicas", 2)),
            on_disk=bool(payload.get("on_disk", True)),
            quantization=quantization,
        )
    except QdrantError as exc:
        ERRORS.labels(endpoint="create_collection", kind=str(exc.status)).inc()
        return JSONResponse({"error": str(exc)}, status_code=exc.status)
    return JSONResponse({"result": res.get("result"), "quantization": qtype})


@app.get("/v1/collections/{name}")
async def collection_info(name: str) -> JSONResponse:
    try:
        info = await qdrant.collection_info(name)
    except QdrantError as exc:
        return JSONResponse({"error": str(exc)}, status_code=exc.status)
    result = info.get("result", {})
    return JSONResponse(
        {
            "name": name,
            "points_count": result.get("points_count"),
            "vectors_count": result.get("vectors_count"),
            "status": result.get("status"),
            "config": result.get("config", {}),
        }
    )


@app.get("/v1/collections")
async def list_collections() -> JSONResponse:
    return JSONResponse({"collections": await qdrant.list_collections()})


# ---------------------------------------------------------------------------- ingest
@app.post("/v1/ingest")
async def ingest(payload: Dict[str, Any]) -> JSONResponse:
    docs: List[Dict[str, Any]] = payload.get("docs") or []
    targets: List[str] = payload.get("targets") or ([payload["collection"]] if payload.get("collection") else [])
    if not docs or not targets:
        return JSONResponse({"error": "docs and collection/targets are required"}, status_code=400)

    with tracer.start_as_current_span("rag.ingest") as span:
        span.set_attribute("ingest.docs", len(docs))
        span.set_attribute("ingest.targets", ",".join(targets))
        started = time.perf_counter()
        texts = [d["text"] for d in docs]
        vectors = await embedder.embed(texts)
        span.set_attribute("ingest.embed_ms", round((time.perf_counter() - started) * 1000, 2))

        written = 0
        for target in targets:
            points = [
                {
                    "id": int(d.get("id", idx)),
                    "vector": vectors[idx],
                    "payload": {
                        "text": d["text"],
                        "source": d.get("source", "synthetic"),
                        "lang": d.get("lang", "en"),
                        "doc_id": int(d.get("id", idx)),
                    },
                }
                for idx, d in enumerate(docs)
            ]
            with tracer.start_as_current_span("qdrant.upsert") as upsert_span:
                upsert_span.set_attribute("db.collection", target)
                upsert_span.set_attribute("db.points", len(points))
                await qdrant.upsert(target, points, wait=False)
            INGESTED.labels(collection=target).inc(len(points))
            written += len(points)

        INGEST_BATCH.observe(len(docs))
        span.set_attribute("ingest.points_written", written)
        span.set_attribute("ingest.total_ms", round((time.perf_counter() - started) * 1000, 2))
    return JSONResponse({"ingested": len(docs), "points_written": written, "targets": targets})


# ---------------------------------------------------------------------------- search
async def _recall_probe(collection: str, vector: List[float], approx_ids: List[int]) -> None:
    """Sample an exact float32 search and publish top-k overlap as a recall proxy gauge."""
    global _search_seq
    if config.RECALL_SAMPLE_EVERY <= 0 or collection == config.RECALL_REF_COLLECTION:
        return
    _search_seq += 1
    if _search_seq % config.RECALL_SAMPLE_EVERY != 0:
        return
    try:
        exact = await qdrant.search(config.RECALL_REF_COLLECTION, vector, limit=len(approx_ids) or config.TOP_K,
                                    exact=True, with_payload=False)
        exact_ids = [int(h["id"]) for h in exact]
        if not exact_ids:
            return
        overlap = len(set(exact_ids) & set(approx_ids)) / len(exact_ids)
        RECALL_PROXY.labels(collection=collection, k=str(len(exact_ids))).set(overlap)
    except Exception as exc:  # noqa: BLE001 - the proxy must never break a user request
        ERRORS.labels(endpoint="recall_proxy", kind=type(exc).__name__).inc()


@app.post("/v1/search")
async def search(payload: Dict[str, Any]) -> JSONResponse:
    collection = payload["collection"]
    query = payload["query"]
    top_k = int(payload.get("top_k", config.TOP_K))
    with tracer.start_as_current_span("rag.search") as span:
        span.set_attribute("db.collection", collection)
        span.set_attribute("search.top_k", top_k)
        started = time.perf_counter()
        vector = (await embedder.embed([query]))[0]
        embed_ms = (time.perf_counter() - started) * 1000

        t0 = time.perf_counter()
        with tracer.start_as_current_span("qdrant.search") as qspan:
            qspan.set_attribute("db.collection", collection)
            hits = await qdrant.search(collection, vector, limit=top_k, rescore=True)
        search_ms = (time.perf_counter() - t0) * 1000
        SEARCH_RESULTS.labels(collection=collection).observe(len(hits))
        span.set_attribute("search.hits", len(hits))
        span.set_attribute("search.embed_ms", round(embed_ms, 2))
        span.set_attribute("search.db_ms", round(search_ms, 2))

    await _recall_probe(collection, vector, [int(h["id"]) for h in hits])
    return JSONResponse(
        {
            "collection": collection,
            "hits": [
                {"id": h["id"], "score": round(float(h["score"]), 6), "text": (h.get("payload") or {}).get("text", "")[:400]}
                for h in hits
            ],
            "timings_ms": {"embed": round(embed_ms, 2), "search": round(search_ms, 2), "total": round(embed_ms + search_ms, 2)},
        }
    )


@app.post("/v1/search/raw")
async def search_raw(payload: Dict[str, Any]) -> JSONResponse:
    """Vector-only search (no embedding) - used to benchmark Qdrant itself."""
    collection = payload["collection"]
    vector = payload["vector"]
    top_k = int(payload.get("top_k", config.TOP_K))
    exact = bool(payload.get("exact", False))
    with tracer.start_as_current_span("qdrant.search") as span:
        span.set_attribute("db.collection", collection)
        span.set_attribute("db.exact", exact)
        t0 = time.perf_counter()
        hits = await qdrant.search(collection, vector, limit=top_k, exact=exact, rescore=True)
        elapsed = (time.perf_counter() - t0) * 1000
        span.set_attribute("db.ms", round(elapsed, 2))
    SEARCH_RESULTS.labels(collection=collection).observe(len(hits))
    await _recall_probe(collection, vector, [int(h["id"]) for h in hits])
    return JSONResponse(
        {
            "collection": collection,
            "count": len(hits),
            "ids": [h["id"] for h in hits],
            "db_ms": round(elapsed, 3),
        }
    )


# ---------------------------------------------------------------------------- answer
@app.post("/v1/answer")
async def answer(payload: Dict[str, Any]) -> JSONResponse:
    collection = payload["collection"]
    question = payload["query"]
    top_k = int(payload.get("top_k", config.TOP_K))
    with tracer.start_as_current_span("rag.answer") as span:
        span.set_attribute("rag.collection", collection)
        span.set_attribute("rag.top_k", top_k)
        started = time.perf_counter()

        with tracer.start_as_current_span("rag.search") as sspan:
            vector = (await embedder.embed([question]))[0]
            t0 = time.perf_counter()
            with tracer.start_as_current_span("qdrant.search"):
                hits = await qdrant.search(collection, vector, limit=top_k, rescore=True)
            db_ms = (time.perf_counter() - t0) * 1000
            sspan.set_attribute("search.hits", len(hits))

        contexts = [
            {"id": h["id"], "score": h["score"], "text": (h.get("payload") or {}).get("text", "")} for h in hits
        ]
        with tracer.start_as_current_span("generate") as gspan:
            gspan.set_attribute("llm.model", config.LLM_MODEL)
            gspan.set_attribute("llm.contexts", len(contexts))
            gen = llm.generate(question, contexts)

        total_ms = (time.perf_counter() - started) * 1000
        span.set_attribute("rag.total_ms", round(total_ms, 2))
        span.set_attribute("rag.db_ms", round(db_ms, 2))

    return JSONResponse(
        {
            "answer": gen["answer"],
            "model": gen["model"],
            "citations": [{"id": c["id"], "score": round(float(c["score"]), 6)} for c in contexts],
            "timings_ms": {
                "db": round(db_ms, 2),
                "generate": gen["generate_ms"],
                "total": round(total_ms, 2),
            },
        }
    )


@app.get("/v1/cluster")
async def cluster() -> JSONResponse:
    info = await qdrant.cluster_info()
    return JSONResponse(info)


def _warm() -> None:
    """Touch Qdrant on startup so the first request does not pay connection setup."""
    try:
        import httpx as _httpx

        _httpx.get(f"{config.QDRANT_URL}/readyz", timeout=2)
    except Exception:  # noqa: BLE001
        pass


_warm()
