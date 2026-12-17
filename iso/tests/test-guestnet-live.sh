#!/usr/bin/env bash
# Self-contained tests for T7 guest-net live injection
# (iso/inject-guestnet-live.sh). Uses synthetic installer trees; no ISO,
# root, network or hardware required.

set -u
cd "$(dirname "$0")/.." || exit 1
ISO_DIR=$(pwd)
REPO_ROOT=$(cd .. && pwd)
INJECT="$ISO_DIR/inject-guestnet-live.sh"
PAYLOAD_APPLY="$ISO_DIR/payload/pwe-wifi-payload-apply.sh"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bash -n "$INJECT" 2>/dev/null && ok "bash -n inject-guestnet-live.sh" || bad "bash -n inject-guestnet-live.sh"
for f in "$REPO_ROOT"/guest-net/bin/*.sh "$REPO_ROOT"/guest-net/lib/*.sh "$REPO_ROOT"/guest-net/tests/*.sh; do
    bash -n "$f" 2>/dev/null && ok "bash -n ${f#"$REPO_ROOT"/}" || bad "bash -n ${f#"$REPO_ROOT"/}"
done
python3 -B -c 'import ast, sys; [ast.parse(open(p, encoding="utf-8").read(), p) for p in sys.argv[1:]]' \
    "$REPO_ROOT/guest-net/tests/lib/netns_probe.py" \
    "$REPO_ROOT/guest-net/tests/lib/netns_servers.py" >/dev/null 2>&1 \
    && ok "python syntax: guest-net test helpers" || bad "python syntax: guest-net test helpers"

snapshot_tree() {
    (cd "$1" && find . \( -type f -o -type l \) -print0 | sort -z | while IFS= read -r -d '' p; do
        if [[ -L "$p" ]]; then
            printf 'L %s -> %s\n' "$p" "$(readlink "$p")"
        else
            printf 'F %s %s %s\n' "$(stat -c %a "$p")" "$(sha256sum "$p" | cut -d' ' -f1)" "$p"
        fi
    done)
}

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

STALE_T7="$TMP/stale-t7"
make_live_fixture "$STALE_T7"
printf '#!/bin/sh\n# T6 hook only: host-net/bin/pwe-host-net-apply.sh\n' \
    >"$STALE_T7/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
chmod 755 "$STALE_T7/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
out=$("$INJECT" "$STALE_T7" 2>&1)
rc=$?
check "inject fails when payload hook predates T7 guest-net call" "[[ $rc -ne 0 && \"$out\" == *\"lacks the T7 guest-net invocation\"* ]]"
check "stale-payload failure does not install guest-net files" "[[ ! -e '$STALE_T7/usr/share/proxmox-wifi/guest-net' ]]"

STALE_T6="$TMP/stale-t6"
make_live_fixture "$STALE_T6"
printf '#!/bin/sh\n# old hook without host-net invocation\n' \
    >"$STALE_T6/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
chmod 755 "$STALE_T6/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
out=$("$INJECT" "$STALE_T6" 2>&1)
rc=$?
check "inject fails when payload hook predates T6 host-net call" "[[ $rc -ne 0 && \"$out\" == *\"lacks the T6 host-net invocation\"* ]]"
check "pre-T6/payload failure does not install guest-net files" "[[ ! -e '$STALE_T6/usr/share/proxmox-wifi/guest-net' ]]"

LIVE="$TMP/live"
make_live_fixture "$LIVE"
out=$("$INJECT" "$LIVE" 2>&1)
rc=$?
check "inject guest-net into live fixture exits 0" "[[ $rc -eq 0 ]]"
BASE="$LIVE/usr/share/proxmox-wifi/guest-net"
check "apply installed executable" "[[ -x '$BASE/bin/pwe-guest-net-apply.sh' ]]"
check "runtime NAT installed executable" "[[ -x '$BASE/bin/pwe-guestnat-apply.sh' ]]"
check "common lib installed mode 644" "[[ -f '$BASE/lib/pwe-guestnet-common.sh' && \$(stat -c %a '$BASE/lib/pwe-guestnet-common.sh') == 644 ]]"
check "interfaces template installed mode 644" "[[ -f '$BASE/templates/interfaces-guests.tpl' && \$(stat -c %a '$BASE/templates/interfaces-guests.tpl') == 644 ]]"
check "nft template installed" "[[ -f '$BASE/templates/pve-wifi-guestnat.nft.tpl' ]]"
check "NAT unit template installed" "[[ -f '$BASE/templates/proxmox-wifi-guestnat.service' ]]"
check "DHCP unit template installed" "[[ -f '$BASE/templates/proxmox-wifi-guestdhcp.service' ]]"
check "dnsmasq config template installed" "[[ -f '$BASE/templates/dnsmasq-pve-wifi-guests.conf.tpl' ]]"
check "sysctl template installed" "[[ -f '$BASE/templates/sysctl-guest-nat.conf' ]]"
check "README installed" "[[ -f '$BASE/README.md' ]]"
check "injected apply matches repository source" "cmp -s '$BASE/bin/pwe-guest-net-apply.sh' '$REPO_ROOT/guest-net/bin/pwe-guest-net-apply.sh'"
check "injected guestnat runtime matches repository source" "cmp -s '$BASE/bin/pwe-guestnat-apply.sh' '$REPO_ROOT/guest-net/bin/pwe-guestnat-apply.sh'"
check "injected lib matches repository source" "cmp -s '$BASE/lib/pwe-guestnet-common.sh' '$REPO_ROOT/guest-net/lib/pwe-guestnet-common.sh'"
check "injected templates match repository source" "cmp -s '$BASE/templates/pve-wifi-guestnat.nft.tpl' '$REPO_ROOT/guest-net/templates/pve-wifi-guestnat.nft.tpl' && cmp -s '$BASE/templates/dnsmasq-pve-wifi-guests.conf.tpl' '$REPO_ROOT/guest-net/templates/dnsmasq-pve-wifi-guests.conf.tpl'"
check "target hook retains T6 and T7 invocations" "grep -qF 'host-net/bin/pwe-host-net-apply.sh' '$LIVE/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh' && grep -qF 'guest-net/bin/pwe-guest-net-apply.sh' '$LIVE/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh'"

snapshot_tree "$LIVE" >"$TMP/live-snap1"
"$INJECT" "$LIVE" >/dev/null 2>&1
rc=$?
snapshot_tree "$LIVE" >"$TMP/live-snap2"
check "second inject exits 0" "[[ $rc -eq 0 ]]"
check "second inject is idempotent (tree unchanged)" "cmp -s '$TMP/live-snap1' '$TMP/live-snap2'"

CONFLICT="$TMP/conflict-live"
make_live_fixture "$CONFLICT"
mkdir -p "$CONFLICT/usr/share/proxmox-wifi/guest-net/bin"
printf 'user content\n' >"$CONFLICT/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh"
before=$(sha256sum "$CONFLICT/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh" | cut -d' ' -f1)
out=$("$INJECT" "$CONFLICT" 2>&1)
rc=$?
after=$(sha256sum "$CONFLICT/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh" | cut -d' ' -f1)
check "conflicting guest-net file aborts injection" "[[ $rc -ne 0 && \"$out\" == *\"conflicting file\"* ]]"
check "conflicting guest-net file left untouched" "[[ '$before' = '$after' ]]"
check "conflict abort happens before installing other files" "[[ ! -e '$CONFLICT/usr/share/proxmox-wifi/guest-net/bin/pwe-guestnat-apply.sh' && ! -e '$CONFLICT/usr/share/proxmox-wifi/guest-net/README.md' ]]"

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
