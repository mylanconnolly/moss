# msh: modules

## In one breath

A module is a file of definitions that other scripts can use. `use`
reads the file and answers a **record** of what it defined: each
function and each top-level variable, under its name. You give that
record a name of your own and reach into it with a dot. Nothing else
is added to your session, so two modules can never tread on each
other's names, or on yours.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## Using one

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
> [4, 9, 2] | $math.max-of
9
```

`use math` answers a record. Its fields are functions, and a function
in a record is called by writing it first, like any function held in a
variable: with arguments (`$math.clamp 15 0 10`), or after a `|` when
it works on its input (`[3, 1, 2] | $math.sum`).

```msh
> $math
sum:     <fn sum []>
product: <fn product []>
max-of:  <fn max-of []>
min-of:  <fn min-of []>
mean:    <fn mean []>
clamp:   <fn clamp [x, lo, hi]>
> type $math
record
> type $math.sum
function
```

Because it is an ordinary record, everything that works on values
works on a module. A function can be taken out and given a short name,
and then called by that name alone:

```msh
> let sum = $math.sum
> [10, 20] | sum
30
> [[1, 2], [3, 4]] | map { $it | $math.mean }
1.5
3.5
```

Until you do that, the module's functions are not commands. Their bare
names mean nothing in your session:

```msh
> product
error: unknown command 'product'
> [1, 2] | mean
error: unknown command 'mean'
```

## Where a module is found

`use` takes one of two things.

**A name**, with no `/` and no `.msh`: `use math`. The module is looked
for in the program store: your own first (the `img/` folder of your
home), then the system's. The standard modules live in the system's.

**A path to a file**: `use lib/report.msh`, `use data/m.msh`. The file
is read from the filesystem the script was given, relative to its top
like any other path.

```msh
let report = (use lib/report.msh)
$report.weekly "2026-12"
```

A script that runs as a program can only `use NAME` if it was given a
store to look in; see [Scripts and programs](msh-scripts.md).
`install NAME` copies a module from the system's store into your own.

## The modules that come with the system

### math

Arithmetic over lists.

| Function | Input | Arguments | Answers |
|---|---|---|---|
| `sum` | a list of numbers | | Their sum. `0` for an empty list. |
| `product` | a list of numbers | | Their product. `1` for an empty list. |
| `max-of`, `min-of` | a list | | The largest or smallest, or nothing for an empty list. |
| `mean` | a list of numbers | | Their average, always a float. `0.0` for an empty list. |
| `clamp` | | `x`, `lo`, `hi` | `x`, or the nearer bound when it is outside them. |

```msh
> [1, 2, 3] | $math.sum
6
> [1.5, 2.5] | $math.sum
4.0
> [2, 3, 4] | $math.product
24
> [] | $math.sum
0
> ([] | $math.max-of) == null
true
> [b, a, c] | $math.min-of
a
> [1, 2, 4] | $math.mean
2.3333333333333335
> $math.clamp -5 0 10
0
```

`sum` and `product` keep the kind of number they are given: ints stay
ints and floats stay floats.

### web

Downloading, built on the `fetch` command. It needs a script that was
given the network.

| Function | Arguments | Answers |
|---|---|---|
| `save` | a URL, a path | Downloads the page into the file, as it arrives and never whole in memory, following redirects. Answers the final URL and the number of bytes. |
| `head` | a URL | Asks for the page's headers only. |
| `text` | a URL | Fetches the page and answers its body as text. |

Each answers a [result](msh-errors.md), and a reply of 400 or above is
an `err`.

```msh
let web = (use web)
($web.text "https://example.org/")? | lines | first 5
($web.save "https://example.org/big.iso" downloads/big.iso)?
```

## Writing one

A module is a script whose top-level `def`s and `let`s are what it
offers. Everything at the top level is in the record `use` answers.

```msh
# lib/shapes.msh — areas of things
let pi = 3.14159

def square [side] { $side * $side }

def circle [r] { $pi * (square $r) }

def describe [kind, size] {
  match $kind {
    square => "a square of area " + (str (square $size))
    circle => "a circle of area " + (str (circle $size))
    _ => "an unknown thing"
  }
}
```

```msh
let shapes = (use lib/shapes.msh)
$shapes.circle 2.0
$shapes.pi
$shapes.describe square 3
```

Three things are true of the functions in a module:

- **They find each other by bare name.** `circle` calls `square`, and
  reads `$pi`, with no prefix. Inside the file it is one program.
- **They cannot see your session.** A module's function reads the
  module's own names, never the variables or functions of whoever used
  it. What it needs from you, it takes as an argument or as its input.
- **They cannot change your session.** Nothing a module does adds or
  alters a name of yours. The only thing that reaches you is the
  record.

A module may `use` other modules, up to eight deep. A module that uses
itself is refused.

Statements at the top level other than `def` and `let` run once, when
the module is used. Keep a module to definitions: a file whose purpose
is to *do* something is a [script](msh-scripts.md).

A module's functions are kept alive by whoever holds them. When the
last value that came from a module is gone, the whole module is
released.

### Checking and formatting

[The linter](msh-tools.md) treats a file's top-level names as things
it offers, so it does not report them as unused, and it does report a
function that reads a name that is defined nowhere. The system's own
modules are in `lib/msh/` in the source tree, and are tested by the
same suite as the language.

## Known limits

- **There is no way to bring all of a module's names into your
  session at once.** It is `$math.sum`, or a `let` per function. This
  is by design: there is no shared namespace for two modules to
  collide in.
- **A module cannot keep anything private.** Every top-level name is in
  the record.
- **`use` reads the file each time it is called.** Two `use math` give
  two separate copies; nothing is shared between them.
- **Only two modules come with the system**, `math` and `web`.
- **`let` cannot take several names out of a record at once.** Use
  `match (use math) { { sum, mean } => ... }` or a `let` each.
- A name is looked up in the stores the program holds. A script run as
  a system unit has none unless its unit file gives it one, and then
  `use NAME` fails with `use: cannot read NAME`.

## Dig deeper

- [Functions](msh-functions.md): what a function can see.
- [Scripts and programs](msh-scripts.md): giving a script a store.
- [Filesystems and views](filesystem.md#programs-are-files-in-a-store):
  the program store.
- `lib/msh/math.msh`, `lib/msh/web.msh`: the standard modules, short
  enough to read.
- `lib/mshl.zig`: `use`, and the scope each module gets.
