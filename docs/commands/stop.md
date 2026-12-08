# stop

Stop a service and keep it from being restarted.

```sig
stop [service: string]
    -> ok (started | stopped) | err (refused | unreachable)
```

`stop` asks init to stop the unit called `service`. Init destroys the
unit's domain if it is running and marks the unit stopped, so it is
not restarted on its own. `start` brings it back.

Stopping a unit that is already down still answers `ok stopped` and
still leaves the mark.

## Arguments

| Argument | |
|---|---|
| `service` | The unit's name, as `svc` shows it. 1 to 16 bytes; anything else stops the line. |

## Answers

`ok stopped`. `stop` never answers `started`: that word is `start`'s,
and the two commands share one shape.

`err refused` when init knows no unit of that name.
`err unreachable` when init did not answer.

## Examples

```msh
stop net
(stop net)?; start net
match (stop logsvc) { ok _ => "down"; err $e => $e }
svc | where name == net
```

## Needs

Init's front channel, which every shell is given. The system's shell
talks to the system's init. A session's shell talks to the session's
own init and controls that session's units only.

## See also

- [`start`](start.md) is the opposite.
- [`svc`](svc.md) lists the units and their state.
- [`unit-up`](unit-up.md), [`unit-stop`](unit-stop.md) for the same from a script without a shell.
- [Boot and init](../boot.md).
