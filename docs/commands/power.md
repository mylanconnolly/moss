# power

Shut the machine down or restart it.

```sig
power [action: string]
    -> bool
```

`power` asks this program's init to end with a power request. Init
answers, destroys every unit it started and exits. In a session, the
session's init does this and the session manager passes the same request
to the system's init, which first has the filesystem commit what it
holds. When the system's init has exited, the machine turns off or
restarts.

The program that asked is one of the units destroyed, so nothing after
`power` on the line should be counted on to run. Nothing asks whether
you are sure: put a [`confirm`](confirm.md) in front if that is wanted.

## Arguments

| Argument | |
|---|---|
| `action` | `shutdown` to turn the machine off, or `restart`. Any other word is an error. |

## Answers

`true` when init took the request, or went down with it before
answering. `false` when init answered something else or could not be
reached.

A word that is neither action, or a program without init's channel, is
an error that stops the line.

## Examples

```msh
power restart
power shutdown
if (confirm "Shut the machine down?") { power shutdown }
```

## Needs

Init's channel, which a unit is given with `{ tag: init, self: true }`.
The shells and the desktop's apps have it. Any program that holds it can
end the machine: there is no further check.

## See also

- [`confirm`](confirm.md) to ask first.
- [`boot-flags-next`](boot-flags-next.md) to set flags for the restart.
- [Shutdown](../boot.md#shutdown) in the boot guide.
