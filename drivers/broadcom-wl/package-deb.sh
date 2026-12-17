#!/bin/bash
# Package a built wl.ko into an installable .deb for Proxmox VE 9.3-1
# (kernel 7.0.14-30-pve). The .deb is a local build artifact: the Broadcom
# driver is proprietary/non-free and must not be committed or redistributed
# without legal review and the accompanying Broadcom license text.
#
# Usage: ./package-deb.sh [wl.ko] [output-dir] [broadcom-copyright-file]
# Defaults:
#   wl.ko        /var/tmp/pwe-wlbuild/src/wl.ko
#   output-dir   /var/tmp/pwe-wlbuild/out
#   copyright    /var/tmp/pwe-wlbuild/sta-x/usr/share/doc/broadcom-sta-dkms/copyright
set -euo pipefail

WORK="${WORK:-/var/tmp/pwe-wlbuild}"
WLKO="${1:-$WORK/src/wl.ko}"
OUTDIR="${2:-$WORK/out}"
COPYRIGHT="${3:-$WORK/sta-x/usr/share/doc/broadcom-sta-dkms/copyright}"

PKG=pve-broadcom-sta-wl
VER="6.30.223.271-30~bpo13+1+pwe1"
KREL="7.0.14-30"
KVER="7.0.14-30-pve"
STA_PKG_VERSION="6.30.223.271-30~bpo13+1"
# ISO modification timestamp 2026-11-25T12:34:37Z; keeps tar mtimes fixed.
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1795610077}"
export SOURCE_DATE_EPOCH

fail() {
  echo "package-deb.sh: $*" >&2
  exit 1
}

MODINFO_BIN="${MODINFO_BIN:-}"
if [ -z "$MODINFO_BIN" ]; then
  MODINFO_BIN="$(command -v modinfo || true)"
  [ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
fi

[ -f "$WLKO" ] || fail "wl.ko not found: $WLKO"
[ -f "$COPYRIGHT" ] || fail "Broadcom copyright/license file not found: $COPYRIGHT (run build-wl.sh or pass it as the third argument)"
[ -x "$MODINFO_BIN" ] || fail "modinfo not found: $MODINFO_BIN"

MODINFO="$("$MODINFO_BIN" "$WLKO")"
printf '%s\n' "$MODINFO" | grep -Eq "^vermagic:[[:space:]]+${KVER}([[:space:]]|$)" \
  || fail "wl.ko was not built for ${KVER}"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
  || fail "wl.ko does not depend on cfg80211"
printf '%s\n' "$MODINFO" | grep -q '^name:.*wl' || fail "wl.ko is not the wl module"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
ROOT="$TMP_ROOT/$PKG"
mkdir -p \
  "$ROOT/DEBIAN" \
  "$ROOT/lib/modules/$KVER/updates/dkms" \
  "$ROOT/etc/modprobe.d" \
  "$ROOT/etc/modules-load.d" \
  "$ROOT/usr/share/doc/$PKG"

install -m 644 "$WLKO" "$ROOT/lib/modules/$KVER/updates/dkms/wl.ko"

cat > "$ROOT/etc/modprobe.d/$PKG.conf" <<'EOF'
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

cat > "$ROOT/etc/modules-load.d/$PKG.conf" <<'EOF'
wl
EOF

install -m 644 "$COPYRIGHT" "$ROOT/usr/share/doc/$PKG/copyright"

cat > "$ROOT/usr/share/doc/$PKG/changelog" <<EOF
$PKG ($VER) unstable; urgency=medium

  * Prebuilt wl.ko for Proxmox kernel $KVER.
  * Source: Debian broadcom-sta-dkms $STA_PKG_VERSION (non-free),
    upstream broadcom-sta 6.30.223.271, Debian patches through Linux 7.1.
  * Build: drivers/broadcom-wl/build-wl.sh (pinned headers/source SHA-256).
  * Blacklists bcma/b43/brcmfmac/ssb/b44; autoloads wl at boot.
  * Broadcom driver and embedded firmware remain proprietary; see copyright.

 -- Proxmox WiFi Edition <noreply@example.com>  Wed, 25 Nov 2026 12:34:37 +0000
EOF

cat > "$ROOT/DEBIAN/control" <<EOF
Package: $PKG
Version: $VER
Section: net
Priority: optional
Architecture: amd64
Maintainer: Proxmox WiFi Edition <noreply@example.com>
Depends: proxmox-kernel-7.0 (= $KREL)
Recommends: wireless-regdb, wpasupplicant, iw, rfkill
Description: Prebuilt Broadcom wl (STA) driver for Proxmox kernel $KVER
 Patched broadcom-sta 6.30.223.271 built out-of-tree against
 proxmox-headers-$KREL-pve. Provides wl.ko for Broadcom BCM4360
 (Macmini7,1) and compatible chips. The driver embeds its firmware.
 See /usr/share/doc/$PKG/copyright for Broadcom license terms.
EOF

cat > "$ROOT/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if command -v depmod >/dev/null 2>&1; then
    depmod -a ${KVER} 2>/dev/null || depmod -a
fi
exit 0
EOF

cat > "$ROOT/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
if command -v depmod >/dev/null 2>&1; then
    depmod -a ${KVER} 2>/dev/null || depmod -a
fi
exit 0
EOF

printf '#!/bin/sh\nexit 0\n' > "$ROOT/DEBIAN/prerm"
chmod 755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/prerm" "$ROOT/DEBIAN/postrm"

# Normalize mtimes so repeated runs produce identical package bytes.
find "$ROOT" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

mkdir -p "$OUTDIR"
DEB="$OUTDIR/${PKG}_${VER}_amd64.deb"
dpkg-deb --build --root-owner-group "$ROOT" "$DEB" >/dev/null

echo "Built: $DEB"
echo "Size: $(stat -c %s "$DEB") bytes"
echo "SHA256: $(sha256sum "$DEB" | awk '{print $1}')"
