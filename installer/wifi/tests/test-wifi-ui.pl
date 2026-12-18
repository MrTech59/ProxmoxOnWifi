#!/usr/bin/env perl
# GUI/backend integration tests for Proxmox::Install::WiFi.
#
# Exercises the real Perl GTK stage module against the real pwe-wifi-stage.sh
# backend and shell libraries, with mocked iw / wpa_supplicant / wpa_cli /
# dhclient / ip / ping / rfkill tools and stubbed Gtk3 + Proxmox UI/Config/
# RunEnv modules. No display server, wireless hardware or root privileges are
# required. Each scenario runs in its own Perl process so module state is fresh.

use strict;
use warnings;

use FindBin qw($Bin);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);

use lib "$Bin/../proxmox";
use lib "$Bin/lib";

use Gtk3;
use Proxmox::UI;
use Proxmox::Install::Config;
use Proxmox::Install::RunEnv;
use Proxmox::Sys::Command;
use Proxmox::Install::WiFi;

my @SCENARIOS = qw(
    wpa2_success
    wrong_password_retry
    empty_scan
    no_adapter
    scan_failure_rfkill
    ethernet_fallback
    static_ip
    hidden_network
    open_network
    short_password_validation
    multiple_ifaces
);

if (@ARGV && $ARGV[0] eq '--run') {
    my $name = $ARGV[1] // '';
    die "unknown scenario '$name'\n" unless grep { $_ eq $name } @SCENARIOS;
    exit(run_scenario($name) ? 0 : 1);
}

my $failed = 0;
for my $name (@SCENARIOS) {
    print "== $name ==\n";
    my $rc = system($^X, $0, '--run', $name);
    $failed++ if $rc != 0;
}
print "\n", scalar(@SCENARIOS), ' scenarios, ', $failed, " failed\n";
exit($failed ? 1 : 0);

# ---------------------------------------------------------------------------

my ($TMP, $BIN, $SYS, $STATE);
my ($PASS, $FAIL) = (0, 0);

sub ok {
    my ($desc) = @_;
    $PASS++;
    print "ok   - $desc\n";
}

sub bad {
    my ($desc) = @_;
    $FAIL++;
    print "not ok - $desc\n";
}

sub check {
    my ($cond, $desc) = @_;
    if ($cond) { ok($desc); } else { bad($desc); }
}

sub is {
    my ($got, $want, $desc) = @_;
    my $g = defined($got) ? $got : '<undef>';
    my $w = defined($want) ? $want : '<undef>';
    if ($g eq $w) { ok($desc); } else { bad("$desc (got '$g', expected '$w')"); }
}

sub like {
    my ($got, $re, $desc) = @_;
    my $g = defined($got) ? $got : '';
    if ($g =~ $re) { ok($desc); } else { bad("$desc (got '$g')"); }
}

