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
use Lyn::Runtime::BrowserRuntime;

# Renders a component of a remote library together with its demo, for Studio's UI Kit tab.
#
# That is somebody else's code, so it never runs in the dev server's process, which holds the app's secrets, database
# and code. It runs in a perl of its own (Lyn::Ui::DemoProcess) that gets:
#
#  - a new, empty folder, removed afterwards, as its current folder, HOME and TMPDIR;
#  - only the environment variables in @ENVIRONMENT: nothing from .env, no keys, no tokens;
#  - no way to open a file, a folder or a connection, to start a program or to load a module: the process uses up its
#    file descriptors before it runs that code, and compiles it with those operators switched off (Opcode);
#  - on macOS, the system's own sandbox as well: no network, no other program, only its folder and Perl's own files;
#  - limits on its time, output and memory; its whole process group is killed when it goes over one;
#  - one run at a time per demo.
#
# This is not a container: it runs as the same user, and what Perl refuses is a layer, not a wall. So Studio asks before
# it runs code from a repository other than the default one, and the browser gets the page in a sandboxed frame (the
# headers below, and the page's <iframe sandbox="allow-scripts">) that can't reach Studio or the app.

# For whatever a demo's address answers: an origin of its own, also when the address is opened in a tab
my %HEADERS = (
    'Cache-Control'           => 'no-store',
    'Content-Security-Policy' => "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'",
    'Referrer-Policy'         => 'no-referrer',
    'X-Content-Type-Options'  => 'nosniff',
    'X-Frame-Options'         => 'SAMEORIGIN',
);

my @ENVIRONMENT = qw(LANG LC_ALL TZ LD_LIBRARY_PATH DYLD_LIBRARY_PATH);

sub headers ($class) { return {%HEADERS} }

