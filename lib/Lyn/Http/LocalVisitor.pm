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
# and connects from 127.0.0.1 for a visitor anywhere. Nearly all say for whom in a header, so every address in such a
# header has to be this computer's as well. Headers can only make a visitor less local: who connects from elsewhere and
# sends `X-Forwarded-For: 127.0.0.1` stays remote.
#
# What passes on no address can't be told from a browser here: raw TCP (`ssh -R`, `ngrok tcp`), and a proxy that isn't
# set to send X-Forwarded-For, such as nginx with only `proxy_pass`.
use Socket ();

# Headers in which proxies name the visitor's address, in the order they are looked at
my @ADDRESS_HEADERS = qw(x-forwarded-for x-real-ip cf-connecting-ip cf-connecting-ipv6 true-client-ip x-client-ip
    x-cluster-client-ip fly-client-ip fastly-client-ip);
# Names that end like one count too: X-Original-Forwarded-For, or a broken line that a server joined to the next one
my $ADDRESS_HEADER = qr/(?:forwarded-for|real-ip|connecting-ip|connecting-ipv6|client-ip)\z/;
# What a proxy adds without saying for whom
my $PROXY_HEADER = qr/\A(?:via|forwarded|x-forwarded-.*|x-original-host)\z/;

# Whether $req (a Lyn::Http::Request) was sent from this computer. The peer is the address that connected, never one
# from a header; without one, nobody knows who it is.
sub is_local ($class, $req) {
    return $class->is_loopback($req->peer_addr) && !defined($class->remote_header($req)) ? 1 : 0;
}

