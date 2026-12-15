package Lyn::Runtime::ServerRegistry;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Errors;

sub new ($class) {
    return bless {
        fns         => {},
        rate_counts => {},
        auth_check  => undef,
    }, $class;
}

sub set_auth_check ($self, $cb) {
    $self->{auth_check} = $cb;
    return $self;
}

sub register ($self, $name, $code, %meta) {
    $self->{fns}{$name} = {
        name       => $name,
        code       => $code,
        file       => $meta{file}       // '<unknown>',
        line       => $meta{line}       // 1,
        params     => $meta{params}     // [],
        auth       => $meta{auth},
        rate_limit => $meta{rate_limit},
    };
    return $self;
}

sub has ($self, $name) { exists $self->{fns}{$name} ? 1 : 0 }
sub get ($self, $name) { $self->{fns}{$name} }
sub all ($self)        { [ sort { $a->{name} cmp $b->{name} } values %{ $self->{fns} } ] }

sub invoke ($self, $name, $args = [], %ctx) {
    my $fn = $self->{fns}{$name};
    die Lyn::HttpError->new("Unknown server function: $name", status => 404)
        unless $fn;

    # Auth guard
    if (defined $fn->{auth}) {
        my $ability = $fn->{auth}{ability};
        my $user    = $ctx{user};
        if (ref($self->{auth_check}) eq 'CODE') {
            my $ok = $self->{auth_check}->($user, $ability, $ctx{request});
            die Lyn::HttpError->new('Unauthorized', status => defined($user) ? 403 : 401) unless $ok;
        } elsif (!defined $user) {
            die Lyn::HttpError->new('Authentication required', status => 401);
        }
    }

    # Sliding window rate limiter
    if (defined $fn->{rate_limit}) {
        my $max = $fn->{rate_limit}{max} // 60;
        my $per = $fn->{rate_limit}{per} // 60;
        my $ip  = $ctx{client_ip} // '127.0.0.1';
        my $key = "$name|$ip";
        my $now = time();
        my $bucket = $self->{rate_counts}{$key} //= [];
        @$bucket = grep { $_ > $now - $per } @$bucket;
        if (@$bucket >= $max) {
            die Lyn::HttpError->new("Rate limit exceeded for $name()", status => 429);
        }
        push @$bucket, $now;
    }

    my @call_args = ref($args) eq 'ARRAY' ? @$args : ();
    return $fn->{code}->(@call_args);
}

1;
