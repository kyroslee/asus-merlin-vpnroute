#!/bin/sh
ADDON_DIR=/jffs/addons/vpnroute
CONF=/jffs/addons/vpnroute/vpnroute.conf
[ -f "$CONF" ] || { logger -t vpnroute "config missing, abort"; exit 1; }
. "$CONF"
. "$ADDON_DIR/slots.sh"
log_msg() { logger -st vpnroute -p user.notice "$1"; }

is_active_slot() {
    _want="$1"
    for _s in $ACTIVE_SLOTS; do [ "$_s" = "$_want" ] && return 0; done
    return 1
}

# teardown_slot <iface>: remove this slot's mangle chain, PREROUTING jumps,
# ip rule, routing table and MSS clamp. Safe to call on a slot that was never
# applied (every delete is guarded / best-effort).
teardown_slot() {
    _iface="$1"
    slot_vars "$_iface" || return 0
    iptables -t mangle -L PREROUTING --line-numbers -n 2>/dev/null \
        | grep " ${SLOT_CHAIN} " | awk '{print $1}' | sort -rn \
        | while read -r n; do iptables -t mangle -D PREROUTING "$n" 2>/dev/null; done
    iptables -t mangle -F "${SLOT_CHAIN}" 2>/dev/null
    iptables -t mangle -X "${SLOT_CHAIN}" 2>/dev/null
    iptables -t mangle -D FORWARD -o "${_iface}" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
    while ip rule show | grep -q "fwmark ${SLOT_FWMARK}/${FWMARK_SET_MASK} "; do
        ip rule del fwmark "${SLOT_FWMARK}/${FWMARK_SET_MASK}" table "${SLOT_TABLE}" 2>/dev/null || break
    done
    ip route flush table "${SLOT_TABLE}" 2>/dev/null
}

teardown_all() {
    for _iface in $ALL_SLOTS; do teardown_slot "$_iface"; done
    ip route flush cache 2>/dev/null
    log_msg "Teardown done."
}

# apply_slot <iface>: lay this slot's ipset/mangle/ip-rule/route. Returns 1
# (after tearing the slot down) if the interface is not UP yet - it will be
# retried by firewall-start / the openvpn-event hook once it comes up.
apply_slot() {
    _iface="$1"
    slot_vars "$_iface" || return 0

    if ! ip link show "${_iface}" 2>/dev/null | grep -q "UP"; then
        log_msg "Interface ${_iface} not UP. Skip (retry on firewall-start/ovpn-event)."
        teardown_slot "$_iface"
        return 1
    fi

    log_msg "Applying VPN routing for ${_iface} (${SLOT_IPSET})..."
    echo 0 > "/proc/sys/net/ipv4/conf/${_iface}/rp_filter" 2>/dev/null

    ipset -L -n "${SLOT_IPSET}" >/dev/null 2>&1 || SLOT_CREATED=1
    ipset create "${SLOT_IPSET}" hash:ip maxelem "${IPSET_MAXELEM}" timeout "${IPSET_TIMEOUT}" -exist

    while ip rule show | grep -q "fwmark ${SLOT_FWMARK}/${FWMARK_SET_MASK} "; do
        ip rule del fwmark "${SLOT_FWMARK}/${FWMARK_SET_MASK}" table "${SLOT_TABLE}" 2>/dev/null || break
    done
    ip route flush table "${SLOT_TABLE}" 2>/dev/null

    # Mark chain: anything matching this slot's ipset gets its fwmark.
    iptables -t mangle -N "${SLOT_CHAIN}" 2>/dev/null
    iptables -t mangle -F "${SLOT_CHAIN}"
    iptables -t mangle -A "${SLOT_CHAIN}" -j MARK --set-xmark "${SLOT_FWMARK}/${FWMARK_SET_MASK}"

    # One PREROUTING jump per source interface. The mark-0 match makes this
    # first-match-wins across slots: once an earlier slot has claimed a packet
    # (any vpnroute fwmark set), later slots' jumps no longer match it.
    for IF in ${SRC_INTERFACES}; do
        iptables -t mangle -C PREROUTING -i "$IF" -m mark --mark "0x0/${FWMARK_NS_MASK}" \
            -m set --match-set "${SLOT_IPSET}" dst -j "${SLOT_CHAIN}" 2>/dev/null \
            || iptables -t mangle -A PREROUTING -i "$IF" -m mark --mark "0x0/${FWMARK_NS_MASK}" \
                   -m set --match-set "${SLOT_IPSET}" dst -j "${SLOT_CHAIN}"
    done

    # MSS clamping (VPN is TCP)
    iptables -t mangle -C FORWARD -o "${_iface}" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
        || iptables -t mangle -A FORWARD -o "${_iface}" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

    # Policy routing: fwmark -> table -> this slot's VPN interface
    ip rule add prio "${SLOT_PRIO}" fwmark "${SLOT_FWMARK}/${FWMARK_SET_MASK}" table "${SLOT_TABLE}"
    [ -n "${LAN_SUBNET}" ] && ip route add "${LAN_SUBNET}" dev "${LAN_IF}" table "${SLOT_TABLE}" 2>/dev/null
    ip route add default dev "${_iface}" table "${SLOT_TABLE}"
}

apply_all() {
    ANY_CREATED=0
    for _iface in $ALL_SLOTS; do
        if is_active_slot "$_iface"; then
            SLOT_CREATED=0
            apply_slot "$_iface"
            [ "$SLOT_CREATED" = "1" ] && ANY_CREATED=1
        else
            teardown_slot "$_iface"
        fi
    done

    ip route flush cache 2>/dev/null
    log_msg "VPN routing applied."

    # Bind dnsmasq only if some slot's ipset was newly created.
    if [ "$ANY_CREATED" -eq 1 ] && pidof dnsmasq > /dev/null; then
        log_msg "New IPSet(s) created. Restarting dnsmasq..."
        service restart_dnsmasq
    fi
}

case "${ENABLED}" in
    1) apply_all ;;
    *) log_msg "ENABLED=${ENABLED} -> teardown"; teardown_all ;;
esac
