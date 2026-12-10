# exact-acos

The angle whose cosine is an exact number, in radians.

```sig
exact-acos [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-acos` answers the arccosine, from 0 to π: an exact multiple
of π where [`exact-asin`](exact-asin.md) has one, refused past ±1. Every digit it shows is a digit of the answer; see [Exact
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
> (exact-acos 0) == (exact "pi/2")
true
> exact-acos -1
3.141592653589793238462643383279502884197…
```

## Needs

Nothing.

## See also

- [`exact-cos`](exact-cos.md)
- [`exact-asin`](exact-asin.md)
- [`exact-atan`](exact-atan.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