sub write_file {
    my ($path, $content, $mode) = @_;
    open my $fh, '>', $path or die "open $path: $!";
    print {$fh} $content;
    close $fh or die "close $path: $!";
    chmod($mode // 0644, $path) or die "chmod $path: $!";
}

sub setup_fixtures {
    my ($scenario) = @_;

    $TMP = tempdir(CLEANUP => 1);
    $BIN = "$TMP/bin";
    $STATE = "$TMP/state";
    make_path($BIN, $STATE);

    my $sys = "$TMP/sys/class/net";
    if ($scenario eq 'no_adapter') {
        $sys = "$TMP/sys-empty";
        make_path($sys);
    } else {
        make_path("$sys/wlan0/wireless", "$sys/wlan0/device", "$sys/eth0/device", "$TMP/drivers/wl");
        symlink("$TMP/drivers/wl", "$sys/wlan0/device/driver") or die "symlink: $!";
        write_file("$sys/wlan0/address", "02:00:00:00:00:01\n");
        write_file("$sys/wlan0/operstate", "down\n");
        write_file("$sys/eth0/address", "02:00:00:00:00:02\n");
        write_file("$sys/eth0/operstate", "up\n");
        if ($scenario eq 'multiple_ifaces') {
            make_path("$sys/wlan1/wireless", "$sys/wlan1/device");
            symlink("$TMP/drivers/wl", "$sys/wlan1/device/driver") or die "symlink: $!";
            write_file("$sys/wlan1/address", "02:00:00:00:00:03\n");
            write_file("$sys/wlan1/operstate", "down\n");
        }
    }
    $SYS = $sys;

    write_file("$BIN/ip", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
cmd=${1:-}
if [[ "$cmd" == link ]]; then exit 0; fi
if [[ "$cmd" == addr ]]; then exit 0; fi
if [[ "$cmd" == route && "${2:-}" == replace ]]; then exit 0; fi
if [[ "$cmd" == -4 && "${2:-}" == -o && "${3:-}" == addr ]]; then
    if [[ "${FAKE_NO_IP:-0}" == 1 ]]; then exit 0; fi
    printf '2: wlan0    inet 192.168.1.50/24 brd 192.168.1.255 scope global wlan0\n'
    exit 0
fi
if [[ "$cmd" == -4 && "${2:-}" == route ]]; then
    dev=${@: -1}
    printf 'default via 192.168.1.1 dev %s proto dhcp metric 100\n' "$dev"
    exit 0
fi
exit 0
EOF

    write_file("$BIN/iw", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == dev && "${3:-}" == scan ]]; then
    if [[ "${FAKE_SCAN_FAIL:-0}" == 1 ]]; then
        printf 'command failed: Device or resource busy (-16)\n' >&2
        exit 1
    fi
    if [[ "${FAKE_SCAN_MODE:-normal}" == empty ]]; then
        exit 0
    fi
    cat <<'SCAN'
BSS 02:11:22:33:44:55(on wlan0)
	freq: 2412
	signal: -42.00 dBm
	SSID: Test Net
	capab: ESS Privacy
	RSN:     * Version: 1
BSS 02:11:22:33:44:56(on wlan0)
	freq: 5180
	signal: -61.00 dBm
	SSID: Guest Wi-Fi
	capab: ESS
SCAN
    exit 0
fi
if [[ "${1:-}" == dev ]]; then
    printf 'phy#0\n\tInterface wlan0\n\tInterface wlan1\n'
    exit 0
fi
exit 0
EOF

    write_file("$BIN/wpa_supplicant", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
pidfile=''
prev=''
for arg in "$@"; do
    if [[ "$prev" == -P ]]; then pidfile=$arg; fi
    prev=$arg
done
if [[ -n "$pidfile" ]]; then printf '%s\n' "$$" >"$pidfile"; fi
exit 0
EOF

    write_file("$BIN/wpa_cli", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
ctrl=''
iface=''
prev=''
for arg in "$@"; do
    if [[ "$prev" == -p ]]; then ctrl=$arg; fi
    if [[ "$prev" == -i ]]; then iface=$arg; fi
    prev=$arg
done
cmd=${@: -1}
case "$cmd" in
    ping) printf 'PONG\n' ;;
    terminate) exit 0 ;;
    scan)
        if [[ "${FAKE_WPA_SCAN_FAIL:-0}" == 1 ]]; then exit 1; fi
        printf 'OK\n'
        ;;
    scan_results)
        if [[ "${FAKE_WPA_SCAN_FAIL:-0}" == 1 ]]; then exit 1; fi
        printf 'bb:cc:dd:ee:ff:00 / 2412 / -42 / [WPA2-PSK-CCMP][ESS] / Test Net\n'
        printf 'bb:cc:dd:ee:ff:01 / 5180 / -61 / [ESS] / Guest Wi-Fi\n'
        ;;
    status)
        state=${FAKE_WPA_STATE:-COMPLETED}
        if [[ -n "${FAKE_WPA_BAD_PASSWORD:-}" && -n "$ctrl" && -n "$iface" ]]; then
            conf="$(dirname "$ctrl")/wpa_supplicant-$iface.conf"
            if grep -qF "psk=\"$FAKE_WPA_BAD_PASSWORD\"" "$conf" 2>/dev/null; then
                state=SCANNING
            fi
        fi
        if [[ -n "${FAKE_WPA_STATE_FILE:-}" && -r "$FAKE_WPA_STATE_FILE" ]]; then
            state=$(cat "$FAKE_WPA_STATE_FILE")
        fi
        printf 'wpa_state=%s\n' "$state"
        ;;
    *) exit 0 ;;
