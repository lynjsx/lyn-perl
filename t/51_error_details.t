use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Cwd ();
use File::Temp qw(tempdir);
use IO::Socket::INET;
use LynTest::App qw(ask admin app_dir spew quietly json);
use Lyn::Auth;
use Lyn::Db;
use Lyn::Dev::Mask;
use Lyn::Dev::Profiler;
use Lyn::Env;
use Lyn::Http::App;
use Lyn::Http::DevServer;

# What an error tells reaches only a visitor at the developer's own computer, and never with a password. The terminal
# always has it. And: a .env that says production is production; an address in a header keeps its meaning.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH)};
$ENV{LYN_APP_SECRET} = 'error-details-test-secret-0123456789';
my $MASK = "\x{2022}" x 8;
$_->reset for qw(Lyn::Db Lyn::Auth);

my $FAIL = q{die "no route to mysql://app:" . reverse('1@te-rc3S') . '@db.example/shop'; # the-source-line};
my %FILES = (
    'ui/pages/index.lynp' => "sub save() { $FAIL\n}\nsub Home() { my \$n = state(0); return <button onClick={sub { \$n = save() }}>{\$n}</button>; }\n",
    'ui/pages/boom.lynp'  => "# a page\nsub Boom() {\n    my \$x = 1;\n    $FAIL\n    return <p>never</p>;\n}\n",
    'ui/api/shop.lynp'    => "route('/api/fail');\nsub fail_it() { $FAIL\n}\nroute('/api/gone');\nsub gone() { die Lyn::RpcError->new('It is sold out', 409); }\n"
        . "route('/api/item');\nadmin(title => 'Fail');\nsub item() { $FAIL\n}\nroute('/go');\nsub go(\$next = '') { return Lyn::Http::Response->redirect(\$next); }\n"
        . "route('/hand');\nsub hand(\$next = '') { return Lyn::Http::Response->new(status => 302, headers => { Location => \$next, 'X-Note' => \"a\\x{10a}b \\x{e9}\" }); }\n",
    'ui/pages/there.lynp' => "sub There(\$next = '/') { Page->redirect(\$next); return <p>x</p>; }\n",
);
my @DETAILS = ('no route to', 'the-source-line', 'boom.lynp', 'shop.lynp', 'index.lynp', '/ui/', ' line ', 'S3cr-et', 'RuntimeError');
my @RPC = (headers => { 'X-Lyn-Rpc' => '1' }, body => '{"fn":"save","args":[]}');
my @ELSEWHERE = (
    [ 'on the network', peer => '192.0.2.7' ], [ 'through a tunnel', headers => { 'X-Forwarded-For' => '192.0.2.7' } ], [ 'behind a content network', headers => { 'CF-Connecting-IP' => '192.0.2.7' } ],
    [ 'who claims to be local', peer => '192.0.2.7', headers => { 'X-Forwarded-For' => '127.0.0.1' } ],
);
sub said ($cb) { my $got; my (undef, undef, $said) = quietly(sub { $got = $cb->(); 1 }); return ($got, $said) }
sub together (%o) { my %all; for my $o (\%o) { %all = %$o } return %all }

subtest 'pages, endpoints and server functions' => sub {
    my $dir = app_dir(%FILES);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    for my $case (
        [ 'a page', GET => '/boom', [], [ 'boom.lynp', 'boom.lynp:4', 'the-source-line', "no route to mysql://$MASK\@db.example/shop" ], 'Something went wrong' ],
        [ 'a page as JSON', GET => '/boom', [ headers => { Accept => 'application/json' } ], [ 'boom.lynp', 'no route to' ], 'Internal server error' ],
        [ 'an endpoint', GET => '/api/fail', [], [ 'shop.lynp', '"line":2', '"exception":"die"', 'no route to' ], 'Internal server error' ],
        [ 'a server function', POST => '/_lyn/rpc', \@RPC, [ 'index.lynp', '"line":1', 'no route to' ], 'Internal server error' ],
        [ 'of a batch', POST => '/_lyn/rpc', [ @RPC[ 0, 1 ], body => '{"batch":[{"fn":"save","args":[]}]}' ], [ 'index.lynp', 'no route to' ], 'Internal server error' ],
    ) {
        my ($name, $method, $path, $with, $tells, $plain) = @$case;
        my %with = @$with;
        my $status = $name eq 'of a batch' ? 200 : 500;
        my ($res, $said) = said(sub { ask($app, $method, $path, %with) });
        is($res->{status}, $status, "$name: for the developer");
        utf8::decode($res->{body});
        like($res->{body}, qr/\Q$_\E/) for @$tells;
        unlike($res->{body}, qr/S3cr/, 'without the password');
        like($said, qr/\A\[lyn\] internal error: no route to .* line \d+/, 'in the terminal');
        unlike($said, qr/S3cr/);
        for my $who (@ELSEWHERE) {
            my ($what, %o) = @$who;
            ($res, $said) = said(sub { ask($app, $method, $path, %with, %o, headers => { %{ $with{headers} // {} }, %{ $o{headers} // {} } }) });
            is($res->{status}, $status, "$name: somebody $what");
            like($res->{body}, qr/\Q$plain\E/);
            is_deeply([ grep { index($res->{body}, $_) >= 0 } @DETAILS ], [], 'no details');
            like($said, qr/no route to/, 'the terminal has them');
        }
    }
    for my $who ([''], @ELSEWHERE) {
        my (undef, %o) = @$who;
        my $res = ask($app, GET => '/api/gone', %o);
        is("$res->{status} " . json($res)->{error}, '409 It is sold out', 'what the app says to its visitors is for everybody');
    }
    my ($res) = said(sub { ask($app, GET => '/boom', peer => '192.0.2.7') });
    like($res->{body}, qr{<title>Lyn error</title>.*in the terminal of the development server}s, 'the plain page says where the details are');
    is($res->{headers}{'cache-control'}, 'no-store');

    # The console, which a guard opens to somebody elsewhere
    $app->admin(guard => sub { 1 });
    for my $o ([], [ peer => '192.0.2.7' ]) {
        my $data;
        my (undef, $said) = said(sub { $data = admin($app, 'invoke', { id => 'endpoint:GET:/api/item' }, @$o); 1 });
        is($data->{error}, @$o ? 'Internal Server Error' : "no route to mysql://$MASK\@db.example/shop", @$o ? 'an item of the console: nothing' : 'an item of the console');
        like($said, qr/no route to/);
    }
};

subtest 'files that don\'t compile' => sub {
    my $dir = app_dir(%FILES);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    spew("$dir/ui/pages/boom.lynp", "sub Boom() {\n    return <main><p>no route to</main>;\n}\n");
    my ($res) = said(sub { ask($app, GET => '/') });
    is($res->{status}, 500);
    like($res->{body}, qr/Lyn::CompileError/) and like($res->{body}, qr/boom\.lynp:2/) and like($res->{body}, qr{<b[^>]*>    2      return}, 'with the code');
    ($res, my $said) = said(sub { ask($app, GET => '/', peer => '192.0.2.7') });
    like($res->{body}, qr/Something went wrong/) and unlike($res->{body}, qr/boom|CompileError|<main>/);
    like($said, qr/boom\.lynp:2/, 'in the terminal');
};

subtest 'an app behind a link' => sub {
    my $dir = app_dir(%FILES);
    my $at  = tempdir(CLEANUP => 1);
    symlink $dir, "$at/linked" or plan skip_all => 'no links here';
    my $app = Lyn::Http::App->from_dir("$at/linked", dev => 1);
    my ($res) = said(sub { ask($app, GET => '/boom') });
    like($res->{body}, qr{<p>ui/pages/boom\.lynp:4</p>}, 'the file and line');
    like($res->{body}, qr/the-source-line/);
};

subtest 'the app\'s modules, boot.pl and lyn.json while it runs' => sub {
    my %app = (%FILES, 'lyn.json' => '{"name": "A"}', 'app/ErrShop/V.pm' => "package ErrShop::V; sub v { 1 } 1;\n", 'app/ErrShop/W.pm' => "package ErrShop::W; use ErrShop::V; sub w { 1 } 1;\n",
        'app/boot.pl' => "use ErrShop::W;\n1;\n", 'ui/pages/v.lynp' => "sub V() { return <p>v{ErrShop::V::v()}w{ErrShop::W::w()}</p>; }\n");
    my $dir = app_dir(%app);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my $get = sub { my ($res) = said(sub { ask($app, GET => '/v') }); return $res->{status} == 200 ? $res->{body} =~ m{<p>(.*?)</p>} ? $1 : '' : $res->{body} };
    is($get->(), 'v1w1');
    spew("$dir/app/ErrShop/V.pm", "package ErrShop::V; sub v { 2 \n");
    like($get->(), qr/syntax error|Missing right curly/, "a mistake in a module, request $_") for 1, 2;
    spew("$dir/app/ErrShop/V.pm", "package ErrShop::V; sub v { 22 } 1;\n");
    is($get->(), 'v22w1', 'mended');
    spew("$dir/app/ErrShop/V.pm", "package ErrShop::V; sub v { 333 } 1;\n");
    is($get->(), 'v333w1', 'and changed again');
    # (one that another module loads)
    spew("$dir/app/ErrShop/W.pm", "package ErrShop::W; use ErrShop::X; sub w { ErrShop::X::x() } 1;\n");
    spew("$dir/app/ErrShop/X.pm", "package ErrShop::X; sub x { \n");
    like($get->(), qr/ErrShop/, 'a new module with a mistake');
    spew("$dir/app/ErrShop/X.pm", "package ErrShop::X; sub x { 7 } 1;\n");
    is($get->(), 'v333w7', 'mended');
    spew("$dir/app/ErrShop/W.pm", "package ErrShop::W; sub w { 8 } 1;\n");
    unlink "$dir/app/ErrShop/X.pm" or die;
    is($get->(), 'v333w8', 'one that is taken away');

    spew("$dir/app/boot.pl", "die \"boot broken\\n\";\n");
    like($get->(), qr/boot broken/, "a boot file that fails, request $_") for 1, 2, 3;
    spew("$dir/app/boot.pl", "use ErrShop::W;\n1;\n");
    is($get->(), 'v333w8', 'mended');
    spew("$dir/lyn.json", '{"name": ');
    like($get->(), qr/isn&#39;t valid JSON/, "a broken lyn.json, request $_") for 1, 2;
    spew("$dir/lyn.json", '{"name": "Better"}');
    is($get->(), 'v333w8', 'mended');
    is($app->config->name, 'Better');
};

subtest '.env' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $load = sub ($text) { local %ENV = %ENV; Lyn::Env->reset_loaded; my $got = Lyn::Env->load(spew("$dir/.env", $text)); return ($got, Lyn::Env->is_production) };
    for my $line ('APP_ENV=production', 'APP_ENV="production"', 'APP_ENV="production"   # live', "APP_ENV='production' # live", 'APP_ENV="production"#live', "\x{feff}APP_ENV=production",
        "\x{feff}export APP_ENV=\"production\"\r\nX=1\r\n", 'APP_ENV = production # live', "APP_ENV=production\t# live", "APP_ENV=\"production\"\t# live", 'APP_ENV="production', "APP_ENV='prod") {
        my ($got, $production) = $load->($line);
        is($production, 1, $line =~ s/\x{feff}/(BOM)/r =~ s/\r?\n/ /gr) or diag explain $got;
    }
    is(($load->('APP_ENV="development" # not "production"'))[1], 0);
    my ($got) = $load->(<<'ENVX');
A='abc' # x
B="a # b" # "c"
C="say \"hi\"\n" # y
D="{"a":1}"
E='{"b": "x#y"}'
F=plain#1 # z
G=""
H=''   # none
I="C:\dir\"
J="it's"
ENVX
    is_deeply($got, { A => 'abc', B => 'a # b', C => "say \"hi\"\n", D => '{"a":1}', E => '{"b": "x#y"}', F => 'plain#1', G => '', H => '', I => 'C:\dir\\', J => "it's" }, 'quotes and comments');
    {   # A file saved as Latin-1: each line is read as what it is, and nothing of a value is lost
        my @said;
        local $SIG{__WARN__} = sub { push @said, @_ };
        my ($old, $production) = $load->("# caf\xe9\nMAIL_NAME=\"Ren\xe9\" # caf\xe9\nCITY=Orl\xc3\xa9ans\nAPP_ENV=production\nDB_PASSWORD=caf\xe9");
        is_deeply($old, { MAIL_NAME => "Ren\x{e9}", CITY => "Orl\x{e9}ans", APP_ENV => 'production', DB_PASSWORD => "caf\x{e9}" }, 'letters in Latin-1 and in UTF-8');
        is($production, 1);
        is_deeply(\@said, []);
    }
    is_deeply(Lyn::Env->load("$dir/none"), {}, 'no file: nothing');
    is_deeply(Lyn::Env->load("$dir/.env/x"), {}, 'nor below a file');
    is_deeply(Lyn::Env->load($dir), {}, 'a folder');
    is_deeply(Lyn::Env->load(undef), {});
    SKIP: {
        skip 'this user may read everything', 4 if $> == 0 || $^O eq 'MSWin32';
        mkdir "$dir/shut" and spew("$dir/shut/.env", 'APP_ENV=production');
        for my $case ([ "$dir/.env", "$dir/.env" ], [ "$dir/shut", "$dir/shut/.env" ]) {
            my ($closed, $file) = @$case;
            my $mode = (stat $closed)[2] & 07777;
            chmod 0, $closed;
            ok(!eval { Lyn::Env->load($file); 1 }, 'one that can\'t be read stops the app');
            like($@, qr/\ACould not read the env file \Q$file\E: Permission denied\n\z/);
            chmod $mode, $closed;
        }
    }
    Lyn::Env->reset_loaded;
};

subtest 'addresses in headers' => sub {
    my $dir = app_dir(%FILES);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    for my $case (
        [ '%2F%C4%8D', '/%C4%8D' ], [ '%2Fcaf%C3%A9', '/caf%C3%A9' ], [ '%2F%C4%AF%2Fother.example', '/%C4%AF/other.example' ], [ '%2F%C4%8D%C4%8Aset-cookie%3Aa%3Db', '/%C4%8D%C4%8Aset-cookie:a=b' ],
        [ '%2Fa%2520b%3Fq%3D%F0%9F%98%80', '/a%20b?q=%F0%9F%98%80' ],
    ) {
        my ($next, $sent) = @$case;
        for my $path ('/go', '/there', '/hand') {
            my $res = ask($app, GET => "$path?next=$next");
            is("$res->{status} $res->{headers}{location}", "302 $sent", "$path $next, through PSGI");
            ok(!utf8::is_utf8($res->{headers}{location}) || $res->{headers}{location} !~ /[^\x00-\x7f]/, 'as bytes');
        }
    }
    my $note = ask($app, GET => '/hand?next=/')->{headers}{'x-note'};
    is($note, "a\xc4\x8ab \xc3\xa9", 'other values go out as UTF-8');

    # The same over a connection
    my $server = Lyn::Http::DevServer->new(app => sub ($env) {
        return $app->to_psgi->($env) unless $env->{PATH_INFO} eq '/bare';
        return [ 302, [ Location => "/\x{12f}/other.example", 'X-Note' => "\x{10a}x\r\ny" ], [] ];
    }, port => 0, quiet => 1)->listen;
    my $port = $server->port;
    my $pid  = fork // die $!;
    if (!$pid) { $server->run(max_requests => 4); require POSIX; POSIX::_exit(0) }
    my $raw = sub ($path) {
        my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port) or die $!;
        print $sock "GET $path HTTP/1.1\r\nHost: localhost\r\n\r\n";
        local $/;
        return (split /\r\n\r\n/, <$sock>)[0];
    };
    my @lines = map { [ grep { /\A(?:location|set-cookie|x-note)/i } split /\r\n/, $raw->($_) ] } '/go?next=/%C4%AF/other.example', '/there?next=/%C4%8D%C4%8Aset-cookie:a=b', '/hand?next=/caf%C3%A9', '/bare';
    waitpid $pid, 0;
    is_deeply(\@lines, [ ['Location: /%C4%AF/other.example'], ['Location: /%C4%8D%C4%8Aset-cookie:a=b'], [ 'Location: /caf%C3%A9', "X-Note: a\xc4\x8ab \xc3\xa9" ], [ 'Location: /%C4%AF/other.example', "X-Note: \xc4\x8axy" ] ], 'one line each, on this site');
};

subtest 'masking' => sub {
    my $mask = sub ($text) { Lyn::Dev::Mask->secrets($text) };
    for my $case (
        [ '{"url":":s3cret@host"}', qq({"url":"$MASK\@host"}) ], [ 'dsn=":s3cret@host"', qq(dsn="$MASK\@host") ], [ "dsn=':s3cret\@host'", "dsn='$MASK\@host'" ], [ q({'id':7,'to':'ann@x.example'}) ],
        [ '{"id":7,"to":"ann@x.example"}' ], [ '{\"id\":7,\"to\":\"ann@x.example\"}' ], [ 'ann@x.example' ], [ 'app:S3cr/et@1@host', "$MASK\@host" ], [ 'redis://app:a@b@host/1', "redis://$MASK\@host/1" ], [ 'x:@host' ],
        [ 'GET /reset?token=abc&page=2 failed', "GET /reset?token=$MASK&page=2 failed" ], [ '/login?next=%2Freset%3Ftoken%3Dabc&b=2', "/login?next=$MASK&b=2" ],
    ) {
        my ($text, $shown) = @$case;
        is($mask->($text), $shown // $text, $text);
    }
    my $url = sub ($text) { Lyn::Dev::Mask->url($text) };
    is($url->('/a?page=1#token=x'), '/a?page=1#token=x', 'only a query');
    is($url->('/a?api_key=1&x=1&reset%5Ftoken=2'), "/a?api_key=$MASK&x=1&reset%5Ftoken=$MASK");
    is($url->('/a?token=&b'), '/a?token=&b', 'nothing to hide');
    is($url->("/login?next=$_&b=2"), "/login?next=$MASK&b=2", $_) for '/x?token=abc', '%2Fx%3Ftoken%3Dabc', '%252Fx%253Fa%253D1%2526token%253Dabc', '/x?a=1%26token=abc', '%25' x 1 . '25' x 6 . '41';
    is($url->("/login?next=$_&b=2"), "/login?next=$_&b=2", $_) for '/x?page=2', '%2Fx%3Fpage%3D2', '100%25', 'a%', '%2Ftoken%3Dabc', '/x?token=';
    {
        local $ENV{MAIL_PASSWORD} = qq(pa"ss/x\\1234);
        is($mask->(q(sent {"pw":"pa\"ss/x\\\\1234"} or {"pw":"pa\"ss\/x\\\\1234"} or pa"ss/x\1234)), qq(sent {"pw":"$MASK"} or {"pw":"$MASK"} or $MASK), 'a setting as JSON writes it');
    }
    my $began = time;
    $mask->($_) for ':' x 100_000 . '@', "a:'" x 60_000 . '@', '?a=' x 100_000, '?a=%25' x 60_000;
    cmp_ok(time - $began, '<', 10, 'long ones take no time');

    # The profiler: the address, a header, a field of a form
    my $dir = app_dir(%FILES);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    ask($app, POST => '/api/none?next=%252Fr%253Ftoken%253Dabc-1', headers => { Referer => 'http://localhost/login?next=/r?token=abc-2' }, type => 'application/x-www-form-urlencoded', body => 'back=%2Fr%3Ftoken%3Dabc-3&twice=%252Fr%253Ftoken%253Dabc-4&plain=%2Fr%3Fpage%3D2');
    my ($entry) = @{ $app->profiler->entries };
    my $kept = JSON::PP->new->canonical->encode($entry);
    unlike($kept, qr/abc-[1-4]/, 'none of the four is kept');
    is($entry->{params}{body}{plain}, '/r?page=2', 'another address is');
};

Lyn::Db->reset;
done_testing;
