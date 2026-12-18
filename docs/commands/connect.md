# connect

Open a TCP connection to a host and port.

```sig
connect [host: string, port: int]
    -> ok handle socket | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`connect` waits until the connection stands and answers a `socket`
handle that `send`, `recv`, `status` and `close` take.

The host is an address, IPv4 or IPv6, or a name. A name is resolved by
the network service, and each of its addresses is tried in turn: every
address but the last is given 1.5 seconds, the last as long as the
network stack keeps trying.

## Arguments

| Argument | |
|---|---|
| `host` | An address (`10.0.2.100`, `::1`) or a name to resolve. |
| `port` | The port, 1 to 65535. Anything else fails the line. |

## Answers

`ok` with the socket.

`err refused` when no interface has a route to the address, or the
connection did not come up: the peer turned it down or never answered.
`err denied` when this program's view does not allow that destination.
`err no_space` when the network service has no free socket.

For a name, the words of [`resolve`](resolve.md) as well: `err
nxdomain`, `err timeout`, `err no_resolver`, `err bad`.

`would_block` and `closed` are the network protocol's and are not
expected from `connect`. `error` stands for a code the shell does not
know.

## Examples

```msh
let s = (connect 10.0.2.100 9000)?
send $s "moss script tcp"
let got = (from-bytes (recv $s)?)?
close $s
match (connect www.moss.test 8084) { ok $c => (close $c); err $e => (echo "no: ${e}") }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

A view given with an allowlist (`allow` and `port` on the give) reaches
that one destination and nothing else, and may not listen.

## See also

- [`send`](send.md), [`recv`](recv.md), [`close`](close.md) for what to do with the socket.
- [`tls-connect`](tls-connect.md) for the same over TLS, [`fetch`](fetch.md) for HTTP.
- [`resolve`](resolve.md) for the addresses alone.
- [Networking](../networking.md#sockets-as-values-the-language-surface).