esac
EOF

    write_file("$BIN/dhclient", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
leasefile='' pidfile='' conffile=''
release=0
prev=''
for arg in "$@"; do
    if [[ "$prev" == -lf ]]; then leasefile=$arg; fi
    if [[ "$prev" == -pf ]]; then pidfile=$arg; fi
    if [[ "$prev" == -cf ]]; then conffile=$arg; fi
    prev=$arg
done
skip_next=0
for arg in "$@"; do
    if ((skip_next)); then skip_next=0; continue; fi
    case "$arg" in
        -pf|-lf|-cf|-sf|-df|-e|-s|-p) skip_next=1 ;;
        -1|-4|-6|-v|-d|-n|-w|-q) ;;
        -r|-x|-i) release=1 ;;
        -*) printf 'Unknown command: %s\n' "$arg" >&2; exit 1 ;;
    esac
done
if ((release)); then exit 0; fi
if [[ -z "$conffile" || ! -r "$conffile" ]]; then
    printf 'no readable -cf configuration supplied\n' >&2
    exit 1
fi
if ! grep -Eq '^timeout [0-9]+;$' "$conffile"; then
    printf '%s line 1: semicolon expected.\n' "$conffile" >&2
    exit 1
fi
if [[ -n "$leasefile" ]]; then
cat >"$leasefile" <<'LEASE'
lease {
  interface "wlan0";
  option domain-name-servers 192.168.1.1, 1.1.1.1;
}
LEASE
fi
if [[ -n "$pidfile" ]]; then printf '%s\n' "$$" >"$pidfile"; fi
if [[ "${FAKE_DHCP_FAIL:-0}" == 1 ]]; then exit 1; fi
exit 0
EOF

    write_file("$BIN/ping", <<'EOF', 0755);
#!/usr/bin/env bash
exit "${FAKE_PING_RC:-0}"
EOF

    write_file("$BIN/getent", "#!/usr/bin/env bash\nexit 0\n", 0755);
    write_file("$BIN/rfkill", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == list ]]; then
    if [[ "${FAKE_RFKILL_BLOCKED:-0}" == 1 ]]; then
        printf '0: phy0: Wireless LAN\n\tSoft blocked: yes\n\tHard blocked: no\n'
    else
        printf '0: phy0: Wireless LAN\n\tSoft blocked: no\n\tHard blocked: no\n'
    fi
fi
exit 0
EOF
    write_file("$BIN/sleep", "#!/usr/bin/env bash\nexit 0\n", 0755);
    write_file("$BIN/wpa_passphrase", <<'EOF', 0755);
#!/usr/bin/env bash
set -euo pipefail
ssid=${1:-}
IFS= read -r psk || true
cat <<PASSPHRASE
network={
	ssid="$ssid"
	#psk="$psk"
	psk=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
}
PASSPHRASE
EOF

    $ENV{PATH} = "$BIN:$ENV{PATH}";
    $ENV{PWE_WIFI_STATE_DIR} = $STATE;
    $ENV{PWE_WIFI_SYS_CLASS_NET} = $SYS;
    $ENV{PVE_WIFI_STAGE} = File::Spec->rel2abs("$Bin/../bin/pwe-wifi-stage.sh");
    $ENV{WIFI_IP} = "$BIN/ip";
    $ENV{WIFI_IW} = "$BIN/iw";
    $ENV{WIFI_IWLIST} = "$BIN/iwlist-missing";
    $ENV{WIFI_WPA_SUPPLICANT} = "$BIN/wpa_supplicant";
    $ENV{WIFI_WPA_CLI} = "$BIN/wpa_cli";
    $ENV{WIFI_WPA_PASSPHRASE} = "$BIN/wpa_passphrase";
    $ENV{WIFI_DHCLIENT} = "$BIN/dhclient";
    $ENV{WIFI_PING} = "$BIN/ping";
    $ENV{WIFI_RF_KILL} = "$BIN/rfkill";
    $ENV{WIFI_GETENT} = "$BIN/getent";
    $ENV{WIFI_SLEEP} = "$BIN/sleep";
    $ENV{WIFI_SCAN_WAIT} = '0';
    delete $ENV{FAKE_SCAN_FAIL};
    delete $ENV{FAKE_WPA_SCAN_FAIL};
    delete $ENV{FAKE_SCAN_MODE};
    delete $ENV{FAKE_WPA_BAD_PASSWORD};
    delete $ENV{FAKE_WPA_STATE};
    delete $ENV{FAKE_WPA_STATE_FILE};
    delete $ENV{FAKE_NO_IP};
    delete $ENV{FAKE_DHCP_FAIL};
    delete $ENV{FAKE_PING_RC};
    delete $ENV{FAKE_RFKILL_BLOCKED};

    Gtk3::Test::reset();
    Proxmox::UI::reset();
    Proxmox::Sys::Command::reset();
    Proxmox::Install::Config::reset();
    Proxmox::Install::RunEnv::reset(Proxmox::Install::RunEnv::default_env());
    return;
}

