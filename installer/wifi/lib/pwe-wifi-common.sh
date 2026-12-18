#!/usr/bin/env bash
# Shared helpers for the Proxmox Wi-Fi Edition installer stage.

: "${WIFI_IP:=ip}"
: "${WIFI_IW:=iw}"
: "${WIFI_IWLIST:=iwlist}"
: "${WIFI_WPA_SUPPLICANT:=wpa_supplicant}"
: "${WIFI_WPA_CLI:=wpa_cli}"
: "${WIFI_WPA_PASSPHRASE:=wpa_passphrase}"
: "${WIFI_DHCLIENT:=dhclient}"
: "${WIFI_PING:=ping}"
: "${WIFI_RF_KILL:=rfkill}"
: "${WIFI_GETENT:=getent}"
: "${WIFI_TIMEOUT:=timeout}"
: "${WIFI_SLEEP:=sleep}"

wifi_log() {
    printf '[proxmox-wifi] %s\n' "$*" >&2
}

wifi_warn() {
    printf '[proxmox-wifi] warning: %s\n' "$*" >&2
}

# Print an error. Callers return the documented command exit code explicitly;
# returning 0 here keeps `set -e` from aborting before that explicit return.
wifi_die() {
    printf '[proxmox-wifi] error: %s\n' "$*" >&2
    return 0
}

wifi_have() {
    command -v "$1" >/dev/null 2>&1
}

wifi_state_dir() {
    printf '%s\n' "${PWE_WIFI_STATE_DIR:-/run/proxmox-wifi}"
}

wifi_init_state() {
    local dir
    dir=$(wifi_state_dir)
    mkdir -p "$dir"
    chmod 700 "$dir" 2>/dev/null || true
}

wifi_sys_class_net() {
    printf '%s\n' "${PWE_WIFI_SYS_CLASS_NET:-/sys/class/net}"
}

wifi_escape_conf_value() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

wifi_sanitize_display() {
    printf '%s' "$1" | tr '\000-\037\177' ' ' | tr -s ' ' | cut -c1-120
}

