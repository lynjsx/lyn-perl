# Lyn Admin Console (`/_lyn/admin`) & Granular RBAC

**Lyn Admin** is a built-in, zero-dependency application admin console served at `/_lyn/admin`. It shares the exact dark/light theme, SVG-only iconography, and ergonomics of [Lyn Studio](studio-lsp-testing.md), while focusing on **your application's own admin endpoints, REST APIs, CSV imports, RPC functions, and granular RBAC permissions** — grouped into top-level tabs and rendered automatically according to each item's declared type.

Unlike Lyn Studio (which is strictly development-only), **Lyn Admin works in both development and production** with built-in authentication, rate-limited login, signed session cookies, CSRF verification, and per-item RBAC.

```bash
lynp serve
# App:           http://127.0.0.1:8080
# Lyn Studio UI: http://127.0.0.1:8080/_lyn/studio
# Lyn Admin UI:  http://127.0.0.1:8080/_lyn/admin
```

---

## Built-in Interactive Documentation (Available in Every Tab)

Full interactive documentation is built right into `/_lyn/admin` and accessible from every screen:

- **Topbar `Docs` tab** (`/_lyn/admin#docs/quickstart`) — opens the searchable 9-guide reference covering Quickstart & Architecture, Discovery & Live Inspector, `admin(...)` & Perl API Reference, Groups/Tabs & interactive click-to-copy 23-icon SVG Gallery, Panel Types & Return Shapes (with live semantic badge preview), Forms/Fields & Validation, CSV Import & Export, Permissions & RBAC, and Login/Auth/Troubleshooting.
- **Fixed bottom `Documentation` dock on every tab** — keeps the `Documentation` label pinned at the bottom of the left sidebar with all 9 Docs sub-tabs right below it across Overview, Group tabs, Access Control, and Docs.
- **Contextual `Tab Docs` button in every Group Tab** — click **Tab Docs** in any group tab header (or the compact **Tab Docs** pill in the sidebar `Documentation` header) to expand an inline guide showing that tab's `Lyn::Admin->group(...)` snippet, live discovery breakdown of every panel inside that tab, quick links to matching panel-type docs, and copyable `.lynp` boilerplate targeting that exact group.

---

## 1. Quickstart: Annotate Endpoints & RPCs with `admin(...)`

Attach `admin(...)` (or `# @[Admin(...)]`) above any `route(...)` endpoint, public RPC server function, or admin-only plain `sub` inside a `.lynp` file:

```perl
# ui/api/admin.lynp

# 1. KPI Stats card (auto-loads on tab open)
admin(group => 'Dashboard', type => 'stats', title => 'Workspace KPIs', order => 1);
route('/api/admin/kpis', methods => ['GET']);
sub admin_kpis() {
    return {
        healthy      => JSON::PP::true,
        users        => Lyn::Db->table('users')->count,
        open_tickets => Lyn::Db->table('tickets')->where('status', 'open')->count,
    };
}

# 2. Searchable, sortable, CSV-exportable table (auto-links to group Import CSV)
admin(
    group   => 'Users',
    type    => 'table',
    title   => 'All Users',
    order   => 1,
    columns => ['id', 'name', 'email', 'role'],
    fields  => {
        role => { type => 'select', options => ['', 'admin', 'lead', 'member'] },
    },
);
route('/api/admin/users', methods => ['GET']);
sub list_admin_users($role = '') {
    my $q = Lyn::Db->table('users');
    $q = $q->where('role', $role) if length($role // '');
    return { items => $q->get };
}

# 3. Auto-generated typed form (admin-only RPC — never exposed on public /_lyn/rpc!)
admin(
    group        => 'Users',
    type         => 'form',
    title        => 'Create User',
    order        => 2,
    submit_label => 'Create Account',
    fields       => {
        email => { type => 'email', placeholder => 'ada@example.com' },
        role  => { type => 'select', options => ['member', 'lead', 'admin'] },
    },
);
auth('admin');
sub create_admin_user($name, $email, $role = 'member') {
    validate(
        { name => $name, email => $email },
        { name => 'required|min:2', email => 'required|email' },
    );
    my $id = Lyn::Db->table('users')->insert({ name => $name, email => lc($email), role => $role });
    return { id => $id, name => $name, email => lc($email), role => $role };
}

# 4. Bulk CSV Import (file dropzone + Paste CSV + live preview + Download Template CSV)
admin(
    group        => 'Users',
    type         => 'import',
    title        => 'Import Users CSV',
    icon         => 'upload',
    order        => 3,
    columns      => ['name', 'email', 'role'],
    submit_label => 'Import Users',
    fields       => {
        file    => { type => 'file', label => 'Users CSV File' },
        dry_run => { type => 'checkbox', label => 'Dry run (validate only)' },
    },
);
auth('admin');
route('/api/admin/users/import', methods => ['POST']);
sub import_admin_users($file, $dry_run = 0) {
    my $csv = ref($file) && $file->can('bytes') ? $file->bytes : "$file";
    # Parse CSV rows and return summary:
    return {
        dry_run    => $dry_run ? JSON::PP::true : JSON::PP::false,
        total_rows => 2,
        imported   => 2,
        skipped    => 0,
        created    => [],
        errors     => [],
    };
}

# 5. Destructive operational action with inline confirmation bar
admin(
    group        => 'Maintenance',
    type         => 'action',
    title        => 'Prune Expired Sessions',
    confirm      => 'Remove expired sessions now?',
    danger       => 1,
    submit_label => 'Run Prune',
);
auth('admin');
sub prune_sessions($older_than_days = 30) {
    return { pruned => 0, older_than_days => int($older_than_days) };
}
```

