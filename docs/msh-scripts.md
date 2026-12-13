# msh scripts and programs

## In one breath

A script is a file of msh statements, and on moss a script can be a
whole program: the login screen, the first start's setup, the top bar,
the dock, Files and Settings are all `.msh` files. One program,
`mshrun`, runs them. It reads the script, runs it statement by
statement, and exits.

The thing to understand before writing one is where a script's power
comes from. The language can do nothing to the system by itself.
Every command that touches a file, a socket, a window or another
program is supplied by `mshrun`, and `mshrun` can act only through the
capabilities it was handed when it started. Those are listed in a
**unit file** (or, for `run`, a manifest): a short record that says
"this script gets a read-only view of that folder, the display, and
nothing else". A script that was not given the network has no working
network commands, however it is written.

So writing a program is two files: the script, and the record that
says what it may touch.

## How it works

### Three ways a script runs

| How | Where it runs | What is shown | What it leaves |
|---|---|---|---|
| `source PATH` | Inside the shell that typed it, with that shell's commands. | The value of every top-level statement, as at the prompt. | Its `let`s and `def`s stay in the session. |
| `run mshrun PATH [WORDS…]`, or `PATH [WORDS…]` typed as a command | In a new domain, as `mshrun`, with what `mshrun`'s manifest gives; `$args` is the words. | Nothing on the way. | The value of the *last* statement is `run`'s answer. |
| A unit: `{ image: mshrun, script: PATH, … }` | In a new domain started by init, with what the unit file gives. | The value of every top-level statement, a line each in the system log, prefixed `mshrun: `. | An exit code. |

`source` is the quick way to try something, and it is not a program:
the script borrows the shell's authority and can change the session's
variables. The other two start `mshrun` in a domain of its own.

```msh
source notes/report.msh
run mshrun notes/report.msh
notes/report.msh                     # the same, typed as a command
./notes/report.msh december 2026     # $args is ["december", "2026"]
(run mshrun notes/report.msh)? | where size > 1kb
```

### What a script is given is what it can do

`mshrun` offers a script the language's own verbs (see
[the language](msh.md)) and a set of command families. Some are always
there. The rest are switched on by a capability, named by its **tag**
in the unit file's `give` list or by a kernel **grant**.

