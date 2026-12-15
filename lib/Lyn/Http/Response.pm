package Lyn::Http::Response;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();

my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1)->convert_blessed(1);

sub new ($class, %opts) {
    my $headers = { %{ $opts{headers} // {} } };
    return bless {
        status  => int($opts{status} // 200),
        headers => $headers,
        body    => defined($opts{body}) ? "$opts{body}" : '',
    }, $class;
}

sub html ($class, $html, %opts) {
    my %hdrs = (
        'Content-Type' => 'text/html; charset=utf-8',
        %{ $opts{headers} // {} },
    );
    return $class->new(status => $opts{status} // 200, headers => \%hdrs, body => $html);
}

sub json ($class, $data, %opts) {
    my %hdrs = (
        'Content-Type' => 'application/json; charset=utf-8',
        %{ $opts{headers} // {} },
    );
    return $class->new(status => $opts{status} // 200, headers => \%hdrs, body => $JSON->encode($data));
}

sub text ($class, $text, %opts) {
    my %hdrs = (
        'Content-Type' => 'text/plain; charset=utf-8',
        %{ $opts{headers} // {} },
    );
    return $class->new(status => $opts{status} // 200, headers => \%hdrs, body => $text);
}

sub redirect ($class, $location, %opts) {
    my %hdrs = (
        'Location' => $location,
        %{ $opts{headers} // {} },
    );
    return $class->new(status => $opts{status} // 302, headers => \%hdrs, body => '');
}

sub status ($self)  { $self->{status} }
sub headers ($self) { $self->{headers} }
sub body ($self)    { $self->{body} }

sub header ($self, $name) {
    my $target = lc($name);
    for my $k (keys %{ $self->{headers} }) {
        return $self->{headers}{$k} if lc($k) eq $target;
    }
    return undef;
}

sub to_psgi ($self) {
    my @hdr_list;
    my $has_cl = 0;
    for my $k (sort keys %{ $self->{headers} }) {
        $has_cl = 1 if lc($k) eq 'content-length';
        push @hdr_list, $k, $self->{headers}{$k};
    }
    my $raw = $self->{body};
    utf8::encode($raw) if utf8::is_utf8($raw);
    push @hdr_list, 'Content-Length', length($raw) unless $has_cl;
    return [ $self->{status}, \@hdr_list, [ $raw ] ];
}

1;
