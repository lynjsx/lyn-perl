# CLI Commands & Scaffolding (`lynp`)

The `lynp` executable ships with `lyn-perl` and runs on stock Perl 5.34+ with zero CPAN dependencies.

## Command Reference

| Command | Description |
| --- | --- |
| `lynp new <dir>` | Scaffold a ready-to-run zero-dep `.lynp` app (`lyn.json`, `app.psgi`, `ui/pages/`) |
| `lynp serve [dir] [--port 8083] [--host 127.0.0.1]` | Start the pure-Perl `DevServer` with state-preserving HMR, CSS hot-swap, compile-error overlay, Lyn Studio (`/_lyn/studio`), and Lyn Admin (`/_lyn/admin`) |
| `lynp serve [dir] --reuse` | The same, but exits with 0 when this project's dev server already runs on the port ([Debug in VS Code](#debug-in-vs-code)) |
| `lynp serve [dir] --split=api` | Start a microservice role (`api`, `ui`, `worker`) setting `LYN_SPLIT_ROLE` |
| `lynp check [dir] [--format text\|json\|github]` | Compile and check every `.lynp` file (exit 1 on any error) |
| `lynp list [dir] [--json]` | List all discovered pages, JSON endpoints, and server RPCs |
| `lynp compile <file.lynp> [--js]` | Inspect generated Perl SSR code or browser JS island code |
| `lynp cache [dir]` | Pre-compile all `.lynp` files into `.lyn-cache/` |
| `lynp clear [dir]` | Remove `.lyn-cache/` |
| `lynp queue:work [dir] [--once]` | Process durable background jobs (`--once` drains queued jobs and exits) |
| `lynp schedule:run [dir]` | Execute all due cron tasks registered in `Lyn::Schedule` |
| `lynp schedule:work [dir]` / `lynp schedule:list [dir]` | Run due tasks every minute without system cron / list the tasks and their next run |
| `lynp queue:status [dir]` / `lynp queue:failed [dir]` | Count jobs by status / list failed jobs with their errors |
| `lynp queue:retry <id\|all> [dir]` | Queue failed job(s) again |
| `lynp migrate [dir]` / `lynp migrate:status [dir]` | Run the files of `database/migrations` not run yet / list them |
| `lynp migrate:rollback [dir] [--steps=N]` | Undo the last batch of migrations (or the last N) |
| `lynp make:migration <name> [dir]` | Create `database/migrations/<time>_<name>.pl` (`create_notes`, `add_color_to_notes`) |
| `lynp make:model <Model> [dir] [--migration] [--force]` | Create `lib/<Model>.pm`, and the migration of its table |
| `lynp lsp` | Start the built-in stdio LSP 3.17 language server |
| `lynp make:crud <Model> [dir] [--fields=...] [--virtual] [--auth] [--force]` | Generate a database-backed CRUD page (`ui/pages/<models>.lynp`) with search, sort and paging in SQL, a validated create/edit form, and delete. See [Generate a CRUD Page](crud-generator.md) |
| `lynp ui:list` | List the built-in UI components (DataTable, Pagination, VirtualList, CrudPanel) |
| `lynp ui:add <Component> [dir] [--force]` | Copy a built-in component into `ui/components/` |
| `lynp ui:export <file.lynp> [--out=F] [--name=N] [--version=V] [--author=A] [--description=D] [--tags=a,b]` | Package a component as a shareable `.lyn-ui.json` bundle (default `dist/ui/<Name>.lyn-ui.json`) |
| `lynp ui:install <bundle.lyn-ui.json> [dir] [--force]` | Install a shared bundle into `ui/components/` after checking that it compiles |
| `lynp version` | Print `lyn-perl` and Perl version |

See [Shareable UI Kit](ui-kit.md) for the components' props and the bundle format.

## Generating a CRUD Page (`make:crud`)

```bash
lynp make:crud Task                                    # fields read from the `tasks` table (run bootstrap.pl first)
lynp make:crud Product --fields=name:string,price:float,contact:email:nullable,description:text:nullable
lynp make:crud Ticket "--fields=title,status:enum(open|in progress|closed)" --auth
lynp make:crud LogEntry --virtual                      # scrolling list of up to 500 rows instead of pages
lynp make:crud Task --force                            # regenerate (overwrites your edits)
```

Field types: `string`, `text`, `int`, `float`, `bool`, `email`, `enum(a|b|c)`; append `:nullable` for optional fields. The page is compiled before it is written, and an existing page is never overwritten without `--force`. The [CRUD generator guide](crud-generator.md) walks through the generated file and has recipes for common changes.

## CI / GitHub Actions Integration

```yaml
- name: Check Lyn Perl templates
  run: lynp check . --format github
```

## Production Deployment

```bash
LYN_ENV=production lynp check .
LYN_ENV=production lynp cache .
LYN_ENV=production starman --listen :8083 --workers 4 app.psgi
```

