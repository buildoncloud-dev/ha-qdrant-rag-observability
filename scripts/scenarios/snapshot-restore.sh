#!/usr/bin/env bash
# 06 - VolumeSnapshot: CSI snapshot of the Qdrant snapshot volume, restored into a NEW
# collection, verified by exact point count and a live query.
#
# Why a dedicated single-shard collection: in a distributed Qdrant deployment
# `POST /collections/{c}/snapshots` snapshots only the shards **local to that node**.
# For a 3-shard/2-replica collection that is ~2/3 of the data (measured: 669/1000), which is a
# shard-level backup, not a collection-level one. So the DR unit here is a collection that fits
# in one shard (1 shard, 1 replica), which is exactly what a per-tenant index looks like.
# The multi-shard caveat is documented in docs/BENCHMARKS.md and docs/RUNBOOK.md.
source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
set -o pipefail
scenario_begin snapshot-restore

SRC_COLLECTION="${SOURCE_COLLECTION:-dr_demo}"
DST_COLLECTION="${RESTORED_COLLECTION:-dr_demo_restored}"
DOCS="${DR_DOCS:-2000}"
VS_NAME="qdrant-snap-dr-demo"
T0=$(now_ms)

# ---------------------------------------------------------------- 0. clean previous run
kubectl -n qdrant delete job restore-snapshot --ignore-not-found >/dev/null 2>&1 || true
kubectl -n qdrant delete volumesnapshot "${VS_NAME}" --ignore-not-found >/dev/null 2>&1 || true
kubectl -n qdrant delete pvc qdrant-restored --ignore-not-found >/dev/null 2>&1 || true
kubectl -n rag exec deploy/rag-api -- python -c "
import httpx, config
httpx.delete(f'{config.QDRANT_URL}/collections/${DST_COLLECTION}', timeout=30)
" >/dev/null 2>&1 || true

# ---------------------------------------------------------------- 1. source data
info "ensuring ${SRC_COLLECTION} exists (1 shard, 1 replica) with ${DOCS} points"
kubectl -n rag exec deploy/rag-api -- python cli.py create-collection "${SRC_COLLECTION}" \
  --shards 1 --replicas 1 --kind none >/dev/null 2>&1 || true
src_count=$(qdrant_count "${SRC_COLLECTION}")
if [[ "${src_count:-0}" -lt "${DOCS}" ]]; then
  kubectl -n rag exec -i deploy/rag-api -- python - "${SRC_COLLECTION}" "${DOCS}" <<'PY' >/dev/null
import json, sys, urllib.request
collection, n = sys.argv[1], int(sys.argv[2])
docs = [{"id": 900000 + i, "text": f"dr-{i}: raft shard vector snapshot restore latency replica {i}"} for i in range(n)]
req = urllib.request.Request("http://localhost:8080/v1/ingest",
                             data=json.dumps({"collection": collection, "docs": docs}).encode(),
                             headers={"Content-Type": "application/json"})
print(json.load(urllib.request.urlopen(req, timeout=300))["points_written"])
PY
  for _ in $(seq 1 90); do
    src_count=$(qdrant_count "${SRC_COLLECTION}")
    [[ "${src_count:-0}" -ge "${DOCS}" ]] && break
    sleep 2
  done
fi
assert_ge "${SRC_COLLECTION} holds ${DOCS} points" "${src_count}" "${DOCS}"

# The shard is on exactly one pod (1 shard, 1 replica). Every node has the collection's
# metadata directory, so the storage path is NOT a reliable signal - ask Qdrant which peer
# reports local shards for this collection.
SNAP_POD=$(kubectl -n rag exec deploy/rag-api -- python cli.py shard-home "${SRC_COLLECTION}" 2>/dev/null | tail -1)
assert_that "located the pod that owns the shard (${SNAP_POD})" test -n "${SNAP_POD}"
NS_SNAP="qdrant-snapshots-${SNAP_POD}"

