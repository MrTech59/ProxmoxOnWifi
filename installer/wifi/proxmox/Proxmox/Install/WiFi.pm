package Proxmox::Install::WiFi;

use strict;
use warnings;

use Gtk3;

use Proxmox::UI;
use Proxmox::Sys::Command qw(run_command);

my $ui;

sub stage_script {
    return $ENV{PVE_WIFI_STAGE}
        // '/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh';
}

sub run_stage {
    my ($args, $input, $want_output) = @_;

    my $script = stage_script();
    my $output = eval {
        run_command(
            [$script, @$args],
            undef,
            $input,
            $want_output ? 0 : 1,
            1,
        )
    };
    if (my $err = $@) {
        $err =~ s/\s* at \S+ line \d+\.\n?//g;
        die $err;
    }
    return $output // '';
}

sub set_status {
    my ($text, $color) = @_;
    (my $safe = $text) =~ s/&/&amp;/g;
    $safe =~ s/</&lt;/g;
    $safe =~ s/>/&gt;/g;
    $ui->{status}->set_markup("<span foreground='$color'>$safe</span>");
}

sub selected_iface {
    my $iface = $ui->{iface_combo}->get_active_id() // '';
    return undef if $iface eq '' || $iface eq 'none';
    return $iface;
}

sub selected_ssid {
    my $manual = $ui->{ssid_entry}->get_text() // '';
    $manual =~ s/^\s+|\s+$//g;
    return $manual if length($manual);

    my $active = $ui->{ssid_combo}->get_active();
    return undef if $active < 0;
    my $idx = $ui->{ssid_ids}->[$active];
    return undef if !defined($idx);
    return $ui->{ssids}->[$idx];
}

sub populate_interfaces {
    my ($combo) = @_;
    my $output = eval { run_stage(['detect', '--format', 'tsv'], undef, 1) };
    if (my $err = $@) {
        set_status("Wireless detection failed: $err", 'red');
        return;
    }

    $combo->remove_all();
    my $found = 0;
    for my $line (split /\n/, $output) {
        my ($name, $driver, $mac, $state) = split /\t/, $line, 4;
        next if !defined($name) || $name eq '';
        $combo->append($name, "$name ($driver, $mac, $state)");
        $found++;
    }

    if (!$found) {
        $combo->append('none', 'No wireless interfaces detected');
        set_status('No wireless interfaces detected. Choose Ethernet to continue.', 'orange');
    } else {
        $combo->set_active(0);
        set_status('Select a wireless interface and scan for networks.', 'white');
    }
}

sub on_scan {
    my $iface = selected_iface();
    if (!defined($iface)) {
        Proxmox::UI::message('Select a wireless interface first.');
        return;
    }

    $ui->{scan_button}->set_sensitive(0);
    $ui->{connect_button}->set_sensitive(0);
    set_status("Scanning $iface for wireless networks...", 'yellow');
    Proxmox::UI::process_events();

    my $output = eval {
        run_stage(['scan', '--iface', $iface, '--format', 'tsv'], undef, 1)
    };
    $ui->{scan_button}->set_sensitive(1);
    $ui->{connect_button}->set_sensitive(1);

    if (my $err = $@) {
        set_status("Scan failed: $err", 'red');
        return;
    }

    $ui->{ssid_combo}->remove_all();
    $ui->{ssid_ids} = [];
    $ui->{ssids} = [];
    $ui->{securities} = [];

    my $idx = 0;
    for my $line (split /\n/, $output) {
        my ($ssid, $security, $signal, $freq) = split /\t/, $line, 5;
        next if !defined($ssid);
        $ssid = '<hidden>' if $ssid eq '';
        $ui->{ssids}->[$idx] = $ssid eq '<hidden>' ? '' : $ssid;
        $ui->{securities}->[$idx] = $security // 'Unknown';
        my $label = $ssid;
        $label .= " ($security";
        $label .= ", signal $signal" if defined($signal) && $signal ne '';
        $label .= ", $freq MHz" if defined($freq) && $freq ne '';
        $label .= ')';
        $ui->{ssid_ids}->[$idx] = $idx;
        $ui->{ssid_combo}->append(sprintf('%d', $idx), $label);
        $idx++;
    }
    $ui->{ssid_combo}->set_active(0) if $idx > 0;
    $ui->{ssid_combo}->set_sensitive($idx > 0);

    if ($idx == 0) {
        set_status("No networks found on $iface. Check the radio or rescan.", 'orange');
    } else {
        set_status("Found $idx network(s) on $iface.", 'green');
    }
}

