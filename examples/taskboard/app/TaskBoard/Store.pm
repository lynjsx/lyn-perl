package TaskBoard::Store;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use POSIX qw(strftime);

use Lyn::Db;

our $SEQ = 4 unless defined $SEQ;
our @TASKS;
unless (@TASKS) {
    @TASKS = (
        { id => 't1', title => 'Ship .lynp JSX parser',          col => 'done',  priority => 'high',   assignee => 'Larry' },
        { id => 't2', title => 'Wire PSGI & Mojolicious helper', col => 'doing', priority => 'high',   assignee => 'Randal' },
        { id => 't3', title => 'Build Drag-and-Drop Kanban',     col => 'doing', priority => 'medium', assignee => 'Damian' },
        { id => 't4', title => 'Publish CPAN-ready Makefile.PL', col => 'todo',  priority => 'low',    assignee => 'Audrey' },
    );
}
our @UPLOADS;
our @AUDIT;
unless (@AUDIT) {
    @AUDIT = (
        { id => 'a1', at => '2026-01-15 09:10:00', actor => 'maya@taskboard.dev',   action => 'board.init',  detail => 'Initialized Sprint 12 board with 4 tasks', status => 'ok' },
        { id => 'a2', at => '2026-01-15 10:25:00', actor => 'lucas@taskboard.dev',  action => 'task.move',   detail => 'Moved t1 to done',                         status => 'done' },
        { id => 'a3', at => '2026-01-15 11:40:00', actor => 'samira@taskboard.dev', action => 'task.update', detail => 'Assigned priority high on t2',              status => 'active' },
    );
}

sub list ($class = __PACKAGE__) {
    return [ map { { %$_ } } @TASKS ];
}

