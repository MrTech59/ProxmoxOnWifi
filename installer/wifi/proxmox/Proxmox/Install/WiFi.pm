package Proxmox::Install::WiFi;

# Graphical Wi-Fi configuration stage for the Proxmox installer.
#
# The GTK front-end only collects user input and displays status. All wireless
# operations (adapter detection, scanning, WPA2 association, DHCP/static
# addressing and connectivity checks) are executed by pwe-wifi-stage.sh, which
# uses the iw / wpa_supplicant / wpa_cli / rfkill / dhclient tools injected into
# the live installer environment.

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempfile);
use Glib;
use Gtk3;

use Proxmox::Install::Config;
use Proxmox::Install::RunEnv;
use Proxmox::Sys::Command qw(run_command);
use Proxmox::UI;

my $ui;

# Original Config network values, captured before the Wi-Fi stage changes them.
my $baseline_config;

# RunEnv mutation applied for the current Wi-Fi connection (for Ethernet rollback).
my $handoff;

sub stage_script {
    return $ENV{PVE_WIFI_STAGE}
        // '/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh';
}

sub state_dir {
    return $ENV{PWE_WIFI_STATE_DIR} // '/run/proxmox-wifi';
}

sub ensure_state_dir {
    my $dir = state_dir();
    make_path($dir) unless -d $dir;
    chmod 0700, $dir;
    return $dir;
}