---

## 2. How Discovery & Smart Inference Work

### 4 Ways Endpoints & RPCs Appear in `/_lyn/admin`

| Source | Item ID Prefix | Transport | How to Declare | Publicly Exposed? |
|---|---|---|---|---|
| **HTTP Endpoints** | `endpoint:METHOD:/path` | Direct HTTP `GET`/`POST`/`PUT`/`PATCH`/`DELETE` or `multipart/form-data` | Add `admin(...)` alongside `route('/api/...')` in a `.lynp` file | At its `route(...)` URL |
| **Public RPC Functions** | `rpc:fn_name` | `POST /_lyn/rpc` | Add `admin(...)` to a server function called from a browser event handler | Via `/_lyn/rpc` |
| **Admin-Only `.lynp` Functions** | `admin_rpc:fn_name` | `POST /_lyn/admin/api/invoke` | Add `admin(...)` to a plain `.lynp` `sub` with no `route(...)` and no UI callers | **Admin only** (never on `/_lyn/rpc`) |
| **Programmatic Callables** | `registered:id` | `POST /_lyn/admin/api/invoke` | Call `Lyn::Admin->register('id', sub (...) { ... }, ...)` in `app/boot.pl` | **Admin only** |

### Automatic Convention Discovery (`auto_discover => 1`)

Even without an explicit `admin(...)` declaration, any `route(...)` endpoint or public RPC is auto-discovered when **any** of these match:

- Route path equals or starts with `/admin` or `/api/admin`, or contains `/admin/`
- Function name starts with `admin_`, or its file path contains `/admin/`
- Function declares `auth('...admin...')` (any ability containing `admin`)

Plain `.lynp` helper subs without `route(...)` or UI callers are **never** guessed by convention — they only appear when explicitly annotated with `admin(...)`.

Control discovery scope with:
- `admin(hidden => 1)` — exclude a specific route even if its URL starts with `/api/admin/`
- `$app->admin(auto_discover => 0)` — require explicit `admin(...)` declarations only
- `$app->admin(include_all => 1)` — surface every endpoint and public RPC in the project (except `hidden => 1`)

### Metadata Auto-Inference Rules

When properties are omitted on convention-discovered items:

