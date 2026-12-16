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

sub sign ($class, $body, $secret) {
    return hmac_sha256_hex("$body", "$secret");
}

# Signature over "<unix-ts>\n<body>": binds the body to a moment so captured calls can't be replayed later.
sub sign_request ($class, $body, $secret, $ts = time()) {
    return hmac_sha256_hex(int($ts) . "\n$body", "$secret");
}

# Verifies X-Lyn-Service-Sig / X-Lyn-Service-Ts for an incoming RPC body (used by Lyn::Http::App).
sub verify_request ($class, $body, $provided_sig, $ts, $secret, %opts) {
    return 0 unless defined($ts) && $ts =~ /\A\d{1,12}\z/;
    my $skew = $opts{max_skew} // $MAX_SKEW;
    return 0 if abs(time() - $ts) > $skew;
    return $class->_const_eq($class->sign_request($body // '', $secret // '', $ts), $provided_sig)
        if defined($secret) && length($secret);
    return 0;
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
        my $ts = time();
        $headers{'X-Lyn-Service-Ts'}  = $ts;
        $headers{'X-Lyn-Service-Sig'} = $class->sign_request($body, $cfg->{secret}, $ts);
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
