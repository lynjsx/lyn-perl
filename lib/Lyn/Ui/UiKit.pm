package Lyn::Ui::UiKit;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Errno ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL O_TRUNC O_NOFOLLOW);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use Lyn::SourceFile;
use File::Spec;
use JSON::PP ();

use Lyn::Compiler::Analyzer;
use Lyn::Compiler::FileCompiler;

# Shareable UI component library (`lynp ui:list`, `ui:add`, `ui:export`, `ui:install`).
#
# Install a built-in component into your project's `ui/components/` folder, or package any `.lynp` component into a
# portable `.lyn-ui.json` bundle (schema `lyn-ui/v1`, the same bundle format Lyn PHP uses, tagged `lang: lynp`) to
# share on GitHub or an online UI library. Every `.lynp` file compiles into its own package, so unlike Lyn PHP there
# is no namespace to rewrite: components are found by name anywhere under `ui/`.

our $SCHEMA = 'lyn-ui/v1';
our $LANG   = 'lynp';

my $COMPONENTS_DIR = File::Spec->catdir(dirname(File::Spec->rel2abs(__FILE__)), 'components');
my $MAX_BUNDLE     = 2 * 1024 * 1024;
my $MAX_SOURCE     = 200_000;    # bytes of a component to install: compiling takes many times the memory; the built-in ones have a few thousand

my @CATALOG = (
    {
        name        => 'DataTable',
        version     => '1.0.0',
        category    => 'Data',
        description => 'Advanced data table with live search, column sorting, row selection, per-page selector, and pagination.',
        tags        => [qw(table list sort search pagination)],
    },
    {
        name        => 'Pagination',
        version     => '1.0.0',
        category    => 'Navigation',
        description => 'Windowed page navigation bar with ellipsis, Prev/Next, and item range summary.',
        tags        => [qw(pagination navigation ssr spa)],
    },
    {
        name        => 'VirtualList',
        version     => '1.0.0',
        category    => 'Data',
        description => 'High-performance virtualized list rendering only visible rows (+ overscan) for 10,000+ items.',
        tags        => [qw(virtual list performance scroll)],
    },
    {
        name        => 'CrudPanel',
        version     => '1.0.0',
        category    => 'CRUD',
        description => 'Interactive CRUD panel with search, pagination, inline Create/Edit form with validation, and Delete.',
        tags        => [qw(crud table form admin)],
    },
);

# Built-in components, in display order: [ { name, version, category, description, tags, file } ]
sub catalog ($class) {
    return [ map { +{ %$_, tags => [ @{ $_->{tags} } ], file => File::Spec->catfile($COMPONENTS_DIR, "$_->{name}.lynp") } } @CATALOG ];
}

