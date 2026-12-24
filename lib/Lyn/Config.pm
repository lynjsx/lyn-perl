package Lyn::Config;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use B ();
use Cwd ();
use File::Basename ();
use File::Find ();
use File::Spec;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Lyn::Env;
use Lyn::SourceFile;

# lyn.json's keys are the same in every Lyn port (docs/project-structure.md). Each has what reads it: the reader gives
# the value to use, or dies with what the value must be. A key with a wrong value is named once, and its default (or
# the value here) is used, so that the other keys still count.
my %KEYS = (
    name       => [ \&_text ],
    sources    => [ \&_sources ],
    pages      => [ \&_pages ],
    components => [ \&_path ],
    extension  => [ \&_extension ],
    public     => [ \&_path ],
    cache      => [ \&_path ],
    navigation => [ \&_navigation ],
    bootstrap  => [ \&_path ],
    database   => [ \&_path ],
    migrations => [ \&_path ],
    port       => [ \&_port ],
    # Lyn Perl's own
    host       => [ \&_text ],
    dev        => [ \&_flag ],
    studio     => [ \&_flag ],
    studio_remote => [ \&_flag, 0 ],
    admin      => [ \&_flag ],
    rpc_path   => [ \&_url_path ],
    live_path  => [ \&_url_path ],
    login_path => [ \&_text ],
    max_body_size     => [ \&_count ],
    max_json_body     => [ \&_count ],
    max_rpc_batch     => [ \&_count ],
    max_live_channels => [ \&_count ],
    # (a wrong value must not switch a protection off)
    security_headers          => [ \&_flag, 1 ],
    require_service_signature => [ \&_flag, 1 ],
    service_secret            => [ \&_text ],
    trusted_origins           => [ \&_names ],
    hsts                      => [ \&_hsts ],
    trusted_proxies           => [ sub { $_[0] } ],    # (new() checks it, and stops the app: see _proxy_ranges)
);

# Keys of earlier versions, still read: [old, new]. One line names the new key.
my @OLD_KEYS = ([ title => 'name' ], [ ui => 'sources' ], [ ui_dir => 'sources' ], [ public_dir => 'public' ], [ cache_dir => 'cache' ]);

