package Lyn::Compiler::PerlToJs;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();

my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1);
sub _j ($v) { $JSON->encode($v) }

my %HTML_ENTITIES = (
    amp   => '&',  lt    => '<',  gt    => '>',  quot  => '"',  apos  => "'",
    nbsp  => "\x{00A0}", rarr => "\x{2192}", larr => "\x{2190}", uarr => "\x{2191}",
    darr  => "\x{2193}", times => "\x{00D7}", mdash => "\x{2014}", ndash => "\x{2013}",
    hellip => "\x{2026}", copy => "\x{00A9}", bull => "\x{2022}", check => "\x{2713}",
);

sub _decode_entities ($s) {
    $s =~ s/&#(\d+);/chr($1)/ge;
    $s =~ s/&#x([0-9a-fA-F]+);/chr(hex($1))/ge;
    $s =~ s/&([A-Za-z]+);/exists($HTML_ENTITIES{$1}) ? $HTML_ENTITIES{$1} : "&$1;"/ge;
    return $s;
}

my %PL_FUNCS = (
    (map { $_ => $_ } qw(
        uc lc ucfirst lcfirst trim chomp length substr index rindex join split sprintf
        int abs scalar keys values exists reverse sort sort_by slice min max sum defined ref
        z_index z_index_next z_index_release is_allowed
    )),
    isAllowed => 'is_allowed',
);

# Assignable target: `$name` plus any `->{...}`, `->[...]`, `->prop` chain
my $ASSIGN_LHS_RE = qr/\$[A-Za-z_][A-Za-z0-9_]*(?:->(?:(\{(?:[^{}]++|(?-1))*\})|\[[^\[\]]*\]|[A-Za-z_][A-Za-z0-9_]*))*/;

