use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json);

use Lyn::Http::App;
use Lyn::Http::Request;

# The browser runtime keeps one broken island from taking down the others: each component's script runs on its own
# after an SPA navigation and a hot reload (runtime/nav.js runScript), and __pe.h (runtime/blocks.js) never makes a
# <script> or a <base>, or anything for a tag that is not a tag name. The scenarios run in Node, against runtime/dist
# and a small DOM (t/js).

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'script-isolation-test-secret-0123456789ab';

my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $DIST = "$FindBin::Bin/../runtime/dist";

# The pages of an app with these files, as { path => { status, headers, body } }
sub pages_of ($files, $dev, @paths) {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui"; mkdir "$dir/ui/pages";
    for my $name (keys %$files) {
        open my $fh, '>:encoding(UTF-8)', "$dir/ui/pages/$name.lynp" or die "$name: $!";
        print $fh $files->{$name};
        close $fh;
    }
    my $app = Lyn::Http::App->new(root => $dir, dev => $dev);
    my %pages;
    for my $path (@paths) {
        my $res = $app->handle(Lyn::Http::Request->new(path => $path));
        is($res->status, 200, "$path renders") or diag($res->body);
        $pages{$path} = { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $res->body };
    }
    return \%pages;
}

# Runs a scenario in Node. It sees the browser as `b` (not started), and $, $$, errors, settle, assert, start, open_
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
const { Worker } = require('worker_threads');
new Worker("setTimeout(() => { require('fs').writeSync(1, 'the scenario did not end'); process.kill(process.pid, 'SIGKILL'); }, 20000)", { eval: true }).unref();
let b, $, $$, errors;
function open_() { b = installBrowser(pages, IN.start); ({ $, $$, errors } = b); }
function start() { b.start(IN.dist); }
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

# Three islands, each a component of its own and so a script of its own (in name order: Before, Broken, Third)
my %APP = (
    layout => "sub Layout(\$children = undef) { return (<div><nav>Site</nav><main>{\$children}</main></div>); }\n",
    index => "sub Index(\$params = {}) { return (<div><a href=\"/three\">Three</a><a href=\"/other\">Other</a><h1>Home</h1></div>); }\n",
    three => <<'LYNP',
sub Before() { my $n = state(0); return (<button class="before" onClick={sub { $n++; }}>{$n}</button>); }
sub Broken() { my $n = state(0); return (<button class="broken" onClick={sub { $n++; }}>{$n}</button>); }
sub Third() { my $n = state(0); return (<button class="third" onClick={sub { $n++; }}>{$n}</button>); }
sub Three($params = {}) { return (<div><a href="/">Home</a><Before /><Broken /><Third /></div>); }
LYNP
    other => <<'LYNP',
sub Before2() { my $n = state(0); return (<button class="before" onClick={sub { $n++; }}>{$n}</button>); }
sub Broken2() { my $n = state(0); return (<button class="broken" onClick={sub { $n++; }}>{$n}</button>); }
sub Third2() { my $n = state(0); return (<button class="third" onClick={sub { $n++; }}>{$n}</button>); }
sub Other($params = {}) { return (<div><Before2 /><Broken2 /><Third2 /></div>); }
LYNP
);

# What the scenarios share: breaking a component's script, and clicking an island's button
my $HELPERS = <<'JS';
// The page with the script of component `comp` made to fail: code that doesn't parse, or that throws
const breakScript = (path, comp, how) => {
  const re = new RegExp('__lyn\\.register\\("' + comp + '", \\{');
  assert.ok(re.test(pages[path].body), comp + ' has a script of its own');
  pages[path].body = pages[path].body.replace(re, how === 'throws'
    ? 'window.__brokenRuns = (window.__brokenRuns || 0) + 1; throw new Error("broken"); $&'
    : '$& ) '); // (it doesn't parse)
};
// Whether the island's button counts its clicks
const works = async (sel) => {
  const before = $(sel).textContent;
  $(sel).dispatchEvent({ type: 'click' });
  await settle();
  return $(sel).textContent === String(Number(before) + 1);
};
const failures = () => errors.map((e) => e.component + ': ' + e.where + ': ' + (e.error && e.error.name));
JS

