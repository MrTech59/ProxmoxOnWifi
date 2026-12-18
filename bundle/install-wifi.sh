#!/usr/bin/env bash
# Proxmox Wi-Fi Edition — offline host bundle installer.
#
# Runs on an installed Proxmox VE 9.3-1 host (kernel 7.0.14-30-pve) whose
# network was installed over Ethernet. Everything (wl.ko, pinned .debs,
# userspace tools, firmware regulatory data, host/guest networking scripts)
# comes from this bundle; no network access is required.
#
# Usage:
#   sudo bash install.sh [options]
#
# Common:
#   sudo bash install.sh                          # interactive scan + prompts
#   sudo bash install.sh --ssid HomeWiFi          # prompts for passphrase
#   sudo bash install.sh --ssid HomeWiFi --psk-file /root/wifi.psk
#   sudo bash install.sh --ssid HomeWiFi --psk-stdin < /root/wifi.psk
#   sudo bash install.sh --ssid HomeWiFi --open
#   sudo bash install.sh --ssid HomeWiFi --method static --cidr 192.168.1.50/24 \
#        --gateway 192.168.1.1 --dns 192.168.1.1
#
# Re-run after changing Wi-Fi settings:
#   sudo bash install.sh --skip-install --ssid NewWiFi --psk-file ...
#
# See README.md in this bundle for the full Mac mini 2014 procedure.

set -Eeuo pipefail
umask 022

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PAYLOAD_DIR="$BUNDLE_DIR/payload"
PAYLOAD_ENV="$PAYLOAD_DIR/live-files/usr/share/proxmox-wifi/share/pwe-wifi-payload.env"
WIFI_STAGE="$BUNDLE_DIR/wifi/bin/pwe-wifi-stage.sh"
HOSTNET_HOOK=/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh
GUESTNET_HOOK=/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh
STATE_DIR=/run/proxmox-wifi

SSID=''
PSK_FILE=''
PSK_STDIN=0
OPEN=0
IFACE=''
METHOD=dhcp
CIDR=''
GATEWAY=''
DNS=''
TIMEOUT=30
ROLE=auto
CANON_NAME=''
DHCP_DNS=0
GUEST_NET=1
GUEST_DHCP=1
GUEST_BRIDGE=''
GUEST_CIDR=''
GUEST_DNS=''
SKIP_INSTALL=0
INSTALL_ONLY=0
NO_ACTIVATE=0
LOG_DIR_OPT=''

# Populated for the run-result summary written on exit.
LOG_DIR=''
LOG_FILE=''
RUN_KVER=''
WIFI_ROLE=''
CANON_IFACE=''
KERNEL_IFACE=''
r_ssid=''
r_method=''
ACTIVATED=0
WIFI_UP=0

log() { printf '[pwe-bundle] %s\n' "$*" >&2; }
warn() { printf '[pwe-bundle] warning: %s\n' "$*" >&2; }
die() { printf '[pwe-bundle] error: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^$/p' "$0"
    cat <<'EOF'

Options:
  --ssid SSID             Wireless network name (prompted if omitted).
  --psk-file FILE         File containing the WPA2 passphrase ('-' = stdin).
  --psk-stdin             Read the WPA2 passphrase from stdin.
  --open                  Allow an open (unencrypted) network.
  --iface IFACE           Wireless interface to use (auto-detected when one exists).
  --method dhcp|static    IPv4 method for the Wi-Fi interface (default: dhcp).
  --cidr CIDR             Static IPv4 CIDR, e.g. 192.168.1.50/24 (static only).
  --gateway IP            Static IPv4 gateway (static only).
  --dns IP[,IP...]        Static DNS servers (static only).
  --timeout SEC           Association/DHCP timeout in seconds (default: 30).
  --role auto|mngmt|uplink
                          Wi-Fi role. auto (default) uses uplink when an Ethernet
                          management stanza exists in /etc/network/interfaces, else
                          mngmt. uplink keeps Ethernet management and adds Wi-Fi as
                          an auxiliary path. mngmt writes Wi-Fi as management.
  --canon-name NAME       Force the persistent interface name (default: wlanN).
  --dhcp-dns              For uplink DHCP: let the Wi-Fi lease manage resolv.conf.
  --no-guest-net          Do not provision the routed/NAT guest bridge (vmbr100).
  --guest-no-dhcp         Provision the guest bridge/NAT without guest DHCP.
  --guest-bridge NAME     Guest bridge name (default: vmbr100).
  --guest-cidr CIDR       Guest subnet (default: 10.10.10.0/24).
  --guest-dns IP          DNS advertised to guests via DHCP (default: host resolver).
  --install-only          Install packages/driver/payload and stop.
  --skip-install          Skip package/driver install; only connect and persist.
  --no-activate           Write persistent config but do not ifreload/start units.
  --log-dir DIR           Write the run log and install-result.txt into DIR
                          (default: <bundle>/logs when writable — e.g. the USB
                          drive — else /var/log).
  --help                  Show this help.
EOF
}

