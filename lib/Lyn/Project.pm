package Lyn::Project;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Find;
use File::Spec;
use File::Path qw(make_path remove_tree);
use File::Basename qw(dirname basename);
use Digest::SHA qw(sha1_hex);
use JSON::PP qw(encode_json decode_json);

use Lyn::Errors;
use Lyn::Permissions;
use Lyn::Compiler::FileCompiler;
use Lyn::Runtime::ServerRegistry;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::Page;
use Lyn::Runtime::ZIndex;
use Lyn::Runtime::LiveHub;
use Lyn::Runtime::RawHtml;

our $ACTIVE_PROJECT;
our %BOOTSTRAPPED_FILES;
our $PKG_SEQ = 0;

sub new ($class, $config) {
    return bless {
        config       => $config,
        files           => {},    # path => { mtime, compiled }
        components      => {},    # Name => { package, sub, js, meta, file, line, route, auth, permissions, admin, doc }
        page_routes     => [],    # [ { pattern, regex, params, comp, layouts, file } ]
        endpoints       => [],    # [ { pattern, regex, params, methods, name, sub, auth, permissions, admin, doc, rate_limit, file } ]
        admin_functions => {},    # name => { name, sub, params, auth, permissions, admin, doc, rate_limit, file, line }
        not_found       => undef,
        server_reg   => Lyn::Runtime::ServerRegistry->new,
        live_hub     => Lyn::Runtime::LiveHub->global,
        bootstrapped => 0,
        last_version => '',
    }, $class;
}

sub config ($self)          { $self->{config} }
sub server_registry ($self) { $self->{server_reg} }
sub live_hub ($self)        { $self->{live_hub} }
sub components ($self)      { $self->{components} }
sub page_routes ($self)     { $self->{page_routes} }
sub endpoints ($self)       { $self->{endpoints} }
sub admin_functions ($self) { $self->{admin_functions} }
sub files ($self)           { $self->{files} }
sub version_hash ($self)    { $self->{last_version} }

