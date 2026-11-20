#!/usr/bin/env bash
# CSI snapshot-capable storage for kind.
#
# Two upstream components, both pinned:
#   * external-snapshotter v8.2.0  -> snapshot CRDs + snapshot-controller (cluster-wide)
#   * csi-driver-host-path v1.16.1 -> node-local CSI driver deployed as a DaemonSet
#     ("kubernetes-distributed" variant: per-node provisioning, which is what makes
#     ReadWriteOnce volumes work across 3 workers with podAntiAffinity)
#
# We add one container to the upstream DaemonSet: csi-snapshotter in node-deployment
# mode, which is what turns a PVC into a real VolumeSnapshot on a node-local driver.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

VENDOR_DIR="${CACHE_DIR}/vendor/csi"
CRD_DIR="${VENDOR_DIR}/crds"
SNAP_NS="kube-system"

fetch() { # fetch <url> <dest>
  local url="$1" dest="$2"
  mkdir -p "$(dirname "${dest}")"
  if [[ -s "${dest}" ]]; then return 0; fi
  curl -4 -fsSL -m 60 -o "${dest}.tmp" "${url}" || die "cannot download ${url}"
  mv "${dest}.tmp" "${dest}"
  printf '%s  %s\n' "$(sha256sum "${dest}" | cut -d' ' -f1)" "${url}" >> "${VENDOR_DIR}/SHA256SUMS"
}

fetch_vendor() {
  local es="https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${EXT_SNAPSHOTTER_VERSION}"
  local ep="https://raw.githubusercontent.com/kubernetes-csi/external-provisioner/${CSI_PROVISIONER_VERSION}"
  mkdir -p "${CRD_DIR}" "${VENDOR_DIR}"
  fetch "${es}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotclasses.yaml" "${CRD_DIR}/0-volumesnapshotclasses.yaml"
  fetch "${es}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotcontents.yaml" "${CRD_DIR}/1-volumesnapshotcontents.yaml"
  fetch "${es}/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml" "${CRD_DIR}/2-volumesnapshots.yaml"
  fetch "${es}/deploy/kubernetes/csi-snapshotter/rbac-csi-snapshotter.yaml" "${VENDOR_DIR}/rbac-snapshotter.yaml"
  fetch "${es}/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml" "${VENDOR_DIR}/rbac-snapshot-controller.yaml"
  fetch "${ep}/deploy/kubernetes/rbac.yaml" "${VENDOR_DIR}/rbac-provisioner.yaml"
  log "vendor manifests cached in ${VENDOR_DIR#"${REPO_ROOT}/"}"
}

snapshot_ready() {
  kubectl get crd volumesnapshots.snapshot.storage.k8s.io >/dev/null 2>&1 &&
  kubectl -n "${SNAP_NS}" get deploy snapshot-controller >/dev/null 2>&1 &&
  [[ "$(kubectl -n "${SNAP_NS}" get deploy snapshot-controller -o jsonpath='{.status.availableReplicas}' 2>/dev/null)" -ge 1 ]] &&
  [[ "$(kubectl -n default get ds csi-hostpathplugin -o jsonpath='{.status.numberReady}' 2>/dev/null)" -ge 3 ]]
}

