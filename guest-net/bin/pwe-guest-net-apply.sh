#!/usr/bin/env bash
# pwe-guest-net-apply — provision routed/NAT networking for guests.
#
# Creates a dedicated Proxmox bridge with NO physical/wireless ports,
# enables IPv4 forwarding, installs the nftables NAT ruleset activator
# (proxmox-wifi-guestnat.service), and optionally configures dnsmasq DHCP
# for guests. Wi-Fi is NEVER bridged — guest traffic is routed and
# masqueraded out the host uplink (Wi-Fi or Ethernet fallback).
#
# Runs inside the installer environment after extract_data() with
# --target-root /target, or on an installed host with --target-root /
# (default /target matches the T5 host-net convention; pass / explicitly
# for post-install use).
#
# What it installs into the target root:
#   /etc/network/interfaces.d/zz-proxmox-wifi-guests   bridge stanza (644)
#   /etc/sysctl.d/90-pve-wifi-guest-nat.conf           ip_forward=1 (644)
#   /etc/pve-wifi/guest.env                            metadata (644)
#   /etc/dnsmasq.d/pve-wifi-guests.conf                only with --dhcp
#   /usr/local/lib/proxmox-wifi/{bin,lib,templates}    runtime payload
#   /etc/systemd/system/proxmox-wifi-guestnat.service  (+ wants symlink)
#
# Usage:
#   pwe-guest-net-apply.sh --target-root /target [options]
#
# Options:
#   --target-root DIR     Target filesystem root (default: /target).
#   --bridge NAME         Guest bridge name (default: vmbr100).
#   --cidr CIDR           Guest subnet, e.g. 10.10.10.0/24 (default shown).
#                         Host/gateway address = network+1.
#   --host-ip IP          Override the bridge address (default: derived).
#   --dhcp                Install dnsmasq DHCP config for guests.
#   --dhcp-range RANGE    dnsmasq range start-end (default: .100-.200 of CIDR).
#   --dhcp-lease TIME     dnsmasq lease time (default: 12h).
#   --dns IP              DNS offered to guests via DHCP (default: first
#                         nameserver in target /etc/resolv.conf).
#   --uplink IFACE        Pin NAT egress to one interface (default: any
#                         non-guest-bridge egress — recommended, keeps
#                         Ethernet fallback working).
#   --remove              Tear down everything this script installed.
#   --help                Show this help.

set -Eeuo pipefail
umask 022

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_GN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-guestnet-common.sh
source "$PWE_GN_HOME/lib/pwe-guestnet-common.sh"

TARGET_ROOT=${PWE_GN_TARGET_ROOT:-/target}
BRIDGE=${PWE_GN_DEFAULT_BRIDGE}
CIDR=${PWE_GN_DEFAULT_CIDR}
HOST_IP=''
WITH_DHCP=0
DHCP_RANGE=''
DHCP_LEASE='12h'
DNS=''
UPLINK=''
REMOVE=0

usage() { sed -n '2,40p' "$0"; }

while (($#)); do
    case "$1" in
        --target-root) TARGET_ROOT=$2; shift 2 ;;
        --bridge) BRIDGE=$2; shift 2 ;;
        --cidr) CIDR=$2; shift 2 ;;
        --host-ip) HOST_IP=$2; shift 2 ;;
        --dhcp) WITH_DHCP=1; shift ;;
        --dhcp-range) DHCP_RANGE=$2; shift 2 ;;
        --dhcp-lease) DHCP_LEASE=$2; shift 2 ;;
        --dns) DNS=$2; shift 2 ;;
        --uplink) UPLINK=$2; shift 2 ;;
        --remove) REMOVE=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) gn_die "unknown option '$1'"; usage; exit 2 ;;
    esac
done

TARGET_ROOT=${TARGET_ROOT%/}
[[ -n "$TARGET_ROOT" ]] || TARGET_ROOT=/
[[ -d "$TARGET_ROOT" ]] || { gn_die "target root '$TARGET_ROOT' does not exist"; exit 1; }

