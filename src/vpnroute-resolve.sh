#!/bin/sh
CONF=/jffs/addons/vpnroute/vpnroute.conf
[ -f "$CONF" ] || { logger -t vpnroute-resolve "config missing, abort"; exit 1; }
. "$CONF"
[ "${ENABLED}" = "1" ] || exit 0

SET="${IPSET_NAME}"
DOMAIN_FILE=/jffs/addons/vpnroute/domains.txt
[ -f "$DOMAIN_FILE" ] || { logger -t vpnroute-resolve "domain file missing, abort"; exit 1; }

ipset -q list "$SET" >/dev/null 2>&1 || ipset create "$SET" hash:ip maxelem "${IPSET_MAXELEM}" timeout "${IPSET_TIMEOUT}" -exist

# One domain per line; supports inline "#" comments, blank lines, CRLF
while IFS= read -r line; do
    d=$(echo "$line" | tr -d '\r' | sed 's/#.*//' | xargs)
    [ -z "$d" ] && continue
    for host in $d; do
        nslookup "$host" "${DNS_SERVER}" 2>/dev/null \
            | grep 'Address ' \
            | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' \
            | grep -v '^127\.' \
            | grep -Fvx "${DNS_SERVER}" \
            | while read -r ip; do ipset -q add "$SET" "$ip"; done
    done
done < "$DOMAIN_FILE"
