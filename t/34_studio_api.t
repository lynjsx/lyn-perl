use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Path qw(make_path);
use JSON::PP ();
use LynTest::App qw(app_dir spew slurp ask studio json have_sqlite quietly);
use LynTest::Shapes;

use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Dev::PortInfo;
use Lyn::Env;
use Lyn::Queue;
use Lyn::Service;
use Lyn::Ui::RemoteRegistry;

# Every action of Studio's API: its answer has the names and types of the contract (t/lib/LynTest/shapes.txt), it lets
# in only whom the contract lets in, and it says no with the contract's status.
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_STUDIO_HOSTS)};
$ENV{LYN_APP_SECRET} = 'studio-api-test-secret-0123456789abcdef';
my ($T, $F) = (JSON::PP::true, JSON::PP::false);

my %FILES = (
    'lyn.json'   => '{"name": "Шоп \"A\"", "database": "database/app.sqlite", "service_secret": "s3cr3t-s3cr3t-s3cr3t-s3cr3t-s3cr3t"}',
    '.env'       => "STUDIO_T_MODE=blue\nSTUDIO_T_API_KEY=sk_live_0123456789abcdef\nSTUDIO_T_ÜMLAUT=grün\n",
    'app/boot.pl' => <<'PERLX',
use v5.34;
use feature 'signatures';
no warnings 'experimental::signatures';
use File::Basename qw(dirname);
Lyn::Env->load(dirname(dirname(__FILE__)) . '/.env');
Lyn::Service->register('billing', 'http://user:pw@127.0.0.1:9', secret => 'x' x 40);
Lyn::Queue->define('greet', sub ($p, $job) { $job->progress(50, 'half'); die "no name\n" unless $p->{name}; return { hello => $p->{name} } }, max_attempts => 1);
1;
PERLX
    'ui/pages/layout.lynp' => "sub Layout(\$children = '') { return <html><head><title>t</title></head><body>{\$children}</body></html>; }\n",
    'ui/pages/index.lynp' => <<'LYNP',
sub Home() { return <main><h1>Hi</h1><Card title="A" count={1}><b>x</b></Card></main>; }
LYNP
    'ui/pages/users/[id].lynp' => "auth('admin');\nsub UserPage(\$id) { return <p>User {\$id}</p>; }\n",
    'ui/components/Card.lynp' => <<'LYNP',
rate_limit(max => 30, per => 60);
sub save_card($title, $done = 0) { return { title => $title, done => $done }; }
sub Card($title, $count = 0, $children = '') {
    my $n = state($count);
    return <div onClick={sub { my $r = save_card($title, 1); $n = $r->{done}; }}>{$title} {$n} {$children}</div>;
}
LYNP
    'ui/api/api.lynp' => <<'LYNP',
permission('things.view');
route('/api/things/:id', methods => ['GET', 'POST']);
sub things($id, $q = '') { return { id => $id, q => $q }; }
route('/api/boom');
sub boom() { die "boom happened\n"; }
LYNP
    'database/migrations/2026_01_01_000001_create_users.pl' => <<'PERLX',
use strict; use warnings; use feature 'signatures'; no warnings 'experimental::signatures';
return {
    up => sub ($schema, $db) { $schema->create('users', sub ($t) { $t->id; $t->string('name'); $t->string('email'); $t->string('role'); $t->string('password')->nullable; }) },
    down => sub ($schema, $db) { $schema->drop_if_exists('users') },
};
PERLX
);

sub fresh (%more) {
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Queue->reset; Lyn::Cache->reset; Lyn::Env->reset_loaded;
    Lyn::Ui::RemoteRegistry->reset;
    delete @ENV{grep { /\ASTUDIO_T_/ } keys %ENV};
    my $dir = app_dir(%FILES, %more);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    $app->use(Lyn::Auth->session_middleware);
    return ($app, $dir);
}

# The answer of $action is right: its status, and its names and types
sub right ($app, $action, $body = undef, %o) {
    my $shape = $o{shape} // $action =~ s/\?.*//r;
    my ($status, $data, $res) = studio($app, $action, $body, %o);
    is($status, 200, "$action answers") or diag $res->{body};
    # (Lyn Perl says more about a variable: whether it can be unmasked)
    # (and a bundle names its language)
    delete $data->{bundle}{lang} if $shape eq 'ui/export';
    if ($shape eq 'overview') { delete $_->{fromFile} for @{ $data->{env} } }
    is_deeply(LynTest::Shapes->problems($shape, $data), [], "$action: names and types") or diag $res->{body} =~ s/\A(.{600}).*/$1.../sr;
    is($res->{headers}{'cache-control'}, 'no-store', "$action isn't kept by a browser");
    return $data;
}

