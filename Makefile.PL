use v5.34;
use strict;
use warnings;
use File::Find;
use ExtUtils::MakeMaker;

my %PM;
find(sub {
    my $src = $File::Find::name;
    # Besides the modules: .lynp, the built-in UI kit components (lib/Lyn/Ui/components), and the pages of Studio and the
    # Admin Console (lib/Lyn/Dev)
    return unless -f $_ && (/\.(?:pm|lynp)\z/ || ($src =~ m{\Alib/Lyn/Dev/} && /\.(?:html|js|json)\z/));
    (my $rel = $src) =~ s{\Alib/}{};
    $PM{$src} = "\$(INST_LIB)/$rel";
}, 'lib');

if (-d 'runtime/dist') {
    opendir my $dh, 'runtime/dist' or die "Cannot read runtime/dist: $!";
    for my $f (readdir $dh) {
        next unless -f "runtime/dist/$f";
        $PM{"runtime/dist/$f"} = "\$(INST_LIB)/Lyn/Runtime/dist/$f";
    }
    closedir $dh;
}

WriteMakefile(
    NAME             => 'Lyn',
    DISTNAME         => 'lyn-perl',
    VERSION_FROM     => 'lib/Lyn.pm',
    ABSTRACT         => 'Zero-dependency JSX-in-Perl (.lynp) reactive web framework for PSGI, Mojolicious, Dancer2 & standalone',
    AUTHOR           => 'Lyn Framework Contributors',
    LICENSE          => 'mit',
    MIN_PERL_VERSION => '5.034',
    EXE_FILES        => ['bin/lynp'],
    PM               => \%PM,
    PREREQ_PM        => {}, # Zero CPAN runtime dependencies! Uses Perl core only.
    META_MERGE       => {
        'meta-spec' => { version => 2 },
        resources   => {
            homepage   => 'https://lynjsx.com/perl',
            repository => {
                type => 'git',
                url  => 'https://github.com/lynjsx/lyn-perl.git',
                web  => 'https://github.com/lynjsx/lyn-perl',
            },
        },
    },
);

# (an app that connects another database through DBI does without)
print "Note: the apps of `lynp new` keep their data in SQLite, and the sqlite3 tool is missing.\n"
    . "  Ubuntu, Debian: sudo apt install sqlite3     macOS: brew install sqlite\n"
    unless grep { length && -x "$_/sqlite3" } split /:/, $ENV{PATH} // '';
