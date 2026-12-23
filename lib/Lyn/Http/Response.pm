package Lyn::Http::Response;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
use Lyn::Json;
use Lyn::Text;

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

# A header's value as the bytes to send. An address goes out with every character outside ASCII percent-encoded, which is
# how browsers read it; other values as UTF-8. (Cut to one byte, U+010A would be a line break and U+012F a slash.)
sub header_bytes ($class, $name, $value) {
    my $bytes = Lyn::Text->bytes($value // '') =~ tr/\r\n\0//dr;
    $bytes =~ s/([\x80-\xff])/sprintf '%%%02X', ord $1/ge if lc($name) eq 'location';
    return $bytes;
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
# tabs and newlines anywhere in an address, and control characters and spaces in front of it, so one that has any is
# never taken for a path: what the browser makes of it may lead elsewhere.
sub is_local_url ($class, $url) {
    return 0 unless defined $url;
    return 0 if "$url" =~ m{[\x00-\x1f\x7f]|\A(?:\s|[A-Za-z][A-Za-z0-9+.-]*:|[/\\][/\\])};
    return 1;
}

# Redirects to a path on this site. An absolute or protocol-relative URL (another origin) needs
# `allow_external => 1`, so a user-supplied `next=` value can't turn into an open redirect. No address has control
# characters.
sub redirect ($class, $location, %opts) {
    die "Lyn::Http::Response->redirect: the URL has a control character\n" if ($location // '') =~ /[\x00-\x1f\x7f]/;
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
    my $clean = _clean_headers($self->{headers});
    $self->{headers} = { map { $_ => ref($self)->header_bytes($_, $clean->{$_}) } keys %$clean };
    my @hdr_list;
    my $has_cl = 0;
    for my $k (sort keys %{ $self->{headers} }) {
        $has_cl = 1 if lc($k) eq 'content-length';
        push @hdr_list, $k, $self->{headers}{$k};
    }
    push @hdr_list, 'Set-Cookie', $_ for map { ref($self)->header_bytes('Set-Cookie', $_) } @{ $self->{cookies} // [] };
    my $raw = $self->{body};
    utf8::encode($raw) if utf8::is_utf8($raw);
    push @hdr_list, 'Content-Length', length($raw) unless $has_cl;
    return [ $self->{status}, \@hdr_list, [ $raw ] ];
}

1;
