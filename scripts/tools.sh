#!/usr/bin/env bash
# Install the local helpers the evidence pipeline needs. Idempotent; no cluster required.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need python3

pip_install() { python3 -m pip install --user --quiet --disable-pip-version-check "$@"; }

info "python packages (matplotlib for charts, pytest for unit tests, yamllint for YAML)"
python3 - <<'PY'
import importlib.util, sys
missing = [m for m in ("matplotlib", "pytest", "yaml") if importlib.util.find_spec(m) is None]
print(" ".join(missing))
PY
for pkg in $(python3 -c "
import importlib.util
print(' '.join(m for m in ('matplotlib','pytest','yaml') if importlib.util.find_spec(m) is None))"); do
  case "${pkg}" in
    matplotlib) pip_install "matplotlib==3.9.2" ;;
    pytest) pip_install "pytest==8.3.3" ;;
    yaml) pip_install "PyYAML==6.0.2" ;;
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
    ok "kubeconform ${KC_VERSION} installed to .cache/bin (add it to PATH to use it)"
  else
    warn "could not download kubeconform (lint will skip schema validation)"
  fi
fi

ok "tools ready"
