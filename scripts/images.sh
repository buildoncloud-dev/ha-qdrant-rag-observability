#!/usr/bin/env bash
# Build the two application images and load them into the kind nodes (no registry needed).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

images_present() {
  docker image inspect "${EMBED_IMAGE}" >/dev/null 2>&1 &&
  docker image inspect "${RAG_API_IMAGE}" >/dev/null 2>&1 &&
  [[ "$(kind get nodes --name "${CLUSTER}" 2>/dev/null | wc -l)" -ge 1 ]] &&
  docker exec "$(kind get nodes --name "${CLUSTER}" | head -1)" crictl images -q 2>/dev/null | grep -q . >/dev/null 2>&1
}

cmd_build() { # build only
  info "building ${EMBED_IMAGE} (ONNX MiniLM-L6-v2, pinned revision ${EMBED_MODEL_REVISION:0:8})"
  docker build -q \
    --build-arg MODEL_ID="${EMBED_MODEL_ID}" \
    --build-arg MODEL_REVISION="${EMBED_MODEL_REVISION}" \
    --build-arg EMBED_DIM="${EMBED_DIM}" \
    -t "${EMBED_IMAGE}" src/embedding

  info "building ${RAG_API_IMAGE}"
  docker build -q -t "${RAG_API_IMAGE}" src/rag
}

cmd_load() {
  info "loading images into kind cluster '${CLUSTER}'"
  kind load docker-image --name "${CLUSTER}" "${EMBED_IMAGE}" "${RAG_API_IMAGE}"
}

cmd_ensure() {
  local rebuild=0
  for img in "${EMBED_IMAGE}" "${RAG_API_IMAGE}"; do
    docker image inspect "${img}" >/dev/null 2>&1 || rebuild=1
  done
  if (( rebuild == 1 )); then
    cmd_build
  else
    ok "application images already built"
  fi

  # is the image already inside the nodes?
  local node="${CLUSTER}-worker"
  if docker exec "${node}" crictl inspecti "${RAG_API_IMAGE}" >/dev/null 2>&1; then
    ok "images already loaded into the cluster"
  else
    cmd_load
  fi
}

case "${1:-ensure}" in
  ensure) cmd_ensure ;;
  build) cmd_build ;;
  load) cmd_load ;;
  *) die "usage: images.sh [ensure|build|load]" ;;
esac
