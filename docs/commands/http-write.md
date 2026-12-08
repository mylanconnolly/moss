# http-write

Write an HTTP response to a connection.

```sig
http-write [socket: handle socket | handle tls, response: any]
    -> ok nothing | err string
```

`http-write` turns a value into an HTTP response and sends it. It
takes the same values a handler of [`http-serve`](http-serve.md) may
return, and sets `Content-Type` and `Content-Length` by itself.

The response says the connection is kept, unless the value is a
record with `close: true`. Either way `http-write` does not close the
connection: that is [`close`](close.md).

## Arguments

| Argument | |
|---|---|
| `socket` | The connection: a `socket` or a `tls` handle. |
| `response` | What to send. A record with any of `status` (100 to 599; left out, 200), `headers` (a record of strings), `body` and `close` is taken as written. A string is a 200 with `text/plain`, bytes a 200 with `application/octet-stream`, and a list, record, table, bool or int a 200 with the value as JSON. A `body` of `{ file: PATH }` sends that file. |

## Answers

`ok` with nothing, once it is sent.

`err` with a network word when sending fails, such as `closed` when
the peer has gone.

A status out of range, a header that is not a string, or a body that
cannot be sent (a float, a function) fails the line.

## Examples

```msh
let a = (accept-connection $l)?
let req = (http-read $a)?
(http-write $a { status: 201, body: { made: true } })?
(http-write $a "plain text, status 200")?
(http-write $a { status: 404, body: "no such page", close: true })?
close $a
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`http-read`](http-read.md) for the request this answers.
- [`http-serve`](http-serve.md) for the whole loop.
- [`to-json`](to-json.md) for the text a data body becomes.
- [Networking](../networking.md#http-handlers-are-functions).