Setting `LYN_ENV=production` (or `PLACK_ENV=deployment|production` / `MOJO_MODE=production`) disables HMR (`/_lyn/hmr` returns `404`, `<meta name="lyn-hmr">` and `hmr.js` are omitted), disables Lyn Studio, and keeps production bundles 100% tree-shaken (0 bytes of JS on static MPA pages).

## Debug in VS Code

`lynp new` writes a `.vscode/` folder. Click left of a line number in a `.lynp` file to set a breakpoint, open
**Run and Debug**, and start one of these:

- **Lyn: browser only**: runs `lynp serve --reuse` in a terminal, on port 8083, and opens the page in a Chrome that
  VS Code debugs. Breakpoints stop in event handlers, in `call()` callbacks and in the Perl helpers that the browser
  runs. A dev server of this project that already runs on the port is used as it is.
- **Lyn: server only**: runs the dev server on port 8090 under Perl's debugger. Breakpoints stop in server functions,
  endpoints and the component body, also after a hot reload. Open `http://127.0.0.1:8090` yourself. This needs the
  [Perl Debug](https://marketplace.visualstudio.com/items?itemName=mortenhenriksen.perl-debug) extension.
- **Lyn: full stack (server + browser)**: both of these, on port 8090.

With DevTools open in that Chrome, both VS Code and DevTools stop at a breakpoint; continue in either one.

Perl's debugger takes new breakpoints only while the program is stopped. Set those for the server before you start, or
press **Pause**, set them and continue. The extension doesn't handle paths with a space in
them. To list a sub's `my` variables, it needs the PadWalker module from CPAN.

`--reuse` is for the first option. When this project's dev server already has the port, `lynp serve --reuse` says so
and exits with 0. Any other program there is an error, with or without `--reuse`.

The browser's source maps are only in development. They name the `.lynp` file by its path and don't hold its text, so
no server code reaches the page.

For a project that has no `.vscode` yet, add these four files. `lynp` has to be on your `PATH`, and Perl has to find
Lyn's modules, as after `make install`. If you run Lyn from a checkout, put its `lib` folder in `PERL5LIB`.

`.vscode/launch.json`:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Lyn: browser only",
      "type": "chrome",
      "request": "launch",
      "preLaunchTask": "lynp serve",
      "skipFiles": [
        "**/_lyn/**"
      ],
      "url": "http://127.0.0.1:8083",
      "webRoot": "${workspaceFolder}"
    },
    {
      "name": "Lyn: server only",
      "type": "perl",
      "request": "launch",
      "program": "${workspaceFolder}/.vscode/serve.pl",
      "args": [
        "--port",
        "8090"
      ],
      "console": "integratedTerminal",
      "env": {},
      "exec": "perl",
      "execArgs": [],
      "inc": [],
      "root": "${workspaceFolder}",
      "sessions": "single",
      "stopOnEntry": false
    },
    {
      "name": "Lyn: browser at 8090",
      "type": "chrome",
      "request": "launch",
      "preLaunchTask": "wait for port 8090",
      "presentation": {
        "hidden": true
      },
      "skipFiles": [
        "**/_lyn/**"
      ],
      "url": "http://127.0.0.1:8090",
      "webRoot": "${workspaceFolder}"
    }
  ],
  "compounds": [
    {
      "name": "Lyn: full stack (server + browser)",
      "configurations": [
        "Lyn: server only",
        "Lyn: browser at 8090"
      ],
      "stopAll": true
    }
  ]
}
```

`.vscode/tasks.json`:

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "lynp serve",
      "type": "shell",
      "command": "lynp serve --reuse",
      "isBackground": true,
      "options": {
        "cwd": "${workspaceFolder}"
      },
      "problemMatcher": {
        "background": {
          "activeOnStart": true,
          "beginsPattern": "^__lyn_none__$",
          "endsPattern": "dev server (listening|already listening) on http"
        },
        "owner": "lyn",
        "pattern": {
          "file": 1,
          "line": 2,
          "message": 3,
          "regexp": "^(__lyn_none__)(\\d+)(.*)$"
        }
      }
    },
    {
      "label": "wait for port 8090",
      "type": "process",
      "command": "perl",
      "args": [
        "-MIO::Socket::INET",
        "-e",
        "for (1 .. 150) { exit if IO::Socket::INET->new('127.0.0.1:8090'); select(undef, undef, undef, 0.2) } die \"nothing answers on port 8090\\n\""
      ],
      "presentation": {
        "reveal": "silent"
      },
      "problemMatcher": []
    }
  ]
}
```

`.vscode/settings.json` (VS Code sets breakpoints only in files of languages it has a debugger for, unless told
otherwise):

```json
{
  "debug.allowBreakpointsEverywhere": true
}
```

`.vscode/serve.pl`:

```perl
# `lynp serve` under Perl's debugger: what "Lyn: server only" in launch.json runs.
use v5.34;
use Lyn::Cli;

# The app is compiled before the program starts, so that breakpoints in its .lynp files can be set at the start
my $serve;
BEGIN { $serve = Lyn::Cli->prepare_serve(@ARGV) }
exit $serve->();
```