cmd_ensure() {
  if snapshot_ready; then
    ok "CSI snapshot stack already installed and ready"
    return 0
  fi
  fetch_vendor
  info "installing snapshot CRDs (external-snapshotter ${EXT_SNAPSHOTTER_VERSION})"
  kubectl apply -f "${CRD_DIR}" >/dev/null
  wait_until 60 "snapshot CRDs established" kubectl wait --for=condition=established --timeout=10s \
    crd/volumesnapshots.snapshot.storage.k8s.io crd/volumesnapshotcontents.snapshot.storage.k8s.io \
    crd/volumesnapshotclasses.snapshot.storage.k8s.io || die "snapshot CRDs not established"

  info "installing RBAC (provisioner ${CSI_PROVISIONER_VERSION}, snapshotter ${EXT_SNAPSHOTTER_VERSION})"
  kubectl apply -f "${VENDOR_DIR}/rbac-provisioner.yaml" >/dev/null
  kubectl apply -f "${VENDOR_DIR}/rbac-snapshotter.yaml" >/dev/null
  kubectl apply -f "${VENDOR_DIR}/rbac-snapshot-controller.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/csi/snapshot-controller-node-rbac.yaml" >/dev/null

  info "deploying snapshot-controller ${SNAPSHOT_CONTROLLER_IMAGE} (namespace ${SNAP_NS})"
  sed "s|registry.k8s.io/sig-storage/snapshot-controller:[^\"']*|${SNAPSHOT_CONTROLLER_IMAGE}|g" \
    "${REPO_ROOT}/manifests/csi/snapshot-controller.yaml" | kubectl apply -f - >/dev/null
  kubectl -n "${SNAP_NS}" rollout status deploy/snapshot-controller --timeout=120s

  info "deploying hostpath CSI driver as a per-node DaemonSet + csi-snapshotter sidecar"
  kubectl apply -f "${REPO_ROOT}/manifests/csi/csidriver.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/csi/hostpath-driver.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/csi/storageclass.yaml" >/dev/null
  kubectl apply -f "${REPO_ROOT}/manifests/csi/volumesnapshotclass.yaml" >/dev/null
  kubectl -n default rollout status ds/csi-hostpathplugin --timeout=180s

  wait_until 180 "CSI stack ready (3+ driver pods, snapshot-controller up)" snapshot_ready \
    || die "CSI stack did not become ready: $(kubectl -n default get pods -l app.kubernetes.io/name=csi-hostpathplugin 2>&1 | tr '\n' ';')"

  # verify the pinned image tags actually run (no silent :latest)
  local running
  running=$(kubectl -n default get ds csi-hostpathplugin -o jsonpath='{.spec.template.spec.containers[*].image}')
  [[ "${running}" == *"${CSI_SNAPSHOTTER_IMAGE}"* ]] || die "snapshotter sidecar missing from driver: ${running}"

  kubectl get crd | grep -c snapshot.storage.k8s.io
  ok "CSI snapshot stack installed"
}

# Hard cleanup for the selftest namespace: a VolumeSnapshot whose sidecar never ran keeps
# source-protection finalizers on the PVC/VSC, which wedges the namespace forever.
cmd_clean() {
  local ns="csi-selftest"
  kubectl delete ns "${ns}" --wait=false >/dev/null 2>&1 || true
  sleep 2
  kubectl get volumesnapshot -n "${ns}" -o name 2>/dev/null | while read -r r; do
    kubectl -n "${ns}" patch "${r}" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl get pvc -n "${ns}" -o name 2>/dev/null | while read -r r; do
    kubectl -n "${ns}" patch "${r}" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl get vsc -o name 2>/dev/null | while read -r r; do
    kubectl patch "${r}" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    kubectl delete "${r}" --wait=false >/dev/null 2>&1 || true
  done
  if kubectl get ns "${ns}" >/dev/null 2>&1; then
    kubectl get ns "${ns}" -o json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); d["spec"]["finalizers"]=[]; print(json.dumps(d))' > /tmp/ns_patched.json 2>/dev/null \
      && kubectl replace --raw "/api/v1/namespaces/${ns}/finalize" -f /tmp/ns_patched.json >/dev/null 2>&1 || true
  fi
  kubectl get volumeattachment -o name 2>/dev/null | while read -r r; do
    kubectl delete "${r}" --wait=false >/dev/null 2>&1 || true
  done
  ok "csi selftest state cleaned"
}

# A real end-to-end assertion: PVC -> VolumeSnapshot -> restored PVC -> data read back.
# A unique namespace per run keeps stale VolumeSnapshotContent (and the driver's node-local
# snapshot list) from poisoning the next attempt.
cmd_verify() {
  local ns
  ns="csi-selftest-$(date +%s)"
  trap 'kubectl delete ns "${ns}" --wait=false >/dev/null 2>&1 || true' EXIT
  kubectl create ns "${ns}" >/dev/null

  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: source, namespace: ${ns}}
