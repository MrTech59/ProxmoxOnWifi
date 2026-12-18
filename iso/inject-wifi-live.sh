#!/usr/bin/env bash
# Inject the verified T4 Wi-Fi payload into an extracted
# pve-installer.squashfs tree.
#
# Adds:
#   - usr/lib/modules/<kver>/updates/dkms/wl.ko + modprobe blacklist + depmod
#     metadata (via iso/inject-wl-installer.sh)
#   - wpa_supplicant, wpa_cli, wpa_action, wpa_passphrase, iw, rfkill
#   - libnl-3 / libnl-genl-3 / libnl-route-3 / libpcsclite shared libraries
#   - wireless-regdb files and relative regulatory.db* symlinks
#   - the target-apply hook (/usr/share/proxmox-wifi/bin) + generated env
#   - the minimal Install.pm hook that calls pwe-wifi-payload-apply.sh after
#     package configuration in Proxmox::Install::extract_data()
#   - the live-boot pre-GUI DHCP fix in usr/sbin/unconfigured.sh (wired links
#     only, bounded 30s, non-fatal; Wi-Fi-only hosts reach the installer GUI)
#     via inject-live-dhcp.sh
#   - the T5 Wi-Fi installer stage (WiFi.pm, wifi.htm, pwe-wifi-stage.sh and
#     the conditional proxinstall 'wifi' step) via inject-wifi-installer.sh
#   - the T6 host Wi-Fi persistence payload (host-net apply/recover/firstboot/
#     repair, units and templates) via inject-hostnet-live.sh
#   - the T7 routed/NAT guest networking payload (guest-net bridge/NAT/DHCP
#     provisioning and runtime scripts/templates) via inject-guestnet-live.sh
#
# The initramfs is intentionally not modified: wl is loaded after
# switch_root from this overlay (manifest deployment.initramfs.required=false).
#
# Re-running is idempotent: identical files/symlinks are left untouched, files
# with unexpected content or a failed patch abort without replacing anything.
#
# Usage:
#   bash iso/inject-wifi-live.sh <extracted-pve-installer-root> <payload-dir>
#                                 [--manifest FILE]

set -Eeuo pipefail

export PWE_PROG=inject-wifi-live.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/wifi-payload-common.sh
source "$SCRIPT_DIR/lib/wifi-payload-common.sh"

usage() {
    sed -n '2,/^$/p' "$0"
}

MANIFEST=${MANIFEST:-$PWE_DEFAULT_MANIFEST}
ROOT=''
PAYLOAD=''
while (($#)); do
    case "$1" in
        --manifest) MANIFEST=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        -*) pwe_die "unknown option '$1' (use --help)" ;;
        *)
            if [ -z "$ROOT" ]; then
                ROOT=$1
            elif [ -z "$PAYLOAD" ]; then
                PAYLOAD=$1
            else
                pwe_die "unexpected argument '$1'"
            fi
            shift
            ;;
    esac
done
[ -n "$ROOT" ] && [ -n "$PAYLOAD" ] || pwe_die "usage: $0 <extracted-pve-installer-root> <payload-dir> [--manifest FILE]"

export MANIFEST
manifest_init
pwe_need patch sha256sum
[ -d "$ROOT" ] || pwe_die "installer root not found: $ROOT"
[ -d "$PAYLOAD" ] || pwe_die "payload dir not found: $PAYLOAD"
ROOT=$(realpath -m "$ROOT")
PAYLOAD=$(realpath -m "$PAYLOAD")

KVER=$(manifest_get '.proxmox.kernel.release')
[ -f "$PAYLOAD/.pwe-wifi-payload" ] || pwe_die "not a built Wi-Fi payload directory: $PAYLOAD (run iso/build-wifi-payload.sh)"
payload_manifest_sha=$(cat "$PAYLOAD/.pwe-wifi-payload")
manifest_sha=$(sha256_file "$MANIFEST")
[ "$payload_manifest_sha" = "$manifest_sha" ] \
    || pwe_die "payload was built from a different manifest (payload=$payload_manifest_sha manifest=$manifest_sha); rebuild the payload"

[ -d "$ROOT/usr/lib/modules/$KVER" ] \
    || pwe_die "installer root has no module tree for $KVER: $ROOT/usr/lib/modules/$KVER (wrong Proxmox version?)"
[ -f "$ROOT/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko" ] \
    || pwe_die "installer module tree lacks cfg80211.ko: $ROOT/usr/lib/modules/$KVER"
[ -f "$PAYLOAD/wl.ko" ] || pwe_die "payload missing wl.ko: $PAYLOAD/wl.ko"
[ -f "$PAYLOAD/live-files/$PWE_HOOK_REL" ] || pwe_die "payload missing runtime hook: $PAYLOAD/live-files/$PWE_HOOK_REL"
[ -f "$PAYLOAD/live-files/$PWE_ENV_REL" ] || pwe_die "payload missing generated env: $PAYLOAD/live-files/$PWE_ENV_REL"

# --- 1. Driver module + blacklist + depmod ----------------------------------
pwe_log "injecting wl.ko and module metadata into $ROOT"
bash "$SCRIPT_DIR/inject-wl-installer.sh" "$ROOT" "$PAYLOAD/wl.ko"

