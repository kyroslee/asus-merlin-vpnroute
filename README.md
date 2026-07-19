# asus-merlin-vpnroute

Selective, domain-based VPN policy routing for **Asuswrt-Merlin**, with a native WebUI page.

Route only the domains you choose (e.g. ChatGPT, Claude) through a VPN client, while
everything else keeps using your normal connection.

> Status: active development. Tested on a single device (RT-AX86U Pro, firmware
> 3006.102.5). Use at your own risk.

## Features

- **Domain-based selective routing** — resolves a domain list into an `ipset`, marks
  matching packets (fwmark) and policy-routes them out a VPN interface.
- **Up to 10 independent tunnels** — `tun11`-`tun15` (OpenVPN clients) and `wgc1`-`wgc5`
  (WireGuard clients) can each be enabled with their own domain list, routed
  simultaneously. Each tunnel's ipset / routing table / fwmark / mangle chain is
  derived automatically; nothing to configure beyond enable + domain list per tunnel.
- **Native WebUI page** — "Domain VPN Routing" appears under the VPN menu, built on the
  official Asuswrt-Merlin Addons API. A tab per tunnel; edit the settings and each
  tunnel's domain list, then Apply.
- **Multiple source interfaces** — route LAN clients and/or OpenVPN-server clients
  (e.g. `br0 tun22`), shared across every tunnel.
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
   (WebUI settings)      (control)   (shared scalars +    per-slot ipset + mangle chain
                                      ACTIVE_SLOTS list)   fwmark ─▶ table ─▶ tunnel iface
        WebUI page  ◀── status.json / domains_<iface>.json (served from /www/user)
   vpnroute-resolve.sh (cron) ──▶ refreshes each active slot's ipset from its domain list
```

Every tunnel is a **slot** (`tun11`-`tun15`, `wgc1`-`wgc5`); `slots.sh` derives that
slot's ipset name, routing table, fwmark, ip-rule priority and mangle chain from its
fixed position, so nothing but "enabled" + "domain list" is stored per tunnel. The
engine (`vpnroute.sh`) loops over all slots on every apply; the addon layers settings,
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

Shared settings (apply to every tunnel):

| Field | Meaning |
|---|---|
| Routing | Enable / disable the whole feature. |
| Source interface(s) | Space-separated ingress interfaces to policy-route, e.g. `br0` or `br0 tun22`. |
| Refresh interval | Minutes between domain re-resolves (1–59). |
| DNS server | Resolver used to collect IPs (default `127.0.0.1`). |

Per-tunnel (one tab per slot, `tun11`-`tun15` / `wgc1`-`wgc5`):

| Field | Meaning |
|---|---|
| Enabled | Turn this specific tunnel's routing on/off. |
| Domain list | One domain per line for this tunnel; lines starting with `#` are comments. |

Each tunnel's ipset / routing table / fwmark / mangle chain is derived automatically —
there is nothing else to configure per tunnel. A tunnel with no domains enabled routes
no traffic.

Each tunnel's domain editor uses an optimistic lock: if that tunnel's `domains-<iface>.txt`
changed on disk (e.g. edited over SSH) since the tab loaded, Apply is rejected for that
tunnel with a conflict warning instead of silently overwriting your change.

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
| `uninstall [purge]` | Remove the addon (`purge` also deletes settings + all `domains-*.txt`). |
| `rollback` | Restore the most recent pre-update backup. |
| `hooks-install` / `hooks-remove` / `hooks-migrate` | Manage persistence hooks. |

## Update

```sh
scp -O -P <port> src/* <user>@<router>:/tmp/vrnew/
/jffs/addons/vpnroute/vpnroute update /tmp/vrnew
```

A timestamped backup (`/jffs/addons/vpnroute.bak.<ts>`) is created first; your
`domains-*.txt` files and settings are preserved. Revert with `vpnroute rollback`.

Upgrading from the old single-tunnel version migrates your existing `domains.txt`
onto its slot automatically (e.g. `domains-tun12.txt`), carrying over its enabled state.

## Uninstall

```sh
/jffs/addons/vpnroute/vpnroute uninstall         # keep settings + domain lists
/jffs/addons/vpnroute/vpnroute uninstall purge    # also remove settings + domains-*.txt
```

## Configuration keys

`vpnroute.conf` holds the shared scalars (`SRC_INTERFACES`, `LAN_IF`, `LAN_SUBNET`,
`REFRESH_MIN`, `DNS_SERVER`, `IPSET_MAXELEM`, `IPSET_TIMEOUT`) plus `ACTIVE_SLOTS`, the
list of currently-enabled tunnels. Per-slot resources (ipset name, routing table id,
fwmark, ip-rule priority, mangle chain) are never stored — `slots.sh` derives them from
each tunnel's fixed position (`tun11`-`tun15`, `wgc1`-`wgc5`). `LAN_SUBNET` is derived
from nvram when unset.

## License

[MIT](LICENSE).
