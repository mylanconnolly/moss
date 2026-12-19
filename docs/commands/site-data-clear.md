# site-data-clear

Clear what a site, or every site, keeps with this window's pages.

```sig
site-data-clear [site: string, what: string]
    -> record
```

`site-data-clear` has the page host behind this program's own `gui`
delete a site's `localStorage` (from memory and from its files) or
its cookies, or both. The site is a registrable domain, as
[`site-data`](site-data.md) names it, or any host under one; `""`
is every site. A page open now keeps its `sessionStorage`; its next
`localStorage` read finds nothing.

## Arguments

| Argument | |
|---|---|
| `site` | The site, or `""` for every site. |
| `what` | `"storage"`, `"cookies"` or `"all"`. |

## Answers

A record: `files`, how many storage files were deleted, and
`cookies`, how many cookies.

A `what` that is none of the three stops the line with
`site-data-clear: what is "storage", "cookies" or "all"`.

## Examples

```msh
site-data-clear "" "cookies"
(site-data-clear "example.com" "all").files
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. It reaches only the host of the program that calls it.

## See also

- [`site-data`](site-data.md) to list the sites.
- [The web](../web.md).
