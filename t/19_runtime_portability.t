use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use POSIX ();
use Time::Local qw(timegm);

use Lyn::Db;
use Lyn::Permissions;
use Lyn::Schedule;
use Lyn::Runtime::LiveHub;

# Bugs that only show on some runtimes or setups (ported from Lyn PHP's CI fixes): notifications that must wait
# for COMMIT, cron across daylight-saving changes, a missing child binary, and process-wide caches that must not
# outlive a reset.

{
    # A DBI-like handle whose AutoCommit flag misses the transactions begun on it, as many drivers' flags miss
    # a BEGIN not issued through their own API: Lyn must go by its own transaction depth
    package PortFakeSth;
    sub new { bless { rows => $_[1] // [] }, $_[0] }
    sub execute { 1 }
    sub fetchrow_hashref { shift @{ $_[0]{rows} } }

    package PortFakeDbi;
    sub new { bless { log => [], AutoCommit => 1 }, $_[0] }
    sub prepare {
        my ($s, $sql) = @_;
        push @{ $s->{log} }, $sql;
        return PortFakeSth->new($sql =~ /\ASELECT/ ? [ { id => 1, title => 'x' } ] : []);
    }
    sub do         { push @{ $_[0]{log} }, $_[1]; 1 }
    sub begin_work { push @{ $_[0]{log} }, 'BEGIN'; 1 }
    sub commit     { push @{ $_[0]{log} }, 'COMMIT'; 1 }
    sub rollback   { push @{ $_[0]{log} }, 'ROLLBACK'; 1 }

    package PortWatched;
    our @ISA = ('Lyn::Db::Model');
    sub table_name   { 'port_items' }
    sub live_channel { 'port_items' }
    sub fillable     { qw(title) }
}

sub hub_events () { scalar @{ Lyn::Runtime::LiveHub->global->since(0, ['port_items']) } }

# ---------------------------------------------------------------------------
# B1. Live notifications wait for COMMIT
# ---------------------------------------------------------------------------
subtest 'model notifications wait for the transaction to commit' => sub {
    Lyn::Db->reset;
    Lyn::Runtime::LiveHub->reset;
    my $dbh = PortFakeDbi->new;
    my $conn = Lyn::Db->connect('fake', dbh => $dbh);

    Lyn::Db->transaction(sub {
        PortWatched->create({ title => 'a' });
        ok(Lyn::Db->in_transaction, 'in_transaction() sees the transaction even though AutoCommit stayed on');
        is(hub_events(), 0, 'inside the transaction: nothing published');
    });
    is(hub_events(), 1, 'after COMMIT: published once');
    is_deeply([ grep { /\A(?:BEGIN|COMMIT|ROLLBACK)/ } @{ $dbh->{log} } ], [ 'BEGIN', 'COMMIT' ], 'one BEGIN, one COMMIT');

    my $ok = eval {
        Lyn::Db->transaction(sub { PortWatched->create({ title => 'b' }); die "boom\n" });
        1;
    };
    ok(!$ok && $@ eq "boom\n", 'the error is rethrown');
    is(hub_events(), 1, 'after ROLLBACK: nothing published');
    is($dbh->{log}[-1], 'ROLLBACK', 'rolled back');
    ok(!Lyn::Db->in_transaction, 'no transaction left open');

    # Nested: a savepoint's notification waits for the outer COMMIT; a rolled-back savepoint drops its own only
    Lyn::Db->transaction(sub {
        PortWatched->create({ title => 'outer' });
        Lyn::Db->transaction(sub { PortWatched->create({ title => 'inner' }) });
        eval { Lyn::Db->transaction(sub { PortWatched->create({ title => 'gone' }); die "inner\n" }) };
        is($conn->transaction_level, 1, 'back at depth 1');
        is(hub_events(), 1, 'nothing published before the outer COMMIT');
    });
    is(hub_events(), 3, 'outer COMMIT publishes the outer and released-savepoint writes, not the rolled-back one');
    ok((grep { $_ eq 'SAVEPOINT lyn_sp_1' } @{ $dbh->{log} }) && (grep { $_ eq 'ROLLBACK TO SAVEPOINT lyn_sp_1' } @{ $dbh->{log} }),
        'nested transactions use savepoints');

    # A transaction begun on the handle directly: held until it has ended
    $dbh->{AutoCommit} = 0;
    PortWatched->create({ title => 'direct' });
    is(hub_events(), 3, 'direct transaction open: held');
    Lyn::Db->transaction(sub { PortWatched->create({ title => 'sp in direct' }) });
    is(hub_events(), 3, 'transaction() inside a direct transaction is a savepoint; its notification is held too');
    $dbh->{AutoCommit} = 1;
    is(Lyn::Db->flush_deferred, 2, 'flush_deferred() sends them once it has ended');
    is(hub_events(), 5, 'both delivered');

    # Outside any transaction: at once
    PortWatched->create({ title => 'now' });
    is(hub_events(), 6, 'no transaction: published immediately');

    Lyn::Db->connect(':memory:');
    my $err = eval { Lyn::Db->transaction(sub { 1 }); 1 } ? '' : $@;
    like($err, qr/needs a DBI connection/, 'the sqlite3 CLI driver refuses transaction() with a clear error');

    Lyn::Db->reset;
    Lyn::Runtime::LiveHub->reset;
};

subtest 'with a real DBD::SQLite handle' => sub {
    plan skip_all => 'DBD::SQLite not installed' unless eval { require DBI; require DBD::SQLite; 1 };
    Lyn::Db->reset;
    Lyn::Runtime::LiveHub->reset;
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
    $dbh->do('CREATE TABLE port_items (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)');
    Lyn::Db->connect('sqlite', dbh => $dbh);

    Lyn::Db->transaction(sub {
        PortWatched->create({ title => 'a' });
        is(hub_events(), 0, 'inside: nothing published');
    });
    is(hub_events(), 1, 'after COMMIT: once');

    eval { Lyn::Db->transaction(sub { PortWatched->create({ title => 'b' }); die "boom\n" }) };
    is(hub_events(), 1, 'after ROLLBACK: nothing');
    is($dbh->selectrow_array('SELECT COUNT(*) FROM port_items'), 1, 'the rolled-back row is gone');

    # A transaction begun on the handle directly: DBI turns AutoCommit off, so it is held until it ends
    $dbh->begin_work;
    PortWatched->create({ title => 'c' });
    is(hub_events(), 1, 'begin_work on the handle: held');
    $dbh->commit;
    Lyn::Db->flush_deferred;
    is(hub_events(), 2, 'delivered after the handle commits');

    $dbh->disconnect;
    Lyn::Db->reset;
    Lyn::Runtime::LiveHub->reset;
};

# ---------------------------------------------------------------------------
# B2. Cron across daylight-saving changes (America/New_York, 2026)
# ---------------------------------------------------------------------------
subtest 'cron and daylight saving' => sub {
    local $ENV{TZ} = 'America/New_York';
    POSIX::tzset();
    my $summer = timegm(0, 0, 12, 1, 6, 2026);
    my $winter = timegm(0, 0, 12, 1, 0, 2026);
    my $offset = sub ($t) { my @l = localtime($t); timegm(@l[0 .. 5]) - $t };
    if ($offset->($summer) != -4 * 3600 || $offset->($winter) != -5 * 3600) {
        POSIX::tzset();
        plan skip_all => 'no zoneinfo for America/New_York on this system';
    }

    my $runs = sub ($expr, $from, $minutes) {
        my @out;
        for my $i (0 .. $minutes - 1) {
            my $t = $from + 60 * $i;
            push @out, POSIX::strftime('%H:%M', localtime $t) . ($offset->($t) == -4 * 3600 ? ' EDT' : ' EST')
                if Lyn::Schedule->matches($expr, $t);
        }
        return \@out;
    };

    # 2026-11-01: 01:00-01:59 happens twice in New York
    my $fall = timegm(0, 0, 4, 1, 10, 2026);
    is_deeply($runs->('30 1 * * *', $fall, 240), ['01:30 EDT'], 'fall back: a 01:30 job runs once');
    is_deeply($runs->('0 * * * *', $fall, 240), [ '00:00 EDT', '01:00 EDT', '01:00 EST', '02:00 EST' ],
        'an hourly job runs every real hour');
    # 2026-03-08: 02:00-02:59 doesn't exist in New York
    my $spring = timegm(0, 0, 5, 8, 2, 2026);
    is_deeply($runs->('30 2 * * *', $spring, 240), ['03:00 EDT'], 'spring forward: a 02:30 job runs at 03:00');
    is_deeply($runs->('15 3 * * *', $spring, 240), ['03:15 EDT'], 'a job after the gap is unaffected');

    # Through the task list, as the scheduler uses it
    Lyn::Schedule->reset;
    Lyn::Schedule->daily_at('dst', '01:30', sub { 1 });
    is_deeply(Lyn::Schedule->run_due(timegm(0, 30, 5, 1, 10, 2026)), ['dst'], 'first 01:30');
    is_deeply(Lyn::Schedule->run_due(timegm(0, 30, 6, 1, 10, 2026)), [], 'repeated 01:30');
    Lyn::Schedule->reset;
};
POSIX::tzset();

# ---------------------------------------------------------------------------
# B3. A sqlite3 that can't be run gives a clear error, not a hang or a bare exit code
# ---------------------------------------------------------------------------
subtest 'missing sqlite3 binary' => sub {
    my $dir = tempdir(CLEANUP => 1);
    # In a child process: the probe for sqlite3's flags is cached per process
    my $out = do {
        local $ENV{PATH} = $dir;
        my $code = 'use Lyn::Db; my $c = Lyn::Db->connect(":memory:"); '
                 . 'print eval { $c->query("SELECT 1 AS a"); 1 } ? "ran" : $@';
        open my $fh, '-|', $^X, (map { "-I$_" } @INC), '-e', $code or die "spawn: $!";
        local $/;
        <$fh> // '';
    };
    like($out, qr/could not run the sqlite3 command-line tool/, 'names the tool');
    like($out, qr/sqlite3/, 'names the command');
};

# ---------------------------------------------------------------------------
# B4. Process-wide caches don't outlive a reset or a database change
# ---------------------------------------------------------------------------
subtest 'caches are cleared by reset' => sub {
    Lyn::Runtime::LiveHub->global->notify('port_items', {});
    ok(Lyn::Runtime::LiveHub->global->cursor > 0, 'an event');
    Lyn::Runtime::LiveHub->reset;
    is(Lyn::Runtime::LiveHub->global->cursor, 0, 'LiveHub->reset starts a fresh hub');

    my $dir = tempdir(CLEANUP => 1);
    Lyn::Db->reset;
    Lyn::Permissions->reset;
    my $user = { id => 7 };
    Lyn::Db->connect("$dir/a.sqlite");
    my $role = Lyn::Permissions->create_role({ name => 'Editors', slug => 'editors', permissions => ['posts.edit'] });
    Lyn::Permissions->set_user_roles(7, [ $role->{id} ]);
    is_deeply(Lyn::Permissions->effective_permissions($user), ['posts.edit'], 'database A grants posts.edit');

    Lyn::Db->connect("$dir/b.sqlite");
    is_deeply(Lyn::Permissions->effective_permissions($user), [], 'database B: nothing cached from A');
    # B has the two tables has_tables() looks at, not the rest: ensure_tables() must not trust A's "ensured"
    Lyn::Db->connection->execute('CREATE TABLE lyn_roles (id INTEGER PRIMARY KEY, slug TEXT, name TEXT);');
    Lyn::Db->connection->execute('CREATE TABLE lyn_role_permissions (id INTEGER PRIMARY KEY, role_id INTEGER, permission_key TEXT);');
    Lyn::Permissions->ensure_tables;
    ok(Lyn::Db->has_table('lyn_user_roles') && Lyn::Db->has_table('lyn_user_groups'), 'ensure_tables() creates the rest on B');

    Lyn::Db->reset;
    Lyn::Permissions->reset;
};

done_testing;
