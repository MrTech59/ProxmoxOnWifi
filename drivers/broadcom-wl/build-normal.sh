#!/usr/bin/env bash
# Build the Broadcom wl module for a normal Linux distro kernel and package
# it as an installable .deb. Uses the pinned official Debian non-free
# broadcom-sta source package and official target kernel headers; applies the
# normal-distro Linux 7.3 strscpy compatibility patch before compiling.
#
# This is the Phase 3 normal-distro build helper. The Proxmox pinned workflow
# remains in build-wl.sh and is not modified by this script.
#
# Usage:
#   bash drivers/broadcom-wl/build-normal.sh \
#       --source-deb FILE --headers DIR --kver KVER --work DIR --out DIR \
#       --distro-id debian --distro-version 13
#
# Outputs key/value lines (WLKO_PATH, WLKO_SHA256, WLKO_SIZE, DEB_PATH,
# DEB_SHA256, DEB_SIZE, KVER, KARCH).

set -Eeuo pipefail
umask 022

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)
PATCH_FILE="${PWE_DISTRO_PATCH:-$REPO_ROOT/drivers/broadcom-wl/patches/normal-distro-kernel-7.3-strscpy.patch}"

SOURCE_DEB=''
HEADERS=''
KVER=''
WORK='/var/tmp/pwe-distro-driver'
OUT='/var/tmp/pwe-distro-driver/out'
DISTRO_ID='debian'
DISTRO_VERSION='13'

usage() {
    sed -n '2,/^$/p' "$0"
}

die() { printf 'build-normal: error: %s\n' "$*" >&2; exit 1; }
log() { printf 'build-normal: %s\n' "$*" >&2; }

