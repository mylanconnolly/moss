# exact-asin

The angle whose sine is an exact number, in radians.

```sig
exact-asin [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-asin` answers the arcsine, from -π/2 to π/2. Of 0, ±1/2,
±√2/2, ±√3/2 and ±1 it is an exact multiple of π. Past ±1 it is
refused. Every digit it shows is a digit of the answer; see [Exact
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
> (exact-asin "1/2") == (exact "pi/6")
true
> exact-asin "1/2"
0.5235987755982988730771072305465838140328…
> exact-asin 2
error: exact-asin: the answer is not a real number
```

## Needs

Nothing.

## See also

- [`exact-sin`](exact-sin.md)
- [`exact-acos`](exact-acos.md)
- [`exact-atan`](exact-atan.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
