#!/usr/bin/env bash
# 05 - node drain: cordon + evict a worker that holds a Qdrant replica while reads run.
#
# Node-local CSI storage means the evicted replica cannot be scheduled elsewhere: the
# remaining 2 replicas must serve. That is the honest failure mode of this POC (a real
# cluster with network-attached storage would reschedule immediately); we assert service
# continuity, then uncordon and assert the replica comes back.
source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
set -o pipefail
scenario_begin node-drain

DURATION="${DURATION:-150s}"
RATE="${RATE:-20}"

info "starting ${RATE} rps read load for ${DURATION}"
k6_start resilient resilience.js DURATION="${DURATION}" RATE="${RATE}" VUS=10
sleep 20

k6_node=$(kubectl -n rag get pods -l job-name=k6-resilient -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null)
[[ -n "${k6_node}" ]] || k6_node="none"
info "load generator runs on ${k6_node} - picking a different node to drain"

target_node=""
target_pod=""
while read -r pod node; do
  if [[ "${node}" != "${k6_node}" && "${node}" != *"control-plane"* && "${node}" != "none" ]]; then
    target_node="${node}"; target_pod="${pod}"; break
  fi
done < <(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{"\n"}{end}')

[[ -n "${target_node}" ]] || die "no drainable qdrant node found (k6 on ${k6_node})"
record_event "${SCENARIO_NAME}" trigger "drain ${target_node} (hosts ${target_pod})"
info "draining ${target_node} (hosts ${target_pod})"

drain_start=$(now_ms)
kubectl drain "${target_node}" --ignore-daemonsets --delete-emptydir-data --force --timeout=180s \
  > "${LOGS_DIR}/${SCENARIO_NAME}/drain.txt" 2>&1 || warn "drain reported warnings (see logs/scenario dump)"
drain_ms=$(( $(now_ms) - drain_start ))
record_event "${SCENARIO_NAME}" drained "${target_node} in ${drain_ms}ms"
measure "node_drain_seconds" "$(awk -v ms="${drain_ms}" 'BEGIN{printf "%.1f", ms/1000}')" "s"

# service continuity: other replicas must be Ready and the cluster must still answer writes
serving=0
for _ in $(seq 1 60); do
  serving=$(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true || true)
  [[ "${serving}" -ge 2 ]] && break
  sleep 2
done
assert_ge "at least 2 Qdrant replicas still serving (${serving})" "${serving}" "2"

peers_during=$(qdrant_json /cluster | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["result"]["peers"]))')
assert_ge "raft group still has quorum (${peers_during} peers)" "${peers_during}" "2"

# the drained replica's pod must be gone from that node (evicted, not silently kept)
still_there=$(kubectl -n qdrant get pods -o jsonpath='{range .items[*]}{.metadata.name}={.spec.nodeName}{"\n"}{end}' | grep -c "=${target_node}$" || true)
assert_eq "qdrant replica evicted from ${target_node}" "${still_there}" "0"

k6_wait resilient 210 || die "resilience load did not finish"
fail_rate=$(k6_metric "${METRICS_DIR}/k6-resilient.json" http_req_failed rate)
checks_failed=$(k6_metric "${METRICS_DIR}/k6-resilient.json" query_failures rate)
iterations=$(k6_metric "${METRICS_DIR}/k6-resilient.json" iterations count)
measure "node_drain_failure_rate" "${fail_rate:-1}" "ratio"
measure "node_drain_iterations" "${iterations:-0}" "requests"
assert_that "client failure rate under 0.1% during drain (${fail_rate})" python3 -c "import sys; sys.exit(0 if float('${fail_rate}' or 1) < 0.001 else 1)"
assert_that "query_failures under 0.1% during drain (${checks_failed})" python3 -c "import sys; sys.exit(0 if float('${checks_failed}' or 1) < 0.001 else 1)"
assert_ge "load ran during the drain (${iterations} requests)" "${iterations:-0}" "500"

# ---------------------------------------------------------------- restore capacity
info "uncordoning ${target_node}"
kubectl uncordon "${target_node}" >/dev/null
record_event "${SCENARIO_NAME}" uncordoned "${target_node}"
back=0
for _ in $(seq 1 90); do
  ready=$(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true || true)
  if [[ "${ready}" == "3" ]]; then back=1; break; fi
  sleep 2
done
assert_eq "3 replicas ready again after uncordon" "${back}" "1"
back_ms=$(( $(now_ms) - drain_start ))
measure "node_drain_full_recovery_seconds" "$(awk -v ms="${back_ms}" 'BEGIN{printf "%.1f", ms/1000}')" "s"

obs_start
dead=$(prom_query 'max(collection_dead_replicas)')
assert_eq "no dead replicas reported after recovery" "${dead}" "0"
obs_stop

scenario_end PASS
