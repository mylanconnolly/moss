# msh at the prompt

## In one breath

The prompt `msh> ` is a program called the shell reading one line at a
time, running it as [msh](msh.md), and showing the value it made. This
page is about sitting at that prompt: where a prompt comes from and
what it can reach, how a value is put on the screen, the keys the line
editor understands, the history and how to search it, the startup
script, and the handful of commands that belong to the shell itself
(`help`, `source`, `run`, `install`, `clear`, `exit`).

The language is the same everywhere. What differs from one prompt to
another is what the shell behind it was given: which filesystem it
sees, whether it has a network, whether it may ask about other users.
A command whose means the shell does not hold is simply not there.

## How it works

### Where a prompt comes from

Every prompt is the same program (`user/shell.zig`) started by a unit
file that says what it is given. Four places have one today.

| Prompt | Sees | Also given | `exit` |
|---|---|---|---|
| **The system's console**: the serial line of a machine | the whole system volume, read and write | the documentation, the session manager, and where the machine has them: the network and its control, the system's settings, sensors, firmware, USB | shuts the machine down |
| **A session's console**: after signing in at a text login | that user's home, and nothing outside it | the documentation, the system's program store (read-only), the session manager for sharing and `passwd` | ends the session |
| **The desktop's Terminal** | the signed-in user's home | the documentation | ends that shell only |
| **The development boot** (`zig build run-shell`) | the whole system volume | the documentation, the fabric | shuts the machine down |

Each of these also holds its own init, for `svc`, `start` and `stop`,
and the right to start programs, for `run`, `ps`, `mem` and workers.

**The system's console asks who is there.** It is the one prompt that
is not inside a user's session, and it holds the system's own
authority, so before its first prompt it asks for an administrator's
name and passphrase. It does not judge the answer itself: it asks the
session manager, which holds the accounts.

```
This is the system's console. An administrator signs in.
administrator: ada
that account's passphrase:
```

A name that is not an administrator's, or a wrong passphrase, gets
`Not signed in.` and the question again. On a machine nobody has an
account on yet, the console offers to make the first one instead (a
name, a passphrase, the passphrase again), and that account is an
administrator. The passphrase is not shown as it is typed and nothing
typed at these questions enters the history. A console whose unit gave
it no session manager to ask stays shut and says so.

There is no signing out of the system's console: `exit` there is the
essential unit ending, which shuts the machine down.

### One line, one value

```mermaid
flowchart LR
  K["keys"] --> E["the line editor:\nediting, history, search, completion"]
  E -- "Enter" --> H["remembered in the history\n(and its file)"]
  H --> R["run as msh\nin the session's interpreter"]
  R -- "a value" --> S["shown as text,\nonce, for you"]
  R -- "an error" --> X["error: the message"]
  S --> E
  X --> E
```

A line is one or more statements separated by `;`. Each is run in
order, and the value of the last is shown. A statement that makes
nothing (`let`, `def`, a `for`) shows nothing. A script is different:
there, each top-level statement's value is shown as it is made.

How a value looks depends on what it is:

| Value | Shown as |
|---|---|
| nothing (`null`) | no line at all |
| a string | its text |
| a number, a bool | itself; a float always with its fraction (`3.0`) |
| a list | one item to a line; a list or a record inside it is written on its line as `[2, 3]` or `{a: 1}` |
| a record | `name: value`, one field to a line, the values lined up |
| a table, or a list of like records | a header, a rule, and one row to a line in aligned columns |
| `ok VALUE` | the value, as above; so `ok` with nothing shows nothing |
| `err REASON` | `err` and the reason |
| a function | a short note of what it is, such as `<fn fn [x]>` |

```
msh> stat notes.txt
name:  notes.txt
type:  file
size:  27
mtime: 1765180800
msh> cat nope.txt
err not_found
msh> write notes.txt "hello"
msh>
```

The text is made at the very end, for the person reading. Nothing
inside the pipeline ever saw it.

### Results at the prompt

A command whose outcome the system decides (a file that may not be
there, a view that may be read-only) answers a
[result](msh-errors.md): `ok` with its value, or `err` with a word.
At the end of a line the prompt opens an `ok` for you, which is why
`ls` alone shows a table. In the middle of a pipeline nothing opens
it. The next stage is handed a result, not a table, and says so:

