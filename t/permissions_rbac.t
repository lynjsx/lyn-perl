use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json);
sub decode_json ($text) { return JSON::PP->new->decode($text) }    # (a response's body is text, not yet bytes)

use Lyn::Admin;
use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Env;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Permissions;
use Lyn::Project;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Runtime::Helpers qw(is_allowed isAllowed);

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

# A group or user that holds the id of a role nobody made yet would silently get the one that is given this id later
sub refuses_unknown_roles ($where, $group_id, $role_id) {
    my $before = scalar @{ Lyn::Permissions->list_user_groups };
    my %tries = (
        create_user_group => sub { Lyn::Permissions->create_user_group(name => 'New', role_ids => [ $role_id, 999 ]) },
        update_user_group => sub { Lyn::Permissions->update_user_group($group_id, name => 'Renamed', role_ids => [999]) },
        set_group_roles   => sub { Lyn::Permissions->set_group_roles($group_id, [ $role_id, '999' ]) },
        set_user_roles    => sub { Lyn::Permissions->set_user_roles(77, [ $role_id, 999 ]) },
    );
    for my $name (sort keys %tries) {
        ok(!eval { $tries{$name}->(); 1 }, "$where: $name refuses a role that doesn't exist");
        is($@, "Role #999 not found.\n", 'and names it');
    }
    is(scalar @{ Lyn::Permissions->list_user_groups }, $before, 'no group is made');
    my $group = Lyn::Permissions->get_user_group($group_id);
    isnt($group->{name}, 'Renamed', 'none is changed');
    is_deeply($group->{roleIds}, [$role_id], 'and it keeps its roles');
    is_deeply(Lyn::Permissions->inspect_user(77)->{roles}, [], 'nor does a user get any');
    is_deeply(Lyn::Permissions->set_user_roles(78, [ $role_id, $role_id, 0 ]), [$role_id], 'one that exists is fine');
    is_deeply(Lyn::Permissions->set_user_roles(78, []), [], 'so is none');
}

_reset_all();

# 1. Wildcard & OR matching unit checks + both is_allowed() and isAllowed()
ok(Lyn::Permissions->matches('*', 'anything.here'), 'Global wildcard * matches');
ok(Lyn::Permissions->matches('tasks.*', 'tasks.delete'), 'Dot prefix wildcard matches');
ok(!Lyn::Permissions->matches('tasks.*', 'users.delete'), 'Dot prefix wildcard rejects other prefix');
ok(Lyn::Permissions->matches('billing:*', 'billing:export'), 'Colon prefix wildcard matches');

Lyn::Permissions->grant(['tasks.edit', 'billing.*']);
ok(is_allowed('tasks.edit'), 'is_allowed() matches granted key');
ok(isAllowed('tasks.edit'), 'isAllowed() camelCase matches granted key');
ok(isAllowed('tasks.delete|tasks.edit'), 'OR permission expression matches when any key is held');
ok(is_allowed('billing.invoices'), 'Prefix wildcard granted via is_allowed()');
ok(!isAllowed('users.delete'), 'Ungranted key returns false');
ok(Lyn::Permissions->allowed_all(['tasks.edit', 'billing.invoices']), 'allowed_all() returns true when all match');
ok(!Lyn::Permissions->allowed_all(['tasks.edit', 'users.delete']), 'allowed_all() returns false when one missing');
Lyn::Permissions->grant(undef);

# 2. Clean in-memory fallback when NO database is attached
ok(!Lyn::Db->has_connection, 'No DB attached for in-memory RBAC fallback test');
my $mem_perm = Lyn::Permissions->save_custom_permission('mem.action', label => 'Memory Action', category => 'Memory');
is($mem_perm->{key}, 'mem.action', 'In-memory save_custom_permission works without DB');
my $mem_role = Lyn::Permissions->create_role(
    name        => 'Memory Editor',
    description => 'In-memory role',
    permissions => ['mem.*'],
);
ok($mem_role->{id}, 'In-memory create_role returns id');
my $mem_grp = Lyn::Permissions->create_user_group(
    name       => 'Memory Team',
    role_ids   => [$mem_role->{id}],
    member_ids => ['42'],
);
ok($mem_grp->{id}, 'In-memory create_user_group returns id');
ok(Lyn::Permissions->allowed('mem.action', { id => 42, role => 'member' }), 'In-memory RBAC evaluates user permissions');
my $mem_insp = Lyn::Permissions->inspect_user(42);
is(scalar(@{ $mem_insp->{groups} }), 1, 'In-memory inspect_user returns groups');
is(scalar(@{ $mem_insp->{roles} }), 1, 'In-memory inspect_user returns roles');
refuses_unknown_roles('in memory', $mem_grp->{id}, $mem_role->{id});
ok(Lyn::Permissions->delete_user_group($mem_grp->{id}), 'In-memory delete_user_group works');
ok(Lyn::Permissions->delete_role($mem_role->{id}), 'In-memory delete_role works');
ok(Lyn::Permissions->delete_custom_permission('mem.action'), 'In-memory delete_custom_permission works');

