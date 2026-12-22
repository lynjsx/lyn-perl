use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(encode_json decode_json);

use Lyn::Config;
use Lyn::Project;
use Lyn::Http::App;
use Lyn::Http::DevServer;
use Lyn::Http::Request;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Testing::AppTester;

sub write_file ($path, $content) {
    open my $fh, '>:encoding(UTF-8)', $path or die "write $path: $!";
    print $fh $content;
    close $fh;
}

sub req (%o) {
    my ($path, $qs) = split /\?/, $o{path}, 2;
    return Lyn::Http::Request->new(
        method       => $o{method} // 'GET',
        path         => $path,
        query_string => $qs // '',
        headers      => $o{headers} // {},
        body         => $o{body} // '',
        remote_addr  => $o{remote_addr} // '127.0.0.1',
    );
}

# Build a temp Lyn Perl project with layout, interactive page, static page, component, CSS, lyn.json, bootstrap.pl, lib/
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages", "$dir/ui/components", "$dir/public", "$dir/lib");

write_file("$dir/lyn.json", encode_json({
    title      => 'HMR Test App',
    navigation => 'spa',
    dev        => JSON::PP::true,
    studio     => JSON::PP::true,
}) . "\n");

write_file("$dir/bootstrap.pl", "1;\n");
write_file("$dir/lib/SampleHelper.pm", "package SampleHelper;\nsub val { 1 }\n1;\n");
write_file("$dir/public/style.css", "body { color: #111; }\n");

write_file("$dir/ui/components/Greeting.lynp", <<'LYNP');
sub Greeting($label = 'Hello') {
    return <span class="greeting">{$label}</span>;
}
LYNP

write_file("$dir/ui/pages/layout.lynp", <<'LYNP');
sub Layout($children = '') {
    return (
        <html lang="en">
        <head>
            <meta charset="utf-8" />
            <title>HMR App</title>
            <link rel="stylesheet" href="/style.css" />
        </head>
        <body>
            <main>{$children}</main>
        </body>
        </html>
    );
}
LYNP

write_file("$dir/ui/pages/index.lynp", <<'LYNP');
sub server_bump($n) {
    return $n + 10;
}

sub Home() {
    my $count = state(1);
    return (
        <section class="card">
            <h1>Hello v1</h1>
            <Greeting label="Initial Badge" />
            <p class="count">{$count}</p>
            <button onClick={sub { $count++; }}>+1</button>
        </section>
    );
}
LYNP

write_file("$dir/ui/pages/about.lynp", <<'LYNP');
sub About() {
    return <article><h1>About Static</h1></article>;
}
LYNP

