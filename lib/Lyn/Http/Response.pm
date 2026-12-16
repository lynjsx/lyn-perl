package Lyn::Http::Response;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();

my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1)->convert_blessed(1);

# Header names must be RFC 7230 tokens; values lose CR/LF/NUL so user-derived values (redirect targets,
# `Page->header`) can never split the response or inject extra headers.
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
    my $headers = _clean_headers($opts{headers});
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

# True for a same-site target: a path (`/x`, `x`, `?q`, `#h`), never `scheme:`, `//host` or `/\\host`. Browsers drop
# tabs and newlines anywhere in a URL and leading control characters and spaces, so the check does too.
sub is_local_url ($class, $url) {
    return 0 unless defined $url;
    my $probe = "$url";
    $probe =~ tr/\t\r\n//d;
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
    my $clean = _clean_headers({ $name => $value });
    $self->{headers}{$_} = $clean->{$_} for keys %$clean;
    return $self;
}

sub to_psgi ($self) {
    $self->{headers} = _clean_headers($self->{headers});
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
