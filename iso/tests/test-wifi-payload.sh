#!/usr/bin/env bash
# Self-contained tests for the T4 Wi-Fi payload hook and fail-closed script
# entry points. Uses stub modinfo/depmod/modprobe binaries and a synthetic
# target root; no kernel module, network access or root privileges required.

set -u
cd "$(dirname "$0")/.." || exit 1
ISO_DIR=$(pwd)
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

KVER=7.0.14-30-pve
BIN="$TMP/bin"
TARGET="$TMP/target"
PAYLOAD="$TMP/payload"
mkdir -p "$BIN" "$PAYLOAD/live-files" "$TARGET/etc/network/interfaces.d" \
    "$TARGET/usr/lib/modules/$KVER/kernel/net/wireless" "$TARGET/etc/modules-load.d" \
    "$TARGET/etc/modprobe.d" "$TARGET/usr/lib/firmware" "$TARGET/usr/sbin" "$TARGET/etc"

ln -s usr/lib "$TARGET/lib"
printf 'fake cfg80211 module\n' >"$TARGET/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
printf '# interfaces baseline\nauto eth0\niface eth0 inet manual\n' >"$TARGET/etc/network/interfaces"
printf 'iface eth0 inet manual\n' >"$TARGET/etc/network/interfaces.d/eth0"
printf 'nameserver 192.0.2.53\n' >"$TARGET/etc/resolv.conf"
sha256sum "$TARGET/etc/network/interfaces" "$TARGET/etc/network/interfaces.d/eth0" \
    "$TARGET/etc/resolv.conf" >"$TMP/net-before.sha"

# Synthetic payload files (contents are arbitrary; hashes are embedded below).
printf 'fake wl module\n' >"$PAYLOAD/wl.ko"
mkdir -p "$PAYLOAD/live-files/usr/sbin" "$PAYLOAD/live-files/usr/bin" \
    "$PAYLOAD/live-files/usr/lib/firmware" "$PAYLOAD/live-files/usr/lib/x86_64-linux-gnu" \
    "$PAYLOAD/live-files/usr/share/proxmox-wifi/share"
printf '#!/bin/sh\nexit 0\n' >"$PAYLOAD/live-files/usr/sbin/wpa_supplicant"
printf '#!/bin/sh\nexit 0\n' >"$PAYLOAD/live-files/usr/sbin/iw"
printf '#!/bin/sh\nexit 0\n' >"$PAYLOAD/live-files/usr/bin/wpa_passphrase"
chmod 755 "$PAYLOAD/live-files/usr/sbin/wpa_supplicant" "$PAYLOAD/live-files/usr/sbin/iw" \
    "$PAYLOAD/live-files/usr/bin/wpa_passphrase"
printf 'regdb-debian' >"$PAYLOAD/live-files/usr/lib/firmware/regulatory.db-debian"
printf 'regdb-p7s-debian' >"$PAYLOAD/live-files/usr/lib/firmware/regulatory.db.p7s-debian"
printf 'libnl3' >"$PAYLOAD/live-files/usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0"
chmod 644 "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db-debian" \
    "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db.p7s-debian" \
    "$PAYLOAD/live-files/usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0"

sha_file() { sha256sum "$1" | awk '{print $1}'; }
size_file() { stat -c %s "$1"; }
WL_SHA=$(sha_file "$PAYLOAD/wl.ko")
WL_SIZE=$(size_file "$PAYLOAD/wl.ko")
REGDB_SHA=$(sha_file "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db-debian")
P7S_SHA=$(sha_file "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db.p7s-debian")
SUP_SHA=$(sha_file "$PAYLOAD/live-files/usr/sbin/wpa_supplicant")
IW_SHA=$(sha_file "$PAYLOAD/live-files/usr/sbin/iw")
WPAP_SHA=$(sha_file "$PAYLOAD/live-files/usr/bin/wpa_passphrase")
LIBNL_SHA=$(sha_file "$PAYLOAD/live-files/usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0")

