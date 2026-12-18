#!/usr/bin/env bash
# Self-contained tests for T6 host-net live injection and for the installer
# target-system hook (pwe-wifi-payload-apply.sh) delegating selected Wi-Fi
# persistence to host-net and routed/NAT guest networking to guest-net (T7).
# Uses synthetic installer/payload/target roots and stub tools; no ISO, root,
# network or hardware required.

set -u
cd "$(dirname "$0")/.." || exit 1
ISO_DIR=$(pwd)
REPO_ROOT=$(cd .. && pwd)
INJECT="$ISO_DIR/inject-hostnet-live.sh"
PAYLOAD_APPLY="$ISO_DIR/payload/pwe-wifi-payload-apply.sh"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bash -n "$INJECT" 2>/dev/null && ok "bash -n inject-hostnet-live.sh" || bad "bash -n inject-hostnet-live.sh"
bash -n "$PAYLOAD_APPLY" 2>/dev/null && ok "bash -n pwe-wifi-payload-apply.sh" || bad "bash -n pwe-wifi-payload-apply.sh"
perl -c "$REPO_ROOT/host-net/lib/pwe-hostnet-interfaces.pl" >/dev/null 2>&1 \
    && ok "perl -c host-net interface helper" || bad "perl -c host-net interface helper"

snapshot_tree() {
    (cd "$1" && find . \( -type f -o -type l \) -print0 | sort -z | while IFS= read -r -d '' p; do
        if [[ -L "$p" ]]; then
            printf 'L %s -> %s\n' "$p" "$(readlink "$p")"
        else
            printf 'F %s %s %s\n' "$(stat -c %a "$p")" "$(sha256sum "$p" | cut -d' ' -f1)" "$p"
        fi
    done)
}

# ---------- part A: live host-net injection --------------------------------
make_live_fixture() {
    local live=$1
    mkdir -p "$live/usr/share/proxmox-wifi/bin"
    cp "$PAYLOAD_APPLY" "$live/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
    chmod 755 "$live/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
}

"$INJECT" "$TMP/no-such-root" >/dev/null 2>&1
rc=$?
check "inject fails on missing installer root" "[[ $rc -ne 0 ]]"

EMPTY="$TMP/empty-root"
mkdir -p "$EMPTY"
out=$("$INJECT" "$EMPTY" 2>&1)
rc=$?
check "inject fails on non-installer tree" "[[ $rc -ne 0 && \"$out\" == *\"inject-wifi-live.sh\"* ]]"

NOHOOK="$TMP/no-hook"
mkdir -p "$NOHOOK/usr/share/proxmox-wifi"
out=$("$INJECT" "$NOHOOK" 2>&1)
rc=$?
check "inject fails when T4 payload hook is missing" "[[ $rc -ne 0 && \"$out\" == *\"T4 target hook missing\"* ]]"

STALE="$TMP/stale"
make_live_fixture "$STALE"
printf '#!/bin/sh\n# old hook without host-net invocation\n' >"$STALE/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
chmod 755 "$STALE/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
out=$("$INJECT" "$STALE" 2>&1)
rc=$?
check "inject fails when payload hook predates T6 host-net call" "[[ $rc -ne 0 && \"$out\" == *\"lacks the T6 host-net invocation\"* ]]"
check "stale-payload failure does not install host-net files" "[[ ! -e '$STALE/usr/share/proxmox-wifi/host-net' ]]"