# ---------------------------------------------------------------- 2. Qdrant collection snapshot
info "creating a collection snapshot of ${SRC_COLLECTION} on ${SNAP_POD}"
pf_start qdrant "pod/${SNAP_POD}" 16334 6333 >/dev/null
wait_until 30 "port-forward to ${SNAP_POD}" http_ok "http://127.0.0.1:16334/readyz" || die "port-forward failed"
snap_json=$(curl -s -X POST "http://127.0.0.1:16334/collections/${SRC_COLLECTION}/snapshots?wait=true")
snap_name=$(echo "${snap_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["name"])' 2>/dev/null || echo "")
assert_that "collection snapshot created (${snap_name})" test -n "${snap_name}"
record_event "${SCENARIO_NAME}" snapshot_created "${snap_name}"
measure "snapshot_create_seconds" "$(awk -v ms=$(( $(now_ms) - T0 )) 'BEGIN{printf "%.1f", ms/1000}')" "s"

ls_out=$(kubectl -n qdrant exec "${SNAP_POD}" -- sh -c "ls -l /qdrant/snapshots/${SRC_COLLECTION}/" 2>&1 | grep -v Defaulted)
echo "${ls_out}" | tee "${LOGS_DIR}/${SCENARIO_NAME}/snapshot-files.txt"
assert_that "snapshot file present on the CSI volume" bash -c "echo '${ls_out}' | grep -q '${snap_name}'"
# A snapshot taken on a peer that holds no local shard is tiny and restores zero points.
# Guard the trap explicitly instead of assuming the file is meaningful.
snap_bytes=$(echo "${ls_out}" | grep "${snap_name}$" | awk '{print $5}' | head -1)
snap_bytes="${snap_bytes:-0}"
assert_ge "snapshot file is not suspiciously small (${snap_bytes} bytes)" "${snap_bytes}" "100000"
measure "snapshot_file_bytes" "${snap_bytes}" "bytes"

# ---------------------------------------------------------------- 3. CSI VolumeSnapshot
t1=$(now_ms)
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: ${VS_NAME}
  namespace: qdrant
  labels: {app.kubernetes.io/part-of: ha-qdrant-rag-observability}
spec:
  volumeSnapshotClassName: qdrant-ssd-snap
  source:
    persistentVolumeClaimName: ${NS_SNAP}
EOF
ready=0
for _ in $(seq 1 90); do
  state=$(kubectl -n qdrant get volumesnapshot "${VS_NAME}" -o jsonpath='{.status.readyToUse}' 2>/dev/null)
  if [[ "${state}" == "true" ]]; then ready=1; break; fi
  sleep 2
done
assert_eq "VolumeSnapshot of ${NS_SNAP} readyToUse" "${ready}" "1"
csi_ms=$(( $(now_ms) - t1 ))
record_event "${SCENARIO_NAME}" csi_snapshot_ready "${csi_ms}ms"
measure "csi_snapshot_seconds" "$(awk -v ms="${csi_ms}" 'BEGIN{printf "%.1f", ms/1000}')" "s"
restore_size=$(kubectl -n qdrant get volumesnapshot "${VS_NAME}" -o jsonpath='{.status.restoreSize}')
assert_that "snapshot reports a restore size (${restore_size})" test -n "${restore_size}"

# ---------------------------------------------------------------- 4. restore into a new PVC + collection
t2=$(now_ms)
SNAP_FILE="/snapshots/${SRC_COLLECTION}/${snap_name}"
# A hostpath CSI snapshot lives on one node, so the restored volume can only bind there.
# WaitForFirstConsumer asks the scheduler to choose first, so the Job must be pinned to that
# node (with regional snapshots - EBS/PD/Disk - this constraint disappears).
SNAP_NODE=$(kubectl -n qdrant get pod "${SNAP_POD}" -o jsonpath='{.spec.nodeName}')
assert_that "snapshot node resolved (${SNAP_NODE})" test -n "${SNAP_NODE}"
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: qdrant-restored
  namespace: qdrant
  labels: {app.kubernetes.io/part-of: ha-qdrant-rag-observability}
spec:
  storageClassName: qdrant-ssd
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 2Gi}}
  dataSource:
    name: ${VS_NAME}
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
---
apiVersion: batch/v1
kind: Job
metadata:
  name: restore-snapshot
  namespace: qdrant
  labels: {app.kubernetes.io/part-of: ha-qdrant-rag-observability}
