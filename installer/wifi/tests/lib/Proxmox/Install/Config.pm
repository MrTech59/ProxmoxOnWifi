package Proxmox::Install::Config;

# Test stub exposing only the Config accessors used by the Wi-Fi stage.

use strict;
use warnings;

my %cfg = (
    mngmt_nic => undef,
    cidr => undef,
    gateway => undef,
    dns => undef,
);

sub reset {
    my (%values) = @_;
    %cfg = (
        mngmt_nic => undef,
        cidr => undef,
        gateway => undef,
        dns => undef,
        %values,
    );
    return;
}

sub get_mngmt_nic { return $cfg{mngmt_nic}; }
sub set_mngmt_nic { $cfg{mngmt_nic} = $_[0]; }
sub get_cidr { return $cfg{cidr}; }
sub set_cidr { $cfg{cidr} = $_[0]; }
sub get_gateway { return $cfg{gateway}; }
sub set_gateway { $cfg{gateway} = $_[0]; }
sub get_dns { return $cfg{dns}; }
sub set_dns { $cfg{dns} = $_[0]; }

sub snapshot { return {%cfg}; }

1;