ENV_FILE="$PAYLOAD/live-files/usr/share/proxmox-wifi/share/pwe-wifi-payload.env"
cat >"$ENV_FILE" <<EOF
PWE_PAYLOAD_SCHEMA=1
PWE_KVER=$KVER
PWE_WL_KO_SHA256=$WL_SHA
PWE_WL_KO_SIZE=$WL_SIZE
PWE_WL_KO_LIVE_PATH=usr/lib/modules/$KVER/updates/dkms/wl.ko
PWE_WL_KO_TARGET_PATH=lib/modules/$KVER/updates/dkms/wl.ko
PWE_LIVE_BLACKLIST_PATH=usr/lib/modprobe.d/pve-broadcom-sta-wl.conf
PWE_TARGET_BLACKLIST_PATH=etc/modprobe.d/pve-broadcom-sta-wl.conf
PWE_TARGET_MODULES_LOAD_PATH=etc/modules-load.d/pve-broadcom-sta-wl.conf
PWE_BLACKLIST_MODULES=( b43 b43legacy b44 bcma brcm80211 brcmsmac brcmfmac brcmutil ssb )
PWE_MODULES_LOAD_LINES=( wl )
PWE_REGDB_COPY_FILES=( usr/lib/firmware/regulatory.db-debian usr/lib/firmware/regulatory.db.p7s-debian )
PWE_REGDB_RUNTIME_LINKS=( lib/firmware/regulatory.db lib/firmware/regulatory.db.p7s )
PWE_REGDB_RUNTIME_LINK_TARGETS=( regulatory.db-debian regulatory.db.p7s-debian )
PWE_REQUIRED_TARGET_FILES=( usr/sbin/wpa_supplicant usr/sbin/iw usr/bin/wpa_passphrase usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0 usr/lib/firmware/regulatory.db-debian usr/lib/firmware/regulatory.db.p7s-debian )
PWE_REQUIRED_TARGET_SYMLINKS=( usr/lib/x86_64-linux-gnu/libnl-3.so.200 )
PWE_OPTIONAL_TARGET_FILES=()
declare -A PWE_SYMLINK_TARGETS=( [usr/lib/x86_64-linux-gnu/libnl-3.so.200]=libnl-3.so.200.26.0 )
declare -A PWE_FILE_SHA256=(
    [usr/sbin/wpa_supplicant]=$SUP_SHA
    [usr/sbin/iw]=$IW_SHA
    [usr/bin/wpa_passphrase]=$WPAP_SHA
    [usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0]=$LIBNL_SHA
    [usr/lib/firmware/regulatory.db-debian]=$REGDB_SHA
    [usr/lib/firmware/regulatory.db.p7s-debian]=$P7S_SHA
)
declare -A PWE_FILE_SIZE=(
    [usr/sbin/wpa_supplicant]=$(size_file "$PAYLOAD/live-files/usr/sbin/wpa_supplicant")
    [usr/sbin/iw]=$(size_file "$PAYLOAD/live-files/usr/sbin/iw")
    [usr/bin/wpa_passphrase]=$(size_file "$PAYLOAD/live-files/usr/bin/wpa_passphrase")
    [usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0]=$(size_file "$PAYLOAD/live-files/usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0")
    [usr/lib/firmware/regulatory.db-debian]=$(size_file "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db-debian")
    [usr/lib/firmware/regulatory.db.p7s-debian]=$(size_file "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db.p7s-debian")
)
PWE_TARGET_PACKAGE_NAMES=( test-wifi-pkg )
PWE_TARGET_PACKAGE_VERSIONS=( 1.0 )
PWE_TARGET_PACKAGE_FILES=( test-wifi-pkg_1.0_amd64.deb )
PWE_INSTALLER_HOOK_PATH=usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh
PWE_PAYLOAD_ENV_PATH=usr/share/proxmox-wifi/share/pwe-wifi-payload.env
EOF
ln -s libnl-3.so.200.26.0 "$PAYLOAD/live-files/usr/lib/x86_64-linux-gnu/libnl-3.so.200"
ln -s regulatory.db-debian "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db"
ln -s regulatory.db.p7s-debian "$PAYLOAD/live-files/usr/lib/firmware/regulatory.db.p7s"