# ---------------------------------------------------------------------------
# 1. Dev mode HTML: <meta name="lyn-hmr">, data-lyn-runtime, data-lyn-components, hmrPoll
# ---------------------------------------------------------------------------
subtest 'Dev mode emits lyn-hmr meta, data-lyn-runtime on all runtime tags, and data-lyn-components' => sub {
    my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 1);
    my $res = $t->get('/')->assert_ok;
    my $html = $res->body;

    like($html, qr{<meta name="lyn-hmr" content="/_lyn/hmr">}, 'dev page emits <meta name="lyn-hmr" content="/_lyn/hmr">');
    like($html, qr{<script data-lyn-runtime>window\.__lyn&&\(window\.__lyn\.hmrPoll=true\);</script>},
        'dev page opts into hmrPoll cleanly with data-lyn-runtime');
    like($html, qr{<script data-lyn-components>\s*.*__lyn\.register\("Home"}s,
        'inline component registration script carries data-lyn-components');

    # Every external runtime script in dev must carry data-lyn-runtime and all modules load up-front for HMR
    for my $mod (qw(lyn blocks components context server live call nav hmr)) {
        like($html, qr{<script src="/_lyn/assets/\Q$mod\E\.js\?v=[^"]+" data-lyn-runtime></script>},
            "dev mode emits $mod.js with data-lyn-runtime");
    }

    # No external runtime <script src="/_lyn/assets/..."> may lack data-lyn-runtime
    my @external_runtime = ($html =~ m{(<script\b[^>]*src="/_lyn/assets/[^"]+"[^>]*>)}g);
    ok(@external_runtime >= 9, 'found all external runtime script tags');
    for my $tag (@external_runtime) {
        like($tag, qr/\bdata-lyn-runtime\b/, "runtime script tag has data-lyn-runtime: $tag");
    }

    # Static page in dev mode still gets lyn-hmr + runtime tags so converting it to interactive works via HMR
    my $about_html = $t->get('/about')->assert_ok->body;
    like($about_html, qr{<meta name="lyn-hmr" content="/_lyn/hmr">}, 'dev static page still includes lyn-hmr meta');
    like($about_html, qr{/_lyn/assets/hmr\.js\?v=[^"]+" data-lyn-runtime}, 'dev static page loads hmr.js');
};

# ---------------------------------------------------------------------------
# 2. Production mode (dev => 0 and LYN_ENV=production): HMR completely disabled
# ---------------------------------------------------------------------------
subtest 'Production mode omits lyn-hmr, omits hmr.js, keeps tree-shaking/0-JS, and 404s /_lyn/hmr' => sub {
    # Explicit dev => 0
    {
        my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 0, navigation => 'mpa');

        # Static page in prod MPA ships 0 bytes of JS and no lyn-hmr
        my $about = $t->get('/about')->assert_ok->body;
        unlike($about, qr{lyn-hmr}, 'prod static page omits lyn-hmr');
        unlike($about, qr{hmr\.js}, 'prod static page omits hmr.js');
        unlike($about, qr{<script\b}, 'prod static MPA page ships 0 bytes of JS');

        # Interactive page in prod stays tree-shaken (no hmr.js, no live.js, no call.js, no blocks.js)
        my $home = $t->get('/')->assert_ok->body;
        unlike($home, qr{<meta name="lyn-hmr"}, 'prod interactive page omits lyn-hmr meta');
        unlike($home, qr{hmr\.js}, 'prod interactive page omits hmr.js');
        unlike($home, qr{hmrPoll}, 'prod interactive page omits hmrPoll');
        unlike($home, qr{/_lyn/assets/live\.js}, 'prod interactive page tree-shakes unused live.js');
        unlike($home, qr{/_lyn/assets/call\.js}, 'prod interactive page tree-shakes unused call.js');
        like($home, qr{<script src="/_lyn/assets/lyn\.js\?v=[^"]+" data-lyn-runtime></script>},
            'prod interactive page loads lyn.js with data-lyn-runtime');
        like($home, qr{<script data-lyn-components>}, 'prod interactive page keeps data-lyn-components');

        # /_lyn/hmr returns 404
        $t->get('/_lyn/hmr')->assert_status(404);
    }

    # LYN_ENV=production overrides lyn.json "dev": true AND dev => 1
    {
        local $ENV{LYN_ENV} = 'production';
        local $SIG{__WARN__} = sub { };
        my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 1);
        my $home = $t->get('/')->assert_ok->body;
        unlike($home, qr{<meta name="lyn-hmr"}, 'LYN_ENV=production omits lyn-hmr meta');
        unlike($home, qr{hmr\.js}, 'LYN_ENV=production omits hmr.js');
        unlike($home, qr{hmrPoll}, 'LYN_ENV=production omits hmrPoll');
        $t->get('/_lyn/hmr')->assert_status(404);
    }

    # Even if LYN_ENV flips to production on an already-built dev app, HMR is strictly off
    {
        my $app = Lyn::Http::App->from_dir($dir, dev => 1);
        local $ENV{LYN_ENV} = 'production';
        my $res_hmr = $app->handle(req(path => '/_lyn/hmr'));
        is($res_hmr->status, 404, 'dynamic LYN_ENV=production disables /_lyn/hmr with 404');
        my $res_home = $app->handle(req(path => '/'));
        unlike($res_home->body, qr{<meta name="lyn-hmr"}, 'dynamic LYN_ENV=production suppresses lyn-hmr meta');
        unlike($res_home->body, qr{hmr\.js}, 'dynamic LYN_ENV=production suppresses hmr.js');
    }
};

# ---------------------------------------------------------------------------
# 3. /_lyn/hmr security guards, HTTP methods, and middleware isolation
# ---------------------------------------------------------------------------
subtest '/_lyn/hmr security guards and middleware isolation' => sub {
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    # App middleware returning 401 on normal routes must not break /_lyn/hmr
    $app->use(sub ($req, $next) {
        return Lyn::Http::Response->text('Blocked', status => 401) if $req->path eq '/_lyn/hmr';
        return $next->($req);
    });

    my $ok = $app->handle(req(path => '/_lyn/hmr', headers => { Host => '127.0.0.1:8083' }));
    is($ok->status, 200, 'loopback GET /_lyn/hmr succeeds before app middleware');
    is($ok->header('Cache-Control'), 'no-store', 'Cache-Control: no-store set');
    like($ok->header('Content-Type') // '', qr{application/json}, 'JSON content type');
    is($ok->header('X-Content-Type-Options'), 'nosniff', 'security headers applied');

    is($app->handle(req(method => 'POST', path => '/_lyn/hmr'))->status, 405, 'POST /_lyn/hmr -> 405');
    is($app->handle(req(path => '/_lyn/hmr', remote_addr => '203.0.113.5'))->status, 403, 'non-loopback -> 403');
    is($app->handle(req(path => '/_lyn/hmr', headers => { Host => 'evil.example' }))->status, 403, 'foreign Host -> 403');
    is($app->handle(req(path => '/_lyn/hmr', headers => { 'Sec-Fetch-Site' => 'cross-site' }))->status, 403, 'cross-site -> 403');
    is($app->handle(req(path => '/_lyn/hmr', headers => { 'X-Forwarded-For' => '1.2.3.4' }))->status, 403, 'proxied -> 403');
};

# ---------------------------------------------------------------------------
# 4. hmr_fingerprint, live reload, compile errors & clean recovery
# ---------------------------------------------------------------------------
subtest 'hmr_fingerprint tracks code vs css independently and recovers cleanly from compile errors' => sub {
    my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 1);

    $t->get('/_lyn/hmr')->assert_ok;
    my $fp0 = $t->json_body;
    like($fp0->{code} // '', qr/\A[0-9a-f]{16}\z/, 'code is 16-char hex digest');
    like($fp0->{css}  // '', qr/\A[0-9a-f]{16}\z/, 'css is 16-char hex digest');
    is($fp0->{version}, $fp0->{code}, 'version equals code');

    # Stable when nothing changed
    $t->get('/_lyn/hmr')->assert_ok;
    is_deeply($t->json_body, $fp0, 'fingerprint is stable across repeated polls');

    # Editing a .lynp page (same length + same second!) changes code (not css) and updates rendered HTML
    my $v2_src = <<'LYNP';
sub server_bump($n) {
    return $n + 20;
}

sub Home() {
    my $count = state(1);
    return (
        <section class="card">
            <h1>Hello v2</h1>
            <Greeting label="Initial Badge" />
            <p class="count">{$count}</p>
            <button onClick={sub { $count = server_bump($count); }}>+1</button>
        </section>
    );
}
LYNP
    write_file("$dir/ui/pages/index.lynp", $v2_src);

    $t->get('/_lyn/hmr')->assert_ok;
    my $fp1 = $t->json_body;
    isnt($fp1->{code}, $fp0->{code}, 'editing .lynp changes code hash (even same-length/same-second)');
    is($fp1->{css}, $fp0->{css}, 'editing .lynp does NOT change css hash');
    is($fp1->{version}, $fp1->{code}, 'version tracks updated code hash');

    $t->get('/')->assert_ok->assert_see('Hello v2')->assert_dont_see('Hello v1');
    # Verify reloaded server RPC uses new sub definition (not stale!)
    $t->rpc('server_bump', [ 5 ])->assert_ok->assert_json_path('result', 25);

    # Editing child component in ui/components/ changes code (not css) and updates page
    write_file("$dir/ui/components/Greeting.lynp", <<'LYNP');
sub Greeting($label = 'Hello') {
    return <span class="greeting">Updated: {$label}</span>;
}
LYNP
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_comp = $t->json_body;
    isnt($fp_comp->{code}, $fp1->{code}, 'editing ui/components/*.lynp changes code hash');
    is($fp_comp->{css}, $fp1->{css}, 'editing ui/components/*.lynp leaves css hash unchanged');
    $t->get('/')->assert_ok->assert_see('Updated: Initial Badge');

    # Editing lib/*.pm, lyn.json, and bootstrap.pl changes code (not css)
    write_file("$dir/lib/SampleHelper.pm", "package SampleHelper;\nsub val { 2 }\n1;\n");
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_pm = $t->json_body;
    isnt($fp_pm->{code}, $fp_comp->{code}, 'editing lib/*.pm changes code hash');
    is($fp_pm->{css}, $fp_comp->{css}, 'editing lib/*.pm leaves css hash unchanged');

    write_file("$dir/bootstrap.pl", "# edited\n1;\n");
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_boot = $t->json_body;
    isnt($fp_boot->{code}, $fp_pm->{code}, 'editing bootstrap.pl changes code hash');

    write_file("$dir/lyn.json", encode_json({
        title      => 'HMR Test App Updated',
        navigation => 'spa',
        dev        => JSON::PP::true,
        studio     => JSON::PP::true,
    }) . "\n");
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_json = $t->json_body;
    isnt($fp_json->{code}, $fp_boot->{code}, 'editing lyn.json changes code hash');

    # Editing public/*.css changes css (NOT code!)
    write_file("$dir/public/style.css", "body { color: #222; }\n");
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_css = $t->json_body;
    is($fp_css->{code}, $fp_json->{code}, 'editing public/style.css does NOT change code hash');
    isnt($fp_css->{css}, $fp_json->{css}, 'editing public/style.css changes css hash');

    # Breaking a .lynp file: /_lyn/hmr STILL returns 200 with a NEW code hash while GET / returns 500!
    write_file("$dir/ui/pages/index.lynp", <<'LYNP');
sub Home() {
    my $broken = ;
    return <div><h1>Unclosed
}
LYNP
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_broken = $t->json_body;
    isnt($fp_broken->{code}, $fp_css->{code}, 'broken .lynp still returns 200 on /_lyn/hmr with new code hash');
    is($fp_broken->{css}, $fp_css->{css}, 'broken .lynp leaves css hash unchanged');

    my $err_res = $t->get('/')->assert_status(500);
    like($err_res->body, qr{<title>Lyn error</title>}, 'compile error page has <title>Lyn error</title> for hmr.js overlay');
    like($err_res->body, qr{<pre[^>]*>.*index\.lynp}s, 'compile error page renders readable <pre> naming the broken file');
    is($err_res->header('Cache-Control'), 'no-store', 'compile error page is not cached');

    # Runtime JS assets and Studio Diagnostics remain reachable during a compile error
    $t->get('/_lyn/assets/hmr.js')->assert_ok;
    $t->get('/_lyn/studio/api/diagnostics')->assert_ok;
    like($t->json_body->{problems}[0]{file}, qr/index\.lynp\z/, 'Diagnostics names the broken file');

    # A second GET / while STILL broken must STILL return 500 (never stale 200 or wiped 404)
    $t->get('/')->assert_status(500);

    # Case A: Reverting to the EXACT previous valid bytes recovers immediately!
    write_file("$dir/ui/pages/index.lynp", $v2_src);
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_reverted = $t->json_body;
    isnt($fp_reverted->{code}, $fp_broken->{code}, 'reverting broken file changes code hash again');
    $t->get('/')->assert_ok->assert_see('Hello v2')->assert_see('<meta name="lyn-hmr" content="/_lyn/hmr">');

    # Case B: Break with Perl syntax error (passes JSX, fails Perl eval), then fix to v3!
    write_file("$dir/ui/pages/index.lynp", <<'LYNP');
sub Home() {
    my $bad = (1 + ;
    return <p>{$bad}</p>;
}
LYNP
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_perl_err = $t->json_body;
    isnt($fp_perl_err->{code}, $fp_reverted->{code}, 'Perl syntax error still returns 200 on /_lyn/hmr with new code hash');
    $t->get('/')->assert_status(500)->assert_see('<pre')->assert_see('index.lynp');

    write_file("$dir/ui/pages/index.lynp", <<'LYNP');
sub server_bump($n) {
    return $n + 30;
}

sub Home() {
    my $count = state(1);
    return (
        <section class="card">
            <h1>Hello v3 Recovered</h1>
            <Greeting label="Recovered Badge" />
            <p class="count">{$count}</p>
            <button onClick={sub { $count = server_bump($count); }}>+1</button>
        </section>
    );
}
LYNP
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_fixed = $t->json_body;
    isnt($fp_fixed->{code}, $fp_perl_err->{code}, 'fixing Perl error produces new code hash');
    $t->get('/')->assert_ok
      ->assert_see('Hello v3 Recovered')
      ->assert_see('Recovered Badge')
      ->assert_see('<meta name="lyn-hmr" content="/_lyn/hmr">');
    $t->rpc('server_bump', [ 5 ])->assert_ok->assert_json_path('result', 35);

    # Adding and deleting a .lynp page updates fingerprint and live route table
    write_file("$dir/ui/pages/fresh.lynp", "sub Fresh() { return <h1>Fresh Route</h1>; }\n");
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_added = $t->json_body;
    isnt($fp_added->{code}, $fp_fixed->{code}, 'adding new .lynp page changes code hash');
    $t->get('/fresh')->assert_ok->assert_see('Fresh Route');

    unlink "$dir/ui/pages/fresh.lynp" or die "unlink: $!";
    $t->get('/_lyn/hmr')->assert_ok;
    my $fp_deleted = $t->json_body;
    isnt($fp_deleted->{code}, $fp_added->{code}, 'deleting .lynp page changes code hash');
    $t->get('/fresh')->assert_status(404);
};

# ---------------------------------------------------------------------------
# 5. End-to-End Browser HMR Protocol Test (Real DevServer + runtime/dist/{lyn,nav,hmr}.js in Node.js)
# ---------------------------------------------------------------------------
SKIP: {
    skip 'node not installed', 1 unless `which node 2>/dev/null`;

    my $e2e_dir = tempdir(CLEANUP => 1);
    make_path("$e2e_dir/ui/pages", "$e2e_dir/public");
    write_file("$e2e_dir/public/style.css", "body { background: #111; }\n");
    write_file("$e2e_dir/ui/pages/layout.lynp", <<'LYNP');
sub Layout($children = '') {
    return (
        <html lang="en">
        <head>
            <meta charset="utf-8" />
            <title>E2E HMR</title>
            <link rel="stylesheet" href="/style.css" />
        </head>
        <body>{$children}</body>
        </html>
    );
}
LYNP
    write_file("$e2e_dir/ui/pages/index.lynp", <<'LYNP');
sub Home() {
    my $count = state(1);
    return (
        <section>
            <h1>Heading V1</h1>
            <p class="val">{$count}</p>
            <button onClick={sub { $count++; }}>Inc</button>
        </section>
    );
}
LYNP

    my $app = Lyn::Http::App->from_dir($e2e_dir, dev => 1);
    my $srv = Lyn::Http::DevServer->new(app => $app, host => '127.0.0.1', port => 0, quiet => 1)->listen;
    my $port = $srv->port;

    my $pid = fork();
    die "fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        $srv->run(max_requests => 40);
        exit 0;
    }
    close $srv->sock;

    my $harness = <<'JS';
const fs = require('fs');
const vm = require('vm');
const [port, projectDir] = process.argv.slice(2);
const baseUrl = `http://127.0.0.1:${port}`;

// Minimal DOM supporting DOMParser, selectors, TreeWalker, comments, scripts, attrs, and events used by lyn.js + nav.js + hmr.js
class MiniNode {
  constructor(nodeType) { this.nodeType = nodeType; this.childNodes = []; this.parentNode = null; }
  get nextSibling() {
    if (!this.parentNode) return null;
    const i = this.parentNode.childNodes.indexOf(this);
    return i >= 0 ? (this.parentNode.childNodes[i + 1] || null) : null;
  }
  get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
  get isConnected() { return true; }
  appendChild(c) {
    if (c.parentNode) c.parentNode.removeChild(c);
    c.parentNode = this;
    this.childNodes.push(c);
    return c;
  }
  insertBefore(c, ref) {
    if (c.parentNode) c.parentNode.removeChild(c);
    c.parentNode = this;
    const i = ref ? this.childNodes.indexOf(ref) : -1;
    if (i < 0) this.childNodes.push(c); else this.childNodes.splice(i, 0, c);
    return c;
  }
  removeChild(c) {
    const i = this.childNodes.indexOf(c);
    if (i >= 0) { this.childNodes.splice(i, 1); c.parentNode = null; }
    return c;
  }
  cloneNode(deep) {
    if (this.nodeType === 3) return new MiniText(this.nodeValue);
    if (this.nodeType === 8) return new MiniComment(this.nodeValue);
    const el = new MiniElement(this.tagName.toLowerCase());
    for (const [k, v] of Object.entries(this._attrs)) el.setAttribute(k, v);
    if (deep) for (const ch of this.childNodes) el.appendChild(ch.cloneNode(true));
    return el;
  }
}
class MiniText extends MiniNode {
  constructor(v) { super(3); this.nodeValue = String(v); }
  get textContent() { return this.nodeValue; }
  set textContent(v) { this.nodeValue = String(v); }
  splitText(offset) {
    const rest = new MiniText(this.nodeValue.slice(offset));
    this.nodeValue = this.nodeValue.slice(0, offset);
    if (this.parentNode) this.parentNode.insertBefore(rest, this.nextSibling);
    return rest;
  }
}
class MiniComment extends MiniNode {
  constructor(v) { super(8); this.nodeValue = String(v); }
}
class MiniElement extends MiniNode {
  constructor(tag) {
    super(1);
    this.tagName = tag.toUpperCase();
    this._attrs = {};
    this.style = {};
    this._listeners = {};
  }
  get attributes() { return Object.entries(this._attrs).map(([name, value]) => ({ name, value })); }
  get children() { return this.childNodes.filter((n) => n.nodeType === 1); }
  setAttribute(k, v) { this._attrs[k.toLowerCase()] = String(v); }
  getAttribute(k) { const v = this._attrs[k.toLowerCase()]; return v === undefined ? null : v; }
  hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this._attrs, k.toLowerCase()); }
  removeAttribute(k) { delete this._attrs[k.toLowerCase()]; }
  addEventListener(ev, fn) { (this._listeners[ev] = this._listeners[ev] || []).push(fn); }
  removeEventListener(ev, fn) { if (this._listeners[ev]) this._listeners[ev] = this._listeners[ev].filter((f) => f !== fn); }
  click() { for (const fn of this._listeners.click || []) fn({ target: this, preventDefault() {} }); }
  get textContent() {
    let s = '';
    for (const c of this.childNodes) {
      if (c.nodeType === 3) s += c.nodeValue;
      else if (c.nodeType === 1) s += c.textContent;
    }
    return s;
  }
  set textContent(v) {
    this.childNodes = [];
    if (v !== '' && v != null) this.appendChild(new MiniText(String(v)));
  }
  get outerHTML() {
    const t = this.tagName.toLowerCase();
    const attrs = Object.entries(this._attrs).map(([k, v]) => ` ${k}="${v}"`).join('');
    return `<${t}${attrs}>${this.textContent}</${t}>`;
  }
  matches(sel) {
    const m = /^([a-z0-9_-]*)(?:\.([a-z0-9_-]+))?((?:\[[^\]]+\])*)$/i.exec(sel.trim());
    if (!m) return false;
    const [, tag, cls, attrStr] = m;
    if (tag && this.tagName.toLowerCase() !== tag.toLowerCase()) return false;
    if (cls && !(this.getAttribute('class') || '').split(/\s+/).includes(cls)) return false;
    if (attrStr) {
      const re = /\[([a-z0-9_-]+)(?:="([^"]*)")?\]/gi;
      let am;
      while ((am = re.exec(attrStr))) {
        if (am[2] === undefined) { if (!this.hasAttribute(am[1])) return false; }
        else { if (this.getAttribute(am[1]) !== am[2]) return false; }
      }
    }
    return true;
  }
  closest(sel) {
    let cur = this;
    while (cur && cur.nodeType === 1) {
      if (cur.matches(sel)) return cur;
      cur = cur.parentElement;
    }
    return null;
  }
  querySelectorAll(sel) {
    const out = [];
    const walk = (n) => {
      for (const c of n.childNodes) {
        if (c.nodeType === 1) {
          if (c.matches(sel)) out.push(c);
          walk(c);
        }
      }
    };
    walk(this);
    return out;
  }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
}

function parseMiniHtml(html) {
  const root = new MiniElement('html');
  const head = new MiniElement('head');
  const body = new MiniElement('body');
  const doc = {
    documentElement: root,
    head,
    body,
    readyState: 'complete',
    hidden: false,
    _listeners: {},
    createElement: (t) => new MiniElement(t),
    createTextNode: (v) => new MiniText(v),
    addEventListener(ev, fn) { (this._listeners[ev] = this._listeners[ev] || []).push(fn); },
    removeEventListener() {},
    dispatchEvent(ev) { for (const fn of this._listeners[ev.type] || []) fn(ev); },
    querySelectorAll: (s) => root.querySelectorAll(s),
    querySelector: (s) => root.querySelector(s),
    createTreeWalker(el, what) {
      const list = [];
      const walk = (n) => {
        for (const c of n.childNodes) {
          if (what === 128 && c.nodeType === 8) list.push(c);
          if (c.nodeType === 1) walk(c);
        }
      };
      walk(el);
      let idx = 0;
      return { nextNode: () => list[idx++] || null };
    },
    get title() { const t = head.querySelector('title'); return t ? t.textContent : ''; },
    set title(v) {
      let t = head.querySelector('title');
      if (!t) { t = new MiniElement('title'); head.appendChild(t); }
      t.textContent = v;
    },
  };
  root.appendChild(head);
  root.appendChild(body);

  const voidTags = new Set(['meta', 'link', 'br', 'hr', 'img', 'input', 'area', 'base', 'col', 'embed', 'param', 'source', 'track', 'wbr']);
  const stack = [body];
  let i = 0;
  while (i < html.length) {
    if (html.startsWith('<!--', i)) {
      const end = html.indexOf('-->', i + 4);
      const val = end < 0 ? html.slice(i + 4) : html.slice(i + 4, end);
      stack[stack.length - 1].appendChild(new MiniComment(val));
      i = end < 0 ? html.length : end + 3;
      continue;
    }
    if (html.startsWith('<!', i)) {
      const end = html.indexOf('>', i + 2);
      i = end < 0 ? html.length : end + 1;
      continue;
    }
    if (html[i] === '<') {
      const closeM = /^<\/([a-z0-9_-]+)\s*>/i.exec(html.slice(i));
      if (closeM) {
        const tag = closeM[1].toLowerCase();
        if (tag !== 'html' && stack.length > 1) {
          while (stack.length > 1) {
            const top = stack.pop();
            if (top.tagName.toLowerCase() === tag) break;
          }
        }
        i += closeM[0].length;
        continue;
      }
      const openM = /^<([a-z0-9_-]+)((?:\s+[^\s=/>]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?)*)\s*(\/?)>/i.exec(html.slice(i));
      if (openM) {
        const tag = openM[1].toLowerCase();
        const attrRaw = openM[2] || '';
        const selfClose = !!openM[3] || voidTags.has(tag);
        i += openM[0].length;
        if (tag === 'html') continue;
        if (tag === 'head') { stack.push(head); continue; }
        if (tag === 'body') { stack.push(body); continue; }
        const el = new MiniElement(tag);
        const attrRe = /([a-z0-9_-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/gi;
        let am;
        while ((am = attrRe.exec(attrRaw))) {
          const val = am[2] ?? am[3] ?? am[4] ?? '';
          el.setAttribute(am[1], val.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
        }
        stack[stack.length - 1].appendChild(el);
        if (tag === 'script' || tag === 'style') {
          const endRe = new RegExp(`</${tag}\\s*>`, 'i');
          const rest = html.slice(i);
          const em = endRe.exec(rest);
          const raw = em ? rest.slice(0, em.index) : rest;
          el.appendChild(new MiniText(raw));
          i += em ? em.index + em[0].length : rest.length;
        } else if (!selfClose) {
          stack.push(el);
        }
        continue;
      }
    }
    const nextLt = html.indexOf('<', i);
    const text = nextLt < 0 ? html.slice(i) : html.slice(i, nextLt);
    if (text.length) {
      stack[stack.length - 1].appendChild(new MiniText(text.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&')));
    }
    i = nextLt < 0 ? html.length : nextLt;
  }
  return doc;
}

(async () => {
  const initialRes = await fetch(baseUrl + '/');
  if (initialRes.status !== 200) throw new Error('Initial GET / failed: ' + initialRes.status);
  const initialHtml = await initialRes.text();
  const doc = parseMiniHtml(initialHtml);

  let eventSourceCalls = 0;
  let hotEvents = [];
  let scrolledTo = null;
  const sandbox = {
    console,
    document: doc,
    Node: Object.assign(class Node {}, { TEXT_NODE: 3, ELEMENT_NODE: 1, COMMENT_NODE: 8 }),
    NodeFilter: { SHOW_COMMENT: 128 },
    location: { href: baseUrl + '/', origin: baseUrl, assign() {}, replace() {}, reload() { throw new Error('Unexpected full reload!'); } },
    history: { state: {}, pushState() {}, replaceState() {} },
    performance: { now: () => Date.now() },
    scrollX: 0,
    scrollY: 120,
    scrollTo: (x, y) => { scrolledTo = [x, y]; },
    EventSource: class FakeEventSource { constructor() { eventSourceCalls++; } },
    CustomEvent: class { constructor(type, init) { this.type = type; this.detail = init?.detail; } },
    DOMParser: class { parseFromString(h) { return parseMiniHtml(h); } },
    fetch: (u, init) => fetch(new URL(u, baseUrl).href, init),
    URL,
    queueMicrotask,
    setTimeout: () => ({ unref() {} }),
    clearTimeout: () => {},
    dispatchEvent: () => {},
    addEventListener: () => {},
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  const ctx = vm.createContext(sandbox);

  // Execute every <script data-lyn-runtime> (external + inline) and <script data-lyn-components> in document order
  for (const s of doc.querySelectorAll('script')) {
    if (s.getAttribute('type') === 'application/json') continue;
    if (s.hasAttribute('src')) {
      const r = await fetch(new URL(s.getAttribute('src'), baseUrl).href);
      if (!r.ok) throw new Error('Asset fetch failed: ' + s.getAttribute('src'));
      vm.runInContext(await r.text(), ctx);
    } else if (s.hasAttribute('data-lyn-runtime') || s.hasAttribute('data-lyn-components')) {
      vm.runInContext(s.textContent, ctx);
    }
  }
  sandbox.__lyn.evalScript = (code) => vm.runInContext(code, ctx);
  doc.addEventListener('lyn:hot', (ev) => hotEvents.push(ev.detail));

  if (sandbox.__lyn.hmrPoll !== true) throw new Error('Expected __lyn.hmrPoll === true');
  if (sandbox.__lyn.hmrMode() !== 'poll') throw new Error('Expected hmrMode poll, got ' + sandbox.__lyn.hmrMode());
  if (eventSourceCalls !== 0) throw new Error('EventSource should not be constructed when hmrPoll is true');

  // Seed initial fingerprint (first hmrCheck returns null and records baseline)
  const seed = await sandbox.__lyn.hmrCheck();
  if (seed !== null) throw new Error('Expected null on initial baseline poll');

  // Click +1 twice (1 -> 3) and mutate directly to 99 to test state preservation
  const btn = doc.querySelector('button');
  btn.click();
  await new Promise((r) => setTimeout(r, 10));
  const island0 = doc.querySelector('[data-pe-id]');
  if (island0.__peState.count !== 2) throw new Error('Expected hydrated count=2, got ' + island0.__peState.count);
  island0.__peState.count = 99;
  await new Promise((r) => setTimeout(r, 10));

  // 1) Edit .lynp -> state-preserving hotSwap!
  fs.writeFileSync(projectDir + '/ui/pages/index.lynp', `sub Home() {
    my $count = state(1);
    return (
        <section>
            <h1>Heading V2 Hot</h1>
            <p class="val">{$count}</p>
            <button onClick={sub { $count += 5; }}>Inc5</button>
        </section>
    );
}\n`);
  const res1 = await sandbox.__lyn.hmrCheck();
  if (res1 !== 'code') throw new Error('Expected code hot-swap, got ' + res1);
  if (doc.querySelector('h1').textContent !== 'Heading V2 Hot') throw new Error('Heading not swapped: ' + doc.querySelector('h1').textContent);
  const island1 = doc.querySelector('[data-pe-id]');
  if (island1.__peState.count !== 99) throw new Error('State not preserved across HMR: ' + island1.__peState.count);
  if (doc.querySelector('p.val').textContent !== '99') throw new Error('DOM text not updated with restored state: ' + doc.querySelector('p.val').textContent);
  // New event handler (+5 instead of +1) must be active from re-executed <script data-lyn-components>!
  doc.querySelector('button').click();
  await new Promise((r) => setTimeout(r, 10));
  if (island1.__peState.count !== 104) throw new Error('New handler not active after HMR: ' + island1.__peState.count);
  if (!scrolledTo || scrolledTo[1] !== 120) throw new Error('Scroll position not preserved');
  if (hotEvents.length !== 1) throw new Error('Expected 1 lyn:hot event');
  if (doc.querySelectorAll('script[data-lyn-runtime]').length < 9) throw new Error('Runtime scripts lost after hotSwap');

  // 2) Edit public/style.css -> CSS-only hot-swap!
  fs.writeFileSync(projectDir + '/public/style.css', 'body { background: #222; }\n');
  const res2 = await sandbox.__lyn.hmrCheck();
  if (res2 !== 'css') throw new Error('Expected css hot-swap, got ' + res2);
  const linkHref = doc.querySelector('link[rel="stylesheet"]').getAttribute('href');
  if (!/\/style\.css\?lyn-hmr=\d+/.test(linkHref)) throw new Error('Stylesheet href not cache-busted: ' + linkHref);
  if (doc.querySelector('[data-pe-id]').__peState.count !== 104) throw new Error('CSS swap altered island state');

  // 3) Introduce syntax error -> error overlay appears!
  fs.writeFileSync(projectDir + '/ui/pages/index.lynp', 'sub Home() { my $x = ; return <div />; }\n');
  const res3 = await sandbox.__lyn.hmrCheck();
  if (res3 !== 'code') throw new Error('Expected code update on broken file, got ' + res3);
  const overlay = doc.querySelector('[data-lyn-hmr-overlay]');
  if (!overlay) throw new Error('Expected compile error overlay');
  if (!overlay.textContent.includes('index.lynp')) throw new Error('Overlay missing error details: ' + overlay.textContent);

  // 4) Save fix -> overlay disappears, new markup appears, island state STILL 104!
  fs.writeFileSync(projectDir + '/ui/pages/index.lynp', `sub Home() {
    my $count = state(1);
    return (
        <section>
            <h1>Heading V3 Fixed</h1>
            <p class="val">{$count}</p>
            <button onClick={sub { $count++; }}>Inc</button>
        </section>
    );
}\n`);
  const res4 = await sandbox.__lyn.hmrCheck();
  if (res4 !== 'code') throw new Error('Expected code recovery, got ' + res4);
  if (doc.querySelector('[data-lyn-hmr-overlay]')) throw new Error('Overlay was not removed after fix');
  if (doc.querySelector('h1').textContent !== 'Heading V3 Fixed') throw new Error('Fixed heading missing');
  if (doc.querySelector('[data-pe-id]').__peState.count !== 104) throw new Error('State lost after error recovery: ' + doc.querySelector('[data-pe-id]').__peState.count);
  if (doc.querySelector('p.val').textContent !== '104') throw new Error('DOM text lost after error recovery');

  console.log('HMR_E2E_OK');
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
JS

    my $js_tmp = tempdir(CLEANUP => 1);
    write_file("$js_tmp/e2e_hmr.js", $harness);
    my $out = `node "$js_tmp/e2e_hmr.js" "$port" "$e2e_dir" 2>&1`;
    my $rc  = $?;
    kill 'TERM', $pid;
    waitpid($pid, 0);

    is($rc, 0, 'Node.js E2E HMR harness exited 0') or diag($out);
    like($out, qr/HMR_E2E_OK/, 'Full browser HMR protocol (poll, state preserve, handler swap, CSS swap, error overlay, auto-recovery) passed');
}

done_testing;
