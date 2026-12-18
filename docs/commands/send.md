# send

Send text or bytes on a connection.

```sig
send [socket: handle socket | handle tls, data: string | bytes]
    -> ok int | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`send` hands the data to the connection and waits until all of it has
been taken. Data larger than the network service's buffer goes in
pieces of up to 32768 bytes, each waiting for room.

It does not wait for the peer to read it.

## Arguments

| Argument | |
|---|---|
| `socket` | The connection: a `socket` or a `tls` handle. |
| `data` | A string or bytes, sent as they are. |

## Answers

`ok` with the number of bytes sent, which is all of them.

`err closed` when the connection no longer stands, or this side has
closed it. `err bad` when the network service no longer knows the
socket.

On a `tls` connection the word may be one of TLS's, such as
`transport` or `protocol`.

A handle that was closed here, or data that is neither a string nor
bytes, fails the line.

## Examples

```msh
let s = (connect 10.0.2.100 9000)?
send $s "moss script tcp"
(send $s (to-bytes "four"))?
let tc = (tls-connect tls.moss.test 31910)?
send $tc "GET / HTTP/1.0\r\n\r\n"
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`recv`](recv.md) for the other direction.
- [`to-bytes`](to-bytes.md) to make bytes of text.
- [`http-write`](http-write.md) to send an HTTP response.
- [`udp-send`](udp-send.md) for datagrams.
