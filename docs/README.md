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
| [Updating](updating.md) | `update` and what it checks before it installs anything; serving updates from the build computer. |
| [Wi-Fi](wireless.md) | Joining a wireless network, the commands, what is saved and what is not done. |

## Reference

| Page | What it covers |
|---|---|
| [The msh language](msh.md) | The language itself, for someone writing it: values, pipelines, `if` and `match`, functions, results and `?`, shapes, data, modules. Every example is run by the tests. |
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
| [The shell](shell.md) | msh and the mshl language: pipelines of values, verbs, functions, data files, the line editor, `run` and `install`. |
| [Testing and debugging](testing.md) | The gate, its drills, the ReleaseSafe rows, soak and filter, the hang watchdog and trace ring, the debugging recipes that have paid off. |

## Where these pages are read

One source, three places, and one reader between them
(`lib/markdown.zig`), so none can say what the others do not:

- **The site.** `zig build docs` writes every page as HTML into
  `zig-out/site` (`tools/docsite.zig`); the repository's Documentation
  workflow publishes that to GitHub Pages on every push that touches a
  page.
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
terminal only), and search across pages.

## Diagrams

Diagrams are [Mermaid](https://mermaid.js.org/), which GitHub and the
site draw; inside moss `help` shows a diagram's source, which is
written to be read. They show the real mechanism — a real tree, a real sequence of
messages — not decoration; when a diagram and the prose disagree, that
is a bug in the page.
