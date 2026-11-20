"""Client for the embedding service with a client-side span (parent of embed.batch)."""
from __future__ import annotations

import asyncio
from typing import List

import httpx

import config
from metrics import EMBED_LATENCY
from otel import inject_headers
from opentelemetry import trace

tracer = trace.get_tracer("rag-api")


class EmbeddingError(RuntimeError):
    pass


class Embedder:
    def __init__(self, base_url: str, batch: int = 64, timeout: float = 10.0, retries: int = 2) -> None:
        self._client = httpx.AsyncClient(base_url=base_url, timeout=timeout)
        self.batch = batch
        self.retries = retries

    async def close(self) -> None:
        await self._client.aclose()

    async def health(self) -> dict:
        resp = await self._client.get("/healthz", timeout=3)
        return resp.json()

    async def embed(self, texts: List[str]) -> List[List[float]]:
        if not texts:
            return []
        out: List[List[float]] = []
        with tracer.start_as_current_span("embed") as span:
            span.set_attribute("embed.texts", len(texts))
            span.set_attribute("embed.batches", (len(texts) + self.batch - 1) // self.batch)
            for start in range(0, len(texts), self.batch):
                chunk = texts[start : start + self.batch]
                out.extend(await self._embed_chunk(chunk))
            span.set_attribute("embed.dim", len(out[0]) if out else 0)
        return out

    async def _embed_chunk(self, chunk: List[str]) -> List[List[float]]:
        last: Exception | None = None
        for attempt in range(self.retries + 1):
            try:
                headers = inject_headers()
                with EMBED_LATENCY.labels(phase="request").time():
                    resp = await self._client.post("/embed", json={"texts": chunk}, headers=headers)
                if resp.status_code >= 400:
                    raise EmbeddingError(f"embed service {resp.status_code}: {resp.text[:200]}")
                return resp.json()["vectors"]
            except (httpx.TransportError, httpx.TimeoutException, EmbeddingError) as exc:
                last = exc
                if attempt >= self.retries:
                    raise
                await asyncio.sleep(0.05 * (attempt + 1))
        raise last  # pragma: no cover
