# Moss Roadmap

A clean-slate, capability-based microkernel OS in Zig. Modern hardware only, no
legacy personalities, sandboxed-by-construction, designed from day one to
compose multiple machines (virtual or physical) into pooled hardware.

This document is the plan of record: locked decisions first, then phased
milestones, each with a concrete exit criterion. Change decisions here before
changing them in code.

**Status:** phases 0–11 are complete (✅) and covered by `zig build check`;
"Phase 12 and beyond" holds the frontier as one consolidated **Open**
list, followed by the story of what has **Landed** since.

---

## Locked decisions

| Area | Decision | Rationale |
|---|---|---|
| First target | aarch64, QEMU `virt` machine (GICv3, generic timer, PSCI, virtio) | Near-native speed via Hypervisor.framework on the M3 Max dev machine; cleanest available platform (no BIOS/PIC/PS2 archaeology). |
| Second target | x86_64 (UEFI/Limine era only) — later, via a HAL boundary kept honest from day one | Debugging tooling and real-hardware reach; legacy avoided by policy. |
| Boot | QEMU direct `-kernel` load initially; UEFI later if/when real hardware matters | Zero bootloader yak-shaving in the loop that runs 10,000 times. |
| Kernel model | Capability-based microkernel. Kernel objects allocated from **per-domain quotas**, referenced only through cap tables. No global namespaces in the kernel, ever. | seL4's safety posture without untyped-retyping ergonomics; Zircon's pragmatism without ambient authority. |
| Handles | Generational: object identity = slot + generation counter. Raw kernel pointers and densely-reused small ints never cross the ABI. | Stale-handle resurrection is both a security bug and a distribution blocker. |
| Domains | Explicit kernel object owning threads, address spaces, cap tables, and **budgets** (user memory, kernel-object memory, CPU share). Domains form a tree; revoking one tears down the subtree. | The jail/sandbox/quota/teardown unit, and the unit a fabric server ships across nodes. |
| IPC semantics | Message passing is the contract; shared memory is a transport optimization. Self-contained messages + explicitly granted buffer caps. Sync call/reply fast path in registers; io_uring-style shared rings for bulk/async. | A channel that crosses the network is just a slower channel — no ABI change for distribution. |
| Failure | First-class everywhere: channel death is observable (peer-closed notification, distinct error on in-flight ops). No protocol may assume a shared clock. | Needed locally (crashes) and precisely what makes protocols network-ready. |
| Interposition | Guaranteed: any cap can be replaced by a proxy the holder cannot distinguish. **No kernel fast path may ever bypass a channel.** | This single invariant is what makes sandboxing, auditing, filtering, and virtualization ~100-line userspace programs. |
| Process creation | Spawn-only, from a blank address space + an explicit cap manifest. No `fork()`. No signals — faults and async events are messages to a supervisor-held cap. | Kills COW-on-fork complexity and ambient inheritance; gives debuggers/supervisors for free. |
| Namespaces | Per-process, Plan 9 style: a process's filesystem *is* the directory caps it was handed; its network *is* the network-service cap it was handed (or a filtered proxy, or nothing). | The empty sandbox is the zero value. |
| Init | Two layers: a tiny, near-finished **root task** (dispenses boot resources, supervises only init) and a replaceable, restartable **init service** with no special kernel status. Init = capability wiring + supervision + lazy start. | Init crashing must not take the resource ledger with it; no PID-1 mystique. |
| Filesystem hierarchy | Organized by **lifecycle and ownership**, never file type: `boot/` (immutable boot image), `img/` (immutable images, future), `conf/` (admin-written config), `state/<service>/` (private mutable state), `data/` (shared-by-grant payload), `volatile/<service>/` (cleared each boot). The hierarchy is the default view-grant policy: a service gets `state/X` + `volatile/X` rw and `conf/X` ro as separate derived views — isolation by construction, not discipline. No shared /tmp, ever. | FHS's failure modes are lifecycle confusion; capability views make the clean split enforceable for free. |
| GUI input | Plain Tab belongs to the focused window (widget traversal, terminal completion); Alt-Tab is the compositor's and walks windows most recently used first, bringing the one it switches to forward (2026-12-10) and restoring a minimized one; releasing Alt commits the walk (2026-12-17). (Landed 2026-09-11; recorded here 2026-09-16.) | A key the compositor steals is a key no application can rely on; one reserved chord keeps every other one predictable. |
| The keyboard (decided 2026-12-17) | **A seat keyboard service owns what a key means; drivers own only their devices.** (1) Privacy: no domain but the device's driver, the seat (keysvc and the compositor) and the focused application ever sees that application's keystrokes; composition (stage 2) runs as a library in the domain that owns the field — no input-method process. (2) `keysvc`, a system domain between the drivers and the compositor, owns layout, modifiers, repeat, dead keys and Compose, the shortcut table, the accessibility filters and the lights; drivers emit raw `{evdev code, down/up}`; several keyboards are one seat; layouts are data; a session push at sign-in and a revert at logout; `keyboard_control` only to the session's shell, top bar and Settings. (3) Shortcuts match by character: a Latin layout's base-level letter, a non-Latin one's Latin companion (US positions by default); Ctrl codes and the Emacs Alt keys the same; F-keys, arrows, Tab physical. (4) Control-Alt-Space cycles the session's layouts (and a top-bar menu); per session, not per window; Hangul/Hanja and Henkan/Muhenkan reserved for later stages. (5) Right Alt is Level 3 where the layout has one, Left Alt stays Alt; the Compose key is a setting (Right Meta, Menu, Caps Lock), off by default. (6) Password fields, `passform`, login and unlock get layout-applied text, never composition; the system's list applies before sign-in; the secure strip shows the layout and the chord works there. (7) keysvc dead is the keyboard visibly stopped until restarted by policy; no driver fallback. (8) The accessibility filters are part of the keyboard, not an add-on. | Unix put keymaps in the kernel's console and the display server; here the one domain that must see every key anyway is the one that interprets it, and nothing else does. A layout chosen by character keeps Cmd-Z where it is printed. |
| Service model | The sandbox manifest **is** the unit file (one typed Zig value: budgets + caps + restart policy). Dependencies are capability wiring, never ordering — no `After=`-style graph; the channel is the synchronization point. **Channel activation** by default: init retains server ends and spawns services on first message. | Boot-ordering bugs become unrepresentable; boot time = time to first useful service; systemd's good ideas without its ambient-authority sprawl. |
| Supervision | OTP-style supervision trees: crash-only services, restart strategies (one-for-one / all-for-one), restart budgets with backoff and escalation. Restart = domain revoke + respawn from manifest; dependents observe channel death and re-wire through init. Supervisors nest with domains. | Domain teardown makes restarts provably leak-free; crash-only means no separate graceful-shutdown protocol to get wrong. |
| Orchestration | A unit file, a sandbox manifest, and a remote-spawn request are the **same artifact**. Node-local init and the multi-node fabric are the same operation at different radii (fabric adds placement + cap proxying). | Cluster orchestration becomes an extension of init, not a k8s-shaped bolt-on. |
| Drivers | Userspace, virtio-first (blk, net, gpu, input). Driver interface = MMIO-mapping caps, IRQ-delivery-as-message, explicit DMA memory grants; IOMMU story designed in, stubbed initially. | Useful in VMs/cloud for ~5% of the effort of real hardware; real NICs/NVMe arrive later through the same interface. |
| SMP | Structural from day one: per-core run queues and per-core kernel state, no global "current thread". A big kernel lock is acceptable early; the *structures* are not allowed to assume one core. (Retired 2026-09-02: per-core run-queue, per-thread and per-object locks; DESIGN "Locking".) | Retrofitting SMP is the classic hobby-OS death. |
| Distribution stance | **No single system image.** Explicit-but-ergonomic distribution: cap delegation across nodes, remote channels, remote spawn — via a userspace fabric service per node. Membership/consensus/discovery live in userspace where they can iterate. | Transparent SSI has failed everywhere it was tried; the network's latency and partial failure must be legible to software. |
| Security posture | W^X unconditional, NX everywhere, separate address spaces per domain, kernel/user page-table hygiene from the start. Side channels: no cross-domain SMT sharing; seL4-style time partitioning as a later opt-in. Documented honestly — caps don't fix microarchitecture. | Cheaper to be born safe. |
| Network addressing | **IPv6-native ABI**: every address in every protocol is 128 bits; IPv4 destinations travel v4-mapped (`::ffff:a.b.c.d`). There is no IPv4-only code path to depend on — the stack speaks both families on the wire (ARP for v4, NDP/ICMPv6 for v6), but the system's idea of an address is IPv6. Filters/allowlists compare full 128-bit addresses. | v4-only ABIs are the next legacy trap; v4-mapped addressing is the proven dual-stack shape and costs nothing. |
| Word size | 64-bit only, permanently. The application/microcontroller divide is MMU vs. MPU, not word size: no-MMU hardware (Pico 2 / RP2350 class) cannot express per-domain address spaces at all, and 32-bit would break load-bearing design elements — the linear direct map doesn't fit in a 32-bit address space (hello highmem/kmap), generational handles lose generation width, and the IPC ABI forks. The 64-bit budget market is already the budget market ($5 RV64 Milk-V Duo, $15 aarch64 Pi Zero 2 W); new 32-bit application-class silicon serves vendor-BSP embedded lines that would never adopt a new OS. MCU-class devices join the pool as **fabric leaf nodes** instead (see Phase 12). | No second OS wearing the same name; no design pressure from hardware the architecture can't serve. |
| Language/toolchain | Zig, version pinned (currently 0.16.0). `build.zig` is the entire build: kernel, userspace, image packing, `zig build run`, `zig build run-cluster`. Comptime Zig types are the IDL — IPC protocols defined once in `shared/`, marshaling/stubs generated at comptime. | No Make, no shell scripts, no separate IDL compiler, ABI type-checked from one source of truth. |
| Users | **A user is a key, a session is a domain tree, a home is a view.** No uid/gid, no passwd/shadow, no setuid/sudo, no groups or ACLs: a user record is an Ed25519 identity with its seed sealed under a passphrase-derived key; the session manager (userspace) unseals it, keeps the key in custody, and spawns the session under the record's budgets with a rw view of `home/<user>` and a settings view — logout is destroying that domain. Sharing is delegating a derived view. Settings are mshl data in two layers (`conf/<svc>.msh`, `home/<user>/conf/<svc>.msh`) merged per program with schema-declared locked keys. Admin authority is holding the caps, never a bit on a process. | Every legacy user mechanism is a number standing in for a capability or a way around not having one; the kernel already provides isolation, budgets and total teardown, so users are composition. |
| Code sharing | **Static linking only — no dynamic loader, ever.** Shared functionality lives in `lib/`: pure, freestanding-safe, host-testable Zig modules (lz4, xts, ...) compiled into each program that imports them. Where key custody matters, a capability *service* holds the secret instead of a library. Code-page dedup, if ever needed, comes from content-addressed images (`img/`), not load-time linking. | Relocation machinery, symbol versioning, and loader attack surface bought nothing at moss's scale; static modules keep every binary analyzable and every ABI a comptime-checked Zig type. |
| Homes across the fabric (decided 2026-09-04) | **One home per user, on the node where it was born; a session elsewhere mounts it — the home's node ships ciphertext, the session's node holds the key — under a lease that makes that session's home service the volume's only server.** Reaching the home is by proof of identity (a signature under the record's public key), never by trust between managers. No fallback home: a login whose home node is unreachable fails and names the node. Performance comes from a local block cache in the home service — exclusive under the lease, so it needs no coherence — and from wider transport frames, not from copying the home. Moving a home to another node is an administrative action, to be built. | A second home that quietly diverges is worse than a refused login; the key belongs where the passphrase was typed; the lease is what makes a cache sound. |
| The language (mshl v3, decided 2026-09-03; stage 1 built the same day) | **One small, regular syntax for programs and data; functional; pattern matching; capabilities as values.** Values are immutable; functions are values with closures over an immutable environment snapshot, recursion by *name* (never a self-pointer), so values form no cycles and memory is **reference counted, exact, deterministic** — no tracing, no pauses, and a capability held by a value drops at the last use, when the service can reclaim it. (As built: the one cycle is a *scope* — its slots hold its functions, its functions point at it to resolve names — and it is collected by a check the interpreter runs on unheld scopes at the end of every statement; values themselves stay acyclic.) Temporaries live in a per-evaluation arena; only what is bound escapes to counted storage; lists, records and tables share structure on update. Errors are values: `Result` (`ok` / `err`) with `?` propagation and `match` that must be exhaustive; `nothing` is absence, never failure; no tuples (a record is the grouping). Modules are files reached through views (`use` evaluates a file to a record of its exports); no global namespace; the standard library ships in the archive. Extensions are two tiers: services over typed channels (drivers, GUIs — a Zig program, a thin mshl binding) and in-process Zig host commands compiled into the runtime (parsing, hashing). No concurrency in the language: parallelism is spawning programs, here or on another node, and passing values and caps through channels. Config files stay the literal subset of the same syntax. **Strongly typed, not statically typed** (decided 2026-09-03): every value carries its type and nothing coerces — conditions take booleans, comparisons take matching types, `Result` and `match` never bend — checked when evaluated and at every boundary (a value read from a file or a message is checked against the shape a program states for it); host commands declare their signatures from the same protocol types the services use, so a pipeline's mistakes are reported as typed errors, never silently wrong; annotations are optional shapes, structural (`{ name: string, size: int }` matches any record with those fields), with enumerations as unions of bare words so `match` can be checked for exhaustiveness where it is evaluated; no mandatory annotations, no static checker. (As built, 2026-09-04: shapes, signatures and results landed together — see "mshl v3, stage 6".) **Strings are UTF-8 by guarantee** (decided 2026-09-03): validated at every boundary, `len` and indexing by code point; binary data is a distinct `bytes` type (socket payloads, images), never a string. **Two numbers** (built 2026-09-04): int and float, never mixed on their own, converted by name; a tower above them (big integers, decimals) only when a use case asks. | The shell already thinks in the OS's values; the language must keep the properties the OS gives — no ambient authority, failure in the vocabulary, deterministic release — rather than import a runtime that fights them. Go's discipline about smallness, with the two things it lacks. |
| msh: one way out of a function (decided 2026-12-08) | **No `return`, `break` or `continue`; nothing but a name and its fields in a string's `${…}`.** A function's answer is its last statement's value and `if` and `match` are values (Elixir's way, the user's choice over Ruby's); `?` is the one early exit, and only with an `err`. Stopping early is a verb's work: `find`, `any`, `first`, `take-while`, and `collect` for a list of results. | A block given to `map` is a function. A `return` or `break` inside one means "this turn only", which surprises, or "the function around it", which makes `map` answer something other than a list (the user: "we would want all results of a map to be an iterable value"), needs a non-local exit through every verb, and ends the script from inside a `serve` or `gui` handler that is kept and called later. A calculation in a string is the same trade at a smaller size: a second place for code, for what a `let` on the line before says plainly. |
| The web (decided 2026-09-18) | **A browser is a page's sandbox with a window around it.** The engine is pure Zig libraries with the standing of `lib/font` — `lib/web/` (URL, encoding, HTML, DOM, CSS, layout, paint), `lib/js/` (our own JavaScript engine), the image decoders — freestanding-safe, host-tested against the public conformance corpora (html5lib-tests, the URL and CSS parsing tests, test262, WPT reftests), so compliance is a number the tests print, never a claim. Untrusted content **runs** only in a **page domain** (`webpage`): a child of whoever opened it, holding exactly one capability — a channel to a **fetch broker** (`webfetch` for the session, the calling script for a headless render) that owns the network view, the trust roots, the cookies, the cache and the policy. A page has no filesystem, no network, no font service; it paints into a badged, viewport-sized pixel buffer its host clips under its own chrome, so the URL bar cannot be spoofed by construction; a page over its budget is refused the memory it asks for, an error it can handle (a refused commit: reworded 2026-12-20 with the memory decision), and is killed only for touching memory it never committed, which its tab says. Parsers run in the caller's process (bounded, fuzzed); execution — layout of a page, scripts — never does. The browser (`Web`) is an mshl application over the toolkit — tabs, history and bookmarks are data in its state, a tab is a `page` leaf whose lifetime is the tree's — and the shell's `fetch` / `html-parse` / `web-render` are the same libraries and the same domain shape. No C runtime, no vendored engine; JavaScript is off until ours lands, and a site's script never gains authority the page domain lacks. | A page holding only a channel to a broker is the sandbox the OS already gives every driver, and the interposition invariant makes filtering, auditing and a kiosk one unit-file line; the libraries-plus-domains split is what let TLS, fonts and the language be built here without importing a runtime that fights the OS. |
| Pi display (decided 2026-12-12) | **The Raspberry Pi 5's display is its userspace flip driver, confined; the firmware's picture is an explicit choice.** Every Pi boot runs `hvsflip` (the HVS driven by `hvsdrv`: its reads confined by `iommu@5200` with read-only grants, the vertical blank by the pixel valve's interrupt, 32 bits, the pointer as a plane) unless its arguments say `display=firmware` (a settable flag: `boot-flags-set` standing, `boot-flags-next` for one boot) or name a trial (`try=NAME`, which wins for its boot). No keep question: every doubt the driver has reverts to the firmware's picture for the boot, said in the log and posted to the administrators. A start the driver never confirmed (its `state/display/unconfirmed.msh`, written before its first write and removed by the driver itself after its flips run clean for 3 s) keeps it down at every later boot (init's `guard:`) until a person removes the file; that is recorded and said, never silent. | The board kept a confined trial and the refusal probe proved `iommu@5200` is in the HVS's path (2026-12-12): the driver is better than the firmware's buffer (flips, no tearing, a hardware pointer) and holds no more authority than a trial did. A keep question at every boot asks the person for what the driver can check itself; the guard covers what it cannot (a picture it cannot see) by making an unconfirmed boot the next boot's business. |
| JavaScript (decided 2026-09-24) | **An engine that is a library, hosts that are domains, and no machine code.** `lib/js/` is our own engine — ES2023, the specification's abstract operations under the specification's names, one implementation of each with fast paths only as cached results of them (shapes and inline caches) — freestanding-safe and allocation-explicit like `lib/web`, with no authority of its own: it knows no file, channel or DOM. Its embedding API (a realm, handles, host functions and classes declared once from a Zig table, a job queue, a budget hook) is what a host uses: `webpage` with the DOM and the HTML event loop, `jsrun` with the domain's capabilities offered as modules — a script gets exactly what its domain holds, never anything ambient. **No machine-code generation in a page domain, ever**: a page executes what the kernel mapped at spawn, so W^X is not a dance but the truth; the interpreter is where the speed goes (NaN-boxed values, hidden classes, inline caches, quickened bytecode, a generational precise collector over the page's own region). A JIT tier, if a benchmark on real hardware ever earns one, is a kernel `jit` capability off by default and never granted to a page. Compliance is test262's numbers per directory, fetched at a pinned commit and run by `zig build test262`, never a claim. | Edge measured nearly half of V8's CVEs in the JIT and shipped without one; a page that runs only what it was born with is the sandbox this OS already promises, and an interpreter with V8's runtime discipline is what the web actually needs. One engine for pages and for scripts is the V8-and-Node shape, done the capability way. |
| Memory (decided 2026-12-20) | **Programs grow and shrink their memory explicitly.** A domain commits a range of its own reserved address space before it uses it and decommits it when it is done: two kernel operations (`mem_commit`, `mem_decommit`) on the caller's own lazy range, its .bss as the image declares it. A commit charges the whole account chain and sets real frames aside, so a later touch of that memory cannot fail; a refusal (an account in the chain full, or the machine's frames already promised) is an ordinary errno at that call, for the program to handle. A decommit gives the frames and the charge back, and the memory reads as zero when it is committed again, never as what it held. No new capability: a domain spends only its own account, in its own address space. A touch of memory that is not committed is a fault like any wild access: the supervisor's message, or the domain's death, with a log line that says so. At spawn a program is charged only what its image declares it commits (stage 4, built 2026-12-20: statics it marks reserved are not committed). Charging statics as they are touched is rejected. What stays invariant: no ambient authority, teardown total and transitive, every account back to zero and pmem byte-identical after it. | Charge-on-touch puts the refusal at an arbitrary store (in the middle of a layout, a collector's copy, a kernel copy on the program's behalf) where nothing can handle it, so its only answer is death; an explicit commit puts it at a call the program made on purpose, where a page can drop a cache and a script can raise its out-of-memory error. Setting frames aside at commit is what makes committed mean the memory is there: a charge without it is a promise the machine may not keep. It serves script execution (a heap that grows by commit), the browser (a page told it is over budget instead of killed for it), general computing (an account that means what its domains hold, so limits can come back down to the machine) and the fabric (a remote spawn's budget is a commitment the node can keep). |

### Non-goals (permanently, unless revisited here)

`fork()`, signals, POSIX in the kernel (a POSIX *personality* may someday exist
as a userspace compat layer), TTY layer, text-blob `/proc`-style interfaces,
32-bit anything, BIOS/legacy-PIC/PS2 support, transparent process migration,
cross-machine shared memory with coherence pretenses, ordering-based service
dependencies (`After=`-style), graceful-shutdown protocols (crash-only instead).

---

## Phase 0 — Toolchain and boot skeleton ✅

Repo scaffolding and the ten-thousand-times loop.

- `build.zig` + `build.zig.zon` pinned to Zig 0.16.0; `aarch64-freestanding` kernel target.
- Layout: `kernel/`, `user/`, `shared/` (comptime IPC/ABI types), `tools/`, `DESIGN.md`.
- Linker script, entry stub, stack setup, BSS clear.
- PL011 UART serial output; kernel logger; panic handler that prints and halts.
- `zig build run` boots QEMU `virt` (HVF-accelerated) with `-kernel`; `zig build test` runs host-side unit tests of freestanding-safe code.

**Exit:** `zig build run` prints a banner over serial and panics cleanly on demand.

## Phase 1 — Kernel foundations ✅

- EL1 exception vectors; synchronous fault reporting with useful register dumps.
- Physical frame allocator from the devicetree memory map (minimal DT parsing).
- MMU on: kernel image mapped W^X, linear direct map of physical memory, user/kernel split.
- Kernel object allocator with quota accounting hooks (enforced when domains exist).
- GICv3 init; generic timer interrupts.

**Exit:** timer ticks are handled and logged; a deliberate bad access produces a readable fault report, not a hang.

## Phase 2 — Threads and scheduling ✅

- Kernel threads, context switch, sleep/wake.
- Per-core run queues and per-core state (structures SMP-honest from the start); big kernel lock at first, split into per-core/per-thread/per-object locks in Phase 12.
- SMP bring-up via PSCI; `-smp 4` in the run target.
- Preemptive round-robin; CPU budget accounting stubs on the scheduler path.

**Exit:** a multi-core test — threads pinned and migrating across 4 cores — runs clean under load.

## Phase 3 — User mode, capabilities, domains ✅

The security model becomes real here; everything later builds on it.

- User address spaces; syscall entry/exit; user ELF (or flat) loading.
- Cap tables with generational handles; cap derivation/revocation designed so a userspace proxy is a first-class participant (distribution depends on this).
- **Domain** object: owns threads/address spaces/cap tables; enforces user-memory and kernel-object quotas; CPU shares enforced by the scheduler (simple proportional version).
- Spawn-only process creation: blank address space + cap manifest.
- Domain teardown: revoke the domain cap → subtree of threads, memory, caps, in-flight state reclaimed in one operation.

**Exit:** a user process spawns with an explicit cap manifest, runs, syscalls, and is destroyed by one revocation with nothing leaked (verified by quota accounting returning to zero).

## Phase 4 — IPC ✅

- Channels: sync call/reply fast path in registers; typed messages via comptime stubs from `shared/`.
- Notification primitive (lightweight async wakeup).
- Buffer-cap grants for out-of-line data.
- Channel-death notification and distinct in-flight-op errors — in this milestone, not later.
- Fault-as-message: exceptions delivered to a supervisor-held cap.

**Exit:** two user processes RPC through typed stubs; killing one delivers a death notification to the other, which handles it and continues.

## Phase 5 — Root task, init, and userspace runtime ✅

- Root task receives boot caps (memory, device ranges, IRQ caps) from the kernel; stays minimal — it starts and supervises *only* the init service, retaining enough caps to restart it.
- Userspace runtime library: allocator, IPC stubs, spawn helper taking a **sandbox manifest** (typed Zig value: budgets + caps + restart policy).
- Init service v1: service topology compiled into the boot image as a typed constant; capability wiring between services; **channel activation** (init holds server ends, spawns on first message); supervision with one-for-one restarts, restart budgets, and backoff.
- Logging service as the first real service; service handles passed by manifest, discovered by *protocol*, never by global name.
- Crash-only discipline documented in DESIGN.md: services must tolerate being killed at any instant; restart is the recovery path.

**Exit:** init lazily spawns two services on first use from the compiled topology; killing one triggers a supervised restart, and its dependent observes channel death and re-wires through init.

## Phase 6 — Sandboxing demonstrated end-to-end ✅

Proves the invariants before drivers complicate the world.

- Interposition proxy example: a filtered view of a service (e.g., logging service that redacts), indistinguishable to the sandboxed child.
- Audit proxy: full request log of everything a child touches.
- Nested domains: a sandboxed process sub-sandboxes with subset caps and a budget slice; killing the parent kills the subtree.
- Teardown/re-setup benchmarked — setup and teardown must stay one-call cheap.
- Supervision-restart drill: a flapping service exhausts its restart budget, backs off, and escalates to its supervisor instead of spinning.

**Exit:** demo: parent spawns a child with a filtered+audited manifest; child cannot detect or escape the proxy; parent revocation reclaims the whole subtree. This demo and the restart drill become permanent regression tests.

## Phase 7 — Userspace drivers and virtio-blk ✅

- Driver interface: MMIO-mapping caps, IRQ-as-message, explicit DMA grants (IOMMU-shaped API, identity-stubbed under QEMU).
- Virtio transport (virtio-mmio first; PCI ECAM if/when needed). *Since 2026-09-02: PCI only — the SMMU sits in front of PCIe, so device caps name PCI endpoints (see Phase 12 "Real IOMMU").*
- virtio-blk driver as an ordinary sandboxed userspace process.

**Exit:** a user process reads and writes disk blocks through the driver over IPC; the driver runs under a manifest like any other process.

## Phase 8 — Async rings ✅

- io_uring-style shared-memory submission/completion rings as a first-class channel transport — same message semantics, no thread-per-request.
- Migrate virtio-blk to rings; measure against the sync path.

**Exit:** ring-based block I/O beats the sync path on a throughput benchmark; both transports pass the same protocol tests.

## Phase 9 — Filesystem service and namespaces ✅

- Read-only boot image filesystem first; a simple writable FS on virtio-blk second.
- Directory caps + per-process namespace trees; `readOnlyView`-style derivations.
- Init's service topology loads from disk (same manifest type as the compiled-in constant).
- The sandbox demo from Phase 6 re-run with real files: child sees only its granted subtree.

**Exit:** processes with disjoint filesystem views prove per-process namespaces on real storage.

## Phase 10 — Networking ✅

- virtio-net driver (userspace, rings).
- Small TCP/IP service (own minimal stack; scope ruthlessly — enough for the fabric protocol and a demo, not an RFC museum).
- Netfilter proxy cap: allowlist-shaped network access as the sandbox idiom.

**Exit:** two processes on one node talk TCP through the net service; a sandboxed child can reach only allowlisted destinations.

## Phase 11 — Multi-node: the fabric ✅

The pooling story stops being theory.

- `zig build run-cluster`: N HVF-accelerated QEMU nodes on a shared virtual network.
- Fabric service v0 per node: membership (static config first), remote channels via cap proxies, wire protocol versioned from day one.
- Remote spawn: ship a sandbox manifest to a peer's fabric server; caps in the manifest re-exported through proxies. Same manifest type init uses — the fabric is init at a larger radius, adding placement and cap proxying.
- Remote supervision: a fabric-spawned service restarts under the remote node's init; the originating node observes death/restart through the proxied channel.
- Failure drill: kill a node mid-RPC; peers observe channel death and recover.

**Exit:** cross-VM typed RPC hello; a *remote sandboxed spawn* runs a child on node B under node A's manifest; node-kill recovery test passes.

## Phase 12 and beyond

Two lists. **Open** is the frontier: every arc not yet started and every
residual the finished work left behind, consolidated here from the
narrative entries and from the "Known limits" sections of `docs/`, and
kept current — an item leaves this list only when it lands or is
retired with a note. **Landed** is the story of what was built, entry
by entry as it happened, with the bugs each piece found; nothing there
is a plan.

### Open

**Layouts that fit twice (2026-12-20; DESIGN, "Layouts that fit
twice").** Built: a census of what a layout is made of
(`WEBSHOT_LAYOUTMEM`, `layout.memCensus`); the page's arenas on
`lib/bumparena.zig` (Zig 0.16's arena over the layout heap held twice
what it handed out); no box for white space the tree leaves out (a
heavy site's page 2,218 boxes to 1,346); children's and lines' lists as
long as they are; the widths cache, dead baselines and damage snapshots
smaller (677 to 541-552 bytes a box, a snapshot 232+72 to 80+48); the
restyles' per-node lists apart from the overlay, and a full overlay
cascaded again whole while the layout is still made from the one
before, and a whole restyle (a sheet that left, more changes than the
log holds) made the same way, its layout from the one before; no room
for two layouts lays out from scratch in the heap, the snapshots going
first; the forced-layout line in three lines that fit the kernel's 256
bytes, with the whole restyles' reasons. The drill's streamed page: 27
of its 50 forced layouts from scratch to none, 494 ms a forced read to
193. Left: (1) *a
layout that changes in place*: the copying walk needs the layout before
alive while the next is built, so the region holds two layouts to about
75,000 boxes; past that every layout is from scratch. Changing a
layout in place (ids that outlive a layout, dirty subtrees laid out
into fresh storage, clean ones left where they are, freed storage
reused) needs the readers that take the list to be in tree order — the
damage comparison and `firstDifference` by index, the absolutes' and
floats' sort by id, lines' and selections' fragment ranges — to learn
otherwise. Or the region grows (a budget decision; the 120,000-box case
needs about 190 MB). (2) *the board's next log*: why its whole
restyles were whole (`of its forced layouts; K whole for …`; the post
page had 24 in one script's span), now each laid out from the layout
before, and whether `laid out whole: no room` or `the restyles' memory
was full` appear. (3) `content-visibility: auto` is not honoured
(`hidden` is): none of the cached site's sheets use it, so it was not
the lever here. (4) The fragment (64 bytes, about two a box) and the box (304) are the
rest: a fragment's text as an offset into its box's, the box's rarely
set fields (`scroll_top`/`scroll_left`, `marker_text`, `stretched_h`)
apart.

**A busy page's bodies, a streamed document, observers (2026-12-20;
DESIGN, "Bodies at the wire's speed, a streamed document, observers once
a frame").** Built: the host reads a body at the wire's speed up to 4 MB
a page (a pool of 64 KB blocks, 8 MB in 1 MB slabs) and says when one
paused at that bound; news goes to the page at least once a frame behind
input and never twice in a row; a stream of input gives the page's own
work a turn once a frame; a document sheet that joins restyles what its
rules' subjects can match; a restyle's scratch leaves the restyles'
memory; the load's commands and answers are broken down; observers are
updated once a frame, in the rendering. Left: (1) *layout memory*:
taken up by "Layouts that fit twice" (below). (2) *a document sheet that leaves*
still restyles everything (its rules are gone; keep its subjects' keys
in the sheet list). (3) ~~*the pinned layers*: every scroll step on a
page that relays out between steps builds them afresh~~ (2026-12-20:
kept by a content key over each layer's subtree, what is under them moved
but where damage crossed it, painted once with real alpha, an atlas that
fits; scaled pictures kept at their drawn size; DESIGN, "Pinned layers
kept by what they hold"). Left of it: the board's next log (`that
scroll's layers built: translucent ones K kept, P painted`) — whether its
relayouts keep the pins, and what `pinned layers` a step comes to (4-6 ms
expected where the ticks are counters); a pin whose own content changes
every step is painted whole (its damage could say which rows); a tree
rebuilt between steps repaints what is under the layers whole; a kept
pin's pixels are in both atlas halves (one surface both frames name
would halve the atlas). (4) *the board's next log*: whether the soft
navigation's whole restyles are gone (its `(N whole)`), what the new
breakdown line says its commands and answers were, and whether any body
pauses at the bound. (5) A rule whose subject is `:is()`/`:where()` of
keyed selectors restyles everything when its sheet joins; take every
argument's key.

**Script memory a comment thread holds (2026-12-19; DESIGN, "Script
memory a comment thread holds").** Built: a census of the cell heap by
kind and holder, logged the first time a page's cell heap is full
(`census:` lines; JSBENCH_CENSUS, WEBSHOT_CENSUS); a reproduction
(`comments-mem`); 29% less held for the same thread (size classes,
lazy Map and promise lists, upgrades on shared shapes, bare wrappers no
longer rooted by the tree, room in an object's cell for its class's
slots); a collector that does not collect again when the last gave
nothing back; 96 MB of cells (the page 452 MB); and a line saying where
a load's wall time went. Left: (1) *the board's census*: the next log
from a heavy comment page says what fills its cells — the thread here
holds 0.27 KB a node, the board's page 1.1, and what is the rest is not
known; (2) *fragmentation at high occupancy*: past ~80% the free space
is in runs of tens of bytes (18,000 runs for 1 MB on the thread) and
larger asks fail while a megabyte is free — a compacting or
generational nursery is the structural answer (the `writeBarrier` is
the hook); (3) *the loaded-in line*: what the new `the load's N ms`
line says on the board, and then what to fix; (4) the saved front-page
fixture loads without its scripts (they are not in the cache), so it
could not calibrate cells per node; (5) a wrapper whose node leaves the
tree and comes back keeps no state unless it had some — any API that
keeps state for a node on the wrapper object's identity outside its own
properties (none known) would have to say so in `isBare`.

**Script memory under a feed (2026-12-19; DESIGN, "Script memory that
comes back").** Built: a cell heap whose sweep puts free space back
together (free runs, two spaces for small and large cells), honest
out-of-memory lines, a compile that makes room first, a task the page
can stop. Left: (1) ~~*what the board shows*~~ — it showed a comment
page's cell heap full of live cells (the entry above); (2) *the document's reclaim policy*: the page
reclaims at twice what was live after the last reclaim, and the node
store grows to the high-water mark between two reclaims and never
shrinks, so under a feed that inserts and removes 700 KB parts the
document's level after each reclaim rose 19.7 -> 27.6 -> 39 MB until
its 64 MB ran out (jsbench's feed-mem reclaims at live + 8 MB instead
and holds 27.6 MB); (3) the parse of a 700 KB reply (`DOMParser`, a fragment's scratch)
asks the bookkeeping heap for more than 18 MB at once (half of the
bookkeeping heap could not give it); (4) a long network delivery is one
task: `pagenet.pump` delivers every request's chunk before the page
looks at its input again.

**The Pi's speed, after 2026-12-18 (DESIGN "Measuring the machine:
bench").** Fixed from the code: a person's session had half of ONE core
for everything it ran (now the whole machine by default), and the clock policy
raised late and said little. Waiting on the board's numbers
(`bench: machine` and `bench: pixels` at every boot's serial log;
`thermal: processor clock to` lines with the measured clock; `gpu:
perf`, `webpage: perf viewport`): whether the clock delivered matches
the clock asked for, what a TLB miss and a fault cost there, and how
far the page's paint is from the loops' own speed. **For the owner to
decide:**
1. *Large pages for large lazy ranges.* A domain's `.bss` (the page's
   266 MB of arenas) faulted in 2 MB at a time, as one L2 block, where
   the 2 MB-aligned span lies wholly inside the lazy range and pmem has
   an aligned run (else 4 KB, as now). Accounting is unchanged (the
   whole `.bss` is charged at spawn); teardown, `userPagePresent`,
   `unmapUserPages` and the IOMMU's shared walk learn block entries,
   on both ports (x86_64: the PDE's PS bit). The cost is memory: a
   sparse arena touched once per 2 MB holds 2 MB, not 4 KB, of frames
   (the page's working set would be its arenas' spans, hundreds of MB
   rather than tens), and the first touch zeroes 2 MB. Worth it only if
   `tlb-4096p` is far above `tlb-256p` on the board and the page's
   style and layout miss the TLB; the contiguous hint (64 KB, 16
   entries in one) is the smaller step with no memory cost beyond
   aligned 64 KB runs.
2. *The console driver's transmit.* `uart` polls the FIFO, keeping a
   core busy while the log outruns 115200 baud. Interrupt-driven
   transmit needs bytes queued in the driver, and `console_read`
   acknowledges everything before its `from`, so queued bytes would be
   lost to a panic's replay: either a separate acknowledgement in
   `console_read` (a kernel ABI change, small), or a bounded queue
   (a few KB) accepted as the replay's loss.
3. *`bench web`.* The perf fixture (tools/testdata/web/perf/heavy.html)
   in a real page domain at 1920x902 with the host step's cases. The
   serving half exists: `webhost.local` answers a page's loads from
   the host program itself (Help serves `http://docs.moss.internal/`
   from its docs view), and bench could answer an internal origin from
   the boot archive the same way. What it lacks is room: a page domain
   is 276 MB, the Terminal's shell has 64 MB to lend (`run` honours a
   manifest's `budget` out of the shell's own), so either the
   Terminal's budget grows (a choice about every Terminal) or the
   group runs as a session app with its own budget and its lines
   reach only the log.

**Asked for and queued (2026-12-11), in this order.** After the notice
rounds (4 to 6, below: 4 the machine hub with the network, unit-failed, home-full and heat sources; 5 the fabric; 6 timed notices, Clock, Calendar reminders, update-available) and the display work (measure and fix the software
drawing path in the compositor, then a userspace driver for the Pi's
display controller for hardware layers, real modes and a hardware pointer;
no 3D GPU work yet):
1. ~~Calculator: the display keeps the keyboard focus when a key is clicked;
   after Enter an operator continues from the last result (the exact value,
   not the text shown), a digit starts afresh, and `ans` names it.~~ Done
   2026-12-11 (Landed: "The Calculator keeps the keyboard and goes on
   from `ans`").
2. ~~Files: New Folder, and a pass over the other expected basics (rename,
   move, copy, delete) against what is there.~~ Done 2026-12-11 for New
   Folder, rename, delete, sort and keys (Landed: "Files: New Folder,
   Rename, Delete"); what is left is "Files, after the basics" below.
3. ~~Editor: syntax highlighting for msh, from mshl's own lexer and the
   buffer's change log.~~ Done 2026-12-11 (Landed: "The Editor colours
   msh"). Left: Zig and the other languages; comments are not italic
   (the mono face has no italic yet). (A multi-line list's lines no
   longer read as commands: a line's start carries its open brackets
   since 2026-12-12.)
4. Editor: diagnostics and completion for msh. **Decided by the owner
   (2026-12-12):** (1) *Where checking runs*: losing unsaved data is a
   Very Bad Thing, and the Editor's own domain holds the only copy of
   an unsaved edit (the document broker keeps nothing between saves),
   so the parse runs in a domain of its own, `mshcheck`, lent a copy of
   the text over the `check` give; a parser fault ends that domain,
   never the Editor's. A nesting bound in the parser is mandatory
   either way (now `mshl.max_nesting`, on the shell's path too).
   (2) *Completion is proactive*: it opens as you type (builtins,
   commands, names in scope), not only on a key or after `$`, since it
   helps someone learning the language; Ctrl-Space opens it and Esc
   dismisses it. (3) *Diagnostics wait for a pause in typing*, never
   per keystroke. (4) *Unit files are in scope*: one shared key list
   and set of refusals used by init's `parseUnit`, the lint tool and
   the Editor. (5) Completion lists *all commands, tagged by family*.
   (6) Completion lists *programs on the store* (`run NAME`, `use
   NAME`) through an explicit, read-only capability given in the
   Editor's unit file that lists names only; file paths stay out (the
   picker owns the file view). (7) *Linting becomes one shared
   library* used by the host tool and the OS, and the deeper lints
   (unbound variables, arity, duplicate record keys, non-exhaustive
   match, unused `let`, ...) follow on it.
   **Stage A done 2026-12-12** (Landed: "The Editor checks msh"): parse
   errors with positions and recovery, marks, F8, the checker's domain.
   **Stage B done 2026-12-12** (Landed: "The Editor completes msh"):
   one library (`lib/complete.zig`) for the Editor (run in the checker's
   domain), the shell's Tab and mshls; commands by family with their
   pages' summaries (`lib/cmdindex.zig`, written by `cmdref`); names in
   scope from the lexer; programs through a names-only store view
   (`programs`); the checker's call moved to a worker thread, and a
   dead checker asked for again (`again`). **Stage C done 2026-12-12**
   (Landed: "The Editor knows unit files"): one table of what a unit
   file may say (`shared/units.zig`) that init reads every key through
   (its build fails when the two differ, either way), that mshlint
   checks with in place of its own list, and that the Editor's checker
   checks and completes unit files from (a document in a `conf/units/`,
   `conf/session/` or `conf/sessiongui/` folder, by the path the broker
   reports; the request says so); mshls completes their keys too.
   **Stage D done 2026-12-13** (Landed: "The lint is one library, in
   the Editor too"): `lib/lint.zig` on mshl's own parser (spans from
   `mshl.parseSpans`), every rule mshlint had carried over (the ones
   the parser now refuses left to it) and the deeper ones added as far
   as each can be sure (unbound, used before its `let`, unused `let`
   and parameter with `_` meaning unused, arity of the file's `def`s
   and the language's verbs, unreachable arms, a written-out shape a
   `match` does not cover, duplicate keys in patterns and shapes);
   mshlint, mshls (diagnostics with rule codes, hover, definition,
   symbols, a unit key's line on hover) and the Editor's checker run
   it; the Editor counts errors and warnings and F8 visits both; the
   shell's Tab completes the session's own `def`s and `let`s.
   What is left of item 4: record fields after `$r.` (not started);
   host commands' arity (the command index carries no signatures); the
   formatter is still on the tree-sitter grammar, and with it mshls's
   formatting and the grammar's own highlight queries (the lint and
   everything inside moss are not); a module a file `use`s is read by
   the host tool only (the checker holds no capability to read one,
   and none was given).
   Left from B: a checker that hangs is said after 4 s
   but holds the worker until it is stopped (no way for the Editor to
   stop it: that is init's, and its `again` end asks for nothing else).
   Left from C: unit names after `unit:`, `after:`, `not_with:`,
   `instead:` are not completed (nothing the checker holds lists the
   units, and no capability was given for it); the icon catalog init
   checks `app.icon` against is lib/'s and not in the table; the
   checker is not told a unit file's name, so the Editor does not check
   that an `app:` unit's name fits its record (the lint does); the
   shell's `run` reads `grant`, `give` and `arg` from a program's
   manifest (copied from its unit file) by its own rules, not the
   table's.
5. The Pi shows only 1920×1080 on a 4K monitor (the firmware's framebuffer,
   by hypothesis); real modes come with the display-controller driver.
6. ~~Drills at 1.0× text scale as routine: the Pi runs 1.0× at 1920×1080 and
   the drills 1.5× at 1920×1200, and windows have been wrong only there.~~
   Done 2026-12-13 (Landed: "The gate runs the Pi's desktop: `+1x`
   rows"). (The drills ran 1.5× on 1280×1024, not 1920×1200.) Left: the
   rows cover the session drills only; window widths are pixels that do
   not follow the text scale (see the entry).
7. ~~Window headers an application can fill (asked 2026-12-11, not urgent):
   tabs, a path bar or a search field in the row that is the title bar
   today, beside the window dots, so applications are more compact while
   the top menu bar keeps the full set of actions. The frame is already
   drawn on the application's side (the window-frame library), so this is
   that library and the toolkit: a header area, dragging and double-click
   on its empty parts, the title folded in or dropped. Trusted surfaces
   (sign-in, passphrase) keep a plain frame nothing can draw into.
   Settings, Files, Clock and the Editor first.~~ Done 2026-12-13
   (Landed: "Window headers an application can fill"). Left: no
   application has a search field to put there (Files has none); the
   Terminal and the other msh applications (Users, the browser, Activity)
   keep their title rows. A header behind another window is muted as the
   title was (2026-12-13). Files' toolbar is in its title row since
   2026-12-14, and every header now keeps a grab of three control
   heights and goes under the title row whole when it does not fit
   (DESIGN, "Files' toolbar in the title row"); the browser's controls
   and address field are in its title row since 2026-12-15 (DESIGN,
   "The browser's title row"). Left: the Terminal, Users and Activity
   keep their title rows; the browser has no Stop (a page leaf cannot
   be told to stop a load yet), and no Cmd L or Cmd T (the keyboard
   registry has neither chord).
8. Window widths that follow the text (found 2026-12-13 by the `+1x`
   rows, not urgent): a window's `width:` is pixels, so on the Pi's
   1920x1080 at 1.0x Settings and the Terminal (760 px) and Files (960)
   sit small in the middle of the screen, and at 3x the same pixels are
   cramped (every label the gate found cut short was in a fixed width).
   A width in text units, as `lines:` is for a height, or a share of the
   work area; it changes every window's size, so the owner's call. The
   Terminal's grid also has no inset from the window's edge.

**From the Pi's boot at 390b197 (2026-12-11).** Left by the fix
round that followed it (Landed: "A second fix round from the Pi").
(1) **The SD slot's card-detect pin.** The tree gives the slot
`cd-gpios = <&gpio@7d517c00 5 GPIO_ACTIVE_LOW>`: line 5 (`SD_CDET_N`)
of the SoC's *always-on* GPIO block, not the block `soc-pins` holds
(gpio@7d508500), and nothing holds the always-on block. Reading it
properly needs a device kind for that block (dtsvc's row, the kernel's
list of platform kinds), a holder handing single pins out (`soc-pins`
growing a third block, or a service of its own), the line and polarity
carried from the tree to `sd` rather than written in its unit file,
and that holder started before `sd` (today `soc-pins` starts after the
volume is unlocked; it would have to be up at +1 s). Until then an
empty slot is known by silence (CMD8, ACMD41 and CMD1 all unanswered),
which needs no pin. (2) **RP1's bus-master gate counts USB
controllers only.** A network boot could leave RP1's Ethernet
controller running too; waiting for the network service's report would
hold USB (and the keyboard the passphrase is typed on) until after the
volume is unlocked, so it is not asked for. A Pi profile that starts
only one USB controller waits the gate's 2 s and warns. Run on the
board: the controllers halt and reset cleanly. (3) The refusal at
3ba35080 is **settled** (2026-12-11; DESIGN, "The refusal at 3ba35080,
settled"): the bootloader's first USB controller, left running and
polling its keyboard, refused by the IOMMU every 45 ms until `xhci#0`
halts it, through and after `pciebrcm` clearing RP1's bus-master bit
(seen not to stop RP1's masters; the IOMMU is what confines RP1).
Harmless. Its 92 lines a boot are now 3 (the first in full, then one
summary of the run), and the USB drivers start early in the serial
profile, so the run should end well before +2.7 s. NOT YET RUN ON THE
BOARD: the next boot should show one pair near 3ba35080 and one `...
refusals near address 3ba35080 ... between +0.674 and +T, none since`
with T at the earlier `xhci#0: ... is stopped`. Still open there: the
second controller was never seen refused (only xHC0's addresses), and
the Ethernet controller's read-only state just before mastering is
logged but was not part of this verdict.

**The sign-in screen, after it stays up (2026-12-12).** Left by
Landed: "The sign-in screen stays up, and comes back". (1) Run on the
board: a wrong passphrase, Enter in the name field, the screen back
after a fault. (2) Closed 2026-12-13 ("The sign-in form stays up
while it checks"): `login-start`/`login-wait`, and the form says
"Checking…" in place. What it left (the first boot's network step
frozen through `wifi-scan` and `wifi-join`, the Users app through
`passwd` and `user-add`) closed the same day ("The other forms say
what they wait for"). Left from that: the network step's "Looking for
networks…" and "Joining…" are not drilled (QEMU has no Wi-Fi card, so
the step is never asked there) and want a run on the board; the
browser's download, which waited in `update` too, is a job of its own
since 2026-12-13 (Landed: "A download beside the window"), which left
binary downloads and a notice when one ends out of sight, both closed
the same day (Landed: "Any bytes, and a notice out of sight"), which
left in turn: the suggested name ignores `Content-Disposition` (the
dialog comes before the request); filling the volume is read, not
drilled; a download is not resumed. Still open: a tab fetching through
another node's exit still downloads through this machine. (The
browser's view is its own `state/browser` since 2026-12-13, and
`log-save` is staged too.)
A page's own history reloaded it for ever (`app.html`, found
2026-12-13) until 2026-12-14 (Landed: "A page's own history is not a
load"), which left: a fragment link with scripts off still loads, and
a document come back to by Back starts a new history. Still
waiting in `update`: the Nodes window's Check and Run (`remote`, as
long as the line run or a peer's timeout; `again` would fit, but
nothing slow has been seen there yet). (3) The down page says to
restart the machine and offers no button: nothing on that screen holds
the power to (init's front channel is far more than that). (4) No
drill kills a unit from outside, because nothing but init can; the
drill's screen ends by its own exit, which takes the same restart
path as a fault. The first-boot setup's own retry (`restart: { max:
3 }`) is still not drilled. (5) Other scripts that pass typed text to
builtins whose input rules stop the line (`user-add`'s lengths are
caught by the Users app's `try`; others not audited one by one).

**The world's scripts: right to left, the residuals (2026-12-15).**
Hebrew, Yiddish and the Arabic-script languages display and edit in the
web engine and the toolkit (Landed: "The world's scripts: right to
left"). Open: (1) **mirroring the UI for right-to-left locales** —
window controls, menus, toolbars, list columns, the Files grid and
every `lib/ui` layout read left to right whatever the session's
language; it would take a session direction (from the locale service,
beside the font settings), `lib/ui/layout.zig`'s rows placed from the
right under it, icons that point (back, forward, disclosure) mirrored,
the frame's traffic lights and the top bar's order swapped, text
fields and labels aligned to the start side, and a drill over a
right-to-left session; (2) **typing these scripts**: an input-method and
keyboard-layout arc of its own (`Command.insert` is one printable ASCII
byte; only paste brings Hebrew or Arabic into a field); (3) the
Terminal, `lineedit` and `medit` keep right-to-left text in logical
order (clusters and widths since 2026-12-16; display reordering in a
grid is not done: DESIGN, "The Terminal's text"); (4) a wrapped
toolkit paragraph resolves each line as its own paragraph (its
direction its own first strong character, not the paragraph's); (5)
Nastaliq in the toolkit: web pages set Urdu, Punjabi Shahmukhi,
Saraiki and Kashmiri in Nastaliq by `lang` (2026-12-16), but a toolkit
string has no language and stays Naskh — the session locale is the
natural source, and fontsvc does not hear it (a language in the
`reconfigure` layer, or a cap on `localesvc`); (6) block-level right to
left not done: wrapped flex lines of a column container, a BFC root
beside floats, the static position of an absolute box with `left` and
`right` auto, horizontal scrolling (the engine has none: content past
either edge is clipped, leftward for rtl as rightward for ltr); (7)
dictionary line breaking and vertical text (the portal's last 28
boxes — Thaana, Syriac, N'Ko, Tibetan, Syloti Nagri — are drawn since
2026-12-16: Landed); (8) a space between two words set in a script's
face is measured in the asked-for face: Chrome shapes it in the
script's face, in context, so an Urdu line of 18 spaces is 34 px
narrower there (Nastaliq's space and its kerning) and the Devanagari
lines 2-7 px wider; measuring a space item in its neighbours' face
would close both.

**Files, after the basics (2026-12-11).** Files makes, renames and
deletes (with a counted confirmation), sorts by column and has the
keys (Shift Cmd N, F2, Delete, Backspace/Alt Up, arrows, Enter). Not
there, in the order recommended: (1) **move and copy** (cut/copy/paste
in the File menu, or "Move to…" through the folder picker): `mv`
moves a file between folders of one filesystem but renames a folder
only in place, and there is no copy command at all, so a `cp` (and a
recursive one, counted like delete) comes first, inside the view
Files holds; (2) **a bin** (delete into a per-home `.bin` with Put
Back; today a delete is final and the sheet says so); (3)
**multi-select** (the list widget has one selection; shift/cmd-click
and a set of row ids in the event); (4) **refresh on external change**
(the filesystem has no change notification; Files re-reads only on an
event: a watch protocol on the fs service, or a tick); (5) **back and
forward** history (cheap, in the script); (6) **show hidden** (no
names are hidden yet: a `.`-name convention would need deciding
first); (7) **properties** (size, kind, changed, a folder's total;
`stat` and the tally are there); (8) **free space** per folder is the
volume's already, in the footer; (9) **drag and drop** (no drag
protocol between surfaces); (10) **search** (a recursive name filter
in the script is cheap for a home; content search is not). Also
the interpreter's side of "unknown variable $es": `ls`'s answer read
twice in a def called from a window's `view` lost the def's argument
until made a list (`eager`); find why, or say in msh-pipelines when a
listing must be made first. The
Modified column says how long ago (`3 h ago`): Files holds no locale
service for a written date, and `date` takes no instant.

**The drawing path, after part 1 (2026-12-11).** What is still slow
and why (DESIGN: The drawing path, measured and made cheaper). The
widget runtime re-renders its whole window on every event (script,
layout and raster: a Settings tab ~100 ms under TCG); only the commit
is now bounded by what changed. A window dragged recomposes the union
of where it was and is per step (2.5M px for six steps at 1280x1024).
The dock re-renders once a second to find nothing changed. Commits
from several clients in one moment are composed one by one (no
per-frame coalescing in the compositor). Under QEMU every shipped
rectangle is two synchronous virtio commands. On the Pi every frame
is two copies (surface to the compositor's backing, backing to the
firmware's buffer) and the arrow is software. What part 2, the
display controller's userspace driver, should take over: a hardware
cursor plane (a move then costs no composition), planes or a scanout
the compositor can compose into directly (one copy, and a flip
instead of tearing), real modes. Not verified on the Pi: the
`memcpy` scanout copy and the counts (ask the user to boot once with
`debug=gfx` and read the `gfx: burst` and `wf: frame` lines in Logs).

**The Pi's display controller, part 2: staged (2026-12-11).** What was
read and built is DESIGN, "The Pi's display hardware". In short: the
firmware will not give a larger picture (its frame buffer is fixed at
640x480, 720p or 1080p on the Pi 5, and only `framebuffer_depth` and
`framebuffer_swap` still work in config.txt), so modes and layers are
a driver's; and the firmware leaves the HVS running, so the first
driver adopts that pipeline instead of setting a mode. Every stage
past the probe touches hardware with no console to see a failure by,
so each is turned on for **one boot at a time** first, and the
machine must come back by itself from a black screen (the recovery
design below is part of each stage, not an extra).
- *Stage 0, built, NOT YET RUN ON THE BOARD: the probe.* `hvsprobe`,
  read-only by the page tables (`mmio_read_only`). The user, once, at
  the serial shell: `call (dial hvsprobe)?`, then sends the record it
  answers and every `hvs:` line (Logs, or the serial terminal), plus
  the kernel's boot line `iommu: bcm2712 /axi/iommu@5200`. What they
  settle: the stepping; which channel and pixel valve run; the
  firmware plane's format, read and shown size, address and row
  length; the mode on the wire and its refresh; whether the HVS is
  already scaling 1080p up to 2160p; whether the firmware gives the
  EDID; whether the HVS reads memory through `iommu@5200` or around
  it. Risk: a read of an unclocked block stops the machine (only the
  pixel valve read is exposed, and only behind a running channel);
  nothing persists, so a power cycle is a normal boot.
- *Recovery design (needed from stage 2 on, built with it).* (Layers
  (1) and (2) BUILT with stage 2, 2026-12-11: the trials are `try=hvs`
  and `try=hvs565`; the marker is used from the first trial, not only
  for standing use; the "alternative the unit file names" is the
  screen's plain mode, which it never leaves until the driver's
  optional late give arrives, so no `fallback:` key was needed.) Three
  layers, each sufficient alone for a black screen. (1) **One boot
  only.** A new settable boot flag, `try=NAME` (lib/bootflags'
  `settable`), set with `boot-flags-next "try=hvsflip"` at the serial
  shell or by a Settings button (an administrator's, via `sysinit`).
  The flag rides the existing `once` mechanism: at that boot
  `sysupdate` puts the standing flags back on the boot partition
  before anything else, so the boot after it, however this one ends,
  is a normal one. Init starts a unit marked `trial: NAME` only when
  the boot's flags name it and only `after:` sysupdate has said the
  line is settled (written and read back); otherwise the trial never
  runs on a boot that could repeat. (2) **A marker for standing use.**
  When the user keeps a stage as standing, the driver first writes
  `state/display/trying.msh` (stage, build, boot) through its own
  view, before any register write, and clears it only when the user
  answers the "Keep this display? Reverting in 15 s" dialog drawn
  through the new path, with input that came through it. A marker
  found at start means the last try did not finish: the driver writes
  nothing to the hardware and runs the firmware frame buffer path
  instead, which its unit file names as the alternative
  (`fallback: framebuffer`, a new key: chosen in the unit file, said
  in the log, never silent). (3) **Later, a watchdog.** The SoC's
  watchdog (`brcm,bcm2835-pm`) under a userspace driver that the
  compositor feeds once per presented frame: a stuck pipeline resets
  the machine into (1) or (2) without anyone pulling power. A
  config.txt experiment (32-bit pixels, say) uses the firmware's own
  one-shot instead: `tryboot.txt`, loaded once when the firmware's
  reboot flag is set (mailbox `SET_REBOOT_FLAGS`, vendor tag
  0x00038064, not confirmed here) and forgotten at power-off;
  `sysupdate` would write tryboot.txt and `vcfw` set the flag.
- *Stage 1 (optional, small): 32-bit firmware pixels.* config.txt
  `framebuffer_depth=32` and `framebuffer_ignore_alpha=1` take the
  5-6-5 packing out of every copied pixel. Needs: the probe's plane
  address first (does a 8.3 MB buffer still start at 0x3f800000, the
  address `dtsvc` registers?); `sysupdate` able to write config.txt
  (today `update` writes only the kernel and the flags); turned on by
  tryboot first. If stage 2 lands soon this is moot: the driver's own
  buffers are 32-bit.
- *Stage 2: adopt the HVS, page flip. BUILT, drilled, and THE FLIPS
  RAN 12 MINUTES ON THE BOARD (third trial, 2026-12-11, build a9bed61:
  816 flips at 32 bits a pixel, the picture good)* (DESIGN, "The Pi's
  display controller, stage 2"; layers (1) and (2) above are built, the
  marker used from the first trial, and the driver reaches the screen
  by a late give because the marker's volume asks its passphrase on
  that screen). The first trial declined at its first write (word 2068
  read `20000000`); the second proved the flip and reverted on our
  lists' run-on (they now end with END); the third ran 12 minutes,
  "repaired" 89 words and reverted on a repair's `STILL WRONG`. Its
  watch showed what the "stray writes" of all three were: misreads.
  About one read in 480 of the list memory, while the HVS runs, comes
  back as a word of the list the HVS is walking (`20000000`,
  `80000000`, `6000c00x`) and reads right at the next (DESIGN, "The
  third trial", the inference labelled as one). Nothing else writes
  the list memory. The reads are now verified (a word is right if any
  of 4 reads is; a word with nothing to hold it to is read until three
  spaced reads in a row agree, since two back-to-back reads agreed on a
  misread at the 2026-12-12 adoption; adoption reads its list again and
  corrects a word adopted from a misread, declining only a list that
  moves: DESIGN, "Adoption and the misread two reads agreed on"), the misreads counted
  apart from repairs, the bound counts only real repairs, and a word
  wrong after its own write is said as `A WRITE DID NOT LAND`. The
  probe's first watch died 2.6 s in (a 16-bit counter); the watch now
  survives anything, classifies each difference (read once, stayed,
  moving) and says its first lines a second in (DESIGN, "The probe's
  first watch on the board"). `hvsown` (the firmware hand-over) stays
  in the tree, NOT RECOMMENDED: its motive was a second writer.
  **For the next round, at the serial shell:** (1) on a normal boot,
  `call (dial hvsprobe)? { force: true, watch: 20 }`; send every `hvs:`
  line from `hvs: list memory read word by word` on (the `hvs: watch:
  the first ... ms`, `sample 1's first ... differing words`, `transient
  reads`, and the `word N:` lines are the key ones). (2)
  `boot-flags-next "try=hvs"`, then `power restart`; press Enter at
  "Keep this display?" and use the machine a few minutes; send the
  `hvs: step 1` lines (with any `adopted from a misread, corrected`), every `hvs: A WRITE DID NOT LAND`, `changed since
  it was written`, `list memory reads that came back wrong` and `REVERT`
  line, the `hvs: trial summary` lines (at keep, and at the end if
  reverted), and every `hvs: watch during the trial` line.
  The driver `hvsdrv` holds `hvs` (and, since 2026-12-12, the pixel
  valve behind its channel for the vertical blank's interrupt alone),
  and no `NOTIFY_DISPLAY_DONE` except in `hvsown`: the adopted pipeline
  is the firmware's own; two `dma_shm` buffers; lists at words 2048..2304
  (and their twins to 2816 since stage 3); one `lptrs` write a present, answered at once and confirmed by `dl`
  (`settle`; the compositor writes neither buffer meanwhile); 5-6-5
  then 32 bits; the frame counter looked at the vertical blank (it was
  polled, at each ask and the 100 ms watch, until 2026-12-12; still so
  in `hvspoll`). **The kept trial on bf69de2 "looks much
  more jittery" than the firmware path** (no corruption): the flip
  call waited for its frame and the next present waited 16 ms after
  that, then for an event, so frames went out every second or third
  refresh, unevenly, and the pointer rode them (DESIGN,
  "Smoothness"). Fixed in the code; the next trial's `gpu: flips:` and
  `hvs: flips:` lines (every 5 s) say how it runs, frame gaps from
  the hardware's counter; a `debug=gfx` boot without the trial says
  the firmware path's `gpu: plain:` for comparison. A try not
  kept leaves `state/display/trying.msh`; remove it to try again. Next,
  in order: **confine the HVS by `iommu@5200`** (the hardware pointer
  is built: stage 3; the confinement is built as the `hvsiommu`
  trial, not yet run), vblank by interrupt (built in every trial but
  `hvspoll`, not yet run), the standing-use switch, mode setting. Open from
  this stage:
  - **Whether writes are lost like reads**: vc4 writes lists while the
    HVS runs and never reads back; the driver now says any word wrong
    on every read after its own write (`A WRITE DID NOT LAND`, counted
    in the summary). The next trial's summary answers it.
  - **The display's firmware requests share the control endpoint**
    with `set_cpu` (`thermal` holds it too): a separate badge for the
    display hand-over would narrow that.
  - **Confine the HVS by `iommu@5200`**: BUILT AS ITS OWN TRIAL,
    NOT YET RUN ON THE BOARD (2026-12-12; DESIGN, "Confining the
    HVS"). `try=hvsiommu` (`hvsiommu.msh`, arg 64): after adoption and
    the marker, the driver asks the kernel (`dma_confine`, with the
    HVS's and the frame buffer's device capabilities) to switch
    `iommu@5200` on with the firmware's frame buffer granted read-only
    for the boot; its `dma_shm` buffers are granted as made; the
    firmware's list is read through it for 170 ms before anything is
    written, and a refusal then or later (`dma_refused`, each tick)
    switches it back off and declines or reverts the try. Every other
    boot leaves it as the firmware left it (control 0, not
    translating), said at boot. For the run: `boot-flags-next
    "try=hvsiommu"`, `power restart`, Keep, drag a window; send every
    `iommu: bcm2712` line (boot and after) and every `hvs:` line
    through the keep and the summary. Open from it:
    - **No proof yet that the HVS reads through it**: no refusal is
      what both "confined" and "not in the path" look like. The
      deliberate refused read is BUILT AS ITS OWN TRIAL, NOT YET RUN
      ON THE BOARD (2026-12-12; DESIGN, "The refusal probe"):
      `try=hvsrefuse` (`hvsrefuse.msh`, arg 576) is `hvsiommu` plus a
      buffer made before the ask (never granted, no kernel surface
      added), at which the pointer's plane is pointed for 12 frames at
      32,32, refusals counted at each vertical blank 6 frames before,
      during, and 12 after the put-back. For the run:
      `boot-flags-next "try=hvsrefuse"`, `power restart`, Keep, move
      the mouse and wait ~5 s; watch the top left corner for a 200 ms
      square (nothing there: refused; a magenta-and-green checkerboard:
      bypassed); send every `iommu: bcm2712` line and every `hvs:`
      line, above all `hvs: refusal probe:` (PROVEN / NOT PROVEN /
      INCONCLUSIVE) and the kernel's `refused DMA from the HVS` lines
      with their nearest grants. Open after it: whether the violation
      register's `>> 5` holds on `@5200` (a wrong one says
      INCONCLUSIVE, outside the buffer); what the HVS does on an
      aborted read (trap-page zeros, or an error bit: said beside the
      verdict).
    - **The frame buffer's capability is held twice** (the screen
      draws in it; the trial only names it to the kernel, never maps
      it): a narrower "names this memory" capability would be tighter.
    - **Standing use**: built as `hvsflip` (the standing-use switch,
      below); `hvsiommu` stays as a trial for diagnosis.
    - What else reads through `@5200` the tree does not say (the
      writeback blocks `mop`/`moplet` name no IOMMU; a second monitor
      on HDMI0 would be the firmware's list on channel 0): a refusal
      would say, the nearest grants with it.
  - **Vblank by interrupt: BUILT, drilled on the model, NOT YET RUN ON
    THE BOARD (2026-12-12; DESIGN, "Vblank by interrupt").** Not the
    HVS's end-of-frame lines (behind the L2 controller at 0x7c502000,
    which nothing drives) but the pixel valve's own interrupt, straight
    to the GIC (valve 0 SPI 0x65, valve 1 SPI 0x6e): `dtsvc` registers
    the valves with their interrupts, the trials `hvs`, `hvs565`,
    `hvsown` and `hvsiommu` are given both valves, and the driver takes
    the one behind its channel (1 on the board, HDMI1), enables
    `PV_INT_VFP_START` alone, and sees each flip taken at the vertical
    blank; the compositor is told by the driver's bell (`FlipReq.bell`)
    and arms no tick for a flip in flight. Not given, INTEN already
    someone's, or not coming as a vertical blank in a 250 ms try
    before the first list: declined, said, nothing written; polling is
    only `try=hvspoll` (arg bit 7), for comparison. For the next trial:
    `boot-flags-next "try=hvs"`, `power restart`, Keep, idle 10 s, then
    drag Settings for 10 s; send every `hvs: vblank` line (the valve as
    found, the first three interrupts, the try's verdict, and the costs
    line each 5 s), the `hvs: flips:` and `gpu: flips:` lines (`asked to
    shown` against polling's 15.4/21.1), and any `NOT TRIED`. If it
    declines or `flips seen at irq` shows mostly `2nd`, then the same
    with `try=hvspoll` for the comparison. Open from it:
    - **Which bit**: at `VFP_START` vc4 assumes the HVS has taken
      `lptrs` for the next frame; if the board's `HVS line at irq` and
      `2nd` counts say otherwise, `PV_INT_VACT_START` (bit 6) is the
      one-constant change.
    - **INTEN as the firmware leaves it** was never logged; a set bit
      declines the try (not shared).
    - **The interrupt never sleeps**: CLOSED: built 2026-12-13, run
      on the board and the standing display's default since 2026-12-14
      (DESIGN, "The interrupt sleeps"). After 500 ms with nothing asked
      (no flip, pointer move or clock ask, nothing pending) and once the
      flips are confirmed, INTEN's bit 7 off and INTSTAT's latch
      cleared; the next request clears the latch the blanks slept
      through, turns the bit on and only then writes, so its flip is
      seen at the first blank after it (the race host-tested); slept
      frames not counted missed; the lost interrupt still a doubt while
      awake (drilled: a valve silent at its wake reverts). The standing
      display (`hvsflip`) still never sleeps until the board's lines
      say the trial's sleep is right (the lines and numbers under "A
      present timed to the frame", below).
    - **The driver's death**: if it dies without its revert, the
      kernel masks the line but INTEN keeps bit 7 (harmless, not undone).
  - **The standing-use switch: built, drilled on the model, and RAN ON
    THE BOARD (2026-12-12, build 0344-04bc7f7, a plain restart with no
    flags; DESIGN, "The standing display"; a locked decision, "Pi
    display"):** iommu@5200 on at the driver's ask (control 04090801, 5
    read-only grants), 16 vertical-blank interrupts against 16 frames,
    the first flip shown, 32 bits, the pointer's plane, and `hvs:
    confirmed: flips running 3 s at xrgb8888, 17 taken, 202 vertical
    blanks, no error bit, 0 refusals`, its marker removed; no notice,
    no revert. `hvsflip` (the `hvsiommu`
    configuration, standing, no keep question) at every boot but one
    whose arguments say `display=firmware` or name a trial; its own
    guard file `state/display/unconfirmed.msh`, removed once its flips
    run clean for 3 s, keeps it down at every later boot (init's
    `guard:`) until removed. For the first standing boot (no flags; a
    plain `power restart` once this build is installed): send every
    `hvs:` line (about ten), the `gpu: presenting by page flips` line,
    any `init: ... hvsflip` line, every `iommu: bcm2712` line and any
    `STANDING DISPLAY` line. If the screen shows nothing: power off and
    on (the next boot is the firmware's picture, unless the driver had
    confirmed), or at the serial shell `boot-flags-set
    "display=firmware"` and `power restart`, then send the log of the
    black boot (Logs keeps it). Open from it:
    - **3 s of clean frames stands in for a person's Keep**: it cannot
      see a picture that is wrong without an error bit (the model
      cannot show one either). The watchdog (layer 3) would close a
      hang; a wrong-but-clean picture needs the person, who has
      `display=firmware`.
    - **The probe is refused beside the standing driver** (`not_with`):
      probe at a `display=firmware` boot.
    - **The standing summary is one line every 30 minutes**; "on
      request" (a command that asks the driver) is not built.
  - **A driver-side revert reaches the screen only at the next present**:
    CLOSED for every driver with a bell (2026-12-13, drilled on the
    model: `fliplate`'s second boot reverts with no present asked for
    and the compositor goes back at once): a ring with no flip in
    flight is now asked about (`flip_rang`) and a `reverted` answer
    copies the picture to the firmware's buffer then. A polling driver
    (`hvspoll`) has no bell: there it is still the next present.
  - The keep question's timeout and Escape paths are drilled only by
    reasoning (the drill presses Enter); the revert path itself is
    drilled through the model's stalled counter.
- *Stage 3: the hardware pointer. BUILT IN THE TRIAL, drilled on the
  model, not yet run on the board (2026-12-11).* A second plane in
  every list (64x64 premultiplied ARGB, its own pixel memory and
  handle, as vc6_plane_mode_set builds one), clipped at the edges,
  hidden by VALID clear; a move is one `FlipReq.pointer` and costs no
  composition and no buffer flip. Unlike vc4's async update nothing is
  written into a list the HVS runs: each list has two twins, a move
  goes into an idle one (only the changed words, each read back) and
  `lptrs` moves to it, taken whole at the next frame. On trial at its
  first showing; an error bit gives it up for the boot and the
  compositor composes the arrow again (DESIGN, "The pointer as a
  plane"). For the next trial: send the `gpu: the pointer`, `hvs: the
  pointer's plane` and any `POINTER PLANE GIVEN UP` lines with the
  `flips:` lines.
  *Ran on the board (2026-12-12): the pointer smooth, a dragged window
  not.* Fixed in user space (DESIGN, "A window dragged through the
  flips"): a pointer move no longer restarts the clock of a buffer
  flip waiting for its frame (flips were seen taken only in frames
  with no move: 6 to 10 presents a second while dragging); a move's
  damage merges with what a buffer is owed instead of stacking (9.6 MB
  copied a present while dragging, more than the screen); and while a
  window is dragged the pointer goes with the flip that shows the
  window under it (`FlipReq.pointer` bit 2). For the next run: the
  three `gpu: flips:` lines (the third new: damage a present, window
  moves, flips that carried the pointer), each `gpu: flips: a window
  dragged:` line, and the `hvs: flips:` lines (frame gaps now count
  buffer flips only), from an idle spell and a drag of Settings. Open
  from it:
  - **"Shown" is polled**: the compositor learns a flip was taken at
    its next batch or 10 ms tick (idle `asked to shown` 15.4 ms, about
    7 of it polling: inference); user space has no finer clock short
    of spinning. Vblank by interrupt ends it: built (above), not yet
    run on the board.
  - **The window's own latency**: a client-driven drag is a round trip
    behind the mouse, and the pointer now waits for it. If that feels
    laggy on the board, a compositor-driven "interactive move" (the
    client asks, the compositor moves the window with the pointer in
    the same present) is the next step: a protocol change.
  - **A third scanout buffer**: not built; composition already
    overlaps a flip in flight and the copy it could hide is about a
    millisecond after the merge (DESIGN). Revisit only if the board's
    lines show presents waiting on the copy.
  Remaining for the display, in order (the standing display, the
  confinement, the vertical blank by interrupt and the refusal probe
  have each run on the board, 2026-12-12): a present timed to the
  frame and the interrupt's sleep were built as the `hvslate` trial
  (2026-12-13), run on the board beside the plain standing display
  (2026-12-14: a dragged window about one frame behind the hand in
  place of two, every timed present in the drag making its blank, no
  interrupt missed, half the interrupts while idle; the numbers are in
  DESIGN, "A present timed to the frame") and are the standing
  display's default since: hvsflip's arg is 14400 and the trial unit
  is gone. What remains: mode setting (4K, stages 4 and 5 below). Open
  from it:
  - **A present lands in the tick before its slot, not at it**: user
    space has the kernel's 10 ms tick and no finer timer, so the gain
    is about half a frame on average, not a whole one. The whole frame
    needs a one-shot timer at a counter deadline (`timer_at` on a
    notification, each core's compare value set for the earlier of its
    next tick and its earliest deadline; DESIGN describes it): kernel
    work, a decision of its own, not done.
  - **The HVS's lead before the interrupt** is unknown: the margin
    (2 ms, widened 1 ms a miss to 8) carries it; the board's `missed`
    and `margin` say how big it is. A margin pinned at 8 ms with misses
    going on would mean `lptrs` is taken well before VFP_START (the
    "which bit" question above).
  - **To see its costs again:** `boot-flags-next "debug=gpusvc,hvsflip"`,
    `power restart`: every five seconds `gpu: flips:` (with `paced:`),
    `hvs: flips:`, `hvs: vblank:`, `hvs: vblank sleep:` and
    `hvs: frame clock:`. Not `debug=gfx`: a line a frame from every
    program that draws.
- *Stage 4: a 4K desktop by adoption, if the probe shows the HDMI
  already at 3840x2160 with the HVS scaling.* Then the plane goes
  3840x2160 unscaled and nothing below the HVS changes. Needs the
  compositor's limits raised (`shared/display.zig` max 1920x1200, the
  scanout surface size in kernel/ipc.zig), 33 MB buffers, and text
  at 2.0x: 4x the pixels per damaged area, which the part 1 numbers
  say is affordable for typing and pointer work and heavy for window
  drags (2.5M px per six steps becomes ~10M). If the HDMI runs 1080p
  (the monitor scaling), 4K and 1440p need stage 5.
- *What the board said (2026-12-11).* The monitor is on HDMI1 at
  1080p60 (`HDMI1: best-mode 2 (limit 2) 1920x1080 60 Hz`; frame buffer
  `FB0 disp 1`, so HVS channel 1, pixel valve 1) and the monitor scales
  it: stage 4's "by adoption" has no 4K signal to adopt, and 4K needs
  stage 5. The panel is 3840x2160 native by the bootloader's EDID log;
  the mailbox's `GET_EDID_BLOCK` is refused. The firmware reports the
  HVS's clock off while it runs, so the probe reads past that only when
  asked (`call (dial hvsprobe)? { force: true }`). Its first forced run
  (build 390b197; nothing froze): stepping C, channel 1 running one
  unscaled 5-6-5 plane at 0x3f800000 (a 32-word element), 59.88 Hz,
  pixel valve 1 at CEA 1080p60, `iommu@5200` bypassed: the shape stage
  2 adopts, recorded word for word in DESIGN and in `lib/hvs.zig`'s
  `board`.
- *Stage 5: real mode setting.* Pixel valve timings, the HDMI encoder
  and PHY (vc4_hdmi.c and vc4_hdmi_phy.c's vc6 parts), the two HDMI
  clocks set through the firmware's clock interface, hot-plug, EDID
  over DDC (`brcmstb-i2c`) unless the firmware's tag answers,
  infoframes, and for 4K60 HDMI 2.0 scrambling. The large one; every
  mode change a trial first, with the keep dialog.

**Near-term priorities (2026-09-12).** Complete the shared GUI foundations
and text interaction first: the "Unified GUI framework and polish" and
"GUI editing residuals" work below, plus the existing terminal-tabs arc.
Build reusable behavior in the toolkit and validate it across applications,
text scales, and resolutions. The following follow-ons are recorded for later;
they are not prerequisites for this GUI work or a commitment to build them all
at once.

**Pictures (2026-12-09, asked for by the user: an image viewer, help
and software update as the first applications the desktop lacks).**
A PNG, a JPEG or a GIF opened in Files is shown in a new application,
whole, larger or smaller, with the view moved over it by buttons. The
decoders were there (the browser's); what was not was a way for a
picture to reach a program, a place to hold its pixels, and a widget
to draw it (DESIGN: Pictures). Files offers the picture through a
second instance of the document broker, which looks at the file's
first bytes and serves it in pieces; the viewer holds that broker's
receiver and nothing else of the user's, no view and no network. It
is the script runner built with a 72 MB region, so its script is
sixty lines and no other script pays for the region. `write` writes a
bytes value as bytes. The `guishell` drill makes a 6 by 4 PNG at the
prompt, opens it from Files and reads its blue off the screen. Open:
no Open of its own (the broker's chooser is the text broker's), no
next or previous (it is not given the folder, by design; a broker
that can be asked for the file after this one would do it), no
dragging, rotating or printing; an animated GIF is its first frame;
about twelve megapixels at most, since the picture is decoded whole
into memory reserved against a session's 360 MB (a decoder that
scales as it reads would lift that); scaling at full size is
exercised by no test (the drill's picture is 6 by 4); Files decides
by the name's ending, so a picture without one goes to the Editor and
is refused there as not text.
Help (the second of the three, the same day): the documentation that
ships with the system, in a window. The guides and the 218 command
pages in two lists, a field that finds the pages saying a phrase, and
the page itself drawn by the web engine from the same Markdown the
site and `help` read (DESIGN: Help). The program is the page's broker
and answers its requests for pages itself; it has no network, so a
link between pages is followed and a link out of them is not, and the
line under the page says where it pointed. A page host may now start
without a network view when its program serves pages of its own. A
new drill (`help`, profile `help`, no network in it) opens the
window, loads a page from the list, searches, and opens a found page.
Open: no back or forward and no search within a page; a link that
leaves cannot be handed to the browser; it is in Applications and not
on the dock or in a menu (the dock's drills count its pills); its
page reserves 118 MB as every page domain does, so Help and the
browser cannot both be open in a 360 MB session, which is a question
about the session's budget or about a page image that reserves less.
Software Update (the third, the same day): what `update` does at the
serial console, in a window, for an administrator. It says what is
running, asks the server, shows what is offered with who vouches for
it and what changed, installs it through the update service and
offers a restart (DESIGN: Software Update). No new authority: the
update commands reach the service through the machine's init, which
an administrator's session was already handed, and the service checks
and writes as it does for the console. The server's address is one
setting for both. `gui` learned `again`, so the window says what it
is doing between the steps. A new drill (`updgui`): the window as a
unit of the machine, the serial row's fixture server and boot
partition; no server set and it says so, the address typed and saved,
drill-5 offered and installed, the kernel on the partition read back
by the runner. The first run on the Pi failed (2026-12-10): the files
went to the home, which is 8 MB. They go to a staging folder of the
system volume now, a capability an administrator's session is handed,
and `guishell` opens the window in a session (DESIGN). Open: the
refusal a user who is not an administrator meets is not drilled; no
drill installs from inside a session (the session drill has no
server); the window does not answer while fifty megabytes are
fetched; a home is 8 MB whatever the disk, which Pictures and every
other program that saves will meet; the flow is written twice (console and window). No
progress through a file, no checking on its own, and it is in
Applications and not on the dock. Run on the Pi the same evening by
the user, and it did not know the update server: the address had
been set at the console before the window existed, in the console's
own file, which a session cannot read. The step that keeps the
system's settings at every start (`apply`) now carries that file to
the setting when the setting is absent, and the console reads the
setting first, so there is one address; the serial row sets one the
old way, runs `apply`, and reads it where the window does.
And made as large as the screen it "looks awful" (the user, with
photographs): its content in a band at the top, and Files the same.
A column that is offered more height than it needs now takes it, and
a `scroll` area grows, so a window can keep its controls at the
bottom; Files' panes, Nodes' and Settings' lists and Software
Update's message take a larger window's height. Open: every other
window of ours has been looked at only at the size it opens at (Demo
and the Settings forms stay at the top, which may be right for a
form); a window cannot say how small it may be made.

**The Terminal, the prompt and window switching: what the round of
2026-12-10 left.** (DESIGN, "The Terminal's drawing, the prompt's
keys, scripts by path".) ~~Open: Alt-Tab walks windows in the order they
opened~~ — closed 2026-12-17: the seat's keyboard service tells the
compositor every release, and Alt-Tab walks most recently used first,
committing when Alt is let go (DESIGN, "The keyboard: a seat service,
layouts as data"). A scroll
repaints every row of the Terminal (a blit within the surface, or a
compositor scroll, would make it one row). The full-screen console seat
(term mode 0) draws each write without the 16 ms frame pacing. The
Terminal's shell still has no line to the session manager (`share`,
`passwd`). The counts that showed the cost were taken under QEMU; the
Pi has not been timed. Other apps' list and scroll heights are still in
pixels (`h:`), which do not follow the text scale; `lines:` exists for a
scroll now, and Software Update uses it, but Disks, Logs, Users,
Permissions, Settings, Calendar and Calculator were not audited at each
scale.

**Notices, round 6 of 6: notices set for later, the Clock, update
checks (2026-12-11).** Agreed with the user: the time lives in the
notice service, not the app; the service is eager and keeps what is
waiting in the home; a time that passed while the session was down
comes late and says so; repeats daily, weekdays, weekly; automatic
update checks a setting, off by default (DESIGN: Notices set for later,
the Clock, and update checks). A poster sets a notice `at` a time of
day in the user's zone (following the wall clock and the zone, which
the locale service owns) or `in` a wait (monotonic), and may exit; the
service shows it as that poster's, held to 50 waiting a sender; a
poster lists, cancels and switches its own, the control end every one.
A notice set for later has the service's own buttons (Snooze N min,
Dismiss), carried out by the service with the poster gone. `alarms:
true` on a unit's notice give lets its notices break through do not
disturb (the Clock's; any other is refused). The Clock (`clockapp`):
clock, timer, alarms, each a notice in the service, nothing kept by
the app. `updcheck`, a session unit holding exactly what Software
Update holds to ask the server, checks once a day when an
administrator turned it on in Software Update and posts "Update
available: VERSION" with a button that opens it. Commands `notice-at`,
`notice-in`, `notice-scheduled`, `notice-cancel`, `notice-enable`,
`update-due`; `fmt-time`/`fmt-date` take an instant. New row
`noticetime`. Open in round 6: **Calendar reminders** (Calendar has no
events; when it has, a reminder is a notice set for later keyed by the
event, replaced when the event moves and cancelled when it goes, at
the time or 5, 15 or 60 minutes before); no stopwatch (the window ticks
once a second and msh has no monotonic milliseconds); a paused timer
lives only in the Clock's window; a running timer's notice has no
progress; a zone change makes a time of day that is then past come at
once, late, rather than skip to its next; a wait whose session ended is
kept by its wall time, so a clock set while signed out moves it; no
quiet hours, and no repeat finer than weekly; the automatic update
check runs only in a signed-in administrator's session (a machine
nobody signs in to is never checked), and a clock set back can bring a
second check in a day; the update-available notice and the snooze are
host-tested and not drilled (the drill machine has no update server in
a session, and a snooze is ten minutes); the late wording ("was due
7:00 AM") is drilled only through its host test (a drill would wait a
minute). Seen once in this round's gates and not explained: a kernel
panic `unrefShm: no ref to drop (0 pages, created by )` as a `guishell`
session was torn down (after the notice service and the dock exited);
the row passed four times alone and in the next gate, and the log was
overwritten before its trace was read. Hunted once more on 2026-12-11 with the
compositor's surface changes in (`-Donly=guishell -Dsoak=10 -Dcopies=4`,
forty runs): it did not come back. What it says is that a reference
was dropped on a shared buffer already freed and cleared (0 pages, no
creator): a second release of one shm cap or mapping.

**Notices, round 5 of 6: notices across the fabric (2026-12-11).**
Asked for by the user ("if some device's battery is low, or finished
some command"); agreed: subscribe, not push; a resumable cursor; the
node named by the receiving side; no buttons across; critical lowered
unless trusted (DESIGN: Notices across the fabric). A system unit per
machine, the hub's link service (`hublink`), owns what this machine
follows (no node by default) and what it exports (its notices for
everyone by default; for administrators too; or nothing), as its own
settings in `state/hublink`, changed only by asking it. For each
followed node it holds a relay, an end of this hub the issuer mints for
that one node (the hub stamps the node on every row put on it: the node
the link looked up through the fabric, never the row's word), and an end
of that node's hub opened at the door it published to the pool (one end
per follower, so no two share a buffer; a row the exporter took from a
third node is never offered). The cursor (that hub's nonce and serial)
is kept by this hub beside the node's rows: a dropped link or a restart
of the link goes on with nothing twice; a new start of that hub drops
its rows and reads afresh; an exporter that stops sharing takes its rows
away. Sessions need nothing new: a row of another node's is a notice of
origin `node` ("Network on node 2"), muted as `net@node2`. Commands
`hub-follow`, `hub-unfollow`, `hub-follows`, `hub-export`, through the
machine's init (an administrator's authority). Drill sets are three bits
now (the session template's `drill: 4` is the new drill's). New row
`noticefab` (two nodes, node 1 with a screen). Not built, and why: **a
user's own sessions on other nodes.** The fabric has the primitive (a
session manager signs a challenge with the user's identity key and
another verifies it under the record's public key: the home lease); what
is missing is the second session. A user has one home, served by one
session, so at most one session in the whole fabric (the locked "Homes
across the fabric": a lease refuses a local login and a local session
refuses a lease). Building it needs a decision first: a session without
its home (a "satellite" holding no lease: no Terminal history, no
settings of its own), or a home two sessions may serve (the coherence
the lease exists to avoid). With a second session, the design: the
session's notice service mints a read-only, per-user feed end (its
app notices, no buttons, progress kept) and hands it to its session
manager on its `hubfeed` channel; a manager asked for a user's feed by
another node's manager answers a challenge signed with that user's key
(a new label, not `home_lease_label`), proves its own side by signing
the asker's nonce with the same key (so both ends hold the key), and
hands the feed across the fabric; the asking session's notice service
pulls it with a `Feed` exactly as the hub's, listing rows as origin
`node` with the node stamped by its manager from the fabric session.
Open in round 5: the link starts at boot only under a profile that lists
it (the drill's; elsewhere on the first `hub-follow`, `hub-follows` or
`hub-export` after each start), so a machine's follows resume after a
restart only once someone asks; the export is the same for every node
that follows (the fabric does not tell a service which node calls, so a
per-node list would need that first); at most 8 followed nodes and 16
live rows of each here (one past is refused, and said in the link's log
once a look); the remote end's buffer is the fabric's 32 KB, so a node
exporting more than about fifty long notices at once is refused
`too_big` until some go; a followed node's state is read by the
command only (Settings has no page for it); the link pulls every node
every half second, one after another, so a node whose fabric call
times out delays the others' looks by that long; the drill pulls no
link (the link-drop path is the host test's, with a sink that drops
before the sync), and its two nodes' teardown is not checked (node 2
is stopped by the runner).

**Notices, round 4 of 6: the machine's hub and its sources
(2026-12-11).** A machine notice hub (`noticehub`, a system unit,
`named: true`) holds up to 64 machine notices, each for everyone or for
administrators, stamped with the unit that posted it (DESIGN: Notices:
the machine's hub). Three tags: `hubpost` (a source's end, introduced by
name), `hubwatch` with `control: true` (the issuer, the session
manager's) and `hubfeed` (a session's way to its subscription: an end
of the session manager that asks `hub_watch` and nothing else; the
audience is the record's, and the badge's). The hub holds nothing of
any session: each session's notice service pulls (`changes`, `rows`)
with a cursor kept in its history and a per-start nonce, lists machine
notices as origin `system`, keeps a dismissal, drops what was
withdrawn. Sources: the network service (connected, two minutes; lost,
until back; one key), init (a unit that failed, administrators, one
notice per unit counted in place, critical when left down; queued until
the hub is up), the thermal service (75 C warm, 85 C critical), and the
session's own service for the home (90%, 97%, from `statfs`; the home's
accounting is per session, so not the hub's). Init's front channel is
badged per unit for units given a named service, and
`InitRequest.reintroduce` hands such a unit its end again after the
service restarted: the session manager and the `hub-*` commands use it.
Commands `hub-send`, `hub-withdraw`, `hub-rows`; the bar names a system
source by what it is. New row `noticehub`. Found on the way: the
shell's `ps` read sixteen domains at most and dropped the rest without
a word (the Pi profile's seventeenth, the hub, pushed `uart` off the
`serial` row's table; now 128); the drills' 32 MB disk was 92% full, so
every session's home said it was nearly full and broke every drill that
counts notices (the disk is 64 MB); a showing banner updated in place to
critical kept a normal banner's five seconds (it stays now). Open in round 4: the network
and thermal services hold no init, so after a hub restart they post
nothing until they are themselves restarted; a session program's failure
is not told (the session's init has no hub); a machine notice already
there when the bar starts is listed but gets no banner (the bar's rule
for whatever is there when it starts); the home check runs every 30 s
from the session's start, so a home filled while signed out is said at
most 30 s after sign-in; the heat source is unit-tested only (no sensor
in QEMU) and unverified on the Pi; network "lost" is unit-tested only
(the drills cannot pull a link); if a session asks for a subscription
just as the machine shuts down after the hub restarted, the session
manager's `reintroduce` call and init's `settle` call could wait on each
other (not seen; both are short).

**Notices, round 3 of 6: do not disturb, muting, and the Terminal's
long command (2026-12-10).** The notice service owns the preferences it
acts on: do not disturb and up to 64 muted sources, in its own folder
(`state/notices/prefs.msh`), changed only by asking it. It stamps every
row the bar reads with whether it may banner (`critical` always, `low`
never, `normal` unless quiet or muted); the bar obeys the stamp. A muted
source's notices are kept, never banner and are not counted unread; the
poster is not told. Settings holds a third, narrower end, `noticeprefs`
(a `prefs: true` give, `introduce_prefs`): preferences, the sources'
names and counts, Clear all; not a notice's text, a press or a single
dismissal (the service refuses them; `notice.endMay` is the one table).
Settings gained a Notifications tab; the bar's list a do-not-disturb
switch, and a bell struck through while it is on. The Terminal's shell
posts "Finished: COMMAND" when a line typed at its prompt took at least
`notify_after` seconds (`conf/terminal.msh`, default 10, 0 off) and the
console says its window is not focused (`ConsReq.focused`, answered by
`term`, refused by every console without a window): no new capability,
no in-band record a program could print. Six commands (`notice-prefs`,
`-quiet`, `-mute`, `-unmute`, `-sources`, `-dismiss-all`). A unit's
`drill:` names a set now (`drill: 2`), so a second drill's session units
stay out of the first's. New row `noticeprefs`. Found on the way: the
runner's warm-run log offset was shared by every drill running beside
a warm one (now per thread); the toolkit took a table as `children`
only as a list (it takes both); the x86_64 `login` manager had 48 KB of
kernel memory to spare and now has a 2 MB budget. Open in round 3: no
quiet hours on a schedule (do not disturb is on or off); the preferences
file is editable by an application holding the home read-write, as the
history is, and is read only at session start; the long command's
notice is the Terminal's, so a program run there can post a lookalike
(as it could post anything as `terminal`); a command that reads input
for a long time (an inner shell) counts as long; the threshold strip in
Settings offers five values, and any other is set in the file by hand.

**Notices, round 2 of 6: the bell, banners and the list (2026-12-10).**
The top bar draws the session's notices: a bell by the clock with the
count of notices in the list (accent while any are unread, muted when
seen, nothing when empty), banners at the top right for new `normal` and
`critical` notices (five seconds, fifteen with buttons, the pointer stops
the time, three at most, newest on top; `critical` stays), and the list under the bell
(newest first, a cross to clear, Clear all, buttons while the poster
lives, a click opens the application). The bar holds `noticectl` and
asks `changes` on its 100 ms tick (DESIGN: Notices on the screen). The
compositor has a **top layer**: `top_layer`, the control endpoint's to
grant, refused to an ordinary client; above every window, never focused,
hit on its own area only, and not shown at all while a trusted surface
(the login form) is up. An update by key changes a showing banner in
place without restarting its time, and shows a gone one again only if it
became more urgent or gained buttons. Software Update posts when an
update is offered and when one is installed. The `notices` drill now
clicks a banner's button, waits a banner out, opens the list from the
bell and clears it, at 1.5x and 1.0x, with pictures kept; `comp` checks
the layer's refusal. Open in round 2: the bar's dropdowns and the
launcher are not in the top layer (they take the focus, which the layer
never does); the list moves by the wheel only, no keyboard or dragged
scroll bar; if the notice service stops the bar shows a muted bell until
the next session, because an end can only be had by introduction and
init cannot tell which unit asks on its unbadged front channel (a front
channel badged per unit would let init re-introduce, authorised by the
unit file: the clean fix); the notice service now starts with every
graphical session, pulled up by the bar's give.

**Notices, round 1 of 6 (2026-12-10, agreed with the user: a
notification system in six rounds).** Each graphical session has a
notice service (`noticesvc`) that owns the user's list: who posted each
notice, the answers waited for, the limits, and a history in the home
(DESIGN: Notices). A program posts through the `notices` capability,
given in its unit file; the top bar will read and answer through
`noticectl`, the control end. The sender's identity is the crux, and is
general: a unit file may say `named: true`, and then init holds that
service's channel alone, introduces each unit a unit file gives it to by
the unit's name (`IntroReq`), and hands the unit the end the service
minted for that name; `connect_named` (so `dial`, `launch`, `start`)
is refused for it. The origin of a notice is the service's stamp, never
the sender's word, and a program not given the service cannot reach it.
Given now to Terminal (what a user types or sources there posts as
`terminal`), Calendar and Software Update. Commands: `notice-send`,
`notice-ask` (`ok BUTTON-ID`, or `err` `dismissed`, `expired`,
`timed-out`, `cleared`, `gone`), `notice-list`, `notice-clear`; for the
control end `notice-rows`, `notice-press`, `notice-dismiss`,
`notice-seen` and `notice-changes` (a change count a reader asks each
tick or waits on). Limits refuse with reasons: 80-byte title, 400-byte
body, three 24-byte buttons, UTF-8 without controls, 20 live a
program, 10 at once then 2 a second, `critical` the system's only, 200
kept in all. A program that exits leaves its notices without buttons.
A unit may say `drill: true` to exist only in a drill's session. A new
drill, `notices`, signs in three times without a form (alice, alice,
bob) and proves the origin, the key, every limit, the four ways an ask
ends, the refusals by name, the history across sign-in, and that bob
sees none of it. Found: init's `logLine` wrote past its line for a long
prefix, and killed the session's init; and a held wait took a token-0
reply meant for another caller (the service now always replies by
token).
The remaining rounds, in order: **2** (landed, above) the bar's bell,
banners and list, and the compositor's top layer; **3** (landed, above)
the Terminal posts when a long command ends, and Settings gets a
Notifications tab (mutes, do-not-disturb); **4** (landed, above) a notice hub per machine, to which system services post the facts
they own (a network joined or lost, a unit that failed, a home nearly
full, heat), with `critical` notices that stay and pierce
do-not-disturb, and each session's service subscribing; **5** (landed, above)
delivery across the fabric: subscriptions to other nodes' hubs (origin
`node`); the user's own sessions on other nodes waits on a second
session (above); **6** notices at a
time (deliver-at), the Clock's timers and alarms, Calendar's reminders,
and Software Update's update-available; the service then starts with
the session rather than lazily. Open in round 1: a program with the
home read-write (Terminal, Files) can edit `state/notices/history.msh`,
accepted by the user for now; a home with its own `conf/units/` skips
the session template, so it has no notice service unless it lists one;
the service is not restarted for clients that already had it (their
ends die with it, and their commands say it has gone until the program
is started again); a notice written in the 250 ms before a session ends
is not in the history; only the notice service is converted to
`named: true` (the clipboard and the document and picture brokers have
the same gap: they cannot say which program is calling); a control end
holder shares one buffer per end, so two would each need their own
introduction (they get one: each `control: true` give is introduced
separately).

**The kept ring: a boot's end recovered after a reset (2026-12-10,
agreed with the user).** The kernel also keeps its log, framed, in
memory a warm reset leaves alone (a range the port provides through
the HAL, `kept_ring`; 256 KB), and says in one line at boot what it
found there: found N bytes M records of boot NONCE, how it ended,
torn at an offset, or why none. The log keeper reads the previous
boot's records under `introspect` (`log_read`'s new selector, the one
kernel change), adds the ones it had not kept to that boot (matched by
the boot's nonce and each line's place in the kernel's log; format 2
records are `seq@pos`), or makes a boot of them when it never saw the
boot, marks a stop nobody asked for, and lets the ring go. Found per
port: QEMU `virt` keeps RAM across a reset (top of RAM below 4 GB);
OVMF moves the top of low memory between boots, and 32 MB into the
first large usable region is stable on x86_64; the Pi 5 is unknown
and its boot line will say. `panic=reset` (off on every image) resets
after a panic, except after a boot that panicked within 60 s (the
loop guard). Drills: `restart` crosses its reset in one QEMU and
asserts nothing is duplicated; `keptring` panics before userspace and
late, and reads both back (DESIGN: The kept ring). Open: whether the
Pi keeps memory across a reset, and whether its last lines reach
memory without a cache clean (a hang or a watchdog reset does not
clean); whether the Pi should reset on a panic (the user's to decide);
a panic halts only its own core, the others run on; recovered lines'
times are the ring's stamps (time of day, UTC), not the session's
zone; a released ring's 128 KB is not given back for the boot.

**Logs: trouble at once, a whole boot saved (2026-12-10, the finishing
round agreed with the user).** A line that says something went wrong
(the kernel's warnings and errors, init's word of a death or a
failure, a refused spawn, out of memory, a crashed window update) is
written and committed at once, at most every 250 ms and eight times
in ten seconds; other lines within about three seconds. The keeper
looks at the ring four times a second (there is no doorbell but the
console owner's). `gboom` now stops its first boot hard a second after
the crash and reads it back on the second. Save shown… and Save
boot… write any amount through the picker's new `append`, the app
still holding no view of the home (`log-save`). Each script unit's
domain is named after its unit by init, so the log's sources are
`console`, `calculator`, not `mshrun`. Logs shows the session's zone
(the locale service's new `at`); saved files stay UTC and say so.
Init says `unit failed (exit N)` apart from a clean close (DESIGN:
The kept log: trouble at once). Open: a program's own warnings carry
no level and are not trouble; a saved file is not one replacement
past its first part; the panic's tail (now the kept ring, above).

**Logs, and a kept log (2026-12-10, asked for by the user: there is no
console channel from the dev machine to the Pi, so when something goes
wrong there is nothing to show; then "a complete logging lifecycle").**
The machine's log is kept on the system volume by a service of its
own, `logkeep`, and the Console app is now **Logs**, which reads it
(DESIGN: The kept log, and Logs). The keeper holds `introspect` and a
read-write view of `state/log` and nothing else: it reads the ring
from its first byte, appends numbered, timed records once a second,
writes everything when init asks on the way down (so a restart from
the menu keeps its own last lines), keeps each boot within `max_boot`
(its first half and newest lines) and lets the oldest boots go by
count, age or the folder's total, never the current one. The limits
(8 boots, 30 days, 2 MB a boot, 16 MB in all by default; at most 100,
3650, 64 MB, 1 GB) are kept in `state/log/limits.msh` and changed
through the keeper. An administrator's session alone is handed the
folder read-only (`logs`) and the keeper's control endpoint (`logctl`:
forget a boot, set the limits), as `introspect` is honoured only
there. Logs: this boot live or an earlier one, a source, a filter,
Copy line, Copy shown (4 KB), Save… through the Save dialog (256 KB),
Forget… and Limits…. Commands: `log-rows` (now `boot`, `source`),
`log-boots`, `log-text`, `log-limits`, `log-limits-set`, `log-forget`.
Drills: `restart` boots its disk twice and reads, saves and forgets
the first boot from the second; `guishell` copies a line; `guishellro`
sees bob handed neither. Not built, on purpose: compressing old logs,
which the volume already does to every block (LZ4). Found: the users
service's unit was at init's limit of sixteen gives (now twenty), and
a window's render scratch was an arena whose growth by half wasted up
to a third of its 512 KB (the buffer is used directly now; the table
holds 300 rows, not 400).
Open: **sending logs to another machine** (a shipper domain with a
network capability the keeper does not hold, reading the kept folder
read-only by its cursor, boot and record number; TLS; which protocol,
syslog over TLS or something of the fabric's, is the user's to
decide); the last second or two before a panic or a hang, and the
panic's own lines, are not kept (a userspace keeper stops with the
machine; the kernel stays out of the disk's path); the kept log is as
private as the system volume (encrypted when it is); a program's line
has no level, only the kernel's do; a boot's start is
recorded only once the clock is known, and the times are UTC; the
current boot is taken to be the newest kept one (it is unless the
keeper did not start); the limits are not in `conf/app` (the keeper
would see the saved networks' keys there) and `apply` does not set
them; Copy shown takes 4 KB.

**Permissions (2026-12-10; the sixth and last of the applications
the user chose on 2026-12-09).** A window that says in words what
each application of the session can reach, asked of the session's
init, which handed it (DESIGN: Permissions). With it the set is
complete: Calendar, Users, Calculator, Disks, Permissions, and the
time zone. Open: what a program is handed while it runs (a picked
document, an accepted share) is not shown; the machine's units are
not listed; nothing can be changed, and whether a user may take a
grant away from a program is undecided.

**Disks (2026-12-10; the fifth of the applications the user chose).**
A window that shows the system volume's use, each user's limit, and
for an administrator the disks and their partitions; `disks` is the
command (DESIGN: Disks). It reads and changes nothing. Open, and a
decision for the user before any of it is built: unlocking,
formatting and partitioning from a window, each of which needs an
answer to who holds the disk while it is written. Also open: which
partition is the system's, partition names, a home's use.

**Exact numbers in msh (2026-12-10; the user: "make those functions
available to msh so we can perform exact math in scripts/programs as
well").** The Calculator's arithmetic as a value: `exact "0.1"`, `exact
2`, and `+ - * / %`, unary minus and the comparisons work on it, an int
beside it taken exactly and a float refused with a message that says
to write the number as text (DESIGN: Exact numbers in msh). The
functions are commands, `exact-sqrt` ... `exact-abs` and `exact-pow`
(msh has no `^`), `exact-write` writes one as `calc` does; `str`,
`type`, `int`, `float`, `round`, `floor`, `ceil`, shapes (`x: exact`),
`match`, `sort`, `to-data`/`from-data` know it. Comparisons are exact
or the line fails saying it cannot tell, never a guess. The value is
kept flat (`calc.flatten`: bytes, no pointer), so it is copied and
lifted as text is; each step works in a scratch arena given back when
it ends, and a loop's memory does not grow with its length. Bounds
refuse cleanly: a fraction past 400,000 bits, an expression past
2,000 steps or 400 deep. The commands live in `lib/mshexact.zig`,
which every host registers (through `user/calccmds.zig`) and the
language's tests and doc examples run. One page, `docs/arithmetic.md`,
now explains the arithmetic for the Calculator and msh both. Open,
and a decision for the user: **whether a decimal written in a script
should be exact by default** (so `0.1 + 0.2 == 0.3` without `exact`),
deliberately not done; it changes what every existing script's
decimals mean and how fast they run, and is to be put to the user
once exact numbers have been used for a while. Also open: two equal
expressions of different kinds are not seen equal (`√2 + √3 ==
√3 + √2` cannot tell); `sort` and `==` on exact numbers allocate and
can fail, which `uniq` and `group-by` do not (they compare the kept
bytes, so they are exact for fractions and by expression otherwise);
an exact number is 15 to 50 times slower than an int; `to-json`
refuses one; `exact` cannot be handed a literal's source text, so
`exact 0.1` is refused rather than read as a tenth.

**Calculator (2026-12-10; the fourth of the applications the user
chose, "it'll need to be correct").** Exact arithmetic on fractions
of whole numbers of any size, with no floating point; answers written
whole, with a repeat marked, or cut and saying so, and never rounded
(DESIGN: Calculator). `calc` is the command, in every program that
runs a script. Held to Python's `fractions` over 2,500 random
expressions. Second pass the same day: roots, powers, `e`, logarithms
and trigonometry, exact where a fraction times π, √n, e^r or ln r
says so (`√2·√8 = 4`, `sin 30° = 1/2`), otherwise digits from interval
arithmetic that are certain, or marked `≈` on a digit's edge; held to
Python's `decimal` over 446 expressions and 320 function values.
Third pass the same day: the window rebuilt (the user: "improve the
calculator display"): a display panel with the answer in large
figures that shrink to fit and never move the keys, a 5-column keypad
whose keys fill their cells with the functions on keys (and their
inverses behind `inv`), and a history of the last eight sums, a row
pressed bringing its sum back; maximized, the keys grow. For it the
toolkit gained a `display` font role, a label's `shrink`, a button's
`fill` and `quiet`/`accent` variants, a field's `align: "end"`, and a
grid that grows. And whole powers too large to be exact
(`(1+1/1e9)^1e9`, `2^(10^7)`, `9^9^9`) are written in digits from
intervals instead of refused. Open: a sum of different kinds
(`ln 2 + ln 3`) is not simplified, so some exact answers come out
`≈`; the history is not kept past the window; no drill runs the
window at 1.0× or 2×; msh cannot take a character off a string
(`calc-back` stands in).

**Users (2026-12-10; the third of the applications the user chose).**
A window for the machine's accounts, and the commands under it:
list, add with a limit, change the limit, make an administrator,
remove, change one's own passphrase (DESIGN: Users). The account
commands are one module for the shell and for windows. Found on the
way: the system's default time zone was never applied at sign-in (a
misread `try`), fixed. Open: nobody can reset a forgotten passphrase,
and by design nobody could open that home; no use-against-limit
figure; no drill applies the system's default zone at a sign-in; the
house icon stands in for one of people.

**Calendar (2026-12-10; the second of the applications the user
chose on 2026-12-09).** Pressing the top bar's clock opens the month,
today marked, in the session's zone and language (DESIGN: Calendar).
`guishell` presses the clock, steps a month and comes back. Open: no
events; the week's first day is a short list of regions and not data;
the grid's rows are uneven. (It had the grid's icon until the user
said to fetch more: nine were added on 2026-12-10, one for each new
application and for Pictures, Help, Web and Editor, which had been
borrowing.)

**Small writes kept, and sizes written one way (2026-12-10, the
user: "timezone doesn't stick", and "the size is expressed in KB
always; we should humanize byte sizes better (and make this a shared
functionality)").** A volume commits within two seconds of holding
anything uncommitted, where it had waited for 144 dirty blocks or a
sign-out and so lost a saved setting to any restart that was not a
sign-out (DESIGN: What a volume was told). Sizes are written by one
piece of code, `shared/size.zig`, reached from scripts as `fmt-size`
(DESIGN: Sizes). Init's power-off asks the users service to commit
open homes first (`settle`), and a console session's `power` reaches
the machine, which it never had. Open: I did not reproduce the zone's loss on the Pi itself; a size's
decimal mark ignores the locale. The log's lines use it too, but
for the ones that hold a figure against a limit, which stay exact.

**Homes the size of the disk (2026-12-10, the user: "Why is it 8MB?
That's kind of an insane amount", then: default to the remaining
space, configurable when users are added and at first boot, unified).**
A home is as large as the system volume unless its user has a `disk`
limit; existing homes grow in place at their next sign-in, in one
crash-safe step (DESIGN: A home as large as the disk). Users are made
one way (`add_user`): the first-boot window and the console's first
user, `user-add` from an administrator's session, and `apply`; each
can set the limit, and `user-limit` changes it. The `login` drill has
alice (no limit) see the whole volume, makes carol at 16 MB, raises
her to 24, and finds her file after the home grew; bob may do none of
it. Open: no window for any of this yet (the Users application is
next but two); homes without limits can fill the disk for each other;
freed space in a home is not returned to the system volume, and a
home never shrinks; a home made before today grows to 128 GB at most
(its groups are 16 MB); a home on another node keeps its size, since
its volume cannot be asked; the Pi's own home has not been grown yet:
the first sign-in after this update does it (16 MB to 100 GB took 2 s
under KVM; not timed on the Pi's disk). Found on the way, and fixed:
mossfs damaged any file written past 256 MB, and would have damaged a
volume at its 8,193rd object (DESIGN, same section). Open from that:
the other tree walks were read and are bounded, but no test takes a
single file through all four levels with an audit at each commit;
a volume that already holds a file over 256 MB written by an older
build may be damaged and nothing checks for it (none is known: the
largest file any build wrote was a 53 MB image).

**Time zones (2026-12-09, asked for by the user: "a way to set
timezones in the os. Maybe in settings?").** A session has a time
zone: a place, from the IANA database, whose clocks the system
follows through every change (DESIGN: Time zones). Settings has a
Date & Time tab where a user finds a zone by name and takes it, and
an administrator sets the default for those who have chosen none;
the top bar's clock and every date and time formatted on the desktop
are the zone's from then on and at each sign-in. The reader is
checked against Python's own implementation at 14,544 instants over
all 313 zones. The `locale` drill sets Kolkata and Chicago and checks
offset, name and hour; `guishellro` has a user who is not an
administrator search for a zone and take it. This is the first of a
set the user chose the same day: the clock and calendar, a
calculator, users, disks and permissions follow. Open: file dates in
a listing, the machine's log and the serial console are still UTC;
the zone is the one locale service's, so two sessions at once would
share it (as they share a locale); the search is over zone names, so
a town that is not a zone's name is not found (the database's
`zone1970.tab` has countries and comments that would help); newer
zone data comes with a newer system, where the locale data has an
updater; no drill crosses a change of the clocks.

**The serial console has a door (2026-12-08, asked for by the user).**
Its shell is not a session: it holds the whole filesystem, the
network's control endpoint and the installer, and until now it gave
its prompt to whoever was at the debug connector once the volume was
open. With `arg: 1` the shell asks who is there before anything else,
and does not judge the answer itself: it is given a session manager's
channel and asks it whether the name and passphrase are an
administrator's (`SessReq.check`, new: the record is unsealed as a
login unseals it and what comes out is wiped; no session, the same
pause before a refusal, which does not say what was wrong). A user who
is not an administrator is refused. On a machine nobody has an account
on, the first is made there by the request the screen's first boot
uses, so a machine with no monitor can be set up. Nothing typed at
the door goes through the line editor, so none of it is in the
history. A shell given no session manager stays shut and says so; it
does not open without one.
Found on the way: under QEMU the serial profile started no entropy
driver (the Pi's hardware one is "not for this machine" there), so
`apply` gave up waiting for the pool after a second, exit 195, and its
failure took the boot down while the row's script was still being
typed: the row passed on a system that was shutting down, with no
users. The virtio driver is started under that profile where the
machine has the device, and init says a failed step's exit code.
The `serial` row signs in at each of its three boots, and at the
first is refused as a user who is not an administrator and with a
wrong passphrase. No row makes the first account on the serial line
(every drill's volume has users by then). Open: signing out of the
console without a restart (`exit` there ends the system, as before);
the session manager the console asks is a second instance beside the
screen's, over the same records; the installer's card now wants an
account of its own before `sysinstall`, which is a step an install
medium should not need.

**The language has a page that is run (2026-12-08, asked for by the
user: "in-depth documentation on how msh works").** `docs/msh.md` is
the language for someone writing it: values, words and strings, lists,
records and tables, pipelines and every verb, `if` and `match`,
functions and closures, results with `?` and `try`, shapes and
signatures, data and JSON, modules, scripts, and a table of every
built-in. `docs/shell.md` remains the program around it. Each example
that begins with `>` is a transcript, and a host test types every one
at the real interpreter, a session a page, and compares what is
shown; the same test fails if the page does not mention a word the
language defines. So the page cannot drift, and writing it against
the interpreter found what reading the code had not:
`sort-by`, `select` and `keys` ended the program when given a list of
like records that had been written out and not made by a command (it
fits the table shape and was taken for a table as it stood: in the
system, the shell died); `get` could not take a column from one; such
a list was shown as its records stacked with nothing between them;
and int arithmetic wrapped round in silence, with the least int
divided by -1 ending the program. All fixed, each with a test: a list
of like records is a table to the verbs that work in columns and on
the screen, and an int that does not fit is an error.
Two of the page's limits were lifted the same day, asked for by the
user. `if` is a value wherever a value can be written (`let x = if c
{ a } else { b }`, in parentheses, as a block's answer), nothing when
no branch is taken. And a string takes a variable's fields:
`"$f.name"`, `"$l.0"`, as deep as the dots go. Whether a dot is a
field is the value's to say when the string is made: after something
with no fields the dot is the string's own, so `"$name.txt"` of a name
that is a string is unchanged, and a record without the field is an
error. Twenty-nine strings in the system's own drill scripts already
wrote `"$r.status"` in their failure messages, which until now said
the whole record and then ".status"; they now say what their authors
meant. The editor grammar parses both (regenerated with tree-sitter
0.26.3), and the lint reads the variable's name from a dotted
interpolation.
**Every command has a page (2026-12-08, asked for by the user: "a
page per command; same info as the help command returns").**
`docs/commands/NAME.md`, 195 of them: the language's verbs, the
shell's own commands, and every family a program may be given (files,
the system, programs and units, the network, TLS, HTTP, the fabric,
web pages, JavaScript, windows, documents, accounts, settings,
locales), plus the five functions the system shell defines at startup
(`update` and its kin). `help NAME` shows a command's page, then a
guide's; `help commands` is the index; the site has the same pages.
What a command takes and answers is not written by hand: it is the
signature the interpreter checks at each call, read by
`tools/cmdref.zig` from the tables the programs are built with (the
families' sources compile for the host; the shell's own signatures
moved to `user/shellsigs.zig` so they could) and written into each
page's `sig` block. Which commands there are is not a list either: a
family's commands are the quoted words in its source that its
signature function answers for. `zig build cmdref` writes the
synopses and the index; the check (a page for every command, the
synopsis the signature's, every argument named, a summary, examples,
no page for a command that is not there, no guide page with a
command's name) is part of `zig build test`. Three guide pages were
renamed for that last rule: `getting-started` (`start` is the command
that starts a service), `updating`, `wireless`.
The language's verbs were written against the interpreter, their
examples run by the tests like the guide's. The other 150 were written
by five helpers, each from one family's implementation and two
finished pages, and are prose that was read but not run: their
examples are not executed.
Reading every command's code to describe it found, and this fixed:
`mkdir` on a name that is a file answered `io` and never closed the
descriptor the service had opened, one lost at every try; `tree
--depth` with a negative number, and a filesystem error code this
build does not know, ended the program; `passwd` could answer a word
(`home_elsewhere`) its signature did not list, and `screen` likewise
(`no_screen`), which the interpreter reports as the host's slip;
`module` listed `not_found` twice. And in the language, asked for by
the user on reading the pages: `first` and `last` with no count answer
the item itself or nothing (they answered a list of one, which is
shown like the item and is not one, and an empty list for an empty
one), and a minus sign hard against a number is a negative number as
an argument too (`round -2.5` was an error).
Three of what it found, decided by the user the same day and done:
`accept` was two commands under one name (a share's and a socket's;
in a shell with a network the socket's won, so a share could not be
accepted at the serial console), and is now `accept-share` and
`accept-connection`, each with its page. The machine's power is an
administrator's: a session's init refuses `power` for anyone else and
the session goes on (the `login` row asks as a user who is not one),
and the session manager, whose check it is, does not pass up the
request of a session that ended asking; the desktop's menu says why
it did nothing. And `write` and `save` replace a file whole or not at
all: the text goes to a new file beside the old (`.~` and eight hex
digits) which is renamed over it, a failure removes the new one and
leaves the old, and a full volume is `no_space`, not `io`. A link is
still written through in place. Open from that: a machine that loses
power between the write and the rename leaves the `.~` file; the
volume must have room for both.
Found and NOT fixed, each needing a decision or more than a line:
`save` adds a newline to piped input and not to an argument; `send`/`recv` on a TLS
handle, and `status` on a worker, can answer words their signatures
lack; a bad reply from an `http-serve` handler ends the server; the
interactive shell never sets what `domain-rows`, `log-rows` and the
`machine-*` commands need, so they answer "unavailable" there; `power`
is taken from any program holding init's channel with no
administrator's check; `wifi-join` answers `err` for "joined, and not
saved"; `listen` does not refuse a port already listened on; `gui`'s
`node:` and `isolate:` fall back in silence, against this document's
own rule; the window commands send 16 bytes of a title; `login`
ignores the answer to its `wait`; and the shell's tab completion
knows a fraction of the commands. The helpers' full notes are in this
commit's message.
Open, from the page's own list of limits: nothing prints from the
middle of a function or loop; only a variable and its fields are
replaced inside a string; `{}` is a block; a user's function has
no `signature`. And the commands (`ls`, `fetch`, `wifi-join`, ...)
have no reference page: `help` and `signature NAME` are what there is.
**msh has a section of its own** (2026-12-08, asked for by the user:
"its own section and then pages went into more detail about how the
language worked, including in the shell, programs"). The one language
page is twelve: `msh.md` (what it is, a first look at all of it, every
built-in) and a page each for values, pipelines and verbs, decisions
and loops, functions, results, shapes, data, modules, the prompt,
scripts as programs, and the tools. They are flat files (`msh-*.md`),
so `help msh-values` shows one and the site lists them as a group of
their own; the shell's page keeps what is the program's (its
capabilities, the run handshake, the interpreter's memory) and points
at the rest. 603 lines of examples are run by the tests, a session to
a page. Writing them against the interpreter found, and this fixed:
a function that calls itself without end overflowed the host's stack,
which on moss is the shell's own fault and, at the system's console,
the machine's shutdown — calls now nest 200 deep and the next is an
error at the prompt (a call costs about a kilobyte of the hosts'
512 KB at its worst, measured); a function that remembers another
function (`let add2 = (twice $inc)`) was never released, nor anything
its session held, because the scope collector counted the references
a scope's names hold and not the ones its functions' captures hold;
and text that is not data ended the line under a `try` around
`from-data`, being a syntax error and not the command's failure.
Pages that said `ls | where` now say `ls? | where`, which is what
runs. Found and NOT fixed: a worker's handler may be 32 KB by `spawn`'s check and 8 KB by
the worker's buffer, and a service script over 8 KB is cut in silence;
`mshrun` wires the network commands whether or not it was given a
network, so they exist and fail there where the shell's are absent; a
script whose last value is not data (a result, say) returns nothing
through `run mshrun`, silently; the desktop Terminal's shell is given
neither the program store nor the session manager, so `use NAME`,
`install`, `share` and `passwd` do not work there; two shells
of one user each write the whole history file, and the last wins; a
record field read from JSON with a
space in its name is written by `to-data` as text `from-data` refuses.
**Names, operators and strings say one thing each** (2026-12-08,
decided by the user on reading the above: "allow variables with dashes
in them, and … have the operator `-` (and other math operators, for
consistency) have a space to remove ambiguity"; then "spaces for
comparisons makes sense for consistency"; and of strings, "just use
the curly braces for all interpolation … cut it off before it goes
into the wild"). A variable's name may have a `-` inside it where a
letter or a digit follows, as a command's and a field's already
could: `$first-arg`, `$a-2`. So an operator stands free, a space on
each side, the six comparisons with the five of arithmetic, and one
that does not is refused by name ("`*` needs a space on each side to
be an operator: a * b"), where it was a word, an argument, or a second
statement. A `-` hard against a `$` or a `(` is the negative of what
follows, in an expression and as an argument (`-$a`, `round -$r.n`,
`-(1 + 2)`); `- $a` is not. In a string a variable is `${name}` and
`${name.field.0}`, and a bare `$name` there is a syntax error that
says what to write: the rule that a dot was a field "while the value
has fields" is gone with it, since the braces say where the name ends
(`"${name}.txt"`, `"${name}-old"`). A word is still a word, so
`2026-12-08`, `10-20` and `a/b` need no quotes. What the old reading
had been hiding: `let b = $a-1` bound `b` to `$a` and then ran `-1` as
a statement of its own, showing -1 — nothing required a `;` or a new
line between statements, so any expression followed by another was
two; a statement now ends at `;`, a new line or `}`, and one test of
the interpreter's own had passed that way (`(fn [a: bool] { $a })
true` showed `true` because `true` was the second statement). `$a*2`
and `$a+1` were "cannot call a int"; `$a>2` was a comparison though
`$a-2` was not. An unknown `$a-1` where `$a` is known says how to
subtract. Every script, drill line, test and page was converted by a
script and the dotted ones read by eye (all were fields); nothing in
`boot/` or `lib/msh/` had an unspaced operator. The grammar reads the
new names, `${…}` and a negated argument (`-$` and `-(` are tokens, so
`-x` stays a flag); the lint refuses what the interpreter refuses and
the grammar alone would let through (an unspaced operator, `- $a`, a
bare `$name` in a string); the formatter keeps a negation hard against
its operand. Open: only a name and its fields go in the braces, not a
calculation; the grammar does not read a lone `-` as an argument
(`echo a - b`), which the interpreter does.
**The site: light and dark, search, colour for msh** (2026-12-08, asked
for by the user). The site follows the system's appearance and has a
switch (auto, light, dark) kept in the browser and applied before the
page is painted. Search is an index made at build time
(`search.json`: a row for each section of each page, 1,593 of them,
870 KB before the server compresses it, fetched when the box is first
used) and a few lines of scoring in the browser: every word must be in
the section, a page's or a command's own name counts most, then a
heading, then the text; `/` goes to the box and `?q=` links to a
search. msh examples are coloured by a small reader in the same script
(`tools/docsite.js`, written out as `site.js`), which follows the
language's lexer in spirit and decides nothing; in a transcript only
the typed lines are coloured, and an error's line is marked. With
scripts off the pages are as they were. Checked by headless
screenshots in both appearances, since no browser was at hand to
drive. Found on the way: `\|` inside code in a table cell showed its
backslash, on the site and in `help`; the backslash is the table's,
and is dropped. Open: search inside moss (`help` has none); the
signature blocks (`sig`) are not coloured.
**msh: what was quietly wrong says so** (2026-12-08; a list drawn up by
probing the interpreter after the pages, and the user's "fix the
quietly wrong items first"). A record literal with a name twice, and a
parameter list with one twice, are refused when read (both were kept,
and the first found); in a data file too. `def` of a word the language
reads for itself at the head of a statement (`if`, `let`, `match`, …)
is refused: the function could never be called. `first` and `last`
refuse a negative count (it was taken for none). A verb whose one
value comes down the pipe or as an argument refuses both (`"x" | len
3` measured "x"). `sort-by` refuses a column whose values have no
order between them, a number and a word (the rows came back as they
went in). A list is shown one item to a line whatever the item is: a
list inside it as `[2, 3]`, a record as `{a: 1}` — `[1, [2, 3]]` read
as three items, and two unlike records as one. And a loop has no
value: `for` and `while` had their last turn's, which a prompt then
showed. One item on the list was not a fault: a line shows its last
statement's value only, by design, so a failing line shows only its
error; the prompt's page said each statement's value was shown, and is
corrected.
**msh: sort, uniq, group-by, and the piped value as `$in`** (2026-12-08;
the two the user chose from what a one-liner first runs into). `sort
[--desc]` puts a plain list in its values' order (there was only
`sort-by`, which needs a column) and refuses a list with no order in
it, by kind. `uniq` keeps the first of each item, in a list or a
table, where it stood. `group-by COLUMN` answers a row for each value
of the column, first met first: the value, `count`, and `rows`, the
rows that had it as a table — so a count by a column is `group-by |
select`, and a total by one is a `map` over `rows`. And what came down
the pipe is `$in` for the length of the stage it came to: `5 | $in +
1`, `x | match $in { … }`, `x | if … `, `x | "…${in}…"`, and in a
command's arguments. Before, a stage that was not a command ignored
its input and `$in` existed only inside a function, so using a piped
value once meant writing a `def`. A function's own `$in` is untouched:
the stage's is unset for the length of a call (a block is a function).
The first cut gave it to stages that were not commands only; `x |
$in.field` is read as a call of a value, and showed that one rule for
the whole stage was the simpler thing to say and to build. Open:
`sort-by` and `group-by` take one column.
**msh: no early exit, and three verbs in its place** (2026-12-08). The
user weighed `return`, `break` and `continue` (first Ruby's way, with
values and a `return` that leaves the function from inside a block)
and chose to have none: "elixir style makes sense; no early
return/break"; and no calculation in a string's braces. Both are in
the locked decisions above. What they would have been for is three
verbs: `take-while F` and `skip-while F`, the items before and from
the first that fails a test, neither asking about what comes after;
and `collect`, a list of results as one result (`ok` with every value,
or the first `err`), so that `($xs | map { int $it } | collect)?`
fails as a whole with the `?` outside the block. The pages say what to
write for a guard, an early stop and a skipped turn.
**msh for real programs: measured, and the first step** (2026-12-08; the
user: "capable enough to be able to write 'real' programs with and
have a good level of performance", and of memory, "built for those
paradigms"). Measured first, on the build machine, one statement
each: `fib 24` (150,000 calls) 45 ms and 8 MB; a million-item `range |
map | filter | reduce` 305 ms and 205 MB; a 5,000-item list built by
`$xs + [$i]` in a loop 480 ms and 659 MB; recursion past 200 calls
refused. Speed is not the trouble; memory is: nothing a statement
allocates is given back until the statement ends, and a statement has
2 MB at a prompt and 1 MB in a script, so `range | reduce` ends near
35,000 items and the list near a few hundred. The order agreed: (1)
limits that are the host's, and a line that can be stopped; (2) memory
given back inside a statement; (3) one iterable, pulled from the end
of the pipeline, so a huge input is walked without being held (the
user's model: `xs | map { … } | first 5` does five; `eager` runs
everything and passes it on; `each` is for effects and always runs
them all); (4) recursion (tail calls in constant stack, a much deeper
bound otherwise); (5) cheap appending; (6) raw speed last.
Step 1, done here. The bounds on a loop's turns and a range's items
were constants in the interpreter (100,000 and a million) and are the
host's (`Limits`): a shell keeps them and `limits` shows and changes
them; a script run by `mshrun` has no bound on its loops. And a
running line can be stopped: the interpreter asks its host now and
then (every 4,096 calls and loop turns) whether to, the shell looks
at what has been typed without waiting, and a Ctrl-C ends the line
with `error: interrupted`, which no `try` catches; other keys typed
meanwhile wait for the next prompt. The virtio console refused to say
what was typed without waiting, and answers now. Open: a line waiting
inside one command (a `sleep`, a `fetch`) is stopped when the command
returns; `range` is still built whole, so its bound stays.
Step 2, done here: a call and a turn of a loop have memory of their
own, given back when they end with the answer (or the names the turn
bound) copied out, and the boxes made in them that nothing holds are
freed then and not at the statement's end (DESIGN: msh's memory inside
a statement). Measured again: `fib 24` 90 KB (was 8 MB), the 5,000-item
list 1.5 MB (was 650 MB), the 5,000-character string 0.5 MB (was
15 MB), and a `while` of 200,000 turns making strings, lists and
functions stays under half a megabyte at the top level and in a
function, which a host test holds it to. Time is unchanged. Not changed, and step 3's:
the pipelines (a million-item `range | map | filter | reduce` is still
205 MB), since each stage's whole answer lives until the statement
ends. Found on the way: a value is 40 bytes, so a million ints is
40 MB whatever is done about laziness (for step 6); and the HTTP
server's own per-request allocations (the request record, what it
reads) still pile up in the line that called `serve`, which a region
per request in `user/httpcmds.zig` would end. Open with it: a name
that holds a large value and is bound to two names is copied twice
when a loop's leftovers are squeezed out.
Step 3, the language's half, done here: a pipeline is pulled from its
end. `range` (now with or without an end), `map`, `filter`, `where`,
`take-while`, `skip-while` and `first N` answer a list still to be
made, a recipe that is a value like any other, and whoever wants items
walks it one at a time, each item in memory of its own. It is made
whole, once, when it stops being piped: by `let`, a literal, an
argument, a calculation, the prompt. A function whose last statement
is a pipeline hands it on unmade, so functions are stages. Two verbs
with it, as the user asked: `each` (every item, for what is done, no
answer) and `eager` (made now, and passed on). `for` asks for an item
a turn. The bound a shell keeps is now on a list made whole
(`list_items`, was `range_items`), not on a range. Measured: the
million-item `range | map | filter | reduce` 42 KB (was 205 MB), and a
host test walks 300,000 generated lines through `map`, `filter`,
`where`, a function, `reduce`, `each`, `len` and `for` under 256 KB.
Changed with it, and documented: what a function does to an item
happens when the item is asked for (`map { rm … } | first 5` removes
five), and two stages take turns item by item. The host's half, done here: a host can
hand the interpreter a text it reads a piece at a time (`Source`,
`Interp.linesOf`), and `read-lines PATH` is a file's lines that way:
16 KB at a time, the file opened and closed around each piece so a
walk given up half way holds nothing. `append PATH TEXT` with it, to
build a file a piece at a time. The shell drill makes a 2.2 MB file at
a 2 MB prompt, shows that `cat` cannot hold it, and counts, measures
and searches its 40,000 lines; a host test walks four megabytes in a
quarter of one. And a connection (2026-12-08, asked for by the
user): `recv-lines SOCKET` is what comes over a socket or a TLS
connection as lines, taken as they are asked for. A connection is read
onward only, so a host source of this kind hands items over one at a
time (`Source.next`, `Interp.itemsFrom`) and what it read past the
last line taken is kept by connection for the next reader, `recv`
included; asking again goes on, it does not start over. Drilled over
loopback and over TLS. And its bytes (2026-12-08, the user: "pattern
matching on a raw stream of bytes should make working with future
GPIO devices relatively clean and easy"): `recv-bytes SOCKET` is a
connection's bytes as ints, one at a time, sharing what is kept with
`recv` and `recv-lines`. What makes matching on them clean came with
it: `chunk N` cuts any list into lots as they are asked for, so a
stream becomes frames; an int may be written in sixteens (`0x7e`),
which the values page had listed as a limit; `to-ints` gives bytes
already in hand as a list, and `to-bytes` takes a list of ints, for
the message going out. A frame is then a list that `match` takes
apart by position: `[0x7e, 0x01, $hi, $lo] => …`. Nothing here is the
network's: a device read onward (a UART, an SPI or I2C transfer) is
the same kind of source (`Source.next`) when its driver has a command
for it. Open with it: a pipeline step for each byte is the cost of
taking them one at a time, right for a message with a layout and wrong
for bulk, which stays `recv`'s (the pages now say which to use when,
with what each costs). And bits (2026-12-08): six operators on an
int's bits, as words since `|` is the pipe and in the plain words the
rest of the language uses (`bit-and`, `bit-or`, `bit-xor`, `bit-not`,
`shift-left`, `shift-right`; Erlang's `band` and `bsl` were weighed
and are shorter, harder to read, and collide with a word people
write); and `bits WIDTHS`, which cuts bytes or an int into fields by
width from the top bit, with `from-bits` the other way. A frame with
a four-bit kind and a sixteen-bit reading is then `match ($f | bits
[8, 4, 4, 16]) { [0x7e, 1, $chan, $value] => … }`: Erlang's binary
pattern as a verb and the list patterns already there, with no new
syntax in `match`. A shift that would push a set bit off the top is
an error, as any answer that does not fit is. Open with it: nothing
shows an int in sixteens or twos; a field is read high byte first
only; the six words cannot be bare strings. And the verbs that held
every item (2026-12-08, asked for by the user), each as far as it can
go: `uniq` is a step of the recipe, giving each new item as it is met
and holding one of each different item; `last` walks to the end
keeping only what it answers; `sort` and `sort-by` still need every
item, except that `sort | first N` keeps only the best N (the ten
smallest lines of a file of any size, in the memory ten take).
`group-by` is left as it was: its answer holds every row, so there is
nothing for it to let go of, and the page says so and points at
`reduce` for counting. A host test holds each of the three to 256 KB
over 300,000 items. `uniq` then finds an item by what it holds (a
hash over the ones kept, in its box): 300,000 different items in
66 ms on the build machine, where each had been looked for among all
the others. Every `uniq` is now the one step, so a list, a table and
a list still to be made agree on what the same is (`1` and `1.0`, in
an item and in a row's fields; a record in any field order). And the
lint warns of a `map` whose block does something in front of a stage
that stops early, naming the command and the two ways out (`each`,
`eager`); what does something is a list of the system's commands,
since a host's are not the lint's to know, plus a redirect and a
function of the file's own that calls one. No script in the tree
trips it. What `uniq` has met was at first in the pool a program's named
values are kept in, a megabyte shared with them; it is now the line's
memory, in blocks that are handed back when the walk's box is freed
and used again by the next (`Pieces`), so the bound is the line's and
a loop that asks for `uniq` each turn does not grow. Open with it: a
verb that counts by a column without keeping rows does not exist.
The lint then saw through a module's functions (2026-12-09): for
`$m.name` with `let m = (use …)` in scope it reads the module's file
and looks into the function, and the module's own functions it calls.
What follows `use` is a path in a view or a name in a store, neither
of which a tool on a build machine has, so the file is looked for
from each folder above the linted one (`boot/` for a script's path,
`lib/msh/NAME.msh` for a name), and a module not found is not looked
into. The language server does the same. A function reached through
a name is followed one step (`let f = $m.tidy`, `let f = fn …`). And
the linter was then gone through for what else it let past (asked for
by the user), by giving it programs the interpreter refuses. Added,
each an error where it runs: a `def` of the file's own called with
the wrong number of arguments; a verb of the language given too few
or too many, a piped value and an argument where it takes one or the
other, or a literal that cannot be what the parameter is (from the
builtins' own signatures, so a new verb is checked with no change to
the lint); a parameter named twice; a `def` named with one of the
language's own words (it had been a warning about shadowing);
`return`, `break` and `continue`, with what to write in their place;
a chained comparison. Added as warnings: a `range` with no end asked
for whole, which only became possible this week; and the block check
widened from `map` to `filter` and `skip-while`. No script in the
tree trips any of them. Found and left, listed in the tools page
under "What it does not find": types that are not literals, literal
values that cannot be right (`chunk 0`), a missing field of a record
written out, unknown commands (any word may be a host's), unused
parameters, `$in` read twice, and effects reached through a function
passed as an argument or through a lazy answer the caller cuts short.
The first of those needs types the lint does not have; the rest are
small and were left for want of a case that hurt. Step 4, recursion,
done here (2026-12-09). A function whose last act is a call does not
wait for the answer: its frame and its memory go and the call is made
in its place, from a loop in the caller, so `count ($n - 1) ($acc +
1)` runs as long as it likes in the stack and the memory of one call.
The last act is the last statement of the body, through an `if`, the
arm a `match` takes, a block, and the last stage of a pipeline; the
call may be of any function. What it hands the next call is carried
in the caller's memory and squeezed as a loop's names are. A call
inside a `try`, under a `?`, used in a calculation, or in a function
that declares what it answers, waits as before. One that never ends
is bounded as a loop is. For calls that do wait, the measuring found
that the bound of 200 had never protected anything on moss: a level
cost 14 to 22 KB of the host's stack in a release build (the comment
said about one), a shell has 512 KB, and recursion some thirty deep
was a fault that ended the shell. Two things done: the evaluator's
hot path was cut into small functions, each case answering straight
back (8 to 11 KB a level now); and the bound a host with a small
stack sets is the stack itself (`Limits.stack_floor`, an address the
stack may not pass in a call, with 176 KB kept back below it for the
commands a function may run there), which the shell and `mshrun` set.
The shell drill recurses without end and is refused in words, then
counts to 50,000 by tail calls. Found on the way and fixed: a piece
of a stack that changed hands (step 2's move for large values) ended
as a spare of the stack it went to and was never the other's again,
so a loop or a recursion carrying a large list took new memory every
turn: 600 MB for a 4,000-item list built by tail calls, 3 MB now that
each stack can take the other's spares. Open: calls that wait nest
41 deep on moss as measured (42 on x86_64), which is the stack
(512 KB, less what is kept back) over what a level costs; deeper needs either more stack for the interpreter hosts
(every page is charged to the program's budget at spawn, so that is
a decision about budgets) or an evaluator that keeps its own stack,
which belongs with step 6 (the user, 2026-12-09: leave it as it
stands until then). Step 5, cheap appending, done here. `$xs + [$x]`
copied the list, so building one an item at a time cost its length
squared: 775 ms for 6,000 items in a function, 480 ms for 5,000 at a
prompt. A value does not change, but one can be longer than another
and begin in the same place: a list or a string made by `+` is given
room after it, and adding to the longest one there is of a buffer
writes into the room and answers the longer value. What had to be
right is where the buffer is. In a turn's or a call's own memory it
would be copied out whole every turn, so the three places an added-to
value is kept by whoever is waiting say so, and it is made there: a
name a loop binds to itself plus something (`let xs = $xs + …`), what
a function hands to its last call (`f … ($acc + …)`), and what
`reduce` carries when its block ends by adding to it (the call then
runs in the item's own memory, one step from where the answer is
kept). At the top level a name is a box, and `let x = $x + …` adds
into the box, or into a new one with room when that runs out. A
buffer copied out or squeezed keeps its room. Measured: 6,000 items
in a function 2 ms, 5,000 at a prompt under one; 60,000 by each of
the routes in a debug-built test. Memory is what it was. Open: only
those shapes are cheap (adding at the front, a second name, a helper
that adds, and `"${s}more"` still copy). What a list costs in memory
was then looked at (the user: fix it now): a list of 3,000 short
strings built in a function held 1.1 MB of the line in twenty-one
pieces, for 150 KB of items, because a piece of a stack that was done
with was kept as it was and used again only by something no larger;
every size a growing list had been stayed behind. The two stacks now
share one store of the line's memory that joins free pieces lying
side by side and cuts a request from the result (`Lumps`), taking
from the line 64 KB at a time so that what comes back has neighbours.
And a list being gathered (`settle`) grows in a buffer of that store,
which takes each earlier size back, and is copied once to where it is
wanted. On a fixed buffer, as moss has: 3,000 items built in a
function 546 KB (was 1.1 MB and more), 6,000 in 1.2 MB, a 3,000-item
`map` bound to a name 372 KB (was 564). A test builds 4,000-item
lists four ways inside one megabyte. Open: that is still three to
four times what the list holds, which is what copying costs (the old
buffer, the new one, and the copy a squeeze makes on the other stack
are all there at once); less needs a buffer that grows where it is.
A statement that does next to nothing now takes 128 KB of the line,
two slabs, where it took 32. Found by this round's gate, and not
msh's: the aarch64 `browser` drill had been failing about one run in
four since the bit-operators commit, which a bisect named and which
had nothing to do with it. Timed, the script's `update` and `view`
take a millisecond in every run; what differs is that in one run in
four every frame is drawn four times slower (120 ms for 30), for the
whole run. A frame is mostly round trips to the font service, one for
each piece of text, and in a slow run's dump the browser and the font
service were on different cores. A slow run takes seventy-five
seconds where a fast one takes thirty-nine; the drill had a minute,
and the slow runs had been finishing just inside it until the drill
grew by a few seconds. Its deadline was 150 s for a day. Settled the
same day (the user: work on it next): it was the scheduler. A woken
thread went to the next core in rotation, so a call to a service and
its reply each usually crossed cores, and the one counter the
rotation ran on decided for a whole run whether a program's did. A
thread woken by one handing over to it (a call, a reply) now stays on
that core; any other goes to its last core if idle, else an idle one;
and at the tick a core with a thread waiting behind a running one
asks an idle core to take it (DESIGN: where a woken thread goes).
`browser` takes 8 s in every run (8 or 34 to 39 before), and the
drill has its minute back. Found beside it: the
x86_64 `cpu` drill's one failure in ten, long put down to load, was a
core that was not yet its owner's when the spawn answered (a thread
already there stayed until an owner's thread pushed it out); a
reservation now clears the core and the spawn waits for it. Open:
the gain on hardware is not measured, and should be smaller (what
emulation made slow was waking a sleeping core); threads migrate
less, so less of the gate exercises migration. The two-machine
drills, looked at next (2026-12-09): `webfab` and `webexit` took 4 to
15 s and failed about one run in ten with "the login form never
rendered" and a core stalled with interrupts masked. The stall's
report could only name the thread a stopped core was running, so the
spinlocks were made to say more: a lock holds the number of the core
that has it, each core notes the lock it waits for and the one it
took last and from where, and the report prints the chain. It read:
a core waiting for the shared buffers' lock, held by a core (making
the login form's 4 MB buffer) waiting for the frame allocator's,
held by the GPU driver's core in one search for 64 frames in a row,
still running after three seconds and 13,000 steps in. So no
deadlock, and a crawl: under emulation a core that runs with
interrupts masked while one is pending is slowed enormously (the
guess is the emulator's own lock, taken at every block of code in
that state; not shown), and the cores spinning behind it are in the
same state and make it worse. What sets it off is ours: a section
longer than a tick with interrupts masked and others waiting. Both
in the chain are shortened. A shared buffer's lock is held to take
the object and no longer; its frames (up to nine megabytes) are
taken, zeroed and given back with the lock let go. A search for
frames in a row begins at the first frame that is memory, not at
frame 0, and goes a byte of the map at a time over stretches all
free or all taken. No stall in 170 runs, and the two drills take 4
to 6 s. Open: whether the crawl is what is said; other long sections
with interrupts masked are not looked for, and the report will name
the next one. And the gate itself (the user: these runs are costing
us): `zig build check` ran the host tests first, forty seconds,
whatever was asked, so a one-second drill took forty-five and the
gate ran them three times. A part of the gate (`-Donly`) leaves them
out; `-Dcopies=K` runs the selection K times at once, each copy in a
directory and with ports of its own, where a soak ran its repeats
one after another; `tools/gate.sh` runs the two architectures side
by side. The gate takes 195 s where it took 480, one drill 5 s where
it took 45, and 120 runs of a flaky drill six minutes where they
took forty. The first run of the gate that way failed, and of
something that had been there all along: the harness opened the
browser's Site panel by the clock (click, wait a second, click again
if the list was not there), and on a loaded host the second click
closed a panel that was only slow to draw, so "the page was not
hosted on node 2" one run in a hundred. It goes by what the program
logs now (`openSiteList`): ninety-six runs of ninety-six at six
copies. Open: more than four drills at once is not tried. Kept
from the hunt: the box pool began every search at its first chunk,
and now begins at the first free one. And the HTTP server
(2026-12-09, found in step 2 and asked for by the user): `http-serve`
is one host command that runs for as long as its script, and what it
made for each request with the interpreter's allocator (the request
record, the bytes read, the reply) stayed until the script ended, so
a server lived for as many requests as fit in a megabyte. A request
now has memory of its own, given back when it is answered, through a
pair any host command with a loop of its own can use (`Interp.round`,
`roundEnd`). The network drill sends a hundred requests of 16 KB
after its probes, 1.6 MB through a script that has 1 MB; with the
change taken out the server answers nine of them and dies. The
worker-pool `serve` makes nothing per connection and needed nothing.
Step 6, speed and depth, done here (2026-12-09). Profiled first, and
the time was not where it was looked for: more than half of a small
calculation was the copying of answers. Every function on the way to
a number handed it back by value, forty bytes with an error beside
them, and each copy read as one wide load what had just been written
as several narrow stores, which a processor waits for. Answers are
now written where they are wanted: the evaluator, the operators, a
call, a pipeline's items and the copying-out at a region's end all
take the address to write to, and a call's input goes by address too.
With it: a call site keeps which verb its name is, found once, where
`str` on each of a million items was found by name through fifty
comparisons a time; the small allocations a program makes all the
time (a call's arguments, a record's fields, a frame's lists) are no
longer written over with 0xaa first, which a build that checks does
to everything it hands out and which was a sixth of a call; two ints
are added, compared and divided without leaving the function that
read them. Measured as moss builds it, before and after: `fib 24`
50 ms to 11; a counting `while` of 90,000 turns 23 to 7; a million
items through `map | filter | reduce` 493 to 132, through `reduce`
alone 199 to 56; 200,000 records made and filtered 115 to 42; 200,000
numbers made strings and joined 85 to 36; a sort and `uniq` of
100,000 38 to 21. Memory is what it was. And depth: a call that waits
cost 8 to 11 KB of stack and costs 1 to 4 (the copies were most of
it, and the verbs' one function, which held 13 KB for all fifty verbs
at once, is nine), and when the stack a program was started with
runs low the next call is made on a piece of stack the host gives
and takes back (`Host.stack`; the pieces double, 256 KB to 2 MB, and
`Limits.stack_room` bounds them). The shell and `mshrun` give pieces
that are shared buffers of their own, made as calls deepen and
dropped as they return: 8 MB for a shell, 4 for a script. A frame was
630 bytes of the line and is 350, which is the other thing a waiting
call holds. Measured on moss: a function that calls itself and waits
went 41 deep (42 on x86_64) and goes 5,837 (4,412) at a prompt; the
shell drill sums to 3,000 by waiting calls, walks a tree through
`map`, and is refused in words when it never stops. Open: a value is
still 40 bytes (24 would need a record and a table held by address,
some ninety places; it would save memory and little time, by a
measurement made for this). The pieces are charged to the machine's
account for shared buffers and not to the program's own budget, since
a buffer is the only memory a program can ask for after it starts;
they are bounded and given back, but a budget does not see them. A
host command's own dispatch (the shell's commands are found by name,
one comparison after another) is as it was. Records are copied out of
each region they pass through, which is now the largest part of a
pipeline of them. Calls deeper than a line's memory holds names for
(about 6,000 at a prompt) need the line, not the stack.
Open: the
verbs that need every item (`sort`, `group-by`, `uniq`, `last`) hold
every item; lint does not yet warn of a `map` with an effect feeding a
stage that stops early.

**Documentation: one source, read in three places (2026-12-08, asked for
by the user: "a GitHub page with the documentation, but also the same
underlying docs as help within the OS itself").** `docs/*.md` is the
source and stays the only copy. `lib/markdown.zig` reads the part of
Markdown those pages use into HTML and into plain text, host-tested,
with a test that renders every page both ways. From it: the site
(`zig build docs`, `tools/docsite.zig`, into `zig-out/site`; the
Documentation workflow publishes it to GitHub Pages), and `help` at a
shell, which lists the pages and shows one as text (`help ipc`). The
pages ship in the boot archive and are reached through a view of their
own (`boot/docs`, read-only, the `docs` give; a session manager forwards
it to its sessions), so a system's help is its own build's and a shell
holds no more of the archive than the pages. Written here and not taken
from a generator so that the site and the system cannot render a page
differently, and so the build takes on no toolchain.
Found by the `login` row the day it was written: a filesystem view has
one holder's buffer, and the documentation's view was handed to every
session as it stood, so the second user to sign in took the first's
`help` away. A session manager now derives a view for each session and
a session's init one for each unit, for the documentation and for the
assets tier, which had been forwarded the same way since the browser
and would have failed the same way with two browsers open.
Open: the site is not published until the repository's Pages source is
set to GitHub Actions and the work is pushed; a Help window on the
desktop (the web engine can show the HTML; today help is text in a
terminal); search; a pager (a page scrolls past); diagrams inside the
system are their source. The pages were all for someone changing
moss; four for someone using it were written the same day (`start`,
`desktop`, `update`, `wifi`), each claim checked against the code or
the scripts it describes, and the index and the site's list are in
two groups. Still unwritten for a user: Settings page by page, Files
and the Editor, accounts after the first, and what to do when a start
goes wrong. The `shell` row
asks the system shell for help and the `login` row a user's session;
the desktop's Terminal is given the same view and no row asks there.

**The next application (2026-09-18): a web browser.** Written up under
Arcs below ("A web browser"). It is the largest arc in this file — about
the size of everything built so far — and it is staged so that each
stage is useful on its own (a `fetch` that follows redirects, an HTML
parser for the shell, a page domain, a window) long before scripts run.

**An SMP guest can start a thread on a null stack (2026-09-18) — ✅
fixed by reading (2026-10-09).** The symptom: a four-vCPU moss guest
under a busy host, fabsvc's first workers faulting at the trampoline's
first instruction with SP_EL0 = 0, the guest kernel panicking, the node
never joining; one vCPU never failed, and every perturbation of the
switch path hid it. The cause was not the scheduler or the SGI wake
but the thread *start record* (`domain.createThread` /
`extraThreadEntry`): the new thread freed its record by zeroing the
whole struct — several stores — and on weakly ordered hardware the
`used = false` store could reach the creator, still in its
worker-spawning loop on another core, before the `sp = 0` store; the
creator claimed the slot, wrote the next worker's values, and the
straggling zero landed on that worker's `sp`. Four vCPUs let a new
thread start while its creator still loops; one never does; a log or
a compare on the switch path adds the ordering that hides it. The
record is released with one release store after the loads now and
claimed with an atomic exchange (which also stops two creator threads
taking one slot, a latent bug of its own). The recipe did not
reproduce on the day of the fix (6/6 clean before it, 10/10 after,
four vCPUs); the fix stands on the reading. `vmnode` runs the guest
on four vCPUs again.

**Nodes, what is left.** A session on the fabric acts with the
machine's fabric identity — a remote stage runs as whatever the peer's
fabric spawns, not as the user — so per-user identity on the fabric is
open; remote files in Nodes (Files' Network sidebar has them);
starting more than one guest (the second NIC is the one guest's).

**Menu extensions.** ✅ Landed 2026-10-08 (DESIGN, "Menus beyond the
profiles"): an application's own menus as the `custom` profile over
application keys the compositor still validates, nested one level,
popups that scroll past the room; shortcut hints (real for the
registry's chords), nesting three deep and menus carried by the view
(labels and enabled items that follow the state) the same day. Done.

**Network settings (2026-09-17, in progress).** A Network tab in
Settings — every NIC, DHCP or static addresses, gateway, resolvers —
over a stack that can be configured at all. Stages, one commit each:
(1) ✅ interfaces: the service drives every NIC as an interface with
its own addresses and neighbour cache, routes by prefix, answers
`iface_status` and takes `iface_configure` over a control endpoint;
`net-ifaces` / `net-configure`; the `netconf` drill. (2) ✅ a DHCPv4
client per interface — discover, offer, request, ack, renewal,
rebinding, expiry, the lease's router and resolvers; DHCP the default
for every interface (QEMU's user network serves it and hands out
10.0.2.15 first, so nothing existing moved). (3) ✅ persistence:
`conf/app/net.msh` written by Settings through the admin-gated
`sysconf-write`, read by the service at boot over an optional `conf`
view, pushed live through configure; the netconf drill's second run
reads it back. (4) ✅ the Settings tab — Personal, Displays, Network
across the top, the Displays button folded in — the interface list, a
DHCP/Static switch, the fields, Apply; read-only for a non-administrator
(the control endpoint reaches only an administrator's session). (5) ✅
guishell applies a static address as alice, guishellro checks bob has
no Apply. Out of scope, said so: IPv6 autoconfiguration (router
advertisements), link state (virtio-net has none), routing metrics, a
Revert button (the fields reseed on reselecting the interface).

**Activity follow-ons (2026-09-17).** All landed: the session's units
with per-unit CPU history, the machine's totals, an administrator's
System tab, Quit before Force Quit, tables that fill a maximized window.
What a later pass might add: a per-domain kill for the System tab (a
session's own init could offer `stop` by domain id for the domains it
supervises), and memory history per unit beside the CPU one.

**Follow-ons from the review pass (2026-10-09).** Four read-only audits
(the GUI toolkit split, the menu wire, the kernel's cross-core records,
the drills) landed as four commits; what they found and this pass did
not fix, each verified by reading:

- **Kernel.** ✅ `vm.destroy` vs a thread still inside `vm_run`: fixed
  2026-10-08 (a run counter the destroy waits on, `destroying` read at
  every entry, the pin released by the scheduler when the thread is
  freed in place; the exit code is the first exit's). The guest timer fields
  (`cntv_ctl`, `host_masked`, `masked_cval`, `timer_pending`) are
  read-modify-written by the timekeeper's tick, the VMM's core before
  `running` is raised, and the core that last ran the guest, with no
  lock — a lost update masks the guest timer for good; a small
  per-vCPU lock or raising `running` first. `cpu.last_vcpu` outlives
  the VM. A notification collected by the timer tick or IRQ delivery
  can be freed and its slot reused before it is signalled (a
  generation would catch it); `Channel.server` compares a raw domain
  pointer. `finishSwitch` reaps under the run-queue lock, taking
  pmem's and the thread table's locks below it — safe, undocumented.
  `cpus` relies on an `undefined` global being zero; the VM `stat_*`
  counters race; `create`'s error path leaks the vCPU notifications
  it made before the one that failed; `ram_ipa` and `max_vcpus` are
  defined in three places.
- **Drills.** The QMP booleans that still `return false` without a
  message (some seventy sites across the GUI drivers); dock pills are
  addressed by index (log the title with the pill); the desktop drill's
  titlebar grab points assume 1280×1024 at scale 1; the display
  drill's logout works only because the last pass restores the boot
  mode.
- **Scripts.** `explorer.msh` keeps two copies of its row logic; the
  explorer's `files: sent to editor` line and Settings' `settings: theme`
  line are logged and checked by no drill.
- **GUI.** The bar's title cells, its popup scroll strips and the
  dock's running dot are the last chrome pixels painted outside the
  toolkit; `Focus` carries five `is_*` booleans where a tagged kind
  would do; the frame's boot-size literals (1280×1024) remain as
  defaults.

**Follow-ons from the project assessment (2026-09-12)**

- **Document workflow follow-through.** The native editor and capability-scoped
  Open/Save picker, Files handoff, and shared document tabs have landed. Extend
  Files with rename and sharing; add syntax highlighting, external-edit conflict
  detection, and session restoration (how medit does each: "medit, the rest"
  below). Retain selection-scoped document authority
  and verify document persistence across a complete session restart.
- **Capacity and long-session reliability.** Extend the GUI resource-capacity
  work below to other small global pools (kernel objects, filesystem views,
  sockets), using growing storage governed by domain quotas and explicit
  exhaustion errors. Exercise sustained open/close/resize cycles, service
  crashes, and remote disconnects; verify recovery and resource reclamation.
- **Application installation, updates, and recovery.** Build on the existing
  image store and asset-update mechanisms: obtaining applications, making
  requested capabilities understandable, upgrading, rollback, and user-data
  backup/restore. Design interrupted-update and restore drills before claiming
  a complete lifecycle; preserve explicit grants and crash-only supervision.
- **A useful distributed desktop workflow.** Build on remote browsing with one
  end-to-end two-machine workflow for delegation, revocation, and remote work.
  Make placement and connection failures legible; verify that either machine
  disappearing gives an understandable failure and recovery path, without a
  silently divergent home or transparent single-system-image assumptions.
- **Hardware reach and independent validation.** Restore the x86 runtime gate
  described under emulator compatibility below, then pursue the existing real
  hardware arc. Extend the display-service interface with validated monitor
  timings/EDID, hotplug, and multiple outputs as hardware support arrives.
  Keep per-device DMA isolation intact and validate on actual hardware rather
  than treating an emulator pass as equivalent evidence.

**Arcs**

- **A local forwarder that stays silent still loses its lookups to the
  next resolver (2026-12-15; the owner's to decide).** `user/net/resolver.zig`
  gives a resolver on this machine (dotd) doubling waits, 3.75 s in
  all, where it had one second and lost lookups under load (the `dot`
  drill at eight drills at once) to the next resolver in the list, in
  the clear. Past that it still moves on. Whether a machine set up for
  DNS over TLS may ever ask a plain resolver is policy: a unit or
  setting saying "this forwarder only", refusing rather than falling
  through, is not built.
- **The world's scripts (asked 2026-12-15: "an accessible operating
  system"; arc started 2026-12-15; DESIGN, "World scripts", "Shaping",
  "Bidirectional text").** The user's list of Wikipedia languages, by
  what each script needs. ✅ Stage 1 (every script that needs no
  shaping), ✅ the shaper as a library (`lib/shape.zig`, 3633/3653
  runs exact against hb-shape) and ✅ the shaper joined (2026-12-15):
  every left-to-right script with a bundled face is drawn shaped in
  the web engine and the toolkit — Devanagari (Hindi, Marathi, Nepali,
  Sanskrit), Bengali/Assamese, Gurmukhi, Gujarati, Odia, Tamil, Telugu,
  Kannada, Malayalam, Sinhala, Meetei Mayek, Khmer, Myanmar (Burmese,
  Shan), Thai and Lao with their marks placed, Latin/Greek/Cyrillic
  combining marks by the faces' anchors — with clusters for the caret,
  selection, find, truncation and line breaks. Left, in order:
  ✅ Right to left (2026-12-15): Hebrew, Yiddish, Arabic, Persian,
  Urdu, Pashto, Sindhi, Kurdish, Uyghur and the rest of the user's
  Arabic-script languages, in the web engine and the toolkit, with
  editing. ✅ The last five scripts and Nastaliq (2026-12-16): Tibetan,
  Dzongkha, Syriac, Thaana, Syloti Nagri, N'Ko in their faces; Urdu,
  Shahmukhi, Saraiki, Kashmiri in Nastaliq by `lang` (web pages). Left:
  1. **Mirroring the UI for right-to-left locales** (Open, above: what
     it would take). Strings read correctly; widgets stay where they are.
  2. ✅ **The Terminal's cells (2026-12-16)**: clusters with a width
     from one table (`lib/grapheme.zig`), shared with `lineedit.zig`
     and `medit`; shaped runs across cells; right to left in logical
     order (decided: DESIGN, "The Terminal's text"). Left there:
     right-to-left display in a grid (per-row reordering for display,
     the BiDi-in-terminals proposal's modes, and a cursor that follows
     it), a colour emoji face (an emoji is the fallback face's box in
     two cells, here and everywhere), ligatures in the mono face (off:
     a grid draws a cell's cluster alone), bracketed paste (the
     Terminal has none), the mode-2027 handshake (a program cannot ask
     whether the Terminal segments by cluster; it always does), and a
     shaped run drawn smaller than its natural width when its script's
     letters are wider than the mono cell.
  3. **Input methods and keyboard layouts** (a separate arc; decided
     2026-12-17, the locked decision "The keyboard"). Stage 1 landed
     2026-12-17 (DESIGN, "The keyboard: a seat service, layouts as
     data"): keysvc, raw driver events, the key event word, 36 layouts
     from the X keyboard data, Compose and dead keys, Control-Alt-Space
     and the top bar's indicator, the session push and revert, the
     secure strip's layout, sticky/slow/bounce keys and repeat settings;
     a field takes a code point; Settings' Keyboard tab (the session's
     layouts and order, repeat, Compose key, the filters; written to the
     home and applied at once); keysvc restarted by its budget and the
     compositor reading the new instance (`again`), with the top bar's
     notices when the keyboard stops and comes back; a web page's key
     events from the word (keydown and its repeats, keypress for a
     character, keyup on the release, `beforeinput` and `input` as
     InputEvents, `code`, `location`, `getModifierState`); no Compose
     key on a trusted surface; drills typing German into a toolkit
     field and a page's, signing in on a German system, and Alt-Tab's
     recency with three windows. Open from
     stage 1: in pages, `beforeinput`/`input` for an edit that is not a
     typed character (Backspace, Delete, a paste: a plain `input` as
     before), and a keyup's `key` that is its keydown's (Chrome names
     the release's own); the session's keyboard settings after keysvc came
     back (keysvc is restarted by its budget and the compositor takes
     the new instance, and the top bar posts the stop and the return,
     but a session's `keyboard_control` named the instance that died:
     the seat types the system's layouts until the next sign-in, and
     the bar's menu is gone till then; a control end given again, and
     handed on by the session manager, would bring them back); a drill
     where keysvc faults rather than is stopped; the database reloaded live
     from the assets view (it comes from the archive, so a new one
     arrives with a system update); the Pi's
     USB path on hardware (LEDs, the LANG keys in boot protocol, repeat
     timing: the board log lines are in DESIGN). **Stage 2**:
     composition as a library in the field's domain (Korean Hangul from
     jamo, Japanese kana-kanji with a dictionary, Chinese pinyin), the
     word's input-method id (6 bits, 0 today) naming which; the
     Hangul/Hanja and Henkan/Muhenkan keys (they arrive today as their
     Linux codes, 122/123 and 92/94, and do nothing); `isComposing` and
     the composition events on the web; Korean and Japanese layouts
     (left out of the database for want of it). **Stage 3**: a
     candidate window drawn by the field's own domain, per-window
     layout memory if ever wanted (decided against for now: the layout
     is the session's), on-screen keyboard. Pasting already works, and
     a pasted Hebrew or Arabic line edits correctly.
  4. Residuals: dictionary line breaking for Thai, Lao, Khmer, Myanmar
     (today any cluster boundary: UAX #14 class SA without a
     dictionary; Chrome breaks at words); Latin kerning and ligatures
     (off by decision: DESIGN, "World scripts", Latin; the measured
     cost and the Chrome difference are there); Devanagari words in
     Chrome are 2-7 px wider a line (its spaces come from the script's
     face; ours are the requested face's); `line-height: normal` is
     1.2 em here and the font's own metrics in Chrome (1.4 px a line
     on every line, not a scripts matter); a password field's dots are
     one per byte; vertical text; Hangul conjoining jamo; Nastaliq in
     the toolkit (web pages have it by `lang` since 2026-12-16; Open
     on every line, not a scripts matter); vertical text; Hangul conjoining jamo; Nastaliq by
     `lang` (Noto Nastaliq Urdu not bundled: decided 2026-12-15, Open
     above); a toolkit paragraph's wrapped lines each their own bidi
     paragraph; the rtl block-level gaps (Open above); a space between
     script-face words measured in the asked-for face (Open above); the
     USE long tail (Balinese, Javanese, Tai Tham…: boxes,
     `script.shaped`; the USE model itself follows the specification
     since 2026-12-16) and colour emoji; one machine-wide copy of each
     face (fontsvc's), which wants a read-only mapping right on shared
     memory; fontsvc's atlas never evicts (1024²); the shaper's own
     residuals (vowel-letter constraint circles, fallback mark
     positioning and `kern` for fonts without GPOS, feature variations,
     hb-shape corpora for the USE long tail beyond Tibetan and Syloti
     Nagri).

- **An app switcher (asked 2026-12-15, "at some point"; not designed).**
  Today Alt-Tab is the compositor's and walks windows most recently
  used first (2026-12-17), each step shown at once, with nothing else
  on screen. Wanted: a visible switcher (the running applications, icon
  and name, the choice moving while the modifier is held, the switch on
  its release). What it needed first is there: the seat tells the
  compositor when a modifier is let go, and the walk (`walkStep`,
  `commitWalk` in user/gpusvc.zig) is the mechanism a drawn switcher
  sits on: it would draw `walk[]` and stop raising each step. To decide with the user when it is taken
  up: by application or by window, which chord (Alt-Tab, Cmd-Tab), who
  draws it (the compositor's top layer, or resident chrome like the
  dock given the window list), and whether the dock's list and its
  order are the same thing.
- **Browser settings (asked 2026-12-15).** ~~None yet; when they
  exist, the HTTPS mode is a setting there~~ — built 2026-12-17
  (DESIGN, "The address bar, search and the browser's Settings"): a
  pane of the window (File > Settings…), the HTTPS mode one of its
  settings (`https-mode`: the user's, else the administrator's
  `https:`, else `upgrade`), and ~~with one tab the page's title is
  shown nowhere~~ (it is on the line under the page). Left: the user
  agent override (asked the same day: an override of
  `lib/web/agent.zig`'s one string, for requests and
  `navigator.userAgent` both). Settings' About shows the string
  (`web-agent`), but the override is not a small change: the broker
  could send another `User-Agent` alone, and `navigator.userAgent` is
  the page engine's (`lib/web/script.zig`), which would need the page
  protocol to carry it to the page domain; one without the other would
  tell a site two things. Appearance has no section: nothing about a
  page's look is the browser's to set yet beyond zoom, which is per
  window. HTTPS first's own residuals:
  subresources (pictures, scripts, sheets, `fetch`/XHR) are not
  upgraded; through an exit node only a navigation's first hop is tried
  (the exit follows redirects with its own broker); the remembered
  fallbacks are the window's (a new window tries again); and the drill
  proves the TLS-failure fallback, not a refused connect or a black
  hole (the 3 s bound is read, not drilled).

- **Scrolling a page: what is left after 2026-12-15's two passes**
  (DESIGN, "Scrolling a page with a fixed or sticky box" and "Scrolling,
  round two"). Three full-viewport copies a step remain (the page's
  kept rows, the window's blit, the compositor's) and are now most of a
  step's cost on the host: a compositor that could scroll a surface's
  rect in place would make them one. A skewed or matrix-transformed
  pinned box, or a viewport-attached background, still paints whole (a
  turned or scaled one is bounded by its ink since 2026-12-17; DESIGN,
  "A heavy page's scroll and its forced layouts"); ~~fixed boxes that
  overlap one another keep nothing~~ (2026-12-18: a keep is cut around
  what may not be kept, and a step's rows that stay are moved however
  much else it paints: DESIGN, "Style and layout that cost what
  changed"); Reddit's pinned columns are translucent over what passes
  under them, so its step still paints ~90% of the view at 500 px and
  half at 90 px — a compositor that scrolls a layer is the way past that
  (below); a pinned box
  inside a positioned, clipping, floated or translucent box, or under a
  focus ring or a highlight, is repainted rather than kept; a kept pin
  still repaints its 4 px edge each step. ~~A hover that does matter
  still restyles and lays out everything~~ (2026-12-18: it restyles the
  elements whose state changed and what their rules reach, and keeps the
  layout when only paint changed). A scroll
  container's wheel still paints the page whole. Seen while testing
  the inks, not changed: `layout.clipAncestor` clips an absolutely
  positioned box by an overflow box between it and its containing
  block and not by one above that block, which reads as the reverse of
  CSS 2.1 §11.1.1 (the inks follow the painter either way).
  Smooth scrolling waits for the Pi's numbers: its next `webpage:
  scrolled` / `that scroll` lines on Wikipedia's main page (a step's
  time, boxes entered, px kept, whole paints by size, events to the
  app) say whether a step holds 60 fps.

- **What ended the board's portal page (2026-12-15; DESIGN, "A giant
  chevron on hover").** The giant chevron is fixed; the end is not
  explained: the host never saw the page die, the log ends after two
  compositor presses the app did not answer. The next board log says
  which of a hung page (now stopped after 30 s and named), a hung
  window or a stopped system it was. A domain the kernel kills still
  gives the window no reason but "without a word": a supervisor's
  fault message for page domains would carry it.

- **A page's frames and clicks: what is left after the portal's
  language list (2026-12-15; DESIGN, "The portal's language list").**
  A transition frame keeps the cascade and paints only what changed, but
  still lays the whole document out (on the portal's 9,600 px page,
  1.8-4 ms on the host, the most of a frame now): laying out only the
  subtree whose size changed and moving what follows is the next step.
  A change a script makes (a class) is painted by damage since
  2026-12-17 (the page records whether a change paints where no box
  says, `script.Page.taken_unseen`), and ~~still restyles and lays out
  the whole document~~ restyles only what it can reach since 2026-12-18
  (and, since the incremental layout of 2026-12-18, lays out only what
  a change moves, copying the rest). ~~A page's fetches are one
  connection at a time through one serving thread: a page with several
  scripts waits for each in turn (the portal's two came after its
  579 ms document on the board).~~ (2026-12-18: six at a time beside
  the page, DESIGN "Requests that do not block the page".) A first touch of an origin's storage
  still reads its file under the host's lock, and a download's open
  holds the broker's lock for its handshake (a page's fetch waits behind
  it, holding the host's). The window's blit copies a page's pixels
  under the host's lock. Not measured on the board yet: the new lines
  (`webpage: script …`, `webpage: click on …`, `webpage: animation ran
  …`, the scroll's commits and relayouts, `gui: action … waited for the
  pages …, commit …`) say which of these is the board's next cost.

- **Reddit's front page after the sheet cache (2026-12-17; DESIGN, "A
  heavy page's scroll and its forced layouts").** A forced layout no
  longer re-reads its sheets (27.5 ms of 62 on the host), ~~but its
  cascade (~22 ms) and layout (~24 ms) are still the whole document's~~
  (2026-12-18: the cascade is what the changes reach, the layout is
  kept when nothing moves, and when a box moves the subtrees that did
  not are copied from the layout before — the next entry). Not seen on the host, for the board's next
  log to say: what the "3 relayouts between steps" were (`webpage: that
  scroll's first relayout: …` — pictures arriving and the `:hover`
  restyle are the candidates; both now paint by damage but still lay
  out whole), and the scroll steps' cost with Reddit's pictures drawn
  (the host may not fetch them). ~~The load's script time outside forced
  layouts (1.9 s and 0.9 s on the board) was not profiled~~ (2026-12-18:
  the engine profiles itself — the next entry, and DESIGN, "The
  engine's profiler, its benchmarks, and the round they paid for").
- **Script speed after the profiler (2026-12-18; DESIGN, "The engine's
  profiler, its benchmarks, and the round they paid for").** The heavy
  load's script time on the host, by the profiler's exact categories
  after this round, ranked by what it pays (shares of the sampled time):
  1. ~~*Parsing* — the script compiles (10%) and the lazy
     compiles' second parse (18%, its parse 9%): about 25 MB/s on the host for
     a parse that builds a tree it mostly drops.~~ (2026-12-18: the native
     profiler, the front end's table, and a round that halved it — the
     compile 28.5 -> 50 MB/s on the 1.6 MB bundle, the heavy load's
     compiles and lazy compiles 296 -> 167 ms; DESIGN, "The front end at
     tens of megabytes a second"; what is left is the next entry.)
  2. *Interpreting* (25%), spread over the bundles' functions;
     no single function is over 3%. Superinstructions for the commonest
     pairs, and a call sequence that copies fewer words, are the
     interpreter's levers.
  3. *The collector's mark* (6%, 14 collections of ~6 ms with 17 MB
     live). The generational nursery the heap was designed for is the
     lever; the trigger is right now (cells, not bookkeeping churn).
  4. *Property reads that still miss*: reads of dictionary receivers
     (132,000: big objects, the window) and of absent properties
     (69,000). A dictionary receiver can be cached on `dict_epoch` as the
     global is; an absent read needs a negative entry valid on
     `proto_epoch`.
  5. *Forced layouts from getters* (`getBoundingClientRect`, computed
     style reads): style and layout's, not the engine's.
  The board's log now says this per script (`profile: …` lines); read
  them before choosing. Residual risk noted: the read caches hold
  untraced shape and holder pointers; shared shapes are immortal
  (`root_shapes` keeps every transition tree) so a receiver shape never
  dies under a cache, but that immortality is itself a leak the nursery
  round should revisit (with weak transition trees, caches must be
  cleared when a shape dies, as the megamorphic cache already is).
  *A baseline JIT*, recorded as an option only: the decision row
  "JavaScript" says no machine code in a page domain, ever, and a JIT
  tier only as a kernel capability off by default and never granted to
  a page. Nothing measured here asks for one: the largest share is
  parsing, which a JIT does not touch, and the interpreter's own time is
  a quarter of the load.
- **The script front end after its round (2026-12-18; DESIGN, "The
  front end at tens of megabytes a second").** On the host the 1.6 MB
  bundle lexes at 231 MB/s, parses whole at 84, compiles at 50; every
  function's lazy compile runs at 20 MB/s of its own bytes. Ranked by
  what the heavy load pays (host: compiles 58 ms, lazy compiles 110):
  1. *Inner functions parsed again.* A lazily compiled function's parse
     covers 1.48 bytes per byte of its own (React's bundle 1.8): every
     inner function is pre-parsed — tree, summary, drop — once per
     enclosing compile. The top-level pre-parse already made each
     summary; a per-source table of them (start, end, flags, free names
     as source offsets: about 40 bytes a function, kept as long as the
     source) would let a lazy compile skip an inner body by its end. The
     question is the kept memory (the 1.6 MB bundle has 5,112 such
     functions: ~200 KB beside its 1.2 MB of code), so measure it
     against the page's bookkeeping budget before building it.
  2. *Lazy emit*: 4 us a function, 40 ms of the load; profile it.
  3. *The summaries*: a scope analysis per dropped body, now in the
     arena; a summary made by the parser from its own declaration
     tracking would skip the walk.
  4. *The parser's lists*: their growth still goes through
     `Allocator.alloc` and fills in a safe build; a list stack (build on
     one growable buffer, copy each finished list out once) would take
     the fills and the arena's growth garbage both.
  5. *Sharing one code between realms.* The code cache copies a
     script's code per hit because its read caches, global sites and
     template objects are filled per realm (and template objects per
     evaluation); moving those into per-realm tables would let realms
     share the bytecode itself, saving the copy's memory (one compile's
     worth per frame that loads a bundle).
  6. *For the layout and style code, not the engine*: `std.sort`'s
     block sort declares its 512-element cache `undefined`, which a
     safe build fills with 0xAA on every call — 5% of the heavy load
     under `layoutFlexContents`; memset was 23% of the load's native
     samples, most of it style and layout's ~~(`style.push`,
     `selectors.hasClass`)~~ (2026-12-19: those, the long sorts, the
     layout's scratch, the box and fragment chunks and the CSS token
     list no longer fill: DESIGN, "The page's own paint, named and
     cut"). `WEBSHOT_NATIVE_PROFILE=1` with
     `tools/nativeprof.py --callers memset` names them.
  *A question for the user: a code cache beyond one page domain.* The
  cache is the VM's: a page domain's realms (the page, its frames)
  share it, and it dies with the VM. A cache shared between page
  domains, or kept on disk across sessions, would save the 861 KB
  bundle's compile on every site that embeds it — but it is a larger
  design: which domain owns it (a service every page host talks to,
  holding compiled code it hands to pages?); what a compromised page
  could plant in it for another origin (bytecode is not validated when
  loaded: a cache entry is trusted code for whoever reads it, so the
  key must be the text and the reader must not trust the writer, or the
  cache must be per origin); whether serialized bytecode becomes a
  format with a version; and what a page learns from a hit's timing
  (a cross-origin cache is a known side channel: the browsers partition
  theirs by top-level site). Not built; the per-VM cache is.
- **Style and layout that cost what changed: what is left (2026-12-18;
  DESIGN of that name).** Ranked by what the board pays.
  1. ~~*The incremental layout*~~ (built 2026-12-18: DESIGN, "Layout
     that costs what moved"; the heavy fixture's leaf padding lays out 22
     of 4,991 boxes, Reddit's load 14,845 of 22,712 and 84 ms of layout
     where it was 243). What remains, ranked by what the two workloads
     pay:
     a. *Building the box tree and copying are O(n)*: about 1 ms each for
        5,000 boxes on the host (the fixture's cases are 4-5 ms where
        they were 18-26), the build the larger on Reddit. Next: a
        subtree whose elements, styles and content are as before
        reuses its boxes wholesale (a contiguous run of the list, ids
        shifted) instead of being built and matched, and a copy whose
        origin did not move costs nothing past the boxes.
     b. *A whole restyle lays out whole* in the page domain (its old
        styles are gone with the stack; 2 of Reddit's 13): keeping the
        old base styles until the layout is made would let it match by
        value, as webshot's sweep shows it can.
     c. *Inputs that differ between a container's passes* (Reddit: 623
        subtrees as before laid out again because their width, height or
        stretch differed — mostly a flex item's children laid out at a
        width measured and then at the one it got): a row item's stretch
        re-layout and grid items' passes could be answered as a column's
        measuring pass is (`layoutFlexItemFor`).
     d. *Never copied*: the inside of a multicol container (moved line by
        line after), a block beside an outside float (its children are
        copied), table cells and inline-blocks themselves (the blocks in
        them are). Counted and named per layout (WEBSHOT_WHY, and the
        page's `the widest laid out again: …`).
     e. *For the board*: the page's `its forced layouts: … N of M boxes
        laid out (K subtrees copied…)`, and how often a page with little
        room lays out whole for want of a second layout's room
        (`-Dweb-check`'s `restyle check` line counts it).
  2. *Broad restyles on Reddit*: a shadow sheet that joins a tree whose
     host is near the root restyles that whole tree; a `:has()` anchor
     near the root restyles its subtree; a batch of more than 512
     changes is everything; insertions under a parent with a structural
     pseudo-class restyle every child (each is counted and named in
     `webpage: its forced layouts` and webshot's WEBSHOT_WHY). Finer:
     key a shadow sheet's rules by what they can match, carry
     `:nth-child` direction, raise the log's bound.
  3. ~~*A compositor that scrolls a layer*: the page hands over a surface
     taller than the view (or its pinned boxes as layers) and the
     compositor moves it~~ (2026-12-18, answered in the window, not the
     compositor: the page's buffer is a tile `over` rows taller each way
     and the window moves it at once, the page catching up when it can;
     DESIGN, "Scrolling that does not wait for the page"). What is left
     of it: pinned boxes as a layer of their own, so a translucent
     pinned column moves right while the page is behind (next entry).
  4. *What the board must confirm*: the `webpage: its forced layouts:
     … restyled N of M elements, K kept their layout` lines, `webpage:
     scrolled … moved N` (was "0 px kept"), and the browser drill's
     `-Dweb-check` run on hardware (it ran under QEMU: 40 compared, 0
     mismatched).
- **A page that answers while its scripts run (2026-12-18; DESIGN, "The
  page answers while its scripts run, and shows itself early").** The
  page's loop looks at its input between every two tasks, renders at a
  frame rate and paints its first frame before its fonts, pictures and
  deferred scripts. Left, ranked by what the board pays:
  1. *A single long task is still deaf*: a 4.4 s bundle runs 4.4 s.
     Scrolling no longer needs the page (the window moves its tile:
     DESIGN, "Scrolling that does not wait for the page"); clicks, hover
     and keys a listener takes wait for it, and after 5 s the leaf says
     the page is not answering. *Stop scripts*, half built
     (2026-12-19; DESIGN, "Script memory that comes back"): the page
     stops a task of its own after 10 s (`Vm.poll` reads the page's
     clock every 16,384 ticks; a termination no `catch` or `finally`
     runs for; its jobs dropped; a timer stopped three times cancelled)
     and goes on, where the host's watchdog killed it at 30 s. Left: the
     user's own *Stop* — the window raising a flag the page's poll reads
     without a new capability (a word of the pixel buffer the window
     owns) — and a limit shorter than 10 s once the page says it is
     busy. Until then the window says "close the tab".
  2. ~~*rAF is a timer*~~ (2026-12-18: the callbacks run first in the
     loop's rendering, before style, layout and paint, a frame's worth
     each; the host's `tick` still runs them with the timers when it
     wakes a page).
  3. *Parser-blocking scripts run on the whole parsed document*: one in
     the body blocks the paint of what is above it; a sheet in the body
     blocks the first paint (HTML blocks only those in the head). A
     streaming parse would paint the head's content first.
  4. *`load` fires after the pictures in view, before those near it*;
     HTML waits for every picture. Pictures near the view are fetched
     in order of the layout's boxes, in view first; nearer-first within
     each set is not ordered.
- **Asynchronous scrolling, what is left (2026-12-18; DESIGN, "Scrolling
  that does not wait for the page").** Ranked:
  1. ~~*Fixed boxes move with the tile while the page is behind*~~
     (2026-12-18: pinned layers, held still and composed by the window;
     DESIGN, "Pinned content holds still while the window scrolls ahead
     of the page"; 2026-12-19, box by box, opaque ones in place: DESIGN,
     "Pinned columns that fit, and sides that are there"). What is left
     of it: ~~translucent view-tall columns beside a header cost ~1.2M px
     of a 1.15M atlas at 1920x902, so one of them moves (said)~~
     (2026-12-20: the atlas is segments sized to what the pins need, up
     to two views; DESIGN, "Pinned layers kept by what they hold"); a pin
     painted under something, or one under an ancestor's effect, moves
     with the page; a sticky box inside a scroll container is content;
     a pin's part beyond the tile's sides is not held. Sides: under a
     heavy load (200 ms tasks every 250 ms) 1-12% of a fling's moved
     frames still show ground, where notches fold into a step longer
     than the 149-row side.
  2. *What the board will say*: `page t2: the window scrolled … the page
     caught up C ms later` and `webpage: that scroll's tile: … fills
     painted P px in U us` — the cost of keeping the sides on the Pi
     (each fill is up to two 273-row bands at 1920 wide, painted before a
     task starts) is to be read there; a page whose every task changes
     the document repaints its sides before each.
  3. ~~*Not counted for the non-passive rule*: `onwheel` handler
     attributes and properties~~ (2026-12-18: counted, attributes and
     properties, and the window's own key handlers); listeners are still
     counted as added, never as removed.
  4. *Scroll containers are the page's*: a wheel over one (Reddit's
     carousel, a code block) waits for the page; sixteen are listed.
  5. *The tile under the shared-buffer bound* (2026-12-18): one buffer
     is at most `shared.display.shm_buffer_pages` (2,250 pages), so a
     maximized 1920x902 leaf has 149 side rows each way and a
     1920x1200 one none (the window then waits for the page, as before
     the tile). Sides as buffers of their own would lift that.
  6. *A page on another node* (stage 12) has no tile: its rows ship as
     the viewport's, and the window waits for it as before.
  7. *Reduced motion*: no system setting yet; the smooth step should be
     its first reader.
- **A desktop that runs out of frames (2026-12-17).** The x86_64
  browser drill's machine (512 MB, 413 usable, 277 free after boot)
  ran out of physical frames with three slow downloads, two tabs and a
  Save dialog open: the compositor's surface was refused and the
  download reported "the Save dialog was cancelled", which it was not.
  The drill rows have 768 MB now. Owed: say "out of memory" when a
  dialog's surface is refused, and an account of where a browser
  desktop's 270 MB goes (the 82 MB boot image is kept whole in RAM).
- **Fonts held twice, and a drill that fails now and then
  (2026-12-17).** The assets tier is seeded from the boot archive onto
  the system disk, so the 24 MB of fonts (the system's, the world
  scripts', the named families) are in RAM as archive and on disk as
  files; the archive's copy is dead weight once the tier is seeded.
  Owed: the archive's assets given back after seeding, or read in place.
  And `noticefab` on x86_64 failed in two whole gates ("the follow list
  did not say node 2 shares nothing") and passed four times alone: a
  race in the drill or in the hub's first exchange, not yet found.
  And `guishellro` on aarch64 failed once in a whole gate
  (2026-12-18: "no Use button was logged", after the zone list was
  filtered to one row and that row clicked once) and passed three
  times alone: the drill's second click or the list's activation under
  load, not yet found.
  And `guishell+1x` on aarch64 failed once in a whole gate
  (2026-12-18: "a key of the calculator's did nothing", then the 240 s
  hang) and passed twice alone: a click the drill sends before the
  calculator's window takes it, most likely; not yet found.
  And `gfx` on x86_64 failed once in a whole gate (2026-12-18: "a
  notice's banner cost more than it should … 3323120 px composed (at
  most 3000000)") and passed three times alone: a bound 10% from what a
  loaded machine composes.
- **A person's processor share: the default is the whole machine; a
  lower limit has no front door yet (the user, 2026-12-18).** A record's
  `budget: { cpu }` (permille of one core, for the whole session) is
  honoured when it is anything but an earlier default, and
  `conf/system.msh` sets it for the users it describes; nothing in
  Settings or msh lets an administrator set it for an existing user.
  Owed: that control (Settings' Users pane and a command), per user,
  for memory and processor both.
- **One shared buffer may be 8.8 MB at most (`ipc.shm_max_pages`, 2,250
  pages).** Every shm object carries a page array of that size in the
  kernel's static table, so the bound is paid for 384 times over and
  cannot simply be raised: a 4K display's surface (31.6 MB) and a
  maximized page's taller tile at 1920 wide (11.1 MB, refused in
  silence on the Pi, 2026-12-18: a black page) do not fit. The refusal
  is logged now and the Web app sizes its tile under the bound. Owed,
  and a decision: a leaner shape for a shared buffer's pages (a run
  list or a table allocated with the object, charged to the buffer's
  account) so the bound can be the machine's, not the table's.
- **A desktop with a web page open does not fit a 512 MB machine.**
  The drills that run one (`browser*`, `webbar`, `webpage`, `guishell*`)
  have 768 MB machines since 2026-12-18; at 512 MB a domain's lazy page
  found no frame and the domain died. Nothing says so to a user: the
  minimum machine is not written down or checked at start, and running
  out of frames kills whichever domain touches memory next. What used
  the frames in `guishell` (no page is open when its Pictures viewer
  dies) was not established. Owed: that account of who holds a small
  machine's frames, the stated minimum, and a refusal that names the
  cause before the kill.
- **Shared memory is charged to one account for the whole machine.**
  `ipc.shm_account` (a quarter of the machine's memory since 2026-12-18,
  128 MB before and on small machines) is the only bound on shared
  buffers: no domain's own account is charged for the surfaces, stages
  and page buffers it makes, so one program can use what all need, and
  the refusal lands on whoever asks next (the Web app's page buffer on
  the Pi: a black page). Owed: a shared buffer charged to its creator's
  account like any other memory, the machine-wide bound kept only as a
  backstop.
- **Shared memory charged to its creator: who pays after the creator
  dies (2026-12-21; for the user to decide).** Stage 6 of the memory
  plan. Today `ipc.createShmBy` charges `ipc.shm_account` (a quarter of
  the machine) and nobody's own account; `unrefShm` credits it at the
  last reference. Charging the creator's account chain at create and
  crediting it at the last unref is a few lines; the open question is
  the creator's teardown while another domain still holds the buffer
  (a window's surface the compositor maps, a page buffer the Web app
  maps, a font a page maps). A domain's accounts live in its slot and
  must read zero after teardown (the leak bar), and the slot is reused,
  so the charge cannot simply stay where it was made. Options, as read
  from the code (`kalloc.Account` charges every level of the chain at
  once; a cap can be in a message, in no domain's table):
  1. *The charge climbs to the nearest live ancestor.* A charge on a
     child is already a charge on each ancestor, so at the child's
     teardown only the child's own level is credited and the buffer's
     payer becomes its parent (the shm records its payer; teardown
     re-points every buffer it pays for, under `shm_lock`). The parent
     already counted it; nothing moves above. A spawner pays for what
     its children leave mapped by others, which is what its budget
     already covers. Cost: a walk of the shm table per teardown, and
     teardown ordering (a parent torn down with its children must hand
     on in order, or to the first live ancestor; the root's buffers fall
     to the backstop). Exact at every teardown; no new authority.
  2. *The charge moves to the remaining holders.* Each mapping domain
     takes a share at the creator's death. Not exact (who holds a cap in
     flight?), and a holder that only mapped a page buffer to show it is
     made to pay for it without asking: rejected here as an ambient
     charge.
  3. *Creation names a holder-independent account.* `shm_create` takes
     an account cap (a new cap type) that the buffer is charged to for
     its life; a program with none charges its own chain and its buffers
     die with it (every mapping revoked at its teardown). Cleanest in
     accounting, but revoking another domain's mappings at the creator's
     death changes what a shared buffer means (a compositor's surface
     vanishing under it) and needs a capability that does not exist.
  4. *The creator's slot waits.* Teardown completes but the slot (and its
     accounts) is held until its buffers' last references go. Exact, but
     a zombie per long-lived surface, and the slot table is finite.
  Recommended: (1), with the machine-wide account kept as the backstop
  for the root's buffers and as a bound on the total. Not built: it
  changes who pays for every surface, stage and page buffer, which the
  budgets above the pages (item 3 of the list above) were sized without.
- ~~**A program's stage is a constant, and costs its whole size in frames.**~~
  Done 2026-12-19: `loader.Stage` starts at 1 MB and grows to fit the
  image loaded into it, up to one shared buffer's bound (2,250 pages);
  only a host that has loaded a large image holds a large stage. What
  remains: a stage never shrinks again, the bound is still one shared
  buffer's (an image over 8.8 MB cannot be staged), and
  `CompressionStream`, SHA-384/512 and Intl's Segmenter, DisplayNames
  and Locale, taken out of the page image to fit the old constant, can
  come back.
- **The browser's address bar and its tools (asked for 2026-12-17;
  after page correctness).** Built 2026-12-17 (DESIGN, "The address
  bar, search and the browser's Settings"; the `webbar` drill), struck
  below; what is left is said in each.
  - ~~*The address shows its start.*~~ At rest the field shows the URL
    from its scheme (the toolkit's `rest`), focused it is selected
    whole (`focus_select`).
  - *Who you are talking to.* ~~The registrable domain stands out and
    the rest is dimmed; https and plain http are told apart at a
    glance; a host in mixed scripts or with look-alike letters is shown
    in its punycode form; a URL carrying `user@` before the host is
    called out~~ (lib/urlbar.zig, `url-shown`). Left: "more so on a
    page with a password field": the page protocol's focus event names
    a field (its `name`), not its kind, so the window cannot tell a
    password field is on an http page; a word for it is the page
    engine's to add (user/webpage.zig), and the cue then says "Not
    secure: passwords". The site button does not show the
    certificate's subject and issuer (the broker has them; the window
    is not told). The IDN rule takes the reader's scripts as Latin: the
    browser holds no locale view; given one, `url-shown`'s `scripts`
    is the locale's. The registrable domain uses a partial built-in
    table of public suffixes: see "The full Public Suffix List", below.
  - *Known bad sites (direction chosen by the owner, 2026-12-17).*
    Two layers. ~~First, Quad9 as a resolver preset beside the present
    one, and a refused name said as "blocked by the resolver", not as
    a name that does not exist.~~ Built 2026-12-17 (DESIGN, "Whose
    resolvers"): `resolver: quad9 | cloudflare-malware | dhcp | custom`,
    asked alone with no fallback, live from Settings or
    `net-resolver-set`; `err blocked` from an extended DNS error or a
    0.0.0.0 answer. Left: Quad9 itself answers a blocked name with a
    plain NXDOMAIN, so the browser's page for an NXDOMAIN with a
    filter chosen must say "does not exist, or is blocked by your
    resolver" (the browser's, owed with its address bar); a preset
    that also points `dotd` at the preset's DoT name (`dns.quad9.net`,
    `security.cloudflare-dns.com`) so the filtered questions are
    private too — netsvc asks in plain DNS today; DoH is not planned.
    ~~Second, a list service: one domain that downloads public lists on
    a schedule and answers "is this URL listed" over a channel~~ —
    built 2026-12-17 (DESIGN, "Known-bad sites: the list service"):
    `sitecheck`, lists compiled to sorted keyed 64-bit hashes, a
    question in under a microsecond, two million entries in 16 MB;
    `site-check` in every script runtime, `unavailable` never `clean`.
    The hash is not confirmed against the entry's text as sketched
    here: the false-hit rate is under 2.2e-12 a question at five
    million entries with a key no list can know, and the text would
    have cost ~20 bytes an entry. Owed:
    - *The browser's side* (with the address bar's other work): ask
      `site-check` before a navigation and show the warning page with
      a way on; the browser's unit already takes the asking end
      (optional), and without it `site-check` says `not-given`.
    - *Which lists to enable, and their terms: the owner's decision.*
      The table (`boot/conf/sitecheck/lists.msh`, every list off; terms
      as last known, none checked online): URLhaus host file and recent
      URLs (abuse.ch; CC0, but abuse.ch now asks API users for an
      Auth-Key — whether the plain downloads need one is not known);
      OpenPhish community feed (free; use in a product not known to be
      allowed); Phishing.Database active domains (MIT); The Block List
      Project's phishing, malware and scam lists (Unlicense; the
      `alt-version/*-nl.txt` URLs are unverified); hagezi's Threat
      Intelligence Feeds, adblock form (GPL-3.0); StevenBlack's unified
      hosts (MIT, with its sources' terms). Each list's terms read, and
      credited where they ask, before it is turned on by default
      anywhere.
    - *A network view for a list of hosts.* The service's desktop view
      is unrestricted: netsvc's filtered view allows one address and
      port, and the sources are names behind CDNs. What it needs: a
      `derive_hosts` request on an unrestricted view taking a list of
      names and one port (443) in the buffer, minting a view that may
      `resolve` and `tcp_connect` and nothing else (no listen, no UDP
      bind but the resolver's own, no ping, no derive), where a connect
      is allowed only to an address this view's own lookups returned
      for one of the names (kept with the answer's TTL, bounded), so
      the view follows a CDN's addresses without naming them; init
      gives it as `{ tag: net, netview: net, hosts: [...], port: 443 }`
      and the list service re-derives it when the administrator adds a
      list (asking init over a channel for exactly that).
    - Path-level matching beyond Safe Browsing's candidates (percent
      decoding, `/./` and `/../`), a public-suffix list, Unicode entries
      converted to punycode, a region sized from the lists turned on
      (it is a fixed 24 MiB: a rebuild of a two-million-entry list
      beside itself does not fit), and the restart path (a list loaded
      from its file at start, its age said) drilled — it is not.
    - Settings shows the resolver choice; the lists' own section (state,
      switches) is reachable from `site-lists` and its kin only.
  - *Suggestions as you type.* History and bookmarks first, then a
    search with the chosen engine; text that is not a URL searches.
  - *A search engine setting.* Presets (Kagi, DuckDuckGo, Google, Bing,
    a name that does not exist. Second, a list service: one domain
    that downloads public lists on a schedule (URLhaus and a phishing
    feed; each list's terms read and credited before it is used) and
    answers "is this URL listed" over a channel; the browser's host
    asks before a navigation and shows a warning page with a way on.
    Lookups stay on the machine. They must not scan: the service
    canonicalizes each entry when a list arrives (lowercased host, no
    fragment, the host alone for a domain entry and host plus path for
    a URL entry), hashes it to 64 bits and keeps one sorted array per
    list generation, built off the lookup path and swapped whole. A
    question is the URL's host suffixes times its path prefixes (at
    most a few dozen keys, as Safe Browsing forms them), each a binary
    search: half a million entries are 4 MB and nineteen probes. A hit
    on the hash is confirmed against the entry's text, kept beside the
    array, so a collision never blocks a site. Exit: a measured lookup
    time at a million entries and a drill with a fixture list.
    Safe Browsing's hash-prefix service is not planned: it needs a key
    and its terms are a decision of their own.
  - ~~*Suggestions as you type.* History and bookmarks first, then a
    search with the chosen engine; text that is not a URL searches.~~
    Suggestions from a search engine as you type are not built, and
    are to stay off unless the user turns them on (each letter would go
    to the engine): an option to decide with the user, not a default.
  - ~~*A search engine setting.* Presets (Kagi, DuckDuckGo, Google, Bing,
    Brave, Startpage, Wikipedia) and a custom one given as a URL with a
    query placeholder. This needs a settings page for the browser.~~
    Ecosia and Qwant too; the default is DuckDuckGo until the user
    chooses (the owner will set Kagi). Wikipedia's preset is the
    English one; the locale's language would choose it, given a locale.
  - *Known bad sites: the browser's side.* The seam is there:
    `known-bad` in boot/scripts/browser.msh asks before a navigation the
    user starts (typed, a suggestion, a bookmark) and `warning-view`
    shows the answer with Go Back and Continue; until the list service
    is joined a built-in test list of reserved `.test` names answers.
    A link followed inside a page, a redirect and a form's submit are
    the page's own navigations, which the window hears of only after
    they load: the check for those belongs in the broker
    (user/webhost.zig) when the service is joined.
- **The full Public Suffix List as an asset (a decision for the owner,
  2026-12-17).** The address bar's registrable domain (lib/urlbar.zig,
  `registrable`) uses a partial table of about a hundred common
  multi-label suffixes; a suffix not in it counts as the host's last
  label, so `a.example.co.zz` names `co.zz` (too short a site, never a
  longer one). The list itself (publicsuffix.org, MPL-2.0, about 250 KB)
  was not downloaded: approve the download, and it goes under
  `third_party/publicsuffix/` with its licence, compiled to a sorted
  table the same function reads.
  - *A developer console.* The page's console lines and errors with
    their sources, an expression prompt in the page's realm, the
    requests a page made with status and timing, and the DOM as a tree:
    a window of the browser, reaching the page over the channel the
    host already has, never a second way into the page domain.
- **The page image is 5 KB under its stage (2026-12-18; DESIGN, "What
  the log said on Reddit's host loop").** x86_64's page image is
  5,237,912 bytes against `loader.Stage.default_pages`' 5 MB (1,280
  pages): the next growth of the page domain fails every page on
  x86_64 with "the image is larger than the program stage". Raise the
  stage (every host that stages a program pays it in the shm account),
  or carry the chunks' JavaScript compressed and inflate on first use.
- **What the Streams Standard left (2026-12-17; DESIGN, "Streams,
  attribute nodes").** WPT's `streams/` and `compression/` directories
  are not in the fetched tree, so there is no floor: add them to
  `tools/fetch-wpt.sh testharness` and set one. ~~A fetched body arrives
  whole and its stream gives one chunk (the page's channel carries a
  resource at a time)~~ (2026-12-18: a chunk as each arrives, but on a
  host that makes requests whole); a stream as a *request* body is refused;
  decompression is whole-input, answered at `flush`, and
  `CompressionStream` is not built (the deflater would not fit the page
  image); streams do not
  transfer through `postMessage`. A Blob holds text, so a Blob of bytes
  that are not UTF-8 is lossy; `FormData` is sent url-encoded, not
  multipart.
- **Requests that do not block the page, what is left (2026-12-18;
  DESIGN, "Requests that do not block the page").** Ranked:
  1. ~~*The board's feed*: the next log should show the feed's request
     coming back with the partial's own type~~ (it did, and was never
     read: the app's fetch wrapper held every partial's promise until a
     response header the engine did not expose; fixed 2026-12-19,
     DESIGN "A reply nobody read"). The next board run should show the
     partials `read as text` and the feed, a thread's more replies and
     the right rail loading.
  2. *The page image has about 60 KB left on x86_64* (5.70 of 5.77 MB):
     the next growth needs the stage raised or the prelude's chunks
     compressed.
  3. *Sixteen sockets for the system, HTTP/1.1 only*: the network
     service's `max_socks` is the real bound (four to an origin, six
     connections a host, a pool of two closed after 3 s); raising it is
     a megabyte of receive buffer a socket, charged to netsvc on every
     machine. One request a connection, no pipelining, no HTTP/2 (which
     would be one connection an origin with streams); a body that
     trickles holds its worker (the stall limit is 10 s).
  4. *Still whole*: the navigation's document, a host that makes
     requests whole (a relay's page, an exit's client, Help's own
     addresses), and a request past the host's bound when a script must
     have it now; a module graph's deeper levels load as the graph is
     walked (each level's siblings side by side); a sheet's `@import`s
     one after another.
  5. *Inserted scripts run in insertion order*: HTML runs a
     script-inserted `async` one as soon as it is in; the engine does
     not keep "force async" apart from `async = false`, so all keep
     their order (fetched side by side).
  6. *What a response says*: ~~only its type of the headers~~ (2026-12-19:
     every header the host lets through, `netqueue.exposedHeaders`;
     DESIGN, "A reply nobody read"; still the type alone from a host
     that makes requests whole); ~~`Set-Cookie`
     is not kept (there is no cookie jar at the host)~~ (the host's jar
     keeps it since 2026-12-19: "Site storage and the cookie jar",
     below); ~~a cross-origin request keeps only the safelisted headers,
     as there is no preflight~~ (2026-12-19: the host preflights, and
     `mode: "no-cors"` and beacons get opaque answers; DESIGN, "Whose
     request, and what CORS lets through"). Still missing: methods
     other than GET and POST (so no method preflight), a no-cors
     image's or classic script's opaque *use* across origins is the
     subresource path's, not CORS-checked to begin with, and a
     redirected CORS request is not re-checked against a preflight
     cache entry per hop. The board's next run should show the
     widget's POST either allowed (it was no-cors: `→ opaque`) or still
     refused for a real CORS reason, with the host's preflight line if
     it carried a custom header.
  6b. *The widget frame's SecurityError* (2026-12-19; DESIGN, "A frame's
     refused read, named"): every own-window and parent read a
     cross-origin frame makes behaves as in browsers in a host test,
     so the board's refused `document` read is not reproduced. Its log
     line now names the member, the window, how it was reached and the
     script line: read the next board run's line and fix what it names
     (or, if it is a read browsers refuse too, why the browser's run
     never reaches it).
  7. *Fairness is by turns, not by bytes*: a page holds at most four
     connections and twelve requests, so two greedy pages can hold the
     host's six connections between them.
- **Site storage and the cookie jar, what is left (2026-12-19; DESIGN,
  "Site storage and the cookie jar, owned by the host").** Ranked:
  1. *`indexedDB`*: the next storage piece. A minimal one is the host's
     too: an object store per (origin, database, store) kept as the
     same checksummed log `localStorage` uses (lib/web/sitestore.zig),
     keys ordered by IndexedDB's key comparison (numbers, dates,
     strings, arrays) in a sorted index, values structured-cloned to
     bytes in the page and opaque to the host; requests and
     transactions as page-side promises over a few new storage
     operations (open with a version and `upgradeneeded`, get, put,
     delete, a cursor's next by key range), one transaction at a time
     per origin. Indexes, `IDBKeyRange` beyond bounds, and blobs after.
  2. *`cookieStore`* (the Cookie Store API): an asynchronous face on
     the same jar — `get`, `getAll`, `set`, `delete` as the existing
     `cookie_get`/`cookie_set` operations with a structured answer, and
     `change` events as `storage` events are sent. Absent until then
     (sites feature-test it).
  3. *Partitioned cookies (CHIPS)*: `Partitioned` is parsed and
     ignored; a third-party cookie is blocked or (Allow All) kept
     unpartitioned. Keyed by the top-level site, a partitioned jar
     would let embedded widgets keep state with third-party cookies
     blocked, as Chrome does.
  4. *The full Public Suffix List* (above): the jar refuses a `Domain`
     that the partial table knows as a suffix, or any single label; a
     multi-label suffix it does not know (`co.zz`) is accepted as a
     site, so a cookie could be set for all of `*.co.zz`.
  5. *Through another node*: a tab fetching through an exit (`webexit`)
     sends and keeps no cookies (the exit's broker is not given the
     jar); a page rendered on another node gets its storage but hears
     no `storage` events, and its values longer than the relay's 16 KB
     records are refused.
  6. *A process per site*: a page domain is the tab's for its life, and
     a compromised one can navigate itself anywhere, becoming that
     origin's document as far as the host can tell; isolation by site
     would spawn a fresh page domain for a cross-site navigation.
     Same-site cross-origin and no-cors answers (pictures, scripts)
     reach the page whole, as in a browser without ORB.
  7. *Smaller*: `sessionStorage` is not copied into a tab opened from
     another (the browser has no "opened from" yet); a `storage` event
     whose values are longer than the page's data buffer (256 KB) is cut
     there; the quota counts UTF-8 bytes, not UTF-16 units; a download
     carries no cookies; a page's script setting megabyte values runs
     the page's 48 MB cell heap out before the host's 5 MB quota (seen
     with five 1 MB values after a 600 KB one: the engine's strings
     and the bindings' conversions, not measured further).
- **The web APIs a mainstream site may need that are absent
  (2026-12-17; DESIGN, "The globals a framework bundle expects"),
  ranked by how likely a site needs one.** (1) `indexedDB` (a site that
  stores fails at open); (2) `navigator.serviceWorker` (absent is a real
  browser's answer, but offline sites lean on it); (3) the Navigation
  API, `window.navigation` (Chrome's; routers test for it); (4)
  `trustedTypes`; (5) `crypto.subtle` beyond `digest` (keys, signing,
  ciphers); (6) `navigator.userAgentData`; (7) Cache Storage (`caches`);
  (8) `ElementInternals`/`attachInternals` and form-associated custom
  elements; (9) `cookieStore`; (10) `Intl` beyond English (and its
  Segmenter, DisplayNames, Locale), `CompressionStream`, SHA-384/512,
  `DOMMatrix` in 3D (the three middle ones left out for the page image's
  room, below). Stand-ins kept that a site could notice: `BroadcastChannel`
  delivers nothing, `Worker` never starts (workers are an arc of their
  own), `WebSocket` fails at once, `navigator.sendBeacon` sends nothing,
  `navigator.locks` grants at once, a MediaQueryList never fires
  `change`.
- **blob: URLs elsewhere (2026-12-17).** A script's `src` and an
  `import` of a `blob:` URL read the Blob; `fetch`, XMLHttpRequest, an
  image, a frame and a worker of one do not yet. A Blob holds text
  only.
- **Constraint validation's built-in checks (2026-12-17).** A control
  keeps a custom validity message; `required`, `pattern`, `type`, the
  length and range checks are not made, and a form submits without
  them.
- **Scripts that fail silently, and a control's default value
  (2026-12-17; DESIGN, "A site's entry page that awaits, fills a form
  and submits").** ~~A promise rejected with no handler prints
  nothing~~ (said in the log once the jobs drain, 2026-12-17; the
  `unhandledrejection` event is fired since 2026-12-17, DESIGN "Saying
  what failed when the page swallows it"). ~~An input's live value is its `value` attribute, so
  `defaultValue` and `form.reset()` lose the markup's value once it is
  changed: keep the live value apart from the attribute in the DOM
  (not on the script wrapper), read by paint, the page host and
  scripts alike.~~ Done 2026-12-17 (`dom.Document.values`; React's edit
  field made it a bug: Landed, "The TodoMVC corpus"). ~~Reddit's entry page also draws its logo wrong (an SVG
  with `fill: url(#gradient) fallback` and radial gradients)~~ — SVG
  gradients paint since 2026-12-17 (a gradient stroke is still its
  stops' mean).
- **What the named families left (2026-12-17; DESIGN, "Named families:
  Arial is Arimo").** ASCII text is set unkerned, so a Tinos, Carlito or
  Caladea line is 1–2 px wider than Chrome's (which kerns); kerning the
  fast path is a measured trade, not free. A quoted generic name
  (`"serif"`) is still the generic: the cascade drops the quotes. No
  Georgia, Verdana, Segoe UI or Roboto stand-in ships (Gelasio is
  fontconfig's for Georgia, not packaged here). The faces ride the host
  archive only: a guest node's pages fall through to Plex. Each browser
  window's host reads its own copy of a face; one copy for the machine
  wants fontsvc's buffer shared read-only, as for the scripts.
  `tools/webref --same-fonts` hints fully, so its Chrome rounds every
  advance to a pixel; a `hintstyle` of slight there would compare as
  users see.
- **What the TodoMVC corpus left (2026-12-17; DESIGN, "The TodoMVC
  corpus").** No vendored app persists (TodoMVC 2.0 keeps its todos in
  memory), so a stored state's return is tested only as "comes back
  empty": add an app that keeps `localStorage` when one is at hand. The
  page host fires no `mousedown`, `mouseup` or pointer events (a click
  and a double click only), and Enter or Space on a button submits
  without a `click`. Its click focus and Tab skip `[tabindex]`
  elements; `autofocus` is not honoured; the caret does not follow a
  script's `setSelectionRange`. A `relatedTarget` is not retargeted
  across a shadow boundary; a MessagePort delivers without `start()`
  and transfers no ports (`structuredClone` is still JSON's); an event
  handler set once is an own data property (a later non-function value
  stays); `hashchange` fires at once rather than as a queued task;
  named elements are not window properties. No browser drill loads an
  app (they change no title; the runner has no in-page coordinates to
  type into).
- **Two lines from Reddit's front page on the board, not yet fixed
  (2026-12-17).** (1) `webhost: …/svc/shreddit/events: the head does not
  parse: Bad (5462 bytes, starting "....")` on a reused connection: a
  POST's answer read where bytes of something else waited. Read and
  ruled out in `user/webhost.zig`: the chunked decoder consumes the
  last chunk's CRLF and trailers before it is done; a body not read to
  its end closes its connection rather than parking it (`finish` parks
  only a `done` body); 204, 304 and 1xx answers are bodiless and their
  connection is closed, never parked; a redirect's body closes it.
  Not ruled out: an answer whose `Content-Length` is shorter than what
  the server sent (the rest would wait on the parked connection), and
  the TLS layer's records after a post-handshake message. The line now
  needs the previous request on that connection beside it (the log does
  not name a connection) to be decided. Found on the way, separately: a
  1xx interim answer (`100 Continue`, `103 Early Hints`) is taken as
  the final one — its status goes to the page and the real answer is
  dropped with the connection; interim heads should be skipped.
  ~~(2) `console error: Error loading async bundle undefined`: the
  engine's errors had no `stack`~~ — they have V8's since 2026-12-17
  (DESIGN, "Errors with a stack"), so the line now says what failed.
- **Web components, what Reddit's front page still lacks (2026-12-17;
  DESIGN, "A site built of web components").** ~~The 32 MB bookkeeping
  heap: the page's scripts leave 22 MB live with the heap's top at its
  end and ~10 MB free in 2–4 KB blocks the allocator cannot join
  (`lib/heapalloc` coalesces only blocks over 4 KB), so the 4.6 MB chat
  bundle never compiles and a late compile can fail~~ — every block
  coalesces since 2026-12-17 (DESIGN, "A heap whose free bytes are one
  pool"); whether the chat bundle now fits on Reddit's page is to be
  measured on the real fixture. ~~A 683 KB PNG did not decode in the
  6 MB picture scratch on the board~~ — a PNG decodes a row at a time
  and a picture over its budget is reduced by a whole factor since
  2026-12-17 (DESIGN, "A picture larger than its scratch"); a JPEG's
  decoder still holds full-size planes, so a very large JPEG can still
  miss the scratch (`webpage: image not decoded` says so). ~~The 6 MB
  picture store kept every picture at its file's size until the next
  navigation and was full twenty seconds into Reddit's feed~~ — since
  2026-12-17 (DESIGN, "A picture store that keeps what is near the
  view") it keeps the pictures near the view at the size they are drawn
  and lets the far ones go, to be decoded again from their kept file or
  a fetch; left: a background is kept at its file's size (its tile size
  is the paint's to work out), a page knows at most 512 pictures and 64
  backgrounds, a picture let go and fetched again goes to the network
  (no HTTP cache), and ~~`webshot`'s page mode does not use the store~~
  (it does since 2026-12-17: DESIGN, "`webshot` keeps pictures as the
  page does"; its inline `svg`s and backgrounds still bypass it). The
  store could refuse a picture with half its bytes free (a free-list
  heap's pieces) until 2026-12-17 (DESIGN, "The picture store cannot
  fragment"). A
  closed shadow root's nodes still show in `composedPath()`; focus does
  not delegate into a shadow tree (`delegatesFocus` is recorded only);
  `::part`, `:host-context` across a closed root, manual slot assignment
  (`assign()`), `slotchange` from a slot's own fallback change, and
  `adoptedStyleSheets` changed in place (`push`) are not built; a
  detached custom element's wrapper lives for the page (its node too).
  ~~`::placeholder` matches nothing, so a component that hides a text
  field's placeholder to draw its own shows both (the site's search
  bar). ~~A page's `Date.now` is not the wall clock (the page domain's counts
  from boot, webshot's fake one from the epoch), so Reddit's "time ago"
  reads "58 years"~~ — `Date` reads the wall clock and
  `Intl.RelativeTimeFormat` is real for English since 2026-12-17 (DESIGN,
  "A page's dates"); ~~the rest of `Intl` is the
  prelude's plain stand-in~~ — `Intl` is real for English since
  2026-12-17 (DESIGN, "The globals a framework bundle expects"); every
  locale is still English.
  bar)~~ — its colour is cascaded since 2026-12-17 (Landed, "Reddit's
  logged-out page against Chrome"). A page's `Date.now` is not the wall clock (the page domain's counts
  from boot, webshot's fake one from the epoch), so Reddit's "time ago"
  reads "58 years".
- **A compile's peak is the largest body's tree (2026-12-17; DESIGN, "A
  compile's memory, and a page's memory, sized").** Lazily compiled, a
  bundle's compile peaks at 4 to 31 bytes of bookkeeping heap a source
  byte (measured on thirteen cached site bundles and TodoMVC with
  `JS_MEM=1 zig build js`): a dropped body is parsed whole before its
  summary is made, and the script's top level and an IIFE whole before
  they compile. Two cuts (40-byte nodes; the compiler's tables and the analysis out
  of the arena) took an eighth to two fifths off the peak and landed
  2026-12-18, once the WPT page they had tipped over no longer kept every
  document its scripts made. Open: a pre-parser that builds no tree for a body it
  drops (the summary gathered as the tokens go, the parser's scope
  tables out of the arena so a statement's nodes can go back after
  it), and a top level and IIFE compiled a statement at a time after a
  declarations-only pass; each bounds the peak by a statement.
- **A page's memory map, what is left (2026-12-18; DESIGN, "A page's
  memory map").** The document heap now holds the document; the layout
  region the stack and the rebuilt caches. Open: a damage snapshot is
  still made and freed every frame (now in the layout heap, where its
  churn cannot strand the document); the low-memory relief drops only
  the kept snapshot (dropping the previous layout or the overlay would
  need the frame in progress to know); `webshot` idles a page
  (`WEBSHOT_IDLE_S`) but does not navigate one again (the host test in
  `web/memory_test.zig` does); the board's census by owner is to be
  read on the next run of the heavy site.
- **A program's memory, committed explicitly (2026-12-20; the Memory
  decision above; DESIGN, "Committed memory" and "Committed memory:
  declared at spawn, grown by commit").** Replaces "Statics charged as
  they are touched" (2026-12-17), which the user rejected: a refused
  touch has nowhere to land but the domain's death. The stages:
  ~~(1) the decision recorded~~, ~~(2) `mem_commit` / `mem_decommit`~~,
  ~~(3) frames promised to what is committed by call~~ (all 2026-12-20);
  ~~(4) the image declares what spawn commits~~ (2026-12-20: statics
  marked `usys.reserved` are left not committed, the header's
  `commit_size`; a page domain is charged 10 MB at spawn, not 450);
  (5) the heaps grow by commit: ~~the page domain's six regions~~,
  ~~`jsrun`'s two~~, ~~`unlock`'s KDF area~~, ~~the Pictures viewer's
  region~~, ~~the msh runtime's two page hosts~~ (2026-12-20),
  ~~the msh runtime's statics, `sitecheck`, `mshcheck`, `medit`, the
  shell's, noticesvc's, the users service's, init's, the terminal's;
  `ramblk` committed whole at start~~, and ~~every committed page
  promised, spawn's too (`spawn_promises` and its flag gone)~~
  (2026-12-21; DESIGN, "Committed memory: every committed page
  promised"). A touch of committed memory cannot fail for want of a
  frame anywhere now. What is left of (5):
  1. *Smaller statics that only some runs use* are still committed at
     spawn and so promised: the msh runtime's 529 KB (the logs reader's
     113 KB, the workers' tables, the launcher's and the bar's
     catalogs), `webpagecli`'s 3.5 MB and `webexit`'s 2.2 MB (drill and
     relay programs), `fontsvc`'s 1.7 MB, `localeupd`'s 1 MB. A desktop's
     msh programs are promised about 7.5 MB for them; worth converting
     as each is next touched. `bench`'s 10 MB are what it measures and
     stay committed.
  2. *Large records reset by literal elsewhere*: `guibar.pops` and
     `guipage.slots` (40 KB each) and `webexit.clients` (201 KB) are in
     their images' `.data` for a non-zero default; `webhost` resets
     field by field now (`resetDefaults`), the rest do not.
  3. *The budgets above the pages* (not changed this round, by
     instruction): with pages charged by what they hold the Web app's
     948 MB, the person's 996, the users service's 1,052, init's 1,140
     and root's 1,148 are ceilings far above any machine the drills run
     (512 MB, 768 MB on the x86_64 browser rows). Proposed, to be set
     against the board's census of a heavy site (`webpage: committed
     loaded: …` is now in every load's log): the page account
     452 -> 256 MB (the regions the board has filled: 48 MB of live
     cells on a comment thread, a 20,000-node layout's two arenas and
     stack, pictures at 40; 256 is the cells' new ceiling),
     the Web app's 948 -> 512 MB (two heavy pages or many light ones;
     the account, not a count of tabs, is the bound), the person
     996 -> 600, the users service 1,052 -> 680, init 1,140 -> 780,
     root 1,148 -> 790, each level its children's plus what it held
     before the page budgets were raised (DESIGN, "Accounts are charges,
     not RAM"). With those, a page that grows is refused by its own
     account before the machine's frames are all promised.
  4. *The heaps' giving back at a navigation is whole; within a
     document only the cells and the bookkeeping heap trim (after each
     collection)*: the document and layout heaps keep their peak until
     the next document, as touched pages did before (a page that
     shrinks a large document keeps its pages).
  5. ~~*Sockets, not memory, now bound the tabs*~~ (2026-12-21): the
     network service's sockets are bounded by its own account (up to 64,
     each one's buffers committed when its slot is first used) and a
     share per client (32), and the browser's fetch workers wait for a
     socket instead of failing. Owed: *a socket's buffers charged to the
     program that asked.* The service cannot charge another domain's
     account, and must not be given a way to (ambient authority). The
     microkernel answer is that the client brings the memory: `tcp_connect`
     / `tcp_listen` carry a buffer the client made (from its own account,
     once a shared buffer is charged to its creator: stage 6), mapped by
     the service for that socket's rings and dropped at its close; a
     client with no room for one is refused at its own commit. That
     changes the network protocol and every client (netcmds, tlscmds,
     the fabric, sitefix, the drill's clients), and waits on stage 6.
  6. (6) shared memory charged to its creator, not the machine-wide
     `shm_account` ("Shared memory is charged to one account for the
     whole machine", below, where the options for who pays after the
     creator dies are written out for a decision).
- **Reddit's logged-out page against Chrome, what is left (2026-12-17;
  DESIGN, "Reddit's logged-out page against Chrome").** Measured with
  `tools/webref --same-fonts --dark` on the owner's saved page (scripts
  off and on, 1920×902 and 1280×800), ranked by how much of the screen
  each moves. Scripts on: (1) an ad post's body has no boxes (its
  light-DOM children unrendered; 550 px of the feed missing; why its
  component leaves them unslotted is not yet known); (2) a text post's
  body is taller than Chrome's: `-webkit-line-clamp` is not built (60 px
  at 1280); ~~(3) the carousel's pagination dots sit at the left, not
  centred~~ and ~~(4) the blurred backdrop behind a gallery photo is
  not drawn~~ (2026-12-18, DESIGN "Reddit's gallery: clips, stacking,
  filters and scrollers"; what is left there is the entry of that
  name below); (5) the sign-in card's 1 px outline
  is missing; (6) the Join and menu cluster is 7 px wide of Chrome's, and
  buttons 1–3 px (padding from `calc()` of variables, or the text);
  (7) a text field's value ignores `text-align` (only the placeholder
  honours it: the page domain's caret and click-to-caret measure from
  the start); (8) `min-height: auto` on a column flex item is read as
  its laid-out height, not its content's, so a column shrinking into its
  max-height keeps such an item whole; (9) `CSS.supports()` is a stub
  that answers false (the page then polyfills `dvh` from the root's
  clientHeight, now right, but any feature test fails); (10)
  `querySelector(':scope > a')` finds nothing; (11) an input's UA
  border is 1 px where Chrome's is 2 (2 px narrower). Scripts off, the
  served markup agrees but for (5), the header buttons' 1–3 px and the
  right rail's
  `scrollbar-gutter: stable` (Chrome reserves the gutter; moss neither
  reserves it nor honours `scrollbar-color: transparent`, so it draws
  its grey bar there). The sign-in panel in the left column is the
  saved page's own, in Chrome too at these widths.
- **A heavy site's post page, the second fidelity pass (2026-12-19;
  DESIGN, "A heavy site's post page, a second fidelity pass").** From
  the owner's photos, Firefox beside moss on the Pi. ~~Icons the wrong
  shape~~ (an SVG element's attribute names were lowercased by
  `setAttribute`; a closepath's continuation; stroke caps and joins; a
  sprite's `<use>` across `<svg>`s: done); ~~a search field's
  placeholder off its middle~~ (a form control along a flex line was
  scaled by a ratio; `line-height` and textarea `rows`/`cols`: done).
  ~~"3.0k" for "3K"~~ (`Intl.NumberFormat` failed the site's own check:
  scientific notation and unit names: done); ~~a stray fragment at the
  window's foot~~ (a bottom bar's `translateY(100%)` undone by its
  inset, the `translate` property, `clip: rect()`, `content-visibility:
  hidden`, closed popovers: done; a shown popover has no top layer, and
  `translate` does not transition). ~~An accordion open that should be
  shut~~ (a `0fr` grid row over an `overflow: hidden` body; `details.open`,
  summary clicks, `toggle`, `name` groups, disclosure triangles: done;
  `toggle` is not fired for an `open` set by `setAttribute` or the
  parser, two in one task are not coalesced, `::details-content` is not
  parsed, and a summary whose content is block-level keeps its marker on
  the same line, where Chrome gives it one of its own). ~~A round avatar
  drawn square~~ (`border-radius` trims a picture; CMYK JPEG, which
  crashed the page domain, and EXIF orientation: done). Left: WebP (lossy
  and lossless) is not decoded — build it when a page's log shows one
  arriving despite the `Accept` header; an APNG shows its first frame. The
  fonts differ because the site has no web font: its stack starts with
  `-apple-system`, San Francisco on the owner's Mac, and lands on Arimo
  here as in Chrome on Linux (Arimo's 600 is its bold, a Mac's is a
  lighter semibold). Whether `-apple-system`/`BlinkMacSystemFont`
  should mean the system face (IBM Plex Sans, as Safari would) is the
  owner's call. ~~A web family's faces not told apart, and
  `unicode-range` subsets fetched for nothing~~ (done). Left for web
  fonts: variable-font instancing (`fvar`/`gvar`/`avar`/`HVAR`,
  `font-variation-settings`), WOFF2's transformed `hmtx`, `local()`
  sources, a code point outside the Latin subset fetching its own
  subset, and the Font Loading API past its stub. Re-measured after these
  (item 8 of the owner's list): on the saved front page the header's
  controls agree with Chrome to 3 px (the overflow button sits 2.8 px
  high); the post page's search chip radius, composer height and action
  pills could not be measured here (the saved page has none of them)
  and wait for a saved post page. The `browser` rows under `-Dweb-check`
  time out on the `?load` fixture's "load done" (every one of 309
  restyle checks agreed; without the check both rows pass): ~~whether that
  predates this pass was not run down~~ (2026-12-19: it predates it — each
  check is a cascade and a layout from scratch, 600 ms under TCG, and the
  fixture changes every 300 ms, so the page fell behind for good; a check
  now waits three times what the last one took: DESIGN, "The page's own
  paint, named and cut").
  Left: a text field's default width is `size` × 0.5 em, about 40 %
  narrower than Chrome's (the font's average character width); page CSS that styles an
  inline SVG's insides (`.icon path { fill: … }`) does not reach the
  renderer, which sees the markup and the `<svg>`'s own colour and fill;
  the reftest harness draws no inline SVG, so icon fixes are tested in
  `lib/svg.zig` and by `tools/testdata/web/svg-icons.html` against
  Chrome.
- **The page's own paint and forced layouts, what is left (2026-12-19;
  DESIGN, "The page's own paint, named and cut").** Ranked by what a
  step of the `effects` fixture and the saved feed spend now (host): (1)
  a layer is still painted twice (over black and over white) to find its
  alpha — the canvas has no alpha channel; a layer whose content is one
  opaque picture or fill could be painted once, and an opacity over a
  single paint item could be alpha on that item, with no surface at all;
  (2) a translucent pixel's composite is three float divisions (the
  arithmetic is kept bit for bit with the general loop; an integer form
  would change pixels by a level and needs its own check against the
  reftests); (3) pictures are still resampled each paint (step 3 of the
  round: keep a picture at the size it is drawn); (4) the tile's sides
  repaint the same layers the band did (a step's three walks share
  nothing); (5) kept surfaces are lent 4 MB of the picture scratch —
  whole surfaces of large blurred cards still do not all fit, the
  reduced ones do. The walk itself (1-2% of a step) does not yet ask for
  a display list (the decision is in DESIGN). The board's next scroll
  lines (`that scroll's step, us: …`) say how much of its 44-72 ms of
  "the walk and the rest" was the commit. Not reached this round, in
  the order the measurements rank them: (a) a computed-style read that
  needs no layout still forces one — the page's restyle and relayout
  are one step, and splitting them needs a layout owed that every
  reader settles first (cascade 142 of 233 ms of the feed's forced
  layouts, so the split saves the layout part); the whole restyles
  during a load ("too many changes to list", a shadow tree's sheet
  joining) and flex items measured twice are unchanged; (b)
  `getBoundingClientRect` finds an element's boxes by a scan of every
  box, and an inline's fragments by a scan of every fragment (a
  node-to-box index per layout would make it the element's own); (c)
  pictures kept at the size drawn (above, (3)); (d) the first paint's
  sheets, style and layout were not profiled natively (the token list's
  fill, 7 MB for a 700 KB sheet, is gone; the rest is the next round's);
  (e) the safe build's remaining fills are spread thin (DOM list growth,
  the script heap, the glyph rasterizer's `std.mem.sort` in
  `lib/font.zig`).
- **Reddit's gallery, what is left (2026-12-18; DESIGN, "Reddit's
  gallery: clips, stacking, filters and scrollers").** Built: the clip
  of absolute boxes by the overflow boxes above their containing block,
  z-indexed flex and grid items and the hoisting of z-indexed boxes out
  of `z-index: auto` units, rounded overflow clips, `contain: paint`,
  every `filter` and `backdrop-filter` function, kept filtered surfaces,
  auto margins of an absolute box, transformed `getBoundingClientRect`,
  horizontal scroll offsets with `scrollLeft`/`scrollTo`/`scrollBy`/
  `scrollIntoView`/`scrollWidth`, scroll snapping for programmatic and
  wheel scrolls. Not built: `url()` filters (SVG filter elements);
  `clip-path: path()` and anti-aliased clip-path edges (the shapes are
  hard-edged); `isolation: isolate` as a stacking context of its own
  (it is one in Chrome; the gallery's card did not need it); a user's
  horizontal scroll (the page domain's wheel is vertical: no shift-wheel,
  no horizontal trackpad delta, no drag) and so snapping at the end of a
  user's horizontal gesture; `scroll-behavior: smooth` and `behavior:
  'smooth'` (instant here); `scroll-snap-stop: always` is parsed and
  read only by the direction rule; `overscroll-behavior` is parsed and
  not acted on (the wheel already stops at a container's end without
  chaining unless it is at its end); `scrollIntoView` aligns with a
  container's border box, not its scroll-padding'd snapport; a backdrop
  filter under a transformed box takes its untransformed border box; a
  layer over a million pixels (a full-screen blurred scrim at 1920x902
  is 1.7 MP) paints unfiltered and the page says so; the compositing of
  a layer samples its nearest pixel (a scaled backdrop's edges are
  stairs before the blur; bilinear is the next step). Against Chrome,
  the gallery's box still differs where the main picture's `srcset`
  choice differs. The site's carousel component reads `IntersectionObserver`
  entries with its list as the root to set each slide's visibility;
  that works because its `translateX` is a translation the layout
  carries, and a carousel that scrolls instead is now observed with its
  `scroll_left` too.
- **What the observers leave (2026-12-17; DESIGN, "The page reads its
  own layout").** Intersection and resize observers read the real
  layout now; not taken into account: transforms beyond a box's
  translation, `clip-path` (~~a container's horizontal scroll~~: the
  layout keeps `scroll_left` since 2026-12-18). A frame's window has the
  prelude's stand-ins, measured since 2026-12-20 against the frame's own
  viewport (thresholds since 2026-12-21; no `rootMargin`, no implicit root across
  frames: a frame's target is not clipped by the page's viewport; the
  page's observers do not see into frames). An observer holds
  its targets strongly until `unobserve`/`disconnect` (a browser keeps
  the registration on the target): a page that drops observed nodes
  without either keeps them. Intersection Observer v2 (`trackVisibility`,
  `delay`) and `scrollMargin` answer their defaults. An update costs
  ~5 µs a target on the host, most of it the JavaScript that builds
  entries; a page with thousands of targets would want that half native.
  `loading="lazy"` needs nothing: the page host fetches pictures only
  near the viewport whatever the attribute says. Scroll events (since
  2026-12-17, DESIGN "A feed that loads page after page"): a frame's
  document hears its own (since 2026-12-20), there is no
  horizontal scroll to report, and `scrollend` is a 150 ms pause, not
  the end of a gesture the window knows about.
- **Frames, what is left (2026-12-19; DESIGN, "Frames of their
  own").** A frame's document has its own URL, origin, referrer, name,
  `location`, history and realm; the host navigates it as a frame
  (X-Frame-Options and `frame-ancestors` honoured, Fetch Metadata and
  `Referer` sent), records it, and answers the page's requests for it by
  that record; cross-origin windows are the HTML WindowProxy's safe
  set; `postMessage` clones into the target's realm and moves ports; a
  removed frame's realm and heap go back. Left: (a) ~~frames are not
  laid out or painted~~ (2026-12-20: laid out at the element's box with
  their own viewport, painted clipped into the page's picture, damage
  their box, hit-tested and handed clicks, keys, focus, Tab and the
  wheel; DESIGN "Frames laid out, painted and handed input"). Left of
  that round: (a1) ~~a frame's pictures are not fetched~~ (2026-12-21:
  fetched as the frame, kept by document and node, painted, `load`,
  `error`, `decode()`, `complete`, its web fonts its own; DESIGN
  "Frames' pictures, scrolls, posts and lazy loads"). Left of it: no
  `srcset`/`<picture>` source choice (the page has none either: `src`
  only), SVG `<image>` and favicons not fetched for frames or page; a
  `load` fires again for a picture of a frame shown again after its
  document was dropped and reloaded; (a2) ~~scroll containers in a
  frame, a frame scrolling across, a fixed iframe at its document
  place~~ (2026-12-21, same section). Left: the window's wheel has no
  horizontal axis (page or frame: a frame scrolls across by script and
  keys only); `scrollend` in a frame's containers is not fired; (a3)
  the hit test ignores the element's transform (a rotated frame is hit
  as its box, as a transformed box of the page is), and a frame is
  painted at whole device pixels; (a4) no text selection, copy, find or
  drag in a frame (`:active` in a frame since 2026-12-21), and no cursor
  shapes anywhere (the page sends none); (a5) a frame is laid out whole
  at each change of its document (not the page's incremental restyle
  and layout, nor the from-scratch comparison check: the next step is
  `layoutDocumentFrom` with the view's previous layout kept in a second
  arena, as the page alternates two); ~~its change repaints every
  pinned layer~~ (2026-12-21: only when its damage crosses a pinned
  subtree — a fixed one where it is now, a sticky one across its
  columns — and then every layer, the paint epoch being one for all; not
  yet seen on the target with pins and frames together); (a6) ~~a frame's POST form is not
  sent~~ (2026-12-21: form-urlencoded, as the page's; multipart is the
  page's gap too; the POST's Fetch Metadata is judged against the
  frame's parent, the document the host records it under, not the
  frame that submitted); a popup is never opened; (a7) `webshot` lays
  frames out at its end only (its geometry hooks do not answer for a
  frame; it fetches a frame's pictures whole, without the store); (a8)
  frames nest four views deep on the screen and load eight documents
  deep;
  (b) a relayed page's (stage 12) frames are its top document's
  at the window's broker, as before: no frame records there; (c) a
  frame's `storage` events, `BroadcastChannel` (a stub), an
  `ArrayBuffer` transferred by copy, `messageerror` never fired; (d)
  ~~`allow-forms`/`allow-popups` kept but nothing in a frame submits or
  opens~~ (`allow-forms` enforced since 2026-12-20, frames submit;
  `allow-popups` has nothing to allow); Permissions Policy (`allow`)
  ignored; ~~`loading="lazy"` frames load at once~~ (2026-12-21: they
  wait to be within a screen above to two below their document's view;
  a script touching `contentWindow` loads one at once); (e) the page's own `document.referrer` is empty (the
  window does not tell the page what referred it); (f) `document.domain`
  setting is accepted and changes nothing (origin-keyed); (g) a canvas
  draws nothing (`getContext` is null, `toDataURL` "data:,"); (h) a
  frame navigation is read whole before the frame's scripts run, as the
  page's own subresource fetches were: it waits in the page's turn.
- **The DOM-and-script layer against WPT, what still fails (2026-12-17;
  DESIGN, "WPT's script tests on the host").** `zig build wpt` passes
  49,824 of 71,181 subtests over thirteen directories with no crash or
  hang (43,888 of 57,144 until the round of 2026-12-17's evening: an
  XMLSerializer, scroll events, two bookkeeping-heap leaks gone; 49,719
  before attribute nodes, which let more files' setups run) (floors in `tools/testdata/web/wpt-testharness.txt`). Left, by
  the feature each needs, with its failing subtests: **XML documents and
  namespaces** — an XML parser (`.xhtml` tests skipped, 53 files; XML
  and XHTML documents loaded in frames), prefixed elements and
  attributes in a namespace (`setAttributeNS` with one is refused),
  `createDocument` content types, `XMLSerializer`'s well-formedness
  checks and namespace prefixes (the prelude's serializes an HTML
  tree, 2026-12-17; ~1,550 in dom/nodes and domparsing); **documents a script makes are never freed**
  (`createHTMLDocument`, `new Document`, `DOMParser`: their arenas live
  as long as the page; the Range-mutations files make four a test and
  fill the 64 MB bookkeeping heap — 9 dom/ranges files incomplete; a
  site that parses many snippets would too); ~~attribute nodes and
  NamedNodeMap~~ (built 2026-12-17, DESIGN "Streams, attribute nodes";
  what those files still fail is **attributes in a namespace**: the
  store matches an attribute by its local name and `setAttributeNS`
  with a namespace is refused, ~300 in dom/nodes); **live,
  indexed collections** (`classList[0]`, an HTMLCollection is an array
  here; dom/collections 40, Element-classlist 55); **a custom element
  registry per frame realm and node identity across documents**
  (adoption copies the nodes, so `adoptedCallback` and a frame's
  `customElements` tests fail, ~180, and define.html's 50 run in an
  iframe); **customized built-ins** (`is=`, ~380); **scoped custom
  element registries** (`new CustomElementRegistry`, ~320);
  **ElementInternals and form-associated custom elements** (~85);
  **`moveBefore`** (~115); ~~`unhandledrejection`~~ (fired since 2026-12-17); **layout in the runner** (`elementFromPoint`, offsets,
  `caretPositionFromPoint`, ~100: the runner has no layout); the
  **streaming and positional HTML insertion proposals**
  (`domparsing/tentative`, ~1,050) and **`<template for>`** partial
  updates (~490), both proposals; timestamps are not coarsened to 5 µs;
  `document.open()` on the page's own document stays refused (a page
  is never blown away here).
- **Fidelity against Chrome, measured (2026-12-15; DESIGN, "A
  reference browser was on the machine all day" and "Fidelity against
  Chrome, the first list worked down").** `tools/webref` compares
  moss's layout with headless Chrome's over the same cached bytes, on
  the portal (1900×1000; closed, opened, opened-then-closed, light and
  dark), the Main Page (1920×900, 1000×900) and Google (1900×900).
  Rerun it after each fix; the list should shrink. Fixed from its first
  list: ~~floats in a new formatting context~~ (any root, inline content
  too; flex containers and items are roots; floats count in
  shrink-to-fit widths); ~~`::before`/`::after`~~ (built: boxes, cascade,
  `getComputedStyle`; not built: `::marker`, `::first-line`,
  `::first-letter`, `::selection`, `content: url()`, counters other
  than `list-item`, which read 0); ~~percentage height of
  `body`~~ (and the document as tall as its content past it); ~~margins
  at the root and `overflow` on `body`~~; ~~static position~~ (block,
  inline, flex); ~~the 24 px gap~~ (margins through empty first
  children, and through a grid item: not a grid property);
  ~~lines beside a float~~ (the same margin fault, 8 px); ~~multicol
  balancing~~ (it agreed; a break after a dash was missing); ~~an inline
  holding blocks has no box~~; ~~a dropdown 64 px narrow~~
  (`width: max-content`); ~~the banner's scale and rotation~~ (the
  geometry dump's, for an unrendered element; and `noscript` is not
  rendered with scripting on). Measured after (structural causes,
  height difference): portal 2, −12 px (7, −41 to −65 before; 0 with
  `--same-fonts`); Main Page 1920 14, +15 (16, +71); 1000 9, +8 (13,
  +120); Google 5, 0, nothing absent. What remains, ranked:
  1. **Picture fallback**: `#footer-icons` is 98 px wide for Chrome's
     423 because its two pictures are not in the cache and Chrome
     draws a missing image's `alt` text inline (204 px each); moss
     draws nothing. Its float layout now agrees.
  2. **Text**: in moss's faces words measure 1–2 px wider or narrower,
     so lists wrap differently (the portal's language lists, one item
     a list; the Main Page's hlists, a line more) — the font work's.
  3. **Flex rows 6–10 px apart** (`#sister-projects-list`), not yet
     reduced.
  4. **Small**: tables 3 px narrower (`#mwJQ`; Google's search table
     4 px), `#simpleSearch` 3 px, `.mw-footer-container` 7.5 px taller,
     `a.mw-logo` 4 px.
  Not measurable here, still open below: CSS `filter` (built
  2026-12-18 but for `url()` references; 6 elements in
  the dark portal), the Persian glyphs, hit testing by depth, dotted
  outlines.

- **Web engine residuals from Wikipedia's portal (2026-12-15; DESIGN,
  "Wikipedia's portal, lower half").** Fixed that round: positioned
  inlines in the layer, `outline`, a float's `clear`, transparent text,
  SVG clip paths, hit testing past `visibility` and overflow clips.
  Still open, each seen on that page: CSS `filter: url()` (the
  functions are built, 2026-12-18; the dark sheet's
  `filter: url(data:…#filter)` inverts the wordmark and the Wikimedia
  logo; they stay black); a hit test by box depth
  rather than paint order, with no `pointer-events` and no transforms;
  `objectBoundingBox` clip paths in `lib/svg`; a transition's
  transform lists past eight functions (they switch) and a `matrix()`
  to or from none (it switches: no decomposition); transitions of
  `visibility` (it switches at once, so a collapsing list vanishes
  before its height animates) and of the outline; dotted and dashed
  outlines draw solid. The portal's Arabic-script, Hebrew and Brahmic
  names (فارسی among them) are boxes until the world-scripts arc's
  stages 2 and 3 (below); its faces ship since 2026-12-15.
  Unresolved: the board still showed en.wikipedia.org's Main Page off
  its centred column after 6182453, and the host does not reproduce it
  under any viewport, zoom, appearance or script setting tried (DESIGN,
  same entry); it wants the Pi's screendump and log, or today's page.

- **Multi-column layout residuals (2026-12-15; DESIGN, "Multi-column
  layout").** Built by laying the content out once in a strip at the
  column width and moving lines and boxes into balanced columns. Not
  built: true fragmentation *inside* a box the walk does not enter — a
  nested multicol, a table, a flex or grid container, an overflow box,
  a float or a picture taller than a column overflows its column
  instead of continuing in the next; `column-span: all` deeper than a
  child of the container; the `orphans`/`widows` properties (2 each is
  applied, not read); `column-fill: balance-all` (as `balance`);
  per-piece client rects (`getClientRects` of a broken box is its
  union); rounded corners on a broken box's pieces; horizontal
  scrolling to overflow columns; and a WPT `css-multicol` subset to
  measure all this against (not fetched).

- **A web browser** (arc planned 2026-09-18; the decision row "The web"
  in the table above). The next application, and the largest arc here:
  an engine that powers the shell (`fetch` a site, parse it, pull the
  links out), a `wget`-shaped tool, a headless render, and a windowed
  browser with tabs — CSS, then JavaScript — safe, reasonably fast,
  standards-compliant, and shaped like the rest of the OS. Sizing,
  honestly: the tree is ~84k lines after eighteen days; a browser that
  renders the real web is of that order again, most of it in two
  libraries (layout, the JavaScript engine). So the arc is cut into
  stages that each leave something usable and drilled, in the order a
  user would miss them, and nothing below is a promise of a date.
  - **Why it fits, and the three decisions taken up front.** (a) *The
    engine is libraries; execution is a domain.* Everything that
    understands the web is a pure Zig library under `lib/web/` and
    `lib/js/` — allocation-explicit, freestanding-safe, host-tested like
    `lib/font` and `lib/tls` — and the only place untrusted content
    *runs* is a **page domain**, a spawned `webpage` program whose whole
    manifest is one channel and one pixel buffer. This is the same split
    that made TLS, fonts and the language buildable here, and it is the
    safety story in one sentence: a page's script can do exactly what
    the page domain can, which is ask its broker for bytes. (b) *A
    broker owns the network.* A page never holds a network view. It
    asks a **fetch broker** over its channel — for the Web app, the
    session's `webfetch` unit (the clipsvc shape: one per session,
    per-client badges), which holds the net view, the trust roots, the
    HTTP pool, the cache, the cookie jar and the policy (schemes, mixed
    content, redirect bounds, size caps, an admin allowlist); for a
    headless render from a script, the calling `mshrun` itself serves
    the same protocol with its own `fetch`. Because the broker is a
    channel, it is interposable: an auditing proxy, a filtering proxy, a
    kiosk that reaches one site — each is a unit-file line, the
    interposition invariant at work. (c) *Pixels are the boundary.* A
    page domain paints its viewport into a badged shared buffer its host
    granted, and commits damage rects over the channel; the host blits
    the buffer inside the page rect and nowhere else. The chrome — URL
    bar, lock, tab strip — is the host's pixels, so a page cannot spoof
    it; the compositor is unchanged (no nested surfaces); a remote page
    domain is the same buffer over the bulk transport. A display list
    is the fabric optimization for later, if measured.
  - **Invariants (locked):** (1) *no parser in a shared service.* Bytes
    from the net are decoded — HTML, CSS, images, fonts — inside the
    page domain that asked for them; a hostile font or PNG can only kill
    its own page. `fontsvc` stays system-wide and never sees a web font;
    `lib/font` links into `webpage` for `@font-face`. (2) *Parsers in
    process, execution in a domain.* `html-parse`, `html-select`,
    `url-parse` run in the caller's process as `from-json` does —
    bounded by its arena and budget, fuzzed on the host; anything that
    lays out a page or runs a script (`web-render`, `web-eval`, a tab)
    is a page domain. (3) *A tab is a `page` leaf.* The mshl app never
    holds a domain handle: the runtime spawns a page domain when a
    `page` leaf with a new id appears in the tree and tears it down
    when the leaf is gone — lifetime is declarative, like scroll slots,
    so a closed tab is a dead domain and the browser's exit takes every
    page with it (teardown is transitive; the leak bar holds per page).
    (4) *Let it crash.* A page that faults or hangs is killed by the
    kernel (one over its budget is refused the memory, an error it can
    handle, and dies only for touching memory it never committed: the
    memory decision, 2026-12-20); the tab shows "the page crashed" and
    a reload button; the browser, the broker and the other tabs are
    untouched — drilled, not assumed. (5) *Compliance is measured.* Each
    library's host test runs the public corpus and prints its pass
    count, asserted non-decreasing; the numbers are recorded in DESIGN
    when a stage lands, as the font formats were. (6) *JavaScript is
    ours, and off until it lands.* No C runtime, no vendored engine: a
    parser, a bytecode compiler, a VM and a precise tracing collector
    confined to the engine's own heap (the one tracing GC in the tree —
    JavaScript needs cycles; the language does not). Until then a site
    is what its HTML and CSS say, which is already most of the web
    worth reading.
  - **The seam.** `shared/web.zig`: `PageReq` (load, navigate, resize,
    scroll, pointer, key, wheel, tick, find, select, stop) and the
    page's events back (`title`, `url`, `load` state, `favicon` later,
    a hit on a link, `crashed` by peer death); `BrokerReq` (open a
    resource by URL with the requesting origin, read the next chunk,
    cancel; cookie get/set for an origin; storage get/set per origin,
    quota'd). Both typed, both fabric-shippable (data and a buffer, the
    session-buffer idiom). The runtime's `page` leaf is the only new
    widget the toolkit needs; the browser is the first customer of
    client-defined menus (the "Menu extensions" item).
  - **Stages, each with its exit criterion.** Stages 1–4 are libraries
    with shell commands — the "engine for CLI use" the arc asks for
    first; 5–7 are the window; 8–9 breadth; 10–11 scripts; 12 the
    fabric. Track F runs beside them.
    - **(0) Fixtures and the wire.** ✅ (landed 2026-09-18) The corpora
      vendored under `tools/testdata/web/` at pinned commits with their
      licences — html5lib-tests at the last commit still carrying
      `tree-construction/` (the suite moved to WPT four days later), the
      WPT URL data, css-parsing-tests; the test262 slice and the reftest
      subsets wait for the stages that read them. The `webfix` and
      `webfix-tls` units: `mshrun` + `http-serve` over loopback on 8080,
      and over `tls-listen` on 8443 presenting a `www.moss.test`
      certificate the test root signed (the zone already says `www` is
      `::1`), serving `boot/web/` through a read-only view of just that
      directory and an explicit page table. The `web` drill fetches a
      page plain, a page over TLS verified against the assets roots, and
      a 404, then ends the boot. `shared/web.zig` was left for its first
      consumer (stage 5): a wire type with no caller is an API nobody has
      checked. Three things it found, none of them in the web: (a) the
      filesystem service indexed the first **40** archive entries
      (`max_boot`) of the 238 the archive carries — init reads the archive
      itself, so only a view under `boot/` ever saw the truncation (`fs:
      boot/web` was refused; `ls boot/conf/units` listed a sixth of them);
      256 now, and an overflow is logged. (b) `fetch https://` called from
      inside a script *function* overflowed the 256K user stack in the
      certificate's ECDSA parse (the handshake alone needs >120K). A 512K
      stack for every domain failed eight drills — every budget sized to
      the old stack — so the stack is the image's to declare (the
      header's unused `version` word is `stack_pages`; msh and mshrun ask
      for 512K, nothing else moved), the budgets that host mshrun (3.6 MB
      of image) are 8 MB (workers, the fabric's remote stage, the default
      unit budget) and the shells that host five workers at once are
      32 MB (were 24), the fault log names an abort just under the stack
      base as an overflow, and the spawn-refusal dump prints the child's
      own request beside the parent chain. (c) a `file:`/`secret:` give
      is copied through the unit's shared buffer, so a unit that takes a
      certificate needs `{ tag: buf, shm: 1 }` — the TLS fixture would
      not wire until it had one.
    - **(1) URL, encoding, and a `fetch` that grows up.** ✅ (landed
      2026-09-18) `lib/web/url.zig`: the WHATWG basic URL parser as the
      spec's state machine (special and opaque schemes, the file quirks,
      IPv4's numeric forms, IPv6 with compression, the percent-encode
      sets, punycode for non-ASCII labels), the serializer, the origin
      and the getters; **875 of the WPT corpus's 893 entries agree**, the
      rest needing the UTS46 mapping (non-Latin case folding), not
      built; the floor is asserted so a change cannot lose one.
      `lib/web/encoding.zig`: labels, the BOM, a Content-Type's charset,
      the HTML prescan for `<meta charset>`, and decoding of UTF-8,
      windows-1252 and UTF-16 to UTF-8 (the other legacy encodings
      answer null rather than guess). `fetch` follows redirects
      (`follow`, ten by default or `false`; a 303 or a redirected POST
      becomes a GET, a change of origin drops the credentials, `url` and
      `redirects` in the answer), asks for gzip and deflate and inflates
      them (`decode`; br waits for a brotli decoder with a growable
      output), streams a body into a file (`to: PATH` — the head in
      memory and nothing more, an incremental dechunker for chunked
      bodies), takes `max` and `timeout`, and does HEAD. `http-serve`
      answers HEAD with the head alone and streams a file body
      (`body: { file, repeat }`) from the view in 32 KB reads.
      `lib/msh/web.msh` is the wget, three lines each over `fetch`:
      `save URL PATH`, `head URL`, `text URL` (a module, since a run
      argument is 24 bytes and a URL is not). The `web` drill: a
      three-hop chain of three kinds and an unfollowed 301, a gzip body
      inflated and shown raw, HEAD's Content-Length against `stat`,
      index.html × 8192 (3.3 MB) streamed plain and over TLS into a
      16 MB unit and refused whole, and the module. Not built, said so:
      the URL setters, IDNA display, `br`, resuming a download by range.
    - **(2) HTML for the shell.** ✅ (landed 2026-09-18) `lib/web/
      tokenizer.zig`, the standard's tokenizer state by state (the
      generated `entities.zig` holds the 2231 named character references;
      characters go out as runs the tree builder cuts), and `lib/web/
      html.zig`, the tree construction in full — every insertion mode,
      the adoption agency, foster parenting, templates, foreign content
      with its case and attribute adjustments, the fragment case, and
      the 2025 select rules (there is no "in select" mode any more; a
      `selectedcontent` mirrors its select's chosen option) — into
      `lib/web/dom.zig`, an arena DOM addressed by index. **7028 of 7028
      tokenizer runs and 1791 of 1791 tree-construction cases agree**
      with the html5lib corpus (four tokenizer cases with lone surrogates
      cannot be UTF-8 and are skipped); both floors are asserted.
      `lib/web/selectors.zig` matches Selectors Level 3 and the useful
      Level 4 (`:is`, `:not`, `:has`, `:nth-child`, every attribute
      operator with `i`) right to left over the DOM, and `lib/web/text.zig`
      is the readable text of a page. Commands, in `user/webcmds.zig`,
      for both shells: `html-parse` (the DOM as data — `{ tag, attrs,
      children }`, `{ text }`, `{ comment }`, `{ doctype }`), `html-select
      SELECTOR` (an `ok` list of matching subtrees, or `err` for a bad
      selector), `html-text`; each takes markup or a parsed tree, by
      argument or through the pipe. The `web` drill fetches the fixture,
      selects its title and its links, extracts its text, and has a bad
      selector refused. Found on the way: mshrun crossed the 1.5 MB
      program stage (512 pages now, and a refused image says why —
      "larger than the program stage" read as "image missing" for an
      hour); and, under the parallel gate, the fixture server stalled
      after the client refused the 3 MB body and closed — the stack
      answered nothing for segments to a socket that had finished
      lingering, so the server retransmitted into silence and every
      request after it timed out; netsvc now answers such a segment
      with a reset (RFC 793), and the sender fails at once. Not built,
      said so: `:lang()`, namespaces and the user-action pseudo-classes
      in selectors; the UTS46 table for domains stays the URL parser's
      gap.
    - **(3) CSS.** ✅ (landed 2026-09-18) `lib/web/css.zig`: Syntax Level 3
      — the tokenizer and every entry point (a stylesheet, a rule list,
      one rule, one declaration, a declaration list, the nesting-era
      block contents, component values) with the standard's recovery;
      **135 of css-parsing-tests' 149 cases agree** (the rest want the
      pre-standard match tokens and lone-declaration whitespace).
      `lib/web/color.zig`: the named colours, hex, `rgb()`, `hsl()`,
      `hwb()` in both syntaxes, serialized as Level 4 says — **1782 of
      1822** colour cases (forty grey `hwb()` values round the other
      way). `lib/web/media.zig`: media query lists — types, `not`/`only`/
      `and`/`or`, width and height with `min-`/`max-` and the range
      syntax, orientation, `prefers-color-scheme` and `prefers-contrast`
      from the session's appearance axes, hover and pointer — against an
      `Env`. `lib/web/style.zig`: the cascade — sheets parsed into rules
      with each complex selector's specificity and longhand declarations
      (shorthands `margin`, `padding`, `border` and its sides, `background`
      (its colour), `font`, `list-style`, `overflow`, `text-decoration`,
      `inset` expanded, invalid values dropped at parse time so they never
      shadow a lesser rule), `@media` flattened and `@supports` checked,
      the winner per property by importance and origin, specificity, then
      order with the `style` attribute last, `inherit`/`initial`/`unset`,
      computed values (`em`, `rem`, `%` of font size, viewport units,
      absolute units; relative weights and sizes) for the fifty-odd
      properties a block-and-inline layout and its painter need; the
      user-agent sheet from the HTML Standard's rendering section. In the
      shell: `html-style SELECTOR` (the computed style of matching
      elements as records) and `css-parse` (a stylesheet as data); the
      selector engine gained `:where()` and specificity. Lessons: a
      parser's allocation churn (a list grown per character, a token list
      doubled in an arena, a block re-tokenized from its text) cost three
      times its data and ran the interpreter's line heap dry — names and
      strings are source slices now, lists are pre-sized, blocks parse from
      their values, and the shell parses the user-agent sheet once. Not
      built, said so: `calc()`, `@import` fetching, `lab()` and the
      wide-gamut colours, the user origin.
    - ✅ **(4) Layout and paint, on the host** (2026-09-18).
      `lib/web/layout.zig`: the box tree (blocks, inline boxes, text
      runs, anonymous blocks around inline runs, a block inside an
      inline splitting it as §9.2.1.1 says, list markers) and CSS 2.1's
      visual formatting model — widths from the containing block with
      `auto` margins, margin collapsing between siblings and through
      empty parents, floats with `clear` and the rules that keep a later
      float below or right of an earlier one, block formatting context
      roots, shrink-to-fit from min/max-content widths, line boxes
      filled greedily at spaces with `white-space` processing, inline
      padding and borders across lines, atomic inlines and replaced
      boxes as sized rectangles, `vertical-align`, `text-align`
      including `justify`, `text-indent`, `overflow` clipping, relative
      and absolute positioning laid out last. Text is measured through
      a `Fonts` vtable: the page domain will hand it its typefaces, the
      host tests use `FixedFonts` (a cell half the size wide, a solid
      block inset a pixel), so every reftest is a test of layout alone.
      `lib/web/paint.zig` paints into `ui.Canvas` in the spec's order,
      positioned boxes around the flow by `z-index`, translated by a
      scroll offset. Host **reftests** under `tools/testdata/web/reftests`
      (17 pairs; the count is printed and all must agree): the WPT
      model, and Acid1 — the W3C page byte for byte against a reference
      whose every box is placed by hand at the coordinates CSS 1 gives
      it, worked out on paper; it agrees to the pixel. Acid1 found three
      real bugs: `em` border widths resolved against the initial 16px
      font (the body's `.5em` border came out 8px and pushed the
      right-floated `dd` a row down); anonymous blocks copied their
      parent's whole style, padding and `position` included, so an
      inline run inside an absolutely positioned box was itself
      "absolute" and never laid out; and a block inside an inline had
      been an inline-block "for simplicity", which put two paragraphs on
      one line. Two more from the pairs: text boxes carry their parent's
      style, so a `position: absolute` span's text counted as out of
      flow and vanished (the box's kind now decides), and a float
      between two blocks was wrapped in an anonymous block that then
      "collapsed through" and dropped it. Not built, said so: tables
      beyond block rows, flex and grid, bidi and shaping, hyphenation,
      the UAX #14 classes beyond spaces, `overflow: scroll` inside a
      box, images (stage 8).
    - ✅ **(5) The page domain and the broker** (2026-09-18).
      `shared/web.zig` is the seam, shaped by the kernel's IPC: a page
      holds one badged *calling* end of its host's channel and nothing
      else, so every message is the page's call and the host's reply —
      the page asks for its data buffer, its viewport pixels and a pack
      of font files, then for the `next` command (which the host parks
      until it has one), opens and reads resources by URL through the
      host, and reports events (`title`, `url`, `load`, `commit`,
      `hover`, `extent`, `dumped`). `user/webpage.zig` is the domain:
      a 20 MB arena reset per navigation, `lib/font` over the packed
      faces with a bounded glyph cache (no font service, as locked),
      the parser, cascade, layout and painter of stages 2–4, a hit test
      for links, scrolling by repaint. `user/webhost.zig` is the host
      and broker in one module: spawn (a minted badge per page, the
      buffers granted on the page's first calls), a `step` that serves
      one message and tells the program what it was, commands queued
      and answered by reply token, and the broker — one connection per
      open, redirects followed here, `http`/`https` only, no content
      coding asked for, a 24 MB cap, a 10 s stall limit; no cache, no
      cookie jar, no pool yet (they come with the window that needs
      them, stages 6–7, with the session's `webfetch` unit). Two hosts
      use it: `webpagecli`, the drill's native client, and `mshrun`'s
      `web-render URL`, which returns `{ url, title, dom }`. The
      `webpage` drill: load, the heading's colour found in the pixels,
      scroll, the link found by hovering down the strip, the click's
      second page with its title and URL, the document read back; a
      second page sent after a 23.8 MB resource dies of its arena
      (logged, `client_dead` to the host) while the first still
      scrolls; the leak bar. Three things it found: (a) the kernel's
      spawn path granted a channel end with badge 0, dropping the badge
      minted on it — the manifest had the field, init's path used it,
      the syscall never filled it (fixed; a host now hears a spawned
      child under its badge); (b) a channel side whose last cap goes is
      closed for good, so a host must keep its own unbadged calling end
      until teardown, not drop it after creating the channel; (c) with
      one caller parked on a deferred reply, a reply without a token
      answers the wrong caller — every reply names its token. Honest
      differences from the plan: memory exhaustion is the page's own
      arena refusing (a program's memory here is its image's static
      size, charged at spawn), not a kernel kill, and the drill checks
      that; scrolling repaints the viewport rather than shifting it;
      `webfetch` as a session unit, its cache, cookies and policy, wait
      for the window. One more thing the gate found: the host's static
      buffers grew every `mshrun` by 220 KB, and the shells that hold
      five workers at once had 1 MB of headroom in their 32 MB — the
      shell drill's `run` was refused by 38 KB; those four budgets are
      40 MB now (the kernel admits a spawn when the child's image and
      stack fit the parent's remaining budget, not its declared limit).
    - ✅ **(6) The window: Web** (2026-09-18). The runtime's `page`
      leaf (`user/guipage.zig` + arms in `guicmds.zig`): `{ kind:
      "page", id, url, nav, visible, h, grow }` spawns a page domain
      the first time its id is seen, navigates it when `url` or the
      `nav` nonce changes, gives it a pixel buffer the size of its rect
      while visible and takes it back when hidden (the document stays,
      the pixels go), blits inside the rect and nowhere else, routes
      the pointer, wheel and keys inside the rect to the page, and
      reaps the domain when the leaf leaves the tree — the scroll-slot
      lifetime, so a closed tab is a dead domain and the window's exit
      takes every page. The pages are served on a thread (the GUI loop
      blocks on the compositor, and a blocked `call` cannot be
      interrupted); the loop ticks every 40 ms while a page lives, to
      blit commits and hand queued page events to `update` as `{ id,
      kind: title | url | load | hover | crashed | unavailable, text,
      code }`. `boot/scripts/browser.msh`, unit `browser` (`app: { name:
      "Web", dock: true }`): the tab strip, an address field, Reload,
      Go, New Tab, Close Tab (the script strip has no close glyph), a
      status line with the verdict (`https` means the broker verified
      the certificate against the trust roots; there is no unverified
      TLS). The seam grew `resize`; sessions grew an `assets` cap (the
      tier itself, read-only, forwarded by the session manager: a
      session's view is its home, so neither roots nor fonts were
      reachable from an app before); the language lets `+` join lists
      and tables (a view's mapped children beside literal ones); the
      shells' budgets are 160 MB per session and 192 MB to host one.
      The `browser` drill: the desktop, signed in as alice; Web from the
      dock; the fixture over loopback TLS in the first tab, the
      heading's colour found in the page's rect of a screendump; a
      second tab typed a URL for a page that paints a fake address bar,
      which stays inside the page's rect while the real bar above is
      untouched; Close Tab reaps its domain; the close dot ends the
      window and its page; log out; the leak bar. Found on the way: the
      page host was wired before the assets view was taken (fonts came
      from the wrong view — every glyph a block); the glyph baseline
      sign (the toolkit adds a glyph's `top`, negative above the line);
      a hidden leaf still costs its column a gap (the pages share a
      gap-less column); `children:` takes only a list. Not built, said
      so: back/forward/stop (stage 7), `spawn-program` in `progload`
      (the host stages the one image it needs), client-defined menus
      (the generic window menu for now), a fresh buffer in the same step
      as a window resize (the page follows on the next render).
    - ✅ **(7) Using it** (2026-09-18). Forms in the page domain: the
      painter draws the controls itself (text and password fields, check
      boxes and radios, buttons, selects, text areas — no toolkit reaches
      into a page), the page keeps a focused element (Tab and Shift-Tab
      walk links and controls in document order, a click focuses what
      takes focus, Escape hands focus back to the chrome), typing edits
      a field's `value` in the DOM, Space and a click toggle a box or
      pick a radio, a click on a select cycles its options, Enter in a
      field or a submit button submits: the form's successful controls
      form-urlencoded, sent as a GET query or a POST body through the
      broker (a redirected POST is followed as a GET). The page reports
      what it focused (kind and rect), so a drill can find a field.
      Find: matches across the laid-out text, highlighted, the shown one
      scrolled to, the count reported. Selection: a drag selects text
      by fragments and reports it; Copy in the window puts the page's
      selection on the session clipboard. Text zoom (`+`/`-`, seeded
      from the user's font scale and following it) as the root font
      size; the session's appearance (dark, high contrast) reaches the
      page's media queries. Downloads: a resource that is not a document
      is left unread and reported, the app fetches it over its own view
      of the network and `save-as` opens the Save dialog — a download is
      the user's grant in the picker, never a write to the home by the
      app — and answers with the name the user chose. History: Back
      and Forward per tab, every URL appended to `state/browser/
      history.msh`; bookmarks as data in `bookmarks.msh`, a Bookmarks
      list that navigates. A Site panel: the origin, the page domain
      alive or not, its memory against its budget, and what it holds.
      Three host commands: `save-as NAME DATA`, `page-info ID`, and
      `log TEXT` (a line from inside `update`, where `echo` waits for
      the window). The `browser` drill grew: the form filled from the
      keyboard and submitted with exactly the expected query, the page
      bookmarked, a word found, zoom and the Site panel, a download
      saved through the picker under the typed name. Found on the way:
      the DOM keeps the slices it is given and a relayout reset the
      arena under later edits (the page has two arenas now, the
      document's and the layout's); the host's four-deep command queue
      dropped keys silently (sixty-four, and a drop is logged); the app
      reloading a page whose final URL it had merely adopted; page
      events arriving one per tick, which a drill must wait out. Not
      built, said so: a select's popup (it cycles), cookies (the Site
      panel says so), forced colours beyond the media query, binary
      downloads (the picker saves UTF-8 text; closed 2026-12-13, "Any
      bytes, and a notice out of sight"), a `sessionfont` push mid-session (the
      zoom follows the scale at each render), Escape's return to the
      chrome lands on the first widget.
    - ✅ **(8) Images and web fonts** (2026-09-18). `lib/image.zig`:
      PNG (every colour type and depth, palettes, tRNS, Adam7, over std
      flate), GIF (LZW, interlace, the transparent index; the first
      frame), JPEG (baseline and progressive, restart markers, chroma
      upsampled linearly) into one `Image{w,h,rgba}`; `sniff` by magic
      bytes, `decode` refuses a truncated or foreign file. The corpus is
      ours: `tools/mkimages.sh` writes 29 files with ImageMagick and
      their `.rgba` references (JPEG within a tolerance of 12), and the
      host test decodes every one. The layout gets an `Images` provider
      (a `Bitmap` per `img` node, or its declared size while the bytes
      are not there) and each `Font` its computed family list; the
      painter blits a picture, nearest and alpha-blended. In the page:
      `@font-face` rules collected by the cascade (`Sheet.font_faces`),
      each face fetched through the broker on load, WOFF and WOFF2
      inflated to SFNT (`font.toSfnt`, the size from the header), parsed
      by `lib/font` and picked by family name before the packed
      generics — a page's text really is set in its web font, and it
      says so the first time a glyph of it is drawn; pictures fetched
      lazily for the `img`s laid out near the viewport (a screen either
      side, on load and on scroll), capped at 64 pictures, 6 MB decoded
      and 2 MB a file, with a relayout when a decoded size differs from
      the declared one. The `browser` drill loads a fixture page with a
      web font and four pictures (PNG, baseline and progressive JPEG,
      GIF) and counts their colours in a screendump. Found on the way:
      a font-family list starting with a quoted name (`"Plex Serif",
      serif`) was rejected whole by the cascade, so the paragraph was
      sans; the GUI runtime's render scratch was an arena over the box
      pool it shares with the state snapshots, and a fragmented pool
      refused a 22 KB run with most of its chunks free — the scratch is
      a static buffer of its own now, and a pool refusal is logged with
      the run it wanted and the run it had; and the page serving
      thread's 64 KB stack was a third of what its TLS fetches need, so
      the first https page overflowed it into whatever the linker
      placed below (once that allocator: an "unreachable" in a resize
      whose bounds were garbage) — 512 KB, painted so the high-water
      mark is logged at the window's close, a canary that ends the
      program instead of running on corrupt statics, and `mshrun`'s
      panic line now carries the fault address and a walk of the frame
      chain for `objdump`. The two thread stacks' worth of static memory
      that added to `mshrun` (charged to every mshrun, and the shells'
      worker hosts are budgeted to the edge: two gate drills refused a
      worker) was paid for by shrinking the web host: a queued command
      no longer carries a 2 KB URL buffer each (one slot per page for
      the queued load and one for the find, a newer one superseding),
      which took 1 MB off the image. Not built, said so: SVG, WebP, animated GIF
      (the first frame), `srcset`/`picture`, a bytes save in the picker
      (closed 2026-12-13), and images in `background-image`.
    - ✅ **First real sites** (2026-09-18, between stages 8 and 9). The
      desktop's Web app could not open a page outside the drills: six
      bugs, none in a stage's own exit test. (1) The network stack, in
      cluster addressing, marked the fabric NIC broadcast-delivery and
      the on-link check claimed *every* destination for it, so the
      desktop's DNS queries and connects went out the hub as broadcasts
      and never through the leased NIC beside it (a capture on the user
      network showed DHCP and nothing else) — on-link is the prefix
      check for every interface now, and a `netroute` oneshot in the
      guishell drill connects to an echo server on the leased network.
      (2) The system's trust roots were the drills' test CA alone
      (`assets/tls/roots.pem`), so every https site was "Cannot open" —
      the seed is the test CA followed by the Mozilla bundle. (3) The
      encoding prescan and the layout's roman numerals kept a
      `threadlocal` scratch: a user program has no thread-local storage,
      and the first real page died of a data abort at a null TLS base —
      caller-owned buffers, and a sharp edge in HACKING. (4) The
      resolver kept the first eight answers, google's eight AAAA
      records, on a lease with no v6 route: it orders the family it can
      route first and alternates. (5) A line's fragments were sliced
      once while the spans appended for its inline boxes grew the same
      list; Wikipedia's front page read a box id out of the freed buffer
      (a host test with four hundred inline boxes on a line reproduces
      it). (6) A 28 MB page could not hold a real site: its pictures
      decoded into the document arena, and its 3900 nodes asked 10 MB
      of an 8 MB layout arena — pictures have a store and a per-picture
      scratch, the layout arena is 12 MB with its lists pre-sized from
      the node count, a page is 44 MB, and the budget chain above it
      (Web 104, session 192, manager 224, init 288, root 352 MB) moved
      with it — and so did the shells' (48 MB, a `run` child 24): the
      kernel charges a child's *image* at spawn, so what binds is the
      parent's room against the image, and `mshrun`'s grew 512 KB past
      the 1.5 MB the shell drill had left; a spawn refused right after a
      child's exit is retried for a second in the shell's `run` and the
      worker spawner, since a reaped child's charge returns late. Also: the broker logs why a connect, a head or a body
      failed; the page's out-of-memory line names the phase and both
      arenas; the page domain's panic line carries the address and the
      frame chain; `mshrun`'s retained-value pool is 1 MB (the browser's
      spec, state and two turn snapshots filled 512 KB on its second
      tab) and its render scratch 256 KB; the home page is a setting (`state/browser/home.msh`,
      blank by default — the fixture home can never load off the
      drill); the address field no longer renumbers on a URL reported
      unchanged; `tools/guidrive.py` drives a headless run-gui over QMP.
      Not built, said so: external stylesheets (`<link rel=stylesheet>`
      is not fetched yet, so a real site paints as its inline styles
      alone — the first item of stage 9), SVG and WebP pictures.
    - ✅ **First real sites, made quick** (2026-09-18). "Incredibly slow"
      was measured before it was touched: the broker logs resolve+
      connect, handshake and head per open and the body's bytes and
      time, the page logs fetch, parse, sheets, fonts, style+layout,
      paint and pictures per load, the resolver one line per lookup.
      Under emulation the first page took 2.8 s and google 1.8 s; the
      first page is 0.9 s now, google 0.5, Wikipedia 2.5 (its pictures
      over five fresh TLS connections). What it was: (1) a lookup asked
      the cluster stack's loopback name server first, which the desktop
      profile does not run, and waited two tries of 500 ms before slirp's
      resolver — a resolver silent through its tries is left alone for
      30 s, lookups start at the first live one, and the wait is 250 ms
      (not one try for loopback: the dot drill's forwarder there answers
      over TLS in 330 ms) — and since 2026-09-24 a resolver at the
      stack's own address is skipped while nothing is bound to 53, so
      the second of silence is never paid (it had been, once per 30 s:
      the user's "ungodly" 1.4 s first resolve); (2) the first packet to the resolver and to
      the gateway was dropped while ARP ran and retried a wait later —
      the lease binds after the boot-time warm-up, so a lease warms its
      gateway's and resolvers' neighbours itself; (3) our TCP never sent
      a window update: the page reads slower than a site sends, the
      receive buffer filled, we advertised 384 bytes, and the sender sat
      in its persist timer for five seconds every time (Wikipedia's body,
      5 s in 2 of 3 loads) — a read that reopens a window under one
      segment ACKs at once; (4) the user-agent sheet (600 ms) and the
      trust roots (400 ms) were parsed on the first page; the page
      parses the sheet at start and the host the roots when it comes up;
      (5) the archive passed the filesystem's 256-entry boot table
      (512 now). Then (2026-09-23, "horrendous" scrolling): a scroll
      moves the rows it keeps and paints the band that came in under a
      clip the painter and the glyph drawer honour; pictures load on
      the host's `idle` (250 ms of quiet), never in the scroll handler;
      queued scrolls add up and pointer moves replace each other
      instead of being dropped; a finished response's connection is
      parked and reused (`Connection: close` had been sent all along),
      retried fresh when the server let it go. Wikipedia's article
      9.4 s → 5.9 s, a wheel notch 45–53 ms with nothing dropped. Then
      (2026-09-24) the reload loop: wikipedia.org → English loaded the
      two pages in turn forever, because the `page` leaf's runtime
      compared the leaf against the URL it had typed rather than the
      one the app adopted from the page (a redirect's), and the app
      takes one page event a tick; a URL the page reports is the
      commanded one once the leaf carries it, and the browser drill
      follows a link after a redirect and watches for a reload. Then
      (2026-09-24) a 1.2 MB article died of its 24 MB region: the
      node, box and fragment lists grew by doubling in bump arenas that
      cannot take back the old buffers (11.6 MB dead in the layout
      alone); they are chunked stores now (`lib/web/store.zig`,
      pointer-stable), attribute lists are adopted from the tokenizer,
      `webshot` page mode is a memory census, and the region is 40 MB
      (page 60, Web 136, session 224, manager 256, init 320, root
      384); the layout arena grows its newest block in place (it grows
      downward and had refused every list growth — the cascade cost
      29 MB on the target, 2 on the host). A review pass the same day
      fixed what three reviewers found (DESIGN, "A review pass") and made
      the hover hit test one pass and the glyph cache a table; a scroll
      band is under 40 ms now. Not done: the host holds its lock through
      a TLS handshake, so the GUI thread's sends wait on the network —
      open the lock around the socket calls; and ✅ the desktop under HVF
      (2026-10-09: `run-gui -Dhvf`, `-Dhvf check` — the "silent" service
      was the GPU and input drivers never acking a level interrupt line;
      DESIGN "The machine itself, ten times faster").
      Then (2026-10-08/09, DESIGN "Performance round") the network's
      two seconds, the tick, the zeroing and the lazy .bss: the first
      page 2663 → 158 ms, the navigation gap 393 → 44, and a page with
      no script never brings the engine up (the fixture's front page
      633 → 42 ms). Still paid, by a page with scripts, under TCG: a
      107 ms setup — interfaces 29, storage proxies 24, prelude 49 —
      real work at TCG's ratio (a probe compile is 4 µs on the host);
      a snapshot of the set-up realm is the lever, or HVF.
      Google (2026-10-09, DESIGN "A page's stack"): the page no longer
      crashes on the results page (the parser's nesting, a megabyte of
      stack with nothing else on it) and no longer flashes on a click
      (two frame buffers), but the results themselves are behind
      Google's bot wall — its scripts navigate to an opaque path that
      answers 404, shown as such. Scripts off for google.com (the
      site switch) gets the basic results. Its search box edits like
      the chrome's fields now (2026-10-09, DESIGN "A field in the
      page"): a blinking caret, the caret from a click, the word from
      a double-click, the Emacs kills, copy/cut/paste through the
      window. Residual: ~~the parser spends
      ~3.3 KB of stack per nested call (`parsePrimary` alone 1.1 KB);
      slimmer frames would raise `max_depth` past 160 without more
      stack~~ — no count since 2026-12-17: the passes check the stack
      itself and chains cost nothing (DESIGN, "A script nests as deep as
      its stack"); a level of parentheses still costs 3.4 KB and a
      nested function 9 KB (aarch64 ReleaseSafe), so slimmer frames
      would still buy depth, and `a = b = c = …` and member and call
      chains still recurse in the compiler (650 B a link, ~1,400 links
      in a page). reCAPTCHA's 861 KB bundle, refused for its nesting on
      the board, had run out of the 32 MB bookkeeping heap compiling on
      the boots before ("out of memory compiling"); whether it now
      compiles there is for the board to say; a textarea edits as one line (its caret and selection
      follow the editor, its text is painted as one run).
    - ✅ *Polish (asked for and landed 2026-09-18):* the Web app's chrome
      buttons are Phosphor glyphs — carets back and forward, a refresh
      arrow, the accent arrow for Go, plus and X for tabs, the bookmark
      pair (the list's count beside its glyph), a magnifier for find and
      the zoom pair, `info` for the site panel — through the toolkit's
      `icon:` + `icon_only:` on a button, which keeps the label as the
      button's name and the ids the drill clicks by. Ten glyphs vendored
      from the pinned Phosphor revision; the icon compiler learned a
      filled circle (`info`'s dot) as the round stroke around a smaller
      one.
    - **(9) Modern layout.** ✅ *External stylesheets* (2026-09-18, the
      stage's first item): the cascade takes a `Loader` and collects
      `<link rel=stylesheet>` (rel as a token list, `alternate` and
      `disabled` skipped, `media` honoured) in document order with
      `<style>`, each sheet's `@import`s fetched and placed before it
      (three deep), a sheet and its `@font-face`s remembering the URL
      their `url()`s resolve against; the page's loader fetches through
      the broker with a per-page cache and, on a theme change, pays no
      network. Wikipedia and google paint with their own sheets. Found
      on the way: Wikipedia's 198 KB bundle needed 13 MB to parse — the
      parser held its token stream three times (blocks as values, then
      re-flattened to tokens for every body) — so the parser has a
      direct mode that parses rule bodies in place from the token
      stream (5 MB for that bundle), and the page parses each sheet
      through the empty layout arena and keeps a deep copy (447 KB) in
      the document's, one sheet at a time (a `Keep` hook; a parent is
      kept before its imports parse); the `list-style` shorthand handed
      the cascade a slice of a stack array, a latent bug the fixtures
      never hit; the parser's lists grow on shared stacks and are copied
      out exact. The browser drill loads a page whose heading, swatch
      and paragraph are styled only by a linked sheet and its import,
      and counts their colours. ✅ *Flexbox* (2026-09-18, Level 1): a
      flex container's children become items (inline elements
      blockified, text runs wrapped, floats ignored, absolutes out of
      flow); base sizes from `flex-basis`, the main size property or
      the content's max-content (a column item's laid-out height);
      single and multi-line with `flex-wrap` and `wrap-reverse`; the
      flexible-lengths algorithm with min/max clamping and the
      automatic minimum (the content's min-content, no larger than the
      specified size); `justify-content` with auto margins absorbing
      the free space first; `align-items`/`align-self` with stretch
      (a row item's height, a column item laid out again at the line's
      width) and `align-content` across lines; `order`; row and column
      gaps; both reverse directions; `flex`, `flex-flow` and `gap`
      shorthands. Baseline alignment is taken as flex-start. Ten
      reftests (27 of 27 agree), and Wikipedia's front page is itself:
      the account links right-aligned, the columns side by side. Found
      on the way: a box pointer held across an append into the box list
      wrote a blockified kind into freed memory and made the tree a
      cycle; and forgetting a re-laid item's fragments by removing them
      shifted every other line's indexes into the list — they are marked
      dead instead. Then the second real sites (2026-09-23, the user's
      Wikipedia and Google): custom properties and `var()` (invalid at
      computed-value time is `unset`), `rem` of the root's size, zoom as
      a device-pixel ratio over every absolute length (it had been text
      zoom), presentational hints, interaction pseudo-classes and
      pseudo-elements parsing (matching nothing), replaced elements
      sized on every layout path, idempotent re-layout of measured
      atomics, nested absolutes, `vertical-align` line heights, buttons
      and controls as styled boxes, a CJK fallback face with fallback
      across faces, synthesized bold; and `zig build webshot`, the host
      renderer the round was debugged with. Then tables (auto layout,
      spans, percentages, anonymous wrappers), quirks mode's table
      resets and line heights, backgrounds (images, gradients, the
      shorthand, sheet-relative urls), `border-radius`, `lib/svg` (SVG
      pictures, sprites, inline `<svg>`), `data:` URLs, placeholders.
      Then grid (Level 1's core), `calc()`/`min()`/`max()`/`clamp()`,
      cascade layers, masks, translations, logical properties, and a
      cascade 50× faster (rule buckets, an ancestor Bloom filter).
      ✅ *Fixed positioning, and Acid2* (2026-10-07): `position: fixed`
      takes the viewport as its containing block, is laid out in
      viewport coordinates and painted without the scroll (a page with
      one repaints whole on a scroll instead of shifting its rows; the
      hit test knows), `background-attachment: fixed` anchors a layer's
      tiles or gradient to the viewport, and an `<object>` whose data is
      not a picture that decoded shows its fallback content. Acid2 is
      fetched like Acid3 (`tools/fetch-acid2.sh`, WPT's copy with its
      pixel-for-pixel CSS reference) and the host harness renders the
      test scrolled to its "Hello World!" anchor on the wrapper's
      400×300 canvas beside the reference, with `data:` pictures
      decoded: it agrees, pixel for pixel, and the test asserts it. What
      it took, each with a vendored reftest: the paint order of CSS 2.1
      Appendix E (every block's background, then the floats, then the
      inline content — an object in a line had been painted under the
      float beside it); `min-height` over `max-height`; margins that
      collapse through an empty block carrying its descendants' bottoms
      (a `-6em` the smile needed), a percentage height against an
      auto-height parent counting as auto, and clearance computed from
      the hypothetical position so it may be negative (§9.5.2); a
      relatively positioned (or translated) child no longer moving the
      flow below it; a float's shrink-to-fit width counting its own
      borders once; an empty block placing its floats by its own width;
      transparent borders painting nothing; a `data:` stylesheet link
      needing no loader; a second colour making a `background`
      declaration invalid; and identifiers serialized with their escapes,
      since a selector is re-parsed from its prelude's text (`\.parser`
      had become a class, `second\ two` two words — the test's "parser
      line" and its second line). ✅ *Sticky,
      scroll containers, and the positioned layer* (2026-10-07): a
      `position: sticky` box stays where the flow put it and is held at
      its `top`/`bottom` inset of its scrollport — the viewport, or the
      nearest scroll container — while its containing block has room,
      the offset computed at paint and at hit-test time from the scroll
      of the moment (`layout.stickyOffset`); an `overflow: scroll`/`auto`
      box scrolls vertically, its offset owned by the page host across
      layouts by node and set on the box after each (`scroll_top`), the
      wheel going to the innermost container under the pointer until it
      reaches its end and to the page after, scripts reading and setting
      `scrollTop` through a host hook, a 6px thumb at the padding box's
      right edge sized by the scrollable extent; absolutely positioned
      boxes paint inside the overflow box that clips them (between them
      and their containing block), scrolled and clipped with it, no
      longer from the global list; and every box's content is a unit
      with a positioned layer — relatively positioned and sticky boxes,
      and the absolutes the unit clips (every unclipped one for the
      root) — sorted by z-index, the negative ones beneath the flow,
      the rest above, ties in tree order (a relative box painted in flow
      order until now, under the sibling after it). Three reftests
      (sticky at scroll 0, a scrolled box's clip and thumb, absolutes
      clipped by an overflow box) and a step of the `webpage` drill (a
      fixture with a container and a sticky header: the wheel over the
      container reaches its tail, the page scrolls after, the header
      sticks and then leaves with its block). Residuals: containers
      scroll vertically only (the painter has one offset axis; a
      horizontal one touches every primitive); `left`/`right` sticky
      likewise; `scrollHeight` is still the client height; a sticky
      inside an inline-block or a float is placed, not held; the
      scrollbar is a thumb without a track or a drag. ✅ *Transforms,
      opacity and clip paths at paint time* (2026-10-07): a box that is
      translucent, transformed beyond a translation, or clipped by a
      shape is a layer (`layout.isLayerBox`): the painter renders its
      subtree into an offscreen buffer twice, over black and over white,
      so each pixel's alpha is the difference, then composites it onto
      the canvas through the transform (every destination pixel mapped
      back through the inverse and sampled at the nearest layer pixel),
      the clip shape and the opacity. `transform` keeps its function
      list when it is more than translations (`scale`, `rotate`, `skew`,
      `matrix`, mixed with translations, composed in order about
      `transform-origin`); pure translations still move the box in
      layout. `clip-path` takes `inset()` (with `round`), `circle()`,
      `ellipse()` and `polygon()`. A layer box is a stacking context:
      it joins its unit's positioned layer by z-index and takes every
      absolutely positioned descendant, whatever the containing block.
      The painter gained its x offset (`Painter.dx`, what the canvas's
      left edge is in document x), so a layer's painter targets a
      buffer the size of the visible part of the box — the memory is
      the page's picture scratch (6 MB), free between pictures; a layer
      past a million pixels paints plainly, without its effect. Five
      reftests (opacity, an absolute inside an opacity box, `scale(2)`,
      `rotate(90deg)` with halves swapped, `inset()`); exact by
      construction, since nearest sampling keeps integer scales and
      quarter turns pixel-perfect. Residuals: nearest sampling (a
      rotation's edges are stairs; bilinear is the next step), a
      shape's edge is not anti-aliased, the hit test ignores transforms,
      `rotateX`/`rotateY`/`matrix3d`/`perspective` are accepted and
      flattened. ✅ *Transitions, animations, and `:hover`* (2026-10-07): `:hover`,
      `:active`, `:focus` and `:focus-within` match from state the host
      keeps on the document (the deepest element under the pointer, the
      pressed one, the focused one); the page restyles when that state
      changes and a sheet's selectors depend on it (`Sheet.interactive`).
      `transition-*` and `animation-*` with their shorthands, `@keyframes`
      collected into the sheets, timing functions (the keywords,
      `cubic-bezier()` by bisection, `steps()`), and `style.interpolate`
      over computed values — lengths, percentages, colours, numbers, the
      translation, a transform list of the same shape — anything else
      switching at the half. The engine (`lib/web/animate.zig`) is pure
      and host-tested: before a restyle it snapshots the elements that
      declare transitions, after one it starts a transition for each
      changed transitionable property (retargeting a running one from
      the value it shows) and an animation for each element naming
      keyframes, and each frame it writes the moment's values into the
      styles as fresh computed values; the page host keeps the clock,
      asking the window for a wake 16 ms out while anything runs and
      restyling on each tick. One element animates one animation; the
      engine holds 48 transitions and 24 animations in fixed slots. The
      `webpage` drill gained a fixture whose box widens on hover over a
      second: the pointer moves onto it, the host ticks the page's
      wakes, and the box is seen part-way and then at its end.
      Found on the device: the engine's slots in the data segment took
      the page image past its staging buffer; a stale styles pointer
      after a layout reset on the load path; a snapshot of the animated
      values restarting every transition each frame (the cascade's own
      values are kept apart now). Residuals: a frame is a whole restyle
      and layout (fine for a box, not a site), no `transitionend`/
      `animationend` events, no `Element.animate`, `:focus` state is the
      page's focus only, a transform from `none` switches at the half.
      ✅ *The exit, measured* (2026-10-07): `tools/fetch-wpt.sh` fetches
      a curated list (`tools/testdata/web/wpt-reftests.txt`, 110 tests)
      of WPT reftests at the Acid pin with the references their
      `rel=match` names (shared ones under `css/reference/` too), the
      test fonts gained the Ahem face (a square per glyph, `p` the
      descender alone, `É` the ascender alone, a space blank), the
      harness reads linked sheets from the test's directory, and `zig
      build test` prints a count per module, never asserted — the number
      is the measurement: **css-transforms 61/64, css-position 8/17,
      css-overflow 4/8** (scripted and `reftest-wait` tests are
      skipped, so the denominators are the static ones). What the first
      run found: the shared XHTML references wrap their sheet in a CDATA
      section the CSS tokenizer swallowed as an unclosed block, so every
      reference painted nothing (stripped now, as an XML parser would);
      a transformed element — a pure translation included
      (`Computed.has_transform`) — is the containing block for its
      absolute and fixed descendants; overflow clips per axis (`clip` on
      one leaves the other visible); a relative box's percentage
      `top`/`bottom` resolve against a definite containing-block height
      and are `auto` against an indefinite one (a `calc()` with a
      percentage too); relatively positioned *inline* boxes move their
      fragments, their atomics and the blocks split out of them (the
      document's parents say which inline a split block came from); and
      `overflow-clip-margin` with its box keywords. What the misses
      need, each named: a static-position fallback for a fixed or
      absolute box without insets, an inline element as a containing
      block for an absolute, the static position inside a flex container
      with centred alignment, `box-shadow`, anti-aliased rotation (the
      fuzzy 30° test), `inline-table`, a translated inline-block, and
      relative positioning of table rows. Shaping and bidi for the
      scripts that need them stay deferred behind Latin, Greek and
      Cyrillic, as decided. Stage 9 is complete.
    - **(10) JavaScript, the engine** (decision row "JavaScript",
      2026-09-24). `lib/js/`, in stages, each with its test262 numbers
      and a DESIGN entry: (a) lexer, parser and AST for ES2023 — ASI,
      regex and template literals through the parser's goal symbols,
      classes with fields and private names, destructuring, modules,
      optional chaining, `??`, top-level await — measured as every
      test262 language file parsing and every `negative: parse` file
      refused; (b) the bytecode compiler (closures resolved to captured
      slots at compile time), the register VM over NaN-boxed values,
      hidden classes with inline caches, the generational precise
      collector, and the core builtins — Object, Function, Array,
      String (ropes, interned keys, Latin-1/UTF-16), Number, Boolean,
      Symbol, Math, JSON, Error — with `js`, the host runner test262 is
      driven by; (c) generators, iterators, Map/Set/Weak*, Promise and
      the job queue, async, modules; (d) RegExp as our own compiled
      backtracker with a step budget, Date over `lib/civil`, Proxy and
      Reflect, the Intl a page actually calls over `lib/locale`; (e)
      the embedding: `web-eval` in a page domain, `jsrun` with a
      domain's capabilities as modules, quickening, the `bench` row
      (Richards, DeltaBlue, Crypto on host and target). No JIT — see
      the decision row. *Exit:* test262 counts per directory asserted
      as floors; the bench row in DESIGN's table. *Landed:* (a) on
      2026-09-24 (test/language 23,043/23,726 parse as their front
      matter says); (b) on 2026-09-25 — the engine executes the corpus:
      test/language 13,905/23,725, test/built-ins 9,262/23,821 (DESIGN
      has the per-directory numbers and what each miss is); (c) on
      2026-09-25 — generators, async functions and generators, Promise
      and the job queue, modules with live bindings and top-level
      await, `import()`: test/language 22,102/23,725 (93.2%),
      test/built-ins 10,089/23,821; (d) on 2026-09-25 — RegExp as our
      own backtracker with a step budget over vendored Unicode 17
      tables (`lib/js/unicode.bin`, `zig build ucdgen`), Map/Set/Weak*
      with the ES2025 set methods, Proxy with every invariant, BigInt
      over `std.math.big`, Date with §21.4.1's arithmetic (UTC until a
      host offers a zone; `lib/civil` was never needed): RegExp
      1,681/1,879, Map 202/204, Set 381/383, Proxy 274/311, BigInt
      76/77, Date 583/594; test/language 22,659/23,726 (95.5%), test/built-ins
      13,914/23,821; then, the same day, ArrayBuffer (resizable,
      transferable, immutable), SharedArrayBuffer, the typed arrays
      with Float16Array and Uint8Array's base64/hex, DataView and
      Atomics: TypedArray 1,453/1,453, TypedArrayConstructors 714/738,
      DataView 559/561, Atomics 271/389 (the rest need a second
      agent); test/built-ins 17,420/23,821 (73.1%), test/language
      22,724/23,726 (95.8%); and the Iterator constructor with the
      ES2025 helpers (plus concat, zip, chunks, windows, includes,
      join, Symbol.dispose): Iterator 653/654; test/built-ins 18,059/23,821
      (75.8%), test/language 22,724/23,726 (95.8%). (e) began the same
      day with the first embedding: `jsrun`, a script domain in the
      page domain's shape (one badged calling end to its host, a
      static heap, nothing else), `js-run` in the shell as its host,
      and the `jsrun` drill; the engine builds freestanding as the
      decision requires. Then the other half of the decision row: a
      program's capabilities as modules — `js-run SOURCE { fs: DIR,
      module: true }` lends one directory of the shell's view, derived
      for the run, as `moss:fs` (read, write, list, stat, exists) and
      as the place relative imports come from; `console`; top-level
      `await`; and `net: true` lends the network as `moss:net`, whose
      `fetch` goes through the page host's broker — the broker now has
      a client-independent face (`webhost.Client`, `brokerOpen`/
      `brokerRead`) that pages and script runs share. The bench row:
      `zig build bench-js` runs Octane's Richards, DeltaBlue and Crypto
      at a pin (1,274 / 1,342 / 1,061, mean 1,220 on the M3) and a
      workload of our own that the `jsrun` drill also times on the
      target (115 ms host, 1,908 ms under TCG). The first quickening
      round, the same day: threaded dispatch (Zig's labeled `switch`
      continue), dense element growth on store, an add-property cache
      guarded by a prototype epoch, a second read-cache entry, `==`
      fast paths — the mean 1,220 to 2,246 (+84%), bench-small 55 ms
      host / 1,007 ms target, test262 unchanged. `lib/heapalloc`, a
      size-class allocator over a region, is the script domain's
      bookkeeping heap now (the bump heap leaked a long run's shapes and
      lists), and the collector keeps its mark stack between
      collections. The second quickening round (a `this` register per
      function, `var` and compound assignments and `i++` straight into
      their registers, `x == null` as one test, each gated on the
      operand not mentioning the binding — which also caught a TDZ
      miss in the older `let` fast path): the mean 2,246 to 2,416,
      twice the first row; test262 unchanged. What is left in
      the profile is the call sequence; `web-eval` folds into stage 11.
      ✅ *The residuals of (b)–(d), a round* (2026-10-07; test/language
      22,724 → 22,950 of 23,726, test/built-ins 18,059 → 18,489 of 23,821,
      annexB 717 → 768): eval's declarations — a sloppy direct eval's
      vars and functions land in the caller's variable environment (they
      were compiled as globals, and `declvar` put them in the eval's own
      scope: `eval("var x"); x` inside a function was a ReferenceError),
      EvalDeclarationInstantiation's checks before the code runs (a var
      over a lexical binding, over a parameter or the `arguments` a
      parameter-expression eval would shadow, over a global lexical;
      CanDeclareGlobalVar/Function), eval code refusing `return`, a
      script's globals non-configurable and an eval's configurable
      (eval-code 170 → 342 of 347); the weak collections as ephemeron
      tables, WeakRef and FinalizationRegistry (`heap.WeakHooks`: an
      ephemeron pass to the fixpoint and a clear pass before the sweep;
      KeepDuringJob; cleanup callbacks after the job queue drains; all
      pass under `TEST262_GC_STRESS`); import attributes and JSON modules
      (`with { type: "json" }`, static and dynamic, a synthetic record
      evaluated at load); `$262.createRealm` in the runner, and
      GetFunctionRealm so a cross-realm constructor's missing `prototype`
      falls back to its own realm's intrinsic (Proxy 274 → 311 of 311);
      regexp modifiers `(?ims-ims:)`, duplicate named groups, and the `v`
      flag's class sets in full — `\q{}` string literals, the properties
      of strings (`RGI_Emoji` and the six it unites, from the emoji
      sequence files `tools/fetch-ucd.sh` now fetches), strict
      set-operation syntax, `Script=Unknown` (RegExp 1,681 → 1,876 of
      1,879); `Promise.try` returning a promise of its constructor
      unwrapped (the 2026 change), `Math.f16round`, ArraySetLength
      deleting in index order (a non-configurable element below a dense
      one was skipped), property escapes folding under `i` and `\P{}`
      complementing the plain set in `u` mode, `String.raw`'s line
      continuations. The exit's floors are in `tools/test262.zig`: a
      top-level directory run whole may not drop below its recorded
      count. Still open, each named: Temporal (4,605 files), `$262.agent`
      and the multi-agent Atomics (118), time zones for Date, the moving
      nursery (retired as a plan: the collector reads the native stack
      conservatively since 2026-09-28, so a moving space would need
      pinning — a non-moving generational scheme with sticky mark bits
      is the shape if a profile ever asks), `Promise.allKeyed`,
      `Array.fromAsync`, explicit resource management,
      `Error.captureStackTrace`/`stack`, `JSON.rawJSON`,
      `Math.sumPrecise`, `import.defer`/`import.source` (proposals
      beyond the target, counted as misses), `String.prototype.normalize`
      (no decomposition tables), `localeCompare` beyond code units, a
      function's `toString` of class elements with comments, and an eval
      declaring `arguments` from an arrow's parameter expression (five
      eval-code files).
    - **(11) Scripts meet the page.** Bindings generated from one
      comptime interface table; the event loop in `webpage` (tasks,
      microtasks, timers on a kernel timer, animation frames on the
      tick, script errors to the page's log); DOM Core and Events,
      `querySelector`, `classList`, the CSSOM for `style`, `fetch` and
      XHR through the broker (same-origin, then CORS), `localStorage`
      per origin through the broker under a quota, the history API,
      forms. Scripts on by default once this lands, with a per-site
      switch in the Site popup and an admin allowlist in
      `conf/app/web.msh` — the network allowlist's shape. `web-render`
      returns the DOM after scripts ran, so the shell scrapes a
      single-page app. *Exit:* an Acid3 score printed; a fixture
      single-page app (fetch, update the DOM) drilled. *Landed:* (a) on
      2026-09-25 — the engine in `webpage`, the bindings from one
      comptime interface table (`lib/web/script.zig`: EventTarget, Node,
      Document, Element, HTMLElement, Text, DOMTokenList, Event and
      kin), DOM Events with the page's clicks going through them,
      `querySelector`, `classList`, `innerHTML`, `console` to the log,
      timers and frames queued (run on demand), scripts on by default,
      `web-render` after scripts, the `app.html` fixture in the `web`
      drill; (b) the same day — the clock: the page reports `wake`
      with the delay to its next timer or frame, the host answers on
      its tick with `tick` (the browser's 40 ms loop; `web-render`
      sleeps and ticks until the page settles, two seconds at most),
      the page runs what is due and lays out again; (c) the same day
      — the CSSOM for `style` over the attribute (camelCase accessors
      from one comptime list), `getComputedStyle` through the page's
      cascade (`style.propertyText`), `getBoundingClientRect` and the
      offset/client sizes through the page's layout (flushed first when
      dirty), `scrollTo`/`scrollIntoView`; (d) the same day — `fetch`
      and `XMLHttpRequest` through the page's broker (same-origin
      only, decided in the bindings; a request blocks the page while
      its body comes); (e) on 2026-09-26 — module scripts through the
      page's loader (deferred, URL-named), `location` assignment and
      `hash`, `history.pushState`/`back` with `popstate`, URL and title
      changes reported to the host, `HTMLFormElement` with the
      `submit`/`input`/`change` events the page fires; (f) the same
      day — simple CORS in the broker (`Origin` sent, the answer
      admitted only when `Access-Control-Allow-Origin` allows it) and
      `localStorage` kept by the host per origin under a quota (in
      memory for the host's life; the disk is next), `sessionStorage`
      in the page; (g) the same day — the per-site switch in the Site
      panel over the administrator's policy in `conf/app/web.msh`
      (deny, allow, the user's list, the default), carried to the page
      domain as the `scripts` command before a load; `localStorage` on
      disk under `state/browser/storage/` in the home; (h) the same
      day — keyboard events through the page's key path (`keydown`,
      `keypress`, `keyup`, `preventDefault` honoured) and
      `document.styleSheets` with `cssRules`, `insertRule` and
      `deleteRule` over `<style>`; (i) the same day — `MutationObserver`
      over the bindings' primitives, event handler attributes and
      properties (`onclick="…"`, `el.onclick = f`, the body's `onload`),
      `document.write` under a parser-inserted script, named storage
      access through a `Proxy` the bindings make, and the exit number:
      the `acid3` drill renders the fetched Acid3 test and prints its
      score — 41/100 on the host, 25/100 on the target within its
      settle (2026-09-26); (j) the same day — several documents per
      page (an iframe's or object's `contentDocument`, fetched and
      parsed on first touch; `document.implementation`'s
      `createDocument`/`createHTMLDocument`/`createDocumentType`),
      each native switching to its node's document, a cascade on
      demand for documents the page does not lay out, name validation
      in `createElement(NS)`: 57/100 on the host, 32/100 on the
      target; (k) the same day — `DOMException` with codes,
      `NodeIterator`/`TreeWalker`/`NodeFilter`, live `Range`s with the
      standard's contents algorithms, `CharacterData` editing,
      `Text.splitText`, `normalize`, `createEvent` kinds, named
      collections: 73/100 on the host, 43/100 on the target; (l)
      2026-09-28 — the Acid3 round: the table DOM, forms' dirty
      `value` and checkedness as state (in the DOM node, so `:checked`
      and the painter see it), radio groups, `select.add`,
      `defaultSelected`, activation on `click()`, frames' `load`
      events and `document.open/write/close`, adopted nodes keeping
      their wrapper, `createElementNS` namespace rules and namespaces
      beside HTML/SVG/MathML, two SVG interfaces, live `cssRules`,
      `color`/`monochrome` media features and Level 4's unknown rule,
      a frame's own viewport for its cascade, `cursor`; two cascade
      bugs found (the ancestor bloom filter pruned `A ~ B C` rules;
      `surroundContents` skipped its boundary nodes): 99/100 on the
      host, 99/100 on the target; (m) 2026-09-28 — real sites with
      scripts on: `webshot` runs a page's scripts on the host with the
      page's heap sizes and names every uncaught error's throw site;
      the sweep of fifteen front pages found and fixed the bookkeeping
      allocator's partitioning (rewritten: classes to 4 KB, coalescing
      blocks above), compiles' transient memory on the heap (an
      embedder scratch now), pattern parameters without registers (a
      rest parameter wrote into a captured outer binding of its name),
      quadratic shape tables (a dictionary past 32 properties), 72-byte
      inline caches (56, the second entry out of line), a rope hashed
      by a Map, modules' text held three times, and a collector that
      never ran under callbacks (`callRooted`, rooted module bodies,
      safe points at allocation opcodes); a JavaScript prelude answers
      the platform's smaller APIs; the page's script heaps are 16 + 32
      MB and the page 108 MB. Ten of the fifteen run clean; GitHub, the
      BBC, the Guardian and Apple still outgrow 32 MB; (n) the same
      day — lazy compilation (functions, arrows, methods and accessors
      are stubs until called, compiled then against the closure's
      runtime chain) and a conservative collector (the native stack
      scanned, safe points at any depth, a collection on exhaustion,
      dead large cells reused): the Guardian runs clean, GitHub to the
      end, the working sites use a fifth to a third less; test262
      unchanged. Left: test 80 (a frame's XHTML scripts in their own
      realm, XML errors stopping them), CORS with credentials, iframes
      laid out, the rest of the SVG DOM; the BBC and Apple at the 32
      MB edge — a slimmer stub record (256 bytes now), objects'
      property slots on the collectable heap rather than the
      bookkeeping one, and the small classes' fragmentation after a
      collection; a preparser (syntax and captures only) so a bundle's
      first compile stops building the AST of functions it will not
      run; (o) the device round (2026-09-28): compile scratch in fixed
      chunks off the page region (`lib/js/scratch.zig`), the layout's
      scratch stack, dead-fragment truncation and compaction, `moveBox`
      in place (the Guardian's layout 167 → 6 MB on the host, and it
      loads on the device in 41 s where it died), `HTMLLinkElement`; a
      desktop disk kept across builds had filled with every build's
      images and the page host said "not in the store" — the store
      prunes before it installs, replaces manifests atomically and
      reports, the page host names its refusal, and mossfs's reserve
      counts what a txg has promised so a full volume still deletes
      (DESIGN, "On the device, and what an old disk taught"). Left on
      the device: the document arena never frees (GitHub 19 MB after
      scripts, one script out of memory), `Computed` is 1,776 bytes
      (the Guardian's cascade 8.6 MB), the second parse of every stub
      (Wikipedia's scripts three times slower than eager on the
      device); (p) the 32 MB edge (2026-09-28): bookkeeping pressure
      triggers the collector (12 MB of the BBC's heap was dead RegExp
      programs nothing had asked to collect), the compiler no longer
      compiles an assignment's value into the register of a local the
      value reads (axios's prototype walk climbed Boolean.prototype for
      ever), and the preparse: the parser drops the bodies of functions
      that will compile on their first call, keeping the scope
      analysis's summary of them (Apple's 466 KB bundle: 14 MB of
      scratch to 2), the sweep walks the region instead of a cell list,
      compile chunks are 64 KB; the BBC and Apple run to the end; the
      page's cell heap is 24 MB (page 116, chain +8 a step). Left:
      GitHub fills the 32 MB bookkeeping heap on its eighth script —
      module sources held twice (record and code: 6 MB), property
      tables and slots (6), lazily compiled code (4), regexps (2) are
      the levers, in that order — (r) sources are packed now
      (2026-09-28: `bytecode.Source` in 16 KB LZ4 blocks, unpacked by
      span for a lazy compile or `toString`; GitHub's module text 6 MB
      to 3.4), and a shape builds its lookup table on its fourth
      lookup, not its first (8,220 tables on GitHub, 2.6 MB, were for
      shapes passed through once) — GitHub's eight scripts run within
      the heap now; (s) realms (2026-09-28): the engine keeps a realm
      record per set of intrinsics and switches on calls by the
      function's realm; a frame's document runs its scripts in a realm
      of its own with `parent`/`top`/`frameElement` back to the page,
      and XHTML frames are held to well-formedness and namespace —
      Acid3 100/100 on the host (test 80 was the last). Residuals: a
      frame realm lives for the page; frames' `location` is an href; no
      XML parser (the HTML tree builder builds XHTML); the bookkeeping
      heap's fragmentation
      (free runs of a few KB after a page has run a while: a segregated
      design would bound it); the sites' own errors (the BBC's style
      target, Apple's `split` and `replace` on undefined, GitHub's
      Turbo-Frame header on a null). On the device Apple loads in 17 s,
      GitHub in 43 s, Wikipedia in 5 s; the BBC crashes because a
      periodic DOM update fills the 40 MB document arena in ten
      seconds of real-time timers (4.6 MB to 40.9 MB with the node
      count flat) — the arena never frees, and the host's fake clock
      never shows it; (q) the document store frees (2026-09-28): the
      document arena is a `heapalloc` heap that gives back replaced text,
      regrown attribute lists and compiled script bodies, the sheet
      rewrite fills its text node in place, and `Page.reclaim` sweeps
      detached nodes between tasks (wrappers are roots only while their
      node is in the tree; the mark starts from the tree and every live
      DOM-backed object; nodes a script made own their strings) — the
      BBC loads on the device, and the `webpage` drill's `churn.html`
      lives through twenty megabytes with the heap returning to the
      same 4.2 MB each reclaim. Residuals: a parser node's strings are
      shared with its token stream and never freed (a page that detaches
      its own markup leaks them once); `setAttribute` of an existing
      name leaks the duplicated name; the reclaim mark is a per-node
      walk to the root (fine at thousands of wrappers, to watch at
      hundreds of thousands).
    - **(12) The fabric.** ✅ *A page on another node* (landed
      2026-10-06). Node 2 runs `webnode`, a durable native service
      reached by name through its init (`dial NODE "webnode"`, the
      `browse` unit's shape): it spawns the page domain there — the
      `webpage` image from its boot archive, fonts from its own assets —
      and serves it with the host code's new *relay mode*, in which a
      page's open, read and storage calls are held and recorded for the
      window instead of fetched, and its events and repainted rows are
      recorded too. The window on node 1 dials it, says `hello` with an
      8-page session buffer, and *polls* (`pump`): the fabric's
      constraints decided the shape — a remote call is four words and
      one 32 KB buffer shipped as a byte diff, shared memory never
      crosses, and a call parked past 3 s drops the peer link, so
      nothing parks and the window asks every 30 ms when idle, at once
      while the relay says more waits. Both directions are records in
      the buffer (`shared/web.zig`: `RelayReq`/`RelayResp`, `Rec`, a
      writer and reader): commands and the broker's answers go down,
      events, the page's requests and pixel pieces come up — runs of
      viewport rows that differ from a shadow of the frame the window
      last got (the page commits its whole viewport; a hover ships a few
      rows), LZ4-packed when that fits, raw when it does not. To the
      window's host a remote page is a page like any other (`Page.remote`:
      the session, the buffer, the broker's answer owed): commands queue
      for it, the pump thread carries the queue and plays what comes
      back, and its events reach the host program through `step` from a
      posted queue the pump rings a bound notification for — the kernel
      refuses a call on a channel the caller's own domain serves
      (`self_call`), so the pump could not speak as the page would, which
      the first run found. The broker, the storage, the clock, the trust
      roots and the policy stay on node 1: the page on node 2 holds one
      channel to the relay and the relay holds no network. The `page`
      leaf takes `node:`; the Web app's Site panel lists "Render on"
      (this machine and the live peers via `net-rows`) and a tab's page
      moves with a fresh domain there; the policy's `render:` picks the
      default for new tabs. The `webfab` drill: node 1 the desktop on the
      cluster stack, node 2 the page host serving the fixtures on its
      own stack; the runner picks node 2 in the panel, loads
      `http://node2.moss.test:8080/` — the page on node 2 asks node 1's
      broker, which fetches across the hub from node 2 and feeds the
      bytes back — and finds the heading's colour in node 1's page rect:
      pixels painted on node 2 (283 ms on node 2; the first frame of a
      938×520 viewport crossed in two polls, 45 KB packed of 1.95 MB
      raw). Closing the window says goodbye (node 2 reports the page
      closed); a window that stops polling for 15 s loses its page.
      Found on the way: the kernel's boot-watch worker runs on both
      nodes of a two-node drill, so its hang deadline must cover the
      whole drive (node 2 never exits); an `echo` inside a GUI's
      `update` does not reach the log; a list 72 px tall clips its
      second row; and static buffers in a host are paid twice by every
      mshrun — the first cut's FIFOs, LZ4 scratch and pump stack took
      the image from 7.3 to 8.3 MB, past the 8 MB a script unit spawns
      under, and seven drills fell to `QuotaExceeded` (mapped on demand
      now; "when a resource limit fails, log the chain" paid off at
      once: the refusal named the quota). Residuals: one poll in flight per session, so a
      resource streams one chunk per round trip (32 KB) and a
      photo-heavy frame takes many polls — raising `fab_bulk_pages` is
      the lever, measured first; a remote page's memory is not shown in
      the Site panel (its node's business); the page key is a nonce, not
      a secret, so another certified member could command a page it did
      not open; the pump brokers under the host lock, so a slow fetch
      for a remote page stalls the window's commands to local ones as a
      local fetch does today. ✅ *A broker on another node* (landed the
      same day): `webexit` (`user/webexit.zig`, unit `webexit.msh`,
      profile `webexithost`) is the exit node — a durable service dialed
      by name holding the node's network view and trust roots — and a
      window's broker client can be routed through it (`Client.exit`:
      `brokerOpenFrom`, `brokerRead` and `brokerCancel` branch there).
      The fabric's call limit shaped it: a fetch stalls for seconds, so
      `open` and `read` *start* the work on the client's worker thread
      at the exit and answer `pending`, and the window polls every 10
      ms for `opened`/`refused`/`chunk` (`ExitReq`/`ExitResp` in
      `shared/web.zig`; the texts and bytes in the session buffer, a
      chunk per round trip). The `page` leaf takes `exit:`, the Site
      panel lists "Fetch via" beside "Render on", `page-info` says both,
      and the policy's `exit:` is the default. The `webexit` drill: node
      2 is the exit and serves the fixtures on its own loopback as
      `www.moss.test`, a name node 1 resolves to its own loopback where
      nothing listens — the tab's direct load fails, the runner picks
      node 2 in the panel, the page reloads through the exit (105 ms)
      and its heading lands in node 1's rect; closing the window says
      goodbye and the exit reports the client gone. Found: two lists in
      a `row` are laid out where their logged geometry is not, and a
      Site panel that outgrows the window (sized once, at creation)
      puts its last rows past the body's clip where a click is refused
      — the panel is compact now (both node lists stacked, two rows
      each, the paragraph gone). Residuals: the exit's clients broker
      one at a time under its host lock (a stalled read holds the
      others up to the 10 s stall limit); the exit does the TLS
      handshake with *its* roots and the window trusts the answer — the
      exit is a trusted proxy by construction, as a unit file there
      says; one chunk per round trip. The window itself remote is `gui
      { node }` already; stage 12 is complete.
    - **Track F — what the browser asks of the network** (as a stage
      asks): TLS session resumption and HSTS; certificate errors as an
      interstitial that names the failure and is never bypassed
      silently; OCSP stapling and CRLs (the open TLS items); the HTTP
      cache; HTTP/2 only when measured to matter (HTTP/1.1 with six
      connections per host is what the pool gives); WebSocket when a
      site or the fabric's own tools ask; netsvc's 16 sockets and 8
      views per service replaced by quota-accounted growing storage
      (the "GUI resource capacity" rule), the DNS cache of 16 names
      grown with it; TLS 1.2 stays out unless a site the user needs
      demands it.
  - **Fast, and measured.** Arena allocation per document; the DOM and
    box tree by index; dirty bits for restyle and relayout; the viewport
    painted, not the page; scroll by blit; images decoded lazily and
    once; glyphs cached per page from `lib/font`; page domains built
    ReleaseSafe like every user program, a ReleaseFast row if a bench
    says so. `zig build bench` gains rows — parse, style, layout and
    paint of a fixed corpus (a snapshot of a long article page and a
    dense reference page) — with baselines in DESIGN's table once the
    first numbers exist; the drills time a first paint.
  - **Safe, and drilled.** The page's manifest is the proof: no view,
    no net, no font service — one channel, one buffer — and the drill
    reads it back. Then the behaviours: the quota kill and the tab that
    survives it; a fake URL bar that stays inside its rect; a page that
    cannot reach the home (`web-render` of a hostile fixture, the home
    unchanged); cookies of one origin invisible to another (the broker
    scopes by origin, the page only ever sees its own); a filtered
    broker (an admin allowlist) refusing a fixture's off-list
    subresource with the refusal logged. Host fuzzing: a `zig build
    fuzz` step runs `std.testing.fuzz` over every parser and decoder
    (URL, encoding, HTML, CSS, PNG, JPEG, GIF, the JavaScript lexer and
    parser) with the crash corpus checked in. Side channels: the stance
    in DESIGN's security posture holds — a page domain is an address
    space, not a Spectre fix, and cross-site isolation is one page
    domain per site, first as one per tab, later per cross-site iframe.
    Frames (2026-12-19) make the second step more urgent: a tab's frames
    share its page domain, so a compromised tab now holds every site its
    page frames (a third-party widget's origin included), though the
    host still answers each frame's requests by its own record of it.
  - **Capacity to grow deliberately** (the lesson of the second GUI
    app: log the chain, raise the budget on purpose): the session's
    user budget (96 MB) against a page domain's (start at 32 MB; the
    Web app's units hosted inside it), the guest's 512 MB, the shm
    table (128) with a buffer per visible page, `max_domains` per
    session for tabs, netsvc's sockets, the mshl tree pool (512 KiB)
    for a tab list — each raised when a drill hits it, with the refusal
    logged by the kernel.
  - **Not in this arc** (out of scope, said so): WebGL and WebGPU,
    WebRTC, audio and video (the OS has no sound yet), service workers,
    HTTP/3, extensions with page access (a policy layer in mshl might
    come later), WebAssembly (a smaller project than JavaScript and a
    candidate for after it), complex text shaping — Arabic and Indic
    scripts and bidi are deferred behind Latin, Greek, Cyrillic and
    CJK, since there is no shaper in `lib/font` (taken up by the
    world-scripts arc, 2026-12-15) — and sites that need
    one vendor's engine's bugs: the target is the web a
    standards-compliant engine renders, and a page that is not that is
    a page moss shows wrong, honestly.
  - **What lands where.** Libraries under `lib/web/` and `lib/js/` with
    `lib/png.zig`, `lib/jpeg.zig`, `lib/gif.zig` beside them, each in
    `zig build test`; programs `user/webpage.zig`, `user/webfetch.zig`,
    the broker module they share, `user/webcmds.zig` for the shell's
    commands; the wire in `shared/web.zig`; the app in
    `boot/scripts/browser.msh` and `boot/conf/sessiongui/browser.msh`;
    fixtures in `boot/web/`; corpora in `tools/testdata/web/`; drills
    `web`, `webpage`, `browser`, and the two-node one. Every stage ends
    as every phase does: the gate green, DESIGN's "as built" and the
    docs page (`docs/web.md`, from stage 5) updated, one commit that
    tells the story and the bugs it found.
- **Real aarch64 hardware via UEFI.** The strongest reason is the
  hypervisor: every VM drill runs only under TCG (Apple's Hypervisor
  framework exposes no nested EL2 with VHE), so EL2, stage-2 SMMU and
  device passthrough have never met silicon.
- **The x86_64 port** — the HAL's honesty test. ✅ Stage 1 (landed
  2026-09-04): `kernel/arch/x86_64/` boots to "boot complete" on the
  boot core under KVM — Limine on OVMF, 4-level paging, the TSC, x2APIC
  detected, ACPI power-off. ✅ Stage 2 (landed 2026-09-04): the local
  APIC timer in TSC-deadline mode, the I/O APICs and MSI vectors behind
  `intc`/`msi` from the MADT, every core through the loader's MP
  response, and the gate running the port's drills (`-Darch=x86_64
  check`). ✅ Stage 3 (landed 2026-09-04): user mode — `syscall`/
  `sysret`, a TSS and GS block per core, SMAP behind `uaccess`, TLB
  shootdown by IPI, the userspace seam in `user/usys.zig` so every
  program builds for the target; ten drills under KVM (panic, fault,
  sched, pan, domain, ipc, init, sandbox, flap, cpu). ✅ Stage 4 (landed
  2026-09-04): PCIe — ECAM from the MCFG, the BAR window from the host
  bridge's resources, the MSI data word to the enumerator — and with it
  every device drill: nineteen of the twenty-three run on the port,
  all but the hypervisor's and the SMMU's. ✅ Stage 5 (landed
  2026-09-04): the IOMMU — VT-d in scalable mode with first-stage
  translation walking the domain's own tables, faults recorded and
  counted, the smmu drill on the port; twenty drills, every one but
  the aarch64 hypervisor's three. ✅ Stage 6a (landed 2026-09-04): the
  hypervisor's core — AMD-V with nested paging, the guest's local APIC
  emulated through its x2APIC MSRs, port I/O and hypercall exits, the
  bare-metal x86 guest; the vm drill on the port. ✅ Stage 6b (landed
  2026-09-04): the moss kernel as a guest — the VMM speaks Limine's
  protocol to it with synthesized ACPI and parks its vCPUs, an MMIO
  decoder that knows the ALU forms a compiler folds loads into, device
  passthrough over the NPT as VT-d's first stage; the guest and vmnode
  drills, and with them all twenty-three on the port; the six `+rs`
  rows followed (2026-09-04), so both gates are the same twenty-nine
  rows. ✅ Under TCG too (2026-09-04): `-Dtcg` runs the gate without
  KVM — the APIC timer in one-shot mode where TSC-deadline is missing,
  the hypervisor stepping fixed-length exits by hand where next-RIP
  save is — so the x86_64 gate runs on the Apple-silicon machine as
  well; all twenty-nine rows pass both ways. Still owed: AMD-Vi for the
  machines that have it (the GCR3 walk, the same shape — untestable
  under QEMU, whose AMD IOMMU has no guest translation; wait for the
  port to boot real hardware); PCIDs — the design: PCID = the domain's
  ASID (1..16, the kernel PCID 0), CR3 loads with the no-flush bit, a
  per-core bitmask of PCIDs ever resident to target the shootdown IPI,
  INVPCID per page locally and single-context on the targets, and a
  teardown broadcast retiring the PCID everywhere before its slot is
  reused; written and reverted on 2026-09-04 because no host to hand
  offers PCIDs (this Framework's Linux hides them from KVM guests, TCG
  lacks them) and a TLB scheme nobody has run does not land; an I/O
  APIC and MSI-X for guests. ✅ The framebuffer console (2026-09-04):
  the loader's framebuffer, mapped write-combining, draws every log
  line beside the serial port (`kernel/fbcon.zig`, an 8x16 font from
  Departure Mono). Modern hardware only: no legacy PIC, PIT, or BIOS
  paths, ever (locked decision); the 16550 is the debug console QEMU
  and a PCIe serial card speak; the screen is the console a real
  machine has.
- **Users, stage 3, residuals:** ✅ standing shares (landed 2026-09-05):
  an offer is written to `conf/shares/<owner>.msh` and re-offered at
  every login of the owner, until `unshare`. ✅ `passwd` (2026-09-05):
  a user changes their own passphrase from their session, the old one
  proving the right and the identity key unchanged so the home still
  opens; only where the home lives. ✅ `apply` removes a user marked
  `absent: true` — record, standing shares, and (apply now holds the
  home tier) the home volume. ✅ Record refresh (2026-09-05): a record
  whose home is elsewhere is refreshed from the home node at every login
  that can reach it, so a `passwd` there takes effect on the next login
  away. Still open: standing shares are per owner-name and re-derived
  from the owner's live home, so a share of a path that no longer exists
  is silently dropped at the next login rather than reported; moving a
  home to another node is still an administrative action to build.
- **mshl v3 — the language as a tool for the fabric** (decisions in the
  table above). In order: (1) ✅ the language core on the host (landed
  2026-09-03: closures, counted boxes and scopes, `match`, results and
  `?`, `try`, `use`, strong dynamic typing, UTF-8 strings and `bytes`);
  ✅ its residuals (landed 2026-09-04, "stage 6"): shape annotations
  checked where they run, host-command signatures derived from the
  protocol types and checked at the boundary both ways, every command
  the world decides answering a result with the protocol's word, a
  module loaded from the store (`use math`, the archive's `lib/`),
  floats; ✅ signatures for the builtins (2026-09-04); ✅ the numeric
  tower (landed 2026-09-06: a float on either side of an arithmetic or
  comparison operator promotes the int, two ints stay integer,
  `2 == 2.0` holds — shape annotations stay strict); ✅ literal shapes
  the lint checks statically (2026-09-06: `let x: int = "hi"` and its
  kind is flagged at lint time, mirroring the runtime's exact-kind
  match); not built: bignum, exact decimal, rational and complex —
  a library first (money is exact over integer minor units today, a
  `{ re, im }` record carries a complex), a numeric primitive only when
  a workload asks for the literal/operator ergonomics a module cannot
  give;
  (2) ✅ scripts as programs
  (landed 2026-09-03: the `mshrun` image, `script:` in unit files, the
  file commands shared through `user/fscmds.zig`); still open: a script
  spawned on another node — `rspawn` takes a catalog number and carries
  no argument text, which the fabric surface (4) brings; (3) the network
  surface — ✅ sockets as capability-carrying values (landed 2026-09-03:
  handles in the language, `connect`/`listen`/`accept`/`send`/`recv`/
  `close`/`status` answering results, `user/netcmds.zig`); ✅ doorbell
  waiting and the netsvc upgrade (landed 2026-09-04: windowed sending
  against the peer's window and MSS, per-connection retransmission
  with backoff, lingering close, 32 sockets / 16 views); ✅ HTTP
  (landed 2026-09-04: `lib/http.zig`, `lib/json.zig`, `http-read`,
  `http-write`, `serve` with handlers as functions, `fetch`, `to-json`
  / `from-json`); ✅ keep-alive and chunked transfer (landed 2026-09-04:
  every request a connection carries, pipelined too, a per-socket
  leftover and an idle timeout on a kernel timer, chunked bodies
  decoded, a four-connection pool in `fetch` with one retry on a dead
  kept connection); ✅ UDP (landed 2026-09-04: `udp_bind`/`udp_send`/
  `udp_recv` in netsvc, both families, loopback, the allowlist judging
  destinations, `udp-bind`/`udp-send`/`udp-recv` in the language);
  ✅ name resolution (landed 2026-09-04: `lib/dns.zig`, the resolver
  in netsvc with a TTL cache asking the settings file's resolvers in
  order, `resolve` and names in `connect`/`udp-send`/`fetch` with
  bounded attempts per address, `dnsd` serving a zone from mshl data —
  the gate's hermetic upstream and the fabric's names); ✅ names for
  fabric nodes by default (landed 2026-09-09: `dnsd-cluster` runs in the
  system/flogin/fjoin/fabgui profiles serving the node-name zone
  (conf/dns.msh) over the cluster net view; net-cluster's resolver points
  every node at its own dnsd on loopback; the SNTP time sync now asks
  `node1.moss.test`, resolved to 10.77.0.1 — proven by the flogin drill's
  cross-node sync); ✅ a DYNAMIC node map (landed 2026-09-09): `dnsd-cluster`
  is handed a fabric channel and answers `nodeN.moss.test` from fabsvc's
  live membership (a race-free `member_state{node}` word query) — an up
  member → 10.77.0.N/fdcc::N, a known-but-down member → NXDOMAIN, an
  unknown node → the static zone; so names track the mesh, not a hardcoded
  list. Only `node1` stays static (the bootstrap seed name + the plain
  net-drill dnsd, which has no fabric); `node2.moss.test`, removed from the
  zone, resolves on node 2 only because it is a live member (the flogin
  drill's `fabname` check); still open: search lists and a hosts file if a
  use case asks; ✅ TLS (landed
  2026-09-05: `lib/tls.zig` — the standard
  library's TLS 1.3 client, and a TLS 1.3 server written on the
  standard library's crypto since it ships none, both over a transport
  the host provides; trust roots parsed from PEM. The client:
  `tls-connect`, `fetch https://`, roots as a file under a tag, the
  Mozilla bundle in the archive. The server: `tls-listen` + `accept` +
  `serve` over TLS, the certificate and key given to the unit as a
  tagged file and a secret; x25519 key share, the three IANA AEAD
  suites, an ECDSA P-256 or Ed25519 identity. The gate proves both
  directions against openssl — `s_server` for our client, `s_client`
  for our server — and the wire was proved against example.com and
  cloudflare); ✅ DNS over TLS (landed 2026-09-06: `dotd`, a DoT
  forwarder — binds UDP 53 so netsvc's resolver reaches it as a local
  resolver, and forwards each query to the upstream over TLS with the
  RFC 7858 length framing, verifying the server against the roots; the
  `dot` drill points netsvc at it and resolves through a DoT server
  built from moss's own TLS server); still open on TLS: client
  certificates, session resumption, revocation (CRL/OCSP), DoT
  keep-alive and DoH, and RSA server keys; ✅ trust roots (and reference
  data at large) updatable in a running system (landed 2026-09-06: the
  `assets/` filesystem tier, seeded from the archive at first boot and
  read from a view with an mtime-or-size reload — dotd and the msh TLS
  hosts read `assets/tls/roots.pem` this way, and the `dot` drill proves
  a hot roots swap changes trust with no restart; the one mechanism for
  shipping and updating reference data, timezone and locale databases to
  come);
  concurrent handling (needs the language to spawn), and, when a use
  case demands them, congestion control (✅ out-of-order receive landed
  2026-10-08: kept in the buffer, up to eight ranges); (4)
  the fabric surface — ✅ the bulk transport across the wire and remote
  pipeline stages (landed 2026-09-04: session buffers diffed both ways,
  `fw_bulk`/`fw_bulk_resp`/`fw_release`, wire v6, `remote NODE { … }`
  with `mshrun` as the stage); ✅ one home across the fabric (landed
  2026-09-04: the lease, the identity proof, the remote backing view,
  the wiped-disk drill); ✅ its speed (landed 2026-09-04: a 32 KB
  read-ahead window in the home service, 32 KB per exchange end to
  end, a cold 64 KB read from 55 ms to 4 ms, measured on every gate
  run); ✅ publish and lookup from the language (landed 2026-09-07 with
  the concurrency arc, not still pending: a script `publish`es a spawned
  worker by name and others `lookup NODE "name"` + `call` it — the worker
  is the typed-channel surface the old note waited for; `dial` reaches a
  durable unit; drilled cross-node by svc-pub/fab-drill and locally by the
  shell); ✅ notifications across nodes (landed 2026-09-09: a `signal`
  primitive in the language — `wait` blocks on it, `publish` names it on
  the fabric, `notify NODE NAME BITS` rings it from anywhere; a one-way
  `fw_notify` frame routes by published name to the holder's notification
  cap, so a signaler on one node wakes a waiter on another with no reply
  and no shared clock; drilled by fabsignal — node 2 rings, node 1 wakes
  `bits=5`); still open: moving a home (an administrative action), a
  write-back cache beyond mossfs's own commit batching if a workload
  ever asks, more than one buffer per session (the simultaneous-call
  race); (5) tooling, host-side in
  tools/: ✅ a tree-sitter grammar (landed 2026-09-04:
  `tools/tree-sitter-mshl`, highlights, a corpus recorded from the
  language's examples, every `.msh` in the tree parsing clean), ✅ a
  formatter on it (landed 2026-09-04: `mshfmt`, `zig build fmt` /
  `fmt-test`, the tree kept formatted), ✅ lint (landed 2026-09-04:
  `mshlint`, unbound/unused names, exhaustiveness, duplicate keys,
  unit keys; `lint-test`), ✅ a language server (landed 2026-09-04:
  `mshls` over stdio — the lint's diagnostics, hover, definition,
  symbols, completion, formatting; `ls-test`). Left for when an editor
  asks: rename, references, incremental sync, semantic tokens beyond
  the tree-sitter highlights. Rule: build the
  primitive, then the syntax around it; a feature that cannot reach a
  capability is a demo.
- **A clock, then a re-evaluation.** ✅ The clock (landed 2026-09-05):
  the kernel reads the RTC once at boot through the HAL (PL031 on
  aarch64; on x86_64 the loader's date-at-boot answer, firmware's clock
  through UEFI rather than the CMOS ports — landed with the merge of
  2026-09-05, when the net drill's `date` step found the port had no
  time), keeps the Unix time of
  boot, hands it out with `clock_get` and lets the `clock` grant set it;
  the time service syncs over SNTP (`lib/sntp.zig`) from the servers
  its settings name and serves SNTP to peers, so the fabric's time
  comes from the fabric; `date` in the language (`lib/civil.zig`).
  ✅ dnsd beside the clock in the cluster profile (landed 2026-09-09):
  `dnsd-cluster` serves the node-name zone and the SNTP sync asks
  `node1.moss.test`, not `10.77.0.1` (see the mshl DNS entry above). ✅ **The
  re-evaluation (2026-09-05)** — every decision taken because there
  was no clock, decided again with one. *Undone as workarounds*:
  mossfs stamped files with seconds since boot (wall seconds now, 0
  when unknown); the log had no timestamps (every line carries the
  wall clock, or seconds since boot until it is known; the runner
  reads past them); HTTP responses carried no `Date` (they do, when
  the clock is known). *New, because the clock allows it*: the
  fabric's time — node 1 serves SNTP from its RTC and every node in
  the cluster profiles syncs from it, checked by the fabric-login drill.
  *Standing on their own merits*: fabric liveness on each node's own
  monotonic clock (heartbeats are durations); fabric certificates
  without expiry and serials as the revocation clock (a joining node
  with no RTC has no time until a peer it has not yet verified says
  so; revisit only with X.509 from the fabric root); user records
  without expiry; the resolver's TTL cache on monotonic time; shares
  that end with the session. *Deferred*: a written-at time in mossfs's
  superblock and transaction groups, useful forensics, waits for the
  next on-disk format bump.
- **Concurrency and typed channels for the language** (the model
  approved 2026-09-06). The one arc several items wait on: a script that
  *serves* — concurrent `serve`, fabric publish/lookup from the
  language, sockets crossing programs. Decisions, locked here: (a) the
  model is cooperative select for concurrency of I/O plus **worker
  domains** for parallelism of work — never interpreter-level threading
  (shared mutable interpreter state is the race we refuse); a worker is
  a child domain reached over a typed channel, captures do not cross
  (data and the block's source only, the `remote` rule). (b) Messages
  are typed request/reply, mshl values checked at both ends like a host
  command's signature, capabilities allowed to ride along; streaming is
  deferred until a workload asks. (c) Lifecycle is crash-only,
  structured, and observed: a channel end, a worker and a published
  service are handle values released at the end of the statement that
  drops the last reference (the socket rule) — releasing a channel end
  closes it and the kernel completes every peer operation with a close,
  releasing a worker destroys its domain totally, releasing a published
  service withdraws it; `close` does it now, `await` joins a worker for
  its result, and `serve` ends on the first of a reached count, the last
  client end closing, the server end closing, or a stop sentinel; the
  runtime owns worker handles so a script's exit kills its live workers,
  no orphans, and every worker teardown meets the leak bar. Staged: (1)
  ✅ a worker serving a channel and `call` (landed 2026-09-06: `spawn {
  handler }` runs the block in an mshrun worker domain behind a channel,
  `x | call $w` sends data and gets the handler's value, many calls per
  worker, the payload an mshl data literal over a shared buffer as the
  remote stage does; a worker is a handle destroyed totally on drop or
  `close`, checked by the shell drill; the handler
  runs as a function so a `?` inside returns the err's own value as the
  call's err. A worker is its caller's filesystem agent: the caller
  derives a *fresh* view (the worker's own badge, never a shared one, so
  neither's shared buffer displaces the other's) from its own and hands
  the cap over `attach_view` before the handler, so a handler reads and
  writes files — the first cap crossing the worker channel. Workers are
  any script's, not the interactive shell's alone: `run mshrun` grants a
  spawner (the shell delegating its authority), so a script offloads
  work too — the program loader factored into `progload`, mshrun probing
  for its spawner since it cannot read its own grants, `max_domains`
  raised 16 → 32 for the nesting, and a spawner-holding child given room
  for its workers; scripts-with-workers are a post-boot capability (the
  program store installs after units spawn). The residual is passing an
  arbitrary open handle (a socket handed to a worker), which needs
  connection migration since a socket is a badge, not a standalone cap);
  (2) ✅ fabric
  services + transparent clustering (landed 2026-09-07). Two ways to
  offer a service, both reached by NAME across the pool: an ephemeral
  worker a script `publish`es (`publish "name" $w`, reached by `lookup
  NODE "name"`, its life the script's); and a durable UNIT init starts
  and supervises (`conf/units/<name>.msh`, mshrun in service mode arg 3
  serving the script as a pinned handler), reached by `dial "name"`
  locally or `dial NODE "name"` across the wire — the fabric routes the
  connect to the peer's init, which starts and supervises the unit on the
  node that hosts it, so no keep-alive loop. Names are strings (16 bytes,
  two words) everywhere — dial/publish/lookup, and start/stop/svc, which
  moved off numbers too (`svc` asks init to `list` every unit, filter
  with `where`); the numeric ServiceId enum is deleted, and the published
  registry is folded into the exports table (a published service is an
  export with a name), so there is no separate `fab_max_services` cap.
  Drilled cross-node (fabric-login: usersvc's record fetch, and dialing
  the doubler unit) and locally (shell). "The fabric is init at a larger
  radius." Remaining edge: *simultaneous* calls to one service race on
  its shared per-export buffer (per-session buffers would harden it, but
  the race is unreproducible in the deterministic drills, so deferred);
  (3) ✅ parallel
  workers (landed 2026-09-07, "stage 3a"):
  `call` is synchronous, so `x | dispatch $w` sends the input and the
  worker acks before running the handler — the caller does not block, and
  two workers dispatched before either is awaited run at once, each in
  its own domain; `await $w` joins one for its result. No new kernel
  primitive: the worker answers the dispatch early and stashes its result
  for `collect`. The program stage grew 256 → 384 pages (and the kernel's
  `shm_max_pages` with it) because msh, carrying every command module and
  the interpreter, crossed 1M. ✅ `race` (landed 2026-09-07, "stage 3b"):
  `race $workers` returns the first of a list of dispatched workers to
  finish, over a doorbell notification each worker rings on completion —
  the cooperative select of the model, over workers; `await` routed
  through the same doorbell so no ring is lost or lingers. (Named `race`,
  not `select`, and dispatch named `dispatch`, not `start`: both plainer
  names were already shell verbs.) Still open in (3): a concurrent
  `serve` over many sources (the same doorbell bound into a serving recv
  with `notify_bind`) — was gated on handing a worker an open socket. ▸
  That gate is being lifted (started 2026-09-07): netsvc `handoff(sock)`
  moves a socket's ownership to a fresh view and hands back a cap to it —
  the socket crossing to another domain, the cap the authority (drilled
  natively in the net echo client). ✅ a socket handed to a worker over
  `call`/`dispatch` (landed 2026-09-07): the worker adopts the handed-off
  view and serves the connection as `$in`, so `socket | dispatch $w`
  serves fire-and-forget and `await`/`race` reap it — concurrent serve,
  first as a script pattern (accept N, dispatch each, await). ✅ a
  built-in concurrent `serve` over a managed worker pool (landed
  2026-09-07): `serve $listener { handler } [count]` accepts connections
  and hands each to a fresh worker (the handler block, `$in` = the
  socket) from a bounded pool — up to `max_workers` serving at once,
  reaped via the doorbell as they finish and drained at the end. Decided:
  the pool is workers-*per-connection* bounding concurrency (each worker
  attaches exactly one net view, torn down with its domain — no
  per-connection view leak), not a fixed set reused across connections
  (handoff mints a fresh view per socket, so reuse would leak a view per
  connection). The old request-level HTTP server (handler a function of a
  request record, keep-alive, TLS) keeps its own name `http-serve`
  alongside `http-read`/`http-write`; the new `serve` is plain-socket,
  worker-level (a worker's handler may itself do http-read/http-write).
  Still open: standalone `channel`/`spawn`; the simultaneous-call race
  (true simultaneity is unforceable in the deterministic drills).
- **The graphical console: a display server, surfaces, and input**
  (arc planned 2026-09-07). The M3's aarch64 QEMU virt boot brings no
  framebuffer (only x86's Limine boot does, which `kernel/fbcon.zig`
  rides), so virtio-gpu is the *only* path to a pixel on the dev
  machine — which is what makes this the "closer to usable" step. Two
  decisions taken up front: (a) the end goal is a **foundation for a
  GUI**, not a bolted-on text grid — so the console does not own the
  framebuffer, a *display server* does, and the console is its first
  client; (b) verification is **both** deterministic in-guest readback
  (the gate rows) *and* a new QMP channel in the runner for real
  `screendump` pixels and `input-send-event`.
  - **Output configuration decision (2026-09-12):** the display service owns
    mode enumeration, validation and rollback. Output control is a separately
    delegated endpoint, not an implication of drawing authority. The virtio
    backend starts with bounded virtual modes and host-preferred geometry;
    real GPU timing/EDID discovery will populate this same service boundary.
    EDID identity and native-mode boot landed 2026-09-16 (`lib/edid.zig`;
    preferences per monitor). **Open follow-ons:** physical-monitor timing
    validation, refresh rates, hotplug/multiple outputs, and larger modes
    after growing the DMA mapping/backing budget beyond the current
    1920×1200 ceiling.
  - **Invariants (locked 2026-09-07, from the vision):**
    1. *Let it crash (BEAM sensibility).* gpusvc, inputsvc, and the GUI
       framework are ordinary supervised crash-only services — a GPU
       hang or a GUI fault kills and restarts that domain, never the
       system. This makes surface state **reconstructable**: virtio-gpu
       resources live host-side, so on gpusvc death a client observes
       `peer_dead`, re-`dial`s the restarted server, and re-creates its
       surface, and gpusvc resets the device on spawn. Designed in from
       Stage 1, not retrofitted. Same for input.
    2. *Fabric-transparent by construction.* A surface is reached over a
       channel, and channels are already fabric-transparent, so a remote
       surface is just `dial NODE display` — no new mechanism. The design
       must assume no locality: rendering a GUI on one node and using or
       showing it on another is the same path as remote workers/services.
       Two modes both fall out: ship the UI *description* and render
       locally (cheap — the declarative layer below makes this possible),
       or stream pixels for true remote rendering.
    3. *GUIs defined in mshl, not zig.* The zig substrate (gpusvc +
       surfaces + inputsvc) is the bottom; above it sits an **mshl GUI
       framework** exposing UI to scripts the way `net`/`http`/`fs`
       commands expose drivers today. Intended shape: **declarative /
       retained** — a script describes a UI as data (a widget tree) and
       emits events, rather than drawing pixels per frame; it fits mshl's
       data-orientation, rebuilds cleanly after a crash (invariant 1), and
       ships over the fabric (invariant 2). The *programming model* is an
       explicit LATER decision, made once the substrate works rather than
       guessed ahead of it; the substrate must only not preclude it.
    4. *GUI login.* Login/shell ultimately runs as a surface client
       (Stage 4). Deferred concern for the compositor: a **trusted path**
       so a hostile surface cannot spoof the login prompt or capture the
       passphrase.
  - **The seam (locked):** `gpusvc` (the virtio-gpu driver, virtio type
    16) owns the device and the scanout and knows nothing of text or
    windows. Its channel protocol is surface-based from day one:
    `create_surface{w,h}` hands back a surface id and a mappable XRGB
    pixel buffer (a badged buffer, the net/fs-view idiom); `commit
    {surface, damage_rect}` does `TRANSFER_TO_HOST_2D` + `RESOURCE_FLUSH`
    of the damaged region to the scanout. Stage 1 is one fullscreen
    surface = the whole scanout; a compositor arbitrating many surfaces
    onto scanouts (focus, z-order) is then an evolution of this protocol,
    not a rewrite. The terminal is a *client* that renders the glyph grid
    into its surface (the existing Departure Mono font moved from
    `kernel/font/` to a shared asset) — the userspace analog of `fbcon`,
    coexisting with future graphical apps. `inputsvc` (virtio-input,
    type 18) exposes keyboard + tablet as a typed event channel, routed
    to the focused surface (single focus now; real routing is the
    compositor's).
  - **Mechanical prep:** widen `shared.DeviceKind` (add `gpu = 16`,
    `input = 18`; `device_kind_count` 5 → 19 so pcisvc's `kind <
    device_kind_count` files them) and the kind-indexed Setup arrays
    (`user/boot.zig` `max_device_kinds` 8 → ≥19). Everything else is the
    existing virtio-pci driver recipe (`boot.take` → `setup.device
    (kind)` → `virtio.Dev.open` → `irqBind`/`notifyBind` + `dmaAlloc`),
    as `cons.zig` did for virtio-console.
  - **Stages:** ✅ (1) `gpusvc` + a scanout (landed 2026-09-07):
    virtio-gpu driver (type 16) brings up scanout 0 through the control
    queue (GET_DISPLAY_INFO, RESOURCE_CREATE_2D, ATTACH_BACKING — the
    640×480×4 framebuffer is a scatter-gather list past dma_alloc's
    16-page cap — SET_SCANOUT, TRANSFER, FLUSH), fills it, and proves it
    both ways: in-guest readback + command acks behind the `gpu: scanout
    up` marker, and the runner's QMP screendump asserting the centre
    pixel is the fill colour. A `gpu` profile drills it; DeviceKind
    widened (gpu=16, input=18) with the kernel's device-kind validation
    moved to enum membership. ✅ then the **surface protocol** (landed
    2026-09-07): gpusvc became a server (shared.GpuReq/GpuResp, display
    cap tag) — `create_surface` hands back a surface id, size, and a shm
    pixel buffer the client draws into; `commit{surface, rect}` copies the
    damage rect into the scanout (fbWrite walking the scatter-gather
    chunks) and flushes. The copy is the isolation boundary; a remote
    surface will be `dial NODE display`. Drilled by user/gpucli.zig (fill
    + full commit, then a centred rect + partial commit; screendump
    asserts both colours in the right places). ✅ (2) the **terminal**
    (landed 2026-09-07): user/term.zig, a surface client keeping a
    character grid — glyph blit, cursor, right-edge wrap, scroll — over
    the shared 8×16 font (moved kernel/font/console8x16.zig →
    shared/font8x16.zig, re-exported shared.font8x16, so fbcon and the
    terminal share one source). Rendering is a writeText(bytes) so the
    stage-4 seat only feeds it bytes. Drilled (profile term): renders a
    scrolling demo, host screendump asserts the cursor block, glyph
    pixels, and a clean blank cell. Was: (2) terminal as a
    surface client (glyph grid, scroll,
    UTF-8, cursor); buffer checksum + screendump of known text. ✅ (3)
    `inputsvc` (landed 2026-09-07): user/inputsvc.zig drives virtio-input
    (type 18), posts event-queue buffers, decodes EV_KEY presses; the
    runner's QMP grew `input-send-event`, the drill injects `h`/`i` and
    the driver logs their evdev keycodes (35/23) and exits on the count.
    ✅ (4) the graphical *seat* (mechanism landed 2026-09-07): the
    terminal serves `ConsReq` (the virtio-console interface) — write
    renders, read returns keystrokes from inputsvc (which gained a keymap
    + serves keys over ConsReq.read) — so a shell runs on it unchanged.
    Wired as `unit` gives (session → term → {gpusvc, inputsvc}). Drilled
    (profile seat) with a stand-in session (user/gsh.zig): the host types
    `hi⏎` over QMP, it travels keyboard→inputsvc→term→session (`gsh: line
    hi`) and back to the screen (screendump has glyphs). ✅ then the REAL
    msh (landed 2026-09-07): a `gseat` profile boots the actual shell
    (msh.msh's wiring, console from the terminal instead of a
    virtio-console) on mossfs over the block device; the drill types `echo
    hi` then `exit` on the virtual keyboard and the screendump shows msh's
    banner, prompt, the echoed command and its output — the developer
    shell on the graphical console. Remaining: only the interactive
    `zig build run` window (`-display cocoa` + device flags, in the arch
    build sections — Framework 16). ✅ (5) the **compositor** (compositing
    + z-order landed 2026-09-08): create_surface gained a rect {xy, wh}
    (zero size = fullscreen at the origin, the single-window case);
    commit recomposites the scanout — ground, then every surface bottom
    to top (clipped, via fbWrite) — so surfaces have position and
    stacking. Drilled (profile comp, user/compcli.zig): two overlapping
    windows, the later one winning the overlap; screendump checks each
    region + the ground. init's max_units 48→64 for the arc's units.
    ✅ focus + input routing (landed 2026-09-08): when the seat gives
    gpusvc a keyboard (the `compositor` unit; plain `gpusvc` has none) it
    reads inputsvc itself and owns focus — create_surface focuses the new
    surface, GpuReq.next_input returns the next key tagged with the
    focused surface, Alt-Tab cycles focus (plain Tab stays in the window).
    Drilled (profile focus,
    user/focuscli.zig): two windows, `a`/Tab/Alt-Tab/`b` typed, client confirms
    each key reached the right window. ✅ focus cue (landed 2026-09-08):
    the compositor draws a yellow border inside the focused surface's
    edges, composited last (on top in overlaps), only when it holds a
    keyboard; the focus drill now also screendumps and checks the border
    is on A and not on B's own strip. ✅ trusted-path login (landed
    2026-09-08): the compositor gained per-client identity — a client
    proves a boot-provisioned token over `attach_trusted` and earns a
    badged channel whose surfaces are the login surface. Keys reach only
    the owner of the focused surface (the passphrase cannot leak), a
    secure strip along the top (painted last, unspoofable) lights only
    while the login surface is focused, and a non-trusted surface may not
    steal focus from it. Drilled (profile trust, user/trustcli.zig): a
    greeter with the token vs. a hostile client without — refused the
    path, blind to the keyboard. ✅ per-rect composition (landed
    2026-09-08): a commit recomposes and ships only its damage rect
    (TRANSFER_TO_HOST_2D/RESOURCE_FLUSH bounded to it) instead of the
    whole 640x480; the first commit still lays the full ground, later
    ones stay bounded. ✅ concurrent input readers (landed 2026-09-08):
    a reader thread does the blocking keyboard read and rings a
    doorbell; the serve loop parks each next_input (deferred reply)
    and dispatches keys to the focused surface's reader, so any number
    of clients can read at once and the compositor never blocks.
    Drilled (profile readers): a client parks a read while another
    keeps committing. Stage 5 is complete.
    The runner's QMP socket lands first, since stages 1–3 all lean on it.
    ✅ Pointer input, stage A (landed 2026-09-09): a mouse cursor for the
    GUI. The device is a virtio TABLET (absolute position, 0..32767 per
    axis — no acceleration/warp to model), a second virtio-input device
    beside the keyboard; root already hands init every device, so the two
    land at input[0] (keyboard) and input[1] (tablet) with no kernel
    change — a unit takes the tablet with `give { device: input, index: 1 }`.
    inputsvc grew pointer serve + drill modes (one binary, the given device
    decides): it accumulates EV_ABS/EV_KEY across a group and on EV_SYN
    pushes a frame into a ring that coalesces pure moves but never a button
    change (a fast click is never lost, moves never flood), answering
    PtrReq.read with position + button bitmask. Drilled (profile ptr): the
    host moves + clicks over QMP (input-send-event abs/btn), the driver
    decodes the frame + press. ✅ Pointer input, stage B (landed
    2026-09-09): the compositor owns the cursor. Given a `ptr` channel (a
    second inputsvc, the compositor-ptr unit), it runs a second reader
    thread beside the keyboard's — same shape, own ring, same doorbell —
    scales the tablet range to the scanout, and draws a small arrow LAST in
    compositeRect (over everything, its own trusted pixels); a move
    recomposits only the union of the vacated + entered cursor rects.
    Routing is Wayland's shape: a button change or a drag goes to the
    surface UNDER the cursor (hit-tested topmost-by-z), a press also gives
    it focus (click-to-focus); a bare move never wakes a client. The event
    reuses next_input's parked-reader path; GpuResp.input became a tagged
    event (kind 0 key, kind 1 pointer with x/y/btn packed into one word, a
    payload being 3 words). Drilled (profile pointer): the host clicks a
    client's window, the client confirms the event at local (150,99) and a
    screendump confirms the arrow drawn there. ✅ Pointer input, stage C
    (landed 2026-09-09): clickable mshl widgets. renderTree records each
    focusable's clickable box; the GUI runtime's next_input became a tagged
    event, and a pointer press hit-tests the widget under it, focuses it,
    and fires a button just as Enter does (update stays a pure function of
    coarse events). Nothing about an app changes — the same view/update
    counter now takes clicks. Drilled (profile guiclick): the runtime logs
    each widget's scanout centre, the host clicks increment then quit, and
    the counter reaches count=1 by click alone. Pointer input now runs the
    whole stack: tablet → inputsvc → compositor cursor + hit-test → routed
    event → the mshl widget under it. ✅ Theming + accessibility (landed
    2026-09-09): the mshl GUI runtime draws from a semantic Palette (bg/
    surface/text/muted/title/border/focus/primary/danger/field + border &
    focus thickness) resolved from three composable appearance axes — theme
    (dark default/light), contrast (normal/high), colours (default/cb-safe,
    Okabe-Ito). High contrast bolds ground/ink/outlines/focus; cb-safe
    swaps accent+danger to colourblind-safe hues (blue vs vermillion, no
    red/green cue); meaning never colour-only (raised shape + label too).
    Widgets got depth (top-highlight/bottom-shade + border via `shade`),
    semantic button `variant` (primary/danger/default), and a small layout
    engine (row flows, column stacks, buttons auto-size). The palette comes
    from fontsvc (the appearance authority — it owns scale + merges the
    settings layers): it parses theme/contrast/colours from conf/font.msh
    and serves FontReq.appearance; guicmds resolves it per window open, so
    a user's theme + a11y switches are system-wide and ride the same push
    as the scale. ✅ Settings-UI toggles (landed 2026-09-09): the post-login
    settings desktop grew an appearance section — theme / contrast / colours,
    each a button cycling its axis, in row groups beside the scale controls;
    apply writes the whole appearance (to-data → home conf/font.msh) + pushes
    live, panel reopens recoloured, persists for next login. Bug: settings.
    merge keeps the SYSTEM layer's keys, so theme/contrast/colors had to be
    added to the system conf/font.msh too (else a user-only key is dropped).
    guishell drill drives contrast=high + colours=cb-safe and screendump-
    asserts the reopened ground is black. ✅ Fabric GUI (landed 2026-09-09):
    `gui { node: N }` runs the whole app (state+update+view) on node N over
    the fabric; the runtime becomes a pure viewer — it reconstructs update+
    view as one worker ({state,ev,apply} → {state,tree}, extending the
    isolate trick to view too), runs it per event via fabcmds.runRemote (the
    `remote` transport), renders the returned tree, threads state, and keeps
    the last good frame on a dropped round trip. Only data crosses (tree
    out, event id in). Drill `fabgui` (repo's first display on a fabric
    node): node 1 = the proven flogin fabric host, node 2 = a new `fabgui`
    profile (fabric client + graphical devices) running a counter with
    node:1; the app probes the mesh before opening, QMP fires inc×2 + quit,
    node 1 logs a remote stage per event, node 2 reports "fabgui: done
    count=2" from the remote. ✅ Persistent remote worker (landed
    2026-09-09): the stage is spawned once when the window opens and reused
    per event (mshrun's remote-stage loop no longer exits after one answer;
    fabcmds.Stage open/call/close keeps the session, re-sending the small
    app script + each event's input; the fabric proxies the kept session
    like a remote home's), so the host pays the domain spawn once, not per
    keystroke — node 1's log shows a single remote spawn for the session. An
    unreachable node falls back to running the app in-process. Remaining
    GUI/font work: subpixel (deferred — only pays off at 1:1 on a real
    panel). (Automatic per-user
    font scale on login + the settings UI landed 2026-09-09 — see the font
    arc.)
  - **The mshl GUI layer** (the arc's whole point — GUIs in mshl, not
    zig). Model (locked 2026-09-08): a GUI is a SERVICE with a pure
    `update(state,event)->state` + `view(state)->tree` split; the view
    is a declarative widget tree carrying event ids (not closures), so
    only data crosses and it is supervised/crash-only/fabric-shippable.
    ✅ Stage 1 (landed 2026-09-08): `gui { init, view, update }` is a
    hosted mshl command (user/guicmds.zig) in mshrun, gated on a display
    cap; it owns a surface, renders a column of label/button widgets
    (client-side, shared font), routes the keyboard (Tab between buttons,
    Enter fires), and drives update/view in zig via Interp.callValue so
    the app has no loop. Compositor tweak: Tab goes to the app when there
    is only one surface. Drilled (profile gui, scripts/gui-demo.msh): a
    counter written entirely in mshl. ✅ Stage 2 (landed 2026-09-08):
    a `field` text-input widget. The runtime owns the live edit
    buffers (keyed by field id, `secret` masks them) and hands them
    to `update` only when a button fires, in the event's `fields`
    record — so update stays a pure function of coarse events, not
    keystrokes. Drilled (profile guilogin, scripts/gui-login.msh): a
    login form in mshl; the host types user/pass and submits, update
    checks the credentials. Forms as a hand expects them (2026-09-24):
    a second click on a field selects the word, a third the line, a
    fourth everything; Enter in a field fires the next button after it
    (a `submit:` binding still wins); the drills sign in with Enter in
    the password field. ✅ Stage 3 (landed 2026-09-08): the GUI
    login on the trusted path (closes invariant 4, users log in via
    the GUI). `gui { trusted: true }` + the boot token makes the
    runtime attach_trusted and drive over the minted channel, so the
    login form's surface IS the trusted surface (secure strip,
    keyboard isolated); a client without the token is refused. Same
    pure view/update form as Stage 2, one flag added. Drilled
    (profile gtrust, scripts/gui-tlogin.msh): the secure strip is
    checked lit, then sign-in. ✅ Stage 4 (landed 2026-09-08): a real
    session behind the login. The `gui` form collects the credentials
    (returns them in its final state); the script then does `login
    NAME PASS` — a hosted command (sesscmds.zig, offered on a `sess`
    cap) that authenticates against usersvc, which unseals the
    identity and opens a real session on the user's home. Drilled
    (profile gsession, scripts/gui-session.msh): the whole users
    volume stack (apply + usersvc serve mode) plus the graphical
    stack; the host signs in as alice/alice-pass and usersvc opens a
    real session. The session is the console-less verifier. ✅ interactive
    session (landed 2026-09-08): the front door opens onto a real shell.
    SessReq.login takes a console cap; with it, login spawns an
    interactive msh on a graphical terminal (a compositor client, so it
    coexists with the login form — focus falls to it when the form
    closes). SessReq.wait is deferred (a helper thread) so a session that
    calls back doesn't deadlock the manager; usersvc replies by token
    (not token 0) now that concurrent calls are outstanding. Drilled:
    lconsole (login+console, no GUI) and gisession (the whole path — GUI
    form → msh on the terminal → echo/exit). ✅ Stage 6 (landed
    2026-09-08): `update` crash-isolated in a worker domain — invariant 1
    (let-it-crash) for a GUI app. Opt in with `gui { isolate: true }` and
    the runtime runs `update` in a separate mshrun worker (the `spawn`
    machinery, workcmds.zig): it reconstructs update's source (params +
    body) as a `$in`-reading script, spawns the worker once, and `call`s
    it per event with `{ state, ev }` — only data crosses. A call that
    returns no value (the worker raised, or its domain faulted) is
    contained: log, tear the worker down, spawn a fresh one, drop the
    event, keep the last good state. Two lessons: workcmds.callConn
    returns the *unwrapped* value and keeps raised/crashed distinct; and
    an empty record `{}` now round-trips through the data parser (it was
    read back as an empty block → nothing, so any value with an empty
    record failed to cross the worker channel). Drilled (profile gboom,
    scripts/gui-boom.msh): a "boom" button whose update runs away; the
    runtime logs recovery, a later "increment" reaches count=1, and the
    leak bar proves the discarded worker was reclaimed. ✅ Post-login GUI
    shell (landed 2026-09-09): what the front door opens onto, made
    graphical — the session's whole UI is a GUI, running as the user in
    their own session domain (the honest model: per-user isolation holds
    for the desktop, the trusted login above is untouched). Reuses the
    session machinery whole: the GUI front door's manager
    (usersvc-guishell) holds a display + font cap, so spawnSession picks
    the init image in mode 3, flags the spawn arg (`3 | (1<<8)`) as a GUI
    session, and forwards the caps in; init reads the flag and loads the
    GUI session template (conf/sessiongui/ → mshrun on
    scripts/gui-shell.msh, a desktop with a "log out" button) instead of
    the console one. Login form and session shell are two GUIs on the one
    compositor — the form focused while typing, its surface closing on
    submit, the shell's fresh surface taking focus (createSurface hands a
    new surface focus when no trusted surface holds it) so logout has the
    keyboard; `login` blocks until the shell returns done:true, which
    unwinds the session domain the same way a console session does.
    Nothing new in the compositor or GUI runtime — the shell is a GUI
    service like any other. Drilled (profile guishell,
    scripts/gui-shell.msh): sign in as alice, wait the session shell's
    second `gui: ready`, Enter fires logout → `gui: shell exited` →
    session closed → greeter's `gui: session ok who=alice` → clean
    shutdown. ✅ Rendering pass
    (landed 2026-09-08): the scanout went to 1024×768 (shm_max_pages rose
    384→768 for a full-scanout surface), the GUI font is drawn 2× crisp
    (EPX and bilinear-AA both tried and rejected — blobby / blurry on a
    1-bit font), and the layout got real chrome (centred
    680×460 window, title rule, padding, outlined button/field boxes). Plus
    `zig build run-gui` to drive any GUI profile by hand over VNC. ✅
    System font service (landed 2026-09-08): real vector type. lib/font.zig
    is a from-scratch TrueType rasterizer (SFNT + glyf outlines + 4×
    supersampled AA fill, host-tested); user/fontsvc.zig loads the bundled
    IBM Plex Sans/Mono (OFL) from the boot archive, owns the family-per-role
    + scale settings, and rasterizes glyphs into a shared coverage atlas
    clients blit from (it never draws — rendering stays client-side, only a
    glyph bitmap crosses); the mshl GUI runtime is the first client (lays
    out proportionally, falls back to the bitmap if no `font` cap). Both
    outline flavours (TrueType `glyf` + OpenType `CFF `) and every container
    (WOFF, WOFF2) converge on the same rasterizer. The whole point — one service every text program
    goes through, so scaling is consistent (accessibility) the way Linux
    never manages. ✅ Settings scale (landed 2026-09-08): fontsvc reads
    conf/font.msh (the system settings layer, via mshl + lib/settings) for
    the per-role sizes and a single `scale`; every size is scaled, the GUI
    lays out from the scaled metrics, so one `scale: 1.5` resizes the whole
    UI and the layout reflows (proven — 16px→24px, buttons/rows grew). The
    per-user layer plugs into the same merge; a session pushing it (and a
    post-login GUI to show it) is next. ✅ Font registry / custom fonts
    (landed 2026-09-08): fontsvc scans assets/fonts in the archive and
    registers every .ttf by its family name (lib/font familyName from the
    `name` table); conf/font.msh selects a family per role (ui/title/mono),
    so installing a font is dropping the .ttf there + naming it — the
    system's typographic personality is data (proven: a serif title beside
    a sans body). Three bundled: IBM Plex Sans/Mono/Serif. ✅ Terminal on
    fontsvc (landed 2026-09-08): the console is a monospace grid that takes
    the mono role's advance/line as its cell, caches each byte's glyph from
    fontsvc locally (no per-char IPC once warm), and blits from the atlas —
    so the post-login shell renders in real IBM Plex Mono at the system
    scale (bitmap fallback kept). ✅ Filesystem font install (landed
    2026-09-08): fontsvc in fs mode (arg 1 + a fonts-dir view) lists the
    assets/fonts tier on mossfs and reads each .ttf off the filesystem, so
    a dropped font persists and loads with no OS rebuild (the diskless
    default still reads the archive); the gboom drill renders through it
    and asserts the families log tagged (fs). ✅ Live rescan (landed
    2026-09-08): a `rescan` request re-scans the fonts dir, so a font
    dropped in at runtime registers with no restart; the fontrescan drill
    (fontcli copies a .ttf in + rescans) proves it. Fixed an init bug it
    exposed: quoted give strings (fs paths) were slices into the per-unit
    parse arena and dangled as units grew — now copied to a persistent
    pool. ✅ WOFF (landed 2026-09-08): a `toSfnt` front-end decompresses
    a zlib-wrapped SFNT (std.compress.flate, freestanding) before parse; an
    SFNT input passes through untouched. ✅ OTF/CFF (landed 2026-09-08):
    Font.parse accepts a `CFF ` table (no glyf/loca) and a Type2 charstring
    interpreter (INDEX/DICT parse → CharStrings + global/local subrs →
    moveto/lineto/curveto with cubic Béziers, hint + subr ops, width dropped)
    emits an all-on-curve outline the same scanline fill renders; non-CID
    only (CID → Unsupported). The fontrescan drill now installs two real
    fonts live — IBM Plex Serif (WOFF) + Source Code Pro (OTF/CFF) — and a
    host test rasterizes a hand-built minimal CFF. ✅ Brotli decoder (WOFF2
    stage 1, landed 2026-09-08): lib/brotli.zig, a from-scratch RFC 7932
    decompressor (LSB-first bit reader, bit-reversed canonical prefix
    codes, block/context machinery, distance ring buffer, the 122 KB
    static dictionary + word transforms embedded as RFC data from the MIT
    reference); straight-through (output buffer is the window, size known);
    fuzz-validated against `brotli` across 70 corpora × all quality levels;
    freestanding-safe for fontsvc. ✅ WOFF2 (landed 2026-09-08):
    lib/woff2.zig over the Brotli decoder — parses the WOFF2 header/directory
    (UIntBase128, 255UInt16, known-tag table), Brotli-decompresses the table
    data, and reverses the glyf/loca transform (seven sub-streams → per-glyph
    outline reconstruction: triplet-packed coords, re-encoded flags + deltas,
    bbox computed where omitted, composites sized from their flags, loca
    rebuilt); untransformed tables copied, rare hmtx transform refused. toSfnt
    gained an allocator (fontsvc passes a reset-per-font scratch); .woff2
    installs like any font. Validated byte-identical rasterization of every
    glyph of Source Code Pro (296) and IBM Plex Sans (1025, 485 composites).
    The fontrescan drill installs all three front-ends live (WOFF/OTF/WOFF2).
    Every real font file now loads. ✅ Per-user font-scale push (landed
    2026-09-09): fontsvc is a singleton (one atlas, one scale), so a
    per-user scale = the logged-in user's scale pushed to the shared
    service for their session. fontsvc keeps the system layer's text +
    gained a `reconfigure` request: a client stages the user's font.msh in
    the request buffer, fontsvc merges it over the system layer (same
    lib/settings.merge, locked keys) and re-applies scale/sizes/families;
    an empty push reverts (logout). A user overriding only `scale` keeps
    the system sizes, so scale 1.5 over ui:16 → effective 24px for every
    client. Drilled (profile fontscale): fontpush (the fontrescan-client
    idiom) reads a user layer, pushes it (ui→24px), reverts on logout
    (→16px). ✅ Automatic push on login (landed 2026-09-09): the post-login
    GUI shell (graphical console arc) runs as the user, so it reads its own
    home conf/font.msh and pushes it — automatically, reverting on logout.
    Two pieces, both in the user's session domain: a HOME SKELETON (the
    session's init, mode 3, copies the archive's conf/skel/* into a fresh
    home's conf/ on first login for any file it lacks — today font.msh, a
    { scale: 1.5 } starter; never overwrites the user's own) and the PUSH
    as an mshl step (a `sessionfont TEXT` hosted command in guicmds pushes
    a layer via reconfigure, empty reverts; the shell `cat`s conf/font.msh
    and pushes before the window opens, reverts after it closes). The
    guishell drill now asserts the scale rides the session (up 16px →
    reconfigured 24px on login → reconfigured 16px on logout). ✅ TrueType
    hinting, stage 1 (landed 2026-09-09): lib/tthint.zig, a from-scratch
    TrueType bytecode interpreter — a 26.6 stack machine with the full
    graphics state (proj/free/dual vectors, ref points, zone pointers,
    super-round, cut-ins, deltas), storage, a scaled CVT, user functions
    and glyph+twilight zones. Runs fpgm (define functions) + prep (per-size
    setup); essentially the whole opcode set is implemented (a called
    function uses any of it). Best-effort: any error → fall back to the
    unhinted outline, so rendering never breaks. maxp is NOT trusted (real
    fonts under-report — IBM Plex Mono claims maxFunctionDefs=0 with an
    fpgm that defines functions), buffers use generous minimums. Bug paid
    for: MINDEX was net −2 not −1 → prep's deep MINDEX/ROLL/IF chains
    desynced the stack. Verified: a synthetic fpgm+prep unit test + IBM
    Plex Mono's real fpgm+prep clean across ppem 8–48. ✅ Stage 2 (landed
    2026-09-09): glyph fitting, wired. rasterizeHinted loads a simple
    glyph (composites fall back), scales points to 26.6, appends the 4
    phantom points (side-bearing/advance + bbox top/bottom), runs the
    glyph program via hintGlyph (the program calls IUP itself), and feeds
    the fitted points into the same scanline fill (fillOutline split out
    of rasterize; hinted path passes pixels with scale 1). Linear advance
    kept, so hinting changes shape not layout. fontsvc caches one hinter
    per (family, device ppem). Best-effort throughout: any error → plain
    fill. Verified: a host test (IBM Plex Mono 'H' hinted has strictly
    fewer mid-grey edge pixels than unhinted) + the term drill asserts
    "fontsvc: hinting 'IBM Plex Mono' at 15px" live; both bundled hinted
    families (Mono, Sans) grid-fit clean at 15/16/22/24px. ✅ Settings UI
    (landed 2026-09-09): the post-login shell became a font-scale settings
    desktop (mshl). update stays pure (smaller/larger step ±0.25 clamped
    [1,3]); apply/logout are pipeline steps after the gui returns — apply
    does `save "conf/font.msh" { scale }` into the user's home + `sessionfont
    (cat …)?` to push live, then recurses (def panel) to reopen at the new
    scale; logout reverts (bare sessionfont). Persist and apply are the same
    file (save writes, cat reads back for the push), so a setting outlives
    the session and resizes it live. guishell drill drives it: login auto-
    applies saved 1.5 (24px) → smaller+apply persists+pushes 1.25 (20px),
    panel reopens → logout reverts (16px). ✅ fabric-remote GUI (landed
    2026-09-09: `gui { node: N }`, the runtime a pure viewer — see the mshl
    GUI arc). ✅ rounded widgets + a live clock (landed 2026-09-09):
    anti-aliased `fillRoundRect`/`panel` give buttons and fields soft
    corners and a focus ring; `next_input_tick { ms }` + a compositor timer
    on the input doorbell let a GUI re-render on a tick with no busy-wait,
    and the login (`gui-session.msh`) shows a live `HH:MM:SS` + date from
    `(date)`. Open: subpixel (deferred — only pays off at 1:1 on a real
    panel, not the VNC/2× dev path); ✅ locale-agnostic formatting from
    CLDR (stages 1–2 landed 2026-09-09: `lib/locale.zig` formats numbers,
    dates and money from a compact `assets/locale/cldr.db` distilled by
    `tools/cldrgen` from vendored CLDR 48.2.0; en-US/de-DE/fr-FR/ja-JP;
    `fmt-number`/`fmt-int`/`fmt-money`/`fmt-date`/`fmt-time`/`locales`
    commands, the GUI clock migrated onto them, the `locale` drill; read
    and live-reloaded from the assets tier the trust-roots way); ✅ the
    network auto-updater (stage 3 landed 2026-09-09: `user/localeupd.zig`
    fetches a fresher `cldr.db` over TLS on a `timer_arm` interval,
    validates it by parsing, and atomically installs it into the assets
    tier — moss's first internet-auto-update path; the `localeupd` drill
    proves the loop with an openssl `-WWW` fixture like the `dot` drill's
    roots-swap). Open: more locales, plural rules, relative time, and tz
    data as schema extensions; a per-user default locale (seed the
    formatter's default the font-scale way).
    (Pointer input landed — see the graphical console arc.)
  - **Boundary:** `gpusvc`/`inputsvc`/terminal are `user/*.zig` and the
    DeviceKind/font changes are `shared/`+`user/` — all M3. The QMP,
    `-display`, and `-device` wiring in `tools/runner.zig` and `build.zig`
    is partly in arch sections (Framework 16); the drivers and their
    deterministic drills proceed independently of it.
- **A graphical file explorer**: browse files and showcase moss's FS — the
  capability-scoped views (open a folder as a read-only sub-view; revoke),
  the encrypted/read-only volume badges — and its mesh. Chosen scope
  (2026-09-10): a two-pane sidebar UI, and *remote browsing* over the fabric
  (a real distributed-fs subsystem, since browsing another node's disk is
  not wired today). Staged: (1) UI — a scrollable/selectable list + two-pane
  split widget; (2) the local two-pane explorer app; (3) an `fs-derive` mshl
  command for read-only sub-views; (4) the remote-browse subsystem (an
  inline, fabric-friendly browse protocol + a per-node read-only browse
  service reached by name; the sidebar lists live nodes and browses one).
  ✅ Stage 1 (2026-09-10): the `list` widget (a clipped, scrollable viewport
  over `{id, cells}` rows with optional columns, a scrollbar, runtime-owned
  scroll/selection keyed by id, click + arrow-key + Enter, firing `{id, row,
  activated}`) and the `split` widget (sidebar + content); arrow keys added
  to the keymap; the `listdemo` drill. Lesson: a `map`-built view value held
  across GUI renders corrupts (mshl frees the call scope it lives in between
  renders); literal and `ls`-arena rows are stable, so the explorer (rows
  from `ls`) is unaffected. ✅ Stage 2 (2026-09-10): the local two-pane
  explorer (`boot/scripts/explorer.msh`) — a Places sidebar + a file list
  (name/kind/size, dirs first), Up/breadcrumb, and a footer stating the
  volume's capability facts (encrypted, read-only). New `fs-rows` command
  builds arena-stable `{id, cells}` rows; `df` gained a `read_only` field;
  `fs-parent` backs Up. The `explorer` drill browses the disk root; a Files
  pill launches it in the desktop over the session's home view. ✅ Stage 3
  (2026-09-10): capability-scoped views in the explorer — "Open read-only"
  derives a narrower, read-only sub-view of the current folder and browses
  inside it (crumb `[scoped]`, footer read-only, Up cannot escape), "Leave
  view" revokes it. A view stack in mshrun (`view_chan`/`view_buf` + three
  `fs-derive`/`fs-leave`/`fs-derived` commands as `fscmds` host hooks);
  monotone read-only is a real capability boundary. The drill mints a
  read-only sub-view and confirms `depth=1 ro=yes` over a read-write base.
  ✅ Stage 4a — remote file listing over the fabric (2026-09-10): a per-node
  read-only browse service (`boot/scripts/browse.msh`, unit `browse`, given a
  read-only view + `{fabric, unit:fabsvc}`) publishes itself as `"browse"`;
  a client (`browse-cli.msh`) on another node `dial`s node 2 and `call`s it
  with a path, receiving that folder's `fs-rows` back inline over the session
  buffer. The 2-node `browse` drill proves it: node 1 reports "node 2 root
  has 8 entries." Lessons: (1) a profile that certifies a fabric identity
  must include `rngd` — `getrandom` is fail-closed, so without the seeded
  pool `certifySecret` times out at 5s and the unit never wires; (2) the
  24-byte unit script-path cap silently truncates (`browse-client.msh` →
  `browse-client.ms`, "not in the boot archive") — keep script names short.
  ✅ Stage 4b — remote browse in the explorer GUI (2026-09-11): the
  explorer's sidebar gained a **Network** section listing live fabric peers
  (`net-rows`, from `FabReq.members`); selecting one browses that node's
  files in the right pane over the fabric (`browse-rows NODE PATH` dials the
  node's `browse` service — cached per node — and returns its `fs-rows`),
  the same two-pane UI whether the files are local or a node away. Both new
  commands build arena-stable rows (like `fs-rows`), so the GUI holds them
  across renders. The `netbrowse` drill proves it end to end: node 2's GUI
  explorer lists and reads node 1's files ("node=1 rows=8") over a certified
  fabric link. **The file-explorer arc is complete.** (`workcmds` is now
  always wired — every command self-guards on its cap — so the one explorer
  script runs local-only or networked; a fabric-free GUI's `net-rows` just
  returns no peers.)
- **A desktop shell (macOS-inspired)**: movable windows with titlebars, a
  dock of running apps, a top menu bar (clock + system menu + app menus),
  and capability-gated user/system settings. ✅ Stage 1 — movable windows
  (landed 2026-09-09): the compositor gained `move_surface` + click-to-raise
  and 16 surfaces; the mshl runtime draws a macOS traffic-light titlebar
  (close works, min/max stubbed) that drags the window; each window
  `register`s for a unique compositor badge so several coexist; a fast
  drag no longer drops its release (the compositor queues pointer events
  for a client that is briefly unparked); `width`/`at` place windows; the
  `desktop` drill drives two windows (move/raise/close). ✅ Stage 2 — the
  top bar (landed 2026-09-09): `gui { bar: true }` is a resident, pinned,
  chrome-less menu bar — a system menu whose dropdown is a real second
  surface (opaque surfaces can't overlay in-place), a live clock+date via
  `fmt-time`, and a reserved strut so windows open below it; the `topbar`
  drill opens the menu and selects Log Out. ✅ Stage 3 — the dock (landed
  2026-09-10): `gui { dock: true }` is a resident, pinned bottom bar of app
  pills that **launch** their units on a click; a GUI process holding
  init's front channel gains a `launch NAME` command (mshrun now wires the
  init cap to the worker commands, and `launch` fire-and-forgets a
  `connect_named` so init starts the unit and its own display give opens
  its window — no new syscall, `connect_named` ignores the boot profile so
  a lazy unit starts on demand); Escape ends the dock (the keymap learned
  Escape → 27, which also lit the top bar's dead Escape-dismiss); the
  `dock` drill launches a window, closes it, and Escapes to shut down.
  ✅ Stage 4 — settings, capability-gated (landed 2026-09-10): the
  post-login shell became a two-pane settings app (you: appearance, saved
  to the home layer + pushed live; system: the default locale). It
  introduced moss's first privileged-user notion — `admin: true` on a
  `system.msh` user entry, written into the record by `apply` and read at
  login; an admin's GUI session gets a read-WRITE view of the system
  settings tier (`conf/app`), everyone else read-only (the writable cap IS
  the gate). A `sysconf-*` command group (confcmds) reads/writes
  `conf/app/<name>.msh` and reports writability via `statfs` (its
  `encrypted`+`read_only` folded into one `flags` word — a 4th message
  field overflowed the 4-word IPC). fontsvc now honours a `locked: [...]`
  list from its system layer (`conf/font.msh` locks `theme`), so a locked
  key can't be overridden by a user's layer — `lib/settings.merge` already
  supported it; nothing used it before. The `guishell` drill proves
  admin-write + locked-theme end to end. ✅ Stage 4b part 1 — a per-user
  locale (landed 2026-09-10): the you-pane gained a locale preference with a
  live date/number sample, saved to the home layer (conf/locale.msh) and
  pushed with `sessionlocale` (parallels the font-scale push); the manager
  forwards a locale cap to each GUI session; the guishell drill cycles it to
  de-DE. ✅ Stage 4b part 2 — a shared locale service (landed 2026-09-10):
  `localesvc` parses the CLDR db once and formats numbers/dates/money on
  request (fontsvc's client model: register + per-client buffers), holding
  the session's locale; localecmds became a thin client and the `.locale`
  cap turned from an assets view into the service channel — so a
  `sessionlocale` push now drives every process on the session (the top-bar
  clock, a shell's fmt-*), truly session-wide. ✅ Stage 4b part 3 — the
  finishing touches (landed 2026-09-10): the font service reports which
  appearance axes the system layer locks (packed into the appearance reply)
  and the settings app renders a locked control (theme) as a non-editable
  label, not a button; and a `guishellro` drill signs in bob (non-admin) and
  confirms admin=false + a read-only system pane — the other side of the
  admin gate. **Stage 4 is complete** (both panes, the admin gate, locked
  keys enforced and shown, per-user + session-wide locale). ✅ **THE COMPOSED
  DESKTOP (landed 2026-09-10) — the end product.** The post-login GUI session
  (`conf/sessiongui/`, the `guishell` profile) is now a full desktop: it runs
  the top bar + dock (eager) together on the shared compositor/fontsvc/
  localesvc and launches app windows on demand (the settings app + a demo,
  lazy units the dock/`Settings…` start via the session init's front
  channel). The top bar owns session appearance (applies the user's saved
  font/locale at login — its own clock follows the shared locale — reverts on
  Log Out) and is the essential unit. Pure composition — no kernel/session
  change. The `guishell` drill is now the full integration test (login →
  bar+dock → launch a window + settings → log out via the bar → teardown);
  `guishellro` runs it as a non-admin. Lessons: a session's budget must cover
  every concurrent unit (bumped user 12→96 MB, per-unit 24→16 MB after a
  `QuotaExceeded`); the unit `script:` path caps at 24 bytes. `run-gui
  -Dgui-profile=guishell` boots it interactively. **Minimize/restore**
  landed 2026-09-10: the amber traffic-light hides a window (a new
  compositor `set_visible` flag — retained buffer, focus falls to the
  topmost visible surface — not a teardown), and clicking the app's dock
  pill again restores it. The compositor gained `set_title` (a window names
  its surface, ≤16 bytes) and `restore_titled` (show + raise + focus by
  title, waking the owner with a new `kind` 3 restore event to repaint);
  the dock's `update` now `restore-window $ev.title` first and only
  `launch`es when nothing by that title is up, so a pill click restores
  rather than relaunches (the per-click log became "dock: activate"). The
  `guishell` drill minimizes the demo window and restores it from its pill.
  Then (2026-09-24) the pill is a switch — `toggle_titled`: hidden comes
  back, frontmost hides (the owner hears a `kind` 5 and parks), behind
  comes forward — and an app not on the dock gets a pill while it runs
  (the view adds `apps | where running | where dock == false`); a wake
  the owner had no reader parked for is kept on the surface and delivered
  on its next park instead of being dropped, and the dock re-announces
  its pills when their count changes. The dock-pill-click flake (a drill
  a gate since 2026-09-17) fell out of the same log: a pointer event
  queued for a busy surface was flushed only on the next pointer event,
  never when its owner parked — a click in the dock's tick render waited
  for the mouse to move; `next_input` flushes the queue now.
  **Dock running-mark clearing** landed 2026-09-10: a pill's *running* dot
  is polled live — a new `unit-up NAME` mshl command asks init for its unit
  list (init reports a dead unit as down) and the dock's `view` calls it per
  pill with a 1 s `tick` re-render, so the dot lights on launch and clears
  on its own when the app exits (a crash as much as a clean exit); the dock
  keeps no *running* state. **A subtler focus cue** landed 2026-09-10: the
  loud yellow compositor border is gone; instead a window dims its own
  chrome (grey traffic lights + muted title) when unfocused, the macOS
  convention. The compositor tells a window its focus changed with a new
  `kind` 4 input event (`pumpFocus` diffs each surface's focus against what
  its owner was last told), and the runtime redraws accordingly; raw input
  clients now filter to keystrokes since the channel also carries ticks,
  restores, and focus events. **Maximize** landed 2026-09-10: the green
  traffic-light fills the work area (below the bar, above the dock) and a
  second press restores the previous geometry; since surfaces are fixed-size
  a resize is a destroy + recreate at the new geometry (reusing close/open),
  and the work area is computed the same way the dock sizes itself so the
  maximized window stops above it. The **scanout grew to 1280×1024** (from
  1024×768) 2026-09-10 for more room: gpusvc `fb_w`/`fb_h` + runtime
  `scanout_w`/`scanout_h` + run-gui `xres`/`yres`, and three limits moved
  with it — `shm_max_pages` 768→1280 (a full-scanout surface), the global
  `shm_account` 16→64 MB, and the `dma_alloc` per-call cap 16→64 pages so
  the framebuffer's scatter-gather backing is 20 mapping-windows not 80
  (past a domain's `max_mappings`). **Windows cascade** 2026-09-11: apps
  without an explicit `at:` all open centred, so two of them (the file
  explorer + settings) landed a dozen pixels apart — the newer all but
  hiding the older, reading as "one window at a time." The compositor now
  nudges a window (opt-in `gpu_place_cascade` on `create_surface`) off any
  it would land squarely on; since the client owns position, `created`
  returns the placed origin and the runtime adopts it. The `cascade` drill
  opens two centred windows and asserts they land a titlebar apart. Also
  owed (desktop polish, separate): a
  wallpaper (the ground is a solid fill today). Decisions: client-drawn
  decorations via the shared runtime +
  compositor move/raise; real multi-process windows; admin = a policy bit
  on the record, not an identity, surfaced as a writable cap.
- **A terminal app**: a full interactive msh REPL in a desktop window,
  clean chrome, with scrollback, resize reflow, copy/paste (critical), and
  a tabbed interface for several terminals. ✅ Stage 0 — the shared window
  frame (landed 2026-09-11): the titlebar/traffic-lights/drag/snap/focus
  chrome + surface lifecycle + drawing prims + system font moved out of the
  mshl runtime into `user/windowframe.zig`, so `guicmds` and the terminal
  share one implementation (pure refactor; every GUI drill unchanged). ✅
  Stage 1 — a windowed terminal (landed 2026-09-11): `user/term.zig` gained
  a windowed mode (arg 2) that renders its glyph grid into the frame's
  `contentRect()`; `pumpKey` folds the frame's pointer/focus/repaint events
  in with keystrokes (close ends it, resize re-lays the grid). It serves the
  same `ConsReq` a shell speaks, so it is wired like the serial shell
  (`console = unit gui-term`); the standalone `terminal` drill types a
  command + `exit`, and a dock Terminal pill launches the session's own
  `terminal` unit (a full msh in a window on the user's home). *Lesson:* the
  check runner is sequential — a hung drill is never starved by other
  drills, so read the kernel dump/trace ring, not a contention story; this
  hang was a stale marc archive during editing, and the watchdog/timeout
  widening was reverted. ✅ Stage 2 — scrollback + a real text model (landed
  2026-09-11): the terminal stopped drawing glyphs straight to pixels and now
  keeps a ring of logical lines + an active line, with a small VT parser
  (`\r`, `\x1b[C/D/K/J/H`) folding a shell's escapes into the model and a
  renderer soft-wrapping it to the viewport. Scrollback pages with Page
  Up/Down (inputsvc maps them to two private bytes the terminal intercepts);
  a width-independent model is what makes reflow nearly free. ✅ Stage 3 —
  resize reflow (landed 2026-09-11): resizing (the green maximize dot, or an
  edge snap) re-fits the grid and re-renders the model at the new width — long
  lines re-wrap, scrollback survives (the drill maximizes and pages back to
  the top). No `ConsReq` size event was added: nothing adapts to terminal
  width today (tables size from content, the editor is width-agnostic), so it
  would be an API with no caller — deferred to the first width-aware program.
  ✅ Stage 4 — copy/paste (landed 2026-09-11): a new clipboard service
  `clipsvc` (the fontsvc/localesvc shape — register + attach a buffer +
  set/get one shared value), reached as the `clip` cap and instantiated
  per-session so a copy stays private to a user. In the terminal, a mouse
  drag selects text (tracked in model coordinates, so it survives scroll and
  reflow), releasing copies it, and a middle-click pastes (the X11 gesture —
  inputsvc gives no Ctrl modifier, so Ctrl-V is unavailable); a paste drains
  one byte per read as if typed. The windowed terminal is complete and
  usable through here. **Tabs** (several msh sessions in one window) were
  deferred to their own future arc rather than half-built: N tabs need N
  shells multiplexed through one terminal, and the clean design is a
  console-multiplexing seam (an optional `register` handshake on `ConsReq`
  so each tab's shell attaches to one terminal with its own badge, the
  fontsvc/localesvc shape) — a deliberate change to the shared console
  protocol worth designing on its own terms, not as a rider here.
- **A terminal with tabs (console multiplexing)**: several `msh` sessions
  in one terminal window, with a tab bar to open / switch / close. The
  shape (decided against two alternatives — a terminal that spawns its own
  shells, which would make it a privileged mini-init; and a separate
  tab-manager process): keep shells as init units and multiplex them in the
  terminal, giving `ConsReq` an optional `register` step so each shell
  attaches to the one terminal with its own badge (a tab), the terminal
  holding one text model per tab and rendering the active one. Keeps init
  minimal and the mechanism in userspace; the open questions are dynamic vs
  fixed-max tab count and how keystrokes route to the active tab only.
- **MCU leaf-node runtime**: a tiny bare-metal/RTOS runtime for MCU-class devices (Pico 2 / RP2350 and kin) that speaks Moss protocols over serial/USB/network and registers with a node's fabric server, appearing in the pool as typed channels (sensors, actuators) — sandboxed and interposable like any cap, no MMU required. The `shared/` protocol types cross-compile to `thumb-freestanding` unchanged; the device *joins* the OS rather than running it.
- POSIX personality as a userspace layer, if ever warranted.

**Kernel**

- The tick is 10 ms (2026-10-08; 100 ms before): every sleep and
  timeout rounds up to it, preemption is per tick, and there is no
  tickless/one-shot timer — an idle machine takes 100 interrupts a
  second per core.
- ✅ The .bss is populated on first touch (2026-10-08; aarch64 only —
  x86_64 still maps the whole image at spawn until its page-fault path
  calls `domain.faultIn` and its HAL grows `userPagePresent` /
  `settleMappings`). The budget is still charged whole at spawn, so a
  frame shortage at touch time (physical RAM, not budget) kills the
  domain with a named log line where the old spawn would have been
  refused with no_space; a domain holding a device is populated whole.
- ✅ An idle core steals a ready thread from a loaded one (2026-10-08);
  placement at wake stays round-robin with no load awareness, and a
  running thread is never moved while its core has work.
- An unexplained GUI stall (2026-10-09): two of thirteen browser-drill
  runs went silent after a click — no log line, no re-render, and no
  hang dump for minutes, which is what a core 0 stuck with interrupts
  masked looks like, since core 0 keeps time and the hang deadline is
  a sleeping thread. Not reproduced in 24 further runs after the
  compositor's tick conversion was fixed (`msToTicks`; every window
  had ticked ten times too often). Each core now watches the others'
  tick counts (`timer.watchCores`) and a QMP-driven drill's failure
  dumps every vCPU's registers, so the next one carries evidence.
  The watchdog has fired once since: a headless `guishell` boot under
  HVF (QEMU's emulated GIC with an ITS, the host busy with another
  QEMU), four seconds in, right after fssvc verified its key — cores
  0, 1 and 2 had ticked 14–16 times and core 3 had reached 314, so
  three cores' timer interrupts stopped at the same moment, with
  `idle`, `blk` and `fs` current on them. No register dump that time
  (QEMU was killed before `info registers`); twelve more boots were
  clean. A scratch boot script that dumps the vCPUs on a panic is the
  way to catch it (`tools/guidrive.py`'s QEMU line, `-qmp`, then
  `human-monitor-command info registers -a`).
- One notification per interrupt line (`irq.bind` answers Busy to a
  second): fine with an ITS, where every device has its own LPIs, but
  on four shared INTx lines (HVF's hardware vGIC, a board without an
  ITS) a fifth device loses its line. Shared level lines — deliver to
  every binding, re-enable when any acks — are the fix; the HVF mode
  uses QEMU's emulated GIC with an ITS meanwhile.

- Every pool is static and small: 16 domains, 64 threads, 64 channels,
  64 notifications, 64 shared buffers, 256 client badges, 16 devices,
  64 LPIs, 64 window mappings per domain. Shared-buffer pages are
  charged to one global account rather than the creating domain.
- Budgets are caps, not guarantees; a CPU partition keeps other domains'
  code off a core, not the tick or the shared caches.
- Reaping is polled once per tick; event-driven reaping is a cheap win
  if latency ever matters.
- `getrandom` is not interposable (randomness is not authority); a
  domain that must see deterministic randomness is a future manifest
  option, not a proxy.
- `dma_alloc` pages are never freed before the domain dies.
- The hang watchdog (dumps, trace ring) exists only in the system
  drills; the kernel-driven drills rely on the runner's timeout.
- Side channels are not addressed beyond the stated stance.

**IPC**

- Shared buffers do not cross the fabric (shm by design; a session's
  buffer *contents* do, diffed — see the bulk transport). Notifications
  now do: a `signal` published on the fabric is rung across nodes by a
  one-way `fw_notify` frame (landed 2026-09-09), fire-and-forget.
- A call cannot be cancelled except by the caller's death; a server's
  `recv` waits on one channel only (no select — services multiplex
  with bound notifications and worker threads); one waiter per
  notification.
- The async ring transport exists for the block path only.

**Boot and init**

- Unit files carry test key material beside them (`conf/fs.key`,
  `conf/fabric/root.seed`).
- A `run` argument reaches a program only as the path of a view, and
  is 24 bytes of text.
- Restart budgets are per boot and never replenish, unless the unit
  gives `restart: { period: S }` (a life of S seconds refills it).
- The session template is the archive's; a home's `conf/units/`
  replaces it wholesale.

**Devices**

- Bus 0 only: no bridges, no 64-bit BARs placed outside the 32-bit
  window.
- One interrupt line per device (`irq_bind` accepts offset 0 only).
- No MULTIPORT virtio-console: more seats mean more devices.
- Legacy and transitional virtio devices are not supported (by design).

**Storage and filesystems**

- Hard links are deferred until the view-exclusivity design answers how
  one file may appear under two views; rename across parent
  directories is refused (no ancestry walk).
- A directory holds at most 512 hash buckets (about 32 K entries); a
  two-level table is the next step.
- Rollback of up to eight transaction groups by zeroing newer
  superblock slots is possible for someone with the disk (no external
  anti-rollback state); MAC tags are 64-bit by format; plaintext
  allocation metadata leaks fill and churn patterns; torn writes are
  detected, not repaired.
- A home volume's 8 MB capacity is reported, not enforced.
- 32 views per filesystem service, 8 open files per view, 8-page view
  buffers (32 KB per operation).
- `save` (and `>`) writes rendered text; `to-data` is the data form.
- Whole-stack throughput headroom, in likely order: the Debug kernel's
  syscall and IPC paths, per-block XTS/MAC call overheads in fssvc's one
  thread, read pipelining beyond one readahead window.

**The shell**

- History kept between sessions, and Ctrl-R (2026-12-04; DESIGN, "The
  shell's history is kept, and searched"): `state/msh.history` in the
  shell's own view; the shell drill's second boot finds the first's
  lines. NOT YET RUN ON THE BOARD, where the listed form (a terminal
  that answers) is first seen for real. Open: the graphical terminal
  is one line at a time and gets the one-line form, so a list there
  needs cursor-up in `term`; two shells on one view each write the
  whole file, the last one's wins; no `history` command.
- A restart lost what the filesystem had not committed (seen on the
  board 2026-12-04: the line `restart-with "debug=nvme"` was not in
  the history afterwards). FIXED the same day under QEMU on both ports
  (DESIGN, "Durability is batched"): init asks the filesystem to sync,
  and has its answer, before it destroys anything. The shell drill's
  second boot now requires the `exit` that ended the first. On the
  board (the user, 2026-12-04): `power restart` is in the history
  after the restart. Open: a filesystem that never answers holds the
  shutdown for ever (no call has a time limit); writers run until
  they are destroyed, so a write taken after the answer is not
  covered.

**The log**

- How much a program says (2026-12-04; DESIGN, "How much a program
  says"): warn / info / debug per program, told at start from the
  boot's arguments (`quiet`, `debug=a,b`, `debug=all`); the blk drill
  boots `quiet debug=blk,partdrill,sdhci,nvme` and requires nvme's
  debug-only line and the absence of init's. Run on the board
  2026-12-04. The failures among the lines written before it are
  relabelled warnings (some 340; DESIGN, "Which lines are warnings").
  Open, in the order meant:
  - `quiet` becomes what a real boot's arguments say (the Pi's
    cmdline.txt, the x86_64 image's limine.conf); the drills read
    info lines and stay as they are. NOT YET: no boot, drill or board,
    has been read under `quiet` since the relabelling.
  - The lines that are only for whoever is debugging a driver (the
    Pi's `pciebrcm`, `rp1clocks`, `thermal`, `sdhci`, `nvme` printing
    registers as found) move to debug, once the board can be booted
    with `debug=`.
  - Setting the boot's flags on an installed system (2026-12-04;
    DESIGN, "Setting the boot's flags from the running system"):
    `boot-flags`, `boot-flags-set FLAGS`, `restart-with FLAGS`, kept by
    the update service in cmdline.txt. The update drill boots from a
    one-boot line, sees the standing flags put back, sets others, is
    refused `root=` and `profile=`, and the runner reads the file. NOT
    YET RUN ON THE BOARD. Open: the x86_64 image's limine.conf; a way
    to cancel waiting flags.
  - A program's level cannot change while it runs.
  - A session's programs take the session's level; none can be named.
  - The kernel's own lines (`[info ]`, `[warn ]`) are not covered.

**Networking**

- A minimal stack by design: no congestion control; TCP options are
  MSS, window scale and selective acknowledgement of what we hold
  (2026-12-04; NOT YET RUN ON THE BOARD) — what a peer says it holds
  of ours is not read, so our own sender still learns of a loss only
  from its retransmit timer. Where the Pi's frames are lost (the
  card's 64-frame ring, or before it) is NOT MEASURED: the count was
  on a log line too long to print. UDP sockets keep eight datagrams
  and drop the rest; the
  resolver holds eight lookups and a cache of sixteen names; a
  truncated DNS answer is not retried over TCP.
- Blocking is polling plus a doorbell; rings as the wakeup path are not
  built.
- 16 sockets and 8 views per service.
- `http-serve` is one thread: an event loop over eight connections
  (2026-10-08), so a handler that blocks, or a TLS handshake that stalls,
  holds every other client; `serve` with workers is the concurrent form.
- Unit-file allowlists are IPv4 (`allow:` is parsed with `parseV4`);
  IPv6 filtering is reachable only through `derive` directly.
- Cluster addressing is static: node N is `10.77.0.N`.

**Users and sessions**

- At most 4 sessions open at once and 4 consoles; names up to 16
  bytes; the KDF cost a record may ask for is bounded by the manager's
  static work area.
- The record format carries no version and no expiry.
- A user's own program store is filled only by `install` from the
  system store; there is no other source of programs (no download, no
  build).
- A session's shell has no fabric (`nodes`, `rspawn` are errors).
- ✅ **The `users` leak-bar flake, fixed (2026-09-05):** the drill
  leaked an 8-page buffer (32 KB) about one run in eight, at the end of
  an early-logged-out session. Traced to a cap-table teardown race:
  `domain.destroy` releases the cap table while threads on other cores
  are only *marked* to die, and one finishing `shm_create` (the buffer
  allocated, the cap not yet inserted) inserts its cap after that walk,
  into a table `finishTeardown` then frees without releasing — the
  buffer's ref orphaned, held by nothing. `finishTeardown` now releases
  whatever caps remain before freeing the table; every thread is truly
  dead by then, so it catches exactly the stragglers. Soaked 20×
  (`users` and `users+rs`) and 10× across the teardown-heavy drills,
  all clean. The `flogin` drill keeps a separate timing fragility under
  TCG (a false fabric "member down" right after the lease exchange,
  ~half the runs); under KVM it is solid.

**Fabric**

- Static addressing (dynamic addressing is a separate concern).
- Certificates carry no expiry: with no shared clock, revocation
  serials are the only clock.
- The multi-node drill's nodes have no disk, so their identity seeds
  are composed by the kernel driver each boot.
- One remote spawn in flight per node; a remote child's budget is
  fixed by the receiving node.
- Small static tables: 6 peers, 8 members, sessions, exports and
  in-flight exchanges.
- ML-DSA is a drop-in for the signatures if post-quantum ever matters.

**Hypervisor**

- TCG only (above).
- The emulated GIC is a register file with no distributor semantics:
  SPIs go to vCPU 0, as a moss guest routes them.
- A passed-through device must use MSI-X; a wired-INTx device would
  need level emulation.
- At most 4 vCPUs and 128 MB per VM, 4 VMs; the UART emulations are
  write-only.

**Shell**

- Interpreter limits: 128 bindings per scope, a 512-character line,
  16 lines of history; strings interpolate `$var` only; no globbing,
  no job control. Shapes are checked where they run, never statically;
  the `shape` keyword takes one term.

**Testing**

- Drills within one gate run in parallel with separate port slots.
  Independent gate processes still share those slots and `zig-out/check`,
  so run the two architecture gates sequentially and preserve their logs.
- Timing races have no deterministic replay; the soak and the trace
  ring are the tools. `-Dsoak` repeats whole drills, not steps.
- The `cpu` drill fails about once in a few full x86_64 gates under
  KVM, always the same way: one sample of the pinned "island" domain
  off core 3 in 349 (`island false ... bad=1`). It passes soaked alone
  (12 of 12, 8 of 8 on 2026-11-30). A load-sensitive placement race or
  a too-strict assertion; not yet investigated. Seen on aarch64 too
  (2026-12-02, one full gate, the same `on3=349 bad=1`; 6 of 6 alone).
- **What is left of 2026-11-30's intermittent failures** after the
  scheduler deadlock and the two drill races were fixed (see Landed):
  `webexit` ("the tab's fetches did not move to node 2", twice under
  the full gate, never alone) and `guishell` ("Files did not relaunch
  for persistence check", once) were not diagnosed from a log; either
  may have been the deadlock, which strikes whatever is running. And
  the runner bug is open: when `largetext` hung and its kernel
  panicked, the runner waited ten minutes on that QEMU instead of
  seeing the panic line and failing the drill.
- The `cpu` drill's x86_64 failure (one sample of the pinned domain
  off core 3) is separate and still uninvestigated.
- Desktop polish validation exposed an intermittent `guishell` menu-open
  stall. Popup allocation/mapping failures now log instead of silently
  returning; preserve failed logs if this recurs. The separate post-logout
  teardown race was traced to status listing consuming init's death state;
  listing now leaves supervision state untouched.
- Host unit tests cover the pure libraries and the ABI, not the
  kernel; kernel code is tested only under QEMU.

**Raspberry Pi 5: the first real board** (decided 2026-11-30)

The goals: the desktop on the Pi's HDMI output; a headless Pi reachable
from other operating systems; later, an installer for it and for most
hosts, so nothing is set up by copying a disk image. The board: BCM2712,
four Cortex-A76, a GIC-400 (GICv2), a PL011 debug UART on the 3-pin
connector (the user's Debug Probe reads it), PSCI over SMC, the RP1
(Ethernet, USB) behind one PCIe controller and the NVMe HAT behind
another. No QEMU model exists, so everything that can be written under
the gate is, and the board gets its own hardware loop. Facts below are
from the Pi's devicetree (raspberrypi/linux `rpi-6.12.y`,
`bcm2712*.dtsi`), not from memory.

Decisions:

- **One aarch64 kernel, devicetree-driven.** The interrupt controller,
  UART, memory and cores come from the tree. What cannot — the image's
  load address (RAM starts at 0 on the Pi, 0x40000000 on virt) and the
  console the first instructions print on — is a build-time board
  choice, and nothing else is.
- **DMA trust is a property of the machine, never a setting.** With an
  IOMMU the kernel enforces as today and nothing can opt out. Without
  one, DMA grants are refused unless the board is one the port names as
  "no usable IOMMU, DMA drivers trusted"; an unknown board fails closed.
  The mode is logged at boot and readable from userspace. The Pi 5 has
  Broadcom IOMMUs (`brcm,bcm2712-iommu`; one is labelled for PCIe2/RP1)
  but its tree attaches none to the PCIe controllers: whether one can
  confine RP1 or NVMe DMA is an open question to answer on hardware
  before the Pi is declared a trusted-DMA board. QEMU without an SMMU
  today only warns ("DMA is untranslated"); that becomes a refusal.
  **The Pi 5's firmware driver is trusted, by name (decided
  2026-12-01).** The processor's clock and voltage are the firmware's,
  reached through a mailbox register that takes the address of a
  message; the firmware is behind no IOMMU, so the mailbox's holder
  can have any memory written, and its messages reach every power
  domain and voltage besides. No kernel check confines that without
  the kernel carrying the messages itself, which it must not. So one
  program, `vcfw` (unit `firmware`), is given the mailbox and nothing
  else is; everyone else gets `FwReq`, numbers only. When DMA grants
  without an IOMMU become a refusal, this driver's one page (below
  4 GB, its physical address known to it) is the named exception on
  this board, gated on the mailbox device and on nothing a program
  can set. Today `dma_alloc` still answers any domain with a physical
  address, so nothing was added to the kernel for it.
- **Remote access is standard protocols:** SSH for a shell, RFB (VNC)
  through it for the desktop later. The fabric stays moss-to-moss.

Order (each step ends gate-green):

1. ✅ GICv2 beside GICv3, chosen from the tree (2026-11-30, see Landed).
2. ✅ The board choice (2026-11-30, see Landed): `-Dboard=rpi5` builds
   the Pi's kernel and `rpi5-boot` its boot partition. Nothing in it
   has run on the board yet.
3. The hardware loop. ✅ By SD card (2026-11-30): `tools/rpi5-sd.sh`
   builds and writes the card, the Debug Probe's serial port is read
   from the dev machine, and the kernel boots to "boot complete" on the
   board (see Landed). Still owed: a drill that drives the Pi and reads
   its verdict, and network boot so no card is swapped. The EEPROM is
   set to `BOOT_ORDER=0xf461` (SD, NVMe, USB): card in is moss, card out
   is the Raspberry Pi OS on the NVMe.
4. ✅ Serial boot to an msh shell on the Pi (2026-11-30, see Landed:
   platform devices, the `uart` driver, `ramblk`, profile `serial`).
   Gate-proven on QEMU's serial port, and on the board the user reports
   a working terminal over the Debug Probe (`cmdline.txt` is
   `profile=serial interactive`); no log of that session was kept.
   Entropy followed the same day (the RNG200, see Landed).
5. HDMI: the firmware framebuffer (the mailbox property interface;
   the tree carries no `simple-framebuffer`) under `fbcon`, then a
   dumb-framebuffer backend for the display service.
   Started 2026-12-07. What was read first (the firmware's
   engineers in raspberrypi/firmware#1904 and #1976, Circle's
   bcmframebuffer.cpp and its notes on this board): on the Pi 5 the
   firmware's picture is a fixed one, kept "for test purposes". Its
   size is 640x480, 720p or 1080p and cannot be changed after boot;
   its pixels are 16 bits unless config.txt says `framebuffer_depth=32`
   (with `framebuffer_ignore_alpha=1`); the mailbox's "set" tags are
   answered and not obeyed, and the depth it answers is not the depth
   it gives (the bytes in a row are). Linux's logs put the buffer
   just under 1 GB. So this step gives one fixed mode, and a mode
   that can be chosen is a driver for the board's own display
   hardware, a later and much larger step.
   Stage 0, NOT YET RUN ON THE BOARD: `vcfw` answers `FwReq.screen`
   (the firmware's frame buffer: size, bytes in a row, address and
   length, numbers only) and the shell's `screen` shows it. Owed
   before anything draws: where that address lies against the
   memory the kernel was told of, since the buffer is to be a device
   of its own, handed to the display's domain and to no other.
   The board's answer (2026-12-07, a 4K monitor): 1920x1080, 3840
   bytes a row (16 bits a pixel, though it says 32), at 3f800000 for
   4147200 bytes; the monitor shows black, with a signal.
   Stage 1, NOT YET RUN ON THE BOARD: the buffer is a device kind of
   its own (`framebuffer`), and the display service has a second way
   out beside virtio-gpu: it asks the firmware's driver what the
   screen is, holds the answer against the device it was given
   (address and length), and copies each finished rectangle of its
   backing to the buffer, as 32 bits or as 5-6-5. One mode. Unit
   `screen`, in the serial profile; with no such device it serves
   nothing. All it shows yet is the service's start colour.
   **Decided (2026-12-07): the buffer's address is a fact of the
   board in `dtsvc`** (the last 8 MB below 1 GB on a Pi 5 with a
   firmware mailbox), not what the firmware answered. Devices are
   registered once, at boot, by the enumerator, which holds the
   platform capability and cannot speak to the firmware; the
   firmware's driver is started later and holds no such capability.
   Giving it one, or registering devices after boot, is a larger
   change than this is worth while the firmware's answer can be
   checked: the display service refuses to draw when the two
   disagree, and says both. The kernel refuses the registration if
   the range lies in memory it was given.
   Run on the board (2026-12-07): the screen is the service's blue.
   Stage 2, NOT YET RUN ON THE BOARD: `screen` is given the USB
   keyboards' and mice's drivers as its keys and pointer, and is
   started on demand; `screen-term` is a terminal window on it and
   `screen-shell` (serial profile, not essential; since removed) an msh in that
   window, given what the serial shell is given. A machine without
   the buffer starts none of the three (init's `applicable`). NO
   GATE ROW has a USB keyboard feeding the compositor; QEMU could
   (virtio-gpu with the USB drivers as keys and pointer) and that
   row is owed.
   Asked for by the user (2026-12-07): unlocking the system volume
   with no serial console attached, the passphrase typed at the
   monitor. Built, NOT YET RUN ON THE BOARD: `sysvol` is given a
   second console where there is one (`screen-term`, optional) and
   asks on every console it has; the first line finished on any is
   the answer. A read left waiting on one console cannot be taken
   back when the answer comes on another, and the UART's driver
   serves nothing else while one waits, so the console protocol
   gained `ConsReq.take` (what has been typed, without waiting) and
   `sysvol` looks at each console fifty times a second while there
   is more than one; with one it reads and waits as before. The
   UART's driver and a windowed terminal answer `take`; the others
   refuse. The window is the one the screen's shell then takes over
   (a console's new client replaces the last one's buffer). No gate
   row asks on two consoles. Owed: the prompt through the trusted
   path the login screen uses, so nothing else can draw one that
   looks like it (today the terminal is the only thing on the screen
   at that point, and that is the whole defence).
   Done (2026-12-08): the screen's console is a form on the trusted
   path. `passform` (unit screen-pass) is a console as the protocol
   has it, text written and a line read, and what it puts up is the
   question beside a field that paints dots, with the last two
   things the key service said above it. It holds a display, a font
   and the boot's token; of the volume, nothing. The key service is
   unchanged but for one thing: when it has its key it tells each
   console it is done (`ConsReq.done`) and lets it go, and the form
   comes down and its program ends (a step, so its slot is given
   back). So there is no window left over, and the terminal that
   stayed open after the unlock is no longer started at all.
   The compositor refusing a trusted surface ends the form with a
   warning and the serial console is still asked; the form does not
   fall back to an ordinary window. A field holds 64 bytes, so a
   longer passphrase must be typed on the serial line (the key
   service takes 128): open. Gate row `passform`, both ports, two
   boots of one disk: a new volume's passphrase chosen at the form,
   then a wrong one refused there and the right one taken; it asks
   on the form alone, so the two-console poll (the Pi's case, with
   the serial line beside it) still has no row.
   Run on the board (2026-12-07): the passphrase typed at the
   monitor opens the volume, the window goes on to a shell, and a
   maximized window keeps its colours.
   Stage 3, the desktop, NOT YET RUN ON THE BOARD: the login screen
   and the session manager on the firmware's screen (`gui-screen`,
   `usersvc-screen`: the `guishell` profile's two units, with
   `screen` as their display and the board's network), in the serial
   profile and started only where the buffer is. `screen` is given
   the trusted path's token. `apply` runs in the serial profile too,
   so the accounts in conf/system.msh exist. The shell that needed
   no login (`screen-shell`) is gone: on the monitor a shell is a
   terminal inside a session.
   First run on the board: no screen at all. `screen` was given the
   token and no buffer to take it through (`{ tag: buf, shm: 1 }`,
   which every other unit with a secret has), so init could not wire
   it, nor anything given it; the passphrase was asked for on serial
   only. Init said so ("give failed: secret"). Fixed in the unit
   file. A unit file that asks for a secret with no buffer is a
   mistake init could refuse when it reads the file, on every
   machine, rather than when it wires the unit on the one machine
   that has the device: owed.
   Second run: the screen and the passphrase's window came up, and
   the login screen's spawn was refused: the kernel had 32 domain
   slots, and this board's drivers and services take about thirty
   before a session opens. The kernel's tables are static and were
   sized for the drills: now 64 domains (the most the reaper's
   signal allows: a death is the bit of its slot in a 64-bit word),
   256 threads, 256 channels, 256 notifications, 384 shared-memory
   objects, 64 timers. A desktop with many windows on this board
   will want more than 64 domains, which needs that signal changed:
   open.
   And the board could not then be updated: with every slot taken
   `update` could not start its service, and neither stopping a unit
   nor closing a window made room. Init kept the handle of every
   domain it had started, and the kernel keeps a dead domain's slot
   until its last handle is dropped; init dropped one only when it
   started the unit again. A step that finished (`apply`), a unit
   out of restarts (`sd`, `sd-parts` with no card) and a unit
   stopped by request each held a slot for good. Init now lets go of
   those (`letGo`). NOT YET RUN ON THE BOARD.
   The kernel's tables (2026-12-07, the user's choice of the ways
   put to them): sized once at boot from the machine's memory
   (`kernel/tables.zig`). Each keeps a static floor, what the
   constants were (64 domains, 256 threads, 256 channels, 256
   notifications, 384 shared-memory objects, 64 timers); a machine
   gets one floor for every 2 GB, to sixteen, allocated before
   anything has taken a slot and never moved or grown. The 8 GB Pi
   gets four (the log's `tables:` line says what a boot got). The
   reaper's signal no longer names a slot (no watcher read the bit;
   init and root look when woken), which is what held domains to 64.
   Domains now stop at 248 whatever the memory: a domain's
   address-space tag is its slot plus one and aarch64's tags are
   eight bits as the kernel sets the processor up. Open: sixteen-bit
   tags where the processor has them; a full table saying so where a
   person looks and not only in the log, with who holds the most.
   NOT YET RUN ON THE BOARD.
   Also in that log, once, a second after start: RP1's IOMMU refused
   a write near 3ba35080 that nothing had been granted. Not looked
   into. A guess: the board's own boot code had a USB or network
   controller running with its own memory, until the driver here
   reset it. (Settled 2026-12-11: the bootloader's first USB
   controller, a read each poll; DESIGN, "The refusal at 3ba35080,
   settled".)
   **The first user is made at the login screen (2026-12-07, asked
   for by the user in place of seeded accounts).** A board's build
   ships conf/system-machine.msh as its conf/system.msh: no users.
   The login screen on the monitor (scripts/screen-login.msh, which
   also goes round, where the drills' gui-session.msh is one sign-in
   and one session) asks the session manager whether anyone is
   enrolled (`SessReq.enrolled`) and, where nobody is, shows "create
   the first account": a name and a passphrase typed twice, on the
   trusted path. `SessReq.enroll` makes that user an administrator,
   only while no record exists and only from the unbadged holder;
   the passphrase seals a fresh identity and is kept nowhere. Users
   after the first are an administrator's to make.
   Run on the board the same evening, it asked for the first account
   for ever, and again after a restart: the session manager's gate
   on who may ask what was written before these two requests and
   refused both to every caller, before their handlers ran. The
   shell command read the refusal as "nobody is enrolled", so the
   form came up; the account was refused; the form came up. No gate
   row made a first user, which is the whole of why it shipped. Now
   the gate admits the front door's two questions, a refusal of
   `enrolled` is an error and not an answer, and the row exists.
   **The first boot's setup is a program of its own (2026-12-07,
   asked for by the user after that run: one application that has
   the first boot's steps happen in one order).** scripts/first-boot.msh,
   unit first-boot: a step (`oneshot`) after the volume's desired
   state is applied, and the login screen is `after` it, so there is
   no login before there is someone to sign in as, and the login
   script is the login and nothing else. Each step asks the system
   whether it is owed and runs until it is not; nothing records
   "setup was done", so a machine that lost power half way resumes
   at the step it had reached and a machine set up passes through.
   One step today, the first account, whose form stays up and says
   what the session manager refused. The unit holds what its steps
   need (the session manager's channel) and no more; a step added
   later brings its own give. The volume's passphrase stays with
   the key service that owns the partition: it is asked before
   there is a volume for any program's state.
   A machine's step must not end the boot the way a drill's does:
   a `oneshot` with a restart budget is run again when it fails, and
   out of tries is left down with what waits on it not started (the
   screen has no login; the serial console says why).
   Gate row `firstboot` (both ports): a volume with no user, the
   setup form typed over QMP, the program ending, the login form
   following it, and that user signing in with the passphrase just
   chosen. Not drilled: the retry of a failed step. Owed: the same
   setup on a machine with only a serial console; a passphrase's
   strength said to the person choosing it.
   **A second step, the network (2026-12-08, asked for by the
   user).** Before the account, on a machine whose Wi-Fi card came
   up: look for networks, choose one, type its passphrase, join.
   What is joined is saved with the system's settings (`wifi.msh`)
   and the network service joins it by itself from then on; the
   step can be skipped, since a cable needs none. The unit is given
   what the step needs: the network service's view and control
   endpoint and the settings writable. Two things it took: a script
   runner that holds the settings writable now keeps the networks
   it joins, as only the serial shell did (a join from a script was
   made and silently not saved); and `wifi-heard`, the last scan as
   a list's rows without scanning again, because a form's view is
   drawn many times and a scan takes ten seconds.
   With a step that may be skipped, "each step asks whether it is
   owed" no longer holds, and nothing is recorded to make it hold:
   the machine is set up when it has a user, the account is the last
   step, and until then every step is asked again from the start,
   showing what the machine already has.
   NOT RUN: QEMU has no Wi-Fi card, so the gate's `firstboot` row
   takes the "no card" branch; the form was drawn once under QEMU
   by forcing it, and its scan and join have never run anywhere.
   Asked for with it and not done, because the system has no such
   thing yet for a step to set: the machine's name (nothing uses
   one), its time zone (times are UTC everywhere; that needs zone
   data), and its region (the system default locale is stored and
   nothing but Settings reads it).
   Owed, and known when the desktop was first wired (the first of
   these is what the paragraph above replaces on a board; the drills
   keep their seeded accounts):
   - **The first accounts are the boot archive's** (alice, an
     administrator, and bob, with the passphrases the drills use),
     made on a real machine's volume by `apply`. A machine's first
     administrator should be made by the person at it, at first
     boot; until then anyone at the monitor who knows this source
     can sign in. Sign-in is only at the monitor: nothing listens
     on the network for one.
   - The serial console's shell still asks for nothing.
   - The window the passphrase was typed in stays after the unlock,
     with nothing behind it, until it is closed; it goes when the
     prompt becomes a trusted surface of its own.
   - No gate row runs any of this: QEMU has no such screen.
   Two things the user found in the window (2026-12-07). Maximized,
   its traffic lights went grey and stayed grey: a resized window is
   a new surface made before the old one is let go, the old one's
   loss of focus could arrive after, and the clients took any focus
   event as the window's. They now ask whether it names the surface
   they have (`windowframe.focusIsOurs`; term, medit, the shell's
   windows, the chooser). NOT YET RUN ON THE BOARD, and no gate row
   catches it (it is a race the Pi loses and QEMU wins). And ctrl-r
   shows one match on the prompt's line and no list: the line editor
   lists matches only on a terminal that answers where its cursor is
   (`CSI 6n`), and the graphical terminal neither answers nor can
   draw below the line being typed (it keeps one editable line; no
   cursor up or down). Done (2026-12-08), and not by a screen of
   cells: the terminal keeps its lines whole (that is what lets it
   re-wrap them at a new width), so the cursor goes back up over
   committed lines instead. Each line it passes waits in a small
   `below` list, still shown; going down puts them back; `CSI J`
   forgets what is under the cursor. It answers `CSI 6n` into what
   its reader takes as typed, with a column never past the window's
   edge. The `terminal` row asks for the list and takes it away
   (seen in its screendumps; the row itself checks only that the
   terminal answered). Open: a program that addresses the screen by
   row and column (`CSI r;c H`), which is what a full-screen program
   needs and what cells would be for; Escape leaves the search only
   when the next key arrives (the editor cannot tell it from the
   start of an arrow key without a clock), on every console.
   Run on the board (2026-12-07): the window is there, a USB
   keyboard types into it and the mouse moves the cursor; drawing is
   very slow, and the mouse's wheel does nothing.
   For the slowness (run on the board the same day: "much more
   manageable"): a `framebuffer`
   device is mapped as memory that is not cached (MAIR index 2,
   Normal uncached, what Linux calls write-combining) and no longer
   as registers, where every pixel was a bus write alone. On x86_64
   it is still mapped as registers (no PAT entry is set up, and no
   x86 machine has such a device).
   For the wheel, what was written here was wrong: "the boot
   protocol is three bytes and has no wheel, so the wheel needs the
   mouse's report descriptor read". The user's mouse sends a fourth
   byte in its boot protocol and the driver had read it all along;
   the wheel worked in every window but the terminal, which did
   nothing with it (found by the user on the board, 2026-12-07).
   The terminal now moves its view three rows a step. A mouse that
   sends three bytes still has no wheel here; that is the report
   descriptor's work, and not started.
   A held key did not repeat (the user, same run): a USB keyboard
   says down and up and nothing between, and repeating is its
   host's to do. The keyboards' driver now files a held key again
   after 400 ms and then every 33 ms, the way the virtio keyboard's
   host does for its driver, so nothing past the driver knows which
   keyboard it was. The `usbhid` row holds a key and counts it.
   Open: the pause and rate as a setting.
   Two more from the same sitting. A menu's corners were black: the
   bar drew a rounded panel on a square surface, and what was outside
   the panel was the surface's untouched pixels. The popup's surface
   is now one the compositor cuts round (`gpu_rounded`), with the
   panel drawn to that corner; true on every machine, seen first on
   the monitor. And the Save dialog could not make a folder: it has
   a New Folder button (a stop after Up) that lends the name field
   to the folder, makes it in the folder shown with the view the
   dialog already holds, goes into it and gives the file's name
   back; Escape or Cancel while naming goes back to the dialog and
   does not close it. The `editor` row makes one.
   Open: 32 bits needs two lines in config.txt, which `update`
   does not write; nothing reads the monitor's EDID; a terminal or
   the desktop on it, and USB keys and pointer into the compositor.
6. NVMe, written under QEMU (`-device nvme`) on both ports; then the
   `brcm,bcm2712-pcie` controller and its MSI (`brcm,bcm2712-mip`).
7. RP1 and its Ethernet (`cdns,macb`): headless is complete. SSH in
   parallel, under QEMU. RP1 is reachable (2026-11-30, see Landed:
   `pciebrcm`); the controller answers and its clocks are already on.
   The card is split from the stack (2026-11-30): `user/nic.zig` is
   the whole of what `netsvc` asks of a network card (open, MAC, send
   a frame, poll for arrived frames, acknowledge the interrupt), with
   virtio-net as its one arm; the GEM is a second arm. Decided with
   it: a card's driver runs inside the network service's domain, which
   holds the device capability — one owner, no channel per frame, as
   virtio-net always has. A driver domain of its own behind a frame
   ring stays possible at that interface and is not planned.
   The IOMMUs as the bootloader leaves them (read on the board,
   2026-11-30, `bcmiommu.zig`): all three switched off (control 0, no
   table), so every device's DMA is untranslated until the kernel
   turns one on; identification 0x20804774 — version 4, the two-level
   format the vendor driver expects, 37-bit addresses, a bypass range
   in 256 MB steps. Nothing there contradicts the plan; whether a
   switched-on IOMMU with no bypass stops the GEM is still unproven.
   The Ethernet PHY (read on the board, 2026-11-30, `rp1probe`): the
   bootloader leaves it held in reset — RP1 pin 32 (ETH_RST_N) is not
   driven and nothing answers on the management bus. Driven low then
   high, the PHY answers at address 1 as a BCM54213PE (identifier
   0x600d 0x84a2), auto-negotiation on. So the Ethernet driver must
   release that pin itself. Decided (2026-12-01): RP1's pin block is
   one device (`rp1_gpio`) holding all 54 pins, the header's included,
   and handing it whole to the network service to move one pin is more
   authority than the job needs. `rp1pins` is its one owner and hands
   out single pins: a unit asks `{ tag: pin, unit: rp1-pins, pin: 32 }`
   and gets a channel badged for that pin (`PinReq`); one holder per
   pin; a pin is let go when its holder dies.
   Asked for by the user (2026-12-07), not started, and nothing on
   hand to test it against: the header's buses. Today a pin can be
   driven, read, pulled, or handed to an RP1 peripheral, and no
   header pin has been tried on the board. Missing: drivers for RP1's
   I2C, SPI and header UARTs (each also a row in `rp1clocks`); a
   holder waiting for its pin to change (RP1's pin interrupts); a
   shell command to drive and read one pin by hand.
   Confinement, written and NOT YET RUN ON THE BOARD (2026-11-30):
   the kernel switches RP1's IOMMU on with no bypass and an empty
   table (`bcmiommu.zig`, which says how this differs from the SMMU:
   grants page by page at their physical address, one table for all of
   RP1, pages under 4 GiB); a domain that holds an RP1 device has its
   DMA allocations granted and taken back at teardown; refusals are
   polled once a second and logged. A Pi whose IOMMU cannot be switched
   on is not handed the link's controller at all. `pciebrcm` turns bus
   mastering on when a driver asks (`BusReq.master`). The proof is
   `rp1probe`'s: the controller reads a transmit descriptor from a
   granted page and must be refused one from an ungranted page.
   First run (2026-12-01): the IOMMU switched on at boot and nothing
   else was disturbed, but the question went unanswered. The bootloader
   leaves the link's inbound window at PCI 0 (64 GB onto CPU 0), not at
   the devicetree's PCI 0x10_0000_0000, so neither address reached
   memory; and a descriptor marked "used" could not tell a read from a
   failed read (both showed "used descriptor read", no bus error).
   `pciebrcm` now sets the inbound window to the tree's (memory only;
   RP1's view of its own peripherals and the message-interrupt page
   stay closed until needed), and the probe sends a real 60-byte frame,
   so success is the controller writing "used" back into the page.
   Second run (2026-12-01): PROVEN ON THE BOARD. From the ungranted
   page the kernel logged a refusal (no grant, write refused) and the
   descriptor in memory stayed as written; from the granted page the
   frame was sent and the controller wrote "used" back. So
   `iommu@5280` is in Ethernet's DMA path although the devicetree
   names it only for RP1's camera and display nodes, and RP1 drivers
   are confined like any other: no "DMA drivers trusted" exception is
   needed on the Pi for RP1. (A refused read is not an error to the
   device: the IOMMU answers from its trap page, and the controller
   reported a frame sent, with its bus-corruption bit set.) The
   controller clocks a frame out with no link.
   Learned on the way: devices on this board read memory behind the
   CPU's caches (the vendor tree marks none of them coherent), so a
   driver cleans what it writes for a device out of the cache itself
   (`dc cvac`, allowed to programs from this change on) and the kernel
   cleans a DMA page when it grants it. QEMU needs neither and proves
   neither.
   The driver (2026-12-01, `Gem`, now `user/nic/gem.zig`, unit `net-rp1`,
   started by hand). PROVEN ON THE BOARD 2026-12-01, cable in: the pin
   driver hands over pin 32, the PHY answers, the link comes up at
   1000 Mb/s full duplex and DHCP binds a lease from the router
   (192.168.0.29/24), which is transmit and receive both, through the
   IOMMU's grants. About eleven seconds passed between link up and the
   lease; the stack's DHCP retry, not the card, is the first suspect
   and it is not looked at. No gate row can cover any of it (QEMU's
   virt machine has no such card). It resets the PHY through its pin, sets the PHY's RGMII
   clock delays (the tree's `rgmii-id`), polls the link once a second
   and sets the controller's speed, and runs polled on the stack's
   clock: correct, and slow. (At first a tenth of a second and 32
   receive buffers a tick, which made the first update's download
   266 KB/s; since 2026-12-03 the kernel's 10 ms tick and 64 buffers.) `rp1probe` is gone: a device has one owner, and its
   questions are answered above.
   From the shell on the board (2026-12-01; the serial shell is given
   a view of `net-rp1`, which starts it at boot): `net-ifaces` shows
   the lease, `resolve` answers from the lease's resolvers, `fetch`
   over http works. https fails: the board has no clock, so no
   certificate is in date. `clock-rp1` (SNTP over this card; run on the board
   2026-12-01, https works after it; started at boot since, which is
   not yet run there) is the stopgap; the board's own
   clock is a driver not yet written. The time service asks the time
   servers the DHCP lease names first (option 42, which the network
   service now asks for and reports in an interface's status;
   `lease_servers: false` in the clock's settings skips them), then
   its own list — on the Pi the NTP Pool and Netnod, neither a
   company's. It also could not have worked on a machine with no clock
   at all: it stamped its questions with the wall time and gave up when
   there was none, and would not have believed an answer more than a
   day off. Without a clock it now counts from boot and believes the
   first answer. NO GATE ROW COVERS EITHER: QEMU's DHCP server names
   no time server and every gate machine has an RTC.
   SNTP is not authenticated, so whoever answers sets the date. One
   guard (2026-12-01): the time service believes no answer earlier
   than the commit date of the source it was built from, which stops
   the date being turned back past that. Authenticated time (NTS) is
   the real answer and is not started.
   Two timing bugs the board showed (2026-12-01), fixed, not yet run
   there: DHCP asked on its backoff whether or not there was a link,
   so a cable seated five seconds in waited for the sixteen-second
   question (it now asks the tick the link comes up; a card reports
   its link, virtio-net always yes); and the time service, with no
   answer yet, slept a tenth of its interval — six minutes — instead
   of the ten seconds its retry is due in.
   Readiness (2026-12-01; decided and built, not yet run on the
   board): the time service found out the network was ready by asking
   again, and on the board that cost twenty seconds after the lease.
   The owner of that state is the network service, so a holder of a
   network view can now ask for a doorbell that rings when an
   interface changes (`iface_watch`: an address bound or lost, the
   link up or down), as it already could for a socket; the time
   service asks nobody until an interface has an address and asks the
   moment one does. Not a start-order graph in init: units already
   pull in what their capabilities come from, and "started" is not
   "ready". No gate row covers the wait itself (every gate machine's
   interface is up before the time service starts).
   Seen while gating this (2026-12-01): the x86_64 `display` row fails
   about one run in four ("maximized screenshot width"), with or
   without this change; `guishellro` stopped once on aarch64 without
   an error and passed on the next run. Not looked into. (The
   `display` failure's last two causes were found 2026-12-12: the
   runner took Settings' maximize dot for the terminal's when their
   lines interleaved (HACKING), and a window re-created for the new
   output took the front from Settings' confirmation (DESIGN, "A window
   keeps its place across an output change"); either way the preview
   ran out while the drill waited.)
   Residuals of this step:
   - RP1's interrupts (MSI-X through `brcm,bcm2712-mip`; the inbound
     window for the message page is closed in `pciebrcm` until then).
     Polling is the first cut, not the shape to keep.
   - DMA pages are mapped cached and RP1 is not cache-coherent. The
     driver flushes around every access and is written not to depend
     on a descriptor word the controller wrote into a cache line the
     CPU also writes (see `Gem`'s header), at the cost of a lost
     receive frame when the two collide. The fix is DMA pages mapped
     uncached for a domain whose devices are not coherent.
   - The card's address: DECIDED, WRITTEN AND RUN ON THE BOARD
     (2026-12-01; the firmware does fill the node in, and the card came
     up as d8:3a:dd:..., the board's own; `private_address` has not
     been run there). The bootloader leaves none in the controller
     (read on the board); the firmware's devicetree holds it
     (`local-mac-address`). `dtsvc` attaches it to the device when it
     registers it — one opaque word the kernel keeps and never reads
     (`platform_register`'s last argument, `device_info`'s fourth
     result) — so the driver reads it from the capability it already
     holds. Default: the card's real address. Option, off unless asked
     for: `private_address: true` in the network settings (one
     interface, or all) puts a made-up address on the wire, new each
     boot; the card's own stays what settings are keyed by and status
     reports. Not known: whether the Settings app keeps a key it does
     not know when it rewrites the file.
   - `net-rp1` is a unit of its own, so clients that name the unit
     `net` do not find it. How a board chooses its network unit is
     open.
   The NVMe HAT is on the other link, which has no IOMMU: the
   candidate there is this controller's inbound window, limited to a
   block reserved for the driver.
8. xHCI (RP1's are `snps,dwc3`; QEMU's `qemu-xhci` for the gate), hubs,
   HID keyboard and mouse: the desktop is usable.
   - ✅ Stage 1 (2026-12-07): the host controller's driver
     (`user/xhci.zig`, unit `usb`; DESIGN, "USB: the host controller's
     driver"). It starts the controller, gives each device plugged
     straight into it an address and reads what it says it is, and
     sees plugging and unplugging through the interrupt. Drilled on
     QEMU on both ports (`usb` row). Nothing can be typed yet.
   - Stage 2 (2026-12-07), written and NOT YET RUN ON THE BOARD:
     RP1's two controllers (units `usb`, `usb1`), set up as Linux's
     dwc3 does for a host, and `usb` in the serial shell, which lists
     what is plugged in (drilled on QEMU in the `serial` row). To be
     learned on the board: whether the controllers start at all,
     which sockets are on which, whether the interrupt arrives.
     First run (2026-12-07): both controllers are found and neither
     logs a failure, and `usb` lists nothing. Not known from that:
     whether the sockets have power, whether a port connected, whether
     the interrupt that tells of a plug came. So `usb-ports` (every
     port as its register reads) and `usb-tally` (interrupts, port
     events, the registers) are added, and a question now reads the
     ports itself where no interrupt told of a change, counting each
     such find. Second run: both controllers running, the interrupt
     armed, all six ports powered with nothing connected and no
     over-current, no interrupt and no port event. Whether anything
     was plugged in is not yet known. One difference from Linux found
     meanwhile: RP1's pin driver turned a function pin's output on
     and never its input, so the over-current line (pin 43) read a
     constant low to the controller; it turns the input on now.
     `usb-tally` shows Synopsys's registers a column each (one long
     column was cut short). Third run, a mouse plugged in after the
     start: the port connects (controller 1, port 1, low speed: the
     top blue socket's USB 2 wires), two
     interrupts and two port events arrive and nothing had to be
     found by asking, the device takes an address, and its descriptor
     read back as not one. The cause is the driver's: the data page
     was zeroed and never flushed, and the flush after a transfer
     towards the host cleans as it drops, so the zeros still in the
     cache were written over what the device had sent. QEMU has no
     cache to show it. The buffer is flushed before every transfer
     now. Whether it was the pin's input that brought the sockets up
     is not known (nothing was plugged in on the runs before).
     Fourth run: the mouse is read (1bcf:08a0, HID, low speed, no
     names) and a Seagate USB 3 drive in the bottom blue socket is
     read on controller 0, port 1, at HIGH speed: on its USB 2 wires,
     the USB 3 port still looking for a receiver. One find on
     controller 1 (three port events, two interrupts): a port that
     changed while a device was being read was not looked at again,
     which the interrupt's handler now does. Tried for the USB 3
     port: the transceivers let sleep after setup, as Linux does (its
     note: some of what a transceiver does happens only in its lower
     power states). Fifth run: that was it. The same drive in the
     same socket is on controller 0, port 3, at SuperSpeed (5 Gb/s),
     and the mouse still reads on controller 1, port 1.
   - Next, in order: (3) a device's interfaces handed
     to class drivers over a channel held to one class, and the
     keyboard and mouse driver: see stage 3 below; (4) hubs; (5)
     storage. Also open:
     which controller and port each black socket is (set aside: the
     user's board's black sockets look damaged, a plug does not seat
     and a mouse in one does not light).
   - Stage 3 (2026-12-07), drilled on QEMU on both ports (`usbhid`
     row) and NOT YET RUN ON THE BOARD: the controller's driver hands
     out channels held to a class (and a protocol of it) of interface;
     `user/usbhid.zig`, run once for keyboards and once for mice, puts
     each device in its boot protocol and serves keys and the pointer
     as the virtio drivers do. On the board there is nothing to read
     them yet: `usb-tally`'s `reports` column counts what a keyboard
     or mouse sends. Open after it: the compositor taking a USB
     keyboard and mouse (it takes one source of each, the virtio
     ones); devices with no boot protocol.
     First run on the board: `reports` 0 with a mouse listed, a find
     on each controller, and the mouse's light on only about half the
     times it is plugged in (an unlit mouse is one the port never
     started). Two things changed for it. RP1's two USB sources are
     "edge rising" in the devicetree and were armed as levels with
     acknowledgement, the only way the link's driver had: a pulse
     before the acknowledgement of the one before was not sent. They
     are armed as pulses now, as Linux's mfd/rp1.c arms them. And the
     class's requests were sent before the device was configured,
     which a real device need not answer. Why `reports` was 0 is not
     known from that run, so `usb` says each device's first
     interface and how many of its interfaces a driver has started,
     and `usb-tally` how many class channels are held.
     Second run: the mouse is a boot-protocol one (03/01/02), the
     driver started it, both class channels are held, and still
     `reports` 0, and a replug still missed some of the time. The
     cause found: the controller's line stays up while its pending
     bit is set, events read by polling set it too, and a line left
     up never pulses. The driver now clears the bit and reads the
     ring after every turn of its loop until nothing more is there.
     Third run: reports arrive (169 counted, an interrupt each). A
     replugged mouse still stayed dark some of the time, until `usb`
     was asked: the driver heard late. Changed for it: the
     event-handler mark is cleared on every pass, and a connected
     port whose connection changed is taken as a new device.
     Run on the board with those two (2026-12-07): a mouse pulled
     out and put back is started every time with no find counted,
     and its reports arrive as it moves.
9. The installer: partitioning and each platform's boot partition (the
   Pi's FAT with `config.txt`, x86_64's ESP with Limine), network boot
   as the first install source.
   The plan agreed 2026-12-02 (the user's order: the SD card
   read/write, then installing to the NVMe from the card, then other
   drives). The installer speaks only the block protocol, so each new
   kind of drive is one more driver behind it:
   a. ✅ (2026-12-02) Partitions. Not a service in the data path, as
      first planned: the disk's driver hands out channels held to a
      run of sectors (`BlkReq.derive`, in `user/blkserve.zig` for
      every disk driver), and the partition service (`user/parts.zig`)
      only reads the table and asks for one per partition. A unit
      asks with `part: N`. See DESIGN, "A disk's clients and its
      partitions". Drilled in the `blk` row on both ports. The table
      is a GPT and only a GPT (the user, the same day: no legacy
      formats); the SD card script lays cards out that way, with a
      4 GB moss partition beside the boot one. NOT YET RUN ON THE
      BOARD at first; it does (the same day, see b). Nothing
      records which unit holds which partition.
   b. ✅ under QEMU (2026-12-02): `user/sdhci.zig`, a standard SD
      host controller's card as a disk, programmed I/O and polled
      (see DESIGN, "The SD card driver"). Run on the board the same
      day, first try: the bootloader started from the GPT card
      (matching the boot partition by its type GUID), the controller
      reported its clock (capabilities 55eec832, version 1002) and
      the card present, and the driver brought up a 29608 MB card at
      50 MHz in 27 ms; `parts` listed boot (512 MB) and moss
      (4096 MB). Nothing has been written to the card by moss yet.
      Open: the interrupt instead of polling; DMA with the board's
      IOMMU if speed asks for it. (`sd-parts` no longer starts
      under the serial profile: init starts it when the boot names a
      partition.)
   Decided on the way (2026-12-02, see DESIGN "Which units a machine
   runs"): unit files do not name machines. A unit is for a machine
   that has its devices; the system's partition is named by the
   boot's arguments (`root=<partition GUID>`); no `root=` is the
   memory disk on purpose. Built and drilled (the `blk` row finds a
   partition by its GUID; the serial row takes the stand-in). The
   thermal service starts before the filesystem (`early: true`).
   Run on the board the same day, first boot: the bootloader passed
   `root=50dfd010-...`, init found it on `sd-parts`, the thermal
   service was up at +0.60 s (before the card), and the filesystem
   formatted the 4096 MB partition and took the store: 60 images in
   5.3 s and the assets in 1.7 s, the prompt at +8.0 s. That is about
   2.6 MB/s written through the polled, block-at-a-time driver. The
   second boot opened the same volume (`existing mossfs found
   (encrypted, key verified)`), installed nothing, and had the
   prompt at +1.0 s. Until the passphrase step it is formatted with the
   archive's test key, so it is not protected, and that step changes
   the partition's layout: what the card holds until then is thrown
   away.
   c. ✅ under QEMU (2026-12-02): the system on the partition the
      boot names, behind a passphrase (see DESIGN, "The system
      volume's key"; the `sysvol` row). On the board the volume
      without a key service ran and persisted (above). NOT YET RUN ON
      THE BOARD: the passphrase prompt on the Pi's console. The
      first try there (2026-12-02) asked for nothing: init read no
      conditions on a `secret:` give, so the archive's passphrase,
      meant for unattended boots, was handed over on every boot and
      the Pi's volume was sealed under it. Fixed (`giveConditions`),
      and the serial row now boots twice more with `root=` and types
      at the console: a new passphrase (an empty one and a mismatch
      refused first), then a wrong one and the right one. It fails if
      the key service says UNATTENDED on such a boot. The drill had
      only ever run unattended, where the fault changes nothing.
      With the fix the prompt worked on the board (the user, the
      same day). The card
      must be laid out again first (`tools/rpi5-sd.sh --format`): the
      volume made this afternoon starts where the key record now
      goes, and the service refuses it rather than wipe it.
      Open: changing a passphrase; kernel log lines can land in the
      middle of the prompt; saved settings and the scaling policy can
      now be kept, and are not yet.
      The netconf drill read net0's address before its lease once
      under load (x86_64, 2026-12-02): the network service answers
      status from its first moment since the boot-wait change, and
      the script now waits for net0 as it did for net1.
      Decided (the user, 2026-12-02): the network stays after the
      filesystem. It will need saved configuration to come up at all
      (Wi-Fi credentials above all), so starting it early would only
      help the wired case and then have to be undone.
   d. NVMe. ✅ under QEMU on both ports (2026-12-02): `user/nvme.zig`
      (see DESIGN, "The NVMe driver"), the third pass of the `blk`
      row. Still to do for the Pi: the HAT's link (the second
      `brcm,bcm2712-pcie` controller, which the firmware does not
      leave up as it does RP1's: reset, link training, its windows),
      and the DMA trust decision for it (item 6 above), since that
      link has no IOMMU. The driver confines itself to its own DMA
      pages. Decided (the user, 2026-12-02): the controller is
      confined by the bridge, its inbound window limited to a block
      of memory kept for the driver's DMA; not trusted by name.
      Written the same day (see DESIGN, "The Pi 5's external PCIe
      link"): the kernel's block, the bridge driver's bring-up from
      reset, a reset-line driver, and the NVMe driver asking the link
      first. ✅ ON THE BOARD (2026-12-03, the second image): the
      calibration had not been run and was; the slot had power; the
      link trained (generation 2, one lane); the drive (126f:2263,
      488386 MB) was identified and its first sector read through the
      partition service, 0.34 s after the units started. The first
      image never saw the first DMA command complete: the driver did
      not clean the CPU's cache around what it shares with the drive
      (fixed; the Ethernet driver's lesson, not applied). The memory
      size field of the bridge's bus control word is zero on this
      link (0xa8... on RP1's, the bootloader's) and DMA works.
      Still unknown: whether the bridge refuses what is outside the
      one window (to be tried deliberately), and a write (none has
      been issued on the board). With `root=` on the card the link is
      tried at every boot, since init asks every partition service;
      on a Pi with no drive that costs about a second and three log
      lines.
      The Raspberry Pi OS on the NVMe may be overwritten (the user,
      2026-12-02).
   e. The installer. ✅ under QEMU on both ports (2026-12-03; see
      DESIGN, "The installer"): the `sysinstall` unit holds the card's
      boot partition and the NVMe drive; the shell's `sysinstall`
      shows the plan and `sysinstall N` (N = the target's size in MB)
      runs it. It writes a new table, copies the boot partition up to
      its last used cluster, points the copy's `root=` at the new
      system partition and leaves that partition blank for its first
      boot (which asks for a passphrase, formats and installs from the
      archive). No FAT is written (`lib/fat.zig` only reads). ✅ ON
      THE BOARD (the user, 2026-12-03): `sysinstall` ran from the
      card onto the HAT's drive, and the Pi then booted from the
      drive. That is also the first write to the drive on the board,
      and the bootloader reading our GPT and the copied FAT from
      NVMe. The first boot from the drive: a 487873 MB system
      partition formatted in 2.0 s, the store's 64 images installed in
      0.8 s (5.3 s on the card). The second: a wrong passphrase turned
      away, the right one opening it, 0.1 s from the key to the
      filesystem up. With no card in the slot the bootloader spends
      about 1.3 s retrying it before NVMe, and `sd` and `sd-parts` run
      out their restart budgets (two log lines). Seen once on that
      second boot and not explained: the Ethernet link came up 13 s
      after the driver started and at 100 Mb/s (4 s and 1000 Mb/s
      every other time), so the network's 10 s wait ran out first.
      Residuals:
      - Nothing written on the source since it was installed is
        carried over (settings, users, homes).
      - One pairing only (card to NVMe); another is another unit file.
      - The target's boot partition is the source's size.
      - x86_64's DMA memory is still mapped from the ordinary window
        base, which no PCI window of its machines reaches today (see
        the lesson in DESIGN); it should name a base as aarch64 does.
   g. Updating an installed system, over the network. ✅ under QEMU
      on both ports (2026-12-03; see DESIGN, "Updating a system"):
      `update` asks the server set with `update-server` for the
      board's manifest, says what is newer and what changed, asks,
      downloads, checks and has the update service write the kernel
      image to the boot partition the system started from.
      `tools/rpi5-update.sh` builds, publishes and serves.
      ✅ on the board (2026-12-03): the Pi, started from its NVMe
      drive, took a newer build from the dev machine and restarted
      into it (the bootloader read the published 43600960 bytes). It
      was also slow and silent, and the user said so: 160 s for the
      42.6 MB download (266 KB/s; "ring full 72x") with nothing on the
      console after the question, then 9.6 s to check, write and read
      back. Answered the same day and ✅ on the board: the polled card
      is polled every kernel tick (10 ms, was 100) into 64 receive
      buffers (was 32), and the next update downloaded at about
      2.8 MB/s by the user's reading of the progress line (ten times
      the first; the bound of a 64 KB window a tick would be 6); a
      download to a file shows a line of progress (bytes, percent,
      rate) and `update` says each step as it starts (`note`). Still
      owed here:
      - Progress while the boot partition is written and read back
        (asked for by the user, 2026-12-03: nice to have).
      - RP1's interrupts, so the card is not polled at all (item 4 of
        the power list below is the same work). WRITTEN 2026-12-03
        and RUN ON THE BOARD the same day: with the receive ring's fix
        (DESIGN, "RP1's interrupts") a 41.7 MB download took 4 s,
        11.7 MB/s against 2.8 polled, 4 of 30086 segments out of
        order and none retransmitted: the
        link's driver owns the SoC's message block, the inbound window
        the messages cross and RP1's MSI-X table, and arms a source
        when a device's driver asks; the Ethernet driver binds its
        line (shared peripheral interrupt 134) and falls back to
        polling, saying so, when the bus cannot arm it. No gate row
        can cover any of it. Residuals: any holder of the bus
        capability can arm or acknowledge any of RP1's sources (they
        should be one capability a source, as pins are, before a
        second RP1 device takes interrupts); the external link's
        message block, for the NVMe drive's interrupt, is the same
        work again.
      - TCP's window was 64 KB with no scaling, and it was the next
        bound after polling: 11.7 MB/s from a server 5.4 ms away is
        64 KB a round trip. Window scaling ✅ under QEMU on both ports
        (2026-12-03; DESIGN, "A window larger than the field"): 256 KB
        a socket, offered in every SYN, used when the peer offers too.
        NOT YET RUN ON THE BOARD, and no gate row has a peer that
        scales other than moss itself (QEMU's user network does not).
        On the board the window was the bound again at 63 MB/s (the
        sender waited for room six tenths of a download; taking the
        card's frames in runs, published as 2d2f56b, worked as built
        there, 5 900 wakes to 270 for 8 200 frames, and did not change
        the rate): 1 MB a socket and a ring ✅ under QEMU (2026-12-04;
        DESIGN, "A megabyte, and a ring"). On the board (2026-12-05,
        02be84b): 82.5, 78.6, 80.6 MB/s to nowhere, from 63, and the
        requests' share of the service's time went from 18 ms to 2 for
        8 200 frames (the ring). Open from those runs: the card's
        receive ring is 64 buffers, about a millisecond at this rate,
        and it overflowed twice in three downloads (the card counted
        4 955 frames it had no room for; the sender's selective
        retransmits covered it). Once was beside the driver's own
        "1000 interrupts taken" line. A ring of 512, from four more
        `dmaAlloc`s ✅ built (2026-12-05; DESIGN, "A receive ring
        longer than the service's absences"). On the board
        (2026-12-05, 9ccbd20): no frame without room in nine
        downloads, the ring never found full. Rates 69 to 82 MB/s, the
        spread being the server's wireless: sampled at the sender
        (`ss -ti`) through five of them, it waited for moss's window 2
        to 6% of the time (60% before the megabyte), re-sent 7 to 17
        segments of 27 000, and saw the window near 830 KB. moss is no
        longer what bounds this download; a wired sender is needed to
        find what it can take. Unexplained, and not pursued: with the
        larger window a third of a download's segments arrive past a
        hole and 465 to 727 are dropped as out of order, which the
        counter does not split into duplicates and ranges it had no
        slot for (8 a socket).
        Residuals: the buffer is one size for every socket, charged at
        start, 16 MB of every host's memory for sockets mostly unused
        (give them out as sockets ask); the window does not grow with
        the connection as Linux's does; since the runs, the service's
        "ms in wakes for the card" includes its short waits for the
        next frame and is not a cost.
      - The 9.6 s after the download (two hashes of the file, the
        write, the read back, over a drive driven one command at a
        time) is not broken down.
      - A download writes at 13 MB/s and the network is no longer why
        (measured on the board, 2026-12-04: 41.7 MB in 3.1 s, 2.8 s of
        it in the file's writes; the network's own share is 100 MB/s).
        The drive is not why either: the nvme driver's tally has it
        busy 70 ms in every 280, its write cache on. The filesystem
        service is where the time goes, and it sends the drive 11 300
        commands for that one file, 9 400 of them writes of 3.6 KB.
        Reproduced on the host with the same image as the data
        (a scratch trace over mossfs, not kept): 11 736 requests,
        against 1 650 for data that does not compress. Two causes.
        (1) `fetch` wrote each piece as the network gave it, over the
        file's old contents, so most writes ended inside a block and
        the next read the old one back: 2 000 reads of 32 KB, each
        draining the write pipeline. FIXED 2026-12-04 (the file is
        emptied when opened and written 32 KB at a time); NOT YET RUN
        ON THE BOARD. (2) OPEN: a block that compresses takes 1 to 7
        sectors of its 4 KB place and the next block starts at the
        next place, so the gap keeps the service's staging from
        joining them into 32 KB requests (it joins only runs that
        touch). Padding over the gap is not safe as it stands: the
        sectors may be another block's, or freed in the last
        transaction and still its data.
        On the board cause (1)'s fix took the reads from 155 to 40 in
        a thousand commands and the rate did not move (and emptying
        the old 42 MB file first cost 1.3 s of its own, 48 frees a
        commit): the service is bound by its own work. Profiled on the
        host (perf, the same trace): a third of mossfs's time was
        `scanGroup`, the allocator walking a group's bitmap from its
        first byte for every block, twice for one that compressed.
        FIXED 2026-12-04: the scan starts where it is known nothing
        earlier will do (`AllocHint`); the sectors chosen are the same
        (the trace's writes hash identically when the same bitmap
        blocks are loaded) and bitmap blocks a scan no longer walks
        are no longer loaded and rewritten every commit. On the board
        (2026-12-04): 19.4 MB/s for the same file, 1.5 s of 2.1
        writing it; the drive is now busy 80 ms in every 140, a
        thousand commands in that time, so cause (2) is the next
        limit. The first second of each run was still the old file
        being freed, a commit after every write (130 flushes in a
        thousand commands). A fix was published and REVERTED the same
        day (2026-12-04; DESIGN, "Deletes are asynchronous"): letting
        a txg take 384 of the deleting set's frees meant a truncate
        no longer had a commit to itself, and `rebuildFileNode` is
        wrong for a truncate and later writes in one txg (children
        past the cut are made holes before the dirty ones are looked
        for; the old node, already the deleting set's, is freed
        again). On the board it corrupted the volume: 412e357 and
        699deb7 must not be run. Since (2026-12-04): the host tests
        have an audit of a volume (every stored run reached exactly
        once, and the bitmaps agreeing) and a file cut and rewritten
        past the cut, in one txg and in two, read back and audited;
        the rebuild is fixed, and so is a leak the audit found in
        the deleting set's own truncation (DESIGN, same entry). The
        batching is back on top of that (384 frees a txg), with a
        test that drives it as the service does; on the host trace
        an emptied and rewritten 42 MB file is 182 flushes for 570
        and reads back whole over four rewrites. NOT YET RUN ON THE
        BOARD. The audit runs on the 8 MB test volume only; a tool
        that audits a real volume does not exist.
        The network's part, measured on the board 2026-12-04: no
        waits once ACKs carried SACK (22 MB/s, 1.5 s of 1.8 writing
        the file); the card took 30 559 frames whole, none damaged,
        none without room, and the driver took 30 559 — so the
        segments that arrive past a hole (500 in 30 000) are lost or
        reordered before the Pi's card. Where is NOT MEASURED (it
        would take a capture on the sender).
        Cause (2) FIXED on the host 2026-12-04 (DESIGN, "A data run
        starts where the last one ended"; format v5, v3 and v4 volumes
        mount and are written as v5, an older system refuses a v5
        volume): a data block's run begins at the sector after the
        last one's, across a bitmap byte when it has to. The same
        image on the host trace: 1 353 requests for 8 892, 35.0 MB
        written for 36.7. On the board (the user, 2026-12-04): 35 MB/s
        for the same file, 0.7 s of 1.1 writing it (28.5 MB/s and 1.0
        of 1.4 before); about 2 000 commands a download for 11 300,
        the writes 24 KB each. Of each 640 ms the drive is busy 185.
        In a thousand commands there are still 130 reads of 32 KB
        (each drains the write pipeline) and 83 flushes; what is read
        while a file is only being written was the commit's own
        metadata, pushed out of the cache by the data just written or
        dropped as freed before it was read. FIXED on the host
        2026-12-04 (DESIGN, "What a commit needs is still in the cache
        at the next one"): 200 reads a download on the trace, none
        after. On the board (the user, 2026-12-04): 1 to 3 reads in
        a thousand commands for 130, 38.2 MB/s, 0.6 s of 1.0 writing
        the file. The drive is busy 150 ms of each 625; a thousand
        commands hold 100 flushes (70 ms). The rest is the service's
        own work. A tally for it (2026-12-04, `debug=fs`; DESIGN,
        "Where the service's time goes"): every 16 MB written, the
        time taking the writes and in the commits, and within the
        commits compressing, checksumming, encrypting, allocating,
        handing runs to the drive and at the barriers. On the board
        (the user, 2026-12-04), for 16 MB of the kernel image: 407 ms,
        249 of it in the service; 4 ms taking the writes and 244 in 29
        commits; of those, compressing 126, the barriers 55, handing
        runs to the drive 20 (none waiting for a slot), encrypting 16,
        checksums 9, the rest 14. So half the service's time is LZ4,
        at 130 MB/s, and the 158 ms outside the service is the
        network and `fetch`.
        The encoder (2026-12-04; DESIGN, same entry): a stride that
        grows across data that does not match, and matches compared
        eight bytes at a time. On the host, the same image a block at
        a time: 482 MB/s for 384, 0.9% more stored. On the board
        (the user, 2026-12-04): compressing 100 ms in each 16 MB for
        126, the service 225 ms for 249, a download 38 to 41 MB/s
        with 0.5 s of 1.0 writing the file. The first 16 MB of a
        download over an old copy has 45 commits for 29 and 85 ms of
        barriers for 55: the old file being freed beside it.
        Beside Raspberry Pi OS on the same board, link and server
        (the user, 2026-12-04, booted from an SD card the dev
        machine writes at 35 MB/s): the file to /dev/null, five
        runs, 82 to 110 MB/s (83, 102, 82, 110, 103; the link's
        limit is 117); to the card and synced, one run, 1.73 s,
        24 MB/s. moss: 1.0 s to the NVMe drive, compressed, encrypted
        and checksummed, 0.5 s of it not writing, which is about
        84 MB/s for the network's part, from a figure rounded to a
        tenth of a second. So the network path is at the low end of
        Linux's range on this link, by an amount these numbers
        cannot size; the storage halves are not comparable (a card
        against the drive). A moss download to nowhere, to compare
        like with like: `fetch URL { discard: true }` (2026-12-04;
        the body streamed as for `to`, counted and dropped; the web
        drill takes its 4 MB body that way). On the board (the
        user, 2026-12-04, five runs): 63.4, 63.4, 63.4, 61.5,
        59.6 MB/s. So moss takes two thirds of what Linux takes from
        the same server over the same link (82 to 110), and "the
        network's part is 84 MB/s" above was wrong: time not spent
        writing the file is not time the network needed, since the
        stack goes on receiving while the file is written. Three
        runs alike to the digit says something paces it. What: NOT
        YET LOOKED AT. Known of the receive path and not measured:
        an ACK goes out for every segment (30 000 a download); the
        receive buffer is a line, so each read moves what is left of
        256 KB; and 500 segments in 30 000 arrived past a hole
        (measured earlier the same day), each a duplicate ACK the
        sender may slow down for.
        With `debug=net` (the user, same day): 29 790 segments in
        order and 860 past a hole in one download, 29 542 and 1 113
        in the next; nothing dropped for room, the card and driver
        agreeing frame for frame. The sender (the dev machine, its
        counters across both): 22 segments sent again in 62 000, and
        119 times it saw its segments reordered. The dev machine is
        on Wi-Fi: the reordering is the radio's, and it is not loss.
        So the rate is not the sender backing off, and is the Pi's
        side keeping up. A tally of the service's own time while
        frames arrive (`debug=net`: every 8 192 frames, the time in
        wakes for the card, in clients' requests and in ticks) is
        written. On the board (the user, 2026-12-04): 8 192 frames
        in 157 ms, the service awake 97 of them, 87 in 5 900 wakes
        for the card (15 microseconds a wake, three wakes for four
        frames), 9 in the clients' 1 250 requests. And the run broke
        the card: the gem driver turned its interrupt off as a storm
        at 20 001 in a second, and the download finished polled at
        0.7 MB/s, as did the next. The limit counted every
        interrupt; a download at 53 000 frames a second is 38 000 of
        them, and earlier downloads had been under it only by being
        done in two thirds of a second.
        Both fixed in code 2026-12-04 (DESIGN, "RP1's interrupts"):
        a storm is interrupts that brought no frame, and the service
        takes frames from the ring while they keep coming (30
        microseconds without one, or 500 in all) before it lets the
        card interrupt again. The gem driver runs on the Pi alone:
        the gates do not run this code. NOT YET RUN ON THE BOARD. A longer stride is faster and stores more (650
        MB/s and 4% more; 1 100 and 10%): not taken; the user will
        see this setting on the board first. ASKED FOR (the user,
        2026-12-04): how hard a volume compresses is chosen when the
        volume is made (off, this stride or a longer one), kept in
        its superblock, rather than one setting built into every
        system; and changed on a running volume (the user, same day),
        by whoever holds the volume's root view. A change is for
        blocks written from then on: every setting stores the same
        form and one decoder reads them all, so nothing already
        stored is touched or needs to be, and a file compresses
        differently only once it is rewritten. Saying so where the
        setting is changed, and a way to rewrite a file or a tree
        under the new setting, belong to the same piece of work.
        ✅ under QEMU on both ports (2026-12-05; DESIGN, "A volume's
        compression is its own"): `normal`, `fast`, `off` in the
        superblock; `fs-compression` through a read-write view of the
        whole volume; `recompress PATH`; `df` says it; a new volume's
        from the fs unit's arg. NOT YET RUN ON THE BOARD. Residuals:
        the choice for a new volume is a number in a unit file, not a
        question where the passphrase is first asked; `recompress`
        stores a hole as zeros and moves a file's modification time;
        a session's shell (a view of a home) cannot ask at all, and
        nothing lets it ask through its init; a volume set to other
        than `normal` is closed to builds from before this one,
        including an installer card made earlier. Open after it:
        the barriers (two flushes a commit, a commit every 576 KB);
        compression is one core's work in a service with one thread.
        What the rest of the service's time is, on
        the board, is still NOT MEASURED.
      Signed manifests ✅ under QEMU on both ports (2026-12-03; DESIGN,
      "Who vouches for an update"): Ed25519 over the manifest's bytes,
      the public key built into the image (`-Dupdate-key`) and given
      to the update service by its own unit, checked there before the
      manifest is read; `tools/rpi5-update.sh keygen` makes the key and
      publishing signs. An image built without a key takes unsigned
      updates and says so at every step. NOT YET RUN ON THE BOARD.
      Not done, in the order meant:
      - Freshness: a path that holds an update back is not noticed (a
        signed "this is the latest as of" from the server would be).
      - Changing the update key is an update like any other (signed by
        the old key, carrying the new one); nothing helps with a key
        that is lost, short of the card.
      - HTTPS to the server (the client has TLS; the dev server does
        not).
      - The previous kernel kept, to fall back to (the Pi's bootloader
        has `tryboot`); today a kernel that does not start needs the
        card.
      - Only the kernel image is replaced: not the firmware's files,
        not the command line.
      - An installed system that predates the update service cannot
        take an update: it is installed once more from the card.
   f. USB mass storage later, the same protocol.
   Asked for by the user the same day, not started and not scheduled:
   - Tools for a user with the permission to format and erase drives,
     as separate small commands over the same capabilities the
     installer holds.
   - Growing a mossfs volume into a larger partition.
   - Tuning mossfs to the medium (SD card, NVMe, USB drive, spinning
     disk): what the knobs are is not designed.
   - A passphrase for the system volume. Today its key is the file
     `conf/fs.key` in the boot archive (test material), so on a real
     disk the key sits beside the data and protects nothing. The
     pieces exist for logins (`lib/usercred`: scrypt, a sealed seed);
     the system volume would need a sealed key record on the disk and
     a prompt on the console before the filesystem starts. A machine
     with a passphrase cannot boot unattended. Decided (the user,
     2026-12-02): a passphrase typed at boot, for now; to be built
     with step c.

- **The network service's files share their state (2026-12-01).** The
  split into `user/net/` put each module-level variable in the file
  that owns it, and the other files still read and write them directly
  (`iface.ifaces` from nearly all of them, `serve.views`, the socket
  tables). To do: an interface between the pieces — what `iface` offers
  the protocols (send a frame, the addresses, the next hop), what a
  protocol offers `serve` — so a file's variables are its own. Same for
  the card drivers once a third arrives.

- **Wi-Fi on the Raspberry Pi 5 (asked for 2026-12-05).** The board's
  radio is a CYW43455, a FullMAC chip (its own firmware does the
  802.11 work) on the SoC's second SD controller, powered by one of
  the SoC's own pins. Decided with the user: the driver lives in the
  network service, as the Ethernet card's does; the firmware is
  fetched, never vendored; the WPA2 handshake is ours and written
  once for every card, a chip's own being at most a shortcut later.
  Built, and proved only against models (DESIGN, "Wi-Fi: what is
  built before the board has said anything"):
  - ✅ the WPA2-Personal handshake (`lib/wpa.zig`), against an
    independent reference;
  - ✅ SDIO (`lib/sdio.zig`) and the chip (`lib/bcm43.zig`): found,
    its firmware loaded, control messages and frames both ways,
    against a model of the chip written from the same reading of
    Linux's driver;
  - ✅ the SoC's pins (`socpins`), the controller (`user/sdiohost.zig`)
    and `start wifi-probe`, which runs every step once and says what
    it found. NOT YET RUN ON THE BOARD: none of it. The probe's log
    is the next thing needed.
  - ✅ scanning in the library (the firmware's `escan`, its event
    frames, a network's name, channel, strength and elements), and as
    the probe's last step. NOT YET RUN ON THE BOARD.
  - First run on the board (2026-12-05): refused before it started.
    Root held 16 devices, the Pi already registered exactly 16, and
    the three more went past the end unsaid: the RP1 link's message
    block, the SoC's pins and the Wi-Fi controller were handed to
    nothing (so that build also ran the Ethernet card polled). Root
    holds 32 now, the kernel's table's size, and says when an
    enumerator has more.
  - Second run (2026-12-06): steps 1 to 6 work on the board as
    written. Chip 4345 revision 6, three functions, 50 MHz; 628 KB of
    firmware written in about 40 ms and running (7.45.234); its
    address read, the regulatory table loaded, the interface up.
    Settled by it: the controller says 200 MHz itself (capabilities
    55eec832), the C0 pin table is right for this board, the first
    frame's sequence is as read. Step 7 stopped before the scan was
    asked for, on a frame whose header the driver refused, once
    frames arrive unasked (after `up`). A refused header was an error
    that ended everything; it is now counted, the first one kept for
    the log, the chip told to send again, and the link carries on, as
    Linux's does. What that header was is the next thing to learn.
  - Third run (2026-12-06): all seven steps; ten networks listed in
    860 ms. The refused header was a superframe: this firmware sends
    several frames as one without being asked (a descriptor on the
    glom channel, then the frames in one read), which the library had
    left out as something only asked for. Four were refused and their
    frames lost. The library takes them apart now, proved against the
    model. NOT YET RUN ON THE BOARD: that.
  - Fourth run (2026-12-06): clean. Twelve networks in 850 ms, 15
    frames taken out of superframes, none lost or out of sequence.
  - ✅ Joining (2026-12-06), in the network service as decided: the
    card is a second interface of `net-rp1` (`net1`, beside the
    Ethernet), driven by `user/nic/bcmwifi.zig`; the station
    (`lib/wifista.zig`) scans, joins by name, does the WPA2 handshake
    with `lib/wpa.zig` and installs both keys, and joins again when
    the network goes. Shell: `wifi`, `wifi-scan`, `wifi-join NAME
    [PASSPHRASE]`, `wifi-leave`, the last three over the service's
    control endpoint, which the Pi's shell now holds. Proved against
    the model chip and a model access point doing the reference
    handshake. `wifi-probe` is gone: its steps are the card's
    bring-up now, and the controller has one holder.
  - Fifth run (2026-12-06): joined. `Nexus-5G`, WPA2, channel 36, a
    lease on `net1` (192.168.0.30), on the first attempt on the board.
  - ✅ Saved networks (2026-12-06), where the user decided (the
    encrypted volume's settings, so nothing is joined before the
    volume is unlocked): `conf/app/wifi.msh` holds each network's
    name and the key its passphrase makes (`lib/wifinets.zig`). The
    shell writes it (`wifi-join` saves what it joined and asks for a
    passphrase without showing it; `wifi-saved`, `wifi-forget`); the
    service reads it at its start and on `wifi_reload`, and joins the
    loudest saved network in range by itself. The service is handed
    keys and never a passphrase. DESIGN, "Saved networks". NOT YET
    RUN ON THE BOARD: saving, the prompt, joining at boot.
  - Sixth run (2026-12-06): "no network called Nexus-5G answered",
    with the name in the scan twice (2.4 GHz louder and WPA3 only,
    5 GHz WPA2). The firmware, given a name, tried the loudest. The
    station now chooses the access point and joins it by address,
    scanning first when it has heard nothing lately. Proved against
    the model with a louder decoy of the same name. NOT YET RUN ON
    THE BOARD: that.
  - Seventh run (2026-12-06): joined by address. Then, with the cable
    pulled to send by Wi-Fi, `fetch` said "refused": the Ethernet
    still held its lease and the route was still its. Now (DESIGN,
    "More than one interface"): an interface with no link carries
    nothing; of several that reach a destination the fastest is taken
    (asked for by the user: best expected performance by default, with
    failover); a connection stays on the interface it was made on; a
    cable that comes back keeps its lease and asks whether it stands.
    NOT YET RUN ON THE BOARD: any of that.
  - Eighth run (2026-12-06): failover works; Wi-Fi moves 1 to
    2.8 MB/s and three fetches of 43 MB each ended "timed out
    mid-body" (at 41.9, 42.0 and 11.0 MB). No log of those runs yet,
    so the cause is not known. Three flaws found by reading and
    fixed: a look at the card took at most 50 frames and left the
    rest until the firmware next said "a frame" (it says so once);
    one bus error on any look ended the network (now eight in a row
    do, and a frame the bus failed on is asked for again); and
    nothing kept looking while frames were coming (now up to 3 ms a
    look). The card says in the log every five seconds what it moved
    and what went wrong. NOT YET RUN ON THE BOARD: that. Whether any
    of the three was the stall is for the next log to say.
  - ✅ The chip's interrupt (2026-12-06): the controller's line is
    handed to the network service and the chip's card interrupt wakes
    it, where the clock polled every 10 ms (DESIGN, "The chip's
    interrupt"). The Ethernet's gain from the same step was large.
    NOT YET RUN ON THE BOARD. Left for speed after it: the
    controller's DMA and what confines it; the faster bus modes.
  - Ninth run (2026-12-06): no Wi-Fi at all. The kernel refused the
    controller's registration: its line is 306 and the kernel's table
    of shared lines ended at 287. The table covers every line a GIC
    can have now (ids 32 to 1019). NOT YET RUN ON THE BOARD: that,
    and so still the interrupt.
  - Tenth run (2026-12-06): the interrupt works. Three fetches of
    42.8 MB at 15.1, 15.0 and 13.9 MB/s, none timed out (1 to
    2.8 MB/s and three timeouts polled). The tally lines of that run
    were not sent, so whether the clock still finds frames the
    interrupt did not say is not known. The bus as driven (50 MHz,
    four lines) carries 25 MB/s at most.
  - Raspberry Pi OS on the same board, network and access point
    (2026-12-06, the user): four fetches of the same file at 21.4,
    21.4, 29.5 and 23.1 MB/s, against 15 here. More than the 25 MB/s
    the bus carries as this system drives it, and the devicetree
    says why: the controller's node has `sd-uhs-ddr50` and
    `mmc-ddr-3_3v`, so Linux clocks data on both edges of 50 MHz
    (50 MB/s). The target for speed is that mode, then the
    controller's DMA.
  - ✅ The bus at DDR50 (2026-12-06), as Linux runs it (DESIGN, "The
    bus at DDR50"); the card is brought up at high speed, and the log
    says so, if it does not come up that way. NOT YET RUN ON THE
    BOARD. Left for speed after it: the controller's DMA and what
    confines it.
  - Eleventh run (2026-12-06): 9.4 to 11.8 MB/s, and in the log
    "5001 interrupts in a second that brought nothing: turned off;
    polled from here". The controller latches the card interrupt and
    the arm never let the latch go; fixed (DESIGN, "The chip's
    interrupt"). So no run yet has been by interrupt, the 15 MB/s
    one included, and whether DDR50 took is not known either: the
    board boots `quiet` and the lines that say were not shown.
    `wifi-tally` says both now. NOT YET RUN ON THE BOARD: that.
  - Twelfth run (2026-12-06): no storm, and three fetches at 22.2,
    19.8 and 20.9 MB/s, where Raspberry Pi OS did 21.4, 21.4, 29.5
    and 23.1. The first with the interrupt really in use. `wifi-tally`
    was not sent, so that DDR50 took is inferred from the speed (20 is
    80% of what high speed carries) and not read.
    Open from that boot's log: the first join by itself said "no
    network called Nexus-5G answered" a second after the card came
    up, and the network was joined on a later try; and with the cable
    out the service gave up waiting for a lease ("a lease or a gateway
    did not come; serving anyway") before Wi-Fi had one.
  - Both of that boot's quirks (2026-12-06): an access point a scan
    heard is asked again (twice more, 300 ms apart) when the firmware
    says the join failed, before anyone is told; what the firmware
    said is kept and `wifi-tally` shows it, since why the first ask
    fails at every start is NOT KNOWN. And the wait for a network
    counts again from the wireless link coming up, and does not wait
    for a first interface whose cable is out once the wireless one
    has its lease.
  - Thirteenth run (2026-12-06), `wifi-tally` read at last: the bus IS
    in DDR50 (1.8 V changed to, the card's UHS register 07); the card
    is driven by its interrupt (78 interrupts, and the clock found
    frames 0 times); nothing lost (0 bus errors, bad headers, frames
    out of sequence). The join: 1 begun, the firmware said no to 1
    ask, and the second took, so the asking again does what it was
    for. What the firmware said for the first: status 1, reason 0,
    which is its "failed" with no reason given, and so why is STILL
    NOT KNOWN. A guess, not tried: the ask goes out in the same pass
    the scan's last event arrives in. A start with the cable out,
    its log read: neither "no network called ... answered" nor the
    service's "serving anyway" is in it, so both quirks are gone.
  - ✅ What the link is (2026-12-06, asked for by the user so a speed
    can be judged against it): `wifi` says `standard`, `width_mhz` and
    `rate_mbps`. The standard is the newest the access point's record
    offers of what the chip does (so "802.11ac" at most) and the width
    is its channel word's, both as of the join; the rate is asked of
    the firmware each time and moves with the signal. Not said: the
    number of streams, the coding in use, the receive rate.
    NOT YET RUN ON THE BOARD.
  Asked for by the user (2026-12-06), not started: more elaborate use
  of several interfaces (sharing load, round-robin). Short of that and
  also not done: ranking by measurement, not expectation; noticing a
  link that is up and leads nowhere.
  Residuals of saved networks: `wifi-forget` does not leave the
  network joined now; one list for the machine, not per user; the
  prompt without echo is the serial shell's only, and a passphrase
  given as the command's second word is still shown as typed.
  Residuals of the joining: one access point at a time (the firmware
  is told not to roam; a lost one is joined afresh); no power saving;
  a frame that arrives while the chip is answering a command is
  dropped; WPA3 and mixed networks that offer only it are "not one
  this system does"; both interfaces leased on one network send by
  the first with a link (the Ethernet while its cable is in).
  Known unknowns the board must settle: what clock the controller
  really divides (the probe assumes the devicetree's 200 MHz and logs
  the controller's own claim; too high a guess only runs slow);
  the D0 stepping's pin table (this board is C0, and that table is
  right). Residuals already: the
  controller code is in `sdhci.zig` and `sdiohost.zig` twice; the
  pages the two pin blocks are registered as hold other blocks of the
  SoC too; the controller can be told to write memory (DMA) and
  nothing confines it, as for the card slot's, which matters once a
  network-facing service holds it; Bluetooth is the same chip's and
  not thought about.
- **The Pi's thermal and power management (asked for 2026-12-01).**
  First piece written the same day: the
  thermal service (`user/thermal.zig`, unit `thermal`) owns the SoC's
  temperature sensor and the cooling fan (channel 3 of RP1's second
  PWM block, and pin 45 from `rp1pins`, which learned to hand a pin to
  a peripheral function). Once a second it reads the temperature and
  steps the fan as the board's devicetree prescribes (off below 50 C,
  then 29/49/69/98% at 50/60/67.5/75 C, five degrees of hysteresis);
  `temp` in the shell asked it (now `sensors temp`). Read-only to everyone else: nobody
  tells it what to do. No gate row covers the sensor or the fan (QEMU
  has neither; there the service answers that there is none).
  On the board (2026-12-01): the temperature and the speed register
  (rpm at 0x3c) read correctly; the fan ran flat out with the service
  asking for off, because the bootloader leaves the PWM block's clock
  stopped. `rp1clocks` (unit `rp1-clocks`) now owns RP1's clock block
  and the thermal service is given clock 18 and runs it at 50 MHz.
  Confirmed on the board the same day: clock control 0x01000000 ->
  0x11000840, the fan's line high 16 readings of 16 at step 0, and
  the fan stopped at 27 C; the tree's polarity (inverted) is right.
  Not yet seen: the fan stepping up past 50 C under load. The
  service started 11 s into boot, and the fan ran flat out until
  then. Why (2026-12-02): the network service answered nothing while
  it waited up to ten seconds for a lease, init was blocked asking it
  for the shell's view, and the thermal service is pulled in by the
  shell's unit. The network service now answers from its first
  moment and holds only what would use the network until it has
  settled (see DESIGN). Confirmed on the board the same day: the
  thermal service and the prompt came up at +1.03 s. The same boot
  showed the wait was counted wrongly: the link came up at +4.7 s,
  the lease at +11.9 s, and the service gave up at +11.0 s, so
  anything typed before the lease would have failed a second short
  of it. The ten seconds are now counted again from the link coming
  up (confirmed on the board the same day: link at +5.7 s, lease at
  +12.9 s, no giving up). Open: on this network the lease
  comes about 7 s after the link in every boot logged, which is the
  fourth discover (sent 0, 1, 3 and 7 s after the link); the first
  three go unanswered. Not known whether the switch port holds
  frames back after link-up or the board's first frames do not
  leave; Raspberry Pi OS on the same port would tell.
  Asked for by the user the same day: a way for msh to run a command
  in the background, so a load and its readings can be had at once.
  It has one (`spawn`, `dispatch`, `await`), and it works on the
  board: with `burn` in a worker the rails read 3.40 W, the core
  rail 2.11 W of it, against 1.8 W idle. (`burn` spins on the
  processor's pause hint; real work would draw more.) A short form
  (`bg { ... }`) is not written.
  `rp1clocks` knows one clock; each further RP1 peripheral (UARTs,
  I2C, SPI, audio, SD) adds a row, and the ones a PLL feeds need the
  PLLs owned there too.
  Measured on the board (2026-12-01): idle, every core is busy about
  0.0% of the time (`sys-stats`), so nothing spins; what the board
  draws idle is the clock and voltage the firmware left, the 100
  wake-ups a second on each core, and hardware nobody switched off.
  `vcfw` reads the first of those from the firmware (`cpu` in the
  shell). On the board: set 1500 MHz, measured 2400 MHz, limits 1500
  to 2400, core 867 mV: the cores ran flat out. So the thermal service
  now sets the clock (`FwReq.set_cpu`, on vcfw's control endpoint
  only): the most when any core is busy half of a 250 ms tick, the
  least after two seconds with every core under a fifth, and the least
  at or above 85 C whatever the load. NOT YET RUN ON THE BOARD: whether
  the firmware obeys, and what the voltage does. Two speeds and a
  quarter-second reaction are a start, not a governor to keep: steps
  between, and the kernel telling the service a core woke busy and not
  being asked four times a second, are open.
  On the board (2026-12-02) the firmware answered "1500 MHz" to the
  first request and nothing changed: measured 2400 MHz and 868 mV
  before and after. Its own record said 1500 at hand-over while the
  cores ran at 2400, so the request may have been taken as no change.
  The service now asks for the most first, and `cpu` times a loop
  itself (`spin_mhz`) so the firmware's word is not the only evidence.
  Confirmed on the board: idle it reads 1500 MHz set and measured,
  1499 by the loop, core 720 mV (from 868). The step up was watched
  later that day: a shell loop on one core took the clock to 2400
  MHz as it started and it fell back to 1500 two seconds after the
  loop ended. The fan stepping up past 50 C is still unseen: one
  busy core does not heat the board enough. `burn SECONDS CORES`
  in the shell is the tool for it (2026-12-02). With it, four cores
  busy for some minutes: the clock rose and fell as before, and at
  50.1 C the fan went to step 1 (29%), turned at 2458 rpm there,
  held the board under 60 C, and stopped at 44.6 C a few seconds
  after the load ended. Still unseen: the higher steps.
  Found on the way: the interactive shell sits at 40.7 of its 48 MB
  before it spawns anything, and a worker needs 8, so 56 KB of static
  data in a command was enough to make `run` fail on x86_64 for want
  of room. The budget, or what the shell holds at rest, wants a look.
  It ran out for good when this branch met the browser work
  (2026-12-02: 40.8 of 48 MB at rest, `run mshrun` refused on
  x86_64): the shell's budget is 56 MB now. What it holds at rest
  still wants the look.
  And `range` builds its whole list: a `for` over more than about
  50,000 numbers does not fit in a line's 2 MB.
  To do with Wi-Fi (user, 2026-12-02): the Ethernet PHY's power
  saving when no cable is in, which Linux turns on. Idle with the fan off the SoC sat at 46 C
  after five minutes, which says little: the board's draw in watts
  is not measured yet, and should be before more tuning.
  Later that day the power protocol and the thermal service's own
  became one, `SensorReq` (kinds: volts, amps, watts, degrees, rpm,
  percent), answered by both drivers; `sensors [KIND]` in the shell
  replaces `temp` and `power-stats`, and the power chip's own
  temperature is a reading. Run on the board: 43 readings from the
  two drivers, the SoC at 41 C and the power chip at 42.5 C. Other sensors the board has and nothing reads: RP1's
  (its ADC block, which needs its clock) and an NVMe drive's.
  As first written (2026-12-02): `PowerReq`, power readings as one protocol
  for any machine, with the Pi's firmware driver as its first provider
  (the power chip's rails) and `power-stats` in the shell (`power` was taken: it turns the machine off).
  On the board: 15 rails read, total 2.75 W, the core rail the
  largest at 1.07 W (870 mV, 1.23 A), then 3V3_SYS 0.51, 0V8_SW 0.40,
  1V1_SYS 0.37, 1V8_SYS 0.35. The core rail was at its fast voltage
  in that sample (taken just after boot), so it is not the idle
  figure. Idle two minutes later: total 2.21 W, the core rail 0.54 W
  (719 mV, 0.75 A), the others unchanged at 1.63 W between them.
  Scaling the clock is worth 0.53 W idle, and asking for the readings
  does not raise the clock. What is left to find is in the 1.63 W
  that does not move, and in the core rail's 0.75 A while idle.
  Checked against sources before acting (2026-12-02, user's request):
  - No Pi 5 schematic is public and none is planned (a Raspberry Pi
    engineer, forum t=390418). The only rail map is a third party's
    reverse-engineered CM5 drawing, so it is a guide and not a fact:
    1V1_SYS is RP1's core, 3V3_SYS and 1V8_SYS are RP1's I/O, the
    Ethernet PHY and the SoC's I/O, 0V8_SW is the SoC's 0.8 V outside
    the cores. No rail belongs to USB alone.
  - Linux does not gate RP1's USB controllers: their nodes name no
    clock, clk-rp1.c registers none for them, their PLLs are inside
    the block, and dwc3 forbids runtime PM. "Stop the USB clocks" was
    a plan with nothing behind it and is dropped.
  - Linux has no idle state deeper than WFI on this SoC, and its
    clock steps are 1500 MHz to the most in 100 MHz steps with the
    firmware choosing the voltage; below 1500 is unsupported and, the
    documentation says, saves little.
  - The readings leave out everything on raw 5 V and the power chip's
    own losses (documentation); one paired measurement puts the rail
    sum at 70 to 75% of the input.
  - Raspberry Pi OS idle, Wi-Fi off, on the same readings: about 1.4
    to 1.7 W. moss is at 2.21 W. The excess is not the cores (0.54 W,
    inside the spread): it is 3V3_SYS (0.157 A against about 0.06),
    1V1_SYS (0.33 A against 0.18 to 0.23) and 0V8_SW (0.50 A against
    0.27 to 0.33). Not known why. Candidates, none tested: the
    Ethernet link at 1000 Mb/s (the references may have had no
    cable), the PHY's own power-down with no link, which Linux turns
    on, link power management on the two PCIe links, which moss never
    enables, and RP1 blocks Linux resets or leaves unclocked.
  - Tested on the board: the cable out, 2.09 W; in at 1000 Mb/s,
    2.25 W. The link is 0.16 W (3V3_SYS 129 to 157 mA, 1V8_SYS 154
    to 186 mA) and moves neither 1V1_SYS nor 0V8_SW. With no link
    3V3_SYS is still twice the references', so the link is a quarter
    of the excess at most. The references are other people's boards
    without this one's NVMe HAT; this board's own figure under
    Raspberry Pi OS is the comparison to have.
  - Tested on the board: with the NVMe HAT's ribbon out the rails
    read the same (2.10 W no cable, 2.25 W with), so the HAT's link
    is not it either. Linux stops every clock no driver claims once
    it has booted; moss stops none, so `rp1clocks` now logs at start
    which of RP1's clocks and PLLs the bootloader left running,
    changing nothing. On the board: running are dma, uart, eth,
    eth_tsu, pcie_aux and the four USB clocks; everything else is
    stopped and the audio and video PLLs are fully powered down. So
    RP1's clocks are not the excess; dma, uart and eth_tsu are small
    and could be stopped by whoever comes to own them.
  - Read in Linux's source after that: its configuration for this
    board sets the PCIe link policy to "powersave" and its controller
    driver always advertises the L1 idle state, so Raspberry Pi OS
    lets the link to RP1 rest when nothing crosses it. The bootloader
    leaves it always on and moss never changed that. A resting link
    powers down the transceivers at both ends, which are on the two
    rails that are high and do not move (the SoC's 0.8 V and RP1's
    1.1 V). `pciebrcm` now enables L1 at both ends, upstream first,
    and logs the capabilities and the control word before and after;
    no L1 sub-states (the tree marks the clock-request line unsafe).
    On the board: both ends took it (RP1's link control 0x0000 to
    0x0002), and idle with the cable in the rails read 1.79 W, from
    2.25 W: 1V1_SYS 333 to 176 mA, 0V8_SW 500 to 344 mA, 3V3_SYS 163
    to 128 mA. A lease, name resolution, the time and HTTPS fetches
    all worked over the polled card. That was the excess: the board
    is now where Raspberry Pi OS's figures are, and 35% under the
    2.75 W it drew before the clock was scaled. What still reads
    high against them is 3V3_SYS (128 mA with a gigabit link, about
    100 without, against about 60).
  - Also read there, not acted on: Linux's USB driver lets both
    controllers' transceivers suspend once it has initialised them
    (the SUSPHY bits); what the bootloader leaves in those bits is
    not known, and nothing in moss holds the controllers to look.
  - Not to be touched: RP1's PLL cores, clk_sys and clk_slow_sys
    (critical in clk-rp1.c); the RP1 RUN line; the always-on GPIO
    block's power-chip lines, which are the firmware's.
  Open: a gathering service for a machine with
  several meters; batteries (charge, not only watts) when there is a
  laptop to read one from.
  **Asked for by the user (2026-12-02), not started:** tools to choose
  how the clock is scaled, for different uses (hold the least for a
  quiet, cool machine; hold the most for latency; follow the load as
  now, with its thresholds), and the choice kept across boots once
  the board has storage that survives one. The shape that fits: the
  thermal service's policy becomes a setting it reads from a conf
  file as other services do (`conf/thermal.msh`) and can be told to
  re-read; a shell command and a Settings page write that file
  through the settings path, so the authority to change the policy is
  the authority to write that file and the service still takes no
  orders over its channel from whoever can merely read it.
  Still to do, in order:
  1. What happens at the critical temperature (110 C): today a log
     line and the fan flat out. It needs the authority to slow the
     processor or power off, which is the next two items.
  2. Per-core idle time, to see whether an idle system is in fact
     idle (a 10 ms tick on every core and services polled on timers —
     the network card's among them, ten times a second — are the
     suspects). The idle loop does wait for an interrupt (`wfi`).
  3. Processor clock and voltage: on this board the firmware's
     mailbox. A userspace driver that owns it, and a policy (by load,
     capped by temperature) in the thermal service or beside it.
  4. Fewer wake-ups: no tick on a core with nothing to run; RP1's
     interrupts, so the network card is not polled.
  5. Devices nobody uses switched off (the second PCIe link, HDMI,
     USB until there are drivers), and the power button.

- **Entropy on the Pi is one source, trusted.** The RNG200 passes the
  driver's health tests and the statistics below, which catch a broken
  source and cannot certify a good one; its own failure paths (a
  reported health failure, silence) have never been exercised. A
  second, independent source mixed into the pool (timer jitter) is the
  usual defence in depth; not started.

**x86_64 emulator compatibility**

- QEMU 11 renamed `x-scalable-mode` / `x-flts` to `scalable-mode` / `fsts`
  and ignores RID_PASID: a request without a PASID is PASID 0, and a present
  context entry whose PASID 0 is not valid faults 0x5b
  (`vtd_ce_pasid_0_check`). The port now keeps a PASID directory and table
  per device and binds at PASID 0. Passed on QEMU 11.1.3 under KVM
  (2026-11-30). QEMU 11 is now the minimum: the runner, `run` and the
  validation preflight use the new names only.
- **Hosted smoke needs QEMU 11.** Ubuntu 26.04's QEMU is 10.2, so the
  workflow's `smoke` job fails its preflight until the runner image (or the
  job's install step) supplies QEMU 11 or newer.
- **Full KVM CI hardware.** Native tests and dual-port TCG smoke use GitHub
  hosted runners. The complete runtime job still needs a dedicated AMD Linux
  runner with labels `self-hosted`, `Linux`, `X64`, `moss-amd64`, then the
  repository Actions variable `MOSS_KVM_RUNNER_ENABLED=true`. No suitable
  machine is currently available; the Framework stays a local development
  host. Follow tools/README's provisioning steps when hardware is available,
  dispatch Validation and inspect both architecture artifacts. Keep running
  both complete gates locally until then.
- **Next emulator/hardware work:** resume the real-hardware arc. A KVM pass
  on an AMD host still uses emulated Intel VT-d; it does not validate AMD-Vi
  or the Framework's physical display, storage or network devices.

**Unified GUI framework and polish**

- First slice: shared metrics, side-effect-free measurement, bounded wrapping
  rows, declarative surface sections, subdued semantic themes, button states,
  a component gallery, captured GUI pointer gestures, and Settings adoption. Keep GUI definitions in mshl and
  rendering/interaction in the toolkit; no new ambient authority or local-only
  protocol. See DESIGN's shared GUI layout section.
- Next: general, not from the 2026-10-08 passes (those landed in
  full; every leaf a `gui` window paints is a toolkit painter now):
  widget identity across remote views, and whatever the next
  application asks for. Vertical
  viewports, focus reveal, wrapped labels, weighted rows, and stable
  focus IDs landed on 2026-09-12; menus beyond the built-in profiles
  and widget identity/lifetime landed on 2026-10-08; grid
  tracks with per-child alignment, switches and checkboxes, and modal
  dialogs as data in the view landed on 2026-10-08 (DESIGN, "Switches,
  grids and sheets"); the same day, one button painter (the dock's
  pills included), widget identity and lifetime by render with every
  limit named, the visual system carried to the edges — the popup
  rows, the compositor's ground, live palette refresh in every
  resident loop and open window, high-contrast and light-theme passes
  over the whole desktop in the guishellro drill (DESIGN, "The visual
  system carried to the edges", "Shortcut hints, and the light theme
  validated", "List rows and breadcrumbs, the last painters out of the
  runtime").

**GUI resource capacity**

- Fontsvc client records now grow and are reclaimed on disconnect; font and
  compositor registrations no longer stop after 250 lifetime clients.
  Remaining global kernel bounds (64 shm objects, 64 mappings per domain,
  256 live badges) still limit concurrent applications. Replace these pools
  with quota-accounted growing storage before claiming memory-only capacity.

**medit, the rest**

What medit has that the Editor does not, after the editing core
(2026-12-01). In the order they are worth doing:

- **Syntax highlighting.** medit parses with the tree-sitter C runtime and
  grammars it downloads and compiles; Moss has no C in userspace and no
  compiler on the machine. A native highlighter per language, fed by the
  buffer's change log so only edited lines re-lex. msh is done
  (2026-12-11, `lib/syntax.zig`); Zig next, as a second `Syntax` with
  its own line tokenizer (Zig carries nothing across a line break: a
  multi-line string is `\\` on every line).
  Comments in italics wait for an italic mono face.
- **Document lifecycle.** External-change detection (clean buffers reload,
  dirty ones warn once), session restore of the open tabs, scratch files,
  the jump list, `file:line:col` on open. The first two are already in
  "Document workflow follow-through" above; they touch the document
  broker's protocol, since the editor holds a selected-document endpoint
  and not a path it can stat.
- **A project.** File tree, fuzzy finder (medit's fzf-v1 scoring is pure
  and ports as it is), project-wide search, tree file operations. The
  design question comes first: the Editor has no filesystem view, by
  intent, and a project is a directory view — which capability, granted by
  whom (the picker's "open folder", a derived read-write view like the
  explorer's), and what the tree may do with it.
- **Large documents.** The buffer no longer cares about size; the 256 KiB
  / 8192-line limit is now the document transport's and the pool's
  (`shared/filepicker.zig`, the 8 MiB editor pool, one allocation per
  line from a 64-byte-chunk first-fit pool). medit opens 256 MB.
- **Multiple cursors, snippets, split panes, soft wrap, the outline
  panel's layout, scrollbar dragging, the shortcut overlay, a config
  file and themes** — editor UI with no Moss design question in it.
- **Typography.** Ligature shaping (HarfBuzz upstream) belongs with the
  text-shaping residual of the font arc, not the editor.
- **Not mappable yet** — each needs a thing Moss does not have, and none
  should be approximated in the editor process:
  - *The LSP client* (completion, hover, diagnostics, definition, rename,
    format on save, signature help, document symbols for the outline).
    medit spawns language servers as subprocesses and installs them from
    the network. On Moss a server is a domain the editor reaches over a
    channel; `mshls` (tools/, host-side today) built as a Moss program is
    the first one, and it wants incremental sync, which the change log
    gives. The servers for other languages do not run here.
  - *The git gutter* shells out to `git`. It needs a git implementation or
    a diff against a base the document service can hand over.
  - *ripgrep-backed listing and search.* medit's own walker fallback is
    what ports; `.gitignore` semantics would have to be written.
  - *Tree-sitter grammar download and compile*, the macOS application
    bundle, the title-bar tint.

**GUI editing residuals**

- Unicode word/grapheme navigation (the editor's word class is ASCII
  letters, digits and underscore; a multi-byte character is one step but
  one class) and IME/non-US layouts. Session clipboard shortcuts and
  undo/redo landed on 2026-09-12; multi-click selection (word, line, all)
  on 2026-09-24. The first editing pass provides a caret, keyboard and
  in-window drag selection, local kill/yank, and stable Tab ownership.

### Landed (the story, with the bugs each piece found)

- ✅ **Committed memory: every committed page promised (2026-12-21;
  DESIGN, "Committed memory: every committed page promised").** The
  last overcommit hole closed: spawn promises a frame for every page it
  commits, as `mem_commit` does, so a touch of committed memory never
  fails for want of a frame and `faultIn`'s "no frame" path is gone (a
  promise not kept is a kernel panic). What made it affordable: the
  statics nobody touched reserved and committed where used — the msh
  runtime's (5.1 MB a copy to 0.5; its arena and box pool grow by
  commit, `pool.Grown`, and a large script's no longer come from shared
  buffers), the shell's, `sitecheck`'s 24 MB, `mshcheck`'s 12,
  `medit`'s 8.7, noticesvc's, the users service's KDF area, init's
  unit table, the terminal's scrollback; `ramblk`'s disk committed whole
  at start with a refusal in words. The machine-wide rule (promised
  frames = Σ over domains of committed untouched pages) is checked
  exactly by the self-test and the domain drill at every step, and by a
  kernel thread throughout the 1000-pair race: a domain's count moves
  only under pmem's lock with the total, and with every committed page
  promised the count cannot drift, so stage 3's per-page bits were not
  brought back. On the 512 MB browser drill a desktop with its first page
  has 157 MB free past 17.5 promised (108 past 3.5 before), six pages
  72 past 45.6. Also: the image grew 5.8 MB at stage 4 because a struct
  literal of `webhost.Host` (eight pages' records) is a 1.1 MB constant
  in five images, twice in the kernel; reset field by field, the kernel
  image is 96.4 MB (108.7 before). The network service's sockets are
  bounded by its own account and a share per client, and the browser
  waits for a socket rather than failing a fetch. Bugs: a blanket
  replacement made `arenaReset` call itself (noticesvc's stack, every
  notice drill); a u19 product in the terminal's pool growth; a pool's
  non-zero default would have put it in `.data`; `resetDefaults` first
  read an undefined default at comptime (a compile error, not a bug
  shipped).

- ✅ **Committed memory, stages 4 and 5's first part (2026-12-20;
  DESIGN, "Committed memory: declared at spawn, grown by commit").** A
  program declares what spawn commits by where it puts a static: one
  marked `linksection(usys.reserved)` is placed by the linker after the
  rest of the `.bss`, the image header's new `commit_size` says where,
  and spawn charges up to it and leaves the rest not committed. A
  touch there kills with its own exit code, and the browser says so of
  its tab. `mosslib.commit.Region` is the library over it (steps of
  256 KB ahead of a top, giving back only at `trim`, at least 1 MB at
  a time, refusals as errors with their reason, a host stand-in with a
  limit); `heapalloc`, the JS heap, the picture store, the paint's kept
  surfaces and a bump allocator grow through it, and give back above a
  fallen top and inside large free runs. The page domain's six large
  regions, `jsrun`'s heaps, `unlock`'s KDF area, the Pictures viewer's
  region and the msh runtime's page hosts are reserved: a page is
  charged 10 MB at spawn instead of 450, the viewer 10.5 instead of
  83, `jsrun` 2.3 instead of 22. `sysinfo`'s free is free less
  promised, with the promised count beside it; `pmem` keeps a floor of
  frames no promise takes (8 MB of 512) for the kernel's own objects.
  The browser drill opens five more tabs beside the first (six pages
  live where two fitted), closes them, then loads a page whose script
  grows until it is refused: "out of memory: the cell heap could not
  grow by 617 KB (the machine's frames are all promised)", and the page
  goes on. Found on the way: the interpreter left a run's frames on
  the frame list when a run failed for memory, so their registers kept
  every cell the failed task made alive and the page's next commit
  was refused too (the frames now go as an exception's would); a
  `@min` against a comptime bound made a u24 and the viewer panicked
  on its first picture; the GUI loop's tick read the reserved page host
  in programs that had never hosted a page; raising `max_pages` to 8
  put 1.2 MB of records into every msh program and over the 12 MB
  worker budgets (they are reserved now); and spawn-side promises,
  measured with the page converted, spent 106 MB on the msh runtime's
  untouched statics, so they stay off (Open).

- ✅ **Committed memory, stages 1-3 (2026-12-20; DESIGN, "Committed
  memory").** The user's memory decision recorded, and `mem_commit` /
  `mem_decommit` built on both ports: a domain gives back and takes
  again pages of its own .bss, a commit charges the account chain,
  makes the page tables and promises a frame per page (`pmem`'s new
  `promised` count, which every other allocation leaves alone), a
  refusal is `no_space` with the reason in x1, and a touch of memory
  given back is a fault that names itself. A decommit marks, waits for
  the kernel's copies, clears and retires every core's TLB entries
  before a frame goes; a domain holding a device that translates
  through its tables has its committed pages backed and cannot
  decommit. Found on the way: a promise kept as a count per domain
  drifted onto the pages spawn charged (so promises are per page), and
  x86_64's shootdown recorded the tree a core runs after loading it,
  leaving a window in which a core could cache an entry the shootdown
  skipped (it was there for `shm_unmap` too). Spawn's charge does not
  promise frames: measured, it refuses every page domain on the 512 MB
  rows (Open, under "A program's memory, committed explicitly").

- ✅ **The Pi measured, and its sessions given the machine (2026-12-18).**
  `bench` (msh, the `benchboot` unit at every serial-profile boot,
  the `bench` drill, `zig build bench-host` and `benchcmp`) prints
  one line a result in one format on the three machines; `gpusvc`
  and the page measure their own buffers once at start. Read in the
  source while the board's numbers were awaited: a person's session
  held 500 permille of ONE core for everything in it, charged up the
  parent chain, under a comment that said half the machine: a page's
  layouts spent it in half a second and the session's every thread
  waited for the next second (a 55 ms scroll step took 564). Now half
  of every core, an earlier record's 500 read as the default and
  said. The thermal service reads the load twenty times a second,
  raises the clock on a quarter-busy core, holds it three seconds and
  says every change with the measured clock. Memory attributes,
  faults and the log's return were read and are as they should be
  (DESIGN's table); large pages and the console driver's polling are
  decisions (Open).

- ✅ **Reddit's logged-out page against Chrome, the first list worked
  down (2026-12-17).** `tools/webref` takes a saved page from disk
  (`file://`), compares with scripts off in both (`--no-scripts`),
  refuses hosts outright (`--block`) and writes where it is told
  (`--out`, a private page's renderings kept out of the tree). Fixed,
  each as the general fault and each with a reftest or unit test:
  custom properties of one element that name each other across rules
  (the header buttons had no fill); a stretched flex item definite for
  its contents' percentages (the search bar 28 px of 40), an inline box
  no containing block, `heightIsAuto` asking whether the parent is
  definite; translucent borders blended (the feed's dividers were
  solid white); an empty bordered block collapsing through before it
  was laid out (pages opening with an `hr` in a padded block sat 8 px
  low); a field's placeholder placed by `text-align` and coloured by
  `::placeholder` (the doubled "Search Reddit"); `::slotted()` after
  flattening and a slot passed into a slot not slotted itself (every
  gallery slide stacked); absolute boxes between `top` and `bottom`
  (whole-card links 0 px tall); a single flex line clamped by the
  container's max-height (the gallery 933 px of 540); a picture's
  percentage height and max-height, positioned or not; `object-fit`;
  flex and grid items' computed display blockified (the Join cluster
  75 px off); empty lines zero-height in a flex item (21 px under every
  post title); a grid stretch clamped by max-height and definite; the
  `dvh` family of units; the root's `clientHeight` as the viewport's;
  a flex column of auto height flexing into its min-height (the right
  rail's footer at its bottom). Elements differing by more than 2 px
  from Chrome, scripts on: 208 -> 163 at 1920×902, 212 -> 165 at
  1280×800; structural causes 26 -> 17 and 26 -> 18; viewport pixels
  differing 3.46% -> 2.52% and 5.06% -> 3.66%. Scripts off: 52 -> 45
  and 55 -> 49 elements, 1.77% -> 0.84% and 2.81% -> 2.08% of pixels.
  What is left is the Open entry of the same name.

- ✅ **The page reads its own layout: real intersection and resize
  observers (2026-12-17).** The prelude's stand-ins told every target
  it was in view once and never spoke again, so Reddit's front page
  loaded every lazy picture and its first feed page at load and never
  another. `lib/web/observers.zig` is both interfaces from their
  specifications (thresholds, `rootMargin`, element and document roots,
  `takeRecords`, `IntersectionObserverEntry`; content, border and
  device-pixel boxes, the depth-limited loop and its error event) over
  one host hook, `Host.boxes`, which `lib/web/boxes.zig` answers from a
  layout: each target's box in the viewport, the clips between it and
  its root, the root's area — found once a layout, then a walk up per
  target per update. The page host updates them once a serve-loop turn
  that laid out or scrolled, entries delivered by a task; `webshot`
  likewise (WEBSHOT_SCROLLTO scrolls it). The browser drill's
  `feed.html` is told its far post is out of view at load and loads its
  feed twice as it is wheeled (DESIGN, "The page reads its own
  layout").
- ✅ **Arial is Arimo: the web's named families (2026-12-17).** The
  ChromeOS core fonts (Arimo, Tinos, Cousine; Apache 2.0) and the two
  extra families (Carlito, OFL; Caladea, Apache 2.0), four real faces
  each, vendored in `assets/fonts/` with their licences and packed under
  `assets/families/`; `lib/web/families.zig` is the one alias table
  (Arial, Helvetica, Helvetica Neue, Liberation Sans → Arimo; Times New
  Roman, Times, Liberation Serif → Tinos; Courier New, Courier,
  Liberation Mono → Cousine; Calibri → Carlito; Cambria → Caladea) and
  the generic families (`serif` → Tinos; `sans-serif`, `system-ui` and
  its vendor spellings stay IBM Plex Sans, `monospace` Plex Mono;
  `Segoe UI` and `Roboto` fall through). A bold or italic style takes
  the family's real face, and a run in a real bold face is not
  emboldened. The page asks its host for a face the first time a style
  needs it (`PageReq.attach_family`; the host's read-only view of
  `families/`, as the scripts' faces): a page that names none maps
  nothing. 8.6 MB of boot image and RAM; 14.5 KB of page domain. On
  `boot/web/families.html` every named span is within 1.8 px of
  Chrome's width (DESIGN, "Named families: Arial is Arimo"). Reddit's
  stack passes over Apple's names, Segoe UI and Roboto and is set in
  Arimo.

- ✅ **The TodoMVC corpus: eleven framework-built apps, driven as a
  user would (2026-12-17).** TodoMVC's prebuilt apps — plain ES6 and
  ES5, jQuery, Backbone, React 19, Preact, Vue 3, Svelte 5, Lit 3,
  Angular 21 and the plain custom-elements one — vendored under
  `third_party/todomvc/` (1.37 MB, licences and commit in its README)
  and run in `zig build test` by `lib/web/todomvc_test.zig`, its own
  binary: add, complete, filter, edit by double-click, delete, clear,
  reload, through the events the page host fires and in its order,
  asserted on the DOM and the cascade, no error and no unhandled
  rejection; every app again with a collection and a reclaim between
  every task (`TODOMVC_GC_STRESS=1` for every safe point). All eleven
  pass. Bugs they found, each with a test of its own: a checkbox
  toggled after its click listeners; no focus at all (`focus()`,
  `blur()`, the focus events, `activeElement`; the host now moves the
  focus at the press); no `change` when a field is committed; a
  fragment link that reloaded the page, and no `popstate` for a
  fragment; no event handler attributes until set (Preact's events
  never fired); a MessageChannel stub that dropped React's scheduler
  messages (React rendered nothing); a control's value that was its
  `value` attribute (React's re-render undid the typing in an edit
  field); no selection API; no `dblclick`; and in the compiler, a
  class's name bound after its static fields (Angular never booted)
  and a `return` through a `finally` that kept the try block's
  environment (Angular's component factory panicked).
- ✅ **WPT's script tests run on the host, with floors (2026-12-17).**
  `tools/fetch-wpt.sh testharness` fetches thirteen directories of WPT's
  testharness tests at the reftests' pin (sparse and shallow, 15 MB,
  never vendored), and `zig build wpt` (`tools/wpt.zig`) runs each file
  in a child process — the document on a heapalloc heap as on the
  board, files served through the page host's hooks, our own
  testharnessreport.js, a deterministic fake clock — and asserts per
  directory floors in `tools/testdata/web/wpt-testharness.txt` (a step
  of its own, like test262). The first run: 6,054 subtests, 9 files
  crashed and 3 hung; now 43,888 and none, and custom elements, shadow
  DOM, events, the script and template elements and DOM parsing run
  clean under `WPT_GC_STRESS=1`. Crashes it found: a selector escape
  past U+10FFFF (an overflow), `document.write` into another document
  (an index past the store), a module graph linked past a failed load,
  `child.after()` with its own siblings (a sibling cycle), a
  MutationObserver with no `attributeFilter` (an endless loop). Then:
  uncaught exceptions reach the window's error event (a test's thrown
  assertion had passed), declarative shadow DOM's script side
  (`getHTML`, `setHTMLUnsafe`, `parseHTMLUnsafe`; a root's init moved
  off its wrapper), script types and `import()` from inline scripts,
  event flags and passive listeners, DOMExceptions, node constructors,
  CDATA sections and processing instructions (every Range test's
  fixture needs them: dom/ranges 140 -> 24,380), clones that copy a
  template's contents, weak live ranges (DESIGN, "WPT's script tests on
  the host").

- ✅ **Web components: custom elements, inserted scripts, shadow trees
  (2026-12-17).** Reddit's front page, saved by the owner and rendered
  from webshot's cache, goes from its grey server skeleton to its
  feed, header, tabs, vote bars and right rail as its own components
  draw them. Custom elements are native (definitions, upgrades in
  shadow-including order, the HTML element constructor, `:defined`, and
  the reactions run when the DOM operation's native returns — one engine
  hook, `Vm.host_reactions`); scripts a script inserts run (inline at
  once, `src` and modules on the next turn, then `load` or `error`;
  `data:` modules import); shadow DOM is in the DOM, the cascade, layout
  and events (`attachShadow`, slots and the flat tree, `:host`,
  `::slotted`, retargeting and `composedPath`, constructed sheets and
  `adoptedStyleSheets`, declarative roots in the parser). The browser
  drill loads `components.html` (a loader-inserted module, a dynamic
  import, a slotted, styled shadow tree, a retargeted click, a
  declarative root) and counts its pixels. Bugs the site found: a
  compiler rule that compiled every module factory eagerly (15 MB of
  scratch for a 345 KB module, now 64 KB), a template's `innerHTML` that
  missed its content (every Lit component empty), `extends EventTarget`
  without its prototype, a replace that let the collector free its
  matches, and timers that a zero-timeout poll kept in one turn for
  ever (DESIGN, "A site built of web components").

- ✅ **The world's scripts: the last five, and Nastaliq by language
  (2026-12-16).** Tibetan and Dzongkha, Syriac, Thaana (Dhivehi), Syloti
  Nagri and N'Ko display in web pages and the toolkit in their own Noto
  faces (bundled with their licences), and Urdu, Punjabi in Shahmukhi,
  Saraiki and Kashmiri are set in Noto Nastaliq Urdu when a page's
  `lang` says so (`script.faceForLang`; Arabic and unmarked text stay
  Naskh). The portal with its language list open draws every character.
  hb-shape agreement: Tibetan 82/82 and 160/160 stress, Syloti Nagri
  35/35 and 160/160, Syriac 58/58, Thaana 43/43, N'Ko 32/32, Nastaliq
  20/20; every earlier run kept. What it took: the Universal Shaping
  Engine rebuilt to the specification (categories as Microsoft's data
  gives them, ordered vowel groups, symbol clusters, joiners invisible
  — the stress corpora found it, the word lists had passed), Syriac's
  Alaph forms by the specification's joining state machine, the
  abbreviation mark stretched over its word, Tibetan breaking after the
  tsheg and shad (UAX #14 BA/EX), and one place that says how far text
  ink reaches (Nastaliq's outlines go 1.38 em below the baseline; a band
  left ﷺ's tail cut). Against Chrome with the same faces every new line
  is within 1.4 px wide and 1.4 px tall (the old `normal` difference);
  `webref --same-fonts` now picks Arabic fallbacks as moss does. The
  toolkit stays Naskh (no per-string language; Open). DESIGN, "World
  scripts", "The last five scripts, and Nastaliq by language".
- ✅ **The Terminal and the console editors handle Unicode text
  (2026-12-16).** The Terminal printed anything beyond ASCII as blank
  cells, one per byte; the prompt moved and deleted by byte; the
  Editor's columns came from a hand-written subset of ranges. Now one
  width model (`lib/grapheme.zig`: UAX #29 clusters, 853/853 of the
  local GraphemeBreakTest.txt, and UAX #11 widths with emoji
  presentation; a 9.3 KB table generated by `zig build ucdgen --
  grapheme`) serves all three. The Terminal's cells are `u32`s — a
  code point, a wide cluster's right half, or a cluster in a bounded
  side store — decoded and segmented from the stream as it arrives,
  committed lines in a 1 MB pool; a wide cluster wraps whole, either
  half overwritten clears the other, copy writes each cluster once;
  each cluster is drawn through the font service with fallback, fitted
  to its cells, and a run of a shaped script is shaped across its
  cells (right to left stays in logical order, by decision). The
  prompt moves, deletes (Backspace: the whole cluster) and redraws by
  cluster and cell; medit's columns, caret and drawing are the same
  cells, and it opens and keeps a file with a few malformed bytes
  (shown as U+FFFD, saved unchanged). Password dots are one per
  character; msh strings take `\u{…}`. Bugs found: GB9c as Unicode
  18 rewrote it (10 conformance lines), the old active line showing
  the previous line's bytes past its end, a mixed screen's repaint
  2-3× an ASCII one until shaped runs were cached. Gate rows:
  `terminal` (the cells of a mixed line as logged, ink in every cell,
  and the prompt editing a pasted mixed line by cluster). DESIGN,
  "World scripts", "The Terminal's text".

- ✅ **The world's scripts: right to left (2026-12-15).** Hebrew and
  Yiddish, Arabic, Egyptian and Moroccan Arabic, Persian, Gilaki,
  Mazanderani, Urdu, Punjabi Shahmukhi, Saraiki, Sindhi, Kashmiri,
  Pashto, Sorani Kurdish, South Azerbaijani and Uyghur display in web
  pages and in the toolkit, joined and in order, and edit in fields with
  a caret and selection that move on screen. `lib/bidi.zig` sits in the
  web engine's inline layout (a paragraph string with the controls
  `unicode-bidi`/`direction` stand for; words cut at level changes and
  measured in their direction; each line reordered, inline boxes split
  into pieces with their edges where CSS puts them), in its fields
  (`paint.fieldVisual`) and in fontsvc (a string is one bidi paragraph,
  laid out in display order; `FontGlyph.level`/`flags` in its old
  padding, the direction in `layout`'s role bits). `textrun.Visual` is
  the shared caret/selection model (edges, bias, visual moves, logical
  selection as rectangles). CSS/HTML: `direction`, `unicode-bidi`,
  `dir` (`auto` by HTML's first-strong rule), `bdi`, `bdo`, start/end
  alignment, logical properties flipped by the element's direction in
  the cascade, `float: inline-start`; block level: margins, tables,
  flex, grid and multicol from the right. Against Chrome (`webref
  --same-fonts`, 14 lines in eight languages): every line's word order
  the same, words within 5 px. The portal's boxes: 32 → 28, all in
  scripts with no bundled face. No face added: Plex Sans Arabic covers
  every main alphabet of the 15 Arabic-script languages (CLDR
  exemplars). Gate rows: `webpage` (the scripts fixture draws Hebrew and
  Arabic, no box; their faces read for the pages), `fontscale` (fontsvc's
  run in display order, Arabic joined). DESIGN, "World scripts", "Right
  to left".

- ✅ **The world's scripts: the shaper joined (2026-12-15).** Hindi,
  Marathi, Nepali, Sanskrit, Bengali, Assamese, Punjabi, Gujarati, Odia,
  Tamil, Telugu, Kannada, Malayalam, Sinhala, Meetei Mayek, Khmer,
  Burmese and Shan draw shaped in web pages and in the toolkit; Thai and
  Lao get their marks placed; Latin, Greek and Cyrillic their combining
  marks by the faces' anchors. `lib/textrun.zig` calls `lib/shape.zig`
  for the runs that need it (one glyph type, the shaper's; the Script
  property mapped to ISO 15924 by a table `tools/scriptgen.py` now
  writes; `lang` from the document to an OpenType language system) and
  keeps `simple` for the rest (116 ns a Latin word against 5 µs
  shaped). A `textrun.Shaper` per caller — fixed scratch (97,848 bytes,
  the shaper's own bound for a 128-byte piece; longer runs cut at
  clusters) and a bounded cache of shaped runs in font units — comes
  from one block mapped at first need (`usys.lifeBlock`: 528 KB in a
  page, 160 KB in fontsvc; a Latin page never maps it). Cache hits:
  92–95% on the portal, en.wikipedia's Main Page and the scripts
  fixture, no clears; an all-Latin page lays out and paints as before
  (13.0 ms against 13.0), a scripts page's relayout costs 0.3–1 ms more
  than drawing its boxes did. Cluster stops (`textrun.Stops`, from
  `layout.Fonts.stops` and `ui.Typeface.stops`) under the web field's
  caret, selection, hit test and find, and the toolkit's editor (arrows
  by cluster, Backspace a code point), field, truncation, wrapping and
  click. Thai, Lao, Khmer and Myanmar break between clusters (UAX #14
  SA without a dictionary); a line of `line-height: normal` grows for a
  taller fallback face, as Chrome's does (Myanmar's 15 px in both).
  Latin kerning and ligatures stay off: kerning every word made
  relayout 24% dearer and came out no closer to Chrome. Found: the
  shaper's bounds overflowed a `u10` at comptime; fontsvc folded each
  glyph's offset into its pen, so a client could not find a cluster's
  x, and left out glyphs the atlas could not hold. The shaper's tests
  read 18 of their faces from `assets/fonts/`. Gate rows: `webpage`
  (the fixture, 18 more lines, boxes only for its Hebrew word; the
  Myanmar face read for the pages), `fontscale` (कि, கொ, น้ำ, ကြ from
  fontsvc, each one cluster). DESIGN, "World scripts", "The shaper
  joined".

- ✅ **The world's scripts, stage 1: every script that needs no shaping
  (2026-12-15).** Wikipedia's portal showed rows of boxes. Korean,
  Armenian, Georgian, Amharic, Tifinagh, Ol Chiki, Thai, Lao, Cherokee,
  Inuktitut syllabics, Glagolitic, Gothic and Tai Le now draw, and the
  Latin letters Plex lacks (`ɔ ɛ ʋ ḓ ḥ`… of Fon, Ewe, Venda, Tashelhit);
  of the portal's 317 characters without a glyph, 222 are left, all in
  scripts that need bidi or a shaper (stages 2 and 3, Open above) or
  have no face. 29 OFL faces (IBM Plex Sans KR, Arabic, Hebrew, Thai;
  Noto for the rest, chosen by measured cmap coverage) live in
  `assets/scripts/`. `lib/script.zig` is the Script property
  (Scripts.txt 18.0 through `tools/scriptgen.py`, 6.9 KB) with each
  script's face and need; `lib/shape.zig` is the one run-based entry
  point — run of text + face + script + direction → glyphs with offsets,
  advances and clusters — which the web engine's `FaceFonts` and
  fontsvc's `layout` both call, today one glyph per code point, and
  which draws as boxes a script whose need is not met (Hebrew and Arabic
  read backwards, Devanagari's vowels on the wrong side: wrong, not
  rough). Owners: fontsvc parses a face in place from the archive on a
  string's first need, so a GUI client gets it by the channel it holds;
  a web host derives a read-only view of `scripts/` and reads a face on
  its first page's `attach_face`, which every asking page maps; a page
  or app in Latin pays nothing. A line keeps its face's metrics, so
  Latin with Hangul does not jump. Each load logs `webpage: N characters
  had no glyph (scripts…)`. Found: the CJK fallback's comment promised
  Hangul and its cmap has 3 syllables; the toolkit's text had no
  fallback face at all. Gate rows `webpage` (a fixture of the scripts,
  its count of boxes exactly its one Hebrew word) and `fontscale`
  (fontsvc draws each script, none a box). DESIGN, "World scripts".

- ✅ **The bidirectional algorithm, as a library (2026-12-15).** The
  first piece of right-to-left support: `lib/bidi.zig`, UAX #9 at the
  system UCD's 18.0.0 — P2–P3 with `ltr|rtl|auto`, X1–X10 to depth 125,
  W1–W7, N0 with canonical bracket equivalents, N1–N2, I1–I2, L1 per
  line, L2 as visual runs, L4 as `displayCodepoint` — over UTF-8 with
  byte offsets and a level per byte, because the line editor and the
  web engine both hold UTF-8 and byte positions. Lines are cut after
  resolving (a paragraph resolved once, each line's L1 and runs
  separately); a `Line` maps code points between logical and display
  order, a caret (offset and bias) to a display edge and back, moves it
  visually, and splits a logical selection into display pieces. The
  caller owns every output; scratch is an allocator parameter, freed
  before `resolve` returns; lines never allocate. Text with no RTL or
  formatting character is one scan and a memset. Tables by `zig build
  ucdgen -- bidi` from `/usr/share/unicode-data`: 10,520 bytes.
  `BidiTest.txt` 770241/770241 and `BidiCharacterTest.txt` 91707/91707
  agree (the second through the UTF-8 API). The one bug the suite found:
  I1–I2 applied per sequence raised the levels X10 reads for the next
  sequence's `sos`/`eos`. Not integrated anywhere yet (Open: "The
  world's scripts"). DESIGN, "Bidirectional text: the algorithm as a
  library".

- ✅ **The browser tries HTTPS first (2026-12-15).** As Firefox and
  Chrome do: an address typed without a scheme, a link, a form's GET
  and every redirect of a navigation to an `http://` URL is tried over
  https first, and loaded over http only when the try fails to connect
  (3 s), fails TLS (a certificate that does not verify included) or
  does not answer; an HTTP status over https is an answer. Exempt: IP
  literals, `localhost`, single-label names, explicit ports. The
  fallback is never silent: the address shows `http://…`, the status
  line says "HOST has no working HTTPS; loaded without it", the log
  says why the try failed, and the host is remembered for the window's
  life. The mode is `upgrade` (an `http://` the user writes out is
  loaded as written), `strict` (that one is tried too) or `off`, from
  the administrator's `https:` in `conf/app/web.msh`. The policy is the
  browser's — its page leaf's `https` and `exact` — and the window's
  broker (`webhost`, the capability it already holds: the session's
  network view) performs the try; the decision is pure
  (`lib/web/https_first.zig`). No kernel, syscall or capability change;
  no other broker client is upgraded. Gate row `browser`: fixtures on
  the default ports and a `plain.moss.test` with the wrong certificate.
  DESIGN, "HTTPS first".

- ✅ **A page's own history is not a load (2026-12-14).** The browser
  window loaded `app.html` again for ever: its script pushes an entry
  and goes back, the page reports both URLs inside one frame, and the
  page leaf's runtime loaded any leaf URL that was not the page's
  latest report — the app takes one event a tick, so it lagged by one.
  `guipage.sync` now loads only when `nav` changes (or the leaf is
  new); a URL taken from the page is never a load. And Back/Forward
  over a script's entries are the web's: a `url` event says how it came
  (`wire.UrlKind`) and the page's index in its entries; the browser
  counts the shown document's own entries in its lists and steps
  through them with the page (leaf `step`/`step_nav`, host command
  `traverse`, relay record 15): `popstate`, no load. A fragment change
  is an entry of its own, as on the web. Everything is the page domain,
  the window runtime and the browser app: no kernel or capability
  change. Gate row `browser`: app.html settles (three seconds, no load)
  and Forward/Back step it with no load; host test in `script.zig`.
  DESIGN, "A page's own history is not a load".

- ✅ **Window headers an application can fill (2026-12-13).** Queued
  item 7. The title row beside the window dots can hold an
  application's own controls, so a window spends no row on its tabs or
  its path; the window keeps its name for the top bar and the dock
  (the surface title), and every action stays in the top bar's menus.
  All of it is the window-frame library and the toolkit, on the
  application's side: no kernel, service, capability or wire change.
  The frame (`wf.drawChromeHeader`, `wf.holdHeader`,
  `wf.grabPoint`) draws the bar and the dots, answers the room right
  of them, and routes a press on a claimed part to the application and
  every other press in the row to itself (drag, edge snap, double
  click to maximize). msh applications say `header:` on the view's
  root; the rule for a header that does not fit is one line, flexible
  widgets (tabs, a trail, a field, `flex`) shrinking to two control
  heights without losing anything, then `optional` children leaving
  first-listed first, then a cut at the right edge said as `gui:
  squeezed`. The toolkit gained the strip's header look
  (`paint.tabStripAs`, `tabStripUsed`, `tabStripWant`) and a one-line
  trail (`paint.breadcrumbLine`: leading folders give way to "…"),
  host-tested. Trusted surfaces keep the plain frame by construction:
  the frame answers a trusted window no header and takes no claims
  from it, the runtime refuses a trusted view with one before its
  first commit (`gtrust` asks and expects `header=refused`), `passform`
  never asks, and "Keep this display?" is the compositor's own. The
  header gives an application no pixel it did not own already (the
  whole surface was always its to paint); who owns a window is still
  said only outside it, by the top bar, the dock and the secure strip.
  Adopted: Settings and the Clock (their tabs), Files (its path), the
  Editor (its documents' tabs); each window a row shorter. Found by
  looking: Settings' five tabs want 664 px of a 610 px header at 1.5x,
  and the first picture had "Notifications" behind a scroll arrow
  where the old full-width bar showed all five; a header that is a
  `tabs` with `bar: true` is now in the title row only while every tab
  fits whole and is the bar under it otherwise (`gui: header tabs …
  under the title row`), so Settings at 1.5x and 3x looks as it did.
  Drills: the Editor's title clicks grab at its logged `grab=` (the
  row's middle may be a tab now), `gtrust` checks the refusal; every
  other drill clicked by logged positions and needed nothing. Left:
  Files' toolbar stays a row (five buttons beside a path that needs
  the room); no application has a search field yet; the Terminal,
  Users, Activity and the browser keep their title rows.

- ✅ **The gate runs the Pi's desktop: `+1x` rows (2026-12-13).**
  Queued item 6. The Pi runs 1.0x text on 1920x1080; every GUI drill
  ran its session at 1.5x on 1280x1024 (not 1920x1200, as the item
  said), and windows had been wrong only on the board. A `+1x` row
  boots the drill as the Pi is set: QEMU's monitor says 1920x1080 in
  its EDID (the compositor boots at the native mode) and the row's
  archive is the gate's with `conf/skel/font.msh` at 1.0
  (`boot/conf/skel/font-1x.msh`, `mkmarc --base`), so the user's saved
  scale is 1.0 from the first login and the top bar pushes it to
  fontsvc as it does a Pi user's; no application can tell. Rows:
  `guishell`, `display`, `guishellro`, `firstboot`, `desktop`, both
  ports. The runner lost what it had written down for 1.5x on 1280x1024
  (the tablet's divisor, a maximized window's width, a screenshot's
  size, bar and dock probes, the desktop drill's snap targets and its
  windows' dots, the display drill's modes) for `screenW()`/`screenH()`,
  `onex` and each window's own `[unit] gui: dots`; and each row's
  screenshots carry its suffix (a row and its twins wrote over each
  other's pictures). Two checks every drill now makes at every scale:
  `wf: window outside the work area` (the window frame) and `gui:
  squeezed` (the widget runtime: a button, switch or one-line label
  painted narrower than its content). At 1.0x on 1920x1080 the drilled
  windows were all right; the checks found, at the gate's other
  scales: Software Update's daily-check switch cut short from 1.25x
  (switches now wrap a long label beside the control, `paint.
  toggleSizeIn`, host-tested), the Calendar's today button wider than
  its cell at 1.5x (it fills the cell), and one-line labels cut short
  that are sentences (Logs' "Saved … lines as …", the Demo window's,
  the component gallery's, and at 3x Settings' "Keep this
  resolution?" and "Resolution saved for this monitor."), which wrap.
  Found on the way: `guishell` clicked a reopened Files' rows by the
  closed window's list line, before the new window existed (under
  load, the clicks went to Settings); it waits for the new list and
  the window in front. Left: window `width:` is pixels, so at 1.0x on
  1920x1080 windows are small in the middle of the screen and at 3x
  cramped (a width in text units would follow the scale; it changes
  every window and is for the owner); the rows cover the session
  drills, not `editor`, `explorer`, `terminal` or `gfx` (no session,
  so only the screen size would change; all four passed as `+1x` rows
  when tried); the Terminal's grid has no inset from the window edge.

- ✅ **A present timed to the frame, and the interrupt asleep while
  idle (2026-12-13; drilled on the model; run on the board and made the
  standing display's default 2026-12-14, the `hvslate` trial unit
  gone).** The display's queued refinement: the
  standing display flipped every frame, but a frame went out at the
  bell just after one blank and was shown at the next, a frame old.
  The driver owns the interrupt, so it owns the clock: at each
  interrupt it reads the system counter after the HVS's frame count,
  and `hvs.FrameClock` takes the blank as the least delayed of the
  recent samples (the handling delay is never negative) and the period
  from the least delayed samples near each end of a 60-frame span;
  `FlipReq.clock` answers the latest blank, the period and the blank
  the last flip was taken at, in the counter's ticks, which the
  compositor reads too (no new capability: the flip channel). The
  compositor owns the deadline (`shared.display.Pacer`): the slot is
  the next blank less a margin (2 ms, 1 ms wider a miss to 8, narrower
  after 600 made) and the longest of its last 32 presents, and a frame
  owed goes out at the last wake before the slot. That wake is its 10
  ms tick: user space has no finer timer, so a present lands within
  the tick before its slot, about half a frame's gain on average, not
  a whole frame; the kernel's one-shot deadline timer it would take is
  described in DESIGN and not built. A miss is a frame late and whole
  (the buffer copied into is neither shown nor pointed at until the
  flip), said and widening the margin; with no clock (any unit but
  `hvsflip`, a polling driver, the firmware's buffer, virtio) nothing
  of it runs and the compositor says so. The interrupt's sleep: 500 ms
  with nothing asked and nothing pending, once confirmed, turns INTEN's
  bit 7 off; the next flip, pointer move or clock ask clears the latch
  the blanks slept through and turns it on before writing, so that
  flip is seen at the first blank after it; slept frames are not
  counted missed; the lost interrupt is a doubt while awake as ever.
  Both are arg bits (12, 13), built as one trial (`try=hvslate`) and,
  after the board run, hvsflip's own (arg 14400; DESIGN has the
  numbers). Closed on the way:
  a driver-side revert now reaches the screen at once (the bell's ring
  with no flip in flight is asked about). Found while drilling: a new
  drill's boot profile is an enum in shared/lib.zig
  (`BootProfile`) besides its units, and a profile not in it boots
  `system` and hangs quietly at "system up"; and the model's
  pixel-valve event was raised in the same step as the HVS's frame
  start, so a lead between the two could not be drilled (the model
  now orders the two events in time, `Fault.latch_lead_ms`). Tests:
  host (the clock's estimates under delays and across spans; the
  pacer's slot, waits, misses, margin, bound and line; the sleep and
  wake on the model, the blank between the wake and the write, a valve
  silent at its wake; a miss on the model costing exactly one frame
  with the screen whole throughout); the `fliplate` drill (two boots:
  presents made and missed with the margin widened while a window is
  dragged, the screen checks clean, the interrupt asleep after the
  drag and woken by a flip seen taken; then a valve silent at its wake
  reverting, posted); `flipbare` requires the no-clock line.

- ✅ **The lint is one library, in the Editor too (2026-12-13).**
  Queued item 4, stage D, as the owner decided: one lint library for
  the host tool and the OS, and the deeper lints on it.
  `lib/lint.zig` (`lint.For(mshl)`, freestanding, everything in the
  caller's arena) walks the interpreter's own tree: the parser, given
  a span table (`mshl.parseSpans`; the interpreter's own parse pays a
  null test per node), records each node's bytes, and a name in a node
  is a slice of the source, so its place is its address. A problem has
  bytes, a severity, a stable rule name and one sentence. Carried over
  from mshlint with the same verdicts: unbound and used-before-let,
  unused `let` in a function, typed `let` against a literal, arity of
  the file's `def`s and the verbs' signatures, both a piped value and
  an argument, a literal that cannot be the parameter, `return`/
  `break`/`continue`, a `def` shadowing a builtin, a block that does
  something before a stage that stops (modules read through the
  host's `Options.modules`), an endless `range`, an arm after a
  catch-all. Left to the parser, which refuses them now: duplicate
  record keys, a `match` without a shape that is not exhaustive, a
  parameter twice, a `def` of the language's own word, a chained
  comparison, `$x` bare in a string, an operator without its spaces.
  New: a parameter nothing reads (and a name starting `_` meant
  unused), a `let`'s own value reading its name, an arm with a literal
  (or an `ok`/`err`) an earlier unguarded arm takes, a written-out
  shape a `match` does not cover (the interpreter's own `uncovered`,
  run before the match does; a `$shape` is left to it), duplicate keys
  in record patterns and shapes; a name called as a command counts as
  read; a `def` bound twice is not judged for arity. A walk that
  passes 256 levels (a chain of 20,000 `+`s) stops with a warning, at
  160 KB of stack in ReleaseSafe. mshlint is the library plus files,
  modules and the unit table (its tree-sitter dependence gone; the
  session shell's store check moved into `shared/units.zig`, so the
  Editor has it too); mshls takes its diagnostics (with the rule as
  the code), hover, definition and symbols from it, and a unit key's
  line on hover. The Editor's checker runs it on a text that parses
  (its memory reset after the parse); the Editor counts errors and
  warnings in the status line, logs each mark under its test flag, and
  F8 says which it reached. The shell's Tab offers the session's own
  names (`Interp.sessionNames`). No capability added or widened, no
  kernel change. Found by the new rules: 13 handler parameters in
  boot/'s pages that nothing read (`view: fn [state]`, `update: fn
  [state, ev]`, `def with [state, ...]`), now `_`-named; a docs
  example (`fn [x, y] { $x }`) that read one of two. Found on the way:
  `match` arms in a function answering a `range` were taken for a
  value made whole (a one-stage pipeline is the statement's, not a
  bracket's). Cost: 129 KB in 5,000 lines in about 31 ms (ReleaseSafe,
  host) and 7.6 MB of the checker's 12 MB. Tests: every rule with its
  negatives, the analysis, the bounds, every `.msh` under boot/ and
  lib/msh/ and the documentation's transcripts clean
  (`lib/lint_test.zig`); the tool's output, unit files and a module
  from disk; mshls's codes and unit-key hover; the session's names in
  completion; the `editor` drill (an unused `let` a warning at its
  name, `$nme` an error at its bytes, one of each, F8 to both, gone
  when the lines go, the document's digest after reopening) and the
  `shell` drill (Tab on a `let` and a `def` of earlier lines). DESIGN,
  "The lint is one library".

- ✅ **The Editor knows unit files (2026-12-12).** Queued item 4,
  stage C, as the owner decided: one shared key list and set of
  refusals for init's `parseUnit`, the lint and the Editor.
  `shared/units.zig` describes every key of a unit file and of the
  records in it (`give`, `app`, `budget`, `restart`, `certify`): its
  kind, a one-line summary, its closed set of words (tags, images,
  boot profiles and device kinds from their enums; grants; displays,
  held to `lib/bootflags.zig`), and what init does with a value it
  cannot use (refuse the file, drop or fail the give, read on without
  it). Init reads every key through accessors whose names are an enum
  made from the table, and a comptime check over its own source fails
  its build when the table has a key init never reads or `parseUnit`
  reads one by a bare string; init's behaviour is unchanged (a key it
  does not know it still ignores without a word). `Reader(mshl)` checks
  a text as init reads it (`parseData`, with positions from a lexer
  walk matched to the value): an unknown key with the nearest one
  (`esential` is `essential`), a wrong kind, a word outside its set,
  and the combinations `parseUnit` refuses or leaves out, each an
  error where init refuses and a warning where it reads on. mshlint
  uses it in place of `unit_keys` and its `app:` check; the Editor
  tells its checker a document is a unit file by its path
  (`check.Language.unit`/`session_unit`), and the checker adds the
  table's problems to stage A's and completes keys (less those
  present) and words with the table's lines (`Kind.key`, `Kind.value`);
  mshls completes the same. No capability added. Found on the way, two
  things the tree does on purpose that a stricter reading called
  mistakes, now said in the table: mshrun's `{ tag: store }` (the
  shell's `run` reads it; init makes nothing of it) and `introspect`
  in a session unit (honoured in an administrator's session). No unit
  file under `boot/` had a mistake by the table. Tests: the table, the
  checks (unknown key and its suggestion, kinds, closed sets, a nested
  give, `app:`, a session's grants), completion, `unread`, and every
  unit file in the tree checked clean (`lib/units_test.zig`); mshlint
  and mshls tests; the `editor` drill saves `unitdrill/conf/units/
  probe.msh`, sees a misspelt key named with the right one, takes the
  key from the popup and reopens the bytes. DESIGN, "The Editor knows
  unit files".

- ✅ **The Editor completes msh (2026-12-12).** Queued item 4, stage
  B, as the owner decided: proactive, every command tagged by family,
  programs on the store through an explicit read-only listing, one
  library. `lib/complete.zig` answers, for a text and an offset, what
  the word there is and what could go there, best first, each with a
  kind and a line; the lines are the command reference's own
  (`lib/cmdindex.zig`, written and checked by `cmdref` from the pages
  and docs/msh.md's table), names in scope are read from mshl's lexer
  (so a line that does not parse yet completes). It runs in the
  checker's domain (`check.Req.complete`); the Editor only narrows by
  comparing bytes. The popup opens after 300 ms still on a name, at
  once on Ctrl-Space (seat key 219), takes Up/Down/Enter/Tab/Esc and
  a click, passes every other key to the document, and is drawn from
  the palette and the fonts (drilled at 1.0x and 1.5x). Capabilities:
  the filesystem service grew names-only views (`derive_names`:
  the folder's listing and nothing else) and init `names: true`; the
  checker holds two under the new tag `programs` (your `img/`, the
  system store). The checker's call is now a worker thread's (an
  answer the Editor no longer wants is dropped by sequence), and a
  checker that died is given again at the next request through the
  new `again` end (init answers it `reintroduce` and nothing else;
  `reintroduce` now also re-gives a plain unit give). The shell's Tab
  and mshls complete with the same library. Bugs found: mshls offered
  nothing in scope while a file did not parse (its scopes are the
  tree-sitter parse's) and variables where a command goes; the
  shell's completion knew 33 commands of 282; a caret just inside a
  string's `${` was read as inside the `${`. The `editor` drill takes a
  builtin, a name in scope and a store program from the popup, sees it
  at both scales, has the checker fault on a completion with typing
  going on (saved to the byte), and sees a fresh checker answer; the
  checker's own probe shows its store view opens nothing. DESIGN,
  "The Editor completes msh".

- ✅ **The standing display: the flip driver at every Pi boot (2026-12-12;
  drilled on the model, NOT YET RUN ON THE BOARD).** The user's switch,
  once the board had kept a confined trial and the refusal probe said
  PROVEN (12 refusals in 12 looks, none before or after). `hvsflip`
  is the `hvsiommu` trial's configuration and devices (arg 64 + 2048)
  started by the screen's late give at every boot whose arguments do
  not say `display=firmware` (a new settable flag, `lib/bootflags`,
  passed by root as `BootReq.display_choice`; a unit's `display: flip`)
  or name a trial (each trial's `not_with` names `hvsflip`, and init
  refuses a unit a trial of this boot excludes before the trial is up).
  No keep question (`FlipResp.adopted.flags` bit 1): every revert and
  every decline is said in one warning and posted to the
  administrators. Its marker, `state/display/unconfirmed.msh`, is
  written before the first write and removed by the driver once its
  flips have run clean 3 s at 32 bits; init's new `guard:` key does not
  start a unit whose file is still there, says so in three lines and
  posts it (as `init`, starting the hub for it), until a person removes
  the file. Quiet in standing use: the trial's detail at the debug
  level, the marked lines' 1.5 s pauses gone, no whole-memory watch,
  the 5 s costs lines under `debug=` only, one summary every 30
  minutes: about ten `hvs:` lines a boot (the `flipstand` drill holds
  it under 25). Bugs found: `not_with` held 4 names and the trials
  gave 6, the 5th and 6th dropped without a word (8 now, and the trials
  give 7); two board log lines were "a line too long to log" (the
  CONFINE and REFUSAL PROBE marked lines, about 290 and 260 bytes):
  split, with four more near the limit, and the formatter now cuts
  with ` (cut)` instead of dropping. Drilled: `flipstand`, four boots
  of one disk (`display=firmware`; standing, confirmed, quiet; a model
  stalled before confirmation, reverted and posted, the marker kept;
  the boot after it held by init's guard and posted).
- ✅ **The sign-in screen stays up, and comes back (2026-12-12; seen
  on the Pi, drilled in QEMU, NOT YET RUN ON THE BOARD).** On the Pi,
  Enter in the sign-in screen's name field sent `login` an empty
  passphrase. `login`'s length rule stopped the script, `gui-screen`
  had no restarts, and the monitor showed a pointer until a power
  restart. Reproduced in `firstboot` with the old script: a name and
  Enter, or Enter alone, ended it. A wrong passphrase or an unknown
  name closed the form for two seconds and brought it back empty with
  nothing said. Now `login` answers its length rule `err denied`, as a
  wrong passphrase (`passwd`'s rule likewise: it stopped the Users
  app's script on an empty current passphrase). The form catches empty
  fields itself, and Enter in the name field goes on to the
  passphrase. Each refusal is said when the form opens again, in one
  sentence that never says which was wrong, with the name kept, the
  passphrase field emptied and the keyboard in it. One script serves
  the machine and the drills: `gui-session.msh` is gone, and the
  drills' front doors run `screen-login.msh` given `words: [once]` (a
  new unit key: a unit script's `$args`). Init: `restart: { period: S
  }` refills a budget after a life of S seconds (budgets were the
  boot's), and `instead: NAME` starts a unit in the place of one out
  of restarts. `gui-screen` is `{ max: 5, period: 60 }` with `instead:
  gui-screen-down`, a plain page that says signing in is not
  available (the first boot's setup names it too). The serial shell's
  passphrase buffer was 128 bytes against the manager's 256. Gate
  row `firstboot` drills all of it: empty fields, a wrong passphrase,
  a name too long, an unknown name, the screen ending and coming
  back, the down page. DESIGN, "The sign-in screen stays up, and
  comes back".
- ✅ **The sign-in form stays up while it checks (2026-12-13; seen on
  the Pi, drilled in QEMU, NOT YET RUN ON THE BOARD).** On the Pi the
  form closed on Enter, the monitor showed nothing for the two seconds
  of the check, and a new form opened with the refusal. `login` is now
  also two commands on the same channel, `login-start` (the manager's
  `login`: the passphrase crosses there, as before, and is wiped from
  the page) and `login-wait` (its `wait`). The form uses the `gui`
  runtime's `again`: it draws "Checking…" with its fields and button
  disabled, then checks, and says the refusal in the same window (name
  kept, an empty passphrase field with the keyboard) or closes as the
  session comes. Toolkit: a field's `disabled`; `GpuReq.drop_input`,
  which the runtime asks when an `again` run ends so keys typed into
  the busy window are not typed into the next attempt (three were, in
  the drill, before); a secret field's text zeroed when the view drops
  it and when the window ends. The first boot's account step says
  "Creating the account…" the same way. No capability added or
  widened. Gate row `firstboot`: the checking state (screendump), the
  dropped keys, no close or new window between submit and refusal.
  DESIGN, "The sign-in form stays up while it checks".
- ✅ **The other forms say what they wait for (2026-12-13; drilled in
  QEMU where it can be, the network step NOT YET RUN ON THE BOARD).**
  The first boot's network step says "Looking for networks…" around
  `wifi-scan` and "Joining…" around `wifi-join`; the Users app says
  "Creating the account…" around `user-add` and "Changing the
  passphrase…" around `passwd`. Each is the `again` change in the
  script alone: buttons and fields disabled, what was typed meanwhile
  dropped, the outcome said in place, the passphrase fields renewed
  (empty, the old text wiped) after every answer, the passphrase read
  from its field and never kept in the state. No capability or
  protocol changed. Gate row `guishell`: Users' two lines around a new
  user; a wrong passphrase (busy picture `users-changing.ppm`, three
  dropped keys, the refusal in place, three new empty fields), then
  the right one into those fields alone, then back. `firstboot`: the
  network step passed by on a machine with no Wi-Fi card. The sweep's
  findings are in the residual. DESIGN, "The sign-in form stays up
  while it checks" (its last part).
- ✅ **Any bytes, and a notice out of sight (2026-12-13).** A download
  was text only and ended unseen behind other windows. The document
  broker's `begin_as` carries a kind (`text` or `bytes`), the caller
  code's choice: a bytes staged save's parts are written as they come,
  while documents keep their text contract (`load`, an Open and Files'
  handoff still refuse what is not text, and a large binary file now
  says it is not text rather than too large for the Editor). A download
  is bytes, cut anywhere, up to 4 GB (`dl.max_bytes`, its own limit on
  its broker client: nothing holds it whole; past it, refused at the
  head or stopped, with a sentence), the full volume its real bound
  (`no_space`, the staging file removed, a plain sentence). A
  navigation opens as a look (`web.open_look`), so a file over the
  page's 24 MB cap is offered at all: until now none was. The
  suggested name is decoded and made safe (`dl.suggestName`,
  host-tested). The browser's unit is given the session's notice
  service, as the Clock, Calendar and Terminal are: init introduces it
  under its unit name, so its notices are stamped `browser`; a
  download that ends with the window not in front or its tab not
  showing posts one, and a press on it brings the window up by the
  bar's rule. `digest` (size and SHA-256 of a file). Gate row
  `browser`: a short download ends behind the next Save dialog and the
  service stamps its notice the browser's; a hostile name arrives
  `_.huge.bin`; a 4 GB-and-a-byte answer is refused with no file; a
  four-part binary download's digest matches on the wire and on disk.
  Found: `serve` ended its server when a spawn was refused for room
  with finished workers holding it; it reaps one and retries now; and
  x86_64's Pictures image passed the 4 MB program stage (now 5 MB);
  and the home's filesystem service died (silently: its panic now
  logs) of a read that crossed its backing file's 32 KB window.
  DESIGN, "Any bytes, and a notice out of sight".

- ✅ **A download beside the window (2026-12-13).** The browser's
  download was `fetch` then `save-as` inside `update`: the window froze
  from the click to the save, the body was held whole, and a page's
  report alone opened the dialog. Now a report is only an offer row
  (Save… and Dismiss, in the window's chrome); Save… hands the URL to
  the window's own broker (`download-start`), which runs it as a job on
  a thread of its own beside the pages and the window (`guidownload`,
  three at once, a fourth refused in a sentence): the Save dialog
  first, then the bytes through a broker client of its own under every
  rule a page's fetch has, streamed in 64 KiB parts (cut on character
  boundaries) into the document endpoint's buffer. The document broker
  gains `begin_as`/`abandon`: Save As whose parts go to a staging file
  beside the chosen name, renamed over it by the last; a failed part,
  a cancel or the writer's end removes it, so nothing half-written is
  ever under the name. The reach is `save-as`'s (the one file the user
  chose); nothing new holds the network or the home. Progress reaches
  `update` as coalesced `transfer` events the loop takes on its tick;
  Cancel; closing a tab leaves its downloads running, closing the
  window cancels them. Gate row `browser`: the offer opens nothing until
  Save…; a slow fixture (`webslow`) runs while tabs switch; three at
  once and the fourth refused; Cancel leaves no file and no staging; a
  five-part UTF-8 download's digest is the fixture's and a session
  checker (`dlcheck`) finds it whole on disk; the window's close
  cancels the rest and leaves nothing. Found: the old path's GUI-thread
  `fetch` shared the program's network buffer unlocked with the page
  thread. DESIGN, "A download beside the window".

- ✅ **The display's vertical blank by interrupt (2026-12-12; drilled
  on the model, NOT YET RUN ON THE BOARD).** The user's option A: the
  display driver is given the pixel valve and its interrupt by
  capability in its unit, and a flip is seen taken at the vertical
  blank instead of when the compositor asks. The pixel valves'
  interrupts go to the GIC directly (SPI 0x65, 0x6e), so no owner for
  the display's L2 controller and no syscall: `dtsvc` hands the valves'
  interrupts over, the trials are given both valves (optional), and
  `hvsdrv` maps the one behind its adopted channel, binds its
  interrupt, writes INTEN bit 7 (`PV_INT_VFP_START`) alone and clears
  INTSTAT bit 7 at each interrupt, never the timing. It is tried for
  250 ms against the HVS's frame counter before the first list, and a
  valve not given, INTEN already in use, or a bad verdict declines the
  try in one line, nothing written; polling is a unit's choice only
  (`hvspoll`, arg bit 7). The flips' rule is unchanged, applied at the
  interrupt (`Flipper.atVblank`); no interrupt for 250 ms while
  flipping ends the try. The compositor is told by a notification of
  the driver's (`FlipReq.bell`) and drops its tick for a flip in flight.
  Said: `hvs: vblank:` lines (the valve as found, the first three
  interrupts with where the HVS was, the verdict, a costs line each
  5 s: rate, frames missed, the HVS's line at the interrupt, flips seen
  at the 1st or 2nd interrupt after their write). The model has a
  pixel valve and the fake driver a thread standing in for the kernel's
  delivery; `flipfake` and `flipbare` drill the path and a third fake
  driver with the valve withheld drills the `NOT GIVEN` line. Bugs
  found on the way: `settle` answered from the vertical blank still
  said `pending` while a pointer move waited behind a flip already
  seen taken (the drag test caught it: the outcome is told first now);
  the costs line did not fit the log's 256 bytes beside the flips'
  (its own line, host-tested to fit); and the first lines counted the
  frames of the driver's own marked pauses as missed vertical blanks
  (resynced after each pause).

- ✅ **The Editor checks msh (2026-12-12).** Queued item 4, stage A.
  The Editor's tabs hold the only copy of an unsaved edit, so nothing
  is parsed there: a new lazy unit, `mshcheck`, is lent a copy of the
  text over the `check` give (a buffer the Editor attaches, the
  clipboard's model) and answers each problem's bytes and message.
  `mshl.check` reports every refusal by position and begins again at
  the next line that starts in code with no bracket open, so one
  broken statement is one problem; the lexer's own refusals (`$a*2`,
  `${` with no `}`) come too. The Editor checks after a 400 ms pause
  in typing, underlines the bytes (solid for an error, dashed for a
  warning), marks the gutter (a dot, a ring), says the caret line's
  problem in the status line and goes to the next and previous with
  F8 and Shift F8; marks move with the change log until the next
  check. Two new theme tokens (`diag_err`, `diag_warn`), each 3:1 on
  the ground and the gutter in every theme. Bugs found: the parser had
  no bound on nesting (a line of `(` overflowed the stack of whatever
  parsed it, the shell included: now refused past 64, and a level's
  stack cost cut from 3 KB to 2 KB in ReleaseSafe); a `}` that closed
  nothing ended a program there, and everything after it was never
  read; a multi-line list's lines were coloured as commands; the
  runner's `typeText` refused `#` with no word. The `editor` drill
  types, sees, fixes and clears problems, goes to them with F8, and
  has the drill's checker fault on purpose (a store to an unmapped
  page) with an unsaved line in the buffer: the Editor says checking
  stopped, takes more typing and saves every byte. DESIGN, "The Editor
  checks msh".

- ✅ **The time before anyone signs in, and the console's
  (2026-12-11; drilled, not yet seen on the board).** On the Pi, set to
  America/Chicago, the sign-in screen and the serial console's log
  times were UTC. The form asked for `fmt-time "en-US"` and no zone, so
  it showed what the machine's one locale service held: UTC at boot and
  after every sign-out. It now reads the system's `timezone` and
  `locale` defaults through a read-only `conf` give and puts them in
  force before it is drawn, logging the zone and a known instant as the
  bar does; with no zone the clock says `UTC`. The bar takes the
  system's default locale too for a user who has none. The kernel still
  stamps UTC and knows no zone; the serial console's driver converts,
  told the system's zone by the serial shell (`ConsReq.zone`: the zone's
  data from tz.db). Times go out marked `Z` until then, unmarked after a
  `[log times are America/Chicago (UTC-06:00, CST) from here]` line,
  said again at each change of offset; the kernel says its times are
  UTC when it takes the console back. Stored records stay UTC. Drills:
  `guishell` (the form's zone and locale), `serial` (the `Z`, the
  shell's word, the switch line). Open: the console takes a new system
  zone at the next boot; a console the kernel prints (the virtio drills)
  stays UTC and unmarked; file dates in a listing are UTC (DESIGN: The
  time before anyone signs in, and the console's).
- ✅ **The keep question in the system's look (2026-12-11; drilled,
  not yet seen on the board).** The owner saw "Keep this display?" as
  a scaled-up bitmap that followed nothing else on the screen. It stays
  the compositor's own question; gpusvc now holds the font service by
  an optional `font` give (`screen`, `compositor-flip`), and a font
  worker thread lays the question's every string out when it is asked
  (the theme too), the asking waiting at most 250 ms. The runs are
  recorded over fontsvc's append-only atlas (`ui.typeface.Recorded`) and
  painted with a new toolkit painter (`ui.paint.question`: the dialog's
  sheet, title, a muted countdown, the answering keys as keys), so a
  font service that dies mid-question cannot reach it. Without the give
  or an answer in time: the built-in box, said in the log with the
  reason. Drills `flipfake` (styled, pixels checked against the dark
  theme) and the new `flipbare` (no font service: the built-in box).
  DESIGN, "The keep question in the system's look".

- ✅ **Display stage 2: the HVS driver, page flips, a one-boot trial
  (2026-12-11; built and drilled, NOT YET RUN ON THE BOARD).** `hvsdrv`
  (units `hvs`, `hvs565`) adopts the pipeline the firmware leaves
  running, exactly as the forced probe found it, gives the screen two
  `dma_shm` buffers and flips between them by one `lptrs` write a frame;
  gpusvc presents through it (damage owed to both buffers, 5-6-5 then 32
  bits) and asks "Keep this display?" through the new path. Recovery:
  `try=NAME` for one boot only and `trial: NAME` units started only once
  the standing line is back on the disk; a trying marker in
  state/display that only Keep removes; a live revert on any doubt, on
  the same boot. A design flaw found writing the units: the marker's
  volume asks its passphrase on the screen, so the driver reaches the
  screen as a new late give. Found on the way: `unit-up`, `unit-rows`
  and `svc` never saw init's units past the 128th. Drills `flipfake`
  and `trial`. DESIGN, "The Pi's display controller, stage 2". The
  user's trial: at the serial shell `boot-flags-next "try=hvs"`, then
  `power restart`.

- ✅ **A second fix round from the Pi (2026-12-11).** Three things
  in the Pi's boot log at 390b197 (DESIGN, "A second fix round from
  the Pi"). An empty SD slot still raised two critical notices: the
  Pi 5's controller reports a card whether or not one is there, so
  "the line says empty" never held; an empty slot is now a start-up in
  which nothing answers CMD8, ACMD41 or CMD1 (`shared.sdident`,
  host-tested), whatever the line says. Found on the way, in QEMU with
  no card: init missed the no-medium exit of a unit that died while
  its supervision loop was starting another (`part-check` started `sd`
  and `sd-parts` from inside it), and reported both as failures; it now
  looks for that exit at every death and in what a dead unit served
  from, dying or dead. RP1 was made a bus master while both USB
  controllers still ran with the bootloader's rings: each USB driver
  now halts and resets its controller and reports it quiet
  (`BusReq.quiet`) before asking for mastering, and the link's driver
  turns mastering on only when both have (`shared.busgate`,
  host-tested; 2 s at most, then a warning), the USB driver answering
  its first caller before it asks so that init can start the second.
  `hvsprobe`'s clock-off advice was one line past the log's 256 bytes;
  now three. Open: the card-detect pin, and the gate's coverage (Open,
  "From the Pi's boot at 390b197").

- ✅ **The Editor colours msh (2026-12-11).** Queued item 3. A
  document named `*.msh` is drawn in syntax colours from the
  interpreter's own lexer: `mshl.LineTokens` walks one line from the
  state it starts in (in code, or inside a string a line above
  opened) and names each span (comment, string, `${ }`, number,
  keyword, variable, operator, punctuation, command, record key);
  `lib/syntax.zig` keeps each line's start state from the buffer's
  change log (`takeChanges`, first read here), walking down from an
  edit only as far as the screen asks and stopping as soon as a start
  state comes out as it was. Seven theme tokens (`syn_*`), each AA on
  the ground (AAA at high contrast), host-tested. Paint only, in the
  Editor's own domain: no key, service or capability. Measured: a
  keystroke in a 5,000-line file re-lexes its own line (49 bytes),
  one that opens a string the lines down to the view's bottom (1.4
  KB). The `editor` drill checks a `.txt` draws in one ink and the
  reopened `.msh` in several. DESIGN, "The Editor colours msh".

- ✅ **The Calculator keeps the keyboard and goes on from `ans`
  (2026-12-11).** Queued item 1. Five general field keys in the GUI
  runtime: `focus: true` (the field holds the keyboard: on open, after
  every event, on coming to the front; a clicked button fires without
  taking it), `live: true` (every edit fires the field's id),
  `cancel:` (Escape's id), `caret:`/`select:` (where a renewed field's
  caret goes), and every button event's `carets` (each field's text
  cut at its caret). `calc` takes `ans` (an exact number) and answers
  each result's exact `value`; `lib/calc.zig` reads `ans` (refused as
  `no_answer` with none) and `deg`. The Calculator: a key writes at the
  caret and leaves it there; after `=` an operator, pressed or typed,
  becomes `ans` and the operator, a digit starts afresh; a failure
  keeps `ans`; a history row brings its answer back as `ans`. Found:
  the runner's `typeText` refused `*` silently. DESIGN, "A field that
  keeps the keyboard, and the Calculator's `ans`".

- ✅ **Files: New Folder, Rename, Delete (2026-12-11).** Queued item
  2. A toolbar (Up, New Folder, Rename, Delete, Refresh), sheets that
  ask for a name or confirm a delete (a folder's contents counted at
  every depth, `Delete N items`), refusals with the filesystem's own
  word (`bad_path`) or the script's (a taken name: `mkdir` says `ok`
  to an existing folder and `mv` replaces), Shift Cmd N / F2 / Delete
  / Backspace / Alt Up (new seat codes `new_folder`, `rename_item`;
  new File menu items in the `files` profile), rows from `ls` sorted
  by a header click, a Modified column (how long ago), `lines:` for
  lists. All within the `view` Files already held; a recursive delete
  is the script's, over `rm`. Found: `ls`'s listing read twice in a def
  inside a window's view failed with "unknown variable $es" until made
  a list first (`eager`; the interpreter's side of it not chased);
  `sort-by` refuses an empty list; `echo` from inside a window
  is not seen until it closes (`note` is). The rest: Open, "Files,
  after the basics". DESIGN, "Files: New Folder, Rename, Delete".

- ✅ **A fix round from the Pi: one view, one holder (2026-12-11).**
  Eight faults the user saw on the Pi at caf245d (DESIGN, "A fix round
  from the Pi"). The update check's garbage: every GUI app given the
  session's network held one netsvc view, whose one buffer the last to
  attach owned, so one app's sends went out with another's bytes (the
  Browser's TLS to the update server) since 2026-09-18; every holder
  now gets a view of its own (netsvc's copy-derive, `boot.netDerive`,
  per session and per unit), and the settings and store views likewise,
  which was also why the session showed UTC under a system default of
  America/Chicago. The compositor: arrow pieces left by a raise inside
  a pointer batch, and half-drawn windows read by a raise or an arrow
  and never recommitted (the gfx drill's one-in-four STALE); the plain
  copy out host-tested over 16 and 32 bits. An empty SD slot is "no
  medium", not two critical notices a boot. Notices posted before the
  clock is set are stamped by uptime and given their wall time when it
  is. Settings' notification list grows. `hvsprobe` reads past the
  firmware's clock report when asked (`{ force: true }`). The second
  USB controller's refused DMA is characterised and logged for the next
  boot. Drills: the browser drill's two network checkers, the guishell
  drill's system zone, the gfx drill's presses in bursts, `boxed`'s
  copy-derive.

- ✅ **The drawing path, measured and made cheaper (2026-12-11).** Part
  1 of the display work. `debug=gfx` makes the compositor and every
  window tally each burst (frames, whole-screen recomposes, pixels
  composed, blitted, shipped, commits, time) and the compositor verify
  after each burst, by recomposing everything into a scratch, that no
  pixel was left stale; the new `gfx` row asserts bounds workload by
  workload. Fixed what the numbers named: focus changes and restacks
  recomposed the whole screen (now the raised footprint; the secure
  strip and the top layer follow `syncTrust`), a new surface made the
  next commit a whole screen, layers were painted under opaque windows
  (cells now start at the topmost opaque surface), windows recommitted
  unchanged pixels (tile hashes, `ui.damage`), the pointer recomposed
  its old and new places' bounding box per frame (now per batch, apart
  when far), and the Pi's scanout copy was a volatile store a pixel
  (`memcpy`). Alt-Tab 5.2M px to 1.8M, the Editor's eleven keys 8.4M
  to 0.11M, the idle desktop 430k px in 3 s to 10k. Found on the way:
  a session's units never saw the boot's `debug=` names (the user
  manager now hands them on); a created surface was composed before its
  first commit (a black flash; the self-check's first catch), now shown
  only from it. Open ("The drawing path, after part 1");
  DESIGN, "The drawing path, measured and made cheaper".

- ✅ **The Terminal draws what changed, the prompt has its word keys,
  windows come forward (2026-12-10).** From the Pi's desktop. The
  Terminal repainted every cell and committed the whole window for each
  write, and its writers wrote in pieces (a search keystroke was 31
  frames and 48 MB of damage; a 40-row table 86; `mshrun` and `ls` one
  message a byte): now writes are batched at the writer, the terminal
  paints and commits only changed rows, and frames are paced at 16 ms
  (the search keystroke is one frame, one row). The prompt gained
  Ctrl-W, Alt-Backspace, Alt-D, Ctrl-Y, word movement, Ctrl-D and
  Ctrl-P/N, and Ctrl-U cuts to the start. A script's path typed as a
  command runs it as a program, with `$args`; long paths and arguments
  travel whole (`arg_text`), never cut at 24 bytes. The Terminal's
  shell was given no system store (`run` found nothing); mshlint now
  refuses such a unit. Alt-Tab raises the window it switches to; the
  dock's pill did not raise the Terminal because the Terminal never
  named its window. Software Update's status region is sized in lines
(`lines:`), so it fits at every scale and state. Open ("The Terminal, the prompt and window
  switching"); DESIGN, "The Terminal's drawing, the prompt's keys,
  scripts by path".

- ✅ **Notices, round 6: notices set for later, the Clock, update checks
  (2026-12-11).** The notice service keeps a plan of notices set for a
  time of day or after a wait, from any poster that may then exit, in
  the home across sign-out, late ones marked; the service's own Snooze
  and Dismiss; alarms through do not disturb for a unit whose file says
  `alarms: true`; the Clock app (clock, timer, alarms); a daily update
  check an administrator may turn on, in a session unit holding only
  what Software Update already held; five commands and the
  `noticetime` row. Found on the way: a notice set just before the
  session ended was lost (the plan was written on the next tick; now
  before the answer); the x86_64 `nodevm` row's 512 MB no longer held
  the guest's 128 MB of contiguous frames once the archive grew (768 MB
  now, and the monitor names the error). Calendar reminders not built
  (no events). Open
  ("Notices, round 6 of 6"); DESIGN, "Notices set for later, the Clock,
  and update checks".

- ✅ **Notices, round 5: notices across the fabric (2026-12-11).** A
  link service per machine that follows the nodes its administrator
  chose and exports what it said, a relay per node on which the hub
  stamps the node, a door that hands each follower its own end, the
  cursor kept by the hub beside the rows, four commands and the
  `noticefab` row; a user's own sessions on other nodes designed and not
  built (one session per user in the fabric). Open ("Notices, round 5
  of 6"); DESIGN, "Notices across the fabric".

- ✅ **Notices, round 4: the machine's hub and its sources (2026-12-11).**
  A hub per machine with audiences and a per-start nonce, sessions that
  subscribe and pull through the session manager, the network, init's
  unit failures, heat and the home as sources, init's `reintroduce` by a
  per-unit badge, three commands and the `noticehub` row. Open
  ("Notices, round 4 of 6"); DESIGN, "Notices: the machine's hub, and
  its sources".

- ✅ **Notices, round 3: do not disturb, muting, and the Terminal's long
  command (2026-12-10).** Preferences owned by the notice service and a
  banner stamp the bar obeys; a narrower `noticeprefs` end for Settings'
  new Notifications tab; the Terminal's shell asks its console whether
  the window is focused and posts when an unwatched command took long.
  Open ("Notices, round 3 of 6"); DESIGN, "Notices: do not disturb,
  muting, and the Terminal's long command".

- ✅ **Notices, round 2: the bell, banners, the list and a top layer
  (2026-12-10).** The top bar is the notice service's display client;
  the compositor has a top layer only its control endpoint grants, never
  focused, hidden while the login form is up. Open ("Notices, round 2 of
  6"); DESIGN, "Notices on the screen".

- ✅ **Notices, round 1: the service, and who is posting (2026-12-10).**
  A notice service per graphical session, the `notices` and
  `noticectl` capabilities, nine commands, a history in the home, and
  `named: true`: init introduces a service's clients by their unit
  names and hands out its channel to nobody else. The story and what is
  left are in Open ("Notices, round 1 of 6"); DESIGN, "Notices".

- ✅ **medit's editing core, brought up to date (2026-12-01).** The
  Editor had medit's buffer as of September and a history of whole-document
  snapshots around it. Now: medit's current buffer (a terminator per line —
  LF, CRLF and bare CR all end one and a mixed file saves byte for byte;
  edits as line splices), an undo history of those splices (a step costs
  its text, not the document; it restores the selection; "modified" is a
  depth, so undoing to the save point clears it), and medit's commands:
  auto-pairs, move/duplicate/delete line, indent/dedent, comment toggle by
  the document's name, smart Home, triple-click and drag by word or line,
  smart-case search with a match count, and find-and-replace. New seat
  chords and Edit-menu items carry them; the editor drill checks the saved
  bytes. Found: a refused allocation in upstream's multi-line delete left
  the first line truncated (every splice now allocates before it moves a
  byte), and `takeChanges` returned a slice it had just cleared, which a
  safe build poisons. DESIGN, "medit's editing core".

- ✅ **A scheduler deadlock, and two drills that guessed
  (2026-11-30).** Five full aarch64 gates in a row each failed one GUI
  or cluster drill, a different one nearly every time, and it was
  being called flakiness. `guishellro`, soaked alone, failed about one
  run in five even on that morning's tree, with four different
  messages. Three things were behind one name. **The kernel bug:** one
  failing log ended with the watchdog — three of four cores had
  stopped ticking — and the register dump put two of them in
  `scheduleLocked` at `waitSwitched(next)` and the third spinning for
  a run-queue lock. A thread that blocks is marked `switching` until
  its core has saved it; a core that picks it up meanwhile waited for
  that flag, without bound, holding its run-queue lock with interrupts
  masked. Two threads on two cores that block at once and are each
  woken onto the other's queue — a call and its reply crossing — leave
  each core waiting for a flag only the other can clear by finishing
  its own switch, and every other core queues behind the two locks.
  Now the wait is a short spin; past it the thread goes back to the
  head of the queue, the core runs something whose context is
  certainly at rest (what it was running, or idle), and kicks itself
  to reschedule. It strikes whatever is running, which is why it wore
  so many messages. **A drill race:** with that fixed the same drill
  still failed one run in four, with no stall: after an appearance
  change it slept 700 ms and photographed the dock, which repaints on
  its own once-a-second tick. The dock now logs `dock: appearance
  applied` after its commit and the drill waits for it. **Another:**
  `display` on x86_64 took one screendump a fixed pause after a mode
  change and sometimes got the emulator's old surface ("maximized
  screenshot width"); it now retakes until the picture is the new
  width. After: `guishellro` 14 of 14 alone, `display` 8 of 8, and
  full aarch64 gates green three times running. The lesson is in
  HACKING: a drill that fails intermittently is read to the end of its
  kernel log before it is called a flake, and the same message twice
  is not the same cause twice.

- ✅ **RP1 reached: the start of the Pi's PCIe driver (2026-11-30).**
  Everything on the Raspberry Pi 5 that is not the SoC — Ethernet, USB
  — is inside RP1, behind a PCIe link moss had no driver for. The
  bootloader brings that link up and loads RP1's firmware, and
  `pciex4_reset=0` in config.txt keeps it from resetting the link
  before the kernel starts (its log stops printing "PCI2 reset"). Three
  boots found out what that leaves. A probe reading the Ethernet
  controller at the devicetree's address got 0xdeaddead four times —
  not data: the host controller's "read failed" value (Linux's driver
  overwrites it with all ones, which is how it was identified). A
  second probe read the host controller itself: link up, but the
  bootloader's outbound window sends CPU 0x1c_0000_0000 to PCI
  0x8000_0000 where the tree has CPU 0x1f_0000_0000 to PCI 0, and the
  root port's bus numbers are zero, so RP1's configuration space
  answered all ones. The tree describes what Linux programs, not what
  firmware leaves. `user/pciebrcm.zig` makes the hardware match the
  tree: the window, the root port's bus and forwarded memory, RP1's
  BARs (BAR1, the peripherals, at PCI 0), memory decoding on, failed
  reads as all ones. RP1 is deliberately not made a bus master: it
  can be read and written and cannot touch memory, until a driver that
  needs DMA turns that on with something confining it. (The bit was
  later seen not to stop RP1's own masters, 2026-12-11: the
  bootloader's running USB controller reached the IOMMU with it clear.
  The IOMMU is what confines RP1.) Third boot:
  RP1's clock block reads, the Ethernet clocks are already enabled
  (`clk_eth ctrl` 0x10000800), and the controller's module ID is
  0x00070109 — a Cadence GEM. `dtsvc` gained the three devices (the
  controller by its path: the Pi has three with one compatible); a
  driver behind a bus asks the bus driver `BusReq.ready` before it
  touches anything, which is the whole of start ordering; `rp1probe`
  stayed as the diagnostic until the driver took the controller
  (retired 2026-12-01). None of this exists
  under QEMU, so none of it is in the gate: it was proven on the
  board, by hand.

- ✅ **dtsvc: the devicetree read by a program (2026-11-30).** The
  first platform devices (the console UART, the RNG200) were
  registered by the kernel itself, because it already parsed the tree
  — discovery in the kernel, where PCI's had always been a program's
  (`pcisvc`), and a list that would have grown with every Raspberry Pi
  driver. Now the kernel reads from the tree only what it needs to run
  at all (memory, cores, the interrupt controller, the IOMMU, the PCI
  host) and `user/dtsvc.zig` reads the rest: root hands it the
  `platform` capability, it maps the firmware's blob read-only
  (`devicetree_map`), finds the nodes it knows a driver for — the
  console by /chosen's `stdout-path` through /aliases, checked to be a
  PL011; others by compatible, from a table — and registers each
  (`platform_register`), then serves the capabilities to root as
  pcisvc does. A new board device is a table row and a driver; no
  kernel change. The kernel takes neither the tree nor the program on
  trust: a range that is RAM, the interrupt controller, the ITS, the
  SMMU or the PCI windows is refused, as is a part-page range and an
  interrupt that is not a free shared line (the serial drill asserts
  the refusals), and `console_claim` accepts only the device at the
  kernel's own console address. The parser moved to `lib/dt.zig`, one
  copy, reached as `shared.dt` by the kernel and dtsvc; it gained
  lookup by path, `stdout-path` resolution and a node's compatible
  list. x86_64 has no tree and gets no such enumerator until an ACPI
  one is written (`acpisvc`). Checked against the Pi's real blob:
  `stdout-path` resolves to `/soc@107c000000/serial@7d001000`, a PL011
  on interrupt 153; the RNG200 at 0x10_7d20_8000.
  Confirmed on the board the same day (kernel8.img 42421056 bytes,
  matched to the bootloader's read): dtsvc registers both devices
  after root starts, the banner and every log line around the prompt
  are whole, and the line that had never been read intact says the
  RNG200 "was already running (the bootloader's); taken as found".
  Cosmetic and owed: a log line that arrives while msh sits at its
  prompt leaves the cursor on an empty line (the shell does not know to
  redraw the prompt), and the `interactive` boot still says "interact
  in the QEMU window".

- ✅ **One writer for the console: the driver owns the UART
  (2026-11-30).** On the Pi the kernel printed its log on the UART,
  polled, while `uart` (userspace) transmitted msh's output on the same
  one; each tested "the FIFO has room" and wrote, so bytes interleaved
  and were lost — the boot banner, and every log line printed while the
  shell was drawing (the RNG200's first report among them). The first
  fix written was a `console_write` syscall: the driver handing its
  bytes to the kernel to send under the log's lock. It worked and was
  the wrong way round — the kernel in a terminal's data path — and was
  dropped before it landed, at the user's prompting; invariant 11 and
  CLAUDE.md's "The design is the point" exist because of it. What
  landed: `console_claim(uart device)` gives the device to its driver
  outright. From then the kernel does not touch the UART; a log line
  is only appended to the ring, the timekeeper's tick pokes the
  device's interrupt notification when the ring has grown (never from
  `print`, which may be called under anything), and the driver reads
  the ring (`console_read`, whose `from` acknowledges what came before)
  and transmits each line on a line of its own between whatever the
  shell writes. The kernel takes the console back when the driver's
  domain is destroyed and in a panic or hang dump, first reprinting
  whatever was never acknowledged: a line may show twice across a
  handover, never not at all. A side effect worth having: with a
  driver in place a log line no longer costs the caller a polled
  transmit with interrupts masked (9 ms a line at 115200 baud).

- ✅ **Entropy on the Raspberry Pi 5: the RNG200 (2026-11-30).** The
  SoC's hardware generator (`brcm,bcm2711-rng200` at 0x10_7d20_8000,
  from the devicetree by its compatible) is the second platform
  device, and `user/rng200.zig` is to it what rngd is to virtio-rng:
  64 bytes to key the kernel pool at boot, a reseed every 30 s, through
  the `entropy` capability. The register sequence is Linux's
  iproc-rng200's, read from its source for the layout. The part is not
  taken on trust: every byte drawn passes the two continuous health
  tests of NIST SP 800-90B 4.4 (repetition count, adaptive proportion;
  `lib/rnghealth.zig`, host-tested — a stuck source fails on its sixth
  byte, a quarter-biased one inside a window, and a counter passes,
  which is the test saying what these cannot show), set for a claimed
  4 bits per byte at alpha 2^-20, with 1024 bytes through them before
  the first seed; a generator that fails, stalls or stays failed seeds
  nothing, and getrandom keeps refusing. QEMU has no such part, so the
  register code was proven on the board: the pool is seeded 0.96 s
  into boot, and `start rng200-dump` (256 KB of raw output as hex log
  lines, read off the serial port; `tools/rngstat.py`) gave, on two
  separate power-ons: ones fraction 0.50005 / 0.49980, no bit position
  off by more than 1.8 sigma, byte chi-square 287.5 / 240.1 on 255
  degrees of freedom, min-entropy estimates 7.76 / 7.79 bits per byte,
  lag correlations within 2 sigma, incompressible, no repeated 32- or
  64-bit value; and between the two boots no shared prefix, no shared
  8-byte sequence, half the bits different. The first hardware test
  the user ran — `rand` twice, different answers — would have passed
  with a counter for a generator; that is what prompted the dump.

- ✅ **A shell on a serial line: platform devices, `uart`, `ramblk`
  (2026-11-30).** Every device so far was virtio on a PCI bus, found
  by `pcisvc`; a board's own UART is neither. The kernel now registers
  the devices the platform describes directly — today the console
  PL011, with the interrupt the devicetree gives the node at the
  board's console address (`dt.deviceAt`) — in the same device table,
  ahead of any enumerator, and root collects them through a new
  `platform` capability and `platform_device` syscall beside the PCI
  windows (root's slots moved: platform 3, ECAM 4, MMIO 5). Such a
  device is a page of registers and an interrupt line: no
  configuration space, no requester id, never bound to the IOMMU.
  `user/uart.zig` is a PL011 driver speaking the virtio console's
  ConsReq, so msh does not know the difference; the kernel keeps
  printing its log on the same UART, polled, and never receives.
  `user/ramblk.zig` is a 32 MB disk in memory speaking the block
  protocol on both transports, so mossfs, the program store and
  everything above run unchanged on a machine with no storage driver
  (and it is where an installer's own system will live). A give in a
  unit file can now be limited to boot profiles (`profiles:` /
  `except:`): the one `fs` unit takes `ramblk` as its disk under
  `serial` and `blk` everywhere else, explicitly — not a fallback, so a
  failed disk driver can never quietly become a disk that forgets.
  Profile `serial`: `uart`, `ramblk`, `fs`, msh. Drill `serial`
  (aarch64, on GICv3 and GICv2): the runner types on QEMU's serial
  port and msh answers; a file written to the memory disk reads back;
  the usual leak bar holds.

- ✅ **All of a machine's RAM (2026-11-30).** The frame allocator's
  bitmap was a compile-time array covering physical addresses below
  4 GB; the Pi 5's first boot showed 4 of its 8 GB. The bitmap is now
  sized at boot for the highest RAM address firmware reports (32 KB
  per GB) and placed in that RAM, at the highest fit under 4 GB clear
  of everything reserved. Until the kernel's own page tables are live
  nothing above 4 GB is handed out — the frames those tables are built
  from must be reachable through the boot-time mapping — and after
  that the memory above 4 GB goes first, leaving the low memory that a
  32-bit-DMA device could need for last. Seven `+6g` rows (both ports)
  boot drills with RAM past 4 GB so that path is executed. They found
  a bug at once, on x86_64 and not in the allocator: with more RAM the
  PCI window starts at 0x80000000, exactly where UEFI had put the
  display adapter's 16 MB BAR, and `pcisvc` placed the virtio BARs
  from the window's base without looking — on top of it. It now
  collects every firmware placement it is keeping across the bus
  first and places around them. Not yet re-run on the Pi.

- ✅ **First boot on real hardware: the kernel on a Raspberry Pi 5
  (2026-11-30).** From the SD card, the bootloader's log and the
  kernel's on the Debug Probe: entered at EL2 and made itself the VHE
  host, the first page table and the MMU, the devicetree as the
  bootloader fills it (8 GB in three ranges, of which the frame
  allocator's 4 GB limit takes 4), the GIC-400 at 0x10_7fff_9000 with
  320 lines, the 54 MHz generic timer, and all four cores through PSCI
  CPU_ON by their Aff1 affinities — to "boot complete; core 0 idling",
  second attempt. The first attempt printed noise: the console set
  115200 from the 9.216 MHz the devicetree's `clk_uart` states, and
  the UART actually runs on 44.2368 MHz (divisor 24.0, read back on
  the board). The console now leaves a UART that firmware has enabled
  exactly as it finds it and only programs one it finds disabled; the
  boot log prints the divisor. Also learned from the bootloader's log:
  it honours `BOOT_UART=1` on the debug connector, loads TF-A BL31
  v2.6 itself (PSCI 1.1 over SMC), and puts the tree near 0x2efec400.
  And from the Raspberry Pi OS on the NVMe: Linux does drive the
  `bcm2712-iommu` instances, the PCIe2/RP1 one included — so the
  "trusted DMA" question stays open, not settled against. The default
  kernel starts no userspace, here as on QEMU; that is step 4.

- ✅ **The board choice: a Raspberry Pi 5 kernel that builds
  (2026-11-30).** What must be known before there is a devicetree to
  ask is two things — where RAM starts, so where the image runs, and
  the console's UART — and `-Dboard=virt|rpi5` fixes exactly those:
  build.zig writes BOARD_* symbols ahead of the one aarch64 linker
  script, `board.zig` and the boot assembly read them. The first page
  table maps the first 4 GB as RAM and the board's console gigabyte as
  a device (entry 0 on virt, 65 on the Pi, whose devices sit above
  64 GB), and now invalidates the TLB and instruction cache before the
  MMU goes on. The PL011 sets 115200 8N1 from the board's clock on
  first use (QEMU's ignores the divisors; a real one does not). From
  the tree: cores by their MPIDR affinity (the Pi numbers them in Aff1;
  the port had read Aff0 as the index), memory under the root's own
  cell counts and skipping entries firmware left empty, and what
  firmware keeps — the reservation block and fixed `/reserved-memory`
  children (the Pi's TF-A at 0..0x80000). Physical page 0 is never
  handed out. A GICv2 core's SGI/SPI target is read back from the
  controller, not assumed to be its index. The parser was run against
  the Pi's real blob (raspberrypi/firmware at a pinned commit,
  `tools/fetch-rpi5-dtb.sh`): GIC-400 at 0x10_7fff_9000, uart10 at
  0x10_7d00_1000, four cores at 0x000..0x300 — and its
  `/reserved-memory` carries two zero-sized placeholders, which the
  first version reserved as real regions. `zig build -Dboard=rpi5
  rpi5-boot` assembles `zig-out/rpi5-boot/`: `kernel8.img`, the blob,
  `config.txt` (`os_check=0`, without which the bootloader refuses a
  kernel it does not recognise) and `cmdline.txt`. The drills, the
  guest kernel and every `run` step stay `virt`; all of this is
  gate-proven on virt and unproven on the board.

- ✅ **GICv2 beside GICv3, from the devicetree (2026-11-30).** The first
  Raspberry Pi 5 prerequisite, and the one QEMU can test. `gic.zig` is
  one driver that adopts whichever controller the tree names; the two
  share the distributor's enable/pending/config layout and differ in
  core bring-up, SPI routing (ITARGETSR bytes for IROUTER), the SGI
  (GICD_SGIR for ICC_SGI1R) and take/retire (GICC_IAR/EOIR, with the
  whole IAR kept per core because an SGI's end-of-interrupt must carry
  its source core). Addresses come from the tree through a new
  `dt.regsOf`, which translates `reg` up through every enclosing bus's
  `ranges` under each bus's own cell counts — the Pi's controller sits
  under a one-cell `soc` bus that lifts it above 64 GB — and matches
  compatible entries whole (the old substring match would take
  `arm,gic-v3` for its own ITS child). Six `+gicv2` rows join the
  aarch64 gate (`sched`, `ipc`, `blk`, `fs`, `net`, `gui` on
  `gic-version=2`): no ITS there, so devices run on INTx, and no ICH
  registers, so `vm.isHost()` is false. Three things the fixed
  addresses had been hiding: the SMMU configures its interrupt lines
  before the distributor's init, so the controller is adopted (bases,
  mappings) ahead of the IOMMU; the boot path wrote ICC_SRE_EL2
  unconditionally, undefined on a core without the system-register
  interface, now behind ID_AA64PFR0_EL1.GIC; and the VMM's devicetree
  for a moss guest named no interrupt controller at all — the guest
  had been finding its emulated GIC by the same constants.

- ✅ **TCG editing and hosted runtime coverage (2026-10-20).** Raw QEMU
  traces caught the 32-entry virtio-input queue overflowing around select-all;
  buffered semantic traces showed the missing command, with either a duplicate
  paste or a literal `v` in the final field. The gallery now opts into numbered
  render acknowledgements and the driver waits after each key/chord, retaining
  the exact clipboard/password/undo/redo/dialog assertions and failing wrong
  final states immediately. Input/overflow traces are archived with the logs.
  This exposed a second AMD64 TCG cost: firmware-console scrolling repainted a
  whole screen per log line with interrupts masked, about 0.9 s per line. It
  now paints only changed character cells. A native regression compares every
  pixel with a moved rendered image, including a one-row console, padded pitch
  and repeated blank scrolls. Queue sizes, quotas and watchdogs are unchanged.
  The workflow adds hosted dual-port TCG smoke on Ubuntu 26.04/QEMU 10.2 with
  distro OVMF and checksum-verified Limine 12.9.3, alongside native Debug and
  ReleaseSafe. Build and runner share exact drill selection, so smoke compiles
  only its selected kernels rather than two complete sets; base names retain
  their ReleaseSafe rows and explicit `+rs` names remain exclusive. Smoke includes the compositor and interactive gallery. Full KVM
  CI remains Open pending dedicated hardware; no local runner is installed.
  Final gates: **83/83 AMD64 KVM, 83/83 ARM64 TCG**, all six ReleaseSafe
  rows. Native Debug/ReleaseSafe pass 347 tests (three optional skips), shell
  tooling 20, helper integration five. The repaired AMD64 TCG gallery passes
  three two-worker repetitions alongside ReleaseSafe storage, about 10 s each,
  with no QEMU queue overflow. Expanded TCG smoke passes 11/11 per port. Evidence: `20261020T140520.962134Z-full/`
  (including `amd64-final/`) and `tcg-edit-fixed-soak3/` under
  `zig-out/validation/`.

- ✅ **Framework recovery after the ARM-only stretch (2026-10-20).**
  Revalidation started at `cf5e28b`: Ryzen 9 7940HS, Linux 7.2.6, Zig
  0.16.0, QEMU 10.2.3, Limine 12.9.3, KVM with nested AMD-V. Commit
  `bffb67f` restored fresh FP control masks, corrected image budgets and
  selected the virtio GPU for screenshots; native x86 assembly needed a
  literal constrained RAX base. Gates then reached 80/83 AMD64 and 82/83
  ARM64. All residuals reproduced with one worker; the failing baseline
  evidence remains under `zig-out/validation/`.
  The follow-up ports demand-zero BSS to x86 while retaining full admission
  charges, touch-time failure rollback and eager population before DMA.
  The domain drill checks the accounting and teardown on both ports.
  Resident chrome now transfers its strut before destroying the old surface,
  so Settings retains its position across scale round trips. Packet captures
  traced the fabric timeout to TCP counting packets refused by a full TX
  ring as sent: refused data now stays queued and retries on completions,
  with FIN after the queued tail. The net drill compares a 32 KB wire and
  loopback transfer. Remote page destruction waits through the pump's IPC,
  record replay and goodbye; host deinit stops the pump before releasing
  its resources.
  The complete ARM64 sweep also exposed the session wait helper replying
  before freeing its worker slot, briefly refusing the next user's wait.
  It now snapshots the token and releases the slot before publishing the
  reply; the existing two-session drill covers the handoff in both modes.
  No timeout, pixel assertion, quota check or watchdog was relaxed.
  `tools/validate.py` runs native Debug/ReleaseSafe, dual-port TCG smoke,
  or full AMD64 KVM then ARM64 TCG, retaining fresh per-port evidence,
  versions, revision/dirty state, firmware hashes and actual acceleration.
  GitHub Actions defines hosted native tests per change and an opt-in
  runtime runner on main and weekly; provisioning remains Open above.
  Final gates: **83/83 AMD64 KVM and 83/83 ARM64 TCG**, all ReleaseSafe
  rows included, four jobs. Browser/chrome/relay pass three isolated runs
  per port; users pass three per mode on AMD64 and five on ARM64. Native
  Debug/ReleaseSafe each pass 345 tests with three optional skips, shell
  tooling 20, helper integration five, and compositor TCG smoke 10/10 on
  both ports. The subsequent entry above closes the interactive AMD64 TCG
  editing residual while retaining its complete-gate assertions.
  See DESIGN's Framework sections and tools/README for the contracts and
  activation steps.

- ✅ **The GUI foundations list, worked through (2026-10-08).** Four
  commits after the switches/grids/sheets one: one button painter (the
  dock's pills included); widget identity and lifetime by render with
  every table limit named in the log; the visual system carried to the
  edges (popup rows as toolkit painters, the compositor's ground a
  palette token the bar declares, live palette refresh on the
  appearance tick in every resident loop and open window, a
  high-contrast pass over the whole desktop in a drill); and menus
  beyond the built-in profiles (the `custom` profile over application
  keys, labels published to and read back from the compositor, one
  level of submenus, scrolling popups). Bugs found on the way, all in
  drills or chrome: two stale waits in the guishell drill (an earlier
  step's log line satisfying a later wait), a surface id reused by a
  reopened window skipping its menu publish, a never-focused submenu
  being told "not focused" and taken for a click elsewhere, and pills
  vanishing at high contrast.

- ✅ **Switches, grids and sheets (2026-10-08).** The GUI foundations
  resumed after the browser arc: `toggle` and `checkbox` widgets whose
  state the app owns (click, Enter or Space fires the id), painted by the
  toolkit and pixel-tested; a `grid` container with equal or weighted
  column tracks and `align: "center" | "end"` on any child of a grid, a
  row's flex track or a column; and dialogs as data — `dialog: {…}` on
  the view's root paints a modal sheet on a scrim, confines focus and
  clicks to it, fires `cancel` on Escape and hands the focus back on
  close. Settings' three appearance buttons became switches; the gallery
  and its drill cover the rest. Bug found by the screenshot: the dialog's
  widgets were painted under the body's indices and never showed focus.

- **Global menu bar and Moss mark (2026-09-12).** Focused applications now
  publish shared File/Edit/Go/Window profiles with enabled commands; Editor,
  Terminal, Files, and the document picker use their existing action handlers.
  The resident bar renders keyboard-navigable popups, shortcut hints, and
  disabled states. F10/Control-F2 enters the bar, Escape restores focus, and
  outside clicks dismiss. Compositor tokens and explicit display-control
  authority prevent stale or unprivileged invocation. Large text gives menus
  priority over the clock. An original scalable mark replaces the system-menu
  wordmark; canonical SVG and provenance live in `lib/ui/branding/`.
  Arbitrary client-defined menu schemas, nested submenus, and overflow scrolling
  for menus larger than the built-in profiles remain future extensions.

- ✅ **Adaptive GUI viewports and shared editing** (2026-09-12): windows
  scroll overflowing content; nested ID-keyed viewports support wheel and
  keyboard scrolling and reveal focus. Wrapped labels, weighted rows, and
  narrow stacked splits adapt layouts. Text fields use the session clipboard
  through explicit grants and support bounded undo/redo, preserving Emacs
  kill/yank. Password fields cannot copy/cut secrets. Scroll transforms also
  govern list hit-testing; wheel deltas are not pointer-button transitions.
  Clipboard client death now releases mappings and reuses client slots.

- ✅ **Configurable display resolutions** (2026-09-12): Settings previews
  driver-reported modes with a compositor-owned 15-second rollback and saves
  only confirmed choices. Dynamic scanout geometry reaches frames, terminals,
  pointer mapping and resident bars. Output control uses a separate boot
  export delegated to desktop components. Real-monitor EDID/timings, hotplug,
  refresh rates and multiple outputs remain follow-ons.
- ✅ **Network settings, stage 3: persisted, and in Settings**
  (2026-09-17): Settings is tabbed (Personal, Displays, Network); the
  Network tab lists interfaces, switches DHCP/Static, edits the static
  fields and applies live + saves `conf/app/net.msh`; the service reads
  it at boot over an optional `conf` view; the session manager hands
  sessions the service's view and administrators its control endpoint.
  Drills: netconf's second run, guishell (alice applies), guishellro
  (bob read-only). Found: three silent ceilings — the system init's user
  budget (64→96 MB), the kernel's shared-memory object table (64→128,
  now logged with holders), the filesystem's view table (logged) — and
  that `echo` inside a GUI `update` is discarded. mshl gained `merge`.
  Same day: run-gui boots two NICs (cluster + user network), a cluster
  node's further NICs lease, and lists take `auto: true` to size to
  their rows (the two-row interface table hid its second row); a
  `tabs` strip with `bar: true` at the root is window chrome, flush
  under the titlebar with the page padded below it.
- ✅ **Network settings, stage 2: DHCP** (2026-09-17): a DHCPv4 client
  per interface (discover/offer/request/ack, T1 renew, T2 rebind,
  expiry, backoff on the tick), replies taken before the socket layer,
  requests built raw; DHCP is every interface's default, slirp's first
  NIC included, and the service waits for that lease before serving.
  The `netconf` drill leases both NICs at boot, goes static, off, and
  leases again.
- ✅ **Network settings, stage 1: interfaces** (2026-09-17): the
  network service drives every NIC it is given as an interface (queues,
  MAC, prefixed addresses, gateways, resolvers, a neighbour cache each),
  routes by prefix with ARP/NDP on a miss, keeps a connection's address,
  and answers `iface_count`/`iface_status` to any view and
  `iface_configure` to a control view minted at start (`net_control`
  tag, `{ unit: net, control: true }`); the settings file is keyed by
  MAC; `optional: true` on a unit give; `net-ifaces` / `net-configure`;
  the `netconf` drill (two user networks, static over the control
  endpoint, echo on both). Found: the neighbour-ask throttle's zero
  sentinel against a boot-time clock under 500 ms (no ARP ever sent);
  the 24-byte script-path cap, relearned; a hyphenated script variable
  is a subtraction.
- ✅ **Nodes, stages 2 and 3: the desktop is a node, and starts one**
  (2026-09-18): the guishell session manager holds the fabric and hands
  it to every GUI session, and the machine's init (`sysinit`) to an
  administrator's; `machine-launch` / `machine-unit-up` /
  `machine-unit-stop`; init parses `grant: [hypervisor]` (system init
  only, honoured by the kernel only when the spawner holds the cap);
  the `vmnode` unit boots a moss guest with the second NIC and entropy
  device passed through, which joins the fabric as node 2; Nodes gains
  Start / Stop for it and Run (a line of msh on the selected peer);
  run-gui and the desktop drills boot three NICs and two entropy
  devices; init 256 MB, root 320 MB. The `nodevm` drill starts the
  guest from the app, sees it join, checks it, stops it. Found: the
  machine's unit list overran one page (105 units, 64 per page), and
  the SMP-guest fresh-thread bug below.
- ✅ **Nodes, stage 1: the fabric's membership** (2026-09-17): a Nodes
  app over `node-rows` — this machine and every peer the fabric knows,
  reachable or not, with free memory — and a Check that runs `remote
  NODE { now }` on the selected peer, so a node that answers is told
  apart from one the gossip remembers. `remote` logs one line per call.
  The `nodes` drill is two machines on one fabric. Next stages: give a
  desktop session a fabric cap (the machine must run the fabric stack
  for that to mean anything), reach into a node (files, a command), and
  start a node — init would parse `grant: [hypervisor]` and a `vmm`
  unit, which today only drill code in the kernel spawns.
- ✅ **Console, the log viewer** (2026-09-17): the kernel keeps the recent
  log (every line it or any domain printed) in a 128 KiB ring, and a
  `log_read` syscall behind the introspect cap copies it out by offset,
  whole lines. `log-rows FILTER PAUSED` pulls it into the app's own ring
  and answers rows — time, source, message — newest last, filtered by
  substring. The Console app: a filter field with Filter and Clear,
  Pause / Resume, a table that follows its end (`tail: true`), the
  selected row's whole line beneath. Admin-gated like Activity's System
  tab; the `console` drill filters, pauses and selects; guishell opens it
  as alice, guishellro sees bob refused.
- ✅ **Activity, the task manager** (2026-09-17): an mshl app over init's
  unit table — every session app and every service that has run, with
  state, CPU, memory of budget, threads and restarts; sortable headers, a
  one-second refresh, Show Window / Launch / Force Quit with a confirm
  row. Scoped by the capability model: the session's init cap shows the
  session's units and stops only those. `domain_stat` grew a resource
  view (threads, lifetime CPU cycles) so init reports rates from the ctl
  caps it holds, no introspect grant. Toolkit: clickable list headers
  (`col` in the event, `sort:` mark), `selected:` by row id, widgets
  re-announced when the set changes. `activity` drill. Found: the table
  over the evaluation arena drained the pool under a hundred units; the
  word `nothing` in a pattern was a string (`null` was the only absent
  literal; `nothing` is one now); the drill's QEMU group implied a disk
  nobody made. Same day, the machine panel: CPU and memory
  history charts, a load bar per core, cores and uptime, through
  `InitRequest.stats` over `sysinfo`'s buffer form (per-core busy cycles
  from the scheduler); `chart` and `meter` widgets, top-aligned rows.
  Found: the compositor woke every ticking client at the fastest client's
  period, so a 1 s window re-rendered at the bar's 100 ms — the "idle"
  18% of a core was its own paint; each reader now keeps its own period.
  Then the System tab: every domain as a tree (`domain-rows` over
  `domain_list`; `DomainRec` gained parent id and lifetime CPU), a `tabs`
  widget, and the rule that a session init honours an `introspect` grant
  only for an administrator's session (usersvc marks it). Found:
  `mshl.toValue` recursed forever on a string literal's array pointer.
  Then Quit: the compositor's `close_titled` hands a window the
  close_window key under the display-control badge; `quit-window`; the
  drill quits Alpha (it closes itself) and force-quits Beta. Then the
  layout engine's height offer (`grow` on a column child, `avail_h` on
  the tree interface): a maximized Activity's table fills the window.
  And a History column: a sparkline per unit of its last sixty CPU
  readings, kept by `unit-rows`; a list cell that is a list of numbers
  draws as a sparkline.
- ✅ **Shut down and restart** (2026-09-16): the system menu's Restart and
  Shut Down (with rules between groups) climb the init tree as one
  `InitRequest.power` — bar → session init → session manager → system init
  → root → kernel (PSCI off/reset; `arch.power.systemReset`, 0xCF9 on x86_64).
  Root no longer restarts an init that ended for a power request. `power`
  and `restart` drills. Found: root revived init on the first run; the
  popup painted black below the bar's height (clip not retargeted).
- ✅ **The monitor's own word** (2026-09-16): gpusvc reads the virtio-gpu
  EDID (`lib/edid.zig`): identity (maker-product-serial), name, native mode.
  The native mode is the boot mode; `output_monitor` publishes the identity;
  the resolution preference is kept per monitor (`conf/display-<id>.msh`,
  Settings saves, the dock restores, the old file is the fallback). run-gui
  asks for a 1920×1200 window, so the Mac desktop boots at its highest.
  Found: a wrapped Displays label shifted the list under the drill's clicks.

- ✅ **Editor edge alignment and shared title-bar zoom** (2026-09-15):
  tabs and document viewport meet window edges without outer gutters;
  subtle focus-aware outlines distinguish windows without adding padding;
  floating windows have compositor-masked rounded corners and matching hit tests;
  double-clicking ordinary title bars toggles work-area maximize/restore through
  the same geometry path as the green control, with drag/control exclusion.

- ✅ **Persistent desktop, app discovery, and navigation** (2026-09-12):
  fixed dock exhaustion by reclaiming GUI evaluation epochs while retaining
  state, callbacks and handles; 10,000-refresh tests use the real script memory
  budgets. Session dock ignores Escape and has bounded restart supervision.
  Manifest app metadata feeds both dock and a Cmd+Space searchable overlay via
  init's paginated catalog; service-only units stay hidden and metadata conveys
  no authority. Editor/Files duplicate toolbars are removed; wrapping clickable
  breadcrumbs navigate only within the active capability view. Global menus
  retain scope actions and keyboard equivalents. Installation/catalog changes,
  user pinning, and richer application associations remain future work.
- ✅ **Files handoff and shared document tabs** (2026-09-12): double-click or
  activate a local text file in Files to open it in the running Editor, starting
  the app when necessary. The broker retains the selected parent view for
  atomic save; Editor receives only a selected-document endpoint, preserving
  read-only restrictions and explicit view revocation. Prepared requests reclaim on sender
  death; committed requests survive until claimed or session teardown. Tabs
  share layout/rendering/hit-testing helpers and keep independent buffers,
  undo, cursor, scroll, search, and save authority (the undo stacks share
  one window-wide byte budget since 2026-09-17). New/Open add tabs; Cmd+W
  closes one, Shift+Cmd+W closes the window, and cancelling a dirty-window
  close retains every tab. Ctrl+Tab/Shift+Ctrl+Tab switch tabs. The toolkit is
  reusable by the later terminal-multiplexing arc without implementing it here.
- ✅ **Native medit and document picker** (2026-09-12): reuse medit's UTF-8
  editing model with Moss controls, selection, clipboard, undo/redo, find,
  scroll, safe dirty-close prompts, and live text scaling. A separate picker
  holds the filesystem view and grants per-client selected-document access;
  staged durable saves and transactional rename rollback protect replacements.
  Host allocation/crash tests and a QEMU save/reopen digest drill cover the flow.
- ✅ **The broker never blocks; the dialog is its own process** (2026-09-16):
  a review found the broker calling on a client-supplied cap (self-call =
  a session-wide hang) and its chooser modal for every client. Kernel:
  `Errno.self_call` refuses a domain calling a channel it serves; new
  `chan_same` syscall lets a service prove a cap is an endpoint of a service
  it trusts before calling on it. Broker: headless; the `chooser` unit pulls
  dialog jobs over a handshake badge; committed handoffs expire (10 s).
  Compositor: `gpu_dialog` keeps a panel above the window it serves
  (app-modal). Found: Files' handoff raise buried the cross-process dialog;
  a system-modal first cut broke the drill's next click. Desktop drill
  proves a handoff queues during a dialog; editor drill probes self-call,
  stranger-view refusal and expiry.
- ✅ **The UI toolkit: lib/ui** (2026-09-16): the GUI's pure logic — geometry
  and spacing tokens, row flow and proportional tracks, scroll state,
  double-click timing, the single-line text editor, tab and breadcrumb
  models, app search, the icon catalog with its SVG decoder and rasterizer,
  the rounded window shape — moved out of `shared/` (the wire contract, which
  it had been quietly turning into) into a host-tested library every graphical
  program imports. The text editor takes semantic commands; `user/widgets.zig`
  maps the wire's key bytes to them. Stage 2 the same day: `Canvas` (pixels,
  clip, scroll offset, the primitives), `Typeface` (the frame over fontsvc, a
  fixed-cell face for tests), `palette`, and `paint` (button, field, tab
  strip) as functions of a `Brush` with pixel tests; widgets and tabstrip
  became bindings. Stage 3 the same day: `layout.Engine(Tree)`, the tree
  layout (rows, columns, sections, splits, scroll, leaves) over a node
  interface, with the mshl record tree plugged in and a struct tree tested;
  the runtime no longer knows the Files app (scripts declare `bindings`) nor
  the launcher's label (bar items carry an `action`).

- ✅ **Optional symbolic icons and larger window controls** (2026-09-12):
  one scalable, theme-colored catalog for buttons, dock items, lists, and
  decorative nodes; icon-with-text and icon-only declarations share layout.
  Phosphor Regular artwork is vendored with its MIT license and decoded at
  compile time. Icons scale proportionally with text, including explicit
  decorative sizes; narrow docks fit all launchers and truncate labels.
  Desktop and Files controls adopt icons. Larger traffic lights and padded,
  non-overlapping hit areas apply through the shared frame, including terminals.

- ✅ **Files polish** (2026-09-12): compact navigation, Refresh, explicit
  empty/error states, and proportional Name/Kind/Size columns with shared
  folder/file icons and focus-aware selection. Real double-click timing
  replaces indefinite reclick activation; folder changes reset click history.
  Switching locations preserves the local capability view depth.

- ✅ **Consistent font-scale geometry** (2026-09-12): measurement, baselines
  and glyph layout share a device-size snapshot; Settings refreshes it on
  Apply, and resident bars resize without taking focus. Atlas mappings are
  reused across reopens. Ordinary open windows retain their snapshot until
  reopened; live reflow of those windows remains a follow-on.

- ✅ **Dock refresh fairness** (2026-09-12): input replies retain compositor
  tick subscriptions, busy clients retain a coalesced tick, and due refresh
  alternates with queued input. The dock polls running state every 200 ms;
  reader and desktop drills cover deferred ticks and close during motion.

- ✅ **GUI client lifetime and terminal exit** (2026-09-12): dynamic font
  client slabs, dead-client buffer reclamation, and correctly dropped minted
  endpoint copies prevent repeated launches from exhausting font support.
  Windowed terminal input runs independently of shell reads, retaining close
  and repaint after `exit`; fontscale exercises 16 concurrent/1024 lifetime
  clients, and guishell covers exit, close, then Files.

- ✅ **GUI text editing and Tab ownership** (2026-09-11): text fields now
  insert at a caret, highlight and replace selections, support Shift/Option/
  Command navigation and Emacs-style movement and kill/yank, and scroll text
  horizontally. Click places the caret and an in-window drag selects text.
  Plain Tab always reaches the focused window; Alt-Tab switches surfaces.
  Terminal navigation translates to VT sequences and Tab reaches completion.
  Found: the compositor stole Tab whenever another surface existed; the
  keyboard driver discarded modifiers; private arrow bytes collided with
  ASCII control keys. Shared decoder/editor host tests and QEMU focus, login
  and terminal regressions cover the corrected paths. DESIGN records the
  remaining editing limits.
- ✅ **The framebuffer console** (2026-09-04): `kernel/fbcon.zig` draws
  the log on the framebuffer the loader hands over — Limine's
  framebuffer response on x86_64, mapped write-combining through PAT
  entry 1, an 8x16 bitmap rasterized from Departure Mono (OFL 1.1,
  `kernel/font/`, regenerated by `tools/mkfont.py`), a text shadow that
  a scroll redraws from, UTF-8 sequences drawn as one stand-in glyph,
  a bounded lock so a panic never hangs on it. Verified by QEMU
  screendump (1280x800, 160x50 characters, the boot log and a panic
  legible; a scrolled screenful correct); the panic drill asserts the
  console came up on x86_64. aarch64's devicetree boot brings no
  framebuffer; its `Info` carries the field for one. Found: `pcisvc`
  re-assigned every BAR from the window base, UEFI's placements
  included, so the framebuffer moved out from under the kernel and
  each store became a VM exit (a five-second scroll; three drills
  stalled a minute at a time) — firmware's BAR placements are now kept
  where they lie inside the window.
- ✅ **x86_64 under TCG** (2026-09-04): `-Dtcg` (runner `--tcg`) boots
  the port on QEMU's own emulation, which the Apple-silicon machine
  needs for the x86_64 gate. TCG's `max` CPU lacks TSC-deadline mode,
  so the tick falls back to the APIC timer in one-shot mode, its clock
  calibrated against the TSC once at boot; its SVM lacks next-RIP save,
  so the hypervisor steps CPUID/HLT/VMMCALL/MSR exits by their fixed
  lengths when the VMCB does not say. All 29 rows pass under TCG and
  under KVM. PCIDs were built the same day and reverted unlanded: TCG
  has none and this host's Linux hides them from KVM, so nothing could
  run the tagged-TLB path (design kept under Open).
- ✅ **x86_64, stage 6b: the moss kernel as a guest, passthrough**
  (2026-09-04): the VMM speaks the Limine protocol to the guest kernel
  (`loadMossGuestX86`: the image at its link address and a higher-half
  map, memory map, HHDM, command line, TSC rate, synthesized RSDP/XSDT/
  FADT/DSDT/MADT/MCFG, an MP response whose parked vCPUs VMM threads
  release with `vm_set` + `vm_cpu_on`); the nested-paging MMIO decoder
  in `svm.zig` handles moves, extending loads, `test`/`cmp` against
  memory and ALU read-modify-writes (a read exit, then the write as the
  next exit), fetching bytes through the guest's tables when the exit
  carries none; passthrough puts the NPT in VT-d's first stage and
  delivers the device's host MSI-X vector as the guest's INTx vector.
  guest and vmnode pass under nested KVM — the x86_64 gate is all 23
  drills. Found: LLVM folds a volatile load into `testb $0x7f,(%rax)`
  (a mov-only decoder is not a decoder); the VT-d PASID entry's
  second-stage address width bounds QEMU's first-stage canonical check
  (zero = 30 bits, every DMA above 1 GB refused as non-canonical); the
  kernel routed an MSI vector for every x86 device while the enumerator
  fell back to INTx when the MSI-X BAR was hidden — `device_register`
  now carries the enumerator's `msix` bit and routes messages only on
  it; a `vmrun` with host IF clear never takes the INTR exit (the stub
  runs the guest under `clgi; sti`); `rip` advances by decoded, not
  fetched, bytes; AP stacks must be higher-half addresses.
- ✅ **x86_64, stage 6a: the hypervisor's core** (2026-09-04): AMD-V
  (`kernel/arch/x86_64/svm.zig`) — a VMCB per vCPU, nested paging with
  the user bit (VT-d's first stage can walk it), every exit
  intercepted, the guest's local APIC emulated through its x2APIC MSRs
  (IPIs pend vectors, the TSC deadline is watched at the host tick),
  delivery by the VMCB's virtual-interrupt request; `vm_set` grew the
  guest's page tables and stack, `VmExit` grew port I/O; the VMM builds
  the bare guest's identity map and answers the serial port and ACPI
  power-off; `guest/hello_x86.zig` is the aarch64 guest's twin. The vm
  drill passes under nested KVM. Found: the VMCB's intercept word is
  unaligned (an extern field padded it; the offset asserts caught it),
  and intercepting VINTR — which fires before delivery — spun ten
  million entries on one tick.
- ✅ **x86_64, stage 5: the IOMMU** (2026-09-04): VT-d in scalable mode
  with first-stage translation (`kernel/arch/x86_64/vtd.zig`) walks the
  domain's own PML4 — device address == the driver's virtual address,
  the kernel half unreachable by the user bit; one PASID per device
  slot as the binding, the invalidation queue with a polled wait
  descriptor, the fault record read on the IOMMU's own MSI. Every
  drill runs through it; the smmu drill's rogue is refused. Found: the
  drill's "kernel physical address" came from `mem.virtToPhys` of an
  image variable, wrong on a port whose image sits outside the direct
  map — VT-d refused a non-canonical address, the right verdict for
  the wrong reason; `virtToPhys` is image-aware now (`arch.imagePhys`).
- ✅ **x86_64, stage 4: PCIe** (2026-09-04): the ECAM from the MCFG,
  the BAR window from the host bridge's DWordMemory resource in the
  DSDT (read as bytes, like the S5 package), INTx by the slot swizzle
  for a device without MSI-X; `device_register` answers the MSI data
  word (`arch.msi.data`: the ITS event id on aarch64, the vector on
  x86_64) and pcisvc writes it beside the doorbell. Every device drill
  passed on the first run — rng, blk, fs, net, shell, users, login,
  fabric, flogin — so the x86_64 gate is nineteen drills, all but the
  hypervisor's and the SMMU's. The runner labels each node of a
  multi-node drill (its own boot directory and variable store) and
  carries every drill's boot arguments through the port-aware base.
- ✅ **x86_64, stage 3: user mode** (2026-09-04): a per-core block at
  the GS base (the scheduler pointer, the kernel stack, the TSS, the
  GDT), `syscall` into a trap-shaped frame and `sysretq` out, `iretq`
  into ring 3, faults in ring 3 as messages to the supervisor, SMAP
  around the uaccess copies, TLB shootdown by IPI to the cores running
  a tree, and the userspace seam — `user/usys.zig` owns the syscall
  stubs, the counter, the barrier and the image header stanza for both
  ports, with `cycle_hz` a new ungated syscall for the TSC's rate. Ten
  drills pass under KVM. Found: `.word` is 2 bytes on x86 (every image
  BadImage until `.4byte`); the dispatcher's syscall number was "slot
  8" (x8), now `frame.syscallNumber()`; and AMD's SYSRET does not OR
  the RPL into the SS selector it derives from STAR — a user thread's
  first interrupt return died on SS 0x18 — so STAR's base carries RPL 3
  (0x13). The fault dump prints the words at the faulting stack pointer.
- ✅ **x86_64, stage 2: interrupts, every core, the gate** (2026-09-04):
  x2APIC through MSRs, the APIC timer in TSC-deadline mode as the tick,
  I/O APICs and ISA overrides from the MADT behind `intc` (interrupt
  ids are vectors: lines 32 + GSI, messages 128..223), IPIs for
  `kick`, the interrupt path in the trap handler, the loader's parked
  cores brought up one at a time through a CR3-and-stack trampoline;
  `zig build -Darch=x86_64 check` runs panic, fault and sched under KVM
  (17 s). Found: the IDT's stub arithmetic assumed an aligned base the
  label did not have, so every gate pointed into the wrong stub and the
  first interrupt on each core panicked on a garbage vector — and a
  single trace address into a Debug build's panic blocks named the
  wrong function, so the panic handler now prints a frame-pointer
  backtrace on both ports.
- ✅ **x86_64, stage 1: boot to "boot complete"** (2026-09-04):
  `kernel/arch/x86_64/` — Limine base revision 5 on OVMF from a FAT
  directory on virtio-blk, the port's own direct map built in `_start`
  beside the loader's kernel mapping, the memory map and command line
  and RSDP and TSC frequency and CPU list copied out of the loader's
  memory, 4-level tables rebuilt W^X, `rdgsbase` for the per-core
  pointer, the 256-stub IDT with the syscall slot ABI fixed, SysV thread
  contexts, ACPI S5 power-off (verified: QEMU exits). One core, no
  interrupts, no user mode, no user programs built for the target yet.
  Found: a `pub const` copy of Limine's end marker landed in `.rodata`
  before the start marker and emptied the request window (the loader
  takes the last start and the first end marker); Zig's self-hosted
  x86_64 backend cannot build a no-SSE kernel (LLVM does); the kernel
  image is not inside the direct map on this port, so its reservation
  moved from kmain into the ports' `platform.reserved`.
- ✅ **The HAL, extracted** (2026-09-04): `kernel/arch.zig` selects a
  port at comptime and lists what one provides; `kernel/arch/aarch64/`
  holds the boot entry, vectors and frame, page tables, PAN, the GIC and
  ITS (as `intc` and `msi`), the generic timer, PSCI, SMP bring-up, the
  SMMU (`iommu`), the hypervisor, devicetree discovery (`platform`) and
  the PL011, plus three new modules for what had been scattered:
  `cpu.zig` (DAIF, TPIDR, the counter, WFI), `thread.zig` (the context,
  FP state, the switch and trampoline stubs, `eret` to user) and
  `platform.zig`. The generic kernel names slots, roots and lines
  (`frame.arg(i)`, `user_root`, `intc.line_base`) where it named
  registers. Only the selected port is compiled. Behaviour unchanged,
  gate green; `-Darch` in the build. Found on the way: nothing broken —
  the honest finding is that the boundary had existed as a habit, not a
  seam, in eleven files' assembly and three private copies of the
  interrupt-mask helpers.
- ✅ **The gate on a Linux host** (2026-09-04): the first run on an
  x86_64 machine (Framework 16, Gentoo). The runner's socket calls
  went through `std.c`, which macOS links implicitly and Linux does
  not; they are `std.Io.net.Stream` reads and writes now, host-neutral.
  Found on the first full gate: the `net` drill hung in `fetch` — the
  capture showed the handshake done and the canned server's reply and
  FIN in, but the script's request never sent. `connect` (both the
  language's and the HTTP host's) polled `tcp_status` until
  `established` and treated `close_wait` as "keep waiting", so a peer
  that answers and closes before the next poll parked the client on a
  bell no one would ring again; `tcp_accept` had the same hole for a
  backlog head. Both take `close_wait` as connected now. The race hit
  once in 33 runs here, so the fix closes the hole the capture shows
  without a deterministic reproduction.
- ✅ **mshl v3, stage 5d: the language server** (done, 2026-09-04):
  `mshls`, `tools/mshls.zig` — LSP over stdio, whole-document sync,
  built on the lint's `Analysis` (scopes, bindings, every reference
  resolved) and the formatter: diagnostics on open and change (errors
  are what would fail at run time, warnings what runs but probably not
  as meant), hover (the `let` line, a `def`'s header, what `$it`/`$in`/
  `$acc`/`$req` are, "builtin"), definition, document symbols,
  completion (names in scope, then the builtins), formatting as one
  edit. `Server.handle` takes one message and appends replies, so
  `zig build ls-test` drives it without a transport; the binary was
  also driven over a pipe with byte-exact frames. Bugs found: a null
  `result` came out as the string `"null"` (naming a union's void field
  through the type gives its tag, which the stringifier prints as a
  name — coerce to the union), and an optional result was omitted
  where JSON-RPC requires the key (unwrap before stringifying); the
  header reader left the newline in the stream (`takeDelimiterExclusive`
  does not consume it) so the second header read saw an empty line and
  the body started at the wrong byte. Editor setup (Helix, Neovim) in
  tools/README.md.
- ✅ **mshl v3, stage 5c: lint** (done, 2026-09-04): `mshlint`,
  `tools/mshlint.zig`, on the parser now shared as `tools/mshtree.zig`
  — the interpreter's run-time complaints, before: a `$x` bound nowhere
  in scope or used before its `let` (scopes as the interpreter has
  them: a function body is one, blocks under `if`/`for`/`while`/`try`
  and arms bind in the frame around them, names resolve across scopes
  in any order), a `let` in a function nothing reads, a `match` that is
  not exhaustive by the parser's own rule and an arm after a catch-all,
  a key given twice, a `def` shadowing a builtin, and in a unit file a
  key the loader does not read. `zig build lint-test` runs its tests
  and the lint over every `.msh` under `boot/`, which lints clean.
  Found on the first run over the tree: two unit keys the lint's list
  did not have (`after`, `install`) — the list mirrors `parseUnit` and
  HACKING says so — and nothing else, which is what a tree that has
  been through the drills should show.
- ✅ **mshl v3, stage 5b: the formatter** (done, 2026-09-04): `mshfmt`,
  `tools/mshfmt.zig` — the grammar's generated parser and the
  tree-sitter runtime linked into a host program; the tree's leaves in
  source order, the author's line breaks and comments kept, spacing
  and indentation decided by the kinds of neighbouring tokens, and in
  a record written one field per line the values of neighbouring
  one-line fields aligned. `zig build fmt` installs it, `zig build
  fmt-test` runs its tests (idempotence, and the formatted text parsing
  to the same tree) and `--check` over every `.msh` under `boot/`,
  found by walking the tree. The 25 files the rules changed were
  reformatted and the diff read: whitespace only. Lessons: the first
  alignment rule let a field that shared its line with others join a
  run (`run: true,` followed by `give:` on the next line), so a field
  aligns only when it has a line to itself; and the tree's hand
  alignment was itself inconsistent in places, which is the case for a
  formatter.
- ✅ **mshl v3, stage 5a: a tree-sitter grammar** (done, 2026-09-04):
  `tools/tree-sitter-mshl/` — the language's shape as tree-sitter sees
  it (commands vs. calls vs. expressions by the head of the stage,
  `where` with an expression, a glued `.` as field access even though
  `.` may start a word, keys with their colon, patterns), a highlight
  query, and twelve corpus entries recorded from the docs and drills;
  every `.msh` file in the repository parses without an error node.
  Lessons: tree-sitter forbids a syntactic rule that matches the empty
  string, so the statement list is non-empty and blocks hold an optional
  one; and a generator error hidden behind a filter left a stale parser
  that accepted adjacent statements — read the generator's output whole.
- ✅ **Users, stage 4b: the remote home's speed** (done, 2026-09-04): a
  32 KB read-ahead window in the home service's backing layer (sound
  under the lease), 32 KB per exchange through netsvc and the fabric
  (send ring 32 KB, receive 64 KB, 16 sockets, frames to match), `now`
  and `sleep` in the language, call frames pooled per line; the
  fabric-login drill prints write, warm-read and cold-read times: 2, 2
  and 4 ms for 64 KB, from 55 cold. Found: a struct-literal reset of a
  96 KB socket record overflowed the stack (buffers moved beside the
  tables); an empty 64 KB receive buffer advertised 65536 in a 16-bit
  field and the checked cast panicked netsvc silently (capped); the
  language made a frame per call and ran out of arena at ten thousand.
- ✅ **Users, stage 4: one home, wherever you log in** (done,
  2026-09-04): a fabric login leases the user's home from the node that
  holds it — a challenge, a signature under the identity key through
  the lease cap's buffer, a rw view of the ciphertext directory back —
  and spawns the home service locally over that remote backing: the
  key stays with the session, the home's node ships ciphertext, one
  server per home at a time, no fallback home. The drill wipes node 2's
  disk between boots and alice's file is still there. Found: the
  fabric's token-less control replies were delivered to the oldest
  parked caller (a remote stage got a `lookup`'s answer) — every fabric
  reply carries its token now; and eight fabric sessions/exports were
  too few for a node serving stages and homes at once (sixteen).
- ✅ **mshl v3, stage 4a: the bulk transport and remote stages** (done,
  2026-09-04): a shared-memory cap attached to a badged call becomes the
  session's buffer, the peer makes a twin for the exported channel, and
  the two are kept alike by diff frames before every call and after
  every reply (shadows as shared memory, made on attach); a session's
  death releases the export across the wire (channel, twin, a spawned
  child's control cap); wire v6. `x | remote NODE { … }` runs a block on
  another node with `$in` (`mshrun`'s remote-stage role; closures keep
  their source). The fabric-login drill's node 2 runs three stages on
  node 1. Found: the diff scan's off-by-one spun the serve thread until
  the peer dropped the node for silence (peer loss now says why); the
  fabric kept spawned children's control caps, so the second spawn was
  refused — memory accounts nest, and a fabric service pays for its
  children, so it has an explicit budget now (4 MB / 16 MB) and the
  kernel logs why a spawn was refused; `match` arms take any statement;
  init holds 48 units.
- ✅ **mshl v3, stage 3c: HTTP** (done, 2026-09-04): `lib/http.zig` and
  `lib/json.zig` (pure, host-tested), `user/httpcmds.zig` — `http-read`,
  `http-write`, `serve $l $handler [n]` with a handler's return value
  deciding the response (record, text, or data as JSON), `fetch URL
  [opts]` — and `to-json`/`from-json` in the language. The network
  drill's script serves four pages the check fetches through a port
  forward and fetches from a canned host server. Found: `mshrun`
  printed a script's output only at the end (it streams now); netsvc
  had no clock, so with doorbell-sleeping clients a lost SYN was never
  retransmitted (a kernel timer drives the scan now); a closed socket
  freed before the peer's FIN left slirp retransmitting it for a
  minute (it lingers for the peer's FIN, or two seconds). And msh
  itself outgrew the 256 KB loader stage (300 KB of ReleaseSafe code
  with every host in it): the stage is 512 KB now, which took the
  kernel's shared-buffer cap from 64 to 128 pages.
- ✅ **mshl v3, stage 3b: the stack upgraded** (done, 2026-09-04):
  windowed TCP in netsvc — a send ring, the peer's window and MSS
  honored, cumulative ACKs, an advertised receive window, per-connection
  retransmission with exponential backoff, a lingering close that
  delivers queued data and the FIN after the client is gone, 32 sockets
  and 16 views — and doorbell-driven waiting in the language's network
  commands. The drill's script step moves 5000 bytes each way through
  the wire echo and loopback. Bug found: a non-zero default in the
  socket table put 400 KB of it in the image, past the loader's (then 256 KB)
  stage, reported as "image missing"; the table is zero-initialized
  now.
- ✅ **mshl v3, stage 3a: sockets as values** (done, 2026-09-03): the
  handle value kind (a host capability with a drop, counted like a
  closure, released at the last use), `user/netcmds.zig` for any host
  with a network view — every network outcome a result, never a failed
  line — `shared.parseAddr`, `mshrun` reading scripts from the archive
  under `bootfs`, and the network drill's third step: a script doing
  the wire echo and a listen/connect/accept loop over loopback with a
  network view as its only authority.
- ✅ **mshl v3, stage 2: a script is a program** (done, 2026-09-03):
  `mshrun`, an image that runs the script named by its argument through
  the one view it is handed, with the file commands — moved from the
  shell into `user/fscmds.zig` so msh and mshrun share one host — as
  its whole authority. `run mshrun PATH` from the shell returns the
  script's last value (nothing rendered: a program returns a value);
  `script: path` in a unit file makes a script a unit (init passes the
  path as the argument text), its statements rendered to the log and
  its error a non-zero exit, so a drill step can be a script. The
  shell drill runs three scripts (a value, a table, an error) and
  requires the `script-hello` unit's log line.
- ✅ **mshl v3, stage 1: the language core** (done, 2026-09-03):
  functions as values (`fn`, `def`, blocks as functions of `$it`, `$f
  args`), closures over a snapshot of the enclosing call's locals plus
  the defining scope read by name at call time; `map`/`filter`/`reduce`
  /`any`/`all`/`find`; strong dynamic typing (conditions take bools,
  comparisons take one type, nothing converts; `str`/`int`/`type`);
  UTF-8 strings, `bytes`; `ok`/`err` results, `?`, `try`, exhaustive
  `match` with list/record/result patterns and guards; `use path` →
  a record of a module's bindings. Memory: the per-line arena plus
  counted **boxes** for what is bound at a top level (deep copy in,
  scalars inline, sharing on `let y = $x`, retain through records),
  freed at the end of the statement that dropped them; the scope↔closure
  cycle collected by an explicit check; every host test under the leak
  detector. msh got `lib/pool.zig`, a 1 MB freeing chunk pool, in place
  of its never-freed persistent arena. Found on the way: a closure made
  as a temporary (a block argument) had nowhere to be released from —
  closures are now born at count zero on the dead list and survive
  only if something binds them by the end of the statement; and the
  "acyclic" story needed the scope caveat now in the decisions table.
- ✅ **Real IOMMU (SMMU) backing the DMA-grant API** (done, 2026-09-02):
  an SMMUv3 in front of the PCIe bus, stage-1 translation, with a
  device's DMA translated through the **holder's own page tables** —
  the same TTBR0 the CPU uses for that domain, so device address ==
  the driver's virtual address and `dma_alloc` stops lying. Receiving a
  device cap binds the stream to the receiver (last holder wins);
  releasing it (cap_drop, teardown) unbinds and invalidates before the
  tables are freed. Streams without a holder abort; faults terminate,
  are recorded on the event queue and logged by the kernel (throttled).
  QEMU only puts PCIe behind the SMMU, so this arrived with the move
  from virtio-mmio to virtio-pci (ECAM enumeration + device caps, the
  stage before). The `smmu` test: the block drill with every DMA
  translated, then a rogue handed the disk that asks it to DMA into a
  kernel page — refused, 128 events recorded against that stream and
  sector, canary intact. Every other test now runs behind the SMMU
  too, under TCG and HVF. Since the same day, device interrupts are
  MSI-X through the ITS (LPIs; the doorbell reached through the SMMU
  as privileged DMA), so INTx line sharing no longer caps the number
  of endpoints. Residual: SMMU stage 2 is what a guest passthrough
  uses (see EL2).
- ✅ **Kernel: the big lock retired** (done): per-core run-queue locks,
  per-thread locks, per-channel/notification locks, leaf locks for the
  object tables, timers, IRQ bindings, sleepers and the thread table
  (discipline and lock order in DESIGN "Locking"). Blocking is a
  handshake — the object lock is released only once the thread holds its
  run-queue lock and has raised `switching` — so wakeups are never lost
  and a thread is never run or reaped mid-switch; teardown peeks, locks
  in order, verifies and retries. The ipc test carries a permanent
  call/reply benchmark (one pinned pair per core): three cores went from
  1.4x of one core to ~3x under both TCG and HVF (5–7 Mops/s on an M3
  Max), after cache-line padding of the per-core and per-object structs
  — the split alone bought 1.8x. Three bugs recorded in DESIGN: the
  first benchmark measured the tick; the first cut raised `switching`
  too late (a soak-run instruction abort into a thread stack); and a
  supervisor's recv lost a death signaled between its bits peek and its
  park (a 1-in-80 fs-drill hang) until the peek-and-park was made one
  step under the notification's lock.
- ✅ **Dynamic fabric membership + load-aware placement** (done): nodes
  join by dialing any seed; the hello_ack carries the acker's member
  view (gossip) and member_up/down broadcasts keep the mesh converging —
  the LOWER node id dials a learned member, so meshes form without
  coordination. Liveness is heartbeat pings on each node's own poll
  clock (no shared clock anywhere); a silent or unsendable peer becomes
  a membership down event immediately and is gossiped. Rejoin is just
  hello again: the stale peer entry is replaced and the member comes
  back up. Heartbeats carry free-memory adverts; remote_spawn{node=0}
  places on the least-loaded live member and reports where it landed.
  Wire protocol v2 (v1 peers dropped loudly). msh shows it all: `nodes`
  and `rspawn N I`. The check's fabric spec is the full drill — three
  nodes on one L2 segment (node 1's QEMU hosts a hub of socket
  listeners; mcast sockets do not deliver cross-process on macOS), join
  → gossip (node 3's own full-mesh log) → placement → node 2's drill
  poweroff detected purely via membership → the runner relaunches it →
  rejoin → respawn on the rejoined node. Scoping: node id → 10.77.0.N
  addressing stays static (dynamic addressing is a separate concern);
  remote channels do not survive a peer's reboot (they fail cleanly).
- ✅ **Fabric security v1: cluster key + sealed transport** (done, wire
  v3; superseded by v2 below — the sealed transport and fail-closed
  posture survive, the shared key does not): the fabric refuses to
  listen or dial until its root of trust stages its credentials; every
  frame after the handshake travels sealed (per-connection,
  per-direction **AEGIS-128L** keys, counter nonces over the ordered
  TCP stream); the check's drill includes an **imposter node** that
  must be refused. Handshake nonces are 16 bytes from getrandom
  (originally an HMAC over the cycle counter, until the entropy work
  below landed); attach_net refuses the network while the kernel pool
  is unseeded.
- ✅ **Images out of the kernel: the boot archive is the program store**
  (done). The kernel embeds exactly one blob — the boot archive (MARC),
  packed at build time by `tools/mkmarc` from every program image
  (`img/<name>`) plus `etc/` and `conf/` — and holds no image table.
  `spawn` takes an **shm capability holding a staged MOSS image**; the
  kernel's loader is a copy from that buffer into fresh pages (static
  linking makes that the whole loader — no relocation, no symbols, no
  paths in the kernel). Images are self-describing: the header carries
  the program's name, which becomes the child's domain name and must
  match the catalog entry it was staged from. Spawners hold the archive
  as a **shared read-only mapping** of the kernel's one page-aligned
  copy (no per-holder copy, no user-memory charge) and stage through one
  reusable buffer (`user/loader.zig`): root stages init, init stages its
  services, the fabric stages remote spawns, the sandbox parent stages
  its children. The kernel's boot drivers read the same archive
  (`bootImage`). `shared.ImageId` survives as the catalog — a compact
  name for the fabric wire, certificate image masks, and init's
  topology — coupled to nothing in the kernel; the three order-coupled
  image lists are gone. Two latent bugs surfaced and were fixed on the
  way: an shm cap dropped while mapped freed frames the domain still
  mapped (mappings now hold a ref until teardown), and netsvc's listener
  kept a single pending connection, so a burst of SYNs orphaned
  established sockets nobody would read (a real backlog now; the fabric
  also tears down a half-open dial before redialing).
- ✅ **The fabric's promise kept: a channel across the network is a
  slower channel** (done). Three v0 residuals fell together. **Cap
  transfer across nodes**: a channel cap attached to a call on a remote
  channel — or to a reply — becomes an *export* on its node (a small id
  peers may call) and a badged *session* on the other, so the receiver
  holds an ordinary channel cap that calls back through the reverse
  proxy; the drill hands a local calc service to a remotely spawned
  child, which calls back through it and returns the sum. **Many
  exchanges in flight per link**: the kernel's new deferred replies let
  the fabric park each caller under its reply token and carry on;
  responses are matched by sequence number, a peer's death or a timeout
  fails every exchange on that link cleanly (the drill drives three
  callers at once and asserts overlap). **No polling**: the fabric arms
  a kernel timer notification for its heartbeat clock and a netsvc
  socket *doorbell* on every socket (`NetReq.watch`), both on one bound
  notification that interrupts its recv; the test drivers no longer
  tick it and the shell boot never did. The proxy deadlock this
  uncovered — a callee calling back through the fabric that was
  blocked calling it — is why user domains can now create **threads**
  (`thread_create`/`thread_exit`, same cap table, a domain-supplied
  stack): inbound remote calls run on a small worker pool while the
  serve thread alone touches peers and the wire. ✅ **Identities
  persist** (done): under the system boot a node's identity is born on
  the node — a random seed from the kernel pool on first boot, kept
  with its certificate in `state/fabric/` on the encrypted volume (the
  unit's own state tier, created by init from the unit file's `mkdir`
  view give) — and restored on every later boot without the root of
  trust, which is needed only to certify a new identity; fabsvc keeps
  the revocations it accepts in the same state and reloads them at
  boot. The shell check boots the same volume twice: "identity born
  and certified", then "identity restored from state". Re-enrolling a
  node is deleting its state. Remaining fabric residuals: static node
  addressing; shm caps do not cross (by design), notifications do not
  yet; the fabric drill's nodes still take kernel-composed test seeds
  (they have no disk).
- ✅ **Boot orchestration into userspace** (done, three stages). The
  end state, now built: the kernel spawns root with log, spawner, the
  boot archive, and the device capabilities; root forwards them to init;
  init spawns every driver and service from **unit files** (mshl data
  literals under `boot/conf/units/`) that name the image, budget, spawn
  grants, and `give` lines — `give disk unit blk` is the whole
  dependency model, capability wiring driving lazy activation, no
  ordering anywhere. ✅ Stage 1: device authority became ordinary
  capabilities — the kernel mints the virtio-mmio window and SPI range
  from the **devicetree** (`dt.virtioWindow`, host-tested) instead of
  constants, authority caps (log, spawner, mmio, irq, entropy,
  introspect) travel in messages like any other cap, and one **boot
  protocol** (`shared.BootReq`: `cap{tag}` + attachment, `secret`,
  `arg`, `go`; `user/boot.zig` on the receiving side) replaces the
  run-tool handshake and is how rngd now receives its device from
  whoever spawned it. ✅ Stage 2: every driver and service takes its
  setup through the boot protocol — blk, net, and cons receive their
  device as `mmio` + `irq` caps; fssvc its root buffer, the volume key
  (a `secret`), and the disk channel; fabroot its buffer and the root
  seed; fabsvc its buffer, identity material, and net view — and the
  per-service setup requests are gone from the ABI (FsReq lost set_key
  and attach_disk, RootReq lost attach_buf and set_root, FabReq lost
  attach_net and set_identity). The one service-level setup step that
  remains is the fabric's certification (identity_key → root signs →
  set_cert opens the network), because a certificate can only exist
  after the key does. The kernel boot drivers speak the protocol through
  a handful of helpers (spawnDevice, spawnFs, certifyFabric); msh takes
  its console, view, init, and fabric caps the same way. ✅ Stage 3:
  **unit files and init as the orchestrator.** `boot/conf/units/*.msh`
  are mshl data literals (record literals joined the language; a strict
  `parseData` entry point accepts literals and nothing else) naming the
  image, budget, spawn grants, and `give` lines: a device (from the
  caps root forwards to init at boot), another unit's channel
  (activating it first — capability wiring is the dependency model, no
  ordering anywhere), a shared buffer, a secret from the archive, a
  filesystem view, a network view, init's own front channel. Units
  listing the boot's profile in `profiles:` start at boot and pull in
  the rest (the key was first written up as `start: eager`; the parser
  only ever knew `profiles`); `essential: true`
  means the system follows the unit's exit; `certify` runs the fabric's
  certification against a root-of-trust unit; `install: true` installs
  the program store once the filesystem is up. The kernel's shell boot
  is now "spawn root with log, spawner, the archive, and the devices";
  root forwards the devices to init; init starts rngd and msh eagerly
  and msh's unit pulls in cons, fs (and blk), fabsvc (and net, fabroot,
  certification); when msh exits, init revokes everything and exits,
  root follows, and the kernel holds the leak bar. `run` reads the
  program's unit file for its grants and views instead of a table in
  msh. Services are units named after ServiceId (the demo and flap
  drills run through the same init). The old init.topology is gone;
  the boot tree lives in the repo at boot/ and is packed as is.
  ✅ **Drills as unit files** (done): the block, filesystem, and network
  tests are boot **profiles** — `profile=blk|fs|net` in the boot
  arguments, passed kernel → root → init — and a unit lists the profiles
  it is eager under (`profiles: [net]`). Drill steps are `oneshot`
  units: exit 0 starts the units that wait on them (`after: fs-alice`),
  a non-zero exit takes the system down with that code; the last step is
  `essential`. Net views can carry a one-destination allowlist (`allow:
  10.0.2.100, port: 9000`). The kernel side of those three tests is one
  function: spawn root under the profile, hold the leak bar. The rng and
  fabric tests keep their kernel drivers — one asserts the kernel pool
  directly, the other is the three-node harness. Residuals: unit files
  carry test key material beside them; `run` arguments reach a unit only
  as a view path.
- ✅ **msh v2: a structured shell language, line editor, and typed
  pipelines** (done). The shell got the OS's own thinking: pipelines
  carry VALUES (records and tables straight from typed IPC), never bytes
  to be re-parsed, and text exists only when the final value is rendered
  for the human. The language, **mshl** (`lib/mshl.zig`), is a pure,
  host-tested `lib/` module — values (nothing/bool/int/string/list/
  record/table), a small regular grammar (commands with arguments,
  `|` pipelines, `>` redirection = `| save`, `let`, `if/else`, `for`,
  `while`, `$vars`, `"interpolated $text"`, `(sub | pipelines)`,
  `[lists]`, `.field` access, comparison/boolean/arithmetic operators,
  size units like `4kb`), and the table verbs (`where` with bare column
  names, `sort-by --desc`, `select`, `get`, `first/last`, `reverse`,
  `len`, `keys`, `lines`). msh is the interpreter's *host*: every
  command turns a typed reply into a value — `ls` is a name/type/size/
  mtime table, `stat`/`df`/`mem` are records, `ps`/`svc`/`nodes` are
  tables, `tree` draws a subtree, `cat`/`open` read, `write`/`save` and
  `> path` write rendered text. A line editor (`user/lineedit.zig`)
  gives history, cursor keys, ctrl-a/e/k/u, and tab completion of
  commands and paths (directories listed through the view, suffixed
  `/`). The interpreter's memory is two static arenas in msh's BSS (per-
  line, reset each line; persistent for variables). The shell check
  drives the language end to end: where/select/get over a real
  listing, let/if/for/while, `>` redirection round-tripped through
  `cat`, sub-pipelines, and the editor's tab and ctrl-c. ✅ **Follow-ups** (done): `run` programs
  hand back a **value**, not text — the `out` capability is a buffer
  the program writes an mshl data literal into (`user/result.zig`; the
  data syntax is the interchange form, a table is a list of records),
  and msh returns it, so `run ps | where state == alive | get name`
  works and ps/ls print text only when nobody gave them an `out`.
  `def name [params] { body }` defines functions (`$in` is the pipeline
  input; bodies persist across lines); `to-data`/`from-data` write and
  read the data form, so `x | to-data | save p.msh` and `open p.msh |
  from-data` round-trip through the strict parser; `source p` runs a
  script in the session, and the startup script (`conf/msh/startup.msh`
  on the volume, else the archive's `boot/conf/msh/startup.msh`) runs
  before the first prompt — it prints the motd and defines `alive`.
  Scripts render every top-level statement's value as they go, the way
  the prompt does. Residual: `save` alone still writes rendered text
  (use `to-data`); run arguments are 24 bytes of text.
- ✅ **Programs as files: the content-addressed `img/` store, the
  introspect cap, and `run`** (done). At the shell boot, init — the
  thing that already holds the archive and the catalog — installs every
  program into a view of `img/` alone as `img/<digest>` (hex of
  SHA-256[0..16]; present files are skipped, the name is the content)
  and writes `img/index` (name → digest). msh's `run NAME [path]` reads
  the image through its own filesystem view, verifies it against its
  digest before anything else, spawns it from msh's stage into a fresh
  domain, hands it the console over a boot channel (RunReq: console
  channel + byte buffer, optional view, 24 bytes of argument, go), and
  waits silently until it exits. A new `introspect` capability carries
  domain_list/sysinfo without spawn authority, so `ps` as a program
  holds exactly a log cap, its boot channel, and the ledger; `ls` as a
  program holds a read-only view whose root IS the requested path — it
  cannot name its parent because no such name exists in its domain.
  Both render through `user/tty.zig` (shared with msh's builtins; the
  ps table is one function). The shell check installs the store on a
  fresh volume every run and drives `ls img`, `run ps`, `run ls
  data/smoke`, and `run nope`. ✅ **Manifests beside images, and a
  per-user store** (2026-09-03): `img/index` and msh's built-in
  name→manifest table are gone — each program's manifest sits beside it
  as `img/<name>.msh` (digest, grants, gives; init builds it from the
  unit file), a shell consults its own store (`img/` in its filesystem)
  and then the system store (a read-only `store` cap), a session gets
  the system store from the manager and its home's `img/` as its own,
  and `install NAME` copies a program into it. The login drill runs
  `ps` from the system store inside a session, installs it, and runs
  the home's copy. Residuals: the system store is the only source of
  programs; `run` arguments are 24 bytes. (2026-09-28: init prunes the
  system store of earlier builds' images before installing, since a
  disk kept across builds filled with them; a home's own store is not
  pruned — nothing knows which of its images a user still wants.)
- ✅ **Entropy: virtio-rng + getrandom/rng_seed** (done): the kernel
  carries a ChaCha8 fast-key-erasure CSPRNG (`kernel/rng.zig`) that it
  never seeds itself — hardware entropy enters only through `rng_seed`,
  gated by a new `entropy` cap held by the userspace virtio-rng driver
  (`user/rng.zig`, device id 4, the fourth virtio device class through
  the unchanged mmio/IRQ/DMA grant interface). rngd keys the pool with
  64 bytes at boot and reseeds on its own clock. `getrandom` is the one
  ambient syscall besides the counter: random bytes are authority over
  nothing, so no cap is demanded — but it is **fail-closed** (bad_state
  until the boot seed lands; no cycle-counter stand-in ever), bounded to
  256 bytes per call, and it checks that the target is user-WRITABLE
  (text and the granted blob are refused — the same fix closed a latent
  domain_list hole where a caller could point the kernel at a read-only
  page). The check's rng drill: fail-closed before any driver, driver
  seeds, probe verifies fresh bytes/argument policing/cap gating,
  reseeds land, kernel-side draws, teardown leak bar. msh has `rand`.
  Every QEMU config now carries a virtio-rng; the shell and fabric boots
  start rngd first. Not interposable (like the counter) — a domain that
  must see deterministic randomness is a future manifest option, not a
  proxy.
- ✅ **Fabric security v2: per-node identities** (done, wire v4; v1's
  shared cluster key is gone). Every node holds an Ed25519 **identity**
  and a **certificate** signed by the cluster's **root of trust**
  (`lib/fabcert.zig`: node id, identity key, authorization flags + image
  mask, serial). Joining is a **signed ephemeral Diffie-Hellman**
  handshake — hello carries the certificate and an X25519 ephemeral key,
  each side proves its identity key over a transcript of the whole
  exchange (version, ids, nonces, ephemeral keys, both certificates), and
  the session keys come from the DH secret, so identity keys only ever
  sign and sessions have forward secrecy. **No shared secret exists
  anywhere**: a node cannot impersonate another, the cluster key on each
  node is public material, and per-link authorization is the peer's
  certificate — membership gossip is believed only from peers certified
  to gossip, and a spawn request needs the spawn flag plus that image's
  bit (a typed `denied`, not a timeout). Revocation is a root-signed
  record {node, min serial}: applied where it lands (live peers below
  the bar are dropped), gossiped once through the mesh, and enforced at
  every later handshake — a compromised node is a revocable identity,
  and it returns only with a fresh key and a fresh certificate. The root
  key lives in **fabroot**, a separate key-custody service (fabric role
  3) that certifies public keys handed to it and never sees a node's
  seed; fabsvc never sees the root key; the boot driver is the out-of-
  band channel. The check's fabric drill now also proves: an imposter
  with a certificate from a different root is refused; node 3's
  certificate carries no spawn authority and its spawn is refused on
  certificate grounds; node 1 revokes node 3 mid-life, node 2 learns it
  by gossip and cuts its own link, and node 3's rejoin attempts are
  refused at the handshake. Residuals: identity seeds are handed in by
  the boot driver each boot (persisting them in `state/fabric/` on the
  encrypted volume is the evolution; the protocol does not care where
  they come from); certificates carry no expiry (no shared clock —
  revocation serials are the only clock); ML-DSA is a drop-in for the
  signatures if post-quantum ever matters here.
- ✅ **CPU budgets and time partitioning** (2026-09-02): the third
  budget the Domains decision named is built — a hierarchical
  `CpuAccount` charged from the cycle counter, a limit in permille of a
  core per period, threads parked until the period resets, overruns
  carried as debt — and the opt-in partition: a core mask reserved for
  one domain alone, refused to a second. The `cpu` drill measures a
  quarter-core domain, an unlimited sibling, and an island on core 3.
  Honest scope: a cap, not a guarantee; and a partition keeps other
  domains' code off the core, not the tick or the shared caches.
- ✅ **EL2: Moss as hypervisor** (first cut, 2026-09-02): the kernel
  boots as a VHE host when entered at EL2 (nothing else changes: E2H
  redirects every EL1-named register; PSCI conduit and timer line are
  chosen at run time; the per-core pointer moves to TPIDR_EL2), and
  `kernel/arch/aarch64/vm.zig` runs an EL1 guest in its own stage-2 world through a
  **hypervisor capability**: `vm_create` (RAM at IPA 0x40000000, mapped
  into the VMM), `vm_set`, `vm_run` — every exit (stage-2 MMIO fault
  with the decoded access, WFI, HVC, trapped SMC/PSCI, a host interrupt)
  returns to the VMM's syscall by rewriting the exception frame so its
  `eret` lands in the host resume stub. The guest gets the virtual
  counter/timer (its PPI 27 fires at the host, which masks it and
  injects a virtual interrupt through ICH_LR0) and the virtual GICv3
  CPU interface. The `vm` test: a userspace VMM (`user/vmm.zig`) loads a
  bare-metal guest (`guest/hello.zig`) from the boot archive and runs
  it — hello over a trapped UART, three timer ticks, PSCI power-off —
  nothing leaked. HVF cannot host it (Apple's nested EL2 has no VHE), so
  guests are TCG-only until real hardware.
  ✅ **The pooling story** (same day, second and third cuts): a **moss
  kernel as a guest** (`guest` test: the VMM writes it a devicetree,
  emulates a PL011 and the GICv3 distributor/redistributor as trapped
  MMIO, answers PSCI over HVC; the guest boots its own archive, runs
  root/init/a unit, powers off), then **device passthrough** and a
  **VM as a fabric node** (`vmnode` test): the machine's second NIC and
  entropy device are handed to the VMM, which presents them to the
  guest on an emulated PCIe bus (config space from the real device,
  BARs virtual and placed by the guest, only the virtio BAR shown);
  `vm_attach_device` maps the BAR into the guest's stage 2, binds the
  device's SMMU stream to **stage-2 translation through the guest's
  tables** (the guest's DMA addresses are IPAs, and nothing else is
  reachable), and routes its LPI into the guest as a virtual SPI (the
  guest sees wired INTx; MSI-X stays the host's). The guest runs the
  same joiner path a physical node does — rngd, netsvc in cluster
  mode, root of trust, fabric service — joins node 1 as node 2, and a
  remote spawn placed on it answers an RPC: one box, two pool nodes.
  A vCPU idling in WFI sleeps in the kernel on a per-VM notification
  that timer fires and device interrupts signal.
  ✅ **Several vCPUs** (same day): a VM has up to four; PSCI CPU_ON
  brings one online at the guest's entry with a `cpu_on` exit that
  tells the VMM to run it on a thread of its own, the trapped
  ICC_SGI1R write becomes SGIs pended on the targeted vCPUs, each vCPU
  has its own idle wait, vGIC state and redistributor shadow, and the
  timekeeper watches the timer deadline of every descheduled vCPU
  (whose hardware timer another vCPU may have taken). The moss guest
  boots all four cores in both VM drills. PSCI policy moved from the
  kernel to the VMM the same day (`hvc`/`smc` exits answered through
  the resume value; the kernel keeps `vm_cpu_on`), so the guest\'s
  firmware interface is a program\'s — and an x86 or RISC-V port changes
  only the exit decoder. Residuals: the GIC shadow is
  a register file with no distributor semantics (SPIs go to vCPU 0, as
  a moss guest routes them), passthrough needs MSI-X on the device (a
  wired-INTx device would need level emulation), and everything is
  TCG-only.
- ✅ **PAN as a safeguard** (2026-09-02): kernel access to user memory
  goes through `kernel/arch/aarch64/uaccess.zig` only; PAN is detected (not
  assumed), armed on every core and by every exception entry, and
  opened just inside the copy helpers, so a kernel bug that
  dereferences a user pointer elsewhere is a fault report rather than
  an exploit primitive. The `pan` drill provokes and expects the
  refusal. On ARMv8.0 the range checks stand alone, as before; on
  x86_64 the same boundary becomes SMAP.
- ✅ **Users and sessions, stage 1** (2026-09-03): user records as
  data (`conf/users/<name>.msh`: Ed25519 public key, scrypt salt and
  cost, the seed sealed under the passphrase; `lib/usercred.zig`), a
  session manager and key custodian (`usersvc`) that unseals on login
  and spawns the session as a domain under the record's budgets with a
  rw view of `home/<user>` (a new hierarchy tier) and a settings view,
  layered settings with locked keys (`lib/settings.zig`), and the
  `users` drill: refused logins, two sessions at once, homes holding
  only their owner's work, clean teardown. Same day, **console login**:
  the `login` profile puts a prompt on every console (a seat is a
  virtio-console device; units pick devices and caps of one kind by
  `index:`), and a session opened there is an init instance running the
  user's own units (or the archive's `conf/session/` template: msh with
  the home as its whole filesystem) — the `login` drill logs two users
  in over two TCP consoles at once. Then **home volumes** (stage 2): each
  user's home is its own encrypted mossfs volume in a file on the system
  volume, keyed from the unlocked identity and served by a home
  filesystem service spawned per session and destroyed with it — the
  system volume holds ciphertext only, and the drill scans it to prove
  so. Residuals: an enforced home capacity.
  ✅ **Sharing between users** (2026-09-03): a session derives a view
  of a path in its home and offers it, under a name, to one user
  through the session manager — every session now holds its own badged
  channel to the manager, so requests name their caller by badge and a
  session can only share, never open or end sessions. The other user's
  shell lists offers, accepts one (the cap comes to it) and mounts it
  as `@name`; `unshare` revokes the view at the source (a new `revoke`
  in the view protocol, allowed from the root or the deriving view;
  the slot waits for the holder's last cap to die before reuse, so a
  stale cap never aliases a later view; `derive` now answers with the
  badge). The login drill shares alice's notes with bob read-only,
  reads through the mount, is refused a write, and reads nothing after
  the withdrawal. Bug found: the manager handed every session a copy of
  its own settings and store views — one badge, one buffer on the
  service, so two sessions trampled each other's attached buffer and a
  dead session's lingered; each session gets views derived for it now.
  ✅ **The desired state, and `apply`** (2026-09-03): `conf/system.msh`
  (the archive's copy as the default, the volume's taking precedence)
  lists users — name, bootstrap passphrase, budgets, kdf cost — and the
  system settings layer; `apply` (users role 2, the first step of the
  users and login profiles, and `run apply` from the shell) makes the
  volume match it idempotently and returns its actions as a table. A
  unit file with `run: true` is a program the shell can run under its
  name (init writes its manifest, with `arg`), and `run` honors `arg`
  and a `bootfs` grant. A fresh disk boots to a multi-user system with
  no manual step; the shell drill runs apply twice. Bug found: the
  role read the archive before its entry point recorded where it was,
  and a drill step accepted the resulting "exited with code 255"
  because it matched on a digit.
  ✅ **Published services, and fabric logins** (2026-09-03): the fabric
  gained `publish{service}` (a channel cap offered to the pool under a
  ServiceId, becoming an export) and `lookup{node, service}` (a
  proxied channel to it, the same shape as a remote spawn's answer;
  wire version 5), proven in the drill by node 3 — no spawn authority
  — reaching node 1's published calc. The session manager publishes
  itself, and a login for a user without a local record fetches it
  from a live member 24 bytes a chunk (nothing but words cross), caches
  it, and unseals locally; the home is born on the node of the session.
  A system boot is node-parameterized now (`node: boot` in a unit takes
  `node=N` from the boot arguments through root to init; `certify.seeds`
  dials the seeds once certified), and the `flogin` drill boots two
  system profiles on one segment, each with a disk, and logs alice in
  on node 2 with her record on node 1.
- ✅ **The gate hardened** (2026-09-03): the check runs the kernel-heavy
  drills a second time under a **ReleaseSafe kernel** (`+rs` rows), has
  a soak mode (`-Dsoak=N`) and a filter (`-Donly=a,b`). The first
  optimized boot found a bug the Debug kernel had hidden for the
  project's whole life: a non-volatile `mrs daif` reordered past its
  `msr daifset`, so every unlock restored interrupts masked and core 0
  never took an interrupt again (DESIGN "Zig conventions"). Every read
  of mutable CPU state is `asm volatile` now; all 22 drills pass
  optimized. The new rows and the soak then found four teardown bugs
  in a day (DESIGN "Users and sessions", "Domains"): a dead domain's
  slot reused under a live ctl cap, the reaper reading a slot after
  freeing it (stealing a fresh domain's death watch), a killed thread
  reaped mid-syscall (kills now wait for a safe point), and a dying
  sleeper freed without being counted — and, closed by design, the
  reaper reclaiming a cap table another core was still walking in
  `destroy` (a domain is drained only once nobody is inside it). Drills
  hang loudly now — 60s
  without shutdown dumps every thread, domain, notification and a
  lock-free trace ring of lifecycle events, then panics.
- ✅ **Client death per badge, and unmap** (2026-09-03): a service
  serving many badged clients on one channel now hears of each one's
  death — a badge is refcounted on its own, and `recv` reports the
  last cap's death as `client_dead` with the badge — and `shm_unmap`
  lets it release the client's buffer (the domain's window is a
  first-fit table, kernel copies pin it and their range checks consult
  it). fssvc and netsvc free the view, its buffer and, for netsvc, its
  sockets; the fabric frees the session slot. The fs drill runs a
  hundred clients through one domain and holds two dozen to the grave;
  the kernel IPC test proves the reporting, including the wake of a
  server parked in recv. Closes the residual that had the shm pool
  raised to 64 as a stopgap: sessions no longer drain it. Bug found on
  the way (DESIGN "Locking"): a thread exiting on its own core while
  its domain was destroyed from another hit an `unreachable` in thread
  teardown; `destroy` now claims a domain atomically and teardown
  tolerates a thread that died under it.
- ✅ **PCI enumeration out of the kernel** (2026-09-02): the kernel
  mints window capabilities (ECAM, MMIO) from the devicetree and keeps
  the device table, ITS routing and SMMU binding; a userspace `pcisvc`
  walks the bus, places BARs, programs MSI-X and registers endpoints
  through `device_register`. Root runs it before init; the kernel's
  drills spawn it to fill the table; the moss guest runs it against
  the VMM's emulated bus. The trusted kernel is ~250 lines smaller.
- ✅ **Developer shell and tooling** (done): **msh**, an interactive shell
  over a new virtio-console driver (moss's third virtio device class),
  holding exactly the caps a console needs — console channel, fs view,
  init front channel, spawner. The mossctl functionality is typed-IPC
  builtins: `ps`/`mem` via new spawner-gated kernel introspection
  syscalls (domain_list fills typed DomainRec records straight from the
  ledger — state, threads, kobj/user budgets; sysinfo reports pmem,
  cores, uptime; spawn authority is the gate on seeing the tree),
  `svc`/`start`/`stop` via init's extended protocol (deliberate stops
  are not restarted), and ls/cat/write/mkdir/rm/mv/ln/readlink/stat/
  df/sync over the ordinary fs view protocol. `zig build run-shell`
  boots it interactively (your terminal is the machine; kernel log in a
  file); the check's shell spec drives a real scripted session over a
  socket chardev and holds the usual leak bar. No text scraping
  anywhere — text exists only where a human reads it.
- ✅ **mossfs v2 — a filesystem you can trust** (done): replaced the
  Phase 9 teaching filesystem behind the same view-cap protocol, as a
  service swap with no migration. As built (`user/mossfs.zig` +
  `user/fs.zig`, design in DESIGN.md): CoW block tree, xxhash64-checked
  block pointers verified on every read, transaction groups committed via
  8 rotating full-slot-checksummed superblocks (FLUSH-bracketed), 128B
  dnodes in a CoW objmap (nlink reserved — hardlinks deferred for the
  view-exclusivity design pass), symlinks resolved relative to their
  containing directory under view rules, allocation groups with per-group
  CoW bitmaps + free-count table (mount cost independent of volume size),
  async deleting-set for TB-scale delete/truncate with bounded per-txg
  drain, quarantined frees, batched txg durability + explicit sync,
  delete/rename/truncate/stat/symlink/readlink/O_EXCL in the protocol,
  volatile/ cleared at mount, ENOSPC headroom reserve. The core is a pure
  std-only library; `zig build test` runs crash-injection sweeps (every
  cut point + torn final writes), corruption flips, superblock-election
  and model-based randomized-op tests against it on the host. Scoping
  notes: torn-write detection-only (CoW makes them harmless);
  cross-parent directory rename refused (no ancestry walk yet). ✅
  **Hashed directories** (done, format v4; a v3 volume mounts unchanged
  and is written as v4): a directory that fits one block stays a linear
  array in insertion order; the first entry that would not fit converts
  it to extendible hashing over the name's xxhash64 — a header block
  with a table of bucket block numbers indexed by the hash's top bits,
  63-entry buckets that split on their next bit (doubling the table
  when needed), all ordinary blocks of the directory object so CoW,
  checksums, and txg commits cover them. Lookup is one hash, one table
  read, one bucket scan; listing order is bucket order past one block.
  Host tests: 700 entries through several splits with removals and a
  remount, a crash-injection sweep across the conversion on plaintext
  and encrypted volumes (every cut leaves the old or the new directory,
  never a torn table), and the randomized model with a root directory
  that outgrows a block. Limit: 512 buckets (~32K entries; a two-level
  table is the next step). Hardlinks remain deferred: they let one
  file appear under two views, which the view-exclusivity design has
  to answer first.
- ✅ **mossfs v3 — compression + encryption** (done): format rev on v2, no
  migration. Per-block LZ4 (data blocks; stored only when it saves ≥1
  sector) over sector-granular allocation (bitmap bit =
  sector; metadata takes one full free byte; a data run stayed inside
  a byte until format v5, 2026-12-04, and now starts where the last
  one ended; the free counter counts free bytes so the ENOSPC reserve
  survives fragmentation; frees and quarantine are range-aware).
  FS-native AES-256-XTS encryption (tweak = absolute sector): object
  data, indirect blocks, and the objmap are ciphertext; superblocks,
  group table, and bitmaps stay plaintext so mount/allocation are
  keyless. Encrypted blocks use keyed SipHash-2-4 MACs as their csums;
  the SB carries a keyed MAC verified at set_key (wrong keys fail there,
  cleanly; SB splices are caught). Keys: 256-bit master → HKDF → XTS +
  MAC keys, delivered badge-0-only via FsReq.set_key before
  FsReq.attach_disk; background work (drain/commit/volatile-clearing) is
  key-gated; auto-format only on an all-zero SB region (garbage disks are
  never wiped — degraded bootfs-only serving instead). lib/lz4 + lib/xts
  are the first `lib/` static modules (OpenSSL-cross-validated vectors).
  Documented residuals: ≤8-txg rollback via SB-slot zeroing (no external
  anti-rollback state), 64-bit MAC tags (format constraint), plaintext
  allocation metadata leaks fill/churn patterns, software AES until
  FP/SIMD lands.
- ✅ **FP/SIMD context switching + hardware crypto** (done): CPACR_EL1
  FPEN opened in trap.init (every core); the scheduler eagerly
  saves/restores per-thread v0-v31 + fpsr/fpcr for user threads only
  (528B in Thread, zero-initialized so a fresh thread can never see
  another domain's vector registers); the kernel remains FP-free by
  build flags, its only vector instructions the hand-written stubs.
  Userspace builds with NEON + AES features → std.crypto takes the
  armcrypto path, and lib/xts runs the AES cores 8-wide (XTS blocks are
  independent) with word-wise GF doubling: host XTS 1.5→2.3 GB/s (hw),
  and encrypted-random whole-stack throughput rose 3.7-4.5x on HVF
  (13.4/18.6 MB/s w/r). Correctness is pinned by an adversarial probe in
  the ipc test: both processes stamp all 32 vector registers with
  distinct patterns around blocking syscalls and verify bit-exact
  survival across context switches. Remaining whole-stack ceiling is
  the 2KB view-buffer protocol chunking (tracked below).

---

## Invariants (never break, regardless of phase)

1. No ambient authority: a blank process can do nothing; all power arrives via caps in a manifest.
2. No kernel-level global namespaces; discovery is a userspace protocol over caps.
3. No channel bypass: every service interaction is interposable.
4. Message semantics never assume shared memory or a shared clock.
5. Channel death is always observable.
6. Handles are generational; identity never leaks kernel internals.
7. Domain teardown is total and transitive.
8. Per-core kernel structures; nothing may assume a single core.
9. W^X, NX, per-domain address spaces — unconditionally.
10. One `build.zig`; the Zig version stays pinned and bumps are deliberate commits.
11. The kernel is never in a device's data path. A device has one owner and it is a userspace driver; the kernel's part ends at the capability (its registers mapped, its interrupt as a notification, its DMA granted). No syscall performs device I/O on a caller's behalf. The kernel drives hardware itself only where nothing can be delegated — the interrupt controller, the timer, the MMU, the IOMMU — and its own boot and panic console, which it gives up the moment a driver claims the device.
