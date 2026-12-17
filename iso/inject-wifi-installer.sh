#!/usr/bin/env bash
# Inject the T5 graphical Wi-Fi configuration stage into an extracted
# pve-installer.squashfs tree (GUI installer).
#
# Adds:
#   - /usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh + lib/ + templates/
#   - /var/lib/proxmox-installer/html/wifi.htm
#   - /usr/share/perl5/Proxmox/Install/WiFi.pm
#   - the minimal proxinstall patch: a conditional 'wifi' step before 'ipconf'
#     (only inserted when /sys/class/net shows a wireless interface), its view
#     function, and password-step routing through the step table
#
# Prerequisites: the T4 live payload must already be injected into the tree
# (iso/inject-wifi-live.sh copies wpa_supplicant, wpa_cli, iw, rfkill,
# wpa_passphrase and wl.ko). Re-running with identical inputs is idempotent;
# conflicting files or a partially patched proxinstall abort without changes.
#
# Usage:
#   bash iso/inject-wifi-installer.sh <extracted-pve-installer-root>

set -Eeuo pipefail

export PWE_PROG=inject-wifi-installer.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
WIFI_SRC="$REPO_ROOT/installer/wifi"
PROXINSTALL_PATCH="$WIFI_SRC/proxmox/patches/proxinstall-wifi.patch"
PROXINSTALL_REL="usr/bin/proxinstall"
WIFI_PM_REL="usr/share/perl5/Proxmox/Install/WiFi.pm"
WIFI_HTML_REL="var/lib/proxmox-installer/html/wifi.htm"

usage() {
    sed -n '2,/^$/p' "$0"
}

die() {
    echo "${PWE_PROG}: $*" >&2
    exit 1
}

log() {
    echo "${PWE_PROG}: $*"
}

pwe_need() {
    command -v "$1" >/dev/null 2>&1 || [ -x "$1" ] || die "required tool not found: $1"
}

sha256_file() {
    sha256sum "$1" | awk '{print $1}'
}

ROOT=''
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        -*) die "unknown option '$1' (use --help)" ;;
        *)
            [ -z "$ROOT" ] || die "unexpected argument '$1'"
            ROOT=$1
            shift
            ;;
    esac
done
[ -n "$ROOT" ] || die "usage: $0 <extracted-pve-installer-root>"

pwe_need sha256sum patch bash perl
[ -d "$ROOT" ] || die "installer root not found: $ROOT"
ROOT=$(realpath -m "$ROOT")
[ -f "$ROOT/$PROXINSTALL_REL" ] || die "proxinstall missing: $ROOT/$PROXINSTALL_REL (not an extracted pve-installer tree?)"
[ -d "$ROOT/var/lib/proxmox-installer/html" ] || die "installer HTML directory missing: $ROOT/var/lib/proxmox-installer/html"
[ -f "$ROOT/usr/share/perl5/Proxmox/Install.pm" ] || die "Proxmox::Install missing: $ROOT/usr/share/perl5/Proxmox/Install.pm"
[ -f "$PROXINSTALL_PATCH" ] || die "proxinstall Wi-Fi patch missing: $PROXINSTALL_PATCH"
[ -f "$WIFI_SRC/proxmox/Proxmox/Install/WiFi.pm" ] || die "WiFi.pm source missing under $WIFI_SRC"
[ -f "$WIFI_SRC/templates/wifi.htm" ] || die "wifi.htm source missing under $WIFI_SRC"
[ -f "$WIFI_SRC/bin/pwe-wifi-stage.sh" ] || die "pwe-wifi-stage.sh source missing under $WIFI_SRC"

# T4 live payload prerequisites (wireless backend tools and driver).
for tool in usr/sbin/wpa_supplicant usr/sbin/wpa_cli usr/sbin/iw usr/sbin/rfkill usr/bin/wpa_passphrase; do
    [ -x "$ROOT/$tool" ] || die "missing live wireless tool /$tool (run iso/inject-wifi-live.sh first)"
done
compgen -G "$ROOT/usr/lib/modules/*/updates/dkms/wl.ko" >/dev/null \
    || die "missing wl.ko in installer module tree (run iso/inject-wifi-live.sh first)"

# Files installed by this script: "<mode> <source> <destination-relative-path>".
FILES=()
add_file() {
    local mode=$1 src=$2 rel=$3
    [ -f "$src" ] || die "source file missing: $src"
    FILES+=("$mode"$'\t'"$src"$'\t'"$rel")
}
add_file 0755 "$WIFI_SRC/bin/pwe-wifi-stage.sh" "usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh"
add_file 0644 "$WIFI_SRC/lib/pwe-wifi-common.sh" "usr/share/proxmox-wifi/lib/pwe-wifi-common.sh"
add_file 0644 "$WIFI_SRC/lib/pwe-wifi-backend.sh" "usr/share/proxmox-wifi/lib/pwe-wifi-backend.sh"
add_file 0644 "$WIFI_SRC/lib/pwe-wifi-persist.sh" "usr/share/proxmox-wifi/lib/pwe-wifi-persist.sh"
add_file 0644 "$WIFI_SRC/lib/pwe-wifi-ui.sh" "usr/share/proxmox-wifi/lib/pwe-wifi-ui.sh"
add_file 0644 "$WIFI_SRC/templates/interfaces-wifi.tpl" "usr/share/proxmox-wifi/templates/interfaces-wifi.tpl"
add_file 0644 "$WIFI_SRC/templates/wifi.htm" "$WIFI_HTML_REL"
add_file 0644 "$WIFI_SRC/proxmox/Proxmox/Install/WiFi.pm" "$WIFI_PM_REL"

