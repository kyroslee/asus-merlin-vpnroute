#!/bin/sh
CONF=/jffs/addons/vpnroute/vpnroute.conf
[ -f "$CONF" ] || { logger -t vpnroute "config missing, abort"; exit 1; }
. "$CONF"
log_msg() { logger -st vpnroute -p user.notice "$1"; }

teardown() {
    # Remove PREROUTING jumps to our chain (delete by line number, high to low)
    iptables -t mangle -L PREROUTING --line-numbers -n 2>/dev/null \
        | grep " ${IPTABLES_CHAIN} " | awk '{print $1}' | sort -rn \
        | while read -r n; do iptables -t mangle -D PREROUTING "$n" 2>/dev/null; done
    iptables -t mangle -F "${IPTABLES_CHAIN}" 2>/dev/null
    iptables -t mangle -X "${IPTABLES_CHAIN}" 2>/dev/null
    iptables -t mangle -D FORWARD -o "${VPN_IF}" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
    while ip rule show | grep -q "fwmark ${FWMARK}"; do
        ip rule del fwmark "${FWMARK}" table "${TABLE_ID}" 2>/dev/null || break
    done
    ip route flush table "${TABLE_ID}" 2>/dev/null
    ip route flush cache 2>/dev/null
    log_msg "Teardown done."
}

apply() {
    # If VPN interface is not up, exit; firewall-start will re-run us later
    if ! ip link show "${VPN_IF}" 2>/dev/null | grep -q "UP"; then
        log_msg "Interface ${VPN_IF} not UP. Exit (retry on firewall-start)."
        exit 1
    fi
    log_msg "Applying VPN routing for ${VPN_IF}..."
    echo 0 > "/proc/sys/net/ipv4/conf/${VPN_IF}/rp_filter" 2>/dev/null

    # Create ipset (remember whether it was newly created)
    ipset_exists=0
    ipset -L -n "${IPSET_NAME}" >/dev/null 2>&1 && ipset_exists=1
    ipset create "${IPSET_NAME}" hash:ip maxelem "${IPSET_MAXELEM}" timeout "${IPSET_TIMEOUT}" -exist

    # Clear old policy rules
    while ip rule show | grep -q "fwmark ${FWMARK}"; do
        ip rule del fwmark "${FWMARK}" table "${TABLE_ID}"
    done
    ip route flush table "${TABLE_ID}" 2>/dev/null

    # Mark chain: anything matching the set gets our fwmark
    iptables -t mangle -N "${IPTABLES_CHAIN}" 2>/dev/null
    iptables -t mangle -F "${IPTABLES_CHAIN}"
    iptables -t mangle -A "${IPTABLES_CHAIN}" -j MARK --set-mark "${FWMARK}"

    # One PREROUTING jump per source interface
    for IF in ${SRC_INTERFACES}; do
        iptables -t mangle -C PREROUTING -i "$IF" -m set --match-set "${IPSET_NAME}" dst -j "${IPTABLES_CHAIN}" 2>/dev/null \
            || iptables -t mangle -A PREROUTING -i "$IF" -m set --match-set "${IPSET_NAME}" dst -j "${IPTABLES_CHAIN}"
    done

    # MSS clamping (VPN is TCP)
    iptables -t mangle -C FORWARD -o "${VPN_IF}" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
        || iptables -t mangle -A FORWARD -o "${VPN_IF}" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

    # Policy routing: fwmark -> table -> VPN interface
    ip rule add prio "${FWMARK_PRIORITY}" fwmark "${FWMARK}" table "${TABLE_ID}"
    [ -n "${LAN_SUBNET}" ] && ip route add "${LAN_SUBNET}" dev "${LAN_IF}" table "${TABLE_ID}" 2>/dev/null
    ip route add default dev "${VPN_IF}" table "${TABLE_ID}"

    ip route flush cache 2>/dev/null
    log_msg "VPN routing applied."

    # Bind dnsmasq only if the set was newly created
    if [ "$ipset_exists" -eq 0 ] && pidof dnsmasq > /dev/null; then
        log_msg "New IPSet created. Restarting dnsmasq..."
        service restart_dnsmasq
    fi
}

case "${ENABLED}" in
    1) apply ;;
    *) log_msg "ENABLED=${ENABLED} -> teardown"; teardown ;;
esac
