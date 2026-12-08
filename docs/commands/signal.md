# signal

Make a signal: something a script can wait on.

```sig
signal
    -> ok handle signal | err string
```

`signal` makes a kernel notification and answers a `signal` handle for
it. [`wait`](wait.md) blocks on the handle until the signal is rung.
[`publish`](publish.md) gives it a name on the fabric, so that a program
on any node can ring it with [`notify`](notify.md).

A program holds at most eight signals at a time. A signal is released
when its handle is dropped.

## Arguments

None.

## Answers

`ok` with a `signal` handle.

`err too many signals` when eight are already held. `err the kernel gave
no notification` when the kernel refuses to make one.

## Examples

```msh
let s = (signal)?
(publish "evt" $s)?
let bits = (wait $s)
echo ("woke bits=" + (str $bits))
```

## Needs

Nothing to make one. Giving it a name with `publish` needs the fabric's
channel.

## See also

- [`wait`](wait.md) blocks on it.
- [`publish`](publish.md) and [`notify`](notify.md) to ring it by name.