# The demo's page. Dies with a message for Studio when it can't be compiled or rendered, or goes over a limit.
# Options: title, seconds, max_bytes (what it may print), memory_mb.
sub render ($class, $component, $demo, %opts) {
    die "A demo runs in a process of its own, which needs a Unix system\n" if $^O eq 'MSWin32';
    my $seconds = $opts{seconds} // 10;
    my %limit = (seconds => $seconds, bytes => $opts{max_bytes} // 5_000_000, memory_mb => $opts{memory_mb} // 512);

    my $lock = _lock(sha256_hex(Encode::encode_utf8("$component\0$demo")), $seconds);
    my $dir  = File::Temp->newdir('lyn-demo-XXXXXXXXXX', TMPDIR => 1);    # (0700)
    my $path = Cwd::realpath("$dir");
    _spew("$path/demo.json", JSON::PP->new->utf8->encode({ title => $opts{title} // 'Demo', component => $component, demo => $demo }));
    # The library under a path that doesn't say where on this computer, or whose, it is
    symlink dirname(dirname(dirname(Cwd::realpath(File::Spec->rel2abs(__FILE__))))), "$path/lib" or die "Cannot prepare the demo: $!\n";
    my $html = _run($path, \%limit);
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

sub _run ($dir, $limit) {
    my ($out, $err) = ("$dir/out.html", "$dir/err.txt");
    my $script = join '; ', (map { "ulimit $_ 2>/dev/null" }
        '-c 0', '-t ' . (int($limit->{seconds}) + 1), '-f 40000', '-n 64', '-v ' . $limit->{memory_mb} * 1024), 'exec "$@"';
    my $perl = File::Spec->file_name_is_absolute($^X) ? $^X : $Config::Config{perlpath};
    my @command = ('/bin/sh', '-c', $script, 'sh', _mac_sandbox($perl, $dir), $perl, "-I$dir/lib", '-MLyn::Ui::DemoProcess', '-e', 'Lyn::Ui::DemoProcess->main', $dir);
    my %env = (
        PATH => '/usr/bin:/bin',
        HOME => $dir, TMPDIR => $dir,
        (map { defined $ENV{$_} ? ($_ => $ENV{$_}) : () } @ENVIRONMENT),
    );

    local $SIG{CHLD} = 'DEFAULT';    # (the app may ignore it: then nobody could say how the process ended)
    my $pid = fork // die "The demo's process didn't start: $!\n";
    if (!$pid) {
        # Files, not pipes: nothing the process does can block this one. Whatever else is open closes at exec.
        setpgrp 0, 0;
        %ENV = %env;
        open(STDIN, '<', '/dev/null') && open(STDOUT, '>', $out) && open(STDERR, '>', $err) && chdir($dir) && exec { $command[0] } @command;
        POSIX::_exit(127);
    }

    my $until = Time::HiRes::time() + $limit->{seconds};
    my ($over, $status, $look);
    while (waitpid($pid, WNOHANG) == 0) {
        $over = Time::HiRes::time() >= $until ? "took longer than $limit->{seconds} seconds"
            : (-s $out // 0) + (-s $err // 0) > $limit->{bytes} ? "printed more than $limit->{bytes} bytes"
            : $look++ % 20 == 19 && _memory_mb($pid) > $limit->{memory_mb} ? "used more than $limit->{memory_mb} MB of memory"
            : undef;
        if (defined $over) {
            kill 'KILL', -$pid, $pid;
            waitpid $pid, 0;
            last;
        }
        Time::HiRes::sleep(0.01);
    }
    $status = $?;
    kill 'KILL', -$pid;    # (nothing of it stays behind)
    $over //= "printed more than $limit->{bytes} bytes" if (-s $out // 0) > $limit->{bytes};
    die "The demo was stopped: it $over\n" if defined $over;
    if ($status != 0) {
        my $why = substr(_slurp($err), -4000) =~ s/\A\s+|\s+\z//gr;
        $why = "its process ended with status $status" unless length $why;
        $why =~ s{\Q$dir\E/?}{}g;
        die "The demo doesn't work: " . Encode::decode('UTF-8', $why) . "\n";
    }
    return _slurp($out);
}

# The start of the command that puts it in macOS's sandbox, by the program that has always come with the system;
# elsewhere nothing
sub _mac_sandbox ($perl, $dir) {
    my $program = '/usr/bin/sandbox-exec';
    return () unless $^O eq 'darwin' && -x $program;
    my $quote = sub ($path) { return '"' . $path =~ s/(["\\])/\\$1/gr . '"' };
    my $real  = Cwd::realpath($perl);
    # (/usr/bin/perl of macOS starts /usr/bin/perl5.34)
    my $may_start = join ' ', (map { '(literal ' . $quote->($_) . ')' } $perl, $real), '(regex #"^/usr/bin/perl5[0-9.]*$")';
    my @read = grep { $_ ne '/' } qw(/System /usr /opt /Library/Perl /Library/Apple /private/etc/localtime /private/var/db/timezone /dev /nix/store),
        dirname(dirname($real)), Cwd::realpath("$dir/lib"), Cwd::realpath(Lyn::Runtime::BrowserRuntime->dist_dir), $dir;
    my $may_read = join ' ', '(literal "/")', map { '(subpath ' . $quote->($_) . ')' } @read;
    return ($program, '-p', join ' ', '(version 1) (allow default) (deny network*) (deny process-fork) (deny process-exec*)', "(allow process-exec* $may_start)",
        '(deny file-write*) (allow file-write* (literal "/dev/null"))', "(deny file-read-data) (allow file-read-data $may_read)", '(deny file-map-executable (subpath ' . $quote->($dir) . '))');
}

# What the process holds in memory. Linux has the limit from ulimit -v; macOS doesn't know that one.
sub _memory_mb ($pid) {
    return 0 unless $^O eq 'darwin';
    open my $ps, '-|', '/bin/ps', '-o', 'rss=', '-p', $pid or return 0;
    my $kb = <$ps> // 0;
    close $ps;
    return $kb =~ /(\d+)/ ? $1 / 1024 : 0;
}

sub _slurp ($path) {
    open my $fh, '<:raw', $path or return '';
    local $/;
    return <$fh> // '';
}

sub _spew ($path, $bytes) {
    open my $fh, '>:raw', $path or die "Cannot prepare the demo: $!\n";
    print {$fh} $bytes and close $fh or die "Cannot prepare the demo: $!\n";
    return;
}

1;
