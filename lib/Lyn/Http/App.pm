package Lyn::Http::App;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;
use Cwd qw(realpath);
use Scalar::Util qw(blessed);
use Time::HiRes qw(time);
use JSON::PP ();
use Lyn::Json;

use Lyn::Config;
use Lyn::Project;
use Lyn::Errors;
use Lyn::Env;
use Lyn::Db;
use Lyn::Dev::ActivityStore;
use Lyn::Dev::ErrorPage;
use Lyn::Dev::Profiler;
use Lyn::Studio;
use Lyn::AdminPanel;
use Lyn::Permissions;
use Lyn::Service;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::Helpers ();    # (the error pages escape with it)
use Lyn::Runtime::Page;

my %MIME = (
    html => 'text/html; charset=utf-8',
    htm  => 'text/html; charset=utf-8',
    css  => 'text/css; charset=utf-8',
    js   => 'application/javascript; charset=utf-8',
    mjs  => 'application/javascript; charset=utf-8',
    json => 'application/json; charset=utf-8',
    svg  => 'image/svg+xml',
    png  => 'image/png',
    jpg  => 'image/jpeg',
    jpeg => 'image/jpeg',
    gif  => 'image/gif',
    webp => 'image/webp',
    ico  => 'image/x-icon',
    txt  => 'text/plain; charset=utf-8',
    xml  => 'application/xml; charset=utf-8',
    woff2 => 'font/woff2',
    pdf  => 'application/pdf',
    csv  => 'text/csv; charset=utf-8',
    zip  => 'application/zip',
);

my %SECURITY_HEADERS = (
    'X-Content-Type-Options'     => 'nosniff',
    'X-Frame-Options'            => 'SAMEORIGIN',
    'Referrer-Policy'            => 'strict-origin-when-cross-origin',
    'Cross-Origin-Opener-Policy' => 'same-origin',
);

