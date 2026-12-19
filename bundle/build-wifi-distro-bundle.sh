#!/usr/bin/env bash
# Build the offline Wi-Fi host bundle (zip) for a normal Linux distro from a
# prepared payload directory.
#
# Inputs:
#   - payload built by bundle/lib/mode-distro.sh: wl.ko, driver + userspace
#     .debs, distro.env, packages.tsv, SHA256SUMS
#   - repo sources: bundle/install-wifi-distro.sh, bundle/README-distro.md,
#     distro-net/bin/pwe-distro-net-apply.sh, installer/wifi/lib/*.sh
#
# Output (ignored by Git):
#   dist/pwe-wifi-distro-<id>-<version>-<arch>-<kernel>.zip (+ .sha256)
#
# Usage:
#   bash bundle/build-wifi-distro-bundle.sh --payload DIR [options]
# Options:
#   --payload DIR       Built payload directory (required)
#   --out DIR           Output directory (default: <repo>/dist)
#   --work DIR          Scratch directory (default: /var/tmp/pwe-distro-bundle-work)
#   --net-dir DIR       distro-net tree (default: <repo>/distro-net)
#   --wifi-lib-dir DIR  installer/wifi/lib directory (default: <repo>/installer/wifi/lib)
#   --readme FILE       Bundle README (default: <repo>/bundle/README-distro.md)
#   --help              Show this help

set -Eeuo pipefail
umask 022

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$BUNDLE_DIR/.." && pwd)

PAYLOAD_DIR=''
OUT_DIR="$REPO_ROOT/dist"
WORK=/var/tmp/pwe-distro-bundle-work
NET_DIR="$REPO_ROOT/distro-net"
WIFI_LIB_DIR="$REPO_ROOT/installer/wifi/lib"
README_FILE="$BUNDLE_DIR/README-distro.md"

log() { printf 'build-wifi-distro-bundle: %s\n' "$*" >&2; }
die() { printf 'build-wifi-distro-bundle: error: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^$/p' "$0"
}

