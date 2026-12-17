#!/usr/bin/env bash
#
# Bootstrap the Proxmox Wi-Fi Edition ISO build toolchain.
#
# Installs the pinned packages from build/versions/<target>.tsv for the
# detected Debian/Ubuntu/Linux Mint release:
#   - Debian 13 (trixie)                    -> debian-13.5.tsv
#   - Ubuntu 24.04 (noble) / Linux Mint 22.x -> ubuntu-24.04.tsv
#
# Idempotent: when every locked package is already installed at its pinned
# version, no apt operation is performed. Requires root for real installs.
#
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
VERSIONS_DIR="$SCRIPT_DIR/versions"

DRY_RUN=0
ALLOW_DRIFT=0

usage() {
    cat <<'EOF'
Usage: bootstrap-build-env.sh [--dry-run] [--allow-drift]

Installs the pinned ISO build toolchain for this machine's distribution.

Options:
  -n, --dry-run      Print the apt command without changing the system.
      --allow-drift  Install missing packages by name instead of pinning the
                     locked versions; existing version drift is reported but
                     not corrected. Use only when pinned versions have left
                     the distribution archive.
  -h, --help         Show this help.

Run with root privileges (sudo ./build/bootstrap-build-env.sh).
Verify with ./build/check-build-env.sh.
EOF
}

while (($#)); do
    case "$1" in
        -n|--dry-run) DRY_RUN=1 ;;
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
    printf 'Error: /etc/os-release is not readable; unsupported system.\n' >&2
    exit 2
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

LOCK_NAME=$(detect_lock || true)
if [[ -z "$LOCK_NAME" ]]; then
    printf 'Error: unsupported distribution: ID=%s VERSION_ID=%s VERSION_CODENAME=%s UBUNTU_CODENAME=%s\n' \
        "${ID:-unknown}" "${VERSION_ID:-unknown}" "${VERSION_CODENAME:-unknown}" "${UBUNTU_CODENAME:-unknown}" >&2
    printf 'Supported: Debian 13 (trixie), Ubuntu 24.04 (noble), Linux Mint 22.x (Ubuntu noble base).\n' >&2
    exit 2
fi
LOCK_FILE="$VERSIONS_DIR/$LOCK_NAME"
if [[ ! -r "$LOCK_FILE" ]]; then
    printf 'Error: version lock not readable: %s\n' "$LOCK_FILE" >&2
    exit 2
fi

for cmd in apt-get dpkg-query; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'Error: required command not found: %s\n' "$cmd" >&2
        exit 2
    fi
done

PACKAGES=()
VERSIONS=()
while IFS=$'\t' read -r pkg ver || [[ -n "${pkg:-}" ]]; do
    [[ -z "$pkg" || "$pkg" == \#* ]] && continue
    if [[ -z "${ver:-}" ]]; then
        printf 'Error: malformed lock entry (no version) in %s: %s\n' "$LOCK_FILE" "$pkg" >&2
        exit 2
    fi
    PACKAGES+=("$pkg")
    VERSIONS+=("$ver")
done < "$LOCK_FILE"

if ((${#PACKAGES[@]} == 0)); then
    printf 'Error: no packages found in %s\n' "$LOCK_FILE" >&2
    exit 2
fi

installed_version() {
    local out
    out=$(dpkg-query -W -f='${Status}|${Version}' "$1" 2>/dev/null || true)
    case "$out" in
        "install ok installed|"*) printf '%s\n' "${out#*|}" ;;
        *) return 1 ;;
    esac
}

PENDING_SPECS=()
PENDING_NAMES=()
DRIFT=()
for i in "${!PACKAGES[@]}"; do
    pkg=${PACKAGES[$i]}
    want=${VERSIONS[$i]}
    have=$(installed_version "$pkg" || true)
    if [[ -n "$have" && "$have" == "$want" ]]; then
        continue
    fi
    if ((ALLOW_DRIFT)); then
        if [[ -z "$have" ]]; then
            PENDING_NAMES+=("$pkg")
        else
            DRIFT+=("$pkg installed=$have locked=$want")
        fi
    else
        PENDING_SPECS+=("$pkg=$want")
    fi
done

printf 'Target: %s %s (%s)\n' "${NAME:-unknown}" "${VERSION_ID:-}" "$LOCK_NAME"
printf 'Lock:   %s\n' "$LOCK_FILE"

if ((${#DRIFT[@]} > 0)); then
    printf 'Installed version drift (allowed by --allow-drift):\n'
    printf '  %s\n' "${DRIFT[@]}"
fi

if ((${#PENDING_NAMES[@]} == 0 && ${#PENDING_SPECS[@]} == 0)); then
    printf 'All %d locked packages are already satisfied; nothing to do.\n' "${#PACKAGES[@]}"
    exit 0
fi

if ((DRY_RUN)); then
    printf 'Dry run: would run apt-get update, then apt-get install -y --no-install-recommends \\\n'
    if ((ALLOW_DRIFT)); then
        printf '  %s\n' "${PENDING_NAMES[*]}"
    else
        printf '  %s\n' "${PENDING_SPECS[*]}"
    fi
    exit 0
fi

if ((EUID != 0)); then
    printf 'Error: package installation requires root; re-run with: sudo %s\n' "$0" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update

if ((ALLOW_DRIFT)); then
    if ! apt-get install -y --no-install-recommends --allow-downgrades "${PENDING_NAMES[@]}"; then
        printf 'Error: apt-get install failed for missing packages.\n' >&2
        exit 1
    fi
else
    if ! apt-get install -y --no-install-recommends --allow-downgrades "${PENDING_SPECS[@]}"; then
        printf 'Error: pinned apt-get install failed.\n' >&2
        printf 'If a pinned version has left the archive, refresh %s or re-run with --allow-drift.\n' "$LOCK_FILE" >&2
        exit 1
    fi
fi

FAILED=()
for i in "${!PACKAGES[@]}"; do
    pkg=${PACKAGES[$i]}
    want=${VERSIONS[$i]}
    have=$(installed_version "$pkg" || true)
    if [[ "$have" == "$want" ]]; then
        continue
    fi
    if ((ALLOW_DRIFT)) && [[ -n "$have" ]]; then
        continue
    fi
    FAILED+=("$pkg installed=${have:-missing} locked=$want")
done

if ((${#FAILED[@]} > 0)); then
    printf 'Error: packages do not match the lock after install:\n' >&2
    printf '  %s\n' "${FAILED[@]}" >&2
    exit 1
fi

printf 'Bootstrap complete: %d locked packages verified.\n' "${#PACKAGES[@]}"
printf 'Next: ./build/check-build-env.sh\n'