subtest 'one broken component script never stops the others after a navigation' => sub {
    my $pages = pages_of(\%APP, 0, '/', '/three', '/other');
    browser('through lyn.evalScript, then as an added <script>', $pages, '/', $HELPERS . <<'JS');
breakScript('/three', 'Broken', 'syntax');
breakScript('/other', 'Broken2', 'syntax');
start();
await __lyn.navigate('/three');
await settle(20);
assert.deepStrictEqual(b.fullLoads, [], 'swapped in place');
assert.strictEqual(location.pathname, '/three');
assert.deepStrictEqual(failures(), ['Broken: navigating: SyntaxError'], 'the broken script is reported once, with its component');
assert.ok(await works('button.before'), 'the island before it works');
assert.ok(await works('button.third'), 'the island after it works');
assert.ok(!(await works('button.broken')), 'the broken one stays static');

// As a browser runs an added <script>: its error isn't thrown to the code that added it, but fired on the window
__lyn.evalScript = null;
const windowErrors = new Set();
const addEventListener = global.addEventListener;
global.addEventListener = (type, fn) => (type === 'error' ? windowErrors.add(fn) : addEventListener(type, fn));
global.removeEventListener = (type, fn) => { if (type === 'error') windowErrors.delete(fn); };
const prevented = [];
const body = document.body;
const appendChild = body.appendChild;
body.appendChild = function (node) {
  const out = appendChild.call(this, node);
  if (node.tagName === 'SCRIPT' && !node.hasAttribute('type')) { // (not the islands' state)
    try {
      require('vm').runInThisContext(node.textContent);
    } catch (error) {
      const event = { type: 'error', error, message: String(error), defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
      for (const fn of [...windowErrors]) fn(event);
      prevented.push(event.defaultPrevented);
    }
  }
  return out;
};
errors.length = 0;
await __lyn.navigate('/other');
await settle(20);
assert.deepStrictEqual(b.fullLoads, []);
assert.strictEqual(location.pathname, '/other');
assert.deepStrictEqual(failures(), ['Broken2: navigating: SyntaxError'], 'reported once, from the error event');
assert.deepStrictEqual(prevented, [true], 'and not also left to the browser as uncaught');
assert.strictEqual(windowErrors.size, 0, 'the listener is gone once the scripts ran');
assert.ok(await works('button.before'), 'the island before it works');
assert.ok(await works('button.third'), 'the island after it works');

// An error event without an error (a script from another origin, its details hidden) is reported too
body.appendChild = function (node) {
  const out = appendChild.call(this, node);
  if (node.tagName === 'SCRIPT' && !node.hasAttribute('type')) for (const fn of [...windowErrors]) fn({ type: 'error', message: 'Script error.' });
  return out;
};
errors.length = 0;
await __lyn.navigate('/three');
await settle(20);
assert.deepStrictEqual(errors.map((e) => e.component + ': ' + e.error.message),
  ['null: Script error.', 'Before: Script error.', 'Broken: Script error.', 'Third: Script error.'],
  'each script on its own (the Perl helpers first: no component)');
JS
};

subtest 'nor after a hot reload' => sub {
    my $pages = pages_of(\%APP, 1, '/three');
    browser('the scripts after a throwing one still run', $pages, '/three', $HELPERS . <<'JS');
pages['/_lyn/hmr'] = { status: 200, headers: { 'Content-Type': 'application/json' }, body: '{"code":"a","css":"a"}' };
const edited = { ...pages['/three'] };
start();
assert.strictEqual(__lyn.hmrMode(), 'poll');
await settle(10);
__lyn.hmrInterval = 1e9;
assert.deepStrictEqual(errors, []);
for (const sel of ['button.before', 'button.broken', 'button.third']) assert.ok(await works(sel), sel + ' works before');

pages['/three'] = edited;
breakScript('/three', 'Broken', 'throws');
pages['/_lyn/hmr'].body = '{"code":"b","css":"a"}';
assert.strictEqual(await __lyn.hmrCheck(), 'code', 'the edit is applied');
assert.strictEqual(window.__brokenRuns, 1);
assert.deepStrictEqual(errors.map((e) => e.component + ': ' + e.where + ': ' + e.error.message), ['Broken: hot reload: broken'], 'reported once');
for (const sel of ['button.before', 'button.third']) {
  assert.strictEqual($(sel).textContent, '1', sel + ' keeps its state');
  assert.ok(await works(sel), sel + ' works');
}
JS
};

# A page of hand-made markup: a port's island whose blocks take their tag names from its state
my $PORT_PAGE = '<!DOCTYPE html><html><head><title>T</title></head><body>'
    . '<div data-pe-id="pe-port" data-pe-comp="Port">'
    . '<!--pe:b:0--><p>hi</p><!--/pe:b:0--><!--pe:b:1--><b>before</b><p>hi</p><i>after</i><!--/pe:b:1-->'
    . '<!--pe:b:2--><!--/pe:b:2--><svg><!--pe:b:3--><circle></circle><!--/pe:b:3--></svg></div>'
    . '<script src="/_lyn/assets/lyn.js" data-lyn-runtime></script><script src="/_lyn/assets/blocks.js" data-lyn-runtime></script>'
    . '<script type="application/json" data-pe-state="pe-port">{"state":{"tag":"p","text":"hi","on":false,"svgTag":"circle"},"props":{}}</script>'
    . '</body></html>';

subtest '__pe.h makes no <script> or <base>, nor an element for what is not a tag name' => sub {
    my $pages = { '/' => { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $PORT_PAGE } };
    browser('tag names from data', $pages, '/', <<'JS');
start();
const made = [];
const createElement = document.createElement.bind(document);
const createElementNS = document.createElementNS.bind(document);
document.createElement = (t) => { made.push(String(t).toLowerCase()); return createElement(t); };
document.createElementNS = (ns, t) => { made.push(String(t).toLowerCase()); return createElementNS(ns, t); };
const tpl = JSON.stringify({ tree: ['div', {}, ['SCRIPT', {}, 'window.ran = true'], ['b', {}, 0]], parts: [[[1, 0], 2, null]] });
__lyn.register('Port', {
  blocks: {
    0: (s) => __pe.h(s.tag, null, s.text),
    1: (s) => __pe.frag(__pe.h('b', null, 'before'), __pe.h(s.tag, null, s.text), __pe.h('i', null, 'after')),
    2: (s) => (s.on ? __pe.t(tpl, null, [s.text]) : null),
    3: (s) => __pe.h(s.svgTag, { r: '1' }, s.text),
  },
});
const island = $('[data-pe-comp="Port"]');
const P = island.__peState;
const reports = () => errors.map((e) => e.component + ': ' + e.where);
const tags = (node = island) => node.childNodes.filter((n) => n.nodeType === 1).flatMap((el) => [el.tagName.toLowerCase(), ...tags(el)]);
assert.ok(P, 'the island hydrated');
assert.deepStrictEqual(tags(), ['p', 'b', 'p', 'i', 'svg', 'circle']);

P.tag = 'script';
P.text = 'window.ran = true';
await settle();
assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'a <script> from state renders nothing; what is around it stays');
assert.deepStrictEqual(reports(), ['Port: rendering <script>'], 'reported once');
for (const tag of ['SCRIPT', 'ScRiPt']) {
  P.tag = tag;
  await settle();
  assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'in any case');
}
assert.strictEqual(errors.length, 1, 'still reported once');
P.tag = 'base';
P.text = '';
await settle();
P.tag = '#node';
await settle();
P.tag = 42;
await settle();
assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'nor a <base>, nor what is not a tag name');
P.svgTag = 'script';
await settle();
P.svgTag = 'svg:script';
await settle();
assert.deepStrictEqual(tags(), ['b', 'i', 'svg'], 'nor a script in an <svg>');

