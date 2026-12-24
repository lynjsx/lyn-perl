package Lyn::Env;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Errno ();

# The values read from .env files by load(), for Studio's .env view (the process environment is not in here)
my %LOADED;
# The ones of them that load() put into the process environment
my %FROM_FILE;

# Reads a .env file, when there is one. Dies when it can't be read: what it says (that this is production, a password) would
# be missing without a word.
sub load ($class, $path = '.env', %opts) {
    my $overwrite = $opts{overwrite} ? 1 : 0;
    return {} unless defined $path && length $path;
    if (!-f $path) {
        my ($none, $why) = ($!{ENOENT} || $!{ENOTDIR}, "$!");
        return {} if $none || -e $path;    # (or a folder)
        die "Could not read the env file $path: $why\n";
    }
    open my $fh, '<:raw', $path or die "Could not read the env file $path: $!\n";
    my %loaded;
    while (my $raw = <$fh>) {
        # (UTF-16: none of its names would be found, and nobody would hear of it)
        die "Could not read the env file $path: it is not a text file in UTF-8 (UTF-16, perhaps)\n" if $raw =~ /\0/ || $. == 1 && $raw =~ /\A(?:\xff\xfe|\xfe\xff)/;
        utf8::decode($raw);    # (a line that isn't UTF-8 is read as Latin-1: a letter of a password isn't lost)
        $raw =~ s/\A\x{feff}// if $. == 1;
        $raw =~ s/^\s+|\s+$//g;
        next if $raw eq '' || $raw =~ /\A#/;
        $raw =~ s/\Aexport\s+//;
        next unless index($raw, '=') >= 0;

        my ($k, $v) = split(/=/, $raw, 2);
        $k =~ s/^\s+|\s+$//g;
        next unless length($k);

        $v =~ s/^\s+|\s+$//g;
        # A quoted value ends at its closing quote: a comment may follow. (The second form: quotes in it that nobody escaped)
        my $end = qr/\s*(?:#.*)?\z/;
        if ($v =~ /\A"((?:[^"\\]|\\.)*+)"$end/ || $v =~ /\A"(.*)"$end/) {
            $v = $1;
            $v =~ s/\\n/\n/g;
            $v =~ s/\\r/\r/g;
            $v =~ s/\\t/\t/g;
            $v =~ s/\\"/"/g;
        } elsif ($v =~ /\A'([^']*+)'$end/ || $v =~ /\A'(.*)'$end/) {
            $v = $1;
        } else {
            $v =~ s/\A["']//;    # (one that nothing closes)
            $v =~ s/\s+#.*\z//;
            $v =~ s/\s+\z//;
        }

        $loaded{$k} = $v;
        $LOADED{$k} = $v;
        # (the process environment holds bytes: UTF-8 here, as a shell writes them; get() gives text)
        my ($name, $bytes) = map { my $s = $_; utf8::encode($s); $s } $k, $v;
        next unless $overwrite || !exists $ENV{$name};
        $ENV{$name} = $FROM_FILE{$name} = $bytes;
    }
    close $fh;
    return \%loaded;
}

# A value loaded from a .env file by load() (not the process environment), or undef.
sub loaded ($class, $key) { defined($key) ? $LOADED{$key} : undef }

# The keys loaded from .env files by load(), sorted.
sub loaded_keys ($class) { [ sort keys %LOADED ] }

# Forgets what load() read (for tests); %ENV is left as it is.
sub reset_loaded ($class) { %LOADED = %FROM_FILE = (); return; }

# Hides the middle of a value, keeping a few characters at each end so two values can be told apart:
# under 8 characters it is hidden whole, 8-15 keep 2 at each end, 16 or more keep 4. By character, so a
# multibyte character is never cut in half (a UTF-8 byte string is decoded first).
sub mask_middle ($class, $value) {
    my $s = $value // '';
    utf8::decode($s) unless utf8::is_utf8($s);
    my $len = length($s);
    return "\x{2022}" x 8 if $len < 8;
    my $keep = $len >= 16 ? 4 : 2;
    return substr($s, 0, $keep) . ("\x{2022}" x 8) . substr($s, -$keep);
}

# A variable of the process environment (also one that load() put there), as text
sub get ($class, $key, $default = undef) {
    utf8::encode(my $name = $key);
    my $val = $ENV{$name};
    return $default unless defined($val) && $val ne '';
    utf8::decode($val);    # (bytes that aren't UTF-8 stay as they are)
    return $val;
}

sub int ($class, $key, $default = 0) {
    my $val = $class->get($key);
    return defined($val) ? int($val) : int($default);
}

sub bool ($class, $key, $default = 0) {
    my $val = $class->get($key);
    return $default ? 1 : 0 unless defined $val;
    return (lc($val) =~ /\A(?:1|true|yes|on)\z/) ? 1 : 0;
}

# Production detection shared by Config, Auth and Studio. An explicit LYN_ENV always wins; otherwise the
# conventional PSGI / Mojolicious signals (PLACK_ENV=deployment|production, MOJO_MODE=production) count.
# `prod` counts as production too: read as development it would turn on detailed errors and the dev tools.
# A .env file can say "production", but not that a server which says so isn't: a .env copied from a developer's
# computer (APP_ENV=development) must not open the dev tools under Starman, which sets PLACK_ENV=deployment.
# A name in LYN_ENV or APP_ENV that isn't one of $DEVELOPMENT counts as production too (`staging`, or a misspelled
# `prodution`), and the log says so once.
my $DEVELOPMENT = qr/\A(?:dev(?:elopment)?|local|test(?:ing)?)\z/i;

# An app that `lynp build` compiled was built for a server: without any word about where it runs, that is production.
# (plackup's PLACK_ENV=development is its default, nobody's word.) `lynp serve` is where one develops, also after a build.
my $BUILT = 0;
sub built ($class, $yes) { $BUILT = $yes ? 1 : 0; return }

sub is_production ($class = __PACKAGE__) {
    for my $key (qw(LYN_ENV APP_ENV)) {
        my $val = _stage($key);
        next unless length $val;
        if ($val !~ $DEVELOPMENT) {
            _say_unknown($class->unknown_stage);
            return 1;
        }
        return 0 unless defined $FROM_FILE{$key} && $FROM_FILE{$key} eq $ENV{$key};
    }
    my $plack = lc($ENV{PLACK_ENV} // '');
    return 1 if $plack eq 'deployment' || $plack eq 'production';
    return 1 if lc($ENV{MOJO_MODE} // '') eq 'production';
    return 1 if $BUILT && !grep { length _stage($_) } qw(LYN_ENV APP_ENV);
    return 0;
}

sub _stage ($key) { return ($ENV{$key} // '') =~ s/\A\s+|\s+\z//gr }

# What to tell a developer when this is production only because the environment's name isn't known, or undef
sub unknown_stage ($class = __PACKAGE__) {
    my ($key) = grep { length _stage($_) && _stage($_) !~ $DEVELOPMENT } qw(LYN_ENV APP_ENV);
    return undef if !defined $key || _stage($key) =~ /\Aprod(?:uction)?\z/i;
    (my $name = substr(_stage($key), 0, 60)) =~ s/[^\x20-\x7e]+/?/g;
    return "$key=$name counts as production. Where you develop, write local, development or test";
}

my $SAID = '';
sub _say_unknown ($note) {
    return if !defined $note || $note eq $SAID;
    $SAID = $note;
    print STDERR "[lyn] $note\n";
    return;
}

sub require_key ($class, $key) {
    my $val = $class->get($key);
    die "Required environment variable $key is missing" unless defined $val;
    return $val;
}

1;
