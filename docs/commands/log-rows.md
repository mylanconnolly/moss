# log-rows

The machine's log, as rows for a list widget.

```sig
log-rows [filter: string, paused: bool, boot?: string, source?: string]
    -> record
```

`log-rows` is the Logs app's table. It reads this boot's log, live, or
an earlier boot's as the log keeper kept it on the system volume, and
answers the lines that contain the filter, oldest first, newest last.
At most the newest 300 matching lines are answered.

This boot's log is the kernel's ring: each call reads what is new into
a store of its own, 64 KB of the most recent text. With `paused` true
nothing new is read, so the rows stand still while they are looked at.

An earlier boot's log is read from the kept files, up to `max_boot`
(2 MB unless an administrator changed it).
It is read once each time `boot`, `filter` or `source` changes, and
only the newest 300 matching lines are held; calls in between answer
from those.

The filter is matched against the whole line, and capitals matter. The
source is matched against a line's source exactly.

## Arguments

| Argument | |
|---|---|
| `filter` | Text a line must contain to be listed. `""` lists every line. |
| `paused` | `true` to read nothing new on this call; `false` to catch up first. Only this boot's log has anything new. |
| `boot` | Which boot: `""` or `"live"` for this one, or the `id` of a kept boot from [`log-boots`](log-boots.md). Left out, this boot. |
| `source` | A source a line must have, such as `kernel`, `init` or `fontsvc`. `""` or left out, any. |

## Answers

A record `{ rows, available, total, shown, summary, sources, boot,
zone }`.
`rows` is a list of `{ id, cells, text }`: `id` is the line's position
in the log (in a kept boot, its record's number) as a string, which
stays the same as new lines arrive;
`cells` is the line's time, its source and its message, the message cut
at 200 bytes; `text` is the whole line. The kernel's own lines have the
source `kernel`; a program that runs a script has its unit's name.

The time in `cells` is the session's own clock, in the zone the
locale service holds for the session, when the program was handed it
and the line's wall-clock time is known; `zone` says which (`CST`,
`UTC`). Otherwise it is the line's own stamp: UTC, or the time since
boot (`+12.345`) for a line written before the clock was known. `text`
is the line as written, in UTC.

`total` is how many lines there are, `shown` how many rows are
answered, and `summary` is a line of text saying both, and saying so
when older matches or older lines are no longer there. For a kept boot
it also says when lines in its middle were not kept: a boot keeps its
first half and its newest lines within `max_boot`.

`sources` is every source the boot's lines have, in alphabetical order:
what a source picker offers.

`available` is `false`, with no rows, when the program does not hold the
`introspect` grant. It is not an error. A kept boot that is no longer
there answers no rows and a summary that says so.

## Examples

```msh
let l = (log-rows "" false)
$l.summary
(log-rows "nvme" false).rows | map { $it.text }
(log-rows "warn" true).shown
(log-rows "" true "41" "kernel").rows | len
```

## Needs

The `introspect` grant, in a script run by `mshrun`: the log is every
domain's. In a session, init honours the grant only for an
administrator's session, so for anyone else `available` is `false`.

An earlier boot also needs the kept log, given by a unit file as
`{ tag: logs, session: true }`; the session manager hands it to an
administrator's session alone.

At a shell prompt `available` is always `false`.

## See also

- [`log-boots`](log-boots.md) lists the kept boots.
- [`log-text`](log-text.md) answers the same lines as one text, to copy or save.
- [`log`](log.md) writes a line to the log.
- [`domain-rows`](domain-rows.md) is the other administrator's view.
- [`gui`](gui.md) for the list widget the rows are made for.
