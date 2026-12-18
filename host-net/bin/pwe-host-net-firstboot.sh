#!/usr/bin/env bash
# proxmox-wifi-firstboot — one-shot boot verification for the persistent
# wireless configuration.
#
# Installed as /usr/local/sbin/proxmox-wifi-firstboot and run by
# proxmox-wifi-verify.service after networking.service and
# proxmox-wifi-recover.service. It waits (bounded) for 802.11 association
# (wpa_cli wpa_state=COMPLETED, or sysfs carrier/operstate), IPv4 addressing
# and, for the management role, a default route; it then retries the gateway
# ping a bounded number of times. It observes the link, writes
# /run/proxmox-wifi/host-status.env (mode 0600), logs to the journal and
# never fails or blocks boot (always exits 0).

set -u

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" 2>/dev/null || {
    # Fallback for the sbin symlink layout.
    source /usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh
}

HOSTENV=${PWE_HN_HOSTENV_FILE:-$PWE_HN_HOSTENV}
STATUS_FILE=${PWE_HN_STATUS_FILE:-/run/proxmox-wifi/host-status.env}
RESOLV=${PWE_HN_RESOLV_CONF:-/etc/resolv.conf}
WAIT=${PWE_HN_FIRSTBOOT_WAIT:-20}
GW_TRIES=${PWE_HN_FIRSTBOOT_GW_TRIES:-3}

mkdir -p "$(dirname "$STATUS_FILE")" 2>/dev/null || true
chmod 700 "$(dirname "$STATUS_FILE")" 2>/dev/null || true

STATUS=degraded
DETAIL='no host.env'
IFACE='' GW=''

if [[ -r "$HOSTENV" ]]; then
    # shellcheck disable=SC1090
    . "$HOSTENV"
    IFACE=${PWE_WIFI_IFACE:-}
    GW=${PWE_WIFI_GATEWAY:-}
    ROLE=${PWE_WIFI_ROLE:-unknown}
    METHOD=${PWE_WIFI_METHOD:-unknown}
    DETAIL="iface=$IFACE ssid=${PWE_WIFI_SSID:-?} role=$ROLE method=$METHOD"

    if [[ -n "$IFACE" ]]; then
        local_elapsed=0
        addr=''
        while ((local_elapsed < WAIT)); do
            if [[ -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]]; then
                addr=$(hn_iface_ipv4 "$IFACE")
                if [[ -n "$addr" ]] && hn_wifi_associated "$IFACE"; then
                    if [[ "$ROLE" != mngmt ]] || hn_has_default_route "$IFACE"; then
                        break
                    fi
                fi
            fi
            "$PWE_HN_SLEEP" 1
            ((local_elapsed++))
        done

        addr=''
        assoc_ok=no
        if [[ -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]]; then
            addr=$(hn_iface_ipv4 "$IFACE")
            if hn_wifi_associated "$IFACE"; then
                assoc_ok=yes
            fi
        fi

        if [[ -z "$addr" ]]; then
            DETAIL="$DETAIL; no IPv4 address after ${WAIT}s (assoc=$assoc_ok)"
        elif [[ "$assoc_ok" != yes ]]; then
            DETAIL="$DETAIL; addr=$addr assoc=$assoc_ok (802.11 association did not complete after ${WAIT}s)"
        else
            gw_ok=unknown
            if [[ -n "$GW" ]]; then
                gw_ok=unreachable
                tries=0
                while ((tries < GW_TRIES)); do
                    tries=$((tries + 1))
                    if "$PWE_HN_TIMEOUT" 5 "$PWE_HN_PING" -c 2 -W 2 "$GW" >/dev/null 2>&1; then
                        gw_ok=reachable
                        break
                    fi
                    if ((tries < GW_TRIES)); then
                        "$PWE_HN_SLEEP" 1
                    fi
                done
            fi
            route_ok=unknown
            if [[ "$ROLE" == mngmt ]]; then
                if hn_has_default_route "$IFACE"; then
                    route_ok=present
                else
                    route_ok=missing
                fi
            fi
            dns_ok=missing
            if grep -Eq '^[[:space:]]*nameserver[[:space:]]+[0-9]' "$RESOLV" 2>/dev/null; then
                dns_ok=present
            fi
            DETAIL="$DETAIL; addr=$addr assoc=$assoc_ok gw=$GW($gw_ok) route=$route_ok dns=$dns_ok"
            if [[ "$gw_ok" == reachable || "$gw_ok" == unknown ]] &&
                [[ "$route_ok" != missing ]] && [[ "$dns_ok" != missing ]]; then
                STATUS=ok
            fi
        fi
    fi
fi

{
    printf 'status=%q\n' "$STATUS"
    printf 'timestamp=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
    printf 'detail=%q\n' "$DETAIL"
} >"$STATUS_FILE" 2>/dev/null || true
chmod 600 "$STATUS_FILE" 2>/dev/null || true

if [[ "$STATUS" == ok ]]; then
    if command -v "$PWE_HN_LOGGER" >/dev/null 2>&1; then
        "$PWE_HN_LOGGER" -t proxmox-wifi "wireless link verified: $DETAIL" 2>/dev/null || true
    fi
    printf '[proxmox-wifi] ok: %s\n' "$DETAIL" >&2
else
    if command -v "$PWE_HN_LOGGER" >/dev/null 2>&1; then
        "$PWE_HN_LOGGER" -t proxmox-wifi -p daemon.warning \
            "wireless verification failed: $DETAIL. Recovery: proxmox-wifi-repair status | reconnect | ethernet (Ethernet fallback; see /usr/local/lib/proxmox-wifi/README-host-net.md)." 2>/dev/null || true
    fi
    printf '[proxmox-wifi] %s: %s\n' "$STATUS" "$DETAIL" >&2
    printf '[proxmox-wifi] recovery: proxmox-wifi-repair status | reconnect | ethernet; manual steps in /usr/local/lib/proxmox-wifi/README-host-net.md\n' >&2
fi

exit 0
