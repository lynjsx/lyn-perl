package Lyn::Config;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;
use JSON::PP qw(decode_json);

sub new ($class, %opts) {
    my $root = File::Spec->rel2abs($opts{root} // '.');
    return bless {
        root       => $root,
        ui_dir     => $opts{ui_dir}     // File::Spec->catdir($root, 'ui'),
        public_dir => $opts{public_dir} // File::Spec->catdir($root, 'public'),
        cache_dir  => $opts{cache_dir}  // File::Spec->catdir($root, '.lyn-cache'),
        bootstrap  => $opts{bootstrap}  // ( -f File::Spec->catfile($root, 'bootstrap.pl') ? File::Spec->catfile($root, 'bootstrap.pl') : undef ),
        navigation => $opts{navigation} // 'spa',
        dev        => defined($opts{dev}) ? ($opts{dev} ? 1 : 0) : (($ENV{LYN_ENV} // 'development') ne 'production' ? 1 : 0),
        studio     => defined($opts{studio}) ? ($opts{studio} ? 1 : 0) : 1,
        rpc_path   => $opts{rpc_path}   // '/_lyn/rpc',
        live_path  => $opts{live_path}  // '/_lyn/live',
        title      => $opts{title}      // 'Lyn Perl App',
        port       => $opts{port}       // 8083,
        host       => $opts{host}       // '127.0.0.1',
    }, $class;
}

sub load ($class, $dir = '.') {
    my $root = File::Spec->rel2abs($dir);
    my %opts = (root => $root);
    my $json_path = File::Spec->catfile($root, 'lyn.json');
    if (-f $json_path) {
        open my $fh, '<:raw', $json_path or die "Cannot read $json_path: $!";
        local $/;
        my $raw = <$fh>;
        close $fh;
        my $cfg = decode_json($raw);
        if (ref($cfg) eq 'HASH') {
            for my $k (qw(navigation dev studio rpc_path live_path title port host)) {
                $opts{$k} = $cfg->{$k} if exists $cfg->{$k};
            }
            for my $dir_key (qw(ui_dir public_dir cache_dir)) {
                my $short = $dir_key =~ s/_dir\z//r;
                my $val = $cfg->{$dir_key} // $cfg->{$short};
                if (defined $val) {
                    $opts{$dir_key} = File::Spec->file_name_is_absolute($val)
                        ? $val : File::Spec->catdir($root, $val);
                }
            }
            if (defined $cfg->{bootstrap}) {
                $opts{bootstrap} = File::Spec->file_name_is_absolute($cfg->{bootstrap})
                    ? $cfg->{bootstrap} : File::Spec->catfile($root, $cfg->{bootstrap});
            }
        }
    }
    return $class->new(%opts);
}

sub root ($self)       { $self->{root} }
sub ui_dir ($self)     { $self->{ui_dir} }
sub public_dir ($self) { $self->{public_dir} }
sub cache_dir ($self)  { $self->{cache_dir} }
sub bootstrap ($self)  { $self->{bootstrap} }
sub navigation ($self) { $self->{navigation} }
sub dev ($self)        { $self->{dev} }
sub studio ($self)     { $self->{studio} }
sub rpc_path ($self)   { $self->{rpc_path} }
sub live_path ($self)  { $self->{live_path} }
sub title ($self)      { $self->{title} }
sub port ($self)       { $self->{port} }
sub host ($self)       { $self->{host} }

1;
