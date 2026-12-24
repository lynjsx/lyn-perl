package Lyn::Dev::Body;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# The JSON object a call to Studio's or the Admin Console's API sends, read by field: a field of the wrong type is a
# 422 that names it, never Perl's conversion of it (a list as text is "ARRAY(0x...)", "x" as a number is 0).
use B ();
use Scalar::Util qw(blessed);
use Lyn::Errors;

# The request's body; an empty one has no fields. Invalid JSON, a list or a plain value: 400.
sub of ($class, $req) {
    my $data = ($req->raw_body // '') =~ /\S/ ? $req->json : {};
    die Lyn::HttpError->new('Send a JSON object', status => 400) unless ref($data) eq 'HASH';
    return bless { fields => $data }, $class;
}

# Whether a guard said yes: exactly 1 or a JSON true, never what merely counts as true in Perl (a user, a list, "0E0")
sub is_true ($class, $value) { return defined($value) && ((!ref($value) && $value eq '1') || (_is_bool($value) && $value)) ? 1 : 0 }

sub value ($self, $key) { return $self->{fields}{$key} }

sub _wrong ($key, $must) { die Lyn::HttpError->new("\"$key\" must $must", status => 422) }
sub _is_bool ($v) { return blessed($v) && $v->isa('JSON::PP::Boolean') }
sub _is_text ($v) { return !ref($v) && B::svref_2object(\$v)->FLAGS & B::SVf_POK() }
sub _is_whole ($v) { return !ref($v) && $v =~ /\A-?[0-9]+\z/ }

# Text (or a number, as text); '' when it is missing or null
sub text ($self, $key) {
    my $v = $self->{fields}{$key} // return '';
    _wrong($key, 'be text') if ref $v;
    return "$v";
}

# text() without the spaces around it
sub trimmed ($self, $key) { return $self->text($key) =~ s/\A\s+|\s+\z//gr }

# An id as it was sent, a number or text. undef when it is missing, null or ''.
sub id ($self, $key = 'id') {
    my $v = $self->{fields}{$key} // return undef;
    _wrong($key, 'be an id: a whole number or text') unless _is_text($v) || _is_whole($v);
    return $v =~ /\S/ ? $v : undef;
}

# A whole number from $min to $max (one outside becomes the nearest)
sub number ($self, $key, $default, $min, $max) {
    my $v = $self->{fields}{$key} // $default;
    _wrong($key, 'be a whole number') unless _is_whole($v) && length($v) < 19;
    return $v < $min ? $min : $v > $max ? $max : int $v;
}

# True only for true (also 1 and "1"): a field that switches something on must not do so by its type
sub flag ($self, $key) {
    my $v = $self->{fields}{$key} // return 0;
    return $v ? 1 : 0 if _is_bool($v);
    _wrong($key, 'be true or false') unless !ref($v) && $v =~ /\A[01]?\z/;
    return $v ? 1 : 0;
}

# True for the JSON true alone, for what must never be switched on by a value that only looks like it
sub exactly_true ($self, $key) {
    my $v = $self->{fields}{$key} // return 0;
    _wrong($key, 'be true or false') unless _is_bool($v);
    return $v ? 1 : 0;
}

# A list of texts or whole numbers; [] when it is missing or null
sub texts ($self, $key) {
    my $list = $self->{fields}{$key} // return [];
    _wrong($key, 'be a list') unless ref($list) eq 'ARRAY';
    _wrong($key, 'hold only texts and whole numbers') if grep { !defined($_) || !(_is_text($_) || _is_whole($_)) } @$list;
    return [@$list];
}

1;
