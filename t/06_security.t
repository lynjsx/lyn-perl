use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(encode_json decode_json);

use Lyn::Testing::AppTester;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Http::UploadedFile;
use Lyn::Runtime::Helpers ();
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::LiveHub;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Mail;
use Lyn::Service;
use Lyn::Storage;
use Lyn::Queue;

# Findings referenced below are numbered as in feedback/feedback1.md.
Lyn::Auth->secret('test-secret-0123456789abcdef0123456789abcdef');

sub write_file ($path, $content) {
    open my $fh, '>', $path or die "$path: $!";
    print $fh $content;
    close $fh;
}

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages/admin", "$dir/ui/api", "$dir/public/.git", "$dir/public/assets");
write_file("$dir/public/.env", "SECRET=1\n");
write_file("$dir/public/.git/config", "[core]\n");
write_file("$dir/public/assets/app.css", "body{}\n");
my $outside = tempdir(CLEANUP => 1);
write_file("$outside/secret.txt", "outside\n");
symlink("$outside/secret.txt", "$dir/public/assets/link.txt");

write_file("$dir/ui/pages/index.lynp", <<'LYNP');
sub ping() {
    return 'pong';
}

sub _private_helper() {
    return 'leaked';
}

sub boom() {
    die "secret path /srv/app/lib/Thing.pm line 42\n";
}

auth('admin');
sub admin_only() {
    return 'admin-ok';
}

sub Home() {
    return <a href={Page->query('u') // '/'}>Link</a>;
}
LYNP

write_file("$dir/ui/pages/admin/index.lynp", <<'LYNP');
auth('admin');
sub AdminHome() {
    return <h1>Admin area</h1>;
}
LYNP

# (only functions some browser code calls answer at /_lyn/rpc)
write_file("$dir/ui/api/callers.lynp", <<'LYNP');
sub Callers() {
    return <button onClick={sub { ping(); boom(); admin_only(); }}>x</button>;
}
LYNP

write_file("$dir/ui/api/endpoints.lynp", <<'LYNP');
route('/api/remove', methods => ['POST']);
auth('admin');
sub remove_all() {
    return { removed => 1 };
}

route('/api/limited', methods => ['GET']);
rate_limit(max => 1, per => 60);
sub limited() {
    return { ok => 1 };
}
LYNP

my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 0);

# --- #3 Studio is off in production and loopback-only in dev ---------------------------------------
$t->get('/_lyn/studio')->assert_status(404);
{
    my $dev = Lyn::Testing::AppTester->from_dir($dir, dev => 1);
    $dev->get('/_lyn/studio/api/overview')->assert_ok;
    my $remote = Lyn::Http::Request->new(method => 'GET', path => '/_lyn/studio/api/overview', remote_addr => '10.1.2.3');
    is($dev->app->handle($remote)->status, 403, '#3 Studio refuses non-loopback clients');
    my $proxied = Lyn::Http::Request->new(method => 'GET', path => '/_lyn/studio/api/overview',
        remote_addr => '127.0.0.1', headers => { 'X-Forwarded-For' => '203.0.113.9' });
    is($dev->app->handle($proxied)->status, 403, '#3 Studio refuses proxied clients');
    $dev->post_json('/_lyn/studio/api/live/send', { channel => 'x' })->assert_status(403);
}

# --- #6 RPC requires X-Lyn-Rpc and same-origin ----------------------------------------------------
$t->post_json('/_lyn/rpc', { fn => 'ping', args => [] })->assert_status(403);
$t->rpc('ping')->assert_ok->assert_json_path('result', 'pong');
$t->rpc('ping', [], headers => { Origin => 'https://evil.example', Host => 'app.example' })->assert_status(403);
$t->rpc('ping', [], headers => { Origin => 'https://app.example', Host => 'app.example' })->assert_ok;
$t->rpc('ping', [], headers => { 'Sec-Fetch-Site' => 'cross-site' })->assert_status(403);

# --- #7 private helpers are never RPC-callable ----------------------------------------------------
$t->rpc('_private_helper')->assert_status(404);
$t->rpc('remove_all')->assert_status(404);

