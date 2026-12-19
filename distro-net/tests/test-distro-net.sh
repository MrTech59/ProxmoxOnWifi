#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034
# Tests for distro-net/bin/pwe-distro-net-apply.sh: NetworkManager, netplan,
# and ifupdown rendering/activation/removal, detection, escaping, validation,
# metadata, recovery/verify runtime files and modes. Uses synthetic roots and
# mock commands; no host networking or root required.

set -u
cd "$(dirname "$0")/.." || exit 1
NET_DIR=$(pwd)
APPLY="$NET_DIR/bin/pwe-distro-net-apply.sh"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
MOCK="$TMP/bin"
mkdir -p "$MOCK"
PSK="$TMP/psk"
printf 's3cretpass\n' >"$PSK"

cat >"$MOCK/wpa_passphrase" <<'EOF'
#!/bin/sh
echo "network={"
echo "  psk=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
echo "}"
EOF
chmod 755 "$MOCK/wpa_passphrase"
PATH="$MOCK:$PATH"

bash -n "$APPLY" 2>/dev/null && ok "bash -n apply script" || bad "bash -n apply script"
out=$(bash "$APPLY" --help 2>&1)
rc=$?
check "help exits 0" '[[ "$rc" -eq 0 && "$out" == *"--backend"* ]]'

new_root() {
    local r
    r=$(mktemp -d "$TMP/root.XXXXXX")
    mkdir -p "$r/etc/network"
    printf 'source /etc/network/interfaces.d/*\n' >"$r/etc/network/interfaces"
    chmod 644 "$r/etc/network/interfaces"
    printf '%s\n' "$r"
}

# --- NetworkManager secured DHCP + metadata/runtime -------------------------
R=$(new_root)
bash "$APPLY" --root "$R" --backend networkmanager --iface wlan0 --ssid 'Test WiFi' --psk-file "$PSK" --method dhcp --no-activate >"$TMP/out" 2>&1
rc=$?
NM="$R/etc/NetworkManager/system-connections/pwe-wifi.nmconnection"
check "networkmanager dhcp apply succeeds" '[[ "$rc" -eq 0 && -f "$NM" ]]'
check "networkmanager file mode 600" '[[ "$(stat -c %a "$NM")" == 600 ]]'
check "networkmanager connection fields" 'grep -qx "id=pwe-wifi" "$NM" && grep -qx "type=wifi" "$NM" && grep -qx "interface-name=wlan0" "$NM" && grep -qx "ssid=Test WiFi" "$NM" && grep -qx "key-mgmt=wpa-psk" "$NM" && grep -qx "psk=s3cretpass" "$NM" && grep -qx "method=auto" "$NM"'
ENV="$R/etc/pwe-wifi/host.env"
check "host.env non-secret metadata" '[[ "$(stat -c %a "$ENV")" == 644 ]] && grep -qx "PWE_DISTRO_NET_BACKEND=networkmanager" "$ENV" && grep -qx "PWE_DISTRO_WIFI_IFACE=wlan0" "$ENV" && grep -qx "PWE_DISTRO_WIFI_METHOD=dhcp" "$ENV" && ! grep -q "s3cretpass" "$ENV"'
REC="$R/usr/local/sbin/pwe-wifi-recover"
VER="$R/usr/local/sbin/pwe-wifi-verify"
check "recovery/verify scripts installed 755" '[[ -x "$REC" && -x "$VER" ]] && bash -n "$REC" && bash -n "$VER"'
check "recovery script dispatches backend" 'grep -q "nmcli connection up id" "$REC" && grep -q "netplan apply" "$REC" && grep -q "ifup" "$REC"'
check "systemd units + wants symlinks installed" '[[ "$(stat -c %a "$R/etc/systemd/system/pwe-wifi-recover.service")" == 644 && -L "$R/etc/systemd/system/multi-user.target.wants/pwe-wifi-recover.service" && -L "$R/etc/systemd/system/multi-user.target.wants/pwe-wifi-verify.service" ]] && grep -q "ExecStart=/usr/local/sbin/pwe-wifi-recover" "$R/etc/systemd/system/pwe-wifi-recover.service" && grep -q "ExecStart=/usr/local/sbin/pwe-wifi-verify" "$R/etc/systemd/system/pwe-wifi-verify.service"'

