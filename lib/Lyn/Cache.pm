package Lyn::Cache;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use File::Spec;
use IO::Socket::INET;
use JSON::PP ();

my $JSON = JSON::PP->new->utf8(1)->allow_nonref(1);
our $STORE;

sub store ($class) {
    $STORE //= Lyn::Cache::MemoryStore->new;
    return $STORE;
}

sub use_store ($class, $s) { $STORE = $s; return $s; }
sub reset ($class)         { $STORE = Lyn::Cache::MemoryStore->new; return $STORE; }

sub get ($class, $key)                     { $class->store->get($key) }
sub put ($class, $key, $val, %opts)        { $class->store->put($key, $val, %opts) }
sub remember ($class, $key, $cb, %opts)    { $class->store->remember($key, $cb, %opts) }
sub increment ($class, $key, $by = 1, %o)  { $class->store->increment($key, $by, %o) }
sub forget ($class, $key)                  { $class->store->forget($key) }
sub flush ($class)                         { $class->store->flush }

package Lyn::Cache::MemoryStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Time::HiRes qw(time);

sub new ($class) { bless { data => {} }, $class }

sub get ($self, $key) {
    my $e = $self->{data}{$key};
    return undef unless $e;
    if (defined($e->{exp}) && time() > $e->{exp}) {
        delete $self->{data}{$key};
        return undef;
    }
    return $e->{val};
}

sub put ($self, $key, $val, %opts) {
    my $exp = defined($opts{ttl}) ? time() + $opts{ttl} : undef;
    $self->{data}{$key} = { val => $val, exp => $exp };
    return $val;
}

sub remember ($self, $key, $cb, %opts) {
    my $v = $self->get($key);
    return $v if defined $v;
    return $self->put($key, $cb->(), %opts);
}