LIVE="$TMP/live"
make_live_fixture "$LIVE"
out=$("$INJECT" "$LIVE" 2>&1)
rc=$?
check "inject host-net into live fixture exits 0" "[[ $rc -eq 0 ]]"
BASE="$LIVE/usr/share/proxmox-wifi/host-net"
check "apply installed executable" "[[ -x '$BASE/bin/pwe-host-net-apply.sh' ]]"
check "recover installed executable" "[[ -x '$BASE/bin/pwe-host-net-recover.sh' ]]"
check "firstboot installed executable" "[[ -x '$BASE/bin/pwe-host-net-firstboot.sh' ]]"
check "repair installed executable" "[[ -x '$BASE/bin/pwe-host-net-repair.sh' ]]"
check "common lib installed mode 644" "[[ -f '$BASE/lib/pwe-hostnet-common.sh' && \$(stat -c %a '$BASE/lib/pwe-hostnet-common.sh') == 644 ]]"
check "interfaces helper installed mode 644" "[[ -f '$BASE/lib/pwe-hostnet-interfaces.pl' && \$(stat -c %a '$BASE/lib/pwe-hostnet-interfaces.pl') == 644 ]]"
check "templates installed" "[[ -f '$BASE/templates/interfaces-wifi.tpl' && -f '$BASE/templates/proxmox-wifi-recover.service' && -f '$BASE/templates/proxmox-wifi-verify.service' && -f '$BASE/templates/dhclient-exit-proxmox-wifi.sh' ]]"
check "README installed" "[[ -f '$BASE/README.md' ]]"
check "injected apply matches repository source" "cmp -s '$BASE/bin/pwe-host-net-apply.sh' '$REPO_ROOT/host-net/bin/pwe-host-net-apply.sh'"
check "injected recover matches repository source" "cmp -s '$BASE/bin/pwe-host-net-recover.sh' '$REPO_ROOT/host-net/bin/pwe-host-net-recover.sh'"

snapshot_tree "$LIVE" >"$TMP/live-snap1"
"$INJECT" "$LIVE" >/dev/null 2>&1
rc=$?
snapshot_tree "$LIVE" >"$TMP/live-snap2"
check "second inject exits 0" "[[ $rc -eq 0 ]]"
check "second inject is idempotent (tree unchanged)" "cmp -s '$TMP/live-snap1' '$TMP/live-snap2'"

CONFLICT="$TMP/conflict-live"
make_live_fixture "$CONFLICT"
mkdir -p "$CONFLICT/usr/share/proxmox-wifi/host-net/bin"
printf 'user content\n' >"$CONFLICT/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh"
before=$(sha256sum "$CONFLICT/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh" | cut -d' ' -f1)
out=$("$INJECT" "$CONFLICT" 2>&1)
rc=$?
after=$(sha256sum "$CONFLICT/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh" | cut -d' ' -f1)
check "conflicting host-net file aborts injection" "[[ $rc -ne 0 && \"$out\" == *\"conflicting file\"* ]]"
check "conflicting host-net file left untouched" "[[ '$before' = '$after' ]]"
check "conflict abort happens before installing other files" "[[ ! -e '$CONFLICT/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-recover.sh' ]]"

# ---------- part B: target hook delegates persistence to host-net ----------
KVER=7.0.14-30-pve
STUB="$TMP/stub-bin"
WPA_BIN="$TMP/wpa-bin"
STATE="$TMP/state"
SYS="$TMP/sys"
TARGET="$TMP/target"
PAYLOAD="$TMP/payload"
mkdir -p "$STUB" "$WPA_BIN" "$STATE" "$SYS/wlxAABBCCDDEEFF" "$TARGET/etc/network/interfaces.d" \
    "$TARGET/usr/lib/modules/$KVER/kernel/net/wireless" "$TARGET/etc/modules-load.d" \
    "$TARGET/etc/modprobe.d" "$TARGET/usr/lib/firmware" "$TARGET/usr/sbin" "$TARGET/etc" \
    "$TARGET/etc/systemd/network" "$TARGET/etc/systemd/system" "$TARGET/var/lib/dpkg" \
    "$PAYLOAD/live-files/usr/share/proxmox-wifi/share"
ln -s usr/lib "$TARGET/lib"
echo 'aa:bb:cc:dd:ee:ff' >"$SYS/wlxAABBCCDDEEFF/address"
printf 'fake cfg80211 module\n' >"$TARGET/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
cat >"$TARGET/var/lib/dpkg/status" <<'EOF'
Package: wpasupplicant
Status: install ok installed
Version: 2:2.10-24+deb13u2

