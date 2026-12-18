#!/usr/bin/env bash
# Build the offline Proxmox Wi-Fi host bundle (zip) for the Mac mini 2014.
#
# The zip contains install.sh plus every resource it needs on an installed
# Proxmox VE 9.3-1 host: wl.ko, the seven pinned Wi-Fi .debs, missing
# prerequisite .debs for offline dpkg -i, the staged userspace tools/regdb
# payload, the T5 Wi-Fi connect CLI, and the T6/T7 host-net/guest-net trees.
#
# Inputs:
#   - payload built by iso/build-wifi-payload.sh (default /var/tmp/pwe-wifi-payload/payload)
#   - bundle/extra-packages.tsv (pinned Debian trixie prerequisite debs)
#   - repo sources: bundle/install-wifi.sh, bundle/README.md, installer/wifi,
#     host-net, guest-net
#
# Output (ignored by Git):
#   dist/pwe-wifi-bundle-pve<release>-<kernel>.zip (+ .sha256)
#
# Usage:
#   bash bundle/build-wifi-bundle.sh [options]
# Options:
#   --payload DIR       Built payload directory (default: /var/tmp/pwe-wifi-payload/payload)
#   --out DIR           Output directory (default: <repo>/dist)
#   --extra-cache DIR   Verified extra-.deb download cache (default: /var/tmp/pwe-bundle-cache)
#   --work DIR          Scratch directory (default: /var/tmp/pwe-bundle-work)
#   --help              Show this help

set -Eeuo pipefail
umask 022

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$BUNDLE_DIR/.." && pwd)

PAYLOAD_DIR=/var/tmp/pwe-wifi-payload/payload
OUT_DIR="$REPO_ROOT/dist"
EXTRA_CACHE=/var/tmp/pwe-bundle-cache
WORK=/var/tmp/pwe-bundle-work

log() { printf 'build-wifi-bundle: %s\n' "$*" >&2; }
die() { printf 'build-wifi-bundle: error: %s\n' "$*" >&2; exit 1; }

require_official_url() { # <url> <label>
    case "$1" in
        https://deb.debian.org/*|https://security.debian.org/*|https://download.proxmox.com/*) ;;
        *) die "refusing non-official source URL for $2: $1 (official hosts: deb.debian.org, security.debian.org, download.proxmox.com)" ;;
    esac
}

usage() {
    sed -n '2,/^$/p' "$0"
}

while (($#)); do
    case "$1" in
        --payload) PAYLOAD_DIR=$2; shift 2 ;;
        --out) OUT_DIR=$2; shift 2 ;;
        --extra-cache) EXTRA_CACHE=$2; shift 2 ;;
        --work) WORK=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown option '$1' (use --help)" ;;
    esac
done

for tool in sha256sum curl dpkg-deb stat find sort xargs zip; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

PAYLOAD_DIR=$(realpath -m "$PAYLOAD_DIR")
OUT_DIR=$(realpath -m "$OUT_DIR")
EXTRA_CACHE=$(realpath -m "$EXTRA_CACHE")
WORK=$(realpath -m "$WORK")
[[ -d "$PAYLOAD_DIR" ]] || die "payload directory not found: $PAYLOAD_DIR"
[[ -f "$PAYLOAD_DIR/.pwe-wifi-payload" ]] || die "not a built payload directory (missing .pwe-wifi-payload): $PAYLOAD_DIR"
[[ -f "$PAYLOAD_DIR/wl.ko" && -d "$PAYLOAD_DIR/debs" && -d "$PAYLOAD_DIR/live-files" ]] \
    || die "payload is incomplete: $PAYLOAD_DIR"
[[ "$WORK" != '/' && "$OUT_DIR" != '/' ]] || die "unsafe work/out directory"
[[ "$WORK" != "$REPO_ROOT" ]] || die "refusing to use the repository root as scratch work directory"

PAYLOAD_ENV="$PAYLOAD_DIR/live-files/usr/share/proxmox-wifi/share/pwe-wifi-payload.env"
[[ -f "$PAYLOAD_ENV" ]] || die "payload env missing: $PAYLOAD_ENV"
# shellcheck source=/dev/null
source "$PAYLOAD_ENV"
: "${PWE_KVER:?payload env missing PWE_KVER}"
: "${PWE_WL_KO_SHA256:?payload env missing PWE_WL_KO_SHA256}"
: "${PWE_WL_KO_SIZE:?payload env missing PWE_WL_KO_SIZE}"
: "${PWE_TARGET_PACKAGE_FILES:?payload env missing PWE_TARGET_PACKAGE_FILES}"

