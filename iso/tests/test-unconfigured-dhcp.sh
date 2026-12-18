#!/usr/bin/env bash
# Self-contained tests for the T8 live-boot pre-GUI DHCP fix (T9 finding F5):
#   - iso/patches/unconfigured-live-dhcp.patch applies cleanly to the stock
#     unconfigured.sh DHCP sections and yields valid bash
#   - iso/inject-live-dhcp.sh fails closed on non-stock/foreign content,
#     detects an already-patched file and rejects partial patches
#   - the patched DHCP logic probes wired Ethernet links only, skips wireless
#     and non-Ethernet devices, preserves VLAN links, is bounded with
#     `timeout 30`, and never trips the ERR trap on DHCP failure.
# No ISO, root privileges or network access required.

set -u
cd "$(dirname "$0")/.." || exit 1
ISO_DIR=$(pwd)
INJECT="$ISO_DIR/inject-live-dhcp.sh"
PATCH="$ISO_DIR/patches/unconfigured-live-dhcp.patch"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bash -n "$INJECT" 2>/dev/null && ok "bash -n inject-live-dhcp.sh" || bad "bash -n inject-live-dhcp.sh"
check "patch targets usr/sbin/unconfigured.sh" \
    "grep -qx -- '--- a/usr/sbin/unconfigured.sh' '$PATCH' && grep -qx -- '+++ b/usr/sbin/unconfigured.sh' '$PATCH'"

# ---- synthetic stock excerpt containing the exact patched context ----------
make_unconfigured_fixture() { # <path>
    cat >"$1" <<'FIXTURE'
#!/bin/bash

setup_live_vlan_links() {
    local vlan_id=$1 path dev name
    for path in /sys/class/net/*; do
        dev=${path##*/}
        echo "$dev"
    done
}

eject_and_reboot() {
    iso_dev=$(awk '/ iso9660 / {print $1}' /proc/mounts)

    echo "$iso_dev"
}

# HARNESS-BEGIN
if [ "$start_auto" -ne 0 ]; then
    echo "Preparing DHCP as potential source"
fi

# try to get ip config with dhcp
if [ -n "$live_vlan_id" ] && [ -z "$live_vlan_links" ]; then
    echo "Could not set up VLAN $live_vlan_id on any network interface, skipping DHCP."
else
    echo -n "Attempting to get DHCP leases... "
    # shellcheck disable=SC2086 # word splitting of the link list is wanted
    dhclient -v $live_vlan_links
    echo "done"
fi

# start rdnssd in the background first
# HARNESS-END
echo "fixture-end"
FIXTURE
    chmod 755 "$1"
}

FIXDIR="$TMP/fixture"
mkdir -p "$FIXDIR/usr/sbin"
make_unconfigured_fixture "$FIXDIR/usr/sbin/unconfigured.sh"
cp "$FIXDIR/usr/sbin/unconfigured.sh" "$TMP/unconfigured.stock"

# ---- patch applies cleanly and yields valid, marked bash -------------------
( cd "$FIXDIR" && patch -p1 --batch --forward --no-backup-if-mismatch <"$PATCH" >"$TMP/patch.log" 2>&1 )
rc=$?
check "patch applies to stock DHCP context" "[[ $rc -eq 0 ]]"
check "patched fixture passes bash -n" "bash -n '$FIXDIR/usr/sbin/unconfigured.sh' 2>/dev/null"
check "patch marker appears exactly once" \
    "[[ \$(grep -cF '# PWE-WIFI-LIVE-DHCP-V1' '$FIXDIR/usr/sbin/unconfigured.sh') -eq 1 ]]"
check "patched file defines setup_live_wired_links" \
    "grep -qF 'setup_live_wired_links() {' '$FIXDIR/usr/sbin/unconfigured.sh'"
check "patched file has bounded wired-only dhclient call" \
    "grep -qF 'timeout 30 dhclient -v \$live_wired_links || echo' '$FIXDIR/usr/sbin/unconfigured.sh'"
check "patched file removes stock dhclient invocation" \
    "! grep -qF 'dhclient -v \$live_vlan_links' '$FIXDIR/usr/sbin/unconfigured.sh'"
check "other stock lines remain intact" \
    "grep -qF 'echo \"fixture-end\"' '$FIXDIR/usr/sbin/unconfigured.sh' && grep -qF 'eject_and_reboot() {' '$FIXDIR/usr/sbin/unconfigured.sh'"

