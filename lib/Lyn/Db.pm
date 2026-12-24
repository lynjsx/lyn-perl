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
our $ON_QUERY;    # called with every statement run: { sql, bindings, rows, ms, error } (Lyn Studio's profiler)
my ($PROJECT_DATABASE, $PROJECT_CONNECTION);    # what use_project_database() registered, and the connection it made

# What to do on a machine without the sqlite3 tool, in one sentence
sub sqlite_hint ($class) { return 'It is missing: install it with `sudo apt install sqlite3` (Ubuntu, Debian) or `brew install sqlite` (macOS)' }
sub has_sqlite_tool ($class) { return scalar grep { length && -x "$_/sqlite3" && !-d _ } split /:/, $ENV{PATH} // '' }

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

# lyn.json's "database": the SQLite file used when the app's bootstrap connects none. Opened (and created, with its
# folder) on the first query. Without a path it is taken back (another project of this process had one).
sub use_project_database ($class, $path = undef) {
    my $ours = $PROJECT_DATABASE && ($FACTORIES{default} // 0) == $PROJECT_DATABASE
        && (!$CONNECTIONS{default} || $CONNECTIONS{default} == ($PROJECT_CONNECTION // 0));
    return 0 if !$ours && $class->has_connection;
    if ($ours) {
        delete $_->{default} for \%FACTORIES, \%CONNECTIONS;
        undef $_ for $PROJECT_DATABASE, $PROJECT_CONNECTION;
        _database_changed();
    }
    return 0 unless defined $path;
    $PROJECT_DATABASE = sub { $PROJECT_CONNECTION = Lyn::Db::Connection->new(path => $path) };
    return $class->register($PROJECT_DATABASE);
}

# Whether the default connection is that database
sub is_project_database ($class) { return $PROJECT_DATABASE && ($FACTORIES{default} // 0) == $PROJECT_DATABASE ? 1 : 0 }

# Runs $work with a connection in the default one's place, for code that names none (Studio runs migrations on another
# database). What was read from one database doesn't answer for the other.
sub with_default ($class, $conn, $work) {
    my $done = eval {
        local $CONNECTIONS{default} = $conn;
        local $FACTORIES{default}   = sub { $conn };
        _database_changed();
        [ $work->() ];
    };
    my $err = $@;
    _database_changed();
    die $err unless $done;
    return $done->[0];
}

sub connect ($class, $path = ':memory:', %opts) {
    my $name   = $opts{name} // 'default';
    my $native = $opts{dbh}  // $opts{native};
    my $driver = defined($native) ? 'dbi' : 'sqlite_cli';
    $CONNECTIONS{$name} = Lyn::Db::Connection->new(
        name   => $name,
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
use Time::HiRes ();

sub new ($class, %opts) {
    my $path = $opts{path} // ':memory:';
    my $driver = $opts{driver} // 'sqlite_cli';
    if ($driver eq 'sqlite_cli' && $path ne ':memory:') {
        my $dir = dirname($path);
        make_path($dir) unless -d $dir;
    }
    return bless {
        name        => $opts{name},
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

# A table or column name of the database, quoted as it is: names Lyn didn't make can hold any character
# (quote_ident() drops all but letters, digits and _, for names that come from code)
sub quote_name ($self, $name) {
    my $n = "$name";
    die "Lyn::Db: a name can't hold a NUL byte\n" if $n =~ /\0/;
    return '`' . $n =~ s/`/``/gr . '`' if $self->dialect eq 'mysql';
    return '"' . $n =~ s/"/""/gr . '"';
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
    push @cmd, '-cmd', '.timeout 5000';    # (another process may be writing)
    my $path = $self->{path};
    # A path starting with `-` would be parsed as a CLI option
    $path = "./$path" if $path =~ /\A-/;
    push @cmd, $path;

    my $err_fh = gensym;
    my ($in_fh, $out_fh);
    # IPC::Open3 reports a sqlite3 that can't be run (not on PATH, not executable) here, in the parent
    my $pid = eval { open3($in_fh, $out_fh, $err_fh, @cmd) }
        or die 'Lyn::Db: could not run the sqlite3 command-line tool. ' . Lyn::Db->sqlite_hint . ' (or connect with a DBI handle): '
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
        # (PostgreSQL refuses an SQL_INTEGER of more than 32 bits)
        my $type = !_is_number($v) ? undef : "$v" !~ /\A-?\d{1,18}\z/ ? DBI::SQL_DOUBLE() : abs($v) < 2**31 ? DBI::SQL_INTEGER() : DBI::SQL_BIGINT();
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

# Runs $run, and tells $Lyn::Db::ON_QUERY about it when somebody listens
sub _noted ($self, $sql, $params, $run) {
    my $note = $Lyn::Db::ON_QUERY or return $run->();
    my $start  = Time::HiRes::time();
    my $result = eval { $run->() };
    my $failed = $@;
    $note->({ connection => $self->{name} // 'default', time => $start, sql => $sql, bindings => $params, rows => ref($result) eq 'ARRAY' ? scalar @$result : undef,
        ms => (Time::HiRes::time() - $start) * 1000, error => $failed });
    die $failed if $failed;
    return $result;
}

sub execute ($self, $sql, $params = []) {
    return $self->_noted($sql, $params, sub { $self->_execute($sql, $params) });
}

# The same, for one INSERT, UPDATE or DELETE: the number of rows it changed (undef: the driver doesn't say). A trigger
# can keep a row as it was, without an error.
sub affect ($self, $sql, $params = []) {
    return $self->_noted($sql, $params, sub {
        if ($self->{native}) {
            my $n = $self->_bind($self->{native}->prepare($sql), $params);
            return defined($n) && $n =~ /\A(?:0E0|\d+)\z/ ? $n + 0 : undef;
        }
        (my $one = $sql) =~ s/;\s*\z//;
        return $self->_query("$one; SELECT changes() AS n;", $params)->[0]{n};
    });
}

sub query ($self, $sql, $params = []) {
    return $self->_noted($sql, $params, sub { $self->_query($sql, $params) });
}

sub _execute ($self, $sql, $params) {
    if ($self->{native}) {
        my $sth = $self->{native}->prepare($sql);
        $self->_bind($sth, $params);
        return 1;
    }
    $self->_ensure_wal;
    $self->_run_sqlite_cli($self->_interpolate($sql, $params), 0);
    return 1;
}

sub _query ($self, $sql, $params) {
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

# Runs statements (`[ $sql, \@params ]` each) that belong together: all of them, or none when one fails. Also with the
# sqlite3 CLI driver, which can't keep a transaction open between two statements: they go to it in one script.
sub all_or_nothing ($self, @statements) {
    if ($self->{native}) {
        $self->transaction(sub { $self->execute(@$_) for @statements; return });
        return 1;
    }
    my $script = join '', map { $self->_interpolate($_->[0], $_->[1] // []) . ";\n" } @statements;
    $self->_noted(join(";\n", map { $_->[0] } @statements), [ map { @{ $_->[1] // [] } } @statements ], sub {
        $self->_ensure_wal;
        $self->_run_sqlite_cli("BEGIN IMMEDIATE;\n${script}COMMIT;", 0);
    });
    return 1;
}

sub query_one ($self, $sql, $params = []) {
    my $rows = $self->query($sql, $params);
    return $rows->[0];
}

sub table ($self, $name) {
    return Lyn::Db::Query->new($self, $name);
}

# Whether the table is there; also "no" when the database can't be read (find_table() dies then)
sub has_table ($self, $name) { return eval { $self->find_table($name) } ? 1 : 0 }

sub find_table ($self, $name) {
    return 0 unless defined($name) && length($name);
    my $clean = "$name";
    $clean =~ s/[^A-Za-z0-9_]//g;
    return 0 unless length($clean);
    my $dialect = $self->dialect;
    my $sql = $dialect eq 'sqlite' ? "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;"
        : 'SELECT table_name AS name FROM information_schema.tables WHERE table_name = ?' . _schema_filter($dialect);
    my $rows = $self->query($sql, [$clean]);
    return ref($rows) eq 'ARRAY' && @$rows > 0 ? 1 : 0;
}

# (the tables of the database the handle is connected to, not those of every schema the user can see. In PostgreSQL the
# ones a statement finds by their name alone: search_path may name several schemas)
sub _schema_filter ($dialect) {
    return $dialect eq 'pg' ? " AND table_schema NOT IN ('pg_catalog', 'information_schema') AND table_schema = (SELECT n.nspname FROM pg_catalog.pg_class c"
            . ' JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.relname = table_name AND pg_catalog.pg_table_is_visible(c.oid))' : $dialect eq 'mysql' ? ' AND table_schema = DATABASE()' : '';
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

my @COMPARISONS = ('=', '!=', '<>', '<', '<=', '>', '>=');

# The operator as SQL has it. One that isn't there is an error: read as "=", a delete would remove other rows than meant
sub _op ($self, $op, @allowed) {
    my $sql = uc(($op // '') =~ s/\A\s+|\s+\z//gr) =~ s/\s+/ /gr;
    return $sql if grep { $sql eq $_ } @allowed;
    die 'Lyn::Db: unknown operator "' . substr($op // '', 0, 20) . '", use one of: ' . CORE::join(' ', @allowed) . "\n";
}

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
    $op = $self->_op($op, @COMPARISONS);
    push @{ $self->{joins} }, "$type JOIN " . $self->{conn}->quote_ident($table) . ' ON ' . $self->_qi($left) . " $op " . $self->_qi($right);
    return $self;
}
sub left_join ($self, @args) { return $self->join(@args[0 .. 3], 'LEFT') }

sub group_by ($self, @cols) { push @{ $self->{groups} }, map { $self->_qi($_) } @cols; return $self }

# having('COUNT(*)', '>', 2), having('SUM(total)', '>=', 100), or having('alias', '>', 1)
sub having ($self, $expr, $op, $val) {
    $op = $self->_op($op, @COMPARISONS, 'LIKE', 'NOT LIKE');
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
        my $op  = $self->_op($op_or_val, @COMPARISONS, 'LIKE', 'NOT LIKE', 'IN', 'NOT IN');
        my $val = $rest[0];
        if ($op =~ /IN\z/) {
            $val = [$val] if ref($val) ne 'ARRAY';
            if (!@$val) {
                push @{ $self->{wheres} }, $op eq 'IN' ? '1 = 0' : '1 = 1';
            } else {
                my $qs = CORE::join(', ', map { '?' } @$val);
                push @{ $self->{wheres} }, $self->_qi($col) . " $op ($qs)";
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

sub get ($self) {
    my $rows = $self->{conn}->query($self->_select_sql, $self->_all_params);
    $self->{model}->_eager_load($rows, $self->{eager}) if $self->{eager} && @$rows;
    return $rows;
}

# with('user', 'comments.author'): a model's query also loads these relations, one query each
sub with ($self, @names) {
    die "Lyn::Db: with() needs a model's query (Note->with('user')), not a table's\n" unless $self->{model};
    push @{ $self->{eager} }, @names;
    return $self;
}
sub first ($self) {
    my $q = bless { %$self, limit => 1 }, ref($self);    # on a copy: the query itself can still update or delete
    return $q->get->[0];
}

sub count ($self) {
    my $sql = @{ $self->{groups} } ? 'SELECT COUNT(*) AS cnt FROM (SELECT 1 AS x' . $self->_from_sql . ') lyn_groups'
        : 'SELECT COUNT(*) AS cnt' . $self->_from_sql;
    my $r = $self->{conn}->query_one($sql, $self->_all_params);
    return $r ? int($r->{cnt}) : 0;
}

# The values of one column (a list), or with $key_col a hash of key => value
sub pluck ($self, $col, $key_col = undef) {
    my $q = bless { %$self, cols => [ $col, defined($key_col) ? $key_col : () ], eager => undef }, ref($self);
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

# Inserts a row and returns its id, or undef when a trigger left the row out
sub insert ($self, $attrs) {
    my @keys = sort keys %$attrs;
    my $cols = CORE::join(', ', map { $self->{conn}->quote_ident($_) } @keys);
    my $qs   = CORE::join(', ', map { '?' } @keys);
    my @vals = map { $attrs->{$_} } @keys;
    my $sql  = 'INSERT INTO ' . $self->{conn}->quote_ident($self->{table}) . " ($cols) VALUES ($qs);";
    if ($self->{conn}->driver eq 'sqlite_cli') {
        my $row = $self->{conn}->query_one("$sql SELECT last_insert_rowid() AS id, changes() AS n;", \@vals);
        return $row && $row->{n} ? int($row->{id}) : undef;
    }
    my $n = $self->{conn}->affect($sql, \@vals);
    return undef if defined($n) && $n == 0;    # (the driver still has the id of an earlier row)
    # A DBI handle: the id the database gave the row (SQLite, MySQL/MariaDB, and Pg by the table's sequence)
    my $dbh = $self->{conn}{native};
    my $id = eval { $dbh->last_insert_id(undef, undef, $self->{table}, 'id') };
    return defined($id) && length($id) ? ($id =~ /\A\d+\z/ ? int($id) : $id) : undef;
}

# An UPDATE or DELETE has only the where conditions: a limit, offset, join or group left out without a word would
# change every matching row.
sub _only_wheres ($self, $method) {
    my $part = @{ $self->{joins} } ? 'join' : @{ $self->{groups} } ? 'group_by' : @{ $self->{havings} } ? 'having'
        : defined $self->{limit} ? 'limit' : defined $self->{offset} ? 'offset' : return;
    die "Lyn::Db: $method() can't follow $part(), which it would leave out: pick the rows first, for example "
        . "my \$ids = \$query->pluck('id'), then where_in('id', \$ids)->$method\n";
}

sub update ($self, $attrs) {
    return $self->{conn}->execute($self->_update_sql($attrs, 'update'));
}

sub _update_sql ($self, $attrs, $method) {
    $self->_only_wheres($method);
    my @keys = sort keys %$attrs;
    my $sets = CORE::join(', ', map { $self->{conn}->quote_ident($_) . ' = ?' } @keys);
    my @vals = map { $attrs->{$_} } @keys;
    my $sql  = 'UPDATE ' . $self->{conn}->quote_ident($self->{table}) . " SET $sets" . $self->_where_sql;
    return ($sql, [ @vals, @{ $self->{params} } ]);
}

# update(), and how many rows it changed (undef: the driver doesn't say)
sub update_count ($self, $attrs) {
    return $self->{conn}->affect($self->_update_sql($attrs, 'update_count'));
}

sub delete_rows ($self) {
    $self->_only_wheres('delete_rows');
    my $sql = 'DELETE FROM ' . $self->{conn}->quote_ident($self->{table}) . $self->_where_sql;
    return $self->{conn}->execute($sql, $self->{params});
}

# delete_rows(), and how many rows it deleted (undef: the driver doesn't say)
sub delete_count ($self) {
    $self->_only_wheres('delete_count');
    my $sql = 'DELETE FROM ' . $self->{conn}->quote_ident($self->{table}) . $self->_where_sql;
    return $self->{conn}->affect($sql, $self->{params});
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

sub query ($class) {
    my $q = Lyn::Db->table($class->table_name);
    $q->{model} = $class;
    return $q;
}
sub with ($class, @names)       { $class->query->with(@names) }
sub all ($class)                { $class->query->get }
sub find ($class, $id)          { $class->query->where('id', $id)->first }
sub where ($class, @args)       { $class->query->where(@args) }

# The model's relations by name: `{ user => [belongs_to => 'User'], comments => [has_many => 'Comment'] }`, also
# has_one. Keys by convention: belongs_to, the relation's name and _id (user_id); has_many and has_one, the model's
# (note_id). `foreign_key => '...'` after the model names another.
sub relations ($class) { return {} }

# Columns left out of rows loaded through a relation, and by visible(): `sub hidden { qw(password) }`
sub hidden ($class) { return () }

# Copies without the hidden columns, of one row or a list, to send to a page
sub visible ($class, $rows) {
    my %drop = map { $_ => 1 } $class->hidden;
    my $one = sub ($r) { return { map { $_ => $r->{$_} } grep { !$drop{$_} } keys %$r } };
    return ref($rows) eq 'ARRAY' ? [ map { $one->($_) } @$rows ] : ref($rows) eq 'HASH' ? $one->($rows) : undef;
}

sub _plural ($class, $word) {
    return $word =~ /[^aeiou]y\z/ ? substr($word, 0, -1) . 'ies' : $word =~ /(?:s|x|ch|sh)\z/ ? "${word}es" : "${word}s";
}

# App::BlogPost: blog_post
sub _snake ($class) {
    my $name = $class =~ s/.*:://r;
    $name =~ s/(?<=[a-z0-9])(?=[A-Z])/_/g;
    return lc $name;
}

sub _relation ($class, $name) {
    my $def = $class->relations->{$name} // die "$class has no relation '$name'\n";
    my ($type, $model, %opts) = @$def;
    die "$class: relation '$name' must be belongs_to, has_many or has_one\n" unless ($type // '') =~ /\A(?:belongs_to|has_many|has_one)\z/;
    my $fk = $opts{foreign_key} // ($type eq 'belongs_to' ? "${name}_id" : $class->_snake . '_id');
    my ($local, $remote) = $type eq 'belongs_to' ? ($fk, 'id') : ('id', $fk);
    return { type => $type, model => $model, local => $local, remote => $remote };
}

# A query for one row's relation: Note->related($note, 'comments')->order_by('id', 'DESC')->limit(5)->get
sub related ($class, $row, $name) {
    my $r = $class->_relation($name);
    my $v = $row->{ $r->{local} };
    return $r->{model}->query->where($r->{remote}, 'IN', defined($v) ? [$v] : []);
}

sub _eager_load ($class, $rows, $names) {
    my (%nested, @order);
    for my $n (@$names) {
        my ($first, $rest) = split /\./, $n, 2;
        push @order, $first unless $nested{$first};
        push @{ $nested{$first} //= [] }, defined($rest) ? $rest : ();
    }
    for my $name (@order) {
        my $r = $class->_relation($name);
        die "$class: select '$r->{local}' too, with('$name') needs it\n" if grep { !exists $_->{ $r->{local} } } @$rows;
        my %ids = map { $_->{ $r->{local} } => 1 } grep { defined $_->{ $r->{local} } } @$rows;
        my @ids = sort keys %ids;
        my %by;
        while (my @some = splice(@ids, 0, 500)) {
            my $q = $r->{model}->query->where($r->{remote}, 'IN', \@some)->order_by('id');
            $q->with(@{ $nested{$name} }) if @{ $nested{$name} };
            push @{ $by{ $_->{ $r->{remote} } } }, $_ for @{ $q->get };
        }
        my %shown = map { $_ => $r->{model}->visible($by{$_}) } keys %by;
        for my $row (@$rows) {
            my $found = defined($row->{ $r->{local} }) ? $shown{ $row->{ $r->{local} } } // [] : [];
            $row->{$name} = $r->{type} eq 'has_many' ? $found : $found->[0];
        }
    }
    return $rows;
}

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
use Fcntl ();
use File::Basename ();
use File::Spec;

sub new ($class, $conn = undef) {
    return bless { conn => $conn // Lyn::Db->connection }, $class;
}

sub _ensure_table ($self) {
    my $db = $self->{conn};
    $db->execute('CREATE TABLE IF NOT EXISTS _lyn_migrations (name VARCHAR(255) PRIMARY KEY, applied_at VARCHAR(32) NOT NULL, batch INTEGER NOT NULL DEFAULT 1);');
    # (made by an older Lyn: no batch column yet, so everything it ran is batch 1)
    unless (grep { $_ eq 'batch' } @{ $db->columns('_lyn_migrations') }) {
        $db->execute('ALTER TABLE _lyn_migrations ADD COLUMN batch INTEGER NOT NULL DEFAULT 1;');
    }
    return;
}

sub _applied ($self) {
    $self->_ensure_table;
    return { map { $_->{name} => $_ } @{ $self->{conn}->query('SELECT name, applied_at, batch FROM _lyn_migrations;') } };
}

sub _next_batch ($self) {
    my $row = $self->{conn}->query_one('SELECT MAX(batch) AS b FROM _lyn_migrations;');
    return (($row && $row->{b}) // 0) + 1;
}

# While a command such as `lynp migrate:status` runs app/boot.pl, what that file would migrate waits: the command says what
# ran, or runs it itself. An app migrates in its boot file only when it is served.
our $HELD = '';    # 'folder' (what migrate() would run) or 'all'

# `[name, up]` or `[name, up, down]` pairs, as app/boot.pl lists them: up and down are SQL or `sub ($schema) {...}`
sub run ($self, $migrations) {
    return [] if $HELD eq 'all';
    return $self->_apply([ map { { name => $_->[0], up => $_->[1], down => $_->[2] } } @$migrations ]);
}

# The files of a migrations folder (database/migrations), oldest name first. Each one returns
# `{ up => ..., down => ... }`; each step is SQL or `sub ($schema) {...}`.
sub load_dir ($self, $dir) {
    return [] unless defined($dir) && -d $dir;
    opendir(my $dh, $dir) or die "Cannot read $dir: $!";
    my @files = sort grep { /\A[A-Za-z0-9_\-]+\.pl\z/ && -f File::Spec->catfile($dir, $_) } readdir $dh;
    closedir $dh;
    my @out;
    for my $f (@files) {
        my $path = File::Spec->rel2abs(File::Spec->catfile($dir, $f));
        local $@;
        my $def = do $path;
        die "Migration $f failed to load: " . ($@ || $! || 'it returned nothing') . "\n" unless defined $def;
        die "Migration $f must end with: return { up => ..., down => ... };\n" unless ref($def) eq 'HASH' && defined $def->{up};
        (my $name = $f) =~ s/\.pl\z//;
        push @out, { name => $name, up => $def->{up}, down => $def->{down}, file => $path };
    }
    return \@out;
}

# Runs the files not run yet, as one batch (what `lynp migrate` does). Returns their names.
sub migrate ($self, $dir) {
    return [] if $HELD;
    return $self->_apply($self->load_dir($dir));
}

# One at a time: two `lynp migrate`, or Studio's button pressed twice, must not run a migration twice. The second
# waits, and then looks at which are left.
sub _alone ($self, $work) {
    my $db      = $self->{conn};
    my $dialect = $db->dialect;
    my ($file, $lock) = $dialect eq 'sqlite' ? $self->_lock_file : ();
    die "another migration is running\n"
        if $dialect eq 'mysql' && !($db->query_one("SELECT GET_LOCK('lyn_migrations', 60) AS got") // {})->{got};
    $db->query('SELECT pg_advisory_lock(7061001)') if $dialect eq 'pg';
    my $result = eval { $work->() };
    my $failed = $@;
    $db->query("SELECT RELEASE_LOCK('lyn_migrations')") if $dialect eq 'mysql';
    $db->query('SELECT pg_advisory_unlock(7061001)')    if $dialect eq 'pg';
    unlink $file if $lock;    # (before the lock goes: see below)
    close $lock  if $lock;
    die $failed if $failed;
    return $result;
}

# (path, handle) of a locked file beside the SQLite database, where every process that writes it meets; () for a
# database in memory, or a folder that can't be written
sub _lock_file ($self) {
    my $db   = $self->{conn};
    my $path = $db->{native} ? eval { $db->{native}{Name} } // '' : $db->path;
    $path =~ s/\A.*?dbname=//;
    return () if $path eq '' || $path =~ /:memory:/;
    my $file = "$path.migrating";
    for (1 .. 1000) {
        sysopen(my $fh, $file, Fcntl::O_RDWR() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600) or return ();
        flock($fh, Fcntl::LOCK_EX()) or return ();
        # (the one before removed the file while this one waited: a third would lock a new one)
        my ($held, $there) = ((stat $fh)[1], (stat $file)[1]);
        return ($file, $fh) if defined $there && $held == $there;
    }
    return ();
}

sub _apply ($self, $list) {
    return $self->_alone(sub { $self->_apply_alone($list) });
}

sub _apply_alone ($self, $list) {
    my $done = $self->_applied;
    my @todo = grep { !$done->{ $_->{name} } } @$list;
    return [] unless @todo;
    my $batch = $self->_next_batch;
    my @ran;
    for my $m (@todo) {
        $self->_step($m->{name}, $m->{up}, sub ($db) {
            $db->execute('INSERT INTO _lyn_migrations (name, applied_at, batch) VALUES (?, ?, ?);',
                [ $m->{name}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime), $batch ]);
        });
        push @ran, $m->{name};
    }
    return \@ran;
}

# One step and its bookkeeping, in a transaction when the driver has them (a DBI handle)
sub _step ($self, $name, $step, $after) {
    my $db = $self->{conn};
    my $work = sub ($c) {
        my $schema = Lyn::Db::Schema->new($c);
        if (ref($step) eq 'CODE') { $step->($schema, $c) }
        else                      { $c->execute($_) for ($db->{native} ? _statements($step) : $step) }
        $after->($c);
        return 1;
    };
    my $ok = eval { $db->{native} ? $db->transaction($work) : $work->($db); 1 };
    die "Migration $name failed: $@" unless $ok;
    return;
}

# The statements of an SQL text: a DBI handle takes one at a time (the sqlite3 CLI takes them all at once). A `;` in a
# string, a quoted name, a comment, a $$body$$ or a trigger's BEGIN ... END doesn't end one.
sub _statements ($sql) {
    my @out;
    my $cur = '';
    my $end = sub { push @out, $cur if $cur =~ s{--[^\n]*|/\*.*?\*/}{}gsr =~ /\S/; $cur = '' };
    while ($sql =~ m{\G(
            '(?:[^']|'')*' | "(?:[^"]|"")*" | `[^`]*` | --[^\n]* | /\*.*?\*/
          | \$(\w*)\$.*?\$\2\$ | ; | [A-Za-z_]\w* | .
        )}gsx) {
        my $tok = $1;
        if ($tok eq ';' && !($cur =~ /\A\s*CREATE\s+(?:\w+\s+)*?TRIGGER\b.*\bBEGIN\b/si && $cur !~ /\bEND\s*\z/i)) { $end->() }
        else { $cur .= $tok }
    }
    $end->();
    return @out;
}

# What ran so far, read without making (or changing) the table of it
sub _noted_so_far ($self) {
    my $db = $self->{conn};
    return {} unless $db->find_table('_lyn_migrations');
    my $batch = grep({ $_ eq 'batch' } @{ $db->columns('_lyn_migrations') }) ? 'batch' : '1 AS batch';    # (see _ensure_table)
    return { map { $_->{name} => $_ } @{ $db->query("SELECT name, applied_at, $batch FROM _lyn_migrations;") } };
}

# Each migration of the folder, and whether (and in which batch) it ran
sub status ($self, $dir) {
    my $done = $self->_noted_so_far;
    my %seen;
    my @out = map {
        $seen{ $_->{name} } = 1;
        { name => $_->{name}, ran => $done->{ $_->{name} } ? 1 : 0, batch => ($done->{ $_->{name} } || {})->{batch},
          ran_at => ($done->{ $_->{name} } || {})->{applied_at} }
    } @{ $self->load_dir($dir) };
    push @out, map { { name => $_, ran => 1, batch => $done->{$_}{batch}, ran_at => $done->{$_}{applied_at}, missing => 1 } } sort grep { !$seen{$_} } keys %$done;
    return \@out;
}

# Undoes the last batch (or the last `steps` batches), newest first. Returns the names undone.
sub rollback ($self, $dir, %opts) {
    return $self->_alone(sub { $self->_rollback_alone($dir, $opts{steps} // 1) });
}

sub _rollback_alone ($self, $dir, $steps) {
    my $done  = $self->_applied;
    my %files = map { $_->{name} => $_ } @{ $self->load_dir($dir) };
    my @batches = sort { $b <=> $a } keys %{ { map { $_->{batch} => 1 } values %$done } };
    my %undo = map { $_ => 1 } grep { defined } @batches[0 .. $steps - 1];
    my @names = sort { $done->{$b}{batch} <=> $done->{$a}{batch} || $b cmp $a } grep { $undo{ $done->{$_}{batch} } } keys %$done;
    for my $n (@names) {
        my $m = $files{$n} or die "Cannot roll back $n: its file is gone from $dir\n";
        die "Cannot roll back $n: it has no down step\n" unless defined $m->{down};
    }
    for my $n (@names) {
        $self->_step($n, $files{$n}{down}, sub ($db) { $db->execute('DELETE FROM _lyn_migrations WHERE name = ?;', [$n]) });
    }
    return \@names;
}

package Lyn::Db::Schema;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub new ($class, $conn = undef) {
    return bless { conn => $conn // Lyn::Db->connection }, $class;
}

sub db ($self) { $self->{conn} }
sub raw ($self, $sql, $params = []) { $self->{conn}->execute($sql, $params) }
sub has_table ($self, $t) { $self->{conn}->has_table($t) }
sub has_column ($self, $t, $c) { scalar grep { $_ eq $c } @{ $self->{conn}->columns($t) } }

sub create ($self, $table, $cb) {
    my $bp = Lyn::Db::Blueprint->new($self->{conn}, $table);
    $cb->($bp);
    my $db = $self->{conn};
    my @defs = map { $bp->_column_sql($_) } @{ $bp->{columns} };
    push @defs, map { $bp->_foreign_sql($_) } grep { $_->{references} } @{ $bp->{columns} };
    $db->execute('CREATE TABLE ' . $db->quote_ident($table) . " (\n    " . join(",\n    ", @defs) . "\n)");
    $db->execute($_) for $bp->_index_sql;
    return 1;
}

# Adds (and drops) columns of a table that exists
sub table ($self, $table, $cb) {
    my $bp = Lyn::Db::Blueprint->new($self->{conn}, $table);
    $cb->($bp);
    my $db = $self->{conn};
    my $t  = $db->quote_ident($table);
    for my $c (@{ $bp->{columns} }) {
        # (SQLite can't add a UNIQUE column: a unique index does the same)
        $bp->unique($c->{name}) if delete $c->{unique};
        my $sql = $bp->_column_sql($c);
        $sql .= ' ' . $bp->_references_sql($c) if $c->{references};
        $db->execute("ALTER TABLE $t ADD COLUMN $sql");
    }
    $db->execute($_) for $bp->_index_sql;
    $db->execute("ALTER TABLE $t DROP COLUMN " . $db->quote_ident($_)) for @{ $bp->{drops} };
    return 1;
}

sub drop ($self, $table) {
    $self->{conn}->execute('DROP TABLE ' . $self->{conn}->quote_ident($table));
}

sub drop_if_exists ($self, $table) {
    $self->{conn}->execute('DROP TABLE IF EXISTS ' . $self->{conn}->quote_ident($table));
}

sub rename ($self, $from, $to) {
    my $db = $self->{conn};
    $db->execute('ALTER TABLE ' . $db->quote_ident($from) . ' RENAME TO ' . $db->quote_ident($to));
}

package Lyn::Db::Blueprint;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# The type of each column kind, by dialect (other = any DBI driver Lyn doesn't know)
my %TYPES = (
    id          => { sqlite => 'INTEGER PRIMARY KEY AUTOINCREMENT', pg => 'BIGSERIAL PRIMARY KEY',
                     mysql => 'BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY', other => 'INTEGER PRIMARY KEY' },
    string      => { all => 'VARCHAR(%s)' },
    text        => { all => 'TEXT' },
    integer     => { sqlite => 'INTEGER', mysql => 'INT', all => 'INTEGER' },
    big_integer => { sqlite => 'INTEGER', all => 'BIGINT' },
    foreign_id  => { sqlite => 'INTEGER', mysql => 'BIGINT UNSIGNED', all => 'BIGINT' },
    float       => { sqlite => 'REAL', mysql => 'DOUBLE', all => 'DOUBLE PRECISION' },
    decimal     => { sqlite => 'NUMERIC(%s,%s)', all => 'DECIMAL(%s,%s)' },
    boolean     => { mysql => 'TINYINT(1)', all => 'BOOLEAN' },
    date        => { all => 'DATE' },
    datetime    => { pg => 'TIMESTAMP', all => 'DATETIME' },
    json        => { sqlite => 'TEXT', pg => 'JSONB', all => 'JSON' },
);

sub new ($class, $conn, $table) {
    return bless { conn => $conn, table => $table, columns => [], indexes => [], drops => [] }, $class;
}

sub _add ($self, $kind, $name, @args) {
    my $c = Lyn::Db::Column->new(kind => $kind, name => $name, args => \@args);
    push @{ $self->{columns} }, $c;
    return $c;
}

sub id ($self, $name = 'id')                     { $self->_add(id => $name) }
sub string ($self, $name, $length = 255)         { $self->_add(string => $name, $length) }
sub text ($self, $name)                          { $self->_add(text => $name) }
sub integer ($self, $name)                       { $self->_add(integer => $name) }
sub big_integer ($self, $name)                   { $self->_add(big_integer => $name) }
sub float ($self, $name)                         { $self->_add(float => $name) }
sub decimal ($self, $name, $p = 10, $s = 2)      { $self->_add(decimal => $name, $p, $s) }
sub boolean ($self, $name)                       { $self->_add(boolean => $name) }
sub date ($self, $name)                          { $self->_add(date => $name) }
sub datetime ($self, $name)                      { $self->_add(datetime => $name) }
sub timestamp ($self, $name)                     { $self->_add(datetime => $name) }
sub json ($self, $name)                          { $self->_add(json => $name) }
sub foreign_id ($self, $name)                    { $self->_add(foreign_id => $name) }
sub timestamps ($self) { $self->datetime($_)->nullable for qw(created_at updated_at); return $self }
sub soft_deletes ($self) { $self->datetime('deleted_at')->nullable }
sub index ($self, @cols)  { push @{ $self->{indexes} }, { cols => \@cols, unique => 0 }; return $self }
sub unique ($self, @cols) { push @{ $self->{indexes} }, { cols => \@cols, unique => 1 }; return $self }
sub drop_column ($self, @names) { push @{ $self->{drops} }, @names; return $self }

sub _type ($self, $c) {
    my $d = $self->{conn}->dialect;
    my $t = $TYPES{ $c->{kind} };
    my $fmt = $t->{$d} // $t->{all} // $t->{other};
    return sprintf($fmt, @{ $c->{args} });
}

sub _column_sql ($self, $c) {
    my $db  = $self->{conn};
    my $sql = $db->quote_ident($c->{name}) . ' ' . $self->_type($c);
    return $sql if $c->{kind} eq 'id';
    $sql .= $c->{nullable} ? ' NULL' : ' NOT NULL';
    $sql .= ' DEFAULT ' . $self->_literal($c) if exists $c->{default};
    $sql .= ' UNIQUE' if $c->{unique};
    return $sql;
}

sub _references_sql ($self, $c) {
    my $db = $self->{conn};
    my ($table, $col) = @{ $c->{references} };
    my $sql = 'REFERENCES ' . $db->quote_ident($table) . ' (' . $db->quote_ident($col) . ')';
    $sql .= ' ON DELETE ' . $c->{on_delete} if $c->{on_delete};
    return $sql;
}

sub _foreign_sql ($self, $c) {
    return 'FOREIGN KEY (' . $self->{conn}->quote_ident($c->{name}) . ') ' . $self->_references_sql($c);
}

sub _index_sql ($self) {
    my $db = $self->{conn};
    my @idx = @{ $self->{indexes} };
    push @idx, map { { cols => [ $_->{name} ], unique => 0 } } grep { $_->{index} } @{ $self->{columns} };
    return map {
        my $name = join('_', $self->{table}, @{ $_->{cols} }, $_->{unique} ? 'unique' : 'index');
        ($_->{unique} ? 'CREATE UNIQUE INDEX ' : 'CREATE INDEX ') . $db->quote_ident($name) . ' ON '
            . $db->quote_ident($self->{table}) . ' (' . join(', ', map { $db->quote_ident($_) } @{ $_->{cols} }) . ')'
    } @idx;
}

sub _literal ($self, $c) {
    my $v = $c->{default};
    my $dialect = $self->{conn}->dialect;
    return 'NULL' unless defined $v;
    return $$v if ref($v) eq 'SCALAR';    # \'CURRENT_TIMESTAMP': SQL as written
    return $v ? 'TRUE' : 'FALSE' if $c->{kind} eq 'boolean' && $dialect eq 'pg';
    return $v if $v =~ /\A-?\d+(?:\.\d+)?\z/ && $c->{kind} !~ /\A(?:string|text)\z/;
    (my $s = "$v") =~ s/'/''/g;
    $s =~ s/\\/\\\\/g if $dialect eq 'mysql';
    return "'$s'";
}

package Lyn::Db::Column;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

sub new ($class, %a) { bless {%a}, $class }
sub nullable ($self, $on = 1) { $self->{nullable} = $on; $self }
sub default ($self, $v)       { $self->{default} = $v; $self }
sub unique ($self)            { $self->{unique} = 1; $self }
sub index ($self)             { $self->{index} = 1; $self }
sub on_delete ($self, $what)  { $self->{on_delete} = uc $what; $self }
sub cascade_on_delete ($self) { $self->on_delete('CASCADE') }
sub null_on_delete ($self)    { $self->on_delete('SET NULL') }

# foreign_id('user_id')->constrained: references users(id), the table named from the column
sub constrained ($self, $table = undef, $col = 'id') {
    unless (defined $table) {
        $table = Lyn::Db::Model->_plural($self->{name} =~ s/_id\z//r);
    }
    $self->{references} = [ $table, $col ];
    return $self;
}
sub references ($self, $table, $col = 'id') { $self->{references} = [ $table, $col ]; $self }

1;
