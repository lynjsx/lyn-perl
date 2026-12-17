use v5.34;
use strict;
use warnings;
use Test::More;
use FindBin qw($RealBin);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use JSON::PP qw(encode_json decode_json);

use Lyn::Cli;
use Lyn::Lsp::Server;
use Lyn::Http::App;
use Lyn::Http::DevServer;
use Lyn::Runtime::BrowserRuntime;

my $root_dir      = "$RealBin/..";
my $taskboard_dir = "$root_dir/examples/taskboard";

# 1. CLI commands: new, check (text/json), list (--json), cache, clear
{
    my $tmp = tempdir(CLEANUP => 1);
    my $app_dir = "$tmp/demo";

    my $out_new = '';
    { open my $fh, '>', \$out_new; local *STDOUT = $fh; is(Lyn::Cli->run('new', $app_dir), 0, 'lynp new exits 0'); }
    ok(-f "$app_dir/ui/pages/index.lynp", 'lynp new created index.lynp');
    ok(-f "$app_dir/app.psgi", 'lynp new created app.psgi');

    my $out_chk = '';
    { open my $fh, '>', \$out_chk; local *STDOUT = $fh; is(Lyn::Cli->run('check', $app_dir, '--json'), 0, 'lynp check --json exits 0'); }
    my $chk_data = decode_json($out_chk);
    is($chk_data->{ok}, 1, 'lynp check reports ok => 1');

    my $out_list = '';
    { open my $fh, '>', \$out_list; local *STDOUT = $fh; is(Lyn::Cli->run('list', $taskboard_dir, '--json'), 0, 'lynp list --json exits 0'); }
    my $list_data = decode_json($out_list);
    ok(@{ $list_data->{pages} } >= 2, 'lynp list found TaskBoard pages');
    ok(@{ $list_data->{rpcs} } >= 4, 'lynp list found TaskBoard RPCs');

    my $out_cache = '';
    { open my $fh, '>', \$out_cache; local *STDOUT = $fh; is(Lyn::Cli->run('cache', $app_dir), 0, 'lynp cache exits 0'); }
    ok(-d "$app_dir/.lyn-cache", 'lynp cache created .lyn-cache');

    my $out_clear = '';
    { open my $fh, '>', \$out_clear; local *STDOUT = $fh; is(Lyn::Cli->run('clear', $app_dir), 0, 'lynp clear exits 0'); }
    ok(!-d "$app_dir/.lyn-cache", 'lynp clear removed .lyn-cache');
}

# 2. Built-in LSP 3.17 Server
{
    my $lsp = Lyn::Lsp::Server->new;
    my $init = $lsp->handle_message({ jsonrpc => '2.0', id => 1, method => 'initialize', params => {} });
    is($init->[0]{result}{serverInfo}{name}, 'lyn-perl-lsp', 'LSP initialize returns serverInfo');

    my $uri = 'file:///demo.lynp';
    my $ok_src = "sub save() { return 1; }\nsub Demo() { my \$x = state(0); return <button onClick={sub { \$x = save(); }}>{\$x}</button>; }\n";
    my $d1 = $lsp->handle_message({ jsonrpc => '2.0', method => 'textDocument/didOpen', params => { textDocument => { uri => $uri, text => $ok_src } } });
    is(scalar(@{ $d1->[0]{params}{diagnostics} }), 0, 'LSP didOpen valid .lynp -> 0 diagnostics');

    my $syms = $lsp->handle_message({ jsonrpc => '2.0', id => 2, method => 'textDocument/documentSymbol', params => { textDocument => { uri => $uri } } });
    is(scalar(@{ $syms->[0]{result} }), 2, 'LSP documentSymbol returns component + RPC');

    my $comp = $lsp->handle_message({ jsonrpc => '2.0', id => 3, method => 'textDocument/completion', params => {} });
    ok(@{ $comp->[0]{result}{items} } >= 10, 'LSP completions returned');

    my $hov = $lsp->handle_message({ jsonrpc => '2.0', id => 4, method => 'textDocument/hover', params => { textDocument => { uri => $uri }, position => { line => 1, character => 23 } } });
    like($hov->[0]{result}{contents}{value}, qr/Reactive client-side state/, 'LSP hover returns state() docs');

    my $d2 = $lsp->handle_message({ jsonrpc => '2.0', method => 'textDocument/didChange', params => { textDocument => { uri => $uri }, contentChanges => [ { text => "sub Bad() { return <div></span>; }" } ] } });
    is(scalar(@{ $d2->[0]{params}{diagnostics} }), 1, 'LSP didChange catches JSX mismatch');
}

