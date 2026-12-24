package Lyn::Http::DevServer;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use IO::Handle ();
use IO::Socket::INET;
use Errno ();
use Socket ();
use Time::HiRes qw(time);

use Lyn::Errors;
use Lyn::Http::Response ();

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
    414 => 'URI Too Long',
    419 => 'Page Expired',
    431 => 'Request Header Fields Too Large',
    422 => 'Unprocessable Entity',
    429 => 'Too Many Requests',
    500 => 'Internal Server Error',
    501 => 'Not Implemented',
);

sub new ($class, %opts) {
    return bless {
        app   => $opts{app}  // die("DevServer requires app => \$psgi_or_lyn_app"),
        host  => $opts{host} // '127.0.0.1',
        port  => defined($opts{port}) ? int($opts{port}) : 8080,
        quiet => $opts{quiet} ? 1 : 0,
        # The developer's pages this app has, to name at the start
        tools => $opts{tools} // [qw(studio admin)],
        note  => $opts{note},    # what to print first, once the port is taken
        sock  => undef,
        # Request limits: one slow or huge client must not pin the single-threaded dev server. `timeout` is for a
        # whole request to arrive, and for the client to take each next part of the answer.
        max_body    => $opts{max_body}    // 10 * 1024 * 1024,
        max_headers => $opts{max_headers} // 100,
        max_line    => $opts{max_line}    // 8192,
        timeout     => $opts{timeout}     // 30,
        max_connections => $opts{max_connections} // 100,
    }, $class;
}

sub listen ($self) {
    die $self->_in_use if $self->{port} && _answers($self->{host}, $self->{port});
    my $sock = IO::Socket::INET->new(
        LocalHost => $self->{host},
        LocalPort => $self->{port},
        Proto     => 'tcp',
        Listen    => 64,
        ReuseAddr => 1,
    ) or die $!{EADDRINUSE} ? $self->_in_use : "Cannot bind $self->{host}:$self->{port}: $!\n";
    $self->{sock} = $sock;
    $self->{port} = $sock->sockport;
    return $self;
}

sub _in_use ($self) {
    my $next = $self->{port} < 65_535 ? $self->{port} + 1 : 8081;
    return "Port $self->{port} is already in use on $self->{host}, perhaps by another `lynp serve`. Stop that program, or choose another port: --port $next\n";
}

# Whether a program listens there already. (Two can share a port when one of them has it for every address: a browser
# would get to the wrong one.)
sub _answers ($host, $port) {
    my $at = $host eq '0.0.0.0' ? '127.0.0.1' : $host;
    my $sock = IO::Socket::INET->new(PeerHost => $at, PeerPort => $port, Proto => 'tcp', Timeout => 1);
    return $sock && $sock->connected ? 1 : 0;    # (with a Timeout, macOS gives a socket for a refused connection too)
}

sub port ($self) { $self->{port} }
sub host ($self) { $self->{host} }
sub sock ($self) { $self->{sock} }

