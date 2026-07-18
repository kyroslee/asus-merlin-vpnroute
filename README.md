# asus-merlin-vpnroute

Selective, domain-based VPN policy routing for **Asuswrt-Merlin**, with a native WebUI page.

Route only the domains you choose (e.g. ChatGPT, Claude) through a VPN client, while
everything else keeps using your normal connection.

> Status: active development. Tested on a single device (RT-AX86U Pro, firmware
> 3006.102.5). Use at your own risk.

## Features

- **Domain-based selective routing** — resolves a domain list into an `ipset`, marks
  matching packets (fwmark) and policy-routes them out a VPN interface (routing table 300).
- **Native WebUI page** — "Domain VPN Routing" appears under the VPN menu, built on the
  official Asuswrt-Merlin Addons API. Edit the settings and the domain list, then Apply.
- **Multiple source interfaces** — route LAN clients and/or OpenVPN-server clients
  (e.g. `br0 tun22`).
- **Survives reboots & firewall restarts** — persistence via `services-start`,
  `firewall-start`, and `openvpn-event` hooks (routing is (re)applied when the VPN
  interface actually comes up).
- **Scheduled refresh** — a cron job re-resolves the domain list so the `ipset` tracks
  changing service IPs.
- **Clean lifecycle** — `install` / `update` / `uninstall` / `rollback`, all idempotent,
  never clobbering your domain list or settings.

## Requirements

- An ASUS router running **Asuswrt-Merlin** with Addons API + custom user pages
  (386.1+ / 3006.x). Developed and tested on **RT-AX86U Pro / 3006.102.5**.
- JFFS custom scripts & configs **enabled**.
- A working **VPN client** interface to route through (OpenVPN client `tunNN`, or a
  WireGuard client `wgcN`). "Create NAT on tunnel" should be enabled on that client.

## How it works

```
custom_settings.txt ──▶ control.sh ──▶ vpnroute.conf ──▶ vpnroute.sh (engine)
   (WebUI settings)      (control)       (14 keys)        ipset + iptables mangle
                                                          fwmark 0x55 ─▶ table 300 ─▶ VPN_IF
        WebUI page  ◀── status.json / domains.json (served from /www/user)
   vpnroute-resolve.sh (cron) ──▶ refreshes the ipset from the domain list
```

The engine (`vpnroute.sh`) is unchanged policy-routing logic; the addon layers settings,
a WebUI, and lifecycle/persistence around it. Nothing routes packets except the engine.

## Installation

The router does not need `git`. On a PC/Mac:

```sh
git clone git@github.com:kyroslee/asus-merlin-vpnroute.git
cd asus-merlin-vpnroute
# copy the addon files to the router (-O uses the legacy SCP protocol; dropbear
# has no sftp-server). Replace <user>/<router>/<port> with your own.
scp -O -P <port> src/* <user>@<router>:/tmp/vrnew/
```

On the router:

```sh
sh /tmp/vrnew/install.sh install /tmp/vrnew
```

This copies the files to `/jffs/addons/vpnroute`, seeds defaults, installs the persistence
hooks, mounts the WebUI page, and applies routing. Then open the router WebUI →
**VPN → Domain VPN Routing**.

## WebUI

| Field | Meaning |
|---|---|
| Routing | Enable / disable the whole feature. |
| VPN client interface | The tunnel to route selected domains through, e.g. `tun12` (OpenVPN client 2) or `wgc1`. |
| Source interface(s) | Space-separated ingress interfaces to policy-route, e.g. `br0` or `br0 tun22`. |
| Refresh interval | Minutes between domain re-resolves (1–59). |
| DNS server | Resolver used to collect IPs (default `127.0.0.1`). |
| Routing table ID / Firewall mark | Advanced; defaults `300` / `0x55`. |
| Domain list | One domain per line; lines starting with `#` are comments. |

The domain editor uses an optimistic lock: if `domains.txt` changed on disk (e.g. edited
over SSH) since the page loaded, Apply is rejected with a conflict warning instead of
silently overwriting your change.

## CLI

`/jffs/addons/vpnroute/vpnroute <command>`:

| Command | Description |
|---|---|
| `apply` | Regenerate config from settings and (re)apply routing. |
| `reapply` | Re-lay engine rules only (after a firewall flush). |
| `enable` / `disable` | Turn routing on/off and apply. |
| `status` | Print current status as JSON. |
| `webui` / `unwebui` | Mount / unmount the WebUI page. |
| `update [SRC]` | Back up, re-copy addon files (keeps settings + domains), reapply. |
| `uninstall [purge]` | Remove the addon (`purge` also deletes settings + `domains.txt`). |
| `rollback` | Restore the most recent pre-update backup. |
| `hooks-install` / `hooks-remove` / `hooks-migrate` | Manage persistence hooks. |

## Update

```sh
scp -O -P <port> src/* <user>@<router>:/tmp/vrnew/
/jffs/addons/vpnroute/vpnroute update /tmp/vrnew
```

A timestamped backup (`/jffs/addons/vpnroute.bak.<ts>`) is created first; your
`domains.txt` and settings are preserved. Revert with `vpnroute rollback`.

## Uninstall

```sh
/jffs/addons/vpnroute/vpnroute uninstall         # keep settings + domain list
/jffs/addons/vpnroute/vpnroute uninstall purge    # also remove settings + domains.txt
```

## Configuration keys

The engine reads 14 keys from `vpnroute.conf`; the WebUI exposes the common ones. Advanced
keys (`LAN_IF`, `LAN_SUBNET`, `FWMARK_PRIORITY`, `IPSET_NAME`, `IPSET_MAXELEM`,
`IPSET_TIMEOUT`, `IPTABLES_CHAIN`) are managed automatically with sensible defaults
(`LAN_SUBNET` is derived from nvram).

## License

[MIT](LICENSE).
