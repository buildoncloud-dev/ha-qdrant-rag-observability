#!/usr/bin/env bash
# Static lint. Missing tools are skipped with a warning, never silently ignored in CI.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ensure_results
FAILED=0

run() {
  local name="$1"; shift
  printf '%-32s' "${name}"
  if "$@" > "${CACHE_DIR}/lint-${name// /_}.log" 2>&1; then echo "PASS"; else echo "FAIL"; FAILED=$((FAILED+1)); tail -20 "${CACHE_DIR}/lint-${name// /_}.log"; fi
}

if command -v shellcheck >/dev/null 2>&1; then
  run "shellcheck" shellcheck -S warning -x scripts/*.sh scripts/scenarios/*.sh
else
  warn "shellcheck missing (CI runs it) - skipped"
fi

if command -v yamllint >/dev/null 2>&1; then
  run "yamllint" yamllint -c .yamllint manifests helm
else
  warn "yamllint missing (CI runs it) - skipped"
fi

if command -v kubeconform >/dev/null 2>&1; then
  run "kubeconform manifests" bash -c "kubeconform -strict -summary -ignore-missing-schemas -cache '${CACHE_DIR}/kubeconform-schemas' \$(find manifests -name '*.yaml')"
else
  warn "kubeconform missing (CI runs it) - skipped"
fi

if command -v python3 >/dev/null 2>&1; then
  run "python compile" python3 -m compileall -q src scripts tests
fi

(( FAILED == 0 )) || die "${FAILED} lint check(s) failed"
ok "lint passed"
