package Lyn::Auth;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Digest::SHA qw(sha256 hmac_sha256 hmac_sha256_hex);
use Time::HiRes ();
use Scalar::Util qw(blessed reftype);
require Lyn::Http::Response;
use MIME::Base64 qw(encode_base64url decode_base64url);
use JSON::PP ();
use Lyn::Env;

my $JSON = JSON::PP->new->utf8(1)->allow_nonref(1);
our $SECRET;
my $DEV_SECRET;          # random, generated on first use in development (never a known constant)
my $DEV_SECRET_FILE;     # per-project file that keeps it across restarts (set by Lyn::Http::App)
my $WARNED_DEV_SECRET = 0;

my %CONFIG = (
    table           => 'users',
    id_column       => 'id',
    password_column => 'password',
    login_redirect  => '/login',
);
my %GATES;
my $USER_RESOLVER;
my $ACCOUNTS_RESOLVER;
# The account login() signed in. Lyn::Http::App localises both around each request: one process serves many
# visitors, and the next one must not be handled as the last one who signed in.
our $CURRENT_USER;
our $HAS_CURRENT_USER = 0;

use constant {
    DEFAULT_ITERATIONS => 600_000,  # OWASP 2023 recommendation for PBKDF2-HMAC-SHA256
    MIN_ITERATIONS     => 1_000,
    MAX_ITERATIONS     => 10_000_000,
    MIN_SECRET_BYTES   => 32,
};

# The app secret signs sessions, live grants and CSRF state. Production refuses to run without a real one:
# a guessable fallback would let anyone forge `{ id => 1, role => 'admin' }` sessions.
sub secret ($class, $val = undef) {
    $SECRET = $val if defined $val;
    my $s = $SECRET // $ENV{LYN_APP_SECRET};
    $s = undef if defined($s) && !length($s);
    if (Lyn::Env->is_production) {
        die "Lyn::Auth: LYN_APP_SECRET (or Lyn::Auth->secret(...)) must be set in production\n" unless defined $s;
        die "Lyn::Auth: the app secret must be at least " . MIN_SECRET_BYTES . " bytes in production\n"
            if length($s) < MIN_SECRET_BYTES;
        return $s;
    }
    return $s if defined $s;
    $DEV_SECRET //= _load_dev_secret();
    warn "Lyn::Auth: no LYN_APP_SECRET set; using a random development secret\n" unless $WARNED_DEV_SECRET++;
    return $DEV_SECRET;
}

# Where the development secret is kept (mode 0600 in a 0700 directory). Without a file the secret is random
# per process, so sessions end when the process does.
sub use_dev_secret_file ($class, $path) {
    $DEV_SECRET_FILE = $path;
    $DEV_SECRET      = undef;
    return $path;
}
sub dev_secret_file ($class = __PACKAGE__) { $DEV_SECRET_FILE }

sub _load_dev_secret () {
    my $path = $DEV_SECRET_FILE;
    if (defined($path) && length($path)) {
        if (-f $path && open(my $fh, '<:raw', $path)) {
            my $v = <$fh> // '';
            close $fh;
            $v =~ s/\s+\z//;
            return $v if length($v) >= MIN_SECRET_BYTES;
        }
        my $fresh = unpack('H*', _random_bytes(32));
        require File::Basename;
        require File::Path;
        require Fcntl;
        my $dir = File::Basename::dirname($path);
        eval { File::Path::make_path($dir, { mode => 0700 }) } unless -d $dir;
        my $tmp = "$path.$$." . unpack('H*', _random_bytes(8));
        if (sysopen(my $fh, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600)) {
            print $fh "$fresh\n";
            close $fh;
            rename($tmp, $path) or unlink($tmp);
            return $fresh;
        }
        return $fresh;
    }
    return unpack('H*', _random_bytes(32));
}

# Cryptographically secure bytes only: never fall back to rand().
sub _random_bytes ($n) {
    open my $fh, '<:raw', '/dev/urandom' or die "Lyn::Auth: cannot open /dev/urandom: $!";
    my $buf = '';
    while (length($buf) < $n) {
        my $got = sysread($fh, my $chunk, $n - length($buf));
        die "Lyn::Auth: reading /dev/urandom failed: " . ($! || 'EOF') unless $got;
        $buf .= $chunk;
    }
    close $fh;
    return $buf;
}

