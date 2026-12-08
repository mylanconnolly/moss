# race

Wait for the first of several dispatched workers to finish.

```sig
race [workers: list] (input?: list)
    -> ok handle worker | err string
```

`race` blocks until one of the workers in the list has finished its
dispatch, and answers that worker's handle. It does not collect the
value: [`await`](await.md) the handle for that. Awaiting the winner and
racing the rest again collects answers in the order they finish.

Items of the list that are not workers, are closed, or were not
dispatched are passed over. If several workers are already done, the one
earliest in the list is answered.

## Arguments

| Argument | |
|---|---|
| `workers` | A list of `worker` handles. |
| input | The list, when it is piped in. Used in place of the argument. |

## Answers

`ok` with the handle of a worker that has finished.

`err race: none of these workers is running` when no worker in the list
has a dispatch outstanding. `err race: no doorbell`, `err race: the wait
failed` and `err race: no worker became ready` when the waiting itself
fails.

A value that is not a list is an error that stops the line.

## Examples

```msh
let a = (spawn { sleep 200; "slow" })?
let b = (spawn { "fast" })?
(1 | dispatch $a)?
(2 | dispatch $b)?
let first = (race [$a, $b])?
(await $first)?
```

## Needs

Worker handles, which come from `spawn` and so from a program that holds
a spawner.

## See also

- [`dispatch`](dispatch.md) and [`await`](await.md).
- [`spawn`](spawn.md) makes the workers.
- [Workers](../msh-scripts.md#workers-more-than-one-domain) in the scripts guide.
