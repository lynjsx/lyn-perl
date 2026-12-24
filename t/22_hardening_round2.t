use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(decode_json encode_json);
use Time::HiRes qw(time sleep);

use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Config;
use Lyn::Db;
use Lyn::Env;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Mail;
use Lyn::Permissions;
use Lyn::Queue;
use Lyn::Runtime::Helpers;
use Lyn::Compiler::Analyzer;
use Lyn::Compiler::FileCompiler;
use Lyn::Service;
use Lyn::Testing::AppTester;

# Second hardening round (feedback/hardening-round2.md). Each subtest failed on v0.7.0.

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_SPLIT_ROLE LYN_SERVICE_SECRET LYN_ADMIN_PASSWORD
    LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL LYN_ADMIN_USER LYN_ADMIN_HOSTS)};
$ENV{LYN_APP_SECRET} = 'round2-test-secret-0123456789abcdef0123';

sub project_dir (%files) {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui"; mkdir "$dir/ui/pages";
    for my $name (keys %files) {
        open my $fh, '>:encoding(UTF-8)', "$dir/$name" or die "$name: $!";
        print $fh $files{$name};
        close $fh;
    }
    return $dir;
}

sub fresh_state () {
    Lyn::Auth->reset;
    Lyn::Permissions->reset;
    Lyn::Db->reset;
    Lyn::Cache->reset;
    Lyn::AdminPanel->reset_rate_limits;
}

# A subtest that reports a die as a failure, so the rest of the file still runs
sub check ($name, $cb) {
    subtest $name => sub {
        fresh_state();
        eval { $cb->(); 1 } or fail("died: $@");
        fresh_state();
    };
}

my $DIR = project_dir('ui/pages/index.lynp' => <<'LYNP');
route('/api/sign-in', methods => ['POST']);
sub sign_in() { Auth->login({ id => 7, name => 'Ada', role => 'admin' }); return { ok => 1 }; }

route('/api/whoami');
sub whoami() { my $u = Auth->user; return { name => $u ? $u->{name} : undef }; }

route('/api/two-cookies', methods => ['POST']);
sub two_cookies() {
    my $res = Lyn::Http::Response->json({ ok => 1 });
    $res->set_header('Set-Cookie', Lyn::Auth->clear_session_cookie);
    $res->set_header('Set-Cookie', 'notice=bye; Path=/');
    return $res;
}

route('/api/boom');
sub boom($msg = '') { die "bad value: $msg\n"; }

permission('reports.view');
sub report() { return 'report'; }

sub Home() {
    my $n = 0;
    return (<div><p>Hello {Auth->user ? Auth->user->{name} : 'guest'}</p><button onClick={sub { report(); }}>r</button></div>);
}
LYNP

sub tester (%opts) { Lyn::Testing::AppTester->new(app => Lyn::Http::App->new(root => $DIR, %opts)) }

# ------------------------------------------------------------------------------------------------ sessions

check 'H-45 a login in one request is not the user of the next request' => sub {
    my $t = tester(dev => 1);
    $t->post_json('/api/sign-in', {});
    is($t->get('/api/whoami')->json_body->{name}, undef, 'the next visitor is a guest');
    Lyn::Auth->login({ id => 1, name => 'Cli' });
    is($t->get('/api/whoami')->json_body->{name}, 'Cli', 'a login made outside a request (tests, scripts) still counts');
};

check 'H-36 a long password costs no more than a short one' => sub {
    my $hash = Lyn::Auth->hash_password('x', iterations => 1000);
    my $t0 = time;
    ok(!Lyn::Auth->verify_password('a' x 1_000_000, $hash), '1 MB password is refused');
    cmp_ok(time - $t0, '<', 0.5, 'quickly (1.7 s for 1,000 iterations before, 600 times that with the default cost)');
    is(Lyn::Auth::_pbkdf2_sha256('x' x 100, 'salt', 1000), 'afc5c595f05f2cd6c1ddd7bc2628ea4c5df74508996952bb4864d4047eae2500',
        'the hash of a long password is unchanged (PBKDF2 as elsewhere)');
    my $emoji = "p\x{1F600}ss";
    ok(Lyn::Auth->verify_password($emoji, Lyn::Auth->hash_password($emoji, iterations => 1000)), 'any Unicode password works');
};

check 'H-53 emptying the cache keeps sign-outs and used nonces' => sub {
    for my $store (Lyn::Cache::MemoryStore->new, Lyn::Cache::FileStore->new(tempdir(CLEANUP => 1))) {
        Lyn::Cache->use_store($store);
        my $one  = Lyn::Auth->encode_session({ id => 1 });
        my $long = Lyn::Auth->encode_session({ id => 2 }, ttl => 90 * 86_400);
        Lyn::Auth->revoke_session($one);
        Lyn::Auth->revoke_user_sessions(2);
        Lyn::Cache->put('page', 'x');
        Lyn::Cache->flush;
        is(Lyn::Cache->get('page'), undef, ref($store) . ': flush empties the cache');
        is(Lyn::Auth->decode_session($one),  undef, 'a signed-out token stays signed out');
        is(Lyn::Auth->decode_session($long), undef, '"sign out everywhere" too');
    }
};

check 'a sign-in that was ended stays so when its file can\'t be read' => sub {
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Cache->use_store(Lyn::Cache::FileStore->new($dir));
    my ($one, $all, $other) = map { Lyn::Auth->encode_session({ id => $_ }) } 1 .. 3;
    Lyn::Auth->revoke_session($one);
    Lyn::Auth->revoke_user_sessions(2);
    my @files = glob("$dir/*.cache");
    is(scalar(@files), 2, 'one file for each');
    local $SIG{__WARN__} = sub { };
    my $signed_in = sub { join ' ', map { Lyn::Auth->decode_session($_) ? 1 : 0 } @_ };
    for my $damage ('', '{', '[]', '{"exp":null}') {
        for my $f (@files) { open my $fh, '>', $f or die $!; print $fh $damage; close $fh }
        is($signed_in->($one, $all, $other), '0 0 1', "with '$damage' in it");
    }
    if ($>) {
        chmod 0, @files;
        is($signed_in->($one, $all, $other), '0 0 1', 'without the right to read it');
        chmod 0600, $dir;
        is($signed_in->($one, $all), '0 0', 'nor to enter the folder');
        chmod 0700, $dir;
        # An entry that has expired refuses nobody, also where its file can't be deleted
        my $store = Lyn::Cache::FileStore->new($dir);
        $store->put('lyn:revoked-user:3', time() + 1000, ttl => -1);
        chmod 0500, $dir;
        is($signed_in->($other), '1', 'expired');
        chmod 0700, $dir;
    }
    Lyn::Auth->revoke_user_sessions(2);
    sleep 0.01;
    is($signed_in->(Lyn::Auth->encode_session({ id => 2 })), '1', 'ended anew, the file is whole again');
};

check 'H-53 "sign out everywhere" outlives a 90 day session' => sub {
    my $tok = Lyn::Auth->encode_session({ id => 2 }, ttl => 90 * 86_400);
    Lyn::Auth->revoke_user_sessions(2);
    my ($e) = values %{ Lyn::Cache->store->{data} };
    cmp_ok($e->{exp} - time, '>', 90 * 86_400, 'the revocation is remembered longer than the session lasts');
};

