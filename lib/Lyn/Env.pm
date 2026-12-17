package Lyn::Env;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub load ($class, $path = '.env', %opts) {
    my $overwrite = $opts{overwrite} ? 1 : 0;
    return {} unless defined($path) && -f $path;

    open my $fh, '<:encoding(UTF-8)', $path or return {};
    my %loaded;
    while (my $raw = <$fh>) {
        $raw =~ s/^\s+|\s+$//g;
        next if $raw eq '' || $raw =~ /\A#/;
        $raw =~ s/\Aexport\s+//;
        next unless index($raw, '=') >= 0;

        my ($k, $v) = split(/=/, $raw, 2);
        $k =~ s/^\s+|\s+$//g;
        next unless length($k);

        $v =~ s/^\s+|\s+$//g;
        if ($v =~ /\A"(.*)"\z/s) {
            $v = $1;
            $v =~ s/\\n/\n/g;
            $v =~ s/\\r/\r/g;
            $v =~ s/\\t/\t/g;
            $v =~ s/\\"/"/g;
        } elsif ($v =~ /\A'(.*)'\z/s) {
            $v = $1;
        } else {
            $v =~ s/\s+#.*\z//;
            $v =~ s/\s+\z//;
        }

        $loaded{$k} = $v;
        $ENV{$k} = $v if $overwrite || !exists $ENV{$k};
    }
    close $fh;
    return \%loaded;
}

sub get ($class, $key, $default = undef) {
    my $val = $ENV{$key};
    return (defined($val) && $val ne '') ? $val : $default;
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
sub is_production ($class = __PACKAGE__) {
    for my $val (@ENV{qw(LYN_ENV APP_ENV)}) {
        next unless defined($val) && length($val);
        return $val =~ /\A\s*prod(?:uction)?\s*\z/i ? 1 : 0;
    }
    my $plack = lc($ENV{PLACK_ENV} // '');
    return 1 if $plack eq 'deployment' || $plack eq 'production';
    return 1 if lc($ENV{MOJO_MODE} // '') eq 'production';
    return 0;
}

sub require_key ($class, $key) {
    my $val = $class->get($key);
    die "Required environment variable $key is missing" unless defined $val;
    return $val;
}

1;