# Run the stage script. Standard error is redirected to a private temp file so
# backend diagnostics survive run_command()'s non-zero exit croak (the croak
# itself only contains the exit code). Secrets are never passed on stdin or the
# command line: the passphrase is written to a mode-0600 file and passed via
# --psk-file, so Proxmox::Log never records it.
sub run_stage {
    my ($args, $input, $want_output) = @_;

    my $script = stage_script();
    my ($efh, $errfile) = tempfile('pwe-wifi-stage-XXXXXX', DIR => ensure_state_dir(), UNLINK => 0);
    close $efh;

    my $output = '';
    my $ok = eval {
        $output = run_command(
            [
                '/bin/bash',
                '-c',
                'err=$1; shift; exec "$@" 2>"$err"',
                '_',
                $errfile,
                $script,
                @$args,
            ],
            undef,
            $input,
            0,
            1,
        );
        1;
    };
    my $err = $@;

    my $detail = '';
    if (open my $rfh, '<', $errfile) {
        local $/;
        $detail = <$rfh> // '';
        close $rfh;
    }
    unlink $errfile if defined $errfile && length $errfile;

    if (!$ok) {
        $err //= 'command failed';
        $err =~ s/\s* at \S+ line \d+\.\n?//g;
        $err =~ s/\s+$//;
        my @lines = grep { length } map { my $line = $_; $line =~ s/\s+$//; $line } split /\n/, $detail;
        my @diag = grep { /^\[proxmox-wifi\] (?:error|warning):/ } @lines;
        my $msg = @diag ? join("\n", @diag) : (@lines ? join("\n", @lines) : $err);
        die "$msg\n";
    }

    return $output // '';
}

sub set_status {
    my ($text, $color) = @_;
    return unless $ui && $ui->{status};
    (my $safe = $text // '') =~ s/&/&amp;/g;
    $safe =~ s/</&lt;/g;
    $safe =~ s/>/&gt;/g;
    $ui->{status}->set_markup("<span foreground='$color'>$safe</span>");
}

sub get_ifaces {
    my $output = eval { run_stage(['detect', '--format', 'tsv'], undef, 1) };
    if (my $err = $@) {
        $err =~ s/\s+$//;
        my $msg = "Wireless detection failed: $err";
        if ($ui && $ui->{status}) {
            set_status($msg, '#f44336');
        } else {
            $ui->{detect_error} = $msg if $ui;
        }
        return ();
    }
    my @ifaces;
    for my $line (split /\n/, $output) {
        my ($name, $driver, $mac, $state) = split /\t/, $line, 4;
        next if !defined($name) || $name eq '';
        push @ifaces, {
            name => $name,
            driver => (defined($driver) && length($driver)) ? $driver : 'unknown',
            mac => (defined($mac) && length($mac)) ? $mac : 'unknown',
            state => (defined($state) && length($state)) ? $state : 'unknown',
        };
    }
    return @ifaces;
}

sub read_status {
    my $output = eval { run_stage(['status', '--format', 'tsv'], undef, 1) };
    return undef if $@;
    my %status;
    for my $line (split /\n/, $output) {
        my ($key, $value) = split /\t/, $line, 2;
        next if !defined($key) || $key eq '';
        $status{$key} = $value // '';
    }
    return undef if ($status{status} // '') ne 'connected';
    return undef if ($status{interface} // '') eq '' || ($status{ssid} // '') eq '';
    return undef if ($status{method} // '') !~ /^(?:dhcp|static)$/;
    return \%status;
}

sub current_iface {
    if (my $combo = $ui->{iface_combo}) {
        my $id = $combo->get_active_id() // '';
        return undef if $id eq '' || $id eq 'none';
        return $id;
    }
    return $ui->{single_iface};
}

sub selected_ssid {
    return undef unless $ui && $ui->{ssid_combo};
    my $active = $ui->{ssid_combo}->get_active();
    return undef if $active < 0;
    my $idx = $ui->{ssid_ids}->[$active];
    return undef if !defined($idx);
    return $ui->{ssids}->[$idx];
}

sub selected_security {
    return undef unless $ui && $ui->{ssid_combo};
    my $active = $ui->{ssid_combo}->get_active();
    return undef if $active < 0;
    my $idx = $ui->{ssid_ids}->[$active];
    return undef if !defined($idx);
    return $ui->{securities}->[$idx];
}

sub valid_ipv4 {
    my ($ip) = @_;
    return 0 unless defined($ip) && $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
    my @octets = ($1, $2, $3, $4);
    return !grep { $_ > 255 } @octets;
}

sub save_baseline_config {
    return if defined $baseline_config;
    $baseline_config = {
        mngmt_nic => Proxmox::Install::Config::get_mngmt_nic(),
        cidr => Proxmox::Install::Config::get_cidr(),
        gateway => Proxmox::Install::Config::get_gateway(),
        dns => Proxmox::Install::Config::get_dns(),
    };
}

sub restore_baseline_config {
    return unless defined $baseline_config;
    Proxmox::Install::Config::set_mngmt_nic($baseline_config->{mngmt_nic});
    Proxmox::Install::Config::set_cidr($baseline_config->{cidr});
    Proxmox::Install::Config::set_gateway($baseline_config->{gateway});
    Proxmox::Install::Config::set_dns($baseline_config->{dns});
}

# Undo the RunEnv display changes made for the previous Wi-Fi connection.
sub rollback_run_env_handoff {
    return unless $handoff;
    my $run_env = Proxmox::Install::RunEnv::get();
    my $interfaces = $run_env->{network}->{interfaces};
    my $iface = $handoff->{iface};
    if ($interfaces) {
        if ($handoff->{synthetic}) {
            delete $interfaces->{$iface};
        } elsif (my $entry = $interfaces->{$iface}) {
            $entry->{state} = $handoff->{orig_state};
            if ($handoff->{had_addresses}) {
                $entry->{addresses} = $handoff->{orig_addresses};
            } else {
                delete $entry->{addresses};
            }
        }
    }
    $handoff = undef;
}

# Populate the standard network configuration (Config) and the in-memory
# RunEnv interface view from the successful connection result, so the stock
# ipconf page shows the associated wireless interface with its live address,
# gateway and DNS prefilled. No new Config keys are introduced (TUI/auto
# compatibility).
sub apply_connection {
    my ($iface) = @_;

    my $status = read_status()
        or die "no successful Wi-Fi connection result is available\n";

    my $result_iface = $status->{interface};
    die "Wi-Fi result interface '$result_iface' does not match '$iface'\n"
        if $result_iface ne $iface;

    my $ip = $status->{ip} // '';
    my $prefix = $status->{prefix} // '';
    die "Wi-Fi connection result has no valid IPv4 address\n"
        if !valid_ipv4($ip) || $prefix !~ /^\d{1,2}$/ || $prefix < 1 || $prefix > 32;

    my $gateway = $status->{gateway} // '';
    $gateway =~ s/^\s+|\s+$//g;
    $gateway = undef if !valid_ipv4($gateway);

    my ($dns) = split /,/, ($status->{dns} // '');
    $dns = '' if !defined $dns;
    $dns =~ s/^\s+|\s+$//g;
    $dns = undef if !valid_ipv4($dns);
    # The stock installer stores one nameserver in Config; fall back to the
    # gateway when DHCP supplied no DNS server (same default as stock ipconf).
    $dns //= $gateway;

    rollback_run_env_handoff();

    my $run_env = Proxmox::Install::RunEnv::get();
    $run_env->{network} //= {};
    my $interfaces = $run_env->{network}->{interfaces} //= {};
    my $addresses = [{ family => 'inet', address => $ip, prefix => 0 + $prefix }];

    if (my $entry = $interfaces->{$iface}) {
        $handoff = {
            iface => $iface,
            synthetic => 0,
            orig_state => $entry->{state},
            had_addresses => exists($entry->{addresses}) ? 1 : 0,
            orig_addresses =>
                exists($entry->{addresses})
                ? [map { +{%$_} } @{ $entry->{addresses} // [] }]
                : undef,
        };
        $entry->{state} = 'UP';
        $entry->{addresses} = $addresses;
    } else {
        my ($info) = grep { $_->{name} eq $iface } @{ $ui->{ifaces} // [] };
        $interfaces->{$iface} = {
            name => $iface,
            mac => $info->{mac} // 'unknown',
            driver => $info->{driver} // 'unknown',
            state => 'UP',
            addresses => $addresses,
            # deliberately no pinned_id: the boot-time pin map did not know
            # this interface, and extract_data() requires a mapping per pinned NIC
        };
        $handoff = { iface => $iface, synthetic => 1 };
    }

    Proxmox::Install::Config::set_mngmt_nic($iface);
    Proxmox::Install::Config::set_cidr("$ip/$prefix");
    Proxmox::Install::Config::set_gateway($gateway);
    Proxmox::Install::Config::set_dns($dns);

    return $status;
}

sub rollback_handoff {
    rollback_run_env_handoff();
    restore_baseline_config();
}

# Simple text-entry dialog. Returns entered text or undef on cancel.
sub entry_dialog {
    my ($title, $label, $secret) = @_;

    my $dialog = Gtk3::Dialog->new($title, $ui->{window}, 'modal', '_OK', 'ok', '_Cancel', 'cancel');
    $dialog->set_default_size(420, -1);
    my $vbox = Gtk3::Box->new('vertical', 8);
    $vbox->set_margin_start(16);
    $vbox->set_margin_end(16);
    $vbox->set_margin_top(12);
    $vbox->set_margin_bottom(12);
    my $lbl = Gtk3::Label->new($label);
    $lbl->set_xalign(0.0);
    $lbl->set_line_wrap(1);
    $vbox->pack_start($lbl, 0, 0, 0);
    my $entry = Gtk3::Entry->new();
    $entry->set_visibility($secret ? 0 : 1);
    $entry->set_activates_default(1);
    $entry->set_width_chars(36);
    $vbox->pack_start($entry, 0, 0, 0);
    $dialog->get_content_area()->pack_start($vbox, 1, 1, 0);
    $dialog->show_all();
    $dialog->set_default_response('ok');

    my $result;
    if ($dialog->run() eq 'ok') {
        my $text = $entry->get_text() // '';
        $text =~ s/^\s+|\s+$//g unless $secret;
        $result = $text;
    }
    $dialog->destroy();
    return $result;
}

sub static_ip_dialog {
    my $h = $ui->{static} //= { cidr => '', gateway => '', dns => '' };

    my $dialog = Gtk3::Dialog->new('Static IP (advanced)', $ui->{window}, 'modal', '_OK', 'ok', '_Cancel', 'cancel');
    $dialog->set_default_size(460, -1);
    my $vbox = Gtk3::Box->new('vertical', 8);
    $vbox->set_margin_start(16);
    $vbox->set_margin_end(16);
    $vbox->set_margin_top(12);
    $vbox->set_margin_bottom(12);
    my $lbl = Gtk3::Label->new(
        "Leave all fields empty to use DHCP.\n"
            . "Static IPv4 example: 192.168.1.20/24, gateway 192.168.1.1, DNS 192.168.1.1"
    );
    $lbl->set_xalign(0.0);
    $lbl->set_line_wrap(1);
    $vbox->pack_start($lbl, 0, 0, 0);

    my %entries;
    for my $spec (
        ['Address (CIDR)', 'cidr', '192.168.1.20/24'],
        ['Gateway', 'gateway', '192.168.1.1'],
        ['DNS servers', 'dns', '192.168.1.1 or comma-separated'],
    ) {
        my ($text, $key, $placeholder) = @$spec;
        my $row = Gtk3::Box->new('horizontal', 8);
        my $l = Gtk3::Label->new($text);
        $l->set_size_request(120, -1);
        $l->set_xalign(1.0);
        my $e = Gtk3::Entry->new();
        $e->set_text($h->{$key} // '');
        $e->set_placeholder_text($placeholder);
        $e->set_width_chars(28);
        $row->pack_start($l, 0, 0, 0);
        $row->pack_start($e, 1, 1, 0);
        $vbox->pack_start($row, 0, 0, 0);
        $entries{$key} = $e;
    }
    $dialog->get_content_area()->pack_start($vbox, 1, 1, 0);
    $dialog->show_all();
    $dialog->set_default_response('ok');

    if ($dialog->run() eq 'ok') {
        $h->{$_} = $entries{$_}->get_text() // '' for keys %entries;
        for my $key (keys %entries) { $h->{$key} =~ s/^\s+|\s+$//g; }
        my $configured = grep { length($h->{$_} // '') } qw(cidr gateway dns);
        $ui->{static_button}->set_label($configured ? 'Static IP (configured)...' : 'Static IP...');
        set_status(
            $configured
            ? "Static IPv4 configured: $h->{cidr}"
            : 'DHCP selected for the next Wi-Fi connection.',
            '#ffd54f',
        );
    }
    $dialog->destroy();
}

sub do_connect {
    my ($iface, $ssid, $security, $psk) = @_;

    my $static = $ui->{static};
    my $has_static = $static && grep { length($_ // '') } values %$static;
    my @args = ('connect', '--iface', $iface, '--ssid', $ssid, '--timeout', '30');
    if ($has_static) {
        push @args, '--method', 'static';
        push @args, '--cidr', $static->{cidr} if length($static->{cidr} // '');
        push @args, '--gateway', $static->{gateway} if length($static->{gateway} // '');
        push @args, '--dns', $static->{dns} if length($static->{dns} // '');
    } else {
        push @args, '--method', 'dhcp';
    }

    my $open = !defined($security) || $security =~ /^(?:open|none|unknown)$/i;
    my $psk_file;
    if (!$open) {
        if (!defined($psk) || length($psk) == 0) {
            set_status("A WPA2 passphrase is required for '$ssid'.", '#ff9800');
            return 0;
        }
        my $dir = ensure_state_dir();
        my ($fh, $file) = tempfile('psk-XXXXXX', DIR => $dir, UNLINK => 0);
        binmode $fh;
        if (!print {$fh} "$psk\n") {
            close $fh;
            unlink $file;
            set_status('Could not store the Wi-Fi passphrase securely.', '#f44336');
            return 0;
        }
        close $fh;
        chmod 0600, $file;
        $psk_file = $file;
        push @args, '--psk-file', $psk_file;
    } else {
        push @args, '--open';
    }

    if (defined($ui->{connected_iface}) && $ui->{connected_iface} ne $iface) {
        my $old_iface = $ui->{connected_iface};
        eval { run_stage(['disconnect', '--iface', $old_iface], undef, 0); 1 };
    }
    $ui->{connected} = 0;
    $ui->{connected_iface} = undef;
    set_status("Connecting to '$ssid' on $iface...", '#ffd54f');
    Proxmox::UI::process_events();

    my $ok = eval { run_stage(\@args, undef, 0); 1 };
    my $err = $@;
    unlink $psk_file if defined $psk_file && length $psk_file;

    if (!$ok) {
        $err //= 'unknown error';
        $err =~ s/\s+$//;
        set_status("Connection failed: $err", '#f44336');
        Proxmox::UI::message(
            "Wi-Fi connection failed:\n$err\n\n"
                . "Press Connect to retry this network, pick another network or Rescan, "
                . "or choose Use Ethernet to continue without Wi-Fi."
        );
        return 0;
    }

    my $applied = eval { apply_connection($iface); 1 };
    if (!$applied) {
        my $aerr = $@ // 'unknown error';
        $aerr =~ s/\s+$//;
        set_status("Connected, but installer network handoff failed: $aerr", '#f44336');
        Proxmox::UI::message(
            "Wi-Fi connected, but the installer could not apply the network settings:\n$aerr\n\n"
                . "Choose Use Ethernet to continue with the standard network configuration."
        );
        return 0;
    }

    set_status("Connected to '$ssid' on $iface. Press Next to continue, or Connect to change networks.", '#4caf50');
    $ui->{connected} = 1;
    $ui->{connected_iface} = $iface;
    return 1;
}

sub connect_selected {
    my $iface = current_iface();
    if (!defined $iface) {
        set_status('No wireless interface detected. Choose Use Ethernet to continue.', '#ff9800');
        return 0;
    }
    my $ssid = selected_ssid();
    if (!defined $ssid || $ssid eq '') {
        set_status('Select a wireless network first, or press Rescan.', '#ff9800');
        return 0;
    }

    my $security = selected_security() // '';
    if ($security =~ /^WEP$/i) {
        set_status("'$ssid' uses WEP, which is not supported. Choose a WPA2 network.", '#ff9800');
        Proxmox::UI::message("WEP networks are not supported.\n\nSelect a WPA2-PSK or open network.");
        return 0;
    }
    if ($security =~ /^WPA$/i) {
        set_status("'$ssid' uses WPA (TKIP), which is not supported. Choose a WPA2 network.", '#ff9800');
        Proxmox::UI::message("WPA (TKIP) networks are not supported.\n\nSelect a WPA2-PSK or open network.");
        return 0;
    }

    my $open = $security =~ /^(?:open|none|unknown)$/i || $security eq '';
    my $psk;
    if ($open) {
        return 0 unless Proxmox::UI::prompt(
            "The network '$ssid' is open and does not use WPA2 encryption. Connect anyway?"
        );
    } else {
        $psk = entry_dialog('Wi-Fi Password', "Enter the WPA2 passphrase for '$ssid':", 1);
        return 0 if !defined $psk;
    }

    return do_connect($iface, $ssid, $security, $psk);
}

sub connect_hidden {
    my $iface = current_iface();
    if (!defined $iface) {
        set_status('No wireless interface detected. Choose Use Ethernet to continue.', '#ff9800');
        return 0;
    }
    my $ssid = entry_dialog('Hidden Network', 'Enter the hidden network SSID:', 0);
    return 0 if !defined $ssid || $ssid eq '';
    my $psk = entry_dialog('Wi-Fi Password', "Enter the WPA2 passphrase for '$ssid':", 1);
    return 0 if !defined $psk;
    return do_connect($iface, $ssid, 'WPA2', $psk);
}

sub clear_ssid_combo {
    return unless $ui && $ui->{ssid_combo};
    $ui->{ssid_combo}->remove_all();
    $ui->{ssid_ids} = [];
    $ui->{ssids} = [];
    $ui->{securities} = [];
    $ui->{network_count} = 0;
}

sub on_scan {
    my $iface = current_iface();
    if (!defined $iface) {
        clear_ssid_combo();
        $ui->{connect_button}->set_sensitive(0);
        set_status('No wireless interface detected. Choose Use Ethernet to continue.', '#ff9800');
        return 0;
    }

    $ui->{scan_button}->set_sensitive(0);
    $ui->{connect_button}->set_sensitive(0);
    clear_ssid_combo();
    set_status("Scanning $iface for wireless networks...", '#ffd54f');
    Proxmox::UI::process_events();

    my $output = eval { run_stage(['scan', '--iface', $iface, '--format', 'tsv'], undef, 1) };
    my $err = $@;
    $ui->{scan_button}->set_sensitive(1);

    if ($err) {
        $err =~ s/\s+$//;
        set_status("Scan failed: $err", '#f44336');
        return 0;
    }

    my $idx = 0;
    for my $line (split /\n/, $output) {
        next if $line eq '';
        my ($ssid, $security, $signal, $freq) = split /\t/, $line, 5;
        next if !defined($ssid) || $ssid eq '';
        $security = 'Unknown' if !defined($security) || $security eq '';
        my $display = $ssid;
        my $label = $display;
        $label .= "  -  $security";
        $label .= "  (signal $signal" if defined($signal) && $signal ne '';
        $label .= ", $freq MHz" if defined($freq) && $freq ne '';
        $label .= ')' if defined($signal) && $signal ne '';
        $ui->{ssids}->[$idx] = $ssid;
        $ui->{securities}->[$idx] = $security;
        $ui->{ssid_ids}->[$idx] = $idx;
        $ui->{ssid_combo}->append(sprintf('%d', $idx), $label);
        $idx++;
    }
    $ui->{network_count} = $idx;

    if ($idx == 0) {
        set_status("No wireless networks found on $iface. Check the radio or press Rescan.", '#ff9800');
        return 0;
    }

    $ui->{ssid_combo}->set_active(0);
    $ui->{connect_button}->set_sensitive(1);
    set_status("Found $idx wireless network(s). Select one and press Connect.", '#4caf50');
    return $idx;
}

sub on_ethernet {
    my $iface = $ui->{connected_iface} // current_iface();
    rollback_handoff();
    $ui->{connected_iface} = undef;
    if (defined $iface) {
        eval { run_stage(['disconnect', '--iface', $iface], undef, 0); 1 };
    }
    $ui->{connected} = 0;
    $ui->{ethernet} = 1;
    set_status('Ethernet selected. Continue with the standard network configuration.', '#ffffff');
    return 1;
}

sub create_view {
    my ($gtk_state) = @_;

    save_baseline_config();
    $ui = {
        connected => 0,
        ethernet => 0,
        ssids => [],
        ssid_ids => [],
        securities => [],
        network_count => 0,
        static => { cidr => '', gateway => '', dns => '' },
    };
    $ui->{window} = $gtk_state->{window};

    my $vbox = Gtk3::Box->new('vertical', 10);
    $vbox->set_margin_start(24);
    $vbox->set_margin_end(24);
    $vbox->set_margin_top(14);
    $vbox->set_margin_bottom(14);

    my $intro = Gtk3::Label->new(
        'Select a wireless interface and network, then enter the WPA2 passphrase to connect. '
            . 'Use Ethernet to continue with the standard Proxmox network configuration.'
    );
    $intro->set_line_wrap(1);
    $intro->set_xalign(0.0);
    $vbox->pack_start($intro, 0, 0, 0);

    my $grid = Gtk3::Grid->new();
    $grid->set_column_spacing(10);
    $grid->set_row_spacing(8);
    $vbox->pack_start($grid, 0, 0, 0);

    my $row = 0;

    my @ifaces = get_ifaces();
    $ui->{ifaces} = \@ifaces;
    if (@ifaces == 1) {
        my $i = $ifaces[0];
        $ui->{single_iface} = $i->{name};
        my $lbl = Gtk3::Label->new("Interface: $i->{name} ($i->{driver}, $i->{mac})");
        $lbl->set_xalign(0.0);
        $grid->attach($lbl, 0, $row, 3, 1);
        $row++;
    } elsif (@ifaces > 1) {
        my $iface_label = Gtk3::Label->new('Wireless interface');
        $iface_label->set_xalign(1.0);
        my $iface_combo = Gtk3::ComboBoxText->new();
        for my $i (@ifaces) {
            $iface_combo->append($i->{name}, "$i->{name} ($i->{driver}, $i->{mac})");
        }
        $iface_combo->set_active(0);
        $grid->attach($iface_label, 0, $row, 1, 1);
        $grid->attach($iface_combo, 1, $row, 2, 1);
        $row++;
        $ui->{iface_combo} = $iface_combo;
    } else {
        my $lbl = Gtk3::Label->new('No wireless interfaces detected. Choose Use Ethernet to continue.');
        $lbl->set_xalign(0.0);
        $grid->attach($lbl, 0, $row, 3, 1);
        $row++;
    }

    my $ssid_label = Gtk3::Label->new('Wi-Fi network');
    $ssid_label->set_xalign(1.0);
    my $ssid_combo = Gtk3::ComboBoxText->new();
    $ssid_combo->set_size_request(420, -1);
    $grid->attach($ssid_label, 0, $row, 1, 1);
    $grid->attach($ssid_combo, 1, $row, 2, 1);
    $row++;

    my $button_box = Gtk3::Box->new('horizontal', 8);
    $button_box->set_margin_top(6);
    my $connect_button = Gtk3::Button->new_with_label('Connect');
    my $scan_button = Gtk3::Button->new_with_label('Rescan');
    my $hidden_button = Gtk3::Button->new_with_label('Hidden Network...');
    my $static_button = Gtk3::Button->new_with_label('Static IP...');
    my $ethernet_button = Gtk3::Button->new_with_label('Use Ethernet');
    $button_box->pack_start($connect_button, 0, 0, 0);
    $button_box->pack_start($scan_button, 0, 0, 0);
    $button_box->pack_start($hidden_button, 0, 0, 0);
    $button_box->pack_start($static_button, 0, 0, 0);
    $button_box->pack_start($ethernet_button, 0, 0, 0);
    $vbox->pack_start($button_box, 0, 0, 0);

    my $status = Gtk3::Label->new('Scanning for wireless networks...');
    $status->set_line_wrap(1);
    $status->set_xalign(0.0);
    $vbox->pack_start($status, 0, 0, 0);

    $ui->{ssid_combo} = $ssid_combo;
    $ui->{scan_button} = $scan_button;
    $ui->{connect_button} = $connect_button;
    $ui->{static_button} = $static_button;
    $ui->{status} = $status;

    $connect_button->signal_connect(clicked => sub { connect_selected(); });
    $scan_button->signal_connect(clicked => sub { on_scan(); });
    $hidden_button->signal_connect(clicked => sub { connect_hidden(); });
    $static_button->signal_connect(clicked => sub { static_ip_dialog(); });
    $ethernet_button->signal_connect(clicked => sub { on_ethernet(); });

    $connect_button->set_sensitive(0);
    $ssid_combo->set_sensitive(0);
    $vbox->show_all();

    if (@ifaces) {
        $ssid_combo->set_sensitive(1);
        # Run the initial scan after create_wifi_view() has packed and shown
        # this box, so the scanning status is visible while iw works.
        Glib::Timeout->add(
            0,
            sub {
                on_scan();
                # Re-entering the page after a successful connection: keep
                # Next usable without forcing a reconnect.
                if (my $status_info = read_status()) {
                    my ($idx) = grep { $ifaces[$_]->{name} eq $status_info->{interface} } 0 .. $#ifaces;
                    if (defined($idx)) {
                        $ui->{iface_combo}->set_active($idx) if $ui->{iface_combo};
                        if ((current_iface() // '') eq $status_info->{interface}) {
                            $ui->{connected} = 1;
                            $ui->{connected_iface} = $status_info->{interface};
                            set_status(
                                "Connected to '$status_info->{ssid}' on $status_info->{interface}. "
                                    . 'Press Next to continue, or Connect to change networks.',
                                '#4caf50',
                            );
                        }
                    }
                }
                return 0;
            },
        );
    } else {
        $scan_button->set_sensitive(0);
        $hidden_button->set_sensitive(0);
        $static_button->set_sensitive(0);
        set_status(
            $ui->{detect_error} // 'No wireless interfaces detected. Choose Use Ethernet to continue.',
            $ui->{detect_error} ? '#f44336' : '#ff9800',
        );
    }

    return $vbox;
}

sub validate {
    return 1 if $ui && ($ui->{connected} || $ui->{ethernet});
    Proxmox::UI::message('Connect to a Wi-Fi network, or press Use Ethernet to continue.');
    return 0;
}

1;
