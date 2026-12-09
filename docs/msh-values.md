# msh: values and types

## In one breath

Everything in msh is a **value**, and every value has exactly one
type: a number, a piece of text, a yes-or-no, a list, a record with
named fields, a table, and a few more. A value never changes once it
is made, and it never turns into another type by itself: `1` and `"1"`
are different things, and using one where the other is wanted is an
error that says so. This page is every type, how each is written, and
what the operators do with them.

Every example that begins with `>` is run by the test suite, and the
lines under it are what the interpreter printed. This is one page of
[the msh section](msh.md).

## The types

`type` names a value's type.

| Type | Written | Notes |
|---|---|---|
| `int` | `42`, `-5`, `4kb` | 64-bit, signed. |
| `float` | `1.5`, `2e3` | A double. |
| `string` | `"hi there"`, or a bare word: `moss` | UTF-8 text. |
| `bool` | `true`, `false` | |
| `nothing` | `null`, `nothing` | The absent value. |
| `list` | `[1, 2, 3]` | Any values, in order. |
| `record` | `{ name: moss, cores: 4 }` | Named fields, in the order written. |
| `table` | (made by commands and verbs) | Rows that all have the same columns. |
| `function` | `fn [x] { $x + 1 }` | See [Functions](msh-functions.md). |
| `result` | `ok 5`, `err "no"` | See [When things fail](msh-errors.md). |
| `bytes` | `"hi" \| to-bytes` | Raw bytes, for data that is not text. |
| `shape` | `shape int` | What a value must look like. See [Shapes](msh-shapes.md). |

```msh
> type 42
int
> type 1.5
float
> type moss
string
> type true
bool
> type null
nothing
> type [1, 2]
list
> type { a: 1 }
record
> type (fn [x] { $x })
function
> type (ok 1)
result
> type ("hi" | to-bytes)
bytes
> type (shape int)
shape
```

One more kind comes only from commands: a **handle**, which stands for
something the system holds for you, such as an open network connection
or a worker. `type` names its kind (`socket`, `worker`). It is released
when the last value naming it is gone, at the end of that statement.

## Numbers

### Ints

An int is a run of digits, with a minus sign hard against it for a
negative one. The suffixes `b`, `kb`, `mb` and `gb` multiply by powers
of 1024, in either case.

```msh
> 4kb
4096
> 2MB
2097152
> 1gb
1073741824
> -5 + 2
-3
> type 4kb
int
```

A minus sign hard against a number is the number's sign, which is
what lets a negative number be an argument. Hard against a variable or
a parenthesis it is the negative of that value. Subtraction is a minus
sign with a space on each side.

```msh
> 5 - 2
3
> round -2.5
-3.0
> [1, -1]
1
-1
> let n = 4
> -$n
-4
> -(1 + 2)
-3
> $n - -$n
8
```

An int can be written in sixteens, `0x` and then the digits, which is
how a device's bytes are written down. It is the same int either way.
There are no digit separators: `1_000` is a word, which is to say a
string, and so is a `0x` that hex digits do not follow.

```msh
> 0x7e
126
> 0xff + 1
256
> type 0x10
int
> type 1_000
string
> type 0xzz
string
```

### Floats

A float has a fraction or an exponent. A digit is needed on both sides
of the point. A float is always shown with its fraction, so that what
is printed reads back as a float.

```msh
> 1.5
1.5
> 2e3
2000.0
> 3.0
3.0
> 0.1 + 0.2
0.30000000000000004
> 1.0 / 3.0
0.3333333333333333
> 0.5kb
512.0
> type .5
string
```

### Bits

An int is 64 bits, and six operators work on them. They are words,
since `|` is the pipe, and like every operator they stand apart with
a space on each side.

| Operator | |
|---|---|
| `a bit-and b` | The bits set in both. |
| `a bit-or b` | The bits set in either. |
| `a bit-xor b` | The bits set in one and not the other. |
| `bit-not a` | Every bit turned over. |
| `a shift-left n` | The bits moved `n` places up: `a` times two, `n` times. |
| `a shift-right n` | The bits moved `n` places down. |

```msh
> 0xA5 bit-and 0x0f
5
> 0xA0 bit-or 0x05
165
> 0xff bit-xor 0x0f
240
> 0xA5 shift-right 4
10
> 1 shift-left 4
16
> let hi = 0x12; let lo = 0x34; ($hi shift-left 8) bit-or $lo
4660
> let flags = 0x05; ($flags shift-right 2) bit-and 1 == 1
true
```

