package Lyn::Runtime::LiveHub;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::HiRes qw(time);
use Digest::SHA qw(sha1_hex);
use Lyn::Json;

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
# `%for`: user => who it was rendered for (undef for a guest), page => the page component it was rendered on. Such a
# grant counts only for that user, and while they may still open that page.
sub sign_grant ($class_or_self, $channels, %for) {
    require Lyn::Auth;
    my @ch = sort grep { length($_) } map { defined($_) ? "$_" : '' } @{ $channels // [] };
    return undef unless @ch;
    my %bound = (
        (defined($for{user}) ? (user => _user_key($for{user})) : ()),
        (defined($for{page}) ? (page => "$for{page}")          : ()),
    );
    return Lyn::Auth->sign_value(GRANT_PURPOSE, (%bound ? { channels => \@ch, %bound } : \@ch), ttl => GRANT_TTL);
}

# The channels the tokens grant. `%for`: user => the one asking now, page_allowed => sub ($page) { ... }, whether
# they may open that page, stale => a hash that gets the channels of grants which no longer count for them.
sub verify_grants ($class_or_self, $tokens, %for) {
    require Lyn::Auth;
    my %ok;
    for my $t (@$tokens) {
        my $v = Lyn::Auth->verify_value(GRANT_PURPOSE, $t);
        $v = { channels => $v } if ref($v) eq 'ARRAY';
        next unless ref($v) eq 'HASH' && ref($v->{channels}) eq 'ARRAY';
        my $valid = (!defined($v->{user}) || (defined($for{user}) && _user_key($for{user}) eq $v->{user}))
            && (!defined($v->{page}) || ($for{page_allowed} && $for{page_allowed}->($v->{page})));
        my $to = $valid ? \%ok : $for{stale} // next;
        $to->{$_} = 1 for grep { defined($_) && !ref($_) } @{ $v->{channels} };
    }
    return \%ok;
}

# What tells users apart. One without an id is just "somebody signed in".
sub _user_key ($user) {
    require Scalar::Util;
    return "u:$user" unless ref $user;
    for my $col (Lyn::Auth->id_column, qw(id email)) {
        my $v = Scalar::Util::blessed($user) && $user->can($col) ? eval { $user->$col }
              : (Scalar::Util::reftype($user) // '') eq 'HASH'   ? $user->{$col} : undef;
        return "$col:$v" if defined($v) && !ref($v) && length($v);
    }
    return 'any';
}

# Several processes (a `lynp queue:work` worker, `lynp schedule:run`, Starman workers) share their events through a
# directory: each event is a line of `events.log`, numbered under a lock, and every hub reads the lines it hasn't seen
# before it answers. Without it, the events stay in the process that published them.
sub use_directory ($self, $dir, %opts) {
    require File::Path;
    File::Path::make_path($dir, { mode => 0700 }) unless -d $dir;
    die "LiveHub->use_directory: $dir is not a directory\n" unless -d $dir;
    $self->{dir}       = $dir;
    $self->{log_max}   = $opts{max_bytes} // 1_048_576;    # (then the log keeps its last max_events events)
    $self->{log_pos}   = 0;
    $self->{log_ino}   = undef;
    $self->{events}    = [];
    $self->{cursor}    = 0;
    $self->_sync;
    return $self;
}

sub directory ($self) { $self->{dir} }

my $JSON_LINE;
sub _json_line () { $JSON_LINE //= Lyn::Json->encoder->utf8(1)->canonical(1)->allow_blessed(1) }

sub _with_lock ($self, $cb) {
    require Fcntl;
    my $path = "$self->{dir}/events.lock";
    sysopen(my $lock, $path, Fcntl::O_RDWR() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600) or die "LiveHub lock failed: $!\n";
    flock($lock, Fcntl::LOCK_EX()) or die "LiveHub lock failed: $!\n";
    my @r = $cb->();
    close $lock;
    return wantarray ? @r : $r[0];
}

# The number of the next event: one more than the last, and never below the clock (in milliseconds). A page that has seen
# number 40 asks for what comes after 40, so counting from 1 again after a restart, or with a new folder, would keep every
# change from the pages that are open.
sub _next_id ($self, $last = 0) {
    my $next = 1 + ($last > $self->{cursor} ? $last : $self->{cursor});
    my $now  = int(time() * 1000);
    return $next > $now ? $next : $now;
}

# Reads the events other processes (and this one) appended since the last read
sub _sync ($self) {
    return unless defined $self->{dir};
    my $path = "$self->{dir}/events.log";
    open(my $fh, '<:raw', $path) or return;
    my @st = stat($fh);
    if (!defined($self->{log_ino}) || $self->{log_ino} != $st[1] || $st[7] < $self->{log_pos}) {
        $self->{log_ino} = $st[1];    # (a new or rotated log: read it again, keeping only the events not yet seen)
        $self->{log_pos} = 0;
    }
    return if $st[7] == $self->{log_pos};
    seek($fh, $self->{log_pos}, 0);
    while (defined(my $line = <$fh>)) {
        last unless $line =~ /\n\z/;    # (a line being written)
        $self->{log_pos} += length($line);
        my $ev = eval { Lyn::Json->decode_request($line, 512) };
        next unless ref($ev) eq 'HASH' && defined($ev->{id}) && $ev->{id} > $self->{cursor};
        push @{ $self->{events} }, $ev;
        $self->{cursor} = $ev->{id};
    }
    close $fh;
    $self->_trim;
    return;
}

sub _trim ($self) {
    if (@{ $self->{events} } > $self->{max_events}) {
        splice(@{ $self->{events} }, 0, @{ $self->{events} } - $self->{max_events});
    }
}

sub _append ($self, $channel, $payload) {
    return $self->_with_lock(sub {
        my $path = "$self->{dir}/events.log";
        # (the log counts as well: events.seq can be lost or damaged)
        $self->_sync;
        my $last = 0;
        if (open(my $seq, '<', "$self->{dir}/events.seq")) { $last = int($1) if (<$seq> // '') =~ /\A([0-9]{1,15})\s*\z/; close $seq; }
        my $ev = { id => $self->_next_id($last), channel => "$channel", payload => $payload, ts => int(time() * 1000) };
        my $line = _json_line()->encode($ev) . "\n";
        if (-e $path && -s _ > $self->{log_max}) {    # rotate: keep the last events
            my $tmp = "$path.tmp$$";
            open(my $out, '>:raw', $tmp) or die "LiveHub log failed: $!\n";
            chmod 0600, $tmp;
            print $out _json_line()->encode($_) . "\n" for @{ $self->{events} };
            close $out;
            rename($tmp, $path) or die "LiveHub log failed: $!\n";
        }
        require Fcntl;
        sysopen(my $fh, $path, Fcntl::O_WRONLY() | Fcntl::O_APPEND() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600)
            or die "LiveHub log failed: $!\n";
        binmode($fh, ':raw');
        print $fh $line;
        close $fh;
        open(my $seq, '>', "$self->{dir}/events.seq.tmp$$") or die "LiveHub log failed: $!\n";
        print $seq $ev->{id};
        close $seq;
        rename("$self->{dir}/events.seq.tmp$$", "$self->{dir}/events.seq") or die "LiveHub log failed: $!\n";
        $self->_sync;
        return $ev;
    });
}

sub notify ($self, $channel, $payload = undef) {
    return $self->_append($channel, $payload) if defined $self->{dir};
    $self->{cursor} = $self->_next_id;
    my $ev = {
        id      => $self->{cursor},
        channel => "$channel",
        payload => $payload,
        ts      => int(time() * 1000),
    };
    push @{ $self->{events} }, $ev;
    $self->_trim;
    return $ev;
}

# The names and patterns the app gave with allow() and authorize(), by name. (A page may follow any other channel too: it
# gets a grant for those its own components use.)
sub channel_names ($self) {
    my %names = map { $_ => 1 } keys %{ $self->{allowed} }, map { $_->{pattern} } @{ $self->{authorizers} };
    return [ sort keys %names ];
}

# The events kept, newest first
sub kept ($self) { $self->_sync; return [ reverse @{ $self->{events} } ] }

sub cursor ($self) {
    $self->_sync if defined $self->{dir};
    return $self->{cursor};
}

# Events after `$after_cursor` on the given channels. An empty channel list matches nothing: callers must
# name (and be authorized for) every channel they read.
sub since ($self, $after_cursor, $channels = []) {
    $self->_sync;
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

# What a page that has seen the events up to $after_cursor needs, in one step: the number of the newest event, and the events
# since then on its channels. When some of those may be gone (another process gave that number, or more came than are kept),
# it is told once that every channel has changed: an event without a payload, for which the page reads its value again.
sub news ($self, $after_cursor, $channels = []) {
    $self->_sync;
    my ($kept, $cursor) = @$self{qw(events cursor)};
    my %want = map { $_ => 1 } @{ $channels // [] };
    my @news = grep { $_->{id} > $after_cursor && $want{ $_->{channel} } } @$kept;
    if ($after_cursor > 0 && @$kept && $after_cursor < $kept->[0]{id} - 1) {
        delete @want{ map { $_->{channel} } @news };
        unshift @news, map { +{ id => $after_cursor + 1, channel => $_, payload => undef, ts => int(time() * 1000) } } sort keys %want;
    }
    return ($cursor, \@news);
}

sub etag_for ($self, $channels = []) {
    $self->_sync;
    my $key = join(',', sort @$channels) . ':' . $self->{cursor};
    return '"' . substr(sha1_hex($key), 0, 16) . '"';
}

sub stats ($self) {
    $self->_sync;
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
