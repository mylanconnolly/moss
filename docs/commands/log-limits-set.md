# log-limits-set

Change how much of the machine's log is kept.

```sig
log-limits-set [limits: record]
    -> result
```

`log-limits-set` asks the log keeper to keep by other limits. The
keeper writes them to its folder (`limits.msh`), so they hold at the
next boot too, and applies them at once: boots the new limits do not
allow are deleted, the oldest first, and never this boot.

## Arguments

| Argument | |
|---|---|
| `limits` | A record with any of `keep_boots` and `keep_days` (counts) and `max_total` and `max_boot` (sizes: a number of bytes, or text such as `"16mb"` or `"512 KB"`). A limit left out stays as it is. |

A value outside its bounds is moved to the nearest it may be (see
[`log-limits`](log-limits.md) for the bounds).

## Answers

`ok` with the record [`log-limits`](log-limits.md) answers, now. `err`
with a sentence when a value is not a count or a size, when this
program cannot ask the keeper, or when the keeper is keeping nothing
this boot.

## Examples

```msh
log-limits-set { keep_boots: 20, max_total: "64mb" }
log-limits-set { keep_days: 0 }
```

## Needs

The log keeper's control endpoint, given by a unit file as `{ tag:
logctl, session: true }`, and the kept log (`logs`). The session
manager hands both to an administrator's session alone.

## See also

- [`log-limits`](log-limits.md) reads them.
- [`log-forget`](log-forget.md) deletes a kept boot now.
