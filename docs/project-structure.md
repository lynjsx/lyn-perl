# Project structure and lyn.json

Every Lyn port (PHP, Go, Python, Ruby, and the rest) uses the same project layout and the same `lyn.json` keys, so a
Lyn app looks the same whatever language runs it. This page is the same in every port; only the code-entry file and what
the language needs besides it change. In lyn-perl the code entry is `app/boot.pl`, and a web server starts `app.psgi`.

## The layout

`lynp new my-app` creates:

```
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_ENV, APP_KEY (random), APP_NAME, DB settings; never committed
├── .gitignore            .env, the cache, database/*.sqlite
├── app.psgi              what Starman, plackup and `lynp serve` run
├── ui/
│   ├── pages/            pages: ui/pages/index.lynp is /, ui/pages/layout.lynp wraps them
│   └── components/       components the pages use
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (created on first use, gitignored)
│   └── migrations/       migrations, run in file-name order
├── app/                  server code: app/boot.pl runs first, app/Shop/Cart.pm is `use Shop::Cart;`
└── t/                    optional: tests, run with `prove -l`
```

Other folders under `ui/` are yours: `ui/api/` for JSON endpoints, `ui/billing/` for a team's feature. Every `.lynp`
and `.lpl` file under a source folder belongs to the project.

## File extensions

A source file ends in `.lynp` or in `.lpl`: `Card.lynp` and `Card.lpl` are the same kind of file. Use the one you
prefer, or both side by side: pages, layouts, endpoints and components find each other whatever they end in. You can
rename files: nothing in them changes, and addresses stay the same (`ui/pages/about.lpl` is still `/about`).