subtest 'overview, routes, graph, services, middlewares, diagnostics' => sub {
    my ($app, $dir) = fresh();
    my $o = right($app, 'overview');
    is($o->{componentsCount}, 4, 'components');
    is($o->{interactiveComponentsCount}, 1, 'one is interactive');
    is($o->{pagesCount}, 2, 'pages');
    is($o->{endpointsCount}, 2, 'endpoints');
    is($o->{serverFunctionsCount}, 1, 'server functions');
    is($o->{dbDriver}, 'sqlite', 'driver');
    is_deeply($o->{features}, Lyn::Dev::PortInfo->studio_features, 'every section');
    is(scalar @{ $o->{features} }, 29, 'all 29 of them');
    is($o->{framework}{id}, 'lyn-perl', 'the port');
    my %env = map { $_->{key} => $_ } @{ $o->{env} };
    is($env{STUDIO_T_API_KEY}{value}, "sk_l\x{2022}\x{2022}\x{2022}\x{2022}\x{2022}\x{2022}\x{2022}\x{2022}cdef", 'a secret has its middle hidden');
    is($env{"STUDIO_T_\x{dc}MLAUT"}{value}, "gr\x{fc}n", 'text that is not ASCII arrives whole');

    my $r = right($app, 'routes');
    is_deeply([ map { $_->{path} } @{ $r->{pages} } ], [ '/', '/users/:id' ], 'pages') or diag explain $r->{pages};
    my ($user) = grep { $_->{component} eq 'UserPage' } @{ $r->{pages} };
    is_deeply($user->{attributes}, ["auth('admin')"], 'a page names its annotations');
    is_deeply($user->{layouts}, ['Layout'], 'and its layouts');
    my ($thing) = grep { $_->{function} eq 'things' && $_->{method} eq 'POST' } @{ $r->{endpoints} };
    is_deeply([ map { [ $_->{name}, $_->{optional} ? 1 : 0 ] } @{ $thing->{params} } ], [ [ id => 0 ], [ q => 1 ] ], 'an endpoint names its parameters');
    my ($fn) = @{ $r->{serverFunctions} };
    is($fn->{signature}, 'save_card($title, $done = 0)', 'signature');
    is($fn->{path}, 'ui/components/Card.lynp', 'below the project folder');
    is_deeply($fn->{attributes}, ['rate_limit(max => 30, per => 60)'], 'annotations');

    my $g = right($app, 'graph');
    ok((grep { $_->{name} eq 'Card' } @{ $g->{components} }), 'the graph has the card');
    my $s = right($app, 'services');
    is($s->{self}, "\x{428}\x{43e}\x{43f} \"A\"", 'the app itself');
    unlike($s->{services}[0]{url}, qr/user:pw/, 'without the password in the address');
    is($s->{services}[0]{signed}, $T, 'signed');
    my $m = right($app, 'middlewares');
    my ($page) = grep { $_->{symbol} eq 'UserPage' } @{ $m->{routes} };
    is($page->{protected}, $T, 'a page with auth() is protected');
    my ($open) = grep { $_->{symbol} eq 'Home' } @{ $m->{routes} };
    is($open->{protected}, $F, 'one without is not');
    ok(@{ $m->{global} } >= 2, 'the app\'s middleware is listed');

    my $d = right($app, 'diagnostics');
    is_deeply($d->{problems}, [], 'nothing is wrong');
    spew("$dir/ui/pages/broken.lynp", "sub Broken() {\n    return <p>{\$x</p>;\n}\n");
    $d = right($app, 'diagnostics');
    is($d->{problems}[0]{file}, 'ui/pages/broken.lynp', 'a file that doesn\'t compile is named');
    ok($d->{problems}[0]{line} >= 1, 'with the line');
    is((studio($app, 'overview'))[0], 200, 'and the rest of Studio still works');
};

