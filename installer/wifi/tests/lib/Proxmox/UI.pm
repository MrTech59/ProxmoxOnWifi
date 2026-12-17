package Proxmox::UI;

# Test stub for Proxmox::UI used by the WiFi.pm component tests.

use strict;
use warnings;

our @messages;
our @prompts;
our @prompt_responses;

sub reset {
    @messages = ();
    @prompts = ();
    @prompt_responses = ();
}

sub message {
    my ($msg) = @_;
    push @messages, $msg;
    return;
}

sub prompt {
    my ($query) = @_;
    push @prompts, $query;
    return @prompt_responses ? shift @prompt_responses : 1;
}

sub process_events {
    return;
}

1;
