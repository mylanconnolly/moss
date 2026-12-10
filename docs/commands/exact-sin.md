# exact-sin

The sine of an exact number of radians.

```sig
exact-sin [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-sin` answers the sine of an angle in radians (in text, `30°`
is degrees). At a multiple of 30° or 45° the answer is exact: a
fraction, or a fraction times `√2` or `√3`. Anywhere else it is a
value worked out to the digits asked for. Every digit it shows is a digit of the answer; see [Exact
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
> exact-sin (exact "pi/6")
0.5
> exact-sin "30°"
0.5
> exact-sin "pi"
0
> exact-sin 1
0.8414709848078965066525023216302989996225…
```

## Needs

Nothing.

## See also

- [`exact-cos`](exact-cos.md)
- [`exact-tan`](exact-tan.md)
- [`exact-asin`](exact-asin.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
