package Lyn::Permissions;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;
use JSON::PP qw(encode_json);
use POSIX qw(strftime);
use Scalar::Util qw(blessed reftype);

use Lyn::Db;
use Lyn::Auth;

use constant {
    TABLE_PERMISSIONS      => 'lyn_permission_objects',
    TABLE_ROLES            => 'lyn_roles',
    TABLE_ROLE_PERMISSIONS => 'lyn_role_permissions',
    TABLE_GROUPS           => 'lyn_user_groups',
    TABLE_GROUP_MEMBERS    => 'lyn_user_group_members',
    TABLE_GROUP_ROLES      => 'lyn_group_roles',
    TABLE_USER_ROLES       => 'lyn_user_roles',
};

my %DEFINED;
our $RESOLVER;            # (`our`: Lyn::Http::App keeps what a request sets to that request)
our $GRANTED_OVERRIDE;
my %CACHE;
my $TABLES_ENSURED = 0;

# Clean in-memory RBAC fallback when no persistent Lyn::Db connection is attached
my $MEM_ROLE_SEQ  = 0;
my $MEM_GROUP_SEQ = 0;
my %MEM_PERMS;        # perm_key => { key, label, category, description, isCustom }
my %MEM_ROLES;        # id => { id, slug, name, description, isSystem, permissions => [] }
my %MEM_GROUPS;       # id => { id, slug, name, description, roleIds => [], memberIds => [] }
my %MEM_USER_ROLES;   # user_id => [ role_id, ... ]

sub _strip_class ($args) {
    if (@$args && CORE::defined($args->[0]) && !ref($args->[0]) && $args->[0] eq __PACKAGE__) {
        shift @$args;
    }
}

sub _now_ts () {
    return strftime('%Y-%m-%d %H:%M:%S', gmtime);
}

