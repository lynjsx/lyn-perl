package Lyn::Compiler::Analyzer;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Errors;
use Lyn::Compiler::JsxParser;

my %SERVER_ONLY_TOKENS = map { $_ => 1 } qw(
    open close sysopen unlink rename mkdir rmdir opendir readdir glob system exec
    qx backticks DBI DBD File IO LWP HTTP Net Socket POSIX Time::Local gmtime localtime
    ENV STDIN STDOUT STDERR
    Db Cache Queue Schedule Storage Mail Auth Events Service Env
    env dispatch_job job_progress emit_event live_notify
);

my %BAD_ARGS = (
    route      => "route takes a path and methods: route('/api/items', methods => ['POST'])",
    auth       => "auth takes nothing, or one ability written as a string: auth('admin')",
    permission => "permission(...) takes one key written as a string, then options: permission('tasks.edit', label => 'Edit')",
    rate_limit => 'rate_limit takes numbers: rate_limit(max => 20, per => 60)',
    admin      => "admin(...): the guard is called ability and is written as a string: admin(ability => 'ops')",
);

sub new ($class, $source, %opts) {
    return bless {
        raw  => $source // '',
        file => $opts{file} // '<eval>',
    }, $class;
}

sub analyze ($self) {
    my $parsed = Lyn::Compiler::JsxParser->new($self->{raw}, file => $self->{file})->parse;
    my $src = $parsed->{perl_source};
    my $jsx = $parsed->{nodes};
    $self->{perl_src} = $src;
    $self->{jsx}      = $jsx;

    my (@components, @functions, @top_level);
    my ($pending_route, $pending_auth, $pending_rate, $pending_admin, $pending_doc);
    my @pending_perms;

    my $pos = 0;
    my $len = length($src);

    # An annotation that can't be read, or that no sub follows, is an error: dropping `auth('admin')` would publish
    # what it protects without a word.
    my $fail = sub ($msg, $at = $pos) {
        die Lyn::CompileError->new($msg, file => $self->{file}, line => 1 + (() = substr($src, 0, $at) =~ /\n/g), col => 1);
    };
    my $need_sub = sub () {
        my ($kw) = (defined $pending_auth ? 'auth' : (), @pending_perms ? 'permission' : (), defined $pending_route ? 'route' : (),
            defined $pending_rate ? 'rate_limit' : (), defined $pending_admin ? 'admin' : ());
        $fail->("$kw(...) must stand directly above the sub it is for, with only other annotations and comments between") if $kw;
    };

    while ($pos < $len) {
        # Skip whitespace and capture doc comments / `# @[Admin(...)]` / `# @[Permission(...)]`
        if (substr($src, $pos) =~ /\A([ \t\r\n]+)/) {
            my $ws = $1;
            $pos += length($ws);
            # A blank line clears any uncommitted doc comment above
            if ($ws =~ /\n[ \t]*\n/ && !defined($pending_route) && !defined($pending_auth) && !defined($pending_rate) && !defined($pending_admin) && !@pending_perms) {
                $pending_doc = undef;
            }
            next;
        }
        if (substr($src, $pos) =~ /\A(#[^\n]*)/) {
            my $cmt = $1;
            $pos += length($cmt);
            if ($cmt =~ /\A#\s*\@\[Permission\((.*)\)\]\s*\z/i) {
                my $p = _parse_annotation('permission', "permission($1);") // $fail->($BAD_ARGS{permission}, $pos - length($cmt));
                push @pending_perms, $p;
            } elsif ($cmt =~ /\A#\s*\@\[Admin\((.*)\)\]\s*\z/i) {
                $pending_admin = _parse_annotation('admin', "admin($1);") // $fail->($BAD_ARGS{admin}, $pos - length($cmt));
            } elsif ($cmt =~ /\A#\s*\@\[(auth|permission|admin|route|rate_?limit)\b/i) {
                my $kw = lc($1) =~ s/ratelimit/rate_limit/r;
                $fail->("This comment is not read as an annotation; write $kw(...); above the sub", $pos - length($cmt));
            } elsif ($cmt =~ /\A#\s*\@\s*\[\s*([A-Za-z_]+)\s*\(/) {
                $fail->("Unknown annotation \@[$1(...)]: there are \@[Permission(...)] and \@[Admin(...)]", $pos - length($cmt));
            } elsif (!defined($pending_doc)) {
                my $txt = $cmt;
                $txt =~ s/\A#+\s*//;
                $txt =~ s/\s+\z//;
                $pending_doc = $txt if length($txt) && $txt !~ /\A[-=*_]{3,}\z/;
            }
            next;
        }

        my $line = 1 + (() = substr($src, 0, $pos) =~ /\n/g);
        my $rest = substr($src, $pos);

        # POD: not part of the next statement, which may be an annotation
        if ($rest =~ /\A=[A-Za-z]/ && ($pos == 0 || substr($src, $pos - 1, 1) eq "\n")) {
            $pos = $rest =~ /^=cut\b[^\n]*(?:\n|\z)/m ? $pos + $+[0] : $len;
            next;
        }

        # Top-level annotations right above `sub`: route(...); auth(...); rate_limit(...); admin(...); permission(...);
        if ($rest =~ /\A(route|auth|rate_limit|admin|permission)\b(?!\s*=)/) {
            my $kw = $1;
            my ($stmt, $end_pos) = _read_statement($src, $pos);
            $fail->("Write $kw(...); with parentheses and nothing after them") unless $stmt =~ /\A\w+\s*\(.*\)\s*;?\s*\z/s;
            my $ann = _parse_annotation($kw, $stmt);
            $fail->("A sub takes one auth(...): use permission(...) for further conditions") if $kw eq 'auth' && defined $pending_auth;
            $fail->($BAD_ARGS{$kw}) unless defined $ann;
            if ($kw eq 'route')           { $pending_route = $ann; }
            elsif ($kw eq 'auth')         { $pending_auth  = $ann; }
            elsif ($kw eq 'rate_limit')   { $pending_rate  = $ann; }
            elsif ($kw eq 'admin')        { $pending_admin = $ann; }
            elsif ($kw eq 'permission')   { push @pending_perms, $ann if defined $ann; }
            $pos = $end_pos;
            next;
        }

        # Top-level `sub Name(...) { ... }`
        if ($rest =~ /\Asub\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(([^)]*)\))?\s*\{/) {
            my ($name, $sig_raw) = ($1, $2 // '');
            my $has_sig = defined($2) ? 1 : 0;
            # The body's `{` ends the match: a signature default such as `$opts = {}` has a `{` of its own
            my $brace_start = $pos + length($&) - 1;
            my $brace_end = _find_matching_brace($src, $brace_start);
            if ($brace_end < 0) {
                die Lyn::CompileError->new("Unclosed block for sub $name", file => $self->{file}, line => $line, col => 1);
            }
            my $body = substr($src, $brace_start + 1, $brace_end - $brace_start - 1);
            my $params = _parse_params($sig_raw);
            # Source line of the opening `{`: the body's first character sits on it (signatures may span lines)
            my $body_line = $line + (() = substr($src, $pos, $brace_start - $pos) =~ /\n/g);

            if ($name =~ /\A[A-Z]/) {
                my $comp = $self->_analyze_component(
                    name        => $name,
                    params      => $params,
                    body        => $body,
                    line        => $line,
                    body_line   => $body_line,
                    route       => $pending_route,
                    auth        => $pending_auth,
                    rate_limit  => $pending_rate,
                    admin       => $pending_admin,
                    permissions => [@pending_perms],
                    doc         => $pending_doc // '',
                );
                push @components, $comp;
            } else {
                push @functions, {
                    name                 => $name,
                    params               => $params,
                    has_signature        => $has_sig,
                    body                 => $body,
                    line                 => $line,
                    body_line            => $body_line,
                    route                => $pending_route,
                    auth                 => $pending_auth,
                    rate_limit           => $pending_rate,
                    admin                => $pending_admin,
                    permissions          => [@pending_perms],
                    doc                  => $pending_doc // '',
                    called_from_handlers => 0,
                    can_run_in_browser   => 0,
                };
            }

            ($pending_route, $pending_auth, $pending_rate, $pending_admin, $pending_doc) = (undef, undef, undef, undef, undef);
            @pending_perms = ();
            $pos = $brace_end + 1;
            next;
        }

        # Other top-level statement (`use ...;`, `our ...;`, etc.)
        $need_sub->();
        ($pending_route, $pending_auth, $pending_rate, $pending_admin, $pending_doc) = (undef, undef, undef, undef, undef);
        @pending_perms = ();
        my ($stmt, $end_pos) = _read_statement($src, $pos);
        push @top_level, { code => $stmt, line => $line } if $stmt =~ /\S/;
        $pos = $end_pos > $pos ? $end_pos : $pos + 1;
    }

    $need_sub->();

    my %fn_by_name = map { $_->{name} => $_ } @functions;
    for my $fn (@functions) {
        $fn->{can_run_in_browser} = (
            !defined($fn->{route})
            && !defined($fn->{auth})
            && !defined($fn->{admin})
            && !defined($fn->{rate_limit})
            && !@{ $fn->{permissions} // [] }
            && _pure_browser_fn($fn->{body})
        ) ? 1 : 0;
    }

    # A `_name` sub can't be called from outside, so a guard on it would never run
    for my $fn (grep { $_->{name} =~ /\A_/ && !defined($_->{route}) && !defined($_->{admin}) } @functions) {
        my ($kw) = (defined $fn->{auth} ? 'auth' : (), @{ $fn->{permissions} } ? 'permission' : (), defined $fn->{rate_limit} ? 'rate_limit' : ()) or next;
        die Lyn::CompileError->new("$kw(...) never runs on $fn->{name}: only your own code can call it, and guards check calls from outside",
            file => $self->{file}, line => $fn->{line}, col => 1);
    }

    # `auth('admin');` as a statement inside a sub guards nothing (Lyn::Runtime::Helpers dies when it runs)
    for my $sub (@functions, @components) {
        my @at;
        my $stmts = _split_top_statements($sub->{body}, \@at);
        for my $i (0 .. $#$stmts) {
            my ($kw) = $stmts->[$i] =~ /\A(route|auth|rate_limit|permission|admin)\s*\(/ or next;
            next if $fn_by_name{$kw};
            my $before = substr($sub->{body}, 0, $at[$i]);
            die Lyn::CompileError->new("$kw(...) has no effect inside $sub->{name}: move it directly above the sub",
                file => $self->{file}, line => $sub->{body_line} + (() = $before =~ /\n/g), col => 1);
        }
    }

    # Prop-derived locals are only browser-computable when they call no server-side function
    for my $comp (@components) {
        $comp->{derived_vars} = [ grep {
            my $dv = $_;
            !$dv->{from_props} || !grep {
                my $f = $fn_by_name{$_};
                $f && !$f->{can_run_in_browser};
            } ($dv->{expr_code} =~ /\b([a-z_][A-Za-z0-9_]*)\s*\(/g)
        } @{ $comp->{derived_vars} } ];
    }

    # Mark lowercase functions called inside handlers / call() callbacks / live() initializers as Server RPCs
    for my $comp (@components) {
        $self->_mark_server_calls($comp, \%fn_by_name);
    }

    return {
        file           => $self->{file},
        raw_source     => $self->{raw},
        perl_source    => $src,
        jsx_nodes      => $jsx,
        components     => \@components,
        functions      => \@functions,
        top_level_code => join("\n", map { $_->{code} } @top_level),
        top_level      => \@top_level,
    };
}

sub _analyze_component ($self, %args) {
    my $body   = $args{body};
    my @stmt_pos;
    my $stmts  = _split_top_statements($body, \@stmt_pos);
    my $body_line = $args{body_line} // $args{line} // 1;
    my @stmt_lines = map { $body_line + (() = substr($body, 0, $_) =~ /\n/g) } @stmt_pos;

    my (@state_vars, @context_vars, @live_vars, @call_specs, @derived_vars, @local_handlers, @page_bindings);
    my %reactive;
    my %prop_names = map { $_->{name} => 1 } @{ $args{params} // [] };
    # Plain locals (`my $x = ...` that reads no state): the browser gets their value from the server, frozen, as it
    # was when the page rendered. A local that a later statement changes and that depends on state can't be followed
    # in the browser: the browser code that reads it is a compile error ($server_locals{name} says why).
    my (%plain, %server_locals, %derived_at);

    for my $si (0 .. $#$stmts) {
        my $s = $stmts->[$si];
        $s =~ s/^\s+|\s+$//g;
        next unless length($s);

        # A statement that changes an earlier local (`$acc += $_ for @{$items};`, `$x =~ s/a/b/;`, `push @$list, ...`)
        if ($s !~ /\Amy\b/) {
            for my $vn (grep { $plain{$_} || $derived_at{$_} } _changed_vars($s)) {
                my $line = $stmt_lines[$si];
                if ($derived_at{$vn} || _reads_any_var($s, \%reactive) || $s =~ /\bPage->path\b/) {
                    $server_locals{$vn} //= "it is changed after its my, on line $line, from state; the browser "
                        . "can't follow that: compute it in its my (my \$$vn = ...; with sum(), map, grep or join), or in a sub";
                    $reactive{$vn} = 1;
                    delete $plain{$vn};
                    @derived_vars = grep { $_->{name} ne $vn } @derived_vars;
                }
            }
        }

        # 1. `my ($data, $status, $err, $loading, $run, $progress, $err_data, $code) = call(...);`
        if ($s =~ /\Amy\s*\(([^)]+)\)\s*=\s*call\s*\((.*)\)\s*;?\z/s) {
            my ($lhs, $call_args) = ($1, $2);
            my $spec = _parse_call_spec($lhs, $call_args, $self->{file}, $args{line});
            push @call_specs, $spec;
            for my $v (values %{ $spec->{vars} }) {
                $reactive{$v} = 1 if defined $v;
            }
            next;
        }

        # 2. `my $x = state(...);`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*state\s*\((.*)\)\s*;?\z/s) {
            my ($vname, $init) = ($1, $2);
            $init =~ s/^\s+|\s+$//g;
            $init = 'undef' unless length($init);
            push @state_vars, { name => $vname, init_code => $init };
            $reactive{$vname} = 1;
            next;
        }

        # 3. `my $x = context('key', default);`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*context\s*\((.*)\)\s*;?\z/s) {
            my ($vname, $raw_args) = ($1, $2);
            my @parts = _split_args($raw_args);
            die Lyn::CompileError->new("context() requires a key", file => $self->{file}, line => $args{line}, col => 1)
                unless @parts;
            push @context_vars, {
                name         => $vname,
                key_code     => $parts[0],
                default_code => $parts[1] // 'undef',
            };
            $reactive{$vname} = 1;
            next;
        }

        # 4. `my $x = live('chan', expr);` or `my $x = live(list_tasks());`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*live\s*\((.*)\)\s*;?\z/s) {
            my ($vname, $raw_args) = ($1, $2);
            my @parts = _split_args($raw_args);
            die Lyn::CompileError->new("live() requires at least 1 argument", file => $self->{file}, line => $args{line}, col => 1)
                unless @parts;
            if (@parts >= 2) {
                push @live_vars, { name => $vname, channel_code => $parts[0], init_code => $parts[1] };
            } else {
                push @live_vars, { name => $vname, channel_code => undef, init_code => $parts[0] };
            }
            $reactive{$vname} = 1;
            next;
        }

        # 5. Local handler closure: `my $inc = sub ($e) { ... };` or `my $inc = sub { ... };`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(sub\s*(?:\([^)]*\))?\s*\{.*\})\s*;?\z/s) {
            push @local_handlers, { name => $1, code => $2 };
            next;
        }

        # 6. Derived reactive local: `my $double = $count * 2;` (computed again in the browser); any other local is
        # plain (its value is sent)
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*(?:=\s*(.+?))?\s*;?\z/s) {
            my ($vname, $expr) = ($1, $2 // 'undef');
            delete $server_locals{$vname};
            if (_reads_any_var($expr, \%reactive) || $expr =~ /\bPage->path\b/) {
                @derived_vars = grep { $_->{name} ne $vname } @derived_vars;
                push @derived_vars, { name => $vname, expr_code => $expr };
                $reactive{$vname} = 1;
                $derived_at{$vname} = 1;
                delete $plain{$vname};
            } else {
                delete $reactive{$vname};
                delete $derived_at{$vname};
                @derived_vars = grep { $_->{name} ne $vname } @derived_vars;
                $plain{$vname} = 1;
            }
            next;
        }

        # 7. Reactive `Page->title(...)`, `Page->head(...)`, `Page->redirect(...)`
        if ($s =~ /\APage->(title|head|redirect)\s*\((.*)\)\s*;?\z/s) {
            my ($kind, $expr) = ($1, $2);
            if (_reads_any_var($expr, \%reactive) || $expr =~ /\bPage->path\b/) {
                my $external;
                ($expr, $external) = _redirect_args($expr) if $kind eq 'redirect';
                push @page_bindings, { kind => $kind, expr_code => $expr, external_code => $external };
            }
            next;
        }
    }

    my $uses_page_path = ($body =~ /\bPage->path\b/) ? 1 : 0;
    my $has_events     = $self->_body_has_events($body);
    my $uses_nav       = ($uses_page_path || $body =~ /\bnavigate\s*\(/) ? 1 : 0;

    my $is_interactive = (@state_vars || @context_vars || @live_vars || @call_specs
                          || @page_bindings || $has_events || $uses_page_path) ? 1 : 0;

    return {
        name           => $args{name},
        params         => $args{params},
        body           => $body,
        stmts          => $stmts,
        stmt_lines     => \@stmt_lines,
        line           => $args{line},
        body_line      => $body_line,
        state_vars     => \@state_vars,
        context_vars   => \@context_vars,
        live_vars      => \@live_vars,
        call_specs     => \@call_specs,
        derived_vars   => \@derived_vars,
        server_locals  => \%server_locals,
        plain_locals   => [ sort keys %plain ],
        local_handlers => \@local_handlers,
        page_bindings  => \@page_bindings,
        uses_page_path => $uses_page_path,
        is_interactive => $is_interactive,
        uses_blocks    => 0,
        uses_server    => 0,
        uses_nav       => $uses_nav,
        route          => $args{route},
        auth           => $args{auth},
        rate_limit     => $args{rate_limit},
        admin          => $args{admin},
        permissions    => $args{permissions} // [],
        doc            => $args{doc}         // '',
    };
}

sub _body_has_events ($self, $code) {
    while ($code =~ /__lyn_jsx__\((\d+)\)/g) {
        return 1 if $self->_jsx_has_events($self->{jsx}[$1]);
    }
    return 0;
}

sub _jsx_has_events ($self, $node) {
    return 0 unless ref($node) eq 'HASH';
    if ($node->{type} eq 'element' || $node->{type} eq 'component') {
        for my $a (@{ $node->{attrs} }) {
            return 1 if $a->{name} =~ /\Aon[A-Z]/;
        }
        for my $c (@{ $node->{children} }) {
            return 1 if $self->_jsx_has_events($c);
        }
    } elsif ($node->{type} eq 'fragment') {
        for my $c (@{ $node->{children} }) {
            return 1 if $self->_jsx_has_events($c);
        }
    } elsif ($node->{type} eq 'expr') {
        return $self->_body_has_events($node->{code});
    }
    return 0;
}

sub _mark_server_calls ($self, $comp, $fn_by_name) {
    my $scan_code = sub ($code) {
        while ($code =~ /\b([a-z_][A-Za-z0-9_]*)\s*\(/g) {
            my $fname = $1;
            if (exists $fn_by_name->{$fname}) {
                $fn_by_name->{$fname}{called_from_handlers} = 1;
                $comp->{uses_server} = 1;
            }
        }
    };

    $scan_code->($_->{code})      for @{ $comp->{local_handlers} };
    $scan_code->($_->{target})    for grep { $_->{is_callback} } @{ $comp->{call_specs} };
    $scan_code->($_->{init_code}) for @{ $comp->{live_vars} };

    my $walk_jsx;
    $walk_jsx = sub ($node) {
        return unless ref($node) eq 'HASH';
        if ($node->{type} eq 'element' || $node->{type} eq 'component') {
            for my $a (@{ $node->{attrs} }) {
                $scan_code->($a->{value}) if $a->{name} =~ /\Aon[A-Z]/ && $a->{kind} eq 'expr';
            }
            $walk_jsx->($_) for @{ $node->{children} };
        } elsif ($node->{type} eq 'fragment') {
            $walk_jsx->($_) for @{ $node->{children} };
        } elsif ($node->{type} eq 'expr') {
            while ($node->{code} =~ /__lyn_jsx__\((\d+)\)/g) {
                $walk_jsx->($self->{jsx}[$1]);
            }
        }
    };

    while ($comp->{body} =~ /__lyn_jsx__\((\d+)\)/g) {
        $walk_jsx->($self->{jsx}[$1]);
    }
}

sub _pure_browser_fn ($body) {
    # Words inside plain string literals ('open', "closed", status => ...) are data, not calls. Strings that could
    # interpolate code ("@{[ ... ]}", "$x") are kept, so they still count.
    $body =~ s/'(?:[^'\\]|\\.)*'/''/gs;
    $body =~ s/"(?:[^"\\\$\@]|\\[^\$\@])*"/""/gs;
    $body =~ s/\b[A-Za-z_][A-Za-z0-9_]*(?=\s*=>)/k/g;
    for my $tok (keys %SERVER_ONLY_TOKENS) {
        return 0 if $body =~ /\b\Q$tok\E\b/;
    }
    return 0 if $body =~ /\b[A-Z][A-Za-z0-9_]*::/;
    return 0 if $body =~ /\$\^[A-Z]/;
    return 1;
}

