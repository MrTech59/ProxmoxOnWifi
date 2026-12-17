#!/usr/bin/env bash
# pwe-host-net-apply — write persistent host wireless configuration.
#
# Runs inside the installer environment after extract_data() (via the
# proxinstall hostnet hook patch) with --target-root /target, and can also
# be re-run manually on an installed host with --target-root /.
#
# What it installs into the target root:
#   /etc/network/interfaces.d/zz-proxmox-wifi   (non-mgmt Wi-Fi only, mode 600)
#   /etc/network/interfaces                    (mgmt Wi-Fi: stanza rewrite)
#   /etc/systemd/network/10-proxmox-wifi.link  (stable name, e.g. wlan0)
#   /etc/pve-wifi/host.env                     (non-secret metadata for T6)
#   /etc/pve-wifi/dns-from-dhcp                (only with --dhcp-dns)
#   /etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi
#   /etc/systemd/system/proxmox-wifi-verify.service (+ wants symlink)
#   /usr/local/lib/proxmox-wifi/{bin,lib,templates}  (repair + firstboot)
#
# Usage:
#   pwe-host-net-apply.sh --target-root /target [--state-dir DIR]
#                         [--dhcp-dns] [--canon-name wlan0]

set -Eeuo pipefail
umask 077

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh"

TARGET_ROOT=${PWE_HN_TARGET_ROOT:-/target}
STATE_DIR=${PWE_HN_STATE_DIR:-/run/proxmox-wifi}
CANON_NAME=''
DHCP_DNS=0

usage() {
    sed -n '2,20p' "$0"
    cat <<'EOF'
Options:
  --target-root DIR   Target filesystem root (default: /target).
  --state-dir DIR     Installer Wi-Fi state dir (default: /run/proxmox-wifi).
  --canon-name NAME   Force canonical interface name (default: auto wlanN).
  --dhcp-dns          Let the Wi-Fi DHCP lease manage /etc/resolv.conf.
  --help              Show this help.
EOF
}

while (($#)); do
    case "$1" in
        --target-root) TARGET_ROOT=$2; shift 2 ;;
        --state-dir) STATE_DIR=$2; shift 2 ;;
        --canon-name) CANON_NAME=$2; shift 2 ;;
        --dhcp-dns) DHCP_DNS=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) hn_die "unknown option '$1'"; usage; exit 2 ;;
    esac
done

export PWE_HN_TARGET_ROOT="$TARGET_ROOT"
export PWE_HN_STATE_DIR="$STATE_DIR"
export PWE_HN_LIB="$PWE_HN_HOME"

[[ -d "$TARGET_ROOT" ]] || {
    hn_die "target root '$TARGET_ROOT' does not exist"
    exit 1
}
[[ -f "$TARGET_ROOT/etc/network/interfaces" ]] || {
    hn_die "$TARGET_ROOT/etc/network/interfaces not found; run after the installer generates it"
    exit 1
}

hn_load_result || exit 1

IFACE_KERNEL=$interface
SSID=$ssid
METHOD=$method
IPADDR=$ip
PREFIX=$prefix
GATEWAY=$gateway
DNS=$dns

# Open-network detection: no PSK file was written for open networks.
PSK=''
OPEN=0
if [[ -r "$STATE_DIR/psk" ]]; then
    IFS= read -r PSK <"$STATE_DIR/psk" || true
else
    OPEN=1
fi

# Validate again explicitly; result.env was machine-written but be safe.
hn_validate_iface "$IFACE_KERNEL" || { hn_die "invalid interface '$IFACE_KERNEL'"; exit 2; }
hn_validate_ssid "$SSID" || { hn_die "invalid SSID"; exit 2; }
if [[ "$OPEN" == 0 ]]; then
    hn_validate_psk "$PSK" || { hn_die "stored PSK failed validation"; exit 2; }
fi
if [[ "$METHOD" == static ]]; then
    hn_validate_cidr "${IPADDR}/${PREFIX:-24}" || { hn_die "invalid static CIDR in result"; exit 2; }
    [[ -z "$GATEWAY" ]] || hn_validate_ipv4 "$GATEWAY" || { hn_die "invalid gateway"; exit 2; }
    hn_validate_dns_list "$DNS" || { hn_die "invalid DNS list"; exit 2; }
fi

MAC=$(hn_result_mac "$IFACE_KERNEL") || {
    hn_warn "could not determine MAC for $IFACE_KERNEL; .link pinning will be skipped"
    MAC=''
}

