# log-limits

How much of the machine's log is kept on the disk, and by what limits.

```sig
log-limits
    -> record
```

The log keeper keeps each boot's log on the system volume, and lets
the oldest boots go when one of four limits is reached. `log-limits`
reads them and adds up what is kept now.

## Answers

A record:

| Field | |
|---|---|
| `available` | `false` when this program was not handed the kept log; the other fields are then missing. |
| `keep_boots` | Boots kept, this one included. |
| `keep_days` | Days a boot is kept after it began; `0` for no limit by age. |
| `max_total` | Bytes all the kept boots may take. |
| `max_boot` | Bytes one boot may take. |
| `max_total_text`, `max_boot_text` | The two sizes written for a person. |
| `used`, `used_text` | Bytes kept now. |
| `boots` | Boots kept now. |
| `summary` | A line to show: `1.2 MB of 16 MB, 3 of 8 boots, 30 days`. |
| `can_change` | `true` when this program may change the limits and forget boots: it holds the keeper's control endpoint. |

The limits are, when nobody has changed them, and at least and at most:

| Limit | Default | Least | Most |
|---|---|---|---|
| `keep_boots` | 8 | 1 | 100 |
| `keep_days` | 30 | 0 (no limit) | 3650 |
| `max_total` | 16 MB | 256 KB | 1 GB |
| `max_boot` | 2 MB | 64 KB | 64 MB, and not more than `max_total` |

Whichever limit is reached first lets the oldest boot go. This boot is
never let go: it is kept within `max_boot`, its first half and its
newest lines. A boot whose start is not known (the clock was not set
while it ran) is never let go by age, only by count or size.

## Examples

```msh
(log-limits).summary
(log-limits).max_total_text
```

## Needs

The kept log, given by a unit file as `{ tag: logs, session: true }`:
an administrator's session has it.

## See also

- [`log-limits-set`](log-limits-set.md) changes them.
- [`log-boots`](log-boots.md) lists the kept boots.
