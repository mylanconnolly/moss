# listen

Listen for TCP connections on a port.

```sig
listen [port: int]
    -> ok handle listener | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`listen` opens the port and answers at once with a `listener` handle.
It does not wait for anyone. Connections that arrive queue at the
listener until they are taken: one at a time with `accept-connection $l`, or by
[`serve`](serve.md) or [`http-serve`](http-serve.md), which loop.

The listener takes connections of both families, IPv4 and IPv6. It
stays open until it is closed or nothing holds it.

## Arguments

| Argument | |
|---|---|
| `port` | The port to listen on, 1 to 65535. Anything else fails the line. |

## Answers

`ok` with the listener.

`err denied` when this program's view has an allowlist: such a view
may not listen. `err no_space` when the network service has no free
socket.

The other words are the network protocol's and are not expected from
`listen`.

## Examples

```msh
let l = (listen 7778)?
let c = (connect ::1 7778)?
let a = (accept-connection $l)?
send $c "over loopback"
close $l
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

The view must be one without an allowlist.

## See also

- [`http-serve`](http-serve.md) and [`serve`](serve.md) to answer what arrives.
- [`tls-listen`](tls-listen.md) for a listener that speaks TLS.
- [`status`](status.md), [`close`](close.md).
- [Networking](../networking.md#sockets-as-values-the-language-surface).
