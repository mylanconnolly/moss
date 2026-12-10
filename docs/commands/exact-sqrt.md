# exact-sqrt

The square root of an exact number, exactly.

```sig
exact-sqrt [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact-sqrt` answers the square root. A square root of a fraction is
kept as a fraction times the root of a whole number with its square
factors taken out (`√8` is `2√2`), so a product of roots that is a
fraction comes out as one. The root of a negative number is refused:
there are no complex numbers. Every digit it shows is a digit of the answer; see [Exact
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
> exact-sqrt 2
1.414213562373095048801688724209698078569…
> (exact-sqrt 2) * (exact-sqrt 8)
4
> exact-sqrt "9/4"
1.5
> (exact-write (exact-sqrt 8)).exact
2√2
> exact-sqrt -1
error: exact-sqrt: the answer is not a real number
```

## Needs

Nothing.

## See also

- [`exact-pow`](exact-pow.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
