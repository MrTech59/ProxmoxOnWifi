#!/usr/bin/env bash
# proxmox-wifi-repair — recovery/status tool for the persistent wireless
# configuration on an installed Proxmox Wi-Fi Edition host.
# Installed as /usr/local/sbin/proxmox-wifi-repair.
#
# Commands:
#   status      Show configured Wi-Fi state, link state, addressing, DNS and
#               the last recover/verify status files.
#   reconnect   ifdown --force + ifup the Wi-Fi interface and re-verify.
#   up          Bring the Wi-Fi interface up.
#   down        Bring the Wi-Fi interface down.
#   dns-refresh Rewrite static /etc/resolv.conf from host.env (management
#               role), then re-run the first-boot verification.
#   ethernet    Print the Ethernet fallback procedure and commands (no changes).
#
# Environment overrides (tests/recovery): PWE_HN_HOSTENV_FILE,
# PWE_HN_STATUS_FILE, PWE_HN_RECOVER_STATUS_FILE, PWE_HN_RESOLV_CONF,
# PWE_HN_RESOLV_BACKUP, PWE_HN_IFUP, PWE_HN_IFDOWN, PWE_HN_IP,
# PWE_HN_SYS_CLASS_NET, PWE_HN_WPA_CLI.

set -u

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" 2>/dev/null || {
    source /usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh
}

HOSTENV=${PWE_HN_HOSTENV_FILE:-$PWE_HN_HOSTENV}
STATUS_FILE=${PWE_HN_STATUS_FILE:-/run/proxmox-wifi/host-status.env}
RECOVER_FILE=${PWE_HN_RECOVER_STATUS_FILE:-/run/proxmox-wifi/recover-status.env}
RESOLV=${PWE_HN_RESOLV_CONF:-/etc/resolv.conf}
BACKUP=${PWE_HN_RESOLV_BACKUP:-/etc/resolv.conf.pve-static}
IFUP=${PWE_HN_IFUP:-ifup}
IFDOWN=${PWE_HN_IFDOWN:-ifdown}

usage() {
    sed -n '2,20p' "$0"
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
    printf 'kernel name: %s  iface: %s  mac: %s  open: %s  pinned-by: %s\n' \
        "${PWE_WIFI_KERNEL_NAME:-?}" "$iface" "${PWE_WIFI_MAC:-?}" \
        "${PWE_WIFI_OPEN:-?}" "${PWE_WIFI_PINNED_BY:-?}"
    if [[ -d "$PWE_HN_SYS_CLASS_NET/$iface" ]]; then
        printf 'link: present (%s)\n' "$iface"
        "$PWE_HN_IP" -brief addr show dev "$iface" 2>/dev/null | sed 's/^/  /'
        local oper assoc=no
        oper=$(cat "$PWE_HN_SYS_CLASS_NET/$iface/operstate" 2>/dev/null || echo unknown)
        printf 'operstate: %s\n' "$oper"
        if hn_wifi_associated "$iface"; then
            assoc=yes
        fi
        printf 'association: %s (wpa_state=COMPLETED/carrier)\n' "$assoc"
        "$PWE_HN_IP" route show default dev "$iface" 2>/dev/null | sed 's/^/  /'
    else
        printf 'link: MISSING (%s not present; is the wl module loaded?)\n' "$iface"
    fi
    printf 'resolv.conf:\n'
    sed 's/^/  /' "$RESOLV" 2>/dev/null | head -n 8
    if [[ -f "$RECOVER_FILE" ]]; then
        printf 'last recover: '
        cat "$RECOVER_FILE"
    fi
    if [[ -f "$STATUS_FILE" ]]; then
        printf 'last verify: '
        cat "$STATUS_FILE"
    fi
}

