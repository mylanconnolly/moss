# site-data

List the sites that keep storage or cookies with this window's pages.

```sig
site-data
    -> list
```

`site-data` asks the page host behind this program's own `gui` — the
window's broker, which keeps every page's `localStorage` and the
cookie jar — which sites keep something on this machine. Sites are
grouped by their registrable domain (`news.example.com` and
`www.example.com` are one row, `example.com`). It is meant for a
browser's Settings.

## Answers

A list of records, one a site:

- `site`: the registrable domain.
- `storage`: the bytes of its `localStorage` files (and of storage
  not yet written, for a site first touched in this session).
- `cookies`: how many cookies it has in the jar.

A window with no page host yet gives an empty list.

## Examples

```msh
site-data | map (fn [r] { $r.site + ": " + (str $r.cookies) + " cookies" })
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. It sees only the host of the program that calls it.

## See also

- [`site-data-clear`](site-data-clear.md) to clear a site's data.
- [`page-info`](page-info.md) for a page's cookie count.
- [The web](../web.md).
