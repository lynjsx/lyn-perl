use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);

use Lyn::Db;
use Lyn::Permissions;

{
    package CovPermUser;
    sub new  { my ($c, $id, $role) = @_; bless [ $id, $role ], $c }
    sub id   { $_[0]->[0] }
    sub role { $_[0]->[1] }
}

# ---------------------------------------------------------------------------
# 1. define, defined_permissions, resolve_using, grant override, blessed user
# ---------------------------------------------------------------------------
subtest 'define forms, resolver, grant override, direct & blessed users' => sub {
    Lyn::Db->reset;
    Lyn::Permissions->reset;

    # Hashref form + positional form + single-word General category
    Lyn::Permissions->define('orders.read', { label => 'Read Orders', category => 'Orders', description => 'View orders' });
    Lyn::Permissions->define('simple', 'Simple Perm', '', 'A general perm');
    my $defs = Lyn::Permissions->defined_permissions;
    is($defs->{'orders.read'}{label}, 'Read Orders', 'define hashref form');
    is($defs->{'simple'}{description}, 'A general perm', 'define positional form');

    # The subs of a file, whatever the comments and defaults of their heads hold
    is_deeply(Lyn::Permissions::_map_sub_line_ranges(<<'P'), [ map { +{ name => $_->[0], line => $_->[1] } } [ A => 1 ], [ B => 2 ], [ C => 7 ], [ d => 9 ], [ e => 10 ] ], '_map_sub_line_ranges');
sub A { 1 }
sub B(
    $n = int(7.5), # it's the size (really
    $t = 'a)',
) {
}
sub C() # it's the end {
{ 1 }
    sub d ($x = {}) { my $f = sub { 2 }; }
sub e { } # sub f {
# sub g {
P
    # _enclosing_sub_at_line early exit
    is(Lyn::Permissions::_enclosing_sub_at_line([ { name => 'a', line => 1 }, { name => 'b', line => 20 } ], 5), 'a', '_enclosing_sub_at_line stops early');

    # resolve_using custom callback
    Lyn::Permissions->resolve_using(sub ($u) { return $u && $u->{vip} ? ['vip.access'] : [] });
    is_deeply(Lyn::Permissions::effective_permissions({ vip => 1 }), ['vip.access'], 'resolve_using overrides effective_permissions');
    Lyn::Permissions->resolve_using(undef);

    # grant override
    Lyn::Permissions->grant(['override.only']);
    is_deeply(Lyn::Permissions::effective_permissions({ id => 1 }), ['override.only'], 'grant override returned');
    Lyn::Permissions->grant(undef);

    # Hash user with direct permissions array
    my $eff = Lyn::Permissions::effective_permissions({ id => 9, permissions => ['direct.read', undef, 'DIRECT.WRITE'] });
    is_deeply($eff, ['direct.read', 'direct.write'], 'hash user permissions array normalized');

    # Blessed non-hash user object
    my $r = Lyn::Permissions->create_role({ name => 'Editor', slug => 'editor', description => 'Edits', permissions => ['docs.edit'] });
    my $bu = CovPermUser->new(77, 'editor');
    ok(Lyn::Permissions::allowed('docs.edit', $bu), 'blessed user resolved by role method');
    Lyn::Permissions->set_user_roles(77, [ $r->{id} ]);
    my $insp = Lyn::Permissions->inspect_user(77);
    ok($insp && ref($insp->{roles}) eq 'ARRAY', 'memory inspect_user includes direct assignment');
    Lyn::Permissions->reset;
};