sub create ($class, $title, $priority = 'medium', $assignee = 'Team', $col = 'todo') {
    $SEQ++;
    $col = 'todo' unless grep { $_ eq ($col // '') } ('todo', 'doing', 'done');
    $priority = 'medium' unless grep { $_ eq ($priority // '') } ('high', 'medium', 'low');
    my $task = {
        id       => "t$SEQ",
        title    => $title,
        col      => $col,
        priority => $priority,
        assignee => $assignee || 'Team',
    };
    push @TASKS, $task;
    $class->record_audit('task.create', 'board', "Created $task->{id}: $title", 'ok');
    return $class->list;
}

sub move ($class, $id, $col) {
    for my $t (@TASKS) {
        if ($t->{id} eq "$id") {
            $t->{col} = $col;
            $class->record_audit('task.move', 'board', "Moved $id to $col", 'ok');
            last;
        }
    }
    return $class->list;
}

sub remove ($class, $id) {
    @TASKS = grep { $_->{id} ne "$id" } @TASKS;
    $class->record_audit('task.delete', 'board', "Deleted $id", 'warning');
    return $class->list;
}

sub record_upload ($class, $meta) {
    unshift @UPLOADS, $meta;
    pop @UPLOADS while @UPLOADS > 20;
    $class->record_audit('asset.upload', 'board', "Uploaded $meta->{filename} ($meta->{size} bytes)", 'ok');
    return $meta;
}

sub record_audit ($class, $action, $actor = 'system', $detail = '', $status = 'ok') {
    my $n = scalar(@AUDIT) + 1;
    unshift @AUDIT, {
        id     => "a$n",
        at     => strftime('%Y-%m-%d %H:%M:%S', gmtime()),
        actor  => $actor,
        action => $action,
        detail => $detail,
        status => $status,
    };
    pop @AUDIT while @AUDIT > 100;
    return $AUDIT[0];
}

sub audit_log ($class = __PACKAGE__, $limit = 50) {
    $limit = int($limit // 50);
    $limit = 1 if $limit < 1;
    $limit = 100 if $limit > 100;
    my $end = $limit - 1;
    $end = $#AUDIT if $end > $#AUDIT;
    return [] if $end < 0;
    return [ map { { %$_ } } @AUDIT[0 .. $end] ];
}

sub import_csv ($class, $csv_text, $dry_run = 0) {
    $csv_text //= '';
    $csv_text =~ s/\A\x{FEFF}//;
    $csv_text =~ s/\r\n/\n/g;
    $csv_text =~ s/\r/\n/g;

    my @lines = grep { /\S/ } split /\n/, $csv_text;
    return {
        dry_run    => $dry_run ? JSON::PP::true : JSON::PP::false,
        total_rows => 0,
        imported   => 0,
        skipped    => 0,
        created    => [],
        errors     => [ { row => 1, error => 'CSV file is empty' } ],
    } unless @lines;

    my $parse_row = sub ($line) {
        my @cols;
        my $cur = '';
        my $in_q = 0;
        my $len = length($line);
        for (my $i = 0; $i < $len; $i++) {
            my $ch = substr($line, $i, 1);
            if ($in_q) {
                if ($ch eq '"' && $i + 1 < $len && substr($line, $i + 1, 1) eq '"') {
                    $cur .= '"';
                    $i++;
                } elsif ($ch eq '"') {
                    $in_q = 0;
                } else {
                    $cur .= $ch;
                }
            } elsif ($ch eq '"') {
                $in_q = 1;
            } elsif ($ch eq ',') {
                push @cols, $cur;
                $cur = '';
            } else {
                $cur .= $ch;
            }
        }
        push @cols, $cur;
        s/\A\s+|\s+\z//g for @cols;
        return @cols;
    };

    my @headers = map { lc($_) } $parse_row->(shift @lines);
    my %h_idx;
    for my $i (0 .. $#headers) {
        $h_idx{$headers[$i]} = $i;
    }

    my (@created, @errors);
    my $imported = 0;
    my $skipped  = 0;
    my $row_num  = 1;

    for my $line (@lines) {
        $row_num++;
        my @vals = $parse_row->($line);
        my $get = sub ($k) { exists($h_idx{$k}) ? ($vals[$h_idx{$k}] // '') : '' };

        my $title    = $get->('title');
        my $priority = lc($get->('priority') || 'medium');
        my $assignee = $get->('assignee') || 'Team';
        my $col      = lc($get->('col') || $get->('column') || 'todo');

        if (length($title) < 2) {
            $skipped++;
            push @errors, { row => $row_num, error => 'Title must be at least 2 characters' };
            next;
        }
        if (!grep { $_ eq $priority } ('high', 'medium', 'low')) {
            $skipped++;
            push @errors, { row => $row_num, error => "Invalid priority '$priority' (use high, medium, low)" };
            next;
        }
        if (!grep { $_ eq $col } ('todo', 'doing', 'done')) {
            $skipped++;
            push @errors, { row => $row_num, error => "Invalid column '$col' (use todo, doing, done)" };
            next;
        }

        if ($dry_run) {
            push @created, { title => $title, priority => $priority, assignee => $assignee, col => $col };
            $imported++;
        } else {
            $class->create($title, $priority, $assignee, $col);
            push @created, { %{ $TASKS[-1] } };
            $imported++;
        }
    }

    return {
        dry_run    => $dry_run ? JSON::PP::true : JSON::PP::false,
        total_rows => scalar(@lines),
        imported   => $imported,
        skipped    => $skipped,
        created    => \@created,
        errors     => \@errors,
    };
}

sub stats ($class = __PACKAGE__) {
    my %by_col = (todo => 0, doing => 0, done => 0);
    $by_col{ $_->{col} }++ for @TASKS;
    return {
        total   => scalar(@TASKS),
        by_col  => \%by_col,
        uploads => scalar(@UPLOADS),
    };
}

# ------------------------------------------------------------------------------------------------
# Admin Console Groups, Programmatic Panels & Granular RBAC Seeding (idempotent)

1;
