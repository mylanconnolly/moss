# The shell

## In one breath

msh is the console you get when moss boots, and it is an ordinary
sandboxed program: it holds a console, one filesystem view, a line to
init, and the right to spawn, and nothing else. Its language, mshl, is
a small pipeline language with one unusual rule: what flows between
commands is **values** — records and tables that came straight out of
typed messages — never text to be split and re-parsed. `ps` is a table,
`stat` is a record, `ls? | where size > 4kb | get name` works on columns
and rows, and text appears only at the very end, when a value is drawn
for the person at the keyboard. The same syntax that scripts are
written in is also what unit files, settings, and program manifests are
written in, so one parser reads them all.

## How it works

### One program, six capabilities

msh takes its whole world over its boot channel, the way every unit
does (see [Filesystems and views](filesystem.md) for what a view is):

| Capability | What it is for | Required |
|---|---|---|
| `console` | the byte pipe to the virtio-console driver; the line editor lives on it | yes |
| `view` | a filesystem view — the system root in the system boot, the home in a session | yes |
| `init` | init's front channel: `svc`, `start`, `stop` | yes |
| spawner (a kernel grant) | `ps`/`mem` introspection and `run` | yes |
| `fabric` | `nodes`, `rspawn` | no — a session has none |
| `store` | a read-only view of the system program store: programs to `run`, modules to `use` | no — the system shell finds programs to `run` in its own view; `install` needs this give, and answers `no_store` without it |

Everything the shell does is typed IPC over those: file commands over
the view protocol, service control over init's protocol, `ps` and `mem`
over the kernel's introspection syscalls. There is no text protocol
anywhere below the prompt.

### Values, not text

```mermaid
flowchart LR
  IPC["typed reply\n(FsResp, DomainRec, InitReply …)"] --> HOST["msh, the interpreter's host:\nturns the reply into a value"]
  HOST --> V["value\nnothing · bool · int · float · string · bytes · list · record · table\nfunction · result · handle · shape"]
  V --> VERBS["language verbs\nwhere · sort-by · select · get · first · last · reverse · len · keys · lines"]
  VERBS --> V2["value"]
  V2 -- "end of the pipeline" --> R["render: text, once,\nfor the human"]
  V2 -- "| save path  or  > path" --> F["file (rendered text)"]
  V2 -- "| to-data" --> D["data literal — the same syntax\nas unit files and manifests"]
```

A command in a pipeline receives the previous stage's value as its
input and produces a value. `ls` yields a table with columns `name`,
`type`, `size`, `mtime` (one `stat` per entry through the view);
`stat` a record with the same fields; `df` a record (`free_kb`,
`total_kb`, `encrypted`); `mem` a record (`free_mb`, `total_mb`,
`cores`, `uptime_s`); `ps` a table (`id`, `name`, `state`, `threads`,
`kobj_kb`, `kobj_max`, `user_kb`, `user_max`) built from the kernel's
own ledger records; `svc` a table (`name`, `state`, `restarts`,
`max`); `nodes` a table (`id`, `state`, `free_mb`); `cat` and `open` a
string; `tree` a drawn string; `write`, `mkdir`, `rm`, `mv`, `ln`,
`sync`, `install` and `source` nothing. Inside `where`, a bare word that
names a column of the current row *is* that column; everywhere else a
bare word is a string, so `hi.txt` and `10.77.0.1` stay whole.

**What the world decides is a result.** A command whose outcome is up
to a service — a file that may not be there, a view that may be
read-only, a program that may not be in the store, a peer that may
close — answers `ok v` or `err word`, never a failed line: `ls`,
`cat`, `read-lines`, `stat`, `write`, `append`, `mkdir`, `rm`, `mv`, `ln`, `readlink`, `sync`,
`source`, `run`, `install`, `start`, `stop`, `share`, `accept-share`,
`unshare`, `rspawn`, `remote` and every network command. The err is a
*word* from the protocol's own enumeration (`not_found`, `denied`,
`exists`, `bad_path`, `refused`, `closed`, `no_peer` …), so a script
matches on it. A `?` after the stage unwraps the ok (`ls data? | get
name`, `(stat p)?.size`), `match` takes it apart (`match (cat p) { ok
$t => …; err not_found => …; err $e => … }`), and at the prompt an
`ok` renders as what it holds — `ls` on the screen is still a table —
while an `err` says so. Misuse, by contrast, is a typed error that
stops the line before the call: every host command carries a
*signature*, and `stat 1` is "stat: path is 1, not string". What no
service can refuse — `ps`, `mem`, `df`, `tree`, `now` — is a plain
value.

