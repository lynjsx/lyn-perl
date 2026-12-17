# Lyn Perl: docs-only challenge (2026-12-17)

## 1. Summary

I built one app (`feedback/doc-challenge-2026-12-17/app/`, scaffolded with `lynp new`) using only `README.md`,
`llms.txt`, `SECURITY.md` and `docs/**`. It has:

- a deep server render: 9 nested components, a recursive `TreeNode` (depth 50, 1,951 nodes), if/elsif chains,
  3-deep loops with `next`/`last`, and number edge cases
- a 10,000-row table filtered, sorted and paged on the server with `Page->query`, `sort_by` and `slice`, plus the
  UI kit `Pagination`
- a 10,000-row `DataTable` island
- a CSV parser, an expression parser and a markdown parser, reachable as `route()` endpoints and as server functions
- JSON, query-string and malformed-input probes
- a "workbench" island with nested state (add, remove, reorder, edit, nested tags, bulk-text import, client
  validation, server save)
- a three-way parity page (SSR, browser, RPC) and minimal parity probes
- a sign-in, a 3-step wizard with server state, an RPC chain (review then submit with a single-use signed token),
  `live()` with two sessions, uploads with `call()` progress, auth pages, 404 and error pages, hostile-input pages,
  SPA navigation with a layout island, an `AppTester` suite, and production-mode checks

I drove the browser side with headless Chrome over CDP (`harness/`). I ran `app.psgi`, which holds the session
middleware, under a 60-line core-Perl PSGI runner (`harness/psgi_run.pl`), because `lynp serve` ignores it (DC-18)
and Plack is not installed.

| Category | High | Medium | Low | Total |
|---|---|---|---|---|
| Bug | 6 | 5 | 2 | 13 |
| Crash | 1 | 0 | 0 | 1 |
| Parity | 1 | 2 | 1 | 4 |
| Security | 0 | 0 | 0 | 0 |
| Perf | 0 | 2 | 1 | 3 |
| Doc gap | 0 | 5 | 1 | 6 |
| Doc wrong | 0 | 1 | 2 | 3 |
| **Total** | **8** | **15** | **7** | **30** |

**Top 5**

1. **DC-01**: browser code that uses `for`/`foreach`, statement modifiers, `my @arr`, regexes, `..` or a hash built
   with `map` compiles to invalid or wrong JS. `lynp check` and `lynp compile` report nothing. One such component
   breaks every island on the page.
2. **DC-05**: with SPA navigation, the new page's island picks up the previous page's island state, because island
   ids are reused. Workbench data is replaced by Home's `{count: 1}`.
3. **DC-06**: a child component rendered inside an island's reactive markup never updates in the browser
   (`TypeError: __pe.comp is not a function`). This happens in dev and production.
4. **DC-11**: query strings, route params, form fields, multipart fields and file names arrive as undecoded UTF-8
   bytes, while JSON and RPC arguments are decoded. Non-ASCII search finds nothing, `validate` `max:` counts bytes,
   and values come back garbled (`ZoÃ«`).
5. **DC-03**: `Page->title("…$local…")` turns a page with no state into an island. If the page also reads
   `Page->query`, the raw Perl `Page->query("q")` is sent to the browser as JS, which is a SyntaxError and kills
   every island on the page. A common search-page pattern breaks.

Unless a finding says otherwise, these ran against the dev server (`lynp serve`, port 9240). Production checks used
`LYN_ENV=production` (port 9242). Session and auth flows used app.psgi under the PSGI runner (port 9241).

---

## 2. Findings

### DC-01 · Bug · High: unsupported Perl in browser code silently compiles to broken JS; one broken island kills the page

**Docs**
- `docs/browser-stdlib.md:7-17` lists the supported builtins and idioms. It says nothing about what happens to
  other Perl.
- `docs/components.md:59`: "Idiomatic Perl list pipelines compile directly to reactive virtual DOM blocks".
- `docs/cli.md:12`: `lynp check` "Compile and check every `.lynp` file (exit 1 on any error)".

**Expected:** a construct the browser compiler can't handle is a compile error, or at least `lynp check` flags it.

**Actual:** the compiler emits Perl text or wrong JS. `lynp check` prints `OK`. In the browser, the inline component
script throws a SyntaxError, so **every** island on the page stops working, not just the one that has the construct.

| Construct (in a handler or reactive markup) | Emitted JS (from `lynp compile --js`) |
|---|---|
| `foreach my $i (1,2,3,4,5) { next if $i == 2; last if $i == 5; $acc .= $i; }` | `let $acc = ""; if (__pe.pl.truthy($i === 2;` |
| `my @lines = split("\n", $bulk); for my $line (@lines) { ... }` | `{ my @lines = __pe.pl.split("\n", s.bulk) ...` and `return if $pos <= 0)) { for my $x (s.items) {` |
| `if ($s =~ /^[a-z]+(\d+)$/) {...} (my $r = $s) =~ s/\d/#/g;` | `__pe.pl.truthy($s =~ /^[(__pe.pl.num(a) - __pe.pl.num(z))]+(...` |
| `{join(',', map { $_ * 2 } 1 .. $n)}` | `__pe.pl.map(1  +  +  s.n, ...)`: valid JS that maps over a number, giving `""` |
| `my $h = { map { $_ => length($_) } @{$words} };` | `__pe.php.object([[__pe.pl.pk(map { $_), __pe.pl.length($_) } s.words]])` |

