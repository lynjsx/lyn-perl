package Lyn::Schedule;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

our @TASKS;

sub tasks ($class) { \@TASKS }

sub cron ($class, $name, $expr, $cb) {
    push @TASKS, { name => "$name", expression => "$expr", code => $cb };
    return 1;
}

sub every_minute ($class, $name, $cb)       { $class->cron($name, '* * * * *', $cb) }
sub every_five_minutes ($class, $name, $cb) { $class->cron($name, '*/5 * * * *', $cb) }
sub hourly ($class, $name, $cb, %opts)      { $class->cron($name, int($opts{minute} // 0) . ' * * * *', $cb) }

sub daily_at ($class, $name, $hhmm, $cb) {
    my ($h, $m) = split /:/, ($hhmm // '00:00'), 2;
    return $class->cron($name, int($m // 0) . ' ' . int($h // 0) . ' * * *', $cb);
}

sub weekly ($class, $name, $cb, %opts) {
    my ($h, $m) = split /:/, ($opts{hhmm} // '00:00'), 2;
    my $day = int($opts{day} // 0);
    return $class->cron($name, int($m // 0) . ' ' . int($h // 0) . " * * $day", $cb);
}

sub matches ($class, $expr, $epoch = time()) {
    my @fields = split /\s+/, ($expr =~ s/^\s+|\s+$//gr);
    return 0 unless @fields == 5;
    my (undef, $min, $hour, $mday, $mon, undef, $wday) = localtime($epoch);
    my @vals = ($min, $hour, $mday, $mon + 1, $wday);
    for (my $i = 0; $i < 5; $i++) {
        return 0 unless _field_matches($fields[$i], $vals[$i]);
    }
    return 1;
}

sub due_tasks ($class, $epoch = time()) {
    return [ grep { $class->matches($_->{expression}, $epoch) } @TASKS ];
}

sub run_due ($class, $epoch = time()) {
    my @ran;
    for my $t (@{ $class->due_tasks($epoch) }) {
        $t->{code}->($epoch);
        push @ran, $t->{name};
    }
    return \@ran;
}

sub reset ($class) { @TASKS = (); return 1; }

sub _field_matches ($expr, $val) {
    for my $part (split /,/, $expr) {
        return 1 if $part eq '*';
        if ($part =~ /\A\*\/(\d+)\z/) {
            return 1 if $1 > 0 && ($val % $1) == 0;
        } elsif ($part =~ /\A(\d+)-(\d+)\z/) {
            return 1 if $val >= $1 && $val <= $2;
        } elsif ($part =~ /\A\d+\z/) {
            return 1 if int($part) == $val;
        }
    }
    return 0;
}

1;
