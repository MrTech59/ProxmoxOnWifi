#!/usr/bin/env bash
# Standalone mocked tests for installer/wifi. No real network hardware is used.

set -Eeuo pipefail

TEST_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pwe-wifi-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/sys/class/net/wlan0/wireless" "$TMP/sys/class/net/wlan0/device" \
    "$TMP/sys/class/net/eth0/device" "$TMP/state"

cat >"$TMP/sys/class/net/wlan0/address" <<'EOF'
02:00:00:00:00:01
EOF
cat >"$TMP/sys/class/net/wlan0/operstate" <<'EOF'
down
EOF
mkdir -p "$TMP/drivers/wl" "$TMP/sys/class/net/wlan0/device"
ln -s "$TMP/drivers/wl" "$TMP/sys/class/net/wlan0/device/driver"
cat >"$TMP/sys/class/net/eth0/address" <<'EOF'
02:00:00:00:00:02
EOF
cat >"$TMP/sys/class/net/eth0/operstate" <<'EOF'
up
EOF

cat >"$TMP/bin/ip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd=${1:-}
if [[ "$cmd" == link && "${2:-}" == show ]]; then exit 0; fi
if [[ "$cmd" == link && "${2:-}" == set ]]; then exit 0; fi
if [[ "$cmd" == addr && "${2:-}" == flush ]]; then exit 0; fi
if [[ "$cmd" == addr && "${2:-}" == add ]]; then exit 0; fi
if [[ "$cmd" == route && "${2:-}" == replace ]]; then exit 0; fi
if [[ "$cmd" == -4 && "${2:-}" == -o && "${3:-}" == addr ]]; then
    printf '2: wlan0    inet 192.168.1.50/24 brd 192.168.1.255 scope global wlan0\n'
    exit 0
fi
if [[ "$cmd" == -4 && "${2:-}" == route ]]; then
    printf 'default via 192.168.1.1 dev wlan0 proto dhcp metric 100\n'
    exit 0
fi
exit 0
EOF

cat >"$TMP/bin/iw" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == dev && "${2:-}" == wlan0 && "${3:-}" == scan ]]; then
cat <<'SCAN'
BSS 02:11:22:33:44:55(on wlan0)
	freq: 2412
	signal: -42.00 dBm
	SSID: Test Net
	capab: ESS Privacy
	RSN:     * Version: 1
BSS 02:11:22:33:44:56(on wlan0)
	freq: 5180
	signal: -61.00 dBm
	SSID: Guest Wi-Fi
	capab: ESS
SCAN
    exit 0
fi
if [[ "${1:-}" == dev ]]; then
cat <<'DEV'
phy#0
	Interface wlan0
		ifindex 2
		wdev 0x1
		addr 02:00:00:00:00:01
		type managed
DEV
    exit 0
fi
exit 0
EOF

cat >"$TMP/bin/wpa_supplicant" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
pidfile=''
prev=''
for arg in "$@"; do
    if [[ "$prev" == -P ]]; then pidfile=$arg; fi
    prev=$arg
done
sleep 300 &
echo $! >"$pidfile"
exit 0
EOF

cat >"$TMP/bin/wpa_cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd=${@: -1}
case "$cmd" in
    ping) printf 'PONG\n' ;;
    terminate) exit 0 ;;
    scan) printf 'OK\n' ;;
    scan_results)
cat <<'RESULTS'
bb:cc:dd:ee:ff:00 / 2412 / -42 / [WPA2-PSK-CCMP][ESS] / Test Net
bb:cc:dd:ee:ff:01 / 5180 / -61 / [ESS] / Guest Wi-Fi
RESULTS
        ;;
    status)
        if [[ "${FAKE_WPA_STATE:-COMPLETED}" == COMPLETED ]]; then
            printf 'wpa_state=COMPLETED\nbssid=bb:cc:dd:ee:ff:00\n'
        else
            printf 'wpa_state=%s\n' "$FAKE_WPA_STATE"
        fi
        ;;
    *) exit 0 ;;
esac
EOF

cat >"$TMP/bin/dhclient" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
leasefile=''
prev=''
for arg in "$@"; do
    if [[ "$prev" == -lf ]]; then leasefile=$arg; fi
    prev=$arg
done
if [[ -n "$leasefile" ]]; then
cat >"$leasefile" <<'LEASE'
lease {
  interface "wlan0";
  option domain-name-servers 192.168.1.1, 1.1.1.1;
}
LEASE
fi
exit 0
EOF

