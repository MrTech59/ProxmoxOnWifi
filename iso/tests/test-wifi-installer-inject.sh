#!/usr/bin/env bash
# Self-contained tests for iso/inject-wifi-installer.sh using a synthetic
# extracted pve-installer tree (no ISO required). Exercises file injection,
# proxinstall patch application/idempotency and fail-closed error paths.

set -u
cd "$(dirname "$0")/.." || exit 1
ISO_DIR=$(pwd)
INJECT="$ISO_DIR/inject-wifi-installer.sh"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bash -n "$INJECT" 2>/dev/null && ok "bash -n inject-wifi-installer.sh" || bad "bash -n inject-wifi-installer.sh"

make_fixture() {
    local root=$1
    mkdir -p "$root/usr/bin" "$root/usr/sbin" "$root/usr/share/perl5/Proxmox" \
        "$root/var/lib/proxmox-installer/html" \
        "$root/usr/lib/modules/7.0.14-30-pve/updates/dkms"
    printf '#!/bin/sh\nexit 0\n' >"$root/usr/sbin/wpa_supplicant"
    printf '#!/bin/sh\nexit 0\n' >"$root/usr/sbin/wpa_cli"
    printf '#!/bin/sh\nexit 0\n' >"$root/usr/sbin/iw"
    printf '#!/bin/sh\nexit 0\n' >"$root/usr/sbin/rfkill"
    printf '#!/bin/sh\nexit 0\n' >"$root/usr/bin/wpa_passphrase"
    chmod 755 "$root/usr/sbin/wpa_supplicant" "$root/usr/sbin/wpa_cli" "$root/usr/sbin/iw" \
        "$root/usr/sbin/rfkill" "$root/usr/bin/wpa_passphrase"
    printf 'fake wl module\n' >"$root/usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko"
    printf 'package Proxmox::Install;\n1;\n' >"$root/usr/share/perl5/Proxmox/Install.pm"
    cat >"$root/usr/bin/proxinstall" <<'PROXINSTALL'
#!/usr/bin/perl
use strict;
use warnings;

use Proxmox::Install;
use Proxmox::Install::Config;

use Proxmox::Sys;

my $step_number = 0;

my @steps = (
    {
        step => 'intro',
        html => 'license.htm',
        function => \&create_intro_view,
    },
    {
        step => 'password',
        html => 'passwd.htm',
        function => \&create_password_view,
    },
    {
        step => 'ipconf',
        html => 'ipconf.htm',
        function => \&create_ipconf_view,
    },
    {
        step => 'ack',
        html => 'ack.htm',
        function => \&create_ack_view,
    },
    {
        step => 'extract',
        next_button => '_Reboot',
        function => \&create_extract_view,
    },
);

# GUI global variables
my $gtk_state = {
    network_bonding_enabled => 0,
    network_vlan_enabled => 0,
};

sub create_advanced_options_view {
    my ($dialog) = @_;
    $dialog->show_all();
    $dialog->run();
}

sub create_ipconf_view {
    cleanup_view();
}

sub create_password_view {
    my ($pwe1, $t1, $t3) = @_;
            Proxmox::Install::Config::set_root_password('plain', $t1);
            Proxmox::Install::Config::set_mailto($t3);

            $step_number++;
            create_ipconf_view();
        },
    );

    $pwe1->grab_focus();
}

sub create_intro_view { }
sub create_ack_view { }
sub create_extract_view { }
sub cleanup_view { }

1;
PROXINSTALL
    chmod 755 "$root/usr/bin/proxinstall"
}

snapshot_tree() {
    (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum)
}

# ---- fail-closed entry points ----------------------------------------------
"$INJECT" "$TMP/missing-root" >/dev/null 2>&1
rc=$?
check "fails on missing installer root" "[[ $rc -ne 0 ]]"

EMPTY="$TMP/empty-root"
mkdir -p "$EMPTY"
"$INJECT" "$EMPTY" >/dev/null 2>&1
rc=$?
check "fails on non-installer tree (missing proxinstall)" "[[ $rc -ne 0 ]]"

NOTOOLS="$TMP/no-tools"
make_fixture "$NOTOOLS"
rm -f "$NOTOOLS/usr/sbin/iw"
out=$("$INJECT" "$NOTOOLS" 2>&1)
rc=$?
check "fails when T4 live tool is missing" "[[ $rc -ne 0 && \"$out\" == *\"inject-wifi-live.sh\"* ]]"
check "missing-tool failure does not install stage files" "[[ ! -e '$NOTOOLS/var/lib/proxmox-installer/html/wifi.htm' ]]"

NOWL="$TMP/no-wl"
make_fixture "$NOWL"
rm -f "$NOWL/usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko"
"$INJECT" "$NOWL" >/dev/null 2>&1
rc=$?
check "fails when wl.ko payload is missing" "[[ $rc -ne 0 ]]"

