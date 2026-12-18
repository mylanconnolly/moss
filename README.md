# moss

A clean-slate, capability-based microkernel OS in Zig — modern 64-bit
hardware only, sandboxed by construction, IPv6-native, and designed from the
first commit to compose multiple machines into pooled hardware.

Every numbered phase of the original roadmap (0–11) is built and covered by
an automated test suite: from boot-to-banner, through user-mode capabilities
and domains, IPC with typed comptime-generated stubs, a userspace init with
supervision, interposition sandboxing, userspace virtio drivers, async
rings, a filesystem with per-process namespace views, dual-stack TCP/IP,
and a multi-node fabric doing cross-VM RPC with node-kill recovery under
per-node cryptographic identities.

## The documents

**[docs/](docs/README.md)** explains the system in layers — a plain
version first, then the mechanism with diagrams, then the detail and the
known limits — grounded in the code of the same commit. The three
working documents it points into:

- **[ROADMAP.md](ROADMAP.md)** — the plan of record: locked decisions with
  rationale, phased milestones with exit criteria, invariants no change may
  break, and the Phase 12+ pool of future work.
- **[DESIGN.md](DESIGN.md)** — the architecture narrative: how the pieces
  work together, with "as built" sections and the lessons each phase paid
  for.
- **[HACKING.md](HACKING.md)** — the practical guide: building, running,
  debugging, and extending (new syscalls, services, tests).

## Quickstart

Requirements: Zig **0.16.0** (pinned — see `mise.toml`) and QEMU
(`brew install qemu` on macOS; `qemu-system-aarch64` from your distro on
Linux, where every boot is TCG). `run-login`'s second seat wants a `nc`.

```sh
zig build check      # every drill in build.zig's variants list under QEMU (81 today, +6 again on a ReleaseSafe kernel) + host unit tests
zig build check -Donly=fs,ipc+rs   # a subset;  -Dsoak=10 repeats each test (intermittent failures);  -Djobs=1 runs one at a time;  -Dcopies=6 runs the selection six times at once;  tools/gate.sh is the whole gate, both architectures side by side
zig build run        # boot interactively (TCG; Ctrl-A X exits)
zig build run-hvf    # boot with Hypervisor.framework acceleration (Apple Silicon)
zig build -Darch=x86_64 run   # the x86_64 port (Limine on OVMF, x2APIC, VT-d, AMD-V) — KVM where available
zig build -Darch=x86_64 check # its gate: the same rows on OVMF + Limine, VT-d and nested AMD-V under KVM (-Dtcg: without KVM)
```

The x86_64 boot wants Limine (`BOOTX64.EFI` under the host's share
directory, or `-Dlimine=DIR`) and the x86_64 OVMF images QEMU ships.

### GUI input

On macOS, `zig build run-gui -Dgui-profile=guishell` opens the desktop
(login: `alice` / `alice-pass`). Tab belongs to the focused window: it
moves between form controls and completes commands in the terminal.
Alt-Tab switches windows; Shift-Tab moves backwards through a form.
Terminal arrows browse history and move the cursor; Home/End/Delete work too.
The desktop boots as node 1 of its own fabric, with three NICs: two on a hub
(the cluster segment, static 10.77.0.1; the second is a guest node's) and one
on QEMU's user network, leased by DHCP (10.0.2.15, outbound through the
host). Settings → Network shows the two the machine uses; Nodes lists the
fabric and, as an administrator, starts a guest node — a moss kernel in a
virtual machine with the second NIC passed through, joining as node 2 — and
checks it, runs a line of msh on it, and stops it.

`zig build run-gui -Dgui-profile=gui` opens the component gallery. It uses
shared sections, wrapping rows, buttons (including an inert disabled state),
scrollable text fields, switches and a checkbox laid out in a grid, and a
destructive action that confirms in a modal sheet (Escape cancels). Settings
uses the same components and theme palette.

Text fields support these editing gestures:

