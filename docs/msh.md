# The msh language

## In one breath

msh is the language you type at a moss prompt and write scripts in. It
looks like a shell: a command, its arguments, a `|` to the next
command. But what travels down the pipe is not text to be cut apart
again. It is a **value**: a number, a list, a record with named fields,
a table. `ls | where size > 1mb | sort-by size` works because `ls`
answers with a table whose rows have a `size`, and nothing in between
ever parses a line of output.

Three more things make it what it is. **Nothing converts by itself:**
a number is not a string and neither is a yes-or-no, and using one as
another is an error that says so, not a quiet wrong answer. **Failure
is a value too:** a command that can fail answers `ok` with its result
or `err` with the reason, and the language makes you say what happens
in each case. And **the language has no power of its own:** it can add
and sort and match, but every file, socket and program it touches is a
command supplied by whatever is running it, which can supply only what
it was itself given.

This page is the language: what you can write and what it means. Every
example that begins with `>` is run by the test suite against the real
interpreter, and the lines after it are what it printed, so the page
cannot say something the language does not do. [The shell](shell.md)
covers the program around the language: the prompt, the line editor,
running programs, and how it is all built.

## A first look

```msh
> 1 + 2 * 3
7
> "hello" + " " + "moss"
hello moss
> [3, 1, 2] | reverse
2
1
3
> { name: moss, cores: 4 }
name:  moss
cores: 4
> { name: moss, cores: 4 }.cores
4
```

A line is one or more statements separated by `;`. The prompt shows
the value of the last one. `#` starts a comment.

```msh
> let x = 6; $x * 7
42
> 1 + 1 # what follows a hash is ignored
2
```

## Values

Every value has exactly one type, and `type` names it.