**Smallest repro:** `app/ui/pages/mini.lynp` (`MiniHashMap`, `MiniRange`, `MiniRegex`, `MiniLoop`) and
`app/ui/pages/mini_break.lynp`, which renders `<MiniHashMap />` and `<MiniAccum />` side by side.

```
$ lynp check .        # (with lib on @INC, see DC-21) -> no error for mini.lynp
$ node --check mini.js
SyntaxError: missing ) after argument list

# Chrome, /mini_break: click MiniAccum's "+" button, then MiniHashMap's button
hashmap ssr 0:a=1,bb=2 accum ssr acc=6 sum=6
after clicks: hashmap 0:a=1,bb=2 | accum acc=6 sum=6 [ 'EXCEPTION: SyntaxError: missing ) after argument list' ]

# Chrome, /mini_range: SSR "2,4,6"; after $n = 4 the list is empty
range ssr 2,4,6
range after n=4 ""
```

In `/mini_sprintf`, a `map` over a local arrayref that used a regex in its block also failed at runtime with
`ReferenceError: $specs is not defined`.

**Reproduced:** 3 times. The workbench, parity page and minis each hit it independently.

---

### DC-02 · Crash · High: a server function called inside `map` in a handler breaks the page script

**Docs**
- `docs/live-and-uploads.md:16`: "Call it in an event handler as plain synchronous Perl — no `fetch()`, no `async`,
  no `await`".
- `docs/browser-stdlib.md:12`: `map { ... } @{$arr}` is supported.

**Repro** (`repro/burst_map_rpc.lynp`):

```perl
sub triple($n = 0) { return $n * 3; }
...
<button id="go" onClick={sub { my $r = [ map { triple($_) } @{$nums} ]; $out = scalar(@{$r}); }}>go</button>
```

**Actual** (`lynp compile --js`): the `await` lands inside a non-async arrow, which is a SyntaxError for the whole
page.

```
let $r = __pe.pl.map(s.nums, ($_) => (await __lyn.callServer("triple", [$_])));
```

**Expected:** either each call is awaited in turn, or a compile error.

**Reproduced:** 1 time (compile output). The SyntaxError mechanism is the same as DC-01.

---

### DC-03 · Bug · High: `Page->title` with a local makes a static page an island and leaks `Page->query` into JS

**Docs**
- `docs/components.md:7`: "A component that does not declare reactive state or event handlers compiles strictly to
  fast server-side Perl HTML generation and ships **0 bytes of JavaScript**".
- `docs/getting-started.md:40`: "static MPA pages ship 0 bytes of JS".
- `docs/ui-kit.md:198` documents `Page->query`.

**Repro** (`app/ui/pages/search_titled.lynp`):

```perl
sub Counter2() { my $n = state(0); return <p id="c2"><button id="c2b" onClick={sub { $n++; }}>+1</button> <b id="c2v">{$n}</b></p>; }
sub SearchTitled() {
    my $q = Page->query('q') // '';
    Page->title("Search: $q");
    return <section id="srch"><h1>Results for {$q}</h1><Counter2 /></section>;
}
```

**Actual:** the page itself is registered as an island, and its text and title functions contain raw Perl.

```
__lyn.register("SearchTitled", { texts: { "1": (s, p) => (((Page->query("q") ?? ("")))) }, page: [ { kind: "title",
  fn: (s, p) => (("Search: " + __pe.pl.str(((Page->query("q") ?? ("")))))) } ] });
# Chrome:
counter after 2 clicks: 0
LOGS [ "EXCEPTION: SyntaxError: Unexpected token '>'" ]
```

`/hostile` (the same pattern) breaks the `HostileIsland` on it in the same way.

**Side effects even without `Page->query`:**

- `/static_titled` (`my $n = 3; Page->title("Static with title $n")`, no state, no handler) ships
  `lyn.js`, a components script and `data-pe-state`, in production with `"navigation": "mpa"`. The plain
  `/static` page ships nothing.
- `/render` (title from a counter that a helper incremented) becomes an island whose title function is
  `"Render (" + __pe.pl.str((0)) + " nodes)"`. The counter is compiled as its initial value (see DC-04).
- On `/render`, hydration rewrote server text without any interaction. SSR wrote `bigint` = `9007199254740993`;
  after load, Chrome shows `9.00719925474099e+15`.

**Reproduced:** 3 times (search_titled, hostile, static_titled in prod).

---

### DC-04 · Bug · High: locals computed by statements render right on the server, then reset in the browser

**Docs:** `docs/components.md:19`: "Any `my $derived = ...;` expression referencing reactive variables updates
automatically in the DOM".

**Repro** (`app/ui/pages/mini.lynp`, `MiniAccum`):

```perl
my $items = state([1, 2, 3]);
my $acc = 0;
$acc += $_ for @{$items};
my $sum = sum(@{$items});
<pre>acc={$acc} sum={$sum}</pre>   # button: $items = [ @{$items}, 4 ];
```

