package Lyn::Db;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use IPC::Open3;
use Symbol qw(gensym);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP qw(decode_json);
use POSIX qw(strftime);
use Lyn::Runtime::LiveHub;

our %FACTORIES;
our %CONNECTIONS;

sub register ($class, $name = 'default', $factory = undef) {
    if (ref($name) eq 'CODE' && !defined $factory) {
        $factory = $name;
        $name    = 'default';
    }
    $FACTORIES{$name} = $factory;
    delete $CONNECTIONS{$name};
    return 1;
}

sub connect ($class, $path = ':memory:', %opts) {
    my $name   = $opts{name} // 'default';
    my $native = $opts{dbh}  // $opts{native};
    my $driver = defined($native) ? 'dbi' : 'sqlite_cli';
    $CONNECTIONS{$name} = Lyn::Db::Connection->new(
        driver => $driver,
        path   => $path,
        wal    => $opts{wal} ? 1 : 0,
        native => $native,
    );
    return $CONNECTIONS{$name};
}

sub has_connection ($class, $name = 'default') {
    return (exists($CONNECTIONS{$name}) || exists($FACTORIES{$name})) ? 1 : 0;
}

sub connection ($class, $name = 'default') {
    return $CONNECTIONS{$name} if exists $CONNECTIONS{$name};
    if (exists $FACTORIES{$name}) {
        return $CONNECTIONS{$name} = $FACTORIES{$name}->();
    }
    die "No Lyn::Db connection registered for '$name'";
}

sub table ($class, $table_name, $conn_name = 'default') {
    return $class->connection($conn_name)->table($table_name);
}

sub has_table ($class, $table_name, $conn_name = 'default') {
    return 0 unless $class->has_connection($conn_name);
    my $conn = eval { $class->connection($conn_name) };
    return 0 unless $conn;
    return $conn->has_table($table_name);
}

sub columns ($class, $table_name, $conn_name = 'default') {
    return [] unless $class->has_connection($conn_name);
    my $conn = eval { $class->connection($conn_name) };
    return [] unless $conn;
    return $conn->columns($table_name);
}

sub reset ($class) {
    %FACTORIES   = ();
    %CONNECTIONS = ();
    return 1;
}

package Lyn::Db::Connection;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use IPC::Open3;
use Symbol qw(gensym);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP qw(decode_json);

sub new ($class, %opts) {
    my $path = $opts{path} // ':memory:';
    my $driver = $opts{driver} // 'sqlite_cli';
    if ($driver eq 'sqlite_cli' && $path ne ':memory:') {
        my $dir = dirname($path);
        make_path($dir) unless -d $dir;
    }
    return bless {
        driver      => $driver,
        path        => $path,
        wal         => $opts{wal} ? 1 : 0,
        native      => $opts{native},
        wal_applied => 0,
    }, $class;
}

sub driver ($self) { $self->{driver} }
sub path ($self)   { $self->{path} }

sub quote_ident ($self, $name) {
    my $clean = "$name";
    $clean =~ s/[^A-Za-z0-9_]//g;
    return qq{"$clean"};
}

# Values are inlined for the sqlite3 CLI driver, which reads SQL line by line as C strings. A quoted literal
# is not safe there: a NUL byte truncates the line (dropping the closing quote) and a newline lets the next
# line start a sqlite3 dot-command such as `.shell`. Text is therefore emitted as a hex blob cast to TEXT,
# so no quote, newline or NUL from user data ever reaches the CLI.
sub quote_val ($self, $val) {
    return 'NULL' unless defined $val;
    if (ref($val) eq 'JSON::PP::Boolean') {
        return $val ? '1' : '0';
    }
    my $s = "$val";
    return $s if $s =~ /\A-?(?:0|[1-9][0-9]{0,17})(?:\.[0-9]{1,17})?\z/;
    utf8::encode($s) if utf8::is_utf8($s);
    return "CAST(X'" . unpack('H*', $s) . "' AS TEXT)";
}

sub _interpolate ($self, $sql, $params = []) {
    return $sql unless $params && @$params;
    my $idx = 0;
    my $out = $sql;
    $out =~ s/\?/
        $idx >= @$params
            ? die("Not enough bind parameters for SQL statement\n")
            : $self->quote_val($params->[$idx++])
    /ge;
    return $out;
}

sub _ensure_wal ($self) {
    return unless $self->{wal} && !$self->{wal_applied} && $self->{path} ne ':memory:';
    $self->{wal_applied} = 1;
    $self->_run_sqlite_cli('PRAGMA journal_mode = WAL;', 0);
}

