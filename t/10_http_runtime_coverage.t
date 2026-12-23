use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use IO::Socket::INET;
use JSON::PP qw(encode_json decode_json);

use Lyn::Http::App;
use Lyn::Http::DevServer;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Http::UploadedFile;
use Lyn::Integration::Mojolicious;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::ContextStore;
use Lyn::Runtime::Helpers;
use Lyn::Runtime::LiveHub;
use Lyn::Runtime::Page;
use Lyn::Runtime::ServerRegistry;
use Lyn::Runtime::ZIndex;
use Lyn::Testing::AppTester;
use Lyn::Permissions;

# ---------------------------------------------------------------------------
# 1. Lyn::Runtime::ZIndex + Helpers wrappers
# ---------------------------------------------------------------------------
subtest 'ZIndex and Helpers wrappers' => sub {
    is(Lyn::Runtime::ZIndex->layer(), 0, 'default base layer');
    is(Lyn::Runtime::ZIndex->layer('modal', 5), 1305, 'modal layer with offset');
    is(Lyn::Runtime::ZIndex->layer('unknown', 3), 3, 'unknown layer defaults to 0');

    my $z1 = Lyn::Runtime::ZIndex->next_for('modal');
    my $z2 = Lyn::Runtime::ZIndex->next_for('modal');
    is($z2, $z1 + 1, 'next_for increments');
    is(Lyn::Runtime::ZIndex->release('modal', $z1), undef, 'release non-top does not decrement');
    is(Lyn::Runtime::ZIndex->release('modal', $z2), undef, 'release top decrements');
    is(Lyn::Runtime::ZIndex->next_for('modal'), $z2, 'after release next_for reuses top');
    Lyn::Runtime::ZIndex->release('modal', $z2);
    Lyn::Runtime::ZIndex->release('modal', $z1);

    is(Lyn::Runtime::Helpers::z_index('toast', 2), 1502, 'z_index helper');
    my $tz = Lyn::Runtime::Helpers::z_index_next('toast');
    ok($tz >= 1501, 'z_index_next helper');
    is(Lyn::Runtime::Helpers::z_index_release('toast', $tz), undef, 'z_index_release helper');

    is(Lyn::Runtime::Helpers::Env(),         'Lyn::Env',         'Env facade');
    is(Lyn::Runtime::Helpers::Cache(),       'Lyn::Cache',       'Cache facade');
    is(Lyn::Runtime::Helpers::Queue(),       'Lyn::Queue',       'Queue facade');
    is(Lyn::Runtime::Helpers::Schedule(),    'Lyn::Schedule',    'Schedule facade');
    is(Lyn::Runtime::Helpers::Storage(),     'Lyn::Storage',     'Storage facade');
    is(Lyn::Runtime::Helpers::Mail(),        'Lyn::Mail',        'Mail facade');
    is(Lyn::Runtime::Helpers::Events(),      'Lyn::Events',      'Events facade');
    is(Lyn::Runtime::Helpers::Service(),     'Lyn::Service',     'Service facade');
    is(Lyn::Runtime::Helpers::Permissions(), 'Lyn::Permissions', 'Permissions facade');
    is(Lyn::Runtime::Helpers::Admin(),       'Lyn::Admin',       'Admin facade');

    local $ENV{LYN_HELPER_TEST_KEY} = 'hello';
    is(Lyn::Runtime::Helpers::env('LYN_HELPER_TEST_KEY', 'def'), 'hello', 'env helper');
    is(Lyn::Runtime::Helpers::navigate('/next'), '/next', 'navigate helper');

    my $jid = Lyn::Runtime::Helpers::dispatch_job('cov_job', { a => 1 });
    ok($jid, 'dispatch_job helper');
    my $prog = Lyn::Runtime::Helpers::job_progress($jid);
    ok(ref($prog) eq 'HASH', 'job_progress helper');

    my $got_ev;
    Lyn::Events->on('cov.ev', sub { $got_ev = $_[0] });
    Lyn::Runtime::Helpers::emit_event('cov.ev', { ok => 1 });
    is($got_ev->{ok}, 1, 'emit_event helper');

    is(Lyn::Runtime::Helpers::sum([1, 2, 3, undef]), 6, 'sum arrayref');
    is(Lyn::Runtime::Helpers::sum(4, 5, 6), 15, 'sum list');

    # Annotations guard nothing when they run: they die
    ok(!eval { Lyn::Runtime::Helpers::route('/x'); 1 }, 'route dies where it guards nothing');
    ok(!eval { Lyn::Runtime::Helpers::auth('admin'); 1 }, 'auth dies where it guards nothing');
    ok(!eval { Lyn::Runtime::Helpers::rate_limit(10, 60); 1 }, 'rate_limit dies where it guards nothing');
    ok(!eval { Lyn::Runtime::Helpers::admin(label => 'X'); 1 }, 'admin dies where it guards nothing');
    ok(!eval { Lyn::Runtime::Helpers::permission('x.y'); 1 }, 'permission dies where it guards nothing');

    # validate() rules
    eval {
        Lyn::Runtime::Helpers::validate(
            {
                a => 'toolong',
                b => 'not-an-email',
                c => '3.14',
                d => 'nope',
                e => 'maybe',
                f => 'purple',
            },
            {
                a => 'max:3',
                b => 'email',
                c => 'int',
                d => 'numeric',
                e => 'bool',
                f => 'in:red,blue',
            }
        );
    };
    my $verr = $@;
    isa_ok($verr, 'Lyn::ValidationError');
    like($verr->errors->{a}, qr/at most 3/, 'max rule error');
    like($verr->errors->{b}, qr/valid email/, 'email rule error');
    like($verr->errors->{c}, qr/integer/, 'int rule error');
    like($verr->errors->{d}, qr/number/, 'numeric rule error');
    like($verr->errors->{e}, qr/true or false/, 'bool rule error');
    like($verr->errors->{f}, qr/one of: red,blue/, 'in rule error');

    # _lyn_esc, _lyn_render_child and _lyn_render_attr edge cases
    is(Lyn::Runtime::Helpers::_lyn_esc(JSON::PP::true), '', '_lyn_esc boolean returns empty');
    is(Lyn::Runtime::Helpers::_lyn_esc(['a', '<b>']), 'a&lt;b&gt;', '_lyn_esc array renders children');
    is(Lyn::Runtime::Helpers::_lyn_render_child(JSON::PP::true), '', 'boolean child renders empty');
    is(Lyn::Runtime::Helpers::_lyn_render_child(['a', ['b', JSON::PP::false]]), 'ab', 'nested array child');
    is(Lyn::Runtime::Helpers::_lyn_render_attr('data-active', JSON::PP::true), ' data-active="true"', 'bool attr true');
    is(Lyn::Runtime::Helpers::_lyn_render_attr('data-active', JSON::PP::false), '', 'bool attr false');
    is(
        Lyn::Runtime::Helpers::_lyn_render_attr('style', { backgroundColor => 'red', color => undef, fontSize => '12px' }),
        ' style="background-color: red; font-size: 12px"',
        'style hash camelCase to kebab-case'
    );
    is(Lyn::Runtime::Helpers::_lyn_render_attr('style', { color => undef }), '', 'empty style hash');
};

