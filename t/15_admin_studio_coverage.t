use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);

use Lyn::Admin;
use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Errors;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Permissions;
use Lyn::Studio;
use Lyn::Testing::AppTester;

my $HDR = { 'X-Lyn-Admin' => '1', Host => 'localhost:8083' };

# ---------------------------------------------------------------------------
# 1. Lyn::Admin & Lyn::Studio
# ---------------------------------------------------------------------------
subtest 'Lyn::Admin and Lyn::Studio coverage' => sub {
    Lyn::Admin->reset;
    my $types = Lyn::Admin->TYPES;
    ok(ref($types) eq 'ARRAY' && (grep { $_ eq 'table' } @$types), 'Admin->TYPES');

    Lyn::Admin->group(name => 'OpsGrp', order => 2, icon => 'gear');
    Lyn::Admin->register(id => 'ops_ping', handler => sub ($args = {}, $req = undef) { return { ok => 1, args => $args } }, label => 'Ping', group => 'OpsGrp');
    ok(Lyn::Admin->groups->{opsgrp}, 'Admin->group hash style');
    ok(Lyn::Admin->registered->{ops_ping}, 'Admin->register hash style');

    # Studio API endpoints: /api/live, POST /api/profiler/clear, 404 unknown
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";
    open my $pfh, '>', "$dir/ui/pages/index.lynp" or die $!;
    print $pfh "sub Home () { return <div>home</div>; }\n";
    close $pfh;

    my $app = Lyn::Http::App->new(root => $dir, dev => 1, studio => 1);
    my $t   = Lyn::Testing::AppTester->new(app => $app);

    $t->get('/_lyn/studio/api/live', remote_addr => '127.0.0.1', headers => { 'X-Lyn-Studio' => '1' });
    is($t->status, 200, 'Studio GET /api/live returns 200');
    like($t->body, qr/"events"/, 'Studio /api/live includes events');

    $t->post_json('/_lyn/studio/api/profiler/clear', {}, headers => { 'X-Lyn-Studio' => '1' }, remote_addr => '127.0.0.1');
    is($t->status, 200, 'Studio POST /api/profiler/clear returns 200');

    $t->get('/_lyn/studio/api/does-not-exist', remote_addr => '127.0.0.1');
    is($t->status, 404, 'Studio unknown API endpoint returns 404');

    Lyn::Admin->reset;
};