# --- #8 auth('admin') fails closed ----------------------------------------------------------------
$t->rpc('admin_only')->assert_status(401);
$t->rpc('admin_only', [], user => { id => 2, role => 'user' })->assert_status(403);
$t->rpc('admin_only', [], user => { id => 1, roles => ['admin'] })->assert_ok;

# --- #9 endpoint ability + rate limit -------------------------------------------------------------
$t->post_json('/api/remove', {}, user => { id => 2, role => 'user' })->assert_status(403);
$t->post_json('/api/remove', {}, user => { id => 1, role => 'admin' })->assert_ok;
$t->get('/api/limited')->assert_ok;
$t->get('/api/limited')->assert_status(429);
ok($t->header('Retry-After'), '#9 429 carries Retry-After');

# --- #10 page auth ---------------------------------------------------------------------------------
$t->get('/admin')->assert_status(401)->assert_dont_see('Admin area');
$t->get('/admin', user => { id => 2, role => 'user' })->assert_status(403);
$t->get('/admin', user => { id => 1, role => 'admin' })->assert_ok->assert_see('Admin area');
{
    my $lp = Lyn::Testing::AppTester->from_dir($dir, dev => 0, login_path => '/login');
    $lp->get('/admin?tab=1')->assert_status(302);
    is($lp->header('Location'), '/login?next=/admin%3Ftab%3D1', '#10 redirect to login_path with next');
}

# --- #20 production errors are generic, batch included --------------------------------------------
{
    local $SIG{__WARN__} = sub {};
    $t->rpc('boom')->assert_status(500)->assert_dont_see('/srv/app');
    $t->post_json('/_lyn/rpc', { batch => [ { fn => 'boom' }, { fn => 'ping' } ] }, headers => { 'X-Lyn-Rpc' => '1' })->assert_ok;
    my $b = $t->json_body->{results};
    is($b->[0]{error}, 'Internal server error', '#20 batch error is generic in production');
    is($b->[1]{result}, 'pong', 'batch still runs later calls');
}

# --- #19 limits --------------------------------------------------------------------------------------
$t->post_json('/_lyn/rpc', { batch => [ map { { fn => 'ping' } } 1 .. 26 ] }, headers => { 'X-Lyn-Rpc' => '1' })->assert_status(413);
{
    my $small = Lyn::Http::App->from_dir($dir, dev => 0, max_body_size => 64);
    my $psgi = $small->to_psgi;
    my $body = 'x' x 1000;
    open my $in, '<', \$body;
    my $res = $psgi->({ REQUEST_METHOD => 'POST', PATH_INFO => '/_lyn/rpc', CONTENT_LENGTH => 1000,
                        CONTENT_TYPE => 'application/json', 'psgi.input' => $in, HTTP_X_LYN_RPC => '1' });
    is($res->[0], 413, '#19 oversized body -> 413 without reading it');

    # The visitor went away in the middle: half a request is not the request
    for ([ '{"fn":"ping"}', 13, 200 ], [ '{"fn":"ping"}', 14, 400 ], [ '', 14, 400 ]) {
        my ($came, $length, $status) = @$_;
        open my $part, '<', \$came;
        my $r = $small->to_psgi->({ REQUEST_METHOD => 'POST', PATH_INFO => '/_lyn/rpc', CONTENT_LENGTH => $length,
                                   CONTENT_TYPE => 'application/json', 'psgi.input' => $part, HTTP_X_LYN_RPC => '1' });
        is($r->[0], $status, length($came) . " of $length bytes of a body came");
    }
}

