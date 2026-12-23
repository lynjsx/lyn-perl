# JSON Endpoints, Validation & Middleware

## Defining HTTP Endpoints (`route`)

Annotate any lowercase `sub` in a `.lynp` file with `route(...)` to expose a JSON, HTML, or multipart HTTP endpoint:

```perl
# ui/api/orders.lynp
route('/api/orders', methods => ['GET']);
sub list_orders($req) {
    my $status = $req->query('status');
    my $q = Db->table('orders')->order_by('id', 'DESC');
    $q->where('status', $status) if defined($status) && length($status);
    return { orders => $q->get };
}

route('/api/orders/:id', methods => ['POST', 'PATCH']);
auth('orders:write');
rate_limit(max => 30, per => 60);
sub update_order($req, $id) {
    my $clean = validate($req->json, { status => 'required|in:pending,paid,shipped' });
    return Order->update_by_id(int($id), { status => $clean->{status} });
}
```

Returning a hashref or arrayref automatically serializes as `application/json`. Return `Lyn::Http::Response` to control status codes or headers:

```perl
route('/api/ping', methods => ['GET']);
sub api_ping() {
    return Lyn::Http::Response->json({ ok => JSON::PP::true, perl => "$^V" },
        status  => 200,
        headers => { 'Cache-Control' => 'no-store' },
    );
}
```

A number is sent as JSON writes it: an integer keeps all its digits (`9007199254740993`), a float its shortest form
that reads back as the same value (`0.30000000000000004`). NaN and infinities have no JSON form: they are sent as
`null`.

### Typed arguments

```perl
route('/api/notes/:id', methods => ['GET']);
params(id => 'int', limit => 'int');
sub show_note($id, $limit = 10) { ... }        # /api/notes/x: 404, ?limit=lots: 400

params(qty => 'int');
sub add_to_cart($sku, $qty) { ... }            # a server function: '3' arrives as 3, 'many' is a 400
```

Arguments are filled by name from the path, the query, the JSON body, then the form.

## The Request (`$req`)

| Method | Gives |
| --- | --- |
| `$req->method` | `GET`, `POST`, ... |
| `$req->path` | The path, without a trailing slash, URL-decoded (see below) |
| `$req->query('tag')` | A query parameter: the last one when the key comes several times; `undef` when missing |
| `$req->query_all('tag')` | All of them, in order: `?tag=a&tag=b` gives `('a', 'b')`; `?tag[]=a&tag[]=b` is `query_all('tag[]')` |
| `$req->query` | All parameters as a hashref (the last value of each key) |
| `$req->param('email')` | A form field (`application/x-www-form-urlencoded` or `multipart/form-data`) |
| `$req->param_all('ids')` | All values of a repeated form field |
| `$req->form` | All form fields as a hashref |
| `$req->file('avatar')` / `$req->files` | Uploaded files (`->filename`, `->content_type`, `->size`, `->bytes`) |
| `$req->json` | The JSON body, decoded; `undef` when there is no body |
| `$req->header('x-api-key')` | A request header |

Text is decoded from UTF-8: query parameters, route parameters, form fields, multipart fields and file names are Perl
character strings (`length('Jürgen')` is 6). Bytes that are not UTF-8 become U+FFFD. The path is decoded before routing,
so `/api/items/a%2Fb` is the path `/api/items/a/b`: send a value that may hold a `/` in the query string.

A classic form post:

```perl
route('/contact', methods => ['POST']);
sub contact_post($req) {
    my $clean = validate({ email => $req->param('email'), topics => [ $req->param_all('topic') ] },
        { email => 'required|email' });
    Db->table('contacts')->insert({ email => $clean->{email} });
    return Lyn::Http::Response->redirect('/thanks');
}
```

### Bad JSON bodies

`$req->json` dies with an HTTP error when the body is not valid JSON, so the endpoint answers before your code runs on
`undef`:

| Body | Answer |
| --- | --- |
| No body | `$req->json` is `undef` (your code decides) |
| Not JSON (`{`, `[1,2,]`), or text that isn't valid UTF-8 (a lone `\ud800`) | **400** `{"error":"Invalid JSON body"}` |
| Nested deeper than 64 levels | **400** `{"error":"Invalid JSON body (nested deeper than 64 levels)"}` |
| Larger than `max_json_body` (default 1 MiB, `lyn.json`) | **413** `{"error":"JSON body too large (max 1048576 bytes)"}` |

The same limits apply to `POST /_lyn/rpc` (its 400 body is `{"ok":false,"error":"Invalid JSON body"}`). A number too
large for an integer (`123456789012345678901234567890`) is read as a float. To handle a bad body yourself, catch it:
`my $data = eval { $req->json } // {};`.

