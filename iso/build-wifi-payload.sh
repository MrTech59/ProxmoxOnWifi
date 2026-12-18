#!/usr/bin/env bash
# Build and verify the T4 Wi-Fi payload from drivers/wifi-driver-manifest.json.
#
# Outputs an ignored payload tree consumed by inject-wifi-live.sh,
# inject-wifi-target-pool.sh, iso/payload/pwe-wifi-payload-apply.sh and
# verify-wifi-payload.sh:
#
#   <out>/wl.ko                       verified BCM4360 wl.ko for 7.0.14-30-pve
#   <out>/debs/*.deb                  the seven pinned target-pool .deb files
#   <out>/Packages.stanzas            deb822 stanzas for /proxmox/packages/Packages
#   <out>/packages.tsv                name/version/arch/filename/sha256/size
#   <out>/live-files/...             files added to pve-installer.squashfs
#                                      (wpa_supplicant, wpa_cli, wpa_action,
#                                       wpa_passphrase, iw, rfkill, libnl*,
#                                       libpcsclite, wireless-regdb files and
#                                       the target-apply hook + payload env)
#   <out>/payload-files.tsv           deterministic file/symlink inventory
#   <out>/SHA256SUMS                  checksums of staged payload files
#
# Every input is pinned by SHA-256 and size. Missing or mismatched artifacts,
# kernel config mismatches, wrong vermagic/module dependencies and missing
# regulatory database files fail closed. Re-running with the same pinned
# toolchain reuses verified caches and produces the same payload contents.
#
# Usage:
#   bash iso/build-wifi-payload.sh [options]
# Options:
#   --manifest FILE     Driver manifest (default: drivers/wifi-driver-manifest.json)
#   --work DIR          Scratch/work directory (default: /var/tmp/pwe-wifi-payload)
#   --out DIR           Payload output directory (default: <work>/payload)
#   --debs-cache DIR    Verified .deb download cache (default: <work>/cache)
#   --driver-work DIR   build-wl.sh WORK (default: /var/tmp/pwe-wlbuild)
#   --iso-tree DIR      Extracted official Proxmox VE ISO tree; its
#                       proxmox/packages directory supplies packages that are
#                       already present in the official pool but needed for
#                       the live overlay (libnl-3-200, libnl-route-3-200)
#   --pool-dir DIR      Same as --iso-tree but points directly at the
#                       official /proxmox/packages directory
#   --no-driver-build   Fail instead of invoking build-wl.sh when wl.ko/.deb
#                       are absent or do not match the manifest pins
#   --help              Show this help

set -Eeuo pipefail

export PWE_PROG=build-wifi-payload.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/wifi-payload-common.sh
source "$SCRIPT_DIR/lib/wifi-payload-common.sh"

usage() {
    sed -n '2,/^$/p' "$0"
}

WORK=/var/tmp/pwe-wifi-payload
OUT=''
DEBS_CACHE=''
DRIVER_WORK=/var/tmp/pwe-wlbuild
POOL_DIR=''
ISO_TREE=''
NO_DRIVER_BUILD=0
MANIFEST=${MANIFEST:-$PWE_DEFAULT_MANIFEST}

while (($#)); do
    case "$1" in
        --manifest) MANIFEST=$2; shift 2 ;;
        --work) WORK=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --debs-cache) DEBS_CACHE=$2; shift 2 ;;
        --driver-work) DRIVER_WORK=$2; shift 2 ;;
        --iso-tree) ISO_TREE=$2; shift 2 ;;
        --pool-dir) POOL_DIR=$2; shift 2 ;;
        --no-driver-build) NO_DRIVER_BUILD=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) pwe_die "unknown option '$1' (use --help)" ;;
    esac
done

export MANIFEST
manifest_init
pwe_need sha256sum curl dpkg-deb dpkg-deb stat modinfo nm tar jq

[ -n "$WORK" ] && [ "$WORK" != "/" ] || pwe_die "refusing unsafe work directory: '$WORK'"
WORK=$(realpath -m "$WORK")
OUT=${OUT:-$WORK/payload}
DEBS_CACHE=${DEBS_CACHE:-$WORK/cache}
DRIVER_WORK=$(realpath -m "$DRIVER_WORK")
OUT=$(realpath -m "$OUT")
DEBS_CACHE=$(realpath -m "$DEBS_CACHE")
[ "$OUT" != "/" ] || pwe_die "refusing unsafe output directory: '/'"
[ "$OUT" != "$PWE_REPO_ROOT" ] || pwe_die "refusing to use the repository root as payload output"

