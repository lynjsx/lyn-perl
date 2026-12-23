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
use LynTest::App qw(ask admin studio app_dir have_sqlite quietly);
use Lyn::Auth;
use Lyn::Db;
use Lyn::Http::App;
use Lyn::Permissions;

# A database that can't be reached is not one without accounts, roles or permissions: nothing is answered "ok" and lost,
# nobody comes into the Admin Console, and what needs no database goes on
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL LYN_ADMIN_USER)};
$ENV{LYN_APP_SECRET} = 'database-down-test-secret-0123456789';

my $UP = 1;
my $FILE;
sub database () {
    Lyn::Db->register('default', sub {
        die "connect to pg://app:S3cr/et\@1\@db.example failed: no route to host\n" unless $UP;
        return Lyn::Db::Connection->new(path => $FILE);
    });
}
sub down () { $UP = 0; database() }
sub up ()   { $UP = 1; database() }

sub app (%admin) {
    $_->reset for qw(Lyn::Db Lyn::Auth Lyn::Permissions Lyn::Cache);
    Lyn::AdminPanel->reset_rate_limits;
    my $dir = app_dir(
        'ui/pages/index.lynp'  => "sub Home() { return <p>Hello</p>; }\n",
        'ui/pages/later.lynp'  => "sub Later() { my \$n = state(0); return <button onClick={sub { \$n = 1 if is_allowed('notes.edit'); }}>Hello{\$n}</button>; }\n",
        'ui/api/admin.lynp'    => "route('/api/admin/open');\nsub open_item() { return { n => 1 }; }\n\nadmin(ability => 'reports.see');\nroute('/api/admin/report');\nsub report() { return { n => 2 }; }\n\nadmin(ability => 'audit.see');\nroute('/api/admin/audit');\nsub audit() { return { n => 3 }; }\n",
        'ui/pages/secret.lynp' => "permission('notes.read');\nsub Secret() { return <p>the secret page</p>; }\n",
        'ui/pages/asks.lynp'   => "sub Asks() { my \$n = state(0); return <main><button onClick={sub { \$n = \$n + 1 }}>{\$n}</button>{isAllowed('notes.read') ? <b>shown</b> : ''}</main>; }\n",
    );
    $FILE = "$dir/app.sqlite";
    up();
    Lyn::Db->connection->execute('CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, name TEXT, role TEXT, password TEXT)');
    Lyn::Db->table('users')->insert({ id => 1, email => 'maya@example.com', name => 'Maya', role => 'admin', password => Lyn::Auth->hash_password('long-enough', iterations => 1000) });
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    $app->admin(%admin) if %admin;
    return $app;
}
# What $cb gives, without its lines in the terminal
sub hushed ($cb) { my @got; my (undef, undef, $said) = quietly(sub { @got = $cb->(); 1 }); return (@got, $said) }

subtest 'changes of roles aren\'t lost' => sub {
    app();
    my $role = Lyn::Permissions->create_role('Editor', permissions => ['notes.edit']);
    Lyn::Permissions->set_user_roles(7, [ $role->{id} ]);
    down();
    for my $change (
        [ create_role => 'Ghost', permissions => ['x'] ], [ set_user_roles => 7, [] ], [ delete_role => $role->{id} ], [ update_role => $role->{id}, name => 'Other' ],
        [ create_user_group => 'Ghosts' ], [ save_custom_permission => 'ghost.see' ], [ delete_custom_permission => 'ghost.see' ], [ set_role_permissions => $role->{id}, [] ],
    ) {
        my ($what, @args) = @$change;
        ok(!eval { Lyn::Permissions->$what(@args); 1 }, "$what fails");
        like($@, qr/no route to host/, 'and says why');
    }
    ok(!eval { Lyn::Permissions->$_; 1 }, "$_ isn't an empty list") for qw(list_roles list_user_groups);
    ok(!eval { Lyn::Permissions->allowed('notes.edit', { id => 7 }); 1 }, 'whether somebody may do something isn\'t known');
    up();
    is_deeply([ map { $_->{name} } @{ Lyn::Permissions->list_roles } ], ['Editor'], 'afterwards: what was there');
    ok(Lyn::Permissions->allowed('notes.edit', { id => 7 }), 'and who had it');
    # Without any database, this process's memory is what there is
    Lyn::Db->reset;
    is(Lyn::Permissions->create_role('In memory')->{name}, 'In memory');
    is_deeply([ map { $_->{name} } @{ Lyn::Permissions->list_roles } ], ['In memory']);
};

