package Lyn::Http::LocalVisitor;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Whether a request comes from this computer, for what only the developer may use: Lyn Studio, the Admin Console
# without a password, its quick sign-in, hot reload. Every such check in Lyn asks here.
#
# A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer too,
# and connects from 127.0.0.1 for a visitor anywhere. Nearly all of them add a header that says so, and a request with
# one never counts as local, whatever address the header gives: a visitor can send `X-Forwarded-For: 127.0.0.1` too.
#
# What adds no header can't be told from a local browser: raw TCP (`ssh -R`, `ngrok tcp`), and a proxy that isn't set
# to send X-Forwarded-For, such as nginx with only `proxy_pass`.
use Socket ();

# Headers in which proxies name the visitor's address
my @ADDRESS_HEADERS = qw(x-forwarded-for x-real-ip cf-connecting-ip cf-connecting-ipv6 true-client-ip x-client-ip
    x-cluster-client-ip fly-client-ip fastly-client-ip x-original-forwarded-for forwarded);
# Others that only a proxy, a tunnel or a content network adds (and every x-forwarded-...)
my %PROXY_HEADERS = map { $_ => 1 } @ADDRESS_HEADERS, qw(via x-original-host cf-ray cdn-loop);
# A server that joins a broken header line to the next one makes one name of both: x-ax-forwarded-for
my $JOINED = do { my $names = join '|', grep { $_ ne 'forwarded' } @ADDRESS_HEADERS; qr/.(?:$names)\z/ };

# Whether $req (a Lyn::Http::Request) was sent from this computer. The peer is the address that connected, never one
# from a header.
sub is_local ($class, $req) {
    return $class->is_loopback($req->peer_addr) && !defined($class->proxy_header($req)) ? 1 : 0;
}

# The header that shows a request to have come through a proxy or tunnel, as "name: value", or undef
sub proxy_header ($class, $req) {
    my %sent;
    my $see = sub ($name, $value) {
        my $key = $class->header_name($name);
        # (no header has a space in its name: a server made one of a folded line and the header after it)
        return unless $name =~ /\s/ || $PROXY_HEADERS{$key} || $key =~ /\Ax-forwarded-/ || $key =~ $JOINED;
        $sent{$key} //= $value // '';
    };
    my $headers = $req->headers;
    $see->($_, $headers->{$_}) for sort keys %$headers;
    $see->(@$_) for @{ $req->other_headers };    # (X_Forwarded_For, which no server should mix up with X-Forwarded-For)
    my ($first) = ((grep { exists $sent{$_} } @ADDRESS_HEADERS), sort keys %sent);
    return undef unless defined $first;
    my $value = substr($sent{$first}, 0, 100) =~ s/[^\x20-\x7e]/?/gr;
    return join('-', map { ucfirst } split /-/, $first) . ": $value";
}

# For a refusal: what gave it away, when a header did. Otherwise nothing.
sub reason ($class, $req) {
    my $header = $class->proxy_header($req) // return '';
    return ". This request came through a proxy or tunnel ($header): open it at localhost, on the port `lynp serve` shows";
}

# A header's name with dashes: x-forwarded-for for X_Forwarded_For and X.Forwarded.For, which servers mix up
sub header_name ($class, $name) { return lc($name) =~ s/[^a-z0-9]/-/gr }

# Whether an address is this computer's: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1
sub is_loopback ($class, $address) {
    my $ip = lc($address // '') =~ s/\A\s+|\s+\z//gr;
    return 1 if $ip eq 'localhost';
    if ($ip =~ /:/) {
        my $raw = Socket::inet_pton(Socket::AF_INET6(), $ip) // return 0;
        return 1 if $raw eq "\0" x 15 . "\1";
        return $raw =~ /\A\0{10}\xff\xff\x7f/ ? 1 : 0;
    }
    return 0 unless $ip =~ /\A[0-9]{1,3}(?:\.[0-9]{1,3}){3}\z/;
    my $raw = Socket::inet_pton(Socket::AF_INET(), $ip) // return 0;
    return ord($raw) == 127 ? 1 : 0;
}

# The name in a Host header, lowercase, without its port or the brackets of an IPv6 address; undef without one
sub host_name ($class, $host) {
    my $h = lc($host // '') =~ s/\A\s+|\s+\z//gr;
    if ($h =~ /\A\[/) {
        return $h =~ /\A\[([^\]]+)\]/ ? $1 : undef;
    }
    $h =~ s/:.*\z//s if ($h =~ tr/://) == 1;
    return length($h) ? $h : undef;
}

# Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
sub is_local_host ($class, $host) {
    my $name = $class->host_name($host) // return 0;
    return $name eq 'localhost' || $name =~ /\.localhost\z/ || $class->is_loopback($name) ? 1 : 0;
}

# Whether a Host header is a plain IP address. No name, so no DNS rebinding.
sub is_ip_host ($class, $host) {
    my $name = $class->host_name($host) // return 0;
    return 1 if $name =~ /\A[0-9]{1,3}(?:\.[0-9]{1,3}){3}\z/ && defined Socket::inet_pton(Socket::AF_INET(), $name);
    return $name =~ /:/ && defined Socket::inet_pton(Socket::AF_INET6(), $name) ? 1 : 0;
}

# The names a setting allows besides: a list, and the comma-separated value of an environment variable
sub allowed_names ($class, $list, $variable) {
    require Lyn::Env;
    my %names;
    for my $host (@{ $list // [] }, map { split /,/ } grep { defined } $ENV{$variable}, Lyn::Env->loaded($variable)) {
        my $name = $class->host_name($host);
        $names{$name} = 1 if defined $name;
    }
    return \%names;
}

1;