# ---------------------------------------------------------------------------
# 2. Lyn::AdminPanel discovery, type inference, field options, param extraction
# ---------------------------------------------------------------------------
subtest 'AdminPanel discovery, type inference, fields, literals, param extraction' => sub {
    Lyn::Admin->reset;
    Lyn::Permissions->reset;

    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";
    open my $fh, '>', "$dir/ui/pages/admin_ops.lynp" or die $!;
    print $fh <<'LYNP';
auth('super_admin');
route('/api/internal/audit_logs', methods => ['GET']);
sub get_audit_logs () { return []; }

route('/api/admin/sales_chart', methods => ['GET']);
sub sales_chart () { return []; }

route('/api/admin/sys_health', methods => ['GET']);
sub sys_health () { return { ok => 1 }; }

route('/api/admin/list_jobs', methods => ['GET']);
sub list_jobs () { return []; }

route('/api/admin/purge_cache', methods => ['DELETE']);
sub purge_cache () { return { ok => 1 }; }

route('/api/admin/bulk_import_users', methods => ['POST']);
sub bulk_import_users ($req, $name, $upload) { return { name => $name }; }

route('/api/admin/create_widget', methods => ['POST']);
sub create_widget ($title) { return { title => $title }; }

route('/api/admin/noop_post', methods => ['POST']);
sub noop_post () { return { ok => 1 }; }

admin(group => 'Metrics', groupOrder => 20);
route('/api/metrics/m1', methods => ['GET']);
sub m1 () { return []; }

admin(group => 'Metrics', groupOrder => 5);
route('/api/metrics/m2', methods => ['GET']);
sub m2 () { return []; }

permission('reports.view');
admin(
    group  => 'Reports',
    fields => {
        kind   => { options => [ { value => 'a', label => 'Alpha' }, 'b' ] },
        region => { options => { us => 'United States', eu => 'Europe' } },
        upload => {},
    },
);
sub run_report ($kind, $region, $upload, $opt = 'x') { return { ok => 1 }; }

sub PageIdx () { return <div>idx</div>; }
LYNP
    close $fh;

    my $app = Lyn::Http::App->new(root => $dir, dev => 1, admin => 1);
    my $ap  = $app->admin_panel;
    is($ap->prefix, '/_lyn/admin', 'AdminPanel->prefix');

    my $disc = $ap->discover(0, undef);
    my %by_fn = map { $_->{fn} => $_ } @{ $disc->{items} };

    ok(exists $by_fn{get_audit_logs}, 'auth ability containing admin auto-discovered');
    is($by_fn{get_audit_logs}{type}, 'log', 'inferred LOG type');
    is($by_fn{get_audit_logs}{ability}, 'super_admin', 'resolved ability from auth');
    is($by_fn{sales_chart}{type}, 'chart', 'inferred CHART type');
    is($by_fn{sys_health}{type}, 'detail', 'inferred DETAIL type');
    is($by_fn{list_jobs}{type}, 'table', 'inferred TABLE type');
    is($by_fn{purge_cache}{type}, 'action', 'inferred ACTION type');
    is($by_fn{bulk_import_users}{type}, 'import', 'inferred IMPORT type from upload param');
    is($by_fn{create_widget}{type}, 'form', 'inferred FORM type for POST with params');
    is($by_fn{noop_post}{type}, 'action', 'inferred ACTION type for paramless POST');
    is($by_fn{run_report}{ability}, 'reports.view', 'resolved ability from permissions');

    # Check groupOrder minimized to 5
    my ($mg) = grep { $_->{name} eq 'Metrics' } @{ $disc->{groups} };
    is($mg->{order}, 5, 'groupOrder updated when later item has smaller order');

    # Check fields options (array of hashrefs, hashref map) & file field type
    my %fmap = map { $_->{name} => $_ } @{ $by_fn{run_report}{params} };
    is($fmap{kind}{options}[0]{label}, 'Alpha', 'array-of-hashref options parsed');
    ok((grep { $_->{value} eq 'us' && $_->{label} eq 'United States' } @{ $fmap{region}{options} }), 'hashref options parsed');
    is($fmap{upload}{input}, 'file', 'upload field inferred as file');

    # _eval_default_literal edges
    is(Lyn::AdminPanel::_eval_default_literal('"a\"b\\\\c"'), 'a"b\\c', '_eval_default_literal double-quoted');
    is_deeply(Lyn::AdminPanel::_eval_default_literal('[]'), [], '_eval_default_literal []');
    is_deeply(Lyn::AdminPanel::_eval_default_literal('{}'), {}, '_eval_default_literal {}');
    is(Lyn::AdminPanel::_eval_default_literal('bareword'), 'bareword', '_eval_default_literal fallback');

    # _params_for_registered patterns: signature ($x, $y = 'd'), params array (hashref & string), fields-derived
    my $p_body = Lyn::AdminPanel::_params_for_registered({
        handler => sub ($x, $y = 'd') { return $x },
        meta    => Lyn::Admin->new,
    });
    is($p_body->[0]{name}, 'x', '_params_for_registered reflected required signature param');
    is($p_body->[1]{name}, 'y', '_params_for_registered reflected optional signature param');
    my $p_arr = Lyn::AdminPanel::_params_for_registered({
        params => [ { name => 'a', default => '1' }, 'b' ],
        meta   => Lyn::Admin->new,
    });
    is($p_arr->[0]{name}, 'a', '_params_for_registered handles hashref param');
    is($p_arr->[1]{name}, 'b', '_params_for_registered handles string param');
    my $p_fld = Lyn::AdminPanel::_params_for_registered({
        meta => Lyn::Admin->new(fields => { f1 => { required => 0, default => 'z' } }),
    });
    is($p_fld->[0]{optional}, 1, '_params_for_registered derives optional param from fields');
};

