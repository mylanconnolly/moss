# exact

Make an exact number.

```sig
exact [value?: exact | int | string | float] (input?: exact | int | string | float)
    -> exact
```

`exact` makes an exact number: a value that is kept exactly, as a
fraction of two whole numbers of any size or as one times `π`, a
root, a power of `e` or a logarithm, and that the operators `+ - * /
%` and the comparisons work on without rounding. An int is taken as
it is. Text is read in the calculator's syntax, the same as
[`calc`](calc.md) reads: `"0.1"`, `"1/3"`, `"2.5e-3"`, `"sqrt(2)*pi"`,
`"30°"`, and `"pi"` and `"e"` for the constants. An exact number is
answered unchanged.

A float is refused. `0.1` written in a script is a float, the double
nearest a tenth and not a tenth, and by the time `exact` sees it that
is all it is; making it exact would be exact arithmetic on the wrong
number. Write the number as text instead.

## Arguments

| Argument | |
|---|---|
| `value` | An int, text, or an exact number, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

An exact number. The line fails, saying why, for text that is not a
number (with the byte where it stopped making sense), a division by
zero, an answer that is not a real number, or one too large to keep.

## Examples

```msh
> exact "0.1"
0.1
> (exact "0.1") + (exact "0.2") == (exact "0.3")
true
> exact "1/3"
0.(3)
> "2/3" | exact
0.(6)
> exact "√2 × √8"
4
> exact "pi"
3.141592653589793238462643383279502884197…
> exact 2 | type
exact
> exact 0.1
error: exact: a float is not exact (0.1 as a float is not one tenth): write the number as text, exact "0.1", or make the exact number a float with `float`
> exact "2 +"
error: exact: not a number: "2 +" (it stops making sense at byte 3)
```

## Needs

Nothing.

## See also

- [`exact-write`](exact-write.md)
- [`calc`](calc.md)
- [Exact numbers](../msh-values.md#exact-numbers) in msh
- [Exact arithmetic](../arithmetic.md): what the value is and how to read it
