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

sub new ($class, $analysis, $plans) {
    return bless {
        analysis => $analysis,
        plans    => $plans // {},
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
            state_vars     => $plan->{state_vars},
            derived_vars   => $plan->{derived_vars},
            prop_vars      => $plan->{prop_vars},
            local_handlers => $plan->{local_handlers},
            call_runners   => $plan->{call_runners},
            server_fns     => \%server_fns,
            browser_fns    => { map { $_ => 1 } keys %browser_fns },
        );

        my %modules;
        my @def_parts;

        # Markup is computed again in the browser at once, so it can't wait for the server. A rate limited function
        # runs on the server only: say so, instead of sending code that doesn't parse.
        my $sync_expr = sub ($code) {
            $p2j->{needs_async} = 0;
            my $js = $p2j->emit_expr($code);
            if ($p2j->needs_async && (my ($fn) = grep { $limited{$_} } $code =~ /\b([a-z_]\w*)\s*\(/g)) {
                die Lyn::CompileError->new("$fn() has a rate_limit, so it runs on the server and can't be called in reactive markup: "
                    . 'use call(), or call it in a handler', file => $a->{file}, line => $comp->{line} // 1, col => 1);
            }
            return $js;
        };

        # 1. Context bindings
        if (@{ $plan->{context_vars} }) {
            $modules{context} = 1;
            my @cp;
            for my $cv (@{ $plan->{context_vars} }) {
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
            for my $spec (@{ $plan->{call_specs} }) {
                my @fields;
                my @vp;
                for my $slot (qw(data status error loading progress)) {
                    push @vp, _j($slot) . ': ' . _j($spec->{vars}{$slot})
                        if defined $spec->{vars}{$slot};
                }
                push @fields, 'vars: { ' . join(', ', @vp) . ' }';

                if ($spec->{is_callback}) {
                    my $h = $p2j->emit_handler($spec->{target}, '...__args');
                    my $fn_code = $h->{code};
                    # Ensure callback arrow starts with async so runtime/call.js can await cleanly
                    $fn_code = "async $fn_code" unless $fn_code =~ /\Aasync\s/;
                    push @fields, "fn: $fn_code";
                } else {
                    push @fields, 'url: (s, p) => (' . $p2j->emit_expr($spec->{target}) . ')';
                    for my $opt (qw(method body headers credentials lazy)) {
                        next unless exists $spec->{options}{$opt};
                        push @fields, "$opt: (s, p) => (" . $p2j->emit_expr($spec->{options}{$opt}) . ')';
                    }
                }
                push @call_objs, '{ ' . join(', ', @fields) . ' }';
            }
            push @def_parts, 'calls: [ ' . join(', ', @call_objs) . ' ]';
        }

        # 4. Event handlers
        if (@{ $plan->{events} }) {
            my @ev_objs;
            for my $ev (@{ $plan->{events} }) {
                my $def_param = $ev->{event} eq 'mount' ? 'el' : 'e';
                my $h = $p2j->emit_handler($ev->{code}, $def_param);
                push @ev_objs, '{ el: ' . int($ev->{el}) . ', event: ' . _j($ev->{event}) . ', fn: ' . $h->{code} . ' }';
            }
            push @def_parts, 'events: [ ' . join(', ', @ev_objs) . ' ]';
        }

        # 5. Text bindings
        if (@{ $plan->{texts} }) {
            my @tp;
            for my $tx (@{ $plan->{texts} }) {
                push @tp, _j("$tx->{slot}") . ': (s, p) => (' . $sync_expr->($tx->{code}) . ')';
            }
            push @def_parts, 'texts: { ' . join(', ', @tp) . ' }';
        }

        # 6. Reactive attribute bindings
        if (@{ $plan->{attrs} }) {
            my @ap;
            for my $at (@{ $plan->{attrs} }) {
                push @ap, '{ el: ' . int($at->{el}) . ', attr: ' . _j($at->{attr}) . ', fn: (s, p) => (' . $sync_expr->($at->{code}) . ') }';
            }
            push @def_parts, 'attrs: [ ' . join(', ', @ap) . ' ]';
        }

        # 7. Dynamic JSX blocks
        if (@{ $plan->{blocks} }) {
            $modules{blocks} = 1;
            my @bp;
            for my $bl (@{ $plan->{blocks} }) {
                push @bp, _j("$bl->{slot}") . ': (s, p) => (' . $sync_expr->($bl->{code}) . ')';
            }
            push @def_parts, 'blocks: { ' . join(', ', @bp) . ' }';
        }

        # 8. Reactive Page->title / Page->head / Page->redirect bindings
        if (@{ $plan->{page_bindings} }) {
            my @pp;
            for my $pb (@{ $plan->{page_bindings} }) {
                my $external = defined($pb->{external_code}) ? ', external: (s, p) => ' . $p2j->emit_cond($pb->{external_code}) : '';
                push @pp, '{ kind: ' . _j($pb->{kind}) . ', fn: (s, p) => (' . $sync_expr->($pb->{expr_code}) . ")$external }";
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

        for my $m (@{ $p2j->used_modules }) {
            $modules{$m} = 1;
        }

        my $reg_js = '__lyn.register(' . _j($name) . ', { ' . join(', ', @def_parts) . " });\n";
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
        );
        my $params_js = join(', ', map { "\$$_->{name}" } @{ $fn->{params} });
        my $body_js   = $p2j->emit_block_body($fn->{body}, return_last => 1);
        $emitted{$fname} = "__pe.fn.$fname = ($params_js) => { $body_js };\n";
        push @todo, $body_js =~ /__pe\.fn\.(\w+)/g;
        $fn_pl{$_} = 1 for @{ $p2j->used_pl };
    }
    $fn_js .= $emitted{$_} for sort keys %emitted;

    # The helpers ship with the file's interactive components, so those components need the helpers' `pl` functions
    if (%fn_pl) {
        for my $m (grep { $_->{interactive} } values %comp_meta) {
            my %all = map { $_ => 1 } @{ $m->{pl} }, keys %fn_pl;
            $m->{pl} = [ sort keys %all ];
        }
    }

    return {
        components => \%comp_js,
        meta       => \%comp_meta,
        browser_fn => $fn_js,
    };
}

1;
