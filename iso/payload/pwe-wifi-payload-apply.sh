#!/bin/bash
# Installed-system hook for Proxmox Wi-Fi Edition.
#
# Runs in the live installer environment after target packages have been
# unpacked/configured (invoked from Proxmox::Install::extract_data() via
# iso/patches/install-pm-wifi-payload-hook.patch), and can be re-run manually
# against /target or a mounted target root:
#
#   pwe-wifi-payload-apply.sh --target-root /target
#
# What it does:
#   - verifies the target kernel tree has cfg80211.ko for the pinned kernel
#   - installs/preserves wl.ko in the target kernel's updates/dkms directory
#   - installs/preserves /etc/modprobe.d/pve-broadcom-sta-wl.conf and
#     /etc/modules-load.d/pve-broadcom-sta-wl.conf (identical content)
#   - installs/preserves wireless-regdb files and /lib/firmware/regulatory.db*
#     (keeping update-alternatives links when the target package created them)
#   - installs/preserves the live Wi-Fi tools and shared libraries listed in
#     the generated payload env if a target file is missing
#   - regenerates target depmod metadata (wl.ko -> cfg80211.ko, PCI alias wl)
#   - when the target dpkg database is present (default), requires the seven
#     pinned Wi-Fi packages to be installed at the exact manifest versions
#   - when a successful Wi-Fi connection result exists in the state directory
#     (default /run/proxmox-wifi/result.env), delegates persistent host
#     network configuration to the T6 host-net apply hook
#     (/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh): interfaces.d
#     Wi-Fi stanza (mode 0600), safe /etc/network/interfaces rewrite, .link
#     naming, DNS, recovery/verify systemd units, and then delegates routed/NAT
#     guest networking to the T7 guest-net provisioning hook
#     (/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh): vmbr100
#     (bridge-ports none), IPv4 forwarding, nftables/iptables NAT service and
#     dedicated dnsmasq DHCP config/unit. Without a Wi-Fi result
#     (Ethernet-only/fallback install) the network configuration is untouched.
#
# This hook itself never edits /etc/network/interfaces, /etc/network/interfaces.d/*,
# /etc/resolv.conf or any other networking configuration; that is exclusively
# the host-net/guest-net provisioning hooks' job. Existing files with unexpected
# content are never overwritten: all three scripts fail closed.
#
# Usage:
#   pwe-wifi-payload-apply.sh [--target-root DIR] [--live-root DIR]
#                             [--payload-dir DIR] [--payload-env FILE]
#                             [--hostnet-hook FILE] [--guestnet-hook FILE]
#                             [--guestnet-no-dhcp] [--wifi-state-dir DIR]
#                             [--allow-missing-packages] [--help]

set -Eeuo pipefail
umask 022

PROG=pwe-wifi-payload-apply
TARGET_ROOT=/target
LIVE_ROOT=/
PAYLOAD_DIR=''
PAYLOAD_ENV=''
ALLOW_MISSING_PACKAGES=0
HOSTNET_HOOK=${PWE_HOSTNET_HOOK:-/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh}
GUESTNET_HOOK=${PWE_GUESTNET_HOOK:-/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh}
GUESTNET_DHCP=${PWE_GUESTNET_DHCP:-1}
WIFI_STATE_DIR=${PWE_WIFI_STATE_DIR:-/run/proxmox-wifi}
ENV_REL_DEFAULT=usr/share/proxmox-wifi/share/pwe-wifi-payload.env

