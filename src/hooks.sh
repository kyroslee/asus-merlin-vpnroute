#!/bin/sh
###############################################################################
# hooks.sh - install/remove vpnroute persistence hooks (milestone M5)
#
# STATUS: NOT YET TESTED ON THE ROUTER (written offline; verify on deploy).
#
# Adds ONE idempotent, uniquely-marked line to the shared Merlin user scripts so
# routing survives reboots and firewall restarts:
#
#   /jffs/scripts/services-start  -> `vpnroute boot`     re-apply routing + remount
#                                    the (volatile) WebUI page after a reboot.
#   /jffs/scripts/firewall-start  -> `vpnroute reapply`  re-lay the mangle rules /
#                                    ip rule after a firewall restart flushes them
#                                    (the engine even notes "firewall-start will
#                                    re-run us later").
#
# The WebUI's service-event hook is managed separately by mount-ui.sh: it is tied
# to the page being mounted, and `vpnroute boot` re-installs it via the WebUI
# remount. hooks.sh therefore only owns services-start + firewall-start.
#
# These files are shared with other addons, so we only ever touch our own marked
# line (reconcile: strip old marker line, re-append the current one). A shebang is
# guaranteed on line 1 and the exec bit is set, so a freshly-created file is valid.
#
# Subcommands: install [all|boot|firewall] | remove [all|boot|firewall]
###############################################################################

ADDON_DIR=/jffs/addons/vpnroute
SCRIPTS_DIR=/jffs/scripts
HOOK_MARK="# vpnroute-hook"

SERVICES_START="$SCRIPTS_DIR/services-start"
FIREWALL_START="$SCRIPTS_DIR/firewall-start"
OPENVPN_EVENT="$SCRIPTS_DIR/openvpn-event"

log_msg() { logger -st vpnroute-hooks -p user.notice "$1"; }

# ensure_script <file>: create with a shebang if missing, guarantee a shebang on
# line 1, and make it executable (Merlin only runs user scripts that are +x).
ensure_script() {
    _f="$1"
    [ -f "$_f" ] || printf '#!/bin/sh\n' > "$_f"
    if ! head -n 1 "$_f" 2>/dev/null | grep -q '^#!'; then
        { printf '#!/bin/sh\n'; cat "$_f"; } > "$_f.vrnew"
        cat "$_f.vrnew" > "$_f"
        rm -f "$_f.vrnew"
    fi
    chmod 0755 "$_f"
}

# add_line <file> <command>: reconcile our single marked line (idempotent).
add_line() {
    _f="$1"; _cmd="$2"
    ensure_script "$_f"
    grep -vF "$HOOK_MARK" "$_f" > "$_f.work" 2>/dev/null
    cat "$_f.work" > "$_f"
    rm -f "$_f.work"
    printf '%s %s\n' "$_cmd" "$HOOK_MARK" >> "$_f"
    log_msg "hook installed in $_f"
}

# del_line <file>: remove only our marked line; leave everything else intact.
del_line() {
    _f="$1"
    [ -f "$_f" ] || return 0
    grep -vF "$HOOK_MARK" "$_f" > "$_f.work" 2>/dev/null
    cat "$_f.work" > "$_f"
    rm -f "$_f.work"
    log_msg "hook removed from $_f"
}

# Backgrounded (&) so a slow apply never stalls the boot / firewall / vpn event
# chain. openvpn-event is the one that actually starts routing after a reboot: at
# services-start time the VPN client is not connected yet, so the engine bails;
# it comes UP later and fires openvpn-event, which re-applies. It inherits $dev /
# $script_type in the environment, so no args are needed on the hook line.
install_boot()     { add_line "$SERVICES_START" "$ADDON_DIR/vpnroute boot &"; }
install_firewall() { add_line "$FIREWALL_START" "$ADDON_DIR/vpnroute reapply &"; }
install_ovpn()     { add_line "$OPENVPN_EVENT" "$ADDON_DIR/vpnroute ovpn-event &"; }
remove_boot()      { del_line "$SERVICES_START"; }
remove_firewall()  { del_line "$FIREWALL_START"; }
remove_ovpn()      { del_line "$OPENVPN_EVENT"; }

###############################################################################
# migrate: remove legacy, hand-wired M1 persistence that predates these hooks and
# now duplicates them. Two known forms (see the addon's original setup):
#   firewall-start : a bare `<addon>/vpnroute.sh` line (ran the engine directly)
#   services-start : a delimited `# >>> vpnroute cron (config-driven) >>> ... <<<`
#                    block that only re-added the cron
# Both are fully superseded by `vpnroute reapply` / `vpnroute boot`. We match the
# legacy forms precisely so unrelated user lines (e.g. INPUT ACCEPT rules) and our
# own `# vpnroute-hook` lines are never touched.
###############################################################################
LEGACY_FW_LINE="$ADDON_DIR/vpnroute.sh"
LEGACY_SS_BEGIN="# >>> vpnroute cron (config-driven) >>>"
LEGACY_SS_END="# <<< vpnroute cron (config-driven)"

migrate_legacy() {
    # Only rewrite + log when the legacy form is actually present (idempotent, and
    # avoids a misleading "migrated..." log on every run).
    if [ -f "$FIREWALL_START" ] && \
       grep -qE '^[[:space:]]*/jffs/addons/vpnroute/vpnroute\.sh[[:space:]]*$' "$FIREWALL_START"; then
        awk -v line="$LEGACY_FW_LINE" '{
            t=$0; sub(/^[ \t]+/,"",t); sub(/[ \t]+$/,"",t);
            if (t == line) next;
            print
        }' "$FIREWALL_START" > "$FIREWALL_START.work" 2>/dev/null
        cat "$FIREWALL_START.work" > "$FIREWALL_START"
        rm -f "$FIREWALL_START.work"
        log_msg "migrated legacy engine line out of $FIREWALL_START"
    fi
    if [ -f "$SERVICES_START" ] && grep -qF "$LEGACY_SS_BEGIN" "$SERVICES_START"; then
        awk -v b="$LEGACY_SS_BEGIN" -v e="$LEGACY_SS_END" '{
            if (index($0,b)) skip=1;
            if (!skip) print;
            if (index($0,e)) skip=0;
        }' "$SERVICES_START" > "$SERVICES_START.work" 2>/dev/null
        cat "$SERVICES_START.work" > "$SERVICES_START"
        rm -f "$SERVICES_START.work"
        log_msg "migrated legacy cron block out of $SERVICES_START"
    fi
}

ACTION="$1"
TARGET="${2:-all}"

case "$ACTION" in
    install)
        case "$TARGET" in
            all)      install_boot; install_firewall; install_ovpn ;;
            boot)     install_boot ;;
            firewall) install_firewall ;;
            ovpn)     install_ovpn ;;
            *) echo "Unknown target: $TARGET" >&2; exit 1 ;;
        esac
        ;;
    remove)
        case "$TARGET" in
            all)      remove_boot; remove_firewall; remove_ovpn ;;
            boot)     remove_boot ;;
            firewall) remove_firewall ;;
            ovpn)     remove_ovpn ;;
            *) echo "Unknown target: $TARGET" >&2; exit 1 ;;
        esac
        ;;
    migrate)
        migrate_legacy
        ;;
    *)
        echo "Usage: $0 {install|remove [all|boot|firewall|ovpn] | migrate}" >&2
        exit 1
        ;;
esac
