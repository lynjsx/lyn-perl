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

Supported Perl-in-browser helpers (tree-shaken via `runtime/dist/perl.json`): `uc`, `lc`, `ucfirst`, `lcfirst`, `trim`, `chomp`, `length`, `substr`, `index`, `rindex`, `join`, `split`, `sprintf`, `int`, `abs`, `scalar`, `keys`, `values`, `exists`, `defined`, `ref`, `map`, `grep`, `reverse`, `sort`, `min`, `max`, `sum`, `z_index`, `z_index_next`, `z_index_release`.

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
