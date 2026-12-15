package Lyn::Http::UploadedFile;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Path qw(make_path);
use File::Basename qw(dirname);

sub new ($class, %opts) {
    return bless {
        field        => $opts{field}        // 'file',
        filename     => $opts{filename}     // 'upload.bin',
        content_type => $opts{content_type} // 'application/octet-stream',
        bytes        => $opts{bytes}        // '',
    }, $class;
}

sub field ($self)        { $self->{field} }
sub filename ($self)     { $self->{filename} }
sub content_type ($self) { $self->{content_type} }
sub bytes ($self)        { $self->{bytes} }
sub size ($self)         { length($self->{bytes}) }

sub save_to ($self, $dest_path) {
    my $dir = dirname($dest_path);
    make_path($dir) unless -d $dir;
    open my $fh, '>:raw', $dest_path or die "Cannot save upload to $dest_path: $!";
    print $fh $self->{bytes};
    close $fh;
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
