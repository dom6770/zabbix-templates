#!/usr/bin/env bash
# Deploy the host-side files of a template (<template>_files/ folder) to a host over ssh (as root).
#
# usage: tools/deploy_agent_files.sh <template_files_dir> <host>
#   e.g. tools/deploy_agent_files.sh 8.0/template_os_directory_size_files myhost
#        tools/deploy_agent_files.sh 7.0/template_os_domain_join_files myhost
#
# Files are placed by name:
#   zbx_*.sh              -> /usr/local/bin/            (0755)
#   sudoers_<name>        -> /etc/sudoers.d/<name>      (0440, checked with visudo first)
#   userparameter_*.conf  -> agent include directory    (0644, agent 2 or agent detected)
#   <name>.conf.example   -> /etc/zabbix/<name>.conf    (0644, only if it does not exist yet)
# Anything else (e.g. deploy.sh) is ignored. Templates with a deploy.sh of their own
# (ZFS) should use that one.
#
# Then: visudo -c, agent config test, every UserParameter key without parameters
# is tested with "<agent> -t", the agent is restarted. On any failure, overwritten
# files are restored and new ones removed. Replaced files are kept in
# /root/zabbix-deploy-backup-<timestamp>/.
#
# The remote login shell may be fish, so the remote part runs via "bash -s".
set -euo pipefail

if [ $# -ne 2 ]; then
    echo "usage: $0 <template_files_dir> <host>" >&2
    exit 2
fi
src=${1%/}
host=$2
[ -d "$src" ] || { echo "not a directory: $src" >&2; exit 1; }
ls "$src"/userparameter_*.conf >/dev/null 2>&1 || { echo "no userparameter_*.conf in $src" >&2; exit 1; }

payload=$(tar -C "$src" -czf - --exclude=deploy.sh . | base64 -w0)
[ ${#payload} -lt 100000 ] || { echo "files too large to pass as argument" >&2; exit 1; }

ssh "$host" bash -s -- "$payload" <<'REMOTE'
set -euo pipefail
payload=$1

fail() { echo "ERROR: $*" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo "$payload" | base64 -d | tar -xz -C "$work"

if command -v zabbix_agent2 >/dev/null; then
    dir=/etc/zabbix/zabbix_agent2.d bin=zabbix_agent2 svc=zabbix-agent2
elif command -v zabbix_agentd >/dev/null; then
    dir=/etc/zabbix/zabbix_agentd.d bin=zabbix_agentd svc=zabbix-agent
else
    fail "no Zabbix agent installed"
fi
[ -d "$dir" ] || fail "$dir does not exist"
echo "agent: $bin, include dir: $dir"

backup=/root/zabbix-deploy-backup-$(date +%Y%m%d-%H%M%S)
mkdir -p "$backup"
installed=()

rollback() {
    echo "rolling back" >&2
    local d b
    for d in "${installed[@]}"; do
        b="$backup/$(echo "$d" | tr / _)"
        if [ -e "$b" ]; then cp -p "$b" "$d"; else rm -f "$d"; fi
    done
    systemctl restart "$svc" || true
    fail "$1"
}

# put FILE DEST MODE: install atomically, back up what it replaces
put() {
    if [ -e "$2" ]; then
        if cmp -s "$1" "$2"; then
            chmod "$3" "$2"
            echo "unchanged: $2"
            return
        fi
        cp -p "$2" "$backup/$(echo "$2" | tr / _)"
    fi
    install -m "$3" "$1" "$2.deploy-tmp"
    mv "$2.deploy-tmp" "$2"
    installed+=("$2")
    echo "installed: $2"
}

keys=()
for f in "$work"/*; do
    name=$(basename "$f")
    case $name in
        zbx_*.sh)
            put "$f" "/usr/local/bin/$name" 0755 ;;
        sudoers_*)
            command -v visudo >/dev/null || rollback "sudo is not installed"
            visudo -cqf "$f" || rollback "$name: sudoers syntax error"
            put "$f" "/etc/sudoers.d/${name#sudoers_}" 0440 ;;
        userparameter_*.conf)
            put "$f" "$dir/$name" 0644
            while IFS= read -r k; do keys+=("$k"); done < <(sed -n 's/^UserParameter=\([^,]*\),.*/\1/p' "$f") ;;
        *.conf.example)
            dest=/etc/zabbix/${name%.example}
            if [ -e "$dest" ]; then
                echo "kept existing: $dest"
            else
                put "$f" "$dest" 0644
            fi ;;
        *)
            echo "ignored: $name" ;;
    esac
done

if command -v visudo >/dev/null; then
    visudo -cq || rollback "visudo -c failed"
fi
# "<agent> -t" runs as root: check separately that user zabbix may sudo each script
if ls "$work"/sudoers_* >/dev/null 2>&1; then
    allowed=$(sudo -l -U zabbix 2>&1)
    for f in "$work"/zbx_*.sh; do
        [ -e "$f" ] || continue
        script=/usr/local/bin/$(basename "$f")
        case $allowed in
            *"$script"*) echo "ok: zabbix may sudo $script" ;;
            *) rollback "sudo rule for $script not effective for user zabbix" ;;
        esac
    done
fi
"$bin" -T >/dev/null 2>&1 || rollback "$bin -T: configuration test failed"
for k in "${keys[@]}"; do
    case $k in
        *'[*]')
            echo "not tested (needs parameters): $k"
            continue ;;
    esac
    out=$("$bin" -t "$k" 2>&1) || rollback "$k: $out"
    case $out in
        *NOTSUPPORTED*|*"[m|"*) rollback "$k: $out" ;;
    esac
    echo "ok: $k"
done

systemctl restart "$svc"
sleep 2
systemctl is-active --quiet "$svc" || rollback "$svc did not start: $(journalctl -u "$svc" -n 5 --no-pager)"
echo "$svc restarted"
if rmdir "$backup" 2>/dev/null; then
    :
else
    echo "replaced files backed up in $backup"
fi
REMOTE