subtest 'env/reveal' => sub {
    my ($app) = fresh();
    is(right($app, 'env/reveal', { key => 'STUDIO_T_API_KEY' })->{value}, 'sk_live_0123456789abcdef', 'the whole value');
    is((studio($app, 'env/reveal', { key => 'PATH' }))[0], 404, 'not of the process');
    is((studio($app, 'env/reveal', { key => '' }))[0], 404, 'no key');
    is((studio($app, 'env/reveal', { key => ['STUDIO_T_API_KEY'] }))[0], 422, 'a list is no key');
    is((studio($app, 'env/reveal', { key => "STUDIO_T_API_KEY\0" }))[0], 404, 'a NUL is part of the name');
};

subtest 'impersonation' => sub {
    my ($app) = fresh();
    studio($app, 'migrations/run', {});
    my $before = right($app, 'impersonation');
    is_deeply($before->{accounts}, [], 'an empty users table');
    Lyn::Db->table('users')->insert($_) for { id => 1, name => 'Ada', email => 'ada@example.test', role => 'admin', password => 'HASH-1' },
        { id => 7, name => "O'Brien </script>", email => 'ob@example.test', role => 'member', password => 'HASH-7' };
    my $list = right($app, 'impersonation');
    is(scalar @{ $list->{accounts} }, 2, 'accounts');
    unlike(JSON::PP->new->encode($list), qr/HASH-/, 'without their password hashes');
    my ($status, $d, $res) = studio($app, 'impersonation/start', { id => 7 });
    right($app, 'impersonation/start', { id => 7 });
    is($d->{currentUser}{name}, "O'Brien </script>", 'by id');
    my ($cookie) = $res->{headers}{'set-cookie'} =~ /\A([^;]+)/;
    is(right($app, 'impersonation', undef, headers => { Cookie => $cookie })->{isImpersonating}, $T, 'the next request is the account\'s');
    is(right($app, 'impersonation/start', { email => 'ada@example.test' })->{currentUser}{id}, 1, 'by email');
    is(right($app, 'impersonation/start', { id => '7' })->{currentUser}{id}, 7, 'an id as text');
    for my $none ({ id => 99 }, { id => 'abc' }, { id => '7x' }, { id => '0' }, { email => 'nobody@example.test' }) {
        ($status, $d, $res) = studio($app, 'impersonation/start', $none);
        is($status, 404, 'no such account: ' . JSON::PP->new->encode($none));
        ok(!$res->{headers}{'set-cookie'}, '... and the session stays as it was');
    }
    is((studio($app, 'impersonation/start', {}))[0], 400, 'without id or email');
    is((studio($app, 'impersonation/start', { id => [7] }))[0], 422, 'a list is no id');
    is((studio($app, 'impersonation/start', { id => $T }))[0], 422, 'true is no id');
    is(right($app, 'impersonation/stop', {}, headers => { Cookie => $cookie })->{isImpersonating}, $F, 'stop');
};

