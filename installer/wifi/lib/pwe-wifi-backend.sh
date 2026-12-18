#!/usr/bin/env bash
# Wi-Fi backend for the Proxmox Wi-Fi Edition installer stage.
# This file is intended to be sourced by pwe-wifi-stage.sh or test harnesses.

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=./pwe-wifi-common.sh
source "$SCRIPT_DIR/pwe-wifi-common.sh"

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

WIFI_SCAN_FILE=
WIFI_LAST_ERROR=

wifi_sleep() {
    "$WIFI_SLEEP" "$1"
}

wifi_set_error() {
    # shellcheck disable=SC2034 # consumed by pwe-wifi-ui.sh callers
    WIFI_LAST_ERROR=$1
    wifi_warn "$1"
}

wifi_require_command() {
    local missing=()
    local cmd
    for cmd in "$@"; do
        wifi_have "$cmd" || missing+=("$cmd")
    done
    if (( ${#missing[@]} )); then
        wifi_die "missing required command(s): ${missing[*]}"
        return 20
    fi
}

wifi_scan_iw() {
    local iface=$1 outfile=$2 raw
    raw=$(mktemp "${TMPDIR:-/tmp}/pwe-iw-scan.XXXXXX") || return 1
    if ! "$WIFI_IW" dev "$iface" scan >"$raw" 2>/dev/null; then
        rm -f "$raw"
        return 1
    fi

    awk '
        /^BSS / {
            if (ssid != "" || seen) flush()
            seen=1; ssid=""; security="Open"; signal=""; freq=""; bssid=$2; sub(/\(.*/,"",bssid)
            next
        }
        seen && /^[[:space:]]+freq:/ {
            freq=$2; next
        }
        seen && /^[[:space:]]+signal:/ {
            signal=$2; next
        }
        seen && /^[[:space:]]+SSID:/ {
            sub(/^[[:space:]]+SSID:[[:space:]]*/, "")
            ssid=$0; next
        }
        seen && /RSN:/ { security="WPA2" }
        seen && /WPA:/ && security == "Open" { security="WPA" }
        END { if (seen) flush() }
        function flush(   safe_ssid) {
            safe_ssid=ssid
            gsub(/[\t\r\n]/, " ", safe_ssid)
            printf "%s\t%s\t%s\t%s\t%s\n", safe_ssid, security, signal, freq, bssid
            seen=0; ssid=""; security="Open"; signal=""; freq=""; bssid=""
        }
    ' "$raw" >"$outfile"
    local rc=$?
    rm -f "$raw"
    return $rc
}

wifi_scan_iwlist() {
    local iface=$1 outfile=$2 raw
    raw=$(mktemp "${TMPDIR:-/tmp}/pwe-iwlist-scan.XXXXXX") || return 1
    if ! "$WIFI_IWLIST" "$iface" scan >"$raw" 2>/dev/null; then
        rm -f "$raw"
        return 1
    fi

    awk '
        /^[[:space:]]*Cell / {
            if (seen) flush()
            seen=1; ssid=""; security="Open"; signal=""; freq=""; bssid=""; enc=""
            next
        }
        seen && /^[[:space:]]*ESSID:/ {
            line=$0
            sub(/^[[:space:]]*ESSID:[[:space:]]*/, "", line)
            if (line ~ /^".*"$/) {
                gsub(/^"|"$/, "", line)
                gsub(/\\"/, "\"", line)
            }
            ssid=line
            next
        }
        seen && /^[[:space:]]*Frequency:/ {
            line=$0
            sub(/^[[:space:]]*Frequency:[[:space:]]*/, "", line)
            split(line, f, /[[:space:]]+/)
            freq=f[1]
            next
        }
        seen && /^[[:space:]]*(Link )?Quality[:=]/ {
            line=$0
            sub(/^[[:space:]]*(Link )?Quality[:=][[:space:]]*/, "", line)
            split(line, q, "/")
            split(q[1], q1, /[[:space:]]+/)
            if (q1[1] != "") signal=q1[1]
            next
        }
        seen && /^[[:space:]]*Encryption key:/ {
            enc=tolower($0)
            security=(enc ~ /on|enabled/) ? "WEP" : "Open"
            next
        }
        seen && /IEEE 802.11i|WPA2|RSN/ { security="WPA2" }
        seen && /WPA/ && security == "Open" { security="WPA" }
        END { if (seen) flush() }
        function flush(   safe_ssid) {
            safe_ssid=ssid
            gsub(/[\t\r\n]/, " ", safe_ssid)
            printf "%s\t%s\t%s\t%s\t%s\n", safe_ssid, security, signal, freq, bssid
            seen=0; ssid=""; security="Open"; signal=""; freq=""; bssid=""; enc=""
        }
    ' "$raw" >"$outfile"
    local rc=$?
    rm -f "$raw"
    return $rc
}

wifi_wpa_ctrl_dir() {
    printf '%s/wpa_ctrl\n' "$(wifi_state_dir)"
}

wifi_wpa_pidfile() {
    printf '%s/wpa_supplicant-%s.pid\n' "$(wifi_state_dir)" "$1"
}

wifi_wpa_conf() {
    printf '%s/wpa_supplicant-%s.conf\n' "$(wifi_state_dir)" "$1"
}

wifi_write_supplicant_conf() {
    local iface=$1 ssid=$2 psk=$3 outfile=$4
    wifi_init_state
    umask 077
    {
        printf 'ctrl_interface=%s\n' "$(wifi_wpa_ctrl_dir)"
        printf 'update_config=1\n'
        printf 'ap_scan=1\n'
        if [[ -n "$ssid" ]]; then
            printf 'network={\n'
            printf '\tssid="%s"\n' "$(wifi_escape_conf_value "$ssid")"
            if [[ -n "$psk" ]]; then
                if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
                    printf '\tpsk=%s\n' "$psk"
                else
                    printf '\tpsk="%s"\n' "$(wifi_escape_conf_value "$psk")"
                fi
                printf '\tkey_mgmt=WPA-PSK\n'
                printf '\tproto=RSN\n'
                printf '\tpairwise=CCMP\n'
                printf '\tgroup=CCMP\n'
            else
                printf '\tkey_mgmt=NONE\n'
            fi
            printf '\tscan_ssid=1\n'
            printf '}\n'
        fi
    } >"$outfile"
    chmod 600 "$outfile"
}

wifi_wpa_cli() {
    local iface=$1
    shift
    "$WIFI_WPA_CLI" -p "$(wifi_wpa_ctrl_dir)" -i "$iface" "$@"
}

wifi_start_supplicant() {
    local iface=$1 ssid=$2 psk=$3
    local conf pid ctrl_ready logfile
    conf=$(wifi_wpa_conf "$iface")
    pid=$(wifi_wpa_pidfile "$iface")
    logfile="$conf.log"
    ctrl_ready=$(wifi_wpa_ctrl_dir)

    wifi_write_supplicant_conf "$iface" "$ssid" "$psk" "$conf"
    mkdir -p "$ctrl_ready"
    chmod 700 "$ctrl_ready"

    wifi_stop_supplicant "$iface" || true

    "$WIFI_WPA_SUPPLICANT" -B -i "$iface" -c "$conf" -P "$pid" -f "$logfile" >/dev/null 2>&1 || {
        wifi_set_error "failed to start wpa_supplicant for $iface; see $logfile"
        return 20
    }

    local i
    for i in $(seq 1 50); do
        if wifi_wpa_cli "$iface" ping 2>/dev/null | grep -q PONG; then
            return 0
        fi
        if [[ -f "$pid" ]] && ! kill -0 "$(cat "$pid" 2>/dev/null)" 2>/dev/null; then
            break
        fi
        wifi_sleep 0.1
    done

    wifi_set_error "wpa_supplicant control interface did not become ready for $iface; see $logfile"
    return 20
}

wifi_stop_supplicant() {
    local iface=$1 pid
    pid=$(wifi_wpa_pidfile "$iface")
    wifi_wpa_cli "$iface" terminate >/dev/null 2>&1 || true
    if [[ -f "$pid" ]]; then
        local pidnum
        pidnum=$(cat "$pid" 2>/dev/null || true)
        [[ -n "$pidnum" ]] && kill "$pidnum" >/dev/null 2>&1 || true
        rm -f "$pid"
    fi
}

wifi_scan_wpa() {
    local iface=$1 outfile=$2
    wifi_start_supplicant "$iface" "" "" || return $?
    wifi_wpa_cli "$iface" scan >/dev/null 2>&1 || {
        wifi_set_error "wpa_cli scan request failed on $iface"
        return 11
    }
    wifi_sleep "${WIFI_SCAN_WAIT:-3}"
    wifi_wpa_cli "$iface" scan_results >"$outfile.raw" 2>/dev/null || {
        wifi_set_error "wpa_cli scan_results failed on $iface"
        return 11
    }
    awk -F ' / ' '
        NF >= 5 {
            ssid=$5
            flags=$4
            security="Open"
            if (flags ~ /WPA2/) security="WPA2"
            else if (flags ~ /WPA/) security="WPA"
            else if (flags ~ /WEP/) security="WEP"
            gsub(/[\t\r\n]/, " ", ssid)
            printf "%s\t%s\t%s\t%s\t%s\n", ssid, security, $3, $2, $1
        }
    ' "$outfile.raw" >"$outfile"
    rm -f "$outfile.raw"
}

wifi_radio_blocked() {
    local rfkill_bin=${WIFI_RF_KILL:-rfkill}
    [ -x "$rfkill_bin" ] || wifi_have "$rfkill_bin" || return 1
    "$rfkill_bin" list wifi 2>/dev/null | grep -q 'Soft blocked: yes'
}

wifi_scan() {
    local iface=$1 method=${2:-auto}
    wifi_init_state
    WIFI_SCAN_FILE=$(wifi_state_dir)/scan.tsv
    : >"$WIFI_SCAN_FILE"
    chmod 600 "$WIFI_SCAN_FILE"

    wifi_set_iface_up "$iface" || return $?
    wifi_unblock_radio

    local methods=()
    case "$method" in
        auto) methods=(iw iwlist wpa) ;;
        iw|iwlist|wpa) methods=("$method") ;;
        *) wifi_set_error "unknown scan method '$method'"; return 2 ;;
    esac

    local m rc=11
    for m in "${methods[@]}"; do
        case "$m" in
            iw)
                wifi_have "$WIFI_IW" || continue
                wifi_scan_iw "$iface" "$WIFI_SCAN_FILE" && rc=0 && break
                ;;
            iwlist)
                wifi_have "$WIFI_IWLIST" || continue
                wifi_scan_iwlist "$iface" "$WIFI_SCAN_FILE" && rc=0 && break
                ;;
            wpa)
                wifi_have "$WIFI_WPA_SUPPLICANT" && wifi_have "$WIFI_WPA_CLI" || continue
                wifi_scan_wpa "$iface" "$WIFI_SCAN_FILE" && rc=0 && break
                ;;
        esac
        : >"$WIFI_SCAN_FILE"
    done

    if ((rc != 0)); then
        if wifi_radio_blocked; then
            wifi_set_error "wireless scan failed on $iface (wireless radio is blocked by rfkill; run 'rfkill unblock wifi')"
        else
            wifi_set_error "wireless scan failed on $iface"
        fi
    fi
    return $rc
}