sub new_view {
    my $gtk_state = { window => bless({}, 'Gtk3::Window') };
    my $vbox = Proxmox::Install::WiFi::create_view($gtk_state);
    my @widgets;
    collect_widgets($vbox, \@widgets);
    return ($vbox, \@widgets);
}

sub collect_widgets {
    my ($widget, $out) = @_;
    return unless ref($widget);
    push @$out, $widget;
    my $children = eval { $widget->can('children') ? $widget->children : [] } // [];
    for my $child (@$children) {
        collect_widgets($child, $out);
    }
    return;
}

sub find_button {
    my ($widgets, $label) = @_;
    ($_) = grep { ref($_) eq 'Gtk3::Button' && $_->get_label() eq $label } @$widgets;
    return $_;
}

sub find_status {
    my ($widgets) = @_;
    ($_) = grep { ref($_) eq 'Gtk3::Label' && defined($_->{markup}) } @$widgets;
    return $_;
}

sub find_ssid_combo {
    my ($widgets) = @_;
    my @combos = grep { ref($_) eq 'Gtk3::ComboBoxText' } @$widgets;
    for my $combo (@combos) {
        for my $label (@{ $combo->{labels} }) {
            return $combo if $label =~ /Test Net|Guest Wi-Fi/;
        }
    }
    return $combos[-1];
}

