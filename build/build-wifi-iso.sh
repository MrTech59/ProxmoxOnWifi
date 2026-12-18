#!/usr/bin/env bash
# Build the Proxmox Wi-Fi Edition single hybrid BIOS+UEFI installation ISO.
#
# Pipeline:
#   1. verify pinned toolchain, clean git checkout, driver manifest and the
#      official Proxmox VE ISO (size, SHA-256, volume ID/UUID and PVD dates)
#   2. extract the official ISO tree and unsquash pve-installer.squashfs
#   3. rebuild the pinned T4 Wi-Fi payload and inject T4-T7 live installer
#      changes (wl.ko, tools/libs/regdb, Install.pm hook, live-boot pre-GUI
#      wired-only DHCP fix in unconfigured.sh, Wi-Fi stage, host-net
#      persistence, guest-net NAT/DHCP)
#   4. inject the seven pinned target packages into /proxmox/packages and
#      update its Packages index (554 -> 561 stanzas)
#   5. verify payload, installer tree, initrd policy and ISO pool
#   6. repack pve-installer.squashfs deterministically (zstd level 19,
#      1 MiB blocks, xattrs, fixed timestamps) and replace it in the tree
#   7. repack one hybrid ISO with the official xorriso boot options, pinned
#      GPT disk GUID, fixed modification-date/UUID and rationalized Rock Ridge
#   8. validate BIOS/UEFI El Torito entries, hybrid GPT/APM/HFS+ layout,
#      unchanged signed boot files/initramfs/kernel, UEFI ESP config, FS UUID
#      references, output squashfs and package pool
#   9. atomically publish the ISO, SHA256SUMS and deterministic build manifest
#
# The official ISO is never modified. All work happens in an ignored workspace
# (default: <repo>/iso-work) on a filesystem that preserves root ownership,
# modes and xattrs. Run as root (or via sudo). Large outputs are gitignored.
#
# Usage:
#   sudo bash build/build-wifi-iso.sh --iso /path/to/proxmox-ve_9.3-1.iso
# Options:
#   --iso FILE            Official Proxmox VE ISO (or PWE_OFFICIAL_ISO env);
#                         default lookup: <work>/download/<pinned filename>
#   --work DIR            Build workspace (default: <repo>/iso-work; must be
#                         gitignored if inside the repo and support root
#                         ownership/modes/xattrs - on WSL use ext4, not /mnt/g)
#   --out DIR             Output directory (default: <work>/out)
#   --manifest FILE       Driver manifest (default: drivers/wifi-driver-manifest.json)
#   --payload-work DIR    Payload builder work/cache (default: /var/tmp/pwe-wifi-payload)
#   --driver-work DIR     Driver build work with pinned wl.ko/.deb
#                         (default: /var/tmp/pwe-wlbuild)
#   --no-driver-build     Fail closed if pinned driver artifacts are missing or
#                         mismatched instead of rebuilding them from pinned source
#   --allow-dirty         Allow a dirty git working tree (recorded in manifest);
#                         clean checkout is required by default
#   --cleanup             Remove heavy intermediate work trees after publishing
#                         (ISO/checksums/manifest and logs are kept)
#   -h, --help            Show this help
#
# Outputs in <out>:
#   proxmox-ve_<pve-version>-pwe1-amd64.iso
#   proxmox-ve_<pve-version>-pwe1-amd64.iso.manifest.json
#   SHA256SUMS

set -Eeuo pipefail

export LC_ALL=C
export TZ=UTC
umask 022

PROG=build-wifi-iso.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
DEFAULT_MANIFEST="$REPO_ROOT/drivers/wifi-driver-manifest.json"

# Pinned properties of the official Proxmox VE 9.3-1 ISO (T2 architecture).
PWE_EDITION=pwe1
ISO_VOLID=PVE
ISO_MODIFICATION_DATE=2026112512343700
ISO_MODIFICATION_EPOCH=1795610077
ISO_MODIFICATION_UTC=2026-11-25T12:34:37Z
ISO_MODIFICATION_TIMESTRING=2026.11.25.123437
ISO_VOLUME_UUID=2026-11-25-12-34-37-00
ISO_GPT_DISK_GUID_RFC=e9aa74d0-b566-468f-8007-ee72a16b1a3a
ISO_GPT_DISK_GUID_HEX=d074aae966b58f468007ee72a16b1a3a
BASE_PACKAGE_COUNT=554
BASE_INSTALLER_SQFS_SHA=9bbcc0e48587697d59ab66e0a7dd4c32bbcd613cfde6c376a994ceb56c99c1a4
BASE_SQUASHFS_SHA=d903e63d91cd61fcc9fa83c501960181a6333457413bf21cf603e3cb9ca0fca4
BASE_DISTS_RELEASE_SHA=2b31d1fdb5e557333171343c164356c6af920dbc49f220987e826166daa601c9
BASE_DISTS_DEB_COUNT=327
PROTECTED_FILES=(
    boot/linux26
    boot/initrd.img
    boot/grub/grub.cfg
    boot/grubx64.efi.signed
    boot/memtest86+x86_64
    efi.img
    efi/boot/bootx64.efi
    efi/boot/grubx64.efi
    efi/boot/grub.cfg
    pve-base.squashfs
    System/Library/CoreServices/boot.efi
)

usage() {
    sed -n '2,/^$/p' "$0"
}

die() {
    echo "$PROG: error: $*" >&2
    exit 1
}

warn() {
    echo "$PROG: warning: $*" >&2
}

log() {
    echo "$PROG: $*"
}

need_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
    done
}

sha256_file() {
    sha256sum -- "$1" | awk '{print $1}'
}

# Emit one tab-separated record per Packages stanza:
#   <sha256>\t<size>\t<Filename>
# followed by:
#   COUNT\t<stanza count>
# Malformed stanzas become INVALID\t<Filename> records.
packages_index_tsv() { # <Packages-index> <output-file>
    local index=$1 out=$2
    awk '
        function flush() {
            if (fn != "") {
                if (sha == "" || size == "") {
                    print "INVALID\t" fn
                } else {
                    print sha "\t" size "\t" fn
                }
                n++
            }
            fn=""; sha=""; size=""
        }
        /^Package: / { flush(); next }
        /^Filename: / { fn=$2 }
        /^SHA256: / { sha=$2 }
        /^Size: / { size=$2 }
        /^$/ { flush(); next }
        END { flush(); print "COUNT\t" n }
    ' "$index" >"$out"
}

verify_package_pool_dir() { # <iso-root> <label> <expected-package-count>
    local root=$1 label=$2 expected=$3
    local dir="$root/proxmox/packages"
    local index="$dir/Packages"
    [ -f "$index" ] || die "$label: Packages index missing: $index"
    local tmp
    tmp=$(mktemp "$STATE_DIR/.pool-index.XXXXXX") || die "$label: cannot create temporary index list"
    packages_index_tsv "$index" "$tmp"

    local sha size fn rel pkg_file actual_size actual_sha count='' entries=0 deb_count
    while IFS=$'\t' read -r sha size fn; do
        case "$sha" in
            COUNT) count=$size; continue ;;
            INVALID) die "$label: malformed Packages stanza for $size" ;;
        esac
        [ -n "$sha" ] || continue
        [[ "$sha" =~ ^[0-9a-f]{64}$ ]] \
            || die "$label: invalid SHA256 in Packages index for $fn"
        [[ "$size" =~ ^[0-9]+$ ]] \
            || die "$label: invalid Size in Packages index for $fn"
        case "$fn" in
            ./*) rel=${fn#./} ;;
            *) die "$label: unsafe Filename in Packages index: $fn" ;;
        esac
        case "$rel" in
            ''|.|..|*/*) die "$label: unsafe package path in Packages index: $fn" ;;
        esac
        pkg_file="$dir/$rel"
        [ -f "$pkg_file" ] && [ ! -L "$pkg_file" ] \
            || die "$label: package file missing or not a regular file: $rel"
        actual_size=$(stat -c %s -- "$pkg_file")
        [ "$actual_size" = "$size" ] \
            || die "$label: size mismatch for $rel (got $actual_size, Packages says $size)"
        actual_sha=$(sha256_file "$pkg_file")
        [ "$actual_sha" = "$sha" ] \
            || die "$label: SHA-256 mismatch for $rel (got $actual_sha, Packages says $sha)"
        entries=$((entries + 1))
    done <"$tmp"
    rm -f -- "$tmp"

    [ -n "$count" ] || die "$label: Packages index entry count missing"
    [ "$entries" -eq "$count" ] \
        || die "$label: verified $entries packages but Packages count is $count"
    [ "$count" -eq "$expected" ] \
        || die "$label: Packages index has $count packages, expected $expected"
    deb_count=$(find "$dir" -maxdepth 1 -type f -name '*.deb' -printf '.' | wc -c | tr -d '[:space:]')
    [ "$deb_count" -eq "$count" ] \
        || die "$label: package directory has $deb_count .deb files, Packages index lists $count"
    log "$label verified: $count packages match Packages SHA-256/size"
}

