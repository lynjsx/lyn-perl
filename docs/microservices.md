# Microservices (`--split`), PSGI, Mojolicious & Dancer2

Scale a Lyn Perl app horizontally with `--split` service roles and HMAC-signed internal RPCs, deploy on any PSGI server, or embed `.lynp` islands inside existing **Mojolicious** and **Dancer2** apps.

## 1. `--split` Service Roles & Signed RPC Mesh (`Lyn::Service`)

Split UI and heavy RPC services into independent processes:

```bash
# Primary web/UI instance
lynp serve . --port 8083 --split=ui

# Dedicated billing/compute RPC node
lynp serve . --port 8091 --split=billing
```

Register remote services and call their Perl server functions over core `HTTP::Tiny` with automatic **HMAC-SHA256 (`X-Lyn-Service-Sig`)** signing:

```perl
# bootstrap.pl
Lyn::Service->register(
    'billing',
    Lyn::Env->get('BILLING_URL', 'http://127.0.0.1:8091'),
    secret => Lyn::Env->require_key('LYN_SERVICE_SECRET'),
);

# Inside any server function or endpoint:
my $receipt = Lyn::Service->call('billing', 'charge_invoice', [ $invoice_id, $amount_cents ]);
```

Every call carries `X-Lyn-Service-Ts`, `X-Lyn-Service-Nonce` and `X-Lyn-Service-Sig`, an HMAC over the method, path, timestamp, nonce and body (`"lyn-svc-v2\nPOST\n/_lyn/rpc\n<ts>\n<nonce>\n<body>"`). The receiving app verifies them automatically when `LYN_SERVICE_SECRET` (or `service_secret` in `lyn.json`) is set. It rejects calls older than 5 minutes and any nonce it has already seen (kept in `Lyn::Cache`: use a shared store when several API processes run). Nodes started with `--split=api`, or configured with `require_service_signature: true`, refuse unsigned RPCs, and a `--split=api` node refuses to start in production without a secret. Both sides must run the same Lyn version: older signatures (`"<ts>\n<body>"`) are no longer accepted. Outgoing calls verify TLS certificates; pass `verify_ssl => 0` to `register` only for local development.

## 2. Domain Events (`Lyn::Events`)

```perl
Lyn::Events->on('order.paid', sub ($payload) {
    live_notify('orders', $payload);
    dispatch_job('send_receipt', $payload);
});

emit_event('order.paid', { order_id => 101, total => 4900 });
```

## 3. Standalone PSGI (`app.psgi`), Mojolicious & Dancer2

- **Standalone PSGI 1.1**: `Lyn::Http::App->from_dir('.')->to_psgi` runs directly under `starman`, `plackup`, `gazelle`, or `twiggy`.
- **Mojolicious**: `Lyn::Integration::Mojolicious->attach(app, dir => ...)` registers `<%== lyn('TaskBoard') %>`, `<%== lyn_scripts %>`, `render_lyn`, and mounts `/_lyn/*`.
- **Dancer2 / Plack**: Wrap any PSGI app with `lyn_psgi_middleware($dancer_app, dir => '.')` and render islands via `lyn_helper_bundle(dir => '.')`.

See also the dedicated [PSGI, Mojolicious & Dancer2 Guide](psgi-and-frameworks.md).
