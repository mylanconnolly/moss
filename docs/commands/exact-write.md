# exact-write

Write an exact number in decimal, to as many figures as asked.

```sig
exact-write [value?: exact | int | string | float, figures?: int] (input?: exact | int | string | float)
    -> { text: string, whole: bool, fraction: string, approx: bool, exact: string }
```

`exact-write` writes an exact number the way [`calc`](calc.md) writes
an answer, and answers the same record. `str` writes one to 40
figures; this takes the number of figures, and says more about what
was written: whether it is all of the value, the fraction, and a short
exact form. Every digit written is a digit of the value: one that ends
is written whole, one that repeats has its repeating part in brackets
(when the repeat fits in the figures), and one cut short ends in `…`
and is never rounded. [Exact arithmetic](../arithmetic.md) says how
to read each.

## Arguments

| Argument | |
|---|---|
| `value` | An exact number, an int, or text in the calculator's syntax, when it is not taken from the pipe. A float is refused. |
| `figures` | Optional. The most significant digits to write, 4 to 2000. 40 if left out. With a value from the pipe, the one argument is this. |
| input | The value, from the pipe. |

## Answers

A record:

| Field | |
|---|---|
| `text` | The value in decimal. |
| `whole` | `true` when `text` is all of the value; `false` when it was cut, or is `approx`. |
| `fraction` | The value as `n/d` in lowest terms, when it is a fraction that is not a whole number and the two are short; else empty. |
| `approx` | `true` when `text` is not the value's digits but the shortest decimal it could not be told apart from, written `≈ 1`. |
| `exact` | A short exact form when the value is not a fraction but a fraction times `π`, a square root, a power of `e` or a logarithm: `2√2`, `3π/4`; else empty. |

## Examples

```msh
> exact-write "2/3" 8 | to-data
{text: "0.(6)", whole: true, fraction: "2/3", approx: false, exact: ""}
> (exact-write (exact "e") 60).text
2.71828182845904523536028747135266249775724709369995957496696…
> (exact-write (exact-sqrt 8)).exact
2√2
> (exact-write "10^30 / 7" 12).text
1.42857142857…e+29
> exact-write "sin(1)^2 + cos(1)^2" | to-data
{text: "≈ 1", whole: false, fraction: "", approx: true, exact: ""}
> "1/3" | exact-write 6 | get text
0.(3)
```

## Needs

Nothing.

## See also

- [`exact`](exact.md)
- [`calc`](calc.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
