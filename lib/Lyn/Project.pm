package Lyn::Project;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Find;
use Lyn::SourceFile;
use File::Spec;
use File::Path qw(make_path);
use File::Basename qw(dirname);
use Digest::SHA qw(sha1_hex);
use POSIX ();
use Time::HiRes ();
use JSON::PP qw(encode_json decode_json);

use Lyn::Db;
use Lyn::Env;
use Lyn::Errors;
use Lyn::Permissions;
use Lyn::Compiler::FileCompiler;
use Lyn::Runtime::ServerRegistry;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::Page;
use Lyn::Runtime::ZIndex;
use Lyn::Runtime::LiveHub;
use Lyn::Http::Request ();
use Lyn::Runtime::RawHtml;

our $ACTIVE_PROJECT;
our %BOOTSTRAPPED_FILES;
our $PKG_SEQ = 0;
my $SOURCES = join '|', map { quotemeta ".$_" } Lyn::SourceFile->extensions;

my %HMR_SKIP_DIRS  = map { $_ => 1 } qw(.git node_modules vendor .lyn-cache blib local);
my $HMR_MAX_FILES  = 5000;
my $HMR_RECENT_SEC = 2;

sub new ($class, $config) {
    return bless {
        config          => $config,
        files           => {},    # path => { mtime, size, hash, compiled }
        components      => {},    # Name => { package, sub, js, meta, file, line, route, auth, permissions, admin, doc }
        page_routes     => [],    # [ { pattern, regex, params, comp, layouts, file } ]
        endpoints       => [],    # [ { pattern, regex, params, methods, name, sub, auth, permissions, admin, doc, rate_limit, file } ]
        admin_functions => {},    # name => { name, sub, params, auth, permissions, admin, doc, rate_limit, file, line }
        not_found       => undef,
        server_reg      => Lyn::Runtime::ServerRegistry->new,
        live_hub        => Lyn::Runtime::LiveHub->global,
        bootstrapped    => 0,
        last_version    => '',
        compile_error   => undef,
        hmr_stat_cache  => {},    # path => [ mtime, size, sha1 ]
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
    my $config = $self->{config};
    die 'Lyn: ' . $config->fatal . "\n" if defined $config->fatal;
    $self->_use_app_lib;
    $self->_run_bootstrap;
    $self->rebuild;
    $self->_reload_app_files;    # (what a hot reload compares with)
    return $self;
}

# The app's own modules (`app/*.pm`, or `lib/*.pm`, Perl's usual folder) load like a CPAN module's:
# `use MyApp::Parse;` in a .lynp file or app/boot.pl
sub _use_app_lib ($self) {
    my @dirs = map { File::Spec->catdir($self->{config}->root, $_) } qw(app lib);
    for my $dir (reverse grep { -d } @dirs) {
        unshift @INC, $dir unless grep { !ref($_) && $_ eq $dir } @INC;
    }
    return @dirs;
}

# Runs app/boot.pl once per process (again with $again: hot reload after it changed). lyn.json's database is there for
# it to use, unless it connects one itself.
sub _run_bootstrap ($self, $again = 0) {
    Lyn::Db->use_project_database($self->{config}->database);
    return $self->_run_boot_file($again);
}

sub _run_boot_file ($self, $again) {
    my $boot = $self->{config}->bootstrap;
    return unless defined $boot && -f $boot;
    return if $self->{bootstrapped} && !$again;
    $self->{bootstrapped} = 1;
    my $canon = File::Spec->canonpath($boot);
    return if $BOOTSTRAPPED_FILES{$canon} && !$again;
    $BOOTSTRAPPED_FILES{$canon} = 1;
    local $ACTIVE_PROJECT = $self;
    my $abs = File::Spec->rel2abs($boot);
    my $ok = do $abs;
    die "Bootstrap $boot failed: " . ($@ || $!) unless defined $ok;
    # Production always wins, also when it is the .env file app/boot.pl loads that says so (APP_ENV=production)
    @{ $self->{config} }{qw(dev studio)} = (0, 0) if Lyn::Env->is_production;
    return;
}

# Dev hot reload of what isn't a .lynp file: lyn.json (the config, read again), app/boot.pl (run again) and the app's
# app/*.pm and lib/*.pm (the modules that changed are loaded again). After any of them, every .lynp file is compiled again,
# since a compiled page holds the subs it imported. True when something changed.
sub _reload_app_files ($self) {
    my $cfg  = $self->{config};
    my $root = $cfg->root;
    my @libs = $self->_use_app_lib;
    my (%sig, @pms, %seen);
    _scan_dir_files($_, qr/\.pm\z/i, \%seen, \@pms) for @libs;
    my $json = File::Spec->catfile($root, 'lyn.json');
    for my $p (grep { defined && -f } $json, $cfg->bootstrap, @pms) {
        my @st = Time::HiRes::stat($p);
        $sig{$p} = join(':', $st[9] // 0, $st[7] // 0, $st[1] // 0);
    }
    # (what a failed `require` leaves in %INC: Perl would refuse the module for good, also once it is mended)
    delete @INC{ grep { my $mod = $_; !defined $INC{$mod} && grep { -f "$_/$mod" } @libs } keys %INC };
    my $prev = $self->{app_file_sigs};
    $self->{app_file_sigs} = \%sig;
    return 0 unless $prev;    # (the first look: what was loaded)
    my @changed = grep { ($prev->{$_} // '') ne $sig{$_} } keys %sig;
    push @changed, grep { !exists $sig{$_} } keys %$prev;
    return 0 unless @changed;

    # Until all of it has worked, the changed files stay changed: the next request tries again, and shows the error again
    return 1 if eval { $self->_reload_changed({ map { $_ => 1 } @changed }, $json); 1 };
    my $err = $@;
    $self->{app_file_sigs} = { %sig, map { $_ => '' } @changed };
    die $err;
}

sub _reload_changed ($self, $is, $json) {
    my $cfg = $self->{config};
    $cfg->reload if $is->{$json} && $cfg->can('reload');
    # Modules of the app that changed: out of %INC and required again. (One that failed before isn't in %INC.)
    my $failed = $self->{failed_modules} //= {};
    my %file   = (%$failed, map { $_ => $INC{$_} } grep { defined $INC{$_} && !ref $INC{$_} } keys %INC);
    for my $mod (sort keys %file) {
        my $path = $file{$mod};
        next unless $failed->{$mod} || ($path =~ /\.pm\z/i && $is->{ File::Spec->canonpath($path) });
        delete $INC{$mod};
        delete $failed->{$mod};
        next unless -f $path;    # (taken away: what still uses it says so)
        local $SIG{__WARN__} = sub ($w) { warn $w unless $w =~ /\ASubroutine .* redefined/ };
        next if eval { require $mod; 1 };
        my $err = $@;
        delete $INC{$mod};
        $failed->{$mod} = $path;
        die $err;
    }
    $self->_run_bootstrap(1) if defined($cfg->bootstrap) && $is->{ $cfg->bootstrap };
    $self->{files} = {};    # (every source file is compiled again)
    return;
}

sub _file_sig_parts ($self, $path) {
    my @st = Time::HiRes::stat($path);
    return () unless @st;
    my $size  = $st[7] // 0;
    my $mtime = $st[9] // 0;
    my $now   = Time::HiRes::time();
    my $cache = $self->{hmr_stat_cache}{$path};
    my $sha;
    if (defined($cache)
        && $cache->[0] == $mtime
        && $cache->[1] == $size
        && abs($now - $mtime) > $HMR_RECENT_SEC)
    {
        $sha = $cache->[2];
    } else {
        $sha = '';
        if (open my $fh, '<:raw', $path) {
            my $d = Digest::SHA->new(1);
            $d->addfile($fh);
            close $fh;
            $sha = $d->hexdigest;
        }
        $self->{hmr_stat_cache}{$path} = [ $mtime, $size, $sha ];
    }
    return ($mtime, $size, $sha);
}

sub _scan_dir_files ($dir, $ext_re, $seen, $out) {
    return unless defined($dir) && -d $dir;
    find({
        wanted => sub {
            if (-d $_) {
                if ($File::Find::name ne $dir && $HMR_SKIP_DIRS{$_}) {
                    $File::Find::prune = 1;
                }
                return;
            }
            return if @$out >= $HMR_MAX_FILES;
            return unless -f $_ && $_ =~ $ext_re;
            my $canon = File::Spec->canonpath($File::Find::name);
            return if $seen->{$canon}++;
            push @$out, $canon;
        },
        no_chdir => 0,
    }, $dir);
}

# Stat-first HMR fingerprint (NEVER compiles, so broken .lynp files still change `code`
# and trigger the browser's compile-error overlay + auto-recovery on save).
sub hmr_fingerprint ($self) {
    my $cfg  = $self->{config};
    my $root = $cfg->root;

    my (%seen_code, @code_paths);
    _scan_dir_files($_, qr/(?:\.(?i:pm|pl)|$SOURCES)\z/, \%seen_code, \@code_paths) for $cfg->source_dirs;
    _scan_dir_files(File::Spec->catdir($root, $_), qr/\.(?:pm|pl)\z/i, \%seen_code, \@code_paths) for qw(app lib);

    for my $single (
        File::Spec->catfile($root, 'lyn.json'),
        $cfg->bootstrap,
    ) {
        next unless defined($single) && -f $single;
        my $canon = File::Spec->canonpath($single);
        next if $seen_code{$canon}++;
        push @code_paths, $canon;
    }

    my (%seen_css, @css_paths);
    _scan_dir_files($cfg->public_dir, qr/\.css\z/i, \%seen_css, \@css_paths);

    my $digest_for = sub ($paths) {
        my @entries;
        for my $p (sort @$paths) {
            my ($mt, $sz, $sha) = $self->_file_sig_parts($p);
            next unless defined $mt;
            my $rel = File::Spec->abs2rel($p, $root);
            $rel =~ s{\\}{/}g;
            push @entries, sprintf('%s:%.6f:%d:%s', $rel, $mt, $sz, $sha);
        }
        return substr(sha1_hex(join("\n", @entries)), 0, 16);
    };

    my $code_hash = $digest_for->(\@code_paths);
    my $css_hash  = $digest_for->(\@css_paths);

    # Drop deleted files from stat cache
    for my $k (keys %{ $self->{hmr_stat_cache} }) {
        delete $self->{hmr_stat_cache}{$k} unless $seen_code{$k} || $seen_css{$k};
    }

    return {
        code    => $code_hash,
        css     => $css_hash,
        version => $code_hash,
    };
}

sub reload_if_changed ($self) {
    return 0 unless $self->{config}->dev && !Lyn::Env->is_production;
    my $changed = $self->_reload_app_files ? 1 : 0;
    my $found   = $self->_discover_files;
    $changed ||= defined($self->{compile_error}) ? 1 : 0;

    if (!$changed && scalar(@$found) != scalar(keys %{ $self->{files} })) {
        $changed = 1;
    }
    if (!$changed) {
        for my $p (@$found) {
            my ($mt, $sz, $sha) = $self->_file_sig_parts($p);
            my $cur = $self->{files}{$p};
            if (!$cur || !defined($mt)
                || $cur->{mtime} != $mt
                || ($cur->{size} // -1) != $sz
                || ($cur->{hash} // '') ne $sha)
            {
                $changed = 1;
                last;
            }
        }
    }
    $self->rebuild if $changed;
    return $changed;
}

sub refresh ($self) { $self->reload_if_changed }

sub _discover_files ($self) {
    my @dirs = grep { -d } $self->{config}->source_dirs;
    return [] unless @dirs;
    my %paths;
    find(sub {
        return unless -f $_ && Lyn::SourceFile->is($_);
        $paths{ File::Spec->canonpath($File::Find::name) } = 1;
    }, @dirs);
    return [ sort keys %paths ];
}

# What the last compile did, for Studio: { durationMs, compiledFiles, totalFiles, time, timestamp }, or undef
sub last_compile ($self) { $self->{last_compile} }

# The pages folder (undef: an app without pages), as File::Find spells the paths in it
sub _pages_dir ($self) {
    my $dir = $self->{config}->pages_dir;
    return defined($dir) ? File::Spec->canonpath($dir) : undef;
}

sub rebuild ($self) {
    my $start = Time::HiRes::time();
    my $compiled_files = 0;
    my $paths = $self->_discover_files;

    # Build into locals first so a compile error in one file never half-wipes routes or poisons mtimes.
    my %new_components;
    my @new_page_routes;
    my @new_endpoints;
    my %new_admin_functions;
    my $new_not_found;
    my $new_server_reg = Lyn::Runtime::ServerRegistry->new;
    if ($self->{server_reg} && $self->{server_reg}{auth_check}) {
        $new_server_reg->set_auth_check($self->{server_reg}{auth_check});
    }
    my %new_files;
    my @hashes;
    my %browser_calls;    # name => the files whose browser code calls it

    my $ok = eval {
        for my $path (@$paths) {
            my ($mt, $sz, $sha) = $self->_file_sig_parts($path);
            $mt  //= 0;
            $sz  //= 0;
            $sha //= '';
            my $cur = $self->{files}{$path};
            my $compiled;
            if ($cur
                && $cur->{mtime} == $mt
                && ($cur->{size} // -1) == $sz
                && ($cur->{hash} // '') eq $sha)
            {
                $compiled = $cur->{compiled};
            } else {
                $PKG_SEQ++;
                $compiled_files++;
                my $pkg = 'Lyn::Compiled::M_' . $PKG_SEQ . '_' . substr(sha1_hex("$path:$mt:$sha"), 0, 10);
                $compiled = Lyn::Compiler::FileCompiler->compile_file($path, package => $pkg);
                $self->_eval_compiled($compiled);
            }
            $new_files{$path} = { mtime => $mt, size => $sz, hash => $sha, compiled => $compiled };
            push @hashes, $compiled->{hash};

            my $pkg = $compiled->{package};
            for my $comp (@{ $compiled->{components} }) {
                my $cname = $comp->{name};
                my $subref = do { no strict 'refs'; \&{"${pkg}::${cname}"} };
                $new_components{$cname} = {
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
                    rate_limit  => $comp->{rate_limit},
                    admin       => $comp->{admin},
                    doc         => $comp->{doc} // '',
                    params      => $comp->{params},
                    param_types => $comp->{param_types},
                    middleware  => $comp->{middleware} // [],
                };

                # Explicit `route('/path');` annotation on a component
                if (defined $comp->{route}) {
                    my $pat = $comp->{route}{path};
                    my ($rx, $pnames) = _compile_route_pattern($pat);
                    push @new_page_routes, {
                        pattern  => $pat,
                        regex    => $rx,
                        params   => $pnames,
                        comp     => $cname,
                        layouts  => [],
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
                    push @new_endpoints, {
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
                        param_types => $fn->{param_types},
                        middleware  => $fn->{middleware} // [],
                    };
                }
                # Lowercase subs are server functions. Over /_lyn/rpc only those some browser code calls answer (the
                # callers are added below, once every file is compiled). `route()` endpoints are reachable only via
                # their HTTP route (method + guards), and `_private` helpers are never exposed (see ServerRegistry).
                next if defined $fn->{route};
                # `admin(...)` functions stay private to `/_lyn/admin`, unless browser code calls them (see below)
                if (defined($fn->{admin})) {
                    $new_admin_functions{$fname} = {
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
                        param_types => $fn->{param_types},
                        middleware  => $fn->{middleware} // [],
                    };
                    next;
                }
                $new_server_reg->register(
                    $fname,
                    $subref,
                    file          => $path,
                    line          => $fn->{line},
                    params        => $fn->{params},
                    has_signature => $fn->{has_signature},
                    auth          => $fn->{auth},
                    permissions   => $fn->{permissions} // [],
                    admin         => $fn->{admin},
                    doc           => $fn->{doc} // '',
                    rate_limit    => $fn->{rate_limit},
                    param_types   => $fn->{param_types},
                    middleware    => $fn->{middleware} // [],
                );
            }
        }
        $self->_check_component_guards({ map { $_ => $new_files{$_}{compiled} } keys %new_files });
        for my $path (sort keys %new_files) {
            push @{ $browser_calls{$_} }, $path for keys %{ $new_files{$path}{compiled}{browser_calls} // {} };
        }
        $new_server_reg->add_callers($_, @{ $browser_calls{$_} }) for keys %browser_calls;
        1;
    };
    if (!$ok) {
        my $err = $@;
        $self->{compile_error} = $err;
        die $err;
    }

    $self->{compile_error}   = undef;
    $self->{files}           = \%new_files;
    $self->{components}      = \%new_components;
    $self->{page_routes}     = \@new_page_routes;
    $self->{endpoints}       = \@new_endpoints;
    $self->{admin_functions} = \%new_admin_functions;
    $self->{not_found}       = $new_not_found;
    $self->{server_reg}      = $new_server_reg;

    for my $r (@{ $self->{page_routes} }) {
        $r->{layouts} = $self->_layouts_for_file($r->{file});
    }

    # An `admin(...)` function that browser code calls (from any file) is a server function too, reachable at /_lyn/rpc
    for my $fname (grep { $browser_calls{$_} } keys %{ $self->{admin_functions} }) {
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
            callers     => $browser_calls{$fname},
            param_types => $af->{param_types},
            middleware  => $af->{middleware} // [],
        );
    }

    $self->{last_version} = substr(sha1_hex(join(':', @hashes) . ':' . Lyn::Runtime::BrowserRuntime->version), 0, 12);

    # File-based page routing under `ui/pages/`
    $self->_build_file_routes($paths);

    # Sort routes: static routes first, then parameterized, then catch-all
    @{ $self->{page_routes} } = sort { _route_weight($a->{pattern}) <=> _route_weight($b->{pattern}) || $a->{pattern} cmp $b->{pattern} } @{ $self->{page_routes} };
    @{ $self->{endpoints} }   = sort { _route_weight($a->{pattern}) <=> _route_weight($b->{pattern}) || $a->{pattern} cmp $b->{pattern} } @{ $self->{endpoints} };

    my $now = Time::HiRes::time();
    $self->{last_compile} = {
        durationMs    => 0 + sprintf('%.2f', ($now - $start) * 1000),
        compiledFiles => $compiled_files,
        totalFiles    => scalar(@$paths),
        time          => POSIX::strftime('%H:%M:%S', localtime $now),
        timestamp     => 0 + sprintf('%.3f', $now),
    };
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
    my $pages_dir = $self->_pages_dir;
    return unless defined($pages_dir) && -d $pages_dir;

    my %explicit_files = map { $_->{file} => 1 } grep { $_->{explicit} } @{ $self->{page_routes} };

    for my $path (@$paths) {
        my $rel = File::Spec->abs2rel($path, $pages_dir);
        next if $rel =~ /\A\.\./;
        my $base = Lyn::SourceFile->name($path);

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

        my $url = _page_url($rel);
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

# The URL of a file under `ui/pages/`, from its path there (`index.lynp` -> `/`, `users/[id].lynp` -> `/users/:id`)
sub _page_url ($rel) {
    my $url = '/' . Lyn::SourceFile->without_extension($rel);
    $url =~ s{\\}{/}g;
    $url =~ s{/index\z}{};
    $url = '/' unless length($url);
    $url =~ s{\[\.\.\.([A-Za-z_]\w*)\]}{*$1}g;
    $url =~ s{\[([A-Za-z_]\w*)\]}{:$1}g;
    return $url;
}

# Guards on components that would not run (files: path => compiled file):
#   - of two layouts or pages with one component name the last file wins, and the guard of the other is lost, with
#     everything below that layout
#   - rate_limit() counts requests, and an admin item is a function: neither means anything on a component in a page
sub _check_component_guards ($self, $files) {
    $self->_check_same_names($files);
    my $pages_dir = $self->_pages_dir;
    my (%last, %routed);
    for my $path (sort keys %$files) {
        my $comps = $files->{$path}{components} // [];
        $last{ $_->{name} } = $path for @$comps;
        $routed{$path}{ $_->{name} } = 1 for grep { defined $_->{route} } @$comps;
        $routed{$path}{ $comps->[-1]{name} } = 1
            if @$comps && defined($pages_dir) && index(File::Spec->canonpath($path), "$pages_dir/") == 0 && (!$routed{$path} || Lyn::SourceFile->name($path) eq 'layout');
    }
    for my $path (sort keys %$files) {
        for my $comp (@{ $files->{$path}{components} // [] }) {
            my $fail = sub ($msg) { die Lyn::CompileError->new($msg, file => $path, line => $comp->{line} // 1, col => 1) };
            my $name = $comp->{name};
            my ($guard) = (defined $comp->{auth} ? 'auth' : (), @{ $comp->{permissions} // [] } ? 'permission' : (),
                defined $comp->{rate_limit} ? 'rate_limit' : ());
            if ($routed{$path}{$name}) {
                $fail->("$guard(...) on $name would be lost: $last{$name} has a component of the same name. Rename one of them")
                    if $guard && $last{$name} ne $path;
            } elsif (defined $comp->{rate_limit}) {
                $fail->("rate_limit(...) has no effect on the component $name: put it on the page, endpoint or server function");
            }
            $fail->("admin(ability => ...) has no effect on the component $name: use auth(...) or permission(...)")
                if ref($comp->{admin}) eq 'HASH' && defined $comp->{admin}{ability};
        }
    }
    $self->_check_same_addresses($files);
    $self->_check_extern_calls($files);
    return 1;
}

# Two layouts of a folder, two "not found" pages and two page files of one address (about.lynp and about.lpl, or
# about.lynp and about/index.lynp): one of them would never show. A compile error that names both.
sub _check_same_addresses ($self, $files) {
    my $pages_dir = $self->_pages_dir // return;
    my %seen;
    for my $path (sort keys %$files) {
        my $rel = File::Spec->abs2rel($path, $pages_dir);
        next if $rel =~ /\A\.\./ || !@{ $files->{$path}{components} // [] };
        my $name = Lyn::SourceFile->name($path);
        my $what;
        if    ($name eq 'layout')    { $what = 'the layout of ' . (dirname($rel) eq '.' ? 'the pages folder' : dirname($rel)) }
        elsif ($name eq 'not_found') { $what = 'the page for addresses that lead nowhere' }
        elsif (!grep { defined $_->{route} } @{ $files->{$path}{components} }) { $what = 'the page at ' . _page_url($rel) }
        else                         { next }
        # (users/[id].lynp and users/[name].lynp have the same addresses)
        my $key = $what =~ s/:\w+/:/gr =~ s/\*\w+/*/gr;
        if (my $first = $seen{$key}) {
            die Lyn::CompileError->new("$first is $what already: keep one of the two files", file => $path, line => 1, col => 1);
        }
        $seen{$key} = $path;
    }
    return;
}

# Components and server functions are known by their name in the whole app: of two with one name, the one of the file
# loaded last would replace the other, with its guards (a permission() on one, none on the other). A compile error.
# Endpoints (route()) are known by their URL, and `_name` subs stay in their file: those may share a name.
sub _check_same_names ($self, $files) {
    my %seen;    # kind\0name => [file, line]
    for my $path (sort keys %$files) {
        my $compiled = $files->{$path};
        my @named = (
            (map { [ "<$_->{name}>", $_ ] } @{ $compiled->{components} // [] }),
            (map { [ "$_->{name}()", $_ ] }
                grep { !defined $_->{route} && !Lyn::Runtime::ServerRegistry->is_private_name($_->{name}) }
                @{ $compiled->{functions} // [] }),
        );
        for my $item (@named) {
            my ($what, $decl) = @$item;
            if (my $first = $seen{$what}) {
                my $kind = $what =~ /\A</ ? 'component' : 'server function';
                die Lyn::CompileError->new("$what is also defined at $first->[0]:$first->[1]. A $kind is known by its name in "
                    . 'the whole app, so one would replace the other (and its guards). Give one of them another name'
                    . ($kind eq 'server function' ? ', or make it private with a leading _' : ''),
                    file => $path, line => $decl->{line} // 1, col => 1);
            }
            $seen{$what} = [ $path, $decl->{line} // 1 ];
        }
    }
    return 1;
}

# The browser calls a function that isn't in its file as a server function of another .lynp file
# (Lyn::Compiler::PerlToJs::extern_calls): one of the app's files must have it, else it is a compile error there.
sub _check_extern_calls ($self, $files) {
    my (%callable, %endpoint);
    for my $compiled (values %$files) {
        for my $fn (@{ $compiled->{functions} // [] }) {
            next if Lyn::Runtime::ServerRegistry->is_private_name($fn->{name});
            (defined $fn->{route} ? $endpoint{ $fn->{name} } : $callable{ $fn->{name} }) = 1;
        }
    }
    for my $path (sort keys %$files) {
        my $calls = $files->{$path}{extern_calls} // {};
        for my $name (sort keys %$calls) {
            next if $callable{$name};
            my $why = $endpoint{$name}
                ? "$name() is an endpoint (route(...)), which the browser reaches by its URL: use call(), or a server function"
                : "$name() is not defined: it is not a sub of this .lynp file, nor a server function of another one, nor a "
                    . 'builtin of docs/browser-stdlib.md';
            die Lyn::CompileError->new("in browser code, $why", file => $path, line => $calls->{$name} // 1, col => 1);
        }
    }
    return 1;
}

# The layouts around a page file, outermost first ($files: path => { compiled => { components } }, the loaded files
# unless given)
sub _layouts_for_file ($self, $file, $files = $self->{files}) {
    my $pages_dir = $self->_pages_dir // return [];
    my $dir = File::Spec->canonpath(dirname($file));
    my @layouts;

    # Walk from pages_dir down to file's dir collecting any layout file
    my $rel = File::Spec->abs2rel($dir, $pages_dir);
    my @segs = ($rel eq '.' || $rel =~ /\A\.\./) ? () : File::Spec->splitdir($rel);

    my $cur = $pages_dir;
    for my $step ('', @segs) {
        $cur = length($step) ? File::Spec->catdir($cur, $step) : $pages_dir;
        for my $lf (grep { exists $files->{$_} } map { File::Spec->canonpath(File::Spec->catfile($cur, "layout.$_")) } Lyn::SourceFile->extensions) {
            my $comps = $files->{$lf}{compiled}{components};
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
                $params{ $r->{params}[$i] } = Lyn::Http::Request::_utf8(${$idx});
            }
            return ($r, \%params);
        }
    }
    return (undef, {});
}

# The route a page component is served on, or undef
sub page_route ($self, $comp) {
    my ($route) = grep { defined($_) && $_->{comp} eq $comp } @{ $self->{page_routes} }, $self->{not_found};
    return $route;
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
                $params{ $ep->{params}[$i] } = Lyn::Http::Request::_utf8(${$idx});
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

    $ctx->{page} = $route->{comp};    # live() grants stay tied to it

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
    # Each file's functions and each component in a script of its own: one that fails does not stop the others
    my (@bfn_js, @reg_js);
    my %seen_bfn;
    for my $cname (@{ $ctx->used_components }) {
        my $c = $self->{components}{$cname};
        next unless $c;
        if (length($c->{browser_fn}) && !$seen_bfn{$c->{file}}++) {
            push @bfn_js, $c->{browser_fn};
        }
        push @reg_js, $c->{js} if length($c->{js} // '');
    }
    my $comp_js = [ @bfn_js, @reg_js ];
    my $dev = defined($opts{dev}) ? ($opts{dev} ? 1 : 0) : ($self->{config}->dev ? 1 : 0);
    $dev = 0 if Lyn::Env->is_production;
    return Lyn::Runtime::BrowserRuntime->runtime_tags(
        modules     => $ctx->used_modules,
        used_pl     => $ctx->used_pl,
        comp_js     => $comp_js,
        dev         => $dev,
        spa         => defined($opts{spa}) ? $opts{spa} : ($self->{config}->navigation eq 'spa' ? 1 : 0),
        has_islands => $ctx->has_islands,
        state_html  => $ctx->render_state_scripts,
    );
}

# Why pages are sent without the visitor's permissions: every page would say the same while the database is down
sub _say_once_a_minute ($err) {
    state $said = 0;
    my $now = time;
    return if abs($now - $said) < 60;
    $said = $now;
    require Lyn::Dev::ErrorPage;
    Lyn::Dev::ErrorPage->log("pages are sent without the visitor's permissions, which can't be read", $err);
    return;
}

sub _inject_document_head_and_scripts ($self, $html, $ctx, $page_snap, $layouts) {
    my $is_full_doc = ($html =~ /<html\b/i) ? 1 : 0;
    my $spa = ($self->{config}->navigation eq 'spa') ? 1 : 0;
    my $dev = ($self->{config}->dev && !Lyn::Env->is_production) ? 1 : 0;

    my @metas;
    push @metas, qq{<meta name="lyn-version" content="} . $self->{last_version} . qq{">};
    push @metas, qq{<meta name="lyn-navigation" content="spa">} if $spa;
    push @metas, qq{<meta name="lyn-rpc" content="} . $self->{config}->rpc_path . qq{">};
    push @metas, qq{<meta name="lyn-hmr" content="/_lyn/hmr">} if $dev;
    if (@$layouts) {
        push @metas, qq{<meta name="lyn-layouts" content="} . join(',', @$layouts) . qq{">};
    }
    # Only the browser code of a page that asks for a permission reads the list: others don't look for the roles.
    # (Such a page doesn't fail with the database: its browser code then has no permission)
    my $eff = eval { (grep { $_ eq 'is_allowed' } @{ $ctx->used_pl }) ? Lyn::Permissions::effective_permissions($ctx->user) : 0 };
    if (!defined $eff) {
        _say_once_a_minute($@);
        $eff = [];
    }
    if ($eff) {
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
    my ($count, %kept) = (0);
    for my $path (sort keys %{ $self->{files} }) {
        my $c = $self->{files}{$path}{compiled};
        my $out_pm = File::Spec->catfile($dir, "$c->{package}.pm");
        $out_pm =~ s/::/_/g;
        open my $fh, '>:encoding(UTF-8)', $out_pm or die "Cannot write $out_pm: $!";
        print $fh $c->{perl_code};
        close $fh;
        $count++;
        $kept{$out_pm} = 1;
    }
    # (what the last run wrote for a file that is gone, renamed or changed since)
    opendir my $dh, $dir or return $count;
    for my $old (map { File::Spec->catfile($dir, $_) } grep { /\ALyn_Compiled_M_[0-9]+_[0-9a-f]+\.pm\z/ } readdir $dh) {
        unlink $old unless $kept{$old};
    }
    return $count;
}

# The component graph Lyn Studio draws: components, props, what renders what, pages, layouts and contexts
# (see Lyn::Project::Graph)
sub graph ($self) {
    require Lyn::Project::Graph;
    return Lyn::Project::Graph->build($self);
}

# What `lynp clear` does. Dies, with nothing deleted, when the cache folder holds something of the app; also when something
# in it can't be deleted.
sub clear_cache ($self) {
    require Lyn::Project::CacheFolder;
    Lyn::Project::CacheFolder->clear($self->{config});
    return 1;
}

sub check_all ($self) {
    my $paths = $self->_discover_files;
    my @diags;
    my %files;
    my $config = $self->{config};
    my $json   = File::Spec->catfile($config->root, 'lyn.json');
    push @diags, { file => $json, line => $_->{line} // 1, col => 1, severity => 'error', message => $_->{message} } for @{ $config->problems };
    push @diags, { file => $json, line => 1, col => 1, severity => 'error', message => $config->fatal }
        if defined($config->fatal) && !grep { $_->{message} eq $config->fatal } @diags;
    # What the app loads before its pages: app/ and lib/ on @INC, then app/boot.pl
    $self->_use_app_lib;
    if (!eval { $self->_run_bootstrap; 1 }) {
        push @diags, { file => $config->bootstrap, line => _error_line("$@", $config->bootstrap) // 1,
            col => 1, severity => 'error', message => "$@" =~ s/\s+\z//r };
    }
    # (the last round checks the files together)
    for my $path (@$paths, undef) {
        eval {
            return $self->_check_component_guards(\%files) unless defined $path;
            my $compiled = $files{$path} = Lyn::Compiler::FileCompiler->compile_file($path);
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
                    # (the message without the file:line:col the report puts in front of it)
                    message  => $err->can('raw_message') ? $err->raw_message : $err->message,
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
        checked     => $paths,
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
