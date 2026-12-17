#!/bin/sh
# dhclient exit hook (Proxmox Wi-Fi Edition).
#
# Sourced by /usr/sbin/dhclient-script (POSIX sh) after dhclient has applied
# the lease and run its own make_resolv_conf(). Keep this file POSIX-sh safe:
# no bashisms, no 'exit' and no shell option changes.
#
# Behavior (host.env must match the interface):
#   * role=mngmt, /etc/pve-wifi/dns-from-dhcp present:
#       rewrite /etc/resolv.conf from the lease (backup kept once at
#       /etc/resolv.conf.pve-static).
#   * role=uplink (Ethernet is management), marker absent:
#       restore the pre-Wi-Fi /etc/resolv.conf from the backup, because
#       dhclient-script's make_resolv_conf() overwrites it from the lease.
#       Also demote the Wi-Fi default route to metric 100 so the Ethernet
#       management default route stays preferred (Wi-Fi still takes over if
#       Ethernet goes away).
#   * marker present with role=uplink (explicit --dhcp-dns): lease DNS wins;
#       route demotion still applies.
#
# Environment overrides (tests/recovery):
#   PWE_HN_DHCP_MARKER PWE_HN_HOSTENV_FILE PWE_HN_RESOLV_CONF
#   PWE_HN_RESOLV_BACKUP PWE_HN_IP

pwe_dhclient_exit_hook() {
    pwe_marker=${PWE_HN_DHCP_MARKER:-/etc/pve-wifi/dns-from-dhcp}
    pwe_hostenv=${PWE_HN_HOSTENV_FILE:-/etc/pve-wifi/host.env}
    pwe_resolv=${PWE_HN_RESOLV_CONF:-/etc/resolv.conf}
    pwe_backup=${PWE_HN_RESOLV_BACKUP:-/etc/resolv.conf.pve-static}
    pwe_ip=${PWE_HN_IP:-ip}
    pwe_reason=${reason:-}
    pwe_interface=${interface:-}
    PWE_WIFI_ROLE=
    PWE_WIFI_IFACE=
    pwe_gw=

    case "$pwe_reason" in
        [Bb][Oo][Uu][Nn][Dd]|[Rr][Ee][Nn][Ee][Ww]|[Rr][Ee][Bb][Ii][Nn][Dd]|[Rr][Ee][Bb][Oo][Oo][Tt]) ;;
        *) return 0 ;;
    esac

    [ -n "$pwe_interface" ] && [ -r "$pwe_hostenv" ] || return 0
    # shellcheck disable=SC1090
    . "$pwe_hostenv" 2>/dev/null || return 0
    [ -n "${PWE_WIFI_IFACE:-}" ] && [ "${PWE_WIFI_IFACE:-}" = "$pwe_interface" ] || return 0

    # Auxiliary uplink: demote the Wi-Fi default route below Ethernet.
    if [ "${PWE_WIFI_ROLE:-}" = uplink ] && [ -n "${new_routers:-}" ]; then
        pwe_gw=${new_routers%% *}
        if [ -n "$pwe_gw" ] && command -v "$pwe_ip" >/dev/null 2>&1; then
            while "$pwe_ip" -4 route show default via "$pwe_gw" dev "$pwe_interface" metric 0 2>/dev/null | grep -q .; do
                "$pwe_ip" -4 route del default via "$pwe_gw" dev "$pwe_interface" metric 0 2>/dev/null || break
            done
            "$pwe_ip" -4 route replace default via "$pwe_gw" dev "$pwe_interface" metric 100 2>/dev/null || true
        fi
    fi

    if [ -f "$pwe_marker" ]; then
        [ -n "${new_domain_name_servers:-}" ] || return 0
        if [ -f "$pwe_resolv" ] && [ ! -f "$pwe_backup" ] &&
            ! grep -q '^# Managed by Proxmox Wi-Fi Edition' "$pwe_resolv" 2>/dev/null; then
            cp -p "$pwe_resolv" "$pwe_backup" 2>/dev/null || true
            chmod 644 "$pwe_backup" 2>/dev/null || true
        fi
        pwe_tmp=$(mktemp "${pwe_resolv}.pwe.XXXXXX" 2>/dev/null) || return 0
        {
            echo '# Managed by Proxmox Wi-Fi Edition (DHCP DNS; remove /etc/pve-wifi/dns-from-dhcp to opt out).'
            echo '# Static backup: /etc/resolv.conf.pve-static'
            [ -n "${new_domain_name:-}" ] && echo "search ${new_domain_name}"
            for pwe_ns in ${new_domain_name_servers:-}; do
                echo "nameserver ${pwe_ns}"
            done
        } >"$pwe_tmp" || {
            rm -f "$pwe_tmp"
            return 0
        }
        chmod 644 "$pwe_tmp" 2>/dev/null || true
        mv -f "$pwe_tmp" "$pwe_resolv" 2>/dev/null || rm -f "$pwe_tmp"
    elif [ "${PWE_WIFI_ROLE:-}" = uplink ] && [ -f "$pwe_backup" ]; then
        # dhclient-script already rewrote resolv.conf from this lease; restore
        # the management (Ethernet) resolver preserved by pwe-host-net-apply.
        if ! cmp -s "$pwe_backup" "$pwe_resolv" 2>/dev/null; then
            cp "$pwe_backup" "$pwe_resolv" 2>/dev/null || true
            chmod 644 "$pwe_resolv" 2>/dev/null || true
        fi
    fi
    return 0
}

pwe_dhclient_exit_hook