## Built-In `validate()`

`validate($data, \%rules)` checks incoming payloads and dies with `Lyn::ValidationError` (automatically serialized as **HTTP 422** `{ "error": ..., "errors": { ... }, "data": { "errors": { ... } } }`):

| Rule | Meaning |
| --- | --- |
| `required` | Defined and non-empty string |
| `min:N` / `max:N` | Minimum or maximum string length; with `int` or `numeric`, the minimum or maximum **value** |
| `email` | Basic email format check |
| `int` | Integer string or number |
| `numeric` | Any number: `3.5`, `-2`, `1e3` |
| `bool` | `0`, `1`, `true`, `false`, `on`, `off`, `yes` or `no` |
| `in:a,b,c` | Must match one of the listed values |
| `nullable` | Documents that the field may be empty; rules other than `required` skip missing or empty values anyway |

Rules are joined with `|`: `'required|int|in:1,2,3'`. An unknown rule (a typo such as `requird`) dies instead of passing silently. `validate()` returns a hashref with **only the fields named in the rules**, so extra keys a client sends (such as `is_admin`) are dropped.

The error message reads as sentences, so a browser handler can show `$@` as it is:

```perl
# server
sub save_contact($data = {}) {
    my $clean = validate($data, { name => 'required|max:100', email => 'nullable|email' });
    return Db->table('contacts')->insert($clean);
}

# browser handler
<button onClick={sub {
    eval { save_contact($draft); };
    if ($@) { $error = $@; return; }     # "Email must be a valid email. Name is required."
}}>Save</button>
```

The 422 JSON body also carries the per-field messages: `{ "error": "Name is required.", "errors": { "name": "name is required" }, "data": { "errors": { "name": "name is required" } } }`. `data` is what an RPC error carries beyond its message: a `call()` that binds the 7th slot gets it as its error data, from an endpoint or a server function alike (see [call()](live-and-uploads.md#8-slot-call--file-uploads-with-progress)).

> **Show users a message from your own code:** die with `Lyn::ValidationError->new('Pick a later date.')` (422) or `Lyn::RpcError` with a status. A plain `die "..."` is an internal error: the browser only sees `Internal server error`, and the details go to the server log. In development a browser on your own computer sees them too: `error`, `exception`, `file` and `line`, and on the error page the code around that line. In a page a browser opens, the error is the error page (HTML); endpoints, RPC and clients that ask for JSON get the JSON body above.

## Middleware Pipeline (`$app->use`)

Middleware goes in the app's `app.psgi` (scaffolded by `lynp new`). `lynp serve` runs that file when the app has one,
as `plackup` and other PSGI servers do, so the dev server has the same middleware, sessions and CSRF checks as
production. The file must return the PSGI app (`$app->to_psgi`) or the `Lyn::Http::App`. Middleware subs use
signatures, which the scaffolded file turns on (`use feature 'signatures';`):

```perl
# app.psgi
use v5.34;
use feature 'signatures';
no warnings 'experimental::signatures';
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use Lyn::Http::App;
use Lyn::Auth;

my $app = Lyn::Http::App->from_dir(dirname(abs_path(__FILE__)));

# Hydrate $req->user from HMAC-SHA256 signed session cookie
$app->use(Lyn::Auth->session_middleware(cookie_name => 'lyn_session'));

# Add custom security header
$app->use(sub ($req, $next) {
    my $res = $next->($req);
    $res->set_header('X-Frame-Options', 'DENY');
    return $res;
});

$app->to_psgi;
```

### Named middleware, per page, folder, endpoint or server function

```perl
# app.psgi (or Lyn::Http::App->define_middleware(...) in app/boot.pl)
$app->middleware(
    audit   => sub ($req, $next) { warn 'hit ' . $req->path; return $next->($req) },
    members => sub ($req, $next) { $req->user ? $next->($req) : Lyn::Http::Response->json({ error => 'Members only' }, status => 403) },
);
```

```perl
# ui/pages/admin/layout.lynp: every page of the folder
middleware('audit');
sub AdminLayout($children) { ... }

# ui/api/billing.lynp
middleware('audit', 'members');
sub refund($id) { ... }
```

The first name runs first, a layout's before its page's. A server function's middleware that answers itself refuses the call with its status and `error`; an unregistered name is a 500.

`$req->path` has no slash at its end, also when the client sent one (`/reports/` is `/reports`). To protect a page or endpoint, prefer `auth()` or `permission()` above its `sub` to comparing paths in a middleware.