KREL=$(manifest_get '.proxmox.kernel.release' | sed -E 's/-pve$//')
KVER=$(manifest_get '.proxmox.kernel.release')
KARCH=$(manifest_get '.proxmox.kernel.architecture')
[ "$KVER" = "${KREL}-pve" ] || pwe_die "manifest kernel release is not a -pve kernel: $KVER"
if [ -n "$ISO_TREE" ] && [ -n "$POOL_DIR" ]; then
    pwe_die "--iso-tree and --pool-dir are mutually exclusive"
fi
if [ -z "$POOL_DIR" ] && [ -n "$ISO_TREE" ]; then
    POOL_DIR="$ISO_TREE/proxmox/packages"
fi
if [ -n "$POOL_DIR" ]; then
    [ -d "$POOL_DIR" ] || pwe_die "official package pool directory not found: $POOL_DIR"
    POOL_DIR=$(realpath -m "$POOL_DIR")
fi

if [ -e "$OUT" ] && [ ! -f "$OUT/.pwe-wifi-payload" ]; then
    pwe_die "refusing to replace '$OUT': it exists but is not a payload output directory"
fi

STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/live-files" "$STAGE/debs" "$WORK/extract" "$DEBS_CACHE"
cleanup() { rm -rf "$STAGE"; }
trap cleanup EXIT

fetch_pinned() { # <url> <filename> <sha256> <size> <dest-dir> <label>
    local url=$1 filename=$2 sha=$3 size=$4 dest_dir=$5 label=$6 dest tmp actual
    dest="$dest_dir/$filename"
    if [ -f "$dest" ]; then
        actual=$(sha256_file "$dest")
        if [ "$actual" = "$sha" ] && [ "$(stat -c %s "$dest")" = "$size" ]; then
            pwe_log "cached $label verified: $dest"
            return 0
        fi
        pwe_log "cached $label mismatch, re-downloading: $dest"
    fi
    pwe_require_official_source "$url" "$label"
    tmp="$dest.tmp.$$"
    pwe_log "fetching $label: $url"
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$tmp" "$url" || { rm -f "$tmp"; pwe_die "download failed for $label: $url"; }
    verify_file_pinned "$tmp" "$sha" "$size" "$label download" || { rm -f "$tmp"; exit 1; }
    mv -f "$tmp" "$dest"
    pwe_log "cached $label verified: $dest"
}

# --- 1. Kernel headers config compatibility --------------------------------
HDR_FN=$(manifest_get '.proxmox.kernel.headers_package.filename')
HDR_URL=$(manifest_get '.proxmox.kernel.headers_package.url')
HDR_SHA=$(manifest_get '.proxmox.kernel.headers_package.sha256')
HDR_SIZE=$(manifest_get '.proxmox.kernel.headers_package.size')
fetch_pinned "$HDR_URL" "$HDR_FN" "$HDR_SHA" "$HDR_SIZE" "$DEBS_CACHE" "kernel headers ($HDR_FN)"
HDR_DEB="$DEBS_CACHE/$HDR_FN"
HDR_CONFIG="$WORK/kernel-headers.config"
dpkg-deb --fsys-tarfile "$HDR_DEB" \
    | tar -xOf - "./usr/src/linux-headers-${KVER}/.config" >"$HDR_CONFIG" \
    || pwe_die "kernel headers package lacks usr/src/linux-headers-${KVER}/.config (incompatible kernel headers)"
[ -s "$HDR_CONFIG" ] || pwe_die "extracted kernel headers .config is empty"

