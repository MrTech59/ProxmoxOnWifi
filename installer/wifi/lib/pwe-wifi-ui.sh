#!/usr/bin/env bash
# Interactive UI adapter for the Proxmox Wi-Fi Edition installer stage.
# Uses whiptail/dialog when available and falls back to plain terminal prompts.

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
        whiptail --title "$title" --menu "$prompt" 20 70 12 "$@" 3>&1 1>&2 2>&3
    else
        printf '\n%s\n%s\n' "$title" "$prompt" >&2
        while (($#)); do
            printf '  %s) %s\n' "$1" "$2" >&2
            shift 2
        done
        local answer
        read -r -p 'Select an option: ' answer
        printf '%s\n' "$answer"
    fi
}

wifi_ui_password() {
    local title=$1 prompt=$2 outvar=$3
    if ((WIFI_UI_USE_WHIPTAIL)); then
        local value
        value=$(whiptail --title "$title" --passwordbox "$prompt" 12 70 3>&1 1>&2 2>&3) || return 1
        printf -v "$outvar" '%s' "$value"
    else
        local value confirm
        read -r -s -p "$prompt" value
        printf '\n'
        read -r -s -p 'Confirm WPA2 passphrase: ' confirm
        printf '\n'
        if [[ "$value" != "$confirm" ]]; then
            wifi_warn 'passphrases did not match'
            return 1
        fi
        printf -v "$outvar" '%s' "$value"
    fi
}

wifi_ui_input() {
    local title=$1 prompt=$2 default=$3 outvar=$4
    if ((WIFI_UI_USE_WHIPTAIL)); then
        local value
        value=$(whiptail --title "$title" --inputbox "$prompt" 12 70 "$default" 3>&1 1>&2 2>&3) || return 1
        printf -v "$outvar" '%s' "$value"
    else
        local value
        read -r -p "$prompt [$default]: " value
        printf -v "$outvar" '%s' "${value:-$default}"
    fi
}

wifi_ui_confirm() {
    local prompt=$1 default=${2:-n}
    if ((WIFI_UI_USE_WHIPTAIL)); then
        whiptail --title 'Proxmox Wi-Fi Edition' --yesno "$prompt" 10 60
    else
        local answer
        if [[ "$default" == y ]]; then
            read -r -p "$prompt [Y/n]: " answer
            [[ "${answer:-y}" =~ ^[Yy] ]]
        else
            read -r -p "$prompt [y/N]: " answer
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
        if wifi_ui_confirm 'Continue with Ethernet instead?' n; then
            return 10
        fi
        return 11
    fi

    local iface
    if (( ${#WIFI_IFACES[@]} == 1 )); then
        iface=${WIFI_IFACES[0]}
    else
        local choices=() info name driver mac state
        for info in "${WIFI_IFACE_INFO[@]}"; do
            IFS=$'\t' read -r name driver mac state <<<"$info"
            choices+=("$name" "$name - $driver - $mac")
        done
        choices+=('ethernet' 'Use Ethernet instead')
        iface=$(wifi_ui_menu 'Wireless interface' 'Select the wireless interface to configure.' "${choices[@]}") || return 2
        [[ "$iface" == ethernet ]] && return 10
    fi

    local attempt=1 ssid security psk method cidr gateway dns timeout=20
    while ((attempt <= max_retries)); do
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

        case "$choice" in
            ethernet) return 10 ;;
            quit) return 2 ;;
            rescan) ((attempt++)); continue ;;
            hidden)
                wifi_ui_input 'Hidden SSID' 'Enter the hidden network SSID' '' ssid || return 2
                [[ -n "$ssid" ]] || continue
                security='Hidden'
                ;;
            list)
                [[ -s "$WIFI_SCAN_FILE" ]] || {
                    wifi_warn 'no scan results are available; rescanning'
                    ((attempt++))
                    continue
                }
                local entries=() idx
                idx=0
                while IFS=$'\t' read -r _ _ _ _; do
                    idx=$((idx + 1))
                    entries+=("$idx" "Network $idx")
                done <"$WIFI_SCAN_FILE"
                entries+=('rescan' 'Scan again' 'ethernet' 'Use Ethernet instead' 'quit' 'Abort')
                local selected
                selected=$(wifi_ui_menu 'Select network' 'Choose a scanned SSID.' "${entries[@]}") || return 2
                case "$selected" in
                    rescan) ((attempt++)); continue ;;
                    ethernet) return 10 ;;
                    quit) return 2 ;;
                    *)
                        ssid=$(wifi_scan_ssid_at "$WIFI_SCAN_FILE" "$selected")
                        security=$(wifi_scan_security_at "$WIFI_SCAN_FILE" "$selected")
                        ;;
                esac
                ;;
        esac

        psk=''
        if [[ "$security" == Open || "$security" == Hidden ]]; then
            if wifi_ui_confirm "Network '$ssid' appears to be open or hidden. Continue without a WPA2 password?" n; then
                method=dhcp; cidr=''; gateway=''; dns=''
                # Open networks still need explicit opt-in in the backend.
                if wifi_connect "$iface" "$ssid" '' "$method" "$cidr" "$gateway" "$dns" \
                    "$timeout" "$verify_mode" "$verify_host" 1; then
                    wifi_ui_info "Connected to $ssid on $iface."
                    return 0
                fi
            else
                wifi_ui_password 'WPA2 password' 'Enter WPA2 passphrase for hidden network' psk || continue
            fi
        else
            wifi_ui_password 'WPA2 password' "Enter WPA2 passphrase for '$ssid'" psk || continue
        fi

        if [[ -n "$psk" ]]; then
            if ! wifi_validate_psk "$psk"; then
                wifi_warn 'invalid WPA2 passphrase (8-63 printable characters or 64 hex characters)'
                continue
            fi
        fi

        method=$(wifi_ui_menu 'IP configuration' 'Choose how the host should obtain its address.' \
            'dhcp' 'Use DHCP (recommended)' \
            'static' 'Use a static IPv4 address' \
            'back' 'Back to network selection') || return 2
        [[ "$method" == back ]] && continue
        cidr=''; gateway=''; dns=''
        if [[ "$method" == static ]]; then
            wifi_ui_input 'Static address' 'IPv4 address with prefix, e.g. 192.168.1.20/24' '' cidr || continue
            wifi_validate_cidr "$cidr" || {
                wifi_warn 'invalid static CIDR'
                continue
            }
            wifi_ui_input 'Gateway' 'IPv4 gateway (blank if none)' '' gateway || continue
            [[ -n "$gateway" && ! "$gateway" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && {
                wifi_warn 'invalid gateway'
                continue
            }
            dns=$(wifi_prompt_static_dns) || continue
        fi

        if wifi_connect "$iface" "$ssid" "$psk" "$method" "$cidr" "$gateway" "$dns" \
            "$timeout" "$verify_mode" "$verify_host" 0; then
            wifi_ui_info "Connected to $ssid on $iface ($method)."
            return 0
        fi

        wifi_ui_info "Connection failed: ${WIFI_LAST_ERROR:-unknown error}"
        local next
        next=$(wifi_ui_menu 'Wi-Fi failure' 'Choose how to proceed.' \
            'retry' 'Retry this network' \
            'rescan' 'Scan for networks again' \
            'ethernet' 'Use Ethernet instead' \
            'quit' 'Abort Wi-Fi setup') || return 2
        case "$next" in
            retry) ;;
            rescan) ((attempt++)); continue ;;
            ethernet) return 10 ;;
            quit) return 2 ;;
        esac
        ((attempt++))
    done

    wifi_ui_info 'Maximum Wi-Fi attempts reached. You can continue with Ethernet.'
    if wifi_ui_confirm 'Continue with Ethernet instead?' y; then
        return 10
    fi
    return 12
}