sub on_connect {
    my $iface = selected_iface();
    my $ssid = selected_ssid();
    if (!defined($iface) || !defined($ssid) || $ssid eq '') {
        Proxmox::UI::message('Select or enter a wireless SSID first.');
        return;
    }

    my $open = $ui->{open_check}->get_active();
    my $psk = $ui->{psk_entry}->get_text() // '';
    if (!$open && length($psk) == 0) {
        Proxmox::UI::message('Enter the WPA2 passphrase, or check Open network.');
        return;
    }

    my $method = $ui->{method_combo}->get_active_id() // 'dhcp';
    my @args = ('connect', '--iface', $iface, '--ssid', $ssid, '--method', $method, '--timeout', '30');
    push @args, '--open' if $open;
    push @args, '--psk-stdin' if !$open;

    my %static = (
        cidr => $ui->{cidr_entry}->get_text() // '',
        gateway => $ui->{gateway_entry}->get_text() // '',
        dns => $ui->{dns_entry}->get_text() // '',
    );
    if ($method eq 'static') {
        for my $key (qw(cidr gateway dns)) {
            $static{$key} =~ s/^\s+|\s+$//g;
        }
        push @args, '--cidr', $static{cidr} if length($static{cidr});
        push @args, '--gateway', $static{gateway} if length($static{gateway});
        push @args, '--dns', $static{dns} if length($static{dns});
    }

    $ui->{connect_button}->set_sensitive(0);
    set_status("Connecting to $ssid on $iface...", 'yellow');
    Proxmox::UI::process_events();

    my $input = !$open ? "$psk\n" : undef;
    my $ok = eval { run_stage(\@args, $input, 0); 1 };
    $ui->{connect_button}->set_sensitive(1);

    if ($ok) {
        set_status("Connected to $ssid on $iface.", 'green');
        $ui->{connected} = 1;
        return;
    }

    my $msg = $@ // 'unknown error';
    $msg =~ s/\s* at \S+ line \d+\.\n?//g;
    set_status("Connection failed: $msg", 'red');
    Proxmox::UI::message("Wi-Fi connection failed:\n$msg\n\nYou can retry or choose Ethernet.");
}

sub on_ethernet {
    $ui->{ethernet} = 1;
    $ui->{connected} = 0;
    set_status('Ethernet selected. Continue to the standard network configuration.', 'white');
}

