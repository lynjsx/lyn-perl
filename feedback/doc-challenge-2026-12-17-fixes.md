# Docs-only challenge, 2026-12-17: fixes

The fixes for [doc-challenge-2026-12-17.md](doc-challenge-2026-12-17.md). Each finding was reproduced first (with the
repro app in `doc-challenge-2026-12-17/app/` or a smaller test) and has a regression test in
`t/25_doc_challenge.t`, which fails on the code before the fix. Paths are from the repository root; `t/25` is
`t/25_doc_challenge.t`.

## Findings

| ID | Status | What was done | Files | Test (`t/25` subtest) |
| --- | --- | --- | --- | --- |
| DC-01 | Fixed | Browser code the compiler can't translate is a compile error with file:line (in `check`, `compile`, `serve`); loops, statement modifiers, `next`/`last`, list assignment, swaps, `my @`/`my %`, `s///`, `eval`, quote-like operators and regex escapes now translate. Each component's JS is in its own script, and hydration catches one island's error, so one broken island leaves the others working | `lib/Lyn/Compiler/PerlToJs.pm`, `Analyzer.pm`, `JsEmitter.pm`, `lib/Lyn/Runtime/BrowserRuntime.pm`, `lib/Lyn/Project.pm`, `runtime/lyn.js`, `docs/browser-stdlib.md` | DC-01; decision 2 |
| DC-02 | Fixed | A server function inside `map`/`grep` in a handler is a compile error that says what to do (await it in a `for` loop) | `lib/Lyn/Compiler/PerlToJs.pm` | DC-02 |
| DC-03 | Fixed | A local used only by `Page->title` (or other server-only reads) no longer makes a page an island; `Page->query` stays on the server | `lib/Lyn/Compiler/Analyzer.pm`, `PerlEmitter.pm` | DC-03 |
| DC-04 | Fixed | A local changed after its `my` from state is a compile error naming the line and the fix; a plain local the browser reads is sent with the props, so the browser shows what the server rendered | `lib/Lyn/Compiler/Analyzer.pm`, `PerlEmitter.pm`, `PerlToJs.pm`, `docs/components.md` | DC-04 |
| DC-05 | Fixed | SPA navigation swaps the island state scripts of the new page before its components run | `runtime/nav.js` | DC-05 |
| DC-06 | Fixed | A same-file stateless component in reactive markup is rendered again by the browser (its render function is emitted); one of another file, or with its own state, is a compile error | `lib/Lyn/Compiler/PerlEmitter.pm`, `JsEmitter.pm`, `PerlToJs.pm`, `docs/components.md` | DC-06 |
| DC-07 | Fixed | Browser `sprintf` implements Perl's: flags, width, precision, `*`, `%N$`, `c s d i u o x X b B e E f F g G %%`, Perl's rounding (exact decimal, half-even ties as glibc) | `runtime/perl.js` | DC-07 |
| DC-08 | Fixed | `split` follows Perl: regex or string pattern, `' '` awk mode, captures, limit, trailing empty fields removed | `runtime/perl.js` | DC-08 |
| DC-09 | Fixed | `++` on strings is Perl's magic increment (`aa9`→`ab0`, `Zz`→`AAa`); ranges of strings (`'a'..'e'`) | `runtime/perl.js`, `PerlToJs.pm` | DC-09 |
| DC-10 | Fixed | `length`, `substr`, `index`, `rindex`, `split('')`, `reverse` count code points as Perl does; `ucfirst` uses Unicode titlecase (`ǅ`) | `runtime/perl.js`, `docs/browser-stdlib.md` | DC-10 |
| DC-11 | Fixed | Query, route parameters, form fields, multipart fields and file names are decoded from UTF-8 (bad bytes become U+FFFD); see upgrade notes | `lib/Lyn/Http/Request.pm`, `lib/Lyn/Project.pm`, `docs/endpoints.md` | DC-11 |
| DC-12 | Fixed | `<textarea>`, `<title>`, `<script>`, `<style>` children get no hydration markers; a reactive `<textarea>` binds its `value` | `lib/Lyn/Compiler/PerlEmitter.pm`, `lib/Lyn/Runtime/Helpers.pm`, `docs/components.md` | DC-12 |
| DC-13 | Fixed | A server call inside an expression is awaited before the state it's combined with is read (`$x = $x + rpc()` adds to the current `$x`) | `lib/Lyn/Compiler/PerlToJs.pm` | DC-13 |
| DC-14 | Fixed | A handler's call of a function that is not in its file is made as a call of another file's server function (`__lyn.callServer`, as the docs promise); `lynp check`/`serve` make sure one of the app's files has it, else it is a compile error at the caller (not a `ReferenceError`). A server function in markup the browser renders again, or in a browser helper, is a compile error (it used to ship an `await` that doesn't parse) | `lib/Lyn/Compiler/PerlToJs.pm`, `JsEmitter.pm`, `FileCompiler.pm`, `lib/Lyn/Project.pm`, `docs/browser-stdlib.md`, `docs/live-and-uploads.md` | DC-14 |
| DC-15 | Fixed | All JSON the server writes goes through `Lyn::Json`: NaN/±Inf are `null`, floats are written in their shortest round-trip form (`0.30000000000000004`), integers keep all their digits | `lib/Lyn/Json.pm` (new), `Response.pm`, `App.pm`, `ComponentContext.pm`, `docs/endpoints.md`, `docs/browser-stdlib.md` | DC-15 |
| DC-16 | Fixed | `$req->json` answers a bad body with 400 `{"error":"Invalid JSON body"}` (deeper than 64 levels: says so), too large with 413; no body is still `undef`; documented | `lib/Lyn/Http/Request.pm`, `lib/Lyn/Http/App.pm`, `lib/Lyn/Json.pm`, `docs/endpoints.md`, `docs/security.md` | DC-16, DC-25 |
| DC-17 | Fixed | `$req->query_all` and `$req->param_all` for repeated keys; the request API is documented in one table, with the `%2F` caveat | `lib/Lyn/Http/Request.pm`, `docs/endpoints.md` | DC-11 (`query_all`, `param_all`) |
| DC-18 | Fixed | `lynp serve` runs the app's `app.psgi` when there is one, so middleware runs in dev as in production | `lib/Lyn/Cli.pm`, `docs/endpoints.md`, `docs/getting-started.md` | DC-18, DC-19 |
| DC-19 | Fixed | The scaffolded `app.psgi` turns on signatures and finds its directory with `dirname(abs_path(__FILE__))`; the docs' middleware example compiles there and uses `set_header` | `lib/Lyn/Cli.pm`, `docs/endpoints.md` | DC-18, DC-19 |
| DC-20 | Fixed | `csrf_token()` and `csrf_field()` helpers give server-rendered forms their `_token` | `lib/Lyn/Runtime/Helpers.pm`, `lib/Lyn/Auth.pm`, `docs/auth-and-middleware.md` | DC-20 |
| DC-21 | Fixed | The app's `lib/` is on `@INC` for `serve`, `check` and `from_dir`; `lynp check` runs `bootstrap.pl` and reports its error | `lib/Lyn/Project.pm`, `docs/getting-started.md` | DC-21, DC-22 |
| DC-22 | Fixed | In dev, edits to `lyn.json`, `lib/**/*.pm` and `bootstrap.pl` reload the config and modules and recompile the pages | `lib/Lyn/Project.pm`, `lib/Lyn/Config.pm`, `docs/getting-started.md` | DC-21, DC-22 |
| DC-23 | Fixed | `Lyn::Testing::AppTester` assertions are TAP tests (`ok`/`diag`), so the documented test file passes under `prove` | `lib/Lyn/Testing/AppTester.pm`, `docs/studio-lsp-testing.md`, `docs/cli-lsp-testing.md` | DC-23 |
| DC-24 | Fixed | The asset version is the runtime's own (`runtime/dist/manifest.json` version, else a hash of it), never `dev`, so a new runtime gets new URLs | `lib/Lyn/Runtime/BrowserRuntime.pm` | DC-24 |
| DC-25 | Fixed | `max_json_body` (1 MiB) applies to every JSON body, endpoints too, and is checked before parsing; the parse cost is documented | `lib/Lyn/Http/Request.pm`, `lib/Lyn/Http/App.pm`, `docs/security.md` | DC-16, DC-25 |
| DC-26 | Doc fixed | Not a bug: PBKDF2 at 600k iterations is meant to be slow. The docs state the cost in pure Perl (about 1.5 s) and show `rate_limit` on the sign-in route | `docs/auth-and-middleware.md` | none (docs) |
| DC-27 | Doc fixed | Not a bug: the last PascalCase sub is the page. `docs/pages.md` and `llms.txt` say so | `docs/pages.md`, `llms.txt` | none (docs) |
| DC-28 | Fixed | `#` after a sigil (`$#cases`) is not a comment in JSX expressions | `lib/Lyn/Compiler/JsxParser.pm` | DC-28 |
| DC-29 | Doc fixed | The example uses `dirname(abs_path(__FILE__))`; the `.env` example is consistent (one `LYN_APP_SECRET`, no conflicting env) | `docs/getting-started.md` | none (docs) |
| DC-30 | Fixed | A `Lyn::ValidationError` in a page a browser opens is the HTML error page (422); endpoints, RPC and JSON clients still get JSON | `lib/Lyn/Http/App.pm`, `docs/endpoints.md` | DC-30 |

