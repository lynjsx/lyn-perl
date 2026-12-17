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

## Built-In `validate()`

`validate($data, \%rules)` checks incoming payloads and dies with `Lyn::ValidationError` (automatically serialized as **HTTP 422** `{ "error": ..., "errors": { ... } }`):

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

The 422 JSON body also carries the per-field messages: `{ "error": "Name is required.", "errors": { "name": "name is required" } }`.

> **Show users a message from your own code:** die with `Lyn::ValidationError->new('Pick a later date.')` (422) or `Lyn::RpcError` with a status. A plain `die "..."` is an internal error: in production the browser only sees `Internal server error`, and the details go to the server log.

## Middleware Pipeline (`$app->use`)

Attach PSGI-friendly middleware closures directly onto `Lyn::Http::App`:

```perl
my $app = Lyn::Http::App->from_dir('.');

# Hydrate $req->user from HMAC-SHA256 signed session cookie
$app->use(Lyn::Auth->session_middleware(cookie_name => 'lyn_session'));

# Add custom security header
$app->use(sub ($req, $next) {
    my $res = $next->($req);
    $res->headers->{'X-Frame-Options'} = 'DENY';
    return $res;
});
```

`$req->path` has no slash at its end, also when the client sent one (`/reports/` is `/reports`). To protect a page or endpoint, prefer `auth()` or `permission()` above its `sub` to comparing paths in a middleware.
