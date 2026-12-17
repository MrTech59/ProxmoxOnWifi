#!/usr/bin/env bash
# Inject the T7 routed/NAT guest networking payload into an extracted
# pve-installer.squashfs tree.
#
# Adds under the T4/T5/T6 /usr/share/proxmox-wifi tree:
#   usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh
#   usr/share/proxmox-wifi/guest-net/bin/pwe-guestnat-apply.sh
#   usr/share/proxmox-wifi/guest-net/lib/pwe-guestnet-common.sh
#   usr/share/proxmox-wifi/guest-net/templates/
#       interfaces-guests.tpl, pve-wifi-guestnat.nft.tpl,
#       proxmox-wifi-guestnat.service, proxmox-wifi-guestdhcp.service,
#       dnsmasq-pve-wifi-guests.conf.tpl, sysctl-guest-nat.conf
#   usr/share/proxmox-wifi/guest-net/README.md
#
# The T4 target hook (usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh)
# invokes guest-net/bin/pwe-guest-net-apply.sh --target-root <target> --dhcp
# after host-net apply when a successful Wi-Fi result exists in
# /run/proxmox-wifi. Re-running with identical inputs is idempotent;
# conflicting files, a missing T4 hook, or a payload hook that predates the
# T7 guest-net invocation abort without modifying the tree.
#
# Usage:
#   bash iso/inject-guestnet-live.sh <extracted-pve-installer-root>

set -Eeuo pipefail

export PWE_PROG=inject-guestnet-live.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
GUESTNET_SRC="$REPO_ROOT/guest-net"
PAYLOAD_APPLY_REL="usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
HOSTNET_MARKER='host-net/bin/pwe-host-net-apply.sh'
GUESTNET_MARKER='guest-net/bin/pwe-guest-net-apply.sh'

usage() {
    sed -n '2,/^$/p' "$0"
}

die() {
    echo "${PWE_PROG}: $*" >&2
    exit 1
}

log() {
    echo "${PWE_PROG}: $*"
}

pwe_need() {
    command -v "$1" >/dev/null 2>&1 || [ -x "$1" ] || die "required tool not found: $1"
}

sha256_file() {
    sha256sum "$1" | awk '{print $1}'
}

ROOT=''
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        -*) die "unknown option '$1' (use --help)" ;;
        *)
            [ -z "$ROOT" ] || die "unexpected argument '$1'"
            ROOT=$1
            shift
            ;;
    esac
done
[ -n "$ROOT" ] || die "usage: $0 <extracted-pve-installer-root>"

pwe_need sha256sum bash
[ -d "$ROOT" ] || die "installer root not found: $ROOT"
ROOT=$(realpath -m "$ROOT")
[ -d "$ROOT/usr/share/proxmox-wifi" ] \
    || die "installer tree lacks /usr/share/proxmox-wifi (run iso/inject-wifi-live.sh first)"
[ -f "$ROOT/$PAYLOAD_APPLY_REL" ] \
    || die "T4 target hook missing: $ROOT/$PAYLOAD_APPLY_REL (run iso/inject-wifi-live.sh first)"
[ -x "$ROOT/$PAYLOAD_APPLY_REL" ] \
    || die "T4 target hook is not executable: $ROOT/$PAYLOAD_APPLY_REL"
grep -qF "$HOSTNET_MARKER" "$ROOT/$PAYLOAD_APPLY_REL" \
    || die "target hook $PAYLOAD_APPLY_REL lacks the T6 host-net invocation; rebuild the payload with the current iso/payload/pwe-wifi-payload-apply.sh and re-inject"
grep -qF "$GUESTNET_MARKER" "$ROOT/$PAYLOAD_APPLY_REL" \
    || die "target hook $PAYLOAD_APPLY_REL lacks the T7 guest-net invocation; rebuild the payload with the current iso/payload/pwe-wifi-payload-apply.sh and re-inject"

FILES=()
add_file() {
    local mode=$1 src=$2 rel=$3
    [ -f "$src" ] || die "source file missing: $src"
    FILES+=("$mode"$'\t'"$src"$'\t'"$rel")
}

