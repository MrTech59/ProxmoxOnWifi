#!/usr/bin/env bash
# proxmox-wifi-repair — recovery/status tool for the persistent wireless
# configuration on an installed Proxmox Wi-Fi Edition host.
# Installed as /usr/local/sbin/proxmox-wifi-repair.
#
# Commands:
#   status      Show configured Wi-Fi state, link state, addressing, DNS.
#   reconnect   ifdown/ifup the Wi-Fi interface and re-verify.
#   up          Bring the Wi-Fi interface up (ifdown first is safer: use reconnect).
#   down        Bring the Wi-Fi interface down.
#   dns-refresh Re-run the first-boot verification and refresh status file.
#   ethernet    Explain/confirm Ethernet fallback path (no changes made).

set -u

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" 2>/dev/null || {
    source /usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh
}

HOSTENV=${PWE_HN_HOSTENV_FILE:-/etc/pve-wifi/host.env}
STATUS_FILE=${PWE_HN_STATUS_FILE:-/run/proxmox-wifi/host-status.env}
IFUP=${PWE_HN_IFUP:-ifup}
IFDOWN=${PWE_HN_IFDOWN:-ifdown}

usage() {
    sed -n '2,16p' "$0"
}

load_hostenv() {
    [[ -r "$HOSTENV" ]] || {
        printf 'error: %s not found; Wi-Fi persistence was not applied.\n' "$HOSTENV" >&2
        return 1
    }
    # shellcheck disable=SC1090
    . "$HOSTENV"
    [[ -n "${PWE_WIFI_IFACE:-}" ]] || {
        printf 'error: host.env lacks PWE_WIFI_IFACE\n' >&2
        return 1
    }
}

cmd_status() {
    load_hostenv || return 1
    local iface=$PWE_WIFI_IFACE
    printf 'configured: ssid=%s role=%s method=%s ip=%s/%s gw=%s dns=%s\n' \
        "${PWE_WIFI_SSID:-?}" "${PWE_WIFI_ROLE:-?}" "${PWE_WIFI_METHOD:-?}" \
        "${PWE_WIFI_IP:-?}" "${PWE_WIFI_PREFIX:-?}" \
        "${PWE_WIFI_GATEWAY:-}" "${PWE_WIFI_DNS:-}"
    printf 'kernel name: %s  mac: %s  open: %s\n' \
        "${PWE_WIFI_KERNEL_NAME:-?}" "${PWE_WIFI_MAC:-?}" "${PWE_WIFI_OPEN:-?}"
    if [[ -d "$PWE_HN_SYS_CLASS_NET/$iface" ]]; then
        printf 'link: present (%s)\n' "$iface"
        "$PWE_HN_IP" -brief addr show dev "$iface" 2>/dev/null | sed 's/^/  /'
        local oper
        oper=$(cat "$PWE_HN_SYS_CLASS_NET/$iface/operstate" 2>/dev/null || echo unknown)
        printf 'operstate: %s\n' "$oper"
        "$PWE_HN_IP" route show default dev "$iface" 2>/dev/null | sed 's/^/  /'
    else
        printf 'link: MISSING (%s not present; is the wl module loaded?)\n' "$iface"
    fi
    printf 'resolv.conf:\n'
    sed 's/^/  /' /etc/resolv.conf 2>/dev/null | head -n 8
    [[ -f "$STATUS_FILE" ]] && { printf 'last verify: '; cat "$STATUS_FILE"; }
}

cmd_reconnect() {
    load_hostenv || return 1
    local iface=$PWE_WIFI_IFACE
    printf 'reconnecting %s ...\n' "$iface"
    "$IFDOWN" "$iface" 2>&1 || true
    sleep 1
    if "$IFUP" "$iface" 2>&1; then
        printf 'ifup %s succeeded\n' "$iface"
    else
        printf 'ifup %s failed; check `journalctl -u networking.service` and wpa_supplicant logs.\n' "$iface" >&2
        return 1
    fi
    "$PWE_HN_HOME/bin/pwe-host-net-firstboot.sh" || true
}

cmd_simple() {
    load_hostenv || return 1
    local iface=$PWE_WIFI_IFACE
    case "$1" in
        up)   "$IFUP" "$iface" ;;
        down) "$IFDOWN" "$iface" ;;
    esac
}

cmd_dns_refresh() {
    "$PWE_HN_HOME/bin/pwe-host-net-firstboot.sh" || true
    [[ -f "$STATUS_FILE" ]] && cat "$STATUS_FILE"
}

cmd_ethernet() {
    cat <<'EOF'
Ethernet fallback on Proxmox Wi-Fi Edition:
  1. Plug in an Ethernet cable. The installer-configured mgmt interface
     (e.g. eth0/enp*s*) comes up independently of Wi-Fi.
  2. If Wi-Fi was the management interface, re-run the installer network
     step or edit /etc/network/interfaces: change the mgmt stanza to the
     Ethernet device and remove/adjust the wpa-* options, then:
       ifreload -a        # or: ifdown wlan0 && ifup <ethdev>
  3. Wi-Fi can stay configured for VM/container NAT uplink; it is simply
     not required for host management once Ethernet is present.
  4. To disable Wi-Fi entirely:
       rm /etc/network/interfaces.d/zz-proxmox-wifi
       # and remove the wpa-* lines / stanza for the wireless iface
       ifreload -a
EOF
}

cmd=${1:-status}
case "$cmd" in
    status) cmd_status ;;
    reconnect) cmd_reconnect ;;
    up|down) cmd_simple "$cmd" ;;
    dns-refresh) cmd_dns_refresh ;;
    ethernet) cmd_ethernet ;;
    help|--help|-h) usage ;;
    *) usage; exit 2 ;;
esac