```
msh> ls | get name
error: cannot take .name of a result
msh> ls | where size > 1kb
error: where: needs a table or list, got result
msh> ls? | where size > 1kb | get name
big.bin
```

The `?` after a stage takes the value out of an `ok`. For an `err` it
stops the line with `error: unhandled err not_found`, which at a
prompt is usually what you want. `ls notes?` is `ls notes` and then
`?`. To do something else on failure, use `match`:

```msh
match (cat notes.txt) { ok $text => ($text | lines | len); err $e => 0 }
```

Commands the system cannot refuse (`ps`, `mem`, `df`, `tree`, `now`)
answer a plain value and need no `?`. `signature NAME` shows which
kind a command is.

### Errors

A line that cannot run stops, and the reason is printed after
`error: `. That covers a line that does not parse, a type mismatch, an
argument of the wrong shape, an unknown command, an unhandled `err`.
The statements before the failing one on the same line have already
run, so what they defined or wrote stays; only the error is shown, as
only the last statement's value would have been. The session is unharmed: variables and
functions defined before are still there.

One error is about size: every line is evaluated in 2 MB of memory,
released before the next line. A call and a turn of a loop give back
what they used when they end, so it is what a line holds at once that
counts, not how long it runs. A line whose values do not fit (a very
large file read whole, say; [`read-lines`](commands/read-lines.md)
walks one without holding it) ends with `error: out of memory: the
line's values did not fit in what one line may use (2 MB)`.

### Stopping a line

Ctrl-C stops a line that is running: `error: interrupted`, and the
prompt is back. What the line had already done stays done, and what
you typed while it ran, before the Ctrl-C, is dropped; without one, it
is waiting at the next prompt. The interpreter looks for the key every
few thousand calls and loop turns, so a line that is waiting inside
one command (a `sleep`, a slow `fetch`) is stopped when that command
comes back, not before.

A shell also bounds what one line may do, as a backstop: one loop may
take 100,000 turns and one `range` may make a million items.
[`limits`](commands/limits.md) shows and changes both for this shell.
A script run as a program has no bound on its loops.

### The line editor

| Key | Does |
|---|---|
| `Enter` | Run the line. |
| `Ctrl`+`C` | Abandon the line (`^C` is shown) and start a new one. It does not stop a command that is already running. |
| `Left`, `Right`, or `Ctrl`+`B`, `Ctrl`+`F` | Move the cursor. |
| `Ctrl`+`Left`, `Ctrl`+`Right`, or `Alt`+`B`, `Alt`+`F` | Move a word back, a word on. |
| `Home`, `End`, or `Ctrl`+`A`, `Ctrl`+`E` | The start and the end of the line. |
| `Backspace` | Delete before the cursor. |
| `Delete`, `Ctrl`+`D` | Delete under the cursor. On an empty line `Ctrl`+`D` does nothing: `exit` leaves. |
| `Ctrl`+`W`, `Alt`+`Backspace` | Cut the word before the cursor. |
| `Alt`+`D` | Cut the word after the cursor. |
| `Ctrl`+`U` | Cut from the start of the line to the cursor. |
| `Ctrl`+`K` | Cut from the cursor to the end. |
| `Ctrl`+`Y` | Put back what was cut last. |
| `Ctrl`+`L` | Clear the screen and show the line again. The `clear` command does the same. |
| `Up`, `Down`, or `Ctrl`+`P`, `Ctrl`+`N` | Walk the history, older and newer. The line you were typing comes back when you walk past the newest. |
| `Ctrl`+`R` | Search the history. |
| `Tab` | Complete the word under the cursor. |

A word is a run of anything but a space, as in the desktop's text
fields. The keys are the same in the Terminal window and on a serial
console: a terminal program sends `Alt`+`B` as `Esc` then `b`, and
`Ctrl`+`Left` as `Esc [1;5D`, and the editor reads both; the Terminal
window turns the desktop's word keys into the same bytes. On a Mac
keyboard `Alt` is `Option`. There is no undo, and one thing is kept
to put back: the last cut.

### History

