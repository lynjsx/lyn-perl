package Lyn::Dev::Database;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# The app's database as Lyn Studio shows it: every table under its exact name, rows with their columns in order, and
# values a browser can show (binary data as text that says so, whole numbers past 2**53 as text). Reads run on a
# connection that refuses writes.
use IPC::Open3 ();
use JSON::PP ();
use POSIX ();
use Scalar::Util ();
use Symbol ();
use Time::HiRes ();
use Lyn::Db;
use Lyn::Errors;
use Lyn::Json;

use constant {
    MAX_SAFE_INTEGER => 9_007_199_254_740_991,    # what a browser's numbers hold exactly
    NO_READ_ONLY     => 'Not run, because this database has no read-only mode. To run it anyway, enable "Allow write queries"',
};
our $QUERY_SECONDS = 30;    # (tests shorten it)

our $OPEN_SECONDS  = 5;

# A connection of the app's as a Lyn::Dev::Database: the one with this name, its default connection, or the only one it has
# under another name. undef without one. A connection that isn't open yet is opened as the app opens it, and dies when that
# takes longer than 5 seconds.
sub open ($class, $name = undef) {
    $name //= $class->connection_name // return undef;
    my $conn = exists $Lyn::Db::CONNECTIONS{$name} ? Lyn::Db->connection($name) : _in_time(sub { Lyn::Db->connection($name) });
    die "The connection \"$name\" isn't a Lyn::Db connection\n" unless Scalar::Util::blessed($conn) && $conn->can('dialect');
    return bless { conn => $conn, name => $name }, $class;
}

# The name of the connection used when none is asked for
sub connection_name ($class) {
    return 'default' if Lyn::Db->has_connection;
    my @names = _names();
    return @names == 1 ? $names[0] : undef;
}

sub _names () {
    my %names = map { $_ => 1 } keys %Lyn::Db::CONNECTIONS, keys %Lyn::Db::FACTORIES;
    return sort keys %names;
}

# Every connection, the default one first: [{ name, driver }]. None is opened for it, so the driver of one that isn't
# open yet isn't known (undef), but for the database of lyn.json.
sub connections ($class) {
    my $default = $class->connection_name // '';
    return [ map {
        my $conn = $Lyn::Db::CONNECTIONS{$_};
        +{ name => $_, driver => $conn && $conn->can('dialect') ? _driver($conn) : $_ eq 'default' && Lyn::Db->is_project_database ? 'sqlite' : undef };
    } sort { ($b eq $default) <=> ($a eq $default) || $a cmp $b } _names() ];
}

# Runs $open, but not for ever: a driver that waits in C code for a server isn't stopped by an ordinary alarm
sub _in_time ($open) {
    return $open->() if $^O eq 'MSWin32';
    my $late = POSIX::SigAction->new(sub { die "The database didn't answer within $OPEN_SECONDS seconds\n" }, POSIX::SigSet->new(POSIX::SIGALRM()));
    $late->safe(0);
    my $was = POSIX::SigAction->new;
    POSIX::sigaction(POSIX::SIGALRM(), $late, $was);
    my $left = alarm $OPEN_SECONDS;
    my $conn = eval { $open->() };
    my $err  = $@;
    alarm 0;
    POSIX::sigaction(POSIX::SIGALRM(), $was);
    alarm $left if $left;
    die $err unless $conn;
    return $conn;
}