# --- 2. Userspace tools, libraries, firmware, hook + env --------------------
copy_live_files() {
    local root=$1 payload=$2 rel src dest mode sha_src sha_dest target
    while IFS= read -r rel; do
        src="$payload/live-files/$rel"
        dest="$root/$rel"
        if [ -L "$src" ]; then
            target=$(readlink "$src")
            if [ -L "$dest" ]; then
                [ "$(readlink "$dest")" = "$target" ] \
                    || pwe_die "conflicting symlink at $dest (existing $(readlink "$dest"), expected $target)"
            elif [ -e "$dest" ]; then
                pwe_die "path $dest exists as a non-symlink; refusing to replace it with symlink -> $target"
            else
                mkdir -p "$(dirname "$dest")"
                ln -s "$target" "$dest"
            fi
        elif [ -f "$src" ]; then
            sha_src=$(sha256_file "$src")
            mode=$(stat -c %a "$src")
            if [ -e "$dest" ] || [ -L "$dest" ]; then
                [ -f "$dest" ] && [ ! -L "$dest" ] \
                    || pwe_die "path $dest exists but is not a regular file"
                sha_dest=$(sha256_file "$dest")
                [ "$sha_dest" = "$sha_src" ] \
                    || pwe_die "conflicting file at $dest (existing sha256 $sha_dest, expected $sha_src)"
            else
                mkdir -p "$(dirname "$dest")"
                install -m "$mode" "$src" "$dest"
            fi
        else
            pwe_die "unexpected file type in payload live-files: $rel"
        fi
    done < <(cd "$payload/live-files" && find . -mindepth 1 \( -type f -o -type l \) -printf '%P\n' | LC_ALL=C sort)
}
copy_live_files "$ROOT" "$PAYLOAD"

# --- 3. Minimal Install.pm hook for the installed-system step ---------------
INSTALL_PM="$ROOT/$PWE_INSTALL_PM_REL"
[ -f "$INSTALL_PM" ] || pwe_die "installer Install.pm missing: $INSTALL_PM"
[ -f "$PWE_INSTALL_PM_PATCH" ] || pwe_die "Install.pm hook patch missing: $PWE_INSTALL_PM_PATCH"
HOOK_MARKER="my \$wifi_payload_hook = '/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh';"
if grep -qF "$HOOK_MARKER" "$INSTALL_PM"; then
    pwe_log "Install.pm payload hook already present"
    [ "$(grep -cF "$HOOK_MARKER" "$INSTALL_PM")" -eq 1 ] \
        || pwe_die "Install.pm contains multiple copies of the payload hook marker"
else
    pwe_log "applying minimal Install.pm payload hook patch"
    patch -p1 -d "$ROOT" --forward --batch --no-backup-if-mismatch <"$PWE_INSTALL_PM_PATCH" \
        || pwe_die "failed to apply Install.pm payload hook patch (installer architecture changed?)"
    grep -qF "$HOOK_MARKER" "$INSTALL_PM" || pwe_die "Install.pm hook patch did not install the expected invocation"
fi

# --- 3b. Live-boot pre-GUI DHCP fix (T9 F5) ---------------------------------
bash "$SCRIPT_DIR/inject-live-dhcp.sh" "$ROOT" \
    || pwe_die "failed to apply the live-boot DHCP fix to usr/sbin/unconfigured.sh"

# --- 4. Wi-Fi configuration stage (T5) --------------------------------------
bash "$SCRIPT_DIR/inject-wifi-installer.sh" "$ROOT" \
    || pwe_die "failed to inject the Wi-Fi installer stage"

# --- 5. Host Wi-Fi persistence payload (T6) ---------------------------------
bash "$SCRIPT_DIR/inject-hostnet-live.sh" "$ROOT" \
    || pwe_die "failed to inject the host Wi-Fi persistence payload"

# --- 6. Routed/NAT guest networking payload (T7) ----------------------------
bash "$SCRIPT_DIR/inject-guestnet-live.sh" "$ROOT" \
    || pwe_die "failed to inject the guest-net routed/NAT payload"

# --- 7. Fail-closed verification of the injected installer tree -------------
bash "$SCRIPT_DIR/verify-wifi-payload.sh" --manifest "$MANIFEST" --payload "$PAYLOAD" --installer-root "$ROOT" \
    || pwe_die "verification of injected installer tree failed"

echo "Injected T4 Wi-Fi payload, live DHCP fix, T5 installer stage, T6 host persistence and T7 guest NAT into $ROOT"
echo "  kernel: $KVER"
echo "  live files: $(wc -l <"$PAYLOAD/payload-files.tsv") payload entries"
echo "  Install.pm hook: installed"
echo "  live boot DHCP: wired links only, bounded 30s, non-fatal (unconfigured.sh)"
echo "  Wi-Fi installer stage: installed (conditional wifi step before ipconf)"
echo "  host Wi-Fi persistence: installed (invoked by the target hook when a Wi-Fi result exists)"
echo "  guest routed/NAT networking: installed (vmbr100, forwarding, nft/iptables NAT, dnsmasq DHCP)"
echo "  initramfs: unchanged (wl loads from pve-installer overlay after switch_root)"
