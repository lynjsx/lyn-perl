# Security Model & Production Checklist

Lyn Perl is secure by default in production. This page lists what the framework enforces for you and the few settings you must provide.

## Production checklist

1. **Set the environment.** Use `LYN_ENV=production`; `PLACK_ENV=deployment|production` and `MOJO_MODE=production` are also recognized. Production disables dev error pages, HMR, hot reload and Lyn Studio.
2. **Set `LYN_APP_SECRET`** to at least 32 random bytes, for example `openssl rand -base64 48`. It signs sessions, live grants and CSRF state. Production refuses to start signing without it.
3. **Behind a reverse proxy**, make sure `REMOTE_ADDR` is the real client, for example with Plack's `ReverseProxy` middleware. Per-IP `rate_limit()` depends on it.
4. **Microservices (`--split`)**: set `LYN_SERVICE_SECRET` on every node. `--split=api` nodes then reject unsigned RPCs.

## What Lyn enforces

| Area | Behavior |
| --- | --- |
| **RPC (`POST /_lyn/rpc`)** | Requires the `X-Lyn-Rpc: 1` header, which every Lyn client sends. Cross-site `Origin` and `Sec-Fetch-Site: cross-site` requests are rejected. This blocks CSRF via forms and no-cors fetches. Batches are capped (`max_rpc_batch`, default 25). |
| **Exposed functions** | Lowercase subs are RPC-callable. Subs starting with `_` are **private** and never exposed. `route()` endpoints are reachable only through their HTTP route. |
| **`auth()`** | Enforced on RPCs, endpoints, **pages and layouts**. `auth()` means "logged in". `auth('admin')` requires the user's `role`, `roles`, `abilities` or `permissions` to contain `admin` (or `$user->has_ability('admin')`), unless you install `set_auth_check`. Pages answer 401/403, or redirect to `login_path` when it is configured. |
| **`rate_limit()`** | Enforced on RPCs and endpoints (sliding window per client IP). Returns 429 with `Retry-After`. |
| **Live channels** | Deny by default. A channel is served when (1) an `authorize()` callback approves it, (2) a signed grant from SSR covers it, or (3) it is explicitly public through `allow()`. A poll that names no channel returns nothing. See [live.md](live.md#channel-authorization). |
| **Output encoding** | Text and attributes are HTML-escaped. `href`/`src`/`action`/… values with `javascript:`, `vbscript:` or non-image `data:` schemes render as `about:blank#blocked`, both in SSR and in the browser. Island state JSON escapes `<`, `>`, `&` and U+2028/9. |
| **Headers** | Response header values have CR/LF removed, and invalid header names are dropped. Defaults: `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: strict-origin-when-cross-origin` (turn off with `security_headers => 0`). |
| **Request limits** | Bodies above `max_body_size` (default 10 MiB) get 413 without being read. Live polls accept at most `max_live_channels` (32) channels. |
| **Errors** | Production returns `Internal server error` for unexpected exceptions, single and batched, and logs details to STDERR. `Lyn::RpcError` subclasses keep their status. |
| **Static files** | Dotfiles and dot-directories in `public/` are never served (except `.well-known/`). Symlinks cannot escape the public root. |
| **Lyn Studio** | On only in dev, and only for loopback clients without proxy headers (`studio_remote => 1` to override). Mutating calls need `X-Lyn-Studio: 1`. |
| **Database** | The sqlite3 CLI driver inlines text as hex blobs, so NUL bytes and newlines can't corrupt statements. It runs the CLI with `-safe -bail -batch`. Errors never echo bound values. |
| **Mail** | SMTP addresses with CR/LF/`<>` are rejected, subjects are RFC 2047-encoded, and bodies are dot-stuffed (no SMTP smuggling). |
| **TLS** | `S3Disk` and `Lyn::Service` verify certificates (`verify_ssl => 0` only for local MinIO or dev). |
| **Uploads & storage** | `$file->filename` is a sanitized basename (`client_filename` is the raw value). `LocalDisk` rejects `..`, NUL and symlink escapes. S3 keys reject `.`/`..` segments. |
| **Files on disk** | Queue job files and FileStore cache entries are written with mode 0600 in 0700 directories. |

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
  "require_service_signature": true
}
```

`service_secret` can also be set here, but prefer the `LYN_SERVICE_SECRET` environment variable.

## Your responsibilities

- `html={…}` and `raw_html()` render **trusted** HTML. Never pass user input to them.
- `Page->redirect($url)` does not restrict the target. Validate user-supplied return URLs, and allow only relative paths.
- Signed sessions are stateless. Keep the TTL short, or rotate `LYN_APP_SECRET` to revoke every session.
- Serve user uploads from a separate domain or bucket (or with `Content-Disposition: attachment`) when they may contain HTML or SVG.
- Add `Lyn::Auth->csrf_middleware` when you accept classic `<form>` posts on `route()` endpoints.