IFACES_FILE="$TARGET_ROOT/etc/network/interfaces"
[[ -f "$IFACES_FILE" ]] || {
    gn_die "$IFACES_FILE not found; run after the installer generates it"
    exit 1
}

# ---------------------------------------------------------------------------
# Teardown
# ---------------------------------------------------------------------------
if [[ "$REMOVE" == 1 ]]; then
    rm -f "$TARGET_ROOT/etc/network/interfaces.d/zz-proxmox-wifi-guests" \
          "$TARGET_ROOT/etc/sysctl.d/90-pve-wifi-guest-nat.conf" \
          "$TARGET_ROOT/etc/pve-wifi/guest.env" \
          "$TARGET_ROOT/etc/dnsmasq.d/pve-wifi-guests.conf" \
          "$TARGET_ROOT/etc/systemd/system/proxmox-wifi-guestnat.service" \
          "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestnat.service"
    rmdir "$TARGET_ROOT/etc/network/interfaces.d" 2>/dev/null || true
    rmdir "$TARGET_ROOT/etc/dnsmasq.d" 2>/dev/null || true
    # Remove only the files this component owns; host-net (T5) shares
    # /usr/local/lib/proxmox-wifi and must be left intact.
    rm -f "$TARGET_ROOT/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/templates/pve-wifi-guestnat.nft.tpl" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/templates/dnsmasq-pve-wifi-guests.conf.tpl" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/templates/sysctl-guest-nat.conf" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/README-guest-net.md"
    rmdir "$TARGET_ROOT/usr/local/lib/proxmox-wifi/bin" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/lib" \
          "$TARGET_ROOT/usr/local/lib/proxmox-wifi/templates" 2>/dev/null || true
    gn_log "removed guest-net provisioning from $TARGET_ROOT"
    gn_warn "runtime NAT rules are per-boot; also run 'pwe-guestnat-apply.sh stop' on the live system"
    exit 0
fi

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------
gn_validate_bridge "$BRIDGE" || { gn_die "invalid bridge name '$BRIDGE'"; exit 2; }
gn_validate_cidr "$CIDR" || { gn_die "invalid CIDR '$CIDR'"; exit 2; }
[[ "$CIDR" != *"/31"* && "$CIDR" != *"/32"* ]] || {
    gn_die "guest subnet must be /30 or larger"; exit 2; }
if [[ -z "$HOST_IP" ]]; then
    HOST_IP=$(gn_cidr_host_ip "$CIDR") || { gn_die "cannot derive host IP from $CIDR"; exit 2; }
