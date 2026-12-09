# msh: functions

## In one breath

A function is a piece of a pipeline with a name: it takes arguments
and an input, and answers a value. `def` names one so it can be used
like any command. `fn` makes one without a name, as a value that can
be kept in a variable, put in a record, or handed to a verb such as
`map`. A block in braces given to a verb is the shortest function of
all. A function remembers the variables around it where it was made,
and its own variables never leak out.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## def: a function with a name

`def NAME [PARAMETERS] { BODY }`. The parameters go in square
brackets, separated by commas. The function's value is the value of
the last statement of its body. Once defined, it is called like any
command: its name, then its arguments.

```msh
> def twice [x] { $x * 2 }
> twice 21
42
> def greet [who, greeting] { "${greeting}, ${who}!" }
> greet moss hello
hello, moss!
> def area [w, h] { let a = $w * $h; "${a} square units" }
> area 3 4
12 square units
```

A function with no parameters leaves the brackets out. A body with
nothing in it answers nothing.

```msh
> def answer { 42 }
> answer
42
> def quiet { }
> (quiet) == null
true
```

The number of arguments must be the number of parameters. There are no
optional parameters and none that take "the rest"; pass a list or a
record when the number varies.

```msh
> twice
error: twice: 1 argument(s) expected, got 0
> twice 1 2
error: twice: 1 argument(s) expected, got 2
> def total [xs] { $xs | reduce 0 { $acc + $it } }
> total [1, 2, 3]
6
> def connect-to [opts] { "${opts.host} on port ${opts.port}" }
> connect-to { host: example.org, port: 443 }
example.org on port 443
```

An argument that is itself a call goes in parentheses, like any
pipeline used as a value:

```msh
> twice (twice 2)
8
> twice twice 2
error: twice: 1 argument(s) expected, got 2
```

Defining a name again replaces the function.

A function's name may have hyphens in it, as the built-in verbs' do
(`sort-by`), and so may a parameter's or any variable's.

```msh
> def box-area [box-w, box-h] { $box-w * $box-h }
> box-area 3 4
12
```

### The input: $in

A function called in a pipeline receives the value before the `|` as
`$in`. That is what lets your own functions sit in a pipeline like the
built-in verbs. Called with nothing before it, `$in` is nothing.

```msh
> let files = [{ name: notes.txt, size: 27 }, { name: big.bin, size: 8192 }]
> def big { $in | where size > 1kb | get name }
> $files | big
big.bin
> def top [n] { $in | sort-by size --desc | first $n | get name }
> $files | top 1
big.bin
> def count { $in | len }
> count
error: len: cannot measure a nothing
```

