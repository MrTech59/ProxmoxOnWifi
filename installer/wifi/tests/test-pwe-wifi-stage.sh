#!/usr/bin/env bash
# Standalone mocked tests for installer/wifi backend, persistence export and
# interactive fallback flow. No real network hardware is used.
# shellcheck disable=SC2034 # captured outputs are asserted through eval checks

set -Eeuo pipefail

TEST_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pwe-wifi-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/sys/class/net/wlan0/wireless" "$TMP/sys/class/net/wlan0/device" \
    "$TMP/sys/class/net/eth0/device" "$TMP/state" "$TMP/sys-empty" "$TMP/drivers/wl"

cat >"$TMP/sys/class/net/wlan0/address" <<'EOF'
02:00:00:00:00:01
EOF
cat >"$TMP/sys/class/net/wlan0/operstate" <<'EOF'
down
EOF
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
    if [[ "${FAKE_NO_IP:-0}" == 1 ]]; then exit 0; fi
    printf '2: wlan0    inet 192.168.1.50/24 brd 192.168.1.255 scope global wlan0\n'
    exit 0
fi
if [[ "$cmd" == -4 && "${2:-}" == route ]]; then
    dev=${@: -1}
    printf 'default via 192.168.1.1 dev %s proto dhcp metric 100\n' "$dev"
    exit 0
fi
exit 0
EOF

cat >"$TMP/bin/iw" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == dev && "${3:-}" == scan ]]; then
    if [[ "${FAKE_SCAN_FAIL:-0}" == 1 ]]; then
        printf 'command failed: Device or resource busy (-16)\n' >&2
        exit 1
    fi
    if [[ "${FAKE_SCAN_MODE:-normal}" == empty ]]; then
        exit 0
    fi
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
if [[ -n "$pidfile" ]]; then printf '%s\n' "$$" >"$pidfile"; fi
exit 0
EOF

cat >"$TMP/bin/wpa_cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ctrl=''
iface=''
prev=''
for arg in "$@"; do
    if [[ "$prev" == -p ]]; then ctrl=$arg; fi
    if [[ "$prev" == -i ]]; then iface=$arg; fi
    prev=$arg
done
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
        state=${FAKE_WPA_STATE:-COMPLETED}
        if [[ -n "${FAKE_WPA_BAD_PASSWORD:-}" && -n "$ctrl" && -n "$iface" ]]; then
            conf="$(dirname "$ctrl")/wpa_supplicant-$iface.conf"
            if grep -qF "psk=\"$FAKE_WPA_BAD_PASSWORD\"" "$conf" 2>/dev/null; then
                state=SCANNING
            fi
        fi
        if [[ -n "${FAKE_WPA_STATE_FILE:-}" && -r "$FAKE_WPA_STATE_FILE" ]]; then
            state=$(cat "$FAKE_WPA_STATE_FILE")
        fi
        printf 'wpa_state=%s\n' "$state"
        ;;
    *) exit 0 ;;
esac
EOF

cat >"$TMP/bin/dhclient" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
leasefile='' pidfile='' conffile=''
release=0
prev=''
for arg in "$@"; do
    if [[ "$prev" == -lf ]]; then leasefile=$arg; fi
    if [[ "$prev" == -pf ]]; then pidfile=$arg; fi
    if [[ "$prev" == -cf ]]; then conffile=$arg; fi
    prev=$arg
done
skip_next=0
for arg in "$@"; do
    if ((skip_next)); then skip_next=0; continue; fi
    case "$arg" in
        -pf|-lf|-cf|-sf|-df|-e|-s|-p) skip_next=1 ;;
        -1|-4|-6|-v|-d|-n|-w|-q) ;;
        -r|-x|-i) release=1 ;;
        -*) printf 'Unknown command: %s\n' "$arg" >&2; exit 1 ;;
    esac
done
if [[ -n "${FAKE_DHCLIENT_LOG:-}" ]]; then printf '%s\n' "$*" >>"$FAKE_DHCLIENT_LOG"; fi
if ((release)); then exit 0; fi
if [[ -z "$conffile" || ! -r "$conffile" ]]; then
    printf 'no readable -cf configuration supplied\n' >&2
    exit 1
fi
# Emulate ISC dhclient config parsing for the generated timeout statement.
if ! grep -Eq '^timeout [0-9]+;$' "$conffile"; then
    printf '%s line 1: semicolon expected.\n' "$conffile" >&2
    exit 1
