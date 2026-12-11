#!/bin/bash
#
# zbx_domain_join.sh - Active Directory domain join health check for Zabbix.
#
# Companion script for the Zabbix template "Domain Join by Zabbix agent".
# Checks SSSD (sssctl, adcli) and/or Samba winbind (wbinfo, net ads) and prints
# a single JSON object to stdout.
#
# Must run as root (via sudo) and takes no arguments. Optional settings are read
# from /etc/zabbix/zbx_domain_join.conf (KEY=value, see the example file).
#
# Status values: 1 = OK, 0 = failed, -1 = not applicable / not checked.

set -u
export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

VERSION=1
CONF=/etc/zabbix/zbx_domain_join.conf

# Defaults, may be overridden in $CONF
TEST_USER=
CMD_TIMEOUT=5
KEYTAB=/etc/krb5.keytab

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

# JSON string literal
js() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\t'/\\t}
    s=${s//$'\r'/}
    s=$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')
    printf '"%s"' "$s"
}

# Collapse output to a single line, max. 255 characters
oneline() {
    printf '%s' "$1" | tr '\n\t\r' '   ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//' | cut -c1-255
}

# run CMD...: run with timeout; output (stdout+stderr) in $OUT, exit code in $RC
OUT=
RC=0
run() {
    OUT=$(timeout -k 2 "$CMD_TIMEOUT" "$@" 2>&1)
    RC=$?
    if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
        OUT="'$*' timed out after ${CMD_TIMEOUT}s${OUT:+: $OUT}"
    fi
    return "$RC"
}

# Read KEY=value from $CONF without sourcing it
conf_get() {
    [ -r "$CONF" ] || return 0
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | tail -n 1 |
        sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# svc_state "UNIT..." PROCESS: 1 if a unit is active (or, without systemd, the process runs)
svc_state() {
    local u
    if [ -d /run/systemd/system ] && have systemctl; then
        for u in $1; do
            systemctl is-active --quiet "$u" 2>/dev/null && { echo 1; return; }
        done
        echo 0
    elif pgrep -x "$2" >/dev/null 2>&1; then
        echo 1
    else
        echo 0
    fi
}

# Verify the keytab against the KDC: kinit with the machine account principal
# into a throw-away in-memory credential cache.
keytab_kinit() {
    local princ
    if ! have kinit || ! have klist; then
        OUT="kinit/klist not found (install krb5 client tools)"
        RC=2
        return 2
    fi
    princ=$(klist -k "$KEYTAB" 2>/dev/null | awk '$2 ~ /\$@/ { print $2; exit }')
    if [ -z "$princ" ]; then
        OUT="no machine account principal (NAME\$@REALM) found in $KEYTAB"
        RC=1
        return 1
    fi
    run env KRB5CCNAME=MEMORY:zbx_domain_join kinit -k -t "$KEYTAB" "$princ" &&
        OUT="kinit -k as $princ succeeded"
}

die_json() {
    printf '{"version":%s,"error":%s}\n' "$VERSION" "$(js "$1")"
    exit 0
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

[ "$(id -u)" -eq 0 ] || die_json "must be run as root (check the sudoers rule for the zabbix user)"
[ "$#" -eq 0 ] || die_json "no arguments expected"
have timeout || die_json "'timeout' (coreutils) not found"

v=$(conf_get TEST_USER);   [ -n "$v" ] && TEST_USER=$v
v=$(conf_get KEYTAB);      [ -n "$v" ] && KEYTAB=$v
v=$(conf_get CMD_TIMEOUT)
case $v in '' | *[!0-9]*) ;; *) [ "$v" -gt 0 ] && CMD_TIMEOUT=$v ;; esac

BACKENDS=

# ---------------------------------------------------------------------------
# Kerberos keytab
# ---------------------------------------------------------------------------

keytab_exists=0
keytab_age=-1
if [ -f "$KEYTAB" ]; then
    keytab_exists=1
    m=$(stat -c %Y "$KEYTAB" 2>/dev/null) && keytab_age=$(( $(date +%s) - m ))
fi

# ---------------------------------------------------------------------------
# SSSD
# ---------------------------------------------------------------------------