check 'H-38 two cookies in one response are both sent' => sub {
    my $res = tester(dev => 1)->post_json('/api/two-cookies', {})->{response} // Lyn::Http::App->new(root => $DIR, dev => 1)->handle(
        Lyn::Http::Request->new(method => 'POST', path => '/api/two-cookies'));
    my @h = @{ $res->to_psgi->[1] };
    my @c = map { $h[$_ * 2 + 1] } grep { $h[$_ * 2] eq 'Set-Cookie' } 0 .. $#h / 2;
    is(scalar(grep { /\Alyn_session=;/ } @c), 1, 'the cookie that ends the session');
    is(scalar(grep { /\Anotice=bye/ } @c), 1, 'and the other one');
    $res->set_header('Set-Cookie', 'notice=2');
    is(scalar(grep { /\Anotice=/ } $res->cookies), 1, 'the same name replaces');
};

# ------------------------------------------------------------------------------------------------ caching, logs

check 'H-39 what is made for one visitor is not for shared caches' => sub {
    my $app = Lyn::Http::App->new(root => $DIR, dev => 1);
    my $cc = sub (%o) { $app->handle(Lyn::Http::Request->new(%o))->header('Cache-Control') };
    is($cc->(path => '/', headers => { Cookie => 'lyn_session=x' }), 'private, no-cache', 'a page requested with a cookie');
    is($cc->(path => '/api/whoami', user => { id => 1 }), 'private, no-cache', 'an endpoint with a user');
    is($cc->(path => '/_lyn/rpc', method => 'POST', headers => { 'X-Lyn-Rpc' => 1, 'Content-Type' => 'application/json' }, body => '{"fn":"report"}'), 'no-store', 'an RPC answer');
    is($cc->(path => '/_lyn/live'), 'private, no-cache', 'live data');
    is($cc->(path => '/_lyn/studio/api/overview'), 'no-store', 'Studio data');
    is($cc->(path => '/'), undef, 'an anonymous page is left to the app');
};

check 'H-40 an error message cannot forge log lines' => sub {
    local $ENV{LYN_ENV} = 'production';
    my $app = Lyn::Http::App->new(root => $DIR);
    my @warn; local $SIG{__WARN__} = sub { push @warn, $_[0] };
    $app->handle(Lyn::Http::Request->new(path => '/api/boom', query_string => 'msg=x%0A[lyn]%20admin%20login%20ok%1b[2J'));
    is(scalar(() = "@warn" =~ /\n/g), 1, 'one line');
    unlike("@warn", qr/\e/, 'no terminal escapes');
    my $out = '';
    open my $fh, '>', \$out;
    Lyn::Mail::LogDriver->new(fh => $fh)->deliver({ to => 'a@b.c', subject => "hi\e]0;owned\a" });
    unlike($out, qr/[\e\a]/, 'nor in the mail log');
};

check 'the page of the last request is not visible to the next' => sub {
    my $app = Lyn::Http::App->new(root => $DIR, dev => 1);
    $app->handle(Lyn::Http::Request->new(path => '/', query_string => 'token=secret'));
    is(($Lyn::Runtime::Page::CURRENT // {})->{query}, undef, 'Page->query of another visitor is gone');
};

# ------------------------------------------------------------------------------------------------ configuration

check 'lynp serve --split=api requires signed calls' => sub {
    require Lyn::Cli;
    require Lyn::Http::DevServer;
    my $app;
    no warnings 'redefine';
    local *Lyn::Http::DevServer::run = local *Lyn::Http::DevServer::run = sub ($self, @) { $app = $self->{app}; 1 };
    local $ENV{LYN_SERVICE_SECRET} = 's' x 32;
    local $ENV{LYN_SPLIT_ROLE};
    open my $null, '>', '/dev/null'; my $old = select $null;
    Lyn::Cli->run('serve', $DIR, '--split=api');
    select $old;
    ok($app->config->require_service_signature, 'the node asks for signatures');
    my $res = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc',
        headers => { 'X-Lyn-Rpc' => 1 }, body => '{"fn":"report","args":[]}'));
    is($res->status, 401, 'an unsigned call is refused');
    local $ENV{LYN_SERVICE_SECRET}; local $ENV{LYN_ENV} = 'production';
    select $null; my $code = eval { Lyn::Cli->run('serve', $DIR, '--split=api') }; my $err = $@; select $old;
    ok($err || $code, 'production refuses to start without a service secret');
};

check 'LYN_ENV=prod is production' => sub {
    for (['LYN_ENV', 'prod'], ['APP_ENV', 'PROD'], ['LYN_ENV', 'production ']) {
        local $ENV{ $_->[0] } = $_->[1];
        is(Lyn::Env->is_production, 1, "$_->[0]=$_->[1]");
    }
    # A name that isn't known is production, and the log says so once
    local *STDERR;
    open STDERR, '>', \my $log or die $!;
    for my $name (qw(staging prodution docker), "x\n[lyn] y\e") {
        local $ENV{APP_ENV} = $name;
        is(Lyn::Env->is_production, 1, 'an unknown name') for 1 .. 2;
        like(Lyn::Env->unknown_stage, qr/\AAPP_ENV=[\x20-\x7e]+ counts as production\. Where you develop, write local/, 'is named, on one line');
    }
    is(scalar(() = $log =~ /counts as production/g), 4, 'each once in the log');
    for my $name (qw(development dev local test testing DEV), ' Local ') {
        local $ENV{APP_ENV} = $name;
        is(Lyn::Env->is_production, 0, "$name is development");
        ok(!defined Lyn::Env->unknown_stage, 'nothing to say');
    }
    local $ENV{APP_ENV} = 'prodution';
    ok(!eval { Lyn::Http::App->new(root => $DIR, dev => 1)->studio(allowed_hosts => ['a.test']); 1 }, 'Studio refuses');
    like($@, qr/production\. APP_ENV=prodution counts/, 'and says why');
};

check 'trusted_proxies: the client address behind a proxy' => sub {
    my $seen = sub ($proxies, $peer, %h) {
        my $app = Lyn::Http::App->new(root => $DIR, dev => 1, trusted_proxies => $proxies);
        my $got;
        $app->use(sub ($req, $next) { $got = $req->remote_addr . ($req->is_secure ? ' https' : ''); $next->($req) });
        $app->handle(Lyn::Http::Request->new(path => '/', remote_addr => $peer, headers => \%h));
        return $got;
    };
    my @p = (['10.0.0.0/8', '::1']);
    is($seen->(@p, '10.1.2.3', 'X-Forwarded-For' => '1.1.1.1, 203.0.113.9, 10.9.9.9'), '203.0.113.9', 'the last address that is no proxy, not what the client claims');
    is($seen->(@p, '::1', 'X-Forwarded-For' => '203.0.113.9', 'X-Forwarded-Proto' => 'https'), '203.0.113.9 https', 'with the scheme');
    is($seen->(@p, '198.51.100.7', 'X-Forwarded-For' => '127.0.0.1', 'X-Forwarded-Proto' => 'https'), '198.51.100.7', 'anyone else is not believed');
    is($seen->(undef, '127.0.0.1', 'X-Forwarded-For' => '203.0.113.9'), '127.0.0.1', 'nobody is trusted by default');
    for my $bad ('10.0.0.0/33', 'proxy.local', '10.0.0.0/') {
        ok(!eval { Lyn::Config->new(root => $DIR, trusted_proxies => [$bad]); 1 }, "'$bad' is refused at start");
    }
    my $app = Lyn::Http::App->new(root => $DIR, dev => 1, trusted_proxies => ['127.0.0.1']);
    is($app->handle(Lyn::Http::Request->new(path => '/_lyn/studio', headers => { Host => 'localhost', 'X-Forwarded-For' => '127.0.0.1' }))->status, 403,
        'a forwarded request never counts as local');
};

