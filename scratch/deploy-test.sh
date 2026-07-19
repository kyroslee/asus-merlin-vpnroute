#!/bin/sh
###############################################################################
# deploy-test.sh - run ON THE ROUTER to back up + deploy the multi-tunnel
# vpnroute files. Assumes new files were scp'd to /tmp/vrnew.
#
# This upgrade changes the on-disk config format (single VPN_IF -> ACTIVE_SLOTS)
# and the domain-list filename (domains.txt -> domains-<iface>.txt), so unlike
# earlier updates this is NOT a plain code-file copy: it delegates to the
# staged install.sh's `update` subcommand, which backs itself up again, copies
# every addon file (including the new slots.sh), migrates the existing
# domains.txt onto its slot (preserving the existing vpnroute_enabled flag as
# that slot's <iface>_enabled), reconciles the persistence hooks, remounts the
# WebUI, and re-applies routing - all before this script's own read-only
# before/after snapshots are compared by the `verify`/`route-diff` steps.
###############################################################################
set -e
ADDON=/jffs/addons/vpnroute
NEW=/tmp/vrnew
TS=$(date +%s)

[ -d "$NEW" ] || { echo "ERROR: $NEW not found (scp the files first)"; exit 1; }

echo "==> Snapshotting current routing state (rollback source + before/after diff)"
cp -a "$ADDON" "${ADDON}.bak.${TS}"
ip rule show                              > /tmp/vr.rule.before   2>/dev/null || true
ip route show table 300                   > /tmp/vr.route.before.legacy  2>/dev/null || true
ip route show table 302                   > /tmp/vr.route.before  2>/dev/null || true
ipset list vpnroute 2>/dev/null       | grep -cE '^[0-9]' >  /tmp/vr.ipcount.before.legacy || echo 0 > /tmp/vr.ipcount.before.legacy
ipset list vpnroute_tun12 2>/dev/null | grep -cE '^[0-9]' >  /tmp/vr.ipcount.before || echo 0 > /tmp/vr.ipcount.before
cru l 2>/dev/null | grep vpnroute         > /tmp/vr.cron.before   2>/dev/null || true
cp "$ADDON/vpnroute.conf" /tmp/vr.conf.before 2>/dev/null || true
echo "    backup: ${ADDON}.bak.${TS}"

echo "==> Deploying via install.sh update (migrates domains.txt -> domains-tun12.txt,"
echo "    preserves tun12's enabled state, re-applies routing)"
sh "$NEW/install.sh" update "$NEW"

echo "==> Deploy done."
echo
echo "Next (read-only):"
echo "    $ADDON/vpnroute status"
echo
echo "ROLLBACK if anything is wrong:"
echo "    $ADDON/vpnroute disable; $ADDON/vpnroute unwebui"
echo "    rm -rf $ADDON && mv ${ADDON}.bak.${TS} $ADDON"
echo "    sh $ADDON/vpnroute.sh"
