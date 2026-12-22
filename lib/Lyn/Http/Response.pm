package Lyn::Http::Response;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
use Lyn::Json;

my $JSON = Lyn::Json->encoder;

# Header names must be RFC 7230 tokens; values lose CR/LF/NUL so user-derived values (redirect targets,
# `Page->header`) can never split the response or inject extra headers.
# (Set-Cookie is the one header that may be sent several times: see add_cookie.)
sub _clean_headers ($in) {
    my %out;
    for my $k (keys %{ $in // {} }) {
        next unless defined($k) && $k =~ /\A[!#\$%&'*+.^_`|~0-9A-Za-z-]+\z/;
        my $v = $in->{$k};
        $v = '' unless defined $v;
        $v = "$v";
        $v =~ tr/\r\n\0//d;
        $out{$k} = $v;
    }
    return \%out;
}

sub new ($class, %opts) {
    my %in = %{ $opts{headers} // {} };
    # `'Set-Cookie' => [ $a, $b ]` sets several
    my @cookies = map { @{ delete $in{$_} } } grep { lc($_) eq 'set-cookie' && ref($in{$_}) eq 'ARRAY' } sort keys %in;
    my $self = bless {
        status  => int($opts{status} // 200),
        headers => _clean_headers(\%in),
        cookies => [],
        body    => defined($opts{body}) ? "$opts{body}" : '',
    }, $class;
    $self->add_cookie($_) for @cookies;
    return $self;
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

# True for a same-site target: a path (`/x`, `x`, `?q`, `#h`), never `scheme:`, `//host` or `/\\host`. Browsers drop
# tabs and newlines anywhere in a URL and leading control characters and spaces, and a header loses a NUL (see
# _clean_headers), so the check does too.
sub is_local_url ($class, $url) {
    return 0 unless defined $url;
    my $probe = "$url";
    $probe =~ tr/\t\r\n\0//d;
    $probe =~ s/\A[\x00-\x20]+//;
    return 0 if $probe =~ m{\A[A-Za-z][A-Za-z0-9+.-]*:};
    return 0 if $probe =~ m{\A[/\\][/\\]};
    return 1;
}

# Redirects to a path on this site. An absolute or protocol-relative URL (another origin) needs
# `allow_external => 1`, so a user-supplied `next=` value can't turn into an open redirect.
sub redirect ($class, $location, %opts) {
    die "Lyn::Http::Response->redirect: refusing external URL; pass allow_external => 1 to allow it\n"
        unless $opts{allow_external} || $class->is_local_url($location);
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

sub set_header ($self, $name, $value) {
    return $self->add_cookie(ref($value) eq 'ARRAY' ? @$value : $value) if lc($name) eq 'set-cookie';
    my $clean = _clean_headers({ $name => $value });
    $self->{headers}{$_} = $clean->{$_} for keys %$clean;
    return $self;
}

# Adds Set-Cookie values. A cookie of the same name is replaced; others are kept, so signing out and setting a
# notice in one response doesn't lose the header that ends the session.
sub add_cookie ($self, @values) {
    for my $value (grep { defined } @values) {
        my ($name) = "$value" =~ /\A\s*([^=;\s]*)/;
        my ($key)  = grep { lc($_) eq 'set-cookie' } sort keys %{ $self->{headers} };
        my $clean  = _clean_headers({ 'Set-Cookie' => $value })->{'Set-Cookie'};
        my $same   = sub ($c) { $c =~ /\A\s*\Q$name\E\s*(?:=|;|\z)/ };
        if (!defined($key) || $same->($self->{headers}{$key})) {
            $self->{headers}{ $key // 'Set-Cookie' } = $clean;
            next;
        }
        @{ $self->{cookies} } = ((grep { !$same->($_) } @{ $self->{cookies} }), $clean);
    }
    return $self;
}

# Every Set-Cookie value, in order (header('Set-Cookie') is the first)
sub cookies ($self) {
    my $first = $self->header('Set-Cookie');
    return ((defined($first) ? ($first) : ()), @{ $self->{cookies} // [] });
}

sub to_psgi ($self) {
    $self->{headers} = _clean_headers($self->{headers});
    my @hdr_list;
    my $has_cl = 0;
    for my $k (sort keys %{ $self->{headers} }) {
        $has_cl = 1 if lc($k) eq 'content-length';
        push @hdr_list, $k, $self->{headers}{$k};
    }
    push @hdr_list, 'Set-Cookie', $_ for map { _clean_headers({ c => $_ })->{c} } @{ $self->{cookies} // [] };
    my $raw = $self->{body};
    utf8::encode($raw) if utf8::is_utf8($raw);
    push @hdr_list, 'Content-Length', length($raw) unless $has_cl;
    return [ $self->{status}, \@hdr_list, [ $raw ] ];
}

1;
