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
use Lyn::Env;
use Lyn::Errors;
use Lyn::Permissions;
use Lyn::Runtime::ComponentContext;
use Lyn::Http::Request;
use Lyn::Http::Response;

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
my $DUMMY_HASH;

# Roles that administer everything, for the dev sign-in list and for managing roles and permissions
my %ADMIN_ROLES = map { $_ => 1 } qw(admin super superadmin super_admin owner);

use constant {
    LOGIN_PER_ADDRESS => 10,     # attempts per client address in a minute
    LOGIN_PER_ACCOUNT => 30,     # failed attempts per account in 15 minutes, whatever the address
    ACCOUNT_WINDOW    => 900,
    MAX_LOGIN_BODY    => 65_536,
};

sub reset_rate_limits ($class = __PACKAGE__) {
    %LOGIN_BUCKETS   = ();
    %ACCOUNT_BUCKETS = ();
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
        title              => $opts{title} // 'Lyn Admin',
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
        $data = (ref($data) eq 'HASH' && $data->{_lyn_admin}) ? _current_account($data) : undef;
        $req->{_lyn_admin_session} = { token => $token, data => $data };
        return $data;
    }
    return undef;
}

# The signed-in account as it is now, or undef when it may no longer use this session. The token alone would keep
# a removed or demoted administrator in for as long as it lasts, and survive a password change.
#   _src db:  the users row, read again: it must exist and have the password it had at login
#   _src env: LYN_ADMIN_PASSWORD(_HASH) must be unchanged
#   _src dev: the localhost picker: never in production, and the account must still have an admin role
# Accounts from an `authenticate` callback are the app's own: Lyn::Auth->revoke_user_sessions($id) ends theirs.
sub _current_account ($data) {
    my $src = $data->{_src} // 'app';
    return $data if $src eq 'app';
    if ($src eq 'db') {
        my $row = eval { Lyn::Db->table(Lyn::Auth->table_name)->where(Lyn::Auth->id_column, $data->{id})->first };
        return undef unless ref($row) eq 'HASH'
            && Lyn::Auth->secure_compare(_fingerprint('db', _stored_password($row)), $data->{_fp} // '');
        return { %$data, %{ _normalize_user($row) } };
    }
    if ($src eq 'env') {
        return Lyn::Auth->secure_compare(_env_fingerprint(), $data->{_fp} // '') ? $data : undef;
    }
    return undef if $src ne 'dev' || Lyn::Env->is_production;
    my $acc = Lyn::Auth->find_account(id => $data->{id}) // return undef;
    return undef unless $ADMIN_ROLES{ lc(_trim($acc->{role} // '')) };
    return { %$data, %{ _normalize_user($acc) } };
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

sub handle ($self, $req, $raw_peer = undef) {
    my $sub = substr($req->path, length($self->{prefix}));
    my $is_api = (index($sub, '/api/') == 0) ? 1 : 0;

    # Always enforce Host allow-list & loopback peer before login endpoints too
    if (my $host_err = $self->_host_error($req)) {
        return _with_security_headers($host_err);
    }
    if ($self->{allow_loopback_dev}
        && !$self->_has_explicit_security) {
        my $peer = $raw_peer // $req->remote_addr // '';
        if (!_is_loopback_ip($peer) || _is_proxied($req)) {
            return _with_security_headers(Lyn::Http::Response->json({
                ok    => JSON::PP::false,
                error => 'Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured',
            }, status => 403));
        }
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
        my $html = $req->method eq 'HEAD' ? '' : $self->_render_login_html($req, $raw_peer);
        return _with_security_headers(Lyn::Http::Response->html($html));
    }

    if ($sub eq '/api/login' || $sub eq '/api/logout' || $sub eq '/api/dev-login') {
        if (my $call_err = $self->_require_admin_call($req)) {
            return _with_security_headers($call_err);
        }
        my $res = $sub eq '/api/login'     ? $self->_api_login($req)
                : $sub eq '/api/dev-login' ? $self->_api_dev_login($req, $raw_peer)
                :                            $self->_api_logout($req);
        return _with_security_headers($res);
    }

    if (my $refused = $self->_access_error($req, $is_api, $raw_peer)) {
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
        return _with_security_headers($self->_handle_api($action, $req));
    }

    return _with_security_headers(Lyn::Http::Response->text('Not Found', status => 404));
}

# -----------------------------------------------------------------------------
# Discovery

sub discover ($self, $filter_by_user = 0, $active_user = undef) {
    my $proj = $self->{project};
    $proj->reload_if_changed if $proj->config->dev;

    my (@items, %handlers, %seen_fn);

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
        next if $filter_by_user && !$self->_can_user_access_item($built, $active_user);
        push @items, $built;
        $handlers{ $built->{id} } = {
            sub         => $ep->{sub},
            params      => $ep->{fn_params} // [],
            auth        => $ep->{auth},
            permissions => $ep->{permissions} // [],
            rate_limit  => $ep->{rate_limit},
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
        next if $filter_by_user && !$self->_can_user_access_item($built, $active_user);
        push @items, $built;
        $handlers{ $built->{id} } = {
            sub         => $fn->{code},
            params      => $fn->{params} // [],
            auth        => $fn->{auth},
            permissions => $fn->{permissions} // [],
            rate_limit  => $fn->{rate_limit},
            meta        => $built,
        };
    }

    # 3. Admin-only `.lynp` functions (annotated with `admin(...)`, NOT routes, NOT called by JSX)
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
        next if $filter_by_user && !$self->_can_user_access_item($built, $active_user);
        push @items, $built;
        $handlers{ $built->{id} } = {
            sub         => $fn->{sub},
            params      => $fn->{params} // [],
            auth        => $fn->{auth},
            permissions => $fn->{permissions} // [],
            rate_limit  => $fn->{rate_limit},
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
        next if $filter_by_user && !$self->_can_user_access_item($item, $active_user);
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
                slug        => _slugify($gname),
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
        discovery    => $self->{include_all} ? 'all' : 'convention',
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

    my $auto_load = defined($adm->auto_load)
        ? ($adm->auto_load ? 1 : 0)
        : (Lyn::Admin->default_auto_load($adm->type) && !$has_required ? 1 : 0);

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
        ability      => $ability,
        method       => $opts{method} // 'POST',
        path         => $opts{path},
        fn           => $fn,
        placeholders => $opts{placeholders} // [],
        hasUpload    => $has_upload ? JSON::PP::true : JSON::PP::false,
        params       => $params,
        columns      => [ @{ $adm->columns // [] } ],
        source       => $opts{source} // '',
        confirm      => $adm->confirm,
        danger       => $adm->danger ? JSON::PP::true : JSON::PP::false,
        autoLoad     => $auto_load ? JSON::PP::true : JSON::PP::false,
        submitLabel  => $submit,
        discovery    => $opts{discovery} // 'attribute',
    };
}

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
            perlType    => $perl_type,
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

sub _handle_api ($self, $action, $req) {
    my $res = eval {
        return $self->_rbac_refused               if $action =~ m{\Arbac(?:/|\z)} && !$self->_may_manage($req);
        return $self->_api_schema($req)           if $action eq 'schema';
        return $self->_api_invoke($req)           if $action eq 'invoke';
        return $self->_api_rbac_state($req)       if $action eq 'rbac';
        return $self->_api_rbac_permissions($req) if $action eq 'rbac/permissions';
        return $self->_api_rbac_roles($req)       if $action eq 'rbac/roles';
        return $self->_api_rbac_groups($req)      if $action eq 'rbac/groups';
        return $self->_api_rbac_inspect($req)     if $action eq 'rbac/inspect';
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Unknown admin API endpoint' }, status => 404);
    };
    if (my $err = $@) {
        my $msg = blessed($err) && $err->can('message') ? $err->message : "$err";
        $msg =~ s/\s+\z//;
        if ($msg =~ /\A(?:Invalid|Role|User group|Permission|Specify)/i) {
            return Lyn::Http::Response->json({ ok => JSON::PP::false, error => $msg }, status => 422);
        }
        my $shown = ($self->{allow_loopback_dev} || $self->{project}->config->dev) ? $msg : 'Internal Server Error';
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => $shown }, status => 500);
    }
    return $res;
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

    my $perm_objects = Lyn::Permissions->discover_in_project($self->{project});
    my $roles_cnt    = scalar(@{ Lyn::Permissions->list_roles });
    my $groups_cnt   = scalar(@{ Lyn::Permissions->list_user_groups });

    my $studio_url = ref($self->{studio_url}) eq 'CODE' ? $self->{studio_url}->() : $self->{studio_url};

    return Lyn::Http::Response->json({
        ok             => JSON::PP::true,
        title          => $self->{title},
        prefix         => $self->{prefix},
        framework      => 'lyn-perl',
        perlVersion    => "$^V",
        rpcPath        => $self->{rpc_path},
        studioUrl      => $studio_url,
        mode           => $self->_has_explicit_security ? 'guarded' : 'dev-loopback',
        loggedIn       => defined($user) ? JSON::PP::true : JSON::PP::false,
        loginAvailable => $self->_has_auth_backend ? JSON::PP::true : JSON::PP::false,
        user           => $user,
        rbacAllowed    => $self->_may_manage($req) ? JSON::PP::true : JSON::PP::false,
        rbacSummary    => {
            permissions => scalar(@$perm_objects),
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

sub _api_invoke ($self, $req) {
    if ($req->method ne 'POST') {
        return Lyn::Http::Response->json(
            { ok => JSON::PP::false, error => 'Method Not Allowed' },
            status  => 405,
            headers => { 'Allow' => 'POST' },
        );
    }
    my $payload = $req->json;
    if (ref($payload) ne 'HASH' || !defined($payload->{id}) || _trim($payload->{id}) eq '') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Specify an admin item id' }, status => 400);
    }
    my $id   = _trim($payload->{id});
    my $args = $payload->{args} // {};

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
            my @call_args = _bind_invoke_args($target->{params}, $args, $req, $target->{registered});
            return $target->{sub}->(@call_args);
        });
    };
    my $err = $@;
    my $ms  = sprintf('%.2f', (time() - $t0) * 1000) + 0;

    if ($err) {
        if (blessed($err) && $err->isa('Lyn::ValidationError')) {
            return Lyn::Http::Response->json({
                ok         => JSON::PP::false,
                status     => 422,
                error      => $err->message,
                errors     => $err->errors,
                durationMs => $ms,
            }, status => 422);
        }
        if (blessed($err) && $err->isa('Lyn::RpcError')) {
            my %body = (
                ok         => JSON::PP::false,
                status     => $err->status || 400,
                error      => $err->message,
                durationMs => $ms,
            );
            $body{data} = $err->data if defined $err->data;
            return Lyn::Http::Response->json(\%body, status => $err->status || 400);
        }
        my $raw_msg = blessed($err) && $err->can('message') ? $err->message : "$err";
        $raw_msg =~ s/\s+\z//;
        my $shown = ($self->{allow_loopback_dev} || $self->{project}->config->dev) ? $raw_msg : 'Internal Server Error';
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

sub _bind_invoke_args ($params, $args, $req, $is_registered) {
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
            push @bound, $map->{$n};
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
    # split_keys: a stored "a|b" grants both, while allows("a|b") asks for either
    return (grep { !Lyn::Auth->allows($_, $user) } map { @{ Lyn::Permissions::split_keys($_) } } @permissions) ? 0 : 1;
}

sub _rbac_refused ($self) {
    return Lyn::Http::Response->json({
        ok    => JSON::PP::false,
        error => "Managing access control needs an administrator, or the '" . RBAC_ABILITY . "' permission for what you hold yourself.",
    }, status => 403);
}

# Every permission the given roles grant; dies for a role that doesn't exist (a group holding the id of a role
# created later would silently get that role)
sub _permissions_of_roles ($self, @ids) {
    my %roles = map { $_->{id} => $_ } @{ Lyn::Permissions->list_roles };
    return map { @{ ($roles{$_} // die "Role #$_ not found.\n")->{permissions} // [] } } @ids;
}

sub _api_rbac_state ($self, $req) {
    if ($req->method ne 'GET') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'GET' });
    }
    my $db_available = Lyn::Db->has_connection ? 1 : 0;
    if ($db_available && !Lyn::Permissions->has_tables) {
        eval { Lyn::Permissions->ensure_tables; };
    }
    my $permissions = Lyn::Permissions->discover_in_project($self->{project});
    my $roles       = Lyn::Permissions->list_roles;
    my $groups      = Lyn::Permissions->list_user_groups;
    my $users       = $self->_rbac_users;

    return Lyn::Http::Response->json({
        ok          => JSON::PP::true,
        dbAvailable => $db_available ? JSON::PP::true : JSON::PP::false,
        storageMode => $db_available ? 'database' : 'memory',
        permissions => $permissions,
        roles       => $roles,
        groups      => $groups,
        users       => $users,
    });
}

sub _api_rbac_permissions ($self, $req) {
    if ($req->method eq 'POST') {
        my $body = $req->json;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'JSON payload required' }, status => 400)
            unless ref($body) eq 'HASH';
        return $self->_rbac_refused unless $self->_may_manage($req, $body->{key} // '');
        my $saved = Lyn::Permissions->save_custom_permission(
            $body->{key} // '',
            label       => $body->{label}       // '',
            category    => $body->{category}    // '',
            description => $body->{description} // '',
        );
        return Lyn::Http::Response->json({ ok => JSON::PP::true, permission => $saved });
    }
    if ($req->method eq 'DELETE') {
        my $body = $req->json;
        my $key  = ref($body) eq 'HASH' ? ($body->{key} // '') : ($req->query('key') // '');
        return $self->_rbac_refused unless $self->_may_manage($req, $key);    # (it is taken from every role)
        my $del  = Lyn::Permissions->delete_custom_permission($key);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, deleted => $del ? JSON::PP::true : JSON::PP::false });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST, DELETE' });
}

sub _api_rbac_roles ($self, $req) {
    if ($req->method eq 'POST') {
        my $body = $req->json;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'JSON payload required' }, status => 400)
            unless ref($body) eq 'HASH';
        my $id    = (defined($body->{id}) && int($body->{id}) > 0) ? int($body->{id}) : undef;
        my $name  = $body->{name} // '';
        my $slug  = defined($body->{slug}) ? "$body->{slug}" : undef;
        my $desc  = $body->{description} // '';
        my $perms = ref($body->{permissions}) eq 'ARRAY' ? [ map { "$_" } @{ $body->{permissions} } ] : [];

        return $self->_rbac_refused
            unless $self->_may_manage($req, @$perms, (defined($id) ? $self->_permissions_of_roles($id) : ()));
        my $role = defined($id)
            ? Lyn::Permissions->update_role($id, name => $name, description => $desc, permissions => $perms, slug => $slug)
            : Lyn::Permissions->create_role($name, slug => $slug, description => $desc, permissions => $perms);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, role => $role });
    }
    if ($req->method eq 'DELETE') {
        my $body = $req->json;
        my $id   = int((ref($body) eq 'HASH' ? $body->{id} : $req->query('id')) // 0);
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Role id is required' }, status => 400)
            unless $id > 0;
        my $had = Lyn::Permissions->get_role($id);
        return $self->_rbac_refused unless $self->_may_manage($req, $had ? @{ $had->{permissions} } : ());
        my $del = Lyn::Permissions->delete_role($id);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, deleted => $del ? JSON::PP::true : JSON::PP::false });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST, DELETE' });
}

sub _api_rbac_groups ($self, $req) {
    if ($req->method eq 'POST') {
        my $body = $req->json;
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'JSON payload required' }, status => 400)
            unless ref($body) eq 'HASH';
        my $id         = (defined($body->{id}) && int($body->{id}) > 0) ? int($body->{id}) : undef;
        my $name       = $body->{name} // '';
        my $slug       = defined($body->{slug}) ? "$body->{slug}" : undef;
        my $desc       = $body->{description} // '';
        my $role_ids   = ref($body->{roleIds})   eq 'ARRAY' ? [ map { int($_) } @{ $body->{roleIds} } ]   : [];
        my $member_ids = ref($body->{memberIds}) eq 'ARRAY' ? [ map { "$_" }    @{ $body->{memberIds} } ] : [];

        my $old = defined($id) ? Lyn::Permissions->get_user_group($id) : undef;
        return $self->_rbac_refused
            unless $self->_may_manage($req, $self->_permissions_of_roles(@$role_ids), $old ? @{ $old->{effectivePermissions} } : ());
        my $group = defined($id)
            ? Lyn::Permissions->update_user_group($id, name => $name, description => $desc, role_ids => $role_ids, member_ids => $member_ids, slug => $slug)
            : Lyn::Permissions->create_user_group($name, slug => $slug, description => $desc, role_ids => $role_ids, member_ids => $member_ids);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, group => $group });
    }
    if ($req->method eq 'DELETE') {
        my $body = $req->json;
        my $id   = int((ref($body) eq 'HASH' ? $body->{id} : $req->query('id')) // 0);
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'User group id is required' }, status => 400)
            unless $id > 0;
        my $old = Lyn::Permissions->get_user_group($id);
        return $self->_rbac_refused unless $self->_may_manage($req, $old ? @{ $old->{effectivePermissions} } : ());
        my $del = Lyn::Permissions->delete_user_group($id);
        return Lyn::Http::Response->json({ ok => JSON::PP::true, deleted => $del ? JSON::PP::true : JSON::PP::false });
    }
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST, DELETE' });
}