cmd_reconnect() {
    load_hostenv || return 1
    local iface=$PWE_WIFI_IFACE
    printf 'reconnecting %s ...\n' "$iface"
    "$IFDOWN" --force "$iface" 2>&1 || true
    "$PWE_HN_SLEEP" 1
    if "$IFUP" "$iface" 2>&1; then
        printf 'ifup %s succeeded\n' "$iface"
    else
        printf 'ifup %s failed; check `journalctl -u networking.service`, %s, and `iw dev`.\n' "$iface" "$RECOVER_FILE" >&2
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
    load_hostenv || return 1
    if [[ "${PWE_WIFI_ROLE:-}" == mngmt && -n "${PWE_WIFI_DNS:-}" ]]; then
        hn_write_resolv_conf "$RESOLV" "$PWE_WIFI_DNS" "$BACKUP" || return 1
        printf 'rewrote %s from host.env DNS (%s)\n' "$RESOLV" "$PWE_WIFI_DNS"
    else
        printf 'role=%s dhcp_dns=%s: DNS is managed by %s (or the Ethernet management interface); nothing static to rewrite.\n' \
            "${PWE_WIFI_ROLE:-?}" "${PWE_WIFI_DHCP_DNS:-0}" "$RESOLV"
    fi
    "$PWE_HN_HOME/bin/pwe-host-net-firstboot.sh" || true
    [[ -f "$STATUS_FILE" ]] && cat "$STATUS_FILE"
}

cmd_ethernet() {
    load_hostenv 2>/dev/null || true
    cat <<EOF
Ethernet fallback for Proxmox Wi-Fi Edition
============================================
Current Wi-Fi configuration: role=${PWE_WIFI_ROLE:-unknown} iface=${PWE_WIFI_IFACE:-unknown} (host.env: $HOSTENV)

1. Plug in an Ethernet cable and identify the wired NIC:
     ip -br link
     (names look like enp* eno* ens* eth0; Proxmox also lists them in the GUI)

2. If role=uplink (Ethernet is already the management interface):
     - /etc/network/interfaces and vmbr0 still bridge the Ethernet NIC; they
       were never modified for Wi-Fi. Wi-Fi is only the additive drop-in
       /etc/network/interfaces.d/zz-proxmox-wifi.
     - Check it:  ip -br addr; ip route; ping -c2 <gateway>
     - Force a retry:  systemctl restart networking   (or: ifreload -a)
     - Disable Wi-Fi persistence if desired:
         rm -f /etc/network/interfaces.d/zz-proxmox-wifi
         ifreload -a

3. If role=mngmt (Wi-Fi was the management interface):
     - The invalid vmbr0 bridge over Wi-Fi was removed at install time and the
       Wi-Fi stanza lives in /etc/network/interfaces.d/zz-proxmox-wifi.
     - Add the wired NIC to /etc/network/interfaces (replace <eth> with the
       name from 'ip -br link'), for example DHCP:
         auto <eth>
         iface <eth> inet dhcp
       or static:
         auto <eth>
         iface <eth> inet static
             address 192.168.1.50/24
             gateway 192.168.1.1
     - Then apply:
         ifreload -a
         (or: ifdown wlan0; ifup <eth>)
     - Optionally disable the Wi-Fi management stanza while on Ethernet:
         mv /etc/network/interfaces.d/zz-proxmox-wifi /root/zz-proxmox-wifi.disabled
         ifreload -a
     - Keep the Wi-Fi stanza if you want it back after unplugging Ethernet.

4. DNS: restore the pre-Wi-Fi static resolver if needed:
     cp /etc/resolv.conf.pve-static /etc/resolv.conf
   (or re-run: proxmox-wifi-repair dns-refresh)

5. Diagnostics:
     proxmox-wifi-repair status
     journalctl -b -t proxmox-wifi
     journalctl -b -u networking.service -u proxmox-wifi-recover.service -u proxmox-wifi-verify.service
     cat /run/proxmox-wifi/recover-status.env /run/proxmox-wifi/host-status.env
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
