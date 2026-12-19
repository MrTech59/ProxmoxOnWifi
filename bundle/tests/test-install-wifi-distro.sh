#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034
# Tests for bundle/install-wifi-distro.sh using a synthetic bundle, synthetic
# staging root, fake sysfs, and mock uname/iw/modprobe commands. Covers
# preflight, checksum/kernel/distro guards, staging-root configuration via the
# normal-distro adapter, result/log output, no-PSK-in-logs, and error paths.
# No real networking, hardware, dpkg install or root required.

set -u
cd "$(dirname "$0")/.." || exit 1
BUNDLE_SRC=$(pwd)
REPO_ROOT=$(cd .. && pwd)
KVER=6.8.0-151-generic
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
MOCK="$TMP/bin"
mkdir -p "$MOCK"
cat >"$MOCK/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -r) echo "${MOCK_KVER:-6.8.0-151-generic}" ;;
    -m) echo x86_64 ;;
    -n) echo testhost ;;
    *) echo Linux ;;
esac
EOF
cat >"$MOCK/iw" <<'EOF'
#!/bin/sh
if [ "${1:-}" = dev ]; then echo "Interface wlan0"; fi
exit 0
EOF
cat >"$MOCK/modprobe" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$MOCK/depmod" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$MOCK"/*
PATH="$MOCK:$PATH"

make_fixture() {
    local B=$1 R=$2 os_version=${3:-13}
    rm -rf "$B" "$R"
    mkdir -p "$B/payload/debs" "$B/distro-net/bin" "$B/wifi/lib"
    cp "$BUNDLE_SRC/install-wifi-distro.sh" "$B/install.sh"
    chmod 755 "$B/install.sh"
    cp "$REPO_ROOT/distro-net/bin/pwe-distro-net-apply.sh" "$B/distro-net/bin/pwe-distro-net-apply.sh"
    cp "$REPO_ROOT/installer/wifi/lib/pwe-wifi-common.sh" "$B/wifi/lib/pwe-wifi-common.sh"
    cp "$REPO_ROOT/installer/wifi/lib/pwe-wifi-backend.sh" "$B/wifi/lib/pwe-wifi-backend.sh"
    printf 'dummy-wl-ko-content\n' >"$B/payload/wl.ko"
    printf 'dummy-driver-deb\n' >"$B/payload/debs/pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb"
    printf 'pkg\tver\tarch\tfile\tsha\tsize\n' >"$B/payload/packages.tsv"
    local wl_sha wl_size deb_sha deb_size
    wl_sha=$(sha256sum "$B/payload/wl.ko" | awk '{print $1}')
    wl_size=$(stat -c %s "$B/payload/wl.ko")
    deb_sha=$(sha256sum "$B/payload/debs/pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb" | awk '{print $1}')
    deb_size=$(stat -c %s "$B/payload/debs/pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb")
    {
        printf "PWE_DISTRO_ID='debian'\n"
        printf "PWE_DISTRO_VERSION='%s'\n" "$os_version"
        printf "PWE_DISTRO_CODENAME='trixie'\n"
        printf "PWE_DISTRO_PRETTY='Debian GNU/Linux 13 (trixie)'\n"
        printf "PWE_KVER='%s'\n" "$KVER"
        printf "PWE_KARCH='amd64'\n"
        printf "PWE_WL_KO_SHA256='%s'\n" "$wl_sha"
        printf "PWE_WL_KO_SIZE='%s'\n" "$wl_size"
        printf "PWE_DRIVER_DEB='pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb'\n"
        printf "PWE_DRIVER_DEB_SHA256='%s'\n" "$deb_sha"
        printf "PWE_DRIVER_DEB_SIZE='%s'\n" "$deb_size"
    } >"$B/payload/distro.env"
    (
        cd "$B/payload" || exit
        find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort |
            xargs -r sha256sum >"$B/payload/SHA256SUMS"
    )
    (
        cd "$B" || exit
        find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort |
            xargs -r sha256sum >"$B/SHA256SUMS"
    )

    mkdir -p "$R/etc/network" "$R/etc" "$R/var/log" \
        "$R/lib/modules/$KVER/kernel/net/wireless" \
        "$R/lib/modules/$KVER/updates/pwe-wifi" \
        "$R/sys/class/net/wlan0/wireless"
    printf "ID=debian\nVERSION_ID=\"%s\"\nPRETTY_NAME=\"Debian GNU/Linux %s\"\n" "$os_version" "$os_version" >"$R/etc/os-release"
    printf 'source /etc/network/interfaces.d/*\n' >"$R/etc/network/interfaces"
    : >"$R/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
    cp "$B/payload/wl.ko" "$R/lib/modules/$KVER/updates/pwe-wifi/wl.ko"
    printf '02:00:00:00:00:01\n' >"$R/sys/class/net/wlan0/address"
    printf 'up\n' >"$R/sys/class/net/wlan0/operstate"
}

B="$TMP/bundle"
R="$TMP/root"
PSK="$TMP/psk"
printf 'SuperSecretPass\n' >"$PSK"

bash -n "$BUNDLE_SRC/install-wifi-distro.sh" 2>/dev/null && ok "bash -n installer" || bad "bash -n installer"
out=$(bash "$BUNDLE_SRC/install-wifi-distro.sh" --help 2>&1)
rc=$?
check "installer --help exits 0" '[[ "$rc" -eq 0 && "$out" == *"--skip-install"* ]]'

# --- normal staging-root run --------------------------------------------------
make_fixture "$B" "$R"
out=$(PWE_DISTRO_ROOT="$R" bash "$B/install.sh" --skip-install --no-activate \
    --backend networkmanager --ssid 'Home WiFi' --psk-file "$PSK" --iface wlan0 2>&1)
rc=$?
NM="$R/etc/NetworkManager/system-connections/pwe-wifi.nmconnection"
check "staging-root install succeeds" '[[ "$rc" -eq 0 ]]'
check "NetworkManager profile written with mode 600" '[[ -f "$NM" && "$(stat -c %a "$NM")" == 600 ]] && grep -qx "id=pwe-wifi" "$NM" && grep -qx "ssid=Home WiFi" "$NM" && grep -qx "psk=SuperSecretPass" "$NM"'
check "no Proxmox vmbr/guest files created" '[[ ! -e "$R/etc/network/interfaces.d/zz-proxmox-wifi" && ! -d "$R/etc/pve-wifi" && ! -e "$R/etc/network/interfaces.d/pwe-wifi-guests" ]]'
check "installed distro-net + wifi libs under /usr/share/pwe-wifi" '[[ -f "$R/usr/share/pwe-wifi/distro-net/bin/pwe-distro-net-apply.sh" && -f "$R/usr/share/pwe-wifi/wifi/lib/pwe-wifi-common.sh" && -f "$R/usr/share/pwe-wifi/wifi/lib/pwe-wifi-backend.sh" ]]'
check "recovery scripts/units written to staging root" '[[ -x "$R/usr/local/sbin/pwe-wifi-recover" && -x "$R/usr/local/sbin/pwe-wifi-verify" && -f "$R/etc/systemd/system/pwe-wifi-recover.service" && -L "$R/etc/systemd/system/multi-user.target.wants/pwe-wifi-recover.service" ]]'
check "host metadata written" 'grep -qx "PWE_DISTRO_NET_BACKEND=networkmanager" "$R/etc/pwe-wifi/host.env" && grep -qx "PWE_DISTRO_WIFI_IFACE=wlan0" "$R/etc/pwe-wifi/host.env"'
RES="$R/run/pwe-wifi/result.env"
check "result.env written with mode 600 and fields" '[[ -f "$RES" && "$(stat -c %a "$RES")" == 600 ]] && grep -q "^status=configured$" "$RES" && grep -q "^interface=wlan0$" "$RES" && grep -q "^ssid=Home\\\\ WiFi$" "$RES" && grep -q "^backend=networkmanager$" "$RES" && grep -q "^activated=0$" "$RES" && grep -q "^verified=0$" "$RES" && grep -q "^ip=..$" "$RES" && ! grep -q "^ip=ip$" "$RES" && ! grep -q "SuperSecretPass" "$RES"'

check "bundle logs directory has transcript + summary" '[[ -d "$B/logs" && -n "$(find "$B/logs" -maxdepth 1 -name "install-*.log" -type f | head -n1)" && -f "$B/logs/install-result.txt" ]]'
SUMMARY="$B/logs/install-result.txt"
LOGFILE=$(find "$B/logs" -maxdepth 1 -name 'install-*.log' -type f | head -n1)
check "summary records success/interface/ssid/backend and no secret" 'grep -qx "exit_code=0" "$SUMMARY" && grep -qx "interface=wlan0" "$SUMMARY" && grep -qx "ssid=Home WiFi" "$SUMMARY" && grep -qx "backend=networkmanager" "$SUMMARY" && grep -qx "activated=0" "$SUMMARY" && grep -qx "wifi_verified=0" "$SUMMARY" && grep -qx "wifi_ip=" "$SUMMARY" && ! grep -q "SuperSecretPass" "$SUMMARY"'
check "log transcript does not leak passphrase" '[[ -f "$LOGFILE" ]] && ! grep -q "SuperSecretPass" "$LOGFILE" && grep -q "finished .* (exit=0)" "$LOGFILE"'
check "live host log copies written under staging root var/log" '[[ -f "$R/var/log/pwe-wifi-install.log" && -f "$R/var/log/pwe-wifi-install-result.txt" ]]'

# --- preflight failure paths --------------------------------------------------
make_fixture "$B" "$R"
out=$(PWE_DISTRO_ROOT="$R" MOCK_KVER=6.8.0-999-generic bash "$B/install.sh" --skip-install --no-activate \
    --backend networkmanager --ssid 'Home WiFi' --psk-file "$PSK" --iface wlan0 2>&1)
rc=$?
check "kernel mismatch fails clearly" '[[ "$rc" -ne 0 && "$out" == *"running kernel is 6.8.0-999-generic"* && ! -e "$R/etc/NetworkManager/system-connections/pwe-wifi.nmconnection" ]]'
check "failed run summary records nonzero exit" 'grep -qx "exit_code=1" "$B/logs/install-result.txt"'

make_fixture "$B" "$R" 13
printf 'ID=debian\nVERSION_ID="12"\nPRETTY_NAME="Debian GNU/Linux 12"\n' >"$R/etc/os-release"
out=$(PWE_DISTRO_ROOT="$R" bash "$B/install.sh" --skip-install --no-activate \
    --backend networkmanager --ssid 'Home WiFi' --psk-file "$PSK" --iface wlan0 2>&1)
rc=$?
check "distro version mismatch fails clearly" '[[ "$rc" -ne 0 && "$out" == *"distro mismatch"* ]]'

make_fixture "$B" "$R"
printf 'tampered' >>"$B/payload/wl.ko"
# Update only the outer bundle checksums so the payload-level checksum check is reached.
(
    cd "$B" || exit
    find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort |
        xargs -r sha256sum >"$B/SHA256SUMS"
)
out=$(PWE_DISTRO_ROOT="$R" bash "$B/install.sh" --skip-install --no-activate \
    --backend networkmanager --ssid 'Home WiFi' --psk-file "$PSK" --iface wlan0 2>&1)
rc=$?
check "payload checksum mismatch fails" '[[ "$rc" -ne 0 && "$out" == *"payload checksum verification failed"* ]]'

make_fixture "$B" "$R"
out=$(PWE_DISTRO_ROOT="$R" bash "$B/install.sh" --skip-install --no-activate \
    --backend networkmanager --psk-file "$PSK" --iface wlan0 </dev/null 2>&1)
rc=$?
check "missing SSID in non-interactive mode fails" '[[ "$rc" -ne 0 && "$out" == *"--ssid is required"* ]]'

make_fixture "$B" "$R"
out=$(PWE_DISTRO_ROOT="$R" bash "$B/install.sh" --open --psk-file "$PSK" 2>&1)
rc=$?
check "--open with --psk-file rejected" '[[ "$rc" -ne 0 && "$out" == *"cannot be combined"* ]]'

make_fixture "$B" "$R"
rm -f "$R/lib/modules/$KVER/updates/pwe-wifi/wl.ko"
out=$(PWE_DISTRO_ROOT="$R" bash "$B/install.sh" --skip-install --no-activate \
    --backend networkmanager --ssid 'Home WiFi' --psk-file "$PSK" --iface wlan0 2>&1)
rc=$?
check "--skip-install requires installed wl.ko" '[[ "$rc" -ne 0 && "$out" == *"wl.ko is not installed"* ]]'

printf '\npassed: %d  failed: %d\n' "$PASS" "$FAIL"
((FAIL == 0))
