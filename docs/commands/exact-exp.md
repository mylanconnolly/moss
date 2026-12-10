# exact-exp

`e` to the power of an exact number.

```sig
exact-exp [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-exp` answers `e` raised to the value. A power of `e` that is
a fraction is kept as one, so powers multiply exactly; a power past
100,000 is refused as too large. Every digit it shows is a digit of the answer; see [Exact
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
> exact-exp 1
2.718281828459045235360287471352662497757…
> exact-exp 0
1
> (exact-exp 2) * (exact-exp 3) == (exact-exp 5)
true
```

## Needs

Nothing.

## See also

- [`exact-ln`](exact-ln.md)
- [`exact-pow`](exact-pow.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
