package Lyn::Json;
use v5.34;
use strict;
use warnings;

# JSON as Lyn sends it to browsers and API clients (state, RPC results, endpoint responses, live events).
#
# JSON::PP writes a number as Perl prints it: 15 significant digits (0.1 + 0.2 goes out as 0.3, so the value that
# arrives is not the one the server had), and Inf/NaN as `Inf`/`NaN`, which no JSON parser accepts. This encoder:
#
#   - writes a float in the shortest form that reads back as the same double (as JSON.stringify and repr do)
#   - writes NaN, Inf and -Inf as null (as JSON.stringify does)
#
# Integers are written as they are. The browser holds them in doubles, so one past +/-(2**53 - 1) loses precision
# there (it stays a number); see docs/browser-stdlib.md.
use JSON::PP ();
use B ();
our @ISA = ('JSON::PP');

my $INF = 9**9**9;

# A number to send, as JSON text (undef: not a plain number, JSON::PP decides)
sub number_text {
    my ($value) = @_;
    return undef if !defined($value) || ref($value);
    my $flags = B::svref_2object(\$value)->FLAGS;
    return undef if $flags & B::SVf_POK;    # a string (or, before Perl 5.36, a number used as one: JSON::PP sends a string)
    return undef unless $flags & B::SVp_NOK;
    return undef if $flags & B::SVp_IOK && $value == int($value) && abs($value) < 1e15;
    return 'null' if $value != $value || $value == $INF || $value == -$INF;
    for my $digits (15, 16, 17) {
        my $s = sprintf('%.' . $digits . 'g', $value);
        return $s if $s == $value;
    }
    return sprintf('%.17g', $value);
}

sub value_to_json {
    my ($self, $value) = @_;
    my $text = number_text($value);
    return defined($text) ? $text : $self->SUPER::value_to_json($value);
}

# The text as characters, marked as such: what sends it writes UTF-8 for text that is marked, and takes other text for
# bytes. (A newer JSON::PP doesn't mark text whose characters all fit in a byte, such as "Zo\xeb".)
sub encode {
    my ($self, $data) = @_;
    my $text = $self->SUPER::encode($data);
    utf8::upgrade($text) unless $self->get_utf8;
    return $text;
}

# A Lyn::Json::Pairs keeps the order it was made with; a hash has none
sub object_to_json {
    my ($self, $obj) = @_;
    return $self->SUPER::object_to_json($obj) unless ref($obj) eq 'Lyn::Json::Pairs';
    my @pairs = @$obj;
    my @out;
    while (my ($key, $value) = splice(@pairs, 0, 2)) {
        push @out, $self->SUPER::value_to_json("$key") . ':' . $self->object_to_json($value);
    }
    return '{' . join(',', @out) . '}';
}

# The encoder used for output: characters (not UTF-8 bytes), any scalar, blessed objects through TO_JSON
sub encoder {
    my ($class) = @_;
    return $class->new->utf8(0)->allow_nonref(1)->convert_blessed(1);
}

# Request JSON (UTF-8 bytes) to data; dies with JSON::PP's message when it isn't JSON or nests deeper than
# $max_depth. A number too large for an integer is read as a float, as the browser reads it (JSON::PP alone would
# give its digits as a string: a number that turned into text).
my %DECODERS;
sub decode_request {
    my ($class, $raw, $max_depth) = @_;
    $max_depth //= 64;
    my $plain = $DECODERS{$max_depth} //= JSON::PP->new->utf8(1)->allow_nonref(1)->max_depth($max_depth);
    # (allow_bignum makes every decimal a Math::BigFloat: only for a body with a number that needs it)
    return $plain->decode($raw) unless $raw =~ /\d{16}|[eE][-+]?\d{3}/;
    my $big = $DECODERS{"big$max_depth"} //= JSON::PP->new->utf8(1)->allow_nonref(1)->allow_bignum(1)->max_depth($max_depth);
    my $data = $big->decode($raw);
    return unbig($data);
}

# Turns the Math::BigInt / Math::BigFloat values allow_bignum gives into plain numbers, in place
sub unbig {
    my ($data) = @_;
    my @todo = (\$_[0]);
    while (my $ref = shift @todo) {
        my $v = $$ref;
        my $r = ref($v);
        if ($r eq 'HASH')  { push @todo, map { \$v->{$_} } keys %$v; next; }
        if ($r eq 'ARRAY') { push @todo, map { \$v->[$_] } 0 .. $#$v; next; }
        if ($r eq 'Math::BigInt' || $r eq 'Math::BigFloat') {
            my $n = $v->is_nan ? 'nan' : $v->is_inf('+') ? 'inf' : $v->is_inf('-') ? '-inf' : $v->bstr;
            $$ref = 0 + $n;
        }
    }
    return $_[0];
}

# An object whose keys are sent in the order given: Lyn::Json::Pairs->new(id => 1, title => 'x')
package Lyn::Json::Pairs;
use strict;
use warnings;

sub new { my ($class, @pairs) = @_; return bless [@pairs], $class }

1;
