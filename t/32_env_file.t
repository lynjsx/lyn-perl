use v5.34;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use Lyn::Env;

# What a .env file says, however it was saved: a line that isn't understood would run a production app as in development.
my $dir = tempdir(CLEANUP => 1);

sub load_text {
    my ($bytes) = @_;
    open my $fh, '>:raw', "$dir/.env" or die $!;
    print {$fh} $bytes;
    close $fh or die $!;
    return Lyn::Env->load("$dir/.env", overwrite => 1);
}

for my $line ('APP_ENV=production', 'APP_ENV="production"', "APP_ENV='production'", 'APP_ENV=production # live',
    'APP_ENV="production" # live', "APP_ENV='production'\t# it's \"live\"", 'APP_ENV = "production"#live', 'export APP_ENV="production" # live',
    "\xef\xbb\xbfAPP_ENV=production", "\xef\xbb\xbfAPP_ENV=\"production\" # live\r") {
    local %ENV = %ENV;
    delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
    my $read = load_text("$line\nNEXT_ONE=1\n");
    is_deeply($read, { APP_ENV => 'production', NEXT_ONE => 1 }, $line =~ s/[^ -~]+/?/gr);
    ok(Lyn::Env->is_production, '... is production');
}

{
    local %ENV = %ENV;
    my $read = load_text(<<'ENV');
A="a # b" # why
B=a#b
C="say \"hi\" # there" # why
D='x # y'
E=
F="one\ntwo"
G="a" b
H="a "b" c"
I="#1"
ENV
    is_deeply($read, { A => 'a # b', B => 'a#b', C => 'say "hi" # there', D => 'x # y', E => '', F => "one\ntwo", G => '"a" b', H => 'a "b" c', I => '#1' },
        'values keep what belongs to them');
}

is_deeply(Lyn::Env->load("$dir/none"), {}, 'a file that is not there says nothing');
Lyn::Env->reset_loaded;
done_testing;