| Type | Written | Notes |
|---|---|---|
| `int` | `42`, `-5`, `4kb` | 64-bit. A minus sign hard against a number is part of it, as an argument too: `round -2.5`. The suffixes `b`, `kb`, `mb`, `gb` multiply by powers of 1024. |
| `float` | `1.5`, `2e3` | A digit is needed on both sides of the point: `.5` and `5.` are not numbers. |
| `string` | `"hi there"`, or a bare word: `moss` | UTF-8. `len` counts characters, not bytes. |
| `bool` | `true`, `false` | |
| `nothing` | `null`, `nothing` | The absent value. Prints as nothing at all. |
| `list` | `[1, 2, 3]` | Any values, in order. |
| `record` | `{ name: moss, cores: 4 }` | Named fields, in the order written. |
| `table` | (made by commands) | A list of records that all have the same fields: rows and columns. |
| `function` | `fn [x] { $x + 1 }` | See [Functions](#functions). |
| `result` | `ok 5`, `err "no"` | See [When things fail](#when-things-fail). |
| `bytes` | `"hi" \| to-bytes` | Raw bytes, for data that is not text. |
| `shape` | `shape int` | A description of what a value must look like. See [Shapes](#shapes). |

```msh
> type 4kb
int
> 4kb
4096
> type 1.5
float
> type moss
string
> type [1, 2]
list
> type { a: 1 }
record
> type null
nothing
> "héllo" | len
5
> "héllo" | to-bytes | len
6
```

A fourth kind of value comes only from commands: a **handle**, which
stands for something the system holds for you, such as an open network
connection. It is released when the last value naming it is gone.

### Words and strings

A word that is not a number, a keyword or a variable is a string. That
is what lets you type `cat notes.txt` without quotes. Quotes are for
strings with spaces, or ones that would otherwise be read as something
else.

```msh
> [moss, "two words", notes.txt]
moss
two words
notes.txt
> "moss" == moss
true
> 1.2.3
1.2.3
```

There is one place a bare word is not a string: **at the start of a
statement it is a command's name.** So a string on a line by itself
needs its quotes.

```msh
> "hello"
hello
> hello
error: unknown command 'hello'
```

Inside double quotes, `$name` is replaced by that variable's value,
and `\n`, `\t`, `\"`, `\\` and `\$` are the escapes. A dot and a name
(or a number) hard against the variable reach into it: a record's
field, a list's item, as deep as the dots go.

```msh
> let who = moss; "hi $who!"
hi moss!
> let host = { name: moss, tags: [fast, small], disk: { free: 12 } }
> "$host.name has $host.disk.free GB free; first tag: $host.tags.0."
moss has 12 GB free; first tag: fast.
> "it costs \$5"
it costs $5
```

Whether a dot is a field is decided by the value, when the string is
made. After something that has no fields, a dot is just a dot, so a
file's name can be built the obvious way. A record that lacks the
field is an error, not a guess. For anything more than a field, such
as a calculation, make the string from parts.

```msh
> let name = notes; "$name.txt"
notes.txt
> "$host.nope"
error: no field 'nope'
> "there are " + (str (2 + 3)) + " of them"
there are 5 of them
```

Single quotes do not make strings.

### Nothing converts by itself

```msh
> 1 + "1"
error: cannot add a int and a string
> 1 == "1"
error: cannot compare a int with a string
> if 1 { "yes" }
error: if: condition is a int, not a bool
> "a" + (str 1)
a1
```

The conversions are commands, and the ones that can fail answer a
result:

```msh
> str 42
42
> int "42"
42
> echo (int "forty-two")
err not a number: forty-two
> float 3
3.0
> int 2.9
2
> round 2.5
3.0
> floor 2.9
2.0
> ceil 2.1
3.0
```

`null` is the one value that may be compared with anything: asking
whether something is absent is always a fair question.

```msh
> null == 1
false
> null == nothing
true
```

### Numbers

Two ints stay an int, and dividing them drops the remainder. A float
on either side makes the answer a float. Dividing by zero is an error
either way, and so is an int too large to hold: nothing wraps round.

```msh
> 9223372036854775807 + 1
error: the answer does not fit in an int
> 7 / 2
3
> 7 / 2.0
3.5
> 7 % 3
1
> 1 + 1.5
2.5
> 2 == 2.0
true
> 1 / 0
error: division by zero
```

### Variables

`let` gives a value a name, and `$name` reads it. Values never change:
there is no way to alter a list in place. `let` on a name that exists
gives the name a new value.

```msh
> let xs = [1, 2]
> let xs = $xs + [3]
> $xs
1
2
3
> $nope
error: unknown variable $nope
```

## Lists, records and tables

A list's items are reached by position, counting from zero, and a
record's fields by name. Both use a dot. `get` does the same in a
pipeline, for a field.

```msh
> let host = { name: moss, tags: [fast, small], disk: { free: 12, total: 64 } }
> $host.name
moss
> $host.tags.0
fast
> $host.disk.free
12
> $host | get name
moss
> $host | keys
name
tags
disk
> $host.nope
error: no field 'nope'
```

`+` joins two lists (or two strings). `merge` lays one record's fields
over another's.

```msh
> [1, 2] + [3]
1
2
3
> { a: 1, b: 2 } | merge { b: 3, c: 4 }
a: 1
b: 3
c: 4
```

A **table** is what a list of records is when they all have the same
fields. Commands such as `ls` and `ps` answer with tables, and the
verbs that work in columns treat a list of like records as one.

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files
name       kind  size
---------  ----  ----
notes.txt  file  27
big.bin    file  8192
sub        dir   0
> $files | get name
notes.txt
big.bin
sub
> $files.1
name: big.bin
kind: file
size: 8192
> $files | keys
name
kind
size
```

## Pipelines

`a | b` runs `a` and hands its value to `b` as `b`'s input. Each stage
is a command with its arguments, or an expression.

```msh
> $files | where size > 1kb
name     kind  size
-------  ----  ----
big.bin  file  8192
> $files | where kind == file | get name
notes.txt
big.bin
> $files | sort-by size --desc | select name size
name       size
---------  ----
big.bin    8192
notes.txt  27
sub        0
> $files | sort-by name | first 2 | get name
big.bin
notes.txt
> $files | len
3
```

### Choosing and arranging

| Verb | Input | What it answers |
|---|---|---|
| `where CONDITION` | list or table | The items for which the condition is true. In the condition a bare word that names a column is that column's value, and `$it` is the whole item. |
| `sort-by COLUMN [--desc]` | table | The rows in that column's order. |
| `select COLUMN...` | table or record | Only those columns or fields. |
| `get FIELD` | record or table | That field, or that column as a list. |
| `keys` | record or table | The field or column names. |
| `first [N]`, `last [N]` | list or table | The first or last item, or nothing when there is none; with a count, that many, as a list. |
| `reverse` | list or table | The same items, last first. |
| `len` | anything with a length | Characters of a string, items of a list, rows of a table. |

```msh
> [3, 1, 2] | where $it > 1
3
2
> [10, 20, 30] | first
10
> [10, 20, 30] | first 2
10
20
> [10, 20, 30] | last
30
> ([] | first) == null
true
> $files | select name | reverse
name
---------
sub
big.bin
notes.txt
```

### Doing something to every item

These take a function. A block in braces is the short way to write
one: inside it, `$it` is the item (and for `reduce`, `$acc` is the
running result).

| Verb | What it answers |
|---|---|
| `map F` | A list of what `F` made of each item. Records of one shape come back as a table. |
| `filter F` | The items for which `F` is true. |
| `reduce INIT F` | One value: start from `INIT`, and for each item replace it with `F`'s answer. |
| `any F`, `all F` | Whether `F` is true of at least one item, or of every one. |
| `find F` | The first item for which `F` is true, or nothing. |
| `range FROM TO` | The ints from `FROM` up to, not including, `TO`. Takes no input. |

```msh
> [1, 2, 3] | map { $it * 10 }
10
20
30
> range 0 6 | filter { $it % 2 == 0 }
0
2
4
> [1, 2, 3, 4] | reduce 0 { $acc + $it }
10
> $files | map { $it.size } | reduce 0 { $acc + $it }
8219
> $files | any { $it.size == 0 }
true
> $files | find { $it.kind == dir }
name: sub
kind: dir
size: 0
> $files | map { { name: $it.name, big: ($it.size > 1kb) } }
name       big
---------  -----
notes.txt  false
big.bin    true
sub        false
```

### Text

| Verb | What it answers |
|---|---|
| `lines` | A string's lines, as a list. |
| `split [SEPARATOR]` | A string cut at each separator; with none, at spaces. |
| `join [SEPARATOR]` | A list of strings as one string. |
| `echo WORDS...` | Its arguments as one string, with spaces between. |

```msh
> "one two three" | split
one
two
three
> "a,b,c" | split "," | join " and "
a and b and c
> [1, 2, 3] | map { str $it } | join ", "
1, 2, 3
> echo there are ($files | len) files
there are 3 files
```

`echo` does not print: it answers a string, and the prompt shows the
value of what you typed. That matters inside a loop or a function,
where a value that is not the last one is simply dropped.

### Parentheses

Parentheses run a pipeline and use its value in place: as an argument,
or in the middle of an expression.

```msh
> ($files | len) * 2
6
> "there are " + (str ($files | len))
there are 3
```

### Saving a value

`> path` at the end of a pipeline saves what it would have shown to a
file. It is `| save path` in another spelling, and like every file
command it is the shell's, not the language's: it works where there is
a filesystem to save to.

```msh
ls | where size > 1mb | get name > big-files.txt
```

## Making decisions

### if

The condition must be a `bool`. `else if` chains. An `if` is a value:
that of the branch it took, or nothing when it took none. So it can
stand alone, be the last thing in a function, or go wherever a value
is wanted.

```msh
> let size = 4kb
> if $size > 1mb { "huge" } else if $size > 1kb { "big" } else { "small" }
big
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
```

Remember that a bare word at the start of a statement is a command, so
a branch that is one word needs its quotes: `{ "big" }`, not `{ big }`.

### match

`match` compares a value against patterns, top to bottom, and is the
value of the first arm that fits. Like `if`, it can go anywhere a
value can. Reach for it when there are more than two cases, or when
the choice depends on what a value looks like inside.

```msh
> let kind = dir
> match $kind { file => "a file"; dir => "a folder"; _ => "something else" }
a folder
> let label = match $size { 0 => "empty"; _ => "has data" }; $label
has data
```

A pattern can be:

| Pattern | Fits |
|---|---|
| `_` | Anything. |
| `$name` | Anything, and names it for the arm's body. |
| a literal: `0`, `"x"`, `dir`, `true`, `null` | That value. |
| `[$a, $b]` | A list of exactly two items. |
| `[$head, ..$rest]` | A list of one or more; `$rest` is the others. `..` alone drops them. |
| `{ name: $n, size: 0 }` | A record with those fields (it may have more), where `size` is 0. `{ name }` is short for `{ name: $name }`. |
| `ok PATTERN`, `err PATTERN` | A result of that kind whose content fits. |

An arm may add a condition with `if`.

```msh
> match [1, 2, 3] { [] => "empty"; [$h, ..$t] => "starts with $h"; _ => "not a list" }
starts with 1
> match { name: sub, size: 0 } { { name: $n, size: 0 } => "$n is empty"; _ => "has data" }
sub is empty
> match 7 { $n if $n > 5 => "big"; _ => "small" }
big
```

A `match` must cover every case, and that is checked before it runs: a
`match` that could fall through is refused when it is read, not
discovered later. Usually the last arm is `_`.

```msh
> match 1 { 1 => "one" }
error: match: not exhaustive — add a `_ =>` arm
```

### for and while

```msh
> let total = 0; for f in $files { let total = $total + $f.size }; $total
8219
> let n = 0; while $n < 3 { let n = $n + 1 }; $n
3
```

Loops are for doing things with a side effect, one item at a time.
When the point is a new list, `map`, `filter` and `reduce` say it
better and are what the rest of the language is built to work with.

## Functions

`def` names a function. Its parameters go in square brackets, and its
value is the value of its last statement.

```msh
> def twice [x] { $x * 2 }
> twice 21
42
> def describe [f] { match $f { { kind: dir, name: $n } => "$n/"; { name: $n, size: $s } => "$n ($s bytes)"; _ => "?" } }
> $files | map { describe $it }
notes.txt (27 bytes)
big.bin (8192 bytes)
sub/
> twice 1 2
error: twice: 1 argument(s) expected, got 2
```

A function called in a pipeline gets the incoming value as `$in`.

```msh
> def big { $in | where size > 1kb | get name }
> $files | big
big.bin
```

### Functions are values

`fn` makes a function without naming it. It can be kept in a variable,
put in a record, or handed to a verb. A variable that holds a function
is called by writing it first.

```msh
> let inc = fn [x] { $x + 1 }
> $inc 41
42
> [1, 2, 3] | map $inc
2
3
4
> let tools = { double: (fn [x] { $x * 2 }) }
> $tools.double 4
8
> $inc
<fn fn [x]>
```

A function remembers the variables of the function that made it.

```msh
> def adder [n] { fn [x] { $x + $n } }
> let add5 = (adder 5)
> $add5 10
15
```

It finds *other functions and session variables by name when it runs*,
which is how two functions can call each other and how one can call
itself.

```msh
> def fact [n] { if $n < 2 { 1 } else { $n * (fact ($n - 1)) } }
> fact 10
3628800
```

A `let` inside a function is that function's own. It never changes a
variable outside.

```msh
> let k = 1
> def poke { let k = 99; $k }
> poke
99
> $k
1
```

## When things fail

A command that might fail answers a **result**: `ok` with a value, or
`err` with the reason. At the prompt an `ok` shows what it holds, and
an `err` says so.

```msh
> int "42"
42
> int "forty-two"
err not a number: forty-two
> type (int "42")
result
```

A result is not the value inside it. There are three ways to get at
it, and each says something different about failure.

**`match`: handle both.** Both arms are required.

```msh
> match (int "x") { ok $n => $n * 2; err $e => 0 }
0
> match (int "21") { ok $n => $n * 2; err $e => 0 }
42
> match (int "x") { ok $n => $n }
error: match: not exhaustive — no `err _ =>` arm
```

**`?`: pass the failure on.** After a result, `?` gives the value of
an `ok`. For an `err`, it ends the function it is in, and that `err`
is the function's answer. It is how a function says "if this fails, I
have failed".

```msh
> (int "5")? + 1
6
> def half [n] { if $n % 2 != 0 { err "odd" } else { ok ($n / 2) } }
> def quarter [n] { ok ((half (half $n)?)?) }
> echo (quarter 8) (quarter 6)
ok 2 err odd
```

At the prompt there is no function to return from, so an unhandled
`err` stops the line.

```msh
> (int "x")?
error: unhandled err not a number: x
```

**`try`: turn an error into a result.** Some failures are not results
but errors that stop the line: a type mismatch, a division by zero, a
command that could not run at all. `try` catches those and answers an
`err`. What already was a result passes through unchanged.

```msh
> 1 / 0
error: division by zero
> try { 1 / 0 }
err division by zero
> match (try { 1 / 0 }) { ok $v => $v; err $e => "caught: $e" }
caught: division by zero
> echo (try { 2 + 2 })
ok 4
```

You make results with `ok` and `err`. An `err` can hold any value: a
word, a message, a record with details.

## Shapes

A **shape** says what a value must look like. Shapes are optional:
write them where a wrong value should be caught at once, at the place
it came in, with a message that names it.

After a name in a `let` or a parameter list, `: SHAPE` checks the
value. After a parameter list, `-> SHAPE` checks what the function
answers.

```msh
> let n: int = 3
> let s: string = 5
error: let: s is 5, not string
> def area [w: int, h: int] -> int { $w * $h }
> area 3 4
12
> area 3 x
error: area: h is x, not int
```

| Shape | Fits |
|---|---|
| `int`, `float`, `string`, `bool`, `nothing`, `bytes`, `list`, `record`, `table`, `function`, `result`, `shape` | A value of that type. |
| `any` | Anything. |
| a word or a quoted string: `dir`, `"two words"` | Exactly that string. |
| `A \| B` | Either. `dir \| file` is a string that is one of two words; `int \| nothing` is an int that may be absent. |
| `[SHAPE]` | A list (or table) whose every item fits. |
| `{ name: string, size: int }` | A record with at least those fields, each fitting. Extra fields are allowed. |
| `ok SHAPE`, `err SHAPE` | A result of that kind. `ok int \| err string` is the usual pair. |
| `handle KIND` | A handle of that kind. |

```msh
> let p: { x: int, y: int } = { x: 1, y: 2, label: here }
> let p: { x: int, y: int } = { x: 1 }
error: let: p has no field 'y'
> let ks: [dir | file] = [dir, file, link]
error: let: ks[2] is link, not dir | file
```

A shape is itself a value. `shape` writes one, and `check` tests a
value against it, answering a result.

```msh
> let Point = shape { x: int, y: int }
> $Point
{ x: int, y: int }
> { x: 1, y: 2 } | check $Point
x: 1
y: 2
> echo ({ x: 1 } | check $Point)
err it has no field 'y'
```

A shape after a `match`'s subject makes the check on its arms exact:
every value the shape allows must be covered, and no `_` is needed to
say so.

```msh
> match dir: dir | file { dir => 1; file => 2 }
1
> match dir: dir | file | link { dir => 1; file => 2 }
error: match: the arms do not cover link
```

Every command has a **signature**: the shapes of its arguments, its
input and its answer. Arguments are checked against it before the
command runs, and its answer afterwards. `signature NAME` shows one.

```msh
> (signature first).input
list
> (signature first).params
name   shape  optional
-----  -----  --------
count  int    true
> (signature int).returns
ok int | err string
> [1, 2] | first "two"
error: first: count is two, not int
> "x" | reverse
error: reverse: input is x, not list
```

## Data: reading and writing values

`to-data` writes a value as text in the language's own notation, and
`from-data` reads it back. Numbers, strings, bools, `null`, lists and
records can be written this way. Functions, results, handles and bytes
cannot.

```msh
> { name: moss, tags: [a, b], port: 80 } | to-data
{name: moss, tags: [a, b], port: 80}
> "{ name: moss, port: 80 }" | from-data | get port
80
> $files | to-data | from-data | where size > 1kb | get name
big.bin
> (fn [x] { $x }) | to-data
error: to-data: a function is not data (functions, results, handles and bytes never are)
```

`from-data` reads values and nothing else. It never runs a command or
looks up a variable, so reading a file with it cannot do anything.
This is the notation of every configuration file on the system: the
same syntax as the language, with the part that acts left out.

`to-json` and `from-json` do the same for JSON.

```msh
> { name: moss, tags: [a, b] } | to-json
{"name":"moss","tags":["a","b"]}
> "{\"cores\": [1, 2]}" | from-json | get cores | len
2
```

## Modules

`use` reads a file of definitions and answers a record of what it
defined. Nothing is added to your session but the name you give that
record.

```msh
> let math = (use math)
> $math | keys
sum
product
max-of
min-of
mean
clamp
> [3, 1, 2] | $math.sum
6
> [1, 2] | $math.mean
1.5
> $math.clamp 15 0 10
10
```

`use NAME` finds a module in the program store: yours first, then the
system's. `use path/to/file.msh` reads that file. A module's functions
find each other inside the module, and cannot see or disturb your
session's names.

Two modules come with the system: `math` (above: `sum`, `product`,
`max-of`, `min-of`, `mean`, `clamp`) and `web`.

## Scripts

A script is a file of statements. The value of each top-level
statement is shown as it would be at the prompt, in order.

```msh
# greet.msh
def greet [who] { "hello, $who" }
greet moss
greet world
```

`source greet.msh` runs it in your session, so its definitions stay.
The system's own scripts (the login screen, the first-boot setup, the
desktop's applications) are msh files run by a program that gives the
script exactly the commands its unit was given the means for.

## Commands

Everything above is the language: it works anywhere, and can do no
harm, because it reaches nothing. What reaches the system is commands
such as `ls`, `cat`, `ps`, `fetch`, `wifi-join`, `update`. They are
not part of the language. They are supplied by the program running it,
each stands on a capability that program holds, and a script that is
run without the capability does not have the command.

At a shell, `help` lists the commands there are, and `signature NAME`
says what one takes and answers:

```msh
signature ls
```

## Every built-in, in one table

| Name | Kind | In one line |
|---|---|---|
| `let` | statement | Name a value. |
| `def` | statement | Name a function. |
| `if`, `else` | statement and expression | Choose by a bool. |
| `for`, `in` | statement | Once for each item. |
| `while` | statement | As long as a bool holds. |
| `match` | expression | Choose by pattern. |
| `fn` | expression | A function, as a value. |
| `try` | expression | An error as an `err`. |
| `shape` | expression | A shape, as a value. |
| `not`, `and`, `or` | operator | On bools. `and` and `or` stop as soon as the answer is known. |
| `true`, `false`, `null` | literal | |
| `ok`, `err` | verb | Make a result. |
| `echo` | verb | Arguments as one string. |
| `len` | verb | Length. |
| `first`, `last`, `reverse` | verb | Ends and order of a list. |
| `where`, `filter`, `find`, `any`, `all` | verb | Choosing items. |
| `map`, `reduce` | verb | Every item to a new list, or to one value. |
| `sort-by`, `select`, `get`, `keys`, `merge` | verb | Tables and records. |
| `range` | verb | A run of ints. |
| `lines`, `split`, `join` | verb | Text and lists of text. |
| `str`, `int`, `float`, `round`, `floor`, `ceil` | verb | Conversions. |
| `type` | verb | A value's type, as a string. |
| `check`, `signature` | verb | Shapes. |
| `to-data`, `from-data`, `to-json`, `from-json`, `to-bytes`, `from-bytes` | verb | Text and bytes. |
| `use` | verb | A module. |

The other operators are `+ - * / %` and `== != < <= > >=`. `*`, `/`
and `%` bind tighter than `+` and `-`, which bind tighter than the
comparisons, then `not`, `and`, `or`. A comparison cannot be chained:
`1 < 2 < 3` is refused.

## Known limits

- **Nothing prints from the middle.** There is no print statement in
  the language. A function or a loop yields one value, its last; a
  script shows the value of each top-level statement. A shell supplies
  `note` for a line on the console now.
- **Only a variable and its fields are replaced inside a string.**
  There is no way to put a calculation in one; join the parts with `+`.
- **A list of like records you write out is a list**, not a table,
  until a verb that works in columns is applied to it. It is shown,
  sorted and selected from as a table; `type` still says `list`.
- **There are no hexadecimal literals**, and no digit separators:
  `0x10` and `1_000` are words.
- **A user's own function has no `signature`** to ask for, though its
  shapes are checked when it is called.
- **`{}` is an empty block**, not an empty record.
- Strings are compared byte by byte: `"a" == "A"` is false, and order
  is not a language's alphabetical order.

## Dig deeper

- [The shell](shell.md): the prompt, the line editor, history,
  `run` and `install`, how a script becomes a program, the formatter
  and the linter, and the interpreter's memory.
- `lib/mshl.zig`: the whole language in one file, with its grammar at
  the top and its tests at the bottom.
- `lib/msh/`: the standard modules, written in the language.
- `boot/scripts/`: the system's own scripts, for longer examples.
