package Lyn::Dev::SqlPlaceholders;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Tells which values bound to a statement could be secrets, by the columns they are stored in or compared with. The
# profiler masks those.
#
# It reads the statement's words, not its grammar. A value belongs to every column of its expression, on both sides of
# the `=` (`COALESCE(token, '') = ?`), and to all those of a comparison of several (`(token, id) = (?, ?)`). Where the
# columns can't be told, as in `INSERT INTO users VALUES (?, ?)`, it says so.
use constant {
    LONGEST => 200_000,    # characters; what comes later isn't read: a request must not wait for its profile
    DEEPEST => 500,        # brackets in one another
    ROUNDS  => 6,
};

# Words that begin another expression. In brackets that hold no query only AND and OR do: EXTRACT(YEAR FROM token)
my %STARTS = map { $_ => 1 } qw(AND OR WHERE ON HAVING SELECT LIMIT OFFSET FETCH ORDER GROUP PARTITION RETURNING UNION INTERSECT EXCEPT
    MINUS UPDATE DELETE VALUES WHEN THEN ELSE SET WINDOW FROM JOIN USING WITH INSERT REPLACE);
my %TABLES = map { $_ => 1 } qw(FROM JOIN USING WITH);    # what follows are tables
my %QUERY  = map { $_ => 1 } qw(SELECT WITH VALUES INSERT UPDATE DELETE);
my %BEFORE_TABLE = map { $_ => 1 } qw(OR REPLACE IGNORE ROLLBACK ABORT FAIL LOW_PRIORITY HIGH_PRIORITY DELAYED INTO);

