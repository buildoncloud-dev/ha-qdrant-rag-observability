# ADR-0003: CSI VolumeSnapshots on kind via a per-node hostpath driver

- **Status**: accepted (with a documented limitation)
- **Date**: 2026-11-20
- **Supersedes**: nothing. This ADR records three upstream gotchas that cost real debugging time.

## Context

The brief requires taking a `VolumeSnapshot` and restoring it into a new collection on a
local cluster. kind has no CSI driver and no snapshot capability out of the box. Candidate
storage backends were evaluated against three hard requirements:

1. `ReadWriteOnce` volumes must work on **3 different nodes** (Qdrant's anti-affinity forbids
   co-location, and a single-node CSI driver would pin every PVC to one node).
2. `VolumeSnapshot` / `VolumeSnapshotContent` must be real (`snapshot.storage.k8s.io/v1`),
   not a tar-file imitation.
3. It must run inside WSL2 without privileged kernel modules, extra block devices or iSCSI.

## Decision

Use `kubernetes-csi/csi-driver-host-path` **v1.16.1 in its `kubernetes-distributed` form**:
a DaemonSet with per-node provisioning (`--node-deployment=true`, `--enable-capacity`,
CSIStorageCapacity published per node), StorageClass `qdrant-ssd`
(`WaitForFirstConsumer`, `allowVolumeExpansion`), plus `external-snapshotter` v8.2.0
(CRDs + `snapshot-controller` + a `csi-snapshotter` sidecar in node-deployment mode).

Three things had to be added to the upstream manifests, each verified by running it:

| Symptom | Cause | Fix |
|---|---|---|
| pods stuck `ContainerCreating`, `FailedAttachVolume: timed out waiting for external-attacher` | the `CSIDriver` object was missing, so the attach/detach controller assumed `attachRequired: true` while the deployment has no attacher | apply `CSIDriver hostpath.csi.k8s.io` with `attachRequired: false` |
| `0/4 nodes: did not have enough free storage` for a 64 Mi claim | `CSIDriver.storageCapacity: true` makes the scheduler read `CSIStorageCapacity`, which the provisioner only publishes with `--enable-capacity` | restore `--enable-capacity --capacity-ownerref-level=0` |
| `VolumeSnapshot` created, `readyToUse` never true, no errors anywhere | node-deployment snapshotters only claim VSCs labelled `snapshot.storage.kubernetes.io/managed-by=<node>`, which the controller only sets with `--enable-distributed-snapshotting=true`; and the sidecar needs `nodes` + PV/PVC read to resolve the volume's node | controller flag + `nodes` RBAC + PV/PVC read for the sidecar SA |

The snapshot scenario snapshots the **Qdrant snapshot PVC** (`qdrant-snapshots-qdrant-0`),
not the vector data PVC. Qdrant writes a self-contained collection snapshot (tar) there, so
the CSI snapshot captures a consistent, portable artifact; restoring it yields a new PVC, a
Job uploads the tar into a **new collection**, and the point count is compared.

## Consequences

- Real `VolumeSnapshot` objects, real `VolumeSnapshotContent`, real restore into a new PVC.
- **Node-local limitation**: an evicted Qdrant replica cannot be rescheduled while its node is
  drained, because the PV lives on that node. The `node-drain` scenario therefore asserts
  "service continues with 2/3 replicas" and "replica returns after uncordon", not
  "replica reschedules elsewhere". With EBS/PD/Disk CSI this limitation disappears.
- Restored volumes inherit the node affinity of the snapshot, so the restore Job is scheduled
  on the right node automatically (`WaitForFirstConsumer` + strict topology on restore).
- No kernel modules, no block devices: works inside WSL2 + Docker Desktop.

## Alternatives considered

| Alternative | Why not |
|---|---|
| Rancher `local-path` provisioner | simplest, but no CSI snapshots at all |
| `csi-driver-nfs` | snapshots unsupported |
| Longhorn | neighbours on iSCSI in the WSL2 kernel; heavy (3 replicas of the driver itself) |
| Piraeus/LINSTOR | needs DRBD kernel module, unavailable in kind nodes |
| Rook/Ceph | needs raw block devices and ~2 GB extra memory |
| Qdrant-native snapshot only (no CSI) | does not exercise `VolumeSnapshot`, which the brief explicitly asks for |
