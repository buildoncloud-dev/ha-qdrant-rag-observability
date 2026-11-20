#!/usr/bin/env bash
# 03 - quantization benchmark: float32 vs scalar int8 vs binary on identical vectors.
# One k6 run per collection (k6 does not emit tag sub-metrics in the JSON summary, and
# per-collection runs are also easier to reason about when reading the raw evidence).
source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
set -o pipefail
scenario_begin bench-quant

TOTAL="${TOTAL_DOCS:-50000}"
ITERS="${ITERATIONS:-150}"
VUS="${VUS:-4}"
QUERIES="${RECALL_QUERIES:-100}"
COLLS=(bench_float32 bench_scalar bench_binary)

for c in "${COLLS[@]}"; do
  cnt=$(qdrant_count "${c}")
  [[ "${cnt}" -ge "${TOTAL}" ]] || die "${c} has ${cnt} points, need ${TOTAL} - run: make test-one SCENARIO=ingest-load"
done
ok "all collections hold at least ${TOTAL} points"

# ---------------------------------------------------------------- 1. database-only latency
info "k6 vector-search latency per collection (${ITERS} iterations x ${VUS} VUs, k=10)"
for c in "${COLLS[@]}"; do
  slug=$(echo "${c}" | tr '_' '-')
  k6_run "vec-${slug}" query.js 300 MODE=vector ITERATIONS="${ITERS}" VUS="${VUS}" TOP_K=10 COLLECTIONS="${c}" \
    || die "vector query run failed for ${c}"
done

# ---------------------------------------------------------------- 2. end-to-end latency
info "k6 end-to-end search latency per collection (embedding included)"
for c in "${COLLS[@]}"; do
  slug=$(echo "${c}" | tr '_' '-')
  k6_run "e2e-${slug}" query.js 300 MODE=text ITERATIONS="${ITERS}" VUS="${VUS}" TOP_K=10 COLLECTIONS="${c}" \
    || die "text query run failed for ${c}"
done

# ---------------------------------------------------------------- 3. recall vs exact float32
for target in bench_scalar bench_binary; do
  info "recall@10 for ${target} against exact brute force on bench_float32 (${QUERIES} queries)"
  out=$(kubectl -n rag exec deploy/rag-api -- python cli.py recall --target "${target}" --ref bench_float32 \
        --k 10 --queries "${QUERIES}")
  echo "${out}" | tee "${LOGS_DIR}/${SCENARIO_NAME}/recall-${target}.json"
  echo "${out}" >> "${METRICS_DIR}/recall.jsonl"
done

# ---------------------------------------------------------------- 4. footprint
# NB: du -sb is wrong here. Qdrant preallocates segment files with holes, so apparent size
# (du -b) overstates real usage by ~300x; allocated blocks (du -k) are the number that matters.
info "on-disk footprint per collection (allocated blocks, not sparse apparent size)"
disk_json="${METRICS_DIR}/disk_bytes.json"
{ echo "{"; } > "${disk_json}"
first=1
for c in "${COLLS[@]}"; do
  kb=""
  for pod in qdrant-0 qdrant-1 qdrant-2; do
    val=$(kubectl -n qdrant exec "${pod}" -- sh -c "du -sk /qdrant/storage/collections/${c} 2>/dev/null | cut -f1" 2>/dev/null | tr -d '\r')
    if [[ -n "${val}" && "${val}" -gt 0 ]]; then kb="${val}"; break; fi
  done
  [[ -n "${kb}" ]] || kb=0
  bytes=$(( kb * 1024 ))
  measure "collection_disk_bytes" "${bytes}" "bytes" "{\"collection\":\"${c}\",\"method\":\"du -sk (allocated)\"}"
  [[ ${first} -eq 0 ]] && echo "," >> "${disk_json}"
  printf '  "%s": %s' "${c}" "${bytes}" >> "${disk_json}"
  first=0
done
echo "" >> "${disk_json}"
echo "}" >> "${disk_json}"

obs_start
measure "qdrant_rss_bytes" "$(prom_query 'sum(memory_resident_bytes)')" "bytes" '{"scope":"cluster"}'
measure "qdrant_vectors_total" "$(prom_query 'sum(collection_vectors_total)')" "vectors" '{"scope":"cluster"}'
obs_stop

