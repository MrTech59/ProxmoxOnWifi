#!/usr/bin/env bash
# dhclient exit hook (Proxmox Wi-Fi Edition).
#
# Inert unless /etc/pve-wifi/dns-from-dhcp exists (created by
# pwe-host-net-apply --dhcp-dns, an explicit opt-in). When enabled and the
# Wi-Fi interface renews/binds, this writes /etc/resolv.conf from the lease
# so the host can resolve names without resolvconf (which PVE does not
# ship). The pre-existing static resolv.conf is preserved once at
# /etc/resolv.conf.pve-static.
#
# dhclient hook environment: $interface, $reason,
# $new_domain_name_servers, $new_domain_name.

set -u

MARKER=${PWE_HN_DHCP_MARKER:-/etc/pve-wifi/dns-from-dhcp}
HOSTENV=${PWE_HN_HOSTENV_FILE:-/etc/pve-wifi/host.env}
RESOLV=${PWE_HN_RESOLV_CONF:-/etc/resolv.conf}
BACKUP=${PWE_HN_RESOLV_BACKUP:-/etc/resolv.conf.pve-static}

[[ -f "$MARKER" && -f "$HOSTENV" ]] || exit 0
[[ "${reason:-}" == bound || "${reason:-}" == renew ]] || exit 0

# shellcheck disable=SC1090
. "$HOSTENV"
[[ "${PWE_WIFI_IFACE:-}" == "${interface:-}" ]] || exit 0
[[ -n "${new_domain_name_servers:-}" ]] || exit 0

# Preserve the installer's static resolv.conf once before taking over.
if [[ -f "$RESOLV" && ! -f "$BACKUP" ]]; then
    cp -p "$RESOLV" "$BACKUP" 2>/dev/null || true
fi

{
    echo "# Managed by proxmox-wifi dhclient hook; remove $MARKER to opt out."
    echo "# Static backup: $BACKUP"
    [[ -n "${new_domain_name:-}" ]] && echo "search $new_domain_name"
    for ns in $new_domain_name_servers; do
        echo "nameserver $ns"
    done
} >"$RESOLV.tmp" || exit 0
chmod 644 "$RESOLV.tmp"
mv "$RESOLV.tmp" "$RESOLV"
exit 0