# For each of the $count values: 'secret', 'unknown' (its column can't be told) or undef. `$is_secret` is asked about the
# names of columns.
sub of ($class, $sql, $count, $is_secret) {
    return [] if $count < 1;
    my %asked;
    my $cut = length($sql) > LONGEST;
    for my $backslash (0, 1) {    # (MySQL reads 'it\'s' as one text, the others don't)
        my $tokens = _tokens($cut ? substr($sql, 0, LONGEST) : $sql, $backslash);
        # (token AS k: k = ? is a comparison with token. The name may be used before it is given, so it is read again
        # with the names found; after some rounds nothing is sure)
        my (%renamed, $found, $all);
        my $secret = sub ($name) { return $renamed{ uc $name } || ($asked{$name} //= $is_secret->($name) ? 1 : 0) };
        for my $round (1 .. ROUNDS) {
            my $names = keys %renamed;
            ($found, $all) = _read([ map { [@$_] } @$tokens ], $secret, \%renamed);
            last if keys %renamed == $names;
            $found = [ ('unknown') x @$found ] if $round == ROUNDS;
        }
        next if !$cut && $all && @$found != $count;
        return [ map { $_ < @$found ? $found->[$_] : 'unknown' } 0 .. $count - 1 ];
    }
    return [ ('unknown') x $count ];
}

# The statement's words and signs, each with its kind: w(ord), q(uoted name), t(ext), p(laceholder), s(ign)
sub _tokens ($sql, $backslash) {
    my @tokens;
    for ($sql) {
        while (/\G(?:\s++|--[^\n]*+)*+/gc && pos() < length) {
            if (m{\G/\*}gc) {
                my $end = index $_, '*/', pos;
                last if $end < 0;
                pos = $end + 2;
            } elsif (/\G['"`]/gc) {
                my $quote = $&;
                my $start = pos;
                my $end   = _end_of_quoted($sql, $quote, $start, $backslash && $quote ne '`');
                # (a text that doesn't end: nothing is known about what follows)
                push @tokens, [ $quote eq "'" ? 't' : 'q', substr($sql, $start, $end - $start > 200 ? 200 : $end - $start) ];
                pos = $end + 1 > length ? length : $end + 1;
            } elsif (/\G\$((?:[A-Za-z_]\w*+)?)\$/gc) {    # $tag$ a text of PostgreSQL $tag$
                my $tag = $&;
                my $end = index $_, $tag, pos;
                last if $end < 0;
                pos = $end + length $tag;
                push @tokens, [ t => '' ];
            } elsif (/\G[A-Za-z_\x{80}-\x{10ffff}][\w\$#\x{80}-\x{10ffff}]*+/gc) {
                push @tokens, [ w => $& ];
            } elsif (/\G(?:[?\$]([0-9]{1,6})(?!\w)|\?|(?<!:):([A-Za-z_]\w*+))/gc) {
                push @tokens, [ p => $1 // $2 // '' ];
            } elsif (/\G(?:\\\?|::|[0-9][\w.]*+)/gc) {
                push @tokens, [ s => $& ];
            } else {
                /\G./gcs;
                push @tokens, [ s => $& ];
            }
        }
    }
    return \@tokens;
}

# Where a text in quotes ends. (No regular expression: one gives up after 32,766 quotes in the text.)
sub _end_of_quoted ($sql, $quote, $at, $backslash) {
    while (1) {
        my $end = index $sql, $quote, $at;
        return length $sql if $end < 0;
        if ($backslash) {
            my $slash = index $sql, '\\', $at;
            if ($slash >= 0 && $slash < $end) { $at = $slash + 2; next }
        }
        return $end if substr($sql, $end + 1, 1) ne $quote;
        $at = $end + 2;
    }
}

# Walks through the tokens. Returns what is known about each placeholder, and whether everything was read.
#
# An expression is { secret, unknown, star, places, parts }: whether a column of it is secret, whether its columns can't
# all be told, whether that is for a `SELECT *`, the placeholders in it, and the expressions in brackets that are a part
# of it. The hash of a bracket holds the expression that is read (`now`), the bracket around it (`outer`), and
#   query    whether it holds a query, whose commas end an expression; `row` when it is a row of VALUES
#   case     it is no bracket but CASE ... END, which is all one expression
#   logic    it has an AND or OR, so what is in it is no part of the expression around it
#   list     a SELECT's list is read now; `rows`: the rows of VALUES; `tables`: what comes after FROM and the like
#   into     the columns an INSERT names for its rows, or 'unknown'; `item`: which of them comes now
#   with     what comes after WITH is read: names of queries, not of functions
#   fresh    whether brackets here hold the query an INSERT takes its rows from
#
# The names that a SELECT's list gives to secret columns are added to %$renamed.
sub _read ($tokens, $secret, $renamed) {
    my (@known, @roots, %number);
    my $end = sub ($bracket) {
        my $now   = $bracket->{now};
        my $outer = $bracket->{outer};
        # What a query in brackets gives is a part of the expression around it: token = (SELECT ?), WITH x (token) AS (SELECT ?)
        if ($outer && !$bracket->{into} && ($bracket->{query} ? $bracket->{list} || $bracket->{row} || $bracket->{rows} : !$bracket->{logic})) {
            push @{ $outer->{now}{parts} }, $now;
            $outer->{now}{secret} ||= $now->{secret};
            $outer->{now}{star} = $outer->{now}{unknown} = 1 if $now->{star};
            $now->{unknown} = 1 if $bracket->{query} && $outer->{tables};
        } else {
            push @roots, $now;
        }
    };
    my $begin = sub ($bracket) {
        my $now = $bracket->{now} = { secret => 0, unknown => 0, places => [], parts => [] };
        if (my $into = $bracket->{list} || $bracket->{row} ? $bracket->{into} : undef) {
            my $column = ref $into ? $into->[ $bracket->{item} ] : undef;
            @$now{qw(secret unknown)} = defined $column ? ($secret->($column), 0) : (0, 1);
        }
    };
    my $top = { query => 1 };
    $begin->($top);
    my $depth = 0;
    my $all   = 1;
    my $of_function = 0;
    my $open  = sub (%bracket) {
        $top = { %bracket, outer => $top, item => 0 };
        $begin->($top);
        $all = 0 if ++$depth > DEEPEST;
    };
    my $close = sub () {
        $end->($top);
        $top = $top->{outer};
        $depth--;
    };
    for (my $i = 0; $i < @$tokens && $all; $i++) {
        my ($kind, $text) = @{ $tokens->[$i] };
        my ($next_kind, $next) = @{ $tokens->[ $i + 1 ] // [ '', '' ] };
        my $calls = $next_kind eq 's' && $next eq '(';
        if ($kind eq 'p') {
            my $n = $text eq '' ? @known : $text =~ /\A[0-9]/ ? $text - 1 : ($number{$text} //= @known);
            if ($n < 0 || $n > 99_999) { $all = 0; last }
            $#known = $n if $n > $#known;
            push @{ $top->{now}{places} }, $n;
        } elsif ($kind eq 't') {    # data->>'token', json_extract(data, '$.token')
            $top->{now}{secret} = 1 if $text =~ /\A[\$\w.]{1,100}\z/ && $secret->($text);
        } elsif ($kind eq 'q' || $kind eq 'w') {
            my $word = $kind eq 'w' ? uc $text : '';
            my $before = $i ? uc $tokens->[ $i - 1 ][1] : '';
            if ($word eq 'CASE') {
                $open->(case => 1);
            } elsif ($word eq 'END' && $top->{case}) {
                $close->();
            } elsif ($word eq 'BETWEEN') {
                $top->{between} = 1;
            } elsif ($word eq 'AND' && delete $top->{between}) {
                # (its second value)
            } elsif ($STARTS{$word} && _starts($word, $top, $before, $calls, $tokens, $i)) {
                delete $top->{between};
                if ($word eq 'AND' || $word eq 'OR') {
                    $top->{logic} = 1;
                    $end->($top);
                } else {
                    $end->($top);
                    @$top{qw(list rows tables with item fresh)}
                        = ($word eq 'SELECT', $word eq 'VALUES', $TABLES{$word}, $word eq 'WITH', 0, $word =~ /\A(?:UNION|INTERSECT|EXCEPT|MINUS|INSERT|REPLACE)\z/);
                    if ($word eq 'INSERT' || $word eq 'REPLACE') {
                        ($i, $top->{into}) = _insert($tokens, $i);
                        $tokens->[ $i + 1 ][1] = 'VALUES' if ($tokens->[ $i + 1 ] // [ '', '' ])->[0] eq 'w' && uc $tokens->[ $i + 1 ][1] eq 'VALUE';    # (MySQL's)
                    }
                }
                $begin->($top);
            } elsif (!($next_kind eq 's' && $next eq '.') && !$calls) {    # (not the table of table.column)
                # token AS k, and token k
                my $renames = $top->{list} && $i && ($before eq 'AS' || $tokens->[ $i - 1 ][0] =~ /[wqt]/ && $before !~ /\A(?:SELECT|DISTINCT|ALL)\z/ || $before eq ')')
                    && ($next_kind eq '' || $next eq ',' || $next eq ')' || uc $next eq 'FROM');
                $renamed->{ uc $text } = 1 if $renames && $top->{now}{secret};
                $top->{now}{secret} = 1 if $secret->($text);
            } elsif ($calls && !$top->{with} && $secret->($text)) {
                $of_function = 1;    # set_password(?)
            }
        } elsif ($text eq '*' && $top->{list} && !$top->{into} && ($next_kind eq '' || $next eq ',' || $next eq ')' || uc $next eq 'FROM')) {
            $top->{now}{star} = 1;    # (every column; `a * ?` goes on with a value)
        } elsif ($text eq '(' || $text eq '[') {
            # (brackets around the brackets of a query, as in INSERT INTO t (a) ((SELECT ?)))
            my $query = $top->{rows} || ($next_kind eq 'w' && $QUERY{ uc $next }) || ($calls && $top->{fresh});
            my $said = $of_function;
            $open->(query => $query, row => $top->{rows}, fresh => $query && $top->{fresh}, into => $top->{rows} || ($query && $top->{fresh}) ? $top->{into} : undef);
            $top->{now}{secret} = 1 if $said;
            $of_function = 0;
        } elsif ($text eq ')' || $text eq ']') {
            $close->() while $top->{case};
            $close->() if $top->{outer};
        } elsif ($text eq ',' && $top->{query} && !$top->{rows}) {
            $end->($top);
            $top->{item}++;
            $begin->($top);
        } elsif ($text eq ';' && !$top->{outer}) {
            $end->($top);
            $top = { query => 1 };
            $begin->($top);
        }
    }
    $close->() while $top->{outer};
    $end->($top);

    while (my $expression = pop @roots) {
        my $what = $expression->{secret} ? 'secret' : $expression->{unknown} ? 'unknown' : undef;
        for my $place (@{ $expression->{places} }) {
            $known[$place] = $what if defined $what && ($known[$place] // '') ne 'secret';
        }
        for my $part (@{ $expression->{parts} }) {
            $part->{$_} ||= $expression->{$_} for qw(secret unknown);
            push @roots, $part;
        }
    }
    return (\@known, $all);
}

# Whether the word begins another expression where it stands
sub _starts ($word, $bracket, $before, $calls, $tokens, $i) {
    return 0 if $bracket->{case};
    return $word eq 'AND' || $word eq 'OR' ? 1 : 0 if !$bracket->{query};
    return 0 if $word eq 'FROM' && $before eq 'DISTINCT';                                  # a IS DISTINCT FROM ?
    return 0 if ($word eq 'REPLACE' || $word eq 'INSERT') && $calls && $before ne 'THEN';    # functions; but MERGE's THEN INSERT (a)
    return 1 if $word ne 'VALUES';
    my ($name, $end) = @$tokens[ $i + 2, $i + 3 ];                                         # and MySQL's VALUES(column)
    return $end && $name->[0] =~ /[qw]/ && $end->[1] eq ')' ? 0 : 1;
}

# The columns an INSERT at $i names, and where its table and columns end
sub _insert ($tokens, $i) {
    $i++ while $tokens->[ $i + 1 ] && $tokens->[ $i + 1 ][0] eq 'w' && $BEFORE_TABLE{ uc $tokens->[ $i + 1 ][1] };
    # (MERGE's has no table)
    if ($tokens->[ $i + 1 ] && $tokens->[ $i + 1 ][0] =~ /[qw]/ && uc $tokens->[ $i + 1 ][1] ne 'VALUES') {
        $i++;
        $i += 2 while ($tokens->[ $i + 1 ] // [ '', '' ])->[1] eq '.' && $tokens->[ $i + 2 ];
        $i += 2 if uc(($tokens->[ $i + 1 ] // [ '', '' ])->[1]) eq 'AS' && $tokens->[ $i + 2 ];
    }
    return ($i, 'unknown') if ($tokens->[ $i + 1 ] // [ '', '' ])->[1] ne '(';
    my ($at, @columns) = ($i + 2);
    while (my $token = $tokens->[ $at++ ]) {
        return ($at - 1, \@columns) if $token->[1] eq ')' && $token->[0] eq 's';
        next if $token->[1] eq ',' && $token->[0] eq 's';
        next if $token->[0] eq 's' && $token->[1] =~ /\A[\[\]]\z/;    # [name] of SQL Server
        last unless $token->[0] =~ /[qw]/;
        last if $token->[0] eq 'w' && $QUERY{ uc $token->[1] };       # INSERT INTO t (SELECT ...)
        push @columns, $token->[1];
    }
    return ($i, 'unknown');
}

1;
