package Lyn::Http::UploadedFile;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Path qw(make_path);
use File::Basename qw(dirname);

sub new ($class, %opts) {
    my $raw = $opts{filename} // 'upload.bin';
    return bless {
        field           => $opts{field}        // 'file',
        filename        => _safe_name($raw),
        client_filename => $raw,
        content_type => $opts{content_type} // 'application/octet-stream',
        bytes        => $opts{bytes}        // '',
    }, $class;
}

sub field ($self)        { $self->{field} }
# Client-supplied names may carry directories (`../../x`, `C:\\x`), control characters or be empty:
# `filename` is a sanitized basename safe to embed in storage keys, `client_filename` is the raw value.
sub _safe_name ($raw) {
    my $n = "$raw";
    $n =~ s{.*[/\\]}{}s;
    $n =~ tr/\x00-\x1f\x7f//d;
    $n =~ s/\A[.\s]+//;
    $n =~ s/\s+\z//;
    $n = substr($n, 0, 200) if length($n) > 200;
    return length($n) ? $n : 'upload.bin';
}

sub filename ($self)        { $self->{filename} }
sub client_filename ($self) { $self->{client_filename} }
sub content_type ($self) { $self->{content_type} }
sub bytes ($self)        { $self->{bytes} }
sub size ($self)         { length($self->{bytes}) }

# The file type from its first bytes (never the client's name or Content-Type): an extension from a fixed
# allow-list, or undef when the content is not one of them.
my @MAGIC = (
    [ png  => qr/\A\x89PNG\r\n\x1a\n/ ],
    [ jpg  => qr/\A\xff\xd8\xff/ ],
    [ gif  => qr/\AGIF8[79]a/ ],
    [ webp => qr/\ARIFF....WEBP/s ],
    [ avif => qr/\A....ftypavi[fs]/s ],
    [ pdf  => qr/\A%PDF-/ ],
    [ zip  => qr/\APK\x03\x04/ ],
    [ gz   => qr/\A\x1f\x8b/ ],
    [ mp4  => qr/\A....ftyp(?:isom|iso2|mp4[12]|avc1|M4V )/s ],
    [ mp3  => qr/\A(?:ID3|\xff[\xfb\xf3\xf2])/ ],
);

sub sniffed_extension ($self) {
    my $head = substr($self->{bytes}, 0, 64);
    for my $m (@MAGIC) {
        return $m->[0] if $head =~ $m->[1];
    }
    # Plain text (UTF-8, no NUL, no markup a browser would render): txt
    my $sample = substr($self->{bytes}, 0, 8192);
    return 'txt' if length($sample) && $sample !~ /[\x00-\x08\x0e-\x1f]/ && $sample !~ /<\s*[a-z!?\/]/i
        && utf8::decode(my $copy = $sample);
    return undef;
}

# A storage name the client cannot influence: 32 random hex characters plus the sniffed extension, e.g.
# `Storage->disk('local')->put('avatars/' . $file->safe_store_name(allow => [qw(png jpg webp)]), $file)`.
# Dies (422) when the content's type is not in `allow` (default: every sniffable type).
sub safe_store_name ($self, %opts) {
    my $ext = $self->sniffed_extension;
    my %allow = map { lc($_) => 1 } @{ $opts{allow} // [ map { $_->[0] } @MAGIC, ['txt'] ] };
    $allow{jpg} = 1 if $allow{jpeg};
    unless (defined($ext) && $allow{$ext}) {
        require Lyn::Errors;
        die Lyn::HttpError->new('Unsupported file type', status => 422);
    }
    require Lyn::Auth;
    return unpack('H*', Lyn::Auth->random_bytes(16)) . ".$ext";
}

# Writes the upload with mode 0600 (directories 0700) unless `mode => 0644` is given (for files a separate
# web server must read).
sub save_to ($self, $dest_path, %opts) {
    my $dir = dirname($dest_path);
    make_path($dir, { mode => $opts{dir_mode} // 0700 }) unless -d $dir;
    require Fcntl;
    sysopen(my $fh, $dest_path, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_TRUNC(), $opts{mode} // 0600)
        or die "Cannot save upload to $dest_path: $!";
    binmode($fh);
    print $fh $self->{bytes};
    close $fh;
    chmod($opts{mode} // 0600, $dest_path);
    return $dest_path;
}

sub TO_JSON ($self) {
    return {
        field        => $self->{field},
        filename     => $self->{filename},
        content_type => $self->{content_type},
        size         => $self->size,
    };
}

1;
