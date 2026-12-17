#!/bin/bash
# Package built wl.ko into a .deb for injection into the ISO package pool.
# Usage: ./package-deb.sh [path-to-wl.ko] [output-dir]
set -euo pipefail

WLKO="${1:-$HOME/wlbuild/src/wl.ko}"
OUTDIR="${2:-$HOME/pkg}"
PKG=pve-broadcom-sta-wl
VER=6.30.223.271-1
KREL=7.0.14-30
KVER=7.0.14-30-pve

[ -f "$WLKO" ] || { echo "wl.ko not found: $WLKO" >&2; exit 1; }

ROOT=$(mktemp -d)/$PKG
mkdir -p "$ROOT/DEBIAN" "$ROOT/lib/modules/$KVER/updates/dkms" \
         "$ROOT/etc/modprobe.d" "$ROOT/etc/modules-load.d" \
         "$ROOT/usr/share/doc/$PKG"

install -m 644 "$WLKO" "$ROOT/lib/modules/$KVER/updates/dkms/wl.ko"

cat > "$ROOT/etc/modprobe.d/$PKG.conf" <<'EOF'
# Broadcom wl (broadcom-sta) conflicts with in-kernel Broadcom drivers.
# BCM4360 (Macmini7,1) is driven by wl, not brcmfmac/b43.
blacklist b43
blacklist b43legacy
blacklist b44
blacklist bcma
blacklist brcm80211
blacklist brcmsmac
blacklist brcmfmac
blacklist ssb
EOF

cat > "$ROOT/etc/modules-load.d/$PKG.conf" <<'EOF'
wl
EOF

cat > "$ROOT/DEBIAN/control" <<EOF
Package: $PKG
Version: $VER
Section: net
Priority: optional
Architecture: amd64
Maintainer: Proxmox WiFi Edition <noreply@example.com>
Depends: proxmox-kernel-$KREL (= $KREL)
Description: Prebuilt Broadcom wl (STA) driver for Proxmox kernel $KVER
 Patched broadcom-sta 6.30.223.271 built out-of-tree against
 proxmox-headers-$KREL-pve. Provides wl.ko for Broadcom BCM4360
 (Macmini7,1) and compatible chips. See drivers/broadcom-wl/ for
 build patches.
EOF

cat > "$ROOT/DEBIAN/postinst" <<'EOF'
#!/bin/sh
depmod -a KVER_PLACEHOLDER 2>/dev/null || depmod -a
exit 0
EOF
sed -i "s/KVER_PLACEHOLDER/$KVER/" "$ROOT/DEBIAN/postinst"

cat > "$ROOT/DEBIAN/postrm" <<'EOF'
#!/bin/sh
depmod -a KVER_PLACEHOLDER 2>/dev/null || depmod -a
exit 0
EOF
sed -i "s/KVER_PLACEHOLDER/$KVER/" "$ROOT/DEBIAN/postrm"
printf '#!/bin/sh\nexit 0\n' > "$ROOT/DEBIAN/prerm"
chmod 755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/prerm" "$ROOT/DEBIAN/postrm"

cat > "$ROOT/usr/share/doc/$PKG/changelog" <<EOF
$PKG $VER
  * Prebuilt wl.ko for proxmox kernel $KVER
  * Source: broadcom-sta-dkms 6.30.223.271-26 (Debian trixie non-free)
  * Kernel >= 6.17 API patches applied (see drivers/broadcom-wl/patches/)
EOF
printf 'Broadcom STA driver is proprietary; source from Debian broadcom-sta-dkms.\nwl.ko binary built locally. Firmware embedded in driver; NVRAM from device.\n' \
  > "$ROOT/usr/share/doc/$PKG/copyright"

mkdir -p "$OUTDIR"
DEB="$OUTDIR/${PKG}_${VER}_amd64.deb"
dpkg-deb --build --root-owner-group "$ROOT" "$DEB"
sha256sum "$DEB"
echo "Built: $DEB"