# Stub tools used by the hook inside the live environment.
cat >"$BIN/modinfo" <<EOF
#!/bin/sh
cat <<'MI'
filename:        wl.ko
license:         MIXED/Proprietary
alias:           pci:v*d*sv*sd*bc02sc80i*
depends:         cfg80211
vermagic:        $KVER SMP preempt mod_unload modversions
MI
EOF
cat >"$BIN/depmod" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = "-b" ]; then
    root=$2
    kver=$3
else
    root=$1
    kver=$2
fi
moddir="$root/lib/modules/$kver"
mkdir -p "$moddir"
printf 'updates/dkms/wl.ko: kernel/net/wireless/cfg80211.ko\n' >"$moddir/modules.dep"
printf 'alias pci:v*d*sv*sd*bc02sc80i* wl\n' >"$moddir/modules.alias"
EOF
cat >"$BIN/modprobe" <<EOF
#!/bin/sh
printf 'insmod /lib/modules/$KVER/kernel/net/wireless/cfg80211.ko \n'
printf 'insmod /lib/modules/$KVER/updates/dkms/wl.ko \n'
EOF
cat >"$BIN/dpkg-query" <<'EOF'
#!/bin/sh
printf 'install ok installed|1.0'
EOF
chmod 755 "$BIN/modinfo" "$BIN/depmod" "$BIN/modprobe" "$BIN/dpkg-query"

# ---------- tests: syntax and fail-closed entry points ----------------------
for f in "$ISO_DIR"/build-wifi-payload.sh "$ISO_DIR"/inject-wifi-live.sh \
    "$ISO_DIR"/inject-live-dhcp.sh "$ISO_DIR"/inject-wifi-target-pool.sh \
    "$ISO_DIR"/verify-wifi-payload.sh \
    "$ISO_DIR"/payload/pwe-wifi-payload-apply.sh "$ISO_DIR"/lib/wifi-payload-common.sh; do
    bash -n "$f" 2>/dev/null && ok "bash -n $(basename "$f")" || bad "bash -n $(basename "$f")"
done

"$ISO_DIR/build-wifi-payload.sh" --manifest "$TMP/missing-manifest.json" --work "$TMP/w" >/dev/null 2>&1
rc=$?
check "build-wifi-payload fails on missing manifest" "[[ $rc -ne 0 ]]"
"$ISO_DIR/inject-wifi-live.sh" "$TMP/no-such-installer" "$PAYLOAD" >/dev/null 2>&1
rc=$?
check "inject-wifi-live fails on missing installer tree" "[[ $rc -ne 0 ]]"
"$ISO_DIR/inject-wifi-target-pool.sh" "$TMP/no-such-iso" "$PAYLOAD" >/dev/null 2>&1
rc=$?
check "inject-wifi-target-pool fails on missing ISO tree" "[[ $rc -ne 0 ]]"
"$ISO_DIR/verify-wifi-payload.sh" >/dev/null 2>&1
rc=$?
check "verify-wifi-payload fails when nothing is selected" "[[ $rc -ne 0 ]]"

# ---------- tests: target hook ---------------------------------------------
HOOK="$ISO_DIR/payload/pwe-wifi-payload-apply.sh"
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    >"$TMP/hook1.log" 2>&1
rc=$?
check "hook installs payload into target (exit 0)" "[[ $rc -eq 0 ]]"
check "target wl.ko installed" "[[ -f '$TARGET/lib/modules/$KVER/updates/dkms/wl.ko' ]]"
check "target wl.ko matches payload sha" "[[ \$(sha256sum '$TARGET/lib/modules/$KVER/updates/dkms/wl.ko' | awk '{print \$1}') == '$WL_SHA' ]]"
check "target blacklist has all modules" "grep -qx 'blacklist b43' '$TARGET/etc/modprobe.d/pve-broadcom-sta-wl.conf' && grep -qx 'blacklist bcma' '$TARGET/etc/modprobe.d/pve-broadcom-sta-wl.conf' && grep -qx 'blacklist ssb' '$TARGET/etc/modprobe.d/pve-broadcom-sta-wl.conf'"
check "target blacklist excludes tg3" "! grep -q 'blacklist tg3' '$TARGET/etc/modprobe.d/pve-broadcom-sta-wl.conf'"
check "target modules-load contains wl" "[[ \"\$(cat '$TARGET/etc/modules-load.d/pve-broadcom-sta-wl.conf')\" == wl ]]"
check "target wl symlink created" "[[ -e '$TARGET/usr/lib/x86_64-linux-gnu/libnl-3.so.200' ]]"
check "target regdb runtime symlink created" "[[ -L '$TARGET/lib/firmware/regulatory.db' ]]"
check "target regdb resolves to debian variant" "[[ \$(basename \"\$(readlink -f '$TARGET/lib/firmware/regulatory.db')\") == regulatory.db-debian ]]"
check "target tools installed" "[[ -x '$TARGET/usr/sbin/iw' && -x '$TARGET/usr/sbin/wpa_supplicant' ]]"
check "target modules.dep resolves wl" "grep -q '^updates/dkms/wl.ko:.*kernel/net/wireless/cfg80211.ko' '$TARGET/lib/modules/$KVER/modules.dep'"
check "target modules.alias maps modalias" "grep -qxF 'alias pci:v*d*sv*sd*bc02sc80i* wl' '$TARGET/lib/modules/$KVER/modules.alias'"
check "hook preserves interfaces/interfaces.d/resolv.conf" "sha256sum -c '$TMP/net-before.sha' >/dev/null"

