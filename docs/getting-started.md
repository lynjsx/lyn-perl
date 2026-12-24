# Getting Started, Config & `.env`

Lyn Perl brings full-stack reactive JSX components (`.lynp` files) to modern **Perl 5.34+** with **zero CPAN runtime dependencies** and **zero frontend build tooling**.

## Requirements

- **Perl 5.34 or newer** (macOS built-in Perl 5.34+, Linux distro Perl 5.36/5.38/5.40, `perlbrew`, or `plenv`)
- **The `sqlite3` command-line tool**: the apps that `lynp new` makes keep their data in SQLite. (An app that connects another
  database through DBI does without)
- `make` and `git`, to install Lyn
- Zero CPAN runtime dependencies (core modules only)
- No Node.js, Webpack, or Vite required to develop or deploy

```bash
sudo apt install perl make git sqlite3     # Ubuntu, Debian
brew install perl sqlite                   # macOS (make and git come with Xcode's tools: xcode-select --install)
```

## Installation

```bash
git clone https://github.com/lynjsx/lyn-perl.git
cd lyn-perl
perl Makefile.PL
make
sudo make install
cd ..
```

`make test` runs Lyn's own tests, if you want them. Without `sudo` there are two ways:

- use the clone: `mkdir -p ~/.local/bin && ln -s "$PWD/bin/lynp" ~/.local/bin/lynp` (in `lyn-perl`, with `~/.local/bin` on your `PATH`);
- install into a folder of yours: `perl Makefile.PL INSTALL_BASE=~/perl5 && make install`, with `~/perl5/bin` on your `PATH`.
  A server that runs `app.psgi` itself (Starman, plackup) then needs `export PERL5LIB=~/perl5/lib/perl5`.

Check your installation:

```bash
lynp version
# lyn-perl v0.14.0 (Perl v5.34.1)
```

## Create & Run Your First App

```bash
lynp new my-app
cd my-app
lynp migrate
lynp serve
```

`lynp new` prints these steps too. The app has sign-up (`/register`), sign-in (`/login`), sign-out and a `/dashboard`. Other
starters: `--minimal` (one page), `--api` (JSON endpoints and no pages) and `--saas` (also `/projects`, where people see and
change their own only, and `/settings`).

Open:
- **App**: `http://127.0.0.1:8080/` (live **state-preserving HMR**, CSS hot-swap, and compile-error overlay enabled automatically in dev — see [Hot Module Replacement](studio-lsp-testing.md#hot-module-replacement-hmr))
- **Lyn Studio**: `http://127.0.0.1:8080/_lyn/studio`
- **Lyn Admin**: `http://127.0.0.1:8080/_lyn/admin`

Edit any `.lynp` page or component under `ui/` to hot-swap markup and handlers while keeping island `state()` and scroll position intact, or edit `public/style.css` to reload styles without touching DOM state. In production (`LYN_ENV=production` or `dev => 0`), HMR is disabled completely (`/_lyn/hmr` returns `404`, no `<meta name="lyn-hmr">` or `hmr.js` is emitted, and static MPA pages ship 0 bytes of JS).

## Your First Page

This page keeps notes, and every open browser sees a new one. Make its model and table:

```bash
lynp make:model Note --migration
lynp migrate
```

and write it over `ui/pages/index.lynp`:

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

`save_note` runs on the server; the button calls it as if it were next to it. [Components, state and handlers](components.md)
goes on from here, and `lynp make:crud Product --fields=name:string,price:float` writes a whole page for a table, with the
[migration](database.md) and a form.

## Environment Variables & `.env`

The `app/boot.pl` that `lynp new` writes loads `.env` with `Lyn::Env` — zero CPAN `Dotenv` module needed:

```perl
# app/boot.pl
use File::Basename qw(dirname);
use Lyn::Env;
Lyn::Env->load(dirname(dirname(__FILE__)) . '/.env');   # the .env next to lyn.json

my $port    = Lyn::Env->int('PORT', 8080);
my $debug   = Lyn::Env->bool('LYN_DEBUG', 0);
my $key     = Lyn::Env->require_key('APP_KEY');          # what signs sessions: Lyn::Auth->secret($key)
my $db_path = Lyn::Env->get('DB_PATH', 'database/app.sqlite');
```

No `.env` is fine (a server may set the variables itself). One that can't be read stops the app.

Example `.env`:

```dotenv
APP_ENV=development          # production on the server: no dev errors, HMR or Studio
APP_KEY=change-me-to-32-random-bytes-from-openssl-rand   # `lynp new` writes one; a server needs its own: openssl rand -hex 32
PORT=8080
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
├── .env                  # APP_NAME, APP_ENV, APP_KEY (random), DB settings (gitignored, mode 0600)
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
