# NFS export of the mirror data (tiny-t6-k3s)

The mirror tree `/mnt/mirror/data` (14T KIOXIA NVMe on node tiny-t6-k3s, 10.50.0.26) is exported
read/write over NFS so the sync cron jobs can run from a separate cluster (Proxmox VMs). nginx on
t6 keeps serving mirror.sg from the local disk; serving does not depend on NFS.

| | |
|---|---|
| Server | `10.50.0.26` (tiny-t6-k3s host, kernel nfsd, systemd `nfs-server`) |
| Export | `/mnt/mirror/data`, `rw,async,no_subtree_check,no_root_squash,fsid=1001` |
| Clients | `10.50.0.30` - `10.50.0.39` (VM range; widen in `install.sh`) |
| Protocol | NFSv4.2 only, TCP 2049 |
| Firewall | nft table `inet nfs_guard` (unit `nfs-guard.service`) drops 2049 from all other sources |

## Why on the host, not a k3s pod

Kernel nfsd is a host-wide service: an "NFS server pod" still needs privileged + host network + host
modules, so it isolates nothing. The userspace alternative (nfs-ganesha) is much slower on a tree with
millions of files and hard links. On the host, the clients' writes do not depend on k3s/Cilium
restarts or node drains of t6. The data is a node-local NVMe anyway, so k8s rescheduling buys nothing.
This directory keeps the config reproducible instead.

## Install / change

Run `install.sh` as root on t6 (idempotent). From the dev box without SSH, via a privileged pod:
see `install-pod.yaml` (`kubectl apply -f nfs/install-pod.yaml`, read its logs, delete it).

## Client side (sync cluster)

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: mirror-data
spec:
  capacity: {storage: 13Ti}
  accessModes: [ReadWriteMany]
  persistentVolumeReclaimPolicy: Retain
  mountOptions: [nfsvers=4.2, hard, noatime, nconnect=8]
  nfs:
    server: 10.50.0.26
    path: /mnt/mirror/data
```

## Notes / risks

- `no_root_squash`: root on an allowed client is root on the mirror tree. Only list real sync VM IPs.
- `async`: the server acks writes before they hit disk. A t6 crash can lose the last seconds of a
  sync; the next rsync run repairs it. Acceptable for re-syncable mirror data, not for anything else.
- Exactly one writer per distro. When the new cluster takes over a job, scale this repo's
  `mirror-cron-rsync` down first (or remove that job), otherwise two `--delete` syncs fight.
- Excludes for a distro must be added before the sync runs, and excluded paths must be deleted by
  hand: rsync never removes files that are excluded.
