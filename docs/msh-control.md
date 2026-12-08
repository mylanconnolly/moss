# msh: decisions and loops

## In one breath

msh has four ways to decide what happens next. `if` chooses by a
yes-or-no. `match` chooses by what a value looks like, and can take it
apart as it does. `for` does something once for each item of a list,
and `while` for as long as something stays true. `if` and `match` are
values, so they can go wherever a value can: after `let`, inside a
string being built, as the answer of a function. And `match` is
checked for missed cases when it is read, before any of it runs.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## if

```msh
> let size = 4kb
> if $size > 1kb { "big" }
big
> if $size > 1mb { "huge" } else if $size > 1kb { "big" } else { "small" }
big
```

The condition must be a bool. No other value counts as true or false,
so a number or a string there is an error, not a guess:

```msh
> if $size { "has a size" }
error: if: condition is a int, not a bool
> if "yes" { 1 }
error: if: condition is a string, not a bool
> if $size != 0 { "has a size" }
has a size
```

`not`, `and` and `or` combine bools. `and` and `or` stop as soon as
the answer is known, so the right side may rely on the left:

```msh
> let xs = []
> if ($xs | len) > 0 and $xs.0 == 1 { "starts with one" } else { "no" }
no
> if not (($xs | len) > 0) { "empty" }
empty
```

### if is a value

An `if` is the value of the branch it took. When it took none (the
condition was false and there is no `else`) it is nothing.

```msh
> let label = if $size > 1kb { "big" } else { "small" }; $label
big
> "it is " + (if $size == 0 { "empty" } else { "not empty" })
it is not empty
> [1, 5, 9] | map { if $it > 4 { "high" } else { "low" } }
low
high
high
> let none = if false { 1 }; $none == null
true
> def sign [n] { if $n < 0 { "minus" } else if $n == 0 { "zero" } else { "plus" } }
> sign -3
minus
```

A branch is a block: statements between braces, whose value is the
value of its last statement. Remember that a bare word at the start of
a statement is a command, so a branch that is one word needs its
quotes: `{ "big" }`, not `{ big }`.

```msh
> if true { let a = 2; let b = 3; $a * $b }
6
> if true { big }
error: unknown command 'big'
```

Written over several lines, the `else` stays on the line of the brace
before it:

```msh
if $size > 1mb {
  "huge"
} else if $size > 1kb {
  "big"
} else {
  "small"
}
```

## match

`match` takes a value and a list of arms. Each arm is a pattern, `=>`,
and what to answer. The arms are tried from the top, and the `match`
is the value of the first one whose pattern fits.

```msh
> let kind = dir
> match $kind { file => "a file"; dir => "a folder"; _ => "something else" }
a folder
> let label = match $size { 0 => "empty"; _ => "has data" }; $label
has data
```

Arms are separated by `;` or by new lines. An arm's answer is one
statement, or a block when it takes more:

```msh
match $kind {
  file => "a file"
  dir => {
    let n = (ls $path)? | len
    "a folder of ${n}"
  }
  _ => "something else"
}
```

### Patterns

| Pattern | Fits |
|---|---|
| `_` | Anything. |
| `$name` | Anything, and gives it that name inside the arm. |
| `0`, `1.5`, `"two words"`, `dir`, `true`, `null` | Exactly that value. |
| `[]` | An empty list. |
| `[$a, $b]` | A list of exactly two items. |
| `[$head, ..$rest]` | A list of one or more. `$rest` is a list of the others. |
| `[1, ..]` | A list that starts with 1, whatever follows. |
| `{ name: $n, size: 0 }` | A record that has those fields (it may have more), where `size` is 0. |
| `{ name }` | Short for `{ name: $name }`. |
| `ok PATTERN`, `err PATTERN` | A [result](msh-errors.md) of that kind whose content fits. |

Patterns nest: any place a value sits in a list, record or result
pattern can hold another pattern.

