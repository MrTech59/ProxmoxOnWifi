#!/usr/bin/env bash
# Normal Linux distro host-bundle build workflow (Tier 1: Debian/Ubuntu).
#
# Builds a per-target offline Wi-Fi bundle on the target distro itself:
#   - detects /etc/os-release, architecture, running kernel headers
#   - fetches pinned official Debian non-free broadcom-sta source
#   - compiles wl.ko against the target's official kernel headers with the
#     normal-distro Linux 7.3 strscpy patch
#   - packages the driver as a local .deb
#   - downloads the missing offline userspace Wi-Fi packages from the target's
#     configured distro APT sources
#   - emits dist/pwe-wifi-distro-<id>-<version>-<arch>-<kernel>.zip
#
# The Proxmox pinned workflow (mode-proxmox.sh) is untouched.
#
# Requirements (Debian 12/13 or Ubuntu 24.04/26.04, x86_64):
#   kernel headers matching the target kernel (linux-headers-*),
#   apt-get/apt-cache, dpkg-deb/dpkg-query, gcc, make, patch, binutils,
#   jq, perl, curl, zip, unzip, kmod/modinfo.
#   Linux 7.3+ headers require GCC 16+.
#
# Legal notice: Broadcom broadcom-sta and embedded firmware are non-free
# (Broadcom Software License Agreement). This workflow fetches the official
# Debian non-free source package and compiles locally; do not commit or
# publish built artifacts without legal review.
#
# Output (git-ignored): dist/pwe-wifi-distro-<id>-<version>-<arch>-<kernel>.zip (+ .sha256)
#
# Usage:
#   bash bundle/build-locally.sh --target distro [options]
#   bash bundle/lib/mode-distro.sh [options]
# Options:
#   --work DIR      Scratch/cache root (default: /var/tmp/pwe-distro-build)
#   --out DIR       Output directory for the zip (default: <repo>/dist)
#   --headers DIR   Target kernel headers directory (default: /lib/modules/$(uname -r)/build)
#   --help          Show this help

set -Eeuo pipefail
umask 022

MODE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_DIR=$(cd -- "$MODE_DIR/.." && pwd)
REPO_ROOT=$(cd -- "$BUNDLE_DIR/.." && pwd)

WORK=/var/tmp/pwe-distro-build
OUT_DIR="$REPO_ROOT/dist"
HEADERS=''

log() { printf 'build-locally: distro: %s\n' "$*" >&2; }
die() { printf 'build-locally: error: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^$/p' "$0"
}

is_official_url() { # <url>
    case "$1" in
        https://deb.debian.org/*|https://security.debian.org/*|https://download.proxmox.com/*) return 0 ;;
        *) return 1 ;;
    esac
}

require_official_url() { # <url> <label>
    is_official_url "$1" \
        || die "refusing non-official source URL for $2: $1 (official hosts: deb.debian.org, security.debian.org, download.proxmox.com)"
}

fetch_pinned() { # <url> <filename> <sha256> <size> <dest-dir> <label>
    local url=$1 filename=$2 sha=$3 size=$4 dest_dir=$5 label=$6 dest tmp
    require_official_url "$url" "$label"
    dest="$dest_dir/$filename"
    if [[ -f "$dest" && "$(sha256sum "$dest" | awk '{print $1}')" == "$sha" \
        && "$(stat -c %s "$dest")" == "$size" ]]; then
        log "cached $label verified: $dest"
        return 0
    fi
    tmp="$dest.tmp.$$"
    log "fetching $label from official source: $url"
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$tmp" "$url" \
        || { rm -f "$tmp"; die "download failed for $label: $url"; }
    [[ "$(sha256sum "$tmp" | awk '{print $1}')" == "$sha" && "$(stat -c %s "$tmp")" == "$size" ]] \
        || { rm -f "$tmp"; die "downloaded $label failed SHA-256/size verification"; }
    mv -f "$tmp" "$dest"
    log "verified $label: $dest"
}

