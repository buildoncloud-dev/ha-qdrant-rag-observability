"""ragctl - the operational CLI used by scripts/ (benchmarks, snapshots, assertions).

Deliberately synchronous and dependency-light so it can run inside the same image
as the API (no extra tool image to build or pull).
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from typing import Any, Dict, List

import httpx

import config


def _client(timeout: float = 30.0) -> httpx.Client:
    return httpx.Client(base_url=config.QDRANT_URL, timeout=timeout)


BENCH_SPEC: Dict[str, Dict[str, Any]] = {
    "bench_float32": {"type": "none"},
    "bench_scalar": {"type": "scalar"},
    "bench_binary": {"type": "binary"},
}


def quantization_body(kind: str) -> Dict[str, Any] | None:
    if kind == "scalar":
        return {"scalar": {"type": "int8", "quantile": 0.99, "always_ram": False}}
    if kind == "binary":
        return {"binary": {"always_ram": False}}
    return None


def create_collection(client: httpx.Client, name: str, dim: int, kind: str, shards: int, replicas: int,
                      recreate: bool = False) -> bool:
    """Create a collection; returns False when it already existed and recreate was not asked."""
    if not recreate:
        if client.get(f"/collections/{name}").status_code == 200:
            return False
    if recreate:
        client.delete(f"/collections/{name}")
    body: Dict[str, Any] = {
        "vectors": {"size": dim, "distance": "Cosine", "on_disk": True},
        "shard_number": shards,
        "replication_factor": replicas,
        "on_disk_payload": True,
        "write_consistency_factor": min(2, replicas),
    }
    q = quantization_body(kind)
    if q:
        body["quantization_config"] = q
    resp = client.put(f"/collections/{name}", json=body)
    resp.raise_for_status()
    return True


def cmd_create_bench(args: argparse.Namespace) -> int:
    with _client() as client:
        for name, spec in BENCH_SPEC.items():
            created = create_collection(client, name, args.dim, spec["type"], args.shards, args.replicas, args.recreate)
            info = client.get(f"/collections/{name}").json()["result"]
            print(json.dumps({"collection": name, "quantization": spec["type"], "created": created,
                              "status": info.get("status"), "shards": args.shards, "replicas": args.replicas}))
    return 0


def cmd_collection(args: argparse.Namespace) -> int:
    with _client() as client:
        resp = client.get(f"/collections/{args.collection}")
        if resp.status_code == 404:
            print(json.dumps({"exists": False, "collection": args.collection}))
            return 1
        result = resp.json()["result"]
        payload = {
            "exists": True,
            "collection": args.collection,
            "points_count": result.get("points_count"),
            "status": result.get("status"),
            "shard_number": result.get("config", {}).get("params", {}).get("shard_number"),
            "replication_factor": result.get("config", {}).get("params", {}).get("replication_factor"),
            "quantization": result.get("config", {}).get("quantization_config"),
            "vectors_on_disk": result.get("config", {}).get("params", {}).get("vectors", {}).get("on_disk"),
        }
        print(json.dumps(payload))
    return 0


def cmd_count(args: argparse.Namespace) -> int:
    with _client() as client:
        res = client.post(f"/collections/{args.collection}/points/count", json={"exact": True}).json()
        print(json.dumps({"collection": args.collection, "count": res["result"]["count"]}))
    return 0


def cmd_wait_count(args: argparse.Namespace) -> int:
    """Poll until a collection holds at least N points (indexing is asynchronous)."""
    deadline = time.time() + args.timeout
    last = -1
    with _client() as client:
        while time.time() < deadline:
            try:
                last = client.post(f"/collections/{args.collection}/points/count", json={"exact": True}).json()["result"]["count"]
            except Exception:  # noqa: BLE001 - cluster may be re-electing
                last = -1
            if last >= args.expect:
                print(json.dumps({"collection": args.collection, "count": last, "expected": args.expect, "ok": True}))
                return 0
            time.sleep(2)
    print(json.dumps({"collection": args.collection, "count": last, "expected": args.expect, "ok": False}))
    return 1


def cmd_verify(args: argparse.Namespace) -> int:
    """Assert a collection is queryable and returns the expected number of hits."""
    with _client() as client:
        vector = [0.01 * (i % 7 - 3) for i in range(args.dim)]
        resp = client.post(f"/collections/{args.collection}/points/query",
                           json={"query": vector, "limit": args.top_k, "with_payload": False})
        resp.raise_for_status()
        result = resp.json()["result"]
        points = result.get("points", result)
        ok = len(points) >= args.top_k
        print(json.dumps({"collection": args.collection, "hits": len(points), "ok": ok}))
        return 0 if ok else 1


def _query_vectors(client: httpx.Client, embed_url: str, n: int, seed: int = 7) -> List[List[float]]:
    """Deterministic query set: embedded once, reused across collections."""
    import random

    rng = random.Random(seed)
    vocab = ["raft", "shard", "vector", "quantization", "snapshot", "latency", "replica", "bm25", "embedding",
             "payload", "hnsw", "cluster", "segment", "recall", "ingest", "index", "mmap", "compaction"]
    queries = [" ".join(rng.choice(vocab) for _ in range(rng.randint(3, 8))) for _ in range(n)]
    out: List[List[float]] = []
    for start in range(0, n, 32):
        chunk = queries[start:start + 32]
        resp = httpx.post(f"{embed_url}/embed", json={"texts": chunk}, timeout=60)
        resp.raise_for_status()
        out.extend(resp.json()["vectors"])
    return out


def cmd_recall(args: argparse.Namespace) -> int:
    """Recall@k of an approximate collection vs exact brute force on the float32 reference."""
    with httpx.Client(timeout=120) as client:
        vectors = _query_vectors(client, args.embed_url, args.queries)
        recalls, latencies = [], []
        for vector in vectors:
            t0 = time.perf_counter()
            ref = client.post(f"{config.QDRANT_URL}/collections/{args.ref}/points/query",
                              json={"query": vector, "limit": args.k, "with_payload": False, "params": {"exact": True}})
            ref.raise_for_status()
            ref_ids = [p["id"] for p in ref.json()["result"].get("points", [])]

            t1 = time.perf_counter()
            tgt = client.post(f"{config.QDRANT_URL}/collections/{args.target}/points/query",
                              json={"query": vector, "limit": args.k, "with_payload": False,
                                    "params": {"quantization": {"rescore": True, "oversampling": args.oversampling}}})
            tgt.raise_for_status()
            tgt_ids = [p["id"] for p in tgt.json()["result"].get("points", [])]
            latencies.append((time.perf_counter() - t1) * 1000)

            if ref_ids:
                recalls.append(len(set(ref_ids) & set(tgt_ids)) / len(ref_ids))

    recalls.sort()
    latencies.sort()

    def pct(values: List[float], p: float) -> float:
        if not values:
            return 0.0
        idx = min(len(values) - 1, int(round((p / 100) * (len(values) - 1))))
        return values[idx]

    out = {
        "target": args.target,
        "ref": args.ref,
        "k": args.k,
        "queries": len(recalls),
        "recall_at_k": round(sum(recalls) / len(recalls), 4) if recalls else 0.0,
        "recall_min": round(recalls[0], 4) if recalls else 0.0,
        "latency_ms_p50": round(pct(latencies, 50), 3),
        "latency_ms_p95": round(pct(latencies, 95), 3),
    }
    print(json.dumps(out))
    return 0


def cmd_snapshot(args: argparse.Namespace) -> int:
    with _client(timeout=180) as client:
        resp = client.post(f"/collections/{args.collection}/snapshots", params={"wait": "true"})
        resp.raise_for_status()
        print(json.dumps(resp.json().get("result", {})))
    return 0


def cmd_restore(args: argparse.Namespace) -> int:
    """Upload a Qdrant collection snapshot file into a (new) collection."""
    with httpx.Client(timeout=300) as client:
        with open(args.file, "rb") as fh:
            files = {"snapshot": (args.file.split("/")[-1], fh, "application/octet-stream")}
            resp = client.post(f"{config.QDRANT_URL}/collections/{args.collection}/snapshots/upload",
                               params={"priority": "snapshot", "wait": "true"}, files=files)
        if resp.status_code >= 400:
            print(json.dumps({"error": resp.text[:500], "status": resp.status_code}))
            return 1
        print(json.dumps({"restored": args.collection, "result": resp.json().get("result")}))
    return 0


def cmd_shard_home(args: argparse.Namespace) -> int:
    """Print the Qdrant pod that holds local shards for a collection (empty output if none).

    Needed because every node has the collection's metadata directory, so filesystem checks lie;
    only the peer that reports local_shards through /collections/{c}/cluster owns the data.
    """
    for i in range(args.peers):
        # fully qualified: this process runs in another namespace, so the short
        # "qdrant-0.qdrant-headless" form does not resolve
        url = f"http://qdrant-{i}.qdrant-headless.qdrant.svc.cluster.local:6333/collections/{args.collection}/cluster"
        try:
            result = httpx.get(url, timeout=5).json()["result"]
        except Exception:  # noqa: BLE001 - peer may be down, keep looking
            continue
        if result.get("local_shards"):
            print(f"qdrant-{i}")
            return 0
    return 1


def cmd_cluster(args: argparse.Namespace) -> int:
    with _client() as client:
        info = client.get("/cluster").json()
        collections = client.get("/collections").json()["result"]["collections"]
        print(json.dumps({"cluster": info.get("result", {}), "collections": collections}, indent=None))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="ragctl")
    sub = p.add_subparsers(dest="cmd", required=True)

    b = sub.add_parser("create-bench-collections")
    b.add_argument("--dim", type=int, default=config._int("EMBED_DIM", 384))  # noqa: SLF001
    b.add_argument("--shards", type=int, default=3)
    b.add_argument("--replicas", type=int, default=2)
    b.add_argument("--recreate", action="store_true")
    b.set_defaults(func=cmd_create_bench)

    c = sub.add_parser("create-collection")
    c.add_argument("name")
    c.add_argument("--dim", type=int, default=384)
    c.add_argument("--kind", choices=["none", "scalar", "binary"], default="none")
    c.add_argument("--shards", type=int, default=3)
    c.add_argument("--replicas", type=int, default=2)
    c.add_argument("--recreate", action="store_true")
    c.set_defaults(func=lambda a: (create_collection(_client(), a.name, a.dim, a.kind, a.shards, a.replicas, a.recreate), 0)[1])

    ci = sub.add_parser("collection")
    ci.add_argument("collection")
    ci.set_defaults(func=cmd_collection)

    ct = sub.add_parser("count")
    ct.add_argument("collection")
    ct.set_defaults(func=cmd_count)

    w = sub.add_parser("wait-count")
    w.add_argument("collection")
    w.add_argument("--expect", type=int, required=True)
    w.add_argument("--timeout", type=int, default=300)
    w.set_defaults(func=cmd_wait_count)

    v = sub.add_parser("verify")
    v.add_argument("collection")
    v.add_argument("--top-k", type=int, default=5)
    v.add_argument("--dim", type=int, default=384)
    v.set_defaults(func=cmd_verify)

    r = sub.add_parser("recall")
    r.add_argument("--target", required=True)
    r.add_argument("--ref", default="bench_float32")
    r.add_argument("--k", type=int, default=10)
    r.add_argument("--queries", type=int, default=60)
    r.add_argument("--embed-url", default=config.EMBEDDING_URL)
    r.add_argument("--oversampling", type=float, default=float(config.os.getenv("QUERY_OVERSAMPLING", "2.0")))
    r.set_defaults(func=cmd_recall)

    s = sub.add_parser("snapshot")
    s.add_argument("collection")
    s.set_defaults(func=cmd_snapshot)

    rs = sub.add_parser("restore")
    rs.add_argument("--file", required=True)
    rs.add_argument("--collection", required=True)
    rs.set_defaults(func=cmd_restore)

    cl = sub.add_parser("cluster")
    cl.set_defaults(func=cmd_cluster)

    sh = sub.add_parser("shard-home")
    sh.add_argument("collection")
    sh.add_argument("--peers", type=int, default=3)
    sh.set_defaults(func=cmd_shard_home)
    return p


def main(argv: List[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args) or 0)
    except httpx.HTTPError as exc:
        print(json.dumps({"error": str(exc)}), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
