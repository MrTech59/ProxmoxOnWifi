#!/usr/bin/perl
# Inspect and rewrite /etc/network/interfaces for Wi-Fi persistence.
#
# The stock Proxmox installer (bridged_network=true) emits a vmbr0 stanza
# bridging the management NIC. A Wi-Fi station interface must not be a bridge
# port, so for a Wi-Fi management install (role=mngmt) this helper removes the
# invalid vmbr0-over-Wi-Fi stanza and the stock manual Wi-Fi stanza; the
# actual Wi-Fi stanza is then written to interfaces.d/zz-proxmox-wifi
# (mode 0600). For an auxiliary Wi-Fi uplink (role=uplink) only the dead
# Wi-Fi 'inet manual' stub is removed; Ethernet/bridge stanzas are preserved
# byte-for-byte.
#
# Usage:
#   pwe-hostnet-interfaces.pl detect  <interfaces-file> <name> [name...]
#       prints: mngmt | uplink | none
#   pwe-hostnet-interfaces.pl rewrite <interfaces-file> <role> <name> [name...]
#       prints the rewritten file to stdout
#
# <name> arguments are the kernel wireless interface name and the canonical
# (or stock-pinned) name. Unsupported layouts (Wi-Fi in a bridge alongside
# other ports, Wi-Fi as a bond member, VLAN on top of Wi-Fi) fail closed with
# a clear error and a non-zero exit status.

use strict;
use warnings;

my $mode = shift @ARGV;
my $file = shift @ARGV;
my @names = grep { length } @ARGV;

die "usage: $0 detect|rewrite <interfaces-file> [role] <wifi-name>...\n"
    if !defined($mode) || !defined($file) || !@names || ($mode ne 'detect' && $mode ne 'rewrite');
my $requested_role;
if ($mode eq 'rewrite') {
    $requested_role = shift @names;
    die "rewrite requires role 'mngmt' or 'uplink'\n"
        if !defined($requested_role) || ($requested_role ne 'mngmt' && $requested_role ne 'uplink') || !@names;
}

my %wifi = map { $_ => 1 } @names;

open my $fh, '<', $file or die "cannot read $file: $!\n";
my @lines = <$fh>;
close $fh;

sub trim {
    my ($s) = @_;
    $s =~ s/^[ \t]+//;
    $s =~ s/[ \t\r\n]+$//;
    return $s;
}

# Parse top-level iface stanzas with their indented option lines.
my @stanzas;
for (my $i = 0; $i < @lines; $i++) {
    next unless $lines[$i] =~ /^iface[ \t]+(\S+)[ \t]+(\S+)[ \t]+(\S+)/;
    my ($dev, $family, $method) = ($1, $2, $3);
    my $j = $i + 1;
    my @opts;
    while ($j < @lines && $lines[$j] =~ /^[ \t]+\S/) {
        push @opts, trim($lines[$j]);
        $j++;
    }
    my $auto_idx;
    if ($i > 0 && $lines[$i - 1] =~ /^auto[ \t]+(.*)$/) {
        my @toks = split /\s+/, trim($1);
        $auto_idx = $i - 1 if grep { $_ eq $dev } @toks;
    }
    push @stanzas,
        {
            start => $i,
            end => $j,
            dev => $dev,
            family => $family,
            method => $method,
            opts => \@opts,
            auto_idx => $auto_idx,
        };
    $i = $j - 1;
}

# Validate layout: Wi-Fi must not be part of a bond, VLAN or mixed bridge.
for my $st (@stanzas) {
    for my $o (@{$st->{opts}}) {
        if ($o =~ /^vlan-raw-device[ \t]+(\S+)/ && $wifi{$1}) {
            die "unsupported: Wi-Fi interface '$1' is the raw device for VLAN interface '$st->{dev}'; "
                . "remove the VLAN configuration before applying Wi-Fi persistence\n";
        }
        if ($o =~ /^bond-slaves[ \t]+(.+)$/) {
            my @slaves = split /\s+/, trim($1);
            if (grep { $wifi{$_} } @slaves) {
                die "unsupported: Wi-Fi interface is a member of bond '$st->{dev}'; "
                    . "802.11 station interfaces cannot be bonded here\n";
            }
        }
    }
}

