# launch

Start a unit through init and let go of it.

```sig
launch [unit: string]
    -> ok any | err string
```

`launch` asks this program's init to bring a unit up, and keeps nothing:
no handle, no channel. Init supervises the unit from then on. It is how
the dock starts an app.

A unit that is already up is left as it is, and the answer is still
`ok`. A unit that was stopped with [`unit-stop`](unit-stop.md) is
started again. `launch` returns when init has started the unit, not when
the unit has finished.

## Arguments

| Argument | |
|---|---|
| `unit` | The unit's name, 1 to 16 bytes: the name of its unit file without `.msh`. |

## Answers

`ok` with the unit's name.

`err refused` when init has no unit of that name or could not start it.
`err init did not answer` when init cannot be reached.

A name of the wrong length, or a program without init's channel, is an
error that stops the line.

## Examples

```msh
launch settings
match (launch "terminal") { ok $name => ("started " + $name); err $why => $why }
if (not (unit-up "explorer")) { launch explorer }
```

## Needs

Init's channel, which a unit is given with `{ tag: init, self: true }`.
The shells and the desktop's apps have it.

The init reached is the program's own. In a session that is the
session's init, so the command works on the session's units and not the
machine's.

## See also

- [`unit-up`](unit-up.md) and [`unit-stop`](unit-stop.md).
- [`dial`](dial.md) starts a unit and keeps a handle to call it.
- [`machine-launch`](machine-launch.md) for the machine's units from inside a session.
- [`apps`](apps.md) for what can be launched.
- [Unit files](../boot.md#unit-files) in the boot guide.
