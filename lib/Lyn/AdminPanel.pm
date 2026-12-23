package Lyn::AdminPanel;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use B ();
use B::Deparse ();
use Digest::SHA ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Time::HiRes qw(time);

use Lyn;
use Lyn::Admin;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Dev::Body;
use Lyn::Dev::Mask;
use Lyn::Dev::PortInfo;
use Lyn::Dev::Ui;
use Lyn::Env;
use Lyn::Errors;
use Lyn::Permissions;
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::ServerRegistry;
use Lyn::Dev::ErrorPage;
use Lyn::Http::LocalVisitor;
use Lyn::Http::Request;
use Lyn::Http::Response;
use Lyn::Text;

use constant {
    PREFIX      => '/_lyn/admin',
    HEADER      => 'X-Lyn-Admin',
    HOSTS_ENV   => 'LYN_ADMIN_HOSTS',
    COOKIE_NAME => 'lyn_admin_session',
    RBAC_ABILITY => 'admin.rbac',
};

my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1)->convert_blessed(1);
my %LOGIN_BUCKETS;      # client address => times of its attempts
my %ACCOUNT_BUCKETS;    # account => times of failed attempts
my %KNOWN_ADDRESSES;    # "account address" => when it signed in there
my $DUMMY_HASH;

# Roles that administer everything, for the dev sign-in list and for managing roles and permissions
my %ADMIN_ROLES = map { $_ => 1 } qw(admin super superadmin super_admin owner);

use constant {
    LOGIN_PER_ADDRESS => 10,     # attempts per client address in a minute
    # Attempts per account in 5 minutes, from addresses that haven't signed in to it in the last 30 days: those
    # aren't held up by the others, or anybody could lock an administrator out by guessing
    LOGIN_PER_ACCOUNT => 20,
    ACCOUNT_WINDOW    => 300,
    KNOWN_SECONDS     => 30 * 86_400,
    MAX_LOGIN_BODY    => 65_536,
};

sub reset_rate_limits ($class = __PACKAGE__) {
    %LOGIN_BUCKETS   = ();
    %ACCOUNT_BUCKETS = ();
    %KNOWN_ADDRESSES = ();
    return 1;
}

sub has_env_credentials ($class = __PACKAGE__) {
    for my $k (qw(LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_PASSWORD)) {
        my $v = Lyn::Env->get($k);
        return 1 if defined($v) && $v =~ /\S/;
    }
    return 0;
}

sub new ($class, %opts) {
    my $project = $opts{project} // die "Lyn::AdminPanel requires project => \$project\n";
    my $raw_prefix = $opts{prefix} // PREFIX;
    $raw_prefix =~ s{\A/+|/+ \z}{}gx;
    my $prefix = length($raw_prefix) ? "/$raw_prefix" : PREFIX;

    return bless {
        project            => $project,
        title              => $opts{title} // do { my $name = $project->config->name // ''; length($name) ? "$name Admin" : 'Lyn Admin' },
        guard              => $opts{guard},
        ability            => $opts{ability},
        authenticate       => $opts{authenticate},
        built_in_login     => exists($opts{built_in_login}) ? ($opts{built_in_login} ? 1 : 0) : 1,
        require_login      => exists($opts{require_login}) ? (defined($opts{require_login}) ? ($opts{require_login} ? 1 : 0) : undef) : undef,
        auto_discover      => exists($opts{auto_discover}) ? ($opts{auto_discover} ? 1 : 0) : 1,
        include_all        => $opts{include_all} ? 1 : 0,
        allow_loopback_dev => $opts{allow_loopback_dev} ? 1 : 0,
        allowed_hosts      => ref($opts{allowed_hosts}) eq 'ARRAY' ? [ @{ $opts{allowed_hosts} } ] : [],
        prefix             => $prefix,
        rpc_path           => $opts{rpc_path} // $project->config->rpc_path // '/_lyn/rpc',
        studio_url         => $opts{studio_url},
    }, $class;
}

sub prefix ($self) { $self->{prefix} }

sub handles ($self, $path) {
    my $p = $self->{prefix};
    return ($path eq $p || index($path, "$p/") == 0) ? 1 : 0;
}

sub decode_admin_cookie ($class_or_self, $req) {
    my $hdr = $req->header('cookie') // '';
    my $cname = COOKIE_NAME;
    if ($hdr =~ /(?:^|;\s*)\Q$cname\E=([^;]+)/) {
        my $token = $1;
        my $seen  = $req->{_lyn_admin_session};    # the account is read once per request
        return $seen->{data} if $seen && $seen->{token} eq $token;
        my $data = Lyn::Auth->decode_session($token, purpose => 'lyn.admin');
        $data = (ref($data) eq 'HASH' && $data->{_lyn_admin}) ? _current_account($class_or_self, $data, $req) : undef;
        $req->{_lyn_admin_session} = { token => $token, data => $data };
        return $data;
    }
    return undef;
}

# Whether the console lists this endpoint or server function because it is meant for it: with admin(...), or by its name or path
sub is_console_item ($self, $entry, $path = undef) {
    return ref($entry->{admin}) eq 'HASH' ? !$entry->{admin}{hidden} : $self->{auto_discover} && _matches_admin_convention($entry, $path) ? 1 : 0;
}

# Who is signed in to the console, when the request may use it
sub console_user ($self, $req) {
    my $user = $self->_admin_session_user($req) // return undef;
    return defined($self->_access_error($req, 1)) ? undef : $user;
}

