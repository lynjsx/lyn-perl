package Lyn::Ui::RemoteDemo;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Config ();
use Cwd ();
use Digest::SHA qw(sha256_hex);
use Encode ();
use Fcntl qw(:DEFAULT :flock);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp ();
use JSON::PP ();
use POSIX qw(WNOHANG);
use Time::HiRes ();
use Lyn::Dev::TaskRuns;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Text;
use Lyn::Ui::DemoFilter;

# Renders a component of a remote library together with its demo, for Studio's UI Kit tab.
#
# That is somebody else's code, so it never runs in the dev server's process, which holds the app's secrets, database
# and code. It runs in a perl of its own (Lyn::Ui::DemoProcess) that gets:
#
#  - a new, empty folder, removed afterwards, as its current folder, HOME and TMPDIR;
#  - only the environment variables in @ENVIRONMENT: nothing from .env, no keys, no tokens;
#  - no files but Perl's and Lyn's own, no way to write one, no network, no other programs or processes. Perl can't take
#    these from its own code for sure, so the operating system does: macOS's sandbox (_mac_sandbox), Linux's filter of
#    system calls (Lyn::Ui::DemoFilter). Where there is neither, a demo isn't run and Studio says so. Perl refuses the
#    same as a second layer: the process uses up its file descriptors before it runs that code, and compiles it with
#    those operators switched off (Opcode);
#  - limits on its time, output and memory; its whole process group is killed when it goes over one. What it says comes
#    through pipes: in place of a file it could put a link, or a pipe that never ends;
#  - one run at a time per demo.
#
# This is not a virtual machine: it runs as the same user. So Studio asks before it runs code from a repository other
# than the default one, and the browser gets the page in a sandboxed frame (the headers below, and the page's
# <iframe sandbox="allow-scripts">) that can't reach Studio or the app.

# For whatever a demo's address answers: an origin of its own, also when the address is opened in a tab
my %HEADERS = (
    'Cache-Control'           => 'no-store',
    'Content-Security-Policy' => "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'",
    'Referrer-Policy'         => 'no-referrer',
    'X-Content-Type-Options'  => 'nosniff',
    'X-Frame-Options'         => 'SAMEORIGIN',
);

my @ENVIRONMENT = qw(LANG LC_ALL TZ LD_LIBRARY_PATH DYLD_LIBRARY_PATH);

our $SANDBOX = '/usr/bin/sandbox-exec';    # (has always come with macOS)
our $SECONDS = 10;                         # how long a demo may take

sub headers ($class) { return {%HEADERS} }

# What keeps a demo in on this system: "sandbox" (macOS), "filter" (Linux) or undef
sub kept_in_by ($class, $system = $^O) {
    return $system eq 'darwin' && -x $SANDBOX ? 'sandbox' : $system eq 'linux' && Lyn::Ui::DemoFilter->is_known ? 'filter' : undef;
}