# ---------------------------------------------------------------------------
# 2. Lyn::Runtime::Page, ContextStore, ComponentContext, LiveHub, BrowserRuntime
# ---------------------------------------------------------------------------
subtest 'Page, ContextStore, ComponentContext, LiveHub, BrowserRuntime' => sub {
    Lyn::Runtime::Page->reset(path => '/init', params => { id => '42' }, query => { q => 'perl' });
    is_deeply(Lyn::Runtime::Page->head('<meta name="x" content="1">'), ['<meta name="x" content="1">'], 'Page->head pushes');
    is(Lyn::Runtime::Page->status(201), 201, 'Page->status setter');
    is(Lyn::Runtime::Page->header('X-Test', 'ok'), 'ok', 'Page->header setter');
    is(Lyn::Runtime::Page->headers->{'X-Test'}, 'ok', 'Page->headers');
    is(Lyn::Runtime::Page->redirect('/elsewhere', 301), '/elsewhere', 'Page->redirect');
    is(Lyn::Runtime::Page->redirect_url, '/elsewhere', 'Page->redirect_url');
    is(Lyn::Runtime::Page->redirect_status, 301, 'Page->redirect_status');
    # A header is written without NUL and line breaks, so "/\0/host" must not become "//host"
    for my $url ("/\0/other.example", "/\t/other.example", "/\r\n/other.example", "/\x01/other.example", "\0//other.example",
        ' //other.example', "ht\0tps://other.example", "/\0\\other.example") {
        (my $shown = $url) =~ s/([\x00-\x1f])/sprintf '\x%02x', ord $1/ge;
        ok(!eval { Lyn::Runtime::Page->redirect($url); 1 }, "Page->redirect refuses $shown");
        ok(!eval { Lyn::Http::Response->redirect($url); 1 }, "Response->redirect refuses $shown");
    }
    is(Lyn::Runtime::Page->redirect_url, '/elsewhere', 'a refused address changes nothing');
    is(Lyn::Http::Response->redirect('/caf%C3%A9?q=a')->header('Location'), '/caf%C3%A9?q=a', 'an ordinary path stays');
    is(Lyn::Runtime::Page->path('/changed'), '/changed', 'Page->path setter');
    is(Lyn::Runtime::Page->param('id'), '42', 'Page->param from route params');
    is(Lyn::Runtime::Page->param('q'), 'perl', 'Page->param from query');
    Lyn::Runtime::Page->reset();

    my $cs = Lyn::Runtime::ContextStore->new;
    $cs->set(k => 'v');
    is_deeply($cs->all, { k => 'v' }, 'ContextStore->all');

    my $ctx = Lyn::Runtime::ComponentContext->new;
    $ctx->register_island(id => 'i1', comp => 'C', state => { a => 1 }, props => {}, live => { raw => 'chan_str' });
    is(scalar(@{ $ctx->islands }), 1, 'ComponentContext->islands');
    my $scripts = $ctx->render_state_scripts;
    like($scripts, qr/"raw":"chan_str"/, 'render_state_scripts handles non-hash live spec');

    my $hub = Lyn::Runtime::LiveHub->new(max_events => 3);
    is($hub->allow_all(1), $hub, 'LiveHub->allow_all');
    $hub->notify('c', { n => $_ }) for 1 .. 6;
    is(scalar(@{ $hub->{events} }), 3, 'LiveHub trims ring buffer to max_events');

    my $pl_js = Lyn::Runtime::BrowserRuntime->emit_perl_helpers(['z_index_next', 'grep', 'isAllowed']);
    like($pl_js, qr/z_index_next/, 'emit_perl_helpers includes requested fn');
    like($pl_js, qr/z_index:/, 'emit_perl_helpers pulls transitive fn dep');
};

