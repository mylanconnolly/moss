# help-page-of

Tell which documentation page an address in Help is.

```sig
help-page-of [url: string]
    -> string
```

In Help a page is drawn by the web engine, and each page has an
address the Help program answers itself. When a link is followed
inside a page, the window is told the new address;
`help-page-of` turns it back into the page's path, so the sidebar
can follow.

It is for the Help application's own script.

## Arguments

| Argument | |
|---|---|
| `url` | An address a `page` widget reported. |

## Answers

The page's path (`msh-values`, `commands/ls`; `README` for the
front page), or an empty string for an address that is not one of
the documentation's.

## Examples

```msh
help-page-of "http://docs.moss.internal/commands/ls"
help-page-of "https://example.org/"
```

## See also

- [`help-pages`](help-pages.md) for the paths there are.
- [`gui`](gui.md) for the `page` widget and its events.
