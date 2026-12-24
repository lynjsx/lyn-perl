use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(encode_json decode_json);
use Time::HiRes qw(time);

use Lyn::Testing::AppTester;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Http::UploadedFile;
use Lyn::Runtime::Helpers ();
use Lyn::Runtime::Page;
use Lyn::Compiler::FileCompiler;
use Lyn::Config;
use Lyn::Auth;
use Lyn::AdminPanel;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Storage;

# Regression tests for the cross-port hardening baseline; item numbers (H-NN) match
# feedback/hardening-baseline.md.
my $SECRET = 'test-secret-0123456789abcdef0123456789abcdef';
Lyn::Auth->secret($SECRET);

sub write_file ($path, $content) {
    open my $fh, '>', $path or die "$path: $!";
    print $fh $content;
    close $fh;
}

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages", "$dir/ui/api");
write_file("$dir/ui/pages/index.lynp", <<'LYNP');
sub add($a, $b = 0) {
    return $a + $b;
}

sub Home() {
    return <p onClick={sub { add(1); }}>home</p>;
}
LYNP
write_file("$dir/ui/pages/away.lynp", <<'LYNP');
sub Away() {
    Page->redirect('https://evil.example/');
    return <p>away</p>;
}
LYNP
write_file("$dir/ui/api/endpoints.lynp", <<'LYNP');
route('/api/save', methods => ['POST']);
sub save_note($req) {
    return { saved => 1 };
}
LYNP

sub req (%o) {
    my ($path, $qs) = split /\?/, $o{path}, 2;
    return Lyn::Http::Request->new(
        method       => $o{method} // 'GET',
        path         => $path,
        query_string => $qs // '',
        headers      => $o{headers} // {},
        body         => $o{body} // '',
        remote_addr  => $o{remote_addr} // '127.0.0.1',
        secure       => $o{secure},
    );
}

my $dev  = Lyn::Http::App->from_dir($dir, dev => 1);
my $prod = Lyn::Http::App->from_dir($dir, dev => 0);

# --- H-01 dev tools: Host (DNS rebinding), cross-site, loopback -------------------------------------
{
    my $ov = '/_lyn/studio/api/overview';
    is($dev->handle(req(path => $ov, headers => { Host => '127.0.0.1:8083' }))->status, 200, 'H-01 Studio answers a local Host');
    is($dev->handle(req(path => $ov, headers => { Host => 'localhost:8083' }))->status, 200, 'H-01 Studio answers localhost');
    is($dev->handle(req(path => $ov, headers => { Host => 'rebind.evil.example:8083' }))->status, 403,
        'H-01 Studio refuses a foreign Host header (DNS rebinding)');
    is($dev->handle(req(path => $ov, headers => { Host => '127.0.0.1:8083', 'Sec-Fetch-Site' => 'cross-site' }))->status, 403,
        'H-01 Studio refuses Sec-Fetch-Site: cross-site');
    is($dev->handle(req(path => $ov, headers => { Host => '127.0.0.1:8083', Origin => 'https://evil.example' }))->status, 403,
        'H-01 Studio refuses a cross-origin Origin');
    is($dev->handle(req(path => '/_lyn/hmr', headers => { Host => '127.0.0.1:8083' }))->status, 200, 'H-01 HMR answers loopback');
    is($dev->handle(req(path => '/_lyn/hmr', remote_addr => '192.168.1.20'))->status, 403, 'H-01 HMR refuses non-loopback peers');
    is($dev->handle(req(path => '/_lyn/hmr', headers => { Host => 'evil.example' }))->status, 403, 'H-01 HMR refuses a foreign Host');
}

# --- H-02 production wins over dev/studio flags -----------------------------------------------------
{
    local $ENV{LYN_ENV} = 'production';
    local $SIG{__WARN__} = sub { };
    my $cfg = Lyn::Config->new(root => $dir, dev => 1, studio => 1);
    is($cfg->dev, 0, 'H-02 dev => 1 is ignored in production');
    is($cfg->studio, 0, 'H-02 studio => 1 is ignored in production');
    my $app = Lyn::Http::App->from_dir($dir);
    $app->hot;
    is($app->config->dev, 0, 'H-02 hot() does not enable dev mode in production');
}

