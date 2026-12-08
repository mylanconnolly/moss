# http-read

Read one HTTP request from a connection.

```sig
http-read [socket?: handle socket | handle tls] (input?: handle socket | handle tls)
    -> ok { method: string, path: string, query: string | nothing, headers: record, body: string | bytes } | err string
```

`http-read` waits for a request on a connection that was accepted,
reads it whole, and answers it as a record. It is what
[`http-serve`](http-serve.md) does for each request, for a server that
wants to do the loop itself.

Once a request has begun, each wait for the rest of it is at most 10
seconds. The head may be at most 16 KB and the body 256 KB. Bytes
that arrived after the request are kept for the next `http-read` on
the same connection.

## Arguments

| Argument | |
|---|---|
| `socket` | The connection: a `socket` or a `tls` handle. Optional when one comes in from a pipe. |
| input | The connection, in place of the argument. |

## Answers

`ok` with a record:

- `method`, such as `GET`.
- `path`, without the query.
- `query`, what followed the `?`, or nothing when there was none.
- `headers`, a record, the names in lower case.
- `body`: a string when it is valid UTF-8, bytes when it is not, `""`
  when there was none.

`err "closed"` when the peer closed before sending anything. `err
"closed mid-request"` and `err "timed out mid-request"` when it began
and did not finish. `err "bad request"` when it is not HTTP. `err
"request too large"` when it is over the limits. A network word, such
as `bad`, when the connection fails otherwise.

## Examples

```msh
let l = (listen 8081)?
let a = (accept-connection $l)?
let req = (http-read $a)?
echo ($req.method + " " + $req.path)
(http-write $a { status: 201, body: { made: true } })?
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`http-write`](http-write.md) to answer the request.
- [`http-serve`](http-serve.md) for the whole loop.
- [`listen`](listen.md), [`tls-listen`](tls-listen.md).
- [Networking](../networking.md#http-handlers-are-functions).
