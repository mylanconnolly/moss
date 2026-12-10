# msh: when things fail

## In one breath

Things go wrong in two different ways, and msh keeps them apart.

Some failures are **expected**: the file is not there, the text is not
a number, the server did not answer. A command that can fail this way
answers a **result**, which is a value: `ok` with what was asked for,
or `err` with the reason. Because it is a value you can keep it, pass
it on, and take it apart, and the language will not let you use it as
though it had worked without saying what happens when it has not.

Other failures are **mistakes**: adding a number to a string, a
command that does not exist, a wrong number of arguments. These are
errors. An error stops the line it is on and says what was wrong.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## Results

`ok VALUE` and `err REASON` make results. At the prompt an `ok` is
shown as what it holds, and an `err` says so.

```msh
> ok 5
5
> err "no such thing"
err no such thing
> type (ok 5)
result
> int "42"
42
> int "forty-two"
err not a number: forty-two
> type (int "42")
result
```

A result is not the value inside it. It cannot be added, measured or
piped into a verb that wants the value:

```msh
> (int "42") + 1
error: cannot add a result and a int
> (ok [1, 2]) | len
error: len: cannot measure a result
```

`echo` and `str` show which kind a result is, which is handy when
looking at one:

```msh
> echo (int "42")
ok 42
> echo (int "x")
err not a number: x
```

There are three ways to get at what is inside, and each says something
different about failure.

## match: say what happens in each case

```msh
> match (int "21") { ok $n => $n * 2; err $e => 0 }
42
> match (int "x") { ok $n => $n * 2; err $e => 0 }
0
> match (int "x") { ok $n => "a number"; err $e => "failed because: ${e}" }
failed because: not a number: x
```

Both cases are required, and that is checked before the `match` runs:

```msh
> match (int "x") { ok $n => $n }
error: match: not exhaustive — no `err _ =>` arm
```

