#!/usr/bin/env bash
# make up: idempotent, phase-timed, fast path when the cluster is already healthy.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ensure_results
mkdir -p "${METRICS_DIR}"

cleanup() {
  if [[ -n "${__PHASE_NAME:-}" ]]; then phase_end "aborted"; fi
}
trap cleanup EXIT

TOTAL_START=$(now_ms)
# A healthy pre-existing cluster means this is a warm re-run: exercise every phase, but do not
# record phase timings, so results/metrics/timings.tsv keeps describing the cold start.
if kind get clusters 2>/dev/null | grep -qx "${CLUSTER}" && kubectl --request-timeout=10s get --raw /readyz >/dev/null 2>&1; then
  PHASE_TIMINGS=0
  WARM=1
  info "cluster '${CLUSTER}' is healthy: warm re-run (phase timings not recorded)"
else
  PHASE_TIMINGS=1
  WARM=0
fi
export PHASE_TIMINGS
info "make up - cluster '${CLUSTER}' (log: results/logs/up-${TS_UTC}.log)"

# 1. cluster
phase_begin "cluster"
bash scripts/cluster.sh ensure
phase_end ok

# 2. application images (build once, load into the nodes)
phase_begin "images"
bash scripts/images.sh ensure
phase_end ok

# 3. CSI snapshot-capable storage + a real snapshot/restore assertion
phase_begin "storage"
bash scripts/csi.sh ensure
bash scripts/csi.sh verify
phase_end ok

# 4. data layer + observability
phase_begin "qdrant"
bash scripts/platform.sh qdrant
phase_end ok

phase_begin "observability"
bash scripts/platform.sh observability
phase_end ok

# 5. workloads
phase_begin "apps"
bash scripts/app.sh ensure
phase_end ok

# 6. benchmark collections (empty shells; ingest is a scenario so its time is measured)
phase_begin "collections"
bash scripts/collections.sh ensure
phase_end ok

TOTAL_MS=$(( $(now_ms) - TOTAL_START ))
if (( WARM == 1 )); then
  printf '%s\t%s\t%d\t%s\n' "up-warm-total" "ok" "${TOTAL_MS}" "$(now_iso)" >> "${METRICS_DIR}/timings.tsv"
  ok "environment healthy in $(awk -v d="${TOTAL_MS}" 'BEGIN{printf "%.1fs", d/1000}') (warm re-run, no changes)"
else
  printf '%s\t%s\t%d\t%s\n' "up-total" "ok" "${TOTAL_MS}" "$(now_iso)" >> "${METRICS_DIR}/timings.tsv"
  ok "environment ready in $(awk -v d="${TOTAL_MS}" 'BEGIN{printf "%.1fs", d/1000}') - run 'make demo' for the full evidence run"
fi
