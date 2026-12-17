#!/usr/bin/env bash
# Interactive UI adapter for the Proxmox Wi-Fi Edition installer stage.
# Uses whiptail/dialog when available and falls back to plain terminal prompts.
# The graphical installer uses Proxmox/Install/WiFi.pm instead; this adapter is
# for console/whiptail usage and component tests of the interactive flow.

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=./pwe-wifi-backend.sh
source "$SCRIPT_DIR/pwe-wifi-backend.sh"

WIFI_UI_USE_WHIPTAIL=0
wifi_ui_init() {
    if wifi_have whiptail && [[ -t 0 && -t 1 ]]; then
        WIFI_UI_USE_WHIPTAIL=1
    fi
}

wifi_ui_menu() {
    local title=$1 prompt=$2; shift 2
    if ((WIFI_UI_USE_WHIPTAIL)); then
        whiptail --title "$title" --menu "$prompt" 20 78 14 "$@" 3>&1 1>&2 2>&3
    else
        printf '\n%s\n%s\n' "$title" "$prompt" >&2
        while (($#)); do
            printf '  %s) %s\n' "$1" "$2" >&2
            shift 2
        done
        local answer
        read -r -p 'Select an option: ' answer || return 1
        printf '%s\n' "$answer"
    fi
}

wifi_ui_password() {
    local title=$1 prompt=$2 outvar=$3
    if ((WIFI_UI_USE_WHIPTAIL)); then
        local secret
        secret=$(whiptail --title "$title" --passwordbox "$prompt" 12 70 3>&1 1>&2 2>&3) || return 1
        printf -v "$outvar" '%s' "$secret"
    else
        local secret confirm
        read -r -s -p "$prompt: " secret || return 1
        printf '\n' >&2
        read -r -s -p 'Confirm WPA2 passphrase: ' confirm || return 1
        printf '\n' >&2
        if [[ "$secret" != "$confirm" ]]; then
            wifi_warn 'passphrases did not match'
            return 1
        fi
        printf -v "$outvar" '%s' "$secret"
    fi
}

wifi_ui_input() {
    local title=$1 prompt=$2 default=$3 outvar=$4
    if ((WIFI_UI_USE_WHIPTAIL)); then
        local input
        input=$(whiptail --title "$title" --inputbox "$prompt" 12 70 "$default" 3>&1 1>&2 2>&3) || return 1
        printf -v "$outvar" '%s' "$input"
    else
        local input
        read -r -p "$prompt [$default]: " input || return 1
        printf -v "$outvar" '%s' "${input:-$default}"
    fi
}

wifi_ui_confirm() {
    local prompt=$1 default=${2:-n}
    if ((WIFI_UI_USE_WHIPTAIL)); then
        whiptail --title 'Proxmox Wi-Fi Edition' --yesno "$prompt" 10 70
    else
        local answer
        if [[ "$default" == y ]]; then
            read -r -p "$prompt [Y/n]: " answer || return 1
            [[ "${answer:-y}" =~ ^[Yy] ]]
        else
            read -r -p "$prompt [y/N]: " answer || return 1
            [[ "$answer" =~ ^[Yy] ]]
        fi
    fi
}

wifi_ui_info() {
    if ((WIFI_UI_USE_WHIPTAIL)); then
        whiptail --title 'Proxmox Wi-Fi Edition' --msgbox "$1" 12 70
    else
        printf '%s\n' "$1"
    fi
}

wifi_ui_prompt_psk() {
    local ssid=$1 outvar=$2 value=''
    while :; do
        wifi_ui_password 'WPA2 password' "Enter WPA2 passphrase for '$ssid'" value || return 1
        if wifi_validate_psk "$value"; then
            printf -v "$outvar" '%s' "$value"
            return 0
        fi
        wifi_warn 'invalid WPA2 passphrase (8-63 printable characters or 64 hex characters)'
    done
}

wifi_prompt_static_dns() {
    local dns='' item
    while :; do
        wifi_ui_input 'Static DNS' 'DNS server(s), comma-separated (blank to skip)' '' dns || return 1
        [[ -z "$dns" ]] && break
        local ok=1
        local IFS=','
        for item in $dns; do
            item=${item// /}
            [[ -n "$item" ]] || continue
            wifi_validate_ipv4 "$item" || ok=0
        done
        ((ok)) && break
        wifi_warn 'DNS entries must be valid IPv4 addresses'
    done
    printf '%s' "$dns"
}

wifi_stage_run() {
    local scan_method=auto verify_mode=lan verify_host='' max_retries=3 ethernet_only=0
    while (($#)); do
        case "$1" in
            --scan-method) scan_method=$2; shift 2 ;;
            --verify-mode) verify_mode=$2; shift 2 ;;
            --verify-host) verify_host=$2; shift 2 ;;
            --max-retries) max_retries=$2; shift 2 ;;
            --ethernet) ethernet_only=1; shift ;;
            *) wifi_die "unknown run option '$1'"; return 2 ;;
        esac
    done

    [[ "$verify_mode" == lan || "$verify_mode" == full ]] || {
        wifi_die "--verify-mode must be lan or full"
        return 2
    }
    [[ "$max_retries" =~ ^[0-9]+$ && "$max_retries" -gt 0 ]] || {
        wifi_die "--max-retries must be a positive integer"
        return 2
    }

    wifi_ui_init
    if ((ethernet_only)); then
        wifi_ui_info 'Ethernet selected. Continue with the standard Proxmox network configuration.'
        return 10
    fi

    wifi_detect_interfaces
    if (( ${#WIFI_IFACES[@]} == 0 )); then
        wifi_ui_info 'No wireless interfaces were detected. You can continue with Ethernet.'
        if wifi_ui_confirm 'Continue with Ethernet instead?' y; then
            return 10
        fi
        return 11
    fi

    local iface
    if (( ${#WIFI_IFACES[@]} == 1 )); then
        iface=${WIFI_IFACES[0]}
    else
        local choices=() info name driver mac
        for info in "${WIFI_IFACE_INFO[@]}"; do
            IFS=$'\t' read -r name driver mac _ <<<"$info"
            choices+=("$name" "$name - $driver - $mac")
        done
        choices+=('ethernet' 'Use Ethernet instead')
        iface=$(wifi_ui_menu 'Wireless interface' 'Select the wireless interface to configure.' "${choices[@]}") || return 2
        [[ "$iface" == ethernet ]] && return 10
    fi

    local attempt=0 timeout=20
    while :; do
        printf '\nScanning for wireless networks on %s...\n' "$iface" >&2
        if ! wifi_scan "$iface" "$scan_method"; then
            wifi_ui_info "Wireless scan failed: ${WIFI_LAST_ERROR:-unknown error}"
        else
            wifi_print_scan "$WIFI_SCAN_FILE" >&2
            wifi_ui_info "Found $(wc -l <"$WIFI_SCAN_FILE" | tr -d ' ') network(s) on $iface."
        fi

        local choice
        choice=$(wifi_ui_menu 'Wireless network' \
            'Select a network, enter a hidden SSID, rescan, or use Ethernet.' \
            'list' 'Choose from the scanned networks' \
            'hidden' 'Enter a hidden network SSID' \
            'rescan' 'Scan again' \
            'ethernet' 'Use Ethernet instead' \
            'quit' 'Abort Wi-Fi setup') || return 2

        local ssid='' security=''
        case "$choice" in
            ethernet) return 10 ;;
            quit) return 2 ;;
            rescan) continue ;;
            hidden)
                wifi_ui_input 'Hidden SSID' 'Enter the hidden network SSID' '' ssid || return 2
                if [[ -n "$ssid" ]] && ! wifi_validate_ssid "$ssid"; then
                    wifi_warn 'SSID must be 1-32 bytes and contain no control characters'
                    continue
                fi
                [[ -n "$ssid" ]] || continue
                security='WPA2'
                ;;
            list)
                [[ -s "$WIFI_SCAN_FILE" ]] || {
                    wifi_warn 'no scan results are available; rescanning'
                    continue
                }
                local entries=() idx=0 line_ssid line_security line_signal
                while IFS=$'\t' read -r line_ssid line_security line_signal _ _; do
                    idx=$((idx + 1))
                    [[ -n "$line_ssid" ]] || line_ssid='<hidden>'
                    entries+=("$idx" "$(wifi_sanitize_display "$line_ssid") [$line_security, signal ${line_signal:-?}]")
                done <"$WIFI_SCAN_FILE"
                entries+=('rescan' 'Scan again' 'ethernet' 'Use Ethernet instead' 'quit' 'Abort')
                local selected
                selected=$(wifi_ui_menu 'Select network' 'Choose a scanned SSID.' "${entries[@]}") || return 2
                case "$selected" in
                    rescan) continue ;;
                    ethernet) return 10 ;;
                    quit) return 2 ;;
                    *)
                        ssid=$(wifi_scan_ssid_at "$WIFI_SCAN_FILE" "$selected")
                        security=$(wifi_scan_security_at "$WIFI_SCAN_FILE" "$selected")
                        ;;
                esac
                ;;
            *) wifi_warn "unknown menu selection '$choice'"; continue ;;
        esac

        [[ -n "$ssid" ]] || {
            wifi_warn 'empty SSID is not supported; choose Hidden Network to enter an SSID manually'
            continue
        }

        local allow_open=0 psk=''
        case "$security" in
            Open)
                if wifi_ui_confirm "Network '$ssid' is open and does not use WPA2 encryption. Connect anyway?" n; then
                    allow_open=1
                else
                    continue
                fi
                ;;
            WEP)
                wifi_ui_info "Network '$ssid' uses WEP, which is not supported. Choose a WPA2 network."
                continue
                ;;
            WPA)
                wifi_ui_info "Network '$ssid' uses WPA (TKIP), which is not supported. Choose a WPA2 network."
                continue
                ;;
            *)
                wifi_ui_prompt_psk "$ssid" psk || continue
                ;;
        esac

        local method cidr='' gateway='' dns=''
        method=$(wifi_ui_menu 'IP configuration' 'Choose how the host should obtain its address.' \
            'dhcp' 'Use DHCP (recommended)' \
            'static' 'Use a static IPv4 address' \
            'back' 'Back to network selection') || return 2
        [[ "$method" == back ]] && continue
        if [[ "$method" == static ]]; then
            wifi_ui_input 'Static address' 'IPv4 address with prefix, e.g. 192.168.1.20/24' '' cidr || continue
            wifi_validate_cidr "$cidr" || {
                wifi_warn 'invalid static CIDR (host IPv4 address with prefix 1-31 required)'
                continue
            }
            wifi_ui_input 'Gateway' 'IPv4 gateway (blank if none)' '' gateway || continue
            if [[ -n "$gateway" ]] && ! wifi_validate_ipv4 "$gateway"; then
                wifi_warn 'invalid gateway'
                continue
            fi
            dns=$(wifi_prompt_static_dns) || continue
        fi

        while :; do
            attempt=$((attempt + 1))
            if wifi_connect "$iface" "$ssid" "$psk" "$method" "$cidr" "$gateway" "$dns" \
                "$timeout" "$verify_mode" "$verify_host" "$allow_open"; then
                wifi_ui_info "Connected to $ssid on $iface ($method)."
                return 0
            fi

            wifi_ui_info "Connection failed: ${WIFI_LAST_ERROR:-unknown error}"
            if ((attempt >= max_retries)); then
                wifi_ui_info 'Maximum Wi-Fi attempts reached. You can continue with Ethernet.'
                if wifi_ui_confirm 'Continue with Ethernet instead?' y; then
                    return 10
                fi
                return 12
            fi

            local next
            next=$(wifi_ui_menu 'Wi-Fi failure' 'Choose how to proceed.' \
                'retry' 'Retry this network' \
                'rescan' 'Scan for networks again' \
                'ethernet' 'Use Ethernet instead' \
                'quit' 'Abort Wi-Fi setup') || return 2
            case "$next" in
                retry)
                    if ((allow_open == 0)); then
                        wifi_ui_prompt_psk "$ssid" psk || break
                    fi
                    continue
                    ;;
                rescan) break ;;
                ethernet) return 10 ;;
                quit) return 2 ;;
                *) wifi_warn "unknown menu selection '$next'" ;;
            esac
        done
    done
}