| Property | Inference Rule |
|---|---|
| `group` | First non-placeholder URL segment after skipping leading `api` / `admin` (e.g. `/api/admin/reports/summary` -> **Reports**); fallback **General** |
| `type` | 1) File parameter + `import\|csv\|bulk` (or `import_*`) -> `import`<br>2) `stats\|metrics\|kpi\|summary\|overview\|counts` -> `stats`<br>3) `audit\|log\|logs\|activity\|activities\|events\|feed\|history` -> `log`<br>4) `chart\|breakdown\|series\|trend\|distribution` -> `chart`<br>5) `health\|status\|info\|config\|detail\|inspect\|get_\|show_` -> `detail`<br>6) HTTP `GET` or `list_\|all_\|search_\|find_\|browse_\|fetch_` -> `table`<br>7) HTTP `DELETE` or `delete_\|remove_\|purge_\|prune_\|clear_\|reset_\|flush_\|run_\|trigger_\|dispatch_\|revoke_\|suspend_\|ban_` -> `action`<br>8) Otherwise `form` if it takes parameters, else `action` |
| `danger` & `confirm` | Auto-enabled for HTTP `DELETE` or names matching `delete\|remove\|purge\|prune\|flush\|revoke\|reset\|drop\|destroy\|ban\|suspend` |
| `title` | Humanized function name (e.g. `list_admin_users` -> **List Admin Users**) |
| `description` | First comment line above the function |
| `auto_load` | `1` for `table`, `stats`, `log`, `detail`, `chart` **when no required parameter lacks a default**; `0` for `form`, `action`, `import`, `custom` |
| `ability` | Falls back to the function's `auth('...')` ability if `admin(ability => ...)` is omitted |

---

## 3. `admin(...)` & Perl API Reference

### `admin(...)` Parameters (All 15 Options)

| Parameter | Type | Default | Description |
|---|---|---|---|
| `group` | `string` | `'General'` | Top-level tab name |
| `type` | `string` | `'action'` | One of `table`, `stats`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom` |
| `title` | `string?` | `undef` | Display title (defaults to humanized function name) |
| `description` | `string` | `''` | Subtitle shown on the card (falls back to leading `#` comment) |
| `icon` | `string` | `''` | Built-in SVG icon key (defaults to panel type icon) |
| `order` | `int` | `100` | Sort priority within its group tab (lower comes first) |
| `group_order` | `int?` | `undef` | Optional sort priority for the group tab |
| `ability` | `string?` | `undef` | Per-item `Lyn::Auth->can($ability)` gate, written as a string: hides the item, and refuses calls with 401/403, also to its endpoint or server function outside the console |
| `fields` | `hashref` | `{}` | Per-parameter UI overrides keyed by Perl parameter name (without `$`) |
| `columns` | `arrayref` | `[]` | Preferred table column order for `table`, or CSV template header columns for `import` |
| `confirm` | `string?` | `undef` | Inline amber confirmation prompt required before executing |
| `danger` | `bool` | `0` | Renders the action/submit button in destructive red styling |
| `auto_load` | `bool?` | `undef` | Override automatic loading on tab open (`undef` uses type default). Only for the types that read (`table`, `stats`, `chart`, `log`, `detail`): the others run when somebody presses their button |
| `submit_label` | `string?` | `undef` | Custom submit button text |
| `hidden` | `bool` | `0` | Exclude from `/_lyn/admin` even if auto-discovery matches |

### `Lyn::Admin->group(...)` & `Lyn::Admin->register(...)`

Configure group tab metadata and register plain Perl subroutines outside `.lynp` files in `app/boot.pl`:

```perl
use Lyn::Admin;

Lyn::Admin->group('Dashboard',   icon => 'dashboard', order => 1, description => 'Live KPIs and charts');
Lyn::Admin->group('Users',       icon => 'users',     order => 2, description => 'Accounts, roles, and CSV import');
Lyn::Admin->group('Maintenance', icon => 'settings',  order => 3, description => 'Operational commands');

Lyn::Admin->register(
    'flush_cache',
    sub ($tag = 'all') {
        return { ok => JSON::PP::true, flushed => $tag };
    },
    group        => 'Maintenance',
    type         => Lyn::Admin->ACTION,
    title        => 'Flush Cache',
    fields       => { tag => { type => 'select', options => ['all', 'routes', 'views'] } },
    confirm      => 'Flush application cache?',
    danger       => 1,
    submit_label => 'Flush Cache',
);
```

### `$app->admin(%opts)` Options (All 10 Options)

