#!/bin/sh
###############################################################################
# deploy-test.sh - run ON THE ROUTER to back up + deploy the M2-M3 files.
# Assumes new files were scp'd to /tmp/vrnew. Preserves your existing
# domains.txt. Prints a rollback hint at the end.
###############################################################################
set -e
ADDON=/jffs/addons/vpnroute
NEW=/tmp/vrnew
TS=$(date +%s)

[ -d "$NEW" ] || { echo "ERROR: $NEW not found (scp the files first)"; exit 1; }

echo "==> Backing up current state (rollback source)"
cp -a "$ADDON" "${ADDON}.bak.${TS}"
ip rule show                              > /tmp/vr.rule.before   2>/dev/null || true
ip route show table 300                   > /tmp/vr.route.before  2>/dev/null || true
ipset list vpnroute 2>/dev/null | grep -cE '^[0-9]' > /tmp/vr.ipcount.before || echo 0 > /tmp/vr.ipcount.before
cru l 2>/dev/null | grep vpnroute         > /tmp/vr.cron.before   2>/dev/null || true
cp "$ADDON/vpnroute.conf" /tmp/vr.conf.before 2>/dev/null || true
echo "    backup: ${ADDON}.bak.${TS}"

echo "==> Deploying new files (domains.txt preserved)"
cp "$NEW/vpnroute" "$NEW/control.sh" "$NEW/mount-ui.sh" "$NEW/hooks.sh" "$NEW/install.sh" "$NEW/webui.asp" \
   "$NEW/version" "$NEW/vpnroute.sh" "$NEW/vpnroute-resolve.sh" \
   "$NEW/domains.default.txt" "$ADDON/"
chmod +x "$ADDON/vpnroute" "$ADDON/control.sh" "$ADDON/mount-ui.sh" "$ADDON/hooks.sh" "$ADDON/install.sh" \
         "$ADDON/vpnroute.sh" "$ADDON/vpnroute-resolve.sh"

echo "==> Deploy done."
echo
echo "Next (read-only first):"
echo "    $ADDON/vpnroute status"
echo "    $ADDON/vpnroute apply   && diff /tmp/vr.conf.before $ADDON/vpnroute.conf"
echo "    $ADDON/vpnroute webui"
echo
echo "ROLLBACK if anything is wrong:"
echo "    $ADDON/vpnroute disable; $ADDON/vpnroute unwebui"
echo "    rm -rf $ADDON && mv ${ADDON}.bak.${TS} $ADDON"
echo "    sh $ADDON/vpnroute.sh"
