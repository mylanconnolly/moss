# tls-listen

Listen for TLS connections on a port.

```sig
tls-listen [port: int]
    -> ok handle tls-listener | err string
```

`tls-listen` opens the port and answers at once with a `tls-listener`
handle. `accept-connection` on it takes the next connection and makes the TLS
session as the server, answering a `tls` handle.
[`http-serve`](http-serve.md) takes the listener too, for HTTPS.

The server presents the certificate and key its unit was given. With
none, `tls-listen` refuses: it does not listen as something it cannot
prove.

## Arguments

| Argument | |
|---|---|
| `port` | The port to listen on, 1 to 65535. Anything else fails the line. |

## Answers

`ok` with the listener.

`err no_identity` when the program was given no certificate and key.
`err bad_identity` when they could not be read as one. `err denied`
when this program's view has an allowlist. `err no_space` when the
network service has no free socket.

## Examples

```msh
let ts = (tls-listen 8443)?
let tc = (accept-connection $ts)?
let req = (http-read $tc)?
(http-write $tc { status: 200, body: "secure hello from moss" })?
close $tc
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

The view must be one without an allowlist. And the server's identity:
a `cert` give naming the certificate file and a `secret` give naming
its key, in the program's unit.

## See also

- [`http-serve`](http-serve.md) to serve HTTPS on the listener.
- [`listen`](listen.md) for a plain listener.
- [`tls-connect`](tls-connect.md) for the client's side.
- [Networking](../networking.md#tls-the-server).