while (($#)); do
    case "$1" in
        --ssid) SSID=$2; shift 2 ;;
        --psk-file) PSK_FILE=$2; shift 2 ;;
        --psk-stdin) PSK_STDIN=1; shift ;;
        --open) OPEN=1; shift ;;
        --iface) IFACE=$2; shift 2 ;;
        --method) METHOD=$2; shift 2 ;;
        --cidr) CIDR=$2; shift 2 ;;
        --gateway) GATEWAY=$2; shift 2 ;;
        --dns) DNS=$2; shift 2 ;;
        --timeout) TIMEOUT=$2; shift 2 ;;
        --role) ROLE=$2; shift 2 ;;
        --canon-name) CANON_NAME=$2; shift 2 ;;
        --dhcp-dns) DHCP_DNS=1; shift ;;
        --no-guest-net) GUEST_NET=0; shift ;;
        --guest-no-dhcp) GUEST_DHCP=0; shift ;;
        --guest-bridge) GUEST_BRIDGE=$2; shift 2 ;;
        --guest-cidr) GUEST_CIDR=$2; shift 2 ;;
        --guest-dns) GUEST_DNS=$2; shift 2 ;;
        --install-only) INSTALL_ONLY=1; shift ;;
        --skip-install) SKIP_INSTALL=1; shift ;;
        --no-activate) NO_ACTIVATE=1; shift ;;
        --log-dir) LOG_DIR_OPT=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

[[ "$METHOD" == dhcp || "$METHOD" == static ]] || die "--method must be dhcp or static"
[[ "$TIMEOUT" =~ ^[0-9]+$ && "$TIMEOUT" -gt 0 ]] || die "--timeout must be a positive integer"
case "$ROLE" in auto|mngmt|uplink) ;; *) die "--role must be auto, mngmt, or uplink" ;; esac
if [[ "$METHOD" == static ]]; then
    [[ -n "$CIDR" ]] || die "--method static requires --cidr IP/PREFIX (e.g. 192.168.1.50/24)"
fi
if [[ "$OPEN" == 1 && ( -n "$PSK_FILE" || "$PSK_STDIN" == 1 ) ]]; then
    die "--open cannot be combined with a passphrase source"
fi

# ---------------------------------------------------------------------------
# Logging: transcript + run result next to the bundle (USB drive) when writable
# ---------------------------------------------------------------------------
write_run_result() {
    local rc=$? when summary_dir out host
    trap - EXIT
    set +e
    when=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    host=$(uname -n 2>/dev/null || true)
    summary_dir=${LOG_DIR:-/var/log}
    out="$summary_dir/install-result.txt"
    if [[ -n "$LOG_FILE" ]]; then
        {
            printf '\n[pwe-bundle] finished %s (exit=%s)\n' "$when" "$rc"
            printf '[pwe-bundle] log: %s\n' "$LOG_FILE"
        } >>"$LOG_FILE" 2>/dev/null
    fi
    if [[ -d "$summary_dir" && -w "$summary_dir" ]]; then
        {
            printf 'finished=%s\n' "$when"
            printf 'exit_code=%s\n' "$rc"
            printf 'hostname=%s\n' "$host"
            printf 'kernel=%s\n' "${RUN_KVER:-unknown}"
            printf 'bundle=%s\n' "$BUNDLE_DIR"
            printf 'log=%s\n' "${LOG_FILE:-console-only}"
            printf 'role=%s\n' "${WIFI_ROLE:-}"
            printf 'interface=%s\n' "${CANON_IFACE:-}"
            printf 'kernel_interface=%s\n' "${KERNEL_IFACE:-}"
            printf 'ssid=%s\n' "${r_ssid:-}"
            printf 'method=%s\n' "${r_method:-}"
            printf 'activated=%s\n' "${ACTIVATED:-0}"
            printf 'wifi_verified=%s\n' "${WIFI_UP:-0}"
            printf 'guest_net=%s\n' "${GUEST_NET:-0}"
            printf 'guest_dhcp=%s\n' "${GUEST_DHCP:-0}"
        } >"$out.tmp" 2>/dev/null && mv -f "$out.tmp" "$out" 2>/dev/null
    fi
    if [[ -n "$LOG_FILE" && "$LOG_FILE" != /var/log/proxmox-wifi-install.log ]]; then
        cp -f "$LOG_FILE" /var/log/proxmox-wifi-install.log 2>/dev/null || true
        cp -f "$out" /var/log/proxmox-wifi-install-result.txt 2>/dev/null || true
    fi
    sync 2>/dev/null || true
}

