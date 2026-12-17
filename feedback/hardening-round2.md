# Hardening round 2 (H-36 to H-53): lyn-perl

- **Date:** 2026-12-17
- **Branch:** `hardening-round-2`, from v0.7.0 (`8b5c97d`)
- **Starting point:** `feedback/hardening-baseline.md` (H-01 to H-35).
- **Tests:** `t/22_hardening_round2.t` and `t/23_hardening_round2_server.t`. Every subtest fails on v0.7.0, except
  "sessions of an authenticate callback work as before", which checks that a fix doesn't go too far.

## Findings

Test names are the subtests of `t/22` (`t/23` where it says so). The most serious findings are in bold.

| Item | Finding | Fix | Test |
|---|---|---|---|
| **H-13 Guards** | `auth('admin');` written inside a `sub`, or after POD or a heredoc, did nothing and left the page or function public. So did a second `auth()`, one with code after it, one with no `sub` below it, and `# @[Auth(...)]` or a misspelled `# @[...]` comment. `rate_limit` with unreadable numbers meant the default limit. `auth('')` meant "signed in", `permission('a', 'b')` checked one key, and `admin(abilty => ...)` none. | Compile errors; POD is skipped; an annotation that runs dies (`Compiler/Analyzer.pm`, `Runtime/Helpers.pm`). | "a guard inside a sub, after POD...", "a guard that would be dropped...", "a guard that would be weaker than it looks..." |
| **H-13 Layouts** | With `sub Layout` in both `pages/layout.lynp` and `pages/admin/layout.lynp`, the first replaced the second and its `auth('admin')`: every page under `/admin` was public. | Compile error (`Project.pm`). | "every guard is enforced on every target..." |
| **H-13 Targets** | `auth()` on a component inside a page or on `not_found`, and `rate_limit` on a page or layout, never ran. `admin(ability => ...)` held in the console only: the endpoint or server function itself was open. | Enforced, or a compile error where it can't be (`Http/App.pm`, `Compiler/PerlEmitter.pm`, `Runtime/ServerRegistry.pm`). | the same |
| H-13 Paths | `/reports/` was served as `/reports`, but a middleware that checks `$req->path eq '/reports'` saw another path and let it through. | Middleware sees the path without the slash (`Http/App.pm`). | "a slash at the end does not get a request past..." |
| **H-45 Login leak** | `Auth->login` set a process-wide user: the next visitor of the same worker was signed in as that user. The last page, cached permissions and `Permissions->grant` stayed too. | Local to each request (`Http/App.pm`, `Auth.pm`, the adapters). | "a login made while the app starts...", "permissions granted during a request...", "a login in one request is not the user of the next request", "the page of the last request...", "permissions revoked by another process..." |
| **H-45 RBAC escalation** | Anyone let into the Admin Console could give their own role `*`, or put the id of a role not created yet into a group. | Access Control needs an administrator or `admin.rbac`, whose holders can't touch more than they hold (`AdminPanel.pm`). | "a limited admin cannot raise their own access" |
| **H-45 Unconfigured console** | Without `ability`, `guard` or `authenticate`, any account of the `users` table could sign in. (Production refuses to start that way unless `LYN_ADMIN_PASSWORD*` is set.) | Only administrators. | "without an ability the console needs an administrator" |
| **H-48 Bundle** | Every pure helper of a file was sent to the browser, also those only the server uses (`_api_key()`). A pure function with a `rate_limit` ran in the browser, without the limit. | Only helpers that browser code reaches are sent; rate limited functions stay on the server (`Compiler/JsEmitter.pm`). | "helpers only the server uses...", "a rate limited function is not compiled into the browser" |
| **H-53 Live channels** | The grant a page gets for its channels worked for 12 hours for anybody, also after a sign-out or a lost permission. | Tied to the user and to the page's guards (`Runtime/LiveHub.pm`). | "live channels end with the session and the permission" |
| **H-53 Revocation** | `Cache->flush` (the docs show it as an hourly task) made revoked sessions and used nonces valid again. "Sign out everywhere" was forgotten after 30 days. A Redis that didn't answer meant "not revoked". | `keep => 1` entries survive a flush; 400 days; an error. | "emptying the cache keeps sign-outs...", "... outlives a 90 day session", "Redis: a reply that never comes..." |
| H-53 Console sessions | They went on after the account was removed or demoted, or its password changed. | The account is read again on every request. | "an admin session ends with the account...", "... from LYN_ADMIN_PASSWORD..." |
| **`--split=api`** | `lynp serve --split=api` built the app before it set the role, so unsigned calls were accepted. | Set first (`Cli.pm`). | "lynp serve --split=api requires signed calls" |
| **`LYN_ENV=prod`** | Counted as development: detailed errors, Studio, dev secret. | It is production (`Env.pm`). | "LYN_ENV=prod is production" |
| **H-36 Passwords** | Core `Digest::SHA` hashes a long HMAC key again in every round: 1 MB took 1.7 s per 1,000 iterations, and the default is 600,000. One sign-in request could hold a worker for minutes. | Hashed once first, as HMAC defines it, so stored hashes stay valid (`Auth.pm`). Login bodies: 64 KB. | "a long password costs no more than a short one" |
| **H-36 Validation** | The `numeric` rule took 100 s for 80,000 digits and a letter, `trim` 0.9 s for 80,000 spaces. The browser's number test was quadratic too. | Linear patterns (`Runtime/Helpers.pm`, `runtime/perl.js`). | "validation and trimming...", "comparing long digit strings..." |
| **H-37 Server** | A client that hung up during the answer ended `lynp serve` (SIGPIPE). One idle connection blocked everybody. | A `select` loop, 30 s for a request to arrive, 100 connections (`Http/DevServer.pm`). | `t/23`: "a client that hangs up...", "slow clients...", "the number of open connections..." |
| H-37 Parsing | Bare LF, folded headers and repeated `Host`/`Content-Length` were accepted. `X_Forwarded_For` looked like `X-Forwarded-For`. Repeated headers replaced each other. | Refused; dropped; joined. | `t/23`: "ambiguous requests...", "repeated headers..." |
| **H-47 Races** | 8 processes accepted one nonce 3 times, 300 increments counted 50, and 4 workers ran 10 jobs 40 times. Rate limits were per process. | `Cache->add`, locked counters, jobs reserved under a lock, limits shared through the cache (`Cache.pm`, `Queue.pm`, `Service.pm`). | the four "H-47" subtests |
| H-45 Console sign-in | No limit per account, and an IPv6 /64 had 2^64 addresses to try from. The localhost picker answered any `Host` (DNS rebinding). | 30 per account in 15 minutes; /64 counted as one, for `rate_limit` too; local host names only. | "admin login attempts are limited per account too", "an IPv6 network counts as one address", "dev sign-in..." |
| H-45 Inspector | The access inspector returned the whole `users` row. | Id, name, email, role. | "the access inspector..." |
| H-39 Caching | Signed-in pages and answers had no `Cache-Control`. | `private, no-cache`; RPC `no-store`. | "what is made for one visitor..." |
| H-38 Cookies | A second `Set-Cookie` replaced the first, such as the one that ends the session. | Both are sent (`Http/Response.pm`). | "two cookies in one response are both sent" |
| Proxies | No way to name a trusted proxy, so behind one all visitors shared a rate limit. Dev tools knew three proxy headers only. | `trusted_proxies`; fifteen headers. | "trusted_proxies...", "dev tools refuse requests..." |
| H-40 Logs and errors | Error text could forge log lines and GitHub annotations. SQLite errors held the bound values. Job errors reached browsers in production. | Escaped; left out; "The job failed". | the three "H-40" subtests |
| H-44 CSV | Exported cells could be formulas. | Leading `'`; plain numbers stay. | "exported cells are not formulas" |
| H-48 Output | A `style` map value could add declarations (`red; position: fixed`). `</script x>` in a handler's text ended the inline script. `$h->{a}{b}` became broken JavaScript (left open in round 1). | Dropped; escaped; compiled. | the "H-48" subtests |
| H-43, H-50 Files | Cache and queue temporary files had guessable names and followed symlinks. `LocalDisk` wrote through a dangling symlink. `lynp new` overwrote files. | `O_EXCL` and random names; refused; kept. | "cache and queue files...", "nothing is written through a dangling symlink..." |
| SMTP | A server that hung up counted as "delivered"; one that stalled blocked for good. | Errors and timeouts (`Mail.pm`). | "SMTP: a server that hangs up..." |
| H-52 CI and package | Actions were pinned to tags, and checkout kept its token. `make manifest` would have listed `.env` and databases. | Commits, `persist-credentials: false`, `MANIFEST.SKIP`. | "actions are pinned..." |

