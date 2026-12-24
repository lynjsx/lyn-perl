use v5.34;
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use JSON::PP ();
use LynTest::App qw(app_dir ask have_sqlite spew studio);
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Http::App;
use Lyn::Permissions;
use Lyn::Queue;
use Lyn::Runtime::LiveHub;
use Lyn::Storage;

# What an app kept under Lyn Perl 0.12.1 (its database, its queue's folder, its events, its cache, the cookies and links it
# gave out) is opened by this version: nothing in it is lost, and it goes on. The other tests all begin with new ones, so
# they can't see what only an older version wrote.
plan skip_all => 'needs the sqlite3 program' unless have_sqlite();
local $ENV{LYN_APP_SECRET} = '0123456789abcdef' x 3;

my $SQL = <<'SQL';
CREATE TABLE _lyn_migrations (name VARCHAR(255) PRIMARY KEY, applied_at VARCHAR(32) NOT NULL, batch INTEGER NOT NULL DEFAULT 1);
CREATE TABLE "users" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" VARCHAR(255) NOT NULL, "email" VARCHAR(255) NOT NULL UNIQUE,
  "password" VARCHAR(255) NOT NULL, "role" VARCHAR(255) NOT NULL);
CREATE TABLE lyn_permission_objects (id INTEGER PRIMARY KEY AUTOINCREMENT, perm_key TEXT UNIQUE NOT NULL, label TEXT NOT NULL DEFAULT '',
  category TEXT NOT NULL DEFAULT 'General', description TEXT DEFAULT '', is_custom INTEGER NOT NULL DEFAULT 1, created_at TEXT, updated_at TEXT);
CREATE TABLE lyn_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT UNIQUE NOT NULL, name TEXT NOT NULL, description TEXT DEFAULT '',
  is_system INTEGER NOT NULL DEFAULT 0, created_at TEXT, updated_at TEXT);
CREATE TABLE lyn_role_permissions (id INTEGER PRIMARY KEY AUTOINCREMENT, role_id INTEGER NOT NULL, permission_key TEXT NOT NULL, UNIQUE(role_id,
  permission_key));
CREATE TABLE lyn_user_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT UNIQUE NOT NULL, name TEXT NOT NULL, description TEXT DEFAULT '',
  created_at TEXT, updated_at TEXT);
CREATE TABLE lyn_user_group_members (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id INTEGER NOT NULL, user_id TEXT NOT NULL, UNIQUE(group_id,
  user_id));
CREATE TABLE lyn_group_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id INTEGER NOT NULL, role_id INTEGER NOT NULL, UNIQUE(group_id, role_id));
CREATE TABLE lyn_user_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, user_id TEXT NOT NULL, role_id INTEGER NOT NULL, UNIQUE(user_id, role_id));
INSERT INTO _lyn_migrations VALUES ('2026_01_01_000001_users', '2026-12-23T16:24:41Z', 1), ('2026_01_02_000001_notes', '2026-12-23T16:24:41Z', 1);
INSERT INTO users VALUES (1, 'Ann', 'ann@x.example', 'x', 'admin'), (2, 'Ed', 'ed@x.example', 'x', 'editor'), (3, 'Greta', 'greta@x.example', 'x',
  'member'), (4, 'Sue', 'sue@x.example', 'x', 'support'), (5, 'Una', 'una@x.example', 'x', 'member');
INSERT INTO lyn_permission_objects VALUES (1, 'refunds.issue', 'Issue refunds', 'Refunds', '', 1, '2026-12-23 16:24:54', NULL);
INSERT INTO lyn_roles VALUES (1, 'editor', 'Editor', 'writes', 0, '2026-12-23 16:24:54', NULL), (2, 'manager', 'Manager', '', 0,
  '2026-12-23 16:24:54', NULL);
INSERT INTO lyn_role_permissions VALUES (1, 1, 'pages.edit'), (2, 1, 'reports.view'), (3, 2, 'refunds.*');
INSERT INTO lyn_user_groups VALUES (1, 'helpers', 'Helpers', '', '2026-12-23 16:24:54', NULL);
INSERT INTO lyn_user_group_members VALUES (1, 1, '3');
INSERT INTO lyn_group_roles VALUES (1, 1, 2);
INSERT INTO lyn_user_roles VALUES (1, '5', 2);
SQL

subtest 'the database: rights, groups and migrations, at every start' => sub {
    my $file = app_dir() . '/app.sqlite';
    Lyn::Db->connect($file, wal => 1);
    Lyn::Db->connection->execute($_) for grep { /\S/ } split /;\n/, $SQL;
    for my $start (1, 2) {    # (a start may leave something behind that the next one can't take)
        Lyn::Db->connect($file, wal => 1);
        Lyn::Permissions->reset;
        Lyn::Permissions->ensure_tables;
        my %may = map { $_->{name} => [ sort @{ Lyn::Permissions->effective_permissions($_) } ] } @{ Lyn::Db->table('users')->get };
        # By the account's role, the group, no role that exists, and a role of their own
        is_deeply(\%may, { Ann => [], Ed => [ 'pages.edit', 'reports.view' ], Greta => ['refunds.*'], Sue => [], Una => ['refunds.*'] }, "start $start");
        my $group = Lyn::Permissions->list_user_groups->[0];
        is_deeply([ @$group{qw(slug roleIds memberIds)} ], [ 'helpers', [2], ['3'] ], 'the group, its role and its member');
    }
    my @all = map { [ $_, "CREATE TABLE made_$_ (id INTEGER)", "DROP TABLE made_$_" ] } qw(2026_01_01_000001_users 2026_01_02_000001_notes 2026_12_24_000002_more);
    is_deeply(Lyn::Db::Migrator->new->run(\@all), ['2026_12_24_000002_more'], 'only the migration that waited runs');
    is_deeply(Lyn::Db::Migrator->new->run(\@all), [], 'once');
};