my %bridge_remove;
my $detected;
my $has_wifi_stanza = 0;
for my $st (@stanzas) {
    if ($wifi{$st->{dev}}) {
        $has_wifi_stanza = 1;
        if ($st->{method} eq 'static' || $st->{method} eq 'dhcp') {
            $detected = 'mngmt';
        } elsif ($st->{method} eq 'manual' && !defined($detected)) {
            $detected = 'uplink';
        }
    }
    my (@ports, @wf, @other);
    for my $o (@{$st->{opts}}) {
        @ports = split /\s+/, trim($1) if $o =~ /^bridge-ports[ \t]+(.+)$/;
    }
    next unless @ports;
    @wf = grep { $wifi{$_} } @ports;
    @other = grep { !$wifi{$_} } @ports;
    next unless @wf;
    if (@other) {
        die "unsupported: bridge '$st->{dev}' includes Wi-Fi alongside other ports ("
            . join(' ', @other)
            . "); remove the Wi-Fi port from the bridge before applying Wi-Fi persistence\n";
    }
    $detected = 'mngmt';
    $bridge_remove{$st->{dev}} = 1;
}
$detected //= 'none';

if ($mode eq 'detect') {
    print "$detected\n";
    exit 0;
}

my $role = $requested_role;
if ($role eq 'uplink' && %bridge_remove) {
    die "unsupported: a bridge stanza still contains the Wi-Fi interface; "
        . "cannot apply an auxiliary-uplink configuration\n";
}

my %remove;
for my $st (@stanzas) {
    my $remove_stanza = 0;
    if ($wifi{$st->{dev}}) {
        # The Wi-Fi stanza lives in interfaces.d/zz-proxmox-wifi (mode 0600);
        # remove the stock stub or an older main-file copy in both roles.
        $remove_stanza = 1;
    } elsif ($role eq 'mngmt' && $bridge_remove{$st->{dev}}) {
        # Stock PVE vmbr0 bridging the Wi-Fi management NIC: invalid for a
        # station interface; management addressing moves to the Wi-Fi stanza.
        $remove_stanza = 1;
    }
    next unless $remove_stanza;
    for my $k ($st->{start} .. $st->{end} - 1) {
        $remove{$k} = 1;
    }
    if (defined $st->{auto_idx}) {
        my $l = $lines[$st->{auto_idx}];
        if ($l =~ /^auto[ \t]+(.*?)(\r?\n)?$/) {
            my @toks = grep { length && $_ ne $st->{dev} } split /\s+/, $1;
            if (@toks) {
                $lines[$st->{auto_idx}] = "auto " . join(' ', @toks) . "\n";
            } else {
                $remove{$st->{auto_idx}} = 1;
            }
        }
    }
}

my @out;
my $prev_blank = 0;
for (my $i = 0; $i < @lines; $i++) {
    next if $remove{$i};
    my $l = $lines[$i];
    if ($l =~ /^\s*$/) {
        next if $prev_blank;
        $prev_blank = 1;
        push @out, "\n";
        next;
    }
    $prev_blank = 0;
    push @out, $l;
}

my $has_source = grep { /^source[ \t]+\/etc\/network\/interfaces\.d\/\*/ } @out;
if (!$has_source) {
    pop @out while @out && $out[-1] =~ /^\s*$/;
    push @out, "\n" if @out;
    push @out, "source /etc/network/interfaces.d/*\n";
}
pop @out while @out && $out[-1] =~ /^\s*$/;
push @out, "\n" if @out && $out[-1] !~ /\n$/;

print @out;
