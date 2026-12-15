# Shared Context, Reactive `Page` & `z_index`

## Shared Reactive `context()`

Share reactive state across sibling or nested islands—and preserve it across SPA navigations—using `context('key', $default)`:

```perl
sub CartCount() {
    my $cart = context('cart', []);
    return <span class="badge">Cart ({scalar(@{$cart})})</span>;
}

sub BuyButton($sku = 'PERL-1') {
    my $cart = context('cart', []);
    return (
        <button onClick={sub { push @{$cart}, $sku; }}>
            Add {$sku}
        </button>
    );
}
```

## Reactive `Page->title`, `Page->head`, `Page->path` & `Page->redirect`

Any `Page->*` call referencing reactive variables updates during both SSR **and** client-side state transitions:

```perl
sub Inbox() {
    my $unread = state(3);
    Page->title($unread > 0 ? "($unread) Inbox" : 'Inbox');
    Page->head('<meta name="robots" content="noindex" />');

    return (
        <section>
            <p>Current route: <code>{Page->path}</code></p>
            <button onClick={sub { $unread = 0; }}>Mark all read</button>
        </section>
    );
}
```

## Semantic `z_index` Stack Manager

Use semantic layer tokens (`base: 0`, `dropdown: 1000`, `sticky: 1100`, `overlay: 1200`, `modal: 1300`, `popover: 1400`, `toast: 1500`, `tooltip: 1600`) across both SSR and the browser:

```perl
sub ModalStack() {
    my $open = state(0);
    my $z    = state(z_index('modal'));

    return (
        <div>
            <button onClick={sub { $z = z_index_next('modal'); $open = 1; }}>Open Modal</button>
            {$open ? (
                <div class="overlay" style={"z-index: $z"}>
                    <button onClick={sub { z_index_release('modal', $z); $open = 0; }}>Close</button>
                </div>
            ) : ''}
        </div>
    );
}
```
