#!/usr/bin/env bash
# Proxmox VE host-bundle build workflow (dispatched by bundle/build-locally.sh).
#
# Downloads pinned artifacts ONLY from official upstream hosts:
#   - https://deb.debian.org        (Debian main + non-free broadcom-sta)
#   - https://security.debian.org   (Debian security)
#   - https://download.proxmox.com  (Proxmox kernel headers)
# Every download is SHA-256/size verified, the Broadcom wl driver is compiled
# locally against the pinned Proxmox headers, then the payload, prerequisite
# packages and install.zip are assembled. No binaries are stored in Git.
#
# Legal notice: Debian's broadcom-sta-dkms package and its embedded Broadcom
# firmware are non-free (Broadcom Software License Agreement). This script only
# fetches Debian's official package and builds it locally for a Broadcom
# device; it grants no rights to redistribute the compiled driver or bundle.
# Do not commit or publish the generated artifacts.
#
# Requirements: Debian 13 (or WSL2 Debian 13) with curl, ca-certificates,
# build-essential, bc, dpkg-dev, kmod, binutils, jq, perl, zip, unzip.
# The driver build directory is fixed at /var/tmp/pwe-wlbuild because the
# manifest pins the reproducible wl.ko/.deb hashes built from that path.
#
# Output (git-ignored): dist/pwe-wifi-bundle-pve<release>-<kernel>.zip (+ .sha256)
#
# Usage:
#   bash bundle/build-locally.sh --target proxmox [options]
#   bash bundle/lib/mode-proxmox.sh [options]
# Options:
#   --work DIR   Scratch/cache root (default: /var/tmp/pwe-local-bundle)
#   --out DIR    Output directory for the zip (default: <repo>/dist)
#   --help       Show this help

set -Eeuo pipefail
umask 022

MODE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_DIR=$(cd -- "$MODE_DIR/.." && pwd)
REPO_ROOT=$(cd -- "$BUNDLE_DIR/.." && pwd)

WORK=/var/tmp/pwe-local-bundle
OUT_DIR="$REPO_ROOT/dist"
DRIVER_WORK=/var/tmp/pwe-wlbuild

log() { printf 'build-locally: %s\n' "$*" >&2; }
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

while (($#)); do
    case "$1" in
        --work) [[ $# -ge 2 ]] || die "--work needs a directory"; WORK=$2; shift 2 ;;
        --out) [[ $# -ge 2 ]] || die "--out needs a directory"; OUT_DIR=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

for tool in curl sha256sum md5sum sha1sum dpkg-deb make gcc bc nproc nm tar jq perl \
    zip unzip stat find sort xargs realpath awk sed grep; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (install it from your Debian/Ubuntu archive first)"
done
command -v modinfo >/dev/null 2>&1 || [[ -x /usr/sbin/modinfo ]] \
    || die "required tool not found: modinfo (install kmod)"

MANIFEST_FILE="$REPO_ROOT/drivers/wifi-driver-manifest.json"
EXTRA_TSV="$BUNDLE_DIR/extra-packages.tsv"
BUILD_WL="$REPO_ROOT/drivers/broadcom-wl/build-wl.sh"
BUILD_PAYLOAD="$REPO_ROOT/iso/build-wifi-payload.sh"
BUILD_BUNDLE="$BUNDLE_DIR/build-wifi-bundle.sh"
for f in "$MANIFEST_FILE" "$EXTRA_TSV" "$BUILD_WL" "$BUILD_PAYLOAD" "$BUILD_BUNDLE"; do
    [[ -f "$f" ]] || die "required repository file missing: $f"
done

WORK=$(realpath -m "$WORK")
OUT_DIR=$(realpath -m "$OUT_DIR")
[[ "$WORK" != "/" && "$OUT_DIR" != "/" ]] || die "unsafe work/out directory"
[[ "$WORK" != "$REPO_ROOT" && "$OUT_DIR" != "$REPO_ROOT" ]] \
    || die "refusing to use the repository root as work/out directory"
[[ "$DRIVER_WORK" == "/var/tmp/pwe-wlbuild" ]] \
    || die "driver work dir must be /var/tmp/pwe-wlbuild for the pinned reproducible hashes"

validate_sources() {
    local urls url name _ver _fn _sha _size
    log "validating pinned sources (official Debian/Proxmox hosts only)"
    jq -e '
        .schema == "pwe-wifi-driver-manifest/v1" and
        (.proxmox.kernel.headers_package.url | type == "string") and
        (.packages.target_pool_add | type == "array" and length > 0)
    ' "$MANIFEST_FILE" >/dev/null || die "invalid driver manifest: $MANIFEST_FILE"
    urls=$(jq -r '.. | strings | select(test("^[A-Za-z][A-Za-z0-9+.-]*://"))' "$MANIFEST_FILE") \
        || die "cannot read URLs from manifest"
    while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        require_official_url "$url" "manifest URL"
    done <<< "$urls"
    while IFS=$'\t' read -r name _ver _fn url _sha _size; do
        case "$name" in ''|'#'*) continue ;; esac
        require_official_url "$url" "extra package $name"
    done < "$EXTRA_TSV"
}

fetch_official_pinned() { # <url> <filename> <sha256> <size> <dest-dir> <label>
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

prepare_official_pool() {
    local pool_dir=$1 name _ver filename url sha size pool_count=0
    mkdir -p "$pool_dir"
    while IFS=$'\t' read -r name _ver filename url sha size; do
        case "$name" in ''|'#'*) continue ;; esac
        case "$name" in
            libnl-3-200|libnl-route-3-200)
                fetch_official_pinned "$url" "$filename" "$sha" "$size" "$pool_dir" "official pool package $name"
                pool_count=$((pool_count + 1))
                ;;
        esac
    done < "$EXTRA_TSV"
    [[ "$pool_count" -eq 2 ]] \
        || die "expected libnl-3-200 and libnl-route-3-200 in bundle/extra-packages.tsv (found $pool_count)"
}

validate_sources
mkdir -p "$WORK"
POOL_DIR="$WORK/official-pool"
PAYLOAD_WORK="$WORK/payload-work"
PAYLOAD_OUT="$WORK/payload"
PAYLOAD_CACHE="$WORK/payload-cache"
EXTRA_CACHE="$WORK/extra-cache"
BUNDLE_WORK="$WORK/bundle-work"

log "official sources only: deb.debian.org, security.debian.org, download.proxmox.com"
log "notice: broadcom-sta/firmware are proprietary (Broadcom SLA); built locally only, do not redistribute artifacts"

prepare_official_pool "$POOL_DIR"

log "building Broadcom wl locally against pinned Proxmox headers"
env WORK="$DRIVER_WORK" bash "$BUILD_WL"

log "building payload from pinned official packages"
bash "$BUILD_PAYLOAD" \
    --manifest "$MANIFEST_FILE" \
    --work "$PAYLOAD_WORK" \
    --out "$PAYLOAD_OUT" \
    --debs-cache "$PAYLOAD_CACHE" \
    --driver-work "$DRIVER_WORK" \
    --pool-dir "$POOL_DIR"

log "building host bundle zip"
bash "$BUILD_BUNDLE" \
    --payload "$PAYLOAD_OUT" \
    --out "$OUT_DIR" \
    --extra-cache "$EXTRA_CACHE" \
    --work "$BUNDLE_WORK"

log "done: artifacts in $OUT_DIR (git-ignored; do not publish non-free outputs)"
