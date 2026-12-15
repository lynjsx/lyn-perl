# Auth, Signed Sessions, CSRF & OAuth 2.0

`Lyn::Auth` ships zero-CPAN-dependency security primitives built on Perl core `Digest::SHA` and `MIME::Base64`: RFC 2898 PBKDF2-HMAC-SHA256 password hashing, HMAC-SHA256 signed stateless sessions, constant-time CSRF verification, and OAuth 2.0 PKCE helpers.

## Password Hashing (PBKDF2-HMAC-SHA256)

```perl
my $hash = Lyn::Auth->hash_password('s3cr3t-pass!');
# "pbkdf2$20000$<32-hex-salt>$<64-hex-dk>"

Lyn::Auth->verify_password('s3cr3t-pass!', $hash); # 1
Lyn::Auth->verify_password('wrong', $hash);        # 0
```

## Signed Stateless Session Cookies

```perl
Lyn::Auth->secret(Lyn::Env->require_key('LYN_APP_SECRET'));

my $token = Lyn::Auth->encode_session({ id => 42, role => 'admin' }, ttl => 86_400);
my $user  = Lyn::Auth->decode_session($token); # { id => 42, role => 'admin', _exp => ... }
```

Attach `Lyn::Auth->session_middleware` to hydrate `$req->user` automatically on every request:

```perl
$app->use(Lyn::Auth->session_middleware(cookie_name => 'lyn_session'));
```

## Declarative `auth()` & `rate_limit()` Guards

Protect any server RPC or HTTP endpoint right above `sub`:

```perl
auth('admin');
rate_limit(max => 20, per => 60);
sub delete_user($id) {
    return User->destroy($id);
}
```

Customize authorization logic with `$app->project->server_registry->set_auth_check(sub ($user, $ability, $req) { ... })`.

## CSRF Helpers

```perl
my $csrf = Lyn::Auth->generate_csrf_token;
Lyn::Auth->verify_csrf($session_csrf, $req->header('x-csrf-token')); # 1 or 0
```

## OAuth 2.0 PKCE (Google / GitHub / Auth0)

```perl
my $pkce = Lyn::Auth->pkce_pair;
# { verifier => '...', challenge => '...', method => 'S256' }

my $url = Lyn::Auth->oauth_authorize_url(
    endpoint       => 'https://accounts.google.com/o/oauth2/v2/auth',
    client_id      => Lyn::Env->require_key('GOOGLE_CLIENT_ID'),
    redirect_uri   => 'https://myapp.com/auth/google/callback',
    scope          => 'openid email profile',
    state          => Lyn::Auth->generate_csrf_token,
    code_challenge => $pkce->{challenge},
);
```
