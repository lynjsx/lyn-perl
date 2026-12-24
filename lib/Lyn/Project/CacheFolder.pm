package Lyn::Project::CacheFolder;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Cwd ();
use Errno ();
use File::Basename ();
use File::Spec;

# What `lynp clear` deletes. lyn.json's "cache" can name any folder, also one with the app or with somebody else's files
# in it: a folder that holds something of the app is refused, one named .lyn-cache goes whole, and of any other only the
# files that Lyn makes there. Links are removed, never followed.

use constant NAME => '.lyn-cache';

# The names Lyn gives files, by folder, the innermost first. An app can have a studio/ too: what has another name stays.
my @OURS = (
    [ 'studio/mail' => qr/\A(?:[0-9]{16}-[0-9a-f]{8}\.json|[0-9a-f]{12}\.tmp)\z/ ],
    [ 'studio/runs' => qr/\A[0-9]{16}-[0-9a-f]{8}-[0-9a-f]{40}\.run\z/ ],
    [ 'studio'      => qr/\A(?:on\.json|schedule\.json|schedule\.lock|[0-9a-f]{12}\.tmp)\z/ ],
    [ ''            => qr/\A(?:Lyn_Compiled_M_[0-9]+_[0-9a-f]+\.pm|studio-profiler\.jsonl|dev-secret(?:\.[0-9]+\.[0-9a-f]{16})?|remote-ui-[0-9a-f]{64}\.json)\z/ ],
);

# Dies when nothing was deleted, or not everything; the message says why.
sub clear ($class, $config) {
    # (names as the file system has them, so that those of readdir can be added)
    my $path = _bytes($config->cache_dir);
    return if !-e $path && $!{ENOENT};
    my $real = _real($path);
    my $said = q{lyn.json's "cache" is } . _shown($config->cache_as_written);
    die "$said, which can't be read: nothing was deleted\n" unless defined $real;
    if (defined(my $held = _held_by($real, $config))) { die "$said, which holds $held: nothing was deleted\n" }
    die "$said, which isn't a folder: nothing was deleted\n" unless -d $real;

    my @stuck;
    if (File::Basename::basename($real) eq NAME) {
        _delete_tree("$real/$_", \@stuck) for _children($real, \@stuck);
    } else {
        _delete_ours($real, @$_, \@stuck) for @OURS;
    }
    # A link stays, and so does the folder it leads to
    my $is_link = -l ($path =~ s{(?<=.)/+\z}{}r);
    _delete($real, \@stuck) if !$is_link && !@stuck && !_children($real, \@stuck);
    die q{Couldn't delete } . _shown(join ', ', @stuck) . "\n" if @stuck;
    return;
}

sub _bytes ($text) {
    utf8::encode($text) if utf8::is_utf8($text);
    return $text;
}

sub _shown ($text) { return _bytes($text) =~ s/([\x00-\x1f\x7f])/sprintf '\\x%02x', ord $1/ger }

# The path without links and `..`; undef when there is none
sub _real ($path) {
    my $real = eval { Cwd::realpath($path) };
    return defined $real && -e $real ? $real : undef;
}

# What of the app is in this folder, or is this folder; undef when nothing is
sub _held_by ($folder, $config) {
    my $root = _bytes($config->root);
    return 'the app itself' if _holds($folder, $root);
    my @own = (@{ $config->{sources} }, $config->source_dirs, $config->components_dir, $config->public_dir, $config->migrations_dir, $config->database);
    for my $thing ((map { _bytes($_) } grep { defined } @own), map { "$root/$_" } qw(app storage lyn.json .git)) {
        next unless _holds($folder, $thing);
        return q{the app's } . _shown(index($thing, "$root/") == 0 ? substr($thing, length($root) + 1) : $thing);
    }
    return undef;
}

# Whether $thing is this folder or lies in it, as written or with links resolved. The file system compares, so upper and
# lower case count where they do there. A thing that doesn't exist yet counts by the folders above it that do.
sub _holds ($folder, $thing) {
    my $there = _file($folder);
    my $at    = $thing;
    while (1) {
        # (where it is, and where it is written: it can be a link)
        for my $from (grep { defined } _real($at), _real(File::Basename::dirname($at))) {
            for (my $up = $from; ; $up = File::Basename::dirname($up)) {
                return 1 if _file($up) eq $there;
                last if $up eq File::Basename::dirname($up);
            }
        }
        return 0 if $at eq File::Basename::dirname($at) || (-e $at && $thing =~ m{/\.\.(?:/|\z)});
        $at = File::Basename::dirname($at);
    }
}

sub _file ($path) { return join ':', (stat $path)[ 0, 1 ] }

sub _children ($folder, $stuck) {
    opendir(my $dir, $folder) or do { push @$stuck, $folder; return };
    return grep { $_ ne '.' && $_ ne '..' } readdir $dir;
}

sub _delete_ours ($top, $folder, $names, $stuck) {
    my $in = $top;
    for my $part (split m{/}, $folder) {
        $in .= "/$part";
        return if -l $in || !-d $in;    # (Lyn makes no links)
    }
    for my $name (grep { $_ =~ $names } _children($in, $stuck)) {
        _delete("$in/$name", $stuck) if -l "$in/$name" || !-d "$in/$name";
    }
    _delete($in, $stuck) if $in ne $top && !_children($in, $stuck);
    return;
}

# A file, a link, or a folder with all that is in it
sub _delete_tree ($path, $stuck) {
    my $before = @$stuck;
    if (!-l $path && -d $path) { _delete_tree("$path/$_", $stuck) for _children($path, $stuck) }
    _delete($path, $stuck) if @$stuck == $before;
    return;
}

sub _delete ($path, $stuck) {
    return if (!-l $path && -d $path ? rmdir $path : unlink $path) || $!{ENOENT};
    push @$stuck, $path unless grep { $_ eq $path } @$stuck;
    return;
}

1;
