package Lyn::Compiler::PerlEmitter;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Compiler::Analyzer;

my %VOID_TAGS = map { $_ => 1 } qw(
    area base br col embed hr img input link meta param source track wbr
);
my %RAW_TEXT_TAGS = map { $_ => 1 } qw(script style textarea title);    # (see _raw_text_children)

sub new ($class, $analysis, %opts) {
    return bless {
        analysis => $analysis,
        pkg      => $opts{package} // 'Lyn::Compiled::File',
        jsx      => $analysis->{jsx_nodes} // [],
        file     => $analysis->{file},
    }, $class;
}

# --- Source mapping -------------------------------------------------------------------------------
# Generated Perl carries `#line N "file"` directives so `die`, warnings and `caller` report the .lynp
# file and line instead of `(eval 57) line 12`. Directives must sit alone on a line; `_at` wraps one in
# newlines for use inside an expression. After each JSX placeholder is expanded we resync to the line
# where that JSX ended, since the expansion's own line count never matches the source.

sub _line_dir ($self, $line) {
    return '' unless defined($line) && $line =~ /\A\d+\z/ && $line > 0;
    my $f = $self->{file} // '';
    return "#line $line" unless length $f;
    $f =~ s/["\r\n]/_/g;
    return qq{#line $line "$f"};
}

sub _at ($self, $line) {
    my $dir = $self->_line_dir($line);
    return length($dir) ? "\n$dir\n" : ' ';
}

sub _expand_jsx ($self, $code, $cb) {
    $code =~ s{__lyn_jsx__\((\d+)\)(\n*)}{
        my ($node, $nls) = ($self->{jsx}[$1], $2);
        my $end = ref($node) eq 'HASH' ? $node->{end_line} : undef;
        $cb->($node) . (defined($end) ? $self->_at($end) : $nls)
    }ge;
    return $code;
}

sub _static_jsx_in ($self, $code) {
    return $self->_expand_jsx($code, sub ($node) { $self->_emit_static_jsx($node) });
}

# `do { CODE }` with CODE mapped to the source line it came from
sub _do_block ($self, $code, $line) {
    return 'do {' . $self->_at($line) . "$code }";
}

sub emit ($self) {
    my $a   = $self->{analysis};
    my $pkg = $self->{pkg};

    my @lines = (
        "package $pkg;",
        "use v5.34;",
        "use strict;",
        "use warnings;",
        "use feature 'signatures';",
        "no warnings 'experimental::signatures';",
        "use JSON::PP ();",
        "use Lyn::Runtime::Helpers;",
        "use Lyn::Runtime::ComponentContext;",
        "",
    );

    # Emit top-level statements (`use ...;`, `our ...;`, etc.)
    if (ref($a->{top_level}) eq 'ARRAY' && @{ $a->{top_level} }) {
        for my $item (@{ $a->{top_level} }) {
            my $dir = $self->_line_dir($item->{line});
            push @lines, $dir if length $dir;
            push @lines, $self->_static_jsx_in($item->{code});
        }
        push @lines, "";
    } elsif (length($a->{top_level_code} // '')) {
        push @lines, $a->{top_level_code}, "";
    }

    # Emit lowercase helper / server / endpoint functions
    for my $fn (@{ $a->{functions} }) {
        push @lines, $self->_emit_function($fn), "";
    }

    # Emit components + collect binding plans for JsEmitter
    my %plans;
    for my $comp (@{ $a->{components} }) {
        my ($perl_code, $plan) = $self->_emit_component($comp);
        $plans{ $comp->{name} } = $plan;
        push @lines, $perl_code, "";
    }

    push @lines, "1;";
    return {
        package   => $pkg,
        perl_code => join("\n", @lines) . "\n",
        plans     => \%plans,
    };
}

sub _emit_function ($self, $fn) {
    my $sig = _build_perl_sig($fn->{params});
    # Replace any JSX placeholders inside helper functions as static HTML
    my $body = $self->_static_jsx_in($fn->{body});
    my $dir  = $self->_line_dir($fn->{body_line} // $fn->{line});
    $dir .= "\n" if length $dir;
    return "sub $fn->{name} ($sig) {\n$dir$body\n}";
}

sub _emit_component ($self, $comp) {
    my $name = $comp->{name};
    my $is_interactive = $comp->{is_interactive} ? 1 : 0;

    my %reactive;
    my %state_set;
    my %context_map;
    my %call_runners;
    my %derived_map;
    my %local_handlers;
    my %prop_set = map { $_->{name} => 1 } @{ $comp->{params} };

    for my $sv (@{ $comp->{state_vars} }) {
        $reactive{ $sv->{name} } = 1;
        $state_set{ $sv->{name} } = 1;
    }
    for my $cv (@{ $comp->{context_vars} }) {
        $reactive{ $cv->{name} } = 1;
        $state_set{ $cv->{name} } = 1;
        $context_map{ $cv->{name} } = $cv->{key_code};
    }
    for my $lv (@{ $comp->{live_vars} }) {
        $reactive{ $lv->{name} } = 1;
        $state_set{ $lv->{name} } = 1;
    }
    for (my $ci = 0; $ci < @{ $comp->{call_specs} }; $ci++) {
        my $cs = $comp->{call_specs}[$ci];
        for my $slot (qw(data status error loading progress errorData code)) {
            if (defined $cs->{vars}{$slot}) {
                $reactive{ $cs->{vars}{$slot} } = 1;
                $state_set{ $cs->{vars}{$slot} } = 1;
            }
        }
        if (defined $cs->{vars}{run}) {
            $call_runners{ $cs->{vars}{run} } = $ci;
        }
    }
    for my $dv (@{ $comp->{derived_vars} }) {
        $reactive{ $dv->{name} } = 1;
        $derived_map{ $dv->{name} } = $dv->{expr_code};
    }
    for my $lh (@{ $comp->{local_handlers} }) {
        $local_handlers{ $lh->{name} } = $lh->{code};
    }
    # (a local the browser can't follow still makes the markup that reads it reactive: its browser code is then a
    # compile error, rather than markup that silently stays as the server rendered it)
    $reactive{$_} = 1 for keys %{ $comp->{server_locals} // {} };

    my $plan = {
        name           => $name,
        is_interactive => $is_interactive,
        state_vars     => \%state_set,
        context_vars   => $comp->{context_vars},
        live_vars      => $comp->{live_vars},
        call_specs     => $comp->{call_specs},
        call_runners   => \%call_runners,
        derived_vars   => \%derived_map,
        prop_vars      => \%prop_set,
        server_locals  => $comp->{server_locals} // {},
        plain_locals   => {},
        local_handlers => \%local_handlers,
        page_bindings  => $comp->{page_bindings},
        uses_page_path => $comp->{uses_page_path},
        uses_nav       => $comp->{uses_nav},
        events         => [],
        texts          => [],
        attrs          => [],
        blocks         => [],
        el_seq         => 0,
        text_seq       => 0,
        block_seq      => 0,
        root_tagged    => 0,
    };

    # Component receives `%__lyn_p` (hashref of props) so named props & defaults work cleanly
    my @header;
    my $sub_dir = $self->_line_dir($comp->{line});
    push @header, $sub_dir if length $sub_dir;
    push @header, "sub $name (\$__lyn_props = {}) {";
    push @header, "    \$__lyn_props = {} unless ref(\$__lyn_props) eq 'HASH';";
    for my $p (@{ $comp->{params} }) {
        my $pn = $p->{name};
        my $def = defined($p->{default}) ? $p->{default} : 'undef';
        push @header, "    my \$$pn = exists \$__lyn_props->{'$pn'} ? \$__lyn_props->{'$pn'} : ($def);";
    }

    # Component-level `permission(...)` enforcement
    for my $perm (@{ $comp->{permissions} // [] }) {
        next unless ref($perm) eq 'HASH';
        next if exists($perm->{enforce}) && !$perm->{enforce};
        my $pkey = _perl_sq($perm->{key} // '');
        my $fb   = _perl_sq($perm->{fallback} // '');
        push @header, "    return _lyn_html($fb) unless Lyn::Permissions::allowed($pkey);";
    }

    # The same for `auth(...)`. Pages and layouts are refused before they render (Lyn::Http::App): this is for the
    # components inside them.
    if (defined $comp->{auth}) {
        my $ability = defined($comp->{auth}{ability}) ? _perl_sq($comp->{auth}{ability}) : 'undef';
        push @header, "    return _lyn_html('') unless Lyn::Runtime::Helpers::_lyn_authorized($ability);";
    }

    if ($is_interactive) {
        push @header, "    my \$__lyn_ctx = Lyn::Runtime::ComponentContext->current;";
        push @header, "    my \$__lyn_id  = \$__lyn_ctx ? \$__lyn_ctx->next_island_id : 'i1';";
        push @header, "    my \%__lyn_live = ();";
    }

    # Pre-declare reactive variables so $__lyn_finish closure captures all of them cleanly
    my @state_names = sort keys %state_set;
    if ($is_interactive && @state_names) {
        push @header, "    my (" . join(', ', map { "\$$_" } @state_names) . ");";
    }

    my @body_lines;
    my $stmts = $comp->{stmts};
    my $n = scalar(@$stmts);

    for (my $i = 0; $i < $n; $i++) {
        my $raw = $stmts->[$i];
        my $s = $raw;
        $s =~ s/^\s+|\s+$//g;
        next unless length($s);
        my $is_last = ($i == $n - 1);
        my $stmt_dir = $self->_line_dir(($comp->{stmt_lines} // [])->[$i]);
        push @body_lines, $stmt_dir if length $stmt_dir;

        # 1. `my ($d, $st, $e, $l, $run, $prog, $err_data, $code) = call(...);`
        if ($s =~ /\Amy\s*\(([^)]+)\)\s*=\s*call\s*\((.*)\)\s*;?\z/s) {
            my $spec = Lyn::Compiler::Analyzer::_parse_call_spec($1, $2, $self->{analysis}{file}, $comp->{line});
            my $v = $spec->{vars};
            push @body_lines, "    \$$v->{data} = undef;"                 if defined $v->{data};
            push @body_lines, "    \$$v->{status} = 'idle';"              if defined $v->{status};
            push @body_lines, "    \$$v->{error} = undef;"                if defined $v->{error};
            push @body_lines, "    \$$v->{loading} = JSON::PP::false;"    if defined $v->{loading};
            push @body_lines, "    \$$v->{progress} = 0;"                 if defined $v->{progress};
            push @body_lines, "    \$$v->{errorData} = undef;"           if defined $v->{errorData};
            push @body_lines, "    \$$v->{code} = 0;"                     if defined $v->{code};
            push @body_lines, "    my \$$v->{run} = sub { undef };"       if defined $v->{run};
            next;
        }

        # 2. `my $x = state(init);`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*state\s*\((.*)\)\s*;?\z/s) {
            my ($vn, $init) = ($1, $2);
            $init =~ s/^\s+|\s+$//g;
            $init = 'undef' unless length($init);
            $init = $self->_static_jsx_in($init);
            push @body_lines, "    \$$vn = ($init);";
            next;
        }

        # 3. `my $x = context('k', default);`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*context\s*\((.*)\)\s*;?\z/s) {
            my ($vn, $raw_args) = ($1, $2);
            my @parts = Lyn::Compiler::Analyzer::_split_args($raw_args);
            my $key_code = $parts[0] // "''";
            my $def_code = $parts[1] // 'undef';
            push @body_lines, "    \$$vn = (\$__lyn_ctx ? \$__lyn_ctx->context_store->get($key_code, $def_code) : ($def_code));";
            push @body_lines, "    \$__lyn_ctx->context_store->set($key_code, \$$vn) if \$__lyn_ctx && !\$__lyn_ctx->context_store->exists_key($key_code);";
            next;
        }

        # 4. `my $x = live('chan', fn(...));` or `my $x = live(fn(...));`
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*live\s*\((.*)\)\s*;?\z/s) {
            my ($vn, $raw_args) = ($1, $2);
            my @parts = Lyn::Compiler::Analyzer::_split_args($raw_args);
            my ($ch_code, $init_code) = @parts >= 2 ? ($parts[0], $parts[1]) : (undef, $parts[0]);
            my ($rpc_name, $rpc_args_code) = _extract_rpc_call($init_code);
            my $ch_expr = defined($ch_code)
                ? "($ch_code)"
                : (defined($rpc_name) ? "'$rpc_name'" : "'$vn'");
            push @body_lines, "    \$$vn = ($init_code);";
            my $rpc_val = defined($rpc_name) ? "'$rpc_name'" : 'undef';
            my $args_val = defined($rpc_args_code) ? "[$rpc_args_code]" : '[]';
            push @body_lines, "    \$__lyn_live{'$vn'} = { channels => [ $ch_expr ], rpc => $rpc_val, args => $args_val, cursor => (\$__lyn_ctx ? \$__lyn_ctx->live_hub->cursor : 0) };";
            next;
        }

        # 5. Local handler closures don't run during SSR
        if ($s =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*sub\s*(?:\([^)]*\))?\s*\{.*\}\s*;?\z/s) {
            push @body_lines, "    my \$$1 = sub {};";
            next;
        }

        # 6. Return statement or final JSX expression
        if ($s =~ /\Areturn\s+(.+?)\s*;?\z/s) {
            my $ret_expr = $1;
            my $compiled_ret = $self->_replace_jsx($ret_expr, $plan, \%reactive, $is_interactive, 1);
            if ($is_interactive) {
                push @body_lines, "    return \$__lyn_finish->($compiled_ret, __LYN_PLAIN__);";
            } else {
                push @body_lines, "    return _lyn_html(_lyn_render_child($compiled_ret));";
            }
            next;
        }

        if ($is_last && $s =~ /__lyn_jsx__\(\d+\)/) {
            my $expr = $s;
            $expr =~ s/;\z//;
            my $compiled_ret = $self->_replace_jsx($expr, $plan, \%reactive, $is_interactive, 1);
            if ($is_interactive) {
                push @body_lines, "    return \$__lyn_finish->($compiled_ret, __LYN_PLAIN__);";
            } else {
                push @body_lines, "    return _lyn_html(_lyn_render_child($compiled_ret));";
            }
            next;
        }

        # Regular Perl statement inside component body
        my $stmt_out = $self->_replace_jsx($s, $plan, \%reactive, 0, 0);
        $stmt_out .= ';' unless $stmt_out =~ /[;\}][ \t\r\n]*\z/;
        push @body_lines, "    $stmt_out";
    }

    # The plain locals the browser code reads (a name in it: a few more is harmless) go to the browser with the
    # props, as they are when the component renders
    if ($is_interactive) {
        my $browser_code = join("\n",
            (map { $_->{code} } @{ $plan->{events} }, @{ $plan->{texts} }, @{ $plan->{attrs} }, @{ $plan->{blocks} }),
            (map { $_->{expr_code}, $_->{external_code} // '' } @{ $plan->{page_bindings} }),
            (map { $_->{target}, values %{ $_->{options} // {} } } @{ $plan->{call_specs} }),
            values %derived_map, values %local_handlers);
        # (with the markup inside it: `map { <li>{$_ . $suffix}</li> } ...`)
        my %seen_jsx;
        while ($browser_code =~ /__lyn_jsx__\((\d+)\)/ && keys(%seen_jsx) < 10000) {
            $browser_code =~ s/__lyn_jsx__\((\d+)\)/$seen_jsx{$1}++ ? '' : _jsx_code_text($self->{jsx}[$1])/ge;
        }
        my %used = map { $_ => 1 } $browser_code =~ /\$\{?([A-Za-z_]\w*)/g;
        my @frozen = grep { $used{$_} && !$state_set{$_} && !$derived_map{$_} } @{ $comp->{plain_locals} // [] };
        $plan->{plain_locals} = { map { $_ => 1 } @frozen };
        my $pairs = @frozen ? '{ ' . join(', ', map { "'$_' => \$$_" } @frozen) . ' }' : 'undef';
        s/__LYN_PLAIN__/$pairs/ for @body_lines;
    }

    # Build $__lyn_finish right after header for interactive components
    if ($is_interactive) {
        my $state_pairs = join(', ', map { "'$_' => \$$_" } @state_names);
        my $prop_pairs  = join(', ', map { "'$_' => \$$_" } grep { $_ ne 'children' } sort keys %prop_set);
        my $pkg_escaped = $self->{pkg};
        push @header, "    my \$__lyn_finish = sub (\$__out, \$__plain = undef) {";
        push @header, "        my \$__html = _lyn_render_child(\$__out);";
        if (!$plan->{root_tagged}) {
            # Root was a fragment or expression: wrap in island root div
            push @header, "        \$__html = qq{<div data-pe-id=\"\$__lyn_id\" data-pe-comp=\"$name\">\$__html</div>};";
        }
        push @header, "        if (\$__lyn_ctx) {";
        push @header, "            my \$__meta = \$${pkg_escaped}::__LYN_META{'$name'} || {};";
        push @header, "            \$__lyn_ctx->register_island(";
        push @header, "                id      => \$__lyn_id,";
        push @header, "                comp    => '$name',";
        push @header, "                state   => { $state_pairs },";
        push @header, "                props   => { $prop_pairs" . (length $prop_pairs ? ', ' : '') . "\%{ \$__plain // {} } },";
        push @header, "                live    => \\%__lyn_live,";
        push @header, "                modules => \$__meta->{modules} || [],";
        push @header, "                pl      => \$__meta->{pl}      || [],";
        push @header, "            );";
        push @header, "        }";
        push @header, "        return _lyn_html(\$__html);";
        push @header, "    };";
    }

    my $full = join("\n", @header, @body_lines, "}");
    return ($full, $plan);
}

sub _replace_jsx ($self, $code, $plan, $reactive, $is_interactive, $is_root) {
    return $self->_expand_jsx($code, sub ($node) {
        $is_interactive
            ? $self->_emit_interactive_jsx($node, $plan, $reactive, $is_root)
            : $self->_emit_static_jsx($node);
    });
}

sub _emit_static_jsx ($self, $node) {
    return "_lyn_html('')" unless ref($node) eq 'HASH';
    my $t = $node->{type};

    if ($t eq 'text') {
        return "_lyn_html(" . _perl_sq(_escape_static_text($node->{text})) . ")";
    }
    if ($t eq 'expr') {
        my $c = $self->_static_jsx_in($node->{code});
        return "_lyn_render_child(" . $self->_do_block($c, $node->{code_line} // $node->{line}) . ")";
    }
    if ($t eq 'fragment') {
        my @parts = map { $self->_emit_static_jsx($_) } @{ $node->{children} };
        return "_lyn_html(" . (@parts ? join(' . ', @parts) : "''") . ")";
    }
    if ($t eq 'element') {
        my $tag = $node->{tag};
        my ($perm_attr, @rest_attrs) = _extract_permission_attr($node->{attrs});
        my @parts = (_perl_sq("<$tag"));
        my $html_attr_expr;

        for my $a (@rest_attrs) {
            next if $a->{name} =~ /\Aon[A-Z]/;
            if ($a->{name} eq 'html') {
                $html_attr_expr = $a->{kind} eq 'string'
                    ? _perl_sq($a->{value})
                    : $self->_do_block($self->_static_jsx_in($a->{value}), $a->{code_line} // $a->{line});
                # Marks the content, so that the browser never takes island markers inside it for the page's own
                # (sanitized HTML keeps data-* attributes); applyAttr in runtime/lyn.js does the same
                push @parts, _perl_sq(' data-pe-html');
                next;
            }
            if ($a->{kind} eq 'bool') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(" $an");
            } elsif ($a->{kind} eq 'string') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(qq{ $an="} . _escape_attr_static($a->{value}) . '"');
            } else {
                my $vc = $self->_static_jsx_in($a->{value});
                push @parts, "_lyn_render_attr(" . _perl_sq($a->{name}) . ", scalar(" . $self->_do_block($vc, $a->{code_line} // $a->{line}) . "))";
            }
        }
        push @parts, _perl_sq(">");

        if (!$VOID_TAGS{ lc($tag) }) {
            if (defined $html_attr_expr) {
                push @parts, "(scalar($html_attr_expr) // '')";
            } elsif ($RAW_TEXT_TAGS{ lc $tag }) {
                push @parts, $self->_raw_text_children($node);
            } else {
                for my $ch (@{ $node->{children} }) {
                    push @parts, $self->_emit_static_jsx($ch);
                }
            }
            push @parts, _perl_sq("</$tag>");
        }
        my $el_expr = "_lyn_html(" . join(' . ', @parts) . ")";
        return $self->_wrap_permission_guard($perm_attr, $el_expr);
    }
    if ($t eq 'component') {
        return $self->_emit_component_call($node, undef, undef, 0);
    }
    return "_lyn_html('')";
}

sub _emit_interactive_jsx ($self, $node, $plan, $reactive, $is_root) {
    return "_lyn_html('')" unless ref($node) eq 'HASH';
    my $t = $node->{type};

    if ($t eq 'text') {
        return "_lyn_html(" . _perl_sq(_escape_static_text($node->{text})) . ")";
    }
    if ($t eq 'fragment') {
        my @parts = map { $self->_emit_interactive_jsx($_, $plan, $reactive, 0) } @{ $node->{children} };
        return "_lyn_html(" . (@parts ? join(' . ', @parts) : "''") . ")";
    }
    if ($t eq 'expr') {
        my $code = $node->{code};
        my $has_jsx  = ($code =~ /__lyn_jsx__\(\d+\)/) ? 1 : 0;
        my $is_react = $self->_expr_reactive($code, $reactive);

        my $src_line = $node->{code_line} // $node->{line};

        if ($has_jsx) {
            # Dynamic JSX block (e.g. map/grep/ternary rendering elements)
            if ($is_react || $self->_expr_has_events($code)) {
                my $bid = ++$plan->{block_seq};
                push @{ $plan->{blocks} }, { slot => $bid, code => $code, line => $src_line };
                my $ssr_code = $self->_static_jsx_in($code);
                return "_lyn_html(" . _perl_sq("<!--pe:b:$bid-->") . " . _lyn_render_child([ " . $self->_do_block($ssr_code, $src_line) . " ]) . " . _perl_sq("<!--/pe:b:$bid-->") . ")";
            }
            my $ssr_code = $self->_expand_jsx($code, sub ($n) { $self->_emit_interactive_jsx($n, $plan, $reactive, 0) });
            return "_lyn_render_child([ " . $self->_do_block($ssr_code, $src_line) . " ])";
        }

        if ($is_react) {
            my $tid = ++$plan->{text_seq};
            push @{ $plan->{texts} }, { slot => $tid, code => $code, line => $src_line };
            # The closing marker keeps the slot its own text node: static text after it would otherwise merge into it
            # and be overwritten by the first browser update
            return "_lyn_html(" . _perl_sq("<!--pe:t:$tid-->") . " . _lyn_render_child(scalar(" . $self->_do_block($code, $src_line) . ")) . " . _perl_sq("<!--/pe:t:$tid-->") . ")";
        }

        return "_lyn_render_child(scalar(" . $self->_do_block($code, $src_line) . "))";
    }
    if ($t eq 'element') {
        my $tag = $node->{tag};
        my ($perm_attr, @rest_attrs) = _extract_permission_attr($node->{attrs});
        my @parts = (_perl_sq("<$tag"));

        # Tag root element with island data attributes
        if ($is_root && !$plan->{root_tagged}) {
            $plan->{root_tagged} = 1;
            push @parts, qq{' data-pe-id="' . \$__lyn_id . '" data-pe-comp="$plan->{name}"'};
        }

        # Check if this element needs a data-pe-e ID (has events or reactive attributes)
        my (@ev_attrs, @react_attrs);
        for my $a (@rest_attrs) {
            if ($a->{name} =~ /\Aon([A-Z]\w*)\z/) {
                push @ev_attrs, [ lc($1), $a ];
            } elsif ($a->{kind} eq 'expr' && $self->_expr_reactive($a->{value}, $reactive)) {
                push @react_attrs, $a;
            }
        }

        # A <textarea> whose text reads state: the browser sets its value (its text is only the initial value)
        if (lc($tag) eq 'textarea' && grep { $_->{type} eq 'expr' && $self->_expr_reactive($_->{code}, $reactive) } @{ $node->{children} }) {
            my $code = join(' . ', map {
                $_->{type} eq 'expr' ? "($_->{code})" : $_->{type} eq 'text' ? _perl_sq(_decode_text_entities($_->{text})) : "''"
            } @{ $node->{children} });
            push @react_attrs, { name => 'value', kind => 'expr', value => $code, line => $node->{line} };
        }

        my $el_id;
        if (@ev_attrs || @react_attrs) {
            $el_id = ++$plan->{el_seq};
            push @parts, _perl_sq(qq{ data-pe-e="$el_id"});
            for my $ev (@ev_attrs) {
                my ($ev_name, $attr) = @$ev;
                push @{ $plan->{events} }, { el => $el_id, event => $ev_name, code => $attr->{value}, line => $attr->{code_line} // $attr->{line} // $node->{line} };
            }
            for my $ra (@react_attrs) {
                push @{ $plan->{attrs} }, { el => $el_id, attr => $ra->{name}, code => $ra->{value}, line => $ra->{code_line} // $ra->{line} // $node->{line} };
            }
        }

        my $html_attr_expr;
        for my $a (@rest_attrs) {
            next if $a->{name} =~ /\Aon[A-Z]/;
            if ($a->{name} eq 'html') {
                $html_attr_expr = $a->{kind} eq 'string'
                    ? _perl_sq($a->{value})
                    : $self->_do_block($self->_static_jsx_in($a->{value}), $a->{code_line} // $a->{line});
                # Marks the content, so that the browser never takes island markers inside it for the page's own
                # (sanitized HTML keeps data-* attributes); applyAttr in runtime/lyn.js does the same
                push @parts, _perl_sq(' data-pe-html');
                next;
            }
            if ($a->{kind} eq 'bool') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(" $an");
            } elsif ($a->{kind} eq 'string') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(qq{ $an="} . _escape_attr_static($a->{value}) . '"');
            } else {
                my $vc = $self->_static_jsx_in($a->{value});
                push @parts, "_lyn_render_attr(" . _perl_sq($a->{name}) . ", scalar(" . $self->_do_block($vc, $a->{code_line} // $a->{line}) . "))";
            }
        }
        push @parts, _perl_sq(">");

        if (!$VOID_TAGS{ lc($tag) }) {
            if (defined $html_attr_expr) {
                push @parts, "(scalar($html_attr_expr) // '')";
            } elsif ($RAW_TEXT_TAGS{ lc $tag }) {
                push @parts, $self->_raw_text_children($node);
            } else {
                for my $ch (@{ $node->{children} }) {
                    push @parts, $self->_emit_interactive_jsx($ch, $plan, $reactive, 0);
                }
            }
            push @parts, _perl_sq("</$tag>");
        }
        my $el_expr = "_lyn_html(" . join(' . ', @parts) . ")";
        return $self->_wrap_permission_guard($perm_attr, $el_expr);
    }
    if ($t eq 'component') {
        # A component given state (`<Badge label={$n . ' items'} />`) is rendered again by the browser when it
        # changes: a block of its own
        if (!$is_root && $self->_stateless_here($node->{name}) && $self->_jsx_reactive($node, $reactive)) {
            push @{ $self->{jsx} }, $node;
            my $bid = ++$plan->{block_seq};
            push @{ $plan->{blocks} }, { slot => $bid, code => '__lyn_jsx__(' . $#{ $self->{jsx} } . ')', line => $node->{line} };
            return "_lyn_html(" . _perl_sq("<!--pe:b:$bid-->") . " . " . $self->_emit_component_call($node, $plan, $reactive, 0)
                . " . " . _perl_sq("<!--/pe:b:$bid-->") . ")";
        }
        return $self->_emit_component_call($node, $plan, $reactive, 1);
    }
    return "_lyn_html('')";
}

sub _emit_component_call ($self, $node, $plan, $reactive, $is_interactive) {
    my $cname = $node->{name};
    my ($perm_attr, @rest_attrs) = _extract_permission_attr($node->{attrs});
    my @pairs;
    for my $a (@rest_attrs) {
        my $k = _perl_sq($a->{name});
        my $v;
        if ($a->{kind} eq 'bool') {
            $v = 'JSON::PP::true';
        } elsif ($a->{kind} eq 'string') {
            $v = _perl_sq($a->{value});
        } else {
            my $vc = $self->_static_jsx_in($a->{value});
            $v = "scalar(" . $self->_do_block($vc, $a->{code_line} // $a->{line}) . ")";
        }
        push @pairs, "$k => $v";
    }
    if (@{ $node->{children} }) {
        my @kids = map {
            $is_interactive
                ? $self->_emit_interactive_jsx($_, $plan, $reactive, 0)
                : $self->_emit_static_jsx($_)
        } @{ $node->{children} };
        push @pairs, "'children' => _lyn_html(" . join(' . ', @kids) . ")";
    }
    my $call = "Lyn::Project::render_component(" . _perl_sq($cname) . ", { " . join(', ', @pairs) . " })";
    return $self->_wrap_permission_guard($perm_attr, $call);
}

sub _extract_permission_attr ($attrs) {
    my ($perm, @rest);
    for my $a (@{ $attrs // [] }) {
        if ($a->{name} eq 'permission' && !defined($perm)) {
            $perm = $a;
        } else {
            push @rest, $a;
        }
    }
    return ($perm, @rest);
}

sub _wrap_permission_guard ($self, $perm_attr, $expr) {
    return $expr unless defined $perm_attr;
    my $key_expr;
    if ($perm_attr->{kind} eq 'string') {
        $key_expr = _perl_sq($perm_attr->{value});
    } elsif ($perm_attr->{kind} eq 'expr') {
        my $vc = $self->_static_jsx_in($perm_attr->{value});
        $key_expr = "scalar(" . $self->_do_block($vc, $perm_attr->{code_line} // $perm_attr->{line}) . ")";
    } else {
        return $expr;
    }
    return "(Lyn::Permissions::allowed($key_expr) ? ($expr) : _lyn_html(''))";
}

# Elements whose content is text, not markup: <script> and <style> (raw: not escaped, with </ written <\/), <textarea>
# and <title> (escaped). No island markers go inside them: the browser would show or run them.
sub _raw_text_children ($self, $node) {
    my $raw = lc($node->{tag}) =~ /\A(?:script|style)\z/ ? 1 : 0;
    my @parts;
    for my $ch (@{ $node->{children} }) {
        my $t = $ch->{type} // '';
        if ($t eq 'text') {
            push @parts, _perl_sq($raw ? $ch->{text} : _escape_static_text($ch->{text}));
        } elsif ($t eq 'expr') {
            my $code = $self->_do_block($self->_static_jsx_in($ch->{code}), $ch->{code_line} // $ch->{line});
            push @parts, $raw ? "Lyn::Runtime::Helpers::_lyn_raw_text(scalar($code))" : "_lyn_render_child(scalar($code))";
        } else {
            push @parts, $self->_emit_static_jsx($ch);
        }
    }
    return @parts ? '(' . join(' . ', @parts) . ')' : "''";
}

sub _decode_text_entities ($s) {
    my %e = (amp => '&', lt => '<', gt => '>', quot => '"', apos => "'", nbsp => "\x{A0}");
    $s =~ s/&#(\d+);/chr($1)/ge;
    $s =~ s/&#x([0-9a-fA-F]+);/chr(hex $1)/ge;
    $s =~ s/&([a-z]+);/exists $e{$1} ? $e{$1} : "&$1;"/ge;
    return $s;
}

# Whether a component of this file, without state of its own (the browser can render it again in a block)
sub _stateless_here ($self, $name) {
    my ($c) = grep { $_->{name} eq $name } @{ $self->{analysis}{components} // [] } or return 0;
    return (@{ $c->{state_vars} } || @{ $c->{context_vars} } || @{ $c->{live_vars} } || @{ $c->{call_specs} }) ? 0 : 1;
}

# The Perl code in a JSX node (its attributes' and expressions' code, its children's), as one text
sub _jsx_code_text ($node) {
    return '' unless ref($node) eq 'HASH';
    my $t = $node->{type} // '';
    return $node->{code} // '' if $t eq 'expr';
    my @out = map { ($_->{kind} // '') eq 'expr' ? $_->{value} : () } @{ $node->{attrs} // [] };
    push @out, map { _jsx_code_text($_) } @{ $node->{children} // [] };
    return join("\n", @out);
}

sub _expr_reactive ($self, $code, $reactive) {
    return 1 if $code =~ /\bPage->path\b/;
    while ($code =~ /\$([A-Za-z_][A-Za-z0-9_]*)/g) {
        return 1 if $reactive->{$1};
    }
    while ($code =~ /__lyn_jsx__\((\d+)\)/g) {
        return 1 if $self->_jsx_reactive($self->{jsx}[$1], $reactive);
    }
    return 0;
}

sub _jsx_reactive ($self, $node, $reactive) {
    return 0 unless ref($node) eq 'HASH';
    if ($node->{type} eq 'element' || $node->{type} eq 'component') {
        for my $a (@{ $node->{attrs} }) {
            return 1 if $a->{kind} eq 'expr' && $self->_expr_reactive($a->{value}, $reactive);
        }
        for my $c (@{ $node->{children} }) {
            return 1 if $self->_jsx_reactive($c, $reactive);
        }
    } elsif ($node->{type} eq 'fragment') {
        for my $c (@{ $node->{children} }) {
            return 1 if $self->_jsx_reactive($c, $reactive);
        }
    } elsif ($node->{type} eq 'expr') {
        return $self->_expr_reactive($node->{code}, $reactive);
    }
    return 0;
}

sub _expr_has_events ($self, $code) {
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
        return $self->_expr_has_events($node->{code});
    }
    return 0;
}

sub _extract_rpc_call ($code) {
    $code //= '';
    $code =~ s/^\s+|\s+$//g;
    if ($code =~ /\A([a-z_][A-Za-z0-9_]*)\s*\((.*)\)\z/s) {
        return ($1, $2);
    }
    return (undef, undef);
}

sub _build_perl_sig ($params) {
    my @out;
    for my $p (@$params) {
        my $s = $p->{sigil} . $p->{name};
        $s .= ' = ' . $p->{default} if defined $p->{default};
        push @out, $s;
    }
    return join(', ', @out);
}

sub _escape_static_text ($text) {
    $text =~ s/&(?!#?[A-Za-z0-9]+;)/&amp;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    return $text;
}

sub _escape_attr_static ($text) {
    $text =~ s/&(?!#?[A-Za-z0-9]+;)/&amp;/g;
    $text =~ s/"/&quot;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    return $text;
}

sub _perl_sq ($str) {
    my $s = defined($str) ? "$str" : '';
    $s =~ s/\\/\\\\/g;
    $s =~ s/'/\\'/g;
    return "'$s'";
}

1;