sub _api_rbac_inspect ($self, $req) {
    if ($req->method ne 'GET') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'GET' });
    }
    my $uid_raw = _trim($req->query('userId') // '');
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Specify userId' }, status => 400)
        unless length($uid_raw);
    my $uid  = ($uid_raw =~ /\A\d+\z/) ? int($uid_raw) : $uid_raw;
    my $info = Lyn::Permissions->inspect_user($uid);
    my $chk  = _trim($req->query('check') // '');
    if (length($chk)) {
        $info->{check} = {
            key     => $chk,
            allowed => Lyn::Permissions->allowed($chk, $info->{user}) ? JSON::PP::true : JSON::PP::false,
        };
    }
    # Only who it is: the users row may hold API tokens, reset codes and the like
    $info->{user} = _normalize_user($info->{user});
    return Lyn::Http::Response->json({ ok => JSON::PP::true, %$info });
}

sub _rbac_users ($self) {
    my $table  = Lyn::Auth->table_name;
    my $id_col = Lyn::Auth->id_column;
    my $pw_col = Lyn::Auth->password_column;
    return [] unless Lyn::Db->has_connection && Lyn::Db->has_table($table);
    my $rows = eval { Lyn::Db->table($table)->order_by($id_col, 'ASC')->limit(200)->get };
    return [] unless ref($rows) eq 'ARRAY';
    my @out;
    for my $r (@$rows) {
        next unless ref($r) eq 'HASH';
        my $id = '' . ($r->{$id_col} // '');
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
    return eval { Lyn::Db->has_connection && Lyn::Db->has_table(Lyn::Auth->table_name) } ? 1 : 0;
}

sub _has_auth_backend ($self) {
    return (defined($self->{authenticate}) || $self->has_env_credentials || $self->_has_db_users_table) ? 1 : 0;
}

sub _should_require_login ($self) {
    return $self->{require_login} if defined $self->{require_login};
    return 1 if defined($self->{ability}) || defined($self->{authenticate}) || $self->has_env_credentials;
    return $self->_has_db_users_table;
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

sub _normalize_user ($user) {
    return undef unless defined $user;
    if (ref($user) eq 'HASH') {
        my $id_col = Lyn::Auth->id_column;
        return {
            id    => $user->{$id_col} // $user->{id},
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

sub _access_error ($self, $req, $is_api, $raw_peer) {
    if (ref($self->{guard}) eq 'CODE') {
        if (!$self->{guard}->($req)) {
            return $is_api
                ? Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403)
                : Lyn::Http::Response->html($self->_render_forbidden_html('Your request was rejected by the configured admin guard.'), status => 403);
        }
        return undef;
    }

    Lyn::Auth->clear_cache;
    my $needs_login   = $self->_should_require_login;
    my $admin_session = $self->_admin_session_user($req);
    my $auth_user     = _normalize_user($req->user // Lyn::Auth->user);
    my $active_user   = $admin_session // $auth_user;

    if (defined $self->{ability}) {
        unless (defined $active_user) {
            if (!$is_api && !_expects_json($req)) {
                return $self->{built_in_login}
                    ? Lyn::Http::Response->html($self->_render_login_html($req, $raw_peer))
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
                    ? Lyn::Http::Response->html($self->_render_login_html($req, $raw_peer))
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

    if ($self->{allow_loopback_dev}) {
        my $peer = $raw_peer // $req->remote_addr // '';
        if (!_is_loopback_ip($peer) || _is_proxied($req)) {
            return Lyn::Http::Response->json({
                ok    => JSON::PP::false,
                error => 'Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured',
            }, status => 403);
        }
        return undef;
    }

    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Forbidden' }, status => 403);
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
    my $payload  = $req->json;
    my $identity = ref($payload) eq 'HASH' ? $payload->{email} // $payload->{username} // '' : '';
    my $password = ref($payload) eq 'HASH' ? $payload->{password} // '' : '';
    $identity = ref($identity) ? '' : _trim($identity);
    if ($identity eq '' || ref($password) || $password eq '') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Email/username and password are required.' }, status => 422);
    }

    # The account too: guesses for one account can come from any number of addresses
    my $account_key = Digest::SHA::sha1_hex(do { my $k = lc($identity); utf8::encode($k); $k });
    ($allowed, $retry) = _account_attempt($account_key);
    return $too_many->($retry) unless $allowed;

    my $user;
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
    } elsif ($self->_has_db_users_table) {
        my $table  = Lyn::Auth->table_name;
        my $pw_col = Lyn::Auth->password_column;
        my %cols   = map { lc($_) => $_ } @{ Lyn::Db->columns($table) };
        my $row;
        if ($cols{email}) {
            $row = Lyn::Db->table($table)->where($cols{email}, lc($identity))->first;
            $row = Lyn::Db->table($table)->where($cols{email}, $identity)->first if !defined($row) && $identity ne lc($identity);
        }
        if (!defined($row) && $cols{username}) {
            $row = Lyn::Db->table($table)->where($cols{username}, $identity)->first;
        }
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

sub _api_dev_login ($self, $req, $raw_peer) {
    if ($req->method ne 'POST') {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Method Not Allowed' }, status => 405, headers => { 'Allow' => 'POST' });
    }
    unless ($self->_is_local_dev_quick_login_allowed($req, $raw_peer)) {
        return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Quick admin picker is only available on localhost in development' }, status => 403);
    }
    my $payload = $req->json;
    my $target_id = (ref($payload) eq 'HASH' && defined($payload->{id})) ? "$payload->{id}" : '';
    return Lyn::Http::Response->json({ ok => JSON::PP::false, error => 'Specify an admin account id' }, status => 422)
        unless length($target_id);

    my $accounts = $self->_dev_admin_accounts($req, $raw_peer);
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
    my $tok    = Lyn::Auth->encode_session({ %$user, _src => 'dev', _lyn_admin => 1 }, purpose => 'lyn.admin');
    my $cookie = Lyn::Auth->session_cookie($tok, cookie_name => COOKIE_NAME);
    Lyn::Auth->clear_cache;

    return Lyn::Http::Response->json(
        { ok => JSON::PP::true, user => $user },
        headers => { 'Set-Cookie' => $cookie },
    );
}

sub _is_local_dev_quick_login_allowed ($self, $req, $raw_peer) {
    return 0 unless $self->{allow_loopback_dev};
    return 0 if Lyn::Env->is_production;
    return 0 if _is_proxied($req);
    # A web page under a name that resolves to 127.0.0.1 (DNS rebinding) sends its own name as Host. The general
    # check (_host_error) lets any Host through once an ability or login is configured.
    my $host = _host_name($req->header('host'));
    return 0 if defined($host) && $host ne 'localhost' && $host !~ /\.localhost\z/ && !_is_loopback_ip($host);
    return _is_loopback_ip($raw_peer // $req->remote_addr // '');
}

sub _dev_admin_accounts ($self, $req, $raw_peer) {
    return [] unless $self->_is_local_dev_quick_login_allowed($req, $raw_peer);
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

sub _host_error ($self, $req) {
    my $allowed = $self->_allowed_host_names;
    return undef if $self->_has_explicit_security && !@$allowed;

    my $raw = $req->header('host');
    return undef unless defined($raw) && $raw =~ /\S/;

    my $name = _host_name($raw);
    if (defined($name) && grep { $_ eq $name } @$allowed) {
        return undef;
    }
    if (defined($name) && !$self->_has_explicit_security
        && ($name eq 'localhost' || $name =~ /\.localhost\z/ || _is_ip($name))) {
        return undef;
    }
    my $shown = $name // _trim($raw);
    return Lyn::Http::Response->json({
        ok    => JSON::PP::false,
        error => "Lyn Admin does not answer to Host '$shown'. Add " . HOSTS_ENV . "=$shown or pass allowed_hosts => [...] to \$app->admin().",
    }, status => 403);
}

sub _allowed_host_names ($self) {
    my @all = @{ $self->{allowed_hosts} // [] };
    my $env_hosts = Lyn::Env->get(HOSTS_ENV);
    push @all, split(/,/, $env_hosts) if defined $env_hosts && length($env_hosts);
    my (%seen, @names);
    for my $h (@all) {
        my $n = _host_name($h);
        push @names, $n if defined($n) && !$seen{$n}++;
    }
    return \@names;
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

sub _is_proxied ($req) {
    return $req->is_proxied;
}

sub _is_loopback_ip ($ip) {
    my $s = lc(_trim($ip // ''));
    return 1 if $s eq 'localhost' || $s eq '::1' || $s =~ /\A127\.\d{1,3}\.\d{1,3}\.\d{1,3}\z/ || $s =~ /\A::ffff:127\./;
    return 0;
}

sub _is_ip ($host) {
    return 1 if $host =~ /\A\d{1,3}(?:\.\d{1,3}){3}\z/;
    return 1 if $host =~ /\A[0-9a-f:]+\z/i && $host =~ /:/;
    return 0;
}

sub _host_name ($raw) {
    my $h = lc(_trim($raw // ''));
    return undef unless length($h);
    if ($h =~ /\A\[([^\]]+)\]/) { return $1; }
    return $h if (() = $h =~ /:/g) > 1;
    $h =~ s/:\d+\z//;
    return length($h) ? $h : undef;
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
    return '' unless defined $s;
    my $t = "$s";
    $t =~ s/&/&amp;/g;
    $t =~ s/</&lt;/g;
    $t =~ s/>/&gt;/g;
    $t =~ s/"/&quot;/g;
    $t =~ s/'/&#39;/g;
    return $t;
}

sub _json_for_html ($val) {
    my $j = $JSON->encode($val);
    $j =~ s/</\\u003c/g;
    $j =~ s/>/\\u003e/g;
    $j =~ s/&/\\u0026/g;
    $j =~ s/\x{2028}/\\u2028/g;
    $j =~ s/\x{2029}/\\u2029/g;
    return $j;
}

# -----------------------------------------------------------------------------
# HTML Renderers (Studio-matched Dark/Light UI, 100% Inline SVG Icons, Zero Emojis)

sub _render_html ($self) {
    my $base_json  = _json_for_html($self->{prefix});
    my $title_esc  = _html_esc($self->{title});
    my $prefix_esc = _html_esc($self->{prefix});

    my $html = <<'ADMIN_HTML';
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>__ADMIN_TITLE__ — Application Admin Console</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--panel2:#3a3a3a;--code-bg:#1c1c1c;--border:#444444;--border-hover:#5c6385;--th-bg:rgba(255,255,255,.04);--text:#e6e6e6;--muted:#a6a6a6;--group:#8c8c8c;--accent:#8892bf;--accent2:#4f5b93;--accent-text:#c8cff0;--accent-soft:rgba(136,146,191,.2);--accent-border:rgba(136,146,191,.45);--btn-text:#ffffff;--link:#99a7e0;--ok:#34d399;--ok-text:#6ee7b7;--warn:#f59e0b;--warn-text:#fcd34d;--err:#f43f5e;--err-text:#fda4af;--info-text:#93c5fd;--teal-text:#c8cff0;--h1-border:#4f5b93;--tb-bg:#4f5b93;--tb-border:#353d66;--tb-active:#353d66;--tb-text:#eef0fa;--tb-pill-bg:rgba(0,0,0,.22);--tb-pill-border:rgba(255,255,255,.22);--side-bg:#222222;--side-border:#383838;--side-text:#cccccc;--side-muted:#8f8f8f;--side-hover:#2e2e2e;--side-active:#3d4775;--side-active-text:#ffffff;--topbar-h:52px;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--panel2:#e6e8f2;--code-bg:#f7f7f7;--border:#cccccc;--border-hover:#8892bf;--th-bg:#eceef6;--text:#333333;--muted:#666666;--group:#999999;--accent:#4f5b93;--accent2:#8892bf;--accent-text:#364070;--accent-soft:rgba(79,91,147,.12);--accent-border:rgba(79,91,147,.35);--btn-text:#ffffff;--link:#336699;--ok:#059669;--ok-text:#047857;--warn:#d97706;--warn-text:#b45309;--err:#cc2244;--err-text:#b91c1c;--info-text:#336699;--teal-text:#4f5b93;--h1-border:#c4c9df;--tb-bg:#8892bf;--tb-border:#4f5b93;--tb-active:#4f5b93;--tb-text:#ffffff;--tb-pill-bg:rgba(53,61,102,.32);--tb-pill-border:rgba(255,255,255,.28);--side-bg:#333333;--side-border:#444444;--side-text:#d4d4d4;--side-muted:#999999;--side-hover:#404040;--side-active:#4f5b93;--side-active-text:#ffffff;color-scheme:light}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column;overflow-x:hidden}
  .ico{display:inline-block;vertical-align:middle;flex-shrink:0}
  .topbar{position:sticky;top:0;z-index:30;height:var(--topbar-h);background:var(--tb-bg);border-bottom:4px solid var(--tb-border);display:flex;align-items:stretch;justify-content:space-between;gap:8px;padding:0 14px;color:var(--tb-text);box-shadow:0 2px 6px rgba(0,0,0,.18)}
  .tb-left,.tb-center,.tb-right{display:flex;align-items:center;gap:6px;min-width:0}
  .tb-center{align-items:stretch;gap:0;overflow-x:auto;scrollbar-width:none;flex:1;justify-content:center}
  .tb-center::-webkit-scrollbar{display:none}
  .tb-right{flex-shrink:0}
  .tb-brand{display:flex;align-items:center;gap:7px;font-weight:700;font-size:15px;white-space:nowrap;padding-right:6px;color:#ffffff;letter-spacing:-.01em}
  .php-mark{display:inline-flex;align-items:center;justify-content:center;padding:2px 12px 4px;border-radius:999px;background:#4f5b93;border:2px solid rgba(255,255,255,.8);color:#ffffff;font:italic 800 20px/1.05 ui-sans-serif,system-ui,sans-serif;letter-spacing:-.02em;text-shadow:0 1px 2px rgba(0,0,0,.35)}
  .icon-btn{background:var(--tb-pill-bg);border:1px solid var(--tb-pill-border);color:#ffffff;width:28px;height:28px;padding:0;line-height:1;border-radius:3px;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;flex-shrink:0}
  .icon-btn:hover{background:rgba(0,0,0,.34)}
  .top-nav{background:none;border:none;color:var(--tb-text);padding:0 12px;border-radius:0;cursor:pointer;font:500 13px/1 "Fira Sans",ui-sans-serif,system-ui;white-space:nowrap;display:inline-flex;align-items:center;gap:6px;opacity:.92;transition:background .12s,opacity .12s}
  .top-nav:hover{background:rgba(0,0,0,.14);opacity:1;color:#ffffff}
  .top-nav.active{background:var(--tb-active);color:#ffffff;opacity:1;box-shadow:inset 0 3px 5px rgba(0,0,0,.22)}
  .top-count{font:600 10px/1 ui-monospace,monospace;padding:2px 5px;border-radius:3px;background:rgba(0,0,0,.22);color:rgba(255,255,255,.88)}
  .pill{display:inline-flex;align-items:center;gap:5px;padding:4px 9px;border-radius:3px;font-size:12px;line-height:1;background:var(--panel2);border:1px solid var(--border);color:var(--text);white-space:nowrap;cursor:pointer;text-decoration:none}
  .pill:hover{border-color:var(--border-hover)}
  .topbar .pill{height:28px;padding:0 9px;line-height:1;background:var(--tb-pill-bg);border-color:var(--tb-pill-border);color:#ffffff;font-family:inherit}
  .topbar .pill:hover{background:rgba(0,0,0,.34);border-color:rgba(255,255,255,.45)}
  .shell{display:flex;flex:1;min-height:calc(100vh - var(--topbar-h));min-width:0}
  aside.sidebar{width:248px;background:var(--side-bg);color:var(--side-text);border-right:1px solid var(--side-border);padding:0;display:flex;flex-direction:column;flex-shrink:0;position:sticky;top:var(--topbar-h);height:calc(100vh - var(--topbar-h));overflow:hidden;transition:width .15s ease}
  body.sidebar-collapsed aside.sidebar{width:0;border-right:none}
  .side-main{flex:1 1 auto;min-height:0;overflow-y:auto;padding:14px 10px 10px;display:flex;flex-direction:column;gap:3px}
  .side-docs{flex:0 0 auto;max-height:46%;min-height:0;display:flex;flex-direction:column;border-top:1px solid var(--side-border);background:rgba(0,0,0,.14)}
  .side-docs-head{flex:0 0 auto;display:flex;align-items:center;justify-content:space-between;gap:6px;padding:9px 12px 7px;font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--side-muted);border-bottom:1px dotted rgba(255,255,255,.12);background:rgba(0,0,0,.18)}
  .side-docs-title{display:inline-flex;align-items:center;gap:6px}
  .side-docs-pill{background:rgba(255,255,255,.1);border:1px solid rgba(255,255,255,.18);color:var(--side-text);font:600 10px/1 "Fira Sans",ui-sans-serif,system-ui;padding:3px 7px;border-radius:3px;cursor:pointer;text-transform:none;letter-spacing:0}
  .side-docs-pill:hover,.side-docs-pill.active{background:var(--side-active);border-color:var(--side-active);color:#ffffff}
  .side-docs-list{flex:1 1 auto;min-height:0;overflow-y:auto;padding:6px 10px 10px;display:flex;flex-direction:column;gap:2px}
  .side-docs-list .nav{padding:6px 10px;font-size:12.5px}
  .side-group{font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--side-muted);padding:12px 10px 4px;border-bottom:1px dotted rgba(255,255,255,.12);margin-bottom:4px}
  .side-group:first-child{padding-top:2px}
  .nav{background:none;border:none;color:var(--side-text);text-align:left;padding:7px 10px;border-radius:3px;cursor:pointer;font:500 13px/1.3 "Fira Sans",ui-sans-serif,system-ui;display:flex;justify-content:space-between;align-items:center;gap:8px;width:100%}
  .nav:hover{background:var(--side-hover);color:#ffffff}
  .nav.active{background:var(--side-active);color:var(--side-active-text)}
  .nav-label{display:inline-flex;align-items:center;gap:7px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
  .nav-count{font:600 10px/1 ui-monospace,monospace;padding:2px 6px;border-radius:3px;background:rgba(255,255,255,.1);color:var(--side-text);flex-shrink:0;text-transform:uppercase}
  .nav.active .nav-count{background:rgba(255,255,255,.22);color:#ffffff}
  main{flex:1;padding:20px 24px;overflow-x:hidden;min-width:0;max-width:100%}
  h1{margin:0 0 18px;padding-bottom:8px;border-bottom:1px solid var(--h1-border);font-size:20px;font-weight:600;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
  .h1-title{display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:14px;margin-bottom:18px}
  .group-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(310px,1fr));gap:14px;margin-bottom:20px}
  .stat{background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--accent);border-radius:3px;padding:14px 16px}
  .stat .label{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
  .stat .val{font-size:24px;font-weight:700;margin-top:4px;word-break:break-word}
  .card{background:var(--panel);border:1px solid var(--border);border-radius:3px;margin-bottom:18px;overflow:hidden}
  .card.danger-card{border-left:3px solid var(--err)}
  .card-head{display:flex;justify-content:space-between;align-items:center;padding:10px 16px;border-bottom:1px solid var(--border);background:var(--th-bg);font-weight:600;font-size:12px;color:var(--muted);letter-spacing:.03em;gap:10px;flex-wrap:wrap}
  .card-title{color:var(--text);font-size:14px;font-weight:600;text-transform:none;letter-spacing:0;display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap}
  .card-desc{padding:10px 16px 0;font-size:13px;color:var(--muted)}
  .tbl-wrap{overflow-x:auto}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{padding:9px 14px;border-bottom:1px solid var(--border);text-align:left;vertical-align:top}
  th{color:var(--muted);font-weight:600;font-size:12px;background:var(--th-bg);white-space:nowrap}
  th.sortable{cursor:pointer;user-select:none}
  th.sortable:hover{color:var(--text)}
  tr:last-child td{border-bottom:none}
  code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
  pre{margin:0;padding:14px;background:var(--code-bg);overflow:auto;max-height:360px;border-radius:3px;border:1px solid var(--border);white-space:pre-wrap;word-break:break-word}
  .badge{display:inline-flex;align-items:center;gap:4px;padding:2px 7px;border-radius:3px;font-size:11px;font-weight:600;font-family:ui-monospace,monospace}
  .b-get{background:rgba(16,185,129,.15);color:var(--ok-text)}
  .b-post{background:rgba(59,130,246,.16);color:var(--info-text)}
  .b-err{background:rgba(244,63,94,.18);color:var(--err-text)}
  .b-warn{background:rgba(245,158,11,.18);color:var(--warn-text)}
  .b-attr{background:var(--accent-soft);color:var(--teal-text)}
  .btn{background:var(--accent);color:var(--btn-text);border:none;padding:7px 13px;border-radius:3px;font:600 12px/1 "Fira Sans",ui-sans-serif,system-ui;cursor:pointer;display:inline-flex;align-items:center;gap:6px}
  .btn:hover{filter:brightness(1.08)}
  .btn:disabled{opacity:.55;cursor:not-allowed}
  .btn.sec{background:var(--panel2);border:1px solid var(--border);color:var(--text)}
  .btn.danger{background:var(--err);color:#fff}
  .btn.sm{padding:5px 9px;font-size:11px}
  .row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
  input:not([type="checkbox"]):not([type="file"]),textarea,select{background:var(--code-bg);border:1px solid var(--border);color:var(--text);border-radius:3px;padding:7px 10px;font:13px ui-monospace,monospace}
  input[type="file"]{font-size:12px;color:var(--text)}
  textarea{width:100%;min-height:74px;resize:vertical}
  .form-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px;margin-bottom:12px}
  .field{display:flex;flex-direction:column;gap:4px}
  .field.full{grid-column:1 / -1}
  .field label{font-size:12px;font-weight:600;color:var(--text);display:flex;align-items:center;gap:6px}
  .field label .req{color:var(--err-text)}
  .field .help{font-size:11px;color:var(--muted)}
  .field .ferr{font-size:11px;color:var(--err-text)}
  .field.inline-check{flex-direction:row;align-items:center;gap:8px;padding-top:18px}
  .filter-bar{display:flex;gap:8px;align-items:flex-end;flex-wrap:wrap;padding:12px 16px;border-bottom:1px solid var(--border);background:rgba(0,0,0,.06)}
  .filter-bar .field{min-width:150px;flex:1;max-width:260px}
  .pad{padding:16px}
  .muted{color:var(--muted)}
  .status-banner{padding:10px 14px;border-radius:3px;margin-bottom:12px;font-size:13px;display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}
  .status-banner.ok{background:rgba(16,185,129,.12);border:1px solid rgba(16,185,129,.35);color:var(--ok-text)}
  .status-banner.err{background:rgba(244,63,94,.14);border:1px solid rgba(244,63,94,.4);color:var(--err-text)}
  .confirm-bar{padding:10px 14px;border-radius:3px;margin-top:10px;background:rgba(245,158,11,.14);border:1px solid rgba(245,158,11,.4);color:var(--warn-text);display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}
  .csv-drop{border:2px dashed var(--border);border-radius:4px;padding:18px 16px;text-align:center;background:var(--code-bg);transition:border-color .15s,background .15s;margin-bottom:12px;cursor:pointer}
  .csv-drop:hover,.csv-drop.dragover{border-color:var(--accent);background:var(--accent-soft)}
  .csv-drop-title{display:inline-flex;align-items:center;gap:8px;font-weight:600;color:var(--text);font-size:13px}
  .csv-drop-sub{font-size:12px;color:var(--muted);margin-top:4px}
  .csv-preview{border:1px solid var(--border);border-radius:3px;margin-bottom:12px;overflow:hidden}
  .csv-preview-head{padding:7px 12px;background:var(--th-bg);border-bottom:1px solid var(--border);font-size:12px;color:var(--muted);display:flex;justify-content:space-between;align-items:center}
  .bar-chart{display:flex;flex-direction:column;gap:10px}
  .bar-row{display:grid;grid-template-columns:160px 1fr 76px;gap:10px;align-items:center;font-size:13px}
  .bar-track{height:14px;background:var(--code-bg);border:1px solid var(--border);border-radius:3px;overflow:hidden}
  .bar-fill{height:100%;background:var(--accent);transition:width .2s ease}
  .bar-val{text-align:right;font-family:ui-monospace,monospace;font-size:12px;color:var(--muted)}
  .icon-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(136px,1fr));gap:8px}
  .icon-tile{display:flex;align-items:center;gap:8px;padding:8px 10px;background:var(--code-bg);border:1px solid var(--border);border-radius:3px;font:12px ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--text);cursor:pointer;text-align:left;transition:border-color .15s,background .15s}
  .icon-tile:hover{border-color:var(--accent);background:var(--accent-soft)}
  .icon-tile.copied{border-color:var(--ok);color:var(--ok-text)}
  .code-wrap{position:relative;margin-top:8px}
  .copy-btn{position:absolute;top:8px;right:8px}
  .doc-flow{display:flex;align-items:stretch;gap:8px;flex-wrap:wrap;margin:10px 0 14px}
  .doc-step{flex:1;min-width:155px;background:var(--code-bg);border:1px solid var(--border);border-top:2px solid var(--accent);border-radius:3px;padding:10px 12px}
  .doc-step-title{font-weight:700;font-size:12px;color:var(--text);margin-bottom:4px;display:flex;align-items:center;gap:6px}
  .doc-step-body{font-size:12px;color:var(--muted);line-height:1.45}
  .doc-arrow{display:flex;align-items:center;color:var(--muted)}
  .doc-callout{padding:11px 14px;border-radius:3px;border:1px solid var(--border);border-left:3px solid var(--accent);background:var(--code-bg);font-size:13px;margin:12px 0;color:var(--text)}
  .doc-callout.warn{border-left-color:var(--warn);background:rgba(245,158,11,.08)}
  .doc-callout.ok{border-left-color:var(--ok);background:rgba(16,185,129,.08)}
  .doc-sub{margin:16px 0 6px;font-size:14px;font-weight:700;color:var(--text);display:flex;align-items:center;gap:7px}
  .doc-sub:first-child{margin-top:0}
  .doc-pager{display:flex;justify-content:space-between;align-items:center;gap:10px;margin-top:16px;padding-top:14px;border-top:1px solid var(--border);flex-wrap:wrap}
  .doc-grid2{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:14px}
  .badge-list{display:flex;flex-wrap:wrap;gap:6px;margin-top:6px}
  .role-pills{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:14px}
  .role-pill{display:inline-flex;align-items:center;gap:7px;padding:7px 12px;border-radius:3px;border:1px solid var(--border);background:var(--panel2);color:var(--text);cursor:pointer;font:600 12px/1 "Fira Sans",ui-sans-serif,system-ui}
  .role-pill:hover{border-color:var(--accent)}
  .role-pill.active{background:var(--accent);border-color:var(--accent);color:#ffffff}
  .perm-cat{border:1px solid var(--border);border-radius:3px;margin-bottom:12px;overflow:hidden}
  .perm-cat-head{display:flex;justify-content:space-between;align-items:center;padding:8px 12px;background:var(--th-bg);border-bottom:1px solid var(--border);font-size:12px;font-weight:700;color:var(--text);gap:8px;flex-wrap:wrap}
  .perm-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(255px,1fr));gap:8px;padding:10px 12px}
  .perm-check{display:flex;align-items:flex-start;gap:8px;padding:8px 10px;border:1px solid var(--border);border-radius:3px;background:var(--code-bg);cursor:pointer;transition:border-color .12s,background .12s}
  .perm-check:hover{border-color:var(--border-hover)}
  .perm-check.checked{border-color:var(--accent);background:var(--accent-soft)}
  .perm-check input{margin-top:2px;flex-shrink:0}
  .perm-meta{display:flex;flex-direction:column;gap:3px;min-width:0}
  .perm-key{font:600 12px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--text);word-break:break-all}
  .perm-lbl{font-size:12px;color:var(--muted)}
  .perm-srcs{display:flex;flex-wrap:wrap;gap:4px;margin-top:2px}
  .tbl-tools{display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap;padding:10px 16px;border-bottom:1px solid var(--border)}
  .pager{display:flex;justify-content:space-between;align-items:center;padding:10px 16px;border-top:1px solid var(--border);font-size:12px;color:var(--muted);gap:10px;flex-wrap:wrap}
  a{color:var(--link);text-decoration:none}
  a:hover{text-decoration:underline}
  @media (max-width: 960px){.tb-center{display:none}.bar-row{grid-template-columns:110px 1fr 64px}}
</style>
</head>
<body>
<header class="topbar">
  <div class="tb-left">
    <button class="icon-btn" id="toggle-sidebar" title="Toggle sidebar" aria-label="Toggle sidebar">
      <svg class="ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/></svg>
    </button>
    <div class="tb-brand"><span class="php-mark">lyn</span> <span id="tb-title">__ADMIN_TITLE__</span></div>
  </div>
  <nav class="tb-center" id="top-tabs" aria-label="Admin groups"></nav>
  <div class="tb-right">
    <button class="pill" id="tb-count" onclick="switchTab('overview', null)" title="Discovered admin items">--</button>
    <button class="pill" id="btn-docs" onclick="switchTab('docs', 'quickstart')" title="Admin Console Documentation">
      <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 3h6a4 4 0 0 1 4 4v14a3 3 0 0 0-3-3H2z"/><path d="M22 3h-6a4 4 0 0 0-4 4v14a3 3 0 0 1 3-3h7z"/></svg>
      <span>Docs</span>
    </button>
    <span class="pill" id="tb-user" title="Active admin session">Local Dev</span>
    <button class="pill" id="btn-logout" style="display:none" title="Sign out of Admin Console">
      <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/></svg>
      <span>Sign Out</span>
    </button>
    <a class="pill" id="btn-login-link" href="__ADMIN_PREFIX__/login" style="display:none" title="Sign in">
      <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><polyline points="10 17 15 12 10 7"/><line x1="15" y1="12" x2="3" y2="12"/></svg>
      <span>Sign In</span>
    </a>
    <a class="pill" id="tb-studio" href="/_lyn/studio" style="display:none">
      <span>Studio</span>
      <svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
    </a>
    <button class="icon-btn" id="toggle-theme" title="Switch theme" aria-label="Switch theme"></button>
    <button class="icon-btn" id="btn-refresh" title="Refresh active view" aria-label="Refresh">
      <svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>
    </button>
    <a class="pill" href="/">
      <span>App</span>
      <svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
    </a>
  </div>
</header>
<div class="shell">
  <aside class="sidebar" id="sidebar" aria-label="Admin menu"></aside>
  <main id="admin-main"><div class="card"><div class="pad muted">Loading admin console...</div></div></main>
</div>
<script>
const BASE = __BASE_JSON__;
const API = BASE + '/api/';
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const jsArg = s => esc(JSON.stringify(String(s ?? '')));
const humanize = s => String(s ?? '').replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_-]+/g, ' ').replace(/\b\w/g, c => c.toUpperCase());

const ICONS = {
  dashboard: '<rect x="3" y="3" width="7" height="9" rx="1"/><rect x="14" y="3" width="7" height="5" rx="1"/><rect x="14" y="12" width="7" height="9" rx="1"/><rect x="3" y="16" width="7" height="5" rx="1"/>',
  users: '<path d="M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M23 21v-2a4 4 0 0 0-3-3.87"/><path d="M16 3.13a4 4 0 0 1 0 7.75"/>',
  tasks: '<path d="M9 11l3 3L22 4"/><path d="M21 12v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11"/>',
  settings: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 0 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 0 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 0 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.01a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 4 0v.09a1.65 1.65 0 0 0 1 1.51h.01a1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 0 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.01a1.65 1.65 0 0 0 1.51 1H21a2 2 0 0 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/>',
  table: '<rect x="3" y="3" width="18" height="18" rx="2"/><line x1="3" y1="9" x2="21" y2="9"/><line x1="3" y1="15" x2="21" y2="15"/><line x1="9" y1="9" x2="9" y2="21"/>',
  stats: '<polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/>',
  chart: '<line x1="18" y1="20" x2="18" y2="10"/><line x1="12" y1="20" x2="12" y2="4"/><line x1="6" y1="20" x2="6" y2="14"/>',
  form: '<path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.12 2.12 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/>',
  action: '<polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/>',
  log: '<line x1="8" y1="6" x2="21" y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" x2="21" y2="18"/><line x1="3" y1="6" x2="3.01" y2="6"/><line x1="3" y1="12" x2="3.01" y2="12"/><line x1="3" y1="18" x2="3.01" y2="18"/>',
  detail: '<circle cx="12" cy="12" r="10"/><line x1="12" y1="16" x2="12" y2="12"/><line x1="12" y1="8" x2="12.01" y2="8"/>',
  import: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>',
  upload: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>',
  download: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>',
  sun: '<circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/>',
  moon: '<path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/>',
  refresh: '<polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/>',
  check: '<polyline points="20 6 9 17 4 12"/>',
  alert: '<path d="M10.29 3.86L1.82 18a2 2 0 0 0 1.71 3h16.94a2 2 0 0 0 1.71-3L13.71 3.86a2 2 0 0 0-3.42 0z"/><line x1="12" y1="9" x2="12" y2="13"/><line x1="12" y1="17" x2="12.01" y2="17"/>',
  'arrow-left': '<line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/>',
  'arrow-right': '<line x1="5" y1="12" x2="19" y2="12"/><polyline points="12 5 19 12 12 19"/>',
  'chevron-up': '<polyline points="18 15 12 9 6 15"/>',
  'chevron-down': '<polyline points="6 9 12 15 18 9"/>',
  shield: '<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>',
  database: '<ellipse cx="12" cy="5" rx="9" ry="3"/><path d="M21 12c0 1.66-4 3-9 3s-9-1.34-9-3"/><path d="M3 5v14c0 1.66 4 3 9 3s9-1.34 9-3V5"/>',
  mail: '<path d="M4 4h16c1.1 0 2 .9 2 2v12c0 1.1-.9 2-2 2H4c-1.1 0-2-.9-2-2V6c0-1.1.9-2 2-2z"/><polyline points="22,6 12,13 2,6"/>',
  key: '<path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4"/>',
  layers: '<polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/>',
  folder: '<path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/>',
  terminal: '<polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/>',
  spreadsheet: '<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/><line x1="8" y1="13" x2="16" y2="13"/><line x1="8" y1="17" x2="16" y2="17"/>',
  book: '<path d="M2 3h6a4 4 0 0 1 4 4v14a3 3 0 0 0-3-3H2z"/><path d="M22 3h-6a4 4 0 0 0-4 4v14a3 3 0 0 1 3-3h7z"/>',
  copy: '<rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>',
  custom: '<polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/>'
};

function svgIcon(name, size = 14) {
  const key = String(name || '').trim().toLowerCase();
  const paths = ICONS[key] || ICONS.layers;
  return `<svg class="ico" width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;
}

function groupIcon(g, size = 14) {
  if (g.icon && ICONS[String(g.icon).toLowerCase()]) return svgIcon(g.icon, size);
  const low = String(g.name || '').toLowerCase();
  if (low.includes('dash') || low.includes('over')) return svgIcon('dashboard', size);
  if (low.includes('user') || low.includes('team') || low.includes('member')) return svgIcon('users', size);
  if (low.includes('task') || low.includes('audit') || low.includes('order')) return svgIcon('tasks', size);
  if (low.includes('op') || low.includes('maint') || low.includes('sys') || low.includes('set')) return svgIcon('settings', size);
  if (low.includes('mail') || low.includes('notif')) return svgIcon('mail', size);
  if (low.includes('db') || low.includes('data')) return svgIcon('database', size);
  return svgIcon('folder', size);
}

function itemIcon(it, size = 14) {
  if (it.icon && ICONS[String(it.icon).toLowerCase()]) return svgIcon(it.icon, size);
  return svgIcon(it.type || 'layers', size);
}

async function adminApi(path, opts = {}) {
  const res = await fetch(API + path, {
    ...opts,
    headers: { 'X-Lyn-Admin': '1', ...(opts.body ? {'Content-Type': 'application/json'} : {}), ...(opts.headers || {}) }
  });
  const text = await res.text();
  let data = null;
  try { data = JSON.parse(text); } catch { data = { error: text }; }
  return { status: res.status, ok: res.ok, data };
}

let schema = null;
let activeTab = 'overview';
let activeSub = null;
let overviewQuery = '';
let docsQuery = '';
const groupDocsOpen = {};
const itemState = {};
let rbacData = null;
let rbacLoading = false;
let rbacFlash = null;
let rbacSelectedRoleId = null;
let rbacDraftRoleId = null;
let rbacDraftPerms = new Set();
let rbacPermQuery = '';
let rbacConfirmDelete = null;
let rbacInspectUserId = '';
let rbacInspectCheck = '';
let rbacInspectResult = null;

function stOf(id) {
  if (!itemState[id]) {
    itemState[id] = {
      loading: false, status: null, ok: null, durationMs: null,
      result: undefined, error: null, fieldErrors: {}, rawOpen: false,
      sortCol: null, sortDir: 'asc', search: '', page: 1, perPage: 25,
      confirmPending: false,
      csvMode: 'file', csvFile: null, csvFileName: '', csvText: '', csvPreview: null
    };
  }
  return itemState[id];
}

function syncThemeBtn() {
  const isLight = document.documentElement.dataset.theme === 'light';
  const btn = document.getElementById('toggle-theme');
  if (!btn) return;
  btn.innerHTML = svgIcon(isLight ? 'moon' : 'sun', 14);
  btn.title = isLight ? 'Switch to dark theme' : 'Switch to light theme';
  btn.setAttribute('aria-label', btn.title);
}
document.getElementById('toggle-theme').onclick = () => {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  try { localStorage.setItem('lyn_studio_theme', next); } catch {}
  syncThemeBtn();
};
syncThemeBtn();

document.getElementById('toggle-sidebar').onclick = () => {
  document.body.classList.toggle('sidebar-collapsed');
};
document.getElementById('btn-refresh').onclick = () => refreshActive();
document.getElementById('btn-logout').onclick = async () => {
  await adminApi('logout', { method: 'POST' });
  window.location.href = BASE;
};

function typeBadgeClass(t) {
  if (t === 'stats' || t === 'chart') return 'b-get';
  if (t === 'table' || t === 'log' || t === 'detail') return 'b-post';
  if (t === 'action' || t === 'import') return 'b-warn';
  if (t === 'form') return 'b-attr';
  return 'b-attr';
}

function shortType(t) {
  return ({table:'TBL',stats:'KPI',form:'FRM',action:'ACT',log:'LOG',detail:'DTL',chart:'CHT',import:'CSV',custom:'CST'})[t] || t.slice(0,3).toUpperCase();
}

function transportBadge(it) {
  if (it.kind === 'endpoint') {
    const cls = it.method === 'GET' ? 'b-get' : (it.method === 'DELETE' ? 'b-err' : 'b-post');
    return `<span class="badge ${cls}">${esc(it.method)}</span> <code>${esc(it.path)}</code>`;
  }
  if (it.kind === 'rpc') {
    return `<span class="badge b-attr">RPC</span> <code>${esc(it.fn)}()</code>`;
  }
  return `<span class="badge b-warn">ADMIN RPC</span> <code>${esc(it.fn)}()</code>`;
}

function renderTopTabs() {
  const nav = document.getElementById('top-tabs');
  const groups = schema.groups || [];
  let html = `<button class="top-nav ${activeTab === 'overview' ? 'active' : ''}" data-tab="overview" onclick="switchTab('overview', null)">${svgIcon('layers', 14)}<span>Overview</span></button>`;
  for (const g of groups) {
    html += `<button class="top-nav ${activeTab === g.slug ? 'active' : ''}" data-tab="${esc(g.slug)}" onclick="switchTab(${jsArg(g.slug)}, null)">${groupIcon(g, 14)}<span>${esc(g.name)}</span><span class="top-count">${g.count}</span></button>`;
  }
  const rbacSum = schema.rbacSummary || { roles: 0, permissions: 0, groups: 0 };
  if (schema.rbacAllowed) html += `<button class="top-nav ${activeTab === 'rbac' ? 'active' : ''}" data-tab="rbac" onclick="switchTab('rbac', 'roles')">${svgIcon('shield', 14)}<span>Access Control</span><span class="top-count">${rbacSum.roles}</span></button>`;
  html += `<button class="top-nav ${activeTab === 'docs' ? 'active' : ''}" data-tab="docs" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 14)}<span>Docs</span></button>`;
  nav.innerHTML = html;

  document.getElementById('tb-title').textContent = schema.title || 'Lyn Admin';
  document.getElementById('tb-count').textContent = `${schema.counts.total} item${schema.counts.total === 1 ? '' : 's'} · ${schema.counts.groups} tab${schema.counts.groups === 1 ? '' : 's'}`;
  const docsBtn = document.getElementById('btn-docs');
  if (docsBtn) docsBtn.style.background = activeTab === 'docs' ? 'var(--tb-active)' : '';
  const u = schema.user;
  document.getElementById('tb-user').textContent = u ? ((u.name || u.email || ('#' + u.id)) + (u.role ? ` (${u.role})` : '')) : (schema.mode === 'dev-loopback' ? 'Local Dev' : 'Admin');
  document.getElementById('btn-logout').style.display = schema.loggedIn ? 'inline-flex' : 'none';
  document.getElementById('btn-login-link').style.display = (!schema.loggedIn && schema.loginAvailable) ? 'inline-flex' : 'none';
  const studioEl = document.getElementById('tb-studio');
  if (schema.studioUrl) {
    studioEl.href = schema.studioUrl;
    studioEl.style.display = 'inline-flex';
  } else {
    studioEl.style.display = 'none';
  }
}

function syncHash() {
  try {
    const h = activeSub ? `#${encodeURIComponent(activeTab)}/${encodeURIComponent(activeSub)}` : `#${encodeURIComponent(activeTab)}`;
    if (location.hash !== h) history.replaceState(null, '', h);
  } catch {}
}

function switchTab(tab, sub = null) {
  activeTab = tab;
  activeSub = sub;
  syncHash();
  renderTopTabs();
  renderCurrentView();
}
window.switchTab = switchTab;

function openItem(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  switchTab(it.groupSlug, 'item:' + it.id);
}
window.openItem = openItem;

function renderCurrentView() {
  if (activeTab === 'overview') {
    renderOverview();
  } else if (activeTab === 'rbac') {
    renderRbac(activeSub || 'roles');
  } else if (activeTab === 'docs') {
    renderDocs(activeSub || 'quickstart');
  } else {
    renderGroup(activeTab);
  }
}

async function refreshActive() {
  if (activeTab === 'overview' || activeTab === 'docs') {
    await boot(false);
    return;
  }
  if (activeTab === 'rbac') {
    await loadRbac(true);
    return;
  }
  const items = visibleGroupItems(activeTab);
  for (const it of items) {
    if (it.autoLoad || stOf(it.id).result !== undefined) {
      executeItem(it.id, true);
    }
  }
}

function renderOverview() {
  const items = schema.items || [];
  const groups = schema.groups || [];
  const byType = schema.counts.byType || {};
  const typeKeys = Object.keys(byType).sort();
  const filterType = activeSub && activeSub.startsWith('type:') ? activeSub.slice(5) : null;

  let side = `
    <div class="side-group">Overview</div>
    <button class="nav ${!filterType ? 'active' : ''}" onclick="switchTab('overview', null)"><span class="nav-label">${svgIcon('layers', 14)}<span>All Groups &amp; Items</span></span><span class="nav-count">${items.length}</span></button>
  `;
  if (groups.length) {
    side += `<div class="side-group">Group Tabs</div>`;
    for (const g of groups) {
      side += `<button class="nav" onclick="switchTab(${jsArg(g.slug)}, null)"><span class="nav-label">${groupIcon(g, 14)}<span>${esc(g.name)}</span></span><span class="nav-count">${g.count}</span></button>`;
    }
  }
  if (typeKeys.length) {
    side += `<div class="side-group">Filter by Type</div>`;
    for (const t of typeKeys) {
      side += `<button class="nav ${filterType === t ? 'active' : ''}" onclick="switchTab('overview', ${jsArg('type:' + t)})"><span class="nav-label">${svgIcon(t, 14)}<span>${esc(humanize(t))}</span></span><span class="nav-count">${byType[t]}</span></button>`;
    }
  }
  renderSidebar(side, null, null);

  if (!items.length) {
    document.getElementById('admin-main').innerHTML = `
      <h1>
        <span class="h1-title">${svgIcon('layers', 18)}<span>${esc(schema.title)}</span> <span class="badge b-attr">0 discovered</span></span>
        <button class="btn sec" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 13)}<span>Open Admin Docs</span></button>
      </h1>
      <div class="card">
        <div class="card-head"><span>Quickstart — Annotate Endpoints &amp; RPCs with admin()</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">No admin endpoints or RPCs were discovered yet. Add <code>admin(...)</code> above any <code>route(...)</code> endpoint, RPC server function, or plain <code>.lynp</code> function (or create routes under <code>/api/admin/*</code>):</p>
          ${docCodeBlock(`# ui/api/admin.lynp
admin(group => 'Users', type => 'table', title => 'All Users', columns => ['id', 'name', 'role']);
route('/api/admin/users', methods => ['GET']);
sub list_admin_users($search = '') {
    return { items => Db->table('users')->get };
}

admin(group => 'Users', type => 'import', title => 'Import Users CSV', columns => ['name', 'email', 'role']);
route('/api/admin/users/import', methods => ['POST']);
sub import_admin_users($file, $dry_run = 0) { ... }`)}
        </div>
      </div>`;
    return;
  }

  const q = overviewQuery.trim().toLowerCase();
  const filtered = items.filter(it => {
    if (filterType && it.type !== filterType) return false;
    if (!q) return true;
    return [it.title, it.description, it.group, it.type, it.fn, it.path || ''].join(' ').toLowerCase().includes(q);
  });

  const groupCards = !filterType && !q ? `<div class="group-grid">${groups.map(g => {
    const gItems = items.filter(x => x.groupSlug === g.slug);
    const preview = gItems.slice(0, 4).map(it => `
      <div style="display:flex;justify-content:space-between;align-items:center;gap:8px;padding:4px 0;border-bottom:1px dotted var(--border)">
        <a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(it.title)}</a>
        <span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span>
      </div>`).join('');
    return `<div class="card" style="margin-bottom:0;display:flex;flex-direction:column">
      <div class="card-head">
        <span class="card-title">${groupIcon(g, 15)}<span>${esc(g.name)}</span></span>
        <span class="badge b-attr">${g.count} item${g.count === 1 ? '' : 's'}</span>
      </div>
      <div class="pad" style="flex:1;display:flex;flex-direction:column;gap:8px">
        ${g.description ? `<div class="muted" style="font-size:12px">${esc(g.description)}</div>` : ''}
        <div>${preview}${gItems.length > 4 ? `<div class="muted" style="font-size:11px;padding-top:5px">+ ${gItems.length - 4} more</div>` : ''}</div>
        <div style="margin-top:auto;padding-top:8px">
          <button class="btn" onclick="switchTab(${jsArg(g.slug)}, null)"><span>Open ${esc(g.name)} Tab</span>${svgIcon('arrow-right', 13)}</button>
        </div>
      </div>
    </div>`;
  }).join('')}</div>` : '';

  const dirRows = filtered.map(it => `<tr>
    <td><strong><a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})" style="display:inline-flex;align-items:center;gap:6px">${itemIcon(it, 13)}<span>${esc(it.title)}</span></a></strong>${it.description ? `<div class="muted" style="font-size:12px">${esc(it.description)}</div>` : ''}</td>
    <td><button class="btn sec sm" onclick="switchTab(${jsArg(it.groupSlug)}, null)">${esc(it.group)}</button></td>
    <td><span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span></td>
    <td>${transportBadge(it)}</td>
    <td>${it.ability ? `<span class="badge b-warn">${esc(it.ability)}</span>` : '<span class="muted">--</span>'}</td>
    <td style="text-align:right"><button class="btn sm" onclick="openItem(${jsArg(it.id)})">Open</button></td>
  </tr>`).join('') || '<tr><td colspan="6" class="muted">No matching admin endpoints or RPCs.</td></tr>';

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${svgIcon(filterType || 'layers', 18)}<span>${filterType ? esc(humanize(filterType)) + ' Panels' : esc(schema.title) + ' Overview'}</span> <span class="badge b-attr">${esc(schema.framework)} · Perl ${esc(schema.perlVersion)}</span></span>
      <div class="row">
        <label for="ov-search" class="muted" style="font-size:12px">Search</label>
        <input id="ov-search" name="ov-search" value="${esc(overviewQuery)}" placeholder="Filter endpoints, RPCs, groups..." style="width:240px" oninput="overviewQuery=this.value;renderOverview()">
        <button class="btn sec" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 13)}<span>Admin Docs</span></button>
      </div>
    </h1>
    <div class="grid">
      <div class="stat"><div class="label">Admin Items</div><div class="val">${schema.counts.total}</div></div>
      <div class="stat"><div class="label">Group Tabs</div><div class="val">${schema.counts.groups}</div></div>
      <div class="stat"><div class="label">HTTP Endpoints</div><div class="val">${schema.counts.endpoints}</div></div>
      <div class="stat"><div class="label">RPC Functions</div><div class="val">${schema.counts.rpcs + schema.counts.adminRpcs}</div></div>
    </div>
    ${groupCards}
    <div class="card">
      <div class="card-head"><span>Discovered Endpoints &amp; RPCs</span><span>${filtered.length} shown</span></div>
      <div class="tbl-wrap">
        <table>
          <thead><tr><th>Title</th><th>Group</th><th>Type</th><th>Transport</th><th>Gate</th><th></th></tr></thead>
          <tbody>${dirRows}</tbody>
        </table>
      </div>
    </div>`;
  const searchEl = document.getElementById('ov-search');
  if (searchEl && overviewQuery) {
    searchEl.focus();
    searchEl.setSelectionRange(overviewQuery.length, overviewQuery.length);
  }
}
window.renderOverview = renderOverview;

function copyDocCode(btn) {
  const pre = btn.parentElement && btn.parentElement.querySelector('pre');
  if (!pre) return;
  const text = pre.textContent || '';
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(() => {
      btn.innerHTML = `${svgIcon('check', 12)}<span>Copied</span>`;
      setTimeout(() => { btn.innerHTML = `${svgIcon('copy', 12)}<span>Copy</span>`; }, 1400);
    }).catch(() => {});
  }
}
window.copyDocCode = copyDocCode;

function copyIconName(btn, key) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(key).catch(() => {});
  }
  btn.classList.add('copied');
  const label = btn.querySelector('span');
  if (label) {
    label.textContent = key + ' (copied)';
    setTimeout(() => {
      btn.classList.remove('copied');
      label.textContent = key;
    }, 1200);
  }
}
window.copyIconName = copyIconName;

function docCodeBlock(code) {
  return `<div class="code-wrap"><button type="button" class="btn sec sm copy-btn" onclick="copyDocCode(this)">${svgIcon('copy', 12)}<span>Copy</span></button><pre>${esc(code)}</pre></div>`;
}

function discoveryBadge(mode) {
  if (mode === 'attribute') return '<span class="badge b-get">admin()</span>';
  if (mode === 'registered') return '<span class="badge b-post">Lyn::Admin-&gt;register()</span>';
  if (mode === 'convention') return '<span class="badge b-warn">convention</span>';
  return `<span class="badge b-attr">${esc(mode || 'auto')}</span>`;
}

const DOC_SECTIONS = [
  { id: 'quickstart', label: 'Quickstart & Architecture', icon: 'book', keywords: 'start overview architecture flow pipeline hash url setup hello perl lynp' },
  { id: 'discovery', label: 'Discovery & Live Inspector', icon: 'layers', keywords: 'discover route rpc admin_rpc register convention infer regex hidden auto_discover include_all inspector' },
  { id: 'attributes', label: 'admin() & Perl API', icon: 'terminal', keywords: 'annotation group register app admin options parameters constructor perl api reference' },
  { id: 'groups', label: 'Groups, Tabs & SVG Icons', icon: 'folder', keywords: 'tabs group order group_order slug icon svg gallery focus raw json refresh' },
  { id: 'types', label: 'Panel Types & Return Shapes', icon: 'table', keywords: 'stats table chart log detail form action import custom json rows badge color status' },
  { id: 'fields', label: 'Forms, Fields & Validation', icon: 'form', keywords: 'form input param select checkbox number date email password textarea json validate 422 errors path query body' },
  { id: 'csv', label: 'CSV Import & Export', icon: 'upload', keywords: 'csv import export upload dropzone paste preview template dry_run UploadedFile multipart bom' },
  { id: 'rbac', label: 'Permissions & RBAC', icon: 'shield', keywords: 'permission object role group user group granular access control isAllowed is_allowed jsx div component matrix wildcard' },
  { id: 'security', label: 'Login, Auth & Troubleshooting', icon: 'key', keywords: 'login logout password auth ability guard production env localhost dev-login csrf headers rate limit troubleshoot faq' },
];

function renderSidebar(mainHtml, activeDocId = null, groupSlug = null, filterDocs = '') {
  const q = String(filterDocs || '').trim().toLowerCase();
  const visibleSections = q
    ? DOC_SECTIONS.filter(s => (s.label + ' ' + s.keywords + ' ' + s.id).toLowerCase().includes(q))
    : DOC_SECTIONS;

  const docsVisible = groupSlug ? !!groupDocsOpen[groupSlug] : false;
  const tabDocsPill = groupSlug
    ? `<button type="button" class="side-docs-pill ${docsVisible ? 'active' : ''}" onclick="toggleGroupDocs(${jsArg(groupSlug)})" title="Toggle contextual docs for this tab">${docsVisible ? 'Hide Tab' : 'Tab Docs'}</button>`
    : '';

  const docsList = visibleSections.length
    ? visibleSections.map(s => `<button class="nav ${activeDocId === s.id ? 'active' : ''}" onclick="switchTab('docs', ${jsArg(s.id)})"><span class="nav-label">${svgIcon(s.icon, 13)}<span>${esc(s.label)}</span></span></button>`).join('')
    : `<div class="muted" style="padding:6px 10px;font-size:12px">No matching docs.</div>`;

  document.getElementById('sidebar').innerHTML = `
    <div class="side-main">${mainHtml}</div>
    <div class="side-docs" aria-label="Documentation">
      <div class="side-docs-head">
        <span class="side-docs-title">${svgIcon('book', 13)}<span>Documentation</span></span>
        ${tabDocsPill}
      </div>
      <div class="side-docs-list">${docsList}</div>
    </div>`;
}

function renderDocs(sec = 'quickstart') {
  const valid = DOC_SECTIONS.some(s => s.id === sec) ? sec : 'quickstart';
  activeSub = valid;
  const q = docsQuery.trim().toLowerCase();
  const visibleSections = q
    ? DOC_SECTIONS.filter(s => (s.label + ' ' + s.keywords + ' ' + s.id).toLowerCase().includes(q))
    : DOC_SECTIONS;

  const items = schema.items || [];
  const groups = schema.groups || [];
  let side = `
    <div class="side-group">Overview</div>
    <button class="nav" onclick="switchTab('overview', null)"><span class="nav-label">${svgIcon('layers', 14)}<span>All Groups &amp; Items</span></span><span class="nav-count">${items.length}</span></button>
  `;
  if (groups.length) {
    side += `<div class="side-group">Group Tabs</div>`;
    for (const g of groups) {
      side += `<button class="nav" onclick="switchTab(${jsArg(g.slug)}, null)"><span class="nav-label">${groupIcon(g, 14)}<span>${esc(g.name)}</span></span><span class="nav-count">${g.count}</span></button>`;
    }
  }
  renderSidebar(side, valid, null, docsQuery);

  const idx = DOC_SECTIONS.findIndex(s => s.id === valid);
  const prevSec = idx > 0 ? DOC_SECTIONS[idx - 1] : null;
  const nextSec = idx >= 0 && idx < DOC_SECTIONS.length - 1 ? DOC_SECTIONS[idx + 1] : null;
  const allItems = schema.items || [];
  const iconKeys = ['dashboard','users','tasks','settings','table','stats','chart','form','action','log','detail','import','upload','download','shield','database','mail','key','layers','folder','terminal','spreadsheet','book'];

  let content = '';
  if (valid === 'quickstart') {
    content = `
      <div class="grid">
        <div class="stat"><div class="label">Discovered Items</div><div class="val">${schema.counts.total}</div></div>
        <div class="stat"><div class="label">HTTP Endpoints</div><div class="val">${schema.counts.endpoints}</div></div>
        <div class="stat"><div class="label">RPC + Admin RPC</div><div class="val">${schema.counts.rpcs + schema.counts.adminRpcs}</div></div>
        <div class="stat"><div class="label">Active Group Tabs</div><div class="val">${schema.counts.groups}</div></div>
        <div class="stat"><div class="label">Security Mode</div><div class="val" style="font-size:16px">${esc(schema.mode)}</div></div>
      </div>

      <div class="card">
        <div class="card-head"><span>How Lyn Admin Works End-to-End</span><span>Zero boilerplate UI for Perl 5.34+</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn Admin inspects your compiled <code>.lynp</code> subroutines, <code>route(...)</code> endpoints, RPCs, and <code>Lyn::Admin-&gt;register()</code> callables, builds a typed JSON schema at <code>GET ${esc(schema.prefix)}/api/schema</code>, organizes items into top-level group tabs, and renders native interactive controls for each declared type.</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('terminal', 13)}<span>1. Declare</span></div>
              <div class="doc-step-body">Add <code>admin(...)</code> above any <code>.lynp</code> endpoint/RPC, follow <code>/api/admin/*</code> conventions, or call <code>Lyn::Admin-&gt;register()</code>.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('layers', 13)}<span>2. Inspect &amp; Group</span></div>
              <div class="doc-step-body">Perl 5.34 signature parameters, defaults, comment summaries, <code>auth()</code> / <code>permission()</code> gates, and <code>Lyn::Admin-&gt;group()</code> metadata are extracted automatically.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('table', 13)}<span>3. Render by Type</span></div>
              <div class="doc-step-body">Each tab renders live KPI cards, searchable tables, charts, forms, CSV importers, logs, detail views, and confirmed actions.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('shield', 13)}<span>4. Invoke Safely</span></div>
              <div class="doc-step-body">Every call enforces session auth, <code>X-Lyn-Admin</code> CSRF, per-item abilities, plus the function's own <code>auth()</code>, <code>permission()</code>, and <code>rate_limit()</code>.</div>
            </div>
          </div>
          <div class="doc-callout ok">
            <strong>Available on every tab:</strong> Open any group tab and click <strong>Tab Docs</strong> in its header (or <strong>Documentation</strong> in the left sidebar) to inspect why each item in that tab appeared, copy its <code>Lyn::Admin-&gt;group(...)</code> config, or jump straight to the matching guide.
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>60-Second Complete Starter Example</span><span>bootstrap.pl + ui/api/admin.lynp</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('folder', 14)}<span>Step 1 — Configure group tabs &amp; security in bootstrap.pl</span></div>
          ${docCodeBlock(`use Lyn::Admin;

# Optional: define tab order, SVG icons, and subtitles once
Lyn::Admin->group('Dashboard',  icon => 'dashboard', order => 1, description => 'Live health, KPIs, and charts');
Lyn::Admin->group('Users',      icon => 'users',     order => 2, description => 'Accounts, roles, and bulk CSV import');
Lyn::Admin->group('Operations', icon => 'settings',  order => 3, description => 'Diagnostics and maintenance jobs');

# In development, lynp serve mounts /_lyn/admin automatically.
# In production (app.psgi), call $app->admin(ability => 'admin', title => 'Acme Admin');`)}
          <div class="doc-sub">${svgIcon('terminal', 14)}<span>Step 2 — Annotate endpoints or admin-only functions in any .lynp file</span></div>
          ${docCodeBlock(`# ui/api/admin.lynp

# Workspace KPI overview
admin(group => 'Dashboard', type => 'stats', title => 'Workspace KPIs', order => 1);
route('/api/admin/kpis', methods => ['GET']);
sub admin_kpis() {
    return {
        healthy    => JSON::PP::true,
        users      => Db->table('users')->count,
        openOrders => Db->table('orders')->where('status', 'open')->count,
    };
}

admin(
    group   => 'Users',
    type    => 'table',
    title   => 'All Users',
    order   => 1,
    columns => ['id', 'name', 'email', 'role'],
    fields  => { role => { type => 'select', options => ['admin', 'lead', 'member'] } },
);
route('/api/admin/users', methods => ['GET']);
sub list_admin_users($role = '', $search = '') {
    my $q = Db->table('users');
    $q->where('role', $role) if length($role // '');
    return { items => $q->get };
}

# Admin-only RPC: no route(), no JSX callers -> NEVER exposed on public /_lyn/rpc!
admin(
    group        => 'Users',
    type         => 'form',
    title        => 'Create User',
    order        => 2,
    submit_label => 'Create Account',
    fields       => { role => { type => 'select', options => ['member', 'lead', 'admin'] } },
);
auth('admin');
sub create_admin_user($name, $email, $role = 'member') {
    my $clean = validate(
        { name => trim($name), email => lc(trim($email)) },
        { name => 'required|min:2', email => 'required|email' },
    );
    my $id = Db->table('users')->insert({ %$clean, role => $role });
    return { id => $id, %$clean, role => $role };
}`)}
          <div class="doc-sub">${svgIcon('layers', 14)}<span>Deep-Linkable Hash URLs</span></div>
          <p class="muted" style="margin:4px 0 0">Every screen updates the URL hash so views can be bookmarked or shared: <code>${esc(schema.prefix)}#overview</code>, <code>${esc(schema.prefix)}#&lt;group-slug&gt;</code>, <code>${esc(schema.prefix)}#&lt;group-slug&gt;/item:&lt;id&gt;</code> (focused card), <code>${esc(schema.prefix)}#rbac/roles</code>, and <code>${esc(schema.prefix)}#docs/&lt;section&gt;</code>.</p>
        </div>
      </div>`;
  } else if (valid === 'discovery') {
    const liveRows = allItems.map(it => `<tr>
      <td><strong><a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})" style="display:inline-flex;align-items:center;gap:6px">${itemIcon(it, 13)}<span>${esc(it.title)}</span></a></strong></td>
      <td>${discoveryBadge(it.discovery)}</td>
      <td><button class="btn sec sm" onclick="switchTab(${jsArg(it.groupSlug)}, null)">${esc(it.group)}</button></td>
      <td><span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span></td>
      <td>${it.autoLoad ? '<span class="badge b-get">Yes</span>' : '<span class="badge b-attr">Manual</span>'}</td>
      <td>${transportBadge(it)}</td>
      <td>${it.ability ? `<span class="badge b-warn">${esc(it.ability)}</span>` : '<span class="muted">--</span>'}</td>
      <td><code>${esc(it.source || '--')}</code></td>
    </tr>`).join('') || '<tr><td colspan="8" class="muted">No items currently discovered.</td></tr>';

    content = `
      <div class="card">
        <div class="card-head"><span>Live Discovery Inspector — Why Each Item Appears in This App</span><span>${allItems.length} discovered</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Item</th><th>Discovered Via</th><th>Group Tab</th><th>Type</th><th>Auto-Load</th><th>Transport</th><th>Gate</th><th>Source</th></tr></thead>
          <tbody>${liveRows}</tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>4 Ways Endpoints &amp; RPCs Enter ${esc(schema.prefix)}</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Source</th><th>Item ID Prefix</th><th>Invocation Transport</th><th>How to Declare</th><th>Publicly Exposed?</th></tr></thead>
          <tbody>
            <tr>
              <td><strong>1. HTTP Endpoints</strong></td>
              <td><code>endpoint:METHOD:/path</code></td>
              <td>Direct HTTP <code>GET</code> / <code>POST</code> / <code>PUT</code> / <code>PATCH</code> / <code>DELETE</code> (or <code>multipart/form-data</code> for uploads)</td>
              <td>Add <code>admin(...)</code> alongside <code>route('/api/...')</code> on any lowercase <code>sub</code> in a <code>.lynp</code> file.</td>
              <td>At its <code>route()</code> URL</td>
            </tr>
            <tr>
              <td><strong>2. Public RPC Functions</strong></td>
              <td><code>rpc:sub_name</code></td>
              <td><code>POST ${esc(schema.rpcPath || '/_lyn/rpc')}</code></td>
              <td>Add <code>admin(...)</code> to any server function called by a browser event handler.</td>
              <td>Via <code>${esc(schema.rpcPath || '/_lyn/rpc')}</code></td>
            </tr>
            <tr>
              <td><strong>3. Admin-Only .lynp Functions</strong></td>
              <td><code>admin_rpc:sub_name</code></td>
              <td><code>POST ${esc(schema.prefix)}/api/invoke</code></td>
              <td>Add <code>admin(...)</code> to a lowercase <code>.lynp</code> sub with <em>no</em> <code>route()</code> and <em>no</em> JSX callers.</td>
              <td><span class="badge b-get">Admin Only</span> (never on <code>/_lyn/rpc</code>)</td>
            </tr>
            <tr>
              <td><strong>4. Programmatic Callables</strong></td>
              <td><code>registered:id</code></td>
              <td><code>POST ${esc(schema.prefix)}/api/invoke</code></td>
              <td>Call <code>Lyn::Admin-&gt;register('id', sub (...) { ... }, ...)</code> in <code>bootstrap.pl</code> or any Perl module.</td>
              <td><span class="badge b-get">Admin Only</span></td>
            </tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Automatic Convention Discovery &amp; Smart Inference</span><span>auto_discover =&gt; 1</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('layers', 14)}<span>Zero-Config Convention Matching</span></div>
          <p class="muted" style="margin:0 0 8px">Even without an explicit <code>admin()</code> annotation, any <code>route()</code> endpoint or RPC is auto-discovered when <strong>any</strong> of these match:</p>
          <ul style="margin:0 0 14px;padding-left:20px;line-height:1.8">
            <li>Route path equals or starts with <code>/admin</code> or <code>/api/admin</code>, or contains <code>/admin/</code></li>
            <li>Subroutine name starts with <code>admin_</code></li>
            <li>Subroutine carries <code>auth('...admin...')</code> (any ability name containing <code>admin</code>)</li>
          </ul>
          <div class="doc-callout">
            <strong>Admin-only isolation:</strong> Lowercase <code>.lynp</code> subs annotated with <code>admin(...)</code> that have neither <code>route()</code> nor JSX callers are automatically isolated from public <code>/_lyn/rpc</code> and invoked exclusively through <code>POST ${esc(schema.prefix)}/api/invoke</code>.
          </div>

          <div class="doc-sub">${svgIcon('terminal', 14)}<span>How Unspecified Metadata Is Inferred</span></div>
          <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin:8px 0 14px"><table>
            <thead><tr><th>Property</th><th>Inference Rule When Omitted</th></tr></thead>
            <tbody>
              <tr><td><code>group</code></td><td>First non-placeholder URL segment after skipping leading <code>api</code> / <code>admin</code> (e.g. <code>/api/admin/reports/summary</code> maps to <strong>Reports</strong>); fallback <strong>General</strong>.</td></tr>
              <tr><td><code>type</code></td><td>
                1) Upload param + <code>import|csv|bulk</code> (or <code>import_*</code>) maps to <code>import</code><br>
                2) Name matches <code>stats|metrics|kpi|summary|overview|counts</code> maps to <code>stats</code><br>
                3) Name matches <code>audit|log|logs|activity|activities|events|feed|history</code> maps to <code>log</code><br>
                4) Name matches <code>chart|breakdown|series|trend|distribution</code> maps to <code>chart</code><br>
                5) Name matches <code>health|status|info|config|detail|inspect|get_|show_</code> maps to <code>detail</code><br>
                6) HTTP <code>GET</code> or <code>list_|all_|search_|find_|browse_|fetch_</code> maps to <code>table</code><br>
                7) HTTP <code>DELETE</code> or <code>delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_</code> maps to <code>action</code><br>
                8) Otherwise: <code>form</code> if it accepts parameters, else <code>action</code>.
              </td></tr>
              <tr><td><code>danger</code> &amp; <code>confirm</code></td><td>Auto-enabled for HTTP <code>DELETE</code> or destructive names, with default prompt <code>"Are you sure you want to run &lt;Title&gt;?"</code>.</td></tr>
              <tr><td><code>title</code></td><td>Humanized subroutine name (e.g. <code>list_admin_users</code> becomes <strong>List Admin Users</strong>).</td></tr>
              <tr><td><code>description</code></td><td>First <code># comment</code> line placed immediately above the subroutine annotations.</td></tr>
              <tr><td><code>auto_load</code></td><td><code>1</code> by default for <code>table</code>, <code>stats</code>, <code>log</code>, <code>detail</code>, and <code>chart</code> when no required parameters lack defaults; <code>0</code> for <code>form</code>, <code>action</code>, <code>import</code>, <code>custom</code>.</td></tr>
              <tr><td><code>ability</code></td><td>Falls back to <code>auth('ability')</code> or <code>permission('key')</code> automatically if <code>admin(ability =&gt; ...)</code> is omitted.</td></tr>
            </tbody>
          </table></div>

          <div class="doc-sub">${svgIcon('shield', 14)}<span>Controlling Discovery Scope</span></div>
          ${docCodeBlock(`# 1. Exclude a specific /api/admin/* route from /_lyn/admin
admin(hidden => 1);
route('/api/admin/internal-webhook', methods => ['POST']);
sub internal_webhook() { return { ok => JSON::PP::true }; }

# 2. Require explicit admin() annotations only (disable convention guessing)
$app->admin(ability => 'admin', auto_discover => 0);

# 3. Surface EVERY endpoint and RPC in the entire application
$app->admin(ability => 'admin', include_all => 1);`)}
        </div>
      </div>`;
  } else if (valid === 'attributes') {
    content = `
      <div class="card">
        <div class="card-head"><span>admin(...) Annotation Reference</span><span>Lyn::Admin (all 15 options)</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Option</th><th>Type</th><th>Default</th><th>Behavior</th></tr></thead>
          <tbody>
            <tr><td><code>group</code></td><td><code>string</code></td><td><code>'General'</code></td><td>Top-level tab name. Every distinct group becomes a tab in the topbar.</td></tr>
            <tr><td><code>type</code></td><td><code>string</code></td><td><code>'action'</code></td><td>Renderer: <code>table</code>, <code>stats</code>, <code>chart</code>, <code>log</code>, <code>detail</code>, <code>form</code>, <code>import</code>, <code>action</code>, or <code>custom</code> (or <code>Admin-&gt;TABLE</code> etc.).</td></tr>
            <tr><td><code>title</code></td><td><code>string</code></td><td><code>undef</code></td><td>Card &amp; sidebar display title. Defaults to humanized subroutine name.</td></tr>
            <tr><td><code>description</code></td><td><code>string</code></td><td><code>''</code></td><td>Subtitle under the card header. Falls back to the leading <code>#</code> comment above the sub.</td></tr>
            <tr><td><code>icon</code></td><td><code>string</code></td><td><code>''</code></td><td>Built-in SVG icon key (e.g. <code>'upload'</code>, <code>'users'</code>, <code>'shield'</code>). Defaults to the panel type's icon.</td></tr>
            <tr><td><code>order</code></td><td><code>int</code></td><td><code>100</code></td><td>Sort priority within its group tab (lower numbers appear first; ties sort by title).</td></tr>
            <tr><td><code>group_order</code></td><td><code>int</code></td><td><code>undef</code></td><td>Optional tab-level sort priority when not explicitly configured via <code>Lyn::Admin-&gt;group()</code>.</td></tr>
            <tr><td><code>ability</code></td><td><code>string</code></td><td><code>undef</code></td><td>Per-item <code>Lyn::Auth-&gt;can($ability)</code> gate. Hides item from schema &amp; refuses calls with 401/403, also to its endpoint or server function outside the console.</td></tr>
            <tr><td><code>fields</code></td><td><code>hashref</code></td><td><code>{}</code></td><td>Per-parameter UI overrides keyed by Perl parameter name (<code>type</code>, <code>label</code>, <code>options</code>, <code>placeholder</code>, <code>help</code>, <code>default</code>, <code>required</code>, <code>min</code>, <code>max</code>, <code>step</code>, <code>rows</code>).</td></tr>
            <tr><td><code>columns</code></td><td><code>arrayref</code></td><td><code>[]</code></td><td>Preferred column order for <code>table</code> (remaining columns append after), and CSV header columns for <code>import</code>'s <strong>Download Template CSV</strong> button.</td></tr>
            <tr><td><code>confirm</code></td><td><code>string</code></td><td><code>undef</code></td><td>Displays an inline amber confirmation bar with this message before invoking.</td></tr>
            <tr><td><code>danger</code></td><td><code>bool</code></td><td><code>0</code></td><td>Styles the submit button red (<code>.btn.danger</code>) for destructive operations.</td></tr>
            <tr><td><code>auto_load</code></td><td><code>bool</code></td><td><code>undef</code></td><td><code>undef</code> auto-loads read-only types without required args. Set <code>1</code> or <code>0</code> to override explicitly.</td></tr>
            <tr><td><code>submit_label</code></td><td><code>string</code></td><td><code>undef</code></td><td>Custom button label (defaults: <code>Load</code>, <code>Fetch</code>, <code>Submit</code>, <code>Run Action</code>, <code>Import CSV</code>, <code>Execute</code>).</td></tr>
            <tr><td><code>hidden</code></td><td><code>bool</code></td><td><code>0</code></td><td>Excludes the endpoint/RPC from <code>/_lyn/admin</code> even when convention discovery or <code>include_all</code> matches.</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Programmatic APIs — Lyn::Admin-&gt;group() &amp; Lyn::Admin-&gt;register()</span><span>For bootstrap.pl &amp; Perl modules</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Use <code>Lyn::Admin-&gt;group()</code> to configure tab metadata in one place, and <code>Lyn::Admin-&gt;register()</code> to expose closures or service subs that live outside <code>.lynp</code> files:</p>
          ${docCodeBlock(`use Lyn::Admin;

# Configure tab order, SVG icon, and subtitle
Lyn::Admin->group(
    'Operations',
    icon        => 'settings',
    order       => 40,
    description => 'Cache flushing, queue maintenance, and diagnostics',
);

# Register any Perl coderef directly
Lyn::Admin->register(
    'flush_app_cache',
    sub ($tag = 'all', $dry_run = 0) {
        return {
            tag         => $tag,
            dryRun      => $dry_run ? JSON::PP::true : JSON::PP::false,
            flushedKeys => $dry_run ? 0 : 142,
        };
    },
    params       => ['tag', 'dry_run'],
    group        => 'Operations',
    type         => 'action',
    title        => 'Flush Application Cache',
    description  => 'Clear compiled cache entries by tag',
    icon         => 'terminal',
    order        => 10,
    ability      => 'admin',
    fields       => {
        tag     => { type => 'select', options => ['all', 'routes', 'views', 'queries'], default => 'all' },
        dry_run => { type => 'checkbox', label => 'Preview without clearing', default => 0 },
    },
    confirm      => 'Flush selected cache entries now?',
    danger       => 1,
    submit_label => 'Flush Cache',
);`)}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Mounting &amp; Configuring $app-&gt;admin(...)</span><span>All 10 options</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Option</th><th>Type</th><th>Default</th><th>Description</th></tr></thead>
          <tbody>
            <tr><td><code>guard</code></td><td><code>coderef($req)</code></td><td><code>undef</code></td><td>Custom request predicate. Must return truthy; otherwise returns 403.</td></tr>
            <tr><td><code>ability</code></td><td><code>string</code></td><td><code>undef</code></td><td>Requires <code>Lyn::Auth-&gt;can($ability)</code>. Unauthenticated users see the login screen (or redirect if <code>built_in_login =&gt; 0</code>).</td></tr>
            <tr><td><code>authenticate</code></td><td><code>coderef($email, $pw, $req)</code></td><td><code>undef</code></td><td>Custom login verifier returning a user hashref, <code>1</code>, or <code>undef</code>/<code>0</code>.</td></tr>
            <tr><td><code>title</code></td><td><code>string</code></td><td><code>'Lyn Admin'</code></td><td>Console title displayed in the topbar, page <code>&lt;title&gt;</code>, and login card.</td></tr>
            <tr><td><code>built_in_login</code></td><td><code>bool</code></td><td><code>1</code></td><td>Render the built-in Studio-styled login page vs. HTTP 302 redirecting guests to <code>Lyn::Auth-&gt;login_redirect</code>.</td></tr>
            <tr><td><code>require_login</code></td><td><code>bool</code></td><td><code>undef</code></td><td>Force login even in dev loopback mode (<code>1</code>) or let loopback dev browse directly (<code>0</code>). Default <code>undef</code> auto-enables login when an auth backend is configured.</td></tr>
            <tr><td><code>auto_discover</code></td><td><code>bool</code></td><td><code>1</code></td><td>Enable zero-config discovery for <code>/api/admin*</code>, <code>admin_*</code>, and <code>auth('...admin...')</code>.</td></tr>
            <tr><td><code>include_all</code></td><td><code>bool</code></td><td><code>0</code></td><td>Discover every endpoint and public RPC in the project (except those with <code>hidden =&gt; 1</code>).</td></tr>
            <tr><td><code>allowed_hosts</code></td><td><code>arrayref</code></td><td><code>[]</code></td><td>Explicit Host header allow-list (merged with comma-separated <code>LYN_ADMIN_HOSTS</code> env var).</td></tr>
            <tr><td><code>prefix</code></td><td><code>string</code></td><td><code>'/_lyn/admin'</code></td><td>Custom mount URL prefix (e.g. <code>'/internal/admin'</code>).</td></tr>
          </tbody>
        </table></div>
      </div>`;
  } else if (valid === 'groups') {
    content = `
      <div class="card">
        <div class="card-head"><span>Grouping Items into Tabs &amp; Sort Precedence</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Every distinct <code>group =&gt;</code> value becomes a top-level tab in the topbar and a clickable card on the Overview screen. Group names are matched case-insensitively when merging <code>Lyn::Admin-&gt;group(...)</code> metadata with item annotations.</p>
          <div class="doc-sub">${svgIcon('layers', 14)}<span>Sorting Rules</span></div>
          <ul style="margin:4px 0 14px;padding-left:20px;line-height:1.8">
            <li><strong>Tab order:</strong> <code>Lyn::Admin-&gt;group(..., order =&gt; N)</code> wins first; otherwise the lowest <code>group_order</code> among items in that group; otherwise the lowest item <code>order</code>; ties break alphabetically by group name.</li>
            <li><strong>Item order inside a tab:</strong> Ascending <code>order</code> (default <code>100</code>), then alphabetical by <code>title</code>.</li>
            <li><strong>Auto-icon fallback:</strong> When <code>icon</code> is omitted, group tabs infer an SVG icon from their name: <code>dash</code>/<code>over</code> to <code>dashboard</code>, <code>user</code>/<code>team</code>/<code>member</code> to <code>users</code>, <code>task</code>/<code>audit</code>/<code>order</code> to <code>tasks</code>, <code>op</code>/<code>maint</code>/<code>sys</code>/<code>set</code> to <code>settings</code>, <code>mail</code>/<code>notif</code> to <code>mail</code>, <code>db</code>/<code>data</code> to <code>database</code>, else <code>folder</code>.</li>
          </ul>
          ${docCodeBlock(`use Lyn::Admin;

# Define tabs cleanly once in bootstrap.pl
Lyn::Admin->group('Dashboard',    icon => 'dashboard', order => 1, description => 'Real-time KPIs and breakdowns');
Lyn::Admin->group('Users & Team', icon => 'users',     order => 2, description => 'Manage accounts, roles, and CSV import');
Lyn::Admin->group('Tasks & Audit',icon => 'tasks',     order => 3, description => 'Directory search and audit stream');
Lyn::Admin->group('Operations',   icon => 'settings',  order => 4, description => 'Diagnostics and maintenance commands');`)}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Interactive Built-in SVG Icon Gallery</span><span>${iconKeys.length} icons · click any icon to copy key</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn Admin uses crisp inline SVG icons only (zero emojis). Click any tile below to copy its icon name for <code>Lyn::Admin-&gt;group(..., icon =&gt; '...')</code> or <code>admin(icon =&gt; '...')</code>:</p>
          <div class="icon-grid">${iconKeys.map(k => `<button type="button" class="icon-tile" onclick="copyIconName(this, ${jsArg(k)})" title="Click to copy '${esc(k)}'">${svgIcon(k, 16)}<span>${esc(k)}</span></button>`).join('')}</div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Tab Ergonomics &amp; Automatic Sibling Refresh</span></div>
        <div class="pad">
          <ul style="margin:0;padding-left:20px;line-height:1.85">
            <li><strong>Automatic sibling refresh:</strong> Whenever a <code>form</code>, <code>action</code>, or <code>import</code> succeeds inside a group tab, every auto-loaded read panel (<code>table</code>, <code>stats</code>, <code>chart</code>, <code>log</code>, <code>detail</code>) in that same group automatically re-fetches so your UI stays immediately in sync.</li>
            <li><strong>Focus mode:</strong> Click <strong>Focus</strong> on any card (or select an item in the left sidebar) to isolate that single endpoint/RPC with a bookmarkable URL hash (<code>#group/item:...</code>).</li>
            <li><strong>Raw JSON inspection:</strong> Every executed panel includes a <strong>Raw JSON</strong> / <strong>View Rendered</strong> toggle plus HTTP status code and latency timing (<code>HTTP 200 · 14.2 ms</code>).</li>
            <li><strong>Contextual Tab Docs:</strong> Click <strong>Tab Docs</strong> in any group tab header to inspect the exact items, configuration, and copyable boilerplate for that tab.</li>
          </ul>
        </div>
      </div>`;
  } else if (valid === 'types') {
    content = `
      <div class="card">
        <div class="card-head"><span>All 9 Admin Panel Types</span><span>Lyn::Admin constants</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Constant</th><th>Value</th><th>Default Auto-Load</th><th>Rendered UI</th><th>Expected Return Shape</th></tr></thead>
          <tbody>
            <tr><td><code>Admin-&gt;STATS</code></td><td><code>'stats'</code></td><td><span class="badge b-get">Yes</span></td><td>KPI stat grid + boolean colors + nested sub-tables</td><td>Flat scalar hashref + optional nested arrayrefs of row hashrefs</td></tr>
            <tr><td><code>Admin-&gt;TABLE</code></td><td><code>'table'</code></td><td><span class="badge b-get">Yes</span></td><td>Searchable, sortable, paginated (25/pg) table + Export/Import CSV</td><td>Arrayref of row hashrefs, or wrapper with <code>items</code>/<code>data</code>/<code>rows</code>/etc.</td></tr>
            <tr><td><code>Admin-&gt;CHART</code></td><td><code>'chart'</code></td><td><span class="badge b-get">Yes</span></td><td>Proportional horizontal bars with share % &amp; optional custom colors</td><td>List of <code>{label, value, color?}</code> or flat <code>{key =&gt; number}</code> hashref</td></tr>
            <tr><td><code>Admin-&gt;LOG</code></td><td><code>'log'</code></td><td><span class="badge b-get">Yes</span></td><td>Chronological audit stream with live log filter &amp; status badges</td><td>Arrayref of event/log hashrefs (same unwrapping as <code>TABLE</code>)</td></tr>
            <tr><td><code>Admin-&gt;DETAIL</code></td><td><code>'detail'</code></td><td><span class="badge b-get">Yes</span></td><td>Two-column key/value property inspector + nested JSON blocks</td><td>Associative hashref</td></tr>
            <tr><td><code>Admin-&gt;FORM</code></td><td><code>'form'</code></td><td><span class="badge b-warn">No</span></td><td>Auto-generated typed form + HTTP 422 inline field errors</td><td>Any JSON hashref/arrayref (refreshes sibling auto-load panels)</td></tr>
            <tr><td><code>Admin-&gt;IMPORT</code></td><td><code>'import'</code></td><td><span class="badge b-warn">No</span></td><td>.csv dropzone, Paste CSV, live preview, Download Template, Dry Run</td><td>Summary hashref (rendered as KPI stats + nested error/created tables)</td></tr>
            <tr><td><code>Admin-&gt;ACTION</code></td><td><code>'action'</code></td><td><span class="badge b-warn">No</span></td><td>Operational trigger + optional <code>danger</code> button &amp; inline <code>confirm</code></td><td>Any JSON summary (refreshes sibling auto-load panels)</td></tr>
            <tr><td><code>Admin-&gt;CUSTOM</code></td><td><code>'custom'</code></td><td><span class="badge b-warn">No</span></td><td>Smart fallback (table if rows, detail if hashref, else JSON)</td><td>Any JSON value</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="doc-grid2">
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin-&gt;STATS Return Shape</span><span class="badge b-get">stats</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Top-level scalar properties render as KPI <code>.stat</code> cards (booleans color green <strong>Yes</strong> / red <strong>No</strong>). Any top-level arrayref of hashrefs automatically renders below as a labeled breakdown table:</p>
            ${docCodeBlock(`return {
    ok            => JSON::PP::true,
    totalUsers    => 48,
    completionPct => 84,
    # Optional nested arrayref -> automatic sub-table!
    columns       => [
        { name => 'In Progress', count => 4,  exceeded => JSON::PP::true },
        { name => 'Done',        count => 19, exceeded => JSON::PP::false },
    ],
};`)}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin-&gt;TABLE &amp; Admin-&gt;LOG Return Shape</span><span class="badge b-post">table / log</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Return either a plain arrayref of row hashrefs OR a hashref wrapping rows under <code>items</code>, <code>data</code>, <code>rows</code>, <code>records</code>, <code>entries</code>, <code>logs</code>, <code>events</code>, <code>users</code>, <code>tasks</code>, or <code>results</code>:</p>
            ${docCodeBlock(`return {
    total => 2,
    items => [
        { id => 1, name => 'Maya Lin',  role => 'admin',  status => 'active' },
        { id => 2, name => 'Lucas Roy', role => 'member', status => 'pending' },
    ],
};`)}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin-&gt;CHART Return Shape</span><span class="badge b-get">chart</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Auto-detects label key (<code>label</code>, <code>name</code>, <code>title</code>, <code>category</code>, <code>status</code>, <code>column</code>, <code>role</code>, <code>key</code>), value key (<code>value</code>, <code>count</code>, <code>total</code>, <code>amount</code>, <code>points</code>, <code>score</code>, <code>pct</code>), and optional CSS <code>color</code>:</p>
            ${docCodeBlock(`return [
    { label => 'Ready',       value => 12, color => '#0ea5e9' },
    { label => 'In Progress', value => 8,  color => '#f59e0b' },
    { label => 'Done',        value => 28, color => '#10b981' },
];`)}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin-&gt;DETAIL &amp; Admin-&gt;ACTION</span><span class="badge b-warn">detail / action</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0"><code>DETAIL</code> renders a two-column key/value table with nested objects formatted as scrollable JSON. <code>ACTION</code> supports <code>danger =&gt; 1</code> and an inline amber <code>confirm =&gt;</code> prompt before firing:</p>
            ${docCodeBlock(`admin(
    group        => 'Operations',
    type         => 'action',
    title        => 'Prune Live Events',
    confirm      => 'Delete expired live() cursor records now?',
    danger       => 1,
    submit_label => 'Prune Events',
);
sub admin_prune_live_events($older_than_seconds = 3600) {
    return { ok => JSON::PP::true, pruned => 42 };
}`)}
          </div>
        </div>
      </div>

      <div class="card" style="margin-top:14px">
        <div class="card-head"><span>Live Semantic Badge Auto-Coloring</span><span>In Tables, Logs, Stats &amp; Detail cells</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Cell values matching common status or severity keywords are automatically highlighted with semantic badges (booleans render green <code>true</code> / red <code>false</code>):</p>
          <div class="doc-sub" style="font-size:12px">Positive / Healthy (green)</div>
          <div class="badge-list">${['active','completed','ok','done','open','enabled','pass','admin','approved','true'].map(w => `<span class="badge b-get">${w}</span>`).join('')}</div>
          <div class="doc-sub" style="font-size:12px">In-Flight / Caution (amber)</div>
          <div class="badge-list">${['pending','warning','warn','medium','lead','delayed','in progress','draft'].map(w => `<span class="badge b-warn">${w}</span>`).join('')}</div>
          <div class="doc-sub" style="font-size:12px">Error / Destructive / High Priority (red)</div>
          <div class="badge-list">${['failed','error','deleted','blocked','suspended','rejected','critical','high','false'].map(w => `<span class="badge b-err">${w}</span>`).join('')}</div>
        </div>
      </div>`;
  } else if (valid === 'fields') {
    content = `
      <div class="card">
        <div class="card-head"><span>How Perl Parameters Bind Across Transports</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Parameter Role</th><th>Transport Source</th><th>Example</th></tr></thead>
          <tbody>
            <tr><td>Route placeholder <code>:user_id</code></td><td>URL Path substitution</td><td><code>route('/api/admin/users/:user_id/role', methods =&gt; ['PATCH'])</code></td></tr>
            <tr><td><code>GET</code> / <code>DELETE</code> endpoint params</td><td>URL Query string</td><td><code>?role=admin&amp;search=maya</code> (empty optional fields omitted)</td></tr>
            <tr><td><code>POST</code> / <code>PUT</code> / <code>PATCH</code> params</td><td>JSON request body</td><td><code>{"name":"Ada","email":"ada@example.com"}</code></td></tr>
            <tr><td><code>$file</code> upload + sibling args</td><td><code>multipart/form-data</code></td><td><code>Lyn::Http::UploadedFile</code> passed automatically to <code>$file</code> (or <code>$req-&gt;file('file')</code>)</td></tr>
            <tr><td>Public RPC &amp; Admin-Only RPC params</td><td>Ordered / Named <code>args</code></td><td>Sent to <code>/_lyn/rpc</code> (ordered array) or <code>${esc(schema.prefix)}/api/invoke</code> (named map)</td></tr>
            <tr><td><code>$req</code> / <code>$request</code></td><td><em>Server-injected (hidden)</em></td><td>Automatically supplied by Lyn — never rendered as a form input</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Automatic Parameter-Name &amp; Default Input Inference</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Perl Default or Parameter Name Pattern</th><th>Inferred Control</th><th>Notes</th></tr></thead>
          <tbody>
            <tr><td><code>$dry_run = 0</code> / <code>$is_*</code> / <code>JSON::PP::false</code></td><td><code>checkbox</code></td><td>Submitted as boolean (or <code>1</code>/<code>0</code> on multipart uploads)</td></tr>
            <tr><td><code>$n = 10</code> / <code>*_id</code> / <code>$limit</code> / <code>$seed</code></td><td><code>number</code></td><td>Auto-sets <code>step="1"</code> for integers, <code>step="any"</code> for floats</td></tr>
            <tr><td><code>$payload = []</code> or <code>{}</code></td><td><code>json</code> (<code>&lt;textarea&gt;</code>)</td><td>Validated and parsed with <code>JSON.parse()</code> before sending</td></tr>
            <tr><td><code>$file</code> / <code>$csv_file</code> on <code>import</code></td><td><code>file</code> / CSV Dropzone</td><td>Uses interactive CSV Dropzone on <code>type =&gt; 'import'</code></td></tr>
            <tr><td>Name contains <code>password</code>, <code>passwd</code>, <code>secret</code>, <code>token</code></td><td><code>password</code></td><td>Masked input</td></tr>
            <tr><td>Name contains <code>email</code></td><td><code>email</code></td><td>Email input</td></tr>
            <tr><td>Name matches <code>date</code>, <code>*_date</code>, <code>due_date</code>, <code>start_date</code>, <code>end_date</code></td><td><code>date</code></td><td>Native date picker</td></tr>
            <tr><td>Name matches <code>url</code>, <code>*_url</code>, <code>website</code>, <code>endpoint</code>, <code>webhook</code></td><td><code>url</code></td><td>URL input</td></tr>
            <tr><td>Name contains <code>body</code>, <code>content</code>, <code>description</code>, <code>notes</code>, <code>bio</code>, <code>message</code>, <code>reason</code>, <code>sql</code>, <code>json</code>, <code>payload</code></td><td><code>textarea</code></td><td>Full-width multi-line text area</td></tr>
            <tr><td>Anything else</td><td><code>text</code></td><td>Standard single-line text input</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Field Override Schema (fields =&gt; { ... }) &amp; HTTP 422 Validation</span></div>
        <div class="pad">
          <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin-bottom:14px"><table>
            <thead><tr><th>Key</th><th>Type</th><th>Effect</th></tr></thead>
            <tbody>
              <tr><td><code>type</code></td><td><code>string</code></td><td>Force input type: <code>text</code>, <code>email</code>, <code>password</code>, <code>number</code>, <code>date</code>, <code>url</code>, <code>textarea</code>, <code>select</code>, <code>checkbox</code>, <code>json</code>, <code>file</code>.</td></tr>
              <tr><td><code>label</code></td><td><code>string</code></td><td>Custom field label (defaults to humanized parameter name).</td></tr>
              <tr><td><code>options</code></td><td><code>arrayref / hashref</code></td><td>Turns the field into a <code>&lt;select&gt;</code> automatically. Accepts <code>['admin', 'member']</code> or <code>{ admin =&gt; 'Administrator' }</code>.</td></tr>
              <tr><td><code>placeholder</code> / <code>help</code></td><td><code>string</code></td><td>Input placeholder text and muted caption rendered below the control.</td></tr>
              <tr><td><code>default</code> / <code>required</code></td><td><code>any</code> / <code>bool</code></td><td>Override the Perl default value or required asterisk flag.</td></tr>
              <tr><td><code>min</code> / <code>max</code> / <code>step</code> / <code>rows</code></td><td><code>number</code></td><td>HTML numeric bounds/step or <code>&lt;textarea rows&gt;</code> height.</td></tr>
            </tbody>
          </table></div>
          <div class="doc-sub">${svgIcon('check', 14)}<span>Inline HTTP 422 Field Validation</span></div>
          <p class="muted" style="margin:0 0 8px">Admin forms render with <code>novalidate</code> so server-side <code>validate(...)</code> errors (HTTP <code>422</code> with <code>{errors: {field: "..."}}</code>) highlight the exact invalid fields inline without wiping user input:</p>
          ${docCodeBlock(`admin(
    group  => 'Users',
    type   => 'form',
    title  => 'Update Member Role',
    fields => {
        user_id => { label => 'User ID', min => 1, help => 'Pick an ID from the table above' },
        role    => { options => { admin => 'Administrator', lead => 'Team Lead', member => 'Member' } },
    },
);
auth('admin');
route('/api/admin/users/:user_id/role', methods => ['PATCH']);
sub update_user_role($user_id, $role) {
    my $clean = validate(
        { user_id => $user_id, role => $role },
        { user_id => 'required|int', role => 'required|in:admin,lead,member' },
    );
    # ... update user and return JSON; sibling tables auto-refresh!
}`)}
        </div>
      </div>`;
  } else if (valid === 'csv') {
    content = `
      <div class="card">
        <div class="card-head"><span>Built-in CSV Import &amp; Export Workflow</span><span class="badge b-warn">Admin-&gt;IMPORT</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Declare an endpoint with <code>type =&gt; 'import'</code> and a <code>$file</code> parameter to unlock the complete CSV import studio inside any group tab:</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('download', 13)}<span>Download Template</span></div>
              <div class="doc-step-body">Declaring <code>columns =&gt; ['title', 'priority', ...]</code> automatically enables a <strong>Download Template CSV</strong> button with pre-filled headers.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('upload', 13)}<span>Upload or Paste CSV</span></div>
              <div class="doc-step-body">Users can drag-and-drop a <code>.csv</code> file, browse disk, or switch to <strong>Paste CSV</strong> (converted to a <code>multipart/form-data</code> file upload automatically).</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('spreadsheet', 13)}<span>Live Preview</span></div>
              <div class="doc-step-body">An RFC-4180 client-side parser previews up to 5 rows + row/column counts before anything touches the database.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('check', 13)}<span>Dry Run &amp; Sync</span></div>
              <div class="doc-step-body">Supports <code>$dry_run</code> validation passes, renders summary KPI cards + error tables, and auto-refreshes sibling tables.</div>
            </div>
          </div>
          <div class="doc-callout ok">
            <strong>Automatic Table Pairing:</strong> Whenever a <code>table</code> panel and an <code>import</code> panel share the same <code>group</code>, the table toolbar automatically shows an <strong>Import CSV</strong> jump button right beside <strong>Export CSV</strong>.
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Production-Ready CSV Import Endpoint Recipe</span><span>POST /api/admin/tasks/import</span></div>
        <div class="pad">
          ${docCodeBlock(`# ui/api/endpoints.lynp
admin(
    group        => 'Tasks & Audit',
    type         => 'import',
    title        => 'Import Tasks CSV',
    description  => 'Bulk import tasks from a .csv file or pasted rows (supports Dry Run)',
    icon         => 'upload',
    order        => 4,
    columns      => ['title', 'priority', 'assignee', 'col'],
    submit_label => 'Import CSV',
    fields       => {
        dry_run => { type => 'checkbox', label => 'Dry run (validate without saving)', default => 0 },
    },
);
route('/api/admin/tasks/import', methods => ['POST']);
sub import_admin_tasks($file, $dry_run = 0) {
    die Lyn::ValidationError->new({ file => 'Upload a CSV file' }) unless $file;
    my $is_dry = ($dry_run && lc("$dry_run") ne 'false' && "$dry_run" ne '0') ? 1 : 0;

    my $raw = $file->bytes;
    $raw =~ s/\A\xEF\xBB\xBF//;
    my @lines = grep { /\S/ } split /\r?\n/, $raw;
    die Lyn::ValidationError->new({ file => 'CSV requires a header row and at least one data row' })
        if @lines < 2;

    my @headers = map { lc(trim($_)) } split /,/, shift(@lines);
    my ($imported, $skipped, @created, @errors) = (0, 0);

    for my $i (0 .. $#lines) {
        my @cols = split /,/, $lines[$i];
        my %row;
        $row{ $headers[$_] } = trim($cols[$_] // '') for 0 .. $#headers;
        if (!length($row{title} // '')) {
            $skipped++;
            push @errors, { row => $i + 2, reason => 'Missing title' };
            next;
        }
        TaskBoard::Store->create($row{title}, $row{priority} || 'medium', $row{assignee} || 'Team') unless $is_dry;
        $imported++;
        push @created, { row => $i + 2, title => $row{title}, priority => $row{priority} || 'medium' };
    }

    return {
        dryRun    => $is_dry ? JSON::PP::true : JSON::PP::false,
        totalRows => $imported + $skipped,
        imported  => $imported,
        skipped   => $skipped,
        created   => \@created,
        errors    => \@errors,
    };
}`)}
        </div>
      </div>`;
  } else if (valid === 'rbac') {
    content = `
      <div class="card">
        <div class="card-head"><span>Granular Access Control — Permission Objects, Roles &amp; User Groups</span><button class="btn sec sm" onclick="switchTab('rbac', 'roles')">${svgIcon('shield', 12)}<span>Open Access Control Tab</span></button></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn supports fine-grained, zero-boilerplate RBAC where developers declare named <strong>Permission Objects</strong> directly in <code>.lynp</code> components and JSX, while administrators create <strong>Roles</strong>, check granular permissions on each role, and assign Roles to <strong>User Groups</strong> in the <strong>Access Control</strong> tab.</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('key', 13)}<span>1. Permission Objects</span></div>
              <div class="doc-step-body">Auto-discovered from <code>&lt;div permission="key"&gt;</code>, <code>permission('key')</code>, <code>isAllowed('key')</code> / <code>is_allowed('key')</code>, or <code>Lyn::Permissions-&gt;define()</code>.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('shield', 13)}<span>2. Admin Roles</span></div>
              <div class="doc-step-body">Admins create Roles (e.g. <em>Sprint Lead</em>, <em>Billing Ops</em>) and check individual Permission Objects or wildcards (<code>tasks.*</code>, <code>*</code>).</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('users', 13)}<span>3. User Groups</span></div>
              <div class="doc-step-body">Admins create User Groups (e.g. <em>Engineering</em>), assign one or more Roles to the group, and add Users to the group.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('check', 13)}<span>4. SSR + Browser Eval</span></div>
              <div class="doc-step-body">Enforced server-side during SSR/endpoints AND hydrated via <code>&lt;meta name="lyn-permissions"&gt;</code> for reactive browser updates.</div>
            </div>
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>4 Ways Developers Define &amp; Enforce Permission Objects</span><span>Auto-discovered into Access Control</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('terminal', 14)}<span>1. JSX Element Tag &amp; Component Tag: &lt;div permission="key"&gt;</span></div>
          <p class="muted" style="margin:0 0 8px">Attach <code>permission="permission_key"</code> to any HTML element or component tag. Unauthorized elements are omitted cleanly from both SSR HTML and reactive browser renders (no <code>permission</code> attribute leaks to the DOM):</p>
          ${docCodeBlock(`# Guard any HTML tag or nested block
<div permission="tasks.delete" class="danger-zone">
    <button onClick={sub { delete_task($task->{id}); }}>Delete Task</button>
</div>

# Guard a component tag directly
<SprintAnalyticsCard permission="analytics.view" projectId={$project_id} />

# Supports OR permissions ('a|b') and dynamic expressions
<div permission="tasks.edit|tasks.manage">...</div>`)}

          <div class="doc-sub">${svgIcon('layers', 14)}<span>2. Component / Endpoint Annotation: permission('key', ...)</span></div>
          <p class="muted" style="margin:0 0 8px">Attach <code>permission(...)</code> above a component (skips render or returns <code>fallback =&gt;</code> when denied), page component, <code>route()</code> endpoint, or RPC server function (returns HTTP 401/403):</p>
          ${docCodeBlock(`permission('analytics.view', label => 'View Sprint Analytics', category => 'Analytics', fallback => '<p class="muted">Analytics locked</p>');
sub SprintAnalyticsCard($project_id = 1) {
    return <section class="card">...</section>;
}

permission('ops.purge', label => 'Purge Old Records', category => 'Operations');
route('/api/ops/purge', methods => ['POST']);
sub purge_old() {
    return { purged => JSON::PP::true };
}`)}

          <div class="doc-sub">${svgIcon('form', 14)}<span>3. Top Component Body &amp; 4. JSX Flow: is_allowed() / isAllowed()</span></div>
          <p class="muted" style="margin:0 0 8px">Call <code>is_allowed('key')</code> or <code>isAllowed('key')</code> anywhere in the top Perl body of a component, inside JSX <code>{...}</code> expressions (both SSR and reactive JS!), or inside server functions:</p>
          ${docCodeBlock(`sub TaskHeader($task) {
    # 3. Top component body
    my $can_manage = isAllowed('board.manage_columns');
    my $can_export = is_allowed('tasks.export');

    return (
        <header>
            <h2>{$task->{title}}</h2>
            {/* 4. Inline JSX flow (works in SSR and reactive client re-renders) */}
            {isAllowed('tasks.create') ? <button onClick={sub { open_create(); }}>New Task</button> : ''}
            {is_allowed('tasks.export') ? <a href="/api/export">Export CSV</a> : <span class="muted">Read-only</span>}
            {$can_manage ? <button onClick={sub { open_columns(); }}>Configure Columns</button> : ''}
        </header>
    );
}`)}

          <div class="doc-callout ok">
            <strong>Wildcards &amp; Programmatic API:</strong> Granting <code>*</code> allows every permission; granting <code>tasks.*</code> allows every key under <code>tasks.</code>. Register permissions or seed roles programmatically in <code>bootstrap.pl</code> via <code>Lyn::Permissions-&gt;define()</code>, <code>Lyn::Permissions-&gt;create_role()</code>, and <code>Lyn::Permissions-&gt;create_user_group()</code>.
          </div>
        </div>
      </div>`;
  } else {
    content = `
      <div class="card">
        <div class="card-head"><span>Built-in Admin Routes &amp; Security Endpoints</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Endpoint</th><th>Purpose</th><th>Protection</th></tr></thead>
          <tbody>
            <tr><td><code>GET ${esc(schema.prefix)}</code></td><td>Admin Console SPA (or Login page when unauthenticated)</td><td>Host allow-list + Auth/Guard + <code>no-store</code> + <code>X-Frame-Options: DENY</code></td></tr>
            <tr><td><code>GET ${esc(schema.prefix)}/login</code></td><td>Standalone Studio-styled Sign-In screen (+ Localhost Admin Picker in dev)</td><td>Host allow-list + Loopback check</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/login</code></td><td>Email/username + password authentication</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Rate Limit (<code>10 / 60s</code> per IP) + Signed HttpOnly cookie</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/dev-login</code></td><td>One-click localhost sign-in for <code>admin</code>-role accounts</td><td><strong>Strictly disabled in production</strong> + loopback IP + admin-role verification</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/logout</code></td><td>Clears Admin &amp; <code>Lyn::Auth</code> session</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin</td></tr>
            <tr><td><code>GET ${esc(schema.prefix)}/api/schema</code></td><td>Returns groups, items, params, and session metadata</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard + Per-item ability filter</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/invoke</code></td><td>Invokes admin-only <code>.lynp</code> functions &amp; <code>Lyn::Admin-&gt;register()</code> callables</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard + Per-item ability + target <code>auth()</code>/<code>permission()</code>/<code>rate_limit()</code></td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Credential Priority, Localhost Picker &amp; Production Recipes</span><span>Fail-closed in production</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('key', 14)}<span>Login Verification Order</span></div>
          <ol style="margin:4px 0 14px;padding-left:20px;line-height:1.8">
            <li><strong>Custom <code>authenticate =&gt;</code> coderef</strong> passed to <code>$app-&gt;admin(authenticate =&gt; sub ($email, $pw, $req) { ... })</code></li>
            <li><strong>Environment credentials</strong>: <code>LYN_ADMIN_PASSWORD_HASH</code> (PBKDF2-HMAC-SHA256 via <code>Lyn::Auth-&gt;hash_password</code>) or <code>LYN_ADMIN_PASSWORD</code> + optional <code>LYN_ADMIN_EMAIL</code> / <code>LYN_ADMIN_USER</code> (defaults to <code>admin</code>)</li>
            <li><strong>Database <code>users</code> table via <code>Lyn::Auth</code></strong>: queries <code>Lyn::Auth-&gt;table_name</code> and verifies against <code>Lyn::Auth-&gt;password_column</code> with constant-time dummy-hash protection. Without an <code>ability</code> only administrators get in: an admin <code>role</code> (below) or the <code>admin</code> ability</li>
          </ol>

          <div class="doc-callout warn">
            <strong>Localhost Dev Quick Admin Sign-In:</strong> On <code>127.0.0.1</code> / <code>::1</code> when not in production, the login screen lists database accounts whose <code>role</code> is in <code>['admin', 'super', 'superadmin', 'super_admin', 'owner']</code> for one-click sign-in. Non-admin roles are excluded and rejected with 403, and the endpoint is completely disabled in production.
          </div>

          <div class="doc-sub">${svgIcon('shield', 14)}<span>Production Configuration (4 Supported Patterns)</span></div>
          <p class="muted" style="margin:0 0 8px">When <code>LYN_ENV=production</code> (or <code>PLACK_ENV=production</code>), calling <code>$app-&gt;admin()</code> without <code>ability</code>, <code>guard</code>, <code>authenticate</code>, or <code>LYN_ADMIN_PASSWORD*</code> dies immediately (fail-closed):</p>
          ${docCodeBlock(`# Option 1: Gate with Lyn::Auth ability + built-in login screen (recommended)
$app->admin(
    ability       => 'admin',
    title         => 'Acme Admin',
    allowed_hosts => ['admin.acme.com'], # or LYN_ADMIN_HOSTS=admin.acme.com
);

# Option 2: Redirect guests to your app's own /login route instead of built-in login
$app->admin(ability => 'admin', built_in_login => 0);

# Option 3: Custom credential verifier + custom URL prefix
$app->admin(
    authenticate => sub ($email, $pw, $req) { MyAuth::verify_admin($email, $pw) },
    prefix       => '/internal/admin',
);

# Option 4: Environment-only admin login (no DB users table needed)
# In .env:
#   LYN_ADMIN_EMAIL=ops@acme.com
#   LYN_ADMIN_PASSWORD_HASH='pbkdf2$600000$...'
$app->admin(title => 'Ops Console');`)}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Troubleshooting &amp; Common Gotchas</span><span>Quick Diagnostics</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Symptom</th><th>Cause</th><th>Fix</th></tr></thead>
          <tbody>
            <tr><td><strong>Endpoint did not appear in Admin</strong></td><td>Path isn't under <code>/api/admin*</code>, sub doesn't start with <code>admin_</code>, or has no <code>admin()</code> annotation.</td><td>Add <code>admin(group =&gt; '...', type =&gt; 'table');</code> above the sub, or check <code>auto_discover</code> / <code>hidden =&gt; 1</code>.</td></tr>
            <tr><td><strong>Table or Stats card did not auto-load</strong></td><td>One or more Perl parameters have no default value, so Lyn waits for user input first.</td><td>Provide a default (e.g. <code>$role = ''</code>) or set <code>auto_load =&gt; 1</code> on <code>admin()</code>.</td></tr>
            <tr><td><strong>Item visible in dev but missing in production</strong></td><td>Current signed-in user does not satisfy the item's <code>ability</code>, <code>auth()</code>, or <code>permission()</code> gate.</td><td>Ensure the user passes <code>Lyn::Auth-&gt;can($ability)</code>; per-item gates hide restricted items from <code>/api/schema</code> and block <code>/api/invoke</code> with 403.</td></tr>
            <tr><td><strong>CSV Import button missing on Table toolbar</strong></td><td>No <code>type =&gt; 'import'</code> item exists in the same <code>group</code> as the <code>table</code>.</td><td>Add a <code>POST</code> endpoint with <code>type =&gt; 'import'</code> in the exact same <code>group</code> name.</td></tr>
            <tr><td><strong><code>$app-&gt;admin()</code> dies in production</strong></td><td>Fail-closed guard prevents unauthenticated admin consoles in production.</td><td>Pass <code>ability =&gt;</code>, <code>authenticate =&gt;</code>, or <code>guard =&gt;</code>, or set <code>LYN_ADMIN_PASSWORD_HASH</code> in env.</td></tr>
            <tr><td><strong>403 when changing roles or groups, or no Access Control tab</strong></td><td>Only administrators manage access control.</td><td>Grant <code>admin.rbac</code>: its holders can hand out the permissions they hold themselves.</td></tr>
            <tr><td><strong>403 "Untrusted Host" on custom domain</strong></td><td>Host header isn't in <code>allowed_hosts</code> or <code>LYN_ADMIN_HOSTS</code>.</td><td>Pass <code>allowed_hosts =&gt; ['staging.example.com']</code> or set <code>LYN_ADMIN_HOSTS</code>.</td></tr>
          </tbody>
        </table></div>
      </div>`;
  }

  const pager = `<div class="doc-pager">
    <div>${prevSec ? `<button class="btn sec" onclick="switchTab('docs', ${jsArg(prevSec.id)})">${svgIcon('arrow-left', 13)}<span>Previous: ${esc(prevSec.label)}</span></button>` : ''}</div>
    <div>${nextSec ? `<button class="btn" onclick="switchTab('docs', ${jsArg(nextSec.id)})"><span>Next: ${esc(nextSec.label)}</span>${svgIcon('arrow-right', 13)}</button>` : ''}</div>
  </div>`;

  const matchBar = q
    ? `<div class="doc-callout" style="margin-top:0;display:flex;align-items:center;gap:8px;flex-wrap:wrap"><strong>Matching guides (${visibleSections.length}):</strong>${visibleSections.length ? visibleSections.map(s => `<button class="btn ${valid === s.id ? '' : 'sec'} sm" onclick="switchTab('docs', ${jsArg(s.id)})">${svgIcon(s.icon, 12)}<span>${esc(s.label)}</span></button>`).join('') : '<span class="muted">No sections matched "' + esc(docsQuery) + '".</span>'}</div>`
    : '';

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${svgIcon('book', 18)}<span>Lyn Admin Documentation</span> <span class="badge b-attr">${esc(schema.prefix)} · ${DOC_SECTIONS.length} guides</span></span>
      <div class="row">
        <label for="docs-search" class="muted" style="font-size:12px">Find topic</label>
        <input id="docs-search" name="docs-search" value="${esc(docsQuery)}" placeholder="Search docs (csv, rbac, icons...)" style="width:220px" oninput="docsQuery=this.value;renderDocs(${jsArg(valid)})">
        <button class="btn sec" onclick="switchTab('overview', null)">${svgIcon('arrow-left', 13)}<span>Overview</span></button>
      </div>
    </h1>
    ${matchBar}
    ${content}
    ${pager}`;

  const dsEl = document.getElementById('docs-search');
  if (dsEl && docsQuery) {
    dsEl.focus();
    dsEl.setSelectionRange(docsQuery.length, docsQuery.length);
  }
}
window.renderDocs = renderDocs;

function toggleGroupDocs(slug) {
  groupDocsOpen[slug] = !groupDocsOpen[slug];
  renderGroup(slug);
}
window.toggleGroupDocs = toggleGroupDocs;

function renderGroupDocsCard(group, items) {
  const uniqueTypes = [...new Set(items.map(it => it.type))];
  const typeDocTarget = t => (t === 'import' ? 'csv' : (t === 'form' ? 'fields' : 'types'));
  const rows = items.map(it => `<tr>
    <td><strong><a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})">${esc(it.title)}</a></strong></td>
    <td>${discoveryBadge(it.discovery)}</td>
    <td><span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span></td>
    <td>${it.autoLoad ? '<span class="badge b-get">Auto</span>' : '<span class="badge b-attr">On submit</span>'}</td>
    <td>${transportBadge(it)}</td>
    <td><code>${esc(it.source || '--')}</code></td>
  </tr>`).join('');

  const groupIconVal = group.icon || 'folder';
  const groupSnippet = `# bootstrap.pl — Tab configuration for "${group.name}"\nLyn::Admin->group(${JSON.stringify(group.name)}, icon => ${JSON.stringify(groupIconVal)}, order => ${Number(group.order ?? 100)}, description => ${JSON.stringify(group.description || '')});\n\n# Add another endpoint or admin-only RPC to this tab in a .lynp file:\nadmin(group => ${JSON.stringify(group.name)}, type => 'table', title => 'New Panel', order => ${(items.length + 1) * 10});\nroute('/api/admin/${group.slug}/example', methods => ['GET']);\nsub example_${group.slug.replace(/[^a-z0-9]+/g, '_')}() { return { items => [] }; }`;

  return `<div class="card" id="group-docs-${esc(group.slug)}" style="border-top:3px solid var(--accent)">
    <div class="card-head">
      <span class="card-title">${svgIcon('book', 14)}<span>Tab Docs — How "${esc(group.name)}" Appears in ${esc(schema.prefix)}</span></span>
      <div class="row" style="gap:6px">
        <button class="btn sec sm" onclick="switchTab('docs', 'discovery')">${svgIcon('layers', 12)}<span>Discovery Guide</span></button>
        <button class="btn sec sm" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 12)}<span>Full Admin Docs</span></button>
        <button class="btn sec sm" onclick="toggleGroupDocs(${jsArg(group.slug)})">Hide</button>
      </div>
    </div>
    <div class="pad">
      <p class="muted" style="margin-top:0">This tab collects all <strong>${items.length}</strong> discovered item${items.length === 1 ? '' : 's'} assigned to <code>group =&gt; ${esc(JSON.stringify(group.name))}</code> (tab order <code>${esc(group.order)}</code>, icon <code>${esc(groupIconVal)}</code>). Mutations (<code>form</code>, <code>action</code>, <code>import</code>) in this tab automatically refresh sibling auto-loaded panels on success.</p>
      <div class="row" style="gap:6px;margin-bottom:12px">
        <span class="muted" style="font-size:12px">Panel types in this tab:</span>
        ${uniqueTypes.map(t => `<button class="btn sec sm" onclick="switchTab('docs', ${jsArg(typeDocTarget(t))})">${svgIcon(t, 12)}<span>${esc(t.toUpperCase())} docs</span></button>`).join('')}
      </div>
      <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin-bottom:12px"><table>
        <thead><tr><th>Panel</th><th>Discovered Via</th><th>Type</th><th>Load</th><th>Transport</th><th>Source</th></tr></thead>
        <tbody>${rows}</tbody>
      </table></div>
      ${docCodeBlock(groupSnippet)}
    </div>
  </div>`;
}

function visibleGroupItems(slug) {
  const all = (schema.items || []).filter(x => x.groupSlug === slug);
  if (activeSub && activeSub.startsWith('item:')) {
    const id = activeSub.slice(5);
    const match = all.find(x => x.id === id);
    return match ? [match] : all;
  }
  return all;
}

function renderGroup(slug) {
  const group = (schema.groups || []).find(g => g.slug === slug);
  if (!group) {
    switchTab('overview', null);
    return;
  }
  const allItems = (schema.items || []).filter(x => x.groupSlug === slug);
  const focusedId = activeSub && activeSub.startsWith('item:') ? activeSub.slice(5) : null;
  const docsVisible = !!groupDocsOpen[slug];

  let side = `
    <div class="side-group">${esc(group.name)}</div>
    <button class="nav ${!focusedId ? 'active' : ''}" onclick="switchTab(${jsArg(slug)}, null)">
      <span class="nav-label">${groupIcon(group, 14)}<span>All in ${esc(group.name)}</span></span>
      <span class="nav-count">${allItems.length}</span>
    </button>
    <div class="side-group">Endpoints &amp; RPCs</div>
  `;
  for (const it of allItems) {
    side += `<button class="nav ${focusedId === it.id ? 'active' : ''}" onclick="switchTab(${jsArg(slug)}, ${jsArg('item:' + it.id)})" title="${esc(it.title)}">
      <span class="nav-label">${itemIcon(it, 13)}<span>${esc(it.title)}</span></span>
      <span class="nav-count">${esc(shortType(it.type))}</span>
    </button>`;
  }
  renderSidebar(side, null, slug);

  const shown = focusedId ? allItems.filter(x => x.id === focusedId) : allItems;
  const headerRight = `
    <button class="btn sec" id="btn-tab-docs" onclick="toggleGroupDocs(${jsArg(slug)})">${svgIcon('book', 13)}<span>${docsVisible ? 'Hide Tab Docs' : 'Tab Docs'}</span></button>
    ${focusedId
      ? `<button class="btn sec" onclick="switchTab(${jsArg(slug)}, null)">${svgIcon('arrow-left', 13)}<span>All in ${esc(group.name)}</span></button>`
      : `<button class="btn sec" onclick="refreshActive()">${svgIcon('refresh', 13)}<span>Refresh Group</span></button>`}`;

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${groupIcon(group, 18)}<span>${esc(group.name)}${focusedId && shown[0] ? ' / ' + esc(shown[0].title) : ''}</span></span>
      <div class="row">${headerRight}</div>
    </h1>
    ${!focusedId && group.description ? `<p class="muted" style="margin:-10px 0 16px">${esc(group.description)}</p>` : ''}
    ${docsVisible ? renderGroupDocsCard(group, shown) : ''}
    <div id="group-cards">${shown.map(it => `<div id="card-wrap-${cssId(it.id)}"></div>`).join('')}</div>`;

  for (const it of shown) {
    renderItemCard(it);
    const st = stOf(it.id);
    if (it.autoLoad && st.result === undefined && !st.loading && st.error === null) {
      executeItem(it.id, false);
    }
  }
}

// --- ACCESS CONTROL (RBAC: PERMISSION OBJECTS, ROLES, USER GROUPS, INSPECTOR) ---
function setRbacFlash(ok, text) {
  rbacFlash = { ok, text };
}

async function loadRbac(force = false) {
  if (rbacData && !force) return;
  rbacLoading = true;
  renderRbacView();
  const res = await adminApi('rbac');
  rbacLoading = false;
  if (!res.ok || !res.data || res.data.ok === false) {
    rbacData = { dbAvailable: false, storageMode: 'memory', permissions: [], roles: [], groups: [], users: [], error: (res.data && res.data.error) || ('HTTP ' + res.status) };
  } else {
    rbacData = res.data;
    if (schema) {
      schema.rbacSummary = {
        permissions: (rbacData.permissions || []).length,
        roles: (rbacData.roles || []).length,
        groups: (rbacData.groups || []).length,
      };
      renderTopTabs();
    }
    if (!rbacSelectedRoleId && (rbacData.roles || []).length) {
      rbacSelectedRoleId = rbacData.roles[0].id;
    } else if (rbacSelectedRoleId && !(rbacData.roles || []).some(r => r.id === rbacSelectedRoleId)) {
      rbacSelectedRoleId = (rbacData.roles || []).length ? rbacData.roles[0].id : null;
    }
    rbacDraftRoleId = null;
    if (!rbacInspectUserId && (rbacData.users || []).length) {
      rbacInspectUserId = String(rbacData.users[0].id);
    }
  }
  renderRbacView();
}

function renderRbac(sub = 'roles') {
  const validSub = ['roles', 'groups', 'permissions', 'inspect'].includes(sub) ? sub : 'roles';
  activeSub = validSub;
  if (!rbacData && !rbacLoading) {
    loadRbac(true);
    return;
  }
  renderRbacView();
}
window.renderRbac = renderRbac;

function rbacSourceLabel(src) {
  if (src.tag) return src.tag;
  if (src.kind === 'jsx_tag') return '<tag permission>';
  if (src.kind === 'jsx_component') return '<Component permission>';
  if (src.kind === 'jsx_flow') return 'JSX flow';
  if (src.kind === 'component_body') return 'component body';
  if (src.kind === 'component_attr') return 'permission()';
  return src.kind || 'defined';
}

function rbacPermMatches(grants, needed) {
  const n = String(needed || '').trim().toLowerCase();
  for (const raw of (grants || [])) {
    const g = String(raw || '').trim().toLowerCase();
    if (!g) continue;
    if (g === '*' || g === n) return true;
    if (g.endsWith('.*') && n.startsWith(g.slice(0, -1))) return true;
    if (g.endsWith(':*') && n.startsWith(g.slice(0, -1))) return true;
  }
  return false;
}

function renderRbacView() {
  const sub = ['roles', 'groups', 'permissions', 'inspect'].includes(activeSub) ? activeSub : 'roles';
  const data = rbacData || { dbAvailable: true, storageMode: 'database', permissions: [], roles: [], groups: [], users: [] };
  const perms = data.permissions || [];
  const roles = data.roles || [];
  const groups = data.groups || [];
  const users = data.users || [];

  const side = `
    <div class="side-group">Access Control</div>
    <button class="nav ${sub === 'roles' ? 'active' : ''}" onclick="switchTab('rbac', 'roles')">
      <span class="nav-label">${svgIcon('shield', 14)}<span>Roles &amp; Permissions</span></span>
      <span class="nav-count">${roles.length}</span>
    </button>
    <button class="nav ${sub === 'groups' ? 'active' : ''}" onclick="switchTab('rbac', 'groups')">
      <span class="nav-label">${svgIcon('users', 14)}<span>User Groups</span></span>
      <span class="nav-count">${groups.length}</span>
    </button>
    <button class="nav ${sub === 'permissions' ? 'active' : ''}" onclick="switchTab('rbac', 'permissions')">
      <span class="nav-label">${svgIcon('key', 14)}<span>Permission Objects</span></span>
      <span class="nav-count">${perms.length}</span>
    </button>
    <button class="nav ${sub === 'inspect' ? 'active' : ''}" onclick="switchTab('rbac', 'inspect')">
      <span class="nav-label">${svgIcon('detail', 14)}<span>Access Inspector</span></span>
    </button>
  `;
  renderSidebar(side, null, null);

  if (rbacLoading && !rbacData) {
    document.getElementById('admin-main').innerHTML = `
      <h1><span class="h1-title">${svgIcon('shield', 18)}<span>Access Control</span></span></h1>
      <div class="card"><div class="pad muted">Loading Permission Objects, Roles, and User Groups...</div></div>`;
    return;
  }

  const flashHtml = rbacFlash
    ? `<div class="status-banner ${rbacFlash.ok ? 'ok' : 'err'}"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon(rbacFlash.ok ? 'check' : 'alert', 14)}<span>${esc(rbacFlash.text)}</span></span><button class="btn sec sm" onclick="rbacFlash=null;renderRbacView()">Dismiss</button></div>`
    : '';
  const dbWarn = !data.dbAvailable
    ? `<div class="doc-callout warn"><strong>In-Memory Mode:</strong> No persistent database is attached; Roles and User Groups are stored in memory for this process. Connect a database via <code>Lyn::Db-&gt;connect()</code> for durable storage.</div>`
    : '';

  const statsHtml = `
    <div class="grid">
      <div class="stat"><div class="label">Permission Objects</div><div class="val">${perms.length}</div></div>
      <div class="stat"><div class="label">Roles</div><div class="val">${roles.length}</div></div>
      <div class="stat"><div class="label">User Groups</div><div class="val">${groups.length}</div></div>
      <div class="stat"><div class="label">Users</div><div class="val">${users.length}</div></div>
    </div>`;

  let body = '';
  if (sub === 'roles') {
    const activeRole = roles.find(r => r.id === rbacSelectedRoleId) || roles[0] || null;
    if (activeRole && !rbacLoading) rbacSelectedRoleId = activeRole.id;

    const pq = rbacPermQuery.trim().toLowerCase();
    const filteredPerms = pq
      ? perms.filter(p => [p.key, p.label, p.category, p.description].join(' ').toLowerCase().includes(pq))
      : perms;
    const byCat = {};
    for (const p of filteredPerms) {
      const cat = p.category || 'General';
      if (!byCat[cat]) byCat[cat] = [];
      byCat[cat].push(p);
    }
    const catNames = Object.keys(byCat).sort();

    let editorHtml = '';
    if (activeRole) {
      if (rbacDraftRoleId !== activeRole.id) {
        rbacDraftRoleId = activeRole.id;
        rbacDraftPerms = new Set(activeRole.permissions || []);
      }
      const grantedSet = rbacDraftPerms;
      const hasWildcard = grantedSet.has('*');
      const isConfirming = rbacConfirmDelete === 'role:' + activeRole.id;

      const matrixHtml = catNames.length
        ? catNames.map(cat => {
            const cPerms = byCat[cat];
            return `<div class="perm-cat">
              <div class="perm-cat-head">
                <span>${esc(cat)} <span class="muted">(${cPerms.length})</span></span>
                <div class="row" style="gap:6px">
                  <button type="button" class="btn sec sm" onclick="rbacToggleCategory(${jsArg(cat)}, true)">Select All</button>
                  <button type="button" class="btn sec sm" onclick="rbacToggleCategory(${jsArg(cat)}, false)">Clear</button>
                </div>
              </div>
              <div class="perm-grid">${cPerms.map(p => {
                const checked = grantedSet.has(p.key);
                const srcTags = (p.sources || []).slice(0, 2).map(s => `<span class="badge b-attr">${esc(rbacSourceLabel(s))}</span>`).join('');
                return `<label class="perm-check ${checked ? 'checked' : ''}" data-perm-cat="${esc(cat)}">
                  <input type="checkbox" name="role_perm" value="${esc(p.key)}" ${checked ? 'checked' : ''} onchange="rbacTogglePerm(${jsArg(p.key)}, this.checked, this)">
                  <span class="perm-meta">
                    <span class="perm-key">${esc(p.key)}</span>
                    <span class="perm-lbl">${esc(p.label)}</span>
                    ${srcTags ? `<span class="perm-srcs">${srcTags}</span>` : ''}
                  </span>
                </label>`;
              }).join('')}</div>
            </div>`;
          }).join('')
        : `<div class="muted" style="padding:12px 0">No permission objects match. Add <code>&lt;div permission="key"&gt;</code> or <code>is_allowed('key')</code> in a <code>.lynp</code> component, or define a custom permission object in the Permission Objects tab.</div>`;

      editorHtml = `<div class="card">
        <div class="card-head">
          <span class="card-title">${svgIcon('shield', 14)}<span>Edit Role: ${esc(activeRole.name)}</span> <span class="badge b-attr">${esc(activeRole.slug)}</span></span>
          <span class="muted">${activeRole.permissionCount} permission${activeRole.permissionCount === 1 ? '' : 's'} · ${activeRole.groupCount} user group${activeRole.groupCount === 1 ? '' : 's'}</span>
        </div>
        <div class="pad">
          <form id="rbac-edit-role-form" onsubmit="event.preventDefault();rbacSaveRole(${activeRole.id})">
            <div class="form-grid">
              <div class="field">
                <label for="edit-role-name">Role Name <span class="req">*</span></label>
                <input id="edit-role-name" name="name" value="${esc(activeRole.name)}" required>
              </div>
              <div class="field">
                <label for="edit-role-slug">Slug</label>
                <input id="edit-role-slug" name="slug" value="${esc(activeRole.slug)}">
              </div>
              <div class="field full">
                <label for="edit-role-desc">Description</label>
                <input id="edit-role-desc" name="description" value="${esc(activeRole.description || '')}" placeholder="Describe what this role can do...">
              </div>
            </div>

            <div class="row" style="justify-content:space-between;margin:14px 0 10px">
              <strong style="font-size:13px">Granular Permission Objects</strong>
              <input id="rbac-perm-search" value="${esc(rbacPermQuery)}" placeholder="Filter permission keys..." style="width:220px" oninput="rbacPermQuery=this.value;renderRbacView()">
            </div>

            <label class="perm-check ${hasWildcard ? 'checked' : ''}" style="margin-bottom:12px">
              <input type="checkbox" name="role_perm" value="*" ${hasWildcard ? 'checked' : ''} onchange="rbacTogglePerm('*', this.checked, this)">
              <span class="perm-meta">
                <span class="perm-key">* (Full Wildcard Access)</span>
                <span class="perm-lbl">Grants every current and future Permission Object automatically (recommended for super-admin roles).</span>
              </span>
            </label>

            ${matrixHtml}

            <div class="row" style="justify-content:space-between;margin-top:14px">
              <div class="row">
                <button type="submit" class="btn">${svgIcon('check', 13)}<span>Save Role &amp; Permissions</span></button>
                <button type="button" class="btn sec" onclick="switchTab('rbac', 'groups')">${svgIcon('users', 13)}<span>Assign to User Groups</span></button>
              </div>
              <button type="button" class="btn danger sm" onclick="rbacConfirmDelete=${jsArg('role:' + activeRole.id)};renderRbacView()">Delete Role</button>
            </div>
            ${isConfirming ? `<div class="confirm-bar">
              <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>Delete role "${esc(activeRole.name)}" and remove it from all user groups?</span></span>
              <div class="row">
                <button type="button" class="btn danger sm" onclick="rbacDeleteRole(${activeRole.id})">Confirm Delete</button>
                <button type="button" class="btn sec sm" onclick="rbacConfirmDelete=null;renderRbacView()">Cancel</button>
              </div>
            </div>` : ''}
          </form>
        </div>
      </div>`;
    }

    body = `
      <div class="card">
        <div class="card-head"><span>Create Role</span><span>Admin-defined granular role</span></div>
        <div class="pad">
          <form id="rbac-create-role-form" onsubmit="event.preventDefault();rbacCreateRole()">
            <div class="form-grid">
              <div class="field">
                <label for="new-role-name">Role Name <span class="req">*</span></label>
                <input id="new-role-name" name="name" placeholder="e.g. Sprint Auditor" required>
              </div>
              <div class="field">
                <label for="new-role-slug">Slug (optional)</label>
                <input id="new-role-slug" name="slug" placeholder="e.g. sprint_auditor">
              </div>
              <div class="field">
                <label for="new-role-desc">Description</label>
                <input id="new-role-desc" name="description" placeholder="Read-only analytics & audit export">
              </div>
              <div class="field inline-check">
                <input type="checkbox" id="new-role-wildcard" name="wildcard">
                <label for="new-role-wildcard">Grant Full Access (*)</label>
              </div>
            </div>
            <button type="submit" class="btn">${svgIcon('shield', 13)}<span>Create Role</span></button>
          </form>
        </div>
      </div>

      ${roles.length ? `<div class="role-pills">${roles.map(r => `<button type="button" class="role-pill ${activeRole && activeRole.id === r.id ? 'active' : ''}" onclick="rbacSelectedRoleId=${r.id};rbacConfirmDelete=null;renderRbacView()">${svgIcon('shield', 12)}<span>${esc(r.name)}</span><span class="top-count">${r.permissions.includes('*') ? '*' : r.permissionCount}</span></button>`).join('')}</div>` : '<div class="card"><div class="pad muted">No roles created yet. Create your first role above to configure granular permissions.</div></div>'}
      ${editorHtml}`;
  } else if (sub === 'groups') {
    const groupCards = groups.map(g => {
      const assignedRoles = new Set(g.roleIds || []);
      const memberSet = new Set((g.memberIds || []).map(String));
      const isConfirming = rbacConfirmDelete === 'group:' + g.id;
      const effBadges = (g.effectivePermissions || []).length
        ? (g.effectivePermissions || []).map(k => `<span class="badge b-get">${esc(k)}</span>`).join('')
        : '<span class="muted" style="font-size:12px">No permissions yet — assign at least one role below.</span>';

      return `<div class="card">
        <div class="card-head">
          <span class="card-title">${svgIcon('users', 14)}<span>${esc(g.name)}</span> <span class="badge b-attr">${esc(g.slug)}</span></span>
          <span class="muted">${(g.roles || []).length} role${(g.roles || []).length === 1 ? '' : 's'} · ${g.memberCount} member${g.memberCount === 1 ? '' : 's'}</span>
        </div>
        <div class="pad">
          <form id="rbac-group-form-${g.id}" onsubmit="event.preventDefault();rbacSaveGroup(${g.id})">
            <div class="form-grid">
              <div class="field">
                <label for="grp-name-${g.id}">Group Name <span class="req">*</span></label>
                <input id="grp-name-${g.id}" name="name" value="${esc(g.name)}" required>
              </div>
              <div class="field">
                <label for="grp-desc-${g.id}">Description</label>
                <input id="grp-desc-${g.id}" name="description" value="${esc(g.description || '')}" placeholder="Team or department scope">
              </div>
            </div>

            <div class="doc-sub" style="font-size:12px">${svgIcon('shield', 13)}<span>Assigned Roles (Granular Access Control)</span></div>
            <div class="perm-grid" style="padding:8px 0 12px">${roles.length ? roles.map(r => {
              const checked = assignedRoles.has(r.id);
              return `<label class="perm-check ${checked ? 'checked' : ''}">
                <input type="checkbox" name="group_role" value="${r.id}" ${checked ? 'checked' : ''} onchange="this.closest('.perm-check').classList.toggle('checked', this.checked)">
                <span class="perm-meta">
                  <span class="perm-key">${esc(r.name)} <span class="muted">(${esc(r.slug)})</span></span>
                  <span class="perm-lbl">${r.permissions.includes('*') ? 'Full Access (*)' : r.permissionCount + ' permission object' + (r.permissionCount === 1 ? '' : 's')}</span>
                </span>
              </label>`;
            }).join('') : '<div class="muted">Create roles in Roles &amp; Permissions first.</div>'}</div>

            <div class="doc-sub" style="font-size:12px">${svgIcon('users', 13)}<span>Group Members</span></div>
            <div class="perm-grid" style="padding:8px 0 12px">${users.length ? users.map(u => {
              const checked = memberSet.has(String(u.id));
              return `<label class="perm-check ${checked ? 'checked' : ''}">
                <input type="checkbox" name="group_member" value="${esc(u.id)}" ${checked ? 'checked' : ''} onchange="this.closest('.perm-check').classList.toggle('checked', this.checked)">
                <span class="perm-meta">
                  <span class="perm-key">${esc(u.name)}</span>
                  <span class="perm-lbl">${esc(u.email || ('#' + u.id))}${u.role ? ' · ' + esc(u.role) : ''}</span>
                </span>
              </label>`;
            }).join('') : '<div class="muted">No user accounts found in database.</div>'}</div>

            <div style="margin-bottom:12px">
              <div class="muted" style="font-size:11px;text-transform:uppercase;letter-spacing:.05em;margin-bottom:4px">Effective Group Permissions</div>
              <div class="badge-list">${effBadges}</div>
            </div>

            <div class="row" style="justify-content:space-between">
              <button type="submit" class="btn">${svgIcon('check', 13)}<span>Save User Group</span></button>
              <button type="button" class="btn danger sm" onclick="rbacConfirmDelete=${jsArg('group:' + g.id)};renderRbacView()">Delete Group</button>
            </div>
            ${isConfirming ? `<div class="confirm-bar">
              <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>Delete user group "${esc(g.name)}"?</span></span>
              <div class="row">
                <button type="button" class="btn danger sm" onclick="rbacDeleteGroup(${g.id})">Confirm Delete</button>
                <button type="button" class="btn sec sm" onclick="rbacConfirmDelete=null;renderRbacView()">Cancel</button>
              </div>
            </div>` : ''}
          </form>
        </div>
      </div>`;
    }).join('') || '<div class="card"><div class="pad muted">No user groups created yet. Create a user group above and assign roles to it.</div></div>';

    body = `
      <div class="card">
        <div class="card-head"><span>Create User Group</span><span>Assign granular roles to groups of users</span></div>
        <div class="pad">
          <form id="rbac-create-group-form" onsubmit="event.preventDefault();rbacCreateGroup()">
            <div class="form-grid">
              <div class="field">
                <label for="new-grp-name">User Group Name <span class="req">*</span></label>
                <input id="new-grp-name" name="name" placeholder="e.g. Engineering Leads" required>
              </div>
              <div class="field">
                <label for="new-grp-slug">Slug (optional)</label>
                <input id="new-grp-slug" name="slug" placeholder="e.g. engineering_leads">
              </div>
              <div class="field full">
                <label for="new-grp-desc">Description</label>
                <input id="new-grp-desc" name="description" placeholder="Users with sprint management and release permissions">
              </div>
            </div>
            ${roles.length ? `<div style="margin-bottom:10px">
              <div class="muted" style="font-size:12px;margin-bottom:6px">Initial Roles</div>
              <div class="row" style="gap:10px">${roles.map(r => `<label style="display:inline-flex;align-items:center;gap:5px;font-size:12px;cursor:pointer"><input type="checkbox" name="init_role" value="${r.id}"><span>${esc(r.name)}</span></label>`).join('')}</div>
            </div>` : ''}
            <button type="submit" class="btn">${svgIcon('users', 13)}<span>Create User Group</span></button>
          </form>
        </div>
      </div>
      ${groupCards}`;
  } else if (sub === 'permissions') {
    const pq = rbacPermQuery.trim().toLowerCase();
    const filteredPerms = pq
      ? perms.filter(p => [p.key, p.label, p.category, p.description].join(' ').toLowerCase().includes(pq))
      : perms;

    const rows = filteredPerms.map(p => {
      const assignedRoles = roles.filter(r => rbacPermMatches(r.permissions, p.key));
      const srcHtml = (p.sources || []).map(s => {
        const loc = s.file ? `${s.file}${s.line ? ':' + s.line : ''}` : '';
        return `<div style="margin-bottom:3px"><span class="badge b-attr">${esc(rbacSourceLabel(s))}</span>${s.component ? ` <code>${esc(s.component)}</code>` : ''}${loc ? ` <span class="muted" style="font-size:11px">${esc(loc)}</span>` : ''}</div>`;
      }).join('') || '<span class="muted">--</span>';
      const roleBadges = assignedRoles.length
        ? assignedRoles.map(r => `<span class="badge b-get">${esc(r.name)}</span>`).join(' ')
        : '<span class="muted">Unassigned</span>';
      return `<tr>
        <td><code>${esc(p.key)}</code></td>
        <td><span class="badge b-post">${esc(p.category)}</span></td>
        <td><strong>${esc(p.label)}</strong>${p.description ? `<div class="muted" style="font-size:12px">${esc(p.description)}</div>` : ''}</td>
        <td>${srcHtml}</td>
        <td>${roleBadges}</td>
        <td style="text-align:right">${p.isCustom ? `<button class="btn danger sm" onclick="rbacDeletePermission(${jsArg(p.key)})">Remove</button>` : '<span class="muted" style="font-size:11px">Code</span>'}</td>
      </tr>`;
    }).join('') || '<tr><td colspan="6" class="muted">No permission objects discovered yet.</td></tr>';

    body = `
      <div class="card">
        <div class="card-head">
          <span>Discovered &amp; Custom Permission Objects</span>
          <div class="row" style="gap:8px">
            <input id="rbac-perm-search" value="${esc(rbacPermQuery)}" placeholder="Filter keys, labels..." style="width:200px" oninput="rbacPermQuery=this.value;renderRbacView()">
            <span>${filteredPerms.length} shown</span>
          </div>
        </div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Permission Key</th><th>Category</th><th>Label</th><th>Defined In (Components / JSX / Flow)</th><th>Granted By Roles</th><th></th></tr></thead>
          <tbody>${rows}</tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Define Custom Permission Object</span><span>Optional manual permission key</span></div>
        <div class="pad">
          <form id="rbac-create-perm-form" onsubmit="event.preventDefault();rbacCreatePermission()">
            <div class="form-grid">
              <div class="field">
                <label for="new-perm-key">Permission Key <span class="req">*</span></label>
                <input id="new-perm-key" name="key" placeholder="e.g. billing.export_invoices" required>
              </div>
              <div class="field">
                <label for="new-perm-label">Label</label>
                <input id="new-perm-label" name="label" placeholder="Export Billing Invoices">
              </div>
              <div class="field">
                <label for="new-perm-cat">Category</label>
                <input id="new-perm-cat" name="category" placeholder="Billing">
              </div>
              <div class="field">
                <label for="new-perm-desc">Description</label>
                <input id="new-perm-desc" name="description" placeholder="Allow downloading invoice CSV reports">
              </div>
            </div>
            <button type="submit" class="btn">${svgIcon('key', 13)}<span>Save Permission Object</span></button>
          </form>
        </div>
      </div>`;
  } else {
    const selUid = rbacInspectUserId || (users[0] ? String(users[0].id) : '');
    const userOptions = users.map(u => `<option value="${esc(u.id)}" ${String(u.id) === String(selUid) ? 'selected' : ''}>${esc(u.name)} (${esc(u.email || '#' + u.id)}${u.role ? ' · ' + esc(u.role) : ''})</option>`).join('');
    let resultHtml = '<div class="muted">Select a user and click Inspect to view their User Groups, Roles, and Effective Permission Objects.</div>';
    if (rbacInspectResult && rbacInspectResult.ok) {
      const ins = rbacInspectResult;
      const checkBanner = ins.check
        ? `<div class="status-banner ${ins.check.allowed ? 'ok' : 'err'}"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon(ins.check.allowed ? 'check' : 'alert', 14)}<span><code>is_allowed(${esc(JSON.stringify(ins.check.key))})</code>: <strong>${ins.check.allowed ? 'ALLOWED' : 'DENIED'}</strong></span></span></div>`
        : '';
      const groupPills = (ins.groups || []).length
        ? ins.groups.map(g => `<span class="badge b-post">${esc(g.name)}</span>`).join(' ')
        : '<span class="muted">Not assigned to any user group</span>';
      const roleRows = (ins.roles || []).map(r => `<tr>
        <td><strong>${esc(r.name)}</strong> <code>${esc(r.slug)}</code></td>
        <td>${(r.sources || []).map(s => `<span class="badge b-attr">${esc(s)}</span>`).join(' ')}</td>
        <td>${(r.permissions || []).map(k => `<span class="badge b-get">${esc(k)}</span>`).join(' ') || '<span class="muted">None</span>'}</td>
      </tr>`).join('') || '<tr><td colspan="3" class="muted">No effective roles assigned.</td></tr>';
      const permRows = perms.map(p => {
        const ok = rbacPermMatches(ins.permissions, p.key);
        return `<tr>
          <td><code>${esc(p.key)}</code></td>
          <td>${esc(p.label)}</td>
          <td><span class="badge ${ok ? 'b-get' : 'b-err'}">${ok ? 'ALLOWED' : 'DENIED'}</span></td>
        </tr>`;
      }).join('');
      resultHtml = `
        ${checkBanner}
        <div style="margin-bottom:14px">
          <div class="muted" style="font-size:11px;text-transform:uppercase;letter-spacing:.05em;margin-bottom:5px">Member of User Groups</div>
          <div class="badge-list">${groupPills}</div>
        </div>
        <div class="card" style="margin-bottom:14px">
          <div class="card-head"><span>Effective Roles</span><span>${(ins.roles || []).length}</span></div>
          <div class="tbl-wrap"><table>
            <thead><tr><th>Role</th><th>Granted Via</th><th>Permissions</th></tr></thead>
            <tbody>${roleRows}</tbody>
          </table></div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Permission Objects Evaluation</span><span>${(ins.permissions || []).length} granted keys</span></div>
          <div class="tbl-wrap"><table>
            <thead><tr><th>Permission Key</th><th>Label</th><th>Status</th></tr></thead>
            <tbody>${permRows || '<tr><td colspan="3" class="muted">No permission objects defined.</td></tr>'}</tbody>
          </table></div>
        </div>`;
    }

    body = `
      <div class="card">
        <div class="card-head"><span>Effective Access Inspector</span><span>Live is_allowed() evaluation</span></div>
        <div class="pad">
          <form onsubmit="event.preventDefault();rbacInspect()" style="margin-bottom:16px">
            <div class="form-grid">
              <div class="field">
                <label for="inspect-user">User Account</label>
                <select id="inspect-user" onchange="rbacInspectUserId=this.value;rbacInspect()">${userOptions || '<option value="">No users</option>'}</select>
              </div>
              <div class="field">
                <label for="inspect-check">Test Permission Key (optional)</label>
                <input id="inspect-check" value="${esc(rbacInspectCheck)}" placeholder="e.g. tasks.delete or tasks.edit|tasks.manage" oninput="rbacInspectCheck=this.value">
              </div>
            </div>
            <button type="submit" class="btn">${svgIcon('detail', 13)}<span>Inspect Effective Permissions</span></button>
          </form>
          ${resultHtml}
        </div>
      </div>`;
  }

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${svgIcon('shield', 18)}<span>Access Control — Roles, User Groups &amp; Permission Objects</span></span>
      <div class="row">
        <button class="btn sec" onclick="switchTab('docs', 'rbac')">${svgIcon('book', 13)}<span>RBAC Docs</span></button>
        <button class="btn sec" onclick="loadRbac(true)">${svgIcon('refresh', 13)}<span>Refresh</span></button>
      </div>
    </h1>
    ${flashHtml}
    ${dbWarn}
    ${statsHtml}
    ${body}`;

  const psEl = document.getElementById('rbac-perm-search');
  if (psEl && rbacPermQuery) {
    psEl.focus();
    psEl.setSelectionRange(rbacPermQuery.length, rbacPermQuery.length);
  }
}

function rbacTogglePerm(key, checked, inputEl) {
  if (checked) rbacDraftPerms.add(key);
  else rbacDraftPerms.delete(key);
  if (inputEl && inputEl.closest('.perm-check')) {
    inputEl.closest('.perm-check').classList.toggle('checked', !!checked);
  }
}
window.rbacTogglePerm = rbacTogglePerm;

function rbacToggleCategory(cat, checked) {
  document.querySelectorAll('#rbac-edit-role-form label[data-perm-cat]').forEach(lbl => {
    if (lbl.dataset.permCat === cat) {
      const cb = lbl.querySelector('input[type="checkbox"]');
      if (cb) {
        cb.checked = !!checked;
        if (checked) rbacDraftPerms.add(cb.value);
        else rbacDraftPerms.delete(cb.value);
        lbl.classList.toggle('checked', !!checked);
      }
    }
  });
}
window.rbacToggleCategory = rbacToggleCategory;

async function rbacCreateRole() {
  const form = document.getElementById('rbac-create-role-form');
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const slug = form.querySelector('[name="slug"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const wildcard = form.querySelector('[name="wildcard"]').checked;
  const res = await adminApi('rbac/roles', {
    method: 'POST',
    body: JSON.stringify({ name, slug, description, permissions: wildcard ? ['*'] : [] }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to create role');
    renderRbacView();
    return;
  }
  const newId = res.data.role.id;
  setRbacFlash(true, `Created role "${res.data.role.name}" — configure its granular permissions below.`);
  await loadRbac(true);
  rbacSelectedRoleId = newId;
  rbacDraftRoleId = null;
  renderRbacView();
}
window.rbacCreateRole = rbacCreateRole;

async function rbacSaveRole(roleId) {
  const form = document.getElementById('rbac-edit-role-form');
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const slug = form.querySelector('[name="slug"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const permissions = Array.from(rbacDraftPerms);
  const res = await adminApi('rbac/roles', {
    method: 'POST',
    body: JSON.stringify({ id: roleId, name, slug, description, permissions }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to save role');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Saved role "${res.data.role.name}" with ${res.data.role.permissionCount} granular permission(s).`);
  await loadRbac(true);
}
window.rbacSaveRole = rbacSaveRole;

async function rbacDeleteRole(roleId) {
  rbacConfirmDelete = null;
  const res = await adminApi('rbac/roles', { method: 'DELETE', body: JSON.stringify({ id: roleId }) });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to delete role');
    renderRbacView();
    return;
  }
  setRbacFlash(true, 'Role deleted.');
  await loadRbac(true);
}
window.rbacDeleteRole = rbacDeleteRole;

async function rbacCreateGroup() {
  const form = document.getElementById('rbac-create-group-form');
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const slug = form.querySelector('[name="slug"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const roleIds = Array.from(form.querySelectorAll('input[name="init_role"]:checked')).map(cb => Number(cb.value));
  const res = await adminApi('rbac/groups', {
    method: 'POST',
    body: JSON.stringify({ name, slug, description, roleIds, memberIds: [] }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to create user group');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Created user group "${res.data.group.name}".`);
  await loadRbac(true);
}
window.rbacCreateGroup = rbacCreateGroup;

async function rbacSaveGroup(groupId) {
  const form = document.getElementById('rbac-group-form-' + groupId);
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const roleIds = Array.from(form.querySelectorAll('input[name="group_role"]:checked')).map(cb => Number(cb.value));
  const memberIds = Array.from(form.querySelectorAll('input[name="group_member"]:checked')).map(cb => cb.value);
  const res = await adminApi('rbac/groups', {
    method: 'POST',
    body: JSON.stringify({ id: groupId, name, description, roleIds, memberIds }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to save user group');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Saved user group "${res.data.group.name}" (${roleIds.length} role(s), ${memberIds.length} member(s)).`);
  await loadRbac(true);
}
window.rbacSaveGroup = rbacSaveGroup;

async function rbacDeleteGroup(groupId) {
  rbacConfirmDelete = null;
  const res = await adminApi('rbac/groups', { method: 'DELETE', body: JSON.stringify({ id: groupId }) });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to delete user group');
    renderRbacView();
    return;
  }
  setRbacFlash(true, 'User group deleted.');
  await loadRbac(true);
}
window.rbacDeleteGroup = rbacDeleteGroup;

async function rbacCreatePermission() {
  const form = document.getElementById('rbac-create-perm-form');
  if (!form) return;
  const key = form.querySelector('[name="key"]').value.trim();
  const label = form.querySelector('[name="label"]').value.trim();
  const category = form.querySelector('[name="category"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const res = await adminApi('rbac/permissions', {
    method: 'POST',
    body: JSON.stringify({ key, label, category, description }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to save permission object');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Saved permission object "${res.data.permission.key}".`);
  await loadRbac(true);
}
window.rbacCreatePermission = rbacCreatePermission;

async function rbacDeletePermission(key) {
  const res = await adminApi('rbac/permissions', { method: 'DELETE', body: JSON.stringify({ key }) });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to remove permission object');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Removed custom permission "${key}".`);
  await loadRbac(true);
}
window.rbacDeletePermission = rbacDeletePermission;

async function rbacInspect() {
  const sel = document.getElementById('inspect-user');
  const chk = document.getElementById('inspect-check');
  const uid = sel ? sel.value : rbacInspectUserId;
  const check = chk ? chk.value.trim() : rbacInspectCheck;
  if (!uid) return;
  rbacInspectUserId = uid;
  rbacInspectCheck = check;
  const qs = 'userId=' + encodeURIComponent(uid) + (check ? '&check=' + encodeURIComponent(check) : '');
  const res = await adminApi('rbac/inspect?' + qs);
  rbacInspectResult = res.data || { ok: false };
  renderRbacView();
}
window.rbacInspect = rbacInspect;

function cssId(id) {
  return String(id).replace(/[^a-zA-Z0-9_-]/g, '_');
}

// --- RFC-4180 CSV PARSER (for live CSV import preview & RPC fallback) ---
function parseCsv(text) {
  const rows = [];
  let row = [], cell = '', inQuotes = false;
  const src = String(text || '').replace(/^\uFEFF/, '');
  for (let i = 0; i < src.length; i++) {
    const ch = src[i];
    if (inQuotes) {
      if (ch === '"' && src[i + 1] === '"') { cell += '"'; i++; }
      else if (ch === '"') { inQuotes = false; }
      else { cell += ch; }
    } else {
      if (ch === '"') { inQuotes = true; }
      else if (ch === ',') { row.push(cell); cell = ''; }
      else if (ch === '\r' && src[i + 1] === '\n') { row.push(cell); rows.push(row); row = []; cell = ''; i++; }
      else if (ch === '\n' || ch === '\r') { row.push(cell); rows.push(row); row = []; cell = ''; }
      else { cell += ch; }
    }
  }
  if (cell !== '' || row.length > 0) {
    row.push(cell);
    if (row.some(c => c.trim() !== '')) rows.push(row);
  }
  if (rows.length === 0) return { headers: [], objects: [], totalRows: 0 };
  const headers = rows[0].map(h => h.trim());
  const objects = rows.slice(1).filter(r => r.some(c => c.trim() !== '')).map(r => {
    const obj = {};
    headers.forEach((h, idx) => { obj[h || ('col_' + idx)] = (r[idx] ?? '').trim(); });
    return obj;
  });
  return { headers, objects, totalRows: objects.length };
}

function renderInputControl(it, p, val, fieldErr) {
  const fid = `f_${cssId(it.id)}_${p.name}`;
  const req = p.required ? '<span class="req">*</span>' : '';
  const help = p.help ? `<div class="help">${esc(p.help)}</div>` : '';
  const errHtml = fieldErr ? `<div class="ferr">${esc(fieldErr)}</div>` : '';

  if (p.input === 'checkbox') {
    const checked = val === true || val === 'true' || val === '1' || val === 1 ? 'checked' : '';
    return `<div class="field inline-check">
      <input type="checkbox" id="${fid}" name="${esc(p.name)}" ${checked}>
      <label for="${fid}">${esc(p.label)}${req}</label>
      ${help}${errHtml}
    </div>`;
  }

  if (p.input === 'select') {
    const opts = (p.options || []).map(o => `<option value="${esc(o.value)}" ${String(val ?? '') === String(o.value) ? 'selected' : ''}>${esc(o.label)}</option>`).join('');
    return `<div class="field">
      <label for="${fid}">${esc(p.label)}${req}</label>
      <select id="${fid}" name="${esc(p.name)}">${!p.required ? '<option value="">-- Any --</option>' : ''}${opts}</select>
      ${help}${errHtml}
    </div>`;
  }

  if (p.input === 'textarea' || p.input === 'json') {
    const textVal = typeof val === 'object' && val !== null ? JSON.stringify(val, null, 2) : String(val ?? '');
    const ph = p.placeholder || (p.input === 'json' ? '[]' : '');
    return `<div class="field full">
      <label for="${fid}">${esc(p.label)}${req} ${p.input === 'json' ? '<span class="badge b-attr">JSON</span>' : ''}</label>
      <textarea id="${fid}" name="${esc(p.name)}" rows="${p.rows || 3}" placeholder="${esc(ph)}">${esc(textVal)}</textarea>
      ${help}${errHtml}
    </div>`;
  }

  if (p.input === 'file') {
    return `<div class="field">
      <label for="${fid}">${esc(p.label)}${req}</label>
      <input type="file" id="${fid}" name="${esc(p.name)}">
      ${help}${errHtml}
    </div>`;
  }

  const extra = [
    p.min !== null && p.min !== undefined ? `min="${esc(p.min)}"` : '',
    p.max !== null && p.max !== undefined ? `max="${esc(p.max)}"` : '',
    p.step !== null && p.step !== undefined ? `step="${esc(p.step)}"` : '',
    p.placeholder ? `placeholder="${esc(p.placeholder)}"` : '',
    p.required ? 'required' : '',
  ].filter(Boolean).join(' ');

  return `<div class="field">
    <label for="${fid}">${esc(p.label)}${req}</label>
    <input type="${esc(p.input)}" id="${fid}" name="${esc(p.name)}" value="${esc(val ?? '')}" ${extra}>
    ${help}${errHtml}
  </div>`;
}

function readFormValues(it) {
  const vals = {};
  const files = {};
  const st = stOf(it.id);

  for (const p of (it.params || [])) {
    if (it.type === 'import' && p.input === 'file') {
      if (st.csvMode === 'paste') {
        if (!st.csvText.trim()) throw new Error('Paste CSV content before importing.');
        files[p.name] = new File([st.csvText], 'import.csv', { type: 'text/csv' });
      } else if (st.csvFile) {
        files[p.name] = st.csvFile;
      } else {
        const el = document.getElementById(`csvf_${cssId(it.id)}`);
        if (el && el.files && el.files[0]) files[p.name] = el.files[0];
        else if (p.required) throw new Error('Select a .csv file or switch to Paste CSV.');
      }
      continue;
    }
    if (it.type === 'import' && !it.hasUpload && (p.perlType === 'array' || p.name === 'rows' || p.name === 'csv')) {
      const text = st.csvText || '';
      if (!text.trim()) throw new Error('Select a .csv file or paste CSV content first.');
      vals[p.name] = p.perlType === 'array' ? parseCsv(text).objects : text;
      continue;
    }

    const el = document.getElementById(`f_${cssId(it.id)}_${p.name}`);
    if (!el) {
      if (p.default !== null && p.default !== undefined) vals[p.name] = p.default;
      continue;
    }
    if (p.input === 'file') {
      if (el.files && el.files[0]) files[p.name] = el.files[0];
      continue;
    }
    if (p.input === 'checkbox') {
      vals[p.name] = !!el.checked;
      continue;
    }
    const raw = el.value;
    if (raw === '' && !p.required) {
      if (p.nullable) vals[p.name] = null;
      else if (p.default !== null && p.default !== undefined) vals[p.name] = p.default;
      continue;
    }
    if (p.perlType === 'int') {
      vals[p.name] = raw === '' ? 0 : parseInt(raw, 10);
    } else if (p.perlType === 'float') {
      vals[p.name] = raw === '' ? 0 : parseFloat(raw);
    } else if (p.input === 'json' || p.perlType === 'array' || p.perlType === 'hash') {
      vals[p.name] = raw.trim() === '' ? [] : JSON.parse(raw);
    } else {
      vals[p.name] = raw;
    }
  }
  return { vals, files };
}

function renderImportControls(it, st, curVals) {
  const cid = cssId(it.id);
  const extraParams = (it.params || []).filter(p => !(p.input === 'file' || (!it.hasUpload && (p.perlType === 'array' || p.name === 'rows' || p.name === 'csv'))));
  const templateBtn = (it.columns && it.columns.length)
    ? `<button type="button" class="btn sec sm" onclick="downloadCsvTemplate(${jsArg(it.id)})">${svgIcon('download', 12)}<span>Download Template CSV</span></button>`
    : '';
  const prev = st.csvPreview;
  let previewHtml = '';
  if (prev && prev.headers.length > 0) {
    const sample = prev.objects.slice(0, 5);
    previewHtml = `<div class="csv-preview">
      <div class="csv-preview-head">
        <span>Preview${st.csvFileName ? ': ' + esc(st.csvFileName) : ''}</span>
        <span class="badge b-get">${prev.totalRows} row${prev.totalRows === 1 ? '' : 's'} · ${prev.headers.length} col${prev.headers.length === 1 ? '' : 's'}</span>
      </div>
      <div class="tbl-wrap"><table>
        <thead><tr>${prev.headers.map(h => `<th>${esc(h)}</th>`).join('')}</tr></thead>
        <tbody>${sample.map(r => `<tr>${prev.headers.map(h => `<td>${esc(r[h] ?? '')}</td>`).join('')}</tr>`).join('') || `<tr><td colspan="${prev.headers.length}" class="muted">Header row only (0 data rows).</td></tr>`}</tbody>
      </table></div>
      ${prev.totalRows > 5 ? `<div style="padding:6px 12px;font-size:11px" class="muted">Showing first 5 of ${prev.totalRows} rows.</div>` : ''}
    </div>`;
  }

  const modeTabs = `<div class="row" style="justify-content:space-between;margin-bottom:10px">
    <div class="row" style="gap:6px">
      <button type="button" class="btn sm ${st.csvMode === 'file' ? '' : 'sec'}" onclick="setCsvMode(${jsArg(it.id)}, 'file')">${svgIcon('upload', 12)}<span>Upload .csv File</span></button>
      <button type="button" class="btn sm ${st.csvMode === 'paste' ? '' : 'sec'}" onclick="setCsvMode(${jsArg(it.id)}, 'paste')">${svgIcon('spreadsheet', 12)}<span>Paste CSV</span></button>
    </div>
    ${templateBtn}
  </div>`;

  const inputArea = st.csvMode === 'paste'
    ? `<div class="field full" style="margin-bottom:12px">
        <label for="csvt_${cid}">CSV Content${it.columns && it.columns.length ? ` <span class="muted" style="font-weight:400">(Columns: <code>${esc(it.columns.join(','))}</code>)</span>` : ''}</label>
        <textarea id="csvt_${cid}" name="csv_text" rows="5" placeholder="${esc((it.columns && it.columns.length ? it.columns.join(',') + '\n' : 'name,email\n'))}" oninput="onCsvPaste(${jsArg(it.id)}, this.value)">${esc(st.csvText || '')}</textarea>
      </div>`
    : `<div class="csv-drop" id="csvd_${cid}" onclick="document.getElementById(${jsArg('csvf_' + cid)}).click()" ondragover="event.preventDefault();this.classList.add('dragover')" ondragleave="this.classList.remove('dragover')" ondrop="onCsvDrop(event, ${jsArg(it.id)})">
        <input type="file" id="csvf_${cid}" name="csv_file" accept=".csv,text/csv,text/plain" style="display:none" onchange="onCsvFilePick(${jsArg(it.id)}, this.files)">
        <div class="csv-drop-title">${svgIcon('upload', 16)}<span>${st.csvFileName ? esc(st.csvFileName) : 'Drop a .csv file here or click to browse'}</span></div>
        <div class="csv-drop-sub">${it.columns && it.columns.length ? 'Expected columns: ' + esc(it.columns.join(', ')) : 'UTF-8 CSV with header row'}</div>
      </div>`;

  const btnCls = it.danger ? 'btn danger' : 'btn';
  return `<form novalidate class="pad" style="border-bottom:${st.result !== undefined || st.error ? '1px solid var(--border)' : 'none'}" onsubmit="event.preventDefault(); requestExecute(${jsArg(it.id)})">
    ${modeTabs}
    ${inputArea}
    ${previewHtml}
    ${extraParams.length > 0 ? `<div class="form-grid">${extraParams.map(p => renderInputControl(it, p, curVals[p.name], st.fieldErrors[p.name])).join('')}</div>` : ''}
    <div class="row">
      <button type="submit" class="${btnCls}" ${st.loading ? 'disabled' : ''}>${svgIcon('upload', 13)}<span>${st.loading ? 'Importing...' : esc(it.submitLabel)}</span></button>
      ${it.source ? `<span class="muted" style="font-size:11px">Source: <code>${esc(it.source)}</code></span>` : ''}
    </div>
    ${st.confirmPending ? `<div class="confirm-bar">
      <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>${esc(it.confirm || 'Confirm executing ' + it.title + '?')}</span></span>
      <div class="row">
        <button type="button" class="btn danger sm" onclick="confirmExecute(${jsArg(it.id)})">Confirm &amp; Run</button>
        <button type="button" class="btn sec sm" onclick="cancelConfirm(${jsArg(it.id)})">Cancel</button>
      </div>
    </div>` : ''}
  </form>`;
}

function setCsvMode(id, mode) {
  const it = (schema.items || []).find(x => x.id === id);
  stOf(id).csvMode = mode;
  if (it) renderItemCard(it);
}
window.setCsvMode = setCsvMode;

function loadCsvFile(id, file) {
  if (!file) return;
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  st.csvFile = file;
  st.csvFileName = file.name;
  const reader = new FileReader();
  reader.onload = () => {
    st.csvText = String(reader.result || '');
    st.csvPreview = parseCsv(st.csvText);
    if (it) renderItemCard(it);
  };
  reader.readAsText(file);
}

function onCsvFilePick(id, files) {
  if (files && files[0]) loadCsvFile(id, files[0]);
}
window.onCsvFilePick = onCsvFilePick;

function onCsvDrop(event, id) {
  event.preventDefault();
  event.currentTarget.classList.remove('dragover');
  if (event.dataTransfer && event.dataTransfer.files && event.dataTransfer.files[0]) {
    loadCsvFile(id, event.dataTransfer.files[0]);
  }
}
window.onCsvDrop = onCsvDrop;

function onCsvPaste(id, text) {
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  st.csvText = text;
  st.csvFile = null;
  st.csvFileName = '';
  st.csvPreview = text.trim() ? parseCsv(text) : null;
  if (it) {
    renderItemCard(it);
    const el = document.getElementById(`csvt_${cssId(id)}`);
    if (el) { el.focus(); el.setSelectionRange(text.length, text.length); }
  }
}
window.onCsvPaste = onCsvPaste;

function downloadCsvTemplate(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it || !it.columns || !it.columns.length) return;
  const content = it.columns.join(',') + '\n';
  const blob = new Blob([content], { type: 'text/csv;charset=utf-8' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = it.title.toLowerCase().replace(/[^a-z0-9]+/g, '-') + '-template.csv';
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}
window.downloadCsvTemplate = downloadCsvTemplate;

function renderItemCard(it) {
  const wrap = document.getElementById(`card-wrap-${cssId(it.id)}`);
  if (!wrap) return;
  const st = stOf(it.id);
  const focused = activeSub === 'item:' + it.id;
  const isReadType = ['table', 'stats', 'log', 'detail', 'chart'].includes(it.type);

  const curVals = {};
  for (const p of (it.params || [])) {
    const el = document.getElementById(`f_${cssId(it.id)}_${p.name}`);
    if (el) {
      curVals[p.name] = p.input === 'checkbox' ? el.checked : el.value;
    } else {
      curVals[p.name] = p.default;
    }
  }

  const latency = st.durationMs !== null ? `<span class="badge ${st.ok ? 'b-get' : 'b-err'}">HTTP ${st.status} · ${st.durationMs} ms</span>` : '';
  const focusBtn = !focused
    ? `<button class="btn sec sm" onclick="switchTab(${jsArg(it.groupSlug)}, ${jsArg('item:' + it.id)})">Focus</button>`
    : '';
  const rawBtn = st.result !== undefined
    ? `<button class="btn sec sm" onclick="toggleRaw(${jsArg(it.id)})">${st.rawOpen ? 'View Rendered' : 'Raw JSON'}</button>`
    : '';
  const reloadBtn = isReadType
    ? `<button class="btn sec sm" onclick="executeItem(${jsArg(it.id)}, true)" ${st.loading ? 'disabled' : ''}>${svgIcon('refresh', 12)}<span>${st.loading ? 'Loading...' : 'Refresh'}</span></button>`
    : '';

  let controlsHtml = '';
  if (it.type === 'import') {
    controlsHtml = renderImportControls(it, st, curVals);
  } else if (isReadType && (it.params || []).length > 0) {
    controlsHtml = `<form novalidate class="filter-bar" onsubmit="event.preventDefault(); executeItem(${jsArg(it.id)}, true)">
      ${it.params.map(p => renderInputControl(it, p, curVals[p.name], st.fieldErrors[p.name])).join('')}
      <button type="submit" class="btn" ${st.loading ? 'disabled' : ''}>${st.loading ? 'Running...' : esc(it.submitLabel)}</button>
    </form>`;
  } else if (!isReadType) {
    const btnCls = it.danger ? 'btn danger' : 'btn';
    controlsHtml = `<form novalidate class="pad" style="border-bottom:${st.result !== undefined || st.error ? '1px solid var(--border)' : 'none'}" onsubmit="event.preventDefault(); requestExecute(${jsArg(it.id)})">
      ${(it.params || []).length > 0 ? `<div class="form-grid">${it.params.map(p => renderInputControl(it, p, curVals[p.name], st.fieldErrors[p.name])).join('')}</div>` : ''}
      <div class="row">
        <button type="submit" class="${btnCls}" ${st.loading ? 'disabled' : ''}>${st.loading ? 'Running...' : esc(it.submitLabel)}</button>
        ${it.source ? `<span class="muted" style="font-size:11px">Source: <code>${esc(it.source)}</code></span>` : ''}
      </div>
      ${st.confirmPending ? `<div class="confirm-bar">
        <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>${esc(it.confirm || 'Confirm executing ' + it.title + '?')}</span></span>
        <div class="row">
          <button type="button" class="btn danger sm" onclick="confirmExecute(${jsArg(it.id)})">Confirm &amp; Run</button>
          <button type="button" class="btn sec sm" onclick="cancelConfirm(${jsArg(it.id)})">Cancel</button>
        </div>
      </div>` : ''}
    </form>`;
  }

  let bodyHtml = '';
  if (st.loading && st.result === undefined) {
    bodyHtml = `<div class="pad muted">Loading ${esc(it.title)}...</div>`;
  } else if (st.error) {
    bodyHtml = `<div class="pad"><div class="status-banner err"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>${esc(st.error)}</span></span>${st.status ? `<code>HTTP ${st.status}</code>` : ''}</div></div>`;
  } else if (st.result !== undefined) {
    if (st.rawOpen) {
      bodyHtml = `<div class="pad"><pre>${esc(JSON.stringify(st.result, null, 2))}</pre></div>`;
    } else {
      bodyHtml = renderTypedResult(it, st);
    }
  } else if (isReadType && !it.autoLoad) {
    bodyHtml = `<div class="pad muted">Fill the parameters above and click <strong>${esc(it.submitLabel)}</strong>.</div>`;
  }

  wrap.innerHTML = `<div class="card ${it.danger ? 'danger-card' : ''}">
    <div class="card-head">
      <div class="card-title">
        ${itemIcon(it, 15)}
        <span>${esc(it.title)}</span>
        <span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span>
        ${transportBadge(it)}
        ${it.ability ? `<span class="badge b-warn">auth: ${esc(it.ability)}</span>` : ''}
      </div>
      <div class="row">${latency}${rawBtn}${reloadBtn}${focusBtn}</div>
    </div>
    ${it.description ? `<div class="card-desc">${esc(it.description)}</div>` : ''}
    ${controlsHtml}
    ${bodyHtml}
  </div>`;
}

function requestExecute(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  const st = stOf(id);
  if (it.confirm && !st.confirmPending) {
    st.confirmPending = true;
    renderItemCard(it);
    return;
  }
  st.confirmPending = false;
  executeItem(id, true);
}
window.requestExecute = requestExecute;

function confirmExecute(id) {
  const st = stOf(id);
  st.confirmPending = false;
  executeItem(id, true);
}
window.confirmExecute = confirmExecute;

function cancelConfirm(id) {
  const it = (schema.items || []).find(x => x.id === id);
  stOf(id).confirmPending = false;
  if (it) renderItemCard(it);
}
window.cancelConfirm = cancelConfirm;

function toggleRaw(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  stOf(id).rawOpen = !stOf(id).rawOpen;
  renderItemCard(it);
}
window.toggleRaw = toggleRaw;

async function executeItem(id, userTriggered) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  const st = stOf(id);

  let vals = {}, files = {};
  try {
    ({ vals, files } = readFormValues(it));
  } catch (e) {
    st.error = 'Invalid input: ' + e.message;
    st.ok = false;
    renderItemCard(it);
    return;
  }

  st.loading = true;
  st.error = null;
  st.fieldErrors = {};
  renderItemCard(it);

  const t0 = performance.now();
  try {
    let status = 200, ok = true, payload = null;
    if (it.kind === 'endpoint') {
      let url = it.path;
      const usedPath = new Set();
      for (const ph of (it.placeholders || [])) {
        usedPath.add(ph);
        const enc = encodeURIComponent(vals[ph] ?? '');
        url = url.replace('{' + ph + '}', enc).replace(new RegExp(':' + ph + '(?=\\b|/|$)'), enc);
      }
      const rest = {};
      for (const [k, v] of Object.entries(vals)) {
        if (!usedPath.has(k)) rest[k] = v;
      }
      const fetchOpts = { method: it.method, headers: {} };
      if (it.method === 'GET' || it.method === 'DELETE') {
        const qs = new URLSearchParams();
        for (const [k, v] of Object.entries(rest)) {
          if (v !== null && v !== undefined && v !== '') qs.set(k, String(v));
        }
        const qstr = qs.toString();
        if (qstr) url += (url.includes('?') ? '&' : '?') + qstr;
      } else if (it.hasUpload || Object.keys(files).length > 0) {
        const fd = new FormData();
        for (const [k, v] of Object.entries(rest)) {
          if (v !== null && v !== undefined) {
            fd.append(k, typeof v === 'boolean' ? (v ? '1' : '0') : (typeof v === 'object' ? JSON.stringify(v) : String(v)));
          }
        }
        for (const [k, f] of Object.entries(files)) fd.append(k, f);
        fetchOpts.body = fd;
      } else {
        fetchOpts.headers['Content-Type'] = 'application/json';
        fetchOpts.body = JSON.stringify(rest);
      }
      const res = await fetch(url, fetchOpts);
      status = res.status;
      ok = res.ok;
      const text = await res.text();
      try { payload = text ? JSON.parse(text) : null; } catch { payload = text; }
    } else if (it.kind === 'rpc') {
      const orderedArgs = (it.params || []).map(p => vals[p.name]);
      const res = await fetch(schema.rpcPath || '/_lyn/rpc', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Lyn-Rpc': '1' },
        body: JSON.stringify({ fn: it.fn, args: orderedArgs }),
      });
      status = res.status;
      const data = await res.json();
      ok = res.ok && data.ok !== false;
      payload = ok ? data.result : data;
    } else {
      const res = await adminApi('invoke', {
        method: 'POST',
        body: JSON.stringify({ id: it.id, args: vals }),
      });
      status = res.status;
      ok = res.ok && res.data && res.data.ok !== false;
      payload = ok ? res.data.result : res.data;
    }

    st.durationMs = Number((performance.now() - t0).toFixed(1));
    st.status = status;
    st.ok = ok;
    if (!ok) {
      st.error = (payload && typeof payload === 'object' && payload.error) ? payload.error : `Request failed (HTTP ${status})`;
      const errs = (payload && payload.errors) || (payload && payload.data && payload.data.errors) || {};
      const flat = {};
      for (const [k, v] of Object.entries(errs)) flat[k] = Array.isArray(v) ? v[0] : String(v);
      st.fieldErrors = flat;
      st.result = payload;
    } else {
      st.error = null;
      st.result = payload;
      st.page = 1;
      if (userTriggered && ['form', 'action', 'import'].includes(it.type) && activeTab === it.groupSlug && !activeSub) {
        const siblings = (schema.items || []).filter(x => x.groupSlug === it.groupSlug && x.id !== it.id && x.autoLoad);
        for (const sib of siblings) {
          executeItem(sib.id, false);
        }
      }
    }
  } catch (e) {
    st.durationMs = Number((performance.now() - t0).toFixed(1));
    st.ok = false;
    st.status = 0;
    st.error = e.message;
  } finally {
    st.loading = false;
    renderItemCard(it);
  }
}
window.executeItem = executeItem;

// --- TYPED RESULT RENDERERS ---
function extractRows(data) {
  if (Array.isArray(data)) return data;
  if (data && typeof data === 'object') {
    for (const key of ['items', 'data', 'rows', 'records', 'entries', 'logs', 'events', 'users', 'tasks', 'results']) {
      if (Array.isArray(data[key])) return data[key];
    }
    for (const v of Object.values(data)) {
      if (Array.isArray(v)) return v;
    }
  }
  return null;
}

function formatCell(val) {
  if (val === null || val === undefined) return '<span class="muted">--</span>';
  if (typeof val === 'boolean') return `<span class="badge ${val ? 'b-get' : 'b-err'}">${val ? 'true' : 'false'}</span>`;
  if (typeof val === 'number') return `<code>${esc(val)}</code>`;
  if (typeof val === 'object') {
    const s = JSON.stringify(val);
    return `<code title="${esc(s)}">${esc(s.length > 72 ? s.slice(0, 72) + '...' : s)}</code>`;
  }
  const str = String(val);
  const low = str.toLowerCase();
  if (['active', 'completed', 'ok', 'done', 'open', 'enabled', 'pass', 'admin', 'approved'].includes(low)) {
    return `<span class="badge b-get">${esc(str)}</span>`;
  }
  if (['failed', 'error', 'deleted', 'blocked', 'suspended', 'rejected', 'critical', 'high'].includes(low)) {
    return `<span class="badge b-err">${esc(str)}</span>`;
  }
  if (['pending', 'warning', 'warn', 'medium', 'lead', 'delayed', 'in progress', 'draft', 'doing'].includes(low)) {
    return `<span class="badge b-warn">${esc(str)}</span>`;
  }
  return esc(str);
}

function renderStats(it, data) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    return `<div class="pad"><pre>${esc(JSON.stringify(data, null, 2))}</pre></div>`;
  }
  const scalars = [];
  const nestedArrays = [];
  for (const [k, v] of Object.entries(data)) {
    if (v === null || typeof v !== 'object') {
      scalars.push([k, v]);
    } else if (Array.isArray(v) && v.length > 0 && typeof v[0] === 'object') {
      nestedArrays.push([k, v]);
    }
  }
  let html = `<div class="pad"><div class="grid" style="margin-bottom:${nestedArrays.length ? '16px' : '0'}">${scalars.map(([k, v]) => {
    const valStr = typeof v === 'boolean' ? (v ? 'Yes' : 'No') : String(v ?? '--');
    const col = typeof v === 'boolean' ? (v ? 'color:var(--ok)' : 'color:var(--err)') : '';
    return `<div class="stat"><div class="label">${esc(humanize(k))}</div><div class="val" style="${col}">${esc(valStr)}</div></div>`;
  }).join('')}</div>`;
  for (const [k, rows] of nestedArrays) {
    const cols = Object.keys(rows[0]);
    html += `<div class="card" style="margin-bottom:12px"><div class="card-head"><span>${esc(humanize(k))}</span><span>${rows.length}</span></div>
      <div class="tbl-wrap"><table><thead><tr>${cols.map(c => `<th>${esc(humanize(c))}</th>`).join('')}</tr></thead>
      <tbody>${rows.map(r => `<tr>${cols.map(c => `<td>${formatCell(r[c])}</td>`).join('')}</tr>`).join('')}</tbody></table></div></div>`;
  }
  return html + '</div>';
}

function jumpToGroupImport(groupSlug) {
  const imp = (schema.items || []).find(x => x.groupSlug === groupSlug && x.type === 'import');
  if (!imp) return;
  const el = document.getElementById(`card-wrap-${cssId(imp.id)}`);
  if (el && !activeSub) {
    el.scrollIntoView({ behavior: 'smooth', block: 'start' });
  } else {
    openItem(imp.id);
  }
}
window.jumpToGroupImport = jumpToGroupImport;

function renderTable(it, st, isLog = false) {
  const rows = extractRows(st.result);
  if (!rows) {
    return renderDetail(st.result);
  }
  if (rows.length === 0) {
    return `<div class="pad muted">No records returned (0 rows).</div>`;
  }
  const sample = typeof rows[0] === 'object' && rows[0] !== null ? rows[0] : null;
  if (!sample) {
    return `<div class="tbl-wrap"><table><thead><tr><th>#</th><th>Value</th></tr></thead><tbody>${rows.map((v, i) => `<tr><td>${i + 1}</td><td>${formatCell(v)}</td></tr>`).join('')}</tbody></table></div>`;
  }

  const allCols = Object.keys(sample);
  const cols = (it.columns && it.columns.length)
    ? it.columns.filter(c => allCols.includes(c)).concat(allCols.filter(c => !it.columns.includes(c)))
    : allCols;

  const q = (st.search || '').trim().toLowerCase();
  let filtered = q ? rows.filter(r => cols.some(c => String(r[c] ?? '').toLowerCase().includes(q))) : rows.slice();

  if (st.sortCol) {
    const sc = st.sortCol;
    const dir = st.sortDir === 'desc' ? -1 : 1;
    filtered.sort((a, b) => {
      const av = a[sc], bv = b[sc];
      if (av === bv) return 0;
      if (av === null || av === undefined) return 1;
      if (bv === null || bv === undefined) return -1;
      if (typeof av === 'number' && typeof bv === 'number') return (av - bv) * dir;
      return String(av).localeCompare(String(bv)) * dir;
    });
  }

  const perPage = st.perPage || 25;
  const totalPages = Math.max(1, Math.ceil(filtered.length / perPage));
  const page = Math.min(Math.max(1, st.page || 1), totalPages);
  st.page = page;
  const slice = filtered.slice((page - 1) * perPage, page * perPage);
  const sid = `tbls_${cssId(it.id)}`;
  const hasGroupImport = !isLog && (schema.items || []).some(x => x.groupSlug === it.groupSlug && x.type === 'import');

  return `
    <div class="tbl-tools">
      <div class="row">
        <label for="${sid}" class="muted" style="font-size:12px">${isLog ? 'Filter log' : 'Filter'}</label>
        <input id="${sid}" name="${sid}" value="${esc(st.search || '')}" placeholder="Search ${rows.length} row(s)..." style="width:220px" oninput="tableSearch(${jsArg(it.id)}, this.value)">
        <span class="muted" style="font-size:12px">${filtered.length} of ${rows.length}</span>
      </div>
      <div class="row" style="gap:6px">
        ${hasGroupImport ? `<button class="btn sec sm" onclick="jumpToGroupImport(${jsArg(it.groupSlug)})">${svgIcon('upload', 12)}<span>Import CSV</span></button>` : ''}
        <button class="btn sec sm" onclick="exportCsv(${jsArg(it.id)})">${svgIcon('download', 12)}<span>Export CSV</span></button>
      </div>
    </div>
    <div class="tbl-wrap">
      <table>
        <thead><tr>${cols.map(c => {
          const arrow = st.sortCol === c ? svgIcon(st.sortDir === 'asc' ? 'chevron-up' : 'chevron-down', 12) : '';
          return `<th class="sortable" onclick="tableSort(${jsArg(it.id)}, ${jsArg(c)})"><span>${esc(humanize(c))}</span> ${arrow}</th>`;
        }).join('')}</tr></thead>
        <tbody>${slice.map(r => `<tr>${cols.map(c => `<td>${formatCell(r[c])}</td>`).join('')}</tr>`).join('')}</tbody>
      </table>
    </div>
    ${totalPages > 1 ? `<div class="pager">
      <span>Page ${page} of ${totalPages}</span>
      <div class="row">
        <button class="btn sec sm" ${page <= 1 ? 'disabled' : ''} onclick="tablePage(${jsArg(it.id)}, ${page - 1})">${svgIcon('arrow-left', 12)}<span>Prev</span></button>
        <button class="btn sec sm" ${page >= totalPages ? 'disabled' : ''} onclick="tablePage(${jsArg(it.id)}, ${page + 1})"><span>Next</span>${svgIcon('arrow-right', 12)}</button>
      </div>
    </div>` : ''}`;
}

function tableSearch(id, val) {
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  st.search = val;
  st.page = 1;
  if (it) {
    renderItemCard(it);
    const el = document.getElementById(`tbls_${cssId(id)}`);
    if (el) { el.focus(); el.setSelectionRange(val.length, val.length); }
  }
}
window.tableSearch = tableSearch;

function tableSort(id, col) {
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  if (st.sortCol === col) st.sortDir = st.sortDir === 'asc' ? 'desc' : 'asc';
  else { st.sortCol = col; st.sortDir = 'asc'; }
  if (it) renderItemCard(it);
}
window.tableSort = tableSort;

function tablePage(id, page) {
  const it = (schema.items || []).find(x => x.id === id);
  stOf(id).page = page;
  if (it) renderItemCard(it);
}
window.tablePage = tablePage;

function exportCsv(id) {
  const it = (schema.items || []).find(x => x.id === id);
  const rows = extractRows(stOf(id).result);
  if (!rows || !rows.length || typeof rows[0] !== 'object') return;
  const cols = Object.keys(rows[0]);
  // Spreadsheets run a cell that starts with = + - @ (or a tab or CR before one) as a formula, quoted or not. A
  // leading ' makes it text; plain numbers keep their sign.
  const escCsv = v => {
    let s = String(v ?? '');
    if (/^[=+\-@\t\r\n]/.test(s) && !/^[+-]?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/.test(s)) s = "'" + s;
    return '"' + s.replace(/"/g, '""') + '"';
  };
  const lines = [cols.map(escCsv).join(','), ...rows.map(r => cols.map(c => escCsv(typeof r[c] === 'object' && r[c] !== null ? JSON.stringify(r[c]) : r[c])).join(','))];
  const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = (it ? it.title.toLowerCase().replace(/[^a-z0-9]+/g, '-') : 'export') + '.csv';
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}
window.exportCsv = exportCsv;

function renderChart(data) {
  let series = [];
  const rows = extractRows(data);
  if (rows && rows.length && typeof rows[0] === 'object') {
    const keys = Object.keys(rows[0]);
    const labelKey = keys.find(k => ['label', 'name', 'title', 'category', 'status', 'column', 'role', 'key'].includes(k.toLowerCase())) || keys[0];
    const valKey = keys.find(k => ['value', 'count', 'total', 'amount', 'points', 'score', 'pct'].includes(k.toLowerCase())) || keys.find(k => typeof rows[0][k] === 'number');
    if (valKey) {
      series = rows.map(r => ({ label: String(r[labelKey] ?? ''), value: Number(r[valKey] ?? 0), color: r.color || null }));
    }
  } else if (data && typeof data === 'object' && !Array.isArray(data)) {
    for (const [k, v] of Object.entries(data)) {
      if (typeof v === 'number') series.push({ label: humanize(k), value: v, color: null });
    }
  }
  if (!series.length) return renderDetail(data);
  const max = Math.max(1, ...series.map(s => Math.abs(s.value)));
  const total = series.reduce((a, s) => a + Math.max(0, s.value), 0);
  return `<div class="pad"><div class="bar-chart">${series.map(s => {
    const pct = Math.max(0, Math.min(100, (Math.abs(s.value) / max) * 100));
    const share = total > 0 ? ` (${Math.round((Math.max(0, s.value) / total) * 100)}%)` : '';
    const bg = s.color ? `background:${esc(s.color)}` : '';
    return `<div class="bar-row">
      <div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.label)}">${esc(s.label)}</div>
      <div class="bar-track"><div class="bar-fill" style="width:${pct}%;${bg}"></div></div>
      <div class="bar-val">${esc(s.value)}${share}</div>
    </div>`;
  }).join('')}</div></div>`;
}

function renderDetail(data) {
  if (data === null || data === undefined || typeof data !== 'object') {
    return `<div class="pad"><pre>${esc(String(data ?? 'null'))}</pre></div>`;
  }
  if (Array.isArray(data)) {
    return `<div class="pad"><pre>${esc(JSON.stringify(data, null, 2))}</pre></div>`;
  }
  const entries = Object.entries(data);
  if (!entries.length) return `<div class="pad muted">Empty object ({})</div>`;
  return `<div class="tbl-wrap"><table><tbody>${entries.map(([k, v]) => {
    const valHtml = (v !== null && typeof v === 'object')
      ? `<pre style="max-height:180px">${esc(JSON.stringify(v, null, 2))}</pre>`
      : formatCell(v);
    return `<tr><th style="width:220px">${esc(humanize(k))}</th><td>${valHtml}</td></tr>`;
  }).join('')}</tbody></table></div>`;
}

function renderTypedResult(it, st) {
  if (it.type === 'stats') return renderStats(it, st.result);
  if (it.type === 'table') return renderTable(it, st, false);
  if (it.type === 'log') return renderTable(it, st, true);
  if (it.type === 'chart') return renderChart(st.result);
  if (it.type === 'detail') return renderDetail(st.result);
  if (it.type === 'import') {
    const banner = `<div class="status-banner ok"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('check', 14)}<span>${esc(it.title)} completed</span></span><code>HTTP ${st.status} · ${st.durationMs} ms</code></div>`;
    return `<div class="pad" style="padding-bottom:0">${banner}</div>${renderStats(it, st.result)}`;
  }

  const banner = `<div class="status-banner ok"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('check', 14)}<span>${esc(it.title)} succeeded</span></span><code>HTTP ${st.status} · ${st.durationMs} ms</code></div>`;
  const rows = extractRows(st.result);
  const inner = rows ? renderTable(it, st, false)
    : (st.result !== null && typeof st.result === 'object' ? renderDetail(st.result) : `<pre>${esc(JSON.stringify(st.result, null, 2))}</pre>`);
  return `<div class="pad">${banner}</div>${inner}`;
}

async function boot(readHash = true) {
  const res = await adminApi('schema');
  if (!res.ok || !res.data || res.data.ok === false) {
    document.getElementById('admin-main').innerHTML = `<div class="card danger-card"><div class="pad" style="color:var(--err-text)">Failed to load Admin schema: ${esc((res.data && res.data.error) || ('HTTP ' + res.status))}</div></div>`;
    return;
  }
  schema = res.data;
  if (readHash && location.hash.length > 1) {
    const parts = location.hash.slice(1).split('/');
    const tab = decodeURIComponent(parts[0] || 'overview');
    const sub = parts[1] ? decodeURIComponent(parts.slice(1).join('/')) : null;
    if (tab === 'overview' || tab === 'rbac' || tab === 'docs' || (schema.groups || []).some(g => g.slug === tab)) {
      activeTab = tab;
      activeSub = sub;
    }
  }
  renderTopTabs();
  renderCurrentView();
}

boot(true);
</script>
</body>
</html>
ADMIN_HTML

    $html =~ s/__BASE_JSON__/$base_json/g;
    $html =~ s/__ADMIN_TITLE__/$title_esc/g;
    $html =~ s/__ADMIN_PREFIX__/$prefix_esc/g;
    return $html;
}

sub _render_login_html ($self, $req = undef, $raw_peer = undef) {
    my $base_json  = _json_for_html($self->{prefix});
    my $title_esc  = _html_esc($self->{title});
    my $prefix_esc = _html_esc($self->{prefix});
    my $studio_url = ref($self->{studio_url}) eq 'CODE' ? $self->{studio_url}->() : $self->{studio_url};
    my $ext_svg    = '<svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>';
    my $studio_link = (defined($studio_url) && length($studio_url))
        ? '<a class="pill" href="' . _html_esc($studio_url) . '"><span>Studio</span>' . $ext_svg . '</a>'
        : '';

    my $dev_accounts = defined($req) ? $self->_dev_admin_accounts($req, $raw_peer) : [];
    my $dev_picker_html = '';
    if (@$dev_accounts) {
        my $shield_svg = '<svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>';
        my $rows = '';
        for my $acc (@$dev_accounts) {
            my $aid    = _html_esc($acc->{id}    // '');
            my $aname  = _html_esc($acc->{name}  // $acc->{email} // "#$aid");
            my $aemail = _html_esc($acc->{email} // '');
            my $arole  = _html_esc($acc->{role}  // 'admin');
            $rows .= '<button type="button" class="dev-acc" data-dev-id="' . $aid . '">'
                . '<span class="dev-acc-info"><strong>' . $aname . '</strong>'
                . (length($aemail) ? '<span class="dev-acc-mail">' . $aemail . '</span>' : '')
                . '</span>'
                . '<span class="dev-acc-right"><span class="badge-admin">' . $arole . '</span><span class="dev-go">Sign In</span></span>'
                . '</button>';
        }
        $dev_picker_html = '<div class="dev-box">'
            . '<div class="dev-head">' . $shield_svg . '<span>Localhost Dev — Quick Admin Sign-In</span></div>'
            . '<div class="dev-list">' . $rows . '</div>'
            . '</div>';
    }

    my $html = <<'LOGIN_HTML';
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Sign In — __ADMIN_TITLE__</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--panel2:#3a3a3a;--code-bg:#1c1c1c;--border:#444444;--border-hover:#5c6385;--th-bg:rgba(255,255,255,.04);--text:#e6e6e6;--muted:#a6a6a6;--accent:#8892bf;--accent2:#4f5b93;--btn-text:#ffffff;--link:#99a7e0;--err:#f43f5e;--err-text:#fda4af;--tb-bg:#4f5b93;--tb-border:#353d66;--tb-text:#eef0fa;--tb-pill-bg:rgba(0,0,0,.22);--tb-pill-border:rgba(255,255,255,.22);--topbar-h:52px;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--panel2:#e6e8f2;--code-bg:#f7f7f7;--border:#cccccc;--border-hover:#8892bf;--th-bg:#eceef6;--text:#333333;--muted:#666666;--accent:#4f5b93;--accent2:#8892bf;--btn-text:#ffffff;--link:#336699;--err:#cc2244;--err-text:#b91c1c;--tb-bg:#8892bf;--tb-border:#4f5b93;--tb-text:#ffffff;--tb-pill-bg:rgba(53,61,102,.32);--tb-pill-border:rgba(255,255,255,.28);color-scheme:light}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column}
  .ico{display:inline-block;vertical-align:middle;flex-shrink:0}
  .topbar{height:var(--topbar-h);background:var(--tb-bg);border-bottom:4px solid var(--tb-border);display:flex;align-items:center;justify-content:space-between;padding:0 14px;color:var(--tb-text);box-shadow:0 2px 6px rgba(0,0,0,.18)}
  .tb-left,.tb-right{display:flex;align-items:center;gap:8px}
  .tb-brand{display:flex;align-items:center;gap:7px;font-weight:700;font-size:15px;color:#ffffff}
  .php-mark{display:inline-flex;align-items:center;justify-content:center;padding:2px 12px 4px;border-radius:999px;background:#4f5b93;border:2px solid rgba(255,255,255,.8);color:#ffffff;font:italic 800 20px/1.05 ui-sans-serif,system-ui,sans-serif;letter-spacing:-.02em;text-shadow:0 1px 2px rgba(0,0,0,.35)}
  .icon-btn,.pill{height:28px;border-radius:3px;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;gap:5px;background:var(--tb-pill-bg);border:1px solid var(--tb-pill-border);color:#ffffff;text-decoration:none;font-size:12px}
  .icon-btn{width:28px;padding:0}
  .pill{padding:0 10px}
  .icon-btn:hover,.pill:hover{background:rgba(0,0,0,.34)}
  .wrap{flex:1;display:flex;align-items:center;justify-content:center;padding:28px 16px}
  .card{width:100%;max-width:420px;background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--accent);border-radius:3px;box-shadow:0 10px 28px rgba(0,0,0,.22);overflow:hidden}
  .card-head{padding:12px 18px;border-bottom:1px solid var(--border);background:var(--th-bg);display:flex;justify-content:space-between;align-items:center;font-size:12px;font-weight:700;letter-spacing:.05em;text-transform:uppercase;color:var(--muted)}
  .card-head-left{display:inline-flex;align-items:center;gap:6px}
  .pad{padding:20px 22px 22px}
  h1{margin:0 0 6px;font-size:19px;font-weight:600}
  .sub{margin:0 0 18px;font-size:13px;color:var(--muted)}
  .field{display:flex;flex-direction:column;gap:5px;margin-bottom:14px}
  label{font-size:12px;font-weight:600;color:var(--text)}
  .pw-wrap{position:relative;display:flex}
  input{width:100%;background:var(--code-bg);border:1px solid var(--border);color:var(--text);border-radius:3px;padding:9px 11px;font:13px ui-monospace,SFMono-Regular,Menlo,monospace}
  input:focus{outline:none;border-color:var(--accent)}
  .pw-toggle{position:absolute;right:6px;top:50%;transform:translateY(-50%);background:none;border:none;color:var(--muted);cursor:pointer;display:inline-flex;align-items:center;padding:4px 6px}
  .pw-toggle:hover{color:var(--text)}
  .btn{width:100%;background:var(--accent);color:var(--btn-text);border:none;padding:10px 14px;border-radius:3px;font:600 13px/1 "Fira Sans",ui-sans-serif,system-ui;cursor:pointer;margin-top:4px;display:inline-flex;align-items:center;justify-content:center;gap:7px}
  .btn:hover{filter:brightness(1.08)}
  .btn:disabled{opacity:.55;cursor:not-allowed}
  .err{display:none;padding:10px 12px;border-radius:3px;margin-bottom:14px;background:rgba(244,63,94,.14);border:1px solid rgba(244,63,94,.4);color:var(--err-text);font-size:13px}
  .err.show{display:block}
  .foot{margin-top:16px;padding-top:12px;border-top:1px solid var(--border);display:flex;justify-content:space-between;align-items:center;font-size:12px;color:var(--muted)}
  .dev-box{margin-top:16px;padding-top:14px;border-top:1px solid var(--border)}
  .dev-head{display:flex;align-items:center;gap:6px;font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:.05em;color:var(--muted);margin-bottom:8px}
  .dev-list{display:flex;flex-direction:column;gap:6px}
  .dev-acc{width:100%;display:flex;align-items:center;justify-content:space-between;gap:10px;padding:9px 11px;background:var(--code-bg);border:1px solid var(--border);border-radius:3px;color:var(--text);cursor:pointer;text-align:left;font:inherit}
  .dev-acc:hover{border-color:var(--accent);background:var(--panel2)}
  .dev-acc-info{display:flex;flex-direction:column;min-width:0}
  .dev-acc-info strong{font-size:13px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .dev-acc-mail{font:11px ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--muted)}
  .dev-acc-right{display:inline-flex;align-items:center;gap:8px;flex-shrink:0}
  .badge-admin{padding:2px 6px;border-radius:3px;font:600 10px/1 ui-monospace,monospace;background:rgba(16,185,129,.15);color:#6ee7b7;text-transform:uppercase}
  :root[data-theme="light"] .badge-admin{color:#047857}
  .dev-go{font-size:12px;font-weight:600;color:var(--link)}
  a{color:var(--link);text-decoration:none;display:inline-flex;align-items:center;gap:4px}
  a:hover{text-decoration:underline}
</style>
</head>
<body>
<header class="topbar">
  <div class="tb-left">
    <div class="tb-brand"><span class="php-mark">lyn</span> __ADMIN_TITLE__</div>
  </div>
  <div class="tb-right">
    __STUDIO_LINK__
    <button class="icon-btn" id="toggle-theme" title="Switch theme" aria-label="Switch theme"></button>
    <a class="pill" href="/">
      <span>App</span>
      <svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
    </a>
  </div>
</header>
<main class="wrap">
  <div class="card">
    <div class="card-head">
      <span class="card-head-left">
        <svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg>
        <span>Admin Authentication</span>
      </span>
      <span>__ADMIN_PREFIX__</span>
    </div>
    <div class="pad">
      <h1>Sign in to __ADMIN_TITLE__</h1>
      <p class="sub">Enter your administrator credentials to access grouped endpoints and RPC actions.</p>
      <div id="login-error" class="err" role="alert"></div>
      <form id="admin-login-form" autocomplete="on">
        <div class="field">
          <label for="admin-email">Email or Username</label>
          <input id="admin-email" name="email" type="text" autocomplete="username" placeholder="admin@example.com" required autofocus>
        </div>
        <div class="field">
          <label for="admin-password">Password</label>
          <div class="pw-wrap">
            <input id="admin-password" name="password" type="password" autocomplete="current-password" placeholder="Password" required style="padding-right:38px">
            <button type="button" class="pw-toggle" id="pw-toggle" aria-label="Show password"></button>
          </div>
        </div>
        <button type="submit" class="btn" id="login-submit">
          <svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><polyline points="10 17 15 12 10 7"/><line x1="15" y1="12" x2="3" y2="12"/></svg>
          <span id="login-submit-text">Sign In</span>
        </button>
      </form>
      __DEV_PICKER__
      <div class="foot">
        <span>Protected by Lyn Admin</span>
        <a href="/">
          <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/></svg>
          <span>Back to App</span>
        </a>
      </div>
    </div>
  </div>
</main>
<script>
const BASE = __BASE_JSON__;
const SUN_SVG = '<svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>';
const MOON_SVG = '<svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>';
const EYE_SVG = '<svg class="ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/></svg>';
const EYEOFF_SVG = '<svg class="ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19m-6.72-1.07a3 3 0 1 1-4.24-4.24"/><line x1="1" y1="1" x2="23" y2="23"/></svg>';

function syncThemeBtn() {
  const isLight = document.documentElement.dataset.theme === 'light';
  const btn = document.getElementById('toggle-theme');
  btn.innerHTML = isLight ? MOON_SVG : SUN_SVG;
  btn.title = isLight ? 'Switch to dark theme' : 'Switch to light theme';
}
document.getElementById('toggle-theme').onclick = () => {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  try { localStorage.setItem('lyn_studio_theme', next); } catch {}
  syncThemeBtn();
};
syncThemeBtn();

const pwToggle = document.getElementById('pw-toggle');
pwToggle.innerHTML = EYE_SVG;
pwToggle.onclick = () => {
  const pw = document.getElementById('admin-password');
  const show = pw.type === 'password';
  pw.type = show ? 'text' : 'password';
  pwToggle.innerHTML = show ? EYEOFF_SVG : EYE_SVG;
  pwToggle.setAttribute('aria-label', show ? 'Hide password' : 'Show password');
};

document.getElementById('admin-login-form').onsubmit = async (e) => {
  e.preventDefault();
  const errEl = document.getElementById('login-error');
  const submitBtn = document.getElementById('login-submit');
  const submitText = document.getElementById('login-submit-text');
  errEl.classList.remove('show');
  submitBtn.disabled = true;
  submitText.textContent = 'Signing in...';
  try {
    const email = document.getElementById('admin-email').value.trim();
    const password = document.getElementById('admin-password').value;
    const res = await fetch(BASE + '/api/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Lyn-Admin': '1' },
      body: JSON.stringify({ email, password })
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok || data.ok === false) {
      errEl.textContent = data.error || ('Sign-in failed (HTTP ' + res.status + ')');
      errEl.classList.add('show');
      return;
    }
    window.location.href = BASE;
  } catch (err) {
    errEl.textContent = err.message || 'Network error while signing in.';
    errEl.classList.add('show');
  } finally {
    submitBtn.disabled = false;
    submitText.textContent = 'Sign In';
  }
};

document.querySelectorAll('[data-dev-id]').forEach(btn => {
  btn.onclick = async () => {
    const errEl = document.getElementById('login-error');
    errEl.classList.remove('show');
    btn.disabled = true;
    try {
      const res = await fetch(BASE + '/api/dev-login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Lyn-Admin': '1' },
        body: JSON.stringify({ id: btn.dataset.devId })
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || data.ok === false) {
        errEl.textContent = data.error || ('Quick sign-in failed (HTTP ' + res.status + ')');
        errEl.classList.add('show');
        return;
      }
      window.location.href = BASE;
    } catch (err) {
      errEl.textContent = err.message || 'Network error while signing in.';
      errEl.classList.add('show');
    } finally {
      btn.disabled = false;
    }
  };
});
</script>
</body>
</html>
LOGIN_HTML

    $html =~ s/__BASE_JSON__/$base_json/g;
    $html =~ s/__ADMIN_TITLE__/$title_esc/g;
    $html =~ s/__ADMIN_PREFIX__/$prefix_esc/g;
    $html =~ s/__STUDIO_LINK__/$studio_link/g;
    $html =~ s/__DEV_PICKER__/$dev_picker_html/g;
    return $html;
}

sub _render_forbidden_html ($self, $reason) {
    my $base_json  = _json_for_html($self->{prefix});
    my $title_esc  = _html_esc($self->{title});
    my $reason_esc = _html_esc($reason);

    return <<"FORBIDDEN_HTML";
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Access Denied — $title_esc</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--border:#444444;--text:#e6e6e6;--muted:#a6a6a6;--err:#f43f5e;--accent:#8892bf;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--border:#cccccc;--text:#333333;--muted:#666666;--err:#cc2244;--accent:#4f5b93;color-scheme:light}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,sans-serif;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:20px}
  .card{max-width:440px;width:100%;background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--err);border-radius:3px;padding:22px}
  h1{margin:0 0 8px;font-size:19px;display:flex;align-items:center;gap:8px}
  p{margin:0 0 18px;color:var(--muted)}
  .row{display:flex;gap:10px;flex-wrap:wrap}
  .btn{background:var(--accent);color:#fff;border:none;padding:8px 14px;border-radius:3px;font:600 13px/1 inherit;cursor:pointer;text-decoration:none;display:inline-flex;align-items:center;gap:6px}
  .btn.sec{background:transparent;border:1px solid var(--border);color:var(--text)}
</style>
</head>
<body>
  <div class="card">
    <h1>
      <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><line x1="12" y1="8" x2="12" y2="12"/><line x1="12" y1="16" x2="12.01" y2="16"/></svg>
      <span>403 — Access Denied</span>
    </h1>
    <p>$reason_esc</p>
    <div class="row">
      <button class="btn" id="switch-account">Sign Out &amp; Switch Account</button>
      <a class="btn sec" href="/">Back to App</a>
    </div>
  </div>
<script>
document.getElementById('switch-account').onclick = async () => {
  await fetch($base_json + '/api/logout', { method: 'POST', headers: { 'X-Lyn-Admin': '1' } });
  window.location.href = $base_json;
};
</script>
</body>
</html>
FORBIDDEN_HTML
}

1;
