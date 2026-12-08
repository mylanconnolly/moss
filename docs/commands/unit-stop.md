# unit-stop

Ask init to stop a unit.

```sig
unit-stop [unit: string]
    -> bool
```

`unit-stop` asks this program's init to stop a unit. Init destroys the
unit's domain if it is up and marks the unit stopped, so it is not
restarted. Nothing is asked of the unit itself: it gets no chance to
save.

A later [`launch`](launch.md) or [`dial`](dial.md) starts it again. The
command also writes a line to the program's log saying what was stopped
and whether it worked.

## Arguments

| Argument | |
|---|---|
| `unit` | The unit's name, 1 to 16 bytes. |

## Answers

`true` when init stopped the unit. A unit that was not up is still
marked stopped, and the answer is `true`.

`false` when init has no unit of that name or could not be asked.

A name of the wrong length, or a program without init's channel, is an
error that stops the line.

## Examples

```msh
unit-stop terminal
match (unit-stop $name) { true => ("Stopped " + $name); _ => ("Could not stop " + $name) }
```

## Needs

Init's channel, which a unit is given with `{ tag: init, self: true }`.
The shells and the desktop's apps have it.

The init reached is the program's own. In a session that is the
session's init, so the command works on the session's units and not the
machine's. A session's app can stop that session's apps, never another
user's or the system's.

## See also

- [`launch`](launch.md) and [`unit-up`](unit-up.md).
- [`unit-rows`](unit-rows.md) for what is running.
- [`machine-unit-stop`](machine-unit-stop.md) for the machine's units from inside a session.
- [Supervision](../boot.md#supervision) in the boot guide.
