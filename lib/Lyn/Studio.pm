package Lyn::Studio;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use POSIX qw(strftime);
use JSON::PP qw(encode_json);
use Cwd qw(realpath);
use File::Spec;
use File::Basename ();
use Scalar::Util ();
use Lyn;
use Lyn::Http::Response;
use Lyn::Ui::UiKit;
use Lyn::Auth;

my $SECRET_ENV_RE = qr/(?:SECRET|TOKEN|PASSWORD|PASSWD|KEY|CREDENTIAL|AUTH|PRIVATE|DSN|DATABASE_URL)/i;

sub new ($class, $project, $profiler) {
    return bless {
        project  => $project,
        profiler => $profiler,
    }, $class;
}

sub handle ($self, $req) {
    my $base = '/_lyn/studio';
    my $sub  = $req->path;
    $sub =~ s/\A\Q$base\E//;
    $sub = '/' unless length($sub);
    my $m = $req->method;

    # Mutating Studio calls must carry X-Lyn-Studio (sent by the Studio UI): a custom header cannot be set by
    # cross-site forms or no-cors fetches, so a page on another origin can't drive Studio.
    if ($m ne 'GET' && $m ne 'HEAD' && ($req->header('x-lyn-studio') // '') ne '1') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Missing X-Lyn-Studio header' }, status => 403);
    }

    if ($m eq 'GET' && $sub eq '/') {
        return Lyn::Http::Response->html($self->_render_html($base), headers => {
            'Cache-Control'   => 'no-store',
            'X-Frame-Options' => 'DENY',
        });
    }
    if ($m eq 'GET' && $sub eq '/api/overview') {
        return Lyn::Http::Response->json($self->_overview_payload);
    }
    if ($sub eq '/api/env/reveal') {
        # A secret's full value: a POST from Studio's own page only (the header check above, the same-site
        # check in Lyn::Http::App), so no other site can read it
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Use POST' }, status => 405,
            headers => { Allow => 'POST' }) unless $m eq 'POST';
        return $self->_env_reveal($req);
    }
    if ($m eq 'GET' && $sub eq '/api/routes') {
        return Lyn::Http::Response->json($self->_routes_payload);
    }
    if ($m eq 'GET' && $sub eq '/api/graph') {
        # Components, props, what renders what, and the contexts each component reads or writes
        return Lyn::Http::Response->json($self->{project}->graph);
    }
    if ($m eq 'GET' && $sub eq '/api/live') {
        return Lyn::Http::Response->json($self->_live_payload);
    }
    if ($m eq 'POST' && $sub eq '/api/live/notify') {
        my $data = $req->json // {};
        my $ch = $data->{channel} // '';
        $ch =~ s/^\s+|\s+$//g;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Channel required' }, status => 400)
            unless length($ch);
        my $ev = $self->{project}->live_hub->notify($ch, $data->{payload});
        return Lyn::Http::Response->json({ ok => JSON::PP::true, event => $ev });
    }
    if ($m eq 'GET' && $sub eq '/api/diagnostics') {
        return Lyn::Http::Response->json($self->_diagnostics_payload);
    }
    if ($m eq 'GET' && $sub eq '/api/profiler') {
        return Lyn::Http::Response->json({ entries => $self->{profiler}->entries });
    }
    if ($m eq 'POST' && $sub eq '/api/profiler/clear') {
        $self->{profiler}->clear;
        return Lyn::Http::Response->json({ ok => JSON::PP::true });
    }
    if ($m eq 'GET' && $sub eq '/api/queue') {
        return Lyn::Http::Response->json(Lyn::Queue->stats);
    }
    if ($m eq 'GET' && $sub eq '/api/impersonation') {
        return Lyn::Http::Response->json(
            { $self->_identity_payload($req), accounts => [ map { _account_summary($_) } @{ Lyn::Auth->impersonatable_accounts(50) } ] },
            headers => { 'Cache-Control' => 'no-store' },
        );
    }
    if ($m eq 'POST' && $sub eq '/api/impersonation/start') {
        return $self->_impersonate_start($req);
    }
    if ($m eq 'POST' && $sub eq '/api/impersonation/stop') {
        $req->impersonate(undef);
        Lyn::Auth->clear_cache;
        return Lyn::Http::Response->json(
            { ok => JSON::PP::true, $self->_identity_payload($req) },
            headers => { 'Set-Cookie' => Lyn::Auth->clear_impersonation_cookie },
        );
    }
    if ($m eq 'GET' && $sub eq '/api/ui') {
        return Lyn::Http::Response->json($self->_ui_payload);
    }
    if ($m eq 'POST' && $sub =~ m{\A/api/ui/(add|export|install)\z}) {
        my $action = $1;
        my $data   = $req->json;
        $data = {} unless ref($data) eq 'HASH';
        my $res = eval { $self->${\"_ui_$action"}($data) };
        if (my $err = $@) {
            $err = "$err";
            $err =~ s/\s+\z//;
            return Lyn::Http::Response->json({ ok => JSON::PP::false, error => $err }, status => 400);
        }
        return Lyn::Http::Response->json({ ok => JSON::PP::true, %$res });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Studio endpoint not found' }, status => 404);
}

# Who this browser is: the user the app sees, and who is signed in underneath while impersonating
sub _identity_payload ($self, $req) {
    my $real = $req->real_user // Lyn::Auth->user;
    my $on   = $req->is_impersonating;
    return (
        currentUser     => _account_summary($on ? $req->user : $real),
        isImpersonating => $on ? JSON::PP::true : JSON::PP::false,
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
        id    => $get->(Lyn::Auth->id_column, 'id'),
        name  => $get->(qw(name full_name fullName display_name username)),
        email => $get->('email'),
        role  => $get->('role'),
    };
}

sub _impersonate_start ($self, $req) {
    my $data = $req->json;
    $data = {} unless ref($data) eq 'HASH';
    my ($id, $email) = map { defined($_) && !ref($_) && length($_) ? "$_" : undef } @{$data}{qw(id email)};
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Give the id or email of the account to impersonate' }, status => 400)
        unless defined($id) || defined($email);
    my $account = Lyn::Auth->find_account(defined($id) ? (id => $id) : (email => $email));
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'No account with ' . (defined($id) ? "id $id" : "email $email") }, status => 404)
        unless defined $account;
    my $cookie = Lyn::Auth->impersonation_cookie($account->{ Lyn::Auth->id_column });
    $req->impersonate($account);
    Lyn::Auth->clear_cache;
    return Lyn::Http::Response->json({ ok => JSON::PP::true, $self->_identity_payload($req) }, headers => { 'Set-Cookie' => $cookie });
}

sub _redacted_env ($self) {
    my %out;
    for my $k (sort keys %ENV) {
        next unless $k =~ /\A(?:LYN_|PLACK_|MOJO_|DANCER_|PERL|PORT|HOST|APP_ENV)/;
        $out{$k} = ($k =~ $SECRET_ENV_RE) ? '•••••••• (redacted)' : ($ENV{$k} // '');
    }
    return \%out;
}

# Studio's Environment view: the LYN_ / PLACK_ / ... process variables plus every value loaded from a .env
# file by Lyn::Env->load. A secret arrives with its middle hidden (`sk_l••••••••3f9a`) and `masked` set; its
# full value is only sent when asked for, through env/reveal, and only for a value from a .env file.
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
        my $secret = $k =~ $SECRET_ENV_RE;
        my $shown  = !$secret ? $v
                   : length($v) ? Lyn::Env->mask_middle($v)
                   : ("\x{2022}" x 8) . ' (redacted)';
        push @out, {
            key      => $k,
            value    => $shown,
            masked   => $secret ? JSON::PP::true : JSON::PP::false,
            fromFile => defined(Lyn::Env->loaded($k)) ? JSON::PP::true : JSON::PP::false,
        };
    }
    return \@out;
}

