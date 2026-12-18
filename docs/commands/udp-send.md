# udp-send

Send one datagram from a UDP socket.

```sig
udp-send [socket: handle udp, addr: string, port: int, data: string | bytes]
    -> ok int | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`udp-send` sends the data as one datagram and answers at once. Nothing
says whether it arrived: that is UDP.

A datagram holds at most 1452 bytes. More fails the line.

## Arguments

| Argument | |
|---|---|
| `socket` | The `udp` handle to send from. |
| `addr` | Where to: an address, or a name, which is resolved and its first address used. |
| `port` | The port there, 1 to 65535. |
| `data` | A string or bytes, sent as they are. |

## Answers

`ok` with the number of bytes sent.

`err denied` when this program's view does not allow that
destination. `err bad` when the network service no longer knows the
socket. For a name, the words of [`resolve`](resolve.md): `err
nxdomain`, `err timeout`, `err no_resolver`.

The other words are the network protocol's and are not expected from
`udp-send`.

## Examples

```msh
let e = (udp-bind 0)?
(udp-send $e ::1 5353 "ping")?
(udp-send $e 10.0.2.15 5353 (to-bytes "four"))?
let back = (udp-recv $e)?
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

A view given with an allowlist (`allow` and `port` on the give) sends
to that one destination and nothing else.

## See also

- [`udp-bind`](udp-bind.md), [`udp-recv`](udp-recv.md).
- [`send`](send.md) for a connection.
- [Networking](../networking.md#datagrams).
