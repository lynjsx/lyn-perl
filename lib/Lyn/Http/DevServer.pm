package Lyn::Http::DevServer;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use IO::Socket::INET;

my %STATUS_TEXT = (
    200 => 'OK',
    201 => 'Created',
    204 => 'No Content',
    301 => 'Moved Permanently',
    302 => 'Found',
    304 => 'Not Modified',
    400 => 'Bad Request',
    401 => 'Unauthorized',
    403 => 'Forbidden',
    404 => 'Not Found',
    405 => 'Method Not Allowed',
    422 => 'Unprocessable Entity',
    429 => 'Too Many Requests',
    500 => 'Internal Server Error',
);

sub new ($class, %opts) {
    return bless {
        app   => $opts{app}  // die("DevServer requires app => \$psgi_or_lyn_app"),
        host  => $opts{host} // '127.0.0.1',
        port  => defined($opts{port}) ? int($opts{port}) : 8083,
        quiet => $opts{quiet} ? 1 : 0,
        sock  => undef,
    }, $class;
}

sub listen ($self) {
    my $sock = IO::Socket::INET->new(
        LocalHost => $self->{host},
        LocalPort => $self->{port},
        Proto     => 'tcp',
        Listen    => 64,
        ReuseAddr => 1,
    ) or die "Cannot bind $self->{host}:$self->{port}: $!";
    $self->{sock} = $sock;
    $self->{port} = $sock->sockport;
    return $self;
}

sub port ($self) { $self->{port} }
sub host ($self) { $self->{host} }
sub sock ($self) { $self->{sock} }

sub run ($self, %opts) {
    $self->listen unless $self->{sock};
    my $psgi = ref($self->{app}) eq 'CODE' ? $self->{app} : $self->{app}->to_psgi;

    if (!$self->{quiet}) {
        print "Lyn Perl dev server listening on http://$self->{host}:$self->{port}\n";
        print "Lyn Studio available at        http://$self->{host}:$self->{port}/_lyn/studio\n";
    }

    my $max_reqs = $opts{max_requests} // 0;
    my $handled  = 0;

    while (my $client = $self->{sock}->accept) {
        $self->handle_client($client, $psgi);
        close $client;
        $handled++;
        last if $max_reqs && $handled >= $max_reqs;
    }
    return $handled;
}

sub handle_client ($self, $client, $psgi) {
    binmode($client, ':raw');
    my $req_line = <$client>;
    return unless defined $req_line;
    $req_line =~ s/\r?\n\z//;
    return unless $req_line =~ /\A([A-Z]+)\s+(\S+)\s+HTTP\/(\d+\.\d+)\z/;
    my ($method, $target, $http_ver) = ($1, $2, $3);

    my ($path, $qs) = split(/\?/, $target, 2);
    $qs //= '';

    my %env = (
        REQUEST_METHOD  => $method,
        PATH_INFO       => $path,
        QUERY_STRING    => $qs,
        SERVER_NAME     => $self->{host},
        SERVER_PORT     => $self->{port},
        SERVER_PROTOCOL => "HTTP/$http_ver",
        REMOTE_ADDR     => $client->peerhost // '127.0.0.1',
        'psgi.version'  => [ 1, 1 ],
        'psgi.url_scheme' => 'http',
        'psgi.errors'   => \*STDERR,
    );

    my $content_length = 0;
    while (my $line = <$client>) {
        $line =~ s/\r?\n\z//;
        last if $line eq '';
        if ($line =~ /\A([^:]+):\s*(.*)\z/) {
            my ($k, $v) = ($1, $2);
            my $lk = lc($k);
            if ($lk eq 'content-type') {
                $env{CONTENT_TYPE} = $v;
            } elsif ($lk eq 'content-length') {
                $env{CONTENT_LENGTH} = int($v);
                $content_length = int($v);
            } else {
                my $ek = 'HTTP_' . uc($k);
                $ek =~ tr/-/_/;
                $env{$ek} = $v;
            }
        }
    }

    my $body = '';
    if ($content_length > 0) {
        my $rem = $content_length;
        while ($rem > 0) {
            my $chunk = '';
            my $n = read($client, $chunk, $rem);
            last unless defined($n) && $n > 0;
            $body .= $chunk;
            $rem -= $n;
        }
    }

    open my $in_fh, '<:raw', \$body;
    $env{'psgi.input'} = $in_fh;

    my $res = eval { $psgi->(\%env) };
    if ($@) {
        my $err = "$@";
        $res = [ 500, [ 'Content-Type' => 'text/plain', 'Content-Length' => length($err) ], [ $err ] ];
    }

    my ($status, $hdrs, $body_ref) = @$res;
    my $reason = $STATUS_TEXT{$status} // 'OK';
    my $out = "HTTP/1.1 $status $reason\r\n";
    my $has_conn = 0;
    for (my $i = 0; $i < @$hdrs; $i += 2) {
        my ($k, $v) = ($hdrs->[$i], $hdrs->[$i + 1]);
        $has_conn = 1 if lc($k) eq 'connection';
        $out .= "$k: $v\r\n";
    }
    $out .= "Connection: close\r\n" unless $has_conn;
    $out .= "\r\n";

    print $client $out;
    if (ref($body_ref) eq 'ARRAY') {
        for my $chunk (@$body_ref) {
            print $client $chunk if defined $chunk;
        }
    }
}

1;