Every line you run is remembered, oldest first, and `Up` walks back
through them. The history is plain text in a file,
`state/msh.history`, in the shell's own view of the filesystem: for a
session's shell and the desktop's Terminal that is a file in the
user's home, for the system's console one on the system volume. It is
read when the shell starts and written after any line that changed
it, so it survives a restart.

Some lines are not remembered:

- a line that **begins with a space**: the way to keep one line out;
- a line whose first word is `passwd` or `wifi-join`, because its
  arguments may hold a passphrase;
- the same line as the one just before it;
- answers to the sign-in questions, which never pass through the
  editor.

The history holds 16 KB of text. When a new line does not fit, the
oldest lines are dropped, whole, to make room.

If the file cannot be written (a read-only view), the shell says so
once, `msh: the history is not kept past this session: cannot write
state/msh.history (denied)`, and goes on with what it remembers.

### Searching the history

`Ctrl`+`R` opens a search. Type, and the matching lines are listed
under `search> `, the best first, up to eight.

```
search> fetch json
> fetch http://example.test/data.json | get body | from-json
  fetch http://example.test/other
```

Every word you type must be found in a line. A word is found when its
letters appear in the line in that order, not necessarily together
(`ftch` finds `fetch`), and capitals do not matter. Lines that hold
every word whole come before lines that only hold its letters, and
within each kind the newest is first. A line that was typed many
times is listed once.

| Key | Does |
|---|---|
| any letter | Add to the search. |
| `Backspace` | Take the last character off the search. |
| `Ctrl`+`U` | Empty the search. |
| `Down`, `Ctrl`+`N`, `Ctrl`+`R` again | Choose the next match. |
| `Up`, `Ctrl`+`P` | Choose the one before. |
| `Enter`, `Tab` | Put the chosen line in the editor, where it can be changed, or run with `Enter`. |
| `Ctrl`+`G`, `Ctrl`+`C` | Leave, with the line as it was before the search. |

The list is drawn below the prompt on a terminal that says how wide
it is, which the desktop's Terminal and an ordinary serial terminal
program both do. On one that does not, the chosen match is shown on
the prompt's own line instead: `search> fetch  ->  fetch
http://example.test/other`.

### Completion

`Tab` completes the word the cursor is in.

- **At the start of a statement** (the start of the line, or after
  `|`, `(`, `;`, `{`, `=>` or `else`) the word is completed as a
  name: the language's own words and built-ins, every command this
  shell has, and the functions defined on the line. A word there with
  a `/` in it (`./`, `scripts/`) is a script's path, and is completed
  as a path.