Counts: 27 Fixed, 3 Doc fixed, 0 Not a bug (DC-26 and DC-27 were not bugs, but the docs needed the change), 0 Left
open.

The cross-port decisions, beyond the findings:

- **Numbers (decision 3).** The browser's `strval` rounds half-way values to even, as Perl's `%.15g`
  (`100000000000000.5` → `1e+14`, as the server). Hydration keeps the text the server wrote in a text binding until its
  value changes in the browser (an integer beyond 2^53 keeps its digits). Test: "decision 3 and 4".
- **Strings (decision 4).** The browser counts code points like Perl; it sends a lone surrogate as U+FFFD; the server
  rejects JSON with invalid UTF-8 with the documented 400. Tests: "decision 3 and 4", DC-10, DC-16.
- **Deep recursion (decision 7).** JSON bodies are limited to 64 levels (400 above). Perl keeps its call stack on the
  heap, so recursion has no fixed depth: a component 3000 levels deep renders (documented in `docs/security.md`).
  Test: "decision 7".

## Upgrade notes

- **UTF-8 request text (DC-11).** `$req->query`, `query_all`, `param`, `param_all`, `form`, route parameters, multipart
  field values and file names are now Perl character strings, decoded from UTF-8 (invalid bytes become U+FFFD).
  Code that called `decode_utf8` on them itself must stop doing so (decoding twice garbles or dies on non-ASCII
  text). `length('Jürgen')` is now 6. The raw body (`$req->body`) and file
  contents (`->bytes`) are unchanged bytes.