# --- NetworkManager static + escaping --------------------------------------
R=$(new_root)
bash "$APPLY" --root "$R" --backend networkmanager --iface wlan0 --ssid 'Lab "WiFi"' --psk-file "$PSK" --method static --cidr 192.168.1.50/24 --gateway 192.168.1.1 --dns 192.168.1.1,1.1.1.1 --no-activate >/dev/null 2>&1
rc=$?
NM="$R/etc/NetworkManager/system-connections/pwe-wifi.nmconnection"
check "networkmanager static apply" '[[ "$rc" -eq 0 ]] && grep -qx "method=manual" "$NM" && grep -qx "address1=192.168.1.50/24,192.168.1.1" "$NM" && grep -qx "dns=192.168.1.1;1.1.1.1;" "$NM"'
check "networkmanager escapes embedded quote in SSID" 'grep -Fq "ssid=Lab \"WiFi\"" "$NM"'

# --- netplan DHCP/static/open ------------------------------------------------
R=$(new_root)
bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'Test WiFi' --psk-file "$PSK" --method dhcp --no-activate >/dev/null 2>&1
rc=$?
NP="$R/etc/netplan/90-pwe-wifi.yaml"
check "netplan dhcp apply" '[[ "$rc" -eq 0 && "$(stat -c %a "$NP")" == 600 ]] && grep -qx "    wlan0:" "$NP" && grep -qx "      dhcp4: true" "$NP" && grep -Fq "\"Test WiFi\":" "$NP" && grep -Fq "password: \"s3cretpass\"" "$NP"'

R=$(new_root)
bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'Test WiFi' --psk-file "$PSK" --method static --cidr 192.168.3.50/24 --gateway 192.168.3.1 --dns 192.168.3.1,8.8.8.8 --no-activate >/dev/null 2>&1
NP="$R/etc/netplan/90-pwe-wifi.yaml"
check "netplan static apply" 'grep -qx "      dhcp4: false" "$NP" && grep -Fq "addresses: [\"192.168.3.50/24\"]" "$NP" && grep -Fq "via: \"192.168.3.1\"" "$NP" && grep -Fq "addresses: [\"192.168.3.1\", \"8.8.8.8\"]" "$NP"'

R=$(new_root)
bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'OpenNet' --open --method dhcp --no-activate >/dev/null 2>&1
NP="$R/etc/netplan/90-pwe-wifi.yaml"
check "netplan open network has no password" 'grep -Fq "\"OpenNet\": {}" "$NP" && ! grep -q "password:" "$NP"'

# --- ifupdown secured/static/open + source line ------------------------------
R=$(new_root)
chmod 640 "$R/etc/network/interfaces"
printf 'auto lo\niface lo inet loopback\n' >"$R/etc/network/interfaces"
bash "$APPLY" --root "$R" --backend ifupdown --iface wlan0 --ssid 'Test WiFi' --psk-file "$PSK" --method dhcp --no-activate >/dev/null 2>&1
rc=$?
IF="$R/etc/network/interfaces.d/pwe-wifi"
check "ifupdown dhcp apply" '[[ "$rc" -eq 0 && "$(stat -c %a "$IF")" == 600 ]] && grep -qx "auto wlan0" "$IF" && grep -qx "iface wlan0 inet dhcp" "$IF" && grep -Fq "wpa-ssid \"Test WiFi\"" "$IF" && grep -q "wpa-psk \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"" "$IF"'
check "ifupdown hashes PSK (no plaintext passphrase)" '! grep -q "s3cretpass" "$IF"'
check "ifupdown main interfaces gains source line preserving mode" '[[ "$(stat -c %a "$R/etc/network/interfaces")" == 640 ]] && grep -q "# pwe-wifi: include interfaces.d drop-ins" "$R/etc/network/interfaces" && grep -qx "source /etc/network/interfaces.d/\*" "$R/etc/network/interfaces"'

R=$(new_root)
bash "$APPLY" --root "$R" --backend ifupdown --iface wlan0 --ssid 'StaticNet' --psk-file "$PSK" --method static --cidr 10.0.0.50/24 --gateway 10.0.0.1 --dns 10.0.0.1,9.9.9.9 --no-activate >/dev/null 2>&1
IF="$R/etc/network/interfaces.d/pwe-wifi"
check "ifupdown static apply" 'grep -qx "iface wlan0 inet static" "$IF" && grep -qx "    address 10.0.0.50/24" "$IF" && grep -qx "    gateway 10.0.0.1" "$IF" && grep -qx "    dns-nameservers 10.0.0.1 9.9.9.9" "$IF"'

