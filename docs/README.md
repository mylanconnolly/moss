# moss documentation

These pages explain how moss works: what the system does, why it is
built the way it is, what it does today, and what it does not do yet.
They sit beside the three working documents at the repository root —
[ROADMAP.md](../ROADMAP.md) (decisions and milestones),
[DESIGN.md](../DESIGN.md) (the architecture narrative, "as built"), and
[HACKING.md](../HACKING.md) (building, debugging, extending) — and point
into them for the deepest detail.

## How to read these pages

Every page has the same shape:

1. **In one breath.** A plain-language explanation for someone who has
   never touched a kernel. If you read only this, you know what the thing
   is for.
2. **How it works.** The mechanism, with diagrams where a picture says it
   better than prose: what is on disk, who can see what, what happens in
   which order.
3. **In detail.** The exact behavior as built — names, sizes, limits,
   protocol shapes — for someone changing the code.
4. **Known limits and bugs.** What is deliberately not done, what is
   known to be wrong, and where that is tracked.
5. **Dig deeper.** Pointers into DESIGN.md, HACKING.md, and the source.

Two rules govern every page. **Grounded in truth:** a page describes the
system as it is in the same commit, checked against the code and the
tests, never as it is planned to be — plans live in ROADMAP.md, and a
page says "not yet" where that is the truth. **Layered, not diluted:**
the plain version at the top is simpler, never less true, than the
detail below it.

## Using moss

For someone sitting at a machine that runs it.

| Page | What it covers |
|---|---|
| [Getting started](getting-started.md) | From nothing to a desktop on a Raspberry Pi 5: the SD card, installing to the drive, the first start's three questions, updating. |
| [The desktop](desktop.md) | Signing in and out, the applications, windows, the keys, saving files, the terminal. |
| [The keyboard](keyboard.md) | Layouts and switching between them, shortcuts on any layout, the Compose key, sticky, slow and bounce keys, repeat, the settings file. |
| [Updating](updating.md) | `update` and what it checks before it installs anything; serving updates from the build computer. |
| [Wi-Fi](wireless.md) | Joining a wireless network, the commands, what is saved and what is not done. |
| [Notices](notices.md) | The messages programs leave for you: who may post one, how each says who posted it, the commands, the limits, the history in your home. |
| [Known-bad sites](sitecheck.md) | Lists of malware and phishing sites kept on the machine and asked before a page is opened, and resolvers that refuse such names: who holds what, the lists on offer and their terms, the commands. |
| [Exact arithmetic](arithmetic.md) | Why `0.1 + 0.2` is `0.3` here: how the Calculator and msh keep numbers exactly, how to read an answer (`0.(3)`, `…`, `≈`), what is refused and why. |

## msh

The language of the prompt and of every script, a page for each part.
Every example that begins with `>` is run by the tests.

| Page | What it covers |
|---|---|
| [msh](msh.md) | What the language is, a first look at all of it, and every built-in in one table. Start here. |
| [Values and types](msh-values.md) | Numbers, strings and what goes inside them, bools, nothing, lists, records, tables, bytes; the operators; variables. |
| [Pipelines and verbs](msh-pipelines.md) | How a pipeline is read, and every verb: `where`, `sort-by`, `select`, `get`, `map`, `filter`, `reduce` and the rest. |
| [Decisions and loops](msh-control.md) | `if` and `match` as values, every pattern, how a `match` is checked for missed cases, `for` and `while`. |
| [Functions](msh-functions.md) | `def` and `fn`, the input, blocks, functions that make functions, what a function can see. |
| [When things fail](msh-errors.md) | Results, and `match`, `?` and `try`. |
| [Shapes](msh-shapes.md) | Saying what a value must look like; `check`; signatures. |
| [Data](msh-data.md) | Values as text: the notation of every settings file, JSON, bytes. |
| [Modules](msh-modules.md) | `use`, the modules that come with the system, writing one. |
| [At the prompt](msh-shell.md) | Where a prompt comes from and what it can reach, the keys, history, completion, the startup script, `help`. |
| [Scripts and programs](msh-scripts.md) | A script as a program: what it is given and so which commands it has, running at boot, windows, workers. |
| [Tools](msh-tools.md) | The formatter, the linter, the language server, the grammar. |

## Reference

