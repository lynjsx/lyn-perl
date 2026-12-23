# Lyn Studio, HMR, LSP 3.17 & `AppTester`

## Hot Module Replacement (HMR)

Development mode (`lynp serve` or `dev => 1`) ships built-in, zero-config **Hot Module Replacement** matching the cross-framework Lyn HMR protocol (`hmr.js`):

- **State-preserving `.lynp` hot-swap**: Pages include `<meta name="lyn-hmr" content="/_lyn/hmr">`, mark all runtime scripts with `data-lyn-runtime` (with `window.__lyn.hmrPoll = true` for clean 500ms JSON polling against the single-threaded `DevServer`), and mark inline component registrations + tree-shaken `__pe.pl` helpers with `data-lyn-components`. When a `.lynp` file, `lyn.json`, `app/boot.pl`, or a module in `app/` or `lib/` changes, the server recompiles modified `.lynp` files into fresh Perl packages and the browser swaps the updated DOM in place while preserving each island's `state()` (matched by component and position), shared `context()`, and scroll position, then dispatches a `lyn:hot` event on `document`. In dev mode all runtime modules load up-front with `data-lyn-runtime` so adding `live()`, `call()`, or dynamic blocks during an edit works immediately without a full browser reload.
- **CSS-only hot-swap**: `GET /_lyn/hmr` returns `{ "code": "...", "css": "...", "version": "..." }` with `Cache-Control: no-store`. Editing any `.css` file under `public/` changes only `css`, causing the browser to cache-bust same-origin `<link rel="stylesheet">` tags (`?lyn-hmr=<timestamp>`) without re-fetching HTML or resetting island state.
- **Compile-error overlay & automatic recovery**: `/_lyn/hmr` computes a stat-first fingerprint before recompiling and never invokes the compiler itself. If you save a `.lynp` syntax or Perl compile error, `/_lyn/hmr` still answers `200` with a new `code` hash, the page fetch returns HTTP `500` with `<title>Lyn error</title>` and a readable `<pre>` error, and the browser displays a top error overlay. Failed builds leave cached file metadata untouched so saving the fix immediately clears the overlay and restores the live page with island state intact.
- **Loopback-only in dev & strictly off in production**: In dev mode, `/_lyn/hmr` enforces the same loopback, local `Host`, no-proxy, and same-site checks as Lyn Studio (answering before app middleware). Whenever `dev => 0` or the environment is production (`LYN_ENV=production`, `APP_ENV=production`, `PLACK_ENV=deployment|production`, or `MOJO_MODE=production`), Lyn omits `<meta name="lyn-hmr">` and `hmr.js`, returns `404` on `/_lyn/hmr`, and keeps production pages 100% tree-shaken (0 bytes of JS on static MPA pages).

## Lyn Studio (`/_lyn/studio`)

**Lyn Studio** is a developer management page at `/_lyn/studio`, on by itself while you develop (`lynp serve`). The page
is the same file in every Lyn port, so what you know from one language holds in the others. It has a dark/light switch;
when the window is narrow its tabs fold into a menu.

### Overview

- How many components (interactive or static), pages, JSON endpoints, server functions and database tables the project
  has, its Perl and Lyn versions, how long the last compile took, and the recent errors.
- **Cache**: the keys `Lyn::Cache` keeps, with their size and the time they have left (not their values). **Forget** one,
  or **Flush** all.
