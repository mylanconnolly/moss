# calc

Work a sum out, exactly.

```sig
calc [expression: string, figures?: int, ans?: exact | int | nothing]
    -> ok { text: string, whole: bool, fraction: string, approx: bool, exact: string, value: any } | err { why: syntax | divide_by_zero | not_real | cannot_tell | too_large | no_answer, at: int }
```

`calc` answers what an arithmetic expression comes to, worked out
exactly: every value on the way is kept as a fraction of two whole
numbers of any size, or as one times `π`, a root, a power of `e` or a
logarithm, so nothing is rounded while the sum is worked out, and the
answer is written in decimal with every digit a digit of the true
answer.

| Sum | `calc` | A calculator that rounds |
|---|---|---|
| `0.1 + 0.2` | `0.3` | `0.30000000000000004` |
| `1/3*3` | `1` | `0.9999999999999999` |
| `1e20 + 1 - 1e20` | `1` | `0` |
| `√2 × √8` | `4` | `4.000000000000001` |

[Exact arithmetic](../arithmetic.md) is the guide to how this works:
what a value is, how to read an answer (`0.(3)` repeats, `…` is cut and
never rounded, `≈` is the one answer whose digits are not promised),
what is refused and why, and the sums it reads (`+ - * / ^`, `%`, `°`,
`π`, `e`, `sqrt`, `sin`, `ln`, ...). This page is the command.

`calc` takes text and answers a record, for a script that has a sum as
text (a Calculator, a form). To calculate with exact values in a
script, keep them as [exact numbers](../msh-values.md#exact-numbers)
(`exact "0.1"`), which the operators work on;
[`exact-write`](exact-write.md) answers the same record as `calc` for
one.

## Arguments

| Argument | |
|---|---|
| `expression` | The sum, as text. |
| `figures` | Optional. The most significant digits to write, 4 to 2000. 40 if left out. |
| `ans` | Optional. What `ans` stands for in the sum: a last answer's `value`, so a calculator goes on from the answer itself and not from the digits it showed (`1/3`, then `ans*3`, is `1`). Left out, or nothing, a sum that says `ans` is refused with `no_answer`. |

## Answers

`ok` with a record:

| Field | |
|---|---|
| `text` | The answer in decimal. |
| `whole` | `true` when `text` is all of the answer; `false` when it was cut, or is `approx`. |
| `fraction` | The answer as `n/d` in lowest terms, when it is a fraction that is not a whole number and the two are short; else empty. |
| `approx` | `true` when `text` is not the answer's digits but the shortest decimal it could not be told apart from, written `≈ 1`. |
| `exact` | The answer in a short exact form when it is not a fraction but a fraction times `π`, a square root, a power of `e` or a logarithm: `2√2`, `3π/4`, `e^3`, `3·ln(2)`; else empty. |
| `value` | The answer itself, as an [exact number](../msh-values.md#exact-numbers): what the next sum's `ans` is given. Nothing for an answer too large to keep (one written in digits only, as `9^9^9` is). |

`err` with a record `{ why, at }`. `why` is one of:

| `why` | |
|---|---|
| `syntax` | The text is not a sum; `at` is the character where it stopped making sense. |
| `divide_by_zero` | `1/0`, or `1/(√2*√2 - 2)`, whose divisor is found to be exactly zero. |
| `not_real` | The answer is not a real number: `√-1`, `ln 0`, `asin 2`, `tan(π/2)`. |
| `cannot_tell` | A step had to know whether a value is zero (to divide by it, or to take its root or logarithm) and the value is too near zero to tell, after a few thousand bits: `1/(sin(1)^2 + cos(1)^2 - 1)`, whose divisor is zero but not seen to be. |
| `no_answer` | The sum says `ans` and no `ans` was given. |
| `too_large` | The answer, or a step towards it, is past 2^40 bits (about 330 billion digits) either way: `9^9^9` is written (`4.28124773175747048036987115930…e+369693099`), `9^9^9^9` is refused. Or an exponent does not fit in 64 bits (`2^(2^70)`), or a number is written with more than about 120,000 digits (`1e999999999`), or it is `e` to a power past 100,000 (`exp(10^9)`), or a function is taken of a value nearer zero than 400,000 bits (`sin(2^(-10^7))`), or a step is so large beside the answer that not one of its digits can be told with the bits `calc` will use (`e^10000 + 1 - e^10000`). |

## Examples

```msh
(calc "0.1 + 0.2")?.text
(calc "22/7" 12)?.text
match (calc $typed) { ok $a => $a.text; err $r => ("not a sum: " + (str $r.why)) }
(calc "sqrt(8)")?.exact
let third = (calc "1/3")?.value
(calc "ans*3" 40 $third)?.text
```

## Needs

Nothing.

## See also

- The **Calculator** application, which is this with keys.
- [Exact arithmetic](../arithmetic.md): how it works and how to read an answer.
- [`exact`](exact.md) and [exact numbers](../msh-values.md#exact-numbers) in msh.