while (($#)); do
    case "$1" in
        --payload) [[ $# -ge 2 ]] || die "--payload needs a directory"; PAYLOAD_DIR=$2; shift 2 ;;
        --out) [[ $# -ge 2 ]] || die "--out needs a directory"; OUT_DIR=$2; shift 2 ;;
        --work) [[ $# -ge 2 ]] || die "--work needs a directory"; WORK=$2; shift 2 ;;
        --net-dir) [[ $# -ge 2 ]] || die "--net-dir needs a directory"; NET_DIR=$2; shift 2 ;;
        --wifi-lib-dir) [[ $# -ge 2 ]] || die "--wifi-lib-dir needs a directory"; WIFI_LIB_DIR=$2; shift 2 ;;
        --readme) [[ $# -ge 2 ]] || die "--readme needs a file"; README_FILE=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

[[ -n "$PAYLOAD_DIR" && -d "$PAYLOAD_DIR" ]] || die "--payload is required and must be a directory"
[[ -f "$PAYLOAD_DIR/distro.env" ]] || die "payload distro.env missing: $PAYLOAD_DIR/distro.env"
[[ -f "$PAYLOAD_DIR/SHA256SUMS" ]] || die "payload SHA256SUMS missing"
[[ -f "$BUNDLE_DIR/install-wifi-distro.sh" ]] || die "bundle/install-wifi-distro.sh missing"
[[ -f "$README_FILE" ]] || die "bundle README missing: $README_FILE"
[[ -f "$NET_DIR/bin/pwe-distro-net-apply.sh" ]] || die "distro-net apply script missing: $NET_DIR/bin/pwe-distro-net-apply.sh"
for lib in pwe-wifi-common.sh pwe-wifi-backend.sh; do
    [[ -f "$WIFI_LIB_DIR/$lib" ]] || die "wifi library missing: $WIFI_LIB_DIR/$lib"
done

for tool in sha256sum stat find sort xargs zip unzip install; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

# shellcheck source=/dev/null
source "$PAYLOAD_DIR/distro.env"
: "${PWE_DISTRO_ID:?distro.env missing PWE_DISTRO_ID}"
: "${PWE_DISTRO_VERSION:?distro.env missing PWE_DISTRO_VERSION}"
: "${PWE_KVER:?distro.env missing PWE_KVER}"
: "${PWE_KARCH:?distro.env missing PWE_KARCH}"
: "${PWE_DRIVER_DEB:?distro.env missing PWE_DRIVER_DEB}"
[[ -f "$PAYLOAD_DIR/wl.ko" ]] || die "payload/wl.ko missing"
[[ -f "$PAYLOAD_DIR/debs/$PWE_DRIVER_DEB" ]] || die "payload driver .deb missing: payload/debs/$PWE_DRIVER_DEB"
[[ -d "$PAYLOAD_DIR/debs" ]] || die "payload/debs missing"

log "verifying payload checksums"
( cd "$PAYLOAD_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "payload checksum verification failed"

WORK=$(realpath -m "$WORK")
OUT_DIR=$(realpath -m "$OUT_DIR")
[[ "$WORK" != "/" && "$OUT_DIR" != "/" ]] || die "unsafe work/out directory"
[[ "$WORK" != "$REPO_ROOT" && "$OUT_DIR" != "$REPO_ROOT" ]] || die "refusing repository root as work/out"

safe_name() {
    printf '%s' "$1" | sed 's/[^A-Za-z0-9._+-]/_/g'
}
ZIP_ID=$(safe_name "$PWE_DISTRO_ID")
ZIP_VER=$(safe_name "$PWE_DISTRO_VERSION")
ZIP_ARCH=$(safe_name "$PWE_KARCH")
ZIP_KVER=$(safe_name "$PWE_KVER")
ZIP_NAME="pwe-wifi-distro-${ZIP_ID}-${ZIP_VER}-${ZIP_ARCH}-${ZIP_KVER}.zip"

STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/pwe-wifi-distro/payload/debs"
BD="$STAGE/pwe-wifi-distro"

install -m 755 "$BUNDLE_DIR/install-wifi-distro.sh" "$BD/install.sh"
install -m 644 "$README_FILE" "$BD/README.md"
install -m 644 "$PAYLOAD_DIR/distro.env" "$BD/payload/distro.env"
install -m 644 "$PAYLOAD_DIR/wl.ko" "$BD/payload/wl.ko"
install -m 644 "$PAYLOAD_DIR/packages.tsv" "$BD/payload/packages.tsv"
install -m 644 "$PAYLOAD_DIR/SHA256SUMS" "$BD/payload/SHA256SUMS"
for deb in "$PAYLOAD_DIR/debs"/*.deb; do
    [[ -f "$deb" ]] || continue
    install -m 644 "$deb" "$BD/payload/debs/$(basename "$deb")"
done

mkdir -p "$BD/distro-net/bin"
install -m 755 "$NET_DIR/bin/pwe-distro-net-apply.sh" "$BD/distro-net/bin/pwe-distro-net-apply.sh"
if [[ -f "$NET_DIR/README.md" ]]; then
    install -m 644 "$NET_DIR/README.md" "$BD/distro-net/README.md"
fi
mkdir -p "$BD/wifi/lib"
install -m 644 "$WIFI_LIB_DIR/pwe-wifi-common.sh" "$BD/wifi/lib/pwe-wifi-common.sh"
install -m 644 "$WIFI_LIB_DIR/pwe-wifi-backend.sh" "$BD/wifi/lib/pwe-wifi-backend.sh"

if find "$BD" -type l | grep -q .; then
    die "staged bundle contains symlinks; refusing to create symlink-dependent zip"
fi

(
    cd "$BD"
    find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort |
        xargs -r sha256sum >"$BD/SHA256SUMS"
)

mkdir -p "$OUT_DIR"
OUT_ZIP="$OUT_DIR/$ZIP_NAME"
rm -f "$OUT_ZIP" "$OUT_ZIP.sha256"
log "creating zip: $OUT_ZIP"
( cd "$STAGE" && zip -X -y -r -q "$OUT_ZIP" pwe-wifi-distro ) || die "zip creation failed"
if command -v unzip >/dev/null 2>&1; then
    unzip -tq "$OUT_ZIP" >/dev/null || die "zip integrity check failed"
fi
SHA=$(sha256sum "$OUT_ZIP" | awk '{print $1}')
SIZE=$(stat -c %s "$OUT_ZIP")
printf '%s  %s\n' "$SHA" "$ZIP_NAME" >"$OUT_ZIP.sha256"

DEB_COUNT=$(find "$BD/payload/debs" -maxdepth 1 -type f -name '*.deb' | wc -l)
log "bundle: $OUT_ZIP"
log "size:   $SIZE bytes"
log "sha256: $SHA"
log "distro: $PWE_DISTRO_ID $PWE_DISTRO_VERSION ($PWE_KARCH)"
log "kernel: $PWE_KVER"
log "debs:   $DEB_COUNT"