sub _parse_call_spec ($lhs, $args_raw, $file, $line) {
    # (errorData and code are named as runtime/call.js names them)
    my @slots = qw(data status error loading run progress errorData code);
    my %vars;
    my @names = map { s/^\s+|\s+$//gr } split /,/, $lhs;
    for (my $i = 0; $i < @names && $i < @slots; $i++) {
        if ($names[$i] =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)\z/) {
            my $vn = $1;
            $vars{ $slots[$i] } = $vn unless $vn =~ /\A_/;
        }
    }

    my @parts = _split_args($args_raw);
    die Lyn::CompileError->new("call() requires a URL or sub target", file => $file, line => $line, col => 1)
        unless @parts;

    my $target = shift @parts;
    my %options;
    for (my $i = 0; $i < @parts; $i++) {
        if ($parts[$i] =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*=>\s*(.+)\z/s) {
            $options{$1} = $2;
        } elsif ($i + 1 < @parts && $parts[$i] =~ /\A['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?\z/) {
            $options{$1} = $parts[++$i];
        }
    }

    my $is_cb = ($target =~ /\Asub\b/) ? 1 : 0;
    return {
        vars        => \%vars,
        target      => $target,
        options     => \%options,
        is_callback => $is_cb,
    };
}

# A string written out in the annotation: it is read without running the file, so a constant or a variable would
# be taken for its own name
sub _quoted ($s) { return defined($s) && $s =~ /\A\s*(?:'(?:[^'\\\$]|\\.)*'|"(?:[^"\\\$\@]|\\.)*")\s*\z/s ? _unquote($s) : undef }

# The parsed annotation, or undef when its arguments can't be read as written ($BAD_ARGS): leaving one out could
# make the guard weaker than it looks
sub _parse_annotation ($kw, $stmt) {
    my ($inner) = $stmt =~ /\A\w+\s*\((.*)\)\s*;?\z/s;
    $inner //= '';
    my @parts = _split_args($inner);

    if ($kw eq 'route') {
        my $path = _unquote($parts[0] // '/');
        my @methods = ('GET');
        for (my $i = 1; $i < @parts; $i++) {
            return undef unless $parts[$i] =~ /\A['"]?methods?['"]?\s*=>/;
            if ($parts[$i] =~ /\A['"]?methods?['"]?\s*=>\s*(.+)\z/s) {
                my $v = $1;
                if ($v =~ /\A\[(.*)\]\z/s) {
                    @methods = map { uc(_unquote($_)) } _split_args($1);
                } else {
                    @methods = (uc(_unquote($v)));
                }
            }
        }
        return { path => $path, methods => \@methods };
    }
    if ($kw eq 'auth') {
        return { ability => undef } unless @parts;
        my $ability = @parts == 1 ? _quoted($parts[0]) : undef;
        return defined($ability) && $ability =~ /\S/ ? { ability => $ability } : undef;
    }
    if ($kw eq 'rate_limit') {
        my ($max, $per) = (60, 60);
        for my $p (@parts) {
            # Anything else would quietly mean the default limit
            if    ($p =~ /\A['"]?max['"]?\s*=>\s*(\d[\d_]*)\s*\z/)                   { $max = $1 =~ tr/_//dr }
            elsif ($p =~ /\A['"]?(?:per|decay_seconds)['"]?\s*=>\s*(\d[\d_]*)\s*\z/) { $per = $1 =~ tr/_//dr }
            else                                                                      { return undef }
        }
        ($max, $per) = (int($max), int($per));
        return { max => $max, per => $per };
    }
    if ($kw eq 'admin') {
        my %opts;
        for (my $i = 0; $i < @parts; $i++) {
            if ($parts[$i] =~ /\A['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?\s*=>\s*(.+)\z/s) {
                $opts{$1} = _parse_perl_literal($2);
            } elsif ($parts[$i] =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)\z/s) {
                $opts{$1} = _parse_perl_literal($2);
            } elsif ($i + 1 < @parts && $parts[$i] =~ /\A['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?\z/) {
                $opts{$1} = _parse_perl_literal($parts[++$i]);
            }
        }
        # `ability` guards the item: written as a string, and under that name
        return undef if grep { $_ ne 'ability' && /\A(?:abil|auth|perm|role|guard|can)/i } keys %opts;
        my ($ability) = map { /\A['"]?ability['"]?\s*(?:=>|:)\s*(.+)\z/s ? $1 : () } @parts;
        return undef if exists($opts{ability}) && !(defined($ability) && (_quoted($ability) // '') =~ /\S/);
        return \%opts;
    }
    if ($kw eq 'permission') {
        return undef unless @parts;
        my %opts = (
            key         => '',
            label       => '',
            group       => '',
            category    => '',
            description => '',
            fallback    => '',
            enforce     => 1,
        );
        my $first = $parts[0];
        my $start = 0;
        if ($first !~ /\A['"]?[A-Za-z_][A-Za-z0-9_]*['"]?\s*(?:=>|:)/) {
            $opts{key} = _quoted($first) // return undef;
            $start = 1;
        }
        for (my $i = $start; $i < @parts; $i++) {
            if ($parts[$i] =~ /\A['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?\s*=>\s*(.+)\z/s) {
                $opts{$1} = _parse_perl_literal($2);
            } elsif ($parts[$i] =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)\z/s) {
                $opts{$1} = _parse_perl_literal($2);
            } elsif ($i + 1 < @parts && $parts[$i] =~ /\A['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?\z/) {
                $opts{$1} = _parse_perl_literal($parts[++$i]);
            }
        }
        return undef if grep { /\A(?:abil|auth|perm|role|guard|can)/i } keys %opts;    # another condition: not checked
        return undef if ($opts{enforce} // '') !~ /\A[01]\z/ || ref $opts{key};
        # ("extra" arguments, such as a second key, would not be checked)
        for (my $i = $start; $i < @parts; $i++) {
            if    ($parts[$i] =~ /\A['"]?[A-Za-z_]\w*['"]?\s*(?:=>|:)/)                  { next }
            elsif ($i + 1 < @parts && $parts[$i] =~ /\A['"]?[A-Za-z_]\w*['"]?\z/)         { $i++ }
            else                                                                         { return undef }
        }
        $opts{key} =~ s/^\s+|\s+$//g if defined $opts{key};
        return undef unless defined($opts{key}) && length($opts{key});
        $opts{category} = $opts{group} if !length($opts{category} // '') && length($opts{group} // '');
        return \%opts;
    }
    return undef;
}

my %ADMIN_TYPE_CONST = (
    TABLE  => 'table',
    STATS  => 'stats',
    FORM   => 'form',
    ACTION => 'action',
    LOG    => 'log',
    DETAIL => 'detail',
    CHART  => 'chart',
    IMPORT => 'import',
    CUSTOM => 'custom',
);

sub _parse_perl_literal ($raw) {
    return undef unless defined $raw;
    my $s = "$raw";
    $s =~ s/^\s+|\s+$//g;
    return undef if $s eq '' || $s eq 'undef' || $s eq 'null';
    return 1 if $s eq 'true' || $s eq 'JSON::PP::true';
    return 0 if $s eq 'false' || $s eq 'JSON::PP::false';
    if ($s =~ /\A(?:Lyn::)?Admin(?:::|->)([A-Z]+)\z/ && exists $ADMIN_TYPE_CONST{$1}) {
        return $ADMIN_TYPE_CONST{$1};
    }
    if ($s =~ /\A-?\d+\z/) {
        return int($s);
    }
    if ($s =~ /\A-?\d+\.\d+\z/) {
        return $s + 0;
    }
    if ($s =~ /\A'(.*)'\z/s) {
        my $inner = $1;
        $inner =~ s/\\'/'/g;
        $inner =~ s/\\\\/\\/g;
        return $inner;
    }
    if ($s =~ /\A"(.*)"\z/s) {
        my $inner = $1;
        $inner =~ s/\\n/\n/g;
        $inner =~ s/\\t/\t/g;
        $inner =~ s/\\r/\r/g;
        $inner =~ s/\\"/"/g;
        $inner =~ s/\\\\/\\/g;
        return $inner;
    }
    if ($s =~ /\A\[(.*)\]\z/s) {
        my $inner = $1;
        return [ map { _parse_perl_literal($_) } _split_args($inner) ];
    }
    if ($s =~ /\A\{(.*)\}\z/s) {
        my $inner = $1;
        my %h;
        my @items = _split_args($inner);
        for (my $i = 0; $i < @items; $i++) {
            if ($items[$i] =~ /\A(.+?)\s*=>\s*(.+)\z/s) {
                my ($k, $v) = ($1, $2);
                $k =~ s/^\s+|\s+$//g;
                $k = _unquote($k);
                $h{$k} = _parse_perl_literal($v);
            } elsif ($i + 1 < @items) {
                my $k = _unquote($items[$i]);
                $h{$k} = _parse_perl_literal($items[++$i]);
            }
        }
        return \%h;
    }
    return _unquote($s);
}

sub _parse_params ($raw) {
    $raw =~ s/^\s+|\s+$//g;
    return [] unless length($raw);
    my @out;
    for my $part (_split_args($raw)) {
        if ($part =~ /\A([\$\@%])([A-Za-z_][A-Za-z0-9_]*)(?:\s*=\s*(.+))?\z/s) {
            push @out, {
                sigil   => $1,
                name    => $2,
                default => defined($3) ? $3 : undef,
                optional => defined($3) ? 1 : 0,
            };
        }
    }
    return \@out;
}

sub _unquote ($s) {
    $s //= '';
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\A(['"])(.*)\1\z/$2/s;
    return $s;
}

# The scalar variables a statement assigns or changes in place: `$x = ...`, `$x .= ...`, `$x++`, `$x =~ s///`,
# `$x->{k} = ...`, `push @{$x}, ...`, `push @$x, ...`, `my ($a, $x) = ...`
sub _changed_vars ($s) {
    my %out;
    my $tail = qr/(?:->\s*(?:\{[^{}]*\}|\[[^\[\]]*\]))*/;
    $out{$1} = 1 while $s =~ /\$([A-Za-z_]\w*)$tail\s*(?:\*\*|\/\/|\|\||&&|<<|>>|[-+*\/.x%|&^])?=(?![=~>])/g;
    $out{$1} = 1 while $s =~ /\$([A-Za-z_]\w*)$tail\s*(?:\+\+|--)/g;
    $out{$1} = 1 while $s =~ /(?:\+\+|--)\s*\$([A-Za-z_]\w*)/g;
    $out{$1} = 1 while $s =~ /\$([A-Za-z_]\w*)$tail\s*=~\s*(?:s|tr|y)\W/g;
    $out{$1} = 1 while $s =~ /\b(?:push|unshift|pop|shift|splice|delete)\s*\(?\s*\@\{?\s*\$([A-Za-z_]\w*)/g;
    $out{$1} = 1 while $s =~ /\b(?:delete)\s*\(?\s*\$([A-Za-z_]\w*)\s*->/g;
    if ($s =~ /\A\s*(?:my\s*)?\(([^()]*)\)\s*=(?!=)/) {
        $out{$1} = 1 for $1 =~ /\$([A-Za-z_]\w*)/g;
    }
    return keys %out;
}

sub _reads_any_var ($expr, $set) {
    return 0 unless %$set;
    while ($expr =~ /\$([A-Za-z_][A-Za-z0-9_]*)/g) {
        return 1 if $set->{$1};
    }
    return 0;
}

# Where a regex or quote-like literal starting at $i ends (`/re/`, `m{re}`, `s/a/b/g`, `qr(...)`, `tr/a/b/`, `q(...)`,
# `qw(...)`), or -1 when none starts there. A `/` is a regex where a term is expected (not after a variable, a number
# or a closing bracket), so `#`, `;`, `,` and brackets inside it are not read as code.
my %QL_PAIR = ('(' => ')', '[' => ']', '{' => '}', '<' => '>');
my %REGEX_AFTER_WORD = map { $_ => 1 } qw(split grep map if unless and or not return when while until x lt gt le ge eq ne cmp);
sub _quotelike_end ($src, $i) {
    my $c = substr($src, $i, 1);
    my ($kind, $at);
    if ($c eq '/') {
        return -1 if $i > 0 && substr($src, $i - 1, 1) eq '/';    # (the second / of //)
        my $before = substr($src, 0, $i);
        $before =~ s/\s+\z//;
        if ($before =~ /([A-Za-z_]\w*)\z/) {
            my $w = $1;
            return -1 unless $REGEX_AFTER_WORD{$w} && $before !~ /[\$\@%&]\Q$w\E\z|->\Q$w\E\z/;
        } elsif ($before =~ /[\w\)\]\}\$\@%]\z/) {
            return -1;
        }
        ($kind, $at) = ('m', $i);
    } elsif ($c =~ /[mqsty]/) {
        return -1 if $i > 0 && substr($src, $i - 1, 1) =~ /[\w\$\@%&:>{-]/;
        my $rest = substr($src, $i, 6);
        return -1 unless $rest =~ /\A(qr|qw|qq|q|m|s|tr|y)(\s*)([^\w\s=,;\)\]\}>])/;
        ($kind, $at) = ($1, $i + length($1) + length($2));
        return -1 if length($2) && $3 eq '#';
        return -1 if $3 eq '=' || ($3 eq '-' && substr($src, $at + 1, 1) eq '>');
    } else {
        return -1;
    }
    my $read = sub ($from) {
        my $open = substr($src, $from, 1);
        my $close = $QL_PAIR{$open} // $open;
        my ($depth, $j, $len) = (1, $from + 1, length($src));
        while ($j < $len) {
            my $d = substr($src, $j, 1);
            if ($d eq '\\') { $j += 2; next; }
            if ($open ne $close && $d eq $open) { $depth++; }
            elsif ($d eq $close) { return $j + 1 if --$depth == 0; }
            $j++;
        }
        return -1;
    };
    my $end = $read->($at);
    return -1 if $end < 0;
    if ($kind eq 's' || $kind eq 'tr' || $kind eq 'y') {
        if ($QL_PAIR{ substr($src, $at, 1) }) {
            my $j = $end;
            $j++ while $j < length($src) && substr($src, $j, 1) =~ /\s/;
            $end = $read->($j);
        } else {
            $end = $read->($end - 1);
        }
        return -1 if $end < 0;
    }
    $end++ while $end < length($src) && substr($src, $end, 1) =~ /[a-z]/;
    return $end;
}

sub _find_matching_brace ($src, $open_pos) {
    my $len = length($src);
    my $depth = 0;
    my $i = $open_pos;
    while ($i < $len) {
        my $c = substr($src, $i, 1);
        if ($c eq '#' && ($i == 0 || substr($src, $i - 1, 1) ne '$')) { # (`$#array` is no comment)
            $i++ while $i < $len && substr($src, $i, 1) ne "\n";
        } elsif ($c =~ m{[/mqsty]} && (my $qe = _quotelike_end($src, $i)) > 0) {
            $i = $qe;
            next;
        } elsif ($c eq "'" || $c eq '"') {
            my $q = $c;
            $i++;
            while ($i < $len) {
                my $cc = substr($src, $i, 1);
                if ($cc eq '\\') { $i += 2; next; }
                $i++;
                last if $cc eq $q;
            }
            next;
        } elsif ($c eq '{') {
            $depth++;
        } elsif ($c eq '}') {
            $depth--;
            return $i if $depth == 0;
        }
        $i++;
    }
    return -1;
}

sub _read_statement ($src, $start) {
    my $len = length($src);
    my ($pd, $bd, $sd) = (0, 0, 0);
    my $i = $start;
    my $compound = (substr($src, $start, 200) =~ /\A(?:(?:if|unless)\s*\(|(?:for|foreach|while|until)\b)/) ? 1 : 0;
    while ($i < $len) {
        my $c = substr($src, $i, 1);
        if ($c eq '#' && ($i == 0 || substr($src, $i - 1, 1) ne '$')) { # (`$#array` is no comment)
            $i++ while $i < $len && substr($src, $i, 1) ne "\n";
            next;
        }
        if ($c =~ m{[/mqsty]} && (my $qe = _quotelike_end($src, $i)) > 0) {
            $i = $qe;
            next;
        }
        if ($c eq "'" || $c eq '"') {
            my $q = $c;
            $i++;
            while ($i < $len) {
                my $cc = substr($src, $i, 1);
                if ($cc eq '\\') { $i += 2; next; }
                $i++;
                last if $cc eq $q;
            }
            next;
        }
        if ($c eq '(')    { $pd++; }
        elsif ($c eq ')') { $pd-- if $pd > 0; }
        elsif ($c eq '{') { $bd++; }
        elsif ($c eq '}') {
            $bd-- if $bd > 0;
            # A compound `if (...) { ... } [elsif/else ...]` statement ends at its last block, without a `;`
            if ($pd == 0 && $bd == 0 && $sd == 0 && $compound) {
                my $rest = substr($src, $i + 1);
                if ($rest !~ /\A(?:\s|#[^\n]*)*(?:elsif|else|continue)\b/) {
                    $rest =~ /\A[ \t]*;?/;
                    my $end = $i + 1 + length($&);
                    return (substr($src, $start, $end - $start), $end);
                }
            }
        }
        elsif ($c eq '[') { $sd++; }
        elsif ($c eq ']') { $sd-- if $sd > 0; }
        elsif ($c eq ';' && $pd == 0 && $bd == 0 && $sd == 0) {
            return (substr($src, $start, $i - $start + 1), $i + 1);
        }
        $i++;
    }
    return (substr($src, $start), $len);
}

# Optional $positions arrayref receives each statement's start offset within $body (parallel to the result)
sub _split_top_statements ($body, $positions = undef) {
    my @stmts;
    my $pos = 0;
    my $len = length($body);
    while ($pos < $len) {
        if (substr($body, $pos) =~ /\A([ \t\r\n]+|#[^\n]*)/) {
            $pos += length($1);
            next;
        }
        last if $pos >= $len;
        my ($stmt, $end) = _read_statement($body, $pos);
        if ($stmt =~ /\S/) {
            push @stmts, $stmt;
            push @$positions, $pos if $positions;
        }
        $pos = $end > $pos ? $end : $pos + 1;
    }
    return \@stmts;
}

# The URL of `Page->redirect($url, 302, allow_external => ...)` and the value of allow_external (undef without it)
sub _redirect_args ($args) {
    my ($url, @rest) = _split_args($args);
    my ($external) = map { /\A\s*(?:allow_external|'allow_external'|"allow_external")\s*(?:=>|,)\s*(.+)\z/s ? $1 : () } @rest;
    return ($url // '', $external);
}

sub _split_args ($raw) {
    my @out;
    my ($pd, $bd, $sd) = (0, 0, 0);
    my $buf = '';
    my $len = length($raw);
    my $i = 0;
    while ($i < $len) {
        my $c = substr($raw, $i, 1);
        if ($c eq "'" || $c eq '"') {
            my $q = $c;
            $buf .= $c;
            $i++;
            while ($i < $len) {
                my $cc = substr($raw, $i, 1);
                if ($cc eq '\\' && $i + 1 < $len) {
                    $buf .= substr($raw, $i, 2);
                    $i += 2;
                    next;
                }
                $buf .= $cc;
                $i++;
                last if $cc eq $q;
            }
            next;
        }
        if ($c =~ m{[/mqsty]} && (my $qe = _quotelike_end($raw, $i)) > 0) {
            $buf .= substr($raw, $i, $qe - $i);
            $i = $qe;
            next;
        }
        if ($c eq '(')    { $pd++; }
        elsif ($c eq ')') { $pd-- if $pd > 0; }
        elsif ($c eq '{') { $bd++; }
        elsif ($c eq '}') { $bd-- if $bd > 0; }
        elsif ($c eq '[') { $sd++; }
        elsif ($c eq ']') { $sd-- if $sd > 0; }
        elsif ($c eq ',' && $pd == 0 && $bd == 0 && $sd == 0) {
            $buf =~ s/^\s+|\s+$//g;
            push @out, $buf if length($buf);
            $buf = '';
            $i++;
            next;
        }
        $buf .= $c;
        $i++;
    }
    $buf =~ s/^\s+|\s+$//g;
    push @out, $buf if length($buf);
    return @out;
}

1;
