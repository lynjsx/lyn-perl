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
        my ($inner, $kw, $cond) = ($1, $2, $3);
        my $c_js = $kw eq 'unless' ? '!(' . $self->emit_cond($cond) . ')' : $self->emit_cond($cond);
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

    # `$count->{$k}++`: a missing key counts from 0 (JS's ++ would make it NaN) and "5" is the number 5. When the
    # statement's value is returned, it is the one before.
    if ($st =~ /\A(?<lhs>$ASSIGN_LHS_RE)(?<=[\}\]])\s*(?<op>\+\+|--)\z/) {
        my ($lhs, $op) = ($+{lhs}, substr($+{op}, 0, 1));
        (my $once, $lhs) = $self->_subscripts_once($lhs);
        my $js = $self->_transpile_tokens("$lhs =") =~ s/\s+\z//r;
        $js .= ' ' . $self->emit_expr("$lhs $op 1");
        $js = $as_return ? "return (($js) " . ($op eq '+' ? '-' : '+') . ' 1);' : "$js;";
        return $once ? "{ $once$js }" : $js;
    }

    # Assignment `$x = expr` / `$h->{k} .= expr`: Perl's `=` binds looser than `?:`, so emit the right-hand side
    # as its own expression (otherwise `$x = $c ? 1 : 2` would compile as `($x = $c) ? 1 : 2`)
    if ($st =~ /\A(?<lhs>$ASSIGN_LHS_RE)\s*(?<op>=|\.=|\+=|-=|\*\*=|\*=|\/=|%=|x=|\/\/=|\|\|=|&&=)(?![=~>])\s*(?<rhs>.+)\z/s) {
        my ($lhs, $op, $rhs) = @+{qw(lhs op rhs)};
        my $expr;
        if ($op eq '=' || $op eq '//=') {
            my $lhs_js = $self->_transpile_tokens("$lhs $op");
            $lhs_js =~ s/\s+\z//;
            $expr = $lhs_js . ' ' . $self->emit_expr($rhs);
        } else {
            # `$x .= $y` is `$x = $x . ($y)`: the operator with Perl's coercions (JS's += would add "1" and 2 as "12")
            (my $once, $lhs) = $self->_subscripts_once($lhs);
            my $lhs_js = $self->_transpile_tokens("$lhs =");
            $lhs_js =~ s/\s+\z//;
            $expr = $lhs_js . ' ' . $self->emit_expr($lhs . ' ' . substr($op, 0, -1) . " ($rhs)");
            return "{ $once" . ($as_return ? "return ($expr);" : "$expr;") . ' }' if $once;
        }
        return $as_return ? "return ($expr);" : "$expr;";
    }

    my $expr = $self->emit_expr($st);
    return $as_return ? "return $expr;" : "$expr;";
}

