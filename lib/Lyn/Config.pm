package Lyn::Config;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;
use JSON::PP qw(decode_json);
use Lyn::Env;

# Keys copied verbatim from lyn.json (directory keys are resolved separately below)
my @SCALAR_KEYS = qw(
    navigation dev studio studio_remote admin rpc_path live_path title port host
    max_body_size max_rpc_batch max_live_channels security_headers login_path
    service_secret require_service_signature
    max_json_body trusted_origins hsts trusted_proxies
);

sub new ($class, %opts) {
    my $root = File::Spec->rel2abs($opts{root} // '.');
    my $prod = Lyn::Env->is_production;
    my $dev  = defined($opts{dev}) ? ($opts{dev} ? 1 : 0) : ($prod ? 0 : 1);
    # Production always wins: a `"dev": true` committed to lyn.json must not turn on detailed errors, HMR,
    # hot reload or Studio on a production host.
    if ($prod && $dev) {
        warn "Lyn::Config: ignoring dev => 1 because the environment is production\n";
        $dev = 0;
    }
    my $service_secret = $opts{service_secret} // $ENV{LYN_SERVICE_SECRET};
    $service_secret = undef if defined($service_secret) && !length($service_secret);
    return bless {
        root       => $root,
        ui_dir     => $opts{ui_dir}     // File::Spec->catdir($root, 'ui'),
        public_dir => $opts{public_dir} // File::Spec->catdir($root, 'public'),
        cache_dir  => $opts{cache_dir}  // File::Spec->catdir($root, '.lyn-cache'),
        bootstrap  => $opts{bootstrap}  // ( -f File::Spec->catfile($root, 'bootstrap.pl') ? File::Spec->catfile($root, 'bootstrap.pl') : undef ),
        navigation => $opts{navigation} // 'spa',
        dev        => $dev,
        # Studio exposes app internals: on by default only in dev, and only to loopback clients unless studio_remote
        studio        => ($prod ? 0 : defined($opts{studio}) ? ($opts{studio} ? 1 : 0) : $dev),
        studio_remote => $opts{studio_remote} ? 1 : 0,
        admin         => defined($opts{admin})  ? ($opts{admin}  ? 1 : 0) : $dev,
        rpc_path   => $opts{rpc_path}   // '/_lyn/rpc',
        live_path  => $opts{live_path}  // '/_lyn/live',
        title      => $opts{title}      // 'Lyn Perl App',
        port       => $opts{port}       // 8083,
        host       => $opts{host}       // '127.0.0.1',
        # Request hardening limits
        max_body_size     => int($opts{max_body_size}     // 10 * 1024 * 1024),
        max_rpc_batch     => int($opts{max_rpc_batch}     // 25),
        max_live_channels => int($opts{max_live_channels} // 32),
        security_headers  => defined($opts{security_headers}) ? ($opts{security_headers} ? 1 : 0) : 1,
        # JSON bodies for RPC are far smaller than uploads: 1 MiB unless configured
        max_json_body     => int($opts{max_json_body}     // 1024 * 1024),
        # Extra origins (scheme://host[:port]) allowed to send state-changing requests cross-site
        trusted_origins   => ref($opts{trusted_origins}) eq 'ARRAY' ? [ map { lc("$_") =~ s{/+\z}{}r } @{ $opts{trusted_origins} } ] : [],
        # Strict-Transport-Security: off unless enabled (1 = one year, or a full header value); sent only on HTTPS
        hsts              => $opts{hsts},
        # Reverse proxies (addresses or CIDR ranges) whose X-Forwarded-For/-Proto headers are believed
        trusted_proxies   => _proxy_ranges($opts{trusted_proxies}),
        login_path        => $opts{login_path},
        # Microservice RPC signing (`Lyn::Service`): verify signed calls; require them on `--split=api` nodes
        service_secret            => $service_secret,
        require_service_signature => defined($opts{require_service_signature})
            ? ($opts{require_service_signature} ? 1 : 0)
            : ((defined($service_secret) && ($ENV{LYN_SPLIT_ROLE} // '') eq 'api') ? 1 : 0),
    }, $class;
}

# A typo must not silently leave the proxy untrusted, or trust more than was meant
sub _proxy_ranges ($list) {
    return [] unless defined $list;
    die "Lyn::Config: trusted_proxies must be a list of addresses or CIDR ranges\n" unless ref($list) eq 'ARRAY';
    require Lyn::Http::Request;
    for my $range (@$list) {
        my ($net, $len) = split m{/}, $range // '', 2;
        my $bits = Lyn::Http::Request::_ip_bits($net);
        die "Lyn::Config: invalid trusted_proxies entry '" . ($range // '') . "'\n"
            unless defined($bits) && (!defined($len) || ($len =~ /\A\d{1,3}\z/ && $len <= length($bits)));
    }
    return [@$list];
}

sub load ($class, $dir = '.', %overrides) {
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
            for my $k (@SCALAR_KEYS) {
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
    # Explicit overrides win over lyn.json and feed the derived defaults (e.g. `studio` follows `dev`)
    $opts{$_} = $overrides{$_} for keys %overrides;
    my $self = $class->new(%opts);
    $self->{_loaded_from} = [ $dir, {%overrides} ];
    return $self;
}

# Reads lyn.json again into this config (dev hot reload). The mode it runs in (dev, studio, admin, host, port) stays.
sub reload ($self) {
    my $from = $self->{_loaded_from} or return $self;
    my $fresh = ref($self)->load($from->[0], %{ $from->[1] });
    my %keep = map { $_ => 1 } qw(root dev studio studio_remote admin host port _loaded_from);
    $self->{$_} = $fresh->{$_} for grep { !$keep{$_} } keys %$fresh;
    return $self;
}

sub root ($self)       { $self->{root} }
sub ui_dir ($self)     { $self->{ui_dir} }
sub public_dir ($self) { $self->{public_dir} }
sub cache_dir ($self)  { $self->{cache_dir} }
sub bootstrap ($self)  { $self->{bootstrap} }
sub navigation ($self) { $self->{navigation} }
sub dev ($self)        { $self->{dev} }
sub is_production ($self) { Lyn::Env->is_production ? 1 : 0 }
sub studio ($self)     { $self->{studio} }
sub admin ($self)      { $self->{admin} }
sub rpc_path ($self)   { $self->{rpc_path} }
sub live_path ($self)  { $self->{live_path} }
sub title ($self)      { $self->{title} }
sub port ($self)       { $self->{port} }
sub host ($self)       { $self->{host} }
sub studio_remote ($self)     { $self->{studio_remote} }
sub max_body_size ($self)     { $self->{max_body_size} }
sub max_rpc_batch ($self)     { $self->{max_rpc_batch} }
sub max_live_channels ($self) { $self->{max_live_channels} }
sub security_headers ($self)  { $self->{security_headers} }
sub login_path ($self)        { $self->{login_path} }
sub service_secret ($self)    { $self->{service_secret} }
sub require_service_signature ($self) { $self->{require_service_signature} }
sub max_json_body ($self)     { $self->{max_json_body} }
sub trusted_origins ($self)   { $self->{trusted_origins} }
sub hsts ($self)              { $self->{hsts} }
sub trusted_proxies ($self)   { $self->{trusted_proxies} }

1;
