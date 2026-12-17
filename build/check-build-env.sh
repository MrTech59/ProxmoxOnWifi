#!/usr/bin/env bash
#
# Validate the Proxmox Wi-Fi Edition ISO build toolchain.
#
# Read-only and idempotent. Checks:
#   1. distribution matches a pinned lock (Debian 13 / Ubuntu 24.04 / Mint 22.x)
#   2. required commands are present (including /usr/sbin helpers)
#   3. required boot assets exist (OVMF, isolinux, syslinux, GRUB)
#   4. installed package versions match build/versions/<target>.tsv
#
# Exits 0 only when all checks pass. Use --allow-drift to accept version
# drift while still requiring every tool and boot asset.
#
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
VERSIONS_DIR="$SCRIPT_DIR/versions"

ALLOW_DRIFT=0

usage() {
    cat <<'EOF'
Usage: check-build-env.sh [--allow-drift]

Validates the ISO build toolchain against build/versions/<target>.tsv.

Options:
      --allow-drift  Report installed version mismatches as allowed drift
                     instead of failures.
  -h, --help         Show this help.
EOF
}

while (($#)); do
    case "$1" in
        --allow-drift) ALLOW_DRIFT=1 ;;
        -h|--help) usage; exit 0 ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

if [[ ! -r /etc/os-release ]]; then
    printf 'FAIL: /etc/os-release is not readable\n' >&2
    exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release

detect_lock() {
    local id=${ID:-}
    local ver=${VERSION_ID:-}
    local codename=${VERSION_CODENAME:-}
    local ubuntu_codename=${UBUNTU_CODENAME:-}
    case "$id" in
        debian)
            if [[ "$ver" == 13 || "$ver" == 13.* || "$codename" == trixie ]]; then
                printf '%s\n' "debian-13.5.tsv"
                return 0
            fi
            ;;
        ubuntu)
            if [[ "$ver" == 24.04 ]]; then
                printf '%s\n' "ubuntu-24.04.tsv"
                return 0
            fi
            ;;
        linuxmint)
            if [[ "$ubuntu_codename" == noble || "$ver" == 22.* ]]; then
                printf '%s\n' "ubuntu-24.04.tsv"
                return 0
            fi
            ;;
    esac
    return 1
}

PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$1"
}
bad() {
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n' "$1" >&2
}

LOCK_NAME=$(detect_lock || true)
if [[ -z "$LOCK_NAME" ]]; then
    bad "unsupported distribution ID=${ID:-unknown} VERSION_ID=${VERSION_ID:-unknown} (supported: Debian 13, Ubuntu 24.04, Linux Mint 22.x)"
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
    exit 1
fi
LOCK_FILE="$VERSIONS_DIR/$LOCK_NAME"
if [[ ! -r "$LOCK_FILE" ]]; then
    bad "version lock not readable: $LOCK_FILE"
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
    exit 1
fi

printf 'Distribution: %s %s (%s)\n' "${NAME:-unknown}" "${VERSION_ID:-unknown}" "$LOCK_NAME"
printf 'Kernel:       %s %s\n' "$(uname -srm)" "$(uname -m)"

# ---------------------------------------------------------------- commands --
resolve_cmd() {
    local name=$1 path
    if path=$(command -v "$name" 2>/dev/null) && [[ -n "$path" ]]; then
        printf '%s\n' "$path"
        return 0
    fi
    for dir in /usr/sbin /sbin /usr/bin /bin /usr/local/sbin /usr/local/bin; do
        if [[ -x "$dir/$name" ]]; then
            printf '%s\n' "$dir/$name"
            return 0
        fi
    done
    return 1
}

REQUIRED_COMMANDS=(
    git curl wget gpg sha256sum patch
    xorriso mksquashfs unsquashfs cpio xz zstd mcopy mkfs.vfat
    grub-mkimage grub-mkstandalone grub-mkrescue
    qemu-system-x86_64 qemu-img
    dpkg-buildpackage dpkg-deb dh dkms gcc make perl bc pahole
    shellcheck isoinfo isohybrid implantisomd5 checkisomd5
    iw wpa_supplicant rfkill dnsmasq
    sbsign efi-readvar
)

for cmd in "${REQUIRED_COMMANDS[@]}"; do
    if path=$(resolve_cmd "$cmd"); then
        ok "command $cmd -> $path"
    else
        bad "command $cmd is missing"
    fi
done

# ------------------------------------------------------------- boot assets --
check_file() {
    local label=$1 path=$2
    if [[ -s "$path" ]]; then
        ok "asset $label -> $path"
    else
        bad "asset $label missing: $path"
    fi
}

check_file "isolinux.bin" "/usr/lib/ISOLINUX/isolinux.bin"
check_file "ldlinux.c32" "/usr/lib/syslinux/modules/bios/ldlinux.c32"
check_file "grub cdboot.img" "/usr/lib/grub/i386-pc/cdboot.img"

if compgen -G "/usr/lib/grub/x86_64-efi/*.mod" >/dev/null; then
    ok "asset GRUB x86_64-efi modules -> /usr/lib/grub/x86_64-efi/*.mod"
else
    bad "asset GRUB x86_64-efi modules missing under /usr/lib/grub/x86_64-efi"
fi

ovmf_found=0
for ovmf in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/qemu/OVMF.fd; do
    if [[ -s "$ovmf" ]]; then
        ok "asset OVMF firmware -> $ovmf"
        ovmf_found=1
        break
    fi
done
if ((ovmf_found == 0)); then
    bad "asset OVMF firmware missing (looked for OVMF_CODE_4M.fd, OVMF_CODE.fd, /usr/share/qemu/OVMF.fd)"
fi

# ---------------------------------------------------------- pinned packages --
if ! command -v dpkg-query >/dev/null 2>&1; then
    bad "dpkg-query is missing; cannot verify pinned packages"
else
    installed_version() {
        local out
        out=$(dpkg-query -W -f='${Status}|${Version}' "$1" 2>/dev/null || true)
        case "$out" in
            "install ok installed|"*) printf '%s\n' "${out#*|}" ;;
            *) return 1 ;;
        esac
    }

    LOCK_COUNT=0
    while IFS=$'\t' read -r pkg want || [[ -n "${pkg:-}" ]]; do
        [[ -z "$pkg" || "$pkg" == \#* ]] && continue
        LOCK_COUNT=$((LOCK_COUNT + 1))
        have=$(installed_version "$pkg" || true)
        if [[ -z "$have" ]]; then
            bad "package $pkg not installed (locked $want)"
        elif [[ "$have" == "$want" ]]; then
            ok "package $pkg $have"
        elif ((ALLOW_DRIFT)); then
            ok "package $pkg $have (drift from locked $want; allowed)"
        else
            bad "package $pkg version $have != locked $want"
        fi
    done < "$LOCK_FILE"

    if ((LOCK_COUNT == 0)); then
        bad "no package entries parsed from $LOCK_FILE"
    fi
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
    exit 1
fi
exit 0
