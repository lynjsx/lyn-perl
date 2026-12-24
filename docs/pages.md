# Pages, Layouts, Dynamic Routes & SPA Navigation

## File-Based Page Routing

Any `.lynp` file under `ui/pages/` becomes an HTTP GET route automatically:

| File | URL Pattern | Props Passed |
| --- | --- | --- |
| `ui/pages/index.lynp` | `/` | `{}` |
| `ui/pages/pricing.lynp` | `/pricing` | `{}` |
| `ui/pages/users/[id].lynp` | `/users/:id` | `$id` |
| `ui/pages/docs/[...slug].lynp` | `/docs/*slug` | `$slug` |
| `ui/pages/not_found.lynp` | 404 fallback | `$path` |

A page file may hold several PascalCase subs (small components it uses): **the last PascalCase sub in the file is the
page**. Put the page's own sub at the end:

```perl
sub Row($item = {}) { return <li>{$item->{name}}</li>; }

sub Products() {                       # the last one: the page
    my $items = Catalog->all;
    return <ul>{map { <Row item={$_} /> } @{$items}}</ul>;
}
```

## Explicit `route()` Annotations

```perl
route('/articles/:slug');
sub ArticleShow($slug = '') {
    Page->title("Article: $slug");
    return <article><h1>{$slug}</h1></article>;
}
```

## Typed Route and Query Parameters

```perl
# ui/pages/users/[id].lynp        /users/42?page=2&tab=likes
params(id => 'int', page => 'int');
sub UserPage($id, $page = 1, $tab = 'posts') {
    return <h1>User {$id}, page {$page}, {$tab}</h1>;
}
```

The page's arguments come from the route, then from the query string. `/users/abc` is a 404 and `?page=x` a 400; types are `int`, `num`, `bool` and `str`.

## Persistent Layouts (`layout.lynp`)

Create `ui/pages/layout.lynp` (and optional nested `layout.lynp` files in subdirectories). Lyn wraps `{$children}` in `<lyn-slot data-pe-slot="Layout">` so SPA navigation swaps only inner page markup while keeping layout island state alive (the new page's islands start from the state its server render gave them):

```perl
sub Layout($children = '') {
    return (
        <html lang="en">
        <head>
            <meta charset="utf-8" />
            <title>My Lyn Perl App</title>
            <link rel="stylesheet" href="/style.css" />
        </head>
        <body>
            <nav>
                <a href="/">Home</a>
                <a href="/pricing">Pricing</a>
                <a href="/_lyn/studio" data-reload>Lyn Studio &#8599;</a>
            </nav>
            <main>{$children}</main>
        </body>
        </html>
    );
}
```

The layout's `<title>` element is always replaced: by `Page->title(...)` when the page sets one, otherwise by `"name"`
in `lyn.json`, `APP_NAME` in `.env`, or the folder's name. Set the site's title in `lyn.json`, not in the layout's `<title>` text.

## SPA vs MPA & Shallow URL Navigation

- **`"navigation": "spa"`**: Internal links prefetch on hover and swap `<lyn-slot>` in place. Add `data-reload` on links that should perform a full page load.
- **`"navigation": "mpa"`**: Classic full-page navigation—static pages with no islands ship **0 bytes of JS**.
- **Shallow History API updates**:

```perl
navigate('/?priority=high', shallow => 1);
navigate('/?priority=high', shallow => 1, replace => 1);
```

## Redirects & HTTP Status

```perl
sub LegacyPage() {
    Page->redirect('/new-home', 301);
    return <div>Redirecting...</div>;
}
```

Redirects go to paths on this site. An absolute or protocol-relative URL (`https://…`, `//host`, `/\host`) is refused unless you opt in: `Page->redirect($url, 302, allow_external => 1)` (and `Lyn::Http::Response->redirect($url, allow_external => 1)`). So is an address with a control character or a space in front, because browsers read those differently. Characters outside ASCII are percent-encoded (`/café` goes out as `/caf%C3%A9`). The same holds for `Page->redirect` in a handler or in reactive markup. Never pass a user-supplied `next=` value with `allow_external`.