sub render_component ($name, $props = {}) {
    my $proj = $ACTIVE_PROJECT;
    die "No active Lyn::Project while rendering <$name>" unless $proj;
    my $entry = $proj->{components}{$name};
    die Lyn::HttpError->new("Unknown component <$name>", status => 500) unless $entry;
    return $entry->{sub}->($props // {});
}

sub load ($self) {
    my $boot = $self->{config}->bootstrap;
    if (!$self->{bootstrapped} && defined $boot && -f $boot) {
        $self->{bootstrapped} = 1;
        my $canon = File::Spec->canonpath($boot);
        if (!$BOOTSTRAPPED_FILES{$canon}) {
            $BOOTSTRAPPED_FILES{$canon} = 1;
            local $ACTIVE_PROJECT = $self;
            my $ok = do $boot;
            die "Bootstrap $boot failed: " . ($@ || $!) unless defined $ok;
        }
    }
    $self->rebuild;
    return $self;
}

sub reload_if_changed ($self) {
    return 0 unless $self->{config}->dev;
    my $found = $self->_discover_files;
    my $changed = 0;

    if (scalar(@$found) != scalar(keys %{ $self->{files} })) {
        $changed = 1;
    } else {
        for my $p (@$found) {
            my $mt = (stat($p))[9] // 0;
            if (!exists $self->{files}{$p} || $self->{files}{$p}{mtime} != $mt) {
                $changed = 1;
                last;
            }
        }
    }
    $self->rebuild if $changed;
    return $changed;
}

sub _discover_files ($self) {
    my $ui = $self->{config}->ui_dir;
    return [] unless -d $ui;
    my @paths;
    find(sub {
        return unless -f $_ && /\.lynp\z/;
        push @paths, File::Spec->canonpath($File::Find::name);
    }, $ui);
    @paths = sort @paths;
    return \@paths;
}

sub rebuild ($self) {
    my $paths = $self->_discover_files;

    $self->{components}      = {};
    $self->{page_routes}     = [];
    $self->{endpoints}       = [];
    $self->{admin_functions} = {};
    $self->{not_found}       = undef;
    $self->{server_reg}  = Lyn::Runtime::ServerRegistry->new;
    my %new_files;
    my @hashes;

    for my $path (@$paths) {
        my $mt = (stat($path))[9] // 0;
        my $compiled;
        if (exists $self->{files}{$path} && $self->{files}{$path}{mtime} == $mt) {
            $compiled = $self->{files}{$path}{compiled};
        } else {
            $PKG_SEQ++;
            my $pkg = 'Lyn::Compiled::M_' . $PKG_SEQ . '_' . substr(sha1_hex($path . ':' . $mt), 0, 10);
            $compiled = Lyn::Compiler::FileCompiler->compile_file($path, package => $pkg);
            $self->_eval_compiled($compiled);
        }
        $new_files{$path} = { mtime => $mt, compiled => $compiled };
        push @hashes, $compiled->{hash};

        my $pkg = $compiled->{package};
        for my $comp (@{ $compiled->{components} }) {
            my $cname = $comp->{name};
            my $subref = do { no strict 'refs'; \&{"${pkg}::${cname}"} };
            $self->{components}{$cname} = {
                name        => $cname,
                package     => $pkg,
                sub         => $subref,
                js          => $compiled->{js_components}{$cname} // '',
                browser_fn  => $compiled->{js_browser_fn}         // '',
                meta        => $compiled->{meta}{$cname}          // { interactive => 0, modules => [], pl => [] },
                file        => $path,
                line        => $comp->{line},
                route       => $comp->{route},
                auth        => $comp->{auth},
                permissions => $comp->{permissions} // [],
                admin       => $comp->{admin},
                doc         => $comp->{doc} // '',
                params      => $comp->{params},
            };

            # Explicit `route('/path');` annotation on a component
            if (defined $comp->{route}) {
                my $pat = $comp->{route}{path};
                my ($rx, $pnames) = _compile_route_pattern($pat);
                push @{ $self->{page_routes} }, {
                    pattern  => $pat,
                    regex    => $rx,
                    params   => $pnames,
                    comp     => $cname,
                    layouts  => $self->_layouts_for_file($path),
                    file     => $path,
                    explicit => 1,
                };
            }
        }

        for my $fn (@{ $compiled->{functions} }) {
            my $fname  = $fn->{name};
            my $subref = do { no strict 'refs'; \&{"${pkg}::${fname}"} };
            if (defined $fn->{route}) {
                my $pat = $fn->{route}{path};
                my ($rx, $pnames) = _compile_route_pattern($pat);
                push @{ $self->{endpoints} }, {
                    pattern     => $pat,
                    regex       => $rx,
                    params      => $pnames,
                    fn_params   => $fn->{params},
                    methods     => $fn->{route}{methods},
                    name        => $fname,
                    sub         => $subref,
                    auth        => $fn->{auth},
                    permissions => $fn->{permissions} // [],
                    admin       => $fn->{admin},
                    doc         => $fn->{doc} // '',
                    rate_limit  => $fn->{rate_limit},
                    file        => $path,
                    line        => $fn->{line},
                };
            }
            # Lowercase subs are server functions callable over RPC. `route()` endpoints are reachable only via
            # their HTTP route (method + guards), and `_private` helpers are never exposed (see ServerRegistry).
            next if defined $fn->{route};
            # Admin-only functions annotated with `admin(...)` and NOT called from browser JSX stay private to `/_lyn/admin`!
            if (defined($fn->{admin}) && !$fn->{called_from_handlers}) {
                $self->{admin_functions}{$fname} = {
                    name        => $fname,
                    sub         => $subref,
                    file        => $path,
                    line        => $fn->{line},
                    params      => $fn->{params},
                    auth        => $fn->{auth},
                    permissions => $fn->{permissions} // [],
                    admin       => $fn->{admin},
                    doc         => $fn->{doc} // '',
                    rate_limit  => $fn->{rate_limit},
                };
                next;
            }
            $self->{server_reg}->register(
                $fname,
                $subref,
                file        => $path,
                line        => $fn->{line},
                params      => $fn->{params},
                has_signature => $fn->{has_signature},
                auth        => $fn->{auth},
                permissions => $fn->{permissions} // [],
                admin       => $fn->{admin},
                doc         => $fn->{doc} // '',
                rate_limit  => $fn->{rate_limit},
            );
        }
    }

    $self->{files} = \%new_files;

    # Promote any `admin(...)` function referenced from a component's browser JS (even in another file)
    # from private `admin_functions` into the public `server_reg` RPC registry.
    if (%{ $self->{admin_functions} }) {
        my $all_js = join("\n", map { $_->{js} // '' } values %{ $self->{components} });
        for my $fname (keys %{ $self->{admin_functions} }) {
            if ($all_js =~ /\b\Q$fname\E\s*\(/) {
                my $af = delete $self->{admin_functions}{$fname};
                $self->{server_reg}->register(
                    $fname,
                    $af->{sub},
                    file        => $af->{file},
                    line        => $af->{line},
                    params      => $af->{params},
                    auth        => $af->{auth},
                    permissions => $af->{permissions} // [],
                    admin       => $af->{admin},
                    doc         => $af->{doc} // '',
                    rate_limit  => $af->{rate_limit},
                );
            }
        }
    }

    $self->{last_version} = substr(sha1_hex(join(':', @hashes) . ':' . Lyn::Runtime::BrowserRuntime->version), 0, 12);

    # File-based page routing under `ui/pages/`
    $self->_build_file_routes($paths);

    # Sort routes: static routes first, then parameterized, then catch-all
    @{ $self->{page_routes} } = sort { _route_weight($a->{pattern}) <=> _route_weight($b->{pattern}) || $a->{pattern} cmp $b->{pattern} } @{ $self->{page_routes} };
    @{ $self->{endpoints} }   = sort { _route_weight($a->{pattern}) <=> _route_weight($b->{pattern}) || $a->{pattern} cmp $b->{pattern} } @{ $self->{endpoints} };

    return $self;
}

sub _eval_compiled ($self, $compiled) {
    my $code = $compiled->{perl_code};
    my $ok = eval $code;
    if (!$ok) {
        my $err = $@ || 'Unknown Perl eval error';
        die Lyn::CompileError->new("Compiled Perl error in $compiled->{file}: $err",
            file => $compiled->{file}, line => _error_line($err, $compiled->{file}));
    }
    return 1;
}

# Generated Perl carries `#line` directives (see PerlEmitter), so Perl's own message names the .lynp line
sub _error_line ($err, $file) {
    my $f = $file // '';
    $f =~ s/["\r\n]/_/g;
    return $1 if length($f) && "$err" =~ / at \Q$f\E line (\d+)/;
    return 1;
}

sub _build_file_routes ($self, $paths) {
    my $pages_dir = File::Spec->catdir($self->{config}->ui_dir, 'pages');
    return unless -d $pages_dir;

    my %explicit_files = map { $_->{file} => 1 } grep { $_->{explicit} } @{ $self->{page_routes} };

    for my $path (@$paths) {
        my $rel = File::Spec->abs2rel($path, $pages_dir);
        next if $rel =~ /\A\.\./;
        my $base = basename($path, '.lynp');

        my $compiled = $self->{files}{$path}{compiled};
        my $comps = $compiled->{components};
        next unless @$comps;

        if ($base eq 'layout') {
            next;
        }
        if ($base eq 'not_found') {
            $self->{not_found} = {
                comp    => $comps->[-1]{name},
                layouts => $self->_layouts_for_file($path),
                file    => $path,
            };
            next;
        }
        next if $explicit_files{$path};

        # Derive URL pattern from file path (`pages/index.lynp` -> `/`, `pages/users/[id].lynp` -> `/users/:id`)
        my $url = '/' . $rel;
        $url =~ s{\\}{/}g;
        $url =~ s/\.lynp\z//;
        $url =~ s{/index\z}{};
        $url = '/' unless length($url);
        $url =~ s{\[\.\.\.([A-Za-z_]\w*)\]}{*$1}g;
        $url =~ s{\[([A-Za-z_]\w*)\]}{:$1}g;

        my ($rx, $pnames) = _compile_route_pattern($url);
        push @{ $self->{page_routes} }, {
            pattern  => $url,
            regex    => $rx,
            params   => $pnames,
            comp     => $comps->[-1]{name},
            layouts  => $self->_layouts_for_file($path),
            file     => $path,
            explicit => 0,
        };
    }
}

sub _layouts_for_file ($self, $file) {
    my $pages_dir = File::Spec->canonpath(File::Spec->catdir($self->{config}->ui_dir, 'pages'));
    my $dir = File::Spec->canonpath(dirname($file));
    my @layouts;

    # Walk from pages_dir down to file's dir collecting any layout.lynp
    my $rel = File::Spec->abs2rel($dir, $pages_dir);
    my @segs = ($rel eq '.' || $rel =~ /\A\.\./) ? () : File::Spec->splitdir($rel);

    my $cur = $pages_dir;
    for my $step ('', @segs) {
        $cur = length($step) ? File::Spec->catdir($cur, $step) : $pages_dir;
        my $lf = File::Spec->canonpath(File::Spec->catfile($cur, 'layout.lynp'));
        if (exists $self->{files}{$lf}) {
            my $comps = $self->{files}{$lf}{compiled}{components};
            push @layouts, $comps->[-1]{name} if @$comps;
        }
    }
    return \@layouts;
}

sub match_page ($self, $path) {
    $path =~ s{/\z}{} if length($path) > 1;
    for my $r (@{ $self->{page_routes} }) {
        if ($path =~ $r->{regex}) {
            my %params;
            my @vals = @+;
            for (my $i = 0; $i < @{ $r->{params} }; $i++) {
                my $idx = $i + 1;
                no strict 'refs';
                $params{ $r->{params}[$i] } = ${$idx};
            }
            return ($r, \%params);
        }
    }
    return (undef, {});
}

sub match_endpoint ($self, $method, $path) {
    $method = uc($method // 'GET');
    $path =~ s{/\z}{} if length($path) > 1;
    for my $ep (@{ $self->{endpoints} }) {
        next unless grep { $_ eq $method || $_ eq 'ANY' } @{ $ep->{methods} };
        if ($path =~ $ep->{regex}) {
            my %params;
            for (my $i = 0; $i < @{ $ep->{params} }; $i++) {
                my $idx = $i + 1;
                no strict 'refs';
                $params{ $ep->{params}[$i] } = ${$idx};
            }
            return ($ep, \%params);
        }
    }
    return (undef, {});
}

sub render_page ($self, $route, $params = {}, %opts) {
    local $ACTIVE_PROJECT = $self;
    my $ctx = $opts{ctx} // Lyn::Runtime::ComponentContext->new(
        live_hub => $self->{live_hub},
        user     => $opts{user},
        request  => $opts{request},
    );

    Lyn::Runtime::Page->reset(
        title  => $self->{config}->title,
        path   => $opts{path}  // '/',
        query  => $opts{query} // {},
        params => $params,
    );
    Lyn::Runtime::ZIndex->reset;

    my $html = Lyn::Runtime::ComponentContext->with_context($ctx, sub {
        my $page_entry = $self->{components}{ $route->{comp} };
        die "Missing page component $route->{comp}" unless $page_entry;
        my $body = $page_entry->{sub}->($params);

        # Wrap with nested layouts (innermost -> outermost)
        for my $lname (reverse @{ $route->{layouts} // [] }) {
            my $lentry = $self->{components}{$lname};
            next unless $lentry;
            my $slot = Lyn::Runtime::RawHtml->new(qq{<lyn-slot data-pe-slot="$lname">$body</lyn-slot>});
            $body = $lentry->{sub}->({ children => $slot });
        }
        return "$body";
    });

    my $page_snap = Lyn::Runtime::Page->snapshot;
    my $final_html = $self->_inject_document_head_and_scripts(
        $html, $ctx, $page_snap, $route->{layouts} // []
    );

    return {
        html     => $final_html,
        status   => $page_snap->{status},
        headers  => $page_snap->{headers},
        redirect => $page_snap->{redirect_url} ? [ $page_snap->{redirect_url}, $page_snap->{redirect_status} ] : undef,
        ctx      => $ctx,
    };
}

sub render_component_fragment ($self, $comp_name, $props = {}, %opts) {
    local $ACTIVE_PROJECT = $self;
    my $ctx = $opts{ctx} // Lyn::Runtime::ComponentContext->new(
        live_hub => $self->{live_hub},
        user     => $opts{user},
        request  => $opts{request},
    );
    my $html = Lyn::Runtime::ComponentContext->with_context($ctx, sub {
        my $entry = $self->{components}{$comp_name};
        die "Unknown component <$comp_name>" unless $entry;
        return "" . $entry->{sub}->($props // {});
    });
    return ($html, $ctx);
}

sub runtime_scripts_for_ctx ($self, $ctx, %opts) {
    my $comp_js = '';
    my %seen_bfn;
    for my $cname (@{ $ctx->used_components }) {
        my $c = $self->{components}{$cname};
        next unless $c;
        if (length($c->{browser_fn}) && !$seen_bfn{$c->{file}}++) {
            $comp_js .= $c->{browser_fn};
        }
        $comp_js .= $c->{js};
    }
    return Lyn::Runtime::BrowserRuntime->runtime_tags(
        modules     => $ctx->used_modules,
        used_pl     => $ctx->used_pl,
        comp_js     => $comp_js,
        dev         => defined($opts{dev}) ? $opts{dev} : $self->{config}->dev,
        spa         => defined($opts{spa}) ? $opts{spa} : ($self->{config}->navigation eq 'spa' ? 1 : 0),
        has_islands => $ctx->has_islands,
        state_html  => $ctx->render_state_scripts,
    );
}

sub _inject_document_head_and_scripts ($self, $html, $ctx, $page_snap, $layouts) {
    my $is_full_doc = ($html =~ /<html\b/i) ? 1 : 0;
    my $spa = ($self->{config}->navigation eq 'spa') ? 1 : 0;

    my @metas;
    push @metas, qq{<meta name="lyn-version" content="} . $self->{last_version} . qq{">};
    push @metas, qq{<meta name="lyn-navigation" content="spa">} if $spa;
    push @metas, qq{<meta name="lyn-rpc" content="} . $self->{config}->rpc_path . qq{">};
    if (@$layouts) {
        push @metas, qq{<meta name="lyn-layouts" content="} . join(',', @$layouts) . qq{">};
    }
    if (Lyn::Permissions->is_active || grep { $_ eq 'is_allowed' } @{ $ctx->used_pl }) {
        my $eff = Lyn::Permissions::effective_permissions($ctx->user);
        my $pjson = Lyn::Runtime::Helpers::_lyn_attr(encode_json($eff));
        push @metas, qq{<meta name="lyn-permissions" content="$pjson">};
    }
    if (@{ $page_snap->{head} }) {
        push @metas, @{ $page_snap->{head} };
    }
    my $meta_html = join("\n    ", @metas);

    my $scripts = $self->runtime_scripts_for_ctx($ctx);

    if (!$is_full_doc) {
        my $title = Lyn::Runtime::Helpers::_lyn_esc($page_snap->{title} // $self->{config}->title);
        return <<"HTML";
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>$title</title>
    $meta_html
</head>
<body>
$html
$scripts</body>
</html>
HTML
    }

    # Update <title> if Page->title was set
    if (defined $page_snap->{title}) {
        my $t = Lyn::Runtime::Helpers::_lyn_esc($page_snap->{title});
        if ($html =~ m{<title>.*?</title>}is) {
            $html =~ s{<title>.*?</title>}{<title>$t</title>}is;
        } else {
            $meta_html = "<title>$t</title>\n    $meta_html";
        }
    }

    if ($html =~ m{</head>}i) {
        $html =~ s{</head>}{$meta_html\n</head>}i;
    }
    if (length($scripts)) {
        if ($html =~ m{</body>}i) {
            $html =~ s{</body>}{$scripts</body>}i;
        } else {
            $html .= "\n$scripts";
        }
    }
    # JSX can't spell a doctype, so a layout's `<html>` document gets one here (without it browsers use quirks mode)
    $html = "<!DOCTYPE html>\n$html" unless $html =~ /\A\s*<!doctype/i;
    return $html;
}

sub write_cache ($self) {
    my $dir = $self->{config}->cache_dir;
    make_path($dir);
    my $count = 0;
    for my $path (sort keys %{ $self->{files} }) {
        my $c = $self->{files}{$path}{compiled};
        my $out_pm = File::Spec->catfile($dir, "$c->{package}.pm");
        $out_pm =~ s/::/_/g;
        open my $fh, '>:encoding(UTF-8)', $out_pm or die "Cannot write $out_pm: $!";
        print $fh $c->{perl_code};
        close $fh;
        $count++;
    }
    return $count;
}

sub clear_cache ($self) {
    my $dir = $self->{config}->cache_dir;
    remove_tree($dir) if -d $dir;
    return 1;
}

sub check_all ($self) {
    my $paths = $self->_discover_files;
    my @diags;
    for my $path (@$paths) {
        eval {
            my $compiled = Lyn::Compiler::FileCompiler->compile_file($path);
            # Check generated Perl syntax cleanly via eval in a throwaway package
            my $ok = eval $compiled->{perl_code};
            unless ($ok) {
                my $err = $@ || 'Perl syntax error';
                die Lyn::CompileError->new($err, file => $path, line => _error_line($err, $path));
            }
        };
        if (my $err = $@) {
            if (ref($err) && $err->can('line')) {
                push @diags, {
                    file     => $err->file // $path,
                    line     => $err->line // 1,
                    col      => $err->col  // 1,
                    severity => 'error',
                    message  => $err->message,
                };
            } else {
                push @diags, {
                    file     => $path,
                    line     => 1,
                    col      => 1,
                    severity => 'error',
                    message  => "$err",
                };
            }
        }
    }
    return {
        files       => scalar(@$paths),
        diagnostics => \@diags,
        ok          => (@diags == 0 ? 1 : 0),
    };
}

sub _compile_route_pattern ($pattern) {
    $pattern = '/' unless defined($pattern) && length($pattern);
    $pattern =~ s{/\z}{} if length($pattern) > 1;
    if ($pattern eq '/') {
        return (qr{\A/\z}, []);
    }
    my @segs = split('/', $pattern, -1); # Always pass -1 in Perl!
    shift @segs if @segs && $segs[0] eq '';
    my (@rx, @names);
    for my $seg (@segs) {
        if ($seg =~ /\A\*([A-Za-z_]\w*)\z/) {
            push @names, $1;
            push @rx, '(.+)';
        } elsif ($seg =~ /\A:([A-Za-z_]\w*)\z/) {
            push @names, $1;
            push @rx, '([^/]+)';
        } else {
            push @rx, quotemeta($seg);
        }
    }
    my $re = '\A/' . join('/', @rx) . '\z';
    return (qr{$re}, \@names);
}

sub _route_weight ($pat) {
    return 0 if $pat eq '/';
    return 300 if $pat =~ /\*/;
    return 200 if $pat =~ /:/;
    return 100 - (() = $pat =~ m{/}g);
}

1;
