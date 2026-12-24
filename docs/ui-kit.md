# Shareable UI Kit (`lynp ui:*`)

Lyn Perl ships the same four pre-built components as Lyn PHP: **DataTable**, **Pagination**, **VirtualList** and **CrudPanel**. Each one is a plain `.lynp` file. You copy it into your project and then **own** it: restyle it, add columns, or wire it to your own server functions.

```bash
lynp ui:list                      # show the catalog
lynp ui:add DataTable             # copy into ui/components/DataTable.lynp
lynp ui:add CrudPanel my-app      # into another project directory
lynp ui:add DataTable --force     # overwrite your copy with the built-in version
```

Components are found by name anywhere under `ui/`, so after `ui:add` any page can use `<DataTable ... />` directly. There is nothing to import, and no namespace to rewrite as there is in Lyn PHP.

> **Need a full database admin page?** [`lynp make:crud`](crud-generator.md) generates one per table, with search, sorting and paging done in SQL, plus a create/edit form and server-side validation. The UI kit is for building your own screens from parts.

- [Which component should I use?](#which-component-should-i-use)
- [Props: passing data to a component](#props-passing-data-to-a-component)
- [DataTable](#datatable)
- [Pagination](#pagination)
- [VirtualList](#virtuallist)
- [CrudPanel](#crudpanel)
- [Changing a component you added](#changing-a-component-you-added)
- [Common mistakes](#common-mistakes)
- [Sharing your own components (`.lyn-ui.json`)](#sharing-your-own-components-lyn-uijson)

## Which component should I use?

| You want to... | Use | Why |
| --- | --- | --- |
| Show up to a few thousand rows with search, sort and paging, no server code | `DataTable` | Sorts, filters and pages in the browser, instantly |
| Page through a big or growing table (blog posts, orders) | `Pagination` + your own query | The database returns only one page; plain links, 0 bytes of JavaScript |
| Show thousands of rows in one scrolling list (logs, events) | `VirtualList` | Draws only the ~20 rows on screen, so scrolling stays smooth |
| Add/edit/delete rows in a prototype or demo | `CrudPanel` | Works immediately, in browser memory |
| Add/edit/delete rows of a real table | `CrudPanel` wired to server functions ([below](#save-crudpanel-changes-to-the-database)), or `lynp make:crud` | Keeps the data in your database |

| Component | Kind | What it does |
| --- | --- | --- |
| `DataTable` | Island | Live search, click-to-sort columns (numbers numerically), row selection, 10/15/25/50 per-page selector, Prev/Next paging |
| `Pagination` | Static (0 B JS) | Windowed page links with ellipses, Prev/Next, "Showing 101–120 of 235" summary |
| `VirtualList` | Island | Renders only the rows in the scroll viewport plus an overscan buffer, so 10,000+ rows stay smooth; includes a filter box and click-to-highlight |
| `CrudPanel` | Island | Search, paging, an inline Create/Edit form with required-field validation, and Delete. It is in-memory, so use it for prototypes or replace its handlers with your server functions |

**Island** means the component runs in the browser after the page loads. **Static** means the server renders plain HTML and the browser gets no JavaScript for it.

## Props: passing data to a component

Components take their inputs as **props**, written like HTML attributes. Wrap Perl values in `{ }`:

```perl
<DataTable rows={$users} per_page={15} title="Users" />
#          ^ Perl value   ^ Perl value  ^ plain string
```

- Props are Perl-style `snake_case`: `per_page`, `last_page`, `row_height`. (In Lyn PHP the same props are `camelCase`: `perPage`.)
- `rows` is always an **arrayref of hashrefs**, exactly what `Db->table(...)->get` returns:

```perl
[
    { id => 1, name => 'Elena', email => 'elena@example.com' },
    { id => 2, name => 'Marco', email => 'marco@example.com' },
]
```

- `columns` is an **arrayref** of `{ key => ..., label => ... }`. `key` is the hash key in each row; `label` is the heading people see. Only the listed columns are shown, in that order.

> **Privacy:** an island's props are sent to the browser, where anyone can read them in the page source, even columns you don't list in `columns`. Select only the fields the user may see: `Db->table('users')->select('id', 'name')->get`, not `->get` on a table that has password hashes or private notes.

## DataTable

### Basic use

```perl
# ui/pages/users.lynp
sub Users() {
    my $users = Db->table('users')->select('id', 'name', 'email')->get;
    return (
        <DataTable rows={$users}
                   columns={[ { key => 'name', label => 'Name' }, { key => 'email', label => 'Email' } ]}
                   per_page={15} title="Users" search_placeholder="Find a user..." />
    );
}
```

| Prop | Default | Meaning |
| --- | --- | --- |
| `rows` | `[]` | Arrayref of hashrefs; an `id` key enables row selection |
| `columns` | `[]` | Arrayref of `{ key => ..., label => ... }`; the first column is the initial sort |
| `per_page` | `15` | Initial page size |
| `title` | `''` | Optional heading |
| `search_placeholder` | `'Search...'` | Placeholder of the search box |

The search box matches any shown column, ignoring case. Clicking a header sorts by it, and clicking again reverses. Numbers sort as numbers (2 before 10).

### Use case: only some rows

Filter in SQL, so the browser never receives rows it shouldn't show:

```perl
sub OpenOrders() {
    my $orders = Db->table('orders')
        ->select('id', 'customer', 'total', 'status')
        ->where('status', '!=', 'cancelled')
        ->order_by('id', 'desc')
        ->limit(2000)                   # a sensible cap for a browser-side table
        ->get;
    return <DataTable rows={$orders} columns={[
        { key => 'customer', label => 'Customer' },
        { key => 'total',    label => 'Total' },
        { key => 'status',   label => 'Status' },
    ]} title="Open orders" />;
}
```

### Use case: a formatted or computed column

Add new keys to each row before passing the rows in. Here `price` stays a number, so it sorts correctly, and `price_label` is for display:

```perl
sub ProductTable() {
    my $products = [
        map { { %{$_}, price_label => sprintf('$%.2f', $_->{price} // 0) } }   # copy the row, add one key
        @{ Db->table('products')->get }
    ];
    return (
        <DataTable rows={$products}
                   columns={[
                       { key => 'name',        label => 'Name' },
                       { key => 'price_label', label => 'Price' },
                   ]}
                   per_page={10} title="Products" />
    );
}
```

`{ %{$_}, price_label => ... }` means "a copy of this row with one more key". Sorting `price_label` compares text (`$120.00` before `$19.50`). If people need to sort by price, also show the numeric `price` column.

### Use case: rows without a database

Any arrayref of hashrefs works: a config list, an API response, a CSV you parsed:

```perl
sub Team() {
    my $people = [
        { id => 1, name => 'Elena Santos', role => 'Engineer' },
        { id => 2, name => 'Marco Reyes',  role => 'Designer' },
        { id => 3, name => 'Ana Cruz',     role => 'Treasurer' },
    ];
    return <DataTable rows={$people} columns={[ { key => 'name', label => 'Name' }, { key => 'role', label => 'Role' } ]} />;
}
```

## Pagination

`Pagination` is a static component, so it renders links on the server and ships no JavaScript. With `"navigation": "spa"` in `lyn.json`, the links still navigate without full reloads.

| Prop | Default | Meaning |
| --- | --- | --- |
| `page` | `1` | Current 1-based page (clamped to `1..last_page`) |
| `last_page` | `1` | Number of pages |
| `total` | `0` | Number of matching records |
| `per_page` | `20` | Records per page (for the "Showing" summary) |
| `base_url` | `'?page='` | Link prefix; the page number is appended |

### Basic use: page through a table

```perl
# ui/pages/posts.lynp  ->  /posts, /posts?page=2, ...
sub Posts() {
    my $per_page  = 20;
    my $page      = (Page->query('page') // '') =~ /\A\d+\z/ ? int(Page->query('page')) : 1;
    my $total     = Db->table('posts')->count;
    my $last_page = int(($total + $per_page - 1) / $per_page) || 1;
    $page = $last_page if $page > $last_page;

    my $posts = Db->table('posts')
        ->order_by('id', 'desc')
        ->limit($per_page)
        ->offset(($page - 1) * $per_page)
        ->get;

    return (
        <section>
            {map { <article><h2>{$_->{title}}</h2></article> } @{$posts}}
            <Pagination page={$page} last_page={$last_page} total={$total} per_page={$per_page} base_url="/posts?page=" />
        </section>
    );
}
```

How the numbers work, with 235 posts and 20 per page:

| Value | Formula | Result |
| --- | --- | --- |
| `last_page` | `int((235 + 20 - 1) / 20)` | `12` (rounds up, so the last 15 posts get their own page) |
| `offset` on page 5 | `(5 - 1) * 20` | `80`: skip 80 rows, show rows 81–100 |
| Summary on page 5 | | `Showing 81–100 of 235` |

`Page->query('page')` reads `?page=...` from the URL. It is text typed by the visitor, so the regex only accepts digits and anything else becomes page 1.

### Use case: keep a search term while paging

Put the search in the `base_url`, URL-encoded, so every page link keeps it:

```perl
# ui/pages/browse.lynp

# Server helpers: the leading _ keeps them private (never callable from the browser)
sub _category_query($q = '') {
    my $query = Db->table('categories');
    $query->where('name', 'LIKE', "%$q%") if length $q;
    return $query;
}

sub _url_encode($s = '') {
    (my $e = $s) =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord($1))/ge;
    return $e;
}

sub CategoryBrowser() {
    my $q         = trim(Page->query('q') // '');
    my $page      = (Page->query('page') // '') =~ /\A\d+\z/ ? int(Page->query('page')) : 1;
    my $per_page  = 20;
    my $total     = _category_query($q)->count;
    my $last_page = int(($total + $per_page - 1) / $per_page) || 1;
    $page = $last_page if $page > $last_page;
    my $rows = _category_query($q)->order_by('id', 'asc')->limit($per_page)->offset(($page - 1) * $per_page)->get;

    return (
        <section>
            <form method="get" action="/browse">
                <input type="search" name="q" value={$q} placeholder="Search categories" />
                <button type="submit">Search</button>
            </form>
            <ul>{map { <li>{$_->{name}}</li> } @{$rows}}</ul>
            <Pagination page={$page} last_page={$last_page} total={$total} per_page={$per_page}
                        base_url={'/browse?q=' . _url_encode($q) . '&page='} />
        </section>
    );
}
```

The query is built by a helper, `_category_query`, because the count and the page of rows need the same `WHERE`. The value is bound as a `?` parameter, so `LIKE` is safe from SQL injection.

### Use case: a dynamic route

For a page such as `ui/pages/authors/[id].lynp`, which is served at `/authors/7`, include the route's value in the link:

```perl
<Pagination page={$page} last_page={$last_page} total={$total} base_url={"/authors/$id?page="} />
```

## VirtualList

```perl
<VirtualList rows={$events} columns={[ { key => 'id', label => '#' }, { key => 'message', label => 'Message' } ]}
             row_height={32} height={480} overscan={8} />
```

| Prop | Default | Meaning |
| --- | --- | --- |
| `rows` | `[]` | Arrayref of hashrefs; an `id` key enables click-to-highlight |
| `columns` | `[]` | Arrayref of `{ key => ..., label => ... }` |
| `row_height` | `40` | Fixed row height in pixels |
| `height` | `460` | Viewport height in pixels |
| `overscan` | `6` | Extra rows rendered above and below the viewport |
| `search_placeholder` | `'Filter rows...'` | Placeholder of the filter box |

### How it stays fast

With 10,000 rows and a 460px viewport of 40px rows, only about 12 rows are visible. VirtualList draws those 12 plus `overscan` rows above and below, inside a tall empty box that makes the scrollbar the right size. As you scroll, it swaps which rows are drawn. In testing, scrolling took about 5 ms per frame and filtering 5,000 rows about 11 ms.

Every row must be **exactly `row_height` pixels** tall. Long text is cut off with "…" rather than wrapping. If your rows look clipped, increase `row_height`.

### Use case: a log viewer

```perl
# ui/pages/logs.lynp
sub Logs() {
    my $lines = Db->table('logs')
        ->select('id', 'level', 'message', 'created_at')
        ->order_by('id', 'desc')
        ->limit(10000)
        ->get;
    return (
        <VirtualList rows={$lines}
                     columns={[
                         { key => 'created_at', label => 'Time' },
                         { key => 'level',      label => 'Level' },
                         { key => 'message',    label => 'Message' },
                     ]}
                     row_height={28} height={600} search_placeholder="Filter log lines..." />
    );
}
```

All 10,000 rows are sent to the browser once (as island props), so they must be safe to show. Above roughly 50,000 rows, or for data that changes constantly, page on the server instead (`Pagination`, or `lynp make:crud --virtual`, which loads 500 rows at a time).

## CrudPanel

```perl
<CrudPanel title="Contacts"
           columns={[ { key => 'name', label => 'Name', required => 1 }, { key => 'email', label => 'Email' } ]}
           initial_rows={$contacts} per_page={10} />
```

| Prop | Default | Meaning |
| --- | --- | --- |
| `title` | `'Records'` | Panel heading |
| `columns` | `[]` | Arrayref of `{ key, label, required }`; a `required` column must be filled before Save |
| `initial_rows` | `[]` | Arrayref of hashrefs with numeric `id` keys (new rows get the next id) |
| `per_page` | `10` | Rows per page |

Out of the box, CrudPanel keeps changes **in the browser only**: reload the page and they are gone. That is useful for prototypes, demos and design reviews.

### Save CrudPanel changes to the database

To make it permanent, copy the panel under a new name and point its Save and Delete buttons at server functions. This walk-through uses a `contacts` table (`id`, `name`, `email`).

**1. Copy and rename the component.** Component names are global in a Lyn app, so give the copy its own name and keep `CrudPanel` for prototypes:

```bash
lynp ui:add CrudPanel
cp ui/components/CrudPanel.lynp ui/components/ContactsPanel.lynp
```

In `ContactsPanel.lynp`, rename `sub CrudPanel(` to `sub ContactsPanel(`. Also rename the helper `_cp_filter` (both the `sub` and its one call) to `_contacts_filter`, so the two files don't share a helper name.

**2. Add server functions** at the top of `ContactsPanel.lynp`. They use `Db`, so they always run on the server:

```perl
sub list_contacts() {
    return Db->table('contacts')->order_by('id')->get;
}

rate_limit(max => 60, per => 60);
sub save_contact($data = {}, $id = 0) {
    my $clean = validate($data, { name => 'required|max:100', email => 'nullable|email' });
    if (int($id) > 0) {
        Db->table('contacts')->where('id', int($id))->update($clean);
    } else {
        Db->table('contacts')->insert($clean);
    }
    return list_contacts();     # send back the fresh list
}

rate_limit(max => 30, per => 60);
sub delete_contact($id = 0) {
    Db->table('contacts')->where('id', int($id))->delete_rows;
    return list_contacts();
}
```

Each function returns the whole list, so the panel can just replace `$rows`. For large tables, see `lynp make:crud`, which pages on the server instead.

**3. Load the rows from the database.** In the component, change the first state line:

```perl
my $rows       = state($initial_rows);      # before
my $rows       = state(list_contacts());    # after
```

**4. Save through the server.** In the Save button's handler, replace the `if ($editing_id > 0) { ... } else { ... }` block with:

```perl
eval { $rows = save_contact($draft, $editing_id); };
if ($@) {
    $error = $@;        # e.g. "Email must be a valid email."
    return;
}
```

**5. Delete through the server.** In the Delete button's handler, replace the `$rows = [ grep ... ];` line with:

```perl
$rows = delete_contact($rid);
```

**6. Use it on a page:**

```perl
# ui/pages/contacts.lynp
sub Contacts() {
    return (
        <ContactsPanel title="Contacts"
                       columns={[ { key => 'name', label => 'Name', required => 1 }, { key => 'email', label => 'Email' } ]}
                       per_page={10} />
    );
}
```

What happens when you click **Save**:

1. The browser calls `save_contact($draft, $editing_id)`. Lyn sends it to the server as an RPC request, so you don't write `fetch` or JSON.
2. On the server, `validate()` checks the data. If it fails, the call dies with a readable message, such as `Email must be a valid email.`.
3. In the browser that message arrives in `$@`, and the form shows it.
4. If the data is valid, the row is saved and the fresh list comes back into `$rows`. The table redraws itself.

> The panel's own "is required" check runs in the browser for quick feedback. The server's `validate()` is the one that protects your data, because anyone can send requests that skip your form. Keep both.

## Changing a component you added

After `ui:add`, the file in `ui/components/` is yours. Some common edits:

**Change colors or spacing.** The styles are inline, so search the file for the color and replace it. For example, use your brand color instead of the green buttons (`#10b981`):

```perl
style="padding:7px 12px;border:none;border-radius:6px;background:#4f46e5;color:#fff;cursor:pointer"
```

**Add a prop.** Add a parameter with a default to the component's `sub`, then use it. For example, to change DataTable's empty-table text:

```perl
sub DataTable($rows = [], $columns = [], $per_page = 15, $title = '', $search_placeholder = 'Search...', $empty_text = 'No matching records.') {
    ...
    <tr><td colspan={$n_columns} style="padding:24px;text-align:center;color:#64748b">{$empty_text}</td></tr>
```

Existing pages keep working because of the default; new pages can pass `empty_text="No orders yet."`.

**Show something other than text in a cell,** for example a colored badge for a status column. Find the cell (`<td ...>{$row->{ $col->{key} } // ''}</td>`) and decide per column:

```perl
<td style="padding:10px 14px">{
    $col->{key} eq 'status'
        ? <span style={'padding:2px 8px;border-radius:9999px;background:' . ($row->{status} eq 'paid' ? '#dcfce7' : '#fef9c3')}>{$row->{status}}</span>
        : $row->{ $col->{key} } // ''
}</td>
```

**Go back to the original.** `lynp ui:add DataTable --force` overwrites your copy with the built-in version. Commit first if you want to keep your changes.

## Common mistakes

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Unknown component <DataTable>` | The component isn't in your project yet | `lynp ui:add DataTable` |
| The table is empty | `rows` isn't an arrayref of hashrefs, or `columns` keys don't match the row keys | Print the rows on the server (`warn Data::Dumper::Dumper($rows)`) and compare their keys with `columns` |
| Sorting puts `$120` before `$19` | The column holds text such as `$19.50` or `10 kg` | Sort on a numeric column, and add a separate label column for display |
| Private fields visible in the page source | Island props include **all** keys of each row | `->select(...)` only the fields you show |
| Changes in `CrudPanel` disappear on reload | It's in-memory by design | [Save it to the database](#save-crudpanel-changes-to-the-database) |
| The page is slow with 50,000 rows | All rows are sent to the browser | Page on the server with `Pagination`, or use `lynp make:crud` |
| Two files define `sub DataTable` | Component names are global | Give your custom copy its own name, such as `OrdersTable` |

## Sharing Your Own Components (`.lyn-ui.json`)

Any `.lynp` file with at least one component can be packaged as a portable bundle and installed into another project. A typical flow between teammates:

```bash
# Alice packages her component
lynp ui:export ui/components/Badge.lynp --version=1.2.0 --author="Alice" --tags=badge,status
# -> dist/ui/Badge.lyn-ui.json   (--out=path to choose the file, --name=Name to rename the bundle)

# Bob reads the JSON (the Perl code is in "source"), then installs it
lynp ui:install dist/ui/Badge.lyn-ui.json            # into ui/components/Badge.lynp
lynp ui:install Badge.lyn-ui.json ../other-app --force
```

A bundle uses the same `lyn-ui/v1` schema as Lyn PHP, tagged `"lang": "lynp"`:

```json
{
  "schema": "lyn-ui/v1",
  "lang": "lynp",
  "name": "Badge",
  "version": "1.2.0",
  "description": "Shareable Lyn Perl UI component (Badge)",
  "author": "Alice",
  "license": "MIT",
  "tags": ["badge", "status"],
  "components": ["Badge"],
  "source": "sub Badge($label = 'Perl') { ... }"
}
```

`ui:install` checks the schema and language, refuses names with path characters, and compiles the source before writing it. A Lyn PHP (`.lyn`) bundle is refused with a clear message. The check only transpiles the code and never runs it. The code does run once your app loads it, though, so **review bundles from others before installing them**, like any dependency.

## In Lyn Studio

**Studio → UI & Generator** (`/_lyn/studio`) shows the catalog with an Add/Reinstall button per component, and the components of a GitHub repository (`lynjsx/perl-components` by default) with their source, documentation and a live demo ([how it keeps you safe](studio-lsp-testing.md#ui--generator)). It can also export any of the project's `.lynp` files as a bundle (shown as JSON, ready to save) and install a pasted bundle. Studio only exports files the project has loaded and only installs pasted JSON, never a server path.

## Browser Helpers the Kit Uses

The components use two helpers that you can also call in your own components. Both work the same on the server and in the browser:

- `sort_by($rows, $key, $dir)` returns a new arrayref ordered by `$key` (`'asc'` or `'desc'`). Numbers compare numerically, everything else as case-insensitive strings.
- `slice($arrayref, $offset, $length)` returns a new arrayref, like JavaScript's or PHP's array slice.

```perl
my $newest_first = sort_by($posts, 'id', 'desc');
my $top_five     = slice($newest_first, 0, 5);
```

See [Perl Functions in the Browser](browser-stdlib.md).