usage() {
    sed -n '2,/^$/p' "$0"
    cat <<'EOF'
Options:
  --target-root DIR          Target filesystem root (default: /target; use / for an installed host).
  --live-root DIR            Live installer root providing payload files (default: /).
  --payload-dir DIR          Use a staged payload directory instead of a live root
                             (expects <dir>/live-files/ and <dir>/wl.ko).
  --payload-env FILE         Generated payload env file (default: from --payload-dir or
                             <live-root>/usr/share/proxmox-wifi/share/pwe-wifi-payload.env).
  --hostnet-hook FILE        T6 host-net persistence hook invoked when a Wi-Fi result
                             exists (default: /usr/share/proxmox-wifi/host-net/bin/
                             pwe-host-net-apply.sh).
  --guestnet-hook FILE       T7 guest-net provisioning hook invoked after host-net
                             when a Wi-Fi result exists (default: /usr/share/proxmox-wifi/
                             guest-net/bin/pwe-guest-net-apply.sh).
  --guestnet-no-dhcp         Provision guest bridge/NAT without the dnsmasq DHCP
                             config/unit (static guest addressing only).
  --wifi-state-dir DIR       Live Wi-Fi result state directory (default: /run/proxmox-wifi).
  --allow-missing-packages   Do not require the seven Wi-Fi packages in the target dpkg
                             database (for file-level recovery/tests).
  --help                     Show this help.
EOF
}

die() {
    echo "$PROG: $*" >&2
    exit 1
}

log() {
    echo "$PROG: $*"
}

while (($#)); do
    case "$1" in
        --target-root) TARGET_ROOT=$2; shift 2 ;;
        --live-root) LIVE_ROOT=$2; shift 2 ;;
        --payload-dir) PAYLOAD_DIR=$2; shift 2 ;;
        --payload-env) PAYLOAD_ENV=$2; shift 2 ;;
        --hostnet-hook) HOSTNET_HOOK=$2; shift 2 ;;
        --guestnet-hook) GUESTNET_HOOK=$2; shift 2 ;;
        --guestnet-no-dhcp) GUESTNET_DHCP=0; shift ;;
        --wifi-state-dir) WIFI_STATE_DIR=$2; shift 2 ;;
        --allow-missing-packages) ALLOW_MISSING_PACKAGES=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

TARGET_ROOT=$(realpath -m "$TARGET_ROOT")
LIVE_ROOT=$(realpath -m "$LIVE_ROOT")
[ -d "$TARGET_ROOT" ] || die "target root '$TARGET_ROOT' does not exist"
[ -d "$LIVE_ROOT" ] || die "live root '$LIVE_ROOT' does not exist"

if [ -z "$PAYLOAD_ENV" ]; then
    if [ -n "$PAYLOAD_DIR" ]; then
        PAYLOAD_ENV="$PAYLOAD_DIR/live-files/$ENV_REL_DEFAULT"
    elif [ "$LIVE_ROOT" = "/" ]; then
        PAYLOAD_ENV="/$ENV_REL_DEFAULT"
    else
        PAYLOAD_ENV="$LIVE_ROOT/$ENV_REL_DEFAULT"
    fi
fi
[ -f "$PAYLOAD_ENV" ] || die "payload env not found: $PAYLOAD_ENV (run iso/build-wifi-payload.sh and inject the live payload)"
# shellcheck disable=SC1090
source "$PAYLOAD_ENV"

: "${PWE_PAYLOAD_SCHEMA:?payload env missing PWE_PAYLOAD_SCHEMA}"
[ "$PWE_PAYLOAD_SCHEMA" = "1" ] || die "unsupported payload env schema: $PWE_PAYLOAD_SCHEMA"
: "${PWE_KVER:?payload env missing PWE_KVER}"
: "${PWE_WL_KO_SHA256:?payload env missing PWE_WL_KO_SHA256}"
: "${PWE_WL_KO_SIZE:?payload env missing PWE_WL_KO_SIZE}"
: "${PWE_WL_KO_TARGET_PATH:?payload env missing PWE_WL_KO_TARGET_PATH}"
: "${PWE_TARGET_BLACKLIST_PATH:?payload env missing PWE_TARGET_BLACKLIST_PATH}"
: "${PWE_TARGET_MODULES_LOAD_PATH:?payload env missing PWE_TARGET_MODULES_LOAD_PATH}"
[ "${#PWE_BLACKLIST_MODULES[@]}" -gt 0 ] || die "payload env has an empty blacklist_modules list"
[ "${#PWE_MODULES_LOAD_LINES[@]}" -gt 0 ] || die "payload env has an empty modules_load list"

