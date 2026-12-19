#!/usr/bin/env bash
# NFS export of the mirror data on tiny-t6-k3s (10.50.0.26) for the mirror sync VMs.
# Host service on purpose (kernel nfsd), not a k3s pod: see README.md. Idempotent; run as root on t6.
#
#   Export : /mnt/mirror/data  rw, no_root_squash (sync jobs run as root and own the tree)
#   Clients: 10.50.0.30-10.50.0.39 (Proxmox VMs of the sync cluster) + localhost for tests
#   Proto  : NFSv4.2 only -> one TCP port (2049), no rpcbind/mountd needed by clients
#   Guard  : nftables table inet nfs_guard drops 2049 from anyone else (exports alone are not enough)
#
# Change the client range: edit CLIENTS below and ALLOWED in nfs-guard.nft section, re-run.
set -euo pipefail

EXPORT=/mnt/mirror/data
CLIENTS="10.50.0.30/31 10.50.0.32/29 10.10.25.0/24"      # 10.50.0.30-39 + JK vlan25-jk (10.10.25.0/24)
ALLOWED="127.0.0.1, 10.50.0.30-10.50.0.39, 10.10.25.0/24"  # same ranges, nft syntax
OPTS="rw,async,no_subtree_check,no_root_squash,fsid=1001"

[ -d "$EXPORT" ] || { echo "missing $EXPORT"; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# 1. package (fresh install exports nothing: /etc/exports is empty)
if ! dpkg -s nfs-kernel-server >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq nfs-kernel-server
fi
systemctl stop nfs-server 2>/dev/null || true

# 2. firewall first, so the export is never reachable unguarded
cat > /etc/nfs-guard.nft <<EOF
# Managed by mirror.kst.asia/nfs/install.sh - only the mirror sync VMs may reach NFS.
table inet nfs_guard
delete table inet nfs_guard
table inet nfs_guard {
  set allowed4 {
    type ipv4_addr
    flags interval
    elements = { ${ALLOWED} }
  }
  chain input {
    type filter hook input priority -5; policy accept;
    tcp dport 2049 ip saddr != @allowed4 drop
    udp dport 2049 ip saddr != @allowed4 drop
    meta nfproto ipv6 tcp dport 2049 iifname != "lo" drop
    meta nfproto ipv6 udp dport 2049 iifname != "lo" drop
  }
}
EOF

cat > /etc/systemd/system/nfs-guard.service <<'EOF'
[Unit]
Description=Restrict NFS (2049) on this host to the mirror sync VMs
Before=nfs-server.service
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nfs-guard.nft
ExecStop=/usr/sbin/nft delete table inet nfs_guard

[Install]
WantedBy=multi-user.target
# fail closed: nfs-server will not start if the guard could not be loaded
RequiredBy=nfs-server.service
EOF

# 3. NFSv4.2 only
mkdir -p /etc/nfs.conf.d
cat > /etc/nfs.conf.d/50-mirror.conf <<'EOF'
[nfsd]
vers3=n
vers4.0=n
vers4.1=n
vers4.2=y
threads=32
EOF

# 4. export
mkdir -p /etc/exports.d
{
  echo "# Managed by mirror.kst.asia/nfs/install.sh"
  line="$EXPORT"
  for c in $CLIENTS 127.0.0.1; do line="$line ${c}(${OPTS})"; done
  echo "$line"
} > /etc/exports.d/mirror.exports

systemctl daemon-reload
systemctl enable nfs-guard.service
systemctl restart nfs-guard.service
systemctl enable nfs-server.service
systemctl restart nfs-server.service
exportfs -ra

echo "== versions: $(cat /proc/fs/nfsd/versions)"
exportfs -v
nft list table inet nfs_guard | grep -E "elements|dport"
ss -lnt | grep ':2049 ' || { echo "nfsd not listening"; exit 1; }
