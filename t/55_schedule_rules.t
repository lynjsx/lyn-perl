use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use POSIX ();
use Time::Local ();
use LynTest::App qw(app_dir quietly studio);
use Lyn::Cache;
use Lyn::Cli;
use Lyn::Dev::ActivityStore;
use Lyn::Http::App;
use Lyn::Schedule;

# When the scheduler runs a task, and what it does with one whose time can't be read
my $S = 'Lyn::Schedule';
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_SPLIT_ROLE)};
$ENV{LYN_APP_SECRET} = 'schedule-test-secret-0123456789abcdef';

sub in_zone ($zone, $work) {
    local $ENV{TZ} = $zone;
    POSIX::tzset();
    my $ok = eval { $work->(); 1 };
    my $err = $@;
    delete local $ENV{TZ};
    POSIX::tzset();
    die $err unless $ok;
}
sub at (@when) { return Time::Local::timegm(0, @when[ 4, 3, 2 ], $when[1] - 1, $when[0]) }

subtest 'a day of the month and a weekday' => sub {
    in_zone('UTC', sub {
        # March 2026 began on a Sunday
        my $days = sub ($expr) { return join ' ', grep { $S->matches($expr, at(2026, 3, $_, 0, 0)) } 1 .. 31 };
        is($days->('0 0 1 * 1'), '1 2 9 16 23 30', 'both restricted: the 1st and every Monday');
        is($days->('0 0 1,15 * 5-6'), '1 6 7 13 14 15 20 21 27 28', 'lists and ranges');
        is($days->('0 0 1 * 7'), '1 8 15 22 29', '7 is Sunday');
        is($days->('0 0 * * 1'), '2 9 16 23 30', 'a weekday alone');
        is($days->('0 0 9 * *'), '9', 'a day alone');
        is($days->('0 0 */2 * 1'), '2 16 30', 'a day field that starts with * restricts the weekday, as in cron');
        is($days->('0 0 1 4 1'), '', 'the month counts always');
        is($days->('0 1 1 * 1'), '', 'and the hour');
        is($S->next_run('0 0 1 * 1', at(2026, 3, 2, 0, 0)), at(2026, 3, 9, 0, 0), 'the next run goes by the same rule');
    });
};

# Minute by minute, which is right by definition: the next run is the first minute in which the task is due
sub by_minutes ($expr, $from, $minutes) {
    my $t = int($from / 60) * 60;
    for (1 .. $minutes) { return $t if $S->matches($expr, $t += 60) }
    return undef;
}

