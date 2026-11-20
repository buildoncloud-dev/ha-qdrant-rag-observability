#!/usr/bin/env bash
# Helpers shared by every scenario under scripts/scenarios/.
# A scenario must: assert something, write measurements, and never leave the cluster dirty.
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

SCENARIO_NAME="${SCENARIO_NAME:-$(basename "$0" .sh)}"
SCENARIO_STATUS_FILE="${METRICS_DIR}/scenarios.jsonl"
declare -a ASSERTIONS=()
FAILURES=0

scenario_begin() {
  ensure_results
  SCENARIO_NAME="$1"
  SCENARIO_START_MS="$(now_ms)"
  SCENARIO_START_ISO="$(now_iso)"
  info "scenario ${SCENARIO_NAME} - started ${SCENARIO_START_ISO}"
  record_event "${SCENARIO_NAME}" start
  snapshot_state before
  trap 'scenario_abort' ERR
}

scenario_abort() {
  local line="${1:-?}"
  warn "scenario ${SCENARIO_NAME} hit an unexpected error at line ${line}"
  scenario_end "FAIL" "unexpected error (line ${line})"
  exit 1
}

# assert_that <description> <command...>
assert_that() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    ASSERTIONS+=("PASS|${desc}")
    ok "assert: ${desc}"
  else
    ASSERTIONS+=("FAIL|${desc}")
    FAILURES=$((FAILURES + 1))
    warn "assert FAILED: ${desc}"
  fi
}

assert_eq() { local desc="$1" got="$2" want="$3"; assert_that "${desc} (got '${got}', want '${want}')" test "${got}" = "${want}"; }
assert_ge() { local desc="$1" got="$2" want="$3"; assert_that "${desc} (got '${got}', want >= ${want})" test "${got}" -ge "${want}" 2>/dev/null; }
assert_lt() { local desc="$1" got="$2" want="$3"; assert_that "${desc} (got '${got}', want < ${want})" test "${got}" -lt "${want}" 2>/dev/null; }

# measure <metric> <value> [unit] [extra json]
measure() {
  local metric="$1" value="$2" unit="${3:-}" extra="${4:-{\}}"
  ensure_results
  printf '{"scenario":"%s","metric":"%s","value":%s,"unit":"%s","extra":%s,"ts":"%s"}\n' \
    "${SCENARIO_NAME}" "${metric}" "${value}" "${unit}" "${extra}" "$(now_iso)" >> "${METRICS_DIR}/measurements.jsonl"
}

snapshot_state() { # snapshot_state <before|after>
  local when="$1" dir="${LOGS_DIR}/${SCENARIO_NAME}"
  mkdir -p "${dir}"
  {
    echo "# kubectl get pods -A @ ${when} $(now_iso)"
    kubectl get pods -A -o wide 2>&1 | sed -E "s#${HOME}#~#g"
    echo
    echo "# qdrant pods @ ${when}"
    kubectl -n qdrant get pods -o wide 2>&1
    echo
    echo "# pdb @ ${when}"
    kubectl -n qdrant get pdb 2>&1
    echo
    echo "# events @ ${when}"
    kubectl get events -A --sort-by=.lastTimestamp 2>&1 | tail -40
  } > "${dir}/${when}.txt" 2>&1
}

scenario_end() { # scenario_end <PASS|FAIL> [reason]
  local status="$1" reason="${2:-}" end_ms dur passed=0 failed=0 a
  end_ms="$(now_ms)"; dur=$(( end_ms - SCENARIO_START_MS ))
  for a in "${ASSERTIONS[@]:-}"; do
    [[ "${a}" == PASS* ]] && passed=$((passed + 1))
    [[ "${a}" == FAIL* ]] && failed=$((failed + 1))
  done
  snapshot_state after
  if [[ "${status}" == "PASS" ]] && (( FAILURES > 0 )); then status="FAIL"; fi

  python3 - "${SCENARIO_NAME}" "${status}" "${dur}" "${SCENARIO_START_ISO}" "${passed}" "${failed}" "${reason}" <<'PY' >> "${SCENARIO_STATUS_FILE}"
import json, sys
name, status, dur, started, passed, failed, reason = sys.argv[1:8]
print(json.dumps({
    "scenario": name, "status": status, "duration_ms": int(dur), "started_at": started,
    "assertions_passed": int(passed), "assertions_failed": int(failed), "reason": reason,
}, separators=(",", ":")))
PY
  record_event "${SCENARIO_NAME}" end "${status} in ${dur}ms"
  printf '%s\n' "${ASSERTIONS[@]:-}" > "${LOGS_DIR}/${SCENARIO_NAME}/assertions.txt"
  if [[ "${status}" == "PASS" ]]; then
    ok "scenario ${SCENARIO_NAME}: PASS ($(awk -v d="${dur}" 'BEGIN{printf "%.1fs", d/1000}'), ${passed} assertions)"
    exit 0
  else
    die "scenario ${SCENARIO_NAME}: FAIL (${failed} failed assertions) ${reason}"
  fi
}

