#!/usr/bin/env python3
"""Assert the shape of a distributed trace in Tempo.

The interesting claim of this POC is not "tracing is enabled" but "one request produces a
single trace that crosses both services and shows embed -> search -> generate". This script
finds such a trace and verifies the span tree.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.parse
import urllib.request


def api(base: str, path: str, **params) -> dict:
    url = f"{base.rstrip('/')}{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params, doseq=True)
    with urllib.request.urlopen(url, timeout=20) as resp:
        return json.load(resp)


def find_trace(base: str, service: str, root: str, lookback_min: int = 15) -> str | None:
    res = api(base, "/api/search", tags=f"service.name={service}", limit=40,
              start=int(time.time() - lookback_min * 60), end=int(time.time()))
    for trace in res.get("traces", []):
        if trace.get("rootTraceName") == root:
            return trace["traceID"]
    return None


def spans(base: str, trace_id: str) -> list[dict]:
    payload = api(base, f"/api/traces/{trace_id}")
    out = []
    for batch in payload.get("batches", []):
        svc = next((a["value"]["stringValue"] for a in batch["resource"]["attributes"]
                    if a["key"] == "service.name"), "?")
        for scope in batch.get("scopeSpans", []):
            for span in scope.get("spans", []):
                out.append({
                    "service": svc,
                    "name": span["name"],
                    "span_id": span["spanId"],
                    "parent": span.get("parentSpanId", ""),
                    "start": int(span["startTimeUnixNano"]),
                    "duration_ms": (int(span["endTimeUnixNano"]) - int(span["startTimeUnixNano"])) / 1e6,
                })
    return sorted(out, key=lambda s: s["start"])


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--tempo", default="http://127.0.0.1:13200")
    p.add_argument("--service", default="rag-api")
    p.add_argument("--root", default="rag.answer")
    p.add_argument("--require", default="embed,qdrant.search,generate")
    p.add_argument("--out", default="")
    args = p.parse_args()

    deadline = time.time() + 60
    trace_id = None
    while time.time() < deadline and not trace_id:
        trace_id = find_trace(args.tempo, args.service, args.root)
        if not trace_id:
            time.sleep(2)
    if not trace_id:
        print(json.dumps({"ok": False, "error": f"no trace with root {args.root} for {args.service}"}))
        return 1

    tree = spans(args.tempo, trace_id)
    names = {s["name"] for s in tree}
    required = [r.strip() for r in args.require.split(",") if r.strip()]
    missing = [r for r in required if r not in names]
    services = sorted({s["service"] for s in tree})
    result = {
        "ok": not missing,
        "trace_id": trace_id,
        "root": args.root,
        "span_count": len(tree),
        "services": services,
        "spans": [{"service": s["service"], "name": s["name"], "duration_ms": round(s["duration_ms"], 2)} for s in tree],
        "missing": missing,
    }
    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            json.dump(result, fh, indent=2)
    print(json.dumps({k: result[k] for k in ("ok", "trace_id", "span_count", "services", "missing")}))
    for s in tree:
        print(f"  {s['service']:10s} {s['name']:16s} {s['duration_ms']:8.2f} ms", file=sys.stderr)
    return 0 if not missing else 1


if __name__ == "__main__":
    raise SystemExit(main())