`bit-and` and the shifts bind as `*` does, `bit-or` and `bit-xor` as
`+` does, and all of them tighter than a comparison. Brackets say it
without having to remember.

`bit-not` turns over all 64 bits, so `bit-not 0` is `-1`. For a byte,
mask what comes back: `(bit-not 0x0f) bit-and 0xff`. A shift is by 0
to 63 places. `shift-right` keeps the sign. `shift-left` that would
push a set bit off the top is an error, as any answer that does not
fit is.

```msh
> bit-not 0
-1
> (bit-not 0x0f) bit-and 0xff
240
> 1 shift-left 64
error: shift-left: 64 places; an int has 64 bits, so 0 to 63
> 1 bit-and 1.5
error: bit-and needs two ints, got a int and a float
```

For more than a flag or two, [`bits`](#bytes) cuts bytes into fields
by their widths, which reads better than shifting and masking.

### Arithmetic

`+ - * / %` work on numbers. Two ints make an int, and dividing them
drops the remainder (toward zero, and `%` keeps the sign of the left
side). A float on either side makes the answer a float.

```msh
> 7 / 2
3
> 7 / 2.0
3.5
> 7 % 3
1
> -7 / 2
-3
> -7 % 3
-1
> 1 + 1.5
2.5
> 2 * 3 + 4
10
> 2 * (3 + 4)
14
```

**An operator has a space on each side.** This goes for the
comparisons (`== != < <= > >=`) as well as the arithmetic. Without the
spaces the same characters are part of something else: `$n-1` is a
variable whose name is `n-1`, `2026-12-08` and `a/b` are words. So a
line that looks like arithmetic and is not spaced is refused, with a
message that says what to write, and is never quietly read as
something else.

```msh
> $n - 1
3
> $n-1
error: unknown variable $n-1 (to subtract from $n, put a space on each side of the `-`)
> $n*2
error: `*` needs a space on each side to be an operator: a * b
> $n >2
error: `>` needs a space on each side to be an operator: a > b
> $n > 2
true
> echo 2026-12-08 a/b 10-20
2026-12-08 a/b 10-20
```

Nothing wraps round and nothing becomes infinity. An int too large to
hold is an error, and so is dividing by zero.

```msh
> 9223372036854775807 + 1
error: the answer does not fit in an int
> 1 / 0
error: division by zero
> 1.0 / 0.0
error: division by zero
> 5 % 0
error: division by zero
```

### Converting between them

`int` drops a float's fraction. `float` makes a float of an int.
`round`, `floor` and `ceil` take a float to a float. Each of these that
can fail answers a [result](msh-errors.md).

```msh
> int 2.9
2
> int -2.9
-2
> float 3
3.0
> round 2.5
3.0
> round -2.5
-3.0
> floor 2.9
2.0
> ceil 2.1
3.0
> int "42"
42
> echo (int "forty-two")
err not a number: forty-two
> echo (float "1.5")
ok 1.5
> int (round 2.6)
3
```

## Strings

### Bare words and quotes

A word that is not a number, a keyword or a variable is a string. That
is what lets you type `cat notes.txt` without quotes. Quotes are for
strings with spaces or punctuation the language uses, and for words
that would otherwise be read as something else.

```msh
> [moss, "two words", notes.txt, 10.77.0.1, a/b/c]
moss
two words
notes.txt
10.77.0.1
a/b/c
> "moss" == moss
true
> type "42"
string
> type "true"
string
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

Single quotes do not make strings.

### Escapes

Inside double quotes, a backslash gives the next character a special
meaning: `\n` is a new line, `\t` a tab, `\"` a quote, `\\` a
backslash and `\$` a dollar sign (needed only before a `{` or a
letter, where a variable would begin).

```msh
> "one\ntwo"
one
two
> "say \"hi\""
say "hi"
> "it costs \$5"
it costs $5
> "a\\b"
a\b
```

### Putting a variable in a string

Inside double quotes, `${name}` is replaced by that variable's value.
Dots inside the braces reach into it: a record's field, a list's item,
as deep as they go.

```msh
> let who = moss; "hi ${who}!"
hi moss!
> let host = { name: moss, tags: [fast, small], disk: { free: 12 } }
> "${host.name} has ${host.disk.free} GB free; first tag: ${host.tags.0}."
moss has 12 GB free; first tag: fast.
> let n = 3; "there are ${n} of them"
there are 3 of them
> let on = true; "on: ${on}"
on: true
```

The braces say exactly where the name ends, so what comes after it is
simply the string's own text, whatever it is:

```msh
> let name = notes; "${name}.txt and ${name}-old and ${name}s"
notes.txt and notes-old and notess
> "${host.nope}"
error: no field 'nope'
> "${nope}"
error: unknown variable $nope
```

The braces are the only way. A `$` and a name without them is refused,
so that no string means one thing with braces and another without. A
`$` that begins no name is a dollar sign, and `\$` is one anywhere.

```msh
> "hi $who"
error: in a string a variable is written ${who}; for a dollar sign, \$
> "it costs $5, or \$who"
it costs $5, or $who
```

Only a variable and its fields go in the braces, by decision: a
string stays something that can be read at a glance. For a
calculation, name the answer first, or make the string from parts with
`+` and `str`:

```msh
> "there are " + (str (2 + 3)) + " of them"
there are 5 of them
```

### Joining, measuring, taking apart

`+` joins two strings. `len` counts characters, not bytes. `split`,
`lines` and `join` are on [the pipelines page](msh-pipelines.md#text).

```msh
> "hello" + " " + "moss"
hello moss
> "héllo" | len
5
> "héllo" | to-bytes | len
6
> "a,b,c" | split ","
a
b
c
```

A string is always valid UTF-8. Strings are compared byte by byte, so
capitals sort before small letters and `"a" == "A"` is false.

```msh
> "apple" < "banana"
true
> "Zebra" < "apple"
true
> "a" == "A"
false
```

## Bools

`true` and `false`. The comparisons make them, and `not`, `and` and
`or` combine them. `and` and `or` stop as soon as the answer is known.
Only a bool is a condition: there is no "truthy" value.

```msh
> 1 < 2
true
> not true
false
> true and false
false
> true or false
true
> 1 < 2 and 2 < 3
true
> if 1 { "yes" }
error: if: condition is a int, not a bool
> not 0
error: not: condition is a int, not a bool
```

## Nothing

`null` (also written `nothing`) is the absent value: what a command
answers when it has nothing to say, what `find` answers when nothing
fits, what an `if` with no `else` is when its condition is false. At
the prompt it prints as nothing at all.

`null` is the one value that may be compared with anything, because
asking whether something is absent is always a fair question.

```msh
> null
> null == nothing
true
> null == 1
false
> ([] | first) == null
true
> type null
nothing
> 1 + null
error: cannot add a int and a nothing
```

## Comparing

`==` and `!=` compare two values of the same type, and lists and
records piece by piece. `<`, `<=`, `>` and `>=` order numbers and
strings. An int and a float compare as numbers. Comparing two
different types is an error, not `false`.

```msh
> 2 == 2.0
true
> [1, 2] == [1, 2]
true
> { a: 1 } == { a: 1 }
true
> 1 == "1"
error: cannot compare a int with a string
> 1 < "2"
error: cannot order a int against a string
> true == 1
error: cannot compare a bool with a int
```

A comparison has a space on each side, like every operator, and
cannot be chained:

```msh
> 1 < 2 < 3
error: the statement has ended and something follows it; put a `;` or an operator between them
```

## Lists

A list is values in square brackets, separated by commas. The items
may be of any types, mixed. An item is reached with a dot and its
position, counting from zero.

```msh
> let xs = [10, 20, 30]
> $xs.0
10
> $xs.2
30
> $xs.3
error: index 3 out of range
> [1, two, 3.0, [4]] | len
4
> [] | len
0
> [[1, 2], [3, 4]].1.0
3
```

`+` joins two lists. Since values never change, "adding to a list" is
making a new one and giving it the old name.

```msh
> [1, 2] + [3]
1
2
3
> let xs = $xs + [40]; $xs | len
4
```

### Building a list or a string

A new list each time sounds as if adding an item must cost the whole
list, and written carelessly it does. Written in one of three ways it
costs the item, because the longer list starts in the same place as
the shorter and nothing that holds the shorter can tell:

- **A name that grows by itself**, in a loop or straight down:
  `let xs = $xs + [$x]`, `let text = $text + $line`.
- **What a function hands to its last call**:
  `gather ($n - 1) ($acc + [$n])`
  (see [recursion](msh-functions.md#recursion-and-its-limit)).
- **What `reduce` carries**, when the block ends by adding to it:
  `reduce [] { $acc + [$it] }`.

```msh
> def squares [n] { let out = []; for i in (range 0 $n) { let out = $out + [$i * $i] }; $out }
> squares 5
0
1
4
9
16
> range 0 5 | reduce "" { $acc + (str $it) }
01234
> def gather [n, acc] { if $n == 0 { $acc } else { gather ($n - 1) ($acc + [$n]) } }
> gather 4 []
4
3
2
1
```

Tens of thousands of items built these ways take a moment. In memory
a list built an item at a time costs, at its worst moment, three to
four times what it holds, since growing means copying to somewhere
larger: about 180 bytes for each short string. A line has 2 MB at a
shell and 1 MB in a script. Two names
that began as the same list still go their own ways:

```msh
> let a = [1, 2]; let b = $a + [3]; let c = $a + [4]; [$a, $b, $c]
[1, 2]
[1, 2, 3]
[1, 2, 4]
```

What still costs the whole list every time: adding at the front
(`[$x] + $xs`), a second name (`let ys = $xs + [$x]`, turn after
turn), a function of your own that does the adding for you, and
text built with `"${text}more"` where `$text + "more"` would do. Where
a verb says what is wanted (`map`, `filter`, `join`), it is shorter
and cheaper than any of these.

## Records

A record is named fields in braces. A field is reached with a dot and
its name, or with `get` in a pipeline. `keys` lists the names, and
`merge` lays one record's fields over another's.

```msh
> let host = { name: moss, tags: [fast, small], disk: { free: 12, total: 64 } }
> $host.name
moss
> $host.disk.free
12
> $host.tags.0
fast
> $host | get name
moss
> $host | keys
name
tags
disk
> $host.nope
error: no field 'nope'
> { a: 1, b: 2 } | merge { b: 3, c: 4 }
a: 1
b: 3
c: 4
```

A field's name is a bare word, and any word will do, the language's
own included. It cannot be quoted, so a name cannot have a space in it.
A record has one field of a name: writing the same name twice is
refused.

```msh
> { if: 1, let: 2 } | keys
if
let
```

`{}` is an empty block, not an empty record.

## Tables

A **table** is rows that all have the same columns. Commands such as
`ls` and `ps` answer with tables, and `map` over records makes one.
A list of records that all have the same fields is treated as a table
by everything that works in columns, and is shown as one.

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files
name       kind  size
---------  ----  ----
notes.txt  file  27
big.bin    file  8192
sub        dir   0
> $files.1
name: big.bin
kind: file
size: 8192
> $files.1.name
big.bin
> $files | get name
notes.txt
big.bin
sub
> $files | keys
name
kind
size
> $files | len
3
> type $files
list
> type ($files | map { { name: $it.name } })
table
```

`type` tells the two apart: what you write out is a `list`, and what
`map` makes of records, or a command answers, is a `table`. Nothing
else does. Both are shown the same way, and every verb takes either.

A row is a record, a column is a list. The verbs that choose rows and
columns are on [the pipelines page](msh-pipelines.md).

## Bytes

Bytes are for data that is not text: a file that is not UTF-8, a
network message. `to-bytes` makes bytes of a string, and `from-bytes`
makes a string of bytes when they are valid UTF-8, which is why it
answers a result. `+` joins bytes with bytes, and `len` counts them.
`to-ints` gives the bytes as a list of ints, 0 to 255, which is the
form to take them apart in, and `to-bytes` makes bytes of such a list.

```msh
> "hi" | to-bytes
<bytes: 2>
> "hi" | to-bytes | len
2
> "hi" | to-bytes | from-bytes
hi
> type ("hi" | to-bytes | from-bytes)
result
> (("a" | to-bytes) + ("b" | to-bytes)) | len
2
> "a" + ("b" | to-bytes)
error: cannot add a string and a bytes
> "hi" | to-bytes | to-ints
104
105
> [0x68, 0x69] | to-bytes | from-bytes
hi
```

A message from a device is bytes with a layout, and a list of ints is
what [`match`](msh-control.md#match) takes apart. Here a frame is a
mark (`0x7e`), a kind, and two bytes of reading:

```msh
> def reading [f] { match $f { [0x7e, 0x01, $hi, $lo] => ($hi * 256 + $lo); [0x7e, ..$rest] => 0; _ => -1 } }
> reading [0x7e, 0x01, 0x01, 0x2c]
300
> [0x7e, 0x01, 0x01, 0x2c, 0x7e, 0x02, 0, 9, 1, 2, 3, 4] | chunk 4 | map { reading $it }
300
0
-1
```

Fields are often narrower than a byte. `bits WIDTHS` cuts bytes (or
one int) into fields of the widths given, counted in bits from the top
of the first byte, and answers them as a list; the widths must come to
exactly the bits there are. Here the second byte is a kind and a
channel, four bits each, and the reading is sixteen:

```msh
> [0x7e, 0x1a, 0x01, 0x2c] | bits [8, 4, 4, 16]
126
1
10
300
> 0xA5 | bits [1, 1, 2, 4]
1
0
2
5
> def decode [f] { match ($f | bits [8, 4, 4, 16]) { [0x7e, 1, $chan, $value] => { chan: $chan, value: $value }; _ => { chan: -1, value: 0 } } }
> decode [0x7e, 0x1a, 0x01, 0x2c]
chan:  10
value: 300
> [0x7e, 1, 10, 300] | from-bits [8, 4, 4, 16]
126
26
1
44
```

`from-bits` is the other way, for the message going out. A field that
runs over several bytes is read with its high byte first. A device
that sends the low byte first has its bytes taken singly and joined
by hand: `($hi shift-left 8) bit-or $lo`.

[`chunk`](commands/chunk.md) cuts a list into lots of a size, and
[`recv-bytes`](commands/recv-bytes.md) is a connection's bytes as such
a list, taken as they arrive.

## Variables

`let` gives a value a name, and `$name` reads it. A name is letters,
digits and `_`, and may have hyphens inside it, as a command's name
may: `$max-size`, `$item-2`. `let` on a name that
exists gives the name a new value. The old value is not altered:
anything else that held it still has it.

```msh
> let a = [1, 2]
> let b = $a
> let a = $a + [3]
> $a | len
3
> $b | len
2
> $nope
error: unknown variable $nope
```

A `let` may say what the value must look like, which is checked on the
spot. That is a [shape](msh-shapes.md).

```msh
> let n: int = 3
> let s: string = 5
error: let: s is 5, not string
```

Where a variable can be seen (inside functions, loops and modules) is
on [the functions page](msh-functions.md#what-a-function-can-see).

## Showing a value

At the prompt and in a script, the value of each statement is shown.
`str` makes a string of any value, on one line, for building
messages.

| Value | Shown as |
|---|---|
| int, float, string, bool | Itself. A float keeps its fraction. |
| nothing | Nothing at all. |
| list | One item to a line. A list or a record inside it is written on its line: `[2, 3]`, `{a: 1}`. |
| record | One `name: value` to a line, the values lined up. |
| table, or a list of like records | Columns under a header. |
| `ok v` | What `v` is shown as. |
| `err e` | `err` and the reason. |
| function | `<fn …>` and its parameters. |

```msh
> str 42
42
> str [1, 2]
[1, 2]
> str { a: 1 }
{a: 1}
> (str null) == ""
true
> fn [x, y] { $x }
<fn fn [x, y]>
> ok 5
5
> err "no such thing"
err no such thing
```

Text for a person is made once, at the end. To write a value so it can
be read back as a value, use [`to-data`](msh-data.md).

## Known limits

- There are two kinds of number and nothing above them: no big
  integers, no exact decimals. An int and a float compared past 2^53
  lose precision, as doubles do.
- `nan` and infinity cannot be written and no operation makes them.
- No digit separators, and an int is shown in tens however it was
  written: there is no verb yet that shows one in sixteens or twos.
- The words `bit-and`, `bit-or`, `bit-xor`, `bit-not`, `shift-left`
  and `shift-right` are operators wherever a value could follow one,
  so as plain strings they are written in quotes.
- Strings compare byte by byte; there is no alphabetical order for a
  particular language.
- `{}` is an empty block. There is no way to write an empty record.
- A record's field name is a bare word: no spaces, no quotes.
- A string's characters cannot be reached by position (`"abc".0` is an
  error), and a list cannot be counted from its end; use `last`.
- A list of like records that you write out is a `list` to `type`,
  though it is shown and worked on as a table.
- There are no tuples, by decision: a record is the grouping.

## Dig deeper

- [Pipelines and verbs](msh-pipelines.md): what to do with lists and
  tables.
- [Data](msh-data.md): values written to files and read back.
- `lib/mshl.zig`: `Value`, and the tests named for each rule above.
