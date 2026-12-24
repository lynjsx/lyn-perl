use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Encode ();
use File::Temp qw(tempdir);
use IO::Socket::INET;
use POSIX ();
use Time::HiRes ();
use LynTest::App qw(app_dir spew slurp ask json studio quietly have_sqlite);
use LynTest::Shapes;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Dev::ActivityStore;
use Lyn::Dev::Mask;
use Lyn::Dev::TaskRuns;
use Lyn::Http::App;
use Lyn::Mail;
use Lyn::Queue;
use Lyn::Runtime::LiveHub;
use Lyn::Schedule;

# Studio's Live Hub and Schedules with Run now, and that no message Studio shows holds a password. (Sent Mail and what is
# kept: t/48_activity_store.t)
plan skip_all => 'needs processes' if $^O eq 'MSWin32';
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE HARNESS_ACTIVE)};
$ENV{LYN_APP_SECRET} = 'studio-activity-test-secret-0123456789';
$ENV{TMPDIR} = tempdir(CLEANUP => 1);    # (Studio's own folder for runs, not the one that other tests use)
my ($T, $F) = (JSON::PP::true, JSON::PP::false);
my $MASK = "\x{2022}" x 8;
is_deeply([ $Lyn::Dev::TaskRuns::WAIT, $Lyn::Dev::TaskRuns::WAIT_ALONE ], [ 30, 3 ], 'how long Studio waits for a task');
$Lyn::Dev::TaskRuns::WAIT_ALONE = 60;    # (a perl that measures coverage takes some seconds to start)
$ENV{PERL5OPT} = $ENV{HARNESS_PERL_SWITCHES} if ($ENV{HARNESS_PERL_SWITCHES} // '') =~ /Devel::Cover/;    # (what runs a task is measured too)
my %SERVED = (SERVER_SOFTWARE => 'Test/1');    # (a web server says who it is; then the process keeps runs)

sub app (%files) {
    $_->reset for qw(Lyn::Auth Lyn::Cache Lyn::Db Lyn::Mail Lyn::Queue Lyn::Schedule Lyn::Runtime::LiveHub);
    Lyn::Dev::ActivityStore->keep_in(undef);
    my $dir = app_dir('lyn.json' => '{"name": "A"}', 'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n", %files);
    return (Lyn::Http::App->from_dir($dir, dev => 1), $dir);
}
sub right ($app, $action, $body = undef, %o) {
    my ($status, $data, $res) = studio($app, $action, $body, env => { %SERVED, %{ $o{env} // {} } });
    is($status, 200, "$action answers") or diag $res->{body};
    is_deeply(LynTest::Shapes->problems($action =~ s/\?.*//r, $data), [], 'with the names and types of the contract');
    return $data;
}
sub refused ($app, $action, $body, $status, $like) {
    my ($got, $data) = studio($app, $action, $body, env => \%SERVED);
    is($got, $status, "$action: $status");
    like($data->{error}, $like, 'and why');
    return;
}
sub wait_for ($check, $seconds = 60) {
    my $end = Time::HiRes::time() + $seconds;
    until ($check->()) { return 0 if Time::HiRes::time() > $end; Time::HiRes::sleep(0.05) }
    return 1;
}

subtest 'which processes keep mails and runs' => sub {
    my $keeps = sub ($files, $env, %o) {
        my ($app, $dir) = app(%$files);
        $app = Lyn::Http::App->from_dir($dir, dev => $o{dev} // 1);
        ask($app, 'GET', '/', env => $env);
        return $Lyn::Dev::ActivityStore::KEEP_IN ? 1 : 0;
    };
    is($keeps->({}, \%SERVED), 1, 'a web server with Studio');
    is($keeps->({}, {}), 0, 'not an app that a program asks by itself');
    is($keeps->({ 'lyn.json' => '{"studio": false}' }, \%SERVED), 0, 'not without Studio');
    is($keeps->({}, \%SERVED, dev => 0), 0, 'nor outside of development');
    local $ENV{HARNESS_ACTIVE} = 1;
    is($keeps->({}, \%SERVED), 0, 'nor in a test run');
};

subtest 'live events' => sub {
    my ($app) = app();
    my $live = right($app, 'live');
    is_deeply($live, { transport => 'memory', scope => 'process', history => 'all', payloads => $T, error => undef, channels => [], events => [] }, 'none yet');
    my $hub = Lyn::Runtime::LiveHub->global;
    $hub->allow('news', "Ž");
    $hub->authorize('orders:*', sub ($user, $channel, $req) { 1 });
    $hub->notify('news', { b => 1, a => [ 'Ž', "caf\xe9", undef, $T, 1.5, '7' ] });
    $hub->notify('other');
    $live = right($app, 'live');
    is_deeply($live->{channels}, [ { name => 'news', pattern => $F, subscribers => undef }, { name => 'orders:*', pattern => $T, subscribers => undef },
        { name => 'Ž', pattern => $F, subscribers => undef }, { name => 'other', pattern => $F, subscribers => undef } ], 'channels by name, then those of kept events');
    is_deeply([ map { [ @$_{qw(channel event payload)} ] } @{ $live->{events} } ], [ [ 'other', undef, 'null' ], [ 'news', undef, '{"a":["Ž","café",null,true,1.5,"7"],"b":1}' ] ], 'events, newest first');
    cmp_ok(abs($live->{events}[0]{createdAt} - time()), '<=', 3, 'in seconds');

    # What is too much
    $hub->notify('long', 'é' x 5000);
    my $shown = right($app, 'live')->{events}[0]{payload};
    is(length Encode::encode('UTF-8', $shown), 8 * 1024 - 1 + 3, '8 KiB of a payload, no half character, and an ellipsis');
    $hub->notify("c$_", 1) for 1 .. 300;
    $live = right($app, 'live');
    is(scalar @{ $live->{events} }, 50, '50 events');
    is(scalar @{ $live->{channels} }, 200, '200 channels');
    is($live->{channels}[0]{name}, 'news', 'those the app names first');
    is($live->{events}[0]{channel}, 'c300', 'the newest events');

    # Send
    my $send = sub ($channel, $payload) { return right($app, 'live/send', { channel => $channel, payload => $payload }) };
    is_deeply($send->(' any:1 ', '{"n":9223372036854775807,"f":0.1,"t":"Ž"}'), { ok => $T, registered => $T }, 'an event, sent');
    my $event = $hub->kept->[0];
    is($event->{channel}, 'any:1', 'to the channel, trimmed');
    is(right($app, 'live')->{events}[0]{payload}, '{"f":0.1,"n":9223372036854775807,"t":"Ž"}', 'numbers as they were');
    $send->('x', $_), is($hub->kept->[0]{payload}, undef, 'nothing is null') for '', " \n", 'null';
    $send->('x', '"' . 'a' x (64 * 1024 - 2) . '"');
    is(length $hub->kept->[0]{payload}, 64 * 1024 - 2, '64 KiB');
    my $before = $hub->cursor;
    refused($app, 'live/send', { channel => 'x', payload => '"' . 'a' x (64 * 1024 - 1) . '"' }, 422, qr/longer than 64 KiB/);
    refused($app, 'live/send', { channel => 'x', payload => '"' . 'Ž' x (32 * 1024) . '"' }, 422, qr/longer than 64 KiB/);
    refused($app, 'live/send', { channel => 'x', payload => $_ }, 422, qr/isn't valid JSON/) for '{', 'x', '1e400', '{"a":[-1e999]}', 'NaN', '[' x 65 . ']' x 65, '1 2';
    refused($app, 'live/send', { payload => '1' }, 400, qr/channel is required/);
    refused($app, 'live/send', { channel => '  ', payload => '1' }, 400, qr/channel is required/);
    refused($app, 'live/send', { channel => 'orders:*', payload => '1' }, 422, qr/stands for many channels/);
    is($hub->cursor, $before, 'and nothing was sent');

    # Events of other processes
    my $shared = tempdir(CLEANUP => 1);
    $hub->use_directory($shared);
    my $pid = fork() // die $!;
    if (!$pid) { Lyn::Runtime::LiveHub->global->notify('job:1', { done => 'Ž' }); POSIX::_exit(0) }
    waitpid $pid, 0;
    $live = right($app, 'live');
    is_deeply([ @$live{qw(transport scope)} ], [ 'file', 'shared' ], 'where processes share them');
    is_deeply([ @{ $live->{events}[0] }{qw(channel payload)} ], [ 'job:1', '{"done":"Ž"}' ], 'one that another sent');
    spew("$shared/events.log", slurp("$shared/events.log") . "nonsense\n[]\n{\"id\":\n");
    right($app, 'live');
    rename $shared, "$shared.gone";
    is((studio($app, 'live/send', { channel => 'x', payload => '1' }))[0], 500, 'an event that can\'t be kept isn\'t sent');
    rename "$shared.gone", $shared;
    is(Lyn::Http::App->from_dir(app_dir('lyn.json' => '{}'), dev => 1)->project->live_hub, $hub, '(one hub for the process)');
};

# Tasks of every kind. What they do is seen in files.
my $BOOTSTRAP = <<'PERLX';
use strict; use warnings; use utf8;
use Lyn::Schedule; use Lyn::Db; use Lyn::Auth; use Lyn::Mail; use Lyn::Cache;
my ($root) = __FILE__ =~ m{\A(.*)/};
Lyn::Cache->use_store(Lyn::Cache::FileStore->new("$root/cache"));
sub note { my ($name, @said) = @_; open my $fh, '>>:utf8', "$root/$name" or die $!; print $fh "@said\n"; close $fh }
select undef, undef, undef, $ENV{T_SLOW} if $ENV{T_SLOW};
die "bootstrap: redis://:S3cr/et\@1\@h is down\n" if $ENV{T_BROKEN};
exit 5 if $ENV{T_EXITS};
END { select undef, undef, undef, 3 if $ENV{T_LATE} }
return 1 if $ENV{T_NONE};
Lyn::Schedule->daily_at('fine', '02:30', sub { note('fine', $$, defined(Lyn::Auth->user) ? 'somebody' : 'nobody'); print "printed\n"; warn "warned\n"; });
Lyn::Schedule->daily_at('Žlu "x" $(y) 🐎', '02:30', sub { note('odd', 1) });
Lyn::Schedule->daily_at('fails', '02:30', sub { die "no postgres://u:S3cr/et\@1\@db\n" });
Lyn::Schedule->daily_at('exits', '02:30', sub { exit 3 }, without_overlapping => 1);
Lyn::Schedule->daily_at('leaves', '02:30', sub { exit 0 });
Lyn::Schedule->daily_at('killed', '02:30', sub { kill 'KILL', $$; sleep 5 });
Lyn::Schedule->daily_at('long', '02:30', sub { note('started', $$); my $n = 0; select undef, undef, undef, 0.05 until -e "$root/go" || ++$n > 2000; note('ended', $$) });
Lyn::Schedule->daily_at('locked', '02:30', sub { note('locked', 1) }, without_overlapping => 1);
Lyn::Schedule->daily_at('mails', '02:30', sub { Lyn::Mail->deliver(to => 'a@x.example', subject => 'From a task', text => 'Ž') });
Lyn::Schedule->daily_at('files', '02:30', sub { note('files', join ',', grep { -S "/dev/fd/$_" } 3 .. 40) });
Lyn::Schedule->daily_at('stays', '02:30', sub { my $pid = fork; if (!$pid) { sleep 30; POSIX::_exit(0) } note('child', $pid) });
Lyn::Schedule->daily_at('crashes', '02:30', sub { note('crashes', 1); system('sleep 20 >/dev/null 2>&1 & echo $! >> ' . "$root/programs"); exit 4 }, without_overlapping => 1);
Lyn::Schedule->daily_at('splits', '02:30', sub { note('splits', 1); my $pid = fork; if (!$pid) { sleep 20; POSIX::_exit(0) } note('programs', $pid); exit 4 }, without_overlapping => 1);
Lyn::Schedule->daily_at('clears', '02:30', sub { require File::Path; File::Path::remove_tree("$ENV{TMPDIR}/lyn-perl-$>"); kill KILL => $$ if -e "$root/killed"; die "no luck\n" if -e "$root/unlucky" });
Lyn::Schedule->cron('never', 'every day', sub { note('never', 1) });
PERLX

sub scheduled (%files) {
    my ($app, $dir);
    quietly(sub { ($app, $dir) = app('lyn.json' => '{"name": "A", "bootstrap": "boot.pl"}', 'boot.pl' => $BOOTSTRAP, %files) });
    return ($app, $dir);
}
sub task ($app, $name) {
    my ($task) = grep { $_->{name} eq $name } @{ right($app, 'schedules')->{tasks} };
    return $task;
}
sub run_task ($app, $name, %o) { return right($app, 'schedules/run', { id => task($app, $name)->{id} }, %o) }

subtest 'the list of tasks' => sub {
    my ($app, $dir) = scheduled();
    my $all = right($app, 'schedules');
    is($all->{scope}, 'shared', 'runs of every process');
    is_deeply([ map { $_->{name} } @{ $all->{tasks} } ], [ 'fine', 'Žlu "x" $(y) 🐎', qw(fails exits leaves killed long locked mails files stays crashes splits clears never) ], 'in the order they were registered');
    my $fine = $all->{tasks}[0];
    cmp_ok($fine->{nextRun}, '>', time(), 'when it runs next');
    is_deeply([ @$fine{qw(expression problem running lastRun description)} ], [ '30 2 * * *', undef, $F, undef, undef ], 'not run yet');
    my $never = $all->{tasks}[-1];
    is_deeply([ $never->{nextRun}, $never->{problem} ], [ undef, 'Invalid cron expression "every day": it has 2 fields, not 5' ], 'one that never runs says why');
    {
        local $ENV{TZ} = ':Asia/Tokyo';
        is(task($app, 'fine')->{timezone}, 'Asia/Tokyo', 'the zone the process is told');
        delete $ENV{TZ};
        is(task($app, 'fine')->{timezone}, undef, 'or none');
    }
    refused($app, 'schedules/run', {}, 400, qr/id is required/);
    refused($app, 'schedules/run', { id => $_ }, 404, qr/No task has this id/) for '0', '0:other', '1:fine', '99:fine', '../x', 'fine', '-1:never';
    ok(!-e "$dir/never", 'and nothing ran');
};

subtest 'Run now' => sub {
    my ($app, $dir) = scheduled();
    my ($got, undef, $err) = quietly(sub { run_task($app, 'fine') });
    is_deeply([ @$got{qw(ok status error)} ], [ $T, 'ran', undef ], 'a task that runs');
    cmp_ok($got->{durationMs}, '>=', 0, 'and how long it took');
    my ($pid, $who) = split ' ', slurp("$dir/fine");
    isnt($pid, $$, 'in a process of its own');
    is($who, 'nobody', 'where nobody is signed in');
    my $last = task($app, 'fine')->{lastRun};
    is_deeply([ $last->{status}, $last->{error} ], [ 'ran', undef ], 'the list has the run');
    is(run_task($app, 'Žlu "x" $(y) 🐎')->{status}, 'ran', 'whatever its name is');
    is(slurp("$dir/odd"), "1\n", 'that one');

    for my $case ([ fails => "no postgres://$MASK\@db" ], [ exits => 'The task ended its process (exit code 3)' ], [ leaves => 'The task ended its process (exit code 0)' ], [ killed => 'The task ended its process (signal 9)' ]) {
        $got = run_task($app, $case->[0]);
        is_deeply([ @$got{qw(ok status error)} ], [ $F, 'failed', $case->[1] ], "one that $case->[0]");
        is(task($app, $case->[0])->{lastRun}{status}, 'failed', 'the list too');
    }
    is(Lyn::Cache->get('schedule:running:exits'), undef, 'the lock of one that ended its process is given back');
    is_deeply([ grep { $_->{status} ne 'failed' } run_task($app, 'exits') ], [], 'so it can run again');

    Lyn::Cache->put('schedule:running:locked', 'other:1', ttl => 100);
    $got = run_task($app, 'locked');
    is_deeply([ @$got{qw(ok status durationMs error)} ], [ $F, 'skipped', undef, 'Not run: it is still running' ], 'one that another process runs');
    ok(!-e "$dir/locked", 'did not run');
    is(Lyn::Cache->get('schedule:running:locked'), 'other:1', 'and that process keeps its lock');
    Lyn::Cache->forget('schedule:running:locked');
    is(run_task($app, 'locked')->{status}, 'ran', 'then it does');
    {
        local $ENV{T_LATE} = 1;    # (its process takes a while to end, though the task is done)
        is_deeply([ map { run_task($app, 'locked')->{status} } 1, 2 ], [ 'ran', 'ran' ], 'and again as soon as it is answered');
    }

    is_deeply([ @{ run_task($app, 'clears') }{qw(status error)} ], [ 'ran', undef ], 'one that clears the folder for temporary files, with its answer');
    spew("$dir/unlucky", '');
    is_deeply([ @{ run_task($app, 'clears') }{qw(status error)} ], [ 'failed', 'no luck' ], 'or fails after that');
    spew("$dir/killed", '');
    is_deeply([ @{ run_task($app, 'clears') }{qw(status error)} ], [ 'failed', 'The task ended its process (signal 9)' ], 'or is killed');
    is(Lyn::Dev::TaskRuns->_kept(task($app, 'clears')->{id}, 0)->{status}, 'failed', 'what is kept of a task');
    is(Lyn::Dev::TaskRuns->_kept(task($app, 'clears')->{id}, time + 5), undef, "isn't the answer of a run that began later");

    run_task($app, 'mails');
    is(right($app, 'mail')->{messages}[0]{subject}, 'From a task', 'a mail that a task sends is in Sent Mail');

    # Nothing of the server's goes to the task
    my $listen = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1);
    require Fcntl;
    fcntl($listen, Fcntl::F_SETFD(), 0);
    run_task($app, 'files');
    is(slurp("$dir/files"), "\n", 'no socket of the server\'s is open in it');
    is(run_task($app, 'stays')->{status}, 'ran', 'one that leaves a process behind');
    is(task($app, 'stays')->{running}, $F, 'has ended all the same');
    is(run_task($app, 'stays')->{status}, 'ran', 'and can run again');
    kill 'KILL', split ' ', slurp("$dir/child");
    for my $name ('crashes', 'splits') {
        $got = run_task($app, $name);
        is($got->{error}, 'The task ended its process (exit code 4)', "one that $name, and leaves a process behind");
        is(task($app, $name)->{running}, $F, 'has ended');
        is(run_task($app, $name)->{status}, 'failed', 'and can run again');
        is(slurp("$dir/$name"), "1\n1\n", 'which it did');
    }
    {
        local $ENV{T_SLOW} = 1;    # (the app is loaded once more to put things right: Studio is answered when that is done)
        run_task($app, 'splits');
        is(task($app, 'splits')->{running}, $F, 'the list that the page asks for next says so at once');
    }
    kill 'KILL', split ' ', slurp("$dir/programs");
};

subtest 'a task that takes longer than Studio waits' => sub {
    my ($app, $dir) = scheduled();
    local $Lyn::Dev::TaskRuns::WAIT_ALONE = 1;
    my $id = task($app, 'long')->{id};
    my $began = Time::HiRes::time();
    my $got = right($app, 'schedules/run', { id => $id });
    is_deeply($got, { ok => $T, status => 'running', durationMs => undef, error => undef }, 'goes on');
    cmp_ok(Time::HiRes::time() - $began, '<', 30, 'while Studio answers');
    ok(wait_for(sub { -s "$dir/started" }), 'it has started');
    is(task($app, 'long')->{running}, $T, 'the list says so');
    {
        local $Lyn::Dev::TaskRuns::WAIT_ALONE = 60;
        $got = right($app, 'schedules/run', { id => $id });
    }
    is_deeply([ @$got{qw(status error)} ], [ 'skipped', 'Not run: it is still running' ], 'a second click doesn\'t start another');
    spew("$dir/go", '1');
    ok(wait_for(sub { !task($app, 'long')->{running} }), 'then it ends');
    is(task($app, 'long')->{lastRun}{status}, 'ran', 'well');
    is(scalar(() = slurp("$dir/started") =~ /\n/g), 1, 'it ran once');
    my @left;
    ok(wait_for(sub { studio($app, 'schedules'); @left = glob("$ENV{TMPDIR}/lyn-perl-$>/task-runs/*.json"); !@left }), 'nothing is left of the run') or diag "@left";

    # The files of a server that died while it waited: whoever runs a task next removes them, but not those of a run that goes on
    my $runs = "$ENV{TMPDIR}/lyn-perl-$>/task-runs";
    my ($dead, $recent, $other) = map { "$runs/$_" } 'a' x 24 . '.json', 'b' x 24 . '.json', 'notes.json';
    for my $file ($dead, $recent, $other) { spew($file, '{}') }
    utime time - 3700, time - 3700, $dead, $other;
    run_task($app, 'fine');
    is_deeply([ map { -e $_ ? 1 : 0 } $dead, $recent, $other ], [ 0, 1, 1 ], 'the file of a server that is gone is removed');
    unlink $recent, $other, "$dir/fine";

    # An app that starts slower than that: the task still runs
    unlink "$dir/fine";
    local $ENV{T_SLOW} = 2;
    is(run_task($app, 'fine')->{status}, 'running', 'an app that is slow to start');
    ok(wait_for(sub { -s "$dir/fine" }), 'runs the task when it has');
};

subtest 'an app that doesn\'t start, and a task it doesn\'t know' => sub {
    my ($app, $dir) = scheduled();
    my $id = task($app, 'fine')->{id};
    {
        local $ENV{T_BROKEN} = 1;
        my $got = right($app, 'schedules/run', { id => $id });
        is_deeply([ @$got{qw(ok status)} ], [ $F, 'failed' ], 'an app that is broken now');
        like($got->{error}, qr/\AThe app didn't start: .*redis:\/\/$MASK\@h/, 'says why, without the password');
    }
    {
        local $ENV{T_EXITS} = 1;
        my $got = right($app, 'schedules/run', { id => $id });
        is_deeply([ @$got{qw(status error)} ], [ 'failed', 'The task ended its process (exit code 5)' ], 'one that ends its process');
    }
    # A lock that can't be made isn't one that another run has
    my $lock = "$ENV{TMPDIR}/lyn-perl-$>/task-runs/" . Digest::SHA::sha1_hex(Lyn::Text->bytes($app->{project}->config->root) . "\n$id") . '.lock';
    unlink $lock;
    mkdir $lock or die $!;
    is(right($app, 'schedules/run', { id => $id })->{status}, 'failed', 'a run whose lock can\'t be made');
    like(right($app, 'schedules/run', { id => $id })->{error}, qr/\AThe task didn't run: Can't write /, 'says so');
    rmdir $lock;
    chmod 0500, "$dir/cache" or die $!;
    SKIP: {
        skip 'this user may write everywhere', 2 if -w "$dir/cache";
        my $got = run_task($app, 'locked');
        is($got->{status}, 'failed', 'nor when the task\'s own can\'t be');
        like($got->{error}, qr/cache|denied/i, 'which it says too');
    }
    chmod 0700, "$dir/cache";
    ok(!-e "$dir/locked", 'and it didn\'t run');
    local $ENV{T_NONE} = 1;
    like(right($app, 'schedules/run', { id => $id })->{error}, qr/doesn't know this task/, 'a task registered somewhere else');
    ok(!-e "$dir/fine", 'neither ran');
};

subtest 'the server\'s database stays its own' => sub {
    plan skip_all => 'DBD::SQLite not available' unless eval { require DBI; require DBD::SQLite; 1 };
    my ($app, $dir) = scheduled();
    Lyn::Db->connect("$dir/a.db", dbh => DBI->connect("dbi:SQLite:dbname=$dir/a.db", '', '', { RaiseError => 1, PrintError => 0 }));
    Lyn::Db->connection->execute('CREATE TABLE t (n INTEGER)');
    Lyn::Db->connection->{native}->begin_work;
    Lyn::Db->connection->execute('INSERT INTO t VALUES (1)');
    is(run_task($app, 'fine')->{status}, 'ran', 'a task that runs meanwhile');
    ok(Lyn::Db->connection->{native}->ping && Lyn::Db->connection->in_transaction, 'the connection and its transaction are as before');
    Lyn::Db->connection->{native}->commit;
    is_deeply(Lyn::Db->connection->query('SELECT n FROM t'), [ { n => 1 } ], 'and it is written');
    Lyn::Db->reset;
};

subtest 'how long Studio waits' => sub {
    my ($app) = scheduled();
    my @waits;
    no warnings 'redefine';
    local *Lyn::Dev::TaskRuns::run = sub ($class, $root, $id, $alone) { push @waits, $alone ? 'short' : 'long'; return { ok => $T, status => 'ran', durationMs => 1, error => undef } };
    run_task($app, 'fine', env => $_) for {}, { 'psgi.multiprocess' => 1 }, { 'psgi.multithread' => 1 }, { 'psgi.multiprocess' => 0 };
    is_deeply(\@waits, [qw(short long long short)], 'long only where the server can answer others meanwhile');
};

subtest 'nothing that can be started' => sub {
    my ($app) = scheduled();
    my $id = task($app, 'fine')->{id};
    local $^X = '/nonexistent/perl';
    my $got = right($app, 'schedules/run', { id => $id });
    is_deeply([ @$got{qw(ok status error)} ], [ $F, 'failed', 'The task ended its process' ], 'no perl');
    my $was = $ENV{TMPDIR};
    no warnings 'redefine';
    local *Lyn::Dev::PrivateDir::temp = sub { die "There is no private folder for temporary files in /x\n" };
    like(right($app, 'schedules/run', { id => $id })->{error}, qr/\AThe task didn't run: There is no private folder/, 'nor a folder');
};

subtest 'every message Studio shows is without passwords' => sub {
    my ($app, $dir) = app('.env' => "MAIL_PASSWORD=hunter-22\n");
    Lyn::Env->load("$dir/.env");
    my $address = 'redis://app:S3cr/et@1@cache.example:6379/0';
    my $clean   = sub ($what, $res) {
        unlike($res->{body}, qr{S3cr|et\@1|hunter}, "$what: no password");
        like(Encode::decode('UTF-8', $res->{body}), qr/$MASK/, '... but what was there');
    };
    my $answer = sub ($action, $body = undef) { return (studio($app, $action, $body, env => \%SERVED))[2] };

    # Queue & Jobs: a job's error while it waits for the next try, when it failed for good, and what it says of itself
    Lyn::Queue->define('retries', sub { die "Can't reach $address with hunter-22\n" }, max_attempts => 2);
    Lyn::Queue->define('fails', sub ($p, $job) { $job->progress(10, "asks $address"); die "My::Error: Can't reach $address\n" }, max_attempts => 1);
    Lyn::Queue->dispatch($_, {}) for qw(retries fails);
    right($app, 'queue/work', { maxJobs => 2 });
    my $queue = $answer->('queue');
    $clean->('queue', $queue);
    my $data = json($queue);
    is($data->{jobs}[0]{lastError} =~ s/\s+\z//r, "Can't reach redis://$MASK\@cache.example:6379/0 with $MASK", 'a job that waits');
    is_deeply([ @{ $data->{failed}[0] }{qw(exception_class error_message)} ], [ 'My::Error', "Can't reach redis://$MASK\@cache.example:6379/0" ], 'a failed one');
    my ($progress) = grep { $_->{name} eq 'fails' } @{ $data->{progress} };
    is($progress->{message} =~ s/\s+\z//r, "Failed: My::Error: Can't reach redis://$MASK\@cache.example:6379/0", 'what a job says of itself');
    $clean->('live events of jobs', { body => JSON::PP->new->utf8->encode([ map { $_->{lastError} // () } @{ $data->{jobs} } ]) });

    # The cache
    {
        package T::DownStore;
        our $WHY;
        sub new { bless {}, shift }
        sub entries { die $WHY } sub get { die $WHY } sub forget { die $WHY } sub flush { die $WHY } sub is_kept { 0 } sub put { die $WHY } sub add { die $WHY }
    }
    $T::DownStore::WHY = "Redis connect failed ($address): refused at /srv/app/lib/Store.pm line 7.\n";
    Lyn::Cache->use_store(T::DownStore->new);
    $clean->('cache', $answer->('cache'));
    is(json($answer->('cache'))->{error}, "Redis connect failed (redis://$MASK\@cache.example:6379/0): refused", 'the cache, and no place in the code');
    $clean->('cache/forget', $answer->('cache/forget', { key => 'a' }));
    $clean->('cache/flush',  $answer->('cache/flush', {}));
    Lyn::Cache->reset;

    # Refusals too
    $clean->('a 4xx', $answer->('db/connections') && $answer->('db/tables?connection=redis%3A%2F%2Fu%3AS3cr%2Fet%401%40h'));
    my $M = 'Lyn::Dev::Mask';
    my %is = (
        "$address down" => "redis://$MASK\@cache.example:6379/0 down", 'app:S3cr/et@1@h:1' => "$MASK\@h:1", ':S3cr/et@1@h' => "$MASK\@h", 'dsn=pg;password=S3cr/et@1;host=h' => "dsn=pg;password=$MASK;host=h",
        "PWD='S3cr et'" => "PWD=$MASK", '{"id":7,"to":"ann@x.example"}' => '{"id":7,"to":"ann@x.example"}', 'ann@x.example' => 'ann@x.example', 'http://x.example/a' => 'http://x.example/a',
        '("u:S3cr/et@1@h")' => qq{("$MASK\@h")}, "tcp://h\@" => "tcp://$MASK\@", 'plain' => 'plain', '' => '', 'has hunter-22 in it' => "has $MASK in it", 'Žlu' => 'Žlu',
    );
    is($M->message($_), $is{$_}, "[$_]") for sort keys %is;
    {
        package T::Traced;
        use Carp ();
        sub connect { Carp::confess("No answer") }
    }
    my $trace = eval { T::Traced->connect('u', 'swordfish-1', "a\nb) called at x"); 1 } ? '' : $@;
    like($trace, qr/swordfish-1/, "(Carp's trace has every argument)");
    like($M->error($trace), qr/\ANo answer at [^\n]+\n\tT::Traced::connect\(\.\.\.\) called at [^\n]+49_studio_activity\.t line [0-9]+\n\teval \{\.\.\.\} called at /, 'what is shown of it has the calls alone');
    is(length $M->message('x' x 5000), 1001, 'at most 1,000 characters');
    {
        local @ENV{qw(DEPLOY_KEY_DIR DEPLOY_KEY)} = ('/usr', 'abcd-1');
        is($M->message('/usr/x abcd-1'), "/usr/x $MASK", 'the path of a folder is no secret, whatever its setting is called');
        local $ENV{DEPLOY_KEY} = 'dev';
        is($M->message('in development'), 'in development', 'nor one of three characters, which is in every text');
    }
    is($M->message('{"url":"app:s3cret@host"}'), qq({"url":"$MASK\@host"}), 'a user and a password in JSON');
    my $began = Time::HiRes::time();
    $M->message($_ x 1_000_000) for 'a@', 'a:b@', '://', 'password=', ' at x line 1', "\xff", "\ta(", ' called at ', "\ta(x) called at \n";
    cmp_ok(Time::HiRes::time() - $began, '<', 3, 'a message made to be slow is not');
    is($M->error("x at /a/b.pl line 3.\n"), 'x', 'no place in the code');
    is($M->error("x at noon\n"), 'x at noon', 'but what only looks like one stays');
    Lyn::Env->reset_loaded;
};

done_testing;