# ---------------------------------------------------------------- k6 in-cluster
# k6_start <name> <script.js> <env...>  -> creates the Job and returns immediately
k6_start() {
  local name="$1" script="$2"; shift 2
  local job="k6-${name}"
  kubectl -n rag delete job "${job}" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true

  local env_yaml="" pair
  for pair in "$@"; do
    env_yaml+="            - {name: \"${pair%%=*}\", value: \"${pair#*=}\"}"$'\n'
  done

  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${job}
  namespace: rag
  labels: {app: k6, scenario: "${SCENARIO_NAME}"}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 7200
  template:
    metadata:
      labels: {app: k6, scenario: "${SCENARIO_NAME}"}
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: ${K6_IMAGE}
          args: ["run", "--quiet", "--no-color", "/scripts/${script}"]
          env:
            - {name: API_URL, value: "http://rag-api.rag.svc.cluster.local:8080"}
            - {name: EMBEDDING_URL, value: "http://embedding.rag.svc.cluster.local:8080"}
${env_yaml}          resources:
            requests: {cpu: 200m, memory: 128Mi}
            limits: {cpu: "1", memory: 512Mi}
          volumeMounts:
            - {name: scripts, mountPath: /scripts}
      volumes:
        - name: scripts
          configMap: {name: k6-scripts}
EOF
  K6_START_MS=$(now_ms)
  K6_START_S=${SECONDS}
}

# k6_wait <name> <timeout_s> -> collects summary; a crossed threshold makes the pod exit
# non-zero, so we look for pod termination (Succeeded *or* Failed) instead of job Complete.
k6_wait() {
  local name="$1" timeout="$2"
  local job="k6-${name}"
  local deadline=$(( SECONDS + timeout )) phase=""
  while (( SECONDS < deadline )); do
    phase=$(kubectl -n rag get pods -l "job-name=${job}" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)
    case "${phase}" in
      Succeeded|Failed) break ;;
    esac
    sleep 2
  done
  local dur=$(( SECONDS - K6_START_S ))
  if [[ "${phase}" != "Succeeded" && "${phase}" != "Failed" ]]; then
    kubectl -n rag logs "job/${job}" --tail=80 > "${LOGS_DIR}/${SCENARIO_NAME}/k6-${name}.log" 2>&1 || true
    kubectl -n rag describe job "${job}" > "${LOGS_DIR}/${SCENARIO_NAME}/k6-${name}.describe" 2>&1 || true
    warn "k6 job ${job} did not terminate within ${timeout}s (phase=${phase:-none})"
    K6_EXIT=1
    return 1
  fi
  kubectl -n rag logs "job/${job}" > "${LOGS_DIR}/${SCENARIO_NAME}/k6-${name}.log" 2>&1 || true
  grep '^K6_SUMMARY_JSON:' "${LOGS_DIR}/${SCENARIO_NAME}/k6-${name}.log" 2>/dev/null \
    | sed 's/^K6_SUMMARY_JSON://' | tail -1 > "${METRICS_DIR}/k6-${name}.json"
  measure "k6_${name}_wall_seconds" "${dur}" "s"
  if [[ ! -s "${METRICS_DIR}/k6-${name}.json" ]]; then
    warn "no k6 summary parsed for ${name} (phase=${phase})"
    K6_EXIT=1
    return 1
  fi
  if [[ "${phase}" == "Failed" ]]; then
    warn "k6 ${name} exited non-zero: a threshold was crossed (see metrics in k6-${name}.json)"
  fi
  K6_EXIT=0
  return 0
}

# k6_run <name> <script> <timeout> [ENV=value ...]
k6_run() {
  local name="$1" script="$2" timeout="$3"; shift 3
  k6_start "${name}" "${script}" "$@"
  k6_wait "${name}" "${timeout}"
}

k6_metric() { # k6_metric <file> <metric> <field: value|rate|count|avg|p(95)>
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
path, metric, field = sys.argv[1:4]
d = json.load(open(path))
m = d.get("metrics", {}).get(metric, {})
val = m.get("values", {}).get(field, m.get("value"))
print("" if val is None else val)
PY
}

# ---------------------------------------------------------------- observability helpers
obs_start() {
  pf_start observability svc/prometheus-server 19090 80 >/dev/null
  pf_start observability svc/tempo 13200 3200 >/dev/null
  wait_until 30 "prometheus port-forward" http_ok "http://127.0.0.1:19090/-/ready" || true
  wait_until 30 "tempo port-forward" http_ok "http://127.0.0.1:13200/ready" || true
}

obs_stop() {
  pf_stop observability svc/prometheus-server
  pf_stop observability svc/tempo
}

prom_query() { # prom_query <promql> -> single scalar value ("" when empty)
  curl -s -G "http://127.0.0.1:19090/api/v1/query" --data-urlencode "query=$1" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); r=d["data"]["result"]; print(r[0]["value"][1] if r else "")'
}

prom_count() { # how many series match
  curl -s -G "http://127.0.0.1:19090/api/v1/query" --data-urlencode "query=$1" \
    | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["result"]))'
}

# Qdrant helper: run python against the qdrant service from inside the rag-api pod
qpy() { kubectl -n rag exec -i deploy/rag-api -- python - "$@" 2>/dev/null; }

qdrant_json() { # qdrant_json <path>
  kubectl -n rag exec -i deploy/rag-api -- python -c "
import json,urllib.request
print(json.dumps(json.load(urllib.request.urlopen('http://qdrant.qdrant.svc.cluster.local:6333$1', timeout=10))))
"
}

qdrant_count() { # qdrant_count <collection> -> point count (POST: /points/count is not a GET)
  kubectl -n rag exec -i deploy/rag-api -- python -c "
import json,urllib.request
req=urllib.request.Request('http://qdrant.qdrant.svc.cluster.local:6333/collections/$1/points/count', data=b'{\"exact\":true}', headers={'Content-Type':'application/json'})
print(json.dumps(json.load(urllib.request.urlopen(req, timeout=15))))
" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["count"])' 2>/dev/null || echo 0
}

run_allow_fail() { # run a command that is expected to be able to fail (errexit off)
  set +e
  "$@"
  local rc=$?
  set -e
  return ${rc}
}
