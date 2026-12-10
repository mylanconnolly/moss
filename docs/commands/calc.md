# calc

Work a sum out, exactly.

```sig
calc [expression: string, figures?: int]
    -> ok { text: string, whole: bool, fraction: string } | err { why: syntax | divide_by_zero | not_whole | too_large, at: int }
```

`calc` answers what an arithmetic expression comes to. Every value on
the way is kept as a fraction of two whole numbers of any size, so
nothing is rounded while the sum is worked out:

| Sum | `calc` | A calculator that rounds |
|---|---|---|
| `0.1 + 0.2` | `0.3` | `0.30000000000000004` |
| `1/3*3` | `1` | `0.9999999999999999` |
| `1e20 + 1 - 1e20` | `1` | `0` |
| `4.35 * 100` | `435` | `434.99999999999994` |

The answer is then written in decimal, by long division. Every digit
written is a digit of the true answer:

- one that ends is written whole: `0.125`;
- one that repeats is written with the repeating part in brackets,
  which is also the whole of it: `0.(3)` is a third, `0.1(6)` a
  sixth, `3.(142857)` is 22/7;
- one too long for the figures asked for is cut and ends in `…`. It
  is cut, never rounded: two thirds to 8 figures inside a longer sum
  is `0.66666666…`, not `0.66666667`.

Very large and very small answers are written as `1.2345e+29`.

## The sums it takes

`+`, `-`, `*`, `/`, `^` for a power, brackets, and `%` after a number
for a hundredth of it (`15%` is `0.15`). `×`, `÷` and `−` are read as
`*`, `/` and `-`. Multiplication and division come before addition
and subtraction; a power comes before a minus sign in front of it
(`-2^2` is `-4`) and powers group from the right (`2^3^2` is `2^9`).
Numbers are written `12`, `1.5`, `.5`, `1.5e3`, and may have `_`
between digits. A comma is refused: it is a decimal mark in half the
world and a separator in the other half.

A power must be a whole number, of either sign. There are no roots,
logarithms or trigonometry: their answers are not fractions, and
`calc` does not approximate.

## Arguments

| Argument | |
|---|---|
| `expression` | The sum, as text. |
| `figures` | Optional. The most significant digits to write, 4 to 2000. 40 if left out. |

## Answers

`ok` with a record:

| Field | |
|---|---|
| `text` | The answer in decimal. |
| `whole` | `true` when `text` is all of the answer; `false` when it was cut. |
| `fraction` | The answer as `n/d` in lowest terms, when it is not a whole number and the two are short; else empty. |

`err` with a record `{ why, at }`. `why` is `syntax` (the text is not
a sum; `at` is the character where it stopped making sense),
`divide_by_zero`, `not_whole` (a power that is not a whole number) or
`too_large` (the answer, or a step towards it, is past about 120,000
digits: `9^9^9`).

## Examples

```msh
(calc "0.1 + 0.2")?.text
(calc "22/7" 12)?.text
match (calc $typed) { ok $a => $a.text; err $r => ("not a sum: " + (str $r.why)) }
```

## Needs

Nothing.

## See also

- The **Calculator** application, which is this with keys.