# ---------------------------------------------------------------------------
# 2. In-memory mode full CRUD: permissions, roles, groups, user_roles, catalog
# ---------------------------------------------------------------------------
subtest 'In-memory CRUD: permissions, roles, groups, user_roles, catalog' => sub {
    Lyn::Db->reset;
    Lyn::Permissions->reset;

    # save_custom_permission: hashref form, positional form, invalid key
    Lyn::Permissions->save_custom_permission('mem.one', { label => 'Mem One', group => 'Mem', description => 'First' });
    Lyn::Permissions->save_custom_permission('mem.two', 'Mem Two', 'Mem', 'Second');
    eval { Lyn::Permissions->save_custom_permission('INVALID KEY!!', 'Bad') };
    like($@, qr/Invalid permission key/, 'invalid permission key dies');

    # Define without description, then custom perm adds description + isCustom in discover_in_project
    Lyn::Permissions->define('mem.one', 'Mem One', 'Mem', '');
    my $cat = Lyn::Permissions->discover_in_project(undef);
    my ($m1) = grep { $_->{key} eq 'mem.one' } @$cat;
    ok($m1 && $m1->{isCustom}, 'memory discover_in_project includes custom permission with isCustom');
    is($m1->{description}, 'First', 'memory discover_in_project fills missing description from custom permission');

    # create_role: hashref, ($name, hashref), positional, duplicate slug
    my $r1 = Lyn::Permissions->create_role({ name => 'Alpha', slug => 'alpha', description => 'A', permissions => ['mem.one'], is_system => 0 });
    my $r2 = Lyn::Permissions->create_role('Beta', { slug => 'beta', description => 'B', permissions => ['mem.two'] });
    my $r3 = Lyn::Permissions->create_role('Gamma', 'gamma', 'G', ['mem.one'], 0);
    is($r1->{slug}, 'alpha', 'create_role hashref');
    is($r2->{slug}, 'beta',  'create_role ($name, hashref)');
    is($r3->{slug}, 'gamma', 'create_role positional');

    eval { Lyn::Permissions->create_role({ name => 'Dup', slug => 'alpha' }) };
    like($@, qr/already exists/, 'memory create_role duplicate slug dies');
    is(Lyn::Permissions->get_role(99999), undef, 'memory get_role missing returns undef');

    # update_role: all 3 arg forms + slug update + clash + missing
    my $u1 = Lyn::Permissions->update_role($r1->{id}, { name => 'Alpha2', slug => 'alpha2', description => 'A2', permissions => ['mem.one', 'mem.two'] });
    is($u1->{slug}, 'alpha2', 'memory update_role hashref form');
    my $u2 = Lyn::Permissions->update_role($r2->{id}, name => 'Beta2', description => 'B2', permissions => ['mem.two'], slug => 'beta2');
    is($u2->{slug}, 'beta2', 'memory update_role kv form');
    my $u3 = Lyn::Permissions->update_role($r3->{id}, 'Gamma2', 'G2', ['mem.one'], 'gamma2');
    is($u3->{slug}, 'gamma2', 'memory update_role positional form');

    eval { Lyn::Permissions->update_role($r1->{id}, { name => 'X', slug => 'beta2' }) };
    like($@, qr/already in use/, 'memory update_role slug clash dies');
    eval { Lyn::Permissions->update_role(99999, { name => 'Missing' }) };
    like($@, qr/not found/, 'memory update_role missing dies');

    # set_role_permissions in memory
    Lyn::Permissions->set_role_permissions($r1->{id}, ['mem.one']);
    is_deeply(Lyn::Permissions->get_role($r1->{id})->{permissions}, ['mem.one'], 'memory set_role_permissions');

    # create_user_group: all 3 arg forms + duplicate slug + missing
    my $g1 = Lyn::Permissions->create_user_group({ name => 'Ops', slug => 'ops', description => 'O', role_ids => [$r1->{id}], member_ids => ['u1'] });
    my $g2 = Lyn::Permissions->create_user_group('QA', { slug => 'qa', description => 'Q', role_ids => [$r2->{id}], member_ids => ['u2'] });
    my $g3 = Lyn::Permissions->create_user_group('Dev', 'dev', 'D', [$r3->{id}], ['u3']);
    is($g1->{slug}, 'ops', 'memory create_user_group hashref');
    is($g2->{slug}, 'qa',  'memory create_user_group ($name, hashref)');
    is($g3->{slug}, 'dev', 'memory create_user_group positional');

    eval { Lyn::Permissions->create_user_group({ name => 'Dup', slug => 'ops' }) };
    like($@, qr/already exists/, 'memory create_user_group duplicate slug dies');
    is(Lyn::Permissions->get_user_group(99999), undef, 'memory get_user_group missing returns undef');

    # update_user_group: all 3 arg forms + slug update + clash + missing
    my $ug1 = Lyn::Permissions->update_user_group($g1->{id}, { name => 'Ops2', slug => 'ops2', description => 'O2', role_ids => [$r1->{id}], member_ids => ['u1', 'u9'] });
    is($ug1->{slug}, 'ops2', 'memory update_user_group hashref');
    my $ug2 = Lyn::Permissions->update_user_group($g2->{id}, name => 'QA2', slug => 'qa2', description => 'Q2', role_ids => [$r2->{id}], member_ids => ['u2']);
    is($ug2->{slug}, 'qa2', 'memory update_user_group kv');
    my $ug3 = Lyn::Permissions->update_user_group($g3->{id}, 'Dev2', 'D2', [$r3->{id}], ['u3'], 'dev2');
    is($ug3->{slug}, 'dev2', 'memory update_user_group positional');

    eval { Lyn::Permissions->update_user_group($g1->{id}, { name => 'X', slug => 'qa2' }) };
    like($@, qr/already in use/, 'memory update_user_group slug clash dies');
    eval { Lyn::Permissions->update_user_group(99999, { name => 'Missing' }) };
    like($@, qr/not found/, 'memory update_user_group missing dies');

    # set_user_roles + delete_custom_permission cleaning roles + delete_role cleaning groups & user_roles
    Lyn::Permissions->set_user_roles('u1', [ $r1->{id} ]);
    Lyn::Permissions->delete_custom_permission('mem.one');
    is_deeply(Lyn::Permissions->get_role($r1->{id})->{permissions}, [], 'memory delete_custom_permission strips from roles');

    Lyn::Permissions->delete_role($r1->{id});
    is(Lyn::Permissions->get_role($r1->{id}), undef, 'memory delete_role removed role');
    is_deeply(Lyn::Permissions->get_user_group($g1->{id})->{roleIds}, [], 'memory delete_role strips from groups');
    Lyn::Permissions->reset;
};

