# notice-in

Set a notice to appear after a wait, even if this program has exited by then.

```sig
notice-in [when: int | string, title: string, body?: string | record, options?: record]
    -> ok int | err string
```

`notice-in` hands the session's notice service a notice and a wait, and
answers the number of what it set. The service shows the notice when
the wait is over, as this program's, whether this program is still
running or not: a script can set "Tea is ready" in ten minutes and end.

A wait goes by the machine's own steady clock: setting the wall clock
forward or back does not move it. If the session ends first, the
notice is kept in your home by the wall time it was due, and appears at
your next sign-in; if that is more than a minute after its time, the
top bar says when it was due ("was due 7:00 AM").

A notice set for later has no buttons of this program's, since nobody
may be there to hear them. The service offers its own instead, and
carries them out itself: `snooze` gives it `Snooze N min` (set it again,
that many minutes on) and `Dismiss`, and `dismiss` gives it `Dismiss`
alone.

One program may have 50 notices waiting at once; one past that is
refused, with the reason. A `key` this program already used on one
waiting replaces that one, keeping its number.

## Arguments

| Argument | |
|---|---|
| `when` | The wait: seconds as a number, or text: `90s`, `10m`, `1h30m`, `2h`, `1d`. From 1 second to a week. |
| `title` | One line saying what it is about. |
| `body` | Optional. What the user is to know. The options may come here instead when there is no body. |
| `options` | Optional. A record: `icon`, `urgency` (`low` or `normal`), `key` and `expires` as for [`notice-send`](notice-send.md); `snooze`, minutes from 1 to 60; `dismiss`, `true` for a Dismiss button; `alarm`, `true` to break through do not disturb (only for a program whose unit file says `alarms: true`, the Clock's); `enabled`, `false` to set it switched off. |

## Answers

`ok` with the number of what was set (for [`notice-cancel`](notice-cancel.md)
and [`notice-enable`](notice-enable.md)). `err` with a sentence saying
why not: a wait that is not one, a limit, the service gone.

## Examples

```msh
notice-in 10m "Tea is ready"
notice-in 90 "Stretch" "Stand up for a minute"
notice-in 25m "Break" { key: "pomodoro", dismiss: true }
let id = (notice-in 1h "Call back" "The plumber")?
notice-cancel $id
```

## Needs

The session's notice service, given by the program's unit file as `{
tag: notices, unit: noticesvc }`. Without it the command stops with a
message saying the program holds no `notices` capability.

## See also

- [`notice-at`](notice-at.md) for a time of day, which may repeat.
- [`notice-scheduled`](notice-scheduled.md), [`notice-cancel`](notice-cancel.md), [`notice-enable`](notice-enable.md).
- [Notices](../notices.md), the guide.
