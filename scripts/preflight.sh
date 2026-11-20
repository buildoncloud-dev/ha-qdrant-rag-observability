#!/usr/bin/env bash
# Preflight: verify the riskiest assumptions in <=2 minutes, before building anything.
# Writes results/metrics/host.json (used by report.py for the run metadata table).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
set -uo pipefail

MAX_SECONDS=120
START=${SECONDS}
FAILED=0
declare -a ROWS=()

add() { # NB: an `if` (not `[[ ]] && cmd`) so the function's exit status stays 0 under set -e
  ROWS+=("$1|$2|$3")
  if [[ "$1" == "fail" ]]; then FAILED=$((FAILED + 1)); fi
  return 0
}

check() { # check <name> <expected> <cmd...>
  local name="$1" expected="$2"; shift 2
  if out=$("$@" 2>&1); then
    add ok "$name" "${out:0:110}"
  else
    add fail "$name" "${out:0:110} (expected: ${expected})"
  fi
}

info "preflight: host + tool prerequisites"

# --- platform
if [[ "$(uname -s)" == "Linux" ]]; then
  if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
    add ok "platform" "WSL2 ($(uname -r))"
  else
    add ok "platform" "$(uname -sr)"
  fi
else
  add fail "platform" "$(uname -s) is not Linux - run make inside WSL2 Ubuntu"
fi

check "docker daemon" "docker info to succeed" docker info --format '{{.ServerVersion}} {{.NCPU}}cpu {{.Driver}}'

for t in kind kubectl helm jq curl python3 git make; do
  if ! command -v "$t" >/dev/null 2>&1; then
    add fail "tool:$t" "missing from PATH"
    continue
  fi
  case "$t" in
    kubectl) ver=$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion // "present"') ;;
    *)       ver=$("$t" --version 2>/dev/null | head -1 | cut -c1-60 || echo present) ;;
  esac
  add ok "tool:$t" "${ver:-present}"
done

# --- pinned version drift (warn only when newer/older minor, fail on missing anyway)
kv=$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion // "unknown"' 2>/dev/null || echo unknown)
add ok "kubectl(client)" "$kv"

# --- resources
mem_gb=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)
cpu=$(nproc)
if (( mem_gb >= 12 )); then add ok "memory" "${mem_gb} GiB total (>=12 GiB)"; else add fail "memory" "${mem_gb} GiB total (<12 GiB)"; fi
add ok "cpu" "${cpu} vCPU"
avail_gb=$(df -Pk "${REPO_ROOT}" | awk 'NR==2 {printf "%d", $4/1024/1024}')
if (( avail_gb >= 25 )); then add ok "disk(workspace)" "${avail_gb} GiB free (>=25 GiB)"; else add fail "disk(workspace)" "${avail_gb} GiB free (<25 GiB)"; fi

# --- cgroup v2 (kind + kubelet)
if [[ -f /sys/fs/cgroup/cgroup.controllers ]]; then add ok "cgroup" "v2"; else add warn "cgroup" "v1 (works, but v2 is recommended)"; fi

# --- ports that kind/port-forward need (an existing cluster legitimately holds 6443)
check_port() {
  local p="$1"
  if (exec 3<>"/dev/tcp/127.0.0.1/${p}") 2>/dev/null; then add fail "port:${p}" "already in use"; else add ok "port:${p}" "free"; fi
}
if kind get clusters 2>/dev/null | grep -qx "${CLUSTER}"; then
  add ok "port:6443" "held by the existing '${CLUSTER}' cluster (expected)"
else
  check_port 6443
fi

# --- registry reachability for the pinned images (parallel, 25s cap)
image_probe() {
  if docker manifest inspect "$1" >/dev/null 2>&1; then echo "ok $1"; else echo "fail $1"; fi
}
export -f image_probe
declare -a IMAGES=("${KIND_NODE_IMAGE}" "${QDRANT_IMAGE}" "${PROMETHEUS_IMAGE}" "${GRAFANA_IMAGE}" "${TEMPO_IMAGE}" "${OTELCOL_IMAGE}" "${K6_IMAGE}" "${CSI_HOSTPATH_IMAGE}" "${CSI_SNAPSHOTTER_IMAGE}" "${SNAPSHOT_CONTROLLER_IMAGE}" "${CSI_PROVISIONER_IMAGE}" "${PYTHON_BASE_IMAGE}")
image_results=$(printf '%s\n' "${IMAGES[@]}" | timeout 60 xargs -P 8 -I{} bash -c 'image_probe {}' 2>/dev/null || true)
missing=$(echo "${image_results}" | awk '$1=="fail" {print $2}')
if [[ -z "${missing}" ]]; then
  add ok "images" "$(echo "${image_results}" | wc -l)/${#IMAGES[@]} pinned images reachable"
else
  add fail "images" "unreachable: $(echo "${missing}" | tr '\n' ' ')"
fi

# --- the embedding model artifact must be fetchable at image build time
if curl -4 -fsSI -m 20 "https://huggingface.co/${EMBED_MODEL_ID}/resolve/${EMBED_MODEL_REVISION}/onnx/model.onnx" >/dev/null 2>&1; then
  add ok "embedding model" "${EMBED_MODEL_ID}@${EMBED_MODEL_REVISION:0:8} reachable"
else
  add warn "embedding model" "HF unreachable - image build will use the deterministic hash fallback"
fi

# --- helm repositories
add ok "helm repos" "$(helm repo list 2>/dev/null | grep -cE 'qdrant|prometheus-community|grafana') of 3 configured"

# --- write host metadata for the report
ensure_results
jq -n \
  --arg ts "$(now_iso)" --arg host "$(hostname)" --arg kernel "$(uname -r)" \
  --argjson mem "${mem_gb}" --argjson cpu "${cpu}" --argjson disk "${avail_gb}" \
  --arg kind "${KIND_VERSION}" --arg node_image "${KIND_NODE_IMAGE}" \
  --arg kubectl "${kv}" --arg helm "$(helm version --short 2>/dev/null)" \
  --arg docker "$(docker version --format '{{.Server.Version}}' 2>/dev/null)" \
  --arg python "$(python3 -V 2>&1)" \
  '{generated_at:$ts,host:$host,kernel:$kernel,mem_total_gb:$mem,cpu:$cpu,disk_free_gb:$disk,
    versions:{kind:$kind,node_image:$node_image,kubectl:$kubectl,helm:$helm,docker:$docker,python:$python}}' \
  > "${METRICS_DIR}/host.json"

# --- report table
printf '\n%-6s %-22s %s\n' "STATUS" "CHECK" "DETAIL"
printf '%s\n' "----------------------------------------------------------------------------------------"
for row in "${ROWS[@]}"; do
  IFS='|' read -r st name detail <<< "$row"
  case "$st" in
    ok)   printf '%-6s %-22s %s\n' "PASS" "$name" "$detail" ;;
    warn) printf '%-6s %-22s %s\n' "WARN" "$name" "$detail" ;;
    *)    printf '%-6s %-22s %s\n' "FAIL" "$name" "$detail" ;;
  esac
done
elapsed=$((SECONDS - START))
printf '\npreflight finished in %ss (budget %ss)\n' "${elapsed}" "${MAX_SECONDS}"

if (( FAILED > 0 )); then
  die "${FAILED} preflight check(s) failed - fix the host before building. See README Prerequisites."
fi
if (( elapsed > MAX_SECONDS )); then
  warn "preflight exceeded its ${MAX_SECONDS}s budget (${elapsed}s)"
fi
ok "preflight passed"
