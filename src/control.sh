#!/bin/sh
###############################################################################
# control.sh - vpnroute addon control layer (M2)
#
# Bridges the official settings store (custom_settings.txt, vpnroute_* keys) to
# the untouched M1 engine. It NEVER routes packets itself: it regenerates the
# complete vpnroute.conf, then delegates to vpnroute.sh / vpnroute-resolve.sh.
#
# Subcommands: apply | enable | disable | status
###############################################################################

ADDON_DIR=/jffs/addons/vpnroute
CONF="$ADDON_DIR/vpnroute.conf"
ENGINE="$ADDON_DIR/vpnroute.sh"
RESOLVE="$ADDON_DIR/vpnroute-resolve.sh"
DOMAINS="$ADDON_DIR/domains.txt"
STATUS="$ADDON_DIR/status.json"
LAST_RESOLVE="$ADDON_DIR/.last_resolve"
CRON_ID="vpnroute"
VERSION_FILE="$ADDON_DIR/version"

# Official helper (am_settings_get / am_settings_set). Required on Merlin.
# NOTE: busybox ash's `command -v` does NOT detect sourced shell functions, so
# we gate on helper.sh presence via a flag instead of probing the functions.
HELPER=/usr/sbin/helper.sh
if [ -f "$HELPER" ]; then
    # shellcheck disable=SC1090
    . "$HELPER"
    HAVE_HELPER=1
else
    HAVE_HELPER=0
fi

log_msg() { logger -st vpnroute-control -p user.notice "$1"; }

###############################################################################
# Settings access
###############################################################################

# get_setting <short_key> <default> : read vpnroute_<short_key>, fall back to default
get_setting() {
    _key="$1"; _def="$2"
    if [ "$HAVE_HELPER" = "1" ]; then
        _val="$(am_settings_get "vpnroute_$_key" 2>/dev/null)"
    else
        _val=""
    fi
    [ -n "$_val" ] && echo "$_val" || echo "$_def"
}

# set_setting <short_key> <value>
set_setting() {
    if [ "$HAVE_HELPER" = "1" ]; then
        am_settings_set "vpnroute_$1" "$2"
    else
        log_msg "helper.sh unavailable; cannot persist vpnroute_$1"
        return 1
    fi
}

# Derive LAN subnet (network/CIDR) from nvram, for portable fresh-install default.
lan_subnet_from_nvram() {
    _ip="$(nvram get lan_ipaddr 2>/dev/null)"
    _mask="$(nvram get lan_netmask 2>/dev/null)"
    [ -n "$_ip" ] && [ -n "$_mask" ] || { echo ""; return; }
    _oIFS=$IFS; IFS=.
    # shellcheck disable=SC2086
    set -- $_ip;   i1=$1; i2=$2; i3=$3; i4=$4
    # shellcheck disable=SC2086
    set -- $_mask; m1=$1; m2=$2; m3=$3; m4=$4
    IFS=$_oIFS
    n1=$((i1 & m1)); n2=$((i2 & m2)); n3=$((i3 & m3)); n4=$((i4 & m4))
    _prefix=0
    for _o in $m1 $m2 $m3 $m4; do
        while [ "$_o" -gt 0 ]; do _prefix=$((_prefix + (_o & 1))); _o=$((_o >> 1)); done
    done
    echo "$n1.$n2.$n3.$n4/$_prefix"
}

###############################################################################
# Input validation (defense-in-depth). The WebUI validates too, but settings can
# also arrive from SSH / a corrupted custom_settings.txt, and a bad scalar could
# break cron or the engine. Each validator echoes the cleaned value, or the given
# fallback when the input is invalid.
###############################################################################
v_bool() { case "$1" in 0|1) echo "$1";; *) echo "$2";; esac; }
v_range() { # <val> <min> <max> <default>
    case "$1" in ''|*[!0-9]*) echo "$4"; return;; esac
    if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then echo "$1"; else echo "$4"; fi
}
v_iface() { case "$1" in ''|*[!A-Za-z0-9._-]*) echo "$2";; *) echo "$1";; esac; }
v_ifaces() { # space/comma-separated interface list (comma is the stored form)
    _c="$(echo "$1" | tr -cd 'A-Za-z0-9._, -')"
    [ -n "$_c" ] && echo "$_c" || echo "$2"
}
v_fwmark() { case "$1" in 0x[0-9A-Fa-f]*|[0-9]*) echo "$1";; *) echo "$2";; esac; }
v_ipv4() {
    if echo "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then echo "$1"; else echo "$2"; fi
}

# md5 of a file (empty string if absent)
md5_of() { [ -f "$1" ] && md5sum "$1" 2>/dev/null | awk '{print $1}'; }

# base64-decode a string to a file. This busybox build has NO `base64` applet, so
# we use openssl (always present on Merlin). -A handles the single-line base64 the
# WebUI sends (btoa produces no line breaks).
b64_decode_to() { # <b64string> <outfile>
    printf '%s' "$1" | openssl base64 -d -A > "$2" 2>/dev/null
}

