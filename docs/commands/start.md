# start

Start a service by its unit name.

```sig
start [service: string]
    -> ok (started | stopped) | err (refused | unreachable)
```

`start` asks init for the unit called `service`. If the unit is not
running, init brings it up. If it had been stopped with `stop`, that
is forgotten, and init looks after it again.

Starting a unit that is already up changes nothing and still answers
`ok started`.

## Arguments

| Argument | |
|---|---|
| `service` | The unit's name, as `svc` shows it. 1 to 16 bytes; anything else stops the line. |

## Answers

`ok started` when the unit is up. `start` never answers `stopped`:
that word is `stop`'s, and the two commands share one shape.

`err refused` when init knows no unit of that name, or could not
bring it up. `err unreachable` when init did not answer.

## Examples

```msh
start net
(start net)?
match (start logsvc) { ok _ => "up"; err refused => "no such unit, or it would not start"; err $e => $e }
svc | where state == down | get name | map { start $it }
```

## Needs

Init's front channel, which every shell is given. The system's shell
talks to the system's init. A session's shell talks to the session's
own init and controls that session's units only.

## See also

- [`stop`](stop.md) is the opposite.
- [`svc`](svc.md) lists the units and their state.
- [`unit-up`](unit-up.md), [`unit-stop`](unit-stop.md) for the same from a script without a shell.
- [Boot and init](../boot.md).
