#!/usr/bin/env bash
# Apply the minimal live-boot DHCP fix to usr/sbin/unconfigured.sh in an
# extracted pve-installer.squashfs tree.
#
# Stock unconfigured.sh probes every interface with `dhclient -v` before the
# installer GUI starts. Without Ethernet that aborting/stalling probe prevents
# Wi-Fi-only hosts (Macmini7,1) from reaching the installer: ISC dhclient exits
# 1 on non-Ethernet devices (e.g. the mac80211_hwsim monitor interface, device
# type 803) and retries indefinitely on unassociated wireless interfaces.
#
# The patch:
#   - restricts the pre-GUI probe to wired Ethernet links (ARPHRD_ETHER, no
#     /sys/class/net/<dev>/{wireless,phy80211}); requested VLAN links are kept
#   - bounds the probe with `timeout 30`
#   - makes DHCP failure or timeout non-fatal so the GUI always starts
#
# Everything else in the stock live boot flow is untouched. Re-running is
# idempotent; unconfigured.sh with unexpected content fails closed without
# being modified.
#
# Usage:
#   bash iso/inject-live-dhcp.sh <extracted-pve-installer-root>

set -Eeuo pipefail

export PWE_PROG=inject-live-dhcp.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/wifi-payload-common.sh
source "$SCRIPT_DIR/lib/wifi-payload-common.sh"

usage() {
    sed -n '2,/^$/p' "$0"
}

ROOT=''
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        -*) pwe_die "unknown option '$1' (use --help)" ;;
        *)
            [ -z "$ROOT" ] || pwe_die "unexpected argument '$1'"
            ROOT=$1
            shift
            ;;
    esac
done
[ -n "$ROOT" ] || pwe_die "usage: $0 <extracted-pve-installer-root>"

pwe_need patch sha256sum realpath mktemp grep
[ -d "$ROOT" ] || pwe_die "installer root not found: $ROOT"
ROOT=$(realpath -m "$ROOT")
UNCONF="$ROOT/$PWE_UNCONFIGURED_REL"
[ -e "$UNCONF" ] || pwe_die "unconfigured.sh missing: $UNCONF"
[ -f "$UNCONF" ] && [ ! -L "$UNCONF" ] \
    || pwe_die "unconfigured.sh is not a regular file: $UNCONF"
[ -x "$UNCONF" ] || pwe_die "unconfigured.sh is not executable: $UNCONF"
[ -f "$PWE_LIVE_DHCP_PATCH" ] || pwe_die "live DHCP patch missing: $PWE_LIVE_DHCP_PATCH"

verify_patched() { # <file> <label>
    local file=$1 label=$2 count
    [ -s "$file" ] || pwe_die "$label is empty"
    if ! bash -n "$file" 2>/dev/null; then
        pwe_die "$label does not pass bash -n"
    fi
    count=$(grep -cF "$PWE_LIVE_DHCP_MARKER" "$file" || true)
    [ "$count" -eq 1 ] \
        || pwe_die "$label has $count $PWE_LIVE_DHCP_MARKER markers (expected 1)"
    grep -qF 'setup_live_wired_links() {' "$file" \
        || pwe_die "$label lacks setup_live_wired_links()"
    grep -qF 'timeout 30 dhclient -v $live_wired_links || echo' "$file" \
        || pwe_die "$label lacks the bounded wired-only dhclient invocation"
    if grep -qF '    dhclient -v $live_vlan_links' "$file" \
        || grep -qF '    dhclient -v' "$file"; then
        pwe_die "$label still contains the unbounded stock dhclient invocation"
    fi
}

marker_count=$(grep -cF "$PWE_LIVE_DHCP_MARKER" "$UNCONF" || true)
if [ "$marker_count" -gt 0 ]; then
    verify_patched "$UNCONF" "already-patched $PWE_UNCONFIGURED_REL"
    pwe_log "live DHCP fix already present in $PWE_UNCONFIGURED_REL"
    exit 0
fi

actual_sha=$(sha256_file "$UNCONF")
[ "$actual_sha" = "$PWE_UNCONFIGURED_STOCK_SHA" ] \
    || pwe_die "unconfigured.sh differs from pinned stock Proxmox VE 9.3-1 (sha256 $actual_sha, expected $PWE_UNCONFIGURED_STOCK_SHA); refusing to patch"

tmp=$(mktemp "$(dirname "$UNCONF")/.unconfigured.sh.pwe.XXXXXX")
cleanup() { rm -f -- "$tmp" "$tmp.rej" "$tmp.orig"; }
trap cleanup EXIT

if ! patch --batch --no-backup-if-mismatch -o "$tmp" "$UNCONF" <"$PWE_LIVE_DHCP_PATCH" >/dev/null; then
    pwe_die "failed to apply live DHCP patch to $UNCONF"
fi
verify_patched "$tmp" "patched unconfigured.sh"

chmod --reference="$UNCONF" -- "$tmp"
if [ "$(id -u)" -eq 0 ]; then
    chown --reference="$UNCONF" -- "$tmp"
fi
mv -f -- "$tmp" "$UNCONF"
trap - EXIT
rm -f -- "$tmp.rej" "$tmp.orig"

verify_patched "$UNCONF" "$PWE_UNCONFIGURED_REL"
pwe_log "patched $PWE_UNCONFIGURED_REL: pre-GUI DHCP probes wired links only (bounded 30s, non-fatal)"