# An element that is read and then written (`$h->{f()} += 1`): Perl evaluates its subscripts once, so those that call
# something or change a variable go in a constant first. Returns the constants' JS ("" when none) and the element.
sub _subscripts_once ($self, $lhs) {
    my ($once, $n) = ('', 0);
    $lhs =~ s{->(?<sub>(?<b>\{(?:[^{}]++|(?&b))*\})|\[[^\[\]]*\])}{
        my $sub = $+{sub};
        my $inner = substr($sub, 1, -1);
        if ($inner =~ /\(|\+\+|--/) {
            my $name = '__lyn_k' . $n++;
            $once .= "const \$$name = " . $self->emit_expr($inner) . '; ';
            $self->{locals}{$name} = 1;
            $sub = substr($sub, 0, 1) . "\$$name" . substr($sub, -1);
        }
        "->$sub";
    }gex;
    return ($once, $lhs);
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

    # Binary and unary operators, with Perl's precedence and coercions (see _emit_ops)
    my $ops_js = $self->_emit_ops($code);
    return $ops_js if defined $ops_js;

    # `map { ... } <list>`, `grep { ... } <list>` or `sort { ... } <list>` using matching brace scanner (handles chained map/grep!)
    if ($code =~ /\A(map|grep|sort)\s*\{/) {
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
        return '(' . $self->emit_cond($t_cond) . ' ? (' . $self->emit_expr($t_yes) . ') : (' . $self->emit_expr($t_no) . '))';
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
    # `sort { $a <=> $b } ...`: the block compares $a and $b
    my $params = '($_)';
    if ($op eq 'sort') {
        $self->{locals}{a} = $self->{locals}{b} = 1;
        $params = '($a, $b)';
    }
    my $stmts = Lyn::Compiler::Analyzer::_split_top_statements($block_body);
    my $fn_js;
    if (@$stmts == 1 && $stmts->[0] !~ /\A(?:my|if|return|eval)\b/) {
        my $expr = $stmts->[0];
        $expr =~ s/;\z//;
        $fn_js = "$params => (" . $self->emit_expr($expr) . ')';
    } else {
        $fn_js = "$params => { " . $self->emit_block_body($block_body, return_last => 1) . ' }';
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

        # Nested `map { ... } ...` / `grep { ... } ...` / `sort { ... } ...` inside sub-expressions
        if ($rest =~ /\A(map|grep|sort)\s*\{/) {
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

        # `keys %$h`, `values %{$h}`, `sort keys %$h`, `reverse @$a`, `scalar @$a` without parens: the rest of the
        # expression is their argument (`sort keys %$h` is how Perl code gets a hash's keys in a set order)
        if ($rest =~ /\A(keys|values|sort|reverse|scalar)\s+(?=[\@%\$]|(?:keys|values|sort|reverse|map|grep)\b)/) {
            my $fn = $1;
            $self->{used_pl}{$fn} = 1;
            $out .= "__pe.pl.$fn(" . $self->emit_expr(substr($code, $i + length($&))) . ')';
            $i = $len;
            next;
        }

        # `delete $h->{k}` / `delete $a->[i]`: the key out of the hash (in place, through state's proxy), its value
        if ($rest =~ /\Adelete\s*(?<paren>\(\s*)?(?<target>$ASSIGN_LHS_RE)/) {
            my ($paren, $target, $mlen) = ($+{paren}, $+{target}, length($&));
            my $end = $i + $mlen;
            my $ok = 1;
            if (defined $paren) {
                if (substr($rest, $mlen) =~ /\A(\s*)\)/) { $end += length($1) + 1; } else { $ok = 0; }
            }
            if ($ok && $target =~ /\A(.+)->(\{(?:[^{}]++|(?-1))*\}|\[[^\[\]]*\])\z/s) {
                my ($container, $sub) = ($1, $2);
                my $inner = substr($sub, 1, -1);
                $inner =~ s/^\s+|\s+$//g;
                my $k_js = substr($sub, 0, 1) eq '{' && $inner =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/ ? _j($inner) : $self->emit_expr($inner);
                $self->{used_pl}{delete} = 1;
                $out .= '__pe.pl.delete(' . $self->emit_expr($container) . ", $k_js)";
                $i = $end;
                next;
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
            my $external;
            ($args_str, $external) = Lyn::Compiler::Analyzer::_redirect_args($args_str) if $m eq 'redirect';
            my $arg_js = $self->emit_expr($args_str);
            if ($m eq 'title')    { $out .= "(document.title = $arg_js)"; }
            elsif ($m eq 'head')  { $out .= "__lyn.head($arg_js)"; }
            else {
                my $same = defined($external) ? '!' . $self->emit_cond($external) : 'true';
                $out .= "__lyn.navigate($arg_js, { replace: true, sameOrigin: $same })";
            }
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
            # (the arrow is optional between two subscripts: `$h->{a}{b}`, `$rows->[0]{name}`)
            while ($i < $len && substr($code, $i) =~ (@chain && $chain[-1][0] =~ /\A(?:key|p?idx)\z/ ? qr/\A(->|(?=[\{\[]))/ : qr/\A(->)/)) {
                my $arrow = length($1);
                my $after = substr($code, $i + $arrow);
                if ($after =~ /\A\{/) {
                    my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i + $arrow);
                    my $key_raw = substr($code, $i + $arrow + 1, $bend - $i - $arrow - 1);
                    $key_raw =~ s/^\s+|\s+$//g;
                    # A computed key goes through pl.pk(), so '__proto__' / 'constructor' / 'prototype' from data
                    # are plain keys and `$h->{$k1}{$k2} = $v` can never write into Object.prototype
                    my $key_js;
                    if ($key_raw =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/ && $key_raw !~ /\A(?:__proto__|constructor|prototype)\z/) {
                        $key_js = _j($key_raw);
                    } else {
                        $self->{used_pl}{pk} = 1;
                        $key_js = '__pe.pl.pk(' . ($key_raw =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/ ? _j($key_raw) : $self->emit_expr($key_raw)) . ')';
                    }
                    push @chain, [ 'key', $key_js ];
                    $i = $bend + 1;
                } elsif ($after =~ /\A\[/) {
                    my ($idx_raw, $end_b) = _read_brackets($code, $i + $arrow);
                    my $idx_js = $self->emit_expr($idx_raw);
                    # A literal index as it is; any other (computed, or negative: from the end) as Perl reads it
                    push @chain, [ $idx_raw =~ /\A\s*\d+\s*\z/ ? 'idx' : 'pidx', $idx_js ];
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
                } elsif ($step->[0] eq 'pidx') {
                    my $fn = $is_last_lhs ? 'ix' : 'at';
                    $self->{used_pl}{$fn} = 1;
                    $expr_js = $is_last_lhs ? "${expr_js}[__pe.pl.ix($expr_js, $step->[1])]" : "__pe.pl.at($expr_js, $step->[1])";
                } elsif ($step->[0] eq 'call') {
                    $expr_js = "$expr_js.$step->[1](" . join(', ', @{ $step->[2] }) . ')';
                } elsif ($step->[0] eq 'prop') {
                    $expr_js = "$expr_js.$step->[1]";
                }
            }
            $out .= $expr_js;
            next;
        }

        # Hash literal `{ k => v, ... }` (using `=>`). A JS object literal lists integer-like keys first ({ b => 1,
        # 10 => 2 } would loop as 10, b), so a literal with keys out of that order, computed keys or `%$h` spreads is
        # built by __pe.php.object(), which keeps the keys in the order written (a Perl hash has none of its own:
        # this is the browser's, as with the order the server's JSON gives)
        if (substr($code, $i, 1) eq '{') {
            my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i);
            if ($bend > $i) {
                my $inner = substr($code, $i + 1, $bend - $i - 1);
                my @items;
                my ($ordered, $seen_name, $last_index) = (0, 0, -1);
                for my $item (Lyn::Compiler::Analyzer::_split_args($inner)) {
                    # `%{$h}` / `%$h` inside a hash literal flattens it: `{ %{$row}, id => 7 }` copies and extends
                    if ($item =~ /\A\s*%(?:\{(.+)\}|(\$[A-Za-z_][A-Za-z0-9_]*))\s*\z/s) {
                        push @items, [ 'spread', $self->emit_expr($1 // $2) ];
                        $ordered = 1;
                        next;
                    }
                    if ($item =~ /\A(.+?)\s*=>\s*(.+)\z/s) {
                        my ($k, $v) = ($1, $2);
                        $k =~ s/^\s+|\s+$//g;
                        my ($k_js, $name);
                        if ($k =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/) {
                            ($k_js, $name) = (_j($k), $k);
                        } else {
                            $k_js = $self->emit_expr($k);
                            if ($k_js =~ /\A"(?:[^"\\]|\\.)*"\z/s) {
                                $name = $JSON->decode($k_js);
                            } elsif ($k_js =~ /\A(?:0|[1-9]\d*)\z/) {
                                $name = $k_js;
                            } else {
                                $self->{used_pl}{pk} = 1;
                                $k_js = "__pe.pl.pk($k_js)";
                                $ordered = 1;
                            }
                        }
                        if (defined $name && $name =~ /\A(?:__proto__|constructor|prototype)\z/) {
                            # never a JS object literal's key: "__proto__" there would set the prototype
                            $self->{used_pl}{pk} = 1;
                            $k_js = '__pe.pl.pk(' . _j($name) . ')';
                            $ordered = 1;
                        } elsif (defined $name) {
                            if ($name =~ /\A(?:0|[1-9]\d*)\z/ && (length($name) < 10 || $name < 4294967295)) {
                                $ordered = 1 if $seen_name || $name <= $last_index;
                                $last_index = $name;
                            } else {
                                $seen_name = 1;
                            }
                        }
                        push @items, [ 'pair', $k_js, $self->emit_expr($v) ];
                    }
                }
                if ($ordered) {
                    $out .= '__pe.php.object([' . join(', ', map {
                        $_->[0] eq 'spread' ? "...__pe.php.entries($_->[1] ?? {})" : "[$_->[1], $_->[2]]"
                    } @items) . '])';
                } else {
                    $out .= '({' . join(', ', map {
                        $_->[0] eq 'spread' ? "...($_->[1] ?? {})" : "$_->[1]: $_->[2]"
                    } @items) . '})';
                }
                $i = $bend + 1;
                next;
            }
        }

        # Array literal `[ ... ]` — unwrap Perl `[ grep { ... } ... ]` / `[ map { ... } ... ]` list-to-arrayref idioms!
        if (substr($code, $i, 1) eq '[') {
            my ($inner, $end_b) = _read_brackets($code, $i);
            my @raw_elems = Lyn::Compiler::Analyzer::_split_args($inner);
            # `[ @$a == 3, keys(%$h) > 1 ]`: an operator's operands are in scalar context, not lists to flatten
            my $is_op = sub ($el) { my $ops = _scan_ops($el); return $ops && @$ops };
            if (@raw_elems == 1 && $raw_elems[0] =~ /\A\s*\@(?:\{(.+)\}|(\$[A-Za-z_][A-Za-z0-9_]*))\s*\z/s) {
                $out .= '[...(' . $self->emit_expr($1 // $2) . ' ?? [])]';
            } elsif (@raw_elems == 1 && !$is_op->($raw_elems[0]) && $raw_elems[0] =~ /\A(?:map|grep|sort)\s*\{|\A(?:sort|reverse|keys|values|split)\s*\(|\A(?:sort|reverse|keys|values)\s+(?=[\@%]|[a-z])|\A\@[\{\$]/) {
                $out .= $self->emit_expr($raw_elems[0]);
            } else {
                # `@{$list}` / `@$list` among other elements flattens it: `[ @{$rows}, $new ]` copies and appends
                # `[ $v, sort keys %$h ]`: a list operator's list flattens into it too
                my @elems = map {
                    /\A\s*\@(?:\{(.+)\}|(\$[A-Za-z_][A-Za-z0-9_]*))\s*\z/s
                        ? '...(' . $self->emit_expr($1 // $2) . ' ?? [])'
                        : !$is_op->($_) && /\A\s*(?:(?:map|grep|sort)\s*\{|(?:sort|reverse|keys|values)\b)/
                        ? '...(' . $self->emit_expr($_) . ')'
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
    # One subscript of a longer chain: "$h->{a}{b}", "$rows->[0]{name}", "$h->{$k}->[1]"
    my $sub = qr/\{(?:[A-Za-z_][A-Za-z0-9_]*|\d+|\$[A-Za-z_][A-Za-z0-9_]*|'[^'\\]*')\}|\[(?:-?\d+|\$[A-Za-z_][A-Za-z0-9_]*)\]/;
    while ($inner =~ /(?<!\\)\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*)(?:->\{([A-Za-z0-9_-]+|\$[A-Za-z_][A-Za-z0-9_]*)\}(?!(?:->)?$sub)|(->$sub(?:(?:->)?$sub)*))?)/g) {
        my $s = $-[0];
        my $e = $+[0];
        if (defined(my $chain = $4)) {
            my $expr = "\$$2$chain";
            push @parts, _j(_unescape_dq(substr($inner, $pos, $s - $pos))) if $s > $pos;
            $self->{used_pl}{str} = 1;
            push @parts, '__pe.pl.str(' . $self->emit_expr($expr) . ')';
            $pos = $e;
            next;
        }
        if ($s > $pos) {
            push @parts, _j(_unescape_dq(substr($inner, $pos, $s - $pos)));
        }
        my $vname = $1 // $2;
        my $key   = $3;
        $self->{used_pl}{str} = 1;
        my $ref = $self->_var_ref($vname);
        if (defined $key && $key =~ /\A\$(.+)\z/) { # "$h->{$k}"
            $self->{used_pl}{pk} = 1;
            $ref = "($ref?.[__pe.pl.pk(" . $self->_var_ref($1) . ")] ?? null)";
        } elsif (defined $key) {
            $ref = "($ref?.[" . _j($key) . "] ?? null)";
        }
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

            my $cond_js = $self->emit_cond($cond_raw);
            my $c_expr  = $kw eq 'unless' ? "!($cond_js)" : $cond_js;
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

    if ($rest =~ /\A(map|grep|sort)\s*\{/) {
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

# ---------------------------------------------------------------------------------------------------------------
# Operators. Perl's operators coerce their operands (`==` and `<` compare numbers, `eq` and `lt` strings, `.` joins
# strings, `+` adds numbers, `||` and `&&` go by Perl's truthiness), JS's don't: "10" == 10.0 is true in Perl and
# "10" === 10 false in JS, "abc" == 0 is true in Perl, 1 . 2 is "12". So a binary operator is compiled with its
# operands converted as Perl converts them (__pe.pl.num / __pe.pl.str / __pe.pl.truthy). A comparison gives 1 or ""
# as in Perl (so "$a == $b" reads "1" or "" in the browser too); inside a condition, a plain JS boolean.

# Binding of each binary operator, loosest first (perlop). 2 is the ternary, which emit_expr splits itself.
my %OP_LEVEL = (
    'or' => 0, 'xor' => 0,
    'and' => 1,
    '?' => 2, ':' => 2,
    '||' => 3, '//' => 3,
    '&&' => 4,
    '==' => 5, '!=' => 5, '<=>' => 5, 'eq' => 5, 'ne' => 5, 'cmp' => 5,
    '<' => 6, '>' => 6, '<=' => 6, '>=' => 6, 'lt' => 6, 'gt' => 6, 'le' => 6, 'ge' => 6,
    '+' => 7, '-' => 7, '.' => 7,
    '*' => 8, '/' => 8, '%' => 8, 'x' => 8,
    '**' => 9,
);

# Named operators that take the rest of the expression as their argument list when written without parens: the
# operators to their right belong to that list
my %LIST_WORDS = map { $_ => 1 } qw(
    map grep sort reverse keys values join push pop shift unshift splice return print printf die warn my our local
    sub qw q qq defined ref scalar lc uc lcfirst ucfirst length chomp chop chr ord int abs exists delete each do
    eval if unless while until for foreach split sprintf wantarray
);

# The top-level binary operators of a Perl expression, as [position, operator]; undef when it has something this
# compiler leaves to the token translator (assignments, commas, regex binding, ranges, bitwise operators).
sub _scan_ops ($code) {
    my @ops;
    my $len = length($code);
    my $i = 0;
    my $operand = 1; # an operand comes next (so `-` and `!` are unary, `/` starts a regex, `%` a hash)
    while ($i < $len) {
        my $c = substr($code, $i, 1);
        if ($c =~ /\s/) { $i++; next; }
        my $rest = substr($code, $i);
        if ($c eq "'" || $c eq '"') {
            (undef, $i) = _read_str($code, $i, $c);
            $operand = 0;
            next;
        }
        if ($c eq '(' || $c eq '[') {
            (undef, $i) = _read_delim($code, $i, $c, $c eq '(' ? ')' : ']');
            $operand = 0;
            next;
        }
        if ($c eq '{') {
            my $e = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i);
            return undef if $e < 0;
            $i = $e + 1;
            $operand = 0;
            next;
        }
        if ($rest =~ /\A->\s*(?=[\{\[\(])/) {
            $i += length($&);
            next; # the subscript or call is skipped next
        }
        if ($rest =~ /\A->\s*[A-Za-z_]\w*/) {
            $i += length($&);
            $operand = 0;
            next;
        }
        if ($operand) {
            if ($rest =~ /\A__lyn_jsx__\(\d+\)/) {
                $i += length($&);
                $operand = 0;
                next;
            }
            if ($rest =~ /\A(?:\$\#?|[\@%])\{/) {
                my $e = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i + length($&) - 1);
                return undef if $e < 0;
                $i = $e + 1;
                $operand = 0;
                next;
            }
            if ($rest =~ /\A(?:\$\#?|[\@%])\$*[A-Za-z_]\w*(?:::\w+)*/ || $rest =~ /\A\$[\@_!0-9]/) {
                $i += length($&);
                $operand = 0;
                next;
            }
            if ($rest =~ /\A(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|(?:\d[\d_]*(?:\.(?!\.)\d*)?|\.\d+)(?:[eE][-+]?\d+)?)/) {
                $i += length($&);
                $operand = 0;
                next;
            }
            if ($rest =~ /\A[A-Za-z_]\w*(?:::\w+)*/) {
                my $w = $&;
                my $after = substr($code, $i + length($w));
                return undef if $after =~ /\A\s*=>/; # a list of pairs
                if ($w eq 'not') {
                    $i += 3;
                    next;
                }
                if ($after =~ /\A\s*\(/) { # a call: its parens are skipped next
                    $i += length($w);
                    next;
                }
                last if $LIST_WORDS{$w}; # the rest is its argument list
                $i += length($w);
                $operand = 0;
                next;
            }
            if ($rest =~ /\A(?:\+\+|--)/) { $i += 2; next; }
            if ($c eq '!' || $c eq '-' || $c eq '+' || $c eq '\\') { $i++; next; }
            if ($c eq '/') { # a regex
                my $j = $i + 1;
                while ($j < $len && substr($code, $j, 1) ne '/') { $j += substr($code, $j, 1) eq '\\' ? 2 : 1; }
                return undef if $j >= $len;
                $i = $j + 1;
                $i++ while $i < $len && substr($code, $i, 1) =~ /[a-z]/;
                $operand = 0;
                next;
            }
            return undef;
        }
        # An operator: assignments, lists, regex binding, ranges and bitwise ones are left to the token translator
        return undef if $rest =~ /\A(?:\*\*=|\|\|=|&&=|\/\/=|<<=?|>>=?|[-+*\/.%|&^]=|x=|=~|!~|=>|=(?!=)|[,;^~]|&(?!&)|\|(?!\|)|\.\.)/;
        if ($rest =~ /\A(?:\+\+|--)/) {
            $i += 2;
            next;
        }
        if ($rest =~ /\A(<=>|\*\*|==|!=|<=|>=|&&|\|\||\/\/|[-+*\/%.<>?]|:(?!:))/
            || $rest =~ /\A(eq|ne|lt|gt|le|ge|cmp|and|or|xor)(?![\w])/
            || $rest =~ /\A(x)(?=[\s\d\$(])/) {
            push @ops, [ $i, $1 ];
            $i += length($1);
            $operand = 1;
            next;
        }
        return undef;
    }
    return \@ops;
}

# A condition: JS true or false
sub emit_cond ($self, $raw) {
    my $js = $self->_emit_ops($raw, 1);
    return $js if defined $js;
    $self->{used_pl}{truthy} = 1;
    return '__pe.pl.truthy(' . $self->emit_expr($raw) . ')';
}

# The expression compiled by its loosest operator, or undef when it has none this handles. $bool: as a condition.
sub _emit_ops ($self, $code, $bool = 0) {
    $code =~ s/^\s+|\s+$//g;
    while ($code =~ /\A\((.*)\)\z/s && _balanced_parens($1)) {
        $code = $1;
        $code =~ s/^\s+|\s+$//g;
    }
    my $ops = _scan_ops($code);
    return undef unless $ops;
    my $split = sub ($op) {
        my $l = substr($code, 0, $op->[0]);
        my $r = substr($code, $op->[0] + length($op->[1]));
        return $self->_emit_binop($op->[1], $l, $r, $bool);
    };
    my $loosest = sub ($level) {
        my @at = grep { $OP_LEVEL{ $_->[1] } == $level } @$ops;
        return @at ? $at[-1] : undef; # left-associative: the last one
    };
    for my $level (0, 1) {
        my $op = $loosest->($level);
        return $split->($op) if $op;
    }
    if ($code =~ /\Anot\b\s*(.*)\z/s) {
        return $self->_emit_not($1, $bool);
    }
    return undef if grep { $OP_LEVEL{ $_->[1] } == 2 } @$ops; # the ternary: emit_expr splits it
    for my $level (3 .. 8) {
        my $op = $loosest->($level);
        return $split->($op) if $op;
    }
    if ($code =~ /\A!(?![=~])\s*(.*)\z/s) {
        return $self->_emit_not($1, $bool);
    }
    if ($code =~ /\A-(?![-=])\s*(.*)\z/s && length($1)) {
        my $inner = $1;
        my $js = $inner =~ /\A\d+(?:\.\d+)?(?:[eE][-+]?\d+)?\z/ ? "-$inner" : do {
            $self->{used_pl}{neg} = 1;
            '__pe.pl.neg(' . $self->emit_expr($inner) . ')';
        };
        return $bool ? $self->_truthy($js) : $js;
    }
    my @pow = grep { $_->[1] eq '**' } @$ops;
    return $split->($pow[0]) if @pow; # right-associative: the first one
    return undef;
}

sub _truthy ($self, $js) {
    $self->{used_pl}{truthy} = 1;
    return "__pe.pl.truthy($js)";
}

sub _emit_not ($self, $operand, $bool) {
    my $c = $self->emit_cond($operand);
    return $bool ? "!$c" : "($c ? \"\" : 1)";
}

# An operand as a number (a numeric literal as it is)
# JS that is already a number / a string: a literal, or what an operator or a helper below gives
my $NUM_JS = qr/\A(?:-?(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][-+]?\d+)?|__pe\.pl\.(?:num|div|mod|ncmp|int|abs|length|index|rindex|sum)\(.*\))\z/s;
my $STR_JS = qr/\A(?:"(?:[^"\\]|\\.)*"|__pe\.pl\.(?:str|rep|uc|lc|ucfirst|lcfirst|trim|chomp|join|substr|sprintf)\(.*\))\z/s;

sub _num ($self, $raw) {
    my $js = $self->emit_expr($raw);
    return $js if ($self->{kind}{$js} // '') eq 'num' || ($js =~ $NUM_JS && _balanced_parens($js));
    $self->{used_pl}{num} = 1;
    return "__pe.pl.num($js)";
}

# An operand: in scalar context, so an array, a hash or a list of keys, values or matches is its count
# (`@$a == @$b` compares two lengths, not two references)
sub _operand ($self, $raw) {
    my $js = $self->emit_expr($raw);
    my $code = $raw =~ s/^\s+|\s+$//gr;
    while ($code =~ /\A\((.*)\)\z/s && _balanced_parens($1)) {
        $code = $1 =~ s/^\s+|\s+$//gr;
    }
    return $js unless $code =~ /\A[\@%](?:\$*[A-Za-z_]\w*|(\{(?:[^{}]++|(?1))*\}))\z/ || $code =~ /\A(?:keys|values|grep|map)\b/;
    $self->{used_pl}{scalar} = 1;
    return "__pe.pl.scalar($js)";
}

# An operand as a string (a string literal as it is)
sub _str ($self, $raw) {
    my $js = $self->_operand($raw);
    return $js if ($self->{kind}{$js} // '') eq 'str' || ($js =~ $STR_JS && _balanced_parens($js));
    $self->{used_pl}{str} = 1;
    return "__pe.pl.str($js)";
}

my %NUM_CMP = ('==' => '===', '!=' => '!==', '<' => '<', '>' => '>', '<=' => '<=', '>=' => '>=');
my %STR_CMP = (lt => '<', gt => '>', le => '<=', ge => '>=');

sub _emit_binop ($self, $op, $l, $r, $bool) {
    my $test; # a comparison: JS true/false
    my $js;   # anything else: a Perl value
    if ($op eq 'or' || $op eq '||') {
        return '(' . $self->emit_cond($l) . ' || ' . $self->emit_cond($r) . ')' if $bool;
        $self->{used_pl}{tv} = 1;
        return '(__pe.pl.tv(' . $self->_operand($l) . ') ?? (' . $self->emit_expr($r) . '))';
    }
    if ($op eq 'and' || $op eq '&&') {
        return '(' . $self->emit_cond($l) . ' && ' . $self->emit_cond($r) . ')' if $bool;
        $self->{used_pl}{fv} = 1;
        return '((__pe.pl.fv(' . $self->_operand($l) . ') ?? { v: (' . $self->emit_expr($r) . ') }).v)';
    }
    if ($op eq 'xor') {
        $test = '(' . $self->emit_cond($l) . ' !== ' . $self->emit_cond($r) . ')';
    } elsif ($op eq '//') {
        $js = '(' . $self->emit_expr($l) . ' ?? (' . $self->emit_expr($r) . '))';
    } elsif ($op eq '==' || $op eq '!=' || $op eq 'eq' || $op eq 'ne') {
        # With a literal on one side, a plain JS comparison; otherwise __pe.pl.neq / seq, which compare two
        # references (DOM elements, events, hashes) by identity, as Perl compares their addresses
        my $numeric = $op eq '==' || $op eq '!=';
        my ($lj, $rj) = $numeric ? ($self->_num($l), $self->_num($r)) : ($self->_str($l), $self->_str($r));
        my $lit = $numeric ? qr/\A-?(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][-+]?\d+)?\z/ : qr/\A"(?:[^"\\]|\\.)*"\z/s;
        if ($lj =~ $lit || $rj =~ $lit) {
            $test = "($lj " . ($op eq '==' || $op eq 'eq' ? '===' : '!==') . " $rj)";
        } else {
            my $fn = $numeric ? 'neq' : 'seq';
            $self->{used_pl}{$fn} = 1;
            $test = ($op eq '!=' || $op eq 'ne' ? '!' : '') . "__pe.pl.$fn(" . $self->_operand($l) . ', ' . $self->_operand($r) . ')';
        }
    } elsif (my $num_op = $NUM_CMP{$op}) {
        $test = '(' . $self->_num($l) . " $num_op " . $self->_num($r) . ')';
    } elsif (my $str_op = $STR_CMP{$op}) {
        $self->{used_pl}{scmp} = 1;
        $test = '(__pe.pl.scmp(' . $self->_operand($l) . ', ' . $self->_operand($r) . ") $str_op 0)";
    } elsif ($op eq '<=>' || $op eq 'cmp') {
        my $fn = $op eq 'cmp' ? 'scmp' : 'ncmp';
        $self->{used_pl}{$fn} = 1;
        $js = "__pe.pl.$fn(" . $self->_operand($l) . ', ' . $self->_operand($r) . ')';
    } elsif ($op eq '.') {
        $js = '(' . $self->_str($l) . ' + ' . $self->_str($r) . ')';
        $self->{kind}{$js} = 'str';
    } elsif ($op eq '+' || $op eq '-' || $op eq '*' || $op eq '**') {
        $js = '(' . $self->_num($l) . " $op " . $self->_num($r) . ')';
        $self->{kind}{$js} = 'num';
    } else {
        my $fn = { '/' => 'div', '%' => 'mod', 'x' => 'rep' }->{$op};
        $self->{used_pl}{$fn} = 1;
        $js = "__pe.pl.$fn(" . $self->_operand($l) . ', ' . $self->_operand($r) . ')';
    }
    if (defined $test) {
        return $bool ? $test : "($test ? 1 : \"\")";
    }
    return $bool ? $self->_truthy($js) : $js;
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
