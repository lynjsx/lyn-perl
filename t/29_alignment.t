use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP ();
use FindBin;

use Lyn::Config;
use Lyn::Project;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Service;

# Bugs and gaps found by the feature alignment of the 13 Lyn ports (scratchpad align/audit/lyn-perl-gaps.md).

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'alignment-test-secret-0123456789abcdef';
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;

sub app_dir ($files) {
    my $dir = tempdir(CLEANUP => 1);
    for my $path (keys %$files) {
        make_path(dirname("$dir/$path"));
        open my $fh, '>:encoding(UTF-8)', "$dir/$path" or die "$path: $!";
        print $fh $files->{$path};
        close $fh;
    }
    return $dir;
}
my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $DIST = "$FindBin::Bin/../runtime/dist";

# A response the app gave, as t/js/fake-browser.cjs serves it
sub served ($res) {
    my %h = %{ $res->headers // {} };
    return { status => $res->status, headers => { 'Content-Type' => $h{'Content-Type'} // 'application/json' }, body => $res->body };
}

# Runs a scenario in the fake browser (t/js/fake-browser.cjs), as t/24 and t/26 do
sub browser ($name, $pages, $start, $scenario) {
    SKIP: {
        skip 'node is not installed', 1 unless $NODE;
        my $dir = tempdir(CLEANUP => 1);
        my %in = (lib => "$FindBin::Bin/js/fake-browser.cjs", dist => $DIST, start => $start, pages => $pages);
        open my $fh, '>:raw', "$dir/scenario.cjs" or die $!;
        print $fh 'const IN = ', $JSON->encode(\%in), ";\n", <<'JS', "(async () => {\n", $scenario, <<'JS';
const assert = require('assert');
const { installBrowser, settle } = require(IN.lib);
const pages = IN.pages;
console.error = () => {};
const b = installBrowser(pages, IN.start);
const { $, errors } = b;
function start() { b.start(IN.dist); }
const until = async (fn) => { for (let i = 0; i < 1000 && !fn(); i++) await settle(5); };
JS
})().then(() => { require('fs').writeSync(1, 'ok'); process.exit(0); }, (e) => { require('fs').writeSync(1, String((e && e.stack) || e)); process.exit(1); });
JS
        close $fh;
        open my $out, '-|', $NODE, "$dir/scenario.cjs" or die "node: $!";
        my $got = do { local $/; <$out> } // '';
        close $out;
        is($got, 'ok', $name);
    }
}
sub page_of ($res) { { status => $res->status, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $res->body } }

sub check_of (%files) { Lyn::Project->new(Lyn::Config->load(app_dir(\%files)))->check_all }
sub app_of (%files)   { my $d = app_dir(\%files); eval { Lyn::Http::App->new(root => $d, dev => 0) } // "$@" }
sub rpc ($app, $fn, $args = [], %o) {
    my $res = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', remote_addr => '9.9.9.9',
        headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' }, body => $JSON->encode({ fn => $fn, args => $args }), %o));
    return ($res->status, eval { $JSON->decode($res->body) } // $res->body);
}

subtest 'two .lynp files with one server function or component name are a compile error' => sub {
    my %guarded = (
        'ui/api/server.lynp' => "permission('notes.delete');\nsub delete_note(\$id) {\n    return 1;\n}\n",
        'ui/pages/notes.lynp' => "sub delete_note(\$id) {\n    return 2;\n}\n\nsub Notes() {\n    return (<button onClick={sub { delete_note(1); }}>x</button>);\n}\n",
    );
    my $check = check_of(%guarded);
    is($check->{ok}, 0, 'check fails');
    my ($d) = @{ $check->{diagnostics} };
    like($d->{file}, qr{ui/pages/notes\.lynp\z}, 'at the second file');
    is($d->{line}, 1, 'at its sub');
    like($d->{message}, qr{delete_note\(\) is also defined at \S+ui/api/server\.lynp:2}, 'names the other file and line');
    like(app_of(%guarded), qr{delete_note\(\) is also defined at}, 'the app does not start');

    my $comp = check_of(
        'ui/pages/a.lynp' => "sub Counter() {\n    return (<p>a</p>);\n}\n",
        'ui/pages/b.lynp' => "\nsub Counter() {\n    return (<p>b</p>);\n}\n",
    );
    like($comp->{diagnostics}[0]{message}, qr{<Counter> is also defined at \S+ui/pages/a\.lynp:1}, 'components too');
    is($comp->{diagnostics}[0]{line}, 2, 'at the second one');

    is(check_of(
        'ui/a.lynp' => "route('/a');\nsub show(\$req) { return {}; }\nsub _helper { 1 }\n",
        'ui/b.lynp' => "route('/b');\nsub show(\$req) { return {}; }\nsub _helper { 2 }\n",
    )->{ok}, 1, 'endpoints and _private subs may share a name');
};

subtest 'only server functions some browser code calls answer at /_lyn/rpc' => sub {
    my %files = (
        'ui/api/notes.lynp' => <<'LYNP',
sub save_note($text) {
    return "saved $text";
}

sub list_notes() {
    return [ 'a' ];
}

sub purge_all() {
    return 'purged';
}

admin(group => 'Ops', type => 'action', title => 'Wipe');
sub wipe() {
    return 'wiped';
}

route('/api/ping');
sub ping($req) {
    return { pong => 1 };
}
LYNP
        'ui/pages/index.lynp' => <<'LYNP',
sub Home() {
    my $notes = live('notes', list_notes());
    my $msg = state('');
    return (<p onClick={sub { $msg = save_note('x'); }}>{$msg} {scalar(@{$notes})}</p>);
}
LYNP
    );
    my $app = app_of(%files);
    ok(ref $app, 'the app starts') or diag $app;
    is_deeply([ rpc($app, 'save_note', ['x']) ], [ 200, { ok => JSON::PP::true, result => 'saved x' } ], 'a function a handler of another file calls');
    is((rpc($app, 'list_notes'))[0], 200, 'a function live() refreshes with');
    my ($st, $body) = rpc($app, 'purge_all');
    is($st, 404, 'a function no browser code calls: as unknown as a name no file has');
    is($body->{error}, 'Unknown server function: purge_all', '(same message)');
    is((rpc($app, 'purge_all', [], user => { id => 1, role => 'admin' }))[0], 404, 'also for a signed-in admin');
    is((rpc($app, 'wipe', [], user => { id => 1, role => 'admin' }))[0], 404, 'an admin() function: only in the admin console');
    is((rpc($app, 'ping', [ {} ]))[0], 404, 'a route() function: only at its route');
    ok($app->project->admin_functions->{wipe}, 'wipe is in the admin console');
    is_deeply([ map { $_->{name} } @{ $app->project->server_registry->callable } ], [qw(list_notes save_note)], 'callable()');
    like($app->project->server_registry->get('save_note')->{callers}[0], qr{ui/pages/index\.lynp\z}, 'with the files that call it');

    {
        local $ENV{LYN_SERVICE_SECRET} = 's' x 32;
        my $svc = app_of(%files);
        my $body = $JSON->encode({ fn => 'purge_all', args => [] });
        my $h = Lyn::Service->signed_headers($body, 's' x 32, method => 'POST', path => '/_lyn/rpc');
        my $res = $svc->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', remote_addr => '10.0.0.2',
            headers => { %$h, 'content-type' => 'application/json' }, body => $body));
        is($res->status, 200, "a signed call from another of the app's services may call any server function");
        is((rpc($svc, 'purge_all'))[0], 404, 'an unsigned one may not');
    }
};

subtest 'an admin() function a handler calls is a server function too, with its guards' => sub {
    my $app = app_of(
        'ui/api/ops.lynp' => "admin(group => 'Ops', type => 'action', title => 'Wipe', ability => 'ops');\nsub wipe() {\n    return 'wiped';\n}\n",
        'ui/pages/index.lynp' => "sub Home() {\n    return (<button onClick={sub { wipe(); }}>x</button>);\n}\n",
    );
    is((rpc($app, 'wipe'))[0], 401, 'a visitor is refused');
    is((rpc($app, 'wipe', [], user => { id => 1, role => 'ops' }))[0], 200, 'the ability may');
};

subtest 'eval { ... }; $msg = $@ if $@; and my $err = $@; work in the browser' => sub {
    my $page = <<'LYNP';
sub save_it($x) {
    die "bad input\n" if $x;
    return 1;
}

sub Index() {
    my $msg = state('-');
    return (<div>
        <button id="a" onClick={sub { eval { save_it(1); }; $msg = $@ if $@; }}>a</button>
        <button id="b" onClick={sub { $msg = 'x'; eval { save_it(0); }; my $e = $@; $msg = "[$e]"; }}>b</button>
        <p id="msg">{$msg}</p>
    </div>);
}
LYNP
    like(check_of('ui/pages/index.lynp' => "sub Index() {\n    my \$m = state('');\n    return (<p onClick={sub { \$m = \$@; }}>x</p>);\n}\n")->{diagnostics}[0]{message},
        qr/\$\@ is read where no eval/, '$@ with no eval before it is a compile error');
    my $app = app_of('ui/pages/index.lynp' => $page);
    my $html = $app->handle(Lyn::Http::Request->new(path => '/'));
    my $bad = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' },
        body => '{"fn":"save_it","args":[1]}'));
    my $good = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' },
        body => '{"fn":"save_it","args":[0]}'));
    is($bad->status, 500, 'the server function dies');
    my $pages = { '/' => page_of($html), '/_lyn/rpc' => served($bad), '/good' => served($good) };
    browser('the error, then none', $pages, '/', <<'JS');
