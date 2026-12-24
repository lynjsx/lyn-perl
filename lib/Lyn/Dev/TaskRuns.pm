package Lyn::Dev::TaskRuns;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Lyn Studio's Schedules page: the scheduled tasks with what is known of their runs, and Run now.
#
# Run now starts `lynp schedule:run` for one task, a process of its own: the task runs as it does from the scheduler (nobody
# is signed in, there is no request), one that calls exit or crashes doesn't take the server along, and a long one goes on
# when Studio has stopped waiting. That process starts a second one for the app and the task, and says how it ended; so it
# never has the app's database handles, and neither has any of them the server's.
use Digest::SHA ();
use Fcntl ();
use File::Spec;
use JSON::PP ();
use POSIX ();
use Time::HiRes ();
use Lyn::Auth;
use Lyn::Dev::ActivityStore;
use Lyn::Dev::Mask;
use Lyn::Dev::PrivateDir;
use Lyn::Schedule;
use Lyn::Text;

use constant STILL_RUNNING => 'Not run: it is still running';

# Seconds that Studio waits for the end; a server that answers one request at a time answers nobody else meanwhile
our $WAIT       = 30;
our $WAIT_ALONE = 3;

my %GOING;    # process id => its request file: runs that Studio stopped waiting for
my $JSON = JSON::PP->new->utf8(1)->canonical(1);

# What schedules/run takes: the task's position and name, so that the id of a task that was moved or renamed since finds
# nothing rather than another one
sub id ($class, $index, $task) { return "$index:" . Lyn::Text->chars($task->{name}) }

sub find ($class, $id) {
    my $tasks = Lyn::Schedule->tasks;
    my ($index) = grep { $class->id($_, $tasks->[$_]) eq $id } 0 .. $#$tasks;
    return defined($index) ? $tasks->[$index] : undef;
}