# The demo's page. Dies with a message for Studio when it can't be compiled or rendered, or goes over a limit.
# Options: title, seconds, max_bytes (what it may print), memory_mb.
sub render ($class, $component, $demo, %opts) {
    my $by = $class->kept_in_by // die "Demos aren't run on this system: only on macOS, and on Linux with an x86-64 or ARM64 processor, "
        . "can Lyn keep somebody else's code away from your files and network. Its source is in the Code tab.\n";
    my $seconds = $opts{seconds} // $SECONDS;
    my %limit = (seconds => $seconds, bytes => $opts{max_bytes} // 5_000_000, memory_mb => $opts{memory_mb} // 512);

    my $lock = _lock(sha256_hex(Encode::encode_utf8("$component\0$demo")), $seconds);
    my $dir  = File::Temp->newdir('lyn-demo-XXXXXXXXXX', TMPDIR => 1);    # (0700)
    my $path = Cwd::realpath("$dir");
    _spew("$path/demo.json", JSON::PP->new->utf8->encode({ title => $opts{title} // 'Demo', component => $component, demo => $demo }));
    # The library under a path that doesn't say where on this computer, or whose, it is
    symlink dirname(dirname(dirname(Cwd::realpath(File::Spec->rel2abs(__FILE__))))), "$path/lib" or die "Cannot prepare the demo: $!\n";
    my $html = _run($path, \%limit, '-MLyn::Ui::DemoProcess', '-e', 'Lyn::Ui::DemoProcess->main', $path, $by);
    close $lock;
    return Encode::decode('UTF-8', $html);
}

# One run at a time per demo: a page that asks again and again doesn't start ever more processes
sub _lock ($id, $seconds) {
    my $dir = File::Spec->catdir(File::Spec->tmpdir, "lyn-perl-demos-$>");
    mkdir $dir, 0700;
    my @is = lstat $dir;
    die "$dir isn't a private folder of this user: remove it\n" unless @is && -d _ && !-l _ && $is[4] == $> && !($is[2] & 077);
    sysopen my $lock, File::Spec->catfile($dir, substr($id, 0, 2) . '.lock'), O_RDWR | O_CREAT | O_NOFOLLOW, 0600 or die "Cannot lock the demo: $!\n";
    my $until = Time::HiRes::time() + $seconds;
    until (flock $lock, LOCK_EX | LOCK_NB) {
        die "This demo is still running. Try again in a moment.\n" if Time::HiRes::time() >= $until;
        Time::HiRes::sleep(0.05);
    }
    return $lock;
}

# What a perl with these arguments says, kept in and held to the limits
sub _run ($dir, $limit, @arguments) {
    my $script = join '; ', (map { "ulimit $_ 2>/dev/null" }
        '-c 0', '-t ' . (int($limit->{seconds}) + 1), '-f 0', '-n 64', '-v ' . $limit->{memory_mb} * 1024), 'exec "$@"';
    my $perl = File::Spec->file_name_is_absolute($^X) ? $^X : $Config::Config{perlpath};
    my @command = ('/bin/sh', '-c', $script, 'sh', _mac_sandbox($perl, $dir), $perl, "-I$dir/lib", @arguments);
    my %env = (
        PATH => '/usr/bin:/bin',
        HOME => $dir, TMPDIR => $dir,
        # (without one the C library looks at /etc/localtime again and again)
        (-e '/etc/localtime' ? (TZ => ':/etc/localtime') : ()),
        (map { defined $ENV{$_} ? ($_ => $ENV{$_}) : () } @ENVIRONMENT),
    );
    pipe(my $out, my $out_end) && pipe(my $err, my $err_end) or die "The demo's process didn't start: $!\n";

    local $SIG{CHLD} = 'DEFAULT';    # (the app may ignore it: then nobody could say how the process ended)
    my $pid = fork // die "The demo's process didn't start: $!\n";
    if (!$pid) {
        # (no die and no exit from here on: they would run what belongs to the server, and close its database handles)
        eval {
            setpgrp 0, 0;
            $SIG{$_} = 'DEFAULT' for qw(PIPE INT TERM HUP);
            my $null = POSIX::open('/dev/null', POSIX::O_RDONLY());
            # (the ends may be 0 to 2 themselves where the server closed its own)
            my @ends = map { POSIX::dup(POSIX::dup(POSIX::dup($_))) } fileno($out_end), fileno($err_end);
            POSIX::dup2($null, 0);
            POSIX::dup2($ends[0], 1);
            POSIX::dup2($ends[1], 2);
            POSIX::close($_) for grep { $_ > 2 } Lyn::Dev::TaskRuns::_open_files();
            %ENV = %env;
            no warnings 'exec';
            chdir($dir) && exec { $command[0] } @command;
        };
        POSIX::_exit(127);
    }
    close $_ for $out_end, $err_end;
    my $until = Time::HiRes::time() + $limit->{seconds};
    my ($said, $over) = _listen($pid, $out, $err, $limit, $until);
    # (it may close both pipes and go on)
    while (!defined $over && waitpid($pid, WNOHANG) == 0) {
        Time::HiRes::sleep(0.005);
        $over = "took longer than $limit->{seconds} seconds" if Time::HiRes::time() >= $until;
    }
    my $status = $?;
    kill 'KILL', -$pid;    # (the whole group: nothing of it stays behind)
    waitpid $pid, 0 if defined $over;
    die "The demo was stopped: it $over\n" if defined $over;
    if ($status != 0) {
        my $why = Lyn::Text->chars(substr $said->[1], -4000) =~ s/\A\s+|\s+\z//gr;
        $why = "its process ended with status $status" unless length $why;
        $why =~ s{\Q$dir\E/?}{}g;
        die "The demo doesn't work: $why\n";
    }
    return $said->[0];
}

# What the process says on its two pipes until both end, and why it must be stopped
sub _listen ($pid, $out, $err, $limit, $until) {
    my $look  = 0;
    my @said  = ('', '');
    my @from  = ([ $out, 0 ], [ $err, 1 ]);
    while (@from) {
        my $now = Time::HiRes::time();
        return (\@said, "took longer than $limit->{seconds} seconds") if $now >= $until;
        if ($now >= $look) {
            return (\@said, "used more than $limit->{memory_mb} MB of memory") if _memory_mb($pid) > $limit->{memory_mb};
            $look = $now + 0.2;
        }
        my $want = '';
        vec($want, fileno $_->[0], 1) = 1 for @from;
        my $wait = $until - $now;
        next if select(my $ready = $want, undef, undef, $wait > 0.1 ? 0.1 : $wait) < 1;
        @from = grep {
            my ($pipe, $n) = @$_;
            !vec($ready, fileno $pipe, 1) || (sysread($pipe, $said[$n], 65_536, length $said[$n]) // ($!{EINTR} ? 1 : 0)) > 0;
        } @from;
        return (\@said, "printed more than $limit->{bytes} bytes") if length($said[0]) + length($said[1]) > $limit->{bytes};
    }
    return (\@said, undef);
}

# The start of the command that puts it in macOS's sandbox, elsewhere nothing. Everything is refused that isn't listed:
# it reads Perl's folders, the libraries Perl uses, Lyn's own code and its folder, and writes nothing
sub _mac_sandbox ($perl, $dir) {
    return () unless $^O eq 'darwin' && -x $SANDBOX;
    my $quote = sub ($path) { return '"' . $path =~ s/(["\\])/\\$1/gr . '"' };
    my $real  = Cwd::realpath($perl);
    my @brew  = map { my $top = $_; map { "$top/$_" } qw(Cellar opt lib) } qw(/opt/homebrew /usr/local /opt/local);
    my @folders = grep { -d && $_ ne '/' } dirname(dirname($real)) eq '/usr' ? () : dirname(dirname($real)),
        (grep { length } map { $_ // '' } @Config::Config{qw(privlibexp archlibexp sitelibexp sitearchexp vendorlibexp vendorarchexp)}),
        @brew, qw(/nix/store /System/Library /System/Volumes/Preboot/Cryptexes /Library/Perl /usr/lib /usr/share /private/var/db/timezone),
        Cwd::realpath("$dir/lib"), Cwd::realpath(Lyn::Runtime::BrowserRuntime->dist_dir), $dir;
    my %folder = map { $_ => 1 } @folders, map { Cwd::realpath($_) } @folders;
    my @files  = (qw(/dev/null /dev/random /dev/urandom /private/etc/localtime), $perl, $real);
    my %above;
    for my $path (keys %folder, @files) {
        for (my $up = dirname($path); $up ne '/'; $up = dirname($up)) { $above{$up} = 1 }
    }
    my $list = sub ($kind, @paths) { return join ' ', map { "($kind " . $quote->($_) . ')' } @paths };
    # (/usr/bin/perl of macOS starts /usr/bin/perl5.34)
    my $perls = '(regex #"^/usr/bin/perl5[0-9.]*$")';
    return ($SANDBOX, '-p', join ' ', '(version 1) (deny default)',
        '(allow process-exec* ' . $list->(literal => $perl, $real) . " $perls)",
        '(allow signal (target self)) (allow sysctl-read)',
        '(allow file-read-metadata ' . $list->(literal => sort(keys %above), '/etc', '/tmp', '/var') . ')',
        '(allow file-read* (literal "/") ' . $list->(literal => @files) . " $perls " . $list->(subpath => sort keys %folder) . ')',
        '(allow file-write-data (literal "/dev/null"))',
        '(deny file-map-executable (subpath ' . $quote->($dir) . '))');
}

# What the process holds in memory. Linux has the limit from ulimit -v; macOS doesn't know that one.
sub _memory_mb ($pid) {
    return 0 unless $^O eq 'darwin';
    open my $ps, '-|', '/bin/ps', '-o', 'rss=', '-p', $pid or return 0;
    my $kb = <$ps> // 0;
    close $ps;
    return $kb =~ /(\d+)/ ? $1 / 1024 : 0;
}

sub _spew ($path, $bytes) {
    open my $fh, '>:raw', $path or die "Cannot prepare the demo: $!\n";
    print {$fh} $bytes and close $fh or die "Cannot prepare the demo: $!\n";
    return;
}

1;
