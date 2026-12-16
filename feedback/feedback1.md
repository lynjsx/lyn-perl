# Feedback #1 — Security audit of lyn-perl v0.2.0

- **Date:** 2026-12-16
- **Scope:** everything under `lib/Lyn/` (HTTP layer, RPC, LiveHub, Studio, Auth, Db, Storage, Cache, Queue, Mail, Service, integrations, DevServer) and the browser runtime under `runtime/`.
- **Baseline:** `main` @ `56b367c`. `prove -l t` reports 138 passing tests.
- **Method:** manual source review plus local proof-of-concept checks. Findings are ranked by severity, and each one names the fix applied in the same pass.

Severity scale: **Critical** = remote compromise or auth bypass with default settings · **High** = exploitable in common deployments · **Medium** = needs a specific app pattern or deployment mistake · **Low** = defense in depth.

---

## Summary

| # | Severity | Area | Finding |
|---|---|---|---|
| 1 | Critical | `Lyn::Db` (sqlite CLI driver) | A NUL byte in one bound value plus a newline in a later one corrupts the statement. App-side conditions between them, such as a tenant filter, are silently dropped |
| 2 | Critical | `Lyn::Auth` | A hardcoded fallback session secret lets anyone forge sessions when `LYN_APP_SECRET` is unset |
| 3 | Critical | `Lyn::Studio` / `Lyn::Config` | Studio is on by default in production and has no authentication. Anyone can read app internals and push events into any live channel |
| 4 | High | `LiveHub` / `/_lyn/live` | A poll that names no channel returns every event on every channel and bypasses `allow()` |
| 5 | High | `LiveHub` | Channels default to allow-all and there is no per-user authorization. Job progress, results and errors (`job:*`, `jobs`) are readable by anyone |
| 6 | High | RPC (`/_lyn/rpc`) | No CSRF protection: a cross-site `text/plain` POST runs any server function as the victim |
| 7 | High | RPC registry | Every lowercase sub is RPC-callable, including `_private` helpers and `route()` endpoints, which bypasses their HTTP method rules |
| 8 | High | `auth()` guard | `auth('admin')` fails open: with no `set_auth_check`, any logged-in user passes any ability |
| 9 | High | HTTP endpoints | Endpoint `auth` ignores the ability and the auth callback. `rate_limit()` is never enforced on endpoints |
| 10 | High | Pages | `auth()` on a page component is parsed but never enforced, so protected pages render for anonymous users |
| 11 | High | `Lyn::Mail::SmtpDriver` | CR/LF injection in `to`/`from`/`subject`, and no dot-stuffing (SMTP smuggling) |
| 12 | High | `Lyn::Service` | Receivers never verify the HMAC signatures, and the signatures carry no timestamp, so requests can be replayed |
| 13 | Medium | `Lyn::Auth` | CSPRNG falls back to `rand()`. Job IDs use `rand()` |
| 14 | Medium | `Lyn::Auth` | PBKDF2 at 20k iterations; `verify_password` trusts the iteration count stored in the hash |
| 15 | Medium | `Lyn::Http::Response` | CR/LF in header values allows response splitting (`Page->header`, `Page->redirect`) |
| 16 | Medium | SSR + client runtime | `javascript:` URLs in `href`/`src`/`action` render as-is, which is XSS |
| 17 | Medium | Island state JSON | `<script type="application/json">` escapes only `</`. `<!--`, U+2028/9 and the island id are not escaped |
| 18 | Medium | `S3Disk`, `Service` | HTTP::Tiny 0.076 (core in 5.34) does not verify TLS certificates by default, which exposes S3 traffic and service RPCs to MITM |
| 19 | Medium | HTTP / DevServer | Request bodies, headers, RPC batches and live channel lists have no size limits (memory/CPU DoS) |
| 20 | Medium | Error handling | Batch RPC and DevServer return raw `die` text in production (paths, SQL with bound values). `RpcError` subclasses return 500 |
| 21 | Medium | `Lyn::Config` | Dev mode is fail-open: a missing `LYN_ENV` means detailed errors, HMR and Studio. `PLACK_ENV`/`MOJO_MODE` are ignored |
| 22 | Medium | Mojolicious integration | `remote_addr` is never passed, so every request looks like it comes from 127.0.0.1 (breaks per-IP rate limits and loopback checks) |
| 23 | Low | Static files | Dotfiles (`.env`, `.git/…`) are served from `public/`, and symlinks can escape the public root |
| 24 | Low | Responses | No default security headers (`nosniff`, frame-ancestors, referrer policy) |
| 25 | Low | Uploads | The client-supplied filename (path parts, control characters) is used verbatim in the documented storage key pattern |
| 26 | Low | Rate limiter | `rate_counts` buckets per (fn, IP) are never pruned, so memory grows without bound |
| 27 | Low | `/_lyn/health` | Exposes exact Perl and framework versions publicly |
| 28 | Low | Auth helpers | No helper to issue session cookies with `HttpOnly`/`Secure`/`SameSite`; no CSRF middleware despite client support |
| 29 | Low | Queue / FileStore | Persisted job payloads and cache files are written with the default umask (often world-readable) |
| 30 | Low | `RedisStore` | No read timeout, so a stalled Redis hangs the worker indefinitely |