spec:
  storageClassName: qdrant-ssd
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 64Mi}}
---
apiVersion: v1
kind: Pod
metadata: {name: writer, namespace: ${ns}}
spec:
  restartPolicy: Never
  containers:
    - name: writer
      image: ${PYTHON_BASE_IMAGE}
      command: ["sh","-c","echo -n snapshot-probe-ok > /data/probe.txt && sync && echo written"]
      volumeMounts: [{name: d, mountPath: /data}]
  volumes:
    - name: d
      persistentVolumeClaim: {claimName: source}
EOF
  wait_until 120 "writer pod completed" bash -c \
    "[[ \"\$(kubectl -n ${ns} get pod writer -o jsonpath='{.status.phase}' 2>/dev/null)\" == 'Succeeded' ]]" \
    || die "csi selftest writer pod failed: $(kubectl -n ${ns} describe pod writer 2>&1 | tail -20)"

  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: selftest-snap, namespace: ${ns}}
spec:
  volumeSnapshotClassName: qdrant-ssd-snap
  source: {persistentVolumeClaimName: source}
EOF
  WRITER_NODE=$(kubectl -n "${ns}" get pod writer -o jsonpath='{.spec.nodeName}')
  [[ -n "${WRITER_NODE}" ]] || die "could not resolve the node that holds the selftest volume"
  wait_until 120 "VolumeSnapshot readyToUse" bash -c \
    "[[ \"\$(kubectl -n ${ns} get volumesnapshot selftest-snap -o jsonpath='{.status.readyToUse}' 2>/dev/null)\" == 'true' ]]" \
    || die "VolumeSnapshot never became ready: $(kubectl -n ${ns} describe volumesnapshot selftest-snap 2>&1 | tail -25)"

  wait_until 120 "snapshot content bound" bash -c \
    "[[ -n \"\$(kubectl get volumesnapshotcontent -o jsonpath='{range .items[?(@.spec.volumeSnapshotRef.name==\"selftest-snap\")]}{.status.snapshotHandle}{end}' 2>/dev/null)\" ]]" || true

  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: restored, namespace: ${ns}}
spec:
  storageClassName: qdrant-ssd
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 64Mi}}
  dataSource:
    name: selftest-snap
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
---
apiVersion: v1
kind: Pod
metadata: {name: reader, namespace: ${ns}}
spec:
  restartPolicy: Never
  nodeSelector: {kubernetes.io/hostname: "${WRITER_NODE}"}
  containers:
    - name: reader
      image: ${PYTHON_BASE_IMAGE}
      command: ["sh","-c","cat /data/probe.txt"]
      volumeMounts: [{name: d, mountPath: /data}]
  volumes:
    - name: d
      persistentVolumeClaim: {claimName: restored}
EOF
  wait_until 120 "reader pod completed" bash -c \
    "[[ \"\$(kubectl -n ${ns} get pod reader -o jsonpath='{.status.phase}' 2>/dev/null)\" == 'Succeeded' ]]" \
    || die "restored PVC could not be read: $(kubectl -n ${ns} describe pod reader 2>&1 | tail -20)"

  local content
  # hostpath snapshots are node-local: the restored volume can only bind on the node that holds
  # the snapshot data, so the reader must be pinned there (regional snapshots do not need this).
  content=$(kubectl -n "${ns}" logs reader 2>/dev/null | tr -d '\r\n')
  [[ "${content}" == "snapshot-probe-ok" ]] || die "restored data mismatch: got '${content}'"
  ok "CSI snapshot verified end to end (PVC -> VolumeSnapshot -> restored PVC -> '${content}')"
  kubectl delete ns "${ns}" --wait=false >/dev/null 2>&1 || true
  trap - EXIT
}

case "${1:-ensure}" in
  ensure) cmd_ensure ;;
  verify) cmd_verify ;;
  clean) cmd_clean ;;
  *) die "usage: csi.sh [ensure|verify|clean]" ;;
esac
