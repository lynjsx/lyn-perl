package Lyn::Dev::SqlGuard;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Keeps Lyn Studio's SQL runner read-only unless "Allow write queries" is on: one statement that starts as a read, and
# no word or function that writes, locks or opens files. Lyn::Dev::Database then runs it on a connection that refuses
# writes.
#
# Databases disagree about where comments and quotes end, and a write hides wherever this module and the server
# disagree, so spellings that could be read two ways are refused instead of guessed.

my %WORDS = map { $_ => 1 } qw(INSERT UPDATE DELETE MERGE UPSERT CREATE DROP ALTER TRUNCATE RENAME ATTACH DETACH VACUUM
    REINDEX ANALYZE ANALYSE GRANT REVOKE INTO COPY CALL EXEC EXECUTE DO LOCK UNLOCK SET RESET LOAD HANDLER PREPARE
    DEALLOCATE LISTEN NOTIFY CHECKPOINT CLUSTER BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE OUTFILE DUMPFILE UESCAPE SHUTDOWN
    KILL DBCC BACKUP RESTORE DENY RECONFIGURE WAITFOR WRITETEXT UPDATETEXT BULK);

# Functions that read or write the server's files, change something, wait, or run SQL given as text (also those the
# sqlite3 command-line tool adds)
my $FUNCTIONS = qr/\A(?:LOAD_EXTENSION|LOAD_FILE|READFILE|WRITEFILE|EDIT|FSDIR|LSDIR|ZIPFILE|FTS3_TOKENIZER|LO_.*|LOWRITE|LOREAD|NEXTVAL|SETVAL|LASTVAL
    |SET_CONFIG|SLEEP|BENCHMARK|XP_.*|SP_.*|OPENROWSET|OPENQUERY|OPENDATASOURCE|DBLINK.*|QUERY_TO_XML.*|CURSOR_TO_XML.*|TABLE_TO_XML.*
    |SCHEMA_TO_XML.*|DATABASE_TO_XML.*|GET_LOCK|RELEASE_LOCK|RELEASE_ALL_LOCKS|MASTER_.*_WAIT|SOURCE_POS_WAIT|SYS_EXEC|SYS_EVAL
    |PG_(?:READ_|LS_|FILE_|SLEEP|ADVISORY_|TRY_ADVISORY_|LOGICAL_|REPLICATION_|CREATE_|DROP_|COPY_|BACKUP_|START_BACKUP|STOP_BACKUP
    |STAT_RESET|STAT_FILE|WAL_REPLAY_|LOG_|TERMINATE_|CANCEL_|RELOAD_CONF|ROTATE_LOGFILE|SWITCH_WAL|PROMOTE|NOTIFY|EXPORT_SNAPSHOT).*)\z/xs;

# These take a table's or an index's name in parentheses; for the others, parentheses set the value
my %PRAGMAS_OF_A_TABLE = map { $_ => 1 } qw(table_info table_xinfo index_list index_info index_xinfo foreign_key_list
    foreign_key_check integrity_check quick_check);
my %PRAGMAS = (%PRAGMAS_OF_A_TABLE, map { $_ => 1 } qw(database_list collation_list compile_options function_list
    module_list pragma_list table_list user_version schema_version application_id page_count page_size freelist_count
    encoding journal_mode foreign_keys data_version auto_vacuum cache_size synchronous busy_timeout query_only));

