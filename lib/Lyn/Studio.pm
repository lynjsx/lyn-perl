package Lyn::Studio;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Lyn Studio, the development dashboard at /_lyn/studio. Its page is the same file in every Lyn port (Lyn::Dev::Ui);
# this module checks who asks and answers the page's API, whose contract is docs/studio-api.md of lyn-php.
#
# Every request passes, in this order: a Host name that another site can't point here (DNS rebinding), a request no
# other site made, and the developer: somebody at this computer (Lyn::Http::LocalVisitor), or whoever `guard` lets in.
# What changes something also needs POST and the header X-Lyn-Studio, which another site can't send.
use B ();
use Cwd ();
use Encode ();
use Lyn::SourceFile;
use File::Spec;
use JSON::PP ();
use Scalar::Util ();
use Time::HiRes ();
use Lyn;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Dev::ActivityStore;
use Lyn::Dev::Body;
use Lyn::Dev::Database;
use Lyn::Dev::Mask;
use Lyn::Dev::PortInfo;
use Lyn::Dev::SqlGuard;
use Lyn::Dev::TaskRuns;
use Lyn::Dev::Ui;
use Lyn::Env;
use Lyn::Errors;
use Lyn::Http::LocalVisitor;
use Lyn::Http::Response;
use Lyn::Json;
use Lyn::Queue;
use Lyn::Service;
use Lyn::Text;
use Lyn::Ui::UiKit;

use constant {
    PREFIX    => '/_lyn/studio',
    HOSTS_ENV => 'LYN_STUDIO_HOSTS',    # names Studio answers to besides localhost and IP addresses, comma-separated
};

# Each action: how it may be called, and what answers it
#   read      any method
#   call      from Studio's page only (X-Lyn-Studio): it fetches something from the web
#   mutation  the same, and POST
#   frame     only into Studio's own <iframe>
my %ACTIONS = (
    'overview'            => [ read     => '_overview' ],
    'routes'              => [ read     => '_routes' ],
    'graph'               => [ read     => '_graph' ],
    'services'            => [ read     => '_services' ],
    'middlewares'         => [ read     => '_middlewares' ],
    'impersonation'       => [ read     => '_impersonation' ],
    'impersonation/start' => [ mutation => '_impersonation_start' ],
    'impersonation/stop'  => [ mutation => '_impersonation_stop' ],
    'env/reveal'          => [ mutation => '_env_reveal' ],
    'db/connections'      => [ read     => '_db_connections' ],
    'db/tables'           => [ read     => '_db_tables' ],
    'db/rows'             => [ read     => '_db_rows' ],
    'db/query'            => [ mutation => '_db_query' ],
    'migrations'          => [ read     => '_migrations' ],
    'migrations/run'      => [ mutation => '_migrations_run' ],
    'migrations/rollback' => [ mutation => '_migrations_rollback' ],
    'queue'               => [ read     => '_queue' ],
    'queue/work'          => [ mutation => '_queue_work' ],
    'queue/retry'         => [ mutation => '_queue_retry' ],
    'queue/forget'        => [ mutation => '_queue_forget' ],
    'cache'               => [ read     => '_cache' ],
    'cache/forget'        => [ mutation => '_cache_forget' ],
    'cache/flush'         => [ mutation => '_cache_flush' ],
    'profiler'            => [ read     => '_profiler' ],
    'profiler/clear'      => [ mutation => '_profiler_clear' ],
    'ui/catalog'          => [ read     => '_ui_catalog' ],
    'ui/remote'           => [ call     => '_ui_remote' ],
    'ui/remote/preview'   => [ call     => '_ui_remote_preview' ],
    'ui/remote/demo'      => [ frame    => '_ui_remote_demo' ],
    'ui/remote/install'   => [ mutation => '_ui_remote_install' ],
    'ui/add'              => [ mutation => '_ui_add' ],
    'ui/crud'             => [ mutation => '_ui_crud' ],
    'ui/export'           => [ mutation => '_ui_export' ],
    'ui/install'          => [ mutation => '_ui_install' ],
    'diagnostics'         => [ read     => '_diagnostics' ],
    # What the app sent to people is for Studio's page alone, so these are calls
    'live'                => [ call     => '_live' ],
    'live/send'           => [ mutation => '_live_send' ],
    'schedules'           => [ read     => '_schedules' ],
    'schedules/run'       => [ mutation => '_schedules_run' ],
    'mail'                => [ call     => '_mail' ],
    'mail/message'        => [ call     => '_mail_message' ],
    'mail/clear'          => [ mutation => '_mail_clear' ],
);

use constant {
    LIVE_CHANNELS => 200,
    LIVE_EVENTS   => 50,
    LIVE_SCANNED  => 1000,         # the channels of so many kept events are listed
    LIVE_SHOWN    => 8 * 1024,
    LIVE_SENT     => 64 * 1024,
};

# `guard`: a sub that gets the request and lets it in by returning 1, for Studio on a server. `allowed_hosts`: names
# it answers to besides localhost, *.localhost and IP addresses (with a guard: the only ones, when given).
# `middlewares`: a sub that returns the app's middlewares. `remote`: config's studio_remote.
sub new ($class, $project, $profiler, %opts) {
    die "Lyn::Studio: guard must be a sub\n" if defined($opts{guard}) && ref($opts{guard}) ne 'CODE';
    return bless {
        project       => $project,
        profiler      => $profiler,
        guard         => $opts{guard},
        allowed_hosts => $opts{allowed_hosts} // [],
        middlewares   => $opts{middlewares} // sub { () },
    }, $class;
}