// A template that holds one keeps its shape, with an inert <template> in its place
P.on = true;
P.text = 'hole';
await settle();
const div = island.querySelector('div');
assert.deepStrictEqual(div.childNodes.map((n) => n.tagName.toLowerCase()), ['template', 'b']);
assert.strictEqual(div.querySelector('b').textContent, 'hole', "the template's values still go where they belong");

P.tag = 'p';
P.text = 'back';
P.svgTag = 'circle';
await settle();
assert.deepStrictEqual(tags(), ['p', 'b', 'p', 'i', 'div', 'template', 'b', 'svg', 'circle'], 'the island goes on working');
assert.ok(!made.includes('script') && !made.includes('base') && !made.includes('svg:script'), 'no such element was made: ' + made.join(','));
assert.strictEqual(window.ran, undefined);
assert.deepStrictEqual(reports(), ['Port: rendering <script>', 'Port: rendering <base>', 'Port: rendering <#node>', 'Port: rendering <42>', 'Port: rendering <svg:script>'],
  'each refused name once (any case)');
JS
};

# In markup that the browser renders again, a field keeps the text it was served with
my $FILLED = <<'LYN';
sub Home() {
    my $t = state('saved text');
    my $lines = state("\nsecond");
    my $n = state(0);
    my $open = state(1);
    return <form>
        <p>{$open ? <b>{$n}<textarea class="value" value={$t}></textarea></b> : <i>closed</i>}</p>
        <p>{$open ? <b>{$n}<textarea class="lines" value={$lines}></textarea><textarea class="child">{$t}</textarea></b> : ''}</p>
        <textarea class="plain" value={$t}></textarea><textarea class="both" value={$t}>child {$n}</textarea>
    </form>;
}
LYN
my $STATIC = <<'LYN';
sub Notes() {
    my ($text, $none) = ("a <b> & \"c\"", undef);
    return <form><textarea class="a" value={$text} rows="2"></textarea><textarea value={$none}>x</textarea><textarea value="1 &amp; 2"></textarea><textarea value={"\nsecond"}></textarea><textarea value={"\r\nthird"}></textarea><textarea value></textarea><textarea>{$text}</textarea><textarea html={"<i>"} value="x"></textarea></form>;
}
LYN