The rendering is the last step and the only one that makes text. A
value saved with `save` (or `> path`, which is sugar for `| save path`)
is that rendered text; a value passed through `to-data` first is a
*data literal*, the strict subset of the language that `from-data`,
init's unit-file loader, the settings library and the store's manifest
reader all parse with one entry point that accepts literals and nothing
else — no commands, no variables.

### The language

The language has a section of its own, beginning at [msh](msh.md):
[values](msh-values.md), [pipelines and verbs](msh-pipelines.md),
[decisions and loops](msh-control.md), [functions](msh-functions.md),
[results](msh-errors.md), [shapes](msh-shapes.md), [data](msh-data.md)
and [modules](msh-modules.md). This page is the program that runs it.

Two things about the language matter to the rest of this page. A
**handle** is a capability the host holds for the program (a socket, a
listener, a worker) as a value of its own kind: bind it, put it in a
record, capture it in a function, and it lives; drop the last of those
and the host is told to release it. And every host command declares
its arguments, input and answer as shapes, derived in the host from
the same protocol types its values are built from; the interpreter
checks the arguments before the call and the answer after it, and a
host that answers something other than what it declared is blamed by
name ("the host's slip, not yours").

### The interpreter's memory

```mermaid
flowchart TB
  subgraph msh["msh's own memory (static, inside its 8 MB budget)"]
    L["the line's memory — 2 MB\nreset before every line:\nparse tree, this line's values, rendered output,\nand two stacks: a call's or a loop turn's temporaries,\ngiven back when it ends"]
    P["box pool — 1 MB, 256-byte chunks, freed and reused\none BOX per binding at the prompt or in a module:\nits own arena holding a deep copy of the value\n(or a closure: tree, captured locals, its scope)"]
  end
  LINE["a line from the editor"] --> L
  L -- "let x = [..]  copies into a new box" --> P
  L -- "let y = $x  shares x's box (count 2)" --> P
  L -- "def f … a closure box" --> P
  P -- "$x, f … read in place" --> L
  P -- "rebinding drops the old box:\ncount 0 → freed when the turn, the call\nor the statement that made it ends" --> L
```

Calls allocate nothing lasting, and not much that is temporary: a
call's frame (its parameters, captures and locals) comes from a pool
the line keeps, returned when the call returns, so ten thousand `map`
calls reuse one frame and a recursion fifty deep costs fifty — the
first version made a frame per call and ran a 64 KB `join` out of its
arena.

A value is never changed once it is made. So a newer value can point
at an older one and never the other way round, and that is what lets a
call, and a turn of a loop, have memory of its own. Everything a call
makes goes on a stack; when it returns, the one thing that can still be
wanted is its answer, which is copied out to the caller, and the rest
is given back at once. Only what the call made is copied: an answer
that is, or holds, a value from outside still points at it. A turn of
a `for` or `while` is the same, and what outlives it is the names it
bound: those are copied out to where the loop began. A name bound
again every turn leaves its old value behind each time, and when the
values left behind have come to outweigh the ones kept they are
squeezed out, which costs a share of the work that made them. There
are two stacks, taken in turn, so that an answer can be copied onto
the top of the caller's before the call's own is let go. Both take
their memory from the line in pieces and give the pieces back to one
store, which joins free pieces that lie side by side: the line's own
allocator hands nothing back, so a piece is used again here or not
at all.

A function whose last act is to call a function does not keep its
frame or its memory for the call: both go, and the call is made in
its place. So a function that calls itself last is a loop, and costs
one call however long it runs.

The effect is that a line costs what it holds at its deepest moment,
not the sum of what it has done: a loop that runs all day in a script
stays the size of one turn, `fib 24` (150,000 calls) uses 90 KB where
it used 8 MB, and a list of 5,000 built one item a turn uses 1.5 MB
where it used 650 MB. What is not given back early is a pipeline's
stages: each one's whole answer is there until the statement ends.

What must outlive the line — a variable bound at the
prompt, a function, a module's bindings — is a *box*: a small arena of
its own with a reference count. `let` deep-copies the value into a
fresh box (a scalar — nothing, a bool, an int — needs no box and lives
in the binding itself), `let y = $x` shares x's box instead of copying,
a record holding a function keeps the function's box alive, and
rebinding or unbinding a name drops a reference. A box at zero is
freed when the turn or the call it was made in ends, and one older
than that when the top-level statement ends — not the instant it hits
zero, because `for v in $l { let l = … }` is still walking the old
list — and a box freed drops everything it held. That is also when a
function written as an argument goes, and when a handle nobody kept
is closed: a loop that accepts a connection each turn closes each one
as its turn ends. The count is exact:
the host tests run every test under Zig's leak-detecting allocator and
the interpreter's `deinit` must give every byte back, and in a test
build memory that has been given back is overwritten at once, so a
value still pointing at it fails a test.