- **After `$`**, the names in scope on the line (`let`, `for`, a
  function's parameters, `$in`, `$args`).
- **After `run` or `use`**, the programs (and modules) in your store
  and the system's.
- **Anywhere else** it is completed as a path: the names in the
  folder the word names so far, through the shell's view. A folder
  gets a `/` after it. Paths into an accepted share (`@NAME/...`)
  complete too.

When one name fits, it is filled in, with a space after it unless it
is a folder. When several fit, the part they share is filled in and
they are listed under the line.

Names are completed by the same library the Editor and `mshls` use
(`lib/complete.zig`); what it misses is under
[Known limits](#known-limits-and-bugs).

### The startup script

Before the first prompt the shell prints a banner and runs one script
in the session's own interpreter, so what it defines is yours for the
whole session. It is the first of these that can be read:

1. `conf/msh/startup.msh` in the shell's view: yours to write;
2. `boot/conf/msh/startup.msh`: the one that comes with the system.

The second exists only where the view holds `boot/`, which is the
system's console and the development boot. In a session, whose view
is a home, the home's own `conf/msh/startup.msh` is the only
candidate, and a session starts with nothing defined unless the user
writes one.

The system's default does three things:

```msh
cat boot/etc/motd
source boot/conf/msh/update.msh
def alive { ps | where state == alive }
```

It shows the message of the day, defines the updating commands
(`update`, `update-check`, `update-server`, `update-now`,
`restart-with`: they are msh functions, see [Updating](updating.md)),
and defines `alive`. Writing your own `conf/msh/startup.msh` on the
system volume replaces all of that, so begin it with `source
boot/conf/msh/startup.msh` to keep it.

A startup script that fails prints `script error: ` and the message.
The prompt still comes, with whatever the script defined before it
failed.

### Finding out what there is

- `help` answers a summary of the shell's commands and of the
  language, then the names of the documentation's pages.
- `help NAME` shows a command's page (`help ls`, `help where`); the
  same pages are under [Commands](commands/README.md).
- `help commands` lists every command by what it is for, and `help
  docs` lists every page of this documentation. `help msh` is the
  language's own page and `help msh-shell` is this one.
- `signature NAME` answers what a command takes and answers, as the
  interpreter checks it: `(signature ls).returns`.

`help` answers a string like any command, so a long page can be cut
down: `help ls | lines | first 20`. There is no pager.

A shell whose unit did not give it the documentation still answers
`help` alone, and says for `help NAME` that it was not given it.

### Keeping what a line shows

`> path` at the end of a pipeline writes what the prompt would have
shown to a file. It is `| save path` in another spelling.

```msh
ls? | sort-by size --desc > listing.txt
ps | where state == alive | to-data | save alive.msh
```

The first writes the table as you would have seen it, as text. The
second writes it as [data](msh-data.md), which `open alive.msh? |
from-data` reads back as a table. The file is written whole or not at
all: the new contents go to a new file beside the old, which then
takes its name, so a failure part-way leaves the old file as it was.
The folder must already exist. [`save`](commands/save.md) and
[`write`](commands/write.md) have the details.

### Scripts and programs from the prompt

`source path` reads a file of msh and runs it **in your session**:
each top-level statement's value is shown as if you had typed it, and
what it defines stays defined. It answers a result, `err not_found`
for a file that is not there.

A script's **path typed as a command** runs it as a program of its
own: `data/test.msh`, `./report.msh 2026 december`. A command name
that holds a `/` or ends in `.msh`, and is no command or function,
is taken for a script in your files, and the line is `run mshrun
PATH WORDS...`: its own domain and memory, the words after the path
as `$args` (a list of strings), and nothing it defines left behind.
A file that is not there says so (`no such script in your files`).
Use `source` to run one inside the shell instead.

`run NAME [path] [words...]` starts a **program** from a store, in a domain of
its own, and answers a result holding the value the program made:
`run ps? | where state == alive`. The shell looks in its own store
first (`img/` in its view) and then in the system's, if it was given
it. `install NAME` copies a program or a module from the system's
store into your own. What a program is, what a store is, and what
happens between `run` and the value are on [the shell's
page](shell.md#running-a-program) and [the filesystem's
page](filesystem.md#programs-are-files-in-a-store). Running a script
as a program, with only what it is given, is on [Scripts and
programs](msh-scripts.md).

While a program runs it has the console, and the editor is not
reading. There is no way to put one in the background or to stop it
from the keyboard.

### Leaving

`exit` prints `bye` and ends the shell. What that means depends on
what the shell was:

- at the system's console and in the development boot the shell is
  the unit the system cannot do without, so the machine shuts down;
- at a session's console the session ends, and everything started
  under it is stopped;
- in the desktop's Terminal only that shell ends. The rest of the
  desktop session carries on.

## In detail

- **The line.** 512 bytes. Keys typed into a full line are dropped.
  The editor takes UTF-8 and passes it through, but the cursor keys,
  `Backspace` and `Delete` move by one byte.
- **Console.** Output goes through one shared page to whatever serves
  the console (a serial driver, a session's console, the Terminal's
  window); a line end in a value becomes a carriage return and a line
  feed on the way. Keys are read up to 64 bytes at a time.
- **History.** `lineedit.history_bytes` is 16 KB. A line with a
  control character in it, or longer than 512 bytes, is never kept
  (which also guards the file: a damaged line in it is skipped when it
  is loaded). The file is written with the same whole-file replacement
  as `save`, after each line that changed the history.
- **Search.** The search text is at most 64 bytes; eight matches are
  shown, the rest are reached by narrowing. The terminal's width is
  asked for each time a search starts (a cursor-position request from
  the right edge), and an answer narrower than 20 columns is ignored.
- **Completion.** At most 32 candidates, each at most 64 bytes; a
  folder's listing is read up to 4096 bytes of names. The commands
  offered are the command reference's (`lib/cmdindex.zig`, written
  by `zig build cmdref`) that this shell has: those its families
  answer a signature for, and its own (`command_names` in
  `user/shell.zig`).
- **Memory.** A line has 2 MB, reset before each line; a call's and
  a loop turn's temporaries are given back inside it as they end
  ([how](shell.md#the-interpreters-memory)). What
  `let` and `def` bind lives in a 1 MB pool of 256-byte chunks for the
  length of the session. Both are inside the shell's budget.
- **Sign-in.** A shell started with `arg: 1` in its unit asks. The
  name is at most 16 bytes and the passphrase 128; the passphrase's
  copies are wiped after the session manager has answered. When the
  manager does not answer, the console says so and asks again after
  two seconds.
- **Units.** `boot/conf/units/msh-serial.msh` (the system's console),
  `boot/conf/session/msh.msh` (a session's console),
  `boot/conf/sessiongui/terminal.msh` (the Terminal),
  `boot/conf/units/msh.msh` (the development boot). Two more,
  `gshell.msh` and `gui-tshell.msh`, wire the same shell to a
  graphical console for the drills.

## Known limits and bugs

- **Completion reads only the line being typed.** The functions you
  defined and the variables you set at earlier prompts are not
  offered (they live in the session's interpreter, which completion
  does not ask), nor are the updating commands the startup script
  defines. Not offering a name does not mean it is not there: `help
  commands` is the list.
- **The line editor's word is whatever lies between spaces**; a
  candidate keeps what is before the name in it (`(fil` becomes
  `(filter`), but a path with a quote in it is not understood.
- **No list appears as you type**: completion here is on `Tab`. The
  Editor offers it by itself.
- **`Escape` leaves a search only when the next key arrives**, and
  that key is swallowed. `Ctrl`+`G` leaves at once.
- **No sign-out at the system's console.** `exit` shuts the machine
  down; there is no way to hand the console back to the sign-in
  question.
- **`Ctrl`+`C` does not interrupt a running command**, and there are
  no background commands. A command that waits forever holds the
  prompt until it is stopped from elsewhere.
- **Two shells, one history file.** Each shell reads the file when it
  starts and writes its own whole history back. Two Terminals open at
  once do not merge: the one that wrote last is what the next shell
  starts from.
- **The Terminal's shell is given less than a session's console.**
  Its unit gives it no line to the session manager, so `share`,
  `shares`, `accept-share`, `unshare` and `passwd` are not available
  there. (It was given no system store either until 2026-12-10, so
  `run`, `use NAME` and `install` found nothing; `mshlint` now says so
  of any session shell unit without one.)
- **A session's shell starts silent.** There is no system default
  startup script for a home, so `alive` and the updating commands
  exist only at the system's console.
- **The editor counts bytes.** Moving or deleting inside a character
  that is more than one byte can split it. The line is then refused as
  invalid UTF-8, not run.
- **There is no pager** and no search across the documentation; a
  long `help` page scrolls past. The desktop's Terminal keeps the last
  1000 lines to scroll back through.
- **The summary `help` prints is written by hand** and lists the
  commands a shell commonly has, not exactly the ones this shell was
  given.

## Dig deeper

- [The msh language](msh.md) and its pages: [values](msh-values.md),
  [pipelines](msh-pipelines.md), [decisions and loops](msh-control.md),
  [functions](msh-functions.md), [failure](msh-errors.md),
  [shapes](msh-shapes.md), [data](msh-data.md),
  [modules](msh-modules.md).
- [Scripts and programs](msh-scripts.md): a script with only what its
  unit gives it. [Tools for writing msh](msh-tools.md): the formatter,
  the linter, the language server.
- [The shell](shell.md): how the program is built, the `run`
  handshake, the interpreter's memory.
- [The desktop](desktop.md#the-terminal): the Terminal's window, its
  keys and scrolling.
- Source: `user/shell.zig` (sign-in, startup, the read-run-show loop,
  completion, `help`), `user/lineedit.zig` (the editor, the history
  and its search, with host tests), `user/tty.zig` (console output),
  `user/term.zig` (the Terminal's window),
  `boot/conf/msh/startup.msh`, and the `shell` and `serial` rows of
  the gate in `tools/runner.zig`, which type at a real prompt and
  check what comes back.