---

## Details

### 1. Critical — SQLite CLI driver: NUL bytes corrupt statements and drop WHERE conditions
`Lyn::Db::Connection::_interpolate` inlines every bound value as a `'…'` literal and pipes the SQL to the `sqlite3` CLI over stdin. The CLI reads its input line by line as C strings, so a `\0` in a value discards the rest of that line. When a later value contains a newline, parsing resumes there, and **everything the app put between the two values disappears**. That includes the condition that scopes the query.

Proof of concept, verified against the old driver. The app always scopes to the current user:
```perl
Note->query->where('title', 'LIKE', $q)->where('user_id', $me)->where('tag', '!=', $tag)->get;
# $q = "%\0", $tag = "\n"  →  executes  ... WHERE "title" LIKE '%\n' ... with the user_id filter gone
# old driver: returns every user's rows;  fixed driver: only the caller's
```
The same mechanism silently truncates stored values, shifts `INSERT`/`UPDATE` columns, and strips `DELETE` conditions. Because quotes stay doubled, attacker text never escapes a literal, so dot-commands such as `.shell` could not be reached in testing. The CLI would still execute them if any future change broke quoting.

**Fix:** text values are now emitted as `CAST(X'<hex>' AS TEXT)`, so no quote, newline or NUL from user data ever reaches the CLI. Numbers keep strict validation. As defense in depth, the CLI runs with `-batch -bail -safe` (`-safe` blocks `.shell`, `.system`, `.load` and `ATTACH`, and is used when supported). Errors no longer echo the interpolated SQL.

### 2. Critical — Hardcoded fallback session secret
`Lyn::Auth->secret` falls back to `'lyn-dev-secret-change-in-production'`. Any production app that forgets `LYN_APP_SECRET` accepts sessions forged by anyone who has read the source, for example `{"id":1,"role":"admin"}`.

**Fix:** in production (`LYN_ENV=production`, `PLACK_ENV=deployment|production`, or `MOJO_MODE=production`) a missing secret, or one shorter than 32 bytes, is a hard error. Development keeps a fallback but warns once.

### 3. Critical — Lyn Studio enabled by default with no authentication
`Lyn::Config` sets `studio => 1` unconditionally. In production, `/_lyn/studio/api/*` exposes the project root path, every route, RPC and guard, redacted environment variables, the request profiler and queue job results. Its `POST /api/live/notify` lets an anonymous user push arbitrary payloads into **any** live channel, which spoofs realtime UI for every connected user. `GET /api/diagnostics` also re-`eval`s every `.lynp` file. The POST endpoints accept `text/plain` bodies, so they are cross-site request forgery (CSRF)-able even from a developer's browser.

**Fix:** `studio` now defaults to the `dev` flag. Studio answers only loopback clients that carry no `X-Forwarded-For`/`Forwarded` header, unless `studio_remote` is set. Mutating Studio calls require the `X-Lyn-Studio` header, which forces a CORS preflight. The Studio UI coerces job `percent` to a number.

### 4. High — `/_lyn/live` with no channels returns every event
`LiveHub::since($cursor, [])` treats an empty channel list as "all channels", and `_handle_live` validates only the channels that were named. `GET /_lyn/live` therefore dumps the full event buffer, private channels included, and ignores `allow()`.

**Fix:** a request with no channels returns an empty event list. The channel count per request is capped.

### 5. High — Live channels are allow-all and have no authorization
`LiveHub` starts with `allow_all => 1`, and nothing ties a subscription to the user who rendered the page. `Lyn::Queue` publishes progress, `result` and `error` for every job on `job:<id>` and lists all job IDs on `jobs`. Any visitor can follow both.

