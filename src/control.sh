#!/bin/sh
###############################################################################
# control.sh - vpnroute addon control layer (multi-tunnel)
#
# Bridges the official settings store (custom_settings.txt, vpnroute_* keys) to
# the slot-aware M1 engine. It NEVER routes packets itself: it regenerates the
# complete vpnroute.conf (shared scalars + the list of active tunnel slots),
# then delegates to vpnroute.sh / vpnroute-resolve.sh, which loop over slots.
#
# Subcommands: apply | enable | disable | status
###############################################################################

ADDON_DIR=/jffs/addons/vpnroute
CONF="$ADDON_DIR/vpnroute.conf"
ENGINE="$ADDON_DIR/vpnroute.sh"
RESOLVE="$ADDON_DIR/vpnroute-resolve.sh"
STATUS="$ADDON_DIR/status.json"
CRON_ID="vpnroute"
VERSION_FILE="$ADDON_DIR/version"

# shellcheck disable=SC1091
. "$ADDON_DIR/slots.sh"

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
v_ifaces() { # space/comma-separated interface list (comma is the stored form)
    _c="$(echo "$1" | tr -cd 'A-Za-z0-9._, -')"
    [ -n "$_c" ] && echo "$_c" || echo "$2"
}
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
# Per-slot domain list edits from the WebUI (optimistic lock).
#
# For each tunnel slot, the GUI submits its whole textarea base64-encoded
# (vpnroute_domains_<iface>_b64) plus the md5 of domains-<iface>.txt it STARTED
# editing from (vpnroute_domains_<iface>_base_md5). If the file changed
# underneath (someone edited it over SSH in the meantime), the base md5 won't
# match the current file: we refuse to overwrite and raise a per-slot conflict
# flag the page shows, instead of silently clobbering the out-of-band edit.
###############################################################################
clear_domains_edit_slot() { # <iface>
    set_setting "domains_${1}_b64" "" 2>/dev/null
    set_setting "domains_${1}_base_md5" "" 2>/dev/null
}

apply_domains_edit_slot() { # <iface>
    _iface="$1"
    slot_vars "$_iface" || return 0
    [ "$HAVE_HELPER" = "1" ] || return 0

    _b64="$(get_setting "domains_${_iface}_b64" "")"
    if [ -z "$_b64" ]; then
        # No pending GUI edit -> clear any stale conflict flag and return.
        set_setting "domains_${_iface}_conflict" 0 2>/dev/null
        return 0
    fi

    _base="$(get_setting "domains_${_iface}_base_md5" "")"
    _cur="$(md5_of "${SLOT_DOMAINS}")"
    if [ -n "$_base" ] && [ "$_base" != "$_cur" ]; then
        set_setting "domains_${_iface}_conflict" 1
        clear_domains_edit_slot "$_iface"
        log_msg "domains edit REJECTED for ${_iface}: file changed underneath (base=$_base cur=$_cur)"
        return 0
    fi

    _tmp="${SLOT_DOMAINS}.gui.$$"
    if b64_decode_to "$_b64" "$_tmp" && [ -s "$_tmp" ]; then
        mv "$_tmp" "${SLOT_DOMAINS}"
        set_setting "domains_${_iface}_conflict" 0
        log_msg "domains-${_iface}.txt updated from WebUI ($(wc -l < "${SLOT_DOMAINS}" 2>/dev/null) lines)"
    else
        rm -f "$_tmp"
        log_msg "domains edit decode failed for ${_iface}; kept existing file"
    fi
    clear_domains_edit_slot "$_iface"
}

apply_domains_edit() {
    for _iface in $ALL_SLOTS; do
        apply_domains_edit_slot "$_iface"
    done
}

###############################################################################
# Config generation: emit the shared scalars + the derived ACTIVE_SLOTS list
# that the M1 engine reads. Missing any key would change engine behavior, so
# all keys are always written.
###############################################################################
generate_conf() {
    # GUI-settable shared scalars (custom_settings, vpnroute_ prefix) - validated.
    _enabled="$(v_bool   "$(get_setting enabled 1)" 1)"
    _srcif="$(v_ifaces   "$(get_setting srcif br0)" br0)"
    # custom_settings stores a multi-interface list comma-separated, because the
    # firmware's get_custom_settings() (used by the WebUI) truncates a value at its
    # first space on read-back. Convert commas to spaces for the engine, which
    # iterates `for IF in $SRC_INTERFACES`. (A legacy space-separated value still
    # works: tr leaves it unchanged.)
    _srcif="$(echo "$_srcif" | tr ',' ' ')"
    _refreshmin="$(v_range "$(get_setting refreshmin 3)" 1 59 3)"
    _dns="$(v_ipv4       "$(get_setting dns_server 127.0.0.1)" 127.0.0.1)"

    # Internal / advanced keys: settable via custom_settings if present, else
    # sensible defaults. LAN_IF / LAN_SUBNET derived from nvram for portability.
    _lanif="$(get_setting lanif "$(nvram get lan_ifname 2>/dev/null)")"
    [ -n "$_lanif" ] || _lanif="br0"
    _lansubnet="$(get_setting lansubnet "$(lan_subnet_from_nvram)")"
    [ -n "$_lansubnet" ] || _lansubnet="192.168.50.0/24"
    _ipsetmax="$(get_setting ipset_maxelem 65536)"
    _ipsettimeout="$(get_setting ipset_timeout 86400)"

    # Per-slot enable flags -> the space-separated ACTIVE_SLOTS list the
    # engine/resolver iterate. Each slot's ipset/table/fwmark/chain/domain
    # file are all derived from its position in ALL_SLOTS (slots.sh), never
    # stored here.
    _active=""
    for _iface in $ALL_SLOTS; do
        _v="$(v_bool "$(get_setting "${_iface}_enabled" 0)" 0)"
        [ "$_v" = "1" ] && _active="$_active $_iface"
    done
    _active="$(echo "$_active" | xargs)"

    cat > "$CONF" <<EOF
ENABLED=$_enabled
ACTIVE_SLOTS="$_active"
SRC_INTERFACES="$_srcif"
LAN_IF=$_lanif
LAN_SUBNET=$_lansubnet
REFRESH_MIN=$_refreshmin
DNS_SERVER=$_dns
IPSET_MAXELEM=$_ipsetmax
IPSET_TIMEOUT=$_ipsettimeout
EOF
    log_msg "Regenerated $CONF (enabled=$_enabled active=[$_active])"
}

