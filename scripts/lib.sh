#!/usr/bin/env bash
# Shared helpers for every script in this repo. Source it, never execute it.
[[ -n "${__RAG_LIB_LOADED:-}" ]] && return 0
__RAG_LIB_LOADED=1

set -euo pipefail
export PATH="${HOME}/.local/bin:${PATH}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# locally installed helpers (kubeconform etc. land in .cache/bin)
export PATH="${REPO_ROOT}/.cache/bin:${PATH}"
cd "${REPO_ROOT}"
# shellcheck source=scripts/versions.env
source "${REPO_ROOT}/scripts/versions.env"

RESULTS_DIR="${REPO_ROOT}/results"
CACHE_DIR="${REPO_ROOT}/.cache"
# default so scripts can also be run without make (which exports CLUSTER)
CLUSTER="${CLUSTER:-rag-ha}"
export CLUSTER
LOGS_DIR="${RESULTS_DIR}/logs"
METRICS_DIR="${RESULTS_DIR}/metrics"
CHARTS_DIR="${RESULTS_DIR}/charts"
DASH_DIR="${RESULTS_DIR}/dashboards"
DIAG_DIR="${RESULTS_DIR}/diagrams"
TERM_DIR="${RESULTS_DIR}/terminal"
export RESULTS_DIR CACHE_DIR LOGS_DIR METRICS_DIR CHARTS_DIR DASH_DIR DIAG_DIR TERM_DIR

TS_UTC="$(date -u +%Y%m%dT%H%M%SZ)"
export TS_UTC

# ---------------------------------------------------------------- output
if [[ -t 1 ]]; then
  C_BLUE=$'\033[0;34m'; C_GREEN=$'\033[0;32m'; C_RED=$'\033[0;31m'; C_YEL=$'\033[0;33m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_BLUE=''; C_GREEN=''; C_RED=''; C_YEL=''; C_DIM=''; C_OFF=''
fi
log()   { printf '%s[%s]%s %s\n' "${C_DIM}" "$(date -u +%H:%M:%S)" "${C_OFF}" "$*"; }
info()  { printf '%s==>%s %s\n' "${C_BLUE}" "${C_OFF}" "$*"; }
ok()    { printf '%s ok %s %s\n' "${C_GREEN}" "${C_OFF}" "$*"; }
warn()  { printf '%swarn%s %s\n' "${C_YEL}" "${C_OFF}" "$*" >&2; }
die()   { printf '%sFAIL%s %s\n' "${C_RED}" "${C_OFF}" "$*" >&2; exit 1; }

need() {
  local missing=()
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  ((${#missing[@]} == 0)) || die "missing required tool(s): ${missing[*]}"
}

now_ms() { date +%s%3N; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---------------------------------------------------------------- results dirs
ensure_results() {
  mkdir -p "${LOGS_DIR}" "${METRICS_DIR}" "${CHARTS_DIR}" "${DASH_DIR}" "${DIAG_DIR}" "${TERM_DIR}" "${CACHE_DIR}"
}

# ---------------------------------------------------------------- phase timing
# phase_begin <name> / phase_end <status>  -> results/metrics/timings.tsv
__PHASE_NAME=""
phase_begin() {
  __PHASE_NAME="$1"; __PHASE_START_MS="$(now_ms)"
  info "phase start: $1"
}
phase_end() {
  local status="${1:-ok}" end_ms dur
  [[ -n "${__PHASE_NAME}" ]] || return 0
  end_ms="$(now_ms)"; dur=$(( end_ms - __PHASE_START_MS ))
  ensure_results
  # PHASE_TIMINGS=0 skips recording: a warm `make up` must not overwrite the cold-start story
  if [[ "${PHASE_TIMINGS:-1}" == "1" ]]; then
    printf '%s\t%s\t%d\t%s\n' "${__PHASE_NAME}" "${status}" "${dur}" "$(now_iso)" >> "${METRICS_DIR}/timings.tsv"
  fi
  if [[ "${status}" == "ok" ]]; then
    ok "phase done: ${__PHASE_NAME} ($(awk -v d="${dur}" 'BEGIN{printf "%.1fs", d/1000}'))"
  else
    warn "phase ${__PHASE_NAME} ${status} after $(awk -v d="${dur}" 'BEGIN{printf "%.1fs", d/1000}')"
  fi
  __PHASE_NAME=""
}

# record_event <scenario> <event> [detail]  -> results/metrics/events.jsonl
record_event() {
  local scenario="$1" event="$2" detail="${3:-}"
  ensure_results
  printf '{"ts":"%s","epoch_ms":%s,"scenario":"%s","event":"%s","detail":"%s"}\n' \
    "$(now_iso)" "$(now_ms)" "${scenario}" "${event}" "${detail//\"/\'}" >> "${METRICS_DIR}/events.jsonl"
}

# ---------------------------------------------------------------- waiting
# wait_until <timeout_s> <description> <command...>   (poll 2s, never sleep blindly)
wait_until() {
  local timeout="$1" desc="$2"; shift 2
  local deadline=$(( SECONDS + timeout ))
  while (( SECONDS < deadline )); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  warn "timeout after ${timeout}s waiting for: ${desc}"
  return 1
}

retry() {
  local attempts="$1" delay="$2"; shift 2
  local i
  for (( i = 1; i <= attempts; i++ )); do
    "$@" && return 0
    (( i < attempts )) && sleep "${delay}"
  done
  return 1
}

http_ok() { curl -fsS -m 5 -o /dev/null "$1"; }

# kubectl with a hard timeout so a wedged API never hangs the build
k() { kubectl --request-timeout=30s "$@"; }

qdrant_pf() { :; }

# Port-forward a service/pod to localhost and echo the pid. Usage: pf_start <ns> <svc|pod/name> <local> <remote>
pf_start() {
  local ns="$1" target="$2" local_port="$3" remote_port="$4" pid_file
  [[ "${target}" == */* ]] || target="svc/${target}"
  pid_file="${CACHE_DIR}/pf_${ns}_$(echo "${target}" | tr '/' '_').pid"
  mkdir -p "${CACHE_DIR}"
  if [[ -f "${pid_file}" ]] && kill -0 "$(cat "${pid_file}")" 2>/dev/null; then
    echo "$(cat "${pid_file}")"; return 0
  fi
  kubectl -n "${ns}" port-forward "${target}" "${local_port}:${remote_port}" >"${CACHE_DIR}/pf_${ns}_$(echo "${target}" | tr '/' '_').log" 2>&1 &
  echo $! > "${pid_file}"
  echo "$!"
}

pf_stop() {
  local ns="$1" target="$2" pid_file
  [[ "${target}" == */* ]] || target="svc/${target}"
  pid_file="${CACHE_DIR}/pf_${ns}_$(echo "${target}" | tr '/' '_').pid"
  [[ -f "${pid_file}" ]] || return 0
  kill "$(cat "${pid_file}")" 2>/dev/null || true
  rm -f "${pid_file}"
}

# wait_port <port> <timeout_s>
wait_port() {
  local port="$1" timeout="${2:-60}"
  wait_until "${timeout}" "localhost:${port}" bash -c "curl -fsS -m 2 -o /dev/null http://127.0.0.1:${port}/ 2>/dev/null || (exec 3<>/dev/tcp/127.0.0.1/${port}) 2>/dev/null"
}