# Idempotent rerun.
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    >"$TMP/hook2.log" 2>&1
rc=$?
check "hook second run exits 0" "[[ $rc -eq 0 ]]"
check "idempotent rerun preserves interface files" "sha256sum -c '$TMP/net-before.sha' >/dev/null"

# Repair missing owned files, never overwrite conflicting content.
rm -f "$TARGET/usr/sbin/iw" "$TARGET/lib/modules/$KVER/updates/dkms/wl.ko" \
    "$TARGET/lib/firmware/regulatory.db"
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    >"$TMP/hook3.log" 2>&1
rc=$?
check "hook repairs missing tool/wl/regdb link" "[[ $rc -eq 0 && -x '$TARGET/usr/sbin/iw' && -f '$TARGET/lib/modules/$KVER/updates/dkms/wl.ko' && -L '$TARGET/lib/firmware/regulatory.db' ]]"

printf 'bogus\n' >"$TARGET/etc/modules-load.d/pve-broadcom-sta-wl.conf"
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    >"$TMP/hook-conflict.log" 2>&1
rc=$?
check "hook fails closed on conflicting autoload rule" "[[ $rc -ne 0 ]]"
check "conflicting file is left untouched" "[[ \"\$(cat '$TARGET/etc/modules-load.d/pve-broadcom-sta-wl.conf')\" == bogus ]]"
printf 'wl\n' >"$TARGET/etc/modules-load.d/pve-broadcom-sta-wl.conf"

mv "$TARGET/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko" "$TMP/cfg80211.bak"
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    >"$TMP/hook-nocfg.log" 2>&1
rc=$?
check "hook fails closed when cfg80211.ko is missing" "[[ $rc -ne 0 ]]"
mv "$TMP/cfg80211.bak" "$TARGET/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"

mv "$PAYLOAD/wl.ko" "$TMP/wl.bak"
rm -f "$TARGET/lib/modules/$KVER/updates/dkms/wl.ko"
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    >"$TMP/hook-nowl.log" 2>&1
rc=$?
check "hook fails closed when driver artifact is absent" "[[ $rc -ne 0 ]]"
mv "$TMP/wl.bak" "$PAYLOAD/wl.ko"

# Package registration check uses dpkg-query against the target dpkg database.
mkdir -p "$TARGET/var/lib/dpkg"
printf 'Package: test-wifi-pkg\nStatus: install ok installed\nVersion: 1.0\n\n' >"$TARGET/var/lib/dpkg/status"
PATH="$BIN:$PATH" "$HOOK" --target-root "$TARGET" --payload-dir "$PAYLOAD" >"$TMP/hook-pkg.log" 2>&1
rc=$?
check "hook passes package registration with exact version" "[[ $rc -eq 0 ]]"

# Verify env syntax.
bash -n "$ENV_FILE" 2>/dev/null && ok "generated-like payload env passes bash -n" || bad "generated-like payload env passes bash -n"

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
