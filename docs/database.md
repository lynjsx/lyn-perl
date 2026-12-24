# Database, Query Builder, Models & Migrations

`Lyn::Db` ships a **zero-CPAN-dependency SQLite3 database layer** with a fluent Query Builder, lightweight `Lyn::Db::Model` (with automatic `live()` notifications), and migrations (`lynp migrate`, a schema builder) — plus seamless pluggable support for any **`DBI` `$dbh`** (`DBD::SQLite`, `DBD::Pg`, `DBD::mysql`, `DBD::ODBC`).

## Lazy Registration vs Eager Connection

Use `Lyn::Db->register` so requests that never touch the database incur **zero** connection or SQLite PRAGMA overhead, and keep `wal => 1` opt-in:

```perl
# app/boot.pl
use Lyn::Db;
use Lyn::Env;

Lyn::Db->register(sub {
    return Lyn::Db->connect(Lyn::Env->get('DB_PATH', 'storage/app.sqlite3'), wal => 1);
});

# Or plug in any existing DBI handle (PostgreSQL, MySQL, MariaDB, SQLite, ODBC):
# use DBI;
# my $dbh = DBI->connect($ENV{DATABASE_URL}, $user, $pass, { RaiseError => 1 });
# Lyn::Db->connect(':dbi:', dbh => $dbh);
```

### MySQL, MariaDB and PostgreSQL

```perl
use DBI;
my $dbh = DBI->connect('dbi:Pg:dbname=app', $user, $pass, { RaiseError => 1, AutoCommit => 1 });
Lyn::Db->connect(':dbi:', dbh => $dbh);

my $id = Db->table('notes')->insert({ title => 'Hi' });   # last_insert_id (Pg: the table's sequence)
Db->connection->dialect;                                  # 'pg', 'mysql' (DBD::mysql, DBD::MariaDB), 'sqlite' or 'other'
Db->connection->columns('notes');                         # information_schema, in column order
```

Names are quoted with backticks on MySQL/MariaDB and double quotes elsewhere. DBD drivers are CPAN modules: Lyn does not install them, and its tests cover these dialects with stand-in handles only.

### Multiple Named Connections

```perl
Lyn::Db->connect('storage/main.sqlite3',      name => 'default');
Lyn::Db->connect('storage/analytics.sqlite3', name => 'analytics');

my $events = Lyn::Db->table('page_views', 'analytics')->limit(50)->get;
```

## Fluent Query Builder

```perl
# Insert: the new row id (sqlite3 CLI, or DBI last_insert_id: SQLite, MySQL, Pg sequences)
my $id = Lyn::Db->table('tasks')->insert({
    title    => 'Ship v0.2',
    col      => 'todo',
    priority => 'high',
});

# Query with chained clauses
my $high = Lyn::Db->table('tasks')
    ->select('id', 'title', 'col')
    ->where('priority', 'high')
    ->where('col', 'IN', ['todo', 'doing'])
    ->order_by('id', 'DESC')
    ->limit(20)
    ->offset(0)
    ->get;

my $task   = Lyn::Db->table('tasks')->where('id', $id)->first;
my $done_n = Lyn::Db->table('tasks')->where('col', 'done')->count;
my $open   = Lyn::Db->table('tasks')->where('col', '!=', 'done')->exists_any;

# Joins, OR, NULL checks, grouping, aggregates
my $rows = Lyn::Db->table('notes')
    ->select('notes.title', 'users.name AS author')
    ->join('users', 'notes.user_id', '=', 'users.id')          # or left_join(...)
    ->where('notes.done', 0)->or_where('notes.pinned', 1)
    ->where_null('notes.deleted_at')                          # where_not_null(...)
    ->get;
my $per_user = Lyn::Db->table('notes')->select('user_id', 'COUNT(*) AS n', 'SUM(words) AS words')
    ->group_by('user_id')->having('COUNT(*)', '>', 5)->get;
my $titles   = Lyn::Db->table('notes')->pluck('title');             # [ ... ]
my $by_id    = Lyn::Db->table('notes')->pluck('title', 'id');       # { id => title }
my $words    = Lyn::Db->table('notes')->sum('words');               # avg, min, max

# Insert or update by unique columns (ON CONFLICT; ON DUPLICATE KEY on MySQL)
Lyn::Db->table('users')->upsert([ { email => 'ada@x.io', name => 'Ada' } ], unique_by => ['email'], update => ['name']);

# Update & Delete
Lyn::Db->table('tasks')->where('id', $id)->update({ col => 'done' });
Lyn::Db->table('tasks')->where('id', $id)->delete_rows;
# ... and how many rows that changed
my $n = Lyn::Db->table('tasks')->where('id', $id)->update_count({ col => 'done' });    # delete_count for a delete
```

An update or a delete changes every row that the `where` conditions match. After `limit`, `offset`, `join`, `group_by` or `having` it dies and changes nothing: pick the ids first (`my $ids = $query->pluck('id')`), then `where_in('id', $ids)->delete_rows`.

Operators are `=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE` and `NOT LIKE`; `where` and `or_where` also take `IN` and `NOT IN` with a list, `join` only the first seven. Any other dies: it isn't read as `=`.

## Lightweight Models with Automatic `live()` Sync