# --- #4 / #5 live channels -------------------------------------------------------------------------
my $hub = Lyn::Runtime::LiveHub->global;
$hub->notify('private:secret', { card => '4111' });
$hub->notify('news', { title => 'hello' });
$t->get('/_lyn/live?cursor=0')->assert_ok;
is_deeply($t->json_body->{events}, [], '#4 no channels -> no events');
$t->get('/_lyn/live?channels=private:secret&cursor=0')->assert_status(403);
$t->get('/_lyn/live?channels=news&cursor=0&grants=forged.deadbeef')->assert_status(403);
my $grant = Lyn::Runtime::LiveHub->sign_grant(['news']);
$t->get("/_lyn/live?channels=news&grants=$grant&cursor=0")->assert_ok;
ok((grep { $_->{channel} eq 'news' } @{ $t->json_body->{events} }), '#5 signed grant opens exactly its channel');
$t->get("/_lyn/live?channels=news,private:secret&grants=$grant&cursor=0")->assert_status(403);
$hub->authorize('private:*', sub ($user, $ch, $req) { $user && $user->{id} == 1 });
$t->get('/_lyn/live?channels=private:secret&cursor=0', user => { id => 2 })->assert_status(403);
$t->get('/_lyn/live?channels=private:secret&cursor=0', user => { id => 1 })->assert_ok;
$hub->allow('public-feed');
$t->get('/_lyn/live?channels=public-feed&cursor=0')->assert_ok;

# --- #16 / #17 output encoding ---------------------------------------------------------------------
$t->get('/?u=javascript:alert(1)')->assert_ok->assert_dont_see('javascript:')->assert_see('about:blank#blocked');
$t->get('/?u=/profile')->assert_ok->assert_see('href="/profile"');
like(Lyn::Runtime::Helpers::_lyn_render_attr('src', "jav\x09ascript:x"), qr/about:blank/, '#16 obfuscated scheme blocked');
like(Lyn::Runtime::Helpers::_lyn_render_attr('href', 'data:text/html,<b>'), qr/about:blank/, '#16 data:text/html blocked');
my $ctx = Lyn::Runtime::ComponentContext->new;
$ctx->register_island(id => 'i1"><x', comp => 'X', state => { s => '</script><!--<script>' });
my $st = $ctx->render_state_scripts;
unlike($st, qr{</script><!--}, '#17 state JSON cannot close or comment the script');
like($st, qr/data-pe-state="i1x"/, '#17 island id sanitized');

# --- #15 header injection -------------------------------------------------------------------------
ok(!eval { Lyn::Http::Response->redirect("/ok\r\nSet-Cookie: pwned=1"); 1 }, '#15 no redirect to an address with CR/LF');
my $r = Lyn::Http::Response->new(headers => { Location => "/ok\r\nSet-Cookie: pwned=1" });
unlike($r->header('Location'), qr/[\r\n]/, '#15 CR/LF stripped from header values');
my $psgi_res = Lyn::Http::Response->new(headers => { "Bad\r\nName" => 'x', 'Good' => "a\nb" })->to_psgi;
my %h = @{ $psgi_res->[1] };
ok(!exists $h{"Bad\r\nName"}, '#15 invalid header names dropped');
is($h{Good}, 'ab', '#15 header value cleaned');

# --- #23 / #24 / #27 static files, headers, health -------------------------------------------------
$t->get('/.env')->assert_status(404);
$t->get('/.git/config')->assert_status(404);
$t->get('/assets/app.css')->assert_ok;
is($t->header('X-Content-Type-Options'), 'nosniff', '#24 nosniff default header');
$t->get('/assets/link.txt')->assert_status(404)->assert_dont_see('outside');
$t->get('/_lyn/health')->assert_ok;
ok(!exists $t->json_body->{perl}, '#27 health hides versions in production');