wifi_print_scan() {
    local file=${1:-$WIFI_SCAN_FILE}
    [[ -s "$file" ]] || {
        printf 'No wireless networks found.\n'
        return 1
    }
    printf '%-4s %-32s %-12s %-10s %s\n' '#' SSID SECURITY SIGNAL FREQ
    local i=1 ssid security signal freq
    while IFS=$'\t' read -r ssid security signal freq _; do
        [[ -n "$ssid" ]] || ssid='<hidden>'
        printf '%-4s %-32s %-12s %-10s %s\n' "$i" \
            "$(wifi_sanitize_display "$ssid")" "$security" "${signal:-?}" "${freq:-?}"
        i=$((i + 1))
    done <"$file"
}

wifi_scan_ssid_at() {
    local file=$1 index=$2
    awk -F '\t' -v n="$index" 'NR == n { print $1 }' "$file"
}

wifi_scan_security_at() {
    local file=$1 index=$2
    awk -F '\t' -v n="$index" 'NR == n { print $2 }' "$file"
}

wifi_ping() {
    local target=$1 count=${2:-2} timeout=${3:-2}
    "$WIFI_PING" -c "$count" -W "$timeout" "$target" >/dev/null 2>&1
}

wifi_dhcp_lease_dns() {
    local leasefile=$1
    [[ -r "$leasefile" ]] || return 0
    tr ';' '\n' <"$leasefile" |
        sed -n 's/.*domain-name-servers[[:space:]]\+//p' |
        tr ',' ' ' |
        tr -s ' ' '\n' |
        grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' |
        head -n 1
}

