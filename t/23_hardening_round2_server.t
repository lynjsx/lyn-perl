use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use IO::Socket::INET;
use JSON::PP qw(decode_json encode_json);
use Socket ();
use Time::HiRes qw(time sleep);

use Lyn::Http::DevServer;

# Second hardening round, H-37: the built-in HTTP server. Each subtest failed on v0.7.0.

$SIG{PIPE} = 'IGNORE';    # (here; the servers get the default back)
my @PIDS;
END { local $?; kill 9, @PIDS if @PIDS }

# Answers with what the app was given; /big with 20 MB
my $ECHO = sub ($env) {
    my $big = $env->{PATH_INFO} eq '/big';
    my $in = $env->{'psgi.input'};
    my $body = $in ? do { local $/; <$in> } : '';
    my $out = $big ? 'x' x 20_000_000
        : encode_json({ body => $body, map { $_ => $env->{$_} } grep { /\A(?:HTTP_|PATH|QUERY|REMOTE|REQUEST|CONTENT)/ } keys %$env });
    return [ 200, [ 'Content-Type' => 'application/json', 'Content-Length' => length $out ], [$out] ];
};

sub server (%opts) {
    my $srv = Lyn::Http::DevServer->new(app => $ECHO, port => 0, quiet => 1, %opts)->listen;
    my $pid = fork // die $!;
    if (!$pid) { @PIDS = (); $SIG{PIPE} = 'DEFAULT'; $srv->run; require POSIX; POSIX::_exit(0) }
    push @PIDS, $pid;
    my $port = $srv->port;
    close $srv->sock;
    return ($port, $pid);
}

sub dial ($port) { IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Timeout => 3) // die "connect: $!" }

# The whole answer, or '' when none arrives within $wait seconds
sub answer ($sock, $wait = 3) {
    my ($buf, $end) = ('', time + $wait);
    while ((my $left = $end - time) > 0) {
        vec(my $r = '', fileno $sock, 1) = 1;
        last unless select($r, undef, undef, $left) > 0;
        last unless sysread $sock, $buf, 65_536, length $buf;
    }
    return $buf;
}

sub ask ($port, $raw, $wait = 3) { my $s = dial($port); syswrite $s, $raw; return answer($s, $wait) }
sub status ($res) { $res =~ m{\AHTTP/1\.1 (\d+)} ? $1 : 'none' }
sub echoed ($res) { decode_json((split /\r\n\r\n/, $res, 2)[1] // '{}') }
# A subtest that reports a die as a failure, so the rest of the file still runs
sub check ($name, $cb) { subtest $name => sub { eval { $cb->(); 1 } or fail("died: $@") } }
my $GET = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";

check 'H-37 a client that hangs up mid-answer does not end the server' => sub {
    my ($port, $pid) = server();
    my $c = dial($port);
    syswrite $c, "GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n";
    sleep 0.2;
    close $c;
    sleep 0.3;
    is(waitpid($pid, 1), 0, 'the server is still running');
    my $next = eval { ask($port, $GET) } // '';
    is(status($next), 200, 'and answers');
};

check 'H-37 slow clients only keep themselves waiting' => sub {
    my ($port) = server(timeout => 1);
    my $idle = dial($port);
    my $half = dial($port);
    syswrite $half, "POST / HTTP/1.1\r\nContent-Length: 10\r\n\r\nab";
    my $deaf = dial($port);
    setsockopt $deaf, Socket::SOL_SOCKET(), Socket::SO_RCVBUF(), 4096;
    syswrite $deaf, "GET /big HTTP/1.1\r\n\r\n";
    sleep 0.1;
    my $t0 = time;
    is(status(ask($port, $GET, 0.8)), 200, 'answered while one client is silent, one half done, and one not reading');
    cmp_ok(time - $t0, '<', 0.7, 'without waiting for them');

    my $drip = dial($port);
    syswrite $drip, 'GET / HTTP/1.1';
    $t0 = time;
    my $cut = 0;
    while (time - $t0 < 4) {
        sleep 0.2;
        if (!defined syswrite $drip, 'x') { $cut = 1; last }
    }
    ok($cut, 'a request sent byte by byte is cut off after the timeout');
};

check 'H-37 the number of open connections is limited' => sub {
    my ($port) = server(max_connections => 5);
    my @open = map { my $s = dial($port); sleep 0.02; $s } 1 .. 20;
    sleep 0.2;
    my $closed = grep { my $s = $_; vec(my $r = '', fileno $s, 1) = 1; select($r, undef, undef, 0) > 0 } @open;
    is($closed, 15, 'the oldest silent ones are closed');
    is(status(ask($port, $GET, 1)), 200, 'a new client still gets in');
};

check 'H-37 ambiguous requests are refused' => sub {
    my ($port) = server(timeout => 1);
    my $st = sub ($raw) { status(ask($port, $raw, 1.5)) };
    is($st->("POST / HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 30\r\n\r\nabc"), 400, 'two Content-Length headers');
    is($st->("POST / HTTP/1.1\r\nContent-Length : 3\r\n\r\nabc"), 400, 'a space before the colon');
    is($st->("POST / HTTP/1.1\r\nContent-Length: +3\r\n\r\nabc"), 400, 'a signed length');
    is($st->("GET / HTTP/1.1\r\nHost: localhost\r\nHost: evil.example\r\n\r\n"), 400, 'two Host headers');
    is($st->("GET / HTTP/1.1\r\nX-A: 1\r\n folded: 2\r\n\r\n"), 400, 'a folded header');
    is($st->("GET / HTTP/1.1\r\nX-A: 1\nX-B: 2\r\n\r\n"), 400, 'a bare LF');
    is($st->("GET / HTTP/1.1\r\nX-A: 1\rX-B: 2\r\n\r\n"), 400, 'a bare CR');
    is($st->("GET / HTTP/1.1\r\nX-A: 1\0\r\n\r\n"), 400, 'a NUL');
    is($st->("GET foo HTTP/1.1\r\n\r\n"), 400, 'a target that is no path');
    is($st->("POST / HTTP/1.1\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\nabc"), 501, 'chunked, with or without a length');
};

check 'H-37 repeated headers, header names with _ and HEAD' => sub {
    my ($port) = server();
    my $e = echoed(ask($port, "GET /a?b=1 HTTP/1.1\r\nX-Forwarded-For: 1.1.1.1\r\nX-Forwarded-For: 2.2.2.2\r\nCookie: a=1\r\nCookie: b=2\r\nX_Forwarded_For: 127.0.0.1\r\n\r\n"));
    is($e->{HTTP_X_FORWARDED_FOR}, '1.1.1.1, 2.2.2.2', 'joined, and X_Forwarded_For does not replace X-Forwarded-For');
    is($e->{HTTP_COOKIE}, 'a=1; b=2', 'cookies too');
    is(echoed(ask($port, "GET /caf%C3%A9%20x/%2541 HTTP/1.1\r\n\r\n"))->{PATH_INFO}, "/caf\xc3\xa9 x/%41", 'the path is decoded, once');
    is(echoed(ask($port, "GET http://localhost/x?y=1 HTTP/1.1\r\n\r\n"))->{PATH_INFO}, '/x', 'absolute form');
    my $head = ask($port, "HEAD / HTTP/1.1\r\n\r\n");
    is(status($head), 200, 'HEAD answers');
    like($head, qr/\r\n\r\n\z/, 'without a body');
    is(echoed(ask($port, "POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello"))->{body}, 'hello', 'a body arrives whole');
};

done_testing;