# The first header that says the request was made for someone elsewhere, as "Name: value", or undef
sub remote_header ($class, $req) {
    my $headers = $req->headers;
    # (the others: X_Forwarded_For, which no server should mix up with X-Forwarded-For)
    my @sent = map { [ @$_[ 0, 1 ], $class->header_name($_->[0]) ] } (map { [ $_, $headers->{$_} ] } sort keys %$headers), @{ $req->other_headers };
    my %rank = map { $ADDRESS_HEADERS[$_] => $_ } 0 .. $#ADDRESS_HEADERS;
    @sent = sort { ($rank{ $a->[2] } // 99) <=> ($rank{ $b->[2] } // 99) } @sent;    # (stable: a refusal names the same one each time)
    @sent = grep { defined $_->[1] && $_->[1] =~ /[^ \t]/ } @sent;
    my $host = $class->host_name($headers->{host});
    my $said = 0;    # (whether a header names an address)
    my $elsewhere = sub ($header) {
        my ($name, $value, $key) = @$header;
        return 1 if $name =~ /\s/;    # no header has such a name: a server made one of a folded line and the next header
        return _forwarded_elsewhere($class, $value, $host, \$said) if $key eq 'forwarded';
        # A tunnel that asks for localhost here tells the name the visitor used
        return scalar grep { _is_other_host($class, $_, $host) } split /,/, $value if $key eq 'x-forwarded-host' || $key eq 'x-original-host';
        return $key eq 'cf-ray' || $key eq 'cdn-loop' unless $key =~ $ADDRESS_HEADER;    # (only a content network sends these)
        $said = 1;
        return scalar grep { !_is_local_hop($class, $_) } split /,/, $value;
    };
    my ($found) = grep { $elsewhere->($_) } @sent;
    # Through a proxy that doesn't say for whom: nobody knows who that is
    ($found) = grep { $_->[2] =~ $PROXY_HEADER } @sent if !$found && !$said;
    return undef unless $found;
    return join('-', map { ucfirst } split /-/, $found->[2]) . ': ' . substr($found->[1], 0, 100) =~ s/[^\x20-\x7e]/?/gr;
}

# For a refusal: what gave it away, when a header did. Otherwise nothing.
sub reason ($class, $req) {
    my $header = $class->remote_header($req) // return '';
    return ". This request is from another computer, or came through a proxy or tunnel ($header): open it at localhost, on the port `lynp serve` shows";
}

# One place of a list of addresses: 192.0.2.1, 192.0.2.1:4711 or [2001:db8::1]:4711, each maybe in quotes. Anything more
# or else ("unknown", "_hidden", two addresses) is unreadable, and counts as somewhere else.
sub _is_local_hop ($class, $hop) {
    $hop = _unquoted($hop);
    return 1 if !length $hop;
    my $address = $hop =~ /\A(?|\[([^\[\]]+)\]|([^:\[\]]+))(?::[0-9]+)?\z/ ? $1 : $hop;
    return defined($class->address($address)) && $class->is_loopback($address);
}

# Without the spaces around it and one pair of quotes. A quote that has no other stays: that is no address, and no name.
sub _unquoted ($text) {
    $text =~ s/\A[ \t]+|[ \t]+\z//g;
    $text =~ s/\A[ \t]+|[ \t]+\z//g if $text =~ s/\A"([^"]*)"\z/$1/;
    return $text;
}

# A name in X-Forwarded-Host: this computer's, or the one the request is for, or somebody else's
sub _is_other_host ($class, $name, $host) {
    $name = _unquoted($name);
    return 0 if !length($name) || $class->is_local_host($name);
    return !defined($host) || ($class->host_name($name) // '') ne $host;
}

# `Forwarded: for=192.0.2.1;proto=https, for="[2001:db8::1]:4711"` (RFC 7239). What doesn't read like that from start to
# end says nothing sure: a quote that a visitor left open swallows what the proxy added after it.
sub _forwarded_elsewhere ($class, $value, $host, $said) {
    pos($value) = 0;
    while (pos($value) < length $value) {
        next if $value =~ /\G[ \t]*[;,]/gc || $value =~ /\G[ \t]+\z/gc;
        $value =~ /\G[ \t]*([!#\$%&'*+.^_`|~0-9A-Za-z-]+)[ \t]*=[ \t]*("[^"\\]*"|[^ \t;,"\\]+)[ \t]*(?=[;,]|\z)/gc or return 1;
        my ($what, $is) = (lc $1, $2);
        $$said = 1 if $what eq 'for';
        return 1 if $what eq 'for' && (!length(_unquoted($is)) || !_is_local_hop($class, $is)) || $what eq 'host' && _is_other_host($class, $is, $host);
    }
    return 0;
}

# A header's name with dashes: x-forwarded-for for X_Forwarded_For and X.Forwarded.For, which servers mix up
sub header_name ($class, $name) { return lc($name) =~ s/[^a-z0-9]/-/gr }

# An IP address as its bytes, or undef for anything else. Only the usual way to write one: other programs read `127.1`,
# `0177.0.0.1` and `0x7f.0.0.1` as addresses too, and `fe80::1%en0` names a network card.
sub address ($class, $text) {
    return undef unless defined $text;
    return Socket::inet_pton(Socket::AF_INET6(), $text) if $text =~ /\A[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*\z/;
    return undef unless $text =~ /\A(?:(?:0|[1-9][0-9]{0,2})(?:\.(?!\z)|\z)){4}\z/;
    return Socket::inet_pton(Socket::AF_INET(), $text);
}

# Whether an address is this computer's: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1
sub is_loopback ($class, $address) {
    my $ip = lc($address // '') =~ s/\A[ \t]+|[ \t]+\z//gr;
    return 1 if $ip eq 'localhost';
    my $raw = $class->address($ip) // return 0;
    return $raw =~ /\A(?:\0{10}\xff\xff)?\x7f...\z/s || $raw eq "\0" x 15 . "\1" ? 1 : 0;
}

# The name in a Host header, lowercase, without its port or the brackets of an IPv6 address. undef when it is no name
# with maybe a port: `localhost:80@evil.example` and `[::1].evil.example` name nothing.
sub host_name ($class, $host) {
    my $h = lc($host // '') =~ s/\A[ \t]+|[ \t]+\z//gr;
    if ($h =~ /\A\[([^\[\]]*)\](?::[0-9]*)?\z/ || $h =~ /\A([^:]*:[^:]*:.*)\z/s) {
        my $ip = $1;
        return $ip =~ /:/ && defined $class->address($ip) ? $ip : undef;
    }
    return $h =~ /\A([a-z0-9_\-\x80-\x{10ffff}][a-z0-9_.\-\x80-\x{10ffff}]*)(?::[0-9]*)?\z/ ? $1 : undef;
}

# Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
sub is_local_host ($class, $host) {
    my $name = $class->host_name($host) // return 0;
    return $name =~ /\A(?:[a-z0-9_-]+\.)*localhost\z/ || $class->is_loopback($name) ? 1 : 0;
}

# Whether a Host header is a plain IP address. No name, so no DNS rebinding.
sub is_ip_host ($class, $host) { return defined $class->address($class->host_name($host)) ? 1 : 0 }

# The names a setting allows besides: a list, and the comma-separated value of an environment variable
sub allowed_names ($class, $list, $variable) {
    require Lyn::Env;
    my %names;
    my $value = $ENV{$variable};    # (a copy: naming an entry in the list would make an empty variable)
    for my $host (@{ $list // [] }, map { split /,/ } grep { defined } $value, Lyn::Env->loaded($variable)) {
        my $name = $class->host_name($host);
        $names{$name} = 1 if defined $name;
    }
    return \%names;
}

1;
