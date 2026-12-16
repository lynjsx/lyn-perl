# Lyn Perl (`.lynp`)

> **Zero-CPAN-dependency full-stack JSX-in-Perl framework (`v0.5.0`)** — part of the [LynJSX](https://lynjsx.com) family alongside **Lyn PHP** (`.lyn`), **Lyn Rails** (`.lynr`), and **Lyn Go** (`.lyng`).

Write server-rendered HTML, reactive browser islands, HTML5 Drag-and-Drop, realtime `live()` subscriptions, durable job queues with live progress, SQLite/DBI queries, S3/R2 uploads, and component HTML emails **directly in modern Perl 5.34+ subroutines** — with **0 CPAN runtime dependencies** and **0 bytes of JS** on static pages.

```perl
# ui/pages/index.lynp
sub save_note($text) {
    my $clean = validate({ text => $text }, { text => 'required|min:2|max:140' });
    return Note->create({ body => $clean->{text} });
}

sub Notes() {
    my $notes = live('notes', Note->all);
    my $draft = state('');
    Page->title("Notes (" . scalar(@{$notes}) . ")");

    return (
        <section>
            <input value={$draft} onInput={sub ($e) { $draft = $e->target->value; }} />
            <button onClick={sub { $notes = save_note($draft); $draft = ''; }}>Add</button>
            <ul>{map { <li>{$_->{body}}</li> } @{$notes}}</ul>
        </section>
    );
}
```

## Full-Stack Batteries (0 CPAN Runtime Dependencies)

| Layer | Built-in Module | Highlights |
| --- | --- | --- |
| **UI & Islands** | `Compiler` + `BrowserRuntime` | Inline JSX in Perl 5.34+, 0 B JS when static, zero `async`/`await`, tree-shaken `__pe.pl`, HTML5 DnD, reactive `Page->*`, `z_index` |
| **UI Kit** | `Lyn::Ui::UiKit` | Pre-built `DataTable`, `Pagination`, `VirtualList` & `CrudPanel` (`lynp ui:add`), shareable `.lyn-ui.json` bundles (`ui:export` / `ui:install`) |
| **CRUD Generator** | `Lyn::Ui::Scaffold` | `lynp make:crud Task` writes a database-backed admin page: SQL search/sort/paging, typed validated form, delete confirmation, `--virtual`, `--auth` |
| **Config & `.env`** | `Lyn::Env` | Zero-dep `.env` loader (`Env->load`, `Env->get`, `Env->int`, `Env->bool`, `Env->require_key`) |
| **Database & ORM** | `Lyn::Db` | Lazy `Db->register`, opt-in WAL SQLite3 + pluggable `DBI` (`$dbh`), fluent `Query`, `Model` with `live_channel`, `Migrator` |
| **Cache & Redis** | `Lyn::Cache` | `MemoryStore`, `FileStore`, and pure-Perl `IO::Socket::INET` RESP2 `RedisStore` (`remember`, `increment`, TTL) |
| **Durable Queue** | `Lyn::Queue` | Retries + exponential backoff, dead-letter jobs, live `$job->progress($pct, $msg)` → `live("job:$id", job_progress($id))` |
| **Cron Scheduler** | `Lyn::Schedule` | 5-field cron matcher (`every_minute`, `hourly`, `daily_at`, `weekly`, `lynp schedule:run`) |
| **Storage & S3/R2** | `Lyn::Storage` | `LocalDisk` + pure-Perl `Digest::SHA` / `HTTP::Tiny` AWS Signature V4 `S3Disk` (`put`, `get`, `delete_key`, `signed_url`) |
| **Mailer** | `Lyn::Mail` | Component HTML emails (`deliver_component`), `ArrayDriver`, `LogDriver`, pure-Perl `SmtpDriver` |
| **Auth & Security** | `Lyn::Auth` | Pure-Perl PBKDF2-HMAC-SHA256 passwords, HMAC-SHA256 signed sessions, CSRF, OAuth 2.0 PKCE, `$app->use` middleware |
| **Realtime & Mesh** | `LiveHub`, `Events`, `Service` | Multiplexed ETag 304 + SSE `live()`, Domain Events, HMAC-signed microservice RPCs & `--split` |
| **DX & Frameworks** | `Studio`, `Lsp`, `AppTester`, PSGI | Unified Lyn Studio (`/_lyn/studio`), LSP 3.17, `AppTester`, native PSGI 1.1, Mojolicious & Dancer2 helpers |

## Documentation

### Getting Started
- [Getting Started, Config & `.env`](docs/getting-started.md)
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

### Realtime & Scale
- [Realtime `live()` Subscriptions & LiveHub](docs/live.md)
- [Durable Job Queue, Live `job_progress()` & Cron Scheduler](docs/queue-and-schedule.md)
- [Microservices (`--split`), PSGI, Mojolicious & Dancer2](docs/microservices.md)

### Security
- [Security Model & Production Checklist](docs/security.md)

### Developer Experience
- [Lyn Studio, LSP 3.17 & `AppTester`](docs/studio-lsp-testing.md)