if [ -n "$PAYLOAD_DIR" ]; then
    [ -d "$PAYLOAD_DIR/live-files" ] || die "payload dir lacks live-files/: $PAYLOAD_DIR"
    SOURCE_ROOT="$PAYLOAD_DIR/live-files"
else
    SOURCE_ROOT="$LIVE_ROOT"
fi

tpath() { # target-root-relative path -> host path
    local rel=${1#/}
    if [ "$TARGET_ROOT" = "/" ]; then
        printf '/%s\n' "$rel"
    else
        printf '%s/%s\n' "${TARGET_ROOT%/}" "$rel"
    fi
}

spath() { # payload/live-root-relative path -> host path
    local rel=${1#/}
    if [ "$SOURCE_ROOT" = "/" ]; then
        printf '/%s\n' "$rel"
    else
        printf '%s/%s\n' "${SOURCE_ROOT%/}" "$rel"
    fi
}

resolve_in_root() { # <root> <absolute-path>
    local root=${1%/} path=$2 target dir i=0
    [ -n "$root" ] || root=/
    path=$(realpath -m -s "/${path#/}") || die "cannot normalize path: $path"
    while [ -L "$root$path" ]; do
        i=$((i + 1))
        [ "$i" -le 40 ] || die "symlink loop resolving $2 under $root"
        target=$(readlink "$root$path") || die "cannot readlink $root$path"
        if [[ "$target" == /* ]]; then
            path=$(realpath -m -s "$target")
        else
            dir=$(dirname "$path")
            path=$(realpath -m -s "$dir/$target")
        fi
    done
    printf '%s%s\n' "$root" "$path"
}

hash_file() {
    sha256sum "$1" | awk '{print $1}'
}

ensure_regular_file() { # <target-rel> <expected-sha256> <source-host-path> <mode> <label>
    local rel=$1 want_sha=$2 src=$3 mode=$4 label=$5 dest sha src_sha
    dest=$(tpath "$rel")
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        [ -f "$dest" ] && [ ! -L "$dest" ] || die "$label exists but is not a regular file: $dest"
        sha=$(hash_file "$dest")
        [ "$sha" = "$want_sha" ] \
            || die "$label exists with unexpected content: $dest (sha256 $sha, expected $want_sha)"
        return 0
    fi
    [ -f "$src" ] || die "payload source missing for $label: $src"
    src_sha=$(hash_file "$src")
    [ "$src_sha" = "$want_sha" ] \
        || die "payload source hash mismatch for $label: $src (sha256 $src_sha, expected $want_sha)"
    mkdir -p "$(dirname "$dest")"
    install -m "$mode" "$src" "$dest"
}

ensure_content_file() { # <target-rel> <expected-temp-file> <label>
    local rel=$1 expected=$2 label=$3 dest
    dest=$(tpath "$rel")
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        [ -f "$dest" ] && [ ! -L "$dest" ] || die "$label exists but is not a regular file: $dest"
        cmp -s "$expected" "$dest" \
            || die "$label exists with unexpected content: $dest (refusing to overwrite)"
        return 0
    fi
    mkdir -p "$(dirname "$dest")"
    install -m 644 "$expected" "$dest"
}

TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# --- 1. Target kernel must match the pinned PVE kernel ----------------------
TARGET_MODDIR_REL="lib/modules/$PWE_KVER"
TARGET_MODDIR=$(tpath "$TARGET_MODDIR_REL")
[ -d "$TARGET_MODDIR" ] \
    || die "target kernel module directory missing: $TARGET_MODDIR (incompatible kernel; expected $PWE_KVER)"
[ -f "$TARGET_MODDIR/kernel/net/wireless/cfg80211.ko" ] \
    || die "target kernel tree lacks cfg80211.ko: $TARGET_MODDIR/kernel/net/wireless/cfg80211.ko (incompatible kernel)"

# --- 2. wl.ko ---------------------------------------------------------------
if [ -n "$PAYLOAD_DIR" ]; then
    WL_SRC="$PAYLOAD_DIR/wl.ko"
else
    WL_SRC=$(spath "$PWE_WL_KO_LIVE_PATH")
fi
ensure_regular_file "$PWE_WL_KO_TARGET_PATH" "$PWE_WL_KO_SHA256" "$WL_SRC" 644 "wl.ko"
WL_TARGET=$(tpath "$PWE_WL_KO_TARGET_PATH")
[ "$(stat -c %s "$WL_TARGET")" = "$PWE_WL_KO_SIZE" ] \
    || die "installed wl.ko size mismatch: $WL_TARGET"

MODINFO_BIN=$(command -v modinfo || true)
[ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
[ -x "$MODINFO_BIN" ] || die "modinfo not found"
MODINFO=$("$MODINFO_BIN" "$WL_TARGET") || die "modinfo failed on $WL_TARGET"
printf '%s\n' "$MODINFO" | grep -Eq "^vermagic:[[:space:]]+${PWE_KVER}([[:space:]]|$)" \
    || die "target wl.ko vermagic does not match $PWE_KVER"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
    || die "target wl.ko does not declare the cfg80211 dependency"
printf '%s\n' "$MODINFO" | grep -q '^alias:.*pci:v\*d\*sv\*sd\*bc02sc80i\*' \
    || die "target wl.ko lacks the expected Broadcom PCI modalias"

# --- 3. Module blacklist and autoload rules ---------------------------------
BLACKLIST_EXPECTED="$TMP/blacklist.conf"
{
    printf '%s\n' \
        '# Broadcom wl (broadcom-sta) conflicts with in-kernel Broadcom drivers.' \
        '# BCM4360 (Macmini7,1) is driven by wl, not bcma/b43/brcmfmac.'
    for mod in "${PWE_BLACKLIST_MODULES[@]}"; do
        printf 'blacklist %s\n' "$mod"
    done
} >"$BLACKLIST_EXPECTED"
ensure_content_file "$PWE_TARGET_BLACKLIST_PATH" "$BLACKLIST_EXPECTED" "module blacklist"

MODULES_LOAD_EXPECTED="$TMP/modules-load.conf"
: >"$MODULES_LOAD_EXPECTED"
for line in "${PWE_MODULES_LOAD_LINES[@]}"; do
    printf '%s\n' "$line" >>"$MODULES_LOAD_EXPECTED"
done
ensure_content_file "$PWE_TARGET_MODULES_LOAD_PATH" "$MODULES_LOAD_EXPECTED" "modules-load autoload rule"

# --- 4. Regulatory database files and runtime links -------------------------
for rel in "${PWE_REGDB_COPY_FILES[@]}"; do
    want_sha=${PWE_FILE_SHA256[$rel]:-}
    [ -n "$want_sha" ] || die "payload env lacks a pinned hash for regulatory file: $rel"
    ensure_regular_file "$rel" "$want_sha" "$(spath "$rel")" 644 "regulatory file $rel"
done

count=${#PWE_REGDB_RUNTIME_LINKS[@]}
[ "$count" -eq "${#PWE_REGDB_RUNTIME_LINK_TARGETS[@]}" ] \
    || die "payload env regulatory runtime link arrays differ in length"
for ((i = 0; i < count; i++)); do
    rel=${PWE_REGDB_RUNTIME_LINKS[$i]}
    link_target=${PWE_REGDB_RUNTIME_LINK_TARGETS[$i]}
    dest=$(tpath "$rel")
    target_rel="usr/lib/firmware/$link_target"
    want_sha=${PWE_FILE_SHA256[$target_rel]:-}
    [ -n "$want_sha" ] || die "payload env lacks a pinned hash for $target_rel"
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        mkdir -p "$(dirname "$dest")"
        ln -s "$link_target" "$dest"
        log "created regulatory link: $rel -> $link_target"
    fi
    resolved=$(resolve_in_root "$TARGET_ROOT" "/$rel")
    [ -f "$resolved" ] || die "regulatory firmware path does not resolve to a file: /$rel (resolved: $resolved)"
    [ "$(basename "$resolved")" = "$link_target" ] \
        || die "regulatory firmware /$rel resolves to unexpected variant: $resolved (expected $link_target)"
    [ "$(hash_file "$resolved")" = "$want_sha" ] \
        || die "regulatory firmware hash mismatch at /$rel: $resolved"
done

# --- 5. Userspace tools, internal shared libraries, optional config ---------
for rel in "${PWE_REQUIRED_TARGET_FILES[@]}"; do
    want_sha=${PWE_FILE_SHA256[$rel]:-}
    [ -n "$want_sha" ] || die "payload env lacks a pinned hash for target file: $rel"
    src=$(spath "$rel")
    [ -f "$src" ] || die "payload source missing for target file: $src"
    mode=$(stat -c %a "$src")
    ensure_regular_file "$rel" "$want_sha" "$src" "$mode" "target file $rel"
done

for rel in "${PWE_REQUIRED_TARGET_SYMLINKS[@]}"; do
    want_target=${PWE_SYMLINK_TARGETS[$rel]:-}
    [ -n "$want_target" ] || die "payload env lacks a symlink target for: $rel"
    dest=$(tpath "$rel")
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        [ -L "$dest" ] || die "target symlink path exists but is not a symlink: $dest"
        [ "$(readlink "$dest")" = "$want_target" ] \
            || die "target symlink $dest points to $(readlink "$dest") (expected $want_target)"
    else
        mkdir -p "$(dirname "$dest")"
        ln -s "$want_target" "$dest"
    fi
done

if [ "${#PWE_OPTIONAL_TARGET_FILES[@]}" -gt 0 ]; then
    for rel in "${PWE_OPTIONAL_TARGET_FILES[@]}"; do
        dest=$(tpath "$rel")
        if [ -e "$dest" ] || [ -L "$dest" ]; then
            continue
        fi
        src=$(spath "$rel")
        [ -f "$src" ] || die "optional payload source missing: $src"
        mkdir -p "$(dirname "$dest")"
        install -m "$(stat -c %a "$src")" "$src" "$dest"
    done
fi

# --- 6. Installed package registration --------------------------------------
if [ "$ALLOW_MISSING_PACKAGES" = 0 ]; then
    DPKG_STATUS=$(tpath "var/lib/dpkg/status")
    [ -f "$DPKG_STATUS" ] || die "target dpkg status database missing: $DPKG_STATUS"
    DPKG_QUERY=$(command -v dpkg-query || true)
    [ -n "$DPKG_QUERY" ] || DPKG_QUERY=/usr/bin/dpkg-query
    [ -x "$DPKG_QUERY" ] || die "dpkg-query not found"
    [ "${#PWE_TARGET_PACKAGE_NAMES[@]}" -eq "${#PWE_TARGET_PACKAGE_VERSIONS[@]}" ] \
        || die "payload env target package name/version arrays differ in length"
    for ((i = 0; i < ${#PWE_TARGET_PACKAGE_NAMES[@]}; i++)); do
        pkg=${PWE_TARGET_PACKAGE_NAMES[$i]}
        want_ver=${PWE_TARGET_PACKAGE_VERSIONS[$i]}
        info=$("$DPKG_QUERY" --admindir="$(tpath var/lib/dpkg)" -W \
            -f='${Status}|${Version}' "$pkg" 2>/dev/null) \
            || die "required target package is not installed: $pkg (= $want_ver)"
        status=${info%%|*}
        ver=${info#*|}
        [ "$status" = "install ok installed" ] \
            || die "target package $pkg is not fully installed (status: $status)"
        [ "$ver" = "$want_ver" ] \
            || die "target package $pkg version mismatch: installed $ver, expected $want_ver"
    done
fi

# --- 7. Regenerate and verify target depmod metadata ------------------------
DEPMOD_BIN=$(command -v depmod || true)
[ -n "$DEPMOD_BIN" ] || DEPMOD_BIN=/usr/sbin/depmod
[ -x "$DEPMOD_BIN" ] || die "depmod not found"
"$DEPMOD_BIN" -b "$TARGET_ROOT" "$PWE_KVER" \
    || die "depmod -b $TARGET_ROOT $PWE_KVER failed"
MODULES_DEP="$TARGET_MODDIR/modules.dep"
MODULES_ALIAS="$TARGET_MODDIR/modules.alias"
grep -q '^updates/dkms/wl\.ko:.*kernel/net/wireless/cfg80211\.ko' "$MODULES_DEP" \
    || die "target modules.dep does not resolve wl.ko -> cfg80211.ko"
grep -q '^alias pci:v\*d\*sv\*sd\*bc02sc80i\* wl$' "$MODULES_ALIAS" \
    || die "target modules.alias does not map the Broadcom PCI modalias to wl"

MODPROBE_BIN=$(command -v modprobe || true)
if [ -n "$MODPROBE_BIN" ]; then
    deps=$("$MODPROBE_BIN" -d "$TARGET_ROOT" -S "$PWE_KVER" --show-depends wl 2>/dev/null) \
        || die "modprobe --show-depends wl failed against target root"
    printf '%s\n' "$deps" | grep -q 'cfg80211\.ko' \
        || die "modprobe dependency output lacks cfg80211.ko"
    printf '%s\n' "$deps" | grep -q 'updates/dkms/wl\.ko' \
        || die "modprobe dependency output lacks updates/dkms/wl.ko"
fi

# --- 8. Persistent host Wi-Fi networking (T6) + guest NAT (T7) ---------------
if [ -r "$WIFI_STATE_DIR/result.env" ]; then
    # Preflight both hooks before any network mutation so a missing hook
    # fails closed with the target network configuration untouched.
    [ -x "$HOSTNET_HOOK" ] \
        || die "Wi-Fi result exists in $WIFI_STATE_DIR but the host-net persistence hook is missing: $HOSTNET_HOOK"
    [ -x "$GUESTNET_HOOK" ] \
        || die "Wi-Fi result exists in $WIFI_STATE_DIR but the guest-net provisioning hook is missing: $GUESTNET_HOOK"
    log "applying persistent host Wi-Fi configuration from $WIFI_STATE_DIR"
    "$HOSTNET_HOOK" --target-root "$TARGET_ROOT" --state-dir "$WIFI_STATE_DIR" \
        || die "host Wi-Fi persistence apply failed"
    log "applying routed/NAT guest networking (unbridged Wi-Fi uplink)"
    guestnet_args=( --target-root "$TARGET_ROOT" )
    if [ "$GUESTNET_DHCP" != 0 ]; then
        guestnet_args+=( --dhcp )
    fi
    "$GUESTNET_HOOK" "${guestnet_args[@]}" \
        || die "guest-net provisioning apply failed"
    log "target Wi-Fi payload verified; persistent host Wi-Fi and guest NAT networking applied: kernel=$PWE_KVER wl.ko=$PWE_WL_KO_SHA256"
else
    log "target Wi-Fi payload verified: kernel=$PWE_KVER wl.ko=$PWE_WL_KO_SHA256 (no Wi-Fi result in $WIFI_STATE_DIR; network configuration untouched)"
fi
