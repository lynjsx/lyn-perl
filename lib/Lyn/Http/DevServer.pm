package Lyn::Http::DevServer;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use IO::Socket::INET;
use Socket ();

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
    408 => 'Request Timeout',
    413 => 'Payload Too Large',
    419 => 'Page Expired',
    431 => 'Request Header Fields Too Large',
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
        # Request limits: one slow or huge client must not pin the single-threaded dev server
        max_body    => $opts{max_body}    // 10 * 1024 * 1024,
        max_headers => $opts{max_headers} // 100,
        max_line    => $opts{max_line}    // 8192,
        timeout     => $opts{timeout}     // 30,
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
        print "Lyn Admin UI:                  http://$self->{host}:$self->{port}/_lyn/admin\n";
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

sub _read_line ($self, $client) {
    my $line = '';
    while (length($line) <= $self->{max_line}) {
        my $n = sysread($client, my $c, 1);
        return undef unless $n;
        $line .= $c;
        return $line if $c eq "\n";
    }
    die "line too long\n";
}

sub _simple_response ($client, $status, $reason) {
    my $body = "$status $reason\n";
    print $client "HTTP/1.1 $status $reason\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: "
        . length($body) . "\r\nConnection: close\r\n\r\n$body";
}

sub handle_client ($self, $client, $psgi) {
    binmode($client, ':raw');
    my $tv = pack('l!l!', $self->{timeout}, 0);
    setsockopt($client, Socket::SOL_SOCKET(), Socket::SO_RCVTIMEO(), $tv);
    setsockopt($client, Socket::SOL_SOCKET(), Socket::SO_SNDTIMEO(), $tv);

    my $req_line = eval { $self->_read_line($client) };
    if ($@) { _simple_response($client, 414, 'URI Too Long'); return; }
    return unless defined $req_line;
    $req_line =~ s/\r?\n\z//;
    unless ($req_line =~ /\A([A-Z]+)\s+(\S+)\s+HTTP\/(\d+\.\d+)\z/) {
        _simple_response($client, 400, 'Bad Request');
        return;
    }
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
    my $header_count = 0;
    while (1) {
        my $line = eval { $self->_read_line($client) };
        if ($@ || ++$header_count > $self->{max_headers}) {
            _simple_response($client, 431, 'Request Header Fields Too Large');
            return;
        }
        last unless defined $line;
        $line =~ s/\r?\n\z//;
        last if $line eq '';
        if ($line =~ /\A([!#\$%&'*+.^_`|~0-9A-Za-z-]+):\s*(.*)\z/) {
            my ($k, $v) = ($1, $2);
            my $lk = lc($k);
            if ($lk eq 'content-type') {
                $env{CONTENT_TYPE} = $v;
            } elsif ($lk eq 'content-length') {
                unless ($v =~ /\A\s*(\d{1,15})\s*\z/) {
                    _simple_response($client, 400, 'Bad Request');
                    return;
                }
                $env{CONTENT_LENGTH} = int($1);
                $content_length = int($1);
            } elsif ($lk eq 'transfer-encoding') {
                # Chunked bodies are not supported by this dev server: refuse rather than mis-frame
                _simple_response($client, 501, 'Not Implemented');
                return;
            } else {
                my $ek = 'HTTP_' . uc($k);
                $ek =~ tr/-/_/;
                $env{$ek} = $v;
            }
        }
    }

    if ($content_length > $self->{max_body}) {
        _simple_response($client, 413, 'Payload Too Large');
        return;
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
    if (my $e = $@) {
        warn "[lyn dev-server] $e";
        my $err = "Internal Server Error\n";
        $res = [ 500, [ 'Content-Type' => 'text/plain', 'Content-Length' => length($err) ], [ $err ] ];
    }

    my ($status, $hdrs, $body_ref) = @$res;
    my $reason = $STATUS_TEXT{$status} // 'OK';
    my $out = "HTTP/1.1 $status $reason\r\n";
    my $has_conn = 0;
    for (my $i = 0; $i < @$hdrs; $i += 2) {
        my ($k, $v) = ($hdrs->[$i], $hdrs->[$i + 1] // '');
        next unless defined($k) && $k =~ /\A[!#\$%&'*+.^_`|~0-9A-Za-z-]+\z/;
        $v =~ tr/\r\n\0//d;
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
