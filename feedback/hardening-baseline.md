# Hardening baseline (H-01 to H-35): lyn-perl

- **Date:** 2026-12-16
- **Branch:** `common-hardening` (from `main` @ `b88e4fc`; not committed)
- **Checklist:** the cross-port baseline (the union of the fixes that landed in at least one of the six Lyn ports).
  This repo's own earlier audit is `feedback/feedback1.md`; items it already fixed are marked Met.
- **Result:** 12 Met, 22 Gap (all fixed), 1 N/A.
- **Tests:** `prove -l t` passes: 20 files, 756 tests (657 before). The new `t/17_hardening_baseline.t` has 96
  checks tagged by item number. Its runtime part runs `runtime/dist/lyn.js` and `runtime/perl.js` under Node,
  and it fails against the old runtime. The runtime was rebuilt with `node runtime/build.mjs`.
- **Smoke test:** `lynp serve examples/taskboard`, checked with curl. Studio answered 200 with a local `Host` and
  403 with `Host: evil.example`. A cross-site `text/plain` RPC got 403. Pages carry COOP and the frame headers.

## Items

| Item | Before | What changed | Test |
|---|---|---|---|
| H-01 Dev tools local only | Gap: Studio had no Host (DNS rebinding) or cross-site check. HMR answered any peer. `studio => 1` worked in production. | `Http/App.pm` `_dev_tool_allowed`, used by Studio and `/_lyn/hmr`, checks: loopback peer, no proxy headers, a local `Host` (`localhost`, `*.localhost`, `127.x`, `[::1]`), and no cross-site `Sec-Fetch-Site`/`Origin`. `Config.pm` forces `studio` off in production. There is no CORS layer and no dev proxy. | t/17 H-01 (8) |
| H-02 Production explicit, no debug output | Gap: `"dev": true` in `lyn.json` (or `hot()`) turned on detailed errors, HMR and Studio in production. | `Config.pm`: production always sets `dev = 0` and warns. `App->hot` does nothing in production. Error bodies were already generic in production (feedback1 #20). | t/17 H-02 |
| H-03 No known secret | Gap: development fell back to the constant `lyn-dev-secret-change-in-production`. | `Auth.pm`: the dev secret is random. `App->new` keeps it per project in `.lyn-cache/dev-secret` (mode 0600, directory 0700). With no file it is random per process. Production still refuses a missing or short (<32 B) secret. | t/17 H-03 (6) |
| H-04 Health hides versions | Met (feedback1 #27). | No change. | existing t/06 |
| H-05 Security headers | Gap: no COOP and no HSTS option. | `App.pm`: `Cross-Origin-Opener-Policy: same-origin` is a default (the app can override it). A new `hsts` config sends `Strict-Transport-Security`, only on HTTPS. `Request->is_secure` reads `psgi.url_scheme`. | t/17 H-05 (5) |
| H-06 Request limits | Gap: there was a 10 MiB body cap only. RPC JSON had no smaller cap, and JSON depth and form field counts were unbounded. | `max_json_body` (default 1 MiB) gives 413 on RPC. `Request->json` uses `max_depth(64)`. Urlencoded and multipart bodies are capped at 1000 fields or parts (413). | t/17 H-06 (5) |
| H-07 CSRF on state-changing requests | Gap: `route()` endpoints accepted cross-site form, multipart and text/plain POSTs. `csrf_middleware` was opt-in. | `App.pm` `_handle_endpoint` rejects unsafe methods when `Sec-Fetch-Site` is `cross-site` or `Origin` is another host (403). Requests without `Origin` (webhooks) pass. A new `trusted_origins` config admits other front ends, for RPC too. | t/17 H-07 (5) |
| H-08 Header splitting | Met (feedback1 #15: CR/LF/NUL stripped from every header, cookie values validated). | No change. | existing t/06 |
| H-09 Open redirects | Gap: `Response->redirect` and `Page->redirect` accepted any URL. A page guard on `//evil.example` produced `next=//evil.example`. | `Response->is_local_url`. `Response->redirect` and `Page->redirect` refuse `scheme:`, `//host`, `/\host` (also when hidden by tabs or newlines) unless given `allow_external => 1`. The login `next=` collapses leading slashes. No route matches `//host/path` as `/path`, and there is no trailing-slash redirect. | t/17 H-09 (12) |
| H-10 Static files | Met (feedback1 #23: `..`, control chars, backslash, dotfiles and symlink escapes blocked; no second decode). | No change. | existing t/06 |
| H-11 Session cookies, rotation, logout | Gap: cookie flags were fine, but logout could not invalidate a stateless token server-side. | `Auth.pm`: tokens get `_jti` and `_iat`. New `revoke_session($token)` and `revoke_user_sessions($id)` use `Lyn::Cache` until the token expires. `decode_session` rejects revoked tokens. `session_middleware` keeps the token on the request. Admin logout revokes its cookie. A fresh token is issued at every login. | t/17 H-11 (5 + 2 admin) |
| H-12 Client IP | Met: only `REMOTE_ADDR` is used. Forwarding headers are never trusted; the docs say to use Plack ReverseProxy. | No change. | n/a |
| H-13 Guards fail closed | Met (feedback1 #8–#10: shared guard for pages, RPC and endpoints; default-deny abilities). | No change. | existing t/06, t/14 |
| H-14 Rate limiting bounded | Gap (partial): the RPC and endpoint limiter was bounded, but admin login buckets grew per IP without limit. | `AdminPanel.pm` `_login_rate_attempt` sweeps idle buckets at 10,000 keys and refuses new ones when the table is still full. | t/17 H-14 |
| H-15 Passwords | Gap: unknown admin users were checked against a 1,000-iteration dummy hash (a timing oracle for which emails exist), and there was no rehash-on-login. | `AdminPanel.pm`: the dummy hash uses the default 600k iterations and can never match. A successful DB login upgrades a hash for which `needs_rehash` is true. PBKDF2 600k, clamped stored counts and constant-time compare were already in place. | t/17 H-15 (5) |
| H-16 Constant-time compares, CSPRNG | Met: `secure_compare` and `_const_eq`, `/dev/urandom` only. | Tidy-up: SMTP `Message-ID` now uses CSPRNG bytes instead of `rand()`. | (no behaviour test) |
| H-17 Token purpose | Gap: `encode_session` tokens had no purpose, so an admin-console token and an app session token were interchangeable. | `encode_session(..., purpose => ...)` signs `_p` (default `session`). `decode_session(..., purpose => ...)` must match. The admin console uses `lyn.admin`. `sign_value` (live grants) already had a purpose. | t/17 H-17 (3) |
| H-18 Service signatures | Gap: the signature covered only the timestamp and body, with no nonce (replay within 5 min), no method or path, and production `--split=api` started without a key. | `Service.pm`: HMAC over `lyn-svc-v2`, method, path, ts, nonce and body. New `signed_headers`. `verify_request` requires a nonce and accepts each one once (`Lyn::Cache`). `App->new` refuses `--split=api` in production without `LYN_SERVICE_SECRET`. | t/06 #12 (updated, +3), t/17 H-18 (2) |
| H-19 Live channels | Met (feedback1 #4/#5: deny by default, signed grants, `job:*` not public, empty channel list returns nothing). | No change. | existing t/06 |
| H-20 OAuth | N/A: Lyn Perl has only `oauth_authorize_url` and `pkce_pair`, with no callback, account linking or email handling. | No change (see Open items). | n/a |
| H-21 Mass assignment | Gap: `Lyn::Db::Model->create`/`update_by_id` wrote any key given. | `Db.pm`: `fillable` / `guarded` with names normalized (trim, lower-case, non-word characters removed, which matches `quote_ident`). A model with neither dies. No dynamic method dispatch from input exists (registry-only RPC, Studio actions allow-listed). | t/17 H-21 (3), t/05 model updated |
| H-22 SQL | Met (feedback1 #1: identifiers sanitized, values hex-cast for the CLI driver, placeholders for DBI). There is no transaction API, so the transaction part is N/A. | No change. | existing t/06 |
| H-23 Validation | Gap: `min:`/`max:` compared string length even with `int`/`numeric`, and unknown rules passed silently. | `Helpers.pm` `validate`: with `int`, `integer` or `numeric`, min/max compare the number. An unknown rule dies with its name. `integer` and `boolean` are accepted as aliases. | t/17 H-23 (7) |
| H-24 RPC arguments | Gap: non-array `args` were silently ignored, and extra or missing args ended as a Perl 500. | `ServerRegistry->invoke`: `args` must be an array. The count must fit the declared signature (from `Analyzer` `has_signature`), or the call gets a 400. Perl has no declared types to coerce. Results are only what the sub returns, with no state round-trip. | t/17 H-24 |
| H-25 URL attributes, `navigate()` | Gap: `srcset` was unchecked, `on*`/`srcdoc` could be bound from data (SSR and client), and `navigate('javascript:…')` ran script. | SSR `_lyn_render_attr` and client `applyAttr` drop `on*`/`srcdoc` and check every `srcset` URL. `lyn.navigate` (`pageUrl`) and `nav.js navigate` refuse script-capable schemes and report a `lyn:error`. | t/17 H-25 (5) + Node harness |
| H-26 Prototype pollution | Gap: compiled `$h->{$k}{$x} = $v` became `h[k][x] = v`, and runtime `put`/`copy`/reactive writes used plain assignment. | `PerlToJs.pm`: computed keys go through the new `pl.pk()` (`perl.js`), which maps `__proto__`/`constructor`/`prototype`. `lyn.js`: own-key reads in the reactive proxy, and `setKey` (defineProperty) in `put`, `copy` and reactive `set`. | t/17 H-26 (2) + Node harness |
| H-27 State JSON escaping | Met (feedback1 #17). Invalid UTF-8 encodes without dying (probed). | Tidy-up: the admin console's inline JSON also escapes `&` and U+2028/9. | existing t/06 |
| H-28 SMTP | Met for what exists: CR/LF rejected or stripped, RFC 2047 subject, dot-stuffing, bare LF normalized. The SMTP driver has no AUTH and no TLS, so STARTTLS and cert verification are N/A. | No change (see Open items). | existing t/06 |
| H-29 Uploads | Gap: the filename was sanitized, but the documented key pattern used the client name and extension, and there was no content sniffing. | `UploadedFile.pm`: `sniffed_extension` (magic bytes, fixed allow-list, `txt` for markup-free text) and `safe_store_name(allow => [...])` (random hex + sniffed extension, 422 otherwise). Docs and llms.txt use it. | t/17 H-29 (5) |
| H-30 Storage | Gap: `LocalDisk->put` and `UploadedFile->save_to` used the default umask (often 0644/0755). | 0600 files and 0700 directories by default. Override with `file_mode`/`dir_mode` (LocalDisk) or `mode`/`dir_mode` (`save_to`). Traversal and symlink checks and S3 expiry clamping were already in place. | t/17 H-30 (5) |
| H-31 Outbound HTTP | Met (feedback1 #18: `verify_SSL => 1` and timeouts on S3 and Service, S3 keys encoded, `.`/`..` rejected). | No change. | existing t/06, t/11 |
| H-32 SECURITY.md | Gap. | New `SECURITY.md`: GitHub private vulnerability reporting for lynjsx/lyn-perl, supported versions, scope. No personal email. | t/17 |
| H-33 Dependabot | Gap. | New `.github/dependabot.yml`: npm, weekly. CPAN is not a Dependabot ecosystem, and there is no `.github/workflows`. | t/17 |
| H-34 .gitignore | Gap: no secret or coverage patterns. | Added `.env`, `.env.*` (except `.env.example`), `*.pem`, `*.key`, `*.p12`, `*.sqlite*`, `*.db`, `storage/`, `dev-secret`, `cover_db/`, `coverage/`. No tracked file matches. | t/17 |
| H-35 Dependency audit | Met. `npm audit --omit=dev`: 0 vulnerabilities (full `npm audit`: 0). `cpan-audit` is not installed, so it could not run. `cpanfile` lists no CPAN runtime dependencies (core modules on Perl ≥ 5.34 only). | No change. | n/a |

## Upgrade notes

1. **Models must declare `fillable` or `guarded`.** `Lyn::Db::Model->create`/`update_by_id` die otherwise. Add
   `sub fillable { qw(title body) }` (or `sub guarded { qw(id) }` to keep the old open behavior minus `id`).
2. **External redirects need opting in.** `Page->redirect('https://…')` and
   `Lyn::Http::Response->redirect('https://…')` die unless given `allow_external => 1`. The page form is
   `Page->redirect($url, 302, allow_external => 1)`. Relative paths are unchanged.
3. **Cross-site POST/PUT/PATCH/DELETE to `route()` endpoints get 403.** Webhooks without `Origin` are
   unaffected. A separate front end on another origin must be listed in `trusted_origins` in `lyn.json`.
4. **Service signatures changed format.** Both sides need this version. Third-party verifiers must use
   `verify_request(..., nonce => , method => , path => )`. A production `--split=api` node needs `LYN_SERVICE_SECRET`.
5. **Existing session cookies become invalid once** after the upgrade (they have no purpose), so users sign in again.
   Tokens made with `encode_session` for other uses should pass a `purpose =>` and decode with the same one.
6. **RPC calls with the wrong number of arguments get 400**, where they used to get a 500. Non-array `args` gets 400.
7. **`validate()`**: `min:`/`max:` next to `int`/`numeric` now bound the value, not the length. Unknown rule names
   die, so check for typos.
8. **RPC bodies above 1 MiB get 413** (`max_json_body`). Request JSON deeper than 64 levels is treated as invalid.
   Forms with more than 1000 fields get 413.
9. **Files written by `LocalDisk` and `save_to` are 0600** (directories 0700). Pass `file_mode => 0644,
   dir_mode => 0755` (or `mode =>` for `save_to`) if nginx or another user serves them.
10. **Production ignores `dev`/`studio` flags** and `hot()`. **HMR is loopback-only** like Studio
    (`studio_remote` lifts both).
11. **Data-bound `on*`/`srcdoc` attributes are dropped** in SSR and the browser. Use `onClick={sub { … }}` handlers.
12. **Dev sessions survive restarts** through `.lyn-cache/dev-secret`. `lynp cache:clear` deletes it, which signs
    dev users out.

## Left open

- **SMTP has no TLS or AUTH.** The driver talks plain SMTP to a local or trusted relay. If AUTH is added, it must
  require STARTTLS with certificate verification (H-28). Until then, use a local relay or an API mail service.
- **OAuth flow (H-20).** Only the authorize-URL and PKCE helpers exist. Apps that build the callback should bind
  `state` with `Lyn::Auth->sign_value('oauth.state', …)`, use it once, and only link provider-verified emails.
  A framework callback helper would be new feature work.
- **Revocation and nonce caches are per process by default** (`Lyn::Cache` MemoryStore). Multi-process
  deployments must configure FileStore or Redis. This is documented, but the default can't be both shared and
  dependency-free.
- **HSTS and `is_secure` trust only `psgi.url_scheme`.** Behind TLS-terminating proxies, apps need Plack
  ReverseProxy (or similar) for HSTS to apply. There is no framework `trusted_proxies` setting (H-12 is met by
  never trusting forwarding headers).
- **`srcset` is split on every comma**, so a `data:image` candidate inside `srcset` breaks (it is not unsafe).
- **DevServer does not percent-decode `PATH_INFO`.** It is not a security issue (no second decode), but it
  differs from PSGI servers.
- **`cpan-audit` was not run** because it is not installed on this machine. Exposure is limited to the Perl
  interpreter and its core modules.
