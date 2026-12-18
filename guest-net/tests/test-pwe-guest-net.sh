#!/usr/bin/env bash
# Mocked tests for guest-net (T7 routed/NAT guest networking).
# Runs fully in userspace with fake target roots and stub ip/nft/iptables/sysctl.
# The real network-namespace data-path test is guest-net/tests/test-guest-net-sim.sh.

set -u
cd "$(dirname "$0")/.." || exit 1
ROOT=$(pwd)
PASS=0
FAIL=0
SKIP=0

ok()   { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
skip() { SKIP=$((SKIP+1)); printf 'skip %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap '[[ -n "${PWE_TEST_KEEP:-}" ]] || rm -rf "$TMP"; [[ -n "${PWE_TEST_KEEP:-}" ]] && echo "kept: $TMP" >&2' EXIT

APPLY="$ROOT/bin/pwe-guest-net-apply.sh"
RT="$ROOT/bin/pwe-guestnat-apply.sh"

# ---------- fixtures: stub binaries -----------------------------------------
mkdir -p "$TMP/bin"
cat >"$TMP/bin/ip" <<'EOF'
#!/usr/bin/env bash
# Stub ip: route/addr/link output controlled by test env vars.
if [[ "$*" == *"route show default"* ]]; then
    [[ "${PWE_STUB_NO_DEFAULT:-0}" == 1 ]] && exit 0
    echo "${PWE_STUB_DEFAULT_ROUTE:-default via 192.168.1.1 dev wlan0 proto dhcp src 192.168.1.20 metric 100}"
    exit 0
fi
if [[ "$*" == *"link show dev "* ]]; then
    dev=${!#}
    [[ "${PWE_STUB_NO_BRIDGE:-0}" == 1 ]] && exit 1
    echo "3: $dev: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500"
    exit 0
fi
if [[ "$*" == *"addr show dev "* ]]; then
    echo "3: vmbr100    inet 10.10.10.1/24 brd 10.10.10.255 scope global vmbr100"
    exit 0
fi
exit 0
EOF
cat >"$TMP/bin/nft" <<'EOF'
#!/usr/bin/env bash
# Stub nft: capture -f stdin to $PWE_STUB_NFT_CAPTURE; log other invocations.
log="${PWE_STUB_NFT_CAPTURE}.log"
if [[ "${1:-}" == "-f" && "${2:-}" == "-" ]]; then
    echo "nft -f -" >>"$log"
    [[ "${PWE_STUB_NFT_FAIL:-0}" == 1 ]] && exit 1
    cat >"${PWE_STUB_NFT_CAPTURE}"
    exit 0
fi
echo "nft $*" >>"$log"
if [[ "${1:-}" == "list" && "${2:-}" == "table" ]]; then
    [[ -s "${PWE_STUB_NFT_CAPTURE}" ]] && cat "${PWE_STUB_NFT_CAPTURE}" || exit 1
fi
exit 0
EOF
cat >"$TMP/bin/iptables" <<'EOF'
#!/usr/bin/env bash
# Stateful iptables stub for NAT/FORWARD rule checks.
state=${PWE_STUB_IPT_STATE:?}
log=${PWE_STUB_IPT_LOG:-/dev/null}
echo "iptables $*" >>"$log"
args=("$@")
idx=0
table=filter
action=''
chain=''
rule=()
while (( idx < ${#args[@]} )); do
    case "${args[$idx]}" in
        -t)
            table=${args[$((idx+1))]}
            idx=$((idx+2))
            ;;
        -C|-A|-D|-S)
            action=${args[$idx]}
            idx=$((idx+1))
            if (( idx < ${#args[@]} )); then
                chain=${args[$idx]}
                idx=$((idx+1))
            fi
            while (( idx < ${#args[@]} )); do
                rule+=("${args[$idx]}")
                idx=$((idx+1))
            done
            break
            ;;
        *)
            idx=$((idx+1))
            ;;
    esac
done
line=$(printf '%s ' "${rule[@]}"); line=${line% }
full="$table"$'\t'"$chain"$'\t'"$line"
touch "$state"
if [[ "$action" == "-S" ]]; then
    while IFS=$'\t' read -r t c r; do
        if [[ "$t" == "$table" && ( -z "$chain" || "$c" == "$chain" ) ]]; then
            if [[ -n "$r" ]]; then
                printf -- '-A %s %s\n' "$c" "$r"
            else
                printf -- '-A %s\n' "$c"
            fi
        fi
    done <"$state"
    exit 0
fi
case "$action" in
    -C)
        grep -Fxq -- "$full" "$state" && exit 0 || exit 1
        ;;
    -A)
        if grep -Fxq -- "$full" "$state"; then exit 1; fi
        printf '%s\n' "$full" >>"$state"
        exit 0
        ;;
    -D)
        if ! grep -Fxq -- "$full" "$state"; then exit 1; fi
        grep -Fxv -- "$full" "$state" >"$state.tmp" || true
        mv "$state.tmp" "$state"
        exit 0
        ;;
    *)
        echo "unsupported iptables invocation: $*" >&2
        exit 2
        ;;
esac
EOF
cat >"$TMP/bin/sysctl" <<'EOF'
#!/usr/bin/env bash
state=${PWE_STUB_SYSCTL_STATE:?}
echo "sysctl $*" >>"${PWE_STUB_SYSCTL_LOG:-/dev/null}"
if [[ "${1:-}" == "-n" ]]; then
    cat "$state" 2>/dev/null || echo 1
    exit 0
fi
if [[ "${1:-}" == "-w" ]]; then
    if [[ "${PWE_STUB_SYSCTL_RO:-0}" != 1 && "${2:-}" == "net.ipv4.ip_forward=1" ]]; then
        printf '1\n' >"$state"
        echo "net.ipv4.ip_forward = 1"
    else
        echo "sysctl: setting key \"net.ipv4.ip_forward\": Read-only file system" >&2
    fi
    exit 0
fi
exit 0
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"
export PWE_GN_IP=ip PWE_GN_NFT=nft PWE_GN_IPTABLES=iptables PWE_GN_SYSCTL=sysctl
export PWE_STUB_NFT_CAPTURE="$TMP/nft-capture"
export PWE_STUB_IPT_STATE="$TMP/ipt-state"
export PWE_STUB_IPT_LOG="$TMP/ipt-log"
export PWE_STUB_SYSCTL_STATE="$TMP/sysctl-state"
export PWE_STUB_SYSCTL_LOG="$TMP/sysctl-log"
printf '1\n' >"$PWE_STUB_SYSCTL_STATE"
GUESTENV="$TMP/runtime-guest.env"
export PWE_GN_GUESTENV="$GUESTENV"

# ---------- helpers ----------------------------------------------------------
new_target() {
    local dir=$1
    rm -rf "$dir"
    mkdir -p "$dir/etc/network/interfaces.d" "$dir/etc/systemd/system" "$dir/var/lib/dpkg"
    cat >"$dir/etc/network/interfaces" <<'EOF'
# network interface settings; autogenerated
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
	address 192.168.1.10/24
	gateway 192.168.1.1

auto wlan0
iface wlan0 inet dhcp

source /etc/network/interfaces.d/*
EOF
    printf 'nameserver 192.168.1.1\n' >"$dir/etc/resolv.conf"
}

snapshot_tree() {
    (cd "$1" && find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' p; do
        if [[ -L "$p" ]]; then
            printf 'L %s -> %s\n' "$p" "$(readlink "$p")"
        else
            printf 'F %s %s %s\n' "$(stat -c %a "$p")" "$(sha256sum "$p" | cut -d' ' -f1)" "$p"
        fi
    done)
}

reset_stubs() {
    : >"$PWE_STUB_NFT_CAPTURE"
    : >"$PWE_STUB_NFT_CAPTURE.log"
    : >"$PWE_STUB_IPT_STATE"
    : >"$PWE_STUB_IPT_LOG"
    : >"$PWE_STUB_SYSCTL_LOG"
    printf '1\n' >"$PWE_STUB_SYSCTL_STATE"
    unset PWE_STUB_NO_DEFAULT PWE_STUB_DEFAULT_ROUTE PWE_STUB_NO_BRIDGE \
          PWE_STUB_NFT_FAIL PWE_STUB_SYSCTL_RO
}

TARGET="$TMP/target"
new_target "$TARGET"

# ---------- syntax -----------------------------------------------------------
for f in bin/*.sh lib/*.sh tests/*.sh; do
    bash -n "$f" 2>/dev/null && ok "bash -n $f" || bad "bash -n $f"
done
for t in templates/*; do
    [[ -f "$t" ]] && ok "template present: $t" || bad "template present: $t"
done
check "guest DHCP template is dedicated dnsmasq config" "grep -q '^port=0' templates/dnsmasq-pve-wifi-guests.conf.tpl && grep -q 'bind-interfaces' templates/dnsmasq-pve-wifi-guests.conf.tpl && grep -q 'dhcp-option=option:dns-server,__DNS__' templates/dnsmasq-pve-wifi-guests.conf.tpl && grep -q 'dhcp-range=__DHCP_START__,__DHCP_END__,__DHCP_LEASE__' templates/dnsmasq-pve-wifi-guests.conf.tpl"
check "guest DHCP template isolated from /etc/dnsmasq.d" "! grep -Eq '^[[:space:]]*(conf-dir|conf-file)=/etc/dnsmasq\\.d' templates/dnsmasq-pve-wifi-guests.conf.tpl"
check "guest DHCP unit condition-skips missing dnsmasq" "grep -qF 'ConditionPathExists=/usr/sbin/dnsmasq' templates/proxmox-wifi-guestdhcp.service && grep -qF -- '--conf-file=/etc/pve-wifi/dnsmasq-guests.conf' templates/proxmox-wifi-guestdhcp.service"
check "guest DHCP unit runs unprivileged with minimal caps" "grep -qx 'User=dnsmasq' templates/proxmox-wifi-guestdhcp.service && grep -qx 'RuntimeDirectory=proxmox-wifi-guestdhcp' templates/proxmox-wifi-guestdhcp.service && grep -q '^AmbientCapabilities=.*CAP_NET_BIND_SERVICE.*CAP_NET_RAW.*CAP_NET_ADMIN' templates/proxmox-wifi-guestdhcp.service && grep -qx 'NoNewPrivileges=true' templates/proxmox-wifi-guestdhcp.service"
check "guest DHCP unit uses private runtime leasefile/journal" "grep -qF -- '--dhcp-leasefile=/run/proxmox-wifi-guestdhcp/dnsmasq.leases' templates/proxmox-wifi-guestdhcp.service && grep -qF -- '--log-facility=-' templates/proxmox-wifi-guestdhcp.service"
check "guest NAT unit ordering preserved" "grep -q '^After=.*network-online.target' templates/proxmox-wifi-guestnat.service && grep -q '^After=.*networking.service' templates/proxmox-wifi-guestnat.service && grep -q '^After=.*proxmox-wifi-verify.service' templates/proxmox-wifi-guestnat.service"
check "bridge template never adds ports" "grep -q 'bridge-ports none' templates/interfaces-guests.tpl && ! grep -Eq '^[[:space:]]*bridge-ports[[:space:]]+[^n]' templates/interfaces-guests.tpl"

# T9 F1 regression: the live initrd mounts devtmpfs over /dev, hiding /dev/fd;
# pwe-guest-net-apply.sh runs from the installer target hook there. None of the
# guest-net scripts may rely on bash process substitution (< <(...)).
for f in bin/pwe-guest-net-apply.sh bin/pwe-guestnat-apply.sh lib/pwe-guestnet-common.sh; do
    # shellcheck disable=SC2034 # consumed by eval-based check()
    ps_hits=$(grep -nE '<\(|>\(' "$f" || true)
    check "no bash process substitution in $f" '[[ -z "$ps_hits" ]]'
done

# ---------- test 1: default apply (static) -----------------------------------
bash "$APPLY" --target-root "$TARGET" >/dev/null 2>"$TMP/t1.log" \
    && ok "apply exits 0" || { bad "apply exits 0"; cat "$TMP/t1.log"; }

IFACES_T="$TARGET/etc/network/interfaces"
check "bridge stanza in main interfaces (PVE API/GUI visible)" "grep -qx 'iface vmbr100 inet static' '$IFACES_T' && grep -qx 'auto vmbr100' '$IFACES_T'"
check "main interfaces mode preserved 644" "[[ \$(stat -c %a '$IFACES_T') == 644 ]]"
check "managed bridge block markers" "grep -qxF '# BEGIN Proxmox Wi-Fi Edition guest bridge (managed by pwe-guest-net-apply)' '$IFACES_T' && grep -qxF '# END Proxmox Wi-Fi Edition guest bridge' '$IFACES_T'"
check "bridge marker" "grep -q 'Proxmox Wi-Fi Edition guest NAT bridge' '$IFACES_T'"
check "bridge bridge-ports none" "grep -qx '	bridge-ports none' '$IFACES_T'"
check "bridge no wlan/eth ports" "! grep -Eq 'bridge-ports.*(wl|wlan|eth)' '$IFACES_T'"
check "bridge address" "grep -qx '	address 10.10.10.1/24' '$IFACES_T'"
check "bridge bridge-stp/fd" "grep -qx '	bridge-stp off' '$IFACES_T' && grep -qx '	bridge-fd 0' '$IFACES_T'"
check "no legacy guest bridge dropin" "[[ ! -e '$TARGET/etc/network/interfaces.d/zz-proxmox-wifi-guests' ]]"
check "interfaces.d source present" "grep -q '^source /etc/network/interfaces.d/\\*' '$TARGET/etc/network/interfaces'"
check "eth0 stanza untouched" "grep -qx 'iface eth0 inet static' '$TARGET/etc/network/interfaces' && grep -qx '	address 192.168.1.10/24' '$TARGET/etc/network/interfaces'"
check "wlan0 stanza untouched" "grep -qx 'iface wlan0 inet dhcp' '$TARGET/etc/network/interfaces'"
SYSCTL="$TARGET/etc/sysctl.d/90-pve-wifi-guest-nat.conf"
check "sysctl file exists mode 644" "[[ -f '$SYSCTL' && \$(stat -c %a '$SYSCTL') == 644 ]]"
check "sysctl file content" "grep -qx 'net.ipv4.ip_forward=1' '$SYSCTL'"
GUESTENV_T="$TARGET/etc/pve-wifi/guest.env"
check "guest.env exists mode 644" "[[ -f '$GUESTENV_T' && \$(stat -c %a '$GUESTENV_T') == 644 ]]"
check "guest.env schema" "grep -qx 'PWE_GUEST_SCHEMA=1' '$GUESTENV_T'"
check "guest.env bridge" "grep -qx 'PWE_GUEST_BRIDGE=vmbr100' '$GUESTENV_T'"
check "guest.env cidr" "grep -qx 'PWE_GUEST_CIDR=10.10.10.0/24' '$GUESTENV_T'"
check "guest.env host ip" "grep -qx 'PWE_GUEST_HOST_IP=10.10.10.1' '$GUESTENV_T'"
check "guest.env prefix" "grep -qx 'PWE_GUEST_PREFIX=24' '$GUESTENV_T'"
check "guest.env dhcp=0" "grep -qx 'PWE_GUEST_DHCP=0' '$GUESTENV_T'"
check "guest.env dhcp range" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.10.10.100-10.10.10.200' '$GUESTENV_T'"
check "guest.env dhcp lease" "grep -qx 'PWE_GUEST_DHCP_LEASE=12h' '$GUESTENV_T'"
check "guest.env dns from resolv.conf" "grep -qx 'PWE_GUEST_DNS=192.168.1.1' '$GUESTENV_T'"
check "guest.env uplink empty" "grep -qx 'PWE_GUEST_UPLINK=' '$GUESTENV_T'"
check "guest.env nft table" "grep -qx 'PWE_GUEST_NFT_TABLE=pve-wifi-nat' '$GUESTENV_T'"
check "guest.env deterministic (no timestamp)" "! grep -q 'CONFIGURED\|TIMESTAMP' '$GUESTENV_T'"
check "guest.env non-secret" "! grep -qiE '^[A-Z_]+=.*(psk|password|secret)' '$GUESTENV_T'"

NATUNIT="$TARGET/etc/systemd/system/proxmox-wifi-guestnat.service"
WANTS="$TARGET/etc/systemd/system/multi-user.target.wants"
check "guest NAT service installed mode 644" "[[ -f '$NATUNIT' && \$(stat -c %a '$NATUNIT') == 644 ]]"
check "guest NAT service enabled" "[[ -L '$WANTS/proxmox-wifi-guestnat.service' && \$(readlink '$WANTS/proxmox-wifi-guestnat.service') == ../proxmox-wifi-guestnat.service ]]"
check "service After network-online/networking/verify" "grep -q '^After=.*network-online.target' '$NATUNIT' && grep -q '^After=.*networking.service' '$NATUNIT' && grep -q '^After=.*proxmox-wifi-verify.service' '$NATUNIT'"
check "service Wants network-online" "grep -qx 'Wants=network-online.target' '$NATUNIT'"
check "service condition guest.env" "grep -qx 'ConditionPathExists=/etc/pve-wifi/guest.env' '$NATUNIT'"
check "service ExecStart" "grep -qx 'ExecStart=/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh start' '$NATUNIT'"
check "service ExecStop" "grep -qx 'ExecStop=/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh stop' '$NATUNIT'"
check "service ExecReload" "grep -qx 'ExecReload=/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh reload' '$NATUNIT'"

RTDIR="$TARGET/usr/local/lib/proxmox-wifi"
check "runtime bin installed 755" "[[ -x '$RTDIR/bin/pwe-guestnat-apply.sh' && \$(stat -c %a '$RTDIR/bin/pwe-guestnat-apply.sh') == 755 ]]"
check "runtime lib installed 644" "[[ -f '$RTDIR/lib/pwe-guestnet-common.sh' && \$(stat -c %a '$RTDIR/lib/pwe-guestnet-common.sh') == 644 ]]"
check "runtime nft template installed" "[[ -f '$RTDIR/templates/pve-wifi-guestnat.nft.tpl' ]]"
check "runtime interfaces template installed" "[[ -f '$RTDIR/templates/interfaces-guests.tpl' ]]"
check "runtime units installed for reference" "[[ -f '$RTDIR/templates/proxmox-wifi-guestnat.service' && -f '$RTDIR/templates/proxmox-wifi-guestdhcp.service' ]]"
check "runtime README installed" "[[ -f '$RTDIR/README-guest-net.md' ]]"
check "no dnsmasq config by default" "[[ ! -e '$TARGET/etc/pve-wifi/dnsmasq-guests.conf' ]]"
check "no guest DHCP unit by default" "[[ ! -e '$TARGET/etc/systemd/system/proxmox-wifi-guestdhcp.service' && ! -L '$WANTS/proxmox-wifi-guestdhcp.service' ]]"
check "no legacy /etc/dnsmasq.d drop-in" "[[ ! -e '$TARGET/etc/dnsmasq.d/pve-wifi-guests.conf' ]]"

# ---------- test 2: idempotent re-apply --------------------------------------
snapshot_tree "$TARGET" >"$TMP/snap1"
bash "$APPLY" --target-root "$TARGET" >/dev/null 2>&1
rc=$?
snapshot_tree "$TARGET" >"$TMP/snap2"
check "second apply exits 0" "[[ $rc -eq 0 ]]"
check "second apply is byte/mode/symlink identical" "cmp -s '$TMP/snap1' '$TMP/snap2'"
check "re-apply single auto line" "[[ \$(grep -c '^auto vmbr100' '$IFACES_T') == 1 ]]"
check "re-apply single bridge block" "[[ \$(grep -c '^# BEGIN Proxmox Wi-Fi Edition guest bridge' '$IFACES_T') == 1 ]]"
check "re-apply single source line" "[[ \$(grep -c 'interfaces\\.d' '$TARGET/etc/network/interfaces') == 1 ]]"

# ---------- test 3: --dhcp dedicated dnsmasq instance -----------------------
bash "$APPLY" --target-root "$TARGET" --dhcp >/dev/null 2>"$TMP/t3.log" \
    && ok "apply --dhcp exits 0" || { bad "apply --dhcp"; cat "$TMP/t3.log"; }
check "DHCP apply warns when dnsmasq absent" "grep -q 'dnsmasq is absent' '$TMP/t3.log'"
DNSMASQ="$TARGET/etc/pve-wifi/dnsmasq-guests.conf"
check "dnsmasq conf exists mode 644" "[[ -f '$DNSMASQ' && \$(stat -c %a '$DNSMASQ') == 644 ]]"
check "dnsmasq marker" "grep -q 'Proxmox Wi-Fi Edition guest DHCP' '$DNSMASQ'"
check "dnsmasq binds bridge" "grep -qx 'interface=vmbr100' '$DNSMASQ'"
check "dnsmasq bind-interfaces" "grep -qx 'bind-interfaces' '$DNSMASQ'"
check "dnsmasq port=0" "grep -qx 'port=0' '$DNSMASQ'"
check "dnsmasq no-resolv/no-hosts" "grep -qx 'no-resolv' '$DNSMASQ' && grep -qx 'no-hosts' '$DNSMASQ'"
check "dnsmasq dhcp-range" "grep -qx 'dhcp-range=10.10.10.100,10.10.10.200,12h' '$DNSMASQ'"
check "dnsmasq config has no host-global leasefile" "! grep -q 'dhcp-leasefile=/var/lib/misc' '$DNSMASQ'"
check "dnsmasq dns option" "grep -qx 'dhcp-option=option:dns-server,192.168.1.1' '$DNSMASQ'"
check "dnsmasq log-dhcp" "grep -qx 'log-dhcp' '$DNSMASQ'"
check "guest.env dhcp=1" "grep -qx 'PWE_GUEST_DHCP=1' '$GUESTENV_T'"
DHCPUNIT="$TARGET/etc/systemd/system/proxmox-wifi-guestdhcp.service"
check "guest DHCP unit installed mode 644" "[[ -f '$DHCPUNIT' && \$(stat -c %a '$DHCPUNIT') == 644 ]]"
check "guest DHCP unit enabled" "[[ -L '$WANTS/proxmox-wifi-guestdhcp.service' && \$(readlink '$WANTS/proxmox-wifi-guestdhcp.service') == ../proxmox-wifi-guestdhcp.service ]]"
check "guest DHCP unit conditions" "grep -qx 'ConditionPathExists=/usr/sbin/dnsmasq' '$DHCPUNIT' && grep -qx 'ConditionPathExists=/etc/pve-wifi/guest.env' '$DHCPUNIT' && grep -qx 'ConditionPathExists=/etc/pve-wifi/dnsmasq-guests.conf' '$DHCPUNIT'"
check "guest DHCP unit ordering" "grep -q '^After=.*network-online.target' '$DHCPUNIT' && grep -q '^After=.*networking.service' '$DHCPUNIT' && grep -q '^After=.*proxmox-wifi-guestnat.service' '$DHCPUNIT'"
check "guest DHCP unit isolated conf-file/runtime leasefile" "grep -qx 'ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --conf-file=/etc/pve-wifi/dnsmasq-guests.conf --pid-file=/run/proxmox-wifi-guestdhcp/dnsmasq.pid --dhcp-leasefile=/run/proxmox-wifi-guestdhcp/dnsmasq.leases --log-facility=-' '$DHCPUNIT'"
check "guest DHCP unit unprivileged with minimal caps" "grep -qx 'User=dnsmasq' '$DHCPUNIT' && grep -qx 'Group=nogroup' '$DHCPUNIT' && grep -qx 'RuntimeDirectory=proxmox-wifi-guestdhcp' '$DHCPUNIT' && grep -qx 'RuntimeDirectoryMode=0750' '$DHCPUNIT' && grep -qx 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN' '$DHCPUNIT' && grep -qx 'AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN' '$DHCPUNIT' && grep -qx 'NoNewPrivileges=true' '$DHCPUNIT'"
check "no /etc/dnsmasq.d drop-in written" "[[ ! -e '$TARGET/etc/dnsmasq.d' ]]"
snapshot_tree "$TARGET" >"$TMP/snap-dhcp1"
bash "$APPLY" --target-root "$TARGET" --dhcp >/dev/null 2>&1
snapshot_tree "$TARGET" >"$TMP/snap-dhcp2"
check "--dhcp re-apply is byte/mode/symlink identical" "cmp -s '$TMP/snap-dhcp1' '$TMP/snap-dhcp2'"

# dnsmasq installed in fake dpkg database is detected (unit stays enabled).
cat >"$TARGET/var/lib/dpkg/status" <<'EOF'
Package: dnsmasq-base
Status: install ok installed
Version: 2.91-1+deb13u2

EOF
bash "$APPLY" --target-root "$TARGET" --dhcp >/dev/null 2>"$TMP/t3b.log"
check "dnsmasq installed on target detected" "grep -q 'dnsmasq detected on target' '$TMP/t3b.log'"
check "dnsmasq installed target no absent warning" "! grep -q 'dnsmasq is absent' '$TMP/t3b.log'"
rm -f "$TARGET/var/lib/dpkg/status"

# Re-apply static removes only our DHCP config/unit and leaves NAT unit.
bash "$APPLY" --target-root "$TARGET" >/dev/null 2>&1
check "static re-apply removes guest DHCP config" "[[ ! -e '$DNSMASQ' ]]"
check "static re-apply removes guest DHCP unit/symlink" "[[ ! -e '$DHCPUNIT' && ! -L '$WANTS/proxmox-wifi-guestdhcp.service' ]]"
check "static re-apply keeps guest NAT unit" "[[ -f '$NATUNIT' && -L '$WANTS/proxmox-wifi-guestnat.service' ]]"
check "static re-apply guest.env dhcp=0" "grep -qx 'PWE_GUEST_DHCP=0' '$GUESTENV_T'"

# ---------- test 4: custom CIDR/bridge/uplink/dns + DHCP ranges -------------
T2="$TMP/target2"
new_target "$T2"
bash "$APPLY" --target-root "$T2" --bridge vmbr50 --cidr 10.77.0.0/24 \
    --uplink wlan0 --dns 9.9.9.9 >/dev/null 2>"$TMP/t4.log" \
    && ok "custom apply exits 0" || { bad "custom apply"; cat "$TMP/t4.log"; }
check "custom bridge stanza in main interfaces" "grep -qx 'iface vmbr50 inet static' '$T2/etc/network/interfaces'"
check "custom host ip derived" "grep -qx '	address 10.77.0.1/24' '$T2/etc/network/interfaces'"
check "custom guest.env bridge" "grep -qx 'PWE_GUEST_BRIDGE=vmbr50' '$T2/etc/pve-wifi/guest.env'"
check "custom guest.env cidr" "grep -qx 'PWE_GUEST_CIDR=10.77.0.0/24' '$T2/etc/pve-wifi/guest.env'"
check "custom guest.env uplink pin" "grep -qx 'PWE_GUEST_UPLINK=wlan0' '$T2/etc/pve-wifi/guest.env'"
check "custom guest.env dns" "grep -qx 'PWE_GUEST_DNS=9.9.9.9' '$T2/etc/pve-wifi/guest.env'"
check "custom default DHCP range" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.77.0.100-10.77.0.200' '$T2/etc/pve-wifi/guest.env'"

new_target "$T2"
bash "$APPLY" --target-root "$T2" --cidr 10.20.0.0/25 --dhcp >/dev/null 2>&1
check "/25 DHCP range capped at usable last host" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.20.0.100-10.20.0.126' '$T2/etc/pve-wifi/guest.env'"
new_target "$T2"
bash "$APPLY" --target-root "$T2" --cidr 10.30.0.0/30 --dhcp >/dev/null 2>&1
check "/30 DHCP range single usable guest" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.30.0.2-10.30.0.2' '$T2/etc/pve-wifi/guest.env'"
new_target "$T2"
bash "$APPLY" --target-root "$T2" --cidr 10.40.0.0/26 --dhcp >/dev/null 2>&1
check "/26 DHCP range derived inside subnet" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.40.0.2-10.40.0.62' '$T2/etc/pve-wifi/guest.env'"

new_target "$T2"
bash "$APPLY" --target-root "$T2" --host-ip 10.10.10.50 --dhcp >/dev/null 2>&1
check "custom host-ip applied" "grep -qx '	address 10.10.10.50/24' '$T2/etc/network/interfaces'"
check "DHCP range avoids custom host ip" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.10.10.100-10.10.10.200' '$T2/etc/pve-wifi/guest.env'"
new_target "$T2"
bash "$APPLY" --target-root "$T2" --host-ip 10.10.10.150 --dhcp >/dev/null 2>&1
check "DHCP range shifts when host ip inside default range" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.10.10.151-10.10.10.251' '$T2/etc/pve-wifi/guest.env'"
new_target "$T2"
bash "$APPLY" --target-root "$T2" --cidr 10.55.0.0/24 --dhcp-range 10.55.0.60-10.55.0.90 --dhcp-lease 30m --dhcp >/dev/null 2>&1
check "custom DHCP range/lease applied" "grep -qx 'PWE_GUEST_DHCP_RANGE=10.55.0.60-10.55.0.90' '$T2/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_DHCP_LEASE=30m' '$T2/etc/pve-wifi/guest.env' && grep -qx 'dhcp-range=10.55.0.60,10.55.0.90,30m' '$T2/etc/pve-wifi/dnsmasq-guests.conf'"

# ---------- test 5: DNS fallback ordering ------------------------------------
new_target "$T2"
: >"$T2/etc/resolv.conf"
mkdir -p "$T2/etc/pve-wifi"
cat >"$T2/etc/pve-wifi/host.env" <<'EOF'
PWE_WIFI_ROLE=uplink
PWE_WIFI_IFACE=wlan0
PWE_WIFI_KERNEL_NAME=wlan0
PWE_WIFI_DNS='10.20.30.40,8.8.8.8'
PWE_WIFI_GATEWAY=10.20.30.1
EOF
bash "$APPLY" --target-root "$T2" --dhcp >/dev/null 2>"$TMP/t5a.log"
check "DNS fallback uses host.env Wi-Fi DNS" "grep -qx 'PWE_GUEST_DNS=10.20.30.40' '$T2/etc/pve-wifi/guest.env' && grep -qx 'dhcp-option=option:dns-server,10.20.30.40' '$T2/etc/pve-wifi/dnsmasq-guests.conf'"

new_target "$T2"
: >"$T2/etc/resolv.conf"
bash "$APPLY" --target-root "$T2" --dhcp >/dev/null 2>"$TMP/t5b.log"
check "DNS fallback 1.1.1.1 with warning when none known" "grep -qx 'PWE_GUEST_DNS=1.1.1.1' '$T2/etc/pve-wifi/guest.env' && grep -q 'guest DHCP will advertise 1.1.1.1' '$TMP/t5b.log'"

new_target "$T2"
bash "$APPLY" --target-root "$T2" --dhcp --dns 8.8.4.4 >/dev/null 2>&1
check "explicit --dns overrides resolv.conf" "grep -qx 'PWE_GUEST_DNS=8.8.4.4' '$T2/etc/pve-wifi/guest.env' && grep -qx 'dhcp-option=option:dns-server,8.8.4.4' '$T2/etc/pve-wifi/dnsmasq-guests.conf'"

# ---------- test 6: validation failures (no target mutation) ----------------
new_target "$T2"
snapshot_tree "$T2" >"$TMP/val-snap"
expect_fail() { # <label> <args...>
    local label=$1; shift
    local before after rc
    before=$(sha256sum "$T2/etc/network/interfaces" "$T2/etc/network/interfaces.d"/* 2>/dev/null | sha256sum | cut -d' ' -f1)
    bash "$APPLY" --target-root "$T2" "$@" >/dev/null 2>"$TMP/val.log"
    rc=$?
    after=$(sha256sum "$T2/etc/network/interfaces" "$T2/etc/network/interfaces.d"/* 2>/dev/null | sha256sum | cut -d' ' -f1)
    if [[ $rc -ne 0 && "$before" == "$after" ]] &&
        ! grep -q 'BEGIN Proxmox Wi-Fi Edition guest bridge' "$T2/etc/network/interfaces"; then
        ok "$label rejected without writes"
    else
        bad "$label rejected without writes (rc=$rc)"
        cat "$TMP/val.log" >&2
    fi
}
expect_fail "invalid bridge char" --bridge "bad'name"
expect_fail "invalid bridge lo" --bridge lo
expect_fail "invalid CIDR /33" --cidr 10.0.0.0/33
expect_fail "invalid CIDR /31" --cidr 10.0.0.0/31
expect_fail "invalid CIDR address" --cidr 999.1.1.1/24
expect_fail "invalid host-ip value" --host-ip 999.1.1.1
expect_fail "host-ip outside CIDR" --cidr 10.10.10.0/24 --host-ip 10.10.11.1
expect_fail "host-ip network address" --cidr 10.10.10.0/24 --host-ip 10.10.10.0
expect_fail "host-ip broadcast address" --cidr 10.10.10.0/24 --host-ip 10.10.10.255
expect_fail "invalid uplink" --uplink 'bad iface'
expect_fail "uplink equals bridge" --uplink vmbr100
expect_fail "invalid lease zero" --dhcp --dhcp-lease 0h
expect_fail "invalid lease unit" --dhcp --dhcp-lease 12x
expect_fail "invalid dns" --dns 999.1.1.1
expect_fail "DHCP range outside CIDR" --dhcp --dhcp-range 10.99.0.10-10.99.0.20
expect_fail "DHCP range reversed" --dhcp --dhcp-range 10.10.10.200-10.10.10.100
expect_fail "DHCP range includes host" --dhcp --dhcp-range 10.10.10.1-10.10.10.20
expect_fail "DHCP range includes broadcast" --dhcp --dhcp-range 10.10.10.200-10.10.10.255
expect_fail "DHCP range malformed" --dhcp --dhcp-range not-a-range
expect_fail "DHCP range equals host only" --dhcp --dhcp-range 10.10.10.1-10.10.10.1
check "validation failures left target snapshot unchanged" "cmp -s '$TMP/val-snap' <(snapshot_tree '$T2')"

# ---------- test 7: conflicts fail closed ------------------------------------
T3="$TMP/target3"
new_target "$T3"
cat >"$T3/etc/network/interfaces" <<'EOF'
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

source /etc/network/interfaces.d/*
EOF
snapshot_tree "$T3" >"$TMP/conf-snap"
bash "$APPLY" --target-root "$T3" --bridge vmbr0 >/dev/null 2>"$TMP/conf1.log"
rc=$?
check "bridge colliding with existing vmbr0 fails" "[[ $rc -ne 0 ]] && grep -q 'already defined' '$TMP/conf1.log'"
check "bridge-collision failure leaves target untouched" "cmp -s '$TMP/conf-snap' <(snapshot_tree '$T3')"

# existing interfaces.d stanza conflict
printf 'auto vmbr200\niface vmbr200 inet static\n\taddress 10.200.0.1/24\n' >"$T3/etc/network/interfaces.d/other"
snapshot_tree "$T3" >"$TMP/conf-snap2"
bash "$APPLY" --target-root "$T3" --bridge vmbr200 >/dev/null 2>"$TMP/conf2.log"
rc=$?
check "bridge colliding with interfaces.d stanza fails" "[[ $rc -ne 0 ]] && grep -q 'already defined' '$TMP/conf2.log'"
check "interfaces.d collision leaves target untouched" "cmp -s '$TMP/conf-snap2' <(snapshot_tree '$T3')"
rm -f "$T3/etc/network/interfaces.d/other"

# Wi-Fi bridged (stock PVE vmbr0 over wlan0) must fail closed.
new_target "$T3"
cat >"$T3/etc/network/interfaces" <<'EOF'
auto lo
iface lo inet loopback

iface wlan0 inet manual

auto vmbr0
iface vmbr0 inet static
	address 192.168.1.20/24
	gateway 192.168.1.1
	bridge-ports wlan0
	bridge-stp off
	bridge-fd 0

source /etc/network/interfaces.d/*
EOF
snapshot_tree "$T3" >"$TMP/conf-snap3"
bash "$APPLY" --target-root "$T3" >/dev/null 2>"$TMP/conf3.log"
rc=$?
check "bridge over wlan0 detected and rejected" "[[ $rc -ne 0 ]] && grep -q 'bridge with a Wi-Fi interface' '$TMP/conf3.log'"
check "Wi-Fi-bridge rejection leaves target untouched" "cmp -s '$TMP/conf-snap3' <(snapshot_tree '$T3')"

# host.env kernel name used to detect bridged Wi-Fi even if name is not wl*.
cat >"$T3/etc/network/interfaces" <<'EOF'
auto lo
iface lo inet loopback

iface wlp0s1 inet manual

auto vmbr0
iface vmbr0 inet static
	address 192.168.1.20/24
	bridge-ports wlp0s1
	source /etc/network/interfaces.d/*
EOF
mkdir -p "$T3/etc/pve-wifi"
cat >"$T3/etc/pve-wifi/host.env" <<'EOF'
PWE_WIFI_ROLE=mngmt
PWE_WIFI_IFACE=wlan0
PWE_WIFI_KERNEL_NAME=wlp0s1
EOF
bash "$APPLY" --target-root "$T3" >/dev/null 2>"$TMP/conf4.log"
rc=$?
check "host.env Wi-Fi kernel name in bridge rejected" "[[ $rc -ne 0 ]] && grep -q 'bridge with a Wi-Fi interface' '$TMP/conf4.log'"

# user-owned files at owned paths fail closed.
new_target "$T3"
mkdir -p "$T3/etc/network/interfaces.d"
printf 'user dropin\n' >"$T3/etc/network/interfaces.d/zz-proxmox-wifi-guests"
snapshot_tree "$T3" >"$TMP/conf-snap4"
bash "$APPLY" --target-root "$T3" >/dev/null 2>"$TMP/conf5.log"
rc=$?
check "user-owned dropin path refused" "[[ $rc -ne 0 ]] && grep -q 'conflicting guest bridge drop-in' '$TMP/conf5.log'"
check "user-owned dropin unchanged" "cmp -s '$TMP/conf-snap4' <(snapshot_tree '$T3')"

new_target "$T3"
mkdir -p "$T3/etc/sysctl.d"
printf 'net.ipv4.ip_forward=0\n' >"$T3/etc/sysctl.d/90-pve-wifi-guest-nat.conf"
snapshot_tree "$T3" >"$TMP/conf-snap5"
bash "$APPLY" --target-root "$T3" >/dev/null 2>"$TMP/conf6.log"
rc=$?
check "user-owned sysctl path refused" "[[ $rc -ne 0 ]] && grep -q 'conflicting sysctl drop-in' '$TMP/conf6.log'"
check "user-owned sysctl unchanged" "cmp -s '$TMP/conf-snap5' <(snapshot_tree '$T3')"

new_target "$T3"
mkdir -p "$T3/etc/pve-wifi"
printf 'PWE_GUEST_BRIDGE=custom\n' >"$T3/etc/pve-wifi/guest.env"
bash "$APPLY" --target-root "$T3" >/dev/null 2>"$TMP/conf7.log"
rc=$?
check "user-owned guest.env path refused" "[[ $rc -ne 0 ]] && grep -q 'conflicting guest.env metadata' '$TMP/conf7.log'"

new_target "$T3"
printf 'user-owned\n' >"$T3/etc/network/interfaces.d/zz-proxmox-wifi-guests"
# (dropin conflict tested above; here test dnsmasq config conflict with --dhcp)
rm -f "$T3/etc/network/interfaces.d/zz-proxmox-wifi-guests"
mkdir -p "$T3/etc/pve-wifi"
printf 'interface=other\n' >"$T3/etc/pve-wifi/dnsmasq-guests.conf"
bash "$APPLY" --target-root "$T3" --dhcp >/dev/null 2>"$TMP/conf8.log"
rc=$?
check "user-owned dnsmasq config path refused with --dhcp" "[[ $rc -ne 0 ]] && grep -q 'conflicting guest DHCP config' '$TMP/conf8.log'"

# ---------- test 8: interfaces source-line handling --------------------------
new_target "$T3"
printf 'auto lo\niface lo inet loopback' >"$T3/etc/network/interfaces"  # no trailing newline, no source
chmod 600 "$T3/etc/network/interfaces"
bash "$APPLY" --target-root "$T3" >/dev/null 2>&1
check "source line appended with newline when missing" "grep -qx 'source /etc/network/interfaces.d/\\*' '$T3/etc/network/interfaces' && grep -qx 'iface lo inet loopback' '$T3/etc/network/interfaces'"
check "interfaces mode preserved on append" "[[ \$(stat -c %a '$T3/etc/network/interfaces') == 600 ]]"
bash "$APPLY" --target-root "$T3" >/dev/null 2>&1
check "source line not duplicated on re-apply" "[[ \$(grep -c '^source /etc/network/interfaces.d/\\*' '$T3/etc/network/interfaces') == 1 ]]"

new_target "$T3"
printf 'auto lo\niface lo inet loopback\nsource-directory /etc/network/interfaces.d\n' >"$T3/etc/network/interfaces"
bash "$APPLY" --target-root "$T3" >/dev/null 2>&1
check "source-directory recognized without appending source" "! grep -q '^source /etc/network/interfaces.d/\\*' '$T3/etc/network/interfaces'"

# ---------- test 9: runtime nft path -----------------------------------------
reset_stubs
cat >"$GUESTENV" <<'EOF'
PWE_GUEST_SCHEMA=1
PWE_GUEST_BRIDGE=vmbr100
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_HOST_IP=10.10.10.1
PWE_GUEST_DHCP=0
PWE_GUEST_NFT_TABLE=pve-wifi-nat
PWE_GUEST_UPLINK=
EOF
bash "$RT" start >/dev/null 2>"$TMP/rt1.log" \
    && ok "runtime start exits 0 (nft)" || { bad "runtime start"; cat "$TMP/rt1.log"; }
check "nft -f invoked" "grep -q '^nft -f -' '$PWE_STUB_NFT_CAPTURE.log'"
check "nft masquerade present" "grep -q 'masquerade' '$PWE_STUB_NFT_CAPTURE'"
check "nft iifname bridge" "grep -q 'iifname \"vmbr100\"' '$PWE_STUB_NFT_CAPTURE'"
check "nft oifname != bridge" "grep -q 'oifname != \"vmbr100\"' '$PWE_STUB_NFT_CAPTURE'"
check "nft table inet" "grep -q 'table inet pve-wifi-nat' '$PWE_STUB_NFT_CAPTURE'"
check "nft no uplink pin (auto)" "! grep -q 'oifname \"wlan0\"' '$PWE_STUB_NFT_CAPTURE'"
check "nft forward chain policy accept" "grep -q 'hook forward priority filter; policy accept' '$PWE_STUB_NFT_CAPTURE'"
check "nft postrouting srcnat" "grep -q 'hook postrouting priority srcnat; policy accept' '$PWE_STUB_NFT_CAPTURE'"
check "nft forward guest accept rule" "grep -q 'iifname \"vmbr100\" oifname != \"vmbr100\" counter accept' '$PWE_STUB_NFT_CAPTURE'"
check "nft forward return rule" "grep -q 'oifname \"vmbr100\" iifname != \"vmbr100\" ct state established,related counter accept' '$PWE_STUB_NFT_CAPTURE'"
check "nft delete before rebuild" "grep -q 'nft delete table inet pve-wifi-nat' '$PWE_STUB_NFT_CAPTURE.log'"
check "runtime does not write ip_forward when already 1" "! grep -q 'sysctl -w' '$PWE_STUB_SYSCTL_LOG'"

# ip_forward disabled but writable -> enables it and succeeds.
reset_stubs
printf '0\n' >"$PWE_STUB_SYSCTL_STATE"
bash "$RT" start >/dev/null 2>"$TMP/rt2.log"
rc=$?
check "runtime enables ip_forward when 0 and writable" "[[ $rc -eq 0 && \$(cat '$PWE_STUB_SYSCTL_STATE') == 1 ]]"
check "runtime warns about enabling ip_forward" "grep -q 'net.ipv4.ip_forward=0; enabling' '$TMP/rt2.log'"

# ip_forward disabled and read-only -> start fails.
reset_stubs
printf '0\n' >"$PWE_STUB_SYSCTL_STATE"
PWE_STUB_SYSCTL_RO=1 bash "$RT" start >/dev/null 2>"$TMP/rt3.log"
rc=$?
check "runtime fails when ip_forward cannot be enabled" "[[ $rc -ne 0 ]] && grep -q 'ip_forward is not enabled' '$TMP/rt3.log'"

# no default route yet -> rules load with warning.
reset_stubs
PWE_STUB_NO_DEFAULT=1 bash "$RT" start >/dev/null 2>"$TMP/rt4.log"
rc=$?
check "runtime start without default route succeeds (uplink-agnostic)" "[[ $rc -eq 0 ]] && grep -q 'no default route yet' '$TMP/rt4.log'"
check "runtime rules still uplink-agnostic" "grep -q 'oifname != \"vmbr100\"' '$PWE_STUB_NFT_CAPTURE'"

# bridge missing -> fail.
reset_stubs
PWE_STUB_NO_BRIDGE=1 bash "$RT" start >/dev/null 2>"$TMP/rt5.log"
rc=$?
check "missing bridge fails start" "[[ $rc -ne 0 ]] && grep -q \"bridge 'vmbr100' does not exist\" '$TMP/rt5.log'"

# nft failure -> fail.
reset_stubs
PWE_STUB_NFT_FAIL=1 bash "$RT" start >/dev/null 2>"$TMP/rt6.log"
rc=$?
check "nft load failure fails start" "[[ $rc -ne 0 ]] && grep -q 'nft failed to load' '$TMP/rt6.log'"

# pinned uplink renders oifname match.
reset_stubs
cat >"$GUESTENV" <<'EOF'
PWE_GUEST_SCHEMA=1
PWE_GUEST_BRIDGE=vmbr100
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_HOST_IP=10.10.10.1
PWE_GUEST_DHCP=0
PWE_GUEST_NFT_TABLE=pve-wifi-nat
PWE_GUEST_UPLINK=wlan0
EOF
bash "$RT" start >/dev/null 2>&1
check "pinned uplink in nft ruleset" "grep -q 'oifname \"wlan0\" masquerade' '$PWE_STUB_NFT_CAPTURE'"

# status / stop / reload / bad action / invalid guest.env.
bash "$RT" status >"$TMP/rt-status.out" 2>&1 \
    && ok "status exits 0" || bad "status exits 0"
check "status reports bridge/cidr/uplink/ip_forward/nft table" "grep -q 'guest bridge : vmbr100  cidr=10.10.10.0/24' '$TMP/rt-status.out' && grep -q 'uplink pin   : wlan0' '$TMP/rt-status.out' && grep -q 'ip_forward   : 1' '$TMP/rt-status.out' && grep -q 'table inet pve-wifi-nat' '$TMP/rt-status.out'"
reset_stubs
bash "$RT" reload >/dev/null 2>&1
check "reload stops then starts" "grep -q 'nft delete table inet pve-wifi-nat' '$PWE_STUB_NFT_CAPTURE.log' && grep -q 'nft -f -' '$PWE_STUB_NFT_CAPTURE.log' && grep -q 'table inet pve-wifi-nat' '$PWE_STUB_NFT_CAPTURE'"
bash "$RT" stop >/dev/null 2>&1
check "stop deletes table" "grep -q 'nft delete table inet pve-wifi-nat' '$PWE_STUB_NFT_CAPTURE.log'"
bash "$RT" bogus >/dev/null 2>&1
check "bad action rejected" "[[ $? -ne 0 ]]"

rm -f "$GUESTENV"
bash "$RT" start >/dev/null 2>&1
check "start without guest.env exits 0 (no-op)" "[[ $? -eq 0 ]]"

cat >"$GUESTENV" <<'EOF'
PWE_GUEST_BRIDGE="bad bridge"
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_NFT_TABLE=pve-wifi-nat
PWE_GUEST_UPLINK=
EOF
bash "$RT" start >/dev/null 2>&1
check "invalid bridge in guest.env fails" "[[ $? -ne 0 ]]"
cat >"$GUESTENV" <<'EOF'
PWE_GUEST_BRIDGE=vmbr100
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_NFT_TABLE="bad table; flush ruleset"
PWE_GUEST_UPLINK=
EOF
bash "$RT" start >/dev/null 2>&1
check "invalid nft table name in guest.env fails" "[[ $? -ne 0 ]]"
cat >"$GUESTENV" <<'EOF'
PWE_GUEST_BRIDGE=vmbr100
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_NFT_TABLE=pve-wifi-nat
PWE_GUEST_UPLINK=vmbr100
EOF
bash "$RT" start >/dev/null 2>&1
check "uplink equal to bridge in guest.env fails" "[[ $? -ne 0 ]]"

# ---------- test 10: runtime iptables fallback (stateful stub) ---------------
reset_stubs
cat >"$GUESTENV" <<'EOF'
PWE_GUEST_BRIDGE=vmbr100
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_NFT_TABLE=pve-wifi-nat
PWE_GUEST_UPLINK=
EOF
export PWE_GN_NFT=/nonexistent-nft
bash "$RT" start >/dev/null 2>"$TMP/ipt1.log"
rc=$?
check "iptables fallback start exits 0" "[[ $rc -eq 0 ]]"
check "iptables masquerade added untagged egress (auto)" "grep -q 'nat	POSTROUTING	-s 10.10.10.0/24 -m comment --comment pwe-wifi-guest-nat -j MASQUERADE' '$PWE_STUB_IPT_STATE' && ! grep -q 'MASQUERADE.*-o ' '$PWE_STUB_IPT_STATE'"
check "iptables forward in rule added" "grep -q 'filter	FORWARD	-i vmbr100 -m comment --comment pwe-wifi-guest-nat -j ACCEPT' '$PWE_STUB_IPT_STATE'"
check "iptables forward return rule added" "grep -q 'filter	FORWARD	-o vmbr100 -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment pwe-wifi-guest-nat -j ACCEPT' '$PWE_STUB_IPT_STATE'"
check "iptables nat -t used" "grep -q 'iptables -t nat' '$PWE_STUB_IPT_LOG'"
check "iptables comment tag used" "grep -q 'pwe-wifi-guest-nat' '$PWE_STUB_IPT_LOG'"
state_lines=$(grep -c . "$PWE_STUB_IPT_STATE")
bash "$RT" start >/dev/null 2>&1
check "second iptables start adds no duplicates" "[[ \$(grep -c . '$PWE_STUB_IPT_STATE') == '$state_lines' ]]"
check "iptables check before add (second run uses -C)" "grep -q 'iptables -t nat -C POSTROUTING' '$PWE_STUB_IPT_LOG' && grep -q 'iptables -C FORWARD' '$PWE_STUB_IPT_LOG'"
bash "$RT" stop >/dev/null 2>&1
check "iptables stop removes all tagged rules" "[[ ! -s '$PWE_STUB_IPT_STATE' ]]"
bash "$RT" stop >/dev/null 2>&1
check "second iptables stop is idempotent" "[[ $? -eq 0 ]]"
state_lines=$(grep -c . "$PWE_STUB_IPT_STATE")
# pinned uplink rule shape
cat >"$GUESTENV" <<'EOF'
PWE_GUEST_BRIDGE=vmbr100
PWE_GUEST_CIDR=10.10.10.0/24
PWE_GUEST_NFT_TABLE=pve-wifi-nat
PWE_GUEST_UPLINK=wlan0
EOF
bash "$RT" start >/dev/null 2>&1
check "iptables pinned uplink rule has -o wlan0" "grep -q 'POSTROUTING	-s 10.10.10.0/24 -o wlan0 -m comment --comment pwe-wifi-guest-nat -j MASQUERADE' '$PWE_STUB_IPT_STATE'"
bash "$RT" stop >/dev/null 2>&1
check "iptables stop removes pinned rule" "[[ ! -s '$PWE_STUB_IPT_STATE' ]]"
bash "$RT" status >/dev/null 2>&1 \
    && ok "iptables fallback status exits 0" || bad "iptables fallback status exits 0"
unset PWE_GN_NFT
export PWE_GN_NFT=nft

# ---------- test 11: --remove teardown ---------------------------------------
T4="$TMP/target4"
new_target "$T4"
bash "$APPLY" --target-root "$T4" --dhcp >/dev/null 2>&1
# host-net/T6 files that must survive.
mkdir -p "$T4/usr/local/lib/proxmox-wifi/bin" "$T4/usr/local/lib/proxmox-wifi/lib" "$T4/usr/local/lib/proxmox-wifi/templates"
printf 'hostnet\n' >"$T4/usr/local/lib/proxmox-wifi/bin/pwe-host-net-apply.sh"
printf 'hostnet lib\n' >"$T4/usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh"
printf 'hostnet tpl\n' >"$T4/usr/local/lib/proxmox-wifi/templates/interfaces-wifi.tpl"
printf 'host env\n' >"$T4/etc/pve-wifi/host.env"
printf 'host wifi dropin\n' >"$T4/etc/network/interfaces.d/zz-proxmox-wifi"
bash "$APPLY" --target-root "$T4" --remove >/dev/null 2>"$TMP/rm1.log"
rc=$?
check "--remove exits 0" "[[ $rc -eq 0 ]]"
check "legacy dropin removed" "[[ ! -e '$T4/etc/network/interfaces.d/zz-proxmox-wifi-guests' ]]"
check "bridge block removed from main interfaces" "! grep -q 'iface vmbr100\|BEGIN Proxmox Wi-Fi Edition guest bridge' '$T4/etc/network/interfaces'"
check "sysctl removed" "[[ ! -e '$T4/etc/sysctl.d/90-pve-wifi-guest-nat.conf' ]]"
check "guest.env removed" "[[ ! -e '$T4/etc/pve-wifi/guest.env' ]]"
check "dnsmasq conf removed" "[[ ! -e '$T4/etc/pve-wifi/dnsmasq-guests.conf' ]]"
check "guest NAT unit removed" "[[ ! -e '$T4/etc/systemd/system/proxmox-wifi-guestnat.service' ]]"
check "guest DHCP unit removed" "[[ ! -e '$T4/etc/systemd/system/proxmox-wifi-guestdhcp.service' ]]"
check "wants symlinks removed" "[[ ! -L '$T4/etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestnat.service' && ! -L '$T4/etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestdhcp.service' ]]"
check "guestnat runtime bin removed" "[[ ! -e '$T4/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh' ]]"
check "guestnet runtime lib removed" "[[ ! -e '$T4/usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh' ]]"
check "guest runtime templates removed" "[[ ! -e '$T4/usr/local/lib/proxmox-wifi/templates/pve-wifi-guestnat.nft.tpl' && ! -e '$T4/usr/local/lib/proxmox-wifi/templates/dnsmasq-pve-wifi-guests.conf.tpl' && ! -e '$T4/usr/local/lib/proxmox-wifi/templates/proxmox-wifi-guestdhcp.service' ]]"
check "guest README removed" "[[ ! -e '$T4/usr/local/lib/proxmox-wifi/README-guest-net.md' ]]"
check "host-net files preserved" "[[ -f '$T4/usr/local/lib/proxmox-wifi/bin/pwe-host-net-apply.sh' && -f '$T4/usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh' && -f '$T4/usr/local/lib/proxmox-wifi/templates/interfaces-wifi.tpl' ]]"
check "host.env preserved" "grep -qx 'host env' '$T4/etc/pve-wifi/host.env'"
check "host Wi-Fi dropin preserved" "grep -qx 'host wifi dropin' '$T4/etc/network/interfaces.d/zz-proxmox-wifi'"
check "interfaces source line kept" "grep -q 'source /etc/network/interfaces.d' '$T4/etc/network/interfaces'"
check "interfaces.d dir preserved" "[[ -d '$T4/etc/network/interfaces.d' ]]"
bash "$APPLY" --target-root "$T4" --remove >/dev/null 2>&1
check "second --remove is idempotent" "[[ $? -eq 0 ]]"
rm -f "$T4/etc/network/interfaces"
bash "$APPLY" --target-root "$T4" --remove >/dev/null 2>&1
check "--remove works without /etc/network/interfaces" "[[ $? -eq 0 ]]"

# ---------- test 12: live env without /dev/fd (T9 F1 regression) --------------
# The live initrd mounts devtmpfs over /dev, hiding /dev/fd; the installer
# target hook runs pwe-guest-net-apply.sh there. Re-run apply in a mount
# namespace with /dev/fd absent, including the bridge-ports Wi-Fi scanner.
T5="$TMP/target5"
new_target "$T5"
cat >"$T5/etc/network/interfaces" <<'EOF'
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

auto wlan0
iface wlan0 inet dhcp

source /etc/network/interfaces.d/*
EOF
printf 'nameserver 192.168.1.1\n' >"$T5/etc/resolv.conf"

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
run_without_dev_fd() { # <target> [apply args...]
    local target=$1
    shift
    if [[ "$UNSHARE_MODE" == user ]]; then
        unshare -rm bash "$TMP/run-without-dev-fd.sh" bash "$APPLY" --target-root "$target" "$@" 2>&1
    else
        unshare -m bash "$TMP/run-without-dev-fd.sh" bash "$APPLY" --target-root "$target" "$@" 2>&1
    fi
}
if [[ -n "$UNSHARE_MODE" ]]; then
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_OUT=''
    FD_RC=125
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_OUT=$(run_without_dev_fd "$T5" --dhcp)
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_RC=$?
    check "F1: namespace observes /dev/fd absent (live initrd layout)" '[[ "$FD_OUT" == *dev-fd-absent* ]]'
    check "F1: apply exits 0 without /dev/fd" "[[ $FD_RC -eq 0 ]]"
    check "F1: apply without /dev/fd writes bridge stanza to main interfaces" "grep -qx '	bridge-ports none' '$T5/etc/network/interfaces' && grep -qx '	address 10.10.10.1/24' '$T5/etc/network/interfaces' && [[ ! -e '$T5/etc/network/interfaces.d/zz-proxmox-wifi-guests' ]]"
    check "F1: apply without /dev/fd writes guest.env with DHCP/DNS" "grep -qx 'PWE_GUEST_BRIDGE=vmbr100' '$T5/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_DHCP=1' '$T5/etc/pve-wifi/guest.env' && grep -qx 'PWE_GUEST_DNS=192.168.1.1' '$T5/etc/pve-wifi/guest.env'"
    check "F1: apply without /dev/fd writes sysctl, dnsmasq config and units" "grep -qx 'net.ipv4.ip_forward=1' '$T5/etc/sysctl.d/90-pve-wifi-guest-nat.conf' && [[ -f '$T5/etc/pve-wifi/dnsmasq-guests.conf' && -f '$T5/etc/systemd/system/proxmox-wifi-guestnat.service' && -f '$T5/etc/systemd/system/proxmox-wifi-guestdhcp.service' ]]"
    check "F1: apply without /dev/fd preserves Ethernet bridge stanza" "grep -qx '	bridge-ports eth0' '$T5/etc/network/interfaces' && [[ \$(grep -c '^source /etc/network/interfaces.d/\\*$' '$T5/etc/network/interfaces') -eq 1 ]]"
    check "F1: apply without /dev/fd installs runtime payload" "[[ -x '$T5/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh' && -f '$T5/usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh' && -f '$T5/usr/local/lib/proxmox-wifi/templates/pve-wifi-guestnat.nft.tpl' ]]"

    # Negative: a Wi-Fi port in bridge-ports must still be detected/rejected
    # when /dev/fd is absent (the scanner is the F1-affected code path).
    T6="$TMP/target6"
    new_target "$T6"
    cat >"$T6/etc/network/interfaces" <<'EOF'
auto lo
iface lo inet loopback

iface wlan0 inet manual

auto vmbr0
iface vmbr0 inet static
	address 192.168.1.20/24
	bridge-ports wlan0
	bridge-stp off
	bridge-fd 0

source /etc/network/interfaces.d/*
EOF
    snapshot_tree "$T6" >"$TMP/fd-conflict-snap"
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_NEG_OUT=''
    FD_NEG_RC=125
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_NEG_OUT=$(run_without_dev_fd "$T6")
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_NEG_RC=$?
    check "F1: Wi-Fi bridge rejection works without /dev/fd" '[[ "$FD_NEG_OUT" == *dev-fd-absent* ]] && [[ "$FD_NEG_OUT" == *"bridge with a Wi-Fi interface"* ]]'
    check "F1: Wi-Fi bridge rejection exits non-zero without /dev/fd" "[[ $FD_NEG_RC -ne 0 ]]"
    check "F1: Wi-Fi bridge rejection leaves target untouched without /dev/fd" "cmp -s '$TMP/fd-conflict-snap' <(snapshot_tree '$T6')"

    # Non-wl* Wi-Fi name from host.env PWE_WIFI_KERNEL_NAME must also be found.
    cat >"$T6/etc/network/interfaces" <<'EOF'
auto lo
iface lo inet loopback

iface wlp0s1 inet manual

auto vmbr0
iface vmbr0 inet static
	address 192.168.1.20/24
	bridge-ports wlp0s1
	bridge-stp off
	bridge-fd 0

source /etc/network/interfaces.d/*
EOF
    mkdir -p "$T6/etc/pve-wifi"
    cat >"$T6/etc/pve-wifi/host.env" <<'EOF'
PWE_WIFI_ROLE=mngmt
PWE_WIFI_IFACE=wlan0
PWE_WIFI_KERNEL_NAME=wlp0s1
EOF
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_KERN_OUT=''
    FD_KERN_RC=125
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_KERN_OUT=$(run_without_dev_fd "$T6")
    # shellcheck disable=SC2034 # consumed by eval-based check()
    FD_KERN_RC=$?
    check "F1: host.env kernel-name bridge rejection works without /dev/fd" '[[ "$FD_KERN_OUT" == *dev-fd-absent* ]] && [[ "$FD_KERN_OUT" == *"bridge with a Wi-Fi interface"* ]] && [[ "$FD_KERN_RC" -ne 0 ]]'
else
    skip "guest-net apply with /dev/fd absent (mount namespace unavailable)"
fi

# ---------- summary -------------------------------------------------------------
echo
((SKIP == 0)) || echo "skipped: $SKIP"
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