spec:
  backoffLimit: 1
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      nodeSelector: {kubernetes.io/hostname: "${SNAP_NODE}"}
      securityContext: {fsGroup: 10001, runAsUser: 10001, runAsGroup: 10001}
      containers:
        - name: restore
          image: ${RAG_API_IMAGE}
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -e
              echo "mounted snapshot volume:"; ls -l /snapshots/${SRC_COLLECTION}/ 2>/dev/null || ls -l /snapshots
              python cli.py restore --file "${SNAP_FILE}" --collection ${DST_COLLECTION}
          env:
            - {name: QDRANT_URL, value: "http://qdrant.qdrant.svc.cluster.local:6333"}
          volumeMounts:
            - {name: snap, mountPath: /snapshots, readOnly: true}
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 512Mi}
      volumes:
        - name: snap
          persistentVolumeClaim: {claimName: qdrant-restored}
EOF

if ! kubectl -n qdrant wait --for=condition=complete job/restore-snapshot --timeout=240s; then
  kubectl -n qdrant logs job/restore-snapshot --tail=40 > "${LOGS_DIR}/${SCENARIO_NAME}/restore-job.log" 2>&1 || true
  kubectl -n qdrant describe pvc qdrant-restored > "${LOGS_DIR}/${SCENARIO_NAME}/restore-pvc.txt" 2>&1 || true
  die "restore job failed (see logs/scenario dump)"
fi
kubectl -n qdrant logs job/restore-snapshot > "${LOGS_DIR}/${SCENARIO_NAME}/restore-job.log" 2>&1 || true

restored_count=0
for _ in $(seq 1 60); do
  restored_count=$(qdrant_count "${DST_COLLECTION}")
  [[ "${restored_count:-0}" -ge "${src_count}" ]] && break
  sleep 2
done
restore_ms=$(( $(now_ms) - t2 ))
assert_eq "restored collection holds exactly ${src_count} points" "${restored_count}" "${src_count}"

search_out=$(kubectl -n rag exec -i deploy/rag-api -- python -c "
import json,urllib.request
req=urllib.request.Request('http://localhost:8080/v1/search',data=json.dumps({'collection':'${DST_COLLECTION}','query':'raft shard vector snapshot','top_k':5}).encode(),headers={'Content-Type':'application/json'})
print(json.dumps(json.load(urllib.request.urlopen(req,timeout=60))))")
hits=$(echo "${search_out}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["hits"]))')
assert_eq "restored collection answers a query" "${hits}" "5"

total_ms=$(( $(now_ms) - T0 ))
record_event "${SCENARIO_NAME}" restore_verified "${DST_COLLECTION} ${restored_count} points"
measure "restore_seconds" "$(awk -v ms="${restore_ms}" 'BEGIN{printf "%.1f", ms/1000}')" "s"
measure "restore_rto_seconds" "$(awk -v ms="${total_ms}" 'BEGIN{printf "%.1f", ms/1000}')" "s"
measure "restored_points" "${restored_count}" "points"

# evidence: the objects that prove the chain
{
  echo "# VolumeSnapshot"; kubectl -n qdrant get volumesnapshot "${VS_NAME}" -o yaml
  echo "# VolumeSnapshotContent"; kubectl get volumesnapshotcontent -o yaml | grep -A20 "${VS_NAME}" | head -40
  echo "# PVC"; kubectl -n qdrant get pvc qdrant-restored -o yaml
} > "${LOGS_DIR}/${SCENARIO_NAME}/snapshot-objects.yaml" 2>&1

scenario_end PASS