sub find_iface_combo {
    my ($widgets) = @_;
    my @combos = grep { ref($_) eq 'Gtk3::ComboBoxText' } @$widgets;
    for my $combo (@combos) {
        for my $label (@{ $combo->{labels} }) {
            return $combo if $label =~ /^wlan\d \(/;
        }
    }
    return undef;
}

sub select_ssid {
    my ($widgets, $ssid) = @_;
    my $combo = find_ssid_combo($widgets);
    my $idx = 0;
    for my $label (@{ $combo->{labels} }) {
        if (index($label, $ssid) == 0) {
            $combo->set_active($idx);
            return 1;
        }
        $idx++;
    }
    return 0;
}

sub connect_with_password {
    my ($widgets, $password) = @_;
    Gtk3::Test::queue_dialog(response => 'ok', values => [$password]);
    find_button($widgets, 'Connect')->clicked();
    return;
}

sub connect_invocation_args {
    for my $inv (@Proxmox::Sys::Command::invocations) {
        for my $i (0 .. $#$inv) {
            if ($inv->[$i] eq 'connect' && $inv->[$i - 1] =~ m{/pwe-wifi-stage\.sh$}) {
                return @$inv[$i .. $#$inv];
            }
        }
    }
    return ();
}

sub invocation_contains {
    my ($needle) = @_;
    for my $inv (@Proxmox::Sys::Command::invocations) {
        for my $arg (@$inv) {
            return 1 if index($arg, $needle) >= 0;
        }
    }
    return 0;
}

sub read_file {
    my ($path) = @_;
    open my $fh, '<', $path or return undef;
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

sub mode_of {
    my ($path) = @_;
    return sprintf('%04o', (stat($path))[2] & 07777);
}

sub count_glob {
    my ($pattern) = @_;
    my @matches = glob($pattern);
    return scalar(@matches);
}

sub run_scenario {
    my ($name) = @_;
    ($PASS, $FAIL) = (0, 0);
    setup_fixtures($name);

    if ($name eq 'wpa2_success') {
        scenario_wpa2_success();
    } elsif ($name eq 'wrong_password_retry') {
        scenario_wrong_password_retry();
    } elsif ($name eq 'empty_scan') {
        scenario_empty_scan();
    } elsif ($name eq 'no_adapter') {
        scenario_no_adapter();
    } elsif ($name eq 'scan_failure_rfkill') {
        scenario_scan_failure_rfkill();
    } elsif ($name eq 'ethernet_fallback') {
        scenario_ethernet_fallback();
    } elsif ($name eq 'static_ip') {
        scenario_static_ip();
    } elsif ($name eq 'hidden_network') {
        scenario_hidden_network();
    } elsif ($name eq 'open_network') {
        scenario_open_network();
    } elsif ($name eq 'short_password_validation') {
        scenario_short_password_validation();
    } elsif ($name eq 'multiple_ifaces') {
        scenario_multiple_ifaces();
    } else {
        die "unknown scenario $name\n";
    }

    print "$name: $PASS passed, $FAIL failed\n";
    return $FAIL == 0;
}

sub scenario_wpa2_success {
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);

    is(scalar(@{ $combo->{labels} }), 2, 'scan populates two wireless networks');
    like($combo->{labels}->[0], qr/Test Net/, 'scan shows Test Net SSID');
    like($combo->{labels}->[0], qr/WPA2/, 'scan labels WPA2 security');
    like($combo->{labels}->[0], qr/signal -42\.00.*2412 MHz/, 'scan shows signal and frequency');
    like($combo->{labels}->[1], qr/Guest Wi-Fi/, 'scan shows second SSID');
    like($combo->{labels}->[1], qr/Open/, 'scan labels open security');
    like($status->{markup}, qr/Found 2 wireless network\(s\)/, 'status reports scan count');
    check(find_button($widgets, 'Connect')->get_sensitive(), 'Connect button enabled after scan');

    $combo->set_active(0);
    is(Proxmox::Install::WiFi::selected_ssid(), 'Test Net', 'selected SSID resolves to Test Net');
    connect_with_password($widgets, 'correct horse battery staple');

    like($status->{markup}, qr/Connected to 'Test Net' on wlan0/, 'status reports successful WPA2 connection');
    is(scalar(@Proxmox::UI::messages), 0, 'no error dialog on successful connection');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after successful connection');

    my $cfg = Proxmox::Install::Config::snapshot();
    is($cfg->{mngmt_nic}, 'wlan0', 'Config mngmt_nic handed off to Wi-Fi interface');
    is($cfg->{cidr}, '192.168.1.50/24', 'Config CIDR handed off from live DHCP address');
    is($cfg->{gateway}, '192.168.1.1', 'Config gateway handed off');
    is($cfg->{dns}, '192.168.1.1', 'Config DNS handed off');

    my $iface = Proxmox::Install::RunEnv::get()->{network}->{interfaces}->{wlan0};
    is($iface->{state}, 'UP', 'RunEnv interface state updated for ipconf view');
    is($iface->{addresses}->[0]->{address}, '192.168.1.50', 'RunEnv interface address updated');
    is($iface->{addresses}->[0]->{prefix}, 24, 'RunEnv interface prefix updated');

    check(-f "$STATE/result.env", 'backend result.env written');
    like(read_file("$STATE/result.env"), qr/status=connected/, 'result.env records connected status');
    is(mode_of("$STATE/result.env"), '0600', 'result.env mode is 600');
    check(-f "$STATE/psk", 'backend passphrase state written');
    is(mode_of("$STATE/psk"), '0600', 'stored passphrase mode is 600');
    is(mode_of("$STATE/wpa_supplicant-wlan0.conf"), '0600', 'supplicant config mode is 600');
    check(-f "$STATE/dhclient-wlan0.conf", 'backend generated dhclient config');
    like(read_file("$STATE/dhclient-wlan0.conf"), qr/^timeout 30;$/m, 'dhclient config carries the connection timeout');
    is(mode_of("$STATE/dhclient-wlan0.conf"), '0600', 'dhclient config mode is 600');

    my @leftover = glob("$STATE/psk-*");
    is(scalar(@leftover), 0, 'GUI passphrase temp file removed after connect');
    check(!invocation_contains('correct horse battery staple'),
        'passphrase never appears in any backend process argument');

    my @args = connect_invocation_args();
    my ($psk_idx) = grep { $args[$_] eq '--psk-file' } 0 .. $#args;
    check(defined($psk_idx), 'GUI passes passphrase via --psk-file');
    check(!-e $args[$psk_idx + 1], 'temporary passphrase file is gone after connect');

    # Leaving and re-entering the page keeps the successful state visible.
    my (undef, $widgets2) = new_view();
    my $status2 = find_status($widgets2);
    like($status2->{markup}, qr/Connected to 'Test Net'/, 're-entering page shows existing connection');
    is(Proxmox::Install::WiFi::validate(), 1, 're-entered page validates existing connection');
}

sub scenario_wrong_password_retry {
    $ENV{FAKE_WPA_BAD_PASSWORD} = 'wrongpass';
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);
    $combo->set_active(0);

    connect_with_password($widgets, 'wrongpass');
    like($status->{markup}, qr/Connection failed/, 'wrong password reports Connection failed status');
    like($status->{markup}, qr/authentication\/association failed/, 'wrong password status includes backend reason');
    like($status->{markup}, qr/WPA2 passphrase/, 'wrong password error suggests checking passphrase');
    like($Proxmox::UI::messages[0], qr/Wi-Fi connection failed.*authentication\/association failed/s,
        'wrong password shows error dialog with backend diagnostics');
    check(!-f "$STATE/result.env", 'failed attempt leaves no result.env');
    check(!-f "$STATE/psk", 'failed attempt leaves no stored passphrase');
    is(count_glob("$STATE/psk-*"), 0, 'failed attempt removes GUI passphrase temp file');

    Proxmox::UI::reset();
    is(Proxmox::Install::WiFi::validate(), 0, 'validation blocks Next after failed connection');
    like($Proxmox::UI::messages[0], qr/Connect to a Wi-Fi network/, 'validation explains how to continue');
    my $message_count = scalar(@Proxmox::UI::messages);

    # Retry the same selected network without reselecting it.
    connect_with_password($widgets, 'correct horse battery staple');
    like($status->{markup}, qr/Connected to 'Test Net' on wlan0/, 'retry succeeds on the same selected network');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after successful retry');
    my $cfg = Proxmox::Install::Config::snapshot();
    is($cfg->{mngmt_nic}, 'wlan0', 'Config updated after retry success');
    is($cfg->{cidr}, '192.168.1.50/24', 'CIDR updated after retry success');
    is(scalar(@Proxmox::UI::messages), $message_count, 'no new error dialog after successful retry');
}

sub scenario_empty_scan {
    $ENV{FAKE_SCAN_MODE} = 'empty';
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);

    is(scalar(@{ $combo->{labels} }), 0, 'empty scan leaves SSID list empty');
    like($status->{markup}, qr/No wireless networks found on wlan0/, 'empty scan shows clear status');
    check(!find_button($widgets, 'Connect')->get_sensitive(), 'Connect disabled when no networks found');

    find_button($widgets, 'Use Ethernet')->clicked();
    like($status->{markup}, qr/Ethernet selected/, 'Use Ethernet works after empty scan');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after Ethernet fallback');
    is(Proxmox::Install::Config::get_mngmt_nic(), undef, 'Ethernet fallback leaves Config baseline intact');
}

