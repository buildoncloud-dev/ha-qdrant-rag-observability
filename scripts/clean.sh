#!/usr/bin/env bash
# clean       -> delete the cluster, keep results/
# clean-all   -> also delete local images, caches and results/
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cmd_cluster() {
  bash scripts/cluster.sh delete
  rm -f "${CACHE_DIR}"/pf_*.pid 2>/dev/null || true
  ok "cluster removed; evidence kept in results/"
}

cmd_all() {
  bash scripts/cluster.sh delete
  for img in "${EMBED_IMAGE}" "${RAG_API_IMAGE}"; do
    docker image rm -f "${img}" >/dev/null 2>&1 || true
  done
  rm -rf "${CACHE_DIR}" "${RESULTS_DIR}"
  ok "cluster, images, caches and results/ removed"
}

case "${1:-cluster}" in
  cluster) cmd_cluster ;;
  all) cmd_all ;;
  *) die "usage: clean.sh [cluster|all]" ;;
esac