# 3. Full SQLite DB persistence with 7 auto-created tables
_reset_all();
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages", "$dir/ui/components", "$dir/ui/api");

my $db_path = "$dir/rbac.sqlite3";
Lyn::Db->connect($db_path);
Lyn::Db->connection->execute(<<'SQL');
CREATE TABLE users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'member'
)
SQL
my $pw_hash  = Lyn::Auth->hash_password('secret', iterations => 1000);
my $alice_id = Lyn::Db->table('users')->insert({ name => 'Alice Admin',  email => 'alice@example.com', password_hash => $pw_hash, role => 'admin'  });
my $bob_id   = Lyn::Db->table('users')->insert({ name => 'Bob Engineer', email => 'bob@example.com',   password_hash => $pw_hash, role => 'member' });
my $carol_id = Lyn::Db->table('users')->insert({ name => 'Carol Viewer', email => 'carol@example.com', password_hash => $pw_hash, role => 'viewer' });

ok(Lyn::Permissions->ensure_tables, 'ensure_tables creates all 7 RBAC tables in SQLite');
for my $tbl (qw(
    lyn_permission_objects lyn_roles lyn_role_permissions
    lyn_user_groups lyn_user_group_members lyn_group_roles lyn_user_roles
)) {
    ok(Lyn::Db->has_table($tbl), "RBAC table '$tbl' created");
}

my $admin_role   = Lyn::Permissions->create_role(name => 'Administrator',   slug => 'admin',           description => 'Full wildcard access',   permissions => ['*']);
my $triage_role  = Lyn::Permissions->create_role(name => 'Task Triage',     slug => 'task_triage',     description => 'Manage & delete tasks',  permissions => ['tasks.create', 'tasks.delete', 'board.manage']);
my $billing_role = Lyn::Permissions->create_role(name => 'Billing Auditor', slug => 'billing_auditor', description => 'View billing & exports', permissions => ['billing.view', 'tasks.export', 'ops.purge']);
my $viewer_role  = Lyn::Permissions->create_role(name => 'Viewer',          slug => 'viewer',          description => 'Read-only',              permissions => ['analytics.view']);

Lyn::Permissions->create_user_group(name => 'Triage Squad', slug => 'triage_squad', description => 'Bugs & board config', role_ids => [$triage_role->{id}],  member_ids => [$bob_id]);
refuses_unknown_roles('in the database', Lyn::Permissions->list_user_groups->[0]{id}, $triage_role->{id});
Lyn::Permissions->create_user_group(name => 'Finance Ops',  slug => 'finance_ops',  description => 'Billing & exports',   role_ids => [$billing_role->{id}], member_ids => [$bob_id]);
Lyn::Permissions->create_user_group(name => 'Guests',       slug => 'guests',       description => 'Read only',           role_ids => [$viewer_role->{id}],  member_ids => [$carol_id]);

my $alice = Lyn::Db->table('users')->where('id', $alice_id)->first;
my $bob   = Lyn::Db->table('users')->where('id', $bob_id)->first;
my $carol = Lyn::Db->table('users')->where('id', $carol_id)->first;

ok(Lyn::Permissions->allowed('tasks.delete', $bob), 'Bob inherits tasks.delete from Triage Squad');
ok(Lyn::Permissions->allowed('billing.view', $bob), 'Bob inherits billing.view from Finance Ops');
ok(!Lyn::Permissions->allowed('analytics.view', $bob), 'Bob does not have analytics.view');
ok(Lyn::Permissions->allowed('analytics.view', $carol), 'Carol inherits analytics.view from Guests');
ok(!Lyn::Permissions->allowed('tasks.delete', $carol), 'Carol denied tasks.delete');
ok(Lyn::Permissions->allowed('anything.at.all', $alice), 'Alice matches admin role slug wildcard *');

# Auth::can delegates seamlessly to Permissions::allowed
my $current_user = $bob;
Lyn::Auth->configure(user_resolver => sub { return $current_user; });
ok(Lyn::Auth->can('tasks.delete'), 'Lyn::Auth->can delegates to Lyn::Permissions->allowed');
ok(!Lyn::Auth->can('analytics.view'), 'Lyn::Auth->can returns false when permission missing');

