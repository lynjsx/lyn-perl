package Lyn::SourceFile;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;

# The names of Lyn's source files. Card.lynp and Card.lpl are the same kind of file: a project may use either extension,
# or both side by side. "extension" in lyn.json says which one the generators write.

# The extensions a source file may have, the default first
sub extensions ($class) { return ('lynp', 'lpl') }

sub default_extension ($class) { return ($class->extensions)[0] }

sub is_extension ($class, $ext) { return scalar(grep { $_ eq ($ext // '') } $class->extensions) ? 1 : 0 }

my $ENDS = do { my $any = join '|', __PACKAGE__->extensions; qr/\.(?:$any)\z/ };

sub is ($class, $path) { return $path =~ m{[^/\\]$ENDS} ? 1 : 0 }

# The file's name without its folder and extension: ui/pages/index.lpl => index
sub name ($class, $path) {
    my $base = $path =~ s{.*[/\\]}{}sr;
    return $class->is($base) ? $base =~ s/$ENDS//r : $base;
}

# The path without its extension: users/[id].lynp => users/[id]
sub without_extension ($class, $path) { return $class->is($path) ? $path =~ s/$ENDS//r : $path }

# Where a generator writes $name in $dir: the file that is there with either extension (so a component never gets a
# second file beside its first), else a new one with $extension.
sub target ($class, $dir, $name, $extension = undef) {
    for my $ext ($class->extensions) {
        my $path = File::Spec->catfile($dir, "$name.$ext");
        return $path if -e $path || -l $path;
    }
    return File::Spec->catfile($dir, "$name." . ($extension // $class->default_extension));
}

1;
