# calc

Work a sum out, exactly.

```sig
calc [expression: string, figures?: int]
    -> ok { text: string, whole: bool, fraction: string, approx: bool, exact: string } | err { why: syntax | divide_by_zero | not_real | cannot_tell | too_large, at: int }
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

A whole power whose exact answer would run past about 120,000 digits
is not worked out exactly: `(1 + 1/1e9)^1e9` is a fraction of nine
billion digits, `2^(10^7)` a whole number of three million. It is
worked out the way a root is (below), as a pair of binary fractions
either side of it, and written cut: `2.71828182709990432237664…` and
`9.04981730636080030139640266770…e+3010299`. Every digit is still the
value's; what is lost is the whole of it, so such an answer is never
`whole` and never has a `fraction`, though it is one. A power of ten
like this, `10^(10^6)`, is exactly on a digit's edge and comes out
`≈ 1e+1000000`.

## Roots, logarithms and angles

An answer that is not a fraction (`√2`, `π`, `sin 1`) is not worked
out to some digits and then calculated on with those digits, which is
how a calculator comes to say `√2 × √2 = 1.9999999999999998`. `calc`
keeps a fraction times one of a few numbers it knows exactly: `π`, a
square root, a power of `e` and a logarithm. Arithmetic on those is
exact where there is an exact answer:

| Sum | `calc` |
|---|---|
| `√2 × √8` | `4` |
| `sin(π/6)`, `sin(30°)` | `0.5` |
| `tan(π/3)^2` | `3` |
| `ln(e^5)` | `5` |
| `log(1000)` | `3` |
| `(-8)^(1/3)` | `-2` |
| `atan(1)*4 - pi` | `0` |

Anything else is kept as the expression that makes it, and only that
is turned into digits. Its digits are worked out as two binary
fractions, one at most the value and one at least it, rounded the safe
way at every step, so the value is always between them. The digits
the two agree on are written, and they are the value's: cut, never
rounded, and followed by `…`, as a long fraction is. `pi` to 12
figures is `3.14159265358…`.

A value that is exactly a short decimal, but was not seen to be,
never shows two ends that agree: `sin(1)^2 + cos(1)^2` is 1, and its
ends are `0.99999…` and `1.00000…` however far they go. After a few
thousand bits `calc` gives up looking and writes the shortest decimal
between the two, marked: `≈ 1`. That is the one case in which the
digits are not certain to be the value's, and it says so.

## The sums it takes

`+`, `-`, `*`, `/`, `^` for a power, brackets, and `%` after a number
for a hundredth of it (`15%` is `0.15`). `×`, `÷` and `−` are read as
`*`, `/` and `-`. Multiplication and division come before addition
and subtraction; a power comes before a minus sign in front of it
(`-2^2` is `-4`) and powers group from the right (`2^3^2` is `2^9`).
Numbers are written `12`, `1.5`, `.5`, `1.5e3`, and may have `_`
between digits. A comma is refused: it is a decimal mark in half the
world and a separator in the other half.

`pi` (or `π`) and `e` are the constants. The functions are `sqrt`,
`sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `ln`, `log` (base 10),
`exp` and `abs`, written `sin(x)`, or `sin x` for what comes straight
after: `sin x^2` is `(sin x)^2`, as `sin(x)^2` is. `√` is a square
root of what comes straight after it: `√2`, `√(2+3)`, and `√2^2` is
`(√2)^2`. `°` after a number is degrees (`30°` is `π/6`); angles are
otherwise radians. Things are never multiplied by being put side by
side: `2π` is refused, `2*π` is not, and `2e3` is a number.

A power may be anything whose answer is a real number: `2^0.5`,
`8^(1/3)`, `2^π`. A root of a negative number is real only when it is
odd: `(-8)^(1/3)` is `-2`, `(-8)^(1/2)` is refused.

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
| `whole` | `true` when `text` is all of the answer; `false` when it was cut, or is `approx`. |
| `fraction` | The answer as `n/d` in lowest terms, when it is a fraction that is not a whole number and the two are short; else empty. |
| `approx` | `true` when `text` is not the answer's digits but the shortest decimal it could not be told apart from, written `≈ 1`. |
| `exact` | The answer in a short exact form when it is not a fraction but a fraction times `π`, a square root, a power of `e` or a logarithm: `2√2`, `3π/4`, `e^3`, `3·ln(2)`; else empty. |

`err` with a record `{ why, at }`. `why` is one of:

| `why` | |
|---|---|
| `syntax` | The text is not a sum; `at` is the character where it stopped making sense. |
| `divide_by_zero` | `1/0`, or `1/(√2*√2 - 2)`, whose divisor is found to be exactly zero. |
| `not_real` | The answer is not a real number: `√-1`, `ln 0`, `asin 2`, `tan(π/2)`. |
| `cannot_tell` | A step had to know whether a value is zero (to divide by it, or to take its root or logarithm) and the value is too near zero to tell, after a few thousand bits: `1/(sin(1)^2 + cos(1)^2 - 1)`, whose divisor is zero but not seen to be. |
| `too_large` | The answer, or a step towards it, is past 2^40 bits (about 330 billion digits) either way: `9^9^9` is written (`4.28124773175747048036987115930…e+369693099`), `9^9^9^9` is refused. Or an exponent does not fit in 64 bits (`2^(2^70)`), or a number is written with more than about 120,000 digits (`1e999999999`), or it is `e` to a power past 100,000 (`exp(10^9)`), or a function is taken of a value nearer zero than 400,000 bits (`sin(2^(-10^7))`), or a step is so large beside the answer that not one of its digits can be told with the bits `calc` will use (`e^10000 + 1 - e^10000`). |

## Examples

```msh
(calc "0.1 + 0.2")?.text
(calc "22/7" 12)?.text
match (calc $typed) { ok $a => $a.text; err $r => ("not a sum: " + (str $r.why)) }
(calc "sqrt(8)")?.exact
```

## Needs

Nothing.

## See also

- The **Calculator** application, which is this with keys.
