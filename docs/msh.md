# msh

## In one breath

msh is the language you type at a moss prompt and write scripts in. It
looks like a shell: a command, its arguments, a `|` to the next
command. But what travels down the pipe is not text to be cut apart
again. It is a **value**: a number, a list, a record with named fields,
a table. `ls? | where size > 1mb | sort-by size` works because `ls`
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

This section is the whole of it, a page for each part. Every example
in it that begins with `>` is run by the test suite against the real
interpreter, and the lines after it are what it printed, so a page
cannot say something the language does not do.

## The pages

**The language**

| Page | What it covers |
|---|---|
| [Values and types](msh-values.md) | Every type and how it is written: numbers (and exact numbers), strings and what goes inside them, bools, nothing, lists, records, tables, bytes; the operators; variables; how a value is shown. |
| [Pipelines and verbs](msh-pipelines.md) | How a pipeline is read, and every verb: `where`, `sort-by`, `select`, `get`, `first`, `map`, `filter`, `reduce`, the text verbs. |
| [Decisions and loops](msh-control.md) | `if` and `match` as values, every kind of pattern, how a `match` is checked for missed cases, `for` and `while`. |
| [Functions](msh-functions.md) | `def` and `fn`, the input `$in`, blocks, functions that make functions, what a function can and cannot see, recursion. |
| [When things fail](msh-errors.md) | Results (`ok` and `err`), and the three ways to open one: `match`, `?` and `try`. Errors, and how they differ. |
| [Shapes](msh-shapes.md) | Saying what a value must look like, on a `let`, a function or a `match`; shapes as values and `check`; every command's signature. |
| [Data](msh-data.md) | Values written as text and read back: `to-data` and `from-data`, the notation of every settings file; JSON; bytes. |
| [Modules](msh-modules.md) | `use`, the two modules that come with the system, and writing your own. |

**Using it**

| Page | What it covers |
|---|---|
| [At the prompt](msh-shell.md) | Where a prompt comes from and what each can reach, the keys, history and its search, completion, the startup script, `help`. |
| [Scripts and programs](msh-scripts.md) | A script as a program: what it is given and so which commands it has, running one at boot, windows, workers. |
| [Tools](msh-tools.md) | The formatter, the linter, the language server, and the grammar editors use. |
| [Commands](commands/README.md) | Every command, a page each. `help NAME` at a prompt shows the same page. |

[The shell](shell.md), in the section on how moss is built, is the
program behind the prompt: what it holds, how it runs a program, and
how the interpreter keeps its memory.

## A first look

A line is a command with its arguments, or a calculation. The prompt
shows the value of what you typed.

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

`let` names a value and `$name` reads it. `;` separates statements on
a line, and `#` starts a comment. ([Values and types](msh-values.md))

```msh
> let x = 6; $x * 7
42
> let who = moss; "hello, ${who}" # a variable inside a string
hello, moss
```

