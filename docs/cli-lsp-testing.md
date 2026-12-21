# CLI, LSP Server, Lyn Studio & Testing

## The `lynp` CLI

| Command | Description |
| --- | --- |
| `lynp new <dir>` | Scaffold a ready-to-run zero-dep Lyn Perl app (`lyn.json`, `app.psgi`, `ui/pages/`) |
| `lynp serve [dir] [--port 8083]` | Start the pure-Perl `IO::Socket::INET` DevServer + Lyn Studio |
| `lynp check [dir] [--format text\|json\|github]` | Compile and verify every `.lynp` file (great for CI / GitHub Actions) |
| `lynp list [dir] [--json]` | Print all discovered pages, JSON endpoints, and Server RPCs |
| `lynp compile <file.lynp> [--js]` | Inspect generated Perl SSR code or browser JS island code |
| `lynp cache [dir]` | Pre-compile all `.lynp` templates into `.lyn-cache/` |
| `lynp clear [dir]` | Remove `.lyn-cache/` |
| `lynp lsp` | Start the built-in stdio LSP 3.17 language server |

## Built-in Language Server (`lynp lsp`)

Lyn Perl ships a zero-dependency **LSP 3.17** server over stdin/stdout supporting:
- Live `.lynp` parse & compile diagnostics on `didOpen` / `didChange`
- Document outline symbols (`documentSymbol`) showing Interactive Islands vs Static (0 B JS) components, Server RPCs, and Endpoints
- Completions & Markdown hover docs for `state`, `context`, `live`, `call`, `Page->*`, `navigate`, `live_notify`, `z_index*`, `validate`, `route`, `auth`, and `rate_limit`

Configure any LSP client (Neovim, Helix, Emacs, VS Code) to launch `lynp lsp` for `*.lynp` files.

## Lyn Studio (`/_lyn/studio`)

Enabled automatically during development, **Lyn Studio** shares the exact unified layout across Lyn PHP, Lyn Ruby, and Lyn Perl:

- **Overview & Environment**: Perl version, `.lynp` file count, Static vs Interactive split, and the values loaded from `.env` files with `Lyn::Env->load` plus the `LYN_*`/`PLACK_*`/`MOJO_*`/`DANCER_*` process variables. The value of a sensitive key (`SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `KEY`, `CREDENTIAL`, `AUTH`, `PRIVATE`, `DSN`, `DATABASE_URL`) arrives with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). For a value from a `.env` file, **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call (`POST`, `X-Lyn-Studio: 1`, same-site) and which only gives values loaded from `.env` files, never the process environment. A secret set only in the process environment stays masked.
- **Routes & RPC Playground**: Inspect pages, JSON endpoints, and invoke any Perl Server RPC directly from the browser with timing + formatted JSON output
- **Components**: the component graph: props, what renders what, pages and layouts, and who reads or writes each context ([details](studio-lsp-testing.md#components-the-component-graph))
- **Live Hub**: Inspect live cursor/channels and publish test notifications to connected browsers
- **Request Profiler**: Live request log with status badges, durations, and error filtering
- **Diagnostics**: Run compiler checks and inspect per-file emitted JS byte sizes, modules, and tree-shaken `__pe.pl` helpers

## Testing with `Lyn::Testing::AppTester`

Test full pages, Server RPCs, authentication guards, live endpoints, and multipart file uploads directly in `Test::More` with zero network overhead:

```perl
use v5.34;
use Test::More;
use Lyn::Testing::AppTester;

my $t = Lyn::Testing::AppTester->from_dir('examples/taskboard');

# 1. Test SSR page
$t->get('/')->assert_ok->assert_see('TaskBoard')->assert_see('data-pe-comp="TaskBoard"');

# 2. Test 0-JS static page
$t->get('/about')->assert_ok->assert_see('About TaskBoard');

# 3. Test Perl Server RPC
$t->rpc('move_task', [ 't4', 'done' ])->assert_ok;

# 4. Test Multipart Upload
$t->post_multipart('/api/upload',
    files => [ { field => 'file', filename => 'spec.txt', content_type => 'text/plain', bytes => 'hello perl' } ],
)->assert_ok->assert_json_path('filename', 'spec.txt')->assert_json_path('size', 10);

done_testing;
```

Each `assert_*` is a test: it prints `ok N - ...` (or `not ok`, with the request and what was expected) through
`Test::More`, so `prove` counts it and `done_testing` sees it. A failing assertion also stops the test file, since the
calls after it in the chain would test the wrong response. Outside a `Test::More` script (no `Test::Builder` loaded),
assertions only die on failure.
