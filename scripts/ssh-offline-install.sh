#!/usr/bin/env bash
# Offline OpenSSH server installer for Debian 13 amd64.
#
# Verifies SHA256SUMS, installs bundled .deb files with dpkg (skipping packages
# already installed at an equal or newer version), enables ssh.service or an
# existing ssh.socket, and opens port 22 if ufw/firewalld is active.
# No network access is required.
#
# Usage:
#   sudo bash install.sh
#   sudo bash install.sh --allow-root-password
#   sudo bash install.sh --no-firewall
#   bash install.sh --dry-run
set -Eeuo pipefail

OPEN_FIREWALL=1
DRY_RUN=0
ALLOW_ROOT_PASSWORD=0

log() { printf '[ssh-offline] %s\n' "$*"; }
die() { printf '[ssh-offline] error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Offline OpenSSH server installer (Debian 13 amd64).

Usage:
  sudo bash install.sh
  sudo bash install.sh --allow-root-password
  sudo bash install.sh --no-firewall
  bash install.sh --dry-run

Options:
  --allow-root-password  add /etc/ssh/sshd_config.d/10-pwe-allow-root-password.conf
                         with PermitRootLogin yes and PasswordAuthentication yes
  --no-firewall          do not open 22/tcp in ufw/firewalld
  --dry-run              verify checksums and print commands without installing
  -h, --help             show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --allow-root-password) ALLOW_ROOT_PASSWORD=1 ;;
        --no-firewall) OPEN_FIREWALL=0 ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (use --help)" ;;
    esac
    shift
done

BUNDLE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -d "$BUNDLE_DIR/debs" ]] || die "debs/ directory not found next to install.sh"
[[ -f "$BUNDLE_DIR/SHA256SUMS" ]] || die "SHA256SUMS not found in $BUNDLE_DIR"

for tool in dpkg dpkg-deb dpkg-query sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
if [[ "$DRY_RUN" == 0 && "$EUID" -ne 0 ]]; then
    die "run as root: sudo bash $0"
fi

log "bundle: $BUNDLE_DIR"
log "verifying bundle checksums"
(cd "$BUNDLE_DIR" && sha256sum -c --quiet SHA256SUMS) ||
    die "bundle checksum verification failed (re-copy the zip)"

if [[ -f "$BUNDLE_DIR/manifest.env" ]]; then
    # shellcheck source=/dev/null
    . "$BUNDLE_DIR/manifest.env"
    log "target: ${PWE_SSH_DISTRO_ID:-debian} ${PWE_SSH_DISTRO_VERSION:-13} ${PWE_SSH_ARCH:-amd64}; packages: ${PWE_SSH_PACKAGE_COUNT:-?}"
fi

