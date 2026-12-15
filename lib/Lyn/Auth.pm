package Lyn::Auth;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Digest::SHA qw(sha256 hmac_sha256 hmac_sha256_hex);
use MIME::Base64 qw(encode_base64url decode_base64url);
use JSON::PP ();

my $JSON = JSON::PP->new->utf8(1)->allow_nonref(1);
our $SECRET;

sub secret ($class, $val = undef) {
    $SECRET = $val if defined $val;
    return $SECRET // $ENV{LYN_APP_SECRET} // 'lyn-dev-secret-change-in-production';
}

sub _random_bytes ($n) {
    if (open my $fh, '<:raw', '/dev/urandom') {
        my $buf = '';
        read($fh, $buf, $n);
        close $fh;
        return $buf if length($buf) == $n;
    }
    return join('', map { chr(int(rand(256))) } (1 .. $n));
}

# Pure-Perl RFC 2898 PBKDF2-HMAC-SHA256 (zero CPAN deps!)
sub _pbkdf2_sha256 ($password, $salt, $iterations = 20_000) {
    my $u   = hmac_sha256($salt . pack('N', 1), $password);
    my $out = $u;
    for (my $i = 1; $i < $iterations; $i++) {
        $u = hmac_sha256($u, $password);
        $out ^.= $u;
    }
    return unpack('H*', $out);
}

sub hash_password ($class, $password, %opts) {
    my $iters = int($opts{iterations} // 20_000);
    my $salt  = unpack('H*', _random_bytes(16));
    my $dk    = _pbkdf2_sha256("$password", $salt, $iters);
    return "pbkdf2\$$iters\$$salt\$$dk";
}

sub verify_password ($class, $password, $stored) {
    my @parts = split(/\$/, $stored // '');
    return 0 unless @parts == 4 && $parts[0] eq 'pbkdf2';
    my $dk = _pbkdf2_sha256("$password", $parts[2], int($parts[1]));
    return $class->secure_compare($dk, $parts[3]);
}

sub encode_session ($class, $payload, %opts) {
    my $ttl  = int($opts{ttl} // 86_400);
    my %data = ( %$payload, _exp => time() + $ttl );
    my $b64  = encode_base64url($JSON->encode(\%data));
    my $sig  = hmac_sha256_hex($b64, $class->secret);
    return "$b64.$sig";
}

sub decode_session ($class, $token) {
    my ($b64, $sig) = split(/\./, $token // '', 2);
    return undef unless defined($b64) && defined($sig) && length($b64) && length($sig);
    my $expected = hmac_sha256_hex($b64, $class->secret);
    return undef unless $class->secure_compare($sig, $expected);
    my $parsed = eval { $JSON->decode(decode_base64url($b64)) };
    return undef unless ref($parsed) eq 'HASH';
    return undef if defined($parsed->{_exp}) && time() > $parsed->{_exp};
    return $parsed;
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

sub session_middleware ($class, %opts) {
    my $cookie_name = $opts{cookie_name} // 'lyn_session';
    return sub ($req, $next) {
        my $hdr = $req->header('cookie') // '';
        if ($hdr =~ /(?:^|;\s*)\Q$cookie_name\E=([^;]+)/) {
            my $data = $class->decode_session($1);
            $req->user($data) if defined $data;
        }
        return $next->($req);
    };
}

1;
