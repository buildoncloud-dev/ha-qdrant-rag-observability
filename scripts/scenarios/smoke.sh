#!/usr/bin/env bash
# 01 - smoke: the platform is what it claims to be (HA topology, collections, RAG path, telemetry).
source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
set -o pipefail
scenario_begin smoke

# ---------------------------------------------------------------- cluster topology
ready_nodes=$(kubectl get nodes --no-headers | grep -c ' Ready ')
assert_eq "4 nodes Ready (1 control plane + 3 workers)" "${ready_nodes}" "4"

qdrant_ready=$(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true || true)
assert_eq "3 Qdrant pods ready" "${qdrant_ready}" "3"

distinct_nodes=$(kubectl -n qdrant get pods -l app=qdrant -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\n' | sort -u | wc -l | tr -d ' ')
assert_eq "Qdrant replicas spread over 3 distinct nodes" "${distinct_nodes}" "3"

assert_eq "PDB maxUnavailable=1" "$(kubectl -n qdrant get pdb qdrant -o jsonpath='{.spec.maxUnavailable}' 2>/dev/null)" "1"

# ---------------------------------------------------------------- Raft
cluster=$(qdrant_json /cluster)
peers=$(echo "${cluster}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["result"]["peers"]))')
leader=$(echo "${cluster}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["raft_info"]["leader"])')
role=$(echo "${cluster}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["raft_info"]["role"])')
assert_eq "Raft group has 3 peers" "${peers}" "3"
assert_that "Raft has an elected leader (${leader})" test -n "${leader}"
assert_that "cluster reports a raft role (${role})" test -n "${role}"
measure "raft_peers" "${peers}" "peers"

# ---------------------------------------------------------------- collection config
for c in bench_float32 bench_scalar bench_binary; do
  info=$(qdrant_json "/collections/${c}")
  shards=$(echo "${info}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["config"]["params"]["shard_number"])')
  repl=$(echo "${info}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["config"]["params"]["replication_factor"])')
  status=$(echo "${info}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["status"])')
  quant=$(echo "${info}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["config"].get("quantization_config") or "none")')
  assert_eq "${c}: 3 shards" "${shards}" "3"
  assert_eq "${c}: replication factor 2" "${repl}" "2"
  assert_eq "${c}: status green" "${status}" "green"
  measure "collection_quantization" "$(echo "${quant}" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("none" if d=="none" else list(d.keys())[0])' 2>/dev/null || echo none)" "" \
    "{\"collection\":\"${c}\"}"
done

# ---------------------------------------------------------------- RAG path
docs=$(python3 -c 'import json;print(json.dumps([{"id":i,"text":f"smoke-{i}: raft shard vector quantization snapshot"} for i in range(200)]))')
ingest_out=$(kubectl -n rag exec -i deploy/rag-api -- python -c "
import json,urllib.request
req=urllib.request.Request('http://localhost:8080/v1/ingest',data=json.dumps({'targets':['bench_float32','bench_scalar','bench_binary'],'docs':json.loads('''${docs}''')}).encode(),headers={'Content-Type':'application/json'})
print(json.dumps(json.load(urllib.request.urlopen(req,timeout=180))))")
points=$(echo "${ingest_out}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["points_written"])')
assert_ge "ingest wrote 200 docs x 3 collections" "${points}" "600"

for c in bench_float32 bench_scalar bench_binary; do
  cached=0
  for _ in $(seq 1 60); do
    cnt=$(qdrant_count "${c}")
    if [[ "${cnt:-0}" -ge 200 ]]; then cached=1; break; fi
    sleep 2
  done
  assert_eq "${c}: 200 points indexed" "${cached}" "1"
done

search_out=$(kubectl -n rag exec -i deploy/rag-api -- python -c "
import json,urllib.request
req=urllib.request.Request('http://localhost:8080/v1/search',data=json.dumps({'collection':'bench_scalar','query':'raft shard vector','top_k':5}).encode(),headers={'Content-Type':'application/json'})
print(json.dumps(json.load(urllib.request.urlopen(req,timeout=60))))")
hits=$(echo "${search_out}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["hits"]))')
texts_ok=$(echo "${search_out}" | python3 -c 'import json,sys; print(int(all(h["text"] for h in json.load(sys.stdin)["hits"])))')
assert_eq "search returns 5 hits" "${hits}" "5"
assert_eq "hits carry payload text" "${texts_ok}" "1"
measure "search_e2e_ms" "$(echo "${search_out}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["timings_ms"]["total"])')" "ms"

answer_out=$(kubectl -n rag exec -i deploy/rag-api -- python -c "
import json,urllib.request
req=urllib.request.Request('http://localhost:8080/v1/answer',data=json.dumps({'collection':'bench_binary','query':'what does quantization do to recall?','top_k':5}).encode(),headers={'Content-Type':'application/json'})
print(json.dumps(json.load(urllib.request.urlopen(req,timeout=60))))")
answer_len=$(echo "${answer_out}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["answer"]))')
citations=$(echo "${answer_out}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["citations"]))')
assert_ge "answer is non-empty" "${answer_len}" "20"
assert_ge "answer cites retrieved contexts" "${citations}" "1"
measure "answer_generate_ms" "$(echo "${answer_out}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["timings_ms"]["generate"])')" "ms"

# ---------------------------------------------------------------- telemetry
obs_start
assert_eq "Prometheus scrapes all 8 app targets" "$(prom_count 'up{job=~"qdrant|rag-api|embedding|otel-collector"} == 1')" "8"
assert_eq "Qdrant exposes 3 raft peers in metrics" "$(prom_query 'max(cluster_peers_total)')" "3"
assert_ge "embedding latency histograms present" "$(prom_count 'embed_latency_seconds_count')" "1"

trace_json="${METRICS_DIR}/trace-smoke.json"
run_allow_fail python3 "${REPO_ROOT}/scripts/trace_check.py" --tempo http://127.0.0.1:13200 \
  --root rag.answer --require embed,qdrant.search,generate --out "${trace_json}" \
  >"${LOGS_DIR}/${SCENARIO_NAME}/trace.json" 2>"${LOGS_DIR}/${SCENARIO_NAME}/trace.txt"
trace_ok=$?
assert_eq "trace contains embed -> search -> generate across services" "${trace_ok}" "0"
span_count=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["span_count"])' "${trace_json}" 2>/dev/null || echo 0)
measure "trace_span_count" "${span_count}" "spans"
obs_stop

scenario_end PASS
