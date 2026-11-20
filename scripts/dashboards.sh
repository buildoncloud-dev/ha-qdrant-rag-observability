#!/usr/bin/env bash
# Regenerate + ship Grafana dashboards, export them as evidence.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DASH_DIR_REPO="${REPO_ROOT}/manifests/grafana/dashboards"

cmd_gen() {
  python3 "${REPO_ROOT}/scripts/gen_dashboards.py"
  ok "dashboard JSON regenerated"
}

cmd_configmap() {
  [[ -d "${DASH_DIR_REPO}" ]] || { mkdir -p "${DASH_DIR_REPO}"; python3 "${REPO_ROOT}/scripts/gen_dashboards.py" >/dev/null; }
  kubectl -n observability create configmap grafana-dashboards \
    --from-file="${DASH_DIR_REPO}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  ok "grafana-dashboards ConfigMap applied ($(ls "${DASH_DIR_REPO}"/*.json | wc -l | tr -d ' ') dashboards)"
}

# Export: JSON evidence always; PNG only if a renderer is available.
cmd_export() {
  ensure_results
  mkdir -p "${DASH_DIR}"
  cp "${DASH_DIR_REPO}"/*.json "${DASH_DIR}/"
  local uid status lines=()
  if ! kubectl -n observability get svc grafana >/dev/null 2>&1; then
    warn "grafana not installed - dashboards exported as JSON only"
    return 0
  fi
  local pid; pid=$(pf_start observability svc/grafana 13000 80)
  sleep 2
  for f in "${DASH_DIR_REPO}"/*.json; do
    uid=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['uid'])" "$f")
    status=$(curl -s -o /tmp/dash.json -w '%{http_code}' -u admin:admin "http://127.0.0.1:13000/api/dashboards/uid/${uid}")
    if [[ "${status}" == "200" ]]; then
      lines+=("${uid}:served")
    else
      lines+=("${uid}:HTTP${status}")
    fi
  done
  # Grafana renders PNGs only with the image-renderer plugin, which this stack does not ship.
  local render
  render=$(curl -s -o /dev/null -w '%{http_code}' -u admin:admin \
    "http://127.0.0.1:13000/render/d-solo/rag-query-latency?panelId=5&width=800&height=300" || echo 000)
  pf_stop observability svc/grafana
  printf '%s\n' "${lines[@]}" > "${DASH_DIR}/served.txt"
  echo "render_endpoint_http=${render}" >> "${DASH_DIR}/served.txt"
  if [[ "${render}" == "200" ]]; then
    curl -s -u admin:admin "http://127.0.0.1:13000/render/d/rag-query-latency?width=1400&height=900" -o "${DASH_DIR}/rag-query-latency.png" || true
  fi
  ok "dashboards exported to results/dashboards/ ($(grep -c ':served$' "${DASH_DIR}/served.txt" || true) served by Grafana, render endpoint HTTP ${render})"
}

case "${1:-}" in
  gen) cmd_gen ;;
  configmap) cmd_gen >/dev/null; cmd_configmap ;;
  export) cmd_export ;;
  *) die "usage: dashboards.sh [gen|configmap|export]" ;;
esac