sub _json ($data, %opts) {
    return Lyn::Http::Response->json($data, %opts, headers => {
        'Cache-Control'          => 'no-store',
        'X-Content-Type-Options' => 'nosniff',
        %{ $opts{headers} // {} },
    });
}

sub _error ($message, $status, %headers) { return _json({ error => Lyn::Dev::Mask->message($message) }, status => $status, headers => \%headers) }

# ------------------------------------------------------------------------------------------------
# Who may use it

# A refusal for a request that Studio, or another developer tool (hot reload), must not answer; undef for one it may
sub refuse ($self, $req) {
    return $self->_host_error($req) // $self->_cross_site_error($req) // $self->_visitor_error($req);
}

# Whether this request is the developer's (its Host and its sender), whatever page it asks for: impersonation counts
# only for them, on the app's pages too, which other sites may link to
sub is_developer ($self, $req) {
    return defined($self->_host_error($req) // $self->_visitor_error($req)) ? 0 : 1;
}

sub _is_open ($self) { return $self->{project}->config->studio_remote ? 1 : 0 }

# A page on another site can point its own name at 127.0.0.1 (DNS rebinding): its requests then come from this computer
# and count as same-origin. Only the Host header gives it away, so Studio answers to names that can't be pointed
# anywhere: localhost, *.localhost, IP addresses, and the names the developer allowed.
sub _host_error ($self, $req) {
    return undef if $self->_is_open;
    my $allowed = Lyn::Http::LocalVisitor->allowed_names($self->{allowed_hosts}, HOSTS_ENV);
    return undef if $self->{guard} && !%$allowed;
    my $raw = $req->header('host');
    return undef unless defined($raw) && $raw =~ /\S/;    # (every browser sends it)
    my $name = Lyn::Http::LocalVisitor->host_name($raw);
    return undef if defined($name) && $allowed->{$name};
    return undef if !$self->{guard} && (Lyn::Http::LocalVisitor->is_local_host($raw) || Lyn::Http::LocalVisitor->is_ip_host($raw));
    my $shown = substr($name // $raw, 0, 200) =~ s/[^\x21-\x7e]/?/gr;
    return _error("Lyn Studio doesn't answer to the host name '$shown': only to localhost, *.localhost, IP addresses and the"
        . ' names you allow, so that a page on another site can\'t reach it through DNS rebinding. To open Studio at this name, add '
        . HOSTS_ENV . "=$shown to .env (or pass allowed_hosts to \$app->studio).", 403);
}

sub _cross_site_error ($self, $req) {
    # (what a browser says about its own pages; "cross-site", or anything no browser sends, is refused)
    return _error('Lyn dev tools do not answer requests from other sites. Open the URL directly.', 403)
        unless lc($req->header('sec-fetch-site') // '') =~ /\A[ \t]*(?:same-origin|same-site|none)?[ \t]*\z/;
    return $self->_origin_error($req);
}

# An Origin that isn't this host. ("null" is what a sandboxed page sends: it can't add X-Lyn-Studio.)
sub _origin_error ($self, $req) {
    my $origin = $req->header('origin');
    return undef if !defined($origin) || $origin eq 'null';
    my $refused = _error('Cross-origin requests to Lyn Studio are not allowed', 403);
    my ($scheme, $host, $port) = $origin =~ m{\A([a-z][a-z0-9+.-]*)://(\[[0-9a-f:.]+\]|[^/:\s@]+)(?::([0-9]+))?/?\z}i or return $refused;
    my ($own, $own_port) = lc($req->header('host') // '') =~ /\A\s*(\[[0-9a-f:.]+\]|[^:\s]+)(?::([0-9]+))?\s*\z/ or return $refused;
    my $default = lc($scheme) eq 'https' ? 443 : 80;
    return lc($host) eq $own && ($port // $default) == ($own_port // $default) ? undef : $refused;
}

sub _visitor_error ($self, $req) {
    return undef if $self->_is_open;
    if ($self->{guard}) {
        # Exactly 1 (or a JSON true): a guard that returns a user, or a list, must not open Studio, which can run SQL
        # and impersonate users. It sees who is signed in, not the account Studio switched to.
        local $req->{impersonated} = undef;
        return undef if Lyn::Dev::Body->is_true(scalar $self->{guard}->($req));
        return _error('Forbidden', 403);
    }
    return undef if Lyn::Http::LocalVisitor->is_local($req);
    return _error('Lyn Studio is restricted to localhost unless an explicit guard is configured'
        . Lyn::Http::LocalVisitor->reason($req), 403);
}

# ------------------------------------------------------------------------------------------------

sub handle ($self, $req) {
    my $refused = $self->refuse($req);
    return $refused if $refused;
    $self->_activity->renew;    # (Studio is in use: mails and runs of tasks are kept for its Activity pages)
    my $sub = substr($req->path, length PREFIX);
    if ($sub eq '' || $sub eq '/') {
        return Lyn::Http::Response->html(Lyn::Dev::Ui->page('studio.html', __STUDIO_GRAPH_JS__ => Lyn::Dev::Ui->file('studio-graph.js')), headers => {
            'Cache-Control'          => 'no-store',
            'X-Content-Type-Options' => 'nosniff',
            'X-Frame-Options'        => 'DENY',
            'Referrer-Policy'        => 'no-referrer',
        });
    }
    return Lyn::Http::Response->text('Not Found', status => 404) unless $sub =~ s{\A/api/}{};
    my ($guard, $method) = @{ $ACTIONS{$sub} // return _error('Unknown studio endpoint', 404) };
    return _error('Unknown studio endpoint', 404) if $sub =~ /\Amail/ && !grep { $_ eq 'activity.mail' } @{ Lyn::Dev::PortInfo->studio_features };
    my $res = $guard eq 'read' ? undef : $guard eq 'frame' ? $self->_frame_error($req)
        : $guard eq 'mutation' && $req->method ne 'POST' ? _error('Method Not Allowed', 405, Allow => 'POST') : $self->_call_error($req);
    return $res if $res;
    return eval { $self->$method($req) } // _failure($@);
}

# What went wrong, as an answer: a Lyn::HttpError with its status, anything else a 500
sub _failure ($err, $status = 500) {
    $status = $err->status if Scalar::Util::blessed($err) && $err->isa('Lyn::HttpError') && $err->status;
    return _error(_message($err), $status);
}

# An error's text without the place in Lyn's own code, and without secrets
sub _message ($err) { return Lyn::Dev::Mask->error($err) || 'Unknown error' }

# A call from Studio's own page: X-Lyn-Studio, which another site can't add without a CORS preflight that Studio never
# answers, and nothing that says it came from another site
sub _call_error ($self, $req) {
    return _error('Missing X-Lyn-Studio header', 403) unless ($req->header('x-lyn-studio') // '') eq '1';
    my $site = $req->header('sec-fetch-site');
    return _error('Cross-site requests to Lyn Studio are not allowed', 403) if defined($site) && lc($site) !~ /\A(?:same-origin|none)\z/;
    return $self->_origin_error($req);
}

# A page Studio loads into its own frame, which can't carry a header: the browser must say it comes from the same origin.
# Without Sec-Fetch-Site it is refused, because the page runs code.
sub _frame_error ($self, $req) {
    return Lyn::Http::Response->text('Lyn Studio only shows this page inside Studio itself (it needs a browser that sends Sec-Fetch-Site: same-origin).', status => 403)
        unless lc($req->header('sec-fetch-site') // '') eq 'same-origin';
    return $self->_origin_error($req);
}

# ------------------------------------------------------------------------------------------------
# Overview

sub _bool ($v) { return $v ? JSON::PP::true : JSON::PP::false }

# A file name or other bytes as text
sub _chars ($text) { return Lyn::Text->chars($text) }

sub _activity ($self) { return $self->{activity} //= Lyn::Dev::ActivityStore->new($self->{project}->config->cache_dir) }

# A path as the pages show it: below the project's folder
sub _rel_path ($self, $file) {
    my $root = $self->{project}->config->root =~ s{/*\z}{/}r;
    return _chars(index($file, $root) == 0 ? substr($file, length $root) : $file);
}

# Compiles what changed. A file that doesn't compile isn't an error here: the page shows what was loaded last, and
# Diagnostics what is wrong.
sub _refresh ($self) { return eval { $self->{project}->reload_if_changed; 1 } }

sub _overview ($self, $req) {
    my $proj  = $self->{project};
    my $start = Time::HiRes::time();
    $self->_refresh;
    my $refresh = (Time::HiRes::time() - $start) * 1000;
    my @comps       = values %{ $proj->components };
    my $interactive = grep { $_->{meta}{interactive} } @comps;
    my $entries     = $self->{profiler}->entries;
    # A database that can't be opened or read isn't connected and doesn't hide the rest: its own tab says why
    my $db     = eval { Lyn::Dev::Database->open };
    my $tables = $db && eval { $db->tables };
    my ($name) = @{ Lyn::Dev::Database->connections };
    return _json({
        root                       => _chars($proj->config->root),
        navigation                 => $proj->config->navigation,
        filesCount                 => scalar keys %{ $proj->files },
        componentsCount            => scalar @comps,
        interactiveComponentsCount => $interactive,
        staticComponentsCount      => @comps - $interactive,
        pagesCount                 => scalar @{ $proj->page_routes },
        endpointsCount             => scalar @{ $proj->endpoints },
        serverFunctionsCount       => scalar @{ $proj->server_registry->callable },
        dbConnected                => _bool($tables),
        dbDriver                   => $db ? $db->driver : defined Lyn::Dev::Database->connection_name ? $name->{driver} : undef,
        tablesCount                => scalar @{ $tables || [] },
        recentRequests             => scalar @$entries,
        recentErrors               => scalar(grep { ($_->{status} // 0) >= 500 || defined $_->{error} } @$entries),
        lastCompile                => $proj->last_compile,
        refreshMs                  => 0 + sprintf('%.2f', $refresh),
        env                        => $self->_env_rows,
        framework                  => Lyn::Dev::PortInfo->framework($self->{project}->config),
        features                   => Lyn::Dev::PortInfo->studio_features,
        text                       => Lyn::Dev::PortInfo->studio_text,
    });
}

# The LYN_ / PLACK_ / ... process variables plus every value loaded from a .env file by Lyn::Env->load. A secret arrives
# with its middle hidden (`sk_l••••••••3f9a`) and `masked` set; its full value is only sent when asked for, through
# env/reveal, and only for a value from a .env file.
sub _env_rows ($self) {
    my %rows;
    for my $k (sort keys %ENV) {
        next unless $k =~ /\A(?:LYN_|PLACK_|MOJO_|DANCER_|PERL|PORT|HOST|APP_ENV)/;
        $rows{$k} = $ENV{$k} // '';
    }
    for my $k (@{ Lyn::Env->loaded_keys }) {
        $rows{$k} = Lyn::Env->loaded($k);
    }
    my @out;
    for my $k (sort keys %rows) {
        my $v      = $rows{$k};
        my $secret = Lyn::Dev::Mask->is_secret_name($k);
        my $shown  = !$secret ? $v
                   : length($v) ? Lyn::Env->mask_middle($v)
                   : ("\x{2022}" x 8) . ' (redacted)';
        push @out, {
            key      => _chars($k),
            value    => _chars($shown),
            masked   => _bool($secret),
            fromFile => _bool(defined Lyn::Env->loaded($k)),
        };
    }
    return \@out;
}

sub _env_reveal ($self, $req) {
    my $key   = Lyn::Dev::Body->of($req)->text('key');
    my $value = length($key) ? Lyn::Env->loaded($key) : undef;
    return _error('Unknown .env variable', 404) unless defined $value;
    return _json({ key => $key, value => _chars("$value") });
}

sub _services ($self, $req) {
    my $self_name = Lyn::Env->get('LYN_SERVICE_NAME') // $self->{project}->config->name // 'app';
    return _json({
        self     => _chars("$self_name"),
        services => [ map { { %$_, name => _chars($_->{name}), url => _chars($_->{url}), urls => [ _chars($_->{url}) ], replicas => 1, prefixes => [] } } @{ Lyn::Service->services } ],
    });
}

# ------------------------------------------------------------------------------------------------
# Routes, graph, guards

sub _params ($params, $types) {
    return [ map { {
        name     => $_->{name},
        type     => $types && $types->{ $_->{name} } ? "$types->{ $_->{name} }" : 'mixed',
        optional => _bool($_->{optional} // defined $_->{default}),
    } } @{ $params // [] } ];
}

# save_task($title, $done = 0)
sub _signature ($fn) {
    return "$fn->{name}(" . join(', ', map {
        ($_->{sigil} // '$') . $_->{name} . (defined $_->{default} && !ref $_->{default} ? " = $_->{default}" : '')
    } @{ $fn->{params} // [] }) . ')';
}

sub _routes ($self, $req) {
    $self->_refresh;
    my $proj  = $self->{project};
    my $comps = $proj->components;
    my @pages = map { {
        method     => 'GET',
        path       => _chars($_->{pattern}),
        component  => $_->{comp},
        layouts    => [ @{ $_->{layouts} // [] } ],
        attributes => Lyn::Dev::PortInfo->annotations($comps->{ $_->{comp} } // {}),
    } } @{ $proj->page_routes };
    my @endpoints = map {
        my $ep = $_;
        map { {
            method     => $_,
            path       => _chars($ep->{pattern}),
            function   => $ep->{name},
            params     => _params($ep->{fn_params}, $ep->{param_types}),
            attributes => Lyn::Dev::PortInfo->annotations($ep),
        } } @{ $ep->{methods} };
    } @{ $proj->endpoints };
    my @functions = map { {
        function   => $_->{name},
        path       => $self->_rel_path($_->{file} // ''),
        line       => 0 + ($_->{line} // 0),
        callers    => [ sort map { $self->_rel_path($_) } @{ $_->{callers} // [] } ],
        params     => _params($_->{params}, $_->{param_types}),
        signature  => _signature($_),
        attributes => Lyn::Dev::PortInfo->annotations($_),
    } } @{ $proj->server_registry->callable };
    return _json({ pages => \@pages, endpoints => \@endpoints, serverFunctions => \@functions });
}

# Components, props, what renders what, and the contexts each component reads or writes
sub _graph ($self, $req) {
    $self->_refresh;
    return _json($self->{project}->graph);
}

# A middleware as Studio names it: its sub's name, or where an anonymous one was written
sub _middleware_name ($self, $code) {
    my $cv = B::svref_2object($code);
    my $gv = $cv->GV;
    my $name = $gv->isa('B::SPECIAL') ? '__ANON__' : $gv->STASH->NAME . '::' . $gv->NAME;
    return _chars($name) unless $name =~ /__ANON__\z/;
    my $start = $cv->START;
    return 'sub { ... }' unless $start->can('line');
    return 'sub at ' . $self->_rel_path(File::Spec->canonpath($start->file)) . ':' . $start->line;
}

sub _middlewares ($self, $req) {
    $self->_refresh;
    my $proj  = $self->{project};
    my $comps = $proj->components;
    my $row   = sub ($kind, $method, $target, $symbol, @from) {
        # (@from: the annotated things that guard it, itself first; a page is guarded by its layouts too)
        my (@shown, $protected);
        for my $i (0 .. $#from) {
            my $entry = $from[$i];
            $protected ||= defined($entry->{auth}) || grep { $_->{enforce} // 1 } @{ $entry->{permissions} // [] };
            push @shown, map { $i ? "$_ (layout $entry->{name})" : $_ } @{ Lyn::Dev::PortInfo->annotations($entry) };
        }
        return { kind => $kind, method => $method, target => _chars($target), symbol => $symbol, middlewares => \@shown, protected => _bool($protected) };
    };
    my @routes = map { $row->(page => 'GET', $_->{pattern}, $_->{comp}, map { $comps->{$_} // () } $_->{comp}, @{ $_->{layouts} // [] }) } @{ $proj->page_routes };
    for my $ep (@{ $proj->endpoints }) {
        push @routes, map { $row->(endpoint => $_, $ep->{pattern}, $ep->{name}, $ep) } @{ $ep->{methods} };
    }
    push @routes, map { $row->(rpc => 'RPC', "$_->{name}()", $_->{name}, $_) } @{ $proj->server_registry->callable };
    return _json({
        global  => [ ($proj->config->security_headers ? 'security headers ("security_headers" in lyn.json)' : ()),
                     map { $self->_middleware_name($_) } $self->{middlewares}->() ],
        builtin => [ map { { name => $_->[0], usage => $_->[1], description => $_->[2] } }
            [ 'Lyn::Auth->session_middleware', '$app->use(Lyn::Auth->session_middleware)', 'Signs the visitor in from the signed session cookie' ],
            [ 'Lyn::Auth->bearer_middleware', '$app->use(Lyn::Auth->bearer_middleware)', 'Signs API clients in from an Authorization: Bearer token' ],
            [ 'Lyn::Auth->csrf_middleware', '$app->use(Lyn::Auth->csrf_middleware)', 'Requires a CSRF token on form posts' ],
            [ 'auth(...)', q{auth(); or auth('admin');}, 'Requires a signed-in user & optional ability (a sign-in redirect on pages, 401/403 on API/RPC)' ],
            [ 'permission(...)', q{permission('tasks.edit');}, 'Requires a permission of the access control in the Admin Console' ],
            [ 'rate_limit(...)', 'rate_limit(max => 60, per => 60);', 'Per-IP rate limiter with HTTP 429 & Retry-After' ],
            [ 'middleware(...)', q{middleware('audit');}, 'Runs a middleware of your own, named with $app->middleware(audit => sub ($req, $next) { ... })' ],
        ],
        routes => \@routes,
    });
}

# ------------------------------------------------------------------------------------------------
# Impersonation

# Who this browser is: the user the app sees, and who is signed in underneath while impersonating
sub _identity ($self, $req) {
    my $real = $req->real_user // Lyn::Auth->user;
    my $on   = $req->is_impersonating;
    return (
        currentUser     => _account_summary($on ? $req->user : $real),
        isImpersonating => _bool($on),
        impersonatorId  => $on ? (_account_summary($real) // {})->{id} : undef,
    );
}

# Only what the page shows: a users row can hold tokens and other columns that don't belong in a dev tool's output
sub _account_summary ($user) {
    return undef unless defined $user;
    my $get = sub (@keys) {
        for my $k (@keys) {
            my $v = (Scalar::Util::reftype($user) // '') eq 'HASH' ? $user->{$k} : undef;
            return $v if defined($v) && !ref($v) && length($v);
        }
        return undef;
    };
    return {
        id => $get->(Lyn::Auth->id_column, 'id'),
        map { $_->[0] => _chars($get->(@{ $_->[1] })) } [ name => [qw(name full_name fullName display_name username)] ], [ email => ['email'] ], [ role => ['role'] ],
    };
}

sub _impersonation ($self, $req) {
    return _json({ $self->_identity($req), accounts => [ map { _account_summary($_) } @{ Lyn::Auth->impersonatable_accounts(50) } ] });
}

sub _impersonation_start ($self, $req) {
    my $body  = Lyn::Dev::Body->of($req);
    my $id    = $body->id;
    my $email = $body->trimmed('email');
    return _error('Specify an account id or email to impersonate', 400) unless defined($id) || length($email);
    # Nothing about the session changes before there is an account to change to
    my $account = Lyn::Auth->find_account(defined($id) ? (id => "$id") : (email => $email));
    return _error('No account with ' . (defined($id) ? "the id '$id'" : "the email '$email'"), 404) unless defined $account;
    my $cookie = Lyn::Auth->impersonation_cookie($account->{ Lyn::Auth->id_column });
    $req->impersonate($account);
    Lyn::Auth->clear_cache;
    return _json({ ok => JSON::PP::true, $self->_identity($req) }, headers => { 'Set-Cookie' => $cookie });
}

sub _impersonation_stop ($self, $req) {
    $req->impersonate(undef);
    Lyn::Auth->clear_cache;
    return _json({ ok => JSON::PP::true, $self->_identity($req) }, headers => { 'Set-Cookie' => Lyn::Auth->clear_impersonation_cookie });
}

# ------------------------------------------------------------------------------------------------
# Database

sub _not_connected () { die Lyn::HttpError->new('Database is not connected', status => 400) }

sub _db_connections ($self, $req) {
    return _json({
        default     => _chars(Lyn::Dev::Database->connection_name),
        connections => [ map { { name => _chars($_->{name}), driver => $_->{driver} } } @{ Lyn::Dev::Database->connections } ],
    });
}

# The connection a request names ($asked: '' for none), as (its name, whether it is the default one); () without any
sub _connection ($asked) {
    my $default = Lyn::Dev::Database->connection_name;
    return defined($default) ? ($default, 1) : () unless length $asked;
    my ($name) = grep { _chars($_) eq $asked } map { $_->{name} } @{ Lyn::Dev::Database->connections };
    die Lyn::HttpError->new('No connection is called "' . substr($asked, 0, 100) . '"', status => 404) unless defined $name;
    return ($name, defined($default) && $name eq $default ? 1 : 0);
}

sub _db_tables ($self, $req) {
    my ($name, $is_default) = _connection($req->query('connection') // '');
    return _json({ connected => JSON::PP::false, tables => [] }) unless defined $name;
    my $db = Lyn::Dev::Database->open($name);
    my @tables;
    for my $table (@{ $db->tables }) {
        # One table that can't be read (no permission, a missing extension) doesn't hide the others. Those of another
        # connection aren't counted: a reporting database can have tables of billions.
        push @tables, eval { +{ name => $table, rows => $is_default ? $db->count($table) : undef, columns => $db->columns($table) } }
            // { name => $table, rows => undef, columns => [], error => _message($@) };
    }
    return _json({ connected => JSON::PP::true, driver => $db->driver, tables => \@tables });
}

# A query parameter as text or a whole number
sub _query_text ($req, $name) { return ($req->query($name) // '') =~ s/\A\s+|\s+\z//gr }
sub _query_number ($req, $name, $default, $max) {
    my $value = _query_text($req, $name);
    return $default unless $value =~ /\A0*([1-9][0-9]*)\z/;
    return length($1) > length($max) || $1 > $max ? $max : 0 + $1;
}

sub _db_rows ($self, $req) {
    my ($name) = _connection($req->query('connection') // '');
    my $db     = Lyn::Dev::Database->open($name // _not_connected());
    my $table  = $req->query('table') // '';
    return _error('Unknown table', 404) unless grep { $_ eq $table } @{ $db->tables };
    return _json($db->rows($table, _query_number($req, 'page', 1, 1_000_000_000), _query_number($req, 'perPage', 25, 100)));
}

sub _db_query ($self, $req) {
    my $body   = Lyn::Dev::Body->of($req);
    my $sql    = $body->trimmed('sql');
    my $write  = $body->exactly_true('allowWrite');
    my ($name) = _connection($body->text('connection'));
    _not_connected() unless defined $name;
    return _error('SQL query is required', 400) unless length $sql;
    my $db = Lyn::Dev::Database->open($name);
    utf8::encode(my $bytes = $sql);
    my $problem = Lyn::Dev::SqlGuard->problem($bytes, $db->connection->dialect);
    return _error("Not run, because $problem. To run it anyway, enable \"Allow write queries\"", 403) if defined($problem) && !$write;
    my $start = Time::HiRes::time();
    my $ms    = sub { 0 + sprintf('%.2f', (Time::HiRes::time() - $start) * 1000) };
    if (!defined $problem) {
        my $read = $db->read($sql, 200);
        return _json({ type => 'select', rows => $db->objects($read), count => 0 + $read->{count}, durationMs => $ms->() });
    }
    my $affected = $db->write($sql);
    return _json({ type => 'statement', affected => 0 + $affected, durationMs => $ms->() });
}

sub _migrations_dir ($self) { return $self->{project}->config->migrations_dir }

sub _migration_rows ($self, $migrator) {
    return [ map { {
        migration => _chars($_->{name}),
        status    => $_->{ran} ? 'ran' : 'pending',
        batch     => defined($_->{batch}) ? 0 + $_->{batch} : undef,
        ran_at    => defined($_->{ran_at}) ? "$_->{ran_at}" : undef,
    } } @{ $migrator->status($self->_migrations_dir) } ];
}

sub _migrations ($self, $req) {
    my ($name) = _connection($req->query('connection') // '');
    return _json({ connected => JSON::PP::false, migrations => [] }) unless defined $name;
    my $migrator = Lyn::Db::Migrator->new(Lyn::Dev::Database->open($name)->connection);
    return _json({
        connected  => JSON::PP::true,
        directory  => $self->_rel_path($self->_migrations_dir),
        runnable   => JSON::PP::true,
        migrations => $self->_migration_rows($migrator),
    });
}

# Runs or undoes migrations on the connection the request names. A process handles one request at a time, so that
# connection can stand in for the default one: a migration that names none doesn't reach another database.
sub _migrating ($self, $req, $key, $work) {
    my ($name, $is_default) = _connection(Lyn::Dev::Body->of($req)->text('connection'));
    my $conn     = Lyn::Dev::Database->open($name // _not_connected())->connection;
    my $migrator = Lyn::Db::Migrator->new($conn);
    my $names    = $is_default ? $work->($migrator) : Lyn::Db->with_default($conn, sub { $work->($migrator) });
    return _json({ ok => JSON::PP::true, $key => [ map { _chars($_) } @$names ], migrations => $self->_migration_rows($migrator) });
}

sub _migrations_run ($self, $req) {
    return $self->_migrating($req, applied => sub ($migrator) { $migrator->migrate($self->_migrations_dir) });
}

sub _migrations_rollback ($self, $req) {
    return $self->_migrating($req, rolledBack => sub ($migrator) { $migrator->rollback($self->_migrations_dir) });
}

# ------------------------------------------------------------------------------------------------
# Queue. Lyn Perl's jobs are kept in memory or in files, not in the database, and there is one queue, "default".

sub _time ($t) { return defined($t) ? int($t) : undef }

# The error of a job, or what it says about itself: whole, but without secrets
sub _said ($text) { return defined($text) ? Lyn::Dev::Mask->secrets($text) : undef }

# An error's class and text, for one kept as text: "My::Error: it broke" has both
sub _error_parts ($text) {
    return $text =~ /\A([A-Za-z_]\w*(?:::\w+)+): (.*)\z/s ? ($1, $2) : ('die', $text);
}

sub _queue_stats ($self) {
    my $n = Lyn::Queue->counts;
    my $open = $n->{pending} + $n->{delayed} + $n->{reserved};
    return { %$n, queues => { ($open ? (default => $open) : ()) } };
}

sub _queue ($self, $req) {
    my @failed = @{ Lyn::Queue->failed_jobs };
    splice @failed, 50 if @failed > 50;
    return _json({
        connected   => JSON::PP::true,
        initialized => JSON::PP::true,
        stats       => $self->_queue_stats,
        jobs        => [ map { {
            id          => $_->{id},
            queue       => 'default',
            name        => _chars($_->{name}),
            payload     => $_->{payload},
            attempts    => 0 + $_->{attempts},
            maxAttempts => 0 + $_->{max_attempts},
            priority    => 0,
            availableAt => _time($_->{available_at}),
            reservedAt  => $_->{status} eq 'running' ? _time($_->{reserved_at} // $_->{updated_at}) : undef,
            reservedBy  => $_->{status} eq 'running' ? $_->{reserved_by} : undef,
            uniqueKey   => $_->{unique_key},
            lastError   => _said($_->{error}),
            createdAt   => _time($_->{created_at}),
        } } @{ Lyn::Queue->jobs(50) } ],
        failed => [ map {
            my ($class, $text) = _error_parts(_said($_->{error} // '') =~ s/\s+\z//r);
            {
                id              => $_->{id},
                queue           => 'default',
                name            => _chars($_->{name}),
                payload         => Lyn::Json->encoder->canonical(1)->encode($_->{payload}),
                attempts        => 0 + $_->{attempts},
                exception_class => $class,
                error_message   => $text,
                trace           => undef,
                failed_at       => _time($_->{failed_at} // $_->{updated_at} // $_->{created_at}),
            }
        } @failed ],
        progress => [ map { {
            jobId     => $_->{id},
            queue     => 'default',
            name      => _chars($_->{name}),
            status    => $_->{status},
            progress  => 0 + $_->{percent},
            message   => _said($_->{message} // ''),
            result    => $_->{result},
            error     => _said($_->{error}),
            updatedAt => _time($_->{updated_at} // $_->{created_at}),
        } } @{ Lyn::Queue->recent_progress(25) } ],
    });
}

sub _queue_work ($self, $req) {
    my $body  = Lyn::Dev::Body->of($req);
    my $queue = $body->trimmed('queue');
    my $max   = $body->number('maxJobs', 25, 1, 100);
    my $done  = 0;
    # (another queue than the only one there is has no jobs)
    if ($queue eq '' || grep { $_ eq 'default' } split /\s*,\s*/, $queue) {
        local $Lyn::Project::ACTIVE_PROJECT = $self->{project};
        $done++ while $done < $max && Lyn::Queue->work_next;
    }
    return _json({ ok => JSON::PP::true, processed => $done, stats => $self->_queue_stats });
}

# The failed jobs $body names: an id, or all of them
sub _failed_job ($body, $work) {
    return $work->('all') if $body->flag('all');
    my $id = $body->id // die Lyn::HttpError->new('Specify a failed job id or all=true', status => 400);
    my $done = $id eq 'all' ? [] : $work->("$id");
    die Lyn::HttpError->new("There is no failed job $id: it was retried or removed already", status => 404) unless @$done;
    return $done;
}

sub _queue_retry ($self, $req) {
    my $body = Lyn::Dev::Body->of($req);
    my $done = _failed_job($body, sub ($id) { Lyn::Queue->retry($id) });
    return _json({ ok => JSON::PP::true, retried => scalar @$done, ($body->flag('all') ? () : (jobId => $done->[0])), stats => $self->_queue_stats });
}

sub _queue_forget ($self, $req) {
    my $done = _failed_job(Lyn::Dev::Body->of($req), sub ($id) { Lyn::Queue->forget($id) });
    return _json({ ok => JSON::PP::true, removed => scalar @$done, stats => $self->_queue_stats });
}

# ------------------------------------------------------------------------------------------------
# Cache, profiler, diagnostics

# The keys of the cache, not the values: those may be what one visitor saw
sub _cache ($self, $req) {
    my $entries = eval { Lyn::Cache->entries(200) };
    my $error   = $@ ? _message($@) : undef;
    return _json({
        store   => ref(Lyn::Cache->store) =~ s/.*:://r,
        listed  => _bool(Lyn::Cache->store->can('entries')),
        entries => [ map { { key => _cache_key($_->{key}), bytes => 0 + $_->{bytes}, expiresAt => _time($_->{expires_at}) } } @{ $entries // [] } ],
        now     => time(),
        error   => $error,
    });
}

# A key as text: one from a file without `use utf8` is UTF-8 bytes
sub _cache_key ($key) {
    my $text = "$key";
    return utf8::downgrade($text, 1) && utf8::decode($text) ? $text : $key;
}

sub _cache_forget ($self, $req) {
    my $key = Lyn::Dev::Body->of($req)->text('key');
    return _error('Missing key', 422) unless length $key;
    my @keys = $key;
    if ($key =~ /[^\x00-\x7f]/) {    # (put as characters or as bytes: the list shows both alike)
        utf8::encode(my $bytes = $key);
        push @keys, $bytes;
        push @keys, my $latin = $key if utf8::downgrade($key, 1);    # (Lyn::Cache::RedisStore sends these as they are)
    }
    return _error('This entry isn\'t a cached value: it keeps a signed-out session, or a used token, from being accepted again', 409)
        if grep { Lyn::Cache->is_kept($_) } @keys;
    Lyn::Cache->forget($_) for @keys;
    return _json({ ok => JSON::PP::true });
}

sub _cache_flush ($self, $req) { return _json({ ok => _bool(Lyn::Cache->flush) }) }

sub _profiler ($self, $req) { return _json({ entries => $self->{profiler}->entries }) }

sub _profiler_clear ($self, $req) {
    $self->{profiler}->clear;
    return _json({ ok => JSON::PP::true });
}

sub _diagnostics ($self, $req) {
    my $check    = $self->{project}->check_all;
    my @problems = map { {
        message => _message($_->{message}),
        file    => $self->_rel_path($_->{file} // ''),
        line    => 0 + ($_->{line} // 0),
        column  => 0 + ($_->{col} // 0),
    } } @{ $check->{diagnostics} };
    my %errors = map { $self->_rel_path($_) => 0 } @{ $check->{checked} };
    $errors{$_}++ for grep { length } map { $_->{file} } @problems;
    return _json({
        files    => 0 + $check->{files},
        checked  => [ map { { file => $_, errors => $errors{$_}, warnings => 0 } } sort { $errors{$b} <=> $errors{$a} || $a cmp $b } keys %errors ],
        problems => \@problems,
    });
}

# ------------------------------------------------------------------------------------------------
# UI kit

sub _components_dir ($self) { return $self->{project}->config->components_dir }

# (a source file has no namespace: a component is found by its name)
sub _components_target ($self) {
    return (componentsDir => $self->_rel_path($self->_components_dir), componentsNamespace => 'no namespace');
}

# What new files are called: "extension" in lyn.json
sub _extension ($self) { return (extension => $self->{project}->config->extension) }

sub _is_installed ($self, $name) {
    utf8::encode($name) if utf8::is_utf8($name);
    return _bool(-f Lyn::SourceFile->target($self->_components_dir, $name));
}

# Runs what the developer asked for: what it says went wrong is about the request (400), unless it has a status
sub _attempt ($work) {
    my @done = eval { $work->() };
    return wantarray ? @done : $done[0] unless $@;
    die $@ if ref $@;
    die Lyn::HttpError->new(_message($@), status => 400);
}

sub _ui_catalog ($self, $req) {
    $self->_refresh;
    my $db = eval { Lyn::Dev::Database->open };
    return _json({
        catalog => [ map { {
            name        => $_->{name},
            version     => $_->{version},
            category    => $_->{category},
            description => $_->{description},
            tags        => $_->{tags},
            installed   => $self->_is_installed($_->{name}),
        } } @{ Lyn::Ui::UiKit->catalog } ],
        $self->_components_target,
        tables => $db ? [ grep { !/\A_?lyn_/ } @{ (eval { $db->tables }) // [] } ] : [],
        files  => [ sort map { $self->_rel_path($_) } keys %{ $self->{project}->files } ],
    });
}

sub _repo ($req) {
    require Lyn::Ui::RemoteRegistry;
    return (_query_text($req, 'repo') || Lyn::Ui::RemoteRegistry::DEFAULT_REPO(), _query_text($req, 'branch') || Lyn::Ui::RemoteRegistry::DEFAULT_BRANCH());
}

sub _ui_remote ($self, $req) {
    my ($repo, $branch) = _repo($req);
    my $data = Lyn::Ui::RemoteRegistry->list($repo, $branch, cache_dir => $self->{project}->config->cache_dir, refresh => _query_text($req, 'refresh') eq '1');
    $_->{installed} = $self->_is_installed($_->{name}) for @{ $data->{items} };
    return _json({ %$data, $self->_components_target });
}

sub _ui_remote_preview ($self, $req) {
    my ($repo, $branch) = _repo($req);
    my $file = _query_text($req, 'file');
    return _error('File parameter is required', 400) unless length $file;
    return _json(Lyn::Ui::RemoteRegistry->preview($file, $repo, $branch));
}

# A remote component and its demo as an interactive page, for the sandboxed frame in Studio's page. Their code is
# compiled and run in a process of its own (Lyn::Ui::RemoteDemo).
sub _ui_remote_demo ($self, $req) {
    require Lyn::Ui::RemoteDemo;
    my ($repo, $branch) = _repo($req);
    my ($file, $demo) = (_query_text($req, 'file'), _query_text($req, 'demo'));
    my $headers = Lyn::Ui::RemoteDemo->headers;
    return Lyn::Http::Response->text('Both file and demo parameters are required', status => 400, headers => $headers) unless length($file) && length($demo);
    my $html = eval {
        my $component = Lyn::Ui::RemoteRegistry->preview($file, $repo, $branch);
        my $page      = Lyn::Ui::RemoteRegistry->preview($demo, $repo, $component->{commit});    # (of the same commit)
        Lyn::Ui::RemoteDemo->render($component->{source}, $page->{source}, title => Lyn::SourceFile->name($file) . ' Demo');
    };
    return Lyn::Http::Response->text(_message($@), status => 500, headers => $headers) unless defined $html;
    return Lyn::Http::Response->html($html, headers => $headers);
}

sub _ui_remote_install ($self, $req) {
    require Lyn::Ui::RemoteRegistry;
    my $body   = Lyn::Dev::Body->of($req);
    my $file   = $body->trimmed('file');
    my $repo   = $body->trimmed('repo')   || Lyn::Ui::RemoteRegistry::DEFAULT_REPO();
    my $branch = $body->trimmed('branch') || Lyn::Ui::RemoteRegistry::DEFAULT_BRANCH();
    my $force  = $body->flag('force');
    my $commit = $body->text('commit');
    return _error('Component file is required', 400) unless length $file;
    # Installs the commit the user looked at, not whatever the branch points to by now
    return _error('"commit" must be a full commit id (40 or 64 hexadecimal digits)', 422) if length($commit) && $commit !~ /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/;
    my $done = _attempt(sub {
        Lyn::Ui::RemoteRegistry->install($file, $self->_components_dir, repo => $repo, branch => $branch, commit => $commit, overwrite => $force, $self->_extension,
            components => [ keys %{ $self->{project}->components } ]);
    });
    return $self->_installed($done->{path}, commit => $done->{commit}, sha256 => $done->{sha256});
}

sub _installed ($self, $path, %more) {
    $self->_refresh;
    return _json({ ok => JSON::PP::true, path => $self->_rel_path($path), namespace => { $self->_components_target }->{componentsNamespace}, %more });
}

sub _ui_add ($self, $req) {
    my $body  = Lyn::Dev::Body->of($req);
    my $name  = $body->trimmed('name');
    my $force = $body->flag('force');
    return _error('Component name is required', 400) unless length $name;
    return $self->_installed(_attempt(sub { Lyn::Ui::UiKit->add($name, $self->_components_dir, overwrite => $force, $self->_extension) }));
}

sub _ui_install ($self, $req) {
    my $body   = Lyn::Dev::Body->of($req);
    my $bundle = $body->trimmed('bundle');
    my $force  = $body->flag('force');
    return _error('Paste a .lyn-ui.json bundle to install', 400) unless length $bundle;
    return $self->_installed(_attempt(sub {
        die "Paste the bundle's JSON text\n" unless $bundle =~ /\A\{/;
        Lyn::Ui::UiKit->install($bundle, $self->_components_dir, overwrite => $force, $self->_extension, components => [ keys %{ $self->{project}->components } ]);
    }));
}

# Packages a source file the project has loaded (no other path); the bundle is returned, not written
sub _ui_export ($self, $req) {
    my $body = Lyn::Dev::Body->of($req);
    my $file = $body->trimmed('file') =~ s{\A[/\\]+}{}r;
    return _error('Valid project .lynp or .lpl file is required', 400) if !length($file) || $file =~ /\.\./ || $file =~ /\0/;
    my %meta = map { my $v = $body->trimmed($_); length($v) ? ($_ => $v) : () } qw(name version author description);
    utf8::encode(my $bytes = $file);
    my $abs   = Cwd::realpath(File::Spec->catfile($self->{project}->config->root, $bytes)) // '';
    my %known = map { (Cwd::realpath($_) // $_) => 1 } keys %{ $self->{project}->files };
    return _error('Only .lynp and .lpl files of this project can be exported', 404) unless $known{$abs};
    return _json({ ok => JSON::PP::true, bundle => _attempt(sub { Lyn::Ui::UiKit->export($abs, %meta, components => $self->{project}->components) }) });
}

sub _ui_crud ($self, $req) {
    require Lyn::Ui::Scaffold;
    my $body   = Lyn::Dev::Body->of($req);
    my $model  = $body->trimmed('model');
    my $fields = $body->trimmed('fields');
    my %flag   = map { $_ => $body->flag($_) } qw(virtual auth force);
    return _error('Model or table name is required', 400) unless length $model;
    my $config = $self->{project}->config;
    my $made = _attempt(sub {
        my $pages = $config->pages_dir // die "This project has no pages folder (\"pages\": false in lyn.json)\n";
        Lyn::Ui::Scaffold->generate_crud($model,
            pages_dir => $pages,
            fields    => length($fields) ? Lyn::Ui::Scaffold->parse_fields($fields) : undef,
            virtual   => $flag{virtual},
            auth      => $flag{auth},
            overwrite => $flag{force},
            project   => $self->{project},
            migrations_dir => $config->migrations_dir,
        );
    });
    $self->_refresh;
    my $route = $self->{project}->page_route($made->{component});
    return _json({
        ok        => JSON::PP::true,
        path      => $self->_rel_path($made->{path}),
        component => $made->{component},
        table     => $made->{table},
        route     => $route ? $route->{pattern} : $made->{route},
        mode      => ($flag{virtual} ? 'VirtualList' : 'Paginated DataTable')
            . ($made->{auth} ? $made->{auth} eq 'admin' ? ', for admins' : ', for signed-in people' : ', open to everybody')
            . (defined $made->{migration} ? '; ' . $self->_rel_path($made->{migration}) . ' makes its table' : ''),
    });
}

# ------------------------------------------------------------------------------------------------
# Activity: live events, scheduled tasks, sent mail

# (`*` stands for the rest of a name in allow() and authorize())
sub _is_pattern ($channel) { return index($channel, '*') >= 0 }

sub _live ($self, $req) {
    my $hub    = $self->{project}->live_hub;
    my @kept   = @{ $hub->kept };
    my @names  = map { _chars($_) } @{ $hub->channel_names };
    my %listed = map { $_ => 1 } @names;
    push @names, grep { !$listed{$_}++ } map { _chars($_->{channel}) } @kept[ 0 .. ($#kept < LIVE_SCANNED ? $#kept : LIVE_SCANNED - 1) ];
    splice @names, LIVE_CHANNELS if @names > LIVE_CHANNELS;
    splice @kept, LIVE_EVENTS    if @kept > LIVE_EVENTS;
    my $json = Lyn::Json->encoder->canonical(1)->allow_blessed(1);
    return _json({
        transport => defined($hub->directory) ? 'file'   : 'memory',
        scope     => defined($hub->directory) ? 'shared' : 'process',
        history   => 'all',
        payloads  => JSON::PP::true,
        error     => undef,
        # (pages ask for new events again and again, no connection stays open: nobody to count)
        channels  => [ map { { name => $_, pattern => _bool(_is_pattern($_)), subscribers => undef } } @names ],
        events    => [ map { {
            id        => 0 + $_->{id},
            channel   => _chars($_->{channel}),
            event     => undef,    # (events have no names here)
            payload   => Lyn::Text->cut_bytes($json->encode($_->{payload}), LIVE_SHOWN),
            createdAt => defined($_->{ts}) ? int($_->{ts} / 1000) : undef,
        } } @kept ],
    });
}

sub _live_send ($self, $req) {
    my $body    = Lyn::Dev::Body->of($req);
    my $channel = $body->trimmed('channel');
    my $text    = Lyn::Text->bytes($body->text('payload'));
    return _error('A channel is required', 400) unless length $channel;
    return _error('"' . Lyn::Text->cut($channel, 100) . '" stands for many channels: write the name of one', 422) if _is_pattern($channel);
    return _error('"payload" is longer than 64 KiB', 422) if length($text) > LIVE_SENT;
    my $payload;
    if ($text =~ /[^ \t\r\n]/) {
        # (what can be read but not sent on isn't valid either: 1e400 is no number that JSON has)
        eval { $payload = Lyn::Json->decode_request($text, 64); _is_finite($payload) or die; 1 } or return _error(q{"payload" isn't valid JSON}, 422);
    }
    $self->{project}->live_hub->notify($channel, $payload);
    return _json({ ok => JSON::PP::true, registered => JSON::PP::true });    # (any channel can be followed: a page gets a grant)
}

sub _is_finite ($value) {
    my @todo = ($value);
    while (@todo) {
        my $v = shift @todo;
        push @todo, ref($v) eq 'HASH' ? values %$v : ref($v) eq 'ARRAY' ? @$v : ();
        return 0 if (Lyn::Json::number_text($v) // '') eq 'null';
    }
    return 1;
}

sub _schedules ($self, $req) {
    return _json({ scope => 'shared', tasks => Lyn::Dev::TaskRuns->list($self->_activity) });
}

sub _schedules_run ($self, $req) {
    my $id = Lyn::Dev::Body->of($req)->id;
    return _error('An id is required', 400) unless defined $id;
    return _error('No task has this id', 404) unless Lyn::Dev::TaskRuns->find("$id");
    return _json(Lyn::Dev::TaskRuns->run($self->{project}->config->root, "$id", !$req->is_concurrent));
}

sub _mail ($self, $req) {
    return _json({ scope => 'shared', messages => [ map {
        my $mail = $_;
        +{ map { $_ => $mail->{$_} } qw(id sentAt to recipients subject transport status error) };
    } @{ $self->_activity->mails } ] });
}

sub _mail_message ($self, $req) {
    my $id = $req->query('id') // '';
    return _error('An id is required', 400) unless length $id;
    # Looked up among the kept ones: what a request sends is never part of a path
    my ($mail) = grep { $_->{id} eq $id } @{ $self->_activity->mails };
    return $mail ? _json($mail) : _error('This mail is no longer kept', 404);
}

sub _mail_clear ($self, $req) {
    $self->_activity->clear_mails;
    return _json({ ok => JSON::PP::true });
}

1;
