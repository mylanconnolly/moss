# close

Close a socket, a listener or another handle.

```sig
close [handle?: handle] (input?: handle)
    -> nothing
```

`close` ends what the handle stands for and marks the handle closed.
For a socket, a listener or a UDP socket the network service is told,
and the peer of a connection sees it close. For a `tls` connection
the peer is told the session is over first, then the socket under it
is closed. Closing a handle that is already closed does nothing.

A handle that nothing holds any more is closed by the interpreter, so
`close` is for ending something at a chosen moment. It also takes a
worker made by `spawn`.

## Arguments

| Argument | |
|---|---|
| `handle` | The handle to close. Optional when one comes in from a pipe. |
| input | The handle to close, in place of the argument. |

## Answers

Nothing. It is not a result, so there is nothing to check.

Given no handle, or a value that is not a handle, the line fails:
`close: a socket or listener expected`.

## Examples

```msh
let s = (connect 10.0.2.100 9000)?
send $s "moss script tcp"
close $s
let l = (listen 7778)?
$l | close
```

## Needs

For sockets, a network view, since that is where they come from. A
program that holds a handle can close it.

## See also

- [`status`](status.md) says whether a handle is closed.
- [`connect`](connect.md), [`listen`](listen.md), [`udp-bind`](udp-bind.md), [`tls-connect`](tls-connect.md) make the handles.
- [`spawn`](spawn.md) for workers.