# ---------------------------------------------------------------------------
# 3. DB-backed mode CRUD: update_permission, update_role, update_user_group, set_user_roles, catalog
# ---------------------------------------------------------------------------
subtest 'DB-backed CRUD: permissions, roles, groups, user_roles, catalog, inspect' => sub {
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Db->reset;
    Lyn::Db->connect("$dir/rbac.sqlite");
    Lyn::Permissions->reset;
    Lyn::Permissions->ensure_tables;

    # save_custom_permission insert + update existing + DB discover_in_project
    Lyn::Permissions->save_custom_permission('db.item', { label => 'V1', category => 'DB', description => 'Initial' });
    Lyn::Permissions->save_custom_permission('db.item', { label => 'V2', category => 'DB', description => 'Updated' });
    my $cat = Lyn::Permissions->discover_in_project(undef);
    my ($di) = grep { $_->{key} eq 'db.item' } @$cat;
    is($di->{label}, 'V2', 'DB save_custom_permission updates existing row and appears in discover_in_project');

    # Roles in DB: create, duplicate slug, update, slug clash, missing
    my $r1 = Lyn::Permissions->create_role({ name => 'DbOne', slug => 'db_one', permissions => ['db.item'] });
    my $r2 = Lyn::Permissions->create_role({ name => 'DbTwo', slug => 'db_two', permissions => [] });
    eval { Lyn::Permissions->create_role({ name => 'Dup', slug => 'db_one' }) };
    like($@, qr/already exists/, 'DB create_role duplicate slug dies');

    my $ur1 = Lyn::Permissions->update_role($r1->{id}, { name => 'DbOneEdit', slug => 'db_one_v2', description => 'desc', permissions => ['db.item'] });
    is($ur1->{slug}, 'db_one_v2', 'DB update_role updates slug & perms');
    eval { Lyn::Permissions->update_role($r1->{id}, { name => 'Clash', slug => 'db_two' }) };
    like($@, qr/already in use/, 'DB update_role slug clash dies');
    eval { Lyn::Permissions->update_role(99999, { name => 'NoSuch' }) };
    like($@, qr/not found/, 'DB update_role missing dies');

    # Groups in DB: create, duplicate slug, update, slug clash, missing
    my $g1 = Lyn::Permissions->create_user_group({ name => 'Grp1', slug => 'grp1', role_ids => [$r1->{id}], member_ids => ['10'] });
    my $g2 = Lyn::Permissions->create_user_group({ name => 'Grp2', slug => 'grp2' });
    eval { Lyn::Permissions->create_user_group({ name => 'Dup', slug => 'grp1' }) };
    like($@, qr/already exists/, 'DB create_user_group duplicate slug dies');

    my $ug1 = Lyn::Permissions->update_user_group($g1->{id}, { name => 'Grp1Edit', slug => 'grp1_v2', description => 'd', role_ids => [$r1->{id}], member_ids => ['10', '11'] });
    is($ug1->{slug}, 'grp1_v2', 'DB update_user_group updates slug, roles, members');
    eval { Lyn::Permissions->update_user_group($g1->{id}, { name => 'Clash', slug => 'grp2' }) };
    like($@, qr/already in use/, 'DB update_user_group slug clash dies');
    eval { Lyn::Permissions->update_user_group(99999, { name => 'NoSuch' }) };
    like($@, qr/not found/, 'DB update_user_group missing dies');

    # set_user_roles + inspect_user in DB mode
    Lyn::Permissions->set_user_roles('10', [ $r2->{id} ]);
    my $insp = Lyn::Permissions->inspect_user('10');
    my ($direct) = grep { grep { $_ eq 'direct assignment' } @{ $_->{sources} // [] } } @{ $insp->{roles} // [] };
    ok($direct, 'DB inspect_user shows direct assignment from set_user_roles');

    Lyn::Permissions->reset;
    Lyn::Db->reset;
};

done_testing;
