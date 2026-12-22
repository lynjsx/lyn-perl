use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use IO::Socket::INET;
use IPC::Open3 qw(open3);
use JSON::PP ();
use LynTest::App qw(app_dir ask studio admin json have_sqlite quietly);

use Lyn::Admin;
use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Env;
use Lyn::Http::LocalVisitor;
use Lyn::Integration::Mojolicious;

# Who counts as the developer at this computer. A tunnel (ngrok, cloudflared, a forwarded port) connects from 127.0.0.1
# for visitors anywhere: they must not get Studio, the Admin Console without a password, or its quick sign-in.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
my $V = 'Lyn::Http::LocalVisitor';
my @KEYS = qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_HOSTS LYN_STUDIO_HOSTS LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH);
delete @ENV{@KEYS};
$ENV{LYN_APP_SECRET} = 'local-visitor-test-secret-0123456789';

# What visitors of a tunnel send: its own name, or the Host rewritten to localhost, with each kind of header
my %TUNNELS = (
    'its own name'               => { Host => 'abc.example-tunnel.dev', 'X-Forwarded-For' => '203.0.113.9', Origin => 'https://abc.example-tunnel.dev' },
    'Host rewritten'             => { 'X-Forwarded-For' => '203.0.113.9' },
    'a visitor who says 127.0.0.1' => { 'X-Forwarded-For' => '127.0.0.1, 203.0.113.9' },
    'only 127.0.0.1'             => { 'X-Forwarded-For' => '127.0.0.1' },
    'IPv6'                       => { 'X-Forwarded-For' => '2001:db8::7' },
    'a local proxy behind one'   => { 'X-Forwarded-For' => '203.0.113.9:4000, 127.0.0.1' },
    'an address it hides'        => { 'X-Forwarded-For' => 'unknown' },
    'an empty one'               => { 'X-Forwarded-For' => '' },
    'only the name'              => { 'X-Forwarded-Host' => 'abc.example-tunnel.dev' },
    'only the scheme'            => { 'X-Forwarded-Proto' => 'https' },
    'Forwarded'                  => { Forwarded => 'for=127.0.0.1, for="[2001:db8::7]:4711";proto=https' },
    'Forwarded, a quote left open' => { Forwarded => 'for="127.0.0.1:, for="203.0.113.9:4711";host="localhost:8080"' },
    'Via'                        => { Via => '1.1 proxy' },
    'names with _'               => { 'X_Forwarded_For' => '127.0.0.1' },
    map({ ($_ => { $_ => '203.0.113.9' }) } qw(X-Real-IP CF-Connecting-IP CF-Connecting-IPv6 True-Client-IP X-Client-IP X-Cluster-Client-IP Fly-Client-IP Fastly-Client-IP CF-Ray CDN-Loop X-Original-Forwarded-For X-Original-Host)),
);
my %LOCAL = (
    'localhost'     => { Host => 'localhost:8080', Origin => 'http://localhost:8080', 'Sec-Fetch-Site' => 'same-origin' },
    '127.0.0.1'     => { Host => '127.0.0.1:8080' },
    '[::1]'         => { Host => '[::1]:8080' },
    'app.localhost' => { Host => 'app.localhost' },
    'no Host'       => { Host => undef },
);

sub request (%o) { return Lyn::Http::Request->new(path => '/', remote_addr => '127.0.0.1', %o) }

