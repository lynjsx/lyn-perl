# Getting Started with Lyn Perl

Lyn Perl brings full-stack reactive JSX components (`.lynp` files) to modern **Perl 5.34+** with **zero CPAN runtime dependencies** and **zero frontend build tooling**.

## Requirements

- **Perl 5.34 or newer** (macOS built-in Perl 5.34+, Linux distro Perl 5.36/5.38/5.40, or `perlbrew`/`plenv`)
- No CPAN modules required at runtime
- No Node.js, Webpack, or Vite required to develop or deploy

## Installation

Install from source (or CPAN once published):

```bash
perl Makefile.PL
make
make test
make install
```

Or run directly from a clone with `perl -Ilib` / `./bin/lynp`:

```bash
./bin/lynp version
# lyn-perl v0.1.0 (Perl v5.34.1)
```

## Create Your First App

```bash
lynp new hello-lyn
cd hello-lyn
lynp serve --port 8083
```

Open:
- **App**: `http://127.0.0.1:8083/`
- **Lyn Studio**: `http://127.0.0.1:8083/_lyn/studio`

## Project Layout

```text
hello-lyn/
├── lyn.json              # App config (title, navigation: "spa"|"mpa", dev, studio)
├── app.psgi              # PSGI entrypoint for Starman / Gazelle / plackup
├── bootstrap.pl          # Optional Perl startup file (models, DB handles, store)
├── public/
│   └── style.css         # Static assets served automatically
└── ui/
    ├── api/
    │   └── endpoints.lynp # Optional JSON & multipart route(...) handlers
    └── pages/
        ├── layout.lynp    # Persistent SPA layout (<lyn-slot>)
        ├── index.lynp     # GET /
        ├── about.lynp     # GET /about
        ├── not_found.lynp # Custom 404 page
        └── users/
            └── [id].lynp  # GET /users/:id (passes $id prop)
```

## File-Based Routing

Any `.lynp` file under `ui/pages/` becomes an HTTP GET route automatically:

| File path | URL Pattern | Props Passed |
| --- | --- | --- |
| `ui/pages/index.lynp` | `/` | `{}` |
| `ui/pages/about.lynp` | `/about` | `{}` |
| `ui/pages/users/[id].lynp` | `/users/:id` | `$id` |
| `ui/pages/docs/[...slug].lynp` | `/docs/*slug` | `$slug` |

You can also bind an explicit path with the `route()` annotation above any component or endpoint subroutine:

```perl
route('/projects/:slug');
sub ProjectPage($slug = '') {
    return <h1>Project: {$slug}</h1>;
}
```

## Configuration (`lyn.json`)

```json
{
  "title": "My Lyn Perl App",
  "navigation": "spa",
  "dev": true,
  "studio": true,
  "port": 8083,
  "host": "127.0.0.1"
}
```

- Set `"navigation": "spa"` for instant layout-preserving navigation (`<lyn-slot>`), or `"mpa"` for traditional page loads.
- Set `"dev": false` in production to disable filesystem mtime polling and enable immutable caching on `/_lyn/assets/*.js`.
- Add `data-reload` to any `<a>` tag (such as `<a href="/_lyn/studio" data-reload>`) when you want a full browser navigation instead of SPA swap.
