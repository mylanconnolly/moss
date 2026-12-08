# burn

Keep processor cores busy for a number of seconds.

```sig
burn [seconds: int, cores: int]
    -> int
```

`burn` spins this program's thread, and one more thread for each
further core asked for, until the time is up. It does no work. It is
for watching what the machine does under load: its clock, its fan,
its power.

The command waits the whole time and answers only when every thread
has stopped. One `burn` runs at a time in a program.

## Arguments

| Argument | |
|---|---|
| `seconds` | How long to spin, from 1 to 3600. |
| `cores` | How many threads to spin, from 1 to 8. |

## Answers

An `int`: how many threads ran. It is less than `cores` when a thread
could not be started.

A number outside either range stops the line with `burn: 1 to 3600
seconds expected` or `burn: 1 to 8 cores expected`. So does a `burn`
started while the threads of the last one are still running: `burn:
the last one has not finished`.

## Examples

```msh
burn 10 4
let ran = (burn 60 2)
sensors temp
(cpu)? | get measured_mhz
```

## Needs

Nothing. Every shell and script has it. It spends only the program's
own processor time.

## See also

- [`cpu`](cpu.md) for the clock and whether it was throttled.
- [`sensors`](sensors.md) for the temperature and the fan.