while (($#)); do
    case "$1" in
        --work) [[ $# -ge 2 ]] || die "--work needs a directory"; WORK=$2; shift 2 ;;
        --out) [[ $# -ge 2 ]] || die "--out needs a directory"; OUT_DIR=$2; shift 2 ;;
        --headers) [[ $# -ge 2 ]] || die "--headers needs a directory"; HEADERS=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

for tool in curl sha256sum md5sum sha1sum dpkg-deb dpkg-query dpkg apt-get apt-cache \
    make gcc patch nproc nm tar jq perl zip unzip stat find sort xargs realpath install \
    awk sed grep; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (install it from your distro archive first)"
done
MODINFO_BIN=$(command -v modinfo || true)
[ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
[ -x "$MODINFO_BIN" ] || die "required tool not found: modinfo (install kmod)"

[[ -r /etc/os-release ]] || die "/etc/os-release not found; this workflow requires a normal Debian/Ubuntu host"
os_info=$(. /etc/os-release; printf '%s\t%s\t%s\t%s\n' "${ID:-}" "${VERSION_ID:-}" "${VERSION_CODENAME:-}" "${PRETTY_NAME:-}")
IFS=$'\t' read -r DISTRO_ID DISTRO_VERSION DISTRO_CODENAME DISTRO_PRETTY <<<"$os_info"
case "$DISTRO_ID" in
    debian|ubuntu) ;;
    *) die "normal-distro Tier 1 supports Debian/Ubuntu only (detected ID='${DISTRO_ID:-unknown}'); Fedora/Arch adapters are Phase 4" ;;
esac
[[ -n "$DISTRO_VERSION" ]] || die "could not determine distro VERSION_ID from /etc/os-release"
[[ "$(uname -m)" == x86_64 ]] || die "unsupported architecture $(uname -m); normal-distro bundle targets x86_64 only"
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "dpkg architecture is not amd64"

if [[ -z "$HEADERS" ]]; then
    HEADERS="/lib/modules/$(uname -r)/build"
fi
[[ -d "$HEADERS" ]] || die "kernel headers missing for target kernel $(uname -r): $HEADERS (install linux-headers-$(uname -r) or the distro kernel headers package first)"
HEADERS=$(readlink -f "$HEADERS" 2>/dev/null || printf '%s' "$HEADERS")
if [[ -r "$HEADERS/include/config/kernel.release" ]]; then
    KVER=$(cat "$HEADERS/include/config/kernel.release")
else
    base=$(basename "$HEADERS")
    case "$base" in
        linux-headers-*) KVER=${base#linux-headers-} ;;
        *) die "--headers path has no include/config/kernel.release and is not linux-headers-<kver>: $HEADERS" ;;
    esac
fi
KVER=${KVER//[[:space:]]/}
[[ -n "$KVER" ]] || die "could not determine target kernel release from headers: $HEADERS"
for f in Makefile Module.symvers .config; do
    [[ -f "$HEADERS/$f" ]] || die "kernel headers missing $f: $HEADERS"
done
grep -Eq '^CONFIG_CFG80211=(y|m)$' "$HEADERS/.config" \
    || die "target kernel config does not enable CONFIG_CFG80211 (headers: $HEADERS)"

# Linux 7.3+ headers need GCC 16+ (GCC 15 fails on counted_by in sched/topology.h).
k_major=${KVER%%.*}
k_rest=${KVER#*.}
k_minor=${k_rest%%[!0-9]*}
gcc_major=$(gcc -dumpversion | cut -d. -f1)
if [[ "$k_major" =~ ^[0-9]+$ && "$k_minor" =~ ^[0-9]+$ ]] && ((k_major > 7 || (k_major == 7 && k_minor >= 3))); then
    if ((gcc_major < 16)); then
        die "target kernel $KVER (Linux 7.3+) requires GCC 16+; found GCC $gcc_major ($(gcc --version | head -n1))"
    fi
fi

WORK=$(realpath -m "$WORK")
OUT_DIR=$(realpath -m "$OUT_DIR")
[[ "$WORK" != "/" && "$OUT_DIR" != "/" ]] || die "unsafe work/out directory"
[[ "$WORK" != "$REPO_ROOT" && "$OUT_DIR" != "$REPO_ROOT" ]] \
    || die "refusing to use the repository root as work/out directory"

MANIFEST_FILE="$REPO_ROOT/drivers/wifi-driver-manifest.json"
BUILD_NORMAL="$REPO_ROOT/drivers/broadcom-wl/build-normal.sh"
BUILD_BUNDLE="$BUNDLE_DIR/build-wifi-distro-bundle.sh"
PATCH_FILE="$REPO_ROOT/drivers/broadcom-wl/patches/normal-distro-kernel-7.3-strscpy.patch"
for f in "$MANIFEST_FILE" "$BUILD_NORMAL" "$BUILD_BUNDLE" "$PATCH_FILE"; do
    [[ -f "$f" ]] || die "required repository file missing: $f"
done

log "target: $DISTRO_PRETTY ($DISTRO_ID $DISTRO_VERSION), kernel $KVER, headers $HEADERS"
log "official source package pin + local network configuration; notice: broadcom-sta/firmware are proprietary (Broadcom SLA), do not publish artifacts"

mkdir -p "$WORK/source-cache"
SRC_URL=$(jq -r '.driver.source_package.url' "$MANIFEST_FILE") || die "cannot read source package URL from manifest"
SRC_SHA=$(jq -r '.driver.source_package.sha256' "$MANIFEST_FILE") || die "cannot read source package SHA-256 from manifest"
SRC_SIZE=$(jq -r '.driver.source_package.size' "$MANIFEST_FILE") || die "cannot read source package size from manifest"
SRC_VER=$(jq -r '.driver.source_package.version' "$MANIFEST_FILE") || die "cannot read source package version from manifest"
require_official_url "$SRC_URL" "broadcom-sta source package"
fetch_pinned "$SRC_URL" "$(basename "$SRC_URL")" "$SRC_SHA" "$SRC_SIZE" "$WORK/source-cache" "broadcom-sta source package"
SOURCE_DEB="$WORK/source-cache/$(basename "$SRC_URL")"

log "building wl.ko and driver .deb for kernel $KVER"
DRIVER_OUT="$WORK/driver-output.env"
bash "$BUILD_NORMAL" \
    --source-deb "$SOURCE_DEB" \
    --headers "$HEADERS" \
    --kver "$KVER" \
    --work "$WORK/driver" \
    --out "$WORK/driver-out" \
    --distro-id "$DISTRO_ID" \
    --distro-version "$DISTRO_VERSION" >"$DRIVER_OUT" \
    || die "normal-distro driver build failed"

field() { sed -n "s/^$1=//p" "$DRIVER_OUT" | tail -n1; }
WLKO=$(field WLKO_PATH)
WLKO_SHA=$(field WLKO_SHA256)
WLKO_SIZE=$(field WLKO_SIZE)
DRIVER_DEB=$(field DEB_PATH)
DRIVER_DEB_SHA=$(field DEB_SHA256)
DRIVER_DEB_SIZE=$(field DEB_SIZE)
[[ -n "$WLKO" && -f "$WLKO" && -n "$DRIVER_DEB" && -f "$DRIVER_DEB" ]] \
    || die "driver build did not report wl.ko/.deb paths"

# ---- runtime userspace package closure from official configured APT sources ----
SEEDS=(wpasupplicant iw rfkill wireless-regdb isc-dhcp-client iputils-ping)
DEPS_LIST="$WORK/runtime-deps.raw"
apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances "${SEEDS[@]}" 2>/dev/null \
    | awk '$1 == "Depends:" || $1 == "PreDepends:" { print $2; next }' \
    | sed 's/[<>]//g' >"$DEPS_LIST" || true
{
    printf '%s\n' "${SEEDS[@]}"
    printf '%s\n' "$(cat "$DEPS_LIST")"
} | sed '/^$/d' | sort -u >"$WORK/runtime-packages.raw"

PKG_LIST="$WORK/runtime-packages.txt"
: >"$PKG_LIST"
while IFS= read -r pkg; do
    [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || continue
    cand=$(apt-cache policy "$pkg" 2>/dev/null | awk '/^[[:space:]]*Candidate:/ { print $2; exit }')
    [[ -n "$cand" && "$cand" != "(none)" ]] || continue
    printf '%s\n' "$pkg" >>"$PKG_LIST"
done <"$WORK/runtime-packages.raw"
for seed in "${SEEDS[@]}"; do
    grep -qxF "$seed" "$PKG_LIST" || die "required runtime package unavailable in configured APT sources: $seed"
done
mapfile -t PKG_NAMES <"$PKG_LIST"
[[ ${#PKG_NAMES[@]} -gt 0 ]] || die "failed to resolve runtime package closure"

APTDIR="$WORK/apt-debs"
rm -rf "$APTDIR"
mkdir -p "$APTDIR"
log "downloading ${#PKG_NAMES[@]} runtime packages from configured distro APT sources (offline closure)"
if ! (cd "$APTDIR" && apt-get download "${PKG_NAMES[@]}") >"$WORK/apt-download.log" 2>&1; then
    log "batch apt-get download failed; retrying packages individually"
    rm -f "$APTDIR"/*.deb
    for pkg in "${PKG_NAMES[@]}"; do
        (cd "$APTDIR" && apt-get download "$pkg") >/dev/null 2>&1 \
            || log "warning: skipping unavailable runtime package $pkg"
    done
fi
if ! compgen -G "$APTDIR/*.deb" >/dev/null; then
    die "apt-get download produced no .deb files; see $WORK/apt-download.log"
fi
for seed in "${SEEDS[@]}"; do
    found=0
    for f in "$APTDIR"/*.deb; do
        [[ -f "$f" ]] || continue
        if [[ "$(dpkg-deb -f "$f" Package 2>/dev/null || true)" == "$seed" ]]; then
            found=1
            break
        fi
    done
    ((found == 1)) || die "required runtime package was not downloaded: $seed (see $WORK/apt-download.log)"
done

# ---- assemble payload ----
PAYLOAD="$WORK/payload"
rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD/debs"
install -m 644 "$WLKO" "$PAYLOAD/wl.ko"
install -m 644 "$DRIVER_DEB" "$PAYLOAD/debs/$(basename "$DRIVER_DEB")"
for f in "$APTDIR"/*.deb; do
    [[ -f "$f" ]] || continue
    install -m 644 "$f" "$PAYLOAD/debs/$(basename "$f")"
done

: >"$PAYLOAD/packages.tsv"
for f in "$PAYLOAD/debs"/*.deb; do
    pkg=$(dpkg-deb -f "$f" Package)
    ver=$(dpkg-deb -f "$f" Version)
    arch=$(dpkg-deb -f "$f" Architecture)
    sha=$(sha256sum "$f" | awk '{print $1}')
    size=$(stat -c %s "$f")
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pkg" "$ver" "$arch" "$(basename "$f")" "$sha" "$size" >>"$PAYLOAD/packages.tsv"
done
LC_ALL=C sort -t$'\t' -k4,4 "$PAYLOAD/packages.tsv" -o "$PAYLOAD/packages.tsv"

PATCH_SHA=$(sha256sum "$PATCH_FILE" | awk '{print $1}')
{
    printf 'PWE_DISTRO_ID=%q\n' "$DISTRO_ID"
    printf 'PWE_DISTRO_VERSION=%q\n' "$DISTRO_VERSION"
    printf 'PWE_DISTRO_CODENAME=%q\n' "$DISTRO_CODENAME"
    printf 'PWE_DISTRO_PRETTY=%q\n' "$DISTRO_PRETTY"
    printf 'PWE_KVER=%q\n' "$KVER"
    printf 'PWE_KARCH=%q\n' amd64
    printf 'PWE_WL_KO_SHA256=%q\n' "$WLKO_SHA"
    printf 'PWE_WL_KO_SIZE=%q\n' "$WLKO_SIZE"
    printf 'PWE_DRIVER_DEB=%q\n' "$(basename "$DRIVER_DEB")"
    printf 'PWE_DRIVER_DEB_SHA256=%q\n' "$DRIVER_DEB_SHA"
    printf 'PWE_DRIVER_DEB_SIZE=%q\n' "$DRIVER_DEB_SIZE"
    printf 'PWE_SOURCE_PKG_VERSION=%q\n' "$SRC_VER"
    printf 'PWE_SOURCE_DEB_SHA256=%q\n' "$SRC_SHA"
    printf 'PWE_PATCH_SHA256=%q\n' "$PATCH_SHA"
} >"$PAYLOAD/distro.env"

(
    cd "$PAYLOAD"
    find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort |
        xargs -r sha256sum >"$PAYLOAD/SHA256SUMS"
)

log "building normal-distro bundle zip"
bash "$BUILD_BUNDLE" \
    --payload "$PAYLOAD" \
    --out "$OUT_DIR" \
    --work "$WORK/bundle"

log "done: normal-distro artifacts in $OUT_DIR (git-ignored; do not publish non-free outputs)"
