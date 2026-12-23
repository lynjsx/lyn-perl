# Security Model & Production Checklist

Lyn Perl is secure by default in production. This page lists what the framework enforces for you and the few settings you must provide.

## Production checklist

1. **Set the environment.** Use `LYN_ENV=production`; `LYN_ENV=prod`, `PLACK_ENV=deployment|production` and `MOJO_MODE=production` are also recognized. A name that Lyn doesn't know, such as `staging`, counts as production too, and the log says so; `development`, `dev`, `local`, `test` and `testing` are for development. Production disables dev error pages, HMR, hot reload and Lyn Studio, even when `lyn.json` says `"dev": true` or `"studio": true`.
2. **Set `LYN_APP_SECRET`** to at least 32 random bytes, for example `openssl rand -base64 48`. It signs sessions, live grants and CSRF state. Production refuses to start signing without it.
3. **Behind a reverse proxy**, list its addresses in `trusted_proxies` (`["127.0.0.1", "10.0.0.0/8"]`), or use Plack's `ReverseProxy` middleware. Without either, every visitor has the proxy's address, and per-IP `rate_limit()` and login limits count them as one.
4. **Microservices (`--split`)**: set `LYN_SERVICE_SECRET` on every node. `--split=api` nodes then reject unsigned RPCs, and refuse to start in production without it.
5. **HTTPS**: set `"hsts": true` in `lyn.json` to send `Strict-Transport-Security` on HTTPS requests (as seen by the PSGI server's `psgi.url_scheme`).
6. **Several processes**: session revocation, service-call nonces, rate limits and login limits are shared through `Lyn::Cache`. Configure a shared store (FileStore or Redis) when more than one process serves the app; with the memory store each process counts on its own.

## What Lyn enforces

| Area | Behavior |
| --- | --- |
| **RPC (`POST /_lyn/rpc`)** | Requires the `X-Lyn-Rpc: 1` header, which every Lyn client sends. Cross-site `Origin` and `Sec-Fetch-Site: cross-site` requests are rejected. This blocks CSRF via forms and no-cors fetches. Batches are capped (`max_rpc_batch`, default 25) and bodies too (`max_json_body`, default 1 MiB, as every JSON body). Arguments must be an array that fits the sub's signature (extra or missing ones are a 400). |
| **Endpoints (`route()`)** | POST/PUT/PATCH/DELETE requests with a cross-site `Origin` or `Sec-Fetch-Site: cross-site` are rejected with 403 before the handler runs. Webhooks (no `Origin`) are unaffected; list other front ends in `trusted_origins`. |
| **Exposed functions** | Only the lowercase subs that some browser code calls (an event handler, a `call()` callback or a `live()` refresh, in any `.lynp` file) answer at `/_lyn/rpc`. Any other one is `404 Unknown server function`, as a name no file has, even for an administrator. Subs starting with `_` are **private** and never exposed. `admin(...)` functions no browser code calls are reachable only through the admin console, and `route()` endpoints only through their HTTP route. Signed calls from the app's own services (`Lyn::Service`) may call any server function. `lynp list` shows each RPC with the files that call it. |
| **Names** | A component or server function is known by its name in the whole app. Two with one name in different files are a compile error that names both `file:line` (otherwise one would replace the other, guards included). |
| **`auth()`** | Enforced on RPCs, endpoints, **pages and layouts**. `auth()` means "logged in". `auth('admin')` requires the user's `role`, `roles`, `abilities` or `permissions` to contain `admin` (or `$user->has_ability('admin')`), unless you install `set_auth_check`. Pages answer 401/403, or redirect to `login_path` when it is configured. |
| **`rate_limit()`** | Enforced on RPCs and endpoints (sliding window per client IP; an IPv6 /64 network counts as one client). With a shared cache store the limit holds across processes. Returns 429 with `Retry-After`. |
| **Guards** | An annotation the compiler can't read, that no `sub` follows, or that stands inside a `sub` is a compile error, so a guard is never dropped silently. |
| **Admin Console** | Without `ability`, `guard` or `authenticate`, only administrators get in. Access control needs an administrator or `admin.rbac`, whose holders can only hand out what they hold. Sessions end with the account, its password or (without an `ability`) its admin role. Exported CSV cells can't be formulas. See [admin.md](admin.md). |
| **Caching** | Responses to requests with a cookie, an `Authorization` header or a signed-in user, and responses that set a cookie, get `Cache-Control: private, no-cache`, and RPC answers `no-store`, unless you set the header yourself. |
| **Live channels** | Deny by default. A channel is served when (1) an `authorize()` callback approves it, (2) a signed grant from SSR covers it (for the visitor it was made for, while they may open that page), or (3) it is explicitly public through `allow()`. A poll that names no channel returns nothing. See [live.md](live.md#channel-authorization). |
| **Output encoding** | Text and attributes are HTML-escaped. `href`/`src`/`action`/`srcset`/… values with `javascript:`, `vbscript:` or non-image `data:` schemes render as `about:blank#blocked`, both in SSR and in the browser, and `navigate()` refuses them. `on*` and `srcdoc` attributes are never bound from data. Island state JSON escapes `<`, `>`, `&` and U+2028/9. |
| **Browser runtime** | Computed keys in compiled code and runtime state writes treat `__proto__`, `constructor` and `prototype` as plain keys, so data can't pollute `Object.prototype`. |
| **Headers** | Response header values have CR/LF removed, and invalid header names are dropped. Defaults: `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: strict-origin-when-cross-origin`, `Cross-Origin-Opener-Policy: same-origin` (each overridable by setting it yourself; turn all off with `security_headers => 0`). HSTS only with `hsts` on HTTPS. |
| **Redirects** | `Page->redirect` and `Lyn::Http::Response->redirect` refuse other origins (`https://…`, `//host`, `/\host`) unless you pass `allow_external => 1`, on the server and in the browser. An address with a space in front counts as another origin's, because browsers drop it, and one with a control character is refused in every case. The `next=` of the login redirect is never protocol-relative. |
| **Request limits** | Bodies above `max_body_size` (default 10 MiB) get 413 without being read. Request JSON (RPC, `$req->json` in endpoints) is limited to `max_json_body` (default 1 MiB: 413 above it, before it is parsed; parsing costs about 1 s of CPU per MB in pure Perl) and to 64 levels of nesting; a body that is not valid JSON is a 400 (see [Bad JSON bodies](endpoints.md#bad-json-bodies)). Forms are limited to 1000 fields or parts. Live polls accept at most `max_live_channels` (32) channels. Recursion has no fixed depth: Perl keeps its call stack on the heap, so a component 3000 levels deep renders (Perl logs a `Deep recursion` warning), and only a runaway recursion that fills memory stops the process. |
| **Built-in server** | `lynp serve` is for development. It refuses ambiguous requests (bare CR or LF, folded headers, repeated `Host` or `Content-Length`, `Transfer-Encoding`), drops header names with `_`, keeps at most 100 connections and gives each request 30 seconds to arrive. |
| **Sessions** | Tokens carry a purpose, an id and an expiry. `Lyn::Auth->revoke_session` / `revoke_user_sessions` revoke them server-side; the admin console revokes its cookie at logout. Development uses a random per-project secret, never a constant. |
| **Passwords** | PBKDF2-HMAC-SHA256 with 600,000 iterations, at the same cost for any password length. The admin login spends the same work on unknown accounts and upgrades weaker stored hashes on a successful login. |
| **Models** | `Lyn::Db::Model` mass assignment is closed: declare `fillable` or `guarded`. |
| **Validation** | With `int`/`numeric`, `min:`/`max:` compare the number. Unknown rules die. |
| **Errors** | Production returns `Internal server error` for unexpected exceptions, single and batched, and logs details to STDERR. `Lyn::RpcError` subclasses keep their status. |
| **Static files** | Dotfiles and dot-directories in `public/` are never served (except `.well-known/`). Symlinks cannot escape the public root. |
| **Lyn Studio & HMR** | On only in dev, and only for loopback clients without proxy headers whose `Host` is `localhost`/`127.x`/`[::1]` (DNS rebinding). Cross-site requests are refused. `studio_remote => 1` lifts the peer and Host checks. Mutating Studio calls need `X-Lyn-Studio: 1`. What Studio keeps of mails and task runs is for this user only and never in production ([details](studio-lsp-testing.md#activity)). Messages it shows have no passwords of addresses and no values of secret settings. Demos of remote components run only where the operating system keeps them in (macOS, Linux on x86-64 and ARM64). Account impersonation uses a signed cookie with its own purpose, under the same conditions, and production ignores it. |
| **Database** | The sqlite3 CLI driver inlines text as hex blobs, so NUL bytes and newlines can't corrupt statements. It runs the CLI with `-safe -bail -batch`. Errors never echo bound values or the statement. |
| **Mail** | SMTP addresses with CR/LF/`<>` are rejected, subjects are RFC 2047-encoded, and bodies are dot-stuffed (no SMTP smuggling). |
| **TLS** | `S3Disk` and `Lyn::Service` verify certificates (`verify_ssl => 0` only for local MinIO or dev). |
| **Uploads & storage** | `$file->filename` is a sanitized basename (`client_filename` is the raw value). `$file->safe_store_name(allow => [...])` gives a random name with the extension sniffed from the content. `LocalDisk` rejects `..`, NUL and symlink escapes. S3 keys reject `.`/`..` segments. |
| **Files on disk** | Queue job files, FileStore cache entries, `LocalDisk` files, `save_to` uploads and the dev secret are written with mode 0600 in 0700 directories (`file_mode`/`dir_mode`/`mode` to change). |
| **Service calls** | Signed over method, path, timestamp, nonce and body; each nonce is accepted once. |

### Which functions answer at `/_lyn/rpc`

```perl
# ui/api/notes.lynp
sub save_note($text) { ... }      # a handler calls it: an RPC
sub purge_all() { ... }           # no browser code calls it: 404 over /_lyn/rpc
sub _row($id) { ... }             # private: never an RPC
admin(group => 'Ops', type => 'action', title => 'Wipe');
sub wipe() { ... }                # only in /_lyn/admin

# ui/pages/index.lynp
sub Home() {
    my $notes = live('notes', list_notes());               # list_notes: an RPC
    return <button onClick={sub { save_note('x'); }}>Save</button>;
}
```

```
$ lynp list
Server RPCs (2) - reachable from the browser by anyone who can load your pages:
  list_notes()  ui/api/notes.lynp:5
      called from ui/pages/index.lynp
  save_note()  ui/api/notes.lynp:2
      called from ui/pages/index.lynp
```

For other clients (curl, a mobile app), write a `route()` endpoint.

## `lyn.json` security keys

```json
{
  "max_body_size": 10485760,
  "max_rpc_batch": 25,
  "max_live_channels": 32,
  "security_headers": true,
  "login_path": "/login",
  "studio": false,
  "studio_remote": false,
  "require_service_signature": true,
  "max_json_body": 1048576,
  "trusted_origins": ["https://admin.example.com"],
  "trusted_proxies": ["127.0.0.1", "10.0.0.0/8"],
  "hsts": true
}
```

`trusted_proxies`: when the connection comes from one of these addresses, the client is the last `X-Forwarded-For` address that isn't in the list, and `X-Forwarded-Proto` gives the scheme. Otherwise both headers are ignored. An invalid entry stops the app at start.

`service_secret` can also be set here, but prefer the `LYN_SERVICE_SECRET` environment variable.

## Your responsibilities

- `html={…}` and `raw_html()` render **trusted** HTML. Never pass user input to them, or only after a sanitizer. What
  they show stays plain HTML: the browser runtime ignores island markers in it, so it can't place components or
  take over the page's handlers.
- Only pass `allow_external => 1` to a redirect for URLs you built yourself, never for a user-supplied return URL.
- Call `Lyn::Auth->revoke_session` in your logout handler, and `revoke_user_sessions` after a password or role change.
- Serve user uploads from a separate domain or bucket (or with `Content-Disposition: attachment`) when they may contain HTML or SVG.
- Add `Lyn::Auth->csrf_middleware` when you accept classic `<form>` posts on `route()` endpoints.
