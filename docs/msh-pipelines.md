# msh: pipelines and verbs

## In one breath

A pipeline is commands joined by `|`. Each one answers a value, and
the next receives it as its input. Because what moves is a value and
not text, the commands in the middle can be small and general: one
keeps the rows that fit a condition, one sorts by a column, one picks
columns, one does something to every item. These are the **verbs**,
and they are part of the language, so they work the same on a table
from `ls`, a list you typed, or the answer of a web request.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## How a pipeline is read

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | where kind == file | sort-by size --desc | get name
big.bin
notes.txt
```

`a | b` runs `a`, then runs `b` with `a`'s value as its **input**.
Each stage is one of:

- **a command with its arguments**: `sort-by size --desc`. The first
  word is the command's name, the rest are its arguments, separated by
  spaces. An argument is a word, a number, a string, a variable, a
  list, a record, a block in braces, or anything in parentheses.
- **a value or a calculation**: `$files`, `[1, 2, 3]`, `1 + 2`. That is
  how most pipelines start. Later in a pipeline, such a stage has what
  came down the pipe as `$in`: see [the piped value](#the-piped-value-in).
- **a function you hold in a variable**: `$f`, or `$f 1 2` with
  arguments. See [Functions](msh-functions.md).

A statement ends at the end of the line or at a `;`. The prompt shows
the value of the last stage.

```msh
> [3, 1, 2] | len
3
> [3, 1, 2] | len | str | len
1
> 1 + 2 | str
3
```

### The piped value: $in

A command gets what came down the pipe as its input, without being
told. Anything else in a stage reaches it by name, as `$in`: a
calculation, an `if`, a `match`, a string, a record, or a command's
own arguments.

```msh
> 5 | $in + 1
6
> [1, 2, 3] | if ($in | len) > 2 { "many" } else { "few" }
many
> 404 | match $in { 200 => "ok"; 404 => "not found"; _ => "other" }
not found
> "moss" | "hello, ${in}!"
hello, moss!
> 5 | { value: $in, double: $in * 2 }
value:  5
double: 10
> 5 | $in * 2 | $in + 1
11
```

Each stage's `$in` is the value of the stage before it. A stage that
does not mention `$in` is simply its own value, whatever came before:

```msh
> 5 | 7
7
```

In a command's arguments it is the same value the command is getting
as its input, which is occasionally what is wanted twice:

```msh
> [3, 1, 2] | echo the first of ($in | len) is $in.0
the first of 3 is 3
```

Inside a function, `$in` is the function's own input, and a block
given to `map` or `filter` is a function: there, the item is `$it`.

### Parentheses: a pipeline as a value

Parentheses run what is inside them and stand for its value. Use them
to give a pipeline's answer to a command as an argument, or to use it
in the middle of an expression.

```msh
> ($files | len) * 2
6
> echo there are ($files | len) files
there are 3 files
> $files | where size > (1kb * 4) | get name
big.bin
```

Without them, the arguments of a command are just words:

```msh
> echo 1 + 2
1 + 2
> echo (1 + 2)
3
```

### Input or argument

Most verbs work on their input. A few that take one value also accept
it as an argument, so both of these are the same:

```msh
> [1, 2, 3] | len
3
> len [1, 2, 3]
3
> 42 | str
42
> str 42
42
```

A verb's [signature](msh-shapes.md#signatures) says what its input and
arguments must be, and a wrong one is refused before the verb runs:

```msh
> "a b" | reverse
error: reverse: input is "a b", not list
> [1, 2] | first two
error: first: count is two, not int
```

## Choosing rows and items

### where

`where CONDITION` keeps the items for which the condition is true.
Inside the condition, and only there, **a bare word that names a
column is that column's value** in the row being looked at. `$it` is
the whole row, or the item when the input is a plain list.

```msh
> $files | where size > 1kb
name     kind  size
-------  ----  ----
big.bin  file  8192
> $files | where kind == file and size < 1kb
name       kind  size
---------  ----  ----
notes.txt  file  27
> $files | where $it.size == 0 | get name
sub
> [3, 1, 2] | where $it > 1
3
2
```

The condition must come to a bool. A variable or a parenthesised
calculation may stand on either side.

```msh
> let limit = 100
> $files | where size > $limit | get name
big.bin
> $files | where name
error: where: condition is a string, not a bool
```

A word that is not a column is the string it always is, which is why
`kind == file` compares the `kind` column with the word `file`.

### first and last

With no count, `first` and `last` answer one item, or nothing when
the list is empty. With a count they answer a list of up to that many.

```msh
> [10, 20, 30] | first
10
> [10, 20, 30] | last
30
> [10, 20, 30] | first 2
10
20
> [10, 20, 30] | last 2
20
30
> [10, 20, 30] | first 99 | len
3
> ([] | first) == null
true
> $files | first
name: notes.txt
kind: file
size: 27
```

### find, any, all

These take a function, usually written as a block in braces, in which
`$it` is the item.

```msh
> $files | find { $it.kind == dir }
name: sub
kind: dir
size: 0
> ($files | find { $it.size > 1gb }) == null
true
> $files | any { $it.size == 0 }
true
> $files | all { $it.size > 0 }
false
> [] | all { $it > 0 }
true
```

`find` answers the first item that fits, or nothing. `all` of an empty
list is true: nothing in it fails.

### take-while and skip-while

`take-while F` keeps the items for as long as `F` is true and stops at
the first for which it is not. `skip-while F` is the rest: everything
from that item on. Neither asks about the items after the stop. This
is how a pipeline stops early.

```msh
> [1, 2, 5, 1] | take-while { $it < 3 }
1
2
> [1, 2, 5, 1] | skip-while { $it < 3 }
5
1
> "one two stop three" | split | take-while { $it != stop }
one
two
```

## Arranging

### sort-by

`sort-by COLUMN` puts a table's rows in that column's order, smallest
first, and `--desc` reverses it. Numbers sort as numbers and strings
byte by byte.

```msh
> $files | sort-by size
name       kind  size
---------  ----  ----
sub        dir   0
notes.txt  file  27
big.bin    file  8192
> $files | sort-by name --desc | get name
sub
notes.txt
big.bin
> $files | sort-by nope
error: sort-by: no column 'nope'
```

### sort

`sort` puts a plain list in order: numbers as numbers, strings byte by
byte. `--desc` reverses it. A table has no order of its own and is
sorted by a column, with `sort-by`.

```msh
> [3, 1, 2] | sort
1
2
3
> [pear, apple, fig] | sort --desc
pear
fig
apple
> $files | get name | sort
big.bin
notes.txt
sub
> [1, two] | sort
error: sort: the list holds a int and a string, which have no order
```

### uniq

`uniq` keeps the first of each item and drops the repeats, leaving the
order as it was. On a table it drops rows that repeat an earlier row
in every column.

```msh
> [1, 2, 1, 3, 2] | uniq
1
2
3
> $files | get kind | uniq
file
dir
```

### group-by

`group-by COLUMN` gathers the rows that share that column's value. It
answers a table with a row for each value: the value, `count` (how
many rows had it), and `rows` (those rows, as a table).

```msh
> $files | group-by kind
kind  count  rows
----  -----  ---------------
file  2      <table: 2 rows>
dir   1      <table: 1 rows>
> $files | group-by kind | select kind count
kind  count
----  -----
file  2
dir   1
> ($files | group-by kind).0.rows
name       kind  size
---------  ----  ----
notes.txt  file  27
big.bin    file  8192
> $files | group-by kind | map { { kind: $it.kind, bytes: ($it.rows | get size | reduce 0 { $acc + $it }) } }
kind  bytes
----  -----
file  8219
dir   0
```

### reverse

```msh
> [1, 2, 3] | reverse
3
2
1
> $files | reverse | get name
sub
big.bin
notes.txt
```

### select, get and keys

`select` keeps the named columns of a table, or fields of a record.
`get` takes one column out as a list, or one field out as its value.
`keys` answers the names.

```msh
> $files | select name size
name       size
---------  ----
notes.txt  27
big.bin    8192
sub        0
> $files | get size
27
8192
0
> { name: moss, cores: 4, ram: 8 } | select name ram
name: moss
ram:  8
> { name: moss, cores: 4 } | get cores
4
> $files | keys
name
kind
size
> $files | select nope
error: select: no column 'nope'
```

### merge

`merge` lays the fields of the record given as its argument over the
record that is its input: fields in both take the argument's value,
and new ones are added at the end.

```msh
> { a: 1, b: 2 } | merge { b: 3, c: 4 }
a: 1
b: 3
c: 4
> $files | map { $it | merge { big: ($it.size > 1kb) } }
name       kind  size  big
---------  ----  ----  -----
notes.txt  file  27    false
big.bin    file  8192  true
sub        dir   0     false
```

## Doing something to every item

### map

`map F` answers a list of what `F` made of each item. When every
answer is a record with the same fields, the list is a table.

```msh
> [1, 2, 3] | map { $it * 10 }
10
20
30
> $files | map { $it.name }
notes.txt
big.bin
sub
> $files | map { { name: $it.name, kb: $it.size / 1024 } }
name       kb
---------  --
notes.txt  0
big.bin    8
sub        0
```

Where a block is written, a function in a variable or a named function
will do as well:

```msh
> let double = fn [x] { $x * 2 }
> [1, 2, 3] | map $double
2
4
6
> def shout [s] { $s + "!" }
> [a, b] | map { shout $it }
a!
b!
```

### filter

`filter F` keeps the items for which `F` answers true. It is `where`
for when the test is a function rather than a condition on columns.

```msh
> range 0 6 | filter { $it % 2 == 0 }
0
2
4
> $files | filter { $it.size > 1kb } | get name
big.bin
```

### reduce

`reduce INIT F` boils a list down to one value. It starts with `INIT`,
and for each item calls `F` with `$acc` as the value so far and `$it`
as the item; what `F` answers is the value so far for the next one.

```msh
> [1, 2, 3, 4] | reduce 0 { $acc + $it }
10
> $files | map { $it.size } | reduce 0 { $acc + $it }
8219
> [3, 9, 4] | reduce 0 { if $it > $acc { $it } else { $acc } }
9
> [a, b, c] | reduce "" { $acc + $it }
abc
> [] | reduce 0 { $acc + $it }
0
```

### range

`range FROM TO` answers the ints from `FROM` up to, but not including,
`TO`. It takes no input, so it starts a pipeline. Without `TO` it has
no end, and the pipeline takes what it wants of it.

```msh
> range 0 3
0
1
2
> range 1 4 | map { $it * $it }
1
4
9
> range 1 | map { $it * $it } | take-while { $it < 30 }
1
4
9
16
25
> range 3 0
error: range: from 3 to 0 is backwards
```

### each

`each F` calls `F` for every item, for what `F` does, and answers
nothing. It is `map` when the answers are not wanted: a file written
for each row, a message sent for each line.

```msh
> [1, 2, 3] | each { $it * 2 }
> type ([1, 2, 3] | each { $it * 2 })
nothing
```

### eager

`eager` has the whole list made, there and then, and passes it on. It
is for the rare pipeline that must finish one stage's work before the
next begins.

```msh
> range 0 5 | map { $it * $it } | eager | first 2
0
1
```

## When the work is done

A pipeline is pulled from its end. `range`, `map`, `filter`, `where`,
`take-while`, `skip-while`, `chunk`, `uniq` and `first N` do no work
when they run:
each hands on a list still to be made, and the stage that wants items
asks for them one at a time. So only what is asked for is made:

```msh
> range 0 | map { $it * $it } | first 3
0
1
4
> range 0 | filter { $it % 7 == 3 } | first
3
> range 0 | find { $it * $it > 50 }
8
```

The first of those squares three numbers, though the range has no end.
Each item goes the whole way down the pipeline before the next one
starts, and is given back when it is done with. That is what lets a
pipeline over something large (every line of a long file from
[`read-lines`](commands/read-lines.md), a range of a hundred million)
run in the memory one item takes, as long as it
ends in something that does not keep them all: `reduce`, `each`,
`len`, `find`, `any`, `all`, `join`, `last`, `sort | first N`, a
`for`.

### What it costs

Memory, almost nothing: one item at a time, whatever the length.

Time, a little for every item at every step. Asking for the next item
is cheap. A step that calls a function (`map`, `filter`, `where`,
`reduce`, `each`) calls it once an item, and that call is most of the
cost. On the machine moss is built on a million items through one such
step take about a fifth of a second, and a million only counted take
a thirtieth; a Raspberry Pi is slower.

So it matters what an item is. A file's lines
([`read-lines`](commands/read-lines.md)) and a connection's
([`recv-lines`](commands/recv-lines.md)) are one item a line. A
connection's bytes ([`recv-bytes`](commands/recv-bytes.md)) are one
item a byte, which is right for a message with a layout and wrong for
a megabyte that is only being passed along:
[that page](commands/recv-bytes.md#which-to-use) says which to use
when. And where one verb can do what a function would (`len` for a
`reduce` that counts, `join` for one that glues), the verb does it
without the calls.

The list is made, all of it and once, when it stops being piped: when
`let` binds it to a name, when it is put in a list or a record,
passed as an argument, compared or added to, or shown at the prompt.
From then on it is a list like any other. `type` says `list` before
and after.

```msh
> let squares = (range 0 4 | map { $it * $it })
> $squares.2
4
> type (range 0 4 | map { $it * $it })
list
```

Three things follow.

- **What a function does to an item happens when the item is asked
  for.** `$files | map { rm $it.name } | first 5` removes five files.
  When every one must be done, say so: `each` when the answers are
  not wanted, `eager` when they are. [`mshlint`](msh-tools.md) warns
  of a `map` that does something in front of a stage that stops.
- **Two stages take turns.** In `xs | map { A } | map { B }` the first
  item goes through `A` and `B` before the second goes through `A`.
- **A function whose last statement is a pipeline hands it on still
  to be made**, so functions can be stages:

```msh
> def evens [] { range 0 | filter { $it % 2 == 0 } }
> def doubled [] { $in | map { $it * 2 } }
> evens | doubled | first 3
0
4
8
```

Inside such a function `$in` is the list still to be made. Reading it
twice walks it twice, and does its work twice. A connection is the one
source that cannot be walked again: asked a second time,
[`recv-lines`](commands/recv-lines.md) goes on from where it stopped.

## Text

`lines` cuts a string at each line end. `split` cuts it at each
separator, or at each space when none is given. `join` makes one
string of a list of strings, with the separator between them if one is
given. `len` counts characters.

```msh
> "one\ntwo\nthree" | lines
one
two
three
> "one two three" | split
one
two
three
> "a,b,c" | split ","
a
b
c
> "a,b,c" | split "," | join " and "
a and b and c
> [a, b, c] | join
abc
> "one two three" | split | map { $it | len }
3
3
5
```

`join` takes strings only, so other values are made strings first:

```msh
> [1, 2, 3] | join ", "
error: join: input[0] is 1, not string
> [1, 2, 3] | map { str $it } | join ", "
1, 2, 3
```

`echo` answers its arguments as one string with spaces between. It
does not print. It answers a string, and the prompt shows the value of
what you typed; inside a function or a loop, a value that is not the
last one is simply dropped.

```msh
> echo hello moss
hello moss
> echo there are ($files | len) files
there are 3 files
> (echo a b c) | split | len
3
```

## Results in a pipeline

A command whose outcome the system decides (a file that may not be
there, a server that may not answer) does not answer a value but a
[result](msh-errors.md): `ok` with the value, or `err` with the
reason. A verb wants the value, so the result is opened with `?`
first, which passes an `err` on instead of going further:

```msh
ls? | where size > 1mb | get name
(cat notes.txt)? | lines | first 3
```

Here the interpreter has no files, so `int`, which also answers a
result, shows the same thing:

```msh
> (int "42") + 1
error: cannot add a result and a int
> (int "42")? + 1
43
> ["1", "2", "3"] | map { (int $it)? } | reduce 0 { $acc + $it }
6
```

## Saving what a pipeline made

`> path` at the end of a pipeline saves what would have been shown to
a file. It is `| save path` in another spelling, and like every file
command it is supplied by the shell, not the language: it works where
there is a filesystem to save to.

```msh
ls? | where size > 1mb | get name > big-files.txt
ls? | to-data > listing.msh
```

The first saves text for a person. The second saves the value itself,
which [`from-data`](msh-data.md) reads back.

## The verbs, in one table

| Verb | Input | Arguments | Answers |
|---|---|---|---|
| `where` | list or table | a condition | The items that fit. |
| `filter` | list or table | a function | The items for which it is true. |
| `find` | list or table | a function | The first such item, or nothing. |
| `take-while`, `skip-while` | list or table | a function | The items before, or from, the first that fails. |
| `collect` | list of results | | One result: [`ok` with all, or the first `err`](msh-errors.md#many-results-at-once-collect). |
| `any`, `all` | list or table | a function | A bool. |
| `first`, `last` | list or table | an optional count | One item or nothing; with a count, a list. |
| `reverse` | list or table | | The items, last first. |
| `sort-by` | table | a column, `--desc` | The rows in order. |
| `sort` | list | `--desc` | The items in order. |
| `uniq` | list or table | | Each item once. |
| `group-by` | table | a column | A row for each value: the value, `count`, `rows`. |
| `select` | table or record | columns | Only those. |
| `get` | table or record | a column or field | The column as a list, or the field. |
| `keys` | table or record | | The names. |
| `merge` | record | a record | Both records' fields. |
| `map` | list or table | a function | What it made of each item. |
| `each` | list or table | a function | Nothing: it is for what the function does. |
| `eager` | list or table | | The same list, made now. |
| `chunk` | list or table | a size | The items that many at a time, each lot a list. |
| `reduce` | list or table | a start value, a function | One value. |
| `range` | | from, and to or no end | A list of ints. |
| `len` | string, list, table, bytes | | A count. |
| `lines`, `split` | string | `split`: a separator | A list of strings. |
| `join` | list of strings | a separator | A string. |
| `echo` | | anything | A string. |
| `str`, `int`, `float` | a value | or as an argument | [Conversions](msh-values.md#converting-between-them). |
| `type` | | a value | The type's name. |

Each has a page of its own in [the command reference](commands/README.md),
and `help where` at a prompt shows it.

## Known limits

- **`sort-by` and `group-by` take one column.** Sorting by two is two
  sorts, the less important first: a sort keeps equal items in the
  order they came.
- **A block sees `$it`, and in `reduce` `$acc`, and nothing more is
  passed.** For a function of two things, write `fn [a, b] { … }`.
- **`split` with no separator cuts at every single space**, so two
  spaces together leave an empty string between them.
- **A bare word is a column only inside `where`.** `sort-by`, `select`
  and `get` take a column's name as a word, which looks the same but
  is a string; a column name anywhere else is just that string.
- There is no way to run two stages at the same time. An item goes
  through the stages one after another.
- **Some verbs need every item, and hold them**: `sort` and `sort-by`
  (unless `first N` follows, when only the best N are kept),
  `group-by` (its answer is every row), `reverse`, `select`, `get`,
  `collect`, and anything a host supplies. `uniq` holds one of each
  different item, and `last` only what it answers. A shell also bounds
  how long a list may be made whole
  ([`limits`](commands/limits.md), a million items at a prompt).
- **`cat` and `open` read a file whole**, as one string. For a file
  too large for that, [`read-lines`](commands/read-lines.md) answers
  its lines as they are asked for, and
  [`recv-lines`](commands/recv-lines.md) and
  [`recv-bytes`](commands/recv-bytes.md) what a connection sends.

## Dig deeper

- [Values and types](msh-values.md): what flows through.
- [Functions](msh-functions.md): what a block is, and `$in`.
- [When things fail](msh-errors.md): results, `?`, `match`, `try`.
- [The command reference](commands/README.md): a page per verb.
- `lib/mshl.zig`: the verbs are in `callBuiltin`, their signatures
  beside them.
