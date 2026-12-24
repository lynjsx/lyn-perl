use v5.34;
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Encode qw(decode);
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use FindBin qw($RealBin);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json encode_json);

use Lyn::Admin;
use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Env;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Permissions;
use Lyn::Project;

sub _req ($app, $method, $path, %opts) {
    my $headers = { %{ $opts{headers} // {} } };
    if (defined $opts{cookie} && length $opts{cookie}) {
        $headers->{Cookie} = $opts{cookie};
    }
    my $body = $opts{body} // '';
    if (exists $opts{json}) {
        $headers->{'Content-Type'} //= 'application/json';
        $body = encode_json($opts{json});
    }
    my ($clean_path, $qs) = split /\?/, $path, 2;
    my $req = Lyn::Http::Request->new(
        method       => $method,
        path         => $clean_path,
        query_string => $qs // '',
        headers      => $headers,
        body         => $body,
        remote_addr  => $opts{remote_addr} // '127.0.0.1',
        user         => $opts{user},
    );
    return $app->handle($req);
}

sub _cookie_from ($res) {
    my $sc = $res->header('Set-Cookie') // '';
    my ($pair) = split /;/, $sc, 2;
    return $pair // '';
}

sub _reset_all () {
    Lyn::Db->reset;
    Lyn::Auth->reset;
    Lyn::Admin->reset;
    Lyn::Permissions->reset;
    Lyn::AdminPanel->reset_rate_limits;
}

_reset_all();

# 1. Lyn::Admin validation
eval { Lyn::Admin->new(group => 'Users', type => 'invalid_type'); };
ok($@, 'Invalid Lyn::Admin type throws error');

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages", "$dir/ui/api");

open my $fh_cfg, '>', "$dir/lyn.json" or die $!;
print $fh_cfg encode_json({
    ui         => 'ui',
    cache      => '.lyn-cache',
    navigation => 'spa',
});
close $fh_cfg;

open my $fh_page, '>', "$dir/ui/pages/index.lynp" or die $!;
print $fh_page <<'LYNP';
sub Index() {
    my $n = state(0);
    return (
        <div>
            <h1>Admin Demo</h1>
            <button onClick={sub { $n = admin_reset_counter(5); }}>Reset</button>
            <button onClick={sub { public_ping(); }}>Ping</button>
        </div>
    );
}
LYNP
close $fh_page;

open my $fh_api, '>', "$dir/ui/api/admin_api.lynp" or die $!;
print $fh_api <<'LYNP';
# Fetch workspace KPI counters.
admin(group => 'Overview', type => 'stats', title => 'System KPIs', order => 1, group_order => 1);
route('/api/kpis', methods => ['GET']);
sub kpis() {
    return { users => 12, active => 9, healthy => JSON::PP::true };
}

admin(
    group       => 'Users',
    type        => 'table',
    title       => 'All Users',
    order       => 1,
    group_order => 2,
    columns     => ['id', 'name', 'role'],
    fields      => { role => { type => 'select', options => ['admin', 'member'] } },
);
route('/api/users', methods => ['GET']);
sub list_users($role = '') {
    my @all = (
        { id => 1, name => 'Alice', role => 'admin' },
        { id => 2, name => 'Bob',   role => 'member' },
    );
    return length($role) ? [ grep { $_->{role} eq $role } @all ] : \@all;
}

# Convention auto-discovered endpoint (no admin() declaration, matches /api/admin/*)
route('/api/admin/reports/summary', methods => ['GET']);
sub reports_summary() {
    return { total_reports => 4 };
}

# Explicitly hidden from /_lyn/admin despite /api/admin/* path
admin(hidden => 1);
route('/api/admin/internal-secret', methods => ['GET']);
sub internal_secret() {
    return { secret => JSON::PP::true };
}

# Public non-admin RPC (should NOT be discovered unless include_all => 1)
sub public_ping() {
    return 'pong';
}

# Public RPC annotated with admin()
admin(group => 'Maintenance', type => 'action', title => 'Reset Counter', confirm => 'Reset now?', danger => 1);
sub admin_reset_counter($seed = 0) {
    return { reset_to => int($seed) };
}

# Admin-only .lynp function (NOT called by JSX, NOT a route -> transport: admin_rpc)
admin(
    group   => 'Users',
    type    => 'form',
    title   => 'Create User',
    order   => 2,
    ability => 'super_admin',
    fields  => { role => { type => 'select', options => ['admin', 'member'] } },
);
sub create_user_admin($name, $email, $role = 'member', $req = undef) {
    validate(
        { name => $name, email => $email },
        { name => 'required|min:2', email => 'required|email' },
    );
    return {
        created => $name,
        email   => $email,
        role    => $role,
        had_req => defined($req) ? JSON::PP::true : JSON::PP::false,
    };
}

# CSV Import endpoint with file upload + checkbox dry_run
admin(
    group   => 'Users',
    type    => 'import',
    title   => 'Import Users CSV',
    icon    => 'upload',
    order   => 3,
    columns => ['name', 'email', 'role'],
    fields  => {
        file    => { type => 'file', label => 'CSV File' },
        dry_run => { type => 'checkbox', label => 'Dry run' },
    },
);
route('/api/admin/import', methods => ['POST']);
sub import_csv($file, $dry_run = 1) {
    my $raw = ref($file) && $file->can('bytes') ? $file->bytes : "$file";
    my @lines = grep { /\S/ } split /\r?\n/, $raw;
    my $count = @lines > 1 ? scalar(@lines) - 1 : 0;
    return {
        name     => (ref($file) && $file->can('filename') ? $file->filename : 'inline.csv'),
        dry_run  => $dry_run ? JSON::PP::true : JSON::PP::false,
        imported => $count,
    };
}
LYNP
close $fh_api;

Lyn::Admin->group('Users', icon => 'users', order => 2, description => 'Manage user accounts');
Lyn::Admin->register(
    'flush_cache_demo',
    sub ($prefix = 'all') { return { flushed => $prefix }; },
    group  => 'Maintenance',
    type   => Lyn::Admin->ACTION,
    title  => 'Flush Cache',
    danger => 1,
);

my $cfg     = Lyn::Config->load($dir, dev => 0, admin => 0);
my $project = Lyn::Project->new($cfg);
my $check   = $project->check_all;
is($check->{ok}, 1, 'Admin test project compiles with 0 errors');

# 2. Disabled by default in prod/non-dev mode when neither hot() nor admin() is called
my $plain_app = Lyn::Http::App->from_dir($dir, dev => 0);
is(_req($plain_app, 'GET', '/_lyn/admin')->status, 404, 'Admin disabled by default when dev => 0');

# 3. Auto-enabled in dev mode (no DB / no env password yet -> direct loopback access)
my $dev_app = Lyn::Http::App->from_dir($dir, dev => 1);
my $page = _req($dev_app, 'GET', '/_lyn/admin');
is($page->status, 200, 'Admin HTML served in dev');
like($page->body, qr/Lyn Admin/, 'Admin title present');
like($page->body, qr/class="lyn-mark"/, 'Unified Studio lyn mark present');
like($page->body, qr/id="toggle-theme"/, 'Theme toggle present');
like($page->body, qr/id="toggle-sidebar"/, 'Sidebar toggle present');
like($page->body, qr/lyn_studio_theme/, 'Shared Studio theme storage key present');
like($page->body, qr/X-Lyn-Admin/, 'Admin CSRF header present');
like($page->body, qr/const jsArg =/, 'Backslash-safe jsArg escaper present');
like($page->body, qr/<svg class="ico"/, 'Inline SVG icons rendered');
like($page->body, qr/id="btn-docs"/, 'Built-in Docs topbar pill present');
like($page->body, qr/data-tab="docs"/, 'Built-in Docs main top-nav tab present');
like($page->body, qr/function renderDocs\(/, 'Built-in interactive Docs renderer present');
like($page->body, qr/function renderSidebar\(/, 'Unified fixed-Docs sidebar renderer present');
like($page->body, qr/class="side-docs-head"/, 'Fixed Documentation sidebar label present');
like($page->body, qr/class="side-docs-list"/, 'Docs sub-tabs docked below Documentation label');
like($page->body, qr/function renderGroupDocsCard\(/, 'Contextual per-tab Group Docs renderer present');
like($page->body, qr/id="btn-tab-docs"/, 'Tab Docs toggle present on every group tab');
my $docs_res = _req($dev_app, 'GET', '/_lyn/admin/api/docs', headers => { 'X-Lyn-Admin' => '1' });
is($docs_res->status, 200, 'the page fetches its docs from the API');
is(_req($dev_app, 'GET', '/_lyn/admin/api/docs')->status, 403, 'only the page can');
my $docs = join "\n", map { $_->{html} } @{ JSON::PP->new->decode($docs_res->body)->{sections} };
like($docs, qr/Live Discovery Inspector/, 'Live Discovery Inspector guide present');
like($docs, qr/admin\(\.\.\.\) Annotation Reference/, 'Full admin() & Perl API Reference present');
like($docs, qr/Interactive Built-in SVG Icon Gallery/, 'Interactive SVG icon gallery present');
like($docs, qr/Production-Ready CSV Import Endpoint Recipe/, 'Full CSV Import guide present');
like($docs, qr/Troubleshooting &amp; Common Gotchas/, 'Troubleshooting guide present');
like($docs, qr/\.lynp/, 'Docs use .lynp extension consistently');
unlike($docs . $page->body, qr/\.lynpl/, 'Docs never mention wrong .lynpl extension');
unlike($docs, qr/[\x{2600}-\x{27BF}\x{1F300}-\x{1FAFF}\x{2630}\x{263E}\x{21BB}\x{26A0}]/u, 'no emojis in the docs');
like($page->body, qr/id="docs-search"/, 'Docs topic search present');
my $page_chars = eval { decode('UTF-8', $page->body, Encode::FB_CROAK) } // $page->body;
unlike($page_chars, qr/[\x{2600}-\x{27BF}\x{1F300}-\x{1FAFF}\x{2630}\x{263E}\x{21BB}\x{26A0}]/u, 'Zero emojis or Unicode UI glyphs in Admin HTML');
is($page->header('X-Frame-Options'), 'DENY', 'X-Frame-Options DENY set');
is($page->header('Cache-Control'), 'no-store', 'Cache-Control no-store set');
like($page->header('Content-Security-Policy') // '', qr/frame-ancestors 'none'/, 'CSP frame-ancestors none set');
is($page->header('Cross-Origin-Resource-Policy'), 'same-origin', 'CORP same-origin set');
is($page->header('Referrer-Policy'), 'no-referrer', 'Referrer-Policy no-referrer set');

# Studio topbar includes Admin link
my $studio_page = _req($dev_app, 'GET', '/_lyn/studio');
is($studio_page->status, 200, 'Studio served in dev');
like($studio_page->body, qr{href="/_lyn/admin"}, 'Studio topbar links to /_lyn/admin');

# 4. Schema API security (X-Lyn-Admin, Sec-Fetch-Site, Host)
is(_req($dev_app, 'GET', '/_lyn/admin/api/schema')->status, 403, 'Schema rejects missing X-Lyn-Admin');
is(_req($dev_app, 'GET', '/_lyn/admin/api/schema', headers => {
    'X-Lyn-Admin'    => '1',
    'Sec-Fetch-Site' => 'cross-site',
})->status, 403, 'Schema rejects cross-site Sec-Fetch-Site');
is(_req($dev_app, 'GET', '/_lyn/admin/api/schema', headers => {
    'X-Lyn-Admin' => '1',
    'Host'        => 'evil.example',
})->status, 403, 'Loopback dev mode rejects untrusted Host');

# 5. Schema discovery
my $schema_res = _req($dev_app, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' });
is($schema_res->status, 200, 'Schema API returns 200');
my $schema = decode_json($schema_res->body);
ok($schema->{ok}, 'Schema ok=true');
is($schema->{studioUrl}, '/_lyn/studio', 'Studio URL exposed in dev');

my %by_id = map { $_->{id} => $_ } @{ $schema->{items} };
ok(exists $by_id{'endpoint:GET:/api/kpis'}, 'Discovered admin() endpoint /api/kpis');
is($by_id{'endpoint:GET:/api/kpis'}{type}, 'stats', 'KPI type preserved');
is($by_id{'endpoint:GET:/api/kpis'}{description}, 'Fetch workspace KPI counters.', 'Comment description extracted');
ok($by_id{'endpoint:GET:/api/kpis'}{autoLoad}, 'stats autoLoad defaults true');

ok(exists $by_id{'endpoint:GET:/api/users'}, 'Discovered admin() table endpoint');
is($by_id{'endpoint:GET:/api/users'}{params}[0]{input}, 'select', 'Field override select applied');
is_deeply($by_id{'endpoint:GET:/api/users'}{columns}, ['id', 'name', 'role'], 'Custom columns preserved');

ok(exists $by_id{'endpoint:GET:/api/admin/reports/summary'}, 'Auto-discovered /api/admin/* endpoint by convention');
is($by_id{'endpoint:GET:/api/admin/reports/summary'}{group}, 'Reports', 'Inferred group from path');
is($by_id{'endpoint:GET:/api/admin/reports/summary'}{type}, 'stats', 'Inferred stats type from summary name');

ok(!exists $by_id{'endpoint:GET:/api/admin/internal-secret'}, 'admin(hidden => 1) excluded');
ok(!exists $by_id{'rpc:public_ping'}, 'Non-admin public RPC excluded');

ok(exists $by_id{'rpc:admin_reset_counter'}, 'Discovered admin() public RPC');
ok($by_id{'rpc:admin_reset_counter'}{danger}, 'Danger flag preserved');
is($by_id{'rpc:admin_reset_counter'}{confirm}, 'Reset now?', 'Confirm prompt preserved');

ok(exists $by_id{'admin_rpc:create_user_admin'}, 'Discovered admin-only .lynp function');
my @create_params = map { $_->{name} } @{ $by_id{'admin_rpc:create_user_admin'}{params} };
is_deeply(\@create_params, ['name', 'email', 'role'], '$req param skipped from UI form params');

ok(exists $by_id{'endpoint:POST:/api/admin/import'}, 'Discovered CSV import endpoint');
is($by_id{'endpoint:POST:/api/admin/import'}{type}, 'import', 'import type preserved');
ok($by_id{'endpoint:POST:/api/admin/import'}{hasUpload}, 'File upload parameter detected');
is_deeply($by_id{'endpoint:POST:/api/admin/import'}{columns}, ['name', 'email', 'role'], 'Import template columns preserved');

ok(exists $by_id{'registered:flush_cache_demo'}, 'Discovered Lyn::Admin->register() handler');

# Group ordering: Overview (1) -> Users (2)
my @group_names = map { $_->{name} } @{ $schema->{groups} };
is($group_names[0], 'Overview', 'Group order 1 first');
is($group_names[1], 'Users', 'Group order 2 second');
is($schema->{groups}[1]{icon}, 'users', 'Lyn::Admin->group() SVG icon key applied');

# 6. Multipart CSV upload with string 'false' coerced to false!
my $boundary = '----LynPerlCsvBoundary';
my $csv_body = "--$boundary\r\n"
    . "Content-Disposition: form-data; name=\"dry_run\"\r\n\r\n"
    . "false\r\n"
    . "--$boundary\r\n"
    . "Content-Disposition: form-data; name=\"file\"; filename=\"team.csv\"\r\n"
    . "Content-Type: text/csv\r\n\r\n"
    . "name,email,role\nAda,ada\@example.com,admin\nGrace,grace\@example.com,member\n"
    . "--$boundary--\r\n";
my $csv_res = _req($dev_app, 'POST', '/api/admin/import',
    headers => { 'Content-Type' => "multipart/form-data; boundary=$boundary" },
    body    => $csv_body,
);
is($csv_res->status, 200, 'Multipart CSV upload returns 200');
my $csv_data = decode_json($csv_res->body);
is($csv_data->{name}, 'team.csv', 'Uploaded CSV filename received');
ok(!$csv_data->{dry_run}, 'Form string "false" coerced to boolean false');
is($csv_data->{imported}, 2, 'CSV rows parsed');

# 7. Security: admin-only function is NOT callable via public /_lyn/rpc
my $public_leak = _req($dev_app, 'POST', '/_lyn/rpc',
    headers => { 'X-Lyn-Rpc' => '1' },
    json    => { fn => 'create_user_admin', args => ['Ada', 'ada@example.com'] },
);
is($public_leak->status, 404, 'Admin-only function is NOT exposed on public /_lyn/rpc');

# 8. Invoke via POST /_lyn/admin/api/invoke
is(_req($dev_app, 'GET', '/_lyn/admin/api/invoke', headers => { 'X-Lyn-Admin' => '1' })->status, 405, 'Invoke rejects GET');
is(_req($dev_app, 'POST', '/_lyn/admin/api/invoke',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => 'admin_rpc:nonexistent' },
)->status, 404, 'Invoke rejects unknown id');

my $bad_val = _req($dev_app, 'POST', '/_lyn/admin/api/invoke',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => 'admin_rpc:create_user_admin', args => { name => 'A', email => 'not-an-email' } },
);
is($bad_val->status, 422, 'ValidationError maps to 422');
my $bad_val_data = decode_json($bad_val->body);
ok(exists $bad_val_data->{errors}{email}, 'Structured field errors returned');

my $ok_inv = _req($dev_app, 'POST', '/_lyn/admin/api/invoke',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => 'admin_rpc:create_user_admin', args => { name => 'Ada Lovelace', email => 'ada@example.com', role => 'admin' } },
);
is($ok_inv->status, 200, 'Admin-only function invokes cleanly');
my $ok_data = decode_json($ok_inv->body);
is($ok_data->{result}{created}, 'Ada Lovelace', 'Result returned');
ok($ok_data->{result}{had_req}, 'Request auto-injected into admin function');

my $reg_inv = _req($dev_app, 'POST', '/_lyn/admin/api/invoke',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => 'registered:flush_cache_demo', args => { prefix => 'sessions' } },
);
is($reg_inv->status, 200, 'Registered closure invokes cleanly');
is(decode_json($reg_inv->body)->{result}{flushed}, 'sessions', 'Registered closure result returned');

# 9. Built-in Login, DB Users Table Auth, Localhost Quick Admin Picker, Logout, Rate Limiting
my $db_path = "$dir/admin_test.sqlite3";
Lyn::Db->connect($db_path);
Lyn::Db->connection->execute(<<'SQL');
CREATE TABLE users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL
)
SQL
my $pw_hash = Lyn::Auth->hash_password('secret123', iterations => 1000);
my $admin_id = Lyn::Db->table('users')->insert({
    name => 'Maya Admin', email => 'maya@example.com', password_hash => $pw_hash, role => 'admin',
});
my $member_id = Lyn::Db->table('users')->insert({
    name => 'Bob Member', email => 'bob@example.com', password_hash => $pw_hash, role => 'member',
});

my $dev_db = Lyn::Http::App->from_dir($dir, dev => 1);
my $login_page = _req($dev_db, 'GET', '/_lyn/admin');
is($login_page->status, 200, 'Unauthenticated renders built-in login page');
like($login_page->body, qr/id="admin-login-form"/, 'Built-in login form rendered');
like($login_page->body, qr/maya\@example\.com/, 'Localhost quick picker shows admin account');
unlike($login_page->body, qr/bob\@example\.com/, 'Localhost quick picker excludes non-admin member');
is(_req($dev_db, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' })->status, 401, 'Schema returns 401 before login');

# Quick picker refuses non-admin account ID
my $pick_member = _req($dev_db, 'POST', '/_lyn/admin/api/dev-login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => $member_id },
);
is($pick_member->status, 403, 'Dev quick login refuses non-admin account');

# Quick picker signs in admin account cleanly
my $pick_admin = _req($dev_db, 'POST', '/_lyn/admin/api/dev-login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => $admin_id },
);
is($pick_admin->status, 200, 'Dev quick login succeeds for admin account');
my $cookie = _cookie_from($pick_admin);
ok(length($cookie) > 10, 'Dev quick login sets signed lyn_admin_session cookie');
is(_req($dev_db, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' }, cookie => $cookie)->status, 200, 'Schema accessible after dev quick login');

# Logout clears session cookie
my $logout_res = _req($dev_db, 'POST', '/_lyn/admin/api/logout', headers => { 'X-Lyn-Admin' => '1' }, cookie => $cookie);
is($logout_res->status, 200, 'Logout returns 200');
like($logout_res->header('Set-Cookie') // '', qr/Max-Age=0/, 'Logout clears session cookie');
$cookie = '';
is(_req($dev_db, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' })->status, 401, 'Schema returns 401 after logout');

# Standard email/password login
is(_req($dev_db, 'POST', '/_lyn/admin/api/login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { email => 'maya@example.com', password => 'wrong' },
)->status, 401, 'Wrong password returns 401');

my $ok_login = _req($dev_db, 'POST', '/_lyn/admin/api/login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { email => 'maya@example.com', password => 'secret123' },
);
is($ok_login->status, 200, 'Valid email/password login returns 200');
$cookie = _cookie_from($ok_login);
my $after_schema = decode_json(_req($dev_db, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' }, cookie => $cookie)->body);
ok($after_schema->{loggedIn}, 'Schema reports loggedIn=true');
is($after_schema->{user}{name}, 'Maya Admin', 'Schema reports signed-in user');

# Rate limiting after 10 bad attempts from another IP
for (1 .. 10) {
    _req($dev_db, 'POST', '/_lyn/admin/api/login',
        headers     => { 'X-Lyn-Admin' => '1' },
        json        => { email => 'maya@example.com', password => 'bad' },
        remote_addr => '127.0.0.99',
    );
}
my $rl_res = _req($dev_db, 'POST', '/_lyn/admin/api/login',
    headers     => { 'X-Lyn-Admin' => '1' },
    json        => { email => 'maya@example.com', password => 'bad' },
    remote_addr => '127.0.0.99',
);
is($rl_res->status, 429, 'Brute-force login attempts rate-limited with 429');
ok(defined $rl_res->header('Retry-After'), '429 includes Retry-After header');

Lyn::Db->reset;

# 10. Production fail-closed, env credentials, Auth ability, built_in_login => 0 redirect, per-item ability filtering
local $ENV{LYN_ENV}        = 'production';
local $ENV{LYN_APP_SECRET} = 'prod-test-secret-key-0123456789abcdef';

eval {
    my $a = Lyn::Http::App->from_dir($dir, dev => 0);
    $a->admin();
};
ok($@, 'Unguarded $app->admin() refused in production');

# Production with LYN_ADMIN_PASSWORD works & disables dev-login
{
    local $ENV{LYN_ADMIN_USER}     = 'ops@acme.io';
    local $ENV{LYN_ADMIN_PASSWORD} = 's3cr3t-ops';
    Lyn::AdminPanel->reset_rate_limits;

    my $env_admin = Lyn::Http::App->from_dir($dir, dev => 0)->admin(title => 'Ops Admin');
    is(_req($env_admin, 'POST', '/_lyn/admin/api/dev-login',
        headers => { 'X-Lyn-Admin' => '1' },
        json    => { id => 1 },
    )->status, 403, 'Dev quick picker strictly disabled in production');

    my $env_login = _req($env_admin, 'POST', '/_lyn/admin/api/login',
        headers => { 'X-Lyn-Admin' => '1' },
        json    => { email => 'ops@acme.io', password => 's3cr3t-ops' },
    );
    is($env_login->status, 200, 'Env password login succeeds in production');
    my $env_cookie = _cookie_from($env_login);
    is(_req($env_admin, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' }, cookie => $env_cookie)->status, 200, 'Schema accessible after env login in prod');
}

# Production with Auth ability + per-item ability + built_in_login => 0 redirect
Lyn::Auth->reset;
my $current_user;
Lyn::Auth->configure(
    login_redirect => '/signin',
    user_resolver  => sub { return $current_user; },
);
Lyn::Auth->define_gate('admin',       sub ($u) { defined($u) && grep { $_ eq ($u->{role} // '') } ('admin', 'super') });
Lyn::Auth->define_gate('super_admin', sub ($u) { defined($u) && ($u->{role} // '') eq 'super' });

my $prod_builtin = Lyn::Http::App->from_dir($dir, dev => 0)->admin(ability => 'admin', title => 'Prod Admin');
my $guest_html = _req($prod_builtin, 'GET', '/_lyn/admin');
is($guest_html->status, 200, 'Guest sees built-in login screen by default');
like($guest_html->body, qr/id="admin-login-form"/, 'Built-in login form shown to guest');
is(_req($prod_builtin, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' })->status, 401, 'Guest API returns 401');

my $prod_redir = Lyn::Http::App->from_dir($dir, dev => 0)->admin(ability => 'admin', built_in_login => 0);
my $guest_redir = _req($prod_redir, 'GET', '/_lyn/admin');
is($guest_redir->status, 302, 'built_in_login => 0 redirects guest');
is($guest_redir->header('Location'), '/signin', 'Guest redirected to login_redirect');

# Regular member: 403
$current_user = { id => 2, name => 'Bob', role => 'member' };
my $member_page = _req($prod_builtin, 'GET', '/_lyn/admin');
is($member_page->status, 403, 'Non-admin returns 403');
like($member_page->body, qr/Access Denied/, 'Styled 403 page shown to non-admin');
is(_req($prod_builtin, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' })->status, 403, 'Non-admin API returns 403');

# Admin without super_admin: allowed in, super_admin item filtered out & blocked on invoke!
$current_user = { id => 1, name => 'Alice', role => 'admin' };
my $adm_schema_res = _req($prod_builtin, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' });
is($adm_schema_res->status, 200, 'Admin user allowed in production');
my $adm_schema = decode_json($adm_schema_res->body);
my %adm_ids = map { $_->{id} => 1 } @{ $adm_schema->{items} };
ok(!$adm_ids{'admin_rpc:create_user_admin'}, 'Per-item ability filters restricted item from schema');
is(_req($prod_builtin, 'POST', '/_lyn/admin/api/invoke',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { id => 'admin_rpc:create_user_admin', args => { name => 'Test', email => 't@example.com' } },
)->status, 403, 'Per-item ability blocks direct invoke');

# Super admin: sees super_admin item, studioUrl hidden in production
$current_user = { id => 99, name => 'Root', role => 'super' };
my $sup_schema = decode_json(_req($prod_builtin, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' })->body);
my %sup_ids = map { $_->{id} => 1 } @{ $sup_schema->{items} };
ok($sup_ids{'admin_rpc:create_user_admin'}, 'Super admin sees super_admin item');
ok(!defined($sup_schema->{studioUrl}), 'Studio URL hidden in production');

# 11. Custom authenticate, custom guard, and custom prefix
Lyn::AdminPanel->reset_rate_limits;
my $auth_app = Lyn::Http::App->from_dir($dir, dev => 0)->admin(
    authenticate => sub ($u, $p, $req) { ($u eq 'custom' && $p eq 'pass!') ? 1 : 0 },
    prefix       => '/internal/admin',
);
is(_req($auth_app, 'POST', '/internal/admin/api/login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { email => 'custom', password => 'no' },
)->status, 401, 'Custom authenticate rejects bad password on custom prefix');
is(_req($auth_app, 'POST', '/internal/admin/api/login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { email => 'custom', password => 'pass!' },
)->status, 200, 'Custom authenticate accepts valid credentials on custom prefix');

my $guarded_app = Lyn::Http::App->from_dir($dir, dev => 0)->admin(
    guard => sub ($r) { ($r->header('x-admin-token') // '') eq 'ok' },
);
is(_req($guarded_app, 'GET', '/_lyn/admin')->status, 403, 'Custom guard rejects missing token');
is(_req($guarded_app, 'GET', '/_lyn/admin', headers => { 'X-Admin-Token' => 'ok' })->status, 200, 'Custom guard allows valid token');

# 12. Verify examples/taskboard /_lyn/admin integration end-to-end
_reset_all();
{
    local $ENV{LYN_ENV} = 'development';
    $TaskBoard::Store::_BOOTSTRAPPED = 0;
    my $tb_app = Lyn::Http::App->from_dir("$RealBin/../examples/taskboard", dev => 1);
    my $tb_login = _req($tb_app, 'GET', '/_lyn/admin');
    is($tb_login->status, 200, 'TaskBoard /_lyn/admin responds 200');
    like($tb_login->body, qr/maya\@taskboard\.dev/, 'TaskBoard login exposes seeded admin account in dev quick picker');

    my $maya = Lyn::Db->table('users')->where('email', 'maya@taskboard.dev')->first;
    ok($maya, 'TaskBoard seeded Maya admin user');
    my $tb_dl = _req($tb_app, 'POST', '/_lyn/admin/api/dev-login',
        headers => { 'X-Lyn-Admin' => '1' },
        json    => { id => $maya->{id} },
    );
    is($tb_dl->status, 200, 'TaskBoard dev-login works for Maya');
    my $tb_cookie = _cookie_from($tb_dl);
    my $tb_schema = decode_json(_req($tb_app, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1' }, cookie => $tb_cookie)->body);
    my %tb_ids = map { $_->{id} => 1 } @{ $tb_schema->{items} };
    ok($tb_ids{'endpoint:POST:/api/admin/tasks/import'}, 'TaskBoard exposes CSV import endpoint in Admin schema');
    ok($tb_ids{'registered:system_health'}, 'TaskBoard exposes registered system_health detail panel');
    ok($tb_ids{'admin_rpc:admin_create_task'}, 'TaskBoard exposes admin-only form RPC');

    # Dry-run CSV import on TaskBoard
    my $tb_csv = "--$boundary\r\n"
        . "Content-Disposition: form-data; name=\"dry_run\"\r\n\r\n"
        . "1\r\n"
        . "--$boundary\r\n"
        . "Content-Disposition: form-data; name=\"file\"; filename=\"tasks.csv\"\r\n"
        . "Content-Type: text/csv\r\n\r\n"
        . "title,priority,assignee,col\nVerify Admin CSV,high,Maya,todo\n"
        . "--$boundary--\r\n";
    my $tb_imp = _req($tb_app, 'POST', '/api/admin/tasks/import',
        headers => { 'Content-Type' => "multipart/form-data; boundary=$boundary" },
        body    => $tb_csv,
    );
    is($tb_imp->status, 200, 'TaskBoard CSV dry-run import returns 200');
    my $imp_json = decode_json($tb_imp->body);
    ok($imp_json->{dry_run}, 'TaskBoard dry_run flag honored');
    is($imp_json->{imported}, 1, 'TaskBoard CSV parsed 1 valid row');
}

_reset_all();
done_testing();
