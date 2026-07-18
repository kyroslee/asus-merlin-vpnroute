# Changelog

All notable changes to this project are documented here. This project adheres to
[Semantic Versioning](https://semver.org/).

## [0.2.0] - 2026-07-18

Initial public release. Packages an existing on-router policy-routing engine into a
publishable Asuswrt-Merlin addon with a native WebUI.

### Added
- **Control layer** (`control.sh`): maps the official `custom_settings` store to the
  engine, regenerating the full 14-key `vpnroute.conf`; `apply` / `reapply` / `enable`
  / `disable` / `status`, cron management, and `status.json` publishing.
- **WebUI page** (`webui.asp` + `mount-ui.sh`): "Domain VPN Routing" tab via the official
  Addons API (`am_get_webui_page`), with defensive, co-existing `menuTree.js` injection.
  Two-way settings + domain-list editing through `amng_custom` → `service-event`, with an
  optimistic lock guarding against out-of-band `domains.txt` edits.
- **Multiple source interfaces**, stored comma-separated (firmware `get_custom_settings()`
  truncates values at the first space) and expanded to spaces for the engine.
- **Persistence hooks** (`hooks.sh`): idempotent, marker-scoped lines in `services-start`,
  `firewall-start`, and `openvpn-event`; routing is (re)applied when the VPN interface
  comes up (the reliable post-reboot trigger), and re-laid after firewall restarts.
- **Lifecycle** (`install.sh`): local-directory `install` / `update` / `uninstall` /
  `rollback`, plus `migrate` to remove legacy hand-wired persistence lines.
- Documentation: README, LICENSE (MIT), this changelog.

### Notes / known limitations
- Verified on RT-AX86U Pro (3006.102.5): control layer, WebUI (read + write), multi-
  interface routing, and `update` are validated on-device. Full end-to-end reboot and the
  `uninstall`/`rollback` paths are implemented but not yet exhaustively field-tested.
- Firmware-specific accommodations: busybox has no `base64`/`seq`/`command`; OpenSSL is
  used for base64; ASUS httpd serves `.json` but not `.txt` under `/user/`.
