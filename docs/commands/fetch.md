# fetch

Make an HTTP or HTTPS request and answer the response.

```sig
fetch [url: string, options?: record]
    -> ok { status: int, headers: record, body: string | bytes | nothing, url: string, redirects: int } | err string
```

`fetch` connects to the URL's host, sends the request, and waits for
the whole response. An `https` URL goes over TLS, with the server's
certificate checked as [`tls-connect`](tls-connect.md) checks it.
Redirects are followed, up to ten. A body sent as gzip or deflate is
decoded.

The body is held in memory and may be at most 256 KB. A larger one is
an `err`, unless `to` streams it into a file or `max` raises the cap.
Each wait on the server is at most 10 seconds unless `timeout` says
otherwise.

A status of 400 or more is still `ok`: the server answered. Up to
four connections are kept open for the next request to the same host
and port.

## Arguments

| Argument | |
|---|---|
| `url` | An `http://` or `https://` URL. Anything else fails the line. |
| `options` | Optional. A record of the keys below. |

The keys of `options`:

| Key | |
|---|---|
| `method` | The method as a string. Left out, `GET`. |
| `headers` | A record of header names and string values to send. |
| `body` | The request's body. A string or bytes are sent as they are. Any other data is sent as JSON, with `Content-Type: application/json`. |
| `to` | A path. The response's body is written into that file as it arrives and is not held in memory, so its size is not capped. The file is emptied first. |
| `discard` | `true` reads the body, counts it and drops it. Not together with `to`. |
| `max` | The most bytes of body to accept. Left out, 262144 in memory, and no limit with `to` or `discard`. |
| `timeout` | How long to wait on the server each time, in milliseconds. Left out, 10000. |
| `follow` | How many redirects to follow, up to 50, or `false` for none. Left out, 10. |
| `decode` | `false` leaves a gzip or deflate body as it came. |
| `host` | For `https`, the name the certificate must carry, when it is not the URL's host. |
| `keep` | `false` closes the connection after the response. |

## Answers

`ok` with a record:

- `status`, the status code.
- `headers`, a record, the names in lower case.
- `body`: a string when it is valid UTF-8, bytes when it is not, and
  nothing when it went to a file or was discarded.
- `url`, where the redirects ended.
- `redirects`, how many were followed.
- `bytes`, the body's length, present with `to` and `discard` only.

A redirect is a 301, 302, 303, 307 or 308 with a `Location`. After a
303, and after a 301 or 302 to a request that was not a `GET`, the
next request is a `GET` with no body. A redirect to another origin
drops the `authorization` and `cookie` headers.

`err` with a word or a sentence:

- The words of [`connect`](connect.md) and
  [`tls-connect`](tls-connect.md) when the connection fails:
  `refused`, `nxdomain`, `untrusted`, `host_mismatch` and the rest.
- `response too large`, with advice, when the body is over the cap.
- `timed out waiting for the response`, `timed out mid-body`.
- `closed before the response was complete`, `closed mid-body`.
- `bad response`, `bad chunked body`, `response head too large`.
- `too many redirects`, `a redirect to a bad location`, `a redirect to
  a non-http URL`.
- With `to`: a sentence beginning `fetch:` when the file cannot be
  opened, emptied or written.

An option of the wrong type fails the line, as does a compressed body
that is corrupt or decodes to more than the cap.

## Examples

```msh
let r = (fetch http://www.moss.test:8080/)?
if $r.status != 200 { (err "GET failed: ${r.status}")? }
(fetch http://www.moss.test:8080/big { to: state/webdrill/big.bin })?
let h = (fetch http://www.moss.test:8080/about.html { method: "HEAD" })?
match (fetch https://10.0.2.2:31910/) { ok $t => $t.status; err $e => (echo "refused: ${e}") }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

A view given with an allowlist (`allow` and `port` on the give) reaches
that one destination and nothing else, and may not listen.

For `https`, a filesystem view with the trust roots in it. For `to`,
a filesystem view that may write the path.

## See also

- [`from-json`](from-json.md) and [`html-parse`](html-parse.md) for what to do with a body.
- [`connect`](connect.md) and [`tls-connect`](tls-connect.md) for the connection alone.
- [`http-serve`](http-serve.md) for the other side.
- [Networking](../networking.md#http-handlers-are-functions) and [the web](../web.md).
