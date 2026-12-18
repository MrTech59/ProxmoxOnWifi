#!/usr/bin/env bash
# pwe-guest-net-apply — provision routed/NAT networking for guests.
#
# Creates a dedicated Proxmox bridge with NO physical/wireless ports,
# enables IPv4 forwarding, installs the nftables/iptables NAT ruleset
# activator (proxmox-wifi-guestnat.service), and optionally configures a
# dedicated dnsmasq DHCP instance for guests. Wi-Fi is NEVER bridged —
# guest traffic is routed and masqueraded out the host uplink (Wi-Fi or
# Ethernet fallback).
#
# Invoked from the installer target hook (iso/payload/pwe-wifi-payload-apply.sh)
# after the T6 host-net apply with --target-root /target, or manually on an
# installed host with --target-root /.
#
# What it installs into the target root:
#   /etc/network/interfaces                            managed guest bridge
#                                                       block (mode preserved;
#                                                       PVE GUI/API only reads
#                                                       the main file, not
#                                                       sourced drop-ins)
#   (legacy) /etc/network/interfaces.d/zz-proxmox-wifi-guests is removed
#   /etc/sysctl.d/90-pve-wifi-guest-nat.conf           ip_forward=1 (644)
#   /etc/pve-wifi/guest.env                            metadata (644, deterministic)
#   /etc/pve-wifi/dnsmasq-guests.conf                  only with --dhcp (644)
#   /usr/local/lib/proxmox-wifi/{bin,lib,templates}    runtime payload
#   /etc/systemd/system/proxmox-wifi-guestnat.service  (+ wants symlink)
#   /etc/systemd/system/proxmox-wifi-guestdhcp.service only with --dhcp (+ wants)
#
# Usage:
#   pwe-guest-net-apply.sh --target-root /target [options]
#
# Options:
#   --target-root DIR     Target filesystem root (default: /target).
#   --bridge NAME         Guest bridge name (default: vmbr100).
#   --cidr CIDR           Guest subnet, e.g. 10.10.10.0/24 (default shown).
#                         Host/gateway address = network+1.
#   --host-ip IP          Override the bridge address (must be usable in CIDR).
#   --dhcp                Install dedicated dnsmasq guest DHCP config/unit.
#   --dhcp-range RANGE    dnsmasq range start-end (default: derived from CIDR).
#   --dhcp-lease TIME     dnsmasq lease time (default: 12h).
#   --dns IP              DNS offered to guests via DHCP (default: first
#                         nameserver in target /etc/resolv.conf, then
#                         host.env Wi-Fi DNS/gateway; 1.1.1.1 fallback with
#                         --dhcp when none is known).
#   --uplink IFACE        Pin NAT egress to one interface (default: any
#                         non-guest-bridge egress — recommended, keeps
#                         Ethernet fallback working).
#   --remove              Tear down everything this script installed
#                         (idempotent; preserves host-net and stock files).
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

usage() {
    sed -n '2,/^$/p' "$0"
}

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
        *) gn_die "unknown option '$1'"; usage >&2; exit 2 ;;
    esac
done

TARGET_ROOT=${TARGET_ROOT%/}
[[ -n "$TARGET_ROOT" ]] || TARGET_ROOT=/
[[ -d "$TARGET_ROOT" ]] || { gn_die "target root '$TARGET_ROOT' does not exist"; exit 1; }

IFACES_FILE="$TARGET_ROOT/etc/network/interfaces"
MAIN_BEGIN='# BEGIN Proxmox Wi-Fi Edition guest bridge (managed by pwe-guest-net-apply)'
MAIN_END='# END Proxmox Wi-Fi Edition guest bridge'

# Remove a previous managed bridge block from a copy of /etc/network/interfaces.
strip_guest_bridge_block() { # <in> <out>
    local in=$1 out=$2
    awk -v b="$MAIN_BEGIN" -v e="$MAIN_END" '
        $0 == b { if (inblk) bad = 1; inblk = 1; next }
        inblk && $0 == e { inblk = 0; next }
        inblk { next }
        { print }
        END { if (inblk || bad) exit 2 }
    ' "$in" >"$out"
}

