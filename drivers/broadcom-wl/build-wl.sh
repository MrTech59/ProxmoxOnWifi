#!/bin/bash
# Reproducible build of the Broadcom wl (broadcom-sta) driver and its
# installable .deb for the Proxmox VE 9.3-1 kernel 7.0.14-30-pve.
#
# Pinned inputs (verified by SHA-256 on every run):
#   - proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb
#       https://download.proxmox.com/debian/dists/trixie/pve-no-subscription/binary-amd64/
#       (identical bytes are on the official ISO at
#        /dists/trixie/pve/binary-amd64/proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb)
#   - broadcom-sta-dkms_6.30.223.271-30~bpo13+1_amd64.deb
#       https://deb.debian.org/debian/pool/non-free/b/broadcom-sta/
#       Debian trixie-backports non-free source tree, already carrying the
#       Debian patch series through Linux 7.1 (timer, cfg80211, objtool fixes).
#
# The build runs in a fixed absolute directory (WORK=/var/tmp/pwe-wlbuild) so
# output is bit-identical across reruns with the same toolchain; the module
# embeds its build path in DWARF and __FILE__ strings. Override WORK only for
# non-bit-reproducible local experiments.
#
# Outputs:
#   $WORK/src/wl.ko
#   $WORK/out/pve-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1_amd64.deb
#   $WORK/build.log
#
# Requires Debian 13 (or WSL2 Debian 13): build-essential, gcc, make, bc,
# dpkg-dev, curl, ca-certificates, binutils (modinfo from kmod is also used
# for post-build checks). No root privileges are required.
set -euo pipefail

KREL="7.0.14-30"
KVER="${KREL}-pve"

HEADERS_DEB="proxmox-headers-${KVER}_${KREL}_amd64.deb"
HEADERS_URL="https://download.proxmox.com/debian/dists/trixie/pve-no-subscription/binary-amd64/${HEADERS_DEB}"
HEADERS_SHA256="1ef90c57361289f5671c602a29f98e6ebf5d58d09934dbc149d8f4f0ad4f7238"

STA_UPSTREAM_VERSION="6.30.223.271"
STA_PKG_VERSION="6.30.223.271-30~bpo13+1"
STA_DEB="broadcom-sta-dkms_${STA_PKG_VERSION}_amd64.deb"
STA_URL="https://deb.debian.org/debian/pool/non-free/b/broadcom-sta/${STA_DEB}"
STA_SHA256="9ec80b5bbd82dfa3bfc4babdeb5af99b1bbe29902a67547bbaf3c25b4b973a05"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-/var/tmp/pwe-wlbuild}"
CACHE="${WORK}/cache"

MODINFO_BIN="${MODINFO_BIN:-}"
if [ -z "$MODINFO_BIN" ]; then
  MODINFO_BIN="$(command -v modinfo || true)"
  [ -n "$MODINFO_BIN" ] || MODINFO_BIN=/usr/sbin/modinfo
fi
NM_BIN="${NM_BIN:-}"
if [ -z "$NM_BIN" ]; then
  NM_BIN="$(command -v nm || true)"
  [ -n "$NM_BIN" ] || NM_BIN=/usr/bin/nm
fi

fail() {
  echo "build-wl.sh: $*" >&2
  exit 1
}

require_official_url() { # <url> <label>
  case "$1" in
    https://deb.debian.org/*|https://security.debian.org/*|https://download.proxmox.com/*) ;;
    *) fail "refusing non-official source URL for $2: $1 (official hosts: deb.debian.org, security.debian.org, download.proxmox.com)" ;;
  esac
}

for tool in curl sha256sum dpkg-deb make gcc nproc "$MODINFO_BIN" "$NM_BIN"; do
  command -v "$tool" >/dev/null 2>&1 || [ -x "$tool" ] || fail "required tool not found: $tool"
done

mkdir -p "$CACHE"

fetch_verified() {
  local url="$1" file="$2" sha="$3" dest="$CACHE/$2"
  require_official_url "$url" "$file"
  if [ ! -f "$dest" ] || ! printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null 2>&1; then
    echo "fetching $file"
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "${dest}.tmp" "$url"
    mv -f "${dest}.tmp" "$dest"
  fi
  printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null 2>&1 \
    || fail "SHA-256 mismatch for $dest (expected $sha)"
}

fetch_verified "$HEADERS_URL" "$HEADERS_DEB" "$HEADERS_SHA256"
fetch_verified "$STA_URL" "$STA_DEB" "$STA_SHA256"