# ---------------------------------------------------------------------------
# 3. Lyn::Runtime::ServerRegistry
# ---------------------------------------------------------------------------
{
    package CovTestUserObj;
    sub new { bless { abilities => $_[1] }, $_[0] }
    sub has_ability { my ($s, $ab) = @_; return $s->{abilities}{$ab} ? 1 : 0 }
}

subtest 'ServerRegistry abilities, auth_check, rate sweep' => sub {
    my $reg = Lyn::Runtime::ServerRegistry->new;
    $reg->register('demo_fn', sub { 'ok' });
    ok($reg->has('demo_fn'), 'has returns true for registered fn');
    ok(!$reg->has('missing'), 'has returns false for unregistered fn');
    is(ref($reg->get('demo_fn')), 'HASH', 'get returns metadata');

    ok(!Lyn::Runtime::ServerRegistry::_user_has_ability(undef, 'admin'), 'undef user lacks ability');
    ok(Lyn::Runtime::ServerRegistry::_user_has_ability(CovTestUserObj->new({ editor => 1 }), 'editor'), 'blessed user has_ability true');
    ok(!Lyn::Runtime::ServerRegistry::_user_has_ability(CovTestUserObj->new({}), 'editor'), 'blessed user has_ability false');
    ok(!Lyn::Runtime::ServerRegistry::_user_has_ability(['not_hash'], 'editor'), 'non-hash ref lacks ability');
    ok(Lyn::Runtime::ServerRegistry::_user_has_ability({ role => 'admin' }, 'admin'), 'hash role match');
    ok(Lyn::Runtime::ServerRegistry::_user_has_ability({ roles => ['mod'] }, 'mod'), 'hash roles match');
    ok(Lyn::Runtime::ServerRegistry::_user_has_ability({ abilities => ['ship'] }, 'ship'), 'hash abilities match');
    ok(Lyn::Runtime::ServerRegistry::_user_has_ability({ permissions => ['billing.edit'] }, 'billing.edit'), 'hash permissions match');
    ok(!Lyn::Runtime::ServerRegistry::_user_has_ability({ role => 'guest', roles => ['x'] }, 'admin'), 'hash mismatch');

    $reg->set_auth_check(sub { my ($u, $ab, $req) = @_; return ($u && $u->{ok} && ($ab // '') eq 'go') ? 1 : 0 });
    ok($reg->authorize({ ability => 'go' }, { ok => 1 }, undef), 'custom auth_check allows');
    eval { $reg->authorize({ ability => 'go' }, { ok => 0 }, undef) };
    is($@->status, 403, 'custom auth_check denies authed user with 403');
    eval { $reg->authorize({ ability => 'go' }, undef, undef) };
    is($@->status, 401, 'custom auth_check denies anon user with 401');

    # Trigger _sweep via throttle
    $reg->{last_sweep} = time - 120;
    $reg->{rate_counts}{'stale:1.2.3.4'} = [ time - 100_000 ];
    $reg->{rate_counts}{'empty:1.2.3.4'} = [];
    $reg->{rate_counts}{'fresh:1.2.3.4'} = [ time ];
    $reg->throttle('sweep_fn', { max => 10, per => 60 }, '127.0.0.1');
    ok(!exists $reg->{rate_counts}{'stale:1.2.3.4'}, 'stale rate bucket swept');
    ok(!exists $reg->{rate_counts}{'empty:1.2.3.4'}, 'empty rate bucket swept');
    ok(exists $reg->{rate_counts}{'fresh:1.2.3.4'}, 'fresh rate bucket kept');
};

# ---------------------------------------------------------------------------
# 4. Request, Response, UploadedFile
# ---------------------------------------------------------------------------
subtest 'Request, Response, UploadedFile coverage' => sub {
    my $tmp = tempdir(CLEANUP => 1);
    my $uf = Lyn::Http::UploadedFile->new(
        field           => 'avatar',
        filename        => '../../evil.png',
        content_type    => 'image/png',
        bytes           => 'PNGDATA',
    );
    is($uf->field, 'avatar', 'UploadedFile->field');
    is($uf->client_filename, '../../evil.png', 'UploadedFile->client_filename');
    is($uf->filename, 'evil.png', 'UploadedFile->filename sanitized');
    my $dest = File::Spec->catfile($tmp, 'sub', 'out.png');
    is($uf->save_to($dest), $dest, 'UploadedFile->save_to');
    ok(-f $dest, 'saved file exists');
    my $j = $uf->TO_JSON;
    is($j->{size}, 7, 'UploadedFile->TO_JSON size');

    my $resp = Lyn::Http::Response->text('hello', status => 202, headers => { 'X-Custom' => '1' });
    is($resp->status, 202, 'Response->text status');
    is($resp->body, 'hello', 'Response->text body');

    # Request from_psgi with no CONTENT_LENGTH (stream read + max_body overflow)
    my $raw = 'hello=world';
    open my $fh1, '<:raw', \$raw;
    my $req1 = Lyn::Http::Request->from_psgi({
        REQUEST_METHOD => 'POST',
        PATH_INFO      => '/p',
        CONTENT_TYPE   => 'application/x-www-form-urlencoded',
        'psgi.input'   => $fh1,
    });
    is($req1->raw_body, 'hello=world', 'from_psgi reads body when CONTENT_LENGTH omitted');
    ok(ref($req1->headers) eq 'HASH', 'Request->headers');

    my $big = 'x' x 100;
    open my $fh2, '<:raw', \$big;
    my $req2 = Lyn::Http::Request->from_psgi({
        REQUEST_METHOD => 'POST',
        PATH_INFO      => '/p',
        'psgi.input'   => $fh2,
    }, max_body => 10);
    ok($req2->body_too_large, 'from_psgi flags body_too_large without CONTENT_LENGTH');

    # Request->param lookup order: route_params -> query -> json -> files -> form -> undef
    my $req_json = Lyn::Http::Request->new(
        method       => 'POST',
        path         => '/items/9',
        query_string => 'q=1',
        headers      => { 'content-type' => 'application/json' },
        body         => encode_json({ j => 'jval' }),
        route_params => { r => 'rval' },
    );
    is($req_json->param('r'), 'rval', 'param from route_params');
    is($req_json->param('q'), '1', 'param from query');
    is($req_json->param('j'), 'jval', 'param from json');
    is($req_json->param('missing'), undef, 'param missing returns undef');

    my $boundary = 'BOUND123';
    my $mp_body = "--$boundary\r\nContent-Disposition: form-data; name=\"f\"\r\n\r\nfval\r\n"
                . "--$boundary\r\nContent-Disposition: form-data; name=\"doc\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nhi\r\n"
                . "--$boundary--\r\n";
    my $req_mp = Lyn::Http::Request->new(
        method  => 'POST',
        path    => '/up',
        headers => { 'content-type' => "multipart/form-data; boundary=$boundary" },
        body    => $mp_body,
    );
    isa_ok($req_mp->param('doc'), 'Lyn::Http::UploadedFile', 'param from files');
    is($req_mp->param('f'), 'fval', 'param from form');
};

# ---------------------------------------------------------------------------
# 5. Lyn::Http::App & Lyn::Testing::AppTester & Lyn::Integration::Mojolicious
# ---------------------------------------------------------------------------
subtest 'Http::App, AppTester, Mojolicious coverage' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";
    mkdir "$dir/ui/components";

    open my $fh1, '>', "$dir/ui/pages/redir.lynp" or die $!;
    print $fh1 <<'LYNP';
sub RedirPage () {
    Page->redirect('/target', 301);
    return <div>redirecting</div>;
}
LYNP
    close $fh1;

    open my $fh2, '>', "$dir/ui/pages/secret.lynp" or die $!;
    print $fh2 <<'LYNP';
permission('secret.view');
sub SecretPage () {
    return <div>secret</div>;
}
LYNP
    close $fh2;

    open my $fh3, '>', "$dir/ui/pages/boom.lynp" or die $!;
    print $fh3 <<'LYNP';
sub BoomPage () {
    die "kaboom <script>";
}
LYNP
    close $fh3;

    open my $fh4, '>', "$dir/ui/pages/api.lynp" or die $!;
    print $fh4 <<'LYNP';
route('/api/items/:id', methods => ['POST']);
admin(fields => { flag => { type => 'checkbox' } });
sub update_item ($req, $id, $flag, $extra, $doc, $note, $opt = 'def', $req_undef = undef) {
    return {
        id    => $id,
        flag  => $flag,
        extra => $extra,
        doc   => defined($doc) ? $doc->filename : undef,
        note  => $note,
        opt   => $opt,
        items => [ 'zero', 'one' ],
    };
}

route('/api/q/:id', methods => ['GET']);
admin(fields => { flag => { type => 'checkbox' } });
sub get_item ($id, $flag, $missing, $opt = 'd') {
    return { id => $id, flag => $flag, missing => $missing, opt => $opt };
}

sub ApiIndex () {
    return <div>index</div>;
}
LYNP
    close $fh4;

    open my $fh5, '>', "$dir/ui/components/Badge.lynp" or die $!;
    print $fh5 <<'LYNP';
sub Badge ($label = 'badge') {
    return <span>{$label}</span>;
}
LYNP
    close $fh5;

    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    is($app->hot, $app, 'App->hot returns self and enables dev/studio/admin');
    ok($app->admin_panel, 'App->admin_panel');
    ok($app->profiler, 'App->profiler');
    ok($app->studio, 'App->studio');

    my $t = Lyn::Testing::AppTester->new(app => $app);

    # HMR endpoint in dev mode
    $t->get('/_lyn/hmr');
    is($t->status, 200, 'AppTester->status on /_lyn/hmr');
    ok($t->last_res, 'AppTester->last_res');
    like($t->body, qr/"version"/, 'hmr returns version json');

    # Page redirect
    $t->get('/redir');
    is($t->status, 301, 'page redirect 301');
    is($t->header('location'), '/target', 'redirect location');

    # Page permission guard failure
    Lyn::Permissions->reset;
    $t->get('/secret');
    is($t->status, 401, 'page permission denies unauthenticated user');

    # HTML error page (non-API)
    $t->get('/boom');
    is($t->status, 500, 'HTML error page status 500');
    like($t->body, qr/&lt;script&gt;/, 'HTML error page escapes message');

    # RPC batch with invalid non-hash entry
    $t->post_json('/_lyn/rpc', { batch => [ 'not-a-hash' ] }, headers => { 'X-Lyn-Rpc' => '1', Origin => 'http://localhost', Host => 'localhost' });
    is($t->status, 200, 'RPC batch handles invalid entry');
    $t->assert_json_path('results.0.status', 400);

    { local $Lyn::Testing::AppTester::TAP = 0; eval { $t->assert_json_path('results.0.status.deep', 1) }; }
    like($@, qr/JSON path .* not found/, 'assert_json_path dies on non-container traversal');

    # Endpoint with route param + query checkbox + missing undef + trailing optional popped
    $t->get('/api/q/77?flag=yes');
    is($t->status, 200, 'GET endpoint with query checkbox');
    $t->assert_json_path('id', '77');
    $t->assert_json_path('flag', 1);
    $t->assert_json_path('opt', 'd');

    # Endpoint with JSON param
    $t->post_json('/api/items/55?flag=0', { extra => 'from-json', note => 'n1' });
    is($t->status, 200, 'POST JSON endpoint');
    $t->assert_json_path('extra', 'from-json');
    $t->assert_json_path('items.1', 'one');

    # AppTester->post_multipart with fields
    $t->post_multipart('/api/items/88',
        fields => { note => 'hello', flag => 'on' },
        files  => [ { field => 'doc', filename => 'test.txt', content_type => 'text/plain', bytes => 'abc' } ],
    );
    is($t->status, 200, 'upload with fields and file');
    $t->assert_json_path('doc', 'test.txt');
    $t->assert_json_path('note', 'hello');

    # Mojolicious render_lyn helper & the address of tx
    {
        package CovMojoTx;
        sub remote_address { '10.0.0.5' }
        package CovMojoHeaders;
        sub to_hash { {} }
        sub header { my ($s, $k, $v) = @_; $s->{$k} = $v if defined $v; $s->{$k} }
        package CovMojoPath;
        sub to_string { $_[0]->{v} }
        package CovMojoUrl;
        sub path  { bless { v => $_[0]->{p} }, 'CovMojoPath' }
        sub query { bless { v => '' }, 'CovMojoPath' }
        package CovMojoReq;
        sub method  { 'GET' }
        sub url     { bless { p => '/_lyn/health' }, 'CovMojoUrl' }   # (HMR is loopback-only: H-01)
        sub headers { bless {}, 'CovMojoHeaders' }
        sub body    { '' }
        package CovMojoRes;
        sub headers { $_[0]->{h} //= bless {}, 'CovMojoHeaders' }
        package CovMojoCtrl;
        sub new     { bless { stash => {}, res => bless({}, 'CovMojoRes') }, $_[0] }
        sub stash   { $_[0]->{stash} }
        sub tx      { bless {}, 'CovMojoTx' }
        sub req     { bless {}, 'CovMojoReq' }
        sub res     { $_[0]->{res} }
        sub render  { my ($s, %a) = @_; $s->{rendered} = \%a; return \%a }
        sub AUTOLOAD {
            our $AUTOLOAD;
            my ($m) = $AUTOLOAD =~ /::([^:]+)\z/;
            return if $m eq 'DESTROY';
            my $s = shift;
            return $s->{helpers}{$m}->($s, @_);
        }
        package CovMojoRoutes;
        sub any { my ($s, $p, $d, $cb) = @_; $s->{cb} = $cb }
        package CovMojoApp;
        sub new    { bless { helpers => {}, routes => bless({}, 'CovMojoRoutes') }, $_[0] }
        sub helper { my ($s, $n, $cb) = @_; $s->{helpers}{$n} = $cb }
        sub routes { $_[0]->{routes} }
    }
    my $mapp = CovMojoApp->new;
    Lyn::Integration::Mojolicious->attach($mapp, dir => $dir, dev => 1);
    my $c = CovMojoCtrl->new;
    $c->{helpers} = $mapp->{helpers};
    my $r = $c->render_lyn('Badge', { label => 'Mojo' });
    like($r->{text}, qr/Mojo/, 'Mojolicious render_lyn helper works');
    is(Lyn::Integration::Mojolicious::_address($c, 'original_remote_address', 'remote_address'), '10.0.0.5', 'Mojolicious: who connected');
    $mapp->routes->{cb}->($c);
    is($c->{rendered}{status}, 200, 'Mojolicious mounted /_lyn/* route works');
};

# ---------------------------------------------------------------------------
# 6. Lyn::Http::DevServer error & edge paths via local loopback sockets
# ---------------------------------------------------------------------------
subtest 'Http::DevServer error branches and run banner' => sub {
    my $ok_psgi = sub ($env) {
        return [ 200, [ 'Content-Type' => 'text/plain' ], [ 'OK' ] ];
    };
    my $die_psgi = sub ($env) {
        die "simulated crash\n";
    };

    my $send_raw = sub ($raw, $psgi, %srv_opts) {
        my $srv = Lyn::Http::DevServer->new(
            app   => $psgi,
            host  => '127.0.0.1',
            port  => 0,
            quiet => 1,
            %srv_opts,
        )->listen;
        is($srv->host, '127.0.0.1', 'DevServer->host') if $srv_opts{_check_accessors};
        ok($srv->sock, 'DevServer->sock')              if $srv_opts{_check_accessors};

        my $cli = IO::Socket::INET->new(
            PeerAddr => '127.0.0.1',
            PeerPort => $srv->port,
            Proto    => 'tcp',
            Timeout  => 3,
        ) or die "connect failed: $!";
        binmode($cli, ':raw');
        print $cli $raw;
        $cli->shutdown(1);

        my $peer = $srv->sock->accept;
        $srv->handle_client($peer, $psgi);
        close $peer;

        local $/;
        my $resp = <$cli> // '';
        close $cli;
        close $srv->sock;
        return $resp;
    };

    my $r_414 = $send_raw->("GET /" . ('a' x 100) . " HTTP/1.1\r\n\r\n", $ok_psgi, max_line => 32, _check_accessors => 1);
    like($r_414, qr{\AHTTP/1\.1 414 }, '414 URI Too Long');

    my $r_400_line = $send_raw->("NOT A VALID REQUEST\r\n\r\n", $ok_psgi);
    like($r_400_line, qr{\AHTTP/1\.1 400 }, '400 Bad Request on malformed request line');

    my $r_431 = $send_raw->("GET / HTTP/1.1\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n", $ok_psgi, max_headers => 2);
    like($r_431, qr{\AHTTP/1\.1 431 }, '431 Request Header Fields Too Large');

    my $r_400_cl = $send_raw->("POST / HTTP/1.1\r\nContent-Length: nope\r\n\r\n", $ok_psgi);
    like($r_400_cl, qr{\AHTTP/1\.1 400 }, '400 Bad Request on invalid Content-Length');

    my $r_501 = $send_raw->("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", $ok_psgi);
    like($r_501, qr{\AHTTP/1\.1 501 }, '501 Not Implemented on Transfer-Encoding');

    my $r_413 = $send_raw->("POST / HTTP/1.1\r\nContent-Length: 500\r\n\r\n", $ok_psgi, max_body => 10);
    like($r_413, qr{\AHTTP/1\.1 413 }, '413 Payload Too Large');

    my $r_500 = do {
        local $SIG{__WARN__} = sub {};
        $send_raw->("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", $die_psgi);
    };
    like($r_500, qr{\AHTTP/1\.1 500 }, '500 Internal Server Error when app dies');

    # Non-quiet run() banner test via fork + captured stdout
    my $srv = Lyn::Http::DevServer->new(app => $ok_psgi, host => '127.0.0.1', port => 0, quiet => 0)->listen;
    my $port = $srv->port;
    my $pid = fork();
    die "fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        my $cli = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 3);
        if ($cli) {
            print $cli "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
            $cli->shutdown(1);
            local $/;
            my $x = <$cli>;
            close $cli;
        }
        exit 0;
    }
    my $banner = '';
    {
        open my $out, '>', \$banner;
        my $old = select($out);
        $srv->run(max_requests => 1);
        select($old);
        close $out;
    }
    close $srv->sock;
    waitpid($pid, 0);
    like($banner, qr/Lyn Perl dev server listening/, 'non-quiet run prints banner');
};

done_testing;
