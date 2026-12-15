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
| `min:N` / `max:N` | Minimum or maximum string length |
| `email` | Basic email format check |
| `int` | Integer string or number |
| `in:a,b,c` | Must match one of the listed values |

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