**Actual (Chrome)**

```
accum ssr acc=6 sum=6
accum after acc=0 sum=10
```

The workbench shows the same thing: `running=13` in SSR, then `running=0` after the first edit. Nothing in the
browser or in `lynp check` warns about it.

**Expected:** `acc=10`, or a compile error.

**Reproduced:** 3 times.

---

### DC-05 · Bug · High: SPA navigation hydrates the new page's island with the previous page's state

**Docs:** `docs/pages.md:27` and `:53`: SPA navigation "swaps only inner page markup while keeping layout island
state alive".

**Repro:** load `/` (scaffolded `Home` island, `state(1)`), then click the layout link to `/workbench`, then click
**add**. Harness: `harness/t_spa2.mjs`.

**Actual**

```
A direct load + add: count=4 total=46.98 tags=3 running=0 invalid=0
B ssr after nav:     count=3 total=45.48 tags=3 running=13 invalid=0
B after add:         count=1 total=1.50 tags=0 running=0 invalid=0 [null]
B state script: [ 'i1:{"state":{"count":1},"props":{}}', 'i2:{"state":{"n":0},"props":{}}' ]
```

After navigation, the Workbench island (`i1`) is driven by Home's state `{"count":1}`. Its `$items` is gone, and the
new item gets `id` null. The layout counter was kept, as documented.

**Reproduced:** 3 times.

---

### DC-06 · Bug · High: child components inside an island's reactive markup never re-render

**Docs**
- `docs/components.md:57-59`: lists "compile directly to reactive virtual DOM blocks".
- `docs/components.md:137-155`: `TaskCard` renders `<BillingPanel … />` inside a reactive component.

**Repro** (`app/ui/pages/childlist.lynp`):

```perl
sub Badge($label = 'x') { return <span class="badge">{uc($label)}</span>; }
sub ChildList() {
    my $items = state(['a', 'b']);
    return (<div id="cl">
        <button id="cladd" onClick={sub { $items = [ @{$items}, 'c' ]; }}>add</button>
        <p id="clout">{map { <Badge label={$_} /> } @{$items}}</p>
        <p id="cl2"><Badge label={scalar(@{$items}) . ' items'} /></p>
    </div>);
}
```

**Actual:** dev and production (`LYN_ENV=production`) give the same result.

```
ssr AB | 2 ITEMS
after add AB | 2 ITEMS
error: [Lyn] <ChildList> rendering block 1 failed: TypeError: __pe.comp is not a function
```

A recursive markdown renderer (`MdBlock`/`MdInline` in `/parselab`) has the same problem. It is correct in SSR, but
the browser never shows the RPC result.

**Reproduced:** 3 times (childlist dev, childlist prod, parselab).

---

### DC-07 · Parity · High: browser `sprintf` supports only `%s`, `%d` and `%.Nf`, and rounds differently

**Docs**
- `docs/browser-stdlib.md:11`: `sprintf` supported.
- `docs/browser-stdlib.md:21`: "Compiled browser code follows Perl, not JavaScript, wherever Perl's answer is
  defined".

**Repro** (`app/ui/pages/mini_sprintf.lynp`): state arguments, then compare SSR text with browser text after a state
change. Harness: `harness/t_sp.mjs`.

```
SAME ps "ab" / pd "42" / p.2f "3.14"
DIFF p5.1f    "  3.1"   "%5.1f"
DIFF p05.1f   "003.1"   "%05.1f"
DIFF p-6s|    "ab    |" "%-6s|"
DIFF p03d     "042"     "%03d"
DIFF p+d      "+42"     "%+d"
DIFF px / pX / po / pb / pe / pg / p.3e / pc   (each left as the literal format)
DIFF p5spp    "   ab%"  "%5s%%"
DIFF p.0f     "2"       "3"        # sprintf('%.0f', 2.5)
DIFF p.2f     "0.12"    "0.13"     # sprintf('%.2f', 0.125)
DIFF three    "ab| 3.14|042"  "ab|%5.2f|%03d"
```

The three-way parity page shows the same thing for every input. A format with all-literal arguments was rendered
correctly, apparently because it was folded on the server.

**Reproduced:** 2 times.

---

### DC-08 · Parity · Medium: `split` differs from Perl

**Docs:** `docs/browser-stdlib.md:11` (`split` supported) and `:21`.

**Repro:** `MiniParity` in `app/ui/pages/mini.lynp`.

```
DIFF split_trailing   ssr="3"  client="5"        # scalar(@{[ split(',', 'a,,b,,') ]})
DIFF split_empty      ssr="0"  client="1"        # split(',', '')
DIFF split_regex_str  ssr="x/y/z"  client="x|y|z" # split('\|', 'x|y|z'): Perl treats the string as a regex
SAME split_regex  (split(/\|/, ...))   SAME split_limit
```

**Consequences seen:**
- Parity case `''`: `max()`/`min()` of the split list gives `none` (undef) on the server and `0` in the browser.
- The workbench bulk import (`split('\|', $f->[3])`) gives tags `[x|y|]` in the browser. Perl would give
  `['x','y']`.

