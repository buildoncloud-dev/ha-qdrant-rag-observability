#!/usr/bin/env bash
# Orchestrates scenarios. Writes evidence first, then exits non-zero if anything failed.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ensure_results

ORDER=(smoke ingest-load bench-quant pod-kill node-drain snapshot-restore)
mkdir -p "${LOGS_DIR}"

run_one() {
  local name="$1"
  local script="${REPO_ROOT}/scripts/scenarios/${name}.sh"
  [[ -f "${script}" ]] || die "no such scenario: ${name}"
  local log="${LOGS_DIR}/scenario-${name}-${TS_UTC}.log"
  : > "${log}"
  printf '\n===== %s =====\n' "${name}" | tee -a "${RESULTS_DIR}/terminal/run-${TS_UTC}.txt" >/dev/null 2>&1 || true
  info "running scenario ${name} (log: results/logs/$(basename "${log}"))"
  if bash "${script}" 2>&1 | tee -a "${log}"; then
    return 0
  else
    return 1
  fi
}

main() {
  local targets=()
  if [[ "${1:-all}" == "all" ]]; then
    targets=("${ORDER[@]}")
  else
    targets=("$@")
  fi

  local rc=0 name
  for name in "${targets[@]}"; do
    if ! run_one "${name}"; then
      rc=1
      warn "scenario ${name} failed - continuing with the remaining scenarios"
    fi
  done

  # evidence is always written, even for a failed run
  bash "${REPO_ROOT}/scripts/report.sh" || warn "report generation failed"

  if (( rc != 0 )); then
    die "one or more scenarios failed - see results/summary.md"
  fi
  ok "all scenarios passed"
}

main "$@"
