# svc

List the units init knows, as a table.

```sig
svc
    -> [{ name: string, state: up | down, restarts: int, max: int }]
```

`svc` asks init for every unit it knows and answers them as a table.
A unit is a program init was told about in a unit file: a service, a
driver, an app.

## Arguments

None.

## Answers

A table, one row for each unit:

- `name`: the unit's name. It is what `start` and `stop` take.
- `state`: `up` or `down`. A unit whose domain has died is `down`.
- `restarts`: how many times init has restarted it.
- `max`: how many restarts init allows it.

It is a plain value, not a result. The line fails if init does not
answer.

## Examples

```msh
svc
svc | where state == down
svc | where restarts > 0 | sort-by restarts --desc
svc | where name == net | get state
```

## Needs

Init's front channel, which every shell is given. The system's shell
sees the system's units. A session's shell sees the units of that
session's own init.

## See also

- [`start`](start.md), [`stop`](stop.md).
- [`ps`](ps.md) for the same programs seen as domains.
- [`unit-rows`](unit-rows.md) for the list from a script without a shell.
- [Boot and init](../boot.md).
