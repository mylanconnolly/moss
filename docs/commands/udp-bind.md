# udp-bind

Open a UDP socket on a port.

```sig
udp-bind [port: int]
    -> ok handle udp | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`udp-bind` answers a `udp` handle at once. Datagrams sent to the port
queue at the socket until `udp-recv` takes them, and `udp-send` sends
from it.

Port 0 asks for any port: the network service picks one. That is the
form for a socket that only sends and hears the replies.

## Arguments

| Argument | |
|---|---|
| `port` | The port, 1 to 65535, or 0 for any. Anything else fails the line. |

## Answers

`ok` with the socket.

`err bad` when another socket is bound to that port. `err denied`
when this program's view has an allowlist and the port is not 0. `err
no_space` when the network service has no free UDP socket.

The other words are the network protocol's and are not expected from
`udp-bind`.

## Examples

```msh
let d = (udp-bind 5353)?
let e = (udp-bind 0)?
(udp-send $e ::1 5353 "ping")?
let got = (udp-recv $d)?
close $d
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

A view with an allowlist may bind port 0 only.

## See also

- [`udp-send`](udp-send.md), [`udp-recv`](udp-recv.md).
- [`close`](close.md).
- [Networking](../networking.md#datagrams).