echo "== extracting pinned inputs into $WORK =="
rm -rf "$WORK/hdr-x" "$WORK/sta-x" "$WORK/kern" "$WORK/src" "$WORK/out"
mkdir -p "$WORK/hdr-x" "$WORK/sta-x" "$WORK/out"
dpkg-deb -x "$CACHE/$HEADERS_DEB" "$WORK/hdr-x"
dpkg-deb -x "$CACHE/$STA_DEB" "$WORK/sta-x"

HDR_SRC="$WORK/hdr-x/usr/src/linux-headers-${KVER}"
STA_SRC="$WORK/sta-x/usr/src/broadcom-sta-${STA_UPSTREAM_VERSION}"
COPYRIGHT_FILE="$WORK/sta-x/usr/share/doc/broadcom-sta-dkms/copyright"

[ -d "$HDR_SRC" ] || fail "kernel headers directory missing: $HDR_SRC"
[ -f "$HDR_SRC/Module.symvers" ] || fail "headers package has no Module.symvers: $HDR_SRC"
[ -f "$HDR_SRC/.config" ] || fail "headers package has no .config: $HDR_SRC"
grep -q '^CONFIG_CFG80211=m$' "$HDR_SRC/.config" || fail "headers config is not CFG80211=m"
grep -q '^# CONFIG_MODULE_SIG_FORCE is not set$' "$HDR_SRC/.config" \
  || fail "headers config does not show CONFIG_MODULE_SIG_FORCE unset"

[ -d "$STA_SRC" ] || fail "broadcom-sta source directory missing: $STA_SRC"
[ -f "$STA_SRC/dkms.conf" ] || fail "broadcom-sta dkms.conf missing"
[ -f "$STA_SRC/lib/wlc_hybrid.o_amd64" ] || fail "prebuilt wlc_hybrid.o_amd64 missing"
[ -f "$COPYRIGHT_FILE" ] || fail "Broadcom copyright/license file missing from source package"
grep -q "PACKAGE_VERSION=\"${STA_UPSTREAM_VERSION}\"" "$STA_SRC/dkms.conf" \
  || fail "broadcom-sta source version does not match ${STA_UPSTREAM_VERSION}"
grep -q 'wl.o: override objtool-enabled' "$STA_SRC/Makefile" \
  || fail "selected broadcom-sta source lacks Debian objtool/linking fix (wrong package version?)"
grep -q 'radio_idx' "$STA_SRC/src/wl/sys/wl_cfg80211_hybrid.c" \
  || fail "selected broadcom-sta source lacks Linux 6.17+ cfg80211 radio_idx fix"

mv "$HDR_SRC" "$WORK/kern"
mv "$STA_SRC" "$WORK/src"

echo "== building wl.ko against ${KVER} (log: $WORK/build.log) =="
if ! (cd "$WORK/src" && make KBUILD_DIR="$WORK/kern" -j"$(nproc)") >"$WORK/build.log" 2>&1; then
  echo "build failed; last 80 log lines:" >&2
  tail -n 80 "$WORK/build.log" >&2
  exit 1
fi

WLKO="$WORK/src/wl.ko"
[ -f "$WLKO" ] || fail "build did not produce $WLKO"

MODINFO="$("$MODINFO_BIN" "$WLKO")"
printf '%s\n' "$MODINFO" | grep -Eq "^vermagic:[[:space:]]+${KVER}([[:space:]]|$)" \
  || fail "wl.ko vermagic does not match ${KVER}"
printf '%s\n' "$MODINFO" | grep -q '^depends:.*cfg80211' \
  || fail "wl.ko does not declare cfg80211 dependency"
printf '%s\n' "$MODINFO" | grep -q '^alias:.*pci:v\*d\*sv\*sd\*bc02sc80i\*' \
  || fail "wl.ko lacks expected Broadcom PCI modalias"
printf '%s\n' "$MODINFO" | grep -q '^license:.*MIXED/Proprietary' \
  || fail "wl.ko license tag unexpected"
if "$NM_BIN" -u "$WLKO" | grep -qi 'request_firmware'; then
  fail "wl.ko unexpectedly references external firmware loading"
fi

echo "== module verification =="
printf '%s\n' "$MODINFO" | grep -E '^(name|vermagic|depends|alias|license|srcversion):'
echo "wl.ko: $(sha256sum "$WLKO" | awk '{print $1}') ($(stat -c %s "$WLKO") bytes)"
echo "build warnings: $(grep -ci 'warning:' "$WORK/build.log" || true), errors: $(grep -ci 'error:' "$WORK/build.log" || true)"

echo "== packaging installable .deb =="
bash "$SCRIPT_DIR/package-deb.sh" "$WLKO" "$WORK/out" "$COPYRIGHT_FILE"