DST_REL="usr/share/proxmox-wifi/guest-net"
add_file 0755 "$GUESTNET_SRC/bin/pwe-guest-net-apply.sh" "$DST_REL/bin/pwe-guest-net-apply.sh"
add_file 0755 "$GUESTNET_SRC/bin/pwe-guestnat-apply.sh" "$DST_REL/bin/pwe-guestnat-apply.sh"
add_file 0644 "$GUESTNET_SRC/lib/pwe-guestnet-common.sh" "$DST_REL/lib/pwe-guestnet-common.sh"
add_file 0644 "$GUESTNET_SRC/templates/interfaces-guests.tpl" "$DST_REL/templates/interfaces-guests.tpl"
add_file 0644 "$GUESTNET_SRC/templates/pve-wifi-guestnat.nft.tpl" "$DST_REL/templates/pve-wifi-guestnat.nft.tpl"
add_file 0644 "$GUESTNET_SRC/templates/proxmox-wifi-guestnat.service" "$DST_REL/templates/proxmox-wifi-guestnat.service"
add_file 0644 "$GUESTNET_SRC/templates/proxmox-wifi-guestdhcp.service" "$DST_REL/templates/proxmox-wifi-guestdhcp.service"
add_file 0644 "$GUESTNET_SRC/templates/dnsmasq-pve-wifi-guests.conf.tpl" "$DST_REL/templates/dnsmasq-pve-wifi-guests.conf.tpl"
add_file 0644 "$GUESTNET_SRC/templates/sysctl-guest-nat.conf" "$DST_REL/templates/sysctl-guest-nat.conf"
add_file 0644 "$GUESTNET_SRC/README.md" "$DST_REL/README.md"

# --- preflight: never modify a tree that would fail midway ------------------
for spec in "${FILES[@]}"; do
    IFS=$'\t' read -r mode src rel <<<"$spec"
    dest="$ROOT/$rel"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        [ -f "$dest" ] && [ ! -L "$dest" ] || die "destination exists but is not a regular file: $dest"
        [ "$(sha256_file "$src")" = "$(sha256_file "$dest")" ] \
            || die "conflicting file at $dest (refusing to overwrite; rebuild from a clean extract)"
    fi
done

# --- apply -------------------------------------------------------------------
for spec in "${FILES[@]}"; do
    IFS=$'\t' read -r mode src rel <<<"$spec"
    dest="$ROOT/$rel"
    if [ -e "$dest" ]; then
        chmod "$mode" "$dest"
    else
        mkdir -p "$(dirname "$dest")"
        install -m "$mode" "$src" "$dest"
    fi
done

# --- verification ---------------------------------------------------------------
for spec in "${FILES[@]}"; do
    IFS=$'\t' read -r mode src rel <<<"$spec"
    dest="$ROOT/$rel"
    [ -f "$dest" ] && [ ! -L "$dest" ] || die "verification failed: missing file $dest"
    [ "$(sha256_file "$src")" = "$(sha256_file "$dest")" ] \
        || die "verification failed: content mismatch at $dest"
    actual_mode=$(stat -c %a "$dest")
    [ "$actual_mode" = "$((10#$mode))" ] || die "verification failed: mode $actual_mode at $dest (expected $mode)"
done
for script in "$ROOT/$DST_REL"/bin/*.sh "$ROOT/$DST_REL"/lib/pwe-guestnet-common.sh; do
    bash -n "$script" || die "verification failed: shell syntax error in $script"
done
grep -qF "$HOSTNET_MARKER" "$ROOT/$PAYLOAD_APPLY_REL" \
    || die "verification failed: target hook lost the host-net invocation"
grep -qF "$GUESTNET_MARKER" "$ROOT/$PAYLOAD_APPLY_REL" \
    || die "verification failed: target hook lost the guest-net invocation"

echo "Injected guest-net routed/NAT payload into $ROOT"
echo "  provisioning/runtime: /$DST_REL/{bin,lib,templates}"
echo "  runtime target path:  /usr/local/lib/proxmox-wifi (created during extract_data hook)"
echo "  invoked by:           /$PAYLOAD_APPLY_REL when /run/proxmox-wifi/result.env exists"