# --- H-03 no known development secret ---------------------------------------------------------------
{
    my $tmp = tempdir(CLEANUP => 1);
    my $file = "$tmp/cache/dev-secret";
    my $prev_file = Lyn::Auth->dev_secret_file;
    local $Lyn::Auth::SECRET = undef;
    local $ENV{LYN_APP_SECRET};
    local $ENV{LYN_ENV} = 'development';
    local $SIG{__WARN__} = sub { };
    Lyn::Auth->use_dev_secret_file($file);
    my $s = Lyn::Auth->secret;
    isnt($s, 'lyn-dev-secret-change-in-production', 'H-03 the old hardcoded dev secret is gone');
    cmp_ok(length($s), '>=', 32, 'H-03 dev secret is at least 32 bytes');
    ok(-f $file, 'H-03 dev secret is kept per project');
    is((stat($file))[2] & 07777, 0600, 'H-03 dev secret file is mode 0600');
    Lyn::Auth->use_dev_secret_file($file);
    is(Lyn::Auth->secret, $s, 'H-03 the per-project secret survives a restart');
    Lyn::Auth->use_dev_secret_file(undef);
    my $a = Lyn::Auth->secret;
    Lyn::Auth->use_dev_secret_file(undef);
    isnt(Lyn::Auth->secret, $a, 'H-03 without a file the dev secret is random');
    Lyn::Auth->use_dev_secret_file($prev_file);
}
Lyn::Auth->secret($SECRET);

# --- H-05 security headers --------------------------------------------------------------------------
{
    my $res = $prod->handle(req(path => '/'));
    is($res->header('Cross-Origin-Opener-Policy'), 'same-origin', 'H-05 COOP same-origin by default');
    ok(!defined $res->header('Strict-Transport-Security'), 'H-05 no HSTS unless enabled');
    my $hsts = Lyn::Http::App->from_dir($dir, dev => 0, hsts => 1);
    ok(!defined $hsts->handle(req(path => '/'))->header('Strict-Transport-Security'), 'H-05 no HSTS over plain HTTP');
    like($hsts->handle(req(path => '/', secure => 1))->header('Strict-Transport-Security') // '', qr/max-age=31536000/,
        'H-05 HSTS on HTTPS when enabled');
    my $over = Lyn::Http::Response->html('x', headers => { 'Cross-Origin-Opener-Policy' => 'unsafe-none' });
    $prod->_apply_security_headers($over);
    is($over->header('Cross-Origin-Opener-Policy'), 'unsafe-none', 'H-05 apps can override the default');
}

# --- H-06 request limits ----------------------------------------------------------------------------
{
    my $big = encode_json({ fn => 'add', args => [ 'x' x (1024 * 1024 + 10) ] });
    my $res = $prod->handle(req(method => 'POST', path => '/_lyn/rpc', body => $big,
        headers => { 'Content-Type' => 'application/json', 'X-Lyn-Rpc' => '1' }));
    is($res->status, 413, 'H-06 RPC JSON above max_json_body (1 MiB) gets 413');
    my $deep = ('[' x 100) . (']' x 100);
    my $r = req(method => 'POST', path => '/x', body => $deep, headers => { 'Content-Type' => 'application/json' });
    ok(!eval { $r->json; 1 } && $@->status == 400, 'H-06 JSON nested deeper than 64 levels is refused (a 400)');
    my $form = join('&', map { "f$_=1" } 1 .. 1001);
    my $fr = req(method => 'POST', path => '/x', body => $form, headers => { 'Content-Type' => 'application/x-www-form-urlencoded' });
    ok(!eval { $fr->form; 1 } && $@->status == 413, 'H-06 more than 1000 form fields is a 413');
    my $ok = req(method => 'POST', path => '/x', body => 'a=1&b=2', headers => { 'Content-Type' => 'application/x-www-form-urlencoded' });
    is($ok->form->{b}, 2, 'H-06 normal forms still parse');
    my $mp = join('', map { "--B\r\nContent-Disposition: form-data; name=\"f$_\"\r\n\r\n1\r\n" } 1 .. 1001) . "--B--\r\n";
    my $mr = req(method => 'POST', path => '/x', body => $mp, headers => { 'Content-Type' => 'multipart/form-data; boundary=B' });
    ok(!eval { $mr->form; 1 } && $@->status == 413, 'H-06 more than 1000 multipart parts is a 413');
}

