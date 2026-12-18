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
our @DEFERRED;    # [connection, callback]: after_commit() work held for a transaction begun on the handle directly

sub register ($class, $name = 'default', $factory = undef) {
    if (ref($name) eq 'CODE' && !defined $factory) {
        $factory = $name;
        $name    = 'default';
    }
    $FACTORIES{$name} = $factory;
    delete $CONNECTIONS{$name};
    _database_changed();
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
    _database_changed();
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
    @DEFERRED    = ();
    _database_changed();
    return 1;
}

# What was read from the previous database must not answer for the next one (another test suite, tenant or
# file): Lyn::Permissions caches each user's permissions and whether its tables exist.
sub _database_changed () {
    Lyn::Permissions->forget_database if $INC{'Lyn/Permissions.pm'};
    return;
}

# Runs `$cb->($conn)` in a transaction on the named connection (see Lyn::Db::Connection::transaction).
sub transaction ($class, $cb, $name = 'default') {
    return $class->connection($name)->transaction($cb);
}

# Whether a transaction is open on the named connection: one begun by transaction(), or on the handle directly.
sub in_transaction ($class, $name = 'default') {
    my $conn = $CONNECTIONS{$name} or return 0;
    return $conn->in_transaction;
}

# Runs `$cb` once the data it depends on is committed: after the transaction() it is called in commits (a
# rollback of that transaction, or of the nested transaction() it was registered in, drops it), or now when no
# transaction is open. In a transaction begun on the DBI handle directly, which Lyn can't follow, it waits until
# that has ended, however it ended, and runs on the next after_commit() or flush_deferred().
sub after_commit ($class, $cb, $name = 'default') {
    $class->flush_deferred;
    my $conn = $CONNECTIONS{$name};
    if ($conn && $conn->{tx_depth}) {
        push @{ $conn->{after_commit}{ $conn->{tx_depth} } }, $cb;
    } elsif ($conn && $conn->_driver_in_transaction) {
        push @DEFERRED, [ $conn, $cb ];
    } else {
        $cb->();
    }
    return 1;
}

