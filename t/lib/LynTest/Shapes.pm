package LynTest::Shapes;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Reads the shapes of docs/studio-api.md (shapes.txt) and says where an answer differs from them, in names and in types:
#   LynTest::Shapes->problems('overview', $decoded)   # [] when it is right
use B ();
use File::Basename qw(dirname);
use Scalar::Util qw(blessed);

my $SHAPES;

sub all ($class) { return $SHAPES //= _parse_file(dirname(__FILE__) . '/shapes.txt') }

sub problems ($class, $name, $data) {
    my $shape = $class->all->{$name} // die "no shape $name\n";
    my @found;
    _check($shape, $data, $name, \@found);
    return \@found;
}

# ---- reading them

sub _parse_file ($path) {
    open my $fh, '<:encoding(UTF-8)', $path or die "$path: $!";
    my $text = do { local $/; <$fh> } =~ s/^#.*\n//gmr;
    my @tokens = $text =~ /("[^"]*"|<\w+>|[A-Za-z_][\w\/]*|[={}\[\]:,|?])/g;
    my %shapes;
    while (@tokens) {
        my $name = shift @tokens;
        (shift @tokens) eq '=' or die "shapes.txt: = expected after $name\n";
        $shapes{$name} = _either(\@tokens);
    }
    return \%shapes;
}

sub _either ($t) {
    my @types = _type($t);
    while (@$t && $t->[0] eq '|') { shift @$t; push @types, _type($t) }
    return @types == 1 ? $types[0] : [ either => @types ];
}

sub _type ($t) {
    my $x = shift @$t;
    return [ text => substr($x, 1, -1) ] if $x =~ /\A"/;
    if ($x eq '[') {
        my $of = _either($t);
        (shift @$t) eq ']' or die 'shapes.txt: ] expected';
        return [ list => $of ];
    }
    return [$x] if $x =~ /\A(?:string|number|bool|null|any|true)\z/;
    $x eq '{' or die "shapes.txt: a type expected, not $x\n";
    my (%fields, $rest);
    while ($t->[0] ne '}') {
        my $name = shift @$t;
        my $optional = $t->[0] eq '?' ? shift @$t : 0;
        (shift @$t) eq ':' or die "shapes.txt: : expected after $name\n";
        my $type = _either($t);
        $name =~ /\A</ ? ($rest = $type) : ($fields{$name} = [ $type, $optional ]);
        shift @$t if $t->[0] eq ',';
    }
    shift @$t;
    return [ map => \%fields, $rest ];
}

# ---- comparing

sub _kind ($v) {
    return 'null' unless defined $v;
    return 'bool' if blessed($v) && $v->isa('JSON::PP::Boolean');
    return 'list' if ref($v) eq 'ARRAY';
    return 'map'  if ref($v) eq 'HASH';
    return B::svref_2object(\$v)->FLAGS & B::SVf_POK ? 'string' : 'number';
}

sub _check ($type, $value, $where, $found) {
    my ($what, @more) = @$type;
    my $kind = _kind($value);
    my $wrong = sub ($wanted) { push @$found, "$where is " . ($kind eq 'string' ? "\"$value\"" : $kind) . ", not $wanted"; return };
    return if $what eq 'any';
    if ($what eq 'either') {
        my @tries = map { my @p; _check($_, $value, $where, \@p); \@p } @more;
        return if grep { !@$_ } @tries;
        # (what is wrong with the alternative that comes closest)
        my ($best) = sort { @$a <=> @$b } grep { "@$_" !~ /\A\Q$where\E is/ } @tries;
        return push @$found, @{ $best // $tries[0] };
    }
    return $kind eq 'string' && $value eq $more[0] ? () : $wrong->("\"$more[0]\"") if $what eq 'text';
    return $kind eq 'bool' && $value ? () : $wrong->('true') if $what eq 'true';
    return $kind eq $what ? () : $wrong->($what) if $what =~ /\A(?:string|number|bool|null)\z/;
    if ($what eq 'list') {
        return $wrong->('a list') unless $kind eq 'list';
        _check($more[0], $value->[$_], "${where}[$_]", $found) for 0 .. $#$value;
        return;
    }
    # (an empty map may be a list: PHP's json_encode([]))
    return $wrong->('an object') unless $kind eq 'map' || ($kind eq 'list' && !@$value && !%{ $more[0] });
    return if $kind eq 'list';
    my ($fields, $rest) = @more;
    for my $name (sort keys %$fields) {
        my ($t, $optional) = @{ $fields->{$name} };
        if (exists $value->{$name}) { _check($t, $value->{$name}, "$where.$name", $found) }
        elsif (!$optional)          { push @$found, "$where.$name is missing" }
    }
    if ($rest) {
        _check($rest, $value->{$_}, "$where.$_", $found) for grep { !$fields->{$_} } sort keys %$value;
    } else {
        push @$found, map { "$where.$_ is not in the contract" } grep { !$fields->{$_} } sort keys %$value;
    }
    return;
}

1;
