#!/usr/bin/env bash
# 04 - pod kill: hard-kill the Raft leader while 20 rps of reads are in flight.
# Proves the client sees no failures and that a new leader is elected.
source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
set -o pipefail
scenario_begin pod-kill

DURATION="${DURATION:-110s}"
RATE="${RATE:-20}"

leader_peer() {
  qdrant_json /cluster | python3 -c '
import json,sys
d=json.load(sys.stdin)["result"]
leader=str(d["raft_info"]["leader"])
print(d["peers"][leader]["uri"].split("//")[1].split(".")[0].replace("qdrant-","qdrant-"))
'
}

info "starting ${RATE} rps read load for ${DURATION}"
k6_start resilient resilience.js DURATION="${DURATION}" RATE="${RATE}" VUS=10
sleep 20

leader=$(leader_peer)
assert_that "leader resolved from /cluster (${leader})" test -n "${leader}"
victim_node=$(kubectl -n qdrant get pod "${leader}" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
record_event "${SCENARIO_NAME}" trigger "delete pod ${leader} on ${victim_node}"
info "killing Raft leader ${leader} (node ${victim_node}) with SIGKILL semantics"
kill_ms=$(now_ms)
kubectl -n qdrant delete pod "${leader}" --grace-period=0 --force >/dev/null 2>&1 || warn "forced delete returned a warning"

# recovery: pod back to Ready + 3 peers again
recovered=0
for _ in $(seq 1 90); do
  ready=$(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true || true)
  peers=$(qdrant_json /cluster 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["result"]["peers"]))' 2>/dev/null || echo 0)
  if [[ "${ready}" == "3" && "${peers}" == "3" ]]; then recovered=1; break; fi
  sleep 2
done
recovery_ms=$(( $(now_ms) - kill_ms ))
record_event "${SCENARIO_NAME}" recovered "pod ready + 3 peers after ${recovery_ms}ms"
assert_eq "all 3 Qdrant pods ready again" "${recovered}" "1"
measure "pod_kill_recovery_seconds" "$(awk -v ms="${recovery_ms}" 'BEGIN{printf "%.1f", ms/1000}')" "s"

# a new leader must exist and be a different pod
new_leader=$(leader_peer)
assert_that "a leader exists after the kill (${new_leader})" test -n "${new_leader}"
assert_that "leader changed after the kill (${new_leader} != ${leader})" test "${new_leader}" != "${leader}"

# the load generator decides whether the cluster was actually available
k6_wait resilient 180 || die "resilience load did not finish"
fail_rate=$(k6_metric "${METRICS_DIR}/k6-resilient.json" http_req_failed rate)
checks_failed=$(k6_metric "${METRICS_DIR}/k6-resilient.json" query_failures rate)
iterations=$(k6_metric "${METRICS_DIR}/k6-resilient.json" iterations count)
p95=$(k6_metric "${METRICS_DIR}/k6-resilient.json" http_req_duration "p(95)")
measure "pod_kill_failure_rate" "${fail_rate:-1}" "ratio"
measure "pod_kill_iterations" "${iterations:-0}" "requests"
assert_that "client failure rate under 0.1% (${fail_rate})" python3 -c "import sys; sys.exit(0 if float('${fail_rate}' or 1) < 0.001 else 1)"
assert_that "query_failures under 0.1% (${checks_failed})" python3 -c "import sys; sys.exit(0 if float('${checks_failed}' or 1) < 0.001 else 1)"
assert_ge "load actually ran during the outage (${iterations} requests)" "${iterations:-0}" "500"

obs_start
retries=$(prom_query 'sum(increase(rag_qdrant_retries_total[10m]))')
measure "pod_kill_qdrant_retries" "${retries:-0}" "retries"
peers_metric=$(prom_query 'max(cluster_peers_total)')
assert_eq "raft peers back to 3 (prometheus)" "${peers_metric}" "3"
obs_stop

info "requests=${iterations} p95=${p95}ms failed=${fail_rate} retries=${retries:-0}"
scenario_end PASS