# Whether the app's database holds the roles. One that can't be reached is an error, not "no database": a change would go to
# this process's memory, be answered with success and be lost, and a role taken away would still be there afterwards.
sub _use_db () {
    return 0 unless Lyn::Db->has_connection;
    my $conn = Lyn::Db->connection;
    return 0 if $conn->driver eq 'sqlite_cli' && ($conn->path // '') eq ':memory:';
    return 1;
}

# (dies when the database can't say; Lyn::Db->has_table would say no)
sub _has_table ($name) { return Lyn::Db->connection->find_table($name) }

# -----------------------------------------------------------------------------
# Programmatic registration, overrides, cache & reset

sub define {
    my @args = @_;
    _strip_class(\@args);
    my $key = shift @args;
    my $clean = normalize_key($key);
    die "Permission key cannot be empty\n" unless length($clean);

    my ($label, $category, $description) = ('', '', '');
    if (@args == 1 && ref($args[0]) eq 'HASH') {
        $label       = $args[0]{label}       // '';
        $category    = $args[0]{category}    // $args[0]{group} // '';
        $description = $args[0]{description} // '';
    } elsif (@args >= 2 && ($args[0] // '') =~ /\A(?:label|category|group|description)\z/) {
        my %o = @args;
        $label       = $o{label}       // '';
        $category    = $o{category}    // $o{group} // '';
        $description = $o{description} // '';
    } else {
        ($label, $category, $description) = ($args[0] // '', $args[1] // '', $args[2] // '');
    }

    $label       =~ s/^\s+|\s+$//g;
    $category    =~ s/^\s+|\s+$//g;
    $description =~ s/^\s+|\s+$//g;

    $DEFINED{$clean} = {
        key         => $clean,
        label       => length($label) ? $label : humanize_key($clean),
        category    => length($category) ? $category : category_of($clean),
        description => $description,
    };
    return $DEFINED{$clean};
}

sub defined_permissions {
    return { map { $_ => { %{ $DEFINED{$_} } } } keys %DEFINED };
}

sub resolve_using {
    my @args = @_;
    _strip_class(\@args);
    my $cb = shift @args;
    $RESOLVER = (CORE::defined($cb) && ref($cb) eq 'CODE') ? $cb : undef;
    clear_cache();
    return 1;
}

sub grant {
    my @args = @_;
    _strip_class(\@args);
    my $perms = shift @args;
    if (!CORE::defined($perms)) {
        $GRANTED_OVERRIDE = undef;
    } else {
        my @list = ref($perms) eq 'ARRAY' ? @$perms : ($perms, @args);
        $GRANTED_OVERRIDE = _normalize_list(\@list);
    }
    clear_cache();
    return 1;
}

sub has_override {
    return (CORE::defined($RESOLVER) || CORE::defined($GRANTED_OVERRIDE)) ? 1 : 0;
}

sub clear_cache {
    %CACHE = ();
    return 1;
}

# Called by Lyn::Db when the database changes (connect, register, reset): the cached permissions and the
# "tables ensured" flag describe the previous one.
sub forget_database {
    %CACHE          = ();
    $TABLES_ENSURED = 0;
    return 1;
}

sub reset {
    %DEFINED          = ();
    $RESOLVER         = undef;
    $GRANTED_OVERRIDE = undef;
    %CACHE            = ();
    $TABLES_ENSURED   = 0;
    $MEM_ROLE_SEQ     = 0;
    $MEM_GROUP_SEQ    = 0;
    %MEM_PERMS        = ();
    %MEM_ROLES        = ();
    %MEM_GROUPS       = ();
    %MEM_USER_ROLES   = ();
    return 1;
}

# -----------------------------------------------------------------------------
# Evaluation

sub allowed {
    my @args = @_;
    _strip_class(\@args);
    my $permission = shift @args;
    my $has_user   = @args > 0;
    my $user       = $has_user ? $args[0] : undef;

    my $wanted = split_keys($permission);
    return 0 unless @$wanted;

    my $effective = $has_user ? effective_permissions($user) : effective_permissions();
    return 0 unless @$effective;

    for my $needle (@$wanted) {
        for my $g (@$effective) {
            return 1 if matches($g, $needle);
        }
    }
    return 0;
}

sub allowed_all {
    my @args = @_;
    _strip_class(\@args);
    my $perms    = shift @args;
    my $has_user = @args > 0;
    my $user     = $has_user ? $args[0] : undef;
    return 0 unless ref($perms) eq 'ARRAY' && @$perms;

    for my $p (@$perms) {
        my $ok = $has_user ? allowed("$p", $user) : allowed("$p");
        return 0 unless $ok;
    }
    return 1;
}

sub effective_permissions {
    my @args = @_;
    _strip_class(\@args);
    my $has_user = @args > 0;
    my $user_arg = $has_user ? $args[0] : undef;

    if (CORE::defined($GRANTED_OVERRIDE) && (!$has_user || !CORE::defined($user_arg))) {
        return [ @$GRANTED_OVERRIDE ];
    }

    my $target = (!$has_user || !CORE::defined($user_arg)) ? Lyn::Auth->user : $user_arg;
    if (CORE::defined($RESOLVER)) {
        my $list = $RESOLVER->($target);
        return _normalize_list(ref($list) eq 'ARRAY' ? $list : []);
    }
    if (CORE::defined($GRANTED_OVERRIDE)) {
        return [ @$GRANTED_OVERRIDE ];
    }
    return [] unless CORE::defined($target);

    my $cache_key = _user_cache_key($target);
    if (CORE::defined($cache_key) && exists $CACHE{$cache_key}) {
        return [ @{ $CACHE{$cache_key} } ];
    }

    my @perms;
    if ((reftype($target) // '') eq 'HASH' && ref($target->{permissions}) eq 'ARRAY') {
        for my $p (@{ $target->{permissions} }) {
            next unless CORE::defined($p) && !ref($p);
            my $k = normalize_key($p);
            push @perms, $k if length($k);
        }
    }

    if (_use_db() && has_tables()) {
        my $role_ids = _user_role_ids_db($target);
        if (@$role_ids) {
            my $rows = Lyn::Db->table(TABLE_ROLE_PERMISSIONS)->where_in('role_id', $role_ids)->get;
            for my $row (@$rows) {
                my $k = normalize_key($row->{permission_key} // '');
                push @perms, $k if length($k);
            }
        }
    } elsif (!_use_db() && (%MEM_ROLES || %MEM_GROUPS || %MEM_USER_ROLES)) {
        my $role_ids = _user_role_ids_mem($target);
        for my $rid (@$role_ids) {
            my $r = $MEM_ROLES{$rid} or next;
            push @perms, @{ $r->{permissions} // [] };
        }
    }

    my $result = _normalize_list(\@perms);
    $CACHE{$cache_key} = $result if CORE::defined($cache_key);
    return [ @$result ];
}

sub is_active {
    return (
        CORE::defined($RESOLVER)
        || CORE::defined($GRANTED_OVERRIDE)
        || scalar(keys %DEFINED) > 0
        || scalar(keys %MEM_ROLES) > 0
        || scalar(keys %MEM_GROUPS) > 0
        || scalar(keys %MEM_PERMS) > 0
        || (_use_db() && has_tables())
    ) ? 1 : 0;
}

# -----------------------------------------------------------------------------
# Schema & Tables

sub has_tables {
    return 0 unless _use_db();
    return (_has_table(TABLE_ROLES) && _has_table(TABLE_ROLE_PERMISSIONS)) ? 1 : 0;
}

sub ensure_tables {
    return 1 unless _use_db();
    return 1 if $TABLES_ENSURED && has_tables();

    my $conn    = Lyn::Db->connection;
    my $dialect = $conn->dialect;
    my $id = { pg => 'BIGSERIAL PRIMARY KEY', mysql => 'BIGINT AUTO_INCREMENT PRIMARY KEY', other => 'INTEGER PRIMARY KEY' }->{$dialect}
        // 'INTEGER PRIMARY KEY AUTOINCREMENT';
    my $ref = $dialect eq 'sqlite' ? 'INTEGER' : 'BIGINT';
    my $key = $dialect eq 'mysql'  ? 'VARCHAR(190)' : 'TEXT';    # (MySQL can't index a TEXT, nor give it a default)
    my $times = "created_at $key, updated_at $key";
    my @tables = (
        TABLE_PERMISSIONS,      "id $id, perm_key $key UNIQUE NOT NULL, label $key NOT NULL DEFAULT '', category $key NOT NULL DEFAULT 'General', "
            . "description TEXT, is_custom INTEGER NOT NULL DEFAULT 1, $times",
        TABLE_ROLES,            "id $id, slug $key UNIQUE NOT NULL, name $key NOT NULL, description TEXT, is_system INTEGER NOT NULL DEFAULT 0, $times",
        TABLE_ROLE_PERMISSIONS, "id $id, role_id $ref NOT NULL, permission_key $key NOT NULL, UNIQUE(role_id, permission_key)",
        TABLE_GROUPS,           "id $id, slug $key UNIQUE NOT NULL, name $key NOT NULL, description TEXT, $times",
        TABLE_GROUP_MEMBERS,    "id $id, group_id $ref NOT NULL, user_id $key NOT NULL, UNIQUE(group_id, user_id)",
        TABLE_GROUP_ROLES,      "id $id, group_id $ref NOT NULL, role_id $ref NOT NULL, UNIQUE(group_id, role_id)",
        TABLE_USER_ROLES,       "id $id, user_id $key NOT NULL, role_id $ref NOT NULL, UNIQUE(user_id, role_id)",
    );
    while (my ($table, $columns) = splice @tables, 0, 2) {
        next if $conn->find_table($table);
        eval { $conn->execute("CREATE TABLE $table ($columns)"); 1 } or do {
            my $err = $@;
            die $err unless $conn->has_table($table);    # (another process made it just now)
        };
    }

    $TABLES_ENSURED = 1;
    return 1;
}

# -----------------------------------------------------------------------------
# Static Discovery across a Lyn::Project

sub discover_in_project {
    my @args = @_;
    _strip_class(\@args);
    my $project = shift @args;

    my %catalog;
    my $add = sub ($raw_key, $source, $label = '', $category = '', $description = '', $is_custom = 0) {
        $label       //= '';
        $category    //= '';
        $description //= '';
        for my $single (@{ split_keys($raw_key) }) {
            if (!exists $catalog{$single}) {
                $catalog{$single} = {
                    key         => $single,
                    label       => length($label) ? $label : humanize_key($single),
                    category    => length($category) ? $category : category_of($single),
                    description => $description,
                    isCustom    => $is_custom ? JSON::PP::true : JSON::PP::false,
                    sources     => [],
                };
            } else {
                if (length($label) && $catalog{$single}{label} eq humanize_key($single)) {
                    $catalog{$single}{label} = $label;
                }
                if (length($category) && $catalog{$single}{category} eq category_of($single)) {
                    $catalog{$single}{category} = $category;
                }
                if (length($description) && $catalog{$single}{description} eq '') {
                    $catalog{$single}{description} = $description;
                }
                if ($is_custom) {
                    $catalog{$single}{isCustom} = JSON::PP::true;
                }
            }
            my $sig = encode_json($source);
            my $dup = 0;
            for my $ex (@{ $catalog{$single}{sources} }) {
                if (encode_json($ex) eq $sig) { $dup = 1; last; }
            }
            push @{ $catalog{$single}{sources} }, $source unless $dup;
        }
    };

    if (CORE::defined($project)) {
        my $root = $project->config->root // '';
        $root =~ s{/*\z}{/} if length($root);
        my $rel_of = sub ($abs) {
            return '' unless CORE::defined($abs) && length($abs);
            return (length($root) && index($abs, $root) == 0) ? substr($abs, length($root)) : $abs;
        };

        # 1. Scan every source file in the project
        my %seen_files;
        my @file_paths;
        for my $p (sort keys %{ $project->files // {} }) {
            push @file_paths, $p unless $seen_files{$p}++;
        }
        if ($project->can('_discover_files')) {
            for my $p (@{ $project->_discover_files }) {
                push @file_paths, $p unless $seen_files{$p}++;
            }
        }

        for my $abs (@file_paths) {
            open my $fh, '<:encoding(UTF-8)', $abs or next;
            local $/;
            my $code = <$fh> // '';
            close $fh;
            next unless length($code);
            my $rel = $rel_of->($abs);
            my $fn_map = _map_sub_line_ranges($code);

            # 1a. JSX element & component tag attribute: <tag ... permission="key" ...>
            while ($code =~ /<([A-Za-z][A-Za-z0-9_.:-]*)\b[^>]*?\bpermission\s*=\s*(?:"([^"]+)"|'([^']+)')/gs) {
                my $offset = $-[0];
                my $tag    = $1;
                my $val    = CORE::defined($2) ? $2 : ($3 // '');
                my $line   = 1 + (() = substr($code, 0, $offset) =~ /\n/g);
                my $is_comp = ($tag =~ /\A[A-Z]/) ? 1 : 0;
                my $enclosing = _enclosing_sub_at_line($fn_map, $line);
                $add->($val, {
                    kind      => $is_comp ? 'jsx_component' : 'jsx_tag',
                    tag       => "<$tag permission>",
                    component => $enclosing,
                    file      => $rel,
                    line      => $line,
                });
            }

            # 1b. is_allowed('key') / isAllowed('key') / Permissions->allowed('key') / Lyn::Permissions::allowed('key')
            while ($code =~ /(?:\b(isAllowed|is_allowed)|(Lyn::Permissions|Permissions)(?:->|::)allowed)\s*\(\s*(?:'([^']+)'|"([^"]+)")/g) {
                my $offset = $-[0];
                my $fn_tok = $1 // '';
                my $cls_tok = $2 // '';
                my $val    = CORE::defined($3) ? $3 : ($4 // '');
                my $line   = 1 + (() = substr($code, 0, $offset) =~ /\n/g);
                my $enclosing = _enclosing_sub_at_line($fn_map, $line);
                my $kind = _is_inside_jsx_return($code, $offset) ? 'jsx_flow' : 'component_body';
                my $tag = length($cls_tok) ? 'Lyn::Permissions->allowed()'
                        : $fn_tok eq 'is_allowed' ? 'is_allowed()'
                        : 'isAllowed()';
                $add->($val, {
                    kind      => $kind,
                    tag       => $tag,
                    component => $enclosing,
                    file      => $rel,
                    line      => $line,
                });
            }
        }

        # 2. Parsed permission(...) annotations on compiled components, endpoints, RPCs, admin_functions
        for my $cname (sort keys %{ $project->components // {} }) {
            my $c = $project->components->{$cname};
            for my $p (@{ $c->{permissions} // [] }) {
                $add->(
                    $p->{key},
                    {
                        kind      => 'component_attr',
                        tag       => 'permission()',
                        component => $cname,
                        file      => $rel_of->($c->{file}),
                        line      => int($c->{line} // 0),
                    },
                    $p->{label}       // '',
                    $p->{category}    // $p->{group} // '',
                    $p->{description} // '',
                );
            }
        }

        my @all_fns = (
            @{ $project->endpoints // [] },
            @{ $project->server_registry->all // [] },
            ($project->can('admin_functions') ? values %{ $project->admin_functions // {} } : ()),
        );
        for my $fn (@all_fns) {
            for my $p (@{ $fn->{permissions} // [] }) {
                $add->(
                    $p->{key},
                    {
                        kind      => 'function_attr',
                        tag       => 'permission()',
                        component => $fn->{name} // '',
                        file      => $rel_of->($fn->{file}),
                        line      => int($fn->{line} // 0),
                    },
                    $p->{label}       // '',
                    $p->{category}    // $p->{group} // '',
                    $p->{description} // '',
                );
            }
        }
    }

    # 3. Programmatic Lyn::Permissions->define(...)
    for my $k (sort keys %DEFINED) {
        my $d = $DEFINED{$k};
        $add->(
            $d->{key},
            { kind => 'defined', tag => 'Lyn::Permissions->define()' },
            $d->{label},
            $d->{category},
            $d->{description},
        );
    }

    # 4. Custom DB-stored (or in-memory) permission objects
    if (_use_db() && _has_table(TABLE_PERMISSIONS)) {
        my $rows = Lyn::Db->table(TABLE_PERMISSIONS)->order_by('perm_key', 'ASC')->get;
        for my $row (@$rows) {
            my $k = normalize_key($row->{perm_key} // '');
            next unless length($k);
            $add->(
                $k,
                { kind => 'custom', tag => 'Admin Custom' },
                $row->{label}       // '',
                $row->{category}    // '',
                $row->{description} // '',
                $row->{is_custom} ? 1 : 0,
            );
        }
    } elsif (!_use_db()) {
        for my $k (sort keys %MEM_PERMS) {
            my $m = $MEM_PERMS{$k};
            $add->(
                $m->{key},
                { kind => 'custom', tag => 'Admin Custom' },
                $m->{label}       // '',
                $m->{category}    // '',
                $m->{description} // '',
                1,
            );
        }
    }

    my @list = sort {
        lc($a->{category}) cmp lc($b->{category})
        || lc($a->{key}) cmp lc($b->{key})
    } values %catalog;
    return \@list;
}

# -----------------------------------------------------------------------------
# Admin CRUD: Custom Permission Objects, Roles, User Groups, Inspector

sub save_custom_permission {
    my @args = @_;
    _strip_class(\@args);
    my $key = shift @args;
    my ($label, $category, $description) = ('', '', '');
    if (@args == 1 && ref($args[0]) eq 'HASH') {
        $label       = $args[0]{label}       // '';
        $category    = $args[0]{category}    // $args[0]{group} // '';
        $description = $args[0]{description} // '';
    } elsif (@args >= 2 && ($args[0] // '') =~ /\A(?:label|category|group|description)\z/) {
        my %o = @args;
        $label       = $o{label}       // '';
        $category    = $o{category}    // $o{group} // '';
        $description = $o{description} // '';
    } else {
        ($label, $category, $description) = ($args[0] // '', $args[1] // '', $args[2] // '');
    }

    my $clean = normalize_key($key);
    if ($clean eq '' || $clean !~ /\A[a-z0-9][a-z0-9._:*-]{0,188}\z/) {
        die "Invalid permission key '$key'. Use lowercase letters, numbers, dots, colons, underscores, or hyphens (e.g. 'tasks.delete').\n";
    }
    $label       =~ s/^\s+|\s+$//g;
    $category    =~ s/^\s+|\s+$//g;
    $description =~ s/^\s+|\s+$//g;
    my $final_label = length($label)    ? $label    : humanize_key($clean);
    my $final_cat   = length($category) ? $category : category_of($clean);

    if (_use_db()) {
        ensure_tables();
        my $existing = Lyn::Db->table(TABLE_PERMISSIONS)->where('perm_key', $clean)->first;
        if (CORE::defined($existing)) {
            Lyn::Db->table(TABLE_PERMISSIONS)->where('id', int($existing->{id}))->update({
                label       => $final_label,
                category    => $final_cat,
                description => $description,
                updated_at  => _now_ts(),
            });
        } else {
            Lyn::Db->table(TABLE_PERMISSIONS)->insert({
                perm_key    => $clean,
                label       => $final_label,
                category    => $final_cat,
                description => $description,
                is_custom   => 1,
                created_at  => _now_ts(),
            });
        }
    } else {
        $MEM_PERMS{$clean} = {
            key         => $clean,
            label       => $final_label,
            category    => $final_cat,
            description => $description,
            isCustom    => JSON::PP::true,
        };
    }

    return {
        key         => $clean,
        label       => $final_label,
        category    => $final_cat,
        description => $description,
        isCustom    => JSON::PP::true,
    };
}

sub delete_custom_permission {
    my @args = @_;
    _strip_class(\@args);
    my $clean = normalize_key(shift @args);
    return 0 unless length($clean);

    my $deleted = 0;
    if (_use_db()) {
        ensure_tables();
        $deleted = Lyn::Db->table(TABLE_PERMISSIONS)->where('perm_key', $clean)->count;
        _change([ map { [ "DELETE FROM $$_[0] WHERE $$_[1] = ?", [$clean] ] } [ TABLE_PERMISSIONS, 'perm_key' ], [ TABLE_ROLE_PERMISSIONS, 'permission_key' ] ]);
    } else {
        $deleted = delete($MEM_PERMS{$clean}) ? 1 : 0;
        for my $r (values %MEM_ROLES) {
            $r->{permissions} = [ grep { $_ ne $clean } @{ $r->{permissions} // [] } ];
        }
    }
    clear_cache();
    return $deleted > 0 ? 1 : 0;
}

# Changes the tables with the given statements: all of them or none. `$else` says what is wrong when they can't be run
# because another process took a role or a group away meanwhile.
sub _change ($statements, $else = sub { undef }) {
    my $conn = Lyn::Db->connection;
    # (PostgreSQL lets two transactions check at once: the second waits here)
    unshift @$statements, [ 'LOCK TABLE ' . TABLE_ROLES . ' IN SHARE ROW EXCLUSIVE MODE' ] if $conn->dialect eq 'pg';
    return 1 if eval { $conn->all_or_nothing(@$statements); 1 };
    my $err = $@;
    my $why = $else->();
    die CORE::defined($why) ? $why : $err;
}

# An id as the tables have them: 0 for what is none
sub _id ($value) {
    return CORE::defined($value) && !ref($value) && $value =~ /\A\s*([1-9][0-9]{0,17})(?:\.0*)?\s*\z/ ? 0 + $1 : 0;
}

sub _role_missing ($id)  { return get_role($id)       ? undef : "Role #$id not found.\n" }
sub _group_missing ($id) { return get_user_group($id) ? undef : "User group #$id not found.\n" }

# A row that points to a role or a group is only written if that exists: the column takes no NULL
sub _of_role ()  { return '(SELECT id FROM ' . TABLE_ROLES . ' WHERE id = ?)' }
sub _of_group () { return '(SELECT id FROM ' . TABLE_GROUPS . ' WHERE id = ?)' }

sub _role_permission_statements ($role_id, $keys) {
    return ([ 'DELETE FROM ' . TABLE_ROLE_PERMISSIONS . ' WHERE role_id = ?', [$role_id] ],
        map { [ 'INSERT INTO ' . TABLE_ROLE_PERMISSIONS . ' (role_id, permission_key) VALUES (' . _of_role() . ', ?)', [ $role_id, $_ ] ] } @$keys);
}

sub _group_role_statements ($group_id, $role_ids) {
    return ([ 'DELETE FROM ' . TABLE_GROUP_ROLES . ' WHERE group_id = ?', [$group_id] ],
        map { [ 'INSERT INTO ' . TABLE_GROUP_ROLES . ' (group_id, role_id) VALUES (' . _of_group() . ', ' . _of_role() . ')', [ $group_id, $_ ] ] } @$role_ids);
}

sub _group_member_statements ($group_id, $user_ids) {
    return ([ 'DELETE FROM ' . TABLE_GROUP_MEMBERS . ' WHERE group_id = ?', [$group_id] ],
        map { [ 'INSERT INTO ' . TABLE_GROUP_MEMBERS . ' (group_id, user_id) VALUES (' . _of_group() . ', ?)', [ $group_id, $_ ] ] } @$user_ids);
}

# The ids of users, each once, as text
sub _member_ids ($list) {
    my %seen;
    return [ grep { length($_) && !$seen{$_}++ } map { my $s = "$_"; $s =~ s/^\s+|\s+$//gr } grep { CORE::defined($_) && !ref($_) }
        @{ ref($list) eq 'ARRAY' ? $list : [] } ];
}

sub list_roles {
    my @args = @_;
    _strip_class(\@args);

    if (_use_db()) {
        return [] unless has_tables();
        my $roles   = Lyn::Db->table(TABLE_ROLES)->order_by('name', 'ASC')->get;
        my $rp_rows = Lyn::Db->table(TABLE_ROLE_PERMISSIONS)->get;
        my $gr_rows = _has_table(TABLE_GROUP_ROLES) ? Lyn::Db->table(TABLE_GROUP_ROLES)->get : [];

        my %is_group = map { $_->{id} => 1 } _has_table(TABLE_GROUPS) ? @{ Lyn::Db->table(TABLE_GROUPS)->select('id')->get } : ();
        my (%perms_by_role, %groups_by_role);
        for my $rp (@$rp_rows) {
            push @{ $perms_by_role{ int($rp->{role_id}) } }, $rp->{permission_key} // '';
        }
        for my $gr (grep { $is_group{ $_->{group_id} } } @$gr_rows) {
            push @{ $groups_by_role{ int($gr->{role_id}) } }, int($gr->{group_id});
        }

        my @out;
        for my $r (@$roles) {
            my $rid   = int($r->{id});
            my $perms = _normalize_list($perms_by_role{$rid} // []);
            my %seen_g;
            my @gids = grep { !$seen_g{$_}++ } @{ $groups_by_role{$rid} // [] };
            push @out, {
                id              => $rid,
                slug            => $r->{slug} // '',
                name            => $r->{name} // '',
                description     => $r->{description} // '',
                isSystem        => $r->{is_system} ? JSON::PP::true : JSON::PP::false,
                permissions     => $perms,
                permissionCount => scalar(@$perms),
                groupIds        => \@gids,
                groupCount      => scalar(@gids),
            };
        }
        return \@out;
    }

    my %groups_by_role;
    for my $g (values %MEM_GROUPS) {
        for my $rid (@{ $g->{roleIds} // [] }) {
            push @{ $groups_by_role{ int($rid) } }, int($g->{id});
        }
    }
    my @out;
    for my $r (sort { lc($a->{name}) cmp lc($b->{name}) } values %MEM_ROLES) {
        my $rid   = int($r->{id});
        my $perms = _normalize_list($r->{permissions} // []);
        my %seen_g;
        my @gids = grep { !$seen_g{$_}++ } @{ $groups_by_role{$rid} // [] };
        push @out, {
            id              => $rid,
            slug            => $r->{slug},
            name            => $r->{name},
            description     => $r->{description} // '',
            isSystem        => $r->{isSystem} ? JSON::PP::true : JSON::PP::false,
            permissions     => $perms,
            permissionCount => scalar(@$perms),
            groupIds        => \@gids,
            groupCount      => scalar(@gids),
        };
    }
    return \@out;
}

sub get_role {
    my @args = @_;
    _strip_class(\@args);
    my $id = _id(shift @args);
    for my $r (@{ list_roles() }) {
        return $r if $r->{id} == $id;
    }
    return undef;
}

sub create_role {
    my @args = @_;
    _strip_class(\@args);
    my ($name, $slug, $description, $permissions, $is_system) = (undef, undef, '', [], 0);
    if (@args == 1 && ref($args[0]) eq 'HASH') {
        $name        = $args[0]{name};
        $slug        = $args[0]{slug};
        $description = $args[0]{description} // '';
        $permissions = $args[0]{permissions} // [];
        $is_system   = $args[0]{is_system}   // $args[0]{isSystem} // 0;
    } elsif (@args >= 2 && (@args % 2 == 0) && ($args[0] // '') =~ /\A(?:name|slug|description|permissions|is_system|isSystem)\z/) {
        my %o = @args;
        $name        = $o{name};
        $slug        = $o{slug};
        $description = $o{description} // '';
        $permissions = $o{permissions} // [];
        $is_system   = $o{is_system}   // $o{isSystem} // 0;
    } else {
        $name = shift @args;
        if (@args == 1 && ref($args[0]) eq 'HASH') {
            $slug        = $args[0]{slug};
            $description = $args[0]{description} // '';
            $permissions = $args[0]{permissions} // [];
            $is_system   = $args[0]{is_system}   // $args[0]{isSystem} // 0;
        } elsif (@args >= 2 && (@args % 2 == 0) && ($args[0] // '') =~ /\A(?:slug|description|permissions|is_system|isSystem)\z/) {
            my %o = @args;
            $slug        = $o{slug};
            $description = $o{description} // '';
            $permissions = $o{permissions} // [];
            $is_system   = $o{is_system}   // $o{isSystem} // 0;
        } else {
            ($slug, $description, $permissions, $is_system) = ($args[0], $args[1] // '', $args[2] // [], $args[3] // 0);
        }
    }

    my $clean_name = $name // '';
    $clean_name =~ s/^\s+|\s+$//g;
    die "Role name is required.\n" unless length($clean_name);
    my $clean_slug = _slugify(CORE::defined($slug) && $slug =~ /\S/ ? $slug : $clean_name);
    $description =~ s/^\s+|\s+$//g;

    my $id;
    if (_use_db()) {
        ensure_tables();
        if (CORE::defined(Lyn::Db->table(TABLE_ROLES)->where('slug', $clean_slug)->first)) {
            die "Role slug '$clean_slug' already exists.\n";
        }
        my $new = '(SELECT id FROM ' . TABLE_ROLES . ' WHERE slug = ?)';
        _change([
            [ 'INSERT INTO ' . TABLE_ROLES . ' (slug, name, description, is_system, created_at) VALUES (?, ?, ?, ?, ?)',
                [ $clean_slug, $clean_name, $description, $is_system ? 1 : 0, _now_ts() ] ],
            map { [ 'INSERT INTO ' . TABLE_ROLE_PERMISSIONS . " (role_id, permission_key) VALUES ($new, ?)", [ $clean_slug, $_ ] ] }
                @{ _normalize_list(ref($permissions) eq 'ARRAY' ? $permissions : []) },
        ], sub { CORE::defined(Lyn::Db->table(TABLE_ROLES)->where('slug', $clean_slug)->first) ? "Role slug '$clean_slug' already exists.\n" : undef });
        $id = _id(Lyn::Db->table(TABLE_ROLES)->where('slug', $clean_slug)->first->{id});
    } else {
        for my $r (values %MEM_ROLES) {
            die "Role slug '$clean_slug' already exists.\n" if $r->{slug} eq $clean_slug;
        }
        $id = ++$MEM_ROLE_SEQ;
        $MEM_ROLES{$id} = {
            id          => $id,
            slug        => $clean_slug,
            name        => $clean_name,
            description => $description,
            isSystem    => $is_system ? 1 : 0,
            permissions => _normalize_list(ref($permissions) eq 'ARRAY' ? $permissions : []),
        };
    }

    clear_cache();
    return get_role($id);
}

sub _update_statement ($table, $id, $values) {
    my @columns = sort keys %$values;
    return [ "UPDATE $table SET " . join(', ', map { "$_ = ?" } @columns) . ' WHERE id = ?', [ @$values{@columns}, $id ] ];
}

sub update_role {
    my @args = @_;
    _strip_class(\@args);
    my $id = _id(shift @args);
    my ($name, $description, $permissions, $slug);
    if (@args == 1 && ref($args[0]) eq 'HASH') {
        $name        = $args[0]{name};
        $description = $args[0]{description} // '';
        $permissions = $args[0]{permissions};
        $slug        = $args[0]{slug};
    } elsif (@args >= 2 && ($args[0] // '') =~ /\A(?:name|slug|description|permissions)\z/) {
        my %o = @args;
        $name        = $o{name};
        $description = $o{description} // '';
        $permissions = $o{permissions};
        $slug        = $o{slug};
    } else {
        ($name, $description, $permissions, $slug) = ($args[0], $args[1] // '', $args[2], $args[3]);
    }

    my $clean_name = $name // '';
    $clean_name =~ s/^\s+|\s+$//g;
    die "Role name is required.\n" unless length($clean_name);
    $description =~ s/^\s+|\s+$//g;

    if (_use_db()) {
        ensure_tables();
        my $existing = Lyn::Db->table(TABLE_ROLES)->where('id', $id)->first;
        die "Role #$id not found.\n" unless CORE::defined($existing);
        my %upd = (
            name        => $clean_name,
            description => $description,
            updated_at  => _now_ts(),
        );
        if (CORE::defined($slug) && $slug =~ /\S/) {
            my $clean_slug = _slugify($slug);
            my $clash = Lyn::Db->table(TABLE_ROLES)->where('slug', $clean_slug)->first;
            if (CORE::defined($clash) && int($clash->{id}) != $id) {
                die "Role slug '$clean_slug' is already in use.\n";
            }
            $upd{slug} = $clean_slug;
        }
        _change([ _update_statement(TABLE_ROLES, $id, \%upd),
            ref($permissions) eq 'ARRAY' ? _role_permission_statements($id, _normalize_list($permissions)) : () ], sub { _role_missing($id) });
    } else {
        my $existing = $MEM_ROLES{$id} or die "Role #$id not found.\n";
        if (CORE::defined($slug) && $slug =~ /\S/) {
            my $clean_slug = _slugify($slug);
            for my $r (values %MEM_ROLES) {
                die "Role slug '$clean_slug' is already in use.\n" if $r->{slug} eq $clean_slug && $r->{id} != $id;
            }
            $existing->{slug} = $clean_slug;
        }
        $existing->{name}        = $clean_name;
        $existing->{description} = $description;
        $existing->{permissions} = _normalize_list($permissions) if CORE::defined($permissions) && ref($permissions) eq 'ARRAY';
    }

    clear_cache();
    return get_role($id) // die "Role #$id not found.\n";
}

# Gives the role exactly these permissions; dies for a role that doesn't exist
sub set_role_permissions {
    my @args = @_;
    _strip_class(\@args);
    my $role_id = _id(shift @args);
    my $keys    = shift @args;
    my $clean   = _normalize_list(ref($keys) eq 'ARRAY' ? $keys : []);

    if (_use_db()) {
        ensure_tables();
        if (my $why = _role_missing($role_id)) { die $why }
        _change([ _role_permission_statements($role_id, $clean) ], sub { _role_missing($role_id) });
    } else {
        die "Role #$role_id not found.\n" unless exists $MEM_ROLES{$role_id};
        $MEM_ROLES{$role_id}{permissions} = $clean;
    }
    clear_cache();
    return $clean;
}

sub delete_role {
    my @args = @_;
    _strip_class(\@args);
    my $id = _id(shift @args);
    my $deleted = 0;

    if (_use_db()) {
        ensure_tables();
        $deleted = Lyn::Db->table(TABLE_ROLES)->where('id', $id)->count;
        _change([ map { [ "DELETE FROM $$_[0] WHERE $$_[1] = ?", [$id] ] } [ TABLE_ROLES, 'id' ],
            map { [ $_, 'role_id' ] } TABLE_ROLE_PERMISSIONS, TABLE_GROUP_ROLES, TABLE_USER_ROLES ]);
    } else {
        $deleted = delete($MEM_ROLES{$id}) ? 1 : 0;
        for my $g (values %MEM_GROUPS) {
            $g->{roleIds} = [ grep { int($_) != $id } @{ $g->{roleIds} // [] } ];
        }
        for my $uid (keys %MEM_USER_ROLES) {
            $MEM_USER_ROLES{$uid} = [ grep { int($_) != $id } @{ $MEM_USER_ROLES{$uid} // [] } ];
        }
    }
    clear_cache();
    return $deleted > 0 ? 1 : 0;
}

sub list_user_groups {
    my @args = @_;
    _strip_class(\@args);

    my %roles_by_id = map { $_->{id} => $_ } @{ list_roles() };

    if (_use_db()) {
        return [] unless _has_table(TABLE_GROUPS);
        my $groups  = Lyn::Db->table(TABLE_GROUPS)->order_by('name', 'ASC')->get;
        my $gr_rows = _has_table(TABLE_GROUP_ROLES)   ? Lyn::Db->table(TABLE_GROUP_ROLES)->get   : [];
        my $gm_rows = _has_table(TABLE_GROUP_MEMBERS) ? Lyn::Db->table(TABLE_GROUP_MEMBERS)->get : [];

        my (%rids_by_g, %mids_by_g);
        for my $gr (@$gr_rows) {
            push @{ $rids_by_g{ int($gr->{group_id}) } }, int($gr->{role_id});
        }
        for my $gm (@$gm_rows) {
            push @{ $mids_by_g{ int($gm->{group_id}) } }, '' . ($gm->{user_id} // '');
        }

        my @out;
        for my $g (@$groups) {
            my $gid = int($g->{id});
            push @out, _build_group_record(
                $gid, $g->{slug} // '', $g->{name} // '', $g->{description} // '',
                $rids_by_g{$gid} // [], $mids_by_g{$gid} // [], \%roles_by_id,
            );
        }
        return \@out;
    }

    my @out;
    for my $g (sort { lc($a->{name}) cmp lc($b->{name}) } values %MEM_GROUPS) {
        push @out, _build_group_record(
            int($g->{id}), $g->{slug}, $g->{name}, $g->{description} // '',
            $g->{roleIds} // [], $g->{memberIds} // [], \%roles_by_id,
        );
    }
    return \@out;
}

sub _build_group_record ($gid, $slug, $name, $desc, $raw_rids, $raw_mids, $roles_by_id) {
    my (%sr, %sm);
    my @rids = grep { $roles_by_id->{$_} && !$sr{$_}++ } map { int($_) } @$raw_rids;    # (a role that is gone isn't listed)
    my @mids = grep { length($_) && !$sm{$_}++ } map { "$_" } @$raw_mids;
    my (@role_objs, @eff_perms);
    for my $rid (@rids) {
        if (my $r = $roles_by_id->{$rid}) {
            push @role_objs, {
                id              => $r->{id},
                slug            => $r->{slug},
                name            => $r->{name},
                permissionCount => $r->{permissionCount},
            };
            push @eff_perms, @{ $r->{permissions} // [] };
        }
    }
    return {
        id                   => $gid,
        slug                 => $slug,
        name                 => $name,
        description          => $desc,
        roleIds              => \@rids,
        roles                => \@role_objs,
        memberIds            => \@mids,
        memberCount          => scalar(@mids),
        effectivePermissions => _normalize_list(\@eff_perms),
    };
}

sub get_user_group {
    my @args = @_;
    _strip_class(\@args);
    my $id = _id(shift @args);
    for my $g (@{ list_user_groups() }) {
        return $g if $g->{id} == $id;
    }
    return undef;
}

sub create_user_group {
    my @args = @_;
    _strip_class(\@args);
    my ($name, $slug, $description, $role_ids, $member_ids) = (undef, undef, '', [], []);
    if (@args == 1 && ref($args[0]) eq 'HASH') {
        $name        = $args[0]{name};
        $slug        = $args[0]{slug};
        $description = $args[0]{description} // '';
        $role_ids    = $args[0]{role_ids}   // $args[0]{roleIds}   // [];
        $member_ids  = $args[0]{member_ids} // $args[0]{memberIds} // [];
    } elsif (@args >= 2 && (@args % 2 == 0) && ($args[0] // '') =~ /\A(?:name|slug|description|role_ids|roleIds|member_ids|memberIds)\z/) {
        my %o = @args;
        $name        = $o{name};
        $slug        = $o{slug};
        $description = $o{description} // '';
        $role_ids    = $o{role_ids}   // $o{roleIds}   // [];
        $member_ids  = $o{member_ids} // $o{memberIds} // [];
    } else {
        $name = shift @args;
        if (@args == 1 && ref($args[0]) eq 'HASH') {
            $slug        = $args[0]{slug};
            $description = $args[0]{description} // '';
            $role_ids    = $args[0]{role_ids}   // $args[0]{roleIds}   // [];
            $member_ids  = $args[0]{member_ids} // $args[0]{memberIds} // [];
        } elsif (@args >= 2 && (@args % 2 == 0) && ($args[0] // '') =~ /\A(?:slug|description|role_ids|roleIds|member_ids|memberIds)\z/) {
            my %o = @args;
            $slug        = $o{slug};
            $description = $o{description} // '';
            $role_ids    = $o{role_ids}   // $o{roleIds}   // [];
            $member_ids  = $o{member_ids} // $o{memberIds} // [];
        } else {
            ($slug, $description, $role_ids, $member_ids) = ($args[0], $args[1] // '', $args[2] // [], $args[3] // []);
        }
    }

    my $clean_name = $name // '';
    $clean_name =~ s/^\s+|\s+$//g;
    die "User group name is required.\n" unless length($clean_name);
    my $clean_slug = _slugify(CORE::defined($slug) && $slug =~ /\S/ ? $slug : $clean_name);
    $description =~ s/^\s+|\s+$//g;
    my @roles = _existing_roles($role_ids);    # (before anything is saved)

    my $id;
    if (_use_db()) {
        ensure_tables();
        if (CORE::defined(Lyn::Db->table(TABLE_GROUPS)->where('slug', $clean_slug)->first)) {
            die "User group slug '$clean_slug' already exists.\n";
        }
        my $new = '(SELECT id FROM ' . TABLE_GROUPS . ' WHERE slug = ?)';
        _change([
            [ 'INSERT INTO ' . TABLE_GROUPS . ' (slug, name, description, created_at) VALUES (?, ?, ?, ?)', [ $clean_slug, $clean_name, $description, _now_ts() ] ],
            (map { [ 'INSERT INTO ' . TABLE_GROUP_ROLES . " (group_id, role_id) VALUES ($new, " . _of_role() . ')', [ $clean_slug, $_ ] ] } @roles),
            (map { [ 'INSERT INTO ' . TABLE_GROUP_MEMBERS . " (group_id, user_id) VALUES ($new, ?)", [ $clean_slug, $_ ] ] } @{ _member_ids($member_ids) }),
        ], sub {
            _existing_roles($role_ids);
            return CORE::defined(Lyn::Db->table(TABLE_GROUPS)->where('slug', $clean_slug)->first) ? "User group slug '$clean_slug' already exists.\n" : undef;
        });
        $id = _id(Lyn::Db->table(TABLE_GROUPS)->where('slug', $clean_slug)->first->{id});
    } else {
        for my $g (values %MEM_GROUPS) {
            die "User group slug '$clean_slug' already exists.\n" if $g->{slug} eq $clean_slug;
        }
        $id = ++$MEM_GROUP_SEQ;
        $MEM_GROUPS{$id} = {
            id          => $id,
            slug        => $clean_slug,
            name        => $clean_name,
            description => $description,
            roleIds     => [],
            memberIds   => [],
        };
        set_group_roles($id, $role_ids)     if ref($role_ids) eq 'ARRAY' && @$role_ids;
        set_group_members($id, $member_ids) if ref($member_ids) eq 'ARRAY' && @$member_ids;
    }

    clear_cache();
    return get_user_group($id);
}

sub update_user_group {
    my @args = @_;
    _strip_class(\@args);
    my $id = _id(shift @args);
    my ($name, $description, $role_ids, $member_ids, $slug);
    if (@args == 1 && ref($args[0]) eq 'HASH') {
        $name        = $args[0]{name};
        $description = $args[0]{description} // '';
        $role_ids    = exists($args[0]{role_ids}) ? $args[0]{role_ids} : $args[0]{roleIds};
        $member_ids  = exists($args[0]{member_ids}) ? $args[0]{member_ids} : $args[0]{memberIds};
        $slug        = $args[0]{slug};
    } elsif (@args >= 2 && ($args[0] // '') =~ /\A(?:name|slug|description|role_ids|roleIds|member_ids|memberIds)\z/) {
        my %o = @args;
        $name        = $o{name};
        $description = $o{description} // '';
        $role_ids    = exists($o{role_ids}) ? $o{role_ids} : $o{roleIds};
        $member_ids  = exists($o{member_ids}) ? $o{member_ids} : $o{memberIds};
        $slug        = $o{slug};
    } else {
        ($name, $description, $role_ids, $member_ids, $slug) = ($args[0], $args[1] // '', $args[2], $args[3], $args[4]);
    }

    my $clean_name = $name // '';
    $clean_name =~ s/^\s+|\s+$//g;
    die "User group name is required.\n" unless length($clean_name);
    $description =~ s/^\s+|\s+$//g;
    my @roles = _existing_roles($role_ids);    # (before anything is saved)

    if (_use_db()) {
        ensure_tables();
        my $existing = Lyn::Db->table(TABLE_GROUPS)->where('id', $id)->first;
        die "User group #$id not found.\n" unless CORE::defined($existing);
        my %upd = (
            name        => $clean_name,
            description => $description,
            updated_at  => _now_ts(),
        );
        if (CORE::defined($slug) && $slug =~ /\S/) {
            my $clean_slug = _slugify($slug);
            my $clash = Lyn::Db->table(TABLE_GROUPS)->where('slug', $clean_slug)->first;
            if (CORE::defined($clash) && int($clash->{id}) != $id) {
                die "User group slug '$clean_slug' is already in use.\n";
            }
            $upd{slug} = $clean_slug;
        }
        _change([ _update_statement(TABLE_GROUPS, $id, \%upd),
            ref($role_ids) eq 'ARRAY'   ? _group_role_statements($id, \@roles)                      : (),
            ref($member_ids) eq 'ARRAY' ? _group_member_statements($id, _member_ids($member_ids)) : (),
        ], sub { _existing_roles($role_ids); _group_missing($id) });
    } else {
        my $existing = $MEM_GROUPS{$id} or die "User group #$id not found.\n";
        if (CORE::defined($slug) && $slug =~ /\S/) {
            my $clean_slug = _slugify($slug);
            for my $g (values %MEM_GROUPS) {
                die "User group slug '$clean_slug' is already in use.\n" if $g->{slug} eq $clean_slug && $g->{id} != $id;
            }
            $existing->{slug} = $clean_slug;
        }
        $existing->{name}        = $clean_name;
        $existing->{description} = $description;
        set_group_roles($id, $role_ids)     if CORE::defined($role_ids) && ref($role_ids) eq 'ARRAY';
        set_group_members($id, $member_ids) if CORE::defined($member_ids) && ref($member_ids) eq 'ARRAY';
    }

    clear_cache();
    return get_user_group($id) // die "User group #$id not found.\n";
}

# The ids of a list, each once. Dies for a role that doesn't exist: whoever holds its id would silently get the role that
# is given this id later.
sub _existing_roles ($role_ids) {
    my %seen;
    my @ids = grep { $_ > 0 && !$seen{$_}++ } map { _id($_) } @{ ref($role_ids) eq 'ARRAY' ? $role_ids : [] };
    my %is  = @ids ? map { $_->{id} => 1 } @{ list_roles() } : ();
    for my $id (@ids) { die "Role #$id not found.\n" unless $is{$id} }
    return @ids;
}

sub set_group_roles {
    my @args = @_;
    _strip_class(\@args);
    my $group_id = _id(shift @args);
    my $role_ids = shift @args;
    my @clean = _existing_roles($role_ids);

    if (_use_db()) {
        ensure_tables();
        if (my $why = _group_missing($group_id)) { die $why }
        _change([ _group_role_statements($group_id, \@clean) ], sub { _existing_roles($role_ids); _group_missing($group_id) });
    } else {
        die "User group #$group_id not found.\n" unless exists $MEM_GROUPS{$group_id};
        $MEM_GROUPS{$group_id}{roleIds} = \@clean;
    }
    clear_cache();
    return \@clean;
}

sub set_group_members {
    my @args = @_;
    _strip_class(\@args);
    my $group_id   = _id(shift @args);
    my $clean      = _member_ids(shift @args);

    if (_use_db()) {
        ensure_tables();
        if (my $why = _group_missing($group_id)) { die $why }
        _change([ _group_member_statements($group_id, $clean) ], sub { _group_missing($group_id) });
    } else {
        die "User group #$group_id not found.\n" unless exists $MEM_GROUPS{$group_id};
        $MEM_GROUPS{$group_id}{memberIds} = $clean;
    }
    clear_cache();
    return $clean;
}

sub set_user_roles {
    my @args = @_;
    _strip_class(\@args);
    my $uid      = shift(@args) // '';
    my $role_ids = shift @args;
    my $uid_str  = "$uid";
    my @clean = _existing_roles($role_ids);

    if (_use_db()) {
        ensure_tables();
        _change([ [ 'DELETE FROM ' . TABLE_USER_ROLES . ' WHERE user_id = ?', [$uid_str] ],
            map { [ 'INSERT INTO ' . TABLE_USER_ROLES . ' (user_id, role_id) VALUES (?, ' . _of_role() . ')', [ $uid_str, $_ ] ] } @clean,
        ], sub { _existing_roles($role_ids); undef });
    } else {
        $MEM_USER_ROLES{$uid_str} = \@clean;
    }
    clear_cache();
    return \@clean;
}

sub delete_user_group {
    my @args = @_;
    _strip_class(\@args);
    my $id = _id(shift @args);
    my $deleted = 0;

    if (_use_db()) {
        ensure_tables();
        $deleted = Lyn::Db->table(TABLE_GROUPS)->where('id', $id)->count;
        _change([ map { [ "DELETE FROM $$_[0] WHERE $$_[1] = ?", [$id] ] } [ TABLE_GROUPS, 'id' ],
            map { [ $_, 'group_id' ] } TABLE_GROUP_ROLES, TABLE_GROUP_MEMBERS ]);
    } else {
        $deleted = delete($MEM_GROUPS{$id}) ? 1 : 0;
    }
    clear_cache();
    return $deleted > 0 ? 1 : 0;
}

sub inspect_user {
    my @args = @_;
    _strip_class(\@args);
    my $user_id = shift @args;
    my $id_col  = Lyn::Auth->id_column;
    my $pw_col  = Lyn::Auth->password_column;
    my $user;

    if (_use_db() && _has_table(Lyn::Auth->table_name)) {
        my $row = Lyn::Db->table(Lyn::Auth->table_name)->where($id_col, $user_id)->first;
        if (CORE::defined($row) && ref($row) eq 'HASH') {
            my %copy = %$row;
            delete @copy{ $pw_col, 'password', 'password_hash' };
            $user = \%copy;
        }
    }
    $user //= { $id_col => $user_id };

    my $uid_str   = '' . ($user_id // '');
    my @groups;
    my %role_sources;
    my %all_roles = map { $_->{id} => $_ } @{ list_roles() };

    for my $g (@{ list_user_groups() }) {
        if (grep { $_ eq $uid_str } @{ $g->{memberIds} // [] }) {
            push @groups, { id => $g->{id}, slug => $g->{slug}, name => $g->{name} };
            for my $rid (@{ $g->{roleIds} // [] }) {
                push @{ $role_sources{$rid} }, 'group: ' . $g->{name};
            }
        }
    }

    if (_use_db() && _has_table(TABLE_USER_ROLES)) {
        for my $ur (@{ Lyn::Db->table(TABLE_USER_ROLES)->where('user_id', $uid_str)->get }) {
            push @{ $role_sources{ int($ur->{role_id}) } }, 'direct assignment';
        }
    } elsif (!_use_db()) {
        for my $rid (@{ $MEM_USER_ROLES{$uid_str} // [] }) {
            push @{ $role_sources{ int($rid) } }, 'direct assignment';
        }
    }

    my $direct_slug = lc($user->{role} // '');
    $direct_slug =~ s/^\s+|\s+$//g;
    if (length($direct_slug)) {
        for my $rid (keys %all_roles) {
            if (lc($all_roles{$rid}{slug}) eq $direct_slug) {
                push @{ $role_sources{$rid} }, "user.role ($direct_slug)";
            }
        }
    }

    my @effective_roles;
    for my $rid (sort { $a <=> $b } keys %role_sources) {
        next unless exists $all_roles{$rid};
        my %seen_src;
        my @srcs = grep { !$seen_src{$_}++ } @{ $role_sources{$rid} };
        push @effective_roles, {
            id          => $rid,
            slug        => $all_roles{$rid}{slug},
            name        => $all_roles{$rid}{name},
            sources     => \@srcs,
            permissions => $all_roles{$rid}{permissions},
        };
    }

    return {
        user        => $user,
        groups      => \@groups,
        roles       => \@effective_roles,
        permissions => effective_permissions($user),
    };
}

# -----------------------------------------------------------------------------
# Matching, Normalization & Internals

# The id of a user who is a hash. (The configured column when there is one, also when it is empty: another one called
# `id` is somebody else's.)
sub _id_of ($user) {
    my $column = Lyn::Auth->id_column;
    return exists $user->{$column} ? $user->{$column} : $user->{id} // $user->{sub};
}

sub _extract_user_identity ($user) {
    my $id_col = Lyn::Auth->id_column;
    my ($uid, $role_slug);
    if ((reftype($user) // '') eq 'HASH') {
        $uid       = _id_of($user);
        $role_slug = $user->{role};
    } elsif (blessed($user)) {
        $uid       = $user->can($id_col) ? $user->$id_col : ($user->can('id') ? $user->id : undef);
        $role_slug = $user->can('role')  ? $user->role    : undef;
    }
    return ($uid, $role_slug);
}

sub _user_role_ids_db ($user) {
    my ($uid, $role_slug) = _extract_user_identity($user);
    my @role_ids;

    if (CORE::defined($uid) && !ref($uid) && length("$uid")) {
        my $uid_str = "$uid";
        if (!grep { !_has_table($_) } TABLE_GROUPS, TABLE_GROUP_MEMBERS, TABLE_GROUP_ROLES) {
            my $gm = Lyn::Db->table(TABLE_GROUP_MEMBERS)->where('user_id', $uid_str)->get;
            my @gids = map { int($_->{group_id}) } @$gm;
            # (what is left of a group that is gone gives nothing)
            @gids = map { int($_->{id}) } @{ Lyn::Db->table(TABLE_GROUPS)->where_in('id', \@gids)->select('id')->get } if @gids;
            if (@gids) {
                my $gr = Lyn::Db->table(TABLE_GROUP_ROLES)->where_in('group_id', \@gids)->get;
                push @role_ids, map { int($_->{role_id}) } @$gr;
            }
        }
        if (_has_table(TABLE_USER_ROLES)) {
            my $ur = Lyn::Db->table(TABLE_USER_ROLES)->where('user_id', $uid_str)->get;
            push @role_ids, map { int($_->{role_id}) } @$ur;
        }
    }

    if (CORE::defined($role_slug) && !ref($role_slug) && $role_slug =~ /\S/) {
        my $s = lc($role_slug);
        $s =~ s/^\s+|\s+$//g;
        my $row = Lyn::Db->table(TABLE_ROLES)->where('slug', $s)->first;
        push @role_ids, int($row->{id}) if CORE::defined($row);
    }

    # (nor does what is left of a role that is gone)
    my %is = @role_ids ? map { int($_->{id}) => 1 } @{ Lyn::Db->table(TABLE_ROLES)->where_in('id', \@role_ids)->select('id')->get } : ();
    my %seen;
    return [ grep { $is{$_} && !$seen{$_}++ } @role_ids ];
}

sub _user_role_ids_mem ($user) {
    my ($uid, $role_slug) = _extract_user_identity($user);
    my @role_ids;

    if (CORE::defined($uid) && !ref($uid) && length("$uid")) {
        my $uid_str = "$uid";
        for my $g (values %MEM_GROUPS) {
            if (grep { $_ eq $uid_str } @{ $g->{memberIds} // [] }) {
                push @role_ids, map { int($_) } @{ $g->{roleIds} // [] };
            }
        }
        push @role_ids, map { int($_) } @{ $MEM_USER_ROLES{$uid_str} // [] };
    }

    if (CORE::defined($role_slug) && !ref($role_slug) && $role_slug =~ /\S/) {
        my $s = lc($role_slug);
        $s =~ s/^\s+|\s+$//g;
        for my $r (values %MEM_ROLES) {
            push @role_ids, int($r->{id}) if lc($r->{slug}) eq $s;
        }
    }

    my %seen;
    return [ grep { !$seen{$_}++ } @role_ids ];
}

sub _user_cache_key ($user) {
    return undef unless (reftype($user) // '') eq 'HASH';
    my $uid    = _id_of($user);
    my $role   = $user->{role} // '';
    return undef unless CORE::defined($uid) && !ref($uid);
    # What the user record grants itself is part of the key: two tokens of one account may carry different lists
    my $own = ref($user->{permissions}) eq 'ARRAY' ? join("\0", map { $_ // '' } @{ $user->{permissions} }) : '';
    return "u:$uid|r:$role|p:$own";
}

sub matches {
    my @args = @_;
    _strip_class(\@args);
    my $g = normalize_key(shift @args);
    my $n = normalize_key(shift @args);
    return 0 if $g eq '' || $n eq '';
    return 1 if $g eq '*' || $g eq $n;
    if ($g =~ /\.\*\z/) {
        my $prefix = substr($g, 0, length($g) - 1);
        return index($n, $prefix) == 0 ? 1 : 0;
    }
    if ($g =~ /:\*\z/) {
        my $prefix = substr($g, 0, length($g) - 1);
        return index($n, $prefix) == 0 ? 1 : 0;
    }
    return 0;
}

sub split_keys {
    my @args = @_;
    _strip_class(\@args);
    my $raw = shift(@args) // '';
    my %seen;
    my @out;
    for my $part (split /[|,]+/, "$raw") {
        my $clean = normalize_key($part);
        next unless length($clean) && !$seen{$clean}++;
        push @out, $clean;
    }
    return \@out;
}

sub normalize_key {
    my @args = @_;
    _strip_class(\@args);
    my $k = shift(@args);
    return '' unless CORE::defined($k) && !ref($k);
    my $s = lc("$k");
    $s =~ s/\A\s+//;
    $s =~ s/\s+\z//;
    return $s;
}

sub _normalize_list ($list) {
    my %seen;
    my @out;
    for my $item (@{ $list // [] }) {
        next unless CORE::defined($item) && !ref($item);
        my $k = normalize_key($item);
        next unless length($k) && !$seen{$k}++;
        push @out, $k;
    }
    @out = sort @out;
    return \@out;
}

sub category_of {
    my @args = @_;
    _strip_class(\@args);
    my $key = shift(@args) // '';
    return 'System' if $key eq '*';
    for my $sep ('.', ':') {
        my $pos = index($key, $sep);
        if ($pos > 0) {
            return _humanize_word(substr($key, 0, $pos));
        }
    }
    return 'General';
}

sub humanize_key {
    my @args = @_;
    _strip_class(\@args);
    my $key = shift(@args) // '';
    return 'Full Access (All Permissions)' if $key eq '*';
    my @parts = split /[.:]+/, $key;
    return join(" \x{2014} ", map { _humanize_word($_) } @parts);
}

sub _humanize_word ($w) {
    my $s = $w // '';
    $s =~ s/([a-z])([A-Z])/$1 $2/g;
    $s =~ tr/_-/  /;
    $s =~ s/^\s+|\s+$//g;
    return join(' ', map { ucfirst(lc($_)) } split(/\s+/, $s));
}

sub _slugify ($text) {
    my $s = lc($text // '');
    $s =~ s/[^a-z0-9]+/_/g;
    $s =~ s/\A_+|_+\z//g;
    return length($s) ? $s : 'custom';
}

sub _map_sub_line_ranges ($code) {
    require Lyn::Compiler::Analyzer;
    my @out;
    while ($code =~ /(?:^|[;{}])[ \t]*(?=sub\s+[A-Za-z_])/mg) {
        my $at = pos($code);
        my ($name) = Lyn::Compiler::Analyzer::_sub_head(substr($code, $at)) or next;
        push @out, { name => $name, line => 1 + (() = substr($code, 0, $at) =~ /\n/g) };
    }
    return \@out;
}

sub _enclosing_sub_at_line ($fn_map, $line) {
    my $cur = '';
    for my $fn (@$fn_map) {
        if ($fn->{line} <= $line) {
            $cur = $fn->{name};
        } else {
            last;
        }
    }
    return $cur;
}

sub _is_inside_jsx_return ($code, $offset) {
    my $prefix = substr($code, 0, $offset);
    my $last_ret = rindex($prefix, 'return');
    return 0 if $last_ret < 0;
    my $after = substr($prefix, $last_ret);
    return ($after =~ /return\s*\(?\s*</s) ? 1 : 0;
}

1;