Outside a function, `$in` is what came down the pipe to the stage it
is written in, so a one-off needs no `def`: `5 | $in + 1`. See [the
piped value](msh-pipelines.md#the-piped-value-in).

### Saying what goes in and comes out

A parameter may be followed by `: SHAPE`, and the parameter list by
`-> SHAPE`. The arguments are checked when the function is called and
the answer when it returns, and a wrong one is an error that names the
function and the parameter. [Shapes](msh-shapes.md) has every form.

```msh
> def area-of [w: int, h: int] -> int { $w * $h }
> area-of 3 4
12
> area-of 3 x
error: area-of: h is x, not int
> def label [n: int] -> string { $n }
> label 4
error: label: return is 4, not string
```

## fn: a function as a value

`fn [PARAMETERS] { BODY }` makes a function without naming it. It is a
value like any other. A variable that holds a function is called by
writing the variable first, then the arguments.

```msh
> let inc = fn [x] { $x + 1 }
> $inc 41
42
> $inc
<fn fn [x]>
> type $inc
function
```

It can go wherever a value goes:

```msh
> [1, 2, 3] | map $inc
2
3
4
> let tools = { double: (fn [x] { $x * 2 }), square: (fn [x] { $x * $x }) }
> $tools.double 4
8
> $tools.square 4
16
> [$inc, $tools.double] | map { $it 10 }
11
20
```

A function with no parameters uses its input:

```msh
> let size = fn { $in | len }
> [1, 2, 3] | $size
3
```

### def and let are one thing

`def twice [x] { ... }` and `let twice = fn [x] { ... }` do the same:
each gives a name to a function. Either way the name is called like a
command, and `$twice` is the function as a value. A bare word as an
argument is a string, as always, so a function is handed to a verb
with its `$`:

```msh
> $twice
<fn twice [x]>
> [1, 2, 3] | map $twice
2
4
6
> [1, 2, 3] | map twice
error: map: f is twice, not function
> inc 41
42
```

### Functions that make functions

A function may answer a function, and take one as an argument.

```msh
> def adder [n] { fn [x] { $x + $n } }
> let add5 = (adder 5)
> $add5 10
15
> [1, 2] | map (adder 100)
101
102
> let compose = fn [f, g] { fn [x] { $g ($f $x) } }
> let inc_then_double = ($compose $inc $tools.double)
> $inc_then_double 5
12
> def apply-twice [f, x] { $f ($f $x) }
> apply-twice $inc 0
2
```

## Blocks: the shortest function

A block in braces given to a verb as an argument is a function of one
thing, `$it`. For `reduce` there is a second, `$acc`, the value so far.

```msh
> [1, 2, 3] | map { $it * 10 }
10
20
30
> [1, 2, 3] | filter { $it > 1 }
2
3
> [1, 2, 3] | reduce 0 { $acc + $it }
6
```

A block is a function only as a command's argument. Kept in a variable
or written by itself it is just a block of statements that runs on the
spot, so `$it` means nothing there:

```msh
> { 1 + 1 }
2
> { $it + 1 }
error: unknown variable $it
```

For anything that needs a name for its argument, or more than one, use
`fn`:

```msh
> [[1, 2], [3, 4]] | map (fn [pair] { $pair.0 + $pair.1 })
3
7
```

## What a function can see

Three rules cover it.

**A function's own variables are its own.** Its parameters, and every
`let` in its body, exist for that one call. A `let` inside a function
never changes a variable outside it, even one of the same name.

```msh
> let k = 1
> def poke { let k = 99; $k }
> poke
99
> $k
1
```

**A function reads the session's variables and functions by name, when
it runs.** So it sees their values as they are at the moment of the
call, and functions can be defined in any order and call each other,
or themselves.

```msh
> def read-k { $k }
> read-k
1
> let k = 2
> read-k
2
> def later { helper 1 }
> def helper [x] { $x + 1 }
> later
2
> def fact [n] { if $n < 2 { 1 } else { $n * (fact ($n - 1)) } }
> fact 10
3628800
> def is-even [n] { if $n == 0 { true } else { is-odd ($n - 1) } }
> def is-odd [n] { if $n == 0 { false } else { is-even ($n - 1) } }
> is-even 10
true
```

**A function made inside another remembers that function's variables
as they were when it was made.** It takes a copy, so nothing that
happens afterwards changes what it remembers. This is what `adder`
above relies on: the `n` of each call is kept by the function that
call answered.

```msh
> def counter-from [start] { fn [step] { $start + $step } }
> let from10 = (counter-from 10)
> let from20 = (counter-from 20)
> echo ($from10 1) ($from20 1)
11 21
> def snapshot { let a = 1; let f = fn { $a }; let a = 2; $f }
> let s = (snapshot)
> $s
<fn fn []>
> 0 | $s
1
```

`if`, `for`, `while` and `match` arms are not functions and make no
scope: a `let` inside one belongs to the function around it. That is
how a loop adds to a total.

```msh
> def sum-sizes { let t = 0; for f in $in { let t = $t + $f.size }; $t }
> $files | sum-sizes
8219
```

A function defined in a [module](msh-modules.md) reads the module's
names instead of the session's, and cannot see or change yours.

## Recursion and its limit

A function may call itself, and there are two ways it can, which
cost very differently.

**When the call is the last thing the function does**, the function
does not wait for the answer: there is nothing left for it to do with
one. It is gone before the call is made, so such calls do not pile
up. A function written this way runs like a loop, as long as it
likes, in the memory of one call:

```msh
> def count [n, acc] { if $n == 0 { $acc } else { count ($n - 1) ($acc + 1) } }
> count 50000 0
50000
> def even [n] { if $n == 0 { true } else { odd ($n - 1) } }
> def odd [n] { if $n == 0 { false } else { even ($n - 1) } }
> even 5000
true
```

What is carried goes along as an argument (`$acc` above). The last
thing a function does is the last statement of its body, through
either branch of an `if`, the arm a `match` takes, and the last stage
of a pipeline; and it may be a call of any function, not only of
itself.

**When the function still has something to do with the answer**, it
waits, and each call that waits is held until the one it called
comes back:

```msh
> def count-up [n] { if $n == 0 { [] } else { (count-up ($n - 1)) + [$n] } }
> count-up 5
1
2
3
4
5
```

Here the answer is added to, so `count-up` waits. Each call that
waits is held, with its names, until the one it called comes back,
and that costs memory a level: about 350 bytes of the line's memory
and 1 to 4 KB of stack. A program's own stack holds a couple of
hundred such calls. Past that the shell and a script take more
stack as they need it and give it back as the calls return, so on
moss a function may wait some 4,000 to 6,000 calls deep at a prompt
and 1,500 to 2,000 in a script. Past that the call is refused with
an error, not a crash, and the session goes on:

```
error: deep: calls nested 5837 deep, which is as deep as this host lets them go (8192 KB of stack beyond its own); a function whose last act is the call does not nest, however long it goes on
```

A walk down a tree, or a list a few thousand long taken one item at
a time, is well within that. For anything that may run without a
bound, write the function the first way.

Three things make a call wait that may not look as if they do:

- Something done with the answer: `1 + (f …)`, `(f …) | len`, `[(f …)]`.
- A `try` around the call, or a `?` after it: the answer is still to
  be looked at.
- A function that says what it answers (`-> int`): its answer is
  checked when it comes back.

A function that calls itself last and never stops is a loop that
never stops. A shell bounds it as it bounds a loop
([`limits`](commands/limits.md)), and Ctrl-C stops it.

For walking a long list, `map`, `filter` and `reduce` have no such
limit. A call's memory is given back when it returns, so each item
costs only what its answer holds.

## Leaving early: ?

A function runs to its last statement. There is no `return`, by
decision: the checks go first, as an `if` or `match` whose other
branch is the rest. The one thing that ends a function early is `?`
after a
[result](msh-errors.md): when the result is an `err`, the function
stops there and that `err` is its answer.

```msh
> def parse-pair [a, b] { let x = (int $a)?; let y = (int $b)?; ok ($x + $y) }
> echo (parse-pair "1" "2") (parse-pair "1" "two")
ok 3 err not a number: two
```

## Known limits

- **The number of arguments is fixed.** No optional parameters, no
  defaults, none that gather the rest, and no named arguments. A record
  does the work of named ones.
- **No `return`**, by decision. `?` leaves early with an `err`;
  otherwise the last statement is the answer. See [Decisions and
  loops](msh-control.md#no-break-continue-or-return).
- **A function's bare name as an argument is a string.** `map twice`
  is refused; write `map $twice`.
- **A block sees only `$it`** (and `$acc` in `reduce`).
- **Calls that wait for their answer nest some thousands deep and no
  further**: 4,000 to 6,000 at a prompt and 1,500 to 2,000 in a
  script on moss, fewer when each level holds much. A call that is
  the last thing a function does is not counted.
- **A function you write has no `signature` to ask for**, though its
  shapes are checked on every call.
- A `def` may take the name of a built-in verb, which [the
  linter](msh-tools.md) reports.

## Dig deeper

- [Pipelines and verbs](msh-pipelines.md): the verbs that take
  functions.
- [When things fail](msh-errors.md): `?` and results.
- [Modules](msh-modules.md): functions in a file of their own.
- [The shell](shell.md#the-interpreters-memory): how closures, frames
  and scopes are kept in memory.
- `lib/mshl.zig`: `callValue` runs every call; `Closure` is a function
  as a value.