###############################################################################
# Cron: run the resolver every REFRESH_MIN minutes while enabled. The resolver
# itself loops over all active slots on each run.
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
# status.json (read by the WebUI page): shared fields + a per-slot array.
###############################################################################
write_status() {
    _enabled=0; _srcif=""; _refreshmin=""; _dns=""; _active=""
    if [ -f "$CONF" ]; then
        # shellcheck disable=SC1090
        . "$CONF"
        _enabled="$ENABLED"; _srcif="$SRC_INTERFACES"
        _refreshmin="$REFRESH_MIN"; _dns="$DNS_SERVER"; _active="$ACTIVE_SLOTS"
    fi

    if cru l 2>/dev/null | grep -q "$CRON_ID"; then
        _cron=true
    else
        _cron=false
    fi

    _version=""
    [ -f "$VERSION_FILE" ] && _version="$(cat "$VERSION_FILE" 2>/dev/null)"

    _slots_json=""
    for _iface in $ALL_SLOTS; do
        slot_vars "$_iface"

        _slot_enabled=0
        for _s in $_active; do [ "$_s" = "$_iface" ] && _slot_enabled=1; done

        if ip link show "$_iface" 2>/dev/null | grep -q "UP"; then _up=true; else _up=false; fi

        _ipcount="$(ipset -q list "${SLOT_IPSET}" 2>/dev/null | grep -cE '^([0-9]{1,3}\.){3}[0-9]{1,3}')"
        [ -n "$_ipcount" ] || _ipcount=0

        _last=""
        [ -f "${ADDON_DIR}/.last_resolve_${_iface}" ] && _last="$(cat "${ADDON_DIR}/.last_resolve_${_iface}" 2>/dev/null)"

        _dmd5="$(md5_of "${SLOT_DOMAINS}")"
        _dconflict="$(v_bool "$(get_setting "domains_${_iface}_conflict" 0)" 0)"

        _entry="{\"iface\":\"$_iface\",\"enabled\":$_slot_enabled,\"up\":$_up,\"ipset_count\":$_ipcount,\"last_update\":\"$_last\",\"domains_md5\":\"$_dmd5\",\"conflict\":$_dconflict}"
        if [ -z "$_slots_json" ]; then _slots_json="$_entry"; else _slots_json="$_slots_json,$_entry"; fi

        # Publish this slot's domain list. /www/user is served under the /user/
        # URL prefix. IMPORTANT: ASUS httpd serves .json but redirects .txt
        # requests to a login page (cloud_sync.asp), so the domain list is
        # published as JSON with a base64 payload, not as a plain .txt.
        if [ -d /www/user ]; then
            _db64=""
            [ -f "${SLOT_DOMAINS}" ] && _db64="$(openssl base64 -A -in "${SLOT_DOMAINS}" 2>/dev/null)"
            cat > "/www/user/vpnroute_domains_${_iface}.json" <<EOF
{ "b64": "$_db64", "md5": "$_dmd5" }
EOF
        fi
    done

    cat > "$STATUS" <<EOF
{
  "enabled": $_enabled,
  "srcif": "$_srcif",
  "refreshmin": "$_refreshmin",
  "dns_server": "$_dns",
  "cron_present": $_cron,
  "version": "$_version",
  "slots": [$_slots_json]
}
EOF

    # Real files are used (httpd does not serve symlinks). /www is volatile,
    # but apply + every cron resolve refresh these.
    if [ -d /www/user ]; then
        cp "$STATUS" /www/user/vpnroute_status.json 2>/dev/null
    fi
}

###############################################################################
# Subcommands
###############################################################################
cmd_apply() {
    # Absorb any pending WebUI domain-list edits first (optimistic lock, one
    # per slot), so the resolver below sees the new domains-<iface>.txt files.
    apply_domains_edit
    generate_conf
    # shellcheck disable=SC1090
    . "$CONF"

    # Publish the just-saved domain lists (+ conf-derived scalars) RIGHT AWAY,
    # before the engine/resolve steps below. sh "$RESOLVE" runs one nslookup
    # per domain across EVERY active slot, which with multiple enabled tunnels
    # can take much longer than the WebUI's ~12s auto-reload - if publishing
    # waited until after that, the WebUI's domain-list textarea would keep
    # showing the previous saved state (not stale data, just not-yet-published)
    # for however long resolution takes. ipset_count/last_update below still
    # reflect the old state at this point; the write_status call at the end
    # refreshes those once resolution actually finishes.
    write_status

    # Lay routes or tear down according to ENABLED (engine decides per slot)
    sh "$ENGINE"

    update_cron "$ENABLED" "$REFRESH_MIN"

    [ "$ENABLED" = "1" ] && sh "$RESOLVE"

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
# chains / ip rules. Settings are unchanged, so no conf regen, no DNS resolve, no
# cron edit - just replay the (idempotent) engine from the current conf. The
# ipsets survive a firewall restart, so this is cheap.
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
