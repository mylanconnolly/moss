# exact-cos

The cosine of an exact number of radians.

```sig
exact-cos [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-cos` answers the cosine of an angle in radians. As with
[`exact-sin`](exact-sin.md), a multiple of 30° or 45° gives an exact
answer. Every digit it shows is a digit of the answer; see [Exact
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
> exact-cos (exact "pi/3")
0.5
> exact-cos 0
1
> exact-cos 1
0.5403023058681397174009366074429766037323…
```

## Needs

Nothing.

## See also

- [`exact-sin`](exact-sin.md)
- [`exact-tan`](exact-tan.md)
- [`exact-acos`](exact-acos.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
