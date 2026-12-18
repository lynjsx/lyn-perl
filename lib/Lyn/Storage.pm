package Lyn::Storage;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Scalar::Util ();

our %DISKS;

sub register ($class, $name, $disk) {
    $DISKS{$name} = $disk;
    $disk->{name} //= $name if ref($disk) eq 'HASH' || Scalar::Util::reftype($disk) eq 'HASH';
    return $disk;
}

# A file of a signed link (/_lyn/files/<token>): (disk, key, download name, inline), or an empty list when the token
# is forged, expired or names no registered disk
sub from_signed ($class, $token) {
    require Lyn::Auth;
    my $v = Lyn::Auth->verify_value('lyn.file', $token);
    return () unless ref($v) eq 'HASH' && defined($v->{d}) && defined($v->{k}) && $DISKS{ $v->{d} };
    return ($DISKS{ $v->{d} }, $v->{k}, $v->{n}, $v->{i} ? 1 : 0);
}

sub disk ($class, $name = 'local') {
    return $DISKS{$name} // die "Storage disk '$name' not registered";
}

sub reset ($class) { %DISKS = (); return 1; }

package Lyn::Storage::LocalDisk;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use File::Spec;
use File::Find;
use File::Path qw(make_path);
use File::Basename qw(dirname);
use Cwd ();

