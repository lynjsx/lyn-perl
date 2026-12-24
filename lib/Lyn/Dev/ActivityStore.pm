package Lyn::Dev::ActivityStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# What Lyn Studio keeps itself so that its Activity pages have something to show: the last mails, and the last run of each
# scheduled task. In files in the cache folder (.lyn-cache/studio), because mail is mostly sent by `lynp queue:work` and
# tasks run in `lynp schedule:work`, which are other processes than the server.
#
# Mails hold sign-in and reset links and people's addresses, so nothing is kept unless all of this is so:
#
# - it isn't production;
# - on.json says so, for this machine and a time that isn't over. The server writes it when it starts, and each request
#   that Studio answers makes it last 24 hours from then. A process without LYN_ENV can't tell where it is, and a folder
#   copied to a server would go on collecting mail there;
# - the process is a web server or one of the `lynp` commands (keep_in), not a test run.
#
# Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than
# half a second.
use Digest::SHA ();
use Fcntl ();
use File::Spec;
use JSON::PP ();
use Sys::Hostname ();
use Time::HiRes ();
use Lyn::Dev::Mask;
use Lyn::Dev::PrivateDir;
use Lyn::Env;
use Lyn::Text;

use constant {
    SECONDS    => 86_400,
    MAILS      => 50,
    MAIL_BYTES => 8 * 1024 * 1024,
    BODY_BYTES => 256 * 1024,
    CHARACTERS => 1000,
    ITEMS      => 100,
    DIED       => q{The task's process ended before it finished},
};

our $KEEP_IN;    # the store of this process, once it keeps

my $JSON = JSON::PP->new->utf8(1)->canonical(1)->allow_nonref(1);
my $MARK = qr/\A([0-9]{16}-[0-9a-f]{8})-([0-9a-f]{40})\.run\z/;    # the file of a run that goes on: when it began, of which task

# From now on this process keeps mails and runs in $cache_dir, as long as keeping() finds that it may
sub keep_in ($class, $cache_dir) {
    return $KEEP_IN = defined($cache_dir) ? $class->new($cache_dir) : undef;
}

# The store of this process, or undef when it keeps nothing (which includes: any more)
sub keeping ($class) {
    my $store = $KEEP_IN // return undef;
    return undef if Lyn::Env->is_production || $class->is_test_run;
    return eval {
        local $SIG{__DIE__};
        my $on = $store->on;
        return undef unless $on && ($on->{machine} // '') eq _machine();
        if ($on->{until} <= time()) {
            $store->clear_mails;    # (nobody looks at them any more)
            return undef;
        }
        return Lyn::Dev::PrivateDir->is_private($store->dir) ? $store : undef;
    };
}

# For a request that a web server hands to the app: that process keeps, also each one of a server with several. (Starman,
# Plack and the others say who they are in the environment of a request; the one of a test doesn't.)
sub served ($class, $config, $env) {
    return if $KEEP_IN || !length($env->{SERVER_SOFTWARE} // '') || !$config->dev || !$config->studio || $config->is_production || $class->is_test_run;
    $class->keep_in($config->cache_dir)->start;
    return;
}

# The environment of tests, also when they start a server
sub is_test_run ($class) {
    return 1 if $ENV{HARNESS_ACTIVE};
    return grep({ lc($ENV{$_} // '') =~ /\A\s*test(?:ing)?\s*\z/ } qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)) ? 1 : 0;
}

# Why a task failed, for Studio: its message without secrets, or that it has none
sub reason ($class, $error) {
    my $shown = Lyn::Dev::Mask->error($error // '');
    return $shown =~ /\S/ ? $shown : 'The task failed';
}

# A key for each task that stays the same when another one is added or moved: its name, and which one of that name
sub task_keys ($class, $tasks) {
    my %seen;
    return [ map { my $name = Lyn::Text->bytes($_->{name}); Digest::SHA::sha1_hex("$name\n" . ++$seen{$name}) } @$tasks ];
}

sub new ($class, $cache_dir) { return bless { dir => File::Spec->catdir($cache_dir, 'studio') }, $class }

sub dir ($self) { return $self->{dir} }

sub _machine () { return Lyn::Text->chars(eval { Sys::Hostname::hostname() } // 'unknown') }

# What a server with Studio does when it starts
sub start ($self) {
    $self->renew;
    eval { $self->prune_mails; 1 } or return $self;
    return $self;
}

# { machine, until }, or undef
sub on ($self) {
    my $data = $self->_json('on.json') // return undef;
    return _is_number($data->{until}) ? $data : undef;
}

# Says that Studio is in use here, for the next 24 hours
sub renew ($self) {
    return if Lyn::Env->is_production;
    eval {
        local $SIG{__DIE__};
        my $ends = time() + SECONDS;
        my $was  = $self->on;
        # (a page makes several requests)
        return if $was && ($was->{machine} // '') eq _machine() && abs($was->{until} - $ends) < 60;
        $self->_write('on.json', { machine => _machine(), until => $ends }) if Lyn::Dev::PrivateDir->ensure($self->{dir});
    };
    return;
}

# ------------------------------------------------------------------------------------------------
# Mails

# What a kept mail must have to be shown
my $text = sub ($v) { return defined($v) && !ref($v) };
my $maybe = sub ($v) { return !ref($v) };
my $list = sub ($v) { return ref($v) eq 'ARRAY' };
my %MAIL = (
    sentAt => \&_is_number, from => $maybe, replyTo => $maybe, to => $list, cc => $list, bcc => $list,
    recipients => \&_is_number, subject => $text, transport => $text, status => $text, error => $maybe,
    text => $maybe, html => $maybe, cut => sub ($v) { return JSON::PP::is_bool($v) }, headers => $list, attachments => $list,
);

# Keeps a message the mailer handed to its driver. $mail: { from, to, cc, bcc (lists), subject, text, html, headers
# ([name, value] pairs), attachments ({ name, type, bytes }), transport, status (sent, logged or failed), error, at }
sub add_mail ($self, $mail) {
    eval {
        local $SIG{__DIE__};
        return unless Lyn::Dev::PrivateDir->ensure($self->{dir}) && Lyn::Dev::PrivateDir->ensure("$self->{dir}/mail");
        my $some = sub ($values) { return [ map { _short($_) } @$values[0 .. ($#$values < ITEMS ? $#$values : ITEMS - 1)] ] };
        my %is_shown = map { $_ => 1 } qw(from to cc bcc subject reply-to);
        my ($reply_to) = map { $_->[1] } grep { lc($_->[0]) eq 'reply-to' } @{ $mail->{headers} };
        my @headers = grep { !$is_shown{ lc $_->[0] } } @{ $mail->{headers} };
        my @attachments = @{ $mail->{attachments} };
        $#headers     = ITEMS - 1 if @headers > ITEMS;
        $#attachments = ITEMS - 1 if @attachments > ITEMS;
        my ($plain, $plain_cut) = Lyn::Text->start($mail->{text}, BODY_BYTES);
        my ($html, $html_cut)   = Lyn::Text->start($mail->{html}, BODY_BYTES);
        $self->_write('mail/' . _stamp($mail->{at}) . '.json', {
            sentAt      => int($mail->{at}),
            from        => length($mail->{from} // '') ? _short($mail->{from}) : undef,
            replyTo     => defined($reply_to) ? _short($reply_to) : undef,
            (map { $_ => $some->($mail->{$_}) } qw(to cc bcc)),
            recipients  => @{ $mail->{to} } + @{ $mail->{cc} } + @{ $mail->{bcc} },
            subject     => _short($mail->{subject} // ''),
            transport   => _short($mail->{transport}),
            status      => $mail->{status},
            error       => defined($mail->{error}) ? Lyn::Dev::Mask->error($mail->{error}) || q{The mail wasn't sent} : undef,
            text        => length($plain) ? $plain : undef,
            html        => length($html) ? $html : undef,
            cut         => $plain_cut || $html_cut ? JSON::PP::true : JSON::PP::false,
            headers     => [ map { { name => _short($_->[0]), value => _short($_->[1] // '') } } @headers ],
            attachments => [ map { { name => _short($_->{name}), type => _short($_->{type}), bytes => 0 + $_->{bytes} } } @attachments ],
        });
        $self->prune_mails;
    };
    return;    # (the mail is on its way all the same)
}

# The kept mails, newest first, after those that are too old are gone: [{ id, sentAt, ... }]
sub mails ($self) {
    my @mails;
    for my $name (@{ $self->prune_mails }) {
        my $mail = $self->_json("mail/$name") // next;
        # (another version's, or half a file: passed over)
        next if grep { !exists $mail->{$_} || !$MAIL{$_}->($mail->{$_}) } keys %MAIL;
        push @mails, { (map { $_ => $mail->{$_} } keys %MAIL), id => $name =~ s/\.json\z//r };
    }
    return \@mails;
}

sub clear_mails ($self) {
    $self->_delete("mail/$_") for $self->_names('mail', '.json'), $self->_names('mail', '.tmp');
    return;
}

# The names of the mails' files that stay, newest first
sub prune_mails ($self) {
    for my $name ($self->_names('mail', '.tmp')) {
        my @st = stat("$self->{dir}/mail/$name") or next;
        $self->_delete("mail/$name") if $st[9] < time() - 60;    # (of a process that died)
    }
    my $oldest = _stamp(time() - SECONDS, '');
    my ($bytes, @keep) = (0);
    for my $name (reverse $self->_names('mail', '.json')) {
        $bytes += -s "$self->{dir}/mail/$name" // 0;
        if (@keep < MAILS && $bytes <= MAIL_BYTES && $name ge $oldest) { push @keep, $name }
        else                                                          { $self->_delete("mail/$name") }
    }
    return \@keep;
}

# ------------------------------------------------------------------------------------------------
# Runs of scheduled tasks

# Notes that a task starts ($task: its key). The answer goes to run_ended; it holds a lock that the system gives back when
# this process dies, so a run that never ends isn't taken for one that goes on.
sub run_started ($self, $task) {
    return eval {
        local $SIG{__DIE__};
        return undef unless Lyn::Dev::PrivateDir->ensure($self->{dir}) && Lyn::Dev::PrivateDir->ensure("$self->{dir}/runs");
        my $at   = _stamp(Time::HiRes::time());
        my $file = "$self->{dir}/runs/$at-$task.run";
        sysopen(my $lock, $file, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600) or return undef;
        flock($lock, Fcntl::LOCK_EX());
        syswrite($lock, $$);     # (empty: not locked yet)
        return { lock => $lock, file => $file, task => $task, at => $at };
    };
}

# Notes how a run ended. $status: ran or failed; $tasks: the keys of all tasks there are, others are forgotten
sub run_ended ($self, $run, $status, $duration_ms, $error, $tasks) {
    return unless $run;
    eval {
        local $SIG{__DIE__};
        $self->_remember({ $run->{task} => {
            at         => $run->{at},
            status     => $status,
            durationMs => 0 + sprintf('%.2f', $duration_ms),
            error      => $status eq 'ran' ? undef : ref($self)->reason($error),
        } }, $tasks);
    };
    unlink $run->{file};
    flock($run->{lock}, Fcntl::LOCK_UN());    # (a process that the task left running may have the file open too)
    close $run->{lock};
    return;
}

# Notes how the run of the process $pid ended, for the one that waited for it and knows that it died: a process that the
# task left behind may still hold the lock
sub run_died ($self, $pid, $error, $tasks) {
    eval {
        local $SIG{__DIE__};
        for my $name ($self->_names('runs', '.run')) {
            my ($at, $task) = $name =~ $MARK or next;
            open(my $file, '<', "$self->{dir}/runs/$name") or next;
            next unless (<$file> // '') eq $pid;
            $self->_delete("runs/$name");
            $self->_remember({ $task => { at => $at, status => 'failed', durationMs => undef, error => ref($self)->reason($error) } }, $tasks);
        }
    };
    return;
}

# { key of a task => { running, last => { startedAt, status, durationMs, error } or undef } }
sub runs ($self) {
    my ($going, $dead) = $self->_marks;
    my $last = _newest($self->_last_runs, $dead);
    my %out  = map { my $run = $last->{$_}; ($_ => { running => 0, last => {
        startedAt => int(substr($run->{at}, 0, 16) / 1_000_000), map { $_ => $run->{$_} } qw(status durationMs error),
    } }) } keys %$last;
    $out{$_} = { running => 1, last => ($out{$_} // {})->{last} } for @$going;
    return \%out;
}

sub _clock { return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) }

sub _remember ($self, $runs, $tasks) {
    sysopen(my $lock, "$self->{dir}/schedule.lock", Fcntl::O_WRONLY() | Fcntl::O_CREAT(), 0600) or return;

    # By the clock: half a second is enough on a busy computer too, and the task isn't held up for longer
    my $till = _clock() + 0.5;
    until (flock($lock, Fcntl::LOCK_EX() | Fcntl::LOCK_NB())) {
        return if _clock() >= $till;
        Time::HiRes::sleep(0.005);
    }
    my (undef, $dead, $files) = $self->_marks;
    my $all  = _newest(_newest($self->_last_runs, $dead), $runs);
    my %keep = map { $_ => 1 } @$tasks;
    delete @$all{ grep { !$keep{$_} } keys %$all };
    $self->_write('schedule.json', $all);
    $self->_delete("runs/$_") for @$files;
    close $lock;
    return;
}

# { key => { at, status, durationMs, error } }; what can't be read isn't there
sub _last_runs ($self) {
    my $all = $self->_json('schedule.json') // return {};
    for my $task (keys %$all) {
        my $run = $all->{$task};
        delete $all->{$task} unless ref($run) eq 'HASH' && !ref($run->{at}) && ($run->{at} // '') =~ /\A[0-9]{16}-/
            && ($run->{status} // '') =~ /\A(?:ran|failed)\z/ && (!defined $run->{durationMs} || _is_number($run->{durationMs})) && !ref $run->{error};
    }
    return $all;
}

# The runs that have a file: (the tasks whose process still holds it, { task => its last run } of those whose process is
# gone, the names of the files of those)
sub _marks ($self) {
    my (@going, %dead, @files);
    for my $name ($self->_names('runs', '.run')) {
        my ($at, $task) = $name =~ $MARK or next;
        open(my $file, '<', "$self->{dir}/runs/$name") or next;
        if (!flock($file, Fcntl::LOCK_SH() | Fcntl::LOCK_NB())) {
            push @going, $task;
        } elsif (-s $file && -e "$self->{dir}/runs/$name") {    # (not one that is about to be locked, or that ended just now)
            $dead{$task} = { at => $at, status => 'failed', durationMs => undef, error => DIED };
            push @files, $name;
        }
        close $file;
    }
    return (\@going, \%dead, \@files);
}

# Of each task the run that started last
sub _newest ($runs, $others) {
    my %all = %$runs;
    for my $task (keys %$others) {
        $all{$task} = $others->{$task} if !$all{$task} || $others->{$task}{at} gt $all{$task}{at};
    }
    return \%all;
}

# ------------------------------------------------------------------------------------------------
# Files

sub _is_number ($v) { return defined($v) && !ref($v) && $v =~ /\A-?[0-9]+(?:\.[0-9]+)?(?:e[-+]?[0-9]+)?\z/i ? 1 : 0 }

sub _short ($text) { return Lyn::Text->cut((Lyn::Text->start($text, 4 * CHARACTERS))[0], CHARACTERS) }    # (4 bytes at most for each)

# A name that sorts by time: 16 digits of microseconds, and something that no other has
sub _stamp ($at, $random = undef) {
    require Lyn::Auth;
    return sprintf('%016.0f-%s', int($at * 1_000_000), $random // unpack('H*', Lyn::Auth->random_bytes(4)));
}

# The names of the store's files in a folder, oldest first. ("cache" can be a folder where the app has a studio/ too)
sub _names ($self, $folder, $ending) {
    opendir(my $dir, "$self->{dir}/$folder") or return;
    return sort grep { substr($_, -length $ending) eq $ending && ($ending eq '.tmp' || /\A[0-9]{16}-/) } readdir $dir;
}

sub _delete ($self, $name) { return unlink "$self->{dir}/$name" }

sub _json ($self, $name) {
    open(my $file, '<:raw', "$self->{dir}/$name") or return undef;
    local $/;
    my $data = eval { local $SIG{__DIE__}; $JSON->decode(scalar <$file>) };
    return ref($data) eq 'HASH' ? $data : undef;
}

# Under another name first, so that nobody reads half of it; only this user can read it from its first byte
sub _write ($self, $name, $data) {
    require Lyn::Auth;
    my $path = "$self->{dir}/$name";
    my $new  = ($path =~ s{[^/]*\z}{}r) . unpack('H*', Lyn::Auth->random_bytes(6)) . '.tmp';
    sysopen(my $file, $new, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600) or die "Can't write $new: $!\n";
    binmode $file;
    my $ok = print {$file} $JSON->encode($data);
    $ok = close($file) && $ok;
    return 1 if $ok && rename($new, $path);
    my $why = $!;
    unlink $new;
    die "Can't write $path: $why\n";
}

1;
