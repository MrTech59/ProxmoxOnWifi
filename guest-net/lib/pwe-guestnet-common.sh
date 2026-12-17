#!/usr/bin/env bash
# Shared helpers for Proxmox Wi-Fi Edition guest networking (T7).
#
# Routed/NAT design: guests attach to a dedicated Linux bridge (default
# vmbr100) that has NO physical/wireless ports. The host routes and
# masquerades their traffic out whichever interface holds the default
# route (Wi-Fi uplink, Ethernet fallback, ...). Wi-Fi client mode is
# never bridged — 802.11 client links cannot carry foreign MAC frames.
#
# This library is self-contained: it must work inside the installer
# environment (writing into --target-root) and on the installed host
# (runtime NAT activation), so it must not depend on the installer/wifi
# or host-net trees being present.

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
        [[ "$name" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || return 1
    [[ "$name" != "lo" ]]
}

gn_validate_iface() {
    local iface=$1
    [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]
}

gn_validate_ipv4() {
    local ip=$1 octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    # shellcheck disable=SC2206
    local parts=($ip)
    for octet in "${parts[@]}"; do
        ((10#$octet <= 255)) || return 1
    done
    return 0
}

gn_ipv4_to_int() {
    local ip=$1 a b c d
    gn_validate_ipv4 "$ip" || return 1
    IFS=. read -r a b c d <<<"$ip"
    printf '%s\n' "$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))"
}

gn_int_to_ipv4() {
    local n=$1
    printf '%d.%d.%d.%d\n' \
        $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) \
        $(( (n >> 8) & 255 )) $(( n & 255 ))
}

gn_cidr_mask_int() {
    local prefix=$1
    ((prefix > 0 && prefix <= 30)) || return 1
    printf '%s\n' "$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))"
}

# Validate CIDR; guest subnets must be /30 or larger (/30..0) so there is
# room for a gateway plus at least one guest address.
gn_validate_cidr() {
    local cidr=$1 ip prefix
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|30)$ ]] || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    gn_validate_ipv4 "$ip" || return 1
    ((10#$prefix >= 1 && 10#$prefix <= 30))
}

# Network address of a CIDR (for documentation/validation only).
gn_cidr_network() {
    local cidr=$1 ip prefix mask net
    gn_validate_cidr "$cidr" || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    mask=$(gn_cidr_mask_int "$prefix") || return 1
    net=$(( $(gn_ipv4_to_int "$ip") & mask ))
    gn_int_to_ipv4 "$net"
}

# Broadcast address of a CIDR.
gn_cidr_broadcast() {
    local cidr=$1 ip prefix mask net
    gn_validate_cidr "$cidr" || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    mask=$(gn_cidr_mask_int "$prefix") || return 1
    net=$(( $(gn_ipv4_to_int "$ip") & mask ))
    gn_int_to_ipv4 "$(( (net | (~mask & 0xFFFFFFFF)) & 0xFFFFFFFF ))"
}

# Compute the first usable host address of a CIDR (network+1).
gn_cidr_host_ip() {
    local cidr=$1 net
    gn_validate_cidr "$cidr" || return 1
    net=$(gn_cidr_network "$cidr") || return 1
    gn_int_to_ipv4 "$(( $(gn_ipv4_to_int "$net") + 1 ))"
}

# Host IP must be a usable address inside the CIDR (not network/broadcast).
gn_validate_host_ip() {
    local ip=$1 cidr=$2 prefix net_int host_int bcast_int mask_int
    gn_validate_ipv4 "$ip" || return 1
    gn_validate_cidr "$cidr" || return 1
    prefix=${cidr#*/}
    mask_int=$(gn_cidr_mask_int "$prefix") || return 1
    net_int=$(( $(gn_ipv4_to_int "${cidr%/*}") & mask_int ))
    bcast_int=$(( (net_int | (~mask_int & 0xFFFFFFFF)) & 0xFFFFFFFF ))
    host_int=$(gn_ipv4_to_int "$ip") || return 1
    ((host_int > net_int && host_int < bcast_int))
}

# Validate a dnsmasq DHCP range "START-END" against the guest CIDR.
# Range must be inside the usable host range, ordered, and exclude the
# bridge gateway address.
gn_validate_dhcp_range() {
    local range=$1 cidr=$2 host_ip=$3 start end prefix net_int bcast_int mask_int
    local start_int end_int host_int
    [[ "$range" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}-([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    start=${range%-*}
    end=${range#*-}
    gn_validate_ipv4 "$start" || return 1
    gn_validate_ipv4 "$end" || return 1
    gn_validate_cidr "$cidr" || return 1
    gn_validate_ipv4 "$host_ip" || return 1
    prefix=${cidr#*/}
    mask_int=$(gn_cidr_mask_int "$prefix") || return 1
    net_int=$(( $(gn_ipv4_to_int "${cidr%/*}") & mask_int ))
    bcast_int=$(( (net_int | (~mask_int & 0xFFFFFFFF)) & 0xFFFFFFFF ))
    start_int=$(gn_ipv4_to_int "$start") || return 1
    end_int=$(gn_ipv4_to_int "$end") || return 1
    host_int=$(gn_ipv4_to_int "$host_ip") || return 1
    ((start_int <= end_int)) || return 1
    ((start_int > net_int && end_int < bcast_int)) || return 1
    ((host_int < start_int || host_int > end_int)) || return 1
}

# Compute a deterministic default DHCP range inside CIDR that excludes the
# network, broadcast and gateway addresses. For the default /24 this yields
# 10.10.10.100-10.10.10.200.
gn_default_dhcp_range() {
    local cidr=$1 host_ip=$2 prefix net_int bcast_int host_int mask_int
    local start end last_usable
    gn_validate_cidr "$cidr" || return 1
    gn_validate_ipv4 "$host_ip" || return 1
    prefix=${cidr#*/}
    mask_int=$(gn_cidr_mask_int "$prefix") || return 1
    net_int=$(( $(gn_ipv4_to_int "${cidr%/*}") & mask_int ))
    bcast_int=$(( (net_int | (~mask_int & 0xFFFFFFFF)) & 0xFFFFFFFF ))
    host_int=$(gn_ipv4_to_int "$host_ip") || return 1
    last_usable=$((bcast_int - 1))
    ((host_int > net_int && host_int < bcast_int)) || return 1

    start=$((net_int + 100))
    if ((start > last_usable)); then
        start=$((net_int + 2))
    fi
    end=$((start + 100))
    if ((end > last_usable)); then
        end=$last_usable
    fi
    if ((start <= host_int && host_int <= end)); then
        start=$((host_int + 1))
        end=$((start + 100))
        if ((end > last_usable)); then
            end=$last_usable
        fi
        if ((start > last_usable)); then
            start=$((net_int + 2))
            end=$((host_int - 1))
        fi
    fi
    ((start <= end)) || return 1
    printf '%s-%s\n' "$(gn_int_to_ipv4 "$start")" "$(gn_int_to_ipv4 "$end")"
}

# Refuse private-use mistakes that would collide with common uplinks/LANs.
# Not exhaustive — documentation lists how to override.
gn_warn_if_suspicious_cidr() {
    local cidr=$1 net
    net=$(gn_cidr_network "$cidr") || return 0
    case "$net" in
        192.168.1.*|192.168.0.*|10.0.*|172.16.*|172.17.*|172.18.*)
            gn_warn "guest CIDR $cidr overlaps a very common LAN/uplink range;"
            gn_warn "guest traffic may collide with the host's own subnet."
            gn_warn "Choose a different --cidr if the host uplink uses $net/24."
            ;;
    esac
}

# First nameserver from a resolv.conf-style file.
gn_first_dns() {
    local file=$1
    [[ -r "$file" ]] || return 1
    awk '/^[[:space:]]*nameserver[[:space:]]/ { print $2; exit }' "$file"
}

# First Wi-Fi DNS entry from /etc/pve-wifi/host.env (non-secret, written by
# T6 host-net apply) or the host gateway as a last resort. Used only as a
# fallback when the target's /etc/resolv.conf has no nameserver.
gn_hostenv_dns() {
    local file=$1 vals dns gateway
    [[ -r "$file" ]] || return 1
    vals=$(
        # shellcheck disable=SC1090
        ( set +u; . "$file" 2>/dev/null || exit 0
          printf '%s\t%s\n' "${PWE_WIFI_DNS:-}" "${PWE_WIFI_GATEWAY:-}" )
    ) 2>/dev/null || return 1
    local -a dns_parts=()
    IFS=$'\t' read -r dns gateway <<<"$vals" || true
    dns=${dns//,/ }
    read -r -a dns_parts <<<"$dns"
    if [[ -n "${dns_parts[0]:-}" ]] && gn_validate_ipv4 "${dns_parts[0]}"; then
        printf '%s\n' "${dns_parts[0]}"
        return 0
    fi
    if [[ -n "${gateway:-}" ]] && gn_validate_ipv4 "$gateway"; then
        printf '%s\n' "$gateway"
        return 0
    fi
    return 1
}

# Resolve the DNS address handed to guests: target resolv.conf first (the
# host's actual resolver), then host.env Wi-Fi DNS, then the Wi-Fi gateway.
gn_target_dns() {
    local root=$1 dns=''
    dns=$(gn_first_dns "$root/etc/resolv.conf" 2>/dev/null || true)
    if [[ -z "$dns" ]]; then
        dns=$(gn_hostenv_dns "$root$PWE_GN_PVE_WIFI_DIR/host.env" 2>/dev/null || true)
    fi
    [[ -n "$dns" ]] || return 1
    printf '%s\n' "$dns"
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

# Write /etc/pve-wifi/guest.env — deterministic, non-secret metadata
# describing the guest bridge/NAT design. Consumed by pwe-guestnat-apply at
# boot and by admins.
gn_write_guestenv() {
    local root=$1 bridge=$2 cidr=$3 host_ip=$4 prefix=$5 \
        dhcp=$6 dhcp_range=$7 dns=$8 uplink=$9 lease=${10}
    local dir file
    dir="$root$PWE_GN_PVE_WIFI_DIR"
    file="$dir/guest.env"
    mkdir -p "$dir" || return 1
    umask 022
    {
        printf '# Proxmox Wi-Fi Edition guest networking metadata (non-secret).\n'
        printf '# Generated by pwe-guest-net-apply; safe to read, do not add secrets.\n'
        printf 'PWE_GUEST_SCHEMA=1\n'
        printf 'PWE_GUEST_BRIDGE=%s\n' "$bridge"
        printf 'PWE_GUEST_CIDR=%s\n' "$cidr"
        printf 'PWE_GUEST_HOST_IP=%s\n' "$host_ip"
        printf 'PWE_GUEST_PREFIX=%s\n' "$prefix"
        printf 'PWE_GUEST_DHCP=%s\n' "$dhcp"
        printf 'PWE_GUEST_DHCP_RANGE=%s\n' "$dhcp_range"
        printf 'PWE_GUEST_DHCP_LEASE=%s\n' "$lease"
        printf 'PWE_GUEST_DNS=%s\n' "$dns"
        printf 'PWE_GUEST_UPLINK=%s\n' "$uplink"
        printf 'PWE_GUEST_NFT_TABLE=%s\n' "$PWE_GN_NFT_TABLE"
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
