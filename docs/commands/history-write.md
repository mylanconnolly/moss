# history-write

Write the browser's history whole, a line a page.

```sig
history-write [entries: any]
    -> string
```

`history-write` answers the text of a history file holding the rows
given, oldest last visit first, each as [`history-line`](history-line.md)
writes it. Reading it back with [`history-read`](history-read.md)
gives the same rows.

## Arguments

| Argument | |
|---|---|
| `entries` | A list or table of `{ url, title, visits, last }`. |

## Answers

The text, a string.

## Examples

```msh
save "history.msh" (history-write $entries)
```

## Needs

Nothing.

## See also

- [`history-read`](history-read.md).
