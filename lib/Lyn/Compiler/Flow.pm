package Lyn::Compiler::Flow;
use v5.34;
use strict;
use warnings;
use feature qw(signatures state);
no warnings 'experimental::signatures';

use Lyn::Errors;

# What a component's body computes, followed through its if/elsif/else, so that the browser can compute it again.
#
# The body is read as statements (parse) and run once on symbols (analyze): at each point every variable has a VALUE,
# and each `return` is a SITE that keeps the values its markup can read. When the branches of an if meet again, a
# variable they gave different values becomes a tree, `cond ? then : else`. What the component returns is such a tree
# too, with a site at each end.
#
# A value (a hash with `k`):
#   state    state/context/live/call variable: s.name in the browser
#   plain    computed on the server, from no state: the browser gets the value itself (p.name), and only the parts of
#            the page that were rendered decide what is sent (see "What the browser gets" below)
#   leaf     Perl code the browser computes again, with the values it read (ctx)
#   tree     cond ? then : else
#   handler  `my $save = sub { ... };`
#   runner   the $run of a call()
#   late     computed after a return that depends on state: the browser may have no value for it
#   bad      changed in a way the browser can't follow (why)
#   children the markup a parent put inside the component
#   before   the page's title as it was before the component
#   over     a title that may be undef, which leaves the one before it (prev)
# Each has `react`: 1 when it depends on state, 2 when on Page->path only (both: 3), 0 when the server's value stays.
#
# A condition (a hash with `t`):
#   k     reads no state: the server decides it, and the browser gets its answer (p.__if3), not what it read
#   code  reads state: the browser decides it
#   and, or, not   of those, so that `$is_admin && $open` is the server's decision and the browser's
#   const is true or false whatever happens (is)
# A condition held in a variable (`my $show = $is_admin && $open;`) is the condition it was given, also when it is
# tested with `$show == 1`, `defined $show` and the like: see _tested.

my $A = 'Lyn::Compiler::Analyzer';

sub new ($class, %o) {
    return bless {
        file        => $o{file} // '<eval>',
        jsx         => $o{jsx} // [],
        name        => $o{name} // 'Component',
        line        => $o{line} // 1,
        interactive => $o{interactive} ? 1 : 0,
        computed    => $o{computed} // {},    # state() variables that the body assigns: here they are plain ones
        computed_id => {},                    # (their numbers in a scope)
        assigned    => {},                    # state() variables found assigned in the body
        seq         => 0,
        sites       => [],
        effects     => [],
        state_vars  => [], context_vars => [], live_vars => [], call_specs => [], handlers => [],
        keys        => {},    # browser prop name => value id
        key_of      => {}, kept => {}, sent => {},    # by value id: its prop name, whether it is kept for later, sent
    }, $class;
}

sub _err ($self, $msg, $line) {
    die Lyn::CompileError->new($msg, file => $self->{file}, line => $line // $self->{line}, col => 1);
}

# ---------------------------------------------------------------------------------------------------------------
# Reading Perl code: comments, strings, brackets, operators outside them
# ---------------------------------------------------------------------------------------------------------------

# Where a comment, a string or a quote-like operator that starts at $i ends, or undef when none starts there
sub _skip ($src, $i) {
    my $c = substr($src, $i, 1);
    if ($c eq '#') {
        return undef if $i > 0 && substr($src, $i - 1, 1) eq '$';
        my $nl = index($src, "\n", $i);
        return $nl < 0 ? length($src) : $nl;
    }
    if ($c eq "'" || $c eq '"') {
        my $len = length($src);
        my $j = $i + 1;
        while ($j < $len) {
            my $d = substr($src, $j, 1);
            if ($d eq '\\') { $j += 2; next; }
            return $j + 1 if $d eq $c;
            $j++;
        }
        return $len;
    }
    if ($c =~ m{[/mqsty]}) {
        no strict 'refs';
        my $e = &{"${A}::_quotelike_end"}($src, $i);
        return $e if $e > 0;
    }
    return undef;
}

# The position after the bracket that closes the one at $at, or -1
sub _match ($src, $at) {
    my %close = ('(' => ')', '[' => ']', '{' => '}');
    my @open;
    my $len = length($src);
    for (my $i = $at; $i < $len;) {
        if (defined(my $e = _skip($src, $i))) { $i = $e > $i ? $e : $i + 1; next; }
        my $c = substr($src, $i, 1);
        if ($close{$c}) { push @open, $close{$c}; }
        elsif ($c =~ /[\)\]\}]/) {
            return -1 if !@open || pop(@open) ne $c;
            return $i + 1 unless @open;
        }
        $i++;
    }
    return -1;
}

# The code without its comments (its lines stay where they are)
sub _decomment ($src) {
    return $src if index($src, '#') < 0;
    my ($out, $len) = ('', length($src));
    for (my $i = 0; $i < $len;) {
        my $e = _skip($src, $i);
        if (defined $e) {
            $out .= substr($src, $i, $e - $i) unless substr($src, $i, 1) eq '#';
            $i = $e > $i ? $e : $i + 1;
            next;
        }
        $out .= substr($src, $i++, 1);
    }
    return $out;
}

# The code with what is inside its strings and patterns blanked: what is left is code
sub _mask ($src) {
    my ($out, $len) = ('', length($src));
    for (my $i = 0; $i < $len;) {
        my $e = _skip($src, $i);
        if (defined $e && $e > $i) {
            my $tok = substr($src, $i, $e - $i);
            my ($op) = $tok =~ /\A([a-z]*\s*.)/s;
            $out .= $op . (' ' x (length($tok) - length($op) - 1)) . (length($tok) > length($op) ? "'" : '');
            $i = $e;
            next;
        }
        $out .= substr($src, $i++, 1);
    }
    return $out;
}

