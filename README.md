# Lyn Perl (`.lynp`)

> **Zero-CPAN-dependency full-stack JSX-in-Perl framework (`v0.13.0`)** — part of the [LynJSX](https://lynjsx.com) family alongside **Lyn PHP** (`.lyn`), **Lyn Ruby** (`.lynr`), and **Lyn Go** (`.lyng`).

**[Lyn Perl on lynjsx.com](https://lynjsx.com/perl)** · [Guides](https://lynjsx.com/perl/docs) · [Live demos](https://lynjsx.com/perl/demo)

Write server-rendered HTML, reactive browser islands, HTML5 Drag-and-Drop, realtime `live()` subscriptions, durable job queues with live progress, SQLite/DBI queries, S3/R2 uploads, and component HTML emails **directly in modern Perl 5.34+ subroutines** — with **0 CPAN runtime dependencies** and **0 bytes of JS** on static pages.

## Quick Start

You need **Perl 5.34 or newer**, `make`, `git` and the **`sqlite3`** command-line tool (the apps keep their data in SQLite):

```bash
sudo apt install perl make git sqlite3     # Ubuntu, Debian
brew install perl sqlite                   # macOS (make and git come with Xcode's tools: xcode-select --install)
```

```bash
git clone https://github.com/lynjsx/lyn-perl.git
cd lyn-perl
perl Makefile.PL
make
sudo make install
cd ..
```

Without `sudo`, use Lyn from the clone: put a link to it on your `PATH`, such as
`mkdir -p ~/.local/bin && ln -s "$PWD/bin/lynp" ~/.local/bin/lynp`.

```bash
lynp new my-app
cd my-app
lynp migrate
lynp serve
```

Open http://127.0.0.1:8080 and sign up at `/register`; Lyn Studio is at http://127.0.0.1:8080/_lyn/studio. `lynp new` also
has `--minimal`, `--api` (JSON endpoints) and `--saas` (projects and settings). `lynp make:crud Product --fields=name:string,price:float`
writes a page for a table, and its migration.

## A Page

This page keeps notes, and every open browser sees a new one. For it, in an app that `lynp new` made:

```bash
lynp make:model Note --migration
lynp migrate
```

```perl
# ui/pages/index.lynp
use Note;

sub save_note($text) {
    my $clean = validate({ text => $text }, { text => 'required|min:2|max:140' });
    Note->create({ title => $clean->{text} });
    return Note->all;
}

sub Notes() {
    my $notes = live('notes', Note->all);
    my $draft = state('');
    Page->title("Notes (" . scalar(@{$notes}) . ")");

    return (
        <section>
            <input value={$draft} onInput={sub ($e) { $draft = $e->target->value; }} />
            <button onClick={sub { $notes = save_note($draft); $draft = ''; }}>Add</button>
            <ul>{map { <li>{$_->{title}}</li> } @{$notes}}</ul>
        </section>
    );
}
```

## Full-Stack Batteries (0 CPAN Runtime Dependencies)

| Layer | Built-in Module | Highlights |
| --- | --- | --- |
| **UI & Islands** | `Compiler` + `BrowserRuntime` | Inline JSX in Perl 5.34+, 0 B JS when static, zero `async`/`await`, tree-shaken `__pe.pl`, HTML5 DnD, reactive `Page->*`, `z_index` |
| **UI Kit** | `Lyn::Ui::UiKit` | Pre-built `DataTable`, `Pagination`, `VirtualList` & `CrudPanel` (`lynp ui:add`), shareable `.lyn-ui.json` bundles (`ui:export` / `ui:install`) |
| **CRUD Generator** | `Lyn::Ui::Scaffold` | `lynp make:crud Task` writes a database-backed admin page: SQL search/sort/paging, typed validated form, delete confirmation, the migration of a new table, `--virtual`, `--public` |
| **Config & `.env`** | `Lyn::Env` | Zero-dep `.env` loader (`Env->load`, `Env->get`, `Env->int`, `Env->bool`, `Env->require_key`) |
| **Database & ORM** | `Lyn::Db` | Lazy `Db->register`, opt-in WAL SQLite3 + pluggable `DBI` (`$dbh`), fluent `Query`, `Model` with `live_channel`, `Migrator` |
| **Cache & Redis** | `Lyn::Cache` | `MemoryStore`, `FileStore`, and pure-Perl `IO::Socket::INET` RESP2 `RedisStore` (`remember`, `increment`, TTL) |
| **Durable Queue** | `Lyn::Queue` | Retries + exponential backoff, dead-letter jobs, live `$job->progress($pct, $msg)` → `live("job:$id", job_progress($id))` |
| **Cron Scheduler** | `Lyn::Schedule` | 5-field cron matcher (`every_minute`, `hourly`, `daily_at`, `weekly`, `lynp schedule:run`) |
| **Storage & S3/R2** | `Lyn::Storage` | `LocalDisk` + pure-Perl `Digest::SHA` / `HTTP::Tiny` AWS Signature V4 `S3Disk` (`put`, `get`, `delete_key`, `signed_url`) |
| **Mailer** | `Lyn::Mail` | Component HTML emails (`deliver_component`), `ArrayDriver`, `LogDriver`, pure-Perl `SmtpDriver` |
| **Auth & Security** | `Lyn::Auth`, `Lyn::Permissions` | Pure-Perl PBKDF2-HMAC-SHA256 passwords, HMAC-SHA256 signed sessions, CSRF, OAuth 2.0 PKCE, `$app->use` middleware, granular RBAC (`Lyn::Auth->can` delegation) |
| **Admin Console & RBAC** | `Lyn::Admin`, `Lyn::Permissions` | Built-in `/_lyn/admin` (9 typed renderers, CSV Import/Export, Login + Localhost Admin Picker, SVG-only icons, fixed 9-guide Docs dock, Access Control tab) & Permission Objects (`<div permission="key">`, `isAllowed`/`is_allowed`, Roles & User Groups) |
| **Realtime & Mesh** | `LiveHub`, `Events`, `Service` | Multiplexed ETag 304 + SSE `live()`, Domain Events, HMAC-signed microservice RPCs & `--split` |
| **DX & Frameworks** | `HMR`, `Studio`, `Lsp`, `AppTester`, PSGI | State-preserving `.lynp` HMR, CSS hot-swap & compile-error overlay (dev-only), Unified Lyn Studio (`/_lyn/studio`) with account impersonation and topbar `Admin` link, LSP 3.17, `AppTester`, native PSGI 1.1, Mojolicious & Dancer2 helpers |

## Application Admin Console (`/_lyn/admin`) & Granular RBAC

Lyn Perl ships a zero-dependency **Application Admin Console** at `/_lyn/admin` that runs in both development and production alongside a **Granular RBAC** engine:

- **9 typed renderers**: `stats`, `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, and `custom` — auto-discovered by convention or configured with `admin(...)` and `Lyn::Admin->register(...)`.
- **CSV Import & Export**: drag-and-drop CSV upload, Paste CSV preview, Download Template CSV, and paired Export/Import toolbars.
- **Built-in Login & Localhost Admin Picker**: rate-limited login (`/_lyn/admin/login`), HMAC-signed `HttpOnly` sessions, fail-closed production enforcement, and one-click localhost dev sign-in for admin-role accounts.
- **SVG-only UI & Built-in Docs**: 23 crisp SVG icons (zero emojis), a fixed bottom 9-guide `Documentation` dock on every tab, and contextual `Tab Docs` panels.
- **Access Control tab & Permission Objects**: declare permissions directly in `.lynp` JSX (`<div permission="tasks.delete">`, `<BillingPanel permission="billing.view" />`), on components/endpoints (`permission('analytics.view')`), or in code (`isAllowed('tasks.create')` / `is_allowed('tasks.create')`), then assign them to **Roles** and **User Groups** in `/_lyn/admin#rbac`.

See the full [Admin Console (`/_lyn/admin`) & Granular RBAC](docs/admin.md) guide.

## Documentation

> Online docs: [lynjsx.com/perl/docs](https://lynjsx.com/perl/docs) · AI / LLM reference: [llms.txt](llms.txt)

### Getting Started
- [Getting Started, Config & `.env`](docs/getting-started.md)
- [Project Structure & lyn.json](docs/project-structure.md)
- [Common Snippets & Cookbook](docs/snippets.md)
- [CLI Commands & Scaffolding](docs/cli.md)

### Frontend & UI
- [Components, State, `call()` & Drag-and-Drop](docs/components.md)
- [Pages, Layouts, Dynamic Routes & SPA Nav](docs/pages.md)
- [Shared Context, Reactive `Page` & `z_index`](docs/context.md)
- [Perl Functions in the Browser (`__pe.pl`)](docs/browser-stdlib.md)
- [Shareable UI Kit: DataTable, Pagination, VirtualList & CrudPanel](docs/ui-kit.md)
- [Generate a CRUD Page (`lynp make:crud`)](docs/crud-generator.md)

### Backend & Data
- [JSON Endpoints, Validation & Middleware](docs/endpoints.md)
- [Database, Query Builder, Models & Migrations](docs/database.md)
- [Cache & Zero-Dep Redis Driver](docs/cache.md)
- [File Uploads, Local Disk & S3/R2 Storage](docs/uploads-and-storage.md)
- [Mailer & Component HTML Emails](docs/mail.md)
- [Auth, Signed Sessions, CSRF & OAuth 2.0](docs/auth-and-middleware.md)
- [Admin Console (/_lyn/admin) & Granular RBAC](docs/admin.md)

### Realtime & Scale
- [Realtime `live()` Subscriptions & LiveHub](docs/live.md)
- [Durable Job Queue, Live `job_progress()` & Cron Scheduler](docs/queue-and-schedule.md)
- [Microservices (`--split`), PSGI, Mojolicious & Dancer2](docs/microservices.md)

### Security
- [Security Model & Production Checklist](docs/security.md)

### Developer Experience
- [Lyn Studio, HMR, LSP 3.17 & `AppTester`](docs/studio-lsp-testing.md)
