# dial

Start a service unit through init and get a handle to call it.

```sig
dial [node_or_name: string | int, name?: string]
    -> ok handle service | err string
```

With one argument, `dial` asks this program's init for the unit of that
name. Init starts it if it is not up, or starts it again if it was
stopped, and hands back a channel, which `dial` answers as a `service`
handle. The service is init's: init supervises it, and it outlives the
caller.

With two arguments, a node number and a name, the request goes through
the fabric to that node's init, which starts the unit there.

The handle is used with [`call`](call.md). That works when the unit
speaks the worker protocol, as a script served by `mshrun` does (`arg:
3` in its unit file). A program holds at most four service handles at a
time.

## Arguments

| Argument | |
|---|---|
| `node_or_name` | With one argument: the unit's name, at most 16 bytes. With two: the number of the node whose init is asked. |
| `name` | The unit's name on that node, at most 16 bytes. Left out, the first argument is the name and the unit is this program's own init's. |

## Answers

`ok` with a `service` handle.

For a unit of this program's init: `err refused` when init has no unit
of that name or could not start it, `err init did not answer` when init
cannot be reached.

For a unit on a node: `err no_peer` when the node is not a reachable
member of the fabric or its init refused, `err disconnected` when the
link drops, `err timeout` when there is no answer in about five seconds,
`err no_space` when the fabric cannot make the channel, `err the fabric
did not answer` when the fabric service is gone.

`err too many services` when four handles are already open.

A name over 16 bytes, the one-argument form in a program without init's
channel, and the two-argument form in a program without the fabric are
errors that stop the line.

## Examples

```msh
let s = (dial doubler)?
(7 | call $s)?
let far = (dial 2 "browse")?
(call $far { path: "" })?
```

## Needs

Init's channel for the one-argument form, which a unit is given with
`{ tag: init, self: true }`: the shells have it. The init reached is the
program's own, so a session's program dials the session's units.

The fabric's channel for the two-argument form.

## See also

- [`call`](call.md) uses the handle; [`close`](close.md) and [`status`](status.md) work on it.
- [`launch`](launch.md) starts a unit without keeping a handle.
- [`lookup`](lookup.md) for a worker another program published.
- [Unit files](../boot.md#unit-files) in the boot guide.