# --- #2 / #13 / #14 / #28 auth primitives ---------------------------------------------------------
{
    local $ENV{LYN_ENV} = 'production';
    local $Lyn::Auth::SECRET;
    local $ENV{LYN_APP_SECRET};
    ok(!eval { Lyn::Auth->secret; 1 }, '#2 production refuses a missing secret');
    $ENV{LYN_APP_SECRET} = 'short';
    ok(!eval { Lyn::Auth->secret; 1 }, '#2 production refuses a short secret');
    like(Lyn::Auth->session_cookie('abc'), qr/HttpOnly.*Secure.*SameSite=Lax/, '#28 session cookie flags');
}
is(length(Lyn::Auth->random_bytes(48)), 48, '#13 random_bytes length');
my $weak = 'pbkdf2$0$' . ('a' x 32) . '$' . ('b' x 64);
is(Lyn::Auth->verify_password('x', $weak), 0, '#14 zero-iteration hash rejected');
my $huge = 'pbkdf2$99999999$' . ('a' x 32) . '$' . ('b' x 64);
is(Lyn::Auth->verify_password('x', $huge), 0, '#14 absurd iteration hash rejected');
my $fast = Lyn::Auth->hash_password('pw', iterations => 1000);
is(Lyn::Auth->verify_password('pw', $fast), 1, 'low-cost hash still verifies');
is(Lyn::Auth->needs_rehash($fast), 1, '#14 needs_rehash flags weak hashes');
{
    use MIME::Base64 qw(encode_base64url);
    use Digest::SHA qw(hmac_sha256_hex);
    my $b64 = encode_base64url(encode_json({ id => 1 }));
    my $tok = "$b64." . hmac_sha256_hex($b64, Lyn::Auth->secret);
    is(Lyn::Auth->decode_session($tok), undef, 'session without _exp rejected');
}
{
    my $csrf = Lyn::Http::App->from_dir($dir, dev => 0);
    $csrf->use(Lyn::Auth->csrf_middleware(except => ['/_lyn/rpc']));
    my $ct = Lyn::Testing::AppTester->new(app => $csrf);
    $ct->get('/_lyn/health')->assert_ok;
    my ($tok) = ($ct->header('Set-Cookie') // '') =~ /XSRF-TOKEN=([^;]+)/;
    ok($tok, '#28 csrf_middleware issues XSRF-TOKEN');
    $ct->post_json('/api/remove', {}, user => { role => 'admin' })->assert_status(419);
    $ct->post_json('/api/remove', {}, user => { role => 'admin' },
        headers => { Cookie => "XSRF-TOKEN=$tok", 'X-XSRF-TOKEN' => $tok })->assert_ok;
}

# --- #12 service signatures ------------------------------------------------------------------------
{
    my $body  = '{"fn":"ping","args":[]}';
    my $ts    = time();
    my %o     = (method => 'POST', path => '/_lyn/rpc');
    my $nonce = 'n' x 32;
    my $sig   = Lyn::Service->sign_request($body, 'svc', $ts, %o, nonce => $nonce);
    is(Lyn::Service->verify_request($body, $sig, $ts, 'svc', %o, nonce => $nonce), 1, '#12 fresh signed request verifies');
    is(Lyn::Service->verify_request($body, $sig, $ts, 'svc', %o, nonce => $nonce), 0, 'H-18 same nonce twice is a replay');
    is(Lyn::Service->verify_request($body, $sig, $ts - 3600, 'svc', %o, nonce => 'm' x 32), 0, '#12 replayed timestamp rejected');
    my $old = Lyn::Service->sign_request($body, 'svc', $ts - 3600, %o, nonce => 'o' x 32);
    is(Lyn::Service->verify_request($body, $old, $ts - 3600, 'svc', %o, nonce => 'o' x 32), 0, '#12 stale signature rejected');

    my $svc = Lyn::Http::App->from_dir($dir, dev => 0, service_secret => 'svc', require_service_signature => 1);
    my $mk = sub (%h) {
        Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', body => $body,
            headers => { 'Content-Type' => 'application/json', 'X-Lyn-Rpc' => '1', %h });
    };
    is($svc->handle($mk->())->status, 401, '#12 unsigned RPC refused when signatures are required');
    my $h1 = Lyn::Service->signed_headers($body, 'svc', %o);
    is($svc->handle($mk->(%$h1))->status, 200, '#12 signed RPC accepted');
    is($svc->handle($mk->(%$h1))->status, 401, 'H-18 replaying the exact signed RPC is refused');
    my $h2 = Lyn::Service->signed_headers($body, 'svc', %o);
    is($svc->handle($mk->(%$h2, 'X-Lyn-Service-Ts' => $h2->{'X-Lyn-Service-Ts'} + 1))->status, 401, '#12 tampered timestamp refused');
    my $h3 = Lyn::Service->signed_headers($body, 'svc', method => 'POST', path => '/other');
    is($svc->handle($mk->(%$h3))->status, 401, 'H-18 signature for another path refused');
}