Subclass `Lyn::Db::Model` and set `live_channel` so `create`, `update_by_id`, and `destroy` broadcast to `live()` browser subscribers: at once outside a transaction, after the COMMIT inside one, and not at all if it rolls back.

Mass assignment is closed by default: a model lists the columns `create` and `update_by_id` may write with `fillable` (other keys are dropped), or the columns they never may with `guarded`. A model with neither dies on `create`/`update_by_id`. Names are compared trimmed, case-folded and with non-word characters removed, so `ROLE` or `r-ole` can't slip past a guarded `role`.

```perl
package App::Model::Task {
    use parent -norequire, 'Lyn::Db::Model';
    sub table_name   { 'tasks' }
    sub live_channel { 'tasks' }
    sub fillable     { qw(title col priority) }   # or: sub guarded { qw(id owner_id) }
}

my $task = App::Model::Task->create({ title => 'Build ORM', col => 'todo', priority => 'high' });
App::Model::Task->update_by_id($task->{id}, { col => 'done' });
App::Model::Task->destroy($task->{id});
```

### Relations and eager loading

```perl
package Note {
    our @ISA = ('Lyn::Db::Model');
    sub table_name { 'notes' }
    sub relations  { {
        user     => [ belongs_to => 'User' ],       # notes.user_id -> users.id
        comments => [ has_many   => 'Comment' ],    # comments.note_id -> notes.id
        cover    => [ has_one    => 'Image', foreign_key => 'owner_id' ],
    } }
}
package User {
    our @ISA = ('Lyn::Db::Model');
    sub table_name { 'users' }
    sub hidden     { qw(password) }                 # never in a loaded relation
}

my $notes = Note->with('user', 'comments.author')->order_by('id', 'DESC')->limit(20)->get;   # one query per relation
$notes->[0]{user}{name};
Note->related($notes->[0], 'comments')->where('approved', 1)->count;                         # a query for one row
User->visible(User->find(7));                                                                # without the hidden columns
```

Rows stay plain hashrefs, so `find`, `get` and `all` still return every column: use `visible` before you send a row to a page. `lynp make:model Note --migration` writes `app/Note.pm` and its migration.

## Transactions

`Lyn::Db->transaction` needs a DBI connection (`Lyn::Db->connect($dsn, dbh => $dbh)`); the sqlite3 CLI driver runs each statement in its own process, so it can't keep one open. Nested calls use savepoints. `Lyn::Db->after_commit($cb)` runs `$cb` once the surrounding transaction commits (now, outside one), and drops it on rollback:

```perl
Lyn::Db->transaction(sub ($conn) {
    my $order = App::Model::Order->create({ total => 42 });   # its live() notification waits for the COMMIT
    Lyn::Db->after_commit(sub { Lyn::Mail->send(...) });
});
```

In a transaction begun on the DBI handle directly (`$dbh->begin_work`), which Lyn can't follow, notifications and `after_commit` callbacks wait until it has ended and go out on the next `after_commit` or `Lyn::Db->flush_deferred`.

## Schema Migrations

```bash
lynp make:migration create_notes     # database/migrations/2026_12_18_101530_create_notes.pl
lynp migrate                         # run the ones not run yet, as one batch
lynp migrate:status
lynp migrate:rollback --steps=1      # undo the last batch
```

```perl
# database/migrations/2026_12_18_101530_create_notes.pl
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

return {
    up => sub ($schema, $db) {
        $schema->create('notes', sub ($t) {
            $t->id;
            $t->foreign_id('user_id')->constrained->cascade_on_delete;   # references users (id)
            $t->string('title', 140);
            $t->string('slug')->unique->nullable;
            $t->boolean('done')->default(0);
            $t->timestamps;                                              # created_at, updated_at
            $t->index('user_id', 'done');
        });
    },
    down => sub ($schema, $db) { $schema->drop('notes') },
};
```

```perl
# Column types
$t->string('a', 80);  $t->text('b');        $t->integer('c');   $t->big_integer('d');  $t->float('e');
$t->decimal('f', 10, 2);  $t->boolean('g');  $t->date('h');     $t->datetime('i');     $t->json('j');
# Modifiers: ->nullable ->default($value) ->default(\'CURRENT_TIMESTAMP') ->unique ->index ->references('users', 'id')

$schema->table('notes', sub ($t) { $t->string('color')->nullable; $t->drop_column('slug') });
$schema->rename('notes', 'entries');
$schema->drop_if_exists('entries');
$schema->raw('CREATE VIEW open_notes AS SELECT * FROM notes WHERE done = 0');
```

The commands connect as the app does, through `app/boot.pl` (or the `"database"` of lyn.json). With a DBI handle a migration that fails is rolled back (not on MySQL, which commits every schema change); the sqlite3 CLI keeps the steps that ran before the error. `drop_column` needs SQLite 3.35, and SQLite enforces foreign keys only after `PRAGMA foreign_keys = ON` on the connection.

### From `app/boot.pl`

```perl
Lyn::Db::Migrator->new->run([
    [ '001_create_tasks', 'CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL);' ],
    [ '002_add_assignee', "ALTER TABLE tasks ADD COLUMN assignee TEXT DEFAULT 'Team';" ],
]);
```

Both kinds are remembered by name in `_lyn_migrations`. `migrate:rollback` only undoes the ones in `database/migrations`.
