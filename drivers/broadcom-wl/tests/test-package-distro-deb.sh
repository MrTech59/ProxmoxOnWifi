#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034
# Tests for drivers/broadcom-wl/package-distro-deb.sh with a mock modinfo and
# tiny fixture files; verifies package metadata, contents, modes, and
# fail-closed validation. No compiled driver/hardware required.

set -u
cd "$(dirname "$0")/.." || exit 1
SCRIPT_DIR=$(pwd)
PKG="$SCRIPT_DIR/package-distro-deb.sh"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/out"
printf 'dummy-wl-ko\n' >"$TMP/wl.ko"
printf 'Broadcom license fixture\n' >"$TMP/copyright"

cat >"$TMP/bin/modinfo" <<'EOF'
#!/bin/sh
cat <<'OUT'
filename: wl.ko
license: MIXED/Proprietary
name: wl
depends: cfg80211
vermagic: 6.8.0-151-generic SMP preempt mod_unload modversions
OUT
EOF
chmod 755 "$TMP/bin/modinfo"

bash -n "$PKG" 2>/dev/null && ok "bash -n package-distro-deb.sh" || bad "bash -n package-distro-deb.sh"

out=$(MODINFO_BIN="$TMP/bin/modinfo" bash "$PKG" \
    --wlko "$TMP/wl.ko" --outdir "$TMP/out" --copyright "$TMP/copyright" \
    --kver 6.8.0-151-generic --distro-id ubuntu --distro-version 24.04 2>&1)
rc=$?
DEB=$(printf '%s\n' "$out" | sed -n 's/^DEB=//p')
check "package build succeeds" '[[ "$rc" -eq 0 && -f "$DEB" ]]'
check "package filename/version includes distro" '[[ "$DEB" == *"pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+ubuntu24.04_amd64.deb" ]]'
check "output includes size and sha256" '[[ "$out" == *"SIZE="* && "$out" == *"SHA256="* ]]'

EXT="$TMP/extract"
mkdir -p "$EXT"
dpkg-deb -x "$DEB" "$EXT"
check "module installed under updates/pwe-wifi" '[[ -f "$EXT/lib/modules/6.8.0-151-generic/updates/pwe-wifi/wl.ko" ]]'
check "blacklist file covers conflicting modules" '[[ -f "$EXT/etc/modprobe.d/pwe-wifi-blacklist.conf" ]] && grep -qx "blacklist b43" "$EXT/etc/modprobe.d/pwe-wifi-blacklist.conf" && grep -qx "blacklist brcmfmac" "$EXT/etc/modprobe.d/pwe-wifi-blacklist.conf" && grep -qx "blacklist ssb" "$EXT/etc/modprobe.d/pwe-wifi-blacklist.conf"'
check "modules-load autoloads wl" '[[ "$(cat "$EXT/etc/modules-load.d/pwe-wifi.conf")" == "wl" ]]'
check "copyright/changelog installed 644" '[[ "$(stat -c %a "$EXT/usr/share/doc/pwe-broadcom-sta-wl/copyright")" == 644 && "$(stat -c %a "$EXT/usr/share/doc/pwe-broadcom-sta-wl/changelog")" == 644 ]]'
dpkg-deb -e "$DEB" "$TMP/control"
check "control fields" 'grep -qx "Package: pwe-broadcom-sta-wl" "$TMP/control/control" && grep -qx "Version: 6.30.223.271-30~bpo13+1+pwe1+ubuntu24.04" "$TMP/control/control" && grep -qx "Architecture: amd64" "$TMP/control/control" && grep -qx "Depends: linux-image-6.8.0-151-generic" "$TMP/control/control"'
check "maintainer scripts executable and call depmod" '[[ "$(stat -c %a "$TMP/control/postinst")" == 755 && "$(stat -c %a "$TMP/control/prerm")" == 755 && "$(stat -c %a "$TMP/control/postrm")" == 755 ]] && grep -q "depmod -a 6.8.0-151-generic" "$TMP/control/postinst"'

# Failure paths.
cat >"$TMP/bin/modinfo-bad" <<'EOF'
#!/bin/sh
printf 'name: wl\nlicense: MIXED/Proprietary\ndepends: cfg80211\nvermagic: 6.12.1-wrong SMP preempt mod_unload modversions\n'
EOF
chmod 755 "$TMP/bin/modinfo-bad"
out=$(MODINFO_BIN="$TMP/bin/modinfo-bad" bash "$PKG" \
    --wlko "$TMP/wl.ko" --outdir "$TMP/out" --copyright "$TMP/copyright" \
    --kver 6.8.0-151-generic --distro-id ubuntu --distro-version 24.04 2>&1)
rc=$?
check "wrong vermagic rejected" '[[ "$rc" -ne 0 && "$out" == *"not built for 6.8.0-151-generic"* ]]'

out=$(MODINFO_BIN="$TMP/bin/modinfo" bash "$PKG" \
    --wlko "$TMP/wl.ko" --outdir "$TMP/out" --copyright "$TMP/copyright" \
    --kver 6.8.0-151-generic --distro-id 'BAD ID' --distro-version 24.04 2>&1)
rc=$?
check "unsafe distro id rejected" '[[ "$rc" -ne 0 && "$out" == *"unsafe distro id"* ]]'

out=$(MODINFO_BIN="$TMP/bin/modinfo" bash "$PKG" \
    --wlko "$TMP/missing.ko" --outdir "$TMP/out" --copyright "$TMP/copyright" \
    --kver 6.8.0-151-generic --distro-id ubuntu --distro-version 24.04 2>&1)
rc=$?
check "missing wl.ko rejected" '[[ "$rc" -ne 0 && "$out" == *"--wlko file missing"* ]]'

printf '\npassed: %d  failed: %d\n' "$PASS" "$FAIL"
((FAIL == 0))
