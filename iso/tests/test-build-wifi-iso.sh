#!/usr/bin/env bash
# Self-contained fail-closed tests for build/build-wifi-iso.sh.
# These tests do not require the 1.8 GB official ISO, root, or network: they
# exercise option parsing, driver-manifest pin validation, workspace/output
# path safety and official-ISO size/SHA-256 rejection before any extraction.

set -u
cd "$(dirname "$0")/.." || exit 1
ISO_DIR=$(pwd)
REPO_ROOT=$(cd "$ISO_DIR/.." && pwd)
BUILD="$REPO_ROOT/build/build-wifi-iso.sh"
MANIFEST="$REPO_ROOT/drivers/wifi-driver-manifest.json"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

expect_fail() { # <description> <message substring> <args...>
    local desc=$1 pattern=$2
    shift 2
    local out rc
    out=$(bash "$BUILD" "$@" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && [[ "$out" == *"$pattern"* ]]; then
        ok "$desc"
    else
        bad "$desc (rc=$rc, expected '$pattern', got: ${out//$'\n'/ | })"
    fi
}

bash -n "$BUILD" 2>/dev/null && ok "bash -n build-wifi-iso.sh" || bad "bash -n build-wifi-iso.sh"

# --- CLI handling ------------------------------------------------------------
help_out=$(bash "$BUILD" --help 2>&1)
help_rc=$?
if [ "$help_rc" -eq 0 ] && [[ "$help_out" == *"Usage:"* ]] && [[ "$help_out" == *"--iso FILE"* ]]; then
    ok "--help exits 0 and prints usage"
else
    bad "--help exits 0 and prints usage (rc=$help_rc)"
fi
expect_fail "unknown option fails closed" "unknown option" --definitely-not-an-option
expect_fail "--iso without a value fails closed" "--iso requires a file argument" --iso
expect_fail "unexpected positional argument fails closed" "unexpected argument" stray-argument

# --- driver manifest / pinned versions --------------------------------------
expect_fail "missing manifest file fails closed" "driver manifest not found" \
    --manifest "$TMP/does-not-exist.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

printf '{not json\n' >"$TMP/bad.json"
expect_fail "malformed manifest JSON fails closed" "not valid JSON" \
    --manifest "$TMP/bad.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

jq 'del(.proxmox.kernel.release)' "$MANIFEST" >"$TMP/missing-field.json"
expect_fail "manifest missing kernel release fails closed" "driver manifest field missing or invalid" \
    --manifest "$TMP/missing-field.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

jq '.driver.selected.name = "brcmfmac"' "$MANIFEST" >"$TMP/wrong-driver.json"
expect_fail "non-wl driver manifest fails closed" "manifest driver is not wl" \
    --manifest "$TMP/wrong-driver.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

jq '.driver.selected.package = "firmware-brcm80211"' "$MANIFEST" >"$TMP/wrong-package.json"
expect_fail "wrong driver package fails closed" "manifest driver package is not broadcom-sta" \
    --manifest "$TMP/wrong-package.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

jq '.packages.target_pool_add = .packages.target_pool_add[:6]' "$MANIFEST" >"$TMP/six-packages.json"
expect_fail "wrong target package count fails closed" "exactly seven target_pool_add packages" \
    --manifest "$TMP/six-packages.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

jq '.proxmox.kernel.release = "6.1.0-generic"' "$MANIFEST" >"$TMP/non-pve-kernel.json"
expect_fail "non-PVE kernel release fails closed" "not a Proxmox -pve kernel" \
    --manifest "$TMP/non-pve-kernel.json" --allow-dirty --iso "$TMP/none.iso" \
    --work "$TMP/w" --out "$TMP/o"

# --- workspace / output path safety -----------------------------------------
expect_fail "work directory / is refused" "work directory must not be /" \
    --allow-dirty --iso "$TMP/none.iso" --work / --out "$TMP/o"

expect_fail "non-gitignored work directory inside repo is refused" "not gitignored" \
    --allow-dirty --iso "$TMP/none.iso" --work "$REPO_ROOT/docs" --out "$TMP/o"

expect_fail "output directory inside internal work path is refused" "must not be inside the internal work path" \
    --allow-dirty --iso "$TMP/none.iso" --work "$TMP/safe-work" --out "$TMP/safe-work/iso-tree"

# --- official ISO validation -------------------------------------------------
expect_fail "missing official ISO fails closed" "official ISO not found" \
    --allow-dirty --iso "$TMP/missing.iso" --work "$TMP/w" --out "$TMP/o"

printf 'not an iso\n' >"$TMP/fake.iso"
expect_fail "official ISO wrong size fails closed" "official ISO size mismatch" \
    --allow-dirty --iso "$TMP/fake.iso" --work "$TMP/w" --out "$TMP/o"
[ ! -e "$TMP/o/proxmox-ve_9.3-1-pwe1-amd64.iso" ] && ok "failed build writes no ISO to output dir" \
    || bad "failed build writes no ISO to output dir"

iso_size=$(jq -r '.proxmox.iso.size' "$MANIFEST")
truncate -s "$iso_size" "$TMP/zeros.iso"
if [ "$(stat -c %s "$TMP/zeros.iso")" = "$iso_size" ]; then
    expect_fail "official ISO wrong SHA-256 fails closed" "official ISO SHA-256 mismatch" \
        --allow-dirty --iso "$TMP/zeros.iso" --work "$TMP/w" --out "$TMP/o"
else
    bad "could not create sparse wrong-SHA256 ISO fixture"
fi

# Failed runs must never have reached extraction/root-required preparation.
[ ! -e "$TMP/w/iso-tree" ] && ok "failed preflight creates no work tree" \
    || bad "failed preflight creates no work tree"
[ ! -e "$TMP/o/SHA256SUMS" ] && [ ! -e "$TMP/o/proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json" ] \
    && ok "failed preflight writes no checksums or manifest" \
    || bad "failed preflight writes no checksums or manifest"

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
