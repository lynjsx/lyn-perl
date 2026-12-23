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
use JSON::PP ();
use LynTest::App qw(app_dir spew studio have_sqlite);

use Lyn::Db;
use Lyn::Http::App;
use Lyn::Dev::Database;
use Lyn::Dev::SqlGuard;
use Lyn::Json;

# What Studio asks of a database, on every kind of connection: the sqlite3 command-line tool, a DBI handle, and what
# PostgreSQL and MySQL are sent; and which SQL counts as reading.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'database-tools-test-secret-0123456789';
my $dbi = eval { require DBI; require DBD::SQLite; 1 };

subtest 'reading, or not' => sub {
    my %refused = (
        sqlite => [ "SELECT load_extension('x')", "SELECT writefile('a','b')", 'SELECT 1; DROP TABLE t', "SELECT 1 /* ' */; DROP TABLE t --'", 'SELECT "load_extension"(1)', "SELECT 'a", 'WITH x AS (SELECT 1) DELETE FROM t',
            '', ';', '-- nothing', 'delete from t', '/* SELECT */ DROP TABLE t', "SELECT 1\0; DROP TABLE t", 'PRAGMA writable_schema(1)', 'PRAGMA journal_mode = DELETE', 'PRAGMA query_only(0)', 'PRAGMA', 'PRAGMA "table_info"(t)',
            'PRAGMA table_info(t', 'PRAGMA main.query_only = 0', 'SELECT 1 /* never closed', "SELECT 1 -- a\rb", 'SELECT [a', 'EXPLAIN DELETE FROM t', "SELECT\xC2\xA01", "SELECT \xE2\x80\xA8 1", 'REPLACE INTO t VALUES (1)', '1' ],
        pg => [ 'EXPLAIN ANALYZE DELETE FROM t', 'EXPLAIN (ANALYZE) DELETE FROM t', "SELECT 1 --\r; COMMIT; DROP TABLE t", "SELECT 1 /* /* */ ' */ ; DROP TABLE t; --'",
            'SELECT $$ \' $$ ; DROP TABLE t; --\'', 'SELECT $a$ \' $a$ ; DROP TABLE t; --\'', "SELECT ARRAY['] '] ; DROP TABLE t; --']", 'SELECT (ARRAY[lo_create(4)])[1]',
            q{SELECT "setval"('s', 9)}, q{SELECT U&"set!0076al" UESCAPE '!' ('s', 9)}, "SELECT pg_read_file('PG_VERSION')", 'SELECT pg_advisory_lock(7)',
            q{SELECT E'a\\' ; DROP TABLE t; --'}, 'SELECT * INTO u FROM t', "SELECT dblink_exec('x', 'y')", 'SELECT * FROM t FOR UPDATE', 'SELECT 1$a$', 'SELECT `a`; SELECT 1' ],
        mysql => [ "SELECT 1 --1 INTO OUTFILE '/tmp/a'", "SELECT 1.0INTO OUTFILE '/tmp/a'", "SELECT 1 # '\n INTO OUTFILE '/tmp/a' # '", q{SELECT "a\\" , " INTO OUTFILE '/tmp/a' -- "},
            "SELECT 1 --\x01' \n, 2 INTO OUTFILE '/tmp/a' -- '", "SELECT 1 /*M! INTO OUTFILE '/tmp/a' */", "SELECT 1 /*!50000 INTO OUTFILE '/tmp/a' */", 'SELECT GET_LOCK("x", 0)',
            "SELECT `load_file`('/etc/hosts')", 'SELECT sleep (9)', "SELECT 1\xC2\xA0INTO OUTFILE '/tmp/a'", 'SHOW TABLES; DROP TABLE t', "SHOW TABLES INTO OUTFILE '/tmp/a'" ],
        other => [ 'SELECT * INTO u FROM t', 'SELECT [a]]] ; DROP TABLE t', "SELECT OPENROWSET('x')" ],
    );
    # (the last of pg's is one: ` is no quote there)
    for my $dialect (sort keys %refused) {
        ok(defined(Lyn::Dev::SqlGuard->problem($_, $dialect)), "$dialect, not a read: " . JSON::PP->new->allow_nonref->encode($_)) for @{ $refused{$dialect} };
    }
    my %fine = (
        sqlite => [ 'SELECT 1', ' select 1 ; ; ', "SELECT 'it''s; DROP TABLE t'", 'SELECT "delete" FROM "update"', 'SELECT [a b] FROM `t`', "SELECT 1 -- DROP TABLE t", "SELECT 1 -- a\r\n, 2", '/* a */ SELECT /* DROP */ 1', 'PRAGMA table_info(t)', 'PRAGMA main.table_info("t")', 'pragma user_version;',
            'VALUES (1)', 'WITH x AS (SELECT 1) SELECT * FROM x', 'EXPLAIN QUERY PLAN SELECT 1', "SELECT replace(a, 'x', 'y') FROM t", "SELECT 'caf\xC3\xA9' AS \"\xC3\xBC\", \xD1\x8F FROM t" ],
        mysql  => [ 'SHOW CREATE TABLE t', 'DESCRIBE t', 'SELECT `set` FROM t -- all', "SELECT 'it''s'", "SELECT 1 --\n" ],
        pg     => [ 'SELECT $1', "SELECT '{1,2}'::int[]", 'SELECT a[1] FROM t', 'EXPLAIN SELECT 1' ],
        other  => [ 'SELECT [a]]b] FROM t' ],
    );
    for my $dialect (sort keys %fine) { is(Lyn::Dev::SqlGuard->problem($_, $dialect), undef, "$dialect, a read: $_") for @{ $fine{$dialect} } }
    # A long query with many texts: each is read once (a look through the rest at each one took two minutes for this query)
    my $long = 'SELECT ' . join(', ', ("'a'") x 1_000_000);
    my $from = time;
    is(Lyn::Dev::SqlGuard->problem($long, 'pg'), undef, 'pg, a read: many texts');
    cmp_ok(time - $from, '<', 40, 'in a time that grows with the length only');
};

my @SETUP = (
    q{CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x', price REAL, data BLOB, big INTEGER)},
    qq{INSERT INTO things VALUES (1, 'Café 🎉 "q" ''s'' </script>', 1.5, X'00FF80', 9007199254740993), (2, 'line\ntwo\r\nthree, ''\\', NULL, NULL, -9223372036854775808), (3, '', 0, X'', 9007199254740991)},
    q{CREATE TABLE "odd ""name"" ü; --" ("a b" TEXT, "select" INTEGER, "</script>" TEXT, PRIMARY KEY ("select", "a b"))},
    q{INSERT INTO "odd ""name"" ü; --" VALUES ('v', 3, '<b>')},
    q{CREATE TABLE nopk (a TEXT, b)}, q{INSERT INTO nopk VALUES (NULL, NULL), ('NULL', 'X''00'''), (1, X'E282')},
    q{CREATE TABLE empty (id INTEGER PRIMARY KEY)},
    q{CREATE TABLE many (n INTEGER PRIMARY KEY)}, q{INSERT INTO many WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 450) SELECT n FROM c},
);

# What Studio's tab would show of all of it
sub shown ($db) {
    my %all;
    for my $t (@{ $db->tables }) {
        $all{$t} = { columns => $db->columns($t), count => $db->count($t), rows => $db->rows($t, 1, 25), last => $db->rows($t, 3, 200), after => $db->rows($t, 999, 25) };
    }
    return Lyn::Json->encoder->canonical->encode(\%all);
}

subtest 'the sqlite3 tool and DBI show the same' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    plan skip_all => 'DBI and DBD::SQLite are not installed' unless $dbi;
    my $file = tempdir(CLEANUP => 1) . '/a b.sqlite';
    Lyn::Db->reset;
    Lyn::Db->connect($file);
    Lyn::Dev::Database->open->write($_) for @SETUP;
    my %shown = (cli => shown(Lyn::Dev::Database->open));
    my $dbh = DBI->connect("dbi:SQLite:dbname=$file", '', '', { RaiseError => 1, PrintError => 0 });
    Lyn::Db->reset;
    Lyn::Db->connect($file, dbh => $dbh);
    my $db = Lyn::Dev::Database->open;
    $shown{dbi} = shown($db);
    is($shown{dbi}, $shown{cli}, 'every table, column and value');
    my $r = JSON::PP->new->decode($shown{dbi});
    is_deeply($r->{things}{rows}{items}, [
        { id => 1, name => 'Café 🎉 "q" \'s\' </script>', price => 1.5, data => 'binary, 3 bytes: 0x00ff80', big => '9007199254740993' },
        { id => 2, name => "line\ntwo\r\nthree, '\\", price => undef, data => undef, big => '-9223372036854775808' },
        { id => 3, name => '', price => 0, data => '', big => 9007199254740991 },
    ], 'as they are');
    like($shown{dbi}, qr/"big":"9007199254740993"/, 'a number a browser would round is a text') and like($shown{dbi}, qr/"big":9007199254740991/, 'the others are numbers');
    is_deeply($r->{nopk}{rows}{items}, [ { a => undef, b => undef }, { a => 'NULL', b => q{X'00'} }, { a => '1', b => 'binary, 2 bytes: 0xe282' } ], 'a table without a key, and text that looks like NULL');
    is_deeply([ map { "$_->{name}$_->{pk}$_->{nullable}" } @{ $r->{qq{odd "name" ü; --}}{columns} } ], [ 'a b10', 'select10', '</script>01' ], 'odd names');
    is_deeply([ @{ $r->{many}{last} }{qw(page lastPage total)}, scalar @{ $r->{many}{last}{items} }, $r->{many}{last}{items}[0]{n} ], [ 3, 3, 450, 50, 401 ], 'the last page');
    is_deeply($r->{many}{after}{items}, [], 'a page after the last');

    # Reading only, whatever the guard let through; and the app can write afterwards
    for my $write ('DELETE FROM many', 'CREATE TABLE z (a)') {
        ok(!eval { $db->read($write); 1 }, "DBI refuses $write") and like($@, qr/readonly|read-only/i, 'as the database says');
    }
    is(($dbh->selectrow_array('PRAGMA query_only'))[0], 0, 'the connection is as it was');
    ok(!eval { $db->read('SELECT nope FROM many'); 1 }, 'an error of the database');
    is(($dbh->selectrow_array('PRAGMA query_only'))[0], 0, 'also then');
    $dbh->do('PRAGMA query_only = ON');
    is($db->read('SELECT COUNT(*) FROM many')->{rows}[0][0], 450, 'an app that has it on');
    is(($dbh->selectrow_array('PRAGMA query_only'))[0], 1, 'keeps it on');
    $dbh->do('PRAGMA query_only = OFF');
    is_deeply([ @{ $db->read('SELECT n FROM many', 5) }{qw(count columns)} ], [ 450, ['n'] ], 'counts what it does not keep');
    is($db->write("INSERT INTO empty VALUES (7); UPDATE many SET n = -n WHERE n <= 3; -- x;\n"), 3, 'the last statement of some');
    is($db->write('DELETE FROM many WHERE n > 1000'), 0, 'none');
    is($db->write('CREATE TABLE made (a)'), 0, 'one that changes no rows');

    Lyn::Db->reset;
    Lyn::Db->connect($file);
    my $tool = Lyn::Dev::Database->open;
    ok(!eval { $tool->read('DELETE FROM many'); 1 }, 'the tool refuses too') and like($@, qr/readonly|read-only/i, 'as the database says');
    is($tool->write('DELETE FROM many WHERE n < 0; DELETE FROM many WHERE n = 10;'), 1, 'and writes when it is told to');
    ok(!eval { $tool->write("DELETE FROM many WHERE n = 11;\n.shell touch /tmp/lyn-shell-$$\n"); 1 }, 'a command of the tool is not SQL');
    ok(!-e "/tmp/lyn-shell-$$", 'and is not run');
    ok(!eval { $tool->read($_); 1 }, 'not closed: ' . $_) for "SELECT 'a", 'SELECT "a', 'SELECT [a';
    ok(!eval { $tool->read("SELECT 1\0"); 1 }, 'a NUL') and like($@, qr/NUL byte/, 'says so');
    my $long = join '', map { chr(65 + $_ % 26) . "'," } 1 .. 200_000;
    is_deeply($tool->read("SELECT '" . ($long =~ s/'/''/gr) . "' AS a, 2 AS b")->{rows}, [ [ $long, 2 ] ], 'a long text');
    {
        local $Lyn::Dev::Database::QUERY_SECONDS = 0.5;
        my $endless = 'WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT COUNT(*) FROM c';
        ok(!eval { $tool->read($endless); 1 }, 'a query that never ends') and like($@, qr/took longer than 0\.5 seconds, so it was stopped/, 'is stopped');
        ok(!eval { $db->read($endless); 1 }, 'on DBI too') and like($@, qr/interrupted/, 'by the database');
        is(($dbh->selectrow_array('SELECT COUNT(*) FROM empty'))[0], 1, 'and the connection still works');
        local $ENV{PATH} = tempdir(CLEANUP => 1);
        ok(!eval { $tool->tables; 1 }, 'without the tool') and like($@, qr/Could not run the sqlite3 command-line tool|sqlite3 tool stopped/, 'says so');
    }
};

# A DBI handle that writes down what it is told, and answers by pattern
package FakeSth { sub execute { 1 } sub finish { 1 } sub fetchrow_arrayref { shift @{ $_[0]{rows} } } }
package FakeDbh {
    our %ANSWERS;
    sub new ($class, $driver) { return bless { Driver => { Name => $driver }, said => [], AutoCommit => 1 }, $class }
    sub prepare ($self, $sql) {
        push @{ $self->{said} }, $sql;
        die "the server says no\n" if $sql =~ /broken/;
        for my $like (sort keys %ANSWERS) { return bless { NAME => $ANSWERS{$like}[0], rows => [ map { [@$_] } @{ $ANSWERS{$like}[1] } ] }, 'FakeSth' if $sql =~ $like }
        return bless { NAME => [], rows => [] }, 'FakeSth';
    }
    sub do ($self, $sql, @) { push @{ $self->{said} }, $sql; return $sql =~ /\A\s*UPDATE/ ? 4 : '0E0' }
    sub quote ($self, $text) { return "'" . $text =~ s/'/''/gr . "'" }
    sub begin_work ($self) { push @{ $self->{said} }, 'begin'; $self->{AutoCommit} = 0; return 1 }
    sub rollback ($self) { push @{ $self->{said} }, 'rollback'; $self->{AutoCommit} = 1; return 1 }
}
package main;

# The sqlite3 tool runs a line that starts with a dot itself. From Studio's SQL runner it must be SQL, and an error then
subtest 'a command of the sqlite3 tool is no SQL' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    my $dir = app_dir('lyn.json' => '{"database": "app.sqlite"}', 'ui/pages/index.lynp' => "sub Home() { return <p>x</p>; }\n");
    my $app = Lyn::Http::App->from_dir($dir);
    is((studio($app, 'db/query', { sql => 'CREATE TABLE t (a)', allowWrite => JSON::PP::true }))[0], 200, 'a table');
    for my $sql (".shell touch $dir/made", ".output $dir/made\nSELECT 1", "SELECT 1;\n.shell touch $dir/made", "/* a */.shell touch $dir/made", ".print hello", " \n.backup $dir/made") {
        my ($status, $said) = studio($app, 'db/query', { sql => $sql, allowWrite => JSON::PP::true });
        is($status, 500, $sql =~ s/\Q$dir\E/DIR/r =~ s/\n/\\n/r) or diag explain $said;
        like($said->{error}, qr/syntax error/, 'is an error of the database');
        ok(!-e "$dir/made", 'nothing ran');
    }
    Lyn::Db->reset;
};

subtest 'what other databases are asked' => sub {
    %FakeDbh::ANSWERS = (
        'constraint_type|indisprimary' => [ ['column_name'], [ ['id'] ] ],
        'information_schema.columns' => [ [qw(column_name data_type is_nullable column_default)], [ [qw(id bigint NO), undef], [ 'naïve', 'text', 'YES', "'x'" ] ] ],
        'information_schema.tables'  => [ ['table_name'], [ ["it's"], ['users'] ] ],
        'COUNT'                      => [ ['count'], [ [3] ] ],
        'SELECT \*'                  => [ [ 'id', 'naïve' ], [ [ 1, "caf\xC3\xA9" ], [ 2, \'x' ], [ 3, [ 'a', { b => 1 } ] ] ] ],
    );
    my %quoted = (Pg => q{"it's"}, mysql => q{`it's`}, MariaDB => q{`it's`}, Oracle => q{"it's"});
    for my $driver (sort keys %quoted) {
        Lyn::Db->reset;
        my $dbh = FakeDbh->new($driver);
        Lyn::Db->connect('x', dbh => $dbh);
        my $db = Lyn::Dev::Database->open;
        is($db->driver, { Pg => 'pgsql', mysql => 'mysql', MariaDB => 'mysql', Oracle => 'other' }->{$driver}, "$driver: its name");
        is_deeply($db->tables, [ "it's", 'users' ], 'tables');
        my $rows = $db->rows("it's", 1, 25);
        is_deeply([ map { [ @$_{qw(name type)}, $_->{nullable} ? 1 : 0, $_->{default}, $_->{pk} ? 1 : 0 ] } @{ $rows->{columns} } ], [ [ 'id', 'bigint', 0, undef, 1 ], [ 'naïve', 'text', 1, "'x'", 0 ] ], 'columns');
        is(Lyn::Json->encoder->canonical->encode($rows->{items}), '[{"id":1,"naïve":"café"},{"id":2,"naïve":"x"},{"id":3,"naïve":"[\"a\",{\"b\":1}]"}]', 'rows');
        my $said = join "\n", @{ $dbh->{said} };
        like($said, $driver eq 'Pg' ? qr/t\.relname = 'it''s'/ : qr/k\.table_name = 'it''s'/, 'a name with a quote is a text');
        # (information_schema.table_constraints has only the tables a user may change: no primary key for one who may read)
        unlike($said, qr/table_constraints/, 'the primary key, for a user who may only read too') if $driver eq 'Pg';
        like($said, qr/FROM \Q$quoted{$driver}\E ORDER BY [`"]id[`"] LIMIT 25 OFFSET 0/, 'or a name');
        like($said, { Pg => qr/pg_table_is_visible\(c\.oid\)/, mysql => qr/table_schema = DATABASE\(\)/, MariaDB => qr/table_schema = DATABASE\(\)/, Oracle => qr/ORDER BY table_name/ }->{$driver}, 'only of this database');

        $dbh->{said} = [];
        $db->read('SELECT * FROM users');
        is_deeply($dbh->{said}, {
            Pg      => [ 'begin', 'SET TRANSACTION READ ONLY', 'SET LOCAL statement_timeout = 30000', 'SELECT * FROM users', 'rollback' ],
            (map { $_ => [ 'SET TRANSACTION READ ONLY', 'begin', 'SELECT * FROM users', 'rollback' ] } qw(mysql MariaDB)),
            Oracle  => [ 'begin', 'SELECT * FROM users', 'rollback' ],
        }->{$driver}, 'a query runs in a transaction that only reads');
        $dbh->{said} = [];
        ok(!eval { $db->read('SELECT broken'); 1 }, 'one that fails');
        is($dbh->{said}[-1], 'rollback', 'is over too');
        is($db->write('DELETE FROM a; UPDATE a SET b = 1'), 4, 'a write says how many rows it changed');
        is($db->write('DELETE FROM a'), 0, 'or none');
    }
    Lyn::Db->reset;
};

subtest 'which connection' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    Lyn::Db->reset;
    is(Lyn::Dev::Database->open, undef, 'none');
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Db->connect("$dir/one.sqlite", name => 'reports');
    is(Lyn::Dev::Database->connection_name, 'reports', 'the only one, whatever its name');
    Lyn::Db->connect("$dir/two.sqlite", name => 'more');
    is(Lyn::Dev::Database->connection_name, undef, 'of two without a default, none');
    Lyn::Db->connect("$dir/three.sqlite");
    is(Lyn::Dev::Database->connection_name, 'default', 'the default');
    Lyn::Db->reset;
};

subtest 'migrations: every kind of column, and two that start at once' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    Lyn::Db->reset;
    my %files = (
        'lyn.json' => '{"name": "M", "database": "database/app.sqlite"}',
        'database/migrations/2026_01_01_000001_all.pl' => <<'PERLX',
use strict; use warnings; use feature 'signatures'; no warnings 'experimental::signatures';
return {
    up => sub ($schema, $db) {
        $schema->create('users', sub ($t) { $t->id; });
        $schema->create('posts', sub ($t) {
            $t->id; $t->foreign_id('user_id')->constrained->cascade_on_delete; $t->foreign_id('editor_id')->nullable->constrained('users')->null_on_delete;
            $t->string('title', 80)->unique; $t->text('body')->nullable; $t->integer('n')->default(0)->index; $t->big_integer('views')->default(0); $t->float('score')->nullable; $t->decimal('price', 8, 2)->nullable;
            $t->boolean('live')->default(1); $t->date('day')->nullable; $t->datetime('at')->nullable; $t->timestamp('seen')->nullable; $t->json('meta')->nullable; $t->timestamps; $t->soft_deletes; $t->index('day', 'at'); $t->unique('n', 'views');
        });
        $schema->table('posts', sub ($t) { $t->drop_column('score'); $t->string('extra')->nullable; });
        $schema->rename('posts', 'articles');
        $schema->raw('INSERT INTO users (id) VALUES (?)', [1]);
        die "no table\n" unless $schema->has_table('articles') && !$schema->has_table('posts') && $schema->has_column('articles', 'extra') && !$schema->has_column('articles', 'score') && $schema->db == $db;
        select undef, undef, undef, 0.3;
    },
    down => sub ($schema, $db) { $schema->drop('articles'); $schema->drop_if_exists('users'); },
};
PERLX
    );
    my $dir = app_dir(%files);
    my $run = sub ($action) {
        my @pids = map {
            my $pid = fork // die $!;
            if (!$pid) {
                my $app = Lyn::Http::App->from_dir($dir, dev => 1);
                my ($status, $data) = studio($app, $action, {});
                require POSIX;
                POSIX::_exit($status != 200 ? 99 : scalar @{ $data->{applied} // $data->{rolledBack} });
            }
            $pid;
        } 1 .. 3;
        return join ',', sort map { waitpid $_, 0; $? >> 8 } @pids;
    };
    is($run->('migrations/run'), '0,0,1', 'three at once: one runs it, the others have nothing to do');
    my $db = Lyn::Db->connect("$dir/database/app.sqlite");
    is_deeply([ map { $_->{name} } @{ Lyn::Dev::Database->open->columns('articles') } ], [qw(id user_id editor_id title body n views price live day at seen meta created_at updated_at deleted_at extra)], 'every column');
    $db->table('articles')->insert({ user_id => 1, title => 'a', n => 1, views => 5 });
    $db->table('articles')->insert({ user_id => 1, title => 'b', n => 2, views => 7 });
    is(join(',', map { 0 + $db->table('articles')->$_('views') } qw(min max sum avg)), '5,7,12,6', 'and they can be counted with');
    ok(!eval { $db->table('articles')->insert({ user_id => 1, title => 'a', n => 3, views => 5 }); 1 }, 'a title only once');
    is($run->('migrations/rollback'), '0,0,1', 'the same back');
    is_deeply([ grep { !/\A_?lyn/ } @{ Lyn::Dev::Database->open->tables } ], [], 'nothing left');
    Lyn::Db->reset;
};

done_testing;