**Fix:** **signed live grants**. During SSR the server signs the exact channel list each island subscribes to (HMAC over channels and expiry with the app secret) and embeds the grant in the island state. `live.js` sends the grants with each poll. A channel is served only when a valid grant covers it, when it is explicitly public through `allow()`, or when an `authorize()` callback approves it for the current user. `allow_all` is now opt-in (`->allow_all(1)`). A new `->authorize($pattern, sub ($user, $channel, $req) { … })` hook covers per-user checks.

### 6. High — RPC endpoint is CSRF-able
`_handle_rpc` decodes `raw_body` as JSON whatever the `Content-Type`. A malicious page can submit `<form enctype="text/plain">` or `fetch(…, {mode:'no-cors'})` to `/_lyn/rpc`, and the browser attaches the victim's session cookie: no preflight is needed.

**Fix:** RPC requires the `X-Lyn-Rpc: 1` header. Every Lyn client (runtime, Studio, `Lyn::Service`, `AppTester`) already sends it, and a custom header forces a CORS preflight. Requests with `Sec-Fetch-Site: cross-site`, or an `Origin` that does not match `Host`, are rejected. `Lyn::Auth->csrf_middleware` adds opt-in double-submit protection for forms and endpoints. The client already sends `X-XSRF-TOKEN`.

### 7. High — Every lowercase sub is a public RPC
`Project::rebuild` registers **every** non-component sub as a server function, including helpers meant to be internal (`_hash_token`, `_load_secrets`) and `route()` endpoints. An endpoint declared `methods => ['DELETE']` with route parameters can therefore also be called through RPC with any arguments.

**Fix:** subs whose names start with `_` are private and never exposed. `route()` endpoints are reachable only through their HTTP route.

### 8. High — `auth('ability')` fails open
With no `set_auth_check` callback, `ServerRegistry::invoke` checks only that a user is logged in, so `auth('admin')` admits every authenticated user.

**Fix:** with no callback, a named ability must appear in the user's `role`, `roles` or `abilities` (or `can` must return true), and anything else is a 403. `auth()` with no ability, or `auth('authenticated')`, still means "logged in".

### 9. High — Endpoint guards incomplete
`_handle_endpoint` checks only that `$req->user` is defined. It ignores the ability and the custom `auth_check`, and it never enforces `rate_limit()`.

**Fix:** pages, RPCs and endpoints now share one guard, `ServerRegistry::authorize` and `::throttle`.

### 10. High — `auth()` on pages not enforced
The analyzer records `auth()` on components, but `render_page` never reads it, so `auth('admin'); sub AdminPage() {…}` renders for anonymous users.

**Fix:** page and layout `auth()` is enforced before rendering. The response is 401 or 403, or a redirect to the configured `login_path`.

### 11. High — SMTP header and command injection, no dot-stuffing
`to`, `from` and `subject` are interpolated straight into SMTP commands and headers. `"a@x>\r\nRCPT TO:<victim@y"` adds recipients, and CR/LF in `subject` injects headers. The body is not dot-stuffed, so a line containing only `.` ends `DATA` early and everything after it is executed as SMTP commands. That allows sending arbitrary mail from the app's relay (SMTP smuggling).

**Fix:** CR, LF, NUL, `<` and `>` in addresses are rejected. The subject is RFC 2047-encoded and stripped of CR/LF. Line endings in the body are normalized to CRLF and dot-stuffed. `Date` and `Message-ID` headers are added.

### 12. High — Service RPC signatures never verified, and replayable
`Lyn::Service->call` signs requests, but no server-side code checks `X-Lyn-Service-Sig`; the docs leave it to app code. The signature covers only the body, so a captured call can be replayed forever.

**Fix:** a timestamp header, `X-Lyn-Service-Ts`, is now signed over `"$ts\n$body"` and accepted within ±300 s. When a `service_secret` (or `LYN_SERVICE_SECRET`) is configured, the app verifies every signed RPC. With `require_service_signature`, which is the default on `--split=api` nodes, unsigned RPCs are refused.

### 13. Medium — Non-cryptographic randomness fallback
`_random_bytes` silently falls back to `rand()` when `/dev/urandom` cannot be read or returns a short read. That produces predictable CSRF tokens, salts and PKCE verifiers. Queue job IDs hash `time`, `$$` and `rand()`.