fi
if [[ -n "$leasefile" ]]; then
cat >"$leasefile" <<'LEASE'
lease {
  interface "wlan0";
  option domain-name-servers 192.168.1.1, 1.1.1.1;
}
LEASE
fi
if [[ -n "$pidfile" ]]; then printf '%s\n' "$$" >"$pidfile"; fi
if [[ "${FAKE_DHCP_FAIL:-0}" == 1 ]]; then exit 1; fi
exit 0
EOF

cat >"$TMP/bin/ping" <<'EOF'
#!/usr/bin/env bash
exit "${FAKE_PING_RC:-0}"
EOF
cat >"$TMP/bin/getent" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$TMP/bin/rfkill" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == list ]]; then
    if [[ "${FAKE_RFKILL_BLOCKED:-0}" == 1 ]]; then
        printf '0: phy0: Wireless LAN\n\tSoft blocked: yes\n\tHard blocked: no\n'
    else
        printf '0: phy0: Wireless LAN\n\tSoft blocked: no\n\tHard blocked: no\n'
    fi
fi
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
IFS= read -r psk || true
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
export FAKE_DHCLIENT_LOG="$TMP/dhclient-args.log"

STAGE="$TEST_ROOT/bin/pwe-wifi-stage.sh"
PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'not ok - %s\n' "$1" >&2; }
skip() { SKIP=$((SKIP + 1)); printf 'skip - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

reset_state() { rm -rf "$PWE_WIFI_STATE_DIR"; }

# shell syntax checks
for f in "$TEST_ROOT"/bin/*.sh "$TEST_ROOT"/lib/*.sh; do
    bash -n "$f"
done
ok 'bash syntax checks'

# F1 regression: the live initrd mounts devtmpfs over /dev, so /dev/fd is
# absent and bash process substitution (`< <(...)`) fails there.
ps_hits=$(grep -nE '<\(|>\(' "$TEST_ROOT/bin/pwe-wifi-stage.sh" "$TEST_ROOT"/lib/*.sh || true)
check 'live stage scripts contain no bash process substitution' '[[ -z "$ps_hits" ]]'

cat >"$TMP/run-without-dev-fd.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
STAGE=$1
if ! mount -t tmpfs tmpfs /dev 2>/dev/null; then
    printf 'cannot mount tmpfs over /dev in namespace\n' >&2
    exit 125
fi
: >/dev/null
chmod 666 /dev/null
if [[ -e /dev/fd ]]; then
    printf 'dev-fd-present\n' >&2
    exit 90
fi
printf 'dev-fd-absent\n' >&2
exec "$STAGE" detect --format tsv
EOF
chmod +x "$TMP/run-without-dev-fd.sh"

fd_out=''
fd_rc=125
if command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
    set +e
    fd_out=$(unshare -rm bash "$TMP/run-without-dev-fd.sh" "$STAGE" 2>&1)
    fd_rc=$?
    set -e
elif [[ "$(id -u)" -eq 0 ]] && unshare -m true 2>/dev/null; then
    set +e
    fd_out=$(unshare -m bash "$TMP/run-without-dev-fd.sh" "$STAGE" 2>&1)
    fd_rc=$?
    set -e
fi
if [[ $fd_rc -eq 125 ]]; then
    skip 'detect with /dev/fd absent (mount namespace unavailable)'
else
    check 'detect observes /dev/fd absent (live initrd layout)' '[[ "$fd_out" == *"dev-fd-absent"* ]]'
    check 'detect succeeds without /dev/fd' 'test "$fd_rc" -eq 0'
    check 'detect lists wlan0 without /dev/fd' 'grep -q "^wlan0" <<<"$fd_out"'
    check 'detect reports wl driver without /dev/fd' 'grep -q "wl" <<<"$fd_out"'
fi

# interface detection
out=$("$STAGE" detect --format tsv)
check 'detect finds wlan0' 'grep -q "^wlan0" <<<"$out"'
check 'detect reports wl driver' 'grep -q "wl" <<<"$out"'

set +e
empty_detect=$(PWE_WIFI_SYS_CLASS_NET="$TMP/sys-empty" "$STAGE" detect --format tsv)
rc_empty_detect=$?
empty_table=$(PWE_WIFI_SYS_CLASS_NET="$TMP/sys-empty" "$STAGE" detect 2>&1)
rc_empty_table=$?
set -e
check 'detect with no adapters returns empty tsv' '[[ -z "$empty_detect" && $rc_empty_detect -eq 0 ]]'
check 'detect table with no adapters reports none' '[[ $rc_empty_table -ne 0 && "$empty_table" == *"No wireless interfaces detected."* ]]'

# scan
reset_state
scan_out=$("$STAGE" scan --iface wlan0 --method iw --format tsv)
check 'scan finds Test Net' 'grep -q "Test Net" <<<"$scan_out"'
check 'scan finds Guest Wi-Fi' 'grep -q "Guest Wi-Fi" <<<"$scan_out"'
check 'scan marks WPA2' 'grep -q "Test Net.*WPA2" <<<"$scan_out"'

set +e
empty_scan=$(FAKE_SCAN_MODE=empty "$STAGE" scan --iface wlan0 --method iw --format tsv)
rc_empty_scan=$?
empty_table=$(FAKE_SCAN_MODE=empty "$STAGE" scan --iface wlan0 --method iw 2>&1)
rc_empty_table=$?
set -e
check 'empty scan returns empty tsv exit 0' '[[ -z "$empty_scan" && $rc_empty_scan -eq 0 ]]'
check 'empty scan table reports no networks' '[[ $rc_empty_table -ne 0 && "$empty_table" == *"No wireless networks found."* ]]'

set +e
scan_fail=$(FAKE_SCAN_FAIL=1 FAKE_RFKILL_BLOCKED=1 "$STAGE" scan --iface wlan0 --method iw --format tsv 2>&1)
rc_scan_fail=$?
set -e
check 'scan failure exits non-zero' '[[ $rc_scan_fail -ne 0 ]]'
check 'scan failure reports rfkill block' '[[ "$scan_fail" == *"rfkill"* ]]'

# DHCP connect + handoff state
reset_state
: >"$TMP/dhclient-args.log"
printf 'correct horse battery staple\n' | "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp \
    --timeout 2 --verify-mode lan >"$TMP/connect.out" 2>"$TMP/connect.err"
check 'DHCP connect succeeds' 'test -f "$PWE_WIFI_STATE_DIR/result.env"'
check 'DHCP invokes dhclient with generated config' 'grep -q -- "-cf $PWE_WIFI_STATE_DIR/dhclient-wlan0.conf" "$TMP/dhclient-args.log"'
check 'DHCP does not pass invalid -timeout flag to dhclient' '! grep -q -- "-timeout" "$TMP/dhclient-args.log"'
check 'generated dhclient config records timeout' 'grep -qx "timeout 2;" "$PWE_WIFI_STATE_DIR/dhclient-wlan0.conf"'
check 'generated dhclient config mode 600' 'test "$(stat -c %a "$PWE_WIFI_STATE_DIR/dhclient-wlan0.conf")" = 600'
check 'result has expected IP' 'grep -q "ip=192.168.1.50" "$PWE_WIFI_STATE_DIR/result.env"'
check 'result has expected prefix' 'grep -q "prefix=24" "$PWE_WIFI_STATE_DIR/result.env"'
check 'result has DHCP gateway' 'grep -q "gateway=192.168.1.1" "$PWE_WIFI_STATE_DIR/result.env"'
check 'result does not contain passphrase' '! grep -q "correct horse" "$PWE_WIFI_STATE_DIR/result.env"'
check 'PSK stored mode 600' 'test "$(stat -c %a "$PWE_WIFI_STATE_DIR/psk")" = 600'
check 'supplicant conf contains network' 'grep -q "ssid=\"Test Net\"" "$PWE_WIFI_STATE_DIR/wpa_supplicant-wlan0.conf"'
check 'supplicant conf enables hidden SSID scan' 'grep -q "scan_ssid=1" "$PWE_WIFI_STATE_DIR/wpa_supplicant-wlan0.conf"'
check 'supplicant conf uses WPA2-PSK RSN' 'grep -q "key_mgmt=WPA-PSK" "$PWE_WIFI_STATE_DIR/wpa_supplicant-wlan0.conf" && grep -q "proto=RSN" "$PWE_WIFI_STATE_DIR/wpa_supplicant-wlan0.conf"'
status_tsv=$("$STAGE" status --format tsv)
check 'status tsv reports connected' 'grep -q "^status.connected$" <<<"$status_tsv"'
check 'status tsv reports SSID' 'grep -q "^ssid.Test Net$" <<<"$status_tsv"'
status_kv=$("$STAGE" status)
check 'status key/value reports interface' 'grep -q "^interface=wlan0$" <<<"$status_kv"'

# export persistent config (DHCP)
"$STAGE" export-config --target-root "$TMP/target" >"$TMP/export.out" 2>"$TMP/export.err"
check 'export writes interfaces.d file' 'test -f "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export uses auto stanza' 'grep -q "^auto wlan0" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export uses DHCP stanza' 'grep -q "iface wlan0 inet dhcp" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export hashes PSK' 'grep -q "wpa-psk \"0123456789abcdef" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export does not contain plaintext PSK' '! grep -q "correct horse" "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi"'
check 'export file mode 600' 'test "$(stat -c %a "$TMP/target/etc/network/interfaces.d/zz-proxmox-wifi")" = 600'

# static connect + export
reset_state
printf 'correct horse battery staple\n' | "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method static \
    --cidr 192.168.1.20/24 --gateway 192.168.1.1 --dns '192.168.1.1,1.1.1.1' \
    --timeout 2 --verify-mode lan >"$TMP/static.out" 2>"$TMP/static.err"
check 'static connect succeeds' 'grep -q "method=static" "$PWE_WIFI_STATE_DIR/result.env"'
check 'static result has configured IP' 'grep -q "ip=192.168.1.20" "$PWE_WIFI_STATE_DIR/result.env"'
"$STAGE" export-config --target-root "$TMP/target-static" >/dev/null 2>&1
STATIC_CFG="$TMP/target-static/etc/network/interfaces.d/zz-proxmox-wifi"
check 'static export has address' 'grep -q "address 192.168.1.20/24" "$STATIC_CFG"'
check 'static export has gateway' 'grep -q "gateway 192.168.1.1" "$STATIC_CFG"'
check 'static export has DNS servers' 'grep -q "dns-nameservers 192.168.1.1 1.1.1.1" "$STATIC_CFG"'
check 'static export hashes PSK' 'grep -q "wpa-psk \"0123456789abcdef" "$STATIC_CFG"'
check 'static export file mode 600' 'test "$(stat -c %a "$STATIC_CFG")" = 600'
print_cfg=$("$STAGE" export-config --print)
check 'export --print emits config' 'grep -q "iface wlan0 inet static" <<<"$print_cfg"'

# authentication failure, stale state cleanup, retry
reset_state
printf 'correct horse battery staple\n' | "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp --timeout 1 >/dev/null 2>&1
check 'pre-failure connection wrote result' 'test -f "$PWE_WIFI_STATE_DIR/result.env"'
set +e
printf 'wrong password\n' | FAKE_WPA_STATE=SCANNING "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp \
    --timeout 1 --verify-mode lan >"$TMP/fail.out" 2>"$TMP/fail.err"
rc=$?
set -e
check 'auth failure returns 12' 'test "$rc" -eq 12'
check 'auth failure reports wpa_state and passphrase hint' 'grep -qi "authentication/association\|wpa_state" "$TMP/fail.err" && grep -qi "passphrase" "$TMP/fail.err"'
check 'failed attempt clears stale result.env' '! test -e "$PWE_WIFI_STATE_DIR/result.env"'
check 'failed attempt clears stored passphrase' '! test -e "$PWE_WIFI_STATE_DIR/psk"'
set +e
"$STAGE" status >/dev/null 2>&1
rc_status_after_fail=$?
set -e
check 'status fails after failed attempt' 'test "$rc_status_after_fail" -ne 0'

STATE_FILE="$TMP/wpa-state"
printf 'SCANNING\n' >"$STATE_FILE"
set +e
printf 'wrong password\n' | FAKE_WPA_STATE_FILE="$STATE_FILE" "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp --timeout 1 >/dev/null 2>"$TMP/retry1.err"
rc_retry1=$?
set -e
printf 'COMPLETED\n' >"$STATE_FILE"
printf 'correct horse battery staple\n' | FAKE_WPA_STATE_FILE="$STATE_FILE" "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp --timeout 1 >/dev/null 2>"$TMP/retry2.err"
check 'first retry attempt fails with 12' 'test "$rc_retry1" -eq 12'
check 'retry after failure succeeds' 'test -f "$PWE_WIFI_STATE_DIR/result.env" && grep -q "ip=192.168.1.50" "$PWE_WIFI_STATE_DIR/result.env"'

# DHCP and connectivity verification failures
set +e
printf 'correct horse battery staple\n' | FAKE_DHCP_FAIL=1 FAKE_NO_IP=1 "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp --timeout 1 >/dev/null 2>"$TMP/dhcp-fail.err"
rc_dhcp=$?
printf 'correct horse battery staple\n' | FAKE_PING_RC=1 "$STAGE" connect \
    --iface wlan0 --ssid 'Test Net' --psk-stdin --method dhcp --timeout 1 >/dev/null 2>"$TMP/ping-fail.err"
rc_ping=$?
set -e
check 'DHCP failure returns 13' 'test "$rc_dhcp" -eq 13'
check 'DHCP failure explains no IPv4 address' 'grep -qi "DHCP did not provide" "$TMP/dhcp-fail.err"'
check 'connectivity failure returns 14' 'test "$rc_ping" -eq 14'
check 'connectivity failure names unreachable gateway' 'grep -qi "gateway 192.168.1.1 is not reachable" "$TMP/ping-fail.err"'
check 'failed DHCP/connectivity leaves no result' '! test -e "$PWE_WIFI_STATE_DIR/result.env"'

# F2 regression: verify the generated config/flags against a real ISC dhclient
# when one is installed (mocked-dhclient tests above emulate its strict parser).
real_dhclient=$(command -v dhclient || true)
if [[ -n "$real_dhclient" ]] && command -v timeout >/dev/null 2>&1; then
    real_state="$TMP/real-dhclient-state"
    real_conf=$(PWE_WIFI_STATE_DIR="$real_state" bash -c '
        set -Eeuo pipefail
        source "$1/lib/pwe-wifi-backend.sh"
        wifi_init_state
        wifi_write_dhclient_conf wlan0 2
        wifi_dhclient_conf wlan0
    ' _ "$TEST_ROOT")
    check 'real-dhclient config has timeout statement' 'grep -qx "timeout 2;" "$real_conf"'
    check 'real-dhclient config mode 600' 'test "$(stat -c %a "$real_conf")" = 600'
    set +e
    real_out=$(timeout 10 "$real_dhclient" -1 -v -cf "$real_conf" \
        -pf "$TMP/real-dhclient.pid" -lf "$TMP/real-dhclient.leases" pwe-noexist0 2>&1)
    set -e
    check 'real ISC dhclient accepts generated config and flags' '[[ "$real_out" != *"Unknown command"* && "$real_out" != *"expected"* && "$real_out" != *"syntax error"* ]]'
    check 'real ISC dhclient reaches interface lookup' '[[ "$real_out" == *"pwe-noexist0"* ]]'
else
    skip 'real ISC dhclient compatibility (dhclient not installed)'
fi

# open network
reset_state
"$STAGE" connect --iface wlan0 --ssid 'Guest Wi-Fi' --open --method dhcp --timeout 2 >/dev/null 2>"$TMP/open.err"
check 'open network connects' 'test -f "$PWE_WIFI_STATE_DIR/result.env"'
check 'open network stores no PSK' '! test -e "$PWE_WIFI_STATE_DIR/psk"'
"$STAGE" export-config --target-root "$TMP/target-open" >/dev/null 2>&1
check 'open export uses key_mgmt NONE' 'grep -q "wpa-key-mgmt NONE" "$TMP/target-open/etc/network/interfaces.d/zz-proxmox-wifi"'

# disconnect clears saved state
"$STAGE" disconnect --iface wlan0 >/dev/null 2>&1
check 'disconnect clears result.env' '! test -e "$PWE_WIFI_STATE_DIR/result.env"'
check 'disconnect clears psk' '! test -e "$PWE_WIFI_STATE_DIR/psk"'

# input validation
set +e
printf 'short\n' | "$STAGE" connect --iface wlan0 --ssid 'Test Net' --psk-stdin \
    --method dhcp --timeout 1 >/dev/null 2>"$TMP/psk.err"
rc_short=$?
printf 'correct horse battery staple\n' | "$STAGE" connect --iface wlan0 --ssid 'Test Net' --psk-stdin --method static \
    --cidr 192.168.1.0/24 --timeout 1 >/dev/null 2>"$TMP/cidr.err"
rc_cidr=$?
printf 'correct horse battery staple\n' | "$STAGE" connect --iface wlan0 --ssid 'Test Net' --psk-stdin --method static \
    --cidr 192.168.1.20/24 --gateway 999.1.1.1 --timeout 1 >/dev/null 2>"$TMP/gw.err"
rc_gw=$?
printf 'correct horse battery staple\n' | "$STAGE" connect --iface wlan0 --ssid 'Test Net' --psk-stdin --method static \
    --cidr 192.168.1.20/24 --gateway 192.168.1.1 --dns 'not-an-ip' --timeout 1 >/dev/null 2>"$TMP/dns.err"
rc_dns=$?
"$STAGE" connect --iface wlan0 --ssid 'Test Net' --method dhcp --timeout 1 >/dev/null 2>"$TMP/nopsk.err"
rc_nopsk=$?
"$STAGE" connect --iface wlan0 --ssid '' --psk-stdin --method dhcp --timeout 1 </dev/null >/dev/null 2>"$TMP/ssid.err"
rc_ssid=$?
"$STAGE" export-config --target-root "$TMP/target-noresult" >/dev/null 2>"$TMP/export-noresult.err"
rc_export=$?
set -e
check 'short PSK rejected with 2' 'test "$rc_short" -eq 2 && grep -qi "8-63" "$TMP/psk.err"'
check 'network CIDR rejected with 2' 'test "$rc_cidr" -eq 2 && grep -qi "CIDR" "$TMP/cidr.err"'
check 'invalid gateway rejected with 2' 'test "$rc_gw" -eq 2 && grep -qi "gateway" "$TMP/gw.err"'
check 'invalid DNS rejected with 2' 'test "$rc_dns" -eq 2 && grep -qi "DNS" "$TMP/dns.err"'
check 'missing passphrase rejected with 2' 'test "$rc_nopsk" -eq 2 && grep -qi "psk-stdin\|psk-file" "$TMP/nopsk.err"'
check 'empty SSID rejected with 2' 'test "$rc_ssid" -eq 2 && grep -qi "SSID" "$TMP/ssid.err"'
check 'export without result fails' 'test "$rc_export" -ne 0'

# interactive UI adapter: Ethernet fallback, no adapter, retry
reset_state
set +e
out=$("$STAGE" run --ethernet 2>&1)
rc_run_eth=$?
set -e
check 'run --ethernet returns fallback code 10' 'test "$rc_run_eth" -eq 10 && [[ "$out" == *"Ethernet selected"* ]]'

set +e
out=$(printf 'y\n' | PWE_WIFI_SYS_CLASS_NET="$TMP/sys-empty" "$STAGE" run 2>&1)
rc_run_noadapter=$?
set -e
check 'run with no adapter offers Ethernet fallback' 'test "$rc_run_noadapter" -eq 10 && [[ "$out" == *"No wireless interfaces were detected"* ]]'

set +e
out=$(printf 'ethernet\n' | "$STAGE" run --scan-method iw 2>&1)
rc_run_menu_eth=$?
set -e
check 'run menu Ethernet choice returns 10' 'test "$rc_run_menu_eth" -eq 10'

set +e
out=$(printf '%s\n' list 1 badpass123 badpass123 dhcp retry 'correct horse battery staple' 'correct horse battery staple' \
    | FAKE_WPA_BAD_PASSWORD=badpass123 "$STAGE" run --scan-method iw 2>&1)
rc_run_retry=$?
set -e
check 'interactive run retries failed WPA2 password and succeeds' 'test "$rc_run_retry" -eq 0 && [[ "$out" == *"Connection failed"* && "$out" == *"Connected to Test Net on wlan0"* ]]'
check 'interactive retry leaves connected state' 'test -f "$PWE_WIFI_STATE_DIR/result.env"'

reset_state
set +e
out=$(printf '%s\n' list 1 badpass123 badpass123 dhcp y \
    | FAKE_WPA_STATE=SCANNING "$STAGE" run --scan-method iw --max-retries 1 2>&1)
rc_run_max=$?
set -e
check 'interactive run max retries offers Ethernet fallback' 'test "$rc_run_max" -eq 10 && [[ "$out" == *"Maximum Wi-Fi attempts reached"* ]]'

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
((FAIL == 0))