sub _driver ($conn) { return { pg => 'pgsql' }->{ $conn->dialect } // $conn->dialect }

sub connection ($self) { return $self->{conn} }

sub driver ($self) { return _driver($self->{conn}) }

# The tables' names, sorted
sub tables ($self) {
    my $dialect = $self->{conn}->dialect;
    my $schema  = Lyn::Db::Connection::_schema_filter($dialect);
    my $rows = $self->_plain($dialect eq 'sqlite'
        ? q{SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' ORDER BY name}
        : "SELECT table_name FROM information_schema.tables WHERE table_type = 'BASE TABLE'$schema ORDER BY table_name");
    return [ map { _text($_->[0]) } @$rows ];
}

# A table's columns: [{ name, type, nullable, default, pk }]
sub columns ($self, $table) {
    my $dialect = $self->{conn}->dialect;
    if ($dialect eq 'sqlite') {
        # (cid, name, type, notnull, dflt_value, pk)
        return [ map { {
            name     => _text($_->[1]),
            type     => _text($_->[2]),
            nullable => $_->[3] || $_->[5] ? JSON::PP::false : JSON::PP::true,
            default  => defined($_->[4]) ? _text($_->[4]) : undef,
            pk       => $_->[5] ? JSON::PP::true : JSON::PP::false,
        } } @{ $self->_plain('PRAGMA table_info(' . $self->_name($table) . ')') } ];
    }
    # (PostgreSQL's information_schema hides the constraints of tables that the user may only read)
    my %key = map { $_->[0] => 1 } @{ $self->_plain($dialect eq 'pg'
        ? 'SELECT a.attname FROM pg_index i JOIN pg_class t ON t.oid = i.indrelid JOIN pg_namespace n ON n.oid = t.relnamespace'
            . ' JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = ANY(i.indkey)'
            . ' WHERE i.indisprimary AND n.nspname = current_schema() AND t.relname = ' . $self->_literal($table)
        : 'SELECT k.column_name FROM information_schema.key_column_usage k'
            . ' JOIN information_schema.table_constraints c ON c.constraint_name = k.constraint_name AND c.table_name = k.table_name'
            . " AND c.table_schema = k.table_schema WHERE c.constraint_type = 'PRIMARY KEY' AND k.table_name = " . $self->_literal($table)
            . (Lyn::Db::Connection::_schema_filter($dialect) =~ s/table_schema/k.table_schema/gr)) };
    my $rows = $self->_plain('SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_name = '
        . $self->_literal($table) . Lyn::Db::Connection::_schema_filter($dialect) . ' ORDER BY ordinal_position');
    return [ map { {
        name     => _text($_->[0]),
        type     => _text($_->[1]),
        nullable => uc($_->[2] // '') eq 'YES' ? JSON::PP::true : JSON::PP::false,
        default  => defined($_->[3]) ? _text($_->[3]) : undef,
        pk       => $key{ $_->[0] } ? JSON::PP::true : JSON::PP::false,
    } } @$rows ];
}

sub count ($self, $table) {
    return 0 + $self->_plain('SELECT COUNT(*) FROM ' . $self->_name($table))->[0][0];
}

# A page of a table's rows: { items, total, page, perPage, lastPage, hasMore, columns }
sub rows ($self, $table, $page, $per_page) {
    my $columns = $self->columns($table);
    my $total   = $self->count($table);
    my $last    = $total ? POSIX::ceil($total / $per_page) : 1;
    # (without an order, two pages could show the same row: the primary key, where there is one)
    my @key   = map { $self->_name($_->{name}) } grep { $_->{pk} } @$columns;
    my $order = @key ? ' ORDER BY ' . join(', ', @key) : '';
    my $offset = ($page - 1) * $per_page;
    my $read  = $offset >= $total ? { columns => [], rows => [] }
        : $self->read('SELECT * FROM ' . $self->_name($table) . "$order LIMIT $per_page OFFSET " . sprintf('%.0f', $offset), $per_page, 1);
    return {
        items    => $self->objects($read),
        total    => $total,
        page     => $page,
        perPage  => $per_page,
        lastPage => $last,
        hasMore  => $page < $last ? JSON::PP::true : JSON::PP::false,
        columns  => $columns,
    };
}

# Runs one reading statement (Lyn::Dev::SqlGuard->problem accepted it) on a connection that refuses writes, and keeps
# the first $keep rows, counting the rest: { columns, rows, count }. $own: the statement is Studio's
sub read ($self, $sql, $keep = 200, $own = 0) {
    my $conn = $self->{conn};
    return $self->_cli('PRAGMA query_only = ON; ' . _one_line($sql), $keep) unless $conn->{native};
    my $dbh     = $conn->{native};
    my $dialect = $conn->dialect;
    if ($dialect eq 'sqlite') {
        # Back to what it was whatever happens, or every write of the app would fail from then on
        my ($before) = $dbh->selectrow_array('PRAGMA query_only');
        my $restore = Lyn::Dev::Database::Finally->new(sub {
            $dbh->sqlite_progress_handler(0, undef) if $dbh->can('sqlite_progress_handler');
            $dbh->do('PRAGMA query_only = ' . ($before ? 'ON' : 'OFF'));
        });
        $dbh->do('PRAGMA query_only = ON');
        my $end = Time::HiRes::time() + $QUERY_SECONDS;
        $dbh->sqlite_progress_handler(10_000, sub { return Time::HiRes::time() > $end ? 1 : 0 }) if $dbh->can('sqlite_progress_handler');
        return _fetch($dbh, $sql, $keep);
    }
    return _fetch($dbh, $sql, $keep) if $conn->in_transaction || ($dialect eq 'other' && $own);
    if ($dialect eq 'other') {    # (a driver Lyn doesn't know: what the statement may have changed is taken back)
        eval { $dbh->begin_work } or die Lyn::HttpError->new(NO_READ_ONLY, status => 403);
        my $restore = Lyn::Dev::Database::Finally->new(sub { $dbh->rollback });
        return _fetch($dbh, $sql, $keep);
    }
    $dbh->do('SET TRANSACTION READ ONLY') if $dialect eq 'mysql';    # the next one
    $dbh->begin_work;
    my $restore = Lyn::Dev::Database::Finally->new(sub { $dbh->rollback });
    if ($dialect eq 'pg') {
        $dbh->do('SET TRANSACTION READ ONLY');
        $dbh->do('SET LOCAL statement_timeout = ' . $QUERY_SECONDS * 1000);
    }
    return _fetch($dbh, $sql, $keep);
}

# Runs any SQL. Returns how many rows the (last) statement changed.
sub write ($self, $sql) {
    my $conn = $self->{conn};
    if (!$conn->{native}) {
        my $text = _one_line($sql);
        my $read = $self->_cli("$text\n;SELECT changes();", undef);
        return 0 + ($read->{rows}[-1][0] // 0);
    }
    my $changed = 0;
    for my $statement (Lyn::Db::Migrator::_statements($sql)) {
        my $n = $conn->{native}->do($statement);
        $changed = defined($n) && $n > 0 ? 0 + $n : 0;
    }
    return $changed;
}

# The rows of read() as JSON objects with their columns in the statement's order
sub objects ($self, $read) {
    my @columns = @{ $read->{columns} };
    return [ map {
        my $row = $_;
        Lyn::Json::Pairs->new(map { $columns[$_] => cell($row->[$_]) } 0 .. $#columns);
    } @{ $read->{rows} } ];
}

# A value as the page can show it
sub cell ($value) {
    return undef unless defined $value;
    if (ref $value) {
        return JSON::PP->new->allow_nonref(1)->allow_blessed(1)->canonical(1)->encode($value) unless ref($value) eq 'SCALAR';
        $value = $$value;    # (a BLOB, from _cli)
    }
    return "$value" =~ /\A-?[0-9]+\z/ && abs($value) > MAX_SAFE_INTEGER ? "$value" : $value unless _is_text($value);
    return $value if utf8::is_utf8($value);
    my $chars = $value;
    return $chars if utf8::decode($chars);
    return 'binary, ' . (reverse(join ',', unpack '(A3)*', reverse length $value)) . ' bytes: 0x'
        . unpack('H*', substr($value, 0, 32)) . (length($value) > 32 ? '...' : '');
}

sub _is_text ($value) {
    require B;
    return B::svref_2object(\$value)->FLAGS & (B::SVf_POK() | B::SVp_POK()) ? 1 : 0;
}

sub _text ($value) { my $cell = cell($value) // ''; return "$cell" }

# (bytes, as the drivers want them)
sub _bytes ($text) { my $b = "$text"; utf8::encode($b) if utf8::is_utf8($b); return $b }
sub _name ($self, $name) { return _bytes($self->{conn}->quote_name($name)) }

sub _literal ($self, $text) {
    my $conn = $self->{conn};
    return $conn->{native} ? $conn->{native}->quote(_bytes($text)) : $conn->quote_val("$text");
}

# A statement of Studio's own: its rows
sub _plain ($self, $sql) {
    my $conn = $self->{conn};
    return $conn->{native} ? _fetch($conn->{native}, $sql, undef)->{rows} : $self->_cli($sql, undef)->{rows};
}

sub _fetch ($dbh, $sql, $keep) {
    local $dbh->{RaiseError} = 1;
    local $dbh->{PrintError} = 0;
    my $sth = $dbh->prepare($sql);
    $sth->execute;
    my @columns = map { _text($_) } @{ $sth->{NAME} // [] };
    my (@rows, $count);
    $count = 0;
    if (@columns) {
        while (my $row = $sth->fetchrow_arrayref) {
            push @rows, [@$row] if !defined($keep) || $count < $keep;
            $count++;
        }
    }
    $sth->finish;
    return { columns => \@columns, rows => \@rows, count => $count };
}

# ------------------------------------------------------------------------------------------------
# The sqlite3 command-line tool (Lyn::Db's driver without DBI)

# SQL as the tool may have it: on one line outside quotes, since it runs a line that starts with "." (.shell, .open) as
# a command of its own, and without comments
my %QUOTED = ("'" => qr/\G'[^']*+'/, '"' => qr/\G"[^"]*+"/, '`' => qr/\G`[^`]*+`/, '[' => qr/\G\[[^\]]*+\]/);
sub _one_line ($sql) {
    die "The SQL contains a NUL byte\n" if $sql =~ /\0/;
    my $out = '';
    pos($sql) = 0;
    while (pos($sql) < length $sql) {
        if (my $quoted = $QUOTED{ substr $sql, pos($sql), 1 }) {
            my $start = pos $sql;
            1 while $sql =~ /$quoted/gc;    # ('it''s' is read as 'it' and 's')
            die "A quote is not closed\n" if pos($sql) == $start || (pos($sql) < length $sql && $QUOTED{ substr $sql, pos($sql), 1 } // '') eq $quoted;
            my $text = substr $sql, $start, pos($sql) - $start;
            # (the tool reads a line's end in a text as \n alone)
            $text = "($text)" if $text =~ /\A'/ && $text =~ s/\r(?=\n)/'||char(13)||'/g;
            $out .= $text;
        } elsif ($sql =~ m{\G(?:--[^\n]*+|/\*.*?(?:\*/|\z)|\s++)}gcs) {
            $out .= ' ';
        } elsif ($sql =~ m{\G(?:[^'"`\[\s/-]++|[/-])}gc) {
            $out .= $&;
        }
    }
    return " $out";    # (a line that starts with a space is never one of the tool's commands)
}

# Runs SQL and reads the answer in the tool's quote mode, which gives each value as an SQL literal: { columns, rows,
# count }. The columns are known only when there are rows; a BLOB is a reference to its bytes. All but the first $keep
# rows are only counted, so a table of millions doesn't fill the memory.
sub _cli ($self, $sql, $keep) {
    my $path = $self->{conn}->path;
    $path = "./$path" if $path =~ /\A-/;
    my ($in, $out, $err) = (undef, undef, Symbol::gensym());
    my $pid = eval { IPC::Open3::open3($in, $out, $err, 'sqlite3', Lyn::Db::Connection->_sqlite_flags, '-quote', '-header', $path) }
        or die "Could not run the sqlite3 command-line tool: install sqlite3, or connect with a DBI handle\n";
    local $SIG{PIPE} = 'IGNORE';
    binmode $_, ':raw' for $in, $out, $err;
    $in->blocking(0);
    # (EXPLAIN as rows, like any other statement)
    my $send = ".explain off\n" . _bytes($sql) . "\n;\n";
    my ($said, $buffer, $end) = ('', '', Time::HiRes::time() + $QUERY_SECONDS);
    my $parse = _rows_reader($keep);
    my %open  = (fileno($out) => $out, fileno($err) => $err);
    my $stop;
    while (%open && !$stop) {
        my ($want_r, $want_w) = ('', '');
        vec($want_r, $_, 1) = 1 for keys %open;
        vec($want_w, fileno $in, 1) = 1 if $in;
        my $left = $end - Time::HiRes::time();
        $stop = 'The query took longer than ' . $QUERY_SECONDS . " seconds, so it was stopped\n" if $left <= 0;
        last if $stop;
        my $n = select(my $can_r = $want_r, my $can_w = $want_w, undef, $left);
        next if $n <= 0;
        if ($in && vec($can_w, fileno $in, 1)) {
            my $put = syswrite($in, $send, 65_536);
            substr($send, 0, $put, '') if $put;
            undef $in if !length($send) || (!defined($put) && !($!{EAGAIN} || $!{EINTR}));    # (undef closes it)
        }
        for my $fd (grep { vec($can_r, $_, 1) } keys %open) {
            my $got = sysread($open{$fd}, my $part, 262_144);
            next if !defined($got) && ($!{EAGAIN} || $!{EINTR});
            if (!$got) { delete $open{$fd}; next }
            if ($fd == fileno $err) { $said .= $part if length($said) < 4096; next }
            $buffer .= $part;
            eval { $parse->(\$buffer); 1 } or $stop = $@;
        }
    }
    undef $in;
    kill 'KILL', $pid if $stop;
    waitpid($pid, 0);
    my $failed = $? != 0;
    die $stop if $stop;
    if ($failed || length $said) {
        $said =~ s/\A(?:Runtime|Parse) error near line \d+: //;
        $said =~ s/\n[ \t].*//s;    # (the indented lines under the message are a piece of the SQL)
        $said =~ s/\s+\z//;
        die 'SQLite error: ' . (_text(substr $said, 0, 500) || 'the sqlite3 tool stopped') . "\n";
    }
    my $read = $parse->(undef);
    $read->{columns} = [ map { _text($_) } @{ $read->{columns} } ];
    return $read;
}

# A sub that takes the output so far (by reference; what it has read is removed), or undef at the end: the result
sub _rows_reader ($keep) {
    my (@row, $columns, @rows);
    my ($count, $from) = (0, 0);
    my $value = sub ($raw) {
        # ($raw: a value as an SQL literal)
        return undef if $raw eq 'NULL';
        return \(pack('H*', $1)) if $raw =~ /\AX'([0-9A-Fa-f]*)'\z/;
        if ($raw =~ /\A(unistr\()?'(.*)'\)?\z/s) {
            my ($escaped, $text) = ($1, $2 =~ s/''/'/gr);
            $text =~ s/\\(?:u([0-9A-Fa-f]{4})|(\\))/defined $2 ? '\\' : chr hex $1/ge if $escaped;    # (control characters)
            return $text;
        }
        return $raw =~ /\A[-+]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?\z/ ? _number($raw) : $raw;
    };
    return sub ($buffer) {
        return { columns => $columns // [], rows => \@rows, count => $count } unless $buffer;
        my $at = 0;    # where the value being read starts ($from: where to go on looking for its end)
        while ($at < length $$buffer) {
            my $end;
            if ($$buffer =~ /\G(?:unistr\(|X)?'/gc || substr($$buffer, $at) =~ /\A(?:u|un|uni|unis|unist|unistr|unistr\(|X)\z/) {
                last unless pos $$buffer;
                my $i = $from > pos($$buffer) ? $from : pos $$buffer;
                while (1) {
                    my $quote = index($$buffer, "'", $i);
                    # (the character after a quote tells whether it is the last one)
                    if ($quote < 0 || $quote + 1 >= length $$buffer) { $from = $quote < 0 ? length $$buffer : $quote; last }
                    if (substr($$buffer, $quote + 1, 1) eq "'") { $i = $quote + 2; next }
                    $end = $quote + 1;
                    last;
                }
                last unless defined $end;
                $end++ if substr($$buffer, $end, 1) eq ')';
            } elsif ($$buffer =~ /\G[^,\n]*(?=[,\n])/gc) {
                $end = pos $$buffer;
            }
            last if !defined($end) || $end >= length $$buffer;
            push @row, !defined($columns) || !defined($keep) || $count < $keep ? $value->(substr $$buffer, $at, $end - $at) : undef;
            if (substr($$buffer, $end, 1) eq "\n") {
                if (!defined $columns) { $columns = [@row] }
                else { push @rows, [@row] if !defined($keep) || $count < $keep; $count++ }
                @row = ();
            }
            $at = $end + 1;
            $from = 0;
            pos($$buffer) = $at;
        }
        substr($$buffer, 0, $at, '');
        $from = $from > $at ? $from - $at : 0;
        pos($$buffer) = 0;
        return;
    };
}

# (a whole number that Perl can't hold exactly stays text)
sub _number ($raw) { return $raw =~ /\A-?[0-9]{19,}\z/ && "@{[0 + $raw]}" ne $raw ? $raw : 0 + $raw }

package Lyn::Dev::Database::Finally;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Runs a sub when it goes out of scope, however that happens
sub new ($class, $run) { return bless { run => $run }, $class }
sub DESTROY ($self) {
    local ($@, $!, $?);
    eval { $self->{run}->(); 1 } or warn "Lyn Studio: $@";
    return;
}

1;
