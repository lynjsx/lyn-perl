# Getting Started, Config & `.env`

Lyn Perl brings full-stack reactive JSX components (`.lynp` files) to modern **Perl 5.34+** with **zero CPAN runtime dependencies** and **zero frontend build tooling**.

## Requirements

- **Perl 5.34 or newer** (macOS built-in Perl 5.34+, Linux distro Perl 5.36/5.38/5.40, `perlbrew`, or `plenv`)
- Zero CPAN runtime dependencies (core modules only)
- No Node.js, Webpack, or Vite required to develop or deploy

## Installation

```bash
perl Makefile.PL
make
make test
make install
```

Check your installation:

```bash
lynp version
# lyn-perl v0.11.2 (Perl v5.34.1)
```

## Create & Run Your First App

```bash
lynp new my-app
cd my-app
lynp serve --port 8083
```

Open:
- **App**: `http://127.0.0.1:8083/` (live **state-preserving HMR**, CSS hot-swap, and compile-error overlay enabled automatically in dev — see [Hot Module Replacement](studio-lsp-testing.md#hot-module-replacement-hmr))
- **Lyn Studio**: `http://127.0.0.1:8083/_lyn/studio`
- **Lyn Admin**: `http://127.0.0.1:8083/_lyn/admin`

In VS Code, the options of **Run and Debug** start the app and stop at breakpoints in `.lynp` files: see
[Debug in VS Code](cli.md#debug-in-vs-code).

Edit any `.lynp` page or component under `ui/` to hot-swap markup and handlers while keeping island `state()` and scroll position intact, or edit `public/style.css` to reload styles without touching DOM state. In production (`LYN_ENV=production` or `dev => 0`), HMR is disabled completely (`/_lyn/hmr` returns `404`, no `<meta name="lyn-hmr">` or `hmr.js` is emitted, and static MPA pages ship 0 bytes of JS).

## Environment Variables & `.env`

Load `.env` files in `bootstrap.pl` with `Lyn::Env` — zero CPAN `Dotenv` module needed:

```perl
# bootstrap.pl
use File::Basename qw(dirname);
use Lyn::Env;
Lyn::Env->load(dirname(__FILE__) . '/.env');   # the .env next to bootstrap.pl

my $port    = Lyn::Env->int('PORT', 8083);
my $debug   = Lyn::Env->bool('LYN_DEBUG', 0);
my $secret  = Lyn::Env->require_key('LYN_APP_SECRET');
my $db_path = Lyn::Env->get('DB_PATH', 'storage/app.sqlite3');
```

Example `.env`:

```dotenv
# LYN_ENV=production          # on the server: no dev errors, HMR or Studio
PORT=8083
LYN_APP_SECRET=change-me-to-48-random-bytes-from-openssl-rand   # required in production (>= 32 bytes): openssl rand -hex 48
DB_PATH=storage/app.sqlite3
REDIS_HOST=127.0.0.1
REDIS_PORT=6379
S3_BUCKET=my-assets
S3_REGION=auto
S3_ENDPOINT=https://account-id.r2.cloudflarestorage.com
S3_ACCESS_KEY=your-access-key
S3_SECRET_KEY=your-secret-key
```

> **Security**: Never commit `.env` to Git. Keys matching `SECRET`, `TOKEN`, `PASSWORD`, `KEY`, `AUTH`, `DSN`, or `DATABASE_URL` are automatically redacted inside **Lyn Studio → Overview → Environment**.

## Project Layout

```text
my-app/
├── .env                  # Local environment variables (gitignored)
├── lyn.json              # App config (title, navigation, dev, studio)
├── app.psgi              # PSGI 1.1 entrypoint (Starman / Gazelle / plackup)
├── bootstrap.pl          # Startup hook (Env, Db, Cache, Queue, Schedule)
├── public/
│   └── style.css
└── ui/
    ├── api/
    │   └── endpoints.lynp
    └── pages/
        ├── layout.lynp   # Persistent SPA layout (<lyn-slot>)
        ├── index.lynp    # GET /
        ├── about.lynp    # GET /about
        └── users/[id].lynp
```

`lynp new` doesn't create `bootstrap.pl`. Add it yourself when you need a database, `.env` loading or queues: Lyn runs it once at startup (and `lynp check` runs it too, so a `.lynp` file that needs what it sets up compiles there). The app's `lib/` directory is on `@INC`, so `use MyApp::Pricing;` in a `.lynp` file or in `bootstrap.pl` loads `lib/MyApp/Pricing.pm`.

`lynp serve` runs the app's `app.psgi` (the file production servers run), so the middleware you add there works in
development too. In development, edits to `.lynp` files, `lyn.json`, `bootstrap.pl` and `lib/**/*.pm` are picked up
on the next request: a changed module is loaded again, a changed `bootstrap.pl` runs again, and every `.lynp` file is
compiled again against them.

## What to Read Next

| You want to... | Read |
| --- | --- |
| A working database admin page in five minutes | [Generate a CRUD Page (`lynp make:crud`)](crud-generator.md) |
| Ready-made tables, paging and lists | [Shareable UI Kit](ui-kit.md) |
| Understand components, `state()` and click handlers | [Components, State & `call()`](components.md) |
| Add routes, layouts and URL parameters | [Pages, Layouts & SPA Navigation](pages.md) |
| Store data | [Database, Query Builder & Migrations](database.md) |
| Validate input and return JSON | [JSON Endpoints & Validation](endpoints.md) |
| Copy-paste common patterns | [Common Snippets & Cookbook](snippets.md) |
