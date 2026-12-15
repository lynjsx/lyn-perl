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
    print $fh "[Lyn::Mail] To: $to | From: $m->{from} | Subject: $m->{subject}\n";
    return 1;
}

package Lyn::Mail::SmtpDriver;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use IO::Socket::INET;

sub new ($class, %opts) {
    return bless {
        host   => $opts{host}   // '127.0.0.1',
        port   => int($opts{port} // 1025),
        domain => $opts{domain} // 'localhost',
    }, $class;
}

sub _expect ($sock, $code) {
    while (my $line = <$sock>) {
        die "SMTP error: $line" unless index($line, $code) == 0;
        last if substr($line, 3, 1) eq ' ';
    }
}

sub _cmd ($sock, $line, $code) {
    print $sock "$line\r\n";
    _expect($sock, $code);
}

sub deliver ($self, $m) {
    my $sock = IO::Socket::INET->new(
        PeerHost => $self->{host},
        PeerPort => $self->{port},
        Proto    => 'tcp',
        Timeout  => 10,
    ) or die "SMTP connect failed: $!";
    binmode($sock, ':raw');
    _expect($sock, '220');
    _cmd($sock, "EHLO $self->{domain}", '250');
    _cmd($sock, "MAIL FROM:<$m->{from}>", '250');
    my @rcpts = ref($m->{to}) eq 'ARRAY' ? @{ $m->{to} } : ($m->{to});
    _cmd($sock, "RCPT TO:<$_>", '250') for @rcpts;
    _cmd($sock, 'DATA', '354');
    my $ct   = defined($m->{html}) ? 'text/html; charset=utf-8' : 'text/plain; charset=utf-8';
    my $body = defined($m->{html}) ? $m->{html} : ($m->{text} // '');
    utf8::encode($body) if utf8::is_utf8($body);
    my $mime = "From: $m->{from}\r\nTo: " . join(', ', @rcpts) . "\r\nSubject: $m->{subject}\r\nMIME-Version: 1.0\r\nContent-Type: $ct\r\n\r\n$body\r\n.\r\n";
    print $sock $mime;
    _expect($sock, '250');
    _cmd($sock, 'QUIT', '221');
    close $sock;
    return 1;
}

1;
