# exact-abs

The size of an exact number, without its sign.

```sig
exact-abs [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-abs` answers the value with its sign taken off. Every digit it shows is a digit of the answer; see [Exact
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
> exact-abs -3
3
> exact-abs (exact "-1/3")
0.(3)
> exact-abs (exact "1 - pi")
2.141592653589793238462643383279502884197…
```

## Needs

Nothing.

## See also

- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
