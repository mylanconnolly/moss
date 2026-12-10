# log-boots

The boots whose log the system kept.

```sig
log-boots
    -> list
```

The log keeper writes the machine's log to the system volume as it is
written, one file for each boot, and keeps as many boots as its limits
allow (by default eight, thirty days, 2 MB a boot, 16 MB in all; see
[`log-limits`](log-limits.md)).
`log-boots` lists them, the newest first, so that the log of a boot
that crashed, hung or was restarted can be read after it with
[`log-rows`](log-rows.md).

The newest is this boot's own, as far as the keeper has written it,
and has `current` true.

## Answers

A list of records `{ id, boot, label, started, size, size_text,
lines, current, partial, stopped }`:

| Field | |
|---|---|
| `id` | The boot's number as a string: what `log-rows` and `log-text` take as `boot`. |
| `boot` | The boot's number. Each boot is one more than the one before. |
| `label` | A line to show: `Boot 41, 2026-12-10 18:04 UTC, 312 KB`. |
| `started` | When the boot began, in seconds since 1970 (UTC); `0` when the machine did not know the time. |
| `size` | The bytes kept of it. |
| `size_text` | The same, written for a person. |
| `lines` | How many lines the boot wrote: its last line's number. |
| `current` | `true` for this boot. |
| `partial` | `true` when lines in its middle were not kept: it passed its limit (`max_boot`). |
| `stopped` | `"ended by a panic"` or `"stopped unexpectedly"` when the boot's end was recovered from the kernel's kept ring after a stop nobody asked for; `""` otherwise. The label says it too. |

The list is empty when the program was not handed the kept log: in a
session that is not an administrator's, or on a machine with no system
volume.

## Examples

```msh
log-boots | map { $it.label }
log-boots | filter { not $it.current } | first 1
```

## Needs

The kept log, given by a unit file as `{ tag: logs, session: true }`.
The session manager hands it to an administrator's session alone: the
log is every program's.

## See also

- [`log-rows`](log-rows.md) reads a kept boot's lines.
- [`log-text`](log-text.md) answers them as one text, to copy or save.
- [`log-limits`](log-limits.md) says how much is kept and by what limits.
- [`log-forget`](log-forget.md) deletes a kept boot.