subtest 'the next run is the first minute in which it is due' => sub {
    for my $case (
        [ 'Australia/Lord_Howe', at(2026, 4, 4, 0, 0), at(2026, 10, 3, 0, 0) ],    # (half an hour)
        [ 'America/New_York',    at(2026, 3, 7, 12, 0), at(2026, 10, 31, 12, 0) ],
        [ 'Europe/Berlin',       at(2026, 3, 28, 12, 0), at(2026, 10, 24, 12, 0) ],
        [ 'Africa/Cairo',        at(2026, 4, 23, 12, 0), at(2026, 10, 29, 12, 0) ],    # (at midnight: a day that begins at 1:00)
        [ 'Asia/Kathmandu',      at(2026, 1, 1, 0, 0) ],
    ) {
        my ($zone, @from) = @$case;
        in_zone($zone, sub {
            for my $expr ('30 2 * * *', '15 2 * * *', '0 0 * * *', '30 0 * * *', '0 * * * *', '*/20 2 * * *', '30 1 * * 0', '5 3 5 * 0', '45 1,2,3 * * *', '0 1-3 * * *', '30 0 5,9,25,30 * *', '5 0 6,10,26,31 * *') {
                for my $start (@from) {
                    my ($t, @differ) = ($start);
                    for my $step (0 .. 3) {
                        my $want = by_minutes($expr, $t, 60 * 72) // last;
                        my $got  = $S->next_run($expr, $t);
                        push @differ, "after $t: " . ($got // 'none') . ", not $want" if ($got // 0) != $want;
                        $t = $want;
                    }
                    is("@differ", '', "$zone: $expr");
                }
            }
        });
    }
};

subtest 'a time that is none' => sub {
    my @ran;
    $S->reset;

    my (undef, undef, $said) = quietly(sub {
        $S->daily_at('noon', 'noon', sub { push @ran, 'noon' });
        $S->daily_at('late', '24:00', sub { push @ran, 'late' });
        $S->daily_at('minutes', '9:60', sub { push @ran, 'minutes' });
        $S->weekly('named', sub { push @ran, 'named' }, day => 'monday');
        $S->weekly('time', sub { push @ran, 'time' }, hhmm => 'x', day => 1);
        $S->hourly('half', sub { push @ran, 'half' }, minute => 'half');
        $S->cron('empty', undef, sub { push @ran, 'empty' });
        $S->every_minute('good', sub { push @ran, 'good' });
    });
    my @lines = split /\n/, $said;
    is(scalar @lines, 7, 'each is reported when it is registered') or diag $said;
    is($lines[0], qq{schedule: noon will not run: "noon" isn't a time of the day (00:00 to 23:59)}, 'with the reason');
    like($lines[3], qr/\Aschedule: named will not run: .*"monday" isn't/, 'a weekday by name');
    unlike($said, qr/numeric/, "and no warning of Perl's");
    is($S->tasks->[0]{expression}, 'noon * * *', 'what it was given is shown');
    is($S->problem_of($S->tasks->[7]), undef, 'one that is right');

    in_zone('UTC', sub {
        my (undef, undef, $said) = quietly(sub {
            for my $minute (at(2026, 3, 1, 0, 0), at(2026, 3, 2, 0, 0)) {
                my $ran = $S->run_due($minute, failed => \my @failed);
                is_deeply($ran, ['good'], 'the others run');
                is_deeply(\@failed, [qw(noon late minutes named time half empty)], 'and those count as failed');
            }
        });
        is_deeply(\@ran, [qw(good good)], 'none ran at another time');
    });

    # Times that are written shorter
    $S->reset;
    my (undef, undef, $quiet) = quietly(sub {
        $S->daily_at('a', '9:05', sub { });
        $S->daily_at('b', ' 09:30 ', sub { });
        $S->daily_at('c', 9, sub { });
        $S->daily_at('d', undef, sub { });
        $S->weekly('e', sub { }, day => 5, hhmm => '23:59');
        $S->weekly('f', sub { });
        $S->hourly('g', sub { });
    });
    is($quiet, '', 'nothing to say');
    is_deeply([ map { $_->{expression} } @{ $S->tasks } ], [ '5 9 * * *', '30 9 * * *', '0 9 * * *', '0 0 * * *', '59 23 * * 5', '0 0 * * 0', '0 * * * *' ], 'their expressions');
    $S->reset;
};

subtest 'the commands and Studio' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => "sub Home() { return <p>x</p>; }\n", 'app/boot.pl' => <<'PERL');
use Lyn::Schedule;
Lyn::Schedule->daily_at('digest', 'noon', sub { });
Lyn::Schedule->every_minute('tick', sub { });
1;
PERL
    my $lynp = sub (@argv) {
        $S->reset;
        %Lyn::Project::BOOTSTRAPPED_FILES = ();
        return quietly(sub { Lyn::Cli->main(@argv) });
    };
    my ($exit, $out, $err) = $lynp->('schedule:run', $dir);
    is($exit, 1, 'schedule:run ends with 1');
    is($out, "Ran scheduled task(s): tick\n", 'and ran the others');
    is($err, qq{schedule: digest will not run: "noon" isn't a time of the day (00:00 to 23:59)\n}, 'and says why, once');
    ($exit, $out) = $lynp->('schedule:list', $dir);
    is($exit, 0, 'schedule:list');
    like($out, qr/^  noon \* \* \* +digest +never runs: "noon" isn't a time of the day \(00:00 to 23:59\)$/m, 'shows the reason');
    like($out, qr/^  \* \* \* \* \* +tick +next \d{4}-/m, 'and the next run of the others');

    $S->reset;
    %Lyn::Project::BOOTSTRAPPED_FILES = ();
    my ($app) = quietly(sub { Lyn::Http::App->from_dir($dir) });
    my $tasks = studio($app, 'schedules')->{tasks};
    is($tasks->[0]{problem}, q{"noon" isn't a time of the day (00:00 to 23:59)}, 'Studio');
    is_deeply([ $tasks->[0]{nextRun}, $tasks->[1]{problem} ], [ undef, undef ], 'has no next run for it, and no problem for the other');
    $S->reset;
};

subtest 'the lock is free when a run shows as ended' => sub {
    Lyn::Cache->reset;
    my (@ended, $again);
    no warnings qw(redefine once);
    local *Lyn::Dev::ActivityStore::keeping = sub { return bless {}, 'LynTest::Runs' };
    local *LynTest::Runs::task_keys   = sub { return ['once'] };
    local *LynTest::Runs::run_started = sub { return 'run' };
    local *LynTest::Runs::run_ended   = sub ($self, $run, $status, @) {
        push @ended, $status;
        my $task = $S->tasks->[0];
        $again = $S->_take_lock($task);
        $S->give_back_lock($task, $$);
    };
    for my $case ([ ran => sub { } ], [ failed => sub { die "no\n" } ]) {
        $S->reset;
        $S->every_minute('once', $case->[1], without_overlapping => 1);
        my ($result) = quietly(sub { $S->run_now($S->tasks->[0]) });
        is($result->{status}, $case->[0], $case->[0]);
        is($again, 1, 'whoever sees that may start it');
    }
    is_deeply(\@ended, [qw(ran failed)], 'both were told');
    $S->reset;
    Lyn::Cache->reset;
};

done_testing;
