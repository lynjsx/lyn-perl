# Runs once when the app starts: the Admin Console's tabs and panels, the permissions, and the sample accounts
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
use POSIX qw(strftime);
use Lyn::Admin;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Permissions;
use TaskBoard::Store;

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
            audit_rows  => scalar(@TaskBoard::Store::AUDIT),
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

# 4. The users, roles and groups in the database ("database" in lyn.json)
eval {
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

1;