subtest 'the app\'s pages' => sub {
    my $app = app();
    down();
    my @as = (env => { 'lyn.user' => { id => 7 } });
    my ($page, $said) = hushed(sub { ask($app, GET => '/') });
    is($page->{status}, 200, 'one that asks for no permission');
    like($page->{body}, qr/Hello/);
    is($said, '', 'which does not ask the database');
    ($page, $said) = hushed(sub { ask($app, GET => '/later', @as) });
    is($page->{status}, 200, 'one that asks when somebody clicks');
    like($page->{body}, qr/<meta name="lyn-permissions" content="\[\]">/, 'its browser code has none');
    like($said, qr{\A\[lyn\] pages are sent without the visitor's permissions, .*: connect to pg://\S+ failed: no route to host\n\z}, 'the terminal says why');
    unlike($said, qr/S3cr/, 'without the password');
    is((hushed(sub { ask($app, GET => '/later', @as) }))[1], '', 'once a minute');
    ($page) = hushed(sub { ask($app, GET => '/secret', @as) });
    isnt($page->{status}, 200, 'a guarded one isn\'t shown');
    unlike($page->{body}, qr/the secret page/);
};

subtest 'the Admin Console stays closed' => sub {
    my $app = app();
    is((admin($app, 'schema'))[0], 401, 'it asks for a sign-in');
    my ($status, $data, $res) = admin($app, 'login', { email => 'maya@example.com', password => 'long-enough' });
    is($status, 200, 'which works') or diag $res->{body};
    my @session = (headers => { Cookie => $res->{headers}{'set-cookie'} =~ s/;.*//sr });
    is((admin($app, 'schema', undef, @session))[0], 200);
    down();
    for my $case (
        [ 'schema' ], [ 'schema', undef, @session ], [ 'docs' ], [ 'rbac', undef, @session ], [ 'invoke', { id => 'x' } ],
        [ 'login', { email => 'maya@example.com', password => 'long-enough' } ], [ 'dev-login', { id => 1 } ],
    ) {
        my ($action, @rest) = @$case;
        my ($got, $said);
        ($status, $data, $got, $said) = hushed(sub { admin($app, $action, @rest) });
        is($status, 503, $action) or diag $got->{body};
        is_deeply([ sort keys %$data ], [qw(error ok)], 'the usual shape');
        ok(!$data->{ok});
        like($data->{error}, qr/\AThe database can't be reached/, 'why');
        unlike($got->{body}, qr/no route|db\.example|S3cr/, 'without the driver\'s words');
        like($said, qr{admin console: connect to pg://.* failed: no route to host}, 'which are in the terminal');
        unlike($said, qr/S3cr/, 'without the password');
    }
    my ($page) = hushed(sub { ask($app, GET => '/_lyn/admin', @session) });
    is($page->{status}, 403, 'its page');
    like($page->{headers}{'content-type'}, qr{\Atext/html});
    like($page->{body}, qr/The database can&#39;t be reached/);
    unlike($page->{body}, qr/no route|db\.example/);
    ($page) = hushed(sub { ask($app, GET => '/_lyn/admin/login') });
    is($page->{status}, 200, 'the sign-in page itself');
    up();
    is((admin($app, 'schema', undef, @session))[0], 200, 'and with the database back, the session goes on');

    # A users table that is gone from the database's answers half way: the statement fails, not the connection
    { no warnings 'redefine'; local *Lyn::AdminPanel::_account_of = sub { die "connection lost to db.example\n" };
        ($status, $data) = hushed(sub { admin($app, 'login', { email => 'maya@example.com', password => 'long-enough' }) });
        is($status, 503, 'lost while signing in');
        unlike($data->{error}, qr/db\.example/) }
};

subtest 'what doesn\'t need the accounts goes on' => sub {
    my $summary = { permissions => 0, roles => 0, groups => 0 };
    for my $case ([ 'require_login => 0', require_login => 0 ], [ 'a guard', guard => sub { 1 } ]) {
        my ($name, @opts) = @$case;
        my $app = app(@opts);
        down();
        my ($status, $data, $res) = hushed(sub { admin($app, 'schema') });
        is($status, 200, $name) or diag $res->{body};
        is_deeply($data->{rbacSummary}, $summary, 'an overview without them');
    }
    my $app = app(require_login => 1);
    down();
    is((hushed(sub { admin($app, 'schema') }))[0], 401, 'require_login => 1 asks');
    is((hushed(sub { admin($app, 'login', { email => 'maya@example.com', password => 'long-enough' }) }))[0], 503, 'and can\'t check who it is');

    $app = app(ability => 'console.open', authenticate => sub ($name, $password, $req) { $password eq 'right' ? { id => 5, name => $name, role => 'editor' } : undef });
    my (undef, undef, $res) = admin($app, 'login', { email => 'x', password => 'right' });
    is((admin($app, 'login', { email => 'x', password => 'right' }))[0], 403, 'an ability that the account lacks');
    down();
    my $cookie = 'lyn_admin=' . Lyn::Auth->encode_session({ id => 5, name => 'x', role => 'editor', _src => 'app', _lyn_admin => 1 }, purpose => 'lyn.admin');
    is((hushed(sub { admin($app, 'schema', undef, headers => { Cookie => $cookie =~ s/\Alyn_admin/Lyn::AdminPanel::COOKIE_NAME()/er }) }))[0], 503, 'or that can\'t be looked up');

    local $ENV{LYN_ADMIN_PASSWORD} = 'long-enough-password';
    $app = app();
    down();
    is((hushed(sub { admin($app, 'schema') }))[0], 401, 'a password from the settings');
    (my $status, undef, $res) = hushed(sub { admin($app, 'login', { email => 'admin', password => 'long-enough-password' }) });
    is($status, 200, 'signs in') or diag $res->{body};
    my @session = (headers => { Cookie => $res->{headers}{'set-cookie'} =~ s/;.*//sr });
    ($status, my $data) = hushed(sub { admin($app, 'schema', undef, @session) });
    is($status, 200);
    is_deeply($data->{rbacSummary}, $summary);
    ($status, $data) = hushed(sub { admin($app, 'rbac', undef, @session) });
    is($status, 500, 'Access Control itself says that the database is down');
    like($data->{error}, qr/no route to host\z/);
    ($status, $data) = hushed(sub { admin($app, 'rbac/roles', { name => 'Ghost', permissions => [] }, @session) });
    is($status, 500, 'and makes no role');
    is((hushed(sub { admin($app, 'rbac/inspect?userId=1', undef, @session) }))[0], 500, 'nor says that nobody has an id');
};

subtest 'a guard of the app\'s own' => sub {
    my @as  = (env => { 'lyn.user' => { id => 7, name => 'Kai' } });
    my $yes = app(guard => sub { 1 });
    my $ids = sub ($data) { return [ sort map { $_->{id} } @{ $data->{items} // [] } ] };
    is_deeply($ids->((admin($yes, 'schema', undef, @as))[1]), ['endpoint:GET:/api/admin/open'], 'an item whose ability the user lacks isn\'t listed');
    down();
    my ($status, $data, $res, $said) = hushed(sub { admin($yes, 'schema', undef, @as) });
    is($status, 200, 'one that asks for no permission opens the console') or diag $res->{body};
    is_deeply($ids->($data), ['endpoint:GET:/api/admin/open'], 'with what can be told without the database');
    is(scalar(() = $said =~ /no route to host/g), 1, 'and one line in the terminal');
    is((hushed(sub { admin($yes, 'invoke', { id => 'endpoint:GET:/api/admin/open' }, @as) }))[1]{result}{n}, 1, 'which runs');
    is((hushed(sub { admin($yes, 'invoke', { id => 'endpoint:GET:/api/admin/report' }, @as) }))[0], 500, 'the other one doesn\'t');

    my $asks = app(guard => sub ($req) { Lyn::Auth->allows('console.open', $req->user) });
    is((admin($asks, 'schema', undef, @as))[0], 403, 'one that asks for a permission');
    down();
    for my $action ('schema', 'docs') {
        ($status, $data, $res) = hushed(sub { admin($asks, $action, undef, @as) });
        is($status, 503, "can't be answered: $action");
        like($data->{error}, qr/\AThe database can't be reached/);
        unlike($res->{body}, qr/no route|db\.example/);
    }
    my ($page) = hushed(sub { ask($asks, GET => '/_lyn/admin', @as) });
    is($page->{status}, 403, 'nor does its page open');
    like($page->{body}, qr/The database can&#39;t be reached/);

    # One that dies for another reason
    my $dies = app(guard => sub { die "no such team\n" });
    ($status, $data, $res, $said) = hushed(sub { admin($dies, 'schema') });
    is($status, 403, 'a guard that dies lets nobody in');
    is_deeply($data, { ok => JSON::PP::false, error => 'Forbidden' });
    like($said, qr/admin console, its guard: no such team/, 'and the terminal says why');
    my $answers = app(guard => sub { die Lyn::HttpError->new('Come back at nine', status => 423) });
    is((hushed(sub { admin($answers, 'schema') }))[0], 423, 'an answer of its own is given');
};

subtest 'Studio and its accounts' => sub {
    my $app = app();
    my (undef, undef, $res) = studio($app, 'impersonation/start', { id => 1 });
    my @as = (headers => { Cookie => $res->{headers}{'set-cookie'} =~ s/;.*//sr });
    is((studio($app, 'impersonation/start', { id => 9 }))[0], 404, 'an account that isn\'t there');
    is((studio($app, 'impersonation/start', { id => 'abc' }))[0], 404);
    down();
    for my $case ([ 'impersonation' ], [ 'impersonation/start', { id => 1 } ]) {
        my ($status, $data) = hushed(sub { studio($app, @$case) });
        is($status, 500, "$case->[0] says that the accounts can't be read");
        like($data->{error}, qr{\Aconnect to pg://\x{2022}+\@db\.example failed: no route to host\z});
    }
    is((hushed(sub { studio($app, 'overview', undef, @as) }))[0], 200, 'Studio works for whoever views the app as somebody');
    is((hushed(sub { ask($app, GET => '/', @as) }))[0]{status}, 500, 'and the app isn\'t shown as somebody else');
    up();
    is(ask($app, GET => '/', @as)->{status}, 200);
};

subtest 'find_account and the list' => sub {
    app();
    is(Lyn::Auth->find_account(id => 1)->{name}, 'Maya');
    is(Lyn::Auth->find_account(id => 2), undef, 'nobody');
    Lyn::Db->connection->execute('CREATE TABLE people (uid INTEGER PRIMARY KEY, name TEXT)');
    Lyn::Auth->configure(table => 'people');
    is(Lyn::Auth->find_account(email => 'a@example.com'), undef, 'a table without the column has nobody by it');
    is_deeply(Lyn::Auth->impersonatable_accounts, [], 'nor a list by the id it lacks');
    Lyn::Auth->configure(table => 'nobody_has_it');
    is_deeply(Lyn::Auth->impersonatable_accounts, [], 'no table');
    down();
    ok(!eval { Lyn::Auth->find_account(id => 1); 1 }, 'a database that is down isn\'t "nobody"');
    ok(!eval { Lyn::Auth->impersonatable_accounts; 1 });
};

Lyn::Db->reset;
done_testing;