# ---------------------------------------------------------------------------
# Teardown (idempotent; does not require /etc/network/interfaces to exist)
# ---------------------------------------------------------------------------
if [[ "$REMOVE" == 1 ]]; then
    if [[ -f "$IFACES_FILE" && ! -L "$IFACES_FILE" ]] &&
        grep -qxF "$MAIN_BEGIN" "$IFACES_FILE"; then
        rm_tmp=$(mktemp)
        orig_mode=$(stat -c %a "$IFACES_FILE")
        if strip_guest_bridge_block "$IFACES_FILE" "$rm_tmp"; then
            chmod "$orig_mode" "$rm_tmp"
            mv -f "$rm_tmp" "$IFACES_FILE"
        else
            rm -f "$rm_tmp"
            gn_die "malformed guest bridge block in $IFACES_FILE; remove the BEGIN/END block manually"
            exit 1
        fi
    fi
    for rel in \
        etc/network/interfaces.d/zz-proxmox-wifi-guests \
        etc/sysctl.d/90-pve-wifi-guest-nat.conf \
        etc/pve-wifi/guest.env \
        etc/pve-wifi/dnsmasq-guests.conf \
        etc/systemd/system/proxmox-wifi-guestnat.service \
        etc/systemd/system/proxmox-wifi-guestdhcp.service \
        etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestnat.service \
        etc/systemd/system/multi-user.target.wants/proxmox-wifi-guestdhcp.service \
        usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh \
        usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh \
        usr/local/lib/proxmox-wifi/templates/pve-wifi-guestnat.nft.tpl \
        usr/local/lib/proxmox-wifi/templates/dnsmasq-pve-wifi-guests.conf.tpl \
        usr/local/lib/proxmox-wifi/templates/sysctl-guest-nat.conf \
        usr/local/lib/proxmox-wifi/templates/interfaces-guests.tpl \
        usr/local/lib/proxmox-wifi/templates/proxmox-wifi-guestnat.service \
        usr/local/lib/proxmox-wifi/templates/proxmox-wifi-guestdhcp.service \
        usr/local/lib/proxmox-wifi/README-guest-net.md
    do
        rm -f "$TARGET_ROOT/$rel"
    done
    # Remove directories only when empty; host-net (T6) shares the runtime
    # tree and /etc/pve-wifi, and stock PVE shares interfaces.d/systemd.
    for rel in \
        etc/pve-wifi \
        usr/local/lib/proxmox-wifi/bin \
        usr/local/lib/proxmox-wifi/lib \
        usr/local/lib/proxmox-wifi/templates \
        usr/local/lib/proxmox-wifi
    do
        rmdir "$TARGET_ROOT/$rel" 2>/dev/null || true
    done
    gn_log "removed guest-net provisioning from $TARGET_ROOT"
    gn_warn "live kernel NAT rules are not removed from a running host; reboot or run 'systemctl stop proxmox-wifi-guestnat' before removal"
    exit 0
fi

[[ -f "$IFACES_FILE" && ! -L "$IFACES_FILE" ]] || {
    gn_die "$IFACES_FILE not found (or is a symlink); run after the installer generates it"
    exit 1
}

# ---------------------------------------------------------------------------
# Validation (all inputs/preflight checks happen before any target write)
# ---------------------------------------------------------------------------
gn_validate_bridge "$BRIDGE" || { gn_die "invalid bridge name '$BRIDGE'"; exit 2; }
gn_validate_cidr "$CIDR" || {
    gn_die "invalid CIDR '$CIDR' (guest subnet must be /30 or larger)"; exit 2; }
if [[ -z "$HOST_IP" ]]; then
    HOST_IP=$(gn_cidr_host_ip "$CIDR") || { gn_die "cannot derive host IP from $CIDR"; exit 2; }
fi
gn_validate_ipv4 "$HOST_IP" || { gn_die "invalid --host-ip '$HOST_IP'"; exit 2; }
gn_validate_host_ip "$HOST_IP" "$CIDR" || {
    gn_die "--host-ip '$HOST_IP' is not a usable address inside $CIDR"; exit 2; }