sub new ($class, %opts) {
    my $config  = $opts{config}  // Lyn::Config->new(%opts);
    # A split API node verifies every RPC signature; in production it refuses to start without the key
    if (Lyn::Env->is_production && ($ENV{LYN_SPLIT_ROLE} // '') eq 'api' && !defined($config->service_secret)) {
        die "Lyn::Http::App: --split=api in production requires LYN_SERVICE_SECRET (or service_secret)\n";
    }
    # Development without LYN_APP_SECRET: a random secret kept per project in .lyn-cache (mode 0600), never a
    # known constant. Production refuses to sign without a real secret (see Lyn::Auth->secret).
    require Lyn::Auth;
    Lyn::Auth->use_dev_secret_file(File::Spec->catfile($config->cache_dir, 'dev-secret'))
        if !Lyn::Env->is_production && !defined(Lyn::Auth->dev_secret_file);
    my $project  = $opts{project} // Lyn::Project->new($config)->load;
    my $profiler = Lyn::Dev::Profiler->new(cache_dir => $config->cache_dir, project => $project);
    my $middlewares = [];
    my $admin;
    if ($config->dev && $config->admin && !Lyn::Env->is_production) {
        $admin = Lyn::AdminPanel->new(
            project            => $project,
            allow_loopback_dev => 1,
            studio_url         => ($config->studio ? '/_lyn/studio' : undef),
            rpc_path           => $config->rpc_path,
        );
    }
    return bless {
        config      => $config,
        project     => $project,
        profiler    => $profiler,
        studio      => Lyn::Studio->new($project, $profiler, middlewares => sub { @$middlewares }),
        admin       => $admin,
        middlewares => $middlewares,
    }, $class;
}

sub admin ($self, %opts) {
    my $has_sec = (
        defined($opts{guard})
        || defined($opts{ability})
        || defined($opts{authenticate})
        || Lyn::AdminPanel->has_env_credentials
    ) ? 1 : 0;
    if (Lyn::Env->is_production && !$has_sec) {
        die "Lyn::Http::App->admin() requires guard => ..., ability => ..., authenticate => ..., or LYN_ADMIN_PASSWORD/LYN_ADMIN_PASSWORD_HASH in production\n";
    }
    my $allow_dev = (!Lyn::Env->is_production && $self->{config}->dev) ? 1 : 0;
    my $studio_url = (!Lyn::Env->is_production && $self->{config}->dev && $self->{config}->studio)
        ? '/_lyn/studio'
        : undef;
    $self->{admin} = Lyn::AdminPanel->new(
        project            => $self->{project},
        allow_loopback_dev => $allow_dev,
        studio_url         => $studio_url,
        rpc_path           => $self->{config}->rpc_path,
        %opts,
    );
    return $self;
}

sub hot ($self, %opts) {
    if (Lyn::Env->is_production) {
        warn "Lyn::Http::App->hot() is ignored in production\n";
        return $self;
    }
    $self->{config}{dev}    = 1;
    $self->{config}{studio} = 1;
    $self->{config}{admin}  = 1;
    if (!$self->{admin}) {
        $self->{admin} = Lyn::AdminPanel->new(
            project            => $self->{project},
            allow_loopback_dev => (Lyn::Env->is_production ? 0 : 1),
            studio_url         => '/_lyn/studio',
            rpc_path           => $self->{config}->rpc_path,
            %opts,
        );
    }
    return $self;
}

sub admin_panel ($self) { $self->{admin} }

sub use ($self, $mw) {
    push @{ $self->{middlewares} }, $mw;
    return $self;
}

# Named middleware, for the pages, layouts, endpoints and server functions that ask for it with middleware('name'):
# `$app->middleware(audit => sub ($req, $next) { ...; return $next->($req) })`, or for every app (app/boot.pl)
# `Lyn::Http::App->define_middleware(audit => sub ...)`
our %NAMED_MIDDLEWARE;
sub define_middleware ($class, %pairs) {
    for my $name (keys %pairs) {
        die "middleware $name: a code ref\n" unless ref($pairs{$name}) eq 'CODE';
        $NAMED_MIDDLEWARE{$name} = $pairs{$name};
    }
    return $class;
}
sub middleware ($self, %pairs) {
    for my $name (keys %pairs) {
        die "middleware $name: a code ref\n" unless ref($pairs{$name}) eq 'CODE';
        $self->{named_middleware}{$name} = $pairs{$name};
    }
    return $self;
}

# $final->($req) wrapped in the named middleware, the first name outermost. An unknown name fails closed (500).
sub _with_middleware ($self, $names, $req, $final) {
    my $next = $final;
    for my $name (reverse @{ $names // [] }) {
        my $mw = $self->{named_middleware}{$name} // $NAMED_MIDDLEWARE{$name}
            // die Lyn::HttpError->new("middleware('$name') is not registered", status => 500);
        my $inner = $next;
        $next = sub ($r) {
            my $res = $mw->($r, $inner);
            return blessed($res) && $res->isa('Lyn::Http::Response') ? $res : Lyn::Http::Response->json($res);
        };
    }
    return $next->($req);
}

# A server function's middleware: it runs the call where the middleware calls $next; one that answers itself refuses
# the call with its status (and its body's error, if any)
sub _rpc_middleware ($self, $req) {
    return sub ($names, $call) {
        my ($called, $result);
        my $res = $self->_with_middleware($names, $req, sub ($r) { $called = 1; $result = $call->(); Lyn::Http::Response->json({ ok => 1 }) });
        return $result if $called;
        my $msg = eval { JSON::PP::decode_json($res->body)->{error} } // ($res->status == 401 ? 'Authentication required' : 'Forbidden');
        die Lyn::HttpError->new($msg, status => $res->status >= 400 ? $res->status : 403);
    };
}

# A page's props: its route parameters, and the query parameters its component takes. params(...) types them: a
# route parameter that isn't of its type is no match (undef), a query parameter a 400 (its message as the 2nd value).
sub _page_props ($self, $route, $params, $req) {
    my $comp = $self->{project}->components->{ $route->{comp} } // return ($params);
    my %props = %{ $params // {} };
    my $q = $req->query;
    for my $p (@{ $comp->{params} // [] }) {
        my $n = $p->{name};
        $props{$n} = $q->{$n} if !exists($props{$n}) && exists($q->{$n}) && $n ne 'children';
    }
    my $types = $comp->{param_types} or return (\%props);
    for my $n (sort keys %$types) {
        next unless exists $props{$n};
        my ($ok, $v) = Lyn::Runtime::ServerRegistry->coerce($types->{$n}, $props{$n});
        return (undef) if !$ok && exists $params->{$n};
        return (undef, "$n must be " . Lyn::Runtime::ServerRegistry::_type_name($types->{$n})) unless $ok;
        $props{$n} = $v;
    }
    return (\%props);
}

sub from_dir ($class, $dir = '.', %overrides) {
    my $cfg = Lyn::Config->load($dir, %overrides);
    return $class->new(config => $cfg);
}

sub config ($self)   { $self->{config} }
sub project ($self)  { $self->{project} }
sub profiler ($self) { $self->{profiler} }

# Lyn Studio. With options, who may use it besides the developer at this computer:
#   guard => sub ($req) { ... }        only a request it returns 1 for (then from anywhere)
#   allowed_hosts => ['myapp.test']    names Studio answers to besides localhost and IP addresses (or LYN_STUDIO_HOSTS)
sub studio ($self, %opts) {
    return $self->{studio} unless %opts;
    my $why = Lyn::Env->unknown_stage;
    die 'Lyn::Http::App->studio: Lyn Studio is a development tool and stays off in production' . (defined $why ? ". $why" : '') . "\n"
        if Lyn::Env->is_production;
    my ($bad) = grep { !/\A(?:guard|allowed_hosts)\z/ } sort keys %opts;
    die "Lyn::Http::App->studio: unknown option $bad (guard, allowed_hosts)\n" if defined $bad;
    my $middlewares = $self->{middlewares};
    $self->{studio} = Lyn::Studio->new($self->{project}, $self->{profiler}, middlewares => sub { @$middlewares }, %opts);
    $self->{config}{studio} = 1;
    return $self;
}

# Standard PSGI callable sub ($env) { ... }
sub to_psgi ($self) {
    return sub ($env) {
        my $req = Lyn::Http::Request->from_psgi($env, max_body => $self->{config}->max_body_size);
        Lyn::Dev::ActivityStore->served($self->{config}, $env);
        $req->{_lyn_psgi_secure} = 1 if lc($env->{'psgi.url_scheme'} // '') eq 'https';
        # A login made while the app started is nobody's on the web
        local $Lyn::Auth::CURRENT_USER;
        local $Lyn::Auth::HAS_CURRENT_USER;
        my $res = $self->handle($req);
        return $res->to_psgi;
    };
}

sub handle ($self, $req) {
    # Auth->login and ->logout hold for this request only: the next one in this process is another visitor's.
    # Permissions are read again too, so a revocation made by another process counts.
    local $Lyn::Auth::CURRENT_USER     = $Lyn::Auth::CURRENT_USER;
    local $Lyn::Auth::HAS_CURRENT_USER = $Lyn::Auth::HAS_CURRENT_USER;
    local $Lyn::Permissions::RESOLVER         = $Lyn::Permissions::RESOLVER;
    local $Lyn::Permissions::GRANTED_OVERRIDE = $Lyn::Permissions::GRANTED_OVERRIDE;
    local $Lyn::Runtime::Page::CURRENT;
    local %Lyn::Runtime::ContextStore::REQUEST = ();    # (Lyn::Context->set: this request's)
    Lyn::Auth->clear_cache;
    $req->trust_proxies($self->{config}->trusted_proxies);
    # A JSON body is decoded only up to max_json_body (decoding costs about a CPU-second per MB)
    $req->{max_json} = $self->{config}->max_json_body;
    # A page or endpoint also answers with a "/" at its end. Middleware sees the path they are matched by, so that a
    # check for `$req->path eq '/admin'` can't be passed with "/admin/".
    chop $req->{path} while length($req->{path}) > 1 && substr($req->{path}, -1) eq '/';
    my $res = $self->_respond($req);
    $self->_apply_cache_headers($res, $req);
    return $res;
}

# A response made for one visitor must not be stored by a shared cache (CDN, proxy) and served to the next. Pages
# and endpoints that set Cache-Control themselves keep it.
sub _apply_cache_headers ($self, $res, $req) {
    return if defined $res->header('Cache-Control');
    my $path = $req->path;
    if ($path eq $self->{config}->rpc_path || $path =~ m{\A/_lyn/studio(?:/|\z)}) {
        $res->set_header('Cache-Control', 'no-store');
    } elsif (defined($req->header('cookie')) || defined($req->header('authorization')) || defined($req->user)
             || $res->cookies) {
        $res->set_header('Cache-Control', 'private, no-cache');
    }
    return;
}

sub _respond ($self, $req) {
    my $t0   = time();
    my $path = $req->path;
    my $cfg  = $self->{config};

    # 0. HMR fingerprint endpoint (`GET /_lyn/hmr`, dev only):
    # Handled BEFORE `$project->reload_if_changed` and app middleware so syntax errors in `.lynp`
    # files still return a changed `code` hash and trigger the browser error overlay + auto-recovery.
    if ($path eq '/_lyn/hmr') {
        my $res;
        if (!$cfg->dev || $cfg->is_production) {
            $res = Lyn::Http::Response->text('Not found', status => 404);
        } elsif (my $refused = $self->{studio}->refuse($req)) {
            $res = $refused;
        } elsif ($req->method ne 'GET' && $req->method ne 'HEAD') {
            $res = Lyn::Http::Response->json({ error => 'Method not allowed' }, status => 405, headers => { 'Allow' => 'GET' });
        } else {
            $res = Lyn::Http::Response->json(
                $self->{project}->hmr_fingerprint,
                headers => { 'Cache-Control' => 'no-store' },
            );
        }
        $self->_apply_security_headers($res, $req) if $cfg->security_headers;
        return $res;
    }

    my $res;
    my $error;
    my $profile = $cfg->dev && $cfg->studio && !$cfg->is_production && $path !~ m{\A/_lyn/(?:studio|assets|hmr)(?:/|\z)};
    my @queries;
    local $Lyn::Db::ON_QUERY = sub ($query) { push @queries, $query } if $profile;
    my $max  = $cfg->max_body_size;
    if ($req->body_too_large || ($max && length($req->raw_body // '') > $max)) {
        $res = Lyn::Http::Response->json({ error => 'Request body too large' }, status => 413);
    } elsif ($req->body_cut_short) {
        $res = Lyn::Http::Response->json({ error => 'The request body ended early' }, status => 400);
    } else {
        my $chain = sub ($r) { $self->_dispatch($r) };
        for my $mw (reverse @{ $self->{middlewares} }) {
            my $next_fn = $chain;
            $chain = sub ($r) { $mw->($r, $next_fn) };
        }
        $res = eval {
            if ($cfg->dev && !$cfg->is_production && $path !~ m{\A/_lyn/assets/}) {
                if ($path =~ m{\A/_lyn/studio(?:/|\z)}) {
                    # Keep Studio reachable even while a .lynp file has a compile error
                    eval { $self->{project}->reload_if_changed };
                } else {
                    $self->{project}->reload_if_changed;
                }
                # Before the middlewares, so they see the same user as the app does
                $self->_impersonate($req);
            }
            $chain->($req);
        };
        if (my $err = $@) {
            $res   = $self->_handle_error($err, $req);
            $error = blessed($err) && $err->can('message') ? $err->message : "$err" if $res->status >= 500;
        }
        $res = Lyn::Http::Response->new(status => 204)
            unless blessed($res) && $res->isa('Lyn::Http::Response');
    }
    $self->_apply_security_headers($res, $req) if $cfg->security_headers;

    # A profiler that can't write must not cost the visitor the page
    eval {
        $self->{profiler}->record(request => $req, response => $res, duration_ms => (time() - $t0) * 1000,
            route => $req->{_lyn_route}, queries => \@queries, error => $error);
        1;
    } or warn "[lyn] Studio's profiler: $@" if $profile;
    return $res;
}

# Answers as the account chosen in Studio, for the one who may use Studio only
sub _impersonate ($self, $req) {
    my $cfg = $self->{config};
    return if $req->is_impersonating || !$cfg->dev || !$cfg->studio || $cfg->is_production;
    my $account = eval { Lyn::Auth->impersonated_account($req) };
    # (the account can't be read: Studio goes on without it, and the app isn't shown as somebody else)
    die $@ if !defined $account && $@ && $req->path !~ m{\A/_lyn/studio(?:/|\z)};
    $req->impersonate($account) if defined $account && $self->{studio}->is_developer($req);
    return;
}

sub _apply_security_headers ($self, $res, $req = undef) {
    for my $h (keys %SECURITY_HEADERS) {
        $res->set_header($h, $SECURITY_HEADERS{$h}) unless defined $res->header($h);
    }
    # HSTS is opt-in and only meaningful over HTTPS (the PSGI server's scheme, never a client header)
    my $hsts = $self->{config}->hsts;
    if ($hsts && $req && $req->is_secure && !defined($res->header('Strict-Transport-Security'))) {
        my $val = ($hsts =~ /max-age=/i) ? "$hsts" : 'max-age=31536000; includeSubDomains';
        $res->set_header('Strict-Transport-Security', $val);
    }
    return $res;
}

sub _dispatch ($self, $req) {
    my $path   = $req->path;
    my $method = $req->method;

    # (again: Studio's guard may look at the user the middlewares signed in)
    $self->_impersonate($req);

    # 1. Health endpoint (version details only in dev)
    if ($path eq '/_lyn/health') {
        return Lyn::Http::Response->json({ ok => JSON::PP::true, framework => 'lyn-perl' }, headers => { 'Cache-Control' => 'no-store' })
            unless $self->{config}->dev;
        return Lyn::Http::Response->json({
            ok        => JSON::PP::true,
            framework => 'lyn-perl',
            version   => Lyn->version,
            perl      => "$^V",
            hash      => $self->{project}->version_hash,
        });
    }

    # 2. Lyn Studio (`/_lyn/studio*`): a dev tool, served to loopback clients only unless `studio_remote`
    if ($self->{config}->studio && ($path eq '/_lyn/studio' || $path =~ m{\A/_lyn/studio/})) {
        return $self->{studio}->handle($req);
    }

    # 2b. Built-in Application Admin Console (`/_lyn/admin*` or custom prefix)
    if ($self->{admin} && $self->{admin}->handles($path)) {
        return $self->{admin}->handle($req, $self->_rpc_middleware($req));
    }

    # 3. Runtime JS assets (`/_lyn/assets/*.js`)
    if ($method eq 'GET' && $path =~ m{\A/_lyn/assets/([A-Za-z0-9_-]+)\.js\z}) {
        my $js = Lyn::Runtime::BrowserRuntime->asset_js($1);
        return Lyn::Http::Response->text('Not found', status => 404) unless defined $js;
        return Lyn::Http::Response->new(
            status  => 200,
            headers => {
                'Content-Type'  => 'application/javascript; charset=utf-8',
                'Cache-Control' => $self->{config}->dev ? 'no-cache' : 'public, max-age=31536000, immutable',
            },
            body => $js,
        );
    }

    # 4. Server Function RPC (`POST /_lyn/rpc`)
    if ($path eq $self->{config}->rpc_path) {
        return Lyn::Http::Response->json({ error => 'Method not allowed' }, status => 405, headers => { 'Allow' => 'POST' })
            unless $method eq 'POST';
        if (my $deny = $self->_rpc_guard($req)) {
            return $deny;
        }
        my $max_json = $self->{config}->max_json_body;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Request body too large' }, status => 413)
            if $max_json && length($req->raw_body // '') > $max_json;
        return $self->_handle_rpc($req);
    }

    # 5. Signed file links (LocalDisk->signed_url)
    if (index($path, '/_lyn/files/') == 0 && ($method eq 'GET' || $method eq 'HEAD')) {
        return $self->_serve_signed_file(substr($path, length('/_lyn/files/')));
    }

    # 6. Realtime Live Hub (`GET /_lyn/live` — ETag 304 poll + SSE stream)
    if ($path eq $self->{config}->live_path) {
        return $self->_handle_live($req);
    }

    # 7. Explicit JSON/HTTP endpoints from `route(...)` on lowercase subs
    my ($ep, $ep_params) = $self->{project}->match_endpoint($method, $path);
    if ($ep) {
        $req->route_params($ep_params);
        $req->{_lyn_route} = { kind => 'endpoint', pattern => $ep->{pattern}, handler => $ep->{name}, params => $ep_params };
        return $self->_with_middleware($ep->{middleware}, $req, sub ($r) { $self->_handle_endpoint($ep, $ep_params, $r) })
            if @{ $ep->{middleware} // [] };
        return $self->_handle_endpoint($ep, $ep_params, $req);
    }

    # 8. Static files from `public/`
    if (($method eq 'GET' || $method eq 'HEAD') && !$self->{not_static}{$path}) {
        my $static_res = $self->_serve_static($path);
        return $static_res if defined $static_res;
    }

    # 9. File-based & route-annotated `.lynp` pages
    if ($method eq 'GET' || $method eq 'HEAD') {
        my ($route, $params) = $self->{project}->match_page($path);
        my ($props, $bad) = $route ? $self->_page_props($route, $params, $req) : ();
        if ($route && ($props || defined $bad)) {
            # public/ was asked first and has no file here. Outside development that is asked once for each address a
            # page names in full (/about, not /posts/7): such a file comes with a deploy, not in between.
            $self->{not_static}{$path} = 1 if $route->{pattern} eq $path && (!$self->{config}->dev || $self->{config}->is_production);
            $req->{_lyn_route} = { kind => 'page', pattern => $route->{pattern}, handler => $route->{comp}, params => $params };
            if (my $deny = $self->_page_guard($route, $req)) {
                return $deny;
            }
            return Lyn::Http::Response->html('<!doctype html><title>400</title><h1>400 Bad Request</h1><p>'
                . Lyn::Runtime::Helpers::_lyn_esc($bad) . '</p>', status => 400) if defined $bad;
            $self->_throttle_page($route, $req);
            my $render = sub ($r) {
                my $out = $self->{project}->render_page(
                    $route,
                    $props,
                    path    => $path,
                    query   => $r->query,
                    user    => $r->user,
                    request => $r,
                );
                if ($out->{redirect}) {
                    # Page->redirect already refused external targets unless the page allowed them
                    return Lyn::Http::Response->redirect($out->{redirect}[0], status => $out->{redirect}[1], allow_external => 1);
                }
                return Lyn::Http::Response->html($out->{html}, status => $out->{status}, headers => $out->{headers});
            };
            my $comps = $self->{project}->components;
            my @mw = map { @{ ($comps->{$_} // {})->{middleware} // [] } } @{ $route->{layouts} // [] }, $route->{comp};
            return @mw ? $self->_with_middleware(\@mw, $req, $render) : $render->($req);
        }
    }

    # 10. Custom `not_found.lynp` or default 404
    # (a guard on it, or on a layout around it, leaves the plain one)
    if ($self->{project}->{not_found} && !defined($self->_page_guard($self->{project}->{not_found}, $req))) {
        $self->_throttle_page($self->{project}->{not_found}, $req);
        my $out = $self->{project}->render_page(
            $self->{project}->{not_found},
            { path => $path },
            path    => $path,
            query   => $req->query,
            user    => $req->user,
            request => $req,
        );
        return Lyn::Http::Response->html($out->{html}, status => 404, headers => $out->{headers});
    }
    return Lyn::Http::Response->html("<h1>404 Not Found</h1><p>No route matches <code>" . Lyn::Runtime::Helpers::_lyn_esc($path) . "</code></p>", status => 404);
}

# ------------------------------------------------------------------------------------------------
# Guards

# Same-origin check for browser requests: `Sec-Fetch-Site: cross-site` or an `Origin` whose host differs
# from `Host` is a cross-site request.
sub _is_cross_site ($self, $req) {
    my $sfs = lc($req->header('sec-fetch-site') // '');
    return 1 if $sfs eq 'cross-site';
    my $origin = $req->header('origin');
    return 0 unless defined($origin) && length($origin);
    return 1 if $origin eq 'null';
    my $norm = lc($origin) =~ s{/+\z}{}r;
    return 0 if grep { $_ eq $norm } @{ $self->{config}->trusted_origins // [] };
    my ($ohost) = $origin =~ m{\A[a-z][a-z0-9+.-]*://([^/]+)\z}i;
    return 1 unless defined $ohost;
    my $host = $req->header('host');
    return 0 unless defined($host) && length($host);
    return lc($ohost) eq lc($host) ? 0 : 1;
}

# RPC requests must come from Lyn's own clients: browsers send `X-Lyn-Rpc: 1`, a custom header no
# cross-site form or no-cors fetch can set without a CORS preflight. Signed service calls are verified
# when a service secret is configured (and required on nodes with `require_service_signature`).
sub _rpc_guard ($self, $req) {
    my $cfg    = $self->{config};
    my $secret = $cfg->service_secret;
    my $sig    = $req->header('x-lyn-service-sig');
    if (defined($secret) && (defined($sig) || $cfg->require_service_signature)) {
        my $ok = Lyn::Service->verify_request(
            $req->raw_body, $sig, $req->header('x-lyn-service-ts'), $secret,
            nonce  => $req->header('x-lyn-service-nonce'),
            method => $req->method,
            path   => $req->path,
        );
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Invalid or missing service signature' }, status => 401)
            unless $ok;
        $req->{lyn_service_call} = 1;    # (another service of the app: it may call any server function, see invoke)
        return undef;
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Missing X-Lyn-Rpc header' }, status => 403)
        unless ($req->header('x-lyn-rpc') // '') eq '1';
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Cross-site RPC request rejected' }, status => 403)
        if $self->_is_cross_site($req);
    return undef;
}

# Enforces `auth(...)` and `permission(...)` on the page component and every layout wrapping it.
sub _page_guard ($self, $route, $req) {
    my $comps = $self->{project}->components;
    my @names = ($route->{comp}, @{ $route->{layouts} // [] });
    my @auths = grep { defined } map { ($comps->{$_} // {})->{auth} } @names;
    my @perms = map { @{ ($comps->{$_} // {})->{permissions} // [] } } @names;
    return undef unless @auths || @perms;
    my $reg = $self->{project}->server_registry;
    my $fail = sub ($err) {
        my $status = (blessed($err) && $err->can('status')) ? $err->status : 403;
        # (an app with a page at /login needs no "login_path")
        my $login = $self->{config}->login_path // ($self->_has_page('/login') ? '/login' : undef);
        if ($status == 401 && defined($login) && length($login)) {
            my $next = $req->path;
            $next .= '?' . $req->query_string if length($req->query_string // '');
            $next =~ s{\A/+}{/};   # `//evil.example/x` must not become a protocol-relative return URL
            $next =~ s/([^A-Za-z0-9\-_.~\/])/sprintf('%%%02X', ord($1))/ge;
            return Lyn::Http::Response->redirect("$login?next=$next", status => 302);
        }
        my $msg = $status == 401 ? 'Authentication required' : 'Forbidden';
        return Lyn::Http::Response->html("<!doctype html><title>$status</title><h1>$status $msg</h1>", status => $status);
    };
    for my $auth (@auths) {
        eval { $reg->authorize($auth, $req->user, $req); 1 } and next;
        return $fail->($@);
    }
    if (@perms) {
        eval { $reg->authorize_permissions(\@perms, $req->user); 1 } or return $fail->($@);
    }
    return undef;
}

sub _has_page ($self, $pattern) { return scalar grep { $_->{pattern} eq $pattern } @{ $self->{project}->page_routes } }

# `rate_limit(...)` on the page and its layouts (apart from _page_guard, which live polls run too)
sub _throttle_page ($self, $route, $req) {
    for my $name (@{ $route->{layouts} // [] }, $route->{comp}) {
        my $rate = ($self->{project}->components->{$name} // {})->{rate_limit} // next;
        $self->{project}->server_registry->throttle("page:$name", $rate, $req->remote_addr);
    }
    return;
}

# ------------------------------------------------------------------------------------------------
# Handlers

# Who signs in to the Admin Console is signed in there, not in the app. Only an endpoint or server function that the
# console lists as its own sees them as the user, when nobody is signed in to the app: its page calls those itself.
sub _console_user ($self, $entry, $req, $path = undef) {
    my $admin = $self->{admin} or return;
    return if defined($req->user) || !$admin->is_console_item($entry, $path);
    my $user = $admin->console_user($req);
    $req->user($user) if defined $user;
    return;
}

# Whether the Admin Console would let this client use an item with the given ability: in development it needs no login
# on the developer's own machine.
sub _console_allows ($self, $ability, $req) {
    my $admin = $self->{admin} or return 0;
    return eval {
        !defined($admin->_access_error($req, 1))
            && $admin->_can_user_access_item({ ability => $ability }, $admin->_active_admin_user($req));
    } ? 1 : 0;
}

sub _handle_rpc ($self, $req) {
    my $payload = eval { $req->json };
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Invalid JSON body' }, status => 400)
        unless ref($payload) eq 'HASH' && (defined($payload->{fn}) || ref($payload->{batch}) eq 'ARRAY');

    if (ref($payload->{batch}) ne 'ARRAY' && !ref $payload->{fn}) {    # (the console's page sends one call at a time)
        my $fn = $self->{project}->server_registry->get($payload->{fn});
        $self->_console_user($fn, $req) if $fn;
    }
    my $ctx = Lyn::Runtime::ComponentContext->new(
        live_hub => $self->{project}->live_hub,
        user     => $req->user,
        request  => $req,
    );

    $req->{_lyn_route} = {
        kind    => 'rpc',
        pattern => $self->{config}->rpc_path,
        handler => join(', ', map { defined($_) && !ref($_) ? "$_()" : '?' }
            ref($payload->{batch}) eq 'ARRAY' ? map { ref($_) eq 'HASH' ? $_->{fn} : undef } @{ $payload->{batch} } : $payload->{fn}),
        params  => {},
    };
    local $Lyn::Project::ACTIVE_PROJECT = $self->{project};
    my $waived = sub ($ability) { $self->_console_allows($ability, $req) };

    if (ref($payload->{batch}) eq 'ARRAY') {
        my $max = $self->{config}->max_rpc_batch;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => "Batch exceeds $max calls" }, status => 413)
            if $max && @{ $payload->{batch} } > $max;
        my @results;
        for my $call (@{ $payload->{batch} }) {
            if (ref($call) ne 'HASH') {
                push @results, { ok => JSON::PP::false, error => 'Invalid batch entry', status => 400 };
                next;
            }
            my $res = eval {
                Lyn::Runtime::ComponentContext->with_context($ctx, sub {
                    $self->{project}->server_registry->invoke(
                        $call->{fn},
                        $call->{args} // [],
                        user      => $req->user,
                        request   => $req,
                        client_ip => $req->remote_addr,
                        admin_waived => $waived,
                        service   => $req->{lyn_service_call},
                        middleware => $self->_rpc_middleware($req),
                    );
                });
            };
            if (my $err = $@) {
                my ($status, $body) = $self->_error_payload($err, $req);
                push @results, { ok => JSON::PP::false, status => $status, %$body };
            } else {
                push @results, { ok => JSON::PP::true, result => $res };
            }
        }
        return Lyn::Http::Response->json({ ok => JSON::PP::true, results => \@results });
    }

    my $fn   = $payload->{fn};
    my $args = $payload->{args} // [];

    my $result = Lyn::Runtime::ComponentContext->with_context($ctx, sub {
        $self->{project}->server_registry->invoke(
            $fn,
            $args,
            user      => $req->user,
            request   => $req,
            client_ip => $req->remote_addr,
            admin_waived => $waived,
            service   => $req->{lyn_service_call},
            middleware => $self->_rpc_middleware($req),
        );
    });

    return Lyn::Http::Response->json({ ok => JSON::PP::true, result => $result });
}

sub _serve_signed_file ($self, $token) {
    require Lyn::Storage;
    my ($disk, $key, $name, $inline) = Lyn::Storage->from_signed($token);
    my $bytes = $disk ? eval { $disk->get($key) } : undef;
    return Lyn::Http::Response->text('Not found', status => 404) unless defined $bytes;
    $name //= ($key =~ s{.*/}{}r);
    $name =~ s/[^A-Za-z0-9._\- ]+/_/g;
    my ($ext) = $name =~ /\.([A-Za-z0-9]+)\z/;
    my $ct = $MIME{ lc($ext // '') } // 'application/octet-stream';
    # (shown inline, HTML or SVG from a user would run as the app's own page: those are always downloaded)
    $inline = 0 if $ct =~ m{\A(?:text/html|image/svg|application/xml)};
    return Lyn::Http::Response->new(
        status  => 200,
        headers => {
            'Content-Type'            => $ct,
            'Content-Disposition'     => ($inline ? 'inline' : 'attachment') . qq{; filename="$name"},
            'Cache-Control'           => 'private, max-age=60',
            'Content-Security-Policy' => "default-src 'none'; sandbox",
        },
        body => $bytes,
    );
}

sub _handle_live ($self, $req) {
    my $hub = $self->{project}->live_hub;
    my $max = $self->{config}->max_live_channels || 32;
    my $ch_raw = $req->query('channels') // $req->query('channel') // '';
    my %seen;
    my @channels = grep { length($_) && !$seen{$_}++ } split /,/, $ch_raw;
    return Lyn::Http::Response->json({ error => "Too many channels (max $max)" }, status => 400)
        if @channels > $max;

    my @tokens = grep { length($_) } split /,/, ($req->query('grants') // '');
    return Lyn::Http::Response->json({ error => 'Too many grants' }, status => 400)
        if @tokens > $max;
    # A page that stays open after a sign-out or a lost permission must not go on receiving
    my %stale;
    my $granted = @tokens ? $hub->verify_grants(\@tokens, user => $req->user, stale => \%stale, page_allowed => sub ($page) {
        my $route = $self->{project}->page_route($page);
        return $route && !defined($self->_page_guard($route, $req));
    }) : {};
    if (%stale) {    # (its other channels go on)
        my @left = grep { !$stale{$_} || $hub->can_subscribe($_, user => $req->user, request => $req, granted => $granted) } @channels;
        @channels = @left if @left;
    }

    for my $ch (@channels) {
        unless ($hub->can_subscribe($ch, user => $req->user, request => $req, granted => $granted)) {
            return Lyn::Http::Response->json({ error => "Channel '$ch' is not allowed" }, status => 403);
        }
    }

    my $cursor_raw = $req->query('cursor') // $req->query('since') // 0;
    my $cursor = ($cursor_raw =~ /\A\d{1,15}\z/) ? int($cursor_raw) : 0;

    # SSE mode (`?stream=1`)
    if (($req->query('stream') // '') eq '1' || ($req->header('accept') // '') =~ m{text/event-stream}i) {
        my ($up_to, $events) = $hub->news($cursor, \@channels);
        my $payload = Lyn::Json->encoder->utf8(1)->encode({ cursor => $up_to, events => $events });
        my $sse = "event: batch\ndata: $payload\n\n";
        return Lyn::Http::Response->new(
            status  => 200,
            headers => {
                'Content-Type'  => 'text/event-stream; charset=utf-8',
                'Cache-Control' => 'private, no-cache',
            },
            body => $sse,
        );
    }

    my $etag = $hub->etag_for(\@channels);
    my $inm  = $req->header('if-none-match') // '';
    if ($inm eq $etag && $cursor >= $hub->cursor) {
        return Lyn::Http::Response->new(
            status  => 304,
            headers => { 'ETag' => $etag, 'Cache-Control' => 'private, no-cache' },
            body    => '',
        );
    }

    my ($up_to, $events) = $hub->news($cursor, \@channels);
    return Lyn::Http::Response->json(
        { cursor => $up_to, events => $events },
        headers => { 'ETag' => $etag, 'Cache-Control' => 'private, no-cache' },
    );
}

sub _handle_endpoint ($self, $ep, $params, $req) {
    # Browsers attach cookies to cross-site form, multipart and text/plain posts without a preflight: a
    # state-changing request from another site never reaches the handler. Server-to-server callers (webhooks)
    # send neither Origin nor Sec-Fetch-Site and are unaffected; `trusted_origins` admits other front ends.
    $req->{_lyn_api} = 1;    # (its errors are JSON)
    if ($req->method !~ /\A(?:GET|HEAD|OPTIONS)\z/ && $self->_is_cross_site($req)) {
        return Lyn::Http::Response->json({ error => 'Cross-site request rejected' }, status => 403);
    }
    my $reg = $self->{project}->server_registry;
    $self->_console_user($ep, $req, $ep->{pattern});
    $reg->authorize($ep->{auth}, $req->user, $req);
    $reg->authorize_permissions($ep->{permissions}, $req->user);
    $reg->authorize_admin_item($ep->{admin}, $req->user, sub ($ability) { $self->_console_allows($ability, $req) });
    $reg->throttle("route:$ep->{name}", $ep->{rate_limit}, $req->remote_addr);

    my $ctx = Lyn::Runtime::ComponentContext->new(
        live_hub => $self->{project}->live_hub,
        user     => $req->user,
        request  => $req,
    );

    local $Lyn::Project::ACTIVE_PROJECT = $self->{project};
    my $res = Lyn::Runtime::ComponentContext->with_context($ctx, sub {
        my (@call_args, @present);
        my $q     = $req->query;
        my $j     = ($req->content_type =~ /json/i) ? $req->json : undef;
        my $files = $req->files;
        my $form  = $req->form;
        for my $p (@{ $ep->{fn_params} // [] }) {
            my $n = $p->{name};
            if ($n eq 'req' || $n eq 'request') {
                push @call_args, $req;
                push @present, 1;
            } elsif (exists $params->{$n}) {
                push @call_args, $params->{$n};
                push @present, 1;
            } elsif (exists $q->{$n}) {
                my $v = $q->{$n};
                if (ref($ep->{admin}) eq 'HASH' && ref($ep->{admin}{fields}) eq 'HASH'
                    && ref($ep->{admin}{fields}{$n}) eq 'HASH'
                    && ($ep->{admin}{fields}{$n}{type} // '') eq 'checkbox') {
                    $v = (defined($v) && lc("$v") !~ /\A(?:0|false|no|off|)\z/) ? 1 : 0;
                }
                push @call_args, $v;
                push @present, 1;
            } elsif (ref($j) eq 'HASH' && exists $j->{$n}) {
                push @call_args, $j->{$n};
                push @present, 1;
            } elsif (exists $files->{$n}) {
                push @call_args, $files->{$n};
                push @present, 1;
            } elsif (exists $form->{$n}) {
                my $v = $form->{$n};
                if (ref($ep->{admin}) eq 'HASH' && ref($ep->{admin}{fields}) eq 'HASH'
                    && ref($ep->{admin}{fields}{$n}) eq 'HASH'
                    && ($ep->{admin}{fields}{$n}{type} // '') eq 'checkbox') {
                    $v = (defined($v) && lc("$v") !~ /\A(?:0|false|no|off|)\z/) ? 1 : 0;
                }
                push @call_args, $v;
                push @present, 1;
            } elsif ($p->{optional}) {
                push @call_args, Lyn::AdminPanel::_eval_default_literal($p->{default});
                push @present, 0;
            } else {
                push @call_args, undef;
                push @present, 1;
            }
        }
        while (@call_args && !$present[-1]) {
            pop @call_args;
            pop @present;
        }
        # params(id => 'int', ...): a path part not of its type is no such resource (404), any other argument a 400
        if (my $types = $ep->{param_types}) {
            my @p = @{ $ep->{fn_params} // [] };
            for my $i (0 .. $#call_args) {
                next unless $present[$i];
                my $n = ($p[$i] // {})->{name} // next;
                my $t = $types->{$n} or next;
                my ($ok, $v) = Lyn::Runtime::ServerRegistry->coerce($t, $call_args[$i]);
                die Lyn::HttpError->new(exists $params->{$n} ? 'Not found' : "$n must be " . Lyn::Runtime::ServerRegistry::_type_name($t),
                    status => exists $params->{$n} ? 404 : 400) unless $ok;
                $call_args[$i] = $v;
            }
        }
        return $ep->{sub}->(@call_args);
    });

    return $res if blessed($res) && $res->isa('Lyn::Http::Response');
    return Lyn::Http::Response->json($res);
}

sub _serve_static ($self, $path) {
    my $pub = $self->{config}->public_dir;
    return undef unless defined($pub) && -d $pub;
    return undef if $path =~ m{\.\.} || $path =~ /[\x00-\x1f\\]/;
    # Hidden files and folders (`.env`, `.git/`, `.htpasswd`) are never served; `.well-known/` is allowed
    return undef if $path =~ m{(?:\A|/)\.(?!well-known(?:/|\z))};
    my $rel = $path;
    $rel =~ s{\A/+}{};
    return undef unless length($rel);
    my $full = File::Spec->canonpath(File::Spec->catfile($pub, $rel));
    my $pub_canon = File::Spec->canonpath($pub);
    return undef unless index($full, "$pub_canon/") == 0 && -f $full;

    # Resolve symlinks: the real file must live inside the real public root
    my $real_full = realpath($full);
    my $real_pub  = realpath($pub_canon);
    return undef unless defined($real_full) && defined($real_pub) && index($real_full, "$real_pub/") == 0;

    open my $fh, '<:raw', $real_full or return undef;
    local $/;
    my $bytes = <$fh>;
    close $fh;

    my ($ext) = $full =~ /\.([A-Za-z0-9]+)\z/;
    my $ct = $MIME{ lc($ext // '') } // 'application/octet-stream';
    return Lyn::Http::Response->new(
        status  => 200,
        headers => {
            'Content-Type'  => $ct,
            'Cache-Control' => $self->{config}->dev ? 'no-cache' : 'public, max-age=3600',
        },
        body => $bytes // '',
    );
}

# ------------------------------------------------------------------------------------------------
# Errors

# Maps an exception to (status, JSON body). Lyn errors keep their status and message; anything else is an
# internal error: STDERR has its details, and so has the answer for a developer at this computer (Lyn::Dev::ErrorPage).
sub _error_payload ($self, $err, $req) {
    if (blessed($err) && $err->isa('Lyn::ValidationError')) {
        # (also as data.errors: what an RPC error carries beyond its message, which call() gives as its error data)
        return (422, { error => $err->message, errors => $err->errors, data => { errors => $err->errors } });
    }
    if (blessed($err) && $err->isa('Lyn::RpcError')) {
        my %body = (error => $err->message);
        $body{data} = $err->data if defined($err->data) && $err->isa('Lyn::RateLimitError');
        return ($err->status || 500, \%body);
    }
    Lyn::Dev::ErrorPage->log('internal error', $err);
    return (500, Lyn::Dev::ErrorPage->details($err, $self->{config})) if Lyn::Dev::ErrorPage->is_allowed($self->{config}, $req);
    return (500, { error => 'Internal server error' });
}

sub _handle_error ($self, $err, $req) {
    my ($status, $body) = $self->_error_payload($err, $req);
    my %hdrs;
    if (blessed($err) && $err->isa('Lyn::RateLimitError') && ref($err->data) eq 'HASH' && defined $err->data->{retry_after}) {
        $hdrs{'Retry-After'} = int($err->data->{retry_after});
    }
    # A page (a browser's GET) gets an HTML error page, an endpoint, RPC or JSON client JSON
    my $is_api = ($req->{_lyn_api} || $req->path =~ m{\A/_lyn/} || ($req->header('accept') // '') =~ /json/i
                  || $req->method !~ /\A(?:GET|HEAD)\z/);
    if ($is_api) {
        return Lyn::Http::Response->json($body, status => $status, headers => \%hdrs);
    }
    $hdrs{'Cache-Control'} //= 'no-store' if $status >= 500;
    if ($self->{config}->dev && !(blessed($err) && $err->isa('Lyn::RpcError'))) {
        return Lyn::Http::Response->html($body->{exception} ? Lyn::Dev::ErrorPage->html($err, $self->{config}) : Lyn::Dev::ErrorPage->plain,
            status => $status, headers => \%hdrs);
    }
    my $safe = Lyn::Runtime::Helpers::_lyn_esc($body->{error});
    my $title = $status >= 500 ? "$status Error" : $status;
    return Lyn::Http::Response->html(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>Lyn error</title></head><body style=\"font-family:system-ui;padding:32px;background:#1e1e1e;color:#f4f4f4\"><h1>$title</h1><pre style=\"background:#111;padding:16px;border-radius:6px;overflow:auto\">$safe</pre></body></html>",
        status  => $status,
        headers => \%hdrs,
    );
}

1;
