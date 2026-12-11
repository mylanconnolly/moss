# notice-at

Set a notice to appear at a time of day, once or again and again.

```sig
notice-at [when: int | string, title: string, body?: string | record, options?: record]
    -> ok int | err string
```

`notice-at` hands the session's notice service a notice and a wall time
in your time zone, and answers the number of what it set. The service
shows the notice at that time, as this program's, whether this program
is still running or not.

`07:00` alone is the next 07:00: today if it has not come yet, else
tomorrow. A date before it (`2026-12-24 18:00`) is that day; a date
whose time has passed is refused. With `repeat` it comes back: `daily`,
`weekdays` (Monday to Friday) or `weekly` (on the weekday of its first
time).

A time of day follows the clock. Set the clock forward past it and it
appears (and the top bar says when it was due); set the clock back and
it waits. Change your time zone and it moves, so that 07:00 is still
07:00 where you are; one that is then past appears at once. If the
session is down at its time, it appears at your next sign-in, saying
when it was due; a repeat that was missed several times appears once
and goes on from its next time.

Buttons, the limit of 50 waiting and keys are as for
[`notice-in`](notice-in.md).

## Arguments

| Argument | |
|---|---|
| `when` | `HH:MM` or `HH:MM:SS`, 24 hours, after a date `YYYY-MM-DD ` (or `YYYY-MM-DDT`) for a day other than the next. |
| `title` | One line saying what it is about. |
| `body` | Optional. What the user is to know. The options may come here instead when there is no body. |
| `options` | Optional. As for [`notice-in`](notice-in.md), and `repeat`: `none` (the default), `daily`, `weekdays` or `weekly`. |

## Answers

`ok` with the number of what was set. `err` with a sentence saying why
not: a time that is not one or has passed, the machine not knowing the
time yet, a limit, the service gone.

## Examples

```msh
notice-at 07:00 "Wake up" { repeat: daily }
notice-at "2026-12-24 18:00" "Dinner" "At grandmother's"
notice-at 08:30 "Stand-up" { repeat: weekdays, key: "standup" }
```

## Needs

The session's notice service, given by the program's unit file as `{
tag: notices, unit: noticesvc }`. Without it the command stops with a
message saying the program holds no `notices` capability. The service
knows your time zone from the session's locale service.

## See also

- [`notice-in`](notice-in.md) for a wait.
- [`notice-scheduled`](notice-scheduled.md), [`notice-cancel`](notice-cancel.md), [`notice-enable`](notice-enable.md).
- [Notices](../notices.md), the guide.