###############################################################################
# Domain list edits from the WebUI (optimistic lock).
#
# The GUI submits the whole textarea base64-encoded (vpnroute_domains_b64) plus
# the md5 of domains.txt it STARTED editing from (vpnroute_domains_base_md5). If
# the file changed underneath (someone edited domains.txt over SSH in the
# meantime), the base md5 won't match the current file: we refuse to overwrite
# and raise a conflict flag the page shows, instead of silently clobbering the
# out-of-band edit. This is the de-sync guard.
###############################################################################
clear_domains_edit() {
    set_setting domains_b64 "" 2>/dev/null
    set_setting domains_base_md5 "" 2>/dev/null
}

apply_domains_edit() {
    [ "$HAVE_HELPER" = "1" ] || return 0
    _b64="$(get_setting domains_b64 "")"
    if [ -z "$_b64" ]; then
        # No pending GUI edit -> clear any stale conflict flag and return.
        set_setting domains_conflict 0 2>/dev/null
        return 0
    fi

    _base="$(get_setting domains_base_md5 "")"
    _cur="$(md5_of "$DOMAINS")"
    if [ -n "$_base" ] && [ "$_base" != "$_cur" ]; then
        set_setting domains_conflict 1
        clear_domains_edit
        log_msg "domains edit REJECTED: file changed underneath (base=$_base cur=$_cur)"
        return 0
    fi

    _tmp="$DOMAINS.gui.$$"
    if b64_decode_to "$_b64" "$_tmp" && [ -s "$_tmp" ]; then
        mv "$_tmp" "$DOMAINS"
        set_setting domains_conflict 0
        log_msg "domains.txt updated from WebUI ($(wc -l < "$DOMAINS" 2>/dev/null) lines)"
    else
        rm -f "$_tmp"
        log_msg "domains edit decode failed; kept existing domains.txt"
    fi
    clear_domains_edit
}

###############################################################################
# Config generation: emit the COMPLETE 14-key conf the M1 engine reads.
# Missing any key would change engine behavior, so all keys are always written.
###############################################################################
generate_conf() {
    # GUI-settable scalars (custom_settings, vpnroute_ prefix) - validated.
    _enabled="$(v_bool   "$(get_setting enabled 1)" 1)"
    _vpnif="$(v_iface    "$(get_setting vpnif tun12)" tun12)"
    _srcif="$(v_ifaces   "$(get_setting srcif br0)" br0)"
    # custom_settings stores a multi-interface list comma-separated, because the
    # firmware's get_custom_settings() (used by the WebUI) truncates a value at its
    # first space on read-back. Convert commas to spaces for the engine, which
    # iterates `for IF in $SRC_INTERFACES`. (A legacy space-separated value still
    # works: tr leaves it unchanged.)
    _srcif="$(echo "$_srcif" | tr ',' ' ')"
    _refreshmin="$(v_range "$(get_setting refreshmin 3)" 1 59 3)"
    _tableid="$(v_range  "$(get_setting tableid 300)" 1 60000 300)"
    _fwmark="$(v_fwmark  "$(get_setting fwmark 0x55)" 0x55)"
    _dns="$(v_ipv4       "$(get_setting dns_server 127.0.0.1)" 127.0.0.1)"

    # Internal / advanced keys: settable via custom_settings if present, else
    # sensible defaults. LAN_IF / LAN_SUBNET derived from nvram for portability.
    _lanif="$(get_setting lanif "$(nvram get lan_ifname 2>/dev/null)")"
    [ -n "$_lanif" ] || _lanif="br0"
    _lansubnet="$(get_setting lansubnet "$(lan_subnet_from_nvram)")"
    [ -n "$_lansubnet" ] || _lansubnet="192.168.50.0/24"
    _fwprio="$(get_setting fwmark_priority 9990)"
    _ipsetname="$(get_setting ipset_name vpnroute)"
    _ipsetmax="$(get_setting ipset_maxelem 65536)"
    _ipsettimeout="$(get_setting ipset_timeout 86400)"
    _chain="$(get_setting iptables_chain VPNROUTE)"

    cat > "$CONF" <<EOF
ENABLED=$_enabled
VPN_IF=$_vpnif
SRC_INTERFACES="$_srcif"
LAN_IF=$_lanif
LAN_SUBNET=$_lansubnet
REFRESH_MIN=$_refreshmin
TABLE_ID=$_tableid
FWMARK=$_fwmark
FWMARK_PRIORITY=$_fwprio
IPSET_NAME=$_ipsetname
IPSET_MAXELEM=$_ipsetmax
IPSET_TIMEOUT=$_ipsettimeout
IPTABLES_CHAIN=$_chain
DNS_SERVER=$_dns
EOF
    log_msg "Regenerated $CONF (enabled=$_enabled vpnif=$_vpnif)"
}

###############################################################################
# Cron: run the resolver every REFRESH_MIN minutes while enabled.
###############################################################################
update_cron() {
    _enabled="$1"; _refreshmin="$2"
    cru d "$CRON_ID" 2>/dev/null
    if [ "$_enabled" = "1" ]; then
        cru a "$CRON_ID" "*/$_refreshmin * * * * $RESOLVE"
        log_msg "Cron set: every ${_refreshmin}m -> $RESOLVE"
    else
        log_msg "Cron removed (disabled)"
    fi
}