setup_logging() {
    local dir
    if [[ -n "$LOG_DIR_OPT" ]]; then
        dir=$LOG_DIR_OPT
        mkdir -p "$dir" 2>/dev/null || return 1
    elif mkdir -p "$BUNDLE_DIR/logs" 2>/dev/null && [[ -w "$BUNDLE_DIR/logs" ]]; then
        dir="$BUNDLE_DIR/logs"
    elif mkdir -p /var/log 2>/dev/null && [[ -w /var/log ]]; then
        dir=/var/log
    else
        return 1
    fi
    LOG_DIR=$dir
    LOG_FILE="$dir/install-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
    : >>"$LOG_FILE" 2>/dev/null || return 1
    return 0
}

if setup_logging && command -v tee >/dev/null 2>&1; then
    exec > >(tee -a -- "$LOG_FILE") 2>&1
    trap write_run_result EXIT
    log "started: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    log "bundle: $BUNDLE_DIR"
    log "log: $LOG_FILE (summary: $LOG_DIR/install-result.txt)"
else
    [[ -z "$LOG_DIR_OPT" ]] || printf '[pwe-bundle] warning: cannot write log dir %s; logging to console only\n' "$LOG_DIR_OPT" >&2
    LOG_DIR=''
    LOG_FILE=''
    trap write_run_result EXIT
fi

# ---------------------------------------------------------------------------
# Phase 0: preflight (root, bundle checksums, kernel, tools)
# ---------------------------------------------------------------------------
[[ ${EUID:-$(id -u)} -eq 0 ]] || die "run as root: sudo bash install.sh ..."

for tool in sha256sum dpkg dpkg-deb dpkg-query install perl modprobe depmod mktemp; do
    command -v "$tool" >/dev/null 2>&1 || die "required command not found: $tool"
done

[[ -f "$BUNDLE_DIR/SHA256SUMS" ]] || die "bundle SHA256SUMS missing: $BUNDLE_DIR/SHA256SUMS"
[[ -f "$PAYLOAD_ENV" ]] || die "payload env missing: $PAYLOAD_ENV"
# shellcheck source=/dev/null
source "$PAYLOAD_ENV"

: "${PWE_KVER:?payload env missing PWE_KVER}"
: "${PWE_KARCH:?payload env missing PWE_KARCH}"
: "${PWE_INSTALLER_HOOK_PATH:?payload env missing PWE_INSTALLER_HOOK_PATH}"
: "${PWE_PAYLOAD_ENV_PATH:?payload env missing PWE_PAYLOAD_ENV_PATH}"

[[ "$PWE_KARCH" == amd64 ]] || die "this bundle targets $PWE_KARCH only (host: $(uname -m))"
[[ "$(uname -m)" == x86_64 ]] || die "this bundle targets amd64/x86_64 only (host: $(uname -m))"
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "dpkg architecture is not amd64"