PREFIX=${CIDR#*/}
ADDR="${HOST_IP}/${PREFIX}"
gn_warn_if_suspicious_cidr "$CIDR"

if [[ -n "$UPLINK" ]]; then
    gn_validate_iface "$UPLINK" || { gn_die "invalid --uplink '$UPLINK'"; exit 2; }
    [[ "$UPLINK" != "$BRIDGE" ]] || { gn_die "--uplink must differ from --bridge '$BRIDGE'"; exit 2; }
fi
[[ "$DHCP_LEASE" =~ ^[1-9][0-9]*[smhd]?$ ]] || {
    gn_die "invalid --dhcp-lease '$DHCP_LEASE' (e.g. 12h, 30m)"; exit 2; }

if [[ -z "$DHCP_RANGE" ]]; then
    DHCP_RANGE=$(gn_default_dhcp_range "$CIDR" "$HOST_IP") || {
        gn_die "cannot derive a guest DHCP range for $CIDR with host $HOST_IP"; exit 2; }
fi
gn_validate_dhcp_range "$DHCP_RANGE" "$CIDR" "$HOST_IP" || {
    gn_die "invalid --dhcp-range '$DHCP_RANGE' for $CIDR host $HOST_IP (must be ordered, usable, and exclude the host address)"; exit 2; }

# Optional host.env metadata written earlier by T6 (non-secret).
WIFI_IFACE=''
WIFI_KERNEL=''
HOSTENV="$TARGET_ROOT/etc/pve-wifi/host.env"
if [[ -f "$HOSTENV" ]]; then
    hostenv_vals=$(
        # shellcheck disable=SC1090
        ( set +u; . "$HOSTENV" 2>/dev/null || true
          printf '%s\t%s\n' "${PWE_WIFI_IFACE:-}" "${PWE_WIFI_KERNEL_NAME:-}" )
    ) 2>/dev/null || hostenv_vals=$'\t'
    IFS=$'\t' read -r WIFI_IFACE WIFI_KERNEL <<<"$hostenv_vals" || true
fi

# DNS for DHCP: target resolv.conf, then host.env Wi-Fi DNS/gateway.
DNS_AUTO=0
if [[ -z "$DNS" ]]; then
    DNS_AUTO=1
    DNS=$(gn_target_dns "$TARGET_ROOT" 2>/dev/null || true)
fi
if [[ -n "$DNS" ]]; then
    gn_validate_ipv4 "$DNS" || { gn_die "invalid --dns '$DNS'"; exit 2; }
elif [[ "$WITH_DHCP" == 1 ]]; then
    DNS='1.1.1.1'
    gn_warn "no DNS server found in target resolv.conf/host.env; guest DHCP will advertise 1.1.1.1"
fi
if [[ "$DNS_AUTO" == 1 && -n "$DNS" && "$DNS" != '1.1.1.1' ]]; then
    gn_log "guest DNS resolved from host configuration: $DNS"
fi

DROPIN_DIR="$TARGET_ROOT/etc/network/interfaces.d"
DROPIN="$DROPIN_DIR/zz-proxmox-wifi-guests"
OWNED_MARKER='Proxmox Wi-Fi Edition'
SYSCTL_TARGET="$TARGET_ROOT/etc/sysctl.d/90-pve-wifi-guest-nat.conf"
GUESTENV_TARGET="$TARGET_ROOT/etc/pve-wifi/guest.env"
DNSMASQ_TARGET="$TARGET_ROOT/etc/pve-wifi/dnsmasq-guests.conf"
SYSTEMD_DIR="$TARGET_ROOT/etc/systemd/system"
WANTS_DIR="$SYSTEMD_DIR/multi-user.target.wants"
UNIT_NAT_TARGET="$SYSTEMD_DIR/proxmox-wifi-guestnat.service"
UNIT_DHCP_TARGET="$SYSTEMD_DIR/proxmox-wifi-guestdhcp.service"

# Scratch dir for rendered files and the stripped interfaces copy. All
# preflight validation below happens before any target write.
TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

strip_guest_bridge_block "$IFACES_FILE" "$TMP/interfaces.stripped" || {
    gn_die "malformed guest bridge block in $IFACES_FILE; remove the BEGIN/END block manually"
    exit 1
}

# Fail closed: the guest bridge must not collide with any stock/other stanza.
# Check the main interfaces file with our previous managed block stripped.
bridge_conflict_file() {
    local file
    if awk -v br="$BRIDGE" '
        /^[[:space:]]*(auto|allow-auto|allow-hotplug)[[:space:]]+/ {
            for (i = 2; i <= NF; i++) if ($i == br) found = 1
        }
        $1 == "iface" && $2 == br { found = 1 }
        END { exit(found ? 0 : 1) }
    ' "$TMP/interfaces.stripped"; then
        printf '%s\n' "$IFACES_FILE"
        return 0
    fi
    for file in "$DROPIN_DIR"/*; do
        [[ -f "$file" ]] || continue
        [[ "$file" == "$DROPIN" ]] && continue
        if awk -v br="$BRIDGE" '
            /^[[:space:]]*(auto|allow-auto|allow-hotplug)[[:space:]]+/ {
                for (i = 2; i <= NF; i++) if ($i == br) found = 1
            }
            $1 == "iface" && $2 == br { found = 1 }
            END { exit(found ? 0 : 1) }
        ' "$file"; then
            printf '%s\n' "$file"
            return 0
        fi
    done
    return 1
}
if conflict_file=$(bridge_conflict_file); then
    gn_die "bridge '$BRIDGE' is already defined in $conflict_file; choose another --bridge"
    exit 1
fi

# Fail closed: never provision guests while a Wi-Fi client NIC is bridged.
bridge_ports_over_wifi() {
    local file ports ports_lines port
    local -a port_list=()
    for file in "$TMP/interfaces.stripped" "$DROPIN_DIR"/*; do
        [[ -f "$file" ]] || continue
        [[ "$file" == "$DROPIN" ]] && continue
        # Capture awk output before looping. This script runs from the live
        # installer target hook, where the initrd mounts devtmpfs over /dev and
        # hides /dev/fd; bash process substitution fails there because it needs
        # /dev/fd. A here-string works in both the live environment and the
        # installed system (T9 F1).
        ports_lines=$(awk '
            /^[[:space:]]*bridge-ports[[:space:]]+/ {
                sub(/^[[:space:]]*bridge-ports[[:space:]]+/, "")
                print
            }
        ' "$file")
        while IFS= read -r ports; do
            port_list=()
            read -r -a port_list <<<"$ports"
            for port in "${port_list[@]}"; do
                [[ "$port" == "none" ]] && continue
                case "$port" in
                    wl*) return 0 ;;
                esac
                if [[ -n "$WIFI_IFACE" && "$port" == "$WIFI_IFACE" ]]; then
                    return 0
                fi
                if [[ -n "$WIFI_KERNEL" && "$port" == "$WIFI_KERNEL" ]]; then
                    return 0
                fi
            done
        done <<<"$ports_lines"
    done
    return 1
}
if bridge_ports_over_wifi; then
    gn_die "a bridge with a Wi-Fi interface port was detected in $IFACES_FILE or interfaces.d; Wi-Fi client mode cannot be bridged (run host-net apply first)"
    exit 1
fi

# Refuse to clobber user-owned files at our target paths; files generated by
# an earlier run of this script (identified by marker) may be regenerated.
check_owned_file() { # <dest> <expected-tmp> <label>
    local dest=$1 expected=$2 label=$3
    if [[ -L "$dest" ]]; then
        gn_die "$label path is a symlink, expected a regular file: $dest"
        return 1
    fi
    if [[ -e "$dest" && ! -f "$dest" ]]; then
        gn_die "$label path exists but is not a regular file: $dest"
        return 1
    fi
    if [[ -e "$dest" ]] && ! cmp -s "$expected" "$dest"; then
        if ! grep -qF "$OWNED_MARKER" "$dest" 2>/dev/null; then
            gn_die "conflicting $label at $dest (not generated by Proxmox Wi-Fi Edition); refusing to overwrite"
            return 1
        fi
    fi
    return 0
}

# Render every owned file before any target mutation.
PWE_TPL_BRIDGE=$BRIDGE PWE_TPL_ADDR=$ADDR \
    gn_render "$PWE_GN_HOME/templates/interfaces-guests.tpl" >"$TMP/dropin" || exit 1
cp "$PWE_GN_HOME/templates/sysctl-guest-nat.conf" "$TMP/sysctl.conf"
cp "$PWE_GN_HOME/templates/proxmox-wifi-guestnat.service" "$TMP/guestnat.service"
cp "$PWE_GN_HOME/templates/proxmox-wifi-guestdhcp.service" "$TMP/guestdhcp.service"

# Build guest.env content in a scratch root via the shared deterministic writer.
mkdir -p "$TMP/scratch"
gn_write_guestenv "$TMP/scratch" "$BRIDGE" "$CIDR" "$HOST_IP" "$PREFIX" \
    "$WITH_DHCP" "$DHCP_RANGE" "$DNS" "$UPLINK" "$DHCP_LEASE" || exit 1
cp "$TMP/scratch/etc/pve-wifi/guest.env" "$TMP/guest.env"

if [[ "$WITH_DHCP" == 1 ]]; then
    DHCP_START=${DHCP_RANGE%-*}
    DHCP_END=${DHCP_RANGE#*-}
    PWE_TPL_BRIDGE=$BRIDGE PWE_TPL_DHCP_START=$DHCP_START \
        PWE_TPL_DHCP_END=$DHCP_END PWE_TPL_DHCP_LEASE=$DHCP_LEASE \
        PWE_TPL_DNS=$DNS \
        gn_render "$PWE_GN_HOME/templates/dnsmasq-pve-wifi-guests.conf.tpl" \
        >"$TMP/dnsmasq.conf" || exit 1
fi

# Preflight destinations. The legacy interfaces.d drop-in (from older builds)
# is tolerated only when it is ours; it is removed after the bridge stanza is
# moved into the PVE-managed /etc/network/interfaces file.
check_owned_file "$DROPIN" "$TMP/dropin" "guest bridge drop-in" || exit 1
check_owned_file "$SYSCTL_TARGET" "$TMP/sysctl.conf" "sysctl drop-in" || exit 1
check_owned_file "$GUESTENV_TARGET" "$TMP/guest.env" "guest.env metadata" || exit 1
check_owned_file "$UNIT_NAT_TARGET" "$TMP/guestnat.service" "guest NAT unit" || exit 1
if [[ "$WITH_DHCP" == 1 ]]; then
    check_owned_file "$DNSMASQ_TARGET" "$TMP/dnsmasq.conf" "guest DHCP config" || exit 1
    check_owned_file "$UNIT_DHCP_TARGET" "$TMP/guestdhcp.service" "guest DHCP unit" || exit 1
fi
for p in \
    "$WANTS_DIR/proxmox-wifi-guestnat.service" \
    "$WANTS_DIR/proxmox-wifi-guestdhcp.service" \
    "$TARGET_ROOT/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh" \
    "$TARGET_ROOT/usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh" \
    "$TARGET_ROOT/usr/local/lib/proxmox-wifi/README-guest-net.md"
do
    if [[ -d "$p" && ! -L "$p" ]]; then
        gn_die "destination is a directory where a file/symlink is expected: $p"
        exit 1
    fi
done

write_tmp_file() { # <src-tmp> <dest> <mode>
    local src=$1 dest=$2 mode=$3 dir file
    dir=$(dirname -- "$dest")
    mkdir -p -- "$dir" || return 1
    file=$(mktemp "$dir/.pwe-guest.XXXXXX") || return 1
    if ! cat -- "$src" >"$file"; then
        rm -f "$file"
        return 1
    fi
    if ! chmod "$mode" "$file" || ! mv -f -- "$file" "$dest"; then
        rm -f "$file"
        return 1
    fi
}

write_if_changed() { # <src-tmp> <dest> <mode>
    local src=$1 dest=$2 mode=$3
    if [[ -f "$dest" && ! -L "$dest" ]] && cmp -s "$src" "$dest"; then
        chmod "$mode" "$dest"
        return 0
    fi
    write_tmp_file "$src" "$dest" "$mode"
}

# ---------------------------------------------------------------------------
# Apply target configuration
# ---------------------------------------------------------------------------
# 1. Write the bridge stanza into PVE's /etc/network/interfaces (not
#    interfaces.d): Proxmox VE's network API/GUI does not parse sourced files,
#    so a bridge defined only in interfaces.d is missing from VM/CT wizards.
#    Keep interfaces.d sourced for the Wi-Fi drop-in; preserve the rest/mode.
ORIG_MODE=$(stat -c %a "$IFACES_FILE")
cp "$TMP/interfaces.stripped" "$TMP/interfaces.base"
if ! grep -Eq '^[[:space:]]*(source|source-directory)[[:space:]]+/etc/network/interfaces\.d' "$TMP/interfaces.base"; then
    if [[ -s "$TMP/interfaces.base" && "$(tail -c 1 "$TMP/interfaces.base" | wc -l)" -eq 0 ]]; then
        printf '\n' >>"$TMP/interfaces.base"
    fi
    printf '\n# Proxmox Wi-Fi Edition: include interfaces.d drop-ins (Wi-Fi).\nsource /etc/network/interfaces.d/*\n' >>"$TMP/interfaces.base"
fi
cp "$TMP/interfaces.base" "$TMP/interfaces.new"
if [[ -s "$TMP/interfaces.new" && "$(tail -c 1 "$TMP/interfaces.new" | wc -l)" -eq 0 ]]; then
    printf '\n' >>"$TMP/interfaces.new"
fi
{
    printf '%s\n' "$MAIN_BEGIN"
    cat "$TMP/dropin"
    printf '%s\n' "$MAIN_END"
} >>"$TMP/interfaces.new"
write_if_changed "$TMP/interfaces.new" "$IFACES_FILE" "$ORIG_MODE"
gn_log "updated $IFACES_FILE (bridge=$BRIDGE addr=$ADDR bridge-ports none)"
if [[ -e "$DROPIN" || -L "$DROPIN" ]]; then
    rm -f "$DROPIN"
    gn_log "removed legacy $DROPIN"
fi

# 2. Sysctl and metadata.
write_if_changed "$TMP/sysctl.conf" "$SYSCTL_TARGET" 644
gn_log "wrote $SYSCTL_TARGET (ip_forward=1)"
write_if_changed "$TMP/guest.env" "$GUESTENV_TARGET" 644
gn_log "wrote $GUESTENV_TARGET (bridge=$BRIDGE cidr=$CIDR dhcp=$WITH_DHCP)"

# 3. Systemd service units (+ enabling wants symlinks).
write_if_changed "$TMP/guestnat.service" "$UNIT_NAT_TARGET" 644
mkdir -p "$WANTS_DIR"
ln -sfn "../proxmox-wifi-guestnat.service" "$WANTS_DIR/proxmox-wifi-guestnat.service"
gn_log "installed proxmox-wifi-guestnat.service (enabled for multi-user.target)"

DNSMASQ_NOTE=''
if [[ "$WITH_DHCP" == 1 ]]; then
    write_if_changed "$TMP/dnsmasq.conf" "$DNSMASQ_TARGET" 644
    gn_log "wrote $DNSMASQ_TARGET (range=$DHCP_RANGE lease=$DHCP_LEASE dns=$DNS)"
    write_if_changed "$TMP/guestdhcp.service" "$UNIT_DHCP_TARGET" 644
    ln -sfn "../proxmox-wifi-guestdhcp.service" "$WANTS_DIR/proxmox-wifi-guestdhcp.service"
    gn_log "installed proxmox-wifi-guestdhcp.service (dedicated dnsmasq; enabled)"
    if [[ -x "$TARGET_ROOT/usr/sbin/dnsmasq" || -x "$TARGET_ROOT/sbin/dnsmasq" ]] ||
        { [[ -f "$TARGET_ROOT/var/lib/dpkg/status" ]] &&
          awk '
            /^Package: (dnsmasq|dnsmasq-base)$/ { pkg = 1 }
            pkg && /^Status: install ok installed/ { found = 1 }
            /^$/ { pkg = 0 }
            END { exit(found ? 0 : 1) }
          ' "$TARGET_ROOT/var/lib/dpkg/status"; }; then
        DNSMASQ_NOTE='dnsmasq detected on target'
        gn_log "dnsmasq binary present on target; guest DHCP unit will serve $DHCP_RANGE"
    else
        DNSMASQ_NOTE='dnsmasq NOT installed on target'
        gn_warn "guest DHCP config/unit installed but dnsmasq is absent from the target;"
        gn_warn "unit stays condition-skipped until dnsmasq-base/dnsmasq is installed"
        gn_warn "(post-install: 'apt-get install dnsmasq-base' then reboot/start proxmox-wifi-guestdhcp),"
        gn_warn "or configure guest addresses statically: ${HOST_IP} gateway, DNS $DNS."
    fi
else
    # Remove DHCP files from an earlier --dhcp apply; never touch unrelated files.
    if [[ -f "$DNSMASQ_TARGET" ]] && grep -qF "$OWNED_MARKER" "$DNSMASQ_TARGET"; then
        rm -f "$DNSMASQ_TARGET"
    fi
    if [[ -f "$UNIT_DHCP_TARGET" ]] && grep -qF "$OWNED_MARKER" "$UNIT_DHCP_TARGET"; then
        rm -f "$UNIT_DHCP_TARGET"
    fi
    if [[ -L "$WANTS_DIR/proxmox-wifi-guestdhcp.service" ]]; then
        rm -f "$WANTS_DIR/proxmox-wifi-guestdhcp.service"
    fi
fi

# 4. Runtime payload.
RUNTIME_DIR="$TARGET_ROOT/usr/local/lib/proxmox-wifi"
mkdir -p "$RUNTIME_DIR/bin" "$RUNTIME_DIR/lib" "$RUNTIME_DIR/templates"
install -m 755 "$PWE_GN_HOME/bin/pwe-guestnat-apply.sh" "$RUNTIME_DIR/bin/pwe-guestnat-apply.sh"
install -m 644 "$PWE_GN_HOME/lib/pwe-guestnet-common.sh" "$RUNTIME_DIR/lib/pwe-guestnet-common.sh"
for t in "$PWE_GN_HOME"/templates/*; do
    [[ -f "$t" ]] || continue
    install -m 644 "$t" "$RUNTIME_DIR/templates/$(basename -- "$t")"
done
if [[ -f "$PWE_GN_HOME/README.md" ]]; then
    install -m 644 "$PWE_GN_HOME/README.md" "$RUNTIME_DIR/README-guest-net.md"
fi
gn_log "installed runtime payload under $RUNTIME_DIR"

gn_log "guest NAT provisioning applied (bridge=$BRIDGE cidr=$CIDR host=$ADDR uplink=${UPLINK:-auto} dhcp=$WITH_DHCP $DNSMASQ_NOTE)"
cat <<EOF

Next steps on the installed host:
  1. Reboot (or: ifreload -a && systemctl restart proxmox-wifi-guestnat).
  2. In the Proxmox GUI, set each VM/CT NIC bridge to '$BRIDGE'.
  3. Guests: gateway/DNS '$HOST_IP' / '$DNS'.
EOF
if [[ "$WITH_DHCP" == 1 ]]; then
    cat <<EOF
     With dnsmasq installed on the target, guests receive $DHCP_RANGE via DHCP
     (DNS $DNS). Without dnsmasq, configure static addresses in $CIDR.
EOF
else
    cat <<EOF
     Configure static guest addresses in $CIDR (e.g. 10.10.10.50/24); re-run
     with --dhcp to enable guest DHCP once dnsmasq-base/dnsmasq is installed.
EOF
fi
cat <<EOF
  4. Verify:  pwe-guestnat-apply.sh status   (or 'systemctl status proxmox-wifi-guestnat')
See /usr/local/lib/proxmox-wifi/README-guest-net.md for packet flow,
testing, rollback, and Ethernet-fallback behavior.
EOF
