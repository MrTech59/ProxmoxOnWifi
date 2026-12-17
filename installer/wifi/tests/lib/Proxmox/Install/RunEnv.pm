package Proxmox::Install::RunEnv;

# Test stub for Proxmox::Install::RunEnv::get().

use strict;
use warnings;

my $env;

sub reset {
    my ($new_env) = @_;
    $env = $new_env;
    return;
}

sub default_env {
    return {
        network => {
            interfaces => {
                eth0 => {
                    index => 1,
                    name => 'eth0',
                    mac => '02:00:00:00:00:02',
                    driver => 'e1000e',
                    state => 'DOWN',
                },
                wlan0 => {
                    index => 2,
                    name => 'wlan0',
                    mac => '02:00:00:00:00:01',
                    driver => 'wl',
                    state => 'DOWN',
                    pinned_id => '1',
                },
            },
            routes => {},
            dns => { dns => [] },
        },
    };
}

sub get {
    my ($key) = @_;
    $env //= default_env();
    return defined($key) ? $env->{$key} : $env;
}

1;
