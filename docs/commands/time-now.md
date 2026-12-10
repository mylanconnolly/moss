# time-now

Tell the date and time in the session's time zone.

```sig
time-now
    -> ok record | err string
```

`time-now` answers the present instant and what the clocks of the
session's zone say at it. For text to show a person, use
[`fmt-date`](fmt-date.md) and [`fmt-time`](fmt-time.md), which write
it the way the session's locale does; this is for a program that
needs the numbers, such as a calendar.

## Answers

`ok` with a record:

| Field | |
|---|---|
| `unix` | Seconds since 1970-01-01 UTC. The same whatever the zone. |
| `zone` | The session's zone (`America/Chicago`; `UTC` when none was set). |
| `abbrev` | What the zone calls this time of year: `CST`, `CDT`, `+0530`. |
| `offset` | Seconds east of UTC at this instant. Negative west of Greenwich. |
| `summer` | `true` when summer ("daylight saving") time is in force. |
| `year`, `month`, `day` | The date there. `month` is 1 to 12. |
| `hour`, `minute`, `second` | The time there, on a 24-hour clock. |
| `weekday` | 1 for Monday to 7 for Sunday. |

`err no_clock` on a machine that does not know the time.

## Examples

```msh
(time-now)?.zone
let n = (time-now)?; (str $n.hour) + ":" + (str $n.minute) + " " + $n.abbrev
```

## Needs

The locale service.

## See also

- [`sessionzone`](sessionzone.md) to set the zone.
- [`date`](date.md) for the instant in UTC, anywhere.