**Fix:** randomness comes only from `/dev/urandom` in a loop until the requested length is read, and dies otherwise. Job IDs use 96 random bits.

### 14. Medium — Weak PBKDF2 parameters and trusted iteration count
The default of 20,000 iterations is far below OWASP's 600,000. `verify_password` uses whatever iteration count the stored string contains, so 0 or 10⁹ is accepted.

**Fix:** the default is now 600,000 iterations (about 0.6 s in pure Perl on an M-series Mac). Stored counts are clamped to 1,000–10,000,000. The salt and digest format is validated. `needs_rehash()` is added.

### 15. Medium — Response header injection
`Lyn::Http::Response` copies header names and values verbatim, and `DevServer` writes them unchecked. A `Page->redirect($url)` or `Page->header(...)` value derived from user input that contains `\r\n` splits the response.

**Fix:** header names must be RFC 7230 tokens, and values have CR, LF and NUL removed in `Response::new`.

### 16. Medium — `javascript:` URLs in attributes
SSR `_lyn_render_attr` and client `applyAttr` escape quotes but not the URL scheme, so `<a href={$profile->{website}}>` with `javascript:alert(1)` is stored XSS.

**Fix:** URL-bearing attributes (`href`, `src`, `action`, `formaction`, `xlink:href`, `poster`, `cite`, `background`, `data`, `codebase`, `manifest`, `ping`) are neutralised to `about:blank#blocked` when the scheme is `javascript:`, `vbscript:` or a non-image `data:`. This happens on both server and client, and control/whitespace characters are ignored when the scheme is detected.

### 17. Medium — Island state JSON escaping
Only `</` is escaped inside `<script type="application/json">`. `<!--` can switch the HTML tokenizer into the script-data-escaped state, U+2028/9 break older parsers, and the `data-pe-state` island id is interpolated unescaped.

**Fix:** `<`, `>` and `&` are escaped as `<`, `>` and `&`, along with U+2028/U+2029, and the id is escaped too.

### 18. Medium — TLS certificates not verified
Perl 5.34 ships HTTP::Tiny 0.076, where `verify_SSL` defaults to **0**. `S3Disk` (signed URLs, uploaded file contents) and `Lyn::Service` (RPC payloads) can therefore be intercepted.

**Fix:** both use `verify_SSL => 1`, which can be overridden per disk or service for local MinIO or dev setups.

### 19. Medium — No request size limits
`Request::from_psgi` reads `CONTENT_LENGTH` bytes into memory unconditionally. DevServer reads unlimited headers and body with no timeout. RPC `batch` arrays and live channel lists are unbounded.

**Fix:** `max_body_size` (default 10 MiB) returns 413, and the multipart limit follows it. RPC batches are capped at 25 and live channels at 32. DevServer enforces at most 100 headers of 8 KiB each, the body limit, and a 30 s socket timeout.

### 20. Medium — Internal error details leak in production
Batch RPC returns `"$err"` for every failure, even in production, including file paths, line numbers and Db errors that contain the full SQL. DevServer returns raw `$@`. `Lyn::RpcError`, `AuthError` and `RateLimitError` are not `HttpError` subclasses, so they surface as 500 instead of their status.

**Fix:** one error mapper serves both the single and batch paths. In production, unknown errors read "Internal server error" (and are logged to STDERR). Every `Lyn::RpcError` keeps its status. DevServer returns a generic 500.