# --- #11 SMTP ---------------------------------------------------------------------------------------
ok(!eval { Lyn::Mail::SmtpDriver::_clean_addr("a\@x.io>\r\nRCPT TO:<victim\@y.io"); 1 }, '#11 CRLF in address rejected');
is(Lyn::Mail::SmtpDriver::_dot_stuff("hi\n.\nMAIL FROM:<x>\n"), "hi\r\n..\r\nMAIL FROM:<x>\r\n", '#11 body dot-stuffed and CRLF-normalised');
unlike(Lyn::Mail::SmtpDriver::_header_text("Hi\r\nBcc: evil\@x.io"), qr/[\r\n]/, '#11 subject CR/LF stripped');

# --- #25 / storage ---------------------------------------------------------------------------------
is(Lyn::Http::UploadedFile->new(filename => '../../etc/passwd')->filename, 'passwd', '#25 upload filename is a basename');
{
    my $root = tempdir(CLEANUP => 1);
    my $disk = Lyn::Storage::LocalDisk->new(root => $root);
    symlink($outside, "$root/escape");
    ok(!eval { $disk->get('escape/secret.txt'); 1 }, 'LocalDisk refuses symlink escapes');
    my $s3 = Lyn::Storage::S3Disk->new(bucket => 'b', access_key => 'k', secret_key => 's', region => 'us-east-1');
    ok(!eval { $s3->signed_url('a/../other/key'); 1 }, 'S3 key with .. refused');
    is($s3->{verify_ssl}, 1, '#18 S3 verifies TLS by default');
}

# --- #13 queue ids -----------------------------------------------------------------------------------
{
    Lyn::Queue->reset;
    my $id = Lyn::Queue->dispatch('noop');
    like($id, qr/\Ajob_[0-9a-f]{24}\z/, '#13 job id carries 96 random bits');
    Lyn::Queue->reset;
}

# --- #1 sqlite CLI quoting --------------------------------------------------------------------------
SKIP: {
    skip 'sqlite3 CLI not available', 6 unless system('sqlite3 -version >/dev/null 2>&1') == 0;
    my $db   = tempdir(CLEANUP => 1) . '/t.db';
    my $flag = tempdir(CLEANUP => 1) . '/pwned';
    my $conn = Lyn::Db->connect($db, name => 'sec');
    $conn->execute('CREATE TABLE notes (id INTEGER PRIMARY KEY, a TEXT, b TEXT);');
    my $a = "x\0";
    my $b = "\n'); CREATE TABLE pwned(x); --\n.shell touch $flag\n";
    my $id = $conn->table('notes')->insert({ a => $a, b => $b });
    ok(!-e $flag, '#1 no sqlite3 dot-command executed');
    my $tables = $conn->query("SELECT name FROM sqlite_master WHERE type='table' AND name='pwned';");
    is(scalar(@$tables), 0, '#1 no injected statement executed');
    my $row = $conn->table('notes')->where('id', $id)->first;
    is($row->{b}, $b, '#1 multi-line value round-trips verbatim');
    is($conn->table('notes')->where('b', $b)->count, 1, '#1 hex-cast text compares equal');
    ok(!eval { $conn->execute('SELECT * FROM missing WHERE x = ?', ['s3cr3t']); 1 } && $@ !~ /s3cr3t/,
       '#20 SQL errors do not echo bound values');
    # Tenant filter between two attacker-controlled values must survive (NUL used to drop it)
    $conn->execute('CREATE TABLE docs (id INTEGER PRIMARY KEY, title TEXT, user_id INTEGER, tag TEXT);');
    $conn->table('docs')->insert($_) for ({ title => 'mine', user_id => 1, tag => 'a' }, { title => 'theirs', user_id => 2, tag => 'b' });
    my $rows = $conn->table('docs')->where('title', 'LIKE', "%\0")->where('user_id', 1)->where('tag', '!=', "\n")->get;
    ok(!(grep { $_->{title} eq 'theirs' } @$rows), '#1 NUL/newline values cannot strip the user_id condition');
    Lyn::Db->reset;
}

done_testing;
