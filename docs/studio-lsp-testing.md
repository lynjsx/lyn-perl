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