# --- preflight: never modify a tree that would fail midway ------------------
for spec in "${FILES[@]}"; do
    IFS=$'\t' read -r mode src rel <<<"$spec"
    dest="$ROOT/$rel"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        [ -f "$dest" ] && [ ! -L "$dest" ] || die "destination exists but is not a regular file: $dest"
        [ "$(sha256_file "$src")" = "$(sha256_file "$dest")" ] \
            || die "conflicting file at $dest (refusing to overwrite; rebuild from a clean extract)"
    fi
done

proxinstall_state() {
    perl -0777 - "$ROOT/$PROXINSTALL_REL" <<'PERL'
use strict;
use warnings;
my $path = shift @ARGV;
open my $fh, '<', $path or die "$path: $!";
local $/;
my $s = <$fh>;
my $count_use = () = $s =~ /^use Proxmox::Install::WiFi;\n/mg;
my $count_step = () = $s =~ /step => 'wifi',/g;
my $count_view = () = $s =~ /^sub create_wifi_view \{\n/mg;
my $count_glob = () = $s =~ /glob\('\/sys\/class\/net\/\*\/wireless'\)/g;
my $count_route = () = $s =~ /\$steps\[\$step_number\]->\{function\}->\(\);/g;
my $password_routed = $s =~ /set_mailto\(\$t3\);\s+\$step_number\+\+;\s+\$steps\[\$step_number\]->\{function\}->\(\);/;
my $stock_password = $s =~ /set_mailto\(\$t3\);\s+\$step_number\+\+\s*;\s+create_ipconf_view\(\);/;
my $all = ($count_use == 1 && $count_step == 1 && $count_view == 1 && $count_glob == 1
        && $count_route == 2 && $password_routed && !$stock_password);
my $none = ($count_use == 0 && $count_step == 0 && $count_view == 0 && $count_glob == 0
        && $count_route == 0 && $stock_password);
if ($all) {
    print "patched\n";
} elsif ($none) {
    print "unpatched\n";
} else {
    print "partial\n";
}
PERL
}

state=$(proxinstall_state) || die "could not inspect proxinstall: $ROOT/$PROXINSTALL_REL"
case "$state" in
    patched)
        log "proxinstall Wi-Fi stage already present"
        ;;
    unpatched)
        patch --dry-run -p1 -d "$ROOT" --forward --batch --no-backup-if-mismatch <"$PROXINSTALL_PATCH" >/dev/null \
            || die "proxinstall Wi-Fi patch does not apply cleanly (unsupported Proxmox installer version?)"
        ;;
    *)
        die "proxinstall is partially patched or modified; restore the official file before injecting"
        ;;
esac

# --- apply: copy files, then patch proxinstall ------------------------------
for spec in "${FILES[@]}"; do
    IFS=$'\t' read -r mode src rel <<<"$spec"
    dest="$ROOT/$rel"
    if [ -e "$dest" ]; then
        chmod "$mode" "$dest"
    else
        mkdir -p "$(dirname "$dest")"
        install -m "$mode" "$src" "$dest"
    fi
done

if [ "$state" = unpatched ]; then
    log "applying proxinstall Wi-Fi stage patch"
    patch -p1 -d "$ROOT" --forward --batch --no-backup-if-mismatch <"$PROXINSTALL_PATCH" >/dev/null \
        || die "failed to apply proxinstall Wi-Fi patch"
fi

# --- verification -----------------------------------------------------------
for spec in "${FILES[@]}"; do
    IFS=$'\t' read -r mode src rel <<<"$spec"
    dest="$ROOT/$rel"
    [ -f "$dest" ] && [ ! -L "$dest" ] || die "verification failed: missing file $dest"
    [ "$(sha256_file "$src")" = "$(sha256_file "$dest")" ] \
        || die "verification failed: content mismatch at $dest"
    actual_mode=$(stat -c %a "$dest")
    [ "$actual_mode" = "$((10#$mode))" ] || [ "$actual_mode" = "$mode" ] \
        || die "verification failed: mode $actual_mode at $dest (expected $mode)"
done
for script in "$ROOT"/usr/share/proxmox-wifi/bin/*.sh "$ROOT"/usr/share/proxmox-wifi/lib/*.sh; do
    bash -n "$script" || die "verification failed: shell syntax error in $script"
done
[ "$(proxinstall_state)" = patched ] || die "verification failed: proxinstall is not in the expected patched state"
[ -x "$ROOT/$PROXINSTALL_REL" ] || die "verification failed: proxinstall lost executable bit"

echo "Injected Wi-Fi installer stage into $ROOT"
echo "  stage CLI: /usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh"
echo "  GTK module: /$WIFI_PM_REL"
echo "  help page:  /$WIFI_HTML_REL"
echo "  proxinstall: conditional 'wifi' step before 'ipconf' (present only with wireless adapters)"
