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

# %opts: to, from, subject, html and/or text (both: multipart/alternative), headers (Reply-To, Cc...), attachments
# ([ { filename => 'a.pdf', content => $bytes | path => $file, type => 'application/pdf' } ]), and queue => 1 to
# send it from a `lynp queue:work` worker (the `lyn.mail` job) instead of now
sub deliver ($class, %opts) {
    my $msg = {
        to      => $opts{to},
        from    => $opts{from}    // $DEFAULT_FROM,
        subject => $opts{subject} // '',
        html    => $opts{html},
        text    => $opts{text},
        headers => $opts{headers} // {},
        (defined $opts{attachments} ? (attachments => $opts{attachments}) : ()),
    };
    if ($opts{queue}) {
        require Lyn::Queue;
        # (a file to attach is read now: the worker may run on another host)
        for my $att (@{ $msg->{attachments} // [] }) {
            next unless ref($att) eq 'HASH' && defined($att->{path}) && !defined($att->{content});
            $att = { %$att, content => Lyn::Mail::SmtpDriver::_read_file($att->{path}) };
            delete $att->{path};
            require MIME::Base64;
            $att->{content_b64} = MIME::Base64::encode_base64(delete $att->{content}, '');
        }
        $msg->{job_id} = Lyn::Queue->dispatch('lyn.mail', $msg, ref($opts{queue}) eq 'HASH' ? %{ $opts{queue} } : ());
        return $msg;
    }
    $class->driver->deliver($msg);
    return $msg;
}

# The `lyn.mail` job: what deliver(queue => 1) dispatched
sub deliver_queued ($class, $msg) {
    my %m = %$msg;
    delete $m{job_id};
    for my $att (@{ $m{attachments} // [] }) {
        next unless ref($att) eq 'HASH' && defined $att->{content_b64};
        require MIME::Base64;
        $att = { %$att, content => MIME::Base64::decode_base64($att->{content_b64}) };
        delete $att->{content_b64};
    }
    $class->driver->deliver(\%m);
    return 1;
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

# %opts: host, port, domain (for EHLO), timeout, username and password (AUTH PLAIN or LOGIN), encryption: 'starttls'
# (default on port 587), 'tls' (implicit TLS, default on 465) or 'none'; verify_ssl => 0 only for a local test server.
# TLS needs IO::Socket::SSL (not a core module): without it, starttls and tls die with a clear error.
sub new ($class, %opts) {
    my $port = int($opts{port} // 1025);
    my $enc  = $opts{encryption} // ($port == 465 ? 'tls' : $port == 587 ? 'starttls' : 'none');
    die "Lyn::Mail::SmtpDriver: encryption must be starttls, tls or none\n" unless $enc =~ /\A(?:starttls|tls|none)\z/;
    return bless {
        host       => $opts{host}    // '127.0.0.1',
        port       => $port,
        domain     => $opts{domain}  // 'localhost',
        timeout    => $opts{timeout} // 30,
        username   => $opts{username},
        password   => $opts{password},
        encryption => $enc,
        verify_ssl => $opts{verify_ssl} // 1,
        ca_file    => $opts{ca_file},
    }, $class;
}

sub _read_file ($path) {
    open(my $fh, '<:raw', $path) or die "Mail attachment $path: $!\n";
    local $/;
    my $b = <$fh>;
    close $fh;
    return $b // '';
}

sub _ssl_opts ($self) {
    require IO::Socket::SSL;
    return (
        SSL_hostname        => $self->{host},
        SSL_verifycn_name   => $self->{host},
        SSL_verify_mode     => $self->{verify_ssl} ? IO::Socket::SSL::SSL_VERIFY_PEER() : IO::Socket::SSL::SSL_VERIFY_NONE(),
        SSL_verifycn_scheme => 'smtp',
        (defined $self->{ca_file} ? (SSL_ca_file => $self->{ca_file}) : ()),
    );
}

sub _need_ssl ($self) {
    return if eval { require IO::Socket::SSL; 1 };
    die "Lyn::Mail::SmtpDriver: encryption => '$self->{encryption}' needs IO::Socket::SSL (cpanm IO::Socket::SSL), "
        . "or encryption => 'none' for a local server\n";
}

use POSIX qw(strftime);
use MIME::Base64 qw(encode_base64);

# The reply's lines (without their code), or dies when its code isn't $code
sub _expect ($sock, $code) {
    my @lines;
    while (my $line = <$sock>) {
        die "SMTP error: $line" unless index($line, $code) == 0;
        push @lines, substr($line, 4) =~ s/\s+\z//r;
        return @lines if substr($line, 3, 1) =~ /\A[ \r\n]/;
    }
    die "SMTP error: the server closed the connection or stopped answering\n";    # not delivered
}

sub _cmd ($sock, $line, $code) {
    die "SMTP command contains a line break\n" if $line =~ /[\r\n\0]/;
    print $sock "$line\r\n";
    return _expect($sock, $code);
}

sub _ehlo ($sock, $domain) {
    my %caps;
    for my $l (_cmd($sock, "EHLO $domain", '250')) {
        my ($k, $v) = split /\s+/, $l, 2;
        $caps{ uc($k // '') } = $v // '';
    }
    return \%caps;
}

sub _auth ($self, $sock, $caps) {
    return unless defined $self->{username};
    my $mechs = uc($caps->{AUTH} // '');
    die "SMTP error: the server offers no AUTH\n" unless length $mechs;
    # (the password never goes over a plain connection, but to the same machine)
    die "SMTP error: AUTH needs encryption => 'starttls' or 'tls' (the password would cross the network in clear)\n"
        if $self->{encryption} eq 'none' && $self->{host} !~ /\A(?:127\.\d+\.\d+\.\d+|::1|localhost)\z/;
    my ($user, $pass) = ("$self->{username}", $self->{password} // '');
    utf8::encode($user) if utf8::is_utf8($user);
    utf8::encode($pass) if utf8::is_utf8($pass);
    if ($mechs =~ /\bPLAIN\b/) {
        _cmd($sock, 'AUTH PLAIN ' . encode_base64("\0$user\0$pass", ''), '235');
    } elsif ($mechs =~ /\bLOGIN\b/) {
        _cmd($sock, 'AUTH LOGIN', '334');
        _cmd($sock, encode_base64($user, ''), '334');
        _cmd($sock, encode_base64($pass, ''), '235');
    } else {
        die "SMTP error: no AUTH mechanism Lyn speaks (PLAIN, LOGIN) among: $mechs\n";
    }
}

sub _boundary () { require Lyn::Auth; '=_lyn_' . unpack('H*', Lyn::Auth->random_bytes(12)) }

sub _bytes ($v) { my $b = defined($v) ? "$v" : ''; utf8::encode($b) if utf8::is_utf8($b); return $b }

# The message's MIME entity: (its Content-* header lines, its body), with CRLF line ends
sub _entity ($m) {
    my @alts;
    push @alts, [ 'text/plain; charset=utf-8', _bytes($m->{text}) ] if defined $m->{text};
    push @alts, [ 'text/html; charset=utf-8',  _bytes($m->{html}) ] if defined $m->{html};
    @alts = ([ 'text/plain; charset=utf-8', '' ]) unless @alts;
    my $crlf = sub ($b) { (my $x = $b) =~ s/\r\n|\r|\n/\r\n/g; $x };
    my ($head, $body);
    if (@alts == 1) {
        ($head, $body) = ("Content-Type: $alts[0][0]\r\nContent-Transfer-Encoding: 8bit\r\n", $crlf->($alts[0][1]));
    } else {
        my $b = _boundary();
        $head = "Content-Type: multipart/alternative; boundary=\"$b\"\r\n";
        $body = join('', map { "--$b\r\nContent-Type: $_->[0]\r\nContent-Transfer-Encoding: 8bit\r\n\r\n" . $crlf->($_->[1]) . "\r\n" } @alts) . "--$b--\r\n";
    }
    my @atts = grep { ref($_) eq 'HASH' } @{ $m->{attachments} // [] };
    return ($head, $body) unless @atts;
    my $b = _boundary();
    my $out = "--$b\r\n$head\r\n$body\r\n";
    for my $att (@atts) {
        my $content = defined($att->{content}) ? _bytes($att->{content}) : defined($att->{path}) ? _read_file($att->{path}) : '';
        my $name = $att->{filename} // (defined($att->{path}) ? ($att->{path} =~ s{.*[/\\]}{}r) : 'attachment');
        $name =~ s/[^A-Za-z0-9._\- ]+/_/g;    # (no quote, CR or LF: it goes into a header)
        my $type = $att->{type} // 'application/octet-stream';
        $type = 'application/octet-stream' unless $type =~ m{\A[\w.+\-]+/[\w.+\-]+\z};
        $out .= "--$b\r\nContent-Type: $type; name=\"$name\"\r\nContent-Transfer-Encoding: base64\r\n"
              . "Content-Disposition: attachment; filename=\"$name\"\r\n\r\n" . (encode_base64($content, "\r\n") =~ s/(?<!\r\n)\z/\r\n/r);
    }
    return ("Content-Type: multipart/mixed; boundary=\"$b\"\r\n", "$out--$b--\r\n");
}

# The message's own headers (Reply-To, Cc, List-Unsubscribe...): valid names, values without CR/LF
sub _extra_headers ($m) {
    my $h = $m->{headers};
    return '' unless ref($h) eq 'HASH';
    my $out = '';
    for my $k (sort keys %$h) {
        next unless $k =~ /\A[A-Za-z][A-Za-z0-9-]*\z/;
        next if $k =~ /\A(?:From|To|Cc|Bcc|Subject|Date|Message-ID|MIME-Version|Content-.*)\z/i;
        $out .= "$k: " . _header_text($h->{$k}) . "\r\n";
    }
    return $out;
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

    $self->_need_ssl if $self->{encryption} ne 'none';
    my %conn = (PeerHost => $self->{host}, PeerPort => $self->{port}, Proto => 'tcp', Timeout => 10);
    my $sock = $self->{encryption} eq 'tls'
        ? IO::Socket::SSL->new(%conn, $self->_ssl_opts) || die('SMTP TLS connect failed: ' . IO::Socket::SSL::errstr() . "\n")
        : IO::Socket::INET->new(%conn) || die("SMTP connect failed: $!");
    binmode($sock, ':raw');
    my $tv = pack('l!l!', int($self->{timeout}) || 30, 0);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_RCVTIMEO(), $tv);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_SNDTIMEO(), $tv);
    _expect($sock, '220');
    my $caps = _ehlo($sock, $domain);
    if ($self->{encryption} eq 'starttls') {
        die "SMTP error: the server does not offer STARTTLS\n" unless exists $caps->{STARTTLS};
        _cmd($sock, 'STARTTLS', '220');
        IO::Socket::SSL->start_SSL($sock, $self->_ssl_opts)
            or die 'SMTP STARTTLS failed: ' . IO::Socket::SSL::errstr() . "\n";
        $caps = _ehlo($sock, $domain);    # (what the server offers on the encrypted connection)
    }
    $self->_auth($sock, $caps);
    _cmd($sock, "MAIL FROM:<$from>", '250');
    _cmd($sock, "RCPT TO:<$_>", '250') for @rcpts;
    _cmd($sock, 'DATA', '354');
    my ($ct_head, $body) = _entity($m);
    my $date = strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime);
    require Lyn::Auth;
    my $mid  = sprintf('<%x.%s@%s>', time(), unpack('H*', Lyn::Auth->random_bytes(12)), $domain || 'localhost');
    my $mime = "From: $from\r\nTo: " . join(', ', @rcpts) . "\r\nSubject: " . _header_text($m->{subject})
             . "\r\nDate: $date\r\nMessage-ID: $mid\r\n" . _extra_headers($m) . "MIME-Version: 1.0\r\n$ct_head"
             . "\r\n" . _dot_stuff($body) . ".\r\n";
    print $sock $mime;
    _expect($sock, '250');
    eval { _cmd($sock, 'QUIT', '221') };    # the message is accepted: a server that just hangs up is fine
    close $sock;
    return 1;
}

1;