# --- canonical name ---------------------------------------------------------
# Idempotency: if a previous apply already pinned this MAC to a name, reuse it.
EXISTING_LINK="$TARGET_ROOT/etc/systemd/network/10-proxmox-wifi.link"
if [[ -z "$CANON_NAME" && -n "$MAC" && -f "$EXISTING_LINK" ]]; then
    LINK_MAC=$(awk -F= '/^MACAddress=/{gsub(/[ \t]/,"",$2); print $2; exit}' "$EXISTING_LINK")
    LINK_NAME=$(awk -F= '/^Name=/{gsub(/[ \t]/,"",$2); print $2; exit}' "$EXISTING_LINK")
    if [[ "$LINK_MAC" == "$MAC" && -n "$LINK_NAME" ]]; then
        CANON_NAME=$LINK_NAME
    fi
fi
if [[ -n "$CANON_NAME" ]]; then
    hn_validate_iface "$CANON_NAME" || { hn_die "invalid --canon-name '$CANON_NAME'"; exit 2; }
else
    CANON_NAME=$(hn_choose_canon_name "$TARGET_ROOT" "$IFACE_KERNEL") || exit 1
fi

IFACES_FILE="$TARGET_ROOT/etc/network/interfaces"

# --- role detection ---------------------------------------------------------
# The installer writes the management stanza as 'iface <dev> inet static'
# (or inet6). The Wi-Fi interface becomes management only if ipconf selected
# it; otherwise it appears as a dead 'iface <dev> inet manual' line that we
# must remove before adding our own stanza.
ROLE='uplink'
MGMT_DEV=''
MGMT_DONE=0
if grep -Eq "^iface[[:space:]]+${IFACE_KERNEL}[[:space:]]+inet6?[[:space:]]+static" "$IFACES_FILE"; then
    ROLE='mngmt'
    MGMT_DEV=$IFACE_KERNEL
elif [[ "$CANON_NAME" != "$IFACE_KERNEL" ]] &&
    grep -Eq "^iface[[:space:]]+${CANON_NAME}[[:space:]]+inet6?[[:space:]]+static" "$IFACES_FILE" &&
    awk -v dev="$CANON_NAME" -v ssid="$SSID" '
        /^auto[ \t]/ || /^iface[ \t]/ || /^source[ \t]/ { inst=0 }
        $0 ~ "^iface[ \\t]+" dev "[ \\t]" { inst=1 }
        inst && /wpa-ssid/ && index($0, ssid) > 0 { found=1 }
        END { exit found ? 0 : 1 }
    ' "$IFACES_FILE"; then
    # Re-run after a previous mgmt apply: stanza already renamed+configured.
    ROLE='mngmt'
    MGMT_DEV=$CANON_NAME
    MGMT_DONE=1
fi

PSK_HASH=''
if [[ "$OPEN" == 0 ]]; then
    PSK_HASH=$(hn_psk_hash "$SSID" "$PSK") || PSK_HASH=''
    if [[ -z "$PSK_HASH" ]]; then
        hn_warn "wpa_passphrase unavailable; storing plaintext PSK (mode 600 files only)"
        PSK_HASH=$PSK
    fi
fi

# --- interfaces.d drop-in (uplink role) -------------------------------------
if [[ "$ROLE" == uplink ]]; then
    DROPIN_DIR="$TARGET_ROOT/etc/network/interfaces.d"
    DROPIN="$DROPIN_DIR/zz-proxmox-wifi"
    mkdir -p "$DROPIN_DIR"
    RENDERED=$(hn_render_dropin "$CANON_NAME" "$SSID" "$METHOD" "$IPADDR" "$PREFIX" \
        "$GATEWAY" "$DNS" "$PSK_HASH" "$OPEN") || exit 1
    printf '%s' "$RENDERED" >"$DROPIN" || exit 1
    chmod 600 "$DROPIN"
    hn_log "wrote $DROPIN (role=uplink, method=$METHOD)"
fi

# --- management stanza rewrite ----------------------------------------------
# Rename the kernel interface name to the canonical name inside the mgmt
# stanza and append the ifupdown2 wireless options. Addressing stays exactly
# as the installer generated it (static, from the ipconf page).
if [[ "$ROLE" == mngmt && "$MGMT_DONE" == 0 ]]; then
    perl - "$IFACES_FILE" "$MGMT_DEV" "$CANON_NAME" "$SSID" "$PSK_HASH" "$OPEN" <<'PERLEOF'
use strict;
use warnings;

my ($file, $dev, $canon, $ssid, $psk_hash, $open) = @ARGV;

