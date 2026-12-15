package Lyn::Runtime::ZIndex;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

my %LAYERS = (
    base     => 0,
    dropdown => 1000,
    sticky   => 1100,
    overlay  => 1200,
    modal    => 1300,
    popover  => 1400,
    toast    => 1500,
    tooltip  => 1600,
);

our %COUNTERS;

sub reset ($class) { %COUNTERS = (); }

sub layer ($class, $name = 'base', $offset = 0) {
    my $base = $LAYERS{ $name // 'base' } // 0;
    return $base + int($offset // 0);
}

sub next_for ($class, $name = 'modal') {
    my $key = $name // 'modal';
    my $cur = exists $COUNTERS{$key} ? $COUNTERS{$key} : $class->layer($key, 0);
    $COUNTERS{$key} = $cur + 1;
    return $COUNTERS{$key};
}

sub release ($class, $name = 'modal', $value = 0) {
    my $key  = $name // 'modal';
    my $base = $class->layer($key, 0);
    if (exists $COUNTERS{$key} && $COUNTERS{$key} == int($value)) {
        my $prev = $value - 1;
        $COUNTERS{$key} = $prev > $base ? $prev : $base;
    }
    return undef;
}

1;