| Gesture | Action |
|---|---|
| Click / drag | Place the caret / select text |
| Left/Right, Home/End | Move the caret; add Shift to select |
| Option-Left/Right | Move by word; add Shift to select |
| Command-Left/Right, Command-A | Start/end of field, select all |
| Ctrl-A/E, Ctrl-B/F | Start/end, backward/forward |
| Ctrl-H/D | Delete backward/forward |
| Ctrl-K/U/W, Ctrl-Y | Kill to end/start/previous word, yank the last kill |
| Command-C/X/V (or Ctrl-C/X/V) | Copy/cut selection, paste from the session clipboard |
| Command-Z, Command-Shift-Z | Undo, redo (Ctrl-Z also undoes) |

Typing replaces selected text. Kill/yank stays within each field. Copy/cut
are disabled for password fields; paste is allowed. Clipboard access requires
a `clip` capability, provided to the session apps. Typing runs form one undo
step; paste, cut, and deletions are separate steps (32 steps per field).

Windows scroll when their content exceeds the available height. Use the mouse
wheel, Page Up/Down, or Home/End outside a text field; Tab and Shift-Tab reveal
the focused control automatically. Scrollbar tracks page on click. Applications
can also use nested `{ kind: "scroll", id: "details", h: 240, child: ... }`
viewports, `wrap: true` on labels, and positive `flex` weights on row children.

## Architecture at a glance

```mermaid
flowchart LR
  subgraph n1["node 1"]
    direction TB
    subgraph user["userspace, EL0 — every box an ordinary sandboxed process"]
      direction LR
      subgraph apps["apps"]
        alice["alice"]
        boxed["boxed"]
      end
      subgraph services["services"]
        init["init"]
        fssvc["fssvc"]
        netsvc["netsvc"]
        fabsvc["fabsvc"]
      end
      subgraph drivers["drivers"]
        blkdrv["blkdrv"]
        netdrv["netdrv"]
        consdrv["consdrv"]
      end
      apps ~~~ services ~~~ drivers
    end
    kernel["microkernel, EL2/EL1<br/>caps · domains · IPC · sched · MMU"]
    user -- "every interaction a channel, every authority a cap" --> kernel
  end
  subgraph n2["node 2"]
    peer["fabric peer<br/>remote spawn, proxied channels"]
  end
  n1 -- "fabsvc to fabric peer: TCP, sealed" --> n2
```

The kernel provides exactly: address spaces, threads, domains (the unit of
spawn/quota/teardown), capability tables with generational badged handles,
synchronous channels + notifications, and interrupt/fault delivery as
messages. Everything else — drivers, filesystems, networking, init,
supervision, the multi-node fabric — is userspace reached over channels,
and therefore interposable, sandboxable, and revocable.

## Test matrix

`zig build check` builds one kernel variant per test (in parallel) and
boots each under QEMU with the right machine config; tests self-report a
PASS marker and power off. Individual tests can still be run by hand:

| Test | Proves | Manual invocation |
|---|---|---|
| panic, fault | Panic handler; decoded fault reports | `zig build run -Dpanic-test` / `-Dfault-test` |
| pan | PAN as a safeguard: a syscall touches a range-checked user buffer outside a uaccess window and the CPU refuses it | `zig build run -Dpan-test` |
| sched | SMP: pinned + migrating threads under load | `zig build run -Dsched-test` |
| cpu | CPU budgets and partitions: a quarter-core domain throttled to its share, an unlimited sibling, a core reserved for one domain | `zig build run -Dcpu-test` |
| domain | Spawn/revoke/leak-check; no ambient authority | `zig build run -Ddomain-test` |
| ipc | Typed RPC, cap grants, fault-as-message, peer death | `zig build run -Dipc-test` |
| init | Userspace root+init: lazy activation, supervised restart, re-wiring | `zig build run -Dinit-test` |
| sandbox | Interposition proxy, nested domains, one-call subtree revocation | `zig build run -Dsandbox-test` |
| flap | Restart budget exhaustion escalates up the supervision tree | `zig build run -Dflap-test` |
| blk | Userspace virtio-blk; sync channels vs async rings, raced | `zig build run-blk -Dblk-test` |
| smmu | The IOMMU: the block drill with every DMA translated by the SMMUv3, then a rogue driver's DMA into a kernel page refused and recorded | `zig build run-blk -Dsmmu-test` |
| vm | The hypervisor: a userspace VMM runs a bare-metal EL1 guest in its own stage-2 world — trapped MMIO, vGIC-injected timer ticks, PSCI power-off | `zig build run -Dvm-test` |
| guest | A moss kernel as a guest of moss: booted by the VMM from a devicetree it wrote, PL011 and GIC emulated, PSCI over HVC; runs its userspace and powers off | `zig build run -Dguest-test` |
| vmnode | The pooling story: a moss guest with a passed-through NIC and entropy device (SMMU stage 2, LPIs injected as SPIs) joins the fabric as node 2 and takes a remote spawn | `zig build run -Dvmnode-test` |
| fs | Namespace views (badged caps) on real storage; persistence; reclamation on client death (a hundred views come and go through one domain, two dozen held to the grave, the next client fits) | `zig build run-blk -Dfs-test` |
| users | Users as keys, sessions as domains, homes as encrypted volumes: `apply` creates the users from the desired state, passphrase-unlocked identities in a custodian's care, two sessions at once under their own budgets, wrong passphrase and unknown user refused, each home a volume keyed from its identity with the system volume holding only ciphertext, work persisting across logins, layered settings with a locked key | `zig build run-blk -Dusers-test` |
| login | Console login: two users at two consoles at once, each session an init instance with msh holding the home as its whole filesystem; a refused passphrase, the other's files unnameable, out and back in, `run` from the system store and `install` into the home's own, a share offered, accepted, read through, refused a write, and withdrawn, seats freed | `zig build run-login` (interactive) |
| net | Dual-stack TCP through userspace netsvc; allowlist views | `zig build run-net -Dnet-test` |
| web | The web fixture servers: moss serves pages to moss over loopback, plain and over TLS by name, and a script fetches them — the first row of the browser arc; then `web-render` loads a page in a page domain and hands back its document | `zig build check -Donly=web` |
| browser | The desktop's Web app: a fixture over loopback TLS in a sandboxed page domain, screendumped; a second tab whose page paints a fake address bar stays inside its rect; a form filled from the keyboard and submitted, a bookmark, a find, a page with a web font and four pictures screendumped, a page styled by a linked sheet and its import, a download through the Save picker; close, quit, log out; the leak bar | `zig build check -Donly=browser` |
| webpage | Page domains: a native host spawns sandboxed pages holding one channel, brokers their fetches, and drives them — load, paint (the heading's colour is in the pixels), hover, click, dump; a page sent after a resource larger than its arena dies alone; teardown meets the leak bar; a scroll container takes the wheel to its end and a sticky header holds while the page scrolls past; a box widens on hover through a one-second transition on the host's ticks; a page naming Arial and its kin in every style gets each family's real face from its host, and none is read before | `zig build check -Donly=webpage` |
| acid3 | The Acid3 test rendered in a page domain with scripts on, its score printed (`mshrun: script: acid3 N/100`) when the test was fetched (`tools/fetch-acid3.sh`), the step skipped when not — a measurement the gate reports, never asserts | `zig build check -Donly=acid3` |
| jsrun | Script domains: `js-run` runs JavaScript programs in domains holding one channel to the shell that spawned them — a value and its printed lines come back, an uncaught exception, a syntax error and a runaway recursion come back as errors, and the domain is destroyed after each run; a module program is lent one directory as `moss:fs` and the place of its relative imports, writes through it, and can neither reach a view it was not lent nor climb out of the one it was; lent the network, its `moss:net` fetch goes through the page host's broker to the web fixture | `zig build check -Donly=jsrun` |
| flogin | Fabric login: a user whose record lives on node 1 logs in on node 2 — the session manager publishes itself to the pool, the record is fetched over the sealed link, the home is born on node 2 | runner only (two QEMUs on one segment) |
| rng | Userspace virtio-rng seeds the kernel CSPRNG via the entropy cap; getrandom fail-closed and policed | `zig build run -Drng-test` |
| fabric | Per-node identities (root-signed certs, signed DH, sealed transport): join, gossip, placement, death, rejoin, imposter refused, spawn authorization, revocation, a published service reached by lookup | `zig build run-cluster -Dfabric-test` |
| shell | msh scripted console session: typed pipelines (where/select/get over real listings), let/if/for/while/def, `>` redirection, data files, scripts and a startup script, tab completion, `run` of content-addressed programs whose results are values, and `run apply` making the volume match its desired state | `zig build run-shell` (interactive) |

Host-side unit tests (`zig build test`) cover the shared ABI (handles,
typed message codecs, rings, the boot archive), the devicetree parser,
the `lib/` modules (lz4, xts, fabric certificates, user credentials,
layered settings, the msh language),
and the full mossfs suite. `zig build fmt-test lint-test ls-test`
(host tree-sitter runtime needed for the formatter and the server:
`brew install tree-sitter`) runs the
mshl formatter's, lint's and language server's tests and checks every
`.msh` under `boot/` is formatted and lints clean.

## Layout

| Path | Contents |
|---|---|
| `boot/` | The boot tree packed into the archive: `etc/` identity, `conf/units/*.msh` unit files, test key material (`conf/fs.key`, `conf/fabric/root.seed` are fixed placeholder strings for the drills, not secrets; the drill users' passphrases are compiled into `user/users.zig`) |
| `kernel/` | The microkernel (aarch64-freestanding, boots as an arm64 Image; embeds only the boot archive) |
| `shared/` | The ABI/IDL: types that compile identically for kernel, userspace, and host tests |
| `user/` | Userspace: root task, init, services, drivers, demo programs |
| `tools/` | Host-side tooling (`runner.zig` = the `check` harness, `mkmarc.zig` packs the boot archive, `bench.zig`, `tree-sitter-mshl/` the language's grammar; `mshfmt.zig`, `mshlint.zig`, `mshls.zig` its formatter, lint and language server on `mshtree.zig`) |

## License

MIT — see `LICENSE`.

Work that is not moss's own keeps its own licence and is credited where
it lives: the bundled fonts beside their files in `assets/fonts/` (SIL
Open Font License; Droid Sans Fallback, and the web's stand-ins for
Arial, Times New Roman, Courier New and Cambria — Arimo, Tinos, Cousine
and Caladea — under the Apache License 2.0, Carlito for Calibri under
the OFL; `assets/fonts/README` says where each came from), the CLDR
and time zone data in `third_party/cldr/`,
and HarfBuzz — the text shaper's oracle, and the source of a few
shaping categories — in `third_party/harfbuzz/`. The TodoMVC apps the
web engine's host tests drive (TodoMVC's own code MIT; React, Preact,
Vue, Svelte, Angular, jQuery, Backbone and their libraries MIT, RxJS
Apache-2.0, Lit BSD-3-Clause, the TodoMVC stylesheets CC-BY-4.0) are in
`third_party/todomvc/`, each licence beside them.

The keyboard layouts and Compose tables are not moss's own and keep
their projects' licences, credited where they are kept:
xkeyboard-config's layouts in `third_party/xkeyboard-config/`,
xorgproto's keysym table in `third_party/xorgproto/`, and libX11's
Compose tables in `third_party/libX11/` (all MIT/X11-style; the notices
also ship in `assets/licenses/`).

### Web

Launch **Web** from the graphical desktop, or boot the drill's desktop
with `zig build run-gui -Dgui-profile=browser` (sign in as alice /
alice-pass; the fixture site is `https://www.moss.test:8443/`). Each tab
is a page domain: a sandboxed process holding one channel to the
window, which brokers its fetches and blits its pixels inside the tab's
rect — a page cannot paint over the address bar. HTML and CSS 2.1,
forms, find, selection, zoom, history and bookmarks, downloads through
the Save picker; JavaScript when our engine lands. See
[docs/web.md](docs/web.md).

### Native text editor

Launch **Editor** from the graphical desktop, or use
`zig build run-gui -Dgui-profile=editor` for a standalone window. It reuses
medit's editing core with Moss's shared GUI and a capability-scoped Open/Save
picker. Cmd+N/O/S creates, opens, and saves; Cmd+Shift+S saves a copy, Cmd+F
finds, and Cmd+W closes with an unsaved-changes prompt. Standard clipboard,
selection, and undo/redo shortcuts work alongside Emacs-style movement.
This first native version handles one UTF-8 document up to 256 KiB; tabs,
syntax highlighting, and LSP remain follow-ons.