| Option | Type | Default | Description |
|---|---|---|---|
| `guard` | `coderef($req)` | `undef` | Explicit access predicate: only `1` (or a JSON `true`) lets the request in |
| `ability` | `string?` | `undef` | `Lyn::Auth->can($ability)` gate required to access `/_lyn/admin` |
| `authenticate` | `coderef($email, $pw, $req)` | `undef` | Custom login verifier returning user hashref, `1`, or `undef`/`0` |
| `title` | `string` | `'<name> Admin'` | Console title; `<name>` is the `name` in lyn.json. Without one, `Lyn Admin` |
| `built_in_login` | `bool` | `1` | Serve built-in login page (`0` redirects guests via `Lyn::Auth->login_redirect`) |
| `require_login` | `bool?` | `undef` | Force login in dev (`1`), or let the developer at this computer in without one (`0`); `undef`: a login as soon as there is something to sign in with |
| `auto_discover` | `bool` | `1` | Enable convention discovery |
| `include_all` | `bool` | `0` | Discover all endpoints and public RPCs |
| `allowed_hosts` | `arrayref` | `[]` | Host allow-list (merged with comma-separated `LYN_ADMIN_HOSTS`) |
| `prefix` | `string` | `'/_lyn/admin'` | Custom mount URL prefix |

---

## 4. Groups, Tabs & Built-in SVG Icons

- **Tab ordering**: `Lyn::Admin->group(..., order => N)` takes precedence, then the lowest `group_order` among items in that group, then the lowest item `order`, then alphabetical.
- **Built-in SVG icon names (23 icons, zero emojis)**:
  `dashboard`, `users`, `tasks`, `settings`, `table`, `stats`, `chart`, `form`, `action`, `log`, `detail`, `import`, `upload`, `download`, `shield`, `database`, `mail`, `key`, `layers`, `folder`, `terminal`, `spreadsheet`, `book`.
- **Automatic group icon fallback**: when `icon` is omitted, group names containing `dash`/`over`, `user`/`team`/`member`, `task`/`audit`/`order`, `op`/`maint`/`sys`/`set`, `mail`/`notif`, or `db`/`data` automatically receive their matching SVG icon (else `folder`).

---

## 5. Supported Panel Types & Return Shapes

| Constant | Value | Default Auto-Load | Rendered UI | Expected Return Shape |
|---|---|---|---|---|
| `Lyn::Admin->STATS` | `'stats'` | Yes | KPI `.stat` grid + boolean Yes/No coloring + nested sub-tables | Flat scalar hashref + optional nested arrays of row hashrefs |
| `Lyn::Admin->TABLE` | `'table'` | Yes | Searchable, sortable, paginated (25/pg) table + Export/Import CSV | Arrayref of row hashrefs, or `{ items\|data\|rows\|records\|entries\|logs\|events\|users\|tasks\|results => [...] }` |
| `Lyn::Admin->CHART` | `'chart'` | Yes | Proportional horizontal bar chart with share % & optional `color` | Arrayref of `{ label, value, color? }` or `{ key => number }` hashref |
| `Lyn::Admin->LOG` | `'log'` | Yes | Chronological event/audit stream with status badges and live filter | Arrayref of log/event hashrefs |
| `Lyn::Admin->DETAIL` | `'detail'` | Yes | Two-column key/value property inspector with formatted nested JSON | Hashref |
| `Lyn::Admin->FORM` | `'form'` | No | Auto-generated labeled typed form with inline HTTP `422` field errors | Any JSON value (auto-refreshes sibling auto-load panels) |
| `Lyn::Admin->IMPORT` | `'import'` | No | Drag-and-drop `.csv` upload, Paste CSV toggle, live preview table, Download Template CSV, and summary stats | Summary hashref (e.g. `{ dry_run, total_rows, imported, skipped, created, errors }`) |
| `Lyn::Admin->ACTION` | `'action'` | No | Operational command card with optional `danger` styling and inline `confirm` prompt | Any JSON summary (auto-refreshes sibling auto-load panels) |
| `Lyn::Admin->CUSTOM` | `'custom'` | No | Flexible executor with smart response renderer and Raw JSON toggle | Any JSON value |

### Semantic Status Badge Auto-Coloring