open my $in, '<', $file or die "cannot read $file: $!";
my @lines = <$in>;
close $in;

my $escape = sub {
    my ($v) = @_;
    $v =~ s/\\/\\\\/g;
    $v =~ s/"/\\"/g;
    return $v;
};

my @wpa;
if ($open) {
    push @wpa, "    wpa-key-mgmt NONE\n";
} else {
    push @wpa,
        "    wireless-mode managed\n",
        "    wpa-driver nl80211\n",
        "    wpa-key-mgmt WPA-PSK\n",
        "    wpa-proto RSN\n",
        "    wpa-pairwise CCMP\n",
        "    wpa-group CCMP\n",
        "    wpa-scan-ssid 1\n",
        "    wpa-psk \"" . $escape->($psk_hash) . "\"\n",
        "    wpa-ssid \"" . $escape->($ssid) . "\"\n";
}
# wireless-mode applies to open networks too; prepend it for that case.
if ($open) {
    @wpa = ("    wireless-mode managed\n", "    wpa-driver nl80211\n", @wpa,
        "    wpa-ssid \"" . $escape->($ssid) . "\"\n");
}

my $in_stanza = 0;
my @out;
for my $line (@lines) {
    # rename 'auto <dev>' (never carries options itself)
    if ($line =~ /^auto[ \t]+\Q$dev\E[ \t]*\r?\n?$/) {
        $line =~ s/\Q$dev\E/$canon/;
        push @out, $line;
        next;
    }
    # stanza start: 'iface <dev> <family> <method>'
    if (!$in_stanza && $line =~ /^iface[ \t]+\Q$dev\E[ \t]/) {
        $line =~ s/\Q$dev\E/$canon/;
        $in_stanza = 1;
        push @out, $line;
        next;
    }
    if ($in_stanza) {
        # indented non-blank lines are stanza options: keep collecting
        if ($line =~ /^[ \t]+\S/) {
            push @out, $line;
            next;
        }
        # blank line, comment, or next stanza: emit wireless options first
        push @out, @wpa;
        $in_stanza = 0;
        push @out, $line;
        next;
    }
    push @out, $line;
}
push @out, @wpa if $in_stanza; # stanza ran to EOF

open my $outh, '>', $file or die "cannot write $file: $!";
print $outh @out;
close $outh;
PERLEOF
    chmod 644 "$IFACES_FILE"
    hn_log "rewrote mgmt stanza in $IFACES_FILE: $MGMT_DEV -> $CANON_NAME (+wpa options)"
fi

