# Components, State & JSX in Perl

In `.lynp` files, **PascalCase subroutines** (`sub Counter(...)`) are JSX components, and **lowercase subroutines** (`sub save_task(...)`) are Perl server functions or HTTP endpoints.

## Static Components (0 Bytes of JS)

A component that does not declare reactive state or event handlers compiles strictly to fast server-side Perl HTML generation and ships **0 bytes of JavaScript**:

```perl
sub Badge($label = 'Perl', $tone = 'info') {
    return <span class={"badge badge-$tone"}>{uc($label)}</span>;
}
```

HTML entities in static text (like `&amp;`, `&rarr;`, `&times;`) are preserved cleanly without double-escaping, while dynamic `{...}` expressions are always HTML-escaped unless wrapped in `raw_html($trusted)`. `<div html={$trusted}></div>` shows trusted HTML as an element's content, also when the browser renders it again. Components and handlers don't work inside either.

## Reactive State & Derived Values

Declare reactive state with `state($initial)`. Any `my $derived = ...;` expression referencing reactive variables updates automatically in the DOM:

```perl
sub Counter($initial = 1) {
    my $count  = state($initial);
    my $double = $count * 2;
    my $label  = $count == 1 ? '1 item' : "$count items";

    return (
        <div class="counter">
            <p>{$label} (2x = {$double})</p>
            <button onClick={sub { $count++; }}>Increment</button>
            <button onClick={sub { $count = 0; }}>Reset</button>
        </div>
    );
}
```