R=$(new_root)
bash "$APPLY" --root "$R" --backend ifupdown --iface wlan0 --ssid 'OpenNet' --open --method dhcp --no-activate >/dev/null 2>&1
IF="$R/etc/network/interfaces.d/pwe-wifi"
check "ifupdown open apply has no psK" 'grep -qx "    wpa-key-mgmt NONE" "$IF" && ! grep -q "wpa-psk" "$IF"'

# 64-hex PSK is used directly, lowercased.
R=$(new_root)
printf 'ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789\n' >"$TMP/hexpsk"
bash "$APPLY" --root "$R" --backend ifupdown --iface wlan0 --ssid 'HexNet' --psk-file "$TMP/hexpsk" --method dhcp --no-activate >/dev/null 2>&1
IF="$R/etc/network/interfaces.d/pwe-wifi"
check "ifupdown accepts 64-hex PSK directly" 'grep -q "wpa-psk \"abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789\"" "$IF"'

# --- backend detection --------------------------------------------------------
R=$(new_root)
mkdir -p "$R/etc"
printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$R/etc/os-release"
cat >"$MOCK/netplan" <<'EOF'
#!/bin/sh
echo "MOCK_NETPLAN:$*" >>"$MOCK_LOG"
exit 0
EOF
chmod 755 "$MOCK/netplan"
: >"$TMP/mock.log"
MOCK_LOG="$TMP/mock.log" bash "$APPLY" --root "$R" --backend auto --iface wlan0 --ssid 'UbuntuNet' --open --method dhcp --no-activate >/dev/null 2>&1
check "auto detection picks netplan on Ubuntu" '[[ -f "$R/etc/netplan/90-pwe-wifi.yaml" ]] && grep -q "PWE_DISTRO_NET_BACKEND=netplan" "$R/etc/pwe-wifi/host.env"'
rm -f "$MOCK/netplan"

R=$(new_root)
mkdir -p "$R/etc"
printf 'ID=debian\nVERSION_ID="13"\n' >"$R/etc/os-release"
cat >"$MOCK/nmcli" <<'EOF'
#!/bin/sh
if [ "$1" = "-t" ] && [ "$2" = "-f" ]; then echo running; exit 0; fi
echo "MOCK_NMCLI:$*" >>"$MOCK_LOG"
exit 0
EOF
chmod 755 "$MOCK/nmcli"
: >"$TMP/mock.log"
MOCK_LOG="$TMP/mock.log" bash "$APPLY" --root "$R" --backend auto --iface wlan0 --ssid 'DebNet' --open --method dhcp --no-activate >/dev/null 2>&1
check "auto detection picks NetworkManager when running" '[[ -f "$R/etc/NetworkManager/system-connections/pwe-wifi.nmconnection" ]] && grep -q "PWE_DISTRO_NET_BACKEND=networkmanager" "$R/etc/pwe-wifi/host.env"'

# --- activation commands via mock backend binaries ----------------------------
R=$(new_root)
: >"$TMP/activate.log"
MOCK_LOG="$TMP/activate.log" MOCK_UMASK=0 bash "$APPLY" --root "$R" --backend networkmanager --iface wlan0 --ssid 'ActiveNet' --psk-file "$PSK" --method dhcp >/dev/null 2>&1
check "networkmanager activation invokes reload + up" 'grep -qx "MOCK_NMCLI:connection reload" "$TMP/activate.log" && grep -qx "MOCK_NMCLI:connection up id pwe-wifi" "$TMP/activate.log"'

R=$(new_root)
: >"$TMP/activate.log"
cat >"$MOCK/netplan" <<'EOF'
#!/bin/sh
echo "MOCK_NETPLAN:$*" >>"$MOCK_LOG"
exit 0
EOF
chmod 755 "$MOCK/netplan"
MOCK_LOG="$TMP/activate.log" bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'ActiveNet' --open --method dhcp >/dev/null 2>&1
check "netplan activation invokes netplan apply" 'grep -qx "MOCK_NETPLAN:apply" "$TMP/activate.log"'
rm -f "$MOCK/netplan"