# For the uplink role, remove the dead stanza the installer generated for
# the non-management wireless link ('auto <kernel>' + 'iface <kernel>
# inet manual'). The canonical name would otherwise collide with the
# interfaces.d stanza.
if [[ "$ROLE" == uplink ]]; then
    PWE_HN_RM_DEV=$IFACE_KERNEL perl -0777 -i -pe '
        my $dev = $ENV{PWE_HN_RM_DEV};
        my $q = quotemeta($dev);
        # drop "auto <dev>" line only when directly followed by the manual
        # iface line or by nothing/blank (orphaned auto)
        s/^auto[ \t]+$q[ \t]*\n(?=iface[ \t]+$q[ \t]+inet6?[ \t]+manual)//mg;
        s/^iface[ \t]+$q[ \t]+inet6?[ \t]+manual[ \t]*\n//mg;
        # drop orphaned "auto <dev>" left behind (followed by blank/EOF/comment)
        s/^auto[ \t]+$q[ \t]*\n(?=\s*$|#|\z)//mg;
    ' "$IFACES_FILE"
fi

# --- .link stable naming ----------------------------------------------------
if [[ -n "$MAC" ]]; then
    LINK_DIR="$TARGET_ROOT/etc/systemd/network"
    mkdir -p "$LINK_DIR"
    LINK_FILE="$LINK_DIR/10-proxmox-wifi.link"
    {
        printf '# Proxmox Wi-Fi Edition: stable wireless interface name.\n'
        printf '# Matches by permanent MAC so the wl driver wlx<mac> name becomes %s.\n' "$CANON_NAME"
        printf '[Match]\nMACAddress=%s\n\n[Link]\nName=%s\n' "$MAC" "$CANON_NAME"
    } >"$LINK_FILE"
    chmod 644 "$LINK_FILE"
    hn_log "wrote $LINK_FILE ($MAC -> $CANON_NAME)"
else
    hn_warn "no MAC available; skipping .link file (kernel name $IFACE_KERNEL kept)"
    CANON_NAME=$IFACE_KERNEL
fi

# --- host.env metadata --------------------------------------------------------
MGMT_NAME=''
if [[ "$ROLE" == mngmt ]]; then
    MGMT_NAME=$CANON_NAME
else
    # best effort: first 'iface X inet static' with a gateway = mgmt dev
    MGMT_NAME=$(awk '
        /^iface[ \t]+[^ \t]+[ \t]+inet6?[ \t]+static/ { dev=$2 }
        /^[ \t]*gateway[ \t]/ && dev != "" { print dev; exit }
    ' "$IFACES_FILE" 2>/dev/null || true)
fi

hn_write_hostenv "$TARGET_ROOT" "$ROLE" "$CANON_NAME" "$IFACE_KERNEL" "$MAC" \
    "$SSID" "$METHOD" "$IPADDR" "$PREFIX" "$GATEWAY" "$DNS" "$OPEN" || exit 1
hn_log "wrote $TARGET_ROOT$PWE_HN_HOSTENV (role=$ROLE, mgmt=$MGMT_NAME)"

# --- DNS-from-DHCP marker ----------------------------------------------------
if [[ "$DHCP_DNS" == 1 ]]; then
    if [[ "$METHOD" != dhcp ]]; then
        hn_warn "--dhcp-dns ignored: configured method is '$METHOD', not dhcp"
    else
        mkdir -p "$TARGET_ROOT/etc/pve-wifi"
        printf '# Enable dhclient hook to manage /etc/resolv.conf from the Wi-Fi lease.\n' \
            >"$TARGET_ROOT/etc/pve-wifi/dns-from-dhcp"
        chmod 644 "$TARGET_ROOT/etc/pve-wifi/dns-from-dhcp"
        hn_log "enabled DHCP DNS management for $CANON_NAME"
    fi
fi

# --- runtime payload ----------------------------------------------------------
RUNTIME_DIR="$TARGET_ROOT/usr/local/lib/proxmox-wifi"
mkdir -p "$RUNTIME_DIR/bin" "$RUNTIME_DIR/lib" "$RUNTIME_DIR/templates"
for f in pwe-host-net-firstboot.sh pwe-host-net-repair.sh; do
    install -m 755 "$PWE_HN_HOME/bin/$f" "$RUNTIME_DIR/bin/$f"
done
install -m 644 "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" "$RUNTIME_DIR/lib/pwe-hostnet-common.sh"
for t in interfaces-wifi.tpl proxmox-wifi-verify.service dhclient-exit-proxmox-wifi.sh; do
    install -m 644 "$PWE_HN_HOME/templates/$t" "$RUNTIME_DIR/templates/$t"
done
mkdir -p "$TARGET_ROOT/usr/local/sbin"
ln -sfn "../lib/proxmox-wifi/bin/pwe-host-net-firstboot.sh" \
    "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-firstboot"
ln -sfn "../lib/proxmox-wifi/bin/pwe-host-net-repair.sh" \
    "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-repair"
hn_log "installed runtime payload under $RUNTIME_DIR"

# --- dhclient DNS hook --------------------------------------------------------
mkdir -p "$TARGET_ROOT/etc/dhcp/dhclient-exit-hooks.d"
install -m 755 "$PWE_HN_HOME/templates/dhclient-exit-proxmox-wifi.sh" \
    "$TARGET_ROOT/etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi"

# --- systemd verify unit -------------------------------------------------------
SYSTEMD_DIR="$TARGET_ROOT/etc/systemd/system"
mkdir -p "$SYSTEMD_DIR/multi-user.target.wants"
install -m 644 "$PWE_HN_HOME/templates/proxmox-wifi-verify.service" \
    "$SYSTEMD_DIR/proxmox-wifi-verify.service"
ln -sfn "../proxmox-wifi-verify.service" \
    "$SYSTEMD_DIR/multi-user.target.wants/proxmox-wifi-verify.service"

# --- target package sanity check ----------------------------------------------
if [[ -f "$TARGET_ROOT/var/lib/dpkg/status" ]]; then
    if ! grep -A20 '^Package: wpasupplicant$' "$TARGET_ROOT/var/lib/dpkg/status" | grep -q '^Status: install ok installed'; then
        hn_warn "wpasupplicant does not appear to be installed on the target;"
        hn_warn "add the wpasupplicant .deb to /proxmox/packages on the ISO (T7)."
    fi
else
    hn_warn "no dpkg status in target; skipping wpasupplicant check"
fi

hn_log "host wireless persistence applied (role=$ROLE, iface=$CANON_NAME, ssid='$SSID', method=$METHOD)"
