# Lyn Studio, LSP 3.17 & `AppTester`

## Unified Lyn Studio (`/_lyn/studio`)

> Studio is a development tool. It is enabled only in dev mode and served only to loopback clients that carry no proxy headers. Set `"studio_remote": true` in `lyn.json` to override (not recommended). Mutating Studio API calls require the `X-Lyn-Studio: 1` header, which the Studio UI sends.

Auto-enabled during development, **Lyn Studio** delivers the exact same dark/light Developer Management UI across Lyn PHP, Lyn Rails, Lyn Go, and Lyn Perl:

- **Overview & Redacted ENV**: Perl version, `.lynp` file count, Static vs Interactive split, and redacted `LYN_*`/`PLACK_*`/`MOJO_*`/`DANCER_*` variables
- **Routes & RPC Playground**: Inspect pages & endpoints and run any Perl Server RPC directly with timing + formatted JSON output
- **Live Hub**: Inspect live cursor/channels and broadcast test notifications to connected browsers
- **Jobs & Queue**: Track queued, running, completed, and failed background jobs with live percentage progress
- **Request Profiler**: Live HTTP/RPC timing log with 4xx/5xx error filtering
- **Diagnostics**: Static `.lynp` check + per-file emitted JS bytes, runtime modules, and tree-shaken `__pe.pl` helpers
- **UI Kit**: Add the built-in [DataTable, Pagination, VirtualList & CrudPanel](ui-kit.md) components, export any project `.lynp` file as a `.lyn-ui.json` bundle, and install a pasted bundle
- **Topbar `Admin` Link**: Click **Admin** in the Studio topbar to jump straight to `/_lyn/admin` (the Application Admin Console)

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
