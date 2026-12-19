#!/usr/bin/env bash
# Provision persistent host Wi-Fi configuration for normal Debian/Ubuntu hosts.
#
# Supports NetworkManager, netplan, and ifupdown. Wi-Fi is configured as a host
# client connection; no Proxmox bridge/guest networking is created. Writes
# backend config, non-secret /etc/pwe-wifi/host.env, recovery/verify scripts
# and systemd units under --root (default /), then activates the backend unless
# --no-activate is given.
#
# Usage:
#   pwe-distro-net-apply.sh --iface IFACE --ssid SSID \
#       (--psk-file FILE | --open) [--backend auto|networkmanager|netplan|ifupdown] \
#       [--method dhcp|static] [--cidr IP/PREFIX] [--gateway IP] [--dns IP[,IP...]] \
#       [--root DIR] [--no-activate] [--help]
#   pwe-distro-net-apply.sh --remove [--backend auto|...] [--root DIR] [--no-activate]

set -Eeuo pipefail
umask 022

ROOT=/
BACKEND=auto
IFACE=''
SSID=''
PSK_FILE=''
OPEN=0
METHOD=dhcp
CIDR=''
GATEWAY=''
DNS=''
NO_ACTIVATE=0
REMOVE=0
CONNECTION_NAME=pwe-wifi

log() { printf 'pwe-distro-net: %s\n' "$*" >&2; }
die() { printf 'pwe-distro-net: error: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^$/p' "$0"
}