- **Environment**: the values loaded from `.env` files with `Lyn::Env->load`, plus the `LYN_*`/`PLACK_*`/`MOJO_*`/`DANCER_*`
  process variables. The value of a sensitive key (`SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `KEY`, `CREDENTIAL`, `AUTH`,
  `PRIVATE`, `DSN`, `DATABASE_URL`) arrives with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are
  hidden whole). For a value from a `.env` file, **Unmask** shows the full value and **Copy** copies it; both fetch it then
  from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call and which only gives values loaded from
  `.env` files, never the process environment.

### Routes & RPC

- Every page, JSON endpoint and server function with its HTTP method, its parameters and what guards it (`auth`,
  `permission`, `rate_limit`, middleware).
- **RPC Playground**: call a server function with JSON arguments, and see the status, the time and the answer.
- **Microservices**: this node's name and role, and the services registered with `Lyn::Service->register`.

### Auth & Middleware

- **Account Impersonation**: see the app as any account in one click, without its password ([how it works](#account-impersonation)).
- The app's middleware in the order it runs, and a table of every route and server function with what protects it.

### Database

- **Tables**: every table with its number of rows and its columns; click one to read its rows, page by page. `NULL` is
  marked, and a binary value shows its size.
- **SQL runner**: one reading statement at a time (`SELECT`, `WITH`, `VALUES`, `EXPLAIN`, `SHOW`, `DESCRIBE`, or a `PRAGMA`
  that only reads), on a connection that refuses writes. Refused besides: functions that read the server's files, take
  locks or wait, and comments or quotes that databases read in different ways. Tick **Allow write queries** to run
  anything. The first 200 rows are shown.
- **Migrations**: which ran and which didn't, with **Run Migrations** and **Rollback Last Batch**.
- **Several connections**: when the app has more than one (`Lyn::Db->connect($file, name => 'reports')`, or
  `Lyn::Db->register('reports', sub { ... })`), a menu chooses the one that Tables, the SQL runner and Migrations work on.
  Rows are counted only on the default connection. While migrations run on another one, that one is the default, so a
  migration that calls `Lyn::Db->table(...)` changes the database you chose; nothing else can use it meanwhile, because a
  Perl process answers one request at a time. A connection that isn't open yet is opened when you choose it, and one that
  can't be opened within 5 seconds says why.
- **Queue & Jobs**: how many jobs are pending, delayed, running and failed, with their payload and progress.
  **Work Ready Jobs**, and for failed ones **Retry**, **Retry All**, **Forget** and **Flush Failed**. (The queue itself needs no
  database.)

### UI & Generator

- **Built-in UI Kit**: add [DataTable, Pagination, VirtualList and CrudPanel](ui-kit.md) to the project.
- **Online Component Explorer**: browse the components of a GitHub repository (`lynjsx/perl-components` by default), read
  their source and documentation, see a live demo, and install one.
  - **Pinned to a commit.** A branch can move between the moment you look at a component and the moment you install it. So
    Lyn first resolves the branch to a commit, and reads every file at that commit.
  - **`lyn-ui.lock.json`**, in the folder with `lyn.json`, records each install: the repository, branch, commit, file, and
    the SHA-256 of the file as downloaded and as written. Commit it with your code. Installing again at a commit the file
    already has must give the same download, or nothing is written.
  - **A demo is somebody else's code.** It runs in a `perl` of its own, with an empty environment (nothing from `.env`,
    no keys) and limits on its time, memory and output. Perl can't take rights away from its own code for sure, so the
    operating system does: on **macOS** its sandbox (`sandbox-exec`), on **Linux** with an x86-64 or ARM64 processor a
    filter of system calls (seccomp) that is on before the demo's code is compiled. The demo can't open or write a
    file, open a connection, or start or signal a process. **Elsewhere (Windows, other processors) demos aren't run**, and
    Studio says so; the source and the documentation still show. Its page is in a sandboxed frame.
  - What is left: on macOS it can read Perl's own folders and those of Lyn and Homebrew, and see that a folder above
    them exists; on Linux it can read what was loaded before, which is Lyn and the demo. It is still your user's
    process on your computer's kernel, not a virtual machine. Studio asks before it runs a demo from another repository
    than the default one.
- **CRUD generator**: `lynp make:crud` with a form ([guide](crud-generator.md)).
- **Export** a project component as a `.lyn-ui.json` bundle, and **install** a pasted one.

### Profiler and Diagnostics

- **Profiler**: the last requests with their status, time, route and size, the headers (secrets removed), the SQL they ran
  with the time of each statement (a value stored in or compared with a column such as `password` or `api_token` is hidden), and what they put in `Lyn::Context`.
- **Diagnostics**: `lynp check` in the browser: every compile problem with its file and line, and for each file the size
  of its JavaScript, the runtime modules and the `__pe.pl` helpers it needs.

The **Admin** link leads to `/_lyn/admin`, the Application Admin Console.

### Activity

What the app does when nobody looks:

- **Live Hub**: the channels the app names with `allow()` and `authorize()`, those of recent events, and the last 50 events with
  the start of their payload. **Send** publishes one to a channel, as `live_notify` does. With
  `Lyn::Runtime::LiveHub->global->use_directory(...)` these are the events of every process, otherwise those of the
  process that answers Studio. Pages ask for new events again and again and keep no connection open, so nobody can say how many
  follow a channel.
- **Schedules**: the tasks of `Lyn::Schedule` with when they run next, how the last run went, and why one never will.
  **Run now** runs one, due or not, with its lock against overlapping. It runs in a process of its own
  (`lynp schedule:run`), as from the scheduler: nobody is signed in, there is no request. The process has none of the
  server's connections or sockets, and a task that calls `exit` or crashes doesn't stop the server.
  Studio waits 3 seconds where the server answers one request at a time (`lynp serve`), 30 where it has several
  processes or threads (Starman). A task that takes longer goes on, and the page says so. The dev server doesn't start
  due tasks itself: that is `lynp schedule:work` or cron.
- **Sent Mail**: what `Lyn::Mail` handed to its driver, from the server and from `lynp queue:work`: sent, failed (with
  the reason) or, with a driver that only keeps or logs it, logged. With all recipients, the headers, both texts and the
  names and sizes of the attachments (not what is in them). Links in a mail aren't followed; copy them.

**What is kept for these pages.** The last 50 mails (8 MB at most, 256 KB of each text) and each task's last run, for a
day, in `.lyn-cache/studio`, which only your user can read. Nothing is kept in production, in tests (`LYN_ENV=test`, `prove`),
with Studio off, or on a computer where nobody opened Studio or started `lynp serve` in the last 24 hours. Failing to
keep something never stops a mail or a task. An app started by another program than `lynp` or a web server keeps
nothing.

### Who gets in

Studio can run SQL and sign in as anyone, so it is for the developer at this computer:

- **Never in production** (`LYN_ENV`, `APP_ENV` = `production`; `PLACK_ENV` = `deployment` or `production`; `MOJO_MODE` =
  `production`): it answers `404`.
- **Only this computer.** The request must come from `127.0.0.1` or `::1`. A tunnel (ngrok, cloudflared) or a proxy
  connects from there too, for a visitor anywhere, and nearly all say for whom in a header (`X-Forwarded-For`,
  `X-Real-IP`, `CF-Connecting-IP`, `Forwarded`, ...). Unless every address in such a header is this computer's too, Studio
  answers `403` and names the header, also at a name in `LYN_STUDIO_HOSTS`. It does the same when `X-Forwarded-Host` or
  `Forwarded` names another host than the one asked for. `lynp serve --host 0.0.0.0` (to test from a phone) doesn't open
  Studio to the network.
- **A proxy on your own computer** that you use yourself works when it passes on `Host` and your address. nginx:
  ```nginx
  proxy_set_header Host $host;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  ```
  Apache sends the address by itself, and `Host` with `ProxyPreserveHost On`.
- **What passes on no address opens Studio to everyone it lets in**, because nothing tells its visitors from you. Never
  put these in front of a development server that others can reach: a raw TCP forward (`ssh -R`, `ngrok tcp`, a port
  forwarded in a router), or a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`. To use
  Studio on a remote machine, bring its port to your own computer (`ssh -L 8080:127.0.0.1:8080 ...`) and open
  `http://localhost:8080/_lyn/studio`.
- **Only at a local name.** A page on another site can point a name of its own at `127.0.0.1` (DNS rebinding). Studio
  answers to `localhost`, `*.localhost` and IP addresses. To open it at another name, such as `myapp.test` from
  `/etc/hosts`, allow it:
  ```ini
  # .env (comma-separated)
  LYN_STUDIO_HOSTS=myapp.test
  ```
- **Only from its own page.** Requests from other sites are refused, and everything that changes something takes `POST` and
  the header `X-Lyn-Studio: 1`.

For a team's development server, let in who you choose with a guard, in `app.psgi`:

```perl
$app->studio(
    guard         => sub ($req) { Lyn::Auth->can('admin', $req->user) },
    allowed_hosts => ['dev.example.com'],
);
```

Only `1` (or a JSON `true`) lets a request in: a guard that returns nothing, a text or a user's hash doesn't. With a guard,
Studio answers to any name unless you list some, and then only to those. `"studio_remote": true` in `lyn.json` lifts the
checks of the address and the name for everyone; use a guard instead.

### Components: the component graph

The **Components** tab draws the app from the compiler's own reading of every `.lynp` file (nothing is run):

- Every component as a box: pages (with their route), layouts and components, in columns from the pages to what they render. A page is a file under `ui/pages/` (its last component) or a sub with `route('/path');` above it; `not_found.lynp` shows as the page for `/*`; the `layout.lynp` of a folder is the layout of the pages in it and in the folders below.
- **Renders**: an arrow from a component to each component it uses, labelled with the props it passes (`title, count, children`), tags inside `{...}` (a `map { <Card ... /> }`) and attribute values included. `permission="..."` on a tag is a guard, not a prop, and is left out. A layout's dashed arrow points to the pages it wraps.
- **Props**: a sub's parameters in order, with the default as written (`$count = 0`). Perl has no types, so the type is empty unless `params(id => 'int')` gives one; a parameter without a default is required (a list `@rest` never is).
- **Contexts** as round boxes:
  - `client:cart`, shared state: `my $cart = context('cart', [])`. A component *writes* it when its code changes the variable anywhere besides the declaration, handlers included: `$cart = ...`, `$cart->{n} += 1`, `push @{$cart}, $sku`, `delete $cart->{id}`, `$n++`. Otherwise it reads it.
  - `server:plan`, the value the server gives a key: `Lyn::Context->define('plan', ...)` or `Lyn::Context->set('plan', ...)`, in `app/boot.pl` (shown as the writer by its path), a component or a server function. A component whose `context('plan', ...)` renders with that value reads it.
- Click a box for its details: the props, what it renders and with which props, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing renders, and files that don't compile (with the line and message), are listed when nothing is selected; the rest of the graph is still drawn.
- `GET /_lyn/studio/api/graph` answers the same data as JSON: `{components: [{id, name, file, line, kind, route, layouts, props: [{name, type, required, default}], renders: [{component, tag, props, line}], contexts: [{id, key, kind, access, variable}]}], contexts: [{id, key, kind, default, readers, writers}], problems: [{file, line, message}]}`. A component's id is its name (a component is known by its name in the whole app; of two with one name, which is an error, the second has its file in its id, and both are drawn); a tag no component has gets `component: null`. Every Lyn port answers it in this shape and draws it with the same view (`lib/Lyn/Dev/ui/studio-graph.js`).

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
# app/boot.pl
Lyn::Auth->configure(accounts_resolver => sub {
    return [ { id => 1, name => 'Ada', email => 'ada@example.com', role => 'admin' } ];
});
```

## Application Admin Console (`/_lyn/admin`)

While Lyn Studio (`/_lyn/studio`) is a development-only diagnostics dashboard, **Lyn Admin (`/_lyn/admin`)** is a built-in application admin portal designed for **both development and production** (fail-closed in production unless `ability`, `guard`, `authenticate`, or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` is configured).

