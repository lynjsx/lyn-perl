use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use File::Spec;
use IO::Socket::INET;
use JSON::PP qw(encode_json decode_json);

use Lyn::Auth;
use Lyn::Cache;
use Lyn::Config;
use Lyn::Db;
use Lyn::Env;
use Lyn::Errors;
use Lyn::Http::DevServer;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Mail;
use Lyn::Permissions;
use Lyn::Project;
use Lyn::Queue;
use Lyn::Schedule;
use Lyn::Service;
use Lyn::Storage;

# ---------------------------------------------------------------------------
# 1. Lyn::Errors, Lyn::Env, Lyn::Config
# ---------------------------------------------------------------------------
subtest 'Errors, Env, Config coverage' => sub {
    my $e = Lyn::Error->new('base err', code => 1);
    is("$e", 'base err', 'Lyn::Error stringifies');
    is($e->message, 'base err', 'Lyn::Error->message');

    my $ce = Lyn::CompileError->new('bad syntax', file => 'x.lynp', line => 3, col => 2);
    is($ce->raw_message, 'bad syntax', 'CompileError->raw_message');

    my $ve = Lyn::ValidationError->new({ name => 'required' }, 'Bad input');
    is($ve->message, 'Bad input', 'ValidationError hashref form');
    is($ve->errors->{name}, 'required', 'ValidationError errors');

    my $ae = Lyn::AuthError->new('No access', 403);
    is($ae->status, 403, 'AuthError status');
    is($ae->message, 'No access', 'AuthError message');

    # Env: single-quoted value in .env and require() success
    my $dir = tempdir(CLEANUP => 1);
    open my $efh, '>', "$dir/.env" or die $!;
    print $efh "COV_SINGLE='single value'\n";
    close $efh;
    local $ENV{COV_SINGLE};
    Lyn::Env->load("$dir/.env", overwrite => 1);
    is(Lyn::Env->require_key('COV_SINGLE'), 'single value', 'Env parses single quotes and require_key returns value');

    # Config: lyn.json with bootstrap + port/host accessors
    open my $cfh, '>', "$dir/lyn.json" or die $!;
    print $cfh encode_json({
        title     => 'CovApp',
        port      => 9123,
        host      => '0.0.0.0',
        bootstrap => 'boot.pl',
    });
    close $cfh;
    my $cfg = Lyn::Config->load($dir);
    is($cfg->port, 9123, 'Config->port');
    is($cfg->host, '0.0.0.0', 'Config->host');
    like($cfg->bootstrap, qr/boot\.pl\z/, 'Config loads relative bootstrap');
};

# ---------------------------------------------------------------------------
# 2. Lyn::Schedule & Lyn::Queue
# ---------------------------------------------------------------------------
subtest 'Schedule and Queue coverage' => sub {
    Lyn::Schedule->reset;
    Lyn::Schedule->every_five_minutes('t5', sub { '5m' });
    Lyn::Schedule->hourly('th', sub { '1h' }, minute => 15);
    Lyn::Schedule->weekly('tw', sub { '1w' }, hhmm => '09:30', day => 2);
    Lyn::Schedule->cron('range_job', '10-20 * * * *', sub { 'rng' });
    is(scalar(@{ Lyn::Schedule->tasks }), 4, 'Schedule->tasks');

    # Match minute=15, hour=9, day=2 (Tuesday: 2025-01-07 09:15:00 local)
    require Time::Local;
    my $ts = Time::Local::timelocal(0, 15, 9, 7, 0, 2025);
    my $ran = Lyn::Schedule->run_due($ts);
    my %did = map { $_ => 1 } @$ran;
    ok($did{t5} && $did{th} && $did{range_job}, 'Schedule ran 5m, hourly, and range jobs');
    ok(!$did{tw}, 'weekly job did not run at 09:15');
    Lyn::Schedule->reset;

    # Queue: work_next, JobContext accessors, and retry backoff
    my $qdir = tempdir(CLEANUP => 1);
    Lyn::Queue->use_directory($qdir);
    my @seen;
    Lyn::Queue->define('cov_retry', sub ($payload, $job) {
        push @seen, {
            id       => $job->id,
            name     => $job->name,
            payload  => $job->payload,
            attempts => $job->attempts,
        };
        die "temporary failure\n" if $job->attempts == 1;
        return { done => 1 };
    });

    my $jid = Lyn::Queue->dispatch('cov_retry', { v => 42 }, max_attempts => 3);
    my $r1 = Lyn::Queue->work_next;
    ok($r1, 'work_next processed attempt 1');
    is($seen[0]{id}, $jid, 'JobContext->id');
    is($seen[0]{name}, 'cov_retry', 'JobContext->name');
    is($seen[0]{payload}{v}, 42, 'JobContext->payload');
    is($seen[0]{attempts}, 1, 'JobContext->attempts');
    my $p1 = Lyn::Queue->progress($jid);
    is($p1->{status}, 'queued', 'failed job with remaining attempts requeued');
    like($p1->{message}, qr/Retry 1\/3/, 'retry message recorded');
    Lyn::Queue->reset;
};

