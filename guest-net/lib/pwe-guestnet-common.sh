#!/usr/bin/env bash
# Shared helpers for Proxmox Wi-Fi Edition guest networking (T6).
#
# Routed/NAT design: guests attach to a dedicated Linux bridge (default
# vmbr100) that has NO physical/wireless ports. The host routes and
# masquerades their traffic out whichever interface holds the default
# route (Wi-Fi uplink, Ethernet fallback, ...). Wi-Fi client mode is
# never bridged — 802.11 client links cannot carry foreign MAC frames.
#
# This library is self-contained: it must work inside the installer
# environment (writing into /target) and on the installed host (runtime
# NAT activation), so it must not depend on the installer/wifi or
# host-net trees being present.

: "${PWE_GN_IP:=ip}"
: "${PWE_GN_NFT:=nft}"
: "${PWE_GN_IPTABLES:=iptables}"
: "${PWE_GN_SYSCTL:=sysctl}"
: "${PWE_GN_SYS_CLASS_NET:=/sys/class/net}"
: "${PWE_GN_ETC:=/etc}"
: "${PWE_GN_PVE_WIFI_DIR:=/etc/pve-wifi}"
: "${PWE_GN_GUESTENV:=/etc/pve-wifi/guest.env}"
: "${PWE_GN_TARGET_ROOT:=/target}"
: "${PWE_GN_LIB:=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
: "${PWE_GN_DEFAULT_BRIDGE:=vmbr100}"
: "${PWE_GN_DEFAULT_CIDR:=10.10.10.0/24}"
: "${PWE_GN_NFT_TABLE:=pve-wifi-nat}"

# Log tags are distinct from host-net so journal output stays attributable.
gn_log() {
    printf '[proxmox-wifi-guests] %s\n' "$*" >&2
}

gn_warn() {
    printf '[proxmox-wifi-guests] warning: %s\n' "$*" >&2
}

gn_die() {
    printf '[proxmox-wifi-guests] error: %s\n' "$*" >&2
    return 1
}

gn_have() {
    command -v "$1" >/dev/null 2>&1
}

# --- input validation -------------------------------------------------------

gn_validate_bridge() {
    local name=$1
    # Linux bridge names follow ifname rules; keep it conservative.
    [[ "$name" =~ ^(vmbr|vlan|br|fwbr)[A-Za-z0-9_.:-]{0,11}$ ]] ||
        [[ "$name" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]
}

gn_validate_cidr() {
    local cidr=$1 ip prefix
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    gn_validate_ipv4 "$ip" || return 1
    ((prefix > 0 && prefix < 32))
}

gn_validate_ipv4() {
    local ip=$1 octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    # shellcheck disable=SC2206
    local parts=($ip)
    for octet in "${parts[@]}"; do
        ((octet <= 255)) || return 1
    done
    return 0
}

gn_validate_iface() {
    local iface=$1
    [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]
}

# Compute the first usable host address of a CIDR (network+1).
gn_cidr_host_ip() {
    local cidr=$1 ip prefix mask net host
    gn_validate_cidr "$cidr" || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    IFS=. read -r a b c d <<<"$ip"
    # shellcheck disable=SC2034
    local ipint=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    if ((prefix == 32)); then
        printf '%d.%d.%d.%d\n' "$a" "$b" "$c" "$d"
        return 0
    fi
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    net=$(( ipint & mask ))
    host=$(( net + 1 ))
    printf '%d.%d.%d.%d\n' \
        $(( (host >> 24) & 255 )) $(( (host >> 16) & 255 )) \
        $(( (host >> 8) & 255 )) $(( host & 255 ))
}

# Extract network address of a CIDR (for documentation/validation only).
gn_cidr_network() {
    local cidr=$1 ip prefix mask net
    gn_validate_cidr "$cidr" || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    IFS=. read -r a b c d <<<"$ip"
    local ipint=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    net=$(( ipint & mask ))
    printf '%d.%d.%d.%d\n' \
        $(( (net >> 24) & 255 )) $(( (net >> 16) & 255 )) \
        $(( (net >> 8) & 255 )) $(( net & 255 ))
}

# Refuse private-use mistakes that would collide with the host uplink or
# common LANs. Not exhaustive — documentation lists how to override.
gn_warn_if_suspicious_cidr() {
    local cidr=$1 net
    net=$(gn_cidr_network "$cidr") || return 0
    case "$net" in
        192.168.1.*|192.168.0.*|10.0.*|172.16.*|172.17.*|172.18.*)
            gn_warn "guest CIDR $cidr overlaps a very common LAN/uplink range;"
            gn_warn "guest traffic may collide with the host's own subnet."
            gn_warn "Choose a different --cidr if the host uplink uses $net.0/24."
            ;;
    esac
}

# First nameserver from a resolv.conf-style file (for DHCP DNS option).
gn_first_dns() {
    local file=$1
    [[ -r "$file" ]] || return 1
    awk '/^[[:space:]]*nameserver[[:space:]]/ { print $2; exit }' "$file"
}

# --- guest.env ---------------------------------------------------------------

gn_guestenv_path() {
    printf '%s\n' "$PWE_GN_GUESTENV"
}

# Load guest.env if present; returns 1 when absent or unreadable.
gn_load_guestenv() {
    local file
    file=$(gn_guestenv_path)
    [[ -r "$file" ]] || return 1
    # shellcheck disable=SC1090
    . "$file"
    return 0
}

# Write /etc/pve-wifi/guest.env — non-secret metadata describing the guest
# bridge/NAT design. Consumed by pwe-guestnat-apply at boot and by admins.
gn_write_guestenv() {
    local root=$1 bridge=$2 cidr=$3 host_ip=$4 prefix=$5 \
        dhcp=$6 dhcp_range=$7 dns=$8 uplink=$9
    local dir file
    dir="$root$PWE_GN_PVE_WIFI_DIR"
    file="$dir/guest.env"
    mkdir -p "$dir" || return 1
    umask 022
    {
        printf '# Proxmox Wi-Fi Edition guest networking metadata (non-secret).\n'
        printf '# Generated by pwe-guest-net-apply; safe to read, do not add secrets.\n'
        printf 'PWE_GUEST_BRIDGE=%q\n' "$bridge"
        printf 'PWE_GUEST_CIDR=%q\n' "$cidr"
        printf 'PWE_GUEST_HOST_IP=%q\n' "$host_ip"
        printf 'PWE_GUEST_PREFIX=%q\n' "$prefix"
        printf 'PWE_GUEST_DHCP=%q\n' "$dhcp"
        printf 'PWE_GUEST_DHCP_RANGE=%q\n' "$dhcp_range"
        printf 'PWE_GUEST_DNS=%q\n' "$dns"
        printf 'PWE_GUEST_UPLINK=%q\n' "$uplink"
        printf 'PWE_GUEST_NFT_TABLE=%q\n' "$PWE_GN_NFT_TABLE"
        printf 'PWE_GUEST_CONFIGURED=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
    } >"$file" || return 1
    chmod 644 "$file"
}

# Render a template file with __PLACEHOLDER__ substitution via env vars.
# Usage: gn_render template_file  (placeholders: __NAME__ for $PWE_TPL_NAME)
gn_render() {
    local template=$1
    [[ -r "$template" ]] || {
        gn_die "template not found: $template"
        return 1
    }
    perl -0777 -pe '
        while (my ($k, $v) = each %ENV) {
            next unless $k =~ /^PWE_TPL_/;
            (my $name = $k) =~ s/^PWE_TPL_//;
            my $q = quotemeta("__${name}__");
            s/$q/$v/g;
        }
    ' "$template"
}
