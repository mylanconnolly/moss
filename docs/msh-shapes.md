# msh: shapes

## In one breath

A **shape** says what a value must look like: an int, a string that is
one of three words, a list of records that each have a `name` and a
`size`. Shapes are optional. You write one where a wrong value should
be caught at once, at the place it came in, with a message naming what
was wrong, instead of three steps later as a puzzling error somewhere
else. They go on a `let`, on a function's parameters and its answer,
and on a `match`. Every built-in command has them too, which is how
`first "two"` is refused before `first` runs.

Shapes are checked when the line runs, against the actual value. msh
has no separate checking pass that could reject a script before it
starts.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## Where a shape goes

After a name in a `let`, `: SHAPE` checks the value being named:

```msh
> let n: int = 3
> let s: string = 5
error: let: s is 5, not string
> let port: int = "443"
error: let: port is "443", not int
```

After a parameter, it checks that argument on every call. After the
parameter list, `-> SHAPE` checks what the function answers:

```msh
> def area [w: int, h: int] -> int { $w * $h }
> area 3 4
12
> area 3 x
error: area: h is x, not int
> def label [n: int] -> string { $n }
> label 4
error: label: return is 4, not string
```

A parameter with no shape takes anything, and the two can be mixed.

The message names the function or `let`, then where in the value the
trouble is, however deep:

```msh
> let hosts: [{ name: string, ports: [int] }] = [{ name: a, ports: [80] }, { name: b, ports: [80, http] }]
error: let: hosts[1].ports[1] is http, not int
```

## The forms

