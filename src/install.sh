#!/bin/sh
###############################################################################
# install.sh - install / uninstall / update / rollback for the vpnroute addon (M6)
#
# STATUS: NOT YET TESTED ON THE ROUTER (written offline; verify on deploy).
#
# Local-directory based (no network download): a fresh install copies the addon
# files from a staged source directory into /jffs/addons/vpnroute, seeds defaults,
# installs the persistence hooks, migrates any legacy hand-wired lines, mounts the
# WebUI and applies routing. Once installed, the `vpnroute` dispatcher delegates
# uninstall/update/rollback back here.
#
# Usage:
#   sh install.sh install   [SRC_DIR]   # SRC_DIR defaults to this script's dir
#   sh install.sh update    [SRC_DIR]   # backup, re-copy code, keep domains/settings
#   sh install.sh uninstall [purge]     # 'purge' also removes settings + domains.txt
#   sh install.sh rollback              # restore the most recent .bak.<ts> snapshot
###############################################################################

ADDON_DIR=/jffs/addons/vpnroute
SETTINGS_PREFIX=vpnroute_
DOMAINS="$ADDON_DIR/domains.txt"

# Files that make up the addon (copied on install/update). domains.txt is NOT
# here on purpose: it is user data, seeded once from domains.default.txt and then
# preserved across updates.
ADDON_FILES="vpnroute control.sh mount-ui.sh hooks.sh install.sh vpnroute.sh vpnroute-resolve.sh webui.asp version domains.default.txt"
EXEC_FILES="vpnroute control.sh mount-ui.sh hooks.sh install.sh vpnroute.sh vpnroute-resolve.sh"

log_msg() { logger -st vpnroute-install -p user.notice "$1"; echo "$1"; }

HELPER=/usr/sbin/helper.sh
if [ -f "$HELPER" ]; then
    # shellcheck disable=SC1090
    . "$HELPER"
    HAVE_HELPER=1
else
    HAVE_HELPER=0
fi

# Resolve the source directory: explicit arg, else the directory this script is in.
src_dir() {
    if [ -n "$1" ] && [ -d "$1" ]; then
        echo "$1"; return
    fi
    _d="$(dirname "$0")"
    ( cd "$_d" 2>/dev/null && pwd )
}

copy_files() {
    _src="$1"
    [ -d "$_src" ] || { log_msg "ERROR: source dir '$_src' not found"; return 1; }
    mkdir -p "$ADDON_DIR"
    for f in $ADDON_FILES; do
        if [ -f "$_src/$f" ]; then
            cp "$_src/$f" "$ADDON_DIR/$f"
        else
            log_msg "WARN: missing source file $f in $_src"
        fi
    done
    for f in $EXEC_FILES; do
        [ -f "$ADDON_DIR/$f" ] && chmod 0755 "$ADDON_DIR/$f"
    done
}

# Seed domains.txt from the default only if the user has none yet (preserve edits).
seed_domains() {
    if [ ! -f "$DOMAINS" ] && [ -f "$ADDON_DIR/domains.default.txt" ]; then
        cp "$ADDON_DIR/domains.default.txt" "$DOMAINS"
        log_msg "Seeded domains.txt from default"
    fi
}

# Seed a setting only when absent (idempotent + migration-safe: never clobber).
seed_settings() {
    [ "$HAVE_HELPER" = "1" ] || return 0
    _seed() { [ -z "$(am_settings_get "$SETTINGS_PREFIX$1" 2>/dev/null)" ] && am_settings_set "$SETTINGS_PREFIX$1" "$2"; }
    _seed enabled 1
    _seed vpnif tun12
    _seed srcif br0
    _seed refreshmin 3
    _seed tableid 300
    _seed fwmark 0x55
    _seed dns_server 127.0.0.1
}

