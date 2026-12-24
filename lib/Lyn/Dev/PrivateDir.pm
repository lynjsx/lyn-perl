package Lyn::Dev::PrivateDir;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Folders that only this user can open, for what Studio keeps (mails, results of tasks) and for demos
use File::Basename ();
use File::Path ();
use File::Spec;

my $WINDOWS = $^O eq 'MSWin32';

# Whether $dir is a folder of this user's that nobody else can open. (Windows has no such modes: there it is in the user's
# own folder)
sub is_private ($class, $dir) {
    my @st = lstat($dir) or return 0;
    return 0 unless -d _ && !-l $dir;
    return $WINDOWS || ($st[4] == $> && !($st[2] & 077)) ? 1 : 0;
}

# $dir, made if needed; undef when there can't be one
sub ensure ($class, $dir) {
    File::Path::make_path(File::Basename::dirname($dir), { error => \my $ignored });
    if (!mkdir($dir, 0700) && -d $dir && !-l $dir) {
        my @st = lstat($dir);
        chmod 0700, $dir if $st[4] == $> && $st[2] & 077;
    }
    return $class->is_private($dir) ? $dir : undef;
}

# A folder for this user's temporary files, the same one for every process
sub temp ($class, $name) {
    my $top = $class->ensure(File::Spec->catdir(File::Spec->tmpdir, "lyn-perl-$>"));
    return ($top && $class->ensure(File::Spec->catdir($top, $name)))
        // die 'There is no private folder for temporary files in ' . File::Spec->tmpdir . "\n";
}

1;