```msh
> match 5 { 1 => "one"; 5 => "five"; _ => "many" }
five
> match [] { [] => "empty"; _ => "not empty" }
empty
> match [1, 2] { [$a, $b] => $a + $b; _ => 0 }
3
> match [1, 2, 3] { [$h, ..$t] => "starts with ${h}"; _ => "no" }
starts with 1
> match [1, 2, 3] { [$h, ..$t] => $t; _ => [] }
2
3
> match [1, 2, 3] { [1, ..] => "starts with one"; _ => "no" }
starts with one
> match { name: sub, size: 0 } { { name: $n, size: 0 } => "${n} is empty"; _ => "has data" }
sub is empty
> match { name: sub, size: 0 } { { name } => $name; _ => "?" }
sub
> match { a: { b: [1, 2] } } { { a: { b: [_, $x] } } => $x; _ => 0 }
2
> match null { null => "absent"; _ => "present" }
absent
```

A literal pattern fits only a value of its own type. `2 == 2.0` is
true, but the pattern `2` does not fit `2.0`:

```msh
> match 2.0 { 2 => "the int"; 2.0 => "the float"; _ => "neither" }
the float
```

### A condition on an arm

`if` after a pattern adds a condition, which may use the names the
pattern gave. The arm fits only when the pattern does and the
condition is true.

```msh
> match 7 { $n if $n > 5 => "big"; _ => "small" }
big
> def grade [n] { match $n { $x if $x >= 90 => "A"; $x if $x >= 80 => "B"; _ => "C" } }
> [95, 85, 40] | map { grade $it }
A
B
C
```

### Every case must be covered

A `match` that could fall through all its arms is refused. This is
checked when the `match` is read, so the mistake is found the first
time the line or script is loaded and not on the day the missing case
turns up.

```msh
> match 1 { 1 => "one" }
error: match: not exhaustive — add a `_ =>` arm
> match (int "5") { ok $n => $n }
error: match: not exhaustive — no `err _ =>` arm
> match true { true => "yes" }
error: match: not exhaustive — add a `_ =>` arm
```

A `match` is taken as covering every case when it has one of:

- an arm that fits anything: `_` or `$name`, with no condition;
- both `ok _` and `err _` (with any patterns inside that fit
  anything);
- both `true` and `false`.

A list or record pattern never counts, so a `match` on a list's shape
ends with a `_` arm. An arm with a condition never counts either.

```msh
> match (int "5") { ok $n => $n; err _ => 0 }
5
> match true { true => "yes"; false => "no" }
yes
> match [1] { [] => "empty"; [$h, ..] => "has ${h}" }
error: match: not exhaustive — add a `_ =>` arm
```

