#!/usr/bin/env bash
# Application layer: k6 script ConfigMap, embedding + RAG API deployments.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

K6_CM="k6-scripts"

cmd_k6_configmap() {
  kubectl -n rag create configmap "${K6_CM}" \
    --from-file=lib.js=src/loadgen/lib.js \
    --from-file=ingest.js=src/loadgen/ingest.js \
    --from-file=query.js=src/loadgen/query.js \
    --from-file=resilience.js=src/loadgen/resilience.js \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  ok "k6 scripts ConfigMap updated"
}

app_ready() {
  [[ "$(kubectl -n rag get deploy embedding -o jsonpath='{.status.availableReplicas}' 2>/dev/null)" -ge 2 ]] &&
  [[ "$(kubectl -n rag get deploy rag-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null)" -ge 2 ]]
}

cmd_ensure() {
  kubectl apply -f "${REPO_ROOT}/manifests/namespaces.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/app/embedding.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/app/rag-api.yaml" >/dev/null
  cmd_k6_configmap

  if app_ready; then
    ok "application already rolled out (2x embedding, 2x rag-api)"
  else
    kubectl -n rag rollout status deploy/embedding --timeout=240s || die "embedding rollout failed"
    kubectl -n rag rollout status deploy/rag-api --timeout=180s || die "rag-api rollout failed"
  fi

  # assert the embedding provider is the ONNX model and not the fallback
  local provider
  provider=$(kubectl -n rag exec deploy/rag-api -- python - <<'PY' 2>/dev/null
import json, urllib.request
print(json.load(urllib.request.urlopen("http://embedding.rag.svc.cluster.local:8080/healthz", timeout=5))["provider"])
PY
)
  provider=$(echo "${provider}" | tr -d '\r' | tail -1)
  if [[ "${provider}" == "onnx" ]]; then
    ok "embedding provider: onnx (MiniLM-L6-v2, 384d)"
  else
    warn "embedding provider is '${provider}' - model files missing in the image?"
  fi
}

cmd_delete() { kubectl -n rag delete deploy embedding rag-api --ignore-not-found >/dev/null 2>&1 || true; }

case "${1:-ensure}" in
  ensure) cmd_ensure ;;
  k6-configmap) cmd_k6_configmap ;;
  delete) cmd_delete ;;
  *) die "usage: app.sh [ensure|k6-configmap|delete]" ;;
esac