wifi_write_result() {
    local iface=$1 ssid=$2 method=$3 ipaddr=$4 prefix=$5 gateway=$6 dns=$7 verify=$8
    local result
    result=$(wifi_state_dir)/result.env
    umask 077
    {
        printf '%s=%q\n' status connected
        printf '%s=%q\n' interface "$iface"
        printf '%s=%q\n' ssid "$ssid"
        printf '%s=%q\n' method "$method"
        printf '%s=%q\n' ip "$ipaddr"
        printf '%s=%q\n' prefix "$prefix"
        printf '%s=%q\n' gateway "$gateway"
        printf '%s=%q\n' dns "$dns"
        printf '%s=%q\n' verify "$verify"
        printf '%s=%q\n' timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
    } >"$result"
    chmod 600 "$result"
}

wifi_dhclient_conf() {
    printf '%s/dhclient-%s.conf\n' "$(wifi_state_dir)" "$1"
}

wifi_write_dhclient_conf() {
    local iface=$1 timeout=$2 conf
    conf=$(wifi_dhclient_conf "$iface")
    umask 077
    printf '# Generated by Proxmox Wi-Fi Edition installer stage.\ntimeout %d;\n' "$timeout" >"$conf" || return 1
    chmod 600 "$conf" || return 1
}

