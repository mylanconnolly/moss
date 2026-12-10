# exact-pow

One exact number to the power of another.

```sig
exact-pow [base: exact | int | string | float, power: exact | int | string | float]
    -> exact
```

`exact-pow` answers `base` raised to `power` (msh has no `^`). A whole
power of a fraction is a fraction, exactly; one whose answer would be
past about 120,000 digits is kept as the power and its digits worked
out when they are asked for. A fractional power is exact where there
is an exact answer (`8^(1/3)` is `2`, `2^(1/2)` is `√2`), and an odd
root of a negative number is real (`(-8)^(1/3)` is `-2`); an even one
is refused. Every digit shown is a digit of the answer.

## Arguments

| Argument | |
|---|---|
| `base` | An exact number, an int, or text in the calculator's syntax. |
| `power` | The same. |

A float is refused for either: write it as text.

## Answers

An exact number.

## Examples

```msh
> exact-pow 2 10
1024
> exact-pow (exact "2/3") -3
3.375
> (exact-pow 2 "1/2") == (exact-sqrt 2)
true
> exact-pow -8 "1/3"
-2
> exact-pow 2 (exact "pi")
8.824977827076287623856429604208001581704…
> exact-pow 0 -1
error: exact-pow: division by zero
```

## Needs

Nothing.

## See also

- [`exact-sqrt`](exact-sqrt.md)
- [`exact-exp`](exact-exp.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