EOF

# Realistic PVE Wi-Fi-management interfaces (vmbr0 over Wi-Fi) and resolv.conf.
cat >"$TARGET/etc/network/interfaces" <<'EOF'
# network interface settings; autogenerated
auto lo
iface lo inet loopback

iface wlxAABBCCDDEEFF inet manual

auto vmbr0
iface vmbr0 inet static
	address 192.168.1.20/24
	gateway 192.168.1.1
	bridge-ports wlxAABBCCDDEEFF
	bridge-stp off
	bridge-fd 0

iface eth0 inet manual

source /etc/network/interfaces.d/*
EOF
cat >"$TARGET/etc/resolv.conf" <<'EOF'
search example.com
nameserver 192.168.1.1
EOF

# Minimal T4 payload tree and env.
printf 'fake wl module\n' >"$PAYLOAD/wl.ko"
WL_SHA=$(sha256sum "$PAYLOAD/wl.ko" | cut -d' ' -f1)
WL_SIZE=$(stat -c %s "$PAYLOAD/wl.ko")
cat >"$PAYLOAD/live-files/usr/share/proxmox-wifi/share/pwe-wifi-payload.env" <<EOF
PWE_PAYLOAD_SCHEMA=1
PWE_KVER=$KVER
PWE_WL_KO_SHA256=$WL_SHA
PWE_WL_KO_SIZE=$WL_SIZE
PWE_WL_KO_LIVE_PATH=usr/lib/modules/$KVER/updates/dkms/wl.ko
PWE_WL_KO_TARGET_PATH=lib/modules/$KVER/updates/dkms/wl.ko
PWE_LIVE_BLACKLIST_PATH=usr/lib/modprobe.d/pve-broadcom-sta-wl.conf
PWE_TARGET_BLACKLIST_PATH=etc/modprobe.d/pve-broadcom-sta-wl.conf
PWE_TARGET_MODULES_LOAD_PATH=etc/modules-load.d/pve-broadcom-sta-wl.conf
PWE_BLACKLIST_MODULES=( b43 bcma ssb )
PWE_MODULES_LOAD_LINES=( wl )
PWE_REGDB_COPY_FILES=()
PWE_REGDB_RUNTIME_LINKS=()
PWE_REGDB_RUNTIME_LINK_TARGETS=()
PWE_REQUIRED_TARGET_FILES=()
PWE_REQUIRED_TARGET_SYMLINKS=()
PWE_OPTIONAL_TARGET_FILES=()
declare -A PWE_SYMLINK_TARGETS=()
declare -A PWE_FILE_SHA256=()
PWE_TARGET_PACKAGE_NAMES=()
PWE_TARGET_PACKAGE_VERSIONS=()
PWE_TARGET_PACKAGE_FILES=()
EOF

cat >"$WPA_BIN/wpa_passphrase" <<'EOF'
#!/usr/bin/env bash
IFS= read -r psk
printf 'network={\n\tssid="%s"\n\tpsk=%s\n}\n' "$1" "$(printf '%s' "$psk" | sha256sum | cut -d' ' -f1)"
EOF
chmod +x "$WPA_BIN/wpa_passphrase"

cat >"$STUB/modinfo" <<EOF
#!/bin/sh
cat <<'MI'
filename:        wl.ko
license:         MIXED/Proprietary
alias:           pci:v*d*sv*sd*bc02sc80i*
depends:         cfg80211
vermagic:        $KVER SMP preempt mod_unload modversions
MI
EOF
cat >"$STUB/depmod" <<'EOF'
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
printf 'alias pci:v*d*sv*pc*sc*bi* wl\n' >"$moddir/modules.alias"
printf 'alias pci:v*d*sv*sd*bc02sc80i* wl\n' >>"$moddir/modules.alias"
EOF
cat >"$STUB/modprobe" <<EOF
#!/bin/sh
printf 'insmod /lib/modules/$KVER/kernel/net/wireless/cfg80211.ko \n'
printf 'insmod /lib/modules/$KVER/updates/dkms/wl.ko \n'
EOF
chmod 755 "$STUB/modinfo" "$STUB/depmod" "$STUB/modprobe"

# Host-net and guest-net live hook trees (installed by inject-*-live.sh).
HOSTNET_LIVE="$TMP/hostnet-live"
make_live_fixture "$HOSTNET_LIVE"
"$INJECT" "$HOSTNET_LIVE" >/dev/null 2>&1 || bad "host-net live fixture injection failed"
HOSTNET_HOOK="$HOSTNET_LIVE/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh"

GUESTNET_LIVE="$TMP/guestnet-live"
make_live_fixture "$GUESTNET_LIVE"
bash "$ISO_DIR/inject-guestnet-live.sh" "$GUESTNET_LIVE" >/dev/null 2>&1 \
    || bad "guest-net live fixture injection failed"
GUESTNET_HOOK="$GUESTNET_LIVE/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh"

run_payload_apply() {
    PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$STATE" PWE_HN_SYS_CLASS_NET="$SYS" \
        bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
        --hostnet-hook "$HOSTNET_HOOK" --guestnet-hook "$GUESTNET_HOOK" --wifi-state-dir "$STATE"
}

# B1: Wi-Fi result selected -> hook installs payload AND persistent host config.
cat >"$STATE/result.env" <<'EOF'
status=connected
interface=wlxAABBCCDDEEFF
ssid=TestNet
method=static
ip=192.168.1.20
prefix=24
gateway=192.168.1.1
dns=1.1.1.1,8.8.8.8
EOF
printf 'sup3r-secret-passphrase\n' >"$STATE/psk"
chmod 600 "$STATE/result.env" "$STATE/psk"

run_payload_apply >"$TMP/apply1.log" 2>&1
rc=$?
check "target hook with selected Wi-Fi exits 0" "[[ $rc -eq 0 ]]"
check "target payload wl.ko installed" "[[ -f '$TARGET/lib/modules/$KVER/updates/dkms/wl.ko' ]]"
check "target payload modules-load installed" "grep -qx 'wl' '$TARGET/etc/modules-load.d/pve-broadcom-sta-wl.conf'"
check "hook created persistent Wi-Fi drop-in" "[[ -f '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' ]]"
check "drop-in mode 600" "[[ \$(stat -c %a '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi') == 600 ]]"
check "drop-in has iface wlan0 static" "grep -qx 'iface wlan0 inet static' '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi'"
check "drop-in has wpa-ssid and hashed psk" "grep -q 'wpa-ssid \"TestNet\"' '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' && grep -Eq 'wpa-psk \"[0-9a-f]{64}\"' '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi'"
check "drop-in has no plaintext psk" "! grep -q 'sup3r-secret-passphrase' '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi'"
check "vmbr0 over Wi-Fi removed by hook" "! grep -q 'vmbr0\|wlxAABBCCDDEEFF' '$TARGET/etc/network/interfaces'"
check "eth0 stanza preserved by hook" "grep -qx 'iface eth0 inet manual' '$TARGET/etc/network/interfaces'"
check "host.env role=mngmt" "grep -qx 'PWE_WIFI_ROLE=mngmt' '$TARGET/etc/pve-wifi/host.env'"
check "host.env iface=wlan0" "grep -qx 'PWE_WIFI_IFACE=wlan0' '$TARGET/etc/pve-wifi/host.env'"
check "resolv.conf uses result DNS" "grep -qx 'nameserver 1.1.1.1' '$TARGET/etc/resolv.conf' && grep -qx 'nameserver 8.8.8.8' '$TARGET/etc/resolv.conf'"
check "resolv.conf backup created" "grep -qx 'nameserver 192.168.1.1' '$TARGET/etc/resolv.conf.pve-static'"
check "recover/verify units installed" "[[ -f '$TARGET/etc/systemd/system/proxmox-wifi-recover.service' && -f '$TARGET/etc/systemd/system/proxmox-wifi-verify.service' ]]"
check "recover/verify units enabled" "[[ -L '$TARGET/etc/systemd/system/multi-user.target.wants/proxmox-wifi-recover.service' && -L '$TARGET/etc/systemd/system/multi-user.target.wants/proxmox-wifi-verify.service' ]]"
check "runtime recovery scripts installed" "[[ -x '$TARGET/usr/local/sbin/proxmox-wifi-recover' && -x '$TARGET/usr/local/sbin/proxmox-wifi-firstboot' && -x '$TARGET/usr/local/sbin/proxmox-wifi-repair' ]]"
check "hook log records host-net apply" "grep -q 'applying persistent host Wi-Fi configuration' '$TMP/apply1.log'"
check "hook log records guest-net apply" "grep -q 'applying routed/NAT guest networking' '$TMP/apply1.log'"
# T7 guest-net results from the same target hook invocation.
check "guest bridge installed in main interfaces (PVE-visible)" "grep -qx 'iface vmbr100 inet static' '$TARGET/etc/network/interfaces' && [[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi-guests' ]]"
check "guest bridge has bridge-ports none" "grep -qx '	bridge-ports none' '$TARGET/etc/network/interfaces'"
check "guest bridge address 10.10.10.1/24" "grep -qx '	address 10.10.10.1/24' '$TARGET/etc/network/interfaces'"
check "guest bridge has no uplink ports" "! grep -Eq 'bridge[-_]ports[[:space:]]+.*(wl|wlan|eth)' '$TARGET/etc/network/interfaces'"
check "sysctl ip_forward drop-in installed" "grep -qx 'net.ipv4.ip_forward=1' '$TARGET/etc/sysctl.d/90-pve-wifi-guest-nat.conf'"
check "guest.env bridge/cidr/dhcp" "grep -qx 'PWE_GUEST_BRIDGE=vmbr100' '$TARGET/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_CIDR=10.10.10.0/24' '$TARGET/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_DHCP=1' '$TARGET/etc/pve-wifi/guest.env'"
check "guest.env dns from post-hostnet resolv.conf" "grep -qx 'PWE_GUEST_DNS=1.1.1.1' '$TARGET/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_DHCP_RANGE=10.10.10.100-10.10.10.200' '$TARGET/etc/pve-wifi/guest.env'"
check "guest.env contains no secrets" "! grep -q 'sup3r-secret-passphrase' '$TARGET/etc/pve-wifi/guest.env'"
check "guest NAT unit installed/enabled" "[[ -f '$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service' && -L '$TARGET/etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestnat.service' ]]"
check "guest NAT unit ordered after T6 verify" "grep -q '^After=.*network-online.target' '$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service' && grep -q '^After=.*proxmox-wifi-verify.service' '$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service'"
check "dedicated dnsmasq guest DHCP config installed" "[[ -f '$TARGET/etc/pve-wifi/dnsmasq-guests.conf' ]] && grep -qx 'interface=vmbr100' '$TARGET/etc/pve-wifi/dnsmasq-guests.conf' && grep -qx 'dhcp-range=10.10.10.100,10.10.10.200,12h' '$TARGET/etc/pve-wifi/dnsmasq-guests.conf' && grep -qx 'dhcp-option=option:dns-server,1.1.1.1' '$TARGET/etc/pve-wifi/dnsmasq-guests.conf'"
check "guest DHCP unit installed/enabled (condition-skipped without dnsmasq)" "[[ -f '$TARGET/etc/systemd/system/proxmox-wifi-guestdhcp.service' && -L '$TARGET/etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestdhcp.service' ]] && grep -qx 'ConditionPathExists=/usr/sbin/dnsmasq' '$TARGET/etc/systemd/system/proxmox-wifi-guestdhcp.service'"
check "guest runtime payload installed" "[[ -x '$TARGET/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh' && -f '$TARGET/usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh' && -f '$TARGET/usr/local/lib/proxmox-wifi/templates/pve-wifi-guestnat.nft.tpl' ]]"
check "guest provisioning introduces no Wi-Fi bridge" "! grep -Eq 'bridge[-_]ports[[:space:]]+.*(wl|wlan|eth0|wlx)' '$TARGET/etc/network/interfaces' && ! grep -q 'vmbr0' '$TARGET/etc/network/interfaces'"
check "host web UI stanza preserved beside guest bridge" "grep -qx 'iface wlan0 inet static' '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' && [[ \$(stat -c %a '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi') == 600 ]]"

snapshot_tree "$TARGET" >"$TMP/hook-target-snap1"
run_payload_apply >"$TMP/apply1b.log" 2>&1
rc=$?
snapshot_tree "$TARGET" >"$TMP/hook-target-snap2"
check "second target hook run (host+guest) exits 0" "[[ $rc -eq 0 ]]"
check "second target hook run is byte/mode/symlink identical" "cmp -s '$TMP/hook-target-snap1' '$TMP/hook-target-snap2'"

# B2: no Wi-Fi result (Ethernet fallback / Ethernet-only) -> network untouched.
init_b2() {
    rm -rf "$TARGET"
    mkdir -p "$TARGET/etc/network/interfaces.d" "$TARGET/usr/lib/modules/$KVER/kernel/net/wireless" \
        "$TARGET/etc/modules-load.d" "$TARGET/etc/modprobe.d" "$TARGET/usr/lib/firmware" \
        "$TARGET/usr/sbin" "$TARGET/etc" "$TARGET/etc/systemd/network" "$TARGET/etc/systemd/system" \
        "$TARGET/var/lib/dpkg"
    ln -s usr/lib "$TARGET/lib"
    printf 'fake cfg80211 module\n' >"$TARGET/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
    cat >"$TARGET/etc/network/interfaces" <<'EOF'
# network interface settings; autogenerated
auto lo
iface lo inet loopback

iface eth0 inet manual

auto vmbr0
iface vmbr0 inet static
	address 192.168.1.10/24
	gateway 192.168.1.1
	bridge-ports eth0
	bridge-stp off
	bridge-fd 0

iface wlxAABBCCDDEEFF inet manual

source /etc/network/interfaces.d/*
EOF
    printf 'search example.com\nnameserver 192.168.1.1\n' >"$TARGET/etc/resolv.conf"
}
init_b2
EMPTY_STATE="$TMP/empty-state"
rm -rf "$EMPTY_STATE"; mkdir -p "$EMPTY_STATE"
NET_SHA=$(sha256sum "$TARGET/etc/network/interfaces" "$TARGET/etc/resolv.conf" | sha256sum | cut -d' ' -f1)
# shellcheck disable=SC2034 # consumed by eval-based check()
OUT=$(PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$EMPTY_STATE" PWE_HN_SYS_CLASS_NET="$SYS" \
    bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    --hostnet-hook "$HOSTNET_HOOK" --wifi-state-dir "$EMPTY_STATE" 2>&1)
rc=$?
check "target hook without Wi-Fi result exits 0" "[[ $rc -eq 0 ]]"
check "no-result hook leaves interfaces+resolv.conf untouched" "[[ \$(sha256sum '$TARGET/etc/network/interfaces' '$TARGET/etc/resolv.conf' | sha256sum | cut -d' ' -f1) == '$NET_SHA' ]]"
check "no-result hook creates no Wi-Fi drop-in/host.env/units" "[[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' && ! -e '$TARGET/etc/pve-wifi/host.env' && ! -e '$TARGET/etc/systemd/system/proxmox-wifi-recover.service' ]]"
check "no-result hook creates no guest-net bridge/units/env" "[[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi-guests' && ! -e '$TARGET/etc/pve-wifi/guest.env' && ! -e '$TARGET/etc/sysctl.d/90-pve-wifi-guest-nat.conf' && ! -e '$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service' ]] && ! grep -q 'iface vmbr100' '$TARGET/etc/network/interfaces'"
check "no-result hook logs untouched network configuration" "[[ \"\$OUT\" == *\"no Wi-Fi result\"* ]]"

# B3: result exists but host-net hook is missing -> fail closed, no network edits.
init_b2
NET_SHA=$(sha256sum "$TARGET/etc/network/interfaces" "$TARGET/etc/resolv.conf" | sha256sum | cut -d' ' -f1)
PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$STATE" PWE_HN_SYS_CLASS_NET="$SYS" \
    bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    --hostnet-hook "$TMP/missing-hostnet-hook" --guestnet-hook "$GUESTNET_HOOK" \
    --wifi-state-dir "$STATE" >"$TMP/apply3.log" 2>&1
rc=$?
check "missing host-net hook with selected Wi-Fi fails closed" "[[ $rc -ne 0 ]]"
check "missing hook leaves network config untouched" "[[ \$(sha256sum '$TARGET/etc/network/interfaces' '$TARGET/etc/resolv.conf' | sha256sum | cut -d' ' -f1) == '$NET_SHA' ]]"
check "missing hook creates no Wi-Fi drop-in/host.env" "[[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' && ! -e '$TARGET/etc/pve-wifi/host.env' ]]"

# B4: result exists but guest-net hook is missing -> fail closed before host-net writes.
init_b2
NET_SHA=$(sha256sum "$TARGET/etc/network/interfaces" "$TARGET/etc/resolv.conf" | sha256sum | cut -d' ' -f1)
PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$STATE" PWE_HN_SYS_CLASS_NET="$SYS" \
    bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    --hostnet-hook "$HOSTNET_HOOK" --guestnet-hook "$TMP/missing-guestnet-hook" \
    --wifi-state-dir "$STATE" >"$TMP/apply4.log" 2>&1
rc=$?
check "missing guest-net hook with selected Wi-Fi fails closed" "[[ $rc -ne 0 && \"\$(cat '$TMP/apply4.log')\" == *\"guest-net provisioning hook is missing\"* ]]"
check "missing guest-net hook leaves network config untouched" "[[ \$(sha256sum '$TARGET/etc/network/interfaces' '$TARGET/etc/resolv.conf' | sha256sum | cut -d' ' -f1) == '$NET_SHA' ]]"
check "missing guest-net hook writes no host-net or guest-net files" "[[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' && ! -e '$TARGET/etc/pve-wifi/host.env' && ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi-guests' && ! -e '$TARGET/etc/pve-wifi/guest.env' ]] && ! grep -q 'iface vmbr100' '$TARGET/etc/network/interfaces'"

# B5: --guestnet-no-dhcp provisions static guest addressing only.
init_b2
PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$STATE" PWE_HN_SYS_CLASS_NET="$SYS" \
    bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" --allow-missing-packages \
    --hostnet-hook "$HOSTNET_HOOK" --guestnet-hook "$GUESTNET_HOOK" \
    --guestnet-no-dhcp --wifi-state-dir "$STATE" >"$TMP/apply5.log" 2>&1
rc=$?
check "--guestnet-no-dhcp hook run exits 0" "[[ $rc -eq 0 ]]"
check "--guestnet-no-dhcp writes guest.env dhcp=0" "grep -qx 'PWE_GUEST_DHCP=0' '$TARGET/etc/pve-wifi/guest.env'"
check "--guestnet-no-dhcp omits dnsmasq config/unit" "[[ ! -e '$TARGET/etc/pve-wifi/dnsmasq-guests.conf' && ! -e '$TARGET/etc/systemd/system/proxmox-wifi-guestdhcp.service' ]]"
check "--guestnet-no-dhcp still installs guest NAT unit" "[[ -f '$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service' ]]"

# B6: live target hook without /dev/fd (T9 F1 regression). The live initrd
# mounts devtmpfs over /dev, hiding /dev/fd; the payload hook runs host-net
# apply and guest-net apply there. Neither may rely on bash process
# substitution.
init_b2
cat >"$STATE/result.env" <<'EOF'
status=connected
interface=wlxAABBCCDDEEFF
ssid=TestNet
method=static
ip=192.168.1.20
prefix=24
gateway=192.168.1.1
dns=1.1.1.1,8.8.8.8
EOF
printf 'sup3r-secret-passphrase\n' >"$STATE/psk"
chmod 600 "$STATE/result.env" "$STATE/psk"

cat >"$TMP/run-without-dev-fd.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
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
exec "$@"
EOF
chmod +x "$TMP/run-without-dev-fd.sh"

UNSHARE_MODE=''
if command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
    UNSHARE_MODE=user
elif [[ "$(id -u)" -eq 0 ]] && unshare -m true 2>/dev/null; then
    UNSHARE_MODE=mount
fi
if [[ -n "$UNSHARE_MODE" ]]; then
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_OUT=''
    FD_RC=125
    if [[ "$UNSHARE_MODE" == user ]]; then
        # shellcheck disable=SC2034 # consumed by eval-based check()
        FD_OUT=$(unshare -rm env PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$STATE" \
            PWE_HN_SYS_CLASS_NET="$SYS" bash "$TMP/run-without-dev-fd.sh" \
            bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" \
            --allow-missing-packages --hostnet-hook "$HOSTNET_HOOK" \
            --guestnet-hook "$GUESTNET_HOOK" --wifi-state-dir "$STATE" 2>&1)
        FD_RC=$?
    else
        # shellcheck disable=SC2034 # consumed by eval-based check()
        FD_OUT=$(unshare -m env PATH="$STUB:$WPA_BIN:$PATH" PWE_HN_STATE_DIR="$STATE" \
            PWE_HN_SYS_CLASS_NET="$SYS" bash "$TMP/run-without-dev-fd.sh" \
            bash "$PAYLOAD_APPLY" --target-root "$TARGET" --payload-dir "$PAYLOAD" \
            --allow-missing-packages --hostnet-hook "$HOSTNET_HOOK" \
            --guestnet-hook "$GUESTNET_HOOK" --wifi-state-dir "$STATE" 2>&1)
        FD_RC=$?
    fi
    check "F1: namespace observes /dev/fd absent (live initrd layout)" '[[ "$FD_OUT" == *dev-fd-absent* ]]'
    check "F1: target hook exits 0 without /dev/fd" "[[ $FD_RC -eq 0 ]]"
    check "F1: hook without /dev/fd installs host Wi-Fi drop-in" "[[ -f '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi' && \$(stat -c %a '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi') == 600 ]] && grep -q 'wpa-ssid \"TestNet\"' '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi'"
    check "F1: hook without /dev/fd installs guest bridge and guest.env" "grep -qx 'iface vmbr100 inet static' '$TARGET/etc/network/interfaces' && grep -qx '	bridge-ports none' '$TARGET/etc/network/interfaces' && [[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi-guests' ]] && grep -qx 'PWE_GUEST_BRIDGE=vmbr100' '$TARGET/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_DHCP=1' '$TARGET/etc/pve-wifi/guest.env'"
    check "F1: hook without /dev/fd installs guest DHCP config/unit" "[[ -f '$TARGET/etc/pve-wifi/dnsmasq-guests.conf' && -f '$TARGET/etc/systemd/system/proxmox-wifi-guestdhcp.service' ]]"
    check "F1: hook without /dev/fd installs guest NAT unit and runtime" "[[ -x '$TARGET/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh' && -f '$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service' ]]"
else
    echo "skip - target hook with /dev/fd absent (mount namespace unavailable)"
fi

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
