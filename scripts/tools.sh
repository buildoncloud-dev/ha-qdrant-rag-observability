#!/usr/bin/env bash
# Install the local helpers the evidence pipeline needs. Idempotent; no cluster required.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need python3

pip_install() { python3 -m pip install --user --quiet --disable-pip-version-check "$@"; }

info "python packages (matplotlib for charts, pytest for unit tests, yamllint for YAML)"
python3 - <<'PY'
import importlib.util, sys
missing = [m for m in ("matplotlib", "pytest", "yaml", "prometheus_client", "httpx") if importlib.util.find_spec(m) is None]
print(" ".join(missing))
PY
for pkg in $(python3 -c "
import importlib.util
print(' '.join(m for m in ('matplotlib','pytest','yaml','prometheus_client','httpx') if importlib.util.find_spec(m) is None))"); do
  case "${pkg}" in
    matplotlib) pip_install "matplotlib==3.9.2" ;;
    pytest) pip_install "pytest==8.3.3" ;;
    yaml) pip_install "PyYAML==6.0.2" ;;
    prometheus_client) pip_install "prometheus-client==0.21.0" ;;
    httpx) pip_install "httpx==0.28.0" ;;
  esac
done

if ! command -v yamllint >/dev/null 2>&1; then
  pip_install "yamllint==1.35.1" || warn "could not install yamllint (lint will skip it)"
fi

if ! command -v kubeconform >/dev/null 2>&1; then
  KC_VERSION=0.6.7
  mkdir -p "${CACHE_DIR}/bin"
  if curl -4 -fsSL -m 120 "https://github.com/yannh/kubeconform/releases/download/v${KC_VERSION}/kubeconform-linux-amd64.tar.gz" \
      | tar -xz -C "${CACHE_DIR}/bin" kubeconform; then
    ok "kubeconform ${KC_VERSION} installed to .cache/bin (on PATH via lib.sh)"
  else
    warn "could not download kubeconform (lint will skip schema validation)"
  fi
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  SC_VERSION=0.10.0
  mkdir -p "${CACHE_DIR}/bin"
  if curl -4 -fsSL -m 120 "https://github.com/koalaman/shellcheck/releases/download/v${SC_VERSION}/shellcheck-v${SC_VERSION}.linux.x86_64.tar.xz" \
      -o "${CACHE_DIR}/shellcheck.tar.xz" \
     && tar -xJf "${CACHE_DIR}/shellcheck.tar.xz" -C "${CACHE_DIR}" \
     && mv "${CACHE_DIR}/shellcheck-v${SC_VERSION}/shellcheck" "${CACHE_DIR}/bin/shellcheck"; then
    ok "shellcheck ${SC_VERSION} installed to .cache/bin"
  else
    warn "could not install shellcheck (lint will skip it)"
  fi
fi

ok "tools ready"
