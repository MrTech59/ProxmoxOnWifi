#!/bin/bash
# Inject wl.ko + conflict blacklists into the extracted installer squashfs
# tree (pve-installer.squashfs contents). Run from ~/pve-build after extraction.
#
# The installer environment is an overlay of pve-installer + pve-base
# squashfs; its module tree lives at <installer>/usr/lib/modules/<kver>/.
# cfg80211/mac80211/brcmfmac/b43 are already present there - only wl.ko
# and the modprobe blacklists are missing.
#
# Usage: ./inject-wl-installer.sh <installer-sqfs-dir> <path-to-wl.ko>
set -euo pipefail

SQFS="${1:?usage: $0 <installer-sqfs-dir> <wl.ko>}"
WLKO="${2:?usage: $0 <installer-sqfs-dir> <wl.ko>}"
KVER=7.0.14-30-pve
MODDIR="$SQFS/usr/lib/modules/$KVER"

[ -d "$MODDIR" ] || { echo "module dir not found: $MODDIR" >&2; exit 1; }
[ -f "$WLKO" ] || { echo "wl.ko not found: $WLKO" >&2; exit 1; }

mkdir -p "$MODDIR/updates/dkms"
install -m 644 "$WLKO" "$MODDIR/updates/dkms/wl.ko"

# Blacklist in-kernel Broadcom drivers so wl wins for BCM4360.
# /usr/lib/modprobe.d is already used by the installer image.
cat > "$SQFS/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf" <<'EOF'
# Broadcom wl (broadcom-sta) conflicts with in-kernel Broadcom drivers.
blacklist b43
blacklist b43legacy
blacklist b44
blacklist bcma
blacklist brcm80211
blacklist brcmsmac
blacklist brcmfmac
blacklist ssb
EOF

# Regenerate module metadata. The merged installer root has /lib -> usr/lib
# via pve-base.squashfs; create the symlink locally if absent so depmod -b works.
if [ ! -e "$SQFS/lib" ]; then
  ln -s usr/lib "$SQFS/lib"
fi
depmod -b "$SQFS" "$KVER"

echo "Injected wl.ko into $MODDIR/updates/dkms/"
grep -n 'wl.ko' "$MODDIR/modules.dep" | head -3
