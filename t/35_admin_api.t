use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use JSON::PP ();
use LynTest::App qw(app_dir spew ask admin json have_sqlite quietly);
use LynTest::Shapes;

use Lyn::Admin;
use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Env;
use Lyn::Permissions;

# Every action of the Admin Console's API: its answer has the names and types of the contract (t/lib/LynTest/shapes.txt),
# it lets in only whom the contract lets in, and it says no with the contract's status.
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

my @ENV_KEYS = qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_HOSTS LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL LYN_ADMIN_USER);
delete @ENV{@ENV_KEYS};
$ENV{LYN_APP_SECRET} = 'admin-api-test-secret-0123456789abcdef';
my ($T, $F) = (JSON::PP::true, JSON::PP::false);

my %FILES = (
    'lyn.json' => '{"name": "Шоп \"A\" </script>", "database": "database/app.sqlite"}',
    'ui/pages/index.lynp' => "permission('pages.home', label => 'Open the home page', category => 'Pages');\nsub Home() { return <p>{is_allowed('home.edit') ? 'edit' : 'read'}</p>; }\n",
    'ui/api/admin.lynp' => <<'LYNP',
# How the shop is doing.
admin(group => 'Overview', type => 'stats', title => 'Figures', order => 1, group_order => 1);
route('/api/kpis');
sub kpis() { return { users => 12, healthy => JSON::PP::true }; }

admin(group => 'Users', type => 'table', title => 'All users "quoted" </script>', columns => ['id', 'имя'],
    fields => { role => { type => 'select', options => { admin => 'Administrator', member => 'Member' }, help => 'Which ones' }, limit => { min => 1, max => 100, step => 5, default => 20, required => 1 } });
route('/api/users/:team', methods => ['GET']);
sub list_users($team, $role = '', $limit = 20) { return [ { id => 1, 'имя' => 'Ада', team => $team, role => $role } ]; }

admin(group => 'Users', type => 'form', ability => 'users.create', confirm => 'Sure?', danger => 1, submit_label => 'Create', fields => { role => { type => 'select', options => [ 'admin', { value => 'member', label => 'Member' }, 3 ] } });
sub create_user($name, $role = 'member', $tags = [], $extra = {}, $active = JSON::PP::true, $score = 1.5, $req = undef) {
    validate({ name => $name }, { name => 'required|min:2' });
    return { name => $name, role => $role, tags => $tags, req => $req ? 1 : 0 };
}

admin(group => 'R&D', type => 'action');
sub research() { die "it broke at 3 o'clock\n"; }

admin(group => 'R D', type => 'log', auto_load => 0);
sub research_log() { return [ { at => '2026-01-01', 'text' => "a\0b" } ]; }

admin(group => 'docs', type => 'custom', icon => 'star');
sub own_docs() { return html_page(); }
sub html_page() { return Lyn::Http::Response->html('<b>x</b>'); }

admin(group => 'Users', type => 'import');
route('/api/import', methods => ['POST']);
sub import_users($file, $dry_run = 1) { return { bytes => length($file->bytes), dry => $dry_run }; }

admin(group => 'Users', type => 'action', title => 'Coded');
rate_limit(max => 2, per => 60);
params(id => 'int');
sub coded($id) { die Lyn::HttpError->new('Not now', status => 409, data => { id => $id }) if $id == 7; return { id => $id }; }

route('/api/admin/convention/list', methods => ['GET']);
sub admin_list_things($page = 1) { return []; }
route('/api/admin/convention/:id', methods => ['DELETE']);
sub admin_delete_thing($id) { return { deleted => $id }; }
LYNP
    'database/migrations/2026_01_01_000001_create_users.pl' => <<'PERLX',
use strict; use warnings; use feature 'signatures'; no warnings 'experimental::signatures';
return {
    up => sub ($schema, $db) { $schema->create('users', sub ($t) { $t->id; $t->string('name'); $t->string('email'); $t->string('role'); $t->string('password')->nullable; $t->string('api_token')->nullable; }) },
    down => sub ($schema, $db) { $schema->drop_if_exists('users') },
};
PERLX
);

sub clear () {
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Cache->reset; Lyn::Env->reset_loaded; Lyn::Admin->reset; Lyn::Permissions->reset;
    Lyn::AdminPanel->reset_rate_limits;
    delete @ENV{@ENV_KEYS};
    return;
}

sub app_in ($dir, %o) {
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    $app->admin(%o) if %o;
    return $app;
}

sub fresh (%more) { clear(); my $dir = app_dir(%FILES, %more); return (app_in($dir), $dir) }

# With a users table: Maya (1, admin), Sam (2, member), Olu (3, owner)
my $HASH = Lyn::Auth->hash_password('s3cret-pass', iterations => 1000);
sub with_users (%o) {
    clear();
    my $dir = app_dir(%FILES);
    my $app = app_in($dir, %o);
    Lyn::Db::Schema->new->create('users', sub ($t) { $t->id; $t->string('name'); $t->string('email'); $t->string('role')->nullable; $t->string('password')->nullable; $t->string('api_token')->nullable });
    add_maya();
    Lyn::Db->table('users')->insert({ name => 'Sam', email => 'sam@example.com', role => 'member', password => $HASH, api_token => 'tok' });
    Lyn::Db->table('users')->insert({ name => 'Олу </script>', email => 'olu@example.com', role => 'Owner', password => $HASH, api_token => 'tok' });
    return ($app, $dir);
}
sub add_maya () { Lyn::Db->table('users')->insert({ id => 1, name => 'Maya', email => 'maya@example.com', role => 'admin', password => $HASH, api_token => 'tok' }) }

sub right ($app, $action, $body = undef, %o) {
    my $shape = $o{shape} // $action =~ s/\?.*//r;
    my ($status, $data, $res) = admin($app, $action, $body, %o);
    is($status, 200, "$action answers") or diag $res->{body};
    # (Lyn Perl says more: whether this visitor may change roles)
    is_deeply([ grep { !/\Aschema\.rbacAllowed is not/ } @{ LynTest::Shapes->problems($shape, $data) } ], [], "$action: the names and types of the contract");
    like($res->{headers}{'content-type'}, qr{\Aapplication/json}, 'as JSON');
    is($res->{headers}{'cache-control'}, 'no-store', 'not kept');
    return $data;
}

