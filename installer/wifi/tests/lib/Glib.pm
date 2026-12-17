package Glib;

# Minimal Glib stub for the WiFi.pm component tests. Timeout callbacks run
# immediately, which preserves the synchronous create_view() test flow.

use strict;
use warnings;

package Glib::Timeout;

sub add {
    my ($class, $interval, $callback) = @_;
    $callback->() if defined $callback;
    return 1;
}

1;