start();
await settle();
$('#a').click();
await until(() => $('#msg').textContent !== '-');
assert.match($('#msg').textContent, /bad input|Internal server error/, 'postfix: $@ is the error');
assert.deepStrictEqual(errors, [], 'nothing throws');
pages['/_lyn/rpc'] = pages['/good'];
$('#b').click();
await until(() => $('#msg').textContent.startsWith('['));
assert.strictEqual($('#msg').textContent, '[]', 'no error: $@ is empty');
JS
};

subtest 'live() of job_progress() shows the progress a job publishes' => sub {
    require Lyn::Queue;
    Lyn::Queue->reset;
    Lyn::Queue->define('import', sub ($payload, $job) { $job->progress(40, 'Imported 2/5'); return 1; });
    my $app = app_of('ui/pages/jobs/[id].lynp' => <<'LYNP');
sub JobPage($id) {
    my $info = live("job:$id", job_progress($id));
    return (<p id="job">{defined($info) ? "$info->{status} $info->{percent}%" : 'none'}</p>);
}
LYNP
    my $id = Lyn::Queue->dispatch('import', {});
    my $res = $app->handle(Lyn::Http::Request->new(path => "/jobs/$id"));
    like($res->body, qr{id="job"[^>]*>(?:<!--[^>]*-->)?queued 0%<}, 'the page shows the queued job');
    unlike($res->body, qr/"rpc":"job_progress"/, 'no RPC refreshes it');
    ok(!$app->project->server_registry->has('job_progress'), 'job_progress is no server function');
    my ($grant) = $res->body =~ /"grant":"([^"]+)"/;
    ok($grant, 'the page has a grant for the job channel');

    Lyn::Queue->work_next;
    my $poll = $app->handle(Lyn::Http::Request->new(path => '/_lyn/live', query_string => "channels=job%3A$id&grants=$grant&since=0"));
    is($poll->status, 200, 'the poll is allowed');
    my ($ev) = reverse grep { $_->{channel} eq "job:$id" } @{ $JSON->decode($poll->body)->{events} };
    is($ev->{payload}{percent}, 100, 'the event carries the progress') or diag $poll->body;

    my $pages = { "/jobs/$id" => page_of($res), '/_lyn/live' => served($poll) };
    browser('the page shows the progress', $pages, "/jobs/$id", <<'JS');
const fetch_ = global.fetch;
global.fetch = (u, o) => fetch_(String(u).startsWith('/_lyn/live') ? '/_lyn/live' : u, o);
start();
await settle();
await until(() => $('#job').textContent !== 'queued 0%');
assert.strictEqual($('#job').textContent, 'completed 100%');
JS
};

subtest 'with a DBI handle, insert gives the new id and create the new row' => sub {
    plan skip_all => 'DBD::SQLite not installed' unless eval { require DBI; require DBD::SQLite; 1 };
    require Lyn::Db;
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
    $dbh->do('CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)');
    Lyn::Db->reset;
    Lyn::Db->connect('sqlite', dbh => $dbh);
    is(Lyn::Db->table('notes')->insert({ title => 'a' }), 1, 'the first id');
    is(Lyn::Db->table('notes')->insert({ title => 'b' }), 2, 'the second id');
    {
        package AlignNote;
        our @ISA = ('Lyn::Db::Model');
        sub table_name { 'notes' }
        sub fillable { qw(title) }
    }
    my $row = AlignNote->create({ title => 'c' });
    is_deeply([ @$row{qw(id title)} ], [ 3, 'c' ], 'create returns the new row');
    Lyn::Db->reset;
};

{
    # A DBI handle of another database: records the SQL, answers what it is told to
    package AlignFakeDbh;
    sub new ($class, $driver) { bless { Driver => { Name => $driver }, log => [], rows => [] }, $class }
    sub prepare ($self, $sql) { push @{ $self->{log} }, $sql; AlignFakeSth->new($self) }
    sub last_insert_id { 9 }
    package AlignFakeSth;
    sub new ($class, $dbh) { bless { dbh => $dbh, rows => [] }, $class }
    sub execute ($self, @p) { push @{ $self->{dbh}{binds} }, \@p; $self->{rows} = [ @{ $self->{dbh}{rows} } ]; 1 }
    sub fetchrow_hashref ($self) { shift @{ $self->{rows} } }
}

subtest 'MySQL/MariaDB and PostgreSQL through a DBI handle' => sub {
    require Lyn::Db;
    for my $case ([ mysql => '`notes`', 'table_schema = DATABASE()' ], [ MariaDB => '`notes`', 'table_schema = DATABASE()' ], [ Pg => '"notes"', 'pg_table_is_visible(c.oid)' ]) {
        my ($driver, $quoted, $schema) = @$case;
        my $dbh = AlignFakeDbh->new($driver);
        my $conn = Lyn::Db::Connection->new(driver => 'dbi', native => $dbh);
        is($conn->quote_ident('notes'), $quoted, "$driver: identifiers");
        is($conn->table('notes')->insert({ title => 'a' }), 9, "$driver: insert gives the new id");
        like($dbh->{log}[-1], qr/\AINSERT INTO \Q$quoted\E/, "$driver: quoted in SQL");
        $dbh->{rows} = [ { name => 'notes' } ];
        ok($conn->has_table('notes'), "$driver: has_table");
        like($dbh->{log}[-1], qr/information_schema\.tables WHERE table_name = \? AND .*\Q$schema\E/, "$driver: from information_schema");
        $dbh->{rows} = [ { name => 'id' }, { name => 'title' } ];
        is_deeply($conn->columns('notes'), [qw(id title)], "$driver: columns");
        like($dbh->{log}[-1], qr/information_schema\.columns .* ORDER BY ordinal_position/, "$driver: in their order");
        $dbh->{rows} = [];
        ok(!$conn->has_table('nope'), "$driver: no table");
    }
    my $sqlite = Lyn::Db::Connection->new(driver => 'dbi', native => AlignFakeDbh->new('SQLite'));
    is($sqlite->dialect, 'sqlite', 'DBD::SQLite is SQLite');
    $sqlite->has_table('x');
    like($sqlite->{native}{log}[-1], qr/sqlite_master/, 'and reads sqlite_master');
};

subtest 'a job that lynp queue:work runs shows its progress in the web process' => sub {
    require Lyn::Queue;
    require Lyn::Runtime::LiveHub;
    my $boot = <<'PL';
use feature 'signatures';
no warnings 'experimental::signatures';
use File::Basename qw(dirname);
use Lyn::Queue;
use Lyn::Runtime::LiveHub;
my $root = dirname(__FILE__);
Lyn::Queue->use_directory("$root/storage/queue");
Lyn::Runtime::LiveHub->global->use_directory("$root/storage/live");
Lyn::Queue->define('import', sub ($payload, $job) { $job->progress(40, 'Imported 2/5'); return 1; });
1;
PL
    my $page = <<'LYNP';
sub JobPage($id) {
    my $info = live("job:$id", job_progress($id));
    return (<p id="job">{defined($info) ? "$info->{status} $info->{percent}% $info->{message}" : 'none'}</p>);
}
LYNP
    my $dir = app_dir({ 'bootstrap.pl' => $boot, 'ui/pages/jobs/[id].lynp' => $page });
    Lyn::Runtime::LiveHub->reset;
    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    my $id = Lyn::Queue->dispatch('import', {});
    my $res = $app->handle(Lyn::Http::Request->new(path => "/jobs/$id"));
    like($res->body, qr{>(?:<!--[^>]*-->)?queued 0% Queued<}, 'queued');
    my ($grant) = $res->body =~ /"grant":"([^"]+)"/;
    my $cursor = Lyn::Runtime::LiveHub->global->cursor;

    my $out = `$^X -I$FindBin::Bin/../lib $FindBin::Bin/../bin/lynp queue:work $dir --once 2>&1`;
    like($out, qr/Processed 1 job/, 'the worker, another process, runs it') or diag $out;

    my $poll = $app->handle(Lyn::Http::Request->new(path => '/_lyn/live', query_string => "channels=job%3A$id&grants=$grant&since=$cursor"));
    my @ev = grep { $_->{channel} eq "job:$id" } @{ $JSON->decode($poll->body)->{events} };
    is_deeply([ map { "$_->{payload}{status} $_->{payload}{percent}" } @ev ], [ 'running 0', 'running 40', 'completed 100' ],
        "the web process's poll gets the worker's events") or diag $poll->body;
    like($app->handle(Lyn::Http::Request->new(path => "/jobs/$id"))->body, qr{>(?:<!--[^>]*-->)?completed 100% Imported 2/5<},
        'a new render reads the job file');
    Lyn::Runtime::LiveHub->reset;
    Lyn::Queue->reset;
};