sub refused ($app, $action, $body, $status, $like, %o) {
    my ($got, $data, $res) = admin($app, $action, $body, %o);
    is($got, $status, "$action refused with $status") or diag $res->{body};
    is(ref $data, 'HASH', 'as JSON');
    ok(defined $data->{error} && !ref $data->{error}, 'with an error text');
    is($data->{ok}, $F, 'ok: false');
    like($data->{error}, $like, 'that says why');
    return $data;
}

# Signs in and gives the headers of the session
sub cookie_of ($res) { return { Cookie => ($res->{headers}{'set-cookie'} // '') =~ s/;.*//sr } }
sub quick ($app, $id = 1, %o) {
    my ($status, $data, $res) = admin($app, 'dev-login', { id => $id }, %o);
    return ($status, $data, $status == 200 ? cookie_of($res) : {});
}
sub sign_in ($app, $email, $password, %o) {
    my ($status, $data, $res) = admin($app, 'login', { email => $email, password => $password }, %o);
    return ($status, $data, $status == 200 ? cookie_of($res) : {});
}

# What the login page is told
sub login_data ($res) {
    my ($json) = $res->{body} =~ /^const LOGIN = (.*);$/m or return {};
    return JSON::PP->new->utf8->decode($json);
}

subtest 'schema' => sub {
    my ($app) = fresh();
    Lyn::Admin->group('Users', icon => 'users', order => 2, description => 'Who may come in');
    Lyn::Admin->register('flush_demo', sub ($prefix = 'all', $n = 3) { return { flushed => $prefix, n => $n } }, group => 'Maintenance', type => 'action', title => 'Flush', danger => 1);
    Lyn::Admin->register('raw_demo', sub { return [@_] }, group => 'Maintenance', type => 'form', fields => { when => { type => 'date', required => 1 }, note => { default => 'x' } });
    my $s = right($app, 'schema');
    is($s->{title}, 'Шоп "A" </script> Admin', "the console's title comes from the app's name");
    is($s->{prefix}, '/_lyn/admin', 'where it is');
    is($s->{mode}, 'dev-loopback', 'open to the developer');
    is($s->{user}, undef, 'nobody is signed in');
    ok(!$s->{loggedIn} && !$s->{loginAvailable}, 'and nobody can');
    is($s->{studioUrl}, '/_lyn/studio', 'Studio is there too');
    is_deeply([ sort @{ $s->{features} } ], [qw(csv.export csv.import devLogin docs groups login rbac rbac.inspect)], 'every feature')
        or diag explain $s->{features};
    is($s->{framework}{id}, 'lyn-perl', 'which Lyn it is');
    is_deeply($s->{rbacSummary}, { permissions => 2, roles => 0, groups => 0 }, 'what the app asks for') or diag explain $s->{rbacSummary};

    my %item = map { $_->{fn} => $_ } @{ $s->{items} };
    is($item{kpis}{id}, 'endpoint:GET:/api/kpis', 'an endpoint');
    is($item{kpis}{description}, 'How the shop is doing.', 'described by its comment');
    is($item{kpis}{autoLoad}, $T, 'loads at once');
    is($item{kpis}{source}, 'ui/api/admin.lynp:4', 'where it is written') or diag $item{kpis}{source};
    is($item{list_users}{path}, '/api/users/{team}', 'a value in the path, as the page fills it in');
    my %p = map { $_->{name} => $_ } @{ $item{list_users}{params} };
    is_deeply([ map { $p{$_}{source} } qw(team role limit) ], [qw(path query query)], 'where each value goes');
    is_deeply($p{role}{options}, [ { value => 'admin', label => 'Administrator' }, { value => 'member', label => 'Member' } ], 'options with labels');
    is_deeply([ @{ $p{limit} }{qw(min max step default input required)} ], [ 1, 100, 5, 20, 'number', $T ], 'a number field');
    is($item{list_users}{autoLoad}, $F, 'a table with a value to fill in waits');
    is_deeply([ map { "$_->{name}:$_->{valueType}:$_->{input}" } @{ $item{create_user}{params} } ],
        [qw(name:string:text role:string:select tags:array:json extra:array:json active:bool:checkbox score:float:number)], 'every kind of value; $req is not asked for');
    is_deeply([ map { $_->{value} } @{ (grep { $_->{name} eq 'role' } @{ $item{create_user}{params} })[0]{options} } ], [qw(admin member 3)], 'three ways to write options');
    is_deeply([ @{ $item{create_user} }{qw(kind path ability confirm danger submitLabel)} ], [ 'admin_rpc', undef, 'users.create', 'Sure?', $T, 'Create' ], 'a function only the console calls');
    is($item{import_users}{hasUpload}, $T, 'an import takes a file');
    is($item{import_users}{params}[0]{source}, 'file', 'sent as one');
    is_deeply([ @{ $item{admin_list_things} }{qw(discovery type group)} ], [qw(convention table Convention)], 'found by its address');
    is_deeply([ @{ $item{admin_delete_thing} }{qw(type danger)} ], [ 'action', $T ], 'a DELETE is a dangerous action');
    is_deeply([ @{ $item{flush_demo} }{qw(discovery source)} ], [ 'registered', $item{flush_demo}{source} ], 'one registered in Perl');
    is_deeply([ map { "$_->{name}:$_->{required}" } @{ $item{raw_demo}{params} } ], [qw(note:0 when:1)], 'its fields are its values');

    my %slug = map { $_->{name} => $_->{slug} } @{ $s->{groups} };
    my %seen; $seen{$_}++ for values %slug;
    is(scalar(grep { $_ > 1 } values %seen), 0, 'every group has an address of its own') or diag explain \%slug;
    ok(!grep({ /\A(?:overview|rbac|docs)\z/ } values %slug), "none is one of the page's own tabs") or diag explain \%slug;
    is(scalar(grep { $slug{ $_->{group} } ne $_->{groupSlug} } @{ $s->{items} }), 0, 'and its actions know it');
    is_deeply([ @{ $s->{groups}[0] }{qw(name order)} ], [ 'Overview', 1 ], 'in order');
    my ($users) = grep { $_->{name} eq 'Users' } @{ $s->{groups} };
    is_deeply([ @$users{qw(icon description)} ], [ 'users', 'Who may come in' ], 'as Lyn::Admin->group says');
    is($s->{counts}{total}, scalar @{ $s->{items} }, 'counted');
    is($s->{counts}{total}, $s->{counts}{endpoints} + $s->{counts}{rpcs} + $s->{counts}{adminRpcs}, 'by kind');

    refused($app, 'schema', {}, 405, qr/Method/);
};

subtest 'docs' => sub {
    my ($app) = fresh();
    my ($status, $d) = admin($app, 'docs');
    is($status, 200, 'answers');
    is($d->{ok}, $T, 'ok');
    is(scalar @{ $d->{sections} }, 9, 'nine sections');
    refused($app, 'docs', {}, 405, qr/Method/);
};

subtest 'invoke: answers' => sub {
    my ($app) = fresh();
    Lyn::Admin->register('raw_demo', sub { return [ map { ref($_) ? 'ref' : $_ } @_ ] }, group => 'M', type => 'form');
    Lyn::Admin->register('listed_demo', sub { return [@_] }, group => 'M', type => 'form', params => [ 'a', { name => 'b', default => 'B' } ]);
    my ($status, $r) = admin($app, 'invoke', { id => 'endpoint:GET:/api/kpis' });
    is($status, 200, 'an endpoint');
    is_deeply([ $r->{ok}, $r->{status}, $r->{result} ], [ $T, 200, { users => 12, healthy => $T } ], 'its value');
    like($r->{durationMs}, qr/\A[0-9.]+(?:e-\d+)?\z/, 'and how long it took');

    (undef, $r) = admin($app, 'invoke', { id => 'endpoint:GET:/api/users/:team', args => { team => 'Ада </script>', role => '' } });
    is_deeply($r->{result}, [ { id => 1, 'имя' => 'Ада', team => 'Ада </script>', role => '' } ], 'names and values as they were');
    (undef, $r) = admin($app, 'invoke', { id => 'admin_rpc:create_user', args => { name => 'Bo', tags => ['a'] } });
    is_deeply($r->{result}, { name => 'Bo', role => 'member', tags => ['a'], req => 1 }, 'left out values have their defaults, and $req is there');
    (undef, $r) = admin($app, 'invoke', { id => 'admin_rpc:create_user', args => [ 'Cy', 'admin' ] });
    is($r->{result}{role}, 'admin', 'values in order');
    (undef, $r) = admin($app, 'invoke', { id => 'registered:raw_demo', args => { a => 1 } });
    is_deeply($r->{result}, [ 'ref', 'ref' ], 'a handler that names no values gets them all, and the request');
    (undef, $r) = admin($app, 'invoke', { id => 'registered:raw_demo', args => [ 'x', 'y' ] });
    is_deeply($r->{result}, [ 'x', 'y' ], 'or in order');
    (undef, $r) = admin($app, 'invoke', { id => 'registered:raw_demo' });
    is_deeply($r->{result}, [], 'or nothing');
    (undef, $r) = admin($app, 'invoke', { id => 'registered:listed_demo', args => { a => 'A' } });
    is_deeply($r->{result}, ['A'], 'and what is left out at the end is left out');
    (undef, $r) = admin($app, 'invoke', { id => 'admin_rpc:own_docs' });
    is_deeply([ $r->{ok}, $r->{status}, $r->{result} ], [ $T, 200, '<b>x</b>' ], 'a response has its text shown');
    (undef, $r) = admin($app, 'invoke', { id => 'admin_rpc:research_log' });
    is($r->{result}[0]{text}, "a\0b", 'a NUL in a value');

    # A file goes to the endpoint's own address, as the page sends it
    my $form = "--b\r\nContent-Disposition: form-data; name=\"dry_run\"\r\n\r\n0\r\n--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.csv\"\r\nContent-Type: text/csv\r\n\r\nid,name\r\n1,A\r\n\r\n--b--\r\n";
    my $res = ask($app, 'POST', '/api/import', body => $form, type => 'multipart/form-data; boundary=b', headers => { 'X-Lyn-Rpc' => 1, 'Sec-Fetch-Site' => 'same-origin' });
    is_deeply([ $res->{status}, json($res) ], [ 200, { bytes => 14, dry => '0' } ], 'arrives as it was') or diag explain $res;
};

subtest 'invoke: refusals and errors' => sub {
    my ($app) = fresh();
    refused($app, 'invoke', undef, 405, qr/Method/);
    refused($app, 'invoke', { args => {} }, 400, qr/Specify/);
    refused($app, 'invoke', { id => 'rpc:nope' }, 404, qr/Unknown admin action 'rpc:nope'/);
    refused($app, 'invoke', { id => ['x'] }, 422, qr/"id"/);
    refused($app, 'invoke', { id => 'endpoint:GET:/api/kpis', args => 'text' }, 422, qr/"args"/);
    refused($app, 'invoke', '{"id":', 400, qr/JSON/i);
    refused($app, 'invoke', '[1]', 400, qr/object/i);
    my $e = refused($app, 'invoke', { id => 'admin_rpc:create_user', args => { name => 'x' } }, 422, qr/./);
    is(ref $e->{errors}{name}, 'ARRAY', "a form's errors, each a list");
    $e = refused($app, 'invoke', { id => 'admin_rpc:coded', args => { id => 7 } }, 409, qr/Not now/);
    is_deeply($e->{data}, { id => 7 }, "an error's own data");
    refused($app, 'invoke', { id => 'admin_rpc:coded', args => { id => 'seven' } }, 400, qr/id must be/);
    refused($app, 'invoke', { id => 'admin_rpc:coded', args => { id => 1 } }, 429, qr/./);
    refused($app, 'invoke', { id => 'admin_rpc:research' }, 500, qr/it broke at 3 o'clock/);
    refused($app, 'nope', undef, 404, qr/Unknown/);
    my $res = ask($app, 'GET', '/_lyn/admin/nope');
    is($res->{status}, 404, 'an address it does not have');
    is(ask($app, 'POST', '/_lyn/admin')->{status}, 405, 'the page is for reading');
    is(ask($app, 'POST', '/_lyn/admin/login')->{status}, 405, 'the login page too');
    is(ask($app, 'HEAD', "/_lyn/admin$_")->{status}, 200, "HEAD $_") for '', '/login';
};

subtest 'an error says nothing about the server outside development' => sub {
    clear();
    my $app = Lyn::Http::App->from_dir(app_dir(%FILES), dev => 0);
    $app->admin(guard => sub ($req) { return 1 });
    my ($status, $r);
    my (undef, undef, $warned) = quietly(sub { ($status, $r) = admin($app, 'invoke', { id => 'admin_rpc:research' }) });
    is_deeply([ $status, $r->{error} ], [ 500, 'Internal Server Error' ], 'the text stays on the server');
    ok((!grep { $_->{fn} eq 'admin_list_things' } @{ admin($app, 'schema')->{items} }) == 0, 'conventions are looked for there too');
};

subtest 'rbac: roles, groups, permissions' => sub {
    my ($app) = with_users();
    my (undef, undef, $maya) = quick($app);
    my @as = (headers => $maya);
    my $r = right($app, 'rbac', undef, @as);
    is($r->{dbAvailable}, $T, 'kept in the database');
    is_deeply([ map { $_->{id} } @{ $r->{users} } ], [ '1', '2', '3' ], 'the accounts');
    is($r->{users}[2]{name}, 'Олу </script>', 'names as they are');
    my ($home) = grep { $_->{key} eq 'pages.home' } @{ $r->{permissions} };
    is($home->{label}, 'Open the home page', 'found in the pages');
    is_deeply([ @{ $home->{sources}[0] }{qw(component file line)} ], [ 'Home', 'ui/pages/index.lynp', 2 ], 'with where');
    my ($edit) = grep { $_->{key} eq 'home.edit' } @{ $r->{permissions} };
    is_deeply([ $edit->{label}, $edit->{sources}[0]{component} ], [ "Home \x{2014} Edit", 'Home' ], 'one asked for inside a page');

    my $p = right($app, 'rbac/permissions', { key => 'Report.View', label => 'Отчёт "x"', category => '', description => "a\nb" }, @as);
    is($p->{permission}{key} // '', 'report.view', 'a permission of ones own') or diag explain $p;
    is($p->{permission}{label} // '', 'Отчёт "x"', 'with its name');
    refused($app, 'rbac/permissions', { key => $_ }, 422, qr/permission key/i, @as) for '', 'отчёт.view', "a\0b", 'a b', '</script>';
    refused($app, 'rbac/permissions', { key => { a => 1 } }, 422, qr/"key"/, @as);

    my $role = right($app, 'rbac/roles', { name => 'Редактор "A"', description => '', permissions => [ 'pages.home', 'report.view' ] }, @as)->{role};
    is_deeply([ sort @{ $role->{permissions} } ], [ 'pages.home', 'report.view' ], 'a role');
    $role = right($app, 'rbac/roles', { id => $role->{id}, name => 'Editor', description => 'x', permissions => ['pages.home'] }, @as)->{role};
    is_deeply([ @$role{qw(name permissionCount)} ], [ 'Editor', 1 ], 'changed');
    is(right($app, 'rbac/roles', { id => "$role->{id}", name => 'Editor', permissions => ['pages.home'] }, @as)->{role}{id}, $role->{id}, 'an id as text is the same role');
    my $slug = right($app, 'rbac/roles', { name => 'With slug', slug => 'own-slug', permissions => [] }, @as)->{role};
    is($slug->{slug}, 'own_slug', 'a slug of ones own');
    refused($app, 'rbac/roles', { name => 'Other', slug => 'own-slug', permissions => [] }, 422, qr/./, @as);
    refused($app, 'rbac/roles', { name => '', permissions => [] }, 422, qr/./, @as);
    refused($app, 'rbac/roles', { name => 'x', permissions => 'pages.home' }, 422, qr/"permissions"/, @as);
    refused($app, 'rbac/roles', { name => 'x', permissions => [ ['a'] ] }, 422, qr/"permissions"/, @as);
    refused($app, 'rbac/roles', { id => 999, name => 'x', permissions => [] }, 422, qr/not found/, @as);
    refused($app, 'rbac/roles', { id => 'abc', name => 'x', permissions => [] }, 422, qr/"id"/, @as);

    my $group = right($app, 'rbac/groups', { name => 'Staff', description => '', roleIds => [ $role->{id} ], memberIds => [ '2', '2' ] }, @as)->{group};
    is_deeply([ @$group{qw(memberCount effectivePermissions)} ], [ 1, ['pages.home'] ], 'a group, each member once');
    $group = right($app, 'rbac/groups', { id => $group->{id}, name => 'Staff', roleIds => [ "$role->{id}" ], memberIds => [ 2, 3 ] }, @as)->{group};
    is($group->{memberCount}, 2, 'changed');
    refused($app, 'rbac/groups', { name => 'x', roleIds => [999], memberIds => [] }, 422, qr/Role #999 not found/, @as);
    refused($app, 'rbac/groups', { name => 'x', roleIds => ['abc'], memberIds => [] }, 422, qr/"roleIds"/, @as);
    refused($app, 'rbac/groups', { name => 'x', roleIds => [], memberIds => { a => 1 } }, 422, qr/"memberIds"/, @as);
    refused($app, 'rbac/groups', { id => 999, name => 'x', roleIds => [], memberIds => [] }, 422, qr/not found/, @as);

    my $i = right($app, 'rbac/inspect?userId=2&check=pages.home', undef, @as);
    is_deeply([ $i->{user}{name}, $i->{check} ], [ 'Sam', { key => 'pages.home', allowed => $T } ], 'what somebody may do');
    ok(!exists $i->{user}{api_token} && !exists $i->{user}{password}, 'only who it is');
    is(right($app, 'rbac/inspect?userId=2&check=other', undef, @as)->{check}{allowed}, $F, 'and may not');
    refused($app, 'rbac/inspect', undef, 400, qr/userId/, @as);
    refused($app, "rbac/inspect?userId=$_", undef, 404, qr/No user/, @as) for 999, '007', 'x%27y', '99999999999999999999';

    is(right($app, "rbac/groups?id=$group->{id}", undef, @as, method => 'DELETE')->{deleted}, $T, 'a group taken away, named in the address');
    is(right($app, 'rbac/groups', { id => $group->{id} }, @as, method => 'DELETE')->{deleted}, $F, 'twice: nothing to do');
    is(right($app, 'rbac/roles', { id => $role->{id} }, @as, method => 'DELETE')->{deleted}, $T, 'a role');
    is(right($app, 'rbac/permissions', { key => 'report.view' }, @as, method => 'DELETE')->{deleted}, $T, 'a permission');
    is(right($app, 'rbac/permissions?key=nope', undef, @as, method => 'DELETE')->{deleted}, $F, 'one that is not there');
    refused($app, $_, {}, 400, qr/required/, @as, method => 'DELETE') for qw(rbac/permissions rbac/roles rbac/groups);
    refused($app, $_, undef, 405, qr/Method/, @as, method => 'PUT') for qw(rbac rbac/permissions rbac/roles rbac/groups rbac/inspect);

    # An account that is not an administrator, but holds admin.rbac, hands out only what it holds
    clear();
    ($app) = with_users(ability => 'console');
    Lyn::Permissions->ensure_tables;
    my $clerk = Lyn::Permissions->create_role('Clerk', permissions => [ 'console', 'admin.rbac', 'pages.home' ]);
    Lyn::Permissions->create_user_group('Clerks', role_ids => [ $clerk->{id} ], member_ids => ['2']);
    my ($in, undef, $sam) = sign_in($app, 'sam@example.com', 's3cret-pass');
    is($in, 200, 'Sam signs in');
    @as = (headers => $sam);
    right($app, 'rbac', undef, @as);
    is(right($app, 'rbac/roles', { name => 'Reader', permissions => ['pages.home'] }, @as)->{role}{name}, 'Reader', 'what he holds');
    refused($app, 'rbac/roles', { name => 'Boss', permissions => ['*'] }, 403, qr/you don't have '\*'/, @as);
    refused($app, 'rbac/permissions', { key => 'other.key' }, 403, qr/other\.key/, @as);
    my $boss = Lyn::Permissions->create_role('Boss', permissions => ['*']);
    refused($app, 'rbac/groups', { name => 'Mine', roleIds => [ $boss->{id} ], memberIds => ['2'] }, 403, qr/administrator/, @as);
    refused($app, 'rbac/roles', { id => $boss->{id} }, 403, qr/administrator/, @as, method => 'DELETE');
    my $bosses = Lyn::Permissions->create_user_group('Bosses', role_ids => [ $boss->{id} ], member_ids => ['1']);
    refused($app, 'rbac/groups', { id => $bosses->{id} }, 403, qr/administrator/, @as, method => 'DELETE');
    refused($app, 'rbac/permissions?key=other.key', undef, 403, qr/other\.key/, @as, method => 'DELETE');
    my $s = admin($app, 'schema', undef, @as);
    ok(!(grep { $_->{fn} eq 'create_user' } @{ $s->{items} }), 'and sees only the actions that are for him');
    refused($app, 'invoke', { id => 'admin_rpc:create_user', args => { name => 'Al' } }, 403, qr/Forbidden/, @as);
};

subtest 'rbac without a database' => sub {
    my ($app) = fresh('lyn.json' => '{"name": "A"}');
    my $r = right($app, 'rbac');
    is_deeply([ $r->{dbAvailable}, $r->{roles}, $r->{users} ], [ $F, [], [] ], 'nothing is kept');
    ok(scalar @{ $r->{permissions} }, 'what the app asks for is still listed');
    is(right($app, 'rbac/roles', { name => 'x', permissions => [] })->{role}{name}, 'x', 'a role is kept in memory, as the page says');
    refused($app, 'rbac/inspect?userId=5', undef, 404, qr/No user/);
};

subtest 'who may call it' => sub {
    my ($app) = fresh();
    refused($app, 'schema', undef, 403, qr/X-Lyn-Admin/, headers => { 'X-Lyn-Admin' => undef });
    refused($app, 'login', {}, 403, qr/X-Lyn-Admin/, headers => { 'X-Lyn-Admin' => '2' });
    refused($app, $_, $_ eq 'schema' ? undef : {}, 403, qr/Cross-site/, headers => { 'Sec-Fetch-Site' => 'cross-site' }) for qw(schema login dev-login logout);
    refused($app, 'schema', undef, 403, qr/Cross-site/, headers => { 'Sec-Fetch-Site' => $_ }) for 'same-site', "\xff", '';
    for my $origin ('http://evil.test', 'http://localhost:9', 'junk', "http://localhost:8080\0", "\xff") {
        refused($app, 'schema', undef, 403, qr/Cross-origin/, headers => { Origin => $origin });
    }
    is(scalar(admin($app, 'schema', undef, headers => { Origin => 'http://localhost:8080' }))->{ok}, $T, 'its own page');
    is(scalar(admin($app, 'schema', undef, headers => { Origin => 'http://localhost', Host => 'localhost' }))->{ok}, $T, 'on the usual port');
    refused($app, 'schema', undef, 403, qr/Host 'evil\.test'/, headers => { Host => 'evil.test' });
    refused($app, 'schema', undef, 403, qr/localhost/, peer => '192.168.1.20');
    is(ask($app, 'GET', '/_lyn/admin/login', peer => '192.168.1.20')->{status}, 403, 'not even the login page from elsewhere');

    # A guard says who; only 1 (or true) is yes
    for my $case ([ 1, 200 ], [ $T, 200 ], [ 0, 403 ], [ undef, 403 ], [ { id => 1 }, 403 ], [ [1], 403 ], [ 'yes', 403 ], [ 2, 403 ], [ $F, 403 ]) {
        my ($answer, $status) = @$case;
        clear();
        my $guarded = app_in(app_dir(%FILES), guard => sub ($req) { return $answer });
        my ($got) = admin($guarded, 'schema', undef, peer => '203.0.113.9');
        is($got, $status, 'a guard that returns ' . (JSON::PP->new->allow_nonref->canonical->encode($answer)));
    }
    clear();
    my $guarded = app_in(app_dir(%FILES), guard => sub ($req) { return () });
    is((admin($guarded, 'schema'))[0], 403, 'a guard that returns nothing');
    my $page = ask($guarded, 'GET', '/_lyn/admin');
    is($page->{status}, 403, 'the page too');
    like($page->{body}, qr/rejected by the configured admin guard/, 'says so');
    clear();
    $guarded = app_in(app_dir(%FILES), guard => sub ($req) { die "secret /etc/passwd\n" });
    my $res;
    quietly(sub { $res = eval { ask($guarded, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => 1 }) } });
    ok(!$res || $res->{status} >= 400, 'a guard that dies lets nobody in');

    is_deeply([ Lyn::Http::App->from_dir(app_dir(%FILES), dev => 0)->to_psgi->({ REQUEST_METHOD => 'GET', PATH_INFO => '/_lyn/admin', QUERY_STRING => '', REMOTE_ADDR => '127.0.0.1', HTTP_HOST => 'localhost' })->[0] ], [404],
        'in production it is not there unless the app says who may come in');
};

subtest 'signing in with an account' => sub {
    my ($app) = with_users();
    my ($status, $data, $s) = sign_in($app, 'maya@example.com', 's3cret-pass');
    is($status, 200, 'an administrator') or diag explain $data;
    is_deeply($data, { ok => $T, user => { id => 1, name => 'Maya', email => 'maya@example.com', role => 'admin' } }, 'who it is');
    my $schema = right($app, 'schema', undef, headers => $s);
    is_deeply([ @$schema{qw(loggedIn loginAvailable)}, $schema->{user}{name} ], [ $T, $T, 'Maya' ], 'signed in');
    is_deeply([ (sign_in($app, 'sam@example.com', 's3cret-pass'))[ 0, 1 ] ], [ 403, { ok => $F, error => 'This account is not an administrator.' } ], 'a member is not');
    is((sign_in($app, 'maya@example.com', $_))[0], 401, 'a wrong password') for 'nope', 's3cret-pass ', 'ы' x 40;
    is((sign_in($app, 'who@example.com', 's3cret-pass'))[0], 401, 'nobody');
    refused($app, 'login', $_, 422, qr/./) for {}, { email => 'a' }, { email => '', password => 'x' }, { email => ['a'], password => 'x' }, { email => 'a', password => { x => 1 } };
    Lyn::AdminPanel->reset_rate_limits;
    refused($app, 'login', '{', 400, qr/JSON/i);
    refused($app, 'login', { email => 'x' x 70_000, password => 'y' }, 413, qr/large/);
    refused($app, 'login', undef, 405, qr/Method/);
    refused($app, 'logout', undef, 405, qr/Method/);
    refused($app, 'dev-login', undef, 405, qr/Method/);
    refused($app, 'schema', undef, 401, qr/Unauthenticated/);
    my $page = ask($app, 'GET', '/_lyn/admin');
    is($page->{status}, 200, 'without a session the page is the login page');
    like($page->{body}, qr/name="password"|id="password"|type="password"/, 'with its form');

    # The session is over when it was tampered with, too old, or its account isn't what it was
    Lyn::AdminPanel->reset_rate_limits;
    my $works = sub ($cookie = $s) { return (admin($app, 'schema', undef, headers => $cookie))[0] };
    is($works->(), 200, 'it works');
    my $text = $s->{Cookie};
    is($works->({ Cookie => $_ }), 401, 'tampered') for $text =~ s/(.)\z/$1 eq 'A' ? 'B' : 'A'/er, substr($text, 0, -5), $text =~ s/=.*/=/r, $text . 'x', "$text\0";
    my ($token) = $text =~ /=(.*)/;
    is($works->({ Cookie => 'lyn_session=' . $token }), 401, 'its token as a session of the app');
    my $old = Lyn::Auth->encode_session({ id => 1, role => 'admin', _src => 'app', _lyn_admin => 1 }, purpose => 'lyn.admin', ttl => -10);
    is($works->({ Cookie => ($text =~ s/=.*//r) . "=$old" }), 401, 'expired');
    for my $change (
        [ 'demoted', sub { Lyn::Db->table('users')->where('id', 1)->update({ role => 'member' }) }, 403 ],
        [ 'deleted', sub { Lyn::Db->table('users')->where('id', 1)->delete_rows }, 401 ],
        [ 'with a new password', sub { Lyn::Db->table('users')->where('id', 1)->update({ password => 'other' }) }, 401 ],
    ) {
        my ($what, $do, $then) = @$change;
        Lyn::Db->table('users')->where('id', 1)->delete_rows;
        add_maya();
        Lyn::Auth->clear_cache;
        my (undef, undef, $signed) = sign_in($app, 'maya@example.com', 's3cret-pass');
        is($works->($signed), 200, 'signed in');
        $do->();
        is($works->($signed), $then, "over: $what");
    }

    # Signing out ends it on the server too
    Lyn::Db->table('users')->where('id', 1)->delete_rows;
    add_maya();
    (undef, undef, my $signed) = sign_in($app, 'maya@example.com', 's3cret-pass');
    my ($out, undef, $res) = admin($app, 'logout', {}, headers => $signed);
    is($out, 200, 'signed out');
    like($res->{headers}{'set-cookie'}, qr/Max-Age=0|1970/i, 'the cookie goes');
    is($works->($signed), 401, 'and a copy of it is worth nothing');
    is((admin($app, 'logout', {}))[0], 200, 'twice does no harm');
};

subtest 'guessing' => sub {
    my ($app) = with_users();
    my @statuses = map { (sign_in($app, 'maya@example.com', "guess $_", peer => '127.0.0.1'))[0] } 1 .. 12;
    is($statuses[0], 401, 'a wrong password');
    is($statuses[-1], 429, 'too many of them');
    my ($status, $data, $res) = admin($app, 'login', { email => 'maya@example.com', password => 's3cret-pass' });
    is($status, 429, 'also for the right one');
    like($res->{headers}{'retry-after'}, qr/\A[1-9]\d*\z/, 'says how long');
};

subtest 'the quick sign-in' => sub {
    my ($app, $dir) = with_users();
    my @accounts = @{ login_data(ask($app, 'GET', '/_lyn/admin'))->{devAccounts} };
    is_deeply(\@accounts, [ { id => 1, name => 'Maya', email => 'maya@example.com', role => 'admin' }, { id => 3, name => 'Олу </script>', email => 'olu@example.com', role => 'Owner' } ],
        'the login page lists the administrators, without their secrets') or diag explain \@accounts;
    my ($status, $data, $s) = quick($app);
    is_deeply([ $status, $data->{user}{name} ], [ 200, 'Maya' ], 'signs in');
    is((quick($app, '1'))[0], 200, 'an id as text is the same account');
    is((quick($app, $_))[0], 403, "not $_") for 2, 999, '01', '1 ';
    refused($app, 'dev-login', $_, 422, qr/./) for {}, { id => undef }, { id => '' }, { id => [1] }, { id => { a => 1 } }, { id => $T };
    refused($app, 'dev-login', $_, 400, qr/./) for '{', '[]', '"1"', 'null';
    refused($app, 'dev-login', '', 422, qr/./);

    my %attack = ('X-Forwarded-For' => '203.0.113.9', 'X-Forwarded-Proto' => 'https');
    refused($app, 'dev-login', { id => 1 }, 403, qr/./, headers => \%attack);
    refused($app, 'dev-login', { id => 1 }, 403, qr/./, peer => '192.168.1.20');
    refused($app, 'dev-login', { id => 1 }, 403, qr/./, peer => '192.168.1.20', headers => { 'X-Forwarded-For' => '127.0.0.1' });
    refused($app, 'dev-login', { id => 1 }, 403, qr/./, headers => { Host => $_ })
        for 'evil.ngrok.app', '192.168.1.20:8080', '10.0.0.1', '0.0.0.0', '[fe80::1]', '[::]', 'localhost.evil.com', '127.0.0.1.nip.io', "localhost\0.evil.com", "a\0.localhost", "\xff.localhost", "localhost\xff";
    {
        local $ENV{LYN_ADMIN_HOSTS} = 'myapp.test, evil.ngrok.app';
        refused($app, 'dev-login', { id => 1 }, 403, qr/only available on localhost/, headers => { Host => $_ }) for 'myapp.test', 'evil.ngrok.app';
        my $told = sub (%h) { return login_data(ask($app, 'GET', '/_lyn/admin/login', headers => \%h)) };
        is_deeply($told->(Host => 'myapp.test'), { studioUrl => '/_lyn/studio', devAccounts => [], openAtLocalhost => $T }, 'accounts are listed only where they can be used, and the developer is told where that is');
        ok(!exists $told->(Host => 'myapp.test', %attack)->{openAtLocalhost}, 'nobody else is');
        ok(!exists $told->()->{openAtLocalhost}, 'nor at localhost');
        is((sign_in($app, 'maya@example.com', 's3cret-pass', headers => { Host => 'myapp.test' }))[0], 200, 'a password works at that name');
    }
    for my $host ('localhost', 'LOCALHOST:8080', 'myapp.localhost:3000', '127.0.0.1', '127.1.2.3:80', '[::1]:8080', '[::1]', undef) {
        is((quick($app, 1, headers => { Host => $host }))[0], 200, 'at ' . ($host // 'no Host'));
    }
    is((quick($app, 1, peer => $_))[0], 200, "from $_") for '127.8.8.8', '::1', '::ffff:127.0.0.1';

    # Its session lasts as long as what let it in
    my $works = sub (%o) { return (admin($app, 'schema', undef, %o, headers => { %$s, %{ $o{headers} // {} } }))[0] };
    ($status, $data, $s) = quick($app);    # (the sign-in with a password made its hash anew)
    is($works->(), 200, 'it works');
    is($works->(headers => \%attack), 403, "a tunnel's visitor can't use a copy of it");
    is($works->(peer => '192.168.1.20'), 403, 'nor one in the network');
    { local $ENV{LYN_ADMIN_PASSWORD} = 'a-real-password'; is($works->(), 401, 'over once a password is configured') }
    { local $ENV{APP_ENV} = 'production'; isnt($works->(), 200, 'and in production') }
    my %maya = %{ Lyn::Db->table('users')->where('id', 1)->first };
    for my $change (
        [ 'demoted', sub { Lyn::Db->table('users')->where('id', 1)->update({ role => 'member' }) } ],
        [ 'another admin role', sub { Lyn::Db->table('users')->where('id', 1)->update({ role => 'owner' }) } ],
        [ 'a new password', sub { Lyn::Db->table('users')->where('id', 1)->update({ password => 'other' }) } ],
        [ 'deleted', sub { Lyn::Db->table('users')->where('id', 1)->delete_rows } ],
    ) {
        $change->[1]->();
        is($works->(), 401, "over: $change->[0]");
        Lyn::Db->table('users')->where('id', 1)->delete_rows;
        Lyn::Db->table('users')->insert(\%maya);
        is($works->(), 200, '(and it was that)');
    }
    my $unmarked = Lyn::Auth->encode_session({ id => 1, name => 'Maya', role => 'admin', _lyn_admin => 1 }, purpose => 'lyn.admin');
    is((admin($app, 'schema', undef, headers => { Cookie => ($s->{Cookie} =~ s/=.*//r) . "=$unmarked" }))[0], 401, 'a session from before they were marked is over');

    # Accounts that are not in the users table
    Lyn::Auth->configure(accounts_resolver => sub { return [ { id => 'ext-7', name => 'Ext', role => 'owner' }, 'junk', { id => 'ext-8', role => 'member' } ] });
    ($status, $data, $s) = quick($app, 'ext-7');
    is($status, 200, 'an account of the app') or diag explain $data;
    is($works->(), 200, 'stays');
    is((quick($app, 'ext-8'))[0], 403, 'not a member');

    # Something else decides who may come in
    for my $case (
        [ 'a password', sub { $ENV{LYN_ADMIN_PASSWORD} = 'a-real-password' } ],
        [ "a password's hash", sub { $ENV{LYN_ADMIN_PASSWORD_HASH} = $HASH } ],
        [ 'production', sub { $ENV{APP_ENV} = 'production' } ],
        [ 'an ability', undef, ability => 'admin' ],
        [ 'an authenticator', undef, authenticate => sub ($user, $password, $req) { return } ],
        [ 'a guard', undef, guard => sub ($req) { return 1 } ],
    ) {
        my ($what, $set, %o) = @$case;
        ($app) = with_users(%o);
        $set->() if $set;
        my ($got) = quick($app);
        ok($got == 403 || $got == 404, "$what turns it off: $got");
        unlike(ask($app, 'GET', '/_lyn/admin/login')->{body}, qr/maya\@example\.com/, "$what: no accounts are listed");
    }
};

subtest 'a password from the environment' => sub {
    my ($app) = with_users();
    $ENV{LYN_ADMIN_PASSWORD} = 'a-real-password';
    my ($status, $data, $s) = sign_in($app, 'admin', 'a-real-password');
    is_deeply([ $status, $data->{user}{role} ], [ 200, 'admin' ], 'signs in');
    is(right($app, 'schema', undef, headers => $s)->{mode}, 'guarded', 'guarded');
    is((admin($app, 'rbac', undef, headers => $s))[0], 200, 'and manages who may do what');
    is((sign_in($app, 'admin', 'a-real-passwore'))[0], 401, 'a wrong one');
    is((sign_in($app, 'maya@example.com', 's3cret-pass'))[0], 401, 'accounts are not asked then');
    refused($app, 'schema', undef, 403, qr/Host/, headers => { %$s, Host => 'rebound.example.com' });
    is((admin($app, 'schema', undef, headers => { %$s, Host => '192.168.1.20:8080' }, peer => '192.168.1.30'))[0], 200, 'from the network, by address');
    { local $ENV{LYN_ADMIN_HOSTS} = 'myapp.test'; is((admin($app, 'schema', undef, headers => { %$s, Host => 'myapp.test' }))[0], 200, 'by a name that is allowed'); }
    $ENV{LYN_ADMIN_PASSWORD} = 'another';
    refused($app, 'schema', undef, 401, qr/./, headers => $s);
    delete $ENV{LYN_ADMIN_PASSWORD};
    @ENV{qw(LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL)} = ($HASH, 'Boss@example.com');
    is((sign_in($app, 'boss@EXAMPLE.com', 's3cret-pass'))[0], 200, 'or its hash, with a name of ones own');

    # On a server the site is reached by its own name
    clear();
    my $dir = app_dir(%FILES);
    $ENV{APP_ENV} = 'production';
    $ENV{LYN_ADMIN_PASSWORD} = 'a-real-password';
    $app = Lyn::Http::App->from_dir($dir);
    $app->admin;
    my @from = (peer => '203.0.113.9', headers => { Host => 'admin.acme.com' });
    is(ask($app, 'GET', '/_lyn/admin/login', @from)->{status}, 200, 'in production the name is free');
    is((sign_in($app, 'admin', 'a-real-password', @from))[0], 200, 'and the password signs in');
    $ENV{LYN_ADMIN_HOSTS} = 'admin.acme.com';
    is(ask($app, 'GET', '/_lyn/admin/login', @from)->{status}, 200, 'a listed name');
    is(ask($app, 'GET', '/_lyn/admin/login', peer => '203.0.113.9', headers => { Host => 'other.acme.com' })->{status}, 403, 'with names given, only those');
};

subtest "the app's own authenticator" => sub {
    my ($app) = with_users(authenticate => sub ($user, $password, $req) { return $password eq 'pw' ? ($user eq 'plain' ? 1 : { id => 'x-1', name => $user, role => 'support' }) : undef });
    my ($status, $data, $s) = sign_in($app, 'ops', 'pw');
    is_deeply([ $status, $data->{user}{id} ], [ 200, 'x-1' ], 'signs in');
    is((admin($app, 'schema', undef, headers => $s))[0], 200, 'and stays');
    is((admin($app, 'rbac', undef, headers => $s))[0], 200, 'with every right');
    is((sign_in($app, 'plain', 'pw'))[1]{user}{role}, 'admin', 'a plain yes is an administrator');
    is((sign_in($app, 'ops', 'no'))[0], 401, 'a wrong password');
    Lyn::Auth->revoke_user_sessions('x-1');
    is((admin($app, 'schema', undef, headers => $s))[0], 401, 'until the app ends it');

    ($app) = with_users(ability => 'console.open', authenticate => sub ($user, $password, $req) { return { id => 'x-2', name => $user, role => 'support' } });
    is_deeply([ (sign_in($app, 'ops', 'pw'))[0], (sign_in($app, 'ops', 'pw'))[1]{error} ], [ 403, "Account does not have the required 'console.open' permission." ], 'an ability narrows it down');
    Lyn::Auth->define_gate('console.open', sub ($user, @) { return $user->{id} eq 'x-2' });
    ($status, undef, $s) = sign_in($app, 'ops', 'pw');
    is($status, 200, 'and lets in who has it');
    is((admin($app, 'schema', undef, headers => $s))[0], 200, 'to the console');
    refused($app, 'rbac', undef, 403, qr/administrator/, headers => $s);
};

subtest 'nothing to sign in with' => sub {
    my ($app) = fresh('lyn.json' => '{"name": "A"}');
    refused($app, 'login', { email => 'a', password => 'b' }, 400, qr/No authentication backend/);
    is((admin($app, 'dev-login', { id => 1 }))[0], 403, 'and no account to pick');
};

clear();
done_testing;