shopt -s nullglob
debs=("$BUNDLE_DIR"/debs/*.deb)
shopt -u nullglob
[[ "${#debs[@]}" -gt 0 ]] || die "no .deb files found in $BUNDLE_DIR/debs"

to_install=()
skipped=0
for deb in "${debs[@]}"; do
    pkg=$(dpkg-deb -f "$deb" Package)
    ver=$(dpkg-deb -f "$deb" Version)
    [[ -n "$pkg" && -n "$ver" ]] || die "cannot read Package/Version from $deb"
    inst=$(dpkg-query -W -f='${Status}|${Version}' "$pkg" 2>/dev/null || true)
    if [[ "$inst" == install\ ok\ installed\|* ]]; then
        instver=${inst#*|}
        if dpkg --compare-versions "$instver" ge "$ver"; then
            skipped=$((skipped + 1))
            continue
        fi
        log "upgrade: $pkg $instver -> $ver"
    else
        log "install: $pkg $ver"
    fi
    to_install+=("$deb")
done
log "selected ${#to_install[@]} package(s) to unpack/configure; skipped $skipped already installed"

ROOT_CONF=/etc/ssh/sshd_config.d/10-pwe-allow-root-password.conf
SSH_UNIT=ssh.service
have_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}
if have_systemd; then
    if systemctl is-enabled --quiet ssh.socket 2>/dev/null ||
       systemctl is-active --quiet ssh.socket 2>/dev/null; then
        SSH_UNIT=ssh.socket
    fi
fi

if [[ "$DRY_RUN" == 1 ]]; then
    if [[ "${#to_install[@]}" -gt 0 ]]; then
        printf '[dry-run] dpkg --force-confold -i'
        printf ' %q' "${to_install[@]}"
        printf '\n[dry-run] (one package at a time, then dpkg --configure --pending)\n'
    fi
    if [[ "$ALLOW_ROOT_PASSWORD" == 1 ]]; then
        log "dry-run: would write $ROOT_CONF (PermitRootLogin yes, PasswordAuthentication yes)"
    fi
    if have_systemd; then
        printf '[dry-run] systemctl enable --now %q\n' "$SSH_UNIT"
    else
        log "dry-run: systemd not running; would skip service enable"
    fi
    if [[ "$OPEN_FIREWALL" == 1 ]]; then
        log "dry-run: would open 22/tcp if ufw/firewalld is active"
    fi
    log "dry run complete; nothing changed"
    exit 0
fi

export DEBIAN_FRONTEND=noninteractive

if [[ "${#to_install[@]}" -gt 0 ]]; then
    log "installing packages"
    # Run dpkg one package at a time so packages with Pre-Depends (for example
    # systemd -> libsystemd-shared) are configured before dependents unpack.
    # A package whose ordinary Depends appears later alphabetically may be left
    # unconfigured until the final dpkg --configure --pending pass.
    for deb in "${to_install[@]}"; do
        pkg=$(dpkg-deb -f "$deb" Package)
        log "  dpkg -i $pkg"
        dpkg --force-confold -i "$deb" || log "  note: $pkg deferred to configure --pending"
    done
    log "completing pending configuration"
    dpkg --configure --pending || die "dpkg --configure failed; see output above"
    for deb in "${to_install[@]}"; do
        pkg=$(dpkg-deb -f "$deb" Package)
        st=$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)
        [[ "$st" == "install ok installed" ]] || die "package did not install cleanly: $pkg (status: ${st:-missing})"
    done
fi

status=$(dpkg-query -W -f='${Status}' openssh-server 2>/dev/null || true)
[[ "$status" == "install ok installed" ]] || die "openssh-server is not installed after dpkg (status: ${status:-missing})"

if [[ "$ALLOW_ROOT_PASSWORD" == 1 ]]; then
    mkdir -p /etc/ssh/sshd_config.d
    cat >"$ROOT_CONF" <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
EOF
    chmod 644 "$ROOT_CONF"
    log "wrote $ROOT_CONF (root password/password auth enabled)"
fi

if have_systemd; then
    systemctl enable --now "$SSH_UNIT" ||
        die "failed to enable/start $SSH_UNIT; check: systemctl status $SSH_UNIT"
else
    log "warning: systemd is not running; skipping $SSH_UNIT enable/start"
fi

if [[ "$OPEN_FIREWALL" == 1 ]]; then
    opened=0
    if command -v ufw >/dev/null 2>&1 &&
       ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw allow 22/tcp || die "ufw allow 22/tcp failed"
        opened=1
    fi
    if command -v firewall-cmd >/dev/null 2>&1 &&
       firewall-cmd --state >/dev/null 2>&1; then
        if [[ -f /usr/lib/firewalld/services/ssh.xml || -f /etc/firewalld/services/ssh.xml ]]; then
            firewall-cmd --permanent --add-service=ssh || die "firewall-cmd add-service ssh failed"
        else
            firewall-cmd --permanent --add-port=22/tcp || die "firewall-cmd add-port 22/tcp failed"
        fi
        firewall-cmd --reload || die "firewall-cmd reload failed"
        opened=1
    fi
    if [[ "$opened" == 0 ]]; then
        log "no active ufw/firewalld detected; firewall left unchanged"
    fi
else
    log "firewall changes skipped (--no-firewall)"
fi

command -v sshd >/dev/null 2>&1 || die "sshd not found after installation"
# Ensure the privilege separation directory for sshd -t (systemd normally
# creates RuntimeDirectory=/run/sshd when starting ssh.service).
mkdir -p /run/sshd
chmod 0755 /run/sshd
sshd -t || die "sshd configuration test failed"

if [[ "$ALLOW_ROOT_PASSWORD" == 1 ]]; then
    if ! sshd -T 2>/dev/null | grep -qi '^permitrootlogin yes'; then
        die "$ROOT_CONF did not take effect; check /etc/ssh/sshd_config includes sshd_config.d/*.conf"
    fi
    if have_systemd && systemctl is-active --quiet ssh.service; then
        systemctl reload ssh.service || true
    fi
fi

if have_systemd; then
    if ! systemctl is-active --quiet "$SSH_UNIT" &&
       ! systemctl is-active --quiet ssh.service; then
        die "$SSH_UNIT/ssh.service is not active; check: systemctl status $SSH_UNIT"
    fi
fi

if command -v ss >/dev/null 2>&1; then
    if ! ss -ltn 2>/dev/null | grep -Eq '[:.]22[[:space:]]'; then
        die "nothing is listening on TCP port 22; check: systemctl status $SSH_UNIT"
    fi
else
    log "warning: ss not found; skipping TCP/22 listening check"
fi

addr=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -Ev '^(127\.|$)' | head -n 1 || true)
printf '\nOffline OpenSSH server installed and enabled.\n'
printf 'Connect: ssh <user>@%s\n' "${addr:-<host-ip>}"
printf 'Effective settings:\n'
sshd -T 2>/dev/null | grep -E '^(port|permitrootlogin|passwordauthentication|pubkeyauthentication) ' |
    sed 's/^/  /' || true
if [[ "$ALLOW_ROOT_PASSWORD" != 1 ]]; then
    printf 'Root password login is left at the Debian default; use a normal user + sudo, or rerun with --allow-root-password.\n'
fi
