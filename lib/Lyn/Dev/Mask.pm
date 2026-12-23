package Lyn::Dev::Mask;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# The one place that takes secrets out of messages before Lyn Studio or the Admin Console shows or keeps them: a driver's
# message can repeat the address it was given, password included.
use Scalar::Util ();
use Lyn::Env;
use Lyn::Text;

use constant {
    TEXT       => "\x{2022}" x 8,
    CHARACTERS => 1000,
    BYTES      => 64 * 1024,    # more of a message than this isn't even looked at
};

# Settings whose names say that their value is a secret
my $SECRET = qr/SECRET|TOKEN|PASS|PWD|KEY|CREDENTIAL|AUTH|PRIVATE|SALT|PEM|CERT|DSN|DATABASE_URL/i;

# Of the shell and the system, and no secrets, though their names look like it: every message with the path of the app's
# folder would lose it
my %NO_SECRET = map { $_ => 1 } qw(PWD OLDPWD SSH_AUTH_SOCK XAUTHORITY);

sub is_secret_name ($class, $name) { return $name =~ $SECRET && !$NO_SECRET{$name} ? 1 : 0 }

# What secrets() leaves of an error's message, at most 1,000 characters of it
sub message ($class, $message) {
    my ($start) = Lyn::Text->start($message, BYTES);
    return Lyn::Text->cut($class->secrets($start), CHARACTERS);
}

# What a `die` said, without the place in the code at its end, and masked
sub error ($class, $err) {
    my ($text) = Lyn::Text->start(Scalar::Util::blessed($err) && $err->can('message') ? $err->message : $err, BYTES);
    return $class->message(_without_place($text));
}

sub _without_place ($text) {
    $text =~ s/\s+\z//;
    return $text =~ s/ at \S[^\n]*? line \d+(?:, <[^>\n]*> (?:line|chunk) \d+)?\.?\z//r =~ s/\s+\z//r;
}

# The message without the user and password of an address (also one that can't be parsed, or without a scheme), the values
# of password= and the like, the values of secret settings, and the arguments of the calls in a trace (Carp's confess)
sub secrets ($class, $message, $settings = $class->settings) {
    my $text = Lyn::Text->chars($message) // '';
    $text =~ s/^(\t[\w:]++\()[^\n]+(\) called at )/$1...$2/gm if index($text, ' called at ') >= 0;
    $text =~ s/$settings/TEXT/ge if $settings;
    $text =~ s/(\S++)/_address($1)/ge if index($text, '@') >= 0;
    $text =~ s/\b(password|passwd|pwd)(\s*=\s*)(?:"[^"]*+"?|'[^']*+'?|[^\s;,&)]++)/$1 . $2 . TEXT/gie;
    return $text;
}

# A word without what an address in it has before its last @ (S3cr/et@1 is a password somebody has):
# redis://app:secret@host, and app:secret@host as many clients are given it. ann@x.example has no password and stays.
sub _address ($word) {
    my $at = rindex($word, '@');
    return $word if $at < 0;
    my $before = substr($word, 0, $at);
    my $scheme = index($before, '://');
    return substr($before, 0, $scheme + 3) . TEXT . substr($word, $at) if $scheme >= 0;
    # The first colon with something behind it; not those of {"id":7,"to":"ann@x.example"}
    return $word unless $before =~ /(?<!"):(?=.)/s;
    my $user = substr($before, 0, $-[0]) =~ /\A(.*["'`(<\[{=,;])/s ? $1 : '';
    return $user . TEXT . substr($word, $at);
}

# The values of the settings whose names say that they are secret, from .env files and the environment, as they are and as
# an address has them; the longest first. (Not one of less than 4 characters: it is in every text.)
# As a pattern, for whoever masks many texts at once; undef when there are none
sub settings ($class) {
    my %seen;
    for my $pair ((map { [ $_, Lyn::Env->loaded($_) ] } @{ Lyn::Env->loaded_keys }), (map { [ $_, $ENV{$_} ] } keys %ENV)) {
        my ($name, $value) = @$pair;
        next unless defined($value) && length($value) >= 4 && $class->is_secret_name($name);
        next if $value =~ m{\A/} && -d $value;    # (a folder's path isn't secret, and the app's own is in many messages)
        my $text = Lyn::Text->chars($value);
        my $sent = Lyn::Text->bytes($text) =~ s/([^A-Za-z0-9._~-])/sprintf '%%%02X', ord $1/ger;
        $seen{$_} = 1 for $text, $sent;
    }
    my $any = join '|', map { quotemeta } sort { length($b) <=> length($a) || $a cmp $b } keys %seen;
    return length $any ? qr/$any/ : undef;
}

1;