###############################################################################
# status.json (read by the WebUI page)
###############################################################################
write_status() {
    # Load current conf values for reporting (engine's source of truth)
    _enabled=0; _vpnif=""; _srcif=""; _refreshmin=""; _ipsetname="vpnroute"; _dns=""
    if [ -f "$CONF" ]; then
        # shellcheck disable=SC1090
        . "$CONF"
        _enabled="$ENABLED"; _vpnif="$VPN_IF"; _srcif="$SRC_INTERFACES"
        _refreshmin="$REFRESH_MIN"; _ipsetname="$IPSET_NAME"; _dns="$DNS_SERVER"
    fi

    # Is the VPN interface up?
    if ip link show "$_vpnif" 2>/dev/null | grep -q "UP"; then
        _vpnup=true
    else
        _vpnup=false
    fi

    # Count IPs currently in the ipset
    _ipcount="$(ipset -q list "$_ipsetname" 2>/dev/null | grep -cE '^([0-9]{1,3}\.){3}[0-9]{1,3}')"
    [ -n "$_ipcount" ] || _ipcount=0

    # Cron present?
    if cru l 2>/dev/null | grep -q "$CRON_ID"; then
        _cron=true
    else
        _cron=false
    fi

    # Last resolve time
    if [ -f "$LAST_RESOLVE" ]; then
        _last="$(cat "$LAST_RESOLVE" 2>/dev/null)"
    else
        _last=""
    fi

    _version=""
    [ -f "$VERSION_FILE" ] && _version="$(cat "$VERSION_FILE" 2>/dev/null)"

    # Domain-list state for the WebUI editor: md5 is the optimistic-lock baseline
    # the page loads with; conflict flags a rejected edit (file changed underneath).
    _domains_md5="$(md5_of "$DOMAINS")"
    _conflict="$(v_bool "$(get_setting domains_conflict 0)" 0)"

    cat > "$STATUS" <<EOF
{
  "enabled": $_enabled,
  "vpnif": "$_vpnif",
  "vpnif_up": $_vpnup,
  "srcif": "$_srcif",
  "refreshmin": "$_refreshmin",
  "dns_server": "$_dns",
  "ipset_name": "$_ipsetname",
  "ipset_count": $_ipcount,
  "cron_present": $_cron,
  "last_update": "$_last",
  "domains_md5": "$_domains_md5",
  "domains_conflict": $_conflict,
  "version": "$_version"
}
EOF

    # Publish to the httpd-served location. /www/user is served under the /user/
    # URL prefix. IMPORTANT: ASUS httpd serves .json but redirects .txt requests to
    # a login page (cloud_sync.asp), so the domain list is published as JSON with a
    # base64 payload, not as a plain .txt. Real files are used (httpd does not serve
    # symlinks). /www is volatile, but apply + every cron resolve refresh these.
    if [ -d /www/user ]; then
        cp "$STATUS" /www/user/vpnroute_status.json 2>/dev/null
        _db64=""
        [ -f "$DOMAINS" ] && _db64="$(openssl base64 -A -in "$DOMAINS" 2>/dev/null)"
        cat > /www/user/vpnroute_domains.json <<EOF
{ "b64": "$_db64", "md5": "$_domains_md5" }
EOF
    fi
}

###############################################################################
# Subcommands
###############################################################################
cmd_apply() {
    # Absorb any pending WebUI domain-list edit first (optimistic lock), so the
    # resolver below sees the new domains.txt.
    apply_domains_edit
    generate_conf
    # shellcheck disable=SC1090
    . "$CONF"

    # Lay routes or tear down according to ENABLED (engine decides internally)
    sh "$ENGINE"

    update_cron "$ENABLED" "$REFRESH_MIN"

    if [ "$ENABLED" = "1" ]; then
        sh "$RESOLVE"
        date '+%Y-%m-%d %H:%M:%S' > "$LAST_RESOLVE"
    fi

    write_status
    log_msg "apply complete"
}

cmd_enable() {
    set_setting enabled 1
    cmd_apply
}

cmd_disable() {
    set_setting enabled 0
    cmd_apply
}

cmd_status() {
    write_status
    cat "$STATUS"
}

# Re-lay engine rules only, e.g. after a firewall restart flushed our mangle
# chain / ip rule. Settings are unchanged, so no conf regen, no DNS resolve, no
# cron edit - just replay the (idempotent) engine from the current conf. The ipset
# survives a firewall restart, so this is cheap.
cmd_reapply() {
    [ -f "$CONF" ] || generate_conf
    sh "$ENGINE"
    write_status
    log_msg "reapply complete"
}

case "$1" in
    apply)   cmd_apply ;;
    reapply) cmd_reapply ;;
    enable)  cmd_enable ;;
    disable) cmd_disable ;;
    status)  cmd_status ;;
    *)
        echo "Usage: $0 {apply|reapply|enable|disable|status}" >&2
        exit 1
        ;;
esac
