# moss — session orientation

Clean-slate capability-based microkernel OS in Zig (0.16.0, pinned via
mise), aarch64 on QEMU virt. Phases 0–11 of ROADMAP.md are complete and
tested; ROADMAP.md's "Open" list (under Phase 12 and beyond) is the
frontier — every unstarted arc and every residual, kept current; the
"Landed" entries below it are the story, not a plan.

## Commands

- `zig build check` — THE gate: every drill in build.zig's `variants`
  list under QEMU (86 today, `noticeprefs`, `noticehub`, `noticefab` and `noticetime` on the notices kernel, `gfx` on the guishell kernel, `flipfake` and `flipbare` on the gui kernel and `trial` on the update kernel), 6 of them again under a ReleaseSafe kernel
  (`+rs` rows), 7 with 6 GB of RAM (`+6g` rows) and, on aarch64, 6 on
  a GICv2 machine (`+gicv2` rows), + host unit tests; drills run 3 at a time on the M3
  (`-Djobs=N`, default cores/4), ~2 min; the net drill needs `openssl`
  on PATH. Run before every commit. Failure logs: `zig-out/check/*.log`.
  `-Donly=a,b+rs` for a subset (which skips the host tests: 5 s for one
  drill, not 45), `-Dsoak=N` to repeat, `-Dcopies=K` to run the whole
  selection K times at once (a flaky hunt: `-Donly=x -Dsoak=10
  -Dcopies=6` is sixty runs in the time of ten; logs in
  `zig-out/soak/K/zig-out/check`), `-Djobs=1` to take contention out
  of a hang before reading its dump. `tools/gate.sh` is the whole gate
  with both architectures side by side, ~3.5 min: use it before a
  commit.
  `-Dhvf` runs it under Hypervisor.framework (10-20x faster; skips the
  four EL2 drills) — not the gate, but the speed a user sees; `run-gui
  -Dhvf` likewise.
- `zig build test` — host unit tests only (shared ABI, dt parser, rings,
  lib/ lz4+xts+fabcert+mshl+usercred+settings+the ui toolkit, the full
  mossfs suite incl. crash sweeps).
  `zig test lib/mshl.zig` alone is the fast loop for shell-language work.
- `zig build fmt-test lint-test ls-test` — the mshl tools' tests (mshfmt,
  mshlint, mshls), then `--check`/lint over every `.msh` under boot/
  (needs the tree-sitter runtime, `brew install tree-sitter`); run after
  touching any .msh, the grammar, or init's unit keys. `zig build fmt` /
  `lint` / `ls` install the tools.
- `zig build bench | bench-soft` — host perf baselines (DESIGN.md table).
- `zig build run-shell` — interactive msh console on your terminal.
- `zig build run-login` — multi-user boot: login prompts on your terminal
  and on `nc 127.0.0.1 31905` (alice / alice-pass, bob / bob-pass).
- `zig build run-gui -Dgui-profile=gui` — boot a GUI profile in a native
  cocoa window and drive it by hand (Tab/Enter/typing + mouse); QEMU 11's
  cocoa backend shows the 1920×1200 scanout 1:1 and crisp on a Retina Mac
  (`-display cocoa,zoom-to-fit=off`; VNC was the old workaround from when
  the scanout was a tiny 640×480 that cocoa clipped into a corner).
  Profiles: `gui`, `guilogin`, `gtrust`, `gsession`, `gisession`, `gboom`,
  `guishell` (the post-login graphical shell: sign in alice/alice-pass).
  No drill harness (the `interactive` cmdline key, not a `-test` flag);
  closing the window or the app's exit ends it. Kernel log:
  `zig-out/gui-run-kernel.log`. M3.