my $SQLITE_FLAGS;

# `-safe` (sqlite3 >= 3.37) disables .shell/.system/.load/ATTACH-style escapes; `-bail` stops at the
# first error. Probed once per process so older CLIs keep working.
sub _sqlite_flags ($class) {
    return @$SQLITE_FLAGS if $SQLITE_FLAGS;
    my @flags = ('-batch', '-bail');
    my $out = eval {
        my $err = Symbol::gensym();
        my $pid = IPC::Open3::open3(my $in, my $o, $err, 'sqlite3', '-safe', ':memory:');
        print $in "SELECT 1;\n";
        close $in;
        local $/;
        my $r = <$o> // '';
        waitpid($pid, 0);
        ($? >> 8) == 0 ? $r : '';
    } // '';
    push @flags, '-safe' if $out =~ /\A1\s*\z/;
    $SQLITE_FLAGS = \@flags;
    return @flags;
}

sub _run_sqlite_cli ($self, $sql, $as_json) {
    my @cmd = ('sqlite3', __PACKAGE__->_sqlite_flags);
    push @cmd, '-json' if $as_json;
    my $path = $self->{path};
    # A path starting with `-` would be parsed as a CLI option
    $path = "./$path" if $path =~ /\A-/;
    push @cmd, $path;

    my $err_fh = gensym;
    my $pid = open3(my $in_fh, my $out_fh, $err_fh, @cmd);
    binmode($in_fh,  ':encoding(UTF-8)');
    binmode($out_fh, ':raw');
    binmode($err_fh, ':encoding(UTF-8)');

    print $in_fh "$sql\n";
    close $in_fh;

    local $/;
    my $stdout = <$out_fh> // '';
    my $stderr = <$err_fh> // '';
    close $out_fh;
    close $err_fh;
    waitpid($pid, 0);
    my $exit = $? >> 8;
    if ($exit != 0) {
        # Never echo the interpolated SQL: it contains bound values (passwords, tokens, PII)
        $stderr =~ s/\s+\z//;
        $stderr = substr($stderr, 0, 500) if length($stderr) > 500;
        die "SQLite error: $stderr\n";
    }
    return $stdout;
}

sub execute ($self, $sql, $params = []) {
    if ($self->{native}) {
        my $sth = $self->{native}->prepare($sql);
        $sth->execute(@$params);
        return 1;
    }
    $self->_ensure_wal;
    $self->_run_sqlite_cli($self->_interpolate($sql, $params), 0);
    return 1;
}

sub query ($self, $sql, $params = []) {
    if ($self->{native}) {
        my $sth = $self->{native}->prepare($sql);
        $sth->execute(@$params);
        my @rows;
        while (my $r = $sth->fetchrow_hashref) { push @rows, $r; }
        return \@rows;
    }
    $self->_ensure_wal;
    my $raw = $self->_run_sqlite_cli($self->_interpolate($sql, $params), 1);
    $raw =~ s/^\s+|\s+$//g;
    return [] unless length($raw);
    return decode_json($raw);
}

sub query_one ($self, $sql, $params = []) {
    my $rows = $self->query($sql, $params);
    return $rows->[0];
}

sub table ($self, $name) {
    return Lyn::Db::Query->new($self, $name);
}

sub has_table ($self, $name) {
    return 0 unless defined($name) && length($name);
    my $clean = "$name";
    $clean =~ s/[^A-Za-z0-9_]//g;
    return 0 unless length($clean);
    my $rows = eval {
        $self->query(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;",
            [$clean],
        );
    };
    return (ref($rows) eq 'ARRAY' && @$rows > 0) ? 1 : 0;
}

sub columns ($self, $name) {
    return [] unless defined($name) && length($name);
    my $q = $self->quote_ident($name);
    my $rows = eval { $self->query("PRAGMA table_info($q);") };
    return [] unless ref($rows) eq 'ARRAY';
    return [ map { $_->{name} } grep { ref($_) eq 'HASH' && defined $_->{name} } @$rows ];
}

package Lyn::Db::Query;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

my %ALLOWED_OPS = map { $_ => 1 } ('=', '!=', '<>', '<', '<=', '>', '>=', 'LIKE', 'IN');

sub new ($class, $conn, $table) {
    return bless {
        conn   => $conn,
        table  => $table,
        cols   => ['*'],
        wheres => [],
        params => [],
        orders => [],
        limit  => undef,
        offset => undef,
    }, $class;
}

