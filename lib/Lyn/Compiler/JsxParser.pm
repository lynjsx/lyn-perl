package Lyn::Compiler::JsxParser;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Errors;

my %VOID_TAGS = map { $_ => 1 } qw(
    area base br col embed hr img input link meta param source track wbr
);

my %EXPR_KEYWORDS = map { $_ => 1 } qw(
    return if elsif unless else while until for foreach given when default
    and or not eq ne lt gt le ge cmp map grep sort do eval sub
);

sub new ($class, $source, %opts) {
    $source //= '';
    return bless {
        src   => $source,
        len   => length($source),
        file  => $opts{file} // '<eval>',
        pos   => 0,
        line  => 1,
        col   => 1,
        nodes => [],
    }, $class;
}

sub parse ($self) {
    my $perl = $self->_scan_perl(0);
    return {
        perl_source => $perl,
        nodes       => $self->{nodes},
    };
}

sub _eof ($self) { $self->{pos} >= $self->{len} }

sub _peek ($self, $off = 0) {
    my $idx = $self->{pos} + $off;
    return $idx < $self->{len} ? substr($self->{src}, $idx, 1) : '';
}

sub _slice ($self, $n) {
    return substr($self->{src}, $self->{pos}, $n);
}

sub _rest ($self) {
    return substr($self->{src}, $self->{pos});
}

sub _advance ($self, $n = 1) {
    my $s = substr($self->{src}, $self->{pos}, $n);
    for (my $i = 0; $i < length($s); $i++) {
        my $c = substr($s, $i, 1);
        $self->{pos}++;
        if ($c eq "\n") {
            $self->{line}++;
            $self->{col} = 1;
        } else {
            $self->{col}++;
        }
    }
    return $s;
}

sub _error ($self, $msg, $line = undef, $col = undef) {
    die Lyn::CompileError->new(
        $msg,
        file => $self->{file},
        line => $line // $self->{line},
        col  => $col  // $self->{col},
    );
}