sub new ($class, %opts) {
    return bless {
        jsx_nodes      => $opts{jsx_nodes}      // [],
        state_vars     => $opts{state_vars}     // {},
        derived_vars   => $opts{derived_vars}   // {},
        prop_vars      => $opts{prop_vars}      // {},
        local_handlers => $opts{local_handlers} // {},
        call_runners   => $opts{call_runners}   // {},
        server_fns     => $opts{server_fns}     // {},
        browser_fns    => $opts{browser_fns}    // {},
        locals         => { %{ $opts{locals} // {} } },
        used_pl        => {},
        used_modules   => {},
        needs_async    => 0,
    }, $class;
}

sub used_pl ($self)      { [ keys %{ $self->{used_pl} } ] }
sub used_modules ($self) { [ keys %{ $self->{used_modules} } ] }
sub needs_async ($self)  { $self->{needs_async} }

sub emit_handler ($self, $raw_code, $default_param = 'e') {
    my $code = $raw_code // '';
    $code =~ s/^\s+|\s+$//g;
    my $prev_async = $self->{needs_async};
    $self->{needs_async} = 0;

    # Bare `$callRunner` or `$localHandler` reference
    if ($code =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)\z/) {
        my $vname = $1;
        if (exists $self->{call_runners}{$vname}) {
            $self->{used_modules}{call} = 1;
            $self->{needs_async} = $prev_async;
            return { code => "(s, p, $default_param) => s.__call($self->{call_runners}{$vname})", async => 0 };
        }
        if (exists $self->{local_handlers}{$vname}) {
            $self->{needs_async} = $prev_async;
            return $self->emit_handler($self->{local_handlers}{$vname}, $default_param);
        }
    }

    my (@params, $body_raw) = ((), $code);
    if ($code =~ /\Asub\s*(?:\(([^)]*)\))?\s*\{(.*)\}\s*\z/s) {
        my ($sig, $inner) = ($1 // '', $2);
        @params = ($sig =~ /\$([A-Za-z_][A-Za-z0-9_]*)/g);
        $body_raw = $inner;
    }

    my %saved_locals = %{ $self->{locals} };
    my $param_list;
    if (@params) {
        for my $pn (@params) {
            $self->{locals}{$pn} = 1;
        }
        $param_list = join(', ', map { "\$$_" } @params);
    } else {
        my $bare_p = $default_param;
        $bare_p =~ s/^\$//;
        $self->{locals}{$bare_p} = 1;
        $param_list = $default_param;
    }

    my $body_js = $self->emit_block_body($body_raw, return_last => ($default_param eq 'el' ? 1 : 0));
    $self->{locals} = \%saved_locals;

    my $was_async = $self->{needs_async};
    $self->{needs_async} = $prev_async || $was_async;
    my $prefix = $was_async ? 'async ' : '';
    return {
        code  => "${prefix}(s, p, $param_list) => { $body_js }",
        async => $was_async,
    };
}

sub emit_block_body ($self, $raw, %opts) {
    my $return_last = $opts{return_last} ? 1 : 0;
    my $stmts = Lyn::Compiler::Analyzer::_split_top_statements($raw);
    return '' unless @$stmts;

    my @out;
    my $n = scalar(@$stmts);
    for (my $i = 0; $i < $n; $i++) {
        my $st = $stmts->[$i];
        $st =~ s/^\s+|\s+$//g;
        next unless length($st);
        my $is_last = ($i == $n - 1);

        # Handle `eval { ... }; if ($@) { ... }` as `try { ... } catch (__err) { ... }`
        if ($st =~ /\Aeval\s*\{(.*)\}\s*;?\z/s) {
            my $try_body = $self->emit_block_body($1);
            if ($i + 1 < $n && $stmts->[$i + 1] =~ /\A\s*if\s*\(\s*\$\@\s*\)\s*\{(.*)\}\s*;?\z/s) {
                my $catch_body = $self->emit_block_body($1);
                push @out, "try { $try_body } catch (__err) { $catch_body }";
                $i++;
                next;
            }
            push @out, "try { $try_body } catch (__err) {}";
            next;
        }

        push @out, $self->emit_stmt($st, as_return => ($return_last && $is_last));
    }
    return join(' ', @out);
}

sub emit_stmt ($self, $st, %opts) {
    my $as_return = $opts{as_return} ? 1 : 0;
    $st =~ s/^\s+|\s+$//g;
    $st =~ s/;\z//;


    # `push @{$arr}, $val` or `push @$arr, $val` -> reactive spread assignment
    if ($st =~ /\Apush\s+(?:\@\{([^}]+)\}|\@(\$[A-Za-z_][A-Za-z0-9_]*))\s*,\s*(.+)\z/s) {
        my $arr_code = $1 // $2;
        my $val_code = $3;
        my $arr_js = $self->emit_expr($arr_code);
        my $val_js = $self->emit_expr($val_code);
        return "$arr_js = [...($arr_js || []), $val_js];";
    }

    # Block `if (...) { ... } [elsif (...) { ... }]* [else { ... }]` or `unless (...) { ... }`
    if ($st =~ /\A(if|unless)\s*\(/) {
        my $parsed = $self->_emit_if_chain($st, $as_return);
        return $parsed if defined $parsed;
    }

    # Postfix `stmt if cond` / `stmt unless cond`
    if ($st =~ /\A(.+?)\s+(if|unless)\s+(.+)\z/s && $1 !~ /\b(?:if|unless|else|elsif|sub|map|grep)\b/) {
        $self->{used_pl}{truthy} = 1;
        my ($inner, $kw, $cond) = ($1, $2, $3);
        my $c_js = $kw eq 'unless'
            ? '!__pe.pl.truthy(' . $self->emit_expr($cond) . ')'
            : '__pe.pl.truthy(' . $self->emit_expr($cond) . ')';
        return "if ($c_js) { " . $self->emit_stmt($inner, as_return => $as_return) . ' }';
    }

    # `return expr` (after the statement-modifier check, so `return $x if $cond` becomes a guarded return)
    if ($st =~ /\Areturn(?:\s+(.+))?\z/s) {
        return defined($1) ? 'return ' . $self->emit_expr($1) . ';' : 'return;';
    }

    # `my $x = expr`
    if ($st =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)\z/s) {
        my ($vn, $val) = ($1, $2);
        $self->{locals}{$vn} = 1;
        my $js_v = $self->emit_expr($val);
        return $as_return ? "let \$$vn = $js_v; return \$$vn;" : "let \$$vn = $js_v;";
    }

    # Assignment `$x = expr` / `$h->{k} .= expr`: Perl's `=` binds looser than `?:`, so emit the right-hand side
    # as its own expression (otherwise `$x = $c ? 1 : 2` would compile as `($x = $c) ? 1 : 2`)
    if ($st =~ /\A(?<lhs>$ASSIGN_LHS_RE)\s*(?<op>=|\.=|\+=|-=|\*=|\/=|\/\/=|\|\|=)(?![=~>])\s*(?<rhs>.+)\z/s) {
        my ($lhs, $op, $rhs) = @+{qw(lhs op rhs)};
        my $lhs_js = $self->_transpile_tokens("$lhs $op");
        $lhs_js =~ s/\s+\z//;
        my $expr = $lhs_js . ' ' . $self->emit_expr($rhs);
        return $as_return ? "return ($expr);" : "$expr;";
    }

    my $expr = $self->emit_expr($st);
    return $as_return ? "return $expr;" : "$expr;";
}

