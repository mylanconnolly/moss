# Tools for writing msh

## In one breath

Four tools help with writing [msh](msh.md) on the computer you build
moss on. A **grammar** lets an editor colour a `.msh` file and see
its structure. **mshfmt** lays a file out the one agreed way.
**mshlint** reads a file and says what the interpreter would only
have said when the line ran: a variable that was never set, a `match`
that misses a case, a misspelt key in a unit file. **mshls** is a
language server: it puts all of that inside an editor as you type.

The linter reads msh with the interpreter's own parser, through a
library (`lib/lint.zig`) that moss's Editor runs too, so what it says
is about the program the interpreter would run. The grammar and the
formatter are a second description of the syntax, held to the first by
the tests. All of them treat scripts, unit files and settings files
alike, because those are all the same notation (see
[Data](msh-data.md)).

The four are host programs, built with the rest of the tree, and the
repository's own tests hold every `.msh` file in it to them. Inside
moss, the Editor gives the linter's findings as you type (see [the
desktop guide](desktop.md#editor)).

## How it works

### Two readings of one syntax

```mermaid
flowchart TD
  M["lib/mshl.zig\nthe interpreter's parser"] --> LL["lib/lint.zig\nscopes, bindings, rules"]
  LL --> L["mshlint\nfiles, modules, unit files"]
  LL --> K["the Editor's checker\n(inside moss)"]
  L --> S["mshls\ndiagnostics, hover, definition,\nsymbols, completion"]
  G["tools/tree-sitter-mshl/grammar.js\nthe syntax, for editors"] -- "tree-sitter generate" --> P["src/parser.c\ngenerated, and committed"]
  P --> E["an editor:\nhighlighting and structure"]
  P --> T["tools/mshtree.zig\nthe parser, for the formatter"]
  T --> F["mshfmt\nlayout"]
  F --> S
```

The linter is the lint library (`lib/lint.zig`) on the interpreter's
own parser in `lib/mshl.zig`, which is what decides what a line
means: the parser hands it every node with the bytes it came from
(`mshl.parseSpans`). The same library runs in the Editor's checker
inside moss, where no C runtime is.

The grammar is a [tree-sitter](https://tree-sitter.github.io/)
grammar, for editors on the host and for the formatter. It is a second
description of the language, written to make the parser's decisions:

- a stage that begins with a bare word is a command and its
  arguments; one that begins with a variable followed by arguments
  calls the function in that variable; anything else is an
  expression;
- `where` takes an expression;
- statements are separated by a newline or `;`, never by standing
  next to each other;
- an `if` is a statement and also an expression, so `let x = if ...`
  parses;
- a `.` hard against a value is a field (`$m.double`) even though a
  word may begin with one (`cat .hidden`);
- inside a string, `${name}` with its dotted fields
  (`"${r.status}"`) is one interpolation, and a `$` without braces is
  text;
- a variable's name may have a `-` inside it (`$first-arg`), so
  `$a-1` is one name and subtraction has its spaces;
- a record's key carries its colon (`name:`), and so does a name
  before a shape (`let x: int`).

What keeps the two descriptions from drifting is the tree: the
grammar's corpus tests are parses recorded from the language's
examples, and the formatter and the linter are run over every `.msh`
file under `boot/` and `lib/msh/` by the tests, so a file the
interpreter runs and the grammar cannot read fails the build.

### mshfmt: the formatter

`mshfmt` rewrites a file's spacing and leaves its decisions alone.

It **keeps** where you broke lines, your blank lines (at most one in a
row), your comments where they stood, and the inside of every string.

It **sets** one space between tokens; none just inside `( )` and
`[ ]`; a space just inside `{ }`; `key: value`; spaces round operators
and `|`; two spaces of indentation for each level of nesting; and no
spaces at the end of a line.

In a record written one field to a line, the values of neighbouring
one-line fields are lined up:

```msh
{
  image:     shell
  essential: true
  give: [
    { tag: console, unit: uart }
  ]
}
```

A field that spans lines, a blank line or a comment ends the run, and
fields that share a line are never aligned.

```
mshfmt FILE...          rewrite each file in place
mshfmt --check FILE...  change nothing; exit 1 and name any file that would change
mshfmt --stdin          read standard input, write the result to standard output
```

A file that does not parse is left exactly as it was and reported.
Formatting is checked, over the whole tree, to be stable (formatting
a formatted file changes nothing) and harmless (the result parses to
the same tree as the original).

### mshlint: the linter

```
mshlint FILE...
mshlint --stdin [NAME]
```

Each finding is one line, `path:line:col: message`, and the exit
status is 1 if there was any. `NAME` gives standard input a path, for
the messages and for the checks that depend on where a file lives.

A finding is an **error** when the line would fail if it ran, and a
**warning** when it would run but probably not as meant. Each has a
rule's name (`mshls` gives it as the diagnostic's code), and a rule
says nothing when it cannot be sure: a missed problem costs less than
a false one.

| Rule | Kind | What it finds |
|---|---|---|
| syntax | error | A file that does not parse, and where: the interpreter's own refusals, each with the bytes it is about. Among them, because the parser refuses them: a record key given twice, a `match` with no shape that is not exhaustive, a parameter named twice, a `def` named with one of the language's own words, a comparison chained (`a < b < c`), `$x` in a string without braces, an operator without its spaces. The other rules wait for a file that parses. |
| unbound | error | `$x` that nothing binds: no `let x`, parameter, `for x`, pattern, or implicit name (`$it`, `$in`, `$acc`, `$req`, and the script's `$args`) in any enclosing scope. |
| used-before-let | error | `$x` before its `let` in the same scope, its own `let`'s value included (`let x = $x + 1` with no `x` before it). |
| let-shape | error | A literal that cannot be what its `let` says: `let x: int = "hi"`. Only a literal against a single plain type. |
| unreachable-arm | error | A `match` arm that an earlier arm always takes first: one after a catch-all, the same literal twice, an `ok 5` after `ok _`. |
| match-uncovered | error | `match v: S { ... }` whose arms do not cover `S`, when `S` is written out (no `$shape`); the message is the interpreter's, `the arms do not cover symlink`. |
| arity | error | A function of the file's own given the wrong number of arguments; a verb of the language given too few or too many. |
| input-twice | error | A verb that takes its value from the pipe or as an argument, given both: `"x" \| len 3`. |
| argument-kind | error | A literal that cannot be what the verb's parameter is: `first "two"`, `map 5`. |
| no-such-word | error | `return`, `break` or `continue` used as a command: the language has none of them. |
| unused | warning | A `let` or a parameter inside a function that nothing reads. A name that starts with `_` is meant unused. |
| shadows-builtin | warning | A `def` whose name is a built-in's. |
| duplicate-key | warning | The same key twice in a record pattern or a record shape. |
| lazy-effect | warning | A `map`, `filter` or `skip-while` whose block does something, feeding a stage that stops early. |
| endless-range | warning | A `range` with no end that is asked for whole. |
| too-deep | warning | The program nests deeper than the lint follows (256 levels of its tree, as a long chain of operators makes): it stopped there. |
| unit | error or warning | In a unit file, by the unit table init reads it with: a key init does not read, a value of the wrong kind or outside its set, a give with nothing to give. An error where init refuses the unit file (or the give fails), a warning where it reads on without that part. |

Some of these need saying more exactly.

**Scopes.** A function's body is a scope. A block under `if`, `for`,
`while`, `try` or a `match` arm is not: it binds in the scope round
it, as it does when it runs. Order matters only within one scope:
`def f { $x }` may be written above `let x`, because `f` runs later,
so a name bound anywhere in an enclosing scope counts. A `let` inside
an `if` binds the name for what follows, though the `if` may not have
run: the lint cannot know, and says nothing.

**Names from outside.** What runs a script binds `$args` (the words
after its path) and the pipeline's `$in`; a block argument gets `$it`,
`reduce`'s block `$acc`, a `serve` handler `$req`. These count as
bound everywhere. A script sourced at a prompt also sees the session's
own names, which the lint cannot see: such a script is reported as
using names it does not bind.

**Strings.** A variable inside a string is a use of it. For a dotted
one, `"${r.status}"`, the variable is `r`; the fields are not checked.

**Unused.** Inside a function (a `def`, a `fn`, a block argument), a
`let` or a parameter nothing reads is a warning. A function handed to
something that calls it with a fixed number of arguments (a page's
`view: fn [state] { ... }`, `reduce`'s block) may not need them all:
name the one it does not need with a leading `_` (`fn [_state, ev]`).
A file's top-level `let`s are what a module exports (see
[Modules](msh-modules.md)), so they are never reported. A name the
file calls as a command (`f 1` where `let f = fn ...`) is read by it.

**Calls.** The lint knows how many arguments a function takes when
the function is a `def` in the same file that nothing else in its
scope binds again, and what a verb of the language takes from the
language's own signatures (the ones `signature NAME` shows). It says
nothing about a host's command (the command index carries no
signatures, and which commands a script has depends on what runs it),
a function from a module, or a name bound with `let`: those it cannot
see the shape of. A literal is checked only where it cannot be right
whatever else is true: quoted text where a count goes, a number or
text where a function goes.

**Match.** The parser itself refuses a `match` without a shape that is
not exhaustive (it needs an unguarded catch-all, `_` or `$name`, or
both `ok _` and `err _`, or both `true` and `false`). With a shape
written out, `match $t: dir | file | link { ... }`, which arms cover it
is decidable before it runs, and the lint asks the interpreter's own
rule: a word needs its literal, `bool` both literals, `result` both
sides, a record shape record patterns that cover each of its cases.
With a `$shape` in it, it is known only where the match runs, and
nothing is said. An arm is unreachable after an unguarded catch-all,
after an unguarded arm with the same literal, or after an unguarded
`ok _` (or `err _`) when it is an `ok` (or `err`) too; an arm with an
`if` never takes another's place.

**An endless range.** `range 5` counts from 5 without end, and a
pipeline takes what it wants of it. Asked for whole it never
finishes: the warning is for a `range` with one argument whose
pipeline has no `first`, `take-while`, `find`, `any` or `all`, or has
one only after a verb that wants every item (`range 0 | sort | first
3`). It is not given when the pipeline is what a function answers,
since whoever calls the function may take only some; when a `for`
walks it, which is a loop that is meant to go on; or when a stage is
a command the lint does not know, or not a command at all.

**A block that does something.** A pipeline is
[pulled from its end](msh-pipelines.md#when-the-work-is-done), so
`map` runs its block only for the items that are asked for. `$files |
map { rm $it.name } | first 5` removes five files. That is reported
when the block calls a command that changes something and a later
stage stops early (`first`, `find`, `any`, `all`, `take-while`), with
only stages that pass items on between them. The same holds for the
block of a `filter` or a `skip-while`. It is not reported when
something that takes every item comes first (`eager`, `sort`, `len`,
a `let`), or for `each`, which always does them all. The commands
that count as changing something are the system's own, by name:
`write`, `append`, `save`, `rm`, `mkdir`, `mv`, `ln`, `send`,
`udp-send`, `close`, `note`, `sync`, `start`, `stop`, `run`,
`install`, `notify`, `share`, `unshare`, `passwd`, `update`,
`wifi-join`, `wifi-leave`, `wifi-forget`, `net-configure`,
`dispatch`, and a `>` redirect. A function of the file's own that
calls one counts, and so does a module's, called as `$m.name` where
`let m = (use …)` is in scope: the module's file is read and the
function looked into. A program's own command that the lint has not
heard of does not count.

A module is looked for on disk the way a program would find it, as
nearly as a tool can tell. What is written after `use` is a path in
the view a program is given, or a bare name the store resolves; so
for a path, every folder from the linted file's own upward is tried
as the view's top (`boot/` for `boot/scripts/x.msh`), and for a bare
name `lib/msh/NAME.msh` under each. A module that is not found is
not an error here and is simply not looked into. Only the function's
own body and the module's other functions it calls are read. A
function reached through a name is followed one step: `let f =
$m.tidy` or `let f = fn [x] { rm $x }`, then `$f $it` or `f $it`.
Inside moss (the Editor) no module is read.

**What it does not find.** These would run wrong or fail, and the
lint says nothing of them today:

- A wrong type that is not a literal: `"a" + $n`, a condition that
  is not a bool. Nothing is known of a variable's type.
- A literal with a value that cannot be right: `chunk 0`, `first -1`,
  `range 3 0`.
- A field a record does not have, even a record written out a line
  above.
- An unknown command. Any word may be a host's command, so a typing
  mistake in a command's name is found when it runs.
- A `for`'s variable or a pattern's name that nothing reads, and a
  function that is never called.
- A function that reads `$in` twice, which walks a pipeline twice.
- A function handed in as an argument and called there: what it does
  is not followed into the function it was given to.
- A function whose last statement is a pipeline with a block that
  does something, when it is the caller that stops early.

**Unit files.** A file under `conf/units/`, `conf/session/` or
`conf/sessiongui/` must be one record, and is checked against the unit
table (`shared/units.zig`), the one init reads its keys through:

- a key init does not read, at the top level or in a record (`give:`,
  `restart:`, `budget:`, `certify:`, `app:`), with the nearest key it
  does read when one is close: init ignores a key it does not know, so
  without this check `imgae: shell` is a unit that quietly never
  starts (`app:` is stricter: init refuses the unit file);
- a value of the wrong kind (`essential: yes`), or outside the closed
  set its key takes: an image, a capability tag, a grant, a boot
  profile, a device kind, a display (`flip`, `firmware`);
- what init refuses or leaves out of the combinations: a unit file
  with no `image`, a give with no `tag` or nothing to give, a give key
  read only beside another (`pin` beside `unit`, `ro` beside `fs` or
  `session`), a second source in one give, `words` with no `script`,
  more than 20 gives, an `app:` missing a required key or too long for
  its record, `hypervisor` granted in a session.

What makes init refuse the file (or a give fail when the unit starts)
is an error; what it reads on without is a warning. The Editor checks
a unit file the same way, by its folder, from the same table.

### mshls: the language server

`mshls` speaks the Language Server Protocol over standard input and
output. An editor that starts it for `.msh` files gets:

- **diagnostics** as you type: the linter's findings, errors as
  errors and warnings as warnings, each with its rule as the code;
- **hover** on a `$name` or a command's name: the `let` line that
  bound it, a `def`'s header, what an implicit name such as `$it` is,
  or a built-in's signature; in a unit file, on a key, the unit
  table's line for it;
- **go to definition**: from a use to its binding;
- **document symbols**: the file's `def`s and `let`s;
- **completion**: by where the cursor is, from the same library the
  Editor and the shell use (`lib/complete.zig`): where a command
  starts, the language's words, the file's functions and every
  command with its family and its page's summary; after `$`, the
  names in scope there; typing `$` asks for it. In a unit file (by its
  folder, as the linter takes it) the keys of the record the cursor is
  in and the words a key takes, from the unit table;
- **formatting**: the whole document through `mshfmt`.

It keeps each open file whole and analyses it again on every change.
A script is small, and that is cheap.

### Building and setting up

mshfmt, and mshls (which formats with it), need the tree-sitter
runtime library on the host: `brew install tree-sitter` on macOS, the
distribution's `tree-sitter` package on Linux, or `-Dtree-sitter=PREFIX`
to say where it is (a prefix with `include/` and `lib/`). mshlint
needs nothing but the tree.

| Command | Does |
|---|---|
| `zig build fmt` | Builds `zig-out/bin/mshfmt`. |
| `zig build lint` | Builds `zig-out/bin/mshlint`. |
| `zig build ls` | Builds `zig-out/bin/mshls`. |
| `zig build fmt-test` | The formatter's tests, then `mshfmt --check` over every `.msh` under `boot/` and `lib/msh/`. |
| `zig build lint-test` | The linter's tests, then the linter over the same files, which must be clean. |
| `zig build ls-test` | The server's tests: it is driven one message at a time, with no editor. |

Run `zig build fmt-test lint-test ls-test` after changing any `.msh`
file, the grammar, or the keys a unit file may have.

The grammar's generated parser is committed, so building the tools
and loading the grammar into an editor need no tree-sitter command
line. Changing the grammar does: `tree-sitter generate` and
`tree-sitter test` in `tools/tree-sitter-mshl/`, as its README says.

Editor configuration for Helix and Neovim is in `tools/README.md`:
the server's command, `mshfmt --stdin` as the formatter, and where
the grammar and its highlight queries go.

Inside moss there is no tree-sitter: the Editor application colours a
`.msh` document from the interpreter's own lexer (`mshl.LineTokens`,
see [the desktop guide](desktop.md#editor)), so what it shows as a
string, a comment or a variable is what `msh` will read as one. Its
classes are coarser than the grammar's highlight queries (a word is a
command by where it stands, not by a parse). Its problems come from
the interpreter's own parser (`mshl.check`) and then the linter's
library (`lib/lint.zig`: every rule above but `unit` and a module's
reading), and its completion from `lib/complete.zig`, all run in a
domain of their own (the msh checker) so that nothing they meet can
cost an unsaved edit; a unit file is checked and completed against
the unit table there instead, as the linter checks it.

## In detail

- **Files.** `tools/tree-sitter-mshl/grammar.js` is the grammar;
  `src/` beside it is generated from it and committed;
  `queries/highlights.scm` is the highlighting; `test/corpus/` holds
  the recorded parses (`data.txt`, `match.txt`, `pipelines.txt`,
  `statements.txt`). `tools/mshtree.zig` wraps the generated parser
  for the formatter. `lib/lint.zig` is the lint library, its tests
  `lib/lint_test.zig` (run by `zig build test`, which also holds every
  `.msh` under `boot/` and `lib/msh/` and the documentation's
  transcripts to it).
- **The linter's analysis is the server's.** `lint.For(mshl).analyze`
  resolves every reference to its binding; hover, definition and
  symbols in `mshls` are read from that, and its diagnostics are the
  linter's own, under the source name `mshlint`. Completion is
  `lib/complete.zig`'s, which reads scopes from the lexer instead, so
  a line being typed that does not parse yet still completes.
- **Commands and their summaries** come from the command reference:
  `zig build cmdref` writes `lib/cmdindex.zig` (every command, its
  family, its page's first line, and the language's words from the
  table in [msh](msh.md)), and `zig build test` checks it is current.
- **The unit keys the linter knows** are the unit table,
  `shared/units.zig`, which init reads its keys through (its build
  fails when the table has a key it does not read). A new unit key is
  added to the table and read in `parseUnit` (HACKING, "Adding a unit
  file key"); the linter, mshls and the Editor follow.
- **The built-ins the linter and the server know** come from the
  interpreter itself (`mshl.builtin_names`), so a new built-in needs
  nothing here. The commands a shell or a script is given are not
  known to the tools: they depend on what runs the script.
- **Positions.** The server counts columns in UTF-16 units, as the
  protocol asks; the linter's `line:col` counts from 1.
- **Sync.** Whole-document: every change sends the full text.

## Known limits and bugs

- **The tools do not know commands.** A misspelt command name
  (`sotr-by`) is not reported: whether a word is a command depends on
  the program running the script, and the tools check only the
  language. The interpreter says `unknown command` when the line
  runs.
- **Shapes are checked when they run.** Apart from a literal against
  a plain type in a `let`, a wrong shape is found by the interpreter,
  when the function is called.
- **A lone `-` as an argument is not read by the grammar.** `echo a
  - b` runs, and the formatter reports a syntax error on it (the
  linter reads it as the interpreter does). Quote it.
- **A field inside a string is not checked.** `"${r.statsu}"` is the
  interpreter's to refuse.
- **A bare word or number as a `match` subject with a shape** keeps
  its colon in one token, so `match dir: dir | file { ... }` is read
  by the interpreter (and the linter) and not by the grammar. Put the
  subject in a variable or in parentheses for the formatter.
- **Unused is only reported inside functions**, and only for a `let`
  or a parameter. A function that is never called is not reported.
- **There is no `fmt` or `lint` command at a moss prompt.** The
  Editor shows the linter's findings; the formatter is the host's.
- **Two descriptions of one syntax** can disagree on a line nobody
  has written yet: the grammar (the formatter, an editor's colours)
  and the interpreter's parser (the linter, moss). The tests catch
  every case that is in the tree; a new construct needs the grammar
  changed with the interpreter.

## Dig deeper

- [The msh language](msh.md), which these tools read, and
  [msh at the prompt](msh-shell.md) and [Scripts and
  programs](msh-scripts.md), where it runs.
- `tools/README.md`: editor setup. `tools/tree-sitter-mshl/README.md`:
  regenerating and testing the grammar.
- Source: `lib/lint.zig` (the rules), `tools/mshtree.zig`,
  `tools/mshfmt.zig`, `tools/mshlint.zig`, `tools/mshls.zig`; the
  build steps are in `build.zig` under "The mshl tools". HACKING,
  "Adding a lint rule".
- `lib/mshl.zig`: the interpreter, whose grammar comment at the top
  is the authority the tree-sitter grammar follows.