A derived value is a local that reads state: the browser computes it again from its expression, and from the `if`s
that assign it (see [Conditions: `if`](#conditions-if)). A local changed in place (`$acc += $_ for @{$items};`) can't be
followed in the browser, so markup reading it is a compile error: write it as one expression
(`my $acc = sum(@{$items});`). A local that reads no state is computed once, on the server, and the browser gets its
value when code it runs there reads it:

```perl
sub Search() {
    my $q    = Page->query('q') // '';     # on the server only; the browser gets the value
    my $hits = state([]);
    Page->title("Search: $q");             # no state in it: rendered on the server, the page stays static
    return <p>{scalar(@{$hits})} results for {$q}</p>;
}
```

A component without state, event handlers or a `Page->title`/`head`/`redirect` that reads state is static: it ships
no JavaScript, even when a component inside it is an island.

### Text elements

`<textarea>{$v}</textarea>` shows `$v` as its initial text; when `$v` is state, the browser sets the textarea's value
when it changes. `<script>` and `<style>` content is written as it is (not HTML-escaped: `</` is written `<\/` so a
value can't end the element), and is not updated by the browser. The browser never makes a `<script>` (in SVG too) or
a `<base>` element itself: in markup it renders again (a block that reads state), one renders nothing there and is
reported once (`rendering <script>`), so put scripts outside the parts of an island that change.

When an `if` chooses the value, you can declare the variable with `state()` to show readers that it changes on the page:

```perl
sub Stock() {
    my $count = state(0);
    my $level = state('low');
    if ($count > 2) {
        $level = 'high';
    } else {
        $level = 'low';
    }

    return <button onClick={sub { $count++; }}>{$count}: {$level}</button>;
}
```

`$level` starts at `'low'` and follows `$count`. Because the component body assigns it, it is computed, and works exactly
like `my $level = 'low';`. If nothing it reads is state, it is computed once, on the server.

Change a variable in one place. If the body computes it, an event handler can't set it: the next state change would
overwrite what the handler set. `lynp check` reports `state variable "$level" is computed in the component body and also
changed in an event handler`. Let handlers change one `state()` variable, and compute a second variable from it. The
component body can't assign a `context()`, `live()` or `call()` variable.

## Conditions: `if`

An `if` that reads state works the way it reads. Values assigned in its branches update in the browser, and so does the
markup the component returns from them:

```perl
sub Inbox($messages = []) {
    my $open = state(undef);
    my $read = state([]);

    my $label = 'Nothing read yet';
    if (@{$read} > 9) {
        $label = 'Lots read';
    } elsif (@{$read}) {
        $label = scalar(@{$read}) . ' read';
    }

    if (defined $open) {
        return <article><button onClick={sub { $open = undef; }}>Back</button><p>{$messages->[$open]{body}}</p></article>;
    }
    return <section>
        <h2>{$label}</h2>
        <ul>{map {
            my $i = $_;
            <li onClick={sub { $open = $i; $read = [ @{$read}, $i ]; }}>{$messages->[$i]{subject}}</li>
        } 0 .. $#{$messages}}</ul>
    </section>;
}
```

The browser turns the branches into `?:`: `$label` is computed again from them, and when `$open` changes, it renders the
markup of the return that now applies. `elsif`, `else`, `unless` and nested `if`s work, and so do the short forms:
`$label = 'some' if $n > 0;`, `return <p>No results</p> unless @{$hits};`, `$n > 9 and $label = 'many';`. A branch can
assign markup (`$panel = <div>...</div>;`), and `return;` or `return undef;` shows nothing. An `if` as the last statement
returns the last value of its branch, as in Perl.

`Page->title`, `Page->head` and `Page->redirect` follow the same paths: after `return ... if defined $open;`, a title
applies only while that return doesn't. When no branch sets the title, the page has the one from before the component.

What state chooses to return is in a `<div style="display:contents">`, which the browser fills, so a `<tr>`, `<td>`,
`<option>` or another element that can't be in a `<div>` is a compile error there: return one, with the condition inside
it.

### Branches for some visitors only

The server decides a condition that reads no state. The browser gets the answer, and the page carries no value that only
the other branch reads:

```perl
sub Salaries() {
    my $open = state(0);
    if (!is_allowed('salaries.view')) {
        return <p onClick={sub { $open = !$open; }}>{$open ? 'Ask your manager for access.' : 'Not for you'}</p>;
    }
    my $rows = Db->table('staff')->get;
    if ($open) {
        return <ul>{map { <li>{$_->{name}}: {$_->{salary}}</li> } @{$rows}}</ul>;
    }
    return <button onClick={sub { $open = 1; }}>Show salaries</button>;
}
```

A visitor without the permission gets no `$rows`. The same goes for values assigned in branches
(`$label = $secret if $is_admin;`), for what comes after a guard (`Page->title($secret)`, `state($secret)`, a `call()`),
and for the part of a condition that reads no state, in any order, negated, or held in a local:
`if ($open && $is_admin)`, `unless (!$is_admin || !$open)`, `my $show = $is_admin && $open; if ($show) { ... }`.
Tests on such a local count too: `if ($show == 1)`, `if ($show != 0)`, `if ($mode eq 'edit')`, `if (defined $show)`.
The server's part of an `if` can use anything Perl can, as it never runs in the browser. In markup, `?:` and `&&` keep
values back the same way, but the browser reads their conditions itself: compute the server's part in a `my` first.

Four things it doesn't cover:

- The code of every branch, with the text written in it, is in the page's JavaScript. Data belongs in variables: a secret
  written in the markup, or in a value assigned under state, is there for everyone.
- In a handler, or in the body of a `map` or `grep`, the browser decides, so it gets every value they read.
- A flag on state that is kept in a hash or an array, or that a function or a sum takes in (`if (max($show, 0))`),
  is the browser's to test, so it gets what the branches read. Keep the flag in a `my` of its own and test that.
- A value is sent whole. When markup that updates reads `$user->{name}`, the browser gets all of `$user`: take what it
  needs out first (`my $name = $user->{name};`).

The server decides once, when it renders the page. A server condition behind an `if` on state is decided then too, even
when the page doesn't show that branch yet. This is about what a page shows: server functions still need `auth()` or
`permission()`.

### What can't be followed

The compiler reports, at the file and line, what keeps the browser from computing a value or a return again:

- Changing a local in a loop, or with `.=`, `+=` or `++`, instead of assigning it with `=`.
- A local computed after a return that depends on state, when the markup after it reads the local. The server may have
  returned already, so the browser would have no value for it: compute it before that `if`. (After a return the server
  decides, like the one on the permission above, it is fine.)
- A `return` in a loop, a `given`/`when` or a `do` block, when the markup returned depends on state: choose it with
  `if`/`elsif`/`else` or `?:`.
- A server call in a branch of state (`$rows = load_rows() if $open;`): the browser can't make it. Call it in a `my` before
  the `if`, or in a handler, and keep its answer in state.
- `state`, `context`, `live` or `call` in an `if` or a loop, or after a return that depends on state: declare them at the top.
- Assigning a computed local in a handler, also one declared with `state()`: change the state it is computed from.

```
ui/pages/inbox.lynp:9:1: in browser code, $rows is computed after the return on line 6, which depends on state, so the
browser has no value for it when it switches to markup that reads it: compute $rows before that return
```

None of this applies to code no browser code reads, or to a component without state.

## Shared Context Across Islands

Use `context('key', $default)` to share reactive state between multiple islands on the same page (and across SPA navigations):

```perl
sub CartBadge() {
    my $cart = context('cart', []);
    return <span class="pill">Cart ({scalar(@{$cart})})</span>;
}

sub AddToCart($sku = 'PERL-1') {
    my $cart = context('cart', []);
    return (
        <button onClick={sub { push @{$cart}, $sku; }}>
            Add {$sku}
        </button>
    );
}
```

## Lists with Perl `map` and `grep`

Idiomatic Perl list pipelines compile directly to reactive virtual DOM blocks with tree-shaken `__pe.pl.map` and `__pe.pl.grep` helpers:

```perl
sub TodoList() {
    my $items  = state([ { id => 1, title => 'Write .lynp', done => 0 } ]);
    my $filter = state('all');

    return (
        <ul>
            {map {
                my $item = $_;
                <li class={$item->{done} ? 'done' : ''}>{$item->{title}}</li>
            } grep {
                $filter eq 'all' || !$_->{done}
            } @{$items}}
        </ul>
    );
}
```

Give rows that move a `key` (`<li key={$item->{id}}>`): when the list is sorted or a row is added above, each row
keeps its elements, and an input that has the focus keeps it, with its caret, while its row moves.

Supported Perl-in-browser helpers (tree-shaken via `runtime/dist/perl.json`): `uc`, `lc`, `ucfirst`, `lcfirst`, `trim`, `chomp`, `length`, `substr`, `index`, `rindex`, `join`, `split`, `sprintf`, `int`, `abs`, `scalar`, `keys`, `values`, `exists`, `defined`, `ref`, `map`, `grep`, `reverse`, `sort`, `min`, `max`, `sum`, `z_index`, `z_index_next`, `z_index_release`, and regexes, loops and the statements in [Perl Functions in the Browser](browser-stdlib.md). Anything else is a compile error.

### Components inside reactive markup

A component of the **same `.lynp` file** without state of its own can be used inside markup the browser renders again
(a `map`, a condition, or with props that read state): the browser renders it again with the new props.

```perl
sub Badge($label = 'x') { return <span class="badge">{uc($label)}</span>; }

sub Tags() {
    my $items = state(['a', 'b']);
    return (<div>
        <button onClick={sub { $items = [ @{$items}, 'c' ]; }}>add</button>
        <p>{map { <Badge label={$_} /> } @{$items}}</p>
        <p><Badge label={scalar(@{$items}) . ' items'} /></p>
    </div>);
}
```

A component of another file, or one with `state`/`context`/`live`/`call`, inside such markup is a compile error. Outside
it (`<Counter />` directly in the markup), any component works: one with state is an island of its own.

An error in the browser stays in the island, or the block, where it happens: it is reported (`console.error` and a
`lyn:error` event on `window` with the component's name), that part keeps what it showed, and the other islands and
blocks still hydrate and update. After an SPA navigation or a hot reload too, each component's code runs on its own: a
component whose code fails is reported (`navigating`, `hot reload`) and the islands of the others still work.

## HTML5 Drag-and-Drop (Zero JavaScript)

Every DOM event handler receives `$e` (even inside dynamically rendered `map`/`grep` blocks) and can mutate `dataTransfer` directly:

```perl
<div class="col"
     onDragOver={sub ($e) { $e->preventDefault(); $e->dataTransfer->dropEffect = 'move'; }}
     onDrop={sub ($e) {
         $e->preventDefault();
         my $id = $dragging || $e->dataTransfer->getData('text/plain');
         $tasks = move_task($id, $col) if length($id);
     }}>
    {map {
        my $t = $_;
        <div class="card" draggable="true"
             onDragStart={sub ($e) {
                 $dragging = $t->{id};
                 $e->dataTransfer->effectAllowed = 'move';
                 $e->dataTransfer->setData('text/plain', $t->{id});
             }}>
            {$t->{title}}
        </div>
    } @{$col_tasks}}
</div>
```

## Reactive `Page->*`, Shallow Navigation & `z_index`

- **Reactive `<title>` / `<head>` / redirects**:
  ```perl
  Page->title("Tasks (" . scalar(@{$tasks}) . ")");
  Page->head('<meta name="description" content="TaskBoard" />');
  ```
- **Shallow URL updates** (updates History API without reloading the page):
  ```perl
  navigate('/?priority=high', shallow => 1);
  ```
- **Semantic z-index stack manager** (`base`, `dropdown`, `sticky`, `overlay`, `modal`, `popover`, `toast`, `tooltip`):
  ```perl
  my $z = state(1300);
  # On open:  $z = z_index_next('modal');
  # On close: z_index_release('modal', $z);
  ```

## Granular Permission Rendering (`permission="..."`, `permission()`, `isAllowed`)

Guard JSX elements, child components, or whole components with **Permission Objects** managed through the built-in RBAC engine. Unauthorized elements are omitted cleanly during both server-side rendering and reactive browser updates, and the `permission` attribute is stripped so it never leaks into DOM HTML:

```perl
# 1. Component-level permission declaration (with optional unauthorized fallback)
permission('billing.view', label => 'View Billing', category => 'Billing', fallback => '<p>Upgrade required</p>');
sub BillingPanel() {
    return (<section>Invoices</section>);
}

# 2. JSX element tag, component tag, top body & inline JSX checks
sub TaskCard($task) {
    my $can_manage = isAllowed('board.manage');
    return '' unless is_allowed('tasks.view');

    return (
        <article class="card">
            <h3>{$task->{title}}</h3>

            <div permission="tasks.delete" class="danger-zone">
                <button onClick={sub { delete_task($task->{id}); }}>Delete</button>
            </div>

            <BillingPanel permission="billing.view" />

            {isAllowed('tasks.create') ? <button onClick={sub { open_modal(); }}>New Task</button> : ''}
            {$can_manage ? <span class="badge">Manager</span> : ''}
        </article>
    );
}
```

- Both `isAllowed('key')` and `is_allowed('key')` work in top component bodies and inline JSX expressions, and support OR expressions (`'tasks.edit|tasks.manage'`) and role wildcards (`'*'`, `'tasks.*'`).
- Effective permissions for the active user are evaluated during SSR and hydrated into `<meta name="lyn-permissions" content='[...]'>` (and kept in sync on SPA navigation) so client islands match server-side checks.

See [Admin Console (/_lyn/admin) & Granular RBAC](admin.md) for Roles, User Groups, and the `/_lyn/admin#rbac` Access Control console.

## Pre-Built Components

Need a data table, pagination, a virtualized list or a CRUD panel? `lynp ui:add DataTable` copies a ready-made component into `ui/components/`. See [Shareable UI Kit](ui-kit.md).

## A namespace for each file

Optional: `package`, above everything but comments. One per file.

```perl
# ui/components/card.lynp
package Shop::Ui::Components;

sub Card($title) {
    return (<b class="card">{$title}</b>);
}
```

```perl
# ui/pages/index.lynp
package Shop::Ui::Pages;

sub Index() {
    return (<main><Card title="Tea" /></main>);
}
```

Components and server functions are still found by name in the whole project, with nothing to import, so two files can't
both have a `Card`. Other Perl code can't call `Shop::Ui::Components::Card`: put shared Perl in a module under `lib/`.