# inspect_user()
my $insp = Lyn::Permissions->inspect_user($bob_id);
is(scalar(@{ $insp->{groups} }), 2, 'Bob belongs to 2 user groups');
is(scalar(@{ $insp->{roles} }), 2, 'Bob has 2 effective roles via groups');
ok((grep { $_ eq 'tasks.delete' } @{ $insp->{permissions} }), 'Inspected permissions include tasks.delete');
ok((grep { $_ eq 'billing.view' } @{ $insp->{permissions} }), 'Inspected permissions include billing.view');

# 4. Write real .lynp project with ALL 4 developer permission syntax forms!
open my $fh_cfg, '>', "$dir/lyn.json" or die $!;
print $fh_cfg encode_json({ ui => 'ui', cache => '.lyn-cache', navigation => 'spa' });
close $fh_cfg;

open my $fh_comp, '>', "$dir/ui/components/SecretWidget.lynp" or die $!;
print $fh_comp <<'LYNP';
permission('billing.view', label => 'View Billing Summary', category => 'Billing', fallback => '<p class="denied">Billing locked</p>');
sub BillingBox() {
    return (<section class="billing-box">Invoice #1042</section>);
}

sub AnalyticsChip() {
    return (<span class="analytics-chip">Analytics Ready</span>);
}
LYNP
close $fh_comp;

open my $fh_page, '>', "$dir/ui/pages/index.lynp" or die $!;
print $fh_page <<'LYNP';
sub Index() {
    my $can_board = isAllowed('board.manage');
    my $open = state(0);

    return (
        <main>
            <div permission="tasks.delete" class="delete-wrap">Delete Permitted</div>
            <AnalyticsChip permission="analytics.view" />
            <BillingBox />
            {$can_board ? <span class="board-mgr">Board Manager</span> : ''}
            {is_allowed('tasks.export') ? <span class="export-ok">Export Allowed</span> : <span class="export-no">No Export</span>}
            <button onClick={sub { $open = !$open; }}>Toggle</button>
            {$open ? <div permission="tasks.create" class="reactive-perm">Reactive Create</div> : ''}
        </main>
    );
}
LYNP
close $fh_page;

open my $fh_api, '>', "$dir/ui/api/ops.lynp" or die $!;
print $fh_api <<'LYNP';
permission('ops.purge', label => 'Purge Old Records', category => 'Operations');
route('/api/ops/purge', methods => ['POST']);
sub purge_old() {
    return { purged => JSON::PP::true };
}
LYNP
close $fh_api;

Lyn::Permissions->define('reports.schedule', label => 'Schedule Reports', category => 'Reports', description => 'Create recurring PDF schedules');

my $app = Lyn::Http::App->from_dir($dir, dev => 1);
my $chk = $app->project->check_all;
is($chk->{ok}, 1, 'RBAC .lynp project compiles with zero problems');

# 5. SSR rendering for Bob vs Carol
$current_user = $bob;
Lyn::Auth->clear_cache;
my $bob_html = _req($app, 'GET', '/')->body;
like($bob_html, qr/Delete Permitted/, 'Bob sees <div permission="tasks.delete">');
unlike($bob_html, qr/permission="tasks\.delete"/, 'permission attribute never leaks to DOM HTML');
like($bob_html, qr/Invoice #1042/, 'Bob sees permission("billing.view") component');
like($bob_html, qr/Board Manager/, 'Bob sees top-body isAllowed("board.manage") branch');
like($bob_html, qr/Export Allowed/, 'Bob sees JSX-flow is_allowed("tasks.export") branch');
unlike($bob_html, qr/Analytics Ready/, 'Bob does NOT see <AnalyticsChip permission="analytics.view" />');
like($bob_html, qr/name="lyn-permissions"/, 'Page injects <meta name="lyn-permissions"> for browser JS');
like($bob_html, qr/__pe\.pl\.is_allowed/, 'Compiled client JS emits __pe.pl.is_allowed for reactive permission block');

$current_user = $carol;
Lyn::Auth->clear_cache;
my $carol_html = _req($app, 'GET', '/')->body;
unlike($carol_html, qr/Delete Permitted/, 'Carol does NOT see <div permission="tasks.delete">');
like($carol_html, qr/Analytics Ready/, 'Carol sees <AnalyticsChip permission="analytics.view" />');
like($carol_html, qr/Billing locked/, 'Carol sees permission() fallback markup');
unlike($carol_html, qr/Invoice #1042/, 'Carol does NOT see BillingBox body');
my ($carol_dom) = split /<script\b/i, $carol_html, 2;
unlike($carol_dom, qr/Board Manager/, 'Carol does NOT see board.manage branch in SSR DOM');
like($carol_html, qr/No Export/, 'Carol sees false branch of is_allowed("tasks.export")');

# 6. permission('ops.purge') HTTP endpoint enforcement (401 guest, 403 Carol, 200 Bob)
$current_user = undef;
Lyn::Auth->clear_cache;
is(_req($app, 'POST', '/api/ops/purge', json => {})->status, 401, 'Guest gets 401 on permission() endpoint');

$current_user = $carol;
Lyn::Auth->clear_cache;
is(_req($app, 'POST', '/api/ops/purge', json => {})->status, 403, 'Carol gets 403 on permission("ops.purge") endpoint');

$current_user = $bob;
Lyn::Auth->clear_cache;
my $purge_res = _req($app, 'POST', '/api/ops/purge', json => {});
is($purge_res->status, 200, 'Bob gets 200 on permission("ops.purge") endpoint');
ok(decode_json($purge_res->body)->{purged}, 'Purge endpoint returned expected JSON');

# 7. Browser JS is_allowed() & isAllowed() from compiled runtime/dist/perl.json in Node.js
SKIP: {
    skip 'node not installed', 2 unless `which node 2>/dev/null`;
    my $js_bundle = Lyn::Runtime::BrowserRuntime->emit_perl_helpers(['is_allowed', 'isAllowed']);
    like($js_bundle, qr/is_allowed\(/, 'Tree-shaken BrowserRuntime includes is_allowed');
    my $node_test = <<"JS";
const window = globalThis;
window.__lyn_permissions = ['tasks.*', 'billing.view'];
const __pe = { php: {}, pl: {} };
$js_bundle
const res = [
  __pe.pl.is_allowed('tasks.delete'),
  __pe.pl.isAllowed('billing.view'),
  __pe.pl.is_allowed('users.delete'),
  __pe.pl.isAllowed('users.delete|billing.view'),
];
console.log(JSON.stringify(res));
JS
    my $tmp_js = "$dir/perm_js_test.js";
    open my $fh_js, '>', $tmp_js or die $!;
    print $fh_js $node_test;
    close $fh_js;
    my $out = `node \Q$tmp_js\E 2>&1`;
    is($?, 0, 'Browser JS is_allowed() & isAllowed() run cleanly in Node');
    $out =~ s/\s+\z//;
    is($out, '[true,true,false,true]', 'Browser JS is_allowed/isAllowed handle wildcards and OR lists');
}

# 8. Static Discovery across all 4 syntax forms + Lyn::Permissions->define()
my $discovered = Lyn::Permissions->discover_in_project($app->project);
my %by_key = map { $_->{key} => $_ } @$discovered;
ok(exists $by_key{'tasks.delete'}, 'Discovered JSX element <div permission="tasks.delete">');
ok(exists $by_key{'tasks.create'}, 'Discovered reactive JSX <div permission="tasks.create">');
ok(exists $by_key{'analytics.view'}, 'Discovered JSX component <AnalyticsChip permission="analytics.view" />');
ok(exists $by_key{'billing.view'}, 'Discovered permission("billing.view") on component');
is($by_key{'billing.view'}{label}, 'View Billing Summary', 'Explicit permission() label preserved');
ok(exists $by_key{'board.manage'}, 'Discovered top-body isAllowed("board.manage")');
ok(exists $by_key{'tasks.export'}, 'Discovered JSX-flow is_allowed("tasks.export")');
ok(exists $by_key{'ops.purge'}, 'Discovered permission("ops.purge") on endpoint');
ok(exists $by_key{'reports.schedule'}, 'Discovered Lyn::Permissions->define("reports.schedule")');

# 9. /_lyn/admin/api/rbac* CRUD, Inspector & Live SSR Reflection
$current_user = undef;
Lyn::Auth->clear_cache;
is(_req($app, 'GET', '/_lyn/admin/api/rbac', headers => { 'X-Lyn-Admin' => '1' })->status, 401, 'Unauthenticated RBAC API returns 401');

my $login_res = _req($app, 'POST', '/_lyn/admin/api/login',
    headers => { 'X-Lyn-Admin' => '1' },
    json    => { email => 'alice@example.com', password => 'secret' },
);
is($login_res->status, 200, 'Admin login succeeds for Alice');
my $cookie = _cookie_from($login_res);

is(_req($app, 'GET', '/_lyn/admin/api/rbac', cookie => $cookie)->status, 403, 'RBAC API rejects missing X-Lyn-Admin header');

my $rbac_res = _req($app, 'GET', '/_lyn/admin/api/rbac', headers => { 'X-Lyn-Admin' => '1' }, cookie => $cookie);
is($rbac_res->status, 200, 'GET /_lyn/admin/api/rbac returns 200');
my $rbac_state = decode_json($rbac_res->body);
ok($rbac_state->{ok} && $rbac_state->{dbAvailable}, 'RBAC state reports ok=true and dbAvailable=true');
ok(scalar(@{ $rbac_state->{permissions} }) >= 8, 'RBAC state includes all discovered permission objects');
is(scalar(@{ $rbac_state->{roles} }), 4, 'RBAC state lists all 4 roles');
is(scalar(@{ $rbac_state->{groups} }), 3, 'RBAC state lists all 3 user groups');

# Create custom permission object via API
my $perm_res = _req($app, 'POST', '/_lyn/admin/api/rbac/permissions',
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
    json    => { key => 'audit.download', label => 'Download Audit Logs', category => 'Audit' },
);
is($perm_res->status, 200, 'POST /api/rbac/permissions creates custom permission object');

# Create new role with granular permissions via API
my $role_res = _req($app, 'POST', '/_lyn/admin/api/rbac/roles',
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
    json    => {
        name        => 'Compliance Auditor',
        description => 'Read-only audit access',
        permissions => ['audit.download', 'tasks.export'],
    },
);
is($role_res->status, 200, 'POST /api/rbac/roles creates new role');
my $new_role = decode_json($role_res->body)->{role};
is($new_role->{slug}, 'compliance_auditor', 'Role slug generated cleanly');
is($new_role->{permissionCount}, 2, 'Role saved 2 granular permissions');

# Create new user group assigned that role + Carol via API
my $grp_res = _req($app, 'POST', '/_lyn/admin/api/rbac/groups',
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
    json    => {
        name      => 'External Auditors',
        roleIds   => [ int($new_role->{id}) ],
        memberIds => [ "$carol_id" ],
    },
);
is($grp_res->status, 200, 'POST /api/rbac/groups creates user group with role & member');
my $new_grp = decode_json($grp_res->body)->{group};

# Verify Carol NOW immediately holds audit.download & tasks.export via External Auditors!
my $insp_res = _req($app, 'GET', "/_lyn/admin/api/rbac/inspect?userId=$carol_id&check=audit.download",
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
);
is($insp_res->status, 200, 'GET /api/rbac/inspect returns 200');
my $insp_data = decode_json($insp_res->body);
ok($insp_data->{check}{allowed}, 'Carol now holds audit.download via new role assigned to user group');

$current_user = $carol;
Lyn::Auth->clear_cache;
my $carol_html_after = _req($app, 'GET', '/')->body;
like($carol_html_after, qr/Export Allowed/, 'Live page immediately reflects newly assigned group role permission');

# Clean up created group, role, custom perm via DELETE endpoints
$current_user = $alice;
Lyn::Auth->clear_cache;
is(_req($app, 'DELETE', '/_lyn/admin/api/rbac/groups',
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
    json    => { id => int($new_grp->{id}) },
)->status, 200, 'DELETE /api/rbac/groups succeeds');
is(_req($app, 'DELETE', '/_lyn/admin/api/rbac/roles',
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
    json    => { id => int($new_role->{id}) },
)->status, 200, 'DELETE /api/rbac/roles succeeds');
is(_req($app, 'DELETE', '/_lyn/admin/api/rbac/permissions',
    headers => { 'X-Lyn-Admin' => '1' },
    cookie  => $cookie,
    json    => { key => 'audit.download' },
)->status, 200, 'DELETE /api/rbac/permissions succeeds');

# Verify Admin HTML contains Access Control UI, auto-select fix, & RBAC Docs guide
my $admin_html = _req($app, 'GET', '/_lyn/admin', cookie => $cookie)->body;
like($admin_html, qr/data-tab="rbac"/, 'Access Control tab present in topbar');
like($admin_html, qr/function renderRbacView\(/, 'Access Control UI renderer present');
my ($rbac_docs) = grep { $_->{id} eq 'rbac' } @{ Lyn::Dev::PortInfo->admin_docs->{sections} };
is($rbac_docs->{label}, 'Permissions & RBAC', 'Permissions & RBAC docs guide present');
like($rbac_docs->{html}, qr/Permission Objects/, 'with its text');
like($admin_html, qr/rbacSelectedRoleId = newId;\s*rbacDraftRoleId = null;\s*renderRbacView\(\);/s, 'rbacCreateRole auto-select fix present');
like($admin_html, qr/if \(activeRole && !rbacLoading\) rbacSelectedRoleId = activeRole\.id;/, 'activeRole !rbacLoading guard present');

_reset_all();
done_testing();