# 3. Live pure-Perl DevServer TCP HTTP GET + POST RPC
{
    my $app = Lyn::Http::App->from_dir($taskboard_dir, dev => 0);
    my $srv = Lyn::Http::DevServer->new(app => $app, host => '127.0.0.1', port => 0, quiet => 1)->listen;
    my $port = $srv->port;

    my $pid = fork();
    die "fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        $srv->run(max_requests => 2);
        exit 0;
    }

    # Request 1: GET /_lyn/health
    my $sock1 = IO::Socket::INET->new(PeerHost => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 5)
        or BAIL_OUT("Cannot connect to DevServer: $!");
    print $sock1 "GET /_lyn/health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    local $/;
    my $resp1 = <$sock1>;
    close $sock1;
    like($resp1, qr{\AHTTP/1\.1 200 OK}, 'DevServer GET /_lyn/health -> HTTP 200');
    like($resp1, qr{"framework":"lyn-perl"}, 'DevServer health JSON body valid');

    # Request 2: POST /_lyn/rpc
    my $rpc_body = encode_json({ fn => 'list_tasks', args => [] });
    my $sock2 = IO::Socket::INET->new(PeerHost => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 5)
        or BAIL_OUT("Cannot connect to DevServer: $!");
    print $sock2 "POST /_lyn/rpc HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nX-Lyn-Rpc: 1\r\nContent-Length: " . length($rpc_body) . "\r\n\r\n$rpc_body";
    my $resp2 = <$sock2>;
    close $sock2;
    like($resp2, qr{\AHTTP/1\.1 200 OK}, 'DevServer POST /_lyn/rpc -> HTTP 200');
    like($resp2, qr{Ship \.lynp JSX parser}, 'DevServer RPC returned TaskBoard tasks');

    waitpid($pid, 0);
}