while IFS=$'\t' read -r key val; do
    if [ "$val" = "unset" ]; then
        grep -qxF "# $key is not set" "$HDR_CONFIG" \
            || pwe_die "incompatible kernel config: expected '$key' to be unset in $HDR_CONFIG"
    else
        line=$(grep -m1 -E "^${key}=" "$HDR_CONFIG" || true)
        [ -n "$line" ] || pwe_die "incompatible kernel config: $key is missing from $HDR_CONFIG"
        actual=${line#*=}
        actual=${actual#\"}
        actual=${actual%\"}
        [ "$actual" = "$val" ] \
            || pwe_die "incompatible kernel config: $key=$actual (expected $val) in $HDR_CONFIG"
    fi
done < <(jq -r '.proxmox.kernel.config | to_entries[] | select(.key | startswith("CONFIG_")) | [.key, (.value | tostring)] | @tsv' "$MANIFEST")
pwe_log "kernel config matches manifest: $HDR_CONFIG"

# --- 2. Drivers: pinned wl.ko and local pve-broadcom-sta-wl .deb -------------
LOCAL_PKGS=$(jq -r '.packages.target_pool_add[] | select((.url // "") == "") | .name' "$MANIFEST")
[ "$(printf '%s\n' "$LOCAL_PKGS" | grep -c .)" = "1" ] \
    || pwe_die "manifest must declare exactly one locally built package (pve-broadcom-sta-wl); found: ${LOCAL_PKGS:-none}"
LOCAL_PKG=$LOCAL_PKGS
LOCAL_FN=$(jq -r --arg n "$LOCAL_PKG" '.packages.target_pool_add[] | select(.name == $n) | .filename' "$MANIFEST")
LOCAL_SHA=$(jq -r --arg n "$LOCAL_PKG" '.packages.target_pool_add[] | select(.name == $n) | .sha256' "$MANIFEST")
LOCAL_SIZE=$(jq -r --arg n "$LOCAL_PKG" '.packages.target_pool_add[] | select(.name == $n) | .size' "$MANIFEST")

WL_SHA=$(manifest_get '.driver.build.verified_result.wl_ko_sha256')
WL_SIZE=$(manifest_get '.driver.build.verified_result.wl_ko_size')
WL_SRC="$DRIVER_WORK/src/wl.ko"
WL_DEB="$DRIVER_WORK/out/$LOCAL_FN"

driver_artifacts_match() {
    [ -f "$WL_SRC" ] && [ "$(sha256_file "$WL_SRC")" = "$WL_SHA" ] \
        && [ "$(stat -c %s "$WL_SRC")" = "$WL_SIZE" ] \
        && [ -f "$WL_DEB" ] && [ "$(sha256_file "$WL_DEB")" = "$LOCAL_SHA" ] \
        && [ "$(stat -c %s "$WL_DEB")" = "$LOCAL_SIZE" ]
}

if ! driver_artifacts_match; then
    if [ "$NO_DRIVER_BUILD" = 1 ]; then
        pwe_die "absent or mismatched driver artifacts in $DRIVER_WORK (wl.ko expected sha256 $WL_SHA size $WL_SIZE; $LOCAL_FN expected sha256 $LOCAL_SHA size $LOCAL_SIZE)"
    fi
    [ -f "$PWE_REPO_ROOT/drivers/broadcom-wl/build-wl.sh" ] \
        || pwe_die "absent driver artifacts and drivers/broadcom-wl/build-wl.sh is missing"
    pwe_log "driver artifacts absent or mismatched in $DRIVER_WORK; running build-wl.sh"
    WORK="$DRIVER_WORK" bash "$PWE_REPO_ROOT/drivers/broadcom-wl/build-wl.sh"
fi
verify_file_pinned "$WL_SRC" "$WL_SHA" "$WL_SIZE" "wl.ko"
verify_file_pinned "$WL_DEB" "$LOCAL_SHA" "$LOCAL_SIZE" "$LOCAL_PKG .deb"

# Structural compatibility checks (fail closed even if a hash were wrong).
MODINFO=$(modinfo "$WL_SRC")
printf '%s\n' "$MODINFO" | grep -Eq "^vermagic:[[:space:]]+${KVER}([[:space:]]|$)" \
    || pwe_die "wl.ko vermagic does not match kernel $KVER"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
    || pwe_die "wl.ko does not declare the cfg80211 dependency"
printf '%s\n' "$MODINFO" | grep -q '^alias:.*pci:v\*d\*sv\*sd\*bc02sc80i\*' \
    || pwe_die "wl.ko lacks expected Broadcom PCI modalias"
printf '%s\n' "$MODINFO" | grep -q '^license:.*MIXED/Proprietary' \
    || pwe_die "wl.ko license tag is not MIXED/Proprietary"
if printf '%s\n' "$MODINFO" | grep -q '^firmware:'; then
    pwe_die "wl.ko unexpectedly declares external firmware files"
fi
if nm -u "$WL_SRC" | grep -qi request_firmware; then
    pwe_die "wl.ko unexpectedly references request_firmware"
fi
install -m 644 "$WL_SRC" "$STAGE/wl.ko"

extract_cached() { # <pkg-name> <sha256> <deb-path> <label>
    local pkg=$1 sha=$2 deb=$3 label=$4 exdir stamp
    exdir="$WORK/extract/$pkg"
    stamp="$WORK/extract/.stamp-$pkg"
    if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$sha" ] || [ ! -d "$exdir" ]; then
        rm -rf "$exdir"
        mkdir -p "$exdir"
        dpkg-deb -x "$deb" "$exdir" || pwe_die "failed to extract $label: $deb"
        printf '%s\n' "$sha" >"$stamp"
    fi
}

find_extract_file_once() { # <rel> -> prints single hit; no output for 0 hits; dies on >1
    local rel=$1 d hit='' count=0
    for d in "$WORK"/extract/*; do
        [ -d "$d" ] || continue
        if [ -e "$d/$rel" ] || [ -L "$d/$rel" ]; then
            hit="$d/$rel"
            count=$((count + 1))
        fi
    done
    [ "$count" -le 1 ] || pwe_die "multiple extracted packages provide /$rel"
    if [ "$count" -eq 1 ]; then
        printf '%s\n' "$hit"
    fi
    return 0
}

find_extract_file() { # <relative-path-without-leading-slash> <label>
    local rel=$1 label=$2 hit name _ver filename sha size
    hit=$(find_extract_file_once "$rel")
    if [ -n "$hit" ]; then
        printf '%s\n' "$hit"
        return 0
    fi
    # Fall back to packages already present in the official Proxmox pool
    # (manifest packages.target_pool_already_present), extracting them lazily.
    while IFS=$'\t' read -r name _ver filename sha size; do
        [ -n "$name" ] || continue
        if [ -f "$WORK/extract/.stamp-$name" ] && [ "$(cat "$WORK/extract/.stamp-$name")" = "$sha" ]; then
            continue
        fi
        [ -n "$POOL_DIR" ] || pwe_die "missing live payload source /$rel for $label: package $filename is already part of the official Proxmox pool and is not in the added packages; pass --iso-tree <extracted-iso-tree> or --pool-dir <official /proxmox/packages>"
        [ -f "$POOL_DIR/$filename" ] || pwe_die "official pool package missing for live payload source /$rel: $POOL_DIR/$filename"
        verify_file_pinned "$POOL_DIR/$filename" "$sha" "$size" "official pool package $filename"
        local ctl_pkg ctl_ver
        ctl_pkg=$(dpkg-deb -f "$POOL_DIR/$filename" Package)
        ctl_ver=$(dpkg-deb -f "$POOL_DIR/$filename" Version)
        [ "$ctl_pkg" = "$name" ] && [ "$ctl_ver" = "$_ver" ] \
            || pwe_die "official pool package control mismatch for $filename: $ctl_pkg $ctl_ver (expected $name $_ver)"
        extract_cached "$name" "$sha" "$POOL_DIR/$filename" "official pool package $filename"
        hit=$(find_extract_file_once "$rel")
        if [ -n "$hit" ]; then
            printf '%s\n' "$hit"
            return 0
        fi
    done < <(jq -r '.packages.target_pool_already_present[] | [(.name), (.version), (.filename), (.sha256), (.size | tostring)] | @tsv' "$MANIFEST")
    pwe_die "no extracted package provides live payload source /$rel for $label (manifest/package drift)"
}

# --- 3. Pinned target packages and package metadata --------------------------
PKG_TSV="$STAGE/packages.tsv"
STANZAS="$STAGE/Packages.stanzas"
: >"$PKG_TSV"
: >"$STANZAS"
PKG_COUNT=0

while IFS=$'\t' read -r pkg ver arch fn url sha size; do
    pwe_log "verifying package $pkg $ver ($fn)"
    if [ "$url" = "-" ]; then
        src="$WL_DEB"
        [ "$fn" = "$LOCAL_FN" ] || pwe_die "local package filename mismatch: $fn vs $LOCAL_FN"
    else
        fetch_pinned "$url" "$fn" "$sha" "$size" "$DEBS_CACHE" "package $pkg $ver"
        src="$DEBS_CACHE/$fn"
    fi
    verify_file_pinned "$src" "$sha" "$size" "$pkg $ver .deb"

    ctl_pkg=$(dpkg-deb -f "$src" Package)
    ctl_ver=$(dpkg-deb -f "$src" Version)
    ctl_arch=$(dpkg-deb -f "$src" Architecture)
    [ "$ctl_pkg" = "$pkg" ] || pwe_die "$fn control Package=$ctl_pkg (manifest $pkg)"
    [ "$ctl_ver" = "$ver" ] || pwe_die "$fn control Version=$ctl_ver (manifest $ver)"
    [ "$ctl_arch" = "$arch" ] || pwe_die "$fn control Architecture=$ctl_arch (manifest $arch)"

    install -m 644 "$src" "$STAGE/debs/$fn"
    verify_file_pinned "$STAGE/debs/$fn" "$sha" "$size" "staged $fn"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pkg" "$ver" "$arch" "$fn" "$sha" "$size" >>"$PKG_TSV"

    md5=$(md5sum "$src" | awk '{print $1}')
    sha1=$(sha1sum "$src" | awk '{print $1}')
    {
        dpkg-deb -f "$src" | sed '/^$/d'
        printf 'Filename: ./%s\n' "$fn"
        printf 'Size: %s\n' "$size"
        printf 'MD5sum: %s\n' "$md5"
        printf 'SHA1: %s\n' "$sha1"
        printf 'SHA256: %s\n' "$sha"
        printf '\n'
    } >>"$STANZAS"

    # Cache extraction keyed by package name and exact SHA-256.
    extract_cached "$pkg" "$sha" "$src" "$pkg .deb"
    PKG_COUNT=$((PKG_COUNT + 1))
done < <(jq -r '.packages.target_pool_add[] | [(.name), (.version), (.architecture), (.filename), (.url // "-"), (.sha256), (.size | tostring)] | @tsv' "$MANIFEST")
[ "$PKG_COUNT" -eq "$(jq -r '.packages.target_pool_add | length' "$MANIFEST")" ] \
    || pwe_die "package loop did not process every manifest entry"


REQ_FILES=()
REQ_SYMLINKS=()
REQ_SYMLINK_TARGETS=()
OPT_FILES=()
REGDB_COPY_FILES=()
REGDB_RUNTIME_LINKS=()
REGDB_RUNTIME_LINK_TARGETS=()
declare -A PINNED_SHA=()
declare -A PINNED_SIZE=()
declare -A STAGED_SYMLINK_TARGETS=()
STAGED_FILES=()

stage_regular_file() { # <abs-path> <label> <required|optional>
    local abs=$1 label=$2 kind=$3 rel src mode
    rel=${abs#/}
    src=$(find_extract_file "$rel" "$label")
    [ -f "$src" ] && [ ! -L "$src" ] || pwe_die "$label is not a regular file in its package: $src"
    mode=$(stat -c %a "$src")
    if [ "$kind" = required ] && [[ "$rel" == usr/sbin/* || "$rel" == usr/bin/* ]]; then
        [ -x "$src" ] || pwe_die "$label is not executable in its package: $src"
    fi
    install -D -m "$mode" "$src" "$STAGE/live-files/$rel"
    PINNED_SHA[$rel]=$(sha256_file "$STAGE/live-files/$rel")
    PINNED_SIZE[$rel]=$(stat -c %s "$STAGE/live-files/$rel")
    STAGED_FILES+=("$rel")
    if [ "$kind" = required ]; then
        REQ_FILES+=("$rel")
    else
        OPT_FILES+=("$rel")
    fi
}

stage_symlink() { # <abs-path> <target> <label>
    local abs=$1 target=$2 label=$3 rel
    rel=${abs#/}
    [ -n "$target" ] || pwe_die "empty symlink target for $label"
    mkdir -p "$STAGE/live-files/$(dirname "$rel")"
    ln -s "$target" "$STAGE/live-files/$rel"
    STAGED_SYMLINK_TARGETS[$rel]=$target
    STAGED_FILES+=("$rel")
}

# Binaries (manifest annotation "(from ...)" is stripped before use).
while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    stage_regular_file "$abs" "live binary $abs" required
done < <(jq -r '.userspace.installer_live_required_files.binaries[] | sub(" \\([^)]*\\)$"; "")' "$MANIFEST")

# Shared libraries listed as missing from the live overlay. Entries with
# " -> target" are symlinks; others are regular files.
while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    if [[ "$spec" == *" -> "* ]]; then
        abs=${spec%% -> *}
        target=${spec#* -> }
        rel=${abs#/}
        src=$(find_extract_file "$rel" "live symlink $abs")
        [ -L "$src" ] || pwe_die "expected symlink in package for $abs: $src"
        actual_target=$(readlink "$src")
        [ "$actual_target" = "$target" ] \
            || pwe_die "package symlink target mismatch for $abs: got $actual_target, expected $target"
        stage_symlink "$abs" "$target" "live symlink $abs"
        if [ "$rel" != "usr/lib/firmware/regulatory.db" ] && [ "$rel" != "usr/lib/firmware/regulatory.db.p7s" ]; then
            REQ_SYMLINKS+=("$rel")
            REQ_SYMLINK_TARGETS+=("$target")
        fi
    else
        stage_regular_file "$spec" "live library $spec" required
    fi
done < <(jq -r '.userspace.installer_live_required_files.shared_libraries_not_already_in_live_overlay[] | sub(" \\([^)]*\\)$"; "")' "$MANIFEST")

# Optional libnl data files.
while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    stage_regular_file "$abs" "optional libnl config $abs" optional
done < <(jq -r '.userspace.installer_live_required_files.optional_libnl_config[]' "$MANIFEST")

# Regulatory database files and live-layout symlinks.
declare -A REGDB_PINS=()
while IFS=$'\t' read -r rel size sha; do
    REGDB_PINS[$rel]="$size $sha"
done < <(regdb_file_pins)

while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    rel=${abs#/}
    stage_regular_file "$abs" "regulatory database file $abs" required
    [ -n "${REGDB_PINS[$rel]:-}" ] \
        || pwe_die "manifest has no pinned size/sha256 for staged regulatory file: $rel"
    read -r want_size want_sha <<<"${REGDB_PINS[$rel]}"
    verify_file_pinned "$STAGE/live-files/$rel" "$want_sha" "$want_size" "regulatory file $rel"
    SHA_TMP=${PINNED_SHA[$rel]}
    [ "$SHA_TMP" = "$want_sha" ] || pwe_die "staged regulatory file SHA-256 differs from manifest pin: $rel"
    REGDB_COPY_FILES+=("$rel")
done < <(jq -r '.firmware.regulatory_database.installer_live_layout.copy_files[]' "$MANIFEST")

while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    [[ "$spec" == *" -> "* ]] || pwe_die "malformed regulatory symlink entry: $spec"
    abs=${spec%% -> *}
    target=${spec#* -> }
    rel=${abs#/}
    [ -e "$STAGE/live-files/$(dirname "$rel")/$target" ] \
        || pwe_die "regulatory symlink target is not staged: $abs -> $target"
    stage_symlink "$abs" "$target" "regulatory symlink $abs"
    runtime_rel=${rel#usr/lib/firmware/}
    REGDB_RUNTIME_LINKS+=("lib/firmware/$runtime_rel")
    REGDB_RUNTIME_LINK_TARGETS+=("$target")
done < <(jq -r '.firmware.regulatory_database.installer_live_layout.symlinks[]' "$MANIFEST")

# Sanity: every required runtime firmware path is covered by a runtime link.
while IFS= read -r rt; do
    rel=${rt#/}
    found=0
    for l in "${REGDB_RUNTIME_LINKS[@]}"; do
        [ "$l" = "$rel" ] && found=1
    done
    [ "$found" = 1 ] || pwe_die "required regulatory runtime path is not covered by live layout symlinks: $rt"
done < <(jq -r '.firmware.regulatory_database.required_runtime_paths[]' "$MANIFEST")

# --- 4. Stage installer hook + generated payload environment ----------------
[ -f "$PWE_RUNTIME_HOOK_SRC" ] || pwe_die "runtime hook source missing: $PWE_RUNTIME_HOOK_SRC"
install -D -m 755 "$PWE_RUNTIME_HOOK_SRC" "$STAGE/live-files/$PWE_HOOK_REL"
STAGED_FILES+=("$PWE_HOOK_REL")

mapfile -t SORTED_REQ_FILES < <(printf '%s\n' "${REQ_FILES[@]}" | LC_ALL=C sort -u)
mapfile -t SORTED_REQ_SYMLINKS < <(printf '%s\n' "${REQ_SYMLINKS[@]}" | LC_ALL=C sort -u)
if [ "${#OPT_FILES[@]}" -gt 0 ]; then
    mapfile -t SORTED_OPT_FILES < <(printf '%s\n' "${OPT_FILES[@]}" | LC_ALL=C sort -u)
else
    SORTED_OPT_FILES=()
fi

ENV_FILE="$STAGE/live-files/$PWE_ENV_REL"
mkdir -p "$(dirname "$ENV_FILE")"
MANIFEST_SHA=$(sha256_file "$MANIFEST")
{
    printf '# Generated by iso/build-wifi-payload.sh from drivers/wifi-driver-manifest.json.\n'
    printf '# Do not edit; rebuild the payload to refresh. Sourceable by bash.\n'
    printf 'PWE_PAYLOAD_SCHEMA=%q\n' '1'
    printf 'PWE_MANIFEST_SHA256=%q\n' "$MANIFEST_SHA"
    printf 'PWE_KREL=%q\n' "$KREL"
    printf 'PWE_KVER=%q\n' "$KVER"
    printf 'PWE_KARCH=%q\n' "$KARCH"
    printf 'PWE_WL_KO_SHA256=%q\n' "$WL_SHA"
    printf 'PWE_WL_KO_SIZE=%q\n' "$WL_SIZE"
    printf 'PWE_WL_KO_LIVE_PATH=%q\n' "usr/lib/modules/$KVER/updates/dkms/wl.ko"
    printf 'PWE_WL_KO_TARGET_PATH=%q\n' "lib/modules/$KVER/updates/dkms/wl.ko"
    printf 'PWE_LIVE_BLACKLIST_PATH=%q\n' 'usr/lib/modprobe.d/pve-broadcom-sta-wl.conf'
    printf 'PWE_TARGET_BLACKLIST_PATH=%q\n' 'etc/modprobe.d/pve-broadcom-sta-wl.conf'
    printf 'PWE_TARGET_MODULES_LOAD_PATH=%q\n' 'etc/modules-load.d/pve-broadcom-sta-wl.conf'
    printf 'PWE_BLACKLIST_MODULES=('
    while IFS= read -r mod; do printf ' %q' "$mod"; done \
        < <(jq -r '.autoload_and_blacklist_rules.blacklist_modules[]' "$MANIFEST")
    printf ' )\n'
    printf 'PWE_MODULES_LOAD_LINES=('
    while IFS= read -r line; do printf ' %q' "$line"; done < <(print_modules_load_content)
    printf ' )\n'
    printf 'PWE_REGDB_COPY_FILES=('
    for rel in "${REGDB_COPY_FILES[@]}"; do printf ' %q' "$rel"; done
    printf ' )\n'
    printf 'PWE_REGDB_RUNTIME_LINKS=('
    for rel in "${REGDB_RUNTIME_LINKS[@]}"; do printf ' %q' "$rel"; done
    printf ' )\n'
    printf 'PWE_REGDB_RUNTIME_LINK_TARGETS=('
    for t in "${REGDB_RUNTIME_LINK_TARGETS[@]}"; do printf ' %q' "$t"; done
    printf ' )\n'
    printf 'PWE_REQUIRED_TARGET_FILES=('
    for rel in "${SORTED_REQ_FILES[@]}"; do printf ' %q' "$rel"; done
    printf ' )\n'
    printf 'PWE_REQUIRED_TARGET_SYMLINKS=('
    for rel in "${SORTED_REQ_SYMLINKS[@]}"; do printf ' %q' "$rel"; done
    printf ' )\n'
    printf 'PWE_OPTIONAL_TARGET_FILES=('
    for rel in "${SORTED_OPT_FILES[@]}"; do printf ' %q' "$rel"; done
    printf ' )\n'
    printf 'declare -A PWE_SYMLINK_TARGETS=(\n'
    while IFS=$'\t' read -r rel target; do
        printf '    [%s]=%q\n' "$rel" "$target"
    done < <(
        i=0
        while [ "$i" -lt "${#REQ_SYMLINKS[@]}" ]; do
            printf '%s\t%s\n' "${REQ_SYMLINKS[$i]}" "${REQ_SYMLINK_TARGETS[$i]}"
            i=$((i + 1))
        done | LC_ALL=C sort -u
    )
    printf ')\n'
    printf 'declare -A PWE_FILE_SHA256=(\n'
    for rel in "${SORTED_REQ_FILES[@]}"; do
        printf '    [%s]=%s\n' "$rel" "${PINNED_SHA[$rel]}"
    done
    for rel in "${REGDB_COPY_FILES[@]}"; do
        # Already present in SORTED_REQ_FILES; loop kept for clarity/guards.
        [ -n "${PINNED_SHA[$rel]:-}" ] || pwe_die "missing pinned hash for $rel"
    done
    printf ')\n'
    printf 'declare -A PWE_FILE_SIZE=(\n'
    for rel in "${SORTED_REQ_FILES[@]}"; do
        printf '    [%s]=%s\n' "$rel" "${PINNED_SIZE[$rel]}"
    done
    printf ')\n'
    printf 'PWE_TARGET_PACKAGE_NAMES=('
    while IFS=$'\t' read -r name _rest; do printf ' %q' "$name"; done <"$PKG_TSV"
    printf ' )\n'
    printf 'PWE_TARGET_PACKAGE_VERSIONS=('
    while IFS=$'\t' read -r _name ver _rest; do printf ' %q' "$ver"; done <"$PKG_TSV"
    printf ' )\n'
    printf 'PWE_TARGET_PACKAGE_FILES=('
    while IFS=$'\t' read -r _n _v _a fn _rest; do printf ' %q' "$fn"; done <"$PKG_TSV"
    printf ' )\n'
    printf 'PWE_INSTALLER_HOOK_PATH=%q\n' "$PWE_HOOK_REL"
    printf 'PWE_PAYLOAD_ENV_PATH=%q\n' "$PWE_ENV_REL"
} >"$ENV_FILE"
bash -n "$ENV_FILE" || pwe_die "generated payload env failed bash -n: $ENV_FILE"
chmod 644 "$ENV_FILE"
STAGED_FILES+=("$PWE_ENV_REL")

# --- 5. Deterministic inventory + checksums ---------------------------------
INVENTORY="$STAGE/payload-files.tsv"
: >"$INVENTORY"
while IFS= read -r rel; do
    if [ -L "$STAGE/live-files/$rel" ]; then
        printf 'symlink\t%s\t%s\t%s\n' "$rel" "$(stat -c %a "$STAGE/live-files/$rel")" "$(readlink "$STAGE/live-files/$rel")" >>"$INVENTORY"
    else
        printf 'file\t%s\t%s\t%s\n' "$rel" "$(stat -c %a "$STAGE/live-files/$rel")" "$(sha256_file "$STAGE/live-files/$rel")" >>"$INVENTORY"
    fi
done < <(cd "$STAGE/live-files" && find . -mindepth 1 \( -type f -o -type l \) -printf '%P\n' | LC_ALL=C sort)

( cd "$STAGE" && find . -mindepth 1 \( -type f -o -type l \) ! -path './SHA256SUMS' -printf '%P\n' | LC_ALL=C sort | xargs -r sha256sum ) >"$STAGE/SHA256SUMS"
printf '%s\n' "$MANIFEST_SHA" >"$STAGE/.pwe-wifi-payload"

# --- 6. Final checks and atomic replacement of the output directory ---------
verify_file_pinned "$STAGE/wl.ko" "$WL_SHA" "$WL_SIZE" "staged wl.ko"
[ "$(grep -c . "$PKG_TSV")" -eq "$PKG_COUNT" ] || pwe_die "packages.tsv count mismatch"
[ -x "$STAGE/live-files/$PWE_HOOK_REL" ] || pwe_die "staged installer hook is not executable"
for rel in "${SORTED_REQ_FILES[@]}"; do
    verify_file_pinned "$STAGE/live-files/$rel" "${PINNED_SHA[$rel]}" "${PINNED_SIZE[$rel]}" "staged live file $rel"
done
for rel in "${SORTED_REQ_SYMLINKS[@]}"; do
    [ -L "$STAGE/live-files/$rel" ] || pwe_die "staged live symlink is missing: $rel"
    [ "$(readlink "$STAGE/live-files/$rel")" = "${STAGED_SYMLINK_TARGETS[$rel]}" ] \
        || pwe_die "staged live symlink target mismatch: $rel"
done

rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
mv "$STAGE" "$OUT"
trap - EXIT

echo "Payload built: $OUT"
echo "  kernel: $KVER ($KARCH)"
echo "  wl.ko: $(sha256_file "$OUT/wl.ko") ($(stat -c %s "$OUT/wl.ko") bytes)"
echo "  packages: $PKG_COUNT pinned .deb files in $OUT/debs"
echo "  live files: $(wc -l <"$OUT/payload-files.tsv") entries in $OUT/live-files"
echo "  manifest: $MANIFEST_SHA"
echo "  inventory: $OUT/payload-files.tsv"
echo "  checksums: $OUT/SHA256SUMS"