sub find ($class, $name) {
    for my $item (@{ $class->catalog }) {
        return $item if lc($item->{name}) eq lc($name // '');
    }
    return undef;
}

# Default install target for a project: lyn.json's "components", ui/components unless set
sub components_dir ($class, $config) { return $config->components_dir }

# Copies a built-in component into $dest_dir; returns the written path
sub add ($class, $component, $dest_dir, %opts) {
    my $found = $class->find($component)
        or die "Unknown UI component '$component'. Available: " . join(', ', map { $_->{name} } @{ $class->catalog }) . "\n";
    return _write_component($found->{name}, _slurp($found->{file}), $dest_dir, %opts);
}

# Packages any source file (.lynp, .lpl) into a shareable bundle (compiling it first); writes it to $opts{out} when given. With
# `components` (the project's, by name), the bundle says under `requires` which of the others it uses.
sub export ($class, $file, %opts) {
    die "Component file not found: $file\n" unless defined($file) && -f $file;
    die "Only .lynp and .lpl files can be exported: $file\n" unless Lyn::SourceFile->is($file);
    my $source   = _slurp($file);
    my $compiled = _compile($source, $file);
    my @names    = map { $_->{name} } @{ $compiled->{components} };
    die "No Lyn components found in $file\n" unless @names;

    my $name = _sanitize_name($opts{name} // Lyn::SourceFile->name($file));
    my $bundle = {
        schema      => $SCHEMA,
        lang        => $LANG,
        name        => $name,
        version     => '' . ($opts{version}     // '1.0.0'),
        description => '' . ($opts{description} // "Shareable Lyn Perl UI component ($name)"),
        author      => '' . ($opts{author}      // ''),
        license     => '' . ($opts{license}     // 'MIT'),
        tags        => [ @{ $opts{tags} // ['lyn-ui'] } ],
        components  => \@names,
        source      => $source,
    };
    my $known = $opts{components} // {};
    my @uses  = grep { exists $known->{$_} } $class->uses($source, $file);
    $bundle->{requires} = \@uses if @uses;

    if (defined $opts{out}) {
        my $dir = dirname($opts{out});
        make_path($dir) unless -d $dir;
        _spew($opts{out}, JSON::PP->new->canonical->pretty->encode($bundle));
    }
    return $bundle;
}

# Installs a `.lyn-ui.json` bundle (file path or raw JSON) into $dest_dir after validating that it compiles.
# The bundle's code is transpiled to check it but never run here; it runs when your app loads it, so review
# bundles from people you don't trust before installing them.
sub install ($class, $path_or_json, $dest_dir, %opts) {
    my $raw = $path_or_json // '';
    my $from_file = ($raw !~ /\A\s*\{/ && -f $raw) ? 1 : 0;
    if ($from_file) {
        die "UI bundle is too large (max 2 MiB)\n" if -s $raw > $MAX_BUNDLE;
        open my $fh, '<:raw', $raw or die "Cannot read $raw: $!\n";
        local $/;
        $raw = <$fh>;
        close $fh;
    }
    die "UI bundle is too large (max 2 MiB)\n" if length($raw) > $MAX_BUNDLE;

    # A file holds UTF-8 bytes; pasted JSON (CLI argument decoded by the caller, Studio request) is already characters
    my $json   = JSON::PP->new->max_depth(32);
    $json->utf8 if $from_file;
    my $bundle = eval { $json->decode($raw) };
    die "Invalid .lyn-ui.json bundle: " . _first_line($@) . "\n" unless ref($bundle) eq 'HASH';
    die "Unsupported UI bundle schema (expected $SCHEMA)\n" unless ($bundle->{schema} // '') eq $SCHEMA;

    my $lang = $bundle->{lang} // 'lyn';
    if ($lang ne $LANG) {
        die "This bundle holds a Lyn PHP (.lyn) component; Lyn Perl needs a .lynp bundle (lang \"$LANG\")\n" if $lang eq 'lyn';
        die "Unsupported UI bundle language '$lang' (expected \"$LANG\")\n";
    }

    for my $key (qw(name source)) {
        die "The UI bundle's \"$key\" must be text\n" if ref $bundle->{$key};
    }
    my $source = $bundle->{source} // '';
    die "UI bundle is missing component source\n" unless length $source;
    my @requires = ref($bundle->{requires}) eq 'ARRAY' ? grep { defined && !ref } @{ $bundle->{requires} } : ();
    return $class->install_source($bundle->{name}, $source, $dest_dir, %opts, requires => \@requires);
}

# Checks a component's source and writes it into $dest_dir as <Name>.lynp (or `extension`); returns the path. With `components` (the
# names a project has), a component that uses others the project doesn't have isn't installed: it couldn't render.
sub install_source ($class, $name, $source, $dest_dir, %opts) {
    $name = _sanitize_name($name);
    utf8::encode(my $bytes = $source);
    die "$name is larger than 200,000 bytes, the most a component to install may have\n" if length($bytes) > $MAX_SOURCE;
    my $compiled = _compile($source, "$name.lynp");
    die "UI bundle '$name' contains no Lyn components\n" unless @{ $compiled->{components} };
    if ($opts{components}) {
        my %have = map { $_ => 1 } @{ $opts{components} };
        my %seen;
        my @missing = grep { !$have{$_} && !$seen{$_}++ } @{ $opts{requires} // [] }, $class->uses($source, "$name.lynp");
        die "$name needs " . join(', ', @missing) . ", which this project doesn't have: install that first\n" if @missing;
    }
    return _write_component($name, $source, $dest_dir, %opts);
}

# The components a source uses but doesn't declare, in order
sub uses ($class, $source, $file) {
    require Lyn::Project::Graph;
    my $analysis = Lyn::Compiler::Analyzer->new($source, file => $file)->analyze;
    my (@uses, %seen);
    $seen{ $_->{name} } = 1 for @{ $analysis->{components} };
    Lyn::Project::Graph::_jsx_code($_->{body}, $analysis->{jsx_nodes} // [], sub ($tag) { push @uses, $tag->{name} unless $seen{ $tag->{name} }++ })
        for @{ $analysis->{components} };
    return @uses;
}

sub _compile ($source, $file) {
    my $c = eval { Lyn::Compiler::FileCompiler->compile_source($source, file => $file) };
    if (my $err = $@) {
        my $msg = ref($err) && $err->can('message') ? $err->message : _first_line($err);
        $msg = "$file: $msg" unless index($msg, $file) >= 0;
        die "Component does not compile: $msg\n";
    }
    return $c;
}

# (`extension`: the project's, for a new file; one that is there with the other extension is the component's file)
sub _write_component ($name, $source, $dest_dir, %opts) {
    my $path = Lyn::SourceFile->target($dest_dir, _sanitize_name($name), $opts{extension});
    utf8::encode($source);
    write_new($path, $source, $opts{overwrite}, 'Component');
    return $path;
}

# Writes a generated or installed file. Never through a symbolic link: that would change a file outside the folder it
# goes to. Without $overwrite the file is created or it fails: of two at once, one writes it and the other says it exists.
sub write_new ($path, $bytes, $overwrite, $what) {
    die "$path is a symbolic link; not writing through it\n" if -l $path;
    my $dir = dirname($path);
    make_path($dir, { error => \my $problems }) unless -d $dir;
    die "Cannot create $dir\n" unless -d $dir;
    my $fh;
    if (!sysopen $fh, $path, O_WRONLY | O_CREAT | O_NOFOLLOW | ($overwrite ? O_TRUNC : O_EXCL), 0666) {
        die "$what already exists: $path (pass --force to overwrite)\n" if $!{EEXIST};
        die "Cannot write $path: $!\n";
    }
    print {$fh} $bytes and close $fh or die "Cannot write $path: $!\n";
    return;
}

sub _sanitize_name ($name) {
    $name = '' unless defined $name && !ref $name;
    die "Invalid component name: '$name'\n" if $name =~ m{[/\\]} || index($name, '..') >= 0;
    (my $clean = $name) =~ s/[^A-Za-z0-9_]//g;
    die "Invalid component name: '$name'\n" unless $clean =~ /\A[A-Za-z]/;
    return ucfirst($clean);
}

sub _slurp ($path) {
    open my $fh, '<:encoding(UTF-8)', $path or die "Cannot read $path: $!\n";
    local $/;
    my $s = <$fh>;
    close $fh;
    return $s;
}

sub _spew ($path, $content) {
    open my $fh, '>:encoding(UTF-8)', $path or die "Cannot write $path: $!\n";
    print $fh $content;
    close $fh or die "Cannot write $path: $!\n";
}

sub _first_line ($err) {
    my $s = "$err";
    $s =~ s/\n.*//s;
    $s =~ s/ at \S+ line \d+\.?\z//;
    return $s;
}

1;