PVE_RELEASE=$(sed -n '/"proxmox": {/,/"kernel": {/ s/.*"version":[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$REPO_ROOT/drivers/wifi-driver-manifest.json" | head -n 1)
[[ -n "$PVE_RELEASE" ]] || die "cannot read Proxmox version from driver manifest"
ZIP_NAME="pwe-wifi-bundle-pve${PVE_RELEASE}-${PWE_KVER}.zip"

log "verifying payload checksums"
( cd "$PAYLOAD_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "payload SHA256SUMS verification failed"
actual_wl_sha=$(sha256sum "$PAYLOAD_DIR/wl.ko" | awk '{print $1}')
actual_wl_size=$(stat -c %s "$PAYLOAD_DIR/wl.ko")
[[ "$actual_wl_sha" == "$PWE_WL_KO_SHA256" && "$actual_wl_size" == "$PWE_WL_KO_SIZE" ]] \
    || die "payload wl.ko does not match the pinned hash/size"

# The bundle installer relies on --role support in host-net apply and on the
# payload hook's --payload-dir/--wifi-state-dir/--hostnet-hook options.
grep -q -- '--role) ROLE_OVERRIDE=' "$REPO_ROOT/host-net/bin/pwe-host-net-apply.sh" \
    || die "host-net apply lacks --role support (rebuild uses updated host-net/bin/pwe-host-net-apply.sh)"
grep -q -- '--payload-dir)' "$PAYLOAD_DIR/live-files/$PWE_INSTALLER_HOOK_PATH" \
    || die "payload hook lacks --payload-dir support"

# Syntax-check every script that goes into the bundle.
for f in \
    "$BUNDLE_DIR/install-wifi.sh" \
    "$REPO_ROOT/installer/wifi/bin/pwe-wifi-stage.sh" \
    "$REPO_ROOT/installer/wifi/lib/pwe-wifi-common.sh" \
    "$REPO_ROOT/installer/wifi/lib/pwe-wifi-backend.sh" \
    "$REPO_ROOT/installer/wifi/lib/pwe-wifi-persist.sh" \
    "$REPO_ROOT/host-net/bin/pwe-host-net-apply.sh" \
    "$REPO_ROOT/host-net/bin/pwe-host-net-recover.sh" \
    "$REPO_ROOT/host-net/bin/pwe-host-net-firstboot.sh" \
    "$REPO_ROOT/host-net/bin/pwe-host-net-repair.sh" \
    "$REPO_ROOT/host-net/lib/pwe-hostnet-common.sh" \
    "$REPO_ROOT/host-net/templates/dhclient-exit-proxmox-wifi.sh" \
    "$REPO_ROOT/guest-net/bin/pwe-guest-net-apply.sh" \
    "$REPO_ROOT/guest-net/bin/pwe-guestnat-apply.sh" \
    "$REPO_ROOT/guest-net/lib/pwe-guestnet-common.sh" \
    "$PAYLOAD_DIR/live-files/$PWE_INSTALLER_HOOK_PATH"
do
    bash -n "$f" || die "bash -n failed: $f"
done
perl -c "$REPO_ROOT/host-net/lib/pwe-hostnet-interfaces.pl" >/dev/null 2>&1 \
    || die "perl -c failed: host-net/lib/pwe-hostnet-interfaces.pl"

STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/pwe-wifi-bundle"
trap 'rm -rf "$STAGE"' EXIT
BD="$STAGE/pwe-wifi-bundle"

# --- payload ----------------------------------------------------------------
log "staging payload"
mkdir -p "$BD/payload"
cp -a "$PAYLOAD_DIR/." "$BD/payload/"

# The installed-host payload apply creates regulatory and libnl symlinks
# itself; it never reads symlinks from live-files. Drop them from the staged
# payload so extracting the zip with any tool (unzip, python3 -m zipfile,
# Windows Explorer) yields identical files and checksums.
while IFS= read -r -d '' link; do
    rm -f "$link"
done < <(find "$BD/payload/live-files" -type l -print0)
if [[ -f "$BD/payload/payload-files.tsv" ]]; then
    awk -F '\t' '$1 != "symlink"' "$BD/payload/payload-files.tsv" >"$BD/payload/payload-files.tsv.tmp"
    mv -f "$BD/payload/payload-files.tsv.tmp" "$BD/payload/payload-files.tsv"
fi
(
    cd "$BD/payload"
    find . -mindepth 1 -type f ! -path './SHA256SUMS' -printf '%P\n' \
        | LC_ALL=C sort | xargs -r sha256sum
) >"$BD/payload/SHA256SUMS"

# --- installer scripts and networking trees ---------------------------------
log "staging installer scripts"
mkdir -p "$BD/wifi" "$BD/host-net" "$BD/guest-net"
cp -a "$REPO_ROOT/installer/wifi/bin" "$BD/wifi/"
cp -a "$REPO_ROOT/installer/wifi/lib" "$BD/wifi/"
cp -a "$REPO_ROOT/installer/wifi/templates" "$BD/wifi/"
for tree in host-net guest-net; do
    cp -a "$REPO_ROOT/$tree/bin" "$BD/$tree/"
    cp -a "$REPO_ROOT/$tree/lib" "$BD/$tree/"
    cp -a "$REPO_ROOT/$tree/templates" "$BD/$tree/"
    [[ -f "$REPO_ROOT/$tree/README.md" ]] && cp -a "$REPO_ROOT/$tree/README.md" "$BD/$tree/README.md"
done
install -m 755 "$BUNDLE_DIR/install-wifi.sh" "$BD/install.sh"
[[ -f "$BUNDLE_DIR/README.md" ]] || die "bundle/README.md missing"
install -m 644 "$BUNDLE_DIR/README.md" "$BD/README.md"

# Payload live-files/templates keep their builder modes; ensure scripts are
# executable regardless of source checkout umask.
find "$BD" -type d -exec chmod 755 {} +
find "$BD" -type f \( -name '*.sh' -o -name '*.pl' \) -path '*/bin/*' -exec chmod 755 {} +
chmod 755 "$BD/install.sh"
chmod 644 "$BD"/*/lib/* 2>/dev/null || true

# --- extra prerequisite debs ------------------------------------------------
log "staging extra prerequisite packages"
mkdir -p "$EXTRA_CACHE" "$BD/extra-debs"
EXTRA_TSV="$BUNDLE_DIR/extra-packages.tsv"
[[ -f "$EXTRA_TSV" ]] || die "extra package list missing: $EXTRA_TSV"
extra_count=0
while IFS=$'\t' read -r name ver filename url sha size; do
    case "$name" in ''|'#'*) continue ;; esac
    require_official_url "$url" "extra package $name"
    dest="$EXTRA_CACHE/$filename"
    need_fetch=1
    if [[ -f "$dest" ]]; then
        if [[ "$(sha256sum "$dest" | awk '{print $1}')" == "$sha" && "$(stat -c %s "$dest")" == "$size" ]]; then
            need_fetch=0
        fi
    fi
    if [[ "$need_fetch" == 1 ]]; then
        log "fetching $name $ver"
        tmp="$dest.tmp.$$"
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$tmp" "$url" || { rm -f "$tmp"; die "download failed for $name: $url"; }
        [[ "$(sha256sum "$tmp" | awk '{print $1}')" == "$sha" && "$(stat -c %s "$tmp")" == "$size" ]] \
            || { rm -f "$tmp"; die "downloaded $filename failed pin verification"; }
        mv -f "$tmp" "$dest"
    fi
    ctl_pkg=$(dpkg-deb -f "$dest" Package)
    ctl_ver=$(dpkg-deb -f "$dest" Version)
    [[ "$ctl_pkg" == "$name" && "$ctl_ver" == "$ver" ]] \
        || die "extra package control mismatch for $filename: $ctl_pkg $ctl_ver (expected $name $ver)"
    install -m 644 "$dest" "$BD/extra-debs/$filename"
    extra_count=$((extra_count + 1))
done <"$EXTRA_TSV"
[[ "$extra_count" -gt 0 ]] || die "extra package list produced no packages"

# --- bundle checksums + zip -------------------------------------------------
log "writing SHA256SUMS"
(
    cd "$BD"
    find . -mindepth 1 \( -type f -o -type l \) ! -name SHA256SUMS -printf '%P\n' \
        | LC_ALL=C sort | xargs -r sha256sum
) >"$BD/SHA256SUMS"
[[ -s "$BD/SHA256SUMS" ]] || die "generated SHA256SUMS is empty"

mkdir -p "$OUT_DIR"
OUT_ZIP="$OUT_DIR/$ZIP_NAME"
rm -f "$OUT_ZIP" "$OUT_ZIP.sha256"
log "creating zip: $OUT_ZIP"
( cd "$STAGE" && zip -X -y -r -q "$OUT_ZIP" pwe-wifi-bundle ) || die "zip creation failed"

if command -v unzip >/dev/null 2>&1; then
    unzip -tq "$OUT_ZIP" >/dev/null || die "zip integrity check failed"
fi
HASH=$(sha256sum "$OUT_ZIP" | awk '{print $1}')
printf '%s  %s\n' "$HASH" "$ZIP_NAME" >"$OUT_ZIP.sha256"

log "bundle: $OUT_ZIP"
log "size:   $(stat -c %s "$OUT_ZIP") bytes"
log "sha256: $HASH"
log "kernel: $PWE_KVER"
log "extra prerequisite packages: $extra_count"
