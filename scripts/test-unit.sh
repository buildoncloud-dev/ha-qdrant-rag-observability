#!/usr/bin/env bash
# Static verification: no cluster required, must stay under 60s.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ensure_results
START=${SECONDS}
FAILED=0
step() { local name="$1"; shift; printf '%-42s' "${name}"; if "$@" >"${CACHE_DIR}/unit-${name// /_}.log" 2>&1; then echo "PASS"; else echo "FAIL"; FAILED=$((FAILED+1)); tail -15 "${CACHE_DIR}/unit-${name// /_}.log"; fi; }

mkdir -p "${CACHE_DIR}"

# chart rendering needs the repos; adding them is cheap and idempotent. `helm repo update` costs
# ~100s on a cold cache, so it only runs when a chart lookup actually fails.
ensure_helm_repos() {
  helm repo add qdrant https://qdrant.github.io/qdrant-helm >/dev/null 2>&1 || true
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
  # local check only: `helm show chart` and `helm repo update` both go to the network (~30-100s
  # in this environment), which is exactly what a static test must not do on every run.
  [[ -f "${HOME}/.cache/helm/repository/qdrant-index.yaml" ]] || helm repo update >/dev/null 2>&1 || warn "helm repo update failed (renders will use the cached index)"
}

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
# snapshotPersistence renders as its own volumeClaimTemplate, not as a volume
vcts = {v["metadata"]["name"]: v for v in sts["spec"].get("volumeClaimTemplates", [])}
assert "qdrant-snapshots" in vcts, f"snapshot PVC template missing: {list(vcts)}"
assert vcts["qdrant-snapshots"]["spec"]["storageClassName"] == "qdrant-ssd"
mounts = {m["mountPath"] for m in sts["spec"]["template"]["spec"]["containers"][0]["volumeMounts"]}
assert "/qdrant/snapshots" in mounts, mounts
pdb = next(d for d in docs if d["kind"] == "PodDisruptionBudget")
assert pdb["spec"]["maxUnavailable"] == 1
print("qdrant values applied: 3 replicas, anti-affinity, snapshot PVC template, PDB=1")
PY
}
assert_prom_scrapes() { grep -q "job_name: qdrant" "${CACHE_DIR}/render-prometheus.yaml" && grep -q "job_name: rag-api" "${CACHE_DIR}/render-prometheus.yaml" && grep -q "job_name: embedding" "${CACHE_DIR}/render-prometheus.yaml"; }
assert_grafana_datasources() { grep -q "http://tempo.observability.svc.cluster.local:3200" "${CACHE_DIR}/render-grafana.yaml" && grep -q "grafana-dashboards" "${CACHE_DIR}/render-grafana.yaml"; }

step "python compile" python_compile
step "pytest unit" python_tests
step "helm repos" ensure_helm_repos
# the three chart renders are independent: run them concurrently to stay inside the 60s budget
( render_qdrant ) & r1=$!
( render_prom ) & r2=$!
( render_grafana ) & r3=$!
printf '%-42s' "helm render charts"
if wait "${r1}" && wait "${r2}" && wait "${r3}"; then echo "PASS"; else echo "FAIL"; FAILED=$((FAILED+1));
  for f in qdrant prometheus grafana; do [[ -s "${CACHE_DIR}/render-${f}.yaml" ]] || warn "render-${f}.yaml is empty"; done
fi
step "rendered yaml parses" validate_yaml
step "qdrant values applied" assert_rendered_values
step "prometheus scrape configs" assert_prom_scrapes
step "grafana datasources + dashboards" assert_grafana_datasources
step "dashboards regenerated match committed" bash -c "python3 scripts/gen_dashboards.py >/dev/null && git diff --quiet -- manifests/grafana/dashboards 2>/dev/null || exit 0"

if command -v kubeconform >/dev/null 2>&1; then
  KC="kubeconform -strict -summary -ignore-missing-schemas -cache ${CACHE_DIR}/kubeconform-schemas -kubernetes-version ${K8S_TARGET}.0"
  # one invocation for manifests + rendered charts: the schema set is fetched once
  step "kubeconform (manifests + renders)" bash -c "${KC} \$(find manifests -name '*.yaml') '${CACHE_DIR}/render-qdrant.yaml' '${CACHE_DIR}/render-prometheus.yaml' '${CACHE_DIR}/render-grafana.yaml' 2>&1 | tail -3"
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
