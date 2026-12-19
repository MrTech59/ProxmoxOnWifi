#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034
# Tests for bundle/build-wifi-distro-bundle.sh: synthetic payload staging,
# naming, permissions, checksum files, zip contents, and fail-closed inputs.
# Uses the real repo installer, distro-net script, wifi libs and README.

set -u
cd "$(dirname "$0")/.." || exit 1
BUNDLE_DIR=$(pwd)
REPO_ROOT=$(cd .. && pwd)
BUILDER="$BUNDLE_DIR/build-wifi-distro-bundle.sh"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bash -n "$BUILDER" 2>/dev/null && ok "bash -n bundle builder" || bad "bash -n bundle builder"

make_payload() {
    local p=$1
    rm -rf "$p"
    mkdir -p "$p/debs"
    printf 'dummy-wl-ko\n' >"$p/wl.ko"
    printf 'dummy-driver-deb\n' >"$p/debs/pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb"
    printf 'dummy-userspace-deb\n' >"$p/debs/iw_6.9-1_amd64.deb"
    printf 'iw\t6.9-1\tamd64\tiw_6.9-1_amd64.deb\tabc\t123\n' >"$p/packages.tsv"
    {
        printf "PWE_DISTRO_ID='debian'\n"
        printf "PWE_DISTRO_VERSION='13'\n"
        printf "PWE_DISTRO_CODENAME='trixie'\n"
        printf "PWE_DISTRO_PRETTY='Debian GNU/Linux 13 (trixie)'\n"
        printf "PWE_KVER='6.12.122+deb13-amd64'\n"
        printf "PWE_KARCH='amd64'\n"
        printf "PWE_WL_KO_SHA256='abc'\n"
        printf "PWE_WL_KO_SIZE='13'\n"
        printf "PWE_DRIVER_DEB='pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb'\n"
        printf "PWE_DRIVER_DEB_SHA256='abc'\n"
        printf "PWE_DRIVER_DEB_SIZE='18'\n"
    } >"$p/distro.env"
    (
        cd "$p" || exit
        find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort |
            xargs -r sha256sum >"$p/SHA256SUMS"
    )
}

P="$TMP/payload"
OUT="$TMP/out"
WORK="$TMP/work"
make_payload "$P"
out=$(bash "$BUILDER" --payload "$P" --out "$OUT" --work "$WORK" 2>&1)
rc=$?
ZIP="$OUT/pwe-wifi-distro-debian-13-amd64-6.12.122+deb13-amd64.zip"
check "bundle build succeeds with expected zip name" '[[ "$rc" -eq 0 && -f "$ZIP" && -f "$ZIP.sha256" ]]'
check "bundle output reports size/sha/kernel/debs" '[[ "$out" == *"kernel: 6.12.122+deb13-amd64"* && "$out" == *"debs:   2"* && "$out" == *"sha256:"* ]]'
EXPECTED_SHA=$(sha256sum "$ZIP" | awk '{print $1}')
SHAFILE_SHA=$(awk '{print $1}' "$ZIP.sha256")
SHAFILE_NAME=$(awk '{print $2}' "$ZIP.sha256")
check "sidecar sha256 matches zip" '[[ "$EXPECTED_SHA" == "$SHAFILE_SHA" && "$SHAFILE_NAME" == "pwe-wifi-distro-debian-13-amd64-6.12.122+deb13-amd64.zip" ]]'

unzip -tq "$ZIP" >/dev/null 2>&1 && ok "zip integrity check" || bad "zip integrity check"
EXT="$TMP/extract"
mkdir -p "$EXT"
unzip -q "$ZIP" -d "$EXT"
BD="$EXT/pwe-wifi-distro"
check "extracted layout exists" '[[ -f "$BD/install.sh" && -f "$BD/README.md" && -f "$BD/payload/distro.env" && -f "$BD/payload/wl.ko" && -f "$BD/payload/SHA256SUMS" && -f "$BD/distro-net/bin/pwe-distro-net-apply.sh" && -f "$BD/wifi/lib/pwe-wifi-common.sh" && -f "$BD/wifi/lib/pwe-wifi-backend.sh" && -f "$BD/SHA256SUMS" ]]'
check "executable modes preserved" '[[ "$(stat -c %a "$BD/install.sh")" == 755 && "$(stat -c %a "$BD/distro-net/bin/pwe-distro-net-apply.sh")" == 755 ]]'
check "non-executable modes 644" '[[ "$(stat -c %a "$BD/README.md")" == 644 && "$(stat -c %a "$BD/payload/wl.ko")" == 644 && "$(stat -c %a "$BD/payload/debs/iw_6.9-1_amd64.deb")" == 644 ]]'
check "extracted bundle has no symlinks" '[[ -z "$(find "$BD" -type l)" ]]'
check "extracted root SHA256SUMS verifies" '( cd "$BD" && sha256sum -c --quiet SHA256SUMS )'
check "extracted payload SHA256SUMS verifies" '( cd "$BD/payload" && sha256sum -c --quiet SHA256SUMS )'
check "distro README is included in zip" 'grep -q "offline bundle for a normal Linux distro" "$BD/README.md"'

# Fail closed checks.
out=$(bash "$BUILDER" --payload "$TMP/does-not-exist" --out "$OUT" --work "$WORK" 2>&1)
rc=$?
check "missing payload rejected" '[[ "$rc" -ne 0 && "$out" == *"--payload is required"* ]]'

P2="$TMP/payload-bad"
make_payload "$P2"
printf 'tampered\n' >>"$P2/wl.ko"
out=$(bash "$BUILDER" --payload "$P2" --out "$OUT" --work "$WORK" 2>&1)
rc=$?
check "payload checksum mismatch rejected" '[[ "$rc" -ne 0 && "$out" == *"payload checksum verification failed"* ]]'

P3="$TMP/payload-nodedeb"
make_payload "$P3"
rm -f "$P3/debs/pwe-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1+debian13_amd64.deb"
# fix checksums after removal
( cd "$P3" && find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort | xargs -r sha256sum >"$P3/SHA256SUMS" )
out=$(bash "$BUILDER" --payload "$P3" --out "$OUT" --work "$WORK" 2>&1)
rc=$?
check "missing driver deb rejected" '[[ "$rc" -ne 0 && "$out" == *"payload driver .deb missing"* ]]'

printf '\npassed: %d  failed: %d\n' "$PASS" "$FAIL"
((FAIL == 0))
