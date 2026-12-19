#!/usr/bin/env bash
# shellcheck disable=SC2317
# Proxmox Wi-Fi Edition — offline host bundle installer for normal Linux distros.
#
# Runs on an installed Debian/Ubuntu (Tier 1) host whose kernel headers were
# used to build the bundle. Installs the locally built Broadcom wl driver and
# offline userspace Wi-Fi packages, connects/persists host Wi-Fi through the
# detected network backend (NetworkManager, netplan, or ifupdown), installs
# recovery/verify systemd units, and writes logs next to the bundle (USB).
# No Proxmox bridge/guest networking or PDM setup is created.
#
# Usage:
#   sudo bash install.sh [options]
#
# Options:
#   --ssid SSID            Wi-Fi SSID (prompted/scanned interactively if omitted)
#   --psk-file FILE        WPA2 passphrase file (mode-600 recommended)
#   --psk-stdin            Read WPA2 passphrase from stdin
#   --open                 Allow an open network (insecure; no PSK)
#   --iface IFACE          Wireless interface (default: auto-detect)
#   --backend MODE         auto|networkmanager|netplan|ifupdown (default: auto)
#   --method MODE          dhcp|static (default: dhcp)
#   --cidr IP/PREFIX       Static IPv4 CIDR (required for --method static)
#   --gateway IP           Static default gateway
#   --dns IP[,IP...]       Static DNS servers
#   --timeout SEC          IPv4 wait timeout (default: 20)
#   --skip-install         Skip offline package install/depmod (already installed)
#   --no-activate          Write persistent config but do not activate/verify now
#   --log-dir DIR          Override log directory
#   --help                 Show this help
#
# Environment (advanced/staging): PWE_DISTRO_ROOT=DIR stages file writes under
# DIR, skips module loading/activation, and does not require root.
#
# Logs: logs/install-<UTC>-<pid>.log + logs/install-result.txt next to the
# bundle when writable, plus /var/log/pwe-wifi-install.{log,result.txt} on a
# live host. No passphrase is written to logs or install-result.txt.

set -Eeuo pipefail
umask 077

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PAYLOAD_DIR="$BUNDLE_DIR/payload"
DISTRO_ENV="$PAYLOAD_DIR/distro.env"
NET_APPLY="$BUNDLE_DIR/distro-net/bin/pwe-distro-net-apply.sh"
WIFI_LIB_DIR="$BUNDLE_DIR/wifi/lib"

ROOT=${PWE_DISTRO_ROOT:-/}
ROOT=$(realpath -m "$ROOT")
[[ -d "$ROOT" ]] || { printf 'install.sh: error: target root does not exist: %s\n' "$ROOT" >&2; exit 1; }
ROOT_PREFIX=${ROOT%/}
LIVE_ROOT=0
[[ -z "$ROOT_PREFIX" ]] && LIVE_ROOT=1

SSID=''
PSK_FILE=''
PSK_STDIN=0
OPEN=0
IFACE_OPT=''
BACKEND=auto
METHOD=dhcp
CIDR=''
GATEWAY=''
DNS=''
TIMEOUT=20
SKIP_INSTALL=0
NO_ACTIVATE=0
LOG_DIR_OPT=''

LOG_DIR=''
LOG_FILE=''
PSK_TMP=''
RUN_KVER=''
RUN_DISTRO_ID=''
RUN_DISTRO_VERSION=''
RUN_IFACE=''
RUN_BACKEND=''
ACTIVATED=0
WIFI_UP=0
WIFI_ADDR=''

log() { printf '[pwe-distro] %s\n' "$*" >&2; }
warn() { printf '[pwe-distro] warning: %s\n' "$*" >&2; }
die() { printf '[pwe-distro] error: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^$/p' "$0"
}