sub select ($self, @cols) {
    $self->{cols} = [ map { "$_" } @cols ];
    return $self;
}

sub where ($self, $col, $op_or_val, @rest) {
    if (!@rest) {
        push @{ $self->{wheres} }, $self->{conn}->quote_ident($col) . ' = ?';
        push @{ $self->{params} }, $op_or_val;
    } else {
        my $op  = uc($op_or_val);
        $op     = '=' unless $ALLOWED_OPS{$op};
        my $val = $rest[0];
        if ($op eq 'IN' && ref($val) eq 'ARRAY') {
            if (!@$val) {
                push @{ $self->{wheres} }, '1 = 0';
            } else {
                my $qs = join(', ', map { '?' } @$val);
                push @{ $self->{wheres} }, $self->{conn}->quote_ident($col) . " IN ($qs)";
                push @{ $self->{params} }, @$val;
            }
        } else {
            push @{ $self->{wheres} }, $self->{conn}->quote_ident($col) . " $op ?";
            push @{ $self->{params} }, $val;
        }
    }
    return $self;
}

sub where_in ($self, $col, $vals) {
    return $self->where($col, 'IN', ref($vals) eq 'ARRAY' ? $vals : []);
}

sub order_by ($self, $col, $dir = 'ASC') {
    my $d = uc($dir) eq 'DESC' ? 'DESC' : 'ASC';
    push @{ $self->{orders} }, $self->{conn}->quote_ident($col) . " $d";
    return $self;
}

sub limit ($self, $n)  { $self->{limit}  = int($n); return $self; }
sub offset ($self, $n) { $self->{offset} = int($n); return $self; }

sub _select_sql ($self) {
    my $cols = join(', ', map { $_ eq '*' ? '*' : $self->{conn}->quote_ident($_) } @{ $self->{cols} });
    my $sql  = "SELECT $cols FROM " . $self->{conn}->quote_ident($self->{table});
    $sql .= ' WHERE ' . join(' AND ', @{ $self->{wheres} }) if @{ $self->{wheres} };
    $sql .= ' ORDER BY ' . join(', ', @{ $self->{orders} }) if @{ $self->{orders} };
    $sql .= ' LIMIT '  . $self->{limit}  if defined $self->{limit};
    $sql .= ' OFFSET ' . $self->{offset} if defined $self->{offset};
    return $sql;
}

sub get ($self)   { $self->{conn}->query($self->_select_sql, $self->{params}) }
sub first ($self) { $self->limit(1)->get->[0] }

sub count ($self) {
    my $sql = 'SELECT COUNT(*) AS cnt FROM ' . $self->{conn}->quote_ident($self->{table});
    $sql .= ' WHERE ' . join(' AND ', @{ $self->{wheres} }) if @{ $self->{wheres} };
    my $r = $self->{conn}->query_one($sql, $self->{params});
    return $r ? int($r->{cnt}) : 0;
}

sub exists_any ($self) { $self->count > 0 ? 1 : 0 }

sub insert ($self, $attrs) {
    my @keys = sort keys %$attrs;
    my $cols = join(', ', map { $self->{conn}->quote_ident($_) } @keys);
    my $qs   = join(', ', map { '?' } @keys);
    my @vals = map { $attrs->{$_} } @keys;
    my $sql  = 'INSERT INTO ' . $self->{conn}->quote_ident($self->{table}) . " ($cols) VALUES ($qs);";
    if ($self->{conn}->driver eq 'sqlite_cli') {
        my $row = $self->{conn}->query_one("$sql SELECT last_insert_rowid() AS id;", \@vals);
        return $row ? int($row->{id}) : undef;
    }
    $self->{conn}->execute($sql, \@vals);
    return 1;
}

sub update ($self, $attrs) {
    my @keys = sort keys %$attrs;
    my $sets = join(', ', map { $self->{conn}->quote_ident($_) . ' = ?' } @keys);
    my @vals = map { $attrs->{$_} } @keys;
    my $sql  = 'UPDATE ' . $self->{conn}->quote_ident($self->{table}) . " SET $sets";
    $sql .= ' WHERE ' . join(' AND ', @{ $self->{wheres} }) if @{ $self->{wheres} };
    return $self->{conn}->execute($sql, [ @vals, @{ $self->{params} } ]);
}