subtest 'the live log keeps its last events when it rotates' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $a = Lyn::Runtime::LiveHub->new(max_events => 5)->use_directory($dir, max_bytes => 300);
    my $b = Lyn::Runtime::LiveHub->new(max_events => 5)->use_directory($dir, max_bytes => 300);
    my @id = map { $a->notify('c', { n => $_ })->{id} } 1 .. 20;
    is($b->cursor, $id[19], 'the other hub sees every id');
    is_deeply([ map { $_->{payload}{n} } @{ $b->since($id[14], ['c']) } ], [ 16 .. 20 ], 'and the last events');
    $b->notify('c', { n => 21 });
    is_deeply([ map { $_->{payload}{n} } @{ $a->since($id[18], ['c']) } ], [ 20, 21 ], 'both ways');
    ok(-s "$dir/events.log" < 1000, 'the log stays small');
    is((stat "$dir/events.log")[2] & 0777, 0600, 'owner-only');
};

sub cli (@argv) {
    require Lyn::Cli;
    open(my $out, '>', \my $buf) or die;
    my $old = select($out);
    my $code = eval { Lyn::Cli->run(@argv) } // "died: $@";
    select($old);
    close $out;
    return ($code, $buf // '');
}

subtest 'queue: unique keys, leases, failed jobs and retry' => sub {
    require Lyn::Queue;
    my $qdir = tempdir(CLEANUP => 1);
    my $q = Lyn::Queue::Manager->new(storage_dir => $qdir, lease => 30);
    my $other = Lyn::Queue::Manager->new(storage_dir => $qdir, lease => 30);
    my $runs = 0;
    $_->define('report', sub ($p, $job) { $runs++; die "boom\n" if $p->{fail}; return 1 }, max_attempts => 2) for $q, $other;

    my $a = $q->dispatch('report', {}, unique => 'daily');
    is($other->dispatch('report', {}, unique => 'daily'), $a, 'the same key, from another process: the same job');
    $q->work_next;
    isnt($q->dispatch('report', {}, unique => 'daily'), $a, 'once it ran, a new one');
    $q->work_next;

    # A worker that dies keeps its job "running": once its lease expires, another worker takes it
    my $b = $q->dispatch('report', {});
    $q->_reserve(time() + 1);
    is($q->progress($b)->{status}, 'running', 'reserved by a worker that then dies');
    is($other->work_next(now => time() + 10), undef, 'within the lease, nobody else takes it') or diag explain $other->stats;
    my $taken = $other->work_next(now => time() + 40);
    ok($taken && $taken->{id} eq $b && $taken->{status} eq 'completed', 'after it, another worker runs it');

    my $c = $q->dispatch('report', { fail => 1 });
    $q->work_next for 1 .. 2;
    $q->work_next(now => time() + 10) for 1 .. 2;
    is($q->progress($c)->{status}, 'failed', 'out of attempts: failed');
    my $root = app_dir({ 'bootstrap.pl' => "use Lyn::Queue;\nLyn::Queue->use_directory('$qdir');\n1;\n" });
    my ($code, $out) = cli('queue:status', $root);
    like($out, qr/failed 1/, 'queue:status');
    ($code, $out) = cli('queue:failed', $root);
    like($out, qr/\Q$c\E\s+report\s+2 attempt\(s\)\s+boom/, 'queue:failed');
    ($code, $out) = cli('queue:retry', 'all', $root);
    like($out, qr/Queued again: \Q$c\E/, 'queue:retry all');
    is($q->progress($c)->{status}, 'queued', 'queued again, in every process');
    Lyn::Queue->reset;
};

subtest 'schedule: without_overlapping, schedule:list' => sub {
    require Lyn::Schedule;
    require Lyn::Cache;
    Lyn::Schedule->reset;
    my @ran;
    Lyn::Schedule->every_minute('sync', sub { push @ran, 'sync'; Lyn::Schedule->run_due; }, without_overlapping => 1);
    Lyn::Schedule->daily_at('report', '02:30', sub { push @ran, 'report' });
    is_deeply(Lyn::Schedule->run_due, ['sync'], 'runs');
    is_deeply(\@ran, ['sync'], 'the run that started while it went on was skipped');
    ok(!defined Lyn::Cache->get('schedule:running:sync'), 'the lock is gone after it');
    my $t = Lyn::Schedule->next_run('30 2 * * *', 0);
    is((localtime $t)[2] . ':' . (localtime $t)[1], '2:30', 'next_run');
    my $root = app_dir({ 'bootstrap.pl' => "use Lyn::Schedule;\nLyn::Schedule->reset;\nLyn::Schedule->daily_at('report', '02:30', sub { 1 }, without_overlapping => 1);\n1;\n" });
    my ($code, $out) = cli('schedule:list', $root);
    like($out, qr/30 2 \* \* \*\s+report\s+next \d{4}-\d\d-\d\d 02:30  \(without overlapping\)/, 'schedule:list') or diag $out;
    Lyn::Schedule->reset;
};

subtest 'in a handler, $@->{status} and $@->{data} are the server error' => sub {
    my $page = <<'LYNP';
sub save_contact($draft = {}) {
    return validate($draft, { name => 'required' });
}

sub Index() {
    my $msg = state('-');
    return (<div>
        <button id="save" onClick={sub {
            eval { save_contact({}); };
            if ($@) { $msg = "$@->{status} $@->{data}{errors}{name} / " . $@->status . " / $@"; }
        }}>save</button>
        <p id="msg">{$msg}</p>
    </div>);
}
LYNP
    my $app = app_of('ui/pages/index.lynp' => $page);
    my $html = $app->handle(Lyn::Http::Request->new(path => '/'));
    my $rpc = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' },
        body => '{"fn":"save_contact","args":[{}]}'));
    is($rpc->status, 422, 'a validation error');
    browser('status and data in the handler', { '/' => page_of($html), '/_lyn/rpc' => served($rpc) }, '/', <<'JS');
start();
await settle();
$('#save').click();
await until(() => $('#msg').textContent !== '-');
assert.deepStrictEqual(errors, []);
assert.match($('#msg').textContent, /^422 name is required \/ 422 \/ .*required/);
JS
};