### 21. Medium — Dev mode is the default
With `LYN_ENV` unset, the app runs in dev mode: detailed errors, HMR polling, reloads on file change, and (before #3) Studio. PSGI deployments usually set `PLACK_ENV=deployment` rather than `LYN_ENV`.

**Fix:** production is also detected from `PLACK_ENV` (`deployment`/`production`) and `MOJO_MODE=production`.

### 22. Medium — Mojolicious bridge loses the client IP
`/_lyn/*` requests bridged from Mojolicious are built without `remote_addr`, so every client appears as `127.0.0.1`. That collapses per-IP rate limits into one bucket and would satisfy any loopback check.

**Fix:** the bridge passes `$c->tx->remote_address` and the forwarding headers.

### 23. Low — Static server serves dotfiles and follows symlinks
`_serve_static` rejects only `..`. `public/.env`, `public/.git/config` and similar files are served, and a symlink inside `public/` can point anywhere.

**Fix:** any path segment that starts with `.` returns 404, except `.well-known`. The resolved real path must stay inside the real public root.

### 24. Low — No default security headers
**Fix:** every response gets `X-Content-Type-Options: nosniff`, `Referrer-Policy: strict-origin-when-cross-origin` and `X-Frame-Options: SAMEORIGIN` unless the app sets them. This can be turned off with `security_headers => 0`.

### 25. Low — Upload filenames used verbatim
`UploadedFile->filename` returns the raw client value, which can contain directory parts, backslashes or control characters. The documented pattern `'avatars/' . time() . '-' . $file->filename` then creates nested keys or fails with a 500.

**Fix:** `filename` returns a sanitized basename, and `client_filename` keeps the raw value.

### 26. Low — Unbounded rate-limit buckets
**Fix:** stale buckets are swept periodically and the number of tracked keys is capped.

### 27. Low — `/_lyn/health` version disclosure
**Fix:** production returns `{ ok: true }` only.

### 28. Low — Missing secure-cookie and CSRF helpers
**Fix:** `Lyn::Auth->session_cookie($token, %opts)` builds `Set-Cookie` with `HttpOnly; SameSite=Lax; Path=/`, plus `Secure` outside dev. `Lyn::Auth->csrf_middleware` provides double-submit `XSRF-TOKEN` protection for unsafe methods.

### 29. Low — World-readable persisted data
**Fix:** queue job files and FileStore cache files are created with mode 0600, and their directories with 0700.

### 30. Low — Redis read timeout
**Fix:** `SO_RCVTIMEO` and `SO_SNDTIMEO` are set from `timeout`.

---

## Not changed (by design, documented)
- `html={…}` and `raw_html()` render trusted HTML on purpose. Never pass user input to them.
- `Page->redirect($url)` does not restrict the target, so validate user-supplied return URLs in app code.
- Stateless signed sessions cannot be revoked before `_exp`. Keep the TTL short, or rotate `LYN_APP_SECRET` to revoke all sessions.
- `rate_limit()` keys on the client IP. Behind a reverse proxy, set `REMOTE_ADDR` correctly (for example with Plack's ReverseProxy middleware).
- User uploads saved under `public/` share the app's origin. Serve them from a separate domain or bucket, or force `Content-Disposition: attachment`, for HTML and SVG content.

---

## Resolution (same pass)

All 30 findings are fixed on branch `security-hardening-1`.

- **Tests:** `prove -l t` reports 187 passing tests across 6 files (138 before). The new `t/06_security.t` holds 48 regression checks, each tagged with its finding number. The #1 tenant-filter proof of concept leaks the other user's row on the old driver and not on the fixed one.
- **Smoke test:** `lynp serve examples/taskboard` checked with curl. Live polls without a grant get 403 and with the SSR grant get 200; a `text/plain` CSRF RPC gets 403; Studio through a proxy header gets 403; chunked bodies get 501; `nosniff` and frame headers are present.
- **Browser runtime:** `runtime/dist` was rebuilt (`node runtime/build.mjs`) for the `lyn.js` URL sanitizer and the `live.js` grants.
- **Docs:** new `docs/security.md` (production checklist and enforced behaviors). `live.md`, `live-and-uploads.md`, `auth-and-middleware.md`, `microservices.md`, `getting-started.md`, `studio-lsp-testing.md`, `uploads-and-storage.md` and `README.md` are updated.

### Behavior changes for existing apps
1. **Production needs `LYN_APP_SECRET`** (32 bytes or more) as soon as anything is signed, live islands included.
2. **Live channels are deny-by-default.** Channels rendered by pages work through signed grants. Channels polled by hand need `allow()` or `authorize()`, and `allow_all(1)` restores the old behavior.
3. **Studio is dev-only and localhost-only**, and its POSTs need `X-Lyn-Studio: 1`.
4. **RPC needs `X-Lyn-Rpc: 1`.** Lyn's own clients already send it, so only hand-rolled clients (curl, other languages) must add it.
5. **`_private` subs and `route()` endpoints are no longer RPC-callable.**
6. **`auth('ability')` without `set_auth_check` now checks `role`/`roles`/`abilities`/`permissions`.** Before, any logged-in user passed.
7. **`/_lyn/health`** returns only `{ok, framework}` in production, and `/_lyn/hmr` is dev-only.
8. **`Lyn::Service` signatures include a timestamp.** Both sides must run this version.
