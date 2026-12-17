package Lyn::Http::Request;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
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
sub headers ($self)      { $self->{headers} }
sub body_too_large ($self) { $self->{body_too_large} }
# HTTPS as the PSGI server saw it (`psgi.url_scheme`). X-Forwarded-Proto is not trusted here: put Plack's
# ReverseProxy middleware (or your server's equivalent) in front to set the scheme from a trusted proxy.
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
