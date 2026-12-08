# now

Tell the milliseconds since the machine started.

```sig
now
    -> int
```

`now` reads the processor's cycle counter and answers in
milliseconds. It is a clock for measuring how long something took. It
says nothing about the date, and it works before the system knows the
time.

## Arguments

None.

## Answers

An `int`. Given an argument, the line stops with `now: takes no
arguments`.

## Examples

```msh
let t0 = (now)
sleep 500
(now) - $t0
```

## Needs

Nothing. Every shell and script has it.

## See also

- [`date`](date.md) for the wall clock.
- [`sleep`](sleep.md) to wait.
