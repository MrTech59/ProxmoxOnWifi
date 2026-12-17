package Proxmox::Sys::Command;

# Test stub for Proxmox::Sys::Command::run_command. Executes array commands
# and mirrors the real helper's return/exception contract closely enough for
# the WiFi stage tests, while recording invoked argv for secret-leak checks.

use strict;
use warnings;

use Exporter 'import';
use IPC::Open3;
use IO::Select;
use Symbol qw(gensym);

our @EXPORT_OK = qw(run_command CMD_FINISHED);
use constant CMD_FINISHED => 1 << 1;

our @invocations;

sub reset {
    @invocations = ();
}

sub run_command {
    my ($cmd, $func, $input, $noout, $noprint) = @_;

    die "no arguments\n" if !$cmd;
    my @argv = ref($cmd) ? @$cmd : ($cmd);
    push @invocations, [@argv];

    my $err = gensym();
    my ($in, $out);
    my $pid = eval { open3($in, $out, $err, @argv) };
    if ($@) {
        die "command '@argv' failed to execute: $@";
    }
    if (defined $input) {
        print {$in} $input;
    }
    close $in;

    my ($ostream, $logout) = ('', '');
    my $select = IO::Select->new($out, $err);
    while ($select->count) {
        for my $handle ($select->can_read(5)) {
            my $buf = '';
            my $count = sysread($handle, $buf, 4096);
            if (!defined $count) {
                die "command '@argv' failed: $!\n";
            }
            if (!$count) {
                $select->remove($handle);
                next;
            }
            if ($handle == $out) {
                $ostream .= $buf if !($noout || $func);
                if ($func) {
                    $logout .= $buf;
                    while ($logout =~ s/^([^\r\n]*)\r?\n//) {
                        my $ret = $func->($1);
                        return $ostream if defined($ret) && $ret == CMD_FINISHED;
                    }
                }
            } elsif ($handle == $err) {
                $ostream .= $buf if !($noout || $func);
            }
        }
    }
    waitpid($pid, 0);
    my $ec = $?;

    # Match real run_command(): with $noout it returns the raw wait status
    # without croaking on non-zero exit codes.
    return ($ec // -1) if $noout;

    if (!defined($ec)) {
        die "command '@argv' failed to exit properly\n";
    } elsif ($ec == -1) {
        die "command '@argv' failed to execute\n";
    } elsif (my $sig = ($ec & 127)) {
        die "command '@argv' failed - got signal $sig\n";
    } elsif (my $exitcode = ($ec >> 8)) {
        die "command '@argv' failed with exit code $exitcode\n";
    }

    return $ostream;
}

1;
