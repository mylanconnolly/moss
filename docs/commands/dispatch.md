# dispatch

Start a worker on a value without waiting for it.

```sig
dispatch [worker: handle worker, input?: any] (input?: any)
    -> ok any | err string
```

`dispatch` hands the worker its input and returns as soon as the worker
has taken it. The handler runs in the worker's domain while the caller
goes on. [`await`](await.md) collects the answer later;
[`race`](race.md) says which of several finished first.

Two workers dispatched before either is awaited run at the same time.
One worker runs one thing at a time: it cannot be dispatched or called
again until it has been awaited.

The value is piped in or given as the second argument, and a piped value
wins. Only data crosses, and it must fit in 32 KB as text. A connected
socket piped in is handed to the worker, as with [`call`](call.md), and
the caller's handle to it is closed.

## Arguments

| Argument | |
|---|---|
| `worker` | A `worker` handle from `spawn`. A service handle is not accepted. |
| `input` | The value to send, when it is given as an argument. Optional. |
| input | The value to send, when it is piped in. Used in place of the argument. |

## Answers

`ok` with nothing, once the worker has started. The handler's value is
what `await` answers.

`err the worker is already running` when an earlier dispatch has not
been awaited. `err the worker is published; reach it through lookup` for
a published worker. `err the request is larger than the buffer` when the
value does not fit. `err the worker refused the start` or `err the
worker vanished` when the worker would not or could not take it.

For a socket: `err the socket could not be handed off`, `err the worker
refused the net view` or `err the worker refused to serve`.

A value that is not data, a closed worker, or a first argument that is
not a worker is an error that stops the line.

## Examples

```msh
let a = (spawn { (int $in)? * 2 })?
let b = (spawn { (int $in)? * 3 })?
(1 | dispatch $a)?
(2 | dispatch $b)?
(await $a)? + (await $b)?
```

## Needs

A worker handle, which comes from `spawn` and so from a program that
holds a spawner.

## See also

- [`await`](await.md) for the answer; [`race`](race.md) for the first of several.
- [`call`](call.md) does both steps at once.
- [`spawn`](spawn.md) makes the worker.
- [Workers](../msh-scripts.md#workers-more-than-one-domain) in the scripts guide.
