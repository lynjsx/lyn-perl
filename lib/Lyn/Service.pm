package Lyn::Service;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Digest::SHA qw(hmac_sha256_hex);
use HTTP::Tiny;
use JSON::PP ();

my $JSON = JSON::PP->new->utf8(1)->allow_nonref(1);
our %REGISTRY;
our $MAX_SKEW = 300; # seconds a signed call stays valid (replay window)

sub register ($class, $name, $base_url, %opts) {
    my $url = "$base_url";
    $url =~ s{/*\z}{};
    $REGISTRY{$name} = {
        url      => $url,
        secret   => $opts{secret}   // $ENV{LYN_SERVICE_SECRET},
        rpc_path => $opts{rpc_path} // '/_lyn/rpc',
        # TLS certificates are verified by default (HTTP::Tiny < 0.083 does not); opt out only for local dev
        verify_ssl => defined($opts{verify_ssl}) ? ($opts{verify_ssl} ? 1 : 0) : 1,
    };
    return $REGISTRY{$name};
}

# The registered services as Lyn Studio lists them. A user name and password in a URL are masked.
sub services ($class) {
    return [ map {
        my $svc = $REGISTRY{$_};
        my $url = $svc->{url} =~ s{\A([a-z][a-z0-9+.-]*://)[^/?#]*\@}{$1\x{2022}\x{2022}\x{2022}\x{2022}\@}ir;
        {
            name           => $_,
            url            => $url . $svc->{rpc_path},
            timeoutSeconds => 10,
            retries        => 0,
            signed         => defined($svc->{secret}) && length($svc->{secret}) ? JSON::PP::true : JSON::PP::false,
        };
    } sort keys %REGISTRY ];
}

sub sign ($class, $body, $secret) {
    return hmac_sha256_hex("$body", "$secret");
}

# Signature over "lyn-svc-v2\n<METHOD>\n<path>\n<unix-ts>\n<nonce>\n<body>": binds the call to one request
# line, one moment and one nonce, so a captured call can be neither replayed nor sent to another endpoint.
sub sign_request ($class, $body, $secret, $ts = time(), %opts) {
    my $method = uc($opts{method} // 'POST');
    my $path   = $opts{path}  // '/_lyn/rpc';
    my $nonce  = $opts{nonce} // '';
    return hmac_sha256_hex(join("\n", 'lyn-svc-v2', $method, $path, int($ts), $nonce, $body // ''), "$secret");
}

# The headers for one signed call: X-Lyn-Service-Ts, X-Lyn-Service-Nonce and X-Lyn-Service-Sig.
sub signed_headers ($class, $body, $secret, %opts) {
    require Lyn::Auth;
    my $ts    = time();
    my $nonce = unpack('H*', Lyn::Auth->random_bytes(16));
    return {
        'X-Lyn-Service-Ts'    => $ts,
        'X-Lyn-Service-Nonce' => $nonce,
        'X-Lyn-Service-Sig'   => $class->sign_request($body, $secret, $ts, %opts, nonce => $nonce),
    };
}

# Verifies X-Lyn-Service-Sig / -Ts / -Nonce for an incoming RPC (used by Lyn::Http::App). `%opts`: nonce,
# method, path, max_skew. A nonce is accepted once within the replay window (kept in Lyn::Cache: use a shared
# store when several processes serve the API).
sub verify_request ($class, $body, $provided_sig, $ts, $secret, %opts) {
    return 0 unless defined($secret) && length($secret);
    return 0 unless defined($ts) && $ts =~ /\A\d{1,12}\z/;
    my $nonce = $opts{nonce};
    return 0 unless defined($nonce) && $nonce =~ /\A[A-Za-z0-9_-]{16,128}\z/;
    my $skew = $opts{max_skew} // $MAX_SKEW;
    return 0 if abs(time() - $ts) > $skew;
    my $expected = $class->sign_request($body // '', $secret, $ts,
        method => $opts{method} // 'POST', path => $opts{path} // '/_lyn/rpc', nonce => $nonce);
    return 0 unless $class->_const_eq($expected, $provided_sig);
    require Lyn::Cache;
    my $key = "lyn:svc-nonce:$nonce";
    return Lyn::Cache->add($key, 1, ttl => 2 * $skew + 1, keep => 1) ? 1 : 0;
}

sub _const_eq ($class, $expected, $provided) {
    return 0 unless defined($provided) && length($provided) && length($expected) == length($provided);
    my $diff = 0;
    for (my $i = 0; $i < length($expected); $i++) {
        $diff |= ord(substr($expected, $i, 1)) ^ ord(substr($provided, $i, 1));
    }
    return $diff == 0 ? 1 : 0;
}

# Body-only signature check (no replay protection). Prefer verify_request.
sub verify_signature ($class, $body, $provided_sig, $secret) {
    return 0 unless defined($provided_sig) && defined($secret) && length($provided_sig) && length($secret);
    my $expected = $class->sign($body, $secret);
    return 0 unless length($expected) == length($provided_sig);
    my $diff = 0;
    for (my $i = 0; $i < length($expected); $i++) {
        $diff |= ord(substr($expected, $i, 1)) ^ ord(substr($provided_sig, $i, 1));
    }
    return $diff == 0 ? 1 : 0;
}

sub call ($class, $service_name, $fn_name, $args = [], %opts) {
    my $cfg = $REGISTRY{$service_name} // die "Unknown Lyn service '$service_name'";
    my $url = "$cfg->{url}$cfg->{rpc_path}";
    my $body = $JSON->encode({ fn => "$fn_name", args => $args });
    my %headers = (
        'Content-Type' => 'application/json',
        'Accept'       => 'application/json',
        'X-Lyn-Rpc'    => '1',
    );
    if (defined($cfg->{secret}) && length($cfg->{secret})) {
        my $signed = $class->signed_headers($body, $cfg->{secret}, method => 'POST', path => $cfg->{rpc_path});
        @headers{ keys %$signed } = values %$signed;
    }

    my $http = HTTP::Tiny->new(timeout => $opts{timeout} // 10, verify_SSL => $cfg->{verify_ssl} // 1);
    my $res  = $http->post($url, { headers => \%headers, content => $body });
    my $data = eval { $JSON->decode($res->{content}) };
    if (!$res->{success} || ref($data) ne 'HASH' || (exists($data->{ok}) && !$data->{ok})) {
        my $msg = (ref($data) eq 'HASH' && $data->{error}) ? $data->{error} : "Service RPC failed (HTTP $res->{status})";
        die "$msg";
    }
    return $data->{result};
}

sub reset ($class) { %REGISTRY = (); return 1; }

1;