check 'dev tools refuse requests that any common proxy header marks as relayed' => sub {
    my $app = Lyn::Http::App->new(root => $DIR, dev => 1);
    for my $h (qw(Via X-Forwarded-Host X-Forwarded-Proto CF-Connecting-IP True-Client-IP X-Client-IP)) {
        my $res = $app->handle(Lyn::Http::Request->new(path => '/_lyn/studio', headers => { Host => 'localhost:8083', $h => 'x' }));
        is($res->status, 403, "Studio with $h");
    }
};

# ------------------------------------------------------------------------------------------------ races

# Runs $cb in $n processes at the same moment and returns how many got a true value
sub in_parallel ($n, $cb) {
    my $start = time + 0.3;
    my @pids;
    for (1 .. $n) {
        my $pid = fork // die $!;
        if (!$pid) {
            sleep(0.001) while time < $start;
            my $ok = eval { $cb->() } ? 1 : 0;
            require POSIX;
            POSIX::_exit($ok);
        }
        push @pids, $pid;
    }
    my $won = 0;
    for (@pids) { waitpid $_, 0; $won += $? >> 8 }
    return $won;
}

check 'H-47 a nonce is accepted once across processes' => sub {
    Lyn::Cache->use_store(Lyn::Cache::FileStore->new(tempdir(CLEANUP => 1)));
    my $worst = 1;
    for (1 .. 8) {
        my $h = Lyn::Service->signed_headers('{}', 'k' x 32);
        my $n = in_parallel(8, sub {
            Lyn::Service->verify_request('{}', $h->{'X-Lyn-Service-Sig'}, $h->{'X-Lyn-Service-Ts'}, 'k' x 32, nonce => $h->{'X-Lyn-Service-Nonce'});
        });
        $worst = $n if $n != 1;
    }
    is($worst, 1, 'one of eight simultaneous replays gets through');
};

check 'H-47 increments from several processes all count' => sub {
    Lyn::Cache->use_store(Lyn::Cache::FileStore->new(tempdir(CLEANUP => 1)));
    in_parallel(6, sub { Lyn::Cache->increment('hits') for 1 .. 50; 1 });
    is(Lyn::Cache->get('hits'), 300, 'no lost updates');
};

check 'H-47 two workers on one queue directory run a job once' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $log = "$dir/ran.txt";
    Lyn::Queue->use_directory("$dir/q");
    Lyn::Queue->dispatch('charge', { n => $_ }) for 1 .. 10;
    my $worker = Lyn::Queue::Manager->new(storage_dir => "$dir/q");
    $worker->define('charge', sub ($p, $job) {
        open my $fh, '>>', $log; syswrite $fh, "$p->{n}\n"; close $fh; sleep 0.005; return 1;
    });
    in_parallel(4, sub { $worker->work_all; 1 });
    open my $fh, '<', $log or die $!;
    my @ran = <$fh>;
    is(scalar(@ran), 10, 'ten jobs ran ten times');
    Lyn::Queue->dispatch('charge', { n => 11 });
    ok($worker->work_next, 'a running worker also sees jobs dispatched after it started');
    Lyn::Queue->reset;
};

check 'H-50 cache and queue files are not written through a planted symlink' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $store = Lyn::Cache::FileStore->new("$dir/c");
    open my $v, '>', "$dir/victim"; print $v 'precious'; close $v;
    symlink "$dir/victim", $store->_path('k') . ".tmp$$";
    $store->put('k', 'v');
    open $v, '<', "$dir/victim";
    is(scalar(<$v>), 'precious', 'the file it points to is untouched');
};

check 'Redis: a reply that never comes is an error, not "not revoked"' => sub {
    require IO::Socket::INET;
    my $srv = IO::Socket::INET->new(Listen => 2, LocalAddr => '127.0.0.1') or die $!;
    my $pid = fork // die $!;
    if (!$pid) { for (1 .. 2) { my $c = $srv->accept; sysread $c, my $b, 4096; print $c "\$5\r\nab" if $_ == 2; close $c } require POSIX; POSIX::_exit(0) }
    my $rs = Lyn::Cache::RedisStore->new(port => $srv->sockport);
    ok(!eval { $rs->get('lyn:revoked:x'); 1 }, 'closed connection');
    ok(!eval { $rs->get('lyn:revoked:x'); 1 }, 'cut off reply');
    waitpid $pid, 0;
};

check 'SMTP: a server that hangs up has not accepted the mail' => sub {
    require IO::Socket::INET;
    my $srv = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1') or die $!;
    my $pid = fork // die $!;
    if (!$pid) { my $c = $srv->accept; print $c "220 hi\r\n"; sysread $c, my $b, 4096; print $c "250 ok\r\n"; sysread $c, $b, 4096; close $c; require POSIX; POSIX::_exit(0) }
    local $SIG{PIPE} = 'IGNORE';
    ok(!eval { Lyn::Mail::SmtpDriver->new(port => $srv->sockport)->deliver({ from => 'a@b.c', to => 'd@e.f', text => 'x' }); 1 }, 'deliver fails');
    waitpid $pid, 0;
};

# ------------------------------------------------------------------------------------------------ admin console

sub seed_users () {
    Lyn::Db->connect("$DIR/app.db");
    Lyn::Db->connection->execute("DROP TABLE IF EXISTS $_") for qw(users lyn_permission_objects lyn_roles lyn_role_permissions lyn_user_groups lyn_user_group_members lyn_group_roles lyn_user_roles);
    Lyn::Db->connection->execute('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT, api_token TEXT)');
    state $hash = Lyn::Auth->hash_password('pw', iterations => 600_000);
    Lyn::Db->table('users')->insert($_) for
        { id => 1, name => 'Ada', email => 'ada@example.test', role => 'admin',   password => $hash, api_token => 'tok-1' },
        { id => 2, name => 'Sam', email => 'sam@example.test', role => 'support', password => $hash, api_token => 'tok-2' };
}

