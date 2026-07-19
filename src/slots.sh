#!/bin/sh
###############################################################################
# slots.sh - shared multi-tunnel slot table for vpnroute
#
# A "slot" is one VPN client interface (OpenVPN tun11-tun15 or WireGuard
# wgc1-wgc5) that can carry its own domain list. Every slot-specific resource
# (ipset, routing table, fwmark, ip-rule priority, mangle chain, domain file)
# is derived from the slot's fixed position in ALL_SLOTS, so this file is the
# single place that defines the numbering - nothing else hardcodes it.
#
# If the pre-deploy conflict check (see PLAN verification step 0) finds an
# existing fwmark/table/priority collision on a given router, bump the
# relevant BASE_* constant below and re-check; every slot's resources move
# together since they are all derived from these three constants.
###############################################################################

ALL_SLOTS="tun11 tun12 tun13 tun14 tun15 wgc1 wgc2 wgc3 wgc4 wgc5"

BASE_TABLE=300        # tables 301..310
BASE_PRIO=9990        # ip-rule priorities 9991..10000
BASE_FWMARK=0x5300    # fwmarks 0x5301..0x530a

# Mask used when SETTING a slot's mark: covers the full 16-bit region our
# fwmarks live in, so --set-xmark only ever touches these bits (any higher
# bits some other addon/VPN Director rule may have set are left untouched).
FWMARK_SET_MASK=0xffff

# Mask used to test "already claimed by some vpnroute slot" (all our fwmarks
# share the same upper byte, 0x53xx): a packet whose masked mark is 0 has not
# been claimed yet by any slot, so first-match-wins across slots' PREROUTING
# jumps for overlapping IPs.
FWMARK_NS_MASK=0xff00

ADDON_DIR_SLOTS="${ADDON_DIR:-/jffs/addons/vpnroute}"

# slot_index <iface> -> echoes 1..10 (position in ALL_SLOTS); no output and
# non-zero return if iface is not a recognized slot.
slot_index() {
    _want="$1"; _i=0
    for _s in $ALL_SLOTS; do
        _i=$((_i + 1))
        [ "$_s" = "$_want" ] && { echo "$_i"; return 0; }
    done
    return 1
}

# slot_vars <iface> - sets SLOT_* globals for the given iface:
#   SLOT_IPSET   ipset name        (vpnroute_<iface>)
#   SLOT_TABLE   routing table id  (301..310)
#   SLOT_PRIO    ip-rule priority  (9991..10000)
#   SLOT_FWMARK  fwmark            (0x5301..0x530a)
#   SLOT_CHAIN   mangle chain name (VPNROUTE_<IFACE>)
#   SLOT_DOMAINS domain list file  (domains-<iface>.txt)
# Clears all SLOT_* and returns 1 if iface is not a recognized slot.
slot_vars() {
    _iface="$1"
    _i="$(slot_index "$_iface")"
    if [ -z "$_i" ]; then
        SLOT_IPSET=""; SLOT_TABLE=""; SLOT_PRIO=""; SLOT_FWMARK=""
        SLOT_CHAIN=""; SLOT_DOMAINS=""
        return 1
    fi
    SLOT_IPSET="vpnroute_${_iface}"
    SLOT_TABLE=$((BASE_TABLE + _i))
    SLOT_PRIO=$((BASE_PRIO + _i))
    SLOT_FWMARK="$(printf '0x%04x' $((BASE_FWMARK + _i)))"
    _upper="$(echo "$_iface" | tr 'a-z' 'A-Z')"
    SLOT_CHAIN="VPNROUTE_${_upper}"
    SLOT_DOMAINS="${ADDON_DIR_SLOTS}/domains-${_iface}.txt"
    return 0
}
