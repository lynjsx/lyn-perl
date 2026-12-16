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
    return $self->{mgr}->update_progress(
        $self->{rec}{id},
        percent => $pct,
        message => $message,
        status  => $pct >= 100 ? 'completed' : 'running',
        extra   => $extra,
    );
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
use Lyn::Runtime::LiveHub;

sub new ($class, %opts) {
    my $self = bless {
        storage_dir => $opts{storage_dir},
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
    };
    return $self;
}

sub dispatch ($self, $name, $payload = {}, %opts) {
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
    $self->_persist($rec);
    $self->_publish($rec);
    return $id;
}

sub update_progress ($self, $id, %opts) {
    my $rec = $self->{jobs}{$id} or return undef;
    $rec->{percent} = $opts{percent} if defined $opts{percent};
    $rec->{message} = $opts{message} if defined $opts{message};
    $rec->{status}  = $opts{status}  if defined $opts{status};
    $rec->{extra}   = $opts{extra}   if defined $opts{extra};
    $self->_persist($rec);
    $self->_publish($rec);
    return $rec;
}

sub progress ($self, $id) {
    my $rec = $self->{jobs}{$id} or return undef;
    return {
        id       => $rec->{id},
        name     => $rec->{name},
        status   => $rec->{status},
        percent  => $rec->{percent},
        message  => $rec->{message},
        attempts => $rec->{attempts},
        error    => $rec->{error},
        result   => $rec->{result},
    };
}

sub work_next ($self, %opts) {
    my $now = $opts{now} // time();
    my $rec;
    for my $jid (@{ $self->{order} }) {
        my $j = $self->{jobs}{$jid};
        if ($j && $j->{status} eq 'queued' && $j->{available_at} <= $now) {
            $rec = $j;
            last;
        }
    }
    return undef unless $rec;

    $rec->{status} = 'running';
    $rec->{attempts}++;
    $self->_persist($rec);
    $self->_publish($rec);

    my $spec = $self->{handlers}{ $rec->{name} };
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

sub failed_jobs ($self) {
    return [ grep { $_->{status} eq 'failed' } values %{ $self->{jobs} } ];
}

sub _fail ($self, $rec, $msg) {
    $rec->{error} = "$msg";
    if ($rec->{attempts} < $rec->{max_attempts}) {
        $rec->{status}       = 'queued';
        $rec->{available_at} = time() + (2 ** $rec->{attempts});
        $rec->{message}      = "Retry $rec->{attempts}/$rec->{max_attempts}: $msg";
    } else {
        $rec->{status}  = 'failed';
        $rec->{message} = "Failed: $msg";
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
    return unless defined $self->{storage_dir};
    my $path = File::Spec->catfile($self->{storage_dir}, "$rec->{id}.json");
    # Payloads may hold PII or secrets: owner-only file, written atomically via rename
    my $tmp = "$path.tmp$$";
    sysopen(my $fh, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_TRUNC(), 0600) or die "Queue persist failed: $!";
    binmode($fh, ':raw');
    print $fh $JSON->encode($rec);
    close $fh;
    rename($tmp, $path) or die "Queue persist failed: $!";
}

sub _load_persisted ($self) {
    opendir my $dh, $self->{storage_dir} or return;
    for my $f (sort grep { /\Ajob_[A-Za-z0-9]+\.json\z/ } readdir($dh)) {
        open my $fh, '<:raw', File::Spec->catfile($self->{storage_dir}, $f) or next;
        local $/;
        my $raw = <$fh>;
        close $fh;
        my $rec = eval { $JSON->decode($raw) };
        next unless ref($rec) eq 'HASH' && defined $rec->{id};
        $self->{jobs}{ $rec->{id} } = $rec;
        push @{ $self->{order} }, $rec->{id};
    }
    closedir $dh;
}

1;
