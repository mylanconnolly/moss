# exact-ln

The natural logarithm of an exact number.

```sig
exact-ln [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-ln` answers the logarithm to the base `e`. The logarithm of
a fraction is kept as a whole number times the logarithm of a number
that is not a power (`ln 8` is `3·ln(2)`), and of a power of `e` it is
the power. Of zero or a negative number it is refused. Every digit it shows is a digit of the answer; see [Exact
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
> exact-ln (exact-exp 5)
5
> (exact-write (exact-ln 8)).exact
3·ln(2)
> exact-ln 0
error: exact-ln: the answer is not a real number
```

## Needs

Nothing.

## See also

- [`exact-log`](exact-log.md)
- [`exact-exp`](exact-exp.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
