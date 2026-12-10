# log-text

The newest lines of a boot's log, as one text.

```sig
log-text [boot: string, filter: string, source: string, limit: int]
    -> record
```

`log-text` answers the lines [`log-rows`](log-rows.md) would list, as
text, one line each: what the Logs app copies and saves. The newest
whole lines that fit in `limit` bytes are answered, in the order they
were written; older ones are left out, never a part of a line.

## Arguments

| Argument | |
|---|---|
| `boot` | `"live"` (or `""`) for this boot, or a kept boot's `id` from [`log-boots`](log-boots.md). |
| `filter` | Text a line must contain. `""` for every line. |
| `source` | The source a line must have. `""` for any. |
| `limit` | The most bytes to answer, from 1 to 262144 (256 KB). |

## Answers

A record `{ text, lines, matched, available }`. `text` is the lines,
each ending in a newline. `lines` is how many are in it and `matched`
how many matched in all: when `lines` is smaller, the oldest did not
fit. `available` is `false`, with no text, without the grant this
boot's log needs, or when the kept boot is not there.

This boot's log is the 64 KB `log-rows` holds of it, not the whole
boot. A kept boot's lines are its records (see [Filesystems and
views](../filesystem.md#the-kept-log)): number, time since boot, wall
clock time, source, message. When `limit` is more than 4096 the text
begins with the boot's header line, which says which boot and build it
is, so a saved file says what it is.

## Examples

```msh
(log-text "live" "" "" 4096).text | copy-text
let t = (log-text "41" "" "kernel" 262144)
save-as "kernel.txt" $t.text
```

## Needs

As [`log-rows`](log-rows.md): the `introspect` grant for this boot,
and the kept log for an earlier one.

## See also

- [`copy-text`](copy-text.md) puts text on the clipboard, at most 4 KB.
- [`save-as`](save-as.md) saves text where the user chooses, at most 256 KB.