Table, log, stats, and detail cells automatically render semantic badges for booleans and common status keywords:
- **Green**: `active`, `completed`, `ok`, `done`, `open`, `enabled`, `pass`, `admin`, `approved`, `true`
- **Amber**: `pending`, `warning`, `warn`, `medium`, `lead`, `delayed`, `in progress`, `draft`
- **Red**: `failed`, `error`, `deleted`, `blocked`, `suspended`, `rejected`, `critical`, `high`, `false`

When a `form`, `action`, or `import` succeeds inside a group tab, read-only auto-loaded panels (`table`, `stats`, `chart`, `log`, `detail`) in the same group automatically refresh so tables and KPIs stay in sync.

---

## 6. Forms, Fields, Parameter Binding & CSV Import

### Parameter Binding by Transport

- Route placeholders (`:id` or `{id}`) are URL-encoded into the endpoint path.
- `GET` / `DELETE` parameters bind as query-string parameters.
- `POST` / `PUT` / `PATCH` parameters bind as a JSON request body.
- File parameters (`$file`, `$csv`, `$upload`, or `fields => { ... => { type => 'file' } }`) automatically switch the endpoint request to `multipart/form-data`, and `App.pm` automatically coerces sibling `checkbox` fields (`'0'`/`'false'` -> `0`, `'1'`/`'true'` -> `1`).
- `$req` / `$request` parameters are server-injected and hidden from the form UI.

### CSV Import Pairing

When a `table` panel and an `import` panel share the same `group`, the table toolbar automatically adds an **Import CSV** button beside **Export CSV**. Setting `columns => ['title', 'priority', 'assignee', 'col']` on `import` generates a **Download Template CSV** button with those headers.

---

## 7. Built-in Login, Localhost Picker & Production Security

`/_lyn/admin` includes a zero-dependency, Studio-styled login page (`/_lyn/admin/login`, `POST /_lyn/admin/api/login`, `POST /_lyn/admin/api/logout`) with brute-force rate limiting (`10` attempts / `60s` per address, `20` / `5` minutes per account), signed `HttpOnly` `SameSite=Lax` session cookies (`lyn_admin_session`), and a Sign Out button in the topbar.

Credentials are verified automatically in this priority order:
1. **Custom verifier**: `$app->admin(authenticate => sub ($email, $password, $req) { ... })`
2. **Environment credentials**: `LYN_ADMIN_PASSWORD_HASH` (or `LYN_ADMIN_PASSWORD`) + optional `LYN_ADMIN_EMAIL` / `LYN_ADMIN_USER` (defaults to `admin`)
3. **Database `users` table (`Lyn::Auth`)**: verifies email/username against `Lyn::Auth->table_name` and `Lyn::Auth->password_column` with constant-time dummy-hash protection

### Localhost Quick Admin Sign-In (Development Only)

While you develop on your own machine, the login screen shows a **Localhost Dev — Quick Admin Sign-In** selector listing accounts whose `role` is in `['admin', 'super', 'superadmin', 'super_admin', 'owner']` for one-click sign-in via `POST /_lyn/admin/api/dev-login`. Other accounts are left out and refused. It signs in without a password, so it is there only while **all** of this holds (otherwise the list is empty and the endpoint answers `403`):

- the app runs in development, not production (`LYN_ENV`, `APP_ENV`, `PLACK_ENV`, `MOJO_MODE`);
- nothing says who may come in: no `guard`, `ability` or `authenticate`, and no `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH`;
- the address in the browser is `localhost`, `*.localhost`, `127.0.0.1` or `[::1]`; a name in `LYN_ADMIN_HOSTS` or `allowed_hosts` doesn't count, since it may be a tunnel's;
- the request comes from this computer. A tunnel or proxy that says who it connects for (ngrok and cloudflared do) connects from `127.0.0.1` too, but the address it passes on (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `Forwarded`, ...) isn't this computer's, or `X-Forwarded-Host` or `Forwarded` names another host than the one asked for.

The session it makes works only at this computer, and ends when the account changes or a password is configured. In an app without a users table, `LYN_ADMIN_PASSWORD` or another access rule, the whole console is only for you in the same way.

### Which Names the Console Answers To

