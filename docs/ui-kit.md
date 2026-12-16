# Shareable UI Kit (`lynp ui:*`)

Lyn Perl ships the same four pre-built components as Lyn PHP: **DataTable**, **Pagination**, **VirtualList** and **CrudPanel**. Each one is a plain `.lynp` file. You copy it into your project and then own it: restyle it, add columns, or wire it to your own server functions.

```bash
lynp ui:list                      # show the catalog
lynp ui:add DataTable             # copy into ui/components/DataTable.lynp
lynp ui:add CrudPanel my-app      # into another project directory
lynp ui:add DataTable --force     # overwrite your copy with the built-in version
```

Components are found by name anywhere under `ui/`, so after `ui:add` any page can use `<DataTable ... />` directly. There is nothing to import, and no namespace to rewrite as there is in Lyn PHP.

| Component | Kind | What it does |
| --- | --- | --- |
| `DataTable` | Island | Live search, click-to-sort columns (numbers numerically), row selection, 10/15/25/50 per-page selector, Prev/Next paging |
| `Pagination` | Static (0 B JS) | Windowed page links with ellipses, Prev/Next, "Showing 101–120 of 235" summary |
| `VirtualList` | Island | Renders only the rows in the scroll viewport plus an overscan buffer, so 10,000+ rows stay smooth; includes a filter box and click-to-highlight |
| `CrudPanel` | Island | Search, paging, an inline Create/Edit form with required-field validation, and Delete. It is in-memory, so use it for prototypes or replace its handlers with your server functions |

Props are Perl-style `snake_case` (Lyn PHP's are `camelCase`: `per_page` here is `perPage` there). Interactive components filter, sort and page **in the browser**, so the rows you pass are sent to the page as island props. Send only the rows (and columns) the user may see. For very large or private datasets, page on the server with `Pagination` instead.

## DataTable

```perl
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

## Pagination

`Pagination` is a static component, so it renders links on the server and ships no JavaScript. With `"navigation": "spa"` the links still navigate without full reloads.

```perl
sub Posts() {
    my $page  = int(Page->query('page') // 1);
    my $total = Db->table('posts')->count;
    my $posts = Db->table('posts')->order_by('id', 'desc')->limit(20)->offset(($page - 1) * 20)->get;
    return (
        <section>
            {map { <article>{$_->{title}}</article> } @{$posts}}
            <Pagination page={$page} last_page={int(($total + 19) / 20) || 1} total={$total} per_page={20} base_url="/posts?page=" />
        </section>
    );
}
```

| Prop | Default | Meaning |
| --- | --- | --- |
| `page` | `1` | Current 1-based page (clamped to `1..last_page`) |
| `last_page` | `1` | Number of pages |
| `total` | `0` | Number of matching records |
| `per_page` | `20` | Records per page (for the "Showing" summary) |
| `base_url` | `'?page='` | Link prefix; the page number is appended |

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

To persist changes, edit your copy: replace the `$rows = [...]` assignments in the Save and Delete handlers with calls to your own server functions, such as `$rows = save_contact($draft);`. A lowercase sub called from a handler becomes an RPC automatically.

## Sharing Your Own Components (`.lyn-ui.json`)

Any `.lynp` file with at least one component can be packaged as a portable bundle and installed into another project:

```bash
lynp ui:export ui/components/Badge.lynp --version=1.2.0 --author="Your Name" --tags=badge,status
# -> dist/ui/Badge.lyn-ui.json   (--out=path to choose the file, --name=Name to rename the bundle)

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
  "author": "Your Name",
  "license": "MIT",
  "tags": ["badge", "status"],
  "components": ["Badge"],
  "source": "sub Badge($label = 'Perl') { ... }"
}
```

`ui:install` checks the schema and language, refuses names with path characters, and compiles the source before writing it. A Lyn PHP (`.lyn`) bundle is refused with a clear message. The check only transpiles the code and never runs it. The code does run once your app loads it, though, so **review bundles from others before installing them**, like any dependency.

## In Lyn Studio

**Studio → UI Kit** (`/_lyn/studio`) shows the catalog with an Add/Reinstall button per component. It can also export any of the project's `.lynp` files as a bundle (shown as JSON, ready to save) and install a pasted bundle. Studio only exports files the project has loaded and only installs pasted JSON, never a server path.

## Browser Helpers the Kit Uses

The components use two helpers that you can also call in your own components. Both work the same on the server and in the browser:

- `sort_by($rows, $key, $dir)` returns a new arrayref ordered by `$key` (`'asc'` or `'desc'`). Numbers compare numerically, everything else as case-insensitive strings.
- `slice($arrayref, $offset, $length)` returns a new arrayref, like JavaScript's or PHP's array slice.

See [Perl Functions in the Browser](browser-stdlib.md).
