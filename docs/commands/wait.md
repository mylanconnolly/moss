# wait

Block until a signal is rung.

```sig
wait [signal?: handle signal] (input?: handle signal)
    -> int
```

`wait` blocks the script until the signal is rung, and answers the bits
it was rung with. There is no time limit: a signal nobody rings is
waited on for ever.

## Arguments

| Argument | |
|---|---|
| `signal` | A `signal` handle, from `signal`. May be piped in instead. |
| input | The signal, when it is piped in. Used in place of the argument. |

## Answers

An int: the bits the ring carried. [`notify`](notify.md) sends 1 unless
told otherwise.

A value that is not a signal, a signal that is closed, or a wait the
kernel refuses is an error that stops the line.

## Examples

```msh
let s = (signal)?
(publish "evt" $s)?
let bits = (wait $s)
if $bits == 5 { echo "the peer is ready" }
```

## Needs

A signal handle, from `signal`.

## See also

- [`signal`](signal.md) makes the handle.
- [`publish`](publish.md) and [`notify`](notify.md) are how another program rings it.
- [`await`](await.md) is the same idea for a worker's answer.
