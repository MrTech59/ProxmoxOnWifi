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

sub get_ifaces {
    my $output = eval { run_stage(['detect', '--format', 'tsv'], undef, 1) };
    if (my $err = $@) {
        set_status("Wireless detection failed: $err", 'red');
        return ();
    }
    my @ifaces;
    for my $line (split /\n/, $output) {
        my ($name, $driver, $mac, $state) = split /\t/, $line, 4;
        next if !defined($name) || $name eq '';
        push @ifaces, { name => $name, driver => $driver, mac => $mac, state => $state };
    }
    return @ifaces;
}

sub current_iface {
    my $combo = $ui->{iface_combo};
    return undef unless $combo;
    my $id = $combo->get_active_id() // '';
    return undef if $id eq '' || $id eq 'none';
    return $id;
}

sub selected_ssid {
    my $active = $ui->{ssid_combo}->get_active();
    return undef if $active < 0;
    my $idx = $ui->{ssid_ids}->[$active];
    return undef if !defined($idx);
    return $ui->{ssids}->[$idx];
}

sub selected_security {
    my $active = $ui->{ssid_combo}->get_active();
    return undef if $active < 0;
    my $idx = $ui->{ssid_ids}->[$active];
    return undef if !defined($idx);
    return $ui->{securities}->[$idx];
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
    my $lbl = Gtk3::Label->new("Leave all fields empty to use DHCP.\nExamples: 192.168.1.20/24, 192.168.1.1");
    $lbl->set_xalign(0.0);
    $lbl->set_line_wrap(1);
    $vbox->pack_start($lbl, 0, 0, 0);

    my %entries;
    for my $spec (
        ['Address (CIDR)', 'cidr', '192.168.1.20/24'],
        ['Gateway', 'gateway', '192.168.1.1'],
        ['DNS servers', 'dns', '192.168.1.1 or comma-separated'],
    ) {
        my ($text, $key, $ph) = @$spec;
        my $row = Gtk3::Box->new('horizontal', 8);
        my $l = Gtk3::Label->new($text);
        $l->set_size_request(120, -1);
        $l->set_xalign(1.0);
        my $e = Gtk3::Entry->new();
        $e->set_text($h->{$key} // '');
        $e->set_placeholder_text($ph);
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
    }
    $dialog->destroy();
}

sub do_connect {
    my ($iface, $ssid, $security, $psk) = @_;

    my $static = $ui->{static};
    my $has_static = $static && grep { length($_) } values %$static;
    my @args = ('connect', '--iface', $iface, '--ssid', $ssid, '--timeout', '30');
    if ($has_static) {
        push @args, '--method', 'static';
        push @args, '--cidr', $static->{cidr} if length($static->{cidr} // '');
        push @args, '--gateway', $static->{gateway} if length($static->{gateway} // '');
        push @args, '--dns', $static->{dns} if length($static->{dns} // '');
    } else {
        push @args, '--method', 'dhcp';
    }

    my $open = !defined($security) || $security =~ /^(open|none|unknown)$/i;
    if (!$open) {
        push @args, '--psk-stdin';
        if (!defined($psk) || length($psk) == 0) {
            set_status("Need a password for $ssid.", 'orange');
            return 0;
        }
    } else {
        push @args, '--open';
    }

    set_status("Connecting to $ssid on $iface...", 'yellow');
    Proxmox::UI::process_events();

    my $input = !$open ? "$psk\n" : undef;
    my $ok = eval { run_stage(\@args, $input, 0); 1 };

    if ($ok) {
        set_status("Connected to $ssid on $iface.", 'green');
        $ui->{connected} = 1;
        return 1;
    }

    my $msg = $@ // 'unknown error';
    $msg =~ s/\s* at \S+ line \d+\.\n?//g;
    set_status("Connection failed: $msg", 'red');
    Proxmox::UI::message("Wi-Fi connection failed:\n$msg\n\nSelect the network again to retry, or choose Ethernet.");
    return 0;
}

sub connect_selected {
    my $iface = current_iface();
    my $ssid = selected_ssid();
    if (!defined($iface) || !defined($ssid) || $ssid eq '') {
        set_status('Select a network first.', 'orange');
        return;
    }

    my $security = selected_security();
    my $open = !defined($security) || $security =~ /^(open|none|unknown)$/i;
    my $psk;
    if (!$open) {
        $psk = entry_dialog(
            'Wi-Fi Password',
            "Enter the WPA2 password for '$ssid':",
            1,
        );
        return if !defined($psk);
    }
    do_connect($iface, $ssid, $security, $psk);
}

sub connect_hidden {
    my $iface = current_iface();
    if (!defined($iface)) {
        set_status('No wireless interface detected.', 'red');
        return;
    }
    my $ssid = entry_dialog('Hidden Network', 'Enter the hidden network SSID:', 0);
    return if !defined($ssid) || $ssid eq '';
    my $psk = entry_dialog('Wi-Fi Password', "Enter the WPA2 password for '$ssid':", 1);
    return if !defined($psk);
    do_connect($iface, $ssid, 'WPA2', $psk);
}

sub on_scan {
    my $iface = current_iface();
    if (!defined($iface)) {
        Proxmox::UI::message('No wireless interface detected. Choose Ethernet to continue.');
        return;
    }

    $ui->{ssid_combo}->set_sensitive(0);
    $ui->{scan_button}->set_sensitive(0);
    set_status("Scanning $iface for wireless networks...", 'yellow');
    Proxmox::UI::process_events();

    my $output = eval {
        run_stage(['scan', '--iface', $iface, '--format', 'tsv'], undef, 1)
    };
    $ui->{scan_button}->set_sensitive(1);
    $ui->{ssid_combo}->set_sensitive(1);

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
        my $display = $ssid eq '' ? '<hidden>' : $ssid;
        $ui->{ssids}->[$idx] = $ssid;
        $ui->{securities}->[$idx] = $security // 'Unknown';
        my $label = $display;
        $label .= "  —  $security" if defined($security) && $security ne '';
        $label .= "  (signal $signal" if defined($signal) && $signal ne '';
        $label .= ", $freq MHz" if defined($freq) && $freq ne '';
        $label .= ')' if defined($signal) && $signal ne '';
        $ui->{ssid_ids}->[$idx] = $idx;
        $ui->{ssid_combo}->append(sprintf('%d', $idx), $label);
        $idx++;
    }

    if ($idx == 0) {
        set_status("No networks found on $iface. Check the radio or rescan.", 'orange');
    } else {
        set_status("Found $idx network(s). Select one to connect.", 'green');
    }
}

sub on_ethernet {
    $ui->{ethernet} = 1;
    $ui->{connected} = 0;
    set_status('Ethernet selected. Continue to the standard network configuration.', 'white');
}

sub create_view {
    my ($gtk_state) = @_;
    $ui = {
        connected => 0, ethernet => 0,
        ssids => [], ssid_ids => [], securities => [],
        static => { cidr => '', gateway => '', dns => '' },
    };
    $ui->{window} = $gtk_state->{window};

    my $vbox = Gtk3::Box->new('vertical', 10);
    $vbox->set_margin_start(24);
    $vbox->set_margin_end(24);
    $vbox->set_margin_top(14);
    $vbox->set_margin_bottom(14);

    my $intro = Gtk3::Label->new(
        'Select your Wi-Fi network and enter its password to connect. ' .
        'Or choose Ethernet to continue with the standard installer.');
    $intro->set_line_wrap(1);
    $intro->set_xalign(0.0);
    $vbox->pack_start($intro, 0, 0, 0);

    my $grid = Gtk3::Grid->new();
    $grid->set_column_spacing(10);
    $grid->set_row_spacing(8);
    $vbox->pack_start($grid, 0, 0, 0);

    my $row = 0;

    my @ifaces = get_ifaces();
    if (@ifaces == 1) {
        my $i = $ifaces[0];
        my $lbl = Gtk3::Label->new("Interface: $i->{name} ($i->{driver})");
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
        my $lbl = Gtk3::Label->new('No wireless interfaces detected.');
        $lbl->set_xalign(0.0);
        $grid->attach($lbl, 0, $row, 3, 1);
        $row++;
    }

    my $ssid_label = Gtk3::Label->new('Wi-Fi network');
    $ssid_label->set_xalign(1.0);
    my $ssid_combo = Gtk3::ComboBoxText->new();
    $ssid_combo->set_size_request(360, -1);
    $grid->attach($ssid_label, 0, $row, 1, 1);
    $grid->attach($ssid_combo, 1, $row, 2, 1);
    $row++;

    my $button_box = Gtk3::Box->new('horizontal', 8);
    $button_box->set_margin_top(6);
    my $scan_button = Gtk3::Button->new_with_label('Rescan');
    my $hidden_button = Gtk3::Button->new_with_label('Hidden Network…');
    my $static_button = Gtk3::Button->new_with_label('Static IP…');
    my $ethernet_button = Gtk3::Button->new_with_label('Use Ethernet');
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
    $ui->{status} = $status;

    # single-iface case: fake combo so current_iface() works
    unless ($ui->{iface_combo}) {
        if (@ifaces) {
            my $fake = Gtk3::ComboBoxText->new();
            $fake->append($ifaces[0]{name}, $ifaces[0]{name});
            $fake->set_active(0);
            $ui->{iface_combo} = $fake;
        }
    }

    $ssid_combo->signal_connect(changed => sub {
        # ignore programmatic changes during repopulation
        return if $ui->{scanning};
        return if $ssid_combo->get_active() < 0;
        my $ssid = selected_ssid();
        return if !defined($ssid) || $ssid eq '';
        connect_selected();
    });
    $scan_button->signal_connect(clicked => sub { on_scan(); });
    $hidden_button->signal_connect(clicked => sub { connect_hidden(); });
    $static_button->signal_connect(clicked => sub { static_ip_dialog(); });
    $ethernet_button->signal_connect(clicked => sub { on_ethernet(); });

    $ssid_combo->set_sensitive(0);
    $vbox->show_all();

    if (@ifaces) {
        $ui->{scanning} = 1;
        $ssid_combo->set_sensitive(0);
        on_scan();
        $ui->{scanning} = 0;
        $ssid_combo->set_sensitive(1);
    } else {
        set_status('No wireless interface found — use Ethernet to continue.', 'orange');
    }

    return $vbox;
}

sub validate {
    return 1 if $ui && ($ui->{connected} || $ui->{ethernet});
    Proxmox::UI::message('Connect to Wi-Fi or choose Ethernet to continue.');
    return 0;
}

1;