**Reproduced:** 3 times.

---

### DC-09 · Parity · Medium: `$str++` gives `NaN` in the browser

**Docs:** `docs/components.md:30` (`$count++`), `docs/browser-stdlib.md:21`.

**Repro:** `MiniStrInc`: `my $w = state('az'); ... onClick={sub { $w++; $z++; $n9++; }}`.

```
strinc ssr az,Zz,a9
strinc after NaN,NaN,NaN       # Perl: ba,AAa,b0
```

**Reproduced:** 2 times.

---

### DC-10 · Parity · Low: titlecase and surrogate pairs

**Docs:** `docs/browser-stdlib.md:64-65` documents UTF-16 lengths for `length`/`substr`/`index` only.

**Actual**

```
DIFF ucfirst  ssr="ǅungla"  client="Ǆungla"        # ucfirst(lc('ǅungla')): Perl uses titlecase
parity case 3 ('👩‍👩‍👧‍👦,😀,x'):
  join('', reverse(split('', $s)))  ssr "x,😀,👦‍👧‍👩‍👩"  client "x,\ude00\ud83d,\udc66\ud83d‍..."   (lone surrogates)
  substr($s, 1, 3)                  ssr "‍👩‍"           client "\udc69‍\ud83d"
```

`split('')` and `reverse` cut surrogate pairs into invalid strings. The docs mention only lengths.

**Reproduced:** 2 times.

---

### DC-11 · Bug · High: query, path, form and multipart text are not decoded as UTF-8

**Docs**
- `docs/ui-kit.md:198`: "`Page->query('page')` reads `?page=...` from the URL".
- `docs/endpoints.md:11`: `$req->query`.
- `docs/uploads-and-storage.md:48`: `$file->filename` is "a sanitized basename ... to show to users".

Encoding isn't documented, but JSON bodies and RPC arguments are decoded to characters, so the two input paths
disagree.

**Actual**

```
GET /table?q=s%C3%A3o            -> q=[sÃ£o] ... total=0          (data has 1,000 'São Paulo' rows; ASCII q=lagos finds 1,000)
GET /api/qs?name=J%C3%BCrgen+M%C3%BCller -> {"name":"JÃ¼rgen MÃ¼ller","name_len":15}
GET /api/items/%C3%A9t%C3%A9     -> {"id":"Ã©tÃ©","len":5}
POST /api/form-len  s=héllo (form)  -> {"len":6,"valid_max5":0}
POST /api/form-len  {"s":"héllo"}   -> {"len":5,"valid_max5":1}
multipart note=héllo, filename "héllo wörld 😀.txt"
  -> "note":"hÃ©llo", "filename":"hÃ©llo wÃ¶rld ð.txt"      (emoji bytes partly stripped: data loss)
wizard: name "Zoë <b>x</b>" posted by a <form>, read back through an RPC -> "ZoÃ« <b>x</b>"
AppTester: get('/api/qs?name=J%C3%BCrgen')->assert_json_path('name_len', 6)  ->  "expected '6', got '7'"
```

