use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

use Lyn::Auth;
use Lyn::Db;
use Lyn::Http::App;
use Lyn::Http::Response;
use Lyn::Testing::AppTester;

# Studio's account impersonation: a signed, dev-only cookie next to the session, honoured for local clients only.

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
local $ENV{LYN_APP_SECRET} = 'impersonation-test-secret-0123456789abcdef';

my $API = '/_lyn/studio/api/impersonation';
my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/ui"; mkdir "$dir/ui/pages";
open my $fh, '>', "$dir/ui/pages/index.lynp" or die $!;
print $fh <<'LYNP';
route('/api/whoami');
sub whoami() { my $u = Auth->user; return { name => $u ? $u->{name} : undef, role => $u ? $u->{role} : undef }; }

auth('admin');
sub admin_only() { return 'secret report'; }

sub Home() { my $u = Auth->user; return <p onClick={sub { admin_only(); }}>Hello {$u ? $u->{name} : 'guest'}</p>; }
LYNP
close $fh;

sub seed () {
    Lyn::Auth->reset;
    Lyn::Db->reset;
    Lyn::Db->connect("$dir/app.db");
    Lyn::Db->connection->execute('DROP TABLE IF EXISTS users');
    Lyn::Db->connection->execute('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT, api_token TEXT)');
    Lyn::Db->table('users')->insert($_) for
        { id => 1, name => 'Ada',   email => 'ada@example.test',   role => 'admin',  password => 'pw-hash-1', api_token => 'tok-1' },
        { id => 2, name => 'Grace', email => 'grace@example.test', role => 'member', password => 'pw-hash-2', api_token => 'tok-2' };
}

sub app (%opts) {
    my $app = Lyn::Http::App->new(root => $dir, dev => 1, studio => 1, %opts);
    $app->use(Lyn::Auth->session_middleware);
    return Lyn::Testing::AppTester->new(app => $app);
}