subtest 'addresses and hosts' => sub {
    ok($V->is_loopback($_), "'$_' is this computer") for '127.0.0.1', '127.8.9.10', '127.255.255.255', '::1', '0:0:0:0:0:0:0:1', '::ffff:127.0.0.1', '::ffff:7f00:1', ' 127.0.0.1 ', 'localhost';
    ok(!$V->is_loopback($_), "'" . ($_ // 'undef') . "' isn't")
        for undef, '', '128.0.0.1', '126.255.255.255', '10.0.0.1', '0.0.0.0', '::', '::2', '::ffff:10.0.0.1', '2001:db8::1', '127.0.0.1.evil.test', '1127.0.0.1', '127.1', '127.0.0.256', '2130706433', '0x7f.0.0.1', 'unknown', "127.0.0.1\0", "127.0.0.1\n203.0.113.9", '127.0.0.1:80', '١٢٧.0.0.1';
    ok($V->is_local_host($_), "Host $_ names this computer") for 'localhost', 'LOCALHOST:8080', 'a.localhost', 'a-b.c_d.localhost:1', '127.0.0.1:80', '127.1.2.3', '[::1]', '[::1]:80', '::1', ' localhost ';
    ok(!$V->is_local_host($_), "Host '" . ($_ // 'undef') . "' doesn't")
        for undef, '', ':80', '[]', '[::1', 'evil.test', 'localhost.evil.test', 'evillocalhost', 'localhost@evil.test', '192.168.1.5', '0.0.0.0', '[2001:db8::1]', '[::]', 'localhost.', '.localhost', 'a..localhost', "localhost\0", "a\0.localhost", "\xff.localhost", "evil.test\n.localhost", "localhost\xff", "\x{202e}localhost", 'a b.localhost', 'evil.test/.localhost';
    ok($V->is_ip_host($_), "Host $_ is an address") for '192.168.1.5:80', '[2001:db8::1]:80', '127.0.0.1', '::1';
    ok(!$V->is_ip_host($_), "Host '" . ($_ // 'undef') . "' isn't") for undef, '', 'localhost', '1.2.3', '1.2.3.4.5', '999.1.1.1', '[zz]', "1.2.3.4\0";
    is($V->host_name('[FE80::1]:80'), 'fe80::1', 'a name without port and brackets');
    {
        local $ENV{LYN_ADMIN_HOSTS} = ' MyApp.test:8080 ,, [::5]';
        is_deeply($V->allowed_names([ 'Other.test', '' ], 'LYN_ADMIN_HOSTS'), { 'myapp.test' => 1, '::5' => 1, 'other.test' => 1 }, 'names from the environment and the app');
    }
    is_deeply($V->allowed_names(undef, 'LYN_ADMIN_HOSTS'), {}, 'or none');
};

subtest 'who is local' => sub {
    for my $case (sort keys %TUNNELS) {
        my $req = request(headers => $TUNNELS{$case});
        ok(defined $V->proxy_header($req), "a tunnel's visitor: $case");
        ok(!$V->is_local($req), "isn't local: $case");
    }
    ok($V->is_local(request(remote_addr => $_, headers => $LOCAL{localhost})), "from $_") for '127.0.0.1', '127.9.9.9', '::1', '::ffff:127.0.0.1';
    ok(!$V->is_local(request(remote_addr => $_, headers => $LOCAL{localhost})), "not from '$_'") for '192.168.1.20', '', 'fe80::1', '::ffff:192.168.1.20';
    ok(!$V->is_local(request(remote_addr => '192.168.1.20', headers => { 'X-Forwarded-For' => '127.0.0.1' })), 'headers never make somebody local');

    # The address that connected decides, whatever the app believes about its proxies
    my $req = request(remote_addr => '192.168.1.20', headers => { 'X-Forwarded-For' => '127.0.0.1' });
    $req->trust_proxies(['192.168.0.0/16']);
    is_deeply([ $req->remote_addr, $req->peer_addr ], [ '127.0.0.1', '192.168.1.20' ], 'the app believes its proxy');
    ok(!$V->is_local($req), 'the developer tools do not');
    # (and that without the header's help: a framework that has taken it away)
    ok(!$V->is_local(request(remote_addr => '127.0.0.1', peer_addr => '192.168.1.20')), 'nor somebody the framework around Lyn named');
    ok($V->is_local(request(remote_addr => '192.168.1.20', peer_addr => '127.0.0.1')), 'who connected is who counts');

    is($V->proxy_header(request(headers => { 'x-real-ip' => '203.0.113.9' })), 'X-Real-Ip: 203.0.113.9', 'what gave it away');
    is($V->proxy_header(request(headers => { 'X-Forwarded-Proto' => 'https', 'X-Forwarded-For' => '203.0.113.9' })), 'X-Forwarded-For: 203.0.113.9', 'an address first');
    is($V->proxy_header(request(headers => { 'X.Forwarded.For' => '1.2.3.4' })), 'X-Forwarded-For: 1.2.3.4', 'under any name servers mix up');
    is($V->proxy_header(request(other_headers => [ [ 'x_forwarded_for', '1.2.3.4' ] ])), 'X-Forwarded-For: 1.2.3.4', 'also one the server kept apart');
    ok(defined $V->proxy_header(request(headers => { ' c X-Anything' => 'x' })), 'a folded line glued to the next');
    ok(defined $V->proxy_header(request(headers => { 'x-ax-forwarded-for' => 'x' })), 'or one without a colon');
    is($V->proxy_header(request(headers => { 'X-Forwarded' => 'x', 'X-Request-Id' => 'x', 'Not-Forwarded' => 'x', Accept => 'x' })), undef, 'other headers say nothing');
    is($V->reason(request()), '', 'no reason without one');
    like($V->reason(request(headers => { Via => "1.1 x\n\e[31m" . 'é' x 5000 })), qr/\(Via: 1\.1 x\?\?\[31m\?+\): open it at localhost/, 'a reason is plain text');
    ok(length($V->reason(request(headers => { Via => 'x' x 5000 }))) < 300, 'and short');
};

sub fresh (%o) {
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Env->reset_loaded; Lyn::Admin->reset; Lyn::AdminPanel->reset_rate_limits;
    delete @ENV{@KEYS};
    my %config = (name => 'Shop', $o{users} ? (database => 'app.sqlite') : (), %{ $o{config} // {} });
    my $app = Lyn::Http::App->from_dir(app_dir('lyn.json' => JSON::PP->new->encode(\%config), 'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n"), dev => 1);
    if ($o{users}) {
        Lyn::Db::Schema->new->create('users', sub ($t) { $t->id; $t->string('name'); $t->string('email'); $t->string('role'); $t->string('password')->nullable });
        Lyn::Db->table('users')->insert({ name => 'Maya', email => 'maya@example.com', role => 'admin' });
    }
    return $app;
}

# The statuses of [Studio, a change in Studio, the console, the quick sign-in]
sub doors ($app, %o) {
    return [
        (studio($app, 'overview', undef, %o))[0], (studio($app, 'cache/flush', {}, %o))[0],
        (admin($app, 'schema', undef, %o))[0], (admin($app, 'dev-login', { id => 1 }, %o))[0],
    ];
}

subtest 'every door' => sub {
    my $app = fresh();    # (no users table: the console asks for no sign-in)
    is_deeply(doors($app, headers => $LOCAL{$_}), [ 200, 200, 200, 403 ], "open to the developer: $_") for sort keys %LOCAL;
    is_deeply(doors($app, headers => $TUNNELS{$_}), [ 403, 403, 403, 403 ], "closed to a tunnel's visitor: $_") for sort keys %TUNNELS;
    is_deeply(doors($app, peer => $_, headers => { 'X-Forwarded-For' => '127.0.0.1' }), [ 403, 403, 403, 403 ], "and to '$_'") for '192.168.1.20', '';
    is_deeply(doors($app, headers => { Host => 'evil.test' }), [ 403, 403, 403, 403 ], 'and to a page that points a name of its own here');
    my ($status, $data) = studio($app, 'overview', undef, headers => { 'X-Real-IP' => '203.0.113.9' });
    like($data->{error}, qr/X-Real-Ip: 203\.0\.113\.9/, 'it says what gave them away');
    is(ask($app, 'GET', $_, headers => $TUNNELS{'Host rewritten'})->{status}, 403, "$_ too") for '/_lyn/studio', '/_lyn/admin', '/_lyn/admin/login';

    # A name that is allowed isn't a visitor who is
    @ENV{qw(LYN_ADMIN_HOSTS LYN_STUDIO_HOSTS)} = ('abc.example-tunnel.dev,myapp.test') x 2;
    is_deeply(doors($app, headers => $TUNNELS{'its own name'}), [ 403, 403, 403, 403 ], "an allowed name doesn't let a tunnel's visitors in");
    is_deeply(doors($app, headers => { Host => 'myapp.test' }), [ 200, 200, 200, 403 ], 'a name from /etc/hosts works, but not for the quick sign-in');
};

subtest 'every door, for an app that trusts proxies' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    for my $users (0, 1) {
        my $app = fresh(users => $users, config => { trusted_proxies => [ '192.168.0.0/16', '127.0.0.1' ] });
        is_deeply(doors($app, headers => $LOCAL{localhost}), $users ? [ 200, 200, 401, 200 ] : [ 200, 200, 200, 403 ], 'the developer comes in');
        is_deeply(doors($app, peer => $_->[0], headers => { 'X-Forwarded-For' => $_->[1] }), [ 403, 403, 403, 403 ], "$_->[1] by way of $_->[0] doesn't")
            for [ '192.168.1.20', '127.0.0.1' ], [ '127.0.0.1', '203.0.113.9' ], [ '127.0.0.1', '127.0.0.1' ];
    }
};

subtest 'names that are not text' => sub {
    # Header values are bytes: one that isn't UTF-8, or has a NUL, is refused with an answer that is still JSON
    my $app = fresh();
    for my $junk ("\xff\xfe", "localhost\xff", "localhost\0", "\0", "loc\0alhost", "\xe2\x98", "\xe2\x80\xaelocalhost", '<script>', 'a b', 'a' x 9000) {
        my $shown = substr($junk, 0, 20) =~ s/([^\x20-\x7e])/sprintf '\\x%02x', ord $1/ger;
        my %cases = (Host => { Host => $junk }, Origin => { Origin => "http://$junk" }, 'Sec-Fetch-Site' => { 'Sec-Fetch-Site' => $junk }, 'X-Forwarded-For' => { 'X-Forwarded-For' => $junk }, 'X-Forwarded-Host' => { 'X-Forwarded-Host' => $junk });
        for my $name (sort keys %cases) {
            is_deeply(doors($app, headers => $cases{$name}), [ 403, 403, 403, 403 ], "$name: $shown");
            for my $answer (map { json($_) } ask($app, 'GET', '/_lyn/studio/api/overview', headers => { 'X-Lyn-Studio' => 1, %{ $cases{$name} } }), ask($app, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => 1, %{ $cases{$name} } })) {
                ok(length($answer->{error} // '') && length($answer->{error}) < 800, "$name: $shown, says why, briefly");
            }
        }
    }
};

subtest 'inside another framework' => sub {
    # Mojolicious with MOJO_REVERSE_PROXY takes remote_address from X-Forwarded-For
    package FakeMojo {
        sub new ($class, %o) { return bless {%o}, $class }
        our $AUTOLOAD;
        sub AUTOLOAD ($self, @) { my $n = $AUTOLOAD =~ s/.*:://r; return if $n eq 'DESTROY'; return $self->{$n} }
        sub can ($self, $name) { return ref $self && exists $self->{$name} ? sub ($s, @) { $s->{$name} } : $self->SUPER::can($name) }
    }
    my $status = sub (%o) {
        my $route;
        my $answer = {};
        my $app = FakeMojo->new;
        no warnings 'once';
        local *FakeMojo::helper = sub { };
        local *FakeMojo::any = sub ($self, $path, $defaults, $cb) { $route = $cb };
        $app->{routes} = $app;
        Lyn::Integration::Mojolicious->attach($app, lyn_app => fresh());
        my $text = sub ($s) { FakeMojo->new(to_string => $s) };
        my $c = FakeMojo->new(
            stash => {}, tx => FakeMojo->new(%{ $o{tx} }),
            req => FakeMojo->new(method => 'GET', body => '', headers => FakeMojo->new(to_hash => { Host => 'localhost', 'X-Lyn-Studio' => '1', %{ $o{headers} // {} } }),
                url => FakeMojo->new(path => $text->('/_lyn/studio/api/overview'), query => $text->(''))),
            res => FakeMojo->new(headers => FakeMojo->new),
        );
        local *FakeMojo::header = sub { };
        local *FakeMojo::add = sub { };
        local *FakeMojo::render = sub ($self, %args) { $answer = \%args };
        $route->($c);
        return $answer->{status};
    };
    is($status->(tx => { remote_address => '127.0.0.1', original_remote_address => '127.0.0.1' }), 200, 'the developer');
    is($status->(tx => { remote_address => '127.0.0.1', original_remote_address => '192.168.1.20' }), 403, 'somebody whom a header calls 127.0.0.1');
    is($status->(tx => { remote_address => '192.168.1.20' }), 403, 'an older Mojolicious');
    is($status->(tx => { remote_address => '127.0.0.1' }), 200, 'and its developer');
    is($status->(tx => {}), 403, 'no address, no access');
};

# ---- through `lynp serve`, over sockets: what a server makes of headers decides as much as the rule does

# An address of this computer that others can reach, or undef (nothing is sent)
sub network_address () {
    my $s = IO::Socket::INET->new(Proto => 'udp', PeerAddr => '192.0.2.1', PeerPort => 9) or return undef;
    my $ip = $s->sockhost;
    return defined $ip && $ip !~ /\A(?:127\.|0\.)/ ? $ip : undef;
}

sub free_port () {
    for (1 .. 50) {
        my $port = 20_000 + int rand 40_000;
        my $s = IO::Socket::INET->new(LocalAddr => '0.0.0.0', LocalPort => $port, Listen => 1, Proto => 'tcp') or next;
        close $s;
        return $port;
    }
    die 'no free port';
}

# The status and the body of an answer to these header lines, sent as they are
sub raw ($address, $port, $path, @lines) {
    local $SIG{PIPE} = 'IGNORE';    # (it answers a broken request before all of it is sent)
    my $s = IO::Socket::INET->new(PeerAddr => $address, PeerPort => $port, Proto => 'tcp', Timeout => 5) or return (0, '');
    binmode $s;
    print {$s} join("\r\n", @lines && $lines[0] =~ /\A[A-Z]+ / ? () : "GET $path HTTP/1.1", @lines, 'Connection: close', '', '');
    my $all = do { local $/; <$s> } // '';
    my ($status) = $all =~ m{\AHTTP/1\.1 (\d+)};
    return ($status // 0, $all =~ s/\A.*?\r\n\r\n//sr);
}

subtest 'over sockets' => sub {
    delete @ENV{@KEYS};
    my $dir = app_dir('lyn.json' => '{"name": "Shop"}', 'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n");
    my $port = free_port();
    my $root = abs_path("$RealBin/..");
    my $log = tempdir(CLEANUP => 1) . '/log';
    CORE::open my $out, '>', $log or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        CORE::open STDOUT, '>&', $out;
        CORE::open STDERR, '>&', $out;
        exec $^X, "-I$root/lib", "$root/bin/lynp", 'serve', $dir, '--host', '0.0.0.0', "--port=$port" or do { require POSIX; POSIX::_exit(127) };
    }
    my $end = time + 20;
    while (time < $end) { last if (raw('127.0.0.1', $port, '/', "Host: localhost:$port"))[0]; select undef, undef, undef, 0.1 }

    my @own = ("Host: localhost:$port", 'X-Lyn-Studio: 1', 'X-Lyn-Admin: 1');
    my $doors = sub ($address, @lines) {
        my @send = (@lines && $lines[0] =~ /\AHost:/ ? @own[ 1, 2 ] : @own, @lines);
        return join ' ', map { (raw($address, $port, $_, @send))[0] } '/_lyn/studio/api/overview', '/_lyn/admin/api/schema';
    };
    is($doors->('127.0.0.1'), '200 200', 'the developer');
    is($doors->('127.0.0.1', "Host: 127.0.0.1:$port"), '200 200', 'at 127.0.0.1');
    is($doors->('127.0.0.1', $_), '403 403', $_) for 'X-Forwarded-For: 203.0.113.9', 'X-Forwarded-For: 127.0.0.1', 'x-real-ip:203.0.113.9', 'Forwarded: for=203.0.113.9', 'X_Forwarded_For: 127.0.0.1', 'X.Forwarded.For: 127.0.0.1', 'x-forwarded_for: 127.0.0.1', 'Host: evil.test', "Host: evil.test:$port", "Host: \xff.localhost", 'CF-Connecting-IP: 203.0.113.9';
    for my $name (qw(X-Forwarded-For X-Real-IP Forwarded X_Forwarded_For)) {
        is($doors->('127.0.0.1', "$name: $_->[0]", "$name: $_->[1]"), '403 403', "$name twice, $_->[0] first") for [ '127.0.0.1', '203.0.113.9' ], [ '203.0.113.9', '127.0.0.1' ];
    }
    is($doors->('127.0.0.1', 'X-Forwarded-For: 203.0.113.9', 'X_Forwarded_For: 127.0.0.1'), '403 403', 'the same name with _ last');
    is($doors->('127.0.0.1', @$_), '400 400', 'a broken header: ' . join(' | ', @$_) =~ s/\0/\\0/r)
        for [ 'X-A: b', ' c', 'X-Forwarded-For: 203.0.113.9' ], [ 'X-A', 'X-Forwarded-For: 203.0.113.9' ], ["Host: localhost\0"], [ 'Host: localhost', 'Host: evil.test' ], ["X-Forwarded-For : 203.0.113.9"];
    is((raw('127.0.0.1', $port, '', "GET http://evil.test/_lyn/studio/api/overview HTTP/1.1", 'Host: evil.test', @own[ 1, 2 ]))[0], 403, 'the form of address that proxies use');
    like((raw('127.0.0.1', $port, '/_lyn/studio/api/overview', @own, 'X-Forwarded-For: 203.0.113.9'))[1], qr/X-Forwarded-For: 203\.0\.113\.9/, 'says why');

    SKIP: {
        my $lan = network_address() // skip 'this computer has no address in a network', 4;
        is((raw($lan, $port, '/', "Host: $lan:$port"))[0], 200, 'the app itself is reached over the network');
        is($doors->($lan, "Host: $lan:$port"), '403 403', 'its developer tools are not');
        is($doors->($lan, "Host: localhost:$port"), '403 403', 'whatever Host says');
        is($doors->($lan, "Host: localhost:$port", 'X-Forwarded-For: 127.0.0.1'), '403 403', 'and X-Forwarded-For');
    }
    kill 'TERM', $pid;
    waitpid $pid, 0;
    close $out;
    CORE::open my $in, '<', $log or die $!;
    my $said = do { local $/; <$in> };
    like($said, qr{http://localhost:$port/_lyn/studio}, 'the server names Studio at localhost, where it works') or diag $said;
    unlike($said, qr{0\.0\.0\.0:\d+/_lyn}, 'never at 0.0.0.0');
};

done_testing;