The patterns inside `ok` and `err` are ordinary
[patterns](msh-control.md#patterns), so particular reasons can be
handled one way and the rest another. System commands answer `err`
with a word from a fixed list (`not_found`, `denied`, `exists`,
`refused`, `closed` and so on), which is made for this:

```msh
match (cat $path) {
  ok $text => $text | lines | len
  err not_found => 0
  err $e => err "cannot read ${path}: ${e}"
}
```

The same thing with a function of your own that fails in two ways:

```msh
> def lookup [key] { match $key { a => ok 1; b => err locked; _ => err not_found } }
> def show [key] { match (lookup $key) { ok $v => "found ${v}"; err not_found => "no such key"; err $e => "failed: ${e}" } }
> [a, b, c] | map { show $it }
found 1
failed: locked
no such key
```

## ?: if this failed, so have I

`?` after a result gives the value of an `ok`. For an `err`, it ends
the function it is in on the spot, and that `err` is the function's
answer. It is how a function says "I need this; if it fails, I have
failed, for the same reason".

```msh
> (int "5")? + 1
6
> def double-of [text] { let n = (int $text)?; ok ($n * 2) }
> echo (double-of "21") (double-of "x")
ok 42 err not a number: x
```

Nothing after the `?` ran in the second call: the function ended
there. A chain of steps that can each fail reads straight down, with
no nesting:

```msh
> def half [n] { if $n % 2 != 0 { err "${n} is odd" } else { ok ($n / 2) } }
> def eighth [n] { let a = (half $n)?; let b = (half $a)?; let c = (half $b)?; ok $c }
> echo (eighth 40) (eighth 12)
ok 5 err 3 is odd
```

`?` goes after a parenthesised call, after a variable, or straight
after a command in a pipeline:

```msh
> let r = (int "7")
> $r? + 1
8
> def as-ints { $in | map { (int $it)? } }
```

```msh
ls? | where size > 1mb
(stat notes.txt)?.size
```

### At the prompt

At the prompt there is no function to leave, so `?` on an `err` stops
the line with an error:

```msh
> (int "x")?
error: unhandled err not a number: x
```

### A block is a function too

`?` leaves the *nearest* function, and a block given to `map` or
`filter` is a function. So a `?` inside a block ends that one turn of
the block with an `err`, and the list goes on:

```msh
> ["1", "x", "3"] | map { (int $it)? * 10 }
10
err not a number: x
30
```

### Many results at once: collect

To fail as a whole when any one fails, let the block answer its
result, and turn the list of results into one result with `collect`:
`ok` with every value, or the first `err`. Then the `?` is outside the
block, and leaves the function it is written in.

```msh
> echo (["1", "2", "3"] | map { int $it } | collect)
ok [1, 2, 3]
> echo (["1", "x", "3"] | map { int $it } | collect)
err not a number: x
> def all-ints [texts] { let ns = ($texts | map { int $it } | collect)?; ok $ns }
> echo (all-ints ["1", "2"])
ok [1, 2]
> echo (all-ints ["1", "x", "3"])
err not a number: x
```

## try: catch an error

Errors (the mistakes) are not results, and stop the line. `try` runs a
block and answers a result either way: an `ok` with the block's value,
or an `err` holding the error's message as a string.

```msh
> 1 / 0
error: division by zero
> try { 1 / 0 }
err division by zero
> echo (try { 2 + 2 })
ok 4
> match (try { 1 / 0 }) { ok $v => $v; err $e => "caught: ${e}" }
caught: division by zero
> try { no-such-command }
err unknown command 'no-such-command'
> try { [1, 2].5 }
err index 5 out of range
```

What already was a result passes through `try` unchanged, and a `?`
that fails inside it is caught there:

```msh
> echo (try { int "x" })
err not a number: x
> echo (try { (int "x")? + 1 })
err not a number: x
```

`try` is for the edges: running something you did not write, or
turning any kind of failure into one you handle in one place. Inside
your own code a result and `?` say more, because an `err` can carry a
word or a record to match on, where an error caught by `try` is only
its message.

## Making your own

A function that can fail should answer a result on every path: `ok`
with the value when it worked, `err` when it did not.

```msh
> def divide [a, b] { if $b == 0 { err "cannot divide ${a} by zero" } else { ok ($a / $b) } }
> echo (divide 10 2) (divide 1 0)
ok 5 err cannot divide 1 by zero
```

An `err` can hold any value. A word is easy to match on; a record
carries details.

```msh
> def open-door [code] { if $code == 1234 { ok "open" } else { err { why: wrong_code, tries_left: 2 } } }
> match (open-door 1) { ok $d => $d; err { why: wrong_code, tries_left: $n } => "wrong; ${n} tries left"; err _ => "failed" }
wrong; 2 tries left
```

Saying so in the function's [shape](msh-shapes.md) lets a caller's
`match` be checked against it:

```msh
> def parse-port [text: string] -> ok int | err string { let n = (int $text)?; if $n > 0 and $n < 65536 { ok $n } else { err "out of range" } }
> echo (parse-port "443") (parse-port "70000") (parse-port "http")
ok 443 err out of range err not a number: http
```

A small helper turns a result into a plain value with a fallback:

```msh
> def or-else [fallback] { match $in { ok $v => $v; err _ => $fallback } }
> (int "x") | or-else 0
0
> (int "8") | or-else 0
8
```

Results compare like other values:

```msh
> (int "7") == (ok 7)
true
> (ok 1) == (err 1)
false
```

## Which commands answer results

A command answers a result when its outcome is decided by something
outside the language: a file that may not exist, a folder you may not
write to, a program that may not be installed, a machine that may not
answer. That is nearly every command that touches the system (`ls`,
`cat`, `write`, `run`, `fetch`, `wifi-join` and the rest). A command
that cannot be refused, such as `ps`, `mem` or `now`, answers a plain
value.

Each command's page in [the reference](commands/README.md) says which,
and so does its signature:

```msh
> (signature int).returns
ok int | err string
> (signature len).returns
int
```

Misusing a command is a mistake, not a refusal, and is an error
however the command answers: `int` given a list never gets as far as
answering.

```msh
> int [1]
error: int: value is a list, not string | int | float | exact
```

## Known limits

- **`?` at the prompt has nothing to return to**, so an `err` there is
  an error that stops the line. Use `match`, or wrap the steps in a
  function.
- **`?` in a block leaves the block**, not the function the block is
  written in. `collect` and a `?` outside the block is the way to fail
  as a whole.
- **There is no `return`.** `?` is the only thing that leaves a
  function early, and only with an `err`. That is by decision: see
  [Decisions and loops](msh-control.md#no-break-continue-or-return).
- **`try` gives the message only.** The kind of error cannot be
  matched on except as text.
- **A result's two sides are reached only by `match`, `?` and `try`.**
  There is no `.ok` or `.err` field and no built-in "value or
  default".
- **An error cannot be raised by name.** A function reports failure by
  answering `err`; there is no `throw`.
- Results cannot be written as [data](msh-data.md): a file holds
  values, not outcomes.

## Dig deeper

- [Decisions and loops](msh-control.md#match): everything a pattern
  can be.
- [Shapes](msh-shapes.md): `ok int | err string` as a function's
  promise.
- [Functions](msh-functions.md).
- `lib/mshl.zig`: the tests named for results, `?` and `try` are the
  quickest way in.
