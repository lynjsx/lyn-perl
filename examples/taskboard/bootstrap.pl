package TaskBoard::Store;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use POSIX qw(strftime);

use Lyn::Admin;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Permissions;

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

our $_BOOTSTRAPPED;
if (!$_BOOTSTRAPPED++) {
    # 1. Configure Admin top-level tabs
    Lyn::Admin->group('Dashboard',     icon => 'dashboard', order => 1, description => 'Live KPIs, status breakdown, and board overview');
    Lyn::Admin->group('Tasks & Audit', icon => 'tasks',     order => 2, description => 'Inspect sprint tasks, bulk CSV import, and audit log');
    Lyn::Admin->group('Users & Team',  icon => 'users',     order => 3, description => 'Workspace accounts, roles, and access overview');
    Lyn::Admin->group('Operations',    icon => 'settings',  order => 4, description => 'Runtime diagnostics and maintenance commands');

    # 2. Programmatic Admin Panels (admin-only — never exposed on public /_lyn/rpc)
    Lyn::Admin->register(
        'system_health',
        sub () {
            my $s = TaskBoard::Store->stats;
            return {
                status      => 'ok',
                framework   => 'lyn-perl',
                perl        => "$^V",
                tasks_count => $s->{total},
                uploads     => $s->{uploads},
                audit_rows  => scalar(@AUDIT),
                db_ready    => Lyn::Db->has_connection ? JSON::PP::true : JSON::PP::false,
            };
        },
        group       => 'Operations',
        type        => Lyn::Admin->DETAIL,
        title       => 'Runtime Diagnostics',
        description => 'Live runtime state and TaskBoard store metrics',
        order       => 1,
    );

    Lyn::Admin->register(
        'flush_cache',
        sub ($tag = 'all') {
            TaskBoard::Store->record_audit('cache.flush', 'admin', "Flushed cache tag: $tag", 'ok');
            return { ok => JSON::PP::true, flushed => $tag, status => 'ok' };
        },
        group        => 'Operations',
        type         => Lyn::Admin->ACTION,
        title        => 'Flush Cache',
        description  => 'Clear cached TaskBoard projections and record an audit event',
        order        => 2,
        danger       => 1,
        confirm      => 'Flush TaskBoard application cache now?',
        submit_label => 'Flush Cache',
        fields       => {
            tag => { type => 'select', label => 'Cache Scope', options => ['all', 'board', 'permissions'] },
        },
    );

    # 3. Define programmatic Permission Objects
    Lyn::Permissions->define('reports.export',  label => 'Export Sprint Reports',   category => 'Reports',    description => 'Download CSV and summary exports');
    Lyn::Permissions->define('ops.flush_cache', label => 'Flush Application Cache', category => 'Operations', description => 'Clear cached projections in Operations tab');

    # 4. Attach local SQLite DB (inside gitignored .lyn-cache/) and seed users + RBAC roles & groups
    eval {
        if (!Lyn::Db->has_connection) {
            my $root = dirname(File::Spec->rel2abs(__FILE__));
            my $cache_dir = File::Spec->catdir($root, '.lyn-cache');
            make_path($cache_dir) unless -d $cache_dir;
            my $db_path = File::Spec->catfile($cache_dir, 'taskboard.sqlite3');
            Lyn::Db->connect($db_path);
        }

        if (Lyn::Db->has_connection) {
            Lyn::Db->connection->execute(<<'SQL');
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    role TEXT NOT NULL DEFAULT 'member',
    password_hash TEXT NOT NULL,
    created_at TEXT NOT NULL
)
SQL
            my $existing = Lyn::Db->table('users')->count;
            if (!$existing) {
                my $now  = strftime('%Y-%m-%d %H:%M:%S', gmtime());
                my $hash = Lyn::Auth->hash_password('taskboard123', iterations => 1000);
                for my $u (
                    [ 'Maya Lin',   'maya@taskboard.dev',   'admin'  ],
                    [ 'Lucas Patel','lucas@taskboard.dev',  'lead'   ],
                    [ 'Samira Cho', 'samira@taskboard.dev', 'member' ],
                ) {
                    Lyn::Db->table('users')->insert({
                        name          => $u->[0],
                        email         => $u->[1],
                        role          => $u->[2],
                        password_hash => $hash,
                        created_at    => $now,
                    });
                }
            }

            Lyn::Permissions->ensure_tables;

            # Seed default Roles & User Groups idempotently
            if (!@{ Lyn::Permissions->list_roles }) {
                my $admin_r = Lyn::Permissions->create_role(
                    name        => 'Administrator',
                    slug        => 'administrator',
                    description => 'Full unrestricted access across TaskBoard and Admin Console',
                    permissions => ['*'],
                );
                my $lead_r = Lyn::Permissions->create_role(
                    name        => 'Sprint Lead',
                    slug        => 'sprint-lead',
                    description => 'Manage sprint tasks, board columns, analytics, and exports',
                    permissions => ['tasks.*', 'analytics.view', 'board.manage', 'reports.export'],
                );
                my $contrib_r = Lyn::Permissions->create_role(
                    name        => 'Contributor',
                    slug        => 'contributor',
                    description => 'Create and move tasks on the Kanban board',
                    permissions => ['tasks.create', 'tasks.move', 'tasks.view'],
                );
                Lyn::Permissions->create_role(
                    name        => 'Viewer',
                    slug        => 'viewer',
                    description => 'Read-only board and analytics access',
                    permissions => ['tasks.view', 'analytics.view'],
                );

                my $users = Lyn::Db->table('users')->order_by('id', 'asc')->get;
                my %uid_by_email = map { $_->{email} => $_->{id} } @$users;

                Lyn::Permissions->create_user_group(
                    name        => 'Core Maintainers',
                    slug        => 'core-maintainers',
                    description => 'Platform administrators with wildcard permissions',
                    role_ids    => [ $admin_r->{id} ],
                    member_ids  => [ grep { defined } $uid_by_email{'maya@taskboard.dev'} ],
                );
                Lyn::Permissions->create_user_group(
                    name        => 'Sprint Leads',
                    slug        => 'sprint-leads',
                    description => 'Engineering leads managing sprint workflow and analytics',
                    role_ids    => [ $lead_r->{id} ],
                    member_ids  => [ grep { defined } $uid_by_email{'lucas@taskboard.dev'} ],
                );
                Lyn::Permissions->create_user_group(
                    name        => 'Product Team',
                    slug        => 'product-team',
                    description => 'Day-to-day sprint contributors',
                    role_ids    => [ $contrib_r->{id} ],
                    member_ids  => [ grep { defined } $uid_by_email{'samira@taskboard.dev'} ],
                );
            }
        }
    };
}

1;