`"extension"` in lyn.json says which one the generators write (`lynp make:crud`, `lynp ui:add`, `lynp ui:install`,
Studio's buttons); `lynp new my-app --ext=lpl` starts an app with it. A component has one file: two files with a `Card`
are an error that names both, and so are two layouts of a folder, two `not_found` pages or two pages with one address
(`about.lynp` and `about.lpl`, or `about.lynp` and `about/index.lynp`). The generators refuse to write over the file that
is there, or with `--force` replace it, whichever extension it has.

Every Lyn port has two extensions: its own `.lyn...` one, and `l` with the language's (`.lpy`, `.lrs`, `.lgo`).

A file that is there already is never overwritten: `lynp new .` in a project adds only what is missing, and names what it
kept.

## lyn.json

```json
{
    "name": "My app",
    "pages": "ui/pages",
    "components": "ui/components",
    "extension": "lynp",
    "public": "public",
    "cache": ".lyn-cache",
    "navigation": "spa",
    "bootstrap": "app/boot.pl",
    "database": "database/app.sqlite",
    "migrations": "database/migrations",
    "port": 8080
}
```

Every key may be left out; the default is used then. `lynp new` writes the ones above so they are easy to find and
change. Paths are relative to the folder lyn.json is in (absolute paths work too).

A key with a wrong value is named once on the command line (or in the web server's log) and its default is used: the
other keys still count. `lynp check` and `lynp cache` fail until it is right. A wrong `sources` or `bootstrap` stops the
app: without its bootstrap it would run without its sign-in and access rules. So do a wrong `service_secret` or
`trusted_proxies`, and a lyn.json that isn't JSON. A wrong `security_headers` or `require_service_signature` leaves the
protection on. Keys Lyn doesn't know are ignored.

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the Admin Console's title (`<name> Admin`) and the title of pages that set none | none (`Lyn Admin`, and pages have `APP_NAME` of `.env`, or the folder's name) |
| `sources` | The source folders, a list: `["ui", "modules/billing"]`. (Ports whose folders have a namespace write `{"ui": "App\\Ui"}`: lyn-perl reads the folders of that too) | `["ui"]` |
| `pages` | The pages folder; `false` for none (`route(...)` endpoints still work) | `pages` in the first source folder |
| `components` | The components folder: where `lynp ui:add`, Studio's UI kit and the generators put components | `components` in the first source folder |
| `extension` | What the generators name source files: `"lynp"` or `"lpl"`. Files of both are always read | `"lynp"` |
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | Compiled files, Studio's request history and the cache's data. Give it a folder of its own: `lynp clear` deletes nothing in one that holds something of the app | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The code every entry point runs first: `.env`, the database, auth, context | `app/boot.pl` if it exists |
| `database` | The default SQLite database: used when the bootstrap connects no database. Opened on the first query | none |
| `migrations` | The migrations folder: `lynp migrate`, `lynp make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lynp serve` listens on unless `--port` is given | `8080` |

`"ssr"` is accepted as another name for `"mpa"`. `.env`'s `DB_DSN` (read by the `app/boot.pl` `lynp new` writes) can
point at another database, such as MySQL or PostgreSQL, through DBI; `database` is the SQLite fallback, and it works with
the `sqlite3` command-line tool alone.

lyn-perl reads some more keys, for security and for servers: `host`, `dev`, `studio`, `studio_remote`, `admin`,
`login_path`, `rpc_path`, `live_path`, `max_body_size`, `max_json_body`, `max_rpc_batch`, `max_live_channels`,
`security_headers`, `hsts`, `trusted_origins`, `trusted_proxies`, `service_secret`, `require_service_signature`. See
[Security](security.md) and [Microservices](microservices.md).

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. A port may keep another case only where its language has
a hard rule that requires it.

**lyn-perl has no such rule** for `.lynp` and `.lpl` files, which Lyn loads itself: pages are lowercase because their names are
addresses (`ui/pages/about.lynp` is `/about`), and a component's file has its component's name
(`ui/components/Card.lynp`). Perl's own rule does apply to the modules in `app/`: `app/Shop/Cart.pm` is `Shop::Cart`.

## Compatibility

Projects made before this layout keep working unchanged. Each old name still in use is named once, in one line:

| Old | Now | The line |
| --- | --- | --- |
| `"title"` in lyn.json | `"name"` | `lyn.json: "title" is now "name"` |
| `"ui"` or `"ui_dir"` in lyn.json | `"sources"` | `lyn.json: "ui" is now "sources"` |
| `"public_dir"`, `"cache_dir"` | `"public"`, `"cache"` | `lyn.json: "public_dir" is now "public"` |
| `bootstrap.pl` | `app/boot.pl` | `bootstrap.pl is now app/boot.pl (the old place still works; "bootstrap": "bootstrap.pl" in lyn.json keeps it)` |

- When both an old and its new key are there, the new one counts, and the line says so. When both files are there,
  `app/boot.pl` runs and `bootstrap.pl` doesn't.
- Modules in `lib/` are still found, after those in `app/`. `lynp make:model` writes to `lib/` in a project that has
  modules there and no `app/`.

`lynp new` only writes the standard layout, into a new or empty folder.

## What `lynp new` writes

`lyn.json` with the keys above, `.env` with a random `APP_KEY`, `.gitignore`, `app.psgi`, `app/boot.pl`,
`ui/pages/layout.lynp` and `ui/pages/index.lynp`, `ui/components/Counter.lynp`, `public/style.css`, and
`database/migrations/`. And, by the starter:

| Starter | Has besides |
| --- | --- |
| `lynp new my-app` | Sign-up, sign-in and sign-out (`/register`, `/login`), `/dashboard` for who is signed in, and the `users` migration |
| `--saas` | The same, and `/projects` and `/settings`: people see and change their own only |
| `--minimal` | Nothing: one page |
| `--api` | JSON endpoints in `ui/api/items.lynp` and their migration, and no pages |

Nobody has an account at first, and none has a password you didn't choose: sign up. Add to the app with `lynp make:page`,
`make:component`, `make:model`, `make:crud` and `lynp ui:add`.

The app's name comes from its folder: `lynp new my-shop` names it "My Shop" in `lyn.json` and `.env`.

## Upgrading an existing project

The layout needs no change. To use the standard one:

1. `mkdir app && git mv bootstrap.pl app/boot.pl`. A path in it that starts from `dirname(__FILE__)` is one folder up now:
   `dirname(dirname(__FILE__))`.
2. In lyn.json, rename `title` to `name`, `ui_dir` to `sources` (a list), `public_dir` to `public`, `cache_dir` to
   `cache`. Add the keys you want: `database`, `migrations`, `components`, `port`.
3. Move the modules of `lib/` to `app/` when you like; both folders work.

Some rules of the development tools became stricter in the version that brought this layout. They matter only if you use what they name:

- **Names of environments.** A name in `LYN_ENV` or `APP_ENV` that Lyn doesn't know, such as `staging` or a misspelled
  `prodution`, counts as production, and the log says so once. It counted as development. If you develop with a name of
  your own, write `local`. Known are `development`, `dev`, `local`, `test`, `testing`, `production` and `prod`.
- **`lynp clear`** (since 0.14.0) deletes nothing, and exits with 1, when the `cache` folder holds something of the app. With
  `"cache": "."` it deleted the app. In a folder that isn't named `.lyn-cache`, files that aren't Lyn's stay.
- **Failed jobs.** `job_progress` and the live channels say `The job failed`, in development too. Studio, `failed_jobs`
  and the log have the reason.
- **CRUD pages that `lynp make:crud` wrote before** send every column of the table to the browser, and show and change
  columns such as `password_hash` and `role`. If yours is for a table that has them, make it again with `--force`, or
  change `SELECT *` in its list function to the columns of the page and take the others out of `$columns` and `@columns`.
  If its ids go beyond 9007199254740991, make it again too: Delete on 9007199254740993 deleted the row 9007199254740992.
- **`<meta name="lyn-permissions">`** is only in pages whose browser code calls `is_allowed`. A script of your own that
  reads it needs a component on that page that asks.
- **Guards say yes with `1`.** The sub you pass as `guard` to `$app->admin(...)` or `$app->studio(...)` lets a request in
  only by returning `1` (or a JSON `true`). A text, a user's hash or an empty list doesn't, so a guard that forgets to
  compare something lets nobody in. Write `sub ($req) { return $req->user && $req->user->{role} eq 'admin' ? 1 : 0 }`.
- **Who is at this computer.** Studio, the Admin Console without a login and its quick sign-in are for requests that
  come from this computer and are addressed to it (`localhost`, `127.0.0.1`). A header that names a visitor elsewhere
  (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `Forwarded`, ...) says that they don't; a proxy on your own
  computer that passes on only your own address is fine now. See [Lyn Studio](studio-lsp-testing.md#who-gets-in).
- **An adapter of your own** that makes `Lyn::Http::Request->new(...)` for another web server must pass the address that
  connected as `remote_addr`. Without one, nobody counts as the developer (it used to be `127.0.0.1`).
- **What `lynp` refuses** (since 0.14.0). A command stops at an option it doesn't know, and at an argument too many: both were
  passed over. In a folder without an app it says so and writes nothing. `lynp new` needs a new or empty folder: it added
  its files to what was there.
- **Pages of `lynp make:crud`** (since 0.14.0) are for who is signed in, and a page for the accounts is for admins. They were
  open to everybody unless `--auth` was given. `--public` opens one. Pages that are there stay as they are.
- **Migrations of `app/boot.pl`** (since 0.14.0). One that calls `Lyn::Db::Migrator->new->migrate(...)` does so when the app
  is served. `lynp migrate`, `migrate:status` and `migrate:rollback` run what they say and no more. New files are named in
  UTC, and always later than the newest one there.
- **A built app is a production app** (since 0.14.0) where neither `LYN_ENV` nor `APP_ENV` says otherwise, also in `.env`:
  `lynp build` (or `cache`) was run for a server. `lynp serve` stays for developing; `lynp clear` undoes it.
- **Signed-out visitors** (since 0.14.0) of a page with `auth()` go to the app's page at `/login`, if it has one, also without a
  `login_path`. A page without a title has the app's or the folder's name, no longer `Lyn Perl App`.
- **Roles must exist.** `Lyn::Permissions->set_group_roles`, `set_user_roles`, `create_user_group` and
  `update_user_group` die with `Role #7 not found.` for the id of a role that doesn't exist.
- **The console's own names.** With a password from `.env` the Admin Console answers to `localhost`, to IP addresses and
  to the names in `LYN_ADMIN_HOSTS` (or `allowed_hosts`). In production one of them must name your site, as before; in
  development too, once you open the console at a name such as `myapp.test`.
- **Console sessions end once.** Who was signed in to the Admin Console before the upgrade signs in again: a session
  now ends when its account changes role, loses it or gets another password.
- **`.env` can make an app a production app, not the other way round.** `APP_ENV=production` in `.env` counts wherever
  the process itself doesn't say otherwise. `APP_ENV=development` there doesn't switch production off on a server whose
  own environment says `production` or `deployment`.
- **Letters in `.env`.** A value with `é` or `я` is UTF-8 bytes in `%ENV` (what programs you start expect) and text from
  `Lyn::Env->get`.
- **Signing in to the Admin Console no longer signs you in to the app.** It did, for every request of that browser. An
  item of the console still gets the console's user ([how](admin.md#who-gets-in)).
- **Redirects.** `Page->redirect` and `Lyn::Http::Response->redirect` refuse an address with a space in front, and one
  with a control character also with `allow_external => 1`. Trim a target that comes from a form.
- **Roles and groups.** `Lyn::Permissions->set_role_permissions`, `set_group_roles`, `set_group_members` and the
  `update_*` functions die for a role or group that doesn't exist (`Role #7 not found.`). Rows that name a role that is
  gone give nothing, also when a new role gets its id. The tables are made with the first change, not when the
  console's tab is opened.
- **The scheduler.** A task that dies no longer ends the run: the others of that minute run, and `lynp schedule:run`
  ends with `1`. Weekday `7` is Sunday (it never matched). An expression that can't be read (`MON`, `61 * * * *`, `5/15`)
  is reported when it is registered, and `lynp schedule:run` ends with `1`. So is a time that is none: `daily_at('x', 'noon', ...)`
  ran at midnight and `weekly(..., day => 'monday')` on Sundays. With both a day of the month and a weekday, a task runs on
  the days that fit either, as in cron (`0 0 1 * 1`: the 1st and every Monday); before, only on days that fit both.
- **Queued mail.** Attachments arrive as they are; before, bytes beyond ASCII in `content` were changed on the way through a
  queue in files. A file given by `path` keeps its name and is read when `deliver` is called. Mails queued by the old version
  are still sent.
- **`Cc` and `Bcc` of a mail are sent.** The SMTP driver left these headers out without a word; now it sends the mail to
  who is in them too.
- **One file for one address.** Two pages with one address (`about.lynp` and `about/index.lynp`, or `users/[id].lynp` and
  `users/[name].lynp`) are an error now; before, one of them never showed. So are two layouts of a folder. A file that ends
  in `.lpl` in a source folder is a source file.
- **What a visitor typed early stays.** Text typed or a box ticked in an `<input>` or `<textarea>` before the page's
  JavaScript ran is no longer put back, in markup that the browser renders again ([lists and forms](components.md)).
- **`<textarea value={...}>`** is written with its value as text, so it shows without JavaScript as well.
- **The Admin Console with a database that is down** lets nobody in: pages answer `403`, its API `503`, and the server's log
  has the reason. (Whether there are accounts to sign in with is a question to the database.) Before, it could open
  without a login. `authenticate`, `LYN_ADMIN_PASSWORD` and a `guard` that asks for no permission don't need the accounts.
- **Permissions with a database that is down.** `Lyn::Auth->allows`, `can` and the functions of `Lyn::Permissions` die when
  the tables can't be read, so the request is an error; before, they answered as if there were no roles. Tables that
  don't exist yet still mean "no roles".
- **Sign-in attempts at the console** are limited to 20 in 5 minutes per account (30 in 15 minutes before).
- **Another id column.** With `Lyn::Auth->configure(id_column => 'uid')`, a user whose `uid` is empty has no roles; before,
  a column `id` stood in for it.
- **Studio's address for sending an event** is `POST /_lyn/studio/api/live/send` with `{"channel": "orders", "payload": "{\"id\": 1}"}`
  (the payload is JSON text). `api/live/notify` is gone.
- **Kept while you develop.** With Studio on, the last 50 mails and each task's last run stay for a day in
  `.lyn-cache/studio`; in production nothing does ([what is kept](studio-lsp-testing.md#activity)).
- **Details of errors stay on your computer.** In development too, the text of an unexpected error goes only to a
  browser or program on the developer's own computer. Somebody who opens the development server from elsewhere (a phone,
  a tunnel) gets `Something went wrong` or `Internal server error`. On your computer the page shows the code around the
  line, JSON has `exception`, `file` and `line` beside `error`, and each such error is a line in the terminal as well.
- **`.env` that can't be read** stops the app at start with `Could not read the env file ...`. It started without the
  settings before. No `.env` at all is still fine.
- **`Lyn::Cache->flush` with Redis** deletes the keys that start with the store's `prefix`. It did nothing before. A
  store without a prefix can't be flushed: that dies, because it would empty the whole Redis database.
- **Live events have larger ids.** An event's id starts from the clock (milliseconds), so a page that was open while the
  server restarted hears the next event. Don't expect the first event to be number 1.
- **Letters in headers.** `Location` goes out with characters outside ASCII percent-encoded (`/café` is `/caf%C3%A9`), other
  headers as UTF-8.
- **A handler must be a sub.** `onclick={save()}` or `onclick={42}` is a compile error now. It compiled before,
  into a script that did nothing or that no browser could read, which stopped the page's other handlers too. Write `onclick={sub { ... }}`, or a variable that holds a sub.
- **`<select value={...}>`** marks the matching `<option>` as `selected` in the server's HTML, and no longer writes a `value`
  attribute on the `<select>`, which browsers ignore.
- **A queue folder that exists and can't be read** is an error instead of an empty queue. A job that couldn't be saved is no
  longer counted as waiting (`dispatch` dies for it, as before).
- **Studio's API** has the fields of the pages all Lyn ports share. A script that reads it needs a look: `queue.completed`,
  the `ok` of `api/diagnostics` and `GET api/ui` are gone.
- **`lynp serve` listens on port 8080** unless `--port` or the key `port` says otherwise. It was 8083: put `"port": 8083` in
  lyn.json to keep it.