cat >"$TMP/bin/ping" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$TMP/bin/getent" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$TMP/bin/rfkill" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$TMP/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$TMP/bin/wpa_passphrase" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ssid=$1
IFS= read -r psk
cat <<EOF2
network={
	ssid="$ssid"
	#psk="$psk"
	psk=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
}
EOF2
EOF
chmod +x "$TMP"/bin/*

export PWE_WIFI_STATE_DIR="$TMP/state"
export PWE_WIFI_SYS_CLASS_NET="$TMP/sys/class/net"
export WIFI_IP="$TMP/bin/ip"
export WIFI_IW="$TMP/bin/iw"
export WIFI_IWLIST="$TMP/bin/iwlist-missing"
export WIFI_WPA_SUPPLICANT="$TMP/bin/wpa_supplicant"
export WIFI_WPA_CLI="$TMP/bin/wpa_cli"
export WIFI_WPA_PASSPHRASE="$TMP/bin/wpa_passphrase"
export WIFI_DHCLIENT="$TMP/bin/dhclient"
export WIFI_PING="$TMP/bin/ping"
export WIFI_RF_KILL="$TMP/bin/rfkill"
export WIFI_GETENT="$TMP/bin/getent"
export WIFI_SLEEP="$TMP/bin/sleep"
export WIFI_SCAN_WAIT=0

STAGE="$TEST_ROOT/bin/pwe-wifi-stage.sh"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'not ok - %s\n' "$1" >&2; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# shell syntax checks
for f in "$TEST_ROOT"/bin/*.sh "$TEST_ROOT"/lib/*.sh; do
    bash -n "$f"
done
ok 'bash syntax checks'

# interface detection
out=$("$STAGE" detect --format tsv)
check 'detect finds wlan0' 'grep -q "^wlan0" <<<"$out"'
check 'detect reports wl driver' 'grep -q "wl" <<<"$out"'

# scan
scan_out=$("$STAGE" scan --iface wlan0 --method iw --format tsv)
check 'scan finds Test Net' 'grep -q "Test Net" <<<"$scan_out"'
check 'scan finds Guest Wi-Fi' 'grep -q "Guest Wi-Fi" <<<"$scan_out"'
check 'scan marks WPA2' 'grep -q "Test Net.*WPA2" <<<"$scan_out"'

# DHCP connect
printf 'correct horse battery staple\n' | "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp \
    --timeout 2 --verify-mode lan >/tmp/pwe-connect.out 2>/tmp/pwe-connect.err
check 'DHCP connect succeeds' 'test -f "$PWE_WIFI_STATE_DIR/result.env"'
check 'result has expected IP' 'grep -q "ip=192.168.1.50" "$PWE_WIFI_STATE_DIR/result.env"'
check 'PSK stored mode 600' 'test "$(stat -c %a "$PWE_WIFI_STATE_DIR/psk")" = 600'
check 'supplicant conf contains network' 'grep -q "ssid=\"Test Net\"" "$PWE_WIFI_STATE_DIR/wpa_supplicant-wlan0.conf"'

# export persistent config
"$STAGE" export-config --target-root "$TMP/target" >/tmp/pwe-export.out 2>/tmp/pwe-export.err
check 'export writes interfaces.d file' 'test -f "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export uses auto stanza' 'grep -q "^auto wlan0" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export uses DHCP stanza' 'grep -q "iface wlan0 inet dhcp" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export hashes PSK' 'grep -q "wpa-psk \"0123456789abcdef" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export does not contain plaintext PSK' '! grep -q "correct horse" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export file mode 600' 'test "$(stat -c %a "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi")" = 600'

# static connect
printf 'correct horse battery staple\n' | FAKE_WPA_STATE=COMPLETED "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method static \
    --cidr 192.168.1.20/24 --gateway 192.168.1.1 --dns 192.168.1.1 \
    --timeout 2 --verify-mode lan >/tmp/pwe-static.out 2>/tmp/pwe-static.err
check 'static connect succeeds' 'grep -q "method=static" "$PWE_WIFI_STATE_DIR/result.env"'

# authentication failure
set +e
printf 'wrong password\n' | FAKE_WPA_STATE=SCANNING "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp \
    --timeout 1 --verify-mode lan >/tmp/pwe-fail.out 2>/tmp/pwe-fail.err
rc=$?
set -e
check 'auth failure returns 12' 'test "$rc" -eq 12'
check 'auth failure reports wpa_state' 'grep -qi "wpa_state\|authentication" /tmp/pwe-fail.err'

set +e
printf 'short\n' | "$STAGE" connect --iface wlan0 --ssid 'Test Net' --psk-stdin \
    --method dhcp --timeout 1 >/tmp/pwe-psk.out 2>/tmp/pwe-psk.err
rc=$?
printf 'correct horse battery staple\n' | "$STAGE" connect --iface wlan0 --ssid 'Test Net' --psk-stdin --method static \
    --cidr 192.168.1.0/24 --timeout 1 >/tmp/pwe-cidr.out 2>/tmp/pwe-cidr.err
rc2=$?
set -e
check 'short PSK rejected' 'test "$rc" -eq 2'
check 'network/broadcast CIDR rejected' 'test "$rc2" -eq 2'

"$STAGE" disconnect --iface wlan0 >/dev/null 2>&1 || true

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