In development the console answers only to `localhost`, `*.localhost`, IP addresses and the names in `LYN_ADMIN_HOSTS` (comma-separated) or `allowed_hosts`, so another website can't reach it through a name that points at your machine. A configured password doesn't change that: with `lynp serve --host my-mac.local`, put `LYN_ADMIN_HOSTS=my-mac.local` in `.env`. In production, or with a `guard`, `ability` or `authenticate`, any name works unless you list some; then only those do.

To show the console to someone through a tunnel, set `LYN_ADMIN_PASSWORD`, and the tunnel's name in `LYN_ADMIN_HOSTS`.

**What passes on no address opens the console to everyone it lets in**, because nothing tells its visitors from you. Never put a raw TCP forward (`ssh -R`, `ngrok tcp`, a port forwarded in a router), or a proxy that isn't set to pass the visitor's address on (nginx with only `proxy_pass`), in front of a development server that others can reach.

### Production Configuration (Fail-Closed)

In production (`LYN_ENV=production`, `APP_ENV=production`, `PLACK_ENV=production`, or `MOJO_MODE=production`), `$app->admin()` refuses to start (`die`) unless at least one of `ability`, `guard`, `authenticate`, or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` is configured:

```perl
# Option 1: Gate with Lyn::Auth ability (built-in login screen; pass built_in_login => 0 to 302 redirect)
$app->admin(
    ability       => 'admin',
    title         => 'Acme Admin',
    allowed_hosts => ['admin.acme.test'],
);

# Option 2: Custom credential verifier + custom mount prefix
$app->admin(
    authenticate => sub ($email, $pw, $req) { verify_admin($email, $pw) },
    title        => 'Acme Admin',
    prefix       => '/internal/admin',
);

