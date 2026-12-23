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
use JSON::PP ();
use LynTest::App qw(app_dir spew slurp ask studio json quietly);

use Lyn::Auth;
use Lyn::Cache;
use Lyn::Dev::Profiler;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Queue;

# What Studio lists of an app's cache, queue and requests, wherever they are kept: in memory, in files, in Redis; when
# other processes use them too; and what never gets into the request history.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'studio-data-test-secret-0123456789abc';
my ($T, $F) = (JSON::PP::true, JSON::PP::false);
my $PAGE = "sub Home() { return <h1>Hi</h1>; }\n";

sub app () { my $dir = app_dir('ui/pages/index.lynp' => $PAGE); return (Lyn::Http::App->from_dir($dir, dev => 1), $dir) }

# (a test that dies leaves none of them behind)
my (@STARTED, $SELF);
BEGIN { $SELF = $$ }
sub stop ($pid) { return unless grep { $_ == $pid } @STARTED; kill 'TERM', $pid; waitpid $pid, 0; @STARTED = grep { $_ != $pid } @STARTED }
END { if ($$ == $SELF) { local $?; stop($_) for @STARTED } }

# As much of Redis as Lyn::Cache::RedisStore uses. Returns (port, pid).
sub redis () {
    my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 16) or die $!;
    my $port = $server->sockport;
    my $pid  = fork // die $!;
    if ($pid) { push @STARTED, $pid; return ($port, $pid) }
    alarm 60;    # (it ends, whatever becomes of the test)
    my (%kv, %exp, %kept, @scan);
    my $bulk = sub ($v) { defined $v ? '$' . length($v) . "\r\n$v\r\n" : "\$-1\r\n" };
    my %do = (
        AUTH => sub ($p) { $p eq 'pw' ? "+OK\r\n" : "-ERR no\r\n" },
        GET => sub ($k) { $bulk->($kv{$k}) }, STRLEN => sub ($k) { ':' . length($kv{$k} // '') . "\r\n" },
        PTTL => sub ($k) { ':' . (!exists $kv{$k} ? -2 : $exp{$k} // -1) . "\r\n" },
        SET => sub ($k, $v, @o) { return "\$-1\r\n" if "@o" =~ /NX/ && exists $kv{$k}; $kv{$k} = $v; delete $exp{$k}; $exp{$k} = 1000 * $1 if "@o" =~ /EX (\d+)/; "+OK\r\n" },
        SETEX => sub ($k, $s, $v) { ($kv{$k}, $exp{$k}) = ($v, $s * 1000); "+OK\r\n" },
        DEL => sub (@k) { my $n = grep { defined delete $kv{$_} } @k; ":$n\r\n" },
        INCRBY => sub ($k, $n) { ':' . ($kv{$k} += $n) . "\r\n" }, EXPIRE => sub ($k, $s) { $exp{$k} = $s * 1000; ":1\r\n" },
        ZADD => sub ($z, $s, $m, @) { $kept{$m} = $s; ":1\r\n" }, ZREMRANGEBYSCORE => sub (@) { ":0\r\n" },
        ZRANGE => sub (@) { my @m = sort keys %kept; '*' . @m . "\r\n" . join '', map { $bulk->($_) } @m },
        ZSCORE => sub ($z, $m) { $bulk->($kept{$m}) },
        # (two keys at a time, and one of them twice, as Redis may; a key that expires in between)
        SCAN => sub ($c, $, $like, @) {
            if (!$c) { my $re = quotemeta($like =~ s/\*\z//r); @scan = grep { /\A$re/ } sort keys %kv }
            my @some = grep { exists $kv{$_} } grep { defined } @scan[ $c .. $c + 1 ];
            my $next = $c + 2 < @scan ? $c + 2 : 0;
            push @some, $some[0] if @some;
            delete $kv{'lyn:gone'} if !$next;
            "*2\r\n" . $bulk->($next) . '*' . @some . "\r\n" . join '', map { $bulk->($_) } @some;
        },
    );
    while (my $c = $server->accept) {
        while (defined(my $head = <$c>)) {
            my ($n) = $head =~ /\A\*(\d+)/ or last;
            my @args = map { my ($len) = <$c> =~ /(\d+)/; read $c, my $v, $len + 2; substr $v, 0, $len } 1 .. $n;
            my $name = uc shift @args;
            print $c $do{$name}->(@args);
        }
    }
    require POSIX;
    POSIX::_exit(0);
}

subtest 'a cache in memory, in files, in Redis' => sub {
    my ($port, $pid) = redis();
    my %store = (MemoryStore => Lyn::Cache::MemoryStore->new, FileStore => Lyn::Cache::FileStore->new(tempdir(CLEANUP => 1) . '/a b'),
        RedisStore => Lyn::Cache::RedisStore->new(host => '127.0.0.1', port => $port, password => 'pw'));
    for my $kind (sort keys %store) {
        my ($app) = app();
        my $store = Lyn::Cache->use_store($store{$kind});
        Lyn::Cache->put("ключ '1'", { secret => 'the-value', n => 1.5 });
        Lyn::Cache->put('soon', 'x' x 100, ttl => 60);
        Lyn::Cache->put('gone', 1, ttl => $kind eq 'RedisStore' ? 60 : -1);
        is(Lyn::Cache->add('once', 1, ttl => 60), 1, "$kind: add stores what is not there");
        is(Lyn::Cache->add('once', 2, ttl => 60), 0, 'and only then');
        is(Lyn::Cache->get('once'), 1, 'the first stays');
        is(Lyn::Cache->remember('r', sub { 5 }), 5, 'remember') and is(Lyn::Cache->remember('r', sub { 6 }), 5, 'once');
        is(Lyn::Cache->increment('n', 2), 2, 'increment') and is(Lyn::Cache->increment('n'), 3, 'by one');
        Lyn::Cache->put('lyn:revoked:abc', 1, ttl => 60, keep => 1);
        Lyn::Cache->add('app-nonce', 1, ttl => 60, keep => 1);
        my $c = studio($app, 'cache');
        is_deeply([ $c->{store}, $c->{listed}, $c->{error} ], [ $kind, $T, undef ], 'Studio lists it');
        is_deeply([ map { $_->{key} } @{ $c->{entries} } ], [ 'n', 'once', 'r', 'soon', "ключ '1'" ], 'by key, without what is not a cached value') or diag explain $c;
        my %by = map { $_->{key} => $_ } @{ $c->{entries} };
        cmp_ok($by{soon}{bytes}, '>=', 100, 'how large') and is($by{r}{expiresAt}, undef, 'and for how long');
        ok($by{soon}{expiresAt}, 'if it ends');
        unlike(JSON::PP->new->encode($c), qr/the-value/, 'never what is in it');
        is((studio($app, 'cache/forget', { key => $_ }))[0], 409, "$_ can't be forgotten") for 'lyn:revoked:abc', 'app-nonce';
        is(studio($app, 'cache/forget', { key => "ключ '1'" })->{ok}, $T, 'another can');
        is(Lyn::Cache->get("ключ '1'"), undef, 'gone');
        { no utf8; Lyn::Cache->put('café (bytes)', 1) }
        is(scalar(grep { $_->{key} eq 'café (bytes)' } @{ studio($app, 'cache')->{entries} }), 1, 'a key of a file without `use utf8`');
        studio($app, 'cache/forget', { key => 'café (bytes)' });
        Lyn::Cache->put("caf\xe9 (one byte)", 1);
        is(scalar(grep { $_->{key} eq 'café (one byte)' } @{ studio($app, 'cache')->{entries} }), 1, 'a key that is characters, but none beyond one byte');
        studio($app, 'cache/forget', { key => 'café (one byte)' });
        is(scalar(grep { $_->{key} =~ /byte/ } @{ Lyn::Cache->entries }), 0, 'can be forgotten too');
        is(scalar @{ Lyn::Cache->entries(2) }, 2, 'a number of them');
        is(studio($app, 'cache/flush', {})->{ok}, $T, 'emptied');
        is_deeply(studio($app, 'cache')->{entries}, [], 'nothing left');
        is(Lyn::Cache->get('lyn:revoked:abc'), 1, 'a signed-out session stays signed out');
        is(Lyn::Cache->is_kept('app-nonce'), 1, 'a used token stays used');
        if ($kind eq 'RedisStore') {
            # What an older version put there, without noting that it is kept
            Lyn::Cache->put($_, 1) for my @old = ('lyn:revoked:old', 'lyn:revoked-user:7', 'lyn:svc-nonce:n1');
            Lyn::Cache->put('lyn:other', 1);
            Lyn::Cache->flush;
            is_deeply([ map { Lyn::Cache->get($_) } @old, 'lyn:other' ], [ 1, 1, 1, undef ], 'sessions that were signed out before an update, and used tokens, stay so');
        }
        is(Lyn::Cache->within_limit('ключ', 1, 60), $kind eq 'MemoryStore' ? undef : 1, 'counting for several processes') and Lyn::Cache->within_limit('ключ', 1, 60);
        is(Lyn::Cache->within_limit('ключ', 1, 60), $kind eq 'MemoryStore' ? undef : 0, 'where they share it');
    }
    stop($pid);
    my ($app) = app();
    Lyn::Cache->use_store($store{RedisStore});
    my ($status, $c) = studio($app, 'cache');
    is($status, 200, 'a Redis that is gone');
    like($c->{error}, qr/Redis connect failed/, 'is said to be');
    is_deeply($c->{entries}, [], 'without entries');
    is(Lyn::Cache->within_limit('ключ', 1, 60), undef, 'and counts nothing');

    # A store of the app's own, with what every store has
    { package OwnStore; sub new { bless {}, shift } sub get { $_[0]{ $_[1] } } sub put { $_[0]{ $_[1] } = $_[2] } sub forget { delete $_[0]{ $_[1] }; 1 } sub flush { %{ $_[0] } = (); 1 } }
    Lyn::Cache->use_store(OwnStore->new);
    is(Lyn::Cache->add('a', 1), 1, 'add on one without it') and is(Lyn::Cache->add('a', 2), 0, 'once');
    $c = studio($app, 'cache');
    is_deeply([ $c->{listed}, $c->{entries} ], [ $F, [] ], 'one that can not be listed is said to be');
    is(studio($app, 'cache/forget', { key => 'a' })->{ok}, $T, 'an entry can still be forgotten by its name');
    Lyn::Cache->reset;
};

subtest 'a cache folder with other things in it' => sub {
    my ($app) = app();
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Cache->use_store(Lyn::Cache::FileStore->new($dir));
    spew("$dir/$_->[0].cache", $_->[1]) for [ a => 'junk' ], [ b => '[]' ], [ c => '{"val": 1}' ], [ d => '{"key": "old", "val": 1, "exp": 5}' ], [ e => '' ];
    mkdir "$dir/f.cache" or die $!;
    spew("$dir/notes.txt", 'x');
    Lyn::Cache->put('good', 1);
    is_deeply([ map { $_->{key} } @{ studio($app, 'cache')->{entries} } ], ['good'], 'only what is one of its entries');
    # Expired files go after a thousand writes, others stay
    my $store = Lyn::Cache->store;
    $store->{writes} = 1000;
    Lyn::Cache->put('next', 1);
    ok(!-e "$dir/d.cache", 'an expired file is removed') and ok(-e "$dir/notes.txt", 'nothing else');
    my $memory = Lyn::Cache->use_store(Lyn::Cache::MemoryStore->new);
    Lyn::Cache->put("old$_", 1, ttl => -1) for 1 .. 999;
    Lyn::Cache->put('new', 1);
    is_deeply([ keys %{ $memory->{data} } ], ['new'], 'in memory too');
    Lyn::Cache->use_store(Lyn::Cache::FileStore->new($dir));
    system('rm', '-rf', $dir);
    my $c = studio($app, 'cache');
    like($c->{error}, qr/Cannot read the cache directory/, 'a folder that is gone') and is_deeply($c->{entries}, [], 'has no entries');
    Lyn::Cache->reset;
};

subtest 'a queue that other processes use' => sub {
    my ($app) = app();
    my $dir = tempdir(CLEANUP => 1);
    my $other = Lyn::Queue::Manager->new(storage_dir => $dir);
    my $mine  = Lyn::Queue->use_directory($dir);
    my @done;
    $_->define('job', sub ($p, $j) { push @done, $p->{n}; die "bad $p->{n} </b>\n" if $p->{fail}; $j->progress(40, "Привет"); return 1 }, max_attempts => 1) for $mine, $other;
    my @id = map { $other->dispatch('job', { n => $_, fail => $_ == 2 }) } 1 .. 3;
    is_deeply([ map { $_->{id} } @{ studio($app, 'queue')->{jobs} } ], \@id, 'jobs of another process');
    is(studio($app, 'queue/work', { maxJobs => 2 })->{processed}, 2, 'worked here');
    is_deeply(\@done, [ 1, 2 ], 'the next ones');
    is($other->work_next->{id}, $id[2], 'the other process takes what is left') and is($other->work_next, undef, 'and nothing twice');
    my $q = studio($app, 'queue');
    is_deeply([ @{ $q->{stats} }{qw(pending failed)}, $q->{failed}[0]{error_message} ], [ 0, 1, 'bad 2 </b>' ], 'and Studio knows');
    is($q->{progress}[0]{message}, 'Привет', 'progress') or diag explain $q->{progress};
    # The other process removes one while this one looks at it
    is_deeply($other->forget($id[1]), [ $id[1] ], 'forgotten there');
    is_deeply(studio($app, 'queue')->{failed}, [], 'gone here');
    is((studio($app, 'queue/retry', { id => $id[1] }))[0], 404, 'and not to be retried');
    my $gone = $mine->dispatch('job', { n => 9 });
    unlink "$dir/$gone.json";
    is(studio($app, 'queue/work', {})->{processed}, 0, 'a job whose file is gone is not run');
    is_deeply(studio($app, 'queue')->{jobs}, [], 'nor listed');
    # A worker that died
    my $lost = $mine->dispatch('job', { n => 4 });
    my $rec = $other->_read_job("$lost.json");
    @$rec{qw(status attempts reserved_until)} = ('running', 1, time() - 5);
    $other->_persist($rec);
    is(studio($app, 'queue/work', {})->{processed}, 0, 'its job had one try');
    like(studio($app, 'queue')->{failed}[0]{error_message}, qr/The worker stopped before the job ended/, 'and failed');
    # Two clicks on retry
    my @pids = map {
        my $pid = fork // die $!;
        if (!$pid) { my ($status) = studio($app, 'queue/retry', { id => $lost }); require POSIX; POSIX::_exit($status == 200 ? 1 : 0) }
        $pid;
    } 1 .. 4;
    my $ok = 0;
    for (@pids) { waitpid $_, 0; $ok += $? >> 8 }
    is($ok, 1, 'of four retries at once, one does it');
    is(studio($app, 'queue')->{stats}{pending}, 1, 'and the job waits once');
    # Junk in the folder
    spew("$dir/job_junk.json", 'x');
    spew("$dir/job_00ff.json", '{}');
    is((studio($app, 'queue'))[0], 200, 'files that are no jobs');
    Lyn::Queue->reset;
};

subtest 'the request history' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $app = Lyn::Http::App->from_dir(app_dir('ui/pages/index.lynp' => <<'LYNP'), dev => 1);
sub login($email, $password) { return { ok => 1 }; }
sub Home() { my $n = state(1); return <h1 onClick={sub { $n = login('a', 'b'); }}>Hi {$n}</h1>; }
LYNP
    my $p = Lyn::Dev::Profiler->new(cache_dir => $dir, project => $app->project);
    my $request = sub ($method, $path, %o) {
        my ($at, $query) = split /\?/, $path, 2;
        open my $in, '<', \(my $body = $o{body} // '');
        return Lyn::Http::Request->from_psgi({ REQUEST_METHOD => $method, PATH_INFO => $at, QUERY_STRING => $query // '', REMOTE_ADDR => '127.0.0.1', CONTENT_LENGTH => length $body, CONTENT_TYPE => $o{type} // '',
            'psgi.input' => $in, 'psgi.url_scheme' => 'http', HTTP_HOST => 'localhost', %{ $o{env} // {} } });
    };
    my $entry = sub ($method, $path, %o) {
        my $req = $request->($method, $path, %o);
        $p->record(request => $req, response => $o{response} // Lyn::Http::Response->json({ ok => 1 }), queries => $o{queries} // [], duration_ms => 1.234, error => $o{error}, route => $o{route});
        return $p->entries->[0];
    };
    my $S = 'hunter2-Ünï';
    my $bytes = $S; utf8::encode($bytes);
    my $hash = '$2y$10$abcdefghijklmnopqrstuuABCDEFGHIJKLMNOPQRSTUVWXYZ01234';
    my $jwt = 'eyJhbGciOi.eyJzdWIiOi.c2ln';
    my %cases = (
        'JSON'            => [ 'POST', '/login', body => JSON::PP->new->utf8->encode({ user => 'ada', password => $S, list => [ { api_key => $S } ] }), type => 'application/json' ],
        'JSON, cut off'   => [ 'POST', '/login', body => qq({"user": "ada", "password": "$bytes"), type => 'application/json' ],
        'a list, cut off' => [ 'POST', '/login', body => qq({"fn": "login", "args": ["ada", "$bytes"), type => 'application/json' ],
        'a form'          => [ 'POST', '/login', body => 'user=ada&password=hunter2-%C3%9Cn%C3%AF', type => 'application/x-www-form-urlencoded' ],
        'parts'           => [ 'POST', '/login', body => qq(--b\r\nContent-Disposition: form-data; name="user"\r\n\r\nada\r\n--b\r\nContent-Disposition: form-data; name="password"\r\n\r\n$bytes\r\n--b\r\nContent-Disposition: form-data; name="f"; filename="a.txt"\r\n\r\nxyz\r\n--b--\r\n), type => 'multipart/form-data; boundary=b' ],
        'parts, unread'   => [ 'POST', '/login', body => qq(--b\r\nContent-Disposition: form-data; name="password"\r\n\r\n$bytes\r\n--b--), type => 'text/plain' ],
        'a call'          => [ 'POST', '/_lyn/rpc', body => JSON::PP->new->utf8->encode({ fn => 'login', args => [ 'ada', $S ] }), type => 'application/json' ],
        'some calls'      => [ 'POST', '/_lyn/rpc', body => JSON::PP->new->utf8->encode({ batch => [ { fn => 'login', args => [ 'ada', $S ] }, 5, { fn => 'nope', args => [ $S, 7, undef ] }, { fn => ['x'] } ] }), type => 'application/json' ],
        'the address'     => [ 'GET', '/login?user=ada&token=hunter2-%C3%9Cn%C3%AF&x=1' ],
        'headers'         => [ 'GET', '/login', env => { HTTP_AUTHORIZATION => "Bearer $bytes", HTTP_COOKIE => "a=$bytes", HTTP_X_API_KEY => $bytes, HTTP_REFERER => "http://a/?password=$bytes" } ],
        'the answer'      => [ 'POST', '/login?password=hunter2-%C3%9Cn%C3%AF', response => Lyn::Http::Response->html("<p>ada: $S, $hash $jwt</p><input name=\"password\" value=\"$S\"><a href=\"/_lyn/files/signed-link?x=1\">") ],
        'SQL'             => [ 'GET', '/login', queries => [
            { sql => 'INSERT INTO users (name, password) VALUES (?, ?), (?, ?)', bindings => [ 'ada', $S, 'bob', $S ], ms => 1 }, { sql => 'UPDATE users SET "api_key" = ? WHERE id IN (?, ?) AND note = ?', bindings => [ $S, 1, 2, $hash ], ms => 2.5, rows => 3 },
            { sql => "SELECT 1 WHERE a = '$hash?' AND token = ?", bindings => [$S], ms => 0, error => "bad\n" } ] ],
        'SQL and address' => [ 'GET', '/login?token=hunter2-%C3%9Cn%C3%AF', queries => [ { sql => "SELECT '$S' AS x, ? AS y", bindings => [$S], ms => 1, error => "no $S" } ], error => "it said $S" ],
        'the route'       => [ 'GET', "/reset/x", route => { kind => 'page', pattern => '/reset/:token', handler => 'Reset', params => { token => $S } }, error => "for $S" ],
    );
    for my $what (sort keys %cases) {
        my $text = JSON::PP->new->canonical->encode($entry->(@{ $cases{$what} }));
        unlike($text, qr/hunter2|\Q$hash\E|\Q$jwt\E|signed-link/, "$what: no secret") or diag $text;
        like($text, $what =~ /headers|route|address\z|a list|unread/ ? qr/"path":/ : qr/ada/, 'the rest is there') or diag $text;
    }
    unlike(slurp("$dir/studio-profiler.jsonl"), qr/hunter2/, 'none in the file');
    is((stat "$dir/studio-profiler.jsonl")[2] & 0777, 0600, 'which is for this user');
    # Which column a value of a statement goes to, whatever stands between
    for my $case (
        [ 'INSERT INTO users (id, name, password) VALUES (1, ?, ?)', 'ada', $S ],
        [ q{INSERT INTO users (id, name, password) VALUES (NULL, 'a, (b?', ?), (2, ?, lower(trim(?)))}, $S, 'bob', $S ],
        [ 'INSERT OR REPLACE INTO "my (odd?) table" ("a,b", password, note) VALUES (coalesce(?, ?), ?, ?) ON CONFLICT (note) DO UPDATE SET password = ?, note = ? RETURNING id', 'ada', 'x', $S, 'n', $S, 'n' ],
        [ 'REPLACE INTO `users` (password, name) VALUES (?, ?)', $S, 'ada' ],
        [ "INSERT INTO users (name, password) -- who? (and what?)\nSELECT ?, ? FROM t WHERE token = ? AND name = ?", 'ada', $S, $S, 'bob' ],
        [ 'UPDATE users SET name = /* ? */ ?, password = crypt(?, gen_salt(?)), n = ? WHERE id IN (?, ?)', 'ada', $S, $S, 1, 2, 3 ],
        [ 'SELECT ? AS a FROM users WHERE token IN (?, ?) OR "api_key" LIKE ?', 'ada', $S, $S, $S ],
    ) {
        my ($sql, @values) = @$case;
        my $kept = $entry->('GET', '/sql', queries => [ { sql => $sql, bindings => \@values, ms => 1 } ])->{queries}[0]{bindings};
        is_deeply($kept, [ map { $_ eq $S ? "\x{2022}" x 8 : $_ } @values ], $sql) or diag explain $kept;
    }
    my $long = $entry->('POST', '/a', body => 'é' x 40_000, type => 'text/plain', response => Lyn::Http::Response->text('ж' x 90_000));
    ok(length($long->{params}{body}) < 5000 && length($long->{response}{preview}) < 600, 'long texts are cut') and is($long->{response}{size}, 180_000, 'and their size is kept');
    is($entry->('GET', '/a', response => Lyn::Http::Response->new(status => 200, body => "\0\1\2", headers => { 'Content-Type' => 'image/png' }))->{response}{preview}, '(binary)', 'a picture');
    my $big = $entry->('POST', '/a', body => JSON::PP->new->encode({ (map { ("k$_" => $_) } 1 .. 150), list => [ 1 .. 150 ], deep => [ [ [ [ [ [ [ [1] ] ] ] ] ] ] ], text => 'x' x 3000 }), type => 'application/json')->{params}{body};
    is(scalar(keys %$big), 101, 'a hundred keys, and how many more') and is($big->{"\x{2026}"}, '(53 more)', 'there are');
    is($entry->('GET', '/a', queries => [ map { { sql => 'SELECT 1', ms => 1 } } 1 .. 70 ])->{queryCount}, 70, 'all queries are counted') and is(scalar @{ $p->entries->[0]{queries} }, 50, 'fifty kept');
    $entry->('GET', "/n$_") for 1 .. 170;
    is(scalar @{ $p->entries }, 80, 'the last eighty') and is($p->entries->[0]{path}, '/n170', 'the newest first');
    cmp_ok(scalar(() = slurp("$dir/studio-profiler.jsonl") =~ /\n/g), '<=', 160, 'the file does not grow for ever');
    is(Lyn::Dev::Profiler->new(cache_dir => $dir)->entries->[0]{path}, '/n170', 'another process reads them');
    spew("$dir/studio-profiler.jsonl", "junk\n[1]\n\n" . '{"path": "/ok"}' . "\n");
    is_deeply([ map { $_->{path} } @{ $p->entries } ], ['/ok'], 'a file with junk in it');
    is_deeply($p->clear->entries, [], 'cleared');
    # Where no file can be written: kept in memory
    spew("$dir/file", '');
    for my $none ("$dir/file/x", undef) {
        $p = Lyn::Dev::Profiler->new(cache_dir => $none, max => 3);
        $entry->('GET', "/m$_") for 1 .. 5;
        is_deeply([ map { $_->{path} } @{ $p->entries } ], [ '/m5', '/m4', '/m3' ], 'without a folder, in memory');
        is_deeply($p->clear->entries, [], 'cleared too');
    }
    symlink "$dir/target", "$dir/studio-profiler.jsonl";
    $p = Lyn::Dev::Profiler->new(cache_dir => $dir);
    $entry->('GET', '/l');
    ok(!-e "$dir/target", 'not through a link') and is($p->entries->[0]{path}, '/l', 'but in memory');
};

done_testing;
