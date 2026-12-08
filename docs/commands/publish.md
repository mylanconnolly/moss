# publish

Offer a worker or a signal to the fabric under a name.

```sig
publish [name: string, target: handle worker | handle signal]
    -> ok any | err string
```

A published worker becomes a service. A program on any node of the
fabric reaches it with [`lookup`](lookup.md), giving this node's number
and the name, and uses it with [`call`](call.md). From then on the
worker is reached only that way: a direct `call` or `dispatch` on it
answers an `err`.

A published signal can be rung from any node with [`notify`](notify.md).
The script keeps its handle and goes on waiting on it with
[`wait`](wait.md).

Publishing a name that is already published on this node replaces what
was there.

## Arguments

| Argument | |
|---|---|
| `name` | The name to publish under, 1 to 16 bytes. |
| `target` | A `worker` handle from `spawn`, or a `signal` handle from `signal`. |

## Answers

`ok` with nothing once the fabric has taken it.

`err the worker is already published` for a second publish of the same
worker. `err the worker is running; await it first` for a worker with a
dispatch outstanding. `err no_space` when the fabric has no room for
another published name. `err the fabric did not answer` when the fabric
service is gone.

With no fabric, a name of the wrong length, a closed handle, or a target
that is neither kind, `publish` is an error that stops the line.

## Examples

```msh
let w = (spawn { (int $in)? * 2 })?
(publish calcsvc $w)?
let s = (signal)?
(publish "evt" $s)?
```

## Needs

The fabric's channel, which a unit is given with
`{ tag: fabric, unit: fabsvc }`. The system's shell has it; a session's
shell does not.

## See also

- [`lookup`](lookup.md) and [`call`](call.md) for the other side of a published worker.
- [`notify`](notify.md) and [`wait`](wait.md) for a published signal.
- [`dial`](dial.md) for a service that init starts and keeps, with no worker to hold.
- [Published services](../fabric.md#published-services) in the fabric guide.