# The operators and words outside brackets and strings: [position, length, what]
sub _tokens ($src) {
    my @out;
    my $len = length($src);
    for (my $i = 0; $i < $len;) {
        if (defined(my $e = _skip($src, $i))) { $i = $e > $i ? $e : $i + 1; next; }
        my $c = substr($src, $i, 1);
        if ($c =~ /[\(\[\{]/) {
            my $e = _match($src, $i);
            $i = $e > 0 ? $e : $len;
            next;
        }
        pos($src) = $i;
        if ($src =~ /\G(?:\$\#?|[\@%&])\$*[A-Za-z_]\w*(?:::\w+)*/gc || $src =~ /\G->\s*\w*/gc || $src =~ /\G\$[\@_!0-9&]/gc) {
            $i = pos($src);
            next;
        }
        if ($src =~ m{\G(?:&&=|\|\|=|//=|\*\*=|<<=|>>=|[-+*/.%|&^]=(?![=~]))}gc) {
            push @out, [ $i, $+[0] - $i, 'assign' ];
        } elsif ($src =~ m{\G(&&|\|\||//|=>|\.\.\.?)}gc) {
            push @out, [ $i, length($1), $1 ];
        } elsif ($src =~ /\G(?:==|=~|!=|!~|<=>|<=|>=|::)/gc) {
            # (a comparison)
        } elsif ($src =~ /\G=/gc) {
            push @out, [ $i, 1, 'assign' ];
        } elsif ($src =~ /\G([?:,!;])/gc) {
            push @out, [ $i, 1, $1 ];
        } elsif ($src =~ /\G(\+\+|--)/gc) {
            push @out, [ $i, 2, $1 ];
        } elsif ($src =~ /\G([A-Za-z_]\w*(?:::\w+)*)/gc) {
            my $w = $1;
            push @out, [ $i, length($w), $w ] unless $src =~ /\G\s*=>/;
            pos($src) = $i + length($w);
        } elsif ($src =~ /\G\d[\w.]*/gc) {
            # (a number)
        } else {
            $src =~ /\G./gcs;
        }
        $i = pos($src) // $i + 1;
    }
    return @out;
}

sub _trim ($s) { return $s =~ s/\A\s+|\s+\z//gr }

sub _strip ($code) {
    $code = _trim($code);
    while ($code =~ /\A\(/ && _match($code, 0) == length($code)) {
        $code = _trim(substr($code, 1, -1));
    }
    return $code;
}

# `COND ? A : B`: the three, or an empty list
sub _ternary ($code) {
    return () if index($code, '?') < 0;
    my @t = grep { $_->[2] =~ /\A(?:[?:,]|=>|assign|and|or|xor|not|return)\z/ } _tokens($code);
    return () if !@t || grep { $_->[2] !~ /\A[?:]\z/ } @t;
    return () unless $t[0][2] eq '?';
    my $depth = 0;
    for my $t (@t) {
        if ($t->[2] eq '?') { $depth++; next; }
        next if --$depth;
        return (substr($code, 0, $t[0][0]), substr($code, $t[0][0] + 1, $t->[0] - $t[0][0] - 1), substr($code, $t->[0] + 1));
    }
    return ();
}

# The operands of the loosest and/or of a condition: ('and' | 'or' | 'not', operands...), or an empty list
sub _logic ($code) {
    my @t = _tokens($code);
    return () if grep { $_->[2] =~ /\A(?:,|=>|assign|xor|my|\.\.\.?)\z/ } @t;
    my $split = sub ($op, $word) {
        my ($from, @parts) = (0);
        for my $t (grep { $_->[2] eq $op } @t) {
            push @parts, substr($code, $from, $t->[0] - $from);
            $from = $t->[0] + $t->[1];
        }
        return ($word, @parts, substr($code, $from));
    };
    my %has = map { $_->[2] => 1 } @t;
    return $split->('or', 'or')   if $has{or};
    return $split->('and', 'and') if $has{and};
    return ('not', substr($code, $t[0][0] + 3)) if $has{not} && _trim(substr($code, 0, $t[0][0])) eq '' && $t[0][2] eq 'not';
    return () if $has{'?'} || $has{not};
    return $split->('||', 'or')  if $has{'||'} && !$has{'//'};
    return () if $has{'//'};
    return $split->('&&', 'and') if $has{'&&'};
    if ($code =~ /\A\s*!\s*(.*)\z/s) {
        my $rest = _trim($1);
        return ('not', $rest) if $rest !~ /\A!/ && _test_of($rest) && $rest =~ /\A(?:defined|length)\b/;
        my $inner = $rest =~ s/\A[!\s]+//r;    # (!!$x)
        return ('not', $rest) if $inner =~ /\A\$\w+\z/ || ($inner =~ /\A\(/ && _match($inner, 0) == length($inner));
    }
    return ();
}

# Whether code has a `return` of the sub it is in (one inside `sub { ... }` or `eval { ... }` is not)
sub _returns ($code) {
    return 0 unless $code =~ /\breturn\b/;
    my $m = _mask($code);
    while ($m =~ /\b(?:sub\s*(?:\([^)]*\)\s*)?|eval\s*)\{/g) {
        my $at = $+[0] - 1;
        my $e = _match($m, $at);
        last if $e < 0;
        substr($m, $at, $e - $at) = substr($m, $at, $e - $at) =~ s/[^\n]/ /gr;
        pos($m) = $e;
    }
    return $m =~ /(?<![\w\$\@%>])return\b(?!\s*(?:=>|\}))/ ? $-[0] + 1 : 0;
}

# The variables code reads, as `$name`, `@name`, `%name` (a name in it: a few more is harmless)
sub _names ($code) {
    my %out;
    while ($code =~ /(\$\#|\$|\@|%)(\{?)([A-Za-z_]\w*)(?:\}?)([\[\{]?)/g) {
        my ($sig, $brace, $name, $next) = ($1, $2, $3, $4);
        pos($code) = $+[3];
        if ($sig eq '$#') { $out{"\@$name"} = 1; }
        elsif ($sig eq '$') {
            $out{"\$$name"} = 1;
            $out{ $next eq '[' ? "\@$name" : "\%$name" } = 1 if length($next) && !$brace;
        } elsif ($sig eq '@') {
            $out{"\@$name"} = 1;
            $out{"\%$name"} = 1 if $next eq '{';
        } else {
            $out{"\%$name"} = 1;
        }
    }
    return sort keys %out;
}

# The variables a statement changes: name => 'set' (another value) or 'in' (what it holds is changed in place)
# ($m: the code with its strings blanked)
sub _changed ($code, $m = _mask($code)) {
    my %out;
    my $tail = qr/(?:(?:->\s*)?(?:(?<b>\{(?:[^{}]++|(?&b))*\})|(?<s>\[(?:[^\[\]]++|(?&s))*\]))|->\s*\@\*)/;
    my $op = qr{(?:\*\*|//|\|\||&&|<<|>>|[-+*/.x%|&^])?=(?![=~>])};
    my $note = sub ($sig, $name, $path) {
        if ($sig eq '$' && $path =~ /\A\s*\[/)    { $out{"\@$name"} = 'in'; }
        elsif ($sig eq '$' && $path =~ /\A\s*\{/) { $out{"\%$name"} = 'in'; }
        elsif (length $path)                      { $out{"$sig$name"} //= 'in'; }
        else                                      { $out{"$sig$name"} = 'set'; }
    };
    while ($m =~ /(?<![\\\w])([\$\@%])([A-Za-z_]\w*)((?:$tail)*)\s*(?:$op|\+\+|--|=~\s*(?:s|tr|y)\W)/g) {
        $note->($1, $2, $3);
        pos($m) = $+[2];
    }
    while ($m =~ /(?:\+\+|--)\s*\$([A-Za-z_]\w*)((?:$tail)*)/g) { $note->('$', $1, $2); pos($m) = $+[1]; }
    while ($m =~ /\b(?:push|unshift|pop|shift|splice)\s*\(?\s*\@\{?\s*(\$?)([A-Za-z_]\w*)/g) {
        $out{ ($1 || '@') . $2 } //= 'in';
    }
    while ($m =~ /\bdelete\s*\(?\s*\$([A-Za-z_]\w*)\s*(->)?/g) { $out{ $2 ? "\$$1" : "\%$1" } //= 'in'; }
    while ($m =~ /\b(?:chomp|chop|undef)\s*\(?\s*([\$\@%][A-Za-z_]\w*)/g) { $out{$1} = 'set'; }
    if ($m =~ /\A\s*\(([^()]*)\)\s*=(?![=~])/) {
        $out{$_} = 'set' for $1 =~ /([\$\@%][A-Za-z_]\w*)/g;
    }
    return \%out;
}

# ---------------------------------------------------------------------------------------------------------------
# The body as statements: { k => 'if', branches => [{ cond, neg, body }] }, { k => 'ret', code }, loops, blocks, and
# { k => 'stmt', code } for any other
# ---------------------------------------------------------------------------------------------------------------

sub parse ($self, $body, $line) {
    return $self->_parse(_decomment($body), $line, 1);
}

sub _parse ($self, $text, $line, $tail) {
    my (@at, @nodes);
    no strict 'refs';
    local ${"${A}::BLOCK_STATEMENTS"} = 1;
    my $stmts = &{"${A}::_split_top_statements"}($text, \@at);
    for my $i (0 .. $#$stmts) {
        my $ln = $line + (() = substr($text, 0, $at[$i]) =~ /\n/g);
        push @nodes, $self->_parse_stmt($stmts->[$i], $ln, $tail && $i == $#$stmts);
    }
    return \@nodes;
}

sub _lines ($s) { return scalar(() = $s =~ /\n/g) }

sub _parse_stmt ($self, $s, $line, $tail) {
    if ($s =~ /\A(?:if|unless)\s*\(/) {
        my $n = $self->_parse_if($s, $line, $tail);
        return $n if $n;
    }
    if ($s =~ /\A(?:[A-Za-z_]\w*\s*:(?!:)\s*)?(?:for|foreach|while|until)\b[^({]*\(/) {
        my $close = _match($s, $+[0] - 1);
        if ($close > 0 && substr($s, $close) =~ /\A\s*\{/) {
            my $open = $close + $+[0] - 1;
            my $end = _match($s, $open);
            if ($end > 0 && substr($s, $end) =~ /\A\s*;?\s*\z/) {
                return { k => 'loop', line => $line, head => substr($s, 0, $open), code => substr($s, 0, $end),
                    body => $self->_parse(substr($s, $open + 1, $end - $open - 2), $line + _lines(substr($s, 0, $open + 1)), 0) };
            }
        }
    }
    if ($s =~ /\A\{/ && (my $end = _match($s, 0)) > 0) {
        my $inner = substr($s, 1, $end - 2);
        if (substr($s, $end) =~ /\A\s*;?\s*\z/ && _mask($inner) !~ /\b(?:last|next|redo)\b/) {
            return { k => 'block', line => $line, body => $self->_parse($inner, $line, $tail) };
        }
    }
    return $self->_parse_simple($s, $line, $tail);
}

sub _parse_if ($self, $s, $line, $tail) {
    my @branches;
    my $pos = 0;
    while (1) {
        my $rest = substr($s, $pos);
        last if $rest =~ /\A\s*;?\s*\z/ && @branches;
        my ($kw, $cond, $cline);
        if ($rest =~ /\A\s*(if|unless|elsif)\s*(?=\()/) {
            $kw = $1;
            return undef if ($kw eq 'elsif') != (@branches ? 1 : 0);
            my $open = $pos + $+[0];
            my $close = _match($s, $open);
            return undef if $close < 0;
            $cond = substr($s, $open + 1, $close - $open - 2);
            $cline = $line + _lines(substr($s, 0, $open + 1));
            $pos = $close;
        } elsif (@branches && defined $branches[-1]{cond} && $rest =~ /\A\s*else\b/) {
            $kw = 'else';
            $pos += $+[0];
        } else {
            return undef;
        }
        return undef unless substr($s, $pos) =~ /\A\s*(?=\{)/;
        my $open = $pos + $+[0];
        my $end = _match($s, $open);
        return undef if $end < 0;
        push @branches, { kw => $kw, cond => $cond, line => $cline, neg => $kw eq 'unless' ? 1 : 0,
            body => $self->_parse(substr($s, $open + 1, $end - $open - 2), $line + _lines(substr($s, 0, $open + 1)), $tail) };
        $pos = $end;
    }
    return { k => 'if', line => $line, branches => \@branches };
}

sub _parse_simple ($self, $s, $line, $tail) {
    $line += _lines($1) if $s =~ /\A(\s+)/;
    my $code = _trim($s);
    $code =~ s/\s*;\z//;
    return () unless length $code;
    my @t = _tokens($code);

    # `STMT if COND`, `STMT unless COND`
    my ($mod) = grep { $_->[0] > 0 && $_->[2] =~ /\A(?:if|unless|for|foreach|while|until)\z/ } @t;
    if ($mod) {
        my ($head, $cond) = (substr($code, 0, $mod->[0]), substr($code, $mod->[0] + $mod->[1]));
        if ($mod->[2] =~ /\A(?:if|unless)\z/ && $head !~ /\A\s*do\b/) {
            my @before;
            # `my $x = VALUE if COND;`: Perl leaves $x to chance when COND is false; here it is undef
            if ($head =~ /\A(my\s*(?:[\$\@%]\w+|\([^()]*\)))\s*=(?![=~])/) {
                my ($decl, $value) = ($1, substr($head, $+[0]));
                push @before, { k => 'stmt', line => $line, code => $decl };
                $head = ($decl =~ s/\Amy\s*//r) . ' =' . $value;
            }
            return (@before, $self->_one_if($mod->[2] eq 'unless', $cond, $line + _lines(substr($code, 0, $mod->[0] + $mod->[1])),
                [ $self->_parse_simple($head, $line, $tail) ], $line));
        }
        return { k => 'stmt', line => $line, code => $code };
    }

    # `COND and return X;`, `COND or $x = 1;`, `my $user = find() or return X;`
    my @ops = grep { $_->[2] =~ /\A(?:and|or)\z/ } @t;
    @ops = grep { $_->[2] =~ /\A(?:&&|\|\|)\z/ } @t unless @ops || grep { $_->[2] eq 'assign' } @t;
    if (@ops && !(grep { $_->[2] ne $ops[0][2] } @ops) && $code !~ /\Areturn\b/) {
        my ($at, $len, $op) = @{ $ops[-1] };
        my ($cond, $then) = (substr($code, 0, $at), _trim(substr($code, $at + $len)));
        if ($then =~ /\A(?:return\b|\$\w+\s*=(?![=~])|Page->(?:title|head|redirect)\b)/) {
            my @before;
            my $cline = $line;
            if ($cond =~ /\A(?:my\s*)?(\$\w+)\s*=(?![=~])/) {
                return { k => 'stmt', line => $line, code => $code } if @ops > 1;
                push @before, $self->_parse_simple($cond, $line, 0);
                $cond = $1;
            } elsif ($cond =~ /\Amy\b/ || grep { $_->[2] eq 'assign' } _tokens($cond)) {
                return { k => 'stmt', line => $line, code => $code };
            }
            return (@before, $self->_one_if(($op eq 'or' || $op eq '||') ? 1 : 0, $cond, $cline,
                [ $self->_parse_simple($then, $line + _lines(substr($code, 0, $at + $len)), 0) ], $line));
        }
    }

    if ($code =~ /\Areturn\b\s*(.*)\z/s) {
        my $v = $1;
        return { k => 'ret', line => $line, code => $v, vline => $line + _lines(substr($code, 0, length($code) - length($v))) };
    }
    # The last statement's value is what the component returns
    if ($tail && !(grep { $_->[2] =~ /\A(?:assign|\+\+|--)\z/ } @t) && $code !~ /\A(?:my|our|local|state|use|no|sub|eval|do|die|push|unshift|Page->)/) {
        return { k => 'ret', line => $line, vline => $line, code => $code, implicit => 1 }
            if $code =~ /__lyn_jsx__\(\d+\)/ || ($self->{interactive} && $code =~ /\A(?:["'\$\@(]|(?:raw_html|join|map|qq?|scalar|uc|lc|undef)\b)/);
    }
    return { k => 'stmt', line => $line, code => $code };
}

sub _one_if ($self, $neg, $cond, $cline, $body, $line) {
    return { k => 'if', line => $line, branches => [ { kw => $neg ? 'unless' : 'if', cond => $cond, line => $cline, neg => $neg ? 1 : 0, body => $body } ] };
}

# ---------------------------------------------------------------------------------------------------------------
# Running the body on symbols
# ---------------------------------------------------------------------------------------------------------------

our $NULL = { k => 'leaf', code => 'undef', kind => 'scalar', react => 0, jsx => 0, ctx => { scope => {}, store => {} } };
our $BEFORE = { k => 'before', kind => 'scalar', react => 0, jsx => 0 };

# What a variable is where nothing has given it a value
sub _none ($key) { return $key eq '#title' ? $BEFORE : $NULL }

sub analyze ($self, $body, $line, $params) {
    my $nodes = $self->{nodes} = $self->parse($body, $line);
    my $st = { scope => {}, store => {}, path => {}, in_state => 0, late => 0, loop => 0, depth => 0 };
    $self->{param_values} = [];
    for my $p (@$params) {
        my $v = $p->{name} eq 'children'
            ? { k => 'children', react => 0 }
            : { k => 'plain', react => 0, kind => 'scalar', code => '', prop => 1 };
        $self->_declare($st, '$' . $p->{name}, $v, $self->{param_values});
    }
    # (falling off the end returns nothing)
    my $end = { k => 'ret', code => '', line => $line + _lines($body), end => 1 };
    $end->{vline} = $end->{line};
    push @$nodes, $end;
    $self->{flow} = $self->_run($nodes, $st) // { k => 'fall' };
    $self->{groups} = [];
    $self->_group($self->{flow});
    $self->_effects;
    return $self;
}

sub _id ($self) { return ++$self->{seq} }

sub _clone ($st) {
    return { %$st, scope => { %{ $st->{scope} } }, store => { %{ $st->{store} } }, path => { %{ $st->{path} } } };
}

sub _ctx ($st) { return { scope => { %{ $st->{scope} } }, store => { %{ $st->{store} } } } }

# A variable gets a value. $snaps: where the server can keep that value for later (see perl_value)
sub _set ($self, $st, $bid, $sname, $v, $snaps) {
    if ($v->{k} =~ /\A(?:plain|tree)\z/ && !$v->{react}) {
        $v = { %$v } if defined $v->{bid};
        @$v{qw(bid sname id uid)} = ($bid, $sname, $self->_id, undef);
        push @$snaps, $v if $snaps;
    }
    $st->{store}{$bid} = $v;
    return $v;
}

sub _declare ($self, $st, $sname, $v, $snaps = undef) {
    my $bid = $self->_id;
    $self->_set($st, $bid, $sname, $v, $snaps);
    $st->{scope}{$sname} = $bid;
    return $bid;
}

sub value_of ($ctx, $sname) {
    my $bid = $ctx->{scope}{$sname} // return undef;
    return $ctx->{store}{$bid};
}

# What code depends on: 1 state, 2 Page->path. $top: without the markup in it.
sub react ($self, $code, $ctx, $top = 0) {
    my $r = $code =~ /\bPage->path\b/ ? 2 : 0;
    for my $n (_names($code)) {
        my $v = value_of($ctx, $n) // next;
        $r |= $v->{react} // 0;
    }
    return $r if $top;
    while ($code =~ /__lyn_jsx__\((\d+)\)/g) {
        $r |= $self->jsx_react($self->{jsx}[$1], $ctx);
    }
    return $r;
}

sub jsx_react ($self, $node, $ctx) {
    return 0 unless ref($node) eq 'HASH';
    return $self->react($node->{code}, $ctx) if $node->{type} eq 'expr';
    my $r = 0;
    for my $a (@{ $node->{attrs} // [] }) {
        $r |= $self->react($a->{value}, $ctx) if $a->{kind} eq 'expr';
    }
    $r |= $self->jsx_react($_, $ctx) for @{ $node->{children} // [] };
    return $r;
}

sub _events ($self, $code) {
    while ($code =~ /__lyn_jsx__\((\d+)\)/g) {
        return 1 if $self->_jsx_events($self->{jsx}[$1]);
    }
    return 0;
}

sub _jsx_events ($self, $node) {
    return 0 unless ref($node) eq 'HASH';
    return $self->_events($node->{code}) if $node->{type} eq 'expr';
    return 1 if grep { $_->{name} =~ /\Aon[A-Z]/ } @{ $node->{attrs} // [] };
    for my $c (@{ $node->{children} // [] }) { return 1 if $self->_jsx_events($c); }
    return 0;
}

# Whether what code gives may be (or hold) markup the browser builds: it can't go in a text binding
sub gives_markup ($self, $code, $ctx) {
    return 1 if $code =~ /__lyn_jsx__\(\d+\)/;
    for my $n (_names($code)) {
        my $v = value_of($ctx, $n) // next;
        return 1 if $v->{jsx} && $v->{react};
    }
    return 0;
}

# The value an expression gives here
sub _value ($self, $code, $st, $line, $kind = 'scalar') {
    my $ctx = _ctx($st);
    my $r = $self->react($code, $ctx);
    $r |= 1 if $self->_events($code);
    my $v = { code => $code, ctx => $ctx, line => $line, kind => $kind, jsx => 0 };
    $v->{jsx} = 1 if $code =~ /__lyn_jsx__\(\d+\)/ || grep { (value_of($ctx, $_) // {})->{jsx} } _names($code);
    return { %$v, k => 'leaf', react => $r | $st->{in_state} } if $r || $st->{in_state};
    if ($st->{late}) {
        return { %$v, k => 'leaf', react => 1 } if $v->{jsx} || $code =~ /\A\s*(?:undef|-?\d+(?:\.\d+)?|'(?:[^'\\]|\\.)*'|"(?:[^"\\\$\@]|\\.)*")\s*\z/s;
        return { %$v, k => 'late', react => 1, after => $st->{late} };
    }
    return { %$v, k => 'plain', react => 0, trivial => $code =~ /\A\s*(?:undef|''|""|-?\d+(?:\.\d+)?)\s*\z/ ? 1 : 0 };
}

# The body assigns a state(), context(), live() or call() variable
sub _assigns_state ($self, $v, $sname, $line) {
    my $what = $v->{what};
    return $self->{assigned}{ $v->{name} } = 1 if $what eq 'state';
    $self->_err("$sname is $what(...), which only event handlers change (onClick={sub { $sname = ...; }}): the component's body runs on the "
        . 'server. Assign another variable (my $x = ...;)', $line);
}

# The same for what a piece of code assigns, but not in the subs in it, which run later
sub _assigned_in ($self, $code, $st, $line) {
    my $now = _mask($code) =~ s/\bsub\s*(?:\([^()]*\))?\s*(\{(?:[^{}]++|(?1))*\})/sub/gr;
    my $changed = _changed($code, $now);
    for my $n (sort grep { $changed->{$_} eq 'set' } keys %$changed) {
        my $v = value_of($st, $n) // next;
        next if $v->{k} ne 'state' || $now =~ /\bmy\s*(?:\([^()]*)?\Q$n\E\b/;
        $self->_assigns_state($v, $n, $line);
    }
    return;
}

# Statements that change variables in place: a value that depends on state is lost to the browser
sub _change ($self, $code, $st, $node) {
    $self->_assigned_in($code, $st, $node->{line}) unless ($node->{k} // '') eq 'loop'; # (a loop's statements are read one by one)
    my $changed = _changed($code);
    my $r;
    for my $n (sort keys %$changed) {
        my $bid = $st->{scope}{$n} // next;
        my $v = $st->{store}{$bid} // next;
        next if $v->{k} =~ /\A(?:state|runner|handler)\z/;
        $r //= $self->react($code, _ctx($st)) | $st->{in_state} | ($st->{late} ? 1 : 0);
        if ($v->{react} || $r) {
            my $my = $v->{prop} ? '' : ' after its my';
            $st->{store}{$bid} = { k => 'bad', react => 1, jsx => 0, why => "it is changed$my, on line $node->{line}, from state; the browser "
                . "can't follow a change in a loop, with .=, += or ++, or inside another statement: compute it in its my (my $n = ...; "
                . 'with sum(), map, grep or join), give it a value with = in if/elsif/else, or compute it in a sub' };
        } elsif ($changed->{$n} eq 'set' || $v->{k} ne 'plain' || $v->{trivial}) {
            $self->_set($st, $bid, $n, { k => 'plain', react => 0, kind => _kind_of($n), code => '', jsx => 0 }, $node->{snaps} //= []);
        }
    }
    return;
}

sub _kind_of ($sname) { return { '@' => 'list', '%' => 'hash' }->{ substr($sname, 0, 1) } // 'scalar' }

# Runs statements. What they return (undef: they all run through):
#   { k => 'site', site }, { k => 'cond', c, then, else }, { k => 'loop', body }, { k => 'fall' } (runs through), and
#   { k => 'seq', first, rest }: where `first` falls through, `rest`
sub _run ($self, $nodes, $st) {
    for my $i (0 .. $#$nodes) {
        my $r = $self->_run_node($nodes->[$i], $st) // next;
        my @rest = @$nodes[ $i + 1 .. $#$nodes ];
        if (!_falls($r)) {
            my $dead = _clone($st);
            $dead->{dead} = 1;
            $self->_run(\@rest, $dead);
            return $r;
        }
        $st->{late} ||= $self->{last_return_line} if _flow_dep($r);
        return { k => 'seq', first => $r, rest => $self->_run(\@rest, $st) // { k => 'fall' } };
    }
    return undef;
}

sub _falls ($r) {
    return 1 if $r->{k} eq 'fall' || $r->{k} eq 'loop';
    return 0 if $r->{k} eq 'site';
    return _falls($r->{rest}) if $r->{k} eq 'seq';
    return _falls($r->{then}) || _falls($r->{else});
}

sub _has_site ($r) {
    return 1 if $r->{k} eq 'site' || $r->{k} eq 'loop';
    return 0 if $r->{k} eq 'fall';
    return _has_site($r->{first}) || _has_site($r->{rest}) if $r->{k} eq 'seq';
    return _has_site($r->{then}) || _has_site($r->{else});
}

# Whether the server decides something about where these statements return
sub _server_decides ($r) {
    return 0 if $r->{k} =~ /\A(?:fall|site|loop)\z/;
    return _server_decides($r->{first}) || _server_decides($r->{rest}) if $r->{k} eq 'seq';
    return _asks_server($r->{c}) || _server_decides($r->{then}) || _server_decides($r->{else});
}
sub _asks_server ($c) { return $c->{t} eq 'k' || grep({ _asks_server($_) } @{ $c->{list} // [] }) ? 1 : 0 }

# Whether state decides where these statements return
sub _flow_dep ($r) {
    return 0 if $r->{k} eq 'fall' || $r->{k} eq 'site';
    return $r->{dep} || _flow_dep($r->{body}) if $r->{k} eq 'loop';
    return _flow_dep($r->{first}) || _flow_dep($r->{rest}) if $r->{k} eq 'seq';
    return 1 if $r->{c}{t} ne 'k' && _has_site($r);
    return _flow_dep($r->{then}) || _flow_dep($r->{else});
}

sub _run_node ($self, $n, $st) {
    my $k = $n->{k};
    if ($k eq 'ret') {
        my $site = { id => scalar(@{ $self->{sites} }), code => $n->{code}, line => $n->{line}, vline => $n->{vline},
            ctx => _ctx($st), path => { %{ $st->{path} } }, loop => $st->{loop}, dead => $st->{dead}, end => $n->{end} };
        push @{ $self->{sites} }, $site;
        $n->{site} = $site;
        $self->{last_return_line} = $n->{line};
        return { k => 'site', site => $site };
    }
    return $self->_run_if($n, $st)   if $k eq 'if';
    return $self->_run_loop($n, $st) if $k eq 'loop';
    if ($k eq 'block') {
        my $scope = { %{ $st->{scope} } };
        $st->{depth}++;
        my $r = $self->_run($n->{body}, $st);
        $st->{depth}--;
        $st->{scope} = $scope;
        return $r;
    }
    return $self->_run_stmt($n, $st);
}

sub _run_loop ($self, $n, $st) {
    $n->{inner} = [];
    $self->_assigned_in($n->{head}, $st, $n->{line});
    $self->_change($n->{code}, $st, { %$n, snaps => $n->{inner} });
    my $r = $self->react($n->{head}, _ctx($st));
    my $in = _clone($st);
    $in->{depth}++;
    $in->{loop} = $n->{line};
    $in->{in_state} |= $r;
    for my $name ($n->{head} =~ /([\$\@%][A-Za-z_]\w*)/g) {
        next unless $n->{head} =~ /\bmy\s*(?:\([^()]*)?\Q$name\E\b/;
        $self->_declare($in, $name, $r || $in->{in_state} || $in->{late}
            ? { k => 'bad', react => 1, why => "it belongs to the loop on line $n->{line}" }
            : { k => 'plain', react => 0, kind => _kind_of($name), code => '', jsx => 0 }, $n->{inner});
    }
    my $body = $self->_run($n->{body}, $in);
    $self->_change($n->{code}, $st, $n);
    return undef unless $body;
    return { k => 'loop', body => $body, line => $self->_first_return($body), dep => ($r & 1) || ($st->{in_state} & 1) };
}

sub _first_return ($self, $r) {
    return $r->{site}{line} if $r->{k} eq 'site';
    return $r->{line} if $r->{k} eq 'loop';
    return undef if $r->{k} eq 'fall';
    my ($x, $y) = $r->{k} eq 'seq' ? @$r{qw(first rest)} : @$r{qw(then else)};
    return $self->_first_return($x) // $self->_first_return($y);
}

sub _has_return ($nodes) {
    for my $n (@$nodes) {
        return 1 if $n->{k} eq 'ret' || ($n->{k} eq 'stmt' && _returns($n->{code}));
        return 1 if $n->{body} && _has_return($n->{body});
        for my $b (@{ $n->{branches} // [] }) { return 1 if _has_return($b->{body}); }
    }
    return 0;
}

# A condition (see the top of this file). $static: what Page->path decides stays as the server decided it.
sub cond ($self, $code, $ctx, %o) {
    my $r = $self->react($code, $ctx);
    $r |= 1 if $self->_events($code);
    $r &= 1 if $o{static};
    my $c = { code => $code, ctx => $ctx, line => $o{line}, react => $r };
    if (!$r) {
        my $k = { %$c, t => 'k', id => $self->_id, skipped => $o{skipped}, inline => $o{inline} };
        return $k unless defined $o{from} && !$o{inline};
        # (a part of a variable's value: the same answer wherever the variable is tested)
        my $known = $self->{parts}{ $o{from} }{$code};
        return $known if $known;
        @$k{qw(raw test)} = $o{test} ? ($o{raw}, $o{test}) : ($code);
        push @{ $self->{noted}{ $o{from} } }, $k;
        return $self->{parts}{ $o{from} }{$code} = $k;
    }
    return { %$c, t => 'code' } if $code =~ /__lyn_jsx__/ || $o{test};
    my $bare = _strip($code);
    if ($bare =~ /\A\$\w+\z/ && (my $held = $self->_held(value_of($ctx, $bare), %o))) {
        return { %$held, held => $bare, react => $r };    # (held: the condition as it is written)
    }
    if (my ($if, $x, $y) = _ternary($bare)) {
        return { %$c, %{ _choose(map { $self->cond($_, $ctx, %o, skipped => 1) } $if, $x, $y) }, held => $code, react => $r };
    }
    if (my ($x, $y) = _or_else($bare)) {
        my $x_is = $self->_tested({ fn => 'defined' }, $x, $ctx, %o, skipped => 1);
        return { %$c, %{ _choose($x_is, map { $self->cond($_, $ctx, %o, skipped => 1) } $x, $y) }, held => $code, react => $r } if $x_is;
    }
    if (my $t = _test_of($bare)) {
        my $is = $self->_tested($t, $t->{of}, $ctx, %o, skipped => 1);
        return { %$is, held => $bare, react => $r } if $is;
        return { %$c, t => 'code' };
    }
    my ($op, @parts) = _logic($bare);
    return { %$c, t => 'code' } unless $op;
    return { %$c, t => $op, list => [ map { $self->cond($_, $ctx, %o, skipped => 1) } @parts ] };
}

# Whether a value is true, or what a test ($o{of_value}, see _tested) says of it, as a condition. undef: the browser
# computes it from the whole value.
sub _held ($self, $v, %o) {
    my $t = delete $o{of_value};
    return undef unless $v && ($v->{kind} // '') eq 'scalar';
    $self->_err('too many branches to follow: compute this in fewer steps, or split the component', $o{line}) if ++$self->{held} > 20_000;
    if ($v->{k} eq 'tree') {
        my ($x, $y) = map { $self->_held($_, %o, of_value => $t) } $v->{then}, $v->{else};
        return _choose($v->{c}, $x, $y);
    }
    if ($v->{k} eq 'plain') {
        # (the value itself, as the server has it)
        return undef unless defined $v->{id};
        my $ctx = { scope => { $v->{sname} => 1 }, store => { 1 => $v } };
        return $self->cond($t ? _test_code($t, $v->{sname}) : $v->{sname}, $ctx, line => $o{line}, inline => $o{inline}, skipped => 1);
    }
    return undef unless $v->{k} eq 'leaf';
    my %here = (line => $v->{line} // $o{line}, inline => $o{inline}, static => $o{static}, skipped => 1, from => _uid($v));
    return $self->_tested($t, $v->{code}, $v->{ctx}, %here) if $t;
    if (my $lit = _literal($v->{code})) { return _const($lit->[0] ? 1 : 0); }
    return _const(1) if $v->{code} =~ /\A\s*__lyn_jsx__\(\d+\)\s*\z/;
    return $v->{is}{ join ',', map { $_ ? 1 : 0 } @o{qw(inline static)} } //= $self->cond($v->{code}, $v->{ctx}, %here);
}

# A value written in the code: [value], or undef
sub _literal ($code) {
    $code = _strip($code);
    return [undef] if $code =~ /\A(?:undef(?:\s*\(\s*\))?|)\z/;
    return [ $code + 0 ] if $code =~ /\A-?(?:0|[1-9]\d{0,14})(?:\.\d+)?\z/;
    return [$1] if $code =~ /\A'([^'\\]*)'\z/ || $code =~ /\A"([^"\\\$\@]*)"\z/;
    return undef;
}

sub _const ($is) { return { t => 'const', is => $is, react => 0 } }

# The tests that are followed into a value: `X == 1`, `'admin' eq X`, `defined X`, `length X`, for a variable or
# something in parentheses: { op, lit, left } or { fn }, with what is tested (of)
my %TESTS = do { no warnings; (
    '==' => sub { $_[0] == $_[1] }, '!=' => sub { $_[0] != $_[1] }, '<'  => sub { $_[0] < $_[1] },
    '>'  => sub { $_[0] > $_[1] },  '<=' => sub { $_[0] <= $_[1] }, '>=' => sub { $_[0] >= $_[1] },
    'eq' => sub { $_[0] eq $_[1] }, 'ne' => sub { $_[0] ne $_[1] }, 'lt' => sub { $_[0] lt $_[1] },
    'gt' => sub { $_[0] gt $_[1] }, 'le' => sub { $_[0] le $_[1] }, 'ge' => sub { $_[0] ge $_[1] },
) };
my $TEST_OP = qr/==|!=|<=(?!>)|>=|<|>|\b(?:eq|ne|lt|gt|le|ge)\b/;
my $LITERAL = qr/-?\d+(?:\.\d+)?|'[^'\\]*'|"[^"\\\$\@]*"/;

sub _test_of ($code) {
    $code = _strip($code);
    my $whole = sub ($x) { $x =~ /\A\$\w+\z/ || ($x =~ /\A\(/ && _match($x, 0) == length($x)) };
    if ($code =~ /\A(defined|length)\b\s*(.+)\z/s) {
        my ($fn, $of) = ($1, $2);
        return $whole->($of) ? { fn => $fn, of => $of } : undef;
    }
    if ($code =~ /\A(.+?)\s*($TEST_OP)\s*($LITERAL)\z/s) {
        my ($of, $op, $lit) = ($1, $2, _literal($3));
        return { op => $op, lit => $lit, text => $3, of => $of } if $lit && $whole->($of);
    }
    if ($code =~ /\A($LITERAL)\s*($TEST_OP)\s*(.+)\z/s) {
        my ($text, $op, $of) = ($1, $2, $3);
        my $lit = _literal($text);
        return { op => $op, lit => $lit, text => $text, left => 1, of => $of } if $lit && $whole->($of);
    }
    return undef;
}

# The test of $x, as Perl code
sub _test_code ($t, $x) {
    return "$t->{fn}($x)" if $t->{fn};
    return $t->{left} ? "$t->{text} $t->{op} $x" : "$x $t->{op} $t->{text}";
}

# What the test says of a value known now
sub _test_value ($t, $value) {
    no warnings;
    return defined($value) ? 1 : 0 if ($t->{fn} // '') eq 'defined';
    return length($value)  ? 1 : 0 if $t->{fn};
    return $TESTS{ $t->{op} }->($t->{left} ? ($t->{lit}[0], $value) : ($value, $t->{lit}[0])) ? 1 : 0;
}

# A test of what $code gives, as a condition: taken into the branches of the value, so that the server's part of it
# stays the server's. In `my $show = $n > 0; $show = 0 unless $is_admin;`, `$show == 1` is `$is_admin && $n > 0`.
sub _tested ($self, $t, $code, $ctx, %o) {
    $code = _strip($code);
    my $next = sub ($x, $in = $t) { $self->_tested($in, $x, $ctx, %o) };
    if (my $lit = _literal($code)) { return _const(_test_value($t, $lit->[0])); }
    if ($code =~ /\A\$\w+\z/ && (my $v = value_of($ctx, $code))) {
        my $is = $v->{react} ? $self->_held($v, %o, of_value => $t) : undef;
        return $is if $is;
        return undef if $v->{k} =~ /\A(?:bad|late)\z/;
    }
    if ($code =~ /__lyn_jsx__/) {
        return _const(1) if $t->{fn} && $code =~ /\A__lyn_jsx__\(\d+\)\z/;
    } elsif ($self->react($code, $ctx)) {
        if (my ($if, $x, $y) = _ternary($code)) { return _choose($self->cond($if, $ctx, %o), $next->($x), $next->($y)); }
        if (my ($x, $y) = _or_else($code)) {
            return _choose($next->($x, { fn => 'defined' }), $next->($x), $next->($y));
        }
        my ($op, @parts) = _logic($code);
        if ($op && $op ne 'not') {
            my $is = $next->(pop @parts) // return undef;
            for my $part (reverse @parts) {
                my $c = $self->cond($part, $ctx, %o);
                # (`A && B` is A when A is false, and what the test says of any false value is often the same)
                my %says = map { _test_value($t, $_) => 1 } undef, '', 0, '0';
                my $part_is = $op eq 'and' && keys(%says) == 1 ? _const((keys %says)[0]) : $next->($part) // return undef;
                $is = ($op eq 'and' ? _choose($c, $is, $part_is) : _choose($c, $part_is, $is)) // return undef;
            }
            return $is;
        }
        # (a comparison and a `!` give 1 or '')
        return _choose($self->cond($code, $ctx, %o), _const(_test_value($t, 1)), _const(_test_value($t, ''))) if $op || _compares($code);
    }
    return $self->cond(_test_code($t, "($code)"), $ctx, %o, raw => $code, test => $t);
}

# Whether code is a comparison (or `!...`, `defined ...`), which gives 1 or ''
sub _compares ($code) {
    return 1 if $code =~ /\A(?:!(?![=~])|defined\b|exists\b)/;
    return 0 if grep { $_->[2] =~ /\A(?:[?:,]|=>|assign|and|or|xor|not|\&\&|\|\||\/\/|\.\.\.?)\z/ } _tokens($code);
    my $len = length $code;
    for (my $i = 0; $i < $len;) {
        if (defined(my $e = _skip($code, $i))) { $i = $e > $i ? $e : $i + 1; next; }
        if (substr($code, $i, 1) =~ /[\(\[\{]/) {
            my $e = _match($code, $i);
            $i = $e > 0 ? $e : $len;
            next;
        }
        pos($code) = $i;
        if ($code =~ /\G(?:[\$\@%]+\w+|->\s*\w*|<=>|<<|>>|cmp\b|=~|!~)/gc) { $i = pos($code); next; }
        return 1 if $code =~ /\G(?:==|!=|<=|>=|<|>)/gc;
        if ($code =~ /\G(\w+)/gc) {
            return 1 if $1 =~ /\A(?:eq|ne|lt|gt|le|ge)\z/;
            $i = pos($code);
            next;
        }
        $i++;
    }
    return 0;
}

# `A // B`: the two, or an empty list
sub _or_else ($code) {
    return () if index($code, '//') < 0;
    my @t = grep { $_->[2] =~ /\A(?:[?:,]|=>|assign|and|or|xor|not|\&\&|\|\||\/\/|\.\.\.?)\z/ } _tokens($code);
    return () if !@t || grep { $_->[2] ne '//' } @t;
    return (substr($code, 0, $t[0][0]), substr($code, $t[0][0] + 2));
}

# `c ? x : y` of conditions (undef when one of them is)
sub _choose ($c, $x, $y) {
    return undef unless $c && $x && $y;
    my $not = { t => 'not', list => [$c], react => $c->{react}, code => "!($c->{code})", ctx => $c->{ctx}, line => $c->{line} };
    return _both('or', _both('and', $c, $x), _both('and', $not, $y));
}

sub _both ($op, $x, $y) {
    my $wins = $op eq 'or' ? 1 : 0;
    for ([ $x, $y ], [ $y, $x ]) {
        my ($one, $other) = @$_;
        next unless $one->{t} eq 'const';
        return $one->{is} == $wins ? $one : $other;
    }
    return { t => $op, list => [ $x, $y ], react => ($x->{react} // 0) | ($y->{react} // 0), line => $x->{line}, code => "($x->{code}) $op ($y->{code})", ctx => $x->{ctx} };
}

# The parts of a variable's value the server decides by calling something: it notes their answers where it computes the
# variable, so that it doesn't call anything twice. [code, conditions...] each.
sub noted ($self, $v) {
    return () unless $v && $v->{k} eq 'leaf' && defined $v->{uid};
    my (@out, %at);
    for my $c (grep { $_->{raw} =~ /\w\s*\(|->|::/ } @{ $self->{noted}{ $v->{uid} } // [] }) {
        my $raw = _trim($c->{raw});
        push @out, $at{$raw} = [$raw] unless $at{$raw};
        push @{ $at{$raw} }, $c;
    }
    return @out;
}

sub _run_if ($self, $n, $st) {
    my $static = _has_return([$n]);
    my $cur = _clone($st);
    $cur->{depth}++;
    my (@arms, $else);
    $n->{inner} = [];
    for my $b (@{ $n->{branches} }) {
        my $in;
        if (defined $b->{cond}) {
            my $code = $b->{cond};
            # `if (my $user = find()) { ... }`
            if ($code =~ /\A\s*(?:\(\s*)?my\s+(\$[A-Za-z_]\w*)\s*=(?![=~])/ && !grep({ $_->[2] =~ /\A(?:and|or|not)\z/ } _tokens(_strip($code)))) {
                my $name = $1;
                (my $rhs = _strip($code)) =~ s/\Amy\s+\$\w+\s*=\s*//;
                $self->_declare($cur, $name, $self->_value($rhs, $cur, $b->{line}), $n->{inner});
                $b->{c} = $self->cond($name, _ctx($cur), line => $b->{line}, static => $static, skipped => $cur->{in_state} || $cur->{late});
                $b->{raw} = 1;
            } else {
                $self->_change($code, $cur, { line => $b->{line}, snaps => $n->{inner} });
                for my $name (_mask($code) =~ /\bmy\s+([\$\@%]\w+)/g) {
                    my $r = $self->react($code, _ctx($cur)) || $cur->{in_state} || $cur->{late};
                    $self->_declare($cur, $name, $r
                        ? { k => 'bad', react => 1, why => "it is declared inside the condition on line $b->{line}: declare it in a statement of its own" }
                        : { k => 'plain', react => 0, kind => _kind_of($name), code => '', jsx => 0 }, $n->{inner});
                    $b->{raw} = 1;
                }
                $b->{c} = $self->cond($code, _ctx($cur), line => $b->{line}, static => $static, skipped => $cur->{in_state} || $cur->{late});
                $b->{raw} = 0 if $b->{c}{t} eq 'k';
            }
            $b->{inner} = [ @{ $n->{inner} } ];
            my $c = $b->{c};
            my $fixed = $c->{t} eq 'k' && !$st->{loop};
            $in = _clone($cur);
            for ([ $in, $b->{neg} ? 0 : 1 ], [ $cur, $b->{neg} ? 1 : 0 ]) {
                $_->[0]{path}{ $c->{id} } = $_->[1] if $fixed;
                $_->[0]{in_state} |= $c->{react} if $c->{t} ne 'k';
            }
        } else {
            $in = $cur;
            $else = $b;
            $b->{inner} = [ @{ $n->{inner} } ];
        }
        my $scope = { %{ $in->{scope} } };
        $b->{r} = $self->_run($b->{body}, $in);
        $in->{scope} = $scope;
        push @arms, [ $b->{c}, $b->{neg}, $b->{r}, $in ];
    }

    # Where the branches meet: each variable's value, and what was returned
    my $last = $else ? pop @arms : [ undef, 0, undef, $cur ];
    my %keys = map { $_ => 1 } keys %{ $st->{store} };
    $keys{$_} = 1 for grep { /\A#/ } map { keys %{ $_->[3]{store} } } @arms, $last;
    # (a value that went past `return X unless $is_admin;` is for those who went past it only: see value_pairs)
    my $at = sub ($arm, $key) {
        return undef if $arm->[2] && !_falls($arm->[2]);
        my $v = $arm->[3]{store}{$key} // _none($key);
        return $v unless $arm->[2] && _server_decides($arm->[2]);
        _uid($v);
        return { %$v, via => [ $arm->[2], @{ $v->{via} // [] } ] };
    };
    my @alive = grep { !$_->[2] || _falls($_->[2]) } @arms, $last;
    # (where state may have returned before this point, the server may never get here: no value of its own to send)
    local $self->{unsure} = $st->{late} || $cur->{in_state} || grep({ $_->[2] && _flow_dep($_->[2]) } @arms, $last) ? 1 : 0;
    if (@alive) {
        for my $key (sort keys %keys) {
            my ($one, @more) = map { $_->[3]{store}{$key} // _none($key) } @alive;
            next if !(grep { $_ != $one } @more) && $one == ($st->{store}{$key} // _none($key));
            my ($sname) = grep { $st->{scope}{$_} eq $key } keys %{ $st->{scope} };
            local $self->{merge} = defined $sname ? [ $key, $sname, $n->{snaps} //= [] ] : undef;
            my $v = $at->($last, $key);
            for my $arm (reverse @arms) {
                my ($c, $neg) = @$arm;
                my $x = $at->($arm, $key);
                $v = $neg ? $self->_join($c, $v, $x, $key) : $self->_join($c, $x, $v, $key);
            }
            my $old = $st->{store}{$key};
            next if defined $old && $old == $v;
            if ($key =~ /\A#/) { $st->{store}{$key} = $v; next; }
            if ($v->{k} =~ /\A(?:plain|tree)\z/ && !$v->{react} && defined $sname) {
                $self->_set($st, $key, $sname, $v, $n->{snaps} //= []);
            } else {
                $st->{store}{$key} = $v;
            }
        }
    }
    my $r = $last->[2] // { k => 'fall' };
    my $any = $last->[2] ? 1 : 0;
    for my $arm (reverse @arms) {
        my ($c, $neg, $x) = @$arm;
        $any = 1 if $x;
        $x //= { k => 'fall' };
        $r = { k => 'cond', c => $c, then => $neg ? $r : $x, else => $neg ? $x : $r };
    }
    # After `return X unless $is_admin;` the condition is known (not after a branch before it that runs through)
    for my $arm (@arms) {
        my ($c, $neg, $x) = @$arm;
        last if !$x || _falls($x);
        $st->{path}{ $c->{id} } = $neg ? 1 : 0 if $c->{t} eq 'k' && !$st->{loop};
    }
    return $any ? $r : undef;
}

# The value of a variable after `c ? a : b` (undef: that branch returned)
sub _join ($self, $c, $x, $y, $key) {
    return $y unless defined $x;
    return $x unless defined $y;
    return $x if $x == $y;
    if ($c->{t} eq 'k' && $key !~ /\A#/) {
        # The server decided: the variable has its value, after the if
        return $self->_set({ store => {} }, @{ $self->{merge} }[ 0, 1 ], { k => 'plain', react => 0, kind => $x->{kind}, code => '', jsx => 0 }, $self->{merge}[2])
            if $self->{merge} && !$self->{unsure} && $x->{k} eq 'plain' && $y->{k} eq 'plain' && !$x->{jsx} && !$y->{jsx};
        return $x if $x->{k} eq 'late' && $y->{k} eq 'late';
    }
    return $self->_tree($c, $x, $y);
}

sub _tree ($self, $c, $x, $y) {
    for ($x, $y) { $_ = { %$_, k => 'leaf', uid => undef } if $_->{k} eq 'plain' && $_->{trivial}; }
    return { k => 'tree', c => $c, then => $x, else => $y, kind => $x->{kind}, jsx => $x->{jsx} || $y->{jsx} ? 1 : 0,
        react => ($c->{t} eq 'k' ? 0 : $c->{react}) | ($x->{react} // 0) | ($y->{react} // 0) };
}

my %DECLARED = (state => 'state(...)', context => 'context(...)', live => 'live(...)', call => 'call(...)');

sub _run_stmt ($self, $n, $st) {
    my $c = $n->{code};
    my $line = $n->{line};
    my $snaps = $n->{snaps} //= [];

    # A state() variable that the body assigns: `my $x = VALUE;`
    my $computed;
    if (!$st->{depth} && $c =~ /\A(my\s+\$([A-Za-z_]\w*)\s*=\s*)state\s*\((.*)\)\z/s && $self->{computed}{$2}) {
        my ($my, $value) = ($1, $3);
        $computed = "\$$2";
        $value =~ s/\s+\z//;
        $c = $n->{code} = $my . (length $value ? $value : 'undef');
    }

    # state(), context(), live(), call()
    if ($c =~ /(?|\Amy\s+\$([A-Za-z_]\w*)\s*=\s*(state|context|live)\s*\((.*)\)\z|\A(my)\s*\([^)]+\)\s*=\s*(call)\s*\((.*)\)\z)/s) {
        my ($name, $what, $args) = ($1, $2, _trim($3));
        $self->_err("$DECLARED{$what} must be a statement of the component itself, not inside an if, a loop or a block: declare it at the top, "
            . 'and use it where you need it', $line) if $st->{depth};
        $self->_err("$DECLARED{$what} is after the return on line $st->{late}, which depends on state, so the browser may have no value for it: "
            . 'declare it before that return', $line) if $st->{late};
        no strict 'refs';
        if ($what eq 'call') {
            my ($lhs) = $c =~ /\Amy\s*\(([^)]+)\)/;
            my $spec = &{"${A}::_parse_call_spec"}($lhs, $args, $self->{file}, $line);
            my $idx = @{ $self->{call_specs} };
            @$spec{qw(ctx line idx)} = (_ctx($st), $line, $idx);
            $spec->{target_line} = $line + _lines(substr($c, 0, index($c, $spec->{target})));
            push @{ $self->{call_specs} }, $spec;
            for my $slot (sort keys %{ $spec->{vars} }) {
                my $vn = $spec->{vars}{$slot} // next;
                $self->_declare($st, "\$$vn", $slot eq 'run' ? { k => 'runner', idx => $idx, react => 0 } : { k => 'state', what => 'call', name => $vn, react => 1, call => $idx });
            }
            $n->{spec} = $spec;
        } elsif ($what eq 'state') {
            $args = 'undef' unless length $args;
            push @{ $self->{state_vars} }, { name => $name, init_code => $args };
            $n->{init} = $args;
        } else {
            my @parts = &{"${A}::_split_args"}($args);
            $self->_err($what eq 'live' ? 'live() requires at least 1 argument' : 'context() requires a key', $line) unless @parts;
            if ($what eq 'context') {
                push @{ $self->{context_vars} }, { name => $name, key_code => $parts[0], default_code => $parts[1] // 'undef' };
            } else {
                push @{ $self->{live_vars} }, { name => $name, channel_code => @parts >= 2 ? $parts[0] : undef, init_code => $parts[ @parts >= 2 ? 1 : 0 ] };
            }
            $n->{parts} = \@parts;
        }
        $self->_declare($st, "\$$name", { k => 'state', what => $what, name => $name, react => 1, context => $what eq 'context' ? 1 : 0 }) unless $what eq 'call';
        @$n{qw(t name)} = ($what, $name);
        return undef;
    }

    # A handler: `my $inc = sub { ... };`
    if ($c =~ /\A(my\s+)?(\$[A-Za-z_]\w*)\s*=\s*(sub\s*(?:\([^)]*\))?\s*\{.*\})\z/s) {
        my ($my, $name, $code) = ($1, $2, $3);
        if ($my || defined $st->{scope}{$name}) {
            push @{ $self->{handlers} }, { name => substr($name, 1), code => $code };
            my $v = { k => 'handler', code => $code, scope => { %{ $st->{scope} } }, react => 0, line => $line };
            if ($my) { $self->_declare($st, $name, $v); } else { $st->{store}{ $st->{scope}{$name} } = $v; }
            @$n{qw(t name)} = ('handler', ($my // '') . $name);
            return undef;
        }
    }

    # Page->title(...), Page->head(...), Page->redirect(...)
    if ($c =~ /\APage->(title|head|redirect)\s*(?=\()/ && _match($c, $+[0]) == length($c)) {
        my ($kind, $at) = ($1, $+[0]);
        my $expr = substr($c, $at + 1, length($c) - $at - 2);
        my $external;
        no strict 'refs';
        ($expr, $external) = &{"${A}::_redirect_args"}($expr) if $kind eq 'redirect';
        return undef unless $expr =~ /\S/;
        my $v = $self->_value($expr, $st, $line);
        $self->_err("Page->$kind(...) depends on state here, inside a loop, which the browser can't follow: compute what it needs in a my, and call "
            . "Page->$kind(...) after the loop", $line) if $st->{loop} && $v->{react};
        $v->{id} = $self->_id;
        @$v{qw(ext extctx)} = ($external, $v->{ctx}) if defined $external;
        my $key = $kind eq 'title' ? '#title' : "#$kind$v->{id}";
        push @{ $self->{effects} }, { kind => $kind, key => $key, line => $line, ext => $external, ctx => $v->{ctx} }
            unless grep { $_->{key} eq $key } @{ $self->{effects} };
        @$n{qw(t expr value at)} = ('page', $expr, $v, $at);
        # (Page->title(undef) changes nothing)
        if ($kind eq 'title' && $expr =~ /\bundef\b|\A\s*\$[^\s"'.(]*(?:\{[^{}]*\}[^\s"'.(]*)*\z/) {
            my $prev = $st->{store}{$key} // $BEFORE;
            $v = { k => 'over', v => $v, prev => $prev, kind => 'scalar', jsx => 0, react => $v->{react} | $prev->{react} };
        }
        $st->{store}{$key} = $v;
        return undef;
    }

    # `my $x = ...;`, `$x = ...;`, the same with @x, %x and ($a, $b)
    if ($c =~ /\A(my\s*)?(?:([\$\@%][A-Za-z_]\w*)|\(([^()]*)\))\s*(?:=(?![=~])\s*(.*))?\z/s && ($1 || defined $4)) {
        my ($my, $one, $list, $rhs) = ($1, $2, $3, $4);
        my $vline = $line + (defined $rhs ? _lines(substr($c, 0, length($c) - length($rhs))) : 0);
        $self->_change($rhs, $st, $n) if defined $rhs;
        # (`my $x = A or B;` gives $x only A)
        if (defined $rhs && (my ($low) = grep { $_->[2] =~ /\A(?:and|or|xor)\z/ } _tokens($rhs))) { $rhs = substr($rhs, 0, $low->[0]); }
        my @targets = defined $one ? ([ $one, _kind_of($one) ]) : do {
            my ($i, @t) = (0);
            for my $name (map { _trim($_) } split /,/, $list) {
                push @t, [ $name, $name =~ /\A[\@%]/ ? (_kind_of($name) eq 'list' ? 'slice' : 'slice_hash') : 'pick', $i ] if $name =~ /\A[\$\@%]\w+\z/;
                $i++;
            }
            @t;
        };
        my @new;
        for my $t (@targets) {
            my ($name, $kind, $i) = @$t;
            my $v = $self->_value($rhs // ($kind eq 'scalar' ? 'undef' : '()'), $st, $vline, $kind);
            $v->{index} = $i if defined $i;
            push @new, [ $name, $v ];
            $n->{gives} = $v if $kind eq 'scalar';
        }
        for (@new) {
            my ($name, $v) = @$_;
            if ($my) {
                my $bid = $self->_declare($st, $name, $v, $snaps);
                $self->{computed_id}{$bid} = 1 if ($computed // '') eq $name;
                next;
            }
            my $bid = $st->{scope}{$name} // next;
            my $old = $st->{store}{$bid};
            $self->_assigns_state($old, $name, $line) if $old && $old->{k} eq 'state';
            next if $old && $old->{k} =~ /\A(?:state|runner)\z/;
            $self->_set($st, $bid, $name, $v, $snaps);
        }
        return undef;
    }

    # Anything else: what it changes, and what it must not do with state
    $self->_change($c, $st, $n);
    my $masked = _mask($c);
    if ($self->{interactive} && $masked =~ /\bPage->(title|head|redirect)\s*\(/) {
        my $kind = $1;
        $self->_err("Page->$kind(...) depends on state here, inside another statement, which the browser can't follow: write it as a statement "
            . "of its own, in if/elsif/else where it depends on something", $line) if $st->{in_state} || $self->react($c, _ctx($st));
    }
    if (my $at = _returns($c)) {
        my $rline = $line + _lines(substr($c, 0, $at));
        my $dep = $self->react($c, _ctx($st)) | $st->{in_state};
        $self->_err(_unfollowed(), $rline) if $self->{interactive} && (($dep & 1) || $self->_events($c));
        $self->{last_return_line} = $rline;
        return { k => 'loop', body => { k => 'fall' }, line => $rline, dep => 0 };
    }
    return undef;
}

sub _unfollowed () {
    return 'The markup this component returns depends on state, so the browser renders it again, but this return is inside a loop, a given/when, '
        . "a do block or another statement, which the browser can't follow: choose what to return with if/elsif/else or ?:";
}

# ---------------------------------------------------------------------------------------------------------------
# What the component returns: a group is one return, or the returns state chooses between (the browser renders those,
# as one block). The server chooses between groups.
# ---------------------------------------------------------------------------------------------------------------

sub _group ($self, $r) {
    return if $r->{k} eq 'fall';
    if ($r->{k} eq 'site') {
        my $s = $r->{site};
        my $g = $self->_new_group($r, [$s]);
        $g->{block} = 1 if $self->{interactive} && (($self->react($s->{code}, $s->{ctx}, 1) & 1)
            || (!$self->root_shape($s->{code}) && $s->{code} =~ /__lyn_jsx__/
                && ($self->_events($s->{code}) || $self->react($s->{code}, $s->{ctx}))));
        return;
    }
    if (_flow_dep($r)) {
        my @sites;
        $self->_sites($r, \@sites);
        $self->_new_group($r, \@sites)->{block} = 1;
        return;
    }
    $self->_group($_) for $r->{k} eq 'seq' ? @$r{qw(first rest)} : $r->{k} eq 'loop' ? ($r->{body}) : @$r{qw(then else)};
    return;
}

sub _new_group ($self, $r, $sites) {
    my $g = { id => scalar(@{ $self->{groups} }), flow => $r, sites => $sites, mention => {} };
    $_->{group} = $g for @$sites;
    push @{ $self->{groups} }, $g;
    return $g;
}

sub _sites ($self, $r, $out) {
    return if $r->{k} eq 'fall';
    if ($r->{k} eq 'site') { push @$out, $r->{site}; return; }
    $self->_err(_unfollowed(), $r->{line}) if $r->{k} eq 'loop';
    $self->_sites($_, $out) for $r->{k} eq 'seq' ? @$r{qw(first rest)} : @$r{qw(then else)};
    return;
}

# The elements a return gives (undef: nothing), when it gives one element or nothing whatever is chosen: `<p/>`, `$x ? <p/> : <b/>`.
# undef for anything else (text, a fragment, a component, a list).
sub root_shape ($self, $code) {
    $code = _strip($code);
    if ($code =~ /\A__lyn_jsx__\((\d+)\)\z/) {
        my $node = $self->{jsx}[$1];
        return $node->{type} eq 'element' ? [$node] : undef;
    }
    return [undef] if $code =~ /\A(?:''|""|undef|)\z/;
    my (undef, $x, $y) = _ternary($code) or return undef;
    my ($l, $r) = map { scalar $self->root_shape($_) } $x, $y;
    return undef unless $l && $r;
    return [ @$l, @$r ];
}

# Page->title and the others as one tree over all returns, where they depend on state
sub _effects ($self) {
    my @out;
    for my $e (@{ $self->{effects} }) {
        my $v = $self->_effect_value($self->{flow}, $e, undef) // next;
        next unless $v->{react};
        push @out, { %$e, value => $v };
    }
    $self->{effects} = \@out;
    return;
}

sub _effect_value ($self, $r, $e, $rest) {
    my $k = $r->{k};
    return $r->{site}{ctx}{store}{ $e->{key} } // _none($e->{key}) if $k eq 'site';
    return $rest if $k eq 'fall';
    return $self->_effect_value($r->{first}, $e, $self->_effect_value($r->{rest}, $e, $rest)) if $k eq 'seq';
    if ($k eq 'loop') {
        my $in = $self->_effect_value($r->{body}, $e, $rest);
        $self->_err("Page->$e->{kind}(...) depends on state, but it runs or not by the return on line $r->{line}, inside a loop, which the browser "
            . "can't follow: call it before the loop", $e->{line}) if defined $in && defined $rest && $in != $rest && ($rest->{react} || $in->{react});
        return $rest;
    }
    return $self->_join($r->{c}, $self->_effect_value($r->{then}, $e, $rest), $self->_effect_value($r->{else}, $e, $rest), '#');
}

# ---------------------------------------------------------------------------------------------------------------
# What the browser gets. Perl code, run where the server returns, that gives 'p.name' => value pairs for what browser
# code reads there (and 's.name' => 1 for state). A condition that reads no state is decided there and then: what
# only the branches it rules out need is not in the pairs, so it is not in the page.
#
# $here: the return being rendered ({ ctx, path, group }), and what is taken to be so where the pairs are for ($here->{so}:
# in what `if ($open)` shows, another `if ($open)` is true and `if ($open eq '')` is not: see _known). $seen: what is already
# in the pairs at this level.
# ---------------------------------------------------------------------------------------------------------------

# Where a handler runs: its names as where it was written (and what was declared after it), their values as they are now
sub handler_ctx ($v, $ctx) { return { scope => { %{ $ctx->{scope} }, %{ $v->{scope} } }, store => $ctx->{store} } }

# The browser's name for a value the server sends
sub key ($self, $v) {
    return $self->{key_of}{ $v->{id} } if defined $self->{key_of}{ $v->{id} };
    my $base = substr($v->{sname} // '$page', 1);
    $base .= { list => '__list', hash => '__hash' }->{ $v->{kind} // '' } // '' unless ($v->{sname} // '$') =~ /\A\$/;
    my ($key, $n) = ($base, 1);
    $key = $base . '__' . ++$n while defined $self->{keys}{$key} && $self->{keys}{$key} != $v->{id};
    $self->{keys}{$key} = $v->{id};
    return $self->{key_of}{ $v->{id} } = $key;
}

# Perl code for a value the server computed: its variable, or what was kept of it when the variable has another value
# (or is out of sight) by now
sub perl_value ($self, $v, $here) {
    my $sname = $v->{sname};
    return $v->{code} if $v->{k} eq 'leaf';
    if (defined $sname) {
        my $bid = $here->{ctx}{scope}{$sname};
        if (defined $bid && $bid eq $v->{bid} && ($here->{ctx}{store}{$bid}{id} // 0) == $v->{id}) {
            return $sname =~ /\A\$/ ? $sname : $sname =~ /\A\@/ ? "[ $sname ]" : "{ $sname }";
        }
    }
    if ($v->{k} eq 'tree' && $v->{c}{t} eq 'k') {
        my $known = $here->{path}{ $v->{c}{id} };
        return $self->perl_value($known ? $v->{then} : $v->{else}, $here) if defined $known;
        return '(' . $self->_answer($v->{c}, $here) . ' ? ' . $self->perl_value($v->{then}, $here) . ' : ' . $self->perl_value($v->{else}, $here) . ')';
    }
    $self->{kept}{ $v->{id} } = 1;
    return "\$__lyn_v{$v->{id}}";
}

# Perl code for a condition the server decides, where $here is
sub _perl_test ($self, $c, $here) {
    my $pre = '';
    for my $n (_names($c->{code})) {
        my $v = value_of($c->{ctx}, $n) // next;
        next if $v->{k} eq 'children';
        return undef unless $v->{k} =~ /\A(?:plain|tree)\z/ && defined $v->{id};
        my $p = $self->perl_value($v, $here);
        if ($n =~ /\A\$/) {
            # (a copy: looking into an undef makes it a hash)
            $pre .= "my $n = $p; " if $p ne $n || $c->{code} =~ /\Q$n\E\s*(?:->|[\[\{])/;
        } elsif ($p =~ /\A\$/) {
            $pre .= "my $n = " . substr($n, 0, 1) . "{$p}; ";
        }
    }
    my $code = _trim($c->{code}) =~ s/\s*\n\s*/ /gr;
    return length($pre) ? "do { $pre($code) ? 1 : 0 }" : "(($code) ? 1 : 0)";
}

sub _answer ($self, $c, $here) {
    return $self->_perl_test($c, $here) if $c->{inline};
    $c->{used} = 1;
    return "\$__lyn_c[$c->{id}]" unless $c->{skipped};
    my $test = $self->_perl_test($c, $here) // '0';
    return "(\$__lyn_c[$c->{id}] //= $test)";
}

sub _pairs (@list) {
    my %seen;
    return join(', ', grep { !$seen{$_}++ } @list);
}

# What a condition asks, so that two that ask the same are known to agree: { key, flip, x, t }. x: the value it is about,
# the code with the variables it reads; t: the test of it (none: whether it is true). `1 != $n` is `$n == 1`, flipped.
sub _fact ($self, $c) {
    return $c->{fact} if $c->{fact};
    my $code = _strip($c->{code});
    my ($t, $flip) = (_test_of($code), 0);
    if ($t) {
        $code = _strip($t->{of});
        if (my $op = $t->{op}) {
            $op = { '<' => '>', '>' => '<', '<=' => '>=', '>=' => '<=', lt => 'gt', gt => 'lt', le => 'ge', ge => 'le' }->{$op} // $op if $t->{left};
            ($op, $flip) = ($op eq '!=' ? '==' : 'eq', 1) if $op eq '!=' || $op eq 'ne';
            no warnings 'numeric';
            $t = { op => $op, lit => [ $op =~ /\w/ ? "$t->{lit}[0]" : $t->{lit}[0] + 0 ] };
        }
    }
    my $x = join("\0", $code, map { my $v = value_of($c->{ctx}, $_); $v ? _uid($v) : $_ } _names($code));
    my $key = join("\0", $x, $t ? ($t->{fn} // ($t->{op}, $t->{lit}[0])) : ());
    return $c->{fact} = $self->{facts}{$key} = { key => $key, x => $x, t => $t, flip => $flip } unless $self->{facts}{$key};
    return $c->{fact} = { %{ $self->{facts}{$key} }, flip => $flip };
}

# The answer to a condition where others are taken to be so, if they tell: 1, 0 or undef
sub _known ($self, $c, $here) {
    my $so = $here->{so} // return undef;
    my $fact = $self->_fact($c);
    my $is = $so->{ $fact->{key} } // $self->_implied($fact, $so) // return undef;
    return $is ^ $fact->{flip};
}

# ... and those with this one
sub _assume ($self, $c, $here, $is) {
    my $fact = $self->_fact($c);
    return { %{ $here->{so} // {} }, $fact->{key} => $is ^ $fact->{flip} };
}

# What is known of a value (it is false, or equal to a literal) can answer another question about it
sub _implied ($self, $fact, $so) {
    my ($t, $none, $string, $number, $true) = $fact->{t};
    my $false_says = sub ($test) { my %says = map { _test_value($test, $_) => 1 } undef, '', 0, '0'; keys(%says) == 1 ? (keys %says)[0] : undef };
    for my $key (keys %$so) {
        my $of = $self->{facts}{$key};
        next unless $of && $of->{x} eq $fact->{x};
        my $is = $so->{$key};
        if (!$of->{t}) { $true = $is; next; }
        my $op = $of->{t}{op} // '';
        $none = 1 if !$is && ($of->{t}{fn} // '') eq 'defined';
        $string = $of->{t}{lit}[0] if $is && $op eq 'eq';
        $number = $of->{t}{lit}[0] if $is && $op eq '==';
        my $says = $false_says->($of->{t});
        $true //= 1 if defined $says && $says != $is;
    }
    my $fn = $t ? $t->{fn} // '' : '';
    return $t ? _test_value($t, undef) : 0 if $none;
    if (defined $string && $string !~ /\A\s*[-+]?(?:nan|inf)/i) {
        return $string ? 1 : 0 if !$t;
        return _test_value($t, $string) if length $string || $fn ne 'defined';
    }
    if (defined $number) {
        return _test_value($t, $number) if $t && !$fn && $t->{op} !~ /\w/;
        return 1 if $number != 0 && (!$t || $fn);
    }
    return undef unless defined $true;
    return $true unless $t;
    return $false_says->($t) unless $true;
    return 1 if $fn;
    return $t->{op} eq 'eq' && $t->{lit}[0] =~ /\A0?\z/ ? 0 : undef;
}

sub _uid ($v) { state $last = 0; return $v->{uid} //= ++$last }

# The pairs for a condition and what depends on it. $then, $else: subs that give theirs, ($seen, $here) => pairs.
sub _cond_pairs ($self, $c, $then, $else, $here, $seen) {
    $self->_err('too many branches to follow: compute this in fewer steps, or split the component', $c->{line}) if ++$self->{steps} > 200_000;
    return ($c->{is} ? $then : $else)->($seen, $here) if $c->{t} eq 'const';
    if ($self->{all}) {
        my $walk;
        $walk = sub ($x) { $x->{list} ? map({ $walk->($_) } @{ $x->{list} }) : $x->{t} eq 'code' || $x->{inline} ? $self->code_pairs($x->{code}, $x->{ctx}, $here, $seen) : () };
        $walk->($c);
        undef $walk;
        $_->($seen, $here) for $then, $else;
        return ();
    }
    if ($c->{t} eq 'k') {
        if (!$c->{inline} && defined(my $known = $here->{path}{ $c->{id} })) {
            return ("'p.__if$c->{id}' => $known", ($known ? $then : $else)->($seen, $here));
        }
        # (the same condition inside what it decides has the same answer; one that calls something may not)
        my $same = $c->{code} !~ /\w\s*\(|->|::/;
        if ($same && defined(my $known = $self->_known($c, $here))) {
            return ($c->{inline} ? $self->code_pairs($c->{code}, $c->{ctx}, $here, $seen) : "'p.__if$c->{id}' => $known", ($known ? $then : $else)->($seen, $here));
        }
        my ($x, $y) = map {
            _pairs(($_ ? $then : $else)->({ %$seen }, { %$here, path => { %{ $here->{path} }, $c->{id} => $_ },
                so => $same ? $self->_assume($c, $here, $_) : $here->{so} }))
        } 1, 0;
        my @read = $c->{inline} ? $self->code_pairs($c->{code}, $c->{ctx}, $here, $seen) : ();
        my $ask = !$c->{inline} || length($x) || length($y) ? $self->_answer($c, $here) : '';
        push @read, "'p.__if$c->{id}' => $ask" unless $c->{inline};
        return @read unless length($x) || length($y);
        return (@read, $x, $y) unless defined $ask;
        return (@read, "($ask ? ($x) : ($y))");
    }
    if ($c->{t} eq 'code') {
        my $known = $self->_known($c, $here);
        return ($known ? $then : $else)->($seen, $here) if defined $known;
        return ($self->code_pairs($c->{code}, $c->{ctx}, $here, $seen),
            map { ($_ ? $then : $else)->($seen, { %$here, so => $self->_assume($c, $here, $_) }) } 1, 0);
    }
    return $self->_cond_pairs($c->{list}[0], $else, $then, $here, $seen) if $c->{t} eq 'not';
    # and, or: the server's own decisions first, whatever the order they are written in
    my @list = ((grep { $_->{t} eq 'k' } @{ $c->{list} }), (grep { $_->{t} ne 'k' } @{ $c->{list} }));
    my $first = shift @list;
    return $self->_cond_pairs($first, $then, $else, $here, $seen) unless @list;
    my $rest = { %$c, list => \@list };
    my $next = sub ($s, $h) { $self->_cond_pairs($rest, $then, $else, $h, $s) };
    return $c->{t} eq 'and' ? $self->_cond_pairs($first, $next, $else, $here, $seen) : $self->_cond_pairs($first, $then, $next, $here, $seen);
}

# $closed: inside a block (map, a handler) whose own variables the server's return can't see
sub code_pairs ($self, $code, $ctx, $here, $seen, $closed = 0) {
    $code = _strip($code // '');
    return () unless length $code;
    if (!$closed) {
        return $self->jsx_pairs($self->{jsx}[$1], $ctx, $here, $seen) if $code =~ /\A__lyn_jsx__\((\d+)\)\z/;
        my $sub = sub ($x) { sub ($s, $h) { $self->code_pairs($x, $ctx, $h, $s) } };
        my $none = sub ($s, $h) { () };
        if (my ($c, $x, $y) = _ternary($code)) {
            $self->code_pairs($c, $ctx, $here, $seen, 1) if $self->{all};    # (also what doesn't matter in it)
            return $self->_cond_pairs($self->cond($c, $ctx, inline => 1), $sub->($x), $sub->($y), $here, $seen);
        }
        # (the first that decides is the value, so those before it are read too)
        my ($op, @parts) = _logic($code);
        if ($op && $op ne 'not') {
            my $walk;
            $walk = sub ($i) {
                return $sub->($parts[$i]) if $i == $#parts;
                my ($c, $next) = ($self->cond($parts[$i], $ctx, inline => 1), $walk->($i + 1));
                return sub ($s, $h) { ($self->code_pairs($parts[$i], $ctx, $h, $s), $self->_cond_pairs($c, $op eq 'and' ? ($next, $none) : ($none, $next), $h, $s)) };
            };
            my $all = $walk->(0);
            undef $walk;
            return $all->($seen, $here);
        }
    }
    my @out;
    for my $n (_names($code)) {
        my $v = value_of($ctx, $n) // next;
        push @out, $self->value_pairs($v, $ctx, $here, $seen);
    }
    while ($code =~ /__lyn_jsx__\((\d+)\)/g) {
        push @out, $self->jsx_pairs($self->{jsx}[$1], $ctx, $here, $seen, 1);
    }
    return @out;
}

sub jsx_pairs ($self, $node, $ctx, $here, $seen, $closed = 0) {
    return () unless ref($node) eq 'HASH';
    return $self->code_pairs($node->{code}, $ctx, $here, $seen, $closed) if $node->{type} eq 'expr';
    my @out;
    for my $a (@{ $node->{attrs} // [] }) {
        next unless $a->{kind} eq 'expr';
        push @out, $self->code_pairs($a->{value}, $ctx, $here, $seen, $closed || $a->{name} =~ /\Aon[A-Z]/);
    }
    push @out, $self->jsx_pairs($_, $ctx, $here, $seen, $closed) for @{ $node->{children} // [] };
    return @out;
}

sub value_pairs ($self, $v, $ctx, $here, $seen) {
    my $k = $v->{k};
    if ($k eq 'state') {
        $here->{group}{mention}{"s.$v->{name}"} = 1;
        $here->{group}{mention}{"c.$v->{call}"} = 1 if defined $v->{call};
        return $seen->{"s.$v->{name}"}++ ? () : "'s.$v->{name}' => 1";
    }
    if ($k eq 'runner') {
        $here->{group}{mention}{"c.$v->{idx}"} = 1;
        return ();
    }
    return () if $k eq 'bad' || $k eq 'late' || $k eq 'children';
    return "'p.__title' => undef" if $k eq 'before';    # (see $__lyn_finish)
    if ($k eq 'over') {
        my @v = $self->value_pairs($v->{v}, $ctx, $here, $seen);
        return (@v, $self->value_pairs($v->{prev}, $ctx, $here, $seen)) if $v->{v}{k} ne 'plain' || $self->{all};
        my $prev = _pairs($self->value_pairs($v->{prev}, $ctx, $here, { %$seen }));
        return (@v, '(defined(' . $self->perl_value($v->{v}, $here) . ") ? () : ($prev))");
    }
    if (my ($flow, @more) = @{ $v->{via} // [] }) {
        my $then = sub ($s, $h) { $self->value_pairs({ %$v, via => \@more }, $ctx, $h, $s) };
        return $self->flow_pairs($flow, $here, $seen, $then, 1);
    }
    return () if $seen->{ join("\0", 'v.' . _uid($v), map { "$_=$here->{so}{$_}" } sort keys %{ $here->{so} // {} }) }++;
    if ($k eq 'handler') {
        return $self->code_pairs($v->{code}, handler_ctx($v, $ctx), $here, $seen, 1);
    }
    if ($k eq 'tree') {
        my $sub = sub ($x) { sub ($s, $h) { $self->value_pairs($x, $ctx, $h, $s) } };
        return $self->_cond_pairs($v->{c}, $sub->($v->{then}), $sub->($v->{else}), $here, $seen);
    }
    my @ext = defined $v->{ext} ? $self->code_pairs($v->{ext}, $v->{extctx}, $here, $seen) : ();
    return (@ext, $self->code_pairs($v->{code}, $v->{ctx}, $here, $seen)) if $k eq 'leaf' || $v->{jsx};
    if ($self->{all}) { $self->{sent}{ $v->{id} } = 1; return (); }
    return (@ext, "'p." . $self->key($v) . "' => " . $self->perl_value($v, $here));
}

# Notes every value $pairs->($here) could ask for whatever is true, so that PerlToJs can check it reads no others
sub note_all ($self, $site, $pairs) {
    local $self->{all} = 1;
    $pairs->({ ctx => $site->{ctx}, path => {}, group => { mention => {} } });
    return;
}

# The pairs for a block: the returns state chooses between, from this one. $rest: what is needed where these statements
# run through. $only: only that, not what they return.
sub flow_pairs ($self, $r, $here, $seen, $rest = undef, $only = 0) {
    my $k = $r->{k};
    return $only ? () : $self->code_pairs($r->{site}{code}, $r->{site}{ctx}, $here, $seen) if $k eq 'site';
    return $rest ? $rest->($seen, $here) : () if $k eq 'fall' || $k eq 'loop';
    if ($k eq 'seq') {
        return $self->flow_pairs($r->{first}, $here, $seen, sub ($s, $h) { $self->flow_pairs($r->{rest}, $h, $s, $rest, $only) }, $only);
    }
    my $sub = sub ($x) { sub ($s, $h) { $self->flow_pairs($x, $h, $s, $rest, $only) } };
    return $self->_cond_pairs($r->{c}, $sub->($r->{then}), $sub->($r->{else}), $here, $seen);
}

# A value as it is for the return that is being rendered: the branches the server has ruled out left out
sub prune ($v, $here) {
    while ($v->{k} eq 'tree' && $v->{c}{t} eq 'k' && defined(my $known = $here->{path}{ $v->{c}{id} })) {
        $v = $known ? $v->{then} : $v->{else};
    }
    return $v;
}

1;
