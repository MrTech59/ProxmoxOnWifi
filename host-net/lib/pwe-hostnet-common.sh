#!/usr/bin/env bash
# Shared helpers for Proxmox Wi-Fi Edition host-side persistent
# wireless configuration (installed-system side, Milestone 5).
#
# This library is self-contained: it must work inside the installer
# environment (writing into --target-root) and on the installed host
# (repair, boot verification and recovery), so it must not depend on the
# installer/wifi tree being present.

: "${PWE_HN_IP:=ip}"
: "${PWE_HN_IFUP:=ifup}"
: "${PWE_HN_IFDOWN:=ifdown}"
: "${PWE_HN_MODPROBE:=modprobe}"
: "${PWE_HN_RFKILL:=rfkill}"
: "${PWE_HN_WPA_PASSPHRASE:=wpa_passphrase}"
: "${PWE_HN_WPA_CLI:=wpa_cli}"
: "${PWE_HN_PING:=ping}"
: "${PWE_HN_TIMEOUT:=timeout}"
: "${PWE_HN_SLEEP:=sleep}"
: "${PWE_HN_LOGGER:=logger}"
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

hn_journal() { # <priority> <message...>
    local priority=$1
    shift
    if hn_have "$PWE_HN_LOGGER"; then
        "$PWE_HN_LOGGER" -t proxmox-wifi -p "$priority" -- "$*" >/dev/null 2>&1 || true
    fi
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

# Accepts comma- and/or whitespace-separated IPv4 addresses.
hn_validate_dns_list() {
    local dns=${1//,/ } item
    [[ -z "${dns// /}" ]] && return 0
    # shellcheck disable=SC2086
    for item in $dns; do
        [[ -n "$item" ]] || continue
        hn_validate_ipv4 "$item" || return 1
    done
    return 0
}

hn_dns_lines() {
    local dns=${1//,/ } item
    # shellcheck disable=SC2086
    for item in $dns; do
        [[ -n "$item" ]] && printf '%s\n' "$item"
    done
}

hn_normalize_dns_csv() {
    local dns=${1//,/ } item out='' seen=' '
    # shellcheck disable=SC2086
    for item in $dns; do
        [[ -n "$item" ]] || continue
        hn_validate_ipv4 "$item" || return 1
        case "$seen" in
            *" $item "*) continue ;;
        esac
        seen+="$item "
        if [[ -n "$out" ]]; then
            out+=",$item"
        else
            out=$item
        fi
    done
    printf '%s\n' "$out"
}

# --- escaping and deterministic file writes --------------------------------

hn_escape_ifupdown() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

# Atomically write stdin to a file with the given mode. Leaves an identical
# existing file untouched apart from enforcing the mode.
hn_write_file() { # <dest> <mode>
    local dest=$1 mode=$2 dir tmp
    dir=$(dirname -- "$dest")
    mkdir -p -- "$dir"
    tmp=$(mktemp "$dir/.pwe-hostnet.XXXXXX")
    cat >"$tmp"
    chmod "$mode" "$tmp"
    if [[ -f "$dest" && ! -L "$dest" ]] && cmp -s "$tmp" "$dest"; then
        rm -f -- "$tmp"
        chmod "$mode" "$dest"
        return 0
    fi
    mv -f -- "$tmp" "$dest"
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
    hn_validate_dns_list "${dns:-}" || {
        hn_die "result.env contains invalid DNS servers"
        return 1
    }
    if [[ "${method:-}" == static ]]; then
        hn_validate_cidr "${ip:-}/${prefix:-24}" || {
            hn_die "result.env contains an invalid static address"
            return 1
        }
        [[ -z "${gateway:-}" ]] || hn_validate_ipv4 "${gateway:-}" || {
            hn_die "result.env contains an invalid gateway"
            return 1
        }
    elif [[ -n "${gateway:-}" ]]; then
        hn_validate_ipv4 "${gateway:-}" || {
            hn_die "result.env contains an invalid gateway"
            return 1
        }
    fi
}

hn_result_mac() {
    # Prefer sysfs; fall back to parsing a predictable wlx<mac> name.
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
    local ssid=$1 psk=$2 hash=''
    [[ -n "$psk" ]] || return 1
    if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        printf '%s\n' "${psk,,}"
        return 0
    fi
    hn_have "$PWE_HN_WPA_PASSPHRASE" || return 1
    hash=$(printf '%s\n' "$psk" | "$PWE_HN_WPA_PASSPHRASE" "$ssid" 2>/dev/null |
        sed -n 's/^[[:space:]]*psk=\([0-9A-Fa-f]\{64\}\).*/\1/p' |
        head -n 1)
    [[ "$hash" =~ ^[0-9A-Fa-f]{64}$ ]] || return 1
    printf '%s\n' "${hash,,}"
}

# --- network runtime inspection --------------------------------------------

hn_iface_ipv4() { # <iface> -> first IPv4 CIDR or empty
    local iface=$1
    "$PWE_HN_IP" -4 -o addr show dev "$iface" 2>/dev/null |
        awk '$3 == "inet" { print $4; exit }'
}

hn_has_default_route() { # <iface>
    local iface=$1
    "$PWE_HN_IP" route show default dev "$iface" 2>/dev/null | grep -q .
}

hn_iface_link_up() { # <iface> -> 0 when the wireless link reports carrier up
    local iface=$1 dir="$PWE_HN_SYS_CLASS_NET/$1" carrier state
    [[ -d "$dir" ]] || return 1
    if [[ -r "$dir/carrier" ]]; then
        carrier=$(cat "$dir/carrier" 2>/dev/null || true)
        carrier=${carrier//[[:space:]]/}
        [[ "$carrier" == 1 ]]
        return
    fi
    if [[ -r "$dir/operstate" ]]; then
        state=$(cat "$dir/operstate" 2>/dev/null || true)
        state=${state//[[:space:]]/}
        [[ "$state" == up ]]
        return
    fi
    return 1
}

# Wireless association check used by boot recovery/verification:
#   1. wpa_cli status -> wpa_state=COMPLETED (authoritative when available)
#   2. fallback: sysfs carrier==1, or operstate==up when carrier is absent.
hn_wifi_associated() { # <iface>
    local iface=$1 dir="$PWE_HN_SYS_CLASS_NET/$1" out='' state=''
    [[ -d "$dir" ]] || return 1
    if hn_have "$PWE_HN_WPA_CLI"; then
        out=$("$PWE_HN_WPA_CLI" -i "$iface" status 2>/dev/null || true)
        state=$(printf '%s\n' "$out" | sed -n 's/^wpa_state=//p' | head -n 1)
        if [[ -n "$state" ]]; then
            [[ "$state" == COMPLETED ]]
            return
        fi
    fi
    hn_iface_link_up "$iface"
}

hn_first_nameserver() { # <resolv-file>
    local file=$1
    sed -n 's/^[[:space:]]*nameserver[[:space:]]\{1,\}\([0-9.]\{7,\}\)[[:space:]]*$/\1/p' "$file" 2>/dev/null |
        head -n 1
}

# --- interface naming -------------------------------------------------------

# Print the value of <key> in [<section>] of a systemd .link file, if present.
hn_link_value() { # <file> <section> <key>
    local file=$1 section=$2 key=$3
    awk -v want="$section" -v key="$key" '
        function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t\r]+$/, "", s); return s }
        /^[ \t]*\[/ {
            line=$0; sub(/^[ \t]*\[/, "", line); sub(/\].*$/, "", line);
            in_section = (trim(line) == want);
            next
        }
        in_section && index($0, "=") > 0 {
            eq = index($0, "=");
            k = trim(substr($0, 1, eq - 1));
            if (k == key) {
                v = substr($0, eq + 1);
                print trim(v);
                exit
            }
        }
    ' "$file"
}

hn_link_mac() { # <file> -> lowercase MAC from [Match]
    hn_link_value "$1" Match MACAddress | tr 'A-Z' 'a-z'
}

hn_link_match_type() { # <file> -> Type= value from [Match] (empty when unset)
    hn_link_value "$1" Match Type
}

hn_link_name() { # <file> -> Name= value from [Link]
    hn_link_value "$1" Link Name
}

# Print a copy of a .link file with every Type= line in [Match] replaced by
# Type=<new-type>; all other lines are preserved byte-for-byte.
hn_link_set_match_type() { # <file> <type>
    local file=$1 new=$2
    PWE_HN_LINK_TYPE=$new awk '
        function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t\r]+$/, "", s); return s }
        /^[ \t]*\[/ {
            line=$0; sub(/^[ \t]*\[/, "", line); sub(/\].*$/, "", line);
            in_match = (trim(line) == "Match");
            print; next
        }
        in_match && index($0, "=") > 0 {
            eq = index($0, "=");
            if (trim(substr($0, 1, eq - 1)) == "Type") {
                print substr($0, 1, eq) ENVIRON["PWE_HN_LINK_TYPE"];
                next
            }
        }
        { print }
    ' "$file"
}

# Print the path of the existing Proxmox installer pin (.link) for <mac>,
# if any. Proxmox writes 50-pmx-*.link files; lookup order is deterministic.
hn_stock_pin_file() { # <target-root> <mac>
    local root=$1 want=${2,,} file mac dirs=() candidates=''
    for dir in "$root/usr/local/lib/systemd/network" "$root/etc/systemd/network"; do
        [[ -d "$dir" ]] && dirs+=("$dir")
    done
    ((${#dirs[@]} > 0)) || return 1
    candidates=$(find "${dirs[@]}" -maxdepth 1 -type f -name '50-pmx-*.link' 2>/dev/null | LC_ALL=C sort || true)
    [[ -n "$candidates" ]] || return 1
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        mac=$(hn_link_mac "$file")
        if [[ "${mac,,}" == "$want" ]]; then
            printf '%s\n' "$file"
            return 0
        fi
    done <<<"$candidates"
    return 1
}

# Return the interface name pinned by an existing Proxmox installer .link
# file for the given MAC, if any.
hn_stock_pin_name() { # <target-root> <mac>
    local file name
    file=$(hn_stock_pin_file "$1" "$2") || return 1
    name=$(hn_link_name "$file")
    [[ -n "$name" ]] || return 1
    printf '%s\n' "$name"
}

# Pick a stable canonical interface name (wlan0, wlan1, ...) that is not
# already used by another stanza in the target interfaces file or by another
# systemd .link file. Stanzas belonging to $exclude_dev (the kernel name being
# replaced) do not count.
hn_choose_canon_name() {
    local target_root=$1 exclude_dev=${2:-} ifaces_file n name
    ifaces_file="$target_root/etc/network/interfaces"
    n=0
    while ((n < 16)); do
        name="${PWE_HN_CANON_PREFIX}${n}"
        local clash=0 dev
        if [[ -f "$ifaces_file" ]]; then
            local matches
            matches=$(grep -E "^(auto|iface|mapping)[[:space:]]+${name}([[:space:]]|$)" "$ifaces_file" || true)
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                # fields: "auto <dev>" or "iface <dev> <method>"
                dev=$(printf '%s\n' "$line" | awk '{print $2}')
                [[ "$dev" == "$exclude_dev" ]] && continue
                clash=1
                break
            done <<<"$matches"
        fi
        if ((clash == 0)); then
            local dir
            for dir in "$target_root/etc/systemd/network" "$target_root/usr/local/lib/systemd/network"; do
                [[ -d "$dir" ]] || continue
                if grep -Rqs "^Name=${name}$" "$dir" 2>/dev/null; then
                    clash=1
                    break
                fi
            done
        fi
        if ((clash == 0)); then
            printf '%s\n' "$name"
            return 0
        fi
        ((n++))
    done
    hn_die "could not find a free canonical wireless interface name"
    return 1
}

# --- rendered configuration -------------------------------------------------

# Render the interfaces.d drop-in. Arguments:
# <role> <iface> <ssid> <method> <ipaddr> <prefix> <gateway> <dns> <psk_hash>
# <open> <metric>
hn_render_dropin() {
    local role=$1 iface=$2 ssid=$3 method=$4 ipaddr=$5 prefix=$6 gateway=$7 dns=$8
    local psk_hash=$9 open=${10} metric=${11:-}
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
        [[ -n "$metric" ]] && addr_lines+="    metric ${metric}"$'\n'
    fi

    if [[ "$open" == 1 ]]; then
        key_lines="    wpa-key-mgmt NONE"$'\n'"    wpa-scan-ssid 1"$'\n'
        psk_lines=''
    else
        key_lines="    wpa-key-mgmt WPA-PSK"$'\n'
        key_lines+="    wpa-proto RSN"$'\n'
        key_lines+="    wpa-pairwise CCMP"$'\n'
        key_lines+="    wpa-group CCMP"$'\n'
        key_lines+="    wpa-scan-ssid 1"$'\n'
        psk_lines="    wpa-psk \"$(hn_escape_ifupdown "$psk_hash")\""$'\n'
    fi

    PWE_ROLE=$role \
    PWE_IFACE=$iface \
    PWE_SSID=$(hn_escape_ifupdown "$ssid") \
    PWE_METHOD=$method \
    PWE_ADDR_LINES="$addr_lines" \
    PWE_KEY_LINES="$key_lines" \
    PWE_PSK_LINES="$psk_lines" \
        perl -0777 -pe '
            s/__ROLE__/$ENV{PWE_ROLE}/g;
            s/__IFACE__/$ENV{PWE_IFACE}/g;
            s/__SSID__/$ENV{PWE_SSID}/g;
            s/__METHOD__/$ENV{PWE_METHOD}/g;
            s/__ADDR_LINES__/$ENV{PWE_ADDR_LINES}/g;
            s/__KEY_LINES__/$ENV{PWE_KEY_LINES}/g;
            s/__PSK_LINES__/$ENV{PWE_PSK_LINES}/g;
        ' "$template"
}

# Write /etc/pve-wifi/host.env — deterministic, non-secret metadata consumed
# by the boot verifier, recovery/repair scripts and guest networking.
# Arguments:
# <root> <role> <iface> <kernel> <mac> <ssid> <method> <ip> <prefix> <gateway>
# <dns_csv> <open> <pinned_by> <dhcp_dns>
hn_write_hostenv() {
    local root=$1 role=$2 iface=$3 kernel=$4 mac=$5 ssid=$6 method=$7
    local ipaddr=$8 prefix=$9 gateway=${10} dns=${11} open=${12} pinned_by=${13} dhcp_dns=${14}
    local file="$root/etc/pve-wifi/host.env"
    hn_write_file "$file" 644 <<EOF
# Proxmox Wi-Fi Edition host wireless metadata (non-secret).
# Generated by pwe-host-net-apply; safe to read, never contains credentials.
PWE_WIFI_ROLE=$(printf '%q' "$role")
PWE_WIFI_IFACE=$(printf '%q' "$iface")
PWE_WIFI_KERNEL_NAME=$(printf '%q' "$kernel")
PWE_WIFI_MAC=$(printf '%q' "$mac")
PWE_WIFI_SSID=$(printf '%q' "$ssid")
PWE_WIFI_METHOD=$(printf '%q' "$method")
PWE_WIFI_IP=$(printf '%q' "$ipaddr")
PWE_WIFI_PREFIX=$(printf '%q' "$prefix")
PWE_WIFI_GATEWAY=$(printf '%q' "$gateway")
PWE_WIFI_DNS=$(printf '%q' "$dns")
PWE_WIFI_OPEN=$(printf '%q' "$open")
PWE_WIFI_PINNED_BY=$(printf '%q' "$pinned_by")
PWE_WIFI_DHCP_DNS=$(printf '%q' "$dhcp_dns")
EOF
}

# Write a static resolv.conf from a DNS list, preserving any existing
# 'search' line and backing up the pre-Wi-Fi file once.
hn_write_resolv_conf() { # <resolv-file> <dns-csv> <backup-file>
    local resolv=$1 dns=$2 backup=$3 dir tmp search='' line dns_list
    [[ -n "$dns" ]] || return 0
    hn_validate_dns_list "$dns" || {
        hn_die "invalid DNS list for resolv.conf: $dns"
        return 1
    }
    dir=$(dirname -- "$resolv")
    mkdir -p -- "$dir"
    if [[ -f "$resolv" ]]; then
        search=$(sed -n 's/^[[:space:]]*search[[:space:]]\{1,\}\([^[:cntrl:]]*\)$/\1/p' "$resolv" | head -n 1)
        if [[ ! -f "$backup" ]] && ! grep -q '^# Managed by Proxmox Wi-Fi Edition' "$resolv" 2>/dev/null; then
            cp -p -- "$resolv" "$backup" 2>/dev/null || true
            chmod 644 "$backup" 2>/dev/null || true
        fi
    fi
    tmp=$(mktemp "$dir/.pwe-resolv.XXXXXX")
    {
        printf '# Managed by Proxmox Wi-Fi Edition (host wireless DNS).\n'
        printf '# Static backup: /etc/resolv.conf.pve-static\n'
        [[ -n "${search// /}" ]] && printf 'search %s\n' "$search"
        dns_list=$(hn_dns_lines "$dns")
        while IFS= read -r line; do
            [[ -n "$line" ]] && printf 'nameserver %s\n' "$line"
        done <<<"$dns_list"
    } >"$tmp"
    chmod 644 "$tmp"
    if [[ -f "$resolv" ]] && cmp -s "$tmp" "$resolv"; then
        rm -f -- "$tmp"
        chmod 644 "$resolv"
        return 0
    fi
    mv -f -- "$tmp" "$resolv"
}

# Back up the pre-Wi-Fi resolv.conf once (for DHCP hooks / manual recovery).
hn_backup_resolv_conf() { # <resolv-file> <backup-file>
    local resolv=$1 backup=$2
    [[ -f "$resolv" && ! -f "$backup" ]] || return 0
    grep -q '^# Managed by Proxmox Wi-Fi Edition' "$resolv" 2>/dev/null && return 0
    cp -p -- "$resolv" "$backup" 2>/dev/null || true
    chmod 644 "$backup" 2>/dev/null || true
}