fi
gn_validate_ipv4 "$HOST_IP" || { gn_die "invalid --host-ip '$HOST_IP'"; exit 2; }
PREFIX=${CIDR#*/}
ADDR="${HOST_IP}/${PREFIX}"
gn_warn_if_suspicious_cidr "$CIDR"
if [[ -n "$UPLINK" ]]; then
    gn_validate_iface "$UPLINK" || { gn_die "invalid --uplink '$UPLINK'"; exit 2; }
fi
if [[ -n "$DHCP_LEASE" && ! "$DHCP_LEASE" =~ ^[0-9]+[smhd]?$ ]]; then
    gn_die "invalid --dhcp-lease '$DHCP_LEASE' (e.g. 12h, 30m)"; exit 2
fi

# DNS default: first nameserver in the target's resolv.conf.
if [[ -z "$DNS" ]]; then
    DNS=$(gn_first_dns "$TARGET_ROOT/etc/resolv.conf" 2>/dev/null || true)
fi
if [[ -n "$DNS" ]]; then
    gn_validate_ipv4 "$DNS" || { gn_die "invalid --dns '$DNS'"; exit 2; }
fi

# DHCP range default: third and fourth octets -> .100-.200 of the CIDR.
if [[ -z "$DHCP_RANGE" ]]; then
    NET=$(gn_cidr_network "$CIDR")
    DHCP_RANGE="${NET%.*}.100-${NET%.*}.200"
fi
if [[ "$DHCP_RANGE" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}-([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    : # ok
else
    gn_die "invalid --dhcp-range '$DHCP_RANGE' (expected start-end IPv4)"; exit 2
fi

# ---------------------------------------------------------------------------
# Ensure /etc/network/interfaces sources interfaces.d (needed for the
# bridge drop-in). PVE 9 generates the source line; add it defensively.
# ---------------------------------------------------------------------------
if ! grep -Eq '^[[:space:]]*source[[:space:]]+/etc/network/interfaces\.d' "$IFACES_FILE"; then
    printf '\n# Proxmox Wi-Fi Edition: include interfaces.d drop-ins (guest bridge).\nsource /etc/network/interfaces.d/*\n' >>"$IFACES_FILE"
    gn_log "added 'source /etc/network/interfaces.d/*' to $IFACES_FILE"
fi

# ---------------------------------------------------------------------------
# Bridge stanza (interfaces.d drop-in)
# ---------------------------------------------------------------------------
DROPIN_DIR="$TARGET_ROOT/etc/network/interfaces.d"
DROPIN="$DROPIN_DIR/zz-proxmox-wifi-guests"
mkdir -p "$DROPIN_DIR"
PWE_TPL_BRIDGE=$BRIDGE PWE_TPL_ADDR=$ADDR \
    gn_render "$PWE_GN_HOME/templates/interfaces-guests.tpl" >"$DROPIN" || exit 1
chmod 644 "$DROPIN"
gn_log "wrote $DROPIN (bridge=$BRIDGE addr=$ADDR)"

# ---------------------------------------------------------------------------
# sysctl: ip_forward
# ---------------------------------------------------------------------------
SYSCTL_DIR="$TARGET_ROOT/etc/sysctl.d"
mkdir -p "$SYSCTL_DIR"
install -m 644 "$PWE_GN_HOME/templates/sysctl-guest-nat.conf" \
    "$SYSCTL_DIR/90-pve-wifi-guest-nat.conf"
gn_log "wrote $SYSCTL_DIR/90-pve-wifi-guest-nat.conf (ip_forward=1)"

# ---------------------------------------------------------------------------
# guest.env metadata
# ---------------------------------------------------------------------------
gn_write_guestenv "$TARGET_ROOT" "$BRIDGE" "$CIDR" "$HOST_IP" "$PREFIX" \
    "$WITH_DHCP" "$DHCP_RANGE" "$DNS" "$UPLINK" || exit 1
gn_log "wrote $(gn_guestenv_path | sed "s|^/etc|$TARGET_ROOT/etc|") (bridge=$BRIDGE cidr=$CIDR)"

# ---------------------------------------------------------------------------
# Optional dnsmasq DHCP for guests
# ---------------------------------------------------------------------------
DNSMASQ_NOTE=''
if [[ "$WITH_DHCP" == 1 ]]; then
    DNSMASQ_DIR="$TARGET_ROOT/etc/dnsmasq.d"
    mkdir -p "$DNSMASQ_DIR"
    PWE_TPL_BRIDGE=$BRIDGE PWE_TPL_DHCP_RANGE=$DHCP_RANGE \
        PWE_TPL_LEASE=$DHCP_LEASE PWE_TPL_DNS=${DNS:-1.1.1.1} \
        gn_render "$PWE_GN_HOME/templates/dnsmasq-pve-wifi-guests.conf.tpl" \
        >"$DNSMASQ_DIR/pve-wifi-guests.conf" || exit 1
    chmod 644 "$DNSMASQ_DIR/pve-wifi-guests.conf"
    gn_log "wrote $DNSMASQ_DIR/pve-wifi-guests.conf (range=$DHCP_RANGE dns=${DNS:-1.1.1.1})"

    # Enable dnsmasq at boot if the package is installed on the target.
    if [[ -f "$TARGET_ROOT/var/lib/dpkg/status" ]] && \
       grep -A20 '^Package: dnsmasq$' "$TARGET_ROOT/var/lib/dpkg/status" | \
           grep -q '^Status: install ok installed'; then
        mkdir -p "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants"
        # dnsmasq.service lives in /lib/systemd/system on Debian/PVE.
        ln -sfn "/lib/systemd/system/dnsmasq.service" \
            "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants/dnsmasq.service" || true
        DNSMASQ_NOTE='dnsmasq enabled'
        gn_log "enabled dnsmasq.service on target"
    else
        DNSMASQ_NOTE='dnsmasq NOT installed on target — install it post-install'
        gn_warn "dnsmasq config written but dnsmasq package not found on target;"
        gn_warn "run 'apt-get install dnsmasq && systemctl enable --now dnsmasq' after install,"
        gn_warn "or re-run without --dhcp and assign guest IPs statically."
    fi
fi

# ---------------------------------------------------------------------------
# Runtime payload + systemd unit
# ---------------------------------------------------------------------------
RUNTIME_DIR="$TARGET_ROOT/usr/local/lib/proxmox-wifi"
mkdir -p "$RUNTIME_DIR/bin" "$RUNTIME_DIR/lib" "$RUNTIME_DIR/templates"
install -m 755 "$PWE_GN_HOME/bin/pwe-guestnat-apply.sh" "$RUNTIME_DIR/bin/pwe-guestnat-apply.sh"
install -m 644 "$PWE_GN_HOME/lib/pwe-guestnet-common.sh" "$RUNTIME_DIR/lib/pwe-guestnet-common.sh"
for t in pve-wifi-guestnat.nft.tpl dnsmasq-pve-wifi-guests.conf.tpl; do
    install -m 644 "$PWE_GN_HOME/templates/$t" "$RUNTIME_DIR/templates/$t"
done
install -m 644 "$PWE_GN_HOME/templates/sysctl-guest-nat.conf" \
    "$RUNTIME_DIR/templates/sysctl-guest-nat.conf"
# Copy this README next to the runtime payload for on-target reference.
if [[ -f "$PWE_GN_HOME/README.md" ]]; then
    install -m 644 "$PWE_GN_HOME/README.md" "$RUNTIME_DIR/README-guest-net.md"
fi
# Host-net lib may also be present; the runtime script tolerates its absence.
if [[ -f "$TARGET_ROOT/usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh" ]]; then
    : # already there from T5; leave untouched
fi

SYSTEMD_DIR="$TARGET_ROOT/etc/systemd/system"
mkdir -p "$SYSTEMD_DIR/multi-user.target.wants"
install -m 644 "$PWE_GN_HOME/templates/proxmox-wifi-guestnat.service" \
    "$SYSTEMD_DIR/proxmox-wifi-guestnat.service"
ln -sfn "../proxmox-wifi-guestnat.service" \
    "$SYSTEMD_DIR/multi-user.target.wants/proxmox-wifi-guestnat.service"
gn_log "installed proxmox-wifi-guestnat.service (enabled for multi-user.target)"

gn_log "guest NAT provisioning applied (bridge=$BRIDGE cidr=$CIDR uplink=${UPLINK:-auto} dhcp=$WITH_DHCP $DNSMASQ_NOTE)"
cat <<EOF

Next steps on the installed host:
  1. Reboot (or: ifreload -a && systemctl restart proxmox-wifi-guestnat).
  2. In the Proxmox GUI, set each VM/CT NIC bridge to '$BRIDGE'.
  3. Guests obtain $ADDR via ${WITH_DHCP:+DHCP}${WITH_DHCP:-static config}.
  4. Verify:  pwe-guestnat-apply.sh status   (or 'systemctl status proxmox-wifi-guestnat')
See /usr/local/lib/proxmox-wifi/README-guest-net.md for packet flow,
testing, and rollback.
EOF