sub create_view {
    my ($gtk_state) = @_;
    $ui = { connected => 0, ethernet => 0, ssids => [], ssid_ids => [], securities => [] };

    my $vbox = Gtk3::Box->new('vertical', 8);
    $vbox->set_margin_start(20);
    $vbox->set_margin_end(20);
    $vbox->set_margin_top(10);
    $vbox->set_margin_bottom(10);

    my $intro = Gtk3::Label->new(
        'Configure Wi-Fi for host management, or choose Ethernet to continue with the standard installer.');
    $intro->set_line_wrap(1);
    $intro->set_xalign(0.0);
    $vbox->pack_start($intro, 0, 0, 0);

    my $grid = Gtk3::Grid->new();
    $grid->set_column_spacing(10);
    $grid->set_row_spacing(8);
    $vbox->pack_start($grid, 0, 0, 0);

    my $row = 0;
    my $iface_label = Gtk3::Label->new('Wireless interface');
    $iface_label->set_xalign(1.0);
    my $iface_combo = Gtk3::ComboBoxText->new();
    $grid->attach($iface_label, 0, $row, 1, 1);
    $grid->attach($iface_combo, 1, $row, 2, 1);
    $row++;

    my $scan_button = Gtk3::Button->new_with_label('Scan Networks');
    $grid->attach($scan_button, 1, $row, 1, 1);
    $row++;

    my $ssid_label = Gtk3::Label->new('Wireless network');
    $ssid_label->set_xalign(1.0);
    my $ssid_combo = Gtk3::ComboBoxText->new();
    $grid->attach($ssid_label, 0, $row, 1, 1);
    $grid->attach($ssid_combo, 1, $row, 2, 1);
    $row++;

    my $manual_label = Gtk3::Label->new('SSID override / hidden');
    $manual_label->set_xalign(1.0);
    my $ssid_entry = Gtk3::Entry->new();
    $ssid_entry->set_placeholder_text('Leave empty to use the selected scanned network');
    $grid->attach($manual_label, 0, $row, 1, 1);
    $grid->attach($ssid_entry, 1, $row, 2, 1);
    $row++;

    my $psk_label = Gtk3::Label->new('WPA2 passphrase');
    $psk_label->set_xalign(1.0);
    my $psk_entry = Gtk3::Entry->new();
    $psk_entry->set_visibility(0);
    $psk_entry->set_width_chars(32);
    $grid->attach($psk_label, 0, $row, 1, 1);
    $grid->attach($psk_entry, 1, $row, 2, 1);
    $row++;

    my $open_check = Gtk3::CheckButton->new_with_label('Open network (no password)');
    $grid->attach($open_check, 1, $row, 2, 1);
    $row++;

    my $method_label = Gtk3::Label->new('IP configuration');
    $method_label->set_xalign(1.0);
    my $method_combo = Gtk3::ComboBoxText->new();
    $method_combo->append('dhcp', 'DHCP');
    $method_combo->append('static', 'Static IPv4');
    $method_combo->set_active_id('dhcp');
    $grid->attach($method_label, 0, $row, 1, 1);
    $grid->attach($method_combo, 1, $row, 1, 1);
    $row++;

    my $static_box = Gtk3::Box->new('vertical', 6);
    $static_box->set_no_show_all(1);

    my $cidr_entry = Gtk3::Entry->new();
    $cidr_entry->set_placeholder_text('192.168.1.20/24');
    my $gateway_entry = Gtk3::Entry->new();
    $gateway_entry->set_placeholder_text('192.168.1.1');
    my $dns_entry = Gtk3::Entry->new();
    $dns_entry->set_placeholder_text('192.168.1.1 or comma-separated DNS servers');

    for my $spec (
        ['Address (CIDR)', $cidr_entry],
        ['Gateway', $gateway_entry],
        ['DNS servers', $dns_entry],
    ) {
        my ($label_text, $entry) = @$spec;
        my $hbox = Gtk3::Box->new('horizontal', 8);
        my $label = Gtk3::Label->new($label_text);
        $label->set_size_request(140, -1);
        $label->set_xalign(1.0);
        $hbox->pack_start($label, 0, 0, 0);
        $hbox->pack_start($entry, 1, 1, 0);
        $static_box->pack_start($hbox, 0, 0, 0);
    }
    $grid->attach($static_box, 1, $row, 2, 1);
    $row++;

    my $button_box = Gtk3::Box->new('horizontal', 8);
    $button_box->set_margin_top(8);
    my $connect_button = Gtk3::Button->new_with_label('Connect');
    my $ethernet_button = Gtk3::Button->new_with_label('Use Ethernet');
    $button_box->pack_start($connect_button, 0, 0, 0);
    $button_box->pack_start($ethernet_button, 0, 0, 0);
    $vbox->pack_start($button_box, 0, 0, 0);

    my $status = Gtk3::Label->new('Initializing...');
    $status->set_line_wrap(1);
    $status->set_xalign(0.0);
    $vbox->pack_start($status, 0, 0, 0);

    $ui->{iface_combo} = $iface_combo;
    $ui->{scan_button} = $scan_button;
    $ui->{ssid_combo} = $ssid_combo;
    $ui->{ssid_entry} = $ssid_entry;
    $ui->{psk_entry} = $psk_entry;
    $ui->{open_check} = $open_check;
    $ui->{method_combo} = $method_combo;
    $ui->{cidr_entry} = $cidr_entry;
    $ui->{gateway_entry} = $gateway_entry;
    $ui->{dns_entry} = $dns_entry;
    $ui->{connect_button} = $connect_button;
    $ui->{status} = $status;

    $scan_button->signal_connect(clicked => sub { on_scan(); });
    $connect_button->signal_connect(clicked => sub { on_connect(); });
    $ethernet_button->signal_connect(clicked => sub { on_ethernet(); });
    $method_combo->signal_connect(changed => sub {
        my $static = $method_combo->get_active_id() eq 'static';
        if ($static) { $static_box->show(); } else { $static_box->hide(); }
    });
    $open_check->signal_connect(toggled => sub {
        my $open = $open_check->get_active();
        $psk_entry->set_sensitive(!$open);
        $psk_label->set_sensitive(!$open);
    });
    $open_check->set_active(0);
    $psk_entry->set_sensitive(1);

    populate_interfaces($iface_combo);
    $vbox->show_all();
    $ssid_combo->set_sensitive(0);
    return $vbox;
}

sub validate {
    return 1 if $ui && ($ui->{connected} || $ui->{ethernet});
    Proxmox::UI::message('Configure Wi-Fi or choose Ethernet to continue.');
    return 0;
}

1;
