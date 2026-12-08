# machine-unit-stop

Stop one of the machine's units.

```sig
machine-unit-stop [unit: string]
    -> bool
```

`machine-unit-stop` is [`unit-stop`](unit-stop.md) addressed to the
machine's init and not the session's. That init destroys the unit's
domain if it is up and marks the unit stopped, so it is not restarted.

The command writes a line to the program's log saying what was asked and
whether it worked.

## Arguments

| Argument | |
|---|---|
| `unit` | The unit's name, 1 to 16 bytes. |

## Answers

`true` when the machine's init stopped the unit.

`false` when it has no unit of that name, could not be asked, or the
program was not given the machine's init.

A name of the wrong length is an error that stops the line.

## Examples

```msh
match (machine-unit-stop "vmnode") { true => "The guest node was stopped."; _ => "The guest node could not be stopped." }
```

## Needs

The machine's init. A script run by `mshrun` as a system unit has it as
its own init. A desktop app has it only when its unit file asks, with
`{ tag: sysinit, session: true, optional: true }`, and the session is an
administrator's.

At a shell prompt the answer is always `false`; use
[`unit-stop`](unit-stop.md) there.

## See also

- [`machine-launch`](machine-launch.md) and [`machine-unit-up`](machine-unit-up.md).
- [`unit-stop`](unit-stop.md) for the program's own init.