| Shape | Fits |
|---|---|
| `int`, `float`, `string`, `bool`, `nothing`, `bytes`, `list`, `record`, `table`, `function`, `result`, `shape` | A value of that [type](msh-values.md#the-types). |
| `any` | Anything. |
| a word or a quoted string: `dir`, `"two words"` | Exactly that string. |
| `A \| B` | Whatever fits either. |
| `[SHAPE]` | A list, or a table, whose every item fits. |
| `{ name: SHAPE, ... }` | A record with at least those fields, each fitting. |
| `ok SHAPE`, `err SHAPE` | A [result](msh-errors.md) of that kind whose content fits. |
| `handle`, `handle KIND` | A handle, or one of that kind (`handle socket`). |
| `$Name` | A shape kept in a variable. |

### Types

A type's name fits values of exactly that type. An int is not a float
here, though the two mix freely in arithmetic:

```msh
> let n: int = 3.0
error: let: n is 3.0, not int
> let f: float = 3
error: let: f is 3, not float
> let f: float = 3.0
> let xs: list = [1, two, 3.0]
> let cb: function = fn [x] { $x }
```

### Words: a value that is one of a few

A word as a shape fits that exact string, so words joined by `|` are a
list of the allowed ones.

```msh
> let kind: dir | file = dir
> let kind: dir | file = link
error: let: kind is link, not dir | file
> def chmod [mode: read | write] { "set to ${mode}" }
> chmod write
set to write
> chmod execute
error: chmod: mode is execute, not read | write
```

### Either: `|`

`A | B` fits a value that fits either side. The usual uses are a value
that may be absent and the two sides of a result.

```msh
> let limit: int | nothing = null
> let limit: int | nothing = 10
> let limit: int | nothing = "ten"
error: let: limit is ten, not int | nothing
> let r: ok int | err string = (int "x")
> let r: ok int = (int "x")
error: let: r is err not a number: x, not ok int
```

### Lists

`[SHAPE]` fits a list all of whose items fit. An empty list fits any.

```msh
> let ports: [int] = [80, 443]
> let ports: [int] = [80, https]
error: let: ports[1] is https, not int
> let ports: [int] = []
> let grid: [[int]] = [[1, 2], [3, x]]
error: let: grid[1][1] is x, not int
> let mixed: [int | string] = [1, two]
```

### Records

A record shape names the fields that must be there. The record may
have others; they are not looked at. This is what makes shapes easy to
live with: a function says what it needs and takes anything that has
it.

```msh
> let p: { x: int, y: int } = { x: 1, y: 2 }
> let p: { x: int, y: int } = { x: 1, y: 2, label: here }
> let p: { x: int, y: int } = { x: 1 }
error: let: p has no field 'y'
> let p: { x: int, y: int } = { x: 1, y: up }
error: let: p.y is up, not int
> def name-of [thing: { name: string }] { $thing.name }
> name-of { name: moss, cores: 4 }
moss
> name-of { cores: 4 }
error: name-of: thing has no field 'name'
```

A table fits a list-of-records shape, row by row:

```msh
> let files: [{ name: string, size: int }] = [{ name: a.txt, size: 1 }, { name: b.txt, size: 2 }]
> let files: [{ name: string, size: int }] = [{ name: a.txt, size: 1 }, { name: b.txt }]
error: let: files[1] has no field 'size'
```

## Shapes are values

`shape` writes a shape as a value, so it can have a name and be used
in more than one place. A variable that holds a shape is used as
`$Name` wherever a shape goes.

```msh
> let Point = shape { x: int, y: int }
> $Point
{ x: int, y: int }
> type $Point
shape
> let origin: $Point = { x: 0, y: 0 }
> def dist2 [a: $Point, b: $Point] -> int { ($a.x - $b.x) * ($a.x - $b.x) + ($a.y - $b.y) * ($a.y - $b.y) }
> dist2 { x: 0, y: 0 } { x: 3, y: 4 }
25
> dist2 { x: 0, y: 0 } { x: 3 }
error: dist2: b has no field 'y'
```

`shape` takes one form. A `|` after it would be read as a pipe, so an
either-shape goes in parentheses:

```msh
> let Id = shape (int | string)
> $Id
int | string
```

### check: test a value yourself

`VALUE | check SHAPE` answers a result: `ok` with the value when it
fits, `err` with the reason when it does not. Use it on anything that
came from outside (a file, a web request, something a person typed),
where a wrong value is to be expected and handled, not a mistake.

```msh
> { x: 1, y: 2 } | check $Point
x: 1
y: 2
> echo ({ x: 1 } | check $Point)
err it has no field 'y'
> match ("{ x: 1, y: 2 }" | from-data | check $Point) { ok $p => $p.x + $p.y; err $e => 0 }
3
> def load-point [text] { let p = ($text | from-data | check $Point)?; ok $p }
> echo (load-point "{ x: 3, y: 4 }") (load-point "{ x: 3 }")
ok {x: 3, y: 4} err it has no field 'y'
```

## Shapes in a match

A `match` must cover every case, and ordinarily that means ending with
a `_` arm (see [match](msh-control.md#every-case-must-be-covered)).
With a shape after the value, the check is exact instead. First the
value is checked against the shape. Then the arms are checked against
it: every value the shape allows must be covered by some arm, and the
`match` is refused if one is not, whatever the value happens to be
this time.

```msh
> let kind = file
> match $kind: dir | file { dir => "a folder"; file => "a file" }
a file
> match $kind: dir | file | link { dir => "a folder"; file => "a file" }
error: match: the arms do not cover link
> match $kind: dir | link { dir => "a folder"; link => "a link" }
error: match: subject is file, not dir | link
```

So when a new word is added to the list, every `match` over it that
has not been taught the new word stops with a message that names it.

It works for bools, results and records as well as words:

```msh
> let on = true
> match $on: bool { true => "on"; false => "off" }
on
> let r = (int "5")
> match $r: ok int | err string { ok $n => $n; err $e => 0 }
5
> let f = { kind: dir, hidden: false }
> match $f: { kind: dir | file } { { kind: dir } => "d"; { kind: file } => "f" }
d
> match $f: { kind: dir | file, hidden: bool } { { kind: dir, hidden: true } => 1; { kind: file } => 2 }
error: match: the arms do not cover { kind: dir | file, hidden: bool }
```

The last is refused because a visible folder is allowed by the shape
and covered by no arm. A record shape is covered field by field, so a
`match` over two fields must cover every combination or end in `_`.

## Signatures

Every built-in verb, and every command a shell supplies, has a
**signature**: the shapes of its arguments, of its input, and of its
answer. The interpreter checks the arguments and input before the
command runs, which is where messages like these come from:

```msh
> [1, 2] | first "two"
error: first: count is two, not int
> "x" | reverse
error: reverse: input is x, not list
> int [1]
error: int: value is a list, not string | int | float | exact
> range
error: range: from expected
```

It also checks the command's answer against what the signature
promised, so a command cannot hand a script a value of the wrong
shape.

`signature NAME` answers a command's signature as a record, with the
shapes written out:

```msh
> signature first
name:    first
params:  <table: 1 rows>
rest:    
input:   list
returns: any
> (signature first).params
name   shape  optional
-----  -----  --------
count  int    true
> (signature first).input
list
> (signature first).returns
any
> (signature int).returns
ok int | err string
> (signature sort-by).rest
"--desc"
> (signature reduce).params
name  shape     optional
----  --------  --------
init  any       false
f     function  false
```

A parameter marked optional may be left out. `rest` is what may follow
the named parameters.

For a command that reaches the system, the signature spells out every
field of the answer and every reason it can fail. At a moss prompt:

```msh
(signature stat).returns
```

answers `ok { name: string, type: file | dir | symlink, size: int,
mtime: int } | err (denied | not_found | ...)`, which is exactly what a
`match` on `stat`'s answer has to cover. The same signature is the
synopsis at the top of each page of [the command
reference](commands/README.md).

## Known limits

- **Shapes are checked when they run.** A wrong shape deep in a
  function is found when that function is called with a wrong value,
  not when the script is loaded. [The linter](msh-tools.md) catches
  one case early: a `let` whose value is written out and is plainly
  the wrong type (`let x: int = "hi"`).
- **A record shape is open.** There is no way to say "these fields and
  no others".
- **`shape` takes one form**: `shape (a | b)` for an either-shape.
- **`shape` is a word the language keeps**, so a field or column of
  that name is reached with quotes: `get "shape"`.
- **A function you write has no `signature` to ask for**, and neither
  does `where`, whose argument is a condition and not a value.
  `signature` of a name that has none answers nothing.
- **`for` takes no shape** on its variable.
- A bare word or number as the value of a `match` with a shape
  (`match dir: dir | file`) is read by the interpreter but not by the
  tools' grammar. Put the value in a variable.

## Dig deeper

- [Decisions and loops](msh-control.md): `match` and its patterns.
- [When things fail](msh-errors.md): the results `check` answers.
- [The command reference](commands/README.md): every signature.
- `lib/mshl.zig`: `Shape`, `mismatch` (the check and its messages),
  `uncovered` (the coverage check for a `match`), `builtin_sigs`.
