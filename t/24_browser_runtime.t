use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json);

use Lyn::Compiler::FileCompiler;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Runtime::Helpers;

# Second hardening round (feedback/hardening-round2.md), the part in the browser runtime (runtime/*.js): what HTML
# shown with html={...} or raw_html() can reach, what navigation swaps in and runs, and that the browser writes
# attributes as the server does. The scenarios run in Node, against runtime/dist and a small DOM (t/js).

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'round2-test-secret-0123456789abcdef0123';

my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $DIST = "$FindBin::Bin/../runtime/dist";

# The pages of an app with these files, as { path => { status, headers, body } }
sub pages_of ($files, @paths) {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui"; mkdir "$dir/ui/pages";
    for my $name (keys %$files) {
        open my $fh, '>:encoding(UTF-8)', "$dir/ui/pages/$name.lynp" or die "$name: $!";
        print $fh $files->{$name};
        close $fh;
    }
    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    my %pages;
    for my $path (@paths) {
        my $res = $app->handle(Lyn::Http::Request->new(path => $path));
        is($res->status, 200, "$path renders") or diag($res->body);
        $pages{$path} = { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $res->body };
    }
    return \%pages;
}

# Runs a scenario in Node. It sees the browser as `b` (not started), and $, $$, errors, settle, assert, start, nativeDom
sub browser ($name, $pages, $start, $scenario) {
    SKIP: {
        skip 'node is not installed', 1 unless $NODE;
        my $dir = tempdir(CLEANUP => 1);
        my %in = (lib => "$FindBin::Bin/js/fake-browser.cjs", dist => $DIST, start => $start, pages => $pages);
        open my $fh, '>:raw', "$dir/scenario.cjs" or die $!;
        print $fh 'const IN = ', encode_json(\%in), ";\n", <<'JS', "(async () => {\n", $scenario, <<'JS';
const assert = require('assert');
const { installBrowser, settle } = require(IN.lib);
const pages = IN.pages;
console.error = () => {};
// A walk round in circles shows as a failure, not as a hung test run
const watchdog = new Worker_();
function Worker_() {
  const { Worker } = require('worker_threads');
  const w = new Worker("setTimeout(() => { require('fs').writeSync(1, 'the scenario did not end'); process.kill(process.pid, 'SIGKILL'); }, 20000)", { eval: true });
  w.unref();
  return w;
}
let b, $, $$, errors;
function open_() { b = installBrowser(pages, IN.start); ({ $, $$, errors } = b); }
function start() { b.start(IN.dist); }
/**
 * A browser's own Element.prototype.closest and Node.prototype.parentElement, which the name of a form control
 * doesn't get in the way of. real says where a form sits whose parentNode a scenario replaced.
 */
const real = new Map();
function nativeDom() {
  const up = (el) => { const p = real.has(el) ? real.get(el) : el.parentNode; return p && p.nodeType === 1 ? p : null; };
  Object.defineProperty(Node.prototype, 'parentElement', { configurable: true, get() { return up(this); } });
  global.Element = class Element {
    closest(selector) {
      for (let el = this; el; el = up(el)) if (el.matches(selector)) return el;
      return null;
    }
  };
}
open_();
JS
})().then(() => { require('fs').writeSync(1, 'ok'); process.exit(0); }, (e) => { require('fs').writeSync(1, String((e && e.stack) || e)); process.exit(1); });
JS
        close $fh;
        open my $out, '-|', $NODE, "$dir/scenario.cjs" or die "node: $!";
        my $got = do { local $/; <$out> } // '';
        close $out;
        is($got, 'ok', $name);
    }
}

my $SECRET = <<'LYNP';
sub Danger() {
    my $n = state(0);
    return (<button class="danger" onClick={sub { $n++; }}>{$n}</button>);
}
LYNP

# What somebody wrote, after a sanitizer that keeps data-* attributes: a component of the app, elements that take the
# page's own handlers and text, and the markers of a block
my $PLANTED = '<div data-pe-id="zz" data-pe-comp="Danger"><p>x</p></div>'
    . '<u data-pe-e="1">click me</u><!--pe:t:1-->note<!--/pe:t:1--><!--pe:b:1--><i>mine</i><!--/pe:b:1-->';

