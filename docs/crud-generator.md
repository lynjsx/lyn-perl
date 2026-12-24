# Generate a CRUD Page (`lynp make:crud`)

**CRUD** stands for **C**reate, **R**ead, **U**pdate and **D**elete: the four things almost every admin screen does with a database table. `lynp make:crud` writes one `.lynp` file that does all four for a table, so you get a working page in seconds and then change it like any other code you wrote.

```bash
lynp make:crud Task
```

This guide assumes no prior Lyn experience. If you have never written a `.lynp` file, skim [Getting Started](getting-started.md) first. You don't need it to follow along.

- [What you get](#what-you-get)
- [Quick start: a Tasks page in 5 steps](#quick-start-a-tasks-page-in-5-steps)
- [A tour of the generated file](#a-tour-of-the-generated-file)
- [Command options](#command-options)
- [Recipes: changing the page](#recipes-changing-the-page)
- [When the table changes](#when-the-table-changes)
- [What the generator already secures for you](#what-the-generator-already-secures-for-you)
- [Troubleshooting](#troubleshooting)
- [FAQ](#faq)

## What you get

```text
┌──────────────────────────────────────────────────────────────────┐
│ Tasks                    [ Search tasks...    ]  [+ New task]    │
├──────────────────────────────────────────────────────────────────┤
│ ID ▼   Title            Priority   Done   Notes      Actions     │
│ #37    Write the docs   3          1      ...        Edit Delete │
│ #36    Fix login bug    1          0                 Edit Delete │
│ ...                                                              │
├──────────────────────────────────────────────────────────────────┤
│ 37 total                        [Prev]  Page 1 / 3  [Next]       │
└──────────────────────────────────────────────────────────────────┘
```

One file, `ui/pages/tasks.lynp`, served at `/tasks`, with:

- **A table** of rows, newest first. Click a column header to sort; click again to reverse.
- **Search**: type in the box and the rows filter as you type. The search runs in SQL, so it covers every row, not only the visible page.
- **Paging**: 15 rows per page with Prev/Next. The database does the paging too.
- **A Create/Edit form** whose inputs match the column types: a checkbox for booleans, a number input for numbers, an email input for emails, a textarea for long text, a dropdown for a fixed list of values.
- **Validation on the server**, with readable messages such as `Title is required. Priority must be an integer.`
- **Delete with confirmation**: the first click turns the button into "Really delete?" and the second click deletes.
- **No JavaScript to write.** The buttons call Perl functions on the server for you.

## Quick start: a Tasks page in 5 steps

### Step 1: Create an app (skip if you have one)

```bash
lynp new my-app
cd my-app
```

### Step 2: Create the table

A **migration** is a file with a change to the database's tables. `make:crud` can write it with the page: name the fields
(`lynp make:crud Task --fields=title:string,done:bool,notes:text:nullable`), run `lynp migrate`, and go on with step 4. For
more than that, such as defaults, make the table first, and `make:crud` reads its columns:

```bash
lynp make:migration create_tasks
```

Open the file it names (in `database/migrations/`) and write the columns in its `up`:

```perl
    up => sub ($schema, $db) {
        $schema->create('tasks', sub ($t) {
            $t->id;
            $t->string('title');
            $t->integer('priority')->default(1);
            $t->boolean('done')->default(0);
            $t->text('notes')->nullable;
            $t->timestamps;
        });
    },
```

Then run it:

```bash
lynp migrate
```

The table is now in `database/app.sqlite`, the file `lyn.json` names under `"database"`. It was created just now, on its
first use.

Things to notice:

- The table name is the **plural, snake_case** form of the model name: `Task` → `tasks`, `BlogPost` → `blog_posts`. `make:crud` looks for exactly that name.
- A column is **required** in the form unless it is `->nullable`.
- `id`, `created_at`, `updated_at` and `deleted_at` never appear in the form. The database fills them in, or you do in code.

> **Never ran a migration before?** The database remembers the names of the migrations it ran, so `lynp migrate` runs each one once. To change the table later, make *another* one, such as `lynp make:migration add_due_date_to_tasks`, and run `lynp migrate` again. Don't edit the first one: it has already run. See [Schema Migrations](database.md#schema-migrations).

Your app was made before `lynp new` wrote these files, or its database is not SQLite? [Upgrading an existing project](project-structure.md#upgrading-an-existing-project) and [Database](database.md) show how to name a database.

### Step 3: Generate the page

```bash
lynp make:crud Task
```

```text
Generated CRUD page: /home/you/my-app/ui/pages/tasks.lynp
  Route:     /tasks
  Component: Tasks
  Table:     tasks
  Fields:    title:string, priority:int, done:bool, notes:text (optional)
  Mode:      Paginated table (search, sort and paging in SQL)

Next steps:
  lynp serve
  Open http://127.0.0.1:8080/tasks

Whoever is signed in may open the page and change its rows: sign up at http://127.0.0.1:8080/register.
```

Check the `Fields:` line. If it says `name:string, status:string (optional)` instead of your columns, the generator could not find the table: it wrote a migration with those two, too. See [Troubleshooting](#troubleshooting).

### Step 4: Run it

```bash
lynp serve
```

Open `http://127.0.0.1:8080/tasks` and try everything:

1. Click **+ New task** and press **Save** with the form empty. You get `Title is required. Priority is required.`
2. Fill in a title and priority, tick **Done**, and Save. The row appears at the top.
3. Click **Edit**, change the title, and Save.
4. Type part of a title in the search box.
5. Click the **Priority** header to sort, then click it again.
6. Click **Delete**, then **Really delete?**

### Step 5: Make it yours

The generated file is ordinary code that now belongs to you. Commit it to git, then change it freely: the [recipes](#recipes-changing-the-page) below cover the most common changes. Running `make:crud` again will **not** overwrite your edits unless you pass `--force`.

## A tour of the generated file

Open `ui/pages/tasks.lynp`. It has four parts, top to bottom:

| Part | Kind | What it does |
| --- | --- | --- |
| `sub list_tasks(...)` | Server function | Searches, sorts and pages the rows with SQL |
| `sub save_task($input)` | Server function | Validates the form and inserts or updates a row |
| `sub delete_task($id)` | Server function | Deletes one row |
| `sub Tasks()` | Page component | The page: state, the form, the table and the paging buttons |

### Server functions and why there is no JavaScript

A `sub` whose name starts with a **lowercase** letter and that touches the database (`Db->...`) is a **server function**. Its code always runs in Perl on the server and never ships to the browser.

When a button's `onClick` handler calls a server function, Lyn turns that call into a small HTTP request (an *RPC*) and waits for the answer for you:

```perl
<button onClick={sub { $items = list_tasks('', 'id', 'desc', 2, 15)->{items}; }}>Page 2</button>
```

You write a normal Perl function call. Lyn handles the network request, the JSON, waiting for the response, and the security headers. If the server function dies, the error comes back as `$@` in an `eval` block, the way you would expect in Perl:

```perl
eval { save_task($payload); };
if ($@) {
    $error = $@;      # e.g. "Title is required."
    return;
}
```

### `list_tasks`: search, sort and page in SQL

```perl
sub list_tasks($search = '', $sort_by = 'id', $sort_dir = 'desc', $page = 1, $per_page = 15) {
    my @columns = ('id', 'title', 'priority', 'done', 'notes');   # the only columns you may sort by
    my @search  = ('title', 'notes');                             # the columns the search box looks in
    ...
    # Filters: each entry of @where is one SQL condition with `?` placeholders; its values go in @params
    my (@where, @params);
    ...
    return { items => $items, total => $total, page => $current, last_page => $last_page };
}
```

The query asks for `id` and `@columns` only, so nothing else of the table reaches the browser: a column you want in the page has to be in `@columns`. Whole numbers
beyond 9007199254740991, which JavaScript would round, go there as text and come back digit by digit, so Edit and Delete
find the row they were clicked on.

The browser sends the arguments, so the function treats them as untrusted input. A sort column outside `@columns` falls back to `id`, the direction is either `ASC` or `DESC`, `$per_page` stays between 1 and 500, and the search text is passed as a bound `?` parameter, never pasted into the SQL.

### `save_task`: validate, then insert or update

```perl
rate_limit(max => 60, per => 60);           # at most 60 saves per minute per visitor
sub save_task($input = {}) {
    ...
    my $clean = eval {
        validate($input, {
            'title'    => 'required',
            'priority' => 'required|int',
            'done'     => 'nullable|bool',
            'notes'    => 'nullable',
        });
    };
    ...
}
```

- `validate()` returns **only the fields listed in the rules**. If someone adds `is_admin => 1` to the request, it is ignored.
- Failed rules become one readable message, `Title is required. Priority must be an integer.`, which the form shows in red.
- Checkboxes are stored as `1` or `0`. An unticked checkbox is `0`.
- Optional fields left empty are stored as `NULL`, not as an empty string.
- With an `id` the row is updated, and only what differs is written; without one a new row is inserted and its new `id` returned.
- When no row was saved, because it is gone or a trigger keeps it as it was, the form says so: `Not saved: there is no #7 any more`. Delete does the same.

### `Tasks()`: the page

```perl
sub Tasks() {
    Page->title('Tasks');
    my $columns = [
        { key => 'title',    label => 'Title',    input => 'text',     required => 1 },
        { key => 'priority', label => 'Priority', input => 'number',   required => 1 },
        { key => 'done',     label => 'Done',     input => 'checkbox', required => 0 },
        { key => 'notes',    label => 'Notes',    input => 'textarea', required => 0 },
    ];
    my $per_page = 15;   # rows per page (at most 500)
    my $first = list_tasks('', 'id', 'desc', 1, $per_page);   # runs on the server, during the first render

    my $items  = state($first->{items});
    ...
```

`$columns` describes each field once: the form builds its inputs from it, and the table builds its headers and cells from it. `state(...)` creates a **reactive variable**: when a click handler assigns to it, every part of the page that shows it updates automatically.

| State | Holds |
| --- | --- |
| `$items`, `$total`, `$page`, `$last_page` | The current page of rows and the paging numbers |
| `$search`, `$sort_by`, `$sort_dir` | What the user typed and clicked |
| `$show_form`, `$editing_id`, `$draft`, `$error` | The form: open or closed, which row (`undef` = new), the values being typed, the error message |
| `$confirm_id` | The row whose Delete button currently says "Really delete?" |

`$reload->($page_number)` asks `list_tasks` for fresh rows using the current search and sort. Every button that changes something calls it afterwards.

## Command options

```text
lynp make:crud <Model> [dir] [--fields=...] [--virtual] [--public] [--force]
```

| Option | Meaning | Example |
| --- | --- | --- |
| `<Model>` | Singular name in `CamelCase`, or a model class | `Task`, `BlogPost`, `App::Model::Invoice` |
| `[dir]` | The app folder (default: the current folder) | `lynp make:crud Task ./my-app` |
| `--fields=...` | List the fields yourself instead of reading the table. A table that isn't there gets a migration with them. `name:type` after the model says the same | `--fields=title:string,done:bool` |
| `--virtual` | Scrolling list instead of pages (see below) | `lynp make:crud LogEntry --virtual` |
| `--public` | Everybody can open the page and call its functions. Without it one must be signed in, and be an admin for the table of accounts (`--auth` says that too) | `lynp make:crud Faq --public` |
| `--force` | Overwrite an existing page (your edits are lost) | `lynp make:crud Task --force` |

### How names are chosen

| Model | Table | File and URL | Component | Functions |
| --- | --- | --- | --- | --- |
| `Task` | `tasks` | `ui/pages/tasks.lynp` → `/tasks` | `Tasks` | `list_tasks`, `save_task`, `delete_task` |
| `Category` | `categories` | `categories.lynp` → `/categories` | `Categories` | `list_categories`, `save_category`, `delete_category` |
| `Box` | `boxes` | `boxes.lynp` → `/boxes` | `Boxes` | `list_boxes`, `save_box`, `delete_box` |
| `BlogPost` | `blog_posts` | `blog-posts.lynp` → `/blog-posts` | `BlogPosts` | `list_blog_posts`, `save_blog_post`, ... |
| `News` | `news` | `news.lynp` → `/news` | `News` | `list_news`, `save_news`, ... |
| `App::Model::Invoice` | its `table_name`, else `invoices` | `invoices.lynp` → `/invoices` | `Invoices` | `list_invoices`, ... |

A model class (a `Lyn::Db::Model` subclass loaded by `app/boot.pl`) can name its own table:

```perl
# app/boot.pl
package App::Model::Todo {
    use parent -norequire, 'Lyn::Db::Model';
    sub table_name { 'tasks' }    # make:crud App::Model::Todo uses the `tasks` table, at /todos
}
```

Names may only use letters, digits and `_`, and must start with a letter. `Bad Name` and `1Task` are refused.

### Choosing the fields

**From the database (default).** Without `--fields`, `make:crud` runs your `app/boot.pl`, then reads the table's columns:

| Column type in SQLite | Field type | Form input |
| --- | --- | --- |
| `INTEGER`, `INT`, `BIGINT` | `int` | number |
| `REAL`, `FLOAT`, `DOUBLE`, `DECIMAL`, `NUMERIC` | `float` | number |
| `BOOLEAN`, `BOOL` | `bool` | checkbox |
| `TEXT` named like `notes`, `description`, `body`, `content`, `bio`, `summary`, `comment`, `message`, `details` | `text` | textarea |
| any other `TEXT`, `VARCHAR`, `CHAR` | `string` | text input |

Columns that hold secrets by their names (`password_hash`, `remember_token`) or decide who may do what (`role`, `is_admin`, `permissions`) are left out, and a comment in the page names them. `--fields` can name them.

`NOT NULL` columns are required. Other databases only report column names, so their fields all become optional strings. Pass `--fields` there instead.

**By hand (`--fields`).** List `name:type`, separated by commas. Add `:nullable` to make a field optional:

```bash
lynp make:crud Product --fields=name:string,price:float,contact:email:nullable,description:text:nullable
lynp make:crud Ticket "--fields=title,status:enum(open|in progress|closed),cost:float:nullable"
```

| Type | Form input | Server rule | Searched? |
| --- | --- | --- | --- |
| `string` (default) | text input | — | yes |
| `text` | textarea | — | yes |
| `int`, `integer` | number input | `int` | no |
| `float`, `number` | number input | `numeric` | no |
| `bool`, `boolean` | checkbox | `bool` (unticked = 0, never "required") | no |
| `email` | email input | `email` | yes |
| `enum(a\|b\|c)` | dropdown with those options | `in:a,b,c` | yes |

Every field is `required` unless it has `:nullable`. Quote the whole `--fields=...` argument when an `enum` option has a space, as in the `Ticket` example. Enum options may use letters, digits, spaces, `_`, `.` and `-`.

A type that isn't in the list is refused. When the table isn't in the database, and no migration makes it yet, `--fields` also writes `database/migrations/<time>_create_<table>.pl`: `lynp migrate` runs it.

### Paginated or virtual (`--virtual`)

| | Paginated (default) | `--virtual` |
| --- | --- | --- |
| Loads | 15 rows per request | Up to 500 rows at once |
| Moves through rows by | Prev/Next buttons | Scrolling (only ~22 rows are drawn at any time) |
| Good for | Any size of table | Up to a few thousand rows, quick scanning |
| Footer | `37 total`, `Page 1 / 3` | `Showing the first 500 of 1200` (search to narrow) |

Both modes search and sort in SQL.

### Who may open the page (`--public`)

`make:crud` writes `auth();` above every function and the page, and `auth('admin');` for the table of accounts (`users`).
`--public` leaves them out:

```perl
auth();
sub list_tasks(...) { ... }
```

A signed-out visitor is sent to `login_path` from `lyn.json`, or to the app's page at `/login`; without either the answer is **401 Authentication required**. Each server function answers 401. Your app decides who is signed in, usually with `Lyn::Auth->session_middleware`. See [Auth & Sessions](auth-and-middleware.md).

To allow only some users, put an ability in the parentheses: `auth('admin');` allows users whose `role`, `roles`, `abilities` or `permissions` include `admin`.

## Recipes: changing the page

Each recipe names the part of the file to change. After saving, reload the page: `lynp serve` picks up the change itself.

### 1. Show more rows per page

In the page component:

```perl
my $per_page = 50;   # rows per page (at most 500)
```

### 2. Rename a label, reorder the form, hide a column from the table

Everything about how a field *looks* is in `$columns`:

```perl
my $columns = [
    { key => 'title',    label => 'What needs doing?', input => 'text',     required => 1 },   # new label
    { key => 'done',     label => 'Done',              input => 'checkbox', required => 0 },   # moved up
    { key => 'priority', label => 'Priority',          input => 'number',   required => 1 },
    { key => 'notes',    label => 'Notes',             input => 'textarea', required => 0, in_table => 0 },
];
```

- The order of `$columns` is the order of the form inputs and of the table columns.
- `in_table => 0` keeps `notes` in the form but removes it from the table, which helps with long text.
- To change the label in **error messages** too, edit `%labels` at the top of `save_task`.

### 3. Make a field stricter

Add rules in `save_task`, separated by `|`:

```perl
validate($input, {
    'title'    => 'required|min:3|max:120',   # 3 to 120 characters
    'priority' => 'required|int|in:1,2,3',    # only 1, 2 or 3
    'done'     => 'nullable|bool',
    'notes'    => 'nullable|max:2000',
    'email'    => 'nullable|email',
});
```

| Rule | Passes when the value... | Message |
| --- | --- | --- |
| `required` | is present and not an empty string | `Title is required.` |
| `nullable` | may be missing or empty (documents intent; skips nothing) | — |
| `min:N` / `max:N` | is at least / at most N characters long (with `int`/`numeric`: at least / at most the number N) | `Title must be at least 3 characters.` |
| `int` | is a whole number, like `42` or `-3` | `Priority must be an integer.` |
| `numeric` | is any number, like `3.5`, `-2` or `1e3` | `Price must be a number.` |
| `bool` | is `0`, `1`, `true`, `false`, `on`, `off`, `yes` or `no` | `Done must be true or false.` |
| `email` | looks like `name@example.com` | `Contact must be a valid email.` |
| `in:a,b,c` | is exactly one of the listed values | `Status must be one of: a,b,c.` |

Rules other than `required` only check values that are present, so `nullable|email` accepts an empty field but rejects `not-an-email`.

> **Why does my number field say "is required" instead of "must be an integer"?** Browsers keep non-numbers out of `<input type="number">`, so typing `abc` sends an empty value. The server rules still protect you against requests that don't come from your form.

### 4. Add a dropdown with fixed choices

The easy way is the `enum` type when you generate: `--fields="status:enum(open|in progress|closed)"`. To add one by hand to an existing page, make two changes:

```perl
# 1. In $columns (the page): input => 'select' plus the options
{ key => 'status', label => 'Status', input => 'select', required => 1, options => ['open', 'in progress', 'closed'] },

# 2. In save_task's rules: accept only those values
'status' => 'required|in:open,in progress,closed',
```

Also add `'status'` to `@columns` (to sort by it) and to `@search` (to search it) in `list_tasks`.

### 5. Format a value in the table

Find the table cell in the page (`<td style="padding:10px 14px">{$row->{ $col->{key} } // ''}</td>`) and choose per column:

```perl
<td style="padding:10px 14px">{
    $col->{key} eq 'price' && defined($row->{price})
        ? sprintf('$%.2f', $row->{price})           # 12.5 -> $12.50
        : $col->{key} eq 'done'
            ? ($row->{done} ? '✔' : '')
            : $row->{ $col->{key} } // ''
}</td>
```

`sprintf`, `uc`, `substr`, `length` and other common Perl functions also work in the browser. See [Perl Functions in the Browser](browser-stdlib.md).

### 6. Change the default sort

Show tasks A→Z by title instead of newest first by changing three lines in the page component:

```perl
my $first = list_tasks('', 'title', 'asc', 1, $per_page);   # first render
...
my $sort_by    = state('title');
my $sort_dir   = state('asc');
```

### 7. Add a filter checkbox (e.g. "Hide done")

Add a fourth kind of filter next to the search box in five small steps:

```perl
# 1. list_tasks: accept a new argument (with a default, so old calls still work)
sub list_tasks($search = '', $sort_by = 'id', $sort_dir = 'desc', $page = 1, $per_page = 15, $hide_done = 0) {
    ...
    # 2. ...and add a condition where the comment says "Add your own"
    if ($hide_done) {
        push @where, 'done = 0';
    }
```

```perl
# 3. The page: a state variable for the checkbox
my $hide_done = state(0);

# 4. Pass it in both list_tasks calls
my $first = list_tasks('', 'id', 'desc', 1, $per_page, 0);
...
my $res = list_tasks($search, $sort_by, $sort_dir, $to_page, $per_page, $hide_done);   # inside $reload

# 5. The checkbox, placed just before <input type="search" ...>
<label>
    <input type="checkbox" checked={$hide_done}
           onChange={sub ($e) { $hide_done = $e->target->checked ? 1 : 0; $reload->(1); }} />
    Hide done
</label>
```

For a condition with a value, use a `?` placeholder and push the value onto `@params`. Never paste the value into the SQL string:

```perl
if (length($status // '')) {
    push @where, 'status = ?';
    push @params, $status;
}
```

### 8. Show each user only their own rows

For a table with a `user_id` column, on a page generated without `--public`. `Auth->user` is the signed-in user (a hashref such as `{ id => 7, name => 'Ana' }`), or `undef` when nobody is signed in.

```perl
# list_tasks: uncomment the example under "Add your own"
push @where, 'user_id = ?';
push @params, Auth->user->{id};

# save_task: set the owner yourself, just before `my $id = ...`
$clean->{user_id} = Auth->user->{id};

# save_task: only update your own rows
Db->table('tasks')->where('id', $id)->where('user_id', Auth->user->{id})->update($clean);

# delete_task: only delete your own rows
Db->table('tasks')->where('id', $id)->where('user_id', Auth->user->{id})->delete_rows;
```

Set `user_id` on the server like this, and don't add it to the form. Anything the browser sends can be changed by the user.

### 9. Stamp "last updated" automatically

With an `updated_at TEXT` column, in `save_task` just before `my $id = ...`:

```perl
require POSIX;
$clean->{updated_at} = POSIX::strftime('%Y-%m-%d %H:%M:%S', gmtime);
```

For `created_at`, a column default such as `created_at TEXT DEFAULT CURRENT_TIMESTAMP` (as in Step 2) is enough.

### 10. Admins only

Generate the page, then change each `auth();` line to require an ability:

```perl
auth('admin');
sub delete_task($id = undef) { ... }
```

You can mix them: everyone signed in may list and save, but only admins may delete.

### 11. Allow more (or fewer) saves per minute

```perl
rate_limit(max => 300, per => 60);   # 300 calls per 60 seconds per visitor; above that: 429 Too Many Requests
sub save_task($input = {}) { ... }
```

### 12. Link to the page from your layout

```perl
# ui/pages/layout.lynp
sub Layout($children = '') {
    return (
        <html lang="en">
        <head><meta charset="utf-8" /><title>My App</title></head>
        <body>
            <nav><a href="/">Home</a> · <a href="/tasks">Tasks</a> · <a href="/products">Products</a></nav>
            <main>{$children}</main>
        </body>
        </html>
    );
}
```

### 13. Move the page to another URL

Routes come from file paths. Move `ui/pages/tasks.lynp` to `ui/pages/admin/tasks.lynp` and the page is served at `/admin/tasks`. Nothing else changes.

## When the table changes

Say you add a `due_date` column with a new migration:

```perl
['002_add_due_date', 'ALTER TABLE tasks ADD COLUMN due_date TEXT;'],
```

**If you haven't edited the page yet**, regenerate it:

```bash
lynp make:crud Task --force
```

**If you have edited it**, add the field by hand in four places, so your changes stay:

```perl
# list_tasks
my @columns = ('id', 'title', 'priority', 'done', 'notes', 'due_date');   # sortable
my @search  = ('title', 'notes', 'due_date');                             # searchable (optional)

# save_task
my %labels = (..., 'due_date' => 'Due Date');
'due_date' => 'nullable',                                                 # in the validate() rules

# the page
{ key => 'due_date', label => 'Due Date', input => 'date', required => 0 },
```

Any HTML input type works in `input`: `date`, `time`, `color`, `url`, `tel`...

> **Tip:** to see what a fresh page would look like without losing yours, generate into a scratch app (`lynp make:crud Task /tmp/scratch --fields=...`) and compare the two files.

## What the generator already secures for you

You can change the page freely. These protections are built in and worth keeping when you edit:

| Risk | Protection in the generated code |
| --- | --- |
| SQL injection through search | The search text is a bound `?` parameter |
| SQL injection through sort | Only columns listed in `@columns` can be sorted by; the direction is `ASC` or `DESC` |
| Huge or odd paging values | `$page` and `$per_page` must be digits; `$per_page` is capped at 500 |
| Writing columns the form doesn't have | `validate()` returns only the fields in its rules |
| Hammering the save/delete endpoints | `rate_limit` on `save_*` (60/min) and `delete_*` (30/min) |
| Requests from other websites | Lyn's RPC endpoint already requires its own header and rejects cross-site origins |
| A broken page reaching your app | `make:crud` compiles the page before writing it |
| Private data | One must be signed in (unless `--public`); add per-user filters (recipe 8) where needed |

## Troubleshooting

**`Error: CRUD page already exists: ui/pages/tasks.lynp (pass --force to overwrite)`**
The page was generated before. This protects your edits. Use `--force` only if you want to start over.

**`Warning: the fields are examples (name, status), as the table 'tasks' isn't there and --fields wasn't given.`**
`make:crud` couldn't read the table. Check that:
1. `lyn.json` names the database (`"database": "database/app.sqlite"`), or `app/boot.pl` registers it (`Lyn::Db->register(...)`).
2. The table exists and has the expected name (the plural: `tasks` for `Task`).
3. You ran the command in the app folder, or passed the folder: `lynp make:crud Task ./my-app`.

Then delete the migration it wrote and run again with `--force`. Or name the fields: `--fields=title:string,done:bool`.

**`Error: 2026_..._create_tasks.pl makes the table 'tasks': run `lynp migrate` first`**
The table has a migration that hasn't run. Run it, and `make:crud` reads its columns.

**`Warning: could not run the app ... Can't locate Lyn/Db/Migrator.pm`**
Write `use Lyn::Db;` only. `Lyn::Db::Migrator` is loaded by `Lyn::Db` and has no file of its own.

**`Error: Invalid model name: 'Bad Name'`**
Use one CamelCase word: `BadName`, or `Bad_Name`.

**The page shows an error like `no such table: tasks`**
The page exists but the table doesn't. Make the migration (Step 2) and run `lynp migrate`.

**`No Lyn::Db connection registered for 'default'`**
Nothing told Lyn where the database is. Add `"database": "database/app.sqlite"` to `lyn.json`, or `Lyn::Db->register(...)` to `app/boot.pl`.

**`401 Authentication required`**
The page is for signed-in people and the app has no page at `/login`. Add a sign-in (`lynp new` writes one: see [Auth & Sessions](auth-and-middleware.md)), or generate the page with `--public --force` if everybody may use it.

**`429 Too Many Requests`**
`rate_limit` stopped a burst of calls. Raise the limit (recipe 11) if real users hit it.

**Saving does nothing and no error is shown**
Open the browser's developer console (F12) and look at the **Network** tab: the request to `/_lyn/rpc` shows the server's answer. Server errors are also printed in the terminal running `lynp serve`.

**`Error: Generated CRUD page does not compile: ...`**
Please report this as a bug, with the command you ran. The generator refuses to write a broken page, so your project is unchanged.

## FAQ

**Which should I use: `make:crud` or the UI kit's `CrudPanel`?**

| | `make:crud` | [`CrudPanel`](ui-kit.md#crudpanel) |
| --- | --- | --- |
| Data lives in | Your database | Browser memory (until you wire it up) |
| Search/sort/paging | On the server (SQL) | In the browser |
| Rows | Any number | What you pass in |
| Best for | Real admin pages | Prototypes, small lists, demos |

**Can I generate two pages for the same table?** Yes, with two model names, for example a model class `App::Model::OpenTask` whose `table_name` is `tasks`. Component names are global in a Lyn app, so each page must have its own: `make:crud` names it after the model (`OpenTasks`).

**Does it work with PostgreSQL or MySQL?** The generated SQL is standard (`LIMIT`, `OFFSET`, `LIKE`, `COUNT`). Pass `--fields`, since only SQLite reports column types. Two differences to know about: `LIKE` is case-sensitive on PostgreSQL (use `ILIKE` in `list_*` if you want case-insensitive search), and MySQL needs `ANSI_QUOTES` mode because identifiers are quoted with `"`.

**Where is the JavaScript?** Lyn compiles the page's click handlers to a small script automatically and loads it on the page. Open **Lyn Studio → Diagnostics** (`/_lyn/studio`) to see it.

**Can I write tests for my CRUD page?** Yes, with `Lyn::Testing::AppTester`:

```perl
use Test::More;
use Lyn::Testing::AppTester;

my $t = Lyn::Testing::AppTester->from_dir('.');
$t->get('/tasks')->assert_ok->assert_see('Tasks');

# Server functions can be called directly over RPC
$t->rpc('save_task', [ { priority => 2 } ])->assert_status(422)->assert_see('Title is required.');
my $saved = $t->rpc('save_task', [ { title => 'Test me', priority => 2 } ])->assert_ok->json_body->{result};
$t->rpc('list_tasks', [ 'Test me' ])->assert_ok->assert_json_path('result.total', 1);
$t->rpc('delete_task', [ $saved->{id} ])->assert_ok;

# Without --public one must be signed in (put acting_as() first in the file then)
$t->rpc('list_tasks', [])->assert_status(401);
$t->acting_as({ id => 1, role => 'admin' });
$t->rpc('list_tasks', [])->assert_ok;

done_testing;
```

Point the app at a test database while testing, for example with `Lyn::Env->get('DB_PATH', ...)` in `app/boot.pl`. See [Lyn Studio, LSP & AppTester](studio-lsp-testing.md).