sub scenario_no_adapter {
    my (undef, $widgets) = new_view();
    my $status = find_status($widgets);

    like($status->{markup}, qr/No wireless interfaces detected/, 'no adapter shows clear status');
    check(!find_button($widgets, 'Connect')->get_sensitive(), 'Connect disabled without adapter');
    check(!find_button($widgets, 'Rescan')->get_sensitive(), 'Rescan disabled without adapter');
    check(!find_button($widgets, 'Hidden Network...')->get_sensitive(), 'Hidden Network disabled without adapter');
    check(!find_button($widgets, 'Static IP...')->get_sensitive(), 'Static IP disabled without adapter');
    check(find_button($widgets, 'Use Ethernet')->get_sensitive(), 'Use Ethernet enabled without adapter');

    find_button($widgets, 'Use Ethernet')->clicked();
    like($status->{markup}, qr/Ethernet selected/, 'Ethernet fallback works without adapter');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after Ethernet fallback');
}

sub scenario_scan_failure_rfkill {
    $ENV{FAKE_SCAN_FAIL} = '1';
    $ENV{FAKE_WPA_SCAN_FAIL} = '1';
    $ENV{FAKE_RFKILL_BLOCKED} = '1';
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);

    like($status->{markup}, qr/Scan failed/, 'scan failure shows Scan failed status');
    like($status->{markup}, qr/rfkill/, 'scan failure mentions rfkill when radio is blocked');
    is(scalar(@{ $combo->{labels} }), 0, 'failed scan leaves no stale networks');
    check(!find_button($widgets, 'Connect')->get_sensitive(), 'Connect disabled after scan failure');
    find_button($widgets, 'Use Ethernet')->clicked();
    is(Proxmox::Install::WiFi::validate(), 1, 'Ethernet fallback works after scan failure');
}

