use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Lyn::Db;
use Lyn::Permissions;
use Lyn::Testing::AppTester;
use LynTest::App qw(app_dir spew);

# A request asks for nothing that its answer doesn't need: no query, no connection, no look at the disk.
plan skip_all => 'sqlite3 is not available' if system('sqlite3 -version >/dev/null 2>&1') != 0;

my @FILES = (
    'lyn.json' => '{ "name": "Quiet", "database": "database/app.sqlite" }',
    'public/s.css' => 'p{}',
    'ui/pages/plain.lynp' => "sub Plain() { return <p>Plain</p>; }\n",
    'ui/pages/counter.lynp' => "sub add_up(\$a, \$b) { die 'x' if !\$ENV{PATH}; return \$a + \$b; }\n\n"
        . "sub Counter() {\n    my \$n = state(0);\n    return <button onClick={sub { \$n = add_up(\$n, 1); }}>{\$n}</button>;\n}\n",
    'ui/pages/asks.lynp' => "sub Asks() {\n    my \$n = state(0);\n    return <button onClick={sub { \$n = \$n + 1; }}>{\$n > 0 && is_allowed('tasks.edit') ? 'may' : 'may not'}</button>;\n}\n",
    'ui/pages/on_server.lynp' => "route('/on-server');\nsub OnServer() { return <p>{is_allowed('tasks.edit') ? 'may' : 'may not'}</p>; }\n",
    'ui/api.lynp' => "route('/api/ping');\nsub ping() { return { pong => 1 }; }\n",
);

# The answer, the queries it sent and how often public/ was asked
my $asked = 0;
{
    no warnings 'redefine';
    my $real = \&Lyn::Http::App::_serve_static;
    *Lyn::Http::App::_serve_static = sub { $asked++; return $real->(@_) };
}
sub ask ($t, $path) {
    my @queries;
    local $Lyn::Db::ON_QUERY = sub ($q) { push @queries, $q->{sql} };
    $asked = 0;
    my $res = $path eq 'add_up' ? $t->rpc('add_up', [ 1, 2 ]) : $t->get($path);
    return ($res->assert_ok->body, \@queries, $asked);
}

sub app ($dev = 0) {
    Lyn::Db->reset;
    Lyn::Permissions->reset;
    my $dir = app_dir(@FILES);
    return (Lyn::Testing::AppTester->from_dir($dir, dev => $dev), $dir);
}

subtest 'a page, an endpoint and a server function that use no database' => sub {
    my ($t, $dir) = app();
    my @paths = ('/plain', '/counter', '/api/ping', 'add_up');
    ask($t, $_) for @paths;
    ok(!-e "$dir/database/app.sqlite", 'the database is not opened');
    Lyn::Permissions->ensure_tables;
    for my $user (undef, { id => 7 }) {
        $t->acting_as($user) if $user;
        for my $path (@paths) {
            my ($body, $queries, $looks) = ask($t, $path);
            is_deeply([ $queries, $looks ], [ [], 0 ], $path . ($user ? ', signed in' : ''));
            unlike($body, qr/<meta name="lyn-permissions"/, 'no list of permissions') if $path =~ m{\A/[pc]};
        }
    }
};

subtest 'only a page whose browser code asks for a permission has the list of them' => sub {
    my ($t) = app();
    my $role = Lyn::Permissions->create_role('Editor', permissions => ['tasks.edit']);
    Lyn::Permissions->create_user_group('Editors', role_ids => [ $role->{id} ], member_ids => [7]);
    like((ask($t, '/asks'))[0], qr/<meta name="lyn-permissions" content="\[\]">/, 'a visitor may nothing');
    $t->acting_as({ id => 7 });
    like((ask($t, '/asks'))[0], qr/<meta name="lyn-permissions" content="\[&quot;tasks\.edit&quot;\]">/, 'an editor');
    my ($body) = ask($t, '/on-server');
    like($body, qr{<p>may</p>}, 'what the server asks is answered');
    unlike($body, qr/<meta name="lyn-permissions"/, '... without the list');
};

subtest 'public/ is asked once for the address of a page' => sub {
    my ($t, $dir) = app();
    is((ask($t, '/plain'))[2], 1, 'the first request');
    is((ask($t, '/plain'))[2], 0, 'the next one');
    is((ask($t, '/s.css'))[0], 'p{}', 'a file is served');
    ($t, $dir) = app(1);
    ask($t, '/counter');
    spew("$dir/public/counter", 'a new file');
    is((ask($t, '/counter'))[0], 'a new file', 'in development every request looks');
};

Lyn::Db->reset;
Lyn::Permissions->reset;
done_testing;
