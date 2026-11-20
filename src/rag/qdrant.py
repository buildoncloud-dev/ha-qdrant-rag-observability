"""Thin async Qdrant REST client (no SDK dependency, so the wire calls are explicit)."""
from __future__ import annotations

import asyncio
import os
from typing import Any, Dict, List, Optional

import httpx

from metrics import QDRANT_LATENCY, QDRANT_RETRIES


class QdrantError(RuntimeError):
    def __init__(self, status: int, body: str, op: str) -> None:
        super().__init__(f"qdrant {op} failed: {status} {body[:300]}")
        self.status = status
        self.body = body
        self.op = op


class Qdrant:
    def __init__(self, base_url: str, api_key: str = "", timeout: float = 10.0, retries: int = 2) -> None:
        headers = {"content-type": "application/json"}
        if api_key:
            headers["api-key"] = api_key
        self._client = httpx.AsyncClient(base_url=base_url, headers=headers, timeout=timeout)
        self.retries = retries
        self.query_timeout_s = int(os.getenv("QDRANT_QUERY_TIMEOUT_S", "3"))
        self.oversampling = float(os.getenv("QUERY_OVERSAMPLING", "2.0"))

    async def close(self) -> None:
        await self._client.aclose()

    async def _request(self, method: str, path: str, op: str, **kwargs: Any) -> Dict[str, Any]:
        last_exc: Optional[Exception] = None
        for attempt in range(self.retries + 1):
            try:
                with QDRANT_LATENCY.labels(op=op).time():
                    resp = await self._client.request(method, path, **kwargs)
                if resp.status_code >= 500 or resp.status_code == 429:
                    raise QdrantError(resp.status_code, resp.text, op)
                if resp.status_code >= 400:
                    raise QdrantError(resp.status_code, resp.text, op)
                return resp.json() if resp.content else {}
            except (QdrantError, httpx.TransportError, httpx.TimeoutException) as exc:
                retryable = isinstance(exc, (httpx.TransportError, httpx.TimeoutException)) or getattr(exc, "status", 500) == 429 or getattr(exc, "status", 500) >= 500
                if not retryable or attempt >= self.retries:
                    raise
                last_exc = exc
                QDRANT_RETRIES.labels(op=op).inc()
                await asyncio.sleep(0.05 * (attempt + 1))
        raise last_exc  # pragma: no cover

    # ---------------------------------------------------------------- collections
    async def create_collection(
        self,
        name: str,
        dim: int,
        *,
        shards: int = 3,
        replicas: int = 2,
        on_disk: bool = True,
        quantization: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        body: Dict[str, Any] = {
            "vectors": {"size": dim, "distance": "Cosine", "on_disk": on_disk},
            "shard_number": shards,
            "replication_factor": replicas,
            "on_disk_payload": True,
            "write_consistency_factor": min(2, replicas),
        }
        if quantization:
            body["quantization_config"] = quantization
        return await self._request("PUT", f"/collections/{name}", "create_collection", json=body)

    async def collection_info(self, name: str) -> Dict[str, Any]:
        return await self._request("GET", f"/collections/{name}", "collection_info")

    async def list_collections(self) -> List[str]:
        res = await self._request("GET", "/collections", "list_collections")
        return res.get("result", {}).get("collections", [])

    async def delete_collection(self, name: str) -> Dict[str, Any]:
        return await self._request("DELETE", f"/collections/{name}", "delete_collection")

    async def count(self, name: str, exact: bool = True) -> int:
        res = await self._request("POST", f"/collections/{name}/points/count", "count", json={"exact": exact})
        return int(res.get("result", {}).get("count", 0))

    # ---------------------------------------------------------------- points
    async def upsert(self, name: str, points: List[Dict[str, Any]], wait: bool = False) -> Dict[str, Any]:
        return await self._request(
            "PUT", f"/collections/{name}/points", "upsert", params={"wait": str(wait).lower()}, json={"points": points}
        )

    async def search(
        self,
        name: str,
        vector: List[float],
        limit: int = 5,
        *,
        exact: bool = False,
        rescore: bool = False,
        with_payload: bool = True,
    ) -> List[Dict[str, Any]]:
        params: Dict[str, Any] = {"exact": exact}
        if rescore:
            # Rescoring only re-ranks the candidates the quantized index returned; with the
            # default oversampling of 1.0 that pool is exactly `limit`, so the originals cannot
            # rescue anything outside top-k. 2.0 is the documented trade (2x candidates, better
            # recall) and is what the benchmark measures.
            params["quantization"] = {"rescore": True, "oversampling": self.oversampling}
        body = {"query": vector, "limit": limit, "with_payload": with_payload, "params": params}
        # `timeout` is a Qdrant REST query parameter (seconds). Without it a request routed to a
        # peer that just died can hang until the HTTP client timeout, which turns a 50ms query
        # into a multi-second tail during a node drain.
        res = await self._request(
            "POST", f"/collections/{name}/points/query", "query", json=body,
            params={"timeout": str(self.query_timeout_s)},
        )
        result = res.get("result", {})
        # /points/query returns {"points": [...]}; /points/search returned a bare list
        return result.get("points", result) if isinstance(result, dict) else result

    # ---------------------------------------------------------------- snapshots
    async def create_snapshot(self, name: str, wait: bool = True) -> Dict[str, Any]:
        return await self._request(
            "POST", f"/collections/{name}/snapshots", "create_snapshot", params={"wait": str(wait).lower()}
        )

    async def list_snapshots(self, name: str) -> List[Dict[str, Any]]:
        res = await self._request("GET", f"/collections/{name}/snapshots", "list_snapshots")
        return res.get("result", [])

    async def recover_snapshot(self, name: str, location: str) -> Dict[str, Any]:
        return await self._request("PUT", f"/collections/{name}/snapshots/recover", "recover_snapshot",
                                   json={"location": location, "priority": "snapshot"})

    # ---------------------------------------------------------------- cluster
    async def cluster_info(self) -> Dict[str, Any]:
        return await self._request("GET", "/cluster", "cluster_info")