# Print "name<TAB>id_provider<TAB>ad_domain" for every enabled SSSD domain.
# Parsed from the config so domains do not vanish while sssd is down.
sssd_domains() {
    awk '
        function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
        function add(x)  { if (x != "" && !(x in seen)) { seen[x] = 1; order[++n] = x } }
        /^[[:space:]]*[#;]/ { next }
        /^[[:space:]]*\[.*\][[:space:]]*$/ {
            sec = trim($0); sec = trim(substr(sec, 2, length(sec) - 2))
            if (sec ~ /^domain\//) { dom = substr(sec, 8); add(dom) } else dom = ""
            next
        }
        /=/ {
            k = $0; sub(/=.*/, "", k); k = tolower(trim(k))
            v = $0; sub(/^[^=]*=/, "", v); v = trim(v)
            if (sec == "sssd" && k == "domains") {
                has_list = 1
                cnt = split(v, a, ",")
                for (i = 1; i <= cnt; i++) { x = trim(a[i]); if (x != "") { listed[x] = 1; add(x) } }
            } else if (dom != "" && k == "id_provider") prov[dom] = v
            else if (dom != "" && k == "ad_domain") addom[dom] = v
            else if (dom != "" && k == "enabled") en[dom] = tolower(v)
        }
        END {
            for (i = 1; i <= n; i++) {
                x = order[i]
                e = (x in en) ? en[x] : ""
                if (has_list) ok = (x in listed) || e == "true" || e == "1"
                else ok = !(e == "false" || e == "0")
                if (ok) printf "%s\t%s\t%s\n", x, (x in prov) ? prov[x] : "", (x in addom) ? addom[x] : ""
            }
        }' "$@"
}

SSSD_JSON=null
shopt -s nullglob
sssd_files=()
for f in /etc/sssd/sssd.conf /etc/sssd/conf.d/*.conf; do
    [ -f "$f" ] && [ -r "$f" ] && sssd_files+=("$f")
done
shopt -u nullglob

if { have sssd || [ -x /usr/sbin/sssd ]; } && [ "${#sssd_files[@]}" -gt 0 ]; then
    BACKENDS=sssd
    sssd_service=$(svc_state "sssd" sssd)
    doms=
    while IFS=$'\t' read -r name provider addomain; do
        [ -n "$name" ] || continue
        online=-1; online_msg=; servers=; join=-1; join_msg=

        if have sssctl; then
            if run sssctl domain-status -o "$name"; then
                case $OUT in
                    *"Online status: Online"*) online=1 ;;
                    *) online=0 ;;
                esac
            else
                online=0
            fi
            online_msg=$(oneline "$OUT")
            if [ "$online" -eq 1 ] && run sssctl domain-status -a "$name"; then
                servers=$(printf '%s\n' "$OUT" | sed -n '/^Active servers:/,$p' | sed -e '1d' -e '/^[[:space:]]*$/d' |
                    paste -sd ';' - | sed 's/;/; /g')
            fi
        else
            online_msg="sssctl not found (install sssd-tools)"
        fi

        if [ "$provider" = ad ]; then
            if [ "$keytab_exists" -ne 1 ]; then
                join=0; join_msg="keytab $KEYTAB not found"
            elif have adcli; then
                if [ "$KEYTAB" = /etc/krb5.keytab ]; then
                    run adcli testjoin --domain="${addomain:-$name}"
                else
                    run adcli testjoin --domain="${addomain:-$name}" --host-keytab="$KEYTAB"
                fi
                if [ "$RC" -eq 0 ]; then join=1; else join=0; fi
                join_msg=$(oneline "$OUT")
            else
                keytab_kinit
                case $RC in 0) join=1 ;; 2) join=-1 ;; *) join=0 ;; esac
                join_msg=$(oneline "$OUT")
            fi
        fi

        doms+="${doms:+,}{\"name\":$(js "$name"),\"provider\":$(js "$provider"),\"online\":$online,\"online_message\":$(js "$online_msg"),\"servers\":$(js "$servers"),\"join\":$join,\"join_message\":$(js "$join_msg")}"
    done < <(sssd_domains "${sssd_files[@]}" 2>/dev/null)

    SSSD_JSON="{\"service\":$sssd_service,\"domains\":[$doms]}"
fi

# ---------------------------------------------------------------------------
# Samba winbind (security = ads)
# ---------------------------------------------------------------------------

WINBIND_JSON=null
if have testparm && have wbinfo; then
    security=$(testparm -s --parameter-name=security 2>/dev/null | tr 'A-Z' 'a-z')
    if [ "$security" = ads ]; then
        BACKENDS=${BACKENDS:+$BACKENDS,}winbind
        realm=$(testparm -s --parameter-name=realm 2>/dev/null)
        workgroup=$(testparm -s --parameter-name=workgroup 2>/dev/null)
        wb_service=$(svc_state "winbind winbindd" winbindd)

        if run wbinfo -P; then ping=1; else ping=0; fi
        ping_msg=$(oneline "$OUT")
        if run wbinfo -t; then trust=1; else trust=0; fi
        trust_msg=$(oneline "$OUT")

        join=-1; join_msg="net not found"; dc=; offset=
        if have net; then
            if run net ads testjoin; then join=1; else join=0; fi
            join_msg=$(oneline "$OUT")
            if run net ads info; then
                dc=$(printf '%s\n' "$OUT" | sed -n 's/^LDAP server name: *//p' | head -n 1)
                offset=$(printf '%s\n' "$OUT" | sed -n 's/^Server time offset: *\(-\{0,1\}[0-9]\{1,\}\).*/\1/p' | head -n 1)
            fi
        fi

        WINBIND_JSON="{\"realm\":$(js "$realm"),\"workgroup\":$(js "$workgroup"),\"service\":$wb_service"
        WINBIND_JSON+=",\"ping_dc\":$ping,\"ping_dc_message\":$(js "$ping_msg")"
        WINBIND_JSON+=",\"trust\":$trust,\"trust_message\":$(js "$trust_msg")"
        WINBIND_JSON+=",\"join\":$join,\"join_message\":$(js "$join_msg"),\"dc\":$(js "$dc")"
        [ -n "$offset" ] && WINBIND_JSON+=",\"time_offset\":$offset"
        WINBIND_JSON+="}"
    fi
fi

# ---------------------------------------------------------------------------
# User lookup through NSS (end-to-end check, may be answered from cache)
# ---------------------------------------------------------------------------

user_status=-1
user_msg="TEST_USER not configured in $CONF"
if [ -n "$TEST_USER" ]; then
    if run id -- "$TEST_USER"; then user_status=1; else user_status=0; fi
    user_msg=$(oneline "$OUT")
fi

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

printf '{"version":%s,"error":"","backends":%s,' "$VERSION" "$(js "${BACKENDS:-none}")"
printf '"keytab":{"path":%s,"exists":%s,"age":%s},' "$(js "$KEYTAB")" "$keytab_exists" "$keytab_age"
printf '"user_lookup":{"user":%s,"status":%s,"message":%s},' "$(js "$TEST_USER")" "$user_status" "$(js "$user_msg")"
printf '"sssd":%s,"winbind":%s}\n' "$SSSD_JSON" "$WINBIND_JSON"
