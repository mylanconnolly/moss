# await

Wait for a dispatched worker and take its answer.

```sig
await [worker: handle worker] (input?: handle worker)
    -> ok any | err string
```

`await` blocks until the worker's handler has finished the work
[`dispatch`](dispatch.md) gave it, then answers what the handler
returned. After it the worker is free to be called or dispatched again.

A worker that was never dispatched is answered with an `err` at once;
`await` does not hang on it.

## Arguments

| Argument | |
|---|---|
| `worker` | A `worker` handle that was started with `dispatch`. |
| input | The worker, when it is piped in. Used in place of the argument. |

## Answers

`ok` with the handler's value, or `ok` with nothing if it returned
nothing.

`err` with the handler's own reason when the handler failed.

`err nothing to await: the worker was not started` when no dispatch is
outstanding. `err the worker vanished` when its domain died. `err the
worker refused` when it would not give the answer up.

A closed worker, or a value that is not a worker, is an error that stops
the line.

## Examples

```msh
let w = (spawn { (int $in)? * 2 })?
(21 | dispatch $w)?
(await $w)?
match (await $w) { ok $v => $v; err $why => $why }
```

## Needs

A worker handle, which comes from `spawn` and so from a program that
holds a spawner.

## See also

- [`dispatch`](dispatch.md) starts what `await` collects.
- [`race`](race.md) to learn which worker to await first.
- [Workers](../msh-scripts.md#workers-more-than-one-domain) in the scripts guide.