sub scenario_ethernet_fallback {
    Proxmox::Install::Config::reset(
        mngmt_nic => 'eth0',
        cidr => '10.0.0.5/24',
        gateway => '10.0.0.1',
        dns => '10.0.0.2',
    );
    my $env = Proxmox::Install::RunEnv::default_env();
    $env->{network}->{interfaces}->{eth0}->{state} = 'UP';
    $env->{network}->{interfaces}->{eth0}->{addresses} = [
        { family => 'inet', address => '10.0.0.5', prefix => 24 },
    ];
    Proxmox::Install::RunEnv::reset($env);

    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);
    $combo->set_active(0);
    connect_with_password($widgets, 'correct horse battery staple');
    is(Proxmox::Install::Config::get_mngmt_nic(), 'wlan0', 'Wi-Fi connection replaces management NIC');
    is(Proxmox::Install::RunEnv::get()->{network}->{interfaces}->{wlan0}->{state}, 'UP',
        'Wi-Fi connection marks wlan0 UP in RunEnv');
    check(-f "$STATE/result.env", 'Wi-Fi connection writes result.env');

    find_button($widgets, 'Use Ethernet')->clicked();
    like($status->{markup}, qr/Ethernet selected/, 'Use Ethernet status shown after Wi-Fi connection');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after Ethernet fallback');
    my $cfg = Proxmox::Install::Config::snapshot();
    is($cfg->{mngmt_nic}, 'eth0', 'Ethernet fallback restores baseline management NIC');
    is($cfg->{cidr}, '10.0.0.5/24', 'Ethernet fallback restores baseline CIDR');
    is($cfg->{gateway}, '10.0.0.1', 'Ethernet fallback restores baseline gateway');
    is($cfg->{dns}, '10.0.0.2', 'Ethernet fallback restores baseline DNS');
    my $iface = Proxmox::Install::RunEnv::get()->{network}->{interfaces}->{wlan0};
    is($iface->{state}, 'DOWN', 'Ethernet fallback restores RunEnv interface state');
    check(!exists $iface->{addresses}, 'Ethernet fallback removes temporary RunEnv addresses');
    check(!-f "$STATE/result.env", 'Ethernet fallback clears saved Wi-Fi result');
    check(!-f "$STATE/psk", 'Ethernet fallback clears saved Wi-Fi passphrase');
}

sub scenario_static_ip {
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);
    $combo->set_active(0);

    my $static_button = find_button($widgets, 'Static IP...');
    Gtk3::Test::queue_dialog(response => 'ok', values => ['192.168.1.20/24', '192.168.1.1', '192.168.1.1, 1.1.1.1']);
    $static_button->clicked();
    is($static_button->get_label(), 'Static IP (configured)...', 'Static IP button reflects configuration');
    like($status->{markup}, qr/Static IPv4 configured: 192\.168\.1\.20\/24/, 'static IP status shown');

    connect_with_password($widgets, 'correct horse battery staple');
    like($status->{markup}, qr/Connected to 'Test Net' on wlan0/, 'static connect succeeds');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after static connect');

    my @args = connect_invocation_args();
    my %arg;
    for my $i (0 .. $#args - 1) {
        $arg{ $args[$i] } = $args[$i + 1] if $args[$i] =~ /^--/;
    }
    is($arg{'--method'}, 'static', 'backend invoked with --method static');
    is($arg{'--cidr'}, '192.168.1.20/24', 'backend invoked with static CIDR');
    is($arg{'--gateway'}, '192.168.1.1', 'backend invoked with static gateway');
    is($arg{'--dns'}, '192.168.1.1, 1.1.1.1', 'backend invoked with static DNS list');

    my $cfg = Proxmox::Install::Config::snapshot();
    is($cfg->{cidr}, '192.168.1.20/24', 'Config receives static CIDR');
    is($cfg->{gateway}, '192.168.1.1', 'Config receives static gateway');
    is($cfg->{dns}, '192.168.1.1', 'Config receives first static DNS server');
    like(read_file("$STATE/result.env"), qr/method=static/, 'result.env records static method');
}

