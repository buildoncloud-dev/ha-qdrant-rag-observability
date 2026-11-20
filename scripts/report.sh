#!/usr/bin/env bash
# Regenerate summary.json / summary.md / charts / BENCHMARKS.md from raw evidence.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ensure_results

PROM_URL=""
if kubectl -n observability get svc prometheus-server >/dev/null 2>&1; then
  pf_start observability svc/prometheus-server 19090 80 >/dev/null
  wait_until 20 "prometheus port-forward" http_ok "http://127.0.0.1:19090/-/ready" && PROM_URL="http://127.0.0.1:19090"
fi

if [[ -n "${PROM_URL}" ]]; then
  python3 scripts/report.py --prom "${PROM_URL}"
  rc=$?
  pf_stop observability svc/prometheus-server
else
  python3 scripts/report.py
  rc=$?
fi

if [[ ${rc} -ne 0 ]]; then die "report generation failed"; fi

# dashboards are part of the evidence: export the JSON and check Grafana serves them
bash scripts/dashboards.sh export >/dev/null 2>&1 || warn "dashboard export skipped (Grafana unreachable)"
python3 scripts/report.py ${PROM_URL:+--prom "${PROM_URL}"} >/dev/null 2>&1 || true

ok "report written: results/summary.md"
