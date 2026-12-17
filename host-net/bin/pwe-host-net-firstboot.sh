#!/usr/bin/env bash
# proxmox-wifi-firstboot — one-shot boot verification for the persistent
# wireless configuration. Installed as /usr/local/sbin/proxmox-wifi-firstboot
# and run by proxmox-wifi-verify.service. Never fails the boot.

set -u

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" 2>/dev/null || {
    # Fallback for the sbin symlink layout.
    source /usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh
}

HOSTENV=${PWE_HN_HOSTENV_FILE:-/etc/pve-wifi/host.env}
STATUS_FILE=${PWE_HN_STATUS_FILE:-/run/proxmox-wifi/host-status.env}
WAIT=${PWE_HN_FIRSTBOOT_WAIT:-30}

mkdir -p "$(dirname "$STATUS_FILE")" 2>/dev/null || true
chmod 700 "$(dirname "$STATUS_FILE")" 2>/dev/null || true

STATUS=degraded
DETAIL='no host.env'
IFACE='' GW='' IP=''

if [[ -r "$HOSTENV" ]]; then
    # shellcheck disable=SC1090
    . "$HOSTENV"
    IFACE=${PWE_WIFI_IFACE:-}
    GW=${PWE_WIFI_GATEWAY:-}
    IP=${PWE_WIFI_IP:-}
    DETAIL="iface=$IFACE ssid=${PWE_WIFI_SSID:-?} role=${PWE_WIFI_ROLE:-?} method=${PWE_WIFI_METHOD:-?}"

    if [[ -n "$IFACE" ]]; then
        local_elapsed=0
        addr=''
        while ((local_elapsed < WAIT)); do
            if [[ -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]]; then
                addr=$("$PWE_HN_IP" -4 -o addr show dev "$IFACE" 2>/dev/null |
                    awk '$3 == "inet" { print $4; exit }')
                [[ -n "$addr" ]] && break
            fi
            "$PWE_HN_SLEEP" 1
            ((local_elapsed++))
        done

        if [[ -z "$addr" ]]; then
            DETAIL="$DETAIL; no IPv4 address after ${WAIT}s"
        else
            # gateway reachability when we know the gateway
            gw_ok=unknown
            if [[ -n "$GW" ]]; then
                if "$PWE_HN_TIMEOUT" 5 "$PWE_HN_PING" -c 2 -W 2 "$GW" >/dev/null 2>&1; then
                    gw_ok=reachable
                else
                    gw_ok=unreachable
                fi
            fi
            # default route sanity for the mngmt role
            route_ok=unknown
            if [[ "${PWE_WIFI_ROLE:-}" == mngmt ]]; then
                if "$PWE_HN_IP" route show default dev "$IFACE" 2>/dev/null | grep -q .; then
                    route_ok=present
                else
                    route_ok=missing
                fi
            fi
            if [[ "$gw_ok" == reachable || "$gw_ok" == unknown && "$route_ok" != missing ]]; then
                STATUS=ok
                DETAIL="$DETAIL; addr=$addr gw=$GW($gw_ok) route=$route_ok"
            else
                DETAIL="$DETAIL; addr=$addr gw=$GW($gw_ok) route=$route_ok"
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

if command -v logger >/dev/null 2>&1; then
    if [[ "$STATUS" == ok ]]; then
        logger -t proxmox-wifi "wireless link verified: $DETAIL"
    else
        logger -t proxmox-wifi -p daemon.warning \
            "wireless verification failed: $DETAIL. Recovery: connect Ethernet, then run 'proxmox-wifi-repair status' or see /usr/local/lib/proxmox-wifi/README section 'Recovery'."
    fi
else
    printf '[proxmox-wifi] %s: %s\n' "$STATUS" "$DETAIL" >&2
fi

exit 0
