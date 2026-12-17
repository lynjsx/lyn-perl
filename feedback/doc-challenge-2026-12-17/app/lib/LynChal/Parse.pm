package LynChal::Parse;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Exporter 'import';
our @EXPORT_OK = qw(csv_parse expr_eval md_ast json_stats qs_parse);

# RFC 4180-ish CSV: quoted fields, "" escapes, embedded newlines, CRLF.
sub csv_parse($text) {
    die "csv: undefined input\n" unless defined $text;
    my (@rows, @row, $field);
    my $i = 0; my $n = length $text; my $inq = 0; $field = '';
    my $started = 0;
    while ($i < $n) {
        my $c = substr($text, $i, 1);
        if ($inq) {
            if ($c eq '"') {
                if ($i + 1 < $n && substr($text, $i + 1, 1) eq '"') { $field .= '"'; $i += 2; next; }
                $inq = 0; $i++; next;
            }
            $field .= $c; $i++; next;
        }
        if ($c eq '"' && $field eq '') { $inq = 1; $started = 1; $i++; next; }
        if ($c eq ',') { push @row, $field; $field = ''; $started = 1; $i++; next; }
        if ($c eq "\r" && $i + 1 < $n && substr($text, $i + 1, 1) eq "\n") { $i++; next; }
        if ($c eq "\n") { push @row, $field; push @rows, [@row]; @row = (); $field = ''; $started = 0; $i++; next; }
        $field .= $c; $started = 1; $i++;
    }
    die "csv: unterminated quoted field\n" if $inq;
    if ($started || length $field || @row) { push @row, $field; push @rows, [@row]; }
    return \@rows;
}

# Recursive-descent arithmetic: + - * / % ^ (right assoc), unary -, parens.
sub expr_eval($src) {
    die "expr: empty\n" unless defined $src && length $src;
    die "expr: too long\n" if length($src) > 10_000;
    my @t = $src =~ /\G\s*(\d+(?:\.\d+)?|[-+*\/%^()]|\S)/gc;
    my $p = 0; my $depth = 0;
    my ($expr, $term, $unary, $power, $atom);
    my $peek = sub { $t[$p] // '' };
    $expr = sub {
        my $v = $term->();
        while ($peek->() eq '+' || $peek->() eq '-') { my $op = $t[$p++]; my $r = $term->(); $v = $op eq '+' ? $v + $r : $v - $r; }
        return $v;
    };
    $term = sub {
        my $v = $unary->();
        while ($peek->() =~ m{\A[*/%]\z}) {
            my $op = $t[$p++]; my $r = $unary->();
            if ($op eq '*') { $v *= $r }
            elsif ($r == 0) { die "expr: division by zero\n" }
            elsif ($op eq '/') { $v /= $r }
            else { $v = $v % $r }
        }
        return $v;
    };
    $unary = sub {
        if ($peek->() eq '-') { $p++; die "expr: nesting too deep\n" if ++$depth > 500; my $v = -$unary->(); $depth--; return $v }
        if ($peek->() eq '+') { $p++; return $unary->() }
        return $power->();
    };
    $power = sub {
        my $b = $atom->();
        if ($peek->() eq '^') { $p++; my $e = $unary->(); return $b ** $e; }
        return $b;
    };
    $atom = sub {
        my $tok = $t[$p++] // die "expr: unexpected end\n";
        if ($tok eq '(') {
            die "expr: nesting too deep\n" if ++$depth > 500;
            my $v = $expr->();
            ($t[$p++] // '') eq ')' or die "expr: expected )\n";
            $depth--;
            return $v;
        }
        return 0 + $tok if $tok =~ /\A\d/;
        die "expr: unexpected '$tok'\n";
    };
    my $v = $expr->();
    die "expr: trailing '$t[$p]'\n" if $p < @t;
    return $v;
}

# Markdown-ish: headings, nested "- " lists by 2-space indent, paragraphs with **b**, *i*, `code`, [t](u).
sub _inline($s) {
    my @out;
    while (length $s) {
        if ($s =~ s/\A\*\*(.+?)\*\*//s) { push @out, { t => 'b', c => _inline($1) } }
        elsif ($s =~ s/\A\*(.+?)\*//s)  { push @out, { t => 'i', c => _inline($1) } }
        elsif ($s =~ s/\A`([^`]*)`//)   { push @out, { t => 'code', v => $1 } }
        elsif ($s =~ s/\A\[([^\]]*)\]\(([^)\s]*)\)//) { push @out, { t => 'a', href => $2, c => _inline($1) } }
        elsif ($s =~ s/\A([^*`\[]+|.)//s) { if (@out && $out[-1]{t} eq 'text') { $out[-1]{v} .= $1 } else { push @out, { t => 'text', v => $1 } } }
    }
    return \@out;
}
sub md_ast($text) {
    my @lines = split /\r?\n/, $text // '';
    my @blocks; my @stack;
    for my $line (@lines) {
        if ($line =~ /\A(#{1,6})\s+(.*)\z/) { @stack = (); push @blocks, { t => 'h', level => length($1), c => _inline($2) }; next }
        if ($line =~ /\A( *)[-*]\s+(.*)\z/) {
            my $lvl = int(length($1) / 2);
            my $item = { t => 'li', c => _inline($2), kids => [] };
            if (!@stack) { my $ul = { t => 'ul', items => [] }; push @blocks, $ul; @stack = ($ul); }
            $lvl = $#stack if $lvl > $#stack;
            $#stack = $lvl;
            my $parent = $stack[$lvl];
            push @{ $parent->{items} }, $item;
            my $sub = { t => 'ul', items => [] };
            $item->{kids} = [$sub];
            push @stack, $sub;
            next;
        }
        @stack = ();
        next unless length $line;
        push @blocks, { t => 'p', c => _inline($line) };
    }
    return \@blocks;
}

sub json_stats($data) {
    my %s = (depth => 0, nodes => 0, strings => 0, chars => 0, numbers => [], keys => 0);
    my @work = ([$data, 1]);
    while (my $w = pop @work) {
        my ($d, $lvl) = @$w;
        $s{nodes}++;
        $s{depth} = $lvl if $lvl > $s{depth};
        if (ref $d eq 'HASH') { $s{keys} += keys %$d; push @work, map { [$d->{$_}, $lvl + 1] } sort keys %$d }
        elsif (ref $d eq 'ARRAY') { push @work, map { [$_, $lvl + 1] } @$d }
        elsif (defined $d && !ref $d) {
            if (B::svref_2object(\$d)->FLAGS & (B::SVp_IOK() | B::SVp_NOK()) && !(B::svref_2object(\$d)->FLAGS & B::SVp_POK())) { push @{$s{numbers}}, "$d" if @{$s{numbers}} < 20 }
            else { $s{strings}++; $s{chars} += length $d }
        }
    }
    return \%s;
}
use B ();

sub qs_parse($qs) {
    my %h;
    for my $pair (split /[&;]/, $qs // '') {
        next unless length $pair;
        my ($k, $v) = split /=/, $pair, 2;
        for ($k, $v) { next unless defined; tr/+/ /; s/%([0-9A-Fa-f]{2})/chr hex $1/ge; }
        utf8::decode($k); utf8::decode($v) if defined $v;
        push @{ $h{$k} }, $v // '';
    }
    return \%h;
}
1;
