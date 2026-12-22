package Lyn::Compiler::PerlToJs;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
use Lyn::Errors;
use Lyn::Compiler::Flow;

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

# Perl builtins the browser has no form of
my %UNSUPPORTED_FUNCS = map { $_ => 1 } qw(
    print printf say warn open close eval do require local wantarray splice each lock time localtime gmtime
    sleep system exec fork wait kill exit caller bless tie untie
);
# JS functions a handler may call as they are
my %BROWSER_GLOBALS = map { $_ => 1 } qw(alert confirm prompt);

# Assignable target: `$name` plus any `->{...}`, `->[...]`, `->prop` chain
my $ASSIGN_LHS_RE = qr/\$[A-Za-z_][A-Za-z0-9_]*(?:(?:->)?(?:(\{(?:[^{}]++|(?-1))*\})|(\[(?:[^\[\]]++|(?-1))*\]))|->[A-Za-z_][A-Za-z0-9_]*)*/;

sub new ($class, %opts) {
    return bless {
        jsx_nodes      => $opts{jsx_nodes}      // [],
        # In a component's island: its variables as they are where the code stands (see Lyn::Compiler::Flow). Other
        # browser code (a component the browser renders, a helper) gets names only: the sets below.
        flow           => $opts{flow},
        ctx            => $opts{ctx},
        sent           => {},
        state_vars     => $opts{state_vars}     // {},
        derived_vars   => $opts{derived_vars}   // {},
        prop_vars      => $opts{prop_vars}      // {},
        local_handlers => $opts{local_handlers} // {},
        call_runners   => $opts{call_runners}   // {},
        server_locals  => $opts{server_locals}  // {},    # name => why the browser can't have it
        plain_locals   => $opts{plain_locals}   // {},    # locals whose value the server sends with the props
        components     => $opts{components}     // {},    # this file's components: name => { stateful => 0/1 }
        child_comps    => {},
        server_fns     => $opts{server_fns}     // {},
        browser_fns    => $opts{browser_fns}    // {},
        locals         => { %{ $opts{locals} // {} } },
        arrays         => {},    # `my @name` in browser code: the JS array a$name
        hashes         => {},    # `my %name`: the JS object h$name
        file           => $opts{file},
        line           => $opts{line},
        loop_depth     => 0,
        used_pl        => {},
        used_modules   => {},
        needs_async    => 0,
        async_fns      => {},    # the server functions the code calls (it awaits them)
        extern_calls   => {},    # name => line: functions of no sub of this file, called as other files' server functions
    }, $class;
}

# A Perl builtin (localtime, sqrt, ...): one the browser doesn't have is a compile error, never a server call
sub _perl_builtin ($name) {
    local $@;
    return eval { my $proto = prototype("CORE::$name"); 1 } ? 1 : 0;
}

# Perl the browser compiler can't translate is a compile error at its file and line: it never ships JS that doesn't
# parse (which would stop every island on the page) or that does something else than the Perl does.
sub _fail ($self, $msg) {
    die Lyn::CompileError->new("in browser code, $msg", file => $self->{file} // '<eval>', line => $self->{line} // 1, col => 1);
}

sub used_pl ($self)      { [ keys %{ $self->{used_pl} } ] }
sub used_modules ($self) { [ keys %{ $self->{used_modules} } ] }
sub child_comps ($self)  { [ sort keys %{ $self->{child_comps} } ] }
sub needs_async ($self)  { $self->{needs_async} }
sub async_fns ($self)    { [ sort keys %{ $self->{async_fns} } ] }

# The first call that waits for the server outside a handler (`name()`), in code that must run at once (markup, a
# helper): a compile error for the caller. undef when there is none.
sub sync_await ($self)   { $self->{sync_await} }

# The calls of functions that are not in this file (name => line), which the code makes as server functions of the
# app's other .lynp files: Lyn::Project checks that one of them has it, a compile error otherwise.
sub extern_calls ($self) { $self->{extern_calls} }

sub emit_handler ($self, $raw_code, $default_param = 'e') {
    my $code = $raw_code // '';
    $code =~ s/^\s+|\s+$//g;
    my $prev_async = $self->{needs_async};
    $self->{needs_async} = 0;

    # Bare `$callRunner` or `$localHandler` reference
    if ($code =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)\z/) {
        my $vname = $1;
        if (defined(my $idx = $self->_runner($vname))) {
            $self->{used_modules}{call} = 1;
            $self->{needs_async} = $prev_async;
            return { code => "(s, p, $default_param) => s.__call($idx)", async => 0 };
        }
        if (my $h = $self->_handler($vname)) {
            $self->{needs_async} = $prev_async;
            return $h->($default_param);
        }
    }

    my (@params, $body_raw) = ((), $code);
    if ($code =~ /\Asub\s*(?:\(([^)]*)\))?\s*\{(.*)\}\s*\z/s) {
        my ($sig, $inner) = ($1 // '', $2);
        @params = ($sig =~ /\$([A-Za-z_][A-Za-z0-9_]*)/g);
        $body_raw = $inner;
    }

    my %saved_locals = %{ $self->{locals} };
    local $self->{in_handler} = 1;
    local $self->{loop_depth} = 0;
    local $self->{in_list_block} = 0;
    local $self->{arrays} = { %{ $self->{arrays} } };
    local $self->{hashes} = { %{ $self->{hashes} } };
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
        # (`$e` / `$el` in a handler without a signature is the event / element)
        $param_list = $bare_p =~ /\A\w+\z/ ? "\$$bare_p" : $default_param;
        # (unless the handler declares a `my $e` of its own: JS can't `let` a name its function takes)
        $param_list = '__ev' if $bare_p =~ /\A\w+\z/ && $body_raw =~ /\bmy\s*(?:\(\s*[^)]*)?\$\Q$bare_p\E\b/;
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

# The value of a variable of the component here (undef: one of the browser code's own, or none)
sub _value_of ($self, $sname) {
    return undef if !$self->{ctx} || ($sname =~ /\A\$(.*)/s && $self->{locals}{$1});
    return Lyn::Compiler::Flow::value_of($self->{ctx}, $sname);
}

# The number of the call() a variable starts, or undef
sub _runner ($self, $vn) {
    return $self->{call_runners}{$vn} unless $self->{ctx};
    my $v = $self->_value_of("\$$vn") // return undef;
    return $v->{k} eq 'runner' ? $v->{idx} : undef;
}

# How a `my $save = sub { ... };` of the component compiles, or undef when the variable is none: (event parameter) => { code, async }
sub _handler ($self, $vn) {
    if (!$self->{ctx}) {
        my $code = $self->{local_handlers}{$vn} // return undef;
        return sub ($param = 'e') { $self->emit_handler($code, $param) };
    }
    my $v = $self->_value_of("\$$vn") // return undef;
    return $self->_handler_value($v);
}

sub _handler_value ($self, $v) {
    if ($v->{k} eq 'handler') {
        return sub ($param = 'e') {
            local $self->{ctx} = Lyn::Compiler::Flow::handler_ctx($v, $self->{ctx});
            local @$self{qw(locals arrays hashes)} = ({}, {}, {});
            local $self->{line} = $v->{line};
            return $self->emit_handler($v->{code}, $param);
        };
    }
    return undef unless $v->{k} eq 'tree';
    my ($x, $y) = map { $self->_handler_value($_) } @$v{qw(then else)};
    return undef unless $x && $y;
    return sub ($param = 'e') {
        my ($l, $r) = ($x->($param), $y->($param));
        return { async => $l->{async} || $r->{async}, code => '(s, p, ...a) => (' . $self->emit_test($v->{c}) . " ? $l->{code} : $r->{code})(s, p, ...a)" };
    };
}

# JS for a value Lyn::Compiler::Flow followed
sub emit_value ($self, $v, $name = undef) {
    my $k = $v->{k};
    $self->_fail('too many branches to follow: compute this in fewer steps') if ++$self->{expanded} > 20_000;
    return "s.$v->{name}" if $k eq 'state';
    if ($k eq 'tree') {
        return '(' . $self->emit_test($v->{c}) . ' ? ' . $self->emit_value($v->{then}, $name) . ' : ' . $self->emit_value($v->{else}, $name) . ')';
    }
    if ($k eq 'leaf' || ($k eq 'plain' && $v->{jsx} && length $v->{code})) {
        local @$self{qw(ctx locals arrays hashes scope)} = ($v->{ctx}, {}, {}, {}, {});
        local $self->{line} = $v->{line} // $self->{line};
        my $kind = $v->{kind} // 'scalar';
        my $js = $self->_note_line(sub { $kind eq 'scalar' ? $self->_operand($v->{code}) : $self->_emit_list($v->{code}) });
        return "($js)" if $kind eq 'scalar' || $kind eq 'list';
        return "($js" . "[$v->{index}] ?? null)" if $kind eq 'pick';
        return "$js.slice($v->{index})" if $kind eq 'slice';
        $self->{used_pl}{hash} = 1;
        return "__pe.pl.hash($js" . ($kind eq 'slice_hash' ? ".slice($v->{index})" : '') . ')';
    }
    if ($k eq 'plain') {
        $self->{sent}{ $v->{id} } = $v;
        return 'p.' . $self->{flow}->key($v);
    }
    return 'p.__title' if $k eq 'before';
    return '(' . $self->emit_value($v->{v}, $name) . ' ?? ' . $self->emit_value($v->{prev}, $name) . ')' if $k eq 'over';
    if ($k eq 'runner') {
        $self->{used_modules}{call} = 1;
        return "(...__a) => s.__call($v->{idx}, ...__a)";
    }
    $name //= 'this value';
    $self->_fail("$name can't be computed in the browser: $v->{why}") if $k eq 'bad';
    if ($k eq 'late') {
        $self->{line} = $v->{line};
        $self->_fail("$name is computed after the return on line $v->{after}, which depends on state, so the browser has no value for it when it "
            . "switches to markup that reads it: compute $name before that return");
    }
    $self->_fail("$name is markup the server rendered, so the browser can't render it again: keep {$name} outside the parts that depend on state "
        . '(a condition, a list, a return that state chooses)') if $k eq 'children';
    $self->_fail("$name is a handler: give it to an event (onClick={$name}), or call it in one ($name->())");
}

# (a server call in it is reported where the value is computed)
sub _note_line ($self, $emit) {
    my $had = defined $self->{sync_await};
    $self->{sync_line} = undef unless $had;
    my $js = $emit->();
    $self->{sync_line} //= $self->{line} if !$had && defined $self->{sync_await};
    return $js;
}

# JS for a condition Lyn::Compiler::Flow followed
sub emit_test ($self, $c) {
    return $c->{is} ? 'true' : 'false' if $c->{t} eq 'const';
    if ($c->{t} eq 'k') {
        $self->{tested}{ $c->{id} } = $c;
        return "p.__if$c->{id}";
    }
    if ($c->{t} eq 'code') {
        local @$self{qw(ctx locals arrays hashes scope)} = ($c->{ctx}, {}, {}, {}, {});
        local $self->{line} = $c->{line} // $self->{line};
        return $self->_note_line(sub { $self->emit_cond($c->{code}) });
    }
    my @list = map { $self->emit_test($_) } @{ $c->{list} };
    return $c->{t} eq 'not' ? "!($list[0])" : '(' . join($c->{t} eq 'and' ? ' && ' : ' || ', @list) . ')';
}

# JS for what a component returns, where state chooses it
sub emit_flow ($self, $r, $rest = undef) {
    my $k = $r->{k};
    if ($k eq 'site') {
        my $s = $r->{site};
        $self->_fail('too many returns that depend on state to follow: split the component') if ++$self->{returns} > 500;
        return 'null' unless $s->{code} =~ /\S/;
        local $self->{ctx} = $s->{ctx};
        local $self->{line} = $s->{vline};
        return $self->_note_line(sub { _has_top_comma(Lyn::Compiler::Flow::_strip($s->{code})) ? $self->_emit_list($s->{code}) : $self->emit_expr($s->{code}) });
    }
    return $rest ? $rest->() : 'null' if $k eq 'fall';
    return $self->emit_flow($r->{first}, sub { $self->emit_flow($r->{rest}, $rest) }) if $k eq 'seq';
    return '(' . $self->emit_test($r->{c}) . ' ? ' . $self->emit_flow($r->{then}, $rest) . ' : ' . $self->emit_flow($r->{else}, $rest) . ')';
}

# Every value the browser code reads must be one the server sends: anything else is a mistake of this compiler, and
# better a compile error than a page that shows nothing there
sub check_sent ($self) {
    for my $v (values %{ $self->{sent} }) {
        $self->_fail(($v->{sname} // 'a value') . ' is read here in a way this compiler does not follow: keep what it needs in a my of its own')
            unless $self->{flow}{sent}{ $v->{id} };
    }
    return;
}

# `let ` for a name this block hasn't declared yet; '' when it has (Perl lets `my $x` come twice, JS not `let $x`)
sub _let ($self, $name) {
    return '' if $self->{scope}{$name}++;
    return 'let ';
}

sub emit_block_body ($self, $raw, %opts) {
    local $self->{scope} = {};
    local $self->{eval_err} = $self->{eval_err};    # (the JS variable that holds $@ after an eval of this block)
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

        # `eval { ... }; if ($@) { ... } [else { ... }]` and `eval { ... } or do { ... };`: try { ... } catch (__err) { ... }
        if ($st =~ /\Aeval\s*\{/) {
            my $open = index($st, '{');
            my $close = Lyn::Compiler::Analyzer::_find_matching_brace($st, $open);
            $self->_fail('an eval block that is not closed') if $close < 0;
            my $try_body = $self->emit_block_body(substr($st, $open + 1, $close - $open - 1));
            my $after = substr($st, $close + 1);
            $after =~ s/\A\s+|;?\s*\z//g;
            my $catch = '';
            local $self->{in_catch} = 1;
            if ($after =~ /\A(?:or|\|\|)\s*do\s*\{(.*)\}\z/s && Lyn::Compiler::Analyzer::_find_matching_brace($after, index($after, '{')) == length($after) - 1) {
                $catch = $self->emit_block_body($1);
            } elsif (length $after) {
                $self->_fail("eval { ... } $after: write eval { ... }; if (\$@) { ... }, or eval { ... } or do { ... };");
            } elsif ($i + 1 < $n && _only_on_error($stmts->[$i + 1]) && !grep { /\$\@/ } @$stmts[ $i + 2 .. $n - 1 ]) {
                my $if = $stmts->[$i + 1] =~ s/^\s+|\s+$//gr;
                my $err_var;
                if ($if =~ s/\A(if\s*\(\s*)my\s+\$(\w+)\s*=\s*/$1/) {
                    $err_var = $2;
                    $self->{locals}{$err_var} = 1;
                }
                $catch = (defined($err_var) ? "let \$$err_var = (__err && __err.message ? __err.message : String(__err)); " : '')
                    . $self->emit_stmt($if);
                $i++;
            } elsif (grep { /\$\@/ } @$stmts[ $i + 1 .. $n - 1 ]) {
                # `eval { ... }; $msg = $@ if $@;`, `my $err = $@;`...: $@ is the error of this eval for the statements after it
                my $var = '__eval_err' . ++$self->{eval_seq};
                $self->{eval_err} = $var;
                push @out, "let $var = null; try { $try_body } catch (__err) { $var = __err; }";
                # (`if (my $err = $@) { ... } else { ... }`: the variable, then the condition on it)
                if ($stmts->[$i + 1] =~ /\A\s*((?:if|unless)\s*\(\s*)my\s+(\$\w+)\s*=\s*\$\@(\s*\).*)\z/s) {
                    splice @$stmts, $i + 1, 1, "my $2 = \$\@", "$1$2$3";
                    $n++;
                }
                next;
            }
            push @out, "try { $try_body } catch (__err) { $catch }";
            next;
        }

        push @out, $self->emit_stmt($st, as_return => ($return_last && $is_last));
    }
    return join(' ', @out);
}

# Whether a statement is `if ($@) { ... }` (or `if (my $err = $@)`) with nothing for when there was no error
sub _only_on_error ($st) {
    return 0 unless $st =~ /\A\s*if\s*\(\s*(?:my\s+\$\w+\s*=\s*)?\$\@\s*\)\s*\{/;
    my $end = Lyn::Compiler::Analyzer::_find_matching_brace($st, $+[0] - 1);
    return $end > 0 && substr($st, $end + 1) !~ /\S/ ? 1 : 0;
}

# The first statement modifier (`STMT if COND`, `unless`, `for`, `foreach`, `while`, `until`) outside strings,
# brackets and blocks: (statement, keyword, rest), or an empty list
sub _split_modifier ($st) {
    my $len = length($st);
    my $depth = 0;
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($st, $i, 1);
        if ($c eq "'" || $c eq '"') {
            (undef, my $ni) = _read_str($st, $i, $c);
            $i = $ni - 1;
            next;
        }
        if ($c =~ /[\(\[\{]/) { $depth++; next; }
        if ($c =~ /[\)\]\}]/) { $depth-- if $depth > 0; next; }
        next if $depth || $c !~ /\s/;
        if (substr($st, $i) =~ /\A\s+(if|unless|for|foreach|while|until)\s+(?=\S)/) {
            my ($kw, $mlen) = ($1, length($&));
            my $head = substr($st, 0, $i);
            next unless $head =~ /\S/ && $head !~ /\A\s*(?:if|unless|elsif|else|for|foreach|while|until|sub|my\s*\()\b/;
            return ($head, $kw, substr($st, $i + $mlen));
        }
    }
    return ();
}

# Whether the right side of an `or` or `and` does something that isn't an expression in JS
sub _is_statement ($code) {
    my ($left, undef, $right) = _split_low_op($code);
    return _is_statement($left) || _is_statement($right) if defined $right;
    return $code =~ /\A\s*(?:return|next|last|push|unshift)\b/
        || $code =~ /\A\s*$ASSIGN_LHS_RE\s*(?:(?:[-+*\/.%x]|\*\*|\/\/|\|\||&&)?=(?![=~>])|=~\s*s\W|\+\+|--)/ ? 1 : 0;
}

# `LEFT or RIGHT`, `LEFT and RIGHT` outside brackets and strings: the first `or`, else the first `and` (which binds
# tighter); an empty list without one
sub _split_low_op ($st) {
    my ($depth, $len, $and) = (0, length $st, undef);
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($st, $i, 1);
        if ($c eq "'" || $c eq '"') {
            (undef, my $ni) = _read_str($st, $i, $c);
            $i = $ni - 1;
            next;
        }
        if ($c =~ /[\(\[\{]/) { $depth++; next; }
        if ($c =~ /[\)\]\}]/) { $depth-- if $depth > 0; next; }
        next if $depth || $c !~ /\s/ || substr($st, $i + 1) !~ /\A(or|and)\s/;
        my @found = (substr($st, 0, $i + 1), $1, substr($st, $i + 1 + length $1));
        return @found if $1 eq 'or';
        $and //= \@found;
    }
    return $and ? @$and : ();
}

sub emit_stmt ($self, $st, %opts) {
    my $as_return = $opts{as_return} ? 1 : 0;
    $st =~ s/^\s+|\s+$//g;
    $st =~ s/;\z//;
    $st =~ s/\s+\z//;
    return '' unless length $st;

    # Block `if (...) { ... } [elsif (...) { ... }]* [else { ... }]` or `unless (...) { ... }`
    if ($st =~ /\A(if|unless)\s*\(/) {
        my $parsed = $self->_emit_if_chain($st, $as_return);
        return $parsed if defined $parsed;
        $self->_fail('an if/unless statement this compiler can\'t read (write if (COND) { ... } elsif (COND) { ... } else { ... })');
    }

    # Loops
    if ($st =~ /\A(?:for|foreach|while|until)\b/) {
        return $self->_emit_loop($st);
    }

    # Postfix `STMT if COND`, `unless`, `for LIST`, `while COND`, `until COND`
    if (my ($inner, $kw, $cond) = _split_modifier($st)) {
        if ($kw eq 'if' || $kw eq 'unless') {
            my $c_js = $kw eq 'unless' ? '!(' . $self->emit_cond($cond) . ')' : $self->emit_cond($cond);
            return "if ($c_js) { " . $self->emit_stmt($inner, as_return => $as_return) . ' }';
        }
        if ($kw eq 'while' || $kw eq 'until') {
            my $c_js = $self->emit_cond($cond);
            $c_js = "!($c_js)" if $kw eq 'until';
            local $self->{loop_depth} = $self->{loop_depth} + 1;
            return "while ($c_js) { " . $self->emit_stmt($inner) . ' }';
        }
        # `STMT for LIST`: $_ is each item
        my $list_js = $self->_emit_list($cond);
        my %saved = %{ $self->{locals} };
        $self->{locals}{_} = 1;
        my $body = do { local $self->{loop_depth} = $self->{loop_depth} + 1; $self->emit_stmt($inner) };
        $self->{locals} = \%saved;
        $self->{used_pl}{list} = 1;
        return "for (const \$_ of __pe.pl.list($list_js)) { $body }";
    }

    # `COND or return ...;`, `COND and $x = 1;`: the right side runs only when it should. `my $x = f() or return;`
    # assigns first: `=` binds tighter than `or`.
    if (my ($left, $word, $right) = $st =~ /\Areturn\b/ ? () : _split_low_op($st)) {
        if ($left =~ /\A\s*(?:my\s+)?(\$[A-Za-z_]\w*)\s*=(?![=~])/) {
            my $name = $1;
            my $set  = $self->emit_stmt($left);
            my $c_js = $self->emit_cond($name);
            return "$set if (" . ($word eq 'or' ? "!($c_js)" : $c_js) . ') { ' . $self->emit_stmt($right) . ' }';
        }
        if (_is_statement($right)) {
            my $c_js = $self->emit_cond($left);
            $c_js = "!($c_js)" if $word eq 'or';
            return "if ($c_js) { " . $self->emit_stmt($right, as_return => $as_return) . ' }';
        }
    }

    # `next` / `last` in a loop
    if ($st =~ /\A(next|last)\z/) {
        $self->_fail("$1 outside a loop (in map, grep and sort blocks too)") unless $self->{loop_depth};
        return $1 eq 'next' ? 'continue;' : 'break;';
    }
    if ($st =~ /\A(next|last|redo|goto)\b/) {
        $self->_fail("$1 with a label, redo and goto are not supported");
    }

    # `return expr` (after the statement-modifier check, so `return $x if $cond` becomes a guarded return)
    if ($st =~ /\Areturn(?:\s+(.+))?\z/s) {
        return 'return;' unless defined $1;
        my $v = $1;
        $self->_fail('return with a list: return an array reference ([ ... ]) or a hash reference ({ ... })')
            if _is_list($v);
        return 'return ' . $self->emit_expr($v) . ';';
    }

    # `push @{$arr}, LIST` / `unshift ...`: a new array (state sees the change); `push @name, LIST` on `my @name`
    if ($st =~ /\A(push|unshift)\s*(\()?\s*(?:\@\{(.+?)\}|\@(\$[A-Za-z_]\w*)|\@([A-Za-z_]\w*))\s*,\s*(.+)\z/s) {
        my ($fn, $paren, $arr_code, $name, $rest) = ($1, $2, $3 // $4, $5, $6);
        $rest =~ s/\)\s*\z// or $self->_fail("$fn( without its closing parenthesis") if $paren;
        my $vals = $self->_emit_list($rest);
        if (defined $name) {
            my $a = $self->_array_name($name);
            return "$a.$fn(...$vals);";
        }
        my $arr_js = $self->emit_expr($arr_code);
        my $lhs_js = $self->_transpile_tokens("$arr_code =") =~ s/\s*=\s*\z//r;
        return $fn eq 'push' ? "$lhs_js = [...($arr_js || []), ...$vals];" : "$lhs_js = [...$vals, ...($arr_js || [])];";
    }

    # `my $x;` / `my ($a, $b);`
    if ($st =~ /\Amy\s+\$([A-Za-z_]\w*)\z/) {
        $self->{locals}{$1} = 1;
        return $self->_let("\$$1") . "\$$1 = null;";
    }
    # `my @name = LIST;` / `my %name = LIST;` (a JS array / object here; a reference is passed as it is)
    if ($st =~ /\Amy\s+([\@%])([A-Za-z_]\w*)(?:\s*=\s*(.+))?\z/s) {
        my ($sigil, $name, $val) = ($1, $2, $3);
        my $list = defined($val) ? $self->_emit_list($val) : '[]';
        if ($sigil eq '@') {
            $self->{arrays}{$name} = 1;
            return $self->_let("a\$$name") . "a\$$name = [...$list];";
        }
        $self->{hashes}{$name} = 1;
        $self->{used_pl}{hash} = 1;
        return $self->_let("h\$$name") . "h\$$name = __pe.pl.hash($list);";
    }
    # `@name = LIST;` / `%name = LIST;`
    if ($st =~ /\A([\@%])([A-Za-z_]\w*)\s*=(?![=~])\s*(.+)\z/s) {
        my ($sigil, $name, $val) = ($1, $2, $3);
        my $list = $self->_emit_list($val);
        return $self->_array_name($name) . " = [...$list];" if $sigil eq '@';
        $self->{used_pl}{hash} = 1;
        return $self->_hash_name($name) . " = __pe.pl.hash($list);";
    }
    # `my ($a, $b) = LIST;` and `($a, $b) = ($b, $a);`: list assignment
    if ($st =~ /\A(my\s*)?\(\s*([^()]*?)\s*\)\s*=(?![=~])\s*(.+)\z/s) {
        my ($is_my, $names, $val) = ($1, $2, $3);
        my @targets = map { s/^\s+|\s+$//gr } split /,/, $names;
        for (@targets) {
            $self->_fail("list assignment to $_: only scalars (\$name) can be assigned from a list here")
                unless /\A(?:undef|\$[A-Za-z_]\w*(?:->(?:\{[^{}]*\}|\[[^\[\]]*\]))*)\z/;
        }
        my $list = $self->_match_list($val, scalar @targets) // $self->_emit_list($val);
        $self->{used_pl}{list} = 1;
        if ($is_my) {
            $self->{locals}{ substr($_, 1) } = 1 for grep { $_ ne 'undef' } @targets;
            my @new = grep { $_ ne 'undef' && !$self->{scope}{$_} } @targets;
            $self->{scope}{$_} = 1 for @new;
            return (@new ? 'let ' . join(', ', @new) . '; ' : '') . '[' . join(', ', map { $_ eq 'undef' ? '' : $_ } @targets) . "] = __pe.pl.list($list);";
        }
        my @lhs = map { $_ eq 'undef' ? '' : $self->_transpile_tokens("$_ =") =~ s/\s*=\s*\z//r } @targets;
        return '[' . join(', ', @lhs) . "] = __pe.pl.list($list);";
    }

    # `my $x = expr`
    if ($st =~ /\Amy\s+\$([A-Za-z_][A-Za-z0-9_]*)\s*=(?![=~])\s*(.+)\z/s) {
        my ($vn, $val) = ($1, $2);
        $self->_fail("my \$$vn = LIST: a list can't be assigned to a scalar (use [ ... ] for an array reference)")
            if _is_list($val);
        my $js_v = $self->_operand($val);
        $self->{locals}{$vn} = 1;
        my $let = $self->_let("\$$vn");
        return $as_return ? "$let\$$vn = $js_v; return \$$vn;" : "$let\$$vn = $js_v;";
    }
    if ($st =~ /\A(?:my|our|local|state)\b/) {
        $self->_fail("this declaration is not supported: $st");
    }

    # `$x =~ s/re/repl/flags` (a substitution on a variable)
    if ($st =~ /\A(?<lhs>$ASSIGN_LHS_RE)\s*=~\s*(?=s\W)/) {
        my $lhs = $+{lhs};
        my $rest = substr($st, length($&));
        my ($re_js, $repl, $flags, $end) = $self->_read_subst($rest, 0);
        $self->_fail('text after s///') if $end < length($rest);
        my $lhs_js = $self->_transpile_tokens("$lhs =") =~ s/\s*=\s*\z//r;
        my $val_js = $self->emit_expr($lhs);
        $self->{used_pl}{subst} = 1;
        return "$lhs_js = __pe.pl.subst($val_js, $re_js, $repl)[0];";
    }
    # `(my $r = $s) =~ s/re/repl/;`: a copy, substituted
    if ($st =~ /\A\(\s*my\s+\$([A-Za-z_]\w*)\s*=\s*(.+?)\s*\)\s*=~\s*(?=s\W)/s) {
        my ($vn, $src) = ($1, $2);
        my $rest = substr($st, length($&));
        my $src_js = $self->emit_expr($src);
        my ($re_js, $repl, $flags, $end) = $self->_read_subst($rest, 0);
        $self->_fail('text after s///') if $end < length($rest);
        $self->{locals}{$vn} = 1;
        $self->{used_pl}{subst} = 1;
        return $self->_let("\$$vn") . "\$$vn = __pe.pl.subst($src_js, $re_js, $repl)[0];";
    }

    # `$x++` / `$h->{n}--`: Perl's ++ (a missing key counts from 0, "5" is the number 5, "az" goes to "ba"). When the
    # statement's value is returned, it is the one before.
    if ($st =~ /\A(?<lhs>$ASSIGN_LHS_RE)\s*(?<op>\+\+|--)\z/ || $st =~ /\A(?<op>\+\+|--)\s*(?<lhs>$ASSIGN_LHS_RE)\z/) {
        my ($lhs, $op) = ($+{lhs}, $+{op});
        (my $once, $lhs) = $self->_subscripts_once($lhs);
        my $fn = $op eq '++' ? 'inc' : 'dec';
        $self->{used_pl}{$fn} = 1;
        my $lhs_js = $self->_transpile_tokens("$lhs =") =~ s/\s+\z//r;
        my $js = "$lhs_js __pe.pl.$fn(" . $self->emit_expr($lhs) . ')';
        if ($as_return) {
            $js = "{ const __lyn_v = " . $self->emit_expr($lhs) . "; $js; return __lyn_v; }";
        } else {
            $js .= ';';
        }
        return $once ? "{ $once$js }" : $js;
    }

    # Assignment `$x = expr` / `$h->{k} .= expr`: Perl's `=` binds looser than `?:`, so emit the right-hand side
    # as its own expression (otherwise `$x = $c ? 1 : 2` would compile as `($x = $c) ? 1 : 2`)
    if ($st =~ /\A(?<lhs>$ASSIGN_LHS_RE)\s*(?<op>=|\.=|\+=|-=|\*\*=|\*=|\/=|%=|x=|\/\/=|\|\|=|&&=)(?![=~>])\s*(?<rhs>.+)\z/s) {
        my ($lhs, $op, $rhs) = @+{qw(lhs op rhs)};
        $self->_fail("$lhs $op LIST: a list can't be assigned to a scalar (use [ ... ] for an array reference)")
            if _is_list($rhs);
        my ($expr, $once);
        if ($op eq '=') {
            my $lhs_js = $self->_transpile_tokens("$lhs $op");
            $lhs_js =~ s/\s+\z//;
            $expr = $lhs_js . ' ' . $self->_operand($rhs);
        } else {
            # `$x .= $y` is `$x = $x . ($y)`: the operator with Perl's coercions (JS's += would add "1" and 2 as "12")
            ($once, $lhs) = $self->_subscripts_once($lhs);
            my $lhs_js = $self->_transpile_tokens("$lhs =");
            $lhs_js =~ s/\s+\z//;
            $expr = $lhs_js . ' ' . $self->emit_expr($lhs . ' ' . substr($op, 0, -1) . " ($rhs)");
        }
        # A server function's answer is awaited before the state it is combined with is read: `$total = $total +
        # rpc()` adds to the total as it is when the answer arrives, so clicks in a row all count
        my $pre = $self->_hoist_awaits(\$expr, $rhs);
        my $js = $as_return ? "return ($expr);" : "$expr;";
        $js = "$pre$js" if length $pre;
        return ($once || length $pre) ? '{ ' . ($once // '') . "$js }" : $js;
    }
    if ($st =~ /\A[\@%]/ || $st =~ /\A\$#/) {
        $self->_fail("this statement is not supported: $st");
    }

    my $expr = $as_return && $self->{return_list} ? $self->_emit_list($st) : $self->emit_expr($st);
    return $as_return ? "return $expr;" : "$expr;";
}

# `await __lyn.callServer(...)` calls in an assignment's JS, taken out into constants before it, so the state the
# assignment reads is read after the answers came. Not when the right side has a condition (`$x || rpc()`), whose
# calls may not run at all. Returns the constants' JS ('' when none) and changes $expr_ref.
sub _hoist_awaits ($self, $expr_ref, $rhs_perl) {
    return '' unless $$expr_ref =~ /\bawait __lyn\.callServer\(/;
    return '' if $rhs_perl =~ /\?|\|\||&&|\/\/|\b(?:or|and|if|unless)\b/;
    my $pre = '';
    my $n = 0;
    while ((my $at = index($$expr_ref, 'await __lyn.callServer(')) >= 0) {
        my $open = $at + length('await __lyn.callServer');
        my (undef, $end) = _read_parens($$expr_ref, $open);
        my $call = substr($$expr_ref, $at, $end - $at);
        my $name = '__lyn_r' . ($self->{hoist_seq}++);
        $pre .= "const $name = $call; ";
        substr($$expr_ref, $at, $end - $at) = $name;
        last if ++$n > 50;
    }
    return $pre;
}

# Whether a Perl expression is a list (a comma outside brackets and strings, also `(1, 2)`)
sub _is_list ($code) {
    $code = $1 while $code =~ /\A\s*\((.*)\)\s*\z/s && _balanced_parens($1);
    return _has_top_comma($code);
}

# ... with the comma outside any parentheses
sub _has_top_comma ($code) {
    my @parts = Lyn::Compiler::Analyzer::_split_args($code);
    return @parts > 1 ? 1 : 0;
}

# The JS name of `my @name` / `my %name` (a compile error when the browser code has no such variable)
sub _array_name ($self, $name) {
    if (!$self->{arrays}{$name} && (my $v = $self->_value_of("\@$name"))) { return $self->emit_value($v, "\@$name"); }
    $self->_fail("\@$name is not declared in this browser code (declare it with my \@$name, or use an array reference)")
        unless $self->{arrays}{$name};
    return "a\$$name";
}
sub _hash_name ($self, $name) {
    if (!$self->{hashes}{$name} && (my $v = $self->_value_of("\%$name"))) { return $self->emit_value($v, "\%$name"); }
    $self->_fail("\%$name is not declared in this browser code (declare it with my \%$name, or use a hash reference)")
        unless $self->{hashes}{$name};
    return "h\$$name";
}

# `@$list[0, 1]`, `@{$h}{qw(a b)}`, `(LIST)[0]`: several elements at once
sub _no_slice ($self, $after) {
    $self->_fail('a slice (several elements of a list or a hash at once): write map { $list->[$_] } 0, 1, or slice($list, $from, $count)') if $after =~ /\A\s*[\[\{]/;
    return;
}

# A Perl list (in list context) as a JS array: `@{$a}`, `@$a`, `@name`, `(1, @x, 3)`, `1 .. $n`, `map {...} ...`,
# `sort keys %$h`, `split(...)`; a single scalar is a one-item list
sub _emit_list ($self, $code) {
    $code =~ s/^\s+|\s+$//g;
    # `COND ? (1, 2) : ()`: one of two lists
    my ($cond, $yes, $no) = _split_ternary($code);
    return '(' . $self->emit_cond($cond) . ' ? ' . $self->_emit_list($yes) . ' : ' . $self->_emit_list($no) . ')' if defined $cond && !_has_top_comma($code);
    while ($code =~ /\A\((.*)\)\z/s && _balanced_parens($1)) {
        $code = $1 =~ s/^\s+|\s+$//gr;
    }
    return '[]' unless length $code;
    # (`=>` is a comma that quotes a bare word on its left: `one => 1`)
    my @items = map { _split_fat_comma($_) } Lyn::Compiler::Analyzer::_split_args($code);
    if (@items == 1) {
        my $it = $items[0];
        return $self->_list_item($it, 1);
    }
    return '[' . join(', ', map { $self->_list_item($_, 0) } @items) . ']';
}

# One item of a list: an array or a list operator flattens into it ($alone: the list is only this item, so it is the
# array itself)
sub _list_item ($self, $it, $alone) {
    $it =~ s/^\s+|\s+$//g;
    my $spread;
    if ($it =~ /\A\@(?:\{(.+)\}|(\$[A-Za-z_]\w*))\z/s) {
        $self->{used_pl}{list} = 1;
        $spread = '__pe.pl.list(' . $self->emit_expr($1 // $2) . ')';
    } elsif ($it =~ /\A\@([A-Za-z_]\w*)\z/) {
        $spread = $self->_array_name($1);
    } elsif ($it =~ /\A%([A-Za-z_]\w*)\z/) {
        $self->{used_pl}{pairs} = 1;
        $spread = '__pe.pl.pairs(' . $self->_hash_name($1) . ')';
    } elsif ($it =~ /\A%(?:\{(.+)\}|(\$[A-Za-z_]\w*))\z/s) {
        $self->{used_pl}{pairs} = 1;
        $spread = '__pe.pl.pairs(' . $self->emit_expr($1 // $2) . ')';
    } elsif (defined _split_range($it)) {
        $spread = $self->emit_expr($it);
    } elsif ($it =~ /\A\(/ && !_scan_ops_any($it)) {
        $spread = $self->_emit_list($it);
    } elsif ($it =~ /\A(?:map|grep|sort)\s*\{|\A(?:sort|reverse|keys|values|split|qw)\b/ && !_scan_ops_any($it)) {
        $spread = $self->emit_expr($it);
    }
    if (defined $spread) {
        return $alone ? $spread : "...$spread";
    }
    my $js = $self->emit_expr($it);
    return $alone ? "[$js]" : $js;
}

sub _split_fat_comma ($item) {
    my @out;
    my ($depth, $start, $len) = (0, 0, length $item);
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($item, $i, 1);
        if ($c eq "'" || $c eq '"') {
            (undef, my $ni) = _read_str($item, $i, $c);
            $i = $ni - 1;
            next;
        }
        if ($c =~ /[\(\[\{]/) { $depth++; next; }
        if ($c =~ /[\)\]\}]/) { $depth-- if $depth > 0; next; }
        if (!$depth && substr($item, $i, 2) eq '=>' && ($i == 0 || substr($item, $i - 1, 1) ne '<')) {    # (not `<=>`)
            push @out, substr($item, $start, $i - $start);
            $start = $i + 2;
            $i++;
        }
    }
    push @out, substr($item, $start);
    @out = map { s/^\s+|\s+$//gr } @out;
    # a bare word before => is a string
    for my $k (0 .. $#out - 1) {
        $out[$k] = "'$out[$k]'" if $out[$k] =~ /\A-?[A-Za-z_]\w*\z/;
    }
    return grep { length } @out;
}

sub _scan_ops_any ($code) { my $ops = _scan_ops($code); return $ops && @$ops ? 1 : 0 }

# `A .. B` at the top of an expression: (A, B), or undef
sub _split_range ($code) {
    my $len = length($code);
    my $depth = 0;
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($code, $i, 1);
        if ($c eq "'" || $c eq '"') {
            (undef, my $ni) = _read_str($code, $i, $c);
            $i = $ni - 1;
            next;
        }
        if ($c =~ /[\(\[\{]/) { $depth++; next; }
        if ($c =~ /[\)\]\}]/) { $depth-- if $depth > 0; next; }
        if (!$depth && substr($code, $i, 2) eq '..' && substr($code, $i, 3) ne '...') {
            my ($l, $r) = (substr($code, 0, $i), substr($code, $i + 2));
            return undef unless $l =~ /\S/ && $r =~ /\S/;
            return [ $l, $r ];
        }
    }
    return undef;
}

# A loop statement: `for my $x (LIST) { ... }`, `foreach (LIST) { ... }` ($_), `for (INIT; COND; STEP) { ... }`,
# `while (COND) { ... }`, `until (COND) { ... }`
sub _emit_loop ($self, $st) {
    my ($kw, $var);
    my $rest = $st;
    if ($rest =~ s/\A(for|foreach)\s+(?:my\s+)?\$([A-Za-z_]\w*)\s*(?=\()//) {
        ($kw, $var) = ($1, $2);
    } elsif ($rest =~ s/\A(for|foreach|while|until)\s*(?=\()//) {
        $kw = $1;
    } else {
        $self->_fail("this loop is not supported (write for my \$x (LIST) { ... }, for (INIT; COND; STEP) { ... } or while (COND) { ... })");
    }
    my ($head, $after) = _read_parens($rest, 0);
    my $body_part = substr($rest, $after);
    $body_part =~ s/\A\s+//;
    my $close = $body_part =~ /\A\{/ ? Lyn::Compiler::Analyzer::_find_matching_brace($body_part, 0) : -1;
    $self->_fail("$kw (...) needs a block { ... } right after it") if $close < 0;
    my $tail = substr($body_part, $close + 1);
    $self->_fail("$kw (...) { ... } $tail: continue blocks and text after the loop are not supported") if $tail =~ /\S/;
    my $body_raw = substr($body_part, 1, $close - 1);

    my %saved = %{ $self->{locals} };
    local $self->{loop_depth} = $self->{loop_depth} + 1;
    my $js;
    if ($kw eq 'while' || $kw eq 'until') {
        my $c = length($head =~ s/\s+//gr) ? $self->emit_cond($head) : 'true';
        $c = "!($c)" if $kw eq 'until';
        $js = "while ($c) { " . $self->emit_block_body($body_raw) . ' }';
    } else {
        my @parts = _split_semicolons($head);
        if (@parts == 3 && !defined $var) {
            my ($init, $cond, $step) = @parts;
            my $init_js = $init =~ /\S/ ? $self->emit_stmt($init) : ';';
            $init_js =~ s/;\s*\z//;
            my $cond_js = $cond =~ /\S/ ? $self->emit_cond($cond) : '';
            my $step_js = $step =~ /\S/ ? $self->emit_stmt($step) : '';
            $step_js =~ s/;\s*\z//;
            $self->_fail('the step of a C-style for loop must be one simple statement') if $step_js =~ /[{};]/;
            $js = "for ($init_js; $cond_js; $step_js) { " . $self->emit_block_body($body_raw) . ' }';
        } elsif (@parts == 1) {
            my $list_js = $self->_emit_list($head);
            $var //= '_';
            $self->{locals}{$var} = 1;
            $self->{used_pl}{list} = 1;
            $js = "for (const \$$var of __pe.pl.list($list_js)) { " . $self->emit_block_body($body_raw) . ' }';
        } else {
            $self->_fail("this for loop is not supported: $kw ($head)");
        }
    }
    $self->{locals} = \%saved;
    return $js;
}

sub _split_semicolons ($code) {
    my @parts;
    my ($buf, $depth) = ('', 0);
    my $len = length($code);
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($code, $i, 1);
        if ($c eq "'" || $c eq '"') {
            my ($str, $ni) = _read_str($code, $i, $c);
            $buf .= $str;
            $i = $ni - 1;
            next;
        }
        $depth++ if $c =~ /[\(\[\{]/;
        $depth-- if $c =~ /[\)\]\}]/ && $depth > 0;
        if ($c eq ';' && !$depth) { push @parts, $buf; $buf = ''; next; }
        $buf .= $c;
    }
    push @parts, $buf;
    return @parts;
}

# An element that is read and then written (`$h->{f()} += 1`): Perl evaluates its subscripts once, so those that call
# something or change a variable go in a constant first. Returns the constants' JS ("" when none) and the element.
sub _subscripts_once ($self, $lhs) {
    my ($once, $n) = ('', 0);
    $lhs =~ s{(?<arrow>->)?(?<sub>(?<b>\{(?:[^{}]++|(?&b))*\})|(?<l>\[(?:[^\[\]]++|(?&l))*\]))}{
        my ($sub, $arrow) = ($+{sub}, $+{arrow} // '');
        my $inner = substr($sub, 1, -1);
        if ($inner =~ /\(|\+\+|--/) {
            my $name = '__lyn_k' . $n++;
            $once .= "const \$$name = " . $self->emit_expr($inner) . '; ';
            $self->{locals}{$name} = 1;
            $sub = substr($sub, 0, 1) . "\$$name" . substr($sub, -1);
        }
        "$arrow$sub";
    }gex;
    return ($once, $lhs);
}

sub emit_expr ($self, $raw) {
    my $code = $raw // '';
    $code =~ s/^\s+|\s+$//g;
    return 'null' unless length($code);
    # `$@->{status}`, `$@->{data}{errors}{name}`, `$@->status`: the HTTP status and data the server function died with
    # (Lyn::RpcError, a validation error's errors), as variables _var_ref knows; `$@->{message}` is `$@`
    $code =~ s/\$\@\s*->\s*(?:\{\s*(['"]?)(status|data|message)\1\s*\}|(status|data|message)\b(?:\s*\(\s*\))?)(\s*->)?(?=(\s*[\{\[])?)/
        my $f = $2 \/\/ $3;
        $f eq 'message' ? '$@' : "\$__lyn_err_$f" . (defined($4) || defined($5) ? '->' : '')/ge if index($code, '$@') >= 0;

    $code =~ s/\A\+\s*(?=[\{\(\[])//;    # (`+{ ... }`: a hash, not a block)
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

    # `A .. B`: the list from A to B
    if (my $range = _split_range($code)) {
        $self->{used_pl}{range} = 1;
        return '__pe.pl.range(' . $self->emit_expr($range->[0]) . ', ' . $self->emit_expr($range->[1]) . ')';
    }

    # `$s =~ /re/`, `$s !~ /re/`, `$s =~ s/a/b/r`
    if (my ($b_l, $b_op, $b_r) = _split_binding($code)) {
        return $self->_emit_binding($b_l, $b_op, $b_r);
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
        # Perl list literal `('todo', 'doing', @more)` -> JS array `["todo", "doing", ...]`
        return $self->_finish_list_op($op, $block_body, $self->_emit_list($1));
    }
    my $arr_js = $self->emit_expr($arr_expr);
    return $self->_finish_list_op($op, $block_body, $arr_js);
}

sub _finish_list_op ($self, $op, $block_body, $arr_js) {
    my %saved = %{ $self->{locals} };
    $self->{locals}{_} = 1;
    # (a block is a function in JS: next/last can't leave it, a server call can't be awaited in it)
    local $self->{loop_depth} = 0;
    local $self->{in_list_block} = 1;
    # `sort { $a <=> $b } ...`: the block compares $a and $b
    my $params = '($_)';
    if ($op eq 'sort') {
        $self->{locals}{a} = $self->{locals}{b} = 1;
        $params = '($a, $b)';
    }
    my $stmts = Lyn::Compiler::Analyzer::_split_top_statements($block_body);
    my $fn_js;
    my $fn = $op;
    if (@$stmts == 1 && $stmts->[0] !~ /\A(?:my|if|unless|return|eval|for|foreach|while|until)\b/) {
        my $expr = $stmts->[0];
        $expr =~ s/;\s*\z//;
        if ($op eq 'map' && _gives_list($expr)) {
            # `map { $_ => 1 } ...`, `map { ($_, $_ * 2) } ...`, `map { @$_ } ...`, `map { COND ? ($_) : () } ...`: each
            # item gives a list, flattened into the result
            $fn = 'mapl';
            $fn_js = "$params => (" . $self->_emit_list($expr) . ')';
        } else {
            $fn_js = "$params => (" . $self->emit_expr($expr) . ')';
        }
    } else {
        # (`map { my $x = $_; map { ... } @$x } ...`: what its last statement gives, when that is a list)
        local $self->{return_list} = $op eq 'map' && _gives_list($stmts->[-1]) ? 1 : 0;
        $fn = 'mapl' if $self->{return_list};
        $fn_js = "$params => { " . $self->emit_block_body($block_body, return_last => 1) . ' }';
    }
    $self->{locals} = \%saved;
    $self->{used_pl}{$fn} = 1;
    return "__pe.pl.$fn($arr_js, $fn_js)";
}

# Whether an expression gives a list where one is wanted (several values, or none), not one value
sub _gives_list ($code) {
    $code =~ s/\A\s+|\s*;?\s*\z//g;
    my ($cond, $yes, $no) = _split_ternary($code);
    return _gives_list($yes) || _gives_list($no) if defined $cond && !_has_top_comma($code);
    return 1 if _split_fat_comma($code) > 1 || _has_top_comma($code) || defined _split_range($code);
    return 0 if _scan_ops_any($code);
    return _gives_list($1) if $code =~ /\A\((.+)\)\z/s && _balanced_parens($1);
    return $code =~ /\A(?:\(\s*\)\z|\@|%|(?:map|grep|sort|reverse|keys|values|split|qw)\b)/ ? 1 : 0;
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

        # `qw(a b c)`: a list of words
        if ($rest =~ /\Aqw\s*([^\w\s])/) {
            my ($txt, $end) = _read_ql_part($code, $i + length($&) - 1);
            $self->_fail('qw( without its closing delimiter') unless defined $txt;
            $out .= '[' . join(', ', map { _j($_) } split ' ', $txt) . ']';
            $i = $end;
            next;
        }
        # A regex where an operand goes (`split(/,/, $s)`, `qr/../`); s/// and tr/// only as `$x =~ s/a/b/;`
        if ($rest =~ /\A(?:m|qr)\s*[^\w\s=,;\)]/ || ($rest =~ /\A\// && $out !~ /[\w\)\]\$"']\s*\z/)) {
            if (my $q = _read_quotelike($code, $i)) {
                # (`grep { /^a/ } ...`: alone, it is matched with $_. qr/../ and split's first argument are the regex.)
                $out .= $rest =~ /\Aqr/ || $self->{as_regex} ? $self->_regex_js($q->{pattern}, $q->{flags})
                    : $self->_emit_binding('$_', '=~', substr($code, $i, $q->{end} - $i));
                $i = $q->{end};
                next;
            }
        }
        if ($rest =~ /\A(?:s|tr|y)\s*[^\w\s=,;\)]/ && _read_quotelike($code, $i)) {
            $self->_fail('s///, tr/// and y/// go in a statement of their own: $x =~ s/a/b/;');
        }
        # `$#name` / `$#{$list}` / `$#$list`: the last index
        if ($rest =~ /\A\$#(?:\{|\$)/) {
            my ($inner, $end);
            if (substr($rest, 2, 1) eq '{') {
                my $bend = Lyn::Compiler::Analyzer::_find_matching_brace($code, $i + 2);
                ($inner, $end) = (substr($code, $i + 3, $bend - $i - 3), $bend + 1);
            } else {
                substr($rest, 2) =~ /\A\$[A-Za-z_]\w*/;
                ($inner, $end) = ($&, $i + 2 + length($&));
            }
            $self->{used_pl}{list} = 1;
            $out .= '(__pe.pl.list(' . $self->emit_expr($inner) . ').length - 1)';
            $i = $end;
            next;
        }
        if ($rest =~ /\A\$#([A-Za-z_]\w*)/) {
            $out .= '(' . $self->_array_name($1) . '.length - 1)';
            $i += length($&);
            next;
        }
        # `$1`, `$2`...: the last match's groups (`$&` the whole match)
        if ($rest =~ /\A\$(\d+|&)/) {
            $self->{used_pl}{cap} = 1;
            $out .= '__pe.pl.cap(' . ($1 eq '&' ? 0 : int($1)) . ')';
            $i += length($&);
            next;
        }
        # `@name` / `%name` (declared with my in this browser code)
        if ($rest =~ /\A\@([A-Za-z_]\w*)(?![\w:])/) {
            $self->_no_slice(substr($code, $i + length $&));
            $out .= $self->_array_name($1);
            $i += length($&);
            next;
        }
        if ($rest =~ /\A%([A-Za-z_]\w*)(?![\w:])/ && $out !~ /[\w\)\]"]\s*\z/) {
            $out .= $self->_hash_name($1);
            $i += length($&);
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
            if ($ok && $target =~ /\A(.+?)(?:->)?(\{(?:[^{}]++|(?-1))*\}|\[[^\[\]]*\])\z/s) {
                my ($container, $sub) = ($1, $2);
                # (`$h{k}` is an element of %h, `$list[0]` of @list)
                $container = (substr($sub, 0, 1) eq '{' ? '%' : '@') . substr($container, 1)
                    if $container =~ /\A\$\w+\z/ && substr($target, length $container, 2) ne '->';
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
                $self->_no_slice(substr($code, $bend + 1));
                $out .= $self->emit_expr($inner);
                $i = $bend + 1;
                next;
            }
        }
        if ($rest =~ /\A[\@%](\$[A-Za-z_][A-Za-z0-9_]*)/) {
            my ($var, $mlen) = ($1, length($&));
            $self->_no_slice(substr($code, $i + $mlen));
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
            my $v = $self->{in_catch} ? '__err' : $self->{eval_err};
            $self->_fail('$@ is read where no eval { ... } before it in this block sets it: write eval { ... }; if ($@) { ... }')
                unless defined $v;
            $out .= "($v ? ($v.message ? $v.message : String($v)) : '')";
            $i += 2;
            next;
        }

        # `$runner->(args)` or `$localHandler->(args)`
        if ($rest =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)->\s*\(/) {
            my $vn = $1;
            my ($args_str, $end_i) = _read_parens($code, $i + length($&) - 1);
            my @a_js = map { $self->emit_expr($_) } Lyn::Compiler::Analyzer::_split_args($args_str);
            if (defined(my $idx = $self->_runner($vn))) {
                $self->{used_modules}{call} = 1;
                $self->{needs_async} = 1;
                $self->{sync_await} //= "\$$vn->()" unless $self->{in_handler};
                $out .= 'await s.__call(' . join(', ', $idx, @a_js) . ')';
                $i = $end_i;
                next;
            }
            if (my $emit = $self->_handler($vn)) {
                my $h = $emit->();
                my $call_str = "($h->{code})(" . join(', ', 's', 'p', @a_js) . ")";
                $out .= $h->{async} ? "await $call_str" : $call_str;
                $i = $end_i;
                next;
            }
        }

        # Variable `$name` + chained `->{key}`, `->[idx]`, `->prop`, `->method(...)`
        if ($rest =~ /\A\$([A-Za-z_][A-Za-z0-9_]*)(?!::)/) {
            my ($vn, $mlen) = ($1, length($&));
            my $next_c = substr($code, $i + $mlen, 1);
            my $expr_js;
            my @chain;
            if ($next_c eq '[' || $next_c eq '{') {
                # `$name[$i]` is an element of @name, `$name{k}` of %name
                $expr_js = $next_c eq '[' ? $self->_array_name($vn) : $self->_hash_name($vn);
                push @chain, [ 'start' ];
            } else {
                $expr_js = $self->_var_ref($vn);
            }
            $i += $mlen;

            # Consume postfix `->{...}`, `->[...]`, `->ident`, `->method(...)`
            # (the arrow is optional between two subscripts: `$h->{a}{b}`, `$rows->[0]{name}`)
            my $first_implicit = @chain ? 1 : 0;
            @chain = ();
            while ($i < $len && substr($code, $i) =~ (($first_implicit || (@chain && $chain[-1][0] =~ /\A(?:key|p?idx)\z/)) ? qr/\A(->|(?=[\{\[]))/ : qr/\A(->)/)) {
                $first_implicit = 0;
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
            if (!@chain && substr($code, $i) =~ /\A\s*(?:=(?![>=])|\+=|-=|\*=|\/=|\.=|\+\+|--)/ && (my $v = $self->_value_of("\$$vn"))) {
                $self->_fail("\$$vn is computed from state, so a handler can't change it: change the state it is computed from, or make it state")
                    if $v->{k} =~ /\A(?:leaf|tree)\z/;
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
                    if ($item !~ /=>/ || $item =~ /\A\s*(?:map|grep)\s*\{/) {
                        # `{ map { $_ => 1 } @$list }`: the pairs of a list
                        $self->_fail("this { ... } is not a hash: write { key => value, ... }, or { map { \$_ => ... } LIST }")
                            unless $item =~ /\A\s*(?:map|grep|sort|reverse|split)\b|\A\s*\@|\A\s*%/;
                        $self->{used_pl}{hash} = 1;
                        push @items, [ 'spread', '__pe.pl.hash(' . $self->_emit_list($item) . ')' ];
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
                        : _gives_list($_)    # (`@name`, `%$h`, `1 .. 4`, `qw(a b)`, `split(...)`, `COND ? (1) : ()`)
                        ? '...' . $self->_emit_list($_)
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
            $self->_no_slice(substr($code, $end_p));
            $out .= '(' . $self->emit_expr($inner) . ')';
            $i = $end_p;
            next;
        }

        # Numbers: 1_000, .5, 1e3, 0x1F, 0b101 and 017 (octal) as JS reads the same value
        if (($rest =~ /\A(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[0-7_]+(?![.\deE])|\d[\d_]*(?:\.(?!\.)[\d_]*)?(?:[eE][-+]?\d+)?)/
             || ($rest =~ /\A\.\d[\d_]*(?:[eE][-+]?\d+)?/ && $out !~ /[\w\)\]"]\s*\z/))) {
            my $lit = $&;
            (my $n = $lit) =~ tr/_//d;
            $n = oct($n) if $n =~ /\A0[0-7]+\z/;
            $n = "0$n" if $n =~ /\A\./;
            $out .= $n;
            $i += length($lit);
            next;
        }

        # Special case `exists($h->{k})`
        if ($rest =~ /\Aexists\s*(?:\(|(?=\$))/) {
            my ($args_str, $end_p) = substr($&, -1) eq '(' ? _read_parens($code, $i + length($&) - 1)
                : $rest =~ /\Aexists\s*($ASSIGN_LHS_RE)/ ? ($1, $i + length $&) : ('', 0);
            $args_str =~ s/^\s+|\s+$//g;
            if ($args_str =~ /\A(.+?)(?:->)?\{([^{}]+)\}\z/s) {
                my ($obj_raw, $k_raw) = ($1, $2);
                # (`$h{k}` is an element of %h)
                $obj_raw = "%$1" if $args_str =~ /\A\$([A-Za-z_]\w*)\{[^{}]+\}\z/;
                $k_raw =~ s/^\s+|\s+$//g;
                my $k_js = ($k_raw =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/) ? _j($k_raw) : $self->emit_expr($k_raw);
                $self->{used_pl}{exists} = 1;
                $out .= '__pe.pl.exists(' . $self->emit_expr($obj_raw) . ', ' . $k_js . ')';
                $i = $end_p;
                next;
            }
            $self->_fail("exists $args_str is not supported: exists(\$h->{key}) tells whether a hash has a key");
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
        if ($rest =~ /\A([A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_]\w*)*)\s*\(/) {
            my $fn = $1;
            my ($args_str, $end_p) = _read_parens($code, $i + length($&) - 1);
            $self->_fail("$fn(...) is server code: the browser can't call a package's functions (call it in a server function, or, when it needs no state, in a my before the markup and any if on state)")
                if $fn =~ /::/;
            $self->_fail("$fn(...) is not supported") if $UNSUPPORTED_FUNCS{$fn};
            my @a_js;
            if ($fn eq 'pop' || $fn eq 'shift') {
                $self->{used_pl}{$fn} = 1;
                $out .= "__pe.pl.$fn(" . $self->emit_expr($args_str) . ')';
                $i = $end_p;
                next;
            }
            # (a lowercase function of no sub here and no builtin: a server function of another .lynp file)
            my $extern = !$self->{server_fns}{$fn} && !$self->{browser_fns}{$fn} && !$PL_FUNCS{$fn} && $fn ne 'die'
                && !$BROWSER_GLOBALS{$fn} && $fn =~ /\A[a-z][A-Za-z0-9_]*\z/ && !_perl_builtin($fn);
            # (a sub's arguments, join's, sprintf's...: a list, where an array or a hash gives its items)
            my $flat = $self->{server_fns}{$fn} || $self->{browser_fns}{$fn} || $extern || $fn =~ /\A(?:join|sprintf|die|min|max)\z/;
            my $first = 1;
            @a_js = map {
                local $self->{as_regex} = $fn eq 'split' && $first;
                $first = 0;
                $flat && /\A\s*[\@%]/ ? $self->_list_item($_, 0) : $self->emit_expr($_)
            } Lyn::Compiler::Analyzer::_split_args($args_str);

            if ($self->{server_fns}{$fn} || $extern) {
                $self->_fail("$fn() is a server function: it can't be called in a map, grep or sort block (call it in a for loop)")
                    if $self->{in_list_block};
                $self->{extern_calls}{$fn} //= $self->{line} // 1 if $extern;
                $self->{async_fns}{$fn} = 1;
                $self->{sync_await} //= "$fn()" unless $self->{in_handler};
                $self->{used_modules}{server} = 1;
                $self->{needs_async} = 1;
                $out .= 'await __lyn.callServer(' . _j($fn) . ', [' . join(', ', @a_js) . '])';
            } elsif ($self->{browser_fns}{$fn}) {
                $out .= "__pe.fn.$fn(" . join(', ', @a_js) . ')';
            } elsif (my $pl_name = $PL_FUNCS{$fn}) {
                $self->{used_pl}{$pl_name} = 1;
                $out .= "__pe.pl.$pl_name(" . join(', ', @a_js) . ')';
            } elsif ($fn eq 'die') {
                $self->{used_pl}{die} = 1;
                $out .= '__pe.pl.die(' . join(', ', @a_js) . ')';
            } elsif ($BROWSER_GLOBALS{$fn}) {
                $out .= "$fn(" . join(', ', @a_js) . ')';
            } else {
                $self->_fail("$fn() is not supported: the browser can call the subs of the .lynp files (one that only runs on the "
                    . 'server becomes a server function) and the builtins in docs/browser-stdlib.md');
            }
            $i = $end_p;
            next;
        }

        # A named operator without parentheses: `lc $name`, `defined $x`
        if ($rest =~ /\A(defined|ref|lc|uc|lcfirst|ucfirst|length|int|abs|exists|chomp|trim|pop|shift|die)\s+(?=[\$\@'"\d(])/) {
            my $fn = $1;
            my $arg = substr($code, $i + length($&));
            $self->_fail("write $fn(...) with parentheses here")
                if ($fn ne 'die' && _has_top_comma($arg)) || _scan_ops_any($arg) || $arg =~ /\A\s*\(.*\)\s*\S/s;
            $out .= $self->emit_expr("$fn($arg)");
            $i = $len;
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

        # A bare word: a name before `=>` is a string (`label => 'x'`); anything else is a compile error
        if ($rest =~ /\A([A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_]\w*)*)/) {
            my $w = $1;
            if (substr($code, $i + length($w)) =~ /\A\s*=>/ && $w !~ /::/) {
                $out .= _j($w);
                $i += length($w);
                next;
            }
            $self->_fail($w =~ /\A(?:my|our|local|state)\z/ ? "a declaration (my ...) inside an expression: declare it in a statement of its own"
                : $w =~ /\A(?:sub)\z/ ? 'an anonymous sub inside an expression (only an event handler can be one)'
                : $w =~ /\A(?:do|eval|if|unless|for|foreach|while|until|return|next|last|wantarray|print|printf|say|warn|local)\z/ ? "$w here (inside an expression) is not supported"
                : $w =~ /::/ ? "$w is server code"
                : "the bare word $w (a Perl function without parentheses, a constant or a JS global) is not supported: write name(...) for a function, '$w' for a string");
        }

        if ($rest =~ /\A(?:->|=>|=~|!~|<=>|<<|>>|\\|&(?!&)|\|(?!\|)|\^|~|`|%|\$|\@|#)/) {
            my $what = $&;
            my %why = ('->' => '-> after a call or a list (assign it to a variable first)', '=>' => 'a => outside a hash { ... }',
                '\\' => 'references (\\$x, \\@x): use [ ... ] and { ... }', '%' => 'this %', '$' => 'this $', '@' => 'this @', '#' => '#');
            $self->_fail('this Perl is not supported: ' . ($why{$what} // "the operator $what") . ' (in: ' . substr($code, 0, 80) . ')');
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

        my $ch = substr($code, $i, 1);
        $self->_fail("this Perl is not supported: '$ch' (in: " . substr($code, 0, 80) . ')') unless $ch =~ /[(),;?:!<>=+\-*\/\[\]]/;
        $out .= $ch;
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
        # A component in markup the browser renders again: one of this file without state, rendered by its
        # compiled render (JsEmitter adds __pe.cmp.Name for each one used)
        my $cname = $node->{name};
        my $info = $self->{components}{$cname};
        $self->_fail("<$cname> is not a component of this .lynp file: a component in markup the browser renders again "
            . '(a map, a condition or text that reads state) must be in the same file') unless $info;
        $self->_fail("<$cname> has its own state (state, context, live or call): it can't be in markup the browser "
            . 'renders again (a map, a condition or text that reads state); give it its data as props instead') if $info->{stateful};
        $self->{child_comps}{$cname} = 1;
        my $kids = '';
        if (@{ $node->{children} }) {
            my @kids = map { $self->emit_jsx_vnode($_) } @{ $node->{children} };
            $kids = ', __pe.frag(' . join(', ', @kids) . ')';
        }
        my $vnode = "__pe.c(__pe.cmp.$cname, { " . join(', ', @pairs) . " }$kids)";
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
    if ($vn =~ /\A__lyn_err_(status|data)\z/) {    # (see emit_expr)
        my $v = $self->{in_catch} ? '__err' : $self->{eval_err};
        $self->_fail('$@ is read where no eval { ... } before it in this block sets it: write eval { ... }; if ($@) { ... }')
            unless defined $v;
        return "($v ? ($v.$1 ?? null) : null)";
    }
    if (my $v = $self->_value_of("\$$vn")) {
        return $self->emit_value($v, "\$$vn");
    }
    return "s.$vn" if $self->{state_vars}{$vn};
    if (exists $self->{derived_vars}{$vn}) {
        return '(' . $self->_operand($self->{derived_vars}{$vn}) . ')';
    }
    return "p.$vn" if $self->{prop_vars}{$vn} || $self->{plain_locals}{$vn};
    if (exists $self->{call_runners}{$vn}) {
        $self->{used_modules}{call} = 1;
        return "(...__a) => s.__call($self->{call_runners}{$vn}, ...__a)";
    }
    if (my $why = $self->{server_locals}{$vn}) {
        $self->_fail("\$$vn can't be computed in the browser: $why");
    }
    $self->_fail('$_ outside map, grep or a for loop') if $vn eq '_';
    $self->_fail("\$$vn is not defined in this browser code (state, props, a local the browser can compute, or a my variable of the handler)");
}

sub _emit_interpolated_string ($self, $inner) {
    my @parts;
    my $lit = '';
    my $flush = sub { push @parts, _j(_unescape_dq($lit)) if length $lit; $lit = ''; };
    my $add = sub ($js) { $flush->(); $self->{used_pl}{str} = 1; push @parts, "__pe.pl.str($js)"; };
    my $join = sub ($list_js) { $flush->(); $self->{used_pl}{join} = 1; push @parts, "__pe.pl.join(\" \", $list_js)"; };
    # One subscript of a longer chain: "$h->{a}{b}", "$rows->[0]{name}", "$h->{$k}->[1]"
    my $sub = qr/\{(?:[A-Za-z_][A-Za-z0-9_]*|\d+|\$[A-Za-z_][A-Za-z0-9_]*|'[^'\\]*')\}|\[(?:-?\d+|\$[A-Za-z_][A-Za-z0-9_]*)\]/;
    my $len = length $inner;
    pos($inner) = 0;
    while (pos($inner) < $len) {
        my $at = pos($inner);
        if ($inner =~ /\G(\\.)/gcs) { $lit .= $1; next; }
        # "$#name", "$#{$aref}", "$#$aref": the last index
        if ($inner =~ /\G\$#(?=[\{\$A-Za-z_])/gc) {
            my $at2 = pos($inner);
            my $target;
            if (substr($inner, $at2, 1) eq '{') {
                my $close = Lyn::Compiler::Analyzer::_find_matching_brace($inner, $at2);
                $self->_fail('"$#{" without its closing brace in a string') if $close < 0;
                $target = '$#' . substr($inner, $at2, $close - $at2 + 1);
                pos($inner) = $close + 1;
            } else {
                $inner =~ /\G(\$?[A-Za-z_]\w*)/gc;
                $target = "\$#$1";
            }
            $add->($self->emit_expr($target));
            next;
        }
        # "$@": the error of the eval before it
        if ($inner =~ /\G\$\@/gc) {
            $add->($self->emit_expr('$@'));
            next;
        }
        # $1, $2..., $&: the last match's
        if ($inner =~ /\G\$(\d+|&)/gc) {
            $self->{used_pl}{cap} = 1;
            $add->('__pe.pl.cap(' . ($1 eq '&' ? 0 : $1) . ')');
            next;
        }
        # "@{[ EXPR ]}" / "@{$aref}" / "@$aref" / "@name": the list's items joined with spaces
        if ($inner =~ /\G\@\{/gc) {
            my $close = Lyn::Compiler::Analyzer::_find_matching_brace($inner, $at + 1);
            $self->_fail('"@{" without its closing brace in a string') if $close < 0;
            my $body = substr($inner, $at + 2, $close - $at - 2);
            pos($inner) = $close + 1;
            if ($body =~ /\A\s*\[(.*)\]\s*\z/s) {
                $join->($self->_emit_list($1));
            } else {
                $self->{used_pl}{list} = 1;
                $join->('__pe.pl.list(' . $self->emit_expr($body) . ')');
            }
            next;
        }
        if ($inner =~ /\G\@(\$[A-Za-z_]\w*)/gc) {
            $self->{used_pl}{list} = 1;
            $join->('__pe.pl.list(' . $self->emit_expr($1) . ')');
            next;
        }
        if ($inner =~ /\G\@([A-Za-z_]\w*)/gc) {
            my $name = $1;
            $self->_fail("\"\@$name\" in a double-quoted string is the array \@$name, which this code doesn't have: write \\\@ for an @")
                unless $self->{arrays}{$name} || $self->_value_of("\@$name");
            $join->($self->_array_name($name));
            next;
        }
        # "$name[0]" of a `my @name` array
        if ($inner =~ /\G\$([A-Za-z_]\w*)\[/gc && ($self->{arrays}{$1} || $self->_value_of("\@$1"))) {
            my $name = $1;
            my ($idx, $after) = _read_brackets($inner, pos($inner) - 1);
            pos($inner) = $after;
            $self->{used_pl}{at} = 1;
            $add->('__pe.pl.at(' . $self->_array_name($name) . ', ' . $self->emit_expr($idx) . ')');
            next;
        }
        pos($inner) = $at;
        if ($inner =~ /\G\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*)(?:->\{([A-Za-z0-9_-]+|\$[A-Za-z_][A-Za-z0-9_]*)\}(?!(?:->)?$sub)|(->$sub(?:(?:->)?$sub)*))?)/gc) {
            if (defined(my $chain = $4)) {
                $add->($self->emit_expr("\$$2$chain"));
                next;
            }
            my $vname = $1 // $2;
            my $key   = $3;
            my $ref = $self->_var_ref($vname);
            if (defined $key && $key =~ /\A\$(.+)\z/) { # "$h->{$k}"
                $self->{used_pl}{pk} = 1;
                $ref = "($ref?.[__pe.pl.pk(" . $self->_var_ref($1) . ")] ?? null)";
            } elsif (defined $key) {
                $ref = "($ref?.[" . _j($key) . "] ?? null)";
            }
            $add->($ref);
            next;
        }
        $inner =~ /\G([^\\\$\@]+|.)/gcs;
        $lit .= $1;
    }
    $flush->();
    return '""' unless @parts;
    return @parts == 1 ? $parts[0] : '(' . join(' + ', @parts) . ')';
}

my %DQ_ESC = (n => "\n", t => "\t", r => "\r", e => "\e", 0 => "\0", a => "\a", f => "\f");
sub _unescape_dq ($s) {
    $s =~ s/\\(x\{([0-9A-Fa-f]+)\}|x([0-9A-Fa-f]{1,2})|.)/
        defined $2 ? chr(hex $2) : defined $3 ? chr(hex $3) : ($DQ_ESC{$1} \/\/ $1)/gse;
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
# Regular expressions. Perl's and JS's agree on most of what pages use; what JS has no form for is a compile error.

my %QL_CLOSE = ('(' => ')', '[' => ']', '{' => '}', '<' => '>');

# A quote-like operator at $pos: m/../, /../, qr/../, s/../../, tr/../../, y/../../. Returns
# { kind, pattern, repl, flags, end } or undef when there is none there.
sub _read_quotelike ($code, $pos) {
    my $rest = substr($code, $pos);
    my ($kind, $at);
    if ($rest =~ /\A\//) {
        ($kind, $at) = ('m', $pos);
    } elsif ($rest =~ /\A(m|qr|s|tr|y)\s*([^\w\s=,;\)])/ ) {
        ($kind, $at) = ($1, $pos + length($&) - 1);
        $kind = 'tr' if $kind eq 'y';
    } else {
        return undef;
    }
    my ($pat, $next) = _read_ql_part($code, $at);
    return undef unless defined $pat;
    my $repl;
    if ($kind eq 's' || $kind eq 'tr') {
        my $open = substr($code, $at, 1);
        if ($QL_CLOSE{$open}) {
            my $j = $next;
            $j++ while $j < length($code) && substr($code, $j, 1) =~ /\s/;
            ($repl, $next) = _read_ql_part($code, $j);
        } else {
            ($repl, $next) = _read_ql_part($code, $next - 1);
        }
        return undef unless defined $repl;
    }
    my ($flags) = substr($code, $next) =~ /\A([a-z]*)/;
    return { kind => $kind, pattern => $pat, repl => $repl, flags => $flags, end => $next + length($flags) };
}

# The text between the delimiter at $at and its closing one: (text, position after the closing delimiter)
sub _read_ql_part ($code, $at) {
    my $open = substr($code, $at, 1);
    my $close = $QL_CLOSE{$open} // $open;
    my $len = length($code);
    my ($depth, $i) = (1, $at + 1);
    while ($i < $len) {
        my $c = substr($code, $i, 1);
        if ($c eq '\\') { $i += 2; next; }
        if ($c eq $close && $open ne $close) { return (substr($code, $at + 1, $i - $at - 1), $i + 1) if --$depth == 0; }
        elsif ($c eq $close) { return (substr($code, $at + 1, $i - $at - 1), $i + 1); }
        elsif ($c eq $open && $open ne $close) { $depth++; }
        $i++;
    }
    return (undef, $len);
}

# A Perl pattern as a JS regex literal
sub _regex_js ($self, $pat, $flags) {
    my %f = map { $_ => 1 } split //, $flags;
    for my $fl (keys %f) {
        $self->_fail("the regex flag /$fl has no JS form") unless $fl =~ /\A[imsxgore]\z/;
    }
    if ($f{x}) {
        # /x: whitespace and # comments outside character classes are not part of the pattern
        my ($out, $in_class) = ('', 0);
        for (my $i = 0; $i < length($pat); $i++) {
            my $c = substr($pat, $i, 1);
            if ($c eq '\\') { $out .= substr($pat, $i, 2); $i++; next; }
            if ($in_class) { $in_class = 0 if $c eq ']'; $out .= $c; next; }
            if ($c eq '[') { $in_class = 1; $out .= $c; next; }
            next if $c =~ /\s/;
            if ($c eq '#') { $i++ while $i < length($pat) && substr($pat, $i, 1) ne "\n"; next; }
            $out .= $c;
        }
        $pat = $out;
    }
    $self->_fail("a variable in a regex (/$pat/): build the pattern on the server, or compare with index() / eq")
        if $pat =~ /(?<!\\)(?:\\\\)*[\$\@](?=[A-Za-z_\{])/;
    for my $bad ([ qr/\\[GKQEXRNhHvV]|\\[pP]\{|\(\?[#>|]|\(\?[a-z^-]+[):]|\[\[:|[*+?}]\+/, 'uses Perl regex features JS has no form for' ]) {
        $self->_fail("the regex /$pat/ $bad->[1]") if $pat =~ $bad->[0];
    }
    # \A, \z, \Z and Perl's $ (end, or before a final newline)
    my ($out, $in_class) = ('', 0);
    for (my $i = 0; $i < length($pat); $i++) {
        my $c = substr($pat, $i, 1);
        if ($c eq '\\') {
            my $n = substr($pat, $i + 1, 1);
            $i++;
            if (!$in_class && $n eq 'A') { $self->_fail('\A with the /m flag has no JS form') if $f{m}; $out .= '^'; next; }
            if (!$in_class && $n eq 'z') { $self->_fail('\z with the /m flag has no JS form') if $f{m}; $out .= '$'; next; }
            if (!$in_class && $n eq 'Z') { $self->_fail('\Z with the /m flag has no JS form') if $f{m}; $out .= '(?=\n?$)'; next; }
            # (JS's /u regexes, which see characters as Perl does, allow only these escapes)
            if ($n eq 'x' && substr($pat, $i + 1) =~ /\A\{([0-9A-Fa-f]+)\}/) { $out .= "\\u{$1}"; $i += length($&); next; }
            if ($n eq 'e') { $out .= '\\x1b'; next; }
            if ($n =~ /[lLuUE]/) { $self->_fail("\\$n in a regex has no JS form"); }
            if ($n =~ /[A-Za-z0-9]/ || ($n eq '-' && $in_class) || $n =~ m{[\^\$\\.*+?()\[\]{}|/]}) { $out .= "\\$n"; next; }
            $out .= sprintf('\\u{%X}', ord $n);
            next;
        }
        if ($in_class) { $in_class = 0 if $c eq ']'; $out .= $c; next; }
        if ($c eq '[') {
            $self->_fail("POSIX classes ([[:alpha:]]) in a regex have no JS form") if substr($pat, $i, 2) eq '[[' && substr($pat, $i + 1) =~ /\A\[:\^?\w+:\]/;
            $in_class = 1;
            $out .= $c;
            if (substr($pat, $i + 1, 1) eq '^') { $out .= '^'; $i++; }
            if (substr($pat, $i + 1, 1) eq ']') { $out .= '\\]'; $i++; }   # ([]a] and [^]a]: the ] is a character)
            next;
        }
        if ($c eq '$' && !$f{m}) { $out .= '(?=\n?$)'; next; }
        if ($c eq '/') { $out .= '\/'; next; }
        if ($c eq '{') {
            if (substr($pat, $i) =~ /\A(\{\d+(?:,\d*)?\})/ and my $q = $1 and $out =~ /[^(|]\z/) { $out .= $q; $i += length($q) - 1; next; }
            $out .= '\\{';
            next;
        }
        if ($c eq '}' || $c eq ']') { $out .= "\\$c"; next; }
        $out .= $c;
    }
    my $js_flags = join('', grep { $f{$_} } qw(g i m s)) . 'u';
    return "/$out/$js_flags";
}

# `LEFT =~ RIGHT` / `LEFT !~ RIGHT` at the top of an expression: (left, op, right) or an empty list
sub _split_binding ($code) {
    my $len = length($code);
    my $depth = 0;
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($code, $i, 1);
        if ($c eq "'" || $c eq '"') {
            (undef, my $ni) = _read_str($code, $i, $c);
            $i = $ni - 1;
            next;
        }
        if ($c =~ /[\(\[\{]/) { $depth++; next; }
        if ($c =~ /[\)\]\}]/) { $depth-- if $depth > 0; next; }
        if (!$depth && (substr($code, $i, 2) eq '=~' || substr($code, $i, 2) eq '!~')) {
            return (substr($code, 0, $i), substr($code, $i, 2), substr($code, $i + 2));
        }
    }
    return ();
}

# `$s =~ /re/`, `$s !~ m{re}i`, `$s =~ s/a/b/r`: a match gives 1 or "" (and sets $1, $2...), s///r the new string
sub _emit_binding ($self, $left, $op, $right) {
    $right =~ s/^\s+|\s+$//g;
    my $q = _read_quotelike($right, 0);
    $self->_fail("$op needs a regex on its right (=~ /.../ or s/.../.../r): $right") unless $q && $q->{end} == length($right);
    my $str = $self->_str($left);
    if ($q->{kind} eq 'm' || $q->{kind} eq 'qr') {
        $self->_fail('m//g in browser code (use split, or a while loop on the server)') if $q->{flags} =~ /g/;
        $self->{used_pl}{match} = 1;
        my $js = '__pe.pl.match(' . $str . ', ' . $self->_regex_js($q->{pattern}, $q->{flags}) . ')';
        return $op eq '!~' ? "($js ? \"\" : 1)" : $js;
    }
    if ($q->{kind} eq 's') {
        $self->_fail('s/// changes a variable: write it as its own statement ($x =~ s/a/b/;), or use the /r flag for the new string')
            unless $q->{flags} =~ /r/ && $op eq '=~';
        $self->{used_pl}{subst} = 1;
        return '__pe.pl.subst(' . $str . ', ' . $self->_regex_js($q->{pattern}, $q->{flags}) . ', ' . $self->_subst_repl($q) . ')[0]';
    }
    $self->_fail('tr/// and y/// are not supported in browser code');
}

# `$s =~ /(a)(b)/` where a list goes: its groups ($n of them are wanted), 1 when it has none, nothing without a match.
# undef for anything else.
sub _match_list ($self, $code, $n) {
    my ($left, $op, $right) = _split_binding($code);
    return undef unless defined $op && $op eq '=~' && !_scan_ops_any($left);
    my $q = _read_quotelike($right =~ s/\A\s+|\s+\z//gr, 0);
    return undef unless $q && $q->{kind} eq 'm' && ($right =~ s/\A\s+|\s+\z//gr) !~ /\Aqr/;
    my $js = $self->emit_cond($code);
    my @in = $q->{pattern} =~ /\\.|\[\^?\]?(?:\\.|[^\]\\])*\]|(\((?!\?)|\(\?<[A-Za-z_])/gs;
    my $groups = grep { defined } @in;    # (an escaped one and one in a class are none)
    $self->{used_pl}{cap} = 1 if $groups;
    return "($js ? [" . ($groups ? join(', ', map { "__pe.pl.cap($_)" } 1 .. ($groups < $n ? $groups : $n)) : 1) . '] : [])';
}

# s/// as (regex JS, replacement function JS, flags, end)
sub _read_subst ($self, $code, $pos) {
    my $q = _read_quotelike($code, $pos);
    $self->_fail('a substitution this compiler can\'t read') unless $q && $q->{kind} eq 's';
    $self->_fail('s///r as a statement does nothing') if $q->{flags} =~ /r/;
    $self->{used_pl}{subst} = 1;
    return ($self->_regex_js($q->{pattern}, $q->{flags}), $self->_subst_repl($q), $q->{flags}, $q->{end});
}

sub _subst_repl ($self, $q) {
    return '() => (' . $self->emit_expr($q->{repl}) . ')' if $q->{flags} =~ /e/;
    $self->{used_pl}{str} = 1;
    return '() => (' . $self->_emit_interpolated_string($q->{repl}) . ')';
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
            # A regex operand: m/../, qr{..}, s/../../ (with =~ before it), qw(..)
            if ($rest =~ /\A(?:m|qr|s|tr|y|qw)\s*[^\w\s=,;\)]/) {
                if ($rest =~ /\Aqw/) {
                    my (undef, $end) = _read_ql_part($code, $i + length($&) - 1);
                    $i = $end;
                    $operand = 0;
                    next;
                }
                if (my $q = _read_quotelike($code, $i)) {
                    $i = $q->{end};
                    $operand = 0;
                    next;
                }
            }
            # A named unary operator and its one operand (`lc $x eq 'a'` is lc($x) eq 'a'); before an arithmetic
            # operator, which would be part of its operand (`length $x + 1`), the token translator asks for parens
            if ($rest =~ /\A(?:defined|ref|lc|uc|lcfirst|ucfirst|length|int|abs|exists|chomp|trim)\s+(?=[\$'"\d])/) {
                my $j = $i + length($&);
                my $term = _read_term($code, $j);
                if (defined $term) {
                    my $after_t = substr($code, $term);
                    return undef if $after_t =~ /\A\s*(?:[-+*\/.%]|x\b|\*\*)/;
                    $i = $term;
                    $operand = 0;
                    next;
                }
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
        # Regex binding is part of its operand: `$s =~ /re/ && $t` splits at the &&
        if ($rest =~ /\A[=!]~\s*/) {
            my $q = _read_quotelike($code, $i + length($&));
            return undef unless $q;
            $i = $q->{end};
            next;
        }
        # An operator: assignments, lists, ranges and bitwise ones are left to the token translator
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

# The end of one simple term at $pos (`$x`, `$h->{a}[0]`, `@$l`, `@{$l}`, a string or a number), or undef
sub _read_term ($code, $pos) {
    my $rest = substr($code, $pos);
    if ($rest =~ /\A(?:'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|\d[\d_.eE]*)/) {
        return $pos + length($&);
    }
    if ($rest =~ /\A\@\{/) {
        my $e = Lyn::Compiler::Analyzer::_find_matching_brace($code, $pos + 1);
        return $e > 0 ? $e + 1 : undef;
    }
    return undef unless $rest =~ /\A[\$\@]\$?[A-Za-z_]\w*/;
    my $end = $pos + length($&);
    my $len = length($code);
    while ($end < $len) {
        my $r = substr($code, $end);
        if ($r =~ /\A(?:->)?\{/) {
            my $e = Lyn::Compiler::Analyzer::_find_matching_brace($code, $end + ($r =~ /\A->/ ? 2 : 0));
            return undef if $e < 0;
            $end = $e + 1;
        } elsif ($r =~ /\A(?:->)?\[/) {
            my (undef, $e) = _read_brackets($code, $end + ($r =~ /\A->/ ? 2 : 0));
            $end = $e;
        } elsif ($r =~ /\A->[A-Za-z_]\w*/) {
            $end += length($&);
        } else {
            last;
        }
    }
    return $end;
}

# A condition: JS true or false
sub emit_cond ($self, $raw) {
    my $js = $self->_emit_ops($raw, 1);
    return $js if defined $js;
    $self->{used_pl}{truthy} = 1;
    return '__pe.pl.truthy(' . $self->_operand($raw) . ')';    # (`if (@$rows)`: whether it has any)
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
