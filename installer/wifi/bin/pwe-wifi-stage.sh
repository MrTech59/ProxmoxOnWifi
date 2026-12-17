#!/usr/bin/env bash
# Proxmox Wi-Fi Edition installer stage CLI.
#
# Examples:
#   pwe-wifi-stage.sh detect
#   pwe-wifi-stage.sh scan --iface wlan0
#   pwe-wifi-stage.sh connect --iface wlan0 --ssid MyNetwork --psk-stdin
#   pwe-wifi-stage.sh export-config --target-root /target
#   pwe-wifi-stage.sh run

set -Eeuo pipefail
umask 077

PWE_WIFI_HOME=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../lib/pwe-wifi-backend.sh
source "$PWE_WIFI_HOME/lib/pwe-wifi-backend.sh"
# shellcheck source=../lib/pwe-wifi-persist.sh
source "$PWE_WIFI_HOME/lib/pwe-wifi-persist.sh"

usage() {
    sed -n '2,9p' "$0"
    cat <<'EOF'

Commands:
  detect                          List detected wireless interfaces.
  scan [--iface IF] [--method M]  Scan for SSIDs (auto|iw|iwlist|wpa).
  connect                         Connect using WPA2 credentials from stdin/file.
  status [--format kv|tsv]        Show the last successful connection result.
  disconnect [--iface IF]          Stop Wi-Fi and release its DHCP lease.
  export-config                   Write persistent ifupdown2 configuration.
  run                             Launch the interactive installer stage.

Connect options:
  --iface IF            Wireless interface (required unless only one exists).
  --ssid SSID           Network SSID (required).
  --psk-stdin           Read WPA2 passphrase from stdin (preferred).
  --psk-file FILE       Read WPA2 passphrase from a mode-600 file.
  --open                Permit an open network (not recommended).
  --method dhcp|static  Address configuration method (default: dhcp).
  --cidr CIDR           Static IPv4 CIDR, e.g. 192.168.1.20/24.
  --gateway IP          Static IPv4 gateway.
  --dns IP[,IP...]      Static DNS servers.
  --timeout SEC         Association/DHCP timeout (default: 20).
  --verify-mode MODE    lan or full (default: lan).
  --verify-host HOST    Hostname to resolve when verify-mode=full.

Scan options:
  --format table|tsv    Output format (default: table).

Export options:
  --target-root DIR     Target filesystem root (required unless --print).
  --print               Print generated configuration instead of writing it.
EOF
}

cmd_detect() {
    local format=table
    while (($#)); do
        case "$1" in
            --format) format=$2; shift 2 ;;
            *) wifi_die "unknown detect option '$1'"; return 2 ;;
        esac
    done
    if [[ "$format" == tsv ]]; then
        wifi_detect_interfaces
        local info
        for info in "${WIFI_IFACE_INFO[@]}"; do
            printf '%s\n' "$info"
        done
    elif [[ "$format" == table ]]; then
        wifi_print_interfaces
    else
        wifi_die "unknown detect format '$format'"
        return 2
    fi
}

cmd_scan() {
    local iface='' method=auto format=table
    while (($#)); do
        case "$1" in
            --iface) iface=$2; shift 2 ;;
            --method) method=$2; shift 2 ;;
            --format) format=$2; shift 2 ;;
            *) wifi_die "unknown scan option '$1'"; return 2 ;;
        esac
    done
    [[ -n "$iface" ]] || iface=$(wifi_choose_interface) || return $?
    wifi_scan "$iface" "$method" || return $?
    if [[ "$format" == tsv ]]; then
        cat "$WIFI_SCAN_FILE"
    elif [[ "$format" == table ]]; then
        wifi_print_scan "$WIFI_SCAN_FILE"
    else
        wifi_die "unknown scan format '$format'"
        return 2
    fi
}

read_psk() {
    local psk_file=${1:-}
    local psk=''
    if [[ "$psk_file" == '-' ]]; then
        IFS= read -r psk || true
    elif [[ -n "$psk_file" ]]; then
        [[ -r "$psk_file" ]] || {
            wifi_die "cannot read PSK file '$psk_file'"
            return 2
        }
        IFS= read -r psk <"$psk_file" || true
    else
        wifi_die "no PSK source specified"
        return 2
    fi
    printf '%s' "$psk"
}