while (($#)); do
    case "$1" in
        --root) [[ $# -ge 2 ]] || die "--root needs a directory"; ROOT=$2; shift 2 ;;
        --backend) [[ $# -ge 2 ]] || die "--backend needs a value"; BACKEND=$2; shift 2 ;;
        --iface) [[ $# -ge 2 ]] || die "--iface needs a value"; IFACE=$2; shift 2 ;;
        --ssid) [[ $# -ge 2 ]] || die "--ssid needs a value"; SSID=$2; shift 2 ;;
        --psk-file) [[ $# -ge 2 ]] || die "--psk-file needs a file"; PSK_FILE=$2; shift 2 ;;
        --open) OPEN=1; shift ;;
        --method) [[ $# -ge 2 ]] || die "--method needs dhcp or static"; METHOD=$2; shift 2 ;;
        --cidr) [[ $# -ge 2 ]] || die "--cidr needs a value"; CIDR=$2; shift 2 ;;
        --gateway) [[ $# -ge 2 ]] || die "--gateway needs a value"; GATEWAY=$2; shift 2 ;;
        --dns) [[ $# -ge 2 ]] || die "--dns needs a value"; DNS=$2; shift 2 ;;
        --no-activate) NO_ACTIVATE=1; shift ;;
        --remove) REMOVE=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

ROOT=$(realpath -m "$ROOT")
[[ -d "$ROOT" ]] || die "root directory does not exist: $ROOT"
ROOT_PREFIX=${ROOT%/}

case "$METHOD" in dhcp|static) ;; *) die "--method must be dhcp or static" ;; esac

is_ipv4() {
    local ip=$1 octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    # shellcheck disable=SC2206
    local parts=($ip)
    for octet in "${parts[@]}"; do ((octet <= 255)) || return 1; done
}

ipv4_to_int() {
    local ip=$1 a b c d
    IFS=. read -r a b c d <<<"$ip"
    printf '%u\n' $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

validate_cidr() {
    local cidr=$1 ip prefix ip_int block network broadcast
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "invalid static CIDR '$cidr'"
    ip=${cidr%/*}
    prefix=${cidr#*/}
    is_ipv4 "$ip" || die "invalid IPv4 address in --cidr '$cidr'"
    ((prefix > 0 && prefix < 32)) || die "static --cidr prefix must be /1../30"
    ip_int=$(ipv4_to_int "$ip")
    block=$((1 << (32 - prefix)))
    network=$((ip_int - (ip_int % block)))
    broadcast=$((network + block - 1))
    ((ip_int != network && ip_int != broadcast)) || die "static --cidr must be a host address (not network/broadcast)"
}

validate_dns_list() {
    local dns=$1 item
    [[ -z "$dns" ]] && return 0
    local IFS=','
    # shellcheck disable=SC2206
    local items=($dns)
    for item in "${items[@]}"; do
        item=${item// /}
        [[ -n "$item" ]] || continue
        is_ipv4 "$item" || die "invalid DNS address '$item'"
    done
}

validate_ssid() {
    [[ -n "$SSID" && ${#SSID} -le 32 && "$SSID" != *[[:cntrl:]]* ]] \
        || die "SSID must be 1-32 bytes with no control characters"
}

validate_psk() {
    local psk=$1
    [[ -n "$psk" && "$psk" != *[[:cntrl:]]* ]] || die "WPA2 passphrase contains control characters or is empty"
    if [[ "$psk" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        return 0
    fi
    ((${#psk} >= 8 && ${#psk} <= 63)) \
        || die "WPA2 passphrase must be 8-63 printable characters or 64 hex characters"
}

check_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found for $BACKEND activation: $1"
}

detect_backend() {
    local os_id=''
    if [[ -r "${ROOT_PREFIX}/etc/os-release" ]]; then
        os_id=$(awk -F= '$1 == "ID" { gsub(/"/, "", $2); print $2; exit }' "${ROOT_PREFIX}/etc/os-release")
    fi

    if [[ "$os_id" == ubuntu ]] && command -v netplan >/dev/null 2>&1; then
        printf 'netplan\n'
        return 0
    fi
    if command -v nmcli >/dev/null 2>&1; then
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
            printf 'networkmanager\n'
            return 0
        fi
        if nmcli -t -f RUNNING general status 2>/dev/null | grep -qx 'running'; then
            printf 'networkmanager\n'
            return 0
        fi
    fi
    if command -v netplan >/dev/null 2>&1; then
        printf 'netplan\n'
        return 0
    fi
    if command -v ifup >/dev/null 2>&1 && [[ -e "${ROOT_PREFIX}/etc/network/interfaces" ]]; then
        printf 'ifupdown\n'
        return 0
    fi
    if command -v nmcli >/dev/null 2>&1; then
        printf 'networkmanager\n'
        return 0
    fi
    if command -v ifup >/dev/null 2>&1; then
        printf 'ifupdown\n'
        return 0
    fi
    return 1
}

HOSTENV="${ROOT_PREFIX}/etc/pwe-wifi/host.env"

read_hostenv_var() { # <var>
    local var=$1 file="$HOSTENV" value
    [[ -r "$file" ]] || return 1
    value=$(awk -F= -v k="$var" '$1 == k { v=$2; gsub(/^["\047]|["\047]$/, "", v); gsub(/\\047/, "\047", v); print v; exit }' "$file")
    [[ -n "$value" ]] || return 1
    printf '%s\n' "$value"
}

if [[ "$BACKEND" == auto ]]; then
    if [[ "$REMOVE" == 1 && -r "$HOSTENV" ]]; then
        detected=$(read_hostenv_var PWE_DISTRO_NET_BACKEND || true)
        if [[ "$detected" == networkmanager || "$detected" == netplan || "$detected" == ifupdown ]]; then
            BACKEND=$detected
        else
            BACKEND=$(detect_backend) || die "no supported network backend detected (networkmanager/netplan/ifupdown)"
        fi
    else
        BACKEND=$(detect_backend) || die "no supported network backend detected (networkmanager/netplan/ifupdown); pass --backend explicitly"
    fi
fi
case "$BACKEND" in networkmanager|netplan|ifupdown) ;; *) die "unsupported backend '$BACKEND' (expected networkmanager, netplan, or ifupdown)" ;; esac

write_hostenv() {
    mkdir -p "${ROOT_PREFIX}/etc/pwe-wifi"
    chmod 755 "${ROOT_PREFIX}/etc/pwe-wifi"
    {
        printf '# Generated by pwe-distro-net-apply (non-secret metadata)\n'
        printf 'PWE_DISTRO_NET_BACKEND=%q\n' "$BACKEND"
        printf 'PWE_DISTRO_NET_CONNECTION=%q\n' "$CONNECTION_NAME"
        printf 'PWE_DISTRO_WIFI_IFACE=%q\n' "$IFACE"
        printf 'PWE_DISTRO_WIFI_SSID=%q\n' "$SSID"
        printf 'PWE_DISTRO_WIFI_METHOD=%q\n' "$METHOD"
    } >"$HOSTENV"
    chmod 644 "$HOSTENV"
}

write_runtime() {
    local sbin="${ROOT_PREFIX}/usr/local/sbin"
    local sysd="${ROOT_PREFIX}/etc/systemd/system"
    local wants="${sysd}/multi-user.target.wants"
    mkdir -p "$sbin" "$sysd" "$wants"

    cat >"$sbin/pwe-wifi-recover" <<'EOF'
#!/usr/bin/env bash
# Reconnect the configured Wi-Fi profile using the detected normal-distro backend.
set -u
if [ -r /etc/pwe-wifi/host.env ]; then
    # shellcheck source=/dev/null
    . /etc/pwe-wifi/host.env
fi
case "${PWE_DISTRO_NET_BACKEND:-}" in
    networkmanager)
        exec nmcli connection up id "${PWE_DISTRO_NET_CONNECTION:-pwe-wifi}"
        ;;
    netplan)
        exec netplan apply
        ;;
    ifupdown)
        ifdown "${PWE_DISTRO_WIFI_IFACE:-}" >/dev/null 2>&1 || true
        exec ifup "${PWE_DISTRO_WIFI_IFACE:-}"
        ;;
    *)
        echo "pwe-wifi-recover: unknown or missing backend in /etc/pwe-wifi/host.env" >&2
        exit 1
        ;;
esac
EOF
    chmod 755 "$sbin/pwe-wifi-recover"

    cat >"$sbin/pwe-wifi-verify" <<'EOF'
#!/usr/bin/env bash
# Record Wi-Fi interface/IP status under /run/pwe-wifi/host-status.env.
set -u
if [ -r /etc/pwe-wifi/host.env ]; then
    # shellcheck source=/dev/null
    . /etc/pwe-wifi/host.env
fi
iface=${PWE_DISTRO_WIFI_IFACE:-}
ipaddr=''
state=unknown
if [ -n "$iface" ] && [ -r "/sys/class/net/$iface/operstate" ]; then
    state=$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || printf unknown)
fi
if [ -n "$iface" ]; then
    ipaddr=$(ip -4 -o addr show dev "$iface" 2>/dev/null |
        awk '$3 == "inet" { split($4, a, "/"); print a[1]; exit }')
fi
status=down
[ -n "$ipaddr" ] && status=ok
mkdir -p /run/pwe-wifi 2>/dev/null || true
{
    printf 'status=%s\n' "$status"
    printf 'interface=%s\n' "$iface"
    printf 'operstate=%s\n' "$state"
    printf 'ipv4=%s\n' "$ipaddr"
} >/run/pwe-wifi/host-status.env 2>/dev/null || true
[ "$status" = ok ]
EOF
    chmod 755 "$sbin/pwe-wifi-verify"

    cat >"$sysd/pwe-wifi-recover.service" <<'EOF'
[Unit]
Description=Reconnect configured Wi-Fi (pwe-distro-net)
Wants=network.target
After=network.target NetworkManager.service systemd-networkd.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pwe-wifi-recover
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$sysd/pwe-wifi-recover.service"

    cat >"$sysd/pwe-wifi-verify.service" <<'EOF'
[Unit]
Description=Verify Wi-Fi link and record status (pwe-distro-net)
After=pwe-wifi-recover.service
Wants=pwe-wifi-recover.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pwe-wifi-verify

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$sysd/pwe-wifi-verify.service"
    ln -sfn /etc/systemd/system/pwe-wifi-recover.service "$wants/pwe-wifi-recover.service"
    ln -sfn /etc/systemd/system/pwe-wifi-verify.service "$wants/pwe-wifi-verify.service"
}

remove_runtime() {
    local sbin="${ROOT_PREFIX}/usr/local/sbin"
    local sysd="${ROOT_PREFIX}/etc/systemd/system"
    rm -f "$sbin/pwe-wifi-recover" "$sbin/pwe-wifi-verify"
    rm -f "$sysd/pwe-wifi-recover.service" "$sysd/pwe-wifi-verify.service"
    rm -f "$sysd/multi-user.target.wants/pwe-wifi-recover.service" \
          "$sysd/multi-user.target.wants/pwe-wifi-verify.service"
    rm -f "$HOSTENV"
    rmdir "${ROOT_PREFIX}/etc/pwe-wifi" 2>/dev/null || true
}

# --- value escaping helpers ------------------------------------------------
ifupdown_escape() {
    local v=$1
    v=${v//\\/\\\\}
    v=${v//\"/\\\"}
    printf '%s' "$v"
}
yaml_escape() {
    local v=$1
    v=${v//\\/\\\\}
    v=${v//\"/\\\"}
    printf '%s' "$v"
}
nm_escape() {
    local v=$1
    v=${v//\\/\\\\}
    printf '%s' "$v"
}

# --- NetworkManager ---------------------------------------------------------
render_networkmanager() {
    local dir="${ROOT_PREFIX}/etc/NetworkManager/system-connections"
    local file="$dir/pwe-wifi.nmconnection"
    local nm_ssid nm_psk dns_nm=''
    nm_ssid=$(nm_escape "$SSID")
    nm_psk=''
    [[ "$OPEN" == 1 ]] || nm_psk=$(nm_escape "$PSK")
    if [[ "$METHOD" == static ]]; then
        local addr1="$CIDR"
        [[ -n "$GATEWAY" ]] && addr1="${CIDR},${GATEWAY}"
        if [[ -n "$DNS" ]]; then
            dns_nm=$(printf '%s' "$DNS" | tr -d ' ' | sed 's/,/;/g;s/$/;/')
        fi
    fi
    mkdir -p "$dir"
    chmod 755 "$dir" 2>/dev/null || true
    {
        printf '# Generated by pwe-distro-net-apply\n'
        printf '[connection]\n'
        printf 'id=%s\n' "$CONNECTION_NAME"
        printf 'uuid=c0ffee00-0000-4000-8000-000000000001\n'
        printf 'type=wifi\n'
        printf 'interface-name=%s\n' "$IFACE"
        printf 'autoconnect=true\n'
        printf 'autoconnect-priority=100\n\n'
        printf '[wifi]\n'
        printf 'mode=infrastructure\n'
        printf 'ssid=%s\n\n' "$nm_ssid"
        if [[ "$OPEN" != 1 ]]; then
            printf '[wifi-security]\n'
            printf 'key-mgmt=wpa-psk\n'
            printf 'psk=%s\n\n' "$nm_psk"
        fi
        printf '[ipv4]\n'
        if [[ "$METHOD" == static ]]; then
            printf 'method=manual\n'
            printf 'address1=%s\n' "$addr1"
            [[ -n "$dns_nm" ]] && printf 'dns=%s\n' "$dns_nm"
        else
            printf 'method=auto\n'
        fi
        printf '\n[ipv6]\nmethod=auto\n'
    } >"$file"
    chmod 600 "$file"
}

activate_networkmanager() {
    check_cmd nmcli
    nmcli connection reload
    nmcli connection up id "$CONNECTION_NAME"
}

remove_networkmanager() {
    rm -f "${ROOT_PREFIX}/etc/NetworkManager/system-connections/pwe-wifi.nmconnection"
    if [[ "$NO_ACTIVATE" == 0 ]]; then
        command -v nmcli >/dev/null 2>&1 || return 0
        nmcli connection delete id "$CONNECTION_NAME" >/dev/null 2>&1 || true
        nmcli connection reload >/dev/null 2>&1 || true
    fi
}

# --- netplan ----------------------------------------------------------------
render_netplan() {
    local dir="${ROOT_PREFIX}/etc/netplan"
    local file="$dir/90-pwe-wifi.yaml"
    local ssid_yaml psk_yaml dns_yaml=''
    ssid_yaml=$(yaml_escape "$SSID")
    psk_yaml=''
    [[ "$OPEN" == 1 ]] || psk_yaml=$(yaml_escape "$PSK")
    if [[ -n "$DNS" ]]; then
        dns_yaml=$(printf '%s' "$DNS" | tr -d ' ' | awk -F, '{ for (i=1;i<=NF;i++) printf "%s\"%s\"", (i>1?", ":""), $i }')
    fi
    mkdir -p "$dir"
    chmod 755 "$dir" 2>/dev/null || true
    {
        printf '# Generated by pwe-distro-net-apply\n'
        printf 'network:\n'
        printf '  version: 2\n'
        printf '  wifis:\n'
        printf '    %s:\n' "$IFACE"
        if [[ "$METHOD" == static ]]; then
            printf '      dhcp4: false\n'
            printf '      addresses: ["%s"]\n' "$CIDR"
            if [[ -n "$GATEWAY" ]]; then
                printf '      routes:\n'
                printf '        - to: "default"\n'
                printf '          via: "%s"\n' "$GATEWAY"
            fi
            if [[ -n "$dns_yaml" ]]; then
                printf '      nameservers:\n'
                printf '        addresses: [%s]\n' "$dns_yaml"
            fi
        else
            printf '      dhcp4: true\n'
        fi
        printf '      access-points:\n'
        if [[ "$OPEN" == 1 ]]; then
            printf '        "%s": {}\n' "$ssid_yaml"
        else
            printf '        "%s":\n' "$ssid_yaml"
            printf '          password: "%s"\n' "$psk_yaml"
        fi
    } >"$file"
    chmod 600 "$file"
}

activate_netplan() {
    check_cmd netplan
    netplan apply
}

remove_netplan() {
    rm -f "${ROOT_PREFIX}/etc/netplan/90-pwe-wifi.yaml"
    if [[ "$NO_ACTIVATE" == 0 ]] && command -v netplan >/dev/null 2>&1; then
        netplan apply >/dev/null 2>&1 || true
    fi
}

# --- ifupdown ---------------------------------------------------------------
render_ifupdown() {
    local dir="${ROOT_PREFIX}/etc/network/interfaces.d"
    local file="$dir/pwe-wifi"
    local main="${ROOT_PREFIX}/etc/network/interfaces"
    local ssid_esc psk_hash=''
    ssid_esc=$(ifupdown_escape "$SSID")
    if [[ "$OPEN" != 1 ]]; then
        if [[ "$PSK" =~ ^[0-9A-Fa-f]{64}$ ]]; then
            psk_hash=${PSK,,}
        else
            command -v wpa_passphrase >/dev/null 2>&1 \
                || die "wpa_passphrase is required to hash the PSK for the ifupdown backend"
            psk_hash=$(printf '%s\n' "$PSK" | wpa_passphrase "$SSID" 2>/dev/null |
                sed -n 's/^[[:space:]]*psk=\([0-9A-Fa-f]\{64\}\).*/\1/p' | head -n1)
            [[ -n "$psk_hash" ]] || die "failed to derive WPA PSK hash with wpa_passphrase"
        fi
    fi
    mkdir -p "$dir"
    chmod 755 "$dir" 2>/dev/null || true
    {
        printf '# Generated by pwe-distro-net-apply\n'
        printf 'auto %s\n' "$IFACE"
        if [[ "$METHOD" == static ]]; then
            printf 'iface %s inet static\n' "$IFACE"
            printf '    address %s\n' "$CIDR"
            [[ -n "$GATEWAY" ]] && printf '    gateway %s\n' "$GATEWAY"
            [[ -n "$DNS" ]] && printf '    dns-nameservers %s\n' "${DNS//,/ }"
        else
            printf 'iface %s inet dhcp\n' "$IFACE"
        fi
        printf '    wpa-ssid "%s"\n' "$ssid_esc"
        if [[ "$OPEN" == 1 ]]; then
            printf '    wpa-key-mgmt NONE\n'
        else
            printf '    wpa-key-mgmt WPA-PSK\n'
            printf '    wpa-proto RSN\n'
            printf '    wpa-pairwise CCMP\n'
            printf '    wpa-group CCMP\n'
            printf '    wpa-psk "%s"\n' "$psk_hash"
        fi
        printf '    wpa-scan-ssid 1\n'
    } >"$file"
    chmod 600 "$file"

    if [[ ! -e "$main" ]]; then
        mkdir -p "${ROOT_PREFIX}/etc/network"
        printf 'source /etc/network/interfaces.d/*\n' >"$main"
        chmod 644 "$main"
    elif ! grep -Eq '^[[:space:]]*(source|source-directory)[[:space:]]+/etc/network/interfaces\.d' "$main"; then
        local mode
        mode=$(stat -c %a "$main")
        [[ -s "$main" && "$(tail -c 1 "$main" | wc -l)" -eq 0 ]] && printf '\n' >>"$main"
        {
            printf '\n# pwe-wifi: include interfaces.d drop-ins\n'
            printf 'source /etc/network/interfaces.d/*\n'
        } >>"$main"
        chmod "$mode" "$main"
    fi
}

activate_ifupdown() {
    check_cmd ifup
    ifdown "$IFACE" >/dev/null 2>&1 || true
    ifup "$IFACE"
}

remove_ifupdown() {
    if [[ "$NO_ACTIVATE" == 0 ]] && command -v ifdown >/dev/null 2>&1; then
        ifdown "$IFACE" >/dev/null 2>&1 || true
    fi
    rm -f "${ROOT_PREFIX}/etc/network/interfaces.d/pwe-wifi"
}

if [[ "$REMOVE" == 1 ]]; then
    if [[ -z "$IFACE" && -r "$HOSTENV" ]]; then
        IFACE=$(read_hostenv_var PWE_DISTRO_WIFI_IFACE || true)
    fi
    if [[ "$BACKEND" == auto ]]; then
        die "could not determine backend for --remove"
    fi
    case "$BACKEND" in
        networkmanager) remove_networkmanager ;;
        netplan) remove_netplan ;;
        ifupdown) remove_ifupdown ;;
    esac
    remove_runtime
    if [[ "$NO_ACTIVATE" == 0 ]] && command -v systemctl >/dev/null 2>&1 && [[ -z "$ROOT_PREFIX" ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    log "removed $BACKEND configuration"
    exit 0
fi

[[ -n "$IFACE" ]] || die "--iface is required"
[[ "$IFACE" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || die "invalid interface name '$IFACE'"
validate_ssid
if [[ "$OPEN" == 1 ]]; then
    [[ -z "$PSK_FILE" ]] || die "--open cannot be combined with --psk-file"
    PSK=''
else
    [[ -n "$PSK_FILE" && -r "$PSK_FILE" ]] || die "--psk-file is required for secured Wi-Fi (or pass --open)"
    PSK=''
    IFS= read -r PSK <"$PSK_FILE" || true
    PSK=${PSK%$'\r'}
    validate_psk "$PSK"
fi
if [[ "$METHOD" == static ]]; then
    [[ -n "$CIDR" ]] || die "--method static requires --cidr IP/PREFIX"
    validate_cidr "$CIDR"
    [[ -z "$GATEWAY" ]] || is_ipv4 "$GATEWAY" || die "invalid gateway '$GATEWAY'"
    validate_dns_list "$DNS"
fi

if [[ "$NO_ACTIVATE" == 0 ]]; then
    case "$BACKEND" in
        networkmanager) check_cmd nmcli ;;
        netplan) check_cmd netplan ;;
        ifupdown)
            check_cmd ifup
            check_cmd ifdown
            [[ "$OPEN" == 1 || "$PSK" =~ ^[0-9A-Fa-f]{64}$ ]] || check_cmd wpa_passphrase
            ;;
    esac
fi

log "writing $BACKEND Wi-Fi config for $IFACE ssid='$SSID' method=$METHOD (root=$ROOT)"
case "$BACKEND" in
    networkmanager) render_networkmanager ;;
    netplan) render_netplan ;;
    ifupdown) render_ifupdown ;;
esac
write_hostenv
write_runtime

if [[ "$NO_ACTIVATE" == 0 ]]; then
    log "activating $BACKEND"
    case "$BACKEND" in
        networkmanager) activate_networkmanager ;;
        netplan) activate_netplan ;;
        ifupdown) activate_ifupdown ;;
    esac
    if command -v systemctl >/dev/null 2>&1 && [[ -z "$ROOT_PREFIX" ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable pwe-wifi-recover.service pwe-wifi-verify.service >/dev/null 2>&1 || true
    fi
fi
log "applied backend=$BACKEND iface=$IFACE ssid='$SSID' method=$METHOD"