Plain HTML output of the same bytes happens to look right (the wizard's step 2 heading shows "Zoë"). The data is
still wrong for length checks, search, JSON and storage.

**Reproduced:** 5 or more times, on every input path.

---

### DC-12 · Bug · Medium: `<textarea>{$v}</textarea>` in an island shows hydration markers and doesn't update

**Docs:** not documented either way. The docs show only `<input value={...}>`. This is a plain JSX child expression.

**Repro** (`TextareaIsland` in `app/ui/pages/hostile2.lynp`):

```perl
my $v = state("line1\n<b>x</b> & y");
<textarea id="ta2">{$v}</textarea>  <button onClick={sub { $v = $v . '!'; }}>x</button>
```

**Actual (Chrome)**

```
textarea ssr   "<!--pe:t:1-->line1\n<b>x</b> & y<!--/pe:t:1-->"
textarea after "<!--pe:t:1-->line1\n<b>x</b> & y<!--/pe:t:1-->"
```

The user sees and submits the comment markers. When a page becomes an island (DC-03), `<script type="application/json">{$q}</script>`
and `<style>{...}</style>` get the same markers, plus HTML entities (`&quot;`, `&#39;`), inside raw-text elements.

**Reproduced:** 2 times.

---

### DC-13 · Bug · Medium: `$x = $x + rpc()` in a handler loses updates under rapid clicks

**Docs:** `docs/live-and-uploads.md:16`: "Call it in an event handler as plain synchronous Perl".

**Repro** (`app/ui/pages/burst.lynp`). 200 programmatic clicks on each button:

```perl
<button id="inc"  onClick={sub { $total = $total + triple(1); $calls++; }}>inc</button>
<button id="inc2" onClick={sub { my $t = triple(1); $total2 = $total2 + $t; }}>inc2</button>
```

**Actual**

```
s.total = (__pe.pl.num(s.total) + __pe.pl.num(await __lyn.callServer("triple", [1])));
done true 3371 ms 3|200|600          # total=3 (expected 600), calls=200, total2=600
rpc requests 402 statuses [200]
```

State is read before the `await`, so each click overwrites the others. The `my $t = rpc(); $x = $x + $t` form works.

**Reproduced:** 1 time. It is deterministic from the emitted code.

---

### DC-14 · Bug · Medium: a server function from another `.lynp` file is called as a missing JS function

**Docs:** `docs/live-and-uploads.md:5`: "Any lowercase `sub` defined in a `.lynp` file that is called inside an event
handler automatically becomes a server RPC".

**Repro:** `wiz_review` was defined in `ui/api/auth.lynp` and called from a handler in
`ui/pages/wizard/review.lynp`.

```
compiled: try { s.review = wiz_review(); } catch (__err) { ... }      # no __lyn.callServer
Chrome: [bob] review undefined err= wiz_review is not defined
```

`lynp check` passes. Moving the sub into the same file fixes it:
`__lyn.callServer("wiz_review", [])`.

**Reproduced:** 1 time.

---

### DC-15 · Bug · Medium: auto-JSON writes `Inf`, which is not valid JSON

**Docs:** `docs/endpoints.md:26`: "Returning a hashref or arrayref automatically serializes as `application/json`".

**Actual**

```
GET /api/expr?e=2%5E1024           -> {"str":"Inf","value":Inf} [200]
POST /api/echo {"huge":1e400,...}  -> {"echo":{"huge":Inf,"s":"x"},"len":1} [200]
```

`Inf` is not JSON. A JS client's `response.json()` throws on it.

**Reproduced:** 2 times.

---

### DC-16 · Doc gap · Medium: a bad JSON body silently becomes `undef` in `route()` handlers

**Docs**
- `docs/security.md:31`: "Request JSON is limited to 64 levels of nesting".
- `docs/endpoints.md:21`: `validate($req->json, ...)`.

Neither says what happens to an invalid body.

**Actual:** the handler runs with `$req->json == undef` and answers 200.

```
{            -> {"len":-1,"echo":null} [200]
[1,2,]       -> {"echo":null,...} [200]
nesting 65   -> stats show depth 1 (undef) [200]; 64 is accepted
{"lone":"\ud800","s":"x"}  -> {"echo":null} [200]   (the whole body is dropped)
123456789012345678901234567890 -> "long":"123456789012345678901234567890"  (number turned into a string)
```

`POST /_lyn/rpc` answers 400 `Invalid JSON body` in the same cases. The docs should say which behaviour endpoints
get, and how a handler can tell "no body" from "invalid body".

**Reproduced:** 2 times.

---

### DC-17 · Doc gap · Medium: repeated query keys and the request API

**Docs:** `docs/endpoints.md:11` shows only `$req->query('name')`.

**Actual**

```
GET /api/qs?tag=a&tag=b&tag=c -> {"query_tag_scalar":"c","query_tag_list":["c"]}   (list context also gives only the last)
GET /api/qs?tag[]=x&tag[]=y   -> tag: null
GET /api/items/a%2Fb          -> 404 "No route matches /api/items/a/b"  (encoded slash decoded before routing)
```

The docs give no way to read multi-valued keys. `$req->param` (form fields) and `$req->method` work, but neither is
documented, so a classic `<form>` POST handler can't be written from the docs.

**Reproduced:** 2 times.

---

### DC-18 · Doc gap · Medium: no way to add middleware when using `lynp serve`

**Docs**
- `docs/endpoints.md:77-90` and `docs/auth-and-middleware.md:46-49`: `$app->use(Lyn::Auth->session_middleware(...))`
  on `Lyn::Http::App->from_dir('.')`.
- `docs/getting-started.md:32`: `lynp serve` is how you run the app.

**Repro:** add the `$app->use(...)` lines (session middleware and an `X-Chal-Mw` header) to the scaffolded
`app.psgi`, then restart.

```
lynp serve (9240):                   curl -D - / | grep X-Chal   -> (nothing: app.psgi is not used)
app.psgi under a PSGI runner (9241): X-Chal-Mw: psgi; the session cookie signs the user in (/api/whoami returns the user)
```

Nothing tells you where middleware goes for `lynp serve`, the documented dev server: not `bootstrap.pl`, not
`lyn.json`, not `app.psgi`. So sessions, sign-in and CSRF (DC-20) can't be tried with the dev server.

**Reproduced:** 2 times.

---

### DC-19 · Doc wrong · Low: the middleware example doesn't compile in the scaffolded `app.psgi`

**Docs:** `docs/endpoints.md:86`: `$app->use(sub ($req, $next) { ... });`. The scaffolded `app.psgi` has
`use v5.34;`, which doesn't turn on signatures.

**Actual**

```
Global symbol "$req" requires explicit package name (did you forget to declare "my $req"?) at app.psgi line 11.
app.psgi had compilation errors.
```

Adding `use feature 'signatures'` fixes it.

**Reproduced:** 1 time.

---

### DC-20 · Doc gap · Medium: with `csrf_middleware`, a server-rendered form can't get its `_token`

**Docs:** `docs/auth-and-middleware.md:157`: "It issues an `XSRF-TOKEN` cookie, the Lyn runtime echoes it as
`X-XSRF-TOKEN`, and forms send it as a `_token` field". `docs/security.md:78`.

**Actual:** the runtime doesn't add `_token` to a plain `<form method="post">`, and the docs give no helper to render
it.

```
hidden _token in form? false
after submit: /auth/login {"error":"CSRF token mismatch"}   (419)
curl with --data-urlencode "_token=$XSRF" -> 302 (works)
```

**Reproduced:** 1 time in Chrome, 1 time with curl.

---

### DC-21 · Doc gap · Medium: the app's `lib/` isn't on `@INC`, and `lynp check` doesn't run `bootstrap.pl`

**Docs**
- `llms.txt:54` and `docs/studio-lsp-testing.md:7`: edits to `lib/*.pm` hot-swap.
- `docs/studio-lsp-testing.md:70`: the LSP adds the app's `lib/`.
- Nothing says how pages load modules from `lib/`.

**Actual**

```
ui/api/parse.lynp: use LynChal::Parse ...;
lynp serve -> 500: Can't locate LynChal/Parse.pm in @INC (... @INC contains: .../lyn-perl-wt/lib ... /System/Library/Perl ...)
```

Adding `use lib dirname(__FILE__) . '/lib'` to `bootstrap.pl` makes `lynp serve` work. `lynp check .` still fails,
and prints each error twice.

**Reproduced:** 3 times.

---

### DC-22 · Bug · Medium: edits to `lyn.json` and `lib/*.pm` are not hot-reloaded

**Docs**
- `docs/studio-lsp-testing.md:7`: "When a `.lynp` file, `lyn.json`, `bootstrap.pl`, or `lib/*.pm` changes ...".
- `llms.txt:54`.

**Actual:** dev server left running while the files were edited.

```
lyn.json title "My Lyn Perl App" -> "Lyn Perl Challenge", add "login_path": "/login":
  /static still <title>My Lyn Perl App</title>; /account still 401 (no redirect)
  same build started fresh (9242): /account -> 302 /login?next=/account
lib/ChalTop.pm  sub msg { "v1" } -> "v2"; GET /_lyn/hmr; GET /libtest  -> still "v1"
```

Also undocumented: the `lyn.json` `title` replaces the layout's own `<title>` element.

**Reproduced:** 2 times.

---

### DC-23 · Doc wrong · Medium: the documented `AppTester` test file fails under `prove`

**Docs:** `docs/studio-lsp-testing.md:86-108` and `docs/cli-lsp-testing.md:39-61` chain `assert_*` calls, then call
`done_testing;`.

**Actual:** the assertions pass, but they emit no TAP. So `done_testing` sees 0 tests.

```
$t->get("/static")->assert_ok; ... ok1 ok2
1..0
exit=255         # prove: "skipped: (no reason given)" / Result: FAIL
```

A failing assertion `die`s ("JSON path 'name_len': expected '6', got '7' at .../AppTester.pm line 147."), which
gives "No subtests run". The app's `t/app.t` adds a `pass()` to work around it.

**Reproduced:** 2 times.

---

### DC-24 · Perf · Medium: production assets use `?v=dev` with a 1-year `immutable` cache

**Docs:** not documented. Expected behaviour is cache-busting per release.

**Actual** (`LYN_ENV=production lynp serve`):

```
<script src="/_lyn/assets/lyn.js?v=dev" data-lyn-runtime>
GET /_lyn/assets/lyn.js?v=dev -> Cache-Control: public, max-age=31536000, immutable
```

After a framework upgrade, returning browsers keep the old runtime, while the server sends compiled components for
the new one.

**Reproduced:** 2 times.

---

### DC-25 · Perf · Medium: parsing a JSON request body costs about 1 s of CPU per MB, up to the 10 MiB body limit

**Docs:** `docs/security.md:31`: `max_body_size` 10 MiB. `max_json_body` (1 MiB) is listed for RPC only.

**Actual** (endpoint that only returns `length`):

```
endpoint echo n=1048576 ch=x  (1.0 MB) : 2.09s
endpoint echo n=1048576 ch=é  (2.1 MB) : 3.54s
8MB JSON endpoint ({"s":"x"*8e6})      : 5.75s
400k small arrays (4.4 MB)             : 6.21s
```

Other requests were still served meanwhile, but each such request burns several CPU-seconds, and `route()`
endpoints have no smaller JSON limit.

**Reproduced:** 2 times.

---

### DC-26 · Perf · Low: one password check takes about 1.5 s

**Docs:** `docs/auth-and-middleware.md:7-13` (PBKDF2, 600k iterations). The docs don't mention the cost in pure Perl.

**Actual**

```
login good: 302 ... 1.566 total
first login (hashes 2 seed users + 1 verify): 5.101 total
```

Each sign-in attempt costs about 1.5 s of CPU on Perl 5.34. Worth stating, together with the advice to rate-limit
sign-in endpoints.

**Reproduced:** 3 times.

---

### DC-27 · Doc gap · Low: which `sub` in a page file is the page?

**Docs:** `llms.txt:30`: "PascalCase `sub` in `ui/pages/` = page component". `docs/pages.md` doesn't say which one,
if there are several.

**Actual:** `hostile2.lynp` with `sub Hostile2` first and `sub TextareaIsland` second rendered only
`TextareaIsland`. The last PascalCase sub is the page.

**Reproduced:** 1 time, confirmed by reordering.

---

### DC-28 · Bug · Low: `$#array` inside a JSX expression breaks JSX parsing

**Repro:** `{map { <ParityCase src={$cases[$_]} idx={$_} /> } 0 .. $#cases}`

**Actual:** `parity.lynp:5:9: Unclosed JSX tag <div> opened at line 5`, as a 500 in dev and in `lynp check`.
`0 .. (scalar(@cases) - 1)` works. The `#` seems to be read as a comment.

**Reproduced:** 2 times.

---

### DC-29 · Doc wrong · Low: the `.env` / `bootstrap.pl` example in getting-started

**Docs:** `docs/getting-started.md:49`: `Lyn::Env->load(__DIR__ . '/.env');`. Lines 60-64: the example `.env` sets
`APP_ENV=development` and `LYN_ENV=production`, and sets `LYN_APP_SECRET` twice.

**Actual:** `__DIR__` is not Perl.

```
Bareword "__DIR__" not allowed while "strict subs" in use at bootstrap_doc.pl line 5.
```

Without `strict`, it reads the file `__DIR__/.env`.

**Reproduced:** 1 time.

---

### DC-30 · Bug · Low: `Lyn::ValidationError` in a page returns a JSON body to a browser GET

**Docs:** `docs/endpoints.md:73`: "Show users a message from your own code: die with
`Lyn::ValidationError->new('Pick a later date.')` (422)".

**Actual** (production): `GET /boom?mode=validation` -> `{"errors":{},"error":"Pick a later date."} [422]`. The
browser shows raw JSON instead of the error page.

**Reproduced:** 1 time.

---

## 3. What held up

**Output escaping.** Escaping was correct everywhere it is promised. Text, attributes, `<title>`, RPC results
rendered in the browser and typed input all came through as plain text, and no payload ran
(`"><script>…`, `<img onerror>`, `${7*7}`, U+202E, NUL).

**URL schemes.** These were all blocked (`about:blank#blocked`) in SSR and in the browser, on `href`, `src`, `action`
and `iframe src`, including the markdown link renderer:
- `javascript:`, ` JaVaScRiPt:` and `java\tscript:`
- `vbscript:`
- `data:text/html` and `data:image/svg+xml`

`navigate('javascript:…')` is refused. The style hashref escapes `;`.

**RPC hardening.** Every guard answered as documented:

| Request | Answer |
|---|---|
| No `X-Lyn-Rpc` header | 403 |
| Cross-site `Origin` or `Sec-Fetch-Site` | 403 |
| Bad JSON | 400 |
| Arguments not an array | 400 |
| Too many arguments | 400 |
| Missing arguments | 400 |
| Unknown or `_private` sub, `route()` sub, page component, `CORE::` name | 404 |
| `auth()` server function, anonymous | 401 |
| Nesting over 64 levels | 400 |
| 1 MiB body | 413 |
| `__proto__` keys | passed through as plain keys |

**Auth guards.**
- `auth()` and `auth('admin')` on pages, endpoints and server functions gave 401, 403, or a redirect to
  `login_path` with an encoded `next`.
- `AppTester->acting_as` works.
- The single-use signed token stopped double submits. Six rapid clicks gave 1 success, 4 × 422 "Already submitted"
  and 1 × 429.
- `rate_limit` returns 429. It is per IP, as documented, so two sessions from 127.0.0.1 share one limit.

**Uploads.**
- Content sniffing rejects HTML named `.png` (422).
- `../../etc/passwd` becomes `passwd`.
- Stored files get random names and mode 0600.
- 11 MB gets 413.
- `call()` upload goes `loading|0` → `success|100`, and errors arrive in `$err`.

**Live.**
- A second isolated session saw a new item after about 2.5 s.
- Signed grants work, and a channel without a grant gets 403.
- 40 channels gets 400 (max 32).
- SSE `event: batch` works.
- 304 polling works.
- Open SSE streams don't block other requests.

**Server rendering.**
- 9-level component nesting with branching works.
- The recursive tree (depth 50, 1,951 `<li>`) rendered in 28 ms.
- if/elsif chains, nested ternaries and `&&`/`||` returning operands (`0`, `not-abc`) behaved like Perl.
- Three nested loops with `next`/`last` (in component bodies), empty lists and `undef` rendered correctly.

**10k rows.**
- The server table took 45 ms per 50-row page, and 0.2 s / 1.1 MB for all 10,000 rows.
- The UI kit `DataTable` with 10,000 rows hydrated in about 0.8 s. Search took about 100 ms and sort about 120 ms.
- Keyed reorder kept DOM node identity.

**Workbench.** Nested state updates through copies worked: rename, qty, add or remove tags, add, remove, reorder,
derived totals, `sort_by` names, client validation messages, and server `validate`/`ValidationError` messages in `$@`.

**Parity that matched.**
- Numbers: arithmetic and `%` sign, `int`, `**`, `Inf`/`NaN`, numification (`'3 apples'`, `'0x1A'`, `'1_000'`,
  `' 12abc'`), number formatting (`0.3`, `1e+15`, `0.142857142857143`, `1e-07`).
- Comparisons: `<=>`, `cmp`, `lt`.
- Strings: `x` repetition, negative `substr`, `index`/`rindex`, `uc('straße')`.
- Lists: `sort`, `sort {$b <=> $a}`, `sort keys`, `scalar reverse`, `//`, `||` truthiness.

**Parsing.**
- CSV with quoted commas, `""` escapes, embedded newlines and CRLF parsed correctly through endpoints and server
  functions.
- The expression parser handled precedence, right-associative `^` and unary minus. 400 nested parentheses worked.
  Errors came back as 400/422 with my messages.
- Unicode in JSON bodies (RTL, combining marks, ZWJ, surrogate pairs) round-tripped correctly.

**Production mode.**
- `Internal server error` hides the details, which go to STDERR.
- `/_lyn/hmr` and `/_lyn/studio` give 404.
- A static MPA page ships 0 scripts.

**Other limits and timings.**
- URLs over about 8 KB get 414.
- Throughput:

  | Load | Time |
  |---|---|
  | 200 sequential RPCs | 2.5 s |
  | 200 RPCs, 25 in parallel | 0.9 s |
  | 400 RPCs from rapid browser clicks | 3.4 s |
  | 20,000-row CSV, 1.1 MB, my pure-Perl parser | 1.95 s |

---

## 4. Not tested

- **Queue, Schedule, Mail, S3, Redis, Admin console, RBAC tables, microservices `--split`, Mojolicious/Dancer2,
  LSP:** out of scope for a client/server stress run, and time-boxed.
- **Starman or Gazelle:** not installed. I used my own core-Perl PSGI runner (`harness/psgi_run.pl`) for
  `app.psgi`. Its request parsing is my code, so I made no findings about header handling under PSGI.
- **Studio impersonation:** not tried, because sessions were tested through PSGI.
- **HMR state preservation across `.lynp` edits:** only `lyn.json` and `lib` reloading were checked (DC-22).
- **`max_rpc_batch`:** the batch wire format isn't documented, and my guesses (`[...]`, `{"calls": ...}`) were
  rejected as invalid JSON.
- **Upload progress between 0 and 100:** not observed, because loopback uploads finish too fast.
- **Several workers:** one dev process only, so no claims about cross-process rate limits or sessions.

## 5. Environment

| | |
|---|---|
| OS | macOS 26.7.1 (Darwin 25.6.0), Apple Silicon |
| Perl | `/usr/bin/perl` v5.34.1 (the only perl on PATH) |
| Framework | `lynp version` → `lyn-perl v0.7.0 (Perl v5.34.1)`, run from the worktree with `perl -I<wt>/lib <wt>/bin/lynp` |
| Commit | `a71d81237ecd23d52162b7847457c71a57931599` (branch `doc-challenge`) |
| Browser | Google Chrome 159.0.8154.60, headless, driven over CDP from Node v24.11.0 |
| Ports | 9240 (`lynp serve`), 9241 (app.psgi under the PSGI runner), 9242 (`LYN_ENV=production lynp serve`), 9249 (Chrome DevTools) |

The repro material is in `feedback/doc-challenge-2026-12-17/`:
- `app/`: the app
- `harness/`: CDP driver, PSGI runner, one script per scenario
- `repro/`: the versions of files before I worked around DC-01 and DC-02

## 6. Reading log

Framework files opened, in order. Everything else I learned came from running the CLI and reading HTTP responses.

1. `README.md`
2. `llms.txt`
3. `SECURITY.md`
4. `docs/getting-started.md`
5. `docs/components.md`
6. `docs/pages.md`
7. `docs/context.md`
8. `docs/browser-stdlib.md`
9. `docs/endpoints.md`
10. `docs/snippets.md`
11. `docs/cli.md`
12. `docs/live.md`
13. `docs/live-and-uploads.md`
14. `docs/security.md`
15. `docs/auth-and-middleware.md`
16. `docs/uploads-and-storage.md`
17. `docs/studio-lsp-testing.md`
18. `docs/cli-lsp-testing.md`
19. `docs/psgi-and-frameworks.md`
20. `docs/cache.md`
21. `docs/database.md`
22. `docs/ui-kit.md`
23. Headings only of `docs/crud-generator.md`, `docs/admin.md`, `docs/queue-and-schedule.md`,
    `docs/microservices.md` and `docs/mail.md`, read with `grep '^#'`
24. `docs/crud-generator.md`, lines 46-130 and 588-665

I also listed the worktree's top-level names (`ls -a`) and the `docs/` folder.

**Read through the CLI, as a user would** (in my app directory only):
- `lynp --help` and `lynp version`
- files written by `lynp new`, `lynp ui:add Pagination` and `lynp ui:add DataTable`
- `lynp compile <my file> --js` output
- error messages and stack traces from the server, the browser console and `AppTester`

**Not opened:** `lib/`, `runtime/`, `bin/` bodies, `t/`, `examples/`, `feedback/` (other than writing this report),
the app's `.lyn-cache/`, and the served `/_lyn/assets/*.js` source.

The inline `<script data-lyn-components>` the server sent to my pages is part of the HTML response, and I read it as
such.
