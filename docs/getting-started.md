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
# lyn-perl v0.13.0 (Perl v5.34.1)
```

## Create & Run Your First App

```bash
lynp new my-app
cd my-app
lynp serve
```

Open:
- **App**: `http://127.0.0.1:8080/` (live **state-preserving HMR**, CSS hot-swap, and compile-error overlay enabled automatically in dev — see [Hot Module Replacement](studio-lsp-testing.md#hot-module-replacement-hmr))
- **Lyn Studio**: `http://127.0.0.1:8080/_lyn/studio`
- **Lyn Admin**: `http://127.0.0.1:8080/_lyn/admin`

Edit any `.lynp` page or component under `ui/` to hot-swap markup and handlers while keeping island `state()` and scroll position intact, or edit `public/style.css` to reload styles without touching DOM state. In production (`LYN_ENV=production` or `dev => 0`), HMR is disabled completely (`/_lyn/hmr` returns `404`, no `<meta name="lyn-hmr">` or `hmr.js` is emitted, and static MPA pages ship 0 bytes of JS).

## Environment Variables & `.env`

The `app/boot.pl` that `lynp new` writes loads `.env` with `Lyn::Env` — zero CPAN `Dotenv` module needed:

```perl
# app/boot.pl
use File::Basename qw(dirname);
use Lyn::Env;
Lyn::Env->load(dirname(dirname(__FILE__)) . '/.env');   # the .env next to lyn.json

my $port    = Lyn::Env->int('PORT', 8080);
my $debug   = Lyn::Env->bool('LYN_DEBUG', 0);
my $secret  = Lyn::Env->require_key('LYN_APP_SECRET');
my $db_path = Lyn::Env->get('DB_PATH', 'database/app.sqlite');
```

No `.env` is fine (a server may set the variables itself). One that can't be read stops the app.

Example `.env`:

```dotenv
# LYN_ENV=production          # on the server: no dev errors, HMR or Studio
PORT=8080
LYN_APP_SECRET=change-me-to-48-random-bytes-from-openssl-rand   # required in production (>= 32 bytes): openssl rand -hex 48
DB_PATH=database/app.sqlite
REDIS_HOST=127.0.0.1
REDIS_PORT=6379
S3_BUCKET=my-assets
S3_REGION=auto
S3_ENDPOINT=https://account-id.r2.cloudflarestorage.com
S3_ACCESS_KEY=your-access-key
S3_SECRET_KEY=your-secret-key
```

> **Security**: Never commit `.env` to Git. Keys matching `SECRET`, `TOKEN`, `PASSWORD`, `KEY`, `AUTH`, `DSN`, or `DATABASE_URL` have the middle of their value hidden inside **Lyn Studio → Overview → Environment** (**Unmask** and **Copy** fetch the full value of one loaded from a `.env` file).

## Project Layout

`lynp new` writes the layout every Lyn port uses:

```text
my-app/
├── lyn.json              # The project's settings: name, folders, database, port
├── .env                  # APP_ENV, APP_KEY (random), DB settings (gitignored)
├── app.psgi              # PSGI 1.1 entrypoint (lynp serve / Starman / Gazelle / plackup)
├── app/
│   └── boot.pl           # Runs once at startup (Env, Db, Cache, Queue, Schedule); your modules live here too
├── ui/
│   ├── pages/
│   │   ├── layout.lynp   # Persistent SPA layout (<lyn-slot>)
│   │   └── index.lynp    # GET /   (about.lynp is /about, users/[id].lynp is /users/:id)
│   └── components/
│       └── Counter.lynp
├── public/
│   └── style.css
└── database/
    └── migrations/       # `lynp make:migration`, `lynp migrate`; app.sqlite is created on first use
```

[Project structure and lyn.json](project-structure.md) describes each folder and every key, and how a project made
before this layout keeps working.

Lyn runs `app/boot.pl` once at startup (and `lynp check` runs it too, so a `.lynp` file that needs what it sets up compiles there). The `app/` directory is on `@INC`, so `use MyApp::Pricing;` in a `.lynp` file or in `app/boot.pl` loads `app/MyApp/Pricing.pm`. So is `lib/`, where projects made before this layout have their modules.

`lynp serve` runs the app's `app.psgi` (the file production servers run), so the middleware you add there works in
development too. In development, edits to `.lynp` files, `lyn.json`, `app/boot.pl` and the modules in `app/` and `lib/` are picked up
on the next request (restart after a change in `.env`): a changed module is loaded again, a changed `app/boot.pl` runs again, and every `.lynp` file is
compiled again against them.

## What to Read Next

| You want to... | Read |
| --- | --- |
| A working database admin page in five minutes | [Generate a CRUD Page (`lynp make:crud`)](crud-generator.md) |
| Ready-made tables, paging and lists | [Shareable UI Kit](ui-kit.md) |
| Know what each folder and each key of `lyn.json` is for | [Project structure and lyn.json](project-structure.md) |
| Understand components, `state()` and click handlers | [Components, State & `call()`](components.md) |
| Add routes, layouts and URL parameters | [Pages, Layouts & SPA Navigation](pages.md) |
| Store data | [Database, Query Builder & Migrations](database.md) |
| Validate input and return JSON | [JSON Endpoints & Validation](endpoints.md) |
| Copy-paste common patterns | [Common Snippets & Cookbook](snippets.md) |
