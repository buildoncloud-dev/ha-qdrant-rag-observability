#!/usr/bin/env python3
"""Turn raw evidence in results/ into summary.json, summary.md, charts and docs/BENCHMARKS.md.

Everything user-facing is generated from measurement files - no number in the README or the
benchmark doc is typed by hand. Run with `make report`.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import statistics
import subprocess
import sys
import urllib.parse
import urllib.request
from datetime import datetime, timezone

ROOT = pathlib.Path(__file__).resolve().parent.parent
RESULTS = ROOT / "results"
METRICS = RESULTS / "metrics"
CHARTS = RESULTS / "charts"
DOCS = ROOT / "docs"

EXPECTED = {
    "smoke": "4 nodes Ready, 3 Qdrant replicas on 3 nodes, PDB maxUnavailable=1, 3 shards x repl=2, "
             "ingest/search/answer work, 8 Prometheus targets up, one trace with embed+search+generate",
    "ingest-load": "50k docs ingested into 3 collections, <1% failed requests, all collections green",
    "bench-quant": "float32 vs int8 vs binary latency/recall/disk compared, recall@10 int8>=0.85, binary>=0.75",
    "pod-kill": "Raft leader killed under 20 rps: <0.1% client failures, new leader elected, 3 peers again",
    "node-drain": "worker drained under load: <0.1% failures, quorum kept, replica returns after uncordon",
    "snapshot-restore": "CSI VolumeSnapshot -> restored PVC -> new collection with identical point count",
}
BUDGETS = {  # seconds, stated in the README
    "cluster": 180, "images": 300, "storage": 180, "qdrant": 240, "observability": 300,
    "apps": 180, "collections": 60, "ingest-load": 600, "bench-quant": 420,
    "pod-kill": 240, "node-drain": 300, "snapshot-restore": 240,
}


def read_jsonl(path: pathlib.Path) -> list[dict]:
    if not path.exists():
        return []
    out = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            out.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return out


def load_measurements() -> list[dict]:
    return read_jsonl(METRICS / "measurements.jsonl")


def measure(meas: list[dict], name: str, **match) -> float | None:
    for m in reversed(meas):
        if m.get("metric") != name:
            continue
        extra = m.get("extra") or {}
        if all(extra.get(k) == v for k, v in match.items()):
            try:
                return float(m["value"])
            except (TypeError, ValueError):
                return None
    return None


def prom(base: str, query: str) -> float | None:
    if not base:
        return None
    url = f"{base.rstrip('/')}/api/v1/query?" + urllib.parse.urlencode({"query": query})
    try:
        with urllib.request.urlopen(url, timeout=15) as resp:
            data = json.load(resp)
        res = data["data"]["result"]
        return float(res[0]["value"][1]) if res else None
    except Exception:
        return None


def collect(prom_base: str | None) -> dict:
    host = json.loads((METRICS / "host.json").read_text()) if (METRICS / "host.json").exists() else {}
    raw_scenarios = read_jsonl(METRICS / "scenarios.jsonl")
    # A scenario may be re-run (make test-one SCENARIO=...): the latest result supersedes older
    # ones so the summary table always describes the most recent complete run.
    latest: dict[str, dict] = {}
    for entry in raw_scenarios:
        latest[entry["scenario"]] = entry
    scenarios = list(latest.values())
    meas = load_measurements()

    timings = []
    tpath = METRICS / "timings.tsv"
    if tpath.exists():
        for line in tpath.read_text(encoding="utf-8").splitlines():
            parts = line.split("\t")
            if len(parts) >= 4:
                try:
                    seconds = float(parts[2]) / 1000
                except ValueError:
                    continue
                timings.append({"phase": parts[0], "status": parts[1], "seconds": round(seconds, 1),
                                "finished_at": parts[3], "budget_s": BUDGETS.get(parts[0]),
                                "over_budget": bool(BUDGETS.get(parts[0]) and seconds > BUDGETS[parts[0]])})

    bench = json.loads((METRICS / "bench_quant.json").read_text()) if (METRICS / "bench_quant.json").exists() else {"rows": []}
    dashboards = {}
    served = RESULTS / "dashboards" / "served.txt"
    if served.exists():
        for line in served.read_text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                dashboards[k] = v
            elif ":" in line:
                k, v = line.split(":", 1)
                dashboards[k] = v

    peak_mem = prom(prom_base, 'max_over_time(sum(container_memory_working_set_bytes{namespace=~"qdrant|rag|observability",container!="",container!="POD"})[6h:1m])') if prom_base else None
    peak_cpu = prom(prom_base, 'max_over_time(sum(rate(container_cpu_usage_seconds_total{namespace=~"qdrant|rag|observability",container!=""}[2m]))[6h:2m])') if prom_base else None

    return {
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "host": host,
        "scenarios": scenarios,
        "timings": timings,
        "bench": bench,
        "measurements": meas,
        "dashboards": dashboards,
        "peak": {"memory_bytes": peak_mem, "cpu_cores": peak_cpu},
    }


def actual_for(name: str, meas: list[dict], scenarios: list[dict], bench: dict | None = None) -> str:
    st = next((s for s in scenarios if s["scenario"] == name), None)
    if not st:
        return "not run"
    bits = []
    if name == "ingest-load":
        bits.append(f"{measure(meas, 'ingest_docs_per_second') or 0:.0f} docs/s, p95 {measure(meas, 'ingest_p95_ms') or 0:.0f} ms")
    elif name == "bench-quant":
        rows = (bench or {}).get("rows", [])
        recalls = [r["recall_at_10"] for r in rows if r.get("recall_at_10") is not None]
        p50s = [f"{r['label'].split()[0]} {r['db_p50_ms']} ms" for r in rows if r.get("db_p50_ms")]
        if recalls:
            bits.append(f"recall@10 {'/'.join(f'{r:.3f}' for r in sorted(recalls))}")
        if p50s:
            bits.append("db p50 " + ", ".join(p50s))
    elif name == "pod-kill":
        bits.append(f"recovery {measure(meas, 'pod_kill_recovery_seconds') or 0:.1f}s, "
                    f"failure rate {(measure(meas, 'pod_kill_failure_rate') or 0) * 100:.2f}%")
    elif name == "node-drain":
        bits.append(f"drain {measure(meas, 'node_drain_seconds') or 0:.1f}s, "
                    f"failure rate {(measure(meas, 'node_drain_failure_rate') or 0) * 100:.2f}%")
    elif name == "snapshot-restore":
        bits.append(f"snapshot {measure(meas, 'csi_snapshot_seconds') or 0:.1f}s, "
                    f"restore {measure(meas, 'restore_seconds') or 0:.1f}s, "
                    f"{int(measure(meas, 'restored_points') or 0)} points")
    elif name == "smoke":
        bits.append(f"{int(measure(meas, 'trace_span_count') or 0)} spans in trace")
    detail = st.get("reason") or ""
    return (f"{st['assertions_passed']} assertions passed" + (f", {st['assertions_failed']} failed" if st['assertions_failed'] else "")
            + (f" ({'; '.join(bits)})" if bits else "") + (f" - {detail}" if detail else ""))


def fmt_bytes(b: float | None) -> str:
    if not b:
        return "n/a"
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(b) < 1024:
            return f"{b:.1f} {unit}"
        b /= 1024
    return f"{b:.1f} PiB"


def write_summary(data: dict) -> pathlib.Path:
    scenarios = data["scenarios"]
    meas = data["measurements"]
    passed = sum(1 for s in scenarios if s["status"] == "PASS")
    total = len(scenarios)
    host = data["host"]
    lines = []
    a = lines.append
    a("# Results")
    a("")
    a(f"Generated {data['generated_at']} by `make report` from `results/metrics/*` - **do not hand-edit numbers here**.")
    a("")
    a(f"**{passed}/{total} scenarios passed.**")
    a("")
    a("## Run metadata")
    a("")
    a("| item | value |")
    a("|---|---|")
    a(f"| host | `{host.get('host', 'n/a')}` (kernel {host.get('kernel', 'n/a')}) |")
    a(f"| CPU / RAM | {host.get('cpu', '?')} vCPU / {host.get('mem_total_gb', '?')} GiB |")
    versions = host.get("versions", {})
    a(f"| kind / node image | {versions.get('kind', '?')} / `{versions.get('node_image', '?')}` |")
    a(f"| kubectl / helm / docker | {versions.get('kubectl', '?')} / {versions.get('helm', '?')} / {versions.get('docker', '?')} |")
    peak = data["peak"]
    a(f"| peak container memory (app namespaces) | {fmt_bytes(peak.get('memory_bytes'))} |")
    a(f"| peak CPU (app namespaces) | {peak['cpu_cores']:.2f} cores |" if peak.get("cpu_cores") else "| peak CPU | n/a (Prometheus range data aged out) |")
    a("")
    a("## Scenarios")
    a("")
    a("| # | scenario | expected | actual | verdict | duration |")
    a("|---|---|---|---|---|---|")
    for i, s in enumerate(scenarios, 1):
        dur = s["duration_ms"] / 1000
        a(f"| {i} | `{s['scenario']}` | {EXPECTED.get(s['scenario'], '-')} | {actual_for(s['scenario'], meas, scenarios, data.get('bench'))} | "
          f"**{s['status']}** | {dur:.1f}s |")
    a("")
    a("## Phase timings")
    a("")
    a("| phase | seconds | budget | status |")
    a("|---|---|---|---|")
    for t in data["timings"]:
        budget = f"{t['budget_s']}s" if t.get("budget_s") else "-"
        flag = "OVER BUDGET" if t["over_budget"] else ("ok" if t["status"] == "ok" else t["status"])
        a(f"| {t['phase']} | {t['seconds']:.1f} | {budget} | {flag} |")
    total_up = next((t["seconds"] for t in data["timings"] if t["phase"] == "up-total"), None)
    if total_up:
        a(f"| **cold start (make up)** | **{total_up:.1f}** | 900s | "
          f"{'OVER BUDGET' if total_up > 900 else 'ok'} |")
    warm = next((t["seconds"] for t in data["timings"] if t["phase"] == "up-warm-total"), None)
    if warm:
        a(f"| warm re-run (make up on a healthy cluster) | {warm:.1f} | - | ok |")
    a("")
    a("## Key measurements")
    a("")
    a("| metric | value | unit |")
    a("|---|---|---|")
    wanted = [
        ("raft_peers", "raft peers", ""),
        ("ingest_docs_per_second", "ingest throughput", "docs/s"),
        ("ingest_p95_ms", "ingest p95", "ms"),
        ("search_e2e_ms", "search end-to-end (smoke)", "ms"),
        ("pod_kill_recovery_seconds", "pod kill -> 3 peers ready", "s"),
        ("pod_kill_failure_rate", "client failure rate during pod kill", "ratio"),
        ("node_drain_seconds", "node drain duration", "s"),
        ("node_drain_full_recovery_seconds", "node drain -> full capacity", "s"),
        ("node_drain_failure_rate", "client failure rate during drain", "ratio"),
        ("csi_snapshot_seconds", "CSI VolumeSnapshot ready", "s"),
        ("restore_seconds", "restore into new collection", "s"),
        ("restore_rto_seconds", "snapshot -> verified restore (RTO)", "s"),
        ("qdrant_rss_bytes", "Qdrant cluster RSS (3 pods)", "bytes"),
        ("trace_span_count", "spans in one answer trace", ""),
    ]
    for key, label, unit in wanted:
        val = next((m["value"] for m in reversed(meas) if m.get("metric") == key), None)
        if val is None:
            continue
        if key.endswith("_bytes"):
            shown = fmt_bytes(float(val))
        elif key.endswith("_rate"):
            shown = f"{float(val) * 100:.3f}%"
        else:
            shown = f"{float(val):.2f}"
        a(f"| {label} | {shown} | {unit} |")
    a("")
    a("## Quantization benchmark")
    a("")
    rows = data["bench"].get("rows", [])
    if rows:
        a("| collection | quantization | db p50 | db p95 | db p99 | e2e p95 | recall@10 | on-disk |")
        a("|---|---|---|---|---|---|---|---|")
        for r in rows:
            a(f"| `{r['collection']}` | {r['label']} | {r.get('db_p50_ms', '-')} ms | {r.get('db_p95_ms', '-')} ms | "
              f"{r.get('db_p99_ms', '-')} ms | {r.get('e2e_p95_ms', '-')} ms | "
              f"{r.get('recall_at_10') if r.get('recall_at_10') is not None else 'reference'} | {r.get('disk_mb', '-')} MB |")
        a("")
        a("Full methodology and trade-offs: [docs/BENCHMARKS.md](../docs/BENCHMARKS.md).")
    else:
        a("_Benchmark data missing - run `make test-one SCENARIO=bench-quant`._")
    a("")
    a("## Evidence artefacts")
    a("")
    a("| path | contents |")
    a("|---|---|")
    a("| `results/logs/scenario-*.log` | full stdout/stderr per scenario run |")
    a("| `results/logs/<scenario>/before.txt`, `after.txt` | pods, PDB and events before/after each scenario |")
    a("| `results/logs/<scenario>/k6-*.log` | raw k6 output |")
    a("| `results/metrics/*.json|jsonl|tsv` | machine-readable measurements, k6 summaries, phase timings |")
    a("| `results/charts/*.png` | charts generated from the measurements above |")
    a("| `results/dashboards/*.json` | Grafana dashboards shipped to the cluster |")
    a("| `results/diagrams/*.svg` | Mermaid architecture diagram |")
    a("")
    a("## Grafana / dashboards")
    a("")
    if data["dashboards"]:
        for k, v in data["dashboards"].items():
            a(f"- `{k}`: {v}")
    a("")
    a("PNG rendering of dashboards is **not** available in this stack: Grafana is installed without"
      " the `grafana-image-renderer` plugin (which would add ~1 GB of images), so `/render` answers"
      " 200 with a small placeholder. The dashboards themselves are validated end to end (all four are"
      " served by Grafana through its API, see `results/dashboards/served.txt`), and the same series"
      " are rendered to PNG by matplotlib in `results/charts/`.")
    a("")
    a("## Known limitations of this run")
    a("")
    a("- Single laptop (WSL2 + Docker Desktop): CPU is shared with the host, so latency numbers are "
      "relative, not absolute.")
    a("- Synthetic corpus of 50k short documents (384-dim MiniLM embeddings), not a real corpus.")
    a("- The LLM is a deterministic mock; `generate` latency is simulated (~40 ms) and labelled as such.")
    a("- Node-local CSI storage: an evicted replica cannot move to another node (see `node-drain`).")
    a("- Prometheus retention is 6h and Grafana has no persistent volume: this is a demo, not a service.")
    a("")
    (RESULTS / "summary.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return RESULTS / "summary.md"


def write_benchmarks_doc(data: dict) -> None:
    rows = data["bench"].get("rows", [])
    DOCS.mkdir(exist_ok=True)
    path = DOCS / "BENCHMARKS.md"
    body_before, body_after = "", ""
    if path.exists():
        text = path.read_text(encoding="utf-8")
        m = re.search(r"<!-- generated:start -->(.*?)<!-- generated:end -->", text, re.S)
        if m:
            # keep the hand-written analysis on BOTH sides of the generated block
            body_before, body_after = text[: m.start()], text[m.end():]
        else:
            body_before = text
    generated = ["<!-- generated:start -->", ""]
    g = generated.append
    data_vectors = data["bench"].get("vectors") or (rows[0]["vectors"] if rows else 0)
    g(f"_Generated {data['generated_at']} from `results/metrics/bench_quant.json` by `make report`._")
    g("")
    g(f"Workload: **{data_vectors} vectors x {data.get('dim', 384)} dims** (MiniLM-L6-v2), cosine, "
      f"3 shards x replication factor 2, vectors and payload on disk (mmap), k=10, "
      f"`rescore: true` for binary.")
    if rows:
        g("| collection | vectors | dim | quantization | db p50 | db p95 | db p99 | e2e p95 (embed+search) | recall@10 | on-disk |")
        g("|---|---|---|---|---|---|---|---|---|---|")
        for r in rows:
            g(f"| `{r['collection']}` | {r['vectors']} | {r['dim']} | {r['label']} | {r.get('db_p50_ms', '-')} ms | "
              f"{r.get('db_p95_ms', '-')} ms | {r.get('db_p99_ms', '-')} ms | {r.get('e2e_p95_ms', '-')} ms | "
              f"{r.get('recall_at_10') if r.get('recall_at_10') is not None else 'reference (exact)'} | {r.get('disk_mb', '-')} MB |")
        g("")
        by = {r["collection"]: r for r in rows}
        f32, bin_ = by.get("bench_float32", {}), by.get("bench_binary", {})
        if bin_.get("recall_at_10") is not None:
            g(f"- Binary quantization with rescoring keeps recall@10 at **{bin_['recall_at_10']:.3f}** "
              f"(min {bin_.get('recall_min')}) against exact float32 search, at "
              f"{bin_.get('db_p50_ms', '-')} ms p50 versus {f32.get('db_p50_ms', '-')} ms for float32.")
        if f32.get("disk_bytes") and bin_.get("disk_bytes"):
            delta = bin_["disk_bytes"] / f32["disk_bytes"] - 1
            g(f"- **Disk does not shrink.** Binary is {delta * 100:+.0f}% versus float32 "
              f"({bin_['disk_mb']} MB vs {f32['disk_mb']} MB): Qdrant keeps the original float32 vectors "
              f"on disk for rescoring and re-quantisation. Quantization buys per-comparison cost and, "
              f"with `always_ram: true`, RAM - not disk. This was measured, not assumed; it corrects the "
              f"obvious expectation.")
        if f32.get("db_p50_ms") and by.get("bench_scalar", {}).get("db_p50_ms"):
            ratio = by["bench_scalar"]["db_p50_ms"] / f32["db_p50_ms"]
            g(f"- Scalar int8 p50 is **{ratio:.2f}x** the float32 p50 "
              f"({by['bench_scalar']['db_p50_ms']} ms vs {f32['db_p50_ms']} ms).")
        if f32.get("e2e_p95_ms") and bin_.get("e2e_p95_ms"):
            g(f"- End-to-end p95 (embedding included) is **{bin_['e2e_p95_ms']} ms** on binary versus "
              f"**{f32['e2e_p95_ms']} ms** on float32: at this corpus size the embedding call, not the "
              f"distance computation, dominates the tail.")
    else:
        g("_No benchmark data - run `make test-one SCENARIO=bench-quant`._")
    g("")
    g("<!-- generated:end -->")
    body = body_before + ("" if body_before.endswith("\n\n") else "\n") + "\n".join(generated) + "\n" + body_after.lstrip("\n")
    path.write_text(body, encoding="utf-8")


def chart_latency(rows: list[dict]) -> None:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    import numpy as np

    if not rows:
        return
    labels = [r["label"] for r in rows]
    x = np.arange(len(rows))
    w = 0.26
    fig, ax = plt.subplots(figsize=(9, 4.5), dpi=140)
    for i, (key, name) in enumerate((("db_p50_ms", "db p50"), ("db_p95_ms", "db p95"), ("db_p99_ms", "db p99"))):
        vals = [r.get(key) or 0 for r in rows]
        ax.bar(x + (i - 1) * w, vals, w, label=name)
    ax.set_xticks(x)
    ax.set_xticklabels(labels, fontsize=9)
    ax.set_ylabel("search latency (ms)")
    ax.set_title("Qdrant search latency by quantization (50k x 384d, k=10)")
    ax.legend(fontsize=8)
    ax.grid(axis="y", alpha=0.3)
    fig.tight_layout()
    fig.savefig(CHARTS / "latency_by_quantization.png")
    plt.close(fig)


def chart_recall_disk(rows: list[dict]) -> None:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    if not rows:
        return
    fig, ax1 = plt.subplots(figsize=(8, 4.5), dpi=140)
    labels = [r["label"] for r in rows]
    disk = [r.get("disk_mb") or 0 for r in rows]
    ax1.bar(labels, disk, color="#7aa6c2", label="on-disk size (MB)")
    ax1.set_ylabel("on-disk size (MB)")
    ax1.tick_params(axis="x", labelsize=9)
    ax2 = ax1.twinx()
    recall = [r.get("recall_at_10") if r.get("recall_at_10") is not None else 1.0 for r in rows]
    ax2.plot(labels, recall, "o-", color="#c0504d", label="recall@10")
    ax2.set_ylim(0, 1.05)
    ax2.set_ylabel("recall@10 (1.0 = reference)")
    ax1.set_title("Storage vs recall trade-off")
    fig.tight_layout()
    fig.savefig(CHARTS / "recall_vs_disk.png")
    plt.close(fig)


def chart_phases(timings: list[dict]) -> None:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    if not timings:
        return
    names = [t["phase"] for t in timings]
    secs = [t["seconds"] for t in timings]
    fig, ax = plt.subplots(figsize=(9, 4), dpi=140)
    colors = ["#c0504d" if t.get("over_budget") else "#4f81bd" for t in timings]
    ax.barh(names, secs, color=colors)
    for i, v in enumerate(secs):
        ax.text(v + max(secs) * 0.01, i, f"{v:.0f}s", va="center", fontsize=8)
    ax.set_xlabel("seconds")
    ax.set_title("Phase durations (red = over budget)")
    ax.invert_yaxis()
    fig.tight_layout()
    fig.savefig(CHARTS / "phase_timings.png")
    plt.close(fig)


def chart_resilience(scenarios: list[dict], meas: list[dict]) -> None:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    names, vals, colors = [], [], []
    for sc in ("pod-kill", "node-drain"):
        v = measure(meas, f"{sc.replace('-', '_')}_recovery_seconds" if sc == "pod-kill" else "node_drain_full_recovery_seconds")
        if v is not None:
            names.append(sc.replace("-", " "))
            vals.append(v)
            colors.append("#4f81bd")
    if not names:
        return
    fig, ax = plt.subplots(figsize=(6, 3.6), dpi=140)
    ax.bar(names, vals, color=colors)
    for i, v in enumerate(vals):
        ax.text(i, v, f"{v:.1f}s", ha="center", va="bottom", fontsize=9)
    ax.set_ylabel("seconds")
    ax.set_title("Recovery time under fault injection")
    fig.tight_layout()
    fig.savefig(CHARTS / "recovery_times.png")
    plt.close(fig)


def render_diagram() -> None:
    """Mermaid -> SVG if mmdc is available (it is optional; noted in summary.md otherwise)."""
    src = ROOT / "docs" / "diagrams" / "architecture.mmd"
    out = RESULTS / "diagrams" / "architecture.svg"
    out.parent.mkdir(parents=True, exist_ok=True)
    if not src.exists():
        return
    if subprocess.run(["bash", "-lc", "command -v mmdc"], capture_output=True).returncode != 0:
        return
    subprocess.run(["bash", "-lc", f"mmdc -i '{src}' -o '{out}' -b transparent"], capture_output=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--prom", default=os.environ.get("PROM_URL", ""))
    args = ap.parse_args()
    CHARTS.mkdir(parents=True, exist_ok=True)

    data = collect(args.prom or None)
    (RESULTS / "summary.json").write_text(json.dumps(data, indent=2, default=str) + "\n", encoding="utf-8")
    write_summary(data)
    write_benchmarks_doc(data)
    try:
        chart_latency(data["bench"].get("rows", []))
        chart_recall_disk(data["bench"].get("rows", []))
        chart_phases(data["timings"])
        chart_resilience(data["scenarios"], data["measurements"])
    except Exception as exc:  # matplotlib missing is not fatal
        print(f"warning: chart generation failed: {exc}", file=sys.stderr)
    render_diagram()

    print(f"summary: results/summary.md ({len(data['scenarios'])} scenarios)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
