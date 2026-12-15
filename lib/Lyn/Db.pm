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

sub quote_val ($self, $val) {
    return 'NULL' unless defined $val;
    if (ref($val) eq 'JSON::PP::Boolean') {
        return $val ? '1' : '0';
    }
    return "$val" if $val =~ /\A-?(?:0|[1-9]\d*)(?:\.\d+)?\z/ && !utf8::is_utf8($val) && $val !~ /\A0\d/;
    my $s = "$val";
    $s =~ s/'/''/g;
    return "'$s'";
}

sub _interpolate ($self, $sql, $params = []) {
    return $sql unless $params && @$params;
    my $idx = 0;
    my $out = $sql;
    $out =~ s/\?/
        $idx >= @$params
            ? die("Not enough bind parameters for SQL: $sql")
            : $self->quote_val($params->[$idx++])
    /ge;
    return $out;
}

sub _ensure_wal ($self) {
    return unless $self->{wal} && !$self->{wal_applied} && $self->{path} ne ':memory:';
    $self->{wal_applied} = 1;
    $self->_run_sqlite_cli('PRAGMA journal_mode = WAL;', 0);
}

sub _run_sqlite_cli ($self, $sql, $as_json) {
    my @cmd = ('sqlite3');
    push @cmd, '-json' if $as_json;
    push @cmd, $self->{path};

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
    die "SQLite error: $stderr (SQL: $sql)" if $exit != 0;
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
            my $qs = join(', ', map { '?' } @$val);
            push @{ $self->{wheres} }, $self->{conn}->quote_ident($col) . " IN ($qs)";
            push @{ $self->{params} }, @$val;
        } else {
            push @{ $self->{wheres} }, $self->{conn}->quote_ident($col) . " $op ?";
            push @{ $self->{params} }, $val;
        }
    }
    return $self;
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

sub create ($class, $attrs) {
    my $id = $class->query->insert($attrs);
    $class->_notify('create', $id);
    return defined($id) ? $class->find($id) : $attrs;
}

sub update_by_id ($class, $id, $attrs) {
    $class->query->where('id', $id)->update($attrs);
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
