# log-rows

The machine's log, as rows for a list widget.

```sig
log-rows [filter: string, paused: bool]
    -> record
```

`log-rows` is the Console app's table. Each call reads what is new in
the kernel's log into a store of its own, 64 KB of the most recent text,
and answers the lines that contain the filter, oldest first, newest
last. At most the newest 400 matching lines are answered.

The filter is matched against the whole line, and capitals matter. With
`paused` true nothing new is read, so the rows stand still while they
are looked at.

## Arguments

| Argument | |
|---|---|
| `filter` | Text a line must contain to be listed. `""` lists every line. |
| `paused` | `true` to read nothing new on this call; `false` to catch up first. |

## Answers

A record `{ rows, available, total, shown, summary }`. `rows` is a list
of `{ id, cells, text }`: `id` is the line's position in the log as a
string, which stays the same as new lines arrive; `cells` is the line's
time, its source and its message, the message cut at 200 bytes; `text`
is the whole line. The kernel's own lines have the source `kernel`.

`total` is how many lines are held, `shown` how many rows are answered,
and `summary` is a line of text saying both, and saying so when older
matches or older lines are no longer there.

`available` is `false`, with no rows, when the program does not hold the
`introspect` grant. It is not an error.

## Examples

```msh
let l = (log-rows "" false)
$l.summary
(log-rows "nvme" false).rows | map { $it.text }
(log-rows "warn" true).shown
```

## Needs

The `introspect` grant, in a script run by `mshrun`: the log is every
domain's. In a session, init honours the grant only for an
administrator's session, so for anyone else `available` is `false`.

At a shell prompt `available` is always `false`.

## See also

- [`log`](log.md) writes a line to the log.
- [`domain-rows`](domain-rows.md) is the other administrator's view.
- [`gui`](gui.md) for the list widget the rows are made for.