## Upgrade notes

1. **Guards that did nothing are compile errors.** Run `lynp check`. Look at every function it names: until now it was
   not protected, or less than it looked. `auth()` and the others must stand directly above the `sub`, with their
   arguments written out as strings and numbers, not constants. This includes guards on `_private` subs.
   Layouts and pages with a guard need a component name of their own.
2. **Admin Console, who may enter.** Without `ability`, `guard` or `authenticate`, only the `LYN_ADMIN_*` account and
   administrators: role `admin`, `super`, `superadmin`, `super_admin` or `owner`, or the `admin` ability.
3. **Admin Console, Access Control.** Others need the new permission `admin.rbac`, and can't manage what they don't hold.
   A group can't be given a role that doesn't exist (422).
4. **Admin Console, sessions.** They end when the account is removed or its password changes. Everybody has to sign in
   once after the upgrade, except accounts from `authenticate`. Sign-in is limited to 30 attempts per account in 15 minutes.
5. **Live channels** answer 403 after a sign-out, for another user, or when the page's guard refuses. Pages opened
   before the upgrade go on with their old grant for up to 12 hours. `LiveHub->verify_grants` takes an array reference.
6. **A function with a `rate_limit`** can't be called in reactive markup (compile error): use `call()` or a handler.
7. **`Auth->login`**, `Permissions->grant` and `resolve_using` called during a request hold for that request only. To
   stay signed in, set a session cookie. A login made while the app starts no longer applies to web requests.
