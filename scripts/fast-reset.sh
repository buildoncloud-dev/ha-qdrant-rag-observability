#!/usr/bin/env bash
# Reset application + benchmark state without recreating the cluster (target: < 30s).
# Keeps: cluster, images, platform charts, dashboards. Drops: k6 jobs, bench data, restore artefacts.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

start=$(now_ms)
info "fast reset: dropping benchmark state (cluster stays up)"

for job in $(kubectl -n rag get jobs -o name 2>/dev/null | grep 'job.batch/k6-' || true); do
  kubectl -n rag delete "${job}" --wait=false >/dev/null 2>&1 || true
done
kubectl -n qdrant delete job restore-snapshot --ignore-not-found --wait=false >/dev/null 2>&1 || true

bash scripts/collections.sh drop >/dev/null 2>&1 || warn "could not drop collections (cluster not up?)"
FORCE=1 bash scripts/collections.sh ensure >/dev/null || die "could not recreate benchmark collections"

kubectl -n qdrant delete volumesnapshot --all --wait=false >/dev/null 2>&1 || true
kubectl -n qdrant delete pvc qdrant-restored --ignore-not-found --wait=false >/dev/null 2>&1 || true

# restart the app so in-process recall-proxy counters and caches start clean
kubectl -n rag rollout restart deploy/rag-api >/dev/null 2>&1 || true
kubectl -n rag rollout status deploy/rag-api --timeout=120s >/dev/null 2>&1 || true

elapsed=$(( $(now_ms) - start ))
printf '%s\t%s\t%d\t%s\n' "fast-reset" "ok" "${elapsed}" "$(now_iso)" >> "${METRICS_DIR}/timings.tsv"
ok "fast reset done in $(awk -v ms="${elapsed}" 'BEGIN{printf "%.1fs", ms/1000}') - collections are empty and ready"
