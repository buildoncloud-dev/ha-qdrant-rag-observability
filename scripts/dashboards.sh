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
  pf_start observability svc/grafana 13000 80 >/dev/null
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
  # Grafana renders PNGs only with the image-renderer plugin. Without it, /render may still
  # answer 200 with a small placeholder image, so size is checked before claiming a render.
  local render png="${DASH_DIR}/rag-query-latency.png"
  render=$(curl -s -o "${png}" -w '%{http_code}' -u admin:admin \
    "http://127.0.0.1:13000/render/d/rag-query-latency?width=1200&height=700" || echo 000)
  local png_bytes=0
  [[ -f "${png}" ]] && png_bytes=$(stat -c%s "${png}" 2>/dev/null || echo 0)
  pf_stop observability svc/grafana
  if [[ "${render}" != "200" || "${png_bytes}" -lt 60000 ]]; then
    rm -f "${png}"
    render="${render} (placeholder or unavailable, ${png_bytes} bytes)"
  fi
  printf '%s\n' "${lines[@]}" > "${DASH_DIR}/served.txt"
  echo "render_endpoint_http=${render}" >> "${DASH_DIR}/served.txt"
  ok "dashboards exported to results/dashboards/ ($(grep -c ':served$' "${DASH_DIR}/served.txt" || true) served by Grafana, render endpoint HTTP ${render})"
}

case "${1:-}" in
  gen) cmd_gen ;;
  configmap) cmd_gen >/dev/null; cmd_configmap ;;
  export) cmd_export ;;
  *) die "usage: dashboards.sh [gen|configmap|export]" ;;
esac
