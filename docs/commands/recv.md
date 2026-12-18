# recv

Wait for bytes from a connection.

```sig
recv [socket?: handle socket | handle tls, max?: int] (input?: handle socket | handle tls)
    -> ok bytes | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`recv` waits until the peer has sent something and answers what is
there, as `bytes`. One call answers at most 32768 bytes, and may
answer fewer than the peer sent in one go: a caller that wants a known
amount calls again until it has it.

On a `socket` it waits as long as it takes. On a `tls` connection it
waits 30 seconds, and one call answers at most 4096 bytes.

## Arguments

| Argument | |
|---|---|
| `socket` | The connection: a `socket` or a `tls` handle. Optional when one comes in from a pipe. |
| `max` | The most bytes to answer, up to 32768. Left out, 32768. Not used for a `tls` connection. |
| input | The connection, in place of the argument. |

## Answers

`ok` with the bytes. Use [`from-bytes`](from-bytes.md) to read them as
text.

`err closed` when the peer has closed and nothing is left to read.
`err bad` when the network service no longer knows the socket.

On a `tls` connection, `err timeout` after 30 seconds with nothing,
and the word may be one of TLS's: `bad_record`, `protocol`,
`transport`, `alert`.

A handle that was closed here fails the line.

## Examples

```msh
let s = (connect 10.0.2.100 9000)?
send $s "moss script tcp"
let got = (from-bytes (recv $s)?)?
match (recv $s) { ok $b => ($b | len); err $e => (echo "ended: ${e}") }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`send`](send.md) for the other direction.
- [`recv-lines`](recv-lines.md) for what arrives as lines.
- [`recv-bytes`](recv-bytes.md) for a byte at a time, to match on.
- [`from-bytes`](from-bytes.md) to make text of what arrives.
- [`http-read`](http-read.md) to read a whole HTTP request.
- [`udp-recv`](udp-recv.md) for datagrams.
