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
use Time::HiRes ();
use Lyn::Dev::Profiler;
use Lyn::Dev::SqlPlaceholders;
use Lyn::Http::Request;
use Lyn::Http::Response;

# Which values bound to a statement could be secrets: one letter each. s: they go to a secret column, or are compared
# with one; u: their column can't be told; -: neither.
sub kinds ($sql, $count = undef) {
    $count //= () = $sql =~ /\?|\$[0-9]+/g;
    my $known = Lyn::Dev::SqlPlaceholders->of($sql, $count, sub ($name) { $name =~ /token|secret|password/i });
    return join '', map { defined $_ ? substr($_, 0, 1) : '-' } @$known;
}

for my $case (
    # Compared
    [ 'SELECT * FROM t WHERE id = ? AND token = ?',                        '-s' ],
    [ 'SELECT * FROM tokens WHERE id = ?',                                 '-', 'a table is no column' ],
    [ 'SELECT * FROM t WHERE tokens.id = ? AND t."token" <> ?',            '-s' ],
    [ 'SELECT * FROM t WHERE ? = token OR ? = id',                         's-' ],
    [ 'SELECT * FROM t WHERE ?::text = token AND id = ?::int',             's-' ],
    [ 'SELECT * FROM t WHERE CAST(? AS TEXT) = token AND id = CAST(? AS INT)', 's-' ],
    [ 'SELECT * FROM t WHERE LOWER(token) LIKE LOWER(?) AND LOWER(name) LIKE LOWER(?)', 's-' ],
    [ 'SELECT * FROM t WHERE token IN (?, ?) AND id IN (?, ?)',            'ss--' ],
    [ 'SELECT * FROM t WHERE (token, id) = (?, ?) AND n = ?',              'ss-' ],
    [ 'SELECT * FROM t WHERE (id, token) IN ((?, ?), (?, ?)) AND n = ?',   'ssss-' ],
    [ "SELECT * FROM t WHERE COALESCE(token, '') = ? AND COALESCE(n, 0) = ?", 's-' ],
    [ 'SELECT * FROM t WHERE token = ANY(ARRAY[?, ?]) AND id = ANY(ARRAY[?])', 'ss-' ],
    [ 'SELECT * FROM t WHERE token BETWEEN ? AND ? AND id BETWEEN ? AND ?', 'ss--' ],
    [ 'SELECT * FROM t WHERE token IS NOT DISTINCT FROM ? AND id = ?',     's-' ],
    [ 'SELECT * FROM t WHERE (token = ? OR id = ?) AND n = ?',             's--' ],
    [ "SELECT * FROM t WHERE data->>'token' = ? AND data->>'id' = ?",      's-' ],
    [ q{SELECT * FROM t WHERE json_extract(data, '$.token') = ? AND n = ?}, 's-' ],
    [ 'SELECT * FROM t WHERE [token] = ? AND `password` = ?',              'ss' ],
    [ 'SELECT * FROM t WHERE CASE WHEN n = ? THEN token ELSE ? END = ? AND id = ?', 'sss-' ],
    [ 'SELECT * FROM t WHERE EXTRACT(YEAR FROM token) = ? LIMIT ? OFFSET ?', 's--' ],
    [ 'SELECT * FROM t WHERE id IN (SELECT user_id FROM s WHERE token = ?) AND n = ?', 's-' ],
    [ 'SELECT * FROM t WHERE token = (SELECT ?) AND id = (SELECT ?)',      's-' ],
    [ 'SELECT * FROM t WHERE token IN (SELECT a FROM b WHERE id = ?)',     '-' ],
    [ 'SELECT 1 WHERE (SELECT * FROM t) = ? AND n = ?',                    'u-', 'every column' ],
    [ 'SELECT 1 WHERE ? IN ((SELECT t.* FROM t WHERE id = ?)) OR n = ?',   'u--' ],
    [ 'SELECT 1 WHERE (SELECT a * b FROM t) = ? OR (SELECT COUNT(*) FROM t) > ?', '--' ],
    [ 'SELECT * FROM (SELECT * FROM t) x WHERE n = ? AND EXISTS (SELECT * FROM t WHERE id = ?) AND a = ?', '---' ],
    [ 'SELECT * FROM t WHERE CASE token WHEN ? THEN 1 END = ? AND n = ?',  'ss-' ],
    [ 'SELECT * FROM t WHERE token || a = ? AND n = ?',                    's-' ],
    [ 'SELECT * FROM t WHERE token = ?2 AND n = ?1',                       '-s' ],
    [ 'SELECT * FROM a JOIN b ON b.token = ? AND b.id = a.id WHERE n = ?', 's-' ],
    # Under another name
    [ 'SELECT token AS k, COUNT(*) FROM t GROUP BY token HAVING k = ? AND n = ?', 's-' ],
    [ 'SELECT token k FROM t HAVING k = ?',                                's' ],
    [ 'SELECT LOWER(token) k, id FROM t HAVING K = ? AND id = ?',          's-' ],
    [ 'SELECT id AS k, token FROM t HAVING k = ?',                         '-' ],
    [ 'WITH x AS (SELECT token AS k, id AS i FROM t) SELECT * FROM x WHERE k = ? AND i = ?', 's-' ],
    [ 'SELECT * FROM t WHERE k = ? AND EXISTS (SELECT token AS k FROM u)', 's', 'also before it gets the name' ],
    [ 'SELECT c AS d FROM (SELECT b AS c FROM (SELECT token AS b FROM t) x) y WHERE d = ? AND n = ?', 's-', 'and by several steps' ],
    [ 'SELECT CAST(token AS TEXT) FROM t WHERE CAST(id AS TEXT) = ?',      '-', 'a type is no name' ],
    [ 'SELECT h AS i, g AS h, f AS g, e AS f, d AS e, c AS d, b AS c, a AS b, token AS a FROM t WHERE n = ?', 'u', 'too many steps to be sure' ],
    # Given to a function
    [ 'SELECT set_password(?), other(?)',                                  's-' ],
    [ 'SELECT set_password(id, ?, lower(?)) FROM t WHERE n = ?',           'ss-' ],
    [ 'SELECT * FROM find_by_token(?) WHERE n = ?',                        's-' ],
    [ 'WITH tokens (n) AS (SELECT ?) SELECT * FROM tokens WHERE n = ?',    'u-', 'the name of a query is no function' ],
    # Stored
    [ 'UPDATE t SET token = ?, n = ? WHERE id = ?',                        's--' ],
    [ 'UPDATE t SET (n, token) = (?, ?) WHERE id = ?',                     'ss-' ],
    [ 'UPDATE t SET token = REPLACE(token, ?, ?), n = ?',                  'ss-' ],
    [ 'UPDATE t SET token = CASE WHEN id = ? THEN ? ELSE token END, n = ?', 'ss-' ],
    [ 'INSERT INTO t (id, token) VALUES (?, ?)',                           '-s' ],
    [ 'INSERT INTO t (id, token) VALUES (?, ?), (?, UPPER(?)), (1, ?)',    '-s-ss' ],
    [ 'INSERT INTO t (a, b, token) VALUES (COALESCE(?, 1), (SELECT x FROM y WHERE z = ?), ?)', '--s' ],
    [ 'INSERT OR REPLACE INTO "t" ("id", "token") VALUES (?, ?)',          '-s' ],
    [ 'REPLACE INTO t (id, token) VALUES (?, ?)',                          '-s' ],
    [ 'INSERT IGNORE INTO t (id, token) VALUE (1, ?)',                     's', q{MySQL's VALUE} ],
    [ 'INSERT INTO a.t AS x (id, token) OVERRIDING SYSTEM VALUE VALUES (?, ?) ON CONFLICT (id) DO UPDATE SET token = ?, n = ?', '-ss-' ],
    [ 'INSERT INTO t (id, token) VALUES (?, ?) ON DUPLICATE KEY UPDATE token = VALUES(token), n = ?', '-s-' ],
    [ 'INSERT INTO t SET id = ?, token = ?',                               '-s' ],
    [ 'INSERT INTO t (id, token) SELECT ?, ?',                             '-s' ],
    [ 'INSERT INTO t (id, token) SELECT ?, ? FROM u WHERE n = ?',          '-s-' ],
    [ 'INSERT INTO t (id, token) SELECT 1, a FROM u UNION SELECT ?, ?',    '-s' ],
    [ 'INSERT INTO t (id, token) (SELECT ?, ?)',                           '-s' ],
    [ 'INSERT INTO t (id, token) ((SELECT ?, ?))',                         '-s' ],
    [ 'INSERT INTO t (id, token) WITH x AS (SELECT ?) SELECT ?, ? FROM x', 'u-s' ],
    [ 'INSERT INTO t (id, token) VALUES (?, ?, ?)',                        '-su', 'more values than columns' ],
    [ 'MERGE INTO t USING s ON t.id = ? WHEN NOT MATCHED THEN INSERT (id, token) VALUES (?, ?)', '--s' ],
    # Can't be told
    [ 'INSERT INTO t VALUES (?, ?)',                                       'uu' ],
    [ 'INSERT INTO t SELECT ?, a FROM b WHERE id = ?',                     'u-' ],
    [ 'WITH x (id, token) AS (SELECT ?, ?) SELECT * FROM x WHERE id = ?',  'ss-' ],
    [ 'UPDATE t SET token = v.y FROM (VALUES (?, ?)) AS v (x, y)',         'uu' ],
    [ 'SELECT * FROM (SELECT ? AS a) x WHERE a = ?',                       'u-' ],
    # What isn't one
    [ q{SELECT '?', "a?b", `c?` FROM t WHERE id = ? -- token = ?},          '-', undef, 1 ],
    [ q{SELECT /* token = ? */ * FROM t WHERE id = ? AND n = 'it''s ?' AND token = ?}, '-s', undef, 2 ],
    [ q{SELECT * FROM t WHERE a = 'it\'s ?' AND token = ? AND id = ?},      's-', 'a backslash before a quote, as MySQL has it', 2 ],
    [ q{SELECT $$ token = ? $$, $a$ $$ ? $a$ FROM t WHERE id = ?},          '-', undef, 1 ],
    [ q{SELECT * FROM t WHERE tags \? 'a' AND token = ?},                   's', undef, 1 ],
    # By number or name
    [ 'SELECT * FROM t WHERE id = $2 AND token = $1',                      's-' ],
    [ 'SELECT * FROM t WHERE id = $1 AND (token = $2 OR n = $1)',          '-s', undef, 2 ],
    [ 'SELECT * FROM t WHERE token = :a AND id = :b AND n = :b',           's-', undef, 2 ],
    [ 'SELECT * FROM t; UPDATE t SET token = ?; DELETE FROM t WHERE id = ?', 's-' ],
    # Other numbers of values than the statement has
    [ 'SELECT * FROM t WHERE id = ?',                                      'uu', 'one too many', 2 ],
    [ q{SELECT * FROM t WHERE id = ? AND a = 'no end ? },                   'uu', 'a text without an end', 2 ],
    [ 'SELECT 1',                                                          '', 'none', 0 ],
    [ 'SELECT * FROM t WHERE ((token = ?',                                 's', 'brackets that stay open' ],
    [ 'SELECT * FROM t WHERE id = ?))) AND token = ?',                     '-s', 'brackets nobody opened' ],
    [ 'SELECT * FROM t WHERE CASE token WHEN ? THEN 1',                    's' ],
    [ 'SELECT /* no end ?',                                                'u', undef, 1 ],
    [ 'INSERT INTO',                                                       'u', undef, 1 ],
    [ 'INSERT INTO t (a, (b) VALUES (?)',                                  '-', undef, 1 ],
) {
    my ($sql, $expected, $name, $count) = @$case;
    is(kinds($sql, $count), $expected, $name // $sql);
}

subtest 'statements built to be slow, and very long ones' => sub {
    my $started = Time::HiRes::time();
    ok(kinds('INSERT INTO t (id, token) VALUES ' . join(', ', ('(?, ?)') x 15_000)) eq '-s' x 15_000, 'thousands of rows');
    like(kinds('SELECT * FROM t WHERE ' . '(' x 1000 . 'token = ?' . ')' x 1000), qr/\Au\z/, 'a thousand brackets');
    is(kinds('SELECT * FROM t WHERE ' . '(' x 400 . 'token = ?' . ')' x 400), 's', 'four hundred');
    ok(kinds('SELECT * FROM t WHERE ' . '(' x 400 . '?, ' x 50_000) eq '-' x 50_000, 'many in brackets that stay open');
    is(kinds("SELECT '" . "''" x 90_000 . "' WHERE token = ?"), 's', 'a text of quotes');
    is(kinds("INSERT INTO t (a, b) VALUES ('" . 'x' x 5_000_000 . "', ?)", 1), 'u', 'five megabytes, and a value behind them');
    is(kinds('/* ' x 60_000 . '?', 1), 'u', 'comments that begin again and again');
    is(kinds('$a$ $b$ ' x 20_000 . '?', 1), 'u', 'texts of PostgreSQL');
    cmp_ok(Time::HiRes::time() - $started, '<', $ENV{HARNESS_PERL_SWITCHES} ? 120 : 15, 'read in time');
};

# What the profiler keeps of a request
sub entry (%args) {
    my $profiler = Lyn::Dev::Profiler->new;
    my $request  = Lyn::Http::Request->new(method => 'GET', path => '/a', %{ delete $args{request} // {} });
    $profiler->record(request => $request, response => delete $args{response} // Lyn::Http::Response->html('ok'), %args);
    return $profiler->entries->[0];
}
my $MASK = "\x{2022}" x 8;

subtest 'values and statements that are kept' => sub {
    my $values = sub ($sql, @values) { return entry(queries => [ { sql => $sql, bindings => \@values, ms => 1 } ])->{queries}[0] };
    is_deeply($values->('INSERT INTO t VALUES (?, ?, ?)', 7, 'abc', undef)->{bindings}, [ 7, $MASK, undef ], 'columns that can\'t be told: every text is masked');
    is_deeply($values->('SELECT * FROM t WHERE id = ? AND note = ?', 7, 'abc')->{bindings}, [ 7, 'abc' ]);
    is_deeply($values->('SELECT * FROM t WHERE api_key = ?', 1234)->{bindings}, [$MASK], 'a number too in a secret column');
    my $long = $values->("INSERT INTO t (a) VALUES ('" . "\x{e9}" x 3_000_000 . "')");
    is($long->{sql}, "INSERT INTO t (a) VALUES ('" . "\x{e9}" x (100_000 - 27) . "\x{2026} (cut at 100,000 characters)", 'a long statement is cut');
    my $exact = 'SELECT ' . "\x{1F600}" x 99_993;
    is($values->($exact)->{sql}, $exact, 'one of 100,000 characters isn\'t');
    my $open = $values->('SELECT (((' . 'a, ' x 1_500_000 . '?', 'abc');
    is_deeply($open->{bindings}, [$MASK], 'a bracket that never closes');
};

subtest 'passwords in addresses and settings, anywhere' => sub {
    local $ENV{SHOP_API_TOKEN} = 'zyx-setting-987';
    my $url = 'redis://app:S3cr/et@1@cache.example:6379';
    my $entry = entry(
        request => { query_string => 'mail=ann%40x.example&n=1', headers => { referer => "http://a:S3cr/et\@1\@b.example/", 'x-note' => 'key zyx-setting-987' } },
        response => Lyn::Http::Response->html("<p>Can't connect to $url</p>", status => 500, headers => { 'X-Cache' => $url }),
        error   => "No connection to $url at /srv/app.pl line 3.\n",
        queries => [ { sql => "SELECT '$url' WHERE a = ? AND b = ?", bindings => [ $url, 'ann@x.example' ], ms => 1, error => "app:S3cr/et\@1\@db refused\n" } ],
    );
    my $all = JSON::PP->new->canonical->encode($entry);
    unlike($all, qr/S3cr|et\@1|zyx-setting/, 'none is kept');
    is($entry->{response}{preview}, "<p>Can't connect to redis://$MASK\@cache.example:6379</p>");
    is($entry->{headers}{'x-note'}, "key $MASK");
    is_deeply($entry->{queries}[0]{bindings}, [ "redis://$MASK\@cache.example:6379", 'ann@x.example' ]);
    is($entry->{params}{query}{mail}, 'ann@x.example', 'an address of mail stays');
    my $json = entry(response => Lyn::Http::Response->json({ error => "No connection to $url", to => 'ann@x.example' }));
    is_deeply($json->{response}{preview}, { error => "No connection to redis://$MASK\@cache.example:6379", to => 'ann@x.example' }, 'nor in JSON');
};

done_testing;