sub random_bytes ($class, $n = 32) { _random_bytes($n) }
sub random_token ($class, $n = 32) { encode_base64url(_random_bytes($n)) }

# Pure-Perl RFC 2898 PBKDF2-HMAC-SHA256 (zero CPAN deps!)
sub _pbkdf2_sha256 ($password, $salt, $iterations = DEFAULT_ITERATIONS) {
    utf8::encode($password) if $password =~ /[^\x00-\xff]/;    # Digest::SHA takes bytes only
    # HMAC hashes a key longer than its 64-byte block first. Done once here (the result is the same by
    # definition) rather than in every iteration, where a 1 MB password would mean hashing 600 GB.
    $password = sha256($password) if length($password) > 64;
    my $u   = hmac_sha256($salt . pack('N', 1), $password);
    my $out = $u;
    for (my $i = 1; $i < $iterations; $i++) {
        $u = hmac_sha256($u, $password);
        $out ^.= $u;
    }
    return unpack('H*', $out);
}

sub hash_password ($class, $password, %opts) {
    my $iters = int($opts{iterations} // DEFAULT_ITERATIONS);
    die "Lyn::Auth: iterations must be between " . MIN_ITERATIONS . " and " . MAX_ITERATIONS . "\n"
        if $iters < MIN_ITERATIONS || $iters > MAX_ITERATIONS;
    my $salt  = unpack('H*', _random_bytes(16));
    my $dk    = _pbkdf2_sha256("$password", $salt, $iters);
    return "pbkdf2\$$iters\$$salt\$$dk";
}

sub _parse_hash ($stored) {
    my @parts = split(/\$/, $stored // '', -1);
    return undef unless @parts == 4 && $parts[0] eq 'pbkdf2';
    return undef unless $parts[1] =~ /\A[0-9]{1,8}\z/ && $parts[2] =~ /\A[0-9a-f]{16,128}\z/ && $parts[3] =~ /\A[0-9a-f]{64}\z/;
    my $iters = int($parts[1]);
    return undef if $iters < MIN_ITERATIONS || $iters > MAX_ITERATIONS;
    return { iterations => $iters, salt => $parts[2], dk => $parts[3] };
}

# The iteration count stored in the hash is bounded, so a tampered or legacy row can neither skip the work
# (0 iterations) nor pin a CPU (10^9 iterations).
sub verify_password ($class, $password, $stored) {
    my $h = _parse_hash($stored) or return 0;
    my $dk = _pbkdf2_sha256("$password", $h->{salt}, $h->{iterations});
    return $class->secure_compare($dk, $h->{dk});
}

sub needs_rehash ($class, $stored, %opts) {
    my $want = int($opts{iterations} // DEFAULT_ITERATIONS);
    my $h = _parse_hash($stored) or return 1;
    return $h->{iterations} < $want ? 1 : 0;
}

# The signed-in user of the request being handled (a page render, an RPC call or a route), or undef.
# `$req->user` as set by session_middleware or your own middleware, or explicit login()/user_resolver.
sub user ($class = __PACKAGE__) {
    my $ctx = $INC{'Lyn/Runtime/ComponentContext.pm'} ? Lyn::Runtime::ComponentContext->current : undef;
    if ($ctx) {
        my $u = $ctx->user;
        return $u if defined $u;
        my $req = $ctx->request;
        my $ru  = ($req && ref($req) && $req->can('user')) ? $req->user : undef;
        return $ru if defined $ru;
    }
    return $CURRENT_USER if $HAS_CURRENT_USER;
    if (ref($USER_RESOLVER) eq 'CODE') {
        return $USER_RESOLVER->();
    }
    return undef;
}

sub check ($class = __PACKAGE__) {
    return defined($class->user) ? 1 : 0;
}

sub configure ($class, %opts) {
    $CONFIG{table}           = $opts{table}           if defined $opts{table};
    $CONFIG{id_column}       = $opts{id_column}       if defined $opts{id_column};
    $CONFIG{password_column} = $opts{password_column} if defined $opts{password_column};
    $CONFIG{login_redirect}  = $opts{login_redirect}  if defined $opts{login_redirect};
    if (exists $opts{user_resolver}) {
        $USER_RESOLVER = $opts{user_resolver};
    } elsif (exists $opts{current_user_resolver}) {
        $USER_RESOLVER = $opts{current_user_resolver};
    }
    $ACCOUNTS_RESOLVER = $opts{accounts_resolver} if exists $opts{accounts_resolver};
    $class->clear_cache;
    return 1;
}

sub table_name ($class = __PACKAGE__)      { $CONFIG{table} }
sub id_column ($class = __PACKAGE__)       { $CONFIG{id_column} }
sub password_column ($class = __PACKAGE__) { $CONFIG{password_column} }
sub login_redirect ($class = __PACKAGE__)  { $CONFIG{login_redirect} }

sub define_gate ($class, $ability, $cb) {
    $GATES{"$ability"} = $cb;
    return 1;
}

sub gates ($class = __PACKAGE__) { return { %GATES } }

sub login ($class, $user) {
    $CURRENT_USER     = $user;
    $HAS_CURRENT_USER = 1;
    $class->clear_cache;
    return $user;
}

sub logout ($class = __PACKAGE__) {
    $CURRENT_USER     = undef;
    $HAS_CURRENT_USER = 0;
    $class->clear_cache;
    return 1;
}

sub clear_cache ($class = __PACKAGE__) {
    if ($INC{'Lyn/Permissions.pm'}) {
        Lyn::Permissions->clear_cache;
    }
    return 1;
}

sub reset ($class = __PACKAGE__) {
    %CONFIG = (
        table           => 'users',
        id_column       => 'id',
        password_column => 'password',
        login_redirect  => '/login',
    );
    %GATES            = ();
    $USER_RESOLVER    = undef;
    $ACCOUNTS_RESOLVER = undef;
    $CURRENT_USER     = undef;
    $HAS_CURRENT_USER = 0;
    $class->clear_cache;
    return 1;
}

sub _legacy_has_ability ($user, $ability) {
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

sub allows {
    my ($first, @rest) = @_;
    my ($ability, $has_user, $user);
    if (defined($first) && !ref($first) && $first eq __PACKAGE__) {
        $ability  = shift @rest;
        $has_user = @rest > 0;
        $user     = $rest[0];
    } else {
        $ability  = $first;
        $has_user = @rest > 0;
        $user     = $rest[0];
    }
    return 0 unless defined($ability) && length("$ability");
    my $u = $has_user ? $user : __PACKAGE__->user;

    if (exists $GATES{"$ability"}) {
        return $GATES{"$ability"}->($u) ? 1 : 0;
    }

    if ($INC{'Lyn/Permissions.pm'} || eval { require Lyn::Permissions; 1 }) {
        return 1 if Lyn::Permissions::allowed("$ability", $u);
        return 0 if Lyn::Permissions->has_override;
    }

    return _legacy_has_ability($u, "$ability");
}

sub can {
    my ($first, @rest) = @_;
    if (defined($first) && !ref($first) && $first eq __PACKAGE__ && @rest == 1
        && defined($rest[0]) && !exists($GATES{ "$rest[0]" })) {
        my $method = UNIVERSAL::can($first, $rest[0]);
        return $method if $method && $rest[0] ne 'can';
    }
    return allows(@_);
}

# The accounts Studio and the dev Admin sign-in offer: what `accounts_resolver` returns, or the first rows of the
# users table. Password columns are always removed.
sub impersonatable_accounts ($class, $limit = 50) {
    if (ref($ACCOUNTS_RESOLVER) eq 'CODE') {
        my $list = $ACCOUNTS_RESOLVER->();
        my @rows = map { $class->_without_password($_) } grep { ref($_) eq 'HASH' } @{ ref($list) eq 'ARRAY' ? $list : [] };
        splice(@rows, int($limit)) if @rows > int($limit);
        return \@rows;
    }
    my $rows = $class->_ask_accounts(sub ($table) { $table->order_by($class->id_column, 'ASC')->limit(int($limit))->get });
    return [] unless ref($rows) eq 'ARRAY';
    return [ map { $class->_without_password($_) } grep { ref($_) eq 'HASH' } @$rows ];
}

# What $ask->($query) finds in the users table, or undef: there is none, or it can't answer that (no such column, a text
# where PostgreSQL wants a number). Dies when the database can't be read, which doesn't mean that nobody has an account.
sub _ask_accounts ($class, $ask) {
    require Lyn::Db;
    return undef unless Lyn::Db->has_connection && Lyn::Db->connection->find_table($class->table_name);
    my $found = eval { [ $ask->(Lyn::Db->table($class->table_name)) ] };
    return $found->[0] if $found;
    my $err = $@;
    die $err unless eval { Lyn::Db->table($class->table_name)->limit(1)->get; 1 };
    return undef;
}

sub _without_password ($class, $row) {
    my %copy = %$row;
    delete @copy{ $class->password_column, 'password', 'password_hash' };
    return \%copy;
}

# One account by id, or by email when no id is given (`id => 7`, `email => 'a@example.com'`), or undef. Dies when the
# database can't be read.
sub find_account ($class, %by) {
    my ($col, $val) = defined($by{id}) ? ($class->id_column, $by{id}) : ('email', $by{email});
    return undef if !defined($val) || ref($val) || !length($val) || length($val) > 255;
    if (ref($ACCOUNTS_RESOLVER) eq 'CODE') {
        my $want = defined($by{id}) ? "$val" : lc($val);
        for my $acc (@{ $class->impersonatable_accounts(1_000_000) }) {
            my $have = $acc->{$col} // '';
            return $acc if (defined($by{id}) ? "$have" : lc($have)) eq $want;
        }
        return undef;
    }
    my $row = $class->_ask_accounts(sub ($table) { $table->where($col, $val)->first });
    return ref($row) eq 'HASH' ? $class->_without_password($row) : undef;
}

# The user with this email and password (its row without the password), or undef. `by => 'username'` looks in another
# column, and `where => { active => 1 }` adds conditions. An unknown email costs as much time as a wrong password, so
# the answer doesn't tell which emails have an account. Put rate_limit(...) above the route that calls it.
sub attempt ($class, $login, $password, %opts) {
    return undef if !defined($login) || ref($login) || !length($login) || length($login) > 255;
    return undef if !defined($password) || ref($password);
    require Lyn::Db;
    my $q = Lyn::Db->table($class->table_name)->where($opts{by} // 'email', $login);
    $q->where($_, $opts{where}{$_}) for sort keys %{ $opts{where} // {} };
    my $row = $q->first;
    my $hash = ref($row) eq 'HASH' ? $row->{ $class->password_column } : undef;
    my $iters = $opts{iterations} // DEFAULT_ITERATIONS;
    my $known = defined _parse_hash($hash);
    my $ok = $class->verify_password($password, $known ? $hash : "pbkdf2\$$iters\$" . ('0' x 32) . '$' . ('0' x 64));
    return undef unless $ok && $known;
    if ($class->needs_rehash($hash, iterations => $iters)) {
        Lyn::Db->table($class->table_name)->where($class->id_column, $row->{ $class->id_column })
            ->update({ $class->password_column => $class->hash_password($password, iterations => $iters) });
    }
    return $class->_without_password($row);
}

# Signs $user in on this response: a new session holding its id (and the `keep` columns) in an HttpOnly cookie, which
# session_middleware reads on the next request.
sub sign_in ($class, $res, $user, %opts) {
    my $id = $user->{ $class->id_column } // die "Lyn::Auth: sign_in needs a user with an id\n";
    my $ttl = int($opts{ttl} // 86_400);
    my %data = ($class->id_column => $id, map { $_ => $user->{$_} } grep { exists $user->{$_} } @{ $opts{keep} // [] });
    $res->add_cookie($class->session_cookie($class->encode_session(\%data, ttl => $ttl), max_age => $ttl,
        defined($opts{cookie_name}) ? (cookie_name => $opts{cookie_name}) : ()));
    return $res;
}

# Signs out: revokes the request's session (session_middleware) and removes its cookie.
sub sign_out ($class, $req, $res, %opts) {
    $class->revoke_session($req->{lyn_session_token}) if defined $req->{lyn_session_token};
    $res->add_cookie($class->clear_session_cookie(%opts));
    return $res;
}

# ---- Impersonation (development only) ------------------------------------------------------------------------
# Studio's "view the app as this account". It is a cookie of its own next to the session, which is never changed:
# it affects one browser, and removing it brings the real user back. It holds only the signed account id. The
# account is read again on every request, so a role change shows at once. Lyn::Http::App honours it only where
# Studio itself is available; production refuses to make or read one.
use constant {
    IMPERSONATE_COOKIE  => 'lyn_impersonate',
    IMPERSONATE_PURPOSE => 'lyn.impersonate',
    IMPERSONATE_TTL     => 8 * 3600,
};

# The Set-Cookie value that makes this browser act as account $id.
sub impersonation_cookie ($class, $id) {
    die "Lyn::Auth: impersonation is not available in production\n" if Lyn::Env->is_production;
    die "Lyn::Auth: impersonation needs an account id\n" unless defined($id) && !ref($id) && length($id);
    my $token = $class->encode_session({ account => "$id" }, purpose => IMPERSONATE_PURPOSE, ttl => IMPERSONATE_TTL);
    return $class->session_cookie($token, cookie_name => IMPERSONATE_COOKIE, max_age => IMPERSONATE_TTL);
}

# The Set-Cookie value that ends it.
sub clear_impersonation_cookie ($class) {
    return $class->clear_session_cookie(cookie_name => IMPERSONATE_COOKIE);
}

# The account this request asks to act as, or undef. Callers decide whether the client may do so.
sub impersonated_account ($class, $req) {
    return undef if Lyn::Env->is_production;
    my $name = IMPERSONATE_COOKIE;
    my ($token) = ($req->header('cookie') // '') =~ /(?:^|;\s*)\Q$name\E=([^;]+)/;
    return undef unless defined $token;
    my $data = $class->decode_session($token, purpose => IMPERSONATE_PURPOSE);
    return undef unless ref($data) eq 'HASH' && defined($data->{account});
    return $class->find_account(id => $data->{account});
}

# Session tokens carry a purpose (`_p`, default 'session'), an id (`_jti`), the issue time (`_iat`) and an
# expiry (`_exp`). The purpose is part of the signed payload and checked on decode, so a token minted for one
# feature (the admin console, a password reset link) is never accepted as another.
sub encode_session ($class, $payload, %opts) {
    my $ttl  = int($opts{ttl} // 86_400);
    my $now  = Time::HiRes::time();
    my %data = (
        %$payload,
        _p   => "" . ($opts{purpose} // 'session'),
        _jti => encode_base64url(_random_bytes(16)),
        _iat => 0 + sprintf('%.6f', $now),
        _exp => int($now) + $ttl,
    );
    my $b64  = encode_base64url($JSON->encode(\%data));
    my $sig  = hmac_sha256_hex($b64, $class->secret);
    return "$b64.$sig";
}

sub decode_session ($class, $token, %opts) {
    my ($b64, $sig) = split(/\./, $token // '', 2);
    return undef unless defined($b64) && defined($sig) && length($b64) && length($sig) && length($b64) <= 16_384;
    my $expected = hmac_sha256_hex($b64, $class->secret);
    return undef unless $class->secure_compare($sig, $expected);
    my $parsed = eval { $JSON->decode(decode_base64url($b64)) };
    return undef unless ref($parsed) eq 'HASH';
    # Every token Lyn issues carries `_exp`; a token without a numeric expiry is not one of ours
    return undef unless defined($parsed->{_exp}) && $parsed->{_exp} =~ /\A\d+\z/;
    return undef if time() > $parsed->{_exp};
    return undef unless ($parsed->{_p} // '') eq ($opts{purpose} // 'session');
    return undef if $class->_is_revoked($parsed);
    return $parsed;
}

# Server-side logout for stateless tokens. Revocations live in Lyn::Cache until the token would have expired:
# configure a shared store (FileStore, RedisStore) when several processes serve the app.
sub revoke_session ($class, $token, %opts) {
    my ($b64) = split(/\./, $token // '', 2);
    my $d = defined($b64) ? eval { $JSON->decode(decode_base64url($b64)) } : undef;
    return 0 unless ref($d) eq 'HASH' && defined($d->{_jti}) && defined($d->{_exp}) && $d->{_exp} =~ /\A\d+\z/;
    my $ttl = $d->{_exp} - time();
    return 1 if $ttl <= 0;
    require Lyn::Cache;
    Lyn::Cache->put('lyn:revoked:' . $d->{_jti}, 1, ttl => $ttl + 1, keep => 1);
    return 1;
}

# How long revoke_user_sessions() is remembered: longer than any sensible session, or a "remember me" token
# issued before the revocation would work again once the revocation itself expired.
use constant REVOCATION_TTL => 400 * 86_400;

# Revokes every session of a user issued up to now (password change, "sign out everywhere", role change).
# Pass `ttl` when your sessions live longer than REVOCATION_TTL.
sub revoke_user_sessions ($class, $user_id, %opts) {
    return 0 unless defined($user_id) && length("$user_id");
    require Lyn::Cache;
    Lyn::Cache->put('lyn:revoked-user:' . $user_id, 0 + sprintf('%.6f', Time::HiRes::time()), ttl => int($opts{ttl} // REVOCATION_TTL), keep => 1);
    return 1;
}

sub _is_revoked ($class, $d) {
    require Lyn::Cache;
    return 1 if defined($d->{_jti}) && Lyn::Cache->get('lyn:revoked:' . $d->{_jti});
    my $uid = $d->{ $CONFIG{id_column} } // $d->{id};
    if (defined($uid) && !ref($uid)) {
        my $cut = Lyn::Cache->get('lyn:revoked-user:' . $uid);
        return 1 if defined($cut) && ($d->{_iat} // 0) <= $cut;
    }
    return 0;
}

# Signs an arbitrary value (used for live grants etc.) with a purpose label so tokens can't be swapped
# between features. Returns "<b64>.<hex-hmac>".
sub sign_value ($class, $purpose, $value, %opts) {
    my $ttl = int($opts{ttl} // 86_400);
    my $b64 = encode_base64url($JSON->encode({ p => "$purpose", v => $value, e => time() + $ttl }));
    return "$b64." . hmac_sha256_hex("$purpose|$b64", $class->secret);
}

sub verify_value ($class, $purpose, $token) {
    return undef unless defined($token) && length($token) <= 8192;
    my ($b64, $sig) = split(/\./, $token, 2);
    return undef unless defined($b64) && defined($sig) && length($b64) && length($sig);
    return undef unless $class->secure_compare($sig, hmac_sha256_hex("$purpose|$b64", $class->secret));
    my $d = eval { $JSON->decode(decode_base64url($b64)) };
    return undef unless ref($d) eq 'HASH' && ($d->{p} // '') eq $purpose;
    return undef unless defined($d->{e}) && $d->{e} =~ /\A\d+\z/ && time() <= $d->{e};
    return $d->{v};
}

sub generate_csrf_token ($class) {
    return encode_base64url(_random_bytes(24));
}

sub verify_csrf ($class, $session_tok, $provided_tok) {
    return 0 unless defined($session_tok) && defined($provided_tok) && length($session_tok) && length($provided_tok);
    return $class->secure_compare("$session_tok", "$provided_tok");
}

sub secure_compare ($class, $a, $b) {
    return 0 unless defined($a) && defined($b) && length($a) == length($b);
    my $diff = 0;
    for (my $i = 0; $i < length($a); $i++) {
        $diff |= ord(substr($a, $i, 1)) ^ ord(substr($b, $i, 1));
    }
    return $diff == 0 ? 1 : 0;
}

sub pkce_pair ($class) {
    my $verifier  = encode_base64url(_random_bytes(32));
    my $challenge = encode_base64url(sha256($verifier));
    return { verifier => $verifier, challenge => $challenge, method => 'S256' };
}

sub oauth_authorize_url ($class, %opts) {
    my $ep = $opts{endpoint} // die('oauth_authorize_url requires endpoint => ...');
    my %params = (
        response_type => 'code',
        client_id     => $opts{client_id}    // '',
        redirect_uri  => $opts{redirect_uri} // '',
        scope         => $opts{scope}        // 'openid email profile',
    );
    $params{state} = $opts{state} if defined $opts{state};
    if (defined $opts{code_challenge}) {
        $params{code_challenge}        = $opts{code_challenge};
        $params{code_challenge_method} = 'S256';
    }
    my $enc = sub ($s) {
        my $t = "$s";
        $t =~ s/([^A-Za-z0-9\-_.~])/sprintf('%%%02X', ord($1))/ge;
        return $t;
    };
    my $qs = join('&', map { $enc->($_) . '=' . $enc->($params{$_}) } sort keys %params);
    return "$ep?$qs";
}

# Builds a Set-Cookie header value with safe defaults: HttpOnly, SameSite=Lax, Path=/, and Secure outside dev.
sub session_cookie ($class, $token, %opts) {
    my $name = $opts{cookie_name} // 'lyn_session';
    die "Lyn::Auth: invalid cookie name\n" unless $name =~ /\A[!#\$%&'*+.^_`|~0-9A-Za-z-]+\z/;
    my $val = defined($token) ? "$token" : '';
    die "Lyn::Auth: invalid cookie value\n" if $val =~ /[\s;,"\\\x00-\x1f\x7f]/;
    my @parts = ("$name=$val", 'Path=' . ($opts{path} // '/'));
    push @parts, 'Max-Age=' . int($opts{max_age}) if defined $opts{max_age};
    push @parts, "Domain=$opts{domain}" if defined($opts{domain}) && $opts{domain} =~ /\A[A-Za-z0-9.-]+\z/;
    push @parts, 'HttpOnly' unless defined($opts{http_only}) && !$opts{http_only};
    my $secure = defined($opts{secure}) ? $opts{secure} : Lyn::Env->is_production;
    push @parts, 'Secure' if $secure;
    my $ss = ucfirst(lc($opts{same_site} // 'Lax'));
    $ss = 'Lax' unless $ss =~ /\A(?:Lax|Strict|None)\z/;
    push @parts, "SameSite=$ss";
    return join('; ', @parts);
}

sub clear_session_cookie ($class, %opts) {
    return $class->session_cookie('', %opts, max_age => 0);
}

# Double-submit CSRF protection for unsafe methods. Issues an `XSRF-TOKEN` cookie (readable by the Lyn
# browser runtime, which echoes it in `X-XSRF-TOKEN`) and rejects POST/PUT/PATCH/DELETE requests whose
# header (or `_token` form field) does not match it. Requests carrying `X-Lyn-Rpc` are already protected by
# the RPC header check and are verified too when a token cookie exists.
sub csrf_middleware ($class, %opts) {
    my $cookie = $opts{cookie_name} // 'XSRF-TOKEN';
    my %skip   = map { $_ => 1 } @{ $opts{except} // [] };
    return sub ($req, $next) {
        my $hdr = $req->header('cookie') // '';
        my ($have) = $hdr =~ /(?:^|;\s*)\Q$cookie\E=([^;]+)/;
        my $m = $req->method;
        if ($m !~ /\A(?:GET|HEAD|OPTIONS)\z/ && !$skip{ $req->path }) {
            my $sent = $req->header('x-xsrf-token') // $req->header('x-csrf-token');
            if (!defined($sent) && $req->content_type =~ m{\A(?:application/x-www-form-urlencoded|multipart/form-data)}i) {
                $sent = $req->form->{_token};
            }
            unless (defined($have) && $class->verify_csrf($have, $sent)) {
                return Lyn::Http::Response->json({ error => 'CSRF token mismatch' }, status => 419);
            }
        }
        # (known before the page renders, so a form on this very page can carry it: csrf_field())
        my $tok = $have // $class->generate_csrf_token;
        $req->{lyn_csrf_token} = $tok;
        my $res = $next->($req);
        if (!defined($have) && ref($res) && $res->can('add_cookie')) {
            my $secure = Lyn::Env->is_production ? '; Secure' : '';
            $res->add_cookie("$cookie=$tok; Path=/; SameSite=Lax$secure");
        }
        return $res;
    };
}

# `Authorization: Bearer <token>` for API clients: a token made with encode_session($user, purpose => 'api', ttl => ...).
# A session cookie's value is not accepted (another purpose). A token that is there but isn't valid is a 401.
sub bearer_middleware ($class, %opts) {
    my $purpose = $opts{purpose} // 'api';
    return sub ($req, $next) {
        if (($req->header('authorization') // '') =~ /\ABearer\s+(\S+)\s*\z/i) {
            my $data = $class->decode_session($1, purpose => $purpose);
            unless (defined $data) {
                my $res = Lyn::Http::Response->json({ error => 'Invalid or expired token' }, status => 401);
                $res->set_header('WWW-Authenticate', 'Bearer error="invalid_token"');
                return $res;
            }
            $req->user($data);
        }
        return $next->($req);
    };
}

sub session_middleware ($class, %opts) {
    my $cookie_name = $opts{cookie_name} // 'lyn_session';
    return sub ($req, $next) {
        my $hdr = $req->header('cookie') // '';
        if ($hdr =~ /(?:^|;\s*)\Q$cookie_name\E=([^;]+)/) {
            my $tok  = $1;
            my $data = $class->decode_session($tok);
            if (defined $data) {
                $req->user($data);
                $req->{lyn_session_token} = $tok;   # so a logout handler can revoke_session() it
            }
        }
        return $next->($req);
    };
}

1;
