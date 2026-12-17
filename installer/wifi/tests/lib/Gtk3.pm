package Gtk3;

# Minimal GTK3 widget stubs for exercising Proxmox::Install::WiFi without a
# display server. Only the methods used by WiFi.pm are implemented.

use strict;
use warnings;

package Gtk3::Test;

our @dialog_plans;
our @dialog_entries;

sub reset {
    @dialog_plans = ();
    @dialog_entries = ();
}

sub queue_dialog {
    my (%plan) = @_;
    push @dialog_plans, \%plan;
    return;
}

package Gtk3::WidgetBase;

use strict;
use warnings;

sub set_sensitive { my ($self, $value) = @_; $self->{sensitive} = $value ? 1 : 0; }
sub get_sensitive { my ($self) = @_; return $self->{sensitive} // 1; }
sub set_margin_start { my ($self, $value) = @_; $self->{margin_start} = $value; }
sub set_margin_end { my ($self, $value) = @_; $self->{margin_end} = $value; }
sub set_margin_top { my ($self, $value) = @_; $self->{margin_top} = $value; }
sub set_margin_bottom { my ($self, $value) = @_; $self->{margin_bottom} = $value; }
sub set_size_request { my ($self, $w, $h) = @_; $self->{size_request} = [$w, $h]; }
sub show_all { my ($self) = @_; $self->{shown} = 1; }
sub set_no_show_all { my ($self, $value) = @_; $self->{no_show_all} = $value; }
sub set_hexpand { my ($self, $value) = @_; $self->{hexpand} = $value; }
sub set_vexpand { my ($self, $value) = @_; $self->{vexpand} = $value; }
sub set_visible { my ($self, $value) = @_; $self->{visible} = $value; }
sub get_visible { my ($self) = @_; return $self->{visible} // 1; }
sub children { my ($self) = @_; return $self->{children} // []; }

package Gtk3::Window;

our @ISA = ('Gtk3::WidgetBase');

package Gtk3::Box;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class, $orientation, $spacing) = @_;
    return bless { _class => $class, orientation => $orientation, spacing => $spacing, children => [] }, $class;
}

sub pack_start {
    my ($self, $child, $expand, $fill, $padding) = @_;
    push @{ $self->{children} }, $child;
}

sub pack_end {
    my ($self, $child, $expand, $fill, $padding) = @_;
    push @{ $self->{children} }, $child;
}

package Gtk3::Grid;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class) = @_;
    return bless { _class => $class, children => [] }, $class;
}

sub set_column_spacing { my ($self, $value) = @_; $self->{column_spacing} = $value; }
sub set_row_spacing { my ($self, $value) = @_; $self->{row_spacing} = $value; }

sub attach {
    my ($self, $child, $left, $top, $width, $height) = @_;
    push @{ $self->{children} }, $child;
}

package Gtk3::Label;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class, $text) = @_;
    return bless { _class => $class, text => $text // '', markup => undef, children => [] }, $class;
}

sub set_xalign { my ($self, $value) = @_; $self->{xalign} = $value; }
sub set_justify { my ($self, $value) = @_; $self->{justify} = $value; }
sub set_line_wrap { my ($self, $value) = @_; $self->{line_wrap} = $value; }
sub set_markup { my ($self, $value) = @_; $self->{markup} = $value // ''; $self->{text} = $value // ''; }
sub get_text { my ($self) = @_; return $self->{text} // ''; }
sub get_markup { my ($self) = @_; return $self->{markup} // $self->{text} // ''; }

package Gtk3::ComboBoxText;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class) = @_;
    return bless {
        _class => $class,
        ids => [],
        labels => [],
        active => -1,
        signals => {},
        children => [],
    }, $class;
}

sub append {
    my ($self, $id, $text) = @_;
    push @{ $self->{ids} }, $id;
    push @{ $self->{labels} }, $text;
}

sub remove_all {
    my ($self) = @_;
    $self->{ids} = [];
    $self->{labels} = [];
    $self->{active} = -1;
}

sub set_active {
    my ($self, $index) = @_;
    my $valid = defined($index) && $index >= 0 && $index < scalar(@{ $self->{ids} });
    $self->{active} = $valid ? $index : -1;
    for my $cb (@{ $self->{signals}->{changed} // [] }) { $cb->($self); }
}

sub get_active {
    my ($self) = @_;
    return $self->{active} // -1;
}

sub get_active_id {
    my ($self) = @_;
    my $active = $self->{active} // -1;
    return undef if $active < 0;
    return $self->{ids}->[$active];
}

sub get_active_text {
    my ($self) = @_;
    my $active = $self->{active} // -1;
    return undef if $active < 0;
    return $self->{labels}->[$active];
}

sub signal_connect {
    my ($self, $event, $cb) = @_;
    push @{ $self->{signals}->{$event} }, $cb;
}

package Gtk3::Button;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class, $label) = @_;
    return bless { _class => $class, label => $label // '', signals => {}, children => [] }, $class;
}

sub new_with_label {
    my ($class, $label) = @_;
    return $class->new($label);
}

sub set_label { my ($self, $label) = @_; $self->{label} = $label; }
sub get_label { my ($self) = @_; return $self->{label}; }

sub signal_connect {
    my ($self, $event, $cb) = @_;
    push @{ $self->{signals}->{$event} }, $cb;
}

sub clicked {
    my ($self) = @_;
    for my $cb (@{ $self->{signals}->{clicked} // [] }) { $cb->($self); }
}

sub click { return clicked(@_); }

package Gtk3::Entry;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class) = @_;
    my $self = bless { _class => $class, text => '', children => [] }, $class;
    push @Gtk3::Test::dialog_entries, $self;
    return $self;
}

sub set_visibility { my ($self, $value) = @_; $self->{visibility} = $value; }
sub set_activates_default { my ($self, $value) = @_; $self->{activates_default} = $value; }
sub set_width_chars { my ($self, $value) = @_; $self->{width_chars} = $value; }
sub set_placeholder_text { my ($self, $value) = @_; $self->{placeholder} = $value; }
sub set_text { my ($self, $value) = @_; $self->{text} = $value // ''; }
sub get_text { my ($self) = @_; return $self->{text} // ''; }

package Gtk3::Dialog;

our @ISA = ('Gtk3::WidgetBase');

sub new {
    my ($class, @args) = @_;
    my $content = Gtk3::Box->new('vertical', 0);
    return bless {
        _class => $class,
        args => \@args,
        content => $content,
        title => $args[0],
        children => [],
    }, $class;
}

sub set_default_size { my ($self, $w, $h) = @_; $self->{default_size} = [$w, $h]; }
sub get_content_area { my ($self) = @_; return $self->{content}; }
sub set_default_response { my ($self, $response) = @_; $self->{default_response} = $response; }

sub run {
    my ($self) = @_;
    my $plan = shift @Gtk3::Test::dialog_plans;
    return 'cancel' if !defined $plan;
    my $response = $plan->{response} // 'cancel';
    if ($response eq 'ok' && defined($plan->{values})) {
        my @entries = @Gtk3::Test::dialog_entries;
        for my $i (0 .. $#{ $plan->{values} }) {
            $entries[$i]->set_text($plan->{values}->[$i]) if defined($entries[$i]);
        }
    }
    @Gtk3::Test::dialog_entries = ();
    return $response;
}

sub destroy { my ($self) = @_; $self->{destroyed} = 1; }

1;
