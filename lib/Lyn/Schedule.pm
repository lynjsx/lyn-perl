package Lyn::Schedule;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Time::HiRes ();
use Time::Local ();
use Lyn::Text;

our @TASKS;

sub tasks ($class) { \@TASKS }

# %opts: without_overlapping => 1 (or the seconds the lock lasts, 24 hours by default): a run that starts while the
# last one goes on, in any process sharing Lyn::Cache's store, is skipped
#
# An expression or a time that can't be read doesn't stop the app, which registers its tasks when it starts: that task
# never runs, and says why in `lynp schedule:list`, `lynp schedule:run`, the log and Lyn Studio. The others run.
sub cron ($class, $name, $expr, $cb, %opts) {
    my $task = { name => "$name", expression => $expr // '', code => $cb, without_overlapping => $opts{without_overlapping}, problem => $opts{problem} };
    my $why  = $class->problem_of($task);
    _say("$name will not run: $why") if defined $why;
    push @TASKS, $task;
    return 1;
}

# Why it can't be told when a task runs, or undef
sub problem_of ($class, $task) { return $task->{problem} // $class->problem($task->{expression}) }

sub every_minute ($class, $name, $cb, %o)       { $class->cron($name, '* * * * *', $cb, %o) }
sub every_five_minutes ($class, $name, $cb, %o) { $class->cron($name, '*/5 * * * *', $cb, %o) }
sub hourly ($class, $name, $cb, %opts) {
    my $min = delete($opts{minute}) // 0;
    return $class->cron($name, "$min * * * *", $cb, %opts);
}

sub daily_at ($class, $name, $hhmm, $cb, %opts) { return $class->_at($name, $hhmm, '* * *', $cb, %opts) }

sub weekly ($class, $name, $cb, %opts) {
    my ($hhmm, $day) = (delete $opts{hhmm}, delete($opts{day}) // 0);
    return $class->_at($name, $hhmm, "* * $day", $cb, %opts);
}

# (a time is 9:30, 09:30 or 9)
sub _at ($class, $name, $hhmm, $days, $cb, %opts) {
    $hhmm //= '00:00';
    my ($h, $m) = $hhmm =~ /\A\s*([0-9]{1,2})(?::([0-9]{1,2}))?\s*\z/;
    return $class->cron($name, ($m // 0) + 0 . ' ' . ($h + 0) . " $days", $cb, %opts) if defined $h && $h < 24 && ($m // 0) < 60;
    return $class->cron($name, "$hhmm $days", $cb, %opts, problem => "\"$hhmm\" isn't a time of the day (00:00 to 23:59)");
}

# True if the entry should run in the minute containing `$epoch`, read as wall-clock time in the local zone
# (the TZ environment variable; call POSIX::tzset() after changing it at run time).
#
# As in Vixie cron, a day matches with either of the two day fields when both are restricted (neither starts with `*`):
# `0 0 1 * 1` runs on the 1st and on every Monday.
#
# Daylight saving follows it too, and only affects fixed-time entries (minute and hour both not starting
# with `*`): when the clocks go back, the repeated hour doesn't run them a second time; when they go forward,
# entries whose time fell in the skipped hour run in the first minute after the change. Entries whose minute or
# hour starts with `*` (every few minutes, hourly) follow the real clock, so they run in both copies of a
# repeated hour and not at all in a skipped one.
sub matches ($class, $expr, $epoch = time()) {
    return 0 if defined $class->problem($expr);    # (of an expression with a part that can't be read, nothing runs)
    my @fields = split ' ', $expr;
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
    return 0 if grep { !_field_matches($fields->[$_], $vals[$_], $_) } 0, 1, 3;
    return _day_matches($fields, @vals[ 2, 4 ]);
}

sub _day_matches ($fields, $mday, $wday) {
    my @match = (_field_matches($fields->[2], $mday, 2), _field_matches($fields->[4], $wday, 4));
    my $star  = grep { /\A\*/ } @$fields[ 2, 4 ];
    return ($star ? $match[0] && $match[1] : $match[0] || $match[1]) ? 1 : 0;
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
    return [ grep { !defined $_->{problem} && $class->matches($_->{expression}, $epoch) } @TASKS ];
}

# Runs every due task and returns the names of those that ran. One that fails is reported on STDERR, and the others still
# run (`failed => \my @names` gets the names of those, and of the tasks whose time can't be read: cron() said why).
sub run_due ($class, $epoch = time(), %opts) {
    my @ran;
    push @{ $opts{failed} }, map { $_->{name} } grep { defined $class->problem_of($_) } @TASKS if $opts{failed};
    for my $task (@{ $class->due_tasks($epoch) }) {
        my $status = $class->run_now($task, $epoch)->{status};
        push @ran, $task->{name} if $status eq 'ran';
        push @{ $opts{failed} }, $task->{name} if $status eq 'failed' && $opts{failed};
    }
    return \@ran;
}

# Runs one task, due or not, with its lock against overlapping. Returns { status => 'ran', 'failed' or 'skipped' (the last
# run still goes on), durationMs, error }. In development, Studio's Schedules page is told of it.
sub run_now ($class, $task, $epoch = time()) {
    my $result = sub ($status, $ms, $error) { return { status => $status, durationMs => $ms, error => $error } };
    my $locked = eval { $class->_take_lock($task) };
    if (!defined $locked) {    # (the cache is down: whether it still runs isn't known, and the other tasks go on)
        my $why = 'No lock against overlapping: ' . ($@ || 'the cache gave none');
        _say("$task->{name} did not run. $why");
        return $result->('failed', undef, $why);
    }
    return $result->('skipped', undef, undef) unless $locked;
    my ($store, $keys, $run) = $INC{'Lyn/Dev/ActivityStore.pm'} ? Lyn::Dev::ActivityStore->keeping : undef;
    if ($store) {
        $keys = $store->task_keys(\@TASKS);
        my ($at) = grep { $TASKS[$_] == $task } 0 .. $#TASKS;
        $run = $store->run_started($keys->[$at]) if defined $at;
    }
    my $began = Time::HiRes::time();
    my %open  = _open_transactions();
    my $ran   = eval { $task->{code}->($epoch); 1 };
    my $err   = $@;
    my $ms    = 0 + sprintf('%.2f', (Time::HiRes::time() - $began) * 1000);
    _roll_back(%open);
    if (!$ran) {
        $err = 'The task failed' unless ref($err) || $err =~ /\S/;
        _say("$task->{name} failed: $err");
    }
    # (the lock first: who sees that it ended may start it again)
    $class->give_back_lock($task, $$);
    $store->run_ended($run, $ran ? 'ran' : 'failed', $ms, $ran ? undef : $err, $keys) if $store;
    return $result->($ran ? 'ran' : 'failed', $ms, $ran ? undef : $err);
}

sub _say ($text) {
    require Lyn::Errors;
    require Lyn::Dev::Mask;
    warn Lyn::Text->bytes('schedule: ' . Lyn::Errors::log_line(Lyn::Dev::Mask->secrets(Lyn::Text->chars($text)))) . "\n";
    return;
}

sub _lock_name ($task) { return 'schedule:running:' . Lyn::Text->bytes($task->{name}) }

# 1 when the task may run, 0 when another run of it still goes on
sub _take_lock ($class, $task) {
    my $ttl = $task->{without_overlapping} or return 1;
    require Lyn::Cache;
    return Lyn::Cache->add(_lock_name($task), _holder($$), ttl => $ttl > 1 ? int($ttl) : 86_400) ? 1 : 0;
}

# What a lock says of who has it (several computers may share the cache)
sub _holder ($pid) { require Sys::Hostname; return Lyn::Text->chars(eval { Sys::Hostname::hostname() } // '') . ":$pid" }

# Gives back the lock that the process $pid of this computer has of a task. Not another's: a run can take longer than its
# lock lasts, and then the next one has it.
sub give_back_lock ($class, $task, $pid) {
    return unless $task->{without_overlapping};
    require Lyn::Cache;
    eval {
        Lyn::Cache->forget(_lock_name($task)) if (Lyn::Cache->get(_lock_name($task)) // '') eq _holder($pid);
        1;
    } or _say("$task->{name}: the lock against overlapping stays until it expires: $@");
    return;
}

# The connections with an open transaction. One that a task began and left open is rolled back, or the next task would
# write into it.
sub _open_transactions () {
    return map { $_ => 1 } grep { $Lyn::Db::CONNECTIONS{$_}{native} && $Lyn::Db::CONNECTIONS{$_}->in_transaction } keys %Lyn::Db::CONNECTIONS;
}

sub _roll_back (%before) {
    my %open = _open_transactions();
    for my $name (grep { !$before{$_} } keys %open) {
        eval { $Lyn::Db::CONNECTIONS{$name}{native}->rollback; 1 } or _say("a transaction that a task left open: $@");
    }
    return;
}

# The next minute (after `$from`) in which an entry runs, or undef within four years (29 February). It asks matches(),
# so it is what the scheduler does. What can't match is skipped by the day or the hour, counted in instants and never
# past a change of the clocks: the hours and days after one begin at other instants.
sub next_run ($class, $expr, $from = time()) {
    return undef if defined $class->problem($expr);
    my @fields = split ' ', $expr;
    my $t   = (int($from / 60) + 1) * 60;
    my $end = $t + 4 * 366 * 86_400;
    while ($t <= $end) {
        return $t if $class->matches($expr, $t);
        my (undef, $min, $hour, $mday, $mon, undef, $wday) = localtime($t);
        my $minutes = !_field_matches($fields[3], $mon + 1, 3) || !_day_matches(\@fields, $mday, $wday) ? 1440 - 60 * $hour - $min
            : !_field_matches($fields[1], $hour, 1) ? 60 - $min
            :                                         1;
        my ($next, $offset) = ($t + 60 * $minutes, _offset_at($t));
        if (_offset_at($next) != $offset) {
            my $lo = $t;
            while ($next - $lo > 1) {
                my $mid = int(($lo + $next) / 2);
                if (_offset_at($mid) == $offset) { $lo = $mid } else { $next = $mid }
            }
        }
        $t = $next;
    }
    return undef;
}

sub reset ($class) { @TASKS = (); return 1; }

# What each field can be: minute, hour, day, month, weekday (7 is Sunday too)
my @RANGES = ([ 0, 59 ], [ 0, 23 ], [ 1, 31 ], [ 1, 12 ], [ 0, 7 ]);

# Why the scheduler can't read an expression, or undef. (What it can't read matches no minute.)
sub problem ($class, $expr) {
    my $shown  = 'Invalid cron expression "' . ($expr // '') . '": ';
    my @fields = split ' ', $expr // '';
    return $shown . 'it has ' . @fields . ' fields, not 5' unless @fields == 5;
    for my $i (0 .. 4) {
        my ($bad) = grep { !_values_of($_, $i) } split /,/, $fields[$i], -1;
        return qq{$shown"$bad" isn't *, a number, a range (1-5) or a step (*/5) that this field can have} if defined $bad;
    }
    return undef;
}

sub _field_matches ($expr, $val, $i) {
    for my $part (split /,/, $expr, -1) {
        my ($first, $last, $step) = @{ _values_of($part, $i) // next };
        for my $v ($val, $i == 4 && $val == 0 ? 7 : ()) {
            # (steps of * count from 0: */5 in the day field is the 5th, the 10th...)
            return 1 if $v >= $first && $v <= $last && ($v - ($part =~ /\A\*/ ? 0 : $first)) % $step == 0;
        }
    }
    return 0;
}

# The values that a part of a field stands for, as [first, last, step], or undef when it can't be read: *, */5, 7, 1-5, 1-30/5
sub _values_of ($part, $i) {
    my ($least, $most) = @{ $RANGES[$i] };
    my ($first, $last, $step) = $part =~ m{\A(?:\*|([0-9]{1,9})(?:-([0-9]{1,9}))?)(?:/([0-9]{1,9}))?\z} or return undef;
    return undef if defined($first) && !defined($last) && defined $step;    # (5/15: other readers of cron don't agree on it)
    ($first, $last) = ($first // $least, $last // $first // $most);
    $step //= 1;
    return undef if $step == 0 || $first > $last || $first < $least || $last > $most;
    return [ $first, $last, $step ];
}

1;
