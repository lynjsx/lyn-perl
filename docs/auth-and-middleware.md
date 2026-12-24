# Auth, Signed Sessions, CSRF & OAuth 2.0

`Lyn::Auth` ships zero-CPAN-dependency security primitives built on Perl core `Digest::SHA` and `MIME::Base64`: RFC 2898 PBKDF2-HMAC-SHA256 password hashing, HMAC-SHA256 signed stateless sessions, constant-time CSRF verification, and OAuth 2.0 PKCE helpers.

## Password Hashing (PBKDF2-HMAC-SHA256)

```perl
my $hash = Lyn::Auth->hash_password('s3cr3t-pass!');
# "pbkdf2$600000$<32-hex-salt>$<64-hex-dk>"   (OWASP-recommended 600k iterations)

Lyn::Auth->verify_password('s3cr3t-pass!', $hash); # 1
Lyn::Auth->verify_password('wrong', $hash);        # 0
Lyn::Auth->needs_rehash($hash);                    # 1 for hashes below the current cost: rehash on login
```

600,000 iterations in pure Perl take about **1.5 s of CPU per check** (hashing or verifying; Perl 5.34 on a laptop).
That cost is the point (it slows down guessing), but it is also what a sign-in endpoint costs: put
`rate_limit(...)` above it, and don't verify a password on requests that don't need to (keep the user in the session).

```perl
route('/login', methods => ['POST']);
rate_limit(max => 5, per => 60);
sub login_post($req) { ... }
```

## Sign In and Out

The apps of `lynp new` (and `lynp new --saas`) have this: `ui/pages/register.lynp`, `login.lynp` and `dashboard.lynp`, the
`users` migration, and in `app.psgi` the middleware that reads the account again for each request, so that a new role counts
at once. To write it yourself:

```perl
# app.psgi: $app->use(Lyn::Auth->session_middleware);
route('/login', methods => ['POST']);
rate_limit(max => 5, per => 60);
sub login_post($req) {
    my $user = Lyn::Auth->attempt($req->param('email'), $req->param('password'), where => { active => 1 })
        or die Lyn::HttpError->new('Wrong email or password', status => 422);
    return Lyn::Auth->sign_in(Lyn::Http::Response->redirect('/'), $user, keep => ['name', 'role']);
}

route('/logout', methods => ['POST']);
sub logout($req) {
    return Lyn::Auth->sign_out($req, Lyn::Http::Response->redirect('/'));   # revokes the session, removes the cookie
}
```

`attempt` reads the `users` table (`Lyn::Auth->configure(table => ..., password_column => ...)` names another), takes as long for an unknown email as for a wrong password, and renews hashes below the current cost. `Auth->user` is then the id and the `keep` columns.

### API clients: `Authorization: Bearer`

```perl
$app->use(Lyn::Auth->bearer_middleware);                                                   # app.psgi
my $token = Lyn::Auth->encode_session({ id => $user->{id} }, purpose => 'api', ttl => 30 * 86_400);
# curl -H "Authorization: Bearer $token" https://myapp.com/api/notes
```

An invalid, expired or revoked token is a 401; a session cookie's value is not accepted as one.

## Signed Stateless Session Cookies

In production (`LYN_ENV=production`), Lyn refuses to sign anything unless `LYN_APP_SECRET` is set to at least 32 bytes. Development without `LYN_APP_SECRET` uses a random secret kept in `.lyn-cache/dev-secret` (mode 0600), so sessions survive restarts of the dev server; it is never a known constant.

```perl
Lyn::Auth->secret(Lyn::Env->require_key('LYN_APP_SECRET'));

my $token = Lyn::Auth->encode_session({ id => 42, role => 'admin' }, ttl => 86_400);
my $user  = Lyn::Auth->decode_session($token); # { id => 42, role => 'admin', _exp => ..., _jti => ..., _p => 'session' }
```

Every token carries a purpose (`_p`, default `session`) inside the signed payload. A token minted for something else, for example `encode_session($data, purpose => 'password-reset', ttl => 900)`, decodes only with the same `purpose =>`, so it can never be used as a login session. The admin console uses its own purpose too.

**Logout and revocation.** Signed tokens are stateless, so logging out must also revoke the token on the server:

```perl
route('/logout', methods => ['POST']);
sub logout($req) {
    Lyn::Auth->revoke_session($req->{lyn_session_token});   # set by session_middleware
    my $res = Lyn::Http::Response->redirect('/');
    $res->set_header('Set-Cookie', Lyn::Auth->clear_session_cookie);
    return $res;
}

# After a password or role change: end every session the user had
Lyn::Auth->revoke_user_sessions($user->{id});
```

Revocations are kept in `Lyn::Cache` until the token would have expired (`revoke_user_sessions`: for 400 days), and `Lyn::Cache->flush` doesn't remove them. When several processes serve the app, configure a shared store (`Lyn::Cache->use_store(Lyn::Cache::FileStore->new(...))` or Redis). Issue a fresh token at login and whenever the user's role changes.

Middleware is added in the app's `app.psgi`, which `lynp serve` runs too (see [Middleware Pipeline](endpoints.md#middleware-pipeline-app-use)).
Attach `Lyn::Auth->session_middleware` to hydrate `$req->user` automatically on every request, and issue the cookie with `session_cookie`. It sets `HttpOnly`, `SameSite=Lax` and `Path=/`, and adds `Secure` in production:

```perl
$app->use(Lyn::Auth->session_middleware(cookie_name => 'lyn_session'));

my $res = Lyn::Http::Response->redirect('/dashboard');
$res->set_header('Set-Cookie', Lyn::Auth->session_cookie($token, max_age => 86_400));
```

A response can set several cookies: `$res->add_cookie($cookie)` adds one, and `set_header('Set-Cookie', ...)` replaces only a cookie of the same name.

## Declarative `auth()` & `rate_limit()` Guards

Protect any server RPC, HTTP endpoint, page or layout right above `sub`. `auth()` alone means "logged in". `auth('admin')` requires the user's `role`, `roles`, `abilities` or `permissions` to include `admin` (or `$user->has_ability('admin')`). A page sends who isn't signed in to `login_path` from `lyn.json`, or to the app's page at `/login`, with the address in `?next=`; without either it answers 401. Who may not see it gets 403:

```perl
auth('admin');
rate_limit(max => 20, per => 60);
sub delete_user($id) {
    return User->destroy($id);
}
```

Annotations must stand directly above their `sub`, with only other annotations and comments between. One the compiler can't read is a compile error, because ignoring it would leave the function open: an annotation above something else than a `sub`, one written inside a `sub`, a second `auth(...)` on the same `sub`, arguments that aren't written out (`auth(ADMIN)`, `permission($key)`) or are too many, `rate_limit` with anything but plain numbers, a guard on a `_private` sub (which nobody outside can call), or a comment such as `# @[Auth('admin')]`.

**What a guard covers.** Guards check calls from outside: page requests, endpoints, server function calls (each one in a batch) and the Admin Console. A guarded function that your own code calls, for example a page while it renders, runs without the check: guard the page too, or call `Lyn::Auth->can('admin')`.

| Above a ... | `auth()`, `permission()` | `rate_limit()` |
|---|---|---|
| page or layout | the request is refused | 429 (one count per page or layout) |
| `not_found` page or its layout | the plain 404 page instead | 429 |
| component inside a page | the component is left out | compile error |
| endpoint, server function, admin function | refused | 429 |

Two layouts (or pages) whose components have the same name are a compile error if one of them has a guard, because only one of the two is used. A login or permissions granted with `Lyn::Permissions->grant` during a request end with it.

A function with a guard always runs on the server. One with a `rate_limit` can't be called in reactive markup; use `call()`, or call it in a handler.

### The signed-in user: `Auth->user`

Inside any page, server function or route, `Auth->user` returns the current request's user (whatever `$req->user` holds, such as the hashref from `session_middleware`), or `undef` when nobody is signed in:

```perl
auth();
sub my_tasks() {
    return Db->table('tasks')->where('user_id', Auth->user->{id})->get;
}

sub Greeting() {
    my $user = Auth->user;
    return <p>{$user ? "Hello, $user->{name}" : 'Hello, guest'}</p>;
}
```