while (($#)); do
    case "$1" in
        --ssid) [[ $# -ge 2 ]] || die "--ssid needs a value"; SSID=$2; shift 2 ;;
        --psk-file) [[ $# -ge 2 ]] || die "--psk-file needs a file"; PSK_FILE=$2; shift 2 ;;
        --psk-stdin) PSK_STDIN=1; shift ;;
        --open) OPEN=1; shift ;;
        --iface) [[ $# -ge 2 ]] || die "--iface needs a value"; IFACE_OPT=$2; shift 2 ;;
        --backend) [[ $# -ge 2 ]] || die "--backend needs a value"; BACKEND=$2; shift 2 ;;
        --method) [[ $# -ge 2 ]] || die "--method needs dhcp or static"; METHOD=$2; shift 2 ;;
        --cidr) [[ $# -ge 2 ]] || die "--cidr needs a value"; CIDR=$2; shift 2 ;;
        --gateway) [[ $# -ge 2 ]] || die "--gateway needs an IP"; GATEWAY=$2; shift 2 ;;
        --dns) [[ $# -ge 2 ]] || die "--dns needs a value"; DNS=$2; shift 2 ;;
        --timeout) [[ $# -ge 2 ]] || die "--timeout needs seconds"; TIMEOUT=$2; shift 2 ;;
        --skip-install) SKIP_INSTALL=1; shift ;;
        --no-activate) NO_ACTIVATE=1; shift ;;
        --log-dir) [[ $# -ge 2 ]] || die "--log-dir needs a directory"; LOG_DIR_OPT=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

case "$METHOD" in dhcp|static) ;; *) die "--method must be dhcp or static" ;; esac
case "$BACKEND" in auto|networkmanager|netplan|ifupdown) ;; *) die "--backend must be auto, networkmanager, netplan, or ifupdown" ;; esac
[[ "$TIMEOUT" =~ ^[0-9]+$ && "$TIMEOUT" -gt 0 ]] || die "--timeout must be a positive integer"
if [[ "$METHOD" == static ]]; then
    [[ -n "$CIDR" ]] || die "--method static requires --cidr IP/PREFIX (for example 192.168.1.50/24)"
fi
if [[ "$OPEN" == 1 && ( -n "$PSK_FILE" || "$PSK_STDIN" == 1 ) ]]; then
    die "--open cannot be combined with a passphrase source"
fi
if [[ "$OPEN" == 0 && "$PSK_STDIN" == 1 && -n "$PSK_FILE" ]]; then
    die "use only one of --psk-file or --psk-stdin"
fi

# ---------------------------------------------------------------------------
# Logging: transcript + run result next to the bundle (USB drive) when writable
# ---------------------------------------------------------------------------
write_run_result() {
    local rc=$? when summary_dir out host
    trap - EXIT
    set +e
    if [[ -n "$PSK_TMP" ]]; then rm -f "$PSK_TMP"; fi
    when=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    host=$(uname -n 2>/dev/null || true)
    summary_dir=${LOG_DIR:-${ROOT_PREFIX}/var/log}
    out="$summary_dir/install-result.txt"
    if [[ -n "$LOG_FILE" ]]; then
        {
            printf '\n[pwe-distro] finished %s (exit=%s)\n' "$when" "$rc"
            printf '[pwe-distro] log: %s\n' "$LOG_FILE"
        } >>"$LOG_FILE" 2>/dev/null
    fi
    if [[ -n "$LOG_DIR" && -d "$summary_dir" && -w "$summary_dir" ]]; then
        {
            printf 'finished=%s\n' "$when"
            printf 'exit_code=%s\n' "$rc"
            printf 'hostname=%s\n' "$host"
            printf 'kernel=%s\n' "${RUN_KVER:-unknown}"
            printf 'distro_id=%s\n' "${RUN_DISTRO_ID:-unknown}"
            printf 'distro_version=%s\n' "${RUN_DISTRO_VERSION:-unknown}"
            printf 'bundle=%s\n' "$BUNDLE_DIR"
            printf 'log=%s\n' "${LOG_FILE:-console-only}"
            printf 'interface=%s\n' "${RUN_IFACE:-}"
            printf 'ssid=%s\n' "${SSID:-}"
            printf 'backend=%s\n' "${RUN_BACKEND:-}"
            printf 'method=%s\n' "${METHOD:-}"
            printf 'activated=%s\n' "${ACTIVATED:-0}"
            printf 'wifi_verified=%s\n' "${WIFI_UP:-0}"
            printf 'wifi_ip=%s\n' "${WIFI_ADDR:-}"
        } >"$out.tmp" 2>/dev/null && mv -f "$out.tmp" "$out" 2>/dev/null
    fi
    if [[ -n "$LOG_FILE" ]]; then
        local hostlog="${ROOT_PREFIX}/var/log/pwe-wifi-install.log"
        local hostsum="${ROOT_PREFIX}/var/log/pwe-wifi-install-result.txt"
        if [[ "$LIVE_ROOT" == 1 ]] || [[ -d "${ROOT_PREFIX}/var/log" && -w "${ROOT_PREFIX}/var/log" ]]; then
            if [[ "$LOG_FILE" != "$hostlog" ]]; then
                cp -f "$LOG_FILE" "$hostlog" 2>/dev/null || true
                if [[ -f "$out" ]]; then cp -f "$out" "$hostsum" 2>/dev/null || true; fi
            fi
        fi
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
    elif mkdir -p "${ROOT_PREFIX}/var/log" 2>/dev/null && [[ -w "${ROOT_PREFIX}/var/log" ]]; then
        dir="${ROOT_PREFIX}/var/log"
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
    log "root: $ROOT"
    log "log: $LOG_FILE (summary: $LOG_DIR/install-result.txt)"
else
    LOG_DIR=''
    LOG_FILE=''
    trap write_run_result EXIT
fi

# ---------------------------------------------------------------------------
# Phase 0: preflight
# ---------------------------------------------------------------------------
if [[ "$LIVE_ROOT" == 1 && ${EUID:-$(id -u)} -ne 0 ]]; then
    die "run as root: sudo bash install.sh ..."
fi
[[ "$LIVE_ROOT" == 0 ]] && log "staging-root mode: file writes under $ROOT; module load/activation skipped"

for tool in sha256sum dpkg dpkg-deb dpkg-query install perl modprobe depmod mktemp \
    awk sed grep; do
    command -v "$tool" >/dev/null 2>&1 || die "required command not found: $tool"
done

for f in "$BUNDLE_DIR/SHA256SUMS" "$DISTRO_ENV" "$PAYLOAD_DIR/SHA256SUMS" "$NET_APPLY" \
    "$WIFI_LIB_DIR/pwe-wifi-common.sh" "$WIFI_LIB_DIR/pwe-wifi-backend.sh"; do
    [[ -f "$f" ]] || die "bundle file missing: $f"
done

log "verifying bundle checksums"
( cd "$BUNDLE_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "bundle checksum verification failed (re-copy the zip)"
( cd "$PAYLOAD_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "payload checksum verification failed"

# shellcheck source=/dev/null
source "$DISTRO_ENV"
: "${PWE_DISTRO_ID:?distro.env missing PWE_DISTRO_ID}"
: "${PWE_DISTRO_VERSION:?distro.env missing PWE_DISTRO_VERSION}"
: "${PWE_KVER:?distro.env missing PWE_KVER}"
: "${PWE_KARCH:?distro.env missing PWE_KARCH}"
: "${PWE_DRIVER_DEB:?distro.env missing PWE_DRIVER_DEB}"
: "${PWE_WL_KO_SHA256:?distro.env missing PWE_WL_KO_SHA256}"
: "${PWE_DRIVER_DEB_SHA256:?distro.env missing PWE_DRIVER_DEB_SHA256}"
: "${PWE_DRIVER_DEB_SIZE:?distro.env missing PWE_DRIVER_DEB_SIZE}"
RUN_KVER="$PWE_KVER"
RUN_DISTRO_ID="$PWE_DISTRO_ID"
RUN_DISTRO_VERSION="$PWE_DISTRO_VERSION"

[[ "$PWE_KARCH" == amd64 ]] || die "this bundle targets $PWE_KARCH only"
[[ "$(uname -m)" == x86_64 ]] || die "unsupported host architecture $(uname -m); bundle requires x86_64"
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "dpkg architecture is not amd64"

DISTRO_OSREL="${ROOT_PREFIX}/etc/os-release"
[[ -r "$DISTRO_OSREL" ]] || die "cannot read $DISTRO_OSREL"
# shellcheck source=/dev/null
host_os_info=$(. "$DISTRO_OSREL"; printf '%s\t%s\t%s\n' "${ID:-}" "${VERSION_ID:-}" "${PRETTY_NAME:-}")
IFS=$'\t' read -r HOST_DISTRO_ID HOST_DISTRO_VERSION HOST_DISTRO_PRETTY <<<"$host_os_info"
[[ "$HOST_DISTRO_ID" == "$PWE_DISTRO_ID" && "$HOST_DISTRO_VERSION" == "$PWE_DISTRO_VERSION" ]] \
    || die "distro mismatch: bundle built for ${PWE_DISTRO_ID} ${PWE_DISTRO_VERSION}, host is ${HOST_DISTRO_ID} ${HOST_DISTRO_VERSION} (${HOST_DISTRO_PRETTY})"

KERNEL_UNAME=$(uname -r)
[[ "$KERNEL_UNAME" == "$PWE_KVER" ]] \
    || die "running kernel is $KERNEL_UNAME; this bundle targets $PWE_KVER. Boot the target kernel or rebuild the bundle on this kernel."

CFG80211_FOUND=0
if compgen -G "${ROOT_PREFIX}/lib/modules/$PWE_KVER/kernel/net/wireless/cfg80211.ko*" >/dev/null; then
    CFG80211_FOUND=1
elif grep -qs '^CONFIG_CFG80211=y' "${ROOT_PREFIX}/boot/config-$PWE_KVER"; then
    CFG80211_FOUND=1
fi
[[ "$CFG80211_FOUND" == 1 ]] \
    || die "target kernel $PWE_KVER lacks cfg80211 (install the distro kernel modules package or check CONFIG_CFG80211)"

WLKO_PAYLOAD="$PAYLOAD_DIR/wl.ko"
DRIVER_DEB="$PAYLOAD_DIR/debs/$PWE_DRIVER_DEB"
[[ -f "$WLKO_PAYLOAD" ]] || die "payload/wl.ko missing"
[[ -f "$DRIVER_DEB" ]] || die "driver package missing: $DRIVER_DEB"
[[ "$(sha256sum "$WLKO_PAYLOAD" | awk '{print $1}')" == "$PWE_WL_KO_SHA256" ]] \
    || die "payload/wl.ko checksum does not match distro.env"
[[ "$(sha256sum "$DRIVER_DEB" | awk '{print $1}')" == "$PWE_DRIVER_DEB_SHA256" ]] \
    || die "driver .deb checksum does not match distro.env"
[[ "$(stat -c %s "$DRIVER_DEB")" == "$PWE_DRIVER_DEB_SIZE" ]] \
    || die "driver .deb size does not match distro.env"

log "host: ${HOST_DISTRO_PRETTY} ($HOST_DISTRO_ID $HOST_DISTRO_VERSION), kernel $PWE_KVER"

# ---------------------------------------------------------------------------
# Phase 1: offline packages + installed runtime trees
# ---------------------------------------------------------------------------
install_payload_files() {
    local dst="${ROOT_PREFIX}/usr/share/pwe-wifi"
    install -d -m 755 "$dst/distro-net/bin" "$dst/wifi/lib"
    install -m 755 "$NET_APPLY" "$dst/distro-net/bin/pwe-distro-net-apply.sh"
    if [[ -f "$BUNDLE_DIR/distro-net/README.md" ]]; then
        install -m 644 "$BUNDLE_DIR/distro-net/README.md" "$dst/distro-net/README.md"
    fi
    install -m 644 "$WIFI_LIB_DIR/pwe-wifi-common.sh" "$dst/wifi/lib/pwe-wifi-common.sh"
    install -m 644 "$WIFI_LIB_DIR/pwe-wifi-backend.sh" "$dst/wifi/lib/pwe-wifi-backend.sh"
}

dpkg_query() {
    if [[ -n "$ROOT_PREFIX" ]]; then
        dpkg-query --admindir="$ROOT_PREFIX/var/lib/dpkg" "$@"
    else
        dpkg-query "$@"
    fi
}

pkg_installed_version() {
    local info
    # shellcheck disable=SC2016
    info=$(dpkg_query -W -f='${Status}|${Version}' "$1" 2>/dev/null || true)
    [[ "$info" == *" installed|"* ]] || return 1
    printf '%s\n' "${info#*|}"
}

if [[ "$SKIP_INSTALL" == 0 ]]; then
    log "resolving offline package installation set"
    DRIVER_PKG=$(dpkg-deb -f "$DRIVER_DEB" Package 2>/dev/null) || die "cannot inspect driver package: $DRIVER_DEB"
    DEBS_TO_INSTALL=()
    for deb in "$PAYLOAD_DIR/debs"/*.deb; do
        [[ -f "$deb" ]] || continue
        pkg=$(dpkg-deb -f "$deb" Package 2>/dev/null) || die "cannot inspect package: $deb"
        ver=$(dpkg-deb -f "$deb" Version 2>/dev/null) || die "cannot inspect package version: $deb"
        if [[ "$pkg" == "$DRIVER_PKG" ]]; then
            cur=$(pkg_installed_version "$pkg" || true)
            installed_wl="${ROOT_PREFIX}/lib/modules/$PWE_KVER/updates/pwe-wifi/wl.ko"
            if [[ -n "$cur" && "$cur" == "$ver" && -f "$installed_wl" \
                && "$(sha256sum "$installed_wl" | awk '{print $1}')" == "$PWE_WL_KO_SHA256" ]]; then
                continue
            fi
            DEBS_TO_INSTALL+=("$deb")
        else
            cur=$(pkg_installed_version "$pkg" || true)
            if [[ -n "$cur" ]] && dpkg --compare-versions "$cur" ge "$ver"; then
                continue
            fi
            DEBS_TO_INSTALL+=("$deb")
        fi
    done
    if (( ${#DEBS_TO_INSTALL[@]} > 0 )); then
        log "installing ${#DEBS_TO_INSTALL[@]} offline packages with dpkg"
        dpkg_args=()
        [[ -n "$ROOT_PREFIX" ]] && dpkg_args=(--root="$ROOT_PREFIX")
        if ! DEBIAN_FRONTEND=noninteractive dpkg "${dpkg_args[@]}" -i --force-confold --force-confdef "${DEBS_TO_INSTALL[@]}"; then
            dpkg "${dpkg_args[@]}" --audit >&2 || true
            die "offline package installation failed; fix the reported package problem and re-run"
        fi
    else
        log "all bundled packages already installed at current versions"
    fi
    if [[ "$LIVE_ROOT" == 1 ]]; then
        log "updating module dependency index (depmod)"
        depmod -a "$PWE_KVER" 2>/dev/null || depmod -a || warn "depmod reported a problem"
    fi
else
    log "skipping offline package installation (--skip-install)"
fi

installed_wl="${ROOT_PREFIX}/lib/modules/$PWE_KVER/updates/pwe-wifi/wl.ko"
[[ -f "$installed_wl" ]] || die "wl.ko is not installed for kernel $PWE_KVER at $installed_wl (run without --skip-install)"
[[ "$(sha256sum "$installed_wl" | awk '{print $1}')" == "$PWE_WL_KO_SHA256" ]] \
    || die "installed wl.ko checksum does not match this bundle"

install_payload_files
log "installed distro-net and wifi libraries under ${ROOT_PREFIX}/usr/share/pwe-wifi"

# ---------------------------------------------------------------------------
# Phase 2: load driver and detect wireless interface
# ---------------------------------------------------------------------------
if [[ "$LIVE_ROOT" == 1 ]]; then
    log "loading wl kernel module"
    modprobe cfg80211 >/dev/null 2>&1 || true
    for mod in b43 b43legacy b44 bcma brcmsmac brcmfmac brcmutil ssb; do
        modprobe -r "$mod" >/dev/null 2>&1 || true
    done
    modprobe wl || die "modprobe wl failed for kernel $PWE_KVER (check dmesg)"
else
    log "staging-root mode: skipping modprobe wl"
fi

export PWE_WIFI_STATE_DIR="${ROOT_PREFIX}/run/pwe-wifi"
export PWE_WIFI_SYS_CLASS_NET="${PWE_WIFI_SYS_CLASS_NET:-${ROOT_PREFIX}/sys/class/net}"
# shellcheck source=/dev/null
source "$WIFI_LIB_DIR/pwe-wifi-common.sh"
# shellcheck source=/dev/null
source "$WIFI_LIB_DIR/pwe-wifi-backend.sh"

IFACE=$(wifi_choose_interface "$IFACE_OPT") || die "could not detect/select a wireless interface (check that wl is loaded and the device is present)"
RUN_IFACE=$IFACE
log "wireless interface: $IFACE"

# ---------------------------------------------------------------------------
# Phase 3: SSID + credentials
# ---------------------------------------------------------------------------
if [[ -z "$SSID" ]]; then
    if [[ -t 0 ]]; then
        log "scanning for Wi-Fi networks on $IFACE"
        if wifi_scan "$IFACE" iw; then
            wifi_print_scan || true
        else
            warn "scan failed; enter the SSID manually"
        fi
        read -r -p "Select network number or type SSID: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [[ -s "${PWE_WIFI_STATE_DIR}/scan.tsv" ]]; then
            SSID=$(wifi_scan_ssid_at "${PWE_WIFI_STATE_DIR}/scan.tsv" "$choice")
        else
            SSID=$choice
        fi
    else
        die "--ssid is required in non-interactive mode"
    fi
fi
wifi_validate_ssid "$SSID" || die "invalid SSID '$SSID' (must be 1-32 bytes with no control characters)"

PSK=''
if [[ "$OPEN" == 1 ]]; then
    log "open network selected for SSID '$SSID' (insecure)"
else
    if [[ "$PSK_STDIN" == 1 ]]; then
        IFS= read -r PSK || true
    elif [[ -n "$PSK_FILE" ]]; then
        [[ -r "$PSK_FILE" ]] || die "cannot read PSK file: $PSK_FILE"
        IFS= read -r PSK <"$PSK_FILE" || true
    elif [[ -t 0 ]]; then
        printf 'Wi-Fi passphrase for %s (hidden): ' "$SSID" >&2
        IFS= read -r -s PSK || true
        printf '\n' >&2
    else
        die "--psk-file or --psk-stdin is required in non-interactive mode (or --open)"
    fi
    PSK=${PSK%$'\r'}
    wifi_validate_psk "$PSK" || die "WPA2 passphrase must be 8-63 printable characters or 64 hexadecimal characters"
    PSK_TMP=$(mktemp "${TMPDIR:-/tmp}/pwe-install-psk.XXXXXX") || die "cannot create temporary PSK file"
    chmod 600 "$PSK_TMP"
    printf '%s\n' "$PSK" >"$PSK_TMP"
fi

# ---------------------------------------------------------------------------
# Phase 4: persistent config + activation + verification
# ---------------------------------------------------------------------------
APPLY_ARGS=(--root "$ROOT" --backend "$BACKEND" --iface "$IFACE" --ssid "$SSID" --method "$METHOD")
if [[ "$OPEN" == 1 ]]; then
    APPLY_ARGS+=(--open)
else
    APPLY_ARGS+=(--psk-file "$PSK_TMP")
fi
[[ "$METHOD" == static ]] && APPLY_ARGS+=(--cidr "$CIDR")
[[ -n "$GATEWAY" ]] && APPLY_ARGS+=(--gateway "$GATEWAY")
[[ -n "$DNS" ]] && APPLY_ARGS+=(--dns "$DNS")
if [[ "$NO_ACTIVATE" == 1 || "$LIVE_ROOT" == 0 ]]; then
    APPLY_ARGS+=(--no-activate)
fi

log "applying persistent Wi-Fi configuration (backend=$BACKEND method=$METHOD)"
bash "$NET_APPLY" "${APPLY_ARGS[@]}" || die "network configuration/activation failed"

HOSTENV="${ROOT_PREFIX}/etc/pwe-wifi/host.env"
if [[ -r "$HOSTENV" ]]; then
    RUN_BACKEND=$(awk -F= '$1 == "PWE_DISTRO_NET_BACKEND" { v=$2; gsub(/^["\047]|["\047]$/, "", v); gsub(/\\047/, "\047", v); print v; exit }' "$HOSTENV")
fi
RUN_BACKEND=${RUN_BACKEND:-$BACKEND}

if [[ "$NO_ACTIVATE" == 1 ]]; then
    log "activation skipped (--no-activate): persistent configuration written"
elif [[ "$LIVE_ROOT" == 0 ]]; then
    log "activation skipped (staging-root mode): persistent configuration written under $ROOT"
else
    log "waiting for an IPv4 address on $IFACE (timeout ${TIMEOUT}s)"
    for _ in $(seq 1 "$TIMEOUT"); do
        WIFI_ADDR=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null |
            awk '$3 == "inet" { split($4, a, "/"); print a[1]; exit }')
        [[ -n "$WIFI_ADDR" ]] && break
        sleep 1
    done
    if [[ -z "$WIFI_ADDR" ]]; then
        die "Wi-Fi activation did not obtain an IPv4 address on $IFACE within ${TIMEOUT}s (backend=$RUN_BACKEND); inspect backend logs and re-run with --skip-install"
    fi
    ACTIVATED=1
    WIFI_UP=1
    gw=$(ip -4 route show default dev "$IFACE" 2>/dev/null |
        awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }')
    if [[ -n "$gw" ]]; then
        if ping -c 1 -W 2 "$gw" >/dev/null 2>&1; then
            log "gateway $gw is reachable"
        else
            warn "gateway $gw did not answer ICMP ping; Wi-Fi still has an IPv4 address"
        fi
    fi
    log "Wi-Fi verified: $IFACE has IPv4 $WIFI_ADDR (backend=$RUN_BACKEND)"
fi

mkdir -p "${ROOT_PREFIX}/run/pwe-wifi"
chmod 700 "${ROOT_PREFIX}/run/pwe-wifi" 2>/dev/null || true
result_status=configured
if [[ "$WIFI_UP" == 1 ]]; then result_status=connected; fi
{
    printf '%s=%q\n' status "$result_status"
    printf '%s=%q\n' interface "$IFACE"
    printf '%s=%q\n' ssid "$SSID"
    printf '%s=%q\n' backend "$RUN_BACKEND"
    printf '%s=%q\n' method "$METHOD"
    printf '%s=%q\n' ip "${WIFI_ADDR:-}"
    printf '%s=%q\n' activated "$ACTIVATED"
    printf '%s=%q\n' verified "$WIFI_UP"
    printf '%s=%q\n' timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"${ROOT_PREFIX}/run/pwe-wifi/result.env"
chmod 600 "${ROOT_PREFIX}/run/pwe-wifi/result.env"

printf '[pwe-distro] done:\n' >&2
printf '[pwe-distro]   interface: %s\n' "$IFACE" >&2
printf '[pwe-distro]   ssid:      %s\n' "$SSID" >&2
printf '[pwe-distro]   backend:   %s\n' "$RUN_BACKEND" >&2
printf '[pwe-distro]   method:    %s\n' "$METHOD" >&2
printf '[pwe-distro]   activated: %s\n' "$ACTIVATED" >&2
printf '[pwe-distro]   verified:  %s\n' "$WIFI_UP" >&2
printf '[pwe-distro] recovery: pwe-wifi-recover.service / pwe-wifi-verify.service (status: /run/pwe-wifi/host-status.env)\n' >&2
exit 0
