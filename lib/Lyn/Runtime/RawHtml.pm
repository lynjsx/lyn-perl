package Lyn::Runtime::RawHtml;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use overload '""' => sub ($self, @) { $self->{html} }, fallback => 1;

sub new ($class, $html = '') {
    return bless { html => defined($html) ? "$html" : '' }, $class;
}

sub html ($self) { $self->{html} }

1;
