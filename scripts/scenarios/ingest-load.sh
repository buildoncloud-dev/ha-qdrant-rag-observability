#!/usr/bin/env bash
# 02 - ingest load: 50k documents fanned out to all three benchmark collections via k6.
source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
set -o pipefail
scenario_begin ingest-load

TOTAL="${TOTAL_DOCS:-50000}"
BATCH="${BATCH:-64}"
VUS="${VUS:-8}"

info "ingesting ${TOTAL} docs (batch ${BATCH}, ${VUS} VUs) into bench_float32, bench_scalar, bench_binary"
start=$(now_ms)
k6_run ingest ingest.js 900 TOTAL_DOCS="${TOTAL}" BATCH="${BATCH}" VUS="${VUS}" \
  TARGETS=bench_float32,bench_scalar,bench_binary || die "k6 ingest job failed (see logs)"
elapsed=$(( $(now_ms) - start ))

http_failed=$(k6_metric "${METRICS_DIR}/k6-ingest.json" http_req_failed rate)
iterations=$(k6_metric "${METRICS_DIR}/k6-ingest.json" iterations count)
p95=$(k6_metric "${METRICS_DIR}/k6-ingest.json" http_req_duration "p(95)")
docs_per_s=$(awk -v n="${TOTAL}" -v ms="${elapsed}" 'BEGIN{printf "%.1f", n/(ms/1000)}')

assert_eq "k6 ingest job completed every batch" "$(python3 -c "print(1 if int(float('${iterations}'))>=int((${TOTAL}+${BATCH}-1)/${BATCH}) else 0)")" "1"
assert_that "failed ingest requests under 1% (${http_failed})" python3 -c "import sys; sys.exit(0 if float('${http_failed}' or 1) < 0.01 else 1)"

for c in bench_float32 bench_scalar bench_binary; do
  ok_count=0
  cnt=0
  for _ in $(seq 1 90); do
    cnt=$(qdrant_count "${c}")
    if [[ "${cnt:-0}" -ge "${TOTAL}" ]]; then ok_count=1; break; fi
    sleep 2
  done
  assert_eq "${c}: ${TOTAL} points present" "${ok_count}" "1"
  measure "ingested_points" "${cnt:-0}" "points" "{\"collection\":\"${c}\"}"
done

measure "ingest_docs_per_second" "${docs_per_s}" "docs/s"
measure "ingest_p95_ms" "${p95:-0}" "ms"
measure "ingest_wall_seconds" "$(awk -v ms="${elapsed}" 'BEGIN{printf "%.1f", ms/1000}')" "s"

# ingestion is async: assert the collections actually finished indexing, not just accepted writes
for c in bench_float32 bench_scalar bench_binary; do
  status=$(qdrant_json "/collections/${c}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["status"])')
  assert_eq "${c}: optimiser finished (green)" "${status}" "green"
done

scenario_end PASS
