# page-info

Report the memory and state of a page in a window.

```sig
page-info [id: string]
    -> record
```

`page-info` looks up the page domain behind a `page` widget of this
program's own `gui` and says whether it is alive and what memory it
holds against its budget. It is meant to be called from the `view` or
`update` of the window that shows the page.

## Arguments

| Argument | |
|---|---|
| `id` | The `id` of the `page` widget. |

## Answers

A record:

- `alive`: `true` when the page's domain is running.
- `used_kb`: the memory it holds, in KiB.
- `limit_kb`: its budget, in KiB.
- `node`: the fabric node that hosts the page. 0 is this machine.
- `exit`: the node the page's fetches leave through. 0 is this
  machine.
- `cookies`: how many cookies the site of the page's document has in
  the window's jar.

An `id` that names no page gives `false` and zeros, not an error. So
does a page that has died, apart from its `node` and `exit`. A page
hosted on another node is `alive` with its memory given as 0.

An argument that is not a string stops the line with `page-info: a
page id is needed`.

## Examples

```msh
let info = (page-info $tab.id)
(page-info t1) | get alive
match $info.alive { true => ((str $info.used_kb) + " of " + (str $info.limit_kb) + " KiB"); _ => "not running" }
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. It sees only the pages of the program that calls it.

## See also

- [`gui`](gui.md) for the `page` widget.
- [`web-render`](web-render.md) for a page loaded without a window.
- [The web](../web.md).
