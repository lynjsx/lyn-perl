package Lyn::Mail;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use IO::Socket::INET;

our $DRIVER;
our $DEFAULT_FROM = 'noreply@localhost';

sub driver ($class) {
    $DRIVER //= Lyn::Mail::ArrayDriver->new;
    return $DRIVER;
}

sub use_driver ($class, $drv)   { $DRIVER = $drv; return $drv; }
sub default_from ($class, $v = undef) { $DEFAULT_FROM = $v if defined $v; $DEFAULT_FROM }
sub reset ($class)              { $DRIVER = Lyn::Mail::ArrayDriver->new; $DEFAULT_FROM = 'noreply@localhost'; return 1; }

sub deliver ($class, %opts) {
    my $msg = {
        to      => $opts{to},
        from    => $opts{from}    // $DEFAULT_FROM,
        subject => $opts{subject} // '',
        html    => $opts{html},
        text    => $opts{text},
        headers => $opts{headers} // {},
    };
    $class->driver->deliver($msg);
    return $msg;
}

sub deliver_component ($class, %opts) {
    my $proj = $opts{project}   // die('deliver_component requires project => $proj');
    my $comp = $opts{component} // die('deliver_component requires component => $name');
    my ($html) = $proj->render_component_fragment($comp, $opts{props} // {});
    return $class->deliver(
        to      => $opts{to},
        from    => $opts{from},
        subject => $opts{subject},
        html    => $html,
    );
}

package Lyn::Mail::ArrayDriver;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub new ($class)       { bless { sent => [] }, $class }
sub sent ($self)       { $self->{sent} }
sub clear ($self)      { $self->{sent} = []; return 1; }
sub deliver ($self, $m){ push @{ $self->{sent} }, $m; return 1; }

package Lyn::Mail::LogDriver;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub new ($class, %opts) { bless { fh => $opts{fh} // \*STDOUT }, $class }
sub deliver ($self, $m) {
    my $fh = $self->{fh};
    my $to = ref($m->{to}) eq 'ARRAY' ? join(', ', @{ $m->{to} }) : ($m->{to} // '');
    my $line = "[Lyn::Mail] To: $to | From: " . ($m->{from} // '') . " | Subject: " . ($m->{subject} // '');
    $line =~ s/[\r\n\0]+/ /g; # one log line per message: no forged log entries
    require Lyn::Errors;
    print $fh Lyn::Errors::log_line($line) . "\n";
    return 1;
}

package Lyn::Mail::SmtpDriver;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use IO::Socket::INET;
use Socket ();

sub new ($class, %opts) {
    return bless {
        host    => $opts{host}    // '127.0.0.1',
        port    => int($opts{port} // 1025),
        domain  => $opts{domain}  // 'localhost',
        timeout => $opts{timeout} // 30,
    }, $class;
}

use POSIX qw(strftime);
use MIME::Base64 qw(encode_base64);

sub _expect ($sock, $code) {
    while (my $line = <$sock>) {
        die "SMTP error: $line" unless index($line, $code) == 0;
        return if substr($line, 3, 1) =~ /\A[ \r\n]/;
    }
    die "SMTP error: the server closed the connection or stopped answering\n";    # not delivered
}

sub _cmd ($sock, $line, $code) {
    die "SMTP command contains a line break\n" if $line =~ /[\r\n\0]/;
    print $sock "$line\r\n";
    _expect($sock, $code);
}

# Addresses go into SMTP commands and headers verbatim, so anything that could end the command/header
# (CR, LF, NUL) or the angle-bracket path (<, >) is rejected outright.
sub _clean_addr ($addr) {
    my $a = defined($addr) ? "$addr" : '';
    $a =~ s/\A\s+//;
    $a =~ s/\s+\z//;
    die "Invalid email address\n"
        if !length($a) || length($a) > 320 || $a =~ /[\r\n\0<>\s,;"]/ || $a !~ /\A[^@]+\@[^@]+\z/;
    return $a;
}

# Header text: strip CR/LF/NUL; RFC 2047-encode anything outside printable ASCII.
sub _header_text ($val) {
    my $t = defined($val) ? "$val" : '';
    $t =~ s/[\r\n\0]+/ /g;
    return $t if $t !~ /[^\x20-\x7e]/;
    utf8::encode($t) if utf8::is_utf8($t);
    my $b64 = encode_base64($t, '');
    return "=?UTF-8?B?$b64?=";
}

# Normalise every line ending to CRLF and dot-stuff lines that start with '.' (RFC 5321 4.5.2), so the body
# can never terminate DATA early and smuggle further SMTP commands.
sub _dot_stuff ($body) {
    my $b = $body;
    $b =~ s/\r\n|\r|\n/\r\n/g;
    $b =~ s/^\./../mg;
    $b .= "\r\n" unless $b =~ /\r\n\z/;
    return $b;
}

sub deliver ($self, $m) {
    my $from  = _clean_addr($m->{from});
    my @rcpts = map { _clean_addr($_) } (ref($m->{to}) eq 'ARRAY' ? @{ $m->{to} } : ($m->{to}));
    die "Mail needs at least one recipient\n" unless @rcpts;
    my $domain = "$self->{domain}";
    $domain =~ s/[^A-Za-z0-9.\-\[\]:]//g;

    my $sock = IO::Socket::INET->new(
        PeerHost => $self->{host},
        PeerPort => $self->{port},
        Proto    => 'tcp',
        Timeout  => 10,
    ) or die "SMTP connect failed: $!";
    binmode($sock, ':raw');
    my $tv = pack('l!l!', int($self->{timeout}) || 30, 0);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_RCVTIMEO(), $tv);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_SNDTIMEO(), $tv);
    _expect($sock, '220');
    _cmd($sock, "EHLO $domain", '250');
    _cmd($sock, "MAIL FROM:<$from>", '250');
    _cmd($sock, "RCPT TO:<$_>", '250') for @rcpts;
    _cmd($sock, 'DATA', '354');
    my $ct   = defined($m->{html}) ? 'text/html; charset=utf-8' : 'text/plain; charset=utf-8';
    my $body = defined($m->{html}) ? $m->{html} : ($m->{text} // '');
    utf8::encode($body) if utf8::is_utf8($body);
    my $date = strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime);
    require Lyn::Auth;
    my $mid  = sprintf('<%x.%s@%s>', time(), unpack('H*', Lyn::Auth->random_bytes(12)), $domain || 'localhost');
    my $mime = "From: $from\r\nTo: " . join(', ', @rcpts) . "\r\nSubject: " . _header_text($m->{subject})
             . "\r\nDate: $date\r\nMessage-ID: $mid\r\nMIME-Version: 1.0\r\nContent-Type: $ct\r\n"
             . "Content-Transfer-Encoding: 8bit\r\n\r\n" . _dot_stuff($body) . ".\r\n";
    print $sock $mime;
    _expect($sock, '250');
    eval { _cmd($sock, 'QUIT', '221') };    # the message is accepted: a server that just hangs up is fine
    close $sock;
    return 1;
}

1;