R=$(new_root)
: >"$TMP/activate.log"
cat >"$MOCK/ifup" <<'EOF'
#!/bin/sh
echo "MOCK_IFUP:$*" >>"$MOCK_LOG"
exit 0
EOF
cat >"$MOCK/ifdown" <<'EOF'
#!/bin/sh
echo "MOCK_IFDOWN:$*" >>"$MOCK_LOG"
exit 0
EOF
chmod 755 "$MOCK/ifup" "$MOCK/ifdown"
MOCK_LOG="$TMP/activate.log" bash "$APPLY" --root "$R" --backend ifupdown --iface wlan0 --ssid 'ActiveNet' --psk-file "$PSK" --method dhcp >/dev/null 2>&1
check "ifupdown activation invokes ifdown then ifup" 'grep -qx "MOCK_IFDOWN:wlan0" "$TMP/activate.log" && grep -qx "MOCK_IFUP:wlan0" "$TMP/activate.log"'
rm -f "$MOCK/ifup" "$MOCK/ifdown" "$MOCK/nmcli"

# --- removal ------------------------------------------------------------------
R=$(new_root)
bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'RemNet' --open --no-activate >/dev/null 2>&1
bash "$APPLY" --root "$R" --backend auto --remove --no-activate >/dev/null 2>&1
rc=$?
check "remove auto removes netplan config + runtime + metadata" '[[ "$rc" -eq 0 && ! -e "$R/etc/netplan/90-pwe-wifi.yaml" && ! -e "$R/etc/pwe-wifi/host.env" && ! -e "$R/usr/local/sbin/pwe-wifi-recover" && ! -L "$R/etc/systemd/system/multi-user.target.wants/pwe-wifi-recover.service" ]]'

R=$(new_root)
bash "$APPLY" --root "$R" --backend ifupdown --iface wlan0 --ssid 'RemNet' --open --no-activate >/dev/null 2>&1
bash "$APPLY" --root "$R" --backend auto --remove --no-activate >/dev/null 2>&1
check "remove ifupdown drops profile and runtime" '[[ ! -e "$R/etc/network/interfaces.d/pwe-wifi" && ! -e "$R/etc/pwe-wifi/host.env" ]]'

# --- validation fails closed before writes ------------------------------------
R=$(new_root)
out=$(bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'Bad' --psk-file "$TMP/does-not-exist" --method dhcp --no-activate 2>&1)
rc=$?
check "missing PSK file rejected" '[[ "$rc" -ne 0 && "$out" == *"--psk-file is required"* && ! -e "$R/etc/netplan/90-pwe-wifi.yaml" ]]'

printf 'short\n' >"$TMP/shortpsk"
out=$(bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'Bad' --psk-file "$TMP/shortpsk" --method dhcp --no-activate 2>&1)
rc=$?
check "short passphrase rejected" '[[ "$rc" -ne 0 && "$out" == *"WPA2 passphrase must be"* && ! -e "$R/etc/netplan/90-pwe-wifi.yaml" ]]'

out=$(bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'Bad' --psk-file "$PSK" --method static --cidr 192.168.1.0/24 --no-activate 2>&1)
rc=$?
check "network CIDR rejected for static host address" '[[ "$rc" -ne 0 && "$out" == *"host address"* ]]'

out=$(bash "$APPLY" --root "$R" --backend netplan --iface 'bad iface' --ssid 'Bad' --open --no-activate 2>&1)
rc=$?
check "invalid interface name rejected" '[[ "$rc" -ne 0 && "$out" == *"invalid interface name"* ]]'

out=$(bash "$APPLY" --root "$R" --backend bogus --iface wlan0 --ssid 'Bad' --open --no-activate 2>&1)
rc=$?
check "unsupported backend rejected" '[[ "$rc" -ne 0 && "$out" == *"unsupported backend"* ]]'

out=$(bash "$APPLY" --root "$R" --backend netplan --iface wlan0 --ssid 'Bad' --open --psk-file "$PSK" --no-activate 2>&1)
rc=$?
check "--open with PSK rejected" '[[ "$rc" -ne 0 && "$out" == *"cannot be combined"* ]]'

printf '\npassed: %d  failed: %d\n' "$PASS" "$FAIL"
((FAIL == 0))
