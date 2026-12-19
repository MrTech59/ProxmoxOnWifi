#!/usr/bin/env bash
# Build the Wi-Fi bundle locally from official sources.
#
# Workflows:
#   proxmox  Proxmox VE host bundle (existing pinned Debian 13 workflow).
#            Downloads only from deb.debian.org, security.debian.org and
#            download.proxmox.com; compiles the Broadcom wl driver locally.
#   distro   Normal Linux distro bundle (Tier 1 Debian/Ubuntu). Run this on the
#            target Linux host with its kernel headers/APT sources installed.
#
# Interactive runs without --target/PWE_TARGET prompt for the workflow before
# any validation, download or cache write. Non-interactive runs default to
# proxmox to preserve existing automation.
#
# Legal notice: broadcom-sta and embedded Broadcom firmware are non-free
# (Broadcom Software License Agreement); do not commit or publish built
# artifacts (wl.ko, .deb, zip or ISO).
#
# Usage:
#   bash bundle/build-locally.sh [--target proxmox|distro] [options]
# Options:
#   --target MODE   Workflow: proxmox (default) or distro (Tier 1 Debian/Ubuntu)
#   --work DIR      Proxmox mode scratch/cache root (default: /var/tmp/pwe-local-bundle)
#   --out DIR       Proxmox mode output directory for the zip (default: <repo>/dist)
#   --help          Show this help
# Environment:
#   PWE_TARGET      Default workflow when --target is omitted (proxmox|distro)

set -Eeuo pipefail
umask 022

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
MODE_PROXMOX="$BUNDLE_DIR/lib/mode-proxmox.sh"
MODE_DISTRO="$BUNDLE_DIR/lib/mode-distro.sh"

log() { printf 'build-locally: %s\n' "$*" >&2; }
die() { printf 'build-locally: error: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^$/p' "$0"
}

prompt_target() {
    local choice
    printf '\nProxmox Wi-Fi Edition - build workflow\n' >&2
    printf 'What are you building for?\n' >&2
    printf '  1) Proxmox VE host bundle (existing pinned workflow) [default]\n' >&2
    printf '  2) Normal Linux distro bundle (Tier 1 Debian/Ubuntu; run on target host)\n' >&2
    while :; do
        printf 'Select [1/2] (default 1): ' >&2
        if ! IFS= read -r choice; then
            printf '\n' >&2
            die "no selection made (use --target proxmox|distro)"
        fi
        case "${choice,,}" in
            ''|1|proxmox|p) printf 'proxmox\n'; return 0 ;;
            2|distro|normal|linux|n) printf 'distro\n'; return 0 ;;
            *) printf 'Invalid selection %q; enter 1 or 2.\n' "$choice" >&2 ;;
        esac
    done
}

normalize_target() {
    local raw=$1
    case "${raw,,}" in
        proxmox) printf 'proxmox\n' ;;
        distro) printf 'distro\n' ;;
        *) die "invalid target '$raw' (expected proxmox or distro)" ;;
    esac
}

TARGET_RAW=${PWE_TARGET:-}
REMAINING_ARGS=()
while (($#)); do
    case "$1" in
        --target)
            [[ $# -ge 2 ]] || die "--target needs a value (proxmox|distro)"
            TARGET_RAW=$2
            shift 2
            ;;
        --target=*)
            TARGET_RAW=${1#--target=}
            [[ -n "$TARGET_RAW" ]] || die "--target needs a value (proxmox|distro)"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            REMAINING_ARGS+=("$1")
            shift
            ;;
    esac
done

if [[ -n "$TARGET_RAW" ]]; then
    TARGET=$(normalize_target "$TARGET_RAW")
else
    if [[ -t 0 ]]; then
        TARGET=$(prompt_target)
    else
        log "no --target/PWE_TARGET and stdin is not a terminal; defaulting to proxmox"
        TARGET=proxmox
    fi
fi

case "$TARGET" in
    proxmox)
        [[ -f "$MODE_PROXMOX" ]] || die "Proxmox workflow script missing: $MODE_PROXMOX"
        exec bash "$MODE_PROXMOX" ${REMAINING_ARGS[@]+"${REMAINING_ARGS[@]}"}
        ;;
    distro)
        [[ -f "$MODE_DISTRO" ]] || die "normal-distro workflow script missing: $MODE_DISTRO"
        exec bash "$MODE_DISTRO" ${REMAINING_ARGS[@]+"${REMAINING_ARGS[@]}"}
        ;;
    *)
        die "internal error: resolved unknown target '$TARGET'"
        ;;
esac