subtest 'island markers inside html={...} content are ignored' => sub {
    my $pages = pages_of({ index => $SECRET . <<"LYNP" }, '/');
sub Index(\$params = {}) {
    my \$n = state(0);
    my \$rows = state(['a']);
    my \$later = state('');
    return (<div>
        <button class="real" onClick={sub { \$n++; \$later = '<div class="after" data-pe-id="yy" data-pe-comp="Danger"><b data-pe-e="1">b</b></div>'; }}>{\$n}</button>
        <ul>{map { <li>{\$_}</li> } \@\$rows}</ul>
        <section class="bio" html={q|$PLANTED|}></section>
        <section class="later" html={\$later}></section>
        {\$n > 0 ? <section class="block" html={\$later}></section> : undef}
        {\$n >= 0 ? <section class="adopted" html={'<div data-pe-id="xx" data-pe-comp="Danger"></div>'}></section> : undef}
        <Danger />
    </div>);
}
LYNP
    my $body = $pages->{'/'}{body};
    like($body, qr/<section class="bio"[^>]* data-pe-html(?:="")?>/, 'the server marks the element');
    browser('and the browser takes nothing in it for its own', $pages, '/', <<'JS');
const before = $('section[class="bio"]').childNodes.map((n) => n.nodeType === 8 ? n.nodeValue : n.textContent).join('|');
start();
const bio = $('section[class="bio"]');
const planted = bio.querySelector('[data-pe-comp="Danger"]');
assert.ok(planted && !planted.__peHydrated, 'a planted component stays HTML');
const text = $('button[class="real"]');
bio.querySelector('u').click();
await settle();
assert.strictEqual(text.textContent, '0', 'a planted element gets no handler');
text.click();
await settle();
assert.strictEqual(text.textContent, '1', 'the real button works');
assert.strictEqual(bio.childNodes.map((n) => n.nodeType === 8 ? n.nodeValue : n.textContent).join('|'), before, 'the content is as it was');
for (const cls of ['later', 'block', 'adopted']) {
  const el = $('section[class="' + cls + '"]');
  assert.ok(el.hasAttribute('data-pe-html'), cls + ': the browser marks it too');
  const island = el.querySelector('[data-pe-comp="Danger"]');
  assert.ok(island && !island.__peHydrated, cls + ': nor is a component hydrated in content set later');
}
assert.ok($('button[class="danger"]').__peHydrated, 'the real component is');
assert.strictEqual(errors.length, 0);
JS
};

subtest 'nor those in raw_html()' => sub {
    my $html = $PLANTED . '<p title="data-pe-id">data-pe-id</p><!pe:t:1><//pe:b:1><DIV DATA-PE-ID="q" data-pe-comp="Danger"></DIV><lyn-slot>s</lyn-slot>';
    my $pages = pages_of({ index => $SECRET . <<"LYNP" }, '/');
sub Index(\$params = {}) {
    my \$n = state(0);
    return (<div><button class="real" onClick={sub { \$n++; }}>{\$n}</button><em>Note: {raw_html(q|$html|)} by Ada</em><Danger /></div>);
}
LYNP
    browser('they are text', $pages, '/', <<'JS');
start();
const em = $('em');
assert.strictEqual(em.querySelectorAll('[data-pe-id]').length + em.querySelectorAll('[data-pe-e]').length, 0);
const p = em.querySelector('p[title]');
assert.strictEqual(p.textContent + p.getAttribute('title'), 'data-pe-iddata-pe-id', 'text and other values read the same');
em.querySelector('u').click();
$('button[class="real"]').click();
await settle();
assert.strictEqual($('button[class="real"]').textContent, '1');
assert.ok(/^Note: x.*note.*mine.* by Ada$/.test(em.textContent), em.textContent);
assert.ok($('button[class="danger"]').__peHydrated, 'the real component works');
assert.strictEqual(errors.length, 0);
JS
    my $own = Lyn::Runtime::RawHtml->new('<div data-pe-id="i1"></div>');
    is(raw_html($own)->html, '<div data-pe-id="i1"></div>', 'markup of the page itself keeps its markers');
    is(raw_html('<b class="x">a - b</b><!-- c -->')->html, '<b class="x">a - b</b><!-- c -->', 'and other HTML is as it was');
};