# Apply patch a second time must fail-forward (already applied), not silently corrupt.
( cd "$FIXDIR" && patch -p1 --batch --forward --dry-run <"$PATCH" >/dev/null 2>&1 )
rc=$?
check "patch is not silently re-applicable after application" "[[ $rc -ne 0 ]]"

# ---- inject-live-dhcp.sh entry points / fail-closed ------------------------
inject_tree() { # <prepare|...> sets fixture tree under $TMP/tree
    rm -rf "$TMP/tree"
    mkdir -p "$TMP/tree/usr/sbin"
}

inject_tree
"$INJECT" "$TMP/no-such-root" >/dev/null 2>&1
rc=$?
check "inject fails on missing installer root" "[[ $rc -ne 0 ]]"

inject_tree
"$INJECT" "$TMP/tree" >/dev/null 2>&1
rc=$?
check "inject fails when unconfigured.sh is missing" "[[ $rc -ne 0 ]]"

# Non-stock content with the right shape must fail closed on the pinned SHA.
inject_tree
make_unconfigured_fixture "$TMP/tree/usr/sbin/unconfigured.sh"
printf '# local modification\n' >>"$TMP/tree/usr/sbin/unconfigured.sh"
before=$(sha256sum "$TMP/tree/usr/sbin/unconfigured.sh" | awk '{print $1}')
"$INJECT" "$TMP/tree" >"$TMP/inject-mismatch.log" 2>&1
rc=$?
check "inject rejects non-stock unconfigured.sh" "[[ $rc -ne 0 ]]"
check "rejected file is byte-identical unchanged" \
    "[[ \$(sha256sum '$TMP/tree/usr/sbin/unconfigured.sh' | awk '{print \$1}') == '$before' ]]"
check "rejected injection leaves no temp files" \
    "[[ -z \"\$(find '$TMP/tree/usr/sbin' -name '.unconfigured.sh.pwe.*' -o -name '*.rej')\" ]]"
check "rejection reports pinned SHA mismatch" \
    "grep -qF 'differs from pinned stock' '$TMP/inject-mismatch.log'"

# Non-executable stock-looking file is rejected before any patching.
inject_tree
make_unconfigured_fixture "$TMP/tree/usr/sbin/unconfigured.sh"
chmod 644 "$TMP/tree/usr/sbin/unconfigured.sh"
"$INJECT" "$TMP/tree" >/dev/null 2>&1
rc=$?
check "inject rejects non-executable unconfigured.sh" "[[ $rc -ne 0 ]]"

# Already-patched file (markers/needles present, valid bash) is idempotent.
inject_tree
cat >"$TMP/tree/usr/sbin/unconfigured.sh" <<'PATCHED'
#!/bin/bash
# PWE-WIFI-LIVE-DHCP-V1
setup_live_wired_links() {
    echo eth0
}
if [ -n "$1" ]; then
    timeout 30 dhclient -v $live_wired_links || echo "DHCP failed or timed out ($?), continuing."
fi
PATCHED
chmod 755 "$TMP/tree/usr/sbin/unconfigured.sh"
before=$(sha256sum "$TMP/tree/usr/sbin/unconfigured.sh" | awk '{print $1}')
"$INJECT" "$TMP/tree" >"$TMP/inject-idem.log" 2>&1
rc=$?
check "already-patched unconfigured.sh succeeds idempotently" "[[ $rc -eq 0 ]]"
check "idempotent run leaves file byte-identical" \
    "[[ \$(sha256sum '$TMP/tree/usr/sbin/unconfigured.sh' | awk '{print \$1}') == '$before' ]]"
check "idempotent run logs already present" "grep -qF 'already present' '$TMP/inject-idem.log'"

# Partial patch (marker but missing helper/timeout) fails closed unchanged.
inject_tree
printf '#!/bin/bash\n# PWE-WIFI-LIVE-DHCP-V1\n' >"$TMP/tree/usr/sbin/unconfigured.sh"
chmod 755 "$TMP/tree/usr/sbin/unconfigured.sh"
before=$(sha256sum "$TMP/tree/usr/sbin/unconfigured.sh" | awk '{print $1}')
"$INJECT" "$TMP/tree" >/dev/null 2>&1
rc=$?
check "partial patch is rejected" "[[ $rc -ne 0 ]]"
check "partial patch file is unchanged" \
    "[[ \$(sha256sum '$TMP/tree/usr/sbin/unconfigured.sh' | awk '{print \$1}') == '$before' ]]"

