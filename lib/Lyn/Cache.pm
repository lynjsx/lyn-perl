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

# The keys in the store (never the values), for Lyn Studio: [{ key, bytes, expires_at }], or undef when the store can't
# list them. Entries kept from flush() are left out: what they hold isn't cached.
sub entries ($class, $limit = 200) {
    my $s = $class->store;
    return $s->can('entries') ? $s->entries($limit) : undef;
}

# Whether an entry was put with `keep => 1`: it says that a session was signed out, or that a nonce was used
sub is_kept ($class, $key) {
    my $s = $class->store;
    return $s->can('is_kept') && $s->is_kept($key) ? 1 : 0;
}

# Counts a hit on $key in a store shared by several processes: 1 within $max per $per seconds, 0 above it, undef when
# there is no such store or it can't be reached (the caller's own count still applies then).
sub within_limit ($class, $key, $max, $per) {
    my $s = $class->store;
    return undef if $s->isa('Lyn::Cache::MemoryStore') || !$s->can('increment');
    my $window = $per > 1 ? int($per) : 1;
    utf8::encode($key) if $key =~ /[^\x00-\xff]/;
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

sub entries ($self, $limit = 200) {
    my ($d, $now) = ($self->{data}, time());
    my @keys = sort grep { !$d->{$_}{keep} && (!defined($d->{$_}{exp}) || $now <= $d->{$_}{exp}) } keys %$d;
    splice @keys, $limit if @keys > $limit;
    return [ map { { key => $_, bytes => length(eval { $JSON->encode($d->{$_}{val}) } // ''), expires_at => $d->{$_}{exp} } } @keys ];
}

sub is_kept ($self, $key) { return defined($self->get($key)) && $self->{data}{$key}{keep} ? 1 : 0 }

package Lyn::Cache::FileStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);
use File::Basename ();
use File::Path qw(make_path);
use File::Spec;
use Fcntl ();

sub new ($class, $dir) {
    make_path($dir, { mode => 0700 }) unless -d $dir;
    return bless { dir => $dir }, $class;
}

sub _path ($self, $key) {
    my $k = "$key";
    utf8::encode($k) if $k =~ /[^\x00-\xff]/;    # (sha1_hex takes bytes)
    return File::Spec->catfile($self->{dir}, sha1_hex($k) . '.cache');
}

# The entries that say which sign-ins were ended. One that is there and can't be read counts: the sign-in is refused.
my $ENDED = qr/\Alyn:revoked(?:-user)?:/;

sub get ($self, $key) {
    my ($val, $is_over) = $self->_value($key);
    return $val if defined $val || $is_over || $key !~ $ENDED;
    my $p = $self->_path($key);
    return undef if !stat($p) && $!{ENOENT};
    warn "[lyn] Sign-ins are refused, because $p says which were ended and can't be read\n";
    return 9_007_199_254_740_991;    # later than any of them was made
}

# (the value, and whether it has expired: its file may stay, where this user may not delete it)
sub _value ($self, $key) {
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
        return (undef, 1);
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
    print $fh $JSON->encode({ key => "$key", val => $val, exp => $exp, ($opts{keep} ? (keep => 1) : ()) });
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

sub _record ($self, $file) {
    open my $fh, '<:raw', File::Spec->catfile($self->{dir}, $file) or return undef;
    local $/;
    my $rec = eval { $JSON->decode(<$fh> // '') };
    return undef unless ref($rec) eq 'HASH';
    return defined($rec->{exp}) && time() > $rec->{exp} ? undef : $rec;
}

# (a file that an older Lyn wrote doesn't say its key, and isn't listed)
sub entries ($self, $limit = 200) {
    opendir my $dh, $self->{dir} or die "Cannot read the cache directory: $!\n";
    my @out;
    while (@out < $limit && defined(my $f = readdir $dh)) {
        next unless $f =~ /\.cache\z/;
        my $rec = $self->_record($f) or next;
        next if $rec->{keep} || !defined $rec->{key};
        push @out, { key => $rec->{key}, bytes => (-s File::Spec->catfile($self->{dir}, $f)) // 0, expires_at => $rec->{exp} };
    }
    closedir $dh;
    return [ sort { $a->{key} cmp $b->{key} } @out ];
}

sub is_kept ($self, $key) { return (($self->_record(File::Basename::basename($self->_path($key))) // {})->{keep}) ? 1 : 0 }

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
    $self->_keep($key, $opts{ttl}) if $opts{keep};
    return $val;
}

# The keys put with `keep => 1`, by the time they expire: a sorted set, so that the expired ones can be taken out
sub _kept_name ($self) { return "$self->{prefix}lyn:kept" }

sub _keep ($self, $key, $ttl) {
    my $now = int(time());
    $self->pipeline(
        [ 'ZREMRANGEBYSCORE', $self->_kept_name, '-inf', $now - 1 ],
        [ 'ZADD', $self->_kept_name, defined($ttl) && $ttl > 0 ? $now + int($ttl) + 1 : '+inf', $key ],
    );
    return;
}

# (the names an older version kept without noting it)
my $KEPT_NAMES = qr/\Alyn:(?:revoked|revoked-user|svc-nonce):/;

sub is_kept ($self, $key) {
    return 1 if $key =~ $KEPT_NAMES || $key eq 'lyn:kept';
    return defined $self->command('ZSCORE', $self->_kept_name, $key) ? 1 : 0;
}

# Each key below the prefix that isn't kept, in lists of some hundred
sub _each_batch ($self, $cb) {
    my $prefix = $self->{prefix};
    my %kept = map { $_ => 1 } @{ $self->command('ZRANGE', $self->_kept_name, 0, -1) // [] };
    my $cursor = 0;
    my %seen;
    do {
        ($cursor, my $names) = @{ $self->command('SCAN', $cursor, 'MATCH', ($prefix =~ s/([*?\[\]\\])/\\$1/gr) . '*', 'COUNT', 500) };
        my @names = grep {
            my $key = substr($_, length $prefix);
            !$seen{$_}++ && !$kept{$key} && $key !~ $KEPT_NAMES && $key ne 'lyn:kept';
        } @$names;
        return if @names && !$cb->(\@names);
    } while ($cursor ne '0');
    return;
}

sub entries ($self, $limit = 200) {
    my @names;
    $self->_each_batch(sub ($some) { push @names, @$some; return @names < $limit });
    splice @names, $limit if @names > $limit;
    return [] unless @names;
    my @info = $self->pipeline(map { ([ 'STRLEN', $_ ], [ 'PTTL', $_ ]) } @names);
    my $now  = time();
    my @out;
    for my $name (@names) {
        my ($bytes, $ttl) = splice @info, 0, 2;
        next if $ttl == -2;    # (expired meanwhile)
        push @out, { key => substr($name, length $self->{prefix}), bytes => $bytes, expires_at => $ttl < 0 ? undef : $now + $ttl / 1000 };
    }
    return [ sort { $a->{key} cmp $b->{key} } @out ];
}

sub remember ($self, $key, $cb, %opts) {
    my $v = $self->get($key);
    return $v if defined $v;
    return $self->put($key, $cb->(), %opts);
}

sub add ($self, $key, $val, %opts) {
    my $ttl = int($opts{ttl} // 0);
    my $res = $self->command('SET', $self->{prefix} . $key, $JSON->encode($val), 'NX', ($ttl > 0 ? ('EX', $ttl) : ()));
    return 0 unless defined $res;
    $self->_keep($key, $opts{ttl}) if $opts{keep};
    return 1;
}

sub increment ($self, $key, $by = 1, %opts) {
    my $k   = $self->{prefix} . $key;
    my $res = $self->command('INCRBY', $k, int($by));
    $self->command('EXPIRE', $k, int($opts{ttl})) if defined($opts{ttl}) && $opts{ttl} > 0;
    return int($res);
}

sub forget ($self, $key) { $self->command('DEL', $self->{prefix} . $key); return 1; }

# Deletes every key below the prefix, except the kept ones (see MemoryStore)
sub flush ($self) {
    die "Lyn::Cache: a RedisStore without a prefix can't be flushed: it would empty the whole Redis database\n" unless length $self->{prefix};
    $self->_each_batch(sub ($names) { $self->command('DEL', @$names); return 1 });
    return 1;
}

sub command ($self, @parts) { return ($self->pipeline(\@parts))[0] }

# Several commands over one connection; their replies in order
sub pipeline ($self, @commands) {
    my $sock = IO::Socket::INET->new(
        PeerHost => $self->{host},
        PeerPort => $self->{port},
        Proto    => 'tcp',
        Timeout  => $self->{timeout},
    );
    require Lyn::Errors;
    my $why = Lyn::Errors::connect_problem($sock);
    die "Redis connect failed ($self->{host}:$self->{port}): $why\n" if defined $why;
    local $SIG{PIPE} = 'IGNORE';    # (a server that goes away is an error here, not the end of the app)
    binmode($sock, ':raw');
    # Connect timeout alone is not enough: a stalled server would block reads forever
    my $tv = pack('l!l!', int($self->{timeout}) || 2, 0);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_RCVTIMEO(), $tv);
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_SNDTIMEO(), $tv);
    if (defined($self->{password}) && length($self->{password})) {
        _send_resp($sock, 'AUTH', $self->{password});
        _read_resp($sock);
    }
    my @replies;
    while (my @some = splice @commands, 0, 200) {    # (all at once, both sides could wait for the other to read)
        _send_resp($sock, @$_) for @some;
        push @replies, _read_resp($sock) for @some;
    }
    close $sock;
    return @replies;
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