# What was said already in this process: a command, or a hot reload, may read lyn.json more than once
my %SAID;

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

    my $at      = sub ($path) { File::Spec->canonpath(File::Spec->file_name_is_absolute($path) ? $path : File::Spec->catfile($root, $path)) };
    my @sources = map { $at->($_) } ref($opts{sources}) eq 'ARRAY' && @{ $opts{sources} } ? @{ $opts{sources} } : $opts{ui_dir} // 'ui';
    my $pages   = $opts{pages_dir} // $opts{pages};
    my $self = bless {
        root       => $root,
        name       => $opts{name} // $opts{title},
        sources    => \@sources,
        ui_dir     => $sources[0],
        # (0 or '': an app without pages, only endpoints)
        pages_dir      => !defined($pages) ? File::Spec->catdir($sources[0], 'pages') : $pages ? $at->($pages) : undef,
        components_dir => $at->($opts{components_dir} // $opts{components} // File::Spec->catdir($sources[0], 'components')),
        public_dir     => $at->($opts{public_dir} // $opts{public} // 'public'),
        cache_dir      => $at->($opts{cache_dir}  // $opts{cache}  // '.lyn-cache'),
        cache_written  => $opts{cache_dir}  // $opts{cache}  // '.lyn-cache',
        migrations_dir => $at->($opts{migrations_dir} // $opts{migrations} // File::Spec->catdir('database', 'migrations')),
        database   => defined($opts{database}) && length($opts{database}) ? $at->($opts{database}) : undef,
        bootstrap  => undef,
        extension  => $opts{extension}  // Lyn::SourceFile->default_extension,
        navigation => $opts{navigation} // 'spa',
        dev        => $dev,
        # Studio exposes app internals: on by default only in dev, and only to loopback clients unless studio_remote
        studio        => ($prod ? 0 : defined($opts{studio}) ? ($opts{studio} ? 1 : 0) : $dev),
        studio_remote => $opts{studio_remote} ? 1 : 0,
        admin         => defined($opts{admin})  ? ($opts{admin}  ? 1 : 0) : $dev,
        rpc_path   => $opts{rpc_path}   // '/_lyn/rpc',
        live_path  => $opts{live_path}  // '/_lyn/live',
        title      => $opts{title}      // $opts{name},
        port       => $opts{port}       // 8080,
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
        problems => $opts{problems} // [],
        notices  => $opts{notices}  // [],
        fatal    => $opts{fatal},
    }, $class;
    $self->_find_bootstrap($opts{bootstrap}, $at) unless defined $self->{fatal};
    return $self;
}

# The file every entry point runs first: the one asked for, or app/boot.pl, or bootstrap.pl (its old place)
sub _find_bootstrap ($self, $asked, $at) {
    if (defined $asked) {
        my $path = $at->($asked);
        # (without its sign-in and access rules an app must not start)
        $self->{fatal} = "the bootstrap file $path doesn't exist" unless -f $path;
        return $self->{bootstrap} = $path;
    }
    my ($new, $old) = (File::Spec->catfile($self->{root}, 'app', 'boot.pl'), File::Spec->catfile($self->{root}, 'bootstrap.pl'));
    if (-f $old) {
        push @{ $self->{notices} }, -f $new
            ? 'bootstrap.pl is not run: app/boot.pl is. Move what it does there, or name it in lyn.json ("bootstrap": "bootstrap.pl")'
            : 'bootstrap.pl is now app/boot.pl (the old place still works; "bootstrap": "bootstrap.pl" in lyn.json keeps it)';
    }
    return $self->{bootstrap} = -f $new ? $new : -f $old ? $old : undef;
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
    %opts = (%opts, _read_file($json_path)) if -f $json_path;
    # Explicit overrides win over lyn.json and feed the derived defaults (e.g. `studio` follows `dev`)
    $opts{$_} = $overrides{$_} for keys %overrides;
    Lyn::Env->built(_was_built($root, $opts{cache_dir} // $opts{cache} // '.lyn-cache'));
    my $self = $class->new(%opts);
    $self->{_loaded_from} = [ $dir, {%overrides} ];
    $self->_say_once;
    return $self;
}

# Whether `lynp build` compiled this app, and neither `lynp serve` runs it nor its .env says where it is (app/boot.pl reads
# that file only later)
our $DEV_SERVER = 0;
sub _was_built ($root, $cache) {
    return 0 if $DEV_SERVER;
    my $dir = File::Spec->file_name_is_absolute($cache) ? $cache : File::Spec->catfile($root, $cache);
    opendir my $dh, $dir or return 0;
    return 0 unless grep { /\ALyn_Compiled_M_[0-9]+_[0-9a-f]+\.pm\z/ } readdir $dh;
    open my $env, '<:raw', File::Spec->catfile($root, '.env') or return 1;
    return (grep { /\A\s*(?:export\s+)?(?:LYN_ENV|APP_ENV)\s*=\s*\S/ } <$env>) ? 0 : 1;
}

# The app's folder: $dir, or the nearest one above it with a lyn.json. An app from before lyn.json, or one whose app.psgi
# says it all, is where its files are. undef when there is no app.
sub find_root ($class, $dir) {
    my $at = Cwd::realpath($dir) // return undef;
    return $dir if -f File::Spec->catfile($at, 'lyn.json');
    return $dir if grep { -f File::Spec->catfile($at, split m{/}) } qw(app.psgi app/boot.pl bootstrap.pl);
    return $dir if grep { -d "$at/$_" && _holds_source("$at/$_") } qw(ui);
    while ((my $up = File::Basename::dirname($at)) ne $at) {
        $at = $up;
        return $at if -f File::Spec->catfile($at, 'lyn.json');
    }
    return undef;
}

sub _holds_source ($dir) {
    my $found = 0;
    File::Find::find({ no_chdir => 1, wanted => sub { $found = 1 if !$found && Lyn::SourceFile->is($_) && -f } }, $dir);
    return $found;
}

# What lyn.json sets, as options of new(). A wrong key is left out and named in `problems` (docs/project-structure.md).
sub _read_file ($path) {
    open my $fh, '<:raw', $path or die "Cannot read $path: $!\n";
    my $raw = do { local $/; <$fh> } // '';
    close $fh;
    $raw =~ s/\A\xEF\xBB\xBF//;
    my $cfg = eval { JSON::PP->new->utf8(1)->decode($raw) };
    if (my $err = $@) {
        $err =~ s/ at \S+ line \d+\.?\s*\z//;
        my $line = $err =~ /character offset (\d+)/ ? 1 + (substr($raw, 0, $1) =~ tr/\n//) : undef;
        die "$path isn't valid JSON" . ($line ? " (line $line)" : '') . ": $err\n";
    }
    die "$path must hold a JSON object, such as {\"name\": \"My app\"}\n" unless ref($cfg) eq 'HASH';

    my (%opts, @problems, @notices, $fatal);
    for my $pair (@OLD_KEYS) {
        my ($old, $new) = @$pair;
        next unless exists $cfg->{$old};
        my $value = delete $cfg->{$old};
        push @notices, "lyn.json: \"$old\" is now \"$new\"" . (exists $cfg->{$new} ? ", which is there too: \"$old\" isn't used" : '');
        $cfg->{$new} //= $new eq 'sources' && !ref($value) && defined($value) ? [$value] : $value;
        $opts{_said_as}{$new} //= $old;
    }
    for my $key (sort keys %KEYS) {
        next unless exists $cfg->{$key};
        my $value = $cfg->{$key};
        next if !defined($value) || (_is_text($value) && $value eq '');    # not set
        my ($read, $instead) = @{ $KEYS{$key} };
        my $got = eval { [ $read->($value) ] };
        if ($got) {
            $opts{$key} = $got->[0];
            next;
        }
        my $must = $@ =~ s/\s+\z//r;
        my $said = ($opts{_said_as} // {})->{$key} // $key;
        my $what = "\"$said\" must be $must, not " . _shown($value);
        my $stop = $key eq 'bootstrap' || $key eq 'sources';
        push @problems, {
            message => "lyn.json: $what" . ($stop ? '' : defined($instead) ? ($instead ? '. It stays on.' : '. It stays off.') : '. The default is used.'),
            line    => _line_of($raw, $said),
        };
        $fatal //= $problems[-1]{message} if $stop;
        die "Lyn::Config: $what\n" if $key eq 'service_secret';    # (without it, calls between services aren't checked)
        $opts{$key} = $instead if defined $instead;
    }
    delete $opts{_said_as};
    return (%opts, problems => \@problems, notices => \@notices, fatal => $fatal);
}

# Problems and old names go to this terminal or the server's log, each once
sub _say_once ($self) {
    for my $line ((map { $_->{message} } @{ $self->{problems} }), @{ $self->{notices} }) {
        next if $SAID{"$self->{root}\0$line"}++;
        my $text = $line;
        utf8::encode($text) if utf8::is_utf8($text);
        warn "$text\n";
    }
    return;
}

sub _shown ($value) {
    my $text = JSON::PP->new->allow_nonref(1)->canonical(1)->encode($value);
    return length($text) > 60 ? substr($text, 0, 60) . '...' : $text;
}

# The line a key is on, for `lynp check` and Studio
sub _line_of ($raw, $key) {
    return $raw =~ /"\Q$key\E"\s*:/ ? 1 + (substr($raw, 0, $-[0]) =~ tr/\n//) : 1;
}

# ------------------------------------------------------------------------------------------------
# Readers of values: the value to use, or die with what it must be

sub _is_text ($v) { return !ref($v) && defined($v) && B::svref_2object(\$v)->FLAGS & B::SVf_POK }

sub _text ($v) {
    die "text\n" unless _is_text($v) && $v !~ /\0/;
    return $v =~ /\S/ ? $v =~ s/\A\s+|\s+\z//gr : $v;
}

# A file or folder: bytes, as the file system has them
sub _path ($v) {
    my $path = eval { _text($v) } // die "the name of a file or folder\n";
    utf8::encode($path);
    return $path;
}

sub _url_path ($v) {
    die "a path that starts with /\n" unless _is_text($v) && $v =~ m{\A/[^\s?#]*\z};
    return $v;
}

sub _pages ($v) {
    return 0 if _is_bool($v) && !$v;
    die "a folder, or false for none\n" unless _is_text($v);
    return _path($v);
}

# (an object's keys: ports whose folders have a namespace write {"ui": "App\\Ui"})
sub _sources ($v) {
    my @list = ref($v) eq 'ARRAY' ? @$v : ref($v) eq 'HASH' ? sort keys %$v : ();
    die "a list of folders, such as [\"ui\"]\n" if !@list || grep { !_is_text($_) || !/\S/ || /\0/ } @list;
    return [ map { _path($_) } @list ];
}

sub _navigation ($v) {
    return $v if _is_text($v) && ($v eq 'spa' || $v eq 'mpa');
    return 'mpa' if _is_text($v) && $v eq 'ssr';    # (its name in other ports before)
    die "\"spa\" or \"mpa\"\n";
}

sub _extension ($v) {
    die join(' or ', map { "\"$_\"" } Lyn::SourceFile->extensions) . "\n" unless _is_text($v) && Lyn::SourceFile->is_extension($v);
    return $v;
}

sub _is_bool ($v) { return blessed($v) && $v->isa('JSON::PP::Boolean') }

sub _flag ($v) {
    return $v ? 1 : 0 if _is_bool($v) || (!ref($v) && $v =~ /\A[01]\z/);
    die "true or false\n";
}

sub _count ($v) {
    die "a whole number, 0 or more\n" unless !ref($v) && $v =~ /\A[0-9]{1,15}\z/;
    return int($v);
}

sub _port ($v) {
    die "a port number (1 to 65535)\n" unless !ref($v) && $v =~ /\A[0-9]{1,5}\z/ && $v >= 1 && $v <= 65_535;
    return int($v);
}

sub _names ($v) {
    die "a list of texts\n" if ref($v) ne 'ARRAY' || grep { !_is_text($_) } @$v;
    return [@$v];
}

sub _hsts ($v) {
    return $v ? 1 : 0 if _is_bool($v) || (!ref($v) && $v =~ /\A[01]\z/);
    die "true, false or the header's value\n" unless _is_text($v);
    return $v;
}

# Reads lyn.json again into this config (dev hot reload). The mode it runs in (dev, studio, admin, host, port) stays.
sub reload ($self) {
    my $from = $self->{_loaded_from} or return $self;
    my $fresh = ref($self)->load($from->[0], %{ $from->[1] });
    my %keep = map { $_ => 1 } qw(root dev studio studio_remote admin host port _loaded_from);
    $self->{$_} = $fresh->{$_} for grep { !$keep{$_} } keys %$fresh;
    return $self;
}

# Why the app can't start with this configuration, or undef
sub fatal ($self)    { $self->{fatal} }
# What is wrong in lyn.json: [{ message, line }]. The command line names each once; `lynp check` and `cache` fail.
sub problems ($self) { $self->{problems} }
# Old names that still work, a line for each
sub notices ($self)  { $self->{notices} }

sub root ($self)       { $self->{root} }
sub name ($self)       { $self->{name} }
# The folders whose source files (Lyn::SourceFile) are the app's: "sources", and the pages and components folders wherever they are
sub source_dirs ($self) {
    my @dirs;
    for my $dir (@{ $self->{sources} }, grep { defined } @$self{qw(pages_dir components_dir)}) {
        push @dirs, $dir unless grep { $dir eq $_ || index($dir, "$_/") == 0 } @dirs;
    }
    return @dirs;
}
sub ui_dir ($self)     { $self->{ui_dir} }
sub pages_dir ($self)  { $self->{pages_dir} }
sub components_dir ($self) { $self->{components_dir} }
# What the generators call a new source file (without the dot)
sub extension ($self)  { $self->{extension} }
sub migrations_dir ($self) { $self->{migrations_dir} }
sub database ($self)   { $self->{database} }
sub public_dir ($self) { $self->{public_dir} }
sub cache_dir ($self)  { $self->{cache_dir} }
# As lyn.json has it, for messages
sub cache_as_written ($self) { $self->{cache_written} }
sub bootstrap ($self)  { $self->{bootstrap} }
sub navigation ($self) { $self->{navigation} }
sub dev ($self)        { $self->{dev} }
sub is_production ($self) { Lyn::Env->is_production ? 1 : 0 }
sub studio ($self)     { $self->{studio} }
sub admin ($self)      { $self->{admin} }
sub rpc_path ($self)   { $self->{rpc_path} }
sub live_path ($self)  { $self->{live_path} }
# The <title> of a page that sets none: lyn.json's name, or .env's APP_NAME, or the folder's name
sub title ($self) {
    my $title = $self->{title} // Lyn::Env->get('APP_NAME');
    return $title if defined $title && $title =~ /\S/;
    my $folder = File::Basename::basename($self->{root});
    utf8::decode($folder);
    return $folder;
}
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