remove_settings() {
    [ "$HAVE_HELPER" = "1" ] || return 0
    for k in enabled vpnif srcif refreshmin tableid fwmark dns_server \
             domains_conflict domains_b64 domains_base_md5; do
        am_settings_set "$SETTINGS_PREFIX$k" "" 2>/dev/null
    done
    log_msg "Removed vpnroute_* settings"
}

backup_current() {
    if [ -d "$ADDON_DIR" ]; then
        _ts="$(date +%s 2>/dev/null)"
        _bak="${ADDON_DIR}.bak.${_ts}"
        cp -a "$ADDON_DIR" "$_bak"
        log_msg "Backed up current install to $_bak"
    fi
}

###############################################################################
# Subcommands
###############################################################################
cmd_install() {
    _src="$(src_dir "$1")"
    log_msg "Installing vpnroute from $_src"
    copy_files "$_src" || return 1
    seed_domains
    seed_settings
    sh "$ADDON_DIR/hooks.sh" migrate       # drop legacy hand-wired lines
    sh "$ADDON_DIR/hooks.sh" install all    # services-start, firewall-start, openvpn-event
    sh "$ADDON_DIR/vpnroute" webui          # mount WebUI page + menu + service-event hook
    sh "$ADDON_DIR/vpnroute" apply          # generate conf + apply routing + cron
    log_msg "Install complete."
}

cmd_update() {
    _src="$(src_dir "$1")"
    log_msg "Updating vpnroute from $_src"
    backup_current
    copy_files "$_src" || return 1
    seed_domains                            # only if missing
    seed_settings                           # only missing keys
    sh "$ADDON_DIR/hooks.sh" migrate
    sh "$ADDON_DIR/hooks.sh" install all     # reconcile (idempotent)
    sh "$ADDON_DIR/vpnroute" webui           # remount the updated page
    sh "$ADDON_DIR/vpnroute" apply
    log_msg "Update complete."
}

cmd_uninstall() {
    _mode="$1"
    log_msg "Uninstalling vpnroute (mode=${_mode:-keep-data})"
    sh "$ADDON_DIR/vpnroute" disable  2>/dev/null   # teardown routing, cron off, enabled=0
    sh "$ADDON_DIR/vpnroute" unwebui  2>/dev/null   # remove page, menu, service-event hook
    sh "$ADDON_DIR/hooks.sh" remove all 2>/dev/null # services-start/firewall-start/openvpn-event
    cru d vpnroute 2>/dev/null
    if [ "$_mode" = "purge" ]; then
        remove_settings
        rm -f "$DOMAINS"
        log_msg "Purged settings and domains.txt"
    fi
    # Remove the addon dir last. cd out first: this script lives inside it (already
    # loaded into memory, so removing it mid-run is safe on Linux).
    cd /
    rm -rf "$ADDON_DIR"
    log_msg "Uninstall complete."
}

cmd_rollback() {
    _bak="$(ls -dt "${ADDON_DIR}.bak."* 2>/dev/null | head -1)"
    [ -n "$_bak" ] || { log_msg "ERROR: no ${ADDON_DIR}.bak.* snapshot found"; return 1; }
    log_msg "Rolling back to $_bak"
    sh "$ADDON_DIR/vpnroute" disable 2>/dev/null
    sh "$ADDON_DIR/vpnroute" unwebui 2>/dev/null
    cd /
    rm -rf "$ADDON_DIR"
    mv "$_bak" "$ADDON_DIR"
    sh "$ADDON_DIR/hooks.sh" install all 2>/dev/null
    sh "$ADDON_DIR/vpnroute" webui 2>/dev/null
    sh "$ADDON_DIR/vpnroute" apply 2>/dev/null
    log_msg "Rolled back to $_bak"
}

case "$1" in
    install)   cmd_install "$2" ;;
    update)    cmd_update "$2" ;;
    uninstall) cmd_uninstall "$2" ;;
    rollback)  cmd_rollback ;;
    *)
        echo "Usage: $0 {install [SRC]|update [SRC]|uninstall [purge]|rollback}" >&2
        exit 1
        ;;
esac
