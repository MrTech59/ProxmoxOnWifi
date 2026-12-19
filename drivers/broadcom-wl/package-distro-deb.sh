#!/bin/bash
# Package a normal-distro wl.ko into an installable .deb for the target kernel.
# The .deb is a local build artifact: the Broadcom driver is proprietary/non-free
# and must not be committed or redistributed without legal review and the
# accompanying Broadcom license text.
#
# Usage:
#   package-distro-deb.sh --wlko FILE --outdir DIR --copyright FILE \
#       --kver KVER --distro-id ID --distro-version VERSION
#
# Prints DEB=<path>, SIZE=<bytes>, SHA256=<hash>.

set -euo pipefail

WLKO=''
OUTDIR=''
COPYRIGHT=''
KVER=''
DISTRO_ID=''
DISTRO_VERSION=''
PKG=pwe-broadcom-sta-wl
STA_PKG_VERSION='6.30.223.271-30~bpo13+1'
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1795610077}"
export SOURCE_DATE_EPOCH
umask 022

fail() { printf 'package-distro-deb.sh: error: %s\n' "$*" >&2; exit 1; }

while (($#)); do
    case "$1" in
        --wlko) [[ $# -ge 2 ]] || fail "--wlko needs a file"; WLKO=$2; shift 2 ;;
        --outdir) [[ $# -ge 2 ]] || fail "--outdir needs a directory"; OUTDIR=$2; shift 2 ;;
        --copyright) [[ $# -ge 2 ]] || fail "--copyright needs a file"; COPYRIGHT=$2; shift 2 ;;
        --kver) [[ $# -ge 2 ]] || fail "--kver needs a value"; KVER=$2; shift 2 ;;
        --distro-id) [[ $# -ge 2 ]] || fail "--distro-id needs a value"; DISTRO_ID=$2; shift 2 ;;
        --distro-version) [[ $# -ge 2 ]] || fail "--distro-version needs a value"; DISTRO_VERSION=$2; shift 2 ;;
        --help|-h) sed -n '2,/^$/p' "$0"; exit 0 ;;
        *) fail "unknown option '$1'" ;;
    esac
done

[[ -n "$WLKO" && -f "$WLKO" ]] || fail "--wlko file missing: ${WLKO:-<none>}"
[[ -n "$OUTDIR" ]] || fail "--outdir is required"
[[ -n "$COPYRIGHT" && -f "$COPYRIGHT" ]] || fail "--copyright file missing: ${COPYRIGHT:-<none>}"
[[ -n "$KVER" ]] || fail "--kver is required"
[[ -n "$DISTRO_ID" ]] || fail "--distro-id is required"
[[ -n "$DISTRO_VERSION" ]] || fail "--distro-version is required"
[[ "$KVER" =~ ^[A-Za-z0-9._+~-]+$ ]] || fail "unsafe kernel release for package filename: $KVER"
[[ "$DISTRO_ID" =~ ^[a-z0-9]+$ ]] || fail "unsafe distro id: $DISTRO_ID"
[[ "$DISTRO_VERSION" =~ ^[A-Za-z0-9.+~-]+$ ]] || fail "unsafe distro version: $DISTRO_VERSION"

MODINFO_BIN="${MODINFO_BIN:-}"
if [ -z "$MODINFO_BIN" ]; then
    MODINFO_BIN="$(command -v modinfo || true)"
    [ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
fi
[ -x "$MODINFO_BIN" ] || fail "modinfo not found: $MODINFO_BIN"

VERSION="${STA_PKG_VERSION}+pwe1+${DISTRO_ID}${DISTRO_VERSION}"
MODINFO="$("$MODINFO_BIN" "$WLKO")"
printf '%s\n' "$MODINFO" | awk -v k="$KVER" '$1 == "vermagic:" { if ($2 == k) ok = 1 } END { exit(ok ? 0 : 1) }' \
    || fail "wl.ko was not built for ${KVER}"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
    || fail "wl.ko does not depend on cfg80211"
printf '%s\n' "$MODINFO" | grep -q '^name:.*wl' || fail "wl.ko is not the wl module"
printf '%s\n' "$MODINFO" | grep -q '^license:.*MIXED/Proprietary' \
    || fail "wl.ko license tag unexpected"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
ROOT="$TMP_ROOT/$PKG"
mkdir -p \
  "$ROOT/DEBIAN" \
  "$ROOT/lib/modules/$KVER/updates/pwe-wifi" \
  "$ROOT/etc/modprobe.d" \
  "$ROOT/etc/modules-load.d" \
  "$ROOT/usr/share/doc/$PKG"

install -m 644 "$WLKO" "$ROOT/lib/modules/$KVER/updates/pwe-wifi/wl.ko"

cat >"$ROOT/etc/modprobe.d/pwe-wifi-blacklist.conf" <<'EOF'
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
chmod 644 "$ROOT/etc/modprobe.d/pwe-wifi-blacklist.conf"

cat >"$ROOT/etc/modules-load.d/pwe-wifi.conf" <<'EOF'
wl
EOF
chmod 644 "$ROOT/etc/modules-load.d/pwe-wifi.conf"

install -m 644 "$COPYRIGHT" "$ROOT/usr/share/doc/$PKG/copyright"
cat >"$ROOT/usr/share/doc/$PKG/changelog" <<EOF
$PKG ($VERSION) unstable; urgency=medium

  * Locally built wl.ko for Linux kernel $KVER ($DISTRO_ID $DISTRO_VERSION).
  * Source: Debian broadcom-sta-dkms $STA_PKG_VERSION (non-free),
    upstream broadcom-sta 6.30.223.271, Debian patches through Linux 7.1
    plus normal-distro Linux 7.3 strscpy compatibility patch.
  * Blacklists bcma/b43/brcmfmac/ssb/b44; autoloads wl at boot.
  * Broadcom driver and embedded firmware remain proprietary; see copyright.

 -- Proxmox WiFi Edition <noreply@example.com>  Wed, 25 Nov 2026 12:34:37 +0000
EOF
chmod 644 "$ROOT/usr/share/doc/$PKG/changelog"

cat >"$ROOT/DEBIAN/control" <<EOF
Package: $PKG
Version: $VERSION
Section: net
Priority: optional
Architecture: amd64
Maintainer: Proxmox WiFi Edition <noreply@example.com>
Depends: linux-image-$KVER
Recommends: wireless-regdb, wpasupplicant, iw, rfkill, isc-dhcp-client
Description: Broadcom wl (STA) driver for Linux kernel $KVER ($DISTRO_ID $DISTRO_VERSION)
 Patched broadcom-sta 6.30.223.271 built against the target distro's
 official kernel headers for $KVER. Provides wl.ko for Broadcom BCM4360
 (Macmini7,1) and compatible chips. The driver embeds its firmware.
 See /usr/share/doc/$PKG/copyright for Broadcom license terms.
EOF
chmod 644 "$ROOT/DEBIAN/control"

cat >"$ROOT/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if command -v depmod >/dev/null 2>&1; then
    depmod -a ${KVER} 2>/dev/null || depmod -a
fi
exit 0
EOF
cat >"$ROOT/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
if command -v depmod >/dev/null 2>&1; then
    depmod -a ${KVER} 2>/dev/null || depmod -a
fi
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' >"$ROOT/DEBIAN/prerm"
chmod 755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/prerm" "$ROOT/DEBIAN/postrm"

find "$ROOT" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
mkdir -p "$OUTDIR"
DEB="$OUTDIR/${PKG}_${VERSION}_amd64.deb"
dpkg-deb --build --root-owner-group "$ROOT" "$DEB" >/dev/null

printf 'DEB=%s\n' "$DEB"
printf 'SIZE=%s\n' "$(stat -c %s "$DEB")"
printf 'SHA256=%s\n' "$(sha256sum "$DEB" | awk '{print $1}')"