# A job's file as 0.12.1 wrote it
sub job ($dir, $id, $name, $payload, $at, %more) {
    my $rec = {
        id => 'job_' . $id x 24, name => $name, payload => $payload, status => 'queued', percent => 0, message => 'Queued', attempts => 0,
        max_attempts => 3, available_at => $at, created_at => $at, error => undef, result => undef, %more,
    };
    spew("$dir/$rec->{id}.json", JSON::PP->new->utf8(1)->encode($rec));
    return;
}

subtest 'the queue: waiting jobs run once, the failed one can run again, the delayed one waits' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => "sub Home(\$props) { return (<h1>Home</h1>) }\n");
    my $now = time();
    job("$dir/queue", 'a', 'boom', { x => 1 }, $now - 5.25, status => 'failed', message => "Failed: no luck\n", attempts => 1, max_attempts => 1,
        error => "no luck\n", reserved_until => $now + 295);
    job("$dir/queue", 'b', 'note', { text => 'waiting é' }, $now - 4.5);
    job("$dir/queue", 'c', 'note', { text => 'delayed' }, $now + 86_400, created_at => $now - 4);
    job("$dir/queue", 'd', 'note', { text => 'unique' }, $now - 3.5, unique_key => 'u1');
    my @ran;
    Lyn::Queue->use_directory("$dir/queue");
    Lyn::Queue->define('note', sub ($p, $job) { push @ran, $p->{text}; return });
    Lyn::Queue->define('boom', sub ($p, $job) { push @ran, 'boom'; return }, max_attempts => 1);

    my $shown = studio(Lyn::Http::App->from_dir($dir, dev => 1, studio => 1), 'queue');
    is_deeply($shown->{stats}, { pending => 2, delayed => 1, reserved => 0, failed => 1, queues => { default => 3 } }, 'Studio counts them');
    is($shown->{failed}[0]{error_message}, 'no luck', 'and has the reason');
    is($shown->{failed}[0]{failed_at}, $now - 6, 'and a time, which 0.12.1 didn\'t write') or diag explain $shown->{failed};

    is(Lyn::Queue->dispatch('note', { text => 'again' }, unique => 'u1'), 'job_' . 'd' x 24, 'the key is still taken');
    Lyn::Queue->work_all;
    is_deeply([ sort @ran ], [ 'unique', 'waiting é' ], 'the waiting ones run');
    Lyn::Queue->work_all;
    is(scalar(@ran), 2, 'once');
    is_deeply(Lyn::Queue->retry('all'), [ 'job_' . 'a' x 24 ], 'the failed one can be tried again');
    Lyn::Queue->work_all;
    is($ran[2], 'boom', 'and works this time');
    is_deeply(Lyn::Queue->manager->counts, { pending => 0, delayed => 1, reserved => 0, failed => 0 }, 'the delayed one waits');
};

subtest 'live events go on with higher numbers' => sub {
    my $dir = app_dir(
        'live/events.log' => join('', map { qq({"channel":"news","id":$_,"payload":{"n":$_},"ts":179804309523$_}\n) } 1 .. 5),
        'live/events.seq' => '5',
    );
    my $hub = Lyn::Runtime::LiveHub->new;
    $hub->use_directory("$dir/live");
    is($hub->cursor, 5, 'the last number');
    my $id = $hub->notify('news', { n => 'new' })->{id};
    cmp_ok($id, '>', 5, 'a new event has a higher one');
    my ($cursor, $news) = $hub->news(5, ['news']);
    is($cursor, $id, 'which is the last now');
    is_deeply([ map { $_->{id} } grep { defined $_->{payload} } @$news ], [$id], 'a page that was open gets it');
};

subtest 'cookies, links and cache entries' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => "sub Home(\$props) { return (<h1>Home</h1>) }\n", 'files/docs/a.txt' => 'old file',
        'cache/1e61fe1e47593d783345ac78ef213cc0446fd78c.cache' => '{"exp":4102444800.5,"val":{"a":1,"b":"é"}}');
    my $user = Lyn::Auth->decode_session('eyJfcCI6InNlc3Npb24iLCJfaWF0IjoxNzk4MDQzMTMyLjk1MTY0LCJuYW1lIjoiRWQiLCJfanRpIjoiakVQMldra0Z6TUpYeU1XNG9tRTl0QSIsIl9leHAiOjQxMDI0NDQ4MDAsImlkIjoyfQ'
        . '.6a47ef4311b2eb9142f60112eee01dec3765f48899a7d13a7ed9e5e75224f9a1');
    is($user && $user->{name}, 'Ed', 'who was signed in still is');
    Lyn::Storage->register('local', Lyn::Storage::LocalDisk->new(root => "$dir/files"));
    my $link = '/_lyn/files/eyJlIjo0MTAyNDQ0ODAwLCJ2Ijp7ImsiOiJkb2NzL2EudHh0IiwiZCI6ImxvY2FsIn0sInAiOiJseW4uZmlsZSJ9.f1a2aa3ebe1dda3ea8cc9b167a160b9869f812f41982bb2e2dd3062a23cd30a2';
    is(ask(Lyn::Http::App->from_dir($dir), 'GET', $link)->{body}, 'old file', 'a link that was sent works');
    is_deeply(Lyn::Cache::FileStore->new("$dir/cache")->get('kept'), { a => 1, b => 'é' }, 'an entry of the cache');
};

done_testing;
