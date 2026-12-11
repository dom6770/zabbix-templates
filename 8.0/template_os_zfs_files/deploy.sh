#!/usr/bin/env bash
# Deploy userparameter_zfs.conf for "ZFS by Zabbix agent" to a host over ssh (as root).
#
# usage: deploy.sh [--cleanup] <host>
#
#   - aborts unless OpenZFS supports JSON output (2.3+)
#   - detects Zabbix agent 2 or agent and its include directory
#   - moves older ZFS UserParameter files (any file defining zfs.* keys) to
#     /root/zabbix-zfs-backup-<timestamp>/: duplicate keys stop the agent
#   - installs the new file, checks the config and the keys, restarts the agent;
#     on any failure the previous files are restored
#   --cleanup also removes the former community template's ZED scripts
#     (/etc/zfs/zed.d/*-zabbix.sh) and zabbix:last-* pool properties,
#     which the new template no longer uses. Without it they are only listed.
#
# The remote login shell may be fish, so the remote part runs via "bash -s".
set -euo pipefail

cleanup=0
if [ "${1:-}" = "--cleanup" ]; then
    cleanup=1
    shift
fi
if [ $# -ne 1 ]; then
    echo "usage: $0 [--cleanup] <host>" >&2
    exit 2
fi
host=$1
conf="$(dirname "$(readlink -f "$0")")/userparameter_zfs.conf"
[ -r "$conf" ] || { echo "missing $conf" >&2; exit 1; }

ssh "$host" bash -s -- "$cleanup" "$(base64 -w0 "$conf")" <<'REMOTE'
set -euo pipefail
cleanup=$1
conf_b64=$2
name=userparameter_zfs.conf
keys="zfs.pool.get zfs.pool.status.get zfs.dataset.get"

fail() { echo "ERROR: $*" >&2; exit 1; }

zpool status -j >/dev/null 2>&1 || fail "zpool status -j failed: OpenZFS 2.3+ is required ($(zfs version 2>/dev/null | head -1))"

if command -v zabbix_agent2 >/dev/null; then
    dir=/etc/zabbix/zabbix_agent2.d bin=zabbix_agent2 svc=zabbix-agent2
elif command -v zabbix_agentd >/dev/null; then
    dir=/etc/zabbix/zabbix_agentd.d bin=zabbix_agentd svc=zabbix-agent
else
    fail "no Zabbix agent installed"
fi
[ -d "$dir" ] || fail "$dir does not exist"
echo "agent: $bin, include dir: $dir"

backup=/root/zabbix-zfs-backup-$(date +%Y%m%d-%H%M%S)
mkdir -p "$backup"
[ -e "$dir/$name" ] && cp -p "$dir/$name" "$backup/"
moved=()
for f in "$dir"/*.conf; do
    [ -e "$f" ] && [ "$(basename "$f")" != "$name" ] || continue
    if grep -q '^UserParameter=zfs\.' "$f"; then
        mv "$f" "$backup/"
        moved+=("$(basename "$f")")
    fi
done
if [ ${#moved[@]} -gt 0 ]; then
    echo "moved to $backup: ${moved[*]}"
fi

rollback() {
    echo "rolling back" >&2
    rm -f "$dir/$name"
    cp -p "$backup"/*.conf "$dir/" 2>/dev/null || true
    systemctl restart "$svc" || true
    fail "$1"
}

echo "$conf_b64" | base64 -d > "$dir/$name.tmp"
chmod 0644 "$dir/$name.tmp"
mv "$dir/$name.tmp" "$dir/$name"

"$bin" -T >/dev/null 2>&1 || rollback "$bin -T: configuration test failed"
for k in $keys; do
    out=$("$bin" -t "$k" 2>&1) || rollback "$k: $out"
    case $out in
        *NOTSUPPORTED*|*"[m|"*) rollback "$k: $out" ;;
    esac
    echo "ok: $k"
done
# the agent runs the commands as user zabbix: make sure that works without sudo
su -s /bin/sh zabbix -c '/sbin/zpool status -j >/dev/null' || rollback "zpool status -j fails as user zabbix"

systemctl restart "$svc"
sleep 2
systemctl is-active --quiet "$svc" || rollback "$svc did not start: $(journalctl -u "$svc" -n 5 --no-pager)"
echo "installed $dir/$name, $svc restarted"
rmdir "$backup" 2>/dev/null || true

# leftovers of the former community template (ZED scripts + pool properties)
zed=$(ls /etc/zfs/zed.d/*-zabbix.sh 2>/dev/null || true)
props=$(zfs get -H -o name,property -s local all 2>/dev/null | awk '$2 ~ /^zabbix:/' || true)
if [ -z "$zed$props" ]; then
    exit 0
fi
if [ "$cleanup" = 1 ]; then
    if [ -n "$zed" ]; then
        rm -f $zed
        systemctl restart zfs-zed
        echo "removed ZED scripts: $(echo $zed)"
    fi
    if [ -n "$props" ]; then
        echo "$props" | while read -r ds prop; do
            zfs inherit "$prop" "$ds"
        done
        echo "removed properties: $(echo "$props" | awk '{print $1":"$2}' | xargs)"
    fi
else
    echo "unused leftovers (remove with --cleanup):"
    if [ -n "$zed" ]; then echo "  ZED scripts: $(echo $zed)"; fi
    if [ -n "$props" ]; then echo "  properties: $(echo "$props" | awk '{print $1":"$2}' | xargs)"; fi
fi
REMOTE
