# udp-recv

Wait for the next datagram on a UDP socket.

```sig
udp-recv [socket?: handle udp] (input?: handle udp)
    -> ok { from: string, port: int, data: bytes } | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`udp-recv` waits, as long as it takes, for a datagram to arrive at the
socket, and answers it with where it came from. Datagrams that came
earlier are answered first.

## Arguments

| Argument | |
|---|---|
| `socket` | The `udp` handle from `udp-bind`. Optional when one comes in from a pipe. |
| input | The socket, in place of the argument. |

## Answers

`ok` with a record:

- `from`, the sender's address as text.
- `port`, the sender's port, which is where a reply goes.
- `data`, the datagram as bytes.

`err bad` when the network service no longer knows the socket. The
other words are not expected from `udp-recv`.

A handle that is not a `udp` socket, or one that was closed here,
fails the line.

## Examples

```msh
let d = (udp-bind 5353)?
let got = (udp-recv $d)?
echo ((from-bytes $got.data)? + " from " + $got.from)
(udp-send $d $got.from $got.port "pong")?
match (udp-recv $d) { ok { from: "::1", port: $p, data: $b } => $p; ok _ => 0; err _ => 0 }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`udp-bind`](udp-bind.md), [`udp-send`](udp-send.md).
- [`from-bytes`](from-bytes.md) to make text of the data.
- [Networking](../networking.md#datagrams).
