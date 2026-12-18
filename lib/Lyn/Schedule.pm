package Lyn::Schedule;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Time::Local ();

our @TASKS;

sub tasks ($class) { \@TASKS }

# %opts: without_overlapping => 1 (or the seconds the lock lasts, 24 hours by default): a run that starts while the
# last one goes on, in any process sharing Lyn::Cache's store, is skipped
sub cron ($class, $name, $expr, $cb, %opts) {
    push @TASKS, { name => "$name", expression => "$expr", code => $cb,
        without_overlapping => $opts{without_overlapping} };
    return 1;
}

sub every_minute ($class, $name, $cb, %o)       { $class->cron($name, '* * * * *', $cb, %o) }
sub every_five_minutes ($class, $name, $cb, %o) { $class->cron($name, '*/5 * * * *', $cb, %o) }
sub hourly ($class, $name, $cb, %opts) {
    my $min = delete($opts{minute}) // 0;
    return $class->cron($name, int($min) . ' * * * *', $cb, %opts);
}

sub daily_at ($class, $name, $hhmm, $cb, %opts) {
    my ($h, $m) = split /:/, ($hhmm // '00:00'), 2;
    return $class->cron($name, int($m // 0) . ' ' . int($h // 0) . ' * * *', $cb, %opts);
}

sub weekly ($class, $name, $cb, %opts) {
    my ($h, $m) = split /:/, (delete($opts{hhmm}) // '00:00'), 2;
    my $day = int(delete($opts{day}) // 0);
    return $class->cron($name, int($m // 0) . ' ' . int($h // 0) . " * * $day", $cb, %opts);
}

# True if the entry should run in the minute containing `$epoch`, read as wall-clock time in the local zone
# (the TZ environment variable; call POSIX::tzset() after changing it at run time).
#
# Daylight saving follows Vixie cron, and only affects fixed-time entries (minute and hour both not starting
# with `*`): when the clocks go back, the repeated hour doesn't run them a second time; when they go forward,
# entries whose time fell in the skipped hour run in the first minute after the change. Entries whose minute or
# hour starts with `*` (every few minutes, hourly) follow the real clock, so they run in both copies of a
# repeated hour and not at all in a skipped one.
sub matches ($class, $expr, $epoch = time()) {
    my @fields = split ' ', ($expr // '');
    return 0 unless @fields == 5;
    $epoch = int($epoch);
    my $fixed = $fields[0] !~ /\A\*/ && $fields[1] !~ /\A\*/;
    my (undef, $min, $hour, $mday, $mon, undef, $wday) = localtime($epoch);
    if (_wall_matches(\@fields, $min, $hour, $mday, $mon + 1, $wday)) {
        # The second pass through a repeated hour: a fixed-time entry already ran in the first one
        return ($fixed && _in_repeated_hour($epoch)) ? 0 : 1;
    }
    return ($fixed && _matches_skipped_time(\@fields, $epoch)) ? 1 : 0;
}

sub _wall_matches ($fields, @vals) {
    for my $i (0 .. 4) {
        return 0 unless _field_matches($fields->[$i], $vals[$i]);
    }
    return 1;
}

# The local zone's UTC offset at an instant, in seconds. Computed from localtime() itself, so it is right for
# any year the C library knows the zone's rules for; no transition list is consulted.
sub _offset_at ($t) {
    my @l = localtime($t);
    return Time::Local::timegm_modern(@l[0 .. 4], $l[5] + 1900) - $t;
}

# The offset change in the 3 hours up to `$ts` (the window Vixie cron uses), found by comparing offsets:
# [first instant with the new offset, change in seconds, offset before], or nothing.
sub _transition_before ($ts) {
    my $lo     = $ts - 10800;
    my $before = _offset_at($lo);
    my $after  = _offset_at($ts);
    return () if $before == $after;
    my $hi = $ts;
    while ($hi - $lo > 1) {
        my $mid = int(($lo + $hi) / 2);
        if (_offset_at($mid) == $before) { $lo = $mid } else { $hi = $mid }
    }
    return ([ $hi, $after - $before, $before ]);
}

# The clocks went back within the last 3 hours and `$ts` is in the stretch they repeat
sub _in_repeated_hour ($ts) {
    for my $tr (_transition_before($ts)) {
        my ($at, $delta) = @$tr;
        return 1 if $delta < 0 && $ts >= $at && $ts < $at - $delta;
    }
    return 0;
}

# In the first minute after the clocks went forward: the entry's time fell in the skipped wall-clock minutes
sub _matches_skipped_time ($fields, $ts) {
    for my $tr (_transition_before($ts)) {
        my ($at, $delta, $before) = @$tr;
        next if $delta <= 0 || $ts < $at || $ts >= $at + 60;
        # The skipped wall-clock minutes, read as the UTC fields of (instant + old offset)
        for (my $wall = $at + $before; $wall < $at + $before + $delta; $wall += 60) {
            my (undef, $min, $hour, $mday, $mon, undef, $wday) = gmtime($wall);
            return 1 if _wall_matches($fields, $min, $hour, $mday, $mon + 1, $wday);
        }
    }
    return 0;
}

sub due_tasks ($class, $epoch = time()) {
    return [ grep { $class->matches($_->{expression}, $epoch) } @TASKS ];
}

sub run_due ($class, $epoch = time()) {
    my @ran;
    for my $t (@{ $class->due_tasks($epoch) }) {
        if (my $ttl = $t->{without_overlapping}) {
            require Lyn::Cache;
            my $key = "schedule:running:$t->{name}";
            next unless Lyn::Cache->add($key, $$, ttl => $ttl > 1 ? int($ttl) : 86_400);
            my $ok = eval { $t->{code}->($epoch); 1 };
            my $err = $@;
            Lyn::Cache->forget($key);
            die $err unless $ok;
        } else {
            $t->{code}->($epoch);
        }
        push @ran, $t->{name};
    }
    return \@ran;
}

# The next minute (from `$from`) in which an entry runs, or undef within a year
sub next_run ($class, $expr, $from = time()) {
    my $t = (int($from / 60) + 1) * 60;
    for (1 .. 366 * 24 * 60) {
        return $t if $class->matches($expr, $t);
        $t += 60;
    }
    return undef;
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