sub list ($class, $store) {
    $class->_reap;
    my $tasks = Lyn::Schedule->tasks;
    my $keys  = $store->task_keys($tasks);
    my $runs  = $store->runs;
    return [ map {
        my $task    = $tasks->[$_];
        my $problem = Lyn::Schedule->problem_of($task);
        my $run     = $runs->{ $keys->[$_] };
        +{
            id          => $class->id($_, $task),
            name        => Lyn::Text->chars($task->{name}),
            description => undef,
            expression  => Lyn::Text->chars($task->{expression}),
            timezone    => _time_zone(),
            problem     => defined($problem) ? Lyn::Dev::Mask->message($problem) : undef,
            nextRun     => defined($problem) ? undef : Lyn::Schedule->next_run($task->{expression}),
            running     => $run && $run->{running} ? JSON::PP::true : JSON::PP::false,
            lastRun     => $run ? $run->{last} : undef,
        };
    } 0 .. $#$tasks ];
}

# The zone the expressions are read in, which is this process's; undef: the computer's, which has no name here
sub _time_zone () {
    my $name = ($ENV{TZ} // '') =~ s/\A://r;
    return length($name) ? Lyn::Text->chars($name) : undef;
}

# Runs the task and waits for its end, but not for ever: { ok, status => 'ran', 'failed', 'skipped' or 'running',
# durationMs, error }. $alone: whether the server answers one request at a time.
sub run ($class, $root, $id, $alone) {
    $class->_reap;
    # The id goes in a file and the result comes back in it: a name can have characters that a command line can't
    my ($file, $said);
    my $began   = int time;
    my $started = eval {
        my $dir = Lyn::Dev::PrivateDir->temp('task-runs');
        _clean($dir);
        $file = "$dir/" . unpack('H*', Lyn::Auth->random_bytes(12)) . '.json';
        sysopen(my $fh, $file, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600) or die "Can't write $file: $!\n";
        print $fh $JSON->encode({ id => $id });
        close $fh or die "Can't write $file: $!\n";
        $class->_start($root, $file);
    };
    if (!$started) {
        my $why = Lyn::Dev::Mask->error($@);
        unlink $file if defined $file;
        return _answer(_failed("The task didn't run: $why"));
    }
    my $end = Time::HiRes::time() + ($alone ? $WAIT_ALONE : $WAIT);
    until ($said) {
        my $ended = waitpid($started, POSIX::WNOHANG()) != 0;    # (-1: somebody else waited for it)
        $said = _read($file) // {};
        last if defined $said->{status};
        if ($ended) {
            # (a task may clear the folder for temporary files, and its answer with it: then what is kept of the run counts)
            $said = (-e $file ? undef : $class->_kept($id, $began)) // _failed($said->{error} // 'The task ended its process');
            last;
        }
        undef $said;
        if (Time::HiRes::time() >= $end) {
            # (it may not even have read the file yet: an app can take longer to start than Studio waits)
            $GOING{$started} = $file;
            return { ok => JSON::PP::true, status => 'running', durationMs => undef, error => undef };
        }
        Time::HiRes::sleep(0.02);
    }
    # (it has answered, so it ends now)
    $GOING{$started} = $file;
    $class->_reap;
    unlink $file;
    return _answer($said);
}

# The task's last run as Lyn::Dev::ActivityStore has it, when it began at $since or later
sub _kept ($class, $id, $since) {
    my $store = Lyn::Dev::ActivityStore->keeping // return undef;
    my $tasks = Lyn::Schedule->tasks;
    my ($at)  = grep { $class->id($_, $tasks->[$_]) eq $id } 0 .. $#$tasks;
    my $last  = defined($at) ? ($store->runs->{ $store->task_keys($tasks)->[$at] } // {})->{last} : undef;
    return $last && $last->{startedAt} >= $since ? $last : undef;
}

sub _failed ($error) { return { status => 'failed', durationMs => undef, error => $error } }

sub _answer ($said) {
    return { ok => $said->{status} eq 'ran' ? JSON::PP::true : JSON::PP::false, map { $_ => $said->{$_} } qw(status durationMs error) };
}

sub _read ($file) {
    open(my $fh, '<:raw', $file) or return undef;
    local $/;
    my $data = eval { local $SIG{__DIE__}; $JSON->decode(scalar <$fh>) };
    return ref($data) eq 'HASH' ? $data : undef;
}

# The runs that ended since Studio stopped waiting for them
sub _reap ($class) {
    for my $pid (keys %GOING) {
        next if waitpid($pid, POSIX::WNOHANG()) == 0;
        unlink delete $GOING{$pid};
    }
    return;
}

# The files of servers that ended before their tasks did: nobody reads them any more. A server waits half a minute, and a
# process reads its request before it starts the app.
sub _clean ($dir) {
    opendir(my $dh, $dir) or return;
    for my $name (grep { /\A[0-9a-f]{24}\.json\z/ } readdir $dh) {
        my @st = stat("$dir/$name") or next;    # (somebody else may clean up too)
        unlink "$dir/$name" if $st[9] < time() - 3600;
    }
    return;
}

# `lynp schedule:run` with the same perl, modules, environment and folder. Its process has nothing of the server's: every
# file and socket is closed (a restarted server would find its port taken while the task runs), and what the task prints
# is for the server's log.
sub _start ($class, $root, $file) {
    my @command = ($^X, (map { '-I' . File::Spec->rel2abs($_) } grep { !ref } @INC), '-e', 'use Lyn::Cli; exit Lyn::Cli->main(@ARGV)',
        'schedule:run', $root, "--studio=$file");
    return system(1, @command) || die "$!\n" if $^O eq 'MSWin32';    # (starts it and goes on)
    my $pid = fork() // die "$!\n";
    return $pid if $pid;
    # (no die and no exit from here on: they would run what belongs to the server, and close its database handles)
    eval {
        $SIG{$_} = 'DEFAULT' for qw(CHLD PIPE INT TERM HUP);    # (what is ignored stays ignored in the new program)
        my $null = POSIX::open('/dev/null', POSIX::O_RDWR());
        POSIX::dup2($null, 0);
        POSIX::dup2($null, 2) unless defined POSIX::dup(2);
        POSIX::dup2(2, 1);
        POSIX::close($_) for grep { $_ > 2 } _open_files();
        no warnings 'exec';
        exec { $command[0] } @command;
    };
    POSIX::_exit(127);
}

sub _open_files () {
    for my $dir ('/proc/self/fd', '/dev/fd') {
        opendir(my $dh, $dir) or next;
        my @open = grep { /\A[0-9]+\z/ } readdir $dh;
        closedir $dh;
        return @open if @open;
    }
    return 3 .. 255;
}

# What the process of run() does. $root: the app's folder; $project: a sub that loads the app, which registers its tasks
sub supervise ($class, $root, $file, $project) {
    my $id = (_read($file) // {})->{id} // '';
    # One Run now of a task at a time, also of a task that may overlap: a second click is a mistake. The lock is this
    # process's, which can give it back when the task left a process behind that has its files open too.
    my $name = Digest::SHA::sha1_hex(Lyn::Text->bytes($root) . "\n" . Lyn::Text->bytes($id));
    my $path = Lyn::Dev::PrivateDir->temp('task-runs') . "/$name.lock";
    my $lock;
    if (!sysopen($lock, $path, Fcntl::O_WRONLY() | Fcntl::O_CREAT(), 0600)) {
        _write($file, _failed(Lyn::Dev::Mask->error("The task didn't run: Can't write $path: $!\n")));
        return 1;
    }
    if (!flock($lock, Fcntl::LOCK_EX() | Fcntl::LOCK_NB())) {
        _write($file, _skipped());
        return 0;
    }
    my $pid = fork() // die "Can't start a process for the task: $!\n";
    if (!$pid) {
        my $loaded = eval { $project->() };
        my $said = $loaded ? $class->_run_here($id) : _failed(q{The app didn't start: } . Lyn::Dev::Mask->error($@));
        # (both processes have this lock. This one may take a while to end, and who has the answer can click again)
        flock($lock, Fcntl::LOCK_UN());
        _write($file, $said);
        return 0;
    }
    waitpid($pid, 0);
    my ($signal, $code) = ($? & 127, $? >> 8);
    flock($lock, Fcntl::LOCK_UN());
    return 0 if defined((_read($file) // {})->{status});
    # It ended before the task did
    my $why = 'The task ended its process (' . ($signal ? "signal $signal" : "exit code $code") . ')';
    _write($file, { error => $why });    # (in case the app ends this process too)
    # It may still have the task's lock against overlapping, and the scheduler would skip the task until that expires.
    # Studio is answered when that is done: the page asks for the list at once
    eval {
        $project->();
        my $task  = $class->find($id);
        my $store = Lyn::Dev::ActivityStore->keeping;
        Lyn::Schedule->give_back_lock($task, $pid) if $task;
        $store->run_died($pid, $why, $store->task_keys(Lyn::Schedule->tasks)) if $store;
        1;
    } or warn Lyn::Text->bytes('schedule: ' . Lyn::Dev::Mask->error($@) . "\n");
    _write($file, _failed($why));
    return 1;
}

sub _skipped () { return { status => 'skipped', durationMs => undef, error => STILL_RUNNING } }

sub _run_here ($class, $id) {
    my $task = $class->find($id)
        // return _failed(q{`lynp schedule:run` doesn't know this task: register it in the file that "bootstrap" in lyn.json names});
    my $result = Lyn::Schedule->run_now($task);
    return _skipped() if $result->{status} eq 'skipped';
    return { %$result, error => $result->{status} eq 'ran' ? undef : Lyn::Dev::ActivityStore->reason($result->{error}) };
}

# (not made again when a server that has ended since took it along)
sub _write ($file, $result) {
    my $text = $JSON->encode($result);
    sysopen(my $fh, $file, Fcntl::O_WRONLY()) or return;
    truncate $fh, 0;
    syswrite $fh, $text;
    close $fh;
    return;
}

1;