subtest 'forms whose controls are named like DOM properties' => sub {
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index($params = {}) {
    my $n = state(0);
    my $bio = '<form data-pe-id="x" data-pe-comp="y"><input name="getAttribute"><i data-pe-e="9"></i><!--c--></form>'
        . '<form data-pe-e="8"><input name="closest"><input name="parentElement"><b data-pe-e="7"></b></form>';
    return (<div><section html={$bio}></section><button onClick={sub { $n++; }}>{$n}</button></div>);
}
LYNP
    browser('stop no island', $pages, '/', <<'JS');
for (const form of $$('form')) {
  for (const input of form.querySelectorAll('input')) Object.defineProperty(form, input.getAttribute('name'), { value: input });
}
// Before the island in document order, as a comment shown above it
const holder = document.createElement('div');
holder.setAttribute('data-pe-html', '');
document.body.insertBefore(holder, document.body.childNodes[0]);
holder.appendChild($$('form')[0]);
nativeDom();
start();
$('button').click();
await settle();
assert.strictEqual($('button').textContent, '1', 'the island around it hydrated');
assert.strictEqual(errors.length, 0);
JS
};

# Rows built from templates share one listener on their parent, which data-pe-re steers. This compiler writes
# __pe.h() and no templates, so the component is written by hand.
subtest 'data-pe-re in html={...} content runs no handler of the row' => sub {
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index($params = {}) {
    my $rows = state([{ id => 1 }]);
    my $n = state(0);
    return (<ul>{map { <li onClick={sub { $n++; }}>{$_->{id}}</li> } @$rows}</ul>);
}
LYNP
    browser('only the real button does', $pages, '/', <<'JS');
$('[data-pe-comp]').setAttribute('data-pe-comp', 'Notes');
nativeDom();
start();
const ul = $('ul');
const log = [];
const src = JSON.stringify({ tree: ['li', {}, ['div', {}], ['button', {}, 'Delete']], parts: [[[0], 0, 'html']], events: [[[1], 'click']] });
__lyn.register('Notes', { blocks: { 1: (s) => __pe.l(src, s.rows, (r) => r.id, (r, out, i) => { out[i] = r.body; }, [(st, p, e, r) => { log.push(r.id); }]) } });
const body = '<b>note</b><form><input name="parentElement"></form><div data-pe-html=""><u>nested</u></div>';
ul.__peState.rows = [{ id: 3, body }, { id: 4, body: '<i>four</i>' }];
await settle();
const button = $$('button')[0];
const token = button.getAttribute('data-pe-re');
assert.ok(/^click:/.test(token), 'rows share one listener');
button.click();
assert.deepStrictEqual(log, [3], 'the real button works');
for (const el of [$('b'), $('u'), $('u').parentNode]) el.setAttribute('data-pe-re', token);
$('b').click();
assert.strictEqual(log.length, 1, 'a click in the note runs no handler of the row');
$('u').click();
assert.strictEqual(log.length, 1, 'nor when the note brings a data-pe-html of its own');
// <form><input name="parentNode">: the form answers with its input, and a walk up by that property never ends
const form = $('form');
const input = form.querySelector('input');
real.set(form, form.parentNode);
form.parentNode = input;
for (const fn of ul.listeners.get('click')) fn({ type: 'click', target: input, currentTarget: ul });
assert.strictEqual(log.length, 1);
assert.strictEqual(errors.length, 0);
JS
};

subtest 'an element with id="__lynZ" is not the z-index store' => sub {
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index($params = {}) {
    my $z = state(0);
    return (<div><button class="up" onClick={sub { $z = z_index_next('modal'); }}>{$z}</button><button class="down" onClick={sub { z_index_release('modal', $z); $z = z_index_next('modal'); }}>x</button></div>);
}
LYNP
    browser('it is replaced', $pages, '/', <<'JS');
// What the browser answers for that element: an object whose named properties are its own
const clobber = global.__lynZ = new (class HTMLFormElement {})();
clobber.modal = { toString: () => 'x' };
start();
$('button[class="up"]').click();
await settle();
assert.strictEqual($('button[class="up"]').textContent, '1301');
global.__lynZ = clobber;
$('button[class="down"]').click();
await settle();
assert.strictEqual($('button[class="up"]').textContent, '1301', 'on release too');
assert.notStrictEqual(global.__lynZ, clobber);
$('button[class="up"]').click();
await settle();
assert.strictEqual($('button[class="up"]').textContent, '1302', 'the store itself is kept');
assert.strictEqual(errors.length, 0);
JS
};

my %SITE = (
    layout => "sub Layout(\$children = undef) { my \$o = state(0); return (<div><a href=\"/about\">About</a><button onClick={sub { \$o++; }}>{\$o}</button><main>{\$children}</main></div>); }\n",
    index  => "sub Index(\$params = {}) { return (<h1>Home</h1>); }\n",
    about  => "sub About(\$params = {}) { return (<h1>About</h1>); }\n",
);