sub delete_rows ($self) {
    my $sql = 'DELETE FROM ' . $self->{conn}->quote_ident($self->{table});
    $sql .= ' WHERE ' . join(' AND ', @{ $self->{wheres} }) if @{ $self->{wheres} };
    return $self->{conn}->execute($sql, $self->{params});
}

sub delete_count ($self) {
    my $sql = 'DELETE FROM ' . $self->{conn}->quote_ident($self->{table});
    $sql .= ' WHERE ' . join(' AND ', @{ $self->{wheres} }) if @{ $self->{wheres} };
    if ($self->{conn}->driver eq 'sqlite_cli') {
        my $row = $self->{conn}->query_one("$sql; SELECT changes() AS cnt;", $self->{params});
        return $row ? int($row->{cnt} // 0) : 0;
    }
    my $before = $self->count;
    $self->{conn}->execute($sql, $self->{params});
    return $before;
}

package Lyn::Db::Model;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Lyn::Runtime::LiveHub;

sub table_name ($class)   { die "$class must override table_name()" }
sub live_channel ($class) { undef }

sub query ($class)              { Lyn::Db->table($class->table_name) }
sub all ($class)                { $class->query->get }
sub find ($class, $id)          { $class->query->where('id', $id)->first }
sub where ($class, @args)       { $class->query->where(@args) }

# Mass assignment is closed by default. A model lists the columns create()/update_by_id() may write,
# `sub fillable { qw(title body) }`, or the ones they never may, `sub guarded { qw(id role) }`; with neither,
# they die. Names are compared trimmed, case-folded and without the characters quote_ident() drops, so
# `ROLE` or ` role` can't slip past a guarded `role`.
sub fillable ($class) { return undef }
sub guarded ($class)  { return undef }

sub _norm_col ($name) {
    my $n = lc("$name");
    $n =~ s/[^a-z0-9_]//g;
    return $n;
}

sub _declared (@list) { return !(@list == 1 && !defined $list[0]) }

sub assignable ($class, $attrs) {
    return {} unless ref($attrs) eq 'HASH';
    my @fill  = $class->fillable;
    my @guard = $class->guarded;
    if (_declared(@fill)) {
        my %ok = map { _norm_col($_) => "$_" } @fill;
        my %out;
        for my $k (keys %$attrs) {
            my $canon = $ok{ _norm_col($k) };
            $out{$canon} = $attrs->{$k} if defined $canon;
        }
        return \%out;
    }
    if (_declared(@guard)) {
        my %deny = map { _norm_col($_) => 1 } @guard;
        return { map { $_ => $attrs->{$_} } grep { !$deny{ _norm_col($_) } && length(_norm_col($_)) } keys %$attrs };
    }
    die "$class: mass assignment is closed; declare `sub fillable { qw(...) }` (or `sub guarded { qw(id) }`)\n";
}

sub create ($class, $attrs) {
    my $id = $class->query->insert($class->assignable($attrs));
    $class->_notify('create', $id);
    return defined($id) ? $class->find($id) : $attrs;
}

sub update_by_id ($class, $id, $attrs) {
    $class->query->where('id', $id)->update($class->assignable($attrs));
    $class->_notify('update', $id);
    return $class->find($id);
}

sub destroy ($class, $id) {
    $class->query->where('id', $id)->delete_rows;
    $class->_notify('delete', $id);
    return 1;
}

sub _notify ($class, $action, $id) {
    my $ch = $class->live_channel;
    Lyn::Runtime::LiveHub->global->notify($ch, { action => $action, id => $id }) if defined $ch;
}

package Lyn::Db::Migrator;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use POSIX qw(strftime);

sub new ($class, $conn = undef) {
    return bless { conn => $conn // Lyn::Db->connection }, $class;
}

sub run ($self, $migrations) {
    $self->{conn}->execute('CREATE TABLE IF NOT EXISTS _lyn_migrations (name TEXT PRIMARY KEY, applied_at TEXT NOT NULL);');
    my %done = map { $_->{name} => 1 } @{ $self->{conn}->query('SELECT name FROM _lyn_migrations;') };
    my @ran;
    for my $m (@$migrations) {
        my ($name, $sql) = @$m;
        next if $done{$name};
        $self->{conn}->execute($sql);
        my $ts = strftime('%Y-%m-%dT%H:%M:%SZ', gmtime);
        $self->{conn}->execute('INSERT INTO _lyn_migrations (name, applied_at) VALUES (?, ?);', [ $name, $ts ]);
        push @ran, $name;
    }
    return \@ran;
}

1;
