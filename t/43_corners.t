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
use Time::HiRes ();
use LynTest::App qw(app_dir spew slurp ask studio admin json have_sqlite quietly);

use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Config;
use Lyn::Db;
use Lyn::Http::DevServer;
use Lyn::Ui::DemoProcess;
use Lyn::Ui::RemoteRegistry;
use Lyn::Ui::Scaffold;

# Corners of the development tools that no other test comes to
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'corners-test-secret-0123456789abcdef';
my ($T, $F) = (JSON::PP::true, JSON::PP::false);
my $PAGE = "sub Home() { return <h1>Hi</h1>; }\n";

subtest 'GitHub is asked by HTTP::Tiny, or by curl where Perl has no TLS' => sub {
    local $Lyn::Ui::RemoteRegistry::FETCHER;
    my $R = 'Lyn::Ui::RemoteRegistry';
    my ($commit, $source) = ('c' x 40, "sub A() { return <b>é</b>; }\n");
    utf8::encode(my $bytes = $source);
    my @answers;
    my %tiny;
    no warnings 'redefine';
    require HTTP::Tiny;
    my $ssl = 1;
    local *HTTP::Tiny::can_ssl = sub { $ssl };
    local *HTTP::Tiny::new = sub ($class, %o) { %tiny = %o; bless {}, $class };
    my @asked;
    local *HTTP::Tiny::get = sub ($self, $url) { push @asked, $url; return @answers > 1 ? shift @answers : $answers[0] };
    @answers = ({ status => 200, content => $bytes });
    is($R->preview('A.lynp', 'acme/ui', $commit)->{source}, $source, 'a file');
    is_deeply([ @tiny{qw(verify_SSL max_redirect)} ], [ 1, 0 ], 'with its certificate checked, and no redirect followed');
    is($tiny{default_headers}{'User-Agent'}, 'lyn-studio', 'saying what asks, and nothing about who');
    @answers = ({ status => 502, content => 'x' }, { status => 200, content => $bytes });
    @asked = ();
    is($R->preview('A.lynp', 'acme/ui', $commit)->{commit}, $commit, 'a hiccup') and is(scalar @asked, 2, 'is asked again');
    @answers = ({ status => 599, content => "Could not connect to 'raw.githubusercontent.com:443'\nmore" });
    @asked = ();
    ok(!eval { $R->preview('A.lynp', 'acme/ui', $commit); 1 }, 'no network');
    like($@, qr/\AFailed to fetch https:\S+: Could not connect to '[^\n]+\n\z/, 'in one line') and is(scalar @asked, 3, 'after three tries');
    @answers = ({ status => 404 });
    ok(!eval { $R->preview('A.lynp', 'acme/ui', $commit); 1 }, 'no such file') and like($@, qr/HTTP 404/, 'says so');

    # curl: a program of that name, first in the PATH
    $ssl = 0;
    my $bin = tempdir(CLEANUP => 1);
    my $curl = sub ($does) { spew("$bin/curl", "#!/bin/sh\nfor a in \"\$@\"; do echo \"\$a\" >> '$bin/args'; done\nwhile [ \$# -gt 0 ]; do [ \"\$1\" = -o ] && out=\"\$2\"; shift; done\n$does\n"); chmod 0755, "$bin/curl"; unlink "$bin/args" };
    local $ENV{PATH} = "$bin:/usr/bin:/bin";
    $curl->("printf 'sub A() { return <b>x</b>; }' > \"\$out\"; printf 200");
    is($R->preview('A.lynp', 'acme/ui', $commit)->{source}, 'sub A() { return <b>x</b>; }', 'a file by curl');
    my $args = slurp("$bin/args");
    like($args, qr/^--proto\n=https\n--max-redirs\n0\n/m, 'https only, no redirect');
    like($args, qr{\n--\nhttps://raw\.githubusercontent\.com/acme/ui/$commit/A\.lynp\n\z}, 'and the address is never an option');
    $curl->("printf 404");
    ok(!eval { $R->preview('A.lynp', 'acme/ui', $commit); 1 }, 'none there') and like($@, qr/HTTP 404/, 'says so');
    for my $broken ('exit 6', 'printf 000', 'printf 200; exit 23', 'printf junk') {
        $curl->($broken);
        ok(!eval { $R->preview('A.lynp', 'acme/ui', $commit); 1 }, "curl does: $broken") and like($@, qr/IO::Socket::SSL isn't installed .* and curl got no answer/, 'says what to install');
    }
    local $ENV{PATH} = tempdir(CLEANUP => 1);
    ok(!eval { local $SIG{__WARN__} = sub { }; $R->preview('A.lynp', 'acme/ui', $commit); 1 }, 'no curl either') and like($@, qr/curl got no answer/, 'says so');
};

subtest 'a CRUD page for a table that is there' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    Lyn::Db->reset;
    my $dir = app_dir('lyn.json' => '{"database": "database/app.sqlite"}', 'ui/pages/index.lynp' => $PAGE);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my $db  = Lyn::Db->connection;
    my %name = (categories => 'Category', boxes => 'Box', addresses => 'Address', news => 'News', person => 'Person', order_items => 'OrderItem', status => 'Status', quizzes => 'Quizz');
    $db->execute("CREATE TABLE $_ (id INTEGER PRIMARY KEY, title TEXT NOT NULL, price REAL, done BOOLEAN)") for sort keys %name;
    for my $table (sort keys %name) {
        my ($singular, $from, $fields, $guessed) = Lyn::Ui::Scaffold->introspect($table);
        is_deeply([ $singular, $from, $guessed, map { "$_->{name}:$_->{type}" } @$fields ], [ $name{$table}, $table, 0, 'title:string', 'price:float', 'done:bool' ], "$table: one is a $name{$table}");
    }
    $db->execute($_) for 'CREATE TABLE "odd name" (id INTEGER PRIMARY KEY, a TEXT)', 'CREATE TABLE noid (a TEXT)', 'CREATE TABLE keys_only (id INTEGER PRIMARY KEY)';
    for my $case ([ 'odd name', qr/may only have letters, digits and underscores/ ], [ 'noid', qr/has no id column/ ], [ '../x', qr/Invalid model name/ ], [ '', qr/required/ ], [ "a\0", qr/Invalid model name/ ], [ 'Ünï', qr/Invalid model name/ ]) {
        my ($status, $r) = studio($app, 'ui/crud', { model => $case->[0] });
        ok($status >= 400 && $status < 500, "no page for '$case->[0]'" =~ s/\0/\\0/r) or diag $status;
        like($r->{error}, $case->[1], 'says why');
    }
    my ($status, $r, $res) = studio($app, 'ui/crud', { model => 'categories' });
    is($status, 200, 'the page') or diag $res->{body};
    is(ask($app, 'GET', '/categories')->{status}, 200, 'and it works') or diag explain $r;
    Lyn::Db->reset;
};

subtest 'every key with a right value' => sub {
    my $c = Lyn::Config->load(app_dir('lyn.json' => '{"rpc_path": "/call", "trusted_origins": ["https://a.test"], "hsts": "max-age=5", "allowed_hosts": ["a.test"], "navigation": "ssr"}'));
    is_deeply([ $c->rpc_path, $c->trusted_origins, $c->hsts, $c->navigation ], [ '/call', ['https://a.test'], 'max-age=5', 'mpa' ], 'is used');
    is_deeply($c->problems, [], 'without a word');
    is($c->root, $c->{root}, 'root');
};

subtest 'more connections than the server takes, and a port that is taken' => sub {
    my $taken = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die $!;
    my $port  = $taken->sockport;
    ok(!eval { Lyn::Http::DevServer->new(app => sub { }, port => $port, quiet => 1)->listen; 1 }, 'a port that is taken');
    like($@, qr/\APort $port is already in use on 127\.0\.0\.1.*--port ${\($port + 1)}\n\z/, 'is named, with the next one');
    ok(!eval { Lyn::Http::DevServer->new(app => sub { }, host => '192.0.2.1', port => 0, quiet => 1)->listen; 1 }, 'an address this computer does not have');
    like($@, qr/\ACannot bind 192\.0\.2\.1:0: /, 'is named');

    # The server in this process, the clients in another
    my $srv = Lyn::Http::DevServer->new(app => sub ($env) { return [ 200, [ 'Content-Type' => 'text/plain', 'X-Odd' => $env->{'lyn.other_headers'} ? 'yes' : 'no' ], [ 'x' x ($env->{PATH_INFO} eq '/large' ? 3_000_000 : 2) ] ] },
        port => 0, max_connections => 2, timeout => 5, tools => ['studio'])->listen;
    my $at = $srv->port;
    my $pid = fork // die $!;
    if (!$pid) {
        my $to  = sub { IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $at) // die $! };
        my $all = sub ($s) { local $/; return scalar(<$s>) // '' };
        my $ok = 1;
        my $first = $to->();
        syswrite $first, "GET / HTTP/1.1\r\n";    # (never finished: it makes room when others come)
        select undef, undef, undef, 0.2;
        my @more = map { my $s = $to->(); syswrite $s, "GET / HT"; $s } 1 .. 2;
        select undef, undef, undef, 0.2;
        $ok &&= $all->($first) eq '';
        for my $s (@more) { syswrite $s, "TP/1.1\r\nHost: localhost\r\nX_Odd: 1\r\n\r\n"; $ok &&= $all->($s) =~ m{\AHTTP/1\.1 200 .*x-odd: yes.*xx\z}is }
        my $large = $to->();
        syswrite $large, "GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n";
        $ok &&= length $all->($large) > 3_000_000;
        my $gone = $to->();
        syswrite $gone, "GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n";
        sysread $gone, my $some, 10;
        close $gone;    # (hangs up in the middle of the answer)
        require POSIX;
        POSIX::_exit($ok ? 0 : 1);
    }
    my ($handled, $out) = quietly(sub { local $SIG{ALRM} = sub { die "the server hangs\n" }; alarm 20; my $n = $srv->run(max_requests => 5); alarm 0; $n });
    waitpid $pid, 0;
    is($? >> 8, 0, 'the one waiting longest makes room; the others are answered');
    is($handled, 5, 'each is counted');
    like($out, qr{\ALyn Perl dev server listening on http://127\.0\.0\.1:$at\nLyn Studio available at        http://127\.0\.0\.1:$at/_lyn/studio\n\z}, 'what it says at the start');
};

subtest 'the Admin Console: thousands of made-up names, a function that is not there, defaults' => sub {
    Lyn::AdminPanel->reset_rate_limits;
    ok((Lyn::AdminPanel::_account_attempt('ada'))[0], 'an account') for 1 .. 5;
    Lyn::AdminPanel::_account_attempt("made-up-$_") for 1 .. 10_005;
    ok((Lyn::AdminPanel::_account_attempt('eve'))[0], 'a new name is still counted after ten thousand');
    ok((Lyn::AdminPanel::_account_attempt('ada'))[0], 'and so is the account') for 1 .. 25;
    ok(!(Lyn::AdminPanel::_account_attempt('ada'))[0], 'whose attempts were not forgotten');
    Lyn::AdminPanel->reset_rate_limits;
    my $params = Lyn::AdminPanel::_inspect_coderef_params(sub ($a, $b = 'q}', $c = -1.5, $d = lc($a) . 'x', @rest) { return $a });
    is_deeply([ map { $_->{name} } @$params ], [qw(a b c d)], 'the parameters of a function');
    is($params->[1]{default}, "'q}'", 'a default') and like($params->[3]{default}, qr/\Alc\(?\$a\)? \. 'x'\z/, 'one that is reckoned');
    is_deeply(Lyn::AdminPanel::_inspect_coderef_params($_), [], 'none') for undef, 'x', sub { 1 };
};

subtest 'as many open files as there may be' => sub {
    my $held = eval { Lyn::Ui::DemoProcess::hold_descriptors() };
    if ($held) {
        ok(!open(my $fh, '<', '/dev/null'), 'nothing more opens while a demo runs');
        undef $held;
    } else {
        like($@, qr/can't be limited on this system/, 'a process that may open thousands is told so');
    }
    ok(open(my $fh, '<', '/dev/null'), 'and they are given back');
};

subtest 'named middleware around an endpoint and a console item, and no errors for strangers' => sub {
    Lyn::AdminPanel->reset_rate_limits;
    my $dir = app_dir('ui/pages/index.lynp' => $PAGE, 'ui/api/a.lynp' => <<'LYNP');
middleware('stamp');
route('/api/stamped');
sub stamped() { return { ok => 1 }; }

admin(group => 'Things', type => 'action', title => 'Stamped');
middleware('stamp', 'refuse');
sub stamped_action() { return { ok => 1 }; }

admin(group => 'Things', type => 'action', title => 'Unknown');
middleware('nobody');
sub unknown_action() { return 'ran'; }

admin(group => 'Things', type => 'action', ability => 'things.edit');
route('/api/edit', methods => ['POST']);
sub edit_thing() { return 'edited'; }
LYNP
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my @seen;
    $app->middleware(stamp => sub ($req, $next) { push @seen, $req->path; return $next->($req) }, refuse => sub ($req, $next) { die Lyn::HttpError->new('Not on Mondays', status => 409) if @seen > 2; return $next->($req) });
    is(json(ask($app, 'GET', '/api/stamped'))->{ok}, 1, 'an endpoint') and is_deeply(\@seen, ['/api/stamped'], 'inside its middleware');
    my ($status, $r) = admin($app, 'invoke', { id => 'admin_rpc:stamped_action' });
    is($status, 200, 'an item of the console') or diag explain $r;
    is(scalar @seen, 2, 'too');
    ($status, $r) = admin($app, 'invoke', { id => 'admin_rpc:stamped_action' });
    is_deeply([ $status, $r->{error} ], [ 409, 'Not on Mondays' ], 'which can refuse it');
    ($status, $r) = admin($app, 'invoke', { id => 'admin_rpc:unknown_action' });
    is($status, 500, 'one that nobody defined') and isnt($r->{result}, 'ran', 'does not let it run');
    # In development the console's item can be called at its own address from this computer, as in the console
    is(ask($app, 'POST', '/api/edit')->{status}, 200, 'the developer');
    is(ask($app, 'POST', '/api/edit', peer => '192.168.1.9')->{status} >= 401 ? 1 : 0, 1, 'nobody else');
    ok(Lyn::Http::Request->from_psgi({ REQUEST_METHOD => 'GET', PATH_INFO => '/', HTTP_X_FORWARDED_FOR => '1.2.3.4', 'psgi.input' => undef })->is_proxied, 'a request that a proxy passes on');

    # Outside development: what broke stays in the log
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    Lyn::Db->reset;
    spew("$dir/broken.sqlite", 'this is no database, but it is long enough to look like a file of one' x 20);
    my $live = Lyn::Http::App->from_dir($dir, dev => 0);
    $live->admin(guard => sub ($req) { return 1 });
    Lyn::Db->connect("$dir/broken.sqlite");
    my (undef, undef, $warned) = quietly(sub { ($status, $r) = admin($live, 'rbac/roles', { action => 'create', name => 'x', slug => 'x' }) });
    is($status, 500, 'a database that is none') or diag explain $r;
    is($r->{error}, 'Internal Server Error', 'is not described to the browser');
    like($warned, qr/\[lyn\] admin console: .*(?:not a database|malformed)/, 'but in the log');
    Lyn::Db->reset;
};

subtest 'a redirect stays on this site' => sub {
    # What browsers make of an address decides: they drop tabs and newlines in it, and read a backslash as a slash. A
    # header can't hold a NUL or a newline. So no address with one goes, nor one with a space in front.
    for my $url ("/\t/evil.example", "/\n/evil.example", "/\r\n/evil.example", "/\0/evil.example", "/\0\t/evil.example", '//evil.example', '/\\evil.example', '\\\\evil.example', "/\t\\evil.example", '\\/evil.example', " //evil.example", "\x01//evil.example",
        "\0/\0/evil.example", 'https://evil.example', "ht\ttps://evil.example", "https:evil.example", 'http:/evil.example', ' /inside', "\x7f/inside", "\x01/inside", "/in\tside", "/in\nside", "\xa0//evil.example", "java\nscript:alert(1)", undef) {
        my $shown = defined $url ? $url =~ s/([^\x21-\x7e])/sprintf '\\x%02x', ord $1/ger : 'undef';
        ok(!eval { Lyn::Http::Response->redirect($url); 1 }, "refused: $shown") and like($@, qr/refusing external URL|has a control character/, 'and it says why');
        ok(!eval { Lyn::Runtime::Page->redirect($url); 1 }, "by a page too: $shown");
        ok(!Lyn::Http::Response->is_local_url($url), "nor is it called local: $shown");
    }
    is(Lyn::Http::Response->redirect($_)->header('Location'), $_, "fine: $_") for '/', '/a//b', '/a?next=//b', 'next', '?q=1', '#top', '/a:b', './x';
    for my $url ("https://a.example/\n", "\thttps://a.example/", "/a\0") {
        ok(!eval { Lyn::Http::Response->redirect($url, allow_external => 1); 1 }, 'a control character: not elsewhere either');
        ok(!eval { Lyn::Runtime::Page->redirect($url, 302, allow_external => 1); 1 }, 'nor from a page');
    }
    is(Lyn::Http::Response->redirect('https://a.example/', allow_external => 1)->header('Location'), 'https://a.example/', 'elsewhere when the app says so');

    # From the address of a request to the answer, as a server sends it
    my $app = Lyn::Http::App->from_dir(app_dir('ui/pages/index.lynp' => "sub Home() { Page->redirect(Page->query('next')); return <p>Hi</p>; }\n",
        'ui/api/go.lynp' => "route('/go');\nsub go(\$req) { return Lyn::Http::Response->redirect(\$req->query('next')); }\n"), dev => 1);
    for my $path ('/', '/go') {
        for my $next ('/%09/evil.example', '/%0a/evil.example', '/%00/evil.example', '/%5Cevil.example', '%2F%2Fevil.example', '%20//evil.example', '%01//evil.example', 'http:/evil.example') {
            my $res = ask($app, 'GET', "$path?next=$next");
            is($res->{headers}{location}, undef, "$path?next=$next goes nowhere") and is($res->{status}, 500, 'it is an error');
        }
        is(ask($app, 'GET', "$path?next=/home%3Fa=1")->{headers}{location}, '/home?a=1', "$path: a page of this site");
    }
};

subtest "the graph: what a component writes for the server's context" => sub {
    my $dir = app_dir('ui/pages/index.lynp' => <<'LYNP', 'ui/components/Total.lynp' => "sub Total() { my \$t = context('total'); return <b>{\$t}</b>; }\n");
sub Home() { Lyn::Context->set('total', 5); return <><h1>Hi</h1><Total /></>; }
LYNP
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my $g = studio($app, 'graph');
    my ($home) = grep { $_->{name} eq 'Home' } @{ $g->{components} };
    ok((grep { $_->{id} eq 'server:total' && $_->{access} eq 'write' } @{ $home->{contexts} }), 'is one of its contexts') or diag explain $home;
    is_deeply([ map { $_->{component} } @{ $home->{renders} } ], ['Total'], 'and what stands in a fragment is found');
};

subtest 'models: relations, hidden columns' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    Lyn::Db->reset;
    my $dir = app_dir('m/2026_01_01_000001_all.pl' => <<'PERLX', 'm/2026_01_01_000002_more.pl' => <<'PERLY');
use strict; use warnings; use feature 'signatures'; no warnings 'experimental::signatures';
return {
    up => sub ($schema, $db) {
        $schema->create('writers', sub ($t) { $t->id; $t->string('name'); $t->string('secret')->default(q{it's}); });
        $schema->create('blog_posts', sub ($t) {
            $t->id; $t->foreign_id('writer_id')->constrained->cascade_on_delete; $t->foreign_id('editor_id')->nullable->references('writers')->null_on_delete;
            $t->string('title')->unique; $t->integer('n')->default(0)->index; $t->big_integer('views')->default(0); $t->float('score')->nullable; $t->decimal('price')->nullable;
            $t->boolean('live')->default(1); $t->date('day')->nullable; $t->timestamp('seen')->nullable; $t->json('meta')->nullable; $t->soft_deletes; $t->index('day', 'n');
        });
        die "tables\n" unless $schema->has_table('writers') && $schema->has_column('blog_posts', 'views') && $schema->db == $db;
    },
    down => sub ($schema, $db) { $schema->drop('blog_posts'); $schema->drop_if_exists('writers'); },
};
PERLX
use strict; use warnings; use feature 'signatures'; no warnings 'experimental::signatures';
return { up => sub ($schema, $db) { $schema->rename('writers', 'people'); $schema->rename('people', 'writers'); }, down => sub { } };
PERLY
    my $db = Lyn::Db->connect("$dir/a.sqlite");
    my $m  = Lyn::Db::Migrator->new;
    is_deeply($m->migrate("$dir/m"), [ '2026_01_01_000001_all', '2026_01_01_000002_more' ], 'migrated');
    { package Writer; our @ISA = 'Lyn::Db::Model'; sub table_name { 'writers' } sub fillable { 'name' } sub hidden { 'secret' } sub relations { { posts => [ has_many => 'BlogPost' ], latest => [ has_one => 'BlogPost' ], odd => ['many'] } } }
    { package BlogPost; our @ISA = 'Lyn::Db::Model'; sub table_name { 'blog_posts' } sub fillable { qw(title writer_id) } sub relations { { writer => [ belongs_to => 'Writer' ], editor => [ belongs_to => 'Writer' ] } } }
    $db->table('writers')->insert({ name => $_ }) for 'Ада', 'Bo';
    $db->table('blog_posts')->insert({ title => "p$_", writer_id => $_ % 2 + 1 }) for 1 .. 3;
    my $posts = BlogPost->with('writer', 'editor')->order_by('id')->get;
    is_deeply([ map { $_->{writer}{name} } @$posts ], [ 'Bo', 'Ада', 'Bo' ], 'belongs to');
    ok(!exists $posts->[0]{writer}{secret}, 'without what the model hides') and is($posts->[0]{editor}, undef, 'none');
    my $writers = Writer->with('posts', 'latest')->order_by('id')->get;
    is_deeply([ map { scalar @{ $_->{posts} } } @$writers ], [ 1, 2 ], 'has many') and is($writers->[0]{latest}{title}, 'p2', 'has one');
    is(scalar @{ Writer->related($writers->[1], 'posts')->get }, 2, 'of one row');
    is_deeply(Writer->visible({ name => 'x', secret => 'y' }), { name => 'x' }, 'visible') and is(Writer->visible('x'), undef, 'of nothing');
    ok(!eval { Writer->with($_)->get; 1 }, "no relation: $_") for 'odd', 'none';
    is(BlogPost->_snake, 'blog_post', 'names') and is(Lyn::Db::Model->_plural($_->[0]), $_->[1], "$_->[0]: $_->[1]") for [ 'city', 'cities' ], [ 'box', 'boxes' ], [ 'day', 'days' ];
    is(scalar @{ $m->rollback("$dir/m") }, 2, 'and back');
    Lyn::Db->reset;
};

done_testing;
