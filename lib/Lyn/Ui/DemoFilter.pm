package Lyn::Ui::DemoFilter;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Errno ();
use POSIX ();

# Linux: takes from this process, for good, everything but what rendering a page needs. The kernel then refuses the rest
# (seccomp), whatever the code does: opening a file, a folder or a connection, starting a program or a process, changing
# or deleting a file, reading or signalling another process. The process of a remote component's demo
# (Lyn::Ui::DemoProcess) does this before the first line of the demo is compiled, when all it needs is loaded.
#
# A list of the calls that may go on, not of harmful ones. A call that isn't on it fails with EPERM.

# name => its number on x86_64 and on aarch64 (undef: not there)
my %ALLOWED = (
    # Files and pipes that are open already
    read => [ 0, 63 ], write => [ 1, 64 ], readv => [ 19, 65 ], writev => [ 20, 66 ], close => [ 3, 57 ], fstat => [ 5, 80 ], lseek => [ 8, 62 ],
    # Memory
    mmap => [ 9, 222 ], mprotect => [ 10, 226 ], munmap => [ 11, 215 ], mremap => [ 25, 216 ], brk => [ 12, 214 ], madvise => [ 28, 233 ],
    # Waiting, and locks between threads (the C library's, also with only one)
    futex => [ 202, 98 ], set_robust_list => [ 273, 99 ], rseq => [ 334, 293 ], sched_yield => [ 24, 124 ], restart_syscall => [ 219, 128 ],
    nanosleep => [ 35, 101 ], clock_nanosleep => [ 230, 115 ],
    # Signals within it
    rt_sigaction => [ 13, 134 ], rt_sigprocmask => [ 14, 135 ], rt_sigreturn => [ 15, 139 ], sigaltstack => [ 131, 132 ], exit => [ 60, 93 ], exit_group => [ 231, 94 ],
    # Time, and what it knows of itself
    clock_gettime => [ 228, 113 ], clock_getres => [ 229, 114 ], gettimeofday => [ 96, 169 ], time => [ 201, undef ], times => [ 100, 153 ], getrusage => [ 98, 165 ],
    getpid => [ 39, 172 ], gettid => [ 186, 178 ], getuid => [ 102, 174 ], geteuid => [ 107, 175 ], getgid => [ 104, 176 ], getegid => [ 108, 177 ],
    getrandom => [ 318, 278 ], sysinfo => [ 99, 179 ], getcwd => [ 79, 17 ],
);
# Allowed when the second argument is one of these:
#   ioctl: what `-t` asks (TCGETS)
#   fcntl: a file's flags, and a copy of its number (F_DUPFD, F_GETFD, F_SETFD, F_GETFL, F_SETFL, F_DUPFD_CLOEXEC). Not
#     F_SETOWN and F_SETSIG: with them the kernel sends a signal, KILL too, to any process of the same user
my @WITH = ([ [ 16, 29 ], 0x5401 ], [ [ 72, 25 ], 0, 1, 2, 3, 4, 1030 ]);

# uname's machine => [ which number, the kernel's name for it, seccomp's number, prctl's number ]
my %MACHINE = (x86_64 => [ 0, 0xC000003E, 317, 157 ], aarch64 => [ 1, 0xC00000B7, 277, 167 ]);

use constant {
    LOAD => 0x20, EQUAL => 0x15, AT_LEAST => 0x35, RETURN => 0x06,
    ALLOW => 0x7FFF0000, KILL => 0x80000000, REFUSE => 0x00050000 | 1,    # (with the error EPERM)
};

sub machine () { return (POSIX::uname())[4] }

# Whether there is a filter for this computer's processor
sub is_known ($class, $machine = machine()) { return $MACHINE{$machine} ? 1 : 0 }

# The filter for the kernel, a list of [code, jump if true, jump if false, value]
sub program ($class, $machine) {
    my ($which, $arch) = @{ $MACHINE{$machine} };
    my @ops = ([ LOAD, 0, 0, 4 ], [ EQUAL, 1, 0, $arch ], [ RETURN, 0, 0, KILL ], [ LOAD, 0, 0, 0 ]);
    push @ops, [ AT_LEAST, 0, 1, 0x40000000 ], [ RETURN, 0, 0, REFUSE ] if $which == 0;    # (numbers of x32 mean other calls)
    for my $name (sort keys %ALLOWED) {
        my $number = $ALLOWED{$name}[$which] // next;
        push @ops, [ EQUAL, 0, 1, $number ], [ RETURN, 0, 0, ALLOW ];
    }
    for my $call (@WITH) {
        my ($numbers, @values) = @$call;
        push @ops, [ EQUAL, 0, 2 * @values + 2, $numbers->[$which] ], [ LOAD, 0, 0, 24 ], (map { ([ EQUAL, 0, 1, $_ ], [ RETURN, 0, 0, ALLOW ]) } @values), [ RETURN, 0, 0, REFUSE ];
    }
    return (@ops, [ RETURN, 0, 0, REFUSE ]);
}

# Puts it on this process, or dies when the system can't
sub apply ($class, $machine = machine()) {
    my $known = $MACHINE{$machine} or die "There is no filter for $machine processors\n";
    my (undef, undef, $seccomp, $prctl) = @$known;
    my @ops    = $class->program($machine);
    my $code   = join '', map { pack 'SCCL', @$_ } @ops;
    my $filter = pack 'S x6 P', scalar @ops, $code;
    syscall($prctl, 38, 1, 0, 0, 0) == 0 or die "The system can't keep a demo in: $!\n";      # PR_SET_NO_NEW_PRIVS
    syscall($seccomp, 1, 1, $filter) == 0 or die "The system can't keep a demo in: $!\n";    # SECCOMP_SET_MODE_FILTER, for all threads
    # A last look: whether opening what everybody may open is refused now
    die "The system doesn't keep a demo in\n" if open(my $file, '<', '/dev/null') || !$!{EPERM};
    return 1;
}

1;