subtest 'database: tables, rows, query' => sub {
    my ($app) = fresh();
    my $empty = right($app, 'db/tables');
    is_deeply([ map { $_->{name} } @{ $empty->{tables} } ], [], 'an empty database');
    my $db = Lyn::Db->connection;
    $db->execute($_) for
        'CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT \'x\', price REAL, data BLOB, big INTEGER)',
        'CREATE TABLE "odd ""name"" ü" ("a b" TEXT, "select" INTEGER, "</script>" TEXT)',
        'CREATE TABLE nopk (a TEXT)', 'CREATE TABLE "table;drop" (a TEXT)', 'CREATE TABLE empty (id INTEGER PRIMARY KEY, note TEXT)';
    $db->execute(q{INSERT INTO things (id, name, price, data, big) VALUES (1, 'Café 🎉 "q" ''s'' </script>', 1.5, X'00FF80', 9007199254740993), (2, 'line
two', NULL, NULL, 12345678901234567890)});
    $db->execute(q{INSERT INTO "odd ""name"" ü" VALUES ('v', 3, '<b>')});
    $db->execute('INSERT INTO nopk VALUES (' . ($_ % 2 ? "'n$_'" : 'NULL') . ')') for 1 .. 7;
    my $t = right($app, 'db/tables');
    is_deeply([ sort map { $_->{name} } @{ $t->{tables} } ], [ sort 'empty', 'nopk', "odd \"name\" \x{fc}", 'table;drop', 'things' ], 'every table by its own name');
    my %by = map { $_->{name} => $_ } @{ $t->{tables} };
    is($by{nopk}{rows}, 7, 'row counts');
    is_deeply([ map { $_->{name} . ($_->{pk} ? '*' : '') } @{ $by{things}{columns} } ], [qw(id* name price data big)], 'columns, the key marked');

    my $r = right($app, 'db/rows?table=things');
    is($r->{items}[0]{name}, "Caf\x{e9} \x{1f389} \"q\" 's' </script>", 'text as it is');
    is($r->{items}[1]{price}, undef, 'NULL');
    is("$r->{items}[0]{big}", '9007199254740993', 'a whole number beyond 2^53 keeps its digits');
    ok(defined $r->{items}[0]{data}, 'binary data is shown somehow') and unlike($r->{items}[0]{data}, qr/\0/, 'without raw bytes');
    $r = right($app, 'db/rows?table=odd%20%22name%22%20%C3%BC');
    is_deeply([ map { $_->{name} } @{ $r->{columns} } ], [ 'a b', 'select', '</script>' ], 'odd names of columns');
    $r = right($app, 'db/rows?table=nopk&perPage=3&page=3');
    is(scalar @{ $r->{items} }, 1, 'the last page');
    is($r->{lastPage}, 3, 'of three');
    is($r->{hasMore}, $F, 'and no more');
    $r = right($app, 'db/rows?table=empty');
    is_deeply($r->{items}, [], 'an empty table');
    is(scalar @{ $r->{columns} }, 2, 'with its columns');
    right($app, "db/rows?table=nopk&perPage=$_") for qw(0 -1 abc 99999999999999999999);
    is((studio($app, 'db/rows?table=nope'))[0], 404, 'unknown table');
    is((studio($app, 'db/rows'))[0], 404, 'no table');
    is((studio($app, q{db/rows?table=things%22%3B%20DROP%20TABLE%20things}))[0], 404, 'SQL is no table');

    my $q = right($app, 'db/query', { sql => 'SELECT id, name AS id, 5 AS n FROM things ORDER BY 1' });
    is($q->{count}, 2, 'a query');
    $db->execute('CREATE TABLE many (n INTEGER)');
    $db->execute('INSERT INTO many ' . 'WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 450) SELECT n FROM c');
    $q = right($app, 'db/query', { sql => 'SELECT n FROM many' });
    is(scalar @{ $q->{rows} }, 200, 'the first 200 rows') and is($q->{count}, 450, 'and how many there are');
    is(right($app, 'db/query', { sql => 'SELECT * FROM empty' })->{count}, 0, 'no rows');
    is(right($app, 'db/query', { sql => "UPDATE things SET price = 2 WHERE id = 1", allowWrite => $T })->{affected}, 1, 'a write, when it is allowed');
    for my $sql ('DELETE FROM things', 'SELECT 1; DROP TABLE things', 'WITH x AS (SELECT 1) DELETE FROM things', "SELECT load_extension('x')", 'PRAGMA writable_schema=ON',
        "SELECT writefile('/tmp/x', 'y')", 'ATTACH DATABASE \'/tmp/a\' AS b', "SELECT 1 /*! ; DROP TABLE things */") {
        my ($status, $d) = studio($app, 'db/query', { sql => $sql });
        is($status, 403, "not without the switch: $sql");
        like($d->{error}, qr/\ANot run, because .+ enable "Allow write queries"\z/, '... and why');
    }
    is(Lyn::Db->table('things')->count, 2, 'nothing was deleted');
    is((studio($app, 'db/query', { sql => '  ' }))[0], 400, 'no SQL');
    is((studio($app, 'db/query', { sql => 'DELETE FROM things', allowWrite => $_ }))[0], 422, 'only true switches writing on, not ' . JSON::PP->new->allow_nonref->encode($_)) for 'yes', 'true', 1, '1', 0, 2, [1], { a => 1 };
    is((studio($app, 'db/query', { sql => 'DELETE FROM things', allowWrite => $_ }))[0], 403, 'false and null leave it off') for JSON::PP::false, undef;
    is(Lyn::Db->table('things')->count, 2, 'still nothing was deleted');
    is((studio($app, 'db/query', { sql => ['SELECT 1'] }))[0], 422, 'a list is no SQL');
    my ($status, $d) = studio($app, 'db/query', { sql => 'SELECT nope FROM things' });
    is($status, 500, 'an error of the database');
    like($d->{error}, qr/no such column: nope/, 'says what it was');
};

subtest 'migrations' => sub {
    my ($app, $dir) = fresh();
    my $m = right($app, 'migrations');
    is($m->{directory}, 'database/migrations', 'the folder');
    is($m->{migrations}[0]{status}, 'pending', 'pending');
    is_deeply(right($app, 'migrations/run', {})->{applied}, ['2026_01_01_000001_create_users'], 'run');
    is_deeply(right($app, 'migrations/run', {})->{applied}, [], 'once');
    is(right($app, 'migrations')->{migrations}[0]{status}, 'ran', 'ran');
    is_deeply(right($app, 'migrations/rollback', {})->{rolledBack}, ['2026_01_01_000001_create_users'], 'rolled back');
    is_deeply(right($app, 'migrations/rollback', {})->{rolledBack}, [], 'nothing left');
    spew("$dir/database/migrations/2026_01_02_000001_broken.pl", "return { up => sub { die \"cannot do it\\n\" }, down => sub {} };\n");
    my ($status, $d) = studio($app, 'migrations/run', {});
    is($status, 500, 'one that fails');
    like($d->{error}, qr/cannot do it/, 'says why');
};

subtest 'queue' => sub {
    my ($app) = fresh();
    my $q = right($app, 'queue');
    is_deeply($q->{jobs}, [], 'no jobs');
    Lyn::Queue->dispatch('greet', { name => "Zo\x{eb} </script>" });
    Lyn::Queue->dispatch('greet', {});
    Lyn::Queue->dispatch('greet', { name => 'later' }, delay => 3600);
    $q = right($app, 'queue');
    is($q->{stats}{pending}, 2, 'waiting');
    is($q->{stats}{delayed}, 1, 'for later');
    my $w = right($app, 'queue/work', { maxJobs => 1 });
    is($w->{processed}, 1, 'one job');
    is(right($app, 'queue/work', { queue => 'other' })->{processed}, 0, 'no such queue');
    is(right($app, 'queue/work', {})->{processed}, 1, 'the other one');
    $q = right($app, 'queue');
    is($q->{stats}{failed}, 1, 'which failed');
    is($q->{failed}[0]{error_message}, 'no name', 'with its error');
    ok(@{ $q->{progress} }, 'progress');
    my $id = $q->{failed}[0]{id};
    my $r = right($app, 'queue/retry', { id => $id });
    is($r->{retried}, 1, 'retried');
    is($r->{jobId}, $id, 'the id as it was sent');
    is((studio($app, 'queue/retry', { id => $id }))[0], 404, 'a second time: it isn\'t failed any more');
    right($app, 'queue/work', {});
    is(right($app, 'queue/retry', { all => $T })->{retried}, 1, 'all');
    right($app, 'queue/work', {});
    is(right($app, 'queue/forget', { id => right($app, 'queue')->{failed}[0]{id} })->{removed}, 1, 'forgotten');
    is(right($app, 'queue/forget', { all => $T })->{removed}, 0, 'none left');
    is((studio($app, "queue/$_", {}))[0], 400, "$_ without an id") for qw(retry forget);
    is((studio($app, "queue/$_", { id => 'all' }))[0], 404, "$_: \"all\" is no id") for qw(retry forget);
    is((studio($app, "queue/$_", { all => 'false' }))[0], 422, "$_: the text \"false\" is no switch") for qw(retry forget);
    is((studio($app, 'queue/work', { maxJobs => 'x' }))[0], 422, 'maxJobs is a number');
    is((studio($app, 'queue/work', { maxJobs => 10**9 }))[0], 200, 'and at most 100');
};

subtest 'cache, profiler' => sub {
    my ($app) = fresh();
    is_deeply(right($app, 'cache')->{entries}, [], 'nothing cached');
    Lyn::Cache->put("k\x{fc} 1", { a => 'secret-value' });
    Lyn::Cache->put('soon', 1, ttl => 60);
    my $c = right($app, 'cache');
    is(scalar @{ $c->{entries} }, 2, 'entries');
    unlike(JSON::PP->new->encode($c), qr/secret-value/, 'never their values');
    is(right($app, 'cache/forget', { key => "k\x{fc} 1" })->{ok}, $T, 'forget');
    is((studio($app, 'cache/forget', {}))[0], 422, 'without a key');
    is((studio($app, 'cache/forget', { key => {} }))[0], 422, 'an object is no key');
    is(right($app, 'cache/flush', {})->{ok}, $T, 'flush');
    is_deeply(right($app, 'cache')->{entries}, [], 'empty again');

    ask($app, 'GET', '/');
    ask($app, 'GET', '/api/boom', headers => { 'User-Agent' => "x\xff" });
    ask($app, 'POST', '/_lyn/rpc', body => '{"fn":"save_card","args":["a",1]}', headers => { 'X-Lyn-Rpc' => 1 });
    my $p = right($app, 'profiler');
    ok(@{ $p->{entries} } >= 3, 'requests') or diag scalar @{ $p->{entries} };
    my ($boom) = grep { $_->{path} eq '/api/boom' } @{ $p->{entries} };
    is($boom->{status}, 500, 'the failed one');
    like($boom->{error}, qr/boom happened/, 'with its error');
    is(right($app, 'overview')->{recentErrors}, 1, 'counted in the overview');
    right($app, 'profiler/clear', {});
    is_deeply(right($app, 'profiler')->{entries}, [], 'cleared');
};

subtest 'UI kit: catalog, add, export, install, crud' => sub {
    my ($app, $dir) = fresh();
    my $c = right($app, 'ui/catalog');
    is($c->{componentsDir}, 'ui/components', 'where components go');
    my ($table) = grep { $_->{name} eq 'DataTable' } @{ $c->{catalog} };
    is($table->{installed}, $F, 'not installed');
    is(right($app, 'ui/add', { name => 'DataTable' })->{path}, 'ui/components/DataTable.lynp', 'added');
    ($table) = grep { $_->{name} eq 'DataTable' } @{ right($app, 'ui/catalog')->{catalog} };
    is($table->{installed}, $T, 'installed');
    my ($status, $d) = studio($app, 'ui/add', { name => 'DataTable' });
    is($status, 400, 'not over the file that is there');
    is((studio($app, 'ui/add', { name => 'DataTable', force => $T }))[0], 200, 'unless forced');
    is((studio($app, 'ui/add', { name => $_ }))[0], 400, "unknown: '$_'") for '', 'Nope', '../../etc/passwd', "Data\0Table";
    is((studio($app, 'ui/add', { name => { a => 1 } }))[0], 422, 'an object is no name');

    my $bundle = right($app, 'ui/export', { file => 'ui/components/Card.lynp', version => '2.0.0', author => "Zo\x{eb}" })->{bundle};
    is($bundle->{author}, "Zo\x{eb}", 'exported');
    is((studio($app, 'ui/export', { file => $_ }))[0], 400, "'$_'") for '', '../x.lynp', "ui/components/Card.lynp\0";
    is((studio($app, 'ui/export', { file => $_ }))[0], 404, "not a source file: $_") for '.env', 'lyn.json', 'ui/components/Nope.lynp', 'app/boot.pl';
    symlink "$dir/.env", "$dir/ui/components/Link.lynp";
    is((studio($app, 'ui/export', { file => 'ui/components/Link.lynp' }))[0], 404, 'nor a link to a file outside');
    unlink "$dir/ui/components/Link.lynp";
    my $text = JSON::PP->new->encode({ %$bundle, lang => 'lynp', name => 'Shared', source => "sub Shared() { return <i>s</i>; }\n", components => ['Shared'] });
    is(right($app, 'ui/install', { bundle => $text })->{path}, 'ui/components/Shared.lynp', 'installed');
    is((studio($app, 'ui/install', { bundle => $text }))[0], 400, 'once');
    is((studio($app, 'ui/install', { bundle => $_ }))[0], 400, 'not a bundle: ' . substr($_, 0, 20)) for '', '{', '[]', '{"schema":"x"}', "$dir/lyn.json";
    is((studio($app, 'ui/install', { bundle => { a => 1 } }))[0], 422, 'the bundle is text');

    studio($app, 'migrations/run', {});
    my $crud = right($app, 'ui/crud', { model => 'User' });
    is($crud->{table}, 'users', 'the table that is there');
    is($crud->{route}, '/users', 'its route');
    is(ask($app, 'GET', '/users')->{status}, 401, 'the page of the accounts is for admins');
    is((studio($app, 'ui/crud', { model => 'User' }))[0], 400, 'not over the page that is there');
    is(right($app, 'ui/crud', { model => 'User', force => $T, virtual => $T })->{mode}, 'VirtualList, for admins', 'forced, virtual');
    $crud = right($app, 'ui/crud', { model => 'Memo', fields => 'title:string,done:bool' });
    is($crud->{table}, 'memos', 'with fields');
    like($crud->{mode}, qr{\APaginated DataTable, open to everybody; database/migrations/\S+_create_memos\.pl makes its table\z}, 'and the migration of a new table');
    is(right($app, 'ui/crud', { model => 'Note', fields => 'title:string,done:bool', auth => $T })->{mode} =~ s/;.*//r, 'Paginated DataTable, for signed-in people', 'for who is signed in');
    is((studio($app, 'ui/crud', { model => $_ }))[0], 400, "no model: '$_'") for '', 'a b', '../x', "X'; DROP", 'Ünï', 'x' x 500;
    is((studio($app, 'ui/crud', { model => 'Bad', fields => $_ }))[0], 400, "no fields: '$_'") for "a:enum(x';y)", 'a:enum()', join ',', map { "f$_:int" } 1 .. 300;
};

# ---- what every action refuses

subtest 'who may call' => sub {
    my ($app) = fresh();
    my @read     = qw(overview routes graph services middlewares impersonation db/tables db/rows migrations queue cache profiler ui/catalog diagnostics db/connections schedules);
    my @call     = qw(ui/remote ui/remote/preview live mail mail/message);
    my @mutation = qw(impersonation/start impersonation/stop env/reveal db/query migrations/run migrations/rollback queue/work queue/retry queue/forget cache/forget
        cache/flush profiler/clear ui/remote/install ui/add ui/crud ui/export ui/install live/send schedules/run mail/clear);
    my %there = map { $_ => 1 } LynTest::App::slurp("$FindBin::Bin/../lib/Lyn/Studio.pm") =~ /^    '([a-z\/-]+)' +=> \[ (?:read|call|mutation|frame) /mg;
    is_deeply([ sort keys %there ], [ sort @read, @call, @mutation, 'ui/remote/demo' ], 'every action there is');
    for my $a (@read, @call, @mutation, 'ui/remote/demo') {
        my $method = (grep { $_ eq $a } @mutation) ? 'POST' : 'GET';
        my %call = ('X-Lyn-Studio' => 1);
        my $status = sub (%o) { ask($app, $o{method} // $method, "/_lyn/studio/api/$a", %o, headers => { %call, %{ $o{headers} // {} } })->{status} };
        is($status->(peer => '203.0.113.9'), 403, "$a: not from another computer");
        is($status->(headers => { 'X-Forwarded-For' => '203.0.113.9' }), 403, "$a: nor through a tunnel");
        is($status->(headers => { Host => 'evil.example' }), 403, "$a: nor by another site's name (DNS rebinding)");
        is($status->(headers => { 'Sec-Fetch-Site' => 'cross-site' }), 403, "$a: nor from another site's page");
        is($status->(headers => { Origin => 'https://evil.example' }), 403, "$a: nor with its Origin");
    }
    for my $a (@call, @mutation) {
        my $method = (grep { $_ eq $a } @mutation) ? 'POST' : 'GET';
        is(ask($app, $method, "/_lyn/studio/api/$a", body => '{}')->{status}, 403, "$a: only with X-Lyn-Studio");
        is(ask($app, $method, "/_lyn/studio/api/$a", body => '{}', headers => { 'X-Lyn-Studio' => 1, 'Sec-Fetch-Site' => 'same-site' })->{status}, 403, "$a: not from a sibling site");
    }
    for my $a (@mutation) {
        my $res = ask($app, 'GET', "/_lyn/studio/api/$a", headers => { 'X-Lyn-Studio' => 1 });
        is($res->{status}, 405, "$a: only POST");
        is($res->{headers}{allow}, 'POST', '... and says so');
        for my $body ('[]', '"x"', '7', '{', 'null') {
            is((studio($app, $a, $body))[0], 400, "$a: $body is no object") unless $a =~ /stop|run|rollback|flush|clear/;
        }
    }
    is(ask($app, 'GET', '/_lyn/studio/api/ui/remote/demo?file=a&demo=b')->{status}, 403, 'a demo only inside Studio\'s own page');
    is((studio($app, $_))[0], 404, "no such action: $_") for 'nope', 'overview/x', '', '__proto__';
    is(ask($app, 'GET', '/_lyn/studio/nope')->{status}, 404, 'nor page');
    my $big = studio($app, 'db/query', '{"sql":"' . ('x' x (2 * 1024 * 1024)) . '"}');
    ok($big->{error}, 'a body over the limit is refused') and is((studio($app, 'db/query', '{"sql":"' . ('x' x (2 * 1024 * 1024)) . '"}'))[0] =~ /\A4/ ? 1 : 0, 1, 'with a 4xx');
};

subtest 'without a database, a queue, .env, pages' => sub {
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Queue->reset; Lyn::Cache->reset; Lyn::Env->reset_loaded;
    my $app = Lyn::Http::App->from_dir(app_dir('lyn.json' => '{}'), dev => 1);
    my $o = right($app, 'overview');
    is($o->{dbConnected}, $F, 'not connected');
    is($o->{dbDriver}, undef, 'no driver');
    right($app, $_) for qw(routes graph services middlewares impersonation db/tables migrations queue cache profiler ui/catalog diagnostics);
    is((studio($app, 'db/rows?table=x'))[0], 400, 'rows');
    is((studio($app, 'db/query', { sql => 'SELECT 1' }))[0], 400, 'query');
    is((studio($app, "migrations/$_", {}))[0], 400, $_) for qw(run rollback);
    my $page = ask($app, 'GET', '/_lyn/studio');
    is($page->{status}, 200, 'the page');
};

subtest 'a database that can\'t be read' => sub {
    my ($app, $dir) = fresh();
    make_path("$dir/database");
    spew("$dir/database/app.sqlite", 'this is no database, only text that is long enough to have a header of its own' x 20);
    is((studio($app, 'overview'))[0], 200, 'the overview still answers');
    is((studio($app, 'ui/catalog'))[0], 200, 'and the catalog');
    my ($status, $d) = studio($app, 'db/tables');
    is($status, 500, 'the database tab says');
    like($d->{error}, qr/not a database/, 'what is wrong');
};

subtest 'a guard, and names of its own' => sub {
    my ($app) = fresh();
    my $user = 0;
    $app->studio(guard => sub ($req) { $user });
    my $ask = sub (%o) { ask($app, 'GET', '/_lyn/studio/api/overview', peer => '203.0.113.9', %o)->{status} };
    is($ask->(), 403, 'a guard that says no');
    $user = { id => 1 };
    is($ask->(), 403, 'nor does a user it returns count as yes');
    for my $almost ('0E0', 'yes', 2, [], "1\n") { $user = $almost; is($ask->(), 403, 'only exactly 1') }
    $user = 1;
    is($ask->(), 200, '1 lets the request in, from anywhere');
    is($ask->(headers => { Host => 'studio.example' }), 200, 'under any name');
    $user = JSON::PP::true;
    is($ask->(), 200, 'a JSON true too');
    $app->studio(guard => sub ($req) { 1 }, allowed_hosts => ['Studio.Example']);
    is($ask->(headers => { Host => 'studio.example:8443' }), 200, 'a name that was given');
    is($ask->(headers => { Host => 'other.example' }), 403, 'then only those');
    $app->studio(guard => sub ($req) { die "guard broke\n" });
    ok(!eval { $ask->() == 200 }, 'a guard that dies lets nobody in');
    ($app) = fresh();
    local $ENV{LYN_STUDIO_HOSTS} = 'myapp.test, box.example';
    is(ask($app, 'GET', '/_lyn/studio', headers => { Host => 'myapp.test:8080' })->{status}, 200, 'LYN_STUDIO_HOSTS');
    is(ask($app, 'GET', '/_lyn/studio', headers => { Host => 'myapp.test:8080' }, peer => '203.0.113.9')->{status}, 403, 'is no way in for others');
};

subtest 'in production there is no Studio' => sub {
    my $dir = app_dir(%FILES);
    local $ENV{LYN_ENV} = 'production';
    Lyn::Db->reset;
    my $app = Lyn::Http::App->from_dir($dir);
    is(ask($app, 'GET', '/_lyn/studio')->{status}, 404, 'page');
    is(ask($app, 'GET', '/_lyn/studio/api/overview')->{status}, 404, 'API');
    ok(!eval { $app->studio(guard => sub { 1 }); 1 }, 'nor can a guard turn it on by accident');
    # (Studio itself, for an app that calls it without Lyn::Http::App)
    my $studio = Lyn::Studio->new($app->{project}, $app->{profiler});
    my $answer = sub ($action) { return $studio->handle(Lyn::Http::Request->new(method => 'GET', path => "/_lyn/studio/api/$action", remote_addr => '127.0.0.1', headers => { Host => 'localhost:8080' }))->{body} };
    my ($features) = $answer->('overview') =~ /"features":\[([^\]]*)\]/;
    like($features, qr/"activity\.live"/) and unlike($features, qr/"activity\.mail"/, 'no mail is kept, so there is no page for it');
    like($answer->('mail'), qr/Unknown studio endpoint/, 'nor an answer');
};

done_testing;
