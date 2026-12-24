use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Temp qw(tempdir);
use IO::Socket::INET;
use Time::HiRes ();
use LynTest::App qw(ask app_dir spew studio have_sqlite);
use LynTest::Shapes;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Dev::Database;
use Lyn::Http::App;

# Studio with several database connections: which one an action works on, and what one that can't be used says
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'studio-connections-test-secret-0123456789';
my ($T, $F) = (JSON::PP::true, JSON::PP::false);
my $MASK = "\x{2022}" x 8;
my $HAVE = eval { require DBI; require DBD::SQLite; 1 };

my %FILES = (
    'lyn.json' => '{"name": "C"}',
    'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n",
    'database/migrations/2026_01_01_000001_notes.pl' => "return { up => 'CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)', down => 'DROP TABLE notes' };\n",
    # (one that names no connection)
    'database/migrations/2026_01_02_000001_code.pl' => <<'PERLX',
return {
    up => sub { Lyn::Db->table('notes')->insert({ id => 1, body => 'from code' }); Lyn::Db->connection->execute('CREATE TABLE coded (id INTEGER)'); },
    down => sub { Lyn::Db->connection->execute('DROP TABLE coded'); },
};
PERLX
);

sub app (%files) {
    Lyn::Db->reset;
    Lyn::Auth->reset;
    my $dir = app_dir(%FILES, %files);
    return (Lyn::Http::App->from_dir($dir, dev => 1), $dir);
}
sub right ($app, $action, $body = undef) {
    my ($status, $data, $res) = studio($app, $action, $body);
    is($status, 200, "$action answers") or diag $res->{body};
    delete $_->{fromFile} for @{ $data->{env} // [] };    # (Lyn Perl's own)
    is_deeply(LynTest::Shapes->problems($action =~ s/\?.*//r, $data), [], 'with the names and types of the contract');
    return $data;
}
sub refused ($app, $action, $body, $status, $like) {
    my ($got, $data, $res) = studio($app, $action, $body);
    is($got, $status, "$action: $status") or diag $res->{body};
    like($data->{error}, $like, 'that says why');
    unlike($res->{body}, qr/S3cr|et\@1/, 'without a password');
    return;
}
my @ACTIONS = ([ 'db/tables' ], [ 'db/rows', undef, 'table=notes' ], [ 'db/query', { sql => 'SELECT 1' } ], [ 'migrations' ], [ 'migrations/run', {} ], [ 'migrations/rollback', {} ]);
sub every ($app, $name, $check) {
    for my $case (@ACTIONS) {
        my ($action, $body, $query) = @$case;
        utf8::encode(my $bytes = $name);
        my $sent = $bytes =~ s/([^A-Za-z0-9])/sprintf '%%%02X', ord $1/ger;
        $check->($action . ($body ? '' : "?connection=$sent" . ($query ? "&$query" : '')), $body ? { %$body, connection => $name } : undef);
    }
}

subtest 'none, one, several' => sub {
    my ($app, $dir) = app();
    is_deeply(right($app, 'db/connections'), { default => undef, connections => [] }, 'none');
    is(right($app, 'db/tables')->{connected}, $F, 'and Studio says so');
    is(right($app, 'migrations')->{connected}, $F);
    refused($app, @$_, 400, qr/\ADatabase is not connected\z/) for [ 'db/rows?table=a', undef ], [ 'db/query', { sql => 'SELECT 1' } ], [ 'migrations/run', {} ], [ 'migrations/rollback', {} ];
    every($app, 'nope', sub ($action, $body) { refused($app, $action, $body, 404, qr/\ANo connection is called "nope"\z/) });

    Lyn::Db->connect("$dir/r.sqlite", name => 'reports');
    is_deeply(right($app, 'db/connections'), { default => 'reports', connections => [ { name => 'reports', driver => 'sqlite' } ] }, 'the only one is the default, whatever its name');
    is(right($app, 'db/tables')->{connected}, $T);

    my $opened = 0;
    Lyn::Db->register('späte </script>', sub { $opened++; Lyn::Db::Connection->new(path => "$dir/late.sqlite") });
    Lyn::Db->connect("$dir/d.sqlite");
    is_deeply(right($app, 'db/connections'), { default => 'default', connections => [ { name => 'default', driver => 'sqlite' }, { name => 'reports', driver => 'sqlite' }, { name => 'späte </script>', driver => undef } ] },
        'the default first; one that isn\'t open yet');
    is($opened, 0, 'isn\'t opened for the list');
    is_deeply(right($app, 'db/tables?connection=sp%C3%A4te%20%3C%2Fscript%3E')->{tables}, [], 'but when it is asked for');
    is($opened, 1);
    is((grep { $_->{name} =~ /sp/ } @{ right($app, 'db/connections')->{connections} })[0]{driver}, 'sqlite', 'then its driver is known');
    refused($app, 'db/tables?connection=' . 'x' x 500, undef, 404, qr/\ANo connection is called "x{100}"\z/);
    refused($app, 'db/query', { sql => 'SELECT 1', connection => ['x'] }, 422, qr/connection/);
};

subtest 'lyn.json\'s database' => sub {
    my ($app) = app('lyn.json' => '{"name": "C", "database": "database/app.sqlite"}');
    is_deeply(right($app, 'db/connections')->{connections}, [ { name => 'default', driver => 'sqlite' } ], 'its driver is known before it is opened');
};

my %KINDS = ('sqlite3 CLI' => sub ($file, $name) { Lyn::Db->connect($file, name => $name) });
$KINDS{'DBD::SQLite'} = sub ($file, $name) { Lyn::Db->connect($file, name => $name, dbh => DBI->connect("dbi:SQLite:dbname=$file", '', '', { RaiseError => 1, PrintError => 0 })) } if $HAVE;
my $N = 0;
$KINDS{PostgreSQL} = sub ($file, $name) {
    my $dbh = DBI->connect($ENV{LYN_TEST_PG}, '', '', { RaiseError => 1, PrintError => 0 });
    my $schema = "studio_${$}_" . ++$N;
    $dbh->do("SET client_min_messages = warning; CREATE SCHEMA $schema; SET search_path = $schema");
    return Lyn::Db->connect('pg', name => $name, dbh => $dbh);
} if $ENV{LYN_TEST_PG};

for my $kind (sort keys %KINDS) {
    subtest "two databases: $kind" => sub {
        my ($app, $dir) = app();
        my $main  = $KINDS{$kind}->("$dir/main.sqlite", 'default');
        my $other = $KINDS{$kind}->("$dir/other.sqlite", 'other');
        $_->execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)') for $main, $other;
        $main->execute(q{INSERT INTO t VALUES (1, 'main')});
        $other->execute(q{INSERT INTO t VALUES (1, 'other'), (2, 'two')});

        my ($here) = grep { $_->{name} eq 't' } @{ right($app, 'db/tables')->{tables} };
        my ($there) = grep { $_->{name} eq 't' } @{ right($app, 'db/tables?connection=other')->{tables} };
        is_deeply([ $here->{rows}, $there->{rows} ], [ 1, undef ], 'the tables of another one aren\'t counted');
        is_deeply([ map { [ $_->{name}, $_->{pk} ] } @{ $there->{columns} } ], [ [ 'id', $T ], [ 'v', $F ] ], 'its columns are there');
        is(right($app, 'db/rows?table=t')->{items}[0]{v}, 'main', 'rows');
        is_deeply([ map { $_->{v} } @{ right($app, 'db/rows?table=t&connection=other')->{items} } ], [ 'other', 'two' ]);
        is(right($app, 'db/query', { sql => 'SELECT v FROM t', connection => 'other' })->{count}, 2, 'a query');
        is(right($app, 'db/query', { sql => "UPDATE t SET v = 'x'", connection => 'other', allowWrite => $T })->{affected}, 2, 'a write');
        is($main->query_one('SELECT v FROM t')->{v}, 'main', 'only there');

        # Migrations: also one written in code that names no connection
        my $was = Lyn::Db->connection;
        is_deeply(right($app, 'migrations/run', { connection => 'other' })->{applied}, [ '2026_01_01_000001_notes', '2026_01_02_000001_code' ], 'both ran');
        is($other->query_one('SELECT body FROM notes')->{body}, 'from code', 'on the other database');
        ok(!grep({ $main->has_table($_) } qw(notes coded _lyn_migrations)), 'and not on the app\'s');
        is(Lyn::Db->connection, $was, 'whose connection is the default again');
        is_deeply([ map { $_->{status} } @{ right($app, 'migrations')->{migrations} } ], [ 'pending', 'pending' ], 'each has its own list');
        ok(!$main->has_table('_lyn_migrations'), 'and looking at it makes no table');
        is_deeply([ map { $_->{status} } @{ right($app, 'migrations?connection=other')->{migrations} } ], [ 'ran', 'ran' ]);
        is(scalar @{ right($app, 'migrations/rollback', { connection => 'other' })->{rolledBack} }, 2, 'back');
        ok(!$other->has_table('notes'));

        # A migration that fails leaves the default connection as it was too
        spew("$dir/database/migrations/2026_01_03_000001_bad.pl", "return { up => 'CREATE TABLE ; no', down => '' };\n");
        refused($app, 'migrations/run', { connection => 'other' }, 500, qr/2026_01_03_000001_bad/);
        is(Lyn::Db->connection, $was, 'also after one that failed');
        # One table that can't be read
        refused($app, 'db/rows?table=missing', undef, 404, qr/Unknown table/);
    };
}

subtest 'one that can\'t be used' => sub {
    my ($app, $dir) = app();
    Lyn::Db->connect("$dir/d.sqlite");
    Lyn::Db->register(down => sub { die "DBI connect('dbname=x;host=db.example','app',...) failed: redis://app:S3cr/et\@1\@db.example is away at /srv/app.pl line 7.\n" });
    every($app, 'down', sub ($action, $body) { refused($app, $action, $body, 500, qr{\ADBI connect.* failed: redis://$MASK\@db\.example is away\z}) });
    is((grep { $_->{name} eq 'down' } @{ right($app, 'db/connections')->{connections} })[0]{driver}, undef, 'the list doesn\'t need it');
    is(right($app, 'db/tables')->{connected}, $T, 'nor do the others');

    Lyn::Db->register(strange => sub { bless {}, 'My::Database' });
    refused($app, 'db/tables?connection=strange', undef, 500, qr/isn't a Lyn::Db connection/);

    # The default one as well: an error, not an app without tables
    spew("$dir/broken.sqlite", 'this is no database, but it is long enough to be read as if it were one' x 20);
    Lyn::Db->connect("$dir/broken.sqlite");
    refused($app, @$_, 500, qr/not a database/) for [ 'db/tables', undef ], [ 'db/rows?table=t', undef ], [ 'db/query', { sql => 'SELECT * FROM t' } ];
    ok((studio($app, 'migrations'))[0] >= 500, 'nor one where no migration ran');

    SKIP: {
        skip 'no alarm there', 3 if $^O eq 'MSWin32';
        local $Lyn::Dev::Database::OPEN_SECONDS = 1;
        my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5) or die $!;
        Lyn::Db->register(silent => sub { my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->sockport); my $line = <$s>; die "it spoke\n" });
        my $start = Time::HiRes::time();
        refused($app, 'db/tables?connection=silent', undef, 500, qr/didn't answer within 1 seconds/);
        cmp_ok(Time::HiRes::time() - $start, '<', 10, 'a server that says nothing doesn\'t hold Studio up');
        if ($ENV{LYN_TEST_PG}) {    # (its library waits in C, where Perl's own alarm isn't heard)
            Lyn::Db->register(silent => sub { DBI->connect('dbi:Pg:host=127.0.0.1;dbname=x;sslmode=disable;gssencmode=disable;port=' . $server->sockport, 'u', '', { RaiseError => 1, PrintError => 0 }) });
            refused($app, 'db/tables?connection=silent', undef, 500, qr/didn't answer within 1 seconds/);
            cmp_ok(Time::HiRes::time() - $start, '<', 20, 'nor does a driver that waits for one');
        }
        my $rang = 0;
        local $SIG{ALRM} = sub { $rang++ };
        alarm 60;
        Lyn::Db->register(fine => sub { Lyn::Db::Connection->new(path => "$dir/fine.sqlite") });
        right($app, 'db/tables?connection=fine');
        cmp_ok(alarm 0, '>', 50, 'an alarm of the app\'s goes on'), is($rang, 0);
    }
};

subtest 'tables of several schemas' => sub {
    plan skip_all => 'needs LYN_TEST_PG, a PostgreSQL to work in' unless $ENV{LYN_TEST_PG};
    my ($app) = app();
    my $db = $KINDS{PostgreSQL}->('', 'default');
    my ($a, $b, $c) = map { "s${$}_$_" } qw(a b c);
    $db->execute("CREATE SCHEMA $_") for $a, $b, $c;
    $db->execute($_) for "CREATE TABLE $a.one (id INT PRIMARY KEY)", "CREATE TABLE $b.two (id INT PRIMARY KEY, x TEXT)", "CREATE TABLE $a.two (y INT PRIMARY KEY, id INT)", "CREATE TABLE $c.hidden (id INT)", "INSERT INTO $a.two VALUES (5)";
    $db->{native}->do("SET search_path = $a, $b");
    my %tables = map { $_->{name} => $_ } @{ right($app, 'db/tables')->{tables} };
    is_deeply([ sort keys %tables ], [ 'one', 'two' ], 'those that a statement finds by their name');
    is_deeply([ map { "$_->{name} $_->{pk}" } @{ $tables{two}{columns} } ], [ 'y 1', 'id 0' ], 'of two with one name, the first');
    is_deeply([ map { +{%$_} } @{ right($app, 'db/rows?table=two')->{items} } ], [ { y => 5, id => undef } ]);
    $db->{native}->do("SET search_path = $b, $a");
    is_deeply([ map { $_->{name} } @{ right($app, 'db/rows?table=two')->{columns} } ], [ 'id', 'x' ]);
    # A user who may only read
    my $reader = "reader$$";
    $db->{native}->do($_) for "CREATE ROLE $reader", "GRANT USAGE ON SCHEMA $a TO $reader", "GRANT SELECT ON $a.one TO $reader", "SET search_path = $a", "SET ROLE $reader";
    is_deeply([ map { "$_->{name} $_->{pk}" } @{ right($app, 'db/tables')->{tables}[0]{columns} } ], ['id 1'], 'the primary key for a user who may only read');
    refused($app, 'db/rows?table=two', undef, 404, qr/Unknown table/);
    $db->{native}->do($_) for 'RESET ROLE', "DROP OWNED BY $reader", "DROP ROLE $reader";
};

# Every action that only reads, with a database that has nothing and with one that can't be read
subtest 'an empty database, and one that fails' => sub {
    my @reads = qw(overview routes graph services middlewares impersonation db/connections db/tables migrations queue cache profiler ui/catalog diagnostics live schedules mail);
    for my $kind ('empty', 'broken', 'refused') {
        my ($app, $dir) = app();
        spew("$dir/a.sqlite", 'this is no database ' x 100) if $kind eq 'broken';
        $kind eq 'refused' ? Lyn::Db->register('default', sub { die "connect to pg://me:S3cr/et\@1\@db.example failed\n" }) : Lyn::Db->connect("$dir/a.sqlite");
        for my $action (@reads) {
            if ($kind ne 'empty' && $action =~ /\A(?:db\/tables|migrations|impersonation)\z/) {
                refused($app, $action, undef, 500, $kind eq 'broken' ? qr/not a database/ : qr/connect to pg:\/\/$MASK\@db\.example failed/);
                next;
            }
            right($app, $action);
        }
        my $o = right($app, 'overview');
        is_deeply([ @$o{qw(dbConnected dbDriver tablesCount)} ], $kind eq 'empty' ? [ $T, 'sqlite', 0 ] : [ $F, $kind eq 'broken' ? 'sqlite' : undef, 0 ], "$kind: what the overview says of it");
        refused($app, 'db/rows?table=notes', undef, $kind eq 'empty' ? (404, qr/Unknown table/) : (500, qr/not a database|connect to/));
        for my $action (qw(rbac docs)) {
            my ($status, $data, $res) = LynTest::App::admin($app, $action);
            # (whether it needs a login is a question to the database: without an answer nobody comes in)
            is($status, $kind eq 'empty' ? 200 : 503, "$kind: the Admin Console's $action");
            like($data->{error}, qr/\AThe database can't be reached/, 'that says why') if $kind ne 'empty';
            unlike($res->{body}, qr/S3cr|not a database|connect to/, 'without what the driver says');
        }
        my $page = ask($app, 'GET', '/_lyn/admin');
        is($page->{status}, $kind eq 'empty' ? 200 : 403, 'its page');
        like($page->{body}, qr/The database can&#39;t be reached/, 'which says why') if $kind ne 'empty';
        is((studio($app, 'migrations/run', {}))[0], 500, "$kind: nothing is migrated") if $kind ne 'empty';
    }
    # lyn.json's database, whose folder can't be made: what drives it is known all the same
    my ($app, $dir) = app('lyn.json' => '{"name": "C", "database": "data/app.sqlite"}', 'data' => 'a file');
    is_deeply([ @{ right($app, 'overview') }{qw(dbConnected dbDriver tablesCount)} ], [ $F, 'sqlite', 0 ], 'a project database that can\'t be opened');
    # A migration on another connection that registers a default database: the app keeps its own
    Lyn::Db->reset;
    Lyn::Db->register(sub { Lyn::Db::Connection->new(path => "$dir/own.sqlite") });
    Lyn::Db->with_default(Lyn::Db->connect("$dir/side.sqlite", name => 'side'), sub { Lyn::Db->register(sub { die "the migration's\n" }) });
    is(eval { Lyn::Db->connection->path } // $@, "$dir/own.sqlite", 'the app\'s own default database');
    # What failed once is tried again
    ($app, $dir) = app();
    my $up = 0;
    Lyn::Db->register('default', sub { die "down\n" unless $up; return Lyn::Db->connect("$dir/b.sqlite") });
    is(right($app, 'overview')->{dbConnected}, $F, 'a database that is down');
    $up = 1;
    is(right($app, 'overview')->{dbConnected}, $T, 'and up again');
    Lyn::Db->reset;
};

done_testing;
