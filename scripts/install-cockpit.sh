#!/usr/bin/env bash
# Install Cockpit on Debian/Ubuntu using the distro's official packages,
# enable cockpit.socket, open the firewall if active, and print the URL.
#
# Default: installs the core Cockpit package without recommends (so it does
# NOT pull NetworkManager on netplan/ifupdown hosts). If NetworkManager is
# already active, cockpit-networkmanager is added for the Network page.
#
# Usage:
#   sudo bash scripts/install-cockpit.sh
#   sudo bash scripts/install-cockpit.sh --with-networkmanager
#   sudo bash scripts/install-cockpit.sh --no-firewall
#   bash scripts/install-cockpit.sh --dry-run
set -Eeuo pipefail

WITH_NM=auto   # auto | yes | no
OPEN_FIREWALL=1
DRY_RUN=0

log() { printf '[cockpit-install] %s\n' "$*"; }
die() { printf '[cockpit-install] error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Install Cockpit on Debian/Ubuntu using the distro's official packages,
enable cockpit.socket, open the firewall if active, and print the URL.

Default: installs the core Cockpit package without recommends (so it does
NOT pull NetworkManager on netplan/ifupdown hosts). If NetworkManager is
already active, cockpit-networkmanager is added for the Network page.

Usage:
  sudo bash scripts/install-cockpit.sh
  sudo bash scripts/install-cockpit.sh --with-networkmanager
  sudo bash scripts/install-cockpit.sh --no-firewall
  bash scripts/install-cockpit.sh --dry-run

Options:
  --with-networkmanager     install cockpit-networkmanager (pulls NetworkManager if absent)
  --without-networkmanager  skip cockpit-networkmanager even if NetworkManager is active
  --no-firewall             do not open 9090/tcp in ufw/firewalld
  --dry-run                 print commands without installing or changing anything
  -h, --help                show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-networkmanager) WITH_NM=yes ;;
        --without-networkmanager) WITH_NM=no ;;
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

nm_active() {
    have_systemd && command -v nmcli >/dev/null 2>&1 &&
        systemctl is-active --quiet NetworkManager 2>/dev/null
}

case "$WITH_NM" in
    auto)
        if nm_active; then WITH_NM=yes; else WITH_NM=no; fi
        ;;
    yes|no) ;;
    *) die "internal error: invalid WITH_NM=$WITH_NM" ;;
esac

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
pkgs=(cockpit)
if [[ "$WITH_NM" == yes ]]; then
    pkgs+=(cockpit-networkmanager)
    if ! nm_active; then
        log "note: cockpit-networkmanager will pull NetworkManager; do not use with an ifupdown/netplan-only host unless intended"
    fi
else
    log "network page module: skipped (NetworkManager not active; use --with-networkmanager to install it)"
fi
log "packages: ${pkgs[*]}"

export DEBIAN_FRONTEND=noninteractive
run apt-get update
run apt-get install -y --no-install-recommends "${pkgs[@]}"

if have_systemd; then
    run systemctl enable --now cockpit.socket
    if [[ "$DRY_RUN" == 0 ]]; then
        systemctl is-active --quiet cockpit.socket ||
            die "cockpit.socket is not active; check: systemctl status cockpit.socket"
    fi
else
    log "warning: systemd is not running; skipping cockpit.socket enable/start"
fi

if [[ "$OPEN_FIREWALL" == 1 ]]; then
    opened=0
    if command -v ufw >/dev/null 2>&1 &&
       ufw status 2>/dev/null | grep -q '^Status: active'; then
        run ufw allow 9090/tcp
        opened=1
    fi
    if command -v firewall-cmd >/dev/null 2>&1 &&
       firewall-cmd --state >/dev/null 2>&1; then
        if [[ -f /usr/lib/firewalld/services/cockpit.xml || -f /etc/firewalld/services/cockpit.xml ]]; then
            run firewall-cmd --permanent --add-service=cockpit
        else
            run firewall-cmd --permanent --add-port=9090/tcp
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

addr=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -Ev '^(127\.|$)' | head -n 1 || true)
printf '\nCockpit installed.\n'
printf 'URL: https://%s:9090/\n' "${addr:-<host-ip>}"
printf 'Login with a Linux username/password (PAM); accept the self-signed TLS warning.\n'