# Runs the after_commit() callbacks held for transactions begun on a DBI handle directly that have since ended.
# Lyn calls it on every after_commit(); call it yourself in a long-running process that writes in such
# transactions and then sits idle.
sub flush_deferred ($class) {
    return 0 unless @DEFERRED;
    my @pending = @DEFERRED;
    @DEFERRED = ();
    my $ran = 0;
    for my $item (@pending) {
        if ($item->[0]->in_transaction) {
            push @DEFERRED, $item;
            next;
        }
        $ran++;
        eval { $item->[1]->(); 1 } or warn "Lyn::Db: after_commit callback failed: $@";
    }
    return $ran;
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
use Scalar::Util ();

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

# How many transaction() calls are open: 0 outside one, 2 inside a nested one.
sub transaction_level ($self) { $self->{tx_depth} // 0 }

# Lyn's own depth comes first: a driver's "in a transaction" flag can miss a BEGIN that wasn't issued through
# its own API (DBI's AutoCommit stays on after `$dbh->do('BEGIN')` with many drivers).
sub in_transaction ($self) {
    return 1 if $self->{tx_depth};
    return $self->_driver_in_transaction;
}

sub _driver_in_transaction ($self) {
    my $dbh = $self->{native} or return 0;
    return 0 unless Scalar::Util::reftype($dbh) && Scalar::Util::reftype($dbh) eq 'HASH';
    my $ac = eval { $dbh->{AutoCommit} };
    return (defined($ac) && !$ac) ? 1 : 0;
}

# Runs `$cb->($self)` in a transaction and returns its result: committed if it returns, rolled back (and the
# error rethrown) if it dies. Nested calls use SAVEPOINTs, so an inner failure caught by the outer callback only
# undoes the inner work. after_commit() callbacks registered inside run after the outermost COMMIT.
#
# Needs a DBI handle (`Lyn::Db->connect($dsn, dbh => $dbh)`): the sqlite3 CLI driver runs every statement in a
# process of its own, so a transaction can't stay open between them.
sub transaction ($self, $cb) {
    my $dbh = $self->{native}
        or die "Lyn::Db: transaction() needs a DBI connection (Lyn::Db->connect(\$dsn, dbh => \$dbh)); "
             . "the sqlite3 CLI driver runs each statement in its own process\n";
    my $depth = $self->{tx_depth} // 0;
    # Inside a transaction begun on the handle directly, this one is a savepoint in it
    my $savepoint = $depth > 0 || $self->_driver_in_transaction;
    my $sp = "lyn_sp_$depth";
    if ($savepoint) {
        $dbh->do("SAVEPOINT $sp");
    } elsif ($dbh->can('begin_work')) {
        $dbh->begin_work;
    } else {
        $dbh->do('BEGIN');
    }
    $self->{tx_depth} = $depth + 1;

    my $want = wantarray;
    my @result;
    my $ok = eval {
        if ($want) { @result = $cb->($self) } else { $result[0] = $cb->($self) }
        if ($savepoint)                { $dbh->do("RELEASE SAVEPOINT $sp") }
        elsif ($dbh->can('commit'))    { $dbh->commit }
        else                           { $dbh->do('COMMIT') }
        1;
    };
    my $err = $@;
    $self->{tx_depth} = $depth;
    my $callbacks = delete($self->{after_commit}{ $depth + 1 }) // [];

    if (!$ok) {
        # What was to run after this (nested) transaction commits won't: it didn't
        if ($savepoint) {
            eval { $dbh->do("ROLLBACK TO SAVEPOINT $sp"); $dbh->do("RELEASE SAVEPOINT $sp"); 1 };
        } elsif ($dbh->can('rollback')) {
            eval { $dbh->rollback; 1 };
        } else {
            eval { $dbh->do('ROLLBACK'); 1 };
        }
        delete $self->{after_commit} if $depth == 0;
        die $err;
    }

    if ($depth > 0) {
        # A savepoint released: its callbacks now wait for the transaction around it
        push @{ $self->{after_commit}{$depth} }, @$callbacks;
    } elsif ($savepoint) {
        # Released into a transaction begun on the handle directly: wait for that one to end
        push @Lyn::Db::DEFERRED, map { [ $self, $_ ] } @$callbacks;
    } else {
        my $first;
        for my $c (@$callbacks) {
            eval { $c->(); 1 } or ($first //= $@);
        }
        die $first if defined $first;
    }
    return $want ? @result : $result[0];
}

# The SQL dialect: 'sqlite' (the sqlite3 CLI, or DBD::SQLite), 'pg' (DBD::Pg), 'mysql' (DBD::mysql, DBD::MariaDB),
# or 'other' (any other DBI driver: standard SQL and information_schema)
sub dialect ($self) {
    return 'sqlite' unless $self->{native};
    my $name = eval { $self->{native}{Driver}{Name} } // '';
    return $name eq 'SQLite' ? 'sqlite' : $name eq 'Pg' ? 'pg' : $name =~ /\A(?:mysql|MariaDB)\z/ ? 'mysql' : 'other';
}

sub quote_ident ($self, $name) {
    my $clean = "$name";
    $clean =~ s/[^A-Za-z0-9_]//g;
    # (MySQL quotes names with backticks: "name" is a string there, unless ANSI_QUOTES is on)
    return $self->dialect eq 'mysql' ? "`$clean`" : qq{"$clean"};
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
    my ($in_fh, $out_fh);
    # IPC::Open3 reports a sqlite3 that can't be run (not on PATH, not executable) here, in the parent
    my $pid = eval { open3($in_fh, $out_fh, $err_fh, @cmd) }
        or die "Lyn::Db: could not run the sqlite3 command-line tool (install sqlite3, or connect with a DBI handle): "
             . ($@ =~ s/ at \S+ line \d+.*\z//sr) . "\n";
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
        # (the indented lines under the message are a piece of it)
        $stderr =~ s/\n[ \t].*//s;
        $stderr =~ s/\s+\z//;
        $stderr = substr($stderr, 0, 500) if length($stderr) > 500;
        die "SQLite error: $stderr\n";
    }
    return $stdout;
}

# DBI binds every value as text, and SQLite compares text with a number as greater (COUNT(*) > '1' is false):
# numbers Perl holds as numbers are bound as numbers
sub _bind ($self, $sth, $params) {
    return $sth->execute(@$params) unless $sth->can('bind_param') && grep { _is_number($_) } @$params;
    require DBI;
    for my $i (0 .. $#$params) {
        my $v = $params->[$i];
        my $type = !_is_number($v) ? undef : "$v" =~ /\A-?\d{1,18}\z/ ? DBI::SQL_INTEGER() : DBI::SQL_DOUBLE();
        defined($type) ? $sth->bind_param($i + 1, $v, $type) : $sth->bind_param($i + 1, $v);
    }
    return $sth->execute;
}

sub _is_number ($v) {
    return 0 if !defined($v) || ref($v);
    require B;
    my $flags = B::svref_2object(\$v)->FLAGS;
    return ($flags & (B::SVp_IOK() | B::SVp_NOK())) && !($flags & B::SVp_POK()) ? 1 : 0;
}

sub execute ($self, $sql, $params = []) {
    if ($self->{native}) {
        my $sth = $self->{native}->prepare($sql);
        $self->_bind($sth, $params);
        return 1;
    }
    $self->_ensure_wal;
    $self->_run_sqlite_cli($self->_interpolate($sql, $params), 0);
    return 1;
}

sub query ($self, $sql, $params = []) {
    if ($self->{native}) {
        my $sth = $self->{native}->prepare($sql);
        $self->_bind($sth, $params);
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
    my $dialect = $self->dialect;
    my $sql = $dialect eq 'sqlite' ? "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;"
        : 'SELECT table_name AS name FROM information_schema.tables WHERE table_name = ?' . _schema_filter($dialect);
    my $rows = eval { $self->query($sql, [$clean]) };
    return (ref($rows) eq 'ARRAY' && @$rows > 0) ? 1 : 0;
}

# (the tables of the database the handle is connected to, not those of every schema the user can see)
sub _schema_filter ($dialect) {
    return $dialect eq 'pg' ? ' AND table_schema = current_schema()' : $dialect eq 'mysql' ? ' AND table_schema = DATABASE()' : '';
}

sub columns ($self, $name) {
    return [] unless defined($name) && length($name);
    my $dialect = $self->dialect;
    my $rows;
    if ($dialect eq 'sqlite') {
        my $q = $self->quote_ident($name);
        $rows = eval { $self->query("PRAGMA table_info($q);") };
    } else {
        (my $clean = "$name") =~ s/[^A-Za-z0-9_]//g;
        $rows = eval { $self->query('SELECT column_name AS name FROM information_schema.columns WHERE table_name = ?'
            . _schema_filter($dialect) . ' ORDER BY ordinal_position', [$clean]) };
    }
    return [] unless ref($rows) eq 'ARRAY';
    return [ map { $_->{name} // $_->{NAME} } grep { ref($_) eq 'HASH' && defined($_->{name} // $_->{NAME}) } @$rows ];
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
        joins  => [],
        groups => [],
        havings => [],
        having_params => [],
    }, $class;
}

sub select ($self, @cols) {
    $self->{cols} = [ map { "$_" } @cols ];
    return $self;
}

# A column name, quoted: `title`, `notes.title`, `notes.*`
sub _qi ($self, $name) {
    return CORE::join('.', map { $_ eq '*' ? '*' : $self->{conn}->quote_ident($_) } split /\./, "$name", 2);
}

# `or_where(...)`: as where(), joined with OR (AND binds tighter, as in SQL: a AND b OR c)
sub or_where ($self, @args) {
    my $n = @{ $self->{wheres} };
    $self->where(@args);
    $self->{wheres}[$n] = "OR $self->{wheres}[$n]" if $n && $n < @{ $self->{wheres} };
    return $self;
}

sub where_null ($self, $col)     { push @{ $self->{wheres} }, $self->_qi($col) . ' IS NULL';     return $self }
sub where_not_null ($self, $col) { push @{ $self->{wheres} }, $self->_qi($col) . ' IS NOT NULL'; return $self }

# CORE::join('users', 'notes.user_id', '=', 'users.id'), left_join(...): columns on both sides, never values
sub join ($self, $table, $left, $op, $right, $type = 'INNER') {
    $op = '=' unless $op =~ /\A(?:=|!=|<>|<|<=|>|>=)\z/;
    push @{ $self->{joins} }, "$type JOIN " . $self->{conn}->quote_ident($table) . ' ON ' . $self->_qi($left) . " $op " . $self->_qi($right);
    return $self;
}
sub left_join ($self, @args) { return $self->join(@args[0 .. 3], 'LEFT') }

sub group_by ($self, @cols) { push @{ $self->{groups} }, map { $self->_qi($_) } @cols; return $self }

# having('COUNT(*)', '>', 2), having('SUM(total)', '>=', 100), or having('alias', '>', 1)
sub having ($self, $expr, $op, $val) {
    $op = uc($op);
    $op = '=' unless $ALLOWED_OPS{$op} && $op ne 'IN';
    my $lhs = $expr =~ /\A\s*(COUNT|SUM|AVG|MIN|MAX)\s*\(\s*(\*|[\w.]+)\s*\)\s*\z/i ? uc($1) . '(' . ($2 eq '*' ? '*' : $self->_qi($2)) . ')'
            : $self->_qi($expr);
    push @{ $self->{havings} }, "$lhs $op ?";
    push @{ $self->{having_params} }, $val;
    return $self;
}

sub _where_sql ($self) {
    my @w = @{ $self->{wheres} } or return '';
    my $sql = ' WHERE ' . ($w[0] =~ s/\AOR //r);
    $sql .= ($_ =~ /\AOR / ? " $_" : " AND $_") for @w[ 1 .. $#w ];
    return $sql;
}

sub _from_sql ($self) {
    return ' FROM ' . $self->{conn}->quote_ident($self->{table}) . CORE::join('', map { " $_" } @{ $self->{joins} }) . $self->_where_sql
        . (@{ $self->{groups} } ? ' GROUP BY ' . CORE::join(', ', @{ $self->{groups} }) : '')
        . (@{ $self->{havings} } ? ' HAVING ' . CORE::join(' AND ', @{ $self->{havings} }) : '');
}

sub _all_params ($self) { [ @{ $self->{params} }, @{ $self->{having_params} } ] }

sub where ($self, $col, $op_or_val, @rest) {
    if (!@rest) {
        push @{ $self->{wheres} }, $self->_qi($col) . ' = ?';
        push @{ $self->{params} }, $op_or_val;
    } else {
        my $op  = uc($op_or_val);
        $op     = '=' unless $ALLOWED_OPS{$op};
        my $val = $rest[0];
        if ($op eq 'IN' && ref($val) eq 'ARRAY') {
            if (!@$val) {
                push @{ $self->{wheres} }, '1 = 0';
            } else {
                my $qs = CORE::join(', ', map { '?' } @$val);
                push @{ $self->{wheres} }, $self->_qi($col) . " IN ($qs)";
                push @{ $self->{params} }, @$val;
            }
        } else {
            push @{ $self->{wheres} }, $self->_qi($col) . " $op ?";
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
    push @{ $self->{orders} }, $self->_qi($col) . " $d";
    return $self;
}

sub limit ($self, $n)  { $self->{limit}  = int($n); return $self; }
sub offset ($self, $n) { $self->{offset} = int($n); return $self; }

sub _select_sql ($self) {
    my $cols = CORE::join(', ', map { $self->_col_sql($_) } @{ $self->{cols} });
    my $sql  = "SELECT $cols" . $self->_from_sql;
    $sql .= ' ORDER BY ' . CORE::join(', ', @{ $self->{orders} }) if @{ $self->{orders} };
    $sql .= ' LIMIT '  . $self->{limit}  if defined $self->{limit};
    $sql .= ' OFFSET ' . $self->{offset} if defined $self->{offset};
    return $sql;
}

# A selected column: `title`, `notes.title`, `notes.*`, `title AS name`, `COUNT(*) AS n`, `SUM(total) AS total`
sub _col_sql ($self, $c) {
    my ($expr, $alias) = $c =~ /\A\s*(.+?)(?:\s+AS\s+(\w+))?\s*\z/si;
    my $sql = $expr eq '*' ? '*'
        : $expr =~ /\A(COUNT|SUM|AVG|MIN|MAX)\s*\(\s*(\*|[\w.]+)\s*\)\z/i ? uc($1) . '(' . ($2 eq '*' ? '*' : $self->_qi($2)) . ')'
        : $self->_qi($expr);
    return defined($alias) ? "$sql AS " . $self->{conn}->quote_ident($alias) : $sql;
}

sub get ($self)   { $self->{conn}->query($self->_select_sql, $self->_all_params) }
sub first ($self) { $self->limit(1)->get->[0] }

sub count ($self) {
    my $sql = @{ $self->{groups} } ? 'SELECT COUNT(*) AS cnt FROM (SELECT 1 AS x' . $self->_from_sql . ') lyn_groups'
        : 'SELECT COUNT(*) AS cnt' . $self->_from_sql;
    my $r = $self->{conn}->query_one($sql, $self->_all_params);
    return $r ? int($r->{cnt}) : 0;
}

# The values of one column (a list), or with $key_col a hash of key => value
sub pluck ($self, $col, $key_col = undef) {
    my $q = bless { %$self, cols => [ $col, defined($key_col) ? $key_col : () ] }, ref($self);
    my ($name)  = $col =~ /([\w]+)\z/;
    my $rows = $q->get;
    return [ map { $_->{$name} } @$rows ] unless defined $key_col;
    my ($kname) = $key_col =~ /([\w]+)\z/;
    return { map { ($_->{$kname} // '') => $_->{$name} } @$rows };
}

sub _aggregate ($self, $fn, $col) {
    my $q = bless { %$self, cols => ["$fn($col) AS lyn_agg"], orders => [], limit => undef, offset => undef }, ref($self);
    my $r = $q->{conn}->query_one($q->_select_sql, $q->_all_params);
    return $r ? $r->{lyn_agg} : undef;
}
sub sum ($self, $col) { $self->_aggregate('SUM', $col) // 0 }
sub avg ($self, $col) { $self->_aggregate('AVG', $col) }
sub min ($self, $col) { $self->_aggregate('MIN', $col) }
sub max ($self, $col) { $self->_aggregate('MAX', $col) }

# Inserts rows, or updates the ones whose `unique_by` columns are taken (update => the columns to change, by default
# all the others). SQLite and Pg: ON CONFLICT; MySQL/MariaDB: ON DUPLICATE KEY.
sub upsert ($self, $rows, %opts) {
    $rows = [$rows] if ref($rows) eq 'HASH';
    return 0 unless ref($rows) eq 'ARRAY' && @$rows;
    my @keys = sort keys %{ $rows->[0] };
    my @unique = @{ $opts{unique_by} // ['id'] };
    my %is_unique = map { $_ => 1 } @unique;
    my @update = @{ $opts{update} // [ grep { !$is_unique{$_} } @keys ] };
    my $c = $self->{conn};
    my $cols = CORE::join(', ', map { $c->quote_ident($_) } @keys);
    my $one  = '(' . CORE::join(', ', map { '?' } @keys) . ')';
    my $sql  = 'INSERT INTO ' . $c->quote_ident($self->{table}) . " ($cols) VALUES " . CORE::join(', ', ($one) x @$rows);
    if ($c->dialect eq 'mysql') {
        $sql .= ' ON DUPLICATE KEY UPDATE ' . (@update ? CORE::join(', ', map { $c->quote_ident($_) . ' = VALUES(' . $c->quote_ident($_) . ')' } @update)
            : CORE::join(', ', map { $c->quote_ident($_) . ' = ' . $c->quote_ident($_) } @unique));
    } else {
        $sql .= ' ON CONFLICT (' . CORE::join(', ', map { $c->quote_ident($_) } @unique) . ') DO '
            . (@update ? 'UPDATE SET ' . CORE::join(', ', map { $c->quote_ident($_) . ' = excluded.' . $c->quote_ident($_) } @update) : 'NOTHING');
    }
    $c->execute("$sql;", [ map { my $r = $_; map { $r->{$_} } @keys } @$rows ]);
    return scalar @$rows;
}

sub exists_any ($self) { $self->count > 0 ? 1 : 0 }

sub insert ($self, $attrs) {
    my @keys = sort keys %$attrs;
    my $cols = CORE::join(', ', map { $self->{conn}->quote_ident($_) } @keys);
    my $qs   = CORE::join(', ', map { '?' } @keys);
    my @vals = map { $attrs->{$_} } @keys;
    my $sql  = 'INSERT INTO ' . $self->{conn}->quote_ident($self->{table}) . " ($cols) VALUES ($qs);";
    if ($self->{conn}->driver eq 'sqlite_cli') {
        my $row = $self->{conn}->query_one("$sql SELECT last_insert_rowid() AS id;", \@vals);
        return $row ? int($row->{id}) : undef;
    }
    $self->{conn}->execute($sql, \@vals);
    # A DBI handle: the id the database gave the row (SQLite, MySQL/MariaDB, and Pg by the table's sequence)
    my $dbh = $self->{conn}{native};
    my $id = eval { $dbh->last_insert_id(undef, undef, $self->{table}, 'id') };
    return defined($id) && length($id) ? ($id =~ /\A\d+\z/ ? int($id) : $id) : undef;
}

sub update ($self, $attrs) {
    my @keys = sort keys %$attrs;
    my $sets = CORE::join(', ', map { $self->{conn}->quote_ident($_) . ' = ?' } @keys);
    my @vals = map { $attrs->{$_} } @keys;
    my $sql  = 'UPDATE ' . $self->{conn}->quote_ident($self->{table}) . " SET $sets" . $self->_where_sql;
    return $self->{conn}->execute($sql, [ @vals, @{ $self->{params} } ]);
}

sub delete_rows ($self) {
    my $sql = 'DELETE FROM ' . $self->{conn}->quote_ident($self->{table}) . $self->_where_sql;
    return $self->{conn}->execute($sql, $self->{params});
}

sub delete_count ($self) {
    my $sql = 'DELETE FROM ' . $self->{conn}->quote_ident($self->{table}) . $self->_where_sql;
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

# Subscribers refetch on a notification, so it goes out only once the write is committed: after the
# transaction it was made in (none if that rolls back); see Lyn::Db->after_commit.
sub _notify ($class, $action, $id) {
    my $ch = $class->live_channel;
    return unless defined $ch;
    Lyn::Db->after_commit(sub { Lyn::Runtime::LiveHub->global->notify($ch, { action => $action, id => $id }) });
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
    $self->{conn}->execute('CREATE TABLE IF NOT EXISTS _lyn_migrations (name VARCHAR(255) PRIMARY KEY, applied_at VARCHAR(32) NOT NULL);');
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