# ---------------------------------------------------------------------------
# 3. Lyn::Auth
# ---------------------------------------------------------------------------
{
    package CovAuthObj;
    sub new { bless { ab => $_[1] }, $_[0] }
    sub has_ability { my ($s, $a) = @_; return $s->{ab}{$a} ? 1 : 0 }
}

subtest 'Auth coverage' => sub {
    local $ENV{LYN_APP_SECRET} = 'cov-secret-key-for-auth-tests-123456';
    Lyn::Auth->reset;
    Lyn::Permissions->reset;

    my $tok = Lyn::Auth->random_token(16);
    ok(length($tok) >= 16, 'Auth->random_token');

    is(Lyn::Auth->check, 0, 'Auth->check false before login');
    Lyn::Auth->login({ id => 1, role => 'admin' });
    is(Lyn::Auth->check, 1, 'Auth->check true after login');

    Lyn::Auth->configure(current_user_resolver => sub { { id => 2, role => 'editor' } });
    Lyn::Auth->define_gate('edit', sub ($u) { ($u->{role} // '') eq 'editor' });
    ok(exists Lyn::Auth->gates->{edit}, 'Auth->gates');

    # Positional allows($ability, $user) without class prefix
    ok(Lyn::Auth::allows('edit', { role => 'editor' }), 'positional allows() works');
    ok(Lyn::Auth->allows('deploy', CovAuthObj->new({ deploy => 1 })), 'blessed user has_ability true');
    ok(!Lyn::Auth->allows('deploy', CovAuthObj->new({})), 'blessed user has_ability false');

    # csrf_middleware with form _token
    my $csrf_tok = Lyn::Auth->generate_csrf_token;
    my $csrf_mw  = Lyn::Auth->csrf_middleware;
    my $form_req = Lyn::Http::Request->new(
        method  => 'POST',
        path    => '/submit',
        headers => {
            'cookie'       => "XSRF-TOKEN=$csrf_tok",
            'content-type' => 'application/x-www-form-urlencoded',
        },
        body    => "_token=$csrf_tok",
    );
    my $res = $csrf_mw->($form_req, sub ($r) { Lyn::Http::Response->text('ok') });
    is($res->status, 200, 'csrf_middleware accepts form _token');

    # session_middleware
    my $sess_cookie = Lyn::Auth->encode_session({ id => 9, name => 'Ada' });
    my $sess_mw     = Lyn::Auth->session_middleware;
    my $sreq = Lyn::Http::Request->new(
        method  => 'GET',
        path    => '/',
        headers => { cookie => "lyn_session=$sess_cookie" },
    );
    my $seen_user;
    $sess_mw->($sreq, sub ($r) { $seen_user = $r->user; Lyn::Http::Response->text('ok') });
    is($seen_user->{name}, 'Ada', 'session_middleware decodes session cookie into req->user');

    Lyn::Auth->reset;
};

# ---------------------------------------------------------------------------
# 4. Lyn::Db (native DBI-style mock, query builder edges, Model base)
# ---------------------------------------------------------------------------
{
    package CovFakeSth;
    sub new { bless { rows => $_[1] // [], exec_log => $_[2], affected => $_[3] // 1 }, $_[0] }
    sub execute { my ($s, @p) = @_; push @{ $s->{exec_log} }, \@p; return $s->{affected} }
    sub fetchrow_hashref { my ($s) = @_; return shift @{ $s->{rows} } }

    package CovFakeDbi;
    sub new { bless { log => [], next_rows => [] }, $_[0] }
    sub last_insert_id { 41 }
    sub prepare {
        my ($s, $sql) = @_;
        push @{ $s->{log} }, $sql;
        my $rows = $s->{next_rows};
        $s->{next_rows} = [];
        return CovFakeSth->new($rows, $s->{params_log} //= [], $s->{affected});
    }

    package CovBadModel;
    our @ISA = ('Lyn::Db::Model');

    package CovItemModel;
    our @ISA = ('Lyn::Db::Model');
    sub table_name { 'cov_items' }
}

subtest 'Db native adapter, query edges, and Model base' => sub {
    eval { Lyn::Db->connection('missing_conn_xyz') };
    like($@, qr/No Lyn::Db connection/, 'missing connection dies');

    # Native DBI-like connection path
    my $dbh = CovFakeDbi->new;
    my $native_conn = bless { driver => 'mysql', native => $dbh }, 'Lyn::Db::Connection';
    is($native_conn->quote_val(JSON::PP::true), '1', 'quote_val true');
    is($native_conn->quote_val(JSON::PP::false), '0', 'quote_val false');
    ok($native_conn->execute('UPDATE t SET a = ?', [1]), 'native execute');
    $dbh->{next_rows} = [ { id => 1, name => 'x' }, { id => 2, name => 'y' } ];
    my $rows = $native_conn->query('SELECT * FROM t WHERE id > ?', [0]);
    is(scalar(@$rows), 2, 'native query returns hashref rows');

    # QueryBuilder insert + delete_count on non-sqlite_cli driver
    my $qb = Lyn::Db::Query->new($native_conn, 'items');
    is($qb->insert({ name => 'z' }), 41, "non-sqlite_cli insert executes and returns the handle's last_insert_id");

    $dbh->{affected} = 3;    # (DBI: the rows a statement changed, 0E0 for none, -1 when the driver can't tell)
    my $qb2 = Lyn::Db::Query->new($native_conn, 'items')->select('id', 'name')->where_in('id', []);
    my $del = $qb2->delete_count;
    is($del, 3, 'delete_count is what the driver says');
    like($dbh->{log}[-1], qr/1 = 0/, 'where_in empty generates 1 = 0');
    ($dbh->{affected}, my $one) = ('0E0', Lyn::Db::Query->new($native_conn, 'items')->where('id', 1));
    is($one->update_count({ name => 'y' }), 0, 'no row');
    is($one->insert({ name => 'y' }), undef, 'a new row the database left out has no id');
    $dbh->{affected} = -1;
    is($one->update_count({ name => 'y' }), undef, 'a driver that does not tell');
    is($one->insert({ name => 'y' }), 41, '... has taken the row');
    delete $dbh->{affected};

    # Real SQLite test for select/offset + Model base methods
    my $dbdir = tempdir(CLEANUP => 1);
    Lyn::Db->connect("$dbdir/test.sqlite");
    Lyn::Db->connection->execute('CREATE TABLE cov_items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)');
    Lyn::Db->table('cov_items')->insert({ name => 'a' });
    Lyn::Db->table('cov_items')->insert({ name => 'b' });
    Lyn::Db->table('cov_items')->insert({ name => 'c' });

    my $sel = Lyn::Db->table('cov_items')->select('name')->order_by('id', 'ASC')->limit(1)->offset(1)->get;
    is($sel->[0]{name}, 'b', 'select + offset works');

    eval { CovBadModel->table_name };
    like($@, qr/must override table_name/, 'Model base table_name dies');
    is(CovItemModel->live_channel, undef, 'Model base live_channel is undef');
    is(scalar(@{ CovItemModel->all }), 3, 'Model->all');
    is(CovItemModel->where('name', 'c')->first->{name}, 'c', 'Model->where');
    Lyn::Db->reset;
};

# ---------------------------------------------------------------------------
# 5. Lyn::Cache (MemoryStore, FileStore, RedisStore with loopback mock server)
# ---------------------------------------------------------------------------
subtest 'Cache MemoryStore, FileStore, and RedisStore' => sub {
    Lyn::Cache->reset;
    my $mem = Lyn::Cache::MemoryStore->new;
    is(Lyn::Cache->use_store($mem), $mem, 'Cache->use_store');
    Lyn::Cache->put('exp', 'soon', ttl => 1);
    $mem->{data}{exp}{exp} = time() - 10;
    is(Lyn::Cache->get('exp'), undef, 'MemoryStore expires stale entry');
    Lyn::Cache->put('keep', 1);
    Lyn::Cache->flush;
    is(Lyn::Cache->get('keep'), undef, 'Cache->flush clears MemoryStore');

    # FileStore
    my $cdir = tempdir(CLEANUP => 1);
    my $fs = Lyn::Cache::FileStore->new($cdir);
    is($fs->remember('r1', sub { 'computed' }), 'computed', 'FileStore->remember computes');
    is($fs->remember('r1', sub { 'nope' }),     'computed', 'FileStore->remember hits cache');
    is($fs->increment('cnt', 5), 5, 'FileStore->increment');
    is($fs->increment('cnt', 2), 7, 'FileStore->increment again');
    $fs->put('stale', 'v', ttl => 1);
    # Backdate expiration inside file
    my $sp = $fs->_path('stale');
    open my $sfh, '>', $sp or die $!;
    print $sfh encode_json({ val => 'v', exp => time() - 5 });
    close $sfh;
    is($fs->get('stale'), undef, 'FileStore expires stale file');
    ok($fs->forget('r1'), 'FileStore->forget');
    is($fs->get('r1'), undef, 'FileStore->forget removed key');

    # RedisStore against forked loopback RESP mock server
    my $srv = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,
        Proto     => 'tcp',
        Listen    => 16,
        ReuseAddr => 1,
    ) or die "Redis mock listen: $!";
    my $port = $srv->sockport;

    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
        my %kv;
        my $read_cmd = sub ($c) {
            my $hdr = <$c>;
            return undef unless defined $hdr;
            $hdr =~ s/\r?\n\z//;
            return undef unless $hdr =~ /\A\*(\d+)\z/;
            my $n = int($1);
            my @args;
            for (1 .. $n) {
                my $lenline = <$c>;
                $lenline =~ s/\r?\n\z//;
                my ($len) = $lenline =~ /\A\$(\d+)\z/;
                my $buf = '';
                read($c, $buf, $len) if $len > 0;
                read($c, my $crlf, 2);
                push @args, $buf;
            }
            return \@args;
        };
        while (my $c = $srv->accept) {
            binmode($c, ':raw');
            while (my $args = $read_cmd->($c)) {
                my $cmd = uc($args->[0] // '');
                if ($cmd eq 'AUTH') {
                    print $c "+OK\r\n";
                } elsif ($cmd eq 'SET') {
                    $kv{ $args->[1] } = $args->[2];
                    print $c "+OK\r\n";
                } elsif ($cmd eq 'SETEX') {
                    $kv{ $args->[1] } = $args->[3];
                    print $c "+OK\r\n";
                } elsif ($cmd eq 'GET') {
                    my $k = $args->[1];
                    if ($k eq 'lyn:rawstr') {
                        print $c "\$9\r\nnot-json!\r\n";
                    } elsif (exists $kv{$k}) {
                        my $v = $kv{$k};
                        print $c '$' . length($v) . "\r\n$v\r\n";
                    } else {
                        print $c "\$-1\r\n";
                    }
                } elsif ($cmd eq 'INCRBY') {
                    my $k = $args->[1];
                    $kv{$k} = ($kv{$k} // 0) + int($args->[2]);
                    print $c ":$kv{$k}\r\n";
                } elsif ($cmd eq 'EXPIRE') {
                    print $c ":1\r\n";
                } elsif ($cmd eq 'DEL') {
                    delete @kv{ @$args[1 .. $#$args] };
                    print $c ":1\r\n";
                } elsif ($cmd eq 'ZRANGE') {
                    print $c "*0\r\n";
                } elsif ($cmd eq 'SCAN') {
                    print $c "*2\r\n\$1\r\n0\r\n*" . keys(%kv) . "\r\n" . join('', map { '$' . length($_) . "\r\n$_\r\n" } sort keys %kv);
                } elsif ($cmd eq 'SHUTDOWN') {
                    exit 0;
                } elsif ($cmd eq 'ARRAYTEST') {
                    print $c "*2\r\n\$1\r\na\r\n\$1\r\nb\r\n";
                } elsif ($cmd eq 'NULLARRAY') {
                    print $c "*-1\r\n";
                } elsif ($cmd eq 'ERRTEST') {
                    print $c "-ERR bad\r\n";
                } elsif ($cmd eq 'RAWTEST') {
                    print $c "?weird\r\n";
                } elsif ($cmd eq 'EOFTEST') {
                    last;
                } else {
                    print $c "+OK\r\n";
                }
            }
            close $c;
        }
        close $srv;
        exit 0;
    }
    close $srv;

    my $rs = Lyn::Cache::RedisStore->new(host => '127.0.0.1', port => $port, password => 'pw');
    is($rs->put('k1', { a => 1 }), { a => 1 }, 'RedisStore put without ttl') if 0;
    is_deeply($rs->put('k1', { a => 1 }), { a => 1 }, 'RedisStore put without ttl');
    is_deeply($rs->get('k1'), { a => 1 }, 'RedisStore get json');
    is($rs->put('k2', 'val2', ttl => 30), 'val2', 'RedisStore put with ttl (SETEX)');
    is($rs->get('missing'), undef, 'RedisStore get nil');
    is($rs->get('rawstr'), 'not-json!', 'RedisStore get non-json raw fallback');
    is($rs->remember('rem', sub { 'fresh' }, ttl => 10), 'fresh', 'RedisStore remember miss');
    is($rs->remember('rem', sub { 'other' }, ttl => 10), 'fresh', 'RedisStore remember hit');
    is($rs->increment('n', 3, ttl => 60), 3, 'RedisStore increment with EXPIRE');
    is($rs->forget('k1'), 1, 'RedisStore forget');
    is($rs->flush, 1, 'RedisStore flush');
    is($rs->get('k2'), undef, 'RedisStore flush deletes the keys');
    is_deeply($rs->command('ARRAYTEST'), ['a', 'b'], 'RedisStore RESP array');
    is($rs->command('NULLARRAY'), undef, 'RedisStore RESP null array');
    eval { $rs->command('ERRTEST') };
    like($@, qr/Redis error: ERR bad/, 'RedisStore RESP error dies');
    is($rs->command('RAWTEST'), 'weird', 'RedisStore RESP unknown prefix fallback');
    # (not undef: the session revocation check would read it as "not revoked")
    is(eval { $rs->command('EOFTEST'); 1 }, undef, 'RedisStore RESP EOF is an error');
    like($@, qr/no reply/, 'RedisStore RESP EOF says so');
    is(eval { $rs->command('SHUTDOWN'); 1 }, undef, 'the mock server ends');
    waitpid($pid, 0);
    Lyn::Cache->reset;
};

# ---------------------------------------------------------------------------
# 6. Lyn::Mail (reset, deliver_component, ArrayDriver->clear, SmtpDriver)
# ---------------------------------------------------------------------------
subtest 'Mail deliver_component and SmtpDriver' => sub {
    my $pdir = tempdir(CLEANUP => 1);
    mkdir "$pdir/ui";
    mkdir "$pdir/ui/components";
    open my $cfh, '>', "$pdir/ui/components/Welcome.lynp" or die $!;
    print $cfh <<'LYNP';
sub Welcome ($name = 'World') {
    return <h1>Hello {$name}</h1>;
}
LYNP
    close $cfh;

    my $proj = Lyn::Project->new(Lyn::Config->new(root => $pdir));
    $proj->load;

    Lyn::Mail->reset;
    Lyn::Mail->deliver_component(
        project   => $proj,
        component => 'Welcome',
        props     => { name => 'Ada' },
        to        => 'ada@example.com',
        subject   => 'Welcome!',
    );
    is(scalar(@{ Lyn::Mail->driver->sent }), 1, 'deliver_component sent 1 message');
    like(Lyn::Mail->driver->sent->[0]{html}, qr/Hello Ada/, 'deliver_component rendered HTML');
    Lyn::Mail->driver->clear;
    is(scalar(@{ Lyn::Mail->driver->sent }), 0, 'ArrayDriver->clear empties sent');

    # SmtpDriver against loopback mock SMTP server
    my $srv = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,
        Proto     => 'tcp',
        Listen    => 8,
        ReuseAddr => 1,
    ) or die "SMTP mock listen: $!";
    my $port = $srv->sockport;

    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
        for my $i (1 .. 3) {
            my $c = $srv->accept or last;
            binmode($c, ':raw');
            print $c "220 mock.local ESMTP\r\n";
            while (my $line = <$c>) {
                if ($line =~ /\AEHLO/i) {
                    print $c "250-mock.local\r\n250 SIZE 100000\r\n";
                } elsif ($line =~ /\AMAIL FROM/i) {
                    if ($i == 3) {
                        print $c "550 Rejected\r\n";
                        last;
                    }
                    print $c "250 OK\r\n";
                } elsif ($line =~ /\ARCPT TO/i) {
                    print $c "250 OK\r\n";
                } elsif ($line =~ /\ADATA/i) {
                    print $c "354 End data with <CR><LF>.<CR><LF>\r\n";
                    while (my $dl = <$c>) {
                        last if $dl eq ".\r\n";
                    }
                    print $c "250 Queued\r\n";
                } elsif ($line =~ /\AQUIT/i) {
                    print $c "221 Bye\r\n";
                    last;
                }
            }
            close $c;
        }
        close $srv;
        exit 0;
    }
    close $srv;

    my $smtp = Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => $port, domain => 'test.local');
    ok($smtp->deliver({
        from    => 'sender@example.com',
        to      => ['a@example.com', 'b@example.com'],
        subject => "Héllo UTF-8",
        html    => "<p>Hi</p>\n.dotline",
    }), 'SmtpDriver delivers HTML email with UTF-8 subject');

    ok($smtp->deliver({
        from    => 'sender@example.com',
        to      => 'c@example.com',
        subject => 'Plain ASCII',
        text    => 'Hello plain',
    }), 'SmtpDriver delivers plain text email');

    eval {
        $smtp->deliver({
            from    => 'sender@example.com',
            to      => 'c@example.com',
            subject => 'Will fail',
            text    => 'fail',
        });
    };
    like($@, qr/SMTP error: 550/, 'SmtpDriver dies on 550 error');

    eval { Lyn::Mail::SmtpDriver::_cmd(undef, "BAD\r\nLINE", '250') };
    like($@, qr/line break/, 'SmtpDriver rejects CRLF in command');

    waitpid($pid, 0);
    Lyn::Mail->reset;
};

# ---------------------------------------------------------------------------
# 7. Lyn::Storage (disk, reset, S3Disk HTTP put/get/delete_key) & Lyn::Service
# ---------------------------------------------------------------------------
subtest 'Storage S3Disk and Service RPC via loopback HTTP server' => sub {
    Lyn::Storage->reset;
    eval { Lyn::Storage->disk('nope') };
    like($@, qr/not registered/, 'Storage->disk dies when missing');

    # Single loopback DevServer handling both S3 endpoints and Service RPC endpoints
    my %store;
    my $svc_secret = 'svc-shared-secret-999';
    my $psgi = sub ($env) {
        my $m    = $env->{REQUEST_METHOD};
        my $path = $env->{PATH_INFO};
        my $body = '';
        if (my $in = $env->{'psgi.input'}) {
            local $/;
            $body = <$in> // '';
        }
        if ($path eq '/_lyn/rpc') {
            my $req = decode_json($body);
            if ($req->{fn} eq 'add') {
                my $sig = $env->{HTTP_X_LYN_SERVICE_SIG};
                my $ts  = $env->{HTTP_X_LYN_SERVICE_TS};
                my $ok  = Lyn::Service->verify_request($body, $sig, $ts, $svc_secret,
                    nonce => $env->{HTTP_X_LYN_SERVICE_NONCE}, method => $m, path => $path);
                return [ 401, ['Content-Type' => 'application/json'], [ encode_json({ ok => JSON::PP::false, error => 'Bad sig' }) ] ]
                    unless $ok;
                my ($a, $b) = @{ $req->{args} };
                return [ 200, ['Content-Type' => 'application/json'], [ encode_json({ ok => JSON::PP::true, result => $a + $b }) ] ];
            }
            if ($req->{fn} eq 'fail_json') {
                return [ 200, ['Content-Type' => 'application/json'], [ encode_json({ ok => JSON::PP::false, error => 'boom from rpc' }) ] ];
            }
            return [ 500, ['Content-Type' => 'text/plain'], [ 'Server Error' ] ];
        }
        # S3 mock routes
        if ($m eq 'PUT') {
            return [ 500, ['Content-Type' => 'text/plain'], ['err'] ] if $path =~ /fail_put/;
            $store{$path} = $body;
            return [ 200, ['Content-Type' => 'text/plain'], [''] ];
        }
        if ($m eq 'GET') {
            return [ 500, ['Content-Type' => 'text/plain'], ['err'] ] if $path =~ /fail_get/;
            return [ 404, ['Content-Type' => 'text/plain'], ['NoSuchKey'] ] unless exists $store{$path};
            return [ 200, ['Content-Type' => 'application/octet-stream'], [ $store{$path} ] ];
        }
        if ($m eq 'DELETE') {
            return [ 404, ['Content-Type' => 'text/plain'], [''] ] unless exists $store{$path};
            delete $store{$path};
            return [ 204, ['Content-Type' => 'text/plain'], [''] ];
        }
        return [ 404, ['Content-Type' => 'text/plain'], ['not found'] ];
    };

    my $srv = Lyn::Http::DevServer->new(app => $psgi, host => '127.0.0.1', port => 0, quiet => 1)->listen;
    my $port = $srv->port;

    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
        $srv->run(max_requests => 10);
        close $srv->sock;
        exit 0;
    }
    close $srv->sock;

    # S3Disk calls (7 requests)
    my $s3 = Lyn::Storage::S3Disk->new(
        bucket     => 'mybucket',
        endpoint   => "http://127.0.0.1:$port",
        access_key => 'AKIA',
        secret_key => 'SECRET',
        region     => 'us-east-1',
        verify_ssl => 0,
    );
    Lyn::Storage->register('s3', $s3);
    is(Lyn::Storage->disk('s3'), $s3, 'Storage->disk returns registered S3Disk');

    is($s3->put('hello.txt', 'hello-s3', content_type => 'text/plain'), 'hello.txt', 'S3Disk->put');
    is($s3->get('hello.txt'), 'hello-s3', 'S3Disk->get 200');
    is($s3->get('missing.txt'), undef, 'S3Disk->get 404 returns undef');
    eval { $s3->put('fail_put', 'x') };
    like($@, qr/S3 PUT failed/, 'S3Disk->put failure dies');
    eval { $s3->get('fail_get') };
    like($@, qr/S3 GET failed/, 'S3Disk->get failure dies');
    is($s3->delete_key('hello.txt'), 1, 'S3Disk->delete_key 204');
    is($s3->delete_key('hello.txt'), 1, 'S3Disk->delete_key 404 returns 1');

    # Service calls (3 requests)
    Lyn::Service->reset;
    is(Lyn::Service->verify_request('body', 'sig', time(), ''), 0, 'verify_request returns 0 without secret');
    Lyn::Service->register('math', "http://127.0.0.1:$port/", secret => $svc_secret, verify_ssl => 0);
    is(Lyn::Service->call('math', 'add', [ 20, 22 ]), 42, 'Service->call signed RPC succeeds');
    eval { Lyn::Service->call('math', 'fail_json', []) };
    like($@, qr/boom from rpc/, 'Service->call propagates JSON error');
    eval { Lyn::Service->call('math', 'http_500', []) };
    like($@, qr/Service RPC failed \(HTTP 500\)/, 'Service->call propagates HTTP status error');
    eval { Lyn::Service->call('unknown_svc', 'x', []) };
    like($@, qr/Unknown Lyn service/, 'Service->call unknown service dies');

    waitpid($pid, 0);
    Lyn::Service->reset;
    Lyn::Storage->reset;
};

done_testing;
