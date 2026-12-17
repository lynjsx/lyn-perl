#!/usr/bin/perl
# Minimal single-process PSGI 1.1 runner (core modules only) for running app.psgi without Plack.
use v5.34; use strict; use warnings; use feature "signatures"; no warnings "experimental::signatures";
use IO::Socket::INET;
my ($psgi, $port) = @ARGV;
use Cwd qw(abs_path); my $app = do { my $f = abs_path($psgi); $0 = $f; my $r = do $f; die "load $psgi: $@ $!" unless ref $r eq 'CODE'; $r };
my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Listen => 50, ReuseAddr => 1) or die "listen: $!";
$SIG{PIPE} = 'IGNORE';
print STDERR "psgi_run listening on $port\n";
while (my $c = $srv->accept) {
    eval {
        local $/ = "\r\n";
        my $line = <$c> // next; $line =~ s/\r\n\z//;
        my ($method, $uri, $proto) = split / /, $line;
        my %h; my @hdr;
        while (my $l = <$c>) { $l =~ s/\r\n\z//; last if $l eq ''; my ($k, $v) = split /:\s*/, $l, 2; push @hdr, [$k, $v]; }
        my ($path, $qs) = split /\?/, $uri, 2;
        my %env = (REQUEST_METHOD => $method, REQUEST_URI => $uri, SCRIPT_NAME => '', SERVER_PROTOCOL => $proto,
            SERVER_NAME => '127.0.0.1', SERVER_PORT => $port, REMOTE_ADDR => '127.0.0.1', QUERY_STRING => $qs // '',
            'psgi.version' => [1, 1], 'psgi.url_scheme' => 'http', 'psgi.errors' => \*STDERR, 'psgi.multithread' => 0,
            'psgi.multiprocess' => 0, 'psgi.run_once' => 0, 'psgi.nonblocking' => 0, 'psgi.streaming' => 1);
        my $p = $path; $p =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; $env{PATH_INFO} = $p;
        for (@hdr) { my ($k, $v) = @$_; (my $n = uc $k) =~ tr/-/_/;
            if ($n eq 'CONTENT_TYPE' || $n eq 'CONTENT_LENGTH') { $env{$n} = $v } else { $env{"HTTP_$n"} = exists $env{"HTTP_$n"} ? "$env{qq{HTTP_$n}}, $v" : $v } }
        my $body = '';
        if (my $len = $env{CONTENT_LENGTH}) { local $/; my $got = 0; while ($got < $len) { my $r = read($c, $body, $len - $got, $got); last unless $r; $got += $r } }
        open my $in, '<', \$body; $env{'psgi.input'} = $in;
        my $res = $app->(\%env);
        my $send = sub ($r) {
            my ($st, $hs) = @$r;
            my $out = "HTTP/1.1 $st X\r\n"; my $i = 0;
            while ($i < @$hs) { $out .= "$hs->[$i]: $hs->[$i+1]\r\n"; $i += 2 }
            $out .= "Connection: close\r\n\r\n"; print $c $out;
            if (@$r > 2) { my $b = $r->[2]; if (ref $b eq 'ARRAY') { print $c $_ for @$b } else { while (defined(my $l = $b->getline)) { print $c $l } $b->close } return }
            return bless { c => $c }, 'W';
        };
        if (ref $res eq 'CODE') { $res->($send) } else { $send->($res) }
    };
    warn "psgi_run error: $@" if $@;
    close $c;
}
package W; sub write { my $s = shift; my $c = $s->{c}; print $c @_; $c->flush } sub close { close $_[0]{c} }
