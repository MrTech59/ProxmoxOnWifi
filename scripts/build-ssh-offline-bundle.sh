#!/usr/bin/env bash
# Build an offline OpenSSH installer zip for Debian 13 (trixie).
#
# Downloads openssh-server, openssh-client, and their complete dependency
# closure for a Debian 13 minbase system using the configured official APT
# sources, plus the matching trixie-backports OpenSSH variant from the official
# Debian pool (for hosts whose openssh-client already comes from backports).
# It produces:
#   dist/pwe-ssh-offline-debian-13-<arch>.zip (+ .sha256)
# The zip contains install.sh, debs/*.deb, manifest.env, README.md, SHA256SUMS.
#
# Usage:
#   bash scripts/build-ssh-offline-bundle.sh
#   bash scripts/build-ssh-offline-bundle.sh --out DIR --work DIR
set -Eeuo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR="$REPO_ROOT/dist"
WORK_DIR=/var/tmp/pwe-ssh-bundle-build

log() { printf '[ssh-bundle] %s\n' "$*"; }
die() { printf '[ssh-bundle] error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Build an offline OpenSSH installer zip for Debian 13 (trixie).

Usage:
  bash scripts/build-ssh-offline-bundle.sh
  bash scripts/build-ssh-offline-bundle.sh --out DIR --work DIR

Options:
  --out DIR    output directory (default: <repo>/dist)
  --work DIR   scratch directory (default: /var/tmp/pwe-ssh-bundle-build)
  -h, --help   show this help

Uses apt-get download for openssh-server, openssh-client, and the complete
Debian 13 minbase dependency closure, plus the trixie-backports OpenSSH
packages downloaded from the official deb.debian.org pool and SHA256-pinned.
Output is git-ignored under dist/; do not commit the .deb files.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) [[ $# -ge 2 ]] || die "--out needs a directory"; OUT_DIR=$2; shift ;;
        --work) [[ $# -ge 2 ]] || die "--work needs a directory"; WORK_DIR=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (use --help)" ;;
    esac
    shift
done

[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == debian ]] || die "Debian only (found ${PRETTY_NAME:-${ID:-unknown}})"
[[ "${VERSION_CODENAME:-}" == trixie ]] || die "this package closure targets Debian 13 trixie (found ${VERSION_CODENAME:-unknown})"

for tool in apt-get dpkg dpkg-deb curl zip sha256sum find sort xargs stat awk; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

ARCH=$(dpkg --print-architecture)
BUNDLE_NAME="pwe-ssh-offline-debian-13-${ARCH}"
ZIP_NAME="$BUNDLE_NAME.zip"

# Complete APT-resolved dependency closure for:
#   openssh-server openssh-client (--no-install-recommends) on Debian 13 minbase.
# Includes openssh-server, openssh-client, openssh-sftp-server, dependency
# libraries/tools, and systemd as the fallback provider for minimal systems
# (already-installed packages are skipped by install.sh).
PACKAGES=(
    adduser
    libapparmor1
    libcbor0.10
    libcom-err2
    libedit2
    libfido2-1
    libgssapi-krb5-2
    libk5crypto3
    libkeyutils1
    libkrb5-3
    libkrb5support0
    libncursesw6
    libproc2-0
    libsystemd-shared
    libtext-charwidth-perl
    libtext-wrapi18n-perl
    libwrap0
    libwtmpdb0
    openssh-client
    openssh-server
    openssh-sftp-server
    procps
    runit-helper
    sensible-utils
    systemd
    ucf
)

# trixie-backports OpenSSH variant (official deb.debian.org pool, SHA256-pinned).
# Needed when the target already has an openssh-client from backports (for
# example 1:10.6p2-1~bpo13+1), because it conflicts with the stable
# openssh-server (openssh-client conflicts with openssh-server << 1:10.3p1-6~).
BACKPORTS_UPSTREAM="10.6p2"
BACKPORTS_DEB_VERSION="10.6p2-1~bpo13+1"
BACKPORTS_SPECS=()
if [[ "$ARCH" == amd64 ]]; then
    BACKPORTS_SPECS=(
        "openssh-client_${BACKPORTS_DEB_VERSION}_amd64.deb|openssh-client_10.6p2-1%7ebpo13%2b1_amd64.deb|ba70f547edadc03d5803fbf08c5b6d4dbabb7da7373ef51d88bf70bcd303edd4"
        "openssh-common_${BACKPORTS_DEB_VERSION}_amd64.deb|openssh-common_10.6p2-1%7ebpo13%2b1_amd64.deb|d4ce4e43779ff91f88b1af7f49e94275b0180cbdeef384a03fb5ceadd3d0c682"
        "openssh-server_${BACKPORTS_DEB_VERSION}_amd64.deb|openssh-server_10.6p2-1%7ebpo13%2b1_amd64.deb|da43ad5be15168381ea191eca6dfdc8890d88a22c161bf5836a3d309e9435e6a"
        "openssh-sftp-server_${BACKPORTS_DEB_VERSION}_amd64.deb|openssh-sftp-server_10.6p2-1%7ebpo13%2b1_amd64.deb|6eaa12d4f66962c2015fd315c244e78fab988214bd8060fe59aa8bd4c6d02d6d"
    )
fi
total_packages=$(( ${#PACKAGES[@]} + ${#BACKPORTS_SPECS[@]} ))

version_family() {
    local base
    base=${1#*:}
    printf '%s\n' "${base%-*}"
}

mkdir -p "$OUT_DIR" "$WORK_DIR/debs"
OUT_DIR=$(cd "$OUT_DIR" && pwd) || die "cannot resolve output dir"
WORK_DIR=$(cd "$WORK_DIR" && pwd) || die "cannot resolve work dir"
rm -f "$WORK_DIR/debs"/*.deb

log "downloading ${#PACKAGES[@]} packages with apt-get download (Debian 13 $ARCH)"
(
    cd "$WORK_DIR/debs" || exit 1
    apt-get download "${PACKAGES[@]}"
) || die "apt-get download failed"

stable_server=$(find "$WORK_DIR/debs" -maxdepth 1 -type f -name 'openssh-server_*.deb' | head -n 1)
[[ -n "$stable_server" ]] || die "stable openssh-server .deb not found after apt-get download"
DEFAULT_UPSTREAM=$(version_family "$(dpkg-deb -f "$stable_server" Version)")

if [[ "${#BACKPORTS_SPECS[@]}" -gt 0 ]]; then
    log "downloading ${#BACKPORTS_SPECS[@]} trixie-backports OpenSSH package(s) from deb.debian.org"
    for spec in "${BACKPORTS_SPECS[@]}"; do
        IFS='|' read -r local_name remote_name expected_sha <<< "$spec"
        url="https://deb.debian.org/debian/pool/main/o/openssh/$remote_name"
        curl -fSL --proto '=https' --proto-redir '=https' \
            -o "$WORK_DIR/debs/$local_name" "$url" ||
            die "failed to download $url"
        actual_sha=$(sha256sum "$WORK_DIR/debs/$local_name" | awk '{print $1}')
        [[ "$actual_sha" == "$expected_sha" ]] ||
            die "sha256 mismatch for $local_name: expected $expected_sha, got $actual_sha"
    done
fi

count=$(find "$WORK_DIR/debs" -maxdepth 1 -type f -name '*.deb' | wc -l)
[[ "$count" -eq "$total_packages" ]] ||
    die "expected $total_packages .deb files, found $count"

BUNDLE_DIR="$WORK_DIR/$BUNDLE_NAME"
rm -rf "$BUNDLE_DIR"
mkdir -p "$BUNDLE_DIR/debs"
cp "$WORK_DIR/debs"/*.deb "$BUNDLE_DIR/debs/"
install -m 755 "$REPO_ROOT/scripts/ssh-offline-install.sh" "$BUNDLE_DIR/install.sh"

built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
{
    printf 'PWE_SSH_BUNDLE=%s\n' "$BUNDLE_NAME"
    printf 'PWE_SSH_DISTRO_ID=%s\n' "$ID"
    printf 'PWE_SSH_DISTRO_VERSION=%s\n' "${VERSION_ID:-13}"
    printf 'PWE_SSH_CODENAME=%s\n' "${VERSION_CODENAME:-trixie}"
    printf 'PWE_SSH_ARCH=%s\n' "$ARCH"
    printf 'PWE_SSH_BUILT_UTC=%s\n' "$built"
    printf 'PWE_SSH_PACKAGE_COUNT=%s\n' "$total_packages"
    printf 'PWE_SSH_PACKAGES="%s"\n' "${PACKAGES[*]}"
    printf 'PWE_SSH_DEFAULT_UPSTREAM=%s\n' "$DEFAULT_UPSTREAM"
    if [[ "${#BACKPORTS_SPECS[@]}" -gt 0 ]]; then
        printf 'PWE_SSH_BACKPORTS_UPSTREAM=%s\n' "$BACKPORTS_UPSTREAM"
    fi
} >"$BUNDLE_DIR/manifest.env"

cat >"$BUNDLE_DIR/README.md" <<EOF
# Offline OpenSSH bundle — Debian 13 ($ARCH)

Built: $built

Includes \`openssh-server\`, \`openssh-client\`, \`openssh-sftp-server\`, and the
complete dependency closure (${#PACKAGES[@]} stable \`.deb\` packages) for Debian 13,
plus ${#BACKPORTS_SPECS[@]} trixie-backports OpenSSH packages
($BACKPORTS_DEB_VERSION) for hosts whose \`openssh-client\` already comes from
backports. \`install.sh\` selects the OpenSSH variant matching the installed
\`openssh-client\` (default: stable $DEFAULT_UPSTREAM).

No network access is required to install.

## Install on the target

Extract the zip on the Debian 13 host (USB, \`/root\`, etc.) and run:

\`\`\`bash
cd $BUNDLE_NAME
sudo bash install.sh
\`\`\`

Options:

\`\`\`bash
sudo bash install.sh --allow-root-password   # PermitRootLogin yes + PasswordAuthentication yes drop-in
sudo bash install.sh --no-firewall           # do not open 22/tcp
bash install.sh --dry-run                    # verify checksums and show planned changes
sudo bash install.sh --log-dir /root/logs    # write logs to a specific directory
\`\`\`

\`install.sh\` verifies \`SHA256SUMS\`, unpacks/configures only missing or older
bundled packages with \`dpkg\`, enables \`ssh.service\` (or an existing
\`ssh.socket\`), opens port 22 in active ufw/firewalld, and validates \`sshd -t\`.
Existing sshd_config auth settings are not changed unless
\`--allow-root-password\` is passed.

## Logs

When the bundle directory is writable, each run writes:

- \`logs/install-<UTC>-<pid>.log\` — full transcript ending with \`finished ... (exit=N)\`
- \`logs/install-result.txt\` — exit code, result, host/kernel, OpenSSH version,
  allow-root-password flag, and log path

If the bundle is read-only, logs fall back to
\`/var/log/pwe-ssh-offline-install.log\` and
\`/var/log/pwe-ssh-offline-install-result.txt\`. When run as root, a last-run copy
is also written there even if the USB bundle was writable. Logs are synced
before exit. Use \`--log-dir DIR\` to override the primary log directory.
EOF

(
    cd "$BUNDLE_DIR" || exit 1
    find . -mindepth 1 -type f ! -name SHA256SUMS -printf '%P\n' |
        LC_ALL=C sort >"$WORK_DIR/sha-files.txt"
    xargs -r sha256sum <"$WORK_DIR/sha-files.txt" >"$BUNDLE_DIR/SHA256SUMS"
)

rm -f "$OUT_DIR/$ZIP_NAME" "$OUT_DIR/$ZIP_NAME.sha256"
(
    cd "$WORK_DIR" || exit 1
    zip -q -r -9 "$OUT_DIR/$ZIP_NAME" "$BUNDLE_NAME"
) || die "zip failed"
(
    cd "$OUT_DIR" || exit 1
    sha256sum "$ZIP_NAME" >"$ZIP_NAME.sha256"
)

size=$(stat -c %s "$OUT_DIR/$ZIP_NAME")
sum=$(awk '{print $1}' "$OUT_DIR/$ZIP_NAME.sha256")
log "bundle: $OUT_DIR/$ZIP_NAME"
log "size:   $size bytes"
log "sha256: $sum"
log "packages: $total_packages ($DEFAULT_UPSTREAM stable + ${#BACKPORTS_SPECS[@]} backports)"
