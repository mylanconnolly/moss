# unit-up

Say whether init has a unit up.

```sig
unit-up [unit: string]
    -> bool
```

`unit-up` asks this program's init for its list of units and reads one
unit's state. A unit is up when it was started and its domain is still
alive: an app that has exited or crashed reads as down.

The dock uses it to clear an app's running mark when the app goes away.

## Arguments

| Argument | |
|---|---|
| `unit` | The unit's name, 1 to 16 bytes. |

## Answers

`true` when the unit is up. `false` when it is down, when init has no
unit of that name, and when init could not be asked: the three are not
told apart.

A name of the wrong length, or a program without init's channel, is an
error that stops the line.

## Examples

```msh
unit-up terminal
if (not (unit-up "settings")) { launch settings }
[explorer, terminal, settings] | filter (fn [u] { unit-up $u })
```

## Needs

Init's channel, which a unit is given with `{ tag: init, self: true }`.
The shells and the desktop's apps have it.

The init reached is the program's own. In a session that is the
session's init, so the command works on the session's units and not the
machine's.

## See also

- [`launch`](launch.md) and [`unit-stop`](unit-stop.md).
- [`unit-rows`](unit-rows.md) for every unit at once, with what each costs.
- [`svc`](svc.md) for the same list as a table at a shell.
- [`machine-unit-up`](machine-unit-up.md) for the machine's units from inside a session.
