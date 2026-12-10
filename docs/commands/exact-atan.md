# exact-atan

The angle whose tangent is an exact number, in radians.

```sig
exact-atan [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-atan` answers the arctangent, between -π/2 and π/2: of ±1,
±√3 and ±√3/3 an exact multiple of π. Every digit it shows is a digit of the answer; see [Exact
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
> (exact-atan 1) * 4
3.141592653589793238462643383279502884197…
> exact-atan 1 | to-data
(exact "(1/4)*pi")
```

## Needs

Nothing.

## See also

- [`exact-tan`](exact-tan.md)
- [`exact-asin`](exact-asin.md)
- [`exact-acos`](exact-acos.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
