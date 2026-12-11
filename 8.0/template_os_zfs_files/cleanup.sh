#!/bin/bash
# Leftovers of the former community template "ZFS on Linux", unused by "ZFS by Zabbix agent":
# its UserParameter file, ZED scripts and zabbix:* pool properties.
#
# Not installed: run on the host by tools/deploy_agent_files.sh after a successful deploy.
# usage: cleanup.sh report|apply <agent include dir>
#   report  list what would be removed (default of the deploy script)
#   apply   remove it (deploy script with --cleanup); pool data is not touched,
#           "zfs inherit" only drops the zabbix:* user properties
set -euo pipefail
mode=$1
dir=$2

conf=$(grep -l '^UserParameter=zfs\.' "$dir"/*.conf 2>/dev/null | grep -v '/userparameter_zfs\.conf$' || true)
zed=$(ls /etc/zfs/zed.d/*-zabbix.sh 2>/dev/null || true)
props=$(zfs get -H -o name,property -s local all 2>/dev/null | awk '$2 ~ /^zabbix:/' || true)

if [ -z "$conf$zed$props" ]; then
    exit 0
fi
if [ "$mode" = apply ]; then
    if [ -n "$conf" ]; then
        rm -f $conf
        echo "removed old UserParameter files: $(echo $conf)"
    fi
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
    echo "unused leftovers of the old ZFS template (remove with --cleanup):"
    if [ -n "$conf" ]; then echo "  UserParameter files: $(echo $conf)"; fi
    if [ -n "$zed" ]; then echo "  ZED scripts: $(echo $zed)"; fi
    if [ -n "$props" ]; then echo "  properties: $(echo "$props" | awk '{print $1":"$2}' | xargs)"; fi
fi
