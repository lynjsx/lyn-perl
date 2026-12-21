# Lyn Studio, HMR, LSP 3.17 & `AppTester`

## Hot Module Replacement (HMR)

Development mode (`lynp serve` or `dev => 1`) ships built-in, zero-config **Hot Module Replacement** matching the cross-framework Lyn HMR protocol (`hmr.js`):

- **State-preserving `.lynp` hot-swap**: Pages include `<meta name="lyn-hmr" content="/_lyn/hmr">`, mark all runtime scripts with `data-lyn-runtime` (with `window.__lyn.hmrPoll = true` for clean 500ms JSON polling against the single-threaded `DevServer`), and mark inline component registrations + tree-shaken `__pe.pl` helpers with `data-lyn-components`. When a `.lynp` file, `lyn.json`, `bootstrap.pl`, or `lib/*.pm` changes, the server recompiles modified `.lynp` files into fresh Perl packages and the browser swaps the updated DOM in place while preserving each island's `state()` (matched by component and position), shared `context()`, and scroll position, then dispatches a `lyn:hot` event on `document`. In dev mode all runtime modules load up-front with `data-lyn-runtime` so adding `live()`, `call()`, or dynamic blocks during an edit works immediately without a full browser reload.
- **CSS-only hot-swap**: `GET /_lyn/hmr` returns `{ "code": "...", "css": "...", "version": "..." }` with `Cache-Control: no-store`. Editing any `.css` file under `public/` changes only `css`, causing the browser to cache-bust same-origin `<link rel="stylesheet">` tags (`?lyn-hmr=<timestamp>`) without re-fetching HTML or resetting island state.
- **Compile-error overlay & automatic recovery**: `/_lyn/hmr` computes a stat-first fingerprint before recompiling and never invokes the compiler itself. If you save a `.lynp` syntax or Perl compile error, `/_lyn/hmr` still answers `200` with a new `code` hash, the page fetch returns HTTP `500` with `<title>Lyn error</title>` and a readable `<pre>` error, and the browser displays a top error overlay. Failed builds leave cached file metadata untouched so saving the fix immediately clears the overlay and restores the live page with island state intact.
- **Loopback-only in dev & strictly off in production**: In dev mode, `/_lyn/hmr` enforces the same loopback, local `Host`, no-proxy, and same-site checks as Lyn Studio (answering before app middleware). Whenever `dev => 0` or the environment is production (`LYN_ENV=production`, `APP_ENV=production`, `PLACK_ENV=deployment|production`, or `MOJO_MODE=production`), Lyn omits `<meta name="lyn-hmr">` and `hmr.js`, returns `404` on `/_lyn/hmr`, and keeps production pages 100% tree-shaken (0 bytes of JS on static MPA pages).

## Unified Lyn Studio (`/_lyn/studio`)

> Studio is a development tool. It is enabled only in dev mode and served only to loopback clients that carry no proxy headers. Set `"studio_remote": true` in `lyn.json` to override (not recommended). Mutating Studio API calls require the `X-Lyn-Studio: 1` header, which the Studio UI sends.

Auto-enabled during development, **Lyn Studio** delivers the exact same dark/light Developer Management UI across Lyn PHP, Lyn Ruby, Lyn Go, and Lyn Perl:

- **Overview & Environment**: Perl version, `.lynp` file count, Static vs Interactive split, and the values loaded from `.env` files with `Lyn::Env->load` plus the `LYN_*`/`PLACK_*`/`MOJO_*`/`DANCER_*` process variables. The value of a sensitive key (`SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `KEY`, `CREDENTIAL`, `AUTH`, `PRIVATE`, `DSN`, `DATABASE_URL`) arrives with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). For a value from a `.env` file, **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call (`POST`, `X-Lyn-Studio: 1`, same-site) and which only gives values loaded from `.env` files, never the process environment. A secret set only in the process environment stays masked.
- **Routes & RPC Playground**: Inspect pages & endpoints and run any Perl Server RPC directly with timing + formatted JSON output
- **Components**: the component graph: props, what renders what, pages and layouts, and who reads or writes each context ([details](#components-the-component-graph))
- **Auth → Account Impersonation**: See the app as any account in one click, without its password ([how it works](#account-impersonation))
- **Live Hub**: Inspect live cursor/channels and broadcast test notifications to connected browsers
- **Jobs & Queue**: Track queued, running, completed, and failed background jobs with live percentage progress
- **Request Profiler**: Live HTTP/RPC timing log with 4xx/5xx error filtering
- **Diagnostics**: Static `.lynp` check + per-file emitted JS bytes, runtime modules, and tree-shaken `__pe.pl` helpers
- **UI Kit**: Add the built-in [DataTable, Pagination, VirtualList & CrudPanel](ui-kit.md) components, export any project `.lynp` file as a `.lyn-ui.json` bundle, and install a pasted bundle
- **Topbar `Admin` Link**: Click **Admin** in the Studio topbar to jump straight to `/_lyn/admin` (the Application Admin Console)

### Components: the component graph

The **Components** tab draws the app from the compiler's own reading of every `.lynp` file (nothing is run):

- Every component as a box: pages (with their route), layouts and components, in columns from the pages to what they render. A page is a file under `ui/pages/` (its last component) or a sub with `route('/path');` above it; `not_found.lynp` shows as the page for `/*`; the `layout.lynp` of a folder is the layout of the pages in it and in the folders below.
- **Renders**: an arrow from a component to each component it uses, labelled with the props it passes (`title, count, children`), tags inside `{...}` (a `map { <Card ... /> }`) and attribute values included. `permission="..."` on a tag is a guard, not a prop, and is left out. A layout's dashed arrow points to the pages it wraps.
- **Props**: a sub's parameters in order, with the default as written (`$count = 0`). Perl has no types, so the type is empty unless `params(id => 'int')` gives one; a parameter without a default is required (a list `@rest` never is).
- **Contexts** as round boxes:
  - `client:cart`, shared state: `my $cart = context('cart', [])`. A component *writes* it when its code changes the variable anywhere besides the declaration, handlers included: `$cart = ...`, `$cart->{n} += 1`, `push @{$cart}, $sku`, `delete $cart->{id}`, `$n++`. Otherwise it reads it.
  - `server:plan`, the value the server gives a key: `Lyn::Context->define('plan', ...)` or `Lyn::Context->set('plan', ...)`, in `bootstrap.pl` (shown as the writer by its path), a component or a server function. A component whose `context('plan', ...)` renders with that value reads it.
- Click a box for its details: the props, what it renders and with which props, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing renders, and files that don't compile (with the line and message), are listed when nothing is selected; the rest of the graph is still drawn.
- `GET /_lyn/studio/api/graph` answers the same data as JSON: `{components: [{id, name, file, line, kind, route, layouts, props: [{name, type, required, default}], renders: [{component, tag, props, line}], contexts: [{id, key, kind, access, variable}]}], contexts: [{id, key, kind, default, readers, writers}], problems: [{file, line, message}]}`. A component's id is its name (a component is known by its name in the whole app); a tag no component has gets `component: null`. Every Lyn port answers it in this shape and draws it with the same view (`lib/Lyn/studio-graph.js`).

### Account Impersonation

Use it to check what a role can see and do without signing out and in again:

1. Open **Studio → Auth**. It lists the first 50 rows of your `users` table and marks the account the app currently sees.
2. Click **Impersonate** next to an account, or type any user's id or email.
3. Reload your app. `Auth->user`, `$req->user`, `auth(...)` guards, permissions and live channels all see that account. So does Studio's RPC Playground.
4. Click **Stop Impersonating** to be yourself again. If you weren't signed in, you are a guest again.

Good to know:

- **Your session isn't touched.** Impersonation is a second signed cookie (`lyn_impersonate`) that holds only the account's id, affects only your browser and expires after 8 hours. While it is on, signing in or out in the app has no visible effect until you stop.
- **The account is read on every request,** so a role you change in the database shows on the next reload.
- **It works only where Studio does:** in dev, with Studio on, from a local client with no proxy in between. Production ignores the cookie, even a valid one.
- **Studio shows only the id, name, email and role,** never passwords or tokens.
- **The app gets the `users` row** (without its password column). If your session holds fields that aren't columns of that table, return complete accounts from `accounts_resolver`. Use it too when users live somewhere else:

```perl
# bootstrap.pl
Lyn::Auth->configure(accounts_resolver => sub {
    return [ { id => 1, name => 'Ada', email => 'ada@example.com', role => 'admin' } ];
});
```

## Application Admin Console (`/_lyn/admin`)

While Lyn Studio (`/_lyn/studio`) is a development-only diagnostics dashboard, **Lyn Admin (`/_lyn/admin`)** is a built-in application admin portal designed for **both development and production** (fail-closed in production unless `ability`, `guard`, `authenticate`, or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` is configured).

- **Discovery & 9 Typed Renderers**: Auto-discovers admin routes/RPCs by convention or explicit `admin(...)` / `Lyn::Admin->register(...)` declarations and renders `stats`, `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, and `custom` panels.
- **CSV Import & Export**: Paired table exports with drag-and-drop CSV uploads, Paste CSV previews, and downloadable CSV templates.
- **Auth & Localhost Dev Picker**: Built-in rate-limited login (`/_lyn/admin/login`), signed session cookies, and a development-only localhost quick sign-in picker for admin-role accounts.
- **Access Control & Built-in Docs**: Manage Granular RBAC Roles, User Groups, and discovered `.lynp` Permission Objects in the **Access Control** tab (`/_lyn/admin#rbac`), with SVG-only icons, a fixed bottom 9-guide `Documentation` dock on every tab, and contextual `Tab Docs` panels.

See [Admin Console (/_lyn/admin) & Granular RBAC](admin.md) for the complete setup and API guide.

## Built-In Language Server (`lynp lsp`)

Zero-dependency stdio **LSP 3.17** server for Neovim, Helix, Emacs, and VS Code:
- Live `.lynp` diagnostics on `didOpen` / `didChange`: JSX and structure errors, plus Perl syntax errors, `strict` errors and compile-time warnings on the exact `.lynp` line
- Document outline (`documentSymbol`) distinguishing Static (0 B JS) vs Interactive Islands, Endpoints, and Server RPCs
- Completions and Markdown hover docs for `state`, `context`, `live`, `call`, `Page->*`, `navigate`, `live_notify`, `z_index*`, `validate`, `route`, `auth`, and `rate_limit`

The Perl check compiles the file in a short-lived child `perl`, so `use` statements and `BEGIN` blocks run, as with `perl -c`. Top-level statements are not executed. The child sees the server's `@INC` plus the app's `lib/` and `local/lib/perl5/`, found by walking up to the folder that holds `lyn.json` or `ui/`. A module it can't find is reported as a warning, because the editor's `@INC` may differ from production. A check that takes longer than 5 seconds is abandoned. `Lyn::Lsp::Server->new(perl_check => 0)` turns the Perl check off, and `perl_timeout => $seconds` changes the limit.

## Error Locations

Errors from your `.lynp` code name the `.lynp` file and source line, the same as a plain `.pm` module:

```
db connect failed at ui/pages/index.lynp line 12.
```

Runtime errors, warnings, `caller`, `lynp check` and the LSP all report lines this way, including code inside or after multi-line JSX. In dev the message is shown in the browser or RPC response. In production the client gets `Internal server error` and the full message, with its location, goes to STDERR as `[lyn] internal error: ...`.

## Testing with `Lyn::Testing::AppTester`

Test SSR pages, Server RPCs, auth guards, live channels, Studio APIs, and multipart uploads directly in `Test::More` with zero network overhead:

```perl
use v5.34;
use Test::More;
use Lyn::Testing::AppTester;

my $t = Lyn::Testing::AppTester->from_dir('examples/taskboard');

# SSR HTML + 0-JS static page
$t->get('/')->assert_ok->assert_see('data-pe-comp="TaskBoard"');
$t->get('/about')->assert_ok->assert_see('About TaskBoard');

# Server RPC + validation
$t->rpc('move_task', [ 't4', 'done' ])->assert_ok->assert_json_path('ok', 1);

# Multipart upload
$t->post_multipart('/api/upload', files => [
    { field => 'file', filename => 'spec.txt', content_type => 'text/plain', bytes => 'hello' },
])->assert_ok->assert_json_path('filename', 'spec.txt');

# Studio Queue API
$t->get('/_lyn/studio/api/queue')->assert_ok->assert_json_path('failed', 0);

done_testing;
```

Each `assert_*` is a test: it prints `ok N - ...` (or `not ok`, with the request and what was expected) through
`Test::More`, so `prove` counts it and `done_testing` sees it. A failing assertion also stops the test file, since the
calls after it in the chain would test the wrong response. Outside a `Test::More` script (no `Test::Builder` loaded),
assertions only die on failure.