verify_dists_trixie_dir() { # <iso-root> <label> <expected-package-count>
    local root=$1 label=$2 expected=$3
    local trixie="$root/dists/trixie"
    local release="$trixie/Release"
    local pkgdir="$trixie/pve/binary-amd64"
    local index="$pkgdir/Packages"
    [ -f "$release" ] || die "$label: dists/trixie/Release missing"
    local release_sha
    release_sha=$(sha256_file "$release")
    [ "$release_sha" = "$BASE_DISTS_RELEASE_SHA" ] \
        || die "$label: dists/trixie/Release SHA-256 mismatch (got $release_sha, expected $BASE_DISTS_RELEASE_SHA)"
    [ -f "$index" ] || die "$label: dists/trixie Packages index missing"

    local rtmp
    rtmp=$(mktemp "$STATE_DIR/.dists-release.XXXXXX") || die "$label: cannot create temporary Release list"
    awk '
        /^SHA256:/ { in_sha=1; next }
        /^[A-Za-z0-9]+:/ { in_sha=0; next }
        in_sha && NF == 3 && $3 != "Release" { print $1 "\t" $2 "\t" $3 }
    ' "$release" >"$rtmp"
    local sha size path f actual_size actual_sha checked=0
    while IFS=$'\t' read -r sha size path; do
        [ -n "$sha" ] || continue
        case "$path" in
            ''|*..*|/*) die "$label: unsafe path in dists/trixie/Release: $path" ;;
        esac
        f="$trixie/$path"
        [ -f "$f" ] || die "$label: dists/trixie file missing: $path"
        actual_size=$(stat -c %s -- "$f")
        [ "$actual_size" = "$size" ] \
            || die "$label: dists/trixie $path size mismatch (got $actual_size, Release says $size)"
        actual_sha=$(sha256_file "$f")
        [ "$actual_sha" = "$sha" ] \
            || die "$label: dists/trixie $path SHA-256 mismatch (got $actual_sha, Release says $sha)"
        checked=$((checked + 1))
    done <"$rtmp"
    rm -f -- "$rtmp"
    [ "$checked" -eq 2 ] \
        || die "$label: dists/trixie/Release SHA256 section did not pin Packages and Packages.gz (found $checked)"

    local ptmp
    ptmp=$(mktemp "$STATE_DIR/.dists-packages.XXXXXX") || die "$label: cannot create temporary Packages list"
    packages_index_tsv "$index" "$ptmp"
    local rel target count='' entries=0 deb_count
    while IFS=$'\t' read -r sha size f; do
        case "$sha" in
            COUNT) count=$size; continue ;;
            INVALID) die "$label: malformed dists/trixie Packages stanza for $f" ;;
        esac
        [ -n "$sha" ] || continue
        [[ "$sha" =~ ^[0-9a-f]{64}$ ]] \
            || die "$label: invalid SHA256 in dists/trixie Packages for $f"
        [[ "$size" =~ ^[0-9]+$ ]] \
            || die "$label: invalid Size in dists/trixie Packages for $f"
        case "$f" in
            dists/trixie/pve/binary-amd64/*) rel=${f#dists/trixie/pve/binary-amd64/} ;;
            ./*) rel=${f#./} ;;
            *) die "$label: unsafe Filename in dists/trixie Packages: $f" ;;
        esac
        case "$rel" in
            ''|.|..|*/*) die "$label: unsafe dists/trixie package path: $f" ;;
        esac
        f="$pkgdir/$rel"
        if [ -L "$f" ]; then
            target=$(readlink -- "$f")
            [ "$target" = "../../../../proxmox/packages/$rel" ] \
                || die "$label: unexpected symlink target for dists/trixie/$rel: $target"
            [ -f "$root/proxmox/packages/$rel" ] \
                || die "$label: symlink target missing for dists/trixie/$rel"
        elif [ ! -f "$f" ]; then
            die "$label: dists/trixie package missing: $rel"
        fi
        actual_size=$(stat -L -c %s -- "$f")
        [ "$actual_size" = "$size" ] \
            || die "$label: dists/trixie package $rel size mismatch (got $actual_size, Packages says $size)"
        actual_sha=$(sha256_file "$f")
        [ "$actual_sha" = "$sha" ] \
            || die "$label: dists/trixie package $rel SHA-256 mismatch (got $actual_sha, Packages says $sha)"
        entries=$((entries + 1))
    done <"$ptmp"
    rm -f -- "$ptmp"

    [ -n "$count" ] || die "$label: dists/trixie Packages entry count missing"
    [ "$entries" -eq "$count" ] \
        || die "$label: verified $entries dists/trixie packages but Packages count is $count"
    [ "$count" -eq "$expected" ] \
        || die "$label: dists/trixie Packages has $count entries, expected $expected"
    deb_count=$(find "$pkgdir" -maxdepth 1 \( -type f -o -type l \) -name '*.deb' -printf '.' | wc -c | tr -d '[:space:]')
    [ "$deb_count" -eq "$count" ] \
        || die "$label: dists/trixie has $deb_count .deb entries, Packages lists $count"
    log "$label verified: pinned Release + SHA256 indexes + $count package entries match"
}

