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
use Lyn::Http::DevServer;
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
    'IPv6'                       => { 'X-Forwarded-For' => '2001:db8::7' },
    'a tunnel in front of a local proxy' => { 'X-Forwarded-For' => '203.0.113.9:4000, 127.0.0.1' },
    'an address it hides'        => { 'X-Forwarded-For' => 'unknown' },
    'more than an address'       => { 'X-Forwarded-For' => '127.0.0.1:80 203.0.113.9' },
    'a quote left open in a list' => { 'X-Forwarded-For' => '"127.0.0.1' },
    'a name for an address'      => { 'X-Forwarded-For' => 'localhost' },
    'no usual way to write 127.0.0.1' => { 'X-Forwarded-For' => '127.1' },
    'nor octal'                  => { 'X-Forwarded-For' => '0177.0.0.1' },
    'nor hex'                    => { 'X-Forwarded-For' => '0x7f.0.0.1' },
    'nor with a network card'    => { 'X-Forwarded-For' => '::1%en0' },
    'a name that starts like it' => { 'X-Forwarded-For' => '127.evil.example' },
    'only the name'              => { 'X-Forwarded-Host' => 'abc.example-tunnel.dev' },
    'a second name'              => { 'X-Forwarded-Host' => 'localhost, abc.example-tunnel.dev' },
    'a name that starts like 127.0.0.1' => { 'X-Forwarded-Host' => '127.evil.example' },
    'and like [::1]'             => { 'X-Forwarded-Host' => '[::1].evil.example' },
    'a name in X-Original-Host'  => { 'X-Original-Host' => 'abc.example-tunnel.dev' },
    'Forwarded'                  => { Forwarded => 'for=127.0.0.1, for="[2001:db8::7]:4711";proto=https' },
    'Forwarded that says For'    => { Forwarded => 'For=203.0.113.9;Proto=https' },
    'Forwarded for this computer, at another name' => { Forwarded => 'for=127.0.0.1;host=evil.example' },
    'and in quotes, first'       => { Forwarded => 'host="evil.example:8080";for="127.0.0.1:4711"' },
    'Forwarded that hides it'    => { Forwarded => 'for=_hidden' },
    'Forwarded with only a name' => { Forwarded => 'proto=https;Host="abc.example-tunnel.dev:443"' },
    'an address after the address' => { Forwarded => 'for=127.0.0.1 for=203.0.113.9;proto=https' },
    'another pair after the address' => { Forwarded => 'for=127.0.0.1 by=x' },
    'something after the quotes' => { Forwarded => 'for="127.0.0.1"x' },
    'an address after the quotes' => { Forwarded => 'for="127.0.0.1"203.0.113.9' },
    'an address after empty quotes' => { Forwarded => 'proto=http;for="" 203.0.113.9' },
    'a separator in quotes'      => { Forwarded => 'for=","' },
    'a quote left open'          => { Forwarded => 'for="127.0.0.1' },
    'a quote left open before what the tunnel adds' => { Forwarded => 'for="127.0.0.1:, for="203.0.113.9:4711";host="localhost:8080"' },
    'the same with a bracket'    => { Forwarded => 'for="[::1], for="[2001:db8::7]:4711"' },
    'the same without quotes of its own' => { Forwarded => 'for="127.0.0.1:, for=203.0.113.9' },
    'a quote left open earlier'  => { Forwarded => 'by="x, for=203.0.113.9' },
    'Forwarded that is no pair'  => { Forwarded => '127.0.0.1' },
    'a backslash in quotes'      => { Forwarded => 'for="127.0.0.1\\", for=203.0.113.9' },
    map({ ("$_, though X-Forwarded-For says 127.0.0.1" => { 'X-Forwarded-For' => '127.0.0.1', $_ => '203.0.113.9' }) }
        qw(X-Real-IP CF-Connecting-IP CF-Connecting-IPv6 True-Client-IP X-Client-IP X-Cluster-Client-IP Fly-Client-IP Fastly-Client-IP CF-Ray CDN-Loop
            X-Original-Forwarded-For X-Envoy-Original-Forwarded-For X-Original-Real-IP Ali-CDN-Real-IP X-Azure-Client-IP My-Connecting-IP)),
    # A proxy that doesn't say for whom: nobody knows who that is
    map({ ("only $_->[0]: $_->[1]" => { @$_ }) } [ Via => '1.1 edge' ], [ 'X-Forwarded-Proto' => 'https' ], [ 'X-Forwarded-Port' => '443' ], [ 'X-Forwarded-Host' => 'localhost:8080' ],
        [ 'X-Forwarded-Server' => 'localhost' ], [ 'X-Original-Host' => 'localhost' ], [ Forwarded => 'proto=https' ], [ Forwarded => 'host=localhost' ]),
    'an address that is empty, and a proxy' => { 'X-Forwarded-For' => ' ', Via => '1.1 edge' },
    'Forwarded for nobody'       => { Forwarded => 'for=""' },
    'the same, unquoted'         => { Forwarded => 'for=;proto=http' },
    'Forwarded for spaces'       => { Forwarded => 'for=" "' },
    'a quote left open around a name'  => { 'X-Forwarded-For' => '127.0.0.1', 'X-Forwarded-Host' => '"localhost' },
    'a name in X-Original-Host, though X-Forwarded-For says 127.0.0.1' => { 'X-Forwarded-For' => '127.0.0.1', 'X-Original-Host' => 'abc.example-tunnel.dev' },
    'a quote closed behind a name'     => { 'X-Forwarded-For' => '127.0.0.1', 'X-Forwarded-Host' => 'localhost"' },
    'a quote left open around an address' => { 'X-Forwarded-For' => '"127.0.0.1' },
);
my %LOCAL = (
    'localhost'     => { Host => 'localhost:8080', Origin => 'http://localhost:8080', 'Sec-Fetch-Site' => 'same-origin' },
    '127.0.0.1'     => { Host => '127.0.0.1:8080' },
    '[::1]'         => { Host => '[::1]:8080' },
    'app.localhost' => { Host => 'app.localhost' },
    'no Host'       => { Host => undef },
    # A proxy at this computer that the developer's own browser went through
    'a local proxy' => { 'X-Forwarded-For' => '127.0.0.1', 'X-Forwarded-Host' => 'localhost:8080', 'X-Forwarded-Proto' => 'http', Via => '1.1 Caddy' },
    'two of them'   => { 'X-Forwarded-For' => '127.0.0.1, ::1', 'X-Original-Forwarded-For' => '127.0.0.1', 'X-Real-IP' => '::1' },
    'one that names itself' => { 'X-Forwarded-For' => '127.0.0.1', 'X-Forwarded-Host' => 'localhost', 'X-Forwarded-Server' => 'my-mac.local' },
    'one that sends Forwarded' => { Forwarded => 'for="[::1]:4711";proto=http;host=localhost:8080' },
    'one that writes spaces' => { Forwarded => ' for = "127.0.0.1" ; proto=http , for=127.0.0.1 ;by="203.0.113.1", ' },
    'a list with an empty place' => { 'X-Forwarded-For' => '127.0.0.1, , ::1', 'X-Forwarded-Host' => ' , localhost' },
    'empty headers' => { 'X-Forwarded-For' => '', 'X-Real-IP' => ' ', Forwarded => '', 'X-Forwarded-Host' => '' },
);