# The signed-in account as it is now, or undef when it may no longer use this session. The token alone would keep
# a removed or demoted administrator in for as long as it lasts, and survive a password change.
#   _src db:  the users row, read again: it must exist and have the password it had at login
#   _src env: LYN_ADMIN_PASSWORD(_HASH) must be unchanged
#   _src dev: the quick sign-in, which asked for no password: only while it could be made again right now (at this
#             computer, in development, with nothing else that says who may come in), by an account that is an administrator
#             and has the role and the password it had then
#   _src app, and tokens from before there were marks: accounts of the app's `authenticate` callback, while there is one
#             (Lyn::Auth->revoke_user_sessions($id) ends them)
sub _current_account ($panel, $data, $req) {
    my $src = $data->{_src} // 'app';
    if ($src eq 'app') {
        return !ref($panel) || defined($panel->{authenticate}) ? $data : undef;
    }
    if ($src eq 'db') {
        my $row = eval { Lyn::Db->table(Lyn::Auth->table_name)->where(Lyn::Auth->id_column, $data->{id})->first };
        return undef unless ref($row) eq 'HASH'
            && Lyn::Auth->secure_compare(_fingerprint('db', _stored_password($row)), $data->{_fp} // '');
        return { %$data, %{ _normalize_user($row) } };
    }
    if ($src eq 'env') {
        return Lyn::Auth->secure_compare(_env_fingerprint(), $data->{_fp} // '') ? $data : undef;
    }
    return undef unless $src eq 'dev' && ref($panel) && $panel->_may_sign_in_quickly($req);
    my $acc = eval { Lyn::Auth->find_account(id => $data->{id}) } // return undef;    # (also while the database is down)
    return undef unless $ADMIN_ROLES{ lc(_trim($acc->{role} // '')) } && Lyn::Auth->secure_compare(_quick_fingerprint($acc), $data->{_fp} // '');
    return { %$data, %{ _normalize_user($acc) } };
}

# What a quick sign-in's session is worth nothing without: the account as it was
sub _quick_fingerprint ($acc) {
    my $id  = _account_id($acc);
    my $row = eval { Lyn::Db->table(Lyn::Auth->table_name)->where(Lyn::Auth->id_column, $id)->first };
    return _fingerprint('dev', $id, $acc->{role}, ref($row) eq 'HASH' ? _stored_password($row) : undef);
}

sub _stored_password ($row) {
    return $row->{ Lyn::Auth->password_column } // $row->{password_hash} // $row->{password};
}

sub _fingerprint ($kind, @parts) {
    my $text = join("\0", 'lyn.admin.fp', $kind, map { $_ // '' } @parts);
    utf8::encode($text);
    return substr(Digest::SHA::hmac_sha256_hex($text, Lyn::Auth->secret), 0, 32);
}

sub _env_fingerprint () {
    return _fingerprint('env', map { Lyn::Env->get($_) } qw(LYN_ADMIN_EMAIL LYN_ADMIN_USER LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_PASSWORD));
}

# $middleware runs a call inside its named middleware: sub ($names, $call) (Lyn::Http::App has them)
sub handle ($self, $req, $middleware = undef) {
    my $sub = substr($req->path, length($self->{prefix}));
    my $is_api = (index($sub, '/api/') == 0) ? 1 : 0;

    # Always enforce Host allow-list & loopback peer before login endpoints too
    if (my $host_err = $self->_host_error($req)) {
        return _with_security_headers($host_err);
    }
    if ($self->{allow_loopback_dev} && !$self->_has_explicit_security) {
        my $refused = _not_local_error($req);
        return _with_security_headers($refused) if $refused;
    }

    # Built-in login page and auth endpoints
    if ($sub eq '/login') {
        if ($req->method ne 'GET' && $req->method ne 'HEAD') {
            return _with_security_headers(Lyn::Http::Response->json(
                { error => 'Method Not Allowed' },
                status  => 405,
                headers => { 'Allow' => 'GET, HEAD' },
            ));
        }
        my $html = $req->method eq 'HEAD' ? '' : $self->_render_login_html($req);
        return _with_security_headers(Lyn::Http::Response->html($html));
    }

    if ($sub eq '/api/login' || $sub eq '/api/logout' || $sub eq '/api/dev-login') {
        if (my $call_err = $self->_require_admin_call($req)) {
            return _with_security_headers($call_err);
        }
        my $action = $sub eq '/api/login' ? '_api_login' : $sub eq '/api/dev-login' ? '_api_dev_login' : '_api_logout';
        return _with_security_headers($self->_answer($req, sub { $self->$action($req) }));
    }

    if (my $refused = $self->_access_error($req, $is_api)) {
        return _with_security_headers($refused);
    }

    if ($sub eq '' || $sub eq '/') {
        if ($req->method ne 'GET' && $req->method ne 'HEAD') {
            return _with_security_headers(Lyn::Http::Response->json(
                { error => 'Method Not Allowed' },
                status  => 405,
                headers => { 'Allow' => 'GET, HEAD' },
            ));
        }
        my $html = $req->method eq 'HEAD' ? '' : $self->_render_html();
        return _with_security_headers(Lyn::Http::Response->html($html));
    }

    if ($is_api) {
        if (my $call_err = $self->_require_admin_call($req)) {
            return _with_security_headers($call_err);
        }
        my $action = substr($sub, 5);
        return _with_security_headers($self->_handle_api($action, $req, $middleware));
    }

    return _with_security_headers(Lyn::Http::Response->text('Not Found', status => 404));
}

# -----------------------------------------------------------------------------
# Discovery

sub discover ($self, $filter_by_user = 0, $active_user = undef) {
    my $proj = $self->{project};
    $proj->reload_if_changed if $proj->config->dev;

    my (@items, %handlers, %seen_fn);
    # An item whose permission can't be looked up (the database is down) is left out, and the others are listed
    my $unread;
    my $listed = sub ($item) {
        return 1 unless $filter_by_user && length($item->{ability} // '');
        return 0 if $unread;
        my $may = eval { $self->_can_user_access_item($item, $active_user) };
        return $may if defined $may;
        $unread = 1;
        Lyn::Dev::ErrorPage->log('admin console', $@);
        return 0;
    };

    # 1. HTTP Endpoints (`route(...)` on lowercase subs)
    for my $ep (@{ $proj->endpoints // [] }) {
        $seen_fn{ lc($ep->{name}) } = 1;
        my $method = uc(($ep->{methods} && @{ $ep->{methods} }) ? $ep->{methods}[0] : 'GET');
        my $built = $self->_inspect_entry(
            kind     => 'endpoint',
            entry    => $ep,
            method   => $method,
            path     => $ep->{pattern},
            placeholders => $ep->{params} // [],
            fn_params    => $ep->{fn_params} // [],
        );
        next unless defined $built;
        next unless $listed->($built);
        push @items, $built;
        $handlers{ $built->{id} } = {
            sub         => $ep->{sub},
            params      => $ep->{fn_params} // [],
            auth        => $ep->{auth},
            permissions => $ep->{permissions} // [],
            rate_limit  => $ep->{rate_limit},
            middleware  => $ep->{middleware},
            meta        => $built,
        };
    }

    # 2. Public Server Functions (RPCs on `/_lyn/rpc`)
    for my $fn (@{ $proj->server_registry->all // [] }) {
        next if $seen_fn{ lc($fn->{name}) }++;
        my $built = $self->_inspect_entry(
            kind      => 'rpc',
            entry     => $fn,
            method    => 'POST',
            fn_params => $fn->{params} // [],
        );
        next unless defined $built;
        next unless $listed->($built);
        push @items, $built;
        $handlers{ $built->{id} } = {
            sub         => $fn->{code},
            params      => $fn->{params} // [],
            auth        => $fn->{auth},
            permissions => $fn->{permissions} // [],
            rate_limit  => $fn->{rate_limit},
            middleware  => $fn->{middleware},
            param_types => $fn->{param_types},
            meta        => $built,
        };
    }

    # 3. Admin-only functions of source files (annotated with `admin(...)`, NOT routes, NOT called by JSX)
    for my $fname (sort keys %{ $proj->admin_functions // {} }) {
        next if $seen_fn{ lc($fname) }++;
        my $fn = $proj->admin_functions->{$fname};
        next unless defined $fn->{admin};
        my $built = $self->_inspect_entry(
            kind      => 'admin_rpc',
            entry     => $fn,
            method    => 'POST',
            fn_params => $fn->{params} // [],
        );
        next unless defined $built;
        next unless $listed->($built);
        push @items, $built;
        $handlers{ $built->{id} } = {
            sub         => $fn->{sub},
            params      => $fn->{params} // [],
            auth        => $fn->{auth},
            permissions => $fn->{permissions} // [],
            rate_limit  => $fn->{rate_limit},
            middleware  => $fn->{middleware},
            param_types => $fn->{param_types},
            meta        => $built,
        };
    }

    # 4. Programmatically registered handlers via `Lyn::Admin->register(...)`
    my $registered = Lyn::Admin->registered;
    for my $reg_id (sort keys %$registered) {
        my $entry = $registered->{$reg_id};
        my $meta  = $entry->{meta};
        next if $meta->hidden;
        my $reg_params = _params_for_registered($entry);
        my $item = $self->_build_item(
            id           => "registered:$reg_id",
            kind         => 'admin_rpc',
            fn           => $reg_id,
            admin        => $meta,
            method       => 'POST',
            path         => undef,
            placeholders => [],
            fn_params    => $reg_params,
            auth         => undef,
            permissions  => [],
            doc          => '',
            source       => $self->_rel_source($entry->{file}, $entry->{line}),
            discovery    => 'registered',
        );
        next unless $listed->($item);
        push @items, $item;
        $handlers{ $item->{id} } = {
            sub         => $entry->{handler},
            params      => $reg_params,
            auth        => undef,
            permissions => [],
            rate_limit  => undef,
            meta        => $item,
            registered  => 1,
        };
    }

    @items = sort {
        $a->{order} <=> $b->{order}
        || lc($a->{title}) cmp lc($b->{title})
        || $a->{id} cmp $b->{id}
    } @items;

    # Aggregate groups with metadata from Lyn::Admin->group() and item groupOrder
    my $reg_groups = Lyn::Admin->groups;
    my %group_map;
    for my $item (@items) {
        my $key = lc($item->{group});
        my $reg = $reg_groups->{$key};
        if (!exists $group_map{$key}) {
            my $gname = $reg ? $reg->{name} : $item->{group};
            $group_map{$key} = {
                name        => $gname,
                slug        => '',
                icon        => $reg ? ($reg->{icon} // '') : '',
                order       => $reg ? $reg->{order} : ($item->{groupOrder} // $item->{order}),
                description => $reg ? ($reg->{description} // '') : '',
                count       => 0,
                types       => {},
            };
        } elsif (!$reg && defined($item->{groupOrder}) && $item->{groupOrder} < $group_map{$key}{order}) {
            $group_map{$key}{order} = $item->{groupOrder};
        }
        $group_map{$key}{count}++;
        $group_map{$key}{types}{ $item->{type} }++;
    }

    my @groups = sort {
        $a->{order} <=> $b->{order}
        || lc($a->{name}) cmp lc($b->{name})
    } values %group_map;

    # A slug is the tab's address: two groups never share one ("R&D" and "R D"), and these are the page's own tabs
    my %taken = map { $_ => 1 } qw(overview rbac docs);
    for my $group (@groups) {
        my $slug = my $base = _slugify($group->{name});
        for (my $n = 2; $taken{$slug}++; $n++) { $slug = "$base-$n" }
        $group->{slug} = $slug;
    }
    $_->{groupSlug} = $group_map{ lc $_->{group} }{slug} for @items;

    return {
        groups   => \@groups,
        items    => \@items,
        handlers => \%handlers,
    };
}

# A signature compiles into an op near the start of the sub that a sub reading @_ itself doesn't have:
# `argcheck` (followed by `argelem`s), or from Perl 5.44 a single `multiparam`
sub _has_signature ($code) {
    my $op = eval { B::svref_2object($code)->START };
    for (1 .. 8) {
        last unless $op && $$op;
        return 1 if $op->name =~ /\A(?:argcheck|multiparam)\z/;
        $op = $op->next;
    }
    return 0;
}

# The named scalar parameters of a signatured sub, read from its deparsed text. B::Deparse renders a signature
# as the assignments it compiles into, `my $x = $_[0];` and `my $y = @_ >= 2 ? $_[1] : 'd';`: up to Perl 5.38
# inside a leading `do { ... };` block; from 5.40 straight in the body, with `@_ > 1` for `@_ >= 2`, and with
# no `;` between the last one and the next statement (`... : 'd'use strict;`). Slurpy params are left out.
sub _inspect_coderef_params ($code) {
    return [] unless ref($code) eq 'CODE' && _has_signature($code);
    my $text = eval { B::Deparse->new->coderef2text($code) } // '';
    return [] unless length($text);

    my %by_idx;
    for my $line (split /\n/, $text) {
        next if $line =~ /\A\s*(?:\{|do\s*\{|BEGIN\s*\{|(?:use|no)\s+[a-z][\w:]*\b[^;]*;|die\s+sprintf\(.*\bToo (?:many|few) arguments)/;
        if ($line =~ /\A\s*my\s+\$([A-Za-z_]\w*)\s*=\s*\@_\s*(>=|>)\s*\d+\s*\?\s*\$_\[(\d+)\]\s*:\s*(.*)\z/) {
            $by_idx{ int($3) } = { sigil => '$', name => $1, default => _signature_default($4), optional => 1 };
        } elsif ($line =~ /\A\s*my\s+\$([A-Za-z_]\w*)\s*=\s*\$_\[(\d+)\]/) {
            $by_idx{ int($2) } = { sigil => '$', name => $1, default => undef, optional => 0 };
        } elsif ($line !~ /\A\s*my\s+[\@\%][A-Za-z_]\w*\s*=\s*\@_\b/) {
            last;    # the end of the signature
        }
    }
    return [ map { $by_idx{$_} } sort { $a <=> $b } keys %by_idx ];
}

# The default's source text: a literal when it is one (so text Deparse ran into it is dropped), else up to `;`.
sub _signature_default ($rest) {
    return $1 if $rest =~ m{\A(
          '(?:[^'\\]|\\.)*'
        | "(?:[^"\\]|\\.)*"
        | -?(?:\d[\d_]*(?:\.\d+)?(?:[eE][-+]?\d+)?)
        | undef
        | \[[^\[\]]*\]
        | \{[^{}]*\}
    )}xs;
    $rest =~ s/;?\s*\}?;?\s*\z//;
    $rest =~ s/(?<=[\w'")\]}])(?:use|no)\s+[A-Za-z].*\z//s;    # a pragma Deparse ran into the default
    return $rest;
}

sub _params_for_registered ($entry) {
    if (ref($entry->{params}) eq 'ARRAY') {
        return [ map {
            ref($_) eq 'HASH'
                ? { sigil => '$', name => $_->{name}, default => $_->{default}, optional => $_->{optional} // (defined($_->{default}) ? 1 : 0) }
                : { sigil => '$', name => "$_", default => undef, optional => 0 }
        } @{ $entry->{params} } ];
    }
    my $reflected = _inspect_coderef_params($entry->{handler});
    return $reflected if @$reflected;
    # Derive params from `fields => { ... }` keys if declared
    my $fields = $entry->{meta}->fields // {};
    return [ map {
        my $f = $fields->{$_} // {};
        {
            sigil    => '$',
            name     => $_,
            default  => exists($f->{default}) ? $f->{default} : undef,
            optional => (exists($f->{required}) ? !$f->{required} : exists($f->{default})) ? 1 : 0,
        }
    } sort keys %$fields ];
}

sub _inspect_entry ($self, %opts) {
    my $kind  = $opts{kind};
    my $entry = $opts{entry};
    my $fname = $entry->{name};
    my $path  = $opts{path};
    my $method = $opts{method} // 'POST';

    my $id = $kind eq 'endpoint'
        ? "endpoint:$method:$path"
        : "$kind:$fname";
    my $source = $self->_rel_source($entry->{file}, $entry->{line});

    if (ref($entry->{admin}) eq 'HASH') {
        my $adm = Lyn::Admin->new(%{ $entry->{admin} });
        return undef if $adm->hidden;
        return $self->_build_item(
            id           => $id,
            kind         => $kind,
            fn           => $fname,
            admin        => $adm,
            method       => $method,
            path         => $path,
            placeholders => $opts{placeholders} // [],
            fn_params    => $opts{fn_params}    // [],
            auth         => $entry->{auth},
            permissions  => $entry->{permissions} // [],
            doc          => $entry->{doc} // '',
            source       => $source,
            discovery    => 'attribute',
            attributes   => Lyn::Dev::PortInfo->annotations($entry),
        );
    }

    return undef if $kind eq 'admin_rpc';
    if (!$self->{include_all} && !($self->{auto_discover} && _matches_admin_convention($entry, $path))) {
        return undef;
    }

    my $inferred = _infer_admin_meta($entry, $method, $path, $opts{fn_params} // []);
    return $self->_build_item(
        id           => $id,
        kind         => $kind,
        fn           => $fname,
        admin        => $inferred,
        method       => $method,
        path         => $path,
        placeholders => $opts{placeholders} // [],
        fn_params    => $opts{fn_params}    // [],
        auth         => $entry->{auth},
        permissions  => $entry->{permissions} // [],
        doc          => $entry->{doc} // '',
        source       => $source,
        discovery    => _matches_admin_convention($entry, $path) ? 'convention' : 'all',
        attributes   => Lyn::Dev::PortInfo->annotations($entry),
    );
}

sub _matches_admin_convention ($entry, $path) {
    if (defined $path) {
        my $p = lc($path);
        return 1 if $p eq '/admin' || index($p, '/admin/') == 0 || $p eq '/api/admin'
                 || index($p, '/api/admin/') == 0 || index($p, '/admin/') >= 0;
    }
    my $short = lc($entry->{name} // '');
    return 1 if index($short, 'admin_') == 0;
    if (ref($entry->{auth}) eq 'HASH' && defined($entry->{auth}{ability})) {
        return 1 if index(lc($entry->{auth}{ability}), 'admin') >= 0;
    }
    return 0;
}

sub _infer_admin_meta ($entry, $method, $path, $fn_params) {
    my $short = $entry->{name} // 'action';
    my $group = 'General';
    if (defined $path) {
        my @segs = grep { length($_) && $_ !~ /\A[:{*]/ } split m{/}, $path;
        while (@segs && (lc($segs[0]) eq 'api' || lc($segs[0]) eq 'admin')) {
            shift @segs;
        }
        $group = _humanize($segs[0]) if @segs;
    }

    my $lower = lc($short);
    my ($has_params, $has_upload) = (0, 0);
    for my $p (@$fn_params) {
        my $pn = lc($p->{name} // '');
        next if $pn eq 'req' || $pn eq 'request';
        $has_params = 1;
        $has_upload = 1 if $pn eq 'file' || $pn eq 'csv_file' || $pn eq 'upload';
    }

    my $type;
    if (($has_upload && ($lower . ' ' . lc($path // '')) =~ /(?:import|csv|bulk)/)
        || $lower =~ /\A(?:import_|csv_import|bulk_import)/) {
        $type = Lyn::Admin::IMPORT;
    } elsif ($lower =~ /(?:stats|metrics|kpi|summary|overview|counts)/) {
        $type = Lyn::Admin::STATS;
    } elsif ($lower =~ /(?:audit|log|logs|activity|activities|events|feed|history)/) {
        $type = Lyn::Admin::LOG;
    } elsif ($lower =~ /(?:chart|breakdown|series|trend|distribution)/) {
        $type = Lyn::Admin::CHART;
    } elsif ($lower =~ /(?:health|status|info|config|detail|inspect|get_|show_)/) {
        $type = Lyn::Admin::DETAIL;
    } elsif ($method eq 'GET' || $lower =~ /\A(?:list_|all_|search_|find_|browse_|fetch_)/) {
        $type = Lyn::Admin::TABLE;
    } elsif ($method eq 'DELETE' || $lower =~ /\A(?:delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_)/) {
        $type = Lyn::Admin::ACTION;
    } else {
        $type = $has_params ? Lyn::Admin::FORM : Lyn::Admin::ACTION;
    }

    my $danger = ($method eq 'DELETE' || $lower =~ /(?:delete|remove|purge|prune|flush|revoke|reset|drop|destroy|ban|suspend)/) ? 1 : 0;
    my $title = _humanize($short);

    return Lyn::Admin->new(
        group   => $group,
        type    => $type,
        title   => $title,
        danger  => $danger,
        confirm => $danger ? "Are you sure you want to run $title?" : undef,
    );
}

sub _build_item ($self, %opts) {
    my $adm   = $opts{admin};
    my $fn    = $opts{fn};
    my $title = (defined($adm->title) && $adm->title =~ /\S/) ? _trim($adm->title) : _humanize($fn);
    my $desc  = ($adm->description =~ /\S/) ? _trim($adm->description) : _trim($opts{doc} // '');

    my $params = _extract_params(
        $opts{fn_params}    // [],
        $adm->fields        // {},
        $opts{placeholders} // [],
        $opts{kind},
        $opts{method},
        $adm->type,
    );

    my ($has_upload, $has_required) = (0, 0);
    for my $p (@$params) {
        $has_upload = 1 if $p->{input} eq 'file';
        if ($p->{required} && (!defined($p->{default}) || "$p->{default}" eq '')) {
            $has_required = 1;
        }
    }

    # Only what is read: the page's Refresh runs again what loads by itself, and must not repeat a form or an action
    my $auto_load = Lyn::Admin->default_auto_load($adm->type) && ($adm->auto_load // !$has_required) ? 1 : 0;

    my $ability = $adm->ability;
    if (!defined($ability) && ref($opts{auth}) eq 'HASH' && defined($opts{auth}{ability})) {
        $ability = $opts{auth}{ability};
    }
    if (!defined($ability) && ref($opts{permissions}) eq 'ARRAY' && @{ $opts{permissions} }) {
        for my $p (@{ $opts{permissions} }) {
            if (ref($p) eq 'HASH' && (!exists($p->{enforce}) || $p->{enforce}) && length($p->{key} // '')) {
                $ability = $p->{key};
                last;
            }
        }
    }

    my %def_submit = (
        table  => 'Load',
        log    => 'Load',
        stats  => 'Fetch',
        chart  => 'Fetch',
        detail => 'Fetch',
        form   => 'Submit',
        action => 'Run Action',
        import => 'Import CSV',
    );
    my $submit = (defined($adm->submit_label) && $adm->submit_label =~ /\S/)
        ? _trim($adm->submit_label)
        : ($def_submit{ $adm->type } // 'Execute');

    return {
        id           => $opts{id},
        kind         => $opts{kind},
        group        => $adm->group_name,
        groupSlug    => _slugify($adm->group_name),
        groupOrder   => $adm->group_order,
        type         => $adm->type,
        title        => $title,
        description  => $desc,
        icon         => $adm->icon,
        order        => $adm->order,
        ability      => defined($ability) ? "$ability" : undef,
        method       => $opts{method} // 'POST',
        # (the page fills in {name}, as every port writes a value in a path)
        path         => defined $opts{path} ? $opts{path} =~ s{(?<=/)[:*]([A-Za-z_]\w*)(?=/|\z)}{{$1}}gr : undef,
        fn           => $fn,
        placeholders => $opts{placeholders} // [],
        hasUpload    => $has_upload ? JSON::PP::true : JSON::PP::false,
        params       => $params,
        columns      => [ map { "$_" } @{ $adm->columns // [] } ],
        source       => $opts{source} // '',
        confirm      => defined($adm->confirm) ? '' . $adm->confirm : undef,
        danger       => $adm->danger ? JSON::PP::true : JSON::PP::false,
        autoLoad     => $auto_load ? JSON::PP::true : JSON::PP::false,
        submitLabel  => $submit,
        discovery    => $opts{discovery},
        attributes   => $opts{attributes} // [],
    };
}

# What the page turns a form's value into
my %VALUE_TYPE = (hash => 'array', file => 'mixed');

sub _extract_params ($fn_params, $field_overrides, $placeholders, $kind, $method, $admin_type) {
    my %from_path = map { $_ => 1 } @$placeholders;
    my $takes_body = ($method eq 'POST' || $method eq 'PUT' || $method eq 'PATCH') ? 1 : 0;
    my @out;

    for my $param (@$fn_params) {
        my $name = $param->{name} // next;
        next if $name eq 'req' || $name eq 'request';

        my $override = (ref($field_overrides) eq 'HASH' && ref($field_overrides->{$name}) eq 'HASH')
            ? $field_overrides->{$name}
            : {};

        my $has_default = defined($param->{default}) || $param->{optional};
        my $default_val = _eval_default_literal($param->{default});
        my $perl_type   = _infer_perl_type($name, $param->{default}, $override, $admin_type);
        my $is_upload   = ($perl_type eq 'file' || lc($override->{type} // '') eq 'file') ? 1 : 0;

        my $input = defined($override->{type})
            ? lc(_trim($override->{type}))
            : ($is_upload ? 'file' : _infer_input_type($name, $perl_type));

        my $source = 'arg';
        if ($kind eq 'endpoint') {
            if ($from_path{$name}) { $source = 'path'; }
            elsif ($is_upload)     { $source = 'file'; }
            elsif ($takes_body)    { $source = 'body'; }
            else                   { $source = 'query'; }
        }

        my @options;
        if (defined $override->{options}) {
            if (ref($override->{options}) eq 'ARRAY') {
                for my $v (@{ $override->{options} }) {
                    if (ref($v) eq 'HASH' && exists $v->{value}) {
                        push @options, { value => "$v->{value}", label => '' . ($v->{label} // $v->{value}) };
                    } else {
                        push @options, { value => "$v", label => "$v" };
                    }
                }
            } elsif (ref($override->{options}) eq 'HASH') {
                for my $k (sort keys %{ $override->{options} }) {
                    push @options, { value => "$k", label => '' . $override->{options}{$k} };
                }
            }
            $input = 'select' unless defined $override->{type};
        }

        my $required = exists($override->{required})
            ? ($override->{required} ? 1 : 0)
            : ($has_default ? 0 : 1);

        my $final_def = exists($override->{default}) ? $override->{default} : $default_val;
        if ($input eq 'checkbox' && defined($final_def)) {
            $final_def = $final_def ? JSON::PP::true : JSON::PP::false;
        }

        push @out, {
            name        => $name,
            label       => defined($override->{label}) ? "$override->{label}" : _humanize($name),
            valueType   => $VALUE_TYPE{$perl_type} // $perl_type,
            input       => $input,
            source      => $source,
            required    => $required ? JSON::PP::true : JSON::PP::false,
            nullable    => ($has_default && !defined($default_val)) ? JSON::PP::true : JSON::PP::false,
            default     => $final_def,
            placeholder => defined($override->{placeholder}) ? "$override->{placeholder}" : '',
            help        => defined($override->{help})        ? "$override->{help}"        : '',
            options     => \@options,
            min         => $override->{min},
            max         => $override->{max},
            step        => $override->{step} // ($perl_type eq 'int' ? '1' : ($perl_type eq 'float' ? 'any' : undef)),
            rows        => defined($override->{rows}) ? int($override->{rows}) : 3,
        };
    }
    return \@out;
}

sub _eval_default_literal ($raw) {
    return undef unless defined $raw;
    return $raw if ref($raw);
    my $s = _trim($raw);
    return undef if $s eq '' || $s eq 'undef';
    return JSON::PP::true  if $s eq 'true'  || $s eq 'JSON::PP::true';
    return JSON::PP::false if $s eq 'false' || $s eq 'JSON::PP::false';
    return int($s) if $s =~ /\A-?\d+\z/;
    return $s + 0  if $s =~ /\A-?\d+\.\d+\z/;
    if ($s =~ /\A'(.*)'\z/s) {
        my $v = $1; $v =~ s/\\'/'/g; $v =~ s/\\\\/\\/g; return $v;
    }
    if ($s =~ /\A"(.*)"\z/s) {
        my $v = $1; $v =~ s/\\"/"/g; $v =~ s/\\\\/\\/g; return $v;
    }
    return [] if $s eq '[]';
    return {} if $s eq '{}';
    return $s;
}

sub _infer_perl_type ($name, $raw_default, $override, $admin_type) {
    my $ot = lc($override->{type} // '');
    return 'file'   if $ot eq 'file';
    return 'bool'   if $ot eq 'checkbox';
    return 'array'  if $ot eq 'json';
    return 'int'    if $ot eq 'number';

    my $low = lc($name);
    if (($admin_type eq Lyn::Admin::IMPORT && ($low eq 'file' || $low eq 'csv_file' || $low eq 'upload'))
        || $low eq 'upload' || $low eq 'csv_file') {
        return 'file';
    }
    if (defined $raw_default && !ref($raw_default)) {
        my $s = _trim($raw_default);
        return 'bool'  if $s eq 'true' || $s eq 'false' || $s eq 'JSON::PP::true' || $s eq 'JSON::PP::false';
        return 'bool'  if ($s eq '0' || $s eq '1') && $low =~ /\A(?:dry_?run|force|enabled|active|quiet|verbose|confirm|is_|has_|include_|skip_)/i;
        return 'int'   if $s =~ /\A-?\d+\z/;
        return 'float' if $s =~ /\A-?\d+\.\d+\z/;
        return 'array' if $s eq '[]';
        return 'hash'  if $s eq '{}';
    }
    return 'bool' if $low =~ /\A(?:dry_?run|is_|has_)/;
    return 'int'  if $low =~ /(?:^id$|_id$|Id$|^limit$|^offset$|^count$|^page$|_seconds$|_days$|^seed$)/;
    return 'string';
}

sub _infer_input_type ($name, $perl_type) {
    return 'checkbox' if $perl_type eq 'bool';
    return 'number'   if $perl_type eq 'int' || $perl_type eq 'float';
    return 'json'     if $perl_type eq 'array' || $perl_type eq 'hash';
    return 'file'     if $perl_type eq 'file';

    my $low = lc($name);
    return 'password' if $low =~ /(?:password|passwd|secret|token)/;
    return 'email'    if index($low, 'email') >= 0;
    return 'date'     if $low =~ /(?:^date$|_date$|due_date|start_date|end_date)/;
    return 'url'      if $low =~ /(?:^url$|_url$|website|endpoint|webhook)/;
    return 'textarea' if $low =~ /(?:body|content|description|notes|bio|message|reason|sql|json|payload|markdown|html)/;
    return 'text';
}

# -----------------------------------------------------------------------------
# API Dispatch

sub _handle_api ($self, $action, $req, $middleware) {
    return $self->_answer($req, sub {
        return $self->_rbac_refused($req)            if $action =~ m{\Arbac(?:/|\z)} && !$self->_may_manage($req);
        return _only_get($req) // $self->_api_schema($req) if $action eq 'schema';
        return _only_get($req) // Lyn::Http::Response->json({ ok => JSON::PP::true, %{ Lyn::Dev::PortInfo->admin_docs } }) if $action eq 'docs';
        return $self->_api_invoke($req, $middleware) if $action eq 'invoke';
        return $self->_api_rbac_state($req)          if $action eq 'rbac';
        return $self->_api_rbac_permissions($req)    if $action eq 'rbac/permissions';
        return $self->_api_rbac_roles($req)          if $action eq 'rbac/roles';
        return $self->_api_rbac_groups($req)         if $action eq 'rbac/groups';
        return $self->_api_rbac_inspect($req)        if $action eq 'rbac/inspect';
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Unknown admin API endpoint' }, status => 404);
    });
}

# Whether the details of an error go to this client: in development, to the developer's own computer
sub _tells ($self, $req) { return Lyn::Dev::ErrorPage->is_allowed($self->{project}->config, $req) }

# What $call answers, or its error as JSON
sub _answer ($self, $req, $call) {
    my $res = eval { $call->() };
    return $res if $res;
    my $err = $@;
    my $msg = (blessed($err) && $err->can('message') ? $err->message : "$err") =~ s/\s+\z//r;
    # (a body that isn't an object: 400, a field of the wrong type: 422; what Lyn::Permissions refuses: 422)
    my $status = blessed($err) && $err->isa('Lyn::HttpError') ? $err->status || 500
        : $msg =~ /\A(?:Invalid|Role|User group|Permission|Specify)/i ? 422 : 500;
    if ($status >= 500) {
        Lyn::Dev::ErrorPage->log('admin console', $msg);
        $msg = 'Internal Server Error' unless $self->_tells($req);
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => Lyn::Dev::Mask->error($msg) || 'Unknown error' }, status => $status);
}

sub _only_get ($req) {
    return undef if $req->method eq 'GET';
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'GET' });
}

sub _api_schema ($self, $req) {
    my $user = $self->_active_admin_user($req);
    my $filter_by_user = (defined($self->{ability}) || defined($self->{guard})) ? 1 : 0;
    my $discovered = $self->discover($filter_by_user, $user);
    my $items  = $discovered->{items};
    my $groups = $discovered->{groups};

    my %by_type;
    my ($endpoints_cnt, $rpcs_cnt, $admin_rpcs_cnt) = (0, 0, 0);
    for my $it (@$items) {
        $by_type{ $it->{type} }++;
        if ($it->{kind} eq 'endpoint') { $endpoints_cnt++; }
        elsif ($it->{kind} eq 'rpc')   { $rpcs_cnt++; }
        else                           { $admin_rpcs_cnt++; }
    }

    # (0 of each while the database can't be read: the overview goes on without it)
    my ($perms_cnt, $roles_cnt, $groups_cnt) = map { my $list = $_; scalar @{ (eval { $list->() }) // [] } }
        sub { Lyn::Permissions->discover_in_project($self->{project}) }, sub { Lyn::Permissions->list_roles }, sub { Lyn::Permissions->list_user_groups };

    return Lyn::Http::Response->json({
        ok             => JSON::PP::true,
        title          => $self->{title},
        prefix         => $self->{prefix},
        framework      => Lyn::Dev::PortInfo->framework($self->{project}->config),
        features       => Lyn::Dev::PortInfo->admin_features,
        text           => Lyn::Dev::PortInfo->admin_text,
        rpcPath        => $self->{rpc_path},
        studioUrl      => $self->_studio_url,
        mode           => $self->_has_explicit_security ? 'guarded' : 'dev-loopback',
        loggedIn       => defined($user) ? JSON::PP::true : JSON::PP::false,
        loginAvailable => $self->_has_auth_backend ? JSON::PP::true : JSON::PP::false,
        user           => $user,
        rbacAllowed    => eval { $self->_may_manage($req) } ? JSON::PP::true : JSON::PP::false,
        rbacSummary    => {
            permissions => $perms_cnt,
            roles       => $roles_cnt,
            groups      => $groups_cnt,
        },
        counts => {
            total     => scalar(@$items),
            groups    => scalar(@$groups),
            endpoints => $endpoints_cnt,
            rpcs      => $rpcs_cnt,
            adminRpcs => $admin_rpcs_cnt,
            byType    => \%by_type,
        },
        groups => $groups,
        items  => $items,
    });
}

sub _api_invoke ($self, $req, $middleware) {
    if ($req->method ne 'POST') {
        return Lyn::Http::Response->json(
            { ok => JSON::PP::false, error => 'Method Not Allowed' },
            status  => 405,
            headers => { 'Allow' => 'POST' },
        );
    }
    my $body = Lyn::Dev::Body->of($req);
    my $id   = $body->trimmed('id');
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Specify an admin item id' }, status => 400) unless length $id;
    my $args = $body->value('args') // {};
    die Lyn::HttpError->new('"args" must be an object', status => 422) unless ref($args) eq 'HASH' || ref($args) eq 'ARRAY';

    my $user = $self->_active_admin_user($req);
    my $discovered = $self->discover(0, $user);
    my $target = $discovered->{handlers}{$id};
    unless ($target) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => "Unknown admin action '$id'" }, status => 404);
    }

    my $meta = $target->{meta};
    unless ($self->_can_user_access_item($meta, $user)) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403);
    }

    my $reg = $self->{project}->server_registry;
    my $t0  = time();

    my $res = eval {
        $reg->authorize($target->{auth}, $user, $req);
        $reg->authorize_permissions($target->{permissions}, $user);
        $reg->throttle("admin:$meta->{fn}", $target->{rate_limit}, $req->remote_addr);

        my $ctx = Lyn::Runtime::ComponentContext->new(
            live_hub => $self->{project}->live_hub,
            user     => $user,
            request  => $req,
        );
        no warnings 'once';
        local $Lyn::Project::ACTIVE_PROJECT = $self->{project};
        return Lyn::Runtime::ComponentContext->with_context($ctx, sub {
            my @call_args = _bind_invoke_args($target->{params}, $args, $req, $target->{registered}, $target->{param_types});
            my $names = $target->{middleware} // [];
            return $target->{sub}->(@call_args) unless @$names;
            die Lyn::HttpError->new("$meta->{fn}() needs middleware, which only a Lyn::Http::App has", status => 500) unless $middleware;
            return $middleware->($names, sub { $target->{sub}->(@call_args) });
        });
    };
    my $err = $@;
    my $ms  = sprintf('%.2f', (time() - $t0) * 1000) + 0;

    if ($err) {
        if (blessed($err) && $err->isa('Lyn::ValidationError')) {
            return Lyn::Http::Response->json({
                ok         => JSON::PP::false,
                status     => 422,
                error      => Lyn::Dev::Mask->message($err->message),
                errors     => { map { my $e = $err->errors->{$_}; $_ => [ map { Lyn::Dev::Mask->message("$_") } ref($e) eq 'ARRAY' ? @$e : $e ] } keys %{ $err->errors } },
                durationMs => $ms,
            }, status => 422);
        }
        if (blessed($err) && $err->isa('Lyn::RpcError')) {
            my %body = (
                ok         => JSON::PP::false,
                status     => $err->status || 400,
                error      => Lyn::Dev::Mask->message($err->message),
                durationMs => $ms,
            );
            $body{data} = $err->data if defined $err->data;
            return Lyn::Http::Response->json(\%body, status => $err->status || 400);
        }
        Lyn::Dev::ErrorPage->log("admin console, $meta->{fn}()", $err);
        my $shown = $self->_tells($req) ? Lyn::Dev::Mask->error($err) || 'Unknown error' : 'Internal Server Error';
        return Lyn::Http::Response->json({
            ok         => JSON::PP::false,
            status     => 500,
            error      => $shown,
            durationMs => $ms,
        }, status => 500);
    }

    if (blessed($res) && $res->isa('Lyn::Http::Response')) {
        my $decoded = eval { $JSON->decode($res->body) };
        my $body_val = $@ ? $res->body : $decoded;
        return Lyn::Http::Response->json({
            ok         => $res->status < 400 ? JSON::PP::true : JSON::PP::false,
            status     => $res->status,
            result     => $body_val,
            durationMs => $ms,
        }, status => ($res->status >= 400 ? $res->status : 200));
    }

    return Lyn::Http::Response->json({
        ok         => JSON::PP::true,
        status     => 200,
        result     => $res,
        durationMs => $ms,
    });
}

sub _bind_invoke_args ($params, $args, $req, $is_registered, $types = undef) {
    if ($is_registered && (!ref($params) || !@$params)) {
        return (ref($args) eq 'HASH' && %$args) ? ($args, $req)
             : (ref($args) eq 'ARRAY' && @$args) ? (@$args)
             : ();
    }
    if (ref($args) eq 'ARRAY') {
        return @$args;
    }
    my $map = ref($args) eq 'HASH' ? $args : {};
    my @bound;
    my @present;
    for my $p (@{ $params // [] }) {
        my $n = $p->{name};
        if ($n eq 'req' || $n eq 'request') {
            push @bound, $req;
            push @present, 1;
        } elsif (exists $map->{$n}) {
            my $value = $map->{$n};
            if (my $type = ($types // {})->{$n}) {    # params(id => 'int'): as over /_lyn/rpc
                (my $ok, $value) = Lyn::Runtime::ServerRegistry->coerce($type, $value);
                die Lyn::HttpError->new("$n must be " . Lyn::Runtime::ServerRegistry::_type_name($type), status => 400) unless $ok;
            }
            push @bound, $value;
            push @present, 1;
        } elsif ($p->{optional}) {
            push @bound, _eval_default_literal($p->{default});
            push @present, 0;
        } else {
            push @bound, undef;
            push @present, 1;
        }
    }
    # Trim trailing omitted optional args so Perl signatures apply defaults natively
    while (@bound && !$present[-1]) {
        pop @bound;
        pop @present;
    }
    return @bound;
}

# -----------------------------------------------------------------------------
# RBAC APIs

# An administrator: an admin role, or the "admin" ability (a gate, a permission, or `*`)
sub _is_administrator ($user) {
    return 0 unless defined $user;
    return 1 if $ADMIN_ROLES{ lc(_trim($user->{role} // '')) };
    return Lyn::Auth->allows('admin', $user) ? 1 : 0;
}

# Signed in with LYN_ADMIN_PASSWORD, or through `authenticate` with no `ability` to narrow it down
sub _is_vouched_for ($self, $session) {
    return 0 unless defined $session;
    my $src = $session->{_src} // 'app';
    return ($src eq 'env' || ($src eq 'app' && defined($self->{authenticate}) && !defined($self->{ability}))) ? 1 : 0;
}

# Whether this request may change roles, groups and permissions, given the permissions the change is about (what the
# roles and groups have before it and after it). Being let into the console is not enough: handing out access is
# for administrators, and for holders of `admin.rbac`, who can only give, change or take away what they hold
# themselves. Otherwise "may edit roles" would mean "may become administrator".
sub _may_manage ($self, $req, @permissions) {
    my $user = $self->_active_admin_user($req);
    return 1 if _is_administrator($user) || $self->_is_vouched_for($self->decode_admin_cookie($req));
    return 1 if !defined($user) && defined($self->{guard});    # the guard has had its say
    # The developer on their own machine (_access_error let only those through)
    return 1 if $self->{allow_loopback_dev} && !defined($self->{guard}) && !defined($self->{ability}) && !$self->_should_require_login;
    return 0 unless Lyn::Auth->allows(RBAC_ABILITY, $user);
    return !defined($self->_not_held($user, @permissions));
}

# The first of the permissions that the user doesn't hold
sub _not_held ($self, $user, @permissions) {
    # split_keys: a stored "a|b" grants both, while allows("a|b") asks for either
    my ($missing) = grep { !Lyn::Auth->allows($_, $user) } map { @{ Lyn::Permissions::split_keys($_) } } @permissions;
    return $missing;
}

# The refusal for a request that may not manage these permissions
sub _rbac_refused ($self, $req, @permissions) {
    my $user    = $self->_active_admin_user($req);
    my $missing = Lyn::Auth->allows(RBAC_ABILITY, $user) ? $self->_not_held($user, @permissions) : undef;
    return Lyn::Http::Response->json({
        ok    => JSON::PP::false,
        error => "Managing access control needs an administrator, or the '" . RBAC_ABILITY . "' permission for what you hold yourself"
            . (defined $missing ? ": you don't have '$missing'." : '.'),
    }, status => 403);
}

# The `id` of what a DELETE takes away, or undef: in the body, or in the address
sub _id_to_delete ($req) {
    my $id = Lyn::Dev::Body->of($req)->id // $req->query('id');
    return defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,17}\z/ ? 0 + $id : undef;
}

# Every permission the given roles grant; dies for a role that doesn't exist (a group holding the id of a role
# created later would silently get that role)
sub _permissions_of_roles ($self, @ids) {
    my %roles = map { $_->{id} => $_ } @{ Lyn::Permissions->list_roles };
    return map { @{ ($roles{$_} // die "Role #$_ not found.\n")->{permissions} // [] } } @ids;
}

sub _api_rbac_state ($self, $req) {
    if (my $refused = _only_get($req)) { return $refused }
    my $db_available = Lyn::Db->has_connection ? 1 : 0;
    # (a database that can't be read is an error, not an empty one)
    Lyn::Db->connection->find_table('lyn_roles') if $db_available;
    my $permissions = Lyn::Permissions->discover_in_project($self->{project});
    my $roles       = Lyn::Permissions->list_roles;
    my $groups      = Lyn::Permissions->list_user_groups;
    my $users       = $self->_rbac_users;

    return Lyn::Http::Response->json({
        ok          => JSON::PP::true,
        dbAvailable => $db_available ? JSON::PP::true : JSON::PP::false,
        permissions => $permissions,
        roles       => $roles,
        groups      => $groups,
        users       => $users,
    });
}

sub _api_rbac_permissions ($self, $req) {
    if ($req->method eq 'POST') {
        my $body = Lyn::Dev::Body->of($req);
        my $key  = $body->trimmed('key');
        my %about = map { $_ => $body->trimmed($_) } qw(label category description);
        return $self->_rbac_refused($req, $key) unless $self->_may_manage($req, $key);
        my $saved = Lyn::Permissions->save_custom_permission($key, %about);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, permission => $saved });
    }
    if ($req->method eq 'DELETE') {
        my $key = Lyn::Dev::Body->of($req)->trimmed('key');
        $key = _trim($req->query('key')) unless length $key;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Permission key is required' }, status => 400) unless length $key;
        return $self->_rbac_refused($req, $key) unless $self->_may_manage($req, $key);    # (it is taken from every role)
        my $del  = Lyn::Permissions->delete_custom_permission($key);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, deleted => $del ? JSON::PP::true : JSON::PP::false });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST, DELETE' });
}

sub _api_rbac_roles ($self, $req) {
    if ($req->method eq 'POST') {
        my $body = Lyn::Dev::Body->of($req);
        my $id    = $body->number('id', 0, 0, 2**53) || undef;
        my ($name, $desc) = map { $body->text($_) } qw(name description);
        my $slug  = defined($body->value('slug')) ? $body->text('slug') : undef;
        my $perms = [ map { "$_" } @{ $body->texts('permissions') } ];
        my @about = (@$perms, defined($id) ? $self->_permissions_of_roles($id) : ());

        return $self->_rbac_refused($req, @about) unless $self->_may_manage($req, @about);
        my $role = defined($id)
            ? Lyn::Permissions->update_role($id, name => $name, description => $desc, permissions => $perms, slug => $slug)
            : Lyn::Permissions->create_role($name, slug => $slug, description => $desc, permissions => $perms);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, role => $role });
    }
    if ($req->method eq 'DELETE') {
        my $id  = _id_to_delete($req) // return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Role id is required' }, status => 400);
        my $had = Lyn::Permissions->get_role($id);
        my @about = $had ? @{ $had->{permissions} } : ();
        return $self->_rbac_refused($req, @about) unless $self->_may_manage($req, @about);
        my $del = Lyn::Permissions->delete_role($id);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, deleted => $del ? JSON::PP::true : JSON::PP::false });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST, DELETE' });
}

sub _api_rbac_groups ($self, $req) {
    if ($req->method eq 'POST') {
        my $body = Lyn::Dev::Body->of($req);
        my $id         = $body->number('id', 0, 0, 2**53) || undef;
        my ($name, $desc) = map { $body->text($_) } qw(name description);
        my $slug       = defined($body->value('slug')) ? $body->text('slug') : undef;
        my $role_ids   = $body->texts('roleIds');
        my $member_ids = [ map { "$_" } @{ $body->texts('memberIds') } ];
        die Lyn::HttpError->new('"roleIds" must hold ids of roles', status => 422) if grep { !/\A[0-9]{1,18}\z/ } @$role_ids;
        $role_ids = [ map { 0 + $_ } @$role_ids ];

        my $old = defined($id) ? Lyn::Permissions->get_user_group($id) : undef;
        my @about = ($self->_permissions_of_roles(@$role_ids), $old ? @{ $old->{effectivePermissions} } : ());
        return $self->_rbac_refused($req, @about) unless $self->_may_manage($req, @about);
        my $group = defined($id)
            ? Lyn::Permissions->update_user_group($id, name => $name, description => $desc, role_ids => $role_ids, member_ids => $member_ids, slug => $slug)
            : Lyn::Permissions->create_user_group($name, slug => $slug, description => $desc, role_ids => $role_ids, member_ids => $member_ids);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, group => $group });
    }
    if ($req->method eq 'DELETE') {
        my $id  = _id_to_delete($req) // return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'User group id is required' }, status => 400);
        my $old = Lyn::Permissions->get_user_group($id);
        my @about = $old ? @{ $old->{effectivePermissions} } : ();
        return $self->_rbac_refused($req, @about) unless $self->_may_manage($req, @about);
        my $del = Lyn::Permissions->delete_user_group($id);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, deleted => $del ? JSON::PP::true : JSON::PP::false });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST, DELETE' });
}

sub _api_rbac_inspect ($self, $req) {
    if (my $refused = _only_get($req)) { return $refused }
    my $uid_raw = _trim($req->query('userId') // '');
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Specify userId' }, status => 400)
        unless length($uid_raw);
    my $uid     = $uid_raw =~ /\A(?:0|[1-9]\d{0,17})\z/ ? 0 + $uid_raw : $uid_raw;    # ("007" stays text)
    my $account = Lyn::Auth->find_account(id => $uid);
    my $nobody  = sub { Lyn::Http::Response->json({ ok => JSON::PP::false, error => "No user has the id " . Lyn::Text->cut($uid_raw, 200) }, status => 404) };
    # (nor is it looked for in the table then: PostgreSQL refuses to compare a number with a text)
    return $nobody->() if !$account && $self->_find_users_table;
    my $info    = Lyn::Permissions->inspect_user($account ? _account_id($account) // $uid : $uid);
    # An id no account has. Without accounts to look in, one that groups or roles were given to is somebody.
    return $nobody->() if !$account && !(@{ $info->{groups} } || @{ $info->{roles} });
    my $chk  = _trim($req->query('check') // '');
    if (length($chk)) {
        $info->{check} = {
            key     => $chk,
            allowed => Lyn::Permissions->allowed($chk, $info->{user}) ? JSON::PP::true : JSON::PP::false,
        };
    }
    # Only who it is: the users row may hold API tokens, reset codes and the like
    $info->{user} = _normalize_user($account // $info->{user});
    return Lyn::Http::Response->json({ ok => JSON::PP::true, %$info });
}

sub _rbac_users ($self) {
    my $table  = Lyn::Auth->table_name;
    my $id_col = Lyn::Auth->id_column;
    my $pw_col = Lyn::Auth->password_column;
    return [] unless $self->_find_users_table;
    return [] unless grep { lc eq lc $id_col } @{ Lyn::Db->columns($table) };
    my $rows = Lyn::Db->table($table)->where_not_null($id_col)->order_by($id_col, 'ASC')->limit(200)->get;
    my @out;
    for my $r (@$rows) {
        next unless ref($r) eq 'HASH';
        my $id = '' . ($r->{$id_col} // '');
        next unless length $id;
        push @out, {
            id    => $id,
            name  => '' . ($r->{name} // $r->{email} // "#$id"),
            email => '' . ($r->{email} // ''),
            role  => '' . ($r->{role}  // ''),
        };
    }
    return \@out;
}

# -----------------------------------------------------------------------------
# Authentication, Dev Quick Login & Security Guards

sub _has_explicit_security ($self) {
    return (
        defined($self->{guard})
        || defined($self->{ability})
        || defined($self->{authenticate})
        || $self->has_env_credentials
    ) ? 1 : 0;
}

sub _has_db_users_table ($self) {
    return eval { $self->_find_users_table } ? 1 : 0;
}

sub _has_auth_backend ($self) {
    return (defined($self->{authenticate}) || $self->has_env_credentials || $self->_has_db_users_table) ? 1 : 0;
}

sub _should_require_login ($self) {
    return $self->{require_login} if defined $self->{require_login};
    return 1 if defined($self->{ability}) || defined($self->{authenticate}) || $self->has_env_credentials;
    return $self->_find_users_table;    # (dies when the database can't say: "no accounts" would open the console)
}

sub _find_users_table ($self) {
    return Lyn::Db->has_connection && Lyn::Db->connection->find_table(Lyn::Auth->table_name) ? 1 : 0;
}

sub _admin_session_user ($self, $req) {
    my $sess = $self->decode_admin_cookie($req);
    return _normalize_user($sess) if defined $sess;
    return undef;
}

sub _active_admin_user ($self, $req) {
    my $sess = $self->_admin_session_user($req);
    return $sess if defined $sess;
    my $u = $req->user // Lyn::Auth->user;
    return _normalize_user($u);
}

# Its id: of the configured column, also when that is empty and there is another one called `id`
sub _account_id ($user) {
    my $column = Lyn::Auth->id_column;
    return exists $user->{$column} ? $user->{$column} : $user->{id};
}

sub _normalize_user ($user) {
    return undef unless defined $user;
    if (ref($user) eq 'HASH') {
        return {
            id    => _account_id($user),
            name  => $user->{name} // $user->{fullName} // $user->{email},
            email => $user->{email},
            role  => $user->{role},
        };
    }
    return undef;
}

sub _can_user_access_item ($self, $item, $user) {
    my $ability = $item->{ability};
    return 1 unless defined($ability) && length($ability);
    if (defined($self->{ability}) || defined($self->{guard}) || defined($user)) {
        return Lyn::Auth->allows($ability, $user) ? 1 : 0;
    }
    return $self->{allow_loopback_dev} ? 1 : 0;
}

sub _access_error ($self, $req, $is_api) {
    if (ref($self->{guard}) eq 'CODE') {
        # Exactly 1 (or a JSON true): a guard that returns a user, or a list, must not let everybody in
        my $says = eval { \scalar $self->{guard}->($req) };
        if (!$says) {
            my $err = $@;
            die $err if blessed($err) && $err->isa('Lyn::RpcError');    # (what the guard answers this visitor)
            # One that dies lets nobody in. It may have asked for a permission, which can't be told without the database
            return $self->_accounts_unreachable($err, $is_api || _expects_json($req)) unless eval { $self->_find_users_table; 1 };
            Lyn::Dev::ErrorPage->log("admin console, its guard", $err);
        }
        if (!$says || !Lyn::Dev::Body->is_true($$says)) {
            return $is_api
                ? Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403)
                : Lyn::Http::Response->html($self->_render_forbidden_html('Your request was rejected by the configured admin guard.'), status => 403);
        }
        return undef;
    }

    Lyn::Auth->clear_cache;
    my $refusal;
    return $refusal if eval { $refusal = $self->_sign_in_refusal($req, $is_api); 1 };
    my $err = $@;
    return $self->_accounts_unreachable($err, $is_api || _expects_json($req)) unless eval { $self->_find_users_table; 1 };
    return $self->_answer($req, sub { die $err });
}

# Whether the console asks for a sign-in, and who has which permission, can't be told without the accounts: nobody comes in
# until the database answers. (`authenticate`, LYN_ADMIN_PASSWORD, `require_login => 0` and a guard that asks for no
# permission don't need them.)
sub _accounts_unreachable ($self, $err, $is_api) {
    Lyn::Dev::ErrorPage->log('admin console', $err);
    my $reason = "The database can't be reached, so Lyn can't check who may use this console. The server's terminal or log has the details.";
    return $is_api
        ? Lyn::Http::Response->json({ ok => JSON::PP::false, error => $reason }, status => 503)
        : Lyn::Http::Response->html($self->_render_forbidden_html($reason), status => 403);
}

# The answer to a client that has to sign in first or may not come in, or undef. Dies when the accounts can't be read.
sub _sign_in_refusal ($self, $req, $is_api) {
    my $needs_login   = $self->_should_require_login;
    my $admin_session = $self->_admin_session_user($req);
    my $auth_user     = _normalize_user($req->user // Lyn::Auth->user);
    my $active_user   = $admin_session // $auth_user;

    if (defined $self->{ability}) {
        unless (defined $active_user) {
            if (!$is_api && !_expects_json($req)) {
                return $self->{built_in_login}
                    ? Lyn::Http::Response->html($self->_render_login_html($req))
                    : Lyn::Http::Response->redirect(Lyn::Auth->login_redirect, status => 302);
            }
            return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Unauthenticated' }, status => 401);
        }
        unless (Lyn::Auth->allows($self->{ability}, $active_user)) {
            return $is_api
                ? Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403)
                : Lyn::Http::Response->html($self->_render_forbidden_html("Signed-in account lacks the required '$self->{ability}' permission."), status => 403);
        }
        return undef;
    }

    if ($needs_login) {
        unless (defined $admin_session) {
            if (!$is_api && !_expects_json($req)) {
                return $self->{built_in_login}
                    ? Lyn::Http::Response->html($self->_render_login_html($req))
                    : Lyn::Http::Response->redirect(Lyn::Auth->login_redirect, status => 302);
            }
            return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Unauthenticated' }, status => 401);
        }
        # Nothing says which ability the console needs, so it needs an administrator: an account of the app's users
        # table is not one for having a password
        unless ($self->_is_vouched_for($self->decode_admin_cookie($req)) || _is_administrator($admin_session)) {
            return $is_api
                ? Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403)
                : Lyn::Http::Response->html($self->_render_forbidden_html('Signed-in account is not an administrator.'), status => 403);
        }
        return undef;
    }

    return _not_local_error($req) if $self->{allow_loopback_dev};
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403);
}

# Why a request that nothing else lets in isn't one from this computer; undef when it is
sub _not_local_error ($req) {
    return undef if Lyn::Http::LocalVisitor->is_local($req);
    return Lyn::Http::Response->json({
        ok    => JSON::PP::false,
        error => 'Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured'
            . Lyn::Http::LocalVisitor->reason($req),
    }, status => 403);
}

# Counts a sign-in attempt. Returns (1, 0), or (0, seconds to wait) when there were $max within $window seconds.
sub _count_attempt ($buckets, $key, $max, $window) {
    my $now = time();
    my $bucket = $buckets->{$key} //= [];
    @$bucket = grep { $_ > $now - $window } @$bucket;
    if (@$bucket >= $max) {
        my $retry = int($window - ($now - $bucket->[0])) + 1;
        $retry = 1 if $retry < 1;
        return (0, $retry);
    }
    push @$bucket, $now;
    return (1, 0);
}

sub _login_rate_attempt ($ip) {
    my $key = Lyn::Http::Request::rate_key($ip // '127.0.0.1');
    return (0, 60) if (Lyn::Cache->within_limit("admin-login:$key", LOGIN_PER_ADDRESS, 60) // 1) == 0;
    # Bounded memory: drop idle buckets once the table grows; under a flood of new IPs, refuse new ones
    if (!$LOGIN_BUCKETS{$key} && keys(%LOGIN_BUCKETS) >= 10_000) {
        my $old = time() - 60;
        delete @LOGIN_BUCKETS{ grep { my $b = $LOGIN_BUCKETS{$_}; !@$b || $b->[-1] <= $old } keys %LOGIN_BUCKETS };
        return (0, 60) if keys(%LOGIN_BUCKETS) >= 10_000;
    }
    return _count_attempt(\%LOGIN_BUCKETS, $key, LOGIN_PER_ADDRESS, 60);
}

sub _account_attempt ($key) {
    # Bounded too, but made-up account names must not lock anybody out: the least used buckets go
    if (!$ACCOUNT_BUCKETS{$key} && keys(%ACCOUNT_BUCKETS) >= 10_000) {
        my $old = time() - ACCOUNT_WINDOW;
        delete @ACCOUNT_BUCKETS{ grep { my $b = $ACCOUNT_BUCKETS{$_}; @$b < 3 || $b->[-1] <= $old } keys %ACCOUNT_BUCKETS };
    }
    return (0, ACCOUNT_WINDOW) if (Lyn::Cache->within_limit("admin-account:$key", LOGIN_PER_ACCOUNT, ACCOUNT_WINDOW) // 1) == 0;
    return _count_attempt(\%ACCOUNT_BUCKETS, $key, LOGIN_PER_ACCOUNT, ACCOUNT_WINDOW);
}

# Where an account was signed in to in the last 30 days: here, and in the app's cache when other processes share it
sub _is_known_address ($key) {
    return 1 if ($KNOWN_ADDRESSES{$key} // 0) > time() - KNOWN_SECONDS;
    return Lyn::Cache->store->isa('Lyn::Cache::MemoryStore') ? 0 : eval { Lyn::Cache->get("admin-known:$key") } ? 1 : 0;
}

sub _remember_address ($key) {
    %KNOWN_ADDRESSES = () if keys(%KNOWN_ADDRESSES) >= 10_000;
    $KNOWN_ADDRESSES{$key} = time();
    eval { Lyn::Cache->put("admin-known:$key", 1, ttl => KNOWN_SECONDS) } unless Lyn::Cache->store->isa('Lyn::Cache::MemoryStore');
    return;
}

# The row of the users table with this email or name, or undef
sub _account_of ($identity) {
    my $table = Lyn::Auth->table_name;
    my %cols  = map { lc($_) => $_ } @{ Lyn::Db->columns($table) };
    my $row;
    if ($cols{email}) {
        $row = Lyn::Db->table($table)->where($cols{email}, lc($identity))->first;
        $row = Lyn::Db->table($table)->where($cols{email}, $identity)->first if !defined($row) && $identity ne lc($identity);
    }
    $row = Lyn::Db->table($table)->where($cols{username}, $identity)->first if !defined($row) && $cols{username};
    return $row;
}

sub _api_login ($self, $req) {
    if ($req->method ne 'POST') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST' });
    }

    my $too_many = sub ($retry) {
        return Lyn::Http::Response->json(
            { ok => JSON::PP::false, error => "Too many login attempts. Try again in ${retry}s." },
            status  => 429,
            headers => { 'Retry-After' => "$retry" },
        );
    };
    my ($allowed, $retry) = _login_rate_attempt($req->remote_addr);
    return $too_many->($retry) unless $allowed;

    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Request body too large' }, status => 413)
        if length($req->raw_body // '') > MAX_LOGIN_BODY;
    my $body     = Lyn::Dev::Body->of($req);
    my $identity = $body->trimmed(defined $body->value('email') ? 'email' : 'username');
    my $password = $body->text('password');
    if ($identity eq '' || $password eq '') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Email/username and password are required.' }, status => 422);
    }

    # The account too: guesses for one account can come from any number of addresses
    my $account_key = Digest::SHA::sha1_hex(do { my $k = lc($identity); utf8::encode($k); $k });
    my $known_key   = $account_key . ' ' . Lyn::Http::Request::rate_key($req->remote_addr // '127.0.0.1');
    if (!_is_known_address($known_key)) {
        ($allowed, $retry) = _account_attempt($account_key);
        return $too_many->($retry) unless $allowed;
    }

    my ($user, $has_accounts, $row);
    my %session = (_src => 'app');
    if (ref($self->{authenticate}) eq 'CODE') {
        my $res = $self->{authenticate}->($identity, $password, $req);
        if (ref($res) eq 'HASH') {
            $user = _normalize_user($res);
        } elsif ($res) {
            $user = { id => $identity, name => $identity, email => $identity, role => 'admin' };
        }
    } elsif ($self->has_env_credentials) {
        my $env_user = Lyn::Env->get('LYN_ADMIN_EMAIL') // Lyn::Env->get('LYN_ADMIN_USER') // 'admin';
        my $env_hash = Lyn::Env->get('LYN_ADMIN_PASSWORD_HASH');
        my $env_pass = Lyn::Env->get('LYN_ADMIN_PASSWORD');
        my $user_ok  = Lyn::Auth->secure_compare(lc($env_user), lc($identity));
        my $pass_ok  = 0;
        if (defined $env_hash) {
            $pass_ok = Lyn::Auth->verify_password($password, $env_hash);
        } elsif (defined $env_pass) {
            $pass_ok = Lyn::Auth->secure_compare($env_pass, $password);
        }
        if ($user_ok && $pass_ok) {
            $user = { id => 'env-admin', name => $env_user, email => $env_user, role => 'admin' };
            %session = (_src => 'env', _fp => _env_fingerprint());
        }
    } elsif (!eval { $has_accounts = $self->_find_users_table; $row = _account_of($identity) if $has_accounts; 1 }) {
        return $self->_accounts_unreachable($@, 1);
    } elsif ($has_accounts) {
        my $table  = Lyn::Auth->table_name;
        my $pw_col = Lyn::Auth->password_column;
        my $stored = defined($row) ? _stored_password($row) : undef;
        if (!defined($row) || !defined($stored) || !length("$stored")) {
            # Unknown account: spend the same work as a real check (default cost), so response time does not
            # reveal which emails exist. The dummy never matches (its digest is not derived from a password).
            $DUMMY_HASH //= 'pbkdf2$' . Lyn::Auth::DEFAULT_ITERATIONS() . '$'
                . unpack('H*', Lyn::Auth->random_bytes(16)) . '$' . unpack('H*', Lyn::Auth->random_bytes(32));
            Lyn::Auth->verify_password($password, $DUMMY_HASH);
        } elsif (Lyn::Auth->verify_password($password, "$stored")) {
            $user = _normalize_user($row);
            %session = (_src => 'db', _fp => _fingerprint('db', "$stored"));
            # Rehash on login when the stored hash uses older (cheaper) parameters
            my $col = exists($row->{$pw_col}) ? $pw_col : exists($row->{password_hash}) ? 'password_hash' : 'password';
            my $id_col = Lyn::Auth->id_column;
            if (Lyn::Auth->needs_rehash("$stored") && defined($row->{$id_col})) {
                eval {
                    my $fresh = Lyn::Auth->hash_password($password);
                    Lyn::Db->table($table)->where($id_col, $row->{$id_col})->update({ $col => $fresh });
                    $session{_fp} = _fingerprint('db', $fresh);
                    1;
                } or warn "[lyn] admin login: password rehash failed: $@";
            }
        }
    } else {
        return Lyn::Http::Response->json({
            ok    => JSON::PP::false,
            error => 'No authentication backend configured. Connect a DB with a users table, set LYN_ADMIN_PASSWORD, or pass authenticate => ... to $app->admin().',
        }, status => 400);
    }

    unless (defined $user) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Invalid email/username or password.' }, status => 401);
    }

    Lyn::Auth->clear_cache;
    if (defined($self->{ability}) && !Lyn::Auth->allows($self->{ability}, $user)) {
        return Lyn::Http::Response->json(
            { ok => JSON::PP::false, error => "Account does not have the required '$self->{ability}' permission." },
            status => 403,
        );
    }
    if (!defined($self->{ability}) && !defined($self->{guard}) && $session{_src} eq 'db' && !_is_administrator($user)) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'This account is not an administrator.' }, status => 403);
    }

    # Only this attempt is forgiven: somebody with an account of their own could otherwise reset the address count
    # between guesses at another one
    delete $ACCOUNT_BUCKETS{$account_key};
    _remember_address($known_key);
    pop @{ $LOGIN_BUCKETS{ Lyn::Http::Request::rate_key($req->remote_addr // '127.0.0.1') } // [] };
    my $tok    = Lyn::Auth->encode_session({ %$user, %session, _lyn_admin => 1 }, purpose => 'lyn.admin');
    my $cookie = Lyn::Auth->session_cookie($tok, cookie_name => COOKIE_NAME);

    return Lyn::Http::Response->json(
        { ok => JSON::PP::true, user => $user },
        headers => { 'Set-Cookie' => $cookie },
    );
}

sub _api_logout ($self, $req) {
    if ($req->method ne 'POST') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST' });
    }
    Lyn::Auth->logout;
    # Revoke the token server-side too: a copied cookie stops working at logout, not at expiry
    my $cname = COOKIE_NAME;
    if (($req->header('cookie') // '') =~ /(?:^|;\s*)\Q$cname\E=([^;]+)/) {
        Lyn::Auth->revoke_session($1);
    }
    my $clear = Lyn::Auth->clear_session_cookie(cookie_name => COOKIE_NAME);
    return Lyn::Http::Response->json(
        { ok => JSON::PP::true },
        headers => { 'Set-Cookie' => $clear },
    );
}

sub _api_dev_login ($self, $req) {
    if ($req->method ne 'POST') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST' });
    }
    unless ($self->_may_sign_in_quickly($req)) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Quick admin picker is only available on localhost in development' }, status => 403);
    }
    return $self->_accounts_unreachable($@, 1) unless eval { $self->_find_users_table; 1 };
    my $target_id = Lyn::Dev::Body->of($req)->id // return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Specify an admin account id' }, status => 422);
    my $accounts  = $self->_dev_admin_accounts($req);
    my $picked;
    for my $acc (@$accounts) {
        if ('' . ($acc->{id} // '') eq $target_id) {
            $picked = $acc;
            last;
        }
    }
    unless (defined $picked) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Admin account not found or does not have an admin role' }, status => 403);
    }

    my $user   = _normalize_user($picked);
    my $tok    = Lyn::Auth->encode_session({ %$user, _src => 'dev', _fp => _quick_fingerprint($picked), _lyn_admin => 1 }, purpose => 'lyn.admin');
    my $cookie = Lyn::Auth->session_cookie($tok, cookie_name => COOKIE_NAME);
    Lyn::Auth->clear_cache;

    return Lyn::Http::Response->json(
        { ok => JSON::PP::true, user => $user },
        headers => { 'Set-Cookie' => $cookie },
    );
}

# The developer at this computer, while nothing else says who may come in. (The Host may still be a tunnel's.)
sub _is_developer ($self, $req) {
    return $self->{allow_loopback_dev} && !Lyn::Env->is_production && !$self->_has_explicit_security
        && Lyn::Http::LocalVisitor->is_local($req) ? 1 : 0;
}

# Every browser and tunnel sends Host; a request without one is a local program's. A name in allowed_hosts doesn't
# count: it may be a tunnel's, or one that a page elsewhere points at 127.0.0.1 (DNS rebinding).
sub _asks_for_this_computer ($req) {
    my $host = $req->header('host') // '';
    return $host !~ /\S/ || Lyn::Http::LocalVisitor->is_local_host($host) ? 1 : 0;
}

# The quick sign-in asks for no password, so it is only for the developer at this computer, at a name of this computer
sub _may_sign_in_quickly ($self, $req) { return $self->_is_developer($req) && _asks_for_this_computer($req) ? 1 : 0 }

sub _dev_admin_accounts ($self, $req) {
    return [] unless $self->_may_sign_in_quickly($req);
    my $all = Lyn::Auth->impersonatable_accounts(50);
    my @admins;
    for my $acc (@$all) {
        next unless ref($acc) eq 'HASH';
        my $role = lc(_trim($acc->{role} // ''));
        next unless $ADMIN_ROLES{$role};
        push @admins, $acc;
    }
    return \@admins;
}

sub _require_admin_call ($self, $req) {
    if (($req->header(HEADER) // '') ne '1') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Missing ' . HEADER . ' header' }, status => 403);
    }
    my $site = $req->header('sec-fetch-site');
    if (defined($site) && lc($site) ne 'same-origin' && lc($site) ne 'none') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Cross-site requests to Lyn Admin are not allowed' }, status => 403);
    }
    my $origin = $req->header('origin');
    if (defined($origin) && length($origin) && $origin ne 'null') {
        my $origin_host = _host_of_origin($origin);
        my $host = lc($req->header('host') // '');
        if (!defined($origin_host) || $host eq '' || $origin_host ne _normalize_host($host, $origin)) {
            return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Cross-origin requests to Lyn Admin are not allowed' }, status => 403);
        }
    }
    return undef;
}

# Another site's page can point a name of its own at 127.0.0.1 (DNS rebinding); only the Host header gives it away. In
# development only localhost, IP addresses and allowed names are answered, also when LYN_ADMIN_PASSWORD(_HASH) is set:
# a password doesn't stop such a page from getting here. With a guard, ability or authenticator, or a password on a
# server, the names count only when some are listed.
sub _host_error ($self, $req) {
    my $allowed = Lyn::Http::LocalVisitor->allowed_names($self->{allowed_hosts}, HOSTS_ENV);
    my $strict  = !defined($self->{guard}) && !defined($self->{ability}) && !defined($self->{authenticate})
        && ($self->{allow_loopback_dev} || !$self->has_env_credentials);
    return undef if !$strict && !%$allowed;

    my $raw = $req->header('host');
    return undef unless defined($raw) && $raw =~ /\S/;
    my $name = Lyn::Http::LocalVisitor->host_name($raw);
    return undef if defined($name) && $allowed->{$name};
    return undef if $strict && (Lyn::Http::LocalVisitor->is_local_host($raw) || Lyn::Http::LocalVisitor->is_ip_host($raw));
    my $shown = substr($name // _trim($raw), 0, 200) =~ s/[^\x21-\x7e]/?/gr;
    return Lyn::Http::Response->json({
        ok    => JSON::PP::false,
        error => "Lyn Admin does not answer to Host '$shown'. Add " . HOSTS_ENV . "=$shown or pass allowed_hosts => [...] to \$app->admin().",
    }, status => 403);
}

sub _with_security_headers ($res) {
    my %sec = (
        'Cache-Control'               => 'no-store',
        'X-Content-Type-Options'      => 'nosniff',
        'X-Frame-Options'             => 'DENY',
        'Content-Security-Policy'     => "frame-ancestors 'none'",
        'Cross-Origin-Resource-Policy' => 'same-origin',
        'Referrer-Policy'             => 'no-referrer',
    );
    for my $k (keys %sec) {
        $res->set_header($k, $sec{$k}) unless defined $res->header($k);
    }
    return $res;
}

sub _expects_json ($req) {
    return (($req->header('accept') // '') =~ /json/i) ? 1 : 0;
}

sub _host_of_origin ($origin) {
    return undef unless $origin =~ m{\A(https?)://(\[[^\]]+\]|[^/:]+)(?::(\d+))?(?:/|\z)}i;
    my ($scheme, $host, $port) = (lc($1), lc($2), $3);
    $port //= ($scheme eq 'https' ? 443 : 80);
    return "$host:$port";
}

sub _normalize_host ($host, $origin) {
    return $host if $host =~ /:\d+\z/ && $host !~ /\A\[/;
    return $host if $host =~ /\A\[[^\]]+\]:\d+\z/;
    my $scheme = ($origin =~ /\Ahttps:/i) ? 'https' : 'http';
    return $host . ':' . ($scheme eq 'https' ? 443 : 80);
}

sub _rel_source ($self, $file, $line = 0) {
    return '' unless defined($file) && length($file);
    my $root = $self->{project}->config->root // '';
    $root =~ s{/*\z}{/} if length($root);
    my $shown = (length($root) && index($file, $root) == 0) ? substr($file, length($root)) : $file;
    return ($line && int($line) > 0) ? "$shown:" . int($line) : $shown;
}

sub _humanize ($text) {
    my $s = defined($text) ? "$text" : '';
    $s =~ s/([a-z])([A-Z])/$1 $2/g;
    $s =~ tr/_.-/   /;
    $s =~ s/\s+/ /g;
    $s =~ s/^\s+|\s+$//g;
    return join(' ', map { ucfirst(lc($_)) } split(/\s+/, $s));
}

sub _slugify ($text) {
    my $s = lc(defined($text) ? "$text" : '');
    $s =~ s/[^a-z0-9]+/-/g;
    $s =~ s/\A-+|-+\z//g;
    return length($s) ? $s : 'general';
}

sub _trim ($s) {
    return '' unless defined $s;
    my $t = "$s";
    $t =~ s/\A\s+//;
    $t =~ s/\s+\z//;
    return $t;
}

sub _html_esc ($s) {
    my %name = ('&' => '&amp;', '<' => '&lt;', '>' => '&gt;', '"' => '&quot;', "'" => '&#39;');
    my $text = ($s // '') =~ s/([&<>"'])/$name{$1}/gr;
    utf8::encode($text);
    return $text;
}

# -----------------------------------------------------------------------------
# The pages (lib/Lyn/Dev/ui: the same files in every Lyn port)

sub _render_html ($self) {
    return Lyn::Dev::Ui->page('admin.html',
        __BASE_JSON__    => Lyn::Dev::Ui->script_json($self->{prefix}),
        __ADMIN_TITLE__  => _html_esc($self->{title}),
        __ADMIN_PREFIX__ => _html_esc($self->{prefix}),
    );
}

sub _render_login_html ($self, $req) {
    my %data = (
        studioUrl   => $self->_studio_url,
        # (none while the database can't be read: signing in says why)
        devAccounts => [ map { _normalize_user($_) } @{ (eval { $self->_dev_admin_accounts($req) }) // [] } ],
    );
    # At a name such as myapp.test the quick sign-in isn't there: the page says where it is
    $data{openAtLocalhost} = JSON::PP::true if $self->_is_developer($req) && !_asks_for_this_computer($req) && $self->_has_db_users_table;
    return Lyn::Dev::Ui->page('admin-login.html',
        __BASE_JSON__    => Lyn::Dev::Ui->script_json($self->{prefix}),
        __ADMIN_TITLE__  => _html_esc($self->{title}),
        __ADMIN_PREFIX__ => _html_esc($self->{prefix}),
        __LOGIN_JSON__   => Lyn::Dev::Ui->script_json(\%data),
    );
}

sub _render_forbidden_html ($self, $reason) {
    return Lyn::Dev::Ui->page('admin-forbidden.html',
        __BASE_JSON__    => Lyn::Dev::Ui->script_json($self->{prefix}),
        __ADMIN_TITLE__  => _html_esc($self->{title}),
        __ADMIN_PREFIX__ => _html_esc($self->{prefix}),
        __REASON__       => _html_esc($reason),
    );
}

sub _studio_url ($self) {
    my $url = ref($self->{studio_url}) eq 'CODE' ? $self->{studio_url}->() : $self->{studio_url};
    return defined $url ? "$url" : undef;
}

1;