wifi_configure_dhcp() {
    local iface=$1 timeout=$2 leasefile pidfile conf
    pidfile=$(wifi_state_dir)/dhclient-$iface.pid
    leasefile=$(wifi_state_dir)/dhclient-$iface.leases
    conf=$(wifi_dhclient_conf "$iface")

    if ! wifi_write_dhclient_conf "$iface" "$timeout"; then
        wifi_set_error "failed to write dhclient configuration for $iface"
        return 13
    fi

    # ISC dhclient 4.4.3-P1 (isc-dhcp-client in the live ISO) has no -timeout
    # flag; it rejects it with "Unknown command: -timeout". Bound the lease
    # attempt via dhclient.conf ("timeout N;") and keep an external hard cap.
    # Release any tracked lease, then discard the old lease file and address:
    # otherwise dhclient -1 tries to renew the stale lease (DHCPREQUEST) and
    # ignores the initial-discovery timeout instead of doing a fresh DISCOVER.
    "$WIFI_DHCLIENT" -r -pf "$pidfile" -lf "$leasefile" "$iface" >/dev/null 2>&1 || true
    rm -f "$leasefile"
    "$WIFI_IP" addr flush dev "$iface" >/dev/null 2>&1 || true
    if wifi_have "$WIFI_TIMEOUT"; then
        "$WIFI_TIMEOUT" --kill-after=5 "$((timeout + 5))" \
            "$WIFI_DHCLIENT" -1 -v -cf "$conf" -pf "$pidfile" -lf "$leasefile" "$iface" \
            >/dev/null 2>&1 || true
    else
        "$WIFI_DHCLIENT" -1 -v -cf "$conf" -pf "$pidfile" -lf "$leasefile" "$iface" \
            >/dev/null 2>&1 || true
    fi

    local i ip
    # dhclient -1 with dhclient.conf timeout already waited up to $timeout
    # seconds; allow a short window for the interface address to settle,
    # then report a clear DHCP failure.
    for i in $(seq 1 10); do
        ip=$(wifi_first_ipv4 "$iface")
        [[ -n "$ip" ]] && break
        wifi_sleep 0.5
    done
    ip=$(wifi_first_ipv4 "$iface")
    if [[ -z "$ip" ]]; then
        wifi_set_error "DHCP did not provide an IPv4 address on $iface within ${timeout}s"
        return 13
    fi

    local gateway dns prefix
    gateway=$(wifi_gateway_for_iface "$iface")
    dns=$(wifi_dhcp_lease_dns "$leasefile")
    prefix=$("$WIFI_IP" -4 -o addr show dev "$iface" 2>/dev/null |
        awk '$3 == "inet" { split($4,a,"/"); print a[2]; exit }')
    WIFI_RESULT_IP=$ip
    WIFI_RESULT_PREFIX=${prefix:-24}
    WIFI_RESULT_GATEWAY=$gateway
    WIFI_RESULT_DNS=$dns
    return 0
}