# Duplicate marker fails closed.
inject_tree
cat >"$TMP/tree/usr/sbin/unconfigured.sh" <<'DUP'
#!/bin/bash
# PWE-WIFI-LIVE-DHCP-V1
setup_live_wired_links() {
    echo eth0
}
timeout 30 dhclient -v $live_wired_links || echo x
# PWE-WIFI-LIVE-DHCP-V1
DUP
chmod 755 "$TMP/tree/usr/sbin/unconfigured.sh"
"$INJECT" "$TMP/tree" >/dev/null 2>&1
rc=$?
check "duplicate live DHCP markers are rejected" "[[ $rc -ne 0 ]]"

# ---- functional tests of the patched DHCP block ----------------------------
# Build a harness from the patched fixture: only setup_live_wired_links() and
# the HARNESS-BEGIN..END DHCP section are extracted, with /sys/class/net
# redirected to a fake sysfs tree.
PATCHED_FIX="$FIXDIR/usr/sbin/unconfigured.sh"
FUNC_SRC="$TMP/wired-func.sh"
awk '/^setup_live_wired_links\(\) \{/{on=1} on{print} on&&/^\}/{exit}' "$PATCHED_FIX" >"$FUNC_SRC"
check "extracted setup_live_wired_links function" "grep -qF 'setup_live_wired_links() {' '$FUNC_SRC' && grep -qF 'phy80211' '$FUNC_SRC'"
awk '/^# HARNESS-BEGIN$/{on=1;next} /^# HARNESS-END$/{on=0} on{print}' "$PATCHED_FIX" >"$TMP/dhcp-block.sh"
check "extracted DHCP block contains patched logic" \
    "grep -qF 'live_wired_links=\$(setup_live_wired_links)' '$TMP/dhcp-block.sh' && grep -qF 'timeout 30 dhclient' '$TMP/dhcp-block.sh'"

MOCK="$TMP/mock"
mkdir -p "$MOCK"
cat >"$MOCK/timeout" <<'EOF'
#!/bin/bash
printf 'timeout %s\n' "$*" >>"$CALLS"
shift
exec "$@"
EOF
cat >"$MOCK/dhclient" <<'EOF'
#!/bin/bash
printf 'dhclient %s\n' "$*" >>"$CALLS"
[ ! -f "$MOCKSTATE/fail" ] || exit 1
exit 0
EOF
chmod 755 "$MOCK/timeout" "$MOCK/dhclient"

make_harness() { # <sysdir> -> writes $TMP/harness.sh
    {
        printf '#!/bin/bash\n'
        printf 'trap '\''echo ERR-TRAPPED; exit 99'\'' ERR\n'
        printf 'start_auto=0\n'
        printf 'live_vlan_id=${LIVE_VLAN_ID:-}\n'
        printf 'live_vlan_links=${LIVE_VLAN_LINKS:-}\n'
        sed "s#/sys/class/net#$1#g" "$FUNC_SRC"
        printf '\n'
        sed "s#/sys/class/net#$1#g" "$TMP/dhcp-block.sh"
        printf '\necho HARNESS-DONE\n'
    } >"$TMP/harness.sh"
    chmod 755 "$TMP/harness.sh"
}

make_sys() { # <dir> ; creates lo/eth0/wlan0/wlan1/hwsim0 defaults
    local d=$1
    rm -rf "$d"
    mkdir -p "$d"
    mkdir -p "$d/lo"; printf '772\n' >"$d/lo/type"
    mkdir -p "$d/eth0"; printf '1\n' >"$d/eth0/type"
    mkdir -p "$d/wlan0/wireless"; printf '1\n' >"$d/wlan0/type"
    mkdir -p "$d/wlan1/phy80211"; printf '1\n' >"$d/wlan1/type"
    mkdir -p "$d/hwsim0"; printf '803\n' >"$d/hwsim0/type"
}

run_harness() { # <sysdir> <callsfile> [extra env assignments...]
    local sysdir=$1 calls=$2
    shift 2
    : >"$calls"
    make_harness "$sysdir"
    env LC_ALL=C PATH="$MOCK:$PATH" CALLS="$calls" MOCKSTATE="$TMP/mockstate" "$@" \
        bash "$TMP/harness.sh" >"$TMP/harness.out" 2>&1
    rc=$?
}

mkdir -p "$TMP/mockstate"
SYS="$TMP/sys"

