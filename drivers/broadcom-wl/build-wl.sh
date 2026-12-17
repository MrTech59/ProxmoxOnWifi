#!/bin/bash
# Reproducible build of wl.ko for Proxmox kernel 7.0.14-30-pve
# Run inside WSL Ubuntu (or any Debian 13-ish env) with: gcc, make, patch, dpkg-deb, wget
set -euo pipefail

KVER="7.0.14-30-pve"
KREL="7.0.14-30"
HDR_DEB_URL="http://download.proxmox.com/debian/dists/trixie/pve-no-subscription/binary-amd64/proxmox-headers-${KREL}-pve_${KREL}_amd64.deb"
HDR_SHA256="1ef90c57361289f5671c602a29f98e6ebf5d58d09934dbc149d8f4f0ad4f7238"
STA_VERSION="6.30.223.271"

WORK="${WORK:-$HOME/wlbuild}"
PATCHES_DIR="$(cd "$(dirname "$0")" && pwd)/patches"

mkdir -p "$WORK"
cd "$WORK"

# 1. Kernel headers (provides Module.symvers for modversions CRCs)
if [ ! -d kern ]; then
  wget -q "$HDR_DEB_URL" -O proxmox-headers.deb
  echo "$HDR_SHA256  proxmox-headers.deb" | sha256sum -c -
  dpkg-deb -x proxmox-headers.deb hdr
  mv "hdr/usr/src/linux-headers-${KVER}" kern
fi

# 2. broadcom-sta source. Preferred: Debian trixie non-free deb.
#    Fallback: /usr/src/broadcom-sta-${STA_VERSION} (broadcom-sta-dkms installed)
if [ ! -d src ]; then
  mkdir -p debs
  if ! ls debs/broadcom-sta-dkms_*.deb >/dev/null 2>&1; then
    # resolve current trixie version from Packages index
    curl -fsSL http://ftp.debian.org/debian/dists/trixie/non-free/binary-amd64/Packages.gz \
      | zcat | awk '/^Package: broadcom-sta-dkms$/{f=1} f&&/^Filename:/{print $2; exit}' \
      > /tmp/sta-filename.txt
    FN=$(cat /tmp/sta-filename.txt)
    curl -fsSL "http://ftp.debian.org/debian/${FN}" -o "debs/$(basename "$FN")"
    dpkg-deb -x "debs/$(basename "$FN")" debs/stax
    cp -a "debs/stax/usr/src/broadcom-sta-${STA_VERSION}" src
  else
    dpkg-deb -x debs/broadcom-sta-dkms_*.deb debs/stax
    cp -a "debs/stax/usr/src/broadcom-sta-${STA_VERSION}" src
  fi
fi

# 3. Apply patches (idempotent-ish: skip if already applied)
cd src
for p in "$PATCHES_DIR"/*.patch; do
  if patch -p1 -R --dry-run < "$p" >/dev/null 2>&1; then
    echo "already applied: $p"
  elif patch -p1 --dry-run < "$p" >/dev/null 2>&1; then
    patch -p1 < "$p"
  else
    echo "FAILED to apply $p" >&2; exit 1
  fi
done

# prebuilt wlc_hybrid object must be linked as a normal object
cp -n lib/wlc_hybrid.o_amd64 lib/wlc_hybrid_shipped.o 2>/dev/null || true

# 4. Build. delay-objtool= skips objtool on the final wl.o link because the
#    prebuilt wlc_hybrid blob has no ORC/IBT annotations.
make KBUILD_DIR="$WORK/kern" delay-objtool= -j"$(nproc)"

# 5. Verify
modinfo wl.ko | grep -E '^(name|vermagic|depends):'
echo "Built: $WORK/src/wl.ko"