# 4. Real Node.js Hydration & HTML5 Drag-and-Drop Verification!
SKIP: {
    skip 'node not installed', 1 unless `which node 2>/dev/null`;

    my $app = Lyn::Http::App->from_dir($taskboard_dir, dev => 0);
    my $res = $app->handle(Lyn::Http::Request->new(method => 'GET', path => '/'));
    my $html = $res->body;

    # Extract compiled inline script & state JSON directly from SSR HTML
    my $inline_js = join "\n", $html =~ m{<script data-lyn-components>\s*(.*?)\s*</script>}sg;
    undef $inline_js unless length $inline_js;
    my ($state_json) = $html =~ m{<script type="application/json" data-pe-state="i1">(.*?)</script>}s;
    ok(defined($inline_js) && defined($state_json), 'Extracted compiled TaskBoard inline JS + state JSON from SSR HTML');

    my $dist = Lyn::Runtime::BrowserRuntime->dist_dir;
    my $harness = <<'JS';
const fs = require('fs');
const vm = require('vm');
const [distDir, inlinePath, statePath] = process.argv.slice(2);
const inlineJs = fs.readFileSync(inlinePath, 'utf8');
const stateJson = fs.readFileSync(statePath, 'utf8');

// Lightweight DOM + DragEvent mock matching browser DOM APIs used by lyn.js & blocks.js
class Node {
  constructor(type) { this.nodeType = type; this.childNodes = []; this.parentNode = null; }
  get nextSibling() {
    if (!this.parentNode) return null;
    const i = this.parentNode.childNodes.indexOf(this);
    return i >= 0 ? (this.parentNode.childNodes[i + 1] || null) : null;
  }
  get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
  get isConnected() { return true; }
  appendChild(c) {
    if (c.nodeType === 11) { while (c.childNodes.length) this.appendChild(c.childNodes[0]); return c; }
    if (c.parentNode) c.parentNode.removeChild(c);
    c.parentNode = this; this.childNodes.push(c); return c;
  }
  insertBefore(c, ref) {
    if (c.nodeType === 11) { while (c.childNodes.length) this.insertBefore(c.childNodes[0], ref); return c; }
    if (c.parentNode) c.parentNode.removeChild(c);
    c.parentNode = this;
    const idx = ref ? this.childNodes.indexOf(ref) : -1;
    if (idx < 0) this.childNodes.push(c); else this.childNodes.splice(idx, 0, c);
    return c;
  }
  removeChild(c) { const i = this.childNodes.indexOf(c); if (i >= 0) { this.childNodes.splice(i, 1); c.parentNode = null; } return c; }
  remove() { if (this.parentNode) this.parentNode.removeChild(this); }
}
class Text extends Node {
  constructor(v) { super(3); this.nodeValue = String(v); }
  get textContent() { return this.nodeValue; }
  splitText(offset) {
    const rest = new Text(this.nodeValue.slice(offset));
    this.nodeValue = this.nodeValue.slice(0, offset);
    if (this.parentNode) this.parentNode.insertBefore(rest, this.nextSibling);
    return rest;
  }
}
class Comment extends Node { constructor(v) { super(8); this.nodeValue = String(v); } }
class Fragment extends Node { constructor() { super(11); } }
class Element extends Node {
  constructor(tag) { super(1); this.tagName = tag.toUpperCase(); this.attrs = Object.create(null); this.listeners = Object.create(null); }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; }
  hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); }
  removeAttribute(k) { delete this.attrs[k]; }
  addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); }
  dispatch(ev, obj = {}) {
    obj.type = ev;
    obj.currentTarget = this;
    if (!obj.target) obj.target = this;
    for (const fn of (this.listeners[ev] || [])) fn.call(this, obj);
  }
  closest(sel) {
    let cur = this;
    while (cur && cur.nodeType === 1) {
      if (sel === '[data-pe-id]' && cur.hasAttribute('data-pe-id')) return cur;
      cur = cur.parentNode;
    }
    return null;
  }
  querySelectorAll(sel) {
    const out = [];
    const walk = (n) => {
      for (const c of n.childNodes) {
        if (c.nodeType === 1) {
          if (sel === '[data-pe-id]' && c.hasAttribute('data-pe-id')) out.push(c);
          else if (sel === '[data-pe-e]' && c.hasAttribute('data-pe-e')) out.push(c);
          else if (sel.startsWith('[data-col="') && c.getAttribute('data-col') === sel.slice(11, -2)) out.push(c);
          else if (sel.startsWith('[data-task-id="') && c.getAttribute('data-task-id') === sel.slice(15, -2)) out.push(c);
          walk(c);
        }
      }
    };
    walk(this);
    return out;
  }
  get textContent() { return this.childNodes.map(c => c.textContent || '').join(''); }
}

const rootEl = new Element('section');
rootEl.setAttribute('data-pe-id', 'i1');
rootEl.setAttribute('data-pe-comp', 'TaskBoard');
const bStart = new Comment('pe:b:1');
const bEnd   = new Comment('/pe:b:1');
rootEl.appendChild(bStart);
rootEl.appendChild(bEnd);

const stateScript = { textContent: stateJson };
const doc = {
  readyState: 'complete',
  title: '',
  body: rootEl,
  documentElement: rootEl,
  createElement: (t) => new Element(t),
  createTextNode: (v) => new Text(v),
  createComment: (v) => new Comment(v),
  createDocumentFragment: () => new Fragment(),
  addEventListener: () => {},
  dispatchEvent: () => {},
  querySelector: (sel) => sel.includes('data-pe-state') ? stateScript : null,
  querySelectorAll: (sel) => sel === '[data-pe-id]' ? [rootEl] : rootEl.querySelectorAll(sel),
  createTreeWalker: (root) => {
    const comments = [];
    const walk = (n) => { for (const c of n.childNodes) { if (c.nodeType === 8) comments.push(c); walk(c); } };
    walk(root);
    let idx = 0;
    return { nextNode: () => comments[idx++] || null };
  },
};

