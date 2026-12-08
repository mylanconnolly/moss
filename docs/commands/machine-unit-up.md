# machine-unit-up

Say whether one of the machine's units is up.

```sig
machine-unit-up [unit: string]
    -> bool
```

`machine-unit-up` is [`unit-up`](unit-up.md) addressed to the machine's
init and not the session's. A unit is up when it was started and its
domain is still alive.

## Arguments

| Argument | |
|---|---|
| `unit` | The unit's name, 1 to 16 bytes. |

## Answers

`true` when the unit is up. `false` when it is down, when the machine's
init has no unit of that name, when it could not be asked, and when the
program was not given the machine's init. These are not told apart.

A name of the wrong length is an error that stops the line.

## Examples

```msh
let guest = (machine-unit-up "vmnode")
if (not $guest) { machine-launch "vmnode" }
```

## Needs

The machine's init. A script run by `mshrun` as a system unit has it as
its own init. A desktop app has it only when its unit file asks, with
`{ tag: sysinit, session: true, optional: true }`, and the session is an
administrator's.

At a shell prompt the answer is always `false`; use
[`unit-up`](unit-up.md) there.

## See also

- [`machine-launch`](machine-launch.md) and [`machine-unit-stop`](machine-unit-stop.md).
- [`unit-up`](unit-up.md) for the program's own init.