while (($#)); do
    case "$1" in
        --source-deb) [[ $# -ge 2 ]] || die "--source-deb needs a file"; SOURCE_DEB=$2; shift 2 ;;
        --headers) [[ $# -ge 2 ]] || die "--headers needs a directory"; HEADERS=$2; shift 2 ;;
        --kver) [[ $# -ge 2 ]] || die "--kver needs a value"; KVER=$2; shift 2 ;;
        --work) [[ $# -ge 2 ]] || die "--work needs a directory"; WORK=$2; shift 2 ;;
        --out) [[ $# -ge 2 ]] || die "--out needs a directory"; OUT=$2; shift 2 ;;
        --distro-id) [[ $# -ge 2 ]] || die "--distro-id needs a value"; DISTRO_ID=$2; shift 2 ;;
        --distro-version) [[ $# -ge 2 ]] || die "--distro-version needs a value"; DISTRO_VERSION=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

[[ -n "$SOURCE_DEB" && -f "$SOURCE_DEB" ]] || die "--source-deb is required and must exist: ${SOURCE_DEB:-<missing>}"
[[ -f "$PATCH_FILE" ]] || die "normal-distro compatibility patch missing: $PATCH_FILE"

if [[ -z "$HEADERS" ]]; then
    HEADERS="/lib/modules/$(uname -r)/build"
fi
[[ -d "$HEADERS" ]] || die "kernel headers directory missing: $HEADERS (install target kernel headers first)"
HEADERS=$(readlink -f "$HEADERS" 2>/dev/null || printf '%s' "$HEADERS")

if [[ -z "$KVER" ]]; then
    if [[ -r "$HEADERS/include/config/kernel.release" ]]; then
        KVER=$(cat "$HEADERS/include/config/kernel.release")
    else
        base=$(basename "$HEADERS")
        case "$base" in
            linux-headers-*) KVER=${base#linux-headers-} ;;
            *) die "--kver is required when kernel headers path has no include/config/kernel.release and is not named linux-headers-<kver>: $HEADERS" ;;
        esac
    fi
fi
KVER=${KVER//[[:space:]]/}
[[ -n "$KVER" ]] || die "could not determine kernel release for headers: $HEADERS"

for tool in dpkg-deb make gcc nproc nm tar patch sha256sum install; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
MODINFO_BIN=$(command -v modinfo || true)
[ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
[ -x "$MODINFO_BIN" ] || die "modinfo not found"

for f in Makefile Module.symvers .config; do
    [[ -f "$HEADERS/$f" ]] || die "kernel headers missing $f: $HEADERS"
done

WORK=$(realpath -m "$WORK")
OUT=$(realpath -m "$OUT")
[[ "$WORK" != "/" && "$OUT" != "/" ]] || die "unsafe work/out directory"
[[ "$WORK" != "$REPO_ROOT" && "$OUT" != "$REPO_ROOT" ]] || die "refusing repository root as work/out"

log "kernel $KVER; headers $HEADERS; compiler $(gcc --version | head -n1)"
rm -rf "$WORK/src" "$WORK/extract"
mkdir -p "$WORK/extract" "$OUT"
dpkg-deb -x "$SOURCE_DEB" "$WORK/extract"

STA_SRC=$(find "$WORK/extract/usr/src" -mindepth 1 -maxdepth 1 -type d -name 'broadcom-sta-*' | head -n1)
[[ -n "$STA_SRC" && -f "$STA_SRC/dkms.conf" ]] || die "broadcom-sta source directory missing in $SOURCE_DEB"
COPYRIGHT_FILE="$WORK/extract/usr/share/doc/broadcom-sta-dkms/copyright"
[[ -f "$COPYRIGHT_FILE" ]] || die "Broadcom copyright/license file missing from source package"
cp -a "$STA_SRC" "$WORK/src"

log "applying normal-distro compatibility patch: $PATCH_FILE"
patch -d "$WORK/src" -p1 <"$PATCH_FILE" >/dev/null || die "failed to apply compatibility patch to broadcom-sta source"

log "compiling wl.ko against $KVER"
if ! (cd "$WORK/src" && make KBUILD_DIR="$HEADERS" -j"$(nproc)") >"$WORK/build.log" 2>&1; then
    printf 'build-normal: compile failed; last 80 log lines:\n' >&2
    tail -n 80 "$WORK/build.log" >&2 || true
    exit 1
fi

WLKO="$WORK/src/wl.ko"
[[ -f "$WLKO" ]] || die "build did not produce $WLKO"
MODINFO="$("$MODINFO_BIN" "$WLKO")"
printf '%s\n' "$MODINFO" | awk -v k="$KVER" '$1 == "vermagic:" { if ($2 == k) ok = 1 } END { exit(ok ? 0 : 1) }' \
    || die "wl.ko vermagic does not match $KVER"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
    || die "wl.ko does not declare cfg80211 dependency"
printf '%s\n' "$MODINFO" | grep -q '^alias:.*pci:v\*d\*sv\*sd\*bc02sc80i\*' \
    || die "wl.ko lacks expected Broadcom PCI modalias"
printf '%s\n' "$MODINFO" | grep -q '^license:.*MIXED/Proprietary' \
    || die "wl.ko license tag unexpected"
if nm -u "$WLKO" | grep -qi request_firmware; then
    die "wl.ko unexpectedly references external firmware loading"
fi

log "packaging driver .deb for $KVER ($DISTRO_ID $DISTRO_VERSION)"
UNPACK=$(mktemp -d)
trap 'rm -rf "$UNPACK"' EXIT
PACK_OUT=$(MODINFO_BIN="$MODINFO_BIN" bash "$SCRIPT_DIR/package-distro-deb.sh" \
    --wlko "$WLKO" --outdir "$OUT" --copyright "$COPYRIGHT_FILE" \
    --kver "$KVER" --distro-id "$DISTRO_ID" --distro-version "$DISTRO_VERSION") \
    || die "driver .deb packaging failed"
DEB=$(printf '%s\n' "$PACK_OUT" | sed -n 's/^DEB=//p' | tail -n1)
[[ -n "$DEB" && -f "$DEB" ]] || die "driver .deb path not returned by package-distro-deb.sh"

WLKO_SHA=$(sha256sum "$WLKO" | awk '{print $1}')
WLKO_SIZE=$(stat -c %s "$WLKO")
DEB_SHA=$(sha256sum "$DEB" | awk '{print $1}')
DEB_SIZE=$(stat -c %s "$DEB")
log "wl.ko: $WLKO_SHA ($WLKO_SIZE bytes)"
log "deb: $DEB_SHA ($DEB_SIZE bytes)"
printf 'WLKO_PATH=%s\n' "$WLKO"
printf 'WLKO_SHA256=%s\n' "$WLKO_SHA"
printf 'WLKO_SIZE=%s\n' "$WLKO_SIZE"
printf 'DEB_PATH=%s\n' "$DEB"
printf 'DEB_SHA256=%s\n' "$DEB_SHA"
printf 'DEB_SIZE=%s\n' "$DEB_SIZE"
printf 'KVER=%s\n' "$KVER"
printf 'KARCH=amd64\n'