- **`$req->json` (DC-16, DC-25).** A body that isn't valid JSON, or nests deeper than 64 levels, now ends the request
  with 400 instead of returning `undef`; a body over `max_json_body` (1 MiB) with 413, for endpoints as for RPC.
  No body is still `undef`. To handle a bad body yourself: `my $data = eval { $req->json } // {};`. A number too big for
  an integer is read as a float, not a string.
- **JSON output (DC-15).** NaN and infinities are written as `null`; floats with all their digits
  (`0.30000000000000004`, before `0.3`).
- **Browser code (DC-01, DC-02, DC-04, DC-06, DC-14).** Perl the browser can't run is now a compile error in
  `lynp check`, `compile` and `serve` (it used to compile to JS that failed in the browser). A local changed after its
  `my` from state, a server function inside `map`/`grep` in a handler or in markup that reads state, a component of
  another file in reactive markup, and a call of a function no `.lynp` file has are among them. The error says what to
  write instead. A handler's call of another file's server function now works (it used to fail in the browser).
- **Plain locals (DC-04).** A local the browser reads but that doesn't depend on state is now sent with the island's
  props (it is in the page's state JSON).
- **Browser string functions (DC-07..DC-10).** `sprintf`, `split`, `substr`, `length`, `index`, `++` on strings,
  `ucfirst`/`lcfirst` and `lc` now give Perl's results in the browser; pages that relied on the old JS behaviour
  (UTF-16 lengths, `NaN` from `$s++`) change.
- **Validation errors in pages (DC-30).** A page GET from a browser gets an HTML 422 page, not JSON.
- **`lynp serve` (DC-18).** It runs `app.psgi` when the app has one. An `app.psgi` that doesn't return the PSGI app or
  the `Lyn::Http::App` is an error.
- **`lynp check` (DC-21).** It runs `bootstrap.pl`; a bootstrap that dies is reported as an error.
- **AppTester (DC-23).** Its assertions print TAP (`ok N - ...`). Test files must end with `done_testing` (or plan), as
  any Test::More file.
- **Page HTML.** Each component's browser code is in its own `<script data-lyn-components>` (one broken component no
  longer stops the others). Code that read only the first such script must read them all.
