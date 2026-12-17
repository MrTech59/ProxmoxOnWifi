#!/usr/bin/env bash
# Persistent target-system configuration helpers for Proxmox Wi-Fi Edition.

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=./pwe-wifi-common.sh
source "$SCRIPT_DIR/pwe-wifi-common.sh"

: "${WIFI_WPA_PASSPHRASE:=wpa_passphrase}"

wifi_escape_ifupdown_value() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

wifi_psk_hash() {
    local ssid=$1 psk=$2
    [[ -n "$psk" ]] || return 1
    if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        printf '%s\n' "$psk"
        return 0
    fi
    wifi_have "$WIFI_WPA_PASSPHRASE" || return 1
    printf '%s\n' "$psk" | "$WIFI_WPA_PASSPHRASE" "$ssid" 2>/dev/null |
        sed -n 's/^[[:space:]]*psk=\([^[:space:]]*\).*/\1/p' |
        head -n 1
}

wifi_load_result() {
    local result
    result=$(wifi_state_dir)/result.env
    [[ -r "$result" ]] || {
        wifi_die "no successful Wi-Fi result found; run connect first"
        return 1
    }
    # shellcheck disable=SC1090
    source "$result"
    [[ "${status:-}" == connected ]] || {
        wifi_die "last Wi-Fi result is not a successful connection"
        return 1
    }
    [[ -n "${interface:-}" && -n "${ssid:-}" && -n "${method:-}" ]] || {
        wifi_die "Wi-Fi result file is incomplete"
        return 1
    }
}

wifi_render_interfaces_config() {
    local iface=$1 ssid=$2 method=$3 ipaddr=$4 prefix=$5 gateway=$6 dns=$7 psk_hash=$8
    local template addr_lines psk_lines key_lines
    template="$SCRIPT_DIR/../templates/interfaces-wifi.tpl"
    [[ -r "$template" ]] || template="$SCRIPT_DIR/templates/interfaces-wifi.tpl"

    addr_lines=''
    if [[ "$method" == static ]]; then
        addr_lines="    address ${ipaddr}/${prefix}"$'\n'
        [[ -n "$gateway" ]] && addr_lines+="    gateway ${gateway}"$'\n'
        [[ -n "$dns" ]] && addr_lines+="    dns-nameservers ${dns//,/ }"$'\n'
    fi

    if [[ -n "$psk_hash" ]]; then
        key_lines="    wpa-key-mgmt WPA-PSK"$'\n'"    wpa-proto RSN"$'\n'"    wpa-pairwise CCMP"$'\n'"    wpa-group CCMP"$'\n'"    wpa-scan-ssid 1"$'\n'
        psk_lines="    wpa-psk \"$(wifi_escape_ifupdown_value "$psk_hash")\""$'\n'
    else
        key_lines="    wpa-key-mgmt NONE"$'\n'"    wpa-scan-ssid 1"$'\n'
        psk_lines=''
    fi

    PWE_IFACE=$iface \
    PWE_SSID=$(wifi_escape_ifupdown_value "$ssid") \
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

wifi_export_target_config() {
    local target_root=$1 print_only=${2:-0}
    [[ -n "$target_root" ]] || {
        wifi_die "target root directory is required"
        return 2
    }

    local status='' interface='' ssid='' method='' ip='' prefix='' gateway='' dns=''
    wifi_load_result || return $?

    local psk='' psk_hash=''
    if [[ -r "$(wifi_state_dir)/psk" ]]; then
        psk=$(cat "$(wifi_state_dir)/psk")
        psk_hash=$(wifi_psk_hash "$ssid" "$psk") || psk_hash=''
        if [[ -z "$psk_hash" ]]; then
            wifi_warn "wpa_passphrase unavailable; writing plaintext PSK with mode 600"
            psk_hash=$psk
        fi
    fi

    local rendered
    rendered=$(wifi_render_interfaces_config \
        "$interface" "$ssid" "$method" "$ip" "$prefix" "$gateway" "$dns" "$psk_hash") || return $?

    if [[ "$print_only" == 1 ]]; then
        printf '%s' "$rendered"
        return 0
    fi

    local outdir outfile
    outdir="$target_root/etc/network/interfaces.d"
    outfile="$outdir/zz-proxmox-wifi"
    mkdir -p "$outdir" || return 1
    umask 077
    printf '%s' "$rendered" >"$outfile" || return 1
    chmod 600 "$outfile"
    wifi_log "wrote persistent Wi-Fi configuration to $outfile"
}
