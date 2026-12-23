package Lyn::Http::Request;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Encode ();
use Socket ();
use Lyn::Errors;
use Lyn::Json;
use Lyn::Http::UploadedFile;
use Lyn::Http::LocalVisitor;

# Request JSON: nesting is bounded so a deeply nested body can't exhaust the stack or CPU
our $MAX_JSON_DEPTH = 64;
# Form/multipart bodies: at most this many fields (and file parts) per request
our $MAX_FIELDS = 1000;

sub new ($class, %opts) {
    my $headers = {};
    for my $k (sort keys %{ $opts{headers} // {} }) {
        # (one sent twice, as a list or under two spellings, keeps every value)
        my @values = grep { defined } ref($opts{headers}{$k}) eq 'ARRAY' ? @{ $opts{headers}{$k} } : $opts{headers}{$k};
        $headers->{ lc($k) } = join(lc($k) eq 'cookie' ? '; ' : ', ', grep { defined } $headers->{ lc($k) }, @values) if @values;
    }
    return bless {
        method       => uc($opts{method} // 'GET'),
        path         => $opts{path} // '/',
        query_string => $opts{query_string} // '',
        headers      => $headers,
        # [name, value] of headers a server keeps out of `headers`: names with _, the same as with - in an environment
        other_headers => $opts{other_headers} // [],
        raw_body     => $opts{body} // '',
        # (who made no address known is nobody Lyn knows, least of all the developer)
        remote_addr  => $opts{remote_addr} // '',
        peer_addr    => $opts{peer_addr},
        user         => $opts{user},
        route_params => $opts{route_params} // {},
        body_too_large => $opts{body_too_large} ? 1 : 0,
        body_cut_short => $opts{body_cut_short} ? 1 : 0,
        secure       => $opts{secure} ? 1 : 0,
        concurrent   => $opts{concurrent} ? 1 : 0,
        _parsed_q    => undef,
        _q_lists     => undef,
        _parsed_json => undef,
        _json_done   => 0,
        _parsed_form => undef,
        _form_lists  => undef,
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
    my $cut_short = 0;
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
                $cut_short = $rem > 0 ? 1 : 0; # (the visitor went away in the middle)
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
        other_headers => $env->{'lyn.other_headers'},
        body         => $body,
        remote_addr  => $env->{REMOTE_ADDR}    // '',
        user         => $env->{'lyn.user'},
        body_too_large => $too_large,
        body_cut_short => $cut_short,
        secure       => (lc($env->{'psgi.url_scheme'} // '') eq 'https') ? 1 : 0,
        concurrent   => $env->{'psgi.multiprocess'} || $env->{'psgi.multithread'} ? 1 : 0,
    );
}

sub method ($self)       { $self->{method} }
sub path ($self)         { $self->{path} }
sub query_string ($self) { $self->{query_string} }
sub raw_body ($self)     { $self->{raw_body} }
sub remote_addr ($self)  { $self->{remote_addr} }
# The address that opened the connection: remote_addr() unless a trusted proxy named the client (here, or in the
# framework around Lyn, which then says who connected with `peer_addr`)
sub peer_addr ($self)    { $self->{peer_addr} // $self->{remote_addr} }
sub headers ($self)      { $self->{headers} }
sub other_headers ($self) { $self->{other_headers} }
sub body_too_large ($self) { $self->{body_too_large} }
# Less of the body came than its Content-Length says: the app never sees such a request
sub body_cut_short ($self) { $self->{body_cut_short} }

# True when a header says that a reverse proxy or tunnel relays the request for somebody elsewhere (see
# Lyn::Http::LocalVisitor). Anyone can send such headers, so they may only ever take access away.
sub is_proxied ($self) { defined(Lyn::Http::LocalVisitor->remote_header($self)) ? 1 : 0 }

# `trusted_proxies` (addresses or CIDR ranges): when the peer is one of them, the client is the last
# X-Forwarded-For address that is not a trusted proxy itself, and X-Forwarded-Proto gives the scheme. The entries
# left of it were sent by the client and prove nothing.
sub trust_proxies ($self, $ranges) {
    return $self unless ref($ranges) eq 'ARRAY' && @$ranges && _in_ranges($self->{remote_addr}, $ranges);
    $self->{peer_addr} //= $self->{remote_addr};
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
    my $raw = Lyn::Http::LocalVisitor->address($ip =~ s/:.*\K%[^%]*\z//sr);    # (fe80::1%en0: which network card doesn't matter here)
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

# Whether the server answers other requests while this one is handled (it has several processes or threads)
sub is_concurrent ($self) { return $self->{concurrent} ? 1 : 0 }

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

# Query string, form and multipart text arrive as UTF-8 and are decoded to characters, as JSON bodies are (a
# malformed sequence becomes U+FFFD, as the browser's URLSearchParams reads it). With a repeated key
# (`?tag=a&tag=b`), query('tag') is the last value and query_all('tag') all of them.
sub query ($self, $key = undef) {
    $self->_parse_query unless $self->{_parsed_q};
    return defined($key) ? $self->{_parsed_q}{$key} : $self->{_parsed_q};
}

sub query_all ($self, $key) {
    $self->_parse_query unless $self->{_parsed_q};
    return @{ $self->{_q_lists}{$key} // [] };
}

sub _parse_query ($self) {
    my %lists;
    $self->{_parsed_q} = _parse_urlencoded($self->{query_string}, undef, \%lists);
    $self->{_q_lists}  = \%lists;
    return;
}

# The JSON body as data; undef when there is no body. A body that is not JSON, or nests deeper than
# $MAX_JSON_DEPTH, dies with a Lyn::HttpError (400 "Invalid JSON body"), and one over max_json_body with a 413, so
# a handler never runs on a request it can't read.
sub json ($self) {
    return $self->{_parsed_json} if $self->{_json_done};
    return undef unless length($self->{raw_body});
    # (Lyn::Http::App sets max_json from max_json_body: JSON::PP decodes about a megabyte per CPU-second)
    die Lyn::HttpError->new("JSON body too large (max $self->{max_json} bytes)", status => 413)
        if $self->{max_json} && length($self->{raw_body}) > $self->{max_json};
    my $val = eval { Lyn::Json->decode_request($self->{raw_body}, $MAX_JSON_DEPTH) };
    if (my $err = $@) {
        my $why = $err =~ /nesting/ ? " (nested deeper than $MAX_JSON_DEPTH levels)" : '';
        die Lyn::HttpError->new("Invalid JSON body$why", status => 400);
    }
    $self->{_json_done}   = 1;
    $self->{_parsed_json} = $val;
    return $val;
}

sub form ($self) {
    if ($self->content_type =~ m{\Amultipart/form-data}i) {
        $self->_parse_multipart unless $self->{_parsed_mp};
        return $self->{_parsed_form} // {};
    }
    $self->{_parsed_form} //= _parse_urlencoded($self->{raw_body}, $MAX_FIELDS, $self->{_form_lists} = {});
    return $self->{_parsed_form};
}

# Every value of a repeated form field (`<select multiple>`, checkboxes with one name)
sub param_all ($self, $key) {
    $self->form;
    return @{ ($self->{_form_lists} // {})->{$key} // [] };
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

        $field = _utf8($field);
        if (defined $filename) {
            $self->{_files}{$field} = Lyn::Http::UploadedFile->new(
                field        => $field,
                filename     => _utf8($filename),
                content_type => $hdrs{'content-type'} // 'application/octet-stream',
                bytes        => $body,
            );
        } else {
            my $v = _utf8($body);
            $self->{_parsed_form}{$field} = $v;
            push @{ $self->{_form_lists}{$field} }, $v;
        }
    }
}

sub _parse_urlencoded ($str, $max = undef, $lists = undef) {
    my %out;
    return \%out unless defined($str) && length($str);
    my @pairs = defined($max) ? split(/&/, $str, $max + 1) : split(/&/, $str);
    die Lyn::HttpError->new("Too many form fields (max $max)", status => 413)
        if defined($max) && @pairs > $max;
    for my $pair (@pairs) {
        my ($k, $v) = split /=/, $pair, 2;
        next unless defined $k && length($k);
        my ($dk, $dv) = (_uri_decode($k), defined($v) ? _uri_decode($v) : '');
        $out{$dk} = $dv;
        push @{ $lists->{$dk} }, $dv if $lists;
    }
    return \%out;
}

sub _uri_decode ($s) {
    $s =~ tr/+/ /;
    $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;
    return _utf8($s);
}

# UTF-8 bytes to characters; a malformed sequence becomes U+FFFD (as browsers decode URLs and forms)
sub _utf8 ($bytes) {
    return $bytes unless defined($bytes) && $bytes =~ /[\x80-\xff]/;
    return $bytes if utf8::is_utf8($bytes);
    return Encode::decode('UTF-8', $bytes, Encode::FB_DEFAULT());
}

1;