8. **`lynp serve --split=api`** refuses unsigned calls: set `LYN_SERVICE_SECRET` on both sides.
9. **`LYN_ENV=prod`** is production, so it needs `LYN_APP_SECRET`.
10. **`Cache-Control: private, no-cache`** is the default for requests with a cookie, an `Authorization` header or a
    user. A header you set wins.
11. **`Cache->flush`** keeps session revocations and used nonces. A Redis that doesn't answer is an error.
12. **Rate limits** hold across processes with a shared cache store, and count an IPv6 /64 as one client.
13. **`lynp serve`** refuses ambiguous requests, `Transfer-Encoding` and header names with `_`.
14. **Job errors**: in production `job_progress` says "The job failed". `failed_jobs` has the text.
15. **Guards that now run.** `auth()` on a component inside a page leaves it out for visitors it refuses, a guarded
    `not_found` page or layout gives them the plain 404, `rate_limit` works on pages and layouts, and
    `admin(ability => ...)` also guards calls to the endpoint or server function outside the console.
16. **`$req->path`** has no slash at its end any more (except `/`), also when the client sent one.
17. **`style` maps** drop values with `;`, braces or comments. CSV text cells that look like formulas start with `'`.

## Left open

- By agreement for all ports, guards check calls from outside: a guarded function that a page calls while it renders
  runs. The docs say so now.
- The shared `runtime/lyn.js` still accepts such style values when the browser renders again. It is also behind the
  Lyn PHP copy: no `URL_ATTRS`/`IMAGE_ATTRS` handling of `data:`. Both are changed in lyn-php first.
- Other guarded or server-only functions in reactive markup still compile to JavaScript that doesn't parse. Nothing
  leaks, but the component's buttons don't work.
- The limit per account lets somebody block another person's console sign-in for 15 minutes at a time. With a shared
  store, successful sign-ins count too.
- Environment names such as `staging` count as development.
- A proxy on the same machine that sends no forwarding header at all (nginx's bare `proxy_pass`) looks like a local
  client to the dev tools. Use production mode behind a proxy.
- `studio_remote` with impersonation gives anyone on the network any account, in development.
- App sessions go on after a password change unless the app calls `revoke_user_sessions`, as documented.
- Live grants don't repeat checks made in a page's own code. Islands embedded in Mojolicious or Dancer2 get grants that
  aren't tied to a user, because those apps may poll without one.
- Endpoints accept JSON up to `max_body_size` (10 MiB), which the core JSON parser needs about 5 s for. `1e999` is Inf.
- The language server runs `use` and `BEGIN` of the files it checks, as `perl -c` does.
- A job whose worker died stays "running".

## Verification

- `prove -l t` with Perl 5.34.1. Perl 5.38 and 5.44 were not run here; CI runs them.
- `node runtime/build.mjs`: only `perl.js` changed in `runtime/dist`.
- `lynp check` on the four examples: no errors.
- Not tested: a real Redis, Mojolicious, Dancer2, Plack and SMTP servers (simulated ones only), and the changed workflow
  on GitHub.
