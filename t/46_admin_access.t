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
use POSIX ();
use LynTest::App qw(app_dir ask admin json have_sqlite);
use Lyn::Admin;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Http::App;
use Lyn::Permissions;

# Access control as the Admin Console changes it, in the database, and what a session of the console is worth in the app
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();

my $P   = 'Lyn::Permissions';
my $DIR = tempdir(CLEANUP => 1);
my $N   = 0;
my %OPEN = (
    'sqlite3 CLI' => sub ($file) { Lyn::Db->connect($file) },
    'DBD::SQLite' => sub ($file) { Lyn::Db->connect($file, dbh => DBI->connect("dbi:SQLite:dbname=$file", '', '', { RaiseError => 1, PrintError => 0 })) },
);
# (for a real PostgreSQL: LYN_TEST_PG=dbi:Pg:dbname=test, an empty database)
$OPEN{PostgreSQL} = sub ($file) {
    my $dbh = DBI->connect($ENV{LYN_TEST_PG}, '', '', { RaiseError => 1, PrintError => 0 });
    my $schema = 'lyn_' . $file =~ s/.*\D(\d+_\d+)\D.*/$1/r;
    $dbh->do(qq{SET client_min_messages = warning; CREATE SCHEMA IF NOT EXISTS "$schema"; SET search_path = "$schema"});
    return Lyn::Db->connect($ENV{LYN_TEST_PG}, dbh => $dbh);
} if $ENV{LYN_TEST_PG};
delete $OPEN{'DBD::SQLite'} unless eval { require DBI; require DBD::SQLite; 1 };

