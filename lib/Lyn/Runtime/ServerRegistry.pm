package Lyn::Runtime::ServerRegistry;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Scalar::Util qw(blessed reftype);
use Lyn::Cache;
use Lyn::Errors;
use Lyn::Http::Request;
require Lyn::Auth;

use constant {
    MAX_RATE_KEYS  => 50_000,   # hard cap on tracked (fn, ip) buckets
    SWEEP_INTERVAL => 60,       # seconds between stale-bucket sweeps
};

sub new ($class) {
    return bless {
        fns         => {},
        rate_counts => {},
        last_sweep  => time(),
        auth_check  => undef,
    }, $class;
}

sub set_auth_check ($self, $cb) {
    $self->{auth_check} = $cb;
    return $self;
}

# Subs whose names start with `_` are private helpers and are never callable over RPC.
sub is_private_name ($class_or_self, $name) {
    return (!defined($name) || !length($name) || $name =~ /\A_/) ? 1 : 0;
}

sub register ($self, $name, $code, %meta) {
    return $self if $self->is_private_name($name);
    $self->{fns}{$name} = {
        name        => $name,
        code        => $code,
        file        => $meta{file}        // '<unknown>',
        line        => $meta{line}        // 1,
        params      => $meta{params}      // [],
        auth        => $meta{auth},
        permissions => $meta{permissions} // [],
        admin       => $meta{admin},
        doc         => $meta{doc}         // '',
        rate_limit  => $meta{rate_limit},
        has_signature => $meta{has_signature} ? 1 : 0,
        callers     => [ @{ $meta{callers} // [] } ],
        param_types => $meta{param_types},
        middleware  => $meta{middleware} // [],
    };
    return $self;
}

# The files whose browser code calls a function: it is reachable at /_lyn/rpc only then (see invoke)
sub add_callers ($self, $name, @files) {
    my $fn = $self->{fns}{$name} or return $self;
    my %have = map { $_ => 1 } @{ $fn->{callers} };
    push @{ $fn->{callers} }, grep { !$have{$_}++ } @files;
    @{ $fn->{callers} } = sort @{ $fn->{callers} };
    return $self;
}

sub has ($self, $name)       { exists $self->{fns}{$name} ? 1 : 0 }
sub get ($self, $name)       { $self->{fns}{$name} }
sub all ($self)              { [ sort { $a->{name} cmp $b->{name} } values %{ $self->{fns} } ] }
sub is_callable ($self, $fn) { @{ $fn->{callers} // [] } ? 1 : 0 }
# The functions a browser may call: those some browser code calls
sub callable ($self)         { [ grep { $self->is_callable($_) } @{ $self->all } ] }

# Default ability check when no `set_auth_check` callback is installed. Fails closed: a named ability must
# be granted explicitly by the user record (`role`, `roles`, `abilities`, `permissions`, or `->has_ability`).
sub _user_has_ability ($user, $ability) {
    return 0 unless defined $user;
    if (blessed($user) && $user->can('has_ability')) {
        return $user->has_ability($ability) ? 1 : 0;
    }
    return 0 unless (reftype($user) // '') eq 'HASH';
    return 1 if defined($user->{role}) && !ref($user->{role}) && $user->{role} eq $ability;
    for my $k (qw(roles abilities permissions)) {
        my $list = $user->{$k};
        next unless ref($list) eq 'ARRAY';
        return 1 if grep { defined($_) && !ref($_) && $_ eq $ability } @$list;
    }
    return 0;
}

# Shared guard for RPCs, HTTP endpoints and pages. `$auth` is the parsed `auth(...)` annotation
# (`{ ability => 'admin' }` or `{ ability => undef }`). Dies with a Lyn::HttpError (401/403) on failure.
sub authorize ($self, $auth, $user, $req = undef) {
    return 1 unless defined $auth;
    my $ability = ref($auth) eq 'HASH' ? $auth->{ability} : undef;
    $ability = undef if defined($ability) && ($ability eq '' || $ability eq 'authenticated');

    if (ref($self->{auth_check}) eq 'CODE') {
        my $ok = $self->{auth_check}->($user, $ability, $req);
        die Lyn::HttpError->new(defined($user) ? 'Forbidden' : 'Authentication required', status => defined($user) ? 403 : 401)
            unless $ok;
        return 1;
    }
    die Lyn::HttpError->new('Authentication required', status => 401) unless defined $user;
    if (defined $ability) {
        die Lyn::HttpError->new('Forbidden', status => 403) unless Lyn::Auth->allows($ability, $user);
    }
    return 1;
}

sub authorize_permissions ($self, $perms, $user) {
    return 1 unless ref($perms) eq 'ARRAY' && @$perms;
    require Lyn::Permissions;
    for my $p (@$perms) {
        next unless ref($p) eq 'HASH';
        next if exists($p->{enforce}) && !$p->{enforce};
        my $key = $p->{key} // '';
        next unless length($key);
        my $effective_user = defined($user) ? $user : Lyn::Auth->user;
        die Lyn::HttpError->new('Authentication required', status => 401)
            unless defined($effective_user) || Lyn::Permissions->has_override;
        die Lyn::HttpError->new('Forbidden', status => 403)
            unless Lyn::Permissions::allowed($key, $effective_user);
    }
    return 1;
}

# The `ability` of an admin(...) annotation holds wherever the function can be called, not only in the console
sub authorize_admin_item ($self, $admin, $user, $waived = undef) {
    return 1 unless ref($admin) eq 'HASH' && defined($admin->{ability}) && !ref($admin->{ability}) && length($admin->{ability});
    return 1 if Lyn::Auth->allows($admin->{ability}, $user) || ($waived && $waived->($admin->{ability}));
    die Lyn::HttpError->new(defined($user) ? 'Forbidden' : 'Authentication required', status => defined($user) ? 403 : 401);
}

# Sliding-window limiter keyed by (name, client ip). Dies with 429 when the window is full.
sub throttle ($self, $name, $rate, $ip = undef) {
    return 1 unless defined $rate;
    my $max = $rate->{max} // 60;
    my $per = $rate->{per} // 60;
    my $now = time();
    $self->_sweep($now);
    my $who = Lyn::Http::Request::rate_key($ip);
    my $key = "$name|$who";
    my $bucket = $self->{rate_counts}{$key};
    if (!$bucket) {
        # Under a key flood, refuse new buckets rather than growing without bound
        die Lyn::RateLimitError->new("Rate limit exceeded for $name()", $per)
            if keys(%{ $self->{rate_counts} }) >= MAX_RATE_KEYS;
        $bucket = $self->{rate_counts}{$key} = [];
    }
    @$bucket = grep { $_ > $now - $per } @$bucket;
    if (@$bucket >= $max) {
        die Lyn::RateLimitError->new("Rate limit exceeded for $name()", $per);
    }
    push @$bucket, $now;
    # Several processes: each has the window above to itself, the shared store counts what they let through together
    die Lyn::RateLimitError->new("Rate limit exceeded for $name()", $per)
        if (Lyn::Cache->within_limit("rate:$key", $max, $per) // 1) == 0;
    return 1;
}

sub _sweep ($self, $now) {
    return if $now - $self->{last_sweep} < SWEEP_INTERVAL;
    $self->{last_sweep} = $now;
    my $rc = $self->{rate_counts};
    for my $k (keys %$rc) {
        my $b = $rc->{$k};
        # Buckets are trimmed lazily on use; drop ones idle for longer than any sane window (1 day)
        delete $rc->{$k} if !@$b || $b->[-1] < $now - 86_400;
    }
    return;
}

# A call over /_lyn/rpc. Only a function that some browser code calls answers; any other is for the app's own code (and
# for signed calls between the app's services: `service => 1`), and is as unknown as a name no file has.
sub invoke ($self, $name, $args = [], %ctx) {
    my $fn = $self->is_private_name($name) ? undef : $self->{fns}{ "$name" };
    undef $fn if $fn && !$ctx{service} && !$self->is_callable($fn);
    die Lyn::HttpError->new('Unknown server function: ' . (defined($name) ? "$name" : ''), status => 404)
        unless $fn;

    $self->authorize($fn->{auth}, $ctx{user}, $ctx{request});
    $self->authorize_permissions($fn->{permissions}, $ctx{user});
    $self->authorize_admin_item($fn->{admin}, $ctx{user}, $ctx{admin_waived});
    $self->throttle("$name", $fn->{rate_limit}, $ctx{client_ip});

    die Lyn::HttpError->new('RPC args must be an array', status => 400)
        if defined($args) && ref($args) ne 'ARRAY';
    my @call_args = ref($args) eq 'ARRAY' ? @$args : ();
    # Arguments are positional and match the sub's signature: extra or missing ones are a client error (400),
    # never passed through to code that did not declare them
    if ($fn->{has_signature}) {
        my @p = @{ $fn->{params} // [] };
        my $slurpy   = grep { ($_->{sigil} // '$') ne '$' } @p;
        my $required = grep { ($_->{sigil} // '$') eq '$' && !$_->{optional} } @p;
        die Lyn::HttpError->new("Too many arguments for $name()", status => 400)
            if !$slurpy && @call_args > @p;
        die Lyn::HttpError->new("Missing arguments for $name()", status => 400)
            if @call_args < $required;
    }
    # params(id => 'int', ...): each typed argument as its type, or a 400
    if (my $types = $fn->{param_types}) {
        my @p = @{ $fn->{params} // [] };
        for my $i (0 .. $#call_args) {
            my $t = $types->{ ($p[$i] // {})->{name} // '' } or next;
            my ($ok, $v) = Lyn::Runtime::ServerRegistry->coerce($t, $call_args[$i]);
            die Lyn::HttpError->new("Argument $p[$i]{name} of $name() must be " . _type_name($t), status => 400) unless $ok;
            $call_args[$i] = $v;
        }
    }
    my $code = $fn->{code};
    my $mw = $fn->{middleware} // [];
    return $code->(@call_args) unless @$mw && $ctx{middleware};
    return $ctx{middleware}->($mw, sub { $code->(@call_args) });
}

my %TYPE_NAME = (int => 'an integer', num => 'a number', bool => 'true or false', str => 'text');
sub _type_name ($t) { $TYPE_NAME{$t} // $t }

# (ok, value) of $v as a params() type: int, num, bool, str. undef stays undef (a default or a missing argument).
sub coerce ($class, $type, $v) {
    return (1, undef) unless defined $v;
    return (0, undef) if ref($v) && !(ref($v) eq 'JSON::PP::Boolean' && $type eq 'bool');
    if ($type eq 'int') {
        return "$v" =~ /\A[+-]?\d{1,18}\z/ ? (1, 0 + $v) : (0, undef);
    }
    if ($type eq 'num') {
        return "$v" =~ /\A[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?\z/ ? (1, 0 + $v) : (0, undef);
    }
    if ($type eq 'bool') {
        return (1, $v ? 1 : 0) if ref($v);
        my $s = lc("$v");
        return $s =~ /\A(?:1|true|yes|on)\z/ ? (1, 1) : $s =~ /\A(?:0|false|no|off|)\z/ ? (1, 0) : (0, undef);
    }
    return (1, "$v");
}

1;