`|` hands a value to the next command. A list of records with the same
fields is a table, and the verbs work on its columns.
([Pipelines and verbs](msh-pipelines.md))

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files
name       kind  size
---------  ----  ----
notes.txt  file  27
big.bin    file  8192
sub        dir   0
> $files | where size > 1kb | get name
big.bin
> $files | sort-by size --desc | select name size | first 2
name       size
---------  ----
big.bin    8192
notes.txt  27
> $files | map { $it.size } | reduce 0 { $acc + $it }
8219
```

Nothing converts by itself. The conversions are commands.

```msh
> 1 + "1"
error: cannot add a int and a string
> 1 + (int "1")?
2
> "there are " + (str ($files | len)) + " files"
there are 3 files
```

A number is an int or a float, and a float is a double: `0.1 + 0.2` is
not `0.3`. Where a sum must be right, an **exact number** is kept
exactly, as a fraction of whole numbers of any size, with the same
operators. It is made from text, never from a float, since a float is
not the decimal it was written as.
([Exact numbers](msh-values.md#exact-numbers), and [Exact
arithmetic](arithmetic.md) for how it works and how to read an answer)

```msh
> 0.1 + 0.2
0.30000000000000004
> (exact "0.1") + (exact "0.2")
0.3
> (exact 1) / 3 * 3 == 1
true
```

`if` and `match` choose, and each is a value.
([Decisions and loops](msh-control.md))

```msh
> let n = ($files | len)
> if $n > 2 { "many" } else { "few" }
many
> match $files.2 { { kind: dir, name: $name } => "${name} is a folder"; _ => "a file" }
sub is a folder
```

`def` names a function. Called in a pipeline, it gets the value before
the `|` as `$in`. ([Functions](msh-functions.md))

```msh
> def twice [x] { $x * 2 }
> twice 21
42
> def names { $in | get name }
> $files | where kind == file | names
notes.txt
big.bin
```

A command that can fail answers `ok` with its value or `err` with the
reason, and `match`, `?` and `try` are how you say what happens then.
([When things fail](msh-errors.md))

```msh
> int "42"
42
> int "forty-two"
err not a number: forty-two
> match (int "forty-two") { ok $n => $n; err $e => 0 }
0
> def half-of [text] { let n = (int $text)?; ok ($n / 2) }
> echo (half-of "10") (half-of "ten")
ok 5 err not a number: ten
```

A shape says what a value must be, and a wrong one is caught where it
comes in. ([Shapes](msh-shapes.md))

```msh
> def area [w: int, h: int] -> int { $w * $h }
> area 3 4
12
> area 3 x
error: area: h is x, not int
```

A value can be written as text and read back, in the notation every
settings file on the system uses. ([Data](msh-data.md))

```msh
> { name: moss, tags: [a, b] } | to-data
{name: moss, tags: [a, b]}
> "{ name: moss, port: 80 }" | from-data | get port
80
```

`use` brings in a module as a record of its functions.
([Modules](msh-modules.md))

```msh
> let math = (use math)
> [3, 1, 2] | $math.sum
6
```

## Commands and the language

Everything above is the language: it works anywhere, and can do no
harm, because it reaches nothing. What reaches the system is commands
such as `ls`, `cat`, `ps`, `fetch`, `wifi-join`, `update`. They are
not part of the language. They are supplied by the program running it,
each stands on a capability that program holds, and a script that is
run without the capability does not have the command.

So the same line can mean different things in different places. At the
system's console `ls` lists the whole system volume; in a user's
session it lists their home, because that is the filesystem that
shell was given; in a script that was given no filesystem, `ls` is an
unknown command. [At the prompt](msh-shell.md) and [Scripts and
programs](msh-scripts.md) say what each place has.

A command that touches the system answers a result, so it is opened
with `?` before a verb works on it:

```msh
ls? | where size > 1mb | sort-by size --desc | get name
```

At a shell, `help` lists the commands there are, `help NAME` shows a
command's page, and `signature NAME` answers what it takes and
answers as a value.

## Every built-in, in one table

| Name | Kind | In one line |
|---|---|---|
| `let` | statement | Name a value. [Values](msh-values.md#variables) |
| `def` | statement | Name a function. |
| `if`, `else` | statement and expression | Choose by a bool. |
| `for`, `in` | statement | Once for each item. |
| `while` | statement | As long as a bool holds. |
| `match` | expression | Choose by pattern. |
| `fn` | expression | A function, as a value. |
| `try` | expression | An error as an `err`. |
| `shape` | expression | A shape, as a value. |
| `not`, `and`, `or` | operator | On bools. `and` and `or` stop as soon as the answer is known. |
| `bit-and`, `bit-or`, `bit-xor`, `bit-not`, `shift-left`, `shift-right` | operator | On the [bits of an int](msh-values.md#bits). |
| `bits`, `from-bits` | verb | Bytes as fields of given widths, and back. |
| `true`, `false`, `null` | literal | |
| `ok`, `err` | verb | Make a result. |
| `echo` | verb | Arguments as one string. |
| `len` | verb | Length. |
| `first`, `last`, `reverse` | verb | Ends and order of a list. |
| `where`, `filter`, `find`, `any`, `all` | verb | Choosing items. |
| `map`, `reduce` | verb | Every item to a new list, or to one value. |
| `each`, `eager` | verb | Every item for what is done to it; a list [made now](msh-pipelines.md#when-the-work-is-done). |
| `sort-by`, `select`, `get`, `keys`, `merge` | verb | Tables and records. |
| `sort`, `uniq`, `group-by` | verb | A list in order; each item once; rows gathered by a column. |
| `take-while`, `skip-while` | verb | The items before, or from, the first that fails a test. |
| `collect` | verb | A list of results as one result. |
| `range` | verb | A run of ints, with an end or without. |
| `lines`, `split`, `join` | verb | Text and lists of text. |
| `str`, `int`, `float`, `round`, `floor`, `ceil` | verb | Conversions. |
| `type` | verb | A value's type, as a string. |
| `check`, `signature` | verb | Shapes. |
| `to-data`, `from-data`, `to-json`, `from-json`, `to-bytes`, `from-bytes`, `to-ints` | verb | Text and bytes. |
| `chunk` | verb | A list so many items at a time. |
| `use` | verb | A module. |

The other operators are `+ - * / %` and `== != < <= > >=`, each with
a space on each side; a `-` hard against a value is its negative. `*`, `/`
and `%` bind tighter than `+` and `-`, which bind tighter than the
comparisons, then `not`, `and`, `or`. A comparison cannot be chained:
`1 < 2 < 3` is refused.

## Known limits

Each page ends with the limits of its own part. The ones most often
met:

- **Nothing prints from the middle.** There is no print statement in
  the language. A function or a loop yields one value, its last; a
  script shows the value of each top-level statement. A shell supplies
  `note` for a line on the console now.
- **Only a variable and its fields go inside `${...}` in a string**,
  by decision. For a calculation, name it first or join the parts
  with `+`.
- **No `break`, `continue` or `return`**, by decision: `if` and
  `match` are values, `?` leaves with an `err`, and `find`,
  `take-while` and `collect` stop a pipeline early.
- **A function takes a fixed number of arguments.**
- **`{}` is an empty block**, not an empty record.
- Strings are compared byte by byte: `"a" == "A"` is false, and order
  is not a language's alphabetical order.

## Dig deeper

- [The shell](shell.md): the program around the language, and the
  interpreter's memory.
- `lib/mshl.zig`: the whole language in one file, with its grammar at
  the top and its tests at the bottom.
- `lib/msh/`: the standard modules, written in the language.
- `boot/scripts/`: the system's own scripts, for longer examples.