cmd_connect() {
    local iface='' ssid='' psk_file='' open=0 method=dhcp cidr='' gateway='' dns=''
    local timeout=20 verify_mode=lan verify_host=''

    while (($#)); do
        case "$1" in
            --iface) iface=$2; shift 2 ;;
            --ssid) ssid=$2; shift 2 ;;
            --psk-stdin) psk_file='-'; shift ;;
            --psk-file) psk_file=$2; shift 2 ;;
            --open) open=1; shift ;;
            --method) method=$2; shift 2 ;;
            --cidr) cidr=$2; shift 2 ;;
            --gateway) gateway=$2; shift 2 ;;
            --dns) dns=$2; shift 2 ;;
            --timeout) timeout=$2; shift 2 ;;
            --verify-mode) verify_mode=$2; shift 2 ;;
            --verify-host) verify_host=$2; shift 2 ;;
            *) wifi_die "unknown connect option '$1'"; return 2 ;;
        esac
    done

    [[ -n "$ssid" ]] || {
        wifi_die "--ssid is required"
        return 2
    }
    [[ "$timeout" =~ ^[0-9]+$ && "$timeout" -gt 0 ]] || {
        wifi_die "--timeout must be a positive integer"
        return 2
    }
    [[ "$verify_mode" == lan || "$verify_mode" == full ]] || {
        wifi_die "--verify-mode must be lan or full"
        return 2
    }
    if [[ -n "$verify_host" ]] && ! wifi_validate_hostname "$verify_host"; then
        wifi_die "--verify-host must be a valid hostname"
        return 2
    fi
    [[ -n "$iface" ]] || iface=$(wifi_choose_interface) || return $?

    local psk=''
    if [[ "$open" != 1 ]]; then
        [[ -n "$psk_file" ]] || {
            wifi_die "--psk-stdin or --psk-file is required unless --open is used"
            return 2
        }
        psk=$(read_psk "$psk_file")
    fi

    wifi_connect "$iface" "$ssid" "$psk" "$method" "$cidr" "$gateway" "$dns" \
        "$timeout" "$verify_mode" "$verify_host" "$open"
}

cmd_status() {
    local format=kv
    while (($#)); do
        case "$1" in
            --format) format=$2; shift 2 ;;
            *) wifi_die "unknown status option '$1'"; return 2 ;;
        esac
    done
    [[ "$format" == kv || "$format" == tsv ]] || {
        wifi_die "unknown status format '$format'"
        return 2
    }

    local result
    local status='' interface='' ssid='' method='' ip='' prefix='' gateway='' dns='' verify=''
    result=$(wifi_state_dir)/result.env
    [[ -r "$result" ]] || {
        wifi_die "no Wi-Fi connection result found"
        return 1
    }
    # shellcheck disable=SC1090
    source "$result"
    [[ "${status:-}" == connected ]] || {
        wifi_die "last Wi-Fi result is not a successful connection"
        return 1
    }
    if [[ "$format" == tsv ]]; then
        printf 'status\tconnected\ninterface\t%s\nssid\t%s\nmethod\t%s\nip\t%s\nprefix\t%s\ngateway\t%s\ndns\t%s\nverify\t%s\n' \
            "$interface" "$ssid" "$method" "$ip" "$prefix" "$gateway" "$dns" "$verify"
    else
        printf 'status=connected\ninterface=%s\nssid=%s\nmethod=%s\nip=%s\nprefix=%s\ngateway=%s\ndns=%s\nverify=%s\n' \
            "$interface" "$ssid" "$method" "$ip" "$prefix" "$gateway" "$dns" "$verify"
    fi
}

cmd_disconnect() {
    local iface=''
    while (($#)); do
        case "$1" in
            --iface) iface=$2; shift 2 ;;
            *) wifi_die "unknown disconnect option '$1'"; return 2 ;;
        esac
    done
    wifi_disconnect "$iface"
}

cmd_export() {
    local target_root='' print=0
    while (($#)); do
        case "$1" in
            --target-root) target_root=$2; shift 2 ;;
            --print) print=1; shift ;;
            *) wifi_die "unknown export option '$1'"; return 2 ;;
        esac
    done
    if [[ "$print" == 1 ]]; then
        wifi_export_target_config "${target_root:-/}" 1
    else
        [[ -n "$target_root" ]] || {
            wifi_die "--target-root is required unless --print is used"
            return 2
        }
        wifi_export_target_config "$target_root" 0
    fi
}

cmd_run() {
    # shellcheck source=../lib/pwe-wifi-ui.sh
    source "$PWE_WIFI_HOME/lib/pwe-wifi-ui.sh"
    wifi_stage_run "$@"
}

main() {
    local cmd=${1:-}
    [[ -n "$cmd" ]] || {
        usage
        return 2
    }
    shift
    case "$cmd" in
        detect) cmd_detect "$@" ;;
        scan) cmd_scan "$@" ;;
        connect) cmd_connect "$@" ;;
        status) cmd_status "$@" ;;
        disconnect) cmd_disconnect "$@" ;;
        export-config) cmd_export "$@" ;;
        run) cmd_run "$@" ;;
        help|--help|-h) usage ;;
        *)
            wifi_die "unknown command '$cmd'"
            usage
            return 2
            ;;
    esac
}

main "$@"