# --- H-07 CSRF on route() endpoints -----------------------------------------------------------------
{
    my %form = (method => 'POST', path => '/api/save', body => 'a=1',
        headers => { 'Content-Type' => 'application/x-www-form-urlencoded', Host => 'app.example' });
    is($prod->handle(req(%form, headers => { %{ $form{headers} }, Origin => 'https://evil.example' }))->status, 403,
        'H-07 cross-site form POST to an endpoint is rejected');
    is($prod->handle(req(%form, headers => { %{ $form{headers} }, 'Sec-Fetch-Site' => 'cross-site' }))->status, 403,
        'H-07 Sec-Fetch-Site: cross-site POST is rejected');
    is($prod->handle(req(%form, headers => { %{ $form{headers} }, Origin => 'https://app.example' }))->status, 200,
        'H-07 same-origin POST passes');
    is($prod->handle(req(%form))->status, 200, 'H-07 server-to-server POST (no Origin) passes');
    my $trusting = Lyn::Http::App->from_dir($dir, dev => 0, trusted_origins => ['https://admin.example/']);
    is($trusting->handle(req(%form, headers => { %{ $form{headers} }, Origin => 'https://admin.example' }))->status, 200,
        'H-07 trusted_origins admits a listed front end');
}

# --- H-09 open redirects ----------------------------------------------------------------------------
{
    for my $bad ('https://evil.example/', '//evil.example/x', '/\\evil.example', "/\t/evil.example", ' javascript:alert(1)', 'HTTP://x') {
        ok(!eval { Lyn::Http::Response->redirect($bad); 1 }, "H-09 redirect refuses " . ($bad =~ s/\t/\\t/r));
    }
    is(Lyn::Http::Response->redirect('/dashboard?x=1')->header('Location'), '/dashboard?x=1', 'H-09 local redirect allowed');
    is(Lyn::Http::Response->redirect('https://idp.example/auth', allow_external => 1)->status, 302, 'H-09 allow_external opts in');
    my $page = do { local $SIG{__WARN__} = sub { }; $prod->handle(req(path => '/away')) };
    is($page->status, 500, 'H-09 Page->redirect to another origin fails instead of redirecting');
    ok(!defined $page->header('Location'), 'H-09 no Location header for the refused redirect');

    my $guarded_dir = tempdir(CLEANUP => 1);
    make_path("$guarded_dir/ui/pages");
    write_file("$guarded_dir/ui/pages/index.lynp", "sub Home() {\n    return <p>x</p>;\n}\n");
    write_file("$guarded_dir/ui/pages/[...rest].lynp", "auth();\nsub Rest(\$rest) {\n    return <p>s</p>;\n}\n");
    my $lp = Lyn::Http::App->from_dir($guarded_dir, dev => 0, login_path => '/login');
    my $res = $lp->handle(req(path => '//evil.example'));
    is($res->status, 302, 'H-09 guarded page redirects to login');
    unlike($res->header('Location') // '', qr{next=//}, 'H-09 login next= is never protocol-relative');
}

# --- H-11 / H-17 session purpose and server-side revocation -----------------------------------------
{
    my $tok = Lyn::Auth->encode_session({ id => 7, role => 'member' });
    is(Lyn::Auth->decode_session($tok)->{id}, 7, 'H-11 session decodes');
    ok(Lyn::Auth->revoke_session($tok), 'H-11 revoke_session');
    is(Lyn::Auth->decode_session($tok), undef, 'H-11 a revoked token is rejected');

    my $t2 = Lyn::Auth->encode_session({ id => 8 });
    Lyn::Auth->revoke_user_sessions(8);
    is(Lyn::Auth->decode_session($t2), undef, 'H-11 revoke_user_sessions ends older sessions');
    select(undef, undef, undef, 0.01);
    my $t3 = Lyn::Auth->encode_session({ id => 8 });
    is(Lyn::Auth->decode_session($t3)->{id}, 8, 'H-11 sessions issued afterwards work');

    my $admin_tok = Lyn::Auth->encode_session({ id => 1, role => 'admin', _lyn_admin => 1 }, purpose => 'lyn.admin');
    is(Lyn::Auth->decode_session($admin_tok), undef, 'H-17 an admin-console token is not an app session');
    my $app_tok = Lyn::Auth->encode_session({ id => 1, role => 'admin', _lyn_admin => 1 });
    my $r = req(path => '/_lyn/admin', headers => { Cookie => "lyn_admin_session=$app_tok" });
    is(Lyn::AdminPanel->decode_admin_cookie($r), undef, 'H-17 an app session is not an admin-console token');
    my $r2 = req(path => '/_lyn/admin', headers => { Cookie => "lyn_admin_session=$admin_tok" });
    is(Lyn::AdminPanel->decode_admin_cookie($r2)->{id}, 1, 'H-17 the admin token decodes for its own purpose');
}

# --- H-14 bounded admin login buckets ---------------------------------------------------------------
{
    Lyn::AdminPanel->reset_rate_limits;
    Lyn::AdminPanel::_login_rate_attempt("10.0.$_") for 1 .. 10_000;
    my ($ok) = Lyn::AdminPanel::_login_rate_attempt('10.9.9.9');
    is($ok, 0, 'H-14 a flood of new IPs cannot grow the login bucket table without bound');
    Lyn::AdminPanel->reset_rate_limits;
}

# --- H-15 timing-safe unknown user and rehash on login ----------------------------------------------
{
    my $db_dir = tempdir(CLEANUP => 1);
    Lyn::Db->connect("$db_dir/u.sqlite3");
    Lyn::Db->connection->execute('CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, email TEXT, password_hash TEXT, role TEXT)');
    Lyn::Db->table('users')->insert({ name => 'Ann', email => 'ann@example.com', role => 'admin',
        password_hash => Lyn::Auth->hash_password('pw-123456', iterations => 1000) });
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my $login = sub ($email, $pw) {
        $app->handle(req(method => 'POST', path => '/_lyn/admin/api/login',
            headers => { 'X-Lyn-Admin' => '1', 'Content-Type' => 'application/json' },
            body => encode_json({ email => $email, password => $pw })));
    };
    my $t0 = time();
    is($login->('nobody@example.com', 'x')->status, 401, 'H-15 unknown user is refused');
    cmp_ok(time() - $t0, '>=', 0.15, 'H-15 unknown user costs a full-strength hash check (no timing oracle)');
    is($login->('ann@example.com', 'pw-123456')->status, 200, 'H-15 valid login');
    my $row = Lyn::Db->table('users')->where('email', 'ann@example.com')->first;
    like($row->{password_hash}, qr/\Apbkdf2\$600000\$/, 'H-15 weak stored hash is upgraded on login');
    ok(Lyn::Auth->verify_password('pw-123456', $row->{password_hash}), 'H-15 rehashed password still verifies');

    # H-11: admin logout revokes the cookie server-side
    my $ok = $login->('ann@example.com', 'pw-123456');
    my ($cookie) = ($ok->header('Set-Cookie') // '') =~ /(lyn_admin_session=[^;]+)/;
    my $schema = sub { $app->handle(req(path => '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => '1', Cookie => $cookie }))->status };
    is($schema->(), 200, 'H-11 admin cookie works before logout');
    $app->handle(req(method => 'POST', path => '/_lyn/admin/api/logout', headers => { 'X-Lyn-Admin' => '1', Cookie => $cookie }));
    is($schema->(), 401, 'H-11 a copied admin cookie stops working after logout');
    Lyn::Db->reset;
}

# --- H-18 split API nodes need a key in production --------------------------------------------------
{
    local $ENV{LYN_ENV} = 'production';
    local $ENV{LYN_SPLIT_ROLE} = 'api';
    local $ENV{LYN_SERVICE_SECRET};
    ok(!eval { Lyn::Http::App->from_dir($dir); 1 }, 'H-18 --split=api refuses to start in production without a service secret');
    like($@, qr/LYN_SERVICE_SECRET/, 'H-18 the error names the missing setting');
}

# --- H-21 mass assignment ---------------------------------------------------------------------------
{
    package HbOpenModel { our @ISA = ('Lyn::Db::Model'); sub table_name { 'notes' } }
    package HbFillModel { our @ISA = ('Lyn::Db::Model'); sub table_name { 'notes' } sub fillable { qw(title) } }
    package HbGuardModel { our @ISA = ('Lyn::Db::Model'); sub table_name { 'notes' } sub guarded { qw(id role) } }
    ok(!eval { HbOpenModel->assignable({ title => 'x' }); 1 }, 'H-21 a model without fillable/guarded refuses mass assignment');
    is_deeply(HbFillModel->assignable({ ' Title' => 'y', role => 'admin', is_admin => 1 }), { title => 'y' },
        'H-21 fillable keeps only listed columns (normalized to their declared name)');
    is_deeply(HbGuardModel->assignable({ title => 'x', ROLE => 'admin', 'r-ole' => 'admin', ' id' => 9 }), { title => 'x' },
        'H-21 guarded names match trimmed, case-folded and quote_ident-normalized keys');
}

# --- H-23 validation --------------------------------------------------------------------------------
{
    my $v = \&Lyn::Runtime::Helpers::validate;
    ok(eval { $v->({ qty => 5 }, { qty => 'required|int|min:1|max:10' }); 1 }, 'H-23 int 5 within min:1/max:10');
    ok(!eval { $v->({ qty => 50 }, { qty => 'required|int|max:10' }); 1 }, 'H-23 int max compares the number (50 > 10)');
    ok(!eval { $v->({ qty => 0 }, { qty => 'int|min:1' }); 1 }, 'H-23 int min compares the number (0 < 1)');
    ok(eval { $v->({ qty => 100 }, { qty => 'numeric|max:500' }); 1 }, 'H-23 numeric 100 <= 500 (not 3 characters)');
    ok(!eval { $v->({ name => 'abcdef' }, { name => 'max:3' }); 1 }, 'H-23 plain max: still bounds string length');
    ok(!eval { $v->({ name => 'x' }, { name => 'requird' }); 1 }, 'H-23 unknown rule is an error');
    like($@, qr/unknown rule 'requird'/, 'H-23 error names the unknown rule');
}

# --- H-24 RPC arguments match the signature ---------------------------------------------------------
{
    my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 0);
    $t->rpc('add', [ 2, 3 ])->assert_ok;
    is($t->json_body->{result}, 5, 'H-24 declared args work');
    $t->rpc('add', [ 1, 2, 3 ])->assert_status(400);
    $t->rpc('add', [])->assert_status(400);
    $t->post_json('/_lyn/rpc', { fn => 'add', args => { a => 1 } }, headers => { 'X-Lyn-Rpc' => '1' })->assert_status(400);
    pass('H-24 extra, missing and non-array arguments are 400');
}

# --- H-25 URL attributes, on*, srcdoc, srcset (SSR) -------------------------------------------------
{
    my $ra = \&Lyn::Runtime::Helpers::_lyn_render_attr;
    is($ra->('onclick', 'alert(1)'), '', 'H-25 on* attributes are never bound from data');
    is($ra->('onMouseOver', 'alert(1)'), '', 'H-25 on* check is case-insensitive');
    is($ra->('srcdoc', '<script>alert(1)</script>'), '', 'H-25 srcdoc is never bound from data');
    is($ra->('srcset', '/a.png 1x, javascript:alert(1) 2x'), ' srcset="/a.png 1x, about:blank#blocked 2x"', 'H-25 each srcset URL is checked');
    is($ra->('href', "java\tscript:alert(1)"), ' href="about:blank#blocked"', 'H-25 control chars inside the scheme are ignored');
}

# --- H-26 compiled browser code maps unsafe dynamic keys --------------------------------------------
{
    my $c = Lyn::Compiler::FileCompiler->compile_source(<<'LYNP', file => 'pp.lynp');
sub Tally() {
    my $counts = {};
    my $key = "a";
    return <button onClick={sub { $counts->{$key}->{x} = 1; $counts->{fixed} = 2; }}>go</button>;
}
LYNP
    my $js = $c->{js_components}{Tally};
    like($js, qr/__pe\.pl\.pk\(/, 'H-26 computed keys go through pl.pk()');
    unlike($js, qr/pk\("fixed"\)/, 'H-26 literal keys are left alone');
}

# --- H-26 / H-25 browser runtime (node) ------------------------------------------------------------
SKIP: {
    skip 'node not installed', 1 unless `which node 2>/dev/null`;
    require File::Spec;
    my $root = File::Spec->rel2abs('.');
    my $harness = <<'JS';
const vm = require('vm');
const fs = require('fs');
const [dist, perlSrc] = process.argv.slice(2);
const assigned = [];
const errors = [];
class El {
  constructor() { this.attrs = {}; }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  removeAttribute(k) { delete this.attrs[k]; }
  getAttribute(k) { return this.attrs[k] ?? null; }
  hasAttribute(k) { return k in this.attrs; }
}
const sandbox = {
  console: { error: () => {}, log: console.log },
  document: { readyState: 'complete', querySelector: () => null, querySelectorAll: () => [], addEventListener: () => {}, dispatchEvent: () => {} },
  location: { href: 'http://127.0.0.1:8083/', origin: 'http://127.0.0.1:8083', assign: (u) => assigned.push(u), replace: (u) => assigned.push(u) },
  history: { state: {}, pushState: () => {}, replaceState: () => {} },
  dispatchEvent: (e) => { if (e.type === 'lyn:error') errors.push(e.detail.where); },
  CustomEvent: class { constructor(type, init) { this.type = type; this.detail = init.detail; } },
  URL, queueMicrotask, setTimeout: () => 0, clearTimeout: () => {},
};
sandbox.window = sandbox; sandbox.globalThis = sandbox;
const ctx = vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(dist + '/lyn.js', 'utf8'), ctx);
const out = vm.runInContext(`
  (() => {
    const probe = {};
    __lyn.extend('probe', (c) => { Object.assign(probe, c); return {}; });
    return probe;
  })()`, ctx);
const fail = (m) => { console.log('FAIL ' + m); process.exitCode = 1; };
const el = new El();
out.applyAttr(el, 'onclick', 'alert(1)');
if ('onclick' in el.attrs) fail('onclick bound');
out.applyAttr(el, 'srcdoc', '<b>x</b>');
if ('srcdoc' in el.attrs) fail('srcdoc bound');
out.applyAttr(el, 'srcset', '/a.png 1x, javascript:alert(1) 2x');
if (el.attrs.srcset !== '/a.png 1x, about:blank#blocked 2x') fail('srcset ' + el.attrs.srcset);
out.applyAttr(el, 'href', ' JaVa\tScRiPt:alert(1)');
if (el.attrs.href !== 'about:blank#blocked') fail('href ' + el.attrs.href);
vm.runInContext(`__lyn.navigate('javascript:alert(1)'); __lyn.navigate('data:text/html,<script>x</script>'); __lyn.navigate('/ok');`, ctx);
if (assigned.length !== 1 || !assigned[0].endsWith('/ok')) fail('navigate ' + JSON.stringify(assigned));
if (errors.filter((w) => w === 'navigate()').length !== 2) fail('navigate errors not reported');
const polluted = vm.runInContext(`(() => {
  const php = __pe.php;
  php.put({}, ['__proto__', 'polluted'], 1);
  php.put({}, ['constructor', 'prototype', 'polluted2'], 1);
  const copy = php.copy(JSON.parse('{"__proto__": {"polluted3": 1}}'));
  return [({}).polluted, ({}).polluted2, ({}).polluted3, Object.getPrototypeOf(copy) === Object.prototype, Object.prototype.hasOwnProperty.call(copy, '__proto__')];
})()`, ctx);
if (polluted[0] !== undefined || polluted[1] !== undefined || polluted[2] !== undefined) fail('prototype polluted ' + JSON.stringify(polluted));
if (!polluted[3] || !polluted[4]) fail('copy did not keep __proto__ as an own key');
const state = out.reactive(vm.runInContext('JSON.parse(\'{"a":{}}\')', ctx), () => {});
if (state.__proto__ !== undefined || state.constructor !== undefined) fail('reactive read reached the prototype');
state.a['__proto__'] = { polluted4: 1 };
if (({}).polluted4 !== undefined || vm.runInContext('({}).polluted4', ctx) !== undefined) fail('reactive write polluted');
const pl = vm.runInContext('(' + fs.readFileSync(perlSrc, 'utf8').replace(/^\/\*[\s\S]*?\*\/\s*/, '').trim().replace(/;$/, '') + ')({ php: __pe.php, global: globalThis })', ctx);
if (pl.pk('__proto__') === '__proto__' || pl.pk('constructor') === 'constructor' || pl.pk('name') !== 'name' || pl.pk(3) !== '3') fail('pl.pk'); // (a hash key is a string)
if (!process.exitCode) console.log('RUNTIME_HARDENING_OK');
JS
    my $tmp = tempdir(CLEANUP => 1);
    write_file("$tmp/h.js", $harness);
    my $out = `node "$tmp/h.js" "$root/runtime/dist" "$root/runtime/perl.js" 2>&1`;
    like($out, qr/RUNTIME_HARDENING_OK/, 'H-25/H-26 runtime: on*/srcdoc/srcset/href guards, navigate() schemes, no prototype pollution')
        or diag($out);
}

# --- H-29 uploads -----------------------------------------------------------------------------------
{
    my $png = Lyn::Http::UploadedFile->new(filename => '../../evil.html', content_type => 'text/html',
        bytes => "\x89PNG\r\n\x1a\n" . ("\0" x 20));
    is($png->sniffed_extension, 'png', 'H-29 type comes from the content, not the name or MIME');
    like($png->safe_store_name(allow => ['png']), qr/\A[0-9a-f]{32}\.png\z/, 'H-29 safe_store_name: random name + sniffed extension');
    my $html = Lyn::Http::UploadedFile->new(filename => 'pic.png', content_type => 'image/png', bytes => '<html><script>x</script>');
    ok(!eval { $html->safe_store_name(allow => ['png', 'jpg']); 1 }, 'H-29 HTML disguised as .png is refused');
    is($@->status, 422, 'H-29 refusal is a 422');
    is(Lyn::Http::UploadedFile->new(filename => "..\\..\\.ht\x00access")->filename, 'htaccess', 'H-29 filename sanitized (no path, NUL or leading dot)');
}

# --- H-30 storage file modes ------------------------------------------------------------------------
{
    my $root = tempdir(CLEANUP => 1);
    my $disk = Lyn::Storage::LocalDisk->new(root => "$root/disk");
    $disk->put('a/b.txt', 'x');
    is((stat("$root/disk/a/b.txt"))[2] & 07777, 0600, 'H-30 LocalDisk files are 0600');
    is((stat("$root/disk/a"))[2] & 07777, 0700, 'H-30 LocalDisk directories are 0700');
    my $pub = Lyn::Storage::LocalDisk->new(root => "$root/pub", file_mode => 0644, dir_mode => 0755);
    $pub->put('c.txt', 'x');
    is((stat("$root/pub/c.txt"))[2] & 07777, 0644, 'H-30 file_mode opt-out for a separate web server');
    my $up = Lyn::Http::UploadedFile->new(filename => 'x.txt', bytes => 'hi');
    $up->save_to("$root/up/x.txt");
    is((stat("$root/up/x.txt"))[2] & 07777, 0600, 'H-30 save_to writes 0600');
    ok(!eval { $disk->put('../escape.txt', 'x'); 1 }, 'H-30 traversal still refused');
}

# --- H-32 / H-33 / H-34 repo hygiene ----------------------------------------------------------------
{
    ok(-f 'SECURITY.md', 'H-32 SECURITY.md exists');
    ok(-f '.github/dependabot.yml', 'H-33 dependabot.yml exists');
    open my $fh, '<', '.gitignore' or die $!;
    my $gi = do { local $/; <$fh> };
    like($gi, qr/^\.env$/m, 'H-34 .gitignore covers .env');
    like($gi, qr/^\*\.pem$/m, 'H-34 .gitignore covers *.pem');
}

done_testing;
