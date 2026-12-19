#!/usr/bin/env bash
# Build an offline OpenSSH installer zip for Debian 13 (trixie).
#
# Downloads openssh-server, openssh-client, and their complete dependency
# closure for a Debian 13 minbase system using the configured official APT
# sources, then produces:
#   dist/pwe-ssh-offline-debian-13-<arch>.zip (+ .sha256)
# The zip contains install.sh, debs/*.deb, manifest.env, README.md, SHA256SUMS.
#
# The package list below is the APT-resolved closure for
#   apt-get install --no-install-recommends openssh-server openssh-client
# on Debian 13 minbase (amd64). Installing on a normal Debian 13 system skips
# packages already installed at an equal or newer version.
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
Debian 13 minbase dependency closure. Output is git-ignored under dist/; do not
commit the .deb files.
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

for tool in apt-get dpkg dpkg-deb zip sha256sum find sort xargs stat; do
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

mkdir -p "$OUT_DIR" "$WORK_DIR/debs"
OUT_DIR=$(cd "$OUT_DIR" && pwd) || die "cannot resolve output dir"
WORK_DIR=$(cd "$WORK_DIR" && pwd) || die "cannot resolve work dir"
rm -f "$WORK_DIR/debs"/*.deb

log "downloading ${#PACKAGES[@]} packages with apt-get download (Debian 13 $ARCH)"
(
    cd "$WORK_DIR/debs" || exit 1
    apt-get download "${PACKAGES[@]}"
) || die "apt-get download failed"

count=$(find "$WORK_DIR/debs" -maxdepth 1 -type f -name '*.deb' | wc -l)
[[ "$count" -eq "${#PACKAGES[@]}" ]] ||
    die "expected ${#PACKAGES[@]} .deb files, found $count"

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
    printf 'PWE_SSH_PACKAGE_COUNT=%s\n' "${#PACKAGES[@]}"
    printf 'PWE_SSH_PACKAGES="%s"\n' "${PACKAGES[*]}"
} >"$BUNDLE_DIR/manifest.env"

cat >"$BUNDLE_DIR/README.md" <<EOF
# Offline OpenSSH bundle — Debian 13 ($ARCH)

Built: $built

Includes \`openssh-server\`, \`openssh-client\`, \`openssh-sftp-server\`, and the
complete dependency closure (${#PACKAGES[@]} \`.deb\` packages) for Debian 13.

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
log "packages: ${#PACKAGES[@]}"