To see the app as another account during development, use [Account Impersonation](studio-lsp-testing.md#account-impersonation) in Lyn Studio.

`Auth->user` is server-only: a function that uses it always runs on the server. Behind `auth()` it is never `undef`.

Customize authorization logic with `$app->project->server_registry->set_auth_check(sub ($user, $ability, $req) { ... })`. `$ability` is `undef` for a plain `auth()`.

Only subs that some browser code calls answer at `/_lyn/rpc`; others are `404` (see [security.md](security.md#which-functions-answer-at-_lynrpc)). Subs whose names start with `_` are private helpers: they are never callable over RPC. `route()` endpoints are reachable only through their HTTP route.

## Granular RBAC: Permission Objects, Roles & User Groups

Beyond simple `auth('admin')` role checks, Lyn Perl ships `Lyn::Permissions` for fine-grained **Permission Objects**, **Roles**, and **User Groups**, managed visually in the **Access Control** tab at `/_lyn/admin#rbac`.

### Declaring & Checking Permissions in `.lynp`

Permission keys used anywhere in your `.lynp` files are auto-discovered for the `/_lyn/admin` role matrix:

- **JSX tags**: `<div permission="tasks.delete">...</div>` and `<BillingPanel permission="billing.view" />`
- **Component, page, endpoint, or RPC declarations**: `permission('analytics.view', label => 'View Sprint Analytics', category => 'Analytics');` (plus optional `fallback => '...'` on components)
- **Programmatic helpers**: `isAllowed('key')` and `is_allowed('key')` in component bodies, inline JSX, and server subroutines

### `Lyn::Auth` Gate & RBAC Delegation

Register custom gates with `Lyn::Auth->define_gate($ability, sub ($user) { ... })`. When `Lyn::Auth->can($ability)` (or `Lyn::Auth->allows($ability)`) runs — including for `auth(...)` and `admin(ability => ...)` checks:

1. An explicit gate registered via `Lyn::Auth->define_gate` is evaluated first.
2. Otherwise, `Lyn::Auth` delegates to `Lyn::Permissions::allowed($ability, $user)` (evaluating Roles, User Groups, wildcards like `*` / `tasks.*`, and OR keys like `tasks.edit|tasks.manage`).
3. If no RBAC override is active, it falls back to checking `$user->{role}`, `roles`, `abilities`, or `permissions`.

### Programmatic Roles & User Groups (`Lyn::Permissions`)

```perl
use Lyn::Permissions;

Lyn::Permissions->ensure_tables;  # Auto-creates 7 tables in Lyn::Db (in-memory fallback if no DB)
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

Lyn::Permissions->allowed('tasks.delete', $user);              # matches 'tasks.*'
Lyn::Permissions->allowed('tasks.edit|tasks.manage', $user);   # OR expression
Lyn::Permissions->allowed_all(['tasks.view', 'analytics.view'], $user);
my $info = Lyn::Permissions->inspect_user(2);
```

See [Admin Console (/_lyn/admin) & Granular RBAC](admin.md) for the full RBAC reference, built-in login, and production admin configuration.

## CSRF Protection

`POST /_lyn/rpc` is protected out of the box: it requires the `X-Lyn-Rpc` header and rejects cross-site `Origin`s. For classic `<form>` posts to `route()` endpoints, add the double-submit middleware. It issues an `XSRF-TOKEN` cookie, the Lyn runtime echoes it as `X-XSRF-TOKEN`, and forms send it as a `_token` field:

```perl
$app->use(Lyn::Auth->csrf_middleware);   # 419 on mismatch for POST/PUT/PATCH/DELETE
```

A form the server renders gets its `_token` field from `csrf_field()` (or the token itself from `csrf_token()`), which
work in any `.lynp` component while the middleware is on (without it they give `''`):

```perl
sub Login() {
    return (
        <form method="post" action="/login">
            {csrf_field()}
            <input name="email" type="email" />
            <button>Sign in</button>
        </form>
    );
}
```

```perl
# Manual helpers
my $csrf = Lyn::Auth->generate_csrf_token;
Lyn::Auth->verify_csrf($session_csrf, $req->header('x-csrf-token')); # 1 or 0
```

See the [Security Model & Production Checklist](security.md).

## OAuth 2.0 PKCE (Google / GitHub / Auth0)

```perl
my $pkce = Lyn::Auth->pkce_pair;
# { verifier => '...', challenge => '...', method => 'S256' }

my $url = Lyn::Auth->oauth_authorize_url(
    endpoint       => 'https://accounts.google.com/o/oauth2/v2/auth',
    client_id      => Lyn::Env->require_key('GOOGLE_CLIENT_ID'),
    redirect_uri   => 'https://myapp.com/auth/google/callback',
    scope          => 'openid email profile',
    state          => Lyn::Auth->generate_csrf_token,
    code_challenge => $pkce->{challenge},
);
```