sub scenario_hidden_network {
    my (undef, $widgets) = new_view();
    my $status = find_status($widgets);
    Gtk3::Test::queue_dialog(response => 'ok', values => ['My Hidden Net']);
    Gtk3::Test::queue_dialog(response => 'ok', values => ['hiddenpass123']);
    find_button($widgets, 'Hidden Network...')->clicked();

    like($status->{markup}, qr/Connected to 'My Hidden Net' on wlan0/, 'hidden SSID connection succeeds');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after hidden SSID connect');
    my $cfg = Proxmox::Install::Config::snapshot();
    is($cfg->{mngmt_nic}, 'wlan0', 'hidden connection hands off wlan0');
    like(read_file("$STATE/wpa_supplicant-wlan0.conf"), qr/scan_ssid=1/, 'supplicant config scans for hidden SSID');
}

sub scenario_open_network {
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);
    $combo->set_active(1);
    is(Proxmox::Install::WiFi::selected_ssid(), 'Guest Wi-Fi', 'open network selected');
    push @Proxmox::UI::prompt_responses, 1;
    find_button($widgets, 'Connect')->clicked();

    like($status->{markup}, qr/Connected to 'Guest Wi-Fi' on wlan0/, 'open network connection succeeds');
    like($Proxmox::UI::prompts[0], qr/open and does not use WPA2/, 'open network requires confirmation');
    my @args = connect_invocation_args();
    check(scalar(grep { $_ eq '--open' } @args) == 1, 'backend invoked with --open');
    check(!-f "$STATE/psk", 'open network stores no passphrase');
    is(Proxmox::Install::Config::get_mngmt_nic(), 'wlan0', 'open connection hands off wlan0');
}

sub scenario_short_password_validation {
    my (undef, $widgets) = new_view();
    my $combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);
    $combo->set_active(0);

    connect_with_password($widgets, 'short');
    like($status->{markup}, qr/Connection failed/, 'invalid short passphrase reports failure');
    like($status->{markup}, qr/WPA2 passphrase must be/, 'short passphrase error names requirement');
    like($Proxmox::UI::messages[0], qr/Wi-Fi connection failed/, 'short passphrase shows error dialog');
    check(!-f "$STATE/result.env", 'short passphrase leaves no result.env');
    is(count_glob("$STATE/psk-*"), 0, 'short passphrase temp file removed');
    is(Proxmox::Install::WiFi::validate(), 0, 'validation blocks Next after validation failure');
}

sub scenario_multiple_ifaces {
    my (undef, $widgets) = new_view();
    my $iface_combo = find_iface_combo($widgets);
    check(defined($iface_combo), 'interface combo present with two adapters');
    is(scalar(@{ $iface_combo->{labels} }), 2, 'detect lists both wireless adapters');
    like($iface_combo->{labels}->[0], qr/^wlan0 \(wl, 02:00:00:00:00:01\)/, 'first adapter info shown');
    like($iface_combo->{labels}->[1], qr/^wlan1 \(wl, 02:00:00:00:00:03\)/, 'second adapter info shown');

    my $ssid_combo = find_ssid_combo($widgets);
    my $status = find_status($widgets);
    $iface_combo->set_active(1);
    is(Proxmox::Install::WiFi::current_iface(), 'wlan1', 'selected second wireless interface');
    $ssid_combo->set_active(0);
    connect_with_password($widgets, 'correct horse battery staple');
    like($status->{markup}, qr/Connected to 'Test Net' on wlan1/, 'connection uses selected second adapter');
    is(Proxmox::Install::Config::get_mngmt_nic(), 'wlan1', 'Config handed off selected adapter');

    my $interfaces = Proxmox::Install::RunEnv::get()->{network}->{interfaces};
    check(exists $interfaces->{wlan1}, 'unknown boot-time interface added to RunEnv view');
    check(!exists $interfaces->{wlan1}->{pinned_id}, 'synthetic interface has no pinned_id');
    is($interfaces->{wlan1}->{state}, 'UP', 'synthetic interface marked UP');
    is($interfaces->{wlan0}->{state}, 'DOWN', 'other interface state untouched');

    find_button($widgets, 'Use Ethernet')->clicked();
    $interfaces = Proxmox::Install::RunEnv::get()->{network}->{interfaces};
    check(!exists $interfaces->{wlan1}, 'Ethernet fallback removes synthetic interface');
    is($interfaces->{wlan0}->{state}, 'DOWN', 'Ethernet fallback leaves original interface intact');
    is(Proxmox::Install::Config::get_mngmt_nic(), undef, 'Ethernet fallback restores baseline Config');
    is(Proxmox::Install::WiFi::validate(), 1, 'validation passes after Ethernet fallback');
}
