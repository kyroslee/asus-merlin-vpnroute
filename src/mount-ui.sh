#!/bin/sh
###############################################################################
# mount-ui.sh - mount/unmount the vpnroute WebUI page via the official Addons API
#
# Uses am_get_webui_page to claim a userX.asp slot, copies the page into
# /www/user/, and injects a menu entry into menuTree.js in a co-existing,
# non-destructive way. A failed menu injection must NEVER corrupt menuTree.js
# (that would break the entire router WebUI menu).
#
# Subcommands: mount | unmount
###############################################################################

ADDON_DIR=/jffs/addons/vpnroute
PAGE_SRC="$ADDON_DIR/webui.asp"

MENU_SRC=/www/require/modules/menuTree.js
MENU_TMP=/tmp/menuTree.js
TAB_NAME="Domain VPN Routing"
MENU_MARK="//vpnroute"   # precise, unique removal anchor for our injected line

# service-event hook: the WebUI Apply posts action_script=restart_vpnroute, which
# makes httpd run notify_rc -> /jffs/scripts/service-event. We add ONE idempotent,
# uniquely-marked line there that forwards the event to our dispatcher. This file
# is shared with other addons, so we only ever touch our own marked line.
SERVICE_EVENT=/jffs/scripts/service-event
HOOK_MARK="# vpnroute-hook"

# Anchors: existing VPN-category pages to insert after. Partial match, tried in
# order; page filenames can differ across firmware builds, hence the fallbacks.
MENU_ANCHORS="Advanced_OpenVPNClient_Content.asp Advanced_VPNClient_Content.asp Advanced_OpenVPNServer_Content.asp"

log_msg() { logger -st vpnroute-ui -p user.notice "$1"; }

# Official helper (am_get_webui_page). NOTE: busybox ash's `command -v` does NOT
# detect sourced shell functions, so we gate on helper.sh presence via a flag.
HELPER=/usr/sbin/helper.sh
if [ -f "$HELPER" ]; then
    # shellcheck disable=SC1090
    . "$HELPER"
    HAVE_HELPER=1
else
    HAVE_HELPER=0
fi

# Resolve the userX.asp slot for our page (idempotent: same file -> same slot).
get_page() {
    if [ "$HAVE_HELPER" != "1" ]; then
        log_msg "$HELPER not found (not a supported Merlin build)"
        return 1
    fi
    am_get_webui_page "$PAGE_SRC"
    # sets global $am_webui_page
}

###############################################################################
# menuTree injection (defensive, co-existing)
###############################################################################
# Write $1 into $2 preserving $2's inode (truncate + rewrite). Required because
# MENU_TMP may be bind-mounted onto /www; `mv` or `sed -i` would swap the inode
# and the live /www copy would keep showing stale content.
write_inplace() {
    cat "$1" > "$2"
}

inject_menu() {
    _page="$1"

    _mounted=0
    mount 2>/dev/null | grep -qF " $MENU_SRC " && _mounted=1

    # If nobody has bind-mounted menuTree yet, start from the real file.
    if [ "$_mounted" -eq 0 ]; then
        cp "$MENU_SRC" "$MENU_TMP" 2>/dev/null || {
            log_msg "Cannot read $MENU_SRC; skip menu injection"
            return 0
        }
    fi

    # RECONCILE: always drop any previous vpnroute entry first, then re-add it
    # pointing at the CURRENT slot. The assigned userX.asp can change between
    # runs (e.g. another addon took a lower slot), so a skip-if-present shortcut
    # would leave the menu pointing at a stale page -> current_url mismatch ->
    # getTabCode() crash and no tab row. Reconciling keeps menu url == page name.
    grep -vF "$MENU_MARK" "$MENU_TMP" > "$MENU_TMP.work" 2>/dev/null

    # Find an anchor that appears on a REAL tab-entry line: the line must contain
    # both the page filename (quoted) AND "tabName". This must never match an
    # 'index:' line - inserting an object there would corrupt menuTree.js and
    # break the entire router menu.
    _anchor=""
    for a in $MENU_ANCHORS; do
        if awk -v asp="\"$a\"" '
                index($0, asp) && index($0, "tabName") { found=1; exit }
                END { exit !found }
            ' "$MENU_TMP.work" 2>/dev/null; then
            _anchor="$a"; break
        fi
    done

    if [ -z "$_anchor" ]; then
        # Defensive: no anchor -> keep the reconciled (entry-removed) menu, intact.
        log_msg "No menu anchor found; menu left intact (no entry added)"
        write_inplace "$MENU_TMP.work" "$MENU_TMP"; rm -f "$MENU_TMP.work"
        [ "$_mounted" -eq 0 ] && mount -o bind "$MENU_TMP" "$MENU_SRC"
        return 0
    fi

    # Insert our tab EXACTLY ONCE, right after the first matching tab-entry line,
    # tagged with MENU_MARK for precise removal. url == the actual assigned slot.
    _entry="{url: \"$_page\", tabName: \"$TAB_NAME\"}, $MENU_MARK"
    awk -v asp="\"$_anchor\"" -v ins="$_entry" '
        !done && index($0, asp) && index($0, "tabName") { print; print ins; done=1; next }
        { print }
    ' "$MENU_TMP.work" > "$MENU_TMP.new" 2>/dev/null

    # Sanity check: only accept the edit if our marker appears exactly once.
    if [ "$(grep -cF "$MENU_MARK" "$MENU_TMP.new" 2>/dev/null)" = "1" ]; then
        write_inplace "$MENU_TMP.new" "$MENU_TMP"
        log_msg "Menu entry set to $_page (after $_anchor)"
    else
        write_inplace "$MENU_TMP.work" "$MENU_TMP"
        log_msg "Menu injection sanity check failed; entry not added"
    fi
    rm -f "$MENU_TMP.work" "$MENU_TMP.new"

    [ "$_mounted" -eq 0 ] && mount -o bind "$MENU_TMP" "$MENU_SRC"
}