subtest 'a textarea shows its value without the browser\'s part of Lyn' => sub {
    my $body = pages_of({ index => $STATIC }, 0, '/')->{'/'}{body};
    is_deeply([ $body =~ m{<textarea([^>]*)>(.*?)</textarea>}gs ], [
        ' class="a" rows="2"', 'a &lt;b&gt; &amp; &quot;c&quot;', '', '', '', '1 &amp; 2', '', "\n\nsecond", '', "\n\r\nthird", '', '', '', 'a &lt;b&gt; &amp; &quot;c&quot;', ' data-pe-html', '<i>',
    ], 'as its text; a line break it starts with is there twice, since browsers leave out the first');
    $body = pages_of({ index => $FILLED }, 0, '/')->{'/'}{body};
    is_deeply([ $body =~ m{<textarea[^>]*>(.*?)</textarea>}gs ], [ 'saved text', "\n\nsecond", 'saved text', 'saved text', 'saved text' ], 'in a component with state too');
    unlike($body, qr/<textarea[^>]* value=/, 'and not as an attribute');
};

subtest 'a textarea keeps its text in markup that the browser renders again' => sub {
    browser('filled textareas', pages_of({ index => $FILLED }, 0, '/'), '/', <<'JS');
start();
const area = (name) => $('textarea[class="' + name + '"]');
const values = () => ['value', 'lines', 'child', 'plain', 'both'].map((name) => area(name).value);
const state = $('[data-pe-comp="Home"]').__peState;
const field = area('value');
assert.deepStrictEqual(values(), ['saved text', '\nsecond', 'saved text', 'saved text', 'saved text'], 'when the page starts');
state.n = 1;
await settle();
assert.deepStrictEqual(values(), ['saved text', '\nsecond', 'saved text', 'saved text', 'saved text'], 'rendered again');
assert.strictEqual(area('value'), field, 'the same element');
state.t = 'new';
state.lines = '';
await settle();
assert.deepStrictEqual(values(), ['new', '', 'new', 'new', 'new'], 'changed');
state.open = 0;
await settle();
state.open = 1;
await settle();
assert.deepStrictEqual(values(), ['new', '', 'new', 'new', 'new'], 'made in the browser');
assert.strictEqual(errors.length, 0);
JS

    # The server's text stays, with what a visitor typed before the page started
    my $page = pages_of({ index => $FILLED }, 0, '/');
    browser('the text of the server', $page, '/', <<'JS');
const field = $('textarea[class="value"]');
start();
assert.deepStrictEqual([field.value, field.dirty], ['saved text', false], 'untouched, so that a form can reset it');
JS
    browser('typed before the page started', $page, '/', <<'JS');
const field = $('textarea[class="value"]');
field.value = 'typed';
start();
await settle();
assert.strictEqual(field.value, 'typed');
JS
};

done_testing;