# Why $sql (UTF-8 bytes) can't run as a read on a database of this dialect (Lyn::Db: sqlite, mysql, pg, other), or
# undef when it can
sub problem ($class, $sql, $dialect) {
    my $tokens = _tokens($sql, $dialect);
    return $tokens unless ref $tokens;
    pop @$tokens while @$tokens && $tokens->[-1][1] eq ';';
    return 'only one statement at a time' if grep { $_->[1] eq ';' } @$tokens;
    my $first = @$tokens && $tokens->[0][0] eq 'word' ? uc $tokens->[0][1] : '';
    return _pragma_problem(@$tokens[ 1 .. $#$tokens ]) if $first eq 'PRAGMA';
    return 'a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA'
        unless $first =~ /\A(?:SELECT|WITH|VALUES|EXPLAIN|SHOW|DESCRIBE|DESC)\z/;
    for my $i (0 .. $#$tokens) {
        my ($kind, $text) = @{ $tokens->[$i] };
        my $upper = uc($kind eq 'name' ? substr($text, 1, -1) =~ s/\A\s+|\s+\z//gr : $text);
        if ($kind eq 'word' && $i > 0 && ($first ne 'SHOW' || $upper eq 'INTO')) {    # (SHOW CREATE TABLE is a read)
            # Servers read 1.0INTO as 1.0 INTO
            my $digit = $upper =~ /\A[0-9]/;
            for (my $at = 0; $at == 0 || ($digit && $at < length $upper); $at++) {
                return substr($upper, $at) . ' is not for reading' if $WORDS{ substr($upper, $at) };
            }
        }
        return "$upper() does more than read the database"
            if ($kind eq 'word' || $kind eq 'name') && (($tokens->[ $i + 1 ] // [])->[1] // '') eq '(' && $upper =~ $FUNCTIONS;
    }
    return undef;
}

sub _pragma_problem (@tokens) {
    splice(@tokens, 0, 2) if @tokens > 1 && $tokens[1][1] eq '.';    # main.
    my $name = lc(($tokens[0] // [])->[1] // '');
    return "PRAGMA $name is not one of those that only read" unless @tokens && $tokens[0][0] eq 'word' && $PRAGMAS{$name};
    my @rest = @tokens[ 1 .. $#tokens ];
    my $of_table = @rest == 3 && $rest[0][1] eq '(' && $rest[1][0] ne 'mark' && $rest[2][1] eq ')' && $PRAGMAS_OF_A_TABLE{$name};
    return !@rest || $of_table ? undef : "PRAGMA $name would set a value";
}

# $sql as [kind, text]: words, quoted names, strings and other marks, without comments; or, as text, why it can't be
# told for sure
sub _tokens ($sql, $dialect) {
    return 'it contains a NUL byte' if $sql =~ /\0/;
    my @tokens;
    pos($sql) = 0;
    while (pos($sql) < length $sql) {
        my $at = pos $sql;
        next if $sql =~ /\G[ \t\n\r\f\x0b]+/gc;
        if ($sql =~ /\G--([^\n]*)/gc) {
            my $comment = $1;
            return 'a -- comment needs a space after the dashes (MySQL reads --1 as arithmetic)'
                if $dialect eq 'mysql' && $comment !~ /\A(?:[ \t\r]|\z)/;
            return 'a comment contains a carriage return' if $comment =~ s/\r+\z//r =~ /\r/;
            next;
        }
        if ($sql =~ m{\G/\*}gc) {
            my $end = index($sql, '*/', $at + 2);
            my $comment = $end < 0 ? '' : substr($sql, $at + 2, $end - $at - 1);
            return 'a comment is nested, not closed, or one that the server runs (/*! */)'
                if $end < 0 || $comment =~ m{/\*} || $comment =~ /\A(?:!|\+|M!)/;
            pos($sql) = $end + 2;
            next;
        }
        my $char = substr($sql, $at, 1);
        return 'it has a # comment; use -- instead' if $char eq '#' && $dialect eq 'mysql';
        return 'it has a dollar-quoted string' if $dialect eq 'pg' && $char eq '$' && $sql =~ /\G\$(?:[A-Za-z_\x80-\xff][\w\x80-\xff]*)?\$/a;
        if ($char eq "'" || $char eq '"' || ($char eq '`' && $dialect ne 'pg') || ($char eq '[' && $dialect !~ /\A(?:pg|mysql)\z/)) {
            my $close = $char eq '[' ? ']' : $char;
            my $end = $at;
            while (1) {
                $end = index($sql, $close, $end + 1);
                return 'a quote is not closed' if $end < 0;
                # (SQL Server doubles a ] too; SQLite doesn't)
                last unless substr($sql, $end + 1, 1) eq $close && ($close ne ']' || $dialect eq 'other');
                $end++;
            }
            my $text = substr($sql, $at, $end - $at + 1);
            return 'a backslash inside quotes can be read two ways' if $dialect ne 'sqlite' && $char ne '[' && $text =~ /\\/;
            push @tokens, [ $char eq "'" ? 'string' : 'name', $text ];
            pos($sql) = $end + 1;
            next;
        }
        if ($sql =~ /\G([\w\x80-\xff][\w\$\x80-\xff]*)/gca) {
            my $word = $1;
            if ($word =~ /[\xC2\xE1-\xE3]/) {
                my $chars = $word;
                return 'it has a space outside quotes that is not an ordinary one'
                    if !utf8::decode($chars) || $chars =~ /[\p{Z}\x{85}]/;
            }
            return 'it has a dollar-quoted string' if $dialect eq 'pg' && $word =~ /\A[0-9]/ && $word =~ /\$/;
            push @tokens, [ 'word', $word ];
            next;
        }
        push @tokens, [ 'mark', $char ];
        pos($sql) = $at + 1;
    }
    return \@tokens;
}

1;