- **Discovery & 9 Typed Renderers**: Auto-discovers admin routes/RPCs by convention or explicit `admin(...)` / `Lyn::Admin->register(...)` declarations and renders `stats`, `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, and `custom` panels.
- **CSV Import & Export**: Paired table exports with drag-and-drop CSV uploads, Paste CSV previews, and downloadable CSV templates.
- **Auth & Localhost Dev Picker**: Built-in rate-limited login (`/_lyn/admin/login`), signed session cookies, and, only for you at this computer in development, a quick sign-in for admin-role accounts.
- **Access Control & Built-in Docs**: Manage Granular RBAC Roles, User Groups, and discovered `.lynp` Permission Objects in the **Access Control** tab (`/_lyn/admin#rbac`), with SVG-only icons, a fixed bottom 9-guide `Documentation` dock on every tab, and contextual `Tab Docs` panels.

See [Admin Console (/_lyn/admin) & Granular RBAC](admin.md) for the complete setup and API guide.

## Built-In Language Server (`lynp lsp`)

Zero-dependency stdio **LSP 3.17** server for Neovim, Helix, Emacs, and VS Code:
- Live `.lynp` diagnostics on `didOpen` / `didChange`: JSX and structure errors, plus Perl syntax errors, `strict` errors and compile-time warnings on the exact `.lynp` line
- Document outline (`documentSymbol`) distinguishing Static (0 B JS) vs Interactive Islands, Endpoints, and Server RPCs
- Completions and Markdown hover docs for `state`, `context`, `live`, `call`, `Page->*`, `navigate`, `live_notify`, `z_index*`, `validate`, `route`, `auth`, and `rate_limit`

The Perl check compiles the file in a short-lived child `perl`, so `use` statements and `BEGIN` blocks run, as with `perl -c`. Top-level statements are not executed. The child sees the server's `@INC` plus the app's `app/`, `lib/` and `local/lib/perl5/`, found by walking up to the folder that holds `lyn.json` or `ui/`. A module it can't find is reported as a warning, because the editor's `@INC` may differ from production. A check that takes longer than 5 seconds is abandoned. `Lyn::Lsp::Server->new(perl_check => 0)` turns the Perl check off, and `perl_timeout => $seconds` changes the limit.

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
$t->get('/_lyn/studio/api/queue')->assert_ok->assert_json_path('stats.failed', 0);

done_testing;
```

Each `assert_*` is a test: it prints `ok N - ...` (or `not ok`, with the request and what was expected) through
`Test::More`, so `prove` counts it and `done_testing` sees it. A failing assertion also stops the test file, since the
calls after it in the chain would test the wrong response. Outside a `Test::More` script (no `Test::Builder` loaded),
assertions only die on failure.