sub run ($self, %opts) {
    $self->listen unless $self->{sock};
    my $psgi = ref($self->{app}) eq 'CODE' ? $self->{app} : $self->{app}->to_psgi;

    if (!$self->{quiet}) {
        print $self->{note} // '';
        print "Lyn Perl dev server listening on http://$self->{host}:$self->{port}\n";
        # Both are for this computer: with --host 0.0.0.0 (a phone on the network), open them at localhost
        my $here = $self->{host} eq '0.0.0.0' ? 'localhost' : $self->{host};
        my %tool = map { $_ => 1 } @{ $self->{tools} };
        print "Lyn Studio available at        http://$here:$self->{port}/_lyn/studio\n" if $tool{studio};
        print "Lyn Admin UI:                  http://$here:$self->{port}/_lyn/admin\n"  if $tool{admin};
        STDOUT->flush;    # (into a file or a pipe it would wait there until the server stops)
    }

    my $max_reqs = $opts{max_requests} // 0;
    my $handled  = 0;
    local $SIG{PIPE} = 'IGNORE';    # a client that hangs up early must not end the server

    # One request is handled at a time, but slow clients only wait for themselves: requests are collected and answers
    # sent as each connection is ready. fileno => { sock, in, out, since, peer }
    my %conns;
    my $lfd = fileno $self->{sock};
    $self->{sock}->blocking(0);
    while (!$max_reqs || $handled < $max_reqs) {
        my ($want_r, $want_w) = ('', '');
        vec($want_r, $lfd, 1) = 1 unless $max_reqs && $handled + keys(%conns) >= $max_reqs;
        for my $fd (keys %conns) {
            if (defined $conns{$fd}{out}) { vec($want_w, $fd, 1) = 1 }
            else                          { vec($want_r, $fd, 1) = 1 }
        }
        my $n = select(my $can_r = $want_r, my $can_w = $want_w, undef, %conns ? 1 : undef);
        next if $n < 0 && $!{EINTR};
        my $now = time();

        if ($n > 0 && vec($can_r, $lfd, 1) && (my $client = $self->{sock}->accept)) {
            if (keys(%conns) >= $self->{max_connections}) {    # the one waiting longest makes room
                my ($oldest) = sort { $conns{$a}{since} <=> $conns{$b}{since} } keys %conns;
                delete $conns{$oldest};
                $handled++;
            }
            binmode($client, ':raw');
            $client->blocking(0);
            $conns{ fileno $client } = { sock => $client, in => '', since => $now, peer => $client->peerhost };
        }
        for my $fd (keys %conns) {
            my $c = $conns{$fd};
            # (a large upload gets longer: a second per 50 kB)
            my $more = defined($c->{out}) ? 0 : (($c->{env} // {})->{CONTENT_LENGTH} || 0) / 50_000;
            my $done = $now - $c->{since} > $self->{timeout} + $more;
            if ($n > 0 && !defined($c->{out}) && vec($can_r, $fd, 1)) {
                my $got = sysread($c->{sock}, $c->{in}, 65_536, length $c->{in});
                if ($got) {
                    my $res = $self->_answer($c, $psgi);
                    @$c{qw(out since)} = ($res, time()) if defined $res;
                    $done = 0 if defined $res;
                } elsif (defined($got) || !($!{EAGAIN} || $!{EINTR})) {
                    $done = 1;
                }
            } elsif ($n > 0 && defined($c->{out}) && vec($can_w, $fd, 1)) {
                my $put = syswrite($c->{sock}, $c->{out}, 262_144);
                if ($put) {
                    substr($c->{out}, 0, $put, '');
                    $c->{since} = $now;
                    $done = !length $c->{out};
                } elsif (!defined($put) && !($!{EAGAIN} || $!{EINTR})) {
                    $done = 1;
                }
            }
            next unless $done;
            delete $conns{$fd};    # closes it
            $handled++;
        }
    }
    $self->{sock}->blocking(1);
    return $handled;
}

# One request on a connected socket, start to end (blocking)
sub handle_client ($self, $client, $psgi) {
    binmode($client, ':raw');
    local $SIG{PIPE} = 'IGNORE';
    my $c   = { sock => $client, in => '', peer => eval { $client->peerhost } };
    my $end = time() + $self->{timeout};
    my $out;
    while (!defined $out) {
        my $left = $end - time();
        vec(my $r = '', fileno $client, 1) = 1;
        return if $left <= 0 || select($r, undef, undef, $left) <= 0;
        return unless sysread($client, $c->{in}, 65_536, length $c->{in});
        $out = $self->_answer($c, $psgi);
    }
    print $client $out;
    return;
}

sub _simple_response ($status) {
    my $body = "$status $STATUS_TEXT{$status}\n";
    return "HTTP/1.1 $status $STATUS_TEXT{$status}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: "
        . length($body) . "\r\nConnection: close\r\n\r\n$body";
}

# The bytes to send for the request collected in $c->{in}, or undef while it is incomplete
sub _answer ($self, $c, $psgi) {
    if (!$c->{env}) {
        my $bad = $self->_parse_head($c);
        return _simple_response($bad) if $bad;
        return undef unless $c->{env};
    }
    my $len = $c->{env}{CONTENT_LENGTH} || 0;
    return undef if length($c->{in}) < $len;
    my $body = substr($c->{in}, 0, $len);
    $c->{in} = '';
    open my $in_fh, '<:raw', \$body;
    $c->{env}{'psgi.input'} = $in_fh;
    return $self->_run_app($c->{env}, $psgi);
}

# Moves the request line and headers from $c->{in} into $c->{env}. Returns a status to refuse the request with.
# Anything two parsers could read differently is refused rather than repaired: a bare CR or LF, a NUL, a folded or
# malformed header line, a second Host or Content-Length.
sub _parse_head ($self, $c) {
    my $end  = index($c->{in}, "\r\n\r\n");
    my $head = $end < 0 ? $c->{in} : substr($c->{in}, 0, $end);
    $head =~ s/\r\z// if $end < 0;    # its LF may still be on the way
    return 400 if $head =~ /[^\r]\n|\A\n|\r(?!\n)|\0/;
    my ($line, @lines) = split /\r\n/, $head;
    return 414 if length($line // '') > $self->{max_line};
    return 431 if @lines > $self->{max_headers} || grep { length > $self->{max_line} } @lines;
    return 0 if $end < 0;    # incomplete, within the limits

    return 400 unless ($line // '') =~ m{\A([A-Z]+) (\S+) HTTP/(1\.[01])\z};
    my ($method, $target, $http_ver) = ($1, $2, $3);
    $target =~ s{\Ahttps?://[^/?#]*}{}i;    # (the absolute form proxies use)
    my ($path, $qs) = split(/\?/, $target, 2);
    $path = '/' if !length($path // '') && $target ne '';
    return 400 unless $target eq '' || $path =~ m{\A(?:/|\*\z)};
    $path = '/' unless length($path // '');
    (my $decoded = $path) =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;    # PSGI: PATH_INFO is decoded, once

    my %env = (
        REQUEST_METHOD    => $method,
        REQUEST_URI       => $target,
        SCRIPT_NAME       => '',
        PATH_INFO         => $decoded,
        QUERY_STRING      => $qs // '',
        SERVER_NAME       => $self->{host},
        SERVER_PORT       => $self->{port},
        SERVER_PROTOCOL   => "HTTP/$http_ver",
        REMOTE_ADDR       => $c->{peer} // '',    # (a connection that is gone already has none)
        'psgi.version'    => [ 1, 1 ],
        'psgi.url_scheme' => 'http',
        'psgi.errors'     => \*STDERR,
    );
    for my $l (@lines) {
        return 400 unless $l =~ /\A([!#\$%&'*+.^_`|~0-9A-Za-z-]+):[ \t]*([^\x00-\x08\x0a-\x1f\x7f]*?)[ \t]*\z/;
        my ($k, $v) = (lc($1), $2);
        # Chunked bodies are not supported by this dev server: refuse rather than mis-frame
        return 501 if $k eq 'transfer-encoding';
        # (a name with _ would look the same as the one with - in the environment: kept apart, for LocalVisitor)
        if ($k =~ /_/) {
            push @{ $env{'lyn.other_headers'} }, [ $k, $v ];
            next;
        }
        my $ek = $k eq 'content-type' || $k eq 'content-length' ? uc($k) : 'HTTP_' . uc($k);
        $ek =~ tr/-/_/;
        if ($k eq 'content-length') {
            return 400 if exists $env{$ek} || $v !~ /\A\d{1,15}\z/;
            $v = int($v);
        }
        return 400 if $k eq 'host' && exists $env{$ek};
        $env{$ek} = exists $env{$ek} ? join($k eq 'cookie' ? '; ' : ', ', $env{$ek}, $v) : $v;
    }
    return 413 if ($env{CONTENT_LENGTH} || 0) > $self->{max_body};
    $c->{env} = \%env;
    substr($c->{in}, 0, $end + 4, '');
    return 0;
}

sub _run_app ($self, $env, $psgi) {
    my $res = eval { $psgi->($env) };
    if (my $e = $@) {
        warn '[lyn dev-server] ' . Lyn::Errors::log_line($e) . "\n";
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
        $v = Lyn::Http::Response->header_bytes($k, $v);
        $has_conn = 1 if lc($k) eq 'connection';
        $out .= "$k: $v\r\n";
    }
    $out .= "Connection: close\r\n" unless $has_conn;
    $out .= "\r\n";
    if (ref($body_ref) eq 'ARRAY' && $env->{REQUEST_METHOD} ne 'HEAD') {
        $out .= join '', grep { defined } @$body_ref;
    }
    return $out;
}

1;
