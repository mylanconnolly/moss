# accept-connection

Take the next connection that arrived at a listener.

```sig
accept-connection [listener?: handle listener] (input?: handle listener)
    -> ok handle socket | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

A listener holds the connections that have arrived on its port until
they are taken. `accept-connection` takes the oldest and answers a
handle for it. When none has arrived it waits, for as long as it
takes: a server waiting for a client that never comes does not return.

On a listener made by `tls-listen` it also makes the TLS handshake,
and what it answers is a `tls` connection, which `send`, `recv` and
`close` treat as they treat a socket.

The connection is closed when the last value naming its handle is
gone, or by `close`.

## Arguments

| Argument | |
|---|---|
| `listener` | The listener, from `listen` or `tls-listen`, when it is not taken from the pipe. Give one or the other. |
| input | The listener, from the pipe. |

## Answers

`ok` with the connection's handle: a `socket`, or a `tls` connection
for a TLS listener.

`err closed` when the listener was closed. For a TLS listener, `err`
with the reason when the handshake fails. The other words are the
network service's and are not expected here. A listener that is not
one, or a network service that does not answer, fails the line.

## Examples

```msh
let l = (listen 7778)?
let a = (accept-connection $l)?
let said = (recv $a)?
send $a "hello"
close $a
```

## Needs

A network view, which decides the ports the program may listen on. A
user's terminal in a graphical session is not given one; the serial
system shell and scripts whose units ask for one are.

## See also

- [`listen`](listen.md) and [`tls-listen`](tls-listen.md) make the listener.
- [`connect`](connect.md) is the other end.
- [`send`](send.md), [`recv`](recv.md), [`close`](close.md), [`status`](status.md).
- [`serve`](serve.md) and [`http-serve`](http-serve.md) take connections in a loop.
- [Networking](../networking.md)