# 1. Ethernet + wireless + hwsim: only eth0 is probed, bounded by timeout 30.
make_sys "$SYS"
run_harness "$SYS" "$TMP/calls" LIVE_VLAN_ID= LIVE_VLAN_LINKS=
check "wired+wireless run exits 0" "[[ $rc -eq 0 ]]"
check "wired+wireless run completes past DHCP" "grep -qx HARNESS-DONE '$TMP/harness.out'"
check "timeout wraps dhclient with 30s" "grep -qxF 'timeout 30 dhclient -v eth0' '$TMP/calls'"
check "dhclient probes wired interface only" "grep -qxF 'dhclient -v eth0' '$TMP/calls'"
check "dhclient never probes wireless/non-Ethernet/loopback" \
    "! grep -Eq 'wlan0|wlan1|hwsim0|lo([[:space:]]|\$)' '$TMP/calls'"
check "wired path reports attempting leases" "grep -qF 'Attempting to get DHCP leases' '$TMP/harness.out'"

# 2. Wireless-only (Macmini7,1-like): DHCP probe skipped, GUI could start.
rm -rf "$SYS"; mkdir -p "$SYS/lo" "$SYS/wlan0/wireless" "$SYS/hwsim0" "$SYS/wlan1/phy80211"
printf '772\n' >"$SYS/lo/type"; printf '1\n' >"$SYS/wlan0/type"; printf '1\n' >"$SYS/wlan1/type"; printf '803\n' >"$SYS/hwsim0/type"
run_harness "$SYS" "$TMP/calls" LIVE_VLAN_ID= LIVE_VLAN_LINKS=
check "wireless-only run exits 0" "[[ $rc -eq 0 ]]"
check "wireless-only skips DHCP cleanly" "grep -qF 'No wired network interface found, skipping DHCP.' '$TMP/harness.out'"
check "wireless-only invokes neither timeout nor dhclient" "[[ ! -s '$TMP/calls' ]]"
check "wireless-only reaches end of block" "grep -qx HARNESS-DONE '$TMP/harness.out'"

# 3. DHCP failure is non-fatal and does not trip the ERR trap.
make_sys "$SYS"
: >"$TMP/mockstate/fail"
run_harness "$SYS" "$TMP/calls" LIVE_VLAN_ID= LIVE_VLAN_LINKS=
rm -f "$TMP/mockstate/fail"
check "dhclient failure does not abort the boot script" \
    "[[ $rc -eq 0 ]] && grep -qx HARNESS-DONE '$TMP/harness.out' && ! grep -q ERR-TRAPPED '$TMP/harness.out'"
check "dhclient failure is reported as continuing" \
    "grep -qF 'DHCP failed or timed out (1), continuing.' '$TMP/harness.out'"

# 4. Explicit VLAN links are probed instead of undoing the VLAN setup.
make_sys "$SYS"
run_harness "$SYS" "$TMP/calls" LIVE_VLAN_ID=42 LIVE_VLAN_LINKS=live2.42
check "VLAN links are passed to dhclient" "grep -qxF 'dhclient -v live2.42' '$TMP/calls'"
check "VLAN path does not probe extra wired interfaces" "! grep -q ' eth0' '$TMP/calls'"

# 5. VLAN requested but no VLAN link could be created: skip DHCP as stock did.
make_sys "$SYS"
run_harness "$SYS" "$TMP/calls" LIVE_VLAN_ID=42 LIVE_VLAN_LINKS=
check "failed VLAN setup still skips DHCP" \
    "[[ ! -s '$TMP/calls' ]] && grep -qF 'Could not set up VLAN 42' '$TMP/harness.out'"

# 6. Multiple wired interfaces are all passed; non-Ethernet types are excluded.
rm -rf "$SYS"; mkdir -p "$SYS/eth0" "$SYS/eth1" "$SYS/fw0" "$SYS/wlan0/wireless"
printf '1\n' >"$SYS/eth0/type"; printf '1\n' >"$SYS/eth1/type"
printf '24\n' >"$SYS/fw0/type"; printf '1\n' >"$SYS/wlan0/type"
run_harness "$SYS" "$TMP/calls" LIVE_VLAN_ID= LIVE_VLAN_LINKS=
check "all wired interfaces are probed" \
    "grep -qxF 'timeout 30 dhclient -v eth0 eth1' '$TMP/calls'"
check "non-Ethernet and wireless interfaces are excluded" \
    "! grep -Eq 'fw0|wlan0' '$TMP/calls'"

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
