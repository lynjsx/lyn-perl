# PSGI, Mojolicious & Dancer2 Integration

Lyn Perl works both as a **standalone zero-dependency PSGI framework** and as an **embedded `.lynp` island engine** inside existing **Mojolicious**, **Dancer2**, or **Plack** applications.

## 1. Standalone PSGI (`app.psgi`)

Every `Lyn::Http::App` compiles to a standard PSGI 1.1 coderef via `$app->to_psgi`:

```perl
# app.psgi
use v5.34;
use strict;
use warnings;
use FindBin qw($RealBin);
use Lyn::Http::App;

Lyn::Http::App->from_dir($RealBin)->to_psgi;
```

Deploy with any PSGI server:

```bash
# Built-in zero-dep pure-Perl server (development)
lynp serve --port 8083

# Production prefork servers (CPAN optional)
starman --listen :8083 --workers 4 app.psgi
plackup -s Gazelle --port 8083 app.psgi
```

## 2. Mojolicious Integration

Attach Lyn Perl to any **Mojolicious** or **Mojolicious::Lite** application with `Lyn::Integration::Mojolicious->attach($app)` — zero Mojo subclassing required:

```perl
use Mojolicious::Lite -signatures;
use Lyn::Integration::Mojolicious;

Lyn::Integration::Mojolicious->attach(app, dir => app->home->to_string);

get '/' => sub ($c) {
    $c->render('dashboard');
};

app->start;
```

Then embed `.lynp` islands directly inside `.html.ep` templates:

```html
<!doctype html>
<html>
<head><title>Mojo + Lyn Perl</title></head>
<body>
  <h1>Mojolicious Dashboard</h1>
  <%== lyn('TaskBoard') %>
  <%== lyn_scripts %>
</body>
</html>
```

### What `attach()` provides
- **`lyn('CompName', key => $val)`**: SSR-renders the `.lynp` component and tracks its island state & runtime dependencies on the request stash.
- **`lyn_scripts`**: Emits `<script>` tags **only** for the modules and tree-shaken `__pe.pl` helpers used by islands on that page (0 bytes if all rendered components are static!).
- **`render_lyn('CompName', \%props)`**: Renders a single component fragment + scripts directly from a controller.
- **`/_lyn/*` routing**: Automatically mounts `/_lyn/assets/*`, `POST /_lyn/rpc`, `GET /_lyn/live`, and `/_lyn/studio` on the Mojolicious router.

## 3. Dancer2 & Plack Middleware

Wrap any Dancer2 or Plack PSGI app with `lyn_psgi_middleware` (pure PSGI, zero Plack dependency):

```perl
# app.psgi
use v5.34;
use Lyn::Integration::Dancer2 qw(lyn_psgi_middleware);
use MyDancerApp;

my $dancer = MyDancerApp->to_app;
lyn_psgi_middleware($dancer, dir => '.');
```

Render islands inside Dancer2 route handlers with `lyn_helper_bundle`:

```perl
use Dancer2;
use Lyn::Integration::Dancer2 qw(lyn_helper_bundle);

my $lyn = lyn_helper_bundle(dir => '.');

get '/board' => sub {
    my $ctx  = $lyn->{new_context}->();
    my $html = $lyn->{lyn}->($ctx, 'TaskBoard');
    my $js   = $lyn->{lyn_scripts}->($ctx);
    return "<!doctype html><html><body>$html$js</body></html>";
};
```

## 4. Custom JSON & Multipart Endpoints

Define HTTP API routes right beside your `.lynp` components using `route()`:

```perl
route('/api/health', methods => ['GET']);
sub api_health() {
    return { status => 'ok', perl => "$^V" };
}

route('/api/items/:id', methods => ['POST']);
auth('editor');
sub update_item($req, $id) {
    my $body = $req->json;
    return { updated => $id, data => $body };
}
```
