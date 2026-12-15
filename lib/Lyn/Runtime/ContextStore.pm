package Lyn::Runtime::ContextStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub new ($class, %initial) {
    return bless { values => { %initial } }, $class;
}

sub set ($self, $key, $value) {
    $self->{values}{$key} = $value;
    return $value;
}

sub get ($self, $key, $default = undef) {
    return exists $self->{values}{$key} ? $self->{values}{$key} : $default;
}

sub exists_key ($self, $key) {
    return exists $self->{values}{$key} ? 1 : 0;
}

sub all ($self) {
    return { %{ $self->{values} } };
}

1;
