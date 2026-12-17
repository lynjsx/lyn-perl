package Lyn::Http::Request;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
use Socket ();
use Lyn::Errors;
use Lyn::Http::UploadedFile;

# Request JSON: nesting is bounded so a deeply nested body can't exhaust the stack or CPU
our $MAX_JSON_DEPTH = 64;
# Form/multipart bodies: at most this many fields (and file parts) per request
our $MAX_FIELDS = 1000;
my $JSON_IN = JSON::PP->new->utf8(1)->max_depth($MAX_JSON_DEPTH);

sub new ($class, %opts) {
    my $headers = {};
    for my $k (keys %{ $opts{headers} // {} }) {
        $headers->{ lc($k) } = $opts{headers}{$k};
    }
    return bless {
        method       => uc($opts{method} // 'GET'),
        path         => $opts{path} // '/',
        query_string => $opts{query_string} // '',
        headers      => $headers,
        raw_body     => $opts{body} // '',
        remote_addr  => $opts{remote_addr} // '127.0.0.1',
        user         => $opts{user},
        route_params => $opts{route_params} // {},
        body_too_large => $opts{body_too_large} ? 1 : 0,
        secure       => $opts{secure} ? 1 : 0,
        _parsed_q    => undef,
        _parsed_json => undef,
        _parsed_form => undef,
        _parsed_mp   => 0,
        _files       => {},
    }, $class;
}

# `max_body` (bytes): bodies above it are not read into memory; the request is flagged `body_too_large`
# and Lyn::Http::App answers 413.
sub from_psgi ($class, $env, %opts) {
    my $max = $opts{max_body};
    my %headers;
    for my $k (keys %$env) {
        if ($k =~ /\AHTTP_(.+)\z/) {
            my $hk = lc($1);
            $hk =~ tr/_/-/;
            $headers{$hk} = $env->{$k};
        }
    }
    $headers{'content-type'}   = $env->{CONTENT_TYPE}   if defined $env->{CONTENT_TYPE};
    $headers{'content-length'} = $env->{CONTENT_LENGTH} if defined $env->{CONTENT_LENGTH};

    my $body = '';
    my $too_large = 0;
    if (my $fh = $env->{'psgi.input'}) {
        my $cl = $env->{CONTENT_LENGTH};
        if (defined $cl && $cl =~ /\A\d+\z/ && $cl > 0) {
            my $rem = int($cl);
            if (defined($max) && $rem > $max) {
                $too_large = 1;
            } else {
                while ($rem > 0) {
                    my $buf = '';
                    my $n = $fh->read($buf, $rem > 65536 ? 65536 : $rem);
                    last unless defined($n) && $n > 0;
                    $body .= $buf;
                    $rem -= $n;
                }
            }
        } elsif (!defined($cl) || $cl eq '') {
            while (1) {
                my $buf = '';
                my $n = $fh->read($buf, 8192);
                last unless defined($n) && $n > 0;
                $body .= $buf;
                if (defined($max) && length($body) > $max) {
                    $too_large = 1;
                    $body = '';
                    last;
                }
            }
        }
    }

    return $class->new(
        method       => $env->{REQUEST_METHOD} // 'GET',
        path         => $env->{PATH_INFO}      // '/',
        query_string => $env->{QUERY_STRING}   // '',
        headers      => \%headers,
        body         => $body,
        remote_addr  => $env->{REMOTE_ADDR}    // '',
        user         => $env->{'lyn.user'},
        body_too_large => $too_large,
        secure       => (lc($env->{'psgi.url_scheme'} // '') eq 'https') ? 1 : 0,
    );
}

sub method ($self)       { $self->{method} }
sub path ($self)         { $self->{path} }
sub query_string ($self) { $self->{query_string} }
sub raw_body ($self)     { $self->{raw_body} }
sub remote_addr ($self)  { $self->{remote_addr} }
# The address that opened the connection: remote_addr() unless a trusted proxy named the client
sub peer_addr ($self)    { $self->{peer_addr} // $self->{remote_addr} }
sub headers ($self)      { $self->{headers} }
sub body_too_large ($self) { $self->{body_too_large} }

# True when a forwarding header shows that a reverse proxy or tunnel relays the request for somebody else. Anyone
# can send these headers, so they may only ever take access away.
my @PROXY_HEADERS = qw(forwarded via x-forwarded-for x-forwarded-host x-forwarded-proto x-forwarded-port
    x-forwarded-server x-real-ip x-client-ip x-cluster-client-ip true-client-ip cf-connecting-ip fastly-client-ip
    x-original-forwarded-for x-original-host);
sub is_proxied ($self) { (grep { defined $self->{headers}{$_} } @PROXY_HEADERS) ? 1 : 0 }

# `trusted_proxies` (addresses or CIDR ranges): when the peer is one of them, the client is the last
# X-Forwarded-For address that is not a trusted proxy itself, and X-Forwarded-Proto gives the scheme. The entries
# left of it were sent by the client and prove nothing.
sub trust_proxies ($self, $ranges) {
    return $self unless ref($ranges) eq 'ARRAY' && @$ranges && _in_ranges($self->{remote_addr}, $ranges);
    $self->{peer_addr} = $self->{remote_addr};
    for my $hop (reverse split /,/, $self->{headers}{'x-forwarded-for'} // '') {
        $hop =~ s/\A\s+//;
        $hop =~ s/\s+\z//;
        $hop = $1 if $hop =~ /\A\[([0-9A-Fa-f:.]+)\](?::\d+)?\z/ || $hop =~ /\A(\d+\.\d+\.\d+\.\d+):\d+\z/;
        last unless defined _ip_bits($hop);
        $self->{remote_addr} = $hop;
        last unless _in_ranges($hop, $ranges);
    }
    my ($proto) = ($self->{headers}{'x-forwarded-proto'} // '') =~ /([A-Za-z]+)\s*\z/;
    $self->{secure} = $self->{_lyn_psgi_secure} = lc($proto) eq 'https' ? 1 : 0 if defined $proto;
    return $self;
}

# An address as a string of bits (IPv4-mapped IPv6 as IPv4), or undef
sub _ip_bits ($ip) {
    return undef unless defined $ip;
    $ip = $1 if $ip =~ /\A::ffff:(\d+\.\d+\.\d+\.\d+)\z/i;
    my $raw = $ip =~ /:/ ? Socket::inet_pton(Socket::AF_INET6(), $ip)
            : $ip =~ /\A\d{1,3}(?:\.\d{1,3}){3}\z/ ? Socket::inet_pton(Socket::AF_INET(), $ip) : undef;
    return defined($raw) ? unpack('B*', $raw) : undef;
}

# What rate limits count a client address as: an IPv6 customer has a whole /64 network to send from
sub rate_key ($ip) {
    my $bits = _ip_bits($ip);
    return defined($bits) && length($bits) == 128
        ? Socket::inet_ntop(Socket::AF_INET6(), pack('B128', substr($bits, 0, 64) . '0' x 64)) . '/64' : $ip // '';
}

sub _in_ranges ($ip, $ranges) {
    my $bits = _ip_bits($ip) // return 0;
    for my $range (@$ranges) {
        my ($net, $len) = split m{/}, $range, 2;
        my $want = _ip_bits($net) // next;
        next if length($want) != length($bits) || (defined($len) && $len !~ /\A\d{1,3}\z/);
        $len = length($want) if !defined($len) || $len > length($want);
        return 1 if substr($bits, 0, $len) eq substr($want, 0, $len);
    }
    return 0;
}

# HTTPS as the PSGI server saw it (`psgi.url_scheme`). X-Forwarded-Proto counts only from `trusted_proxies`.
sub is_secure ($self)      { $self->{secure} || $self->{_lyn_psgi_secure} ? 1 : 0 }

sub header ($self, $name) {
    return $self->{headers}{ lc($name) };
}

sub content_type ($self) {
    return $self->{headers}{'content-type'} // '';
}

sub user ($self, @val) {
    $self->{user} = $val[0] if @val;    # user(undef) clears it, so arity matters
    return $self->{impersonated} // $self->{user};
}

# Studio impersonation (dev only): user() answers with this account for the whole request, whatever the session
# middleware sets. real_user() is who is signed in underneath.
sub impersonate ($self, $account) {
    $self->{impersonated} = $account;
    return $self;
}
sub is_impersonating ($self) { defined($self->{impersonated}) ? 1 : 0 }
sub real_user ($self)        { $self->{user} }

sub route_params ($self, @val) {
    $self->{route_params} = $val[0] if @val;
    return $self->{route_params};
}

sub query ($self, $key = undef) {
    $self->{_parsed_q} //= _parse_urlencoded($self->{query_string});
    return defined($key) ? $self->{_parsed_q}{$key} : $self->{_parsed_q};
}

sub json ($self) {
    return $self->{_parsed_json} if defined $self->{_parsed_json};
    return undef unless length($self->{raw_body});
    my $val = eval { $JSON_IN->decode($self->{raw_body}) };
    $self->{_parsed_json} = $val;
    return $val;
}

sub form ($self) {
    if ($self->content_type =~ m{\Amultipart/form-data}i) {
        $self->_parse_multipart unless $self->{_parsed_mp};
        return $self->{_parsed_form} // {};
    }
    $self->{_parsed_form} //= _parse_urlencoded($self->{raw_body}, $MAX_FIELDS);
    return $self->{_parsed_form};
}

sub files ($self) {
    $self->_parse_multipart if !$self->{_parsed_mp} && $self->content_type =~ m{\Amultipart/form-data}i;
    return $self->{_files};
}

sub file ($self, $field = 'file') {
    return $self->files->{$field};
}

sub param ($self, $key) {
    return $self->{route_params}{$key} if exists $self->{route_params}{$key};
    my $q = $self->query;
    return $q->{$key} if exists $q->{$key};
    if ($self->content_type =~ /json/i) {
        my $j = $self->json;
        return $j->{$key} if ref($j) eq 'HASH' && exists $j->{$key};
    }
    my $files = $self->files;
    return $files->{$key} if exists $files->{$key};
    my $f = $self->form;
    return $f->{$key} if exists $f->{$key};
    return undef;
}

sub _parse_multipart ($self) {
    $self->{_parsed_mp} = 1;
    $self->{_parsed_form} //= {};
    my $ct = $self->content_type;
    my ($boundary) = $ct =~ /boundary=(?:"([^"]+)"|([^\s;]+))/i;
    $boundary = $1 // $2;
    return unless defined $boundary && length($boundary);

    my $delim = "--$boundary";
    my @parts = split(/\Q$delim\E/, $self->{raw_body}, $MAX_FIELDS + 3);
    shift @parts; # preamble
    die Lyn::HttpError->new("Too many form fields (max $MAX_FIELDS)", status => 413)
        if @parts > $MAX_FIELDS + 1;

    for my $part (@parts) {
        last if $part =~ /\A--/;
        $part =~ s/\A\r?\n//;
        $part =~ s/\r?\n\z//;
        my ($hdr_block, $body) = split(/\r?\n\r?\n/, $part, 2);
        next unless defined $body;

        my %hdrs;
        for my $line (split(/\r?\n/, $hdr_block)) {
            if ($line =~ /\A([^:]+):\s*(.+)\z/) {
                $hdrs{ lc($1) } = $2;
            }
        }
        my $disp = $hdrs{'content-disposition'} // '';
        my ($field)    = $disp =~ /\bname="([^"]+)"/;
        my ($filename) = $disp =~ /\bfilename="([^"]*)"/;
        next unless defined $field;

        if (defined $filename) {
            $self->{_files}{$field} = Lyn::Http::UploadedFile->new(
                field        => $field,
                filename     => $filename,
                content_type => $hdrs{'content-type'} // 'application/octet-stream',
                bytes        => $body,
            );
        } else {
            $self->{_parsed_form}{$field} = $body;
        }
    }
}

sub _parse_urlencoded ($str, $max = undef) {
    my %out;
    return \%out unless defined($str) && length($str);
    my @pairs = defined($max) ? split(/&/, $str, $max + 1) : split(/&/, $str);
    die Lyn::HttpError->new("Too many form fields (max $max)", status => 413)
        if defined($max) && @pairs > $max;
    for my $pair (@pairs) {
        my ($k, $v) = split /=/, $pair, 2;
        next unless defined $k && length($k);
        $out{ _uri_decode($k) } = defined($v) ? _uri_decode($v) : '';
    }
    return \%out;
}

sub _uri_decode ($s) {
    $s =~ tr/+/ /;
    $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;
    return $s;
}

1;