# ---------------------------------------------------------------------------
# 3. AdminPanel HTTP routes, API call errors/responses, RBAC 405s, login/auth, security
# ---------------------------------------------------------------------------
subtest 'AdminPanel HTTP routes, call execution, RBAC, auth backends, host/CORS guards' => sub {
    local $ENV{LYN_APP_SECRET} = 'adminpanel-coverage-secret-123456';
    Lyn::Admin->reset;
    Lyn::Auth->reset;
    Lyn::Db->reset;
    Lyn::Permissions->reset;

    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";
    open my $fh, '>', "$dir/ui/pages/index.lynp" or die $!;
    print $fh <<'LYNP';
admin(group => 'Test');
sub fn_rpc_err () { die Lyn::RpcError->new('Bad rpc', 409, data => { code => 'DUP' }); }

admin(group => 'Test');
sub fn_plain_err () { die "plain boom\n"; }

admin(group => 'Test');
sub fn_resp_json () { return Lyn::Http::Response->json({ answer => 42 }); }

admin(group => 'Test');
sub fn_resp_text () { return Lyn::Http::Response->text('raw-text', status => 418); }

admin(group => 'Test');
sub fn_params ($req, $a, $b, $opt = 'def') { return { a => $a, b => $b, opt => $opt }; }

sub Home () { return <div>home</div>; }
LYNP
    close $fh;

    Lyn::Admin->register(id => 'reg_noparams', handler => sub (@a) { return { count => scalar(@a) } }, label => 'Reg No Params');

    my $app = Lyn::Http::App->new(root => $dir, dev => 1, admin => 1);
    my $ap  = $app->admin_panel;
    my $t   = Lyn::Testing::AppTester->new(app => $app);

    # Host / loopback / proxy guards
    my $ap_strict = Lyn::AdminPanel->new(
        project            => $app->project,
        allow_loopback_dev => 1,
        allowed_hosts      => ['admin.example.com:8080', 'admin.example.com'],
    );
    # Allowed host match + dev *.localhost match
    my $ok_h = $ap_strict->handle(Lyn::Http::Request->new(method => 'GET', path => '/_lyn/admin/login', headers => { host => 'admin.example.com' }, remote_addr => '127.0.0.1'));
    is($ok_h->status, 200, 'allowed_hosts accepts listed host');
    my $ok_loc = $ap_strict->handle(Lyn::Http::Request->new(method => 'HEAD', path => '/_lyn/admin/login', headers => { host => 'sub.localhost:8083' }, remote_addr => '127.0.0.1'));
    is($ok_loc->status, 200, 'dev allows *.localhost and HEAD /login');
    is($ok_loc->body, '', 'HEAD /login returns empty body');

    # Non-loopback / proxied denied at top of handle() (line 100)
    my $deny_remote = $ap_strict->handle(Lyn::Http::Request->new(method => 'GET', path => '/_lyn/admin/login', headers => { host => 'localhost' }, remote_addr => '203.0.113.5'));
    is($deny_remote->status, 403, 'non-loopback denied in dev mode');

    # Non-loopback in _access_error directly (line 1169) and allow_loopback_dev => 0 fallback (line 1177)
    my $err_1169 = $ap_strict->_access_error(Lyn::Http::Request->new(method => 'GET', path => '/_lyn/admin', remote_addr => '203.0.113.5'), 1);
    is($err_1169->status, 403, '_access_error rejects non-loopback in dev');
    my $ap_closed = Lyn::AdminPanel->new(project => $app->project, allow_loopback_dev => 0);
    my $err_1177 = $ap_closed->_access_error(Lyn::Http::Request->new(method => 'GET', path => '/_lyn/admin', remote_addr => '127.0.0.1'), 1);
    is($err_1177->status, 403, '_access_error returns 403 when closed');

    # Origin / Host helpers
    is(Lyn::Http::LocalVisitor->is_loopback('example.com'), 0, 'a remote domain is no loopback address');
    is(Lyn::AdminPanel::_normalize_host('[::1]:8080', 'http://[::1]:8080'), '[::1]:8080', '_normalize_host IPv6 with port');
    is(Lyn::AdminPanel::_normalize_host('example.com', 'https://example.com'), 'example.com:443', '_normalize_host https default 443');

    # Cross-origin rejected by _require_admin_call
    $t->post_json('/_lyn/admin/api/login', { email => 'a', password => 'b' }, headers => { 'X-Lyn-Admin' => '1', Host => 'localhost:8083', Origin => 'https://evil.example' }, remote_addr => '127.0.0.1');
    is($t->status, 403, 'cross-origin request to /api/login rejected with 403');
    # Missing X-Lyn-Admin header on /api/login
    $t->post_json('/_lyn/admin/api/login', {}, headers => { Host => 'localhost:8083' }, remote_addr => '127.0.0.1');
    is($t->status, 403, 'missing X-Lyn-Admin header rejected on /api/login');

    # /login POST -> 405; / POST -> 405; unknown sub-path -> 404; unknown /api/ -> 404
    $t->post_json('/_lyn/admin/login', {}, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'POST /login returns 405');
    $t->post_json('/_lyn/admin', {}, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'POST /_lyn/admin returns 405');
    $t->get('/_lyn/admin/no-such-page', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 404, 'unknown /_lyn/admin sub-path returns 404');
    $t->get('/_lyn/admin/api/unknown-action', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 404, 'unknown /_lyn/admin/api/ endpoint returns 404');

    # /api/invoke edge cases: missing id, RpcError with data, plain die, Response(JSON), Response(text), array args, missing required + trailing opt, reg_noparams
    my %id_for = map { $_->{fn} => $_->{id} } @{ $ap->discover(0, undef)->{items} };

    $t->post_json('/_lyn/admin/api/invoke', {}, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 400, '/api/invoke missing id returns 400');

    $t->post_json('/_lyn/admin/api/invoke', { id => $id_for{fn_rpc_err} }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 409, '/api/invoke RpcError preserves status');
    $t->assert_json_path('data.code', 'DUP');

    $t->post_json('/_lyn/admin/api/invoke', { id => $id_for{fn_plain_err} }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 500, '/api/invoke plain error returns 500');
    like($t->body, qr/plain boom/, '/api/invoke dev shows error');

    $t->post_json('/_lyn/admin/api/invoke', { id => $id_for{fn_resp_json} }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 200, '/api/invoke Lyn::Http::Response JSON');
    $t->assert_json_path('result.answer', 42);

    $t->post_json('/_lyn/admin/api/invoke', { id => $id_for{fn_resp_text} }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 418, '/api/invoke Lyn::Http::Response non-JSON status >= 400');
    $t->assert_json_path('result', 'raw-text');

    $t->post_json('/_lyn/admin/api/invoke', { id => $id_for{fn_params}, args => [ undef, 'x', 'y' ] }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 200, '/api/invoke with array args');

    $t->post_json('/_lyn/admin/api/invoke', { id => $id_for{fn_params}, args => { a => 'only-a' } }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 200, '/api/invoke binds missing required as undef and pops trailing optional');
    $t->assert_json_path('result.opt', 'def');

    $t->post_json('/_lyn/admin/api/invoke', { id => 'registered:reg_noparams', args => { k => 1 } }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 200, '/api/invoke registered paramless handler with hash args');
    $t->post_json('/_lyn/admin/api/invoke', { id => 'registered:reg_noparams', args => [ 1, 2 ] }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 200, '/api/invoke registered paramless handler with array args');

    # _handle_api catch: 422 on Role/Invalid error + 500 on unexpected error
    $t->post_json('/_lyn/admin/api/rbac/roles', { name => '' }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 422, '_handle_api turns Role validation die into 422');
    {
        no warnings 'redefine';
        local *Lyn::Permissions::list_roles = sub { die "unexpected db explode\n" };
        $t->get('/_lyn/admin/api/rbac', headers => $HDR, remote_addr => '127.0.0.1');
        is($t->status, 500, '_handle_api turns unexpected die into 500');
    }

    # RBAC API method-not-allowed (405) routes
    $t->post_json('/_lyn/admin/api/rbac', {}, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'POST /api/rbac -> 405');
    $t->get('/_lyn/admin/api/rbac/permissions', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'GET /api/rbac/permissions -> 405');
    $t->get('/_lyn/admin/api/rbac/roles', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'GET /api/rbac/roles -> 405');
    $t->get('/_lyn/admin/api/rbac/groups', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'GET /api/rbac/groups -> 405');
    $t->post_json('/_lyn/admin/api/rbac/inspect', {}, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'POST /api/rbac/inspect -> 405');

    # Auth endpoints method-not-allowed (405)
    $t->get('/_lyn/admin/api/login', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'GET /api/login -> 405');
    $t->get('/_lyn/admin/api/logout', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'GET /api/logout -> 405');
    $t->get('/_lyn/admin/api/dev-login', headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 405, 'GET /api/dev-login -> 405');

    # Login validation (422) & no auth backend configured (400)
    $t->post_json('/_lyn/admin/api/login', { email => '', password => '' }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 422, 'empty login credentials -> 422');
    $t->post_json('/_lyn/admin/api/login', { email => 'a@b.c', password => 'pw' }, headers => $HDR, remote_addr => '127.0.0.1');
    is($t->status, 400, 'login with no backend -> 400');

    # Login via authenticate callback returning hashref + ability denial (403)
    my $ap_cb = Lyn::AdminPanel->new(
        project      => $app->project,
        ability      => 'super_admin',
        authenticate => sub ($id, $pw, $req) { return { id => 5, email => $id, role => 'viewer' } },
    );
    my $res_403 = $ap_cb->handle(Lyn::Http::Request->new(
        method  => 'POST',
        path    => '/_lyn/admin/api/login',
        headers => { 'content-type' => 'application/json', 'x-lyn-admin' => '1', host => 'localhost' },
        body    => encode_json({ email => 'v@x.com', password => 'secret' }),
        remote_addr => '127.0.0.1',
    ));
    is($res_403->status, 403, 'login denied with 403 when user lacks required ability');

    # Login via LYN_ADMIN_PASSWORD_HASH env var
    {
        local $ENV{LYN_ADMIN_EMAIL}         = 'env@x.com';
        local $ENV{LYN_ADMIN_PASSWORD_HASH} = Lyn::Auth->hash_password('envpass', iterations => 1000);
        my $res_env = $ap->handle(Lyn::Http::Request->new(
            method  => 'POST',
            path    => '/_lyn/admin/api/login',
            headers => { 'content-type' => 'application/json', 'x-lyn-admin' => '1', host => 'localhost' },
            body    => encode_json({ email => 'env@x.com', password => 'envpass' }),
            remote_addr => '127.0.0.1',
        ));
        is($res_env->status, 200, 'login succeeds with LYN_ADMIN_PASSWORD_HASH');
    }

    # Login via DB users table (username column fallback + nonexistent user dummy hash) + rbac/state ensure_tables
    my $dbdir = tempdir(CLEANUP => 1);
    Lyn::Db->connect("$dbdir/admin.sqlite");
    Lyn::Db->connection->execute('CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, username TEXT, password TEXT, role TEXT)');
    my $pw_hash = Lyn::Auth->hash_password('dbpass', iterations => 1000);
    Lyn::Db->table('users')->insert({ username => 'alice', password => $pw_hash, role => 'admin' });

    my $res_miss = $ap->handle(Lyn::Http::Request->new(
        method  => 'POST',
        path    => '/_lyn/admin/api/login',
        headers => { 'content-type' => 'application/json', 'x-lyn-admin' => '1', host => 'localhost' },
        body    => encode_json({ username => 'nobody', password => 'wrong' }),
        remote_addr => '127.0.0.1',
    ));
    is($res_miss->status, 401, 'DB login unknown user runs dummy verify and returns 401');

    my $res_u = $ap->handle(Lyn::Http::Request->new(
        method  => 'POST',
        path    => '/_lyn/admin/api/login',
        headers => { 'content-type' => 'application/json', 'x-lyn-admin' => '1', host => 'localhost' },
        body    => encode_json({ username => 'alice', password => 'dbpass' }),
        remote_addr => '127.0.0.1',
    ));
    is($res_u->status, 200, 'DB login via username column succeeds');

    # Extract session cookie and hit /api/rbac so it auto-ensures RBAC tables in DB
    my ($cookie_pair) = ($res_u->header('set-cookie') // '') =~ /\A([^;]+)/;
    $t->get('/_lyn/admin/api/rbac', headers => { %$HDR, Cookie => $cookie_pair }, remote_addr => '127.0.0.1');
    is($t->status, 200, 'GET /api/rbac auto-ensures tables when DB connected');

    # _normalize_user returning undef for non-hash input
    is(Lyn::AdminPanel::_normalize_user('not-a-hash'), undef, '_normalize_user returns undef for non-hash');

    Lyn::Permissions->reset;
    Lyn::Db->reset;
    Lyn::Auth->reset;
    Lyn::Admin->reset;
};

done_testing;
