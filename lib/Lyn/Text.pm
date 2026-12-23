package Lyn::Text;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Texts of any origin as characters. A Perl string doesn't say whether it holds characters or the bytes of a file or a
# socket, and two that are `eq` can be sent as different bytes: what sends, keeps or shows a text asks here first.
use Encode ();
use Scalar::Util ();

# A text as characters, marked as such: UTF-8 bytes are decoded (a broken one becomes U+FFFD), and other text that isn't
# marked is what Perl takes it for ("caf\xe9" is "café").
sub chars ($class, $text) {
    return undef unless defined $text;
    my $chars = "$text";
    if (!utf8::is_utf8($chars)) {
        return $chars unless $chars =~ /[\x80-\xff]/;
        if ($chars =~ /[\xc2-\xf4][\x80-\xbf]/) { $chars = Encode::decode('UTF-8', $chars, Encode::FB_DEFAULT()) }
        else                                    { utf8::upgrade($chars) }
    }
    # (what no UTF-8 can hold: half a surrogate pair, and numbers past the last character)
    $chars =~ s/[^\x{0}-\x{D7FF}\x{E000}-\x{10FFFF}]/\x{FFFD}/g if $chars =~ /[^\x{0}-\x{D7FF}]/;
    return $chars;
}

# The same as UTF-8 bytes
sub bytes ($class, $text) {
    my $bytes = $class->chars($text) // '';
    utf8::encode($bytes);
    return $bytes;
}

# At most $most characters of a text, then an ellipsis when there was more
sub cut ($class, $text, $most) {
    return length($text) > $most ? substr($text, 0, $most) . "\x{2026}" : $text;
}

# At most $most bytes of a text's UTF-8, then an ellipsis when there was more
sub cut_bytes ($class, $text, $most) {
    my $bytes = $class->bytes($text);
    return $text if length($bytes) <= $most;
    $most-- while $most > 0 && (ord(substr $bytes, $most, 1) & 0xC0) == 0x80;    # (in the middle of a character)
    my $start = substr($bytes, 0, $most);
    utf8::decode($start);
    return $start . "\x{2026}";
}

# (the start of a text, whether something of it is missing): at most $most bytes of it, then an ellipsis. The rest is
# never looked at: a mail of many megabytes costs no more than what is kept of it.
sub start ($class, $text, $most) {
    return ('', 0) unless defined $text;
    my $head = $class->chars(substr("$text", 0, $most + 4));    # (4: a character that is cut there is behind the limit)
    my $cut  = $class->cut_bytes($head, $most);
    return ($cut, length("$text") > $most + 4 || $cut ne $head ? 1 : 0);
}

# The name of an object's class without its package; "custom" when it has none
sub name_of ($class, $object) {
    my $name = (Scalar::Util::blessed($object) // '') =~ s/.*:://sr;
    return $name =~ /\A\w+\z/ && $name !~ /\A(?:__ANON__|main|CODE|HASH|ARRAY)\z/ ? $name : 'custom';
}

1;
