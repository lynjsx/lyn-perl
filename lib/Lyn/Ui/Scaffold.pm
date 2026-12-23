package Lyn::Ui::Scaffold;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;
use File::Path qw(make_path);
use Lyn::Compiler::FileCompiler;

# `lynp make:crud <Model>`: generates a database-backed CRUD page (.lynp) with server functions to list (search,
# sort, page), save (validate, then insert or update) and delete rows, and a reactive table + form UI. The paginated
# mode pages on the server; `virtual => 1` loads up to 500 rows and renders only the visible ones.
#
# Every identifier written into the page (table, columns, function names) is checked to be a plain identifier, and
# labels are emitted as quoted Perl strings, so nothing from --fields or the database can inject code.

our @FIELD_TYPES = qw(string text int integer float number bool boolean email enum);
my %FIELD_TYPE   = map { $_ => 1 } @FIELD_TYPES;
my $IDENT        = qr/\A[A-Za-z_][A-Za-z0-9_]*\z/;
my %SKIP_COLUMNS = map { $_ => 1 } qw(id created_at updated_at deleted_at);

# Whether a page made from a table leaves this column out: it holds a secret by its name (a password's hash, a token, a
# key), or decides who may do what (role, is_admin), which a form mustn't change. --fields can name it.
sub _kept_off ($name) {
    my $plain = lc($name =~ s/[^A-Za-z0-9]+//gr);    # api_key, apiKey, API-KEY
    return 1 if $plain =~ /password|passwd|pwd|passphrase|secret|token|apikey|privatekey|credential|authorization|creditcard|cardnumber|cvv/;
    return 1 if $name =~ /(?:\A|_)(?:salt|otp|ssn)(?:_|\z)/i;
    return $plain =~ /\A(?:roles?|is(?:admin|staff|superuser)|admin)\z|permissions?\z/ ? 1 : 0;
}

# Parses `title:string,price:float,notes:text:nullable,status:enum(open|closed)` into field specs
# ({ name, type, label, required, options })
sub parse_fields ($class, $spec) {
    my @out;
    my %seen;
    for my $part (split /,/, $spec // '') {
        $part =~ s/^\s+|\s+$//g;
        next unless length $part;
        my ($name, $type, $flag) = map { my $s = $_ // ''; $s =~ s/^\s+|\s+$//g; $s } split /:/, $part;
        $name =~ s/[^A-Za-z0-9_]//g;
        next if $name eq '' || $name !~ $IDENT || $SKIP_COLUMNS{ lc $name } || $seen{ lc $name }++;
        my $options;
        # enum(low|medium|high): a dropdown limited to these values (letters, digits, space, _ . -)
        if (($type // '') =~ /\Aenum\((.*)\)\z/i) {
            my %dup;
            $options = [ grep { length && !$dup{$_}++ } map { my $o = $_; $o =~ s/^\s+|\s+$//g; $o } split /\|/, $1 ];
            die "enum options may only use letters, digits, spaces, _ . and -: '$type'\n"
                if grep { !/\A[A-Za-z0-9_. -]+\z/ } @$options;
            die "enum needs at least one option, e.g. status:enum(open|closed)\n" unless @$options;
            $type = 'enum';
        }
        $type = lc($type || 'string');
        $type = 'string' unless $FIELD_TYPE{$type};
        push @out, {
            name     => $name,
            type     => $type,
            label    => _label($name),
            required => lc($flag // '') eq 'nullable' ? 0 : 1,
            ($options ? (options => $options) : ()),
        };
    }
    return \@out;
}

# Writes the page; returns { path, component, table, route, fields, singular, plural, guessed_fields }
sub generate_crud ($class, $model, %opts) {
    my $pages_dir = $opts{pages_dir} // die "generate_crud: pages_dir is required\n";
    my ($singular, $table, $fields, $guessed, $kept) = $class->introspect($model, $opts{fields});

    my $plural      = _pluralize($singular);
    my $slug        = _snake($singular);
    my $plural_slug = _snake($plural);
    (my $file_slug  = $plural_slug) =~ tr/_/-/;
    my %names = (
        component => $plural,
        list_fn   => "list_$plural_slug",
        save_fn   => "save_$slug",
        delete_fn => "delete_$slug",
    );
    for my $n (values %names, $table, map { $_->{name} } @$fields) {
        die "Invalid identifier '$n' for a generated CRUD page\n" unless $n =~ $IDENT;
    }

    my $path = File::Spec->catfile($pages_dir, "$file_slug.lynp");
    die "CRUD page already exists: $path (pass --force to overwrite)\n" if -e $path && !$opts{overwrite};

    my $source = $class->render(
        %names,
        singular => $singular,
        plural   => $plural,
        title    => _words($plural),
        noun     => lc(_words($singular)),
        nouns    => lc(_words($plural)),
        model    => $model,
        table    => $table,
        fields   => $fields,
        kept     => $kept,
        virtual  => $opts{virtual} ? 1 : 0,
        auth     => $opts{auth} ? 1 : 0,
    );

    # The page must compile (as .lynp and as Perl) before it is written
    my $compiled = Lyn::Compiler::FileCompiler->compile_source($source, file => $path);
    {
        no strict 'refs';
        local $@;
        # Checked in a throwaway package, so a later regeneration in the same process redefines nothing
        (my $code = $compiled->{perl_code}) =~ s{^package [\w:]+;}{"package Lyn::Ui::Scaffold::Check_" . int(rand(1e9)) . ";"}me;
        my $ok = eval $code;
        die "Generated CRUD page does not compile: $@" unless $ok;
    }

    make_path($pages_dir) unless -d $pages_dir;
    # The template is already UTF-8 bytes (▲ ✕): write them as they are
    open my $fh, '>:raw', $path or die "Cannot write $path: $!\n";
    print {$fh} $source;
    close $fh or die "Cannot write $path: $!\n";

    return {
        path      => $path,
        component => $names{component},
        table     => $table,
        route     => "/$file_slug",
        fields    => $fields,
        singular  => $singular,
        plural    => $plural,
        guessed_fields => $guessed ? 1 : 0,
    };
}

# ($singular, $table, $fields, $guessed, $kept) from a model name or class, an explicit field list, or the database schema.
# $kept: [name, whether a new row needs it] of each column that is left out
sub introspect ($class, $model, $explicit = undef) {
    my $raw = $model // '';
    (my $short = $raw) =~ s/\A.*:://;
    die "Invalid model name: '$raw' (use letters, digits and _, e.g. Task or BlogPost)\n"
        unless $short =~ /\A[A-Za-z][A-Za-z0-9_]*\z/ && $raw =~ /\A[A-Za-z0-9_:]+\z/;
    my $singular = ucfirst $short;
    my $table    = _snake(_pluralize($singular));
    my %hidden;

    # A loaded Lyn::Db::Model subclass names its own table
    if ($raw =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)+\z/ && $raw->can('table_name')) {
        my $t = eval { $raw->table_name };
        $table = $t if defined($t) && $t =~ $IDENT;
        %hidden = map { $_ => 1 } $raw->can('hidden') ? eval { $raw->hidden } : ();
    }

    my @kept;
    my $fields = $explicit;
    unless (ref($explicit) eq 'ARRAY' && @$explicit) {
        my $columns = _schema_fields($table);
        @kept   = map { [ $_->{name}, $_->{required} && !$_->{has_default} ] } grep { _kept_off($_->{name}) } @$columns;
        $fields = [ grep { !_kept_off($_->{name}) && !$hidden{ $_->{name} } } @$columns ];
        delete $_->{has_default} for @$fields;
        die "The columns of '$table' hold secrets or rights by their names (" . join(', ', map { $_->[0] } @kept) . "): name the ones the page shows with --fields\n"
            if @kept && !@$fields;
    }
    my $guessed = @$fields ? 0 : 1;
    $fields = [
        { name => 'name',   type => 'string', label => 'Name',   required => 1 },
        { name => 'status', type => 'string', label => 'Status', required => 0 },
    ] if $guessed;
    return ($singular, $table, $fields, $guessed, \@kept);
}

# Columns of an existing table on the default Lyn::Db connection (none when there is no connection or table)
sub _schema_fields ($table) {
    return [] unless $INC{'Lyn/Db.pm'} || eval { require Lyn::Db; 1 };
    my $db = eval { Lyn::Db->connection } or return [];
    my $cols = eval { $db->query('PRAGMA table_info(' . $db->quote_ident($table) . ')') } // [];
    my @out;
    if (ref($cols) eq 'ARRAY' && @$cols) {
        for my $c (@$cols) {
            my $name = $c->{name} // next;
            next if $c->{pk} || $SKIP_COLUMNS{ lc $name } || $name !~ $IDENT;
            push @out, {
                name     => $name,
                type     => _sql_type($c->{type} // '', $name),
                label    => _label($name),
                required => $c->{notnull} ? 1 : 0,
                has_default => defined($c->{dflt_value}) ? 1 : 0,
            };
        }
        return \@out;
    }
    # Not SQLite: the keys of one row are all we can learn
    my $row = eval { $db->query_one('SELECT * FROM ' . $db->quote_ident($table) . ' LIMIT 1') };
    return [] unless ref($row) eq 'HASH';
    return [ map { { name => $_, type => 'string', label => _label($_), required => 0 } }
             grep { !$SKIP_COLUMNS{ lc $_ } && $_ =~ $IDENT } sort keys %$row ];
}

# Plain TEXT is SQLite's everyday string type: only long-text names (notes, description, body...) or
# long-text types get a textarea
sub _sql_type ($t, $name = '') {
    $t = lc $t;
    return 'text' if $t =~ /clob|mediumtext|longtext/;
    return 'int'   if $t =~ /int/;
    return 'float' if $t =~ /real|floa|doub|dec|numeric/;
    return 'bool'  if $t =~ /bool/;
    return 'text'  if $t =~ /text/ && $name =~ /desc|note|body|content|bio|summary|comment|message|detail|text/i;
    return 'string';
}

# A comment that names the columns the page leaves out
sub _kept_note ($kept, $save_fn) {
    return '' unless @{ $kept // [] };
    # (a name can hold anything, so only what is safe in a comment is written)
    my $names = join ', ', map { ($_->[0] =~ s/[^A-Za-z0-9_ ]+/_/gr) . ($_->[1] ? " (can't be empty)" : '') } @$kept;
    return "    # Left out, as they hold secrets or rights: $names.\n"
        . (grep({ $_->[1] } @$kept) ? "    # A new row needs a value for what can't be empty: set it in $save_fn().\n" : '');
}

# Category -> Categories, Box -> Boxes, Address -> Addresses, News -> News, Task -> Tasks
sub _pluralize ($w) {
    return substr($w, 0, -1) . 'ies' if $w =~ /[^aeiou]y\z/i;
    return $w . 'es'                 if $w =~ /(?:x|z|ch|sh|ss)\z/i;
    return $w                        if $w =~ /s\z/i;
    return $w . 's';
}

sub _snake ($w) {
    (my $s = $w) =~ s/(?<=[a-z0-9])([A-Z])/_$1/g;
    return lc $s;
}

sub _words ($w) {
    (my $s = $w) =~ s/(?<=[a-z0-9])([A-Z])/ $1/g;
    $s =~ tr/_/ /;
    return $s;
}

sub _label ($name) {
    return join ' ', map { ucfirst lc } grep { length } split /_+/, $name;
}

sub _is_bool ($f) { return $f->{type} =~ /\Abool/ ? 1 : 0 }

sub _q ($s) {
    $s //= '';
    $s =~ s/\\/\\\\/g;
    $s =~ s/'/\\'/g;
    $s =~ s/[\r\n\t]/ /g;
    return "'$s'";
}

my %RULE = (int => 'int', integer => 'int', float => 'numeric', number => 'numeric',
            bool => 'bool', boolean => 'bool', email => 'email');
my %INPUT = (int => 'number', integer => 'number', float => 'number', number => 'number', email => 'email',
             bool => 'checkbox', boolean => 'checkbox', text => 'textarea', enum => 'select');

sub render ($class, %a) {
    my $fields = $a{fields};
    my @names  = map { $_->{name} } @$fields;
    my @search = map { $_->{name} } grep { $_->{type} =~ /\A(?:string|text|email|enum)\z/ } @$fields;
    my $per    = $a{virtual} ? 500 : 15;
    my $auth   = $a{auth} ? "auth();\n" : '';

    my $cols_q   = join(', ', map { _q($_) } @names);
    my $search_q = join(', ', map { _q($_) } @search);
    my $rules    = join("\n", map {
        my $f = $_;
        # A checkbox is never "required": unticked means 0
        my @r = ($f->{required} && !_is_bool($f) ? 'required' : 'nullable');
        push @r, $RULE{ $f->{type} } if $RULE{ $f->{type} };
        push @r, 'in:' . join(',', @{ $f->{options} }) if $f->{type} eq 'enum' && $f->{options};
        '            ' . _q($f->{name}) . ' => ' . _q(join('|', @r)) . ','
    } @$fields);
    my $labels   = join(', ', map { _q($_->{name}) . ' => ' . _q($_->{label}) } @$fields);
    my $bools    = join(', ', map { _q($_->{name}) } grep { $_->{type} =~ /\Abool/ } @$fields);
    my $optional = join(', ', map { _q($_->{name}) } grep { !$_->{required} } @$fields);
    my $columns  = join("\n", map {
        my $f = $_;
        '        { key => ' . _q($f->{name}) . ', label => ' . _q($f->{label})
            . ', input => ' . _q($INPUT{ $f->{type} } // 'text') . ', required => ' . ($f->{required} && !_is_bool($f) ? 1 : 0)
            . ($f->{options} ? ', options => [' . join(', ', map { _q($_) } @{ $f->{options} }) . ']' : '') . ' },'
    } @$fields);

    my $mode_note = $a{virtual}
        ? "# Virtual mode: up to $per rows load at once and only the visible ones are rendered."
        : "# Paginated mode: search, sorting and paging run in SQL, $per rows per page.";

    my $src = <<'LYNP';
# __TITLE__: create, read, update and delete rows of the `__TABLE__` table.
# Generated by `lynp make:crud __MODEL__`. The file is yours to edit.
__MODE_NOTE__
#
#   __LIST_FN__: search, sort and page on the server
#   __SAVE_FN__: validate the form, then insert or update
#   __DELETE_FN__: delete one row by id

__AUTH__sub __LIST_FN__($search = '', $sort_by = 'id', $sort_dir = 'desc', $page = 1, $per_page = __PER__) {
    my @columns = ('id', __COLS_Q__);
    my @search  = (__SEARCH_Q__);
    my $col = (grep { $_ eq ($sort_by // '') } @columns) ? $sort_by : 'id';
    my $dir = lc($sort_dir // '') eq 'asc' ? 'ASC' : 'DESC';
    # Arguments come from the browser: anything but digits falls back to the default
    $per_page = ($per_page // '') =~ /\A\d+\z/ ? int($per_page) : __PER__;
    $per_page = 1   if $per_page < 1;
    $per_page = 500 if $per_page > 500;

    my $db    = Db->connection;
    my $table = $db->quote_ident('__TABLE__');

    # Filters: each entry of @where is one SQL condition with `?` placeholders; its values go in @params
    my (@where, @params);
    my $needle = trim($search // '');
    if (length($needle) && @search) {
        push @where, '(' . join(' OR ', map { $db->quote_ident($_) . ' LIKE ?' } @search) . ')';
        push @params, ("%$needle%") x scalar(@search);
    }
    # Add your own, e.g. only the signed-in user's rows:
    #   push @where, 'user_id = ?';
    #   push @params, Auth->user->{id};
    my $where = @where ? ' WHERE ' . join(' AND ', @where) : '';

    my $count = $db->query_one("SELECT COUNT(*) AS n FROM $table$where", \@params) // {};
    my $total = int($count->{n} // 0);
    my $last_page = $total > 0 ? int(($total + $per_page - 1) / $per_page) : 1;
    my $current = ($page // '') =~ /\A\d+\z/ ? int($page) : 1;
    $current = 1          if $current < 1;
    $current = $last_page if $current > $last_page;
    my $offset = ($current - 1) * $per_page;
    my $shown = join ', ', map { $db->quote_ident($_) } @columns;    # (only what the page shows goes to the browser)
    my $items = $db->query(
        "SELECT $shown FROM $table$where ORDER BY " . $db->quote_ident($col) . " $dir LIMIT $per_page OFFSET $offset",
        \@params,
    );
    # Whole numbers that JavaScript would round go to the browser as text, digit by digit
    for my $row (@{$items}) {
        for my $name (keys %{$row}) {
            my $text = $row->{$name};
            $row->{$name} = "$text" if defined($text) && $text =~ /\A-?\d{16,}\z/ && abs($text) > 9007199254740991;
        }
    }
    return { items => $items, total => $total, page => $current, last_page => $last_page };
}

__AUTH__rate_limit(max => 60, per => 60);
sub __SAVE_FN__($input = {}) {
    $input = {} unless ref($input) eq 'HASH';
    my %labels = (__LABELS__);
    # Only the fields below are written: any other key in $input is ignored
    my $clean = eval {
        validate($input, {
__RULES__
        });
    };
    if (my $err = $@) {
        die $err unless ref($err) && $err->isa('Lyn::ValidationError');
        my $errors = $err->errors;
        # "title is required" -> "Title is required."
        my $msg = join(' ', map {
            my $m = $errors->{$_};
            substr($m, 0, length($_)) = ($labels{$_} // $_) if index($m, $_) == 0;
            ucfirst($m) . '.';
        } grep { exists $errors->{$_} } (__COLS_Q__));
        die Lyn::ValidationError->new($msg, errors => $errors);
    }
__BOOL_LOOP__
__OPTIONAL_LOOP__
    # The id is a number or text, as __LIST_FN__() gave it; a new row has none
    my $id = $input->{id};
    die Lyn::RpcError->new('The id must be a number or text', 422) if ref($id);
    if (defined($id) && length($id)) {
        my $row = Db->table('__TABLE__')->select(__COLS_Q__)->where('id', $id)->first;
        die Lyn::RpcError->new("Not saved: there is no #$id any more", 409) unless $row;
        # What nobody changed stays as it is in the table
        my %changed = map { $_ => $clean->{$_} }
            grep { defined($clean->{$_}) != defined($row->{$_}) || ($clean->{$_} // '') ne ($row->{$_} // '') } keys %{$clean};
        if (%changed) {
            my $rows = Db->table('__TABLE__')->where('id', $id)->update_count(\%changed);
            die Lyn::RpcError->new("Not saved: the database left #$id as it was", 409) if defined($rows) && $rows == 0;
        }
        return { %{$clean}, id => $id };
    }
    my $new_id = Db->table('__TABLE__')->insert($clean);
    die Lyn::RpcError->new("Not saved: the database didn't take the new row", 409) unless defined $new_id;
    return { %{$clean}, id => $new_id };
}

__AUTH__rate_limit(max => 30, per => 60);
sub __DELETE_FN__($id = undef) {
    die Lyn::RpcError->new('Not deleted: which row?', 422) if !defined($id) || ref($id);
    my $rows = Db->table('__TABLE__')->where('id', $id)->delete_count;
    die Lyn::RpcError->new("Not deleted: there is no #$id any more, or the database keeps it", 409) if defined($rows) && $rows == 0;
    return 1;
}

__AUTH__sub __COMPONENT__() {
    Page->title('__TITLE__');
    # One entry per field, used by the form and the table. Change a label here, or add
    # `in_table => 0` to keep a field in the form but out of the table.
__KEPT_NOTE__    my $columns = [
__COLUMNS__
    ];
    my $table_columns = [ grep { $_->{in_table} // 1 } @{$columns} ];
    my $per_page = __PER__;   # __PER_NOTE__
    my $first = __LIST_FN__('', 'id', 'desc', 1, $per_page);

    my $items      = state($first->{items});
    my $total      = state($first->{total});
    my $page       = state($first->{page});
    my $last_page  = state($first->{last_page});
    my $search     = state('');
    my $sort_by    = state('id');
    my $sort_dir   = state('desc');
    my $show_form  = state(0);
    my $editing_id = state(undef);   # the row being changed, or undef for a new one
    my $draft      = state({});
    my $error      = state('');
    my $confirm_id = state(undef);  # the row whose Delete button asks "Really delete?"
__V_STATE__
    my $reload = sub ($to_page) {
        my $res = __LIST_FN__($search, $sort_by, $sort_dir, $to_page, $per_page);
        $items     = $res->{items};
        $total     = $res->{total};
        $page      = $res->{page};
        $last_page = $res->{last_page};
    };

    return (
        <main style="max-width:1040px;margin:32px auto;padding:0 16px;font:14px/1.5 ui-sans-serif,system-ui,sans-serif">
            <section style="border:1px solid #e2e8f0;border-radius:10px;overflow:hidden;background:#fff;color:#0f172a">
                <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding:14px 16px;border-bottom:1px solid #e2e8f0;background:#f8fafc">
                    <h1 style="margin:0;font-size:18px">__TITLE__</h1>
                    <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
                        <input type="search"
                               value={$search}
                               placeholder="Search __NOUNS__..."
                               onInput={sub ($e) { $search = $e->target->value; $reload->(1); }}
                               style="padding:6px 10px;border:1px solid #cbd5e1;border-radius:6px;font:13px inherit;min-width:200px" />
                        <button onClick={sub { $editing_id = undef; $draft = {}; $error = ''; $show_form = 1; }}
                                style="padding:7px 13px;border:none;border-radius:6px;background:#10b981;color:#fff;font-weight:600;cursor:pointer">+ New __NOUN__</button>
                    </div>
                </div>

                {length($error) ? <p style="color:#dc2626;margin:0;padding:10px 16px;font-size:13px">{$error}</p> : ''}
                {$show_form ? (
                    <div style="padding:14px 16px;border-bottom:1px solid #e2e8f0;background:#f0fdf4">
                        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
                            <strong>{defined($editing_id) ? 'Edit __NOUN__ #' . $editing_id : 'New __NOUN__'}</strong>
                            <button onClick={sub { $show_form = 0; }} aria-label="Close" style="background:none;border:none;cursor:pointer;color:#64748b">✕</button>
                        </div>
                        <div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:10px;margin-bottom:12px">
                            {map {
                                my $col = $_;
                                <label style="display:flex;flex-direction:column;gap:4px;font-size:12px;color:#334155">
                                    <span>{$col->{label}}{$col->{required} ? ' *' : ''}</span>
                                    {$col->{input} eq 'checkbox'
                                        ? <input type="checkbox"
                                                 checked={$draft->{ $col->{key} } ? 1 : 0}
                                                 onChange={sub ($e) { $draft->{ $col->{key} } = $e->target->checked ? 1 : 0; }} />
                                        : $col->{input} eq 'select'
                                            ? <select onChange={sub ($e) { $draft->{ $col->{key} } = $e->target->value; }}
                                                      style="padding:6px 8px;border:1px solid #cbd5e1;border-radius:6px;font:13px inherit;background:#fff">
                                                <option value="">Choose...</option>
                                                {map {
                                                    my $opt = $_;
                                                    <option value={$opt} selected={($draft->{ $col->{key} } // '') eq $opt ? 1 : 0}>{$opt}</option>
                                                } @{$col->{options}}}
                                              </select>
                                        : $col->{input} eq 'textarea'
                                            ? <textarea value={$draft->{ $col->{key} } // ''}
                                                        onInput={sub ($e) { $draft->{ $col->{key} } = $e->target->value; }}
                                                        style="padding:6px 8px;border:1px solid #cbd5e1;border-radius:6px;font:13px inherit;background:#fff;min-height:60px"></textarea>
                                            : <input type={$col->{input}}
                                                     value={$draft->{ $col->{key} } // ''}
                                                     onInput={sub ($e) { $draft->{ $col->{key} } = $e->target->value; }}
                                                     style="padding:6px 8px;border:1px solid #cbd5e1;border-radius:6px;font:13px inherit;background:#fff" />}
                                </label>
                            } @{$columns}}
                        </div>
                        <div style="display:flex;gap:8px">
                            <button onClick={sub {
                                        my $payload = { %{$draft} };
                                        $payload->{id} = $editing_id if defined($editing_id);
                                        eval { __SAVE_FN__($payload); };
                                        if ($@) {
                                            $error = $@;
                                            return;
                                        }
                                        $show_form = 0;
                                        $error = '';
                                        $reload->($page);
                                    }}
                                    style="padding:7px 14px;border:none;border-radius:6px;background:#10b981;color:#fff;font-weight:600;cursor:pointer">Save</button>
                            <button onClick={sub { $show_form = 0; }} style="padding:7px 12px;border:1px solid #cbd5e1;border-radius:6px;background:#fff;cursor:pointer">Cancel</button>
                        </div>
                    </div>
                ) : ''}

__BODY__
            </section>
        </main>
    );
}
LYNP

    my $actions = <<'JSX';
<button onClick={sub { $editing_id = $row->{id}; $draft = { %{$row} }; $error = ''; $show_form = 1; }}
                                                style="padding:4px 9px;border:1px solid #cbd5e1;border-radius:5px;background:#fff;cursor:pointer;margin-right:6px">Edit</button>
                                        <button onClick={sub {
                                                    my $id = $row->{id};
                                                    # First click asks, second click deletes
                                                    if (($confirm_id // '') ne $id) {
                                                        $confirm_id = $id;
                                                        return;
                                                    }
                                                    $confirm_id = undef;
                                                    eval { __DELETE_FN__($id); };
                                                    $error = $@ ? $@ : '';
                                                    $reload->($page);
                                                }}
                                                style="padding:4px 9px;border:1px solid #fecdd3;border-radius:5px;background:#fff1f2;color:#be123c;cursor:pointer">{($confirm_id // '') eq $row->{id} ? 'Really delete?' : 'Delete'}</button>
JSX

    my $body;
    if ($a{virtual}) {
        $body = <<'JSX';
                <div style="display:flex;padding:8px 14px;border-bottom:1px solid #e2e8f0;background:#f8fafc;font-weight:600;color:#475569;font-size:13px">
                    <div style="width:64px">ID</div>
                    {map {
                        my $col = $_;
                        <div style="flex:1">{$col->{label}}</div>
                    } @{$table_columns}}
                    <div style="width:130px;text-align:right">Actions</div>
                </div>
                <div onScroll={sub ($e) { $v_top = int($e->target->scrollTop / 42); }}
                     style="height:420px;overflow-y:auto;position:relative">
                    <div style={'height:' . (scalar(@{$items}) * 42) . 'px;position:relative'}>
                        <div style={'transform:translateY(' . (max(0, $v_top - 5) * 42) . 'px)'}>
                            {map {
                                my $row = $_;
                                <div style="height:42px;display:flex;align-items:center;padding:0 14px;border-bottom:1px solid #f1f5f9;font-size:13px">
                                    <div style="width:64px;color:#64748b">#{$row->{id}}</div>
                                    {map {
                                        my $col = $_;
                                        <div style="flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">{$row->{ $col->{key} } // ''}</div>
                                    } @{$table_columns}}
                                    <div style="width:130px;text-align:right">
                                        __ACTIONS__
                                    </div>
                                </div>
                            } @{slice($items, max(0, $v_top - 5), 22)}}
                        </div>
                    </div>
                </div>
                <div style="padding:10px 16px;border-top:1px solid #e2e8f0;background:#f8fafc;font-size:13px;color:#64748b">
                    {scalar(@{$items}) < $total ? 'Showing the first ' . scalar(@{$items}) . ' of ' . $total : $total . ' total'}
                </div>
JSX
    } else {
        $body = <<'JSX';
                <div style="overflow-x:auto">
                    <table style="width:100%;border-collapse:collapse;font-size:13px">
                        <thead>
                            <tr style="background:#f8fafc;border-bottom:1px solid #e2e8f0">
                                <th onClick={sub { $sort_dir = ($sort_by eq 'id' && $sort_dir eq 'asc') ? 'desc' : 'asc'; $sort_by = 'id'; $reload->(1); }}
                                    style="padding:10px 14px;text-align:left;cursor:pointer;user-select:none;color:#475569">ID{$sort_by eq 'id' ? ($sort_dir eq 'asc' ? ' ▲' : ' ▼') : ''}</th>
                                {map {
                                    my $col = $_;
                                    <th onClick={sub { $sort_dir = ($sort_by eq $col->{key} && $sort_dir eq 'asc') ? 'desc' : 'asc'; $sort_by = $col->{key}; $reload->(1); }}
                                        style="padding:10px 14px;text-align:left;cursor:pointer;user-select:none;color:#475569">{$col->{label}}{$sort_by eq $col->{key} ? ($sort_dir eq 'asc' ? ' ▲' : ' ▼') : ''}</th>
                                } @{$table_columns}}
                                <th style="padding:10px 14px;text-align:right;color:#475569">Actions</th>
                            </tr>
                        </thead>
                        <tbody>
                            {scalar(@{$items}) == 0
                                ? <tr><td colspan={scalar(@{$table_columns}) + 2} style="padding:24px;text-align:center;color:#64748b">No __NOUNS__ found.</td></tr>
                                : map {
                                    my $row = $_;
                                    <tr style="border-bottom:1px solid #f1f5f9">
                                        <td style="padding:10px 14px;color:#64748b">#{$row->{id}}</td>
                                        {map {
                                            my $col = $_;
                                            <td style="padding:10px 14px">{$row->{ $col->{key} } // ''}</td>
                                        } @{$table_columns}}
                                        <td style="padding:10px 14px;text-align:right;white-space:nowrap">
                                        __ACTIONS__
                                        </td>
                                    </tr>
                                } @{$items}}
                        </tbody>
                    </table>
                </div>
                <div style="display:flex;align-items:center;justify-content:space-between;padding:10px 16px;border-top:1px solid #e2e8f0;background:#f8fafc;font-size:13px">
                    <span style="color:#64748b">{$total} total</span>
                    <div style="display:flex;gap:8px;align-items:center">
                        <button disabled={$page <= 1} onClick={sub { $reload->($page - 1); }}
                                style="padding:5px 10px;border:1px solid #cbd5e1;border-radius:6px;background:#fff;cursor:pointer">Prev</button>
                        <span>Page <strong>{$page}</strong> / {$last_page}</span>
                        <button disabled={$page >= $last_page} onClick={sub { $reload->($page + 1); }}
                                style="padding:5px 10px;border:1px solid #cbd5e1;border-radius:6px;background:#fff;cursor:pointer">Next</button>
                    </div>
                </div>
JSX
    }
    $body =~ s/__ACTIONS__/$actions/;
    $body =~ s/\n\z//;

    my %sub = (
        __BODY__      => $body,
        __TITLE__     => $a{title},
        __TABLE__     => $a{table},
        __MODEL__     => $a{model},
        __MODE_NOTE__ => $mode_note,
        __LIST_FN__   => $a{list_fn},
        __SAVE_FN__   => $a{save_fn},
        __DELETE_FN__ => $a{delete_fn},
        __COMPONENT__ => $a{component},
        __AUTH__      => $auth,
        __PER__       => $per,
        __PER_NOTE__  => $a{virtual} ? 'rows loaded at once (at most 500); only the visible ones are drawn' : 'rows per page (at most 500)',
        __KEPT_NOTE__ => _kept_note($a{kept}, $a{save_fn}),
        __COLS_Q__    => $cols_q,
        __SEARCH_Q__  => $search_q,
        __RULES__     => $rules,
        __LABELS__    => $labels,
        __BOOL_LOOP__ => length($bools)
            ? "    # Checkboxes arrive as 1/0, true/false or on/off; an unticked or missing one is 0\n"
              . "    for my \$f ($bools) {\n"
              . "        \$clean->{\$f} = (defined(\$clean->{\$f}) && \$clean->{\$f} =~ /\\A(?:1|true|on|yes)\\z/i) ? 1 : 0;\n"
              . "    }\n"
            : '',
        __OPTIONAL_LOOP__ => length($optional)
            ? "    # An optional field left empty is stored as NULL\n"
              . "    for my \$f ($optional) {\n"
              . "        \$clean->{\$f} = undef if exists(\$clean->{\$f}) && defined(\$clean->{\$f}) && \$clean->{\$f} eq '';\n"
              . "    }\n"
            : '',
        __COLUMNS__   => $columns,
        __NOUN__      => $a{noun},
        __NOUNS__     => $a{nouns},
        __V_STATE__   => $a{virtual} ? "    my \$v_top      = state(0);\n" : '',
    );
    # __BODY__ first: it carries placeholders of its own
    $src =~ s/__BODY__/$sub{__BODY__}/;
    $src =~ s/(__[A-Z_]+__)/exists $sub{$1} ? $sub{$1} : $1/ge;
    $src =~ s/\n{3,}/\n\n/g;
    return $src;
}

1;