path_is_under() { # <path> <dir>
    case "$1" in
        "$2"/*) return 0 ;;
        *) return 1 ;;
    esac
}

# --- options -----------------------------------------------------------------
ISO_INPUT=${PWE_OFFICIAL_ISO:-}
WORK="$REPO_ROOT/iso-work"
OUT_DIR=''
MANIFEST_FILE=${PWE_DRIVER_MANIFEST:-$DEFAULT_MANIFEST}
PAYLOAD_WORK=${PWE_PAYLOAD_WORK:-/var/tmp/pwe-wifi-payload}
DRIVER_WORK=${PWE_DRIVER_WORK:-/var/tmp/pwe-wlbuild}
ALLOW_DIRTY=0
NO_DRIVER_BUILD=0
CLEANUP=0

while (($#)); do
    case "$1" in
        --iso)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--iso requires a file argument"
            ISO_INPUT=$2
            shift 2
            ;;
        --work)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--work requires a directory argument"
            WORK=$2
            shift 2
            ;;
        --out)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--out requires a directory argument"
            OUT_DIR=$2
            shift 2
            ;;
        --manifest)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--manifest requires a file argument"
            MANIFEST_FILE=$2
            shift 2
            ;;
        --payload-work)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--payload-work requires a directory argument"
            PAYLOAD_WORK=$2
            shift 2
            ;;
        --driver-work)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--driver-work requires a directory argument"
            DRIVER_WORK=$2
            shift 2
            ;;
        --no-driver-build)
            NO_DRIVER_BUILD=1
            shift
            ;;
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        --cleanup)
            CLEANUP=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            die "unknown option '$1' (use --help)"
            ;;
        *)
            die "unexpected argument '$1' (use --help)"
            ;;
    esac
done

MANIFEST_FILE=$(realpath -m -- "$MANIFEST_FILE")
WORK=$(realpath -m -- "$WORK")
if [ -z "$OUT_DIR" ]; then
    OUT_DIR="$WORK/out"
fi
OUT_DIR=$(realpath -m -- "$OUT_DIR")
PAYLOAD_WORK=$(realpath -m -- "$PAYLOAD_WORK")
DRIVER_WORK=$(realpath -m -- "$DRIVER_WORK")
PAYLOAD_DIR="$PAYLOAD_WORK/payload"

# Paths set after preparation.
LOG_DIR="$WORK/logs"
STATE_DIR="$WORK/state"
ISO_TREE="$WORK/iso-tree"
INSTALLER_TREE="$WORK/installer-squashfs"
INITRD_ROOT="$WORK/initrd-root"
VAL_DIR="$WORK/validation"
NEW_SQFS="$WORK/repacked/pve-installer.squashfs"
TMP_ISO=''
TMP_SUMS=''
TMP_MANIFEST=''
FS_CHECK_DIR=''

cleanup() {
    if [ -n "$TMP_ISO" ]; then rm -f -- "$TMP_ISO" || true; fi
    if [ -n "$TMP_SUMS" ]; then rm -f -- "$TMP_SUMS" || true; fi
    if [ -n "$TMP_MANIFEST" ]; then rm -f -- "$TMP_MANIFEST" || true; fi
    if [ -n "$FS_CHECK_DIR" ]; then rm -rf -- "$FS_CHECK_DIR" || true; fi
}
trap cleanup EXIT

on_err() {
    local rc=$?
    echo "$PROG: ERROR: build failed (exit $rc) at line ${BASH_LINENO[0]}; logs: $LOG_DIR" >&2
}
trap on_err ERR

# --- preflight: driver manifest ----------------------------------------------
load_driver_manifest() {
    [ -f "$MANIFEST_FILE" ] || die "driver manifest not found: $MANIFEST_FILE"
    jq -e . "$MANIFEST_FILE" >/dev/null 2>&1 || die "driver manifest is not valid JSON: $MANIFEST_FILE"

    local expr
    for expr in \
        '.proxmox.version' \
        '.proxmox.iso.filename' \
        '.proxmox.iso.url' \
        '.proxmox.iso.sha256' \
        '.proxmox.iso.size' \
        '.proxmox.kernel.release' \
        '.proxmox.kernel.architecture' \
        '.proxmox.kernel.package_version' \
        '.proxmox.kernel.signed_kernel_package.name' \
        '.driver.selected.name' \
        '.driver.selected.package' \
        '.driver.selected.upstream_version' \
        '.driver.source_package.package' \
        '.driver.source_package.version' \
        '.driver.source_package.sha256' \
        '.driver.module.vermagic' \
        '.driver.module.license' \
        '.driver.module.depends' \
        '.driver.module.alias' \
        '.driver.build.verified_result.wl_ko_sha256' \
        '.driver.build.verified_result.wl_ko_size' \
        '.driver.build.verified_result.deb_sha256' \
        '.driver.build.verified_result.deb_size' \
        '.firmware.regulatory_database.package' \
        '.firmware.regulatory_database.version' \
        '.firmware.regulatory_database.filename' \
        '.firmware.regulatory_database.sha256' \
        '.firmware.regulatory_database.signature.debian_variant_signer'; do
        jq -er "$expr" "$MANIFEST_FILE" >/dev/null 2>&1 \
            || die "driver manifest field missing or invalid: $expr"
    done

    PVE_VERSION=$(jq -er '.proxmox.version' "$MANIFEST_FILE")
    BASE_ISO_FILENAME=$(jq -er '.proxmox.iso.filename' "$MANIFEST_FILE")
    BASE_ISO_URL=$(jq -er '.proxmox.iso.url' "$MANIFEST_FILE")
    BASE_ISO_SHA=$(jq -er '.proxmox.iso.sha256' "$MANIFEST_FILE")
    BASE_ISO_SIZE=$(jq -er '.proxmox.iso.size' "$MANIFEST_FILE")
    KVER=$(jq -er '.proxmox.kernel.release' "$MANIFEST_FILE")
    KARCH=$(jq -er '.proxmox.kernel.architecture' "$MANIFEST_FILE")
    DRIVER_NAME=$(jq -er '.driver.selected.name' "$MANIFEST_FILE")
    DRIVER_PACKAGE=$(jq -er '.driver.selected.package' "$MANIFEST_FILE")
    DRIVER_UPSTREAM_VERSION=$(jq -er '.driver.selected.upstream_version' "$MANIFEST_FILE")
    WL_KO_SHA=$(jq -er '.driver.build.verified_result.wl_ko_sha256' "$MANIFEST_FILE")
    WL_KO_SIZE=$(jq -er '.driver.build.verified_result.wl_ko_size' "$MANIFEST_FILE")
    LOCAL_DEB_SHA=$(jq -er '.driver.build.verified_result.deb_sha256' "$MANIFEST_FILE")
    LOCAL_DEB_SIZE=$(jq -er '.driver.build.verified_result.deb_size' "$MANIFEST_FILE")
    PKG_COUNT=$(jq -er '.packages.target_pool_add | length' "$MANIFEST_FILE")
    DRIVER_MANIFEST_SHA=$(sha256_file "$MANIFEST_FILE")

    [[ "$BASE_ISO_SHA" =~ ^[0-9a-f]{64}$ ]] || die "manifest .proxmox.iso.sha256 is not a SHA-256 hex digest"
    [[ "$BASE_ISO_SIZE" =~ ^[0-9]+$ ]] || die "manifest .proxmox.iso.size is not an integer"
    [[ "$WL_KO_SHA" =~ ^[0-9a-f]{64}$ ]] || die "manifest wl.ko SHA-256 is invalid"
    [[ "$WL_KO_SIZE" =~ ^[0-9]+$ ]] || die "manifest wl.ko size is invalid"
    [[ "$LOCAL_DEB_SHA" =~ ^[0-9a-f]{64}$ ]] || die "manifest driver .deb SHA-256 is invalid"
    [[ "$LOCAL_DEB_SIZE" =~ ^[0-9]+$ ]] || die "manifest driver .deb size is invalid"
    [[ "$PKG_COUNT" =~ ^[0-9]+$ ]] && [ "$PKG_COUNT" -eq 7 ] \
        || die "manifest must pin exactly seven target_pool_add packages (found: ${PKG_COUNT:-none})"
    [ "$KARCH" = amd64 ] || die "manifest kernel architecture is not amd64: $KARCH"
    [ "$DRIVER_NAME" = wl ] || die "manifest driver is not wl: $DRIVER_NAME"
    [ "$DRIVER_PACKAGE" = broadcom-sta ] || die "manifest driver package is not broadcom-sta: $DRIVER_PACKAGE"
    case "$KVER" in
        *-pve) ;;
        *) die "manifest kernel release is not a Proxmox -pve kernel: $KVER" ;;
    esac
    [ "$(jq -r '.packages.target_pool_add | map(select(.name == "pve-broadcom-sta-wl")) | length' "$MANIFEST_FILE")" = "1" ] \
        || die "manifest must contain exactly one local pve-broadcom-sta-wl package"

    ISO_NAME="proxmox-ve_${PVE_VERSION}-${PWE_EDITION}-amd64.iso"
    MANIFEST_NAME="${ISO_NAME}.manifest.json"
    log "driver manifest loaded: Proxmox VE $PVE_VERSION, kernel $KVER, driver $DRIVER_NAME $DRIVER_UPSTREAM_VERSION"
}

# --- preflight: source tree --------------------------------------------------
GIT_COMMIT=''
SOURCE_DIRTY=0
check_source_tree() {
    need_cmd git
    GIT_COMMIT=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null) \
        || die "cannot determine git commit in $REPO_ROOT"
    local dirty
    dirty=$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null) \
        || die "git status failed in $REPO_ROOT"
    if [ -n "$dirty" ]; then
        if [ "$ALLOW_DIRTY" -ne 1 ]; then
            printf '%s\n' "$dirty" >&2
            die "working tree is not clean; run from a clean checkout or pass --allow-dirty for development builds"
        fi
        SOURCE_DIRTY=1
        warn "working tree is dirty; building with --allow-dirty (manifest records source_git_dirty=true)"
    fi
}

# --- preflight: official ISO -------------------------------------------------
verify_official_iso() {
    need_cmd xorriso blkid sha256sum stat awk grep
    if [ -z "$ISO_INPUT" ]; then
        local cand
        for cand in "$WORK/download/$BASE_ISO_FILENAME" "$WORK/$BASE_ISO_FILENAME"; do
            if [ -f "$cand" ]; then
                ISO_INPUT=$cand
                break
            fi
        done
    fi
    [ -n "$ISO_INPUT" ] || die "official ISO not provided; use --iso FILE (download: $BASE_ISO_URL, SHA-256 $BASE_ISO_SHA)"
    [ -f "$ISO_INPUT" ] || die "official ISO not found: $ISO_INPUT"
    ISO_INPUT=$(realpath -m -- "$ISO_INPUT")

    local actual_size actual_sha label uuid pvd
    actual_size=$(stat -c %s -- "$ISO_INPUT")
    [ "$actual_size" = "$BASE_ISO_SIZE" ] \
        || die "official ISO size mismatch: got $actual_size, pinned manifest expects $BASE_ISO_SIZE ($BASE_ISO_FILENAME)"
    actual_sha=$(sha256_file "$ISO_INPUT")
    [ "$actual_sha" = "$BASE_ISO_SHA" ] \
        || die "official ISO SHA-256 mismatch: got $actual_sha, expected $BASE_ISO_SHA; refusing to build"
    label=$(blkid -p -o value -s LABEL "$ISO_INPUT" 2>/dev/null || true)
    uuid=$(blkid -p -o value -s UUID "$ISO_INPUT" 2>/dev/null || true)
    [ "$label" = "$ISO_VOLID" ] || die "official ISO volume label '$label' does not match $ISO_VOLID"
    [ "$uuid" = "$ISO_VOLUME_UUID" ] || die "official ISO volume UUID '$uuid' does not match $ISO_VOLUME_UUID"
    pvd=$(xorriso -indev "$ISO_INPUT" -pvd_info 2>/dev/null) \
        || die "xorriso cannot inspect official ISO: $ISO_INPUT"
    printf '%s\n' "$pvd" | grep -Eq "^Creation Time:[[:space:]]+${ISO_MODIFICATION_DATE}$" \
        || die "official ISO PVD creation time is not $ISO_MODIFICATION_DATE"
    printf '%s\n' "$pvd" | grep -Eq "^Modif\. Time[[:space:]]*:[[:space:]]+${ISO_MODIFICATION_DATE}$" \
        || die "official ISO PVD modification time is not $ISO_MODIFICATION_DATE"
    log "official ISO verified: $BASE_ISO_FILENAME (SHA-256 $BASE_ISO_SHA, $BASE_ISO_SIZE bytes)"
}

# --- preflight: directories and filesystem -----------------------------------
validate_repo_path() { # <path> <label>
    local path=$1 label=$2 rel
    [ "$path" != "/" ] || die "$label must not be /"
    [ "$path" != "$REPO_ROOT" ] || die "$label must not be the repository root: $path"
    if path_is_under "$path" "$REPO_ROOT"; then
        rel=${path#"$REPO_ROOT"/}
        git -C "$REPO_ROOT" check-ignore -q -- "$rel" \
            || die "$label is inside the repository but not gitignored: $rel (use an ignored path such as iso-work/ or --work/--out outside the repo)"
    fi
}

validate_paths() {
    validate_repo_path "$WORK" "work directory"
    validate_repo_path "$OUT_DIR" "output directory"
    local sub target
    for sub in iso-tree installer-squashfs initrd-root validation repacked state logs; do
        target="$WORK/$sub"
        if [ "$OUT_DIR" = "$target" ] || path_is_under "$OUT_DIR" "$target"; then
            die "output directory must not be inside the internal work path $target"
        fi
    done
}

require_root() {
    [ "$(id -u)" -eq 0 ] \
        || die "this build must run as root to preserve ownership/modes/xattrs while extracting and repacking squashfs; re-run with sudo"
}

prepare_workdirs() {
    need_cmd python3 mksquashfs unsquashfs xorriso zstd cpio tar patch modinfo nm dpkg-deb blkid mcopy jq stat paste seq
    mkdir -p -- "$WORK" "$OUT_DIR" || die "cannot create work/output directories"
    [ ! -e "$OUT_DIR" ] || [ -d "$OUT_DIR" ] || die "output path exists and is not a directory: $OUT_DIR"
    [ -w "$OUT_DIR" ] || die "output directory is not writable: $OUT_DIR"
    FS_CHECK_DIR="$WORK/.pwe-fs-check.$$"
    rm -rf -- "$FS_CHECK_DIR"
    mkdir -p -- "$FS_CHECK_DIR" || die "cannot write in work directory: $WORK"
    touch "$FS_CHECK_DIR/file"
    chmod 640 "$FS_CHECK_DIR/file"
    chown 0:0 "$FS_CHECK_DIR/file"
    local meta
    meta=$(stat -c '%u:%g:%a' "$FS_CHECK_DIR/file")
    if [ "$meta" != "0:0:640" ]; then
        rm -rf -- "$FS_CHECK_DIR"
        FS_CHECK_DIR=''
        die "work directory $WORK does not preserve root ownership/modes (got $meta); use a native Linux ext4/btrfs/xfs directory (on WSL, not /mnt/<drive> drvfs)"
    fi
    local xrc=0
    python3 -c 'import os,sys; p=sys.argv[1]; os.setxattr(p,b"user.pwe-build-test",b"1"); assert os.getxattr(p,b"user.pwe-build-test")==b"1"; os.removexattr(p,b"user.pwe-build-test")' "$FS_CHECK_DIR/file" 2>/dev/null || xrc=$?
    rm -rf -- "$FS_CHECK_DIR"
    FS_CHECK_DIR=''
    if [ "$xrc" -ne 0 ]; then
        die "work directory $WORK does not support xattrs required for squashfs; use a native Linux ext4/btrfs/xfs directory"
    fi

    rm -rf -- "$WORK/iso-tree" "$WORK/installer-squashfs" "$WORK/initrd-root" "$WORK/validation" "$WORK/repacked" "$WORK/state" "$WORK/logs"
    mkdir -p -- "$WORK/logs" "$WORK/state" "$WORK/repacked" "$WORK/iso-tree"
    LOG_DIR="$WORK/logs"
    STATE_DIR="$WORK/state"
    ISO_TREE="$WORK/iso-tree"
    INSTALLER_TREE="$WORK/installer-squashfs"
    INITRD_ROOT="$WORK/initrd-root"
    VAL_DIR="$WORK/validation"
    NEW_SQFS="$WORK/repacked/pve-installer.squashfs"
}

validate_toolchain() {
    log "checking pinned build toolchain"
    if ! bash "$REPO_ROOT/build/check-build-env.sh" >"$LOG_DIR/check-build-env.log" 2>&1; then
        tail -n 30 "$LOG_DIR/check-build-env.log" >&2 || true
        die "pinned toolchain validation failed (see $LOG_DIR/check-build-env.log); run sudo ./build/bootstrap-build-env.sh"
    fi
    TOOLCHAIN_LOCK=$(sed -n 's/^Distribution: .* (\([^)]*\))$/\1/p' "$LOG_DIR/check-build-env.log" | head -n 1)
    [ -n "$TOOLCHAIN_LOCK" ] || die "could not determine toolchain lock from check-build-env output"
    XORRISO_VERSION=$(xorriso -version 2>&1 | awk '/^xorriso / {print $2; exit}')
    MKSQUASHFS_VERSION=$(mksquashfs -version 2>&1 | awk '/^mksquashfs version / {print $3; exit}')
    XORRISO_PKG_VERSION=$(dpkg-query -W -f='${Version}' xorriso 2>/dev/null || printf 'unknown')
    SQUASHFS_PKG_VERSION=$(dpkg-query -W -f='${Version}' squashfs-tools 2>/dev/null || printf 'unknown')
    [ -n "$XORRISO_VERSION" ] || die "could not determine xorriso version"
    [ -n "$MKSQUASHFS_VERSION" ] || die "could not determine mksquashfs version"
    log "toolchain validation passed ($TOOLCHAIN_LOCK; xorriso $XORRISO_VERSION, squashfs-tools $SQUASHFS_PKG_VERSION)"
}

# --- extraction and injection ------------------------------------------------
capture_tree_inventory() { # <dir> <prefix>
    local dir=$1 prefix=$2
    (
        cd "$dir" || exit 1
        find . -mindepth 1 -printf '%y\t%P\n' | LC_ALL=C sort
    ) >"$prefix.paths"
    (
        cd "$dir" || exit 1
        find . -mindepth 1 -type f -printf '%P\t%s\t%T@\t%m\n' | LC_ALL=C sort
    ) >"$prefix.files"
}

diff_tree_inventory() { # <pre-prefix> <post-prefix> <added-out> <modified-out> <removed-out>
    local pre=$1 post=$2 added_out=$3 modified_out=$4 removed_out=$5
    local added_all="$STATE_DIR/.added-all.$$" removed_all="$STATE_DIR/.removed-all.$$"
    comm -13 "$pre.paths" "$post.paths" >"$added_all"
    comm -23 "$pre.paths" "$post.paths" >"$removed_all"
    awk -F '\t' '$1 != "d" { print $2 }' "$added_all" | LC_ALL=C sort -u >"$added_out"
    awk -F '\t' '$1 != "d" { print $2 }' "$removed_all" | LC_ALL=C sort -u >"$removed_out"
    LC_ALL=C join -t $'\t' -j 1 "$pre.files" "$post.files" \
        | awk -F '\t' '$2 != $5 || $3 != $6 || $4 != $7 { print $1 }' \
        | LC_ALL=C sort -u >"$modified_out"
    rm -f -- "$added_all" "$removed_all"
}

extract_iso_tree() {
    log "extracting official ISO tree"
    if ! xorriso -osirrox on -indev "$ISO_INPUT" -extract / "$ISO_TREE" >"$LOG_DIR/01-extract-iso.log" 2>&1; then
        tail -n 30 "$LOG_DIR/01-extract-iso.log" >&2 || true
        die "xorriso extraction of official ISO failed"
    fi
    local req
    for req in \
        pve-installer.squashfs \
        pve-base.squashfs \
        boot/linux26 \
        boot/initrd.img \
        boot/grub/grub.cfg \
        boot/boot.cat \
        boot/grub/i386-pc/eltorito.img \
        efi.img \
        efi/boot/bootx64.efi \
        efi/boot/grubx64.efi \
        efi/boot/grub.cfg \
        "proxmox/packages/Packages" \
        ".disk/${ISO_VOLUME_UUID}.uuid"; do
        [ -e "$ISO_TREE/$req" ] || die "official ISO tree lacks expected path: /$req (wrong Proxmox VE version?)"
    done

    BASE_PKG_COUNT=$(grep -c '^Package: ' "$ISO_TREE/proxmox/packages/Packages" || true)
    [ "$BASE_PKG_COUNT" -eq "$BASE_PACKAGE_COUNT" ] \
        || die "official ISO Packages index has $BASE_PKG_COUNT stanzas; expected $BASE_PACKAGE_COUNT for Proxmox VE $PVE_VERSION"
    [ "$(sha256_file "$ISO_TREE/pve-installer.squashfs")" = "$BASE_INSTALLER_SQFS_SHA" ] \
        || die "extracted official pve-installer.squashfs SHA-256 mismatch (unexpected Proxmox ISO or extraction corruption)"
    [ "$(sha256_file "$ISO_TREE/pve-base.squashfs")" = "$BASE_SQUASHFS_SHA" ] \
        || die "extracted official pve-base.squashfs SHA-256 mismatch (unexpected Proxmox ISO or extraction corruption)"

    : >"$STATE_DIR/protected.sha256"
    local rel sha
    while IFS= read -r rel; do
        [ -f "$ISO_TREE/$rel" ] || die "official ISO tree lacks protected boot/system file: /$rel"
        sha=$(sha256_file "$ISO_TREE/$rel")
        printf '%s  %s\n' "$sha" "$rel" >>"$STATE_DIR/protected.sha256"
    done < <(printf '%s\n' "${PROTECTED_FILES[@]}" | LC_ALL=C sort)
    verify_package_pool_dir "$ISO_TREE" "official ISO package pool" "$BASE_PKG_COUNT"
    verify_dists_trixie_dir "$ISO_TREE" "official ISO dists/trixie" "$BASE_DISTS_DEB_COUNT"
    log "official tree extracted: $BASE_PKG_COUNT target package stanzas, protected boot files hashed"
}

build_payload() {
    log "building pinned Wi-Fi payload"
    local args=(
        --manifest "$MANIFEST_FILE"
        --work "$PAYLOAD_WORK"
        --out "$PAYLOAD_DIR"
        --driver-work "$DRIVER_WORK"
        --iso-tree "$ISO_TREE"
    )
    if [ "$NO_DRIVER_BUILD" -eq 1 ]; then
        args+=(--no-driver-build)
    fi
    if ! bash "$REPO_ROOT/iso/build-wifi-payload.sh" "${args[@]}" >"$LOG_DIR/02-build-payload.log" 2>&1; then
        tail -n 40 "$LOG_DIR/02-build-payload.log" >&2 || true
        die "Wi-Fi payload build failed (log: $LOG_DIR/02-build-payload.log)"
    fi
    [ -f "$PAYLOAD_DIR/.pwe-wifi-payload" ] || die "payload builder did not produce $PAYLOAD_DIR"
    local psha msha
    psha=$(cat "$PAYLOAD_DIR/.pwe-wifi-payload")
    msha=$(sha256_file "$MANIFEST_FILE")
    [ "$psha" = "$msha" ] || die "payload was built from a different driver manifest"
    [ "$(wc -l <"$PAYLOAD_DIR/packages.tsv" | tr -d '[:space:]')" -eq "$PKG_COUNT" ] \
        || die "payload packages.tsv line count does not match manifest package count"
    PAYLOAD_MANIFEST_SHA=$psha
    PAYLOAD_LIVE_COUNT=$(wc -l <"$PAYLOAD_DIR/payload-files.tsv" | tr -d '[:space:]')
    [ "$PAYLOAD_LIVE_COUNT" -gt 0 ] || die "payload live-files inventory is empty"
    log "payload built: $PAYLOAD_LIVE_COUNT live payload files, $PKG_COUNT target packages"
}

extract_installer_tree() {
    log "unsquashing pve-installer.squashfs (single-threaded for deterministic content)"
    if ! unsquashfs -p 1 -no-progress -d "$INSTALLER_TREE" "$ISO_TREE/pve-installer.squashfs" >"$LOG_DIR/03-unsquash-installer.log" 2>&1; then
        tail -n 30 "$LOG_DIR/03-unsquash-installer.log" >&2 || true
        die "unsquashfs of pve-installer.squashfs failed"
    fi
    [ -d "$INSTALLER_TREE" ] || die "unsquashfs did not create $INSTALLER_TREE"
    [ -f "$INSTALLER_TREE/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko" ] \
        || die "installer squashfs lacks /usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko (kernel mismatch?)"
    if [ -e "$INSTALLER_TREE/usr/lib/modules/$KVER/updates/dkms/wl.ko" ]; then
        die "official installer tree already contains wl.ko; refusing unexpected input"
    fi
    capture_tree_inventory "$INSTALLER_TREE" "$STATE_DIR/installer-pre"
}

inject_live_tree() {
    log "injecting T4-T7 Wi-Fi payload and live DHCP fix into live installer tree"
    if ! bash "$REPO_ROOT/iso/inject-wifi-live.sh" "$INSTALLER_TREE" "$PAYLOAD_DIR" \
        --manifest "$MANIFEST_FILE" >"$LOG_DIR/04-inject-live.log" 2>&1; then
        tail -n 40 "$LOG_DIR/04-inject-live.log" >&2 || true
        die "live installer injection failed (log: $LOG_DIR/04-inject-live.log)"
    fi
    capture_tree_inventory "$INSTALLER_TREE" "$STATE_DIR/installer-post"
    diff_tree_inventory \
        "$STATE_DIR/installer-pre" "$STATE_DIR/installer-post" \
        "$STATE_DIR/live-added.txt" "$STATE_DIR/live-modified.txt" "$STATE_DIR/live-removed.txt"
    if [ -s "$STATE_DIR/live-removed.txt" ]; then
        sed -n '1,20p' "$STATE_DIR/live-removed.txt" >&2
        die "live injection unexpectedly removed files from pve-installer"
    fi
    [ -s "$STATE_DIR/live-added.txt" ] || die "live injection added no files"
    local rel
    for rel in \
        "usr/lib/modules/$KVER/updates/dkms/wl.ko" \
        "usr/lib/modprobe.d/pve-broadcom-sta-wl.conf" \
        "usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh" \
        "usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh" \
        "usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh" \
        "usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh"; do
        grep -F -x -q -- "$rel" "$STATE_DIR/live-added.txt" \
            || die "live injection did not add expected path: /$rel"
    done
    for rel in \
        "usr/bin/proxinstall" \
        "usr/share/perl5/Proxmox/Install.pm" \
        "usr/sbin/unconfigured.sh"; do
        grep -F -x -q -- "$rel" "$STATE_DIR/live-modified.txt" \
            || die "live injection did not modify expected file: /$rel"
    done
    log "live installer injected: $(wc -l <"$STATE_DIR/live-added.txt" | tr -d '[:space:]') files added, $(wc -l <"$STATE_DIR/live-modified.txt" | tr -d '[:space:]') modified"
}

inject_target_pool() {
    capture_tree_inventory "$ISO_TREE" "$STATE_DIR/iso-pre"
    log "injecting target Wi-Fi packages and updating Packages index"
    if ! bash "$REPO_ROOT/iso/inject-wifi-target-pool.sh" "$ISO_TREE" "$PAYLOAD_DIR" \
        --manifest "$MANIFEST_FILE" >"$LOG_DIR/05-inject-target-pool.log" 2>&1; then
        tail -n 40 "$LOG_DIR/05-inject-target-pool.log" >&2 || true
        die "target package pool injection failed (log: $LOG_DIR/05-inject-target-pool.log)"
    fi
    capture_tree_inventory "$ISO_TREE" "$STATE_DIR/iso-post"
    diff_tree_inventory \
        "$STATE_DIR/iso-pre" "$STATE_DIR/iso-post" \
        "$STATE_DIR/iso-added.txt" "$STATE_DIR/iso-modified.txt" "$STATE_DIR/iso-removed.txt"

    : >"$STATE_DIR/iso-added-expected.txt"
    local pkg _ver _arch fn _sha _size
    while IFS=$'\t' read -r pkg _ver _arch fn _sha _size; do
        [ -n "$pkg" ] || continue
        printf 'proxmox/packages/%s\n' "$fn" >>"$STATE_DIR/iso-added-expected.txt"
    done <"$PAYLOAD_DIR/packages.tsv"
    LC_ALL=C sort -o "$STATE_DIR/iso-added-expected.txt" "$STATE_DIR/iso-added-expected.txt"
    printf 'proxmox/packages/Packages\n' >"$STATE_DIR/iso-modified-expected.txt"

    if ! diff -u "$STATE_DIR/iso-added-expected.txt" "$STATE_DIR/iso-added.txt"; then
        die "ISO tree additions differ from the seven pinned target packages"
    fi
    if ! diff -u "$STATE_DIR/iso-modified-expected.txt" "$STATE_DIR/iso-modified.txt"; then
        die "ISO tree files modified during pool injection differ from /proxmox/packages/Packages"
    fi
    [ ! -s "$STATE_DIR/iso-removed.txt" ] || die "target pool injection unexpectedly removed ISO tree files"
    TOTAL_PACKAGE_COUNT=$(grep -c '^Package: ' "$ISO_TREE/proxmox/packages/Packages" || true)
    [ "$TOTAL_PACKAGE_COUNT" -eq "$((BASE_PACKAGE_COUNT + PKG_COUNT))" ] \
        || die "Packages index stanza count is $TOTAL_PACKAGE_COUNT, expected $((BASE_PACKAGE_COUNT + PKG_COUNT))"
    verify_package_pool_dir "$ISO_TREE" "updated ISO package pool" "$TOTAL_PACKAGE_COUNT"
    verify_dists_trixie_dir "$ISO_TREE" "updated ISO dists/trixie" "$BASE_DISTS_DEB_COUNT"
    log "target package pool updated: $BASE_PACKAGE_COUNT -> $TOTAL_PACKAGE_COUNT Packages stanzas"
}

extract_initrd_root() {
    log "extracting initrd for policy verification"
    mkdir -p -- "$INITRD_ROOT"
    if ! ( cd "$INITRD_ROOT" && zstd -dc "$ISO_TREE/boot/initrd.img" | cpio -idm --no-absolute-filenames ) >"$LOG_DIR/06-extract-initrd.log" 2>&1; then
        tail -n 30 "$LOG_DIR/06-extract-initrd.log" >&2 || true
        die "initrd extraction failed"
    fi
    [ -d "$INITRD_ROOT" ] || die "initrd extraction produced no root"
}

verify_payload_all() {
    log "verifying payload, installer tree, initrd policy and ISO pool"
    if ! bash "$REPO_ROOT/iso/verify-wifi-payload.sh" \
        --manifest "$MANIFEST_FILE" \
        --payload "$PAYLOAD_DIR" \
        --installer-root "$INSTALLER_TREE" \
        --initrd-root "$INITRD_ROOT" \
        --iso-tree "$ISO_TREE" >"$LOG_DIR/07-verify-payload.log" 2>&1; then
        tail -n 40 "$LOG_DIR/07-verify-payload.log" >&2 || true
        die "payload/installer/initrd/ISO-pool verification failed (log: $LOG_DIR/07-verify-payload.log)"
    fi
    PAYLOAD_VERIFY_PASSED=$(awk '/^passed: /{n=$2} END{print n+0}' "$LOG_DIR/07-verify-payload.log")
    PAYLOAD_VERIFY_FAILED=$(awk '/^failed: /{n=$2} END{print n+0}' "$LOG_DIR/07-verify-payload.log")
    [ "$PAYLOAD_VERIFY_FAILED" -eq 0 ] || die "payload verification reported $PAYLOAD_VERIFY_FAILED failures"
    grep -q -x 'RESULT: PASS' "$LOG_DIR/07-verify-payload.log" || die "payload verification did not print RESULT: PASS"
    log "payload verification passed ($PAYLOAD_VERIFY_PASSED checks)"
}

repack_installer_squashfs() {
    log "repacking pve-installer.squashfs (zstd -19, 1 MiB, xattrs, fixed timestamps)"
    rm -f -- "$NEW_SQFS"
    local sort_paths="$STATE_DIR/squashfs-paths.txt"
    local sort_escaped="$STATE_DIR/squashfs-paths-escaped.txt"
    local sort_file="$STATE_DIR/squashfs-sort.txt"
    local entry_count
    (
        cd "$INSTALLER_TREE" || exit 1
        find . -mindepth 1 -printf '%P\n' | LC_ALL=C sort
    ) >"$sort_paths"
    if grep -Eq '(^[[:blank:]]|[[:blank:]]$)' "$sort_paths" \
        || grep -Fq $'\t' "$sort_paths" \
        || grep -Fq '\' "$sort_paths"; then
        die "installer tree has paths with leading/trailing whitespace, tabs or backslashes unsupported by deterministic squashfs sort"
    fi
    entry_count=$(wc -l <"$sort_paths" | tr -d '[:space:]')
    [ "$entry_count" -gt 0 ] || die "installer tree is empty"
    [ "$entry_count" -le 32767 ] \
        || die "installer tree has $entry_count entries; deterministic priority sort supports at most 32767"
    sed 's/ /\\ /g' "$sort_paths" >"$sort_escaped"
    paste -d ' ' "$sort_escaped" <(seq 1 "$entry_count") >"$sort_file"
    local content_manifest="$STATE_DIR/tree-content.sha256"
    local meta_manifest="$STATE_DIR/tree-meta.txt"
    (
        cd "$INSTALLER_TREE" || exit 1
        find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
    ) >"$content_manifest"
    (
        cd "$INSTALLER_TREE" || exit 1
        find . -mindepth 1 -printf '%y\t%m\t%u\t%g\t%p\t%l\n' | LC_ALL=C sort
    ) >"$meta_manifest"
    if ! mksquashfs "$INSTALLER_TREE" "$NEW_SQFS" \
        -noappend \
        -comp zstd -Xcompression-level 19 -b 1048576 \
        -xattrs -exports \
        -mkfs-time "$ISO_MODIFICATION_EPOCH" \
        -all-time "$ISO_MODIFICATION_EPOCH" \
        -root-time "$ISO_MODIFICATION_EPOCH" \
        -sort "$sort_file" >"$LOG_DIR/08-repack-squashfs.log" 2>&1; then
        tail -n 40 "$LOG_DIR/08-repack-squashfs.log" >&2 || true
        die "mksquashfs failed (log: $LOG_DIR/08-repack-squashfs.log)"
    fi
    [ -s "$NEW_SQFS" ] || die "mksquashfs produced no output"
    unsquashfs -s "$NEW_SQFS" >"$STATE_DIR/new-squashfs-info.txt" 2>&1 \
        || die "unsquashfs cannot read repacked pve-installer.squashfs"
    local info="$STATE_DIR/new-squashfs-info.txt"
    grep -q '^Found a valid SQUASHFS 4:0 superblock on ' "$info" || die "repacked squashfs is not valid SQUASHFS 4:0"
    grep -q '^Compression zstd$' "$info" || die "repacked squashfs compression is not zstd"
    grep -q '^[[:space:]]*compression-level 19$' "$info" || die "repacked squashfs zstd level is not 19"
    grep -q '^Block size 1048576$' "$info" || die "repacked squashfs block size is not 1048576"
    grep -q '^Filesystem is exportable via NFS$' "$info" || die "repacked squashfs is not exportable via NFS"
    grep -q '^Xattrs are compressed$' "$info" || die "repacked squashfs does not compress xattrs"
    grep -q '^Duplicates are removed$' "$info" || die "repacked squashfs does not remove duplicates"

    local check_dir="$WORK/squashfs-check"
    rm -rf -- "$check_dir"
    if ! unsquashfs -p 1 -no-progress -d "$check_dir" "$NEW_SQFS" >"$LOG_DIR/08a-verify-squashfs.log" 2>&1; then
        tail -n 30 "$LOG_DIR/08a-verify-squashfs.log" >&2 || true
        die "cannot extract repacked squashfs for content verification"
    fi
    (
        cd "$check_dir" || exit 1
        find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
    ) >"$STATE_DIR/squashfs-check-content.sha256"
    (
        cd "$check_dir" || exit 1
        find . -mindepth 1 -printf '%y\t%m\t%u\t%g\t%p\t%l\n' | LC_ALL=C sort
    ) >"$STATE_DIR/squashfs-check-meta.txt"
    if ! diff -u "$content_manifest" "$STATE_DIR/squashfs-check-content.sha256" >"$STATE_DIR/squashfs-content.diff"; then
        sed -n '1,30p' "$STATE_DIR/squashfs-content.diff" >&2
        die "repacked pve-installer.squashfs content does not match verified installer tree"
    fi
    if ! diff -u "$meta_manifest" "$STATE_DIR/squashfs-check-meta.txt" >"$STATE_DIR/squashfs-meta.diff"; then
        sed -n '1,30p' "$STATE_DIR/squashfs-meta.diff" >&2
        die "repacked pve-installer.squashfs metadata does not match verified installer tree"
    fi
    rm -rf -- "$check_dir"

    NEW_SQFS_SHA=$(sha256_file "$NEW_SQFS")
    NEW_SQFS_SIZE=$(stat -c %s -- "$NEW_SQFS")
    local tmp="$ISO_TREE/.pve-installer.squashfs.tmp.$$"
    install -m 0444 -- "$NEW_SQFS" "$tmp"
    mv -f -- "$tmp" "$ISO_TREE/pve-installer.squashfs"
    [ "$(sha256_file "$ISO_TREE/pve-installer.squashfs")" = "$NEW_SQFS_SHA" ] \
        || die "failed to place repacked squashfs in ISO tree"
    log "pve-installer.squashfs repacked: $NEW_SQFS_SIZE bytes, SHA-256 $NEW_SQFS_SHA"
}

normalize_iso_tree() {
    log "normalizing ISO tree modes, ownership and timestamps"
    find "$ISO_TREE" -type f -exec chmod 0444 {} +
    find "$ISO_TREE" -type d -exec chmod 0555 {} +
    local nonroot badmode
    nonroot=$(find "$ISO_TREE" \( ! -uid 0 -o ! -gid 0 \) -print -quit)
    [ -z "$nonroot" ] || die "ISO tree contains non-root-owned entry: ${nonroot#"$ISO_TREE"/}"
    badmode=$(find "$ISO_TREE" \( -type f ! -perm 0444 -o -type d ! -perm 0555 \) -print -quit)
    [ -z "$badmode" ] || die "ISO tree entry has unexpected mode: $badmode"
    find "$ISO_TREE" -exec touch -h -d "@${ISO_MODIFICATION_EPOCH}" {} +
    log "ISO tree normalized to root-owned 0444 files / 0555 directories, mtime epoch $ISO_MODIFICATION_EPOCH"
}

repack_iso() {
    log "repacking hybrid BIOS+UEFI ISO with fixed volume metadata and GPT GUID"
    TMP_ISO="$OUT_DIR/.${ISO_NAME}.tmp.$$"
    rm -f -- "$TMP_ISO"
    if ! xorriso -as mkisofs \
        -r \
        -V "$ISO_VOLID" \
        --modification-date="$ISO_MODIFICATION_DATE" \
        --set_all_file_dates "$ISO_MODIFICATION_TIMESTRING" \
        --gpt_disk_guid "$ISO_GPT_DISK_GUID_HEX" \
        --grub2-mbr "--interval:local_fs:0s-15s:zero_mbrpt,zero_gpt,zero_apm:$ISO_INPUT" \
        --protective-msdos-label \
        -partition_cyl_align off \
        -partition_offset 0 \
        -partition_hd_cyl 108 \
        -partition_sec_hd 32 \
        -apm-block-size 2048 \
        -hfsplus \
        -efi-boot-part --efi-boot-image \
        -c /boot/boot.cat \
        -b /boot/grub/i386-pc/eltorito.img \
        -no-emul-boot -boot-load-size 4 -boot-info-table --grub2-boot-info \
        -eltorito-alt-boot \
        -e /efi.img -no-emul-boot -boot-load-size 16384 \
        -o "$TMP_ISO" "$ISO_TREE" >"$LOG_DIR/09-repack-iso.log" 2>&1; then
        tail -n 40 "$LOG_DIR/09-repack-iso.log" >&2 || true
        die "xorriso hybrid ISO repack failed (log: $LOG_DIR/09-repack-iso.log)"
    fi
    [ -s "$TMP_ISO" ] || die "xorriso produced no ISO"
    local size
    size=$(stat -c %s -- "$TMP_ISO")
    [ $((size % 2048)) -eq 0 ] || die "repacked ISO size is not a multiple of 2048 bytes: $size"
    log "ISO repacked: $size bytes"
}

validate_output_iso() {
    local iso=$1
    local val="$VAL_DIR"
    local vlog="$LOG_DIR/10-validate-output-iso.log"
    local vfail="$STATE_DIR/validation-failures.txt"
    VAL_PASS=0
    VAL_FAIL=0
    : >"$vlog"
    : >"$vfail"
    rm -rf -- "$val"
    mkdir -p -- "$val/extracted"

    val_ok() {
        VAL_PASS=$((VAL_PASS + 1))
        printf 'ok   %s\n' "$*" >>"$vlog"
    }
    val_bad() {
        VAL_FAIL=$((VAL_FAIL + 1))
        printf 'FAIL %s\n' "$*" >>"$vlog"
        printf 'FAIL %s\n' "$*" >>"$vfail"
    }
    val_eq() { # <description> <actual> <expected>
        local desc=$1 actual=$2 expected=$3
        if [ "$actual" = "$expected" ]; then
            val_ok "$desc ($actual)"
        else
            val_bad "$desc: got '$actual', expected '$expected'"
        fi
    }
    val_regex() { # <description> <file> <ERE>
        local desc=$1 file=$2 pattern=$3
        if grep -Eq -- "$pattern" "$file"; then
            val_ok "$desc"
        else
            val_bad "$desc (missing pattern $pattern)"
        fi
    }
    val_fixed_line() { # <description> <file> <exact line>
        local desc=$1 file=$2 line=$3
        if grep -F -x -q -- "$line" "$file"; then
            val_ok "$desc"
        else
            val_bad "$desc (missing line: $line)"
        fi
    }
    val_fixed_count() { # <description> <file> <exact line> <expected count>
        local desc=$1 file=$2 line=$3 expected=$4 n
        n=$(grep -F -x -c -- "$line" "$file" || true)
        val_eq "$desc" "$n" "$expected"
    }
    val_sha() { # <description> <file> <sha256>
        local desc=$1 file=$2 expected=$3 actual
        if [ ! -f "$file" ]; then
            val_bad "$desc (missing file $file)"
            return 0
        fi
        actual=$(sha256_file "$file")
        if [ "$actual" = "$expected" ]; then
            val_ok "$desc ($actual)"
        else
            val_bad "$desc: got $actual, expected $expected"
        fi
    }

    if xorriso -indev "$iso" -pvd_info >"$val/pvd.txt" 2>"$val/pvd.err" \
        && xorriso -indev "$iso" -report_el_torito plain >"$val/el_torito.txt" 2>"$val/el_torito.err" \
        && xorriso -indev "$iso" -report_system_area plain >"$val/system_area.txt" 2>"$val/system_area.err"; then
        val_ok "xorriso reads output ISO metadata"
    else
        val_bad "xorriso cannot read output ISO metadata"
    fi

    # Volume metadata / ISO filesystem UUID.
    val_regex "PVD volume ID is PVE" "$val/pvd.txt" '^Volume Id[[:space:]]*: PVE$'
    val_regex "PVD creation time is $ISO_MODIFICATION_DATE" "$val/pvd.txt" "^Creation Time:[[:space:]]+${ISO_MODIFICATION_DATE}$"
    val_regex "PVD modification time is $ISO_MODIFICATION_DATE" "$val/pvd.txt" "^Modif\. Time[[:space:]]*:[[:space:]]+${ISO_MODIFICATION_DATE}$"
    local label uuid
    label=$(blkid -p -o value -s LABEL "$iso" 2>/dev/null || true)
    uuid=$(blkid -p -o value -s UUID "$iso" 2>/dev/null || true)
    val_eq "blkid volume label" "$label" "$ISO_VOLID"
    val_eq "blkid volume UUID" "$uuid" "$ISO_VOLUME_UUID"

    # El Torito BIOS + UEFI boot entries.
    local boot_entries
    boot_entries=$(grep -c '^El Torito boot img' "$val/el_torito.txt" || true)
    val_eq "El Torito has exactly two boot entries" "$boot_entries" "2"
    val_regex "El Torito catalog exists" "$val/el_torito.txt" '^El Torito catalog[[:space:]]*:[[:space:]]+[0-9]+[[:space:]]+1$'
    val_regex "El Torito boot catalog path is /boot/boot.cat" "$val/el_torito.txt" '^El Torito cat path[[:space:]]*:[[:space:]]*/boot/boot\.cat$'
    val_regex "El Torito entry 1 is BIOS with load size 4" "$val/el_torito.txt" '^El Torito boot img :[[:space:]]+1[[:space:]]+BIOS[[:space:]]+y[[:space:]]+none[[:space:]]+0x0000[[:space:]]+0x00[[:space:]]+4[[:space:]]+[0-9]+$'
    val_regex "El Torito entry 2 is UEFI with load size 16384" "$val/el_torito.txt" '^El Torito boot img :[[:space:]]+2[[:space:]]+UEFI[[:space:]]+y[[:space:]]+none[[:space:]]+0x0000[[:space:]]+0x00[[:space:]]+16384[[:space:]]+[0-9]+$'
    val_regex "BIOS boot image is /boot/grub/i386-pc/eltorito.img" "$val/el_torito.txt" '^El Torito img path[[:space:]]*:[[:space:]]+1[[:space:]]+/boot/grub/i386-pc/eltorito\.img$'
    val_regex "UEFI boot image is /efi.img" "$val/el_torito.txt" '^El Torito img path[[:space:]]*:[[:space:]]+2[[:space:]]+/efi\.img$'
    val_regex "BIOS boot image has boot-info-table + grub2-boot-info" "$val/el_torito.txt" '^El Torito img opts[[:space:]]*:[[:space:]]+1[[:space:]]+boot-info-table grub2-boot-info$'

    # Hybrid MBR/GPT/APM/HFS+ system area.
    val_fixed_line "hybrid boot summary preserved" "$val/system_area.txt" 'System area summary: MBR protective-msdos-label grub2-mbr cyl-align-off GPT APM'
    val_regex "MBR protective partition is present" "$val/system_area.txt" '^MBR partition[[:space:]]*:[[:space:]]+1[[:space:]]+0x00[[:space:]]+0xee[[:space:]]+1[[:space:]]+[0-9]+$'
    local gpt_guid
    gpt_guid=$(grep '^GPT disk GUID' "$val/system_area.txt" | head -n 1 | cut -d: -f2 | tr -d '[:space:]' | tr 'A-F' 'a-f')
    val_eq "GPT disk GUID is pinned" "$gpt_guid" "$ISO_GPT_DISK_GUID_HEX"
    val_fixed_line "GPT EFI boot partition points at /efi.img" "$val/system_area.txt" 'GPT partition path :   2  /efi.img'
    val_fixed_line "GPT EFI boot partition is named EFI boot partition" "$val/system_area.txt" 'GPT partname local :   2  EFI boot partition'
    val_fixed_line "GPT EFI boot partition geometry is 636+16384 sectors" "$val/system_area.txt" 'GPT start and size :   2  636  16384'
    val_regex "GPT HFS+ partition is present" "$val/system_area.txt" '^GPT partname local[[:space:]]*:[[:space:]]+3[[:space:]]+HFSPLUS$'
    val_fixed_line "APM HFS+ hybrid partition is present" "$val/system_area.txt" 'APM partition name :   2  HFSPLUS_Hybrid'
    val_fixed_line "APM partition 2 is Apple_HFS" "$val/system_area.txt" 'APM partition type :   2  Apple_HFS'

    # Extract only the files needed for output validation.
    local -a extract_paths=(
        /boot/linux26
        /boot/initrd.img
        /boot/grub/grub.cfg
        /boot/grub/i386-pc/eltorito.img
        /boot/grubx64.efi.signed
        /boot/memtest86+x86_64
        /boot/boot.cat
        /efi.img
        /efi/boot/bootx64.efi
        /efi/boot/grubx64.efi
        /efi/boot/grub.cfg
        /pve-base.squashfs
        /pve-installer.squashfs
        /proxmox/packages/Packages
        /System/Library/CoreServices/boot.efi
        "/.disk/${ISO_VOLUME_UUID}.uuid"
    )
    local pkg _ver _arch fn _sha _size
    while IFS=$'\t' read -r pkg _ver _arch fn _sha _size; do
        [ -n "$pkg" ] || continue
        extract_paths+=("/proxmox/packages/$fn")
    done <"$PAYLOAD_DIR/packages.tsv"

    local -a xargs=( -osirrox on -indev "$iso" )
    local abs dest
    for abs in "${extract_paths[@]}"; do
        dest="$val/extracted/${abs#/}"
        mkdir -p -- "$(dirname "$dest")"
        xargs+=( -extract "$abs" "$dest" )
    done
    if xorriso "${xargs[@]}" >"$LOG_DIR/10-extract-output-validation.log" 2>&1; then
        val_ok "extracted boot files, squashfs images, package pool entries and FS UUID marker from output ISO"
    else
        val_bad "failed to extract validation files from output ISO"
    fi
    for abs in "${extract_paths[@]}"; do
        dest="$val/extracted/${abs#/}"
        if [ -e "$dest" ]; then
            val_ok "output ISO contains $abs"
        else
            val_bad "output ISO is missing $abs"
        fi
    done

    # Untouched boot chain, signed binaries, kernel, initrd and base rootfs.
    local rel expected actual_f
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        expected=$(awk -v p="$rel" '$2 == p {print $1}' "$STATE_DIR/protected.sha256")
        actual_f="$val/extracted/$rel"
        if [ -z "$expected" ]; then
            val_bad "protected file $rel missing from baseline hash list"
        elif [ ! -f "$actual_f" ]; then
            val_bad "protected file /$rel missing from output ISO"
        else
            val_sha "unchanged protected file /$rel" "$actual_f" "$expected"
        fi
    done < <(printf '%s\n' "${PROTECTED_FILES[@]}" | LC_ALL=C sort)

    val_sha "output ISO /pve-installer.squashfs matches repacked squashfs" "$val/extracted/pve-installer.squashfs" "$NEW_SQFS_SHA"
    if [ -f "$val/extracted/.disk/${ISO_VOLUME_UUID}.uuid" ]; then
        val_ok "output ISO has FS UUID marker /.disk/${ISO_VOLUME_UUID}.uuid"
    else
        val_bad "output ISO lacks FS UUID marker /.disk/${ISO_VOLUME_UUID}.uuid"
    fi

    # Shared GRUB menu and BIOS boot image sanity.
    if grep -Fq '/boot/linux26' "$val/extracted/boot/grub/grub.cfg" && grep -Fq '/boot/initrd.img' "$val/extracted/boot/grub/grub.cfg"; then
        val_ok "shared GRUB menu references /boot/linux26 and /boot/initrd.img"
    else
        val_bad "shared GRUB menu no longer references /boot/linux26 and /boot/initrd.img"
    fi
    local orig_elt_size out_elt_size
    orig_elt_size=$(stat -c %s -- "$ISO_TREE/boot/grub/i386-pc/eltorito.img")
    out_elt_size=$(stat -c %s -- "$val/extracted/boot/grub/i386-pc/eltorito.img" 2>/dev/null || printf '0')
    val_eq "BIOS El Torito image size matches source" "$out_elt_size" "$orig_elt_size"
    val_eq "El Torito boot catalog file is present" "$([ -s "$val/extracted/boot/boot.cat" ] && printf yes || printf no)" "yes"

    # UEFI ESP contents and UUID search consistency.
    val_fixed_line "UEFI /efi/boot/grub.cfg searches for the ISO UUID" "$val/extracted/efi/boot/grub.cfg" "search --fs-uuid --set=root ${ISO_VOLUME_UUID}"
    local -a esp_pairs=(
        "grub.cfg:$val/efi-grub.cfg"
        "BOOTX64.EFI:$val/efi-bootx64.efi"
        "grubx64.efi:$val/efi-grubx64.efi"
    )
    local pair esp_name esp_out
    for pair in "${esp_pairs[@]}"; do
        esp_name=${pair%%:*}
        esp_out=${pair#*:}
        if MTOOLS_SKIP_CHECK=1 mcopy -o -i "$val/extracted/efi.img" "::/EFI/BOOT/$esp_name" "$esp_out" >>"$val/mtools.log" 2>&1; then
            val_ok "UEFI ESP contains EFI/BOOT/$esp_name"
        else
            val_bad "UEFI ESP lacks EFI/BOOT/$esp_name"
        fi
    done
    val_sha "ESP grub.cfg matches ISO /efi/boot/grub.cfg" "$val/efi-grub.cfg" "$(sha256_file "$val/extracted/efi/boot/grub.cfg")"
    val_sha "ESP BOOTX64.EFI matches ISO /efi/boot/bootx64.efi" "$val/efi-bootx64.efi" "$(sha256_file "$val/extracted/efi/boot/bootx64.efi")"
    val_sha "ESP grubx64.efi matches ISO /efi/boot/grubx64.efi" "$val/efi-grubx64.efi" "$(sha256_file "$val/extracted/efi/boot/grubx64.efi")"
    val_fixed_line "embedded ESP grub.cfg searches for the ISO UUID" "$val/efi-grub.cfg" "search --fs-uuid --set=root ${ISO_VOLUME_UUID}"

    # Output target package pool and Packages index.
    local packages_file="$val/extracted/proxmox/packages/Packages"
    val_eq "output Packages stanza count" "$(grep -c '^Package: ' "$packages_file" || true)" "$TOTAL_PACKAGE_COUNT"
    while IFS=$'\t' read -r pkg _ver _arch fn sha size; do
        [ -n "$pkg" ] || continue
        val_sha "output pool package $fn SHA-256" "$val/extracted/proxmox/packages/$fn" "$sha"
        val_eq "output pool package $fn size" "$(stat -c %s -- "$val/extracted/proxmox/packages/$fn" 2>/dev/null || printf 0)" "$size"
        val_fixed_count "output Packages has one stanza for $pkg" "$packages_file" "Package: $pkg" "1"
        val_fixed_line "output Packages Filename for $pkg" "$packages_file" "Filename: ./$fn"
        val_fixed_line "output Packages SHA256 for $pkg" "$packages_file" "SHA256: $sha"
    done <"$PAYLOAD_DIR/packages.tsv"
    mkdir -p -- "$val/output-tree/proxmox" "$val/output-tree/dists"
    if xorriso -osirrox on -indev "$iso" \
        -extract /proxmox/packages "$val/output-tree/proxmox/packages" \
        -extract /dists/trixie "$val/output-tree/dists/trixie" \
        >"$LOG_DIR/10-extract-output-pool.log" 2>&1; then
        val_ok "extracted full /proxmox/packages and /dists/trixie trees from output ISO"
    else
        val_bad "failed to extract full /proxmox/packages and /dists/trixie trees from output ISO"
    fi
    if ( verify_package_pool_dir "$val/output-tree" "output ISO package pool" "$TOTAL_PACKAGE_COUNT" ) \
        >"$val/verify-output-pool-full.log" 2>&1; then
        val_ok "output ISO package pool matches Packages SHA-256/size for all $TOTAL_PACKAGE_COUNT entries"
    else
        val_bad "output ISO package pool verification failed (see $val/verify-output-pool-full.log)"
    fi
    if ( verify_dists_trixie_dir "$val/output-tree" "output ISO dists/trixie" "$BASE_DISTS_DEB_COUNT" ) \
        >"$val/verify-output-dists.log" 2>&1; then
        val_ok "output ISO dists/trixie matches pinned Release and Packages for all $BASE_DISTS_DEB_COUNT entries"
    else
        val_bad "output ISO dists/trixie verification failed (see $val/verify-output-dists.log)"
    fi
    local micro="$val/micro-iso-tree"
    mkdir -p -- "$micro/proxmox"
    ln -s -- "$val/extracted/proxmox/packages" "$micro/proxmox/packages"
    if bash "$REPO_ROOT/iso/verify-wifi-payload.sh" --manifest "$MANIFEST_FILE" --iso-tree "$micro" \
        >"$val/verify-output-pool.log" 2>&1; then
        val_ok "verify-wifi-payload --iso-tree on package pool extracted from output ISO"
    else
        val_bad "verify-wifi-payload --iso-tree failed on package pool extracted from output ISO (see $val/verify-output-pool.log)"
    fi

    if [ "$VAL_FAIL" -gt 0 ]; then
        sed -n '1,40p' "$vfail" >&2
        die "output ISO validation failed: $VAL_PASS passed, $VAL_FAIL failed (log: $vlog)"
    fi
    VALIDATION_PASSED=$VAL_PASS
    log "output ISO validation passed ($VAL_PASS checks)"
}

build_manifest() {
    log "generating deterministic build manifest"
    local protected_json git_dirty_json manifest_base
    protected_json=$(awk '{print $1 "\t" $2}' "$STATE_DIR/protected.sha256" \
        | jq -Rn '[inputs | split("\t") | {path: ("/" + .[1]), sha256: .[0]}]')
    if [ "$SOURCE_DIRTY" -eq 1 ]; then
        git_dirty_json=true
    else
        git_dirty_json=false
    fi
    manifest_base=$(basename -- "$MANIFEST_FILE")
    TMP_MANIFEST="$OUT_DIR/.${MANIFEST_NAME}.tmp.$$"

    jq -n \
        --arg product "Proxmox Wi-Fi Edition" \
        --arg edition "$PWE_EDITION" \
        --arg pve_version "$PVE_VERSION" \
        --slurpfile dm "$MANIFEST_FILE" \
        --arg driver_manifest_name "$manifest_base" \
        --arg driver_manifest_sha "$DRIVER_MANIFEST_SHA" \
        --arg git_commit "$GIT_COMMIT" \
        --argjson git_dirty "$git_dirty_json" \
        --arg toolchain_lock "$TOOLCHAIN_LOCK" \
        --arg xorriso_version "$XORRISO_VERSION" \
        --arg xorriso_pkg "$XORRISO_PKG_VERSION" \
        --arg mksquashfs_version "$MKSQUASHFS_VERSION" \
        --arg squashfs_pkg "$SQUASHFS_PKG_VERSION" \
        --arg base_filename "$BASE_ISO_FILENAME" \
        --arg base_url "$BASE_ISO_URL" \
        --arg base_sha "$BASE_ISO_SHA" \
        --argjson base_size "$BASE_ISO_SIZE" \
        --argjson base_pkg_count "$BASE_PKG_COUNT" \
        --argjson total_pkg_count "$TOTAL_PACKAGE_COUNT" \
        --argjson pkg_count "$PKG_COUNT" \
        --arg payload_manifest_sha "$PAYLOAD_MANIFEST_SHA" \
        --argjson payload_live_count "$PAYLOAD_LIVE_COUNT" \
        --argjson payload_verify_passed "$PAYLOAD_VERIFY_PASSED" \
        --argjson validation_passed "$VALIDATION_PASSED" \
        --argjson sqfs_size "$NEW_SQFS_SIZE" \
        --arg sqfs_sha "$NEW_SQFS_SHA" \
        --argjson protected "$protected_json" \
        --rawfile live_added "$STATE_DIR/live-added.txt" \
        --rawfile live_modified "$STATE_DIR/live-modified.txt" \
        --arg volid "$ISO_VOLID" \
        --arg uuid "$ISO_VOLUME_UUID" \
        --arg moddate "$ISO_MODIFICATION_DATE" \
        --arg epoch "$ISO_MODIFICATION_EPOCH" \
        --arg timestamp_utc "$ISO_MODIFICATION_UTC" \
        --arg gpt_guid_rfc "$ISO_GPT_DISK_GUID_RFC" \
        --arg iso_name "$ISO_NAME" \
        --arg iso_sha "$ISO_SHA" \
        --argjson iso_size "$ISO_SIZE" \
        --arg manifest_name "$MANIFEST_NAME" \
        '
        ($dm[0]) as $m |
        ($m.packages.target_pool_add | map(select(.name == "pve-broadcom-sta-wl")) | .[0]) as $localdeb |
        {
          schema_version: 1,
          product: $product,
          edition: $edition,
          source: {
            git_commit: $git_commit,
            git_dirty: $git_dirty,
            build_script: "build/build-wifi-iso.sh",
            driver_manifest_filename: $driver_manifest_name,
            driver_manifest_sha256: $driver_manifest_sha
          },
          proxmox: {
            version: $pve_version,
            base_iso: {
              filename: $base_filename,
              url: $base_url,
              sha256: $base_sha,
              size_bytes: $base_size,
              volume_id: $volid,
              volume_uuid: $uuid,
              modification_date: $moddate,
              package_stanza_count: $base_pkg_count
            },
            kernel: {
              release: $m.proxmox.kernel.release,
              architecture: $m.proxmox.kernel.architecture,
              package_version: $m.proxmox.kernel.package_version,
              signed_package: {
                name: $m.proxmox.kernel.signed_kernel_package.name,
                version: $m.proxmox.kernel.signed_kernel_package.version,
                filename: $m.proxmox.kernel.signed_kernel_package.filename,
                sha256: $m.proxmox.kernel.signed_kernel_package.sha256,
                size_bytes: $m.proxmox.kernel.signed_kernel_package.size
              }
            }
          },
          driver: {
            name: $m.driver.selected.name,
            package: $m.driver.selected.package,
            upstream_version: $m.driver.selected.upstream_version,
            proprietary: $m.driver.selected.proprietary,
            source_package: $m.driver.source_package.package,
            source_version: $m.driver.source_package.version,
            source_package_sha256: $m.driver.source_package.sha256,
            module: {
              filename: "wl.ko",
              sha256: $m.driver.build.verified_result.wl_ko_sha256,
              size_bytes: $m.driver.build.verified_result.wl_ko_size,
              vermagic: $m.driver.module.vermagic,
              license: $m.driver.module.license,
              depends: $m.driver.module.depends,
              alias: $m.driver.module.alias,
              embedded_firmware: $m.driver.module.embedded_firmware,
              external_firmware_declarations: $m.driver.module.external_firmware_declarations
            },
            package_deb: {
              filename: $localdeb.filename,
              sha256: $localdeb.sha256,
              size_bytes: $localdeb.size
            },
            firmware: {
              embedded: true,
              external_files_required: false,
              note: "Broadcom firmware is embedded in wl.ko; no external Broadcom firmware files are required or added"
            },
            license: "MIXED/Proprietary - see drivers/wifi-driver-manifest.json and docs/wifi-driver.md"
          },
          firmware: {
            regulatory_database: {
              package: $m.firmware.regulatory_database.package,
              version: $m.firmware.regulatory_database.version,
              filename: $m.firmware.regulatory_database.filename,
              sha256: $m.firmware.regulatory_database.sha256,
              signer: $m.firmware.regulatory_database.signature.debian_variant_signer,
              runtime_paths: $m.firmware.regulatory_database.required_runtime_paths
            }
          },
          userspace: {
            target_packages: ($m.packages.target_pool_add | map({name, version, architecture, filename, sha256, size_bytes: .size})),
            installer_live_tools: $m.userspace.installer_live_required_files.binaries,
            live_payload_files: $payload_live_count
          },
          target_pool: {
            base_package_stanzas: $base_pkg_count,
            added_packages: $pkg_count,
            total_package_stanzas: $total_pkg_count,
            packages: ($m.packages.target_pool_add | map({name, version, architecture, filename, sha256, size_bytes: .size, iso_path: ("/proxmox/packages/" + .filename)}))
          },
          payload: {
            driver_manifest_sha256: $driver_manifest_sha,
            payload_manifest_sha256: $payload_manifest_sha,
            live_file_count: $payload_live_count,
            live_components: {
              wl_driver: true,
              installer_wifi_stage: true,
              installed_target_hook: true,
              host_wifi_persistence: true,
              guest_routed_nat: true,
              live_dhcp_wired_only: true
            }
          },
          squashfs: {
            path: "/pve-installer.squashfs",
            compression: "zstd",
            compression_level: 19,
            block_size: 1048576,
            xattrs: true,
            exportable_nfs: true,
            sha256: $sqfs_sha,
            size_bytes: $sqfs_size
          },
          boot: {
            volume_id: $volid,
            volume_uuid: $uuid,
            modification_date: $moddate,
            boot_catalog: "/boot/boot.cat",
            bios_el_torito: {
              image: "/boot/grub/i386-pc/eltorito.img",
              platform: "BIOS",
              load_size_sectors: 4,
              options: ["boot-info-table", "grub2-boot-info"]
            },
            uefi_el_torito: {
              image: "/efi.img",
              platform: "UEFI",
              load_size_sectors: 16384,
              esp_files: ["EFI/BOOT/BOOTX64.EFI", "EFI/BOOT/grubx64.efi", "EFI/BOOT/grub.cfg"]
            },
            hybrid: {
              system_area: "MBR protective-msdos-label grub2-mbr cyl-align-off GPT APM",
              partition_tables: ["GPT", "APM", "HFS+"],
              gpt_disk_guid: $gpt_guid_rfc
            }
          },
          modifications: {
            iso_modified: [
              {
                path: "/proxmox/packages/Packages",
                description: "Appended seven pinned Wi-Fi package stanzas, preserving existing stanzas (554 -> 561)"
              },
              {
                path: "/pve-installer.squashfs",
                description: "Repacked live installer squashfs with T4-T7 Wi-Fi payload (zstd-19, 1 MiB blocks, xattrs, fixed timestamps)"
              }
            ],
            iso_added: ($m.packages.target_pool_add | map({path: ("/proxmox/packages/" + .filename), package: .name, version, sha256, size_bytes: .size})),
            live_squashfs_added: ($live_added | split("\n") | map(select(length > 0))),
            live_squashfs_modified: ($live_modified | split("\n") | map(select(length > 0))),
            boot_chain_unchanged: $protected,
            initramfs_unchanged: {
              path: "/boot/initrd.img",
              sha256: ($protected | map(select(.path == "/boot/initrd.img")) | .[0].sha256)
            },
            base_squashfs_unchanged: {
              path: "/pve-base.squashfs",
              sha256: ($protected | map(select(.path == "/pve-base.squashfs")) | .[0].sha256)
            },
            dists_trixie_unchanged: true
          },
          toolchain: {
            lock: $toolchain_lock,
            xorriso_version: $xorriso_version,
            xorriso_package_version: $xorriso_pkg,
            mksquashfs_version: $mksquashfs_version,
            squashfs_tools_package_version: $squashfs_pkg
          },
          reproducibility: {
            deterministic: true,
            source_date_epoch: ($epoch | tonumber),
            timestamp_utc: $timestamp_utc,
            strategy: "Fixed ISO modification-date/UUID, pinned GPT disk GUID, fixed Rock Ridge boot/record timestamps, root-owned 0444/0555 tree, single-threaded unsquashfs extraction, path-sorted deterministic mksquashfs priorities with fixed mkfs/all/root times, LC_ALL=C and TZ=UTC.",
            verification: "Two clean rebuilds produce byte-identical ISO files; see docs/iso-build.md"
          },
          verification: {
            output_iso_checks_passed: $validation_passed,
            output_iso_checks_failed: 0,
            payload_and_injection_checks_passed: $payload_verify_passed,
            payload_and_injection_checks_failed: 0,
            repacked_squashfs_content_verified: true,
            bios_el_torito: true,
            uefi_el_torito: true,
            hybrid_system_area: true,
            boot_chain_files_unchanged: true,
            package_pool_all_entries_verified: true,
            dists_trixie_content_verified: true,
            sha256sums_verified: true
          },
          output: {
            iso_filename: $iso_name,
            iso_sha256: $iso_sha,
            iso_size_bytes: $iso_size,
            sha256sums_filename: "SHA256SUMS",
            build_manifest_filename: $manifest_name
          }
        }
        ' >"$TMP_MANIFEST"

    jq -e \
        --arg pve "$PVE_VERSION" \
        --arg kver "$KVER" \
        --arg sha "$ISO_SHA" \
        --arg iso "$ISO_NAME" \
        '.schema_version == 1
         and .proxmox.version == $pve
         and .proxmox.kernel.release == $kver
         and (.driver.upstream_version | length > 0)
         and (.firmware.regulatory_database.version | length > 0)
         and (.modifications.iso_added | length == 7)
         and (.modifications.live_squashfs_added | length > 0)
         and (.modifications.live_squashfs_modified | length > 0)
         and .output.iso_filename == $iso
         and .output.iso_sha256 == $sha
         and .verification.package_pool_all_entries_verified == true
         and .verification.dists_trixie_content_verified == true' "$TMP_MANIFEST" >/dev/null \
        || die "generated build manifest failed schema validation"
    chmod 0644 "$TMP_MANIFEST"
    log "build manifest generated: $TMP_MANIFEST"
}

publish_outputs() {
    log "publishing ISO, SHA256SUMS and build manifest"
    local final_iso="$OUT_DIR/$ISO_NAME"
    local final_sums="$OUT_DIR/SHA256SUMS"
    local final_manifest="$OUT_DIR/$MANIFEST_NAME"
    TMP_SUMS="$OUT_DIR/.SHA256SUMS.tmp.$$"
    printf '%s  %s\n' "$ISO_SHA" "$ISO_NAME" >"$TMP_SUMS"
    chmod 0644 "$TMP_SUMS"
    mv -f -- "$TMP_ISO" "$final_iso"
    TMP_ISO=''
    mv -f -- "$TMP_SUMS" "$final_sums"
    TMP_SUMS=''
    mv -f -- "$TMP_MANIFEST" "$final_manifest"
    TMP_MANIFEST=''
    chmod 0644 -- "$final_iso" "$final_sums" "$final_manifest"
    if ! ( cd "$OUT_DIR" && sha256sum -c SHA256SUMS ) >"$LOG_DIR/11-checksums.log" 2>&1; then
        cat "$LOG_DIR/11-checksums.log" >&2 || true
        die "SHA256SUMS verification failed for $final_iso"
    fi
    [ "$(sha256_file "$final_iso")" = "$ISO_SHA" ] || die "published ISO SHA-256 changed after move"
    [ "$(jq -r '.output.iso_sha256' "$final_manifest")" = "$ISO_SHA" ] \
        || die "build manifest checksum does not match published ISO"
    log "checksums verified: $(cat "$LOG_DIR/11-checksums.log")"
    echo
    echo "Proxmox Wi-Fi Edition ISO built successfully"
    echo "  ISO:       $final_iso"
    echo "  SHA-256:   $ISO_SHA"
    echo "  Size:      $ISO_SIZE bytes"
    echo "  Checksums: $final_sums"
    echo "  Manifest:  $final_manifest"
    echo "  Logs:      $LOG_DIR"
}

main() {
    need_cmd jq git xorriso blkid sha256sum realpath stat awk grep find sort comm join diff sed basename paste seq mksquashfs unsquashfs zstd cpio patch modinfo nm dpkg-deb dpkg-query mcopy python3 mktemp wc tr readlink
    load_driver_manifest
    validate_paths
    check_source_tree
    verify_official_iso
    require_root
    prepare_workdirs
    validate_toolchain

    extract_iso_tree
    build_payload
    extract_installer_tree
    inject_live_tree
    inject_target_pool
    extract_initrd_root
    verify_payload_all
    repack_installer_squashfs
    normalize_iso_tree
    repack_iso
    validate_output_iso "$TMP_ISO"

    ISO_SHA=$(sha256_file "$TMP_ISO")
    ISO_SIZE=$(stat -c %s -- "$TMP_ISO")
    local iso_blocks=$((ISO_SIZE / 2048))
    log "prepared final ISO: $ISO_SIZE bytes ($iso_blocks x 2048-byte sectors), SHA-256 $ISO_SHA"

    build_manifest
    publish_outputs

    if [ "$CLEANUP" -eq 1 ]; then
        rm -rf -- "$WORK/iso-tree" "$WORK/installer-squashfs" "$WORK/initrd-root" "$WORK/validation" "$WORK/repacked"
        log "removed heavy intermediate work trees (logs kept in $LOG_DIR)"
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
