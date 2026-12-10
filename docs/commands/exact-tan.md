# exact-tan

The tangent of an exact number of radians.

```sig
exact-tan [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-tan` answers the tangent of an angle in radians: exact at a
multiple of 30° or 45°, refused at an odd multiple of a right angle,
where it has no value. Every digit it shows is a digit of the answer; see [Exact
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
> exact-tan (exact "pi/4")
1
> (exact-tan (exact "pi/3")) * (exact-tan (exact "pi/3"))
3
> exact-tan "pi/2"
error: exact-tan: the answer is not a real number
```

## Needs

Nothing.

## See also

- [`exact-sin`](exact-sin.md)
- [`exact-cos`](exact-cos.md)
- [`exact-atan`](exact-atan.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
