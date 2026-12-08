# date

Tell the date and time, as a record.

```sig
date
    -> ok { unix: int, ms: int, iso: string, year: int, month: int, day: int, hour: int, minute: int, second: int, weekday: int, source: rtc | set } | err no_clock
```

`date` reads the wall clock the kernel keeps and answers with it both
whole and taken apart. The calendar fields are in UTC.

## Arguments

None.

## Answers

`ok` with a record:

- `unix`: seconds since the start of 1970.
- `ms`: the same in milliseconds.
- `iso`: the time as text, like `2026-09-05T02:47:33Z`.
- `year`, `month`, `day`, `hour`, `minute`, `second`: the calendar
  fields.
- `weekday`: 1 for Monday through 7 for Sunday.
- `source`: `rtc` when the time came from the machine's clock, `set`
  when it was set some other way.

`err no_clock` until the system knows the time.

## Examples

```msh
let d = (date)?
(date)? | get iso
match (date) { ok $d => $d.year; err _ => 0 }
```

## Needs

Nothing. Every shell and script has it.

## See also

- [`now`](now.md) for a clock to measure with, which needs no date.
- [`fmt-date`](fmt-date.md) and [`fmt-time`](fmt-time.md) for the date and time as a locale writes them.