sub get ($app, $path, %o) {
    my ($p, $q) = split /\?/, $path, 2;
    return $app->handle(Lyn::Http::Request->new(method => 'GET', path => $p, query_string => $q // '', remote_addr => '9.9.9.9', %o));
}

subtest 'params(...): typed route, query and endpoint arguments' => sub {
    my $app = app_of(
        'ui/pages/users/[id].lynp' => <<'LYNP',
params(id => 'int', page => 'int', full => 'bool');
sub UserPage($id, $page = 1, $full = 0, $tab = 'posts') {
    return <p id="u">{"user " . ($id + 1) . " page $page full $full tab $tab"}</p>;
}
LYNP
        'ui/api/notes.lynp' => <<'LYNP',
route('/api/notes/:id', methods => ['GET']);
params(id => 'int', limit => 'int');
sub show_note($id, $limit = 10) {
    return { id => $id, limit => $limit, next => $id + 1 };
}

params(qty => 'int');
sub add_to_cart($sku, $qty) {
    return "$sku x" . ($qty * 2);
}
LYNP
        'ui/pages/index.lynp' => "sub Home() {\n    return (<p onClick={sub { add_to_cart('a', 1); }}>x</p>);\n}\n",
    );
    ok(ref $app, 'compiles') or return diag $app;
    like(get($app, '/users/41')->body, qr/user 42 page 1 full 0 tab posts/, 'a typed route parameter');
    like(get($app, '/users/41?page=3&full=yes&tab=likes')->body, qr/user 42 page 3 full 1 tab likes/, 'query parameters the page takes, typed');
    is(get($app, '/users/abc')->status, 404, 'a route parameter of another type: no such page');
    is(get($app, '/users/41?page=x')->status, 400, 'a query parameter of another type: 400');
    is_deeply($JSON->decode(get($app, '/api/notes/7?limit=3')->body), { id => 7, limit => 3, next => 8 }, 'endpoint: typed');
    is(get($app, '/api/notes/x')->status, 404, 'endpoint: a bad path part is 404');
    is(get($app, '/api/notes/7?limit=lots')->status, 400, 'endpoint: a bad query value is 400');
    is_deeply([ rpc($app, 'add_to_cart', [ 'a', '3' ]) ], [ 200, { ok => JSON::PP::true, result => 'a x6' } ], 'server function: typed');
    is((rpc($app, 'add_to_cart', [ 'a', 'many' ]))[0], 400, 'server function: a bad argument is 400');
    like(check_of('ui/a.lynp' => "params(nope => 'int');\nsub f(\$x) { 1 }\n")->{diagnostics}[0]{message}, qr/names nope, which f does not take/, 'a type for an argument the sub does not take');
    like(check_of('ui/a.lynp' => "params(x => 'date');\nsub f(\$x) { 1 }\n")->{diagnostics}[0]{message}, qr/int, num, bool, str/, 'an unknown type');
};

subtest 'middleware(...) on a page, a layout, an endpoint and a server function' => sub {
    my @log;
    Lyn::Http::App->define_middleware(
        audit => sub ($req, $next) { push @log, 'audit ' . $req->path; return $next->($req) },
        members => sub ($req, $next) { return $req->user ? $next->($req) : Lyn::Http::Response->json({ error => 'Members only' }, status => 403) },
    );
    my $app = app_of(
        'ui/pages/admin/layout.lynp' => "middleware('audit');\nsub AdminLayout(\$children) {\n    return (<main>{\$children}</main>);\n}\n",
        'ui/pages/admin/index.lynp' => "middleware('members');\nsub AdminHome() {\n    return (<p onClick={sub { secret(); }}>admin</p>);\n}\n",
        'ui/api/x.lynp' => "route('/api/x');\nmiddleware('audit', 'members');\nsub x(\$req) { return { ok => 1 }; }\n\nmiddleware('members');\nsub secret() { return 'shh'; }\n",
        'ui/pages/index.lynp' => "middleware('nope');\nsub Home() {\n    return (<p>home</p>);\n}\n",
    );
    is(get($app, '/admin')->status, 403, 'the page refuses a visitor');
    is_deeply(\@log, ['audit /admin'], "the layout's middleware runs first");
    is(get($app, '/admin', user => { id => 1 })->status, 200, 'and serves a member');
    @log = ();
    is(get($app, '/api/x')->status, 403, 'an endpoint');
    is_deeply(\@log, ['audit /api/x'], 'in order');
    my ($st, $body) = rpc($app, 'secret');
    is_deeply([ $st, $body->{error} ], [ 403, 'Members only' ], 'a server function, with the middleware status and error');
    is((rpc($app, 'secret', [], user => { id => 1 }))[0], 200, 'which a member may call');
    is(get($app, '/')->status, 500, 'an unknown middleware name fails closed');
    %Lyn::Http::App::NAMED_MIDDLEWARE = ();
};

subtest 'server context: a value per request, server_only, allow, strict' => sub {
    require Lyn::Context;
    Lyn::Context->reset;
    Lyn::Context->define('plan', resolve => sub ($req, $user) { $user ? 'GOLD-PLAN' : 'FREE-PLAN' }, allow => ['billing']);
    Lyn::Context->define('tenant', default => 'TENANT-7', server_only => 1);
    my $page = <<'LYNP';
sub Index() {
    my $plan   = context('plan', 'none');
    my $tenant = context('tenant', 'none');
    my $theme  = context('theme', 'light');
    my $n = state(0);
    return (<p onClick={sub { $n++; }}>{$plan} {$tenant} {$theme} {$n}</p>);
}
LYNP
    my $app = app_of('ui/pages/index.lynp' => $page);
    $app->middleware(dark => sub ($req, $next) { Lyn::Context->set('theme', 'DARK-THEME'); $next->($req) });
    my $html = get($app, '/')->body;
    like($html =~ s/<!--.*?-->//gr, qr/FREE-PLAN TENANT-7 light/, 'the server renders the resolved and default values');
    unlike($html =~ s/<p[^>]*>.*?<\/p>//sr, qr/TENANT-7|FREE-PLAN/, 'server_only, and a user allow refuses: not in the page state');
    $html = get($app, '/', user => { id => 1, roles => ['billing'] })->body;
    like($html, qr/GOLD-PLAN/, 'per request: resolved for the user');
    like($html =~ s/<p[^>]*>.*?<\/p>//sr, qr/GOLD-PLAN/, 'allowed: in the state');
    unlike($html =~ s/<p[^>]*>.*?<\/p>//sr, qr/TENANT-7/, 'server_only never');

    my $app2 = app_of('ui/pages/index.lynp' => "middleware('dark');\n$page");
    $app2->middleware(dark => sub ($req, $next) { Lyn::Context->set('theme', 'DARK-THEME'); $next->($req) });
    like(get($app2, '/')->body, qr/DARK-THEME/, 'Lyn::Context->set in a middleware');
    unlike(get($app, '/')->body, qr/DARK-THEME/, 'for that request only');

    Lyn::Context->strict(1);
    {
        local $SIG{__WARN__} = sub {};
        open(my $save, '>&', \*STDERR); open(STDERR, '>', '/dev/null');
        my $res = get($app, '/');
        open(STDERR, '>&', $save);
        is($res->status, 500, 'strict: an undefined key is an error');
    }
    like(eval { Lyn::Runtime::ContextStore->new->get('theme'); 1 } ? '' : $@, qr/context\('theme'\) is not defined/, 'which says so');
    Lyn::Context->reset;
};

subtest 'storage: signed, expiring links to local files' => sub {
    require Lyn::Storage;
    my $root = tempdir(CLEANUP => 1);
    my $disk = Lyn::Storage->register('private', Lyn::Storage::LocalDisk->new(root => $root));
    $disk->put('invoices/7.pdf', '%PDF-1.4 seven');
    $disk->put('x.html', '<script>alert(1)</script>');
    my $app = app_of('ui/pages/index.lynp' => "sub Home() {\n    return (<p>x</p>);\n}\n");
    my $url = $disk->signed_url('invoices/7.pdf', expires => 60, name => 'Invoice 7.pdf');
    like($url, qr{\A/_lyn/files/[^/?]+\z}, 'a link');
    my $res = get($app, $url);
    is($res->status, 200, 'served');
    is($res->body, '%PDF-1.4 seven', 'the file');
    is($res->header('Content-Type'), 'application/pdf', 'its type');
    is($res->header('Content-Disposition'), 'attachment; filename="Invoice 7.pdf"', 'downloaded, with its name');
    is(get($app, $url . 'x')->status, 404, 'a changed link: 404');
    (my $other = $url) =~ s/\.[^.]+\z/.0000/;
    is(get($app, $other)->status, 404, 'a forged signature: 404');
    is(get($app, $disk->signed_url('x.html', inline => 1))->header('Content-Disposition'), 'attachment; filename="x.html"', 'HTML is never inline');
    is(get($app, $disk->signed_url('invoices/7.pdf', inline => 1))->header('Content-Disposition'), 'inline; filename="7.pdf"', 'inline => 1');
    my $old = $disk->signed_url('invoices/7.pdf', expires => 1);
    sleep 2;
    is(get($app, $old)->status, 404, 'an expired link: 404');
    ok(!eval { Lyn::Storage::LocalDisk->new(root => $root)->signed_url('a'); 1 }, 'an unregistered disk has no links');
    ok(!eval { $disk->signed_url('../etc/passwd'); 1 }, 'no path outside the disk');
    Lyn::Storage->reset;
};

subtest 'query builder: joins, or_where, null checks, group by, pluck, aggregates, upsert' => sub {
    require Lyn::Db;
    my @drivers = ([ 'sqlite3 CLI', sub { Lyn::Db->connect(tempdir(CLEANUP => 1) . '/q.db') } ]);
    push @drivers, [ 'DBD::SQLite', sub { Lyn::Db->connect('sqlite', dbh => DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, AutoCommit => 1 })) } ]
        if eval { require DBI; require DBD::SQLite; 1 };
    for my $d (@drivers) {
        my ($label, $connect) = @$d;
        Lyn::Db->reset;
        my $db = $connect->();
        $db->execute('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT UNIQUE)');
        $db->execute('CREATE TABLE notes (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, words INTEGER, done_at TEXT)');
        Lyn::Db->table('users')->insert({ id => $_->[0], name => $_->[1], email => $_->[2] }) for [1, 'Ada', 'ada@x.io'], [2, 'Bob', 'bob@x.io'];
        Lyn::Db->table('notes')->insert($_) for
            { user_id => 1, title => 'a', words => 10, done_at => '2026-01-01' },
            { user_id => 1, title => 'b', words => 20 },
            { user_id => 2, title => 'c', words => 5 };
        my $rows = Lyn::Db->table('notes')->select('notes.title', 'users.name AS author')
            ->join('users', 'notes.user_id', '=', 'users.id')->where('users.name', 'Ada')->order_by('notes.title')->get;
        is_deeply([ map { "$_->{title}:$_->{author}" } @$rows ], [ 'a:Ada', 'b:Ada' ], "$label: join, qualified columns, alias");
        is(Lyn::Db->table('notes')->left_join('users', 'notes.user_id', '=', 'users.id')->where('users.name', 'Bob')->count, 1, "$label: left_join, count");
        is_deeply(Lyn::Db->table('notes')->where('title', 'a')->or_where('title', 'c')->order_by('id')->pluck('title'), [ 'a', 'c' ], "$label: or_where, pluck");
        is_deeply(Lyn::Db->table('notes')->where_null('done_at')->pluck('title', 'id'), { 2 => 'b', 3 => 'c' }, "$label: where_null, pluck by key");
        is(Lyn::Db->table('notes')->where_not_null('done_at')->count, 1, "$label: where_not_null");
        my $per = Lyn::Db->table('notes')->select('user_id', 'COUNT(*) AS n', 'SUM(words) AS total')->group_by('user_id')
            ->having('COUNT(*)', '>', 1)->get;
        is_deeply([ map { "$_->{user_id}:$_->{n}:$_->{total}" } @$per ], [ '1:2:30' ], "$label: group_by, having, aggregates in select");
        is(Lyn::Db->table('notes')->select('user_id')->group_by('user_id')->count, 2, "$label: count of groups");
        is(Lyn::Db->table('notes')->sum('words'), 35, "$label: sum");
        is(Lyn::Db->table('notes')->where('user_id', 1)->max('words'), 20, "$label: max");
        is(Lyn::Db->table('notes')->avg('words') + 0, 35 / 3, "$label: avg");
        Lyn::Db->table('users')->upsert([ { email => 'ada@x.io', name => 'Ada L.' }, { email => 'cy@x.io', name => 'Cy' } ], unique_by => ['email']);
        is_deeply(Lyn::Db->table('users')->order_by('email')->pluck('name'), [ 'Ada L.', 'Bob', 'Cy' ], "$label: upsert updates and inserts");
        Lyn::Db->table('notes')->where('id', 1)->or_where('id', 3)->update({ words => 0 });
        is(Lyn::Db->table('notes')->sum('words'), 20, "$label: update with or_where");
    }
    my $my = Lyn::Db::Connection->new(driver => 'dbi', native => AlignFakeDbh->new('mysql'));
    $my->table('users')->upsert({ email => 'a', name => 'b' }, unique_by => ['email']);
    like($my->{native}{log}[-1], qr/ON DUPLICATE KEY UPDATE `name` = VALUES\(`name`\)/, 'MySQL upsert');
    Lyn::Db->reset;
};

# A loopback SMTP server on $port that offers STARTTLS (with $cert/$key) and AUTH PLAIN LOGIN, for $n sessions.
# Writes each session's commands and message to $log.
sub smtp_server ($port, $n, $log, $cert, $key) {
    require IO::Socket::INET;
    my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Proto => 'tcp', Listen => 4, ReuseAddr => 1)
        or return;
    my $pid = fork() // die "fork: $!";
    if ($pid) { close $srv; return $pid; }
    open(my $out, '>>', $log) or exit 1;
    $out->autoflush(1);
    for (1 .. $n) {
        my $c = $srv->accept or last;
        my $tls = 0;
        print $c "220 mock ESMTP\r\n";
        while (my $line = <$c>) {
            print $out "C: $line";
            if ($line =~ /\AEHLO/) {
                print $c "250-mock\r\n" . ($tls ? '' : "250-STARTTLS\r\n") . "250 AUTH PLAIN LOGIN\r\n";
                print $out "TLS: $tls\n";
            } elsif ($line =~ /\ASTARTTLS/) {
                print $c "220 go\r\n";
                require IO::Socket::SSL;
                IO::Socket::SSL->start_SSL($c, SSL_server => 1, SSL_cert_file => $cert, SSL_key_file => $key) or last;
                $tls = 1;
            } elsif ($line =~ /\AAUTH PLAIN (\S+)/) {
                require MIME::Base64;
                print $out 'AUTH: ' . (MIME::Base64::decode_base64($1) =~ s/\0/|/gr) . "\n";
                print $c "235 ok\r\n";
            } elsif ($line =~ /\ADATA/) {
                print $c "354 go\r\n";
                while (my $dl = <$c>) { last if $dl eq ".\r\n"; print $out "D: $dl"; }
                print $c "250 queued\r\n";
            } elsif ($line =~ /\AQUIT/) {
                print $c "221 bye\r\n";
                last;
            } else {
                print $c "250 ok\r\n";
            }
        }
        close $c;
    }
    exit 0;
}

subtest 'mail: STARTTLS, AUTH, text and HTML, attachments, queue => 1' => sub {
    require Lyn::Mail;
    my $dir = tempdir(CLEANUP => 1);
    my ($cert, $key) = ("$dir/cert.pem", "$dir/key.pem");
    # (settings of its own: an openssl built for another folder doesn't find the system's)
    open(my $conf, '>', "$dir/openssl.cnf") or die $!;
    print $conf "[req]\ndistinguished_name = dn\nx509_extensions = ext\nprompt = no\n[dn]\nCN = 127.0.0.1\n[ext]\nsubjectAltName = IP:127.0.0.1\nbasicConstraints = critical, CA:TRUE\n";
    close $conf;
    my $skip = sub ($why) { diag "STARTTLS isn't tested: $why"; plan skip_all => $why };
    my $said = `openssl req -x509 -newkey rsa:2048 -nodes -keyout '$key' -out '$cert' -days 1 -config '$dir/openssl.cnf' 2>&1`;
    $skip->('openssl made no certificate: ' . substr($said // '', -600)) if $? != 0;
    eval { require IO::Socket::SSL; 1 } or $skip->("IO::Socket::SSL doesn't load: $@");
    my $log = "$dir/smtp.log";
    my $pid = smtp_server(4741, 2, $log, $cert, $key) or $skip->('port 4741 is taken');
    my $smtp = Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => 4741, encryption => 'starttls', ca_file => $cert,
        username => 'ada', password => 's3cret');
    Lyn::Mail->use_driver($smtp);
    ok(eval { Lyn::Mail->deliver(to => 'b@example.com', from => 'a@example.com', subject => 'Hi', text => 'Plain body',
        html => '<p>HTML body</p>', headers => { 'Reply-To' => 'help@example.com', Bcc => 'x@y.z' },
        attachments => [ { filename => "r\"e\nport.csv", content => "a,b\n1,2\n", type => 'text/csv' } ]); 1 }, 'delivered') or diag $@;

    # queued: the message is a job; a worker sends it
    require Lyn::Queue;
    Lyn::Queue->reset;
    my $msg = Lyn::Mail->deliver(to => 'c@example.com', from => 'a@example.com', subject => 'Later', text => 'Queued body', queue => 1);
    ok($msg->{job_id}, 'queue => 1 dispatches a job');
    is(Lyn::Queue->work_next->{status}, 'completed', 'the worker sends it');
    waitpid($pid, 0);
    my $got = do { open my $fh, '<', $log or die; local $/; <$fh> };
    like($got, qr/C: STARTTLS\r\n.*TLS: 1/s, 'STARTTLS, then EHLO again on the encrypted connection');
    like($got, qr/AUTH: \|ada\|s3cret/, 'AUTH PLAIN, after it');
    unlike($got, qr/TLS: 0\n(?:(?!TLS: 1).)*AUTH:/s, 'never AUTH in clear');
    like($got, qr{D: Content-Type: multipart/mixed; boundary="([^"]+)".*D: Content-Type: multipart/alternative.*D: Content-Type: text/plain; charset=utf-8\r\n.*Plain body.*D: Content-Type: text/html; charset=utf-8\r\n.*HTML body}s, 'multipart: text and HTML');
    like($got, qr{D: Content-Type: text/csv; name="r_e_port.csv"\r\nD: Content-Transfer-Encoding: base64\r\nD: Content-Disposition: attachment; filename="r_e_port.csv"\r\nD: \r\nD: YSxiCjEsMgo=}, 'an attachment, its name made safe');
    like($got, qr/D: Reply-To: help\@example.com/, 'extra headers');
    unlike($got, qr/D: Bcc:/, 'but not Bcc');
    like($got, qr/D: Subject: Later.*Queued body/s, 'the queued message');

    my $remote = Lyn::Mail::SmtpDriver->new(host => '10.0.0.9', port => 25, username => 'u', password => 'p');
    like(eval { $remote->_auth(undef, { AUTH => 'PLAIN' }); 1 } ? '' : $@, qr/AUTH needs encryption/, 'no password in clear to another host');
    is(Lyn::Mail::SmtpDriver->new(port => 587)->{encryption}, 'starttls', 'port 587: STARTTLS');
    is(Lyn::Mail::SmtpDriver->new(port => 465)->{encryption}, 'tls', 'port 465: TLS');
    Lyn::Mail->reset;
    Lyn::Queue->reset;
};

# What the SMTP driver says to a server here that answers EHLO with $caps and a command with $answers{its first word}
# (else 250), without TLS: (the error or '', everything the server read)
sub smtp_talk ($caps, $answers, $message, %opts) {
    require IO::Socket::INET;
    require Lyn::Mail;
    my $log = File::Temp->new;
    my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1) or die "listen: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        alarm 20;
        my $c = $srv->accept or POSIX::_exit(1);
        print $c "220 mock\r\n";
        while (my $line = <$c>) {
            print $log $line;
            my ($word) = $line =~ /\A(\w+)/;
            if ($line =~ /\AEHLO/) { print $c join('', map { "250-$_\r\n" } 'mock', @$caps) . "250 HELP\r\n" }
            elsif ($line =~ /\ADATA/) {
                print $c "354 go\r\n";
                while (my $d = <$c>) { print $log $d; last if $d eq ".\r\n" }
                print $c "250 queued\r\n";
            }
            else { print $c shift(@{ $answers->{ $word // '' } // [] }) // '250 ok', "\r\n" }
        }
        close $log;
        POSIX::_exit(0);
    }
    my $port = $srv->sockport;
    close $srv;
    my $ok = eval { Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => $port, %opts)->deliver($message); 1 };
    my $error = $ok ? '' : $@;
    waitpid($pid, 0);
    return ($error, do { open my $fh, '<:raw', "$log" or die $!; local $/; <$fh> // '' });
}

subtest 'mail: signing in, attachments and refusals, on a plain connection to this computer' => sub {
    my $dir  = tempdir(CLEANUP => 1);
    my @from = (from => 'a@example.com', to => [ 'b@example.com', 'c@example.com' ]);
    my @user = (username => "Zo\x{eb}\x{416}", password => "p\x{e4}\x{416}");
    my $b64  = sub ($text) { require MIME::Base64; utf8::encode($text); return MIME::Base64::encode_base64($text, '') };

    my ($error, $got) = smtp_talk(['AUTH PLAIN LOGIN'], { AUTH => ['235 ok'] }, { @from, text => 'x' }, @user);
    is($error, '', 'AUTH PLAIN');
    like($got, qr/^AUTH PLAIN \Q${\ $b64->("\0$user[1]\0$user[3]")}\E\r$/m, 'name and password, as UTF-8');
    like($got, qr/^RCPT TO:<b\@example\.com>\r\nRCPT TO:<c\@example\.com>\r$/m, 'every recipient');

    ($error, $got) = smtp_talk(['AUTH LOGIN'], { AUTH => ['334 VXNlcm5hbWU6'], $b64->($user[1]) =~ /\A(\w+)/ => ['334 UGFzc3dvcmQ6'],
        $b64->($user[3]) =~ /\A(\w+)/ => ['235 ok'] }, { @from, text => 'x' }, @user);
    is($error, '', 'AUTH LOGIN, where the server has no PLAIN');
    like($got, qr/^AUTH LOGIN\r\n\Q${\ $b64->($user[1])}\E\r\n\Q${\ $b64->($user[3])}\E\r\nMAIL FROM/m, 'one after the other');

    for my $case ([ ['AUTH PLAIN'], { AUTH => ['535 no'] }, qr/SMTP error: 535 no/, 'a wrong password' ], [ [], {}, qr/offers no AUTH/, 'a server without AUTH' ],
        [ ['AUTH CRAM-MD5'], {}, qr/no AUTH mechanism Lyn speaks .*CRAM-MD5/, 'only other ways to sign in' ]) {
        ($error, $got) = smtp_talk($case->[0], $case->[1], { @from, text => 'x' }, @user);
        like($error, $case->[2], $case->[3]);
        unlike($got, qr/MAIL FROM/, '... sends nothing');
    }
    ($error) = smtp_talk([], { RCPT => [ '250 ok', '550 nobody here' ] }, { @from, text => 'x' });
    like($error, qr/SMTP error: 550 nobody here/, 'a recipient the server refuses');

    # Text and HTML, and files: bytes as they are, names and types that are safe in a header
    open(my $fh, '>:raw', "$dir/pic.png") or die $!;
    print $fh "\x89PNG\r\n\0\xff";
    close $fh;
    ($error, $got) = smtp_talk([], {}, { @from, subject => "Gr\x{fc}\x{416}", text => "Hi\n.\nbye", html => '<p>Hi</p>', headers => { 'Reply-To' => "h\@example.com\r\nBcc: x\@y.z", 'Bad Name' => 1, Bcc => 'x@y.z' },
        attachments => [ { path => "$dir/pic.png", type => 'image/png' }, { filename => "a\"\r\nX: 1.txt", content => "\x{416}", type => "text/x\r\nX: 1" }, 'junk', {} ] });
    is($error, '', 'text, HTML and attachments');
    like($got, qr{Content-Type: image/png; name="pic\.png"\r\n.*?\r\n\r\n\Q${\ MIME::Base64::encode_base64("\x89PNG\r\n\0\xff", '')}\E\r\n}s, 'a file, by its own name');
    like($got, qr{Content-Type: application/octet-stream; name="a_X_ 1\.txt"\r\n.*?\r\n\r\n0JY=\r\n}s, 'a name and a type that would add headers');
    like($got, qr{name="attachment"}, 'one without a name');
    like($got, qr{Content-Type: multipart/mixed; .*Content-Type: multipart/alternative; .*Hi\r\n\.\.\r\nbye.*<p>Hi</p>}s, 'both texts; a line with a dot alone doesn\'t end the mail');
    unlike($got, qr/^(?:Bcc|X|Bad Name):/m, 'no other headers');

    ($error) = smtp_talk([], {}, { @from, text => 'x', attachments => [ { path => "$dir/none.pdf" } ] });
    like($error, qr/\AMail attachment \Q$dir\E\/none\.pdf: No such file/, 'a file that isn\'t there');

    # Queued: the file is read when the mail is written, not when it is sent
    require Lyn::Queue;
    Lyn::Queue->reset;
    my $sent = Lyn::Mail->use_driver(Lyn::Mail::ArrayDriver->new)->sent;
    Lyn::Mail->deliver(@from, text => 'x', queue => 1, attachments => [ { path => "$dir/pic.png", filename => 'p.png' } ]);
    unlink "$dir/pic.png";
    is(Lyn::Queue->work_next->{status}, 'completed', 'a queued mail with a file that is gone by then');
    is_deeply($sent->[0]{attachments}, [ { filename => 'p.png', content => "\x89PNG\r\n\0\xff" } ], '... has its bytes');
    Lyn::Mail->reset;
    Lyn::Queue->reset;

    like(eval { Lyn::Mail::SmtpDriver->new(encryption => 'ssl'); 1 } ? '' : $@, qr/encryption must be starttls, tls or none/, 'an encryption there isn\'t');
    ($error, $got) = smtp_talk([], {}, { @from, text => 'x' }, encryption => 'starttls') if eval { require IO::Socket::SSL; 1 };
    like($error, qr/does not offer STARTTLS/, 'a server without STARTTLS gets no mail in clear') if $INC{'IO/Socket/SSL.pm'};
};

subtest 'mail: TLS is optional, loaded only when asked for' => sub {
    my $run = sub ($code) {
        open(my $fh, '-|', $^X, (map { "-I$_" } "$FindBin::Bin/../lib"), '-MLyn::Mail', '-e', $code) or die $!;
        local $/;
        my $out = <$fh> // '';
        close $fh;
        return $out;
    };
    my $hide = q{BEGIN { unshift @INC, sub { die "hidden\n" if $_[1] eq 'IO/Socket/SSL.pm'; return } } };
    my $send = q{my $ok = eval { Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => 1, encryption => '%s')->deliver({ to => 'a@x.io', from => 'b@x.io', text => 'x' }); 1 }; print $@; };
    my $loaded = q{print $INC{'IO/Socket/SSL.pm'} ? ' LOADED' : ' not loaded';};
    like($run->($hide . sprintf($send, $_)), qr/encryption => '$_' needs IO::Socket::SSL \(cpanm IO::Socket::SSL\)/, "$_ without it: a clear error")
        for qw(starttls tls);
    like($run->(sprintf($send, 'none') . $loaded), qr/(?:connect failed|SMTP error).* not loaded\z/s, 'a plain connection never loads it');
};

# A DBI handle to a new SQLite database, or undef without DBD::SQLite
sub sqlite_dbh () {
    return eval { require DBI; require DBD::SQLite; DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 }) };
}

my $CREATE_NOTES = <<'PL';
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
return {
    up => sub ($schema, $db) {
        $schema->create('users', sub ($t) { $t->id; $t->string('name'); $t->string('password')->nullable; });
        $schema->create('notes', sub ($t) {
            $t->id;
            $t->foreign_id('user_id')->constrained->cascade_on_delete;
            $t->string('title', 140)->default("it's");
            $t->string('code')->unique->nullable;
            $t->boolean('done')->default(0);
            $t->timestamps;
            $t->index('user_id', 'done');
        });
    },
    down => sub ($schema, $db) { $schema->drop('notes'); $schema->drop('users') },
};
PL
my $ADD_TAGS = q{return { up => "CREATE TABLE tags (name TEXT); -- a; b\nINSERT INTO users (name) VALUES ('x;y');", down => 'DROP TABLE tags;' };};

subtest 'migrations: files, schema builder, batches, rollback' => sub {
    require Lyn::Db;
    for my $driver ('sqlite3 CLI', 'DBI') {
        my $dir = app_dir({ 'm/001_create_notes.pl' => $CREATE_NOTES });
        my $dbh = $driver eq 'DBI' ? sqlite_dbh() : undef;
        if ($driver eq 'DBI' && !$dbh) { note 'no DBD::SQLite'; next }
        my $db = Lyn::Db->connect($dbh ? ':dbi:' : "$dir/app.db", $dbh ? (dbh => $dbh) : ());
        # a table of an older Lyn: no batch column
        $db->execute('CREATE TABLE _lyn_migrations (name VARCHAR(255) PRIMARY KEY, applied_at VARCHAR(32) NOT NULL);');
        $db->execute("INSERT INTO _lyn_migrations (name, applied_at) VALUES ('000_old', '2026-01-01');");
        my $m = Lyn::Db::Migrator->new;
        is_deeply($m->migrate("$dir/m"), ['001_create_notes'], "$driver: runs the file");
        is_deeply($m->migrate("$dir/m"), [], "$driver: once");
        is_deeply($db->columns('notes'), [qw(id user_id title code done created_at updated_at)], "$driver: the columns");
        my $uid = Lyn::Db->table('users')->insert({ name => 'Ada' });
        Lyn::Db->table('notes')->insert({ user_id => $uid, code => 'a' });
        is(Lyn::Db->table('notes')->first->{title}, "it's", "$driver: a default, quoted");
        ok(!eval { Lyn::Db->table('notes')->insert({ user_id => $uid, code => 'a' }); 1 }, "$driver: unique");

        open my $fh, '>', "$dir/m/002_add_tags.pl" or die $!;
        print $fh $ADD_TAGS;
        close $fh;
        is_deeply([ map { "$_->{name} " . ($_->{batch} // '-') } @{ $m->status("$dir/m") } ],
            [ '001_create_notes 2', '002_add_tags -', '000_old 1' ], "$driver: status");
        is_deeply($m->migrate("$dir/m"), ['002_add_tags'], "$driver: the new one");
        is(Lyn::Db->table('users')->where('name', 'x;y')->count, 1, "$driver: every statement of an SQL step, strings and comments kept whole");
        is_deeply($m->rollback("$dir/m"), ['002_add_tags'], "$driver: rollback undoes the last batch");
        ok(!$db->has_table('tags'), "$driver: its table is gone");
        is_deeply($m->rollback("$dir/m"), ['001_create_notes'], "$driver: then the one before");
        ok(!$db->has_table('notes'), "$driver: the table is gone");
        like(eval { $m->rollback("$dir/m"); 1 } ? '' : $@, qr/Cannot roll back 000_old: its file is gone/, "$driver: no file, no rollback");

        Lyn::Db::Schema->new->create('t', sub ($t) { $t->id });
        Lyn::Db::Schema->new->table('t', sub ($t) { $t->string('slug')->unique->nullable; $t->foreign_id('user_id')->nullable; });
        is_deeply($db->columns('t'), [qw(id slug user_id)], "$driver: adds columns, a unique one too");

        if ($dbh) {
            my $bad = sub ($s, $c) { $s->create('half', sub ($t) { $t->id }); die "no\n" };
            like(eval { $m->run([ [ 'bad', $bad ] ]); 1 } ? '' : $@, qr/Migration bad failed: no/, 'DBI: a failed step');
            ok(!$db->has_table('half'), 'DBI: is undone whole');
        }
        open $fh, '>', "$dir/m/003_wrong.pl" or die $!;
        print $fh "'CREATE TABLE x (id)';";
        close $fh;
        like(eval { $m->migrate("$dir/m"); 1 } ? '' : $@, qr/Migration 003_wrong.pl must end with: return \{ up/, "$driver: a file that returns something else");
    }
    is_deeply([ Lyn::Db::Migrator::_statements("CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE a SET b = ';'; DELETE FROM c; END; SELECT 1;\n-- end;\n") ],
        [ "CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE a SET b = ';'; DELETE FROM c; END", ' SELECT 1' ], 'a trigger is one statement');
    Lyn::Db->reset;
};

{
    package FakeDbh;
    sub new { my ($class, $name) = @_; return bless { Driver => { Name => $name }, AutoCommit => 1, sql => [] }, $class }
    sub prepare { my ($self, $sql) = @_; push @{ $self->{sql} }, $sql; return bless {}, 'FakeSth' }
    package FakeSth;
    sub execute { 1 }
    sub fetchrow_hashref { undef }
}

subtest 'schema builder: types by database' => sub {
    my %want = (
        Pg    => [ 'BIGSERIAL PRIMARY KEY', 'BOOLEAN NOT NULL DEFAULT FALSE', 'JSONB', '"zip" VARCHAR(255) NOT NULL DEFAULT \'007\'' ],
        mysql => [ 'BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY', 'TINYINT(1) NOT NULL DEFAULT 0', 'JSON', '`zip` VARCHAR(255)' ],
    );
    for my $name (sort keys %want) {
        my $dbh = FakeDbh->new($name);
        Lyn::Db->connect(':dbi:', dbh => $dbh);
        Lyn::Db::Schema->new->create('notes', sub ($t) { $t->id; $t->boolean('done')->default(0); $t->json('meta')->nullable; $t->string('zip')->default('007'); });
        my $sql = join "\n", @{ $dbh->{sql} };
        like($sql, qr/\Q$_\E/, "$name: $_") for @{ $want{$name} };
    }
    Lyn::Db->reset;
};

subtest 'lynp migrate, migrate:status, migrate:rollback, make:migration, make:model' => sub {
    my $dir = app_dir({ 'ui/pages/index.lynp' => "sub Home() { return <p>hi</p>; }\n",
        'bootstrap.pl' => "use File::Basename qw(dirname);\nuse Lyn::Db;\nmy \$root = dirname(__FILE__);\nLyn::Db->register(sub { Lyn::Db->connect(\"\$root/storage/app.sqlite3\") });\n1;\n" });
    my $lynp = sub (@args) {
        open(my $fh, '-|', $^X, "-I$FindBin::Bin/../lib", '-MLyn::Cli', '-e', 'open STDERR, ">&STDOUT"; exit Lyn::Cli->run(@ARGV)', @args) or die $!;
        local $/;
        my $out = <$fh> // '';
        close $fh;
        return ($out, $? >> 8);
    };
    my ($out, $rc) = $lynp->('make:model', 'BlogPost', $dir, '--migration');
    is($rc, 0, 'make:model') or diag $out;
    like($out, qr{lib/BlogPost\.pm.*database/migrations/\d{4}_\d\d_\d\d_\d{6}_create_blog_posts\.pl}s, 'the model and its migration');
    like(($lynp->('migrate:status', $dir))[0], qr/pending\s+\S+_create_blog_posts/, 'pending');
    ($out, $rc) = $lynp->('migrate', $dir);
    like($out, qr/Migrated: \S+_create_blog_posts/, 'migrate') or diag $out;
    like(($lynp->('migrate', $dir))[0], qr/Nothing to migrate/, 'nothing left');
    like(($lynp->('migrate:status', $dir))[0], qr/batch 1\s+\S+_create_blog_posts/, 'ran');
    {
        local @INC = ("$dir/lib", @INC);
        Lyn::Db->connect("$dir/storage/app.sqlite3");
        require BlogPost;
        is(BlogPost->create({ title => 'Hi' })->{title}, 'Hi', 'the generated model works on the generated table');
        Lyn::Db->reset;
    }
    like(($lynp->('make:model', 'BlogPost', $dir))[0], qr/exists already/, 'a model is not overwritten');
    $lynp->('make:migration', 'add_slug_to_blog_posts', $dir);
    like(($lynp->('migrate', $dir))[0], qr/Migrated: \S+_add_slug_to_blog_posts/, 'add_x_to_y adds a column');
    like(($lynp->('migrate:rollback', $dir, '--steps=2'))[0], qr/Rolled back: \S+_add_slug.*Rolled back: \S+_create_blog/s, 'rollback --steps=2, newest first');
    (undef, $rc) = $lynp->('make:migration', '../evil', $dir);
    is($rc, 1, 'a name that is a path is refused');
    ($out, $rc) = $lynp->('migrate', app_dir({ 'ui/pages/index.lynp' => "sub Home() { return <p>hi</p>; }\n" }));
    is($rc, 1, 'no database');
    like($out, qr/no database: set \"database\" in lyn\.json .*or connect one in app\/boot\.pl/, 'says what to do');
};

{
    package Al::User;    our @ISA = ('Lyn::Db::Model');
    sub table_name { 'users' }
    sub fillable   { qw(name) }
    sub hidden     { qw(password) }
    sub relations  { { notes => [ has_many => 'Al::Note', foreign_key => 'user_id' ], first_note => [ has_one => 'Al::Note', foreign_key => 'user_id' ] } }
    package Al::Note;    our @ISA = ('Lyn::Db::Model');
    sub table_name { 'notes' }
    sub relations  { { user => [ belongs_to => 'Al::User' ], comments => [ has_many => 'Al::Comment' ] } }
    sub _snake     { 'note' }
    package Al::Comment; our @ISA = ('Lyn::Db::Model');
    sub table_name { 'comments' }
    sub relations  { { author => [ belongs_to => 'Al::User', foreign_key => 'user_id' ] } }
}

subtest 'models: relations, eager loading, hidden columns' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $db = Lyn::Db->connect("$dir/app.db");
    $db->execute($_) for 'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, password TEXT);',
        'CREATE TABLE notes (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT);',
        'CREATE TABLE comments (id INTEGER PRIMARY KEY, note_id INTEGER, user_id INTEGER, body TEXT);',
        "INSERT INTO users VALUES (1, 'Ada', 'h1'), (2, 'Bo', 'h2');",
        "INSERT INTO notes VALUES (1, 1, 'a'), (2, 2, 'b'), (3, NULL, 'c');",
        "INSERT INTO comments VALUES (1, 1, 2, 'x'), (2, 1, 1, 'y');";
    my $queries = 0;
    no warnings 'redefine';
    my $orig = \&Lyn::Db::Connection::query;
    local *Lyn::Db::Connection::query = sub { $queries++; $orig->(@_) };
    my $notes = Al::Note->with('user', 'comments.author')->order_by('id')->get;
    is($queries, 4, 'one query per relation, not per row');
    is_deeply([ map { $_->{user} } @$notes ], [ { id => 1, name => 'Ada' }, { id => 2, name => 'Bo' }, undef ], 'belongs_to, without the hidden columns');
    is_deeply([ map { scalar @{ $_->{comments} } } @$notes ], [ 2, 0, 0 ], 'has_many: a list, empty when there are none');
    is_deeply([ map { $_->{author}{name} } @{ $notes->[0]{comments} } ], [ 'Bo', 'Ada' ], 'a relation of a relation');
    is(Al::User->with('first_note')->where('id', 2)->first->{first_note}{title}, 'b', 'has_one');
    is(Al::Note->related($notes->[0], 'comments')->where('body', 'y')->first->{id}, 2, 'related: a query');
    is_deeply(Al::Note->related($notes->[2], 'user')->get, [], 'related to nothing');
    is_deeply(Al::User->visible(Al::User->find(1)), { id => 1, name => 'Ada' }, 'visible');
    like(eval { Al::Note->with('nope')->get; 1 } ? '' : $@, qr/Al::Note has no relation 'nope'/, 'an unknown relation');
    like(eval { Al::Note->query->select('title')->with('user')->get; 1 } ? '' : $@, qr/select 'user_id' too/, 'a missing key column');
    Lyn::Db->reset;
};

subtest 'sign-in helper and Bearer tokens' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $db = Lyn::Db->connect("$dir/app.db");
    $db->execute('CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password TEXT, role TEXT, active INTEGER);');
    my @it = (iterations => 2000);
    Lyn::Db->table('users')->insert({ id => 7, email => 'ada@x.io', role => 'admin', active => 1, password => Lyn::Auth->hash_password('s3cret', iterations => 1000) });
    Lyn::Db->table('users')->insert({ id => 8, email => 'no@x.io', active => 1 });
    is(Lyn::Auth->attempt('ada@x.io', 'wrong', @it), undef, 'a wrong password');
    is(Lyn::Auth->attempt('nobody@x.io', 's3cret', @it), undef, 'an unknown email');
    is(Lyn::Auth->attempt('no@x.io', '', @it), undef, 'an account without a password');
    is(Lyn::Auth->attempt('ada@x.io', 's3cret', @it, where => { active => 0 }), undef, 'a condition');
    is(Lyn::Auth->attempt({ '!=' => 'x' }, 's3cret', @it), undef, 'a hash is no email');
    my $user = Lyn::Auth->attempt('ada@x.io', 's3cret', @it);
    is_deeply($user, { id => 7, email => 'ada@x.io', role => 'admin', active => 1 }, 'the user, without the password');
    like(Lyn::Db->table('users')->where('id', 7)->first->{password}, qr/\Apbkdf2\$2000\$/, 'a weaker hash is renewed');
    ok(Lyn::Auth->attempt('ada@x.io', 's3cret', @it), 'and still signs in');

    my $session = Lyn::Auth->session_middleware;
    my $res = Lyn::Auth->sign_in(Lyn::Http::Response->redirect('/'), $user, keep => ['role']);
    my ($tok) = $res->headers->{'Set-Cookie'} =~ /\Alyn_session=([^;]+);.*HttpOnly/ or diag explain $res->headers;
    my $req = sub (%h) { Lyn::Http::Request->new(method => 'GET', path => '/', headers => \%h) };
    my $who = sub ($r) { Lyn::Http::Response->json({ id => $r->user ? $r->user->{id} : undef, role => $r->user ? $r->user->{role} : undef }) };
    my $in = $req->(Cookie => "lyn_session=$tok");
    is_deeply($JSON->decode($session->($in, $who)->body), { id => 7, role => 'admin' }, 'sign_in: the next request is signed in');
    Lyn::Auth->sign_out($in, Lyn::Http::Response->redirect('/'));
    is($JSON->decode($session->($req->(Cookie => "lyn_session=$tok"), $who)->body)->{id}, undef, 'sign_out revokes the session');

    my $bearer = Lyn::Auth->bearer_middleware;
    my $api = Lyn::Auth->encode_session({ id => 7 }, purpose => 'api', ttl => 60);
    is($JSON->decode($bearer->($req->(Authorization => "Bearer $api"), $who)->body)->{id}, 7, 'a Bearer token signs in');
    is($bearer->($req->(Authorization => 'Bearer ' . Lyn::Auth->encode_session({ id => 7 })), $who)->status, 401, 'a session cookie value is no API token');
    is($bearer->($req->(Authorization => "Bearer ${api}0"), $who)->status, 401, 'nor is a changed one');
    is($bearer->($req->(), $who)->status, 200, 'without the header the request goes on, as a guest');
    Lyn::Db->reset;
};

done_testing;