sub new ($class, %opts) {
    my $root = File::Spec->rel2abs($opts{root} // die('LocalDisk requires root => ...'));
    # Files the framework writes are private to the app's user by default (0600 files, 0700 directories);
    # pass file_mode => 0644, dir_mode => 0755 when a separate web server serves the disk.
    my $dir_mode  = $opts{dir_mode}  // 0700;
    my $file_mode = $opts{file_mode} // 0600;
    make_path($root, { mode => $dir_mode }) unless -d $root;
    my $prefix = $opts{public_prefix} // '/uploads';
    $prefix =~ s{/*\z}{};
    return bless { root => $root, public_prefix => $prefix, dir_mode => $dir_mode, file_mode => $file_mode }, $class;
}

sub _safe_path ($self, $key) {
    my $clean = "$key";
    die 'Invalid storage key' if $clean =~ /\x00/;
    $clean =~ tr{\\}{/};
    $clean =~ s{\A/+}{};
    die 'Path traversal not allowed' if grep { $_ eq '..' } split('/', $clean);
    my $full = File::Spec->canonpath(File::Spec->catfile($self->{root}, $clean));
    my $r    = File::Spec->canonpath($self->{root});
    die 'Path escapes storage root' unless $full eq $r || index($full, "$r/") == 0;
    # Symlinks inside the root must not lead outside it: resolve the deepest existing ancestor
    my $probe = $full;
    $probe = dirname($probe) while !-e $probe && !-l $probe && $probe ne $r && length($probe) > length($r);
    my ($real_probe, $real_root) = (Cwd::realpath($probe), Cwd::realpath($r));
    die 'Path escapes storage root'
        unless defined($real_probe) && defined($real_root)
            && ($real_probe eq $real_root || index($real_probe, "$real_root/") == 0);
    return $full;
}

sub put ($self, $key, $content) {
    my $path = $self->_safe_path($key);
    make_path(dirname($path), { mode => $self->{dir_mode} // 0700 }) unless -d dirname($path);
    my $bytes = (ref($content) && $content->can('bytes')) ? $content->bytes : "$content";
    require Fcntl;
    sysopen(my $fh, $path, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_TRUNC(), $self->{file_mode} // 0600)
        or die "Storage put failed: $!";
    binmode($fh);
    print $fh $bytes;
    close $fh;
    chmod($self->{file_mode} // 0600, $path);
    return "$key";
}

sub get ($self, $key) {
    my $path = $self->_safe_path($key);
    return undef unless -f $path;
    open my $fh, '<:raw', $path or return undef;
    local $/;
    my $bytes = <$fh>;
    close $fh;
    return $bytes;
}

sub exists_key ($self, $key) { -f $self->_safe_path($key) ? 1 : 0 }

sub delete_key ($self, $key) {
    my $path = $self->_safe_path($key);
    unlink $path if -f $path;
    return 1;
}

sub list ($self, $prefix = '') {
    my $base = $self->_safe_path($prefix);
    return [] unless -d $base;
    my $r = File::Spec->canonpath($self->{root});
    my @out;
    find(sub {
        return unless -f $_;
        my $full = File::Spec->canonpath($File::Find::name);
        my $rel  = substr($full, length($r) + 1);
        push @out, $rel;
    }, $base);
    return [ sort @out ];
}

sub url ($self, $key) {
    my $k = "$key";
    $k =~ s{\A/+}{};
    return "$self->{public_prefix}/$k";
}

# A link to the file that works for `expires` seconds (default 1 hour), signed with LYN_APP_SECRET and served by the
# app at /_lyn/files/... Downloaded as an attachment (`name => 'report.pdf'` names it), or shown with inline => 1.
# The disk must be registered (Lyn::Storage->register): the link names it.
sub signed_url ($self, $key, %opts) {
    my $disk = $self->{name} // die "LocalDisk->signed_url: register the disk first (Lyn::Storage->register('local', \$disk))\n";
    $self->_safe_path($key);
    require Lyn::Auth;
    my $ttl = int($opts{expires} // 3600);
    $ttl = 1 if $ttl < 1;
    my $token = Lyn::Auth->sign_value('lyn.file', { d => $disk, k => "$key", ($opts{name} ? (n => "$opts{name}") : ()),
        ($opts{inline} ? (i => 1) : ()) }, ttl => $ttl);
    return '/_lyn/files/' . $token;
}

# Pure-Perl AWS Signature V4 S3 / Cloudflare R2 / MinIO client (zero CPAN deps!)
package Lyn::Storage::S3Disk;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use POSIX qw(strftime);
use HTTP::Tiny;

sub new ($class, %opts) {
    my $bucket = $opts{bucket} // die('S3Disk requires bucket => ...');
    my $region = $opts{region} // 'auto';
    my $ep     = $opts{endpoint} // "https://$bucket.s3.$region.amazonaws.com";
    $ep =~ s{/*\z}{};
    return bless {
        bucket     => $bucket,
        access_key => $opts{access_key} // '',
        secret_key => $opts{secret_key} // '',
        region     => $region,
        endpoint   => $ep,
        # Verify TLS certificates (HTTP::Tiny < 0.083 defaults to not verifying); opt out only for local MinIO
        verify_ssl => defined($opts{verify_ssl}) ? ($opts{verify_ssl} ? 1 : 0) : 1,
    }, $class;
}

sub _http ($self) {
    return HTTP::Tiny->new(timeout => 30, verify_SSL => $self->{verify_ssl});
}

sub _uri_encode ($s) {
    my $str = "$s";
    utf8::encode($str) if utf8::is_utf8($str);
    $str =~ s/([^A-Za-z0-9\-_.~])/sprintf('%%%02X', ord($1))/ge;
    return $str;
}

sub _encode_key ($key) {
    my $k = "$key";
    $k =~ s{\A/+}{};
    # `.`/`..` segments could be normalised by proxies or path-style endpoints into another bucket/prefix
    die 'Path traversal not allowed' if grep { $_ eq '..' || $_ eq '.' } split('/', $k, -1);
    die 'Invalid storage key' if $k =~ /[\x00-\x1f\x7f]/ || !length($k);
    return join('/', map { _uri_encode($_) } split('/', $k, -1));
}

sub _signing_key ($self, $date_stamp) {
    my $k_date    = hmac_sha256($date_stamp, 'AWS4' . $self->{secret_key});
    my $k_region  = hmac_sha256($self->{region}, $k_date);
    my $k_service = hmac_sha256('s3', $k_region);
    return hmac_sha256('aws4_request', $k_service);
}

sub signed_url ($self, $key, %opts) {
    my $method     = uc($opts{method}  // 'GET');
    my $expires    = int($opts{expires} // 3600);
    $expires = 1      if $expires < 1;
    $expires = 604800 if $expires > 604800; # SigV4 maximum (7 days)
    my $epoch      = $opts{now} // time();
    my $amz_date   = strftime('%Y%m%dT%H%M%SZ', gmtime($epoch));
    my $date_stamp = strftime('%Y%m%d', gmtime($epoch));
    my $scope      = "$date_stamp/$self->{region}/s3/aws4_request";

    my $full_url = "$self->{endpoint}/" . _encode_key($key);
    my ($host, $path) = $full_url =~ m{\Ahttps?://([^/]+)(/.*)\z};

    my %q = (
        'X-Amz-Algorithm'     => 'AWS4-HMAC-SHA256',
        'X-Amz-Credential'    => "$self->{access_key}/$scope",
        'X-Amz-Date'          => $amz_date,
        'X-Amz-Expires'       => "$expires",
        'X-Amz-SignedHeaders' => 'host',
    );
    my $canon_qs  = join('&', map { _uri_encode($_) . '=' . _uri_encode($q{$_}) } sort keys %q);
    my $canon_req = join("\n", $method, $path, $canon_qs, "host:$host\n", 'host', 'UNSIGNED-PAYLOAD');
    my $sts       = join("\n", 'AWS4-HMAC-SHA256', $amz_date, $scope, sha256_hex($canon_req));
    my $sig       = hmac_sha256_hex($sts, $self->_signing_key($date_stamp));

    return "$full_url?$canon_qs&X-Amz-Signature=$sig";
}

sub put ($self, $key, $content, %opts) {
    my $url = $self->signed_url($key, method => 'PUT', expires => 300);
    my $ct  = $opts{content_type} // 'application/octet-stream';
    my $res = $self->_http->request('PUT', $url, {
        headers => { 'Content-Type' => $ct },
        content => "$content",
    });
    die "S3 PUT failed (HTTP $res->{status})" unless $res->{success};
    return "$key";
}

sub get ($self, $key) {
    my $url = $self->signed_url($key, method => 'GET', expires => 300);
    my $res = $self->_http->get($url);
    return undef if $res->{status} == 404;
    die "S3 GET failed (HTTP $res->{status})" unless $res->{success};
    return $res->{content};
}

sub delete_key ($self, $key) {
    my $url = $self->signed_url($key, method => 'DELETE', expires => 300);
    my $res = $self->_http->request('DELETE', $url);
    return ($res->{success} || $res->{status} == 404) ? 1 : 0;
}

1;
