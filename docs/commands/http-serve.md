# http-serve

Serve HTTP on a listener, answering with a function.

```sig
http-serve [listener: handle listener | handle tls-listener, handler: function, count?: int]
    -> ok int | err string
```

`http-serve` takes connections from the listener, reads each request,
calls the handler with it, and writes what the handler returns as the
response. It goes on until it has answered `count` requests, or for
good when no count is given. On a `tls-listener` it serves HTTPS.

A request is given back when it has been answered: its record, the
bytes that were read and the reply are let go before the next is
taken. So a server costs what one request costs, however many it
answers, and can run for as long as the system does. What a handler
wants to remember from one request to the next it must put somewhere
that lasts: a file, or another program.

It is one loop in one program: requests are answered one at a time,
in turn across up to eight open connections. A connection is kept for
more requests as HTTP/1.1 allows, and closed after 3 seconds with
none. For handlers that must run at the same time, see
[`serve`](serve.md).

What the handler returns decides the response:

- A record with any of `status`, `headers`, `body`, `close` is taken
  as written. `close: true` ends the connection after it.
- A string is a 200 with `text/plain`. Bytes are a 200 with
  `application/octet-stream`.
- A list, record, table, bool or int is a 200 with the value as JSON.
- A `body` of `{ file: PATH }` sends that file from the program's
  filesystem view without holding it in memory, typed by its name. A
  file that is not there is a 404.
- An `ok` result is its value. An `err` result, or a handler that
  fails, is a 500 with the message. The server goes on.

A request that cannot be read is answered 400. A `HEAD` request gets
the head alone.

## Arguments

| Argument | |
|---|---|
| `listener` | A `listener` from `listen` or a `tls-listener` from `tls-listen`. |
| `handler` | A function of one argument, the request record [`http-read`](http-read.md) answers. |
| `count` | Optional. Stop after this many requests, 1 or more. Left out, serve until the program ends. |

## Answers

`ok` with the number of requests answered, when `count` was reached.

`err` with a network word when taking a connection from a plain
listener fails.

A response that cannot be written, such as a status outside 100 to
599, a header that is not a string or a body that is a float, fails
the line and ends the server.

## Examples

```msh
def handler [req] {
  match $req.path {
    "/hello" => "hello from moss"
    "/json" => [{ n: 1 }, { n: 2 }]
    "/echo" => { status: 200, headers: { x-method: $req.method }, body: $req.body }
    "/page" => { status: 200, body: { file: "index.html" } }
    _ => { status: 404, body: "no such page" }
  }
}
let srv = (listen 8080)?
let n = (http-serve $srv $handler 7)?
let tsrv = (tls-listen 8443)?
(http-serve $tsrv $handler)?
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

The view must be one without an allowlist, since the listener needs
one. For file bodies, a filesystem view.

## See also

- [`listen`](listen.md) and [`tls-listen`](tls-listen.md) make the listener.
- [`http-read`](http-read.md) and [`http-write`](http-write.md) are the two halves, for a loop of your own.
- [`serve`](serve.md) hands each connection to a worker.
- [`fetch`](fetch.md) is the client.
- [Networking](../networking.md#http-handlers-are-functions).
