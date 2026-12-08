# notify

Ring a signal that a node has published.

```sig
notify [node: int, name: string, bits?: int]
    -> ok any | err string
```

`notify` asks the fabric to ring the signal that a node published under
a name. The script waiting on it there wakes with the bits given.
`notify` does not wait for that: it returns once the fabric has sent the
ring.

For a signal on another node the answer is `ok` as soon as the ring is
sent, whether or not that node has such a name. For this node's own
number the name is checked.

## Arguments

| Argument | |
|---|---|
| `node` | The number of the node that published the signal. |
| `name` | The name it was published under, 1 to 16 bytes. |
| `bits` | The int the waiter is woken with, up to 48 bits. Left out, 1. |

## Answers

`ok` with nothing once the ring is sent.

`err no_peer` when the node is not a reachable member of the fabric, or,
on this node, when nothing is published under the name. `err
disconnected` when the ring could not be sent. `err the fabric did not
answer` when the fabric service is gone.

With no fabric, or a name of the wrong length, `notify` is an error that
stops the line.

## Examples

```msh
notify 1 "evt"
notify 1 "evt" 5
match (notify 2 "ready") { ok _ => "sent"; err $why => $why }
```

## Needs

The fabric's channel, which a unit is given with
`{ tag: fabric, unit: fabsvc }`. The system's shell has it; a session's
shell does not.

## See also

- [`signal`](signal.md), [`publish`](publish.md) and [`wait`](wait.md) are the waiting side.
- [`nodes`](nodes.md) for the node numbers.
