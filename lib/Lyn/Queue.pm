package Lyn::Queue;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use File::Spec;
use JSON::PP ();
use Lyn::Runtime::LiveHub;

my $JSON = JSON::PP->new->utf8(1)->allow_nonref(1);
our $MANAGER;

sub manager ($class) {
    $MANAGER //= Lyn::Queue::Manager->new;
    return $MANAGER;
}

sub use_directory ($class, $dir) {
    $MANAGER = Lyn::Queue::Manager->new(storage_dir => $dir);
    return $MANAGER;
}

sub define ($class, $name, $cb, %opts) { $class->manager->define($name, $cb, %opts) }
sub dispatch ($class, $name, $p = {}, %o) { $class->manager->dispatch($name, $p, %o) }
sub progress ($class, $id)             { $class->manager->progress($id) }
sub work_next ($class, %opts)          { $class->manager->work_next(%opts) }
sub work_all ($class, %opts)           { $class->manager->work_all(%opts) }
sub stats ($class)                     { $class->manager->stats }
sub failed_jobs ($class)               { $class->manager->failed_jobs }
sub retry ($class, $id)                { $class->manager->retry($id) }
sub forget ($class, $id)               { $class->manager->forget($id) }
sub jobs ($class, $limit = 50)         { $class->manager->jobs($limit) }
sub counts ($class)                    { $class->manager->counts }
sub recent_progress ($class, $n = 25)  { $class->manager->recent_progress($n) }
sub reset ($class)                     { $MANAGER = Lyn::Queue::Manager->new; return 1; }

package Lyn::Queue::JobContext;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub new ($class, $mgr, $rec) {
    return bless { mgr => $mgr, rec => $rec }, $class;
}

sub id ($self)       { $self->{rec}{id} }
sub name ($self)     { $self->{rec}{name} }
sub payload ($self)  { $self->{rec}{payload} }
sub attempts ($self) { $self->{rec}{attempts} }

