# machine-launch

Start one of the machine's units through the machine's init.

```sig
machine-launch [unit: string]
    -> ok any | err string
```

`machine-launch` is [`launch`](launch.md) addressed to the machine's
init and not the session's. The Nodes app uses it to start a guest node,
which is a unit of the machine.

A unit that is already up is left as it is. The command writes a line to
the program's log saying what was asked and whether it worked.

## Arguments

| Argument | |
|---|---|
| `unit` | The unit's name, 1 to 16 bytes. |

## Answers

`ok` with the unit's name.

`err no machine init` when the program was not given the machine's init.
`err refused` when that init has no unit of the name, could not start
it, or did not answer.

A name of the wrong length is an error that stops the line.

## Examples

```msh
match (machine-launch "vmnode") { ok _ => "starting a guest node"; err $why => ("cannot start one: " + $why) }
```

## Needs

The machine's init. A script run by `mshrun` as a system unit has it as
its own init. A desktop app has it only when its unit file asks, with
`{ tag: sysinit, session: true, optional: true }`, and the session is an
administrator's.

At a shell prompt the answer is always `err no machine init`: the shell
reaches its own init with [`launch`](launch.md).

## See also

- [`machine-unit-up`](machine-unit-up.md) and [`machine-unit-stop`](machine-unit-stop.md).
- [`launch`](launch.md) for the program's own init.
- [The same init at another radius](../boot.md#the-same-init-at-another-radius) in the boot guide.