sub _scan_perl ($self, $stop_on_rbrace) {
    my $out = '';
    my $expect_expr = 1;
    my $brace_depth = 0;

    while (!$self->_eof) {
        my $ch = $self->_peek;

        if ($stop_on_rbrace && $ch eq '}' && $brace_depth == 0) {
            last;
        }

        # Whitespace
        if ($ch eq ' ' || $ch eq "\t" || $ch eq "\r") {
            $out .= $self->_advance;
            next;
        }
        if ($ch eq "\n") {
            $out .= $self->_advance;
            next;
        }

        # Line comment (`$#array` and `$#{$list}` are the last index, no comment)
        if ($ch eq '#' && $out !~ /\$\z/) {
            while (!$self->_eof && $self->_peek ne "\n") {
                $out .= $self->_advance;
            }
            next;
        }

        # Single-quoted string
        if ($ch eq "'") {
            $out .= $self->_scan_quoted("'", "'", 0);
            $expect_expr = 0;
            next;
        }

        # Double-quoted string
        if ($ch eq '"') {
            $out .= $self->_scan_quoted('"', '"', 0);
            $expect_expr = 0;
            next;
        }

        # Heredocs <<'EOF', <<"EOF", <<~'EOF', <<EOF
        if ($ch eq '<' && $self->_peek(1) eq '<' && $expect_expr
            && $self->_rest =~ /\A<<(~?)(['"]?)([A-Za-z_][A-Za-z0-9_]*)\2/) {
            my ($tilde, $term) = ($1, $3);
            $out .= $self->_scan_heredoc($tilde, $term);
            $expect_expr = 0;
            next;
        }

        # JSX start `<Tag` or `<>` in expression position
        if ($ch eq '<' && $expect_expr && $self->_is_jsx_start) {
            my $start_line = $self->{line};
            my $node = $self->_parse_jsx_node;
            my $end_line = $self->{line};
            # Source line where the JSX ends: the emitter resyncs `#line` here after expanding the placeholder
            $node->{end_line} = $end_line if ref($node) eq 'HASH';
            my $id = scalar(@{ $self->{nodes} });
            push @{ $self->{nodes} }, $node;
            my $nls = "\n" x ($end_line > $start_line ? $end_line - $start_line : 0);
            $out .= "(__lyn_jsx__($id)$nls)";
            $expect_expr = 0;
            next;
        }

        # Variables ($x, @arr, %hash)
        if (($ch eq '$' || $ch eq '@' || $ch eq '%') && $self->_rest =~ /\A[\$\@%](?:[A-Za-z_][A-Za-z0-9_:]*|\^[A-Z]|[\@_\$\!\/])/) {
            my $tok = $&;
            $out .= $self->_advance(length($tok));
            $expect_expr = 0;
            next;
        }

        # Numbers
        if ($ch =~ /[0-9]/ && $self->_rest =~ /\A(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|\d[\d_]*(?:\.\d[\d_]*)?)/) {
            my $tok = $&;
            $out .= $self->_advance(length($tok));
            $expect_expr = 0;
            next;
        }

        # q{}, qq{}, qw{} quote operators
        if ($expect_expr && $self->_rest =~ /\A(qq|qw|qr|q)([^\sA-Za-z0-9_])/) {
            my ($op, $delim) = ($1, $2);
            my %pairs = ('(' => ')', '[' => ']', '{' => '}', '<' => '>');
            my $close = $pairs{$delim} // $delim;
            $out .= $self->_advance(length($op));
            $out .= $self->_scan_quoted($delim, $close, exists $pairs{$delim});
            $expect_expr = 0;
            next;
        }

        # Identifiers & keywords
        if ($ch =~ /[A-Za-z_]/ && $self->_rest =~ /\A[A-Za-z_][A-Za-z0-9_]*/) {
            my $ident = $&;
            $out .= $self->_advance(length($ident));
            $expect_expr = $EXPR_KEYWORDS{$ident} ? 1 : 0;
            next;
        }

        # Braces / parens / brackets
        if ($ch eq '{') {
            $brace_depth++;
            $out .= $self->_advance;
            $expect_expr = 1;
            next;
        }
        if ($ch eq '}') {
            $brace_depth-- if $brace_depth > 0;
            $out .= $self->_advance;
            $expect_expr = 0;
            next;
        }
        if ($ch eq '(' || $ch eq '[') {
            $out .= $self->_advance;
            $expect_expr = 1;
            next;
        }
        if ($ch eq ')' || $ch eq ']') {
            $out .= $self->_advance;
            $expect_expr = 0;
            next;
        }

        # Multi-char operators
        if ($self->_rest =~ /\A(?:<=>|===|!==|=>|->|\/\/=|\|\|=|&&=|\.\.\.|\.\.|\/\/|\|\||&&|==|!=|<=|>=|=~|!~|\+\+|--|\+=|-=|\*=|\/=|\.=|::)/) {
            my $op = $&;
            $out .= $self->_advance(length($op));
            $expect_expr = ($op eq '->' || $op eq '::' || $op eq '++' || $op eq '--') ? 0 : 1;
            next;
        }

        # Single-char punctuation/operators
        my $tok = $self->_advance;
        $out .= $tok;
        $expect_expr = ($tok =~ m{^[=,?:;+\-*/%!~<>&|.]$}) ? 1 : 0;
    }

    return $out;
}

sub _scan_quoted ($self, $open, $close, $nested) {
    my $buf = $self->_advance; # open
    my $depth = 0;
    while (!$self->_eof) {
        my $c = $self->_peek;
        if ($c eq '\\') {
            my $n = ($self->{pos} + 1 < $self->{len}) ? 2 : 1;
            $buf .= $self->_advance($n);
            next;
        }
        if ($nested && $c eq $open) {
            $depth++;
            $buf .= $self->_advance;
            next;
        }
        if ($c eq $close) {
            if ($nested && $depth > 0) {
                $depth--;
                $buf .= $self->_advance;
                next;
            }
            $buf .= $self->_advance;
            last;
        }
        $buf .= $self->_advance;
    }
    return $buf;
}

sub _scan_heredoc ($self, $tilde, $term) {
    my $buf = '';
    while (!$self->_eof && $self->_peek ne "\n") {
        $buf .= $self->_advance;
    }
    $buf .= $self->_advance if !$self->_eof && $self->_peek eq "\n";
    while (!$self->_eof) {
        my $line = '';
        while (!$self->_eof && $self->_peek ne "\n") {
            $line .= $self->_advance;
        }
        $line .= $self->_advance if !$self->_eof && $self->_peek eq "\n";
        $buf .= $line;
        my $check = $line;
        $check =~ s/\r?\n\z//;
        $check =~ s/^\s+// if $tilde;
        last if $check eq $term;
    }
    return $buf;
}

sub _is_jsx_start ($self) {
    return 0 unless $self->_peek eq '<';
    return 1 if $self->_peek(1) eq '>'; # Fragment <>
    return $self->_rest =~ /\A<[A-Za-z][A-Za-z0-9_:-]*(?:::[A-Z][A-Za-z0-9_]*)*(?=[\s\/>])/ ? 1 : 0;
}

sub _parse_jsx_node ($self) {
    my ($start_line, $start_col) = ($self->{line}, $self->{col});
    $self->_advance; # '<'

    if ($self->_peek eq '>') {
        $self->_advance;
        my $children = $self->_parse_jsx_children(undef, $start_line, $start_col);
        return { type => 'fragment', children => $children, line => $start_line, col => $start_col };
    }

    my $tag = $self->_parse_jsx_tag_name;
    my $attrs = $self->_parse_jsx_attrs;
    $self->_skip_ws;

    my $self_closing = 0;
    if ($self->_peek eq '/' && $self->_peek(1) eq '>') {
        $self->_advance(2);
        $self_closing = 1;
    } elsif ($self->_peek eq '>') {
        $self->_advance;
    } else {
        $self->_error("Expected '>' or '/>' to close <$tag>");
    }

    my $is_component = ($tag =~ /\A[A-Z]/) ? 1 : 0;
    my $is_void = !$is_component && $VOID_TAGS{ lc($tag) };

    my $children = ($self_closing || $is_void)
        ? []
        : $self->_parse_jsx_children($tag, $start_line, $start_col);

    if ((grep { $_->{name} eq 'html' } @$attrs) && @$children) {
        $self->_error("<$tag html={...}> cannot have children", $start_line, $start_col);
    }

    return {
        type     => $is_component ? 'component' : 'element',
        tag      => $tag,
        name     => $tag,
        attrs    => $attrs,
        children => $children,
        line     => $start_line,
        col      => $start_col,
    };
}

sub _parse_jsx_tag_name ($self) {
    if ($self->_rest =~ /\A([A-Za-z][A-Za-z0-9_:-]*(?:::[A-Z][A-Za-z0-9_]*)*)/) {
        return $self->_advance(length($1));
    }
    $self->_error('Invalid JSX tag name');
}

sub _parse_jsx_attrs ($self) {
    my @attrs;
    while (1) {
        $self->_skip_ws;
        last if $self->_eof || $self->_peek eq '>' || ($self->_peek eq '/' && $self->_peek(1) eq '>');

        my ($aline, $acol) = ($self->{line}, $self->{col});
        $self->_rest =~ /\A([A-Za-z_:][A-Za-z0-9_.:-]*)/
            or $self->_error("Unexpected token '" . $self->_peek . "' in JSX attributes", $aline, $acol);
        my $name = $self->_advance(length($1));
        $self->_skip_ws;

        if ($self->_peek eq '=') {
            $self->_advance;
            $self->_skip_ws;
            my $q = $self->_peek;
            if ($q eq '"' || $q eq "'") {
                $self->_advance;
                my $val = '';
                while (!$self->_eof && $self->_peek ne $q) {
                    if ($self->_peek eq '\\' && $self->_peek(1) eq $q) {
                        $self->_advance;
                        $val .= $self->_advance;
                    } else {
                        $val .= $self->_advance;
                    }
                }
                $self->_error("Unterminated attribute string for $name", $aline, $acol) if $self->_eof;
                $self->_advance;
                push @attrs, { name => $name, kind => 'string', value => $val, line => $aline, col => $acol };
            } elsif ($q eq '{') {
                my $vline = $self->{line};
                $self->_advance;
                my $code = $self->_scan_perl(1);
                $self->_error("Unterminated '{' in attribute $name", $aline, $acol) unless $self->_peek eq '}';
                $self->_advance;
                $vline += _leading_newlines($code);
                $code =~ s/^\s+|\s+$//g;
                push @attrs, { name => $name, kind => 'expr', value => $code, line => $aline, col => $acol, code_line => $vline };
            } else {
                $self->_error("Attribute $name= expects a string or {expression}");
            }
        } else {
            push @attrs, { name => $name, kind => 'bool', value => 1, line => $aline, col => $acol };
        }
    }
    return \@attrs;
}

sub _parse_jsx_children ($self, $open_tag, $open_line, $open_col) {
    my @children;
    while (!$self->_eof) {
        if ($self->_peek eq '<' && $self->_peek(1) eq '/') {
            my ($cline, $ccol) = ($self->{line}, $self->{col});
            $self->_advance(2);
            if (!defined $open_tag) {
                $self->_skip_ws;
                $self->_error("Expected '</>' to close fragment opened at line $open_line", $cline, $ccol)
                    unless $self->_peek eq '>';
                $self->_advance;
                return $self->_normalize_text(\@children);
            } else {
                my $close_name = $self->_parse_jsx_tag_name;
                $self->_skip_ws;
                $self->_error("Expected '>' in closing tag </$close_name>") unless $self->_peek eq '>';
                $self->_advance;
                if ($close_name ne $open_tag) {
                    $self->_error("Mismatched closing tag </$close_name>; expected </$open_tag> (opened at line $open_line)", $cline, $ccol);
                }
                return $self->_normalize_text(\@children);
            }
        }

        if ($self->_slice(4) eq '<!--') {
            $self->_advance(4);
            while (!$self->_eof && $self->_slice(3) ne '-->') {
                $self->_advance;
            }
            $self->_error('Unterminated HTML comment', $open_line, $open_col) if $self->_eof;
            $self->_advance(3);
            next;
        }

        if ($self->_peek eq '<') {
            push @children, $self->_parse_jsx_node;
            next;
        }

        # {/* a comment, whatever is in it */}, or braces with Perl comments only
        if ($self->_peek eq '{' && $self->_rest =~ m{\A\{\s*(?:/\*.*?\*/\s*|(?:\#[^\n]*\n\s*)+)\}}s) {
            $self->_advance(length $&);
            next;
        }

        if ($self->_peek eq '{') {
            my ($eline, $ecol) = ($self->{line}, $self->{col});
            $self->_advance;
            my $code = $self->_scan_perl(1);
            $self->_error("Unterminated '{' in JSX expression", $eline, $ecol) unless $self->_peek eq '}';
            $self->_advance;
            my $code_line = $eline + _leading_newlines($code);
            $code =~ s/^\s+|\s+$//g;
            push @children, { type => 'expr', code => $code, line => $eline, col => $ecol, code_line => $code_line } if length($code);
            next;
        }

        my ($tline, $tcol) = ($self->{line}, $self->{col});
        my $buf = '';
        while (!$self->_eof && $self->_peek ne '<' && $self->_peek ne '{') {
            $buf .= $self->_advance;
        }
        push @children, { type => 'text', text => $buf, line => $tline, col => $tcol } if length($buf);
    }

    my $label = defined($open_tag) ? "<$open_tag>" : '<>';
    $self->_error("Unclosed JSX tag $label opened at line $open_line", $open_line, $open_col);
}

sub _normalize_text ($self, $children) {
    my @out;
    my $n = scalar(@$children);
    for (my $i = 0; $i < $n; $i++) {
        my $c = $children->[$i];
        if ($c->{type} ne 'text') {
            push @out, $c;
            next;
        }
        my $text = $c->{text};
        if ($text =~ /\n/) {
            my @lines = split /\n/, $text, -1;
            my @clean;
            for (my $j = 0; $j < @lines; $j++) {
                my $ln = $lines[$j];
                if ($j == 0)         { $ln =~ s/\s+\z//; }
                elsif ($j == $#lines){ $ln =~ s/\A\s+//; }
                else                 { $ln =~ s/\A\s+|\s+\z//g; }
                push @clean, $ln if length($ln);
            }
            my $joined = join(' ', @clean);
            if (length($joined)) {
                $joined = ' ' . $joined if $text =~ /\A[ \t]/ && $i > 0;
                $joined = $joined . ' ' if $text =~ /[ \t]\z/ && $i < $n - 1;
                push @out, { type => 'text', text => $joined, line => $c->{line}, col => $c->{col} };
            }
        } elsif (length($text)) {
            push @out, $c;
        }
    }
    return \@out;
}

sub _skip_ws ($self) {
    while (!$self->_eof && $self->_peek =~ /[ \t\r\n]/) {
        $self->_advance;
    }
}


# Newlines before the first non-blank character, so trimmed code keeps its real starting line
sub _leading_newlines ($code) {
    my ($lead) = ($code // '') =~ /\A(\s*)/;
    return scalar(() = $lead =~ /\n/g);
}

1;
