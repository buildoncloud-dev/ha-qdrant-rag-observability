#!/usr/bin/env bash
# Benchmark collection shells: 3 shards x 2 replicas, on-disk vectors, three quantization modes.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cmd_ensure() {
  kubectl -n rag rollout status deploy/rag-api --timeout=120s >/dev/null 2>&1 \
    || die "rag-api is not ready - run 'make up' first"
  local out
  out=$(kubectl -n rag exec deploy/rag-api -- python cli.py create-bench-collections ${FORCE:+--recreate} 2>&1) \
    || die "could not create benchmark collections: ${out}"
  echo "${out}"
  ok "benchmark collections present (bench_float32, bench_scalar, bench_binary)"
}

cmd_drop() {
  kubectl -n rag exec deploy/rag-api -- python - <<'PY'
import httpx, config
with httpx.Client(base_url=config.QDRANT_URL, timeout=30) as c:
    for name in ("bench_float32", "bench_scalar", "bench_binary"):
        r = c.delete(f"/collections/{name}")
        print(name, r.status_code)
PY
}

case "${1:-ensure}" in
  ensure) cmd_ensure ;;
  drop) cmd_drop ;;
  *) die "usage: collections.sh [ensure|drop]" ;;
esac