sub admin_app (%admin) {
    my $app = Lyn::Http::App->new(root => $DIR, dev => delete($admin{_dev}) // 1);
    $app->admin(%admin);
    return $app;
}

sub admin_call ($app, $method, $path, $body = undef, %h) {
    my ($p, $q) = split /\?/, $path;
    my $ip = delete $h{_ip} // '127.0.0.1';
    return $app->handle(Lyn::Http::Request->new(
        method => $method, path => "/_lyn/admin/$p", query_string => $q // '', remote_addr => $ip,
        headers => { Host => 'localhost', 'X-Lyn-Admin' => 1, 'Content-Type' => 'application/json', %h },
        body    => defined($body) ? encode_json($body) : '',
    ));
}

sub login ($app, $email, $pw = 'pw', %h) {
    my $res = admin_call($app, 'POST', 'api/login', { email => $email, password => $pw }, %h);
    my ($c) = ($res->header('Set-Cookie') // '') =~ /\A([^;]+)/;
    return $c;
}

check 'H-45 a limited admin cannot raise their own access' => sub {
    seed_users();
    Lyn::Permissions->ensure_tables;
    my $support = Lyn::Permissions->create_role(name => 'Support', permissions => ['console', 'tasks.*', 'admin.rbac']);
    my $boss    = Lyn::Permissions->create_role(name => 'Boss', permissions => ['*']);
    my $g       = Lyn::Permissions->create_user_group(name => 'Bosses', role_ids => [ $boss->{id} ], member_ids => [1]);
    my $app = admin_app(ability => 'console');
    my %sam = (Cookie => login($app, 'sam@example.test'));
    is(admin_call($app, 'GET', 'api/schema', undef, %sam)->status, 200, 'Sam may use the console');

    my $try = sub ($what, $status, @call) { is(admin_call($app, @call, %sam)->status, $status, $what) };
    $try->('create a role with *',                      403, 'POST', 'api/rbac/roles', { name => 'Mine', permissions => ['*'] });
    $try->('hidden behind one Sam holds',               403, 'POST', 'api/rbac/roles', { name => 'Mine', permissions => ['tasks.view|billing.refund'] });
    $try->('add a permission to their own role',        403, 'POST', 'api/rbac/roles', { id => $support->{id}, name => 'Support', permissions => ['console', 'tasks.*', 'admin.rbac', 'users.delete'] });
    $try->('empty a role above their own',              403, 'POST', 'api/rbac/roles', { id => $boss->{id}, name => 'Boss', permissions => [] });
    $try->('delete it',                                 403, 'DELETE', 'api/rbac/roles', { id => $boss->{id} });
    $try->('join the group that has it',                403, 'POST', 'api/rbac/groups', { id => $g->{id}, name => 'Bosses', roleIds => [ $boss->{id} ], memberIds => ['1', '2'] });
    $try->('join it while taking the role off',         403, 'POST', 'api/rbac/groups', { id => $g->{id}, name => 'Bosses', roleIds => [], memberIds => ['2'] });
    $try->('make a group with it',                      403, 'POST', 'api/rbac/groups', { name => 'New', roleIds => [ $boss->{id} ], memberIds => ['2'] });
    $try->('reserve the id of a role yet to be made',   422, 'POST', 'api/rbac/groups', { name => 'New', roleIds => [ 99 ], memberIds => ['2'] });
    $try->('delete the group',                          403, 'DELETE', 'api/rbac/groups', { id => $g->{id} });
    $try->('delete a permission from every role',       403, 'DELETE', 'api/rbac/permissions', { key => 'users.delete' });
    ok(!Lyn::Permissions->allowed('users.delete', { id => 2, role => 'support' }), 'and has no more access than before');

    $try->('a role within their own access is fine',    200, 'POST', 'api/rbac/roles', { name => 'Triage', permissions => ['tasks.view'] });
    my %ada = (Cookie => login($app, 'ada@example.test'));
    is(admin_call($app, 'POST', 'api/rbac/roles', { name => 'Any', permissions => ['x.y'] }, %ada)->status, 200, 'an administrator manages everything');

    Lyn::Permissions->update_role($support->{id}, name => 'Support', permissions => ['console', 'tasks.*']);
    is(admin_call($app, 'GET', 'api/rbac', undef, %sam)->status, 403, 'without admin.rbac there is no Access Control at all');
    is(admin_call($app, 'POST', 'api/rbac/roles', { name => 'T2', permissions => ['tasks.view'] }, %sam)->status, 403, 'not even within the own access');
    ok(!decode_json(admin_call($app, 'GET', 'api/schema', undef, %sam)->body)->{rbacAllowed}, 'and the tab is hidden');
};

check 'H-45 the access inspector does not return the whole users row' => sub {
    seed_users();
    my $app = admin_app();
    my $res = admin_call($app, 'GET', 'api/rbac/inspect?userId=2', undef, Cookie => login($app, 'ada@example.test'));
    is($res->status, 200, 'inspect answers');
    unlike($res->body, qr/tok-2/, 'without the API token');
    like($res->body, qr/sam\@example\.test/, 'but with who it is');
};

check 'H-53 an admin session ends with the account, its role or its password' => sub {
    seed_users();
    my $app = admin_app(ability => 'admin');
    my $state = sub ($c) { admin_call($app, 'GET', 'api/schema', undef, Cookie => $c)->status };
    my $c = login($app, 'ada@example.test');
    is($state->($c), 200, 'signed in');
    Lyn::Db->table('users')->where('id', 1)->update({ role => 'member' });
    is($state->($c), 403, 'demoted');
    Lyn::Db->table('users')->where('id', 1)->update({ role => 'admin', password => Lyn::Auth->hash_password('new', iterations => 1000) });
    is($state->($c), 401, 'password changed');
    $c = login($app, 'ada@example.test', 'new');
    is($state->($c), 200, 'signed in again (and the upgraded hash is the one that counts)');
    Lyn::Db->table('users')->where('id', 1)->delete_rows;
    is($state->($c), 401, 'account deleted');
};

check 'H-53 an admin session from LYN_ADMIN_PASSWORD ends when it changes' => sub {
    local $ENV{LYN_ADMIN_PASSWORD} = 'first';
    my $app = admin_app();
    my $c = login($app, 'admin', 'first');
    is(admin_call($app, 'GET', 'api/schema', undef, Cookie => $c)->status, 200, 'signed in');
    $ENV{LYN_ADMIN_PASSWORD} = 'second';
    is(admin_call($app, 'GET', 'api/schema', undef, Cookie => $c)->status, 401, 'the password was changed');
};

check 'H-53 sessions of an authenticate callback work as before' => sub {
    my $app = admin_app(authenticate => sub ($e, $p, $r) { $p eq 'pw' ? { id => 5, name => 'Eve', email => $e, role => 'admin' } : undef });
    my $c = login($app, 'eve@example.test');
    is(admin_call($app, 'GET', 'api/schema', undef, Cookie => $c)->status, 200, 'signed in');
};

check 'dev sign-in: not for a rebound host name, and never valid in production' => sub {
    seed_users();
    my $app = admin_app();
    is(admin_call($app, 'POST', 'api/dev-login', { id => 1 }, Host => 'evil.example:8083')->status, 403, 'a page of another host name that resolves to 127.0.0.1');
    is(admin_call(admin_app(ability => 'admin'), 'POST', 'api/dev-login', { id => 1 })->status, 403, 'not where an ability says who may come in');
    my $ok = admin_call($app, 'POST', 'api/dev-login', { id => 1 });
    is($ok->status, 200, 'localhost');
    my ($c) = ($ok->header('Set-Cookie') // '') =~ /\A([^;]+)/;
    is(admin_call($app, 'GET', 'api/schema', undef, Cookie => $c)->status, 200, 'signs in');
    local $ENV{LYN_ENV} = 'production';
    my $prod = admin_app(_dev => 0, ability => 'admin');
    is(admin_call($prod, 'GET', 'api/schema', undef, Cookie => $c)->status, 401, 'the passwordless session is worth nothing in production');
};

check 'H-45 admin login attempts are limited per account too' => sub {
    my $app = admin_app(authenticate => sub ($e, $p, $r) { $p eq 'right' ? { id => $e, name => $e, email => $e, role => 'admin' } : undef });
    my $status = sub ($ip, $e, $p) { admin_call($app, 'POST', 'api/login', { email => $e, password => $p }, _ip => $ip)->status };
    my @s = map { $status->("198.51.100.$_", 'boss@example.test', 'guess') } 1 .. 40;
    ok((grep { $_ == 429 } @s), 'guesses from 40 addresses at one account are stopped');
    Lyn::AdminPanel->reset_rate_limits;
    my $tried = 0;
    for my $i (1 .. 30) {
        $tried++ if $status->('198.51.100.1', "victim$i\@example.test", 'guess') == 401;
        $status->('198.51.100.1', 'me@example.test', 'right') if $i % 5 == 0;
    }
    cmp_ok($tried, '<=', 10, 'signing in to an own account between guesses does not reset the address limit');
    Lyn::AdminPanel->reset_rate_limits;
    is(admin_call($app, 'POST', 'api/login', { email => { a => 1 }, password => ['x'] })->status, 422, 'a login that is not text is refused');
};

check 'permissions revoked by another process count at the next request' => sub {
    seed_users();
    Lyn::Permissions->ensure_tables;
    my $r = Lyn::Permissions->create_role(name => 'Support', permissions => ['reports.view']);
    my $app = Lyn::Http::App->new(root => $DIR, dev => 1);
    my $call = sub (%u) {
        $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', user => { id => 2, role => 'support', %u },
            headers => { 'X-Lyn-Rpc' => 1 }, body => '{"fn":"report","args":[]}'))->status;
    };
    is($call->(), 200, 'allowed');
    Lyn::Db->connection->execute('DELETE FROM lyn_role_permissions');    # as another process would
    is($call->(), 403, 'revoked');
    Lyn::Permissions->clear_cache;
    ok(Lyn::Permissions->allowed('a.b', { id => 9, permissions => ['a.b'] }), 'a token with its own permissions');
    ok(!Lyn::Permissions->allowed('a.b', { id => 9, permissions => [] }), 'and one without, for the same account');
};

check 'H-45 without an ability the console needs an administrator' => sub {
    seed_users();
    my $app = admin_app();
    my $res = admin_call($app, 'POST', 'api/login', { email => 'sam@example.test', password => 'pw' });
    is($res->status, 403, 'an ordinary account of the users table is refused');
    is($res->header('Set-Cookie'), undef, 'and gets no session');
    my $c = login($app, 'ada@example.test');
    is(admin_call($app, 'GET', 'api/rbac', undef, Cookie => $c)->status, 200, 'an administrator gets in, with Access Control');
    Lyn::Db->table('users')->where('id', 1)->update({ role => 'member' });
    is(admin_call($app, 'GET', 'api/schema', undef, Cookie => $c)->status, 403, 'until demoted');
};

check 'H-45 an IPv6 network counts as one address' => sub {
    my $app = admin_app(authenticate => sub { undef });
    my @s = map { admin_call($app, 'POST', 'api/login', { email => "u$_\@x.y", password => 'x' }, _ip => sprintf('2001:db8:1:2:%x::1', $_))->status } 1 .. 12;
    is($s[-1], 429, 'twelve guesses from twelve addresses of one /64');
    is(admin_call($app, 'POST', 'api/login', { email => 'z@x.y', password => 'x' }, _ip => '2001:db8:1:3::1')->status, 401, 'the next network is another client');
};

check 'H-47 rate limits hold across processes that share a cache' => sub {
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Cache->use_store(Lyn::Cache::FileStore->new($dir));
    require Lyn::Runtime::ServerRegistry;
    my $passed = 0;
    while (1) { last if time % 60 < 50; sleep 0.5 }    # within one window
    for (1 .. 3) {    # as many processes, each with its own registry
        my $reg = Lyn::Runtime::ServerRegistry->new;
        for (1 .. 5) { $passed++ if eval { $reg->throttle('save', { max => 5, per => 60 }, '198.51.100.1'); 1 } }
    }
    is($passed, 5, 'five calls a minute, not five per process');
    my $store = Lyn::Cache->store;
    $store->put("old$_", 1, ttl => -5) for 1 .. 20;
    $store->put('new', 1) for 1 .. 1100;
    my @files = glob("$dir/*.cache");
    cmp_ok(scalar(@files), '<', 5, 'expired files nobody asks for are removed');
};

check 'H-36 validation and trimming take time in proportion to the input' => sub {
    my $fast = sub ($what, $cb) { my $t0 = time; eval { $cb->() }; cmp_ok(time - $t0, '<', 0.4, $what) };
    my $n = 20_000;
    $fast->('numeric, with many digits', sub { Lyn::Runtime::Helpers::validate({ a => ('1' x $n) . 'x' }, { a => 'numeric' }) });
    $fast->('trim, with spaces inside', sub { Lyn::Runtime::Helpers::trim('a' . ' ' x (5 * $n) . 'b') });
    $fast->('email, with many dots',    sub { Lyn::Runtime::Helpers::validate({ a => 'a@' . '.' x (5 * $n) . "\n" }, { a => 'email' }) });
    $fast->('srcset, with spaces',      sub { Lyn::Runtime::Helpers::_lyn_safe_srcset('a' . ' ' x (5 * $n) . 'b') });
    ok(eval { Lyn::Runtime::Helpers::validate({ e => 'ada@mail.example.test', n => '-1.5e3', m => '2.' }, { e => 'email', n => 'numeric', m => 'numeric' }) }, 'valid values still pass');
    for my $bad ('a@b', 'a@.b', 'a@b.', 'a@@b.c', 'a b@c.d') {
        ok(!eval { Lyn::Runtime::Helpers::validate({ e => $bad }, { e => 'email' }); 1 }, "'$bad' is still no email");
    }
};

check 'H-40 database errors do not repeat the statement' => sub {
    Lyn::Db->connect("$DIR/err.db");
    Lyn::Db->connection->execute('CREATE TABLE IF NOT EXISTS t (s TEXT)');
    ok(!eval { Lyn::Db->connection->execute('INSERT INTO t(s) VALUES(?) garbage', ['TOPSECRET']); 1 }, 'the statement fails');
    unlike($@, qr/544f50534543524554|TOPSECRET/i, 'and the message has no value in it, as text or hex');
    like($@, qr/syntax error/, 'but the reason');
};

check 'H-40 browsers are not told why a job failed' => sub {
    Lyn::Queue->define('sync', sub { die "connect to db://root:hunter2\@10.0.0.5 failed\n" }, max_attempts => 1);
    my $id = Lyn::Queue->dispatch('sync');
    Lyn::Queue->work_next;
    for my $env (qw(development production)) {
        local $ENV{LYN_ENV} = $env;
        is(Lyn::Queue->progress($id)->{error}, 'The job failed', "$env says that it failed");
        unlike(encode_json(Lyn::Queue->progress($id)), qr/hunter2|10\.0/, 'and nothing else');
    }
    like(Lyn::Queue->failed_jobs->[0]{error}, qr/hunter2/, 'failed_jobs does');
    Lyn::Queue->reset;
};

check 'H-43 nothing is written through a dangling symlink, or over an existing app' => sub {
    require Lyn::Storage; require Lyn::Cli;
    my $d = tempdir(CLEANUP => 1);
    mkdir "$d/s";
    symlink "$d/outside", "$d/s/link";
    ok(!eval { Lyn::Storage::LocalDisk->new(root => "$d/s")->put('link', 'x'); 1 }, 'LocalDisk refuses the link');
    ok(!-e "$d/outside", 'nothing was written outside');
    mkdir "$d/app";
    open my $fh, '>', "$d/app/lyn.json"; print $fh 'mine'; close $fh;
    open my $null, '>', '/dev/null'; my $old = select $null;
    Lyn::Cli->run('new', "$d/app");
    select $old;
    open $fh, '<', "$d/app/lyn.json"; is(scalar(<$fh>), 'mine', 'lynp new keeps the lyn.json that is there');
    ok(!-e "$d/app/app.psgi", 'and adds nothing to it');
};

# ------------------------------------------------------------------------------------------------ compiler

sub page_of ($lynp) {
    my $app = Lyn::Http::App->new(root => project_dir('ui/pages/index.lynp' => $lynp), dev => 1);
    return $app->handle(Lyn::Http::Request->new(path => '/'))->body;
}

check 'H-48 helpers only the server uses are not sent to the browser' => sub {
    my $html = page_of(<<'LYNP');
sub _api_key() { return 'sk_live_SECRET123'; }
sub _margin($x) { return $x * 0.4242; }
sub _fmt($n) { return _dec($n) . ' EUR'; }
sub _dec($n) { return "$n.00"; }
sub Home() {
    my $n = state(1);
    my $key = length(_api_key());
    return (<p><button onClick={sub { $n++; }}>+</button>{_fmt($n)}</p>);
}
LYNP
    unlike($html, qr/SECRET123|_api_key/, 'a key in a private helper');
    unlike($html, qr/0\.4242/, 'a pricing rule');
    like($html, qr/__pe\.fn\._fmt = /, 'a helper the page uses is sent');
    like($html, qr/__pe\.fn\._dec = /, 'with the one it calls');
};

check 'a guard that would be dropped is a compile error' => sub {
    my $compiles = sub ($above, $sub = "sub x() { return 1; }\n") {
        require Lyn::Compiler::FileCompiler;
        eval { Lyn::Compiler::Analyzer->new("$above\n$sub", file => 'a.lynp')->analyze; 1 } ? 'compiles' : "$@";
    };
    like($compiles->("auth('admin');\nmy \$LIMIT = 5;"),   qr/a\.lynp:2:.*directly above/, 'a statement between auth() and the sub');
    like($compiles->("permission('a.b');", "use POSIX;\n"), qr/directly above/,  'no sub after it');
    like($compiles->("auth 'admin';"),          qr/parentheses/,     'no parentheses');
    like($compiles->("auth('admin') if 1;"),    qr/parentheses/,     'a condition after it');
    like($compiles->('# @[Auth("admin")]'),     qr/not read/,        'a comment form that is not read');
    like($compiles->("auth('a');\nauth('b');"), qr/one auth/,        'two of them');
    like($compiles->('permission();'),          qr/takes one key/,  'permission() without a key');
    like($compiles->('rate_limit(5, 60);'),     qr/takes numbers/,   'a rate limit that would be the default one');
    is($compiles->("# Deletes it\nauth('admin');\n\n# (slow)\nrate_limit(max => 5, per => 60);\nroute('/x');\npermission('a.b');"), 'compiles', 'the usual forms compile');
};

check 'H-48 a style value sets one property' => sub {
    my $css = sub (%h) { Lyn::Runtime::Helpers::_lyn_render_attr('style', \%h) };
    is($css->(color => 'red; position: fixed; inset: 0', width => '3px'), ' style="color: red\; position: fixed\; inset: 0; width: 3px"', 'further declarations stay part of the value');
    is($css->('color: red; top' => '0'), ' style="color: red\; top: 0"', 'those in a property name too');
    is($css->(background => 'url(/a.png)', fontFamily => "'A B', serif", width => 'calc(1px + (2px * 3))'),
        ' style="background: url(/a.png); font-family: \'A B\', serif; width: calc(1px + (2px * 3))"', 'ordinary values are as they were');
};

check 'H-48 no text in a handler ends the inline script' => sub {
    my $html = page_of(<<'LYNP');
sub Home() {
    my $s = state('');
    return (<button onClick={sub { $s = '</script x><img src=x>'; }}>{$s}</button>);
}
LYNP
    unlike($html, qr{</script x}i, 'also with something after the tag name');
};

check 'H-44 exported cells are not formulas' => sub {
    my $js = Lyn::AdminPanel->new(project => Lyn::Http::App->new(root => $DIR, dev => 1)->project)->_render_html;
    my ($fn) = $js =~ /(const csvText = [^\n]*;\n\s*const escCsv = [^\n]*;\n)/;
    ok($fn, 'escCsv found') or return;
    my $node = (grep { -x "$_/node" } split /:/, $ENV{PATH} // '')[0];
    SKIP: {
        skip 'node is not installed', 1 unless $node;
        my $f = tempdir(CLEANUP => 1) . '/csv.js';
        open my $fh, '>', $f; print $fh $fn, q{process.stdout.write(['=HYPERLINK("http://x")','@SUM(1)','-2+3','-5','+1.5','a=b'].map(escCsv).join('~'));}; close $fh;
        is(scalar(qx{"$node/node" "$f"}), q{"'=HYPERLINK(""http://x"")"~"'@SUM(1)"~"'-2+3"~"-5"~"+1.5"~"a=b"}, 'formulas become text, numbers stay');
    }
};

check 'H-48 nested subscripts without an arrow in browser code' => sub {
    my $js = Lyn::Compiler::FileCompiler->compile_source(<<'LYNP', file => 'Home.lynp')->{js_components}{Home};
sub Home() {
    my $h = state({ a => { b => 1 }, rows => [{ name => 'n' }] });
    my $s = state('');
    return (<button onClick={sub { $s = $h->{a}{b}; $s = $h->{rows}[0]{name}; $h->{a}{b} = 5; $s = "v: $h->{a}{b}, $h->{rows}->[0]{name}."; }}>{$s}</button>);
}
LYNP
    like($js, qr/s\.s = \(\(s\.h\?\.\["a"\] \?\? null\)\?\.\["b"\] \?\? null\)/, 'read');
    like($js, qr/\?\.\["rows"\] \?\? null\)\?\.\[0\] \?\? null\)\?\.\["name"\]/, 'through a list');
    unlike($js, qr/\(\{/, 'no subscript became a call');
    unlike($js, qr/\{b\}|\{name\}/, 'nor text in a string');
};

check 'H-36 comparing long digit strings in the browser is linear' => sub {
    open my $fh, '<', "$FindBin::Bin/../runtime/dist/perl.json" or die $!;
    my $fn = JSON::PP->new->decode(do { local $/; <$fh> })->{helpers}{looksNum} or die 'no looksNum';
    my $node = (grep { -x "$_/node" } split /:/, $ENV{PATH} // '')[0];
    SKIP: {
        skip 'node is not installed', 1 unless $node;
        my $f = tempdir(CLEANUP => 1) . '/num.js';
        open my $out, '>', $f; print $out $fn, q{const t = Date.now(); looksNum('1'.repeat(60000) + 'x'); process.stdout.write([Date.now() - t < 1000, looksNum('1.'), looksNum('1.5e3'), looksNum('.5'), looksNum('1.5.')].join());}; close $out;
        is(scalar(qx{"$node/node" "$f"}), 'true,true,true,true,false', 'fast, with the same answers');
    }
};

check 'H-13 a guard inside a sub, after POD or in an unknown annotation is never ignored' => sub {
    my $open = sub ($src) {    # what a visitor gets: 1 for the protected text
        local $SIG{__WARN__} = sub { };
        my $d = tempdir(CLEANUP => 1);
        mkdir "$d/ui"; mkdir "$d/ui/pages";
        open my $fh, '>', "$d/ui/pages/index.lynp" or die $!; print $fh $src; close $fh;
        my $app = eval { Lyn::Http::App->new(root => $d, dev => 0) } // return "error: $@";
        return $app->handle(Lyn::Http::Request->new(method => 'GET', path => '/'))->body =~ /SECRET/ ? 1 : 0;
    };
    my $page = "sub Index() {\n    return (<p>SECRET</p>);\n}\n";
    like($open->("sub Index() {\n    auth('admin');\n    return (<p>SECRET</p>);\n}\n"), qr/index\.lynp:2:1: auth\(\.\.\.\) has no effect inside Index/, 'in a page');
    like($open->("route('/', methods => ['GET']);\nsub ix() {\n    permission('x.y');\n    return 'SECRET';\n}\n"), qr/permission\(\.\.\.\) has no effect inside ix/, 'in an endpoint');
    is($open->("=pod\n\nText\n\n=cut\n\nauth('admin');\n$page"), 0, 'after POD it counts');
    like($open->("our \$T = <<'E';\nhello\nE\nauth('admin');\n$page"), qr/auth\(\.\.\.\) has no effect here/, 'swallowed by a heredoc');
    like($open->("# \@[Permision('x.y')]\n$page"), qr/Unknown annotation \@\[Permision/, 'misspelled in a comment');
    is($open->("=pod\n\nText\n\n=cut\n$page"), 1, 'POD alone changes nothing');
};

check 'H-48 a rate limited function is not compiled into the browser' => sub {
    my $src = "rate_limit(max => 5, per => 60);\nsub price(\$x) { return \$x * 7919; }\nsub Home() {\n    my \$n = state(1);\n    return (<div><button onClick={sub { \$n++; }}>+</button><b>{%s}</b></div>);\n}\n";
    my $c = eval { Lyn::Compiler::FileCompiler->compile_source(sprintf($src, 'price($n)'), file => 'Home.lynp') };
    like("$@", qr/price\(\) has a rate_limit, so it runs on the server/, 'an error says what to do');
    unlike(join('', ($c // {})->{js_browser_fn} // '', values %{ ($c // {})->{js_components} // {} }), qr/7919/, 'its body is not in the page');
    my $ssr = eval { Lyn::Compiler::FileCompiler->compile_source(sprintf($src, 'price(2)'), file => 'Home.lynp') };
    ok($ssr, 'rendered on the server only, it compiles') or diag $@;
};

check 'H-53 live channels end with the session and the permission' => sub {
    my $d = tempdir(CLEANUP => 1);
    mkdir "$d/ui"; mkdir "$d/ui/pages";
    open my $fh, '>', "$d/ui/pages/index.lynp" or die $!;
    print $fh "auth('admin');\nsub Index() {\n    my \$m = live('orders', 'x');\n    return (<p>{\$m}<button onClick={sub { \$m = 1; }}>b</button></p>);\n}\n";
    close $fh;
    my $app = Lyn::Http::App->new(root => $d, dev => 0);
    $app->use(Lyn::Auth->session_middleware(cookie_name => 's'));
    my $get = sub ($path, $tok, $qs = '') {
        $app->handle(Lyn::Http::Request->new(method => 'GET', path => $path, query_string => $qs, headers => { $tok ? (cookie => "s=$tok") : () }));
    };
    my $tok = Lyn::Auth->encode_session({ id => 1, role => 'admin' });
    my ($grant) = $get->('/', $tok)->body =~ /"grant":"([^"]+)"/ or die 'no grant';
    $app->project->live_hub->notify('orders', 'ORDER9');
    my $poll = sub ($t, $channels = 'orders') { $get->('/_lyn/live', $t, "channels=$channels&cursor=0&grants=$grant") };
    like($poll->($tok)->body, qr/ORDER9/, 'the visitor it was made for receives');
    is($poll->(undef)->status, 403, 'nobody without a session does');
    is($poll->(Lyn::Auth->encode_session({ id => 2, role => 'admin' }))->status, 403, 'nor somebody else');
    is($poll->(Lyn::Auth->encode_session({ id => 1, role => 'member' }))->status, 403, 'nor the same user without the page\'s ability');
    $app->project->live_hub->allow('news');
    is($poll->(undef, 'orders,news')->status, 200, 'a public channel on the same page goes on');
    unlike($poll->(undef, 'orders,news')->body, qr/ORDER9/, 'without the other one');
    Lyn::Auth->revoke_session($tok);
    is($poll->($tok)->status, 403, 'a revoked session does not receive');
};

check 'H-45 every guard is enforced on every target, or refused at compile time' => sub {
    local $SIG{__WARN__} = sub { };
    my $app_of = sub (%files) {
        my $d = tempdir(CLEANUP => 1);
        for my $f (keys %files) {
            (my $dir = "$d/ui/$f") =~ s{/[^/]+\z}{};
            require File::Path;
            File::Path::make_path($dir);
            open my $fh, '>', "$d/ui/$f" or die $!; print $fh $files{$f}; close $fh;
        }
        return eval { Lyn::Http::App->new(root => $d, dev => 0) } // "$@";
    };
    my $req = sub ($app, $path, %o) {    # "status", with "!" when the protected text was served
        return $app unless ref $app;
        my $res = $app->handle(Lyn::Http::Request->new(method => 'GET', path => $path, remote_addr => '9.9.9.9', %o));
        return $res->status . ($res->body =~ /SECRET/ ? '!' : '');
    };
    my $rpc = sub ($app, $body, %o) {
        $req->($app, '/_lyn/rpc', method => 'POST', headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' }, body => $body, %o);
    };
    my $sub = sub ($name, $text = 'SECRET') { "sub $name() {\n    return (<p>$text</p>);\n}\n" };
    my $lay = sub ($name) { "sub $name(\$children) {\n    return (<main>SECRET{\$children}</main>);\n}\n" };

    for my $g ("auth('admin');\n", "permission('a.b');\n") {
        my $kw = $g =~ s/\(.*//sr;
        is($req->($app_of->('pages/index.lynp' => $g . $sub->('Index')), '/'), '401', "$kw: page");
        is($req->($app_of->('pages/index.lynp' => $sub->('Index'), 'pages/layout.lynp' => $g . $lay->('Layout')), '/'), '401', "$kw: layout");
        is($req->($app_of->('pages/index.lynp' => "sub Index() {\n    return (<div><Box /></div>);\n}\n", 'box.lynp' => $g . $sub->('Box')), '/'), '200', "$kw: component in a page is left out");
        is($req->($app_of->('pages/index.lynp' => $sub->('Index', 'x'), 'pages/not_found.lynp' => $g . $sub->('NotFound')), '/nope'), '404', "$kw: not_found page");
        is($req->($app_of->('pages/index.lynp' => $sub->('Index', 'x'), 'pages/not_found.lynp' => $sub->('NotFound', 'x'), 'pages/layout.lynp' => $g . $lay->('Layout')), '/nope'), '404', "$kw: layout around the not_found page");
        is($req->($app_of->('e.lynp' => "route('/e');\n${g}sub e() { return 'SECRET'; }\n"), '/e'), '401', "$kw: endpoint");
        my $fn = $app_of->('e.lynp' => "${g}sub e() { return 'SECRET'; }\n", 'c.lynp' => "sub C() {\n    return (<p onClick={sub { e(); }}>c</p>);\n}\n");
        is($rpc->($fn, '{"fn":"e","args":[]}'), '401', "$kw: server function");
        is($rpc->($fn, '{"batch":[{"fn":"e","args":[]}]}'), '200', "$kw: in a batch");
        like($req->($app_of->('pages/layout.lynp' => $lay->('Layout'), 'pages/admin/layout.lynp' => $g . $lay->('Layout'), 'pages/admin/index.lynp' => $sub->('AdminIndex')), '/admin'),
            qr{<Layout> is also defined at \S+admin/layout\.lynp:2}, "$kw: a layout whose name another layout takes");
    }
    is($req->($app_of->('pages/index.lynp' => "sub Index() {\n    return (<div><Box /></div>);\n}\n", 'box.lynp' => "auth('admin');\n" . $sub->('Box')), '/', user => { id => 1, role => 'admin' }), '200!', 'a component shows to whom it may');

    my $rate = "rate_limit(max => 1, per => 60);\n";
    my $page = $app_of->('pages/index.lynp' => $rate . $sub->('Index'));
    is(join(' ', map { $req->($page, '/') } 1, 2), '200! 429', 'rate_limit: page');
    like($req->($app_of->('box.lynp' => $rate . $sub->('Box')), '/'), qr/rate_limit\(\.\.\.\) has no effect on the component Box/, 'rate_limit: component');
    like($req->($app_of->('box.lynp' => "admin(ability => 'ops');\n" . $sub->('Box')), '/'), qr/admin\(ability => \.\.\.\) has no effect on the component Box/, 'admin: component');

    my $ep = $app_of->('e.lynp' => "route('/e');\nadmin(group => 'G', ability => 'ops');\nsub e() { return 'SECRET'; }\n",
        'pages/index.lynp' => "admin(group => 'G', ability => 'ops');\nsub f() { return 'SECRET'; }\nsub Index() {\n    my \$s = state('');\n    return (<button onClick={sub { \$s = f(); }}>{\$s}</button>);\n}\n");
    is($req->($ep, '/e'), '401', "admin(ability): endpoint called directly");
    is($req->($ep, '/e', user => { id => 1, role => 'x' }), '403', '... by somebody without it');
    is($req->($ep, '/e', user => { id => 1, role => 'ops' }), '200!', '... by somebody with it');
    is($rpc->($ep, '{"fn":"f","args":[]}'), '401', 'admin(ability): server function called directly');
};

check 'H-45 a login made while the app starts is not the visitor\'s' => sub {
    Lyn::Auth->login({ id => 1, name => 'Root', role => 'admin' });
    open my $in, '<', \'';
    my $res = Lyn::Http::App->new(root => $DIR)->to_psgi->({
        REQUEST_METHOD => 'GET', PATH_INFO => '/api/whoami', QUERY_STRING => '', REMOTE_ADDR => '9.9.9.9', HTTP_HOST => 'x', 'psgi.url_scheme' => 'http', 'psgi.input' => $in,
    });
    Lyn::Auth->logout;
    unlike(join('', @{ $res->[2] }), qr/Root/, 'a visitor is a guest');
};

check 'H-13 a guard that would be weaker than it looks, or never run, is a compile error' => sub {
    my $compiles = sub ($above, $name = 'wipe') {
        eval { Lyn::Compiler::Analyzer->new("$above\nsub $name() { return 1; }\n", file => 'a.lynp')->analyze; 1 } ? 'compiles' : "$@";
    };
    like($compiles->($_), qr/one ability written as a string/, $_)
        for 'auth(ADMIN);', 'auth($ROLE);', q{auth('a', 'b');}, q{auth('');}, 'auth(undef);', q{auth(ability => 'admin');};
    like($compiles->($_), qr/takes one key written as a string/, $_)
        for 'permission(KEY);', q{permission('a.b', 'c.d');}, q{permission('a.b', enforce => STRICT);}, '# @[Permission(KEY)]';
    like($compiles->($_), qr/the guard is called ability/, $_)
        for q{admin(abilty => 'ops');}, 'admin(ability => OPS);', q{admin(permission => 'ops');};
    like($compiles->("route('/x', 'POST');"), qr/route takes a path and methods/, 'a route that would be a GET');
    like($compiles->("$_;", '_wipe'), qr/never runs on _wipe/, "$_ on a private sub")
        for "auth('admin')", "permission('a.b')", 'rate_limit(max => 5, per => 60)';
    is($compiles->($_), 'compiles', $_)
        for 'auth();', q{auth("admin");}, q{permission('a.b', label => 'L', enforce => 0);}, q{permission(key => 'a.b');}, q{admin(type => Admin::TABLE, ability => 'ops');}, q{route('/x', methods => ['POST']);};
};

check 'H-45 permissions granted during a request are not the next visitor\'s' => sub {
    my $app  = Lyn::Http::App->new(root => $DIR);
    my $call = sub { $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' }, body => '{"fn":"report","args":[]}'))->status };
    my $how;
    $app->use(sub ($req, $next) { $how->() if $how; $next->($req) });
    for my $h (sub { Lyn::Permissions->grant(['reports.view']) }, sub { Lyn::Permissions->resolve_using(sub ($u) { ['reports.view'] }) }) {
        $how = $h;
        is($call->(), 200, 'granted for this request');
        $how = undef;
        is($call->(), 401, 'and only for it');
        Lyn::Permissions->grant(undef);
        Lyn::Permissions->resolve_using(undef);
    }
    Lyn::Permissions->grant(['reports.view']);
    is($call->(), 200, 'a grant made outside a request holds as before');
    Lyn::Permissions->grant(undef);
};

check 'H-13 a slash at the end does not get a request past a middleware that compares the path' => sub {
    my $app = Lyn::Http::App->new(root => $DIR);
    $app->use(sub ($req, $next) { $req->path eq '/api/whoami' ? Lyn::Http::Response->text('no', status => 403) : $next->($req) });
    my $get = sub ($path) { $app->handle(Lyn::Http::Request->new(method => 'GET', path => $path))->status };
    is($get->('/api/whoami'),  403, 'as written');
    is($get->('/api/whoami/'), 403, 'with a slash at the end');
    is($get->('/api/whoami//'), 403, 'or two');
    is($get->($_), 404, "$_ is another path") for '//api/whoami', '/api//whoami', "/api/whoami\n", '/api/whoami ';
    is(Lyn::Http::App->new(root => $DIR)->handle(Lyn::Http::Request->new(method => 'GET', path => '/api/whoami/'))->status, 200, 'it is still served without the middleware');
};

check 'H-52 actions are pinned and the CPAN archive leaves local files out' => sub {
    my $root = "$FindBin::Bin/..";
    SKIP: {
        skip 'not a checkout of the repository', 1 unless -d "$root/.github/workflows";
        my @loose;
        for my $f (glob "$root/.github/workflows/*.yml") {
            open my $fh, '<', $f or die $!;
            while (<$fh>) { push @loose, $_ if /\buses:/ && !/\@[0-9a-f]{40} # v\d/; }
        }
        is("@loose", '', 'every action names a full commit');
    }
    SKIP: {
        skip 'MANIFEST.SKIP is not in the archive itself', 1 if -f "$root/MANIFEST" && !-f "$root/MANIFEST.SKIP";
        require ExtUtils::Manifest;
        my $skip = ExtUtils::Manifest::maniskip("$root/MANIFEST.SKIP");
        is(join(' ', grep { !$skip->($_) } '.env', '.env.production', 'examples/a/.env', 'examples/a/data/app.sqlite', 'examples/a/storage/dev-secret',
            'server.key', 'examples/a/.lyn-cache/x.json', 'node_modules/terser/index.js'), '', 'no local or secret file');
        ok(!$skip->($_), "$_ is in") for 'lib/Lyn.pm', 'runtime/dist/lyn.js', '.env.example', 'bin/lynp', 'lib/Lyn/Db.pm';
    }
};

done_testing;
