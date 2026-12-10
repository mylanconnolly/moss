# month-of

Lay a month out the way a calendar shows it.

```sig
month-of [year?: int, month?: int]
    -> ok record | err string
```

`month-of` answers a month in the session's time zone and locale:
how many days it has, which column the first falls in, what to write
over the columns, and which day is today. A window that draws a
calendar draws what this says; it does no date arithmetic of its own.

With no arguments it answers the month it is now, where the session's
zone is.

## Arguments

| Argument | |
|---|---|
| `year` | Optional. 1 to 9999. |
| `month` | Optional. 1 to 12. Give both or neither. |

## Answers

`ok` with a record:

| Field | |
|---|---|
| `year`, `month` | The month answered. |
| `name` | The month's name in the session's locale (`December`, `Dezember`). |
| `days` | How many days it has. |
| `weekdays` | Seven short names of days, in the order of the columns: from Sunday where the locale's region begins its week on Sunday, from Monday elsewhere. |
| `cells` | The days in rows of seven: a number for a day, 0 for a cell before the first or after the last. Its length is a multiple of 7. |
| `today` | Today's day of the month if this is the present month, else 0. |

`err no_clock` on a machine that does not know the time; `err
no_locale` when the system has no data for the session's locale.

The line stops for a year or month out of range.

## Examples

```msh
(month-of)?.name
(month-of 2027 2)?.days
(month-of)?.cells | chunk 7
```

## Needs

The locale service.

## See also

- [`time-now`](time-now.md) for the instant itself.
- [`sessionzone`](sessionzone.md) and [`sessionlocale`](sessionlocale.md), which decide what this answers.