# Option 3: Explicit request guard callback
$app->admin(
    guard         => sub ($req) { Lyn::Auth->can('admin', $req->user) },    # 1 lets the request in
    allowed_hosts => ['admin.acme.test'],
);
```

### Who Gets In

- With `ability`, whoever holds it. With `guard`, whoever it accepts. With `authenticate` and no `ability`, whoever it verifies.
- With none of them, the `LYN_ADMIN_PASSWORD` account and **administrators** of the `users` table: accounts whose `role` is `admin`, `super`, `superadmin`, `super_admin` or `owner`, or that hold the `admin` ability. Other accounts get `403`, also with the right password.
- A console session ends when its account is removed or its password changes (for the environment login: when `LYN_ADMIN_*` changes), and roles are read again on every request. Accounts from `authenticate` are yours to end, with `Lyn::Auth->revoke_user_sessions($id)`.
- While the database can't be reached, Lyn can't tell who may come in, so nobody does: pages answer `403`, the API `503`, and the reason is in the server's log. `authenticate`, `LYN_ADMIN_PASSWORD` and a `guard` that asks for no permission work without it; items whose `ability` can't be looked up aren't listed meanwhile. A `guard` that asks for one (`Lyn::Auth->can(...)`) can't be answered, so it lets nobody in either. A guard that dies for another reason answers `403`, and the log says why.
- Signing in to the console isn't signing in to your app, and the other way round. An item of the console runs with the console's user as `$req->user` and `Lyn::Auth->user`; a request outside the console doesn't. With `include_all => 1`, functions and endpoints that say nothing of the console themselves (no `admin(...)`, and not by name or path) keep the app's own user: one with `auth()` answers 401 there unless you are signed in to the app too.
- Sign-in attempts are limited to 10 a minute per client address (an IPv6 /64 counts as one) and 20 in 5 minutes per account (not counted at an address where that account signed in before), across processes when they share a `Lyn::Cache` store.

Security guarantees enforced on every request:
- Every `/_lyn/admin/api/*` call requires `X-Lyn-Admin: 1`, same-origin `Origin`/`Host`, and non-`cross-site` `Sec-Fetch-Site`.
- Per-item `admin(ability => '...')` (or `auth('...')`) hides unauthorized items from `/_lyn/admin/api/schema` and refuses direct `/_lyn/admin/api/invoke` calls with HTTP `403`.
- Responses always include `Cache-Control: no-store`, `X-Frame-Options: DENY`, `Content-Security-Policy: frame-ancestors 'none'`, `Cross-Origin-Resource-Policy: same-origin`, and `Referrer-Policy: no-referrer`.

---

## 8. Granular RBAC — Permission Objects, Roles & User Groups

Lyn Admin includes a built-in **Access Control** tab (`/_lyn/admin#rbac/roles`) where administrators create **Roles**, assign granular **Permission Objects** via categorized checkboxes (or wildcards like `*` and `tasks.*`), create **User Groups**, assign Roles to User Groups, manage group members, and inspect any user's effective permissions live.

### Who May Change Access Control

Administrators (see [Who Gets In](#who-gets-in)), the environment login, accounts verified by `authenticate` without an `ability`, and a `guard` that lets requests in without a user can change everything. Other console users need the **`admin.rbac`** permission, and can then only create, change, assign or delete roles and groups whose permissions they hold themselves. Without it the tab is hidden and the API answers `403`. A group can only be given roles that exist.

Each change is made whole or not at all. Opening the tab makes no tables: the first change does, on SQLite, PostgreSQL and MySQL. `Lyn::Permissions->ensure_tables` in a migration or `app/boot.pl` makes them earlier, for an app whose database user may not create tables. A database that can't be read is an error on the tab, not an empty list.

### 4 Ways Developers Define & Check Permission Objects

Permission Objects are automatically discovered across your `.lynp` project and surfaced inside `/_lyn/admin#rbac/permissions` and the role permission matrix:

1. **JSX element or component tag (`permission="..."`)** — unauthorized elements are omitted cleanly from both SSR HTML and reactive browser renders (no `permission` attribute ever leaks into DOM HTML):
   ```perl
   <div permission="tasks.delete" class="danger-zone">
       <button onClick={sub { delete_task($task->{id}); }}>Delete</button>
   </div>
   <BillingPanel permission="billing.view" />
   ```
2. **Component, page, endpoint, or RPC declaration (`permission(...)` or `# @[Permission(...)]`)**:
   ```perl
   permission('analytics.view', label => 'View Sprint Analytics', category => 'Analytics');
   sub AnalyticsWidget() {
       return (<section>Sprint Metrics</section>);
   }

   # Optional fallback when unauthorized on a component:
   permission('billing.view', fallback => '<p>Upgrade required</p>');
   sub BillingCard() {
       return (<div>Invoices</div>);
   }
   ```
3. **Top component body (`is_allowed()` or `isAllowed()`)** — both snake_case and camelCase helpers are exported:
   ```perl
   sub TaskBoard() {
       my $can_manage = isAllowed('board.manage');
       return '' unless is_allowed('tasks.view');
       ...
   }
   ```
4. **Inline JSX flow (`{is_allowed('key') ? ... : ...}` / `{isAllowed('key') ? ... : ...}`)**:
   ```perl
   {isAllowed('tasks.create') ? <button onClick={sub { $open = 1; }}>New Task</button> : ''}
   {is_allowed('tasks.export') ? <a href="/api/admin/tasks">Export</a> : <span>Read-only</span>}
   ```

Effective permissions for the active user are evaluated on the server during SSR and hydrated into `<meta name="lyn-permissions" content='[...]'>` (and automatically kept in sync on SPA navigation) so reactive client-side re-renders stay 100% consistent with server-side checks.

### Programmatic RBAC API (`Lyn::Permissions`)

```perl
use Lyn::Permissions;

Lyn::Permissions->ensure_tables;  # Auto-creates 7 tables in Lyn::Db (or uses in-memory fallback when no DB)

Lyn::Permissions->define('reports.export', label => 'Export Reports', category => 'Reports');

my $role = Lyn::Permissions->create_role(
    name        => 'Sprint Lead',
    permissions => ['tasks.*', 'analytics.view', 'reports.export'],
);

my $group = Lyn::Permissions->create_user_group(
    name       => 'Sprint Leads',
    role_ids   => [$role->{id}],
    member_ids => [2],
);

# Wildcard & OR checks
Lyn::Permissions->allowed('tasks.delete', $user);              # matches 'tasks.*'
Lyn::Permissions->allowed('tasks.edit|tasks.manage', $user);   # OR matching
Lyn::Permissions->allowed_all(['tasks.view', 'analytics.view'], $user);

# Inspect user's groups, roles, and effective permission keys
my $info = Lyn::Permissions->inspect_user(2);
```