wifi_configure_static() {
    local iface=$1 cidr=$2 gateway=$3 dns=$4
    local ip prefix
    ip=${cidr%/*}
    prefix=${cidr#*/}

    "$WIFI_IP" addr flush dev "$iface" >/dev/null 2>&1 || true
    "$WIFI_IP" addr add "$cidr" dev "$iface" >/dev/null 2>&1 || {
        wifi_set_error "failed to assign $cidr to $iface"
        return 13
    }
    if [[ -n "$gateway" ]]; then
        "$WIFI_IP" route replace default via "$gateway" dev "$iface" >/dev/null 2>&1 || {
            wifi_set_error "failed to install default route via $gateway"
            return 13
        }
    fi

    WIFI_RESULT_IP=$ip
    WIFI_RESULT_PREFIX=$prefix
    WIFI_RESULT_GATEWAY=$gateway
    WIFI_RESULT_DNS=$dns
    return 0
}

wifi_verify_connectivity() {
    local iface=$1 method=$2 verify_mode=$3 verify_host=$4 timeout=$5
    local ip gateway dns

    ip=$(wifi_first_ipv4 "$iface")
    [[ -n "$ip" ]] || {
        wifi_set_error "no IPv4 address is assigned to $iface"
        return 14
    }

    if [[ "$method" == static ]]; then
        gateway=$WIFI_RESULT_GATEWAY
        dns=$WIFI_RESULT_DNS
    else
        gateway=$(wifi_gateway_for_iface "$iface")
        dns=$WIFI_RESULT_DNS
    fi

    local checks=0 failures=0
    if [[ -n "$gateway" ]]; then
        checks=$((checks + 1))
        if wifi_ping "$gateway" 2 "$timeout"; then
            printf 'gateway %s reachable\n' "$gateway" >&2
        else
            wifi_set_error "gateway $gateway is not reachable"
            failures=$((failures + 1))
        fi
    fi

    if [[ -n "$dns" ]]; then
        dns=${dns%%,*}
        checks=$((checks + 1))
        if wifi_ping "$dns" 1 "$timeout"; then
            printf 'DNS server %s reachable\n' "$dns" >&2
        else
            # Some networks filter ICMP to DNS resolvers; warn but do not fail LAN verification.
            wifi_warn "DNS server $dns did not answer ICMP ping"
        fi
    fi

    if ((checks == 0)); then
        wifi_warn "no gateway or DNS server was available to verify; link-local connectivity only"
    elif ((failures > 0)); then
        return 14
    fi

    if [[ "$verify_mode" == full && -n "$verify_host" ]]; then
        if "$WIFI_GETENT" ahostsv4 "$verify_host" >/dev/null 2>&1; then
            printf 'DNS resolution for %s succeeded\n' "$verify_host" >&2
        else
            wifi_set_error "could not resolve $verify_host using the configured DNS"
            return 14
        fi
    fi
    return 0
}

