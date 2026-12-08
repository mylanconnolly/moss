# call

Send a value to a worker or service and wait for the answer.

```sig
call [worker: handle worker | handle service, input?: any] (input?: any)
    -> ok any | err string
```

The value goes to the worker, its handler runs with `$in` set to it, and
what the handler returns comes back. `call` waits for the answer. The
value is piped in or given as the second argument; a piped value wins.
With neither, nothing is sent.

Only data crosses: a function or a handle cannot be sent, and the value
written out as text must fit in 32 KB. The one exception is a connected
socket piped to a worker. The socket is handed over, the handler runs
with `$in` as the socket, and the caller's own handle to it is closed.

A `service` handle, from [`lookup`](lookup.md) or [`dial`](dial.md), is
called the same way. A worker that was published cannot be called
directly, and a worker that was dispatched must be awaited first.

## Arguments

| Argument | |
|---|---|
| `worker` | A `worker` handle from `spawn`, or a `service` handle from `lookup` or `dial`. |
| `input` | The value to send, when it is given as an argument. Optional. |
| input | The value to send, when it is piped in. Used in place of the argument. |

## Answers

`ok` with the handler's value. A handler that returns nothing gives `ok`
with nothing.

`err` with the handler's own reason when the handler failed: a `?`
inside the handler that meets an `err` ends it, and that reason is this
`err`.

`err the request is larger than the buffer` when the value does not fit.
`err the worker is published; reach it through lookup` and `err the
worker is running; await it first` for a worker that is not free. `err
the worker vanished` or `err the service vanished` when the other side
has died. `err the worker refused` when it would not take the call. `err
cannot attach a buffer to the service` when the first call on a service
cannot set up its buffer.

For a socket: `err the socket could not be handed off`, `err the worker
refused the net view`, `err the worker refused to serve` or `err the
worker is already running`.

A value that is not data, a closed handle, or a first argument that is
not a worker or service is an error that stops the line.

## Examples

```msh
let w = (spawn { (int $in)? * 2 })?
(21 | call $w)?
match ("x" | call $w) { ok $n => $n; err $why => 0 }
let s = (dial doubler)?
(call $s 7)?
```

## Needs

A handle to call. A worker handle comes from `spawn`, which needs a
spawner. A service handle comes from `lookup`, which needs the fabric,
or from `dial`, which needs init's channel.

## See also

- [`spawn`](spawn.md), [`lookup`](lookup.md) and [`dial`](dial.md) for the handles.
- [`dispatch`](dispatch.md) and [`await`](await.md) to send without waiting.
- [Workers](../msh-scripts.md#workers-more-than-one-domain) in the scripts guide.
- [When things fail](../msh-errors.md) for results and `?`.