A [shape](msh-shapes.md#shapes-in-a-match) after the value lets the
check be exact: every value the shape allows must be covered, and no
`_` is needed.

```msh
> match $kind: dir | file { dir => "folder"; file => "file" }
folder
> match $kind: dir | file | link { dir => "folder"; file => "file" }
error: match: the arms do not cover link
```

### The order of arms

The first arm that fits wins, so the particular goes above the
general. An arm after one that fits anything can never be reached, and
[the linter](msh-tools.md) says so.

```msh
> match 3 { _ => "anything"; 3 => "three" }
anything
> match 3 { 3 => "three"; _ => "anything" }
three
```

### match and results

Taking a result apart is the most common use of `match`. It is the way
to say what happens in each case.

```msh
> def halve [text] { match (int $text) { ok $n if $n % 2 == 0 => ok ($n / 2); ok _ => err "odd"; err $e => err $e } }
> echo (halve "10") (halve "7") (halve "x")
ok 5 err odd err not a number: x
```

## for

`for NAME in LIST { ... }` runs the block once for each item, with the
item as `$NAME`. It walks a list, or a table row by row.

```msh
> let files = [{ name: notes.txt, size: 27 }, { name: big.bin, size: 8192 }]
> let total = 0; for f in $files { let total = $total + $f.size }; $total
8219
> let names = []; for f in $files { let names = $names + [$f.name] }; $names
notes.txt
big.bin
> for x in 5 { $x }
error: for: cannot iterate a int
```

A `let` inside the block gives a new value to a variable of the
function the loop is in, or of the session at the prompt. That is the
only reason the first two lines above work, and it is what a loop is
for: doing things one at a time, in order, for their effect.

When the point is a new list or one answer, a verb says it better and
is what the rest of the language is built to work with:

```msh
> $files | map { $it.size } | reduce 0 { $acc + $it }
8219
> $files | map { $it.name }
notes.txt
big.bin
```

`range` gives a loop a count:

```msh
> let out = ""; for i in (range 0 3) { let out = $out + (str $i) }; $out
012
```

A loop asks for one item a turn. Over a pipeline that is
[still to be made](msh-pipelines.md#when-the-work-is-done) it makes
each item as its turn comes and gives it back when the turn ends, so
the list is never there whole, and a list without end is stopped by
what it is piped through:

```msh
> let sum = 0; for i in (range 1 | take-while { $it < 5 }) { let sum = $sum + $i }; $sum
10
```

## while

`while CONDITION { ... }` runs the block as long as the condition,
which must be a bool, is true.

```msh
> let n = 0; while $n < 3 { let n = $n + 1 }; $n
3
> let n = 1; while $n < 1000 { let n = $n * 2 }; $n
1024
> while 1 { 2 }
error: while: condition is a int, not a bool
```

At a prompt one loop may take 100,000 turns before it is taken for a
mistake, and Ctrl-C stops one sooner; [`limits`](commands/limits.md)
changes the bound. A script run as a program has none.

The system's own scripts use it to wait for something: the first-start
setup asks for an account `while (not (enrolled)) { ... }`.

## No break, continue or return

msh has none of the three, by decision. A function's answer is the
value of its last statement, and `if` and `match` are values, so the
paths through a function are the branches of an expression and not
jumps out of it. This is how Elixir does it.

What each would have been for is written another way.

**Leaving a function early.** The checks go first, as an `if` or a
`match` whose other branch is the rest of the function:

```msh
> def describe [f] { if $f.size == 0 { "empty" } else { let kb = $f.size / 1024; "${kb} KB" } }
> describe { size: 0 }
empty
> describe { size: 4096 }
4 KB
```

When the reason to leave is a failure, that is what
[`?`](msh-errors.md) is.

**Stopping a loop early.** The test goes in the `while` condition, or
the loop is a verb: `find` for the first item that fits, `any` and
`all` for a yes or no, `first` for a count, and `take-while` for
everything up to the first item that does not fit.

```msh
> [3, 8, 12, 5, 20] | find { $it > 10 }
12
> [3, 8, 12, 5, 20] | take-while { $it < 10 }
3
8
> [3, 8, 12, 5, 20] | any { $it > 10 }
true
> let n = 1; while $n < 100 and $n % 7 != 0 { let n = $n + 1 }; $n
7
```

**Skipping one turn.** `filter` or `where` first, then the work on
what is left:

```msh
> [1, 2, 3, 4] | filter { $it % 2 == 0 } | map { $it * 10 }
20
40
```

The reason for the decision: a block given to `map` is a function, so
a `return` or a `break` inside one would have to mean either "this
turn only", which surprises, or "the function around it", which makes
`map` answer something other than a list and breaks blocks that are
kept and called later, as a server's handler is.

## Blocks and where a `let` lands

`if`, `for`, `while`, `try` and a `match` arm do not make a scope of
their own. A `let` inside one is a `let` in the function around it, or
in the session at the prompt, and is still there afterwards.

```msh
> let x = 5; if $x > 3 { let x = 1 }; $x
1
> def f { if true { let y = 2 }; $y }; f
2
```

A function does make a scope: see [what a function can
see](msh-functions.md#what-a-function-can-see).

## Known limits

- **There is no `break`, `continue` or `return`**, by decision: see
  [above](#no-break-continue-or-return).
- **`for` and `while` are statements, not values.** They cannot go
  after `let` or in parentheses.
- **A literal pattern is strict about type**: `2` does not fit `2.0`.
- **A list or record pattern never satisfies the coverage check**, so
  such a `match` needs a `_` arm even when the patterns do cover
  everything, unless the value has a shape.
- A bare word or a number as the value of a `match` with a shape
  (`match dir: dir | file`) is read by the interpreter but not by the
  tools' grammar. Put the value in a variable or in parentheses.

## Dig deeper

- [When things fail](msh-errors.md): results, which `match` takes
  apart.
- [Shapes](msh-shapes.md): exact coverage for a `match`.
- [Functions](msh-functions.md).
- `lib/mshl.zig`: `ifRest` and `matchExpr` read them, `evalMatch` and
  `matchPattern` run them, and `irrefutable` and `uncovered` are the
  coverage checks.