wifi_validate_iface() {
    local iface=$1
    [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || return 1
    wifi_have "$WIFI_IP" || return 0
    "$WIFI_IP" link show dev "$iface" >/dev/null 2>&1
}

wifi_validate_ssid() {
    local ssid=$1
    [[ -n "$ssid" && ${#ssid} -le 32 ]] || return 1
    [[ "$ssid" != *[[:cntrl:]]* ]]
}

wifi_validate_psk() {
    local psk=$1 len=${#1}
    [[ -n "$psk" ]] || return 1
    if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        return 0
    fi
    ((len >= 8 && len <= 63)) || return 1
    [[ "$psk" != *[[:cntrl:]]* ]]
}

wifi_validate_ipv4() {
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

wifi_ipv4_to_int() {
    local ip=$1 a b c d
    IFS=. read -r a b c d <<<"$ip"
    printf '%u\n' $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

wifi_validate_cidr() {
    local cidr=$1 ip prefix
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
    ip=${cidr%/*}
    prefix=${cidr#*/}
    wifi_validate_ipv4 "$ip" || return 1
    ((prefix > 0 && prefix < 32)) || return 1

    local ip_int block_size network_int broadcast_int
    ip_int=$(wifi_ipv4_to_int "$ip")
    block_size=$((1 << (32 - prefix)))
    network_int=$((ip_int - (ip_int % block_size)))
    broadcast_int=$((network_int + block_size - 1))
    ((ip_int != network_int && ip_int != broadcast_int))
}

wifi_validate_hostname() {
    local host=$1
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

wifi_validate_dns_list() {
    local dns=$1 item
    [[ -z "$dns" ]] && return 0
    local IFS=','
    # shellcheck disable=SC2206
    local items=($dns)
    for item in "${items[@]}"; do
        item=${item// /}
        [[ -n "$item" ]] || continue
        wifi_validate_ipv4 "$item" || return 1
    done
    return 0
}

wifi_detect_interfaces() {
    WIFI_IFACES=()
    WIFI_IFACE_INFO=()

    local base name path driver mac state wireless iw_name iw_names
    base=$(wifi_sys_class_net)
    local -A iw_seen=()

    if wifi_have "$WIFI_IW"; then
        # The live initramfs mounts devtmpfs over /dev, so /dev/fd is absent
        # and bash process substitution fails there. Capture the output first
        # and feed it with a here-string instead.
        iw_names=$("$WIFI_IW" dev 2>/dev/null | awk '$1 == "Interface" { print $2 }' || true)
        while IFS= read -r iw_name; do
            [[ -n "$iw_name" ]] || continue
            iw_seen[$iw_name]=1
        done <<<"$iw_names"
    fi

    for path in "$base"/*; do
        [[ -d "$path" ]] || continue
        name=$(basename "$path")
        [[ "$name" == lo ]] && continue

        wireless=0
        [[ -d "$path/wireless" || -e "$path/phy80211" || -n "${iw_seen[$name]:-}" ]] && wireless=1
        ((wireless)) || continue

        driver=unknown
        if [[ -L "$path/device/driver" ]]; then
            driver=$(basename "$(readlink -f "$path/device/driver")")
        elif [[ -r "$path/device/uevent" ]]; then
            driver=$(awk -F= '$1 == "DRIVER" { print $2; exit }' "$path/device/uevent")
            driver=${driver:-unknown}
        fi

        mac=$(cat "$path/address" 2>/dev/null || true)
        state=$(cat "$path/operstate" 2>/dev/null || true)
        state=${state:-unknown}

        WIFI_IFACES+=("$name")
        WIFI_IFACE_INFO+=("$name"$'\t'"$driver"$'\t'"${mac:-unknown}"$'\t'"$state")
    done
}

wifi_choose_interface() {
    local requested=${1:-}
    wifi_detect_interfaces
    if (( ${#WIFI_IFACES[@]} == 0 )); then
        wifi_die "no wireless interfaces detected"
        return 10
    fi
    if [[ -n "$requested" ]]; then
        local iface
        for iface in "${WIFI_IFACES[@]}"; do
            if [[ "$iface" == "$requested" ]]; then
                printf '%s\n' "$iface"
                return 0
            fi
        done
        wifi_die "requested interface '$requested' is not a detected wireless interface"
        return 11
    fi
    if (( ${#WIFI_IFACES[@]} == 1 )); then
        printf '%s\n' "${WIFI_IFACES[0]}"
        return 0
    fi
    wifi_die "multiple wireless interfaces detected (${WIFI_IFACES[*]}); specify --iface"
    return 2
}

wifi_print_interfaces() {
    wifi_detect_interfaces
    if (( ${#WIFI_IFACES[@]} == 0 )); then
        printf 'No wireless interfaces detected.\n'
        return 1
    fi
    printf '%-12s %-24s %-18s %s\n' INTERFACE DRIVER MAC STATE
    local info name driver mac state
    for info in "${WIFI_IFACE_INFO[@]}"; do
        IFS=$'\t' read -r name driver mac state <<<"$info"
        printf '%-12s %-24s %-18s %s\n' "$name" "$driver" "$mac" "$state"
    done
}

wifi_unblock_radio() {
    local rfkill_bin=${WIFI_RF_KILL:-rfkill}
    if [ -x "$rfkill_bin" ] || wifi_have "$rfkill_bin"; then
        "$rfkill_bin" unblock wifi >/dev/null 2>&1 || "$rfkill_bin" unblock all >/dev/null 2>&1 || true
    fi
}

wifi_set_iface_up() {
    local iface=$1
    "$WIFI_IP" link set dev "$iface" up >/dev/null 2>&1 || {
        wifi_die "failed to bring up $iface"
        return 10
    }
}

wifi_first_ipv4() {
    local iface=$1
    "$WIFI_IP" -4 -o addr show dev "$iface" 2>/dev/null |
        awk '$3 == "inet" { print $4; exit }' | cut -d/ -f1
}

wifi_gateway_for_iface() {
    local iface=$1
    "$WIFI_IP" -4 route show default dev "$iface" 2>/dev/null |
        awk '{ for (i=1;i<=NF;i++) if ($i == "via") { print $(i+1); exit } }'
}