- **Asset URLs (DC-24).** `?v=` is the runtime version or a hash of `runtime/dist/manifest.json`, not `dev`.

## Needs a shared runtime change

- **`runtime/blocks.js`: keep the server's text when hydrating, when it is the same value (in development too).**
  Lyn PHP's blocks.js (4f53e64, copied in, see "Runtime sync" below) keeps the server's text when `Number(a) ===
  Number(b)`. That doesn't cover Perl: the browser writes `9007199254740993` as `9.00719925474099e+15` (`%.15g`), a
  different double (`9007199254740990`). Lyn Perl now turns `lyn.keepServerText` on, so pages keep the digits, but not
  with hot reload (development), where it would keep the server's text for a state the hot reload restored. The
  narrow test would hold in development too: in `sameNumber(a, b)`, also accept
  `NUMBER.test(a) && php.strval(Number(a)) === b` (the browser's own way of writing the server's number), as Lyn
  Perl's `updateTexts` does. Test "decision 3 and 4" in `t/25_doc_challenge.t`.

Decision 2 (one broken island) needed no shared change: Lyn Perl puts each component's code in its own script and
`runtime/lyn.js` catches an island's error during hydration and reports it with the component's name.

## Left open

None of the findings. Smaller gaps that remain, documented in `docs/browser-stdlib.md`:

- `sprintf` `%v` and `%a` are not in the browser's `sprintf` (rare; such a format is written as it is, as the docs say).
- A component of another `.lynp` file can't be used in markup the browser renders again: it is a compile error that
  says to move it into the file or out of the reactive part (the browser only has the file's own components).
- A route parameter can't hold `/` (`%2F` is decoded before routing, as by most servers): documented, with the query
  string as the way to send such values.

## Runtime sync (Lyn PHP 4f53e64)

`runtime/blocks.js`, `call.js`, `components.js` and `hmr.js` are Lyn PHP's, byte for byte; `runtime/dist` was rebuilt
(`node runtime/build.mjs`). `lyn.js`, `nav.js` and `live.js` stay Lyn Perl's own.

- **`call()` slots 7 and 8.** `my ($data, $status, $err, $loading, $run, $progress, $err_data, $code) = call(...)`:
  `$err_data` is a failed call's data (a 422's `{ errors => {...} }`, from an endpoint or a server function), `$code`
  the HTTP status of the last response (0 while loading, before the first response and after a network error; 200
  for a callback that returns something other than a response). Test: `t/26_call_error_data.t`. Docs:
  `docs/live-and-uploads.md`.
- **`lazy => 1` on a callback.** `call(sub { ... }, lazy => 1)` now waits for its `$run`; the option used to be
  dropped for callbacks, which ran when the page loaded.
- **Hydration keeps the server's text inside blocks** (decision 3): pages without hot reload get
  `window.__lyn.keepServerText = true` (one more `<script data-lyn-runtime>` after `lyn.js`); `runtime/lyn.js`'s text
  bindings honour it too.
- **Shared runtime fixes.** An error while one block or component updates is reported and the rest of the page goes
  on; a keyed row that moves keeps the focus and caret of its input; hot reload understands a `poll` event.

### Upgrade notes

- **422 body.** A validation error's JSON also carries `data: { errors: {...} }` (endpoints and RPC; `errors` stays).
  RPC clients read it as the error's data, as Lyn PHP's do.
- **`call(sub { ... }, lazy => 1)`** no longer runs on page load: call its `$run` (5th slot). Remove `lazy => 1` to keep
  the old behaviour.
- **Hydration.** On pages without hot reload, text the server rendered is no longer replaced on load when the browser
  would write it differently (an integer past 2^53, a value Perl writes another way); it changes when its value does.
  To have the browser rewrite it, set `window.__lyn.keepServerText = false` in a script of the page, after `lyn.js`
  (hydration starts once the page has loaded).
- **Page HTML.** Pages that load the runtime have one more inline `<script data-lyn-runtime>` (or, in development,
  the `hmrPoll` one as before). A strict Content-Security-Policy that lists hashes of inline scripts must add it.