sub emit_expr ($self, $raw) {
    my $code = $raw // '';
    $code =~ s/^\s+|\s+$//g;
    return 'null' unless length($code);

    # Unwrap outer parens if balanced
    while ($code =~ /\A\((.*)\)\z/s && _balanced_parens($1)) {
        $code = $1;
        $code =~ s/^\s+|\s+$//g;
    }

    # Direct JSX placeholder `__lyn_jsx__(N)`
    if ($code =~ /\A__lyn_jsx__\((\d+)\)\z/) {
        return $self->emit_jsx_vnode($self->{jsx_nodes}[$1]);
    }

    # `map { ... } <list>` or `grep { ... } <list>` using matching brace scanner (handles chained map/grep!)
    if ($code =~ /\A(map|grep)\s*\{/) {
        my $op = $1;
        my $bstart = index($code, '{');
        my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $bstart);
        if ($bend > $bstart) {
            my $block = substr($code, $bstart + 1, $bend - $bstart - 1);
            my $list  = substr($code, $bend + 1);
            $list =~ s/^\s+|\s+$//g;
            if (length($list)) {
                return $self->_emit_list_op($op, $block, $list);
            }
        }
    }

    # `scalar(grep { ... } ...)`
    if ($code =~ /\Ascalar\s*\(\s*(grep\s*\{.*)\s*\)\z/s) {
        $self->{used_pl}{scalar} = 1;
        return '__pe.pl.scalar(' . $self->emit_expr($1) . ')';
    }

    # `navigate($url, shallow => 1, ...)`
    if ($code =~ /\Anavigate\s*\((.*)\)\z/s) {
        $self->{used_modules}{nav} = 1;
        my @parts = Lyn::Compiler::Analyzer::_split_args($1);
        my $url_js = @parts ? $self->emit_expr(shift @parts) : '""';
        my @opts;
        for my $p (@parts) {
            if ($p =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*=>\s*(.+)\z/s) {
                push @opts, _j($1) . ': ' . $self->emit_expr($2);
            }
        }
        return '__lyn.navigate(' . $url_js . ', {' . join(', ', @opts) . '})';
    }

    # Top-level ternary `$cond ? $a : $b`
    my ($t_cond, $t_yes, $t_no) = _split_ternary($code);
    if (defined $t_cond) {
        $self->{used_pl}{truthy} = 1;
        return '(__pe.pl.truthy(' . $self->emit_expr($t_cond) . ') ? (' . $self->emit_expr($t_yes) . ') : (' . $self->emit_expr($t_no) . '))';
    }

    # General expression translation via tokenizer so strings, operators, hashes, and calls never collide
    return $self->_transpile_tokens($code);
}

sub _emit_list_op ($self, $op, $block_body, $list_expr) {
    $self->{used_pl}{$op} = 1;
    my $arr_expr = $list_expr;
    $arr_expr =~ s/^\s+|\s+$//g;
    # Strip `@{$arr}` or `@$arr`
    if ($arr_expr =~ /\A\@\{(.*)\}\z/s) {
        $arr_expr = $1;
    } elsif ($arr_expr =~ /\A\@(\$[A-Za-z_][A-Za-z0-9_]*)\z/) {
        $arr_expr = $1;
    } elsif ($arr_expr =~ /\A\((.*)\)\z/s && _balanced_parens($1)) {
        # Perl list literal `('todo', 'doing', 'done')` -> JS array `["todo", "doing", "done"]`
        my @elems = map { $self->emit_expr($_) } Lyn::Compiler::Analyzer::_split_args($1);
        $arr_expr = undef;
        my $arr_js = '[' . join(', ', @elems) . ']';
        return $self->_finish_list_op($op, $block_body, $arr_js);
    }
    my $arr_js = $self->emit_expr($arr_expr);
    return $self->_finish_list_op($op, $block_body, $arr_js);
}

sub _finish_list_op ($self, $op, $block_body, $arr_js) {
    my %saved = %{ $self->{locals} };
    $self->{locals}{_} = 1;
    my $stmts = Lyn::Compiler::Analyzer::_split_top_statements($block_body);
    my $fn_js;
    if (@$stmts == 1 && $stmts->[0] !~ /\A(?:my|if|return|eval)\b/) {
        my $expr = $stmts->[0];
        $expr =~ s/;\z//;
        $fn_js = '($_) => (' . $self->emit_expr($expr) . ')';
    } else {
        $fn_js = '($_) => { ' . $self->emit_block_body($block_body, return_last => 1) . ' }';
    }
    $self->{locals} = \%saved;
    return "__pe.pl.$op($arr_js, $fn_js)";
}

sub _transpile_tokens ($self, $code) {
    my $out = '';
    my $len = length($code);
    my $i = 0;

    while ($i < $len) {
        my $rest = substr($code, $i);

        # Whitespace
        if ($rest =~ /\A([ \t\r\n]+)/) {
            $out .= $1;
            $i += length($1);
            next;
        }

        # Embedded JSX `__lyn_jsx__(N)`
        if ($rest =~ /\A__lyn_jsx__\((\d+)\)/) {
            my ($idx, $mlen) = ($1, length($&));
            $out .= $self->emit_jsx_vnode($self->{jsx_nodes}[$idx]);
            $i += $mlen;
            next;
        }

        # Nested `map { ... } ...` / `grep { ... } ...` inside sub-expressions
        if ($rest =~ /\A(map|grep)\s*\{/) {
            my $op = $1;
            my $bstart = $i + index($&, '{');
            my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $bstart);
            if ($bend > $bstart) {
                my $body = substr($code, $bstart + 1, $bend - $bstart - 1);
                my $list_start = $bend + 1;
                $list_start++ while $list_start < $len && substr($code, $list_start, 1) =~ /[ \t\r\n]/;
                my ($list_expr, $next_i) = _read_list_target($code, $list_start);
                if (defined $list_expr && length($list_expr)) {
                    $out .= $self->_emit_list_op($op, $body, $list_expr);
                    $i = $next_i;
                    next;
                }
            }
        }

        # Array/hash deref `@{$expr}` / `%{$expr}` / `@$var` / `%$var`
        if ($rest =~ /\A[\@%]\{/) {
            my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i + 1);
            if ($bend > $i + 1) {
                my $inner = substr($code, $i + 2, $bend - $i - 2);
                $out .= $self->emit_expr($inner);
                $i = $bend + 1;
                next;
            }
        }
        if ($rest =~ /\A[\@%](\$[A-Za-z_][A-Za-z0-9_]*)/) {
            my ($var, $mlen) = ($1, length($&));
            $out .= $self->emit_expr($var);
            $i += $mlen;
            next;
        }

        # Single-quoted string
        if (substr($code, $i, 1) eq "'") {
            my ($raw_s, $next_i) = _read_str($code, $i, "'");
            my $inner = substr($raw_s, 1, length($raw_s) - 2);
            $inner =~ s/\\'/'/g;
            $inner =~ s/\\\\/\\/g;
            $out .= _j($inner);
            $i = $next_i;
            next;
        }

        # Double-quoted string (with `$var` / `${var}` / `$h->{k}` interpolation!)
        if (substr($code, $i, 1) eq '"') {
            my ($raw_s, $next_i) = _read_str($code, $i, '"');
            my $inner = substr($raw_s, 1, length($raw_s) - 2);
            $out .= $self->_emit_interpolated_string($inner);
            $i = $next_i;
            next;
        }

        # `Page->path` / `Page->title(...)` / `Page->head(...)` / `Page->redirect(...)`
        if ($rest =~ /\APage->path\b(?:\(\))?/) {
            $self->{used_modules}{nav} = 1;
            $out .= 'location.pathname';
            $i += length($&);
            next;
        }
        if ($rest =~ /\APage->(title|head|redirect)\s*\(/) {
            my $m = $1;
            my ($args_str, $end_i) = _read_parens($code, $i + length($&) - 1);
            my $arg_js = $self->emit_expr($args_str);
            if ($m eq 'title')    { $out .= "(document.title = $arg_js)"; }
            elsif ($m eq 'head')  { $out .= "__lyn.head($arg_js)"; }
            else                  { $out .= "__lyn.navigate($arg_js, { replace: true })"; }
            $i = $end_i;
            next;
        }

        # `$@` error variable in catch block
        if ($rest =~ /\A\$\@/) {
            $out .= '(__err && __err.message ? __err.message : String(__err))';
            $i += 2;
            next;
        }

        # `$runner->(args)` or `$localHandler->(args)`
        if ($rest =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)->\s*\(/) {
            my $vn = $1;
            my ($args_str, $end_i) = _read_parens($code, $i + length($&) - 1);
            my @a_js = map { $self->emit_expr($_) } Lyn::Compiler::Analyzer::_split_args($args_str);
            if (exists $self->{call_runners}{$vn}) {
                $self->{used_modules}{call} = 1;
                $self->{needs_async} = 1;
                $out .= 'await s.__call(' . join(', ', $self->{call_runners}{$vn}, @a_js) . ')';
                $i = $end_i;
                next;
            }
            if (exists $self->{local_handlers}{$vn}) {
                my $h = $self->emit_handler($self->{local_handlers}{$vn});
                my $call_str = "($h->{code})(" . join(', ', 's', 'p', @a_js) . ")";
                $out .= $h->{async} ? "await $call_str" : $call_str;
                $i = $end_i;
                next;
            }
        }

        # Variable `$name` + chained `->{key}`, `->[idx]`, `->prop`, `->method(...)`
        if ($rest =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)/) {
            my ($vn, $mlen) = ($1, length($&));
            my $expr_js = $self->_var_ref($vn);
            $i += $mlen;

            # Consume postfix `->{...}`, `->[...]`, `->ident`, `->method(...)`
            my @chain;
            while ($i < $len && substr($code, $i) =~ /\A->/) {
                my $after = substr($code, $i + 2);
                if ($after =~ /\A\{/) {
                    my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i + 2);
                    my $key_raw = substr($code, $i + 3, $bend - $i - 3);
                    $key_raw =~ s/^\s+|\s+$//g;
                    # A computed key goes through pl.pk(), so '__proto__' / 'constructor' / 'prototype' from data
                    # are plain keys and `$h->{$k1}{$k2} = $v` can never write into Object.prototype
                    my $key_js;
                    if ($key_raw =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/) {
                        $key_js = _j($key_raw);
                    } else {
                        $self->{used_pl}{pk} = 1;
                        $key_js = '__pe.pl.pk(' . $self->emit_expr($key_raw) . ')';
                    }
                    push @chain, [ 'key', $key_js ];
                    $i = $bend + 1;
                } elsif ($after =~ /\A\[/) {
                    my ($idx_raw, $end_b) = _read_brackets($code, $i + 2);
                    my $idx_js = $self->emit_expr($idx_raw);
                    if ($idx_raw !~ /\A\s*-?\d+\s*\z/) {
                        $self->{used_pl}{pk} = 1;
                        $idx_js = "__pe.pl.pk($idx_js)";
                    }
                    push @chain, [ 'idx', $idx_js ];
                    $i = $end_b;
                } elsif ($after =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*\(/) {
                    my $m = $1;
                    my ($args_str, $end_p) = _read_parens($code, $i + 2 + length($&) - 1);
                    my @a_js = map { $self->emit_expr($_) } Lyn::Compiler::Analyzer::_split_args($args_str);
                    push @chain, [ 'call', $m, \@a_js ];
                    $i = $end_p;
                } elsif ($after =~ /\A([A-Za-z_][A-Za-z0-9_]*)/) {
                    my $prop = $1;
                    push @chain, [ 'prop', $prop ];
                    $i += 2 + length($prop);
                } else {
                    last;
                }
            }
            my $is_lhs = (substr($code, $i) =~ /\A\s*(?:=(?![>=])|\+=|-=|\*=|\/=|\.=|\+\+|--)/) ? 1 : 0;
            for (my $ci = 0; $ci < @chain; $ci++) {
                my $step = $chain[$ci];
                my $is_last_lhs = $is_lhs && ($ci == $#chain);
                if ($step->[0] eq 'key' || $step->[0] eq 'idx') {
                    $expr_js = $is_last_lhs ? "${expr_js}[$step->[1]]" : "($expr_js?.[$step->[1]] ?? null)";
                } elsif ($step->[0] eq 'call') {
                    $expr_js = "$expr_js.$step->[1](" . join(', ', @{ $step->[2] }) . ')';
                } elsif ($step->[0] eq 'prop') {
                    $expr_js = "$expr_js.$step->[1]";
                }
            }
            $out .= $expr_js;
            next;
        }

        # Hash literal `{ k => v, ... }` (using `=>`)
        if (substr($code, $i, 1) eq '{') {
            my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i);
            if ($bend > $i) {
                my $inner = substr($code, $i + 1, $bend - $i - 1);
                my @pairs;
                for my $item (Lyn::Compiler::Analyzer::_split_args($inner)) {
                    # `%{$h}` / `%$h` inside a hash literal flattens it: `{ %{$row}, id => 7 }` copies and extends
                    if ($item =~ /\A\s*%(?:\{(.+)\}|(\$[A-Za-z_][A-Za-z0-9_]*))\s*\z/s) {
                        push @pairs, '...(' . $self->emit_expr($1 // $2) . ' ?? {})';
                        next;
                    }
                    if ($item =~ /\A(.+?)\s*=>\s*(.+)\z/s) {
                        my ($k, $v) = ($1, $2);
                        $k =~ s/^\s+|\s+$//g;
                        my $k_js = ($k =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/) ? _j($k) : $self->emit_expr($k);
                        push @pairs, "$k_js: " . $self->emit_expr($v);
                    }
                }
                $out .= '({' . join(', ', @pairs) . '})';
                $i = $bend + 1;
                next;
            }
        }

        # Array literal `[ ... ]` — unwrap Perl `[ grep { ... } ... ]` / `[ map { ... } ... ]` list-to-arrayref idioms!
        if (substr($code, $i, 1) eq '[') {
            my ($inner, $end_b) = _read_brackets($code, $i);
            my @raw_elems = Lyn::Compiler::Analyzer::_split_args($inner);
            if (@raw_elems == 1 && $raw_elems[0] =~ /\A\s*\@(?:\{(.+)\}|(\$[A-Za-z_][A-Za-z0-9_]*))\s*\z/s) {
                $out .= '[...(' . $self->emit_expr($1 // $2) . ' ?? [])]';
            } elsif (@raw_elems == 1 && $raw_elems[0] =~ /\A(?:map|grep)\s*\{|\A(?:sort|reverse|keys|values|split)\s*\(|\A\@[\{\$]/) {
                $out .= $self->emit_expr($raw_elems[0]);
            } else {
                # `@{$list}` / `@$list` among other elements flattens it: `[ @{$rows}, $new ]` copies and appends
                my @elems = map {
                    /\A\s*\@(?:\{(.+)\}|(\$[A-Za-z_][A-Za-z0-9_]*))\s*\z/s
                        ? '...(' . $self->emit_expr($1 // $2) . ' ?? [])'
                        : $self->emit_expr($_)
                } @raw_elems;
                $out .= '[' . join(', ', @elems) . ']';
            }
            $i = $end_b;
            next;
        }

        # Parenthesized sub-expression `( ... )`
        if (substr($code, $i, 1) eq '(') {
            my ($inner, $end_p) = _read_parens($code, $i);
            $out .= '(' . $self->emit_expr($inner) . ')';
            $i = $end_p;
            next;
        }

        # Numbers (keep float dot intact!)
        if ($rest =~ /\A(\d+(?:\.\d+)?)/) {
            $out .= $1;
            $i += length($1);
            next;
        }

        # Special case `exists($h->{k})`
        if ($rest =~ /\Aexists\s*\(/) {
            my ($args_str, $end_p) = _read_parens($code, $i + length($&) - 1);
            $args_str =~ s/^\s+|\s+$//g;
            if ($args_str =~ /\A(.+?)->\{([^{}]+)\}\z/s) {
                my ($obj_raw, $k_raw) = ($1, $2);
                $k_raw =~ s/^\s+|\s+$//g;
                my $k_js = ($k_raw =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/) ? _j($k_raw) : $self->emit_expr($k_raw);
                $self->{used_pl}{exists} = 1;
                $out .= '__pe.pl.exists(' . $self->emit_expr($obj_raw) . ', ' . $k_js . ')';
                $i = $end_p;
                next;
            }
        }

        # `Lyn::Permissions->allowed(...)` / `Lyn::Permissions::allowed(...)` / `Permissions->allowed(...)`
        if ($rest =~ /\A(?:Lyn::)?Permissions(?:->|::)allowed\s*\(/) {
            my ($args_str, $end_p) = _read_parens($code, $i + length($&) - 1);
            my @a_js = map { $self->emit_expr($_) } Lyn::Compiler::Analyzer::_split_args($args_str);
            $self->{used_pl}{is_allowed} = 1;
            $out .= '__pe.pl.is_allowed(' . ($a_js[0] // '""') . ')';
            $i = $end_p;
            next;
        }

        # Function call `name(...)`
        if ($rest =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*\(/) {
            my $fn = $1;
            my ($args_str, $end_p) = _read_parens($code, $i + length($&) - 1);
            my @a_js = map { $self->emit_expr($_) } Lyn::Compiler::Analyzer::_split_args($args_str);

            if ($self->{server_fns}{$fn}) {
                $self->{used_modules}{server} = 1;
                $self->{needs_async} = 1;
                $out .= 'await __lyn.callServer(' . _j($fn) . ', [' . join(', ', @a_js) . '])';
            } elsif ($self->{browser_fns}{$fn}) {
                $out .= "__pe.fn.$fn(" . join(', ', @a_js) . ')';
            } elsif (my $pl_name = $PL_FUNCS{$fn}) {
                $self->{used_pl}{$pl_name} = 1;
                $out .= "__pe.pl.$pl_name(" . join(', ', @a_js) . ')';
            } else {
                $out .= "$fn(" . join(', ', @a_js) . ')';
            }
            $i = $end_p;
            next;
        }

        # Keywords & word operators
        if ($rest =~ /\A(undef|true|false|eq|ne|lt|gt|le|ge|and|or|not)\b/) {
            my $kw = $1;
            my %map = (
                undef => 'null', true => 'true', false => 'false',
                eq => '===', ne => '!==', lt => '<', gt => '>', le => '<=', ge => '>=',
                and => '&&', or => '||', not => '!',
            );
            $out .= $map{$kw};
            $i += length($kw);
            next;
        }

        # Bare identifier (e.g. `window`, `document`, `JSON`)
        if ($rest =~ /\A([A-Za-z_][A-Za-z0-9_]*)/) {
            $out .= $1;
            $i += length($1);
            next;
        }

        # Multi-char Perl operators
        if ($rest =~ /\A(\/\/|\.=|==|!=|<=|>=|&&|\|\||\+\+|--|\+=|-=|\*=|\/=)/) {
            my $op = $1;
            if ($op eq '//')    { $out .= '??'; }
            elsif ($op eq '.=') { $out .= '+='; }
            elsif ($op eq '==') { $out .= '==='; }
            elsif ($op eq '!=') { $out .= '!=='; }
            else                { $out .= $op; }
            $i += length($op);
            next;
        }

        # Perl `.` string concatenation -> `+` (with spaces)
        if (substr($code, $i, 1) eq '.') {
            $out .= ' + ';
            $i++;
            next;
        }

        $out .= substr($code, $i, 1);
        $i++;
    }

    return $out;
}

sub emit_jsx_vnode ($self, $node) {
    $self->{used_modules}{blocks} = 1;
    my $t = $node->{type};

    if ($t eq 'text') {
        return _j(_decode_entities($node->{text}));
    }
    if ($t eq 'expr') {
        return $self->emit_expr($node->{code});
    }
    if ($t eq 'fragment') {
        my @kids = map { $self->emit_jsx_vnode($_) } @{ $node->{children} };
        return '__pe.frag(' . join(', ', @kids) . ')';
    }
    if ($t eq 'element') {
        my ($perm_attr, @rest_attrs);
        for my $a (@{ $node->{attrs} }) {
            if ($a->{name} eq 'permission' && !defined($perm_attr)) {
                $perm_attr = $a;
            } else {
                push @rest_attrs, $a;
            }
        }
        my @pairs;
        for my $a (@rest_attrs) {
            my $k = _j($a->{name});
            my $v;
            if ($a->{name} =~ /\Aon[A-Z]/) {
                if ($a->{kind} eq 'expr') {
                    my $h = $self->emit_handler($a->{value}, $a->{name} eq 'onMount' ? 'el' : 'e');
                    $v = $h->{code};
                } else {
                    $v = 'null';
                }
            } elsif ($a->{kind} eq 'string') {
                $v = _j($a->{value});
            } elsif ($a->{kind} eq 'bool') {
                $v = 'true';
            } else {
                $v = $self->emit_expr($a->{value});
            }
            push @pairs, "$k: $v";
        }
        my $attrs_js = @pairs ? '{ ' . join(', ', @pairs) . ' }' : 'null';
        my @kids = map { $self->emit_jsx_vnode($_) } @{ $node->{children} };
        my $vnode = '__pe.h(' . join(', ', _j($node->{tag}), $attrs_js, @kids) . ')';
        if (defined $perm_attr) {
            $self->{used_pl}{is_allowed} = 1;
            my $pjs = $perm_attr->{kind} eq 'string' ? _j($perm_attr->{value}) : $self->emit_expr($perm_attr->{value});
            return "(__pe.pl.is_allowed($pjs) ? ($vnode) : null)";
        }
        return $vnode;
    }
    if ($t eq 'component') {
        $self->{used_modules}{components} = 1;
        my ($perm_attr, @rest_attrs);
        for my $a (@{ $node->{attrs} }) {
            if ($a->{name} eq 'permission' && !defined($perm_attr)) {
                $perm_attr = $a;
            } else {
                push @rest_attrs, $a;
            }
        }
        my @pairs;
        for my $a (@rest_attrs) {
            my $k = _j($a->{name});
            my $v = $a->{kind} eq 'string' ? _j($a->{value})
                  : $a->{kind} eq 'bool'   ? 'true'
                  : ($a->{name} =~ /\Aon[A-Z]/ ? $self->emit_handler($a->{value})->{code} : $self->emit_expr($a->{value}));
            push @pairs, "$k: $v";
        }
        if (@{ $node->{children} }) {
            my @kids = map { $self->emit_jsx_vnode($_) } @{ $node->{children} };
            push @pairs, '"children": __pe.frag(' . join(', ', @kids) . ')';
        }
        my $vnode = '__pe.comp(' . _j($node->{name}) . ', { ' . join(', ', @pairs) . ' })';
        if (defined $perm_attr) {
            $self->{used_pl}{is_allowed} = 1;
            my $pjs = $perm_attr->{kind} eq 'string' ? _j($perm_attr->{value}) : $self->emit_expr($perm_attr->{value});
            return "(__pe.pl.is_allowed($pjs) ? ($vnode) : null)";
        }
        return $vnode;
    }
    return 'null';
}

sub _var_ref ($self, $vn) {
    return "\$$vn" if $self->{locals}{$vn};
    return "s.$vn" if $self->{state_vars}{$vn};
    if (exists $self->{derived_vars}{$vn}) {
        return '(' . $self->emit_expr($self->{derived_vars}{$vn}) . ')';
    }
    return "p.$vn" if $self->{prop_vars}{$vn};
    if (exists $self->{call_runners}{$vn}) {
        $self->{used_modules}{call} = 1;
        return "(...__a) => s.__call($self->{call_runners}{$vn}, ...__a)";
    }
    return "\$$vn";
}

sub _emit_interpolated_string ($self, $inner) {
    my @parts;
    my $pos = 0;
    while ($inner =~ /(?<!\\)\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*)(?:->\{([A-Za-z0-9_-]+)\})?)/g) {
        my $s = $-[0];
        my $e = $+[0];
        if ($s > $pos) {
            push @parts, _j(_unescape_dq(substr($inner, $pos, $s - $pos)));
        }
        my $vname = $1 // $2;
        my $key   = $3;
        $self->{used_pl}{str} = 1;
        my $ref = $self->_var_ref($vname);
        $ref = "($ref?.[" . _j($key) . "] ?? null)" if defined $key;
        push @parts, "__pe.pl.str($ref)";
        $pos = $e;
    }
    if ($pos < length($inner)) {
        push @parts, _j(_unescape_dq(substr($inner, $pos)));
    }
    return '""' unless @parts;
    return @parts == 1 ? $parts[0] : '(' . join(' + ', @parts) . ')';
}

sub _unescape_dq ($s) {
    $s =~ s/\\n/\n/g;
    $s =~ s/\\t/\t/g;
    $s =~ s/\\r/\r/g;
    $s =~ s/\\"/"/g;
    $s =~ s/\\\$/\$/g;
    $s =~ s/\\\\/\\/g;
    return $s;
}

sub _read_str ($code, $start, $q) {
    my $len = length($code);
    my $i = $start + 1;
    while ($i < $len) {
        my $c = substr($code, $i, 1);
        if ($c eq '\\') { $i += 2; next; }
        $i++;
        last if $c eq $q;
    }
    return (substr($code, $start, $i - $start), $i);
}

sub _read_parens ($code, $open_pos) {
    return _read_delim($code, $open_pos, '(', ')');
}

sub _read_brackets ($code, $open_pos) {
    return _read_delim($code, $open_pos, '[', ']');
}

sub _read_delim ($code, $open_pos, $open, $close) {
    my $len = length($code);
    my $depth = 0;
    my $i = $open_pos;
    while ($i < $len) {
        my $c = substr($code, $i, 1);
        if ($c eq "'" || $c eq '"') {
            my (undef, $ni) = _read_str($code, $i, $c);
            $i = $ni;
            next;
        }
        if ($c eq $open)     { $depth++; }
        elsif ($c eq $close) {
            $depth--;
            return (substr($code, $open_pos + 1, $i - $open_pos - 1), $i + 1) if $depth == 0;
        }
        $i++;
    }
    return (substr($code, $open_pos + 1), $len);
}

sub _emit_if_chain ($self, $st, $as_return) {
    my $pos = 0;
    my $len = length($st);
    my $out = '';

    while ($pos < $len) {
        $pos++ while $pos < $len && substr($st, $pos, 1) =~ /[ \t\r\n]/;
        last if $pos >= $len;
        my $rest = substr($st, $pos);

        if ($rest =~ /\A(if|unless|elsif)\s*\(/) {
            my $kw = $1;
            my $p_open = $pos + index($&, '(');
            my ($cond_raw, $after_p) = _read_parens($st, $p_open);
            $after_p++ while $after_p < $len && substr($st, $after_p, 1) =~ /[ \t\r\n]/;
            return undef unless $after_p < $len && substr($st, $after_p, 1) eq '{';
            my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($st, $after_p);
            return undef if $bend < 0;
            my $body_raw = substr($st, $after_p + 1, $bend - $after_p - 1);

            $self->{used_pl}{truthy} = 1;
            my $cond_js = $self->emit_expr($cond_raw);
            my $c_expr  = $kw eq 'unless' ? "!__pe.pl.truthy($cond_js)" : "__pe.pl.truthy($cond_js)";
            my $head    = $kw eq 'elsif' ? ' else if ' : 'if ';
            $out .= "${head}($c_expr) { " . $self->emit_block_body($body_raw, return_last => $as_return) . ' }';
            $pos = $bend + 1;
        } elsif ($rest =~ /\Aelse\s*\{/) {
            my $b_open = $pos + index($&, '{');
            my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($st, $b_open);
            return undef if $bend < 0;
            my $body_raw = substr($st, $b_open + 1, $bend - $b_open - 1);
            $out .= ' else { ' . $self->emit_block_body($body_raw, return_last => $as_return) . ' }';
            $pos = $bend + 1;
        } else {
            return undef;
        }
    }
    return $out;
}

sub _read_list_target ($code, $pos) {
    my $len = length($code);
    return (undef, $pos) if $pos >= $len;
    my $rest = substr($code, $pos);

    if ($rest =~ /\A(map|grep)\s*\{/) {
        my $bstart = $pos + index($&, '{');
        my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $bstart);
        if ($bend > $bstart) {
            my $next_pos = $bend + 1;
            $next_pos++ while $next_pos < $len && substr($code, $next_pos, 1) =~ /[ \t\r\n]/;
            my (undef, $end_pos) = _read_list_target($code, $next_pos);
            return (substr($code, $pos, $end_pos - $pos), $end_pos);
        }
    }
    if ($rest =~ /\A\@\{/) {
        my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $pos + 1);
        return (substr($code, $pos, $bend - $pos + 1), $bend + 1) if $bend > $pos;
    }
    if ($rest =~ /\A\(/) {
        my (undef, $end_p) = _read_parens($code, $pos);
        return (substr($code, $pos, $end_p - $pos), $end_p);
    }
    if ($rest =~ /\A\@\$[A-Za-z_][A-Za-z0-9_]*/) {
        return ($&, $pos + length($&));
    }
    if ($rest =~ /\A\$[A-Za-z_][A-Za-z0-9_]*/) {
        my $end = $pos + length($&);
        while ($end < $len && substr($code, $end) =~ /\A->/) {
            my $after = substr($code, $end + 2);
            if ($after =~ /\A\{/) {
                my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $end + 2);
                last if $bend < 0;
                $end = $bend + 1;
            } elsif ($after =~ /\A\[/) {
                my (undef, $eb) = _read_brackets($code, $end + 2);
                $end = $eb;
            } else {
                last;
            }
        }
        return (substr($code, $pos, $end - $pos), $end);
    }
    return (undef, $pos);
}

sub _balanced_parens ($s) {
    my $d = 0;
    for my $c (split //, $s) {
        $d++ if $c eq '(';
        $d-- if $c eq ')';
        return 0 if $d < 0;
    }
    return $d == 0;
}

sub _balanced_braces ($s) {
    my $d = 0;
    for my $c (split //, $s) {
        $d++ if $c eq '{';
        $d-- if $c eq '}';
        return 0 if $d < 0;
    }
    return $d == 0;
}

sub _split_ternary ($code) {
    my ($pd, $bd, $sd, $q_pos, $td) = (0, 0, 0, -1, 0);
    my $len = length($code);
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($code, $i, 1);
        if ($c eq "'" || $c eq '"') {
            my (undef, $ni) = _read_str($code, $i, $c);
            $i = $ni - 1;
            next;
        }
        if ($c eq '(')    { $pd++; }
        elsif ($c eq ')') { $pd-- if $pd > 0; }
        elsif ($c eq '{') { $bd++; }
        elsif ($c eq '}') { $bd-- if $bd > 0; }
        elsif ($c eq '[') { $sd++; }
        elsif ($c eq ']') { $sd-- if $sd > 0; }
        elsif ($pd == 0 && $bd == 0 && $sd == 0) {
            if ($c eq '?' && substr($code, $i, 2) ne '?.') {
                $q_pos = $i if $q_pos < 0;
                $td++;
            } elsif ($c eq ':' && substr($code, $i, 2) ne '::' && $q_pos >= 0) {
                $td--;
                if ($td == 0) {
                    return (
                        substr($code, 0, $q_pos),
                        substr($code, $q_pos + 1, $i - $q_pos - 1),
                        substr($code, $i + 1),
                    );
                }
            }
        }
    }
    return (undef, undef, undef);
}

1;
