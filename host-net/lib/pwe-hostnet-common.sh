#!/usr/bin/env bash
# Shared helpers for Proxmox Wi-Fi Edition host-side persistent
# wireless configuration (installed-system side, Milestone 5).
#
# This library is self-contained: it must work both inside the installer
# environment (writing into /target) and on the installed host (repair,
# first-boot verification), so it must not depend on the installer/wifi
# tree being present.

: "${PWE_HN_IP:=ip}"
: "${PWE_HN_WPA_PASSPHRASE:=wpa_passphrase}"
: "${PWE_HN_PING:=ping}"
: "${PWE_HN_TIMEOUT:=timeout}"
: "${PWE_HN_SLEEP:=sleep}"
: "${PWE_HN_SYS_CLASS_NET:=/sys/class/net}"
: "${PWE_HN_STATE_DIR:=/run/proxmox-wifi}"
: "${PWE_HN_TARGET_ROOT:=/target}"
: "${PWE_HN_ETC:=/etc}"
: "${PWE_HN_HOSTENV:=/etc/pve-wifi/host.env}"
: "${PWE_HN_CANON_PREFIX:=wlan}"
: "${PWE_HN_LIB:=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"

hn_log() {
    printf '[proxmox-wifi-host] %s\n' "$*" >&2
}

hn_warn() {
    printf '[proxmox-wifi-host] warning: %s\n' "$*" >&2
}

hn_die() {
    printf '[proxmox-wifi-host] error: %s\n' "$*" >&2
    return 1
}

hn_have() {
    command -v "$1" >/dev/null 2>&1
}

hn_state_dir() {
    printf '%s\n' "$PWE_HN_STATE_DIR"
}

hn_target_root() {
    printf '%s\n' "$PWE_HN_TARGET_ROOT"
}

hn_hostenv_path() {
    printf '%s\n' "$PWE_HN_HOSTENV"
}

# --- input validation (mirrors installer/wifi rules) -----------------------

hn_validate_iface() {
    local iface=$1
    [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]
}