# ---- successful injection and idempotency ----------------------------------
ROOT="$TMP/installer"
make_fixture "$ROOT"
out=$("$INJECT" "$ROOT" 2>&1)
rc=$?
check "injects stage into fixture tree (exit 0)" "[[ $rc -eq 0 ]]"
check "stage CLI installed and executable" "[[ -x '$ROOT/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh' ]]"
check "stage libs installed" "[[ -f '$ROOT/usr/share/proxmox-wifi/lib/pwe-wifi-common.sh' && -f '$ROOT/usr/share/proxmox-wifi/lib/pwe-wifi-backend.sh' && -f '$ROOT/usr/share/proxmox-wifi/lib/pwe-wifi-persist.sh' && -f '$ROOT/usr/share/proxmox-wifi/lib/pwe-wifi-ui.sh' ]]"
check "interfaces template installed" "[[ -f '$ROOT/usr/share/proxmox-wifi/templates/interfaces-wifi.tpl' ]]"
check "help page installed" "[[ -f '$ROOT/var/lib/proxmox-installer/html/wifi.htm' ]]"
check "GTK module installed" "[[ -f '$ROOT/usr/share/perl5/Proxmox/Install/WiFi.pm' ]]"
check "installed files match repository sources" "cmp -s '$ROOT/usr/share/perl5/Proxmox/Install/WiFi.pm' '$ISO_DIR/../installer/wifi/proxmox/Proxmox/Install/WiFi.pm' && cmp -s '$ROOT/var/lib/proxmox-installer/html/wifi.htm' '$ISO_DIR/../installer/wifi/templates/wifi.htm'"
check "proxinstall imports WiFi module" "grep -qxF 'use Proxmox::Install::WiFi;' '$ROOT/usr/bin/proxinstall'"
check "proxinstall gains conditional wifi step" "grep -qF \"step => 'wifi',\" '$ROOT/usr/bin/proxinstall' && grep -qF \"glob('/sys/class/net/*/wireless')\" '$ROOT/usr/bin/proxinstall'"
check "proxinstall gains create_wifi_view" "grep -qF 'sub create_wifi_view {' '$ROOT/usr/bin/proxinstall'"
check "password step routes through step table" "[[ \$(grep -cF '\$steps[\$step_number]->{function}->();' '$ROOT/usr/bin/proxinstall') -eq 2 ]]"
check "stock direct create_ipconf_view call replaced" "! grep -qE '^[[:space:]]+create_ipconf_view\\(\\);' '$ROOT/usr/bin/proxinstall'"
check "existing stock steps preserved" "grep -qF \"step => 'ipconf',\" '$ROOT/usr/bin/proxinstall' && grep -qF \"step => 'ack',\" '$ROOT/usr/bin/proxinstall' && grep -qF \"step => 'extract',\" '$ROOT/usr/bin/proxinstall' && grep -qF 'sub create_ipconf_view {' '$ROOT/usr/bin/proxinstall'"
check "proxinstall stays executable" "[[ -x '$ROOT/usr/bin/proxinstall' ]]"

snapshot_tree "$ROOT" >"$TMP/snap1"
out=$("$INJECT" "$ROOT" 2>&1)
rc=$?
snapshot_tree "$ROOT" >"$TMP/snap2"
check "second injection run exits 0" "[[ $rc -eq 0 ]]"
check "second injection run is idempotent (tree unchanged)" "cmp -s '$TMP/snap1' '$TMP/snap2'"

# ---- conflict and partially patched proxinstall fail closed ----------------
CONFLICT="$TMP/conflict"
make_fixture "$CONFLICT"
mkdir -p "$CONFLICT/usr/share/perl5/Proxmox/Install"
printf 'unexpected user content\n' >"$CONFLICT/usr/share/perl5/Proxmox/Install/WiFi.pm"
before=$(sha256sum "$CONFLICT/usr/share/perl5/Proxmox/Install/WiFi.pm" | awk '{print $1}')
out=$("$INJECT" "$CONFLICT" 2>&1)
rc=$?
after=$(sha256sum "$CONFLICT/usr/share/perl5/Proxmox/Install/WiFi.pm" | awk '{print $1}')
check "conflicting destination file aborts injection" "[[ $rc -ne 0 && \"$out\" == *\"conflicting file\"* ]]"
check "conflicting destination file is left untouched" "[[ '$before' = '$after' ]]"
check "conflict abort happens before proxinstall patch" "[[ ! -e '$CONFLICT/var/lib/proxmox-installer/html/wifi.htm' ]] && ! grep -qF 'use Proxmox::Install::WiFi;' '$CONFLICT/usr/bin/proxinstall'"

PARTIAL="$TMP/partial"
make_fixture "$PARTIAL"
printf "\n# tampered\nmy \$x = (step => 'wifi',);\n" >>"$PARTIAL/usr/bin/proxinstall"
before=$(sha256sum "$PARTIAL/usr/bin/proxinstall" | awk '{print $1}')
out=$("$INJECT" "$PARTIAL" 2>&1)
rc=$?
after=$(sha256sum "$PARTIAL/usr/bin/proxinstall" | awk '{print $1}')
check "partially patched proxinstall fails closed" "[[ $rc -ne 0 && \"$out\" == *\"partially patched\"* ]]"
check "partially patched proxinstall is not modified" "[[ '$before' = '$after' ]]"

UNSUPPORTED="$TMP/unsupported"
make_fixture "$UNSUPPORTED"
printf '\n# unrelated installer changes\nmy $probe = 1;\n' >"$UNSUPPORTED/usr/bin/proxinstall"
out=$("$INJECT" "$UNSUPPORTED" 2>&1)
rc=$?
check "modified/unsupported proxinstall fails closed" "[[ $rc -ne 0 && \"$out\" == *\"partially patched or modified\"* ]]"

echo
echo "passed: $PASS"
echo "failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
