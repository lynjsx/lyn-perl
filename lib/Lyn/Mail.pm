package Lyn::Mail;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use IO::Socket::INET;
use MIME::Base64 ();
use Time::HiRes qw(time);
use Lyn::Text;

our $DRIVER;
our $DEFAULT_FROM = 'noreply@localhost';
our $BUILT;    # the headers that the driver added ([name, value] pairs), for Studio

# A message's own headers have such names; these are Lyn's to write
our $HEADER_NAME = qr/\A[A-Za-z][A-Za-z0-9-]*\z/;
our $OWN_HEADERS = qr/\A(?:From|To|Cc|Bcc|Subject|Date|Message-ID|MIME-Version|Content-.*)\z/i;

sub driver ($class) {
    $DRIVER //= Lyn::Mail::ArrayDriver->new;
    return $DRIVER;
}

sub use_driver ($class, $drv)   { $DRIVER = $drv; return $drv; }
sub default_from ($class, $v = undef) { $DEFAULT_FROM = $v if defined $v; $DEFAULT_FROM }
sub reset ($class)              { $DRIVER = Lyn::Mail::ArrayDriver->new; $DEFAULT_FROM = 'noreply@localhost'; return 1; }

# %opts: to, cc, bcc, from, subject, html and/or text (both: multipart/alternative), headers (Reply-To, List-Unsubscribe...; who is
# in Cc and Bcc here gets it too, and only Bcc isn't in the mail), attachments ([ { filename => 'a.pdf', content => $bytes | path => $file,
# type => 'application/pdf' } ]), and queue => 1 to send it from a `lynp queue:work` worker (the `lyn.mail` job) instead
# of now
sub deliver ($class, %opts) {
    my $headers = $opts{headers} // {};
    for my $name (grep { defined $opts{ lc $_ } } 'Cc', 'Bcc') {
        $headers = { %$headers, $name => [ map { ref($_) eq 'ARRAY' ? @$_ : $_ // () } $headers->{$name}, $opts{ lc $name } ] };
    }
    my $msg = {
        to      => $opts{to},
        from    => $opts{from}    // $DEFAULT_FROM,
        subject => $opts{subject} // '',
        html    => $opts{html},
        text    => $opts{text},
        headers => $headers,
        (defined $opts{attachments} ? (attachments => $opts{attachments}) : ()),
    };
    if ($opts{queue}) {
        require Lyn::Queue;
        $msg = _queued($msg);
        $msg->{job_id} = Lyn::Queue->dispatch('lyn.mail', $msg, ref($opts{queue}) eq 'HASH' ? %{ $opts{queue} } : ());
        return $msg;
    }
    $class->_send($msg);
    return $msg;
}

# A message as a job may hold it: a queue in files writes it as JSON, where every string is characters. So the texts are
# made characters, and a file's bytes base64. A file to attach is read now: the worker may run on another host.
sub _queued ($msg) {
    my %m = map { $_ => _characters($msg->{$_}) } grep { $_ ne 'attachments' } keys %$msg;
    $m{attachments} = [ map {
        my %att = ref($_) eq 'HASH' ? %$_ : ();
        my ($content, $path) = delete @att{qw(content path)};
        if (defined($path) && !defined($content)) {
            $content = Lyn::Mail::SmtpDriver::_read_file($path);
            $att{filename} //= $path =~ s{.*[/\\]}{}sr;
        }
        $att{$_} = _characters($att{$_}) for keys %att;
        +{ %att, content_b64 => MIME::Base64::encode_base64(_content($content), '') };
    } grep { ref($_) eq 'HASH' } @{ $msg->{attachments} } ] if $msg->{attachments};
    return \%m;
}

sub _characters ($value) {
    return [ map { _characters($_) } @$value ] if ref($value) eq 'ARRAY';
    return { map { Lyn::Text->chars($_) => _characters($value->{$_}) } keys %$value } if ref($value) eq 'HASH';
    return Lyn::Text->chars($value);
}

# What is attached: bytes as they are, or a text marked as characters, as UTF-8
sub _content ($content) {
    my $bytes = $content // '';
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    return $bytes;
}

# The `lyn.mail` job: what deliver(queue => 1) dispatched. (The job keeps its own copy: it may have to try again.)
sub deliver_queued ($class, $msg) {
    my %m = %$msg;
    delete $m{job_id};
    $m{attachments} = [ map {
        my %att = %$_;
        $att{content} = MIME::Base64::decode_base64(delete $att{content_b64}) if defined $att{content_b64};
        \%att;
    } grep { ref($_) eq 'HASH' } @{ $m{attachments} } ] if $m{attachments};
    $class->_send(\%m);
    return 1;
}

# Hands a message to the driver. In development, a copy stays for Studio's Sent Mail page (Lyn::Dev::ActivityStore, which
# `lynp` and a server with Studio load).
sub _send ($class, $msg) {
    my $store = $INC{'Lyn/Dev/ActivityStore.pm'} && Lyn::Dev::ActivityStore->keeping;
    my $at    = time();
    my $drv   = $class->driver;
    local $BUILT = undef;
    return $drv->deliver($msg) unless $store;
    my $sent = eval { $drv->deliver($msg); 1 };
    my $err  = $@;
    eval { $store->add_mail(_kept($msg, $drv, $sent, $err, $at)); 1 } or 1;    # (what it keeps never stops a mail)
    die $err unless $sent;
    return 1;
}

my %TRANSPORTS = ('Lyn::Mail::SmtpDriver' => 'smtp', 'Lyn::Mail::LogDriver' => 'log', 'Lyn::Mail::ArrayDriver' => 'memory');

sub _kept ($msg, $drv, $sent, $err, $at) {
    my $own     = $TRANSPORTS{ ref $drv };
    my %headers = %{ ref($msg->{headers}) eq 'HASH' ? $msg->{headers} : {} };
    my @headers = map { [ $_, $headers{$_} ] } sort keys %headers;
    # (a driver of the app's own gets every header)
    @headers = grep { $_->[0] =~ $OWN_HEADERS || $_->[0] !~ $HEADER_NAME ? 0 : 1 } @headers if $own;
    return {
        from        => $msg->{from},
        to          => [ ref($msg->{to}) eq 'ARRAY' ? @{ $msg->{to} } : $msg->{to} // () ],
        cc          => [ _copies($msg, 'cc') ],
        bcc         => [ _copies($msg, 'bcc') ],
        headers     => [ @headers, @{ $BUILT // [] } ],
        attachments => [ map {
            my $path = $_->{path};
            +{
                name  => _filename($_),
                type  => $_->{type} // 'application/octet-stream',
                bytes => defined($_->{content}) ? length(_content($_->{content})) : defined($path) ? -s $path || 0 : 0,
            }
        } grep { ref($_) eq 'HASH' } @{ $msg->{attachments} // [] } ],
        (map { $_ => $msg->{$_} } qw(subject text html)),
        transport   => $own // Lyn::Text->name_of($drv),
        status      => !$sent ? 'failed' : ($own // '') =~ /\A(?:log|memory)\z/ ? 'logged' : 'sent',
        error       => $sent ? undef : $err,
        at          => $at,
    };
}

# Who gets a copy, by a message's `Cc` or `Bcc` header ($name: 'cc' or 'bcc')
sub _copies ($msg, $name) {
    my $headers = ref($msg->{headers}) eq 'HASH' ? $msg->{headers} : {};
    return map { _addresses($headers->{$_}) } grep { lc($_) eq $name && defined $headers->{$_} } sort keys %$headers;
}

# The addresses of a header with several: "Ann, B." <ann@example.com>, bob@example.com
sub _addresses ($value) {
    my ($text) = Lyn::Text->start(ref($value) eq 'ARRAY' ? join(', ', @$value) : $value, 65_536);
    return grep { length } map { s/\A\s+|\s+\z//gr } $text =~ /((?:"(?:\\.|[^"\\])*+"|[^,"])++)/gs;
}

sub _filename ($att) {
    return $att->{filename} // (defined($att->{path}) ? $att->{path} =~ s{.*[/\\]}{}sr : 'attachment');
}

sub deliver_component ($class, %opts) {
    my $proj = $opts{project}   // die('deliver_component requires project => $proj');
    my $comp = $opts{component} // die('deliver_component requires component => $name');
    my ($html) = $proj->render_component_fragment($comp, $opts{props} // {});
    delete @opts{qw(project component props)};
    return $class->deliver(%opts, html => $html);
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

# The message's MIME entity: (its Content-* header lines, its body), with CRLF line ends
sub _entity ($m) {
    my @alts;
    push @alts, [ 'text/plain; charset=utf-8', Lyn::Text->bytes($m->{text}) ] if defined $m->{text};
    push @alts, [ 'text/html; charset=utf-8',  Lyn::Text->bytes($m->{html}) ] if defined $m->{html};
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
        my $content = defined($att->{content}) ? Lyn::Mail::_content($att->{content}) : defined($att->{path}) ? _read_file($att->{path}) : '';
        my $name = Lyn::Mail::_filename($att);
        $name =~ s/[^A-Za-z0-9._\- ]+/_/g;    # (no quote, CR or LF: it goes into a header)
        my $type = $att->{type} // 'application/octet-stream';
        $type = 'application/octet-stream' unless $type =~ m{\A[\w.+\-]+/[\w.+\-]+\z}a;
        $out .= "--$b\r\nContent-Type: $type; name=\"$name\"\r\nContent-Transfer-Encoding: base64\r\n"
              . "Content-Disposition: attachment; filename=\"$name\"\r\n\r\n" . (encode_base64($content, "\r\n") =~ s/(?<!\r\n)\z/\r\n/r);
    }
    return ("Content-Type: multipart/mixed; boundary=\"$b\"\r\n", "$out--$b--\r\n");
}

# The message's own headers (Reply-To, List-Unsubscribe...): valid names, values without CR/LF
sub _extra_headers ($m) {
    my $h = $m->{headers};
    return '' unless ref($h) eq 'HASH';
    my $out = '';
    for my $k (sort keys %$h) {
        next if $k !~ $Lyn::Mail::HEADER_NAME || $k =~ $Lyn::Mail::OWN_HEADERS;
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
    return Lyn::Text->bytes($a);
}

# Header text: strip CR/LF/NUL; RFC 2047-encode anything outside printable ASCII.
sub _header_text ($val) {
    my $t = defined($val) ? "$val" : '';
    $t =~ s/[\r\n\0]+/ /g;
    return $t if $t !~ /[^\x20-\x7e]/;
    my $b64 = encode_base64(Lyn::Text->bytes($t), '');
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
    # (of `"B, C" <b@example.com>` the address)
    my ($cc, $bcc) = map { [ map { _clean_addr(/\A(?:"(?:\\.|[^"\\])*+"|[^"<>])*+<([^<>]*)>\z/s ? $1 : $_) } Lyn::Mail::_copies($m, $_) ] } 'cc', 'bcc';
    my $domain = "$self->{domain}";
    $domain =~ s/[^A-Za-z0-9.\-\[\]:]//g;

    $self->_need_ssl if $self->{encryption} ne 'none';
    local $SIG{PIPE} = 'IGNORE';    # (a server that goes away is an error here, or nothing once it has the message)
    my %conn = (PeerHost => $self->{host}, PeerPort => $self->{port}, Proto => 'tcp', Timeout => 10);
    my $sock = $self->{encryption} eq 'tls'
        ? IO::Socket::SSL->new(%conn, $self->_ssl_opts) || die('SMTP TLS connect failed: ' . IO::Socket::SSL::errstr() . "\n")
        : IO::Socket::INET->new(%conn);
    require Lyn::Errors;
    my $why = Lyn::Errors::connect_problem($sock);
    die "SMTP connect failed: $why\n" if defined $why;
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
    _cmd($sock, "RCPT TO:<$_>", '250') for @rcpts, @$cc, @$bcc;
    _cmd($sock, 'DATA', '354');
    my ($ct_head, $body) = _entity($m);
    my $date = strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime);
    require Lyn::Auth;
    my $mid  = sprintf('<%x.%s@%s>', time(), unpack('H*', Lyn::Auth->random_bytes(12)), $domain || 'localhost');
    my $mime = "From: $from\r\nTo: " . join(', ', @rcpts) . (@$cc ? "\r\nCc: " . join(', ', @$cc) : '') . "\r\nSubject: " . _header_text($m->{subject})
             . "\r\nDate: $date\r\nMessage-ID: $mid\r\n" . _extra_headers($m) . "MIME-Version: 1.0\r\n$ct_head"
             . "\r\n" . _dot_stuff($body) . ".\r\n";
    utf8::downgrade($mime);    # (all of it is bytes, though one of its parts may have been marked as characters)
    $Lyn::Mail::BUILT = [ [ Date => $date ], [ 'Message-ID' => $mid ] ];
    print $sock $mime;
    _expect($sock, '250');
    eval { _cmd($sock, 'QUIT', '221') };    # the message is accepted: a server that just hangs up is fine
    close $sock;
    return 1;
}

1;
