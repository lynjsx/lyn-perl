package Lyn::Compiler::DebugCode;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Encode qw(encode_utf8);
use JSON::PP ();
use MIME::Base64 qw(encode_base64);

# What the dev server adds for debuggers. A production page has none of it.
#
# Browser: PerlToJs marks the statements of handlers (and of the functions they call) with their .lynp line. browser()
# gives each marked statement a line of its own and adds an inline source map, so a breakpoint in the .lynp file stops
# in the code that runs on the click, and not when the page loads. The map names the file and doesn't hold its text:
# that has server code in it.
#
# Server: under Perl's debugger (perl -d), load_perl() loads a compiled file in the way that lets the debugger set
# breakpoints in it.

my @BASE64 = ('A' .. 'Z', 'a' .. 'z', 0 .. 9, '+', '/');

# The mark before a statement from this line, and the one after the last: what follows it isn't from a line anyone
# would stop on
sub mark ($line) { return "\x01$line\x02" }
sub done ()      { return "\x01\x02" }

sub strip ($code) { return $code =~ s/\x01\d*\x02//gr }

# Marked code, ready to run in a <script> that starts with a line break (see BrowserRuntime): $name is what the
# debugger lists the script as
sub browser ($code, $file, $name) {
    my @lines = ('');
    my @from  = (undef);
    for my $part (split /(\x01\d*\x02)/, $code) {
        if ($part =~ /\A\x01(\d*)\x02\z/) {
            my $line = $1;
            push @lines, '' if length $lines[-1];
            $from[$#lines] = length($line) ? $line : undef;
            next;
        }
        my ($first, @more) = split /\n/, $part, -1;
        $lines[-1] .= $first // '';
        push @lines, @more;
    }
    my $last = 0;
    # ("A": a place of its own with no source, since the line before it would count for it too)
    my @mappings = map {
        my $segment = 'A';
        if (defined $from[$_]) {
            $segment = 'AA' . _vlq($from[$_] - 1 - $last) . 'A';
            $last = $from[$_] - 1;
        }
        $segment;
    } 0 .. $#lines;
    my $map = JSON::PP->new->utf8->canonical->encode({
        version => 3, sources => [ file_url($file) ], names => [], mappings => join(';', '', @mappings),
    });
    return join("\n", @lines) . "\n//# sourceURL=$name\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,"
        . encode_base64($map, '');
}

sub _vlq ($n) {
    $n = $n < 0 ? (-$n << 1) | 1 : $n << 1;
    my $out = '';
    while (1) {
        my $digit = $n & 31;
        $n >>= 5;
        $out .= $BASE64[ $n ? $digit | 32 : $digit ];
        return $out unless $n;
    }
}

sub file_url ($path) {
    $path = encode_utf8($path) if utf8::is_utf8($path);
    $path =~ tr{\\}{/};
    $path = "/$path" if $path =~ m{\A[A-Za-z]:/};
    $path =~ s{([^A-Za-z0-9/._~:-])}{sprintf '%%%02X', ord $1}ge;
    return "file://$path";
}

# Whether this process runs under Perl's debugger
sub debugging () { return defined(&DB::DB) && ($^P & 0x02) ? 1 : 0 }

# Runs $code, compiled from $file, and returns what it returns (dies when it doesn't compile). Perl's debugger has
# breakpoints only for code it read from a file, under the name its #line gives, and not for an eval: so this is a
# `require`, of a file that only @INC knows.
sub load_perl ($code, $file) {
    state $seq = 0;
    my $name = 'Lyn/Compiled/Debug' . ++$seq . '.pm';
    my $text = encode_utf8("use utf8; $code");
    my $hook = sub ($self, $wanted) {
        return unless $wanted eq $name;
        open my $fh, '<', \$text or die "Cannot read compiled code: $!";
        return $fh;
    };
    # The lines of the file as it was before: the debugger keeps their statements, which may be gone
    my $known = $main::{"_<$file"};
    @{ *{$known}{ARRAY} } = () if $known;
    unshift @INC, $hook;
    my $ok  = eval { require $name };
    my $err = $@;
    @INC = grep { !ref($_) || $_ != $hook } @INC;
    delete $INC{$name};
    die $err unless $ok;
    # Its breakpoints, in the new code
    if ($known) {
        my ($lines, $breaks) = (*{$known}{ARRAY}, *{$known}{HASH});
        # (a copy: what is assigned to itself changes nothing, and it is the change that the debugger acts on)
        $breaks->{$_} = "$breaks->{$_}" for grep { /\A\d+\z/ && defined $lines->[$_] } keys %$breaks;
    }
    return $ok;
}

1;
