# Lyn Perl (`.lynp`)

> **Zero-CPAN-dependency JSX-in-Perl reactive web framework** — part of the [LynJSX](https://lynjsx.com) family alongside Lyn PHP (`.lyn`), Lyn Rails (`.lynr`), and Lyn Go (`.lyng`).

Write server-rendered HTML, reactive browser islands, HTML5 Drag-and-Drop, live channel subscriptions, file uploads with progress, and auto-awaited Perl server RPCs **directly in modern Perl 5.34+ subroutines** — with **zero CPAN runtime dependencies** and **zero bytes of JavaScript** on static components.

```perl
# ui/pages/index.lynp
sub save_count($n) {
    return $n + 1;
}

sub Counter($initial = 0) {
    my $count  = state($initial);
    my $double = $count * 2;
    Page->title("Count: $count");

    return (
        <section class="counter">
            <h2>{$count} (double: {$double})</h2>
            <button onClick={sub { $count++; }}>+1 Client</button>
            <button onClick={sub { $count = save_count($count); }}>+1 Server RPC</button>
        </section>
    );
}
```

## Key Features

- **Zero CPAN Runtime Dependencies**: Runs on stock Perl 5.34+ core modules (`JSON::PP`, `IO::Socket::INET`, `Digest::SHA`, `Time::HiRes`, `File::Find`, `Encode`, `Test::More`). Prebuilt JS runtime ships in `runtime/dist/` — no Node.js or build step required.
- **0 Bytes JS on Static Components**: Components without `state()`, `context()`, `live()`, `call()`, or `on*` event handlers render pure server-side HTML and ship zero JavaScript.
- **No `async` / `await` Ceremony**: Call any lowercase Perl server function directly inside an event handler (`$tasks = move_task($id, $col);`) and Lyn automatically compiles an `async` RPC call over `POST /_lyn/rpc`.
- **Tree-Shaken Perl-in-JS Stdlib (`__pe.pl`)**: Idiomatic Perl (`uc`, `lc`, `trim`, `scalar`, `map`, `grep`, `sprintf`, `defined`, `exists`, `z_index_next`) compiles to minimal tree-shaken helpers — pages only ship the exact helpers they call.
- **PSGI Native + Mojolicious & Dancer2**: Deploy anywhere PSGI runs (`Starman`, `Gazelle`, `Twiggy`, `plackup`), drop islands into Mojolicious templates (`<%== lyn('Counter') %>`), wrap Dancer2 apps with `lyn_psgi_middleware`, or run the built-in pure-Perl `DevServer`.
- **Realtime `live()` + 6-Slot `call()`**: Subscribe UI state to `live('tasks', list_tasks())` with ETag 304 polling, cross-tab `BroadcastChannel`, and SSE (`?stream=1`), and upload files with live 0–100% `$progress` via `call('/api/upload', method => 'POST', lazy => 1)`.
- **Unified Lyn Studio (`/_lyn/studio`)**: Built-in Developer Management UI featuring Overview + redacted ENV, Routes & RPC Playground, Live Hub broadcaster, Request Profiler, and `.lynp` Diagnostics.
- **Built-in CLI (`lynp`), LSP 3.17 (`lynp lsp`), and `AppTester`**: Complete developer workflow out of the box.

## Quick Start

```bash
# Scaffold a new app
lynp new my-app
cd my-app

# Check all .lynp templates
lynp check

# Start pure-Perl DevServer + Lyn Studio
lynp serve --port 8083
# -> App:        http://127.0.0.1:8083/
# -> Lyn Studio: http://127.0.0.1:8083/_lyn/studio
```

Run the included zero-JS Drag-and-Drop Kanban showcase:

```bash
./bin/lynp serve examples/taskboard --port 8083
```

## Documentation

- [Getting Started](docs/getting-started.md) — Install, `lynp new`, project layout, and first `.lynp` component
- [Components, State & JSX](docs/components.md) — `state()`, `context()`, derived locals, `map`/`grep`, Drag-and-Drop, `Page->*`, and `z_index`
- [PSGI, Mojolicious & Dancer2](docs/psgi-and-frameworks.md) — Standalone PSGI, Starman/Plack, Mojolicious plugin helpers, and Dancer2 middleware
- [Live Updates, RPCs & File Uploads](docs/live-and-uploads.md) — `live()`, `live_notify()`, 6-slot `call()`, `UploadedFile`, `validate()`, `auth()`, and `rate_limit()`
- [CLI, LSP, Studio & Testing](docs/cli-lsp-testing.md) — `lynp` commands, built-in LSP 3.17 server, Lyn Studio, and `Lyn::Testing::AppTester`

## License

MIT License — see [LICENSE](LICENSE).
