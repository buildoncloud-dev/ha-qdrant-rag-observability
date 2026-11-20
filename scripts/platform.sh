#!/usr/bin/env bash
# Data layer + observability stack. Every step is a no-op when it is already healthy.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ensure_repos() {
  helm repo add qdrant https://qdrant.github.io/qdrant-helm >/dev/null 2>&1 || true
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
  if [[ ! -f "${CACHE_DIR}/helm-repos.stamp" ]] || [[ -n "$(find "${CACHE_DIR}/helm-repos.stamp" -mmin +120 2>/dev/null)" ]]; then
    helm repo update >/dev/null 2>&1 || warn "helm repo update failed (using cached index)"
    mkdir -p "${CACHE_DIR}" && touch "${CACHE_DIR}/helm-repos.stamp"
  fi
}

release_ready() { # release_ready <ns> <name>
  [[ "$(helm -n "$1" status "$2" -o json 2>/dev/null | jq -r '.info.status' 2>/dev/null)" == "deployed" ]]
}

install_release() { # install_release <ns> <name> <chart> <version> <values> [timeout]
  local ns="$1" name="$2" chart="$3" version="$4" values="$5" timeout="${6:-300s}"
  local status
  status=$(helm -n "${ns}" status "${name}" -o json 2>/dev/null | jq -r '.info.status // empty' 2>/dev/null || true)
  case "${status}" in
    deployed)
      ok "helm release ${ns}/${name} already deployed"
      return 0 ;;
    pending-install|pending-upgrade|pending-rollback|failed|uninstalling)
      # a previously interrupted run leaves the release locked: clear it, do not hang
      warn "helm release ${ns}/${name} is '${status}' - uninstalling before retry"
      helm -n "${ns}" uninstall "${name}" --wait --timeout 120s >/dev/null 2>&1 || true ;;
  esac
  info "helm install ${ns}/${name} (${chart} ${version})"
  helm upgrade --install "${name}" "${chart}" --version "${version}" \
    --namespace "${ns}" --create-namespace \
    --values "${values}" --wait --timeout "${timeout}" --atomic
}

qdrant_ready() {
  [[ "$(kubectl -n qdrant get sts qdrant -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == "3" ]]
}

cmd_qdrant() {
  install_release qdrant qdrant qdrant/qdrant "${QDRANT_CHART_VERSION}" "${REPO_ROOT}/helm/qdrant-values.yaml" 420s
  wait_until 180 "qdrant 3/3 ready" qdrant_ready || die "qdrant did not reach 3/3 ready: $(kubectl -n qdrant get pods 2>&1 | tr '\n' ';')"
  kubectl -n qdrant get pods -o wide
  # the PDB and the anti-affinity are the whole point: assert them, do not assume them
  [[ "$(kubectl -n qdrant get pdb qdrant -o jsonpath='{.spec.maxUnavailable}' 2>/dev/null)" == "1" ]] \
    || die "Qdrant PDB missing or wrong"
  local nodes
  nodes=$(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\n' | sort -u | wc -l)
  [[ "${nodes}" -eq 3 ]] || die "qdrant pods are not spread over 3 nodes (got ${nodes})"
  ok "qdrant: 3 replicas on ${nodes} nodes, PDB maxUnavailable=1"
}

cmd_observability() {
  kubectl apply -f "${REPO_ROOT}/manifests/namespaces.yaml" >/dev/null
  # traces backend + collector first: the apps need the OTLP endpoint at startup
  kubectl apply -f "${REPO_ROOT}/manifests/observability/tempo.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/observability/otel-collector.yaml" >/dev/null
  kubectl -n observability rollout status deploy/tempo --timeout=180s
  kubectl -n observability rollout status deploy/otel-collector --timeout=180s

  bash "${REPO_ROOT}/scripts/dashboards.sh" configmap >/dev/null

  # Prometheus and Grafana are independent releases, but helm's shared repo cache is not
  # concurrency-safe (parallel installs produced "unexpected EOF"); installs are serialized.
  install_release observability prometheus prometheus-community/prometheus "${PROMETHEUS_CHART_VERSION}" \
    "${REPO_ROOT}/helm/prometheus-values.yaml" 300s
  install_release observability grafana grafana/grafana "${GRAFANA_CHART_VERSION}" \
    "${REPO_ROOT}/helm/grafana-values.yaml" 300s

  wait_until 120 "prometheus-server ready" bash -c \
    "[[ \"\$(kubectl -n observability get deploy prometheus-server -o jsonpath='{.status.availableReplicas}' 2>/dev/null)\" -ge 1 ]]" \
    || die "prometheus-server not available"
  ok "observability stack ready (prometheus + grafana + tempo + otel-collector)"
}

case "${1:-all}" in
  all)
    ensure_repos
    kubectl apply -f "${REPO_ROOT}/manifests/namespaces.yaml" >/dev/null
    cmd_qdrant
    cmd_observability
    ;;
  qdrant) ensure_repos; cmd_qdrant ;;
  observability) ensure_repos; cmd_observability ;;
  *) die "usage: platform.sh [all|qdrant|observability]" ;;
esac