Scopes — the session's, and one per `use` — are where names live, and
they hold the one cycle in the whole graph: a function points at the
scope it was defined in (that is how it calls its siblings by name),
and the scope's slots hold the function. The interpreter knows this
cycle and collects it deliberately: a scope nobody holds (the session
until `exit`; a module once `use` has returned) whose functions are
referenced only from its own slots is garbage, checked at the end of
every statement; there is no other tracing anywhere. A closure made
inside a function copies the locals it names *at that moment* — a
snapshot — never a pointer to a frame, so frames stay in the arena and
closures never form a cycle among themselves.

### Running a program

`run NAME [path]` looks the program up in the shell's own store and
then the system store (the lookup and what a manifest is are on the
[filesystem page](filesystem.md#programs-are-files-in-a-store)), stages
the image, verifies it against its digest, and spawns it in a fresh
domain under a small budget. The tool then takes its world over a boot
channel, exactly as a unit does from init:

```mermaid
sequenceDiagram
  participant U as you
  participant M as msh
  participant K as kernel
  participant T as the program (a new domain)
  U->>M: run ls data/smoke
  M->>M: find ls.msh, read the image into the stage, verify the digest
  M->>K: spawn(stage, manifest grants, side A of a fresh channel)
  M->>T: cap console — the console channel
  M->>T: cap console_buf — the console's byte buffer
  M->>T: cap out — an 8-page result buffer
  M->>T: cap view — a read-only view of data/smoke (the manifest said fs: arg)
  M->>T: arg "data/smoke" (the path, whole: in a buffer of its own past 24 bytes)
  M->>T: go
  T->>T: does its work, writes its result into out as a data literal
  T-->>K: exit
  M->>K: domain_stat until dead
  M->>M: parse out, the value flows into the pipeline
  M-->>U: … | get name → hi.txt
```

The console is the program's until it exits; a program that was given
no `out` (run some other way) renders text for a human instead. A
non-zero exit is reported as a line; a missing program, an unreadable
image or a digest mismatch is an `err` (`not_found`, `unreadable`,
`bad_digest`) and nothing is spawned — `run` answers a result, the
program's value its `ok`, so `run ps? | where …`. `install NAME` copies
a program (or a module) from the system store into the shell's own
store, blob verified on the way. A manifest may carry `arg` (the
program's role, as in a unit file), grant `bootfs` besides
`introspect`, and ask for the system store with `{ tag: store }` in its
`give` list (`mshrun`'s does, so a script's `use name` finds the
library); a run tool gets 12 MB of user memory, or 24 MB when its
manifest grants it a spawner. `run apply` makes the volume match `conf/system.msh` (see
[Users and sessions](users.md)) and returns what it did as a table.

### Scripts as programs

A script is a program when `mshrun` runs it: from the shell (`run
mshrun data/s.msh`, or the path typed as a command: `data/s.msh`), as a unit at boot, or as a worker another script
started. That, the capabilities a script is given and the commands
each turns on, graphical applications, and workers (`spawn`, `call`,
`dispatch`, `await`, `race`, `publish`) are on [Scripts and
programs](msh-scripts.md).

### Sharing in a session

In a user session the shell also holds a badged channel to the session
manager, and five commands use it: `share PATH NAME USER [rw]` derives
a view of a path in the home and offers it; `shares` lists offers made
to and by this user as a table (with each offer's `path` and `rw`);
`accept-share NAME` takes an offer and mounts it as `@NAME`, so `ls @NAME`,
`cat @NAME/file` and the rest work on it; `unshare NAME` withdraws an
offer at the source; `passwd OLD NEW` changes this user's passphrase.
A path beginning with `@` names a mount; `mv` refuses to cross between a
mount and the home. An offer **stands**: the manager remembers it and
re-offers it every time the owner logs in, until `unshare`; the taker
accepts once per session of theirs.

### Startup, the prompt, and the editor

```mermaid
flowchart TD
  A["boot channel: console, view, init, [fabric], [store]; spawner from the manifest"] --> B["console: create a 1-page byte buffer, hand it to the driver (setup)"]
  B --> C["stage (1 MB) and result buffer (8 pages) for run"]
  C --> D["attach a buffer to the view; derive img/ as the own store; attach the system store if given"]
  D --> E["banner"]
  E --> F{"conf/msh/startup.msh in the view?"}
  F -- yes --> G["run it as a script"]
  F -- no --> H{"boot/conf/msh/startup.msh?"}
  H -- yes --> G
  H -- no --> I["no startup script"]
  G --> J["REPL: read a line, reset the line arena, run, render"]
  I --> J
  J --> J
```

The startup script runs in the same interpreter, so its variables and
functions belong to the session. The archive's default prints the
message of the day and defines `alive` as `ps | where state == alive`.
An admin's `conf/msh/startup.msh` on the volume replaces it; in a
session, the home's own `conf/msh/startup.msh` is the only candidate
(a home has no `boot/`), so a session starts silent unless the user
writes one.

The line editor owns the console between commands: a 512-byte line,
a history kept as 16 KB of text, cursor keys, a search of the history
(Ctrl-R), and tab completion. Every key, and what is and is not
remembered, is on [At the prompt](msh-shell.md#the-line-editor). Errors
print as `error: <message>`; `exit` prints `bye` and ends the shell,
which in the system boot ends the system (msh is the essential unit)
and in a session ends the session.

### Tooling for the language

The tree-sitter grammar, the formatter (`mshfmt`), the linter
(`mshlint`) and the language server (`mshls`) are on
[Tools](msh-tools.md).

### Running it

- `zig build run-shell` boots the system topology with msh on your
  terminal; the kernel log goes to `zig-out/shell-kernel.log`. `exit`
  shuts the machine down.
- `zig build run-login` boots the multi-user profile: a login prompt on
  your terminal and another on a TCP console at `127.0.0.1:31905`
  (`nc` to it); the drill users are `alice` / `alice-pass` and `bob` /
  `bob-pass`, and each gets msh with their home as its whole
  filesystem.
- The `shell` row of the gate drives a real scripted session over a
  socket console — every line of the language above is a step in that
  script, with its expected output asserted — and then `exit` must land
  the leak bar.

## In detail

- **Grants and budget.** The system shell's unit gives `console` (the
  `cons` unit), `view` (the root, rw), `init` (self) and `fabric`
  (`fabsvc`), with `grant: [log, spawner]` and an 8 MB user-memory
  budget; the spawner cap sits in slot 2 of its table. A session's
  template unit gives `console` and `store` from the session's own caps,
  `view` as the home root, and `init` as the session's init.
- **Console.** One 1-page shared buffer, handed to the driver with a
  `setup` message; output goes in 2 KB chunks; reads are blocking calls
  for up to 64 bytes. `\n` in rendered text becomes `\r\n` on the way
  out.
- **Values and verbs.** `where cond` filters rows (bare words are
  columns; `$it` is the row or item); `sort-by col [--desc]`;
  `select cols…`; `get col` (a list of that column); `first n`,
  `last n`, `reverse`, `len`, `keys` (a record's keys), `lines` (a
  string into a list), `echo`, `to-data`, `from-data`; `map f`,
  `filter f`, `reduce init f`, `any f`, `all f`, `find f` (a function
  or a block of `$it`); `range a b`; `join sep`, `split sep`; `str`,
  `int` (a result), `type`; `to-bytes`, `from-bytes` (a result);
  `to-json`, `from-json`; `ok`, `err`; `use path`. The reserved words are `let`, `def`, `fn`, `if`,
  `else`, `for`, `in`, `while`, `match`, `try`, `not`, `and`, `or`,
  `true`, `false`, `null`; `_` and `..` mean something only in a
  pattern. A scope holds up to 128 bindings (variables and functions
  together); modules nest 8 deep.
- **Network commands** (when the unit gives a `net` view; the system
  shell's does not, `mshrun`'s may): `connect ADDR PORT`, `listen PORT`,
  `accept-connection $l`, `send $s DATA`, `recv $s [max]`, `close $s`, `status $s`
  — sockets and listeners are handles, results carry the outcome; and
  HTTP on them: `http-read $s`, `http-write $s RESP`, `serve $l $handler
  [n]`, `fetch URL [opts]` (`http://` or `https://`); and TLS:
  `tls-connect HOST PORT [{ host: NAME }]` answers a handle the socket
  commands take, trusting the roots the unit gave (`{ tag: roots, file:
  tls/roots.pem }`), and `tls-listen PORT` is the server side (`accept-connection`
  and `serve` shake hands over it, presenting the unit's `{ tag: cert }`
  and `{ secret }` identity); see [the networking
  page](networking.md#sockets-as-values-the-language-surface).
- **The fabric** (when the unit gives a `fabric` cap: the system
  shell's does, a user session's does not): `x | remote NODE { … }`
  runs the block on another node with `$in` = `x` and returns its
  value; `nodes`, `rspawn`. A function remembers its source text for
  this (`remote NODE $f` ships `$f`'s body; captures do not cross). See
  [the fabric page](fabric.md#remote-stages-a-functions-body-on-another-node).
- **`sleep MS`** waits, rounded up to the kernel's tick (a tenth of a
  second); **`now`** is milliseconds since boot, a clock for measuring
  (the drills time things with it); **`date`** is the wall clock.
- **JSON.** `to-json` writes the data subset (a table as an array of
  objects), `from-json` reads it back (an array of same-shaped objects
  becomes a table); numbers with a fraction or exponent are refused.
- **Commands.** `ls [p]`, `tree [p] [--depth n]` (default depth 8),
  `cat p`, `open p`, `write p text`, `save p`, `stat p`, `mkdir p`,
  `rm p`, `mv a b`, `ln p target` (a symlink), `readlink p` (up to 256
  bytes), `sync`, `df`, `ps`, `mem`, `svc`, `start N`, `stop N` (a
  deliberate stop is remembered and not restarted), `nodes`,
  `rspawn NODE IMAGE` (a record with the node it landed on and the
  answer to a 40+2 RPC), `rand` (16 bytes from the kernel pool as 32
  hex characters; refused while the pool is unseeded), `run`,
  `install`, `source`, `help`, `clear`, `exit`.
- **run.** The stage is a 1 MB buffer (256 pages; it was 256 KB until msh itself outgrew it, and 512 KB until TLS did); the image is read
  through the store's view in 32 KB pieces and verified before anything
  else. The child gets a 512 KB kernel-object and 2 MB user-memory
  budget, `log`, side A of its boot channel, and `introspect` only if
  the manifest grants it. The result buffer is 8 pages; a program's
  value is a NUL-terminated data literal there, a table being a list of
  records. The run argument travels as three words: 24 bytes.
- **Memory.** Per-line arena 2 MB; box pool 1 MB in 256-byte chunks
  (`lib/pool.zig`: first fit for a run of chunks, freed by clearing
  their marks; a box whose value outgrows the pool is "out of memory");
  both static in msh's image. A program's result-building arena
  (`user/result.zig`) is 128 KB.
- **Editor.** Line 512 bytes, history 16 KB of text, completion up to 32
  candidates of 64 bytes.
- **mshrun.** Reads the script through its view (`open`-style, whole
  file), runs it with a 1 MB arena and a 512 KB box pool, delivers a
  data value (never a function, result or bytes — those are not data)
  through `out` when it has one, else logs or prints the rendering;
  exits 0, or 1 with `mshrun: <path>: <error>`. The script path is the
  24-byte argument text (`script:` in a unit file, the `run` argument
  from the shell).
- **Data files.** `parseData` accepts one literal: numbers with units,
  strings, bare words, `true`/`false`/`null`, lists, records, comments —
  and refuses anything executable. A `.msh` file is a program or data
  depending only on which entry point reads it; `write data/s.msh "let
  n = 7; $n + 1000"` followed by `source data/s.msh` prints 1007, while
  `ls data? | to-data | save data/l.msh` followed by `open data/l.msh?
  | from-data` gives the table back.

## Known limits and bugs

- `save` alone (and `> path`) writes *rendered text*; only a `to-data`
  value round-trips as data.
- A run argument is 24 bytes of text; a longer path cannot be passed —
  a script's path included.
- A script run by `mshrun` prints nothing when it has an `out` (its
  value is its result); a script that wants to talk and return must
  build a value that says both.
- The system store is the only source of programs and modules for
  `install`; the archive's `lib/` (the tree's `lib/msh/`) is the only
  source of the system store's modules.
- At most 8 mounted shares; a mount's buffer stays mapped after the
  share dies or is replaced (the cap is dropped, the page is not).
- A session's shell has no fabric: `nodes` and `rspawn` are errors
  there. `rspawn`'s image argument is a catalog number, not a name.
- 128 bindings per scope; a 512-byte line; 16 KB of history;
  one 2 MB arena per line (a very large `open` or `tree` is "out of
  memory", not a crash); a 1 MB pool for everything bound at the prompt.
- Two numbers, int and float, with int→float promotion in mixed
  arithmetic and comparison — but no tower of *kinds* above them: no big
  integers, no exact decimal, no rationals, no complex (a mixed
  comparison past 2^53 loses precision, as f64 does). These are not
  built rather than forbidden: exact money is a library over integer
  minor units, a complex is a `{ re, im }` record, and a numeric
  primitive would be revisited only when a workload needs the literal
  and operator ergonomics a module cannot provide. `nan` and `inf`
  cannot be written and are refused as data. No tuples, by decision: a
  record is the grouping.
- A `?` at the prompt has no function to return from and is an error;
  wrap the line in a function or `match` instead.
- A block argument sees only `$it` (and `$acc` in `reduce`); write
  `fn [a, b] { … }` for anything else.
- A handle's release happens at the end of the statement that dropped
  its last reference (the same rule as every box), not the instant of
  the drop.
- Shapes are checked where they run: a wrong annotation deep in a
  function is found when that function is called. The one exception the
  tools reach earlier is a typed `let` whose value is a literal against a
  primitive shape — `let x: int = "hi"` — which the lint flags without
  running, mirroring the runtime's exact-kind match.
  The `shape` keyword takes one term (`shape (a | b)` for a union),
  since a `|` after it would otherwise never be a pipe. A bare word or
  a number as a `match` subject keeps its colon in one token, so
  `match dir: dir | file` is read by the interpreter but not by the
  tools' grammar; put the subject in a variable or parentheses.
  `shape` is a keyword, so a field or column of that name is reached
  with quotes (`get "shape"`). A record shape is checked field by
  field, so a match over two enumerated fields must cover every
  combination or end in `_`.
- Rebinding a list-valued variable inside a loop that walks it keeps
  the old value until the statement ends — deliberate, and memory a
  long loop should not spend; `map`/`reduce` are the shape for that.
- Every command whose outcome the world decides answers a result, so
  an interactive `ls | get name` is "cannot take .name of a result":
  write `ls? | get name`. The words a command may answer are its
  signature's (`(signature cat).returns`); the shell's own words
  (`run`, `install`, the sharing commands) are the shell's, not a
  protocol's.
- A module path (`use data/m.msh`) is relative to the view like any
  file; a module name (`use math`) is looked up in the stores the host
  holds — a script run as a system unit has none unless its unit
  gives a `store` view.
- A module's functions cannot be called by a bare name from the session
  (`$math.double`, never `double`) — by design, there is no global
  namespace.
- The line editor accepts UTF-8 but counts bytes: the cursor keys and
  delete move one byte at a time, so editing inside a multi-byte
  character can split it — the line is then refused as invalid UTF-8,
  not run.
- Strings take a variable and its fields (`${r.name}`), not a
  calculation; no globbing; no job control or background commands; the console has one
  client, so a `run` program owns it until it exits.
- The startup script in a session comes only from the home; there is no
  system default there.
- Bare words are strings everywhere but inside `where`; a column name
  used elsewhere is a string, not a lookup.

## Dig deeper

- DESIGN.md — "Developer tooling" (msh as built, msh v2, programs
  return values, the run handshake and the introspection authority).
- ROADMAP.md — "Developer shell and tooling", "msh v2", "Programs as
  files", "Manifests beside images, and a per-user store".
- Tooling — `tools/tree-sitter-mshl/` (`grammar.js`, `queries/`,
  `test/corpus/`; `tree-sitter generate && tree-sitter test`),
  `tools/mshtree.zig` (the parser for the tools), `tools/mshfmt.zig`
  (`zig build fmt`, `fmt-test`), `tools/mshlint.zig` (`zig build lint`,
  `lint-test`), `tools/mshls.zig` (`zig build ls`, `ls-test`).
- Source — `user/shell.zig` (the host: every command, `run`,
  `install`, startup, the REPL), `user/fscmds.zig` (the file commands
  msh and mshrun share), `user/mshrun.zig` (a script as a program),
  `lib/mshl.zig` (the language: grammar
  in the header comment, values, boxes and scopes, closures, `match`,
  results, verbs, `parseData`, `writeData`, `evalScript`; host-tested
  with `zig test lib/mshl.zig`, every test under the leak-checking
  allocator), `lib/pool.zig` (the box pool),
  `user/lineedit.zig`, `user/tty.zig`, `user/result.zig`,
  `boot/conf/msh/startup.msh`, `tools/runner.zig` (`shell_script`: the
  session the gate drives).
