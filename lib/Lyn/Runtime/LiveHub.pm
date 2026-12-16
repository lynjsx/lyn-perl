package Lyn::Runtime::LiveHub;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);

our $GLOBAL;

use constant GRANT_PURPOSE => 'lyn.live';
use constant GRANT_TTL     => 12 * 3600;

sub global ($class) {
    $GLOBAL //= $class->new;
    return $GLOBAL;
}

# Drops the process-wide hub (its events, cursor, allow-list and authorizers), so one test suite, tenant or
# app in the same process never sees another's events.
sub reset ($class) {
    $GLOBAL = undef;
    return 1;
}

# Channel access model (first match wins):
#   1. `authorize($pattern, $cb)` — a per-user callback decides for matching channels
#   2. a signed grant minted during SSR for the exact channels a rendered island subscribed to
#   3. `allow(@channels)` — public channels anyone may follow
#   4. `allow_all(1)` — opt-in escape hatch (development / fully public data only)
# Anything else is denied.
sub new ($class, %opts) {
    return bless {
        cursor      => 0,
        max_events  => $opts{max_events} // 500,
        events      => [],
        allowed     => {},
        authorizers => [],
        allow_all   => $opts{allow_all} ? 1 : 0,
        subscribers => {},
    }, $class;
}

sub allow ($self, @channels) {
    for my $ch (@channels) {
        $self->{allowed}{$ch} = 1;
    }
    return $self;
}

sub allow_all ($self, $on = 1) {
    $self->{allow_all} = $on ? 1 : 0;
    return $self;
}

# authorize('project:*', sub ($user, $channel, $req) { ... }) — `*` matches the rest of the channel name.
sub authorize ($self, $pattern, $cb) {
    die 'LiveHub->authorize requires a code ref' unless ref($cb) eq 'CODE';
    my $rx = quotemeta("$pattern");
    $rx =~ s/\\\*/.*/g;
    push @{ $self->{authorizers} }, { pattern => "$pattern", rx => qr/\A$rx\z/s, cb => $cb };
    return $self;
}

sub _matches_allowed ($self, $channel) {
    return 1 if $self->{allowed}{$channel};
    # Prefix match for parameterized channels like `project:42` when `project:*` or `project` is allowed
    if ($channel =~ /\A([^:]+):/) {
        return 1 if $self->{allowed}{$1} || $self->{allowed}{"$1:*"};
    }
    return 0;
}

# Public (no user context) check: explicit allow-list or allow_all.
sub is_allowed ($self, $channel) {
    return 1 if $self->{allow_all};
    return $self->_matches_allowed($channel);
}

# Full check for a subscription request. `%ctx`: user, request, granted => { channel => 1 }.
sub can_subscribe ($self, $channel, %ctx) {
    return 0 unless defined($channel) && length($channel) && length($channel) <= 200;
    for my $a (@{ $self->{authorizers} }) {
        next unless $channel =~ $a->{rx};
        my $ok = eval { $a->{cb}->($ctx{user}, $channel, $ctx{request}) };
        return $ok ? 1 : 0;
    }
    return 1 if $ctx{granted} && $ctx{granted}{$channel};
    return $self->is_allowed($channel);
}

# Signs the channel list an SSR-rendered island subscribes to; the browser sends it back when polling.
sub sign_grant ($class_or_self, $channels) {
    require Lyn::Auth;
    my @ch = sort grep { length($_) } map { defined($_) ? "$_" : '' } @{ $channels // [] };
    return undef unless @ch;
    return Lyn::Auth->sign_value(GRANT_PURPOSE, \@ch, ttl => GRANT_TTL);
}

sub verify_grants ($class_or_self, @tokens) {
    require Lyn::Auth;
    my %ok;
    for my $t (@tokens) {
        my $v = Lyn::Auth->verify_value(GRANT_PURPOSE, $t);
        next unless ref($v) eq 'ARRAY';
        $ok{$_} = 1 for grep { defined($_) && !ref($_) } @$v;
    }
    return \%ok;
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

# Events after `$after_cursor` on the given channels. An empty channel list matches nothing: callers must
# name (and be authorized for) every channel they read.
sub since ($self, $after_cursor, $channels = []) {
    my %want = map { $_ => 1 } @{ $channels // [] };
    return [] unless %want;
    my @matched;
    for my $ev (@{ $self->{events} }) {
        next if $ev->{id} <= ($after_cursor // 0);
        next unless $want{ $ev->{channel} };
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