Node.TEXT_NODE = 3;
Node.COMMENT_NODE = 8;

const rpcCalls = [];
const sandbox = {
  window: null,
  document: doc,
  Node,
  Element,
  NodeFilter: { SHOW_COMMENT: 128 },
  location: { href: 'http://127.0.0.1:8083/', pathname: '/', search: '', origin: 'http://127.0.0.1:8083' },
  history: { state: {}, pushState: () => {}, replaceState: () => {} },
  console,
  queueMicrotask,
  setTimeout: () => 0,
  clearTimeout: () => {},
  URL,
  fetch: async (url, opts) => {
    const body = JSON.parse(opts.body);
    rpcCalls.push(body);
    if (body.fn === 'move_task') {
      const [id, col] = body.args;
      const cur = JSON.parse(stateJson).state.tasks.map(t => t.id === id ? { ...t, col } : t);
      return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => JSON.stringify({ ok: true, result: cur }) };
    }
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => '{"ok":true,"result":[]}' };
  },
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
const ctx = vm.createContext(sandbox);

for (const mod of ['lyn', 'blocks', 'server', 'live', 'call', 'nav']) {
  vm.runInContext(fs.readFileSync(`${distDir}/${mod}.js`, 'utf8'), ctx);
}
vm.runInContext(inlineJs, ctx);

// Now blocks.js has mounted all 3 columns & cards with real event listeners!
const cardT4 = rootEl.querySelectorAll('[data-task-id="t4"]')[0];
const colDone = rootEl.querySelectorAll('[data-col="done"]')[0];
if (!cardT4 || !colDone) throw new Error('Expected t4 card and done column in hydrated DOM');

const store = {};
const dt = {
  effectAllowed: '',
  dropEffect: '',
  setData(k, v) { store[k] = v; },
  getData(k) { return store[k] || ''; },
};
let dragOverPrevented = false;
let dropPrevented = false;

cardT4.dispatch('dragstart', { dataTransfer: dt });
colDone.dispatch('dragover', { dataTransfer: dt, preventDefault: () => { dragOverPrevented = true; } });
colDone.dispatch('drop', { dataTransfer: dt, preventDefault: () => { dropPrevented = true; } });

setTimeout(() => {
  if (!dragOverPrevented) throw new Error('onDragOver did not call preventDefault()');
  if (!dropPrevented) throw new Error('onDrop did not call preventDefault()');
  if (dt.effectAllowed !== 'move' || dt.dropEffect !== 'move') throw new Error('dataTransfer move effects not set');
  if (rpcCalls.length !== 1 || rpcCalls[0].fn !== 'move_task' || rpcCalls[0].args[0] !== 't4' || rpcCalls[0].args[1] !== 'done') {
    throw new Error('Unexpected RPC calls: ' + JSON.stringify(rpcCalls));
  }
  const doneCards = colDone.querySelectorAll('[data-task-id="t4"]');
  if (doneCards.length !== 1) throw new Error('t4 card was not re-rendered into done column after drop');
  console.log('HYDRATION_AND_DND_OK');
}, 30);
JS

    my $tmp = tempdir(CLEANUP => 1);
    open my $f1, '>:encoding(UTF-8)', "$tmp/inline.js" or die $!;
    print $f1 $inline_js;
    close $f1;
    open my $f2, '>:encoding(UTF-8)', "$tmp/state.json" or die $!;
    print $f2 $state_json;
    close $f2;
    open my $f3, '>:encoding(UTF-8)', "$tmp/harness.js" or die $!;
    print $f3 $harness;
    close $f3;

    my $node_out = `node "$tmp/harness.js" "$dist" "$tmp/inline.js" "$tmp/state.json" 2>&1`;
    is($?, 0, 'Node.js lyn.js + blocks.js hydration & HTML5 Drag-and-Drop exited 0')
        or diag("Node output:\n$node_out");
    like($node_out, qr/HYDRATION_AND_DND_OK/, 'Real HTML5 Drag-and-Drop invoked move_task("t4", "done") RPC and moved card to done column');
}

done_testing;
