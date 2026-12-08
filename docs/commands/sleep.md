# sleep

Wait for a number of milliseconds.

```sig
sleep [ms: int]
    -> nothing
```

`sleep` stops the script for the time given and then goes on. The
kernel counts in ticks of 10 ms, so the time is rounded up to a whole
tick, and `sleep 0` still waits one.

## Arguments

| Argument | |
|---|---|
| `ms` | How long to wait, in milliseconds. |

## Answers

Nothing. A negative number stops the line with `sleep: milliseconds
expected`.

## Examples

```msh
sleep 500
def probe [tries] { match (dial $addr) { ok $c => $c; err $e => if $tries > 0 { sleep 250; probe ($tries - 1) } else { err $e } } }
```

## Needs

Nothing. Every shell and script has it.

## See also

- [`now`](now.md) to measure how long something took.
- [`wait`](wait.md) to wait for a signal instead of for a time.
