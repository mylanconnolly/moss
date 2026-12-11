# Exact arithmetic

## In one breath

Most computers do arithmetic on binary fractions of a fixed size, and
most decimals are not such fractions: a tenth is not, so `0.1 + 0.2`
comes out as `0.30000000000000004`. moss's arithmetic keeps every
number exactly, as a fraction of two whole numbers as large as they
need to be, and keeps `π`, roots, powers of `e` and logarithms as what
they are rather than as some of their digits. So `0.1 + 0.2` is `0.3`,
a third times three is `1`, and `√2 × √2` is `2`. Digits are made only
when an answer is shown, and every digit shown is a digit of the
answer: an answer that goes on forever is cut, marked `…`, and never
rounded up into a digit it does not have. The **Calculator** works
this way, and so do msh scripts, with the [`calc`](commands/calc.md)
command and with [exact numbers](msh-values.md#exact-numbers).

Every example on this page that begins with `>` is run by the tests,
in msh, through `exact`, which reads the same sums the Calculator and
`calc` read and writes their answers the same way, to 40 figures.

## How it works

### What goes wrong with floats

A float (a "double") holds 53 binary digits. A number that is not a
sum of powers of two in that room is stored as the nearest one that
is, and every operation rounds again. The errors are small, and they
show:

```msh
> 0.1 + 0.2
0.30000000000000004
> 4.35 * 100.0
434.99999999999994
> 1e20 + 1.0 - 1e20
0.0
```

The same sums, exactly:

```msh
> exact "0.1 + 0.2"
0.3
> exact "4.35 * 100"
435
> exact "1e20 + 1 - 1e20"
1
```

The last one is not a rounding error of the usual kind: `1e20 + 1` has
no room for the `1` in a double at all.

### A value is a fraction

A number written in a sum (`0.1`, `4.35`, `1e20`) is read as the
fraction it is (`1/10`, `87/20`, `100000000000000000000/1`). Adding,
subtracting, multiplying and dividing fractions gives fractions, and a
whole power of a fraction is a fraction, so nothing on the way is
rounded. Fractions are kept in lowest terms, with whole numbers of any
size: the only limit is a bound on size (below), not a number of
digits.

### Roots, π, e and logarithms are kept as themselves

An answer that is not a fraction (`√2`, `π`, `sin 1`) is not worked out
to some digits and then calculated on with those digits; that is how a
calculator comes to say `√2 × √2 = 1.9999999999999998`. A value here
is a fraction times one of a few numbers known exactly: `π`, the
square root of a whole number, `e` to a fractional power, or the
logarithm of a fraction. Arithmetic on those is exact where there is
an exact answer:

```msh
> exact "sqrt(2)*sqrt(2)"
2
> exact "sin(30°)"
0.5
> exact "tan(pi/3)^2"
3
> exact "ln(e^5)"
5
> exact "log(1000)"
3
> exact "(-8)^(1/3)"
-2
> exact "atan(1)*4 - pi"
0
```

Anything else (`sin 1`, `√2 + √3`, `π + 1`) is kept as the expression
that makes it. When its digits are wanted the expression is worked out
as two binary fractions, one at most the value and one at least it,
each step rounded the safe way (low ends down, high ends up), so the
value is always between them. The digits the two ends agree on are the
value's. If they do not agree to as many figures as were asked for,
the expression is worked again with twice the bits.

```msh
> exact "sin(1)"
0.8414709848078965066525023216302989996225…
> exact "sin(1°)"
0.01745240643728351281941897851631619247225…
> exact "(1 + 1/1e9)^1e9"
2.718281827099904322376644023860332862825…
```

## In detail

### Reading an answer

An answer is written in decimal by long division, and comes in one of
four forms.

**Whole.** An answer that ends is written as it is, all of it.

```msh
> exact "1/8"
0.125
> exact "50%"
0.5
```

**Repeating.** An answer that repeats has its repeating part in
brackets, which is all of it too: `0.(3)` is a third, `0.1(6)` a
sixth. The repeat is shown when it fits in the figures asked for.

```msh
> exact "1/6"
0.1(6)
> exact "1/7"
0.(142857)
> (exact-write "2/3" 8).text
0.(6)
```

**Cut.** An answer too long for the figures asked for ends in `…`. It
is cut, never rounded: every digit before the `…` is a digit of the
answer, the last one included. `1/97` repeats every 96 digits, more
than 10 figures hold:

```msh
> (exact-write "1/97" 10).text
0.01030927835…
> exact "pi"
3.141592653589793238462643383279502884197…
```

**`≈`.** One kind of answer cannot be cut with certainty: one that is
exactly on a digit's edge and was not seen to be. `sin(1)^2 + cos(1)^2`
is 1, but it is not simplified to 1, and its two ends are `0.9999…`
and `1.0000…` however far they are worked: no digit is ever certain.
After a few thousand bits the answer is written as the shortest
decimal between the two ends, marked `≈`. It promises only that the
value and that decimal could not be told apart with as many bits as
this works to, not that the value is that number. It is the only
answer whose digits are not promised.

```msh
> exact "sin(1)^2 + cos(1)^2"
≈ 1
> exact "sin(1)^2 + cos(1)^2 - 1"
≈ 0
```

**Large and small** answers are written with the place of the point
after them, `e+N` or `e-N`, cut the same way:

```msh
> exact "2^200"
1.606938044258990275541962092341162602522…e+60
> exact "10^-50 / 3"
3.333333333333333333333333333333333333333…e-51
> (exact-write "9^9^9" 30).text
4.28124773175747048036987115930…e+369693099
```

Beside the digits, an answer can say what it is exactly. The
Calculator shows it under the answer (`exactly 1/3`, `exactly 2√2`);
`calc` and `exact-write` answer it as `fraction` (a fraction that is not
whole, when it is short) and `exact` (a fraction times one of the
known numbers, when it is short):

```msh
> (exact-write "0.375").fraction
3/8
> (exact-write "sqrt(8)").exact
2√2
> (exact-write "3*pi/4").exact
3π/4
```

### What is refused, and why

A sum with no answer, or one this cannot find, is refused, never
answered with a guess.

**Division by zero**, including by a value that is found to be exactly
zero:

```msh
> exact "1/0"
error: exact: division by zero
> exact "1/(sqrt(2)*sqrt(2) - 2)"
error: exact: division by zero
```

**Not a real number:** the root of a negative number (there are no
complex numbers), the logarithm of zero or less, `asin` past 1, `tan`
of a right angle.

```msh
> exact "sqrt(-1)"
error: exact: the answer is not a real number
> exact "asin(2)"
error: exact: the answer is not a real number
```

**Cannot tell.** A step that has to know whether a value is zero (to
divide by it, or to take its root or logarithm) and cannot, because
the value is zero and was not seen to be, is refused after a few
thousand bits rather than guessed. So is a comparison of two exact
numbers in a script that are equal and not seen to be.

```msh
> exact "1/(sin(1)^2 + cos(1)^2 - 1)"
error: exact: cannot tell: a value could not be told apart from zero, or from the edge it was being taken to, with as many digits as this works to
```

**Too large.** A fraction past 400,000 bits (about 120,000 digits), a
number written with more digits than that, a value past 2^40 bits
either way (about 330 billion digits), `e` to a power past 100,000, an
expression more than 400 steps deep. A whole power whose exact answer
would be too large is kept as the power and its digits worked out
(`9^9^9` above); a power of a power of a power is past even that.

```msh
> exact "9^9^9^9"
error: exact: too large to work with exactly (a fraction past 400000 bits, an expression past 2000 steps or 400 deep, or a step past 2^40 bits); write it out with exact-write and start again from its digits
> exact "1e999999999"
error: exact: too large to work with exactly (a fraction past 400000 bits, an expression past 2000 steps or 400 deep, or a step past 2^40 bits); write it out with exact-write and start again from its digits
```

(The 2,000 steps are an exact number's in a script, which is kept in
a form that has a bound on its size; see [exact
numbers](msh-values.md#exact-numbers).)

**Not a sum.** A comma, a number put beside a name, a name with
nothing after it:

```msh
> exact "1,5"
error: exact: not a number: "1,5" (it stops making sense at byte 1)
> exact "2π"
error: exact: not a number: "2π" (it stops making sense at byte 1)
```

### The sums it reads

| Written | Means |
|---|---|
| `12`, `1.5`, `.5`, `1.5e3`, `1_000` | Numbers, read as the fractions they are. `_` between digits is passed over. |
| `+ - * /`, `× · x ÷ : −` | The four operations; the second set are read as the first. |
| `^` | A power. Powers group from the right (`2^3^2` is `2^9`) and come before a minus in front (`-2^2` is `-4`). |
| `( )` | Brackets. |
| `15%` | A hundredth of the number: `0.15`. |
| `30°`, `30deg` | Degrees: `π/6`. Angles are otherwise radians. |
| `pi`, `π`, `e` | The constants. |
| `ans` | The last answer, exactly as it was (a third stays a third), where there is one: the Calculator's, or the `ans` given to [`calc`](commands/calc.md). Elsewhere it is refused (`no_answer`). |
| `sqrt`, `√` | Square root. `√2^2` is `(√2)^2`. |
| `sin cos tan` | Trigonometry, in radians. |
| `asin acos atan` | Their inverses, in radians. |
| `ln`, `log`, `exp` | Logarithm to the base `e`, to the base 10, and `e` to a power. |
| `abs` | Size without sign. |

A function is written `sin(x)`, or `sin x` for the one thing that
follows: `sin x^2` is `(sin x)^2`, as `sin(x)^2` is. Things are never
multiplied by being put side by side: `2π` is refused, `2*π` is not,
and `2e3` is a number. The decimal mark is a point, and a comma is
refused: it is a decimal mark to half the world and a separator to the
other half.

```msh
> exact "2^3^2"
512
> exact "-2^2"
-4
> exact "sqrt 2"
1.414213562373095048801688724209698078569…
> exact "√2^2"
2
```

### How it is checked

`lib/calc.zig` has no floating point in it. Its tests hold it to
Python, which shares no code with it: 2,500 sums made at random and
worked out with Python's `fractions.Fraction` must be the same
fraction (`tools/calc-fixture.py`), and 446 expressions over every
function, worked out with Python's `decimal` at 160 digits by methods
that are not this file's, must begin with the same digits; single
values of the functions must lie inside their two ends at 64, 128 and
256 bits, which must close in each time; 320 such values are checked
(`tools/calc-irrational-fixture.py`). Beside them are the exact
answers, every refusal, and the `≈` cases. An exact number in a
script is tested in `lib/mshl.zig`, and the examples on this page,
like every msh page's, are run.

## Known limits and bugs

- **Sums of different kinds are not simplified.** `√2 + √3` is kept as
  the sum, and is not seen to equal `√3 + √2`; `sin(1)^2 + cos(1)^2`
  is not seen to be 1. Their digits are right; what is lost is
  knowing that they are exactly equal, which shows as `≈` when one is
  written and as a refusal when a script compares two (below).
- **Size.** The bounds above. A sum whose fractions keep growing (the
  sum of `1/n` for many `n`) gets slower as they grow.
- **Speed.** It is far slower than a float. In a script, a loop turn
  that adds two exact numbers takes about 0.9 µs against about
  0.06 µs with ints or floats, one that compares two fractions about
  0.25 µs, and one that has to work out `√2` to compare it about
  3 µs (ReleaseSafe, an x86_64 laptop).
- **No complex numbers.** `√-1` is refused.
- **Radians**, with `°` for degrees; no grads, no degree mode.
- **The decimal mark is a point.** A number cannot be written with a
  comma, and no multiplying by putting side by side.
- A value exactly on a digit's edge that is not seen to be is written
  `≈`, as above; `10^(10^6)` is one, and is written `≈ 1e+1000000`.
- Trigonometry of an angle past 2^20000 is refused.

```msh
> (exact "sqrt(2) + sqrt(3)") == (exact "sqrt(3) + sqrt(2)")
error: ==: cannot tell these exact numbers apart: they agree to as many digits as this works to (about 1,200) and may be equal
```

## Dig deeper

- [`calc`](commands/calc.md): the command, and its answer's fields.
- [Exact numbers](msh-values.md#exact-numbers) in msh: making one,
  the operators, comparisons, and the float rule.
- [The desktop](desktop.md#calculator): the Calculator window.
- DESIGN.md, "Calculator: arithmetic that is right" and "Exact numbers
  in msh": how it was built and why.
- `lib/calc.zig`: the arithmetic, with the grammar of a sum and the
  tests at the bottom.
