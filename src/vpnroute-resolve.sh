#!/bin/sh
ADDON_DIR=/jffs/addons/vpnroute
CONF=/jffs/addons/vpnroute/vpnroute.conf
[ -f "$CONF" ] || { logger -t vpnroute-resolve "config missing, abort"; exit 1; }
. "$CONF"
. "$ADDON_DIR/slots.sh"
[ "${ENABLED}" = "1" ] || exit 0

# resolve_slot <iface>: resolve this slot's domain list into its own ipset,
# and stamp its own last-refresh timestamp (read by control.sh's status.json).
resolve_slot() {
    _iface="$1"
    slot_vars "$_iface" || return 0
    [ -f "${SLOT_DOMAINS}" ] || { logger -t vpnroute-resolve "domain file missing for ${_iface}, skip"; return 0; }

    ipset -q list "${SLOT_IPSET}" >/dev/null 2>&1 || ipset create "${SLOT_IPSET}" hash:ip maxelem "${IPSET_MAXELEM}" timeout "${IPSET_TIMEOUT}" -exist

    # One domain per line; supports inline "#" comments, blank lines, CRLF
    while IFS= read -r line; do
        d=$(echo "$line" | tr -d '\r' | sed 's/#.*//' | xargs)
        [ -z "$d" ] && continue
        for host in $d; do
            nslookup "$host" "${DNS_SERVER}" 2>/dev/null \
                | grep 'Address ' \
                | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' \
                | grep -v '^127\.' \
                | grep -Fvx "${DNS_SERVER}" \
                | while read -r ip; do ipset -q add "${SLOT_IPSET}" "$ip"; done
        done
    done < "${SLOT_DOMAINS}"

    date '+%Y-%m-%d %H:%M:%S' > "${ADDON_DIR}/.last_resolve_${_iface}"
}

for _iface in ${ACTIVE_SLOTS}; do
    resolve_slot "$_iface"
done
