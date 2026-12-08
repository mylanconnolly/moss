# spawn

Start a worker: a block running in a domain of its own.

```sig
spawn [handler: function]
    -> ok handle worker | err string
```

`spawn` starts another program, an `mshrun`, with the block as its
handler, and answers a `worker` handle. Each [`call`](call.md) or
[`dispatch`](dispatch.md) on the handle runs the handler there with
`$in` set to what was sent. The same worker answers as many calls as are
made.

Only the block's text crosses. The handler sees `$in` and nothing of the
caller's variables. If the caller has a filesystem view, the worker is
given a fresh view derived from it, so the handler can read and write
the same files.

The worker lives until its handle is closed or dropped, which destroys
its domain at once. A script that ends takes its workers with it. A
program holds at most four workers at a time, and each is started with a
budget of 12 MB of memory. `spawn` waits until the worker has started
and has taken the handler.

## Arguments

| Argument | |
|---|---|
| `handler` | A block or function. Its text is what the worker runs, with `$in` as its input. It can be at most 32 KB of text. |

## Answers

`ok` with a `worker` handle.

`err too_many` when four workers are already held. `err unreadable` when
the worker program could not be loaded from the program store. `err
refused` when the kernel refuses the spawn; a refusal for want of room
is retried for about a second first, because a worker that has just
finished is reclaimed a moment later. `err the handler is too large` for
a block over 32 KB.

The other errs say which step of starting failed: `out of channels`,
`out of shared memory`, `cannot map the buffer`, `the worker did not
start`, `the worker refused the buffer`, `the worker refused the
handler`, `the worker vanished setting the handler`.

In a program with no spawner, and for an argument that is not a block or
function, `spawn` is an error that stops the line.

## Examples

```msh
let w = (spawn { (int $in)? * 2 })?
(21 | call $w)?
let size = (spawn { (stat $in)?.size })?
("data/x.txt" | call $size)?
close $w
```

## Needs

A spawner, which a unit gets with `grant: [log, spawner]`. Every shell
has one (the system's, the serial one, a session's, the Terminal app),
and so does a script started with `run mshrun`. Most desktop apps do
not.

The worker program must be in a program store the caller can read.

## See also

- [`call`](call.md) to use the worker and wait; [`dispatch`](dispatch.md), [`await`](await.md) and [`race`](race.md) to run several at once.
- [`serve`](serve.md) for a worker per network connection.
- [`publish`](publish.md) to offer the worker to other nodes.
- [`close`](close.md) and [`status`](status.md) for the handle.
- [Workers](../msh-scripts.md#workers-more-than-one-domain) in the scripts guide.