# ---------------------------------------------------------------- 5. table
python3 - "${TOTAL}" <<'PY' > "${METRICS_DIR}/bench_quant.json"
import json, pathlib, sys, datetime
total = int(sys.argv[1])
m = pathlib.Path("results/metrics")
disk = json.load(open(m / "disk_bytes.json"))
recall = {}
if (m / "recall.jsonl").exists():
    for line in (m / "recall.jsonl").read_text().splitlines():
        if line.strip():
            d = json.loads(line)
            recall[d["target"]] = d
rows = []
for name, label in (("bench_float32", "float32 (baseline)"),
                    ("bench_scalar", "scalar int8"),
                    ("bench_binary", "binary + rescore")):
    slug = name.replace("_", "-")
    vec = json.load(open(m / f"k6-vec-{slug}.json"))["metrics"].get("search_latency_ms", {}).get("values", {})
    e2e = json.load(open(m / f"k6-e2e-{slug}.json"))["metrics"].get("search_latency_ms", {}).get("values", {})
    r = recall.get(name, {})
    rows.append({
        "collection": name, "label": label, "vectors": total, "dim": 384,
        "db_p50_ms": round(vec.get("med", 0), 2) if vec else None,
        "db_p95_ms": round(vec.get("p(95)", 0), 2) if vec else None,
        "db_p99_ms": round(vec.get("p(99)", vec.get("max", 0)), 2) if vec else None,
        "e2e_p50_ms": round(e2e.get("med", 0), 2) if e2e else None,
        "e2e_p95_ms": round(e2e.get("p(95)", 0), 2) if e2e else None,
        "recall_at_10": r.get("recall_at_k"), "recall_min": r.get("recall_min"),
        "disk_bytes": disk.get(name),
        "disk_mb": round(disk.get(name, 0) / 1e6, 2) if disk.get(name) else None,
    })
print(json.dumps({"generated_at": datetime.datetime.utcnow().isoformat() + "Z",
                  "vectors": total, "dim": 384, "top_k": 10, "rows": rows}, indent=2))
PY
cat "${METRICS_DIR}/bench_quant.json"

# ---------------------------------------------------------------- assertions
bin_recall=$(python3 -c "
import json
d={}
for l in open('results/metrics/recall.jsonl'):
    if l.strip():
        x=json.loads(l); d[x['target']]=x  # a re-run supersedes the earlier entry
print(d['bench_binary']['recall_at_k'])")
sca_recall=$(python3 -c "
import json
d={}
for l in open('results/metrics/recall.jsonl'):
    if l.strip():
        x=json.loads(l); d[x['target']]=x
print(d['bench_scalar']['recall_at_k'])")
disk_f32=$(python3 -c "import json;print(json.load(open('results/metrics/disk_bytes.json'))['bench_float32'])")
disk_bin=$(python3 -c "import json;print(json.load(open('results/metrics/disk_bytes.json'))['bench_binary'])")

assert_that "scalar int8 keeps recall@10 >= 0.85 (${sca_recall})" python3 -c "import sys; sys.exit(0 if float('${sca_recall}') >= 0.85 else 1)"
assert_that "binary quantization keeps recall@10 >= 0.75 (${bin_recall})" python3 -c "import sys; sys.exit(0 if float('${bin_recall}') >= 0.75 else 1)"
# Thresholds sit below the noise band on purpose: the synthetic corpus is near-duplicate, so
# top-10 neighbours are near-tied and the mean moves ~0.02 between runs. These are regression
# guards, not targets - see docs/BENCHMARKS.md for the measured values and the caveat.
# Measured finding: Qdrant keeps the original float32 vectors on disk for rescoring, so
# quantization does NOT shrink the on-disk footprint (the win is per-comparison cost and RAM,
# see docs/BENCHMARKS.md). Guard against a config regression (<15% growth) rather than
# asserting a saving that the storage model does not provide.
assert_that "quantization does not blow up disk usage (<15% growth: ${disk_bin} vs ${disk_f32})" \
  python3 -c "import sys; sys.exit(0 if int('${disk_bin}') < int('${disk_f32}') * 1.15 else 1)"

scenario_end PASS