sub increment ($self, $key, $by = 1, %opts) {
    my $cur = ($self->get($key) // 0) + $by;
    return $self->put($key, $cur, %opts);
}

sub forget ($self, $key) { delete $self->{data}{$key}; return 1; }
sub flush ($self)        { $self->{data} = {}; return 1; }

package Lyn::Cache::FileStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use File::Spec;
use Fcntl ();

sub new ($class, $dir) {
    make_path($dir, { mode => 0700 }) unless -d $dir;
    return bless { dir => $dir }, $class;
}

sub _path ($self, $key) {
    return File::Spec->catfile($self->{dir}, sha1_hex("$key") . '.cache');
}

sub get ($self, $key) {
    my $p = $self->_path($key);
    return undef unless -f $p;
    open my $fh, '<:raw', $p or return undef;
    local $/;
    my $raw = <$fh>;
    close $fh;
    my $rec = eval { $JSON->decode($raw) };
    return undef unless ref($rec) eq 'HASH';
    if (defined($rec->{exp}) && time() > $rec->{exp}) {
        unlink $p;
        return undef;
    }
    return $rec->{val};
}

sub put ($self, $key, $val, %opts) {
    my $exp = defined($opts{ttl}) ? time() + $opts{ttl} : undef;
    my $path = $self->_path($key);
    my $tmp  = "$path.tmp$$";
    sysopen(my $fh, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_TRUNC(), 0600) or die "Cache write error: $!";
    binmode($fh, ':raw');
    print $fh $JSON->encode({ val => $val, exp => $exp });
    close $fh;
    rename($tmp, $path) or die "Cache write error: $!";
    return $val;
}

sub remember ($self, $key, $cb, %opts) {
    my $v = $self->get($key);
    return $v if defined $v;
    return $self->put($key, $cb->(), %opts);
}

sub increment ($self, $key, $by = 1, %opts) {
    my $cur = ($self->get($key) // 0) + $by;
    return $self->put($key, $cur, %opts);
}

sub forget ($self, $key) { my $p = $self->_path($key); unlink $p if -f $p; return 1; }

sub flush ($self) {
    opendir my $dh, $self->{dir} or return 1;
    for my $f (readdir $dh) {
        unlink File::Spec->catfile($self->{dir}, $f) if $f =~ /\.cache\z/;
    }
    closedir $dh;
    return 1;
}

# Pure-Perl TCP RESP2 Redis client — zero CPAN dependencies!
package Lyn::Cache::RedisStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use IO::Socket::INET;
use Socket ();

sub new ($class, %opts) {
    return bless {
        host     => $opts{host}     // '127.0.0.1',
        port     => int($opts{port} // 6379),
        password => $opts{password},
        prefix   => $opts{prefix}   // 'lyn:',
        timeout  => $opts{timeout}  // 2,
    }, $class;
}

sub get ($self, $key) {
    my $raw = $self->command('GET', $self->{prefix} . $key);
    return undef unless defined $raw;
    my $dec = eval { $JSON->decode($raw) };
    return $@ ? $raw : $dec;
}

sub put ($self, $key, $val, %opts) {
    my $enc = $JSON->encode($val);
    my $k   = $self->{prefix} . $key;
    if (defined($opts{ttl}) && $opts{ttl} > 0) {
        $self->command('SETEX', $k, int($opts{ttl}), $enc);
    } else {
        $self->command('SET', $k, $enc);
    }
    return $val;
}

sub remember ($self, $key, $cb, %opts) {
    my $v = $self->get($key);
    return $v if defined $v;
    return $self->put($key, $cb->(), %opts);
}

sub increment ($self, $key, $by = 1, %opts) {
    my $k   = $self->{prefix} . $key;
    my $res = $self->command('INCRBY', $k, int($by));
    $self->command('EXPIRE', $k, int($opts{ttl})) if defined($opts{ttl}) && $opts{ttl} > 0;
    return int($res);
}

sub forget ($self, $key) { $self->command('DEL', $self->{prefix} . $key); return 1; }
sub flush ($self)        { return 1; }

sub command ($self, @parts) {
    my $sock = IO::Socket::INET->new(
        PeerHost => $self->{host},
        PeerPort => $self->{port},
        Proto    => 'tcp',
        Timeout  => $self->{timeout},
    ) or die "Redis connect failed ($self->{host}:$self->{port}): $!";
    binmode($sock, ':raw');
    # Connect timeout alone is not enough: a stalled server would block reads forever
    my $tv = pack('l!l!', int($self->{timeout}) || 2, 0);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_RCVTIMEO(), $tv);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_SNDTIMEO(), $tv);
    if (defined($self->{password}) && length($self->{password})) {
        _send_resp($sock, 'AUTH', $self->{password});
        _read_resp($sock);
    }
    _send_resp($sock, @parts);
    my $res = _read_resp($sock);
    close $sock;
    return $res;
}

sub _send_resp ($sock, @args) {
    my $buf = '*' . scalar(@args) . "\r\n";
    for my $a (@args) {
        my $s = "$a";
        utf8::encode($s) if utf8::is_utf8($s);
        $buf .= '$' . length($s) . "\r\n$s\r\n";
    }
    print $sock $buf;
}

sub _read_resp ($sock) {
    my $line = <$sock>;
    return undef unless defined $line;
    $line =~ s/\r?\n\z//;
    my $prefix = substr($line, 0, 1);
    my $body   = substr($line, 1);
    return $body           if $prefix eq '+';
    die "Redis error: $body" if $prefix eq '-';
    return int($body)      if $prefix eq ':';
    if ($prefix eq '$') {
        my $len = int($body);
        return undef if $len < 0;
        my $data = '';
        read($sock, $data, $len) if $len > 0;
        read($sock, my $crlf, 2);
        return $data;
    }
    if ($prefix eq '*') {
        my $cnt = int($body);
        return undef if $cnt < 0;
        return [ map { _read_resp($sock) } (1 .. $cnt) ];
    }
    return $body;
}

1;
