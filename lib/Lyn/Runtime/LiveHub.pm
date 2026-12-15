package Lyn::Runtime::LiveHub;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);

our $GLOBAL;

sub global ($class) {
    $GLOBAL //= $class->new;
    return $GLOBAL;
}

sub new ($class, %opts) {
    return bless {
        cursor      => 0,
        max_events  => $opts{max_events} // 500,
        events      => [],
        allowed     => {},
        allow_all   => defined($opts{allow_all}) ? $opts{allow_all} : 1,
        subscribers => {},
    }, $class;
}

sub allow ($self, @channels) {
    $self->{allow_all} = 0;
    for my $ch (@channels) {
        $self->{allowed}{$ch} = 1;
    }
    return $self;
}

sub is_allowed ($self, $channel) {
    return 1 if $self->{allow_all};
    return 1 if $self->{allowed}{$channel};
    # Prefix match for parameterized channels like `project:42` when `project:*` or `project` is allowed
    if ($channel =~ /\A([^:]+):/) {
        return 1 if $self->{allowed}{$1} || $self->{allowed}{"$1:*"};
    }
    return 0;
}

sub notify ($self, $channel, $payload = undef) {
    $self->{cursor}++;
    my $ev = {
        id      => $self->{cursor},
        channel => "$channel",
        payload => $payload,
        ts      => int(time() * 1000),
    };
    push @{ $self->{events} }, $ev;
    if (@{ $self->{events} } > $self->{max_events}) {
        splice(@{ $self->{events} }, 0, @{ $self->{events} } - $self->{max_events});
    }
    return $ev;
}

sub cursor ($self) { $self->{cursor} }

sub since ($self, $after_cursor, $channels = []) {
    my %want = map { $_ => 1 } @$channels;
    my @matched;
    for my $ev (@{ $self->{events} }) {
        next if $ev->{id} <= ($after_cursor // 0);
        next if %want && !$want{ $ev->{channel} };
        push @matched, $ev;
    }
    return \@matched;
}

sub etag_for ($self, $channels = []) {
    my $key = join(',', sort @$channels) . ':' . $self->{cursor};
    return '"' . substr(sha1_hex($key), 0, 16) . '"';
}

sub stats ($self) {
    my %by_ch;
    for my $ev (@{ $self->{events} }) {
        $by_ch{ $ev->{channel} }++;
    }
    my @ev = @{ $self->{events} };
    my $start = @ev > 15 ? @ev - 15 : 0;
    my @recent = @ev ? reverse(@ev[$start .. $#ev]) : ();
    return {
        cursor          => $self->{cursor},
        buffered_events => scalar(@ev),
        channels        => [ sort keys %by_ch ],
        recent          => \@recent,
    };
}

1;
