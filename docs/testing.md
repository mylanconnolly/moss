# The test gate and how to debug a failure

## In one breath

Before a change lands, one command boots the whole operating system
once per drill inside an emulator, each boot running one drill —
scheduling under load, a filesystem on a real disk image, two users
logging in over two consoles, three machines forming a cluster — and
each drill ends by printing a pass line and switching the machine off.
The kernel also checks its own books at the end of every drill: not one
byte of memory may be unaccounted for. If a drill hangs instead of
finishing, the kernel prints everything it knows about every thread
and domain, then fails loudly, so that a hang is evidence rather than a
silence. The same command can repeat a drill ten times to catch a bug
that shows one time in four, and can boot the kernel in its optimized
build, where the compiler's reordering exposes races the plain build
hides.

## How it works

### The pipeline

`zig build check` builds one kernel per drill — the same source with a
different `-D<name>-test` option compiled in — and hands the runner
(`tools/runner.zig`) a list of *label, kernel image* pairs. For each
one the runner starts QEMU with the machine configuration the drill
needs (a scratch disk, a user-mode network, a cluster of nodes, console
sockets), points the serial port at a log file, and watches that file.
The `net` drill also needs `openssl` on the host's PATH (LibreSSL's or
OpenSSL's): the runner serves TLS with it at `127.0.0.1:31910` for the
script's `https` steps. Drills run several at a time (`-Djobs=N`,
default half the cores idle as the run starts, 3 to 8): each worker thread is a
*port slot*, slot 0 with the historical ports (31901..31914) and slot s
adding s×20, so concurrent drills never share a host port, log, disk
or screenshot. The two ports the *guest* dials (the TLS server at
31910, the locale fixture at 31912) cannot move with the slot, so the
`net` and `localeupd` drills serialize behind a mutex instead.

```mermaid
flowchart LR
  B["zig build check"] --> V["one kernel per drill\n(77 Debug + 6 ReleaseSafe, built in parallel)"]
  B --> H["host unit tests\n(zig build test)"]
  V --> R["tools/runner.zig\nlabel + kernel.bin pairs"]
  R --> Q["QEMU per drill\nmachine config by kind:\nplain · blk · net · cluster · shell · vmnode · login"]
  Q --> L["serial log\nzig-out/check/label-1.log"]
  L --> W{"watch, every 100 ms"}
  W -- "PASS marker + extras" --> OK["[ ok ] label  seconds"]
  W -- "KERNEL PANIC or ': FAIL'" --> F["[FAIL] label: why\n+ the log's last 15 lines"]
  W -- "timeout (90 s default)" --> F
  OK --> S["check: all N OS tests passed"]
  F --> S2["check: K of N FAILED\nexit 1"]
```

The verdict is textual. A drill passes when its pass marker
(`<name>-test: PASS …`) and any extra markers the spec requires appear
in the log; it fails the moment `KERNEL PANIC` or `: FAIL` appears, or
when its timeout lapses. Three drills — `panic`, `fault`, `pan` — exist
to prove the failure paths themselves, so for them a panic *is* the
pass marker.

Drills terminate themselves: the kernel driver prints the pass line and
calls PSCI `SYSTEM_OFF`, so QEMU exits and the normal case is a clean
run of a few seconds. The runner also runs the host unit tests
(`zig build test`) as part of the same step.

### The leak bar

Every drill that tears domains down ends with the same bookkeeping.
Before spawning anything the driver records the free page count; after
everything has exited it records it again. The two must be
byte-identical, and the shared-buffer account must be at zero. If not,
the kernel prints every still-active shared buffer with its page count,
reference count and creating domain (`ipc.dumpShms`), then the trace
ring, then panics with the delta. The system drills — those that boot
root and init from unit files — also require root's exit code to be 0.

### What the core drills prove