- `zig build -Darch=x86_64 check` — the x86_64 port's gate: the same
  rows less `+gicv2` and `serial` (110 to aarch64's 118) on OVMF + Limine with VT-d and nested AMD-V under KVM, ~4 min;
  `-Dtcg` runs it without KVM (how it runs on the Mac; also passes,
  ~6 min). Run it too when kernel/, user/, shared/ or the runner
  change. `-Darch=x86_64 run` boots the port interactively.
- `zig build run | run-hvf | run-blk | run-net | run-cluster` — manual
  boots (pair with `-D<name>-test` flags; see README test matrix).

## Read before changing things

- ROADMAP.md: locked decisions + invariants (bottom). Change decisions
  there first, deliberately, never silently in code.
- DESIGN.md: per-subsystem "as built" sections + paid-for lessons.
- kernel/arch.zig is the HAL: the whole interface a port provides, one
  directory per port under kernel/arch/. Generic kernel code never
  imports kernel/arch/* directly and never names a register.
- HACKING.md: how to add syscalls/programs/services/tests; debugging
  recipes; the sharp-edge list (asm→C-ABI only, `asm volatile` for any
  mutable CPU-state read, no logging under any sched/IPC lock, kills land
  at safe points not mid-syscall, nothing touches a domain slot after its
  teardown, sentinel-vs-index bugs, image-list order coupling, idle-context
  starvation, doorbell draining). A hung drill dumps threads, domains,
  notifications and the lock-free trace ring (`kernel/trace.zig`) after
  60s — read that before guessing.

## The design is the point — do not trade it for a shortcut

moss is a capability microkernel. When a change is easiest to make in
the kernel, or looks like something Unix does, that ease is the warning,
not the argument. Before writing it, name **which domain owns the thing
and which capability gives it that**; if the answer is "the kernel, for
convenience", stop and redesign. ROADMAP's locked decisions, non-goals
and invariants (bottom) are the authority; these are the ones that get
broken by accident:

- **The kernel is never in a device's data path** (invariant 11). A
  device has one owner, a userspace driver. No syscall that reads or
  writes a device for a caller, no "the kernel already has a driver for
  this, route it through there", no second writer sharing a device.
- **No kernel services.** The kernel does not parse, format, buffer or
  multiplex on anyone's behalf: no TTY or line discipline, no file
  descriptors, no global names or paths, no `/dev`, no `ioctl`-style
  catch-all, no `fork`/signals (see Non-goals). A service is a domain
  reached over a channel, and discovery is a protocol over caps.
- **No ambient authority, no silent fallback.** A new syscall is gated
  by a capability whose holder is meant to have that power. Nothing
  quietly substitutes a weaker thing when the real one fails (a memory
  disk for a failed disk driver, direct access for a missing IOMMU):
  the alternative is chosen explicitly, in a unit file or a decision.
- **Robustness is not a licence.** "It keeps working if userspace is
  stuck" is true of every monolithic design. The kernel keeps only what
  it must have when nothing else runs: its boot and panic output.

What this looked like going wrong (2026-11-30): the Pi's console
garbled because the kernel's log and the userspace UART driver both
transmitted. The first fix written was a `console_write` syscall — the
driver handing its bytes to the kernel to send. It worked, and it put
the kernel in the terminal's data path. The fix that landed is the
other way round: the driver claims the UART and owns it outright, the
kernel only appends to its log ring, and the driver prints the log.
If you catch yourself adding the first kind of fix, say so and ask.

## Habits that fit this repo

- Every phase/feature ends with: all tests green (`zig build check`),
  docs updated (DESIGN "as built" + lesson notes), one well-written
  commit telling the story including bugs found.
- Tests are self-terminating: PASS line + `psci.systemOff()`; panics are
  failures. New tests need build.zig variant + runner.zig Spec + driver.
- Verify empirically in QEMU rather than reasoning from memory — serial
  logs, fault dumps, debugDump(), pcap via filter-dump. QEMU runs use the
  scratchpad for logs when experimenting manually.
- Quota/leak checks (pmem byte-identical, accounts at zero) are part of
  every teardown test — keep that bar.