| Given | Commands it turns on |
|---|---|
| `{ tag: view, fs: PATH, ro: … }` | The [file commands](commands/README.md#files): `ls`, `cat`, `open`, `write`, `save`, `stat`, `mkdir`, `rm`, `mv`, `ln`, `tree`, `df`, `sync`, `source`, and `use` of a path. The view's top is the script's whole filesystem. `ro: true` makes every write answer `err denied`. |
| `{ tag: store }` | `use NAME`: modules from the system program store. Workers and `js-run` are also loaded from a store. A view that has an `img/` folder counts as the script's own store. |
| `{ tag: net, netview: … }` | [The network](commands/README.md#the-network), [TLS](commands/README.md#tls) and [HTTP](commands/README.md#http): `connect`, `listen`, `resolve`, `fetch`, `tls-connect`, `http-serve` and the rest. |
| `{ tag: net_control, … }` | The right to configure: `net-configure`, `wifi-join`, `wifi-leave`, `wifi-forget`. `net-admin` says whether the script holds it. |
| `{ tag: cert, file: … }` and `{ secret: … }` | A TLS server's certificate and key, for `tls-listen`. |
| `{ tag: display, … }` | [Windows and the display](commands/README.md#windows-and-the-display): `gui`, `apps`, `appearance`, `toggle-window` and the rest. `{ tag: font, … }` gives the window its type. `{ tag: display_control, … }` adds the right to change the resolution. |
| `{ tag: sess, … }` | [Accounts and sessions](commands/README.md#accounts-and-sessions): `login`, `enrolled`, `enroll`. |
| `{ tag: conf, … }` | [System settings](commands/README.md#system-settings): `sysconf-read`, and `sysconf-write` when the view is writable. |
| `{ tag: locale, … }` | [Language and region](commands/README.md#language-and-region): `fmt-date`, `fmt-number`, `locales` and the rest. |
| `{ tag: init, self: true }` | The unit commands, addressed to the init that started the script: `launch`, `dial`, `unit-up`, `unit-stop`, `unit-rows`, `power`. |
| `{ tag: fabric, unit: fabsvc }` | [`remote`](commands/remote.md), and the fabric half of the worker commands: `publish`, `lookup`, `notify`, `dial NODE NAME`. |
| `{ tag: picker, … }` | [`save-as`](commands/save-as.md) and the file commands' "open in the Editor". |
| `{ tag: clip, … }` | Copy and paste in the script's windows. |
| `grant: [spawner]` | Workers: `spawn`, `call`, `dispatch`, `await`, `race`, `serve`. Also `js-run`, `web-render`, a `page` widget and `isolate:` in a window. |
| `grant: [bootfs]` | Nothing for the script to call. It lets `mshrun` read the script itself from the boot archive. |
| (nothing) | [The system](commands/README.md#the-system): `log`, `sleep`, `now`, `date` and the hardware readers. The HTML and CSS readers (`html-parse`, `html-select`, `html-text`, `html-style`, `css-parse`). |

There are two ways a missing capability shows.

- **The command is not there.** The window, account, settings, locale
  and `remote` commands exist only when their capability was given.
  Without it the script stops with `unknown command`.
- **The command is there and refuses.** The file, network, worker and
  unit commands are always named, so that one script can run with or
  without them, and each fails when used without its capability:
  `no filesystem view was given to this script`, or a `spawn` that
  stops the line. A few are written to answer quietly instead, so a
  settings page can ask before it shows anything: `net-ifaces` answers
  an empty list and `net-admin` answers `false`.

### A script as a unit

A unit file is an msh *data* record (see [data](msh-data.md)): it
cannot run anything, it only describes. This is the smallest real one
in the tree, `boot/conf/units/script-hello.msh`:

```msh
# A script as a unit: mshrun runs scripts/hello.msh from the archive
# (a read-only view of boot/) once at boot, logging what it renders.
{ image: mshrun, script: scripts/hello.msh, grant: [log], oneshot: true, profiles: [system],
  give: [{ tag: view, fs: boot, ro: true }] }
```

and the script it runs, `boot/scripts/hello.msh`:

```msh
# The unit drill's script: a value per line, rendered to the log.
let units = ((ls conf/units)? | len)
echo "hello from a script: ${units} units in the archive"
```

At boot the log gains one line, `mshrun: hello from a script: … units
in the archive`. The `let` shows nothing because its value is nothing.

The keys that matter for a script:

| Key | What it says |
|---|---|
| `image: mshrun` | The program that runs scripts. |
| `script: PATH` | The script, as a path in the view the unit gives, handed whole however long (up to 1024 bytes). With `grant: [bootfs]`, a path found in the boot archive is read from there first, so a system script needs no view at all. |
| `give: [ … ]` | The capabilities, each with its tag. See the table above, and [unit files](boot.md#unit-files) for where init gets each one. `optional: true` on a line lets the unit start without it. |
| `grant: [ … ]` | Kernel grants: `log` (always wanted), `spawner`, `bootfs`, `introspect`. |
| `budget: { user: 16mb }` | The memory the script's domain may use. The default is 8 MB; a windowed program in the tree asks for 16 MB to 24 MB. |
| `profiles: [ … ]` | The boots in which init starts the unit by itself. With none, the unit is lazy: it starts when something asks for it (`launch`, `dial`, or another unit's `give`). |
| `oneshot: true` | The unit is a step: it is expected to finish. Units that name it in `after` start when it exits 0. |
| `after: NAME` | Start when the step `NAME` has finished. |
| `words: [WORD, …]` | Words for the script, its `$args`, as a shell hands a script the words after its path. |
| `restart: { max: N }` | How many times init runs it again after it dies. With `period: S` the count is of deaths in a row that each came within S seconds of the unit's start: a life that lasted S seconds earns the budget back. |
| `instead: NAME` | Out of restarts and left down, init starts the unit `NAME` in its place, once, and says so in the log. |
| `essential: true` | When this unit exits, the system (or the session) shuts down with its exit code. |
| `arg: 3` | Serve the script as a service instead of running it once. See [a script as a service](#a-script-as-a-service). |

### Exit codes, and what failure does

A script that runs to its end exits 0. A script that stops on an error
exits 1, after saying `mshrun: PATH: MESSAGE` (as a warning in the
log, or on the console when it has one). That covers a failed command,
a `?` on an `err` at the top level (`unhandled err …`), and a script
that cannot be read. A panic inside `mshrun` exits 255.

What init does with the code depends on the unit:

- **A `oneshot` step with no restart budget** is how drills are
  written: a non-zero exit shuts the system down with that code.
- **A `oneshot` step with `restart: { max: N }`** is run again, up to
  N times. Out of tries, it is left down and what waits on it is not
  started (and its `instead`, if it names one, is). The first start's
  setup is one of these.
- **Any other unit** is restarted while it has restart budget left,
  and then left down. One with no budget (every app) that exits 0, as
  an app does when its window is closed, is simply down until it is
  started again (the dock): `init: unit exited (exit 0); down until it
  is started again`, an info line, not trouble. A non-zero exit says
  `init: unit failed (exit N) ...`, a warning.
- **An `essential` unit** ends the system or the session whatever the
  code was.

Under `run mshrun PATH`, the shell reports a non-zero exit as a line
on the console, and `run` still answers `ok`.

### Windows: a script as an application

A script that holds a display opens a window with
[`gui`](commands/gui.md). It gives a starting state and two functions.
`view` turns the state into a tree of records that describes the
window. `update` takes the state and an event (a button pressed, a
list row chosen) and answers the next state. The script never draws
and never loops; `gui` returns when `update` answers a state with
`done: true` or the window is closed.

This is the whole of `boot/scripts/demo.msh`, the Demo application:

```msh
let final = (gui {
    init:  { n: 0 }
    title: "Demo"
    width: 340
    at:    { x: 120, y: 180 }
    view: (fn [state] {
        {
          kind: "column"
          children: [
            { kind: "label", text: "a demo app launched from the dock" }
            { kind: "label", muted: true, text: ("taps: " + (str $state.n)) }
            { kind: "button", id: "tap", label: "tap me", variant: "primary" }
          ]
        }
      })
    update: (fn [state, ev] {
        match $ev.id {
          "tap" => { { n: ($state.n + 1) } }
          _ => $state
        }
      })
  })
echo "demo: closed"
```

What makes it an *application* is its unit file. An `app` record puts
it in the session's catalog, which is what the dock is built from:

```msh
{
  app:       { name: "Demo", description: "Explore Moss controls and interface examples", icon: squares-four, window: "Demo", dock: true, order: 20 }
  image:     mshrun
  script:    scripts/demo.msh
  budget:    { user: 16mb }
  grant:     [log, bootfs]
  essential: false
  give: [
    { tag: clip, unit: clipsvc }
    { tag: display, session: true }
    { tag: font, session: true }
  ]
}
```

- `app.name`, `description` and `icon` are what the dock shows. The
  icon is a name from the system's icon catalog; an unknown one makes
  the unit file invalid.
- `app.window` must equal the script's `title:`. It is how the dock
  finds a running window to raise it instead of starting a second.
- `dock: true` pins it; `order` sorts it.
- There is no `profiles`, so the unit is lazy. The dock starts it with
  `launch`, and closing the window ends only this program.
- `{ tag: display, session: true }` passes on the session's own
  display. This script holds no filesystem view at all: it could not
  read a file if it tried. Files (`conf/sessiongui/explorer.msh`) adds
  `{ tag: view, fs: "", ro: false }`, which in a session is the user's
  home and never the disk.

From a script, [`apps`](commands/apps.md) lists the catalog and
[`launch`](commands/launch.md) starts one by its unit name.

The forms shown before anyone has signed in are the same thing with
one more key: `trusted: true` asks the compositor for the login
surface, which it grants only to a program holding the login token
(`{ secret: conf/trust.token }` in the unit). `boot/scripts/first-boot.msh`
is two such forms and six lines that decide their order.

### Workers: more than one domain

A script that holds a spawner can hand work to other domains.
`spawn { … }` starts a **worker**: another `mshrun` whose handler is
that block. `call` sends it a value and waits for the answer; the
handler runs there with `$in` set to what was sent.

```msh
let double = (spawn { (int $in)? * 2 })?
(21 | call $double)?
let size = (spawn { (stat $in)?.size })?
("data/x.txt" | call $size)?
close $double
```

| Command | What it does |
|---|---|
| [`spawn`](commands/spawn.md) `BLOCK` | Start a worker; answers a `worker` handle. |
| `VALUE \|` [`call`](commands/call.md) `$w` | Send a value, wait, take the answer. |
| `VALUE \|` [`dispatch`](commands/dispatch.md) `$w` | Send a value and return at once. |
| [`await`](commands/await.md) `$w` | Take a dispatched worker's answer, waiting if it is not ready. |
| [`race`](commands/race.md) `[$a, $b]` | Wait for the first of several dispatched workers to finish; answers that worker. |
| [`serve`](commands/serve.md) `$listener BLOCK` | A fresh worker for each network connection, with `$in` as the socket. |
| [`close`](commands/close.md) `$w`, [`status`](commands/status.md) `$w` | End a worker now; ask whether it is `alive` or `closed`. |
| [`publish`](commands/publish.md), [`lookup`](commands/lookup.md) | Offer a worker to the fabric under a name; get a handle to one another node offered. |

The rules that follow from a worker being a separate domain:

- **Only data crosses.** The handler's text, the value sent and the
  value answered are msh data. The handler sees `$in` and none of the
  caller's variables, and it cannot answer a function, a handle or
  bytes.
- **A worker reads files as its caller's agent.** If the caller has a
  filesystem view, the worker gets a fresh one derived from it.
- **The handler is a function.** A `?` inside it on an `err` ends the
  call with that `err`; any other value comes back as `ok`.
- **A worker dies with its handle.** When the last value naming it is
  dropped, or on `close`, its domain is destroyed. A script that exits
  leaves no worker behind.
- **Four at a time**, each with 12 MB of memory. `serve` uses the same
  four slots.

Two workers dispatched before either is awaited run at the same time:

```msh
let a = (spawn { $in * 2 })?
let b = (spawn { $in + 100 })?
(1 | dispatch $a)?
(2 | dispatch $b)?
(await $a)? + (await $b)?
```

### A script as a service

With `arg: 3`, `mshrun` does not run the script once. The script *is*
a handler, and `mshrun` serves it for as long as init keeps the unit
up: each call runs the script with `$in` as the request and sends its
value back. This is `boot/conf/units/doubler.msh` and the script it
names:

```msh
{ image: mshrun, arg: 3, script: scripts/doubler.msh, grant: [log, bootfs] }
```

```msh
$in * 2
```

Another program reaches it with [`dial`](commands/dial.md), which asks
init for the unit (starting it if it is down) and answers a handle
that `call` drives:

```msh
let s = (dial doubler)?
(7 | call $s)?
```

Unlike a worker, the service is init's: init supervises it, and it
outlives whoever dialled it. Each call starts from a fresh
interpreter, so a service keeps nothing between calls except what it
writes to a file.

### Modules in a script

`use path/to/file.msh` reads a module through the script's view like
any file. `use NAME` looks in a program store, so the unit must give
one: `{ tag: store }` (in a session, `{ tag: store, session: true }`),
or a view whose top has an `img/` folder. Without a store, `use math`
fails. See [modules](msh-modules.md).

### Checking a script before it runs

`mshfmt` formats a script and `mshlint` says what the interpreter
would only say when the line ran: an unbound variable, a `match` that
does not cover its cases, and, for a unit file, a key init does not
read. Both are on the [tools page](msh-tools.md). Every `.msh` file
under `boot/` is kept formatted and lint-clean by the build.

The system's own scripts are tested by booting them. A **drill** is a
boot profile whose units are steps; a script step that exits non-zero
fails the boot, so a drill script is a list of statements that each
either pass or stop it. `boot/scripts/net-drill.msh` and
`boot/scripts/web-drill.msh` are long examples. The graphical scripts
are driven by a test harness that presses keys and reads the screen.
See [testing](testing.md).

## In detail

- **Where the script is read from.** A path a person named (`run
  mshrun PATH`, or a path typed as a command) is in the caller's view
  and is read only there: a file of the same name in the boot archive
  is not the one they meant. A unit's `script:` is an archive path: if
  the unit grants `bootfs` and the archive holds it, from the archive,
  even when the unit also has a view; otherwise from the view. With
  neither, `mshrun` exits 1: `not in the boot archive (and no view was
  given)`. The shell says which it is when it starts `mshrun` (the
  boot message `arg_text`, flag `in_view`).
- **The arguments.** The path, and for `run mshrun PATH WORDS…` the
  words after it, arrive whole: up to 24 bytes in the boot message
  itself, more (at most 1024) in a buffer handed with it. Nothing is
  cut short; a longer line fails at the prompt with a message. The
  words are `$args`, a list of strings (empty for none and in a
  sourced script; a unit's are its `words:`). There is no environment; what a
  script needs to know besides it reads from a file in its view or is
  told through `$in` as a worker or service.
- **`run mshrun`.** The manifest (`boot/conf/units/mshrun.msh`) gives
  the script the shell's whole filesystem as a writable view, the
  system store, a spawner and the boot archive. `run` adds the console
  and a result buffer. In a user's session the "whole filesystem" is
  that user's home. It is given no network, no display and no init.
- **The result.** With a result buffer, the last statement's value is
  written into it as data and nothing is rendered. A last value that
  is not data (a function, a result, a handle, bytes) is not
  delivered, and `run` answers `ok` with nothing. One too large for
  the buffer (8 pages) exits 1: `the result does not fit the out
  buffer`.
- **Rendering as a unit.** Each top-level statement's value is
  rendered when the statement finishes, so a script that then waits in
  a window or a server has already said what came before. A line is
  cut at 248 bytes in the log. With a console (`{ tag: console, … }`)
  the text goes there instead.
- **Memory.** The interpreter has 1 MB for evaluation and a
  1 MB pool for what the script binds, both inside `mshrun`. A call
  and a turn of a loop give back what they used when they end, so a
  script that loops for as long as it runs stays the size of one turn. Running
  out exits 1 with a message that says which one and how full it was.
  A long-running `gui` holds its whole program in the arena for as
  long as its window is open.
- **Roles.** `arg` unset or 0 runs a script. `arg: 1` is the fabric's
  remote stage (what [`remote`](commands/remote.md) runs on another
  node). `arg: 2` is a worker. `arg: 3` is a service. Only 0 and 3 are
  written in unit files.
- **A handler is at most 8 KB of text.** That is the room a worker
  or service has for it. `spawn` itself accepts up to 32 KB, and the
  worker then refuses anything over 8 KB (`the worker refused the
  handler`); a service's script longer than 8 KB is cut there.
- **Narrowing a view.** [`fs-derive`](commands/fs-derive.md) swaps the
  script's view for a narrower one of a folder inside it, and
  [`fs-leave`](commands/fs-leave.md) goes back. Up to six deep. Files
  uses it to lock a window to one folder.
- **A session's units.** In a user's session the units come from
  `conf/units/` in the home when it has any, and otherwise from the
  system's template for a session. `{ tag: X, session: true }` passes on a capability the
  session itself was given; a session cannot hand out what it does not
  hold.

## Known limits and bugs

- **A script takes no arguments.** There is the script's path and
  nothing after it.
- **A script's path is at most 24 bytes**, in a unit file and under
  `run`.
- **Under `run`, a script prints nothing** on its way: only its last
  value comes back. As a unit, only values are shown; `log` writes a
  line to the system log from anywhere.
- **`exit` is not a command in a script.** A script ends at its last
  statement or at an error.
- **A missing capability is found when the line runs**, not when the
  script is read. `mshlint` checks names and structure; it does not
  know what a unit gives.
- **An unknown key in a unit file is ignored by init.** A misspelt
  `give` tag is a capability the script never receives. `mshlint`
  catches an unknown top-level key, not a wrong tag.
- **`gui` does not always refuse what it cannot do.** `isolate: true`
  without a spawner runs `update` in the script's own domain, and
  `node:` with an unreachable node runs the application here, both
  without saying so.
- **No way yet to add an application without a unit file in place.**
  The desktop's applications are the unit files the system was built
  with; there is no "install an application" command.
- **A service handles one call at a time** and keeps no state between
  calls.
- **A published worker serves one client at a time.**
- **A service script over 8 KB is cut silently**, and will most
  likely then fail to parse on its first call.

## Dig deeper

- [The language](msh.md) and its pages: [values](msh-values.md),
  [pipelines](msh-pipelines.md), [decisions and loops](msh-control.md),
  [functions](msh-functions.md), [failure](msh-errors.md),
  [shapes](msh-shapes.md), [data](msh-data.md),
  [modules](msh-modules.md).
- [msh at the prompt](msh-shell.md) for `run`, `source` and the
  interactive side; [the tools](msh-tools.md) for the formatter, the
  linter and the editor support.
- [Every command](commands/README.md), a page each, with what each
  needs.
- [Boot and init](boot.md#unit-files) for every unit key and `give`
  line; [filesystems and views](filesystem.md) for what a view is and
  what a manifest in the program store looks like; [the
  shell](shell.md) for how `run` starts a program.
- Source: `user/mshrun.zig` (the runner: its roles, what it wires and
  under which capability), `user/workcmds.zig` (workers, services,
  units), `user/guicmds.zig` and `user/guieval.zig` (windows),
  `user/fscmds.zig` (files), `user/init.zig` (`parseUnit`, the step
  and restart rules).
- Examples: `boot/scripts/` (every system script) beside
  `boot/conf/units/` and `boot/conf/sessiongui/` (the unit files that
  run them).