subtest 'navigation swaps in pages only, and honours their nonces' => sub {
    my $pages = pages_of(\%SITE, '/', '/about');
    browser('downloads, sandboxed documents and injected scripts', $pages, '/', <<'JS');
const pwn = 'global.pwned = (global.pwned || 0) + 1;';
// An uploaded file that copies a page of the site, with a script of its own
const upload = (headers, edit = (body) => body) => ({
  status: 200,
  headers: { ...pages['/about'].headers, ...headers },
  body: edit(pages['/about'].body.replace('</body>', `<script data-lyn-components>${pwn}</script></body>`)),
});
pages['/upload'] = upload({ 'Content-Disposition': 'attachment; filename="cv.html"' });
pages['/sandboxed'] = upload({ 'Content-Security-Policy': "default-src 'none'; sandbox" });
// A page whose content carries an injected script its own policy blocks: no nonce, or a guessed one
pages['/injected'] = upload({ 'Content-Security-Policy': "script-src 'self' 'nonce-r4nd0m'" }, (body) => body
  .replace('</head>', `<script>${pwn}</script><script src="/plain.js"></script></head>`)
  .replace('</body>', `<script data-lyn-components nonce="guess">${pwn}</script>`
    + '<script data-lyn-components nonce="r4nd0m">global.allowed = true;</script></body>'));
pages['/'].body = pages['/'].body.replace(/data-lyn-runtime/, 'data-lyn-runtime nonce="here"');
open_();
start();
for (const to of ['/upload', '/sandboxed']) {
  await __lyn.navigate(to);
  await settle();
  assert.strictEqual(global.pwned, undefined, to + ' runs no script');
  assert.deepStrictEqual(b.fullLoads, ['https://app.test' + to], to + ' is left to the browser');
  assert.strictEqual(location.pathname, '/');
  b.fullLoads.length = 0;
}
await __lyn.navigate('/injected');
await settle();
assert.strictEqual(location.pathname, '/injected', 'the page itself is shown');
assert.strictEqual(global.pwned, undefined, "a script without the nonce of the page's policy does not run");
assert.strictEqual(global.allowed, true, 'one with it does');
const added = $$('script[src="/plain.js"]')[0];
assert.ok(added && added.getAttribute('nonce') === null, "a script file without a nonce does not get this page's");
assert.ok(!$$('script').some((s) => s.parentNode === document.head && /pwned/.test(s.textContent)), 'nor is an inline one added to the head');
await __lyn.navigate('/about');
await settle();
assert.strictEqual(location.pathname, '/about');
assert.strictEqual($('h1').textContent, 'About');
assert.strictEqual(b.fullLoads.length, 0, 'pages without such a policy are swapped in as before');
JS
};

subtest 'navigation never swaps in the page of another site' => sub {
    my $pages = pages_of(\%SITE, '/', '/about');
    browser('where a redirect leads off the site', $pages, '/', <<'JS');
pages['https://evil.test/x'] = null;
const evil = { ...pages['/about'], body: pages['/about'].body.replace('</body>', '<script data-lyn-components>global.pwned = true;</script></body>') };
start();
await __lyn.navigate('/about');
await settle();
// Going back is the case where nothing stops it: no history entry is made, which the browser refuses for another site
pages['/'] = { status: 302, headers: { Location: 'https://evil.test/x' }, body: '' };
pages['/x'] = evil;
history.back();
await settle(20);
assert.strictEqual(global.pwned, undefined, 'its script does not run');
assert.deepStrictEqual(b.fullLoads, ['https://evil.test/x'], 'the browser goes there itself');
JS
};

subtest 'a lyn-slot in the content is not the layout\'s' => sub {
    my $pages = pages_of({ %SITE, about => <<'LYNP' }, '/', '/about');
sub About($params = {}) { return (<div><section html={'<lyn-slot data-pe-slot="Layout">planted</lyn-slot>'}></section><h1>About</h1></div>); }
LYNP
    browser('of either page', $pages, '/about', <<'JS');
// The content comes first when the layout shows some above its children
const planted = $('section');
$('main').parentNode.insertBefore(planted, $('main'));
start();
await __lyn.navigate('/');
await settle();
assert.strictEqual($('section').textContent, 'planted', 'it is left alone');
assert.strictEqual($('h1').textContent, 'Home');
assert.strictEqual(b.fullLoads.length, 0);
JS
};