sub fresh ($open) { Lyn::Db->reset; $P->reset; my $file = "$DIR/" . $$ . '_' . ++$N . '.sqlite'; $open->($file); return $file }
sub refused ($work) { return eval { $work->(); 1 } ? 'nothing refused' : $@ =~ s/\n\z//r }
sub rows ($table) { return Lyn::Db->table($table)->count }
my @TABLES = qw(lyn_permission_objects lyn_roles lyn_role_permissions lyn_user_groups lyn_user_group_members lyn_group_roles lyn_user_roles);

for my $driver (sort keys %OPEN) {
    subtest "roles and groups: $driver" => sub {
        my $file = fresh($OPEN{$driver});
        is_deeply([ $P->list_roles, $P->list_user_groups, $P->effective_permissions({ id => 7 }) ], [ [], [], [] ], 'nothing there');
        is(scalar(grep { Lyn::Db->has_table($_) } @TABLES), 0, 'and reading made no table');

        my $role  = $P->create_role('Editors', permissions => [qw(a.view a.edit a.view)]);
        my $other = $P->create_role('Readers', permissions => ['a.view']);
        is_deeply($role->{permissions}, [qw(a.edit a.view)], 'a role');
        is(refused(sub { $P->create_role('Editors') }), q{Role slug 'editors' already exists.}, 'its name is taken');
        my $group = $P->create_user_group('Desk', roleIds => [ $role->{id}, $other->{id}, $role->{id} ], memberIds => [ 7, ' 7 ', 'ann', undef, '' ]);
        is_deeply([ @$group{qw(roleIds memberIds)} ], [ [ $role->{id}, $other->{id} ], [ 7, 'ann' ] ], 'a group');
        is(refused(sub { $P->create_user_group('Desk') }), q{User group slug 'desk' already exists.});
        is_deeply($P->effective_permissions({ id => 'ann' }), [qw(a.edit a.view)], 'what its members may do');

        # What names a role or a group that isn't there changes nothing
        my $before = [ $P->list_roles, $P->list_user_groups ];
        for my $id (99, 0, -1, 'x', undef, 2**40) {
            my $n = defined $id && $id =~ /\A[1-9]/ ? $id : 0;
            is(refused(sub { $P->update_role($id, name => 'X', permissions => ['b']) }), "Role #$n not found.", 'update_role ' . ($id // 'undef'));
            is(refused(sub { $P->set_role_permissions($id, ['b']) }), "Role #$n not found.", 'set_role_permissions');
            is(refused(sub { $P->update_user_group($id, name => 'X') }), "User group #$n not found.", 'update_user_group');
            is(refused(sub { $P->set_group_roles($id, [ $role->{id} ]) }), "User group #$n not found.", 'set_group_roles');
            is(refused(sub { $P->set_group_members($id, [1]) }), "User group #$n not found.", 'set_group_members');
            is(refused(sub { $P->$_($id, []) }), (/role_p/ ? 'Role' : 'User group') . " #$n not found.", "$_ with nothing") for qw(set_role_permissions set_group_roles set_group_members);
        }
        is(refused(sub { $P->update_user_group($group->{id}, name => 'X', roleIds => [ $other->{id}, 99 ]) }), 'Role #99 not found.');
        is(refused(sub { $P->create_user_group('New', roleIds => [99]) }), 'Role #99 not found.');
        is(refused(sub { $P->set_group_roles($group->{id}, [99]) }), 'Role #99 not found.');
        is(refused(sub { $P->set_user_roles(7, [99]) }), 'Role #99 not found.');
        is_deeply([ $P->list_roles, $P->list_user_groups ], $before, 'all as it was');

        # All of a change or nothing of it
        my $fails = sub ($table, $work) {
            my $conn = Lyn::Db->connection;
            if ($conn->dialect eq 'pg') {
                $conn->execute("CREATE OR REPLACE FUNCTION no() RETURNS trigger AS \$\$ BEGIN RAISE EXCEPTION 'disk full'; END \$\$ LANGUAGE plpgsql");
                $conn->execute("CREATE TRIGGER no BEFORE INSERT ON $table FOR EACH ROW EXECUTE FUNCTION no()");
            } else {
                $conn->execute("CREATE TRIGGER no BEFORE INSERT ON $table BEGIN SELECT RAISE(ABORT, 'disk full'); END");
            }
            my $why = refused($work);
            $conn->execute($conn->dialect eq 'pg' ? "DROP TRIGGER no ON $table" : 'DROP TRIGGER no');
            return $why;
        };
        like($fails->('lyn_role_permissions', sub { $P->create_role('Half', permissions => ['x']) }), qr/disk full/, 'a role whose permissions fail');
        like($fails->('lyn_role_permissions', sub { $P->update_role($role->{id}, name => 'Half', permissions => ['x']) }), qr/disk full/);
        like($fails->('lyn_role_permissions', sub { $P->set_role_permissions($role->{id}, ['x']) }), qr/disk full/);
        like($fails->('lyn_user_group_members', sub { $P->create_user_group('Half', roleIds => [ $role->{id} ], memberIds => [1]) }), qr/disk full/);
        like($fails->('lyn_user_group_members', sub { $P->update_user_group($group->{id}, name => 'Half', roleIds => [], memberIds => [1]) }), qr/disk full/);
        like($fails->('lyn_group_roles', sub { $P->set_group_roles($group->{id}, [ $other->{id} ]) }), qr/disk full/);
        like($fails->('lyn_user_roles', sub { $P->set_user_roles('ann', [ $other->{id} ]) }), qr/disk full/);
        is_deeply([ $P->list_roles, $P->list_user_groups ], $before, 'nothing of them is there');

        $P->set_user_roles('bob', [ $other->{id}, $other->{id} ]);
        is_deeply($P->effective_permissions({ id => 'bob' }), ['a.view'], 'a role of a user');
        is($P->update_role($role->{id}, name => ' Ed ', slug => 'Ed It', permissions => ['a.edit'])->{slug}, 'ed_it');
        is(refused(sub { $P->update_role($role->{id}, name => 'Ed', slug => 'readers') }), q{Role slug 'readers' is already in use.});
        is(refused(sub { $P->update_role($role->{id}, name => ' ') }), 'Role name is required.');
        is_deeply($P->update_user_group($group->{id}, name => 'Desk 2', roleIds => [ $role->{id} ])->{memberIds}, [ 7, 'ann' ], 'members nobody spoke of stay');

        # What is left of a role or a group that is gone (from an older version, or by hand) is nobody's
        Lyn::Db->table('lyn_roles')->where('id', $other->{id})->delete_rows;
        Lyn::Db->table('lyn_group_roles')->insert({ group_id => $group->{id}, role_id => $other->{id} });
        Lyn::Db->table('lyn_group_roles')->insert({ group_id => 555, role_id => $role->{id} });
        Lyn::Db->table('lyn_user_group_members')->insert({ group_id => 555, user_id => 'eve' });
        $P->clear_cache;
        is_deeply($P->get_user_group($group->{id})->{roleIds}, [ $role->{id} ], 'a group doesn\'t list a role that is gone');
        is_deeply($P->get_role($role->{id})->{groupIds}, [ $group->{id} ], 'nor a role such a group');
        is_deeply([ map { $P->effective_permissions({ id => $_ }) } qw(bob eve) ], [ [], [] ], 'they give nobody anything');
        is_deeply($P->inspect_user('bob')->{roles}, [], 'nor does the inspector say so');

        is($P->delete_user_group($group->{id}), 1);
        is($P->delete_user_group($group->{id}), 0, 'twice: nothing to do');
        is($P->delete_role($role->{id}), 1);
        is($P->delete_role($role->{id}), 0);
        is_deeply([ rows('lyn_roles'), rows('lyn_role_permissions') ], [ 0, 1 ], 'and what it had (but not what others had)');
        $P->save_custom_permission('z.z');
        is_deeply([ $P->delete_custom_permission('z.z'), $P->delete_custom_permission('z.z'), $P->delete_custom_permission('') ], [ 1, 0, 0 ]);
    };

    subtest "two at once: $driver" => sub {
        my $file = fresh($OPEN{$driver});
        my $role = $P->create_role('R', permissions => ['start']);
        my $gone = $P->create_role('Gone');
        my $group = $P->create_user_group('G');
        my @sets = map { my $n = $_; [ map { "p$n.$_" } 1 .. 8 ] } 1, 2;
        Lyn::Db->reset;    # (a connection isn't shared with a child)
        $P->reset;
        my @pids = map {
            my $n = $_;
            my $pid = fork // die $!;
            if (!$pid) {
                my $ok = eval {
                    $OPEN{$driver}->($file);
                    for (1 .. 5) {
                        $P->update_role($role->{id}, name => "R$n", permissions => $sets[$n]);
                        eval { $P->delete_role($gone->{id}) } if $n;
                        eval { $P->set_group_roles($group->{id}, [ $gone->{id} ]) } if !$n;
                    }
                    1;
                };
                print STDERR $@ unless $ok;
                POSIX::_exit($ok ? 0 : 1);
            }
            $pid;
        } 0, 1;
        is_deeply([ map { waitpid($_, 0); $? } @pids ], [ 0, 0 ], 'both got their turn');
        $OPEN{$driver}->($file);
        my $now = $P->get_role($role->{id});
        is_deeply($now->{permissions}, $now->{name} eq 'R0' ? $sets[0] : $sets[1], 'the role is as one of them left it');
        is_deeply($P->get_user_group($group->{id})->{roleIds}, [], 'a role that was taken away meanwhile is in no group');
    };
}

# One transaction has taken a role away and isn't done; another gives that role to a group meanwhile
subtest 'a change waits for the one before it: PostgreSQL' => sub {
    plan skip_all => 'needs LYN_TEST_PG, a PostgreSQL to work in' unless $OPEN{PostgreSQL};
    my $file  = fresh($OPEN{PostgreSQL});
    my $role  = $P->create_role('Gone');
    my $group = $P->create_user_group('G');
    Lyn::Db->reset;    # (a connection isn't shared with a child)
    $P->reset;
    pipe my $ready, my $tell or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        $OPEN{PostgreSQL}->($file);
        $P->list_roles;
        sysread $ready, my $go, 1;
        POSIX::_exit(refused(sub { $P->set_group_roles($group->{id}, [ $role->{id} ]) }) eq "Role #$role->{id} not found." ? 0 : 1);
    }
    my $conn = $OPEN{PostgreSQL}->($file);
    $conn->transaction(sub {
        $conn->table('lyn_roles')->where('id', $role->{id})->delete_rows;
        syswrite $tell, 'x';
        select undef, undef, undef, 1;
        is(waitpid($pid, POSIX::WNOHANG()), 0, 'the other one waits');
    });
    waitpid $pid, 0;
    is($?, 0, 'and is then told that the role is gone');
    is(rows('lyn_group_roles'), 0, 'no group points to it');
};

subtest 'tables another process makes at the same time' => sub {
    fresh($OPEN{'sqlite3 CLI'});
    my $execute = Lyn::Db::Connection->can('execute');
    no warnings 'redefine';
    local *Lyn::Db::Connection::execute = sub ($self, $sql, @rest) {
        $execute->($self, $sql, @rest);
        die "table exists\n" if $sql =~ /\ACREATE TABLE/;
        return 1;
    };
    is($P->create_role('A')->{name}, 'A', 'is no error');
    fresh($OPEN{'sqlite3 CLI'});
    local *Lyn::Db::Connection::execute = sub ($self, $sql, @rest) { die "disk full\n" };
    is(refused(sub { $P->create_role('A') }), 'disk full', 'but one that wasn\'t made is');
};

subtest 'the tables of the other databases' => sub {
    for my $case ([ Pg => qr/id BIGSERIAL PRIMARY KEY, slug TEXT UNIQUE NOT NULL/ ], [ mysql => qr/id BIGINT AUTO_INCREMENT PRIMARY KEY, slug VARCHAR\(190\) UNIQUE NOT NULL/ ],
        [ Oracle => qr/id INTEGER PRIMARY KEY, slug TEXT UNIQUE/ ]) {
        my ($name, $expected) = @$case;
        Lyn::Db->reset; $P->reset;
        my @made;
        my $dbh = bless { Driver => { Name => $name } }, 'FakeDbh';
        Lyn::Db->connect("dbi:$name:x", dbh => $dbh);
        no warnings 'redefine';
        local *Lyn::Db::Connection::execute = sub ($self, $sql, @) { push @made, $sql; return 1 };
        local *Lyn::Db::Connection::query   = sub { return [] };
        $P->ensure_tables;
        is(scalar(@made), 7, $name);
        like($made[1], $expected);
        unlike("@made", qr/description \w+ DEFAULT/, 'a long text has no default (MySQL allows none)');
    }
};

# ------------------------------------------------------------------------------------------------

my %FILES = (
    'lyn.json' => '{"name": "Shop"}',
    'ui/pages/index.lynp' => "sub Index() { my \$user = Lyn::Auth->user; return <p>{(\$user // {})->{name} // 'nobody'}</p>; }\n",
    'ui/api/a.lynp' => <<'LYNP',
sub who($req) { return { name => ($req->user // {})->{name} } }

route('/api/me');
sub me($req) { return who($req) }

auth();
route('/api/mine');
sub mine($req) { return who($req) }

admin(group => 'A', type => 'detail', title => 'Item');
auth();
route('/api/item');
sub item($req) { return who($req) }

admin(group => 'A', type => 'form', title => 'Form', auto_load => 1);
route('/api/form', methods => ['POST']);
sub a_form($n = 1) { return 1 }

admin(group => 'A', type => 'table', title => 'By hand', auto_load => 0);
route('/api/table');
sub a_table($n = 1) { return [] }

admin(group => 'A', type => 'table', title => 'Asks', auto_load => 1);
route('/api/asks');
sub a_question($n) { return [] }

route('/api/admin/report');
sub report() { return 1 }

admin(group => 'A', type => 'action', title => 'Breaks');
sub breaks($how) {
    my $url = 'redis://app:S3cr/et@1@cache.example:6379';
    die Lyn::ValidationError->new({ url => [ "not $url" ], n => $url }, "No $url") if $how eq 'field';
    die Lyn::RpcError->new("No $url", 409) if $how eq 'refused';
    die "No $url\n";
}
LYNP
);

sub shop (%opts) {
    Lyn::Db->reset; Lyn::Auth->reset; $P->reset; Lyn::Admin->reset;
    my $dir = app_dir(%FILES);
    my $db  = Lyn::Db->connect("$dir/shop.sqlite");
    $db->execute('CREATE TABLE users (id INTEGER, uid TEXT, name TEXT, email TEXT, role TEXT, password TEXT)');
    $db->table('users')->insert({ id => 1, uid => 'u-ada', name => 'Ada', email => 'ada@example.com', role => 'admin', password => Lyn::Auth->hash_password('pw-1', iterations => 1000) });
    $db->table('users')->insert({ id => 2, uid => undef, name => 'Bob', email => 'bob@example.com', role => 'member', password => 'x' });
    return Lyn::Http::App->from_dir($dir, dev => 1, %opts);
}

subtest 'signed in to the console, not to the app' => sub {
    my $app = shop();
    my ($status, $data, $res) = admin($app, 'login', { email => 'ada@example.com', password => 'pw-1' });
    is($status, 200, 'signed in');
    my ($cookie) = $res->{headers}{'set-cookie'} =~ /\A([^;]+)/;
    my @as = (headers => { Cookie => $cookie });
    is((admin($app, 'schema', undef, @as))[1]{user}{name}, 'Ada', 'the console knows them');
    is_deeply(json(ask($app, GET => '/api/me', @as)), { name => undef }, 'an endpoint of the app doesn\'t');
    is(ask($app, GET => '/api/mine', @as)->{status}, 401, 'nor one that asks for a user');
    like(ask($app, GET => '/', @as)->{body}, qr/nobody/, 'nor a page');
    is_deeply(json(ask($app, GET => '/api/item', @as)), { name => 'Ada' }, 'one that the console lists does: its page calls it itself');
    is(ask($app, GET => '/api/item')->{status}, 401, 'not without the session');
    Lyn::Db->table('users')->where('id', 1)->update({ role => 'member' });
    is(ask($app, GET => '/api/item', @as)->{status}, 401, 'nor once they may no longer use the console');
};

subtest 'items: what loads by itself, and why it is listed' => sub {
    my $items = sub ($app) { return { map { $_->{fn} => $_ } @{ admin($app, 'schema')->{items} } } };
    my $app   = shop();
    Lyn::Db->reset;
    my $some = $items->($app);
    is_deeply({ map { $_ => $some->{$_}{autoLoad} ? 1 : 0 } qw(item a_form a_table a_question) }, { item => 1, a_form => 0, a_table => 0, a_question => 1 },
        'a form never does, also when the app says so');
    is_deeply([ map { $some->{$_}{discovery} } qw(item report) ], [qw(attribute convention)]);
    ok(!$some->{me}, 'others aren\'t');
    $app->admin(guard => sub { 1 }, include_all => 1);
    my $all = $items->($app);
    is_deeply([ map { $all->{$_}{discovery} } qw(item report me) ], [qw(attribute convention all)], 'include_all lists every endpoint');
};

subtest 'messages without passwords' => sub {
    my $app = shop();
    Lyn::Db->reset;
    my $mask = "\x{2022}" x 8;
    my $shown = "No redis://$mask\@cache.example:6379";
    for my $case ([ field => 422 ], [ refused => 409 ], [ dies => 500 ]) {
        my ($status, $data) = admin($app, 'invoke', { id => 'admin_rpc:breaks', args => { how => $case->[0] } });
        is_deeply([ $status, $data->{error} ], [ $case->[1], $shown ], $case->[0]);
        is_deeply($data->{errors}, { url => [ $shown =~ s/No/not/r ], n => [ $shown =~ s/No //r ] }) if $case->[0] eq 'field';
    }
    Lyn::Db->register('default', sub { die "connect(app:S3cr/et\@1\@db.example) failed\n" });
    my ($status, $data) = admin($app, 'rbac');
    is_deeply([ $status, $data->{ok}, $data->{error} ], [ 503, JSON::PP::false, "The database can't be reached, so Lyn can't check who may use this console. The server's terminal or log has the details." ], 'a database that can\'t be opened isn\'t an empty one');
};

subtest 'accounts' => sub {
    my $app = shop();
    $app->admin(guard => sub { 1 });
    is_deeply([ map { $_->{id} } @{ admin($app, 'rbac')->{users} } ], [ 1, 2 ], 'by id');
    Lyn::Auth->configure(id_column => 'uid');
    is_deeply(admin($app, 'rbac')->{users}, [ { id => 'u-ada', name => 'Ada', email => 'ada@example.com', role => 'admin' } ], 'the configured column is the id, and who has none isn\'t listed');
    is(admin($app, 'rbac/inspect?userId=u-ada')->{user}{id}, 'u-ada');
    is((admin($app, 'rbac/inspect?userId=1'))[0], 404, 'the other column isn\'t');
    my $role = $P->create_role('Only one', permissions => ['a.b']);
    $P->set_user_roles('7', [ $role->{id} ]);
    is_deeply([ map { $P->effective_permissions($_) } { uid => 7, id => 99 }, { uid => 99, id => 7 } ], [ ['a.b'], [] ], 'nor what a permission is given to');
    is_deeply($P->effective_permissions({ uid => undef, id => 7 }), [], 'also when the configured one is empty');
    is(Lyn::AdminPanel::_normalize_user({ uid => undef, id => 7 })->{id}, undef, 'nor is it who is signed in');
    my $data = admin($app, 'rbac/inspect?userId=' . 'x' x 300);
    is($data->{error}, 'No user has the id ' . 'x' x 200 . "\x{2026}", 'a long one is cut');
    for my $id ('9' x 18, 2**31, 'abc') { is((admin($app, "rbac/inspect?userId=$id"))[0], 404, "id $id") }
};

done_testing;
