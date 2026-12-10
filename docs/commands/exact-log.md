# exact-log

The logarithm to the base 10 of an exact number.

```sig
exact-log [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-log` answers the logarithm to the base 10, which is a whole
number for a power of ten. Of zero or a negative number it is
refused. (The command `log` writes to the system's log; this is not
it.) Every digit it shows is a digit of the answer; see [Exact
arithmetic](../arithmetic.md) for how to read one.

## Arguments

| Argument | |
|---|---|
| `value` | An exact number, an int, or text in the calculator's syntax (`"1/3"`, `"pi/6"`, `"sqrt(2)"`), when it is not taken from the pipe. Give one or the other. A float is refused: write it as text. |
| input | The same, from the pipe. |

## Answers

An exact number.

## Examples

```msh
> exact-log 1000
3
> exact-log 2
0.3010299956639811952137388947244930267681…
```

## Needs

Nothing.

## See also

- [`exact-ln`](exact-ln.md)
- [`exact-exp`](exact-exp.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