sub _env_reveal ($self, $req) {
    my $data = $req->json;
    $data = {} unless ref($data) eq 'HASH';
    my $key   = (defined($data->{key}) && !ref($data->{key})) ? "$data->{key}" : '';
    my $value = length($key) ? Lyn::Env->loaded($key) : undef;
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Unknown .env variable' }, status => 404,
        headers => { 'Cache-Control' => 'no-store' }) unless defined $value;
    return Lyn::Http::Response->json({ key => $key, value => $value }, headers => { 'Cache-Control' => 'no-store' });
}

sub _rel_path ($self, $file) {
    my $root = $self->{project}->config->root;
    $root =~ s{/*\z}{/};
    return (index($file, $root) == 0) ? substr($file, length($root)) : $file;
}

sub _overview_payload ($self) {
    my $proj  = $self->{project};
    my @comps = values %{ $proj->components };
    my $int   = scalar grep { $_->{meta}{interactive} } @comps;
    my $hub   = $proj->live_hub->stats;
    return {
        framework                  => 'lyn-perl',
        version                    => Lyn->version,
        perlVersion                => "$^V",
        root                       => $proj->config->root,
        navigation                 => $proj->config->navigation,
        hotReload                  => $proj->config->dev ? JSON::PP::true : JSON::PP::false,
        rpcPath                    => $proj->config->rpc_path,
        livePath                   => $proj->config->live_path,
        filesCount                 => scalar(keys %{ $proj->files }),
        componentsCount            => scalar(@comps),
        interactiveComponentsCount => $int,
        staticComponentsCount      => scalar(@comps) - $int,
        pagesCount                 => scalar(@{ $proj->page_routes }),
        endpointsCount             => scalar(@{ $proj->endpoints }),
        serverFunctionsCount       => scalar(@{ $proj->server_registry->callable }),
        liveChannelsCount          => scalar(@{ $hub->{channels} }),
        liveCursor                 => $hub->{cursor},
        env                        => $self->_env_rows,
    };
}

sub _routes_payload ($self) {
    my $proj = $self->{project};
    my @pages = map {
        my $c = $proj->components->{ $_->{comp} } // {};
        {
            pattern     => $_->{pattern},
            component   => $_->{comp},
            interactive => $c->{meta}{interactive} ? JSON::PP::true : JSON::PP::false,
            file        => $self->_rel_path($_->{file}),
            line        => $c->{line} // 1,
        }
    } @{ $proj->page_routes };

    my @endpoints = map {
        {
            methods => $_->{methods},
            pattern => $_->{pattern},
            fn      => $_->{name},
            auth    => $_->{auth} ? ($_->{auth}{ability} // 'authenticated') : undef,
            file    => $self->_rel_path($_->{file}),
            line    => $_->{line} // 1,
        }
    } @{ $proj->endpoints };

    my @rpcs = map {
        {
            name      => $_->{name},
            file      => $self->_rel_path($_->{file}),
            line      => $_->{line} // 1,
            params    => [ map { { name => $_->{name}, default => $_->{default} } } @{ $_->{params} // [] } ],
            auth      => $_->{auth} ? ($_->{auth}{ability} // 'authenticated') : undef,
            rateLimit => $_->{rate_limit} ? "$_->{rate_limit}{max}/$_->{rate_limit}{per}s" : undef,
        }
    } @{ $proj->server_registry->callable };

    return { pages => \@pages, endpoints => \@endpoints, rpcs => \@rpcs };
}

sub _live_payload ($self) {
    my $stats = $self->{project}->live_hub->stats;
    return {
        cursor   => $stats->{cursor},
        channels => $stats->{channels},
        events   => $stats->{recent},
    };
}

sub _components_dir ($self) {
    return Lyn::Ui::UiKit->components_dir($self->{project}->config);
}

sub _ui_payload ($self) {
    my $dir = $self->_components_dir;
    return {
        componentsDir => $self->_rel_path($dir),
        catalog       => [
            map {
                my $i = $_;
                +{
                    name        => $i->{name},
                    version     => $i->{version},
                    category    => $i->{category},
                    description => $i->{description},
                    tags        => $i->{tags},
                    installed   => (-f File::Spec->catfile($dir, "$i->{name}.lynp")) ? JSON::PP::true : JSON::PP::false,
                }
            } @{ Lyn::Ui::UiKit->catalog }
        ],
        files => [ sort map { $self->_rel_path($_) } keys %{ $self->{project}->files } ],
    };
}

sub _ui_add ($self, $data) {
    my $name = $data->{name} // '';
    die "Component name is required\n" unless !ref($name) && length($name);
    my $path = Lyn::Ui::UiKit->add($name, $self->_components_dir, overwrite => $data->{force} ? 1 : 0);
    $self->{project}->reload_if_changed;
    return { path => $self->_rel_path($path) };
}

# Exports only a .lynp file the project has loaded (no arbitrary paths); the bundle is returned, not written
sub _ui_export ($self, $data) {
    my $rel = $data->{file} // '';
    die "A project .lynp file is required\n" unless !ref($rel) && length($rel);
    my $abs  = realpath(File::Spec->rel2abs($rel, $self->{project}->config->root)) // '';
    my %known = map { (realpath($_) // $_) => 1 } keys %{ $self->{project}->files };
    die "Only .lynp files of this project can be exported\n" unless length($abs) && $known{$abs} && $abs =~ /\.lynp\z/;
    my %meta;
    for my $k (qw(name version author description)) {
        my $v = $data->{$k};
        next unless defined($v) && !ref($v);
        $v =~ s/^\s+|\s+$//g;
        $meta{$k} = $v if length $v;
    }
    return { bundle => Lyn::Ui::UiKit->export($abs, %meta) };
}

sub _ui_install ($self, $data) {
    my $json = $data->{bundle} // '';
    die "Paste a .lyn-ui.json bundle to install\n" unless !ref($json) && $json =~ /\S/;
    die "Paste the bundle's JSON text\n" unless $json =~ /\A\s*\{/;
    my $path = Lyn::Ui::UiKit->install($json, $self->_components_dir, overwrite => $data->{force} ? 1 : 0);
    $self->{project}->reload_if_changed;
    return { path => $self->_rel_path($path) };
}

sub _diagnostics_payload ($self) {
    my $proj  = $self->{project};
    my $check = $proj->check_all;
    my @files;
    for my $path (sort keys %{ $proj->files }) {
        my $cf = $proj->files->{$path}{compiled};
        my $js_bytes = 0;
        my (%mods, %pls);
        for my $cname (keys %{ $cf->{js_components} }) {
            $js_bytes += length($cf->{js_components}{$cname} // '');
            my $m = $cf->{meta}{$cname} // {};
            $mods{$_} = 1 for @{ $m->{modules} // [] };
            $pls{$_}  = 1 for @{ $m->{pl}      // [] };
        }
        push @files, {
            file       => $self->_rel_path($path),
            jsBytes    => $js_bytes,
            modules    => [ sort keys %mods ],
            plHelpers  => [ sort keys %pls ],
            components => [
                map {
                    {
                        name        => $_->{name},
                        interactive => $_->{is_interactive} ? JSON::PP::true : JSON::PP::false,
                        stateVars   => [ map { $_->{name} } @{ $_->{state_vars} } ],
                        liveVars    => [ map { $_->{name} } @{ $_->{live_vars} } ],
                        callCount   => scalar(@{ $_->{call_specs} }),
                        line        => $_->{line},
                    }
                } @{ $cf->{components} }
            ],
        };
    }

    return {
        ok     => $check->{ok} ? JSON::PP::true : JSON::PP::false,
        errors => [ map { { file => $self->_rel_path($_->{file}), line => $_->{line}, col => $_->{col}, message => $_->{message} } } @{ $check->{diagnostics} } ],
        files  => \@files,
    };
}

my $GRAPH_JS;
sub _graph_js () {
    return $GRAPH_JS //= do {
        my $path = File::Spec->catfile(File::Basename::dirname(__FILE__), 'studio-graph.js');
        open my $fh, '<:raw', $path or die "Cannot read $path: $!";
        local $/;
        my $js = <$fh>;
        close $fh;
        $js;
    };
}

sub _render_html ($self, $base) {
    my $rpc_json  = encode_json($self->{project}->config->rpc_path);
    my $base_json = encode_json($base);
    my $perl_ver  = "$^V";

    my $html = <<'STUDIO_HTML';
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Lyn Studio — Developer Management UI</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--panel2:#3a3a3a;--code-bg:#1c1c1c;--border:#444444;--border-hover:#5c6385;--th-bg:rgba(255,255,255,.04);--text:#e6e6e6;--muted:#a6a6a6;--group:#8c8c8c;--accent:#8892bf;--accent2:#4f5b93;--accent-text:#c8cff0;--accent-soft:rgba(136,146,191,.2);--accent-border:rgba(136,146,191,.45);--btn-text:#ffffff;--link:#99a7e0;--ok:#34d399;--ok-text:#6ee7b7;--warn:#f59e0b;--warn-text:#fcd34d;--err:#f43f5e;--err-text:#fda4af;--info-text:#93c5fd;--teal-text:#c8cff0;--h1-border:#4f5b93;--tb-bg:#4f5b93;--tb-border:#353d66;--tb-active:#353d66;--tb-text:#eef0fa;--tb-pill-bg:rgba(0,0,0,.22);--tb-pill-border:rgba(255,255,255,.22);--side-bg:#222222;--side-border:#383838;--side-text:#cccccc;--side-muted:#8f8f8f;--side-hover:#2e2e2e;--side-active:#3d4775;--side-active-text:#ffffff;--topbar-h:52px;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--panel2:#e6e8f2;--code-bg:#f7f7f7;--border:#cccccc;--border-hover:#8892bf;--th-bg:#eceef6;--text:#333333;--muted:#666666;--group:#999999;--accent:#4f5b93;--accent2:#8892bf;--accent-text:#364070;--accent-soft:rgba(79,91,147,.12);--accent-border:rgba(79,91,147,.35);--btn-text:#ffffff;--link:#336699;--ok:#059669;--ok-text:#047857;--warn:#d97706;--warn-text:#b45309;--err:#cc2244;--err-text:#b91c1c;--info-text:#336699;--teal-text:#4f5b93;--h1-border:#c4c9df;--tb-bg:#8892bf;--tb-border:#4f5b93;--tb-active:#4f5b93;--tb-text:#ffffff;--tb-pill-bg:rgba(53,61,102,.32);--tb-pill-border:rgba(255,255,255,.28);--side-bg:#333333;--side-border:#444444;--side-text:#d4d4d4;--side-muted:#999999;--side-hover:#404040;--side-active:#4f5b93;--side-active-text:#ffffff;color-scheme:light}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column;overflow-x:hidden}
  .topbar{position:sticky;top:0;z-index:30;height:var(--topbar-h);background:var(--tb-bg);border-bottom:4px solid var(--tb-border);display:flex;align-items:stretch;justify-content:space-between;gap:8px;padding:0 14px;color:var(--tb-text);box-shadow:0 2px 6px rgba(0,0,0,.18)}
  .tb-left,.tb-center,.tb-right{display:flex;align-items:center;gap:6px;min-width:0}
  .tb-center{align-items:stretch;gap:0;overflow-x:auto;scrollbar-width:none}
  .tb-center::-webkit-scrollbar{display:none}
  .tb-left,.tb-right{flex-shrink:0}
  #tb-user{display:block;max-width:190px;overflow:hidden;text-overflow:ellipsis;line-height:26px}
  .tb-brand{display:flex;align-items:center;gap:7px;font-weight:700;font-size:15px;white-space:nowrap;padding-right:6px;color:#ffffff;letter-spacing:-.01em}
  .php-mark{display:inline-flex;align-items:center;justify-content:center;padding:2px 12px 4px;border-radius:999px;background:#4f5b93;border:2px solid rgba(255,255,255,.8);color:#ffffff;font:italic 800 20px/1.05 ui-sans-serif,system-ui,sans-serif;letter-spacing:-.02em;text-shadow:0 1px 2px rgba(0,0,0,.35)}
  .icon-btn{background:var(--tb-pill-bg);border:1px solid var(--tb-pill-border);color:#ffffff;width:28px;height:28px;padding:0;line-height:1;border-radius:3px;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;font-size:13px;flex-shrink:0}
  .icon-btn:hover{background:rgba(0,0,0,.34)}
  .top-nav{background:none;border:none;color:var(--tb-text);padding:0 11px;border-radius:0;cursor:pointer;font:500 13px/1 "Fira Sans",ui-sans-serif,system-ui;white-space:nowrap;display:inline-flex;align-items:center;opacity:.92;transition:background .12s,opacity .12s}
  .top-nav:hover{background:rgba(0,0,0,.14);opacity:1;color:#ffffff}
  .top-nav.active{background:var(--tb-active);color:#ffffff;opacity:1;box-shadow:inset 0 3px 5px rgba(0,0,0,.22)}
  .pill{display:inline-flex;align-items:center;gap:5px;padding:4px 9px;border-radius:3px;font-size:12px;line-height:1;background:var(--panel2);border:1px solid var(--border);color:var(--text);white-space:nowrap;cursor:pointer;text-decoration:none}
  .pill:hover{border-color:var(--border-hover)}
  .topbar .pill{height:28px;padding:0 9px;line-height:1;background:var(--tb-pill-bg);border-color:var(--tb-pill-border);color:#ffffff;font-family:inherit}
  .topbar .pill:hover{background:rgba(0,0,0,.34);border-color:rgba(255,255,255,.45)}
  .shell{display:flex;flex:1;min-height:calc(100vh - var(--topbar-h));min-width:0}
  aside.sidebar{width:228px;background:var(--side-bg);color:var(--side-text);border-right:1px solid var(--side-border);padding:14px 10px;display:flex;flex-direction:column;gap:3px;flex-shrink:0;position:sticky;top:var(--topbar-h);height:calc(100vh - var(--topbar-h));overflow-y:auto;transition:width .15s ease,padding .15s ease}
  body.sidebar-collapsed aside.sidebar{width:0;padding:0;border-right:none;overflow:hidden}
  .side-group{font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--side-muted);padding:12px 10px 4px;border-bottom:1px dotted rgba(255,255,255,.12);margin-bottom:4px}
  .side-group:first-child{padding-top:2px}
  .nav{background:none;border:none;color:var(--side-text);text-align:left;padding:7px 10px;border-radius:3px;cursor:pointer;font:500 13px/1.3 "Fira Sans",ui-sans-serif,system-ui;display:flex;justify-content:space-between;align-items:center;gap:8px;width:100%}
  .nav:hover{background:var(--side-hover);color:#ffffff}
  .nav.active{background:var(--side-active);color:var(--side-active-text)}
  .nav-count{font:600 11px/1 ui-monospace,monospace;padding:2px 6px;border-radius:3px;background:rgba(255,255,255,.1);color:var(--side-text)}
  .nav.active .nav-count{background:rgba(255,255,255,.22);color:#ffffff}
  main{flex:1;padding:20px 24px;overflow-x:hidden;min-width:0;max-width:100%}
  h1{margin:0 0 18px;padding-bottom:8px;border-bottom:1px solid var(--h1-border);font-size:20px;font-weight:600;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:14px;margin-bottom:20px}
  .stat{background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--accent);border-radius:3px;padding:14px 16px}
  .stat .label{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
  .stat .val{font-size:24px;font-weight:700;margin-top:4px}
  .card{background:var(--panel);border:1px solid var(--border);border-radius:3px;margin-bottom:18px;overflow-x:auto}
  .card-head{display:flex;justify-content:space-between;align-items:center;padding:10px 16px;border-bottom:1px solid var(--border);background:var(--th-bg);font-weight:600;font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em;gap:10px;flex-wrap:wrap}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{padding:9px 14px;border-bottom:1px solid var(--border);text-align:left;vertical-align:top}
  th{color:var(--muted);font-weight:600;font-size:12px;background:var(--th-bg)}
  tr:last-child td{border-bottom:none}
  code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
  pre{margin:0;padding:14px;background:var(--code-bg);overflow:auto;max-height:340px;border-radius:3px;border:1px solid var(--border)}
  .badge{display:inline-block;padding:2px 7px;border-radius:3px;font-size:11px;font-weight:600;font-family:ui-monospace,monospace}
  .b-get{background:rgba(16,185,129,.15);color:var(--ok-text)}
  .b-post{background:rgba(59,130,246,.16);color:var(--info-text)}
  .b-err{background:rgba(244,63,94,.18);color:var(--err-text)}
  .b-warn{background:rgba(245,158,11,.18);color:var(--warn-text)}
  .b-attr{background:var(--accent-soft);color:var(--teal-text);margin-right:4px}
  .btn{background:var(--accent);color:var(--btn-text);border:none;padding:7px 13px;border-radius:3px;font:600 12px/1 "Fira Sans",ui-sans-serif,system-ui;cursor:pointer}
  .btn:hover{filter:brightness(1.08)}
  .btn.sec{background:var(--panel2);border:1px solid var(--border);color:var(--text)}
  .btn.sm{padding:4px 9px;font-size:11px}
  .env-val{word-break:break-all} .env-actions{white-space:nowrap;text-align:right;width:1%}
  .row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
  input,textarea,select{background:var(--code-bg);border:1px solid var(--border);color:var(--text);border-radius:3px;padding:7px 10px;font:13px ui-monospace,monospace}
  textarea{width:100%;min-height:84px;resize:vertical}
  .pad{padding:16px}
  .muted{color:var(--muted)}
  a{color:var(--link);text-decoration:none}
  a:hover{text-decoration:underline}
  @media (max-width: 960px){.tb-center{display:none}}
</style>
</head>
<body>
<header class="topbar">
  <div class="tb-left">
    <button class="icon-btn" id="toggle-sidebar" title="Toggle sidebar" aria-label="Toggle sidebar">☰</button>
    <div class="tb-brand"><span class="php-mark">lyn</span> Studio</div>
  </div>
  <nav class="tb-center" aria-label="Primary sections">
    <button class="top-nav active" data-tab="overview">Overview</button>
    <button class="top-nav" data-tab="routes">Routes &amp; RPC</button>
    <button class="top-nav" data-tab="graph">Components</button>
    <button class="top-nav" data-tab="auth">Auth</button>
    <button class="top-nav" data-tab="live">Live Hub</button>
    <button class="top-nav" data-tab="queue">Jobs &amp; Queue</button>
    <button class="top-nav" data-tab="profiler">Profiler</button>
    <button class="top-nav" data-tab="diagnostics">Diagnostics</button>
    <button class="top-nav" data-tab="ui">UI Kit</button>
  </nav>
  <div class="tb-right">
    <button class="pill" id="tb-perl" onclick="switchTab('overview','summary')" title="Perl runtime">Perl __PERL_VER__</button>
    <button class="pill" id="tb-user" onclick="switchTab('auth','impersonation')" title="Account impersonation">Guest</button>
    <button class="pill" id="tb-live" onclick="switchTab('live','channels')" title="Live Hub cursor">Live: —</button>
    <button class="icon-btn" id="toggle-theme" title="Switch theme" aria-label="Switch theme">☀</button>
    <button class="icon-btn" onclick="loadTab(activeTab, activeSub)" title="Refresh active view" aria-label="Refresh">↻</button>
    <a class="pill" href="/_lyn/admin">Admin &#8599;</a>
    <a class="pill" href="/">App ↗</a>
  </div>
</header>
<div class="shell">
  <aside class="sidebar" id="sidebar" aria-label="Section menu"></aside>
  <main id="studio-main"></main>
</div>
<script>
const API = __BASE_JSON__ + '/api/';
const RPC_URL = __RPC_JSON__;
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
async function api(path, opts = {}) {
  const res = await fetch(API + path, {
    ...opts,
    headers: { 'X-Lyn-Studio': '1', ...(opts.body ? {'Content-Type':'application/json'} : {}), ...(opts.headers || {}) }
  });
  return res.json();
}

let activeTab = 'overview';
let activeSub = null;

function switchTab(tab, sub = null) {
  activeTab = tab;
  activeSub = sub;
  document.querySelectorAll('.top-nav').forEach(b => b.classList.toggle('active', b.dataset.tab === tab));
  loadTab(tab, sub);
}
window.switchTab = switchTab;

document.querySelectorAll('.top-nav').forEach(btn => {
  btn.onclick = () => switchTab(btn.dataset.tab, null);
});
document.getElementById('toggle-sidebar').onclick = () => {
  document.body.classList.toggle('sidebar-collapsed');
};

function syncThemeBtn() {
  const isLight = document.documentElement.dataset.theme === 'light';
  const btn = document.getElementById('toggle-theme');
  if (!btn) return;
  btn.textContent = isLight ? '☾' : '☀';
  btn.title = isLight ? 'Switch to dark theme' : 'Switch to light theme';
  btn.setAttribute('aria-label', btn.title);
}
document.getElementById('toggle-theme').onclick = () => {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  try { localStorage.setItem('lyn_studio_theme', next); } catch {}
  syncThemeBtn();
};
syncThemeBtn();

const setSidebar = html => { document.getElementById('sidebar').innerHTML = html; };
const setMain = html => { document.getElementById('studio-main').innerHTML = html; };

const userName = u => u.name || u.email || ('#' + (u.id ?? '?'));

async function refreshChrome() {
  try {
    const [ov, imp] = await Promise.all([api('overview'), api('impersonation')]);
    const u = imp.currentUser;
    document.getElementById('tb-user').textContent = u ? (imp.isImpersonating ? 'Impersonating: ' : '') + userName(u) : 'Guest';
    document.getElementById('tb-perl').textContent = `Perl ${ov.perlVersion} · lyn-perl`;
    document.getElementById('tb-live').textContent = `Live: ${ov.liveChannelsCount} ch · #${ov.liveCursor}`;
  } catch (_) {}
}

async function loadTab(tab, sub = null) {
  refreshChrome();
  if (tab === 'overview') return renderOverview(sub || 'summary');
  if (tab === 'routes') return renderRoutes(sub || 'pages');
  if (tab === 'graph') return renderGraph();
  if (tab === 'auth') return renderAuth();
  if (tab === 'live') return renderLive(sub || 'channels');
  if (tab === 'queue') return renderQueue(sub || 'all');
  if (tab === 'profiler') return renderProfiler(sub || 'all');
  if (tab === 'diagnostics') return renderDiagnostics(sub || 'check');
  if (tab === 'ui') return renderUi(sub || 'catalog');
}

// --- Environment: a secret arrives with its middle hidden; its full value is fetched only for Unmask or Copy ---
let envShown = [];
function envRowsFrom(env) {
  envShown = Array.isArray(env)
    ? env.map(e => ({ key: e.key, value: e.value, masked: !!e.masked, fromFile: !!e.fromFile, full: e.masked ? null : e.value, open: false }))
    : Object.entries(env || {}).map(([key, value]) => ({ key, value, masked: false, fromFile: false, full: value, open: false }));
  return envShown;
}
async function envFull(e) {
  if (e.full !== null) return e.full;
  const res = await api('env/reveal', { method: 'POST', body: JSON.stringify({ key: e.key }) });
  if (typeof res.value !== 'string') throw new Error(res.error || 'Could not read the value');
  e.full = res.value;
  return e.full;
}
window.toggleEnv = async (i) => {
  const e = envShown[i];
  const val = document.getElementById('env-val-' + i);
  const eye = document.getElementById('env-eye-' + i);
  if (!e || !val || !eye) return;
  try {
    e.open = !e.open;
    val.textContent = e.open ? await envFull(e) : e.value;
    eye.textContent = e.open ? 'Mask' : 'Unmask';
  } catch (err) {
    e.open = false;
    eye.textContent = 'Unmask';
    val.textContent = e.value + ' (' + err.message + ')';
  }
};
function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text);
  const area = document.createElement('textarea');
  area.value = text;
  area.setAttribute('readonly', '');
  area.style.position = 'fixed';
  area.style.opacity = '0';
  document.body.appendChild(area);
  area.select();
  const ok = document.execCommand('copy');
  area.remove();
  return ok ? Promise.resolve() : Promise.reject(new Error('Copy is blocked by the browser'));
}
window.copyEnv = async (i) => {
  const e = envShown[i];
  const btn = document.getElementById('env-copy-' + i);
  if (!e || !btn) return;
  try {
    await copyText(await envFull(e));
    btn.textContent = 'Copied';
  } catch (err) {
    btn.textContent = 'Copy failed';
    btn.title = err.message;
  }
  setTimeout(() => { btn.textContent = 'Copy'; }, 1500);
};
// A secret set only in the process environment is never sent to the page: it has no Unmask or Copy
function envActions(e, i) {
  if (e.masked && !e.fromFile) return '<span class="muted" title="Set in the process environment, not a .env file">process env</span>';
  return (e.masked ? `<button class="btn sec sm" id="env-eye-${i}" onclick="toggleEnv(${i})">Unmask</button> ` : '')
    + `<button class="btn sec sm" id="env-copy-${i}" onclick="copyEnv(${i})">Copy</button>`;
}

// --- COMPONENT GRAPH (the same view in every Lyn port: studio-graph.js) ---
async function renderGraph() {
  activeSub = null;
  setSidebar(`<div class="side-group">Components</div><div class="pad muted" style="padding:8px 10px;font-size:12px">Props, what renders what, and who reads or writes each context. Click a box to see its details; scroll to zoom, drag to move.</div>`);
  setMain('<h1>Component graph <button class="btn sec" onclick="renderGraph()">Refresh</button></h1><div id="lyn-graph"><p class="muted">Reading the project…</p></div>');
  let data;
  try { data = await api('graph'); } catch (e) { data = { error: String(e && e.message || e) }; }
  const box = document.getElementById('lyn-graph');
  if (!box) return;
  if (!data || data.error || !Array.isArray(data.components)) {
    box.innerHTML = `<div class="card pad"><span class="badge b-err">Error</span> ${esc((data && data.error) || 'The graph could not be read')}</div>`;
    return;
  }
  LynGraph.mount(box, data);
}

async function renderOverview(sub) {
  activeSub = sub;
  const d = await api('overview');
  const envEntries = envRowsFrom(d.env);
  setSidebar(`
    <div class="side-group">Overview</div>
    <button class="nav ${sub === 'summary' ? 'active' : ''}" onclick="renderOverview('summary')"><span>Health &amp; Summary</span></button>
    <button class="nav ${sub === 'env' ? 'active' : ''}" onclick="renderOverview('env')"><span>Environment</span><span class="nav-count">${envEntries.length}</span></button>
    <div class="side-group">Quick Jump</div>
    <button class="nav" onclick="switchTab('routes','pages')"><span>Pages</span><span class="nav-count">${d.pagesCount}</span></button>
    <button class="nav" onclick="switchTab('routes','endpoints')"><span>JSON Endpoints</span><span class="nav-count">${d.endpointsCount}</span></button>
    <button class="nav" onclick="switchTab('routes','rpc')"><span>RPC Playground</span><span class="nav-count">${d.serverFunctionsCount}</span></button>
    <button class="nav" onclick="switchTab('live','channels')"><span>Live Hub</span><span class="nav-count">${d.liveChannelsCount}</span></button>
  `);

  if (sub === 'env') {
    setMain(`
      <h1>Environment Variables (the middle of secrets is hidden) <button class="btn sec" onclick="renderOverview('env')">Refresh</button></h1>
      <div class="card">
        <div class="card-head"><span>.env files &amp; Runtime ENV</span><span>${envEntries.length} entries</span></div>
        <table>
          <thead><tr><th>Key</th><th>Value</th><th></th></tr></thead>
          <tbody>${envEntries.map((e, i) => `<tr>
            <td><code>${esc(e.key)}</code></td>
            <td><code id="env-val-${i}" class="env-val">${esc(e.value)}</code></td>
            <td class="env-actions">${envActions(e, i)}</td></tr>`).join('') || '<tr><td colspan="3" class="muted">No .env values loaded with Lyn::Env-&gt;load, and no LYN_ / PLACK_ / MOJO_ / DANCER_ environment variables set.</td></tr>'}</tbody>
        </table>
      </div>
    `);
    return;
  }

  setMain(`
    <h1>Project Overview <span class="badge b-attr">lyn-perl v${esc(d.version)}</span></h1>
    <div class="grid">
      <div class="stat"><div class="label">Perl Runtime</div><div class="val">${esc(d.perlVersion)}</div></div>
      <div class="stat"><div class="label">.lynp Files</div><div class="val">${d.filesCount}</div></div>
      <div class="stat"><div class="label">Components (Static / Int.)</div><div class="val">${d.staticComponentsCount} / ${d.interactiveComponentsCount}</div></div>
      <div class="stat"><div class="label">Pages / Endpoints</div><div class="val">${d.pagesCount} / ${d.endpointsCount}</div></div>
      <div class="stat"><div class="label">Server Functions (RPC)</div><div class="val">${d.serverFunctionsCount}</div></div>
      <div class="stat"><div class="label">Live Channels</div><div class="val">${d.liveChannelsCount}</div></div>
    </div>
    <div class="card">
      <div class="card-head"><span>Runtime Configuration</span><span class="badge ${d.hotReload ? 'b-get' : 'b-warn'}">Hot Reload: ${d.hotReload ? 'ON' : 'OFF'}</span></div>
      <table>
        <tr><th style="width:200px">Project Root</th><td><code>${esc(d.root)}</code></td></tr>
        <tr><th>Navigation Mode</th><td><span class="badge b-post">${esc(d.navigation)}</span></td></tr>
        <tr><th>Server RPC Endpoint</th><td><code>POST ${esc(d.rpcPath)}</code></td></tr>
        <tr><th>Realtime Live Endpoint</th><td><code>GET ${esc(d.livePath)}?stream=1</code></td></tr>
      </table>
    </div>
  `);
}

async function renderRoutes(sub) {
  activeSub = sub;
  const d = await api('routes');
  setSidebar(`
    <div class="side-group">Routes &amp; RPC</div>
    <button class="nav ${sub === 'pages' ? 'active' : ''}" onclick="renderRoutes('pages')"><span>Pages</span><span class="nav-count">${d.pages.length}</span></button>
    <button class="nav ${sub === 'endpoints' ? 'active' : ''}" onclick="renderRoutes('endpoints')"><span>JSON Endpoints</span><span class="nav-count">${d.endpoints.length}</span></button>
    <button class="nav ${sub === 'rpc' ? 'active' : ''}" onclick="renderRoutes('rpc')"><span>RPC Playground</span><span class="nav-count">${d.rpcs.length}</span></button>
  `);

  if (sub === 'rpc') {
    const opts = d.rpcs.map(r => `<option value="${esc(r.name)}">${esc(r.name)}(${esc(r.params.map(p => '$' + p.name).join(', '))})</option>`).join('');
    setMain(`
      <h1>RPC Playground</h1>
      <div class="card">
        <div class="card-head"><span>Invoke Perl Server Function</span><code>POST ${esc(RPC_URL)}</code></div>
        <div class="pad">
          <div class="row" style="margin-bottom:10px">
            <select id="rpc-fn" style="flex:1;min-width:240px">${opts || '<option value="">No RPCs registered</option>'}</select>
            <button class="btn" id="rpc-run">Run RPC</button>
          </div>
          <label class="muted" style="display:block;margin-bottom:4px;font-size:12px">Arguments (JSON array)</label>
          <textarea id="rpc-args">[]</textarea>
          <pre id="rpc-out" style="margin-top:12px">Select a server function and click Run RPC.</pre>
        </div>
      </div>
      <div class="card">
        <div class="card-head"><span>Registered Server Functions</span><span>${d.rpcs.length}</span></div>
        <table>
          <thead><tr><th>Function</th><th>Parameters</th><th>Guards</th><th>Source</th></tr></thead>
          <tbody>${d.rpcs.map(r => `<tr>
            <td><code>${esc(r.name)}()</code></td>
            <td><code>${esc(r.params.map(p => '$' + p.name).join(', ') || '—')}</code></td>
            <td>${r.auth ? `<span class="badge b-warn">auth: ${esc(r.auth)}</span> ` : ''}${r.rateLimit ? `<span class="badge b-attr">${esc(r.rateLimit)}</span>` : (!r.auth ? '<span class="muted">public</span>' : '')}</td>
            <td><code>${esc(r.file)}:${r.line}</code></td>
          </tr>`).join('') || '<tr><td colspan="4" class="muted">No server functions registered.</td></tr>'}</tbody>
        </table>
      </div>
    `);
    document.getElementById('rpc-run').onclick = async () => {
      const fn = document.getElementById('rpc-fn').value;
      const out = document.getElementById('rpc-out');
      if (!fn) return;
      let args;
      try { args = JSON.parse(document.getElementById('rpc-args').value || '[]'); }
      catch (err) { out.textContent = 'Invalid JSON args: ' + err.message; return; }
      const t0 = performance.now();
      const res = await fetch(RPC_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Lyn-Rpc': '1' },
        body: JSON.stringify({ fn, args })
      });
      const ms = (performance.now() - t0).toFixed(1);
      const text = await res.text();
      try { out.textContent = `HTTP ${res.status} (${ms} ms)\n` + JSON.stringify(JSON.parse(text), null, 2); }
      catch { out.textContent = `HTTP ${res.status} (${ms} ms)\n` + text; }
    };
    return;
  }

  if (sub === 'endpoints') {
    setMain(`
      <h1>JSON &amp; Multipart Endpoints</h1>
      <div class="card">
        <div class="card-head"><span>Registered Endpoints</span><span>${d.endpoints.length}</span></div>
        <table>
          <thead><tr><th>Methods</th><th>Path</th><th>Handler</th><th>Auth</th><th>Source</th></tr></thead>
          <tbody>${d.endpoints.map(e => `<tr>
            <td>${e.methods.map(m => `<span class="badge ${m === 'GET' ? 'b-get' : 'b-post'}">${esc(m)}</span>`).join(' ')}</td>
            <td><code>${esc(e.pattern)}</code></td>
            <td><code>${esc(e.fn)}()</code></td>
            <td>${e.auth ? `<span class="badge b-warn">${esc(e.auth)}</span>` : '<span class="badge b-get">public</span>'}</td>
            <td><code>${esc(e.file)}:${e.line}</code></td>
          </tr>`).join('') || '<tr><td colspan="5" class="muted">No endpoints defined.</td></tr>'}</tbody>
        </table>
      </div>
    `);
    return;
  }

  setMain(`
    <h1>.lynp Pages</h1>
    <div class="card">
      <div class="card-head"><span>File-Based &amp; Route Pages</span><span>${d.pages.length}</span></div>
      <table>
        <thead><tr><th>Path</th><th>Component</th><th>JS Footprint</th><th>Source</th></tr></thead>
        <tbody>${d.pages.map(p => `<tr>
          <td><a href="${esc(p.pattern)}"><code>GET ${esc(p.pattern)}</code></a></td>
          <td><code>&lt;${esc(p.component)} /&gt;</code></td>
          <td><span class="badge ${p.interactive ? 'b-post' : 'b-get'}">${p.interactive ? 'Interactive Island' : 'Static (0 B JS)'}</span></td>
          <td><code>${esc(p.file)}:${p.line}</code></td>
        </tr>`).join('') || '<tr><td colspan="4" class="muted">No pages discovered.</td></tr>'}</tbody>
      </table>
    </div>
  `);
}

async function renderAuth(error = '') {
  activeSub = 'impersonation';
  const imp = await api('impersonation');
  const user = imp.currentUser;
  const accounts = imp.accounts || [];
  setSidebar(`
    <div class="side-group">Auth &amp; Identity</div>
    <button class="nav active" onclick="renderAuth()"><span>Account Impersonation</span><span class="nav-count">${accounts.length}</span></button>
  `);
  const badge = imp.isImpersonating ? '<span class="badge b-warn">IMPERSONATING</span>'
    : user ? '<span class="badge b-get">SIGNED IN</span>' : '<span class="badge b-attr">GUEST</span>';
  const rows = accounts.map(a => {
    const current = user && a.id != null && String(user.id) === String(a.id);
    return `<tr>
      <td><code>${esc(a.id)}</code></td>
      <td><strong>${esc(userName(a))}</strong>${a.email ? `<div class="muted" style="font-size:12px">${esc(a.email)}</div>` : ''}</td>
      <td>${a.role ? `<span class="badge b-attr">${esc(a.role)}</span>` : '<span class="muted">—</span>'}</td>
      <td style="text-align:right">${current ? '<span class="badge b-get">Active</span>'
        : `<button class="btn sec" data-impersonate="${esc(a.id)}">Impersonate</button>`}</td>
    </tr>`;
  }).join('') || '<tr><td colspan="4" class="muted">No accounts found. Connect a database with a <code>users</code> table, or set <code>Lyn::Auth-&gt;configure(accounts_resolver =&gt; sub { ... })</code>.</td></tr>';
  setMain(`
    <h1>Account Impersonation (Dev Only) <div class="row">${badge}${imp.isImpersonating ? '<button class="btn" id="imp-stop">Stop Impersonating</button>' : ''}</div></h1>
    <div class="card">
      <div class="card-head"><span>The app sees you as: ${user ? esc(userName(user)) : 'Guest (not signed in)'}</span></div>
      <form class="pad row" id="imp-form">
        <input id="imp-id" placeholder="User ID or email" aria-label="User ID or email" style="width:220px">
        <button class="btn">Impersonate</button>
        <span id="imp-error" role="alert" style="color:var(--err-text)">${esc(error)}</span>
      </form>
      <table>
        <thead><tr><th>ID</th><th>Account</th><th>Role</th><th></th></tr></thead>
        <tbody>${rows}</tbody>
      </table>
    </div>
  `);
  const send = async (path, body) => {
    const res = await api('impersonation/' + path, { method: 'POST', body: JSON.stringify(body) });
    await renderAuth(res.ok ? '' : (res.error || 'Request failed'));
    refreshChrome();
  };
  document.querySelectorAll('[data-impersonate]').forEach(b => { b.onclick = () => send('start', { id: b.dataset.impersonate }); });
  document.getElementById('imp-form').onsubmit = e => {
    e.preventDefault();
    const v = document.getElementById('imp-id').value.trim();
    if (v) send('start', v.includes('@') ? { email: v } : { id: v });
  };
  const stop = document.getElementById('imp-stop');
  if (stop) stop.onclick = () => send('stop', {});
}

async function renderLive(sub) {
  activeSub = sub;
  const d = await api('live');
  setSidebar(`
    <div class="side-group">Realtime Live Hub</div>
    <button class="nav ${sub === 'channels' ? 'active' : ''}" onclick="renderLive('channels')"><span>Channels &amp; Broadcast</span><span class="nav-count">${d.channels.length}</span></button>
    <button class="nav ${sub === 'events' ? 'active' : ''}" onclick="renderLive('events')"><span>Recent Events</span><span class="nav-count">${d.events.length}</span></button>
  `);

  setMain(`
    <h1>Realtime Live Hub <span class="badge b-attr">Cursor #${d.cursor}</span></h1>
    <div class="card">
      <div class="card-head"><span>Broadcast Test Notification</span><span>SSE &amp; Poll</span></div>
      <div class="pad">
        <div class="row">
          <input id="live-ch" value="${esc(d.channels[0] || 'tasks')}" placeholder="channel" />
          <input id="live-pl" value='{"ping":true}' placeholder="JSON payload" style="flex:1;min-width:220px" />
          <button class="btn" id="live-send">Notify Channel</button>
        </div>
        <p class="muted" style="margin:10px 0 0">Active channels: ${d.channels.map(c => `<span class="badge b-attr">${esc(c)}</span>`).join(' ') || '<em>none published yet</em>'}</p>
      </div>
    </div>
    <div class="card">
      <div class="card-head"><span>Recent Events</span><span>${d.events.length}</span></div>
      <table>
        <thead><tr><th>ID</th><th>Channel</th><th>Payload</th></tr></thead>
        <tbody>${d.events.map(e => `<tr><td><code>#${e.id}</code></td><td><code>${esc(e.channel)}</code></td><td><code>${esc(JSON.stringify(e.payload))}</code></td></tr>`).join('') || '<tr><td colspan="3" class="muted">No live events published yet.</td></tr>'}</tbody>
      </table>
    </div>
  `);
  document.getElementById('live-send').onclick = async () => {
    const channel = document.getElementById('live-ch').value;
    let payload = null;
    try { payload = JSON.parse(document.getElementById('live-pl').value || 'null'); } catch {}
    await api('live/notify', { method: 'POST', body: JSON.stringify({ channel, payload }) });
    renderLive(sub);
  };
}

async function renderQueue(sub) {
  activeSub = sub;
  const d = await api('queue');
  const jobs = d.recent || [];
  const filtered = sub === 'failed' ? jobs.filter(j => j.status === 'failed') : jobs;
  setSidebar(`
    <div class="side-group">Durable Job Queue</div>
    <button class="nav ${sub === 'all' ? 'active' : ''}" onclick="renderQueue('all')"><span>Recent Jobs</span><span class="nav-count">${jobs.length}</span></button>
    <button class="nav ${sub === 'failed' ? 'active' : ''}" onclick="renderQueue('failed')"><span>Failed</span><span class="nav-count">${d.failed || 0}</span></button>
  `);
  setMain(`
    <h1>Durable Job Queue</h1>
    <div class="grid">
      <div class="stat"><div class="label">Queued</div><div class="val">${d.queued || 0}</div></div>
      <div class="stat"><div class="label">Running</div><div class="val">${d.running || 0}</div></div>
      <div class="stat"><div class="label">Completed</div><div class="val">${d.completed || 0}</div></div>
      <div class="stat"><div class="label">Failed</div><div class="val">${d.failed || 0}</div></div>
    </div>
    <div class="card">
      <div class="card-head"><span>Jobs &amp; Live Progress</span><span>${filtered.length}</span></div>
      <table>
        <thead><tr><th>ID</th><th>Job</th><th>Status</th><th>Progress</th><th>Message</th></tr></thead>
        <tbody>${filtered.map(j => `<tr>
          <td><code>${esc(j.id)}</code></td>
          <td><code>${esc(j.name)}</code></td>
          <td><span class="badge ${j.status === 'completed' ? 'b-get' : j.status === 'failed' ? 'b-err' : 'b-post'}">${esc(j.status)}</span></td>
          <td><code>${Number(j.percent) || 0}%</code></td>
          <td>${esc(j.message || j.error || '—')}</td>
        </tr>`).join('') || '<tr><td colspan="5" class="muted">No background jobs dispatched yet.</td></tr>'}</tbody>
      </table>
    </div>
  `);
}

async function renderProfiler(sub) {
  activeSub = sub;
  const d = await api('profiler');
  const entries = d.entries || [];
  const filtered = sub === 'errors' ? entries.filter(e => e.status >= 400) : entries;
  setSidebar(`
    <div class="side-group">Request Profiler</div>
    <button class="nav ${sub === 'all' ? 'active' : ''}" onclick="renderProfiler('all')"><span>All Requests</span><span class="nav-count">${entries.length}</span></button>
    <button class="nav ${sub === 'errors' ? 'active' : ''}" onclick="renderProfiler('errors')"><span>Errors (4xx/5xx)</span><span class="nav-count">${entries.filter(e => e.status >= 400).length}</span></button>
  `);
  setMain(`
    <h1>Request Profiler <button class="btn sec" id="prof-clear">Clear Log</button></h1>
    <div class="card">
      <div class="card-head"><span>Recent HTTP &amp; RPC Requests</span><span>${filtered.length}</span></div>
      <table>
        <thead><tr><th>Time</th><th>Method</th><th>Path</th><th>Status</th><th>Duration</th></tr></thead>
        <tbody>${filtered.map(e => `<tr>
          <td><code>${esc(e.time)}</code></td>
          <td><span class="badge ${e.method === 'GET' ? 'b-get' : 'b-post'}">${esc(e.method)}</span></td>
          <td><code>${esc(e.path)}</code></td>
          <td><span class="badge ${e.status < 300 ? 'b-get' : e.status < 400 ? 'b-post' : 'b-err'}">${e.status}</span></td>
          <td><code>${e.durationMs} ms</code></td>
        </tr>`).join('') || '<tr><td colspan="5" class="muted">No matching requests recorded yet.</td></tr>'}</tbody>
      </table>
    </div>
  `);
  document.getElementById('prof-clear').onclick = async () => {
    await api('profiler/clear', { method: 'POST' });
    renderProfiler(sub);
  };
}

async function renderDiagnostics(sub) {
  activeSub = sub;
  const d = await api('diagnostics');
  setSidebar(`
    <div class="side-group">Diagnostics &amp; Bundles</div>
    <button class="nav ${sub === 'check' ? 'active' : ''}" onclick="renderDiagnostics('check')"><span>lynp check</span><span class="nav-count">${d.errors.length}</span></button>
    <button class="nav ${sub === 'files' ? 'active' : ''}" onclick="renderDiagnostics('files')"><span>Compiled .lynp Files</span><span class="nav-count">${d.files.length}</span></button>
  `);

  setMain(`
    <h1>Compiler Diagnostics <span class="badge ${d.ok ? 'b-get' : 'b-err'}">${d.ok ? '0 PROBLEMS' : d.errors.length + ' ERROR(S)'}</span></h1>
    <div class="card">
      <div class="card-head"><span>.lynp Parser &amp; Perl Compiler Check</span><span>${d.ok ? 'PASS' : 'FAIL'}</span></div>
      <div class="pad">
        ${d.errors.length ? `<pre>${esc(d.errors.map(e => `${e.file}:${e.line}:${e.col}: ${e.message}`).join('\n'))}</pre>` : '<span class="badge b-get">OK</span> All .lynp templates compiled cleanly with zero CPAN dependencies.'}
      </div>
    </div>
    <div class="card">
      <div class="card-head"><span>Compiled .lynp Files &amp; Tree-Shaken JS</span><span>${d.files.length} files</span></div>
      <table>
        <thead><tr><th>File</th><th>Components</th><th>Emitted JS</th><th>Modules</th><th>pl Helpers</th></tr></thead>
        <tbody>${d.files.map(f => `<tr>
          <td><code>${esc(f.file)}</code></td>
          <td>${f.components.map(c => `<span class="badge ${c.interactive ? 'b-post' : 'b-get'}">${esc(c.name)}</span>`).join(' ') || '<span class="muted">endpoints/helpers</span>'}</td>
          <td><code>${f.jsBytes} B</code></td>
          <td>${f.modules.map(m => `<span class="badge b-attr">${esc(m)}</span>`).join('') || '<span class="muted">—</span>'}</td>
          <td>${f.plHelpers.map(h => `<code>${esc(h)}</code>`).join(' ') || '<span class="muted">—</span>'}</td>
        </tr>`).join('')}</tbody>
      </table>
    </div>
  `);
}

async function renderUi(sub, flash = '') {
  activeSub = sub;
  const d = await api('ui');
  const installedCount = d.catalog.filter(c => c.installed).length;
  setSidebar(`
    <div class="side-group">Shareable UI Kit</div>
    <button class="nav ${sub === 'catalog' ? 'active' : ''}" onclick="renderUi('catalog')"><span>Built-in Components</span><span class="nav-count">${installedCount}/${d.catalog.length}</span></button>
    <button class="nav ${sub === 'export' ? 'active' : ''}" onclick="renderUi('export')"><span>Export Bundle</span></button>
    <button class="nav ${sub === 'install' ? 'active' : ''}" onclick="renderUi('install')"><span>Install Bundle</span></button>
  `);
  const note = flash ? `<div class="card"><div class="pad">${flash}</div></div>` : '';

  if (sub === 'export') {
    const opts = d.files.map(f => `<option value="${esc(f)}">${esc(f)}</option>`).join('');
    setMain(`
      <h1>Export a Shareable Bundle</h1>${note}
      <div class="card">
        <div class="card-head"><span>Package a .lynp component as <code>.lyn-ui.json</code></span><span>lyn-ui/v1 · lynp</span></div>
        <div class="pad">
          <div class="row" style="margin-bottom:10px">
            <select id="ui-file" style="flex:1;min-width:260px">${opts || '<option value="">No .lynp files</option>'}</select>
          </div>
          <div class="row" style="margin-bottom:10px">
            <input id="ui-name" placeholder="Bundle name (defaults to file name)" />
            <input id="ui-version" placeholder="Version" value="1.0.0" style="width:110px" />
            <input id="ui-author" placeholder="Author" />
          </div>
          <input id="ui-desc" placeholder="Description" style="width:100%;margin-bottom:10px" />
          <button class="btn" id="ui-export">Export Bundle</button>
          <pre id="ui-out" style="margin-top:12px">Pick a component file and click Export Bundle. The JSON appears here, ready to save or share.</pre>
        </div>
      </div>
    `);
    document.getElementById('ui-export').onclick = async () => {
      const res = await api('ui/export', { method: 'POST', body: JSON.stringify({
        file: document.getElementById('ui-file').value,
        name: document.getElementById('ui-name').value,
        version: document.getElementById('ui-version').value,
        author: document.getElementById('ui-author').value,
        description: document.getElementById('ui-desc').value,
      }) });
      document.getElementById('ui-out').textContent = res.ok ? JSON.stringify(res.bundle, null, 2) : 'Error: ' + res.error;
    };
    return;
  }

  if (sub === 'install') {
    setMain(`
      <h1>Install a Shared Bundle</h1>${note}
      <div class="card">
        <div class="card-head"><span>Paste a <code>.lyn-ui.json</code> bundle</span><span>into ${esc(d.componentsDir)}/</span></div>
        <div class="pad">
          <textarea id="ui-bundle" style="min-height:180px" placeholder='{"schema":"lyn-ui/v1","lang":"lynp","name":"...","source":"..."}'></textarea>
          <div class="row" style="margin-top:10px">
            <button class="btn" id="ui-install">Install Bundle</button>
            <label class="muted"><input type="checkbox" id="ui-force" /> Overwrite an existing file</label>
          </div>
          <p class="muted" style="margin:10px 0 0">The bundle is compiled to check it before it is written. Its code runs in your app once installed, so only install bundles you have reviewed.</p>
        </div>
      </div>
    `);
    document.getElementById('ui-install').onclick = async () => {
      const res = await api('ui/install', { method: 'POST', body: JSON.stringify({
        bundle: document.getElementById('ui-bundle').value,
        force: document.getElementById('ui-force').checked,
      }) });
      renderUi('install', res.ok ? `<span class="badge b-get">Installed</span> <code>${esc(res.path)}</code>` : `<span class="badge b-err">Error</span> ${esc(res.error)}`);
    };
    return;
  }

  setMain(`
    <h1>Built-in UI Components <span class="badge b-attr">ui/components</span></h1>${note}
    <div class="card">
      <div class="card-head"><span>Copy into your project, then use them from any page</span><span>${d.catalog.length}</span></div>
      <table>
        <thead><tr><th>Component</th><th>Category</th><th>Description</th><th>Tags</th><th></th></tr></thead>
        <tbody>${d.catalog.map(c => `<tr>
          <td><code>&lt;${esc(c.name)} /&gt;</code> <span class="muted">v${esc(c.version)}</span></td>
          <td><span class="badge b-post">${esc(c.category)}</span></td>
          <td>${esc(c.description)}</td>
          <td>${c.tags.map(t => `<span class="badge b-attr">${esc(t)}</span>`).join('')}</td>
          <td style="white-space:nowrap">${c.installed
            ? `<span class="badge b-get">Installed</span> <button class="btn sec" data-ui-add="${esc(c.name)}" data-force="1">Reinstall</button>`
            : `<button class="btn" data-ui-add="${esc(c.name)}">Add</button>`}</td>
        </tr>`).join('')}</tbody>
      </table>
    </div>
    <p class="muted">CLI: <code>lynp ui:list</code> · <code>lynp ui:add &lt;Component&gt;</code> · <code>lynp ui:export &lt;file.lynp&gt;</code> · <code>lynp ui:install &lt;bundle.lyn-ui.json&gt;</code></p>
  `);
  document.querySelectorAll('[data-ui-add]').forEach(btn => {
    btn.onclick = async () => {
      const force = btn.dataset.force === '1';
      if (force && !confirm(`Overwrite ${d.componentsDir}/${btn.dataset.uiAdd}.lynp with the built-in version?`)) return;
      const res = await api('ui/add', { method: 'POST', body: JSON.stringify({ name: btn.dataset.uiAdd, force }) });
      renderUi('catalog', res.ok ? `<span class="badge b-get">Added</span> <code>${esc(res.path)}</code> — use it from any page, e.g. <code>&lt;${esc(btn.dataset.uiAdd)} /&gt;</code>` : `<span class="badge b-err">Error</span> ${esc(res.error)}`);
    };
  });
}

loadTab('overview', 'summary');
</script>
</body>
</html>
STUDIO_HTML

    $html =~ s/__PERL_VER__/$perl_ver/g;
    $html =~ s/__BASE_JSON__/$base_json/g;
    $html =~ s/__RPC_JSON__/$rpc_json/g;
    # The component graph view: one file, the same in every Lyn port (after the placeholders, which it must not meet)
    $html =~ s{</body>}{<script>\n${\ _graph_js()}</script>\n</body>};
    return $html;
}

package Lyn::RequestProfiler;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use POSIX qw(strftime);

sub new ($class, %opts) {
    return bless {
        max     => $opts{max} // 100,
        entries => [],
    }, $class;
}

sub record ($self, %args) {
    unshift @{ $self->{entries} }, {
        time       => strftime('%H:%M:%S', localtime),
        method     => $args{method} // 'GET',
        path       => $args{path}   // '/',
        status     => int($args{status} // 200),
        durationMs => sprintf('%.2f', $args{duration_ms} // 0) + 0,
    };
    pop @{ $self->{entries} } while @{ $self->{entries} } > $self->{max};
    return $self;
}

sub entries ($self) { [ @{ $self->{entries} } ] }
sub clear ($self)   { $self->{entries} = []; return $self; }

1;