| Drill | Proves | Kind |
|---|---|---|
| `panic` | The panic handler prints and halts (a panic is the pass) | plain |
| `fault` | A kernel fault is decoded and reported with its address | plain |
| `pan` | A syscall touching user memory outside a copy window is refused by PAN | plain |
| `sched` | SMP scheduling: pinned and migrating threads under load | plain |
| `cpu` | CPU budgets and partitions: a quarter-core domain throttled, an unlimited sibling, a core reserved for one domain, a second reservation refused | plain |
| `domain` | Spawn, revoke, leak check; a blank domain has no authority; committed memory (`memprobe`): commit and decommit round trips balanced up the account chain, refusals by account and by frames, a touch of memory given back killed or reported to a supervisor, threads racing a decommit | plain |
| `ipc` | Typed RPC, cap grants, fault-as-message, peer death, in-transit caps released, client identities reported dead, a call/reply benchmark | plain |
| `init` | Userspace root and init: lazy activation, supervised restart, re-wiring | plain |
| `sandbox` | An interposition proxy, nested domains, one-call subtree revocation | plain |
| `flap` | Restart-budget exhaustion escalates up the supervision tree | plain |
| `blk` | The userspace virtio-blk driver over sync channels and async rings, raced | blk |
| `smmu` | Every DMA translated by the SMMUv3; a rogue driver's DMA into a kernel page refused and recorded | blk |
| `vm` | A userspace VMM runs a bare-metal EL1 guest: trapped MMIO, injected timer ticks, PSCI power-off | plain |
| `guest` | A moss kernel as a guest of moss boots its own userspace and powers off | plain |
| `vmnode` | A moss guest with a passed-through NIC joins the fabric as node 2 and takes a remote spawn | vmnode |
| `fs` | Namespace views on real storage; persistence across a second boot; a hundred views reclaimed on client death | blk, two boots |
| `net` | Dual-stack TCP through the userspace network service; allowlist views; a script speaking TCP and HTTP with sockets as values, serving pages the runner fetches through a port forward; packets kept in `zig-out/check/net.pcap` | net |
| `web` | The web fixture servers (`mshrun` serving `boot/web/` plain on 8080 and over TLS on 8443 as `www.moss.test`) answer a script's `fetch`, verified against the assets roots; a missing page is a 404; `web-render` loads the front page in a page domain and hands back its document | web |
| `browser` | The desktop's Web app: signed in as alice, launched from the dock, its first tab loads the fixture over loopback TLS in a page domain and the heading's colour is in the page's rect of a screendump; a second tab is typed a URL for a page painting a fake address bar, which stays inside the page's rect while the real bar above is untouched; a form filled from the keyboard (Tab, typing, Space) and submitted with exactly the expected query; the page bookmarked, a word found, zoom and the Site panel; a page with a web font and four pictures (PNG, baseline and progressive JPEG, GIF) whose colours are counted in a screendump and whose paragraph the page says is set in the web face; a page styled only by a linked sheet and the sheet it imports, both fetched through the broker, its swatch and paragraph colours counted; HTTPS first: a schemeless address and an http redirect to the default port end on https, a site whose https fails TLS (`plain.moss.test`, the wrong certificate) loads over http with the log line and the window's words, a second visit pays no second try, and an `http://` typed out loads as written; a download saved through the picker under the typed name; the tab closed (its domain reaped), the window quit, the session logged out; the leak bar | web |
| `webpage` | Page domains: a native host (`webpagecli`) spawns `webpage` domains holding one badged channel and the buffers it grants, brokers their fetches over its own network view, and drives them — load and paint (the heading's colour is found in the pixels), scroll, hover to find the link, click through, dump the document; a second page sent after a 23.8 MB resource dies of its 20 MB arena while the first still scrolls; every buffer and domain is released (the leak bar) | web |
| `rng` | The userspace virtio-rng driver seeds the kernel pool; `getrandom` fail-closed and policed | plain |
| `fabric` | Three nodes: per-node identities, join, gossip, placement, a node's death and rejoin, an imposter refused, spawn authorization, revocation | cluster |
| `shell` | A scripted msh session over a console socket: pipelines, the language (closures, `match`, results, modules), redirection, scripts, `run` (including `mshrun`, a script as a program, and the `script-hello` unit at boot); identity born on the first boot and restored on the second | shell, two boots |
| `users` | Users as keys, sessions as domains, homes as encrypted volumes; two sessions at once; work persisting across logins; a locked setting | blk |
| `login` | Two users at two consoles at once, each session an init instance with msh on its home; `run` from the system store, `install` into the home's own; a share offered, accepted, read through, refused a write, and withdrawn; seats freed | login |
| `flogin` (also: a script on node 2 runs three pipeline stages on node 1 through the bulk transport; prints the remote home's write, warm-read and cold-read times) | Fabric login and the one home: node 1 applies the users and publishes its session manager, node 2 (a fresh disk, a console) joins and alice logs in there — her record fetched, her home leased on node 1 and mounted on node 2 through the bulk transport, a file written; then node 2's disk is wiped, both boot again, and the file is still there | flogin (two QEMUs on one segment, two boots) |

`serial` (aarch64 only, and again as `serial+gicv2`) is the machine as
a bare board presents it: msh on the platform's UART through the
userspace PL011 driver, mossfs on the memory disk, no virtio device in
use. The runner types on QEMU's serial port (a TCP chardev that also
writes the drill's log).

Seven boot again with 6 GB of RAM, on both ports — the `+6g` rows:
`sched`, `domain`, `blk`, `fs`, `net`, `gui`, `guest`. The frame
allocator hands out memory above 4 GB first once the kernel's page
tables are live, so in these rows page tables, kernel objects, user
pages and DMA buffers sit above 4 GB, as on real machines and never in
a 512 MB drill. (On x86_64 it also moves the PCI window onto the
display adapter's firmware-assigned BAR, which is how a BAR-placement
bug was found.)

On aarch64, six boot again on a GICv2 machine (`gic-version=2`) — the
`+gicv2` rows: `sched`, `ipc`, `blk`, `fs`, `net`, `gui`. That is the
interrupt controller the Raspberry Pi 5 has, with devices on INTx (no
ITS); no other row executes that driver. `-Donly=blk+gicv2` runs one.

Six of them boot a second time under a ReleaseSafe kernel — the `+rs`
rows: `sched`, `domain`, `ipc`, `sandbox`, `fs`, `users`. These are the
drills that exercise the scheduler, IPC and teardown hardest, and the
optimizer reorders and merges what a Debug build leaves in source
order, so a data race or a non-volatile register read shows up there
and nowhere else. The first optimized boot ever run found exactly such
a bug: the lock's read of the interrupt mask had been scheduled after
the instruction that set it, so every unlock left interrupts masked and
core 0 never took an interrupt again.

### Drills as unit files

Most drills are not kernel code at all. The kernel driver for `fs`,
`net`, `users`, `login`, `shell` and `blk` is one function
(`systemDrill`): spawn root under a boot *profile*, wait for the system
to shut itself down, hold the leak bar. Everything else is unit files
under `boot/conf/units/`: a unit lists the profiles it is eager under,
a drill step is a `oneshot` unit whose exit 0 starts the units that
wait `after:` it, a non-zero exit takes the system down with that code,
and the last step is `essential` so its exit ends the boot.

### The runner's flow per drill

```mermaid
flowchart TD
  A["label, kernel.bin"] --> O{"--only given and\nlabel not listed?"}
  O -- yes --> SKIP["skip"]
  O -- no --> N["run 1 of N (N = --repeat, default 1)"]
  N --> K{"kind"}
  K -- "blk / plain / net / vmnode" --> R1["make a fresh 16 MB disk if blk\nboot, watch the log"]
  K -- "shell / login" --> R2["fresh disk, console sockets,\ndrive a scripted session step by step"]
  K -- "cluster" --> R3["four QEMUs on a socket hub;\nrelaunch node 2 when node 1 logs its death"]
  R1 --> P{"pass?"}
  R2 --> P
  R3 --> P
  P -- "yes, and a second boot is specified" --> R1b["boot again on the same disk\n(persistence markers)"]
  R1b --> P2{"pass?"}
  P2 -- yes --> MORE{"runs left?"}
  P -- yes --> MORE
  MORE -- yes --> N
  MORE -- no --> OK["[ ok ] label  total-seconds  xN"]
  P -- no --> FAIL["[FAIL] label: why\nfailed on run k of N\nlog kept as label-failed.log"]
  P2 -- no --> FAIL
```

`MOSS_KEEP_DISK=1` in the environment makes the runner keep a drill's
scratch disk when one exists instead of creating it fresh — for running
a drill against a disk with history (a `run-gui` disk copied to
`zig-out/check/<drill>.img`), which is how a sign-in that failed only on
an old volume was reproduced.
`-Dsoak=N` becomes `--repeat N`: the runner runs each drill N times and
stops that drill at its first failure (the repeats of one label run back
to back in one worker). `-Djobs=N` becomes `--jobs N`, the number of
drills in flight; `-Djobs=1` is the sequential mode — use it when hunting
a hang, so contention is not a factor in what the dump shows.
`-Dcopies=K` becomes `--copies K`: the runner starts itself K times,
each in a directory of its own (`zig-out/soak/0` … with links to
everything but `zig-out/check`) and with ports of its own, so the
repeats of one drill run side by side; `-Dlane=N` is one such copy,
for a second check beside another (`tools/gate.sh` runs the x86_64
drills that way while the aarch64 ones run). The two drills whose
guest dials a fixed host port (`net`, `locale`) take turns across
lanes and must not be run as copies. `-Donly=a,b` becomes `--only`
(and leaves out the host tests, which otherwise run before the
drills; `-Dhost-tests=false` leaves them out of a whole run):
labels not listed are skipped, and a bare name matches both its Debug
and its `+rs` row. On any failure the runner copies the run's log to
`<label>-failed.log`, which no later run overwrites — a failure that
took ten runs to show is not worth losing to an eager rerun.

### The hang watchdog

A drill that neither passes nor fails used to be a runner timeout on a
silent log. Now every system drill has a deadline: 60 seconds without
the system shutting down, and the kernel prints its whole state, then
panics.

```mermaid
flowchart TD
  W["system drill waiting for root to exit\n(polls every 200 ms)"] --> T{"60 s elapsed?"}
  T -- no --> W
  T -- yes --> D1["sched.debugDump\nevery thread: state, what it blocks on,\nrequest word, badge, wake tick, core"]
  D1 --> D2["domain.debugDump\nevery domain: state, live threads,\nctl refs, parent, exit code"]
  D2 --> D3["ipc.debugDumpNotifications\nevery notification: bits, refs, waiter, bound thread;\nevery channel: refs, open sides, pending calls, deaths"]
  D3 --> D4["irq.debugDump\nevery bound line: enabled, pending, active, target"]
  D4 --> D5["trace.dump\nthe last 1024 lifecycle events, oldest first"]
  D5 --> X["KERNEL PANIC: name-test: HANG"]
```

Reading the dumps, in the order that has paid off:

- **A caller parked on `chan#N` while the server of `chan#N` sits in
  recv** is a dropped reply: the server took a call and went back to
  waiting without answering it.
- **A domain `dying` with `threads_alive` above zero and no thread of
  that name** is a lost reap: a thread died without being counted.
- **A manager sleeping in a poll of a domain that is not in the list**
  was the slot-reuse bug: the domain it watched had been recycled.
- **A notification with bits latched under a bound thread that is
  parked elsewhere** is a signal nobody consumed.
- **The trace ring** answers "how did it get here": a `destroy` with no
  `reaper_signal` after it, a `signal` whose path was 3 (bound thread
  not interrupted), a `spawn` reporting no watcher.

### The trace ring

`kernel/trace.zig` is a ring of 1024 events, each a tag, two words, the
tick and the name of the thread that recorded it, written with one
atomic increment and no lock or log line. It records domain lifecycle
— `spawn`, `destroy`, the reaper's `reaper_signal` and `no_watcher`,
`domain_stat` answers — and every notification `signal` with the path
it took (nobody waiting, woke a waiter, interrupted a bound recv, or
latched because the bound thread was not in recv). It is printed only
by the hang watchdog and by the leak-bar failure. Its reason to exist:
logging inside a race's window moves the race — forty runs with a log
line in the suspect path never reproduced a hang that the ring caught
on the second try. When a dump shows the end state but not the path to
it, add a `trace.record` at the suspect step.

## In detail

- **Building.** The kernel follows `-Doptimize` (Debug by default);
  user programs build ReleaseSafe by default, overridable with
  `-Duser-optimize`. Each check variant is `kernel/main.zig` compiled
  with exactly one `<name>_test` option true; the `+rs` variants are the
  same with `.ReleaseSafe`. Labels name the log and disk files, so the
  two passes never share them: `zig-out/check/<label>-1.log`,
  `<label>-2.log` for a second boot, `<label>.img` for the disk, and
  `<label>-node1.log` through `-node9.log` for the cluster.
- **Machine.** Every QEMU is `virt` with GICv3, an SMMUv3, EL2
  virtualization enabled, a Cortex-A76, 4 cores, 512 MB, a virtio-rng
  device, and no display; the serial port is a file. Disks are 16 MB
  sparse images created fresh per run; `blk` kinds attach one, `net`
  adds a user-mode NIC with a guest-forwarded echo at 10.0.2.100:9000,
  `shell` and `login` add virtio-serial consoles on TCP sockets the
  runner drives, `vmnode` adds a second NIC and entropy device for the
  guest, and `cluster` starts node 1 hosting a hub of socket listeners
  plus nodes 2, 3 and the imposter node 9.
- **Timeouts.** 90 seconds by default; 120 for `shell` and `login`, 150
  for `fabric`, 180 for `vmnode`. The log is polled every 100 ms and
  read up to 1 MB.
- **Markers.** `pass` is required; `extra` is required on the first
  boot only; `always_extra` on every boot; `second_run_extra` replaces
  `extra` on the second boot of a two-boot drill (`fs` and `shell`).
- **Scripted consoles.** The shell and login drills connect to the
  console sockets, wait for the prompt, send a line, and require an
  expected substring in the reply before the next prompt; the scripts
  live in the runner (`shell_script`, `login_script`).
- **The cluster.** Node 2 boots with `drill=1` and powers itself off;
  the runner waits up to 60 seconds of polls for node 1 to log the
  death, then relaunches node 2 so the rejoin path runs on every check.
- **Host unit tests.** `zig build test` runs four test binaries: the
  shared ABI (handles, message codecs, rings, the boot archive), the
  devicetree parser, the `lib/` modules (lz4, xts, fabric certificates,
  user credentials, layered settings, the msh language, the web
  libraries against their vendored corpora with pass counts printed
  and floors asserted, and the layout engine's reftests — pairs of
  pages under `tools/testdata/web/reftests` that must paint the same
  pixels on the fixed test fonts, Acid1 among them; the image decoders
  against `tools/testdata/images`, a corpus `tools/mkimages.sh` writes
  with ImageMagick beside its raw RGBA references), and the full
  mossfs suite including both crash-injection sweeps.
  `zig test lib/mshl.zig` alone runs in about a second and is the loop
  for shell-language work.
- **Benchmarks.** `zig build bench` runs the primitives and the mossfs
  core over a RAM device in ReleaseFast with native AES; `bench-soft`
  strips the CPU's AES feature. The numbers live in DESIGN.md; the `fs`
  drill also logs whole-stack throughput lines on every run.
- **Interactive boots.** `zig build run` (TCG), `run-hvf` (Apple
  Silicon acceleration), `run-blk` (a scratch disk), `run-net`,
  `run-cluster`, `run-shell` (your terminal is msh; the kernel log goes
  to `zig-out/shell-kernel.log`; `exit` powers off), and `run-login`
  (a login prompt on your terminal and another on TCP port 31905).
  Unit-file drills need their profile passed as a boot argument; the
  runner does this itself.
- **One drill by hand.** `zig build -D<name>-test`, then
  `zig-out/bin/moss-check <name> zig-out/bin/moss-kernel.bin`; the
  runner is installed beside the kernel.
- **Watchdog arithmetic.** The wait loop sleeps 2 ticks (200 ms) per
  iteration and fires past 600 ticks; ticks are 100 ms.

### Debugging: which tool for which symptom

```mermaid
flowchart TD
  S["a drill failed"] --> Q{"what does the log end with?"}
  Q -- "KERNEL PANIC: …-test: HANG" --> H["read the dumps top to bottom:\nthreads, domains, notifications and channels, IRQs, trace ring"]
  Q -- "pmem delta / shm bytes" --> LK["the leak bar: read ipc.dumpShms —\nwhose buffer, how many refs, is the creator dead?\nthen the trace ring for its last act"]
  Q -- "!! EXCEPTION: … esr far elr" --> FD["the fault dump: esr class is decoded,\nfar is the bad address, elr the code —\nobjdump -d the variant's .elf and search"]
  Q -- "silent, then a runner timeout" --> SI["is a core taking interrupts at all?\nqemu -d int -D file: exceptions per CPU"]
  Q -- "a marker missing, nothing wrong" --> MK["read the spec's markers in tools/runner.zig;\ndid the drill's log line change?"]
  Q -- "stale behavior" --> ST["a failed build leaves the previous kernel:\ncheck the build succeeded"]
  H --> SOAK["intermittent? -Dsoak=N on -Donly=label;\nthe failing log is kept as label-failed.log"]
  LK --> SOAK
  SI --> SOAK
  FD --> NET{"networking?"}
  NET -- yes --> PC["-object filter-dump per netdev: a pcap;\ntcpdump -r it (frames after the handshake are sealed)"]
```

Recipes that have paid off, from HACKING.md:

- **The fault dump** prints the decoded exception class, the faulting
  address, the program counter and the top of the current thread's
  stack. A stack pointer below the thread's stack, or a status-register
  value where data should be, is a stack overflow; a Debug kernel spends
  over a kilobyte of stack per formatted log line.
- **Symbolizing an address** uses the variant's ELF, kept beside its
  binary: `objdump -d -l --start-address=… --stop-address=…` on
  `moss-check-<label>.elf` prints source lines.
- **Per-CPU exceptions.** QEMU's `-d int -D file` lists every exception
  with its CPU; one core taking none while the others tick is how the
  interrupt-mask bug above was found.
- **Packets.** `-object filter-dump,id=d0,netdev=n0,file=x.pcap` gives
  a pcap per NIC; fabric frames after the handshake are ciphertext, so
  log on the service side of the seal instead.
- **Device models explain themselves.** `-d guest_errors,unimp` shows
  the SMMU's refusals; `-trace 'smmuv3_*'` shows every translation.
- **A failed build leaves the previous kernel in `zig-out`.** Stale
  behavior means the build did not succeed.

### The habits

Every feature ends with the gate green, the design notes updated with
what was built and the lessons paid for, and one commit that tells the
story including the bugs found on the way. Tests are self-terminating
and panics are failures. Leak checks are part of every teardown test.
Verify in QEMU rather than reason from memory.

## Known limits and bugs

- Every log line starts with a clock stamp (`03:14:22.123 [init] …`, or
  `+1.234` seconds since boot before the time is known). The runner's
  `readLog` strips stamps before matching, so markers name what was
  said, not when; a `grep` on a kept log sees them. A guest's console
  line carries two — the host VMM's, then the guest's own after
  `guest| ` — and both go (`stripLine`'s unit test pins the cases).
- Known flaky: the `users` drill's leak bar failed once on 2026-09-04
  (one 8-page buffer with one reference after the last session's
  teardown) and passed three soaks after. A failed gate that names
  `users` alone with that signature is this, not the change under
  test — rerun it, and note it on the roadmap's entry if it repeats.
- Drills within a gate run in parallel using separate port slots.
  Two gate processes still share ports and `zig-out/check`, so run
  architecture gates sequentially and preserve the first one's logs
  before the second. Duration depends on architecture, acceleration,
  and whether the build cache is warm.
- The runner is host-portable Zig (`std.Io` streams, no libc): it
  first ran on Linux on 2026-09-04, when its `std.c` socket calls,
  linked implicitly only on macOS, were replaced. `run-hvf` exists only
  on Apple Silicon; `run-login`'s second seat needs a `nc` (or any
  TCP client) on the host.
- `--arch x86_64` (what `zig build -Darch=x86_64 check` passes) boots
  each drill through OVMF and Limine instead of `-kernel`: a directory
  per drill under `zig-out/check/esp-<name>/` holds `BOOTX64.EFI`, the
  kernel ELF and a `limine.conf` with the drill's boot arguments, and
  QEMU presents it as a FAT volume on virtio-blk; OVMF's variable store
  is a scratch copy per drill (per node, for the multi-node drills,
  each labelled `<name>-nodeN`), and every boot carries
  `intel-iommu,scalable-mode=on,fsts=on` ahead of its devices. That
  needs QEMU 11 or newer: an older QEMU does not know the properties
  and exits before the guest runs, so every drill fails with an empty
  serial log.
  The same 83 rows run there, with the port's own fault-dump and
  DMA-refusal markers, under KVM when the host has it; `--tcg` (build:
  `-Dtcg`) leaves KVM out, which is how the gate runs on a host of
  another architecture.
- On AMD64, firmware VGA is a second display alongside virtio-gpu.
  The runner explicitly captures `moss-gpu` through QMP. A 1280x800
  capture while the compositor logs 1280x1024 is evidence of selecting
  the firmware display, not a layout failure.
- Reproduction of a timing race depends on host conditions: several
  teardown races showed only on the first run after a build, with a
  fresh disk image, and never under added logging. The soak and the
  trace ring exist for that; there is no deterministic replay.
- The hang watchdog exists only in the system drills (`systemDrill`);
  the kernel-driven drills (`ipc`, `sched`, `vm` and the rest) rely on
  the runner's timeout and print no dumps on a hang.
- `-Dsoak` (and `-Dcopies`) repeats a whole drill; there is no way to repeat one step
  inside it.
- Host unit tests cover the pure libraries and the ABI, not the kernel:
  kernel code is tested only under QEMU.
- The hypervisor drills (`vm`, `guest`, `vmnode`) run only under TCG;
  Apple's Hypervisor.framework offers no nested EL2 with VHE.
- The trace ring holds the newest 1024 events; a long-running boot
  overwrites the oldest, and the noisy events (doorbell waits) were
  removed from it for that reason.

## Dig deeper

- HACKING.md — "Build & run", "Debugging techniques that have paid off",
  and "An OS test" under "Adding things".
- DESIGN.md — "The gate (as built)" under Developer tooling; the
  "Locking" lessons and "Users and sessions" for the races the gate
  found; "Zig conventions" for the non-volatile register read.
- Source — `tools/runner.zig` (specs, kinds, scripts, verdicts),
  `build.zig` (the check section: variants, `+rs` rows, `soak`, `only`),
  `kernel/main.zig` (`systemDrill` and the kernel-driven test workers),
  `kernel/trace.zig`, and the dump helpers in `kernel/sched.zig`,
  `kernel/domain.zig`, `kernel/ipc.zig`, `kernel/irq.zig`.
