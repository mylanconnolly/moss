# lookup

Get a handle to a service a node has published.

```sig
lookup [node: int, name: string]
    -> ok handle service | err string
```

`lookup` asks the fabric for the service that a node published under a
name, and answers a `service` handle. [`call`](call.md) on the handle
sends a value to the worker behind it and waits for the answer, across
the network if the node is another machine. The node may be this one.

A program holds at most four service handles at a time. Close one with
`close` when it is done with.

## Arguments

| Argument | |
|---|---|
| `node` | The number of the node that published the service. |
| `name` | The name it was published under, 1 to 16 bytes. |

## Answers

`ok` with a `service` handle.

`err no_peer` when the node is not a reachable member of the fabric, or
has nothing under that name. `err disconnected` when the link to the
node drops. `err timeout` when the node has not answered in about five
seconds. `err no_space` when the fabric cannot make the channel.

`err too many services` when four handles are already open. `err the
fabric did not answer` when the fabric service is gone.

With no fabric, or a name of the wrong length, `lookup` is an error that
stops the line.

## Examples

```msh
let s = (lookup 1 calcsvc)?
(21 | call $s)?
match (lookup 2 calcsvc) { ok $s => (5 | call $s); err $why => (err $why) }
```

## Needs

The fabric's channel, which a unit is given with
`{ tag: fabric, unit: fabsvc }`. The system's shell has it; a session's
shell does not.

## See also

- [`publish`](publish.md) is the other side.
- [`call`](call.md) uses the handle; [`close`](close.md) and [`status`](status.md) work on it.
- [`dial`](dial.md) for a service unit, started by init, in place of a published worker.
- [Published services](../fabric.md#published-services) in the fabric guide.
