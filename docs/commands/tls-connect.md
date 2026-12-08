# tls-connect

Open a TLS connection to a host and port.

```sig
tls-connect [host: string, port: int, options?: record]
    -> ok handle tls | err string
```

`tls-connect` opens a TCP connection as [`connect`](connect.md) does,
then makes a TLS 1.3 session over it. It answers a `tls` handle that
`send`, `recv`, `status` and `close` take as they take a socket.

The server's certificate is checked against the trust roots in the
program's filesystem (`assets/tls/roots.pem`), for the host's name,
and against the clock. A machine with no clock cannot check a
certificate and does not connect. Each wait on the peer during the
handshake is at most 30 seconds.

A program holds at most four TLS connections at once, counting those
`fetch` keeps for reuse.

## Arguments

| Argument | |
|---|---|
| `host` | An address or a name. It is also the name the certificate must carry, unless the options say otherwise. |
| `port` | The port, 1 to 65535. Anything else fails the line. |
| `options` | Optional. A record with one key: `host`, the name the certificate must carry and the server is told, when it is not the host connected to. |

## Answers

`ok` with the connection.

`err` with one word:

- `untrusted`: the certificate does not lead to a trust root.
- `host_mismatch`: the certificate is for another name.
- `expired`: the certificate is past its time, or not yet in it.
- `no_roots`: the trust roots could not be read.
- `no_clock`: the machine has no time to check against.
- `too_many`: four TLS connections are open already.
- `timeout`, `closed`, `protocol`, `bad_record`, `alert`, `transport`:
  the handshake failed on the wire.
- `no_memory`, `no_entropy`: the program could not set a session up.
- The words of [`connect`](connect.md), such as `refused` and
  `nxdomain`, when the TCP connection fails.

## Examples

```msh
let tc = (tls-connect tls.moss.test 31910)?
send $tc "GET / HTTP/1.0\r\n\r\n"
let page = (from-bytes (recv $tc)?)?
close $tc
match (tls-connect 10.0.2.2 31910 { host: tls.moss.test }) { ok $c => (close $c); err $e => (echo $e) }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

And a filesystem view with the trust roots in it.

## See also

- [`fetch`](fetch.md) for HTTPS without the handle.
- [`tls-listen`](tls-listen.md) for the server's side.
- [`send`](send.md), [`recv`](recv.md), [`close`](close.md).
- [Networking](../networking.md#tls-the-client-and-whom-it-trusts).
