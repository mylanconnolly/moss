# notice-changes

How many notices there are and are unread, and whether anything changed.

```sig
notice-changes [since?: int, timeout?: int]
    -> record
```

`notice-changes` answers `{ serial, unread, live, quiet }`. `serial` counts the
changes to the list: a reader keeps the last one it saw and asks again
with it. When the service's count is still `since`, the answer waits
until it is not (a notice posted, updated, read, answered, gone) or
until `timeout` milliseconds have passed. With no `timeout`, or 0, it
answers at once: what a reader that wakes on a timer asks.

It is how the top bar learns of a notice without reading the whole list
each time: one small question, answered from the count alone.

## Arguments

| Argument | |
|---|---|
| `since` | The `serial` last seen. Left out: 0, which is never current. |
| `timeout` | How long to wait for a change, in milliseconds, up to ten minutes. Left out: not at all. |

## Answers

A record: `serial`, `unread` and `live`, ints, and `quiet`, whether do
not disturb is on. `unread` leaves out a muted source's notices, as the
bell does.

## Examples

```msh
let s = (notice-changes)
notice-changes $s.serial 2000
```

## Needs

`{ tag: noticectl, unit: noticesvc, control: true }`. Asked on the
preferences end (`noticeprefs`) it is refused.

## See also

- [`notice-rows`](notice-rows.md).
