# serve

Accept connections and give each to a fresh worker.

```sig
serve [listener: handle listener, handler: function, count?: int]
    -> ok int | err string
```

`serve` accepts connections on a listener. For each one it starts a new
worker running the handler and hands it the connection: the handler runs
with `$in` as the socket. Up to four connections are served at once.
When all four workers are busy, `serve` waits for one to finish,
destroys it and takes the next connection. What a handler returns is
discarded.

With a count, `serve` returns after that many connections have been
handed to workers and all of them have finished. Without one it goes on
until accepting fails. A connection that cannot be handed to its worker
is dropped and not counted, and serving goes on.

The four worker slots are the ones [`spawn`](spawn.md) uses. Workers the
script already holds leave fewer for `serve`.

## Arguments

| Argument | |
|---|---|
| `listener` | A `listener` handle, from `listen`. |
| `handler` | A block or function, run once per connection in a worker of its own, with `$in` as the connected socket. |
| `count` | How many connections to serve before returning: a positive int. Left out, `serve` does not return while accepting works. |

## Answers

`ok` with the number of connections served.

`err` with the listener's reason when accepting fails. `err unreadable`
when the worker program could not be loaded. `err serve: no worker slots
are free` when every slot is held by a worker that is not one of
`serve`'s own. A worker that cannot be started ends `serve` with
`spawn`'s `err`.

In a program with no spawner, and for a closed listener, a handler that
is not a block, or a count below 1, `serve` is an error that stops the
line.

## Examples

```msh
let l = (listen 8094)?
let n = (serve $l { let m = (from-bytes (recv $in)?)?; (send $in $m)?; "ok" } 5)?
echo ("served " + (str $n))
```

## Needs

A spawner, to start the workers, and a network view, to have a listener.
A shell that was given the network has both.

## See also

- [`listen`](listen.md) makes the listener; [`recv`](recv.md) and [`send`](send.md) are what a handler does with the socket.
- [`spawn`](spawn.md) and [`dispatch`](dispatch.md) to build the same thing by hand.
- [Workers](../msh-scripts.md#workers-more-than-one-domain) in the scripts guide.
