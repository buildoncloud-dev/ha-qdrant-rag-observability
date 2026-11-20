#!/usr/bin/env bash
# kind cluster lifecycle: ensure (idempotent), delete, status.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KIND_CFG="${REPO_ROOT}/manifests/kind/cluster.yaml"

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "${CLUSTER}"; }
cluster_healthy() { cluster_exists && kubectl --request-timeout=10s get --raw /readyz >/dev/null 2>&1; }

cmd_ensure() {
  if cluster_healthy; then
    ok "cluster '${CLUSTER}' already healthy - skipping creation"
    kubectl config use-context "kind-${CLUSTER}" >/dev/null
    return 0
  fi
  if cluster_exists; then
    warn "cluster '${CLUSTER}' exists but is not healthy - recreating"
    kind delete cluster --name "${CLUSTER}" >/dev/null 2>&1 || true
  fi
  info "creating kind cluster '${CLUSTER}' (1 control plane + 3 workers, ${KIND_NODE_IMAGE})"
  time kind create cluster --name "${CLUSTER}" --config "${KIND_CFG}" --image "${KIND_NODE_IMAGE}" --wait 180s
  kubectl config use-context "kind-${CLUSTER}" >/dev/null
  # wait for every node to be Ready; kind --wait only guarantees the control plane
  wait_until 120 "all 4 nodes Ready" bash -c \
    "[[ \$(kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready ') -eq 4 ]]" \
    || die "nodes did not become Ready: $(kubectl get nodes 2>&1 | tr '\n' ';')"
  kubectl get nodes -o wide
}

cmd_delete() {
  if cluster_exists; then
    info "deleting kind cluster '${CLUSTER}'"
    kind delete cluster --name "${CLUSTER}"
  else
    ok "cluster '${CLUSTER}' does not exist"
  fi
}

cmd_status() { kubectl get nodes -o wide && kubectl get pods -A; }

case "${1:-ensure}" in
  ensure) cmd_ensure ;;
  delete) cmd_delete ;;
  status) cmd_status ;;
  *) die "usage: cluster.sh [ensure|delete|status]" ;;
esac