sub request (%o) { return Lyn::Http::Request->new(path => '/', remote_addr => '127.0.0.1', %o) }

subtest 'addresses and hosts' => sub {
    ok($V->is_loopback($_), "'$_' is this computer") for '127.0.0.1', '127.8.9.10', '127.255.255.255', '::1', '0:0:0:0:0:0:0:1', '::ffff:127.0.0.1', '::ffff:7f00:1', ' 127.0.0.1 ', 'localhost';
    ok(!$V->is_loopback($_), "'" . ($_ // 'undef') . "' isn't")
        for undef, '', '127.evil.example', '127.0.0.1.', '127.0.0.01', '0177.0.0.1', '127.0x0.0.1', '127.0.1', '::1%lo0', '::127.0.0.1', '127.0.0.1/8', "::1\0", ':', '::1::', '128.0.0.1', '126.255.255.255', '10.0.0.1', '0.0.0.0', '::', '::2', '::ffff:10.0.0.1', '2001:db8::1', '127.0.0.1.evil.test', '1127.0.0.1', '127.1', '127.0.0.256', '2130706433', '0x7f.0.0.1', 'unknown', "127.0.0.1\0", "127.0.0.1\n203.0.113.9", '127.0.0.1:80', '١٢٧.0.0.1';
    ok($V->is_local_host($_), "Host $_ names this computer") for 'localhost', 'LOCALHOST:8080', 'a.localhost', 'a-b.c_d.localhost:1', '127.0.0.1:80', '127.1.2.3', '[::1]', '[::1]:80', '::1', ' localhost ';
    ok(!$V->is_local_host($_), "Host '" . ($_ // 'undef') . "' doesn't")
        for undef, '', ':80', '[]', '[::1', '[::1].evil.example', '[::1]evil.example', '[::1]:80x', '[127.0.0.1]', '127.evil.example', '127.1', '0177.0.0.1', '0x7f.0.0.1', '[::1%lo0]', '127.0.0.1:80@evil.test', 'localhost:80evil.test', 'localhost:80:80', 'localhost:abc', 'user:pw@localhost', 'localhost/x', "localhost\n", 'evil.test', 'localhost.evil.test', 'evillocalhost', 'localhost@evil.test', '192.168.1.5', '0.0.0.0', '[2001:db8::1]', '[::]', 'localhost.', '.localhost', 'a..localhost', "localhost\0", "a\0.localhost", "\xff.localhost", "evil.test\n.localhost", "localhost\xff", "\x{202e}localhost", 'a b.localhost', 'evil.test/.localhost';
    ok($V->is_ip_host($_), "Host $_ is an address") for '192.168.1.5:80', '[2001:db8::1]:80', '127.0.0.1', '::1';
    ok(!$V->is_ip_host($_), "Host '" . ($_ // 'undef') . "' isn't") for undef, '', 'localhost', '1.2.3', '1.2.3.4.5', '999.1.1.1', '[zz]', '[::1].evil.example', '010.0.0.1', "1.2.3.4\0";
    is($V->host_name('[FE80::1]:80'), 'fe80::1', 'a name without port and brackets');
    is($V->host_name("Caf\xe9.test:8080"), "caf\xe9.test", 'a name of any letters');
    {
        local $ENV{LYN_ADMIN_HOSTS} = ' MyApp.test:8080 ,, [::5]';
        is_deeply($V->allowed_names([ 'Other.test', '' ], 'LYN_ADMIN_HOSTS'), { 'myapp.test' => 1, '::5' => 1, 'other.test' => 1 }, 'names from the environment and the app');
    }
    is_deeply($V->allowed_names(undef, 'LYN_ADMIN_HOSTS'), {}, 'or none');
    ok(!exists $ENV{LYN_ADMIN_HOSTS}, 'asking for them sets nothing in the environment');
};

subtest 'who is local' => sub {
    for my $case (sort keys %TUNNELS) {
        my $req = request(headers => $TUNNELS{$case});
        ok(defined $V->remote_header($req), "a tunnel's visitor: $case");
        ok(!$V->is_local($req), "isn't local: $case");
        ok($req->is_proxied, "is_proxied(): $case");
    }
    for my $case (sort keys %LOCAL) {
        my $headers = { map { $_ => $LOCAL{$case}{$_} } grep { defined $LOCAL{$case}{$_} } keys %{ $LOCAL{$case} } };
        is($V->remote_header(request(headers => { Host => 'localhost', %$headers })), undef, "nobody elsewhere: $case");
        ok($V->is_local(request(remote_addr => '::1', headers => $headers)), "at this computer: $case");
        ok(!$V->is_local(request(remote_addr => $_, headers => $headers)), "headers never make somebody local, from '$_': $case") for '192.168.1.20', '', 'unknown', 'fe80::1', '::ffff:192.168.1.20';
    }
    ok($V->is_local(request(remote_addr => $_, headers => $LOCAL{localhost})), "from $_") for '127.0.0.1', '127.9.9.9', '::1', '::ffff:127.0.0.1';
    ok(!$V->is_local(Lyn::Http::Request->new(path => '/', headers => $LOCAL{localhost})), 'who made no address known is not the developer');

    # The address that connected decides, whatever the app believes about its proxies
    my $req = request(remote_addr => '192.168.1.20', headers => { 'X-Forwarded-For' => '127.0.0.1' });
    $req->trust_proxies(['192.168.0.0/16']);
    is_deeply([ $req->remote_addr, $req->peer_addr ], [ '127.0.0.1', '192.168.1.20' ], 'the app believes its proxy');
    ok(!$V->is_local($req), 'the developer tools do not');
    # (and that without the header's help: a framework that has taken it away)
    ok(!$V->is_local(request(remote_addr => '127.0.0.1', peer_addr => '192.168.1.20')), 'nor somebody the framework around Lyn named');
    ok($V->is_local(request(remote_addr => '192.168.1.20', peer_addr => '127.0.0.1')), 'who connected is who counts');

    is($V->remote_header(request(headers => { 'x-real-ip' => '203.0.113.9' })), 'X-Real-Ip: 203.0.113.9', 'what gave it away');
    is($V->remote_header(request(headers => { 'CF-Ray' => 'x', 'Fly-Client-IP' => '9.9.9.9', 'X-Real-IP' => '198.51.100.1', 'X-Forwarded-For' => '203.0.113.9' })), 'X-Forwarded-For: 203.0.113.9', 'always the same one first');
    # The name the app is known by, passed on by a local proxy
    is($V->remote_header(request(headers => { Host => 'myapp.test', 'X-Forwarded-For' => '" 127.0.0.1 "', 'X-Forwarded-Host' => $_ })), undef, "the app's own name: $_") for 'myapp.test:443', '"MyApp.test"', 'localhost:8080';
    ok(defined $V->remote_header(request(headers => { 'X-Forwarded-Host' => 'myapp.test' })), 'a name, and no Host to compare it with');
    is($V->remote_header(request(headers => { 'X.Forwarded.For' => '1.2.3.4' })), 'X-Forwarded-For: 1.2.3.4', 'under any name servers mix up');
    is($V->remote_header(request(other_headers => [ [ 'x_forwarded_for', '1.2.3.4' ] ])), 'X-Forwarded-For: 1.2.3.4', 'also one the server kept apart');
    ok(defined $V->remote_header(request(headers => { ' c X-Anything' => 'x' })), 'a folded line glued to the next');
    ok(defined $V->remote_header(request(headers => { 'x-ax-forwarded-for' => '1.2.3.4' })), 'or one without a colon');
    # Sent twice, as a list or under two spellings: neither hides the other
    for my $two ([ '127.0.0.1', '203.0.113.9' ], [ '203.0.113.9', '127.0.0.1' ]) {
        ok(!$V->is_local(request(headers => $_)), "both values count: @$two") for { 'X-Forwarded-For' => $two }, { 'X-Forwarded-For' => $two->[0], 'x-forwarded-for' => $two->[1] },
            { 'X-Forwarded-For' => $two->[0], 'X_Forwarded_For' => $two->[1] }, { 'X.Forwarded.For' => $two->[0], 'X-Forwarded-For' => $two->[1] };
        ok(!$V->is_local(request(headers => { 'X-Forwarded-For' => $two->[0] }, other_headers => [ [ 'x_forwarded_for', $two->[1] ] ])), "also apart: @$two");
    }
    is_deeply(request(headers => { Cookie => [ 'a=1', undef, 'b=2' ], Accept => [], Host => undef })->headers, { cookie => 'a=1; b=2' }, 'headers given as lists');
    is($V->remote_header(request(headers => { map { $_ => '203.0.113.9' } qw(X-Forwarded X-Request-Id Not-Forwarded Accept Referer X-Client-IP-Country) })), undef, 'other headers say nothing');
    is($V->remote_header(request(headers => { Via => '1.1 x', 'X-Forwarded-For' => '127.0.0.1', 'X-Forwarded-Proto' => 'https' })), undef, 'nor a proxy that says it is for this computer');
    is($V->remote_header(request(headers => { Via => '1.1 x', 'X-Forwarded-Proto' => 'https' })), 'Via: 1.1 x', 'one that says nothing is named');
    is($V->reason(request()), '', 'no reason without one');
    like($V->reason(request(headers => { 'X-Real-IP' => "1.1 x\n\e[31m" . 'é' x 5000 })), qr/\(X-Real-Ip: 1\.1 x\?\?\[31m\?+\): open it at localhost/, 'a reason is plain text');
    ok(length($V->reason(request(headers => { 'X-Real-IP' => '9' x 5000 }))) < 300, 'and short');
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
            for [ '192.168.1.20', '127.0.0.1' ], [ '127.0.0.1', '203.0.113.9' ], [ '127.0.0.1', '127.0.0.1, 203.0.113.9' ];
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

subtest 'a connection that is gone before its address is asked for' => sub {
    # (accept() gives a socket, but the other side has closed it already: the system knows no address of it any more)
    my $server = Lyn::Http::DevServer->new(app => fresh(), quiet => 1);
    my $status = sub ($peer) {
        my $c = { in => "GET /_lyn/studio/api/overview HTTP/1.1\r\nHost: localhost:8080\r\nX-Lyn-Studio: 1\r\n\r\n", peer => $peer };
        my ($got) = $server->_answer($c, $server->{app}->to_psgi) =~ m{\AHTTP/1\.1 (\d+)};
        return $got;
    };
    is($status->(undef), 403, 'nobody knows who it was, so it is not the developer');
    is($status->('127.0.0.1'), 200, 'who is known to be here is');
};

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
    is($doors->('127.0.0.1', $_), '403 403', $_) for 'X-Forwarded-For: 203.0.113.9', 'x-real-ip:203.0.113.9', 'Forwarded: for=203.0.113.9', 'Forwarded: for=127.0.0.1 for=203.0.113.9', 'Forwarded: for="127.0.0.1"x', 'X_Forwarded_For: 203.0.113.9', 'X.Forwarded.For: 203.0.113.9', 'x-forwarded_for: 203.0.113.9', 'X-Original-Forwarded-For: 203.0.113.9', 'X-Forwarded-Host: abc.example-tunnel.dev', 'Host: [::1].evil.example', 'Host: 127.evil.example', 'Host: 127.1', 'Host: evil.test', "Host: evil.test:$port", "Host: \xff.localhost", 'CF-Connecting-IP: 203.0.113.9';
    is($doors->('127.0.0.1', @$_), '200 200', "a proxy at this computer: @$_") for [ 'X-Forwarded-For: 127.0.0.1' ], [ 'X-Forwarded-For: 127.0.0.1', 'X-Forwarded-For: ::1', 'Via: 1.1 Caddy' ], [ 'Forwarded: for="[::1]:80";proto=http' ];
    for my $name (qw(X-Forwarded-For X-Real-IP Forwarded X_Forwarded_For)) {
        my $of = $name eq 'Forwarded' ? 'for=' : '';
        is($doors->('127.0.0.1', "$name: $of$_->[0]", "$name: $of$_->[1]"), '403 403', "$name twice, $_->[0] first") for [ '127.0.0.1', '203.0.113.9' ], [ '203.0.113.9', '127.0.0.1' ];
    }
    is($doors->('127.0.0.1', 'X-Original-Forwarded-For: 203.0.113.9', 'X-Forwarded-For: 127.0.0.1'), '403 403', 'an ingress that kept the first list apart');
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