subtest 'Page->redirect keeps to the site in the browser too' => sub {
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index($params = {}) {
    my $next = state('');
    my $go   = state('');
    Page->redirect($go) if $go;
    return (<div>
        <button class="set" onClick={sub { $next = '//evil.test/a'; }}>set</button>
        <button class="plain" onClick={sub { Page->redirect($next); }}>go</button>
        <button class="off" onClick={sub { Page->redirect($next, 302, allow_external => 0); }}>go</button>
        <button class="allowed" onClick={sub { Page->redirect($next, 302, allow_external => 1); }}>go</button>
        <button class="local" onClick={sub { Page->redirect('/about', 303); }}>go</button>
    </div>);
}
LYNP
    browser('from handlers', $pages, '/', <<'JS');
start();
$('button[class="set"]').click();
await settle();
for (const cls of ['plain', 'off']) $('button[class="' + cls + '"]').click();
await settle();
assert.deepStrictEqual(b.fullLoads, [], 'another site is refused');
assert.strictEqual(errors.length, 2, 'and reported');
$('button[class="allowed"]').click();
await settle();
assert.deepStrictEqual(b.fullLoads, ['https://evil.test/a'], 'unless allow_external => 1 says so');
JS
    my $js = sub ($args) {
        Lyn::Compiler::FileCompiler->compile_source(<<"LYNP", file => 'Home.lynp')->{js_components}{Home};
sub Home() {
    my \$to = state('');
    Page->redirect($args);
    return (<button onClick={sub { \$to = '/x'; }}>{\$to}</button>);
}
LYNP
    };
    like($js->('$to'), qr/\{ kind: "redirect", fn: \(s, p\) => \(s\.to\) \}/, 'a reactive redirect has its URL');
    like($js->('$to, 302, allow_external => 1'), qr/fn: \(s, p\) => \(s\.to\), external: \(s, p\) => __pe\.pl\.truthy\(1\) \}/, 'and whether it may leave the site');
};

# The same values as the server writes them and as the browser does
subtest 'the browser writes attributes as the server does' => sub {
    my @cases = (
        [ style => { color => 'red; position: fixed; inset: 0', width => '3px' }, 'color: red\; position: fixed\; inset: 0; width: 3px' ],
        [ style => { 'color: red; top' => '0' }, 'color: red\; top: 0' ],
        [ style => { color => '} body { display: none' }, 'color: \} body \{ display: none' ],
        [ style => { color => "red\\", top => '1px' }, 'color: red\\\; top: 1px' ],
        [ style => { color => 'red\;x', '--a\\' => "\\\n;" }, "--a\\\\: \\\n\\;; color: red\\;x" ],
        [ style => { background => 'url("data:image/png;base64,AA==")', fontFamily => q{'A;B', serif}, width => 'calc(1px + (2px * 3))' },
            q{background: url("data:image/png\;base64,AA=="); font-family: 'A\;B', serif; width: calc(1px + (2px * 3))} ],
        [ style => { content => '"\201C"', color => undef, top => JSON::PP::false, zIndex => 3 }, 'content: "\201C"; z-index: 3' ],
        [ data   => "java\tscript:alert(1)", 'about:blank#blocked' ],
        [ data   => 'data:text/html,<script>alert(1)</script>', 'about:blank#blocked' ],
        [ data   => '/files/a.pdf', '/files/a.pdf' ],
        [ 'data-id' => 'javascript:x', 'javascript:x' ],
        [ srcset => 'data:image/png;base64,AA== 1x, /b.png 2x', 'data:image/png;base64,AA== 1x, /b.png 2x' ],
        [ srcset => 'a.png,b.png 2x ,javascript:alert(1) 3x', 'a.png, b.png 2x, about:blank#blocked 3x' ],
        [ srcset => 'data:text/html;base64,AA==, c.png', 'about:blank#blocked, c.png' ],
    );
    for my $c (@cases) {
        is(Lyn::Runtime::Helpers::_lyn_render_attr($c->[0], $c->[1]), " $c->[0]=\"" . Lyn::Runtime::Helpers::_lyn_attr($c->[2]) . '"', "server: $c->[0]");
    }
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index($params = {}) { my $v = state(undef); return (<div><object data={$v} style={$v}></object><img srcset={$v} data-id={$v} /></div>); }
LYNP
    browser('browser', $pages, '/', 'const cases = ' . encode_json(\@cases) . ";\n" . <<'JS');
let applyAttr;
start();
__lyn.extend('probe', (r) => { applyAttr = r.applyAttr; });
for (const [name, value, want] of cases) {
  const el = document.createElement('object');
  applyAttr(el, name, value);
  assert.strictEqual(el.getAttribute(name), want, name);
}
JS
};

done_testing;
