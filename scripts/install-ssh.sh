#!/usr/bin/env bash
# Install OpenSSH server on Debian/Ubuntu with all APT-resolved dependencies.
#
# APT resolves and installs every package openssh-server/openssh-client need;
# no separate dependency list is maintained here. The script enables ssh.service
# (or ssh.socket if already enabled/active, as on socket-activated Debian),
# opens port 22 in active ufw/firewalld, and verifies sshd config/listening.
# Existing sshd_config auth settings are not changed unless
# --allow-root-password is explicitly passed.
#
# Usage:
#   sudo bash scripts/install-ssh.sh
#   sudo bash scripts/install-ssh.sh --allow-root-password
#   sudo bash scripts/install-ssh.sh --no-firewall
#   bash scripts/install-ssh.sh --dry-run
set -Eeuo pipefail

OPEN_FIREWALL=1
DRY_RUN=0
ALLOW_ROOT_PASSWORD=0

log() { printf '[ssh-install] %s\n' "$*"; }
die() { printf '[ssh-install] error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Install OpenSSH server on Debian/Ubuntu with all dependencies from APT.

Usage:
  sudo bash scripts/install-ssh.sh
  sudo bash scripts/install-ssh.sh --allow-root-password
  sudo bash scripts/install-ssh.sh --no-firewall
  bash scripts/install-ssh.sh --dry-run

Options:
  --allow-root-password  add /etc/ssh/sshd_config.d/10-pwe-allow-root-password.conf
                         with PermitRootLogin yes and PasswordAuthentication yes
                         (off by default; allows root password SSH login)
  --no-firewall          do not open 22/tcp in ufw/firewalld
  --dry-run              print commands without installing or changing anything
  -h, --help             show this help

Packages: openssh-server, openssh-client (all dependencies resolved by APT).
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

[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
case " ${ID:-} ${ID_LIKE:-} " in
    *debian*|*ubuntu*) ;;
    *) die "unsupported distro (${PRETTY_NAME:-${ID:-unknown}}); this script supports Debian/Ubuntu" ;;
esac
command -v apt-get >/dev/null 2>&1 || die "apt-get not found"

if [[ "$DRY_RUN" == 0 && "$EUID" -ne 0 ]]; then
    die "run as root: sudo bash $0"
fi

have_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

run() {
    if [[ "$DRY_RUN" == 1 ]]; then
        printf '[dry-run]'
        printf ' %q' "$@"
        printf '\n'
    else
        "$@"
    fi
}

log "distro: ${PRETTY_NAME:-${ID:-unknown}}"
log "packages: openssh-server openssh-client (dependencies resolved by APT)"
export DEBIAN_FRONTEND=noninteractive
run apt-get update
run apt-get install -y --no-install-recommends openssh-server openssh-client

SSH_UNIT=ssh.service
if have_systemd; then
    if systemctl is-enabled --quiet ssh.socket 2>/dev/null ||
       systemctl is-active --quiet ssh.socket 2>/dev/null; then
        SSH_UNIT=ssh.socket
    fi
fi

ROOT_CONF=/etc/ssh/sshd_config.d/10-pwe-allow-root-password.conf
if [[ "$ALLOW_ROOT_PASSWORD" == 1 ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then
        log "dry-run: would write $ROOT_CONF (PermitRootLogin yes, PasswordAuthentication yes)"
    else
        mkdir -p /etc/ssh/sshd_config.d
        cat >"$ROOT_CONF" <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
EOF
        chmod 644 "$ROOT_CONF"
        log "wrote $ROOT_CONF (root password/password auth enabled)"
    fi
fi

if have_systemd; then
    run systemctl enable --now "$SSH_UNIT"
else
    log "warning: systemd is not running; skipping $SSH_UNIT enable/start"
fi

if [[ "$OPEN_FIREWALL" == 1 ]]; then
    opened=0
    if command -v ufw >/dev/null 2>&1 &&
       ufw status 2>/dev/null | grep -q '^Status: active'; then
        run ufw allow 22/tcp
        opened=1
    fi
    if command -v firewall-cmd >/dev/null 2>&1 &&
       firewall-cmd --state >/dev/null 2>&1; then
        if [[ -f /usr/lib/firewalld/services/ssh.xml || -f /etc/firewalld/services/ssh.xml ]]; then
            run firewall-cmd --permanent --add-service=ssh
        else
            run firewall-cmd --permanent --add-port=22/tcp
        fi
        run firewall-cmd --reload
        opened=1
    fi
    if [[ "$opened" == 0 ]]; then
        log "no active ufw/firewalld detected; firewall left unchanged"
    fi
else
    log "firewall changes skipped (--no-firewall)"
fi

if [[ "$DRY_RUN" == 1 ]]; then
    log "dry run complete; nothing changed"
    exit 0
fi

command -v sshd >/dev/null 2>&1 || die "sshd not found after package installation"
mkdir -p /run/sshd
chmod 0755 /run/sshd
sshd -t || die "sshd configuration test failed"

if [[ "$ALLOW_ROOT_PASSWORD" == 1 ]]; then
    if ! sshd -T 2>/dev/null | grep -qi '^permitrootlogin yes'; then
        die "$ROOT_CONF did not take effect; check that /etc/ssh/sshd_config includes sshd_config.d/*.conf"
    fi
    if have_systemd && systemctl is-active --quiet ssh.service; then
        run systemctl reload ssh.service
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
printf '\nOpenSSH server installed and enabled.\n'
printf 'Connect: ssh <user>@%s\n' "${addr:-<host-ip>}"
printf 'Effective settings:\n'
sshd -T 2>/dev/null | grep -E '^(port|permitrootlogin|passwordauthentication|pubkeyauthentication) ' |
    sed 's/^/  /' || true
if [[ "$ALLOW_ROOT_PASSWORD" != 1 ]]; then
    printf 'Root password login is left at the Debian/Ubuntu default; use a normal user + sudo, or rerun with --allow-root-password.\n'
fi