hn_validate_ssid() {
    local ssid=$1
    [[ -n "$ssid" && ${#ssid} -le 32 ]] || return 1
    [[ "$ssid" != *[[:cntrl:]]* ]]
}

hn_validate_psk() {
    local psk=$1 len=${#1}
    [[ -n "$psk" ]] || return 1
    if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        return 0
    fi
    ((len >= 8 && len <= 63)) || return 1
    [[ "$psk" != *[[:cntrl:]]* ]]
}

hn_validate_ipv4() {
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

hn_validate_cidr() {
    local cidr=$1 ip prefix
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    hn_validate_ipv4 "$ip" || return 1
    ((prefix > 0 && prefix < 32))
}

hn_validate_dns_list() {
    local dns=$1 item
    [[ -z "$dns" ]] && return 0
    local IFS=','
    # shellcheck disable=SC2206
    local items=($dns)
    for item in "${items[@]}"; do
        item=${item// /}
        [[ -n "$item" ]] || continue
        hn_validate_ipv4 "$item" || return 1
    done
    return 0
}

# --- escaping ---------------------------------------------------------------

hn_escape_ifupdown() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

# --- result.env -------------------------------------------------------------

hn_load_result() {
    local result
    result=$(hn_state_dir)/result.env
    [[ -r "$result" ]] || {
        hn_die "no Wi-Fi result found at $result; run the installer Wi-Fi stage first"
        return 1
    }
    # shellcheck disable=SC1090
    source "$result"
    [[ "${status:-}" == connected ]] || {
        hn_die "last Wi-Fi result is not a successful connection"
        return 1
    }
    hn_validate_iface "${interface:-}" || {
        hn_die "result.env contains an invalid interface name"
        return 1
    }
    hn_validate_ssid "${ssid:-}" || {
        hn_die "result.env contains an invalid SSID"
        return 1
    }
    [[ "${method:-}" == dhcp || "${method:-}" == static ]] || {
        hn_die "result.env contains an invalid IP method '${method:-}'"
        return 1
    }
    if [[ "${method:-}" == static ]]; then
        hn_validate_cidr "${ip:-}/${prefix:-24}" || {
            hn_die "result.env contains an invalid static address"
            return 1
        }
        [[ -z "${gateway:-}" || "$gateway" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || {
            hn_die "result.env contains an invalid gateway"
            return 1
        }
        hn_validate_dns_list "${dns:-}" || {
            hn_die "result.env contains invalid DNS servers"
            return 1
        }
    fi
}

hn_result_mac() {
    # Prefer sysfs; fall back to parsing a wl-style wlx<mac> name.
    local iface=$1 mac=''
    if [[ -r "$PWE_HN_SYS_CLASS_NET/$iface/address" ]]; then
        mac=$(tr -d '[:space:]' <"$PWE_HN_SYS_CLASS_NET/$iface/address")
    fi
    if [[ ! "$mac" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; then
        if [[ "$iface" =~ ^wlx([0-9A-Fa-f]{12})$ ]]; then
            mac=$(echo "${BASH_REMATCH[1]}" | sed 's/\(..\)/\1:/g; s/:$//')
        else
            return 1
        fi
    fi
    printf '%s\n' "${mac,,}"
}

hn_psk_hash() {
    local ssid=$1 psk=$2
    [[ -n "$psk" ]] || return 1
    if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        printf '%s\n' "$psk"
        return 0
    fi
    hn_have "$PWE_HN_WPA_PASSPHRASE" || return 1
    printf '%s\n' "$psk" | "$PWE_HN_WPA_PASSPHRASE" "$ssid" 2>/dev/null |
        sed -n 's/^[[:space:]]*psk=\([^[:space:]]*\).*/\1/p' |
        head -n 1
}

# Pick a stable canonical interface name (wlan0, wlan1, ...) that is not
# already used by another stanza in the target interfaces file. Stanzas that
# belong to $exclude_dev (the kernel name being replaced) do not count.
hn_choose_canon_name() {
    local target_root=$1 exclude_dev=${2:-} ifaces_file n name
    ifaces_file="$target_root/etc/network/interfaces"
    n=0
    while ((n < 16)); do
        name="${PWE_HN_CANON_PREFIX}${n}"
        local clash=0
        if [[ -f "$ifaces_file" ]]; then
            while IFS= read -r line; do
                # fields: "auto <dev>" or "iface <dev> <method>"
                local dev
                dev=$(printf '%s\n' "$line" | awk '{print $2}')
                [[ "$dev" == "$exclude_dev" ]] && continue
                clash=1
                break
            done < <(grep -E "^(auto|iface|mapping)[[:space:]]+${name}([[:space:]]|$)" "$ifaces_file" || true)
        fi
        if ((clash == 0)) && ! grep -Rqs "^Name=${name}$" "$target_root/etc/systemd/network/" 2>/dev/null; then
            printf '%s\n' "$name"
            return 0
        fi
        ((n++))
    done
    hn_die "could not find a free canonical wireless interface name"
    return 1
}

# Render the interfaces.d drop-in for a non-management wireless interface.
hn_render_dropin() {
    local iface=$1 ssid=$2 method=$3 ipaddr=$4 prefix=$5 gateway=$6 dns=$7 psk_hash=$8 open=${9:-0}
    local template addr_lines key_lines psk_lines
    template="$PWE_HN_LIB/templates/interfaces-wifi.tpl"
    [[ -r "$template" ]] || {
        hn_die "template not found: $template"
        return 1
    }

    addr_lines=''
    if [[ "$method" == static ]]; then
        addr_lines="    address ${ipaddr}/${prefix}"$'\n'
        [[ -n "$gateway" ]] && addr_lines+="    gateway ${gateway}"$'\n'
    fi

    if [[ "$open" == 1 ]]; then
        key_lines="    wpa-key-mgmt NONE"$'\n'
        psk_lines=''
    elif [[ -n "$psk_hash" ]]; then
        key_lines="    wpa-key-mgmt WPA-PSK"$'\n'"    wpa-proto RSN"$'\n'"    wpa-pairwise CCMP"$'\n'"    wpa-group CCMP"$'\n'"    wpa-scan-ssid 1"$'\n'
        psk_lines="    wpa-psk \"$(hn_escape_ifupdown "$psk_hash")\""$'\n'
    else
        hn_die "secured network requires a PSK hash or passphrase"
        return 1
    fi

    PWE_IFACE=$iface \
    PWE_SSID=$(hn_escape_ifupdown "$ssid") \
    PWE_METHOD=$method \
    PWE_ADDR_LINES="$addr_lines" \
    PWE_KEY_LINES="$key_lines" \
    PWE_PSK_LINES="$psk_lines" \
        perl -0777 -pe '
            s/__IFACE__/$ENV{PWE_IFACE}/g;
            s/__SSID__/$ENV{PWE_SSID}/g;
            s/__METHOD__/$ENV{PWE_METHOD}/g;
            s/__ADDR_LINES__/$ENV{PWE_ADDR_LINES}/g;
            s/__KEY_LINES__/$ENV{PWE_KEY_LINES}/g;
            s/__PSK_LINES__/$ENV{PWE_PSK_LINES}/g;
        ' "$template"
}

# Write /etc/pve-wifi/host.env — non-secret metadata consumed by the
# first-boot verifier, the repair tool, and the guest-networking (T6) NAT
# setup to learn the uplink interface and addressing.
hn_write_hostenv() {
    local root=$1 role=$2 iface=$3 kernel=$4 mac=$5 \
        ssid=$6 method=$7 ipaddr=$8 prefix=$9 gateway=${10} dns=${11} open=${12}
    local dir file
    dir="$root/etc/pve-wifi"
    file="$dir/host.env"
    mkdir -p "$dir" || return 1
    umask 022
    {
        printf '# Proxmox Wi-Fi Edition host wireless metadata (non-secret).\n'
        printf '# Generated by pwe-host-net-apply; safe to read, do not add secrets.\n'
        printf 'PWE_WIFI_ROLE=%q\n' "$role"
        printf 'PWE_WIFI_IFACE=%q\n' "$iface"
        printf 'PWE_WIFI_KERNEL_NAME=%q\n' "$kernel"
        printf 'PWE_WIFI_MAC=%q\n' "$mac"
        printf 'PWE_WIFI_SSID=%q\n' "$ssid"
        printf 'PWE_WIFI_METHOD=%q\n' "$method"
        printf 'PWE_WIFI_IP=%q\n' "$ipaddr"
        printf 'PWE_WIFI_PREFIX=%q\n' "$prefix"
        printf 'PWE_WIFI_GATEWAY=%q\n' "$gateway"
        printf 'PWE_WIFI_DNS=%q\n' "$dns"
        printf 'PWE_WIFI_OPEN=%q\n' "$open"
        printf 'PWE_WIFI_CONFIGURED=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
    } >"$file" || return 1
    chmod 644 "$file"
}
