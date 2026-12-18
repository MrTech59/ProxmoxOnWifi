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

# --- package pool / dists/trixie integrity verifier fixtures ----------------
# Source the build script (without running main) and exercise the fail-closed
# verifiers used for the official tree, the updated tree and the output ISO.
VRES="$TMP/verifier-results.txt"
: >"$VRES"
(
    set --
    # shellcheck source=/dev/null
    source "$BUILD" >/dev/null 2>&1
    set +e
    trap - ERR EXIT

    FX="$TMP/verifier-fixture"
    ROOT="$FX/root"
    PKGDIR="$ROOT/proxmox/packages"
    TRIXIE="$ROOT/dists/trixie"
    DISTDIR="$TRIXIE/pve/binary-amd64"

    v_ok() { printf 'ok   - %s\n' "$1" >>"$VRES"; }
    v_bad() { printf 'FAIL - %s\n' "$1" >>"$VRES"; }
    v_pass() { # <description> <command...>
        local desc=$1 out
        shift
        if out=$("$@" 2>&1); then
            v_ok "$desc"
        else
            v_bad "$desc (expected success, got: ${out//$'\n'/ | })"
        fi
    }
    v_fail() { # <description> <message substring> <command...>
        local desc=$1 pat=$2 out rc
        shift 2
        out=$("$@" 2>&1)
        rc=$?
        if [ "$rc" -ne 0 ] && [[ "$out" == *"$pat"* ]]; then
            v_ok "$desc"
        else
            v_bad "$desc (rc=$rc, expected '$pat', got: ${out//$'\n'/ | })"
        fi
    }

    write_pool_index() {
        local alpha_sha beta_sha alpha_size beta_size
        alpha_sha=$(sha256sum "$PKGDIR/alpha_1.0_amd64.deb" | awk '{print $1}')
        beta_sha=$(sha256sum "$PKGDIR/beta_1.0_amd64.deb" | awk '{print $1}')
        alpha_size=$(stat -c %s "$PKGDIR/alpha_1.0_amd64.deb")
        beta_size=$(stat -c %s "$PKGDIR/beta_1.0_amd64.deb")
        {
            printf 'Package: alpha\nFilename: ./alpha_1.0_amd64.deb\nSize: %s\nSHA256: %s\n\n' "$alpha_size" "$alpha_sha"
            printf 'Package: beta\nFilename: ./beta_1.0_amd64.deb\nSize: %s\nSHA256: %s\n\n' "$beta_size" "$beta_sha"
        } >"$PKGDIR/Packages"
    }

    write_dists_release() { # <Packages-line-path> <Packages.gz-line-path>
        local pkgs_sha pkgs_size pkgz_sha pkgz_size
        pkgs_sha=$(sha256sum "$DISTDIR/Packages" | awk '{print $1}')
        pkgs_size=$(stat -c %s "$DISTDIR/Packages")
        pkgz_sha=$(sha256sum "$DISTDIR/Packages.gz" | awk '{print $1}')
        pkgz_size=$(stat -c %s "$DISTDIR/Packages.gz")
        printf 'Suite: trixie\nSHA256:\n %s %s %s\n %s %s %s\n' \
            "$pkgs_sha" "$pkgs_size" "$1" "$pkgz_sha" "$pkgz_size" "$2" >"$TRIXIE/Release"
        # shellcheck disable=SC2034  # read by sourced verify_dists_trixie_dir
        BASE_DISTS_RELEASE_SHA=$(sha256sum "$TRIXIE/Release" | awk '{print $1}')
    }

    make_fixtures() {
        rm -rf -- "$FX"
        mkdir -p -- "$PKGDIR" "$DISTDIR" "$FX/state" || return 1
        # shellcheck disable=SC2034  # read by sourced verify_* functions
        STATE_DIR="$FX/state"
        printf 'alpha-package-bytes\n' >"$PKGDIR/alpha_1.0_amd64.deb"
        printf 'beta-package-bytes\n' >"$PKGDIR/beta_1.0_amd64.deb"
        write_pool_index
        cp -- "$PKGDIR/alpha_1.0_amd64.deb" "$DISTDIR/alpha_1.0_amd64.deb"
        ln -s -- ../../../../proxmox/packages/beta_1.0_amd64.deb "$DISTDIR/beta_1.0_amd64.deb"
        printf 'packages-gz-fixture\n' >"$DISTDIR/Packages.gz"
        local alpha_sha beta_sha alpha_size beta_size
        alpha_sha=$(sha256sum "$PKGDIR/alpha_1.0_amd64.deb" | awk '{print $1}')
        beta_sha=$(sha256sum "$PKGDIR/beta_1.0_amd64.deb" | awk '{print $1}')
        alpha_size=$(stat -c %s "$PKGDIR/alpha_1.0_amd64.deb")
        beta_size=$(stat -c %s "$PKGDIR/beta_1.0_amd64.deb")
        {
            printf 'Package: alpha\nFilename: dists/trixie/pve/binary-amd64/alpha_1.0_amd64.deb\nSize: %s\nSHA256: %s\n\n' "$alpha_size" "$alpha_sha"
            printf 'Package: beta\nFilename: dists/trixie/pve/binary-amd64/beta_1.0_amd64.deb\nSize: %s\nSHA256: %s\n\n' "$beta_size" "$beta_sha"
        } >"$DISTDIR/Packages"
        write_dists_release pve/binary-amd64/Packages pve/binary-amd64/Packages.gz
    }

    make_fixtures
    packages_index_tsv "$PKGDIR/Packages" "$FX/index.tsv"
    if [ "$(wc -l <"$FX/index.tsv" | tr -d '[:space:]')" -eq 3 ] && grep -q $'^COUNT\t2$' "$FX/index.tsv"; then
        v_ok "packages_index_tsv emits two digest rows and COUNT 2"
    else
        v_bad "packages_index_tsv emits two digest rows and COUNT 2"
    fi

    v_pass "package pool fixture verifies 2 entries" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    v_fail "package pool rejects wrong expected count" "expected 3" \
        verify_package_pool_dir "$ROOT" "fixture pool" 3

    make_fixtures
    printf 'x' >>"$PKGDIR/alpha_1.0_amd64.deb"
    v_fail "package pool rejects package size mismatch" "size mismatch for alpha_1.0_amd64.deb" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    printf 'X' | dd of="$PKGDIR/alpha_1.0_amd64.deb" bs=1 seek=0 conv=notrunc status=none
    v_fail "package pool rejects package SHA-256 mismatch" "SHA-256 mismatch for alpha_1.0_amd64.deb" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    rm -f -- "$PKGDIR/beta_1.0_amd64.deb"
    v_fail "package pool rejects missing package file" "missing or not a regular file: beta_1.0_amd64.deb" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    rm -f -- "$PKGDIR/beta_1.0_amd64.deb"
    ln -s -- alpha_1.0_amd64.deb "$PKGDIR/beta_1.0_amd64.deb"
    v_fail "package pool rejects symlinked package file" "missing or not a regular file: beta_1.0_amd64.deb" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    grep -v '^SHA256: ' "$PKGDIR/Packages" >"$PKGDIR/Packages.new"
    mv -- "$PKGDIR/Packages.new" "$PKGDIR/Packages"
    v_fail "package pool rejects malformed Packages stanza" "malformed Packages stanza" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    sed -i 's#^Filename: ./alpha_1.0_amd64.deb$#Filename: ../alpha_1.0_amd64.deb#' "$PKGDIR/Packages"
    v_fail "package pool rejects unsafe Filename" "unsafe Filename in Packages index" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    printf 'extra\n' >"$PKGDIR/gamma_1.0_amd64.deb"
    v_fail "package pool rejects unindexed .deb file" "package directory has 3 .deb files" \
        verify_package_pool_dir "$ROOT" "fixture pool" 2

    make_fixtures
    v_pass "dists/trixie fixture verifies pinned Release and 2 entries" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    v_fail "dists/trixie rejects wrong expected count" "expected 3" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 3

    make_fixtures
    printf 'Z' | dd of="$DISTDIR/Packages.gz" bs=1 seek=0 conv=notrunc status=none
    v_fail "dists/trixie rejects Packages.gz SHA-256 mismatch" "pve/binary-amd64/Packages.gz SHA-256 mismatch" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    printf 'X' | dd of="$DISTDIR/alpha_1.0_amd64.deb" bs=1 seek=0 conv=notrunc status=none
    v_fail "dists/trixie rejects package SHA-256 mismatch" "dists/trixie package alpha_1.0_amd64.deb SHA-256 mismatch" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    ln -sfn -- ../../../../proxmox/packages/alpha_1.0_amd64.deb "$DISTDIR/beta_1.0_amd64.deb"
    v_fail "dists/trixie rejects unexpected symlink target" "unexpected symlink target for dists/trixie/beta_1.0_amd64.deb" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    rm -f -- "$PKGDIR/beta_1.0_amd64.deb"
    v_fail "dists/trixie rejects missing symlink target" "symlink target missing for dists/trixie/beta_1.0_amd64.deb" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    BASE_DISTS_RELEASE_SHA=0000000000000000000000000000000000000000000000000000000000000000
    v_fail "dists/trixie rejects Release SHA-256 mismatch" "dists/trixie/Release SHA-256 mismatch" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    pkgs_sha=$(sha256sum "$DISTDIR/Packages" | awk '{print $1}')
    pkgs_size=$(stat -c %s "$DISTDIR/Packages")
    printf 'Suite: trixie\nSHA256:\n %s %s pve/binary-amd64/Packages\n' "$pkgs_sha" "$pkgs_size" >"$TRIXIE/Release"
    # shellcheck disable=SC2034  # read by sourced verify_dists_trixie_dir
    BASE_DISTS_RELEASE_SHA=$(sha256sum "$TRIXIE/Release" | awk '{print $1}')
    v_fail "dists/trixie rejects Release without Packages.gz pin" "did not pin Packages and Packages.gz (found 1)" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    write_dists_release pve/binary-amd64/Packages ../escape
    v_fail "dists/trixie rejects unsafe Release path" "unsafe path in dists/trixie/Release: ../escape" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    grep -v '^SHA256: ' "$DISTDIR/Packages" >"$DISTDIR/Packages.new"
    mv -- "$DISTDIR/Packages.new" "$DISTDIR/Packages"
    write_dists_release pve/binary-amd64/Packages pve/binary-amd64/Packages.gz
    v_fail "dists/trixie rejects malformed Packages stanza" "malformed dists/trixie Packages stanza" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    make_fixtures
    printf 'extra\n' >"$DISTDIR/gamma_1.0_amd64.deb"
    v_fail "dists/trixie rejects unindexed .deb entry" "dists/trixie has 3 .deb entries" \
        verify_dists_trixie_dir "$ROOT" "fixture dists" 2

    echo END >>"$VRES"
)
while IFS= read -r line; do
    case "$line" in
        "ok   - "*) PASS=$((PASS + 1)); printf '%s\n' "$line" ;;
        "FAIL - "*) FAIL=$((FAIL + 1)); printf '%s\n' "$line" ;;
        *) ;;
    esac
done <"$VRES"
if ! grep -q '^END$' "$VRES"; then
    FAIL=$((FAIL + 1))
    echo "FAIL - package pool / dists verifier fixture subshell did not complete"
fi

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