| Page | What it covers |
|---|---|
| [Commands](commands/README.md) | Every command msh can run, a page each: what it takes and answers as the interpreter checks it, what it does, examples, and what it needs. `help NAME` shows the same page. |

## How moss is built

For someone reading or changing the system.

| Page | What it covers |
|---|---|
| [The kernel](kernel.md) | What the kernel provides and refuses to; domains, capabilities, budgets, threads and scheduling, teardown, memory, the EL2 host, the security posture. |
| [IPC and services](ipc.md) | Channels, notifications, shared buffers, capability transfer, badges and client identities, peer death, rings, threads, typed protocols, the boot protocol. |
| [Boot and init](boot.md) | The boot sequence, the boot archive, root and init, unit files and `give` lines, profiles and drills, supervision, shutdown. |
| [Devices and drivers](drivers.md) | Drivers as sandboxed programs: PCI enumeration, virtio, MSI-X through the ITS, DMA through the SMMU, the console, entropy, the block driver's transports. |
| [Filesystems and views](filesystem.md) | The tiers of the system volume, what a view is, what a program and a user session can see, home volumes, program stores and manifests, and where `run` finds a program. |
| [Storage](storage.md) | The block driver, fssvc's data path, and mossfs: copy-on-write, checksums, transaction groups, compression, encryption, hashed directories, the host test suite, baselines. |
| [The web](web.md) | The web engine as libraries, page domains and their host/broker, `web-render`, and the Web app whose tabs are sandboxed pages. |
| [JavaScript](javascript.md) | The engine as a library with no authority of its own — ES2023, no machine code — what exists of it, and how test262 measures it. |
| [Networking](networking.md) | netsvc over virtio-net, the IPv6-native dual stack, network views and allowlists, sockets and doorbells, what the drills prove. |
| [Users and sessions](users.md) | Identities as keys, user records, login as unsealing, the session manager, sessions as domains, console login, logout, layered settings. |
| [The fabric](fabric.md) | Pooling machines: node identities and the root of trust, the join handshake and sealed transport, membership and placement, proxied channels and cap transfer. |
| [The hypervisor](hypervisor.md) | moss as an EL2 host: the VM syscalls, the userspace VMM, guest timers and vCPUs, device passthrough, a moss guest as a fabric node. |
| [The shell](shell.md) | The program behind the prompt: the capabilities it holds, how a reply becomes a value, how `run` starts a program, the interpreter's memory. |
| [Testing and debugging](testing.md) | The gate, its drills, the ReleaseSafe rows, soak and filter, the hang watchdog and trace ring, the debugging recipes that have paid off. |

## Where these pages are read

One source, three places, and one reader between them
(`lib/markdown.zig`), so none can say what the others do not:

- **The site.** `zig build docs` writes every page as HTML into
  `zig-out/site` (`tools/docsite.zig`); the repository's Documentation
  workflow publishes that to GitHub Pages on every push that touches a
  page. The site adds three things a browser can do: a light and a
  dark appearance (the system's, or the reader's choice, kept in that
  browser), search across every section of every page (press `/`; a
  search can be linked to as `?q=words`), and colour for msh examples.
  All three are one script; with scripts off the pages read the same
  without them.
- **Inside moss.** Every page is packed into the boot archive, which
  the filesystem serves read-only as `boot/docs`. At a shell, `help`
  lists the pages and `help ipc` shows one as text; `help docs` is
  this page. A system's help is therefore its own build's.
- **The repository.** GitHub renders the same files where they sit.

A page is plain Markdown, and the reader takes the part of it these
pages use: headings, paragraphs, lists, tables, fenced code, links,
`code`, **strong** and *emphasis*. Raw HTML, images and footnotes are
not read. A new page is a new file here and a row in the table above;
nothing else lists them. A link to another page is to its file
(`ipc.md#channels`), which each place rewrites for itself.

Not there yet: a Help window on the desktop (the pages are text in a
terminal only), and search across pages inside moss (the site has it;
`help` does not).

## Diagrams

Diagrams are [Mermaid](https://mermaid.js.org/), which GitHub and the
site draw; inside moss `help` shows a diagram's source, which is
written to be read. They show the real mechanism — a real tree, a real sequence of
messages — not decoration; when a diagram and the prose disagree, that
is a bug in the page.