log "verifying bundle checksums"
( cd "$BUNDLE_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "bundle checksum verification failed (re-copy the zip)"
( cd "$PAYLOAD_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "payload checksum verification failed"

RUN_KVER=$(uname -r)
if [[ "$RUN_KVER" != "$PWE_KVER" ]]; then
    if [[ -d "/lib/modules/$PWE_KVER" ]]; then
        die "running kernel is $RUN_KVER; this bundle targets $PWE_KVER. Reboot into $PWE_KVER (installed in /lib/modules) and re-run."
    fi
    die "running kernel is $RUN_KVER; this bundle targets $PWE_KVER and /lib/modules/$PWE_KVER is missing. Install the Proxmox VE 9.3-1 kernel first."
fi
[[ -f "/lib/modules/$PWE_KVER/kernel/net/wireless/cfg80211.ko" ]] \
    || die "kernel module tree lacks cfg80211.ko for $PWE_KVER: /lib/modules/$PWE_KVER/kernel/net/wireless/cfg80211.ko"

# ---------------------------------------------------------------------------
# Phase 1: offline package installation
# ---------------------------------------------------------------------------
# shellcheck disable=SC2034
declare -A CAND_VER=()
MISSING_DEPS=()

pkg_status() { # <name> -> "<Status>|<Version>" or empty
    dpkg-query -W -f='${Status}|${Version}' "$1" 2>/dev/null || true
}

pkg_installed() { # <name>
    local info
    info=$(pkg_status "$1")
    [[ "$info" == *" installed|"* ]]
}

pkg_installed_version() { # <name> -> version if installed
    local info
    info=$(pkg_status "$1")
    [[ "$info" == *" installed|"* ]] || return 1
    printf '%s\n' "${info#*|}"
}

constraint_satisfied() { # <version> <constraint>
    local ver=$1 c=$2 op cver
    c=${c#"${c%%[![:space:]]*}"}
    c=${c%"${c##*[![:space:]]}"}
    [[ -z "$c" ]] && return 0
    read -r op cver <<<"$c"
    case "$op" in
        '>='|'<='|'='|'>>'|'<<'|'>'|'<') ;;
        *) die "unexpected version constraint '$c' in package metadata" ;;
    esac
    dpkg --compare-versions "$ver" "$op" "$cver"
}

dep_clause_satisfied() { # <clause, e.g. "libc6 (>= 2.34) | musl">
    local clause=$1 alt name constraint info ver
    local re='^([a-z0-9][a-z0-9+.-]*)(:[a-z0-9]+)?([[:space:]]*\(([^)]*)\))?$'
    local -a alts=()
    IFS='|' read -r -a alts <<<"$clause"
    for alt in "${alts[@]}"; do
        alt=${alt#"${alt%%[![:space:]]*}"}
        alt=${alt%"${alt##*[![:space:]]}"}
        [[ "$alt" =~ $re ]] || continue
        name=${BASH_REMATCH[1]}
        constraint=${BASH_REMATCH[4]:-}
        if [[ -n "${CAND_VER[$name]:-}" ]]; then
            constraint_satisfied "${CAND_VER[$name]}" "$constraint" && return 0
        fi
        if ver=$(pkg_installed_version "$name"); then
            constraint_satisfied "$ver" "$constraint" && return 0
        fi
    done
    return 1
}

DEBS_TO_INSTALL=()

add_deb() { # <deb-path> <name> <version> <label>
    local deb=$1 name=$2 ver=$3 label=$4
    DEBS_TO_INSTALL+=("$deb")
    CAND_VER[$name]=$ver
    log "will install $label: $name $ver"
}

shopt -s nullglob
EXTRA_DEBS=("$BUNDLE_DIR"/extra-debs/*.deb)
shopt -u nullglob
for deb in "${EXTRA_DEBS[@]}"; do
    pkg=$(dpkg-deb -f "$deb" Package)
    ver=$(dpkg-deb -f "$deb" Version)
    [[ -n "$pkg" && -n "$ver" ]] || die "cannot read control fields from $deb"
    if pkg_installed "$pkg"; then
        continue
    fi
    add_deb "$deb" "$pkg" "$ver" "prerequisite"
done

[[ -f "$PAYLOAD_DIR/packages.tsv" ]] || die "payload packages.tsv missing"
while IFS=$'\t' read -r name ver _arch fn sha size; do
    [[ -n "$name" ]] || continue
    deb="$PAYLOAD_DIR/debs/$fn"
    [[ -f "$deb" ]] || die "payload package missing: $deb"
    actual_sha=$(sha256sum "$deb" | awk '{print $1}')
    actual_size=$(stat -c %s "$deb")
    [[ "$actual_sha" == "$sha" && "$actual_size" == "$size" ]] \
        || die "payload package hash/size mismatch: $fn"
    if ver_installed=$(pkg_installed_version "$name") && [[ "$ver_installed" == "$ver" ]]; then
        continue
    fi
    add_deb "$deb" "$name" "$ver" "pinned Wi-Fi package"
done <"$PAYLOAD_DIR/packages.tsv"

# Fail closed on unmet dependencies before touching dpkg state.
for deb in "${DEBS_TO_INSTALL[@]}"; do
    deb_pkg=$(dpkg-deb -f "$deb" Package)
    for field in Pre-Depends Depends; do
        deps=$(dpkg-deb -f "$deb" "$field" 2>/dev/null || true)
        [[ -n "$deps" ]] || continue
        deps=$(printf '%s' "$deps" | tr '\n' ' ')
        IFS=',' read -r -a clauses <<<"$deps"
        for clause in "${clauses[@]}"; do
            clause=${clause#"${clause%%[![:space:]]*}"}
            clause=${clause%"${clause##*[![:space:]]}"}
            [[ -n "$clause" ]] || continue
            if ! dep_clause_satisfied "$clause"; then
                MISSING_DEPS+=("$clause (needed by $deb_pkg)")
            fi
        done
    done
done
if (( ${#MISSING_DEPS[@]} > 0 )); then
    printf '[pwe-bundle] unmet dependencies not provided by this bundle:\n' >&2
    printf '  %s\n' "${MISSING_DEPS[@]}" >&2
    die "install the missing prerequisites (e.g. apt-get update && apt-get install -y <packages>) and re-run"
fi

if (( ${#DEBS_TO_INSTALL[@]} > 0 )); then
    log "installing ${#DEBS_TO_INSTALL[@]} package(s) offline"
    if ! DEBIAN_FRONTEND=noninteractive dpkg -i --force-confold --force-confdef "${DEBS_TO_INSTALL[@]}"; then
        dpkg --audit >&2 || true
        die "dpkg -i failed; fix the reported package problem and re-run"
    fi
else
    log "all required packages are already installed"
fi

# Verify the seven pinned Wi-Fi packages are installed at exact manifest versions.
while IFS=$'\t' read -r name ver _arch fn sha size; do
    [[ -n "$name" ]] || continue
    info=$(pkg_status "$name")
    [[ "$info" == "install ok installed|$ver" ]] \
        || die "package $name is not installed at the pinned version $ver (found: ${info:-missing})"
done <"$PAYLOAD_DIR/packages.tsv"
log "pinned Wi-Fi packages verified"

# ---------------------------------------------------------------------------
# Phase 2: driver + userspace payload + host/guest networking trees
# ---------------------------------------------------------------------------
install_tree() { # <src-dir> <dst-dir>
    local src=$1 dst=$2 rel mode
    while IFS= read -r -d '' rel; do
        rel=${rel#./}
        mode=644
        case "$rel" in
            bin/*.sh) mode=755 ;;
        esac
        install -D -m "$mode" "$src/$rel" "$dst/$rel"
    done < <(cd "$src" && find . -type f -print0)
}

if [[ "$SKIP_INSTALL" != 1 ]]; then
    log "installing persistent host/guest networking trees under /usr/share/proxmox-wifi"
    install_tree "$BUNDLE_DIR/host-net" /usr/share/proxmox-wifi/host-net
    install_tree "$BUNDLE_DIR/guest-net" /usr/share/proxmox-wifi/guest-net
    install -D -m 755 "$PAYLOAD_DIR/live-files/$PWE_INSTALLER_HOOK_PATH" "/$PWE_INSTALLER_HOOK_PATH"
    install -D -m 644 "$PAYLOAD_DIR/live-files/$PWE_PAYLOAD_ENV_PATH" "/$PWE_PAYLOAD_ENV_PATH"

    EMPTY_STATE=$(mktemp -d /run/pwe-empty-state.XXXXXX)
    if ! bash "/$PWE_INSTALLER_HOOK_PATH" \
        --target-root / \
        --payload-dir "$PAYLOAD_DIR" \
        --live-root / \
        --wifi-state-dir "$EMPTY_STATE"; then
        rm -rf "$EMPTY_STATE"
        die "Wi-Fi payload apply failed (see messages above)"
    fi
    rm -rf "$EMPTY_STATE"
    log "driver, firmware regulatory data, tools and depmod metadata installed"

    if [[ ! -x "$HOSTNET_HOOK" || ! -x "$GUESTNET_HOOK" ]]; then
        die "host/guest networking hooks are not executable: $HOSTNET_HOOK / $GUESTNET_HOOK"
    fi
fi

if [[ "$INSTALL_ONLY" == 1 ]]; then
    log "install-only complete. Re-run without --install-only (or with --skip-install) to connect Wi-Fi."
    exit 0
fi

if [[ "$METHOD" == dhcp ]] && ! command -v dhclient >/dev/null 2>&1; then
    die "dhclient not found (isc-dhcp-client is needed for DHCP); install it or re-run with --method static"
fi

# ---------------------------------------------------------------------------
# Phase 3: load wl, pick the interface, connect and record result.env
# ---------------------------------------------------------------------------
# A stock boot may already have bound the BCM4360 to the in-kernel bcma/b43/
# brcmfmac drivers. The payload blacklist prevents future loads; unload any
# currently loaded conflicting modules so wl can claim the device now.
for _pass in 1 2 3; do
    changed=0
    for mod in brcmfmac brcmsmac brcm80211 b43legacy b43 b44 bcma brcmutil ssb; do
        if awk '{print $1}' /proc/modules 2>/dev/null | grep -qx "$mod"; then
            if modprobe -r "$mod" >/dev/null 2>&1; then
                log "unloaded conflicting in-kernel module: $mod"
                changed=1
            fi
        fi
    done
    ((changed)) || break
done

log "loading Broadcom wl module"
if ! modprobe_out=$(modprobe wl 2>&1); then
    warn "modprobe wl failed: $modprobe_out"
    warn "check: dmesg | tail -30 ; ls -l /lib/modules/$PWE_KVER/updates/dkms/wl.ko"
    die "cannot load wl module (if a conflicting Broadcom module is still bound, reboot and re-run with --skip-install)"
fi
if command -v rfkill >/dev/null 2>&1; then
    rfkill unblock wifi >/dev/null 2>&1 || true
fi

WIFI_LINES=''
for _ in $(seq 1 20); do
    WIFI_LINES=$(bash "$WIFI_STAGE" detect --format tsv 2>/dev/null || true)
    [[ -n "$WIFI_LINES" ]] && break
    sleep 0.5
done
if [[ -z "$WIFI_LINES" ]]; then
    warn "no wireless interface appeared after modprobe wl"
    warn "diagnostics: lsmod | grep -E 'wl|cfg80211' ; dmesg | grep -iE 'wl|brcm' | tail -20"
    die "wireless interface not detected (if bcma/b43/brcmfmac is still loaded, reboot and re-run with --skip-install)"
fi

mapfile -t WIFI_IFACES < <(printf '%s\n' "$WIFI_LINES" | awk -F '\t' '{print $1}')
if [[ -n "$IFACE" ]]; then
    found=0
    for f in "${WIFI_IFACES[@]}"; do [[ "$f" == "$IFACE" ]] && found=1; done
    ((found)) || die "--iface '$IFACE' is not a detected wireless interface (${WIFI_IFACES[*]})"
elif (( ${#WIFI_IFACES[@]} == 1 )); then
    IFACE=${WIFI_IFACES[0]}
elif (( ${#WIFI_IFACES[@]} > 1 )); then
    die "multiple wireless interfaces detected (${WIFI_IFACES[*]}); pass --iface"
else
    die "wireless interface not detected"
fi
log "using wireless interface: $IFACE"

prompt_tty() { # <prompt> -> REPLY
    if [[ -r /dev/tty ]]; then
        printf '%s' "$1" >/dev/tty
        IFS= read -r REPLY </dev/tty || REPLY=''
    else
        printf '%s' "$1" >&2
        IFS= read -r REPLY || REPLY=''
    fi
}

export PWE_WIFI_STATE_DIR="$STATE_DIR"
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

if [[ -z "$SSID" ]]; then
    [[ -r /dev/tty ]] || die "--ssid is required when no terminal is available"
    log "scanning for networks on $IFACE"
    scan_out=$(bash "$WIFI_STAGE" scan --iface "$IFACE" --format table 2>&1) \
        || die "Wi-Fi scan failed: $scan_out"
    printf '%s\n' "$scan_out" >/dev/tty
    prompt_tty "Select network number or enter SSID: "
    selection=$REPLY
    [[ -n "$selection" ]] || die "no network selected"
    if [[ "$selection" =~ ^[0-9]+$ ]] && [[ -s "$STATE_DIR/scan.tsv" ]]; then
        if (( selection >= 1 && selection <= $(wc -l <"$STATE_DIR/scan.tsv") )); then
            SSID=$(awk -F '\t' -v n="$selection" 'NR == n { print $1 }' "$STATE_DIR/scan.tsv")
        fi
    fi
    [[ -n "$SSID" ]] || die "invalid selection or empty SSID"
fi

PSK=''
if [[ "$OPEN" != 1 ]]; then
    if [[ -n "$PSK_FILE" ]]; then
        if [[ "$PSK_FILE" == '-' ]]; then
            IFS= read -r PSK || true
        else
            [[ -r "$PSK_FILE" ]] || die "cannot read PSK file: $PSK_FILE"
            IFS= read -r PSK <"$PSK_FILE" || true
        fi
    elif [[ "$PSK_STDIN" == 1 ]]; then
        IFS= read -r PSK || true
    elif [[ -r /dev/tty ]]; then
        printf 'WPA2 passphrase for "%s": ' "$SSID" >/dev/tty
        IFS= read -rs PSK </dev/tty || PSK=''
        printf '\n' >/dev/tty
    else
        die "no passphrase source: pass --psk-file, --psk-stdin, or run interactively"
    fi
    [[ -n "$PSK" ]] || die "empty passphrase (use --open for open networks)"
fi

CONNECT_ARGS=( connect --iface "$IFACE" --ssid "$SSID" --method "$METHOD" --timeout "$TIMEOUT" )
if [[ "$OPEN" == 1 ]]; then
    CONNECT_ARGS+=( --open )
else
    CONNECT_ARGS+=( --psk-stdin )
fi
if [[ "$METHOD" == static ]]; then
    CONNECT_ARGS+=( --cidr "$CIDR" )
    [[ -n "$GATEWAY" ]] && CONNECT_ARGS+=( --gateway "$GATEWAY" )
    [[ -n "$DNS" ]] && CONNECT_ARGS+=( --dns "$DNS" )
fi

log "connecting to SSID '$SSID' on $IFACE (method=$METHOD)"
if [[ "$OPEN" == 1 ]]; then
    printf '\n' | bash "$WIFI_STAGE" "${CONNECT_ARGS[@]}" \
        || die "Wi-Fi connection failed (check SSID, passphrase, signal and regulatory domain)"
else
    printf '%s\n' "$PSK" | bash "$WIFI_STAGE" "${CONNECT_ARGS[@]}" \
        || die "Wi-Fi connection failed (check SSID, passphrase, signal and regulatory domain)"
fi
unset PSK

[[ -r "$STATE_DIR/result.env" ]] || die "connection succeeded but $STATE_DIR/result.env is missing"
result_vals=$(
    set +u
    # shellcheck source=/dev/null
    . "$STATE_DIR/result.env"
    printf '%s\t%s\t%s\n' "${status:-}" "${ssid:-}" "${method:-}"
)
IFS=$'\t' read -r r_status r_ssid r_method <<<"$result_vals" || true
[[ "$r_status" == connected ]] || die "connection result is not connected (status=${r_status:-missing})"
log "connected: ssid='$r_ssid' method=$r_method"

# ---------------------------------------------------------------------------
# Phase 4: persistent host Wi-Fi configuration
# ---------------------------------------------------------------------------
if [[ ! -x "$HOSTNET_HOOK" || ! -x "$GUESTNET_HOOK" ]]; then
    die "host/guest networking hooks are not installed under /usr/share/proxmox-wifi; run without --skip-install first"
fi

detect_ethernet_mgmt() {
    awk '
        $1 == "iface" && $3 == "inet" && ($4 == "static" || $4 == "dhcp") && $2 != "lo" { found = 1 }
        END { exit(found ? 0 : 1) }
    ' /etc/network/interfaces
}

HOSTNET_ARGS=( --target-root / --state-dir "$STATE_DIR" )
[[ -n "$CANON_NAME" ]] && HOSTNET_ARGS+=( --canon-name "$CANON_NAME" )
[[ "$DHCP_DNS" == 1 ]] && HOSTNET_ARGS+=( --dhcp-dns )

log "writing persistent host Wi-Fi configuration"
if [[ "$ROLE" != auto ]]; then
    HOSTNET_ARGS+=( --role "$ROLE" )
    bash "$HOSTNET_HOOK" "${HOSTNET_ARGS[@]}" || die "host-net apply failed (role=$ROLE)"
else
    TMP_ERR=$(mktemp /tmp/pwe-hostnet-err.XXXXXX)
    if bash "$HOSTNET_HOOK" "${HOSTNET_ARGS[@]}" 2>"$TMP_ERR"; then
        rm -f "$TMP_ERR"
    else
        if grep -q 'cannot determine Wi-Fi role' "$TMP_ERR"; then
            cat "$TMP_ERR" >&2
            rm -f "$TMP_ERR"
            if detect_ethernet_mgmt; then
                AUTO_ROLE=uplink
            else
                AUTO_ROLE=mngmt
            fi
            log "interface not referenced in /etc/network/interfaces; applying role=$AUTO_ROLE"
            bash "$HOSTNET_HOOK" "${HOSTNET_ARGS[@]}" --role "$AUTO_ROLE" \
                || die "host-net apply failed (role=$AUTO_ROLE)"
        else
            cat "$TMP_ERR" >&2
            rm -f "$TMP_ERR"
            die "host-net apply failed"
        fi
    fi
fi

# shellcheck source=/dev/null
hostenv_vals=$(
    set +u
    . /etc/pve-wifi/host.env
    printf '%s\t%s\t%s\t%s\n' "${PWE_WIFI_ROLE:-}" "${PWE_WIFI_IFACE:-}" "${PWE_WIFI_KERNEL_NAME:-}" "${PWE_WIFI_DHCP_DNS:-}"
)
IFS=$'\t' read -r WIFI_ROLE CANON_IFACE KERNEL_IFACE _ <<<"$hostenv_vals" || true
log "host Wi-Fi configured: role=$WIFI_ROLE iface=$CANON_IFACE kernel_iface=$KERNEL_IFACE"

# ---------------------------------------------------------------------------
# Phase 5: routed/NAT guest networking (Wi-Fi is never bridged)
# ---------------------------------------------------------------------------
if [[ "$GUEST_NET" == 1 ]]; then
    GUEST_ARGS=( --target-root / )
    [[ -n "$GUEST_BRIDGE" ]] && GUEST_ARGS+=( --bridge "$GUEST_BRIDGE" )
    [[ -n "$GUEST_CIDR" ]] && GUEST_ARGS+=( --cidr "$GUEST_CIDR" )
    [[ -n "$GUEST_DNS" ]] && GUEST_ARGS+=( --dns "$GUEST_DNS" )
    [[ "$GUEST_DHCP" == 1 ]] && GUEST_ARGS+=( --dhcp )
    log "provisioning routed/NAT guest networking"
    bash "$GUESTNET_HOOK" "${GUEST_ARGS[@]}" || die "guest-net apply failed"
fi

# ---------------------------------------------------------------------------
# Phase 6: activate (ifreload + services) or instruct reboot
# ---------------------------------------------------------------------------
if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload || warn "systemctl daemon-reload failed"
fi

stop_stage_wifi() { # <kernel-iface>
    local iface=$1 pidfile pid
    if command -v wpa_cli >/dev/null 2>&1; then
        wpa_cli -p "$STATE_DIR/wpa_ctrl" -i "$iface" terminate >/dev/null 2>&1 || true
    fi
    pidfile="$STATE_DIR/wpa_supplicant-$iface.pid"
    if [[ -f "$pidfile" ]]; then
        pid=$(cat "$pidfile" 2>/dev/null || true)
        if [[ -n "$pid" ]]; then
            for _i in $(seq 1 20); do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
            done
            kill "$pid" >/dev/null 2>&1 || true
        fi
        rm -f "$pidfile"
    fi
    if command -v dhclient >/dev/null 2>&1; then
        dhclient -r -pf "$STATE_DIR/dhclient-$iface.pid" \
            -lf "$STATE_DIR/dhclient-$iface.leases" "$iface" >/dev/null 2>&1 || true
    fi
    pidfile="$STATE_DIR/dhclient-$iface.pid"
    if [[ -f "$pidfile" ]]; then
        pid=$(cat "$pidfile" 2>/dev/null || true)
        if [[ -n "$pid" ]]; then kill "$pid" >/dev/null 2>&1 || true; fi
        rm -f "$pidfile"
    fi
    ip addr flush dev "$iface" >/dev/null 2>&1 || true
}

ACTIVATED=0
WIFI_UP=0
if [[ "$NO_ACTIVATE" == 1 ]]; then
    log "activation skipped (--no-activate); reboot the host to apply the configuration"
elif [[ "$CANON_IFACE" != "$KERNEL_IFACE" ]]; then
    log "persistent interface name is $CANON_IFACE (kernel name $KERNEL_IFACE); reboot to apply the udev .link rename"
else
    stop_stage_wifi "$IFACE"
    if command -v ifreload >/dev/null 2>&1; then
        ifreload -a || warn "ifreload -a reported an error; the recovery service will retry the Wi-Fi interface"
        ACTIVATED=1
    else
        warn "ifreload not found; reboot the host to apply the configuration"
    fi
fi

if [[ "$ACTIVATED" == 1 ]]; then
    if command -v systemctl >/dev/null 2>&1; then
        systemctl start proxmox-wifi-recover.service >/dev/null 2>&1 || warn "proxmox-wifi-recover.service reported a problem"
        systemctl start proxmox-wifi-verify.service >/dev/null 2>&1 || warn "proxmox-wifi-verify.service reported a problem"
        systemctl start proxmox-wifi-guestnat.service >/dev/null 2>&1 || warn "proxmox-wifi-guestnat.service reported a problem"
        if [[ "$GUEST_NET" == 1 && "$GUEST_DHCP" == 1 ]]; then
            systemctl start proxmox-wifi-guestdhcp.service >/dev/null 2>&1 || warn "proxmox-wifi-guestdhcp.service reported a problem"
        fi
    fi
    if grep -qs '^status=ok$' /run/proxmox-wifi/host-status.env; then
        WIFI_UP=1
    else
        warn "Wi-Fi was not verified up immediately; reboot or run: proxmox-wifi-repair status"
    fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "summary"
if [[ -x /usr/local/sbin/proxmox-wifi-repair ]]; then
    bash /usr/local/sbin/proxmox-wifi-repair status 2>&1 || true
fi
if [[ "$ACTIVATED" == 1 ]]; then
    ip -4 -br addr show dev "$CANON_IFACE" 2>/dev/null || true
    if [[ -r /run/proxmox-wifi/host-status.env ]]; then
        log "host-status: $(tr '\n' ' ' </run/proxmox-wifi/host-status.env)"
    fi
    FW_IP=$(ip -4 -o addr show dev "$CANON_IFACE" 2>/dev/null | awk '$3 == "inet" { split($4, a, "/"); print a[1]; exit }')
    if [[ -n "$FW_IP" ]]; then
        log "Proxmox web UI over Wi-Fi: https://$FW_IP:8006/"
    fi
fi

cat >&2 <<EOF
[pwe-bundle] done.
  role:          $WIFI_ROLE
  interface:     $CANON_IFACE${KERNEL_IFACE:+ (kernel: $KERNEL_IFACE)}
  SSID:          $r_ssid
EOF
if [[ "$GUEST_NET" == 1 ]]; then
    cat >&2 <<EOF
  guest bridge:  ${GUEST_BRIDGE:-vmbr100} (bridge-ports none, routed/NAT; attach VM/CT NICs here)
  guest DHCP:    $([[ "$GUEST_DHCP" == 1 ]] && echo enabled || echo disabled)
EOF
fi
if [[ "$ACTIVATED" != 1 ]]; then
    cat >&2 <<'EOF'
[pwe-bundle] persistent configuration written. Reboot now to bring up Wi-Fi and guest networking.
EOF
elif [[ "$WIFI_UP" == 1 ]]; then
    cat >&2 <<'EOF'
[pwe-bundle] Wi-Fi and guest networking are active.
[pwe-bundle] recovery/status: proxmox-wifi-repair status | journalctl -b -t proxmox-wifi
EOF
else
    cat >&2 <<'EOF'
[pwe-bundle] configuration written, but live Wi-Fi verification did not pass yet.
[pwe-bundle] Reboot the host, or run: proxmox-wifi-repair status ; proxmox-wifi-repair reconnect
EOF
fi
if [[ -n "$LOG_FILE" ]]; then
    printf '[pwe-bundle] log: %s\n' "$LOG_FILE" >&2
    printf '[pwe-bundle] result: %s/install-result.txt (host copy: /var/log/proxmox-wifi-install.log)\n' "$LOG_DIR" >&2
fi
