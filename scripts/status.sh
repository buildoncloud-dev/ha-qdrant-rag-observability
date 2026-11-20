#!/usr/bin/env bash
# Compact platform status: nodes, qdrant cluster, collection counts, key metrics.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

printf '### nodes\n'
kubectl get nodes -o wide --no-headers | awk '{printf "%-22s %-8s %-10s\n", $1, $2, $6}'

printf '\n### qdrant\n'
kubectl -n qdrant get pods --no-headers 2>/dev/null | awk '{printf "%-12s %-6s %-10s %-22s\n", $1, $2, $3, $7}'
kubectl -n qdrant get pdb --no-headers 2>/dev/null | awk '{printf "pdb %-10s maxUnavailable=%s\n", $1, $3}'

printf '\n### applications\n'
kubectl -n rag get deploy --no-headers 2>/dev/null | awk '{printf "%-12s %-4s %-4s\n", $1, $2, $3}'

printf '\n### cluster and collections\n'
for c in bench_float32 bench_scalar bench_binary; do
  out=$(kubectl -n rag exec deploy/rag-api -- python cli.py count "${c}" 2>/dev/null | tail -1)
  printf '%-16s %s\n' "${c}" "${out:-unavailable}"
done

printf '\n### raft\n'
kubectl -n rag exec deploy/rag-api -- python -c "
import json, urllib.request
d = json.load(urllib.request.urlopen('http://qdrant.qdrant.svc.cluster.local:6333/cluster', timeout=10))['result']
print('peers:', len(d['peers']), ' leader:', d['raft_info']['leader'], ' term:', d['raft_info']['term'], ' role:', d['raft_info']['role'])
" 2>/dev/null | tail -1

printf '\n### evidence so far\n'
if [[ -f "${RESULTS_DIR}/summary.md" ]]; then
  grep -E '^\| [0-9]+ \|' "${RESULTS_DIR}/summary.md" | sed 's/|/ | /g' | cut -c1-140 || true
else
  echo "no summary yet - run 'make demo'"
fi