remove_menu() {
    # Only touch our own line; leave the bind mount for other addons.
    # grep -vF (not sed: MENU_MARK has '/') then write in place to keep the inode.
    [ -f "$MENU_TMP" ] || return 0
    grep -vF "$MENU_MARK" "$MENU_TMP" > "$MENU_TMP.work" 2>/dev/null
    write_inplace "$MENU_TMP.work" "$MENU_TMP"
    rm -f "$MENU_TMP.work"
    log_msg "Menu entry removed"
}

###############################################################################
# service-event hook (shared /jffs/scripts/service-event, marker-scoped)
###############################################################################
install_service_event() {
    # Create the script with a shebang if it does not exist yet.
    if [ ! -f "$SERVICE_EVENT" ]; then
        printf '#!/bin/sh\n' > "$SERVICE_EVENT"
    fi
    # Guarantee a shebang on line 1 (some setups leave a bare file).
    if ! head -n 1 "$SERVICE_EVENT" 2>/dev/null | grep -q '^#!'; then
        { printf '#!/bin/sh\n'; cat "$SERVICE_EVENT"; } > "$SERVICE_EVENT.vrnew"
        cat "$SERVICE_EVENT.vrnew" > "$SERVICE_EVENT"
        rm -f "$SERVICE_EVENT.vrnew"
    fi
    chmod 0755 "$SERVICE_EVENT"

    # RECONCILE: drop any previous vpnroute line, then append the current one.
    # $2 in service-event is the EVENT name; only spawn our dispatcher on a match
    # (cheap test for every other event), backgrounded so we never block the chain.
    grep -vF "$HOOK_MARK" "$SERVICE_EVENT" > "$SERVICE_EVENT.work" 2>/dev/null
    cat "$SERVICE_EVENT.work" > "$SERVICE_EVENT"
    rm -f "$SERVICE_EVENT.work"
    printf '[ "$2" = "vpnroute" ] && /jffs/addons/vpnroute/vpnroute service_event "$@" & %s\n' \
        "$HOOK_MARK" >> "$SERVICE_EVENT"
    log_msg "service-event hook installed in $SERVICE_EVENT"
}

remove_service_event() {
    [ -f "$SERVICE_EVENT" ] || return 0
    grep -vF "$HOOK_MARK" "$SERVICE_EVENT" > "$SERVICE_EVENT.work" 2>/dev/null
    cat "$SERVICE_EVENT.work" > "$SERVICE_EVENT"
    rm -f "$SERVICE_EVENT.work"
    log_msg "service-event hook removed from $SERVICE_EVENT"
}

###############################################################################
# mount / unmount
###############################################################################
cmd_mount() {
    # Remove any stale copy of OUR page first (identified by the unique marker).
    # This makes re-mounts idempotent even when webui.asp content changed: the
    # freed slot is reused instead of am_get_webui_page leaking a new userX.asp.
    for f in /www/user/user*.asp; do
        [ -f "$f" ] || continue
        if grep -q "VPNROUTE_WEBUI_PAGE" "$f" 2>/dev/null; then
            rm -f "$f"
            log_msg "Removed stale page $f"
        fi
    done

    get_page || return 1
    if [ -z "$am_webui_page" ] || [ "$am_webui_page" = "none" ]; then
        log_msg "No free WebUI page slot (max reached). Aborting mount."
        return 1
    fi

    # Copy the page VERBATIM into the volatile /www/user slot. Do NOT rewrite the
    # content: am_get_webui_page compares md5(source) vs md5(installed) to stay
    # idempotent, so any edit here would leak a new userX.asp slot on every run.
    # The page resolves its own filename at runtime in JS instead.
    cp "$PAGE_SRC" "/www/user/$am_webui_page"

    # Publish status.json + domains.json into /www/user via control.sh (single
    # source of the base64/JSON logic). The page reads both from /user/. Output is
    # discarded so it does not pollute the $am_webui_page echoed at the end.
    [ -x "$ADDON_DIR/control.sh" ] && sh "$ADDON_DIR/control.sh" status >/dev/null 2>&1

    inject_menu "$am_webui_page"

    # Wire the Apply-from-WebUI trigger (restart_vpnroute -> service-event).
    install_service_event

    service restart_httpd
    log_msg "WebUI mounted at /www/user/$am_webui_page (tab: $TAB_NAME)"
    echo "$am_webui_page"
}

cmd_unmount() {
    get_page
    if [ -n "$am_webui_page" ] && [ "$am_webui_page" != "none" ]; then
        rm -f "/www/user/$am_webui_page"
    fi
    rm -f /www/user/vpnroute_status.json /www/user/vpnroute_domains.json
    remove_menu
    remove_service_event
    service restart_httpd
    log_msg "WebUI unmounted"
}

case "$1" in
    mount)   cmd_mount ;;
    unmount) cmd_unmount ;;
    *)
        echo "Usage: $0 {mount|unmount}" >&2
        exit 1
        ;;
esac
