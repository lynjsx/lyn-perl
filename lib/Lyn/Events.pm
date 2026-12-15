package Lyn::Events;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

our %LISTENERS;

sub on ($class, $event, $cb) {
    push @{ $LISTENERS{$event} }, { cb => $cb, once => 0 };
    return 1;
}

sub once ($class, $event, $cb) {
    push @{ $LISTENERS{$event} }, { cb => $cb, once => 1 };
    return 1;
}

sub emit ($class, $event, $payload = {}) {
    my $list = $LISTENERS{$event} // [];
    my @copy = @$list;
    $LISTENERS{$event} = [ grep { !$_->{once} } @$list ];
    my @results;
    for my $entry (@copy) {
        push @results, $entry->{cb}->($payload);
    }
    return \@results;
}

sub clear ($class) { %LISTENERS = (); return 1; }
sub reset ($class) { $class->clear }

1;