sub progress ($self, $percent, $message = undef, $extra = undef) {
    my $pct = int($percent // 0);
    $pct = 0   if $pct < 0;
    $pct = 100 if $pct > 100;
    $self->{mgr}->update_progress(
        $self->{rec}{id},
        percent => $pct,
        message => $message,
        status  => $pct >= 100 ? 'completed' : 'running',
        extra   => $extra,
    );
    return $pct;    # (often a handler's last statement, so its result: the record itself can't hold itself)
}

package Lyn::Queue::Manager;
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
use Lyn::Env;
use Lyn::Runtime::LiveHub;

sub new ($class, %opts) {
    my $self = bless {
        storage_dir => $opts{storage_dir},
        lease       => $opts{lease} // 300,    # seconds a worker holds a job; its progress() calls renew it
        handlers    => {},
        jobs        => {},
        order       => [],
        seq         => 0,
    }, $class;
    if (defined $self->{storage_dir}) {
        make_path($self->{storage_dir}, { mode => 0700 }) unless -d $self->{storage_dir};
        $self->_load_persisted;
    }
    return $self;
}

sub define ($self, $name, $cb, %opts) {
    $self->{handlers}{$name} = {
        handler      => $cb,
        max_attempts => int($opts{max_attempts} // 3),
        lease        => $opts{lease},
    };
    return $self;
}

sub dispatch ($self, $name, $payload = {}, %opts) {
    # `unique => $key`: while a job with this key is queued or running, dispatching again gives its id
    if (defined(my $key = $opts{unique})) {
        return $self->_locked(sub {
            $self->_load_persisted if defined $self->{storage_dir};
            for my $jid (@{ $self->{order} }) {
                my $rec = $self->{jobs}{$jid} or next;
                $rec = $self->_read_job("$jid.json") // next if defined $self->{storage_dir};
                return $jid if ($rec->{unique_key} // '') eq "$key" && $rec->{status} =~ /\A(?:queued|running)\z/;
            }
            my %o = %opts;
            delete $o{unique};
            my $id = $self->dispatch($name, $payload, %o);
            $self->{jobs}{$id}{unique_key} = "$key";
            $self->_persist($self->{jobs}{$id});
            return $id;
        });
    }
    $self->{seq}++;
    # 96 random bits: job ids double as live channel names (`job:<id>`), so they must not be guessable
    require Lyn::Auth;
    my $id   = 'job_' . unpack('H*', Lyn::Auth->random_bytes(12));
    my $spec = $self->{handlers}{$name};
    my $now  = time();
    my $rec  = {
        id           => $id,
        name         => "$name",
        payload      => $payload,
        status       => 'queued',
        percent      => 0,
        message      => 'Queued',
        attempts     => 0,
        max_attempts => int($opts{max_attempts} // ($spec ? $spec->{max_attempts} : 3)),
        available_at => $now + ($opts{delay} // 0),
        created_at   => $now,
        error        => undef,
        result       => undef,
    };
    $self->{jobs}{$id} = $rec;
    push @{ $self->{order} }, $id;
    if (!eval { $self->_persist($rec); 1 }) {
        # (the caller hears that it wasn't dispatched: then it isn't here either)
        my $err = $@;
        delete $self->{jobs}{$id};
        @{ $self->{order} } = grep { $_ ne $id } @{ $self->{order} };
        die $err;
    }
    $self->_publish($rec);
    return $id;
}

sub update_progress ($self, $id, %opts) {
    my $rec = $self->{jobs}{$id} or return undef;
    $rec->{percent} = $opts{percent} if defined $opts{percent};
    $rec->{message} = $opts{message} if defined $opts{message};
    $rec->{status}  = $opts{status}  if defined $opts{status};
    $rec->{extra}   = $opts{extra}   if defined $opts{extra};
    $rec->{tracked} = 1;    # (its handler reports progress: Studio lists it)
    $rec->{reserved_until} = time() + $self->_lease_of($rec) if $rec->{status} eq 'running';    # (the worker is alive)
    $self->_persist($rec);
    $self->_publish($rec);
    return $rec;
}

sub progress ($self, $id) {
    # A worker process (`lynp queue:work`) runs the job and writes its file: that file is the job's progress
    if (defined($self->{storage_dir}) && defined($id) && $id =~ /\Ajob_[0-9a-f]+\z/) {
        if (my $disk = $self->_read_job("$id.json")) {
            if (my $mine = $self->{jobs}{$id}) { %$mine = %$disk; }    # (in place: a running job holds its record)
            else { $self->{jobs}{$id} = $disk; push @{ $self->{order} }, $id; }
        }
    }
    my $rec = $self->{jobs}{$id // ''} or return undef;
    # Browsers get this (job_progress, the live channels), while developing too. An error text may name hosts, paths or
    # values, so it only says that the job failed. failed_jobs(), Studio and the log have the text.
    my ($error, $message) = @$rec{qw(error message)};
    if (defined $error) {
        $error   = 'The job failed';
        $message = $rec->{status} eq 'failed' ? 'Failed' : "Retry $rec->{attempts}/$rec->{max_attempts}";
    }
    return {
        id       => $rec->{id},
        name     => $rec->{name},
        status   => $rec->{status},
        percent  => $rec->{percent},
        message  => $message,
        attempts => $rec->{attempts},
        error    => $error,
        result   => $rec->{result},
    };
}

sub work_next ($self, %opts) {
    my $now = $opts{now} // time();
    my $rec = $self->_reserve($now);
    if (!$rec && defined $self->{storage_dir}) {
        $self->_load_persisted;    # jobs other processes dispatched since
        $rec = $self->_reserve($now);
    }
    return undef unless $rec;
    $self->_publish($rec);

    my $spec = $self->{handlers}{ $rec->{name} } // _builtin($rec->{name});
    return $self->_fail($rec, "No job handler defined for '$rec->{name}'") unless $spec;

    my $ctx = Lyn::Queue::JobContext->new($self, $rec);
    my $res = eval { $spec->{handler}->($rec->{payload}, $ctx) };
    if (my $err = $@) {
        $err =~ s/\s+at\s+\S+\s+line\s+\d+\.\s*\z//;
        return $self->_fail($rec, "$err");
    }

    $rec->{status}  = 'completed';
    $rec->{percent} = 100;
    $rec->{message} = 'Completed' if $rec->{message} eq 'Queued';
    $rec->{result}  = $res;
    $rec->{error}   = undef;
    $self->_persist($rec);
    $self->_publish($rec);
    return $rec;
}

# The next due job, marked running. Workers sharing a directory each hold their own copy of the queue, so the
# job's file decides, under a lock: of two workers that see the same job, one runs it.
sub _reserve ($self, $now) {
    for my $jid (@{ $self->{order} }) {
        my $rec = $self->{jobs}{$jid};
        next unless $rec && $self->_due($rec, $now);
        my $lock;
        if (defined $self->{storage_dir}) {
            my $path = File::Spec->catfile($self->{storage_dir}, '.lock');
            sysopen($lock, $path, Fcntl::O_RDWR() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600) or die "Queue lock failed: $!";
            flock($lock, Fcntl::LOCK_EX()) or die "Queue lock failed: $!";
            my $disk = $self->_read_job("$jid.json");
            if (!$disk) {    # removed meanwhile
                $rec->{status} = 'removed';
                next;
            }
            if ($disk->{status} ne $rec->{status} || $disk->{attempts} != $rec->{attempts}
                || ($disk->{reserved_until} // 0) != ($rec->{reserved_until} // 0)) {
                %$rec = %$disk;
                next unless $self->_due($rec, $now);
            }
        }
        if ($rec->{status} eq 'running' && $rec->{attempts} >= $rec->{max_attempts}) {
            @$rec{qw(status error message failed_at)} = ('failed', 'The worker stopped before the job ended (its lease expired)', 'Failed', $now);
            $self->_persist($rec);
            $self->_publish($rec);
            next;
        }
        $rec->{status} = 'running';
        $rec->{attempts}++;
        $rec->{reserved_at}    = $now;
        $rec->{reserved_by}    = "pid $$";
        $rec->{reserved_until} = $now + $self->_lease_of($rec);
        $self->_persist($rec);
        return $rec;
    }
    return undef;
}

# Lyn's own jobs: `lyn.mail` sends what Lyn::Mail->deliver(queue => 1) dispatched
sub _builtin ($name) {
    return undef unless $name eq 'lyn.mail';
    require Lyn::Mail;
    return { handler => sub ($msg, $job) { Lyn::Mail->deliver_queued($msg) }, max_attempts => 3 };
}

sub _lease_of ($self, $rec) {
    my $spec = $self->{handlers}{ $rec->{name} };
    return ($spec && $spec->{lease}) || $self->{lease};
}

# A job that can start now: queued and due, or running on a lease its worker let expire (the worker died)
sub _due ($self, $rec, $now) {
    return 1 if $rec->{status} eq 'queued' && $rec->{available_at} <= $now;
    return $rec->{status} eq 'running' && defined($rec->{reserved_until}) && $rec->{reserved_until} < $now ? 1 : 0;
}

sub _locked ($self, $cb) {
    return $cb->() unless defined $self->{storage_dir};
    my $path = File::Spec->catfile($self->{storage_dir}, '.lock');
    sysopen(my $lock, $path, Fcntl::O_RDWR() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600) or die "Queue lock failed: $!";
    flock($lock, Fcntl::LOCK_EX()) or die "Queue lock failed: $!";
    my @r = $cb->();
    close $lock;
    return $r[0];
}

# A failed job queued again, with its attempts from 0; `all` for every failed job. The ids queued again.
sub retry ($self, $id) {
    return $self->_locked(sub {    # (of two retries of a job, one queues it)
        $self->_load_persisted if defined $self->{storage_dir};
        my @ids = $id eq 'all' ? map { $_->{id} } @{ $self->failed_jobs } : ($id);
        my @done;
        for my $jid (@ids) {
            my $rec = $self->{jobs}{$jid} or next;
            $rec = $self->_read_job("$jid.json") // $rec if defined $self->{storage_dir};
            next unless $rec->{status} eq 'failed';
            @$rec{qw(status attempts available_at message error percent)} = ('queued', 0, time(), 'Queued', undef, 0);
            delete @$rec{qw(failed_at reserved_at reserved_by)};
            $self->{jobs}{$jid} = $rec;
            $self->_persist($rec);
            $self->_publish($rec);
            push @done, $jid;
        }
        return \@done;
    });
}

# Removes a failed job for good; `all` for every failed job. The ids removed.
sub forget ($self, $id) {
    return $self->_locked(sub {
        $self->_sync;
        my @done;
        for my $jid ($id eq 'all' ? map { $_->{id} } @{ $self->failed_jobs } : ($id)) {
            my $rec = $self->{jobs}{$jid} or next;
            next unless $rec->{status} eq 'failed';
            unlink File::Spec->catfile($self->{storage_dir}, "$jid.json") if defined $self->{storage_dir};
            delete $self->{jobs}{$jid};
            push @done, $jid;
        }
        my %gone = map { $_ => 1 } @done;
        $self->{order} = [ grep { !$gone{$_} } @{ $self->{order} } ] if @done;
        return \@done;
    });
}

# The jobs that wait or run, the next one first
sub jobs ($self, $limit = 50) {
    $self->_sync;
    my @open = grep { $_ && $_->{status} =~ /\A(?:queued|running)\z/ } map { $self->{jobs}{$_} } @{ $self->{order} };
    @open = sort { ($a->{status} eq 'queued') <=> ($b->{status} eq 'queued') || $a->{available_at} <=> $b->{available_at} } @open;
    splice @open, $limit if @open > $limit;
    return \@open;
}

# How many jobs wait (pending), wait for their time (delayed), run (reserved) or failed
sub counts ($self) {
    $self->_sync;
    my %n = (pending => 0, delayed => 0, reserved => 0, failed => 0);
    my $now = time();
    for my $rec (grep { defined } map { $self->{jobs}{$_} } @{ $self->{order} }) {
        my $as = $rec->{status} eq 'queued' ? ($rec->{available_at} > $now ? 'delayed' : 'pending')
            : $rec->{status} eq 'running' ? 'reserved' : $rec->{status} eq 'failed' ? 'failed' : next;
        $n{$as}++;
    }
    return \%n;
}

# The jobs that reported progress, the last one first
sub recent_progress ($self, $limit = 25) {
    $self->_sync;
    my @jobs = sort { ($b->{updated_at} // 0) <=> ($a->{updated_at} // 0) } grep { $_ && $_->{tracked} } map { $self->{jobs}{$_} } @{ $self->{order} };
    splice @jobs, $limit if @jobs > $limit;
    return \@jobs;
}

# What other processes did with the jobs of a shared directory. A completed job doesn't change again.
sub _sync ($self) {
    return unless defined $self->{storage_dir};
    $self->_load_persisted;
    my @order;
    for my $jid (@{ $self->{order} }) {
        my $rec = $self->{jobs}{$jid} or next;
        if ($rec->{status} ne 'completed') {
            my $disk = $self->_read_job("$jid.json");
            if (!$disk) {    # removed meanwhile
                delete $self->{jobs}{$jid};
                next;
            }
            %$rec = %$disk;    # (in place: a running job holds its record)
        }
        push @order, $jid;
    }
    $self->{order} = \@order;
    return;
}

sub work_all ($self, %opts) {
    my @ran;
    while (my $j = $self->work_next(%opts)) {
        push @ran, $j;
    }
    return \@ran;
}

sub stats ($self) {
    my @all = map { $self->{jobs}{$_} } @{ $self->{order} };
    my $start = @all > 25 ? @all - 25 : 0;
    my @recent = @all ? reverse(@all[$start .. $#all]) : ();
    return {
        queued    => scalar(grep { $_->{status} eq 'queued' }    @all),
        running   => scalar(grep { $_->{status} eq 'running' }   @all),
        completed => scalar(grep { $_->{status} eq 'completed' } @all),
        failed    => scalar(grep { $_->{status} eq 'failed' }    @all),
        recent    => \@recent,
    };
}

# The failed jobs, the last one first
sub failed_jobs ($self) {
    $self->_sync;
    return [ sort { ($b->{failed_at} // 0) <=> ($a->{failed_at} // 0) || $a->{id} cmp $b->{id} }
        grep { $_->{status} eq 'failed' } values %{ $self->{jobs} } ];
}

sub _fail ($self, $rec, $msg) {
    $rec->{error} = "$msg";
    if ($rec->{attempts} < $rec->{max_attempts}) {
        $rec->{status}       = 'queued';
        $rec->{available_at} = time() + (2 ** $rec->{attempts});
        $rec->{message}      = "Retry $rec->{attempts}/$rec->{max_attempts}: $msg";
    } else {
        $rec->{status}    = 'failed';
        $rec->{message}   = "Failed: $msg";
        $rec->{failed_at} = time();
    }
    $self->_persist($rec);
    $self->_publish($rec);
    return $rec;
}

sub _publish ($self, $rec) {
    Lyn::Runtime::LiveHub->global->notify("job:$rec->{id}", $self->progress($rec->{id}));
    Lyn::Runtime::LiveHub->global->notify('jobs', {
        id      => $rec->{id},
        name    => $rec->{name},
        status  => $rec->{status},
        percent => $rec->{percent},
    });
}

sub _persist ($self, $rec) {
    $rec->{updated_at} = time();
    return unless defined $self->{storage_dir};
    my $path = File::Spec->catfile($self->{storage_dir}, "$rec->{id}.json");
    # Payloads may hold PII or secrets: owner-only file, written atomically via rename
    require Lyn::Auth;
    my $tmp = "$path.tmp$$." . unpack('H*', Lyn::Auth->random_bytes(8));
    sysopen(my $fh, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600) or die "Queue persist failed: $!";
    binmode($fh, ':raw');
    print $fh $JSON->encode($rec);
    close $fh;
    rename($tmp, $path) or die "Queue persist failed: $!";
}

sub _load_persisted ($self) {
    opendir my $dh, $self->{storage_dir} or do {
        return if $!{ENOENT};    # (nothing was dispatched yet)
        die "Can't read the queue's folder $self->{storage_dir}: $!\n";
    };
    my @new = map { $self->_read_job($_) // () } grep { /\Ajob_[A-Za-z0-9]+\.json\z/ && !exists $self->{jobs}{ substr($_, 0, -5) } } readdir($dh);
    closedir $dh;
    # (in the order they were dispatched: their ids are random)
    my $at = sub ($rec) { $rec->{created_at} // 0 };
    for my $rec (sort { $at->($a) <=> $at->($b) || $a->{id} cmp $b->{id} } @new) {
        $self->{jobs}{ $rec->{id} } = $rec;
        push @{ $self->{order} }, $rec->{id};
    }
}

# The job in a file, or undef. Its id must be the file's name: it becomes a file name again when it is saved.
sub _read_job ($self, $file) {
    open my $fh, '<:raw', File::Spec->catfile($self->{storage_dir}, $file) or return undef;
    local $/;
    my $rec = eval { $JSON->decode(<$fh> // '') };
    return ref($rec) eq 'HASH' && defined($rec->{id}) && "$rec->{id}.json" eq $file ? $rec : undef;
}

1;
