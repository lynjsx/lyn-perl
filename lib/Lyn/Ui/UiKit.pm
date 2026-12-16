package Lyn::Ui::UiKit;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Basename qw(dirname basename);
use File::Path qw(make_path);
use File::Spec;
use JSON::PP ();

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

# Default install target for a project: `<ui_dir>/components`
sub components_dir ($class, $config) {
    return File::Spec->catdir($config->ui_dir, 'components');
}

# Copies a built-in component into $dest_dir; returns the written path
sub add ($class, $component, $dest_dir, %opts) {
    my $found = $class->find($component)
        or die "Unknown UI component '$component'. Available: " . join(', ', map { $_->{name} } @{ $class->catalog }) . "\n";
    return _write_component($found->{name}, _slurp($found->{file}), $dest_dir, $opts{overwrite});
}

# Packages any `.lynp` file into a shareable bundle (compiling it first); writes it to $opts{out} when given
sub export ($class, $file, %opts) {
    die "Component file not found: $file\n" unless defined($file) && -f $file;
    die "Only .lynp files can be exported: $file\n" unless $file =~ /\.lynp\z/;
    my $source   = _slurp($file);
    my $compiled = _compile($source, $file);
    my @names    = map { $_->{name} } @{ $compiled->{components} };
    die "No Lyn components found in $file\n" unless @names;

    my $name = _sanitize_name($opts{name} // basename($file, '.lynp'));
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

    my $name   = _sanitize_name($bundle->{name} // '');
    my $source = $bundle->{source};
    die "UI bundle is missing component source\n" unless defined($source) && !ref($source) && length($source);

    my $compiled = _compile($source, "$name.lynp");
    die "UI bundle '$name' contains no Lyn components\n" unless @{ $compiled->{components} };

    return _write_component($name, $source, $dest_dir, $opts{overwrite});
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

sub _write_component ($name, $source, $dest_dir, $overwrite) {
    my $safe = _sanitize_name($name);
    make_path($dest_dir) unless -d $dest_dir;
    my $path = File::Spec->catfile($dest_dir, "$safe.lynp");
    die "Component already exists: $path (pass --force to overwrite)\n" if -e $path && !$overwrite;
    _spew($path, $source);
    return $path;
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