wifi_connect() {
    local iface=$1 ssid=$2 psk=$3 method=$4 cidr=$5 gateway=$6 dns=$7
    local timeout=${8:-20} verify_mode=${9:-lan} verify_host=${10:-} allow_open=${11:-0}

    # A new connection attempt invalidates any earlier success result. This
    # keeps stale credentials/state from being persisted if the attempt fails.
    wifi_init_state
    rm -f "$(wifi_state_dir)/result.env" "$(wifi_state_dir)/psk"

    wifi_validate_iface "$iface" || {
        wifi_set_error "invalid or missing wireless interface '$iface'"
        return 11
    }
    wifi_validate_ssid "$ssid" || {
        wifi_set_error "SSID must be 1-32 bytes and contain no control characters"
        return 2
    }
    if [[ -n "$psk" ]]; then
        wifi_validate_psk "$psk" || {
            wifi_set_error "WPA2 passphrase must be 8-63 printable characters or 64 hexadecimal characters"
            return 2
        }
    elif [[ "$allow_open" != 1 ]]; then
        wifi_set_error "a WPA2 passphrase is required (use --open only for intentionally open networks)"
        return 2
    fi

    case "$method" in
        dhcp) ;;
        static)
            wifi_validate_cidr "$cidr" || {
                wifi_set_error "static address must be a valid host IPv4 CIDR (for example 192.168.1.20/24)"
                return 2
            }
            [[ -z "$gateway" || "$gateway" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || {
                wifi_set_error "gateway must be a valid IPv4 address"
                return 2
            }
            [[ -z "$gateway" ]] || wifi_validate_ipv4 "$gateway" || {
                wifi_set_error "gateway must be a valid IPv4 address"
                return 2
            }
            wifi_validate_dns_list "$dns" || {
                wifi_set_error "DNS entries must be valid IPv4 addresses"
                return 2
            }
            ;;
        *) wifi_set_error "unknown IP method '$method'"; return 2 ;;
    esac

    wifi_set_iface_up "$iface" || return $?
    wifi_unblock_radio

    if ! wifi_have "$WIFI_WPA_SUPPLICANT" || ! wifi_have "$WIFI_WPA_CLI"; then
        wifi_set_error "wpa_supplicant and wpa_cli are required for Wi-Fi authentication"
        return 20
    fi

    if ! wifi_start_supplicant "$iface" "$ssid" "$psk"; then
        return 20
    fi

    local i state
    for i in $(seq 1 "$((timeout * 5))"); do
        state=$(wifi_wpa_cli "$iface" status 2>/dev/null | sed -n 's/^wpa_state=//p' | head -n1)
        [[ "$state" == COMPLETED ]] && break
        if [[ "$state" == "4WAY_HANDSHAKE" || "$state" == "GROUP_HANDSHAKE" || "$state" == "ASSOCIATED" ]]; then
            :
        fi
        wifi_sleep 0.2
    done

    if [[ "$state" != COMPLETED ]]; then
        local logfile
        logfile=$(wifi_wpa_conf "$iface").log
        wifi_set_error "authentication/association failed for SSID '$ssid' on $iface (last wpa_state=${state:-unknown}); check the WPA2 passphrase, SSID and signal; see $logfile"
        wifi_stop_supplicant "$iface" || true
        return 12
    fi

    WIFI_RESULT_IP='' WIFI_RESULT_PREFIX='' WIFI_RESULT_GATEWAY='' WIFI_RESULT_DNS=''
    if [[ "$method" == dhcp ]]; then
        wifi_configure_dhcp "$iface" "$timeout" || {
            local rc=$?
            wifi_stop_supplicant "$iface" || true
            return $rc
        }
    else
        wifi_configure_static "$iface" "$cidr" "$gateway" "$dns" || {
            local rc=$?
            wifi_stop_supplicant "$iface" || true
            return $rc
        }
    fi

    local verify_rc=0
    wifi_verify_connectivity "$iface" "$method" "$verify_mode" "$verify_host" "$timeout" || verify_rc=$?
    if ((verify_rc != 0)); then
        wifi_stop_supplicant "$iface" || true
        return "$verify_rc"
    fi

    if [[ -n "$psk" ]]; then
        umask 077
        printf '%s\n' "$psk" >"$(wifi_state_dir)/psk"
        chmod 600 "$(wifi_state_dir)/psk"
    fi
    wifi_write_result "$iface" "$ssid" "$method" "$WIFI_RESULT_IP" "$WIFI_RESULT_PREFIX" \
        "$WIFI_RESULT_GATEWAY" "$WIFI_RESULT_DNS" "$verify_mode"
    return 0
}

wifi_disconnect() {
    local iface=${1:-}
    if [[ -z "$iface" ]]; then
        wifi_detect_interfaces
        if (( ${#WIFI_IFACES[@]} == 1 )); then
            iface=${WIFI_IFACES[0]}
        elif (( ${#WIFI_IFACES[@]} > 1 )); then
            wifi_die "multiple wireless interfaces found; specify --iface"
            return 2
        fi
    fi
    [[ -n "$iface" ]] && wifi_stop_supplicant "$iface" || true
    if [[ -n "$iface" ]]; then
        "$WIFI_DHCLIENT" -r "$iface" >/dev/null 2>&1 || true
        "$WIFI_IP" addr flush dev "$iface" >/dev/null 2>&1 || true
    fi
    # Disconnecting always clears the saved result and passphrase so a later
    # Ethernet fallback or failed retry can never persist stale Wi-Fi state.
    rm -f "$(wifi_state_dir)/result.env" "$(wifi_state_dir)/psk"
}
