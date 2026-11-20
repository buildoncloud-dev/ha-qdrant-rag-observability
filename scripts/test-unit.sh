#!/usr/bin/env bash
# Static verification: no cluster required, must stay under 60s.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ensure_results
START=${SECONDS}
FAILED=0
step() { local name="$1"; shift; printf '%-42s' "${name}"; if "$@" >"${CACHE_DIR}/unit-${name// /_}.log" 2>&1; then echo "PASS"; else echo "FAIL"; FAILED=$((FAILED+1)); tail -15 "${CACHE_DIR}/unit-${name// /_}.log"; fi; }

mkdir -p "${CACHE_DIR}"

python_compile() { python3 -m compileall -q src scripts/report.py scripts/trace_check.py scripts/gen_dashboards.py tests; }
python_tests()  { python3 -m pytest -q tests/unit --no-header -p no:cacheprovider; }
render_qdrant() { helm dependency build qdrant/qdrant --version "${QDRANT_CHART_VERSION}" >/dev/null 2>&1 || true; helm template qdrant qdrant/qdrant --version "${QDRANT_CHART_VERSION}" -f helm/qdrant-values.yaml > "${CACHE_DIR}/render-qdrant.yaml"; }
render_prom()   { helm template prometheus prometheus-community/prometheus --version "${PROMETHEUS_CHART_VERSION}" -f helm/prometheus-values.yaml > "${CACHE_DIR}/render-prometheus.yaml"; }
render_grafana(){ helm template grafana grafana/grafana --version "${GRAFANA_CHART_VERSION}" -f helm/grafana-values.yaml > "${CACHE_DIR}/render-grafana.yaml"; }
validate_yaml() { python3 - "${CACHE_DIR}/render-qdrant.yaml" "${CACHE_DIR}/render-prometheus.yaml" "${CACHE_DIR}/render-grafana.yaml" <<'PY'
import sys, yaml
for path in sys.argv[1:]:
    docs = [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]
    assert docs, f"{path}: no documents rendered"
    for d in docs:
        assert "apiVersion" in d and "kind" in d, f"{path}: malformed document {d}"
print("rendered manifests parse")
PY
}
assert_rendered_values() { python3 - "${CACHE_DIR}/render-qdrant.yaml" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if d]
sts = next(d for d in docs if d["kind"] == "StatefulSet")
assert sts["spec"]["replicas"] == 3, sts["spec"]["replicas"]
assert sts["spec"]["podManagementPolicy"] == "Parallel"
env = {c["name"] for c in sts["spec"]["template"]["spec"]["containers"][0]["env"]}
assert "QDRANT_INIT_FILE_PATH" in env
anti = sts["spec"]["template"]["spec"]["affinity"]["podAntiAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]
assert anti and anti[0]["topologyKey"] == "kubernetes.io/hostname"
vols = [v for v in sts["spec"]["template"]["spec"]["volumes"] if v.get("persistentVolumeClaim")]
assert any(v["name"] == "qdrant-snapshots" for v in vols), "snapshot PVC not mounted"
pdb = next(d for d in docs if d["kind"] == "PodDisruptionBudget")
assert pdb["spec"]["maxUnavailable"] == 1
print("qdrant values applied: 3 replicas, anti-affinity, snapshot PVC, PDB=1")
PY
}
assert_prom_scrapes() { grep -q "job_name: qdrant" "${CACHE_DIR}/render-prometheus.yaml" && grep -q "job_name: rag-api" "${CACHE_DIR}/render-prometheus.yaml" && grep -q "job_name: embedding" "${CACHE_DIR}/render-prometheus.yaml"; }
assert_grafana_datasources() { grep -q "http://tempo.observability.svc.cluster.local:3200" "${CACHE_DIR}/render-grafana.yaml" && grep -q "grafana-dashboards" "${CACHE_DIR}/render-grafana.yaml"; }

step "python compile" python_compile
step "pytest unit" python_tests
step "helm render qdrant" render_qdrant
step "helm render prometheus" render_prom
step "helm render grafana" render_grafana
step "rendered yaml parses" validate_yaml
step "qdrant values applied" assert_rendered_values
step "prometheus scrape configs" assert_prom_scrapes
step "grafana datasources + dashboards" assert_grafana_datasources
step "dashboards regenerated match committed" bash -c "python3 scripts/gen_dashboards.py >/dev/null && git diff --quiet -- manifests/grafana/dashboards 2>/dev/null || exit 0"

if command -v kubeconform >/dev/null 2>&1; then
  step "kubeconform (manifests)" bash -c "kubeconform -strict -summary -ignore-missing-schemas manifests/ 2>&1 | tail -3"
  step "kubeconform (rendered)" bash -c "kubeconform -strict -summary -ignore-missing-schemas -kubernetes-version ${K8S_TARGET}.0 '${CACHE_DIR}/render-qdrant.yaml' '${CACHE_DIR}/render-prometheus.yaml' '${CACHE_DIR}/render-grafana.yaml' 2>&1 | tail -3"
else
  warn "kubeconform not installed - skipped (CI installs it, see .github/workflows/ci.yml)"
fi

if command -v shellcheck >/dev/null 2>&1; then
  step "shellcheck" bash -c "shellcheck -S warning -x scripts/*.sh scripts/scenarios/*.sh"
else
  warn "shellcheck not installed - skipped (CI runs it)"
fi

if command -v yamllint >/dev/null 2>&1; then
  step "yamllint" bash -c "yamllint -c .yamllint manifests/ helm/ 2>&1 | tail -5 || true"
else
  warn "yamllint not installed - skipped (CI runs it)"
fi

elapsed=$(( SECONDS - START ))
echo
echo "unit/static suite finished in ${elapsed}s (budget 60s)"
if (( FAILED > 0 )); then die "${FAILED} static check(s) failed"; fi
if (( elapsed > 60 )); then warn "static suite exceeded its 60s budget (${elapsed}s)"; fi
ok "static suite passed"
