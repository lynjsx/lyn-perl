package Lyn::Dev::Ui;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Lyn Studio's and the Admin Console's pages: the files in lib/Lyn/Dev/ui, which are the same in every Lyn port (their
# API is docs/studio-api.md of lyn-php; t/33_shared_pages.t has their checksums). Only their placeholders are filled in.
use File::Basename ();
use File::Spec;
use Lyn::Json;

my %FILES;

# One of the files, as bytes
sub file ($class, $name) {
    return $FILES{$name} //= do {
        my $path = File::Spec->catfile(File::Basename::dirname(__FILE__), $name =~ /\.json\z/ ? () : 'ui', $name);
        open my $fh, '<:raw', $path or die "Cannot read $path: $!\n";
        local $/;
        <$fh>;
    };
}

# A page with its placeholders replaced (by bytes), all at once: a value that looks like a placeholder stays a value
sub page ($class, $name, %values) {
    my $html = $class->file($name);
    my $any  = join '|', map { quotemeta } sort { length $b <=> length $a } keys %values;
    $html =~ s/($any)/$values{$1}/g if length $any;
    return $html;
}

# JSON for a page's script, as bytes: no character that could end the script, or an attribute
sub script_json ($class, $data) {
    my $json = Lyn::Json->encoder->canonical(1)->encode($data);
    $json =~ s/([<>&'\x{2028}\x{2029}])/sprintf '\\u%04X', ord $1/ge;
    # (a quote inside a string: \" becomes \u0022; the ones around strings stay)
    $json =~ s/\\(?:(")|(.))/defined $1 ? '\\u0022' : "\\$2"/gse;
    # (bytes that were no text)
    $json =~ s/[\x{D800}-\x{DFFF}]/\x{FFFD}/g;
    utf8::encode($json);
    return $json;
}

1;
