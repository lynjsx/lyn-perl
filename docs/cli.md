# CLI Commands & Scaffolding (`lynp`)

The `lynp` executable ships with `lyn-perl` and runs on stock Perl 5.34+ with zero CPAN dependencies.

## Command Reference

| Command | Description |
| --- | --- |
| `lynp new <folder> [--minimal\|--api\|--saas] [--ext=lpl]` | Create an app in the [standard layout](project-structure.md#what-lynp-new-writes), with sign-up and sign-in unless a starter without them is asked for, and print the next steps. The folder must be new or empty. `--ext=lpl` gives its source files that [extension](project-structure.md#file-extensions) |
| `lynp serve [dir] [--port 8080] [--host 127.0.0.1]` | Start the pure-Perl `DevServer` with state-preserving HMR, CSS hot-swap, compile-error overlay, Lyn Studio (`/_lyn/studio`), and Lyn Admin (`/_lyn/admin`) |
| `lynp serve [dir] --split=api` | Start a microservice role (`api`, `ui`, `worker`) setting `LYN_SPLIT_ROLE` |
| `lynp check [dir] [--format text\|json\|github]` | Compile and check every `.lynp` and `.lpl` file (exit 1 on any error) |
| `lynp build [dir]` | Pre-compile all source files into `.lyn-cache/` for a server (also: `lynp cache`). A built app runs in production where neither `LYN_ENV` nor `APP_ENV` says otherwise |
| `lynp list [dir] [--json]` | List all discovered pages, JSON endpoints, and server RPCs |
| `lynp compile <file.lynp> [--js]` | Inspect generated Perl SSR code or browser JS island code |
| `lynp cache [dir]` | Pre-compile all source files into `.lyn-cache/` |
| `lynp clear [dir]` | Remove `.lyn-cache/`. When lyn.json's `cache` names another folder, only Lyn's own files in it go; one that holds something of the app (`.`, `ui`, `public`) is refused |
| `lynp queue:work [dir] [--once]` | Process durable background jobs (`--once` drains queued jobs and exits) |
| `lynp schedule:run [dir]` | Execute all due cron tasks registered in `Lyn::Schedule` |
| `lynp schedule:work [dir]` / `lynp schedule:list [dir]` | Run due tasks every minute without system cron / list the tasks and their next run |
| `lynp queue:status [dir]` / `lynp queue:failed [dir]` | Count jobs by status / list failed jobs with their errors |
| `lynp queue:retry <id\|all> [dir]` | Queue failed job(s) again |
| `lynp migrate [dir]` / `lynp migrate:status [dir]` | Run the files of `database/migrations` not run yet / list them |
| `lynp migrate:rollback [dir] [--steps=N]` | Undo the last batch of migrations (or the last N) |
| `lynp make:migration <name> [dir]` | Create `database/migrations/<time>_<name>.pl` (`create_notes`, `add_color_to_notes`) |
| `lynp make:model <Model> [dir] [--migration] [--force]` | Create `app/<Model>.pm`, and the migration of its table |
| `lynp lsp` | Start the built-in stdio LSP 3.17 language server |
| `lynp make:page <path> [dir]` | Create a page: `about`, or `blog/[slug]` for `/blog/:slug` |
| `lynp make:component <Name> [dir]` | Create `ui/components/<Name>.lynp` |
| `lynp make:crud <Model> [dir] [--fields=...] [--virtual] [--public] [--force]` | Generate a database-backed CRUD page (`ui/pages/<models>.lynp`, or `.lpl` when lyn.json's `extension` says so) with search, sort and paging in SQL, a validated create/edit form, and delete; and the migration of a table that isn't there. For who is signed in, unless `--public`. See [Generate a CRUD Page](crud-generator.md) |
| `lynp ui:list` | List the built-in UI components (DataTable, Pagination, VirtualList, CrudPanel) |
| `lynp ui:add <Component> [dir] [--force]` / `lynp ui:add --all [dir]` | Copy a built-in component, or all of them, into `ui/components/` |
| `lynp ui:export <file.lynp> [--out=F] [--name=N] [--version=V] [--author=A] [--description=D] [--tags=a,b]` | Package a component as a shareable `.lyn-ui.json` bundle (default `dist/ui/<Name>.lyn-ui.json`) |
| `lynp ui:install <bundle.lyn-ui.json> [dir] [--force]` | Install a shared bundle into `ui/components/` after checking that it compiles |
| `lynp version` / `lynp help [command]` | Print the versions / what there is, or how one command is used |

`[dir]` is the app's folder, or one inside it; without it, the folder you are in. A folder without an app, an unknown command or
an unknown option is an error (exit code 1), and nothing is written.

See [Shareable UI Kit](ui-kit.md) for the components' props and the bundle format.

## Generating a CRUD Page (`make:crud`)

```bash
lynp make:crud Task                                    # fields read from the `tasks` table (app/boot.pl runs first)
lynp make:crud Product --fields=name:string,price:float,contact:email:nullable,description:text:nullable
lynp make:crud Ticket "--fields=title,status:enum(open|in progress|closed)" --public   # everybody may open it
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
LYN_ENV=production lynp build .
LYN_ENV=production starman --listen :8083 --workers 4 app.psgi
```

Setting `LYN_ENV=production` (or `PLACK_ENV=deployment|production` / `MOJO_MODE=production`) disables HMR (`/_lyn/hmr` returns `404`, `<meta name="lyn-hmr">` and `hmr.js` are omitted), disables Lyn Studio, and keeps production bundles 100% tree-shaken (0 bytes of JS on static MPA pages).
