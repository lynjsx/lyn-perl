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

# Stores the value only when the key is absent: true for exactly one caller, also across the processes sharing a
# FileStore or RedisStore. What single-use tokens and nonces need (a get followed by a put lets two through).
sub add ($class, $key, $val, %opts) {
    my $s = $class->store;
    return $s->add($key, $val, %opts) if $s->can('add');
    return 0 if defined $s->get($key);
    $s->put($key, $val, %opts);
    return 1;
}
sub flush ($class)                         { $class->store->flush }

# Counts a hit on $key in a store shared by several processes: 1 within $max per $per seconds, 0 above it, undef when
# there is no such store or it can't be reached (the caller's own count still applies then).
sub within_limit ($class, $key, $max, $per) {
    my $s = $class->store;
    return undef if $s->isa('Lyn::Cache::MemoryStore') || !$s->can('increment');
    my $window = $per > 1 ? int($per) : 1;
    my $n = eval { $s->increment('lyn:limit:' . sha1_hex($key) . ':' . int(time() / $window), 1, ttl => 2 * $window) };
    return defined($n) ? ($n <= $max ? 1 : 0) : undef;
}

package Lyn::Cache::MemoryStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Time::HiRes qw(time);

sub new ($class) { bless { data => {}, writes => 0 }, $class }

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
    $self->{data}{$key} = { val => $val, exp => $exp, keep => $opts{keep} ? 1 : 0 };
    # Entries nobody reads again (nonces, per-visitor keys) would otherwise stay for the life of the process
    if (++$self->{writes} >= 1000) {
        $self->{writes} = 0;
        my $now = time();
        my $d   = $self->{data};
        delete @$d{ grep { defined($d->{$_}{exp}) && $now > $d->{$_}{exp} } keys %$d };
    }
    return $val;
}

sub add ($self, $key, $val, %opts) {
    return 0 if defined $self->get($key);
    $self->put($key, $val, %opts);
    return 1;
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

# Entries put with `keep => 1` (session revocations, used nonces) survive: emptying the cache must not make a
# signed-out session valid again.
sub flush ($self) {
    my $d = $self->{data};
    delete @$d{ grep { !$d->{$_}{keep} } keys %$d };
    return 1;
}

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
    # A new file under an unpredictable name (O_EXCL): never one, or a symlink, that was put there beforehand
    require Lyn::Auth;
    my $tmp  = "$path.tmp$$." . unpack('H*', Lyn::Auth->random_bytes(8));
    sysopen(my $fh, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600) or die "Cache write error: $!";
    binmode($fh, ':raw');
    print $fh $JSON->encode({ val => $val, exp => $exp, ($opts{keep} ? (keep => 1) : ()) });
    close $fh or die "Cache write error: $!";
    rename($tmp, $path) or die "Cache write error: $!";
    $self->{writes}++;
    $self->_prune unless $self->{locked};
    return $val;
}

# Every thousand writes, some of the files are looked at and expired ones removed: those nobody asks for again
# (counters, nonces) would pile up otherwise
sub _prune ($self) {
    return if ($self->{writes} // 0) < 1000;
    $self->{writes} = 0;
    opendir my $dh, $self->{dir} or return;
    my @f = grep { /\.cache\z/ } readdir $dh;
    closedir $dh;
    my $from = @f > 2000 ? int(rand(@f)) : 0;
    $self->_locked(sub {
        for my $i ($from .. $from + ($#f < 1999 ? $#f : 1999)) {
            my $p = File::Spec->catfile($self->{dir}, $f[$i % @f]);
            open my $fh, '<:raw', $p or next;
            local $/;
            my $rec = eval { $JSON->decode(<$fh> // '') };
            unlink $p if ref($rec) eq 'HASH' && defined($rec->{exp}) && time() > $rec->{exp} + 1;
        }
    }) if @f;
    return;
}

sub remember ($self, $key, $cb, %opts) {
    my $v = $self->get($key);
    return $v if defined $v;
    return $self->put($key, $cb->(), %opts);
}

# One process at a time, through a lock file in the cache directory
sub _locked ($self, $cb) {
    my $path = File::Spec->catfile($self->{dir}, '.lock');
    sysopen(my $fh, $path, Fcntl::O_RDWR() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600) or die "Cache lock error: $!";
    flock($fh, Fcntl::LOCK_EX()) or die "Cache lock error: $!";
    local $self->{locked} = 1;
    return $cb->();    # closing $fh releases the lock, also when $cb dies
}

sub increment ($self, $key, $by = 1, %opts) {
    my $n = $self->_locked(sub { $self->put($key, ($self->get($key) // 0) + $by, %opts) });
    $self->_prune;
    return $n;
}

sub add ($self, $key, $val, %opts) {
    my $new = $self->_locked(sub {
        return 0 if defined $self->get($key);
        $self->put($key, $val, %opts);
        return 1;
    });
    $self->_prune;
    return $new;
}

sub forget ($self, $key) { my $p = $self->_path($key); unlink $p if -f $p; return 1; }

# Keeps the live `keep => 1` entries (see MemoryStore)
sub flush ($self) {
    opendir my $dh, $self->{dir} or return 1;
    for my $f (readdir $dh) {
        next unless $f =~ /\.cache\z/;
        my $p = File::Spec->catfile($self->{dir}, $f);
        if (open my $fh, '<:raw', $p) {
            local $/;
            my $rec = eval { $JSON->decode(<$fh> // '') };
            next if ref($rec) eq 'HASH' && $rec->{keep} && (!defined($rec->{exp}) || time() <= $rec->{exp});
        }
        unlink $p;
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

sub add ($self, $key, $val, %opts) {
    my $ttl = int($opts{ttl} // 0);
    my $res = $self->command('SET', $self->{prefix} . $key, $JSON->encode($val), 'NX', ($ttl > 0 ? ('EX', $ttl) : ()));
    return defined($res) ? 1 : 0;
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

# A reply that is missing or cut off (timeout, closed connection) is an error, never "no such key": the session
# revocation check must not read a stalled Redis as "not revoked".
sub _read_resp ($sock) {
    my $line = <$sock>;
    die "Redis error: no reply\n" unless defined($line) && $line =~ s/\r?\n\z//;
    my $prefix = substr($line, 0, 1);
    my $body   = substr($line, 1);
    return $body           if $prefix eq '+';
    die "Redis error: $body" if $prefix eq '-';
    return int($body)      if $prefix eq ':';
    if ($prefix eq '$') {
        my $len = int($body);
        return undef if $len < 0;
        my $data = '';
        die "Redis error: incomplete reply\n" if $len > 0 && (read($sock, $data, $len) // 0) != $len;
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
