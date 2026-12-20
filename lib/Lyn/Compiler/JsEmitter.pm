package Lyn::Compiler::JsEmitter;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1);
sub _j ($v) { $JSON->encode($v) }
use Lyn::Compiler::PerlToJs;

# (debug => 1: the code has the marks of Lyn::Compiler::DebugCode)
sub new ($class, $analysis, $plans, %opts) {
    return bless {
        analysis => $analysis,
        plans    => $plans // {},
        debug    => $opts{debug},
    }, $class;
}

sub emit ($self) {
    my $a = $self->{analysis};

    my %server_fns;
    my %browser_fns;
    for my $fn (@{ $a->{functions} }) {
        if ($fn->{called_from_handlers} || defined($fn->{route}) || defined($fn->{auth}) || !$fn->{can_run_in_browser}) {
            $server_fns{ $fn->{name} } = 1;
        } else {
            $browser_fns{ $fn->{name} } = $fn;
        }
    }

    my %limited = map { $_->{name} => 1 } grep { defined $_->{rate_limit} } @{ $a->{functions} };
    my %comp_info = map {
        $_->{name} => { stateful => (@{ $_->{state_vars} } || @{ $_->{context_vars} } || @{ $_->{live_vars} } || @{ $_->{call_specs} }) ? 1 : 0 }
    } @{ $a->{components} };
    my %comp_by_name = map { $_->{name} => $_ } @{ $a->{components} };
    my %child_used;
    my %extern;    # name => line: calls of other files' server functions (see PerlToJs::extern_calls)
    # A helper or a component the browser renders again runs at once: it can't wait for the server
    my $no_server = sub ($p2j, $what, $line) {
        my $call = $p2j->sync_await // return;
        die Lyn::CompileError->new("in browser code, $what calls $call, which runs on the server, so the browser can't wait for "
            . 'it there: call it in a handler and keep its answer in state', file => $a->{file}, line => $line // 1, col => 1);
    };
    my %comp_js;
    my %comp_meta;

    for my $comp (@{ $a->{components} }) {
        my $name = $comp->{name};
        my $plan = $self->{plans}{$name};
        if (!$plan || !$plan->{is_interactive}) {
            $comp_js{$name}   = '';
            $comp_meta{$name} = { interactive => 0, modules => [], pl => [] };
            next;
        }

        my $p2j = Lyn::Compiler::PerlToJs->new(
            jsx_nodes      => $a->{jsx_nodes},
            flow           => $plan->{flow},
            ctx            => { scope => {}, store => {} },
            server_fns     => \%server_fns,
            browser_fns    => { map { $_ => 1 } keys %browser_fns },
            components     => \%comp_info,
            file           => $a->{file},
            line           => $comp->{line},
            debug          => $self->{debug},
        );
        # (errors in browser code point at the markup they come from)
        my $at = sub ($item) {
            $p2j->{line} = $item->{line} // $comp->{line};
            $p2j->{ctx} = $item->{here} ? $item->{here}{ctx} : $item->{ctx} // { scope => {}, store => {} };
        };

        my %modules;

        # Markup is computed again in the browser at once, so it can't wait for the server. A rate limited function
        # runs on the server only: say so, instead of sending code that doesn't parse.
        my $sync_expr = sub ($code) {
            $p2j->{needs_async} = 0;
            @$p2j{qw(sync_await sync_line)} = ();
            my $js = ref($code) eq 'CODE' ? $code->() : $p2j->emit_expr($code);
            if (defined(my $call = $p2j->sync_await)) {
                my ($fn) = $call =~ /\A(\w+)\(\)\z/;
                my $line = $p2j->{sync_line} // $p2j->{line} // $comp->{line} // 1;
                die Lyn::CompileError->new("in browser code, $call has a rate_limit, so it runs on the server and can't be called in "
                    . 'reactive markup: use call(), or call it in a handler', file => $a->{file}, line => $line, col => 1)
                    if defined $fn && $limited{$fn};
                die Lyn::CompileError->new("in browser code, $call runs on the server"
                    . (defined $fn && $p2j->extern_calls->{$fn} ? ' (a server function of another .lynp file, or a function that is not defined)' : '')
                    . ", and markup the browser renders again can't wait for it: call it in a handler and keep its answer in "
                    . 'state, use call(), or, when it needs no state, call it in a my before the markup and any if on state', file => $a->{file}, line => $line, col => 1);
            }
            return $js;
        };

        # The definition, or the one of an island that has only a part of it ($variant: see PerlEmitter's _site_answers)
        my $define = sub ($variant) {
        my @def_parts;
        my $wanted = sub ($group) { !$variant->{group} || $group == $variant->{group} };
        my $mine = sub ($what) { grep { $wanted->($_->{here}{group}) } @{ $plan->{$what} } };

        # 1. Context bindings
        if (my @contexts = grep { !$variant->{no_context}{ $_->{name} } } @{ $plan->{context_vars} }) {
            $modules{context} = 1;
            my @cp;
            for my $cv (@contexts) {
                my $key = $cv->{key_code};
                $key =~ s/^\s+|\s+$//g;
                $key =~ s/\A(['"])(.*)\1\z/$2/s;
                push @cp, _j($cv->{name}) . ': ' . _j($key);
            }
            push @def_parts, 'context: { ' . join(', ', @cp) . ' }';
        }

        # 2. Live module dependency
        if (@{ $plan->{live_vars} }) {
            $modules{live} = 1;
            $modules{server} = 1;
        }

        # 3. call() bindings
        if (@{ $plan->{call_specs} }) {
            $modules{call} = 1;
            my @call_objs;
            for my $i (0 .. $#{ $plan->{call_specs} }) {
                my $spec = $plan->{call_specs}[$i];
                if ($variant->{no_call}{$i}) {
                    push @call_objs, '{ vars: {}, url: () => "", lazy: true }';    # (the others keep their places)
                    next;
                }
                $at->($spec);
                my @fields;
                my @vp;
                for my $slot (qw(data status error loading progress errorData code)) {
                    push @vp, _j($slot) . ': ' . _j($spec->{vars}{$slot})
                        if defined $spec->{vars}{$slot};
                }
                push @fields, 'vars: { ' . join(', ', @vp) . ' }';

                if ($spec->{is_callback}) {
                    my $h = $p2j->emit_handler($spec->{target}, '...__args', $spec->{target_line});
                    my $fn_code = $h->{code};
                    # Ensure callback arrow starts with async so runtime/call.js can await cleanly
                    $fn_code = "async $fn_code" unless $fn_code =~ /\Aasync\s/;
                    push @fields, "fn: $fn_code";
                } else {
                    push @fields, 'url: (s, p) => (' . $sync_expr->($spec->{target}) . ')';
                    for my $opt (qw(method body headers credentials)) {
                        next unless exists $spec->{options}{$opt};
                        push @fields, "$opt: (s, p) => (" . $sync_expr->($spec->{options}{$opt}) . ')';
                    }
                }
                # (a callback waits for $run too with lazy => 1)
                push @fields, 'lazy: (s, p) => (' . $sync_expr->($spec->{options}{lazy}) . ')'
                    if exists $spec->{options}{lazy};
                push @call_objs, '{ ' . join(', ', @fields) . ' }';
            }
            push @def_parts, 'calls: [ ' . join(', ', @call_objs) . ' ]';
        }

        # 4. Event handlers
        if (my @items = $mine->('events')) {
            my @ev_objs;
            for my $ev (@items) {
                my $def_param = $ev->{event} eq 'mount' ? 'el' : 'e';
                $at->($ev);
                my $h = $p2j->emit_handler($ev->{code}, $def_param);
                push @ev_objs, '{ el: ' . int($ev->{el}) . ', event: ' . _j($ev->{event}) . ', fn: ' . $h->{code} . ' }';
            }
            push @def_parts, 'events: [ ' . join(', ', @ev_objs) . ' ]';
        }

        # 5. Text bindings
        if (my @items = $mine->('texts')) {
            my @tp;
            for my $tx (@items) {
                $at->($tx);
                push @tp, _j("$tx->{slot}") . ': (s, p) => (' . $sync_expr->($tx->{code}) . ')';
            }
            push @def_parts, 'texts: { ' . join(', ', @tp) . ' }';
        }

        # 6. Reactive attribute bindings
        if (my @items = $mine->('attrs')) {
            my @ap;
            for my $at_item (@items) {
                $at->($at_item);
                my $at = $at_item;
                push @ap, '{ el: ' . int($at->{el}) . ', attr: ' . _j($at->{attr}) . ', fn: (s, p) => (' . $sync_expr->($at->{code}) . ') }';
            }
            push @def_parts, 'attrs: [ ' . join(', ', @ap) . ' ]';
        }

        # 7. Dynamic JSX blocks
        my @blocks = map { my $bl = $_; [ $bl->{slot}, $bl, sub { $p2j->emit_expr($bl->{code}) } ] } $mine->('blocks');
        # (what is returned, when state chooses it)
        for my $g (grep { $_->{block} && defined $_->{slot} && $wanted->($_) } @{ $plan->{flow}{groups} }) {
            push @blocks, [ $g->{slot}, { line => $g->{sites}[0]{line} }, sub { $p2j->emit_flow($g->{flow}) } ];
        }
        if (@blocks) {
            $modules{blocks} = 1;
            my @bp;
            my %by_slot = map { $_->[0] => $_ } @blocks;
            for my $bl (map { $by_slot{$_} // () } 1 .. $plan->{block_seq}) {
                $at->($bl->[1]);
                push @bp, _j("$bl->[0]") . ': (s, p) => (' . $sync_expr->($bl->[2]) . ')';
            }
            push @def_parts, 'blocks: { ' . join(', ', @bp) . ' }';
        }

        # 8. Reactive Page->title / Page->head / Page->redirect bindings
        if (@{ $plan->{page_bindings} }) {
            my @pp;
            for my $pb (@{ $plan->{page_bindings} }) {
                $at->($pb);
                my $external = defined($pb->{ext}) ? ', external: (s, p) => ' . $p2j->emit_cond($pb->{ext}) : '';
                push @pp, '{ kind: ' . _j($pb->{kind}) . ', fn: (s, p) => ' . $sync_expr->(sub { $p2j->emit_value($pb->{value}) }) . "$external }";
                $modules{nav} = 1 if $pb->{kind} eq 'redirect';
            }
            push @def_parts, 'page: [ ' . join(', ', @pp) . ' ]';
        }

        # 9. Page->path reactive nav listener
        if ($plan->{uses_page_path}) {
            $modules{nav} = 1;
            push @def_parts, 'nav: true';
        }
        $modules{nav} = 1 if $plan->{uses_nav};
        return '{ ' . join(', ', @def_parts) . ' }';
        };
        my $reg_js = '__lyn.register(' . _j($name) . ', ' . $define->({}) . ");\n";
        $reg_js .= '__lyn.register(' . _j($_->{name}) . ', ' . $define->($_) . ");\n" for @{ $plan->{variants} };
        $p2j->check_sent;

        for my $m (@{ $p2j->used_modules }) {
            $modules{$m} = 1;
        }
        $child_used{$_} = 1 for @{ $p2j->child_comps };
        $extern{$_} //= $p2j->extern_calls->{$_} for keys %{ $p2j->extern_calls };

        $comp_js{$name} = $reg_js;
        $comp_meta{$name} = {
            interactive => 1,
            modules     => [ sort keys %modules ],
            pl          => [ sort @{ $p2j->used_pl } ],
            js_bytes    => length($reg_js),
        };
    }

    # The pure helper functions the components' browser code calls, directly or through another helper, as
    # `__pe.fn.name = (...) => { ... }`. Only those: a helper used on the server alone (`_api_key() { return '...' }`,
    # a pricing rule) must not be readable in the page.
    my $fn_js = '';
    my %fn_pl;
    my %emitted;
    my @todo = join("\n", values %comp_js) =~ /__pe\.fn\.(\w+)/g;
    while (defined(my $fname = shift @todo)) {
        my $fn = $browser_fns{$fname};
        next if !$fn || exists $emitted{$fname};
        my $p2j = Lyn::Compiler::PerlToJs->new(
            jsx_nodes   => $a->{jsx_nodes},
            locals      => { map { $_->{name} => 1 } @{ $fn->{params} } },
            browser_fns => { map { $_ => 1 } keys %browser_fns },
            server_fns  => \%server_fns,
            file        => $a->{file},
            line        => $fn->{line},
            debug       => $self->{debug},
        );
        my $params_js = join(', ', map { "\$$_->{name}" } @{ $fn->{params} });
        my $body_js   = $p2j->emit_function_body($fn);
        $no_server->($p2j, "$fname()", $fn->{line});
        $emitted{$fname} = "__pe.fn.$fname = ($params_js) => { $body_js };\n";
        push @todo, $body_js =~ /__pe\.fn\.(\w+)/g;
        $fn_pl{$_} = 1 for @{ $p2j->used_pl };
    }
    # The components that markup the browser renders again shows, compiled to their render, as
    # `__pe.cmp.Name = { name, d: defaults, render: (s, p) => VNodes }` for __pe.c() (runtime/components.js)
    my %cmp_emitted;
    my %cmp_modules;
    my @cmp_todo = sort keys %child_used;
    while (defined(my $cname = shift @cmp_todo)) {
        next if exists $cmp_emitted{$cname};
        my $comp = $comp_by_name{$cname} or next;
        my $p2j = Lyn::Compiler::PerlToJs->new(
            jsx_nodes   => $a->{jsx_nodes},
            prop_vars   => { map { $_->{name} => 1 } @{ $comp->{params} } },
            browser_fns => { map { $_ => 1 } keys %browser_fns },
            server_fns  => \%server_fns,
            components  => \%comp_info,
            file        => $a->{file},
            line        => $comp->{line},
            debug       => $self->{debug},
        );
        my @defaults;
        for my $prm (@{ $comp->{params} }) {
            next unless defined $prm->{default};
            push @defaults, _j($prm->{name}) . ': ' . $p2j->emit_expr($prm->{default});
        }
        my $body_js = $p2j->emit_block_body($comp->{body}, return_last => 1);
        $no_server->($p2j, "<$cname>", $comp->{line});
        $cmp_emitted{$cname} = "(__pe.cmp = __pe.cmp || {}).$cname = { name: " . _j($cname)
            . ', d: () => ({ ' . join(', ', @defaults) . " }), render: (s, p) => { $body_js } };\n";
        $fn_pl{$_} = 1 for @{ $p2j->used_pl };
        $cmp_modules{$_} = 1 for @{ $p2j->used_modules };
        push @cmp_todo, @{ $p2j->child_comps };
        push @todo, $body_js =~ /__pe\.fn\.(\w+)/g;
    }
    # (and the file functions those call)
    while (defined(my $fname = shift @todo)) {
        my $fn = $browser_fns{$fname};
        next if !$fn || exists $emitted{$fname};
        my $p2j = Lyn::Compiler::PerlToJs->new(
            jsx_nodes   => $a->{jsx_nodes},
            locals      => { map { $_->{name} => 1 } @{ $fn->{params} } },
            browser_fns => { map { $_ => 1 } keys %browser_fns },
            server_fns  => \%server_fns,
            file        => $a->{file},
            line        => $fn->{line},
            debug       => $self->{debug},
        );
        my $params_js = join(', ', map { "\$$_->{name}" } @{ $fn->{params} });
        my $body_js   = $p2j->emit_function_body($fn);
        $no_server->($p2j, "$fname()", $fn->{line});
        $emitted{$fname} = "__pe.fn.$fname = ($params_js) => { $body_js };\n";
        push @todo, $body_js =~ /__pe\.fn\.(\w+)/g;
        $fn_pl{$_} = 1 for @{ $p2j->used_pl };
    }
    my @fn_parts = ((map { [ $_, $emitted{$_} ] } sort keys %emitted), map { [ $_, $cmp_emitted{$_} ] } sort keys %cmp_emitted);
    $fn_js .= $_->[1] for @fn_parts;
    if (%cmp_modules) {
        for my $m (grep { $_->{interactive} } values %comp_meta) {
            my %all = map { $_ => 1 } @{ $m->{modules} }, keys %cmp_modules;
            $m->{modules} = [ sort keys %all ];
        }
    }

    # The helpers ship with the file's interactive components, so those components need the helpers' `pl` functions
    if (%fn_pl) {
        for my $m (grep { $_->{interactive} } values %comp_meta) {
            my %all = map { $_ => 1 } @{ $m->{pl} }, keys %fn_pl;
            $m->{pl} = [ sort keys %all ];
        }
    }

    return {
        components   => \%comp_js,
        meta         => \%comp_meta,
        browser_fn   => $fn_js,
        fn_parts     => \@fn_parts,    # (the same, each with its name)
        extern_calls => \%extern,
    };
}

1;
