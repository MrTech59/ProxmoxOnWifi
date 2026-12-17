#!/bin/bash
# Inject wl.ko + conflict blacklists into an extracted installer squashfs
# tree (pve-installer.squashfs contents). Run from an ignored scratch tree
# after extracting the official ISO with unsquashfs; no ISO payload is
# modified in place here.
#
# The live installer environment is the overlay of pve-installer +
# pve-base squashfs; its module tree lives at <installer>/usr/lib/modules/<kver>/.
# cfg80211/mac80211/brcmfmac/b43 are already present there; only wl.ko, the
# modprobe blacklist and regenerated depmod metadata are missing.
#
# Usage: ./inject-wl-installer.sh <installer-sqfs-dir> <path-to-wl.ko>
set -euo pipefail

SQFS="${1:?usage: $0 <installer-sqfs-dir> <wl.ko>}"
WLKO="${2:?usage: $0 <installer-sqfs-dir> <wl.ko>}"
KVER=7.0.14-30-pve
MODDIR="$SQFS/usr/lib/modules/$KVER"

fail() {
  echo "inject-wl-installer.sh: $*" >&2
  exit 1
}

MODINFO_BIN="${MODINFO_BIN:-}"
if [ -z "$MODINFO_BIN" ]; then
  MODINFO_BIN="$(command -v modinfo || true)"
  [ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
fi
NM_BIN="${NM_BIN:-}"
if [ -z "$NM_BIN" ]; then
  NM_BIN="$(command -v nm || true)"
  [ -n "$NM_BIN" ] || NM_BIN=/usr/bin/nm
fi

[ -d "$MODDIR" ] || fail "module dir not found: $MODDIR"
[ -f "$WLKO" ] || fail "wl.ko not found: $WLKO"
[ -f "$MODDIR/kernel/net/wireless/cfg80211.ko" ] \
  || fail "cfg80211.ko is missing from the installer module tree: $MODDIR/kernel/net/wireless/cfg80211.ko"
[ -x "$MODINFO_BIN" ] || fail "modinfo not found: $MODINFO_BIN"

MODINFO="$("$MODINFO_BIN" "$WLKO")"
printf '%s\n' "$MODINFO" | grep -Eq "^vermagic:[[:space:]]+${KVER}([[:space:]]|$)" \
  || fail "wl.ko vermagic does not match ${KVER}"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
  || fail "wl.ko does not declare cfg80211 dependency"
printf '%s\n' "$MODINFO" | grep -q '^alias:.*pci:v\*d\*sv\*sd\*bc02sc80i\*' \
  || fail "wl.ko lacks expected Broadcom PCI modalias"
if [ -x "$NM_BIN" ] && "$NM_BIN" -u "$WLKO" | grep -qi 'request_firmware'; then
  fail "wl.ko unexpectedly references external firmware loading"
fi

mkdir -p "$MODDIR/updates/dkms" "$SQFS/usr/lib/modprobe.d"
install -m 644 "$WLKO" "$MODDIR/updates/dkms/wl.ko"

# Blacklist in-kernel Broadcom drivers so wl wins for BCM4360 (14e4:43a0).
# bcma.ko itself carries a 14e4:43a0 PCI alias and would otherwise claim
# the device first. brcmfmac/brcmutil/b43/b43legacy/brcmsmac/ssb/b44 are
# kept out of the way as well. /usr/lib/modprobe.d is already used by the
# installer image and is read by kmod in the live overlay.
cat > "$SQFS/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf" <<'EOF'
# Broadcom wl (broadcom-sta) conflicts with in-kernel Broadcom drivers.
# BCM4360 (Macmini7,1) is driven by wl, not bcma/b43/brcmfmac.
blacklist b43
blacklist b43legacy
blacklist b44
blacklist bcma
blacklist brcm80211
blacklist brcmsmac
blacklist brcmfmac
blacklist brcmutil
blacklist ssb
EOF

# Regenerate module metadata. The merged installer root has /lib -> usr/lib
# via pve-base.squashfs; create the symlink locally if absent so depmod -b works.
if [ ! -e "$SQFS/lib" ] && [ ! -L "$SQFS/lib" ]; then
  ln -s usr/lib "$SQFS/lib"
fi
depmod -b "$SQFS" "$KVER"

grep -q '^updates/dkms/wl\.ko:.*kernel/net/wireless/cfg80211\.ko' "$MODDIR/modules.dep" \
  || fail "depmod output does not resolve wl.ko -> cfg80211.ko"
grep -q 'pci:v\*d\*sv\*sd\*bc02sc80i\*.* wl$' "$MODDIR/modules.alias" \
  || fail "modules.alias does not map the Broadcom PCI modalias to wl"

echo "Injected wl.ko into $MODDIR/updates/dkms/"
grep -n '^updates/dkms/wl\.ko:' "$MODDIR/modules.dep" | head -3