# The name=value part of the response's Set-Cookie
sub cookie_of ($t) { my ($c) = ($t->header('Set-Cookie') // '') =~ /\A([^;]+)/; return $c }
sub start ($t, $body, %h) { $t->post_json("$API/start", $body, headers => { 'X-Lyn-Studio' => '1', %h }) }
sub whoami ($t, $cookie, %h) { $t->get('/api/whoami', headers => { Cookie => $cookie, %h })->json_body->{name} }

my $ada = 'lyn_session=' . Lyn::Auth->encode_session({ id => 1, name => 'Ada', role => 'admin' });

subtest 'start, act as the account, stop' => sub {
    seed();
    my $t = app();

    my $d = $t->get($API, headers => { Cookie => $ada })->json_body;
    is($d->{currentUser}{name}, 'Ada', 'the signed-in user');
    ok(!$d->{isImpersonating}, 'not impersonating yet');
    is_deeply([ map { $_->{name} } @{ $d->{accounts} } ], [qw(Ada Grace)], 'lists the accounts');
    unlike($t->body, qr/pw-hash|tok-[12]/, 'no password or token column in the answer');

    start($t, { id => 2 }, Cookie => $ada)->assert_ok;
    $d = $t->json_body;
    is($d->{currentUser}{name}, 'Grace', 'start answers with the new identity');
    ok($d->{isImpersonating}, 'impersonating');
    is($d->{impersonatorId}, 1, 'and who is underneath');
    like($t->header('Set-Cookie'), qr/; HttpOnly\b.*SameSite=Lax/, 'the cookie is HttpOnly and SameSite=Lax');
    my $both = "$ada; " . cookie_of($t);

    is(whoami($t, $both), 'Grace', 'endpoints see the account');
    $t->get('/', headers => { Cookie => $both })->assert_see('Hello ')->assert_see('Grace')->assert_dont_see('Ada');
    is($t->rpc('admin_only', [], headers => { Cookie => $ada })->status, 200, 'the admin may call admin_only');
    is($t->rpc('admin_only', [], headers => { Cookie => $both })->status, 403, 'as a member, it is refused');
    is(whoami($t, $ada), 'Ada', 'another browser is not affected');

    Lyn::Db->table('users')->where('id', 2)->update({ role => 'admin' });
    is($t->rpc('admin_only', [], headers => { Cookie => $both })->status, 200, 'a role change shows at once');

    $d = $t->get($API, headers => { Cookie => $both })->json_body;
    ok($d->{isImpersonating} && $d->{currentUser}{name} eq 'Grace' && $d->{impersonatorId} == 1, 'Studio shows the state');

    $t->post_json("$API/stop", {}, headers => { 'X-Lyn-Studio' => '1', Cookie => $both })->assert_ok;
    is($t->json_body->{currentUser}{name}, 'Ada', 'stop answers with the real user');
    ok(!$t->json_body->{isImpersonating}, 'no longer impersonating');
    like($t->header('Set-Cookie'), qr/\Alyn_impersonate=;.*Max-Age=0/, 'and removes only the impersonation cookie');
};

subtest 'guests, email lookup and bad requests' => sub {
    seed();
    my $t = app();
    start($t, { email => 'grace@example.test' })->assert_ok;
    is($t->json_body->{impersonatorId}, undef, 'a guest can impersonate too');
    is(whoami($t, cookie_of($t)), 'Grace', 'found by email');
    is(start($t, {})->status, 400, 'no id or email: 400');
    is(start($t, { id => [2] })->status, 422, 'an id that is not a scalar: 422');
    is(start($t, { id => 99 })->status, 404, 'unknown id: 404');
    is($t->header('Set-Cookie'), undef, 'and no cookie');
    is(start($t, { id => "2' OR '1'='1" })->status, 404, 'the id is a value, not SQL');
    is($t->post_json("$API/start", { id => 2 })->status, 403, 'X-Lyn-Studio is required');
    is(start($t, { id => 2 }, Host => 'localhost', Origin => 'http://evil.test')->status, 403, 'other origins are refused');

    start($t, { id => 2 });
    my $c = cookie_of($t);
    Lyn::Db->table('users')->where('id', 2)->delete_rows;
    is(whoami($t, "$ada; $c"), 'Ada', 'a deleted account: back to the real user');
};

subtest 'the cookie counts only where Studio does' => sub {
    seed();
    my $t = app();
    start($t, { id => 1 })->assert_ok;
    my $c = cookie_of($t);
    is(whoami($t, $c), 'Ada', 'locally it works');
    is(whoami($t, $c, 'Sec-Fetch-Site' => 'cross-site'), 'Ada', 'also when another site links to the app');

    is(whoami($t, $c, 'X-Forwarded-For' => '203.0.113.9'), undef, 'not through a proxy');
    is(whoami($t, $c, Host => 'rebound.evil.test'), undef, 'not under another host name');
    is(whoami(app(studio => 0), $c), undef, 'not with Studio off');
    is(whoami(app(dev => 0), $c), undef, 'not outside dev');

    (my $forged = $c) =~ s/.\z/x/;
    is(whoami($t, $forged), undef, 'not with a bad signature');
    my $session = Lyn::Auth->encode_session({ account => '1' });
    is(whoami($t, "lyn_impersonate=$session"), undef, 'a session token is not an impersonation token');
    (my $as_session = $c) =~ s/\Alyn_impersonate/lyn_session/;
    is(whoami($t, $as_session), undef, 'and the other way round');

    {
        local $ENV{LYN_ENV} = 'production';
        is(whoami(app(), $c), undef, 'never in production, even with a valid cookie');
        ok(!eval { Lyn::Auth->impersonation_cookie(1); 1 }, 'production makes none');
    }
};

subtest 'accounts_resolver, for users kept elsewhere' => sub {
    seed();
    Lyn::Auth->configure(accounts_resolver => sub {
        return [ { id => 'u-9', full_name => 'Linus', email => 'Linus@example.test', name => 'Linus', password => 'x' }, 'junk' ];
    });
    my $t = app();
    is_deeply([ map { $_->{id} } @{ $t->get($API)->json_body->{accounts} } ], ['u-9'], 'its accounts are listed');
    start($t, { email => 'linus@example.test' })->assert_ok;
    is(whoami($t, cookie_of($t)), 'Linus', 'and can be impersonated');
    is(start($t, { id => 2 })->status, 404, 'the users table is not used then');
    Lyn::Auth->configure(accounts_resolver => sub { [ map { { id => $_ } } 1 .. 80 ] });
    is(scalar(@{ Lyn::Auth->impersonatable_accounts(50) }), 50, 'the limit applies');
    is(Lyn::Auth->find_account(id => 77)->{id}, 77, 'an account past it can still be found');
};

subtest 'the Studio page has the tab' => sub {
    my $html = app()->get('/_lyn/studio')->body;
    like($html, qr/data-tab="auth"/, 'Auth tab');
    like($html, qr/id="tb-user"/, 'current user in the top bar');
};

Lyn::Auth->reset;
Lyn::Db->reset;
done_testing;
