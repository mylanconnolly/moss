# Moss Design

The architecture narrative behind the locked decisions in
[ROADMAP.md](ROADMAP.md). The roadmap says *what* was decided; this document
says *how the pieces work together* and records reasoning detailed enough to
stop relitigation. When this document and the code disagree, one of them has a
bug — fix whichever is wrong, deliberately.

Sections marked **"As built"** describe the running system (phases 0–11, all
covered by `zig build check`) including the scoping compromises of each v0
and the lessons individual bugs paid for; the surrounding prose is the
destination those versions evolve toward.

## Kernel model

Moss is a capability-based microkernel. The kernel implements: address spaces,
threads, domains, capability tables, IPC, and interrupt/fault delivery as
messages. Everything else — drivers, filesystems, networking, init, the
multi-node fabric — is userspace reached over channels.

**Objects and authority.** Kernel objects are allocated by the kernel from
per-domain quotas and referenced exclusively through capability tables. There
is no global namespace of anything in the kernel: no PID table visible to
users, no path lookup, no service registry. Discovery is a userspace protocol
conducted over caps that were explicitly granted.

**Handles are generational** (`shared.Handle`: 24-bit slot + 40-bit
generation). Slot reuse bumps the generation, so a stale handle can never
resurrect authority. Raw kernel pointers and densely-reused small integers
never cross the ABI — this is both a security property and a distribution
prerequisite (remote proxies need identity that survives time and space).

**Cap derivation and revocation** are designed so that a userspace proxy is a
first-class participant: any cap can be re-exported through a proxy with the
proxy's own bookkeeping, because interposition and cross-node delegation both
depend on it.

**User address spaces** live in TTBR0 (39-bit low half), one tree per domain,
TLB-tagged with the domain's ASID (retired with `tlbi aside1is` at teardown).
Kernel-only threads run with TTBR0 walks disabled (TCR.EPD0), so stale user
mappings are unreachable outside the owning domain's threads. User mappings
are W^X and non-global. Kernel access to user memory goes through one
door, `kernel/arch/aarch64/uaccess.zig`: every syscall range-checks the pointer
against the domain's image, stack and shm window, then copies through a
window that is the only place the hardware is told to allow it — PAN
(ARMv8.1+, detected at boot from ID_AA64MMFR1_EL1, armed on every core
and by every exception entry) makes any other privileged touch of a
user page a fault report rather than a read or write on the caller's
behalf; on an ARMv8.0 CPU the window is a no-op and the range checks
stand alone, as they always did. The `pan` drill touches a
range-checked, mapped user byte with the window closed and expects the
refusal. The same boundary is where x86_64's SMAP will go. Syscall ABI: x8 = number, x0..x5 args, x0 = result — numbers and
errnos defined in `shared/` like everything else that crosses the boundary.

### Locking (as built, 2026-09-02)

The kernel started under one big lock shared by the scheduler and IPC —
the structures were per-core from day one, the serialization was not.
Now every core's run queue has its own lock, every thread its own,
sleepers theirs, and each channel and notification theirs; slot
allocation for the object tables, timers, IRQ bindings, shm and the
thread table are leaves. The discipline that makes this sound:

- A thread's state is protected by the run-queue lock of the core it is
  queued on or running on, and by its own lock while blocked or sleeping.
  Anyone else who wants to change it (a waker, teardown, a bound
  notification's interrupt) takes the thread lock first to discover
  which, then that lock, and re-verifies. Lock order, outer to inner:
  notification → channel → thread → run queue → sleepers.
- Blocking is a handshake: `sched.block(list, slot, obj_lock, outer)` marks the
  thread blocked under thread + run-queue locks, then releases the object
  lock, then switches. A waker can therefore find the thread the instant
  it is parked, but never before it is committed to leaving — no lost
  wakeups, no double enqueue. The thread carries `block_lock` (the object
  it waits on) so teardown can unlink it in order.
- A thread being switched away from carries `switching` until the other
  side of the switch (`finishSwitch`, run by the incoming thread) clears
  it; whoever dequeues or frees a thread waits for that first, so a
  thread woken on core B while still saving registers on core A is never
  run — or reaped — early. `schedule()` is entered with the run-queue
  lock held and always returns with it released, either directly or via
  `finishSwitch`.
- Preemption puts the running thread back on the *local* queue; migration
  happens on wakeups, where the target core's lock is taken in order.
- Teardown (`destroyThreadsOf`) peeks without locks, locks in order,
  verifies, and retries anything caught mid-transition (a thread between
  queue and core, a stale object lock). A running thread is only marked;
  its core reaps it at the next switch.
- The tick and IRQ delivery collect their targets under the timers / IRQ
  lock and signal after releasing it, because notification teardown
  takes those locks the other way round. A signal that lands on a
  notification freed in that window is dropped by `signal` itself.
- Freed objects keep their lock word (`.{ .lock = x.lock }`) so the
  freer's own unlock, and a late unlock by a racing peek, cannot clobber
  a fresh owner.

**Measured** (ipc test's built-in call/reply benchmark: one server+client
pair per core, pairs pinned, 60k round trips each, M3 Max):

| | 1 core | 3 cores | scaling |
|---|---|---|---|
| TCG, big lock | 302–308 kops/s | 435–436 kops/s | 1.4x |
| TCG, split locks | 200–245 kops/s | 672–734 kops/s | 2.9–3.5x |
| HVF, big lock | 1.6–2.4 Mops/s | 3.1–3.2 Mops/s | 1.3–1.8x |
| HVF, split locks, no padding | 2.1–2.4 Mops/s | 4.1–4.5 Mops/s | 1.8–1.9x |
| HVF, split + cache-line padding | 1.7–2.2 Mops/s | 5.0–7.1 Mops/s | 2.5–3.5x |

Four lessons bought here. First, the initial benchmark reported a
perfect 3.0x *under the big lock* — because 4000 rounds finished inside
one 100ms tick and the driver's wait loop slept in ticks, so it measured
the tick, not the IPC. Every client now stamps its own finish with the
cycle counter, and runs last long enough to matter. Second, splitting the
lock bought HVF only 1.8x until `PerCpu`, `Channel` and `Notification`
were padded to a cache line: adjacent per-core structs shared lines, and
the lock traffic of one core evicted its neighbour's. TCG's single-core
number dips (each extra atomic is a helper call there); real hardware's
does not. Third — caught by the fabric drill on the first soak run, as a
kernel instruction abort with PC pointing into a thread stack — the
first cut raised `switching` inside `schedule()`, i.e. *after* `block()`
had released the object lock. A waker on another core could see the
thread blocked, enqueue it, and have its core pop and run it while the
original core had not yet saved its registers: the thread resumed with a
garbage context and returned into its own stack. The flag now goes up
before the thread is published as blocked or asleep, and the two
"never actually left" paths in `schedule()` take it down. Under the big
lock this ordering was free; it is the one thing a fine-grained
scheduler has to get right by hand. Fourth — a 1-in-80 hang of the fs
drill's second boot, init never seeing alice's death — the supervisor
pattern (a notification bound to a thread that serves a channel) has
two steps in recv: peek the latched bits, then park. Under the big lock
they were one atomic step against `signal`; split, a death signaled
between them found the thread neither aware nor yet blocked, and the
bits sat latched behind a recv that would never return. recv now holds
the bound notification's lock from the peek until `sched.block` has
published the thread (block takes an optional outer lock to release),
so a signal lands either before the peek or after the park. Rule of
thumb from both: whatever a waker checks must be published under the
lock the waker holds, before the sleeper lets go of it. The "no logging
under the big lock" rule is now "no logging under any scheduler or IPC
lock".

A fifth, bought by client-death reporting (2026-09-03): a running
thread's state belongs to its core's run-queue lock, so `destroyOne`'s
guard (under the thread lock) can read `running` and its switch, a few
instructions later, find `exited` — or `unused`, the slot already
reaped and recycled — because the thread called `exit()` on its own
core in between. That arm was `unreachable`, and it fired once the
session manager's logout made it likely: dropping the home service's
last channel cap and destroying its domain in the same breath, against
a service that was already awake collecting its dead clients and so
reached `peer_dead` → `exit` at the same instant. Now the arm returns
"not freed" (the exiting core reaps and counts it), and `destroy`
claims a domain with one compare-and-swap, so a domain exiting on its
own core and a holder revoking it on another can never both walk its
threads and cap table.

## Domains

The domain is the unit of spawn, quota, sandboxing, and teardown — the
jail-equivalent. A domain owns threads, address spaces, and cap tables, and
carries budgets: user memory, kernel-object memory, CPU share. Domains form a
tree; a child's budgets come out of its parent's.

Teardown is total and transitive: revoking a domain cap reclaims the entire
subtree — threads, memory, caps, in-flight IPC (peers get death
notifications). Quota accounting returning to zero after teardown is the
correctness check.

**As built (Phase 6):** domains carry a parent pointer; destroy() recurses
over children before the parent, and the reaper finishes children first so
their credits cascade home before the parent's balance is verified. Quota
accounts are hierarchical — a child's account points at its parent's and
every charge walks the chain — so a parent's limit genuinely bounds its
subtree's total consumption, and the budget slice named at sys_spawn
(kobj/user KB packed in x5) is a local cap within that bound. Failed spawns
unwind completely (abortSpawn). Teardown latency is dominated by the
reaper's polling cadence (one 100ms tick per dependency layer), not by
work; the destroy call itself is ~hundreds of microseconds. Event-driven
reaping is a cheap future win if latency ever matters.

**The third budget: CPU (as built, 2026-09-02).** Every domain carries a
`CpuAccount` beside its two memory accounts, chained to its parent's the
same way. The scheduler charges it from the cycle counter whenever a
thread of the domain is switched away and at every tick while one runs
(so a long run shows before it ends), walking the chain so a parent's
limit bounds its subtree. A limit is permille of one core per period —
1000 is a core, 4000 the whole machine, 0 no limit of its own — and the
period is ten ticks (1s). When any account in a thread's chain has spent
its limit, the scheduler parks the thread on its core's throttled list
instead of running it (at pick, and when a running thread is preempted
or ticks over); the timekeeper's period reset returns every parked
thread to its queue. Enforcement is tick-grained — a thread per core can
run one whole tick past the limit — so an overrun is carried into the
next period as debt, and the long-run average converges on the limit:
the drill's quarter-core domain of two spinners averages 279‰ with
single periods swinging to 365‰. The budget is a cap, not a guarantee;
a guarantee would need priorities the design has not asked for.

**Partitions (the time-partitioning opt-in).** A manifest may name a
core mask reserved for the domain alone: its threads carry the mask and
are placed only there; nothing else is placed on a reserved core, and a
second reservation of the same core is refused (`CoresBusy`). Core 0
cannot be reserved — it is the timekeeper's and the kernel's own. What a
partition does not remove is the tick interrupt on that core and the
core's share of caches with its neighbours: caps do not fix
microarchitecture, and the honest claim is "no other domain's code runs
on this core", which the drill checks by sampling every core every tick
for three periods (35 of 35 samples of core 3 ran the island; it never
ran elsewhere). One lesson: a preempted thread went back onto its core's
*local* queue, so the reservation only governed fresh placements and a
kernel thread that happened to be on core 3 squatted there; the pick and
the preempt path now evict a thread that may no longer be placed on the
core, and the core's next tick re-places it under the thread's own lock.
Unit files say `budget: { cpu: 250 }` (or `"25%"`) and `cores: [3]`;
`ps` shows last period's spend and the limit.

A lesson recorded in code: a notification bound to a thread must have its
latched bits checked *inside recv before blocking* — the interrupt-on-signal
path alone loses signals that arrive while the supervisor is busy between
recvs (the classic lost wakeup). Init also refuses to hand out a channel to
an instance it can see is already dead, closing the window where a death is
signaled but not yet processed. And its sibling (found by the Phase 8
benchmark): consumers of a bound notification must drain it with notify_wait
after every interrupted recv, or the latched bits make every future recv
return interrupted.

A teardown lesson bought by an intermittent hang (the shell arc's check
caught it at ~1-in-3): destroyThreadsOf marks a RUNNING thread exited and
nudges its core — but that thread may concurrently be entering sleep() or
an IPC block on another core, and blindly setting .sleeping/.blocked there
overwrote the death mark, resurrecting the thread into the sleepers list
or a wait queue so its domain never drained. Every voluntary state
transition now checks for a pending kill under its locks and dies
instead of parking. The race was as old as SMP teardown itself; today's
faster userspace merely widened the window until a 45-second suite could
hit it.

A second teardown race, from the same SMP shape, cost the `users` drill
its leak bar about one run in eight (2026-09-05). `destroy` marks a
thread on another core to die — it finishes the syscall in hand and
dies at the next safe point — then walks and releases the cap table.
A thread finishing `shm_create` in that window allocates the buffer and
inserts its cap *after* the walk, into a table `finishTeardown` then
freed without a second look: the buffer's ref orphaned, held by no
domain and no mapping, 8 pages (32 KB) that never came back. The fix is
a backstop: `finishTeardown` releases whatever caps remain before it
frees the table, and by then every thread is truly dead (`drained`), so
nothing can insert again — it catches exactly the stragglers, for any
cap-inserting syscall, not just this one. The buffer with one reference
and no owner in the shutdown dump was the tell; a trace ring widened to
catch the failing lifecycle showed the create with no matching insert.

Two scheduler lessons from the same benchmark: (1) enqueueing a thread onto
another core must *kick* that core (SGI out of wfi; need_resched + a
preempt check on syscall return for the local core) — without it every
cross-core wakeup silently waits for the target's next 100ms tick, which no
functional test notices but which taxes every IPC round-trip ~2500x; and
(2) the resched SGI has to be enabled in each core's redistributor
(GICR_ISENABLER0), or the kicks vanish without any error.

**FP/SIMD (as built):** userspace owns the vector unit — trap.init opens
CPACR_EL1.FPEN on every core, and the scheduler saves/restores v0-v31 +
fpsr/fpcr **eagerly at context switch, for user threads only** (528B per
thread, zero-initialized at spawn so a fresh thread can never observe
another domain's vector registers). Kernel threads skip it entirely: the
kernel is compiled without FP/NEON features, so user vector registers
survive syscalls untouched in hardware, and the hand-written save/restore
stubs (admitted by `.arch_extension` in otherwise FP-free kernel text)
are the only vector instructions at EL1. Eager beats lazy here: no trap
choreography, no per-core owner tracking across migration, and the cost
(~a cacheline-friendly 1KB copy per user-thread switch) is noise at
moss's switch rates. Correctness is pinned by an adversarial probe in the
ipc test — both processes stamp all 32 registers with distinct patterns
around blocking syscalls and require bit-exact survival. Probe-writing
lesson: an inline-asm block that clobbers callee-saved v8-v15 inside a
non-inline function makes the compiler restore the *old* values right
after your asm (ABI-mandated epilogue) — the probe must be `inline` or
it corrupts itself and frames the kernel.

**The loader (as built):** the kernel holds no image table and no paths.
`spawn` names an image by an **shm capability** the caller has staged it
into, and the loader is a page-by-page copy from that buffer into fresh
pages — the same routine the kernel's own boot drivers use with a byte
slice out of the boot archive (`ImageSource` is a two-way union; static
linking makes a copy the entire loader). Images are self-describing: the
MOSS header carries the program's name (written by each program's entry
stanza), which becomes the child's domain name and which the staging
side checks against the catalog entry, so a mislabeled archive is
refused rather than run. The archive itself — packed at build time by
`tools/mkmarc` from every program image plus `etc/` and `conf/` — is the
one blob the kernel embeds; at boot it is copied once into page-aligned
contiguous frames, and a `grant_bootfs` manifest maps those frames
**shared and read-only** into the holder (no copy, no user-memory
charge, unowned so teardown leaves them). Spawners stage through one
reusable 256K buffer (`user/loader.zig`): the kernel's copy is complete
when spawn returns, so the buffer is free again immediately, and no
per-spawn map/unmap churn exists. Budgets: staged pages sit in the shm
account, not the child's; the child's image pages are charged to the
child, whose budget is a slice of the spawner's — so init's and the
fabric's slices bound the programs they start, as intended.

Lessons paid for: (1) objcopy trims trailing zero padding, so an archive
image is usually shorter than its header's load_size — the missing tail
is zeros, not an error. (2) A domain could drop an shm cap it still had
mapped, and the object's last ref freed frames that stayed mapped in
that domain: a use-after-free waiting for the first stage-and-drop
pattern. Mappings hold a ref on the object for as long as they exist —
originally until teardown, with no unmap and no VA reuse, so services
kept one buffer per purpose. **Unmap (2026-09-03):** `shm_unmap(va)`
undoes an `shm_map`. The domain's window is a table of mappings
(buffers, the archive, DMA and device frames; 64 entries, first-fit
placement so a freed range is reused and page-table pages are not
burnt by a service that maps a buffer per client). Order matters:
the entry leaves the table first, so no new kernel copy can be aimed
at it; copies in flight are waited out (`uaccess_users`, pinned by
every syscall that copies, incremented before its range check); then
the pages are unmapped with the ASID's TLB and SMMU entries retired
on every core; only then is the mapping's ref released, so a frame
is never freed while anything still maps it. One more rule, bought
by the new ReleaseSafe gate row on its first day, before kills learned
to wait for a safe point (see "Users and sessions"): the window table
must tell teardown the truth at every instant, so a thread reaped
between two steps of a map or unmap leaves nothing ambiguous. Each buffer mapping carries a state — `reserved` (pages
going in, no ref yet), `live`, `unmapping` (pages going out, ref still
held) — and the ref changes hands only under the window lock with
IRQs masked, where no reap can land between the two steps. The first
cut removed the entry, did the work, then dropped the ref; a home
filesystem service reaped between those steps (the session manager
destroys it the moment the session ends, while it is still collecting
the session's dead views) left one buffer with a ref nobody held, and
`users+rs` failed its leak bar once in about ten runs.

The same row then hung — and the hang watchdog the gate gained that
day (60s without shutdown: every thread, domain and IRQ line dumped,
then a panic) named it: the session manager sleeping in its poll of a
dead session's `domain_stat`, the drill parked in its `wait` call, and
no session domain anywhere in the list. A domain slot in state `dead`
was reusable by the next spawn while a ctl cap still pointed at it, so
the manager was polling bob's home service, alive, under alice's
handle. Debug timing had always let the poll win the race; the
optimized kernel let alice finish before bob spawned. Slots are now
free only once `unused`, which a dead domain becomes when its last ctl
ref drops (or at teardown, if none is held), under a slot lock — and
allocation itself is under that lock, which it never was.

Then a third hang, in the Debug row, on the first run after a build
(a fresh disk image shifts the boot's timing), and this one needed a
better tool than a dump of the end state: `kernel/trace.zig`, a ring
of lifecycle events (spawn, destroy, the reaper's signal, domain_stat,
every notification signal and which path it took) recorded without
locks or logging and printed only by the hang watchdog. Logging in a
race's window moves the race — forty instrumented runs never hung —
and the ring does not. It showed the reaper signaling "useradmin's
death" *at the tick useradmin was spawned*: the reaper finished the
dead pcisvc's teardown, which freed its slot; init's spawn took that
slot and installed its watcher; the reaper, resuming, read `d.watcher`
after the teardown, signaled it, nulled it, and dropped its ref —
stealing the new domain's death watch. When useradmin really died,
nobody heard. The reaper now takes everything it needs before the
teardown and never touches the slot after; and only a domain that ever
had a ctl cap recycles its slot — one the kernel's own drivers spawned
has none and stays dead, so its state and exit code remain theirs to
read (the first cut recycled those too, and six kernel drills stopped
seeing their children die).

The same afternoon closed three more teardown truths. A running
thread marked dead by another core used to be reaped at its next
preemption, which the IRQ path takes in kernel mode too — so a thread
could be switched out and freed *in the middle of a syscall*, leaking
whatever that syscall held between allocating and publishing it (a
session logged out the instant after logging in leaked its fresh view
buffer that way, one ref, nobody's). A kill is now `kill_pending`,
honored only at a safe point: syscall exit, an interrupt from user
mode, or the moment the thread tries to block or sleep — never inside
kernel work; a thread found preempted mid-syscall is left on its queue
to finish. One consequence needed its own fix: a killed thread that
reaches `block` now dies there routinely, and that path had never
released the cap in its mailbox — a call's attachment nobody received
— so a session logged out while attaching its buffer left the buffer
one ref nobody held. `block`'s death releases the mailbox first, with
every lock dropped (a cap release may take a channel lock, which comes
before the run-queue lock). And the last window closed by design
rather than by a failure: when a domain is revoked from another core,
its running threads die at their safe points while the revoker is
still walking the cap table, and the last death drains the domain —
so the reaper could reclaim the table under the revoker. `drained`
now also requires nobody to be inside `destroy` (a `destroying` flag
held for its duration), and `finishTeardown` panics if it ever finds
one there. Self-exit was never exposed: the exiting thread is reaped
only after its own `destroy` returns. A dying sleeper caught in the tick's hand is *reaped*, not
merely freed, so its domain's thread count reaches zero. And
`destroyOne` returns "not freed" for a thread that exited on its own
core between its guard and its switch (above). The range checks that
gate kernel copies now consult the table — a hole in the window is a
`fault`, not a kernel data abort the caller provoked. Services unmap
a dead client's buffer (client_dead, above) and a re-attached view's
old one, and drop the shm cap handle once mapped (the mapping keeps
its own ref; the handle only ate a cap slot). The fs drill's `churn`
step runs a hundred clients through one domain — more than the shm
pool, the window table or fssvc's view table hold — unmapping and
dropping as it goes, checks that the kernel refuses to copy through
the hole and refuses a second unmap, then exits holding two dozen;
`churn2` opens two dozen more at once, which the view table fits only
because the dead client's went. With reclamation disabled the drill
fails at the first churn step (exit 180: the view table full).
(3) netsvc's listener kept a single pending connection; a second SYN
before accept overwrote it, orphaning an *established* socket whose data
the server would never read while the client saw every send succeed.
The fabric drill hit this when the imposter's redials landed in node 3's
join window: node 3's first dial timed out, its redial joined, and its
spawn request went out on the stale first socket — a five-second
timeout with nothing logged anywhere. Listeners now keep a FIFO backlog
(a SYN past it is dropped for the client's retransmit to retry), and the
fabric closes a half-open attempt before dialing the same node again;
RPC only ever travels on an authenticated peer.

**Programs as files (as built):** `img/` on the volume is content-
addressed — a program lives at `img/<digest>`, and its manifest beside
it, `img/<name>.msh`, names the digest and what the program is handed
(`{ image: "<digest>", grant: [..], give: [..] }`, built by init from
the program's unit file) — so an image can never change under its name,
identical images are one file, and a loader verifies what it staged
before it spawns. Init is the installer (at the shell boot it receives a
view of `img/` alone and writes what is missing); fssvc knows nothing
about programs; msh only reads. `run NAME [path]` in msh reads the image
through msh's own view into its stage, checks the digest, spawns a fresh
domain, and feeds it its world over a boot channel — the console
(channel + the byte buffer msh already shares with the driver, so the
tool writes where msh writes and msh waits silently), an optional view,
argument text — then `go`. What a program is handed is decided by its
kind: `ps` gets the **introspect** capability (a new cap type carrying
domain_list/sysinfo without spawn authority — the ledger, not the power
to change it; a spawner cap still implies it), `ls` gets a read-only
view whose root is the requested path. That is the point of running
them as programs rather than builtins: each holds exactly what it needs
and could not reach anything else if it tried, and the shell script
proves it on every check. msh keeps its builtins (it holds a spawner
anyway); the tool table in msh is the manifest for now — a manifest
file beside each image is the evolution.

Lesson paid for by `zig build run-shell` on a volume from before `img/`
existed: the root's children ARE the hierarchy — fssvc refuses to create
or remove top-level names through the protocol, from any view, by
design — so a tier added after a volume was formatted can only be added
by fssvc itself. Mount now upgrades an existing volume by creating any
missing standard tier (logged), the installer runs through init's root
view (the one view that sees everything, by design), and the boot
driver's image-store setup reports a typed error and carries on instead
of asserting: an old disk must never cost the console.

Because a fresh domain holds *nothing*, the empty sandbox is the zero value.
Sandboxing is not a mode; it is the absence of grants.

**The thread start record, and a release that must be one store
(found by reading, 2026-10-09).** A second thread of a domain starts
through a *start record* in the domain — entry, stack, two arguments —
that `createThread` fills and the new thread reads in
`extraThreadEntry` before dropping to user mode. The record used to be
freed by zeroing the whole struct, several stores, and that was the
"SMP guest starts a thread on a null stack" Heisenbug that sat open
for three weeks: on weakly ordered hardware the `used = false` store
could become visible to the creator — still in its worker-spawning
loop on another core — before the `sp = 0` store, so the creator took
the slot, wrote the next worker's values, and the straggling zero then
landed on that worker's `sp`; it entered EL0 with SP_EL0 = 0 and
faulted on the trampoline's first push. It needed a new thread to
start while its creator still looped (four vCPUs, never one), and any
log or compare on the switch path supplied the ordering that hid it.
The record is now released with one release store after its loads and
claimed with an atomic exchange — which also closes a latent bug: two
threads of one domain creating threads at once could claim the same
slot, since the scan was never locked. The recipe did not reproduce on
the day of the fix; the fix stands on the reading, and the guest node
runs on four vCPUs again. *Lesson:* a record handed between cores is
freed with one store, after everything was read from it — never by
zeroing the struct, whose stores may land in any order, one of them
after the next owner's.

## IPC

**Message passing is the semantics; shared memory is a transport.** The
contract of a channel is self-contained messages plus explicitly granted
buffer caps — never an implied shared address space. A channel that crosses
the network (via a fabric proxy) is just a slower channel with identical
semantics.

Two transports, one contract:

1. **Sync fast path** — call/reply in registers, for RPC-shaped traffic. As
   built: four message words + one optional cap attachment per message; side
   A serves (recv/reply), side B calls; per-side refcounts close a side when
   its last cap dies. Cap transfer over messages is the buffer-grant
   mechanism — an shm cap granted in a call is how out-of-line data crosses.
   **Deferred replies (as built):** a server may recv again before
   replying — up to eight callers sit in a channel's pending slots, and
   recv returns a token (slot + serial) that reply names; token 0 answers
   the oldest, which is what one-at-a-time servers keep doing. A proxy
   can therefore hold many exchanges open while its loop runs on. **A
   timer is a notification** (timer_arm: a period and the bits to
   signal), delivered on the same path as an IRQ, so a serving thread's
   recv is interrupted on time and nothing needs to be polled by whoever
   spawned it. **Threads (as built):** a domain may create more threads
   (thread_create: entry, two registers, a stack from its own memory;
   thread_exit ends just that thread) sharing its cap table and counted
   in its teardown; a service that must make blocking calls on others'
   behalf runs them on workers so its serve thread never stalls.
2. **Async rings** — io_uring-style shared-memory submission/completion
   rings for bulk and streams, so services don't need a thread per request.
   As built (Phase 8): the ring is pure userspace over existing primitives —
   an shm grant holds the SQ/CQ pair (SPSC, acquire/release indices, defined
   in shared/ and host-tested), notifications are the doorbells, and
   notify_bind lets the server's blocked recv be interrupted by the
   submission bell, so one thread serves both transports. Entries carry the
   same typed message words as channels plus a correlation id — same
   semantics, different transport; the data plane costs no syscalls, only
   the doorbells do. Measured on virtio-blk at queue depth 8: ~6x the
   sync-channel throughput (19.5us vs 123us per 512B read under TCG; 7.9us
   per op under HVF).

**Failure is in the vocabulary.** Channel death is always observable: peers
receive a death notification and in-flight operations complete with a distinct
error. No protocol may assume a shared clock. Faults are messages delivered to
a supervisor-held cap — which is also the debugger interface.

**Typed protocols via comptime.** IPC protocols are Zig types in `shared/`;
marshaling and stubs are generated at comptime. No separate IDL compiler; the
ABI is type-checked from one source of truth that compiles identically for
kernel, userspace, host tests, and MCU leaf nodes.

**The interposition invariant.** Any cap can be silently replaced by a proxy
the holder cannot distinguish. Therefore **no kernel fast path may ever bypass
a channel** — the moment one service gets a kernel shortcut, filtering,
auditing, and virtualization stop being guarantees and become special cases.

**Lesson paid for (in-transit caps, 2026-09-03):** a cap attached to a
call lives in the caller's thread mailbox until a server's recv copies
it out, and its ref was released only by that receiver's delivery. Two
paths skipped delivery: a client torn down while parked in a caller
queue (the session manager exiting while a console thread's `setup`
call, buffer attached, waited on a driver still busy with a dead
shell), and a call completed with `peer_dead` before anyone received
it. Each leaked exactly one shared-buffer page, and only when shutdown
timing lined up — the login drill failed its leak bar three runs in
four, then passed seven in a row after an unrelated edit. Now recv
clears the caller's mailbox cap as it copies it (the ref rides the
message), `call` hands the mailbox's cap back with the result whether
the reply came or the peer died (the syscall delivers or drops it), and
thread teardown releases whatever is still in the mailbox. The IPC test
runs both paths deterministically, and the leak bar names every
still-active buffer with its creator.

**Client identities (as built, 2026-09-03).** A side's refcount says
when the *last* client is gone; a service serving many badged clients
on one channel (fssvc's views, netsvc's views, the fabric's sessions)
never heard of one client's death while the others lived, so whatever
it kept for that client — above all the buffer it had mapped — stayed
for the service's lifetime. Now a badge is an object of its own: a
`Badge` entry (channel, badge, refs) created by `chan_mint`, ref'd by
every cap transfer of a badged cap and released by every cap_drop,
dropped attachment and teardown — the same paths that count the side,
with the badge threaded through `refSide`/`unrefSide`/`releaseCap`.
When an identity's last cap dies the entry turns dead and the channel's
server is woken; its next `recv` returns **`Errno.client_dead` with
the badge in x6**, before serving anyone, and every remaining death is
reported before the side's own `peer_dead`. Badge 0 is unbadged and
untracked. The server's contract: on client_dead, release what the
badge named and only then mint that badge again. Lock discipline: the
badge table's lock is a leaf (taken under a channel's lock in recv and
channel teardown; released before the channel's lock is taken in
unrefSide). The IPC test proves it in the kernel — a copy's death is
not news, the last cap's wakes a parked server with the badge, a
second client keeps the side open, and after the last client
client_dead precedes peer_dead, badge table empty — and the fs drill's
churn steps prove the whole path from userspace (below, Domains).

## Init and supervision

**As built (unit files):** every program init can start is a **unit** —
`boot/conf/units/<name>.msh`, an mshl data literal read by the strict
data parser (literals only; a command in a unit file is a syntax error).
A unit names its image, budget, spawn grants, and `give` lines: what it
is handed over its boot channel before `go` — a device (`device: mmio`,
from the caps the kernel minted from the devicetree and root forwarded
to init), another unit's channel (`unit: blk`, activating that unit
first: capability wiring IS the dependency model and there is no
ordering anywhere), a shared buffer (`shm: 1`), a secret from the
archive (`secret: conf/fs.key`, staged through the unit's buffer and
wiped by the receiver), a filesystem view (`fs: "", ro: false`, derived
through the filesystem unit's control channel), a network view, or
init's own front channel (`self: true`). Units whose `profiles:` list
the boot's profile start at boot and pull in everything they need
(there is no `start:` key); `essential: true` means the
system follows the unit's exit; `certify` runs the fabric's
certification against a root-of-trust unit; `install: true` installs
the program store once the filesystem is up. A unit lists
the boot **profiles** it is eager under (`profiles: [system, net]`; the
kernel reads `profile=` from the boot arguments), which is how one
archive serves the interactive system and every drill. A `oneshot`
unit is a step: exit 0 starts the units that name it in `after`, a
non-zero exit takes the system down with that code. Supervision is
unchanged in shape — one-for-one, a restart budget, linear backoff —
and a restarted unit is re-wired the same way it was started. The kernel's
part of the shell boot is now one manifest: spawn root with log, spawn
authority, the archive, and the devices, then hold the leak bar when
the system has shut itself down.

Lessons paid for: a give entry with an unknown tag was dropped
silently, so a typo in a unit file produced a filesystem formatted
without its key and a fabric that could not certify; secrets are bytes,
not capabilities, and now need no tag at all, and an unrecognized entry
is reported. And every unit must take the boot handshake even when it
is handed nothing — init says `go` to everyone, and a service that
starts serving its own protocol first never answers.

Two layers. The **root task** receives all boot caps from the kernel and stays
tiny and near-finished: it starts the **init service**, supervises only it,
and retains enough caps to restart it. Init itself is an ordinary, restartable
process with no special kernel status.

Init is three small responsibilities on top of our primitives:

- **Capability wiring.** The sandbox manifest (typed Zig value: budgets + caps
  + restart policy) *is* the unit file. Dependencies are expressed as granted
  channels, never as ordering — the channel is the synchronization point, so
  boot-ordering bugs are unrepresentable.
- **Channel activation.** Init retains server ends and spawns services on
  first message: demand-start by default, boot time = time to first useful
  service.
- **Supervision, OTP-style.** Crash-only services; restart strategies with
  budgets and backoff; escalation on flapping. Restart = domain revoke +
  respawn from manifest, provably leak-free. Dependents observe channel death
  and re-wire through init. Supervisors nest with domains.

**Crash-only policy (in force since Phase 5):** every service must tolerate
being killed at any instant — no cleanup handlers, no shutdown handshakes,
no state that only survives a polite exit. Restart is the recovery path;
there is no graceful-shutdown protocol to get wrong. Clients hold up their
end: an in-flight call completing with peer_dead means the request may or
may not have been processed, so requests should be safe to resend (the
Phase 5 worker demonstrates the idiom: observe peer_dead, re-wire through
init, resend). Init itself and the root task are the only processes with
orderly exits, because they are the ones reporting system outcome.

**As built (Phase 5):** spawn authority is a `spawner` capability exercised
through sys_spawn against the kernel's embedded image table (a filesystem
replaces the table in Phase 9); a spawned domain is controlled through a
`domain_ctl` cap (stat/destroy — destroy is the one revocation). Deaths are
delivered to the spawner's registered death-watch notification, and a
notification bound to a thread (sys_watch_deaths) interrupts that thread's
blocked recv with Errno.interrupted — one thread can serve a channel and
supervise simultaneously, the seL4 bound-notification idea. A kernel reaper
finishes teardown of drained domains and fires the watch. Init keeps the
client end of every service channel it creates and hands out copies on
connect; a service's death closes the channel (init holds no serving-side
cap), so dependents learn of the death exactly the way any peer does.

## Drivers

Userspace, virtio-first. The driver interface is: a **device
capability** (its registers, its interrupt line, and — with the SMMU —
its DMA identity), IRQ-delivery-as-message, and explicit DMA grants
shaped like an IOMMU is present. Drivers run under manifests like any
other process and are as sandboxable as anything else.

**PCI and device capabilities (as built, 2026-09-02; enumeration moved
to userspace the same day):** devices are virtio over PCI, modern
transport only. The kernel does not walk the bus. `dt.pcieHost` finds
the host bridge (ECAM window, 32-bit MMIO range, the INTx→SPI base;
host-tested against a synthetic tree) and the kernel mints two
**window capabilities** from it for root — the ECAM window (bus 0) and
the MMIO window — which `window_map` maps in parts. Root hands them to
`pcisvc` (`user/pcisvc.zig`: firmware's job, done by a program), which
walks bus 0, sizes and places every memory BAR in the MMIO window,
enables decoding and bus mastering, finds the BAR the virtio structures
live in and the MSI-X capability, and registers each endpoint through
`device_register` — the ECAM holder's authority — naming its requester
id, kind, BAR and INTx pin. The kernel keeps what only it can do: the
device table a `device` cap names (config page, BAR, requester id — the
SMMU's stream id), the INTx intid it derives from the pin and the
devicetree's rotation (QEMU virt: INTA..D per slot from SPI 3), and the
LPI it routes through the ITS, whose number and doorbell address it
hands back so pcisvc programs the MSI-X entry itself. pcisvc then serves
the device caps to root (`PciReq.next` until `done`), which forwards
them to init; the kernel's own drills spawn it told to register and
exit. Registering a requester id twice returns the existing entry, so a
drill's enumerator and root's agree. Trust: the ECAM holder can describe
devices however it likes, and it is root's delegate — the level that
dispenses every device anyway. A `device` cap is an index into that table; `mmio_map` maps the BAR and
the config page (a driver reads the capability list itself), `irq_bind`
routes the line, `device_info` says what it is. Kinds are the virtio
device ids (`shared.DeviceKind`: net, blk, console, rng), so root can
forward what it was granted without knowing anything, and init files
each cap by kind for unit files' `{ tag: device, device: blk }`.
Interrupts are MSI-X through the **ITS** (`kernel/arch/aarch64/its.zig`, as built
2026-09-02): after the ITS is up (device and collection tables, a
command queue, a shared LPI configuration table, a per-core pending
table and collection), every device with an MSI-X capability gets
entry 0 of its table pointed at GITS_TRANSLATER with event 0, the
capability enabled, and an LPI routed to it (MAPD, MAPTI, INV, SYNC);
its `intid` becomes that LPI, and the four INTx wires stop limiting how
many endpoints a boot may carry — six is what the pool-node topology
needs. LPIs are messages: `irq.deliver` does not mask them and
`irq_ack` is a no-op; the virtio-pci transport points the config and
every queue at vector 0. The MSI write is DMA, so it goes through the
SMMU: the doorbell page is mapped into a holder's tables at its own
address, privileged-only (a driver's code cannot ring it), and the
stream entry marks the device's transactions privileged. INTx remains
the fallback for a device without MSI-X or a machine without an ITS —
and is what a guest will see for a passed-through device. Authority capabilities (log,
spawner, device, entropy, introspect) are plain object words with no
refcount, and they travel in messages exactly like shm and channel caps:
delegation is copying. So a driver never needs the kernel's manifest to
hand it a device — whoever holds the device cap (root, then init) gives
it away over the program's **boot channel**. The boot protocol
(`shared.BootReq`) is the one setup handshake every program starts
with: `cap{tag, kind}` with the cap attached (tags say what a cap is
FOR: console, view, device, entropy, disk, net, init, fabric, ...; kind
files a device), `secret{off,len}` for key material staged in the `buf`
cap (copied out and zeroized), `arg` text, then `go`. `user/boot.zig`
takes it, and every program starts with it: the block, net, console and
rng drivers receive their `device`; fssvc its root buffer, the volume key as a `secret`, and
the disk channel; fabroot its buffer and the root seed; fabsvc its
buffer, identity material, and net view; msh its console, view, init,
and fabric channels. The per-service setup requests left the ABI with
that. What remains service-level is only what cannot be a boot
message: the fabric's certification (`identity_key` hands the public
key back, the root signs it, `set_cert` installs it and opens the
network), because a certificate can only exist after the key does.

Lesson paid for by exactly that step: the first cut had fabsvc write
its public key into the shared buffer as a side effect of taking its
secret, and the spawner read the buffer the moment `go` was
acknowledged — before the service had run. A shared buffer is not a
reply. Anything a program hands back is a request with a reply, never a
promise about buffer contents after an ack.

**As built (Phase 7, transport replaced 2026-09-02):** irq_bind routes
a device's line to a notification — delivery masks the line (level
sources must not storm) and irq_ack re-enables after the driver services
the device; dma_alloc returns contiguous zeroed pages with a VA and a
device address (callers treat it as opaque: the SMMU decides what it
is). `user/virtio.zig` is the one virtio-pci transport every driver
shares: it maps the device, walks the PCI capability list for the
common/notify/ISR/device-config structures, resets and negotiates
(VERSION_1 always, ACCESS_PLATFORM whenever offered — which is what a
driver behind an IOMMU wants), programs split virtqueues, rings
doorbells, and reads the ISR byte (which also deasserts INTx). The
virtqueues stay in the drivers, whose layouts differ. Boots pass
`-nic none`: QEMU otherwise adds a transitional virtio-net that would
sit on the bus as an unclaimed endpoint.

### The SMMU (as built, 2026-09-02)

An SMMUv3 (`kernel/arch/aarch64/smmu.zig`) sits in front of the PCIe bus; every boot
runs with it (`iommu=smmuv3`, `iommu_platform=on` on each device, so the
devices honour it and offer ACCESS_PLATFORM). Stage-1 translation only,
and the IO page table of a device **is the page table of the domain
holding its capability**: the context descriptor's TTB0 is that
domain's TTBR0, its ASID the domain's ASID, MAIR as the CPU programs
it. So a device sees exactly the driver's view of memory — user pages
carry AP[1] (EL0-accessible), and PCI transactions are unprivileged, so
the CPU's permissions apply unchanged — and `dma_alloc` returns the VA
as the device address. A shared buffer mapped into a driver is DMA-able
for precisely the reason the driver can read it; a kernel page, another
domain's memory, or an unmapped address is not, and the transaction
aborts. Streams are requester ids (slot << 3 on bus 0), the stream
table is linear (256 entries) and starts empty: a device nobody holds
cannot DMA at all.

Binding follows the capability: `syscall.deliver`, installing a
received `device` cap, calls `smmu.attach` (CD, then STE, then
CFGI_STE + SYNC) — the last holder handed the cap owns the stream, so
root → init → driver ends with the driver. `cap_drop` and domain
teardown call `detachIfHolder` (STE invalid, CFGI_STE, TLBI by ASID,
SYNC) **before** the domain's tables are freed — teardown does it in
`destroy` while releasing capabilities, and `finishTeardown` frees the
tables later. Faults terminate (CD.S=0) and are recorded (CD.R=1,
CD.A=1); the event queue is drained on the SMMU's interrupt and logged
(the first few, then counted), the global-error line reports an
overflowed event queue.

Lessons: (1) QEMU's model rejects an STE with S1STALLD set ("stalling
fault model not allowed yet" under `-d unimp`), the opposite of what
the name suggests; leave it clear, the CD's S=0 already terminates.
(2) The SMMU's wired interrupts are edge-triggered pulses; the GIC's
default level-sensitive configuration never sees them — `configureEdge`
before enabling. (3) A refused burst is retried by QEMU's DMA helpers
word by word: one rogue sector is 128 events, enough to fill the queue;
the drill checks a range and the kernel throttles the log. (4) The
drill's first cut overflowed its 16K kernel stack — iterating the 4K
canary by value copied it onto a stack already crowded by Debug-mode
formatting frames — and corrupted its own locals; the fault reporter
now dumps the stack top, and kernel stacks are 32K.

### Entropy

**As built:** the kernel entropy pool (`kernel/rng.zig`) is a ChaCha8
fast-key-erasure CSPRNG (std.Random.ChaCha, pure integer code — the
kernel stays FP-free) that the kernel never seeds itself: no cycle-counter
mixing, no boot-time guesswork. Entropy enters only through `rng_seed`,
gated by the `entropy` capability, which the manifest grants to exactly
one domain — the userspace virtio-rng driver (`user/rng.zig`, device id 4,
one request virtqueue of device-writable buffers; the fourth virtio device
class through the unchanged mmio/IRQ/DMA grant interface). rngd harvests
64 bytes at boot to key the pool, wipes its landing buffer after every
copy, and reseeds on its own sleep clock; it serves no channel, because
consumers do not talk to it — they call `getrandom`.

`getrandom(buf, len)` is ungated: random bytes are authority over nothing,
so it stands where the counter does (the only two ambient reads in the
ABI). It is fail-closed — `bad_state` until the boot seed has landed, so a
service that starts before rngd gets an honest error, never a weak number
— bounded to 256 bytes per call (a bound on time under the pool lock, not
a throughput limit; the pool has its own spinlock, outside the
scheduler's), and it writes only into user-WRITABLE ranges. Every QEMU
configuration carries a `virtio-rng-device`; the shell and fabric boots
start rngd before anything that needs a nonce. msh's `rand` prints a draw.

Lesson paid for while adding it: `userRangeOk` answered "may the kernel
touch this?" for reads and writes alike, but text pages and the granted
bootfs blob are read-only to EL0 *and therefore to EL1* (AP=RO applies to
both), so a caller pointing `domain_list` at its own text would have
faulted the kernel — a permission fault at EL1, i.e. a user-provokable
panic. Writable syscalls now check `userRangeWritable` (data + stack +
shm window minus the blob). Residual, deliberate: getrandom is not
interposable, like the counter; a domain that must observe deterministic
randomness needs a manifest option, not a proxy.

### A disk's clients and its partitions (2026-12-02)

A block channel names a run of the disk's sectors, and sector 0 on it
is the run's first. The driver's own channel is the whole disk;
`BlkReq.derive { first, count }` on any block channel returns a channel
to part of the caller's run, badged by the driver. The driver adds the
run's start to every sector it is asked for and refuses what falls
outside the count, so nothing a client sends can name a sector it was
not given: the run comes from the badge, which the kernel attaches.
When the last cap to a derived channel dies the driver forgets it.

This is all in `user/blkserve.zig`, shared by every disk driver (the
virtio driver and the memory disk today): the client table (12, the
driver's own channel among them), each client's buffer window, ring and
completion bell, the range checks for both transports, and taking ring
entries from the clients in turn. A driver hands it what its channel
delivers and gets back reads and writes to carry out, checked and in
the disk's own sector numbers.

A partition is such a channel. `user/parts.zig` (one instance per
disk, e.g. unit `blk-parts`) holds the whole disk, reads the table in
with `lib/parttable.zig` (a GPT, the one table this system reads or
writes; see below), and for `PartReq.derive { index }` asks the driver for a
channel to that slot's sectors and passes it on. A unit asks with
`{ tag: disk, unit: blk-parts, part: 1 }`. No read or write passes
through the partition service; it is in no data path. The table is
read again at every question. Holding the driver's channel is holding
the whole disk (an installer, a format tool); holding the partition
service's is being able to reach any partition but not the table or
the space between; holding a partition is that partition.

Decided on the way:

- **The driver enforces the range, not a service in between.** A
  service between a filesystem and the driver would copy every block a
  second time and take the ring away from the pair. The cost of this
  way is that a driver serves several clients, which is why that part
  is one shared file.
- **The submission bell is the driver's.** A thread is woken from
  `recv` by one bound notification, and a driver now has several ring
  clients, so `ring_sq_bell` no longer takes the client's notification:
  its reply hands back the driver's, the same for all. A client that
  rings it without cause costs the driver one look at each ring.
- **A buffer belongs to a channel, so a program derives its own.** The
  driver's channel is also init's and the partition service's. A
  program that does I/O on the whole disk beside them first derives a
  channel to all of it.
- A ring entry that is refused (outside the run, not a read or write)
  is now completed with an error. Before, it was dropped and its
  client waited for ever.

Found by the drill: init filed every derived give (`pin:`, `clock:`,
`netview:`, and now `part:`) at index 0 whatever its `index:` said, so
a unit given two partitions saw one. Not kept anywhere: which unit
holds which partition. Two units given the same one both get it.

**The table is a GPT, and only a GPT** (the user, 2026-12-02: modern
formats, no legacy ones kept beside them). `lib/parttable.zig` reads
and builds the header, its 128 entries and their checksums, and the
copies at the disk's end; the partition service falls back to the copy
when the header at the front or its entries are damaged, and says so in
the log. The old four-slot table is written only as the protective
sector a GPT requires and is never read: a disk carrying that table
alone has no partitions here until it is laid out again. Two partition
types matter: the firmware's boot partition (FAT; the Pi's bootloader
and x86_64 firmware both read it from a GPT) and moss's own
(`59737B65-A8FA-4EC0-A6D9-E521D6DAAD3C`, generated for it). The
library's tables pass `sgdisk -v`, and it reads what `sfdisk` writes.
Not handled: 4096-byte sectors. `tools/rpi5-sd.sh --format` lays a card
out this way: 512 MB boot, 4 GB moss (blank).

The drill is the second half of `blk`'s row (`user/partdrill.zig`):
one step writes a table with two partitions through the whole disk,
the next is given both by its unit file and checks each against the
whole disk underneath, over both transports, both rings at once, then
destroys the header at the front and asks the service again.

### The NVMe driver (2026-12-02)

`user/nvme.zig` (unit `nvme`): one namespace of one NVMe controller as
a disk, through `blkserve`, so it is derived and partitioned like the
others (`nvme-parts`). It stops the controller, gives it an admin
queue pair, starts it, reads namespace 1's size and block size, and
makes one I/O queue pair.

- **The controller does DMA, and only into this driver's own memory.**
  Queues, a page list and eight data pages are allocated once at
  start. A client's blocks are copied through those eight pages, so no
  address the controller is told is anyone else's, and with an IOMMU
  those pages are all it can reach. The cost is one copy per block.
- **One command at a time, polled.** The interrupt is not used. A
  completion's phase bit is read alone and the rest of the entry only
  once it has turned: copying the entry whole paired a new phase with
  the last command's id under KVM, and a good write was reported
  failed (once in a 6 GB row).
- **Refused:** a drive whose blocks are not 512 bytes. Not done:
  other namespaces, trim, power states, the drive's temperature.
- A device is an `nvme` by PCI class 0x0108 (`pcisvc`).

Drilled as the third pass of the `blk` row's partition drill, on a
64 MB QEMU `nvme` drive beside the virtio disk and the SD card, on
both ports and under the IOMMU row. On the Pi (2026-12-03, behind
the HAT's link, next section): a 488 GB drive identified and read.
The first image never saw a command complete, because the driver did
not clean the CPU's cache around what it shares with the drive (the
Ethernet driver's lesson, and QEMU models no cache). It now flushes a
submission entry after writing it, drops a completion entry before
each look, and does the same for data either way; no cache line is
written by both sides.

### RP1's interrupts (2026-12-03; on the board the same day)

RP1 has no interrupt wire to the SoC. Each of its 61 sources is sent
as an MSI-X message, which is a memory write by RP1: the source's
number, to a PCI address. Three things turn that write into an
interrupt line, and the question was who owns each.

- **The SoC's message block for this link** (`mip`, a platform device
  dtsvc registers): a write to its page with value n raises shared
  peripheral interrupt 128 + n, as a pulse. Six register writes at
  start (every message to the host, none to the firmware's processor,
  pulses), nothing per interrupt.
- **The host bridge's third inbound window**: the one PCI page
  (0xff_ffff_f000) sent to that block's page. Until now this window
  was closed, with a comment saying what it was for.
- **RP1's MSI-X table and its own interrupt registers** (`rp1_msix`,
  its first BAR; `rp1_irqcfg`, a page of its peripherals): for a
  source, where the message goes and what it says, and that the source
  is a level with acknowledgement: RP1 sends once and waits to be
  told the interrupt was serviced.

All three go to `pciebrcm` for this link (the `pcie-rp1` unit), which
already owned the link, RP1's configuration space and the decision to
let RP1 write memory at all. A device's driver asks it over the bus
channel it already holds: `BusReq.interrupt { line }` arms a source,
`interrupt_ack { line }` lets RP1 send again.

**The kernel learned one bit.** The line a source arrives on belongs
to the device capability (dtsvc registers the Ethernet controller with
line 32 + 128 + 6), is bound with `irq_bind` and masked from delivery
until `irq_ack`, as for every other device. What is new is that
`platform_register` can say a line carries pulses
(`platform_intid_edge`), and the interrupt controller is told so
before anything binds it. A pulse that arrives while the line is
masked is kept by the controller and delivered at the acknowledgement,
which is what makes the order below safe. The kernel knows nothing of
RP1, MSI-X or the message block; a message block's page is a device's
registers like any other, and the kernel never writes it.

**The order of an interrupt** (the Ethernet driver, `Gem.ack`): clear
the controller's status; tell the bus (RP1 may send again, and does at
once if something else is already pending); tell the kernel (the line
is delivered again). An event between any two steps is a new message
on a line that keeps it, not a lost one. The stack's
tenth-of-a-second clock still calls `poll`.

**First boot on the board:** every step read back as written (the
MSI-X table is in RP1's first BAR at offset 0, 61 entries; the source
register read enabled-with-acknowledge; the controller's status clears
by writing) and the first interrupt was a received frame. Then a
download ran at under 0.1 MB/s, where polling had given 2.8: 94 of 183
segments out of order. The interrupts were fine. They had exposed the
receive ring: a buffer was given back by writing its descriptor, which
writes the whole cache line, three neighbours included, as the CPU
last saw them. Polled every 10 ms the driver mostly ran between
bursts. Woken by the interrupt it runs in the middle of one, and wrote
stale neighbours over descriptors the controller had just filled.
Lesson: "it costs a frame now and then" was a statement about timing,
and the next change was a change of timing. The ring now gives
descriptors back a cache line at a time, when all four have been read
(the controller is stopped at the first of them, so it is not writing
there), and reads strictly in order. Measured on the board after it:
41.7 MB in 4 s (11.7 MB/s), 4 of 30086 segments out of order, no
retransmissions.

**When it cannot be armed**, the card is polled as before and the log
says which step said no: the units' gives are `optional`, the bus
answers `down`, the driver logs "polled". A source that will not go
quiet (20 000 interrupts in a second) is turned off at the controller
and left unacknowledged, with a log line: the console stays usable
for reading it.

Not built: one capability a source. Any holder of the bus capability
can arm or acknowledge any source. Arming one nobody bound delivers
nothing (the kernel masks an unbound line), and acknowledging
another's early costs that device a spurious interrupt; but it should
be as pins are, a channel badged for the one source, before a second
RP1 device takes interrupts.

**An interrupt for every frame cost more than the frame
(2026-12-04).** A download to nowhere ran at 63 MB/s where Raspberry
Pi OS took 82 to 110 from the same server. The service's tally
(`debug=net`): 8 192 frames in 157 ms, awake for 97 of them, 87 in
5 900 wakes for the card. Letting the card interrupt again is a call
to RP1's driver and a system call, 15 microseconds, paid three times
for every four frames. So after an interrupt the service now takes
frames from the ring for as long as they keep coming (`irqDrain`):
until 30 microseconds pass without one, or 500 in all so that clients
and the clock are answered; only then is the card let through
(`rearm`). The card is quieted before each look at its ring, so a
frame that comes after the last look has its status raised and RP1
sends for it at once. The virtio card is acknowledged whole before its
frames are taken, as before, and does not linger.

The same run broke the card. The driver's guard against a source that
will not go quiet counted every interrupt and turned the card off at
20 000 in a second; 53 000 frames a second is 38 000 interrupts. The
first download that lasted a whole second finished polled at
0.7 MB/s, and so did the next. Earlier ones had passed by being over
in two thirds of a second. The guard now counts interrupts that found
no frame come or gone since the last. Neither change can run under
QEMU (the driver is the Pi's), and neither has a test.


### USB: the host controller's driver (2026-12-07)

Stage 1 of USB: one program, `user/xhci.zig` (unit `usb`), owns an
xHCI host controller and every port on it, as a disk driver owns its
controller. The PCI service names the function by its class (0x0c03,
programming interface 0x30) as device kind `xhci`; nothing in the
kernel knows what it is.

What it does: takes the controller from the firmware (the "legacy
support" capability, for a PC whose firmware drove the keyboard),
resets and starts it, and for each device on one of its ports resets
the port, has the controller give the device a slot and an address,
and reads the device's own account of itself with control transfers:
the device descriptor, the first configuration, the maker's and
product's names. `lib/usb.zig` is the reading of those (host-tested,
no hardware in it); a run of descriptors that lies about its lengths
is walked no further.

All the memory the controller touches is the driver's own DMA memory:
the context table, the command and event rings, and four pages a
device (its two contexts, its control endpoint's ring, a page its
descriptors land in). A command or a control transfer is waited for
by reading the event ring; what was not asked for raises the
interrupt, which is how a device plugged in or pulled out later is
found. The cache is flushed around everything the controller reads or
writes, as the NVMe driver does, for boards that are not
cache-coherent.

The `usb` drill (both ports): QEMU's `qemu-xhci` with a keyboard on
it; the driver reads the keyboard at start, the runner plugs a tablet
in over QMP and pulls it out, and the driver, told only by the
interrupt, reads it and then forgets it (Disable Slot).

**A device's interfaces are driven by another domain (2026-12-07).**
The controller's driver stays the one owner of the controller and of
every ring. What a class's driver gets is a channel held to that class
of interface, as a pin's or a partition's channel is held to one pin
or one run of sectors: a unit file's `{ tag: usb, unit: usb, class: 3,
protocol: 1 }` has init ask the controller's driver to `derive` it,
and the badge the minted channel carries is the holder, never a word
in a message. A holder may list the interfaces of its class (and
protocol, where the channel is held to one), `open` one (the device is
configured, its first interrupt endpoint towards the host made known
to the controller with Configure Endpoint and asked from then on),
send it a `control` request (checked to be the class's own, to that
interface, with no data), and wait in `next`, which is kept open by
its reply token until a report comes or the class's interfaces change.
A report rides in the reply (sixteen bytes at most; a boot keyboard's
is eight). No interface has two holders. `class: 0` is a channel that
may only ask what is plugged in, which is what the shell is now given:
the unit's plain channel is the supervisor's, and it is the one that
may derive.

An interface's id carries which plugging-in it belongs to, so an id
kept past its device's unplugging names nothing.

**Keyboards and mice: `user/usbhid.zig`.** One program run twice, as
the virtio keyboard and tablet each have a driver: the keyboards'
(unit `usb-keys`, held to protocol 1) and the mice's (`usb-mouse`,
protocol 2). So the mice's driver cannot read what is typed, and each
serves one protocol to one reader: `ConsReq` bytes through the same
`shared.keyboard.Decoder` the virtio keyboard's driver uses, and
`PtrReq` frames. (The two protocols' first tags are the same number,
which is what ruled out one domain serving both on one channel.) Every
device is put in the class's boot protocol, whose reports have a fixed
shape (`lib/usb.zig`'s `hid`, host-tested): the device's own
description of its reports is not read. A mouse says how far it moved
and the pointer protocol is a position, so the position is kept in the
mice's driver. A thread for each controller waits in `next`; the first
thread serves, holding its reader's `read` open by token.

The `usbhid` drill (both ports): QEMU's USB keyboard and mouse and no
other input device; the runner moves the mouse, presses its button and
types `a` over QMP, and each driver says what it read.

Not done: nothing reads these on a machine whose keyboard is USB (the
compositor takes one source of keys and one pointer, and they are the
virtio ones; the Pi has no display yet). The two units are started
with the `serial` profile only so that `usb-tally`'s `reports` column
shows a device's reports arriving. A held key repeats in the keyboards' driver (2026-12-07): the
device says down and up only, so a third thread files the key again
after 400 ms and every 33 ms, and waits on a bell while nothing is
held. Also not done: the keyboard's lights, devices with no boot
protocol.

**The cache and a transfer's buffer (2026-12-07, paid for on the Pi
5).** DMA memory is cached memory on aarch64, and `dc civac` writes a
dirty line back as it drops it. So a buffer the device is about to
write must be flushed BEFORE the transfer as well as after: zeroed and
left dirty, its zeros were written over the device's answer by the
flush that was meant to let the answer be read, and a mouse's
descriptor came back as eighteen zeros with the controller reporting
success. QEMU models no cache and cannot show this.

**Asking what is plugged in (2026-12-07).** The driver serves
`UsbReq`: how many devices, and each one's port, speed, numbers, class
and names, a reply at a time (three words: no buffer is shared for a
list this short). Reading only. The serial shell is given both
controllers' drivers (tag `usb`) and `usb` lists a row a device;
`no_usb` where no controller came up. Every give of the unit is
optional, so the profile runs on a machine with no controller and the
service answers that nothing is there. The `serial` row has a
controller and a keyboard and types `usb`.

Two more commands say how the driver stands, whatever the log's level.
`usb-ports` is a row a port, plugged into or not: its status register
and what that says (power, connected, enabled, over-current, the
wire's state, the speed). `usb-tally` is a row a controller: whether
its interrupt is armed, interrupts taken, port-change events read, the
controller's status and command registers and, on RP1, Synopsys's
registers around it. Before the driver answers how many devices there
are it looks at the ports itself: a port whose state is not the one it
last acted on is read then and counted as a find. A machine whose
interrupt does not arrive so still answers truly, and the count says
that it does not (the Wi-Fi driver's "clock finds" are the same idea).
A port with something in it is looked at once, until it is pulled out:
a device that could not be read is not tried again at every question.

**RP1's controllers on the Raspberry Pi 5 (2026-12-07). NOT YET RUN ON
THE BOARD.** The two are devicetree nodes (`usb@200000`, `usb@300000`
under RP1), not PCI functions: `dtsvc` registers them by path as kind
`xhci`, each with the machine's line for its RP1 interrupt source (31
and 36) and that source number as the word that goes with the device,
which the driver hands to the link's driver to arm and acknowledge it
(as the Ethernet driver does with source 6). Units `usb` and `usb1`.
Their DMA is through RP1's IOMMU as the Ethernet's is: the kernel
grants the driver's pages because the device's registers are in RP1's
window, and the addresses the controller is given are above 4 GB,
which the driver checks the controller takes.

Around the xHCI registers are Synopsys's own (Linux's dwc3), and the
driver sets them before anything else: host mode, and what the board's
devicetree asks of Linux's driver, as constants (no receiver detection
in P3, the enhanced NAK and the two park-mode bits, the AXI pipe limit
of 8, the transmit threshold of 2 packets and burst of 8). It also
hands pins 42 and 43 (the sockets' power switch and its over-current
line) to the controller, function "vbus1". The transceivers are kept
awake while this is done and let sleep again after it (the SUSPHY
bits, as Linux does). Not done of what Linux does: the frame-length
and reference-clock adjustments (the tree names none).

The interrupt is armed as a pulse (`BusReq.interrupt`'s `edge`): the
devicetree gives both sources as "edge rising", and Linux's mfd/rp1.c
arms such a source with no acknowledgement so that RP1 sends a message
at every pulse. Armed as a level with acknowledgement, which was all
the link's driver knew, a pulse that came before the acknowledgement
of the one before was dropped, and since the controller does not pulse
again while its interrupt is still pending, nothing more came until
something else read the event ring.

A pulse needs the line to fall first, and the controller's line is up
for as long as its pending bit (IMAN's IP) is set. Every event sets
it, those the driver reads by polling in the middle of a command or a
transfer too, and reading an event does not clear it. So a class
driver's first requests, answered by polling, left the bit set and
the line up, and no report or plug-in after that was heard (the board
showed `reports` 0 with the mouse started, and a mouse that lit only
some of the times it was plugged in). `service()` runs after every
turn of the driver's loop, not only after an interrupt: it clears the
bit, reads the ring, acts, and goes round until a pass that cleared
the bit read nothing after. QEMU cannot show this: its line is a
level there, or a message an event.

Two more of the same family, from the run after (reports arrived; a
replugged mouse stayed dark until `usb` was asked). The event-handler
mark (ERDP's EHB) is cleared on every pass of `service()`, read
anything or not: while it is set no event raises the pending bit, and
an event read by polling just before the controller set the mark left
it set with nothing to read. And a port that is connected and was
connected is not taken to hold the same device: if it says its
connection changed, or is no longer enabled under a device this
started, the old device is forgotten and the one there is started.

Run on the board (2026-12-07): both controllers start, the sockets
have power, the interrupt arrives, a mouse and a drive are read. Each
controller has three ports. Controller 1's port 1 is the top blue
socket's USB 2 wires and controller 0's port 1 the bottom blue
socket's, and port 3 of each is its blue socket's USB 3 wires; the
black sockets are not mapped (the test board's look damaged). A USB 3
drive came up at high speed on the USB 2 wires while the transceivers
were left awake after setup, and at SuperSpeed on port 3 once they
were let sleep: with "no receiver detection in P3" set, the
transceiver has to be allowed into its low power states for a USB 3
device to be found at all.

Not done: bulk endpoints (a drive is listed and cannot be read); hubs
(a device behind one is not seen); devices that need a split
transaction; more than 16 devices a controller.

### Wi-Fi: what is built before the board has said anything (2026-12-05)

The Pi 5's radio is a CYW43455 on SDIO. A night's work on it had no
board to run on, so everything that could be made to stand on
something else was, and what could not is one program that says what
it finds.

**The layers, and which are a chip's.** The handshake that proves a
passphrase (`lib/wpa.zig`) knows no chip: it takes the EAPOL frames a
driver received and returns the frame to send and the keys to
install. SDIO (`lib/sdio.zig`) knows no chip and no controller: it is
handed a type that issues commands and moves data. The chip
(`lib/bcm43.zig`) knows the Broadcom family and nothing of the board.
The board is three small things: the SoC's pins (`socpins`, the
protocol `rp1pins` already speaks, with a `pull` request added), the
controller (`user/sdiohost.zig`), and a unit file that names which
pins and which controller. A different chip replaces one layer.

**What each is proved against.** The handshake runs against the access
point's side made by `tools/wpa-vectors.py`, which shares no code with
it (Python's `hashlib` and `hmac`, `openssl` for AES), and its
passphrase key against the standard's example and `wpa_passphrase`.
SDIO and the chip run against models: `sdio.TestCard` decodes CMD52
and CMD53 and refuses what the specification refuses (a block command
with the wrong block size, a function used before it is enabled); the
chip's model (`lib/bcm43_test.zig`) is a backplane behind function 1
with a table of cores, wrappers, memory, and a firmware that starts
only if the image, its settings and its first word are where they
belong, then answers control messages. That model is written from the
same reading of Linux's `brcmfmac` as the driver, so it proves the
driver consistent with the reading and nothing more. It still found:
a processor "released" twice (the model started it on any write that
left it free; a core runs from the moment it leaves reset, not at the
write after); a frame of more than one block arriving as two commands
(function 2 is a pipe, and the model had taken each command for a
frame).

**What the pin driver does not let its holder know.** The number that
connects a pin to the SD controller differs between two steppings of
the SoC and, on one of them, between pins (4 for four of the lines, 3
for two). The holder of a pin is a network driver and should not carry
a table of SoC steppings, so `function { alt: 1 }` to `socpins` means
"the peripheral this pin is for", and the tables are the driver's. The
stepping arrives as the device's kind (`soc_pinctrl` or
`soc_pinctrl_d0`), from the devicetree's name for the block.

**The probe.** `start wifi-probe` connects the lines, powers the chip,
resets the controller, and runs the driver's stages (card, identity,
cores, memory, firmware, first messages, a scan that lists every
network in range and what it would take to join it), logging each and, on a
failure, the stage, the last value read, the last SD command that
failed and the controller's error bits. It exits with the chip off.
It is how the questions only the board can answer get answered in one
run: what the controller's capabilities register says its clock is
(the tree masks two bits of it for Linux, which would make 200 MHz
read as 8; the probe divides the tree's 200 and so can only be slow,
not fast), and whether the chip is where the reading says.

**The firmware** is Cypress's and not ours to vendor: fetched at a
pinned tag with digests checked (`tools/fetch-wifi-firmware.sh`), put
in the boot archive only when the build is the Pi's and the files are
there, read by the driver from the archive it is granted. A build
without it says so at the step that needs it.

The board's first word (2026-12-05) was about none of it: `start
wifi-probe` was refused, "give failed: device". Root collects what
the enumerators register into a table of 16, the Pi had registered
exactly 16, and the loop that fills the table stopped at full without
a word. Three more devices (a pin block, the SoC's pins, the Wi-Fi
controller) pushed the last three out, and one of those was not new:
the message block of the link RP1 is behind, an optional give, so
that build quietly ran the Ethernet card polled. Lesson: a table that
was exactly full is a limit nobody was told about. Root holds what the
kernel's table holds (32), and when an enumerator has a device root
has no room for, root says so.

Its second word (2026-12-06): everything up to a running firmware
works as written from the reading, on the first run that got that
far. The model did what a model can: the code was self-consistent, and
the reading was right where the board has tested it. What stopped the
run was a decision, not a bug in the reading: a frame header that
fails its check was returned as an error, and the probe treats an
error as the end. A bus that can garble a frame is not broken; the
driver now counts the frame, keeps the first bad header for the log,
asks the chip to send again and goes on.

Its third (2026-12-06): a scan, ten networks in under a second. And
the bad header was not garbled at all. It was a superframe, several
frames sent as one read, announced by a descriptor frame the library
passed over; Linux's driver asks for these (`bus:rxglom`) only on
some hosts, which read here as "off unless asked". This firmware
sends them unasked. Lesson: what the reference driver switches on is
not thereby off by default; the device decides, and a driver has to
take what the device may send. `readFrame` keeps the descriptor's
list of the room each frame takes and walks the superframe by it,
checking each frame's own header.

**Joining (2026-12-06).** The card is the network service's, as the
Ethernet is: `Nic` has a third arm (`user/nic/bcmwifi.zig`) and
`net-rp1` a second interface. Who owns what: the service holds the
SD controller (device `sdio`), seven pins from `soc-pins`, and the
boot archive for the firmware; a shell holding the service's control
endpoint may say which network (`wifi_scan`, `wifi_join`,
`wifi_leave`); any view may read (`wifi_status`, `wifi_networks`).
The passphrase crosses once, in the caller's buffer, and is wiped
there when the key has been made of it; the service keeps the key
while it wants the network and wipes it when it leaves or is refused.

Between chip and stack sits `lib/wifista.zig`, which has no bus and
no clock of its own: the caller says the time and supplies the
handshake's random bytes, so the whole of it runs in a host test
against the model chip and a model access point that plays the
reference handshake. What it decides:
- A join is the firmware's (`SET_SSID`); the handshake is ours. The
  firmware's supplicant is told to stay out, the station's RSN
  element is given to the firmware for its association request, and
  the access point's is read back from the firmware (`bss_info`)
  after association, so the third message is held to what the
  network announced. A passphrase given for a network that turns
  out to be open is refused, not joined in the clear.
- The chip's callbacks only leave notes. They run inside the chip's
  `poll`, with its receive buffer in use, so nothing in them may
  issue a command; what they noted is acted on after.
- State is set before the command that causes it. A join's outcome
  and a scan's results can arrive with the command's own answer,
  and the first cut, which set "joining" after, missed both (the
  model found it).
- Wrong passphrase is a silence, not a message: the access point
  never sends its third frame. Ten seconds of that is the answer,
  and it is not tried again unasked; a network that was not found or
  was lost is.
- A card that does not come up does not end the service. Every other
  arm exits when its card fails; this one shares the service with the
  Ethernet the machine is updated over.

The wireless interface asks for a lease when its link comes up and
drops the lease when the link goes (the next network may be another).
The card is polled: the service's clock runs every 10 ms while the
card is up, and a look at it is rate-limited to one a millisecond
because the service polls its cards on every request it answers.

**Saved networks (2026-12-06).** Joined on the board first: the 5 GHz
WPA2 network, channel 36, a lease on `net1`, on the first attempt.
Then the networks the machine joins by itself, where the user said
they go: the system's settings on the encrypted volume.

- **The file** is `conf/app/wifi.msh` (`lib/wifinets.zig`): a name and
  the key its passphrase makes with it, not the passphrase. The key
  opens that network and says nothing of where else the passphrase is
  used. An entry with no key is an open network; a name the file's
  strings would not carry as written is in hexadecimal.
- **Who writes it:** the owner's shell, which is given `conf/app`
  writable beside the service's control endpoint. `wifi-join NAME`
  uses the saved key, or asks for the passphrase at the console
  without showing it, makes the key itself and hands the service the
  key. So the service is never shown a passphrase, and `wifi_join`
  carries a key where it carried one. A network that was joined is
  saved; `wifi-saved` lists, `wifi-forget NAME` takes one away. A
  line that begins `wifi-join` is not kept in the shell's history
  (it may still hold a passphrase as its second word).
- **Who reads it:** the network service, through the read-only view
  of `conf/app` it already had for `net.msh`, at its start and when
  the control endpoint says `wifi_reload`. Its unit takes a view of
  the system volume, so it starts after the volume is opened and
  there is no moment at which it could join before.
- **Joining by itself** is the card arm's (`bcmwifi.zig`), not the
  station's: the station knows one network and asks for it again when
  it goes quiet, which with a list is the wrong thing, since another
  of them may be the one in range. With a saved network wanted and
  quiet, the arm tells the station to give up, scans, and joins the
  loudest saved network the scan heard (every 20 s while there is
  none). A network of a saved name is only joined if it is protected
  the way its entry says: a saved protected network that now stands
  open is not it, and anyone can stand one up under the name. A saved
  key the network turns down is passed over until the list is read
  again, and the log says so once. `wifi-leave` holds all of this
  off until the next `wifi-join`: left by someone who meant it.
- `mkdir: true` on a view now makes the directories above it too
  (`conf/app` on a volume that had no `conf`): without it the
  service's optional view of its settings was skipped on a new
  volume, and it would have read nothing.

**Which access point (2026-12-06, the board's second try).** With the
list saved, the board said "no network called Nexus-5G answered" while
its own scan listed the name twice: 2.4 GHz at -26 dBm, WPA3 only, and
5 GHz at -41, WPA2. Given a name alone the firmware takes the loudest
and gives up when that one will not have it; the first join had worked
because the 5 GHz radio happened to be the louder that day. The
station chooses now, and the firmware is told the address: the loudest
access point of that name protected as the caller said, joined by
address and channel (`SET_SSID` with the association parameters, as
Linux sends them). A join with nothing heard in the last 30 s scans
first. A name heard only protected another way is "not protected the
way that was asked for", and is not asked for again; before, that
could only be found out after associating.

**More than one interface (2026-12-06).** The route took the first
interface that was up and on-link, and "up" is "holds an address".
With the cable pulled the Ethernet still held its lease, so everything
went to a dead link and timed out while Wi-Fi sat joined beside it.
What the stack does now, in `net/dhcp.zig`:
- **An interface with no link carries nothing**, whatever address it
  holds. The route and the default source address pass over it.
- **Of several that reach a destination, the fastest** (the user,
  2026-12-06: default to the one most likely to perform best, with
  failover). `Nic.mbps` is the rank: a cable's negotiated speed; for
  the wireless card 20, which is what it moves as driven today, not
  what its radio could do; a virtual card stands as a fast cable. Of
  two alike, the first. So the cable is used while it is in, the radio
  takes everything new when it is pulled, and the cable is first
  again when it is back. The rank is an expectation, not a
  measurement; nothing is measured yet.
- **A connection stays on the interface it was made on.** A packet
  whose source is one interface's address leaves by that interface or
  not at all (`routeFrom`): sent by another, its answer goes to the
  first one's address. A connection made over the cable waits when the
  cable is pulled, goes on if it comes back, and gives up by
  retransmission like any whose far end went quiet. It is not moved to
  the radio: its address is the cable's.
- **A cable that comes back keeps its lease and asks about it**
  (`linkBack`): the same network is the likely one, so the address
  stays in use and the server is asked at once. No confirmation in
  20 s (a switch holds a new link's port back for several), or a
  refusal, and the lease is dropped and asked for afresh. The radio's
  lease is dropped when its link goes, as before: its next link may be
  any network.

**Polling the card, second cut (2026-12-06).** First numbers from
the board: 1 to 2.8 MB/s, and long fetches stalling. Fixed by reading
the code, before any log of a stall:
- `Chip.poll` stopped at 50 frames and forgot there were more. The
  firmware raises "a frame" when the first arrives, not for each, so
  the rest sat until new traffic. It remembers (`more`) and the next
  call reads on.
- An error from one look (`Station.poll`) tore the network down, and
  the lease with it. A look that fails is counted; the frame the bus
  failed on is refused back to the chip to be sent again; eight
  failed looks in a row, or a halted firmware, is the end.
- The arm keeps looking while frames come, to 3 ms a call: without
  an interrupt a burst otherwise waited for the 10 ms clock.
- Every five seconds in which the card moved 2 000 frames or a fault
  counter changed, the log has the tally: frames each way, looks and
  empty looks, and each kind of loss.
**The chip's interrupt (2026-12-06).** The card was built polled, and
the claim made on the way that the chip "has no interrupt" was wrong
(the user asked): the chip asks in-band, on the second data line
between transfers, the controller has a line of its own in the
devicetree, and `dtsvc` could always hand a platform device's line
over (the UART's). What it took, all outside the kernel:
- `dtsvc` registers `/axi/mmc@1100000` with its interrupt.
- The card's common register 4 enables the interrupt for the card and
  the chip's two functions; the controller signals the card interrupt
  and no other status (commands and data are still waited for by
  reading the status register).
- The arm binds the line to the service's one notification, and the
  kernel masks it on delivery. The first cut took the controller's
  card-interrupt status for the line's level, falling when the chip
  had been seen to. It is not: on four lines the controller latches
  what it sampled, and holds its interrupt up until the status's
  enable is taken away. The board said so at once ("5001 interrupts
  in a second that brought nothing: turned off; polled from here"),
  and every run until then that was thought to be by interrupt was
  polled. Now the arm takes the enable away when it notes that the
  chip asked, the stack's pass looks at the chip, and then the enable
  is put back and the kernel told to deliver again, which is what
  Linux does around every service. Frames one look left behind are
  not asked about again by the chip, so the arm signals the
  notification itself for them.
- Requests no longer look at the card; the clock still does, every
  10 ms, and the tally says how often only the clock found frames. An
  interrupt that comes 5 000 times in a second with nothing to show
  is turned off, as the Ethernet's is.

**The bus at DDR50 (2026-12-06).** With the interrupt the board moved
15 MB/s; Raspberry Pi OS on the same board and access point moved 21
to 30. The bus as driven here (high speed: 50 MHz, one edge) carries
25, so Linux was past it, and the devicetree says how: the
controller's node has `sd-uhs-ddr50`, data on both edges, 50 MB/s.
The sequence is Linux's (mmc/core/sdio.c, core.c, host/sdhci.c; the
bcm2712 part of sdhci-brcmstb.c adds nothing to it for SD timings):
- CMD5 says the host can signal at 1.8 V. A card that answers that it
  will change is told to (CMD11) and holds its first data line low;
  the controller stops the clock, sets its 1.8 V bit, waits 10 ms,
  starts the clock, and the line must come back. A card already at
  1.8 V does not offer, and the mode is asked of it all the same.
- If the card's common registers are revision 3 and its UHS register
  offers DDR50: four lines, the speed register's select set to DDR50,
  the controller's mode with the clock stopped, 50 MHz. No tuning;
  that is for the single-edge modes above 50 MHz.
- `lib/sdio.zig` does this for a host that declares it can
  (`wantsDdr50`, `lowVoltage`, `setDdr50`); the model card has both
  outcomes of the voltage change.
- When the card does not come up that way (anything from the card's
  start to the firmware running), the log says at which step, the
  card's power is cut, and it is brought up at high speed. Stated, not
  silent: the log's `bus:` line says which mode the card is in and
  what the card said of itself.

**The first join at each start (2026-12-06).** At every start the
log had "no network called … answered" a second after the card came
up, and the network was joined on a later try. That first ask is by
address, of an access point the scan had heard a moment before, and
the firmware's event says it failed. Why is not known (the event's
status and reason were being thrown away; they are kept now and
`wifi-tally` shows the last). What is done about it: an access point
that was heard is asked twice more, 300 ms apart, before the station
says anything; one that says no three times is "not found" as before.
The service's wait for a network, which was counted from the cable's
link, is counted from the wireless link too, and a cable that is out
is not waited for once the wireless interface has its lease.

**What the link is (2026-12-06).** `wifi` says `standard`, `width_mhz`
and `rate_mbps`, so a measured speed has something to be judged
against. Three sources, and they differ in how current they are. The
standard is read from the joined access point's record at the join:
its "VHT capabilities" element on 5 GHz is 802.11ac, its "HT
capabilities" 802.11n, neither is 802.11a or g by band; it is what
the access point offers of what the chip does, not something the
firmware reports as agreed. The width is in the same record's channel
word (bits 11 to 13: 20, 40, 80, 160 MHz). The rate is the firmware's
own (`BRCMF_C_GET_RATE`, in half megabits a second), asked each time
`wifi` is, since the firmware moves it with the signal; it is the
rate frames are sent at on the air, which a transfer sees about half
of at best.

`wifi-tally` (any view) answers how the card is being driven (bus
mode, interrupt or clock) and its counts as text. The Pi boots
`quiet`, so the log's informational lines, the `bus:` line and the
five-second tally among them, are not shown there; two rounds were
read without them before that was noticed.

Not done: sharing load among interfaces; noticing a link that is up
and leads nowhere (a gateway that stopped answering); telling a
waiting connection at once that its interface is gone.

Not done here: `wifi-forget` of the network joined now does not leave
it; the saved list is one for the machine, not per user; a prompt
with no echo exists only in the serial shell.

### The Pi 5's external PCIe link, and what confines it (2026-12-02)

The link the M.2 HAT is on (`pcie@1000110000`) has no IOMMU, and the
bootloader resets it on the way out. Three programs and one kernel
block make an NVMe drive on it usable and confined. NOT YET RUN ON THE
BOARD.

- **`dmapool` (kernel, aarch64).** 4 MB of memory taken once and never
  given back. A domain handed a device whose registers lie in that
  link's memory window gets its `dma_alloc` pages from this block and
  nowhere else, mapped unowned and not charged to it. One holder at a
  time; the holder's death frees the block for the next but its pages
  stay the block's, so a device still writing after its driver died
  writes there.
- **`pciebrcm` with `arg: 1` (unit `pcie-ext`).** Brings the link up
  from reset in the vendor kernel's order (bridge reset, the shared
  calibration if it does not say done, the PHY's clock generator over
  MDIO, the device's reset line, the wait for the link), finds the one
  device behind it and, if it is an NVMe drive, puts its registers at
  the start of the link's memory window. It opens **no** inbound
  window until the device's driver asks to be a bus master
  (`BusReq.master`); then it sets exactly one, to the block
  (`dma_window`, a syscall for the holder of this controller only).
- **`brcmreset` (unit `soc-reset`).** The one owner of the SoC's reset
  block, handing out single lines (`reset: 43`) from a list of one:
  the external bridge's. RP1's bridge is in the same block and is not
  on the list.
- **`nvme`**, unchanged but for asking the link's driver first when it
  is given one (`{ tag: bus, unit: pcie-ext, optional: true }`).

What is trusted with what: the drive and its driver with the block and
nothing else, by hardware. The bridge driver with setting one window
right: the kernel cannot check that register, which is the driver's.
That is the difference from RP1's link, where the kernel itself
programs the IOMMU.

Not described by the devicetree, so registered by `dtsvc` on the
strength of the controller's node: an `nvme` device at the window's
start. On a Pi with no drive the units are still "for this machine";
the link's driver finds it down and says so. The tree marks the
controller disabled, which is the firmware's word to Linux.

### The installer (2026-12-03)

`sysinstall` puts the system a machine booted from onto another disk.
It is a unit like any other (`user/sysinstall.zig`,
`conf/units/sysinstall.msh`): its file gives it the source's boot
partition and the whole target disk, and that is all it holds. No
filesystem, no console, no network. Which disks are a unit file's
decision (today one file: the SD card's boot partition onto the NVMe
drive); a USB drive as target is another unit running the same program,
because the program speaks only the block protocol.

What it does, and what it leaves to the first boot:

- "The system" is the boot partition. The kernel image there carries
  the boot archive, and a system partition is filled from the archive
  on its first boot (init's store install). So the installer copies the
  boot partition and leaves the new system partition blank (its first
  4 MB zeroed: no key record, no filesystem). The first boot from the
  target asks for a new passphrase, formats, installs. What was written
  on the source since it was installed (settings, users, homes) is NOT
  carried over.
- The copy stops at the last cluster in use (`lib/fat.zig` reads the
  table; the Pi's 512 MB partition holds about 45 MB). The target's
  boot partition is the source's size.
- The copy's `cmdline.txt` has its `root=` GUID rewritten to the new
  system partition's, in place: the same 36 characters in the file's
  first sector, so no FAT structure is written. `lib/fat.zig` is a
  reader and stays one. A command line with no `root=` is refused.
- New GUIDs for the disk and both partitions (the kernel's generator).
  Source and target can both be present at the next boot without two
  partitions answering to one name, which init refuses.
- The old table (both copies) is destroyed first and the new one is
  written last, its front header last of all. A run that stops part way
  leaves a disk with no table, which nothing takes for a system.

Consent. The unit is lazy and writes nothing when started. The shell's
`sysinstall` (in `workcmds`, so scripts have it too) reaches it through
init: with no argument it returns the plan (the target's size, whether
it has a table now, how much will be copied); `sysinstall N` runs it,
and N must be the target's size in MB as the plan gave it. Who may do
this is who holds the machine's init: the console shell does, a user's
session (its own init) does not. The protocol underneath is the
shell's service call (`WorkReq`), a string in and a record out, in
steps of about 2 MB so no call is long.

The drill (`install` row, both ports): a card whose boot partition the
runner builds (a FAT32 volume with a command line, a kernel of a known
pattern, and unused clusters between), a drive carrying another
system's table and junk where the new system partition will start. A
script asks for the plan, is refused a run with the wrong number, and
installs. The runner then reads the drive from the host (the table,
the copy byte for byte, the command line, the blanked start) and boots
from the drive alone under the fs drill, the system partition found by
its new GUID.

Lesson, found by this drill and nothing to do with installing: **a
DMA address is a bus address, and a bus has addresses that are not
memory.** With an SMMU the address a device uses for a driver's DMA
page is the page's address in the driver (the device walks the
driver's own tables). Those were handed out from 0x1000_0000, which is
also where QEMU's aarch64 machine puts its PCI memory window, so a
drive's registers and a driver's DMA page could have the same bus
address. The installer's first write (34 sectors, five pages) put its
fifth page on the NVMe drive's own BAR, and the drive refused the
transfer. Nothing had moved more than four pages through that driver.
DMA memory is now mapped from a base the port names
(`dma_window_base`, 32 GB on aarch64), outside every 32-bit PCI
window. x86_64 keeps the ordinary base: its PCI windows start at 2 GB,
which a domain's windows do not reach today; that is a margin, not a
rule, and is on the Open list.

On the Pi (the user, 2026-12-03): installed from the card onto the
HAT's NVMe drive, and the board booted from the drive. The bootloader
reads the table and the copied FAT there as it does on the card.

### Updating a system (2026-12-03)

A system is updated by replacing the kernel image on the boot
partition it started from: the image carries the boot archive, so the
next start runs the new programs and init's store install brings the
system partition's copies along. What is on the system partition
otherwise (settings, users, homes) is untouched.

**An update is a manifest** (`lib/update.zig`): one small file of mshl
data giving the board, a version for people, a build number that only
grows (the build's time in seconds), what changed, and for each file
its name, size and SHA-256. Everything else is checked against it, so
authenticating an update is authenticating that one file: a signature
over its bytes, `manifest.sig` beside it (below).

**Who does what.**
- The server is any web server holding `BOARD/manifest.msh` and the
  files beside it. `tools/rpi5-update.sh` builds the Pi's image
  stamped with what it is, writes the manifest (the changes are git's
  commit subjects since the last one published) and serves the
  directory.
- Every image says what it is in `conf/build.msh` (board, version,
  build), written by the build. A plain `zig build` is "dev", build 1,
  so the gate's images do not change with the clock.
- The shell's `update` (mshl, `conf/msh/update.msh`, sourced at the
  prompt's start) is the part with the network: it reads the server
  from `conf/update.msh` (`update-server URL` writes it), fetches the
  manifest into `state/update`, compares builds, shows the changes,
  asks (`confirm`, new: a yes or no from the console; a program with
  no console is answered no), fetches the files, and calls
  `update-apply`. `update-check` stops after saying what there is;
  `update-now` does not ask.
- `sysupdate` (`user/sysupdate.zig`) is the one holder of the boot
  partition (`{ tag: disk, boot: blk }`, new: the firmware's partition
  on the disk that holds the system partition the boot named). It has
  no network. `update-apply DIR` hands it a read-only view of the
  directory, and everything that decides is done there, from what it
  reads itself: the manifest is signed by the key this image trusts
  (below); the manifest parses; it is for this board and not
  older than what is running (from `conf/build.msh` given by its own
  unit file, not said by the caller); every file named is one an
  update replaces (the kernel image: no manifest rewrites the command
  line); each file has the manifest's size and digest; each is written
  (`lib/fat.zig` `replace`), read back through its own chain and
  hashed again.

So a shell that is wrong, or a network that lies, can make an update
fail and cannot make the service write something the manifest does not
describe; and with a key in the image, cannot present a manifest of
its own either.

**Who vouches for an update** (`lib/updatesig.zig`). A manifest is
signed with Ed25519 over a label and its bytes exactly as published;
the signature is `manifest.sig`, 128 hex digits. The private half is a
seed in a file on the publisher's machine (`tools/rpi5-update.sh
keygen`: `~/.config/moss/update.key`, never in the repository or on
the server; `moss-updatesign` makes it, says its public half, signs).
The public half is built into every image as `conf/update.key`
(`-Dupdate-key`, which the Pi's scripts pass when the key file is
there), and `sysupdate` is given that file by its own unit (`{ tag:
trust, file: conf/update.key }`): whose word it takes is the image's
to say, never the caller's and never the server's.

- The service checks the signature first, before the manifest is read
  as anything but bytes: what an unknown party wrote is not parsed. No
  signature, something that is not one, or one that is not this key's
  over these bytes are three refusals with three reasons.
- The check is in the service because that is where the write is. The
  shell asks for the same verdict before it shows anything
  (`update-verify DIR`, the service's "check": nothing written), so a
  forged update stops before its changelog is shown and before 43 MB is
  fetched; but that is a courtesy, and `update-apply` decides again.
- **An image built without a key takes unsigned updates, and that is
  written down, not defaulted:** `conf/update.key` then reads `{
  updates: "unsigned" }`, the service says so when it starts, the
  description a person is asked about says "NOT signed ... nobody
  vouches for this one", and every answer carries `signed: false`. A
  file that reads as neither (missing, half a key, a key beside
  "unsigned") is no answer: the service does not start. There is no
  path from "could not read my key" to "unsigned will do".
- A true signature does not make an old update new: the build number
  is inside the signed bytes, and a manifest older than what is running
  is refused after its signature holds. That is the answer to a server
  (or a network) replaying a genuine old update to bring a fixed fault
  back.
- Plain HTTP is then enough for integrity: whoever alters the manifest
  cannot sign the result, and every file is held against the manifest.
  What HTTP still gives away is what is being fetched, and it lets the
  path hold an update back (a system told "nothing newer" cannot tell);
  those are HTTPS's and a freshness check's to fix, not the
  signature's.
- What the key does not cover: a system first takes signed updates
  from the first image built with the key (one built before has to take
  that image once, unsigned or from the card); changing the key is the
  same step again (an update signed by the old key whose image carries
  the new one); and whoever can write the boot partition was never
  held out by any of this.

The gate's key: `conf/update-drill.key` is in every image, with its
private half in the source (`drill_seed`), and the service is given it
in place of the image's own only under the boot profile `updkey`. A
profile is named on the kernel's command line, which is a file on the
boot partition: whoever can change it can already replace the kernel.

**Replacing a file on FAT without a window** (`replace`): the new
bytes go into free clusters; the clusters are chained in both tables;
the device is synced; ONE sector is written, the directory entry with
its first cluster and size changed together; synced again; the old
chain is freed. Firmware finds a file through its directory entry and
nothing else, so at every point the file is the old one or the new
one, whole. A host test cuts the sequence after each possible number
of writes and reads the file back. What a cut can leave is clusters no
file owns: space, which a checker reclaims.

The drill (`update` row, both ports): a script writes an image and
five manifests the service must refuse (another digest, another size,
the command line as target, another board, an older build), applies a
good one, then uses the commands against a server the runner provides
(a shell script behind QEMU's network, one request at a time): no
server set, a check that names the newer build and its changes, and
the install. The runner reads the boot partition from the host: the
server's kernel to the byte, the command line unchanged, both tables
alike, no cluster without an owner. Its image has no key, and the row
also holds it to saying so at each step.

The signed drill (`updkey` row, both ports): the same system with the
drill's key. The runner signs what its server holds. The script checks
the offer (described as signed), then hands the service the manifest
with one byte more, with no signature, with a signature file that is
not one, with a stranger's signature over the same bytes, an older
manifest truly signed, and the signed manifest beside another image:
six refusals, each for its own reason, each asked both ways (`check`
and `apply`). Then `update-now`, and the same reading of the boot
partition from the host.

On the board (2026-12-03) the first update worked and took 160 s to
download 42.6 MB, with a silent console. Two lessons:
- **A polled card's ceiling is ring size over poll period, and it is
  low.** 32 receive buffers emptied every 100 ms is 460 KB/s at best
  whatever the link speed; the log's "ring full 72x" was the card
  saying it. The clock for a polled card (`Nic.polled`) is now the
  kernel's tick and the ring holds more than one TCP window. Every
  scan a tick runs already went by the time, not by counting ticks,
  except the card's own once-a-second link check, which counted polls
  (and a poll also comes with every client request): it goes by the
  clock now.
- **A window larger than the field (2026-12-03).** With the card
  taking interrupts the same download ran at 11.7 MB/s on a gigabit
  link. The server was 5.4 ms away (measured from it, over its
  wireless), and 64 KB every 5.4 ms is 11.8: the bound was the
  receive window, the most a sender may have in flight. A socket's
  receive buffer is now 256 KB and its window is advertised in units
  of 8 bytes (RFC 7323: the option goes in every SYN this stack sends
  first, and in a SYN+ACK only when the peer's SYN had it; a SYN's own
  window field is never scaled; the peer's field is shifted by what it
  asked). A peer that does not offer gets the 16-bit field in bytes as
  before, and the rest of the buffer is slack. The buffers are static
  and a domain's .bss is charged whole when it starts, so sixteen
  sockets of 288 KB took the three network units' budgets from 8 to
  12 MB: that charge, not the hardware, is why the window is 256 KB
  and not a megabyte.
- **A megabyte, and a ring (2026-12-04).** A download to nowhere ran
  at 63 MB/s on the board where Linux took 82 to 110, the same every
  run. Taking the card's frames in runs cut the service's wakes
  twentyfold and changed the rate not at all, so it was not the
  service's time. The sender said what it was: its kernel's
  `rwnd_limited` (`ss -ti`, sampled through three downloads) had it
  waiting for room six tenths of the time, 2 ms away, with the window
  it last heard of mostly near 130 KB. The reader takes 32 KB a request
  and is not always there; a quarter megabyte is too little slack for
  that at this rate. The buffer is now 1 MB, advertised in units of
  32 bytes, and the three network units' budgets are 24 MB: the
  charge is paid on every host, which is the argument for buffers
  given out as sockets need them (ROADMAP). As statics the buffers
  were also charged to every role of the image: the first cut refused
  the echo pair of the net drill at spawn (17 MB of .bss against the
  default 12) and the kernel-spawned stacks of the fabric rows. They
  are memory the service makes when it starts (`rxInit`, two shared
  objects it maps and shares with nobody), and it exits saying so if
  its budget does not cover them. It is also a ring now
  (`rxPut`, `rxTake`; a kept range's place is still its distance from
  the first unread byte): the line moved everything left after every
  read, up to the whole buffer, which a megabyte would have made four
  times worse.
- **A receive ring longer than the service's absences (2026-12-05).**
  At 80 MB/s the Pi's card began to count frames it had no room for:
  4 955 in three downloads, the ring found full twice. Its ring was 64
  buffers, all that one `dmaAlloc` holds beside the transmit side, and
  64 frames is a millisecond at that rate: the service need only be
  away that long, answering a request or writing a log line (one
  overflow fell beside the driver's own "1000 interrupts taken", now
  gone). The ring is 512 buffers, the receive buffers in four
  allocations of 64 pages, each with its own address on the device's
  side; the descriptors are three pages, the receive ring's two and
  the transmit ring's one. Nothing in QEMU runs this driver.
- **Saying what is held (2026-12-04).** With the larger window and a
  faster filesystem the same download began to stall: twice in 42 MB,
  about 210 ms each, nothing arriving. The close line (which now says
  what a connection waited for) had 1 553 segments kept past a hole
  and two ranges held during the longest wait: frames had been lost,
  everything after them had arrived, and the sender found out from
  its timer. Our duplicate ACKs do not reliably count as duplicates
  to it (the window they carry moves as the reader drains the
  buffer). ACKs now carry selective acknowledgement (RFC 2018,
  offered and accepted in the SYNs like the window scale): up to
  three of the ranges held past a hole, the one the last segment
  joined first. Only the receiving half: what a peer says it holds
  of ours is not read, and our own retransmission is the timer's.
- **How much a program says (2026-12-04).** A week of measuring the
  Pi's download left the log full of what was only wanted while
  measuring: a tally from the nvme driver every thousand commands, a
  connection's close lines, the kernel announcing each minute of
  uptime. A program now has a level (`shared.LogLevel`: warn, info,
  debug; `usys.log_level`, info unless told), and decides before it
  formats: `usys.log` is a line at info, `usys.warn` is said whatever
  the level, and `usys.debugOn()` guards both a debug line and the
  gathering behind it — the nvme driver does not read the clock per
  command unless it is being debugged. Who decides is whoever starts
  the program, on the channel its capabilities come by
  (`BootReq.log_level`, not sent for info): root reads the boot's
  arguments, as it does for `root=`, applies them to itself and its
  enumerators and passes init the words; init gives each unit its
  level. `quiet` is warnings only; `debug=a,b` names units or images
  (`debug=all`: every one) that say everything, quiet or not. The
  kernel has no part in it: it appends what it is given. Its own
  uptime line is gone. What this is not yet: the level is fixed when a
  program starts; programs a session starts take the session's level,
  not one by name; the kernel's own lines are not covered; and `quiet`
  is not yet what any real boot says.
- **Which lines are warnings (2026-12-04).** The lines written before
  there were levels were all "info", failures among them, so `quiet`
  would have hidden the very lines it exists to leave. Every one was
  read and some 340 relabelled, by one rule: a warning is this system,
  or something it was asked to do, failing, being refused, giving up
  or running lessened (a device that is not what the driver expected,
  a unit that would not start, a certificate refused, a link down, a
  panic, a drill's FAIL). What stays info: a program coming up, what it
  found, what it did; a choice a unit file made (`ramblk`'s disk that
  survives nothing, a boot with no disk); and a far end's failure that
  is ordinary traffic — a site that does not answer a page's fetch, a
  stylesheet that does not load — which the page itself shows. A
  program with its own formatting helper (`say`, `logf`, `logLine`)
  has a second one for warnings (`warn`, `warnf`, `warnLine`), and the
  info one now returns before it formats when the level is warn.
  A retry that is how the thing normally gets done is not a failure:
  DHCP asking again was a warning for an hour, until a quiet boot of
  the Pi showed five of them before every lease; it is info, and ten
  questions unanswered is the warning, said once.
  Nothing was moved down to debug: the Pi's drivers still print the
  registers as they found them at info, because the board has no way
  yet to be booted with `debug=`.
- **Setting the boot's flags from the running system (2026-12-04).**
  The flags live in the boot's arguments, and on an installed Pi those
  are cmdline.txt on the boot partition, which has one writer: the
  update service. So the flags are its to keep, beside the kernel
  image, and nobody else gained a way to write that partition. Three
  requests (`flags`, `flags-set`, `flags-next`; the shell's
  `boot-flags`, `boot-flags-set FLAGS`, and `restart-with FLAGS` in
  conf/msh/update.msh). `lib/bootflags.zig` decides what a flag is
  (`quiet`, `debug=NAMES`) and carries every other word of the line
  through untouched: the service will not write `root=` or `profile=`
  for anyone, and an update's manifest still cannot name the file.
  Flags for one boot are held in the line itself, so one sector's
  write (`fat.replace`) changes everything at once: `... debug=nvme
  once later:quiet` boots with `debug=nvme`, and root, which matches
  whole words, sees no `quiet` in `later:quiet`. Putting the standing
  flags back needs something to run at that boot: root tells init the
  arguments said `once` (a bit beside `unattended`), and init starts
  the units that say `once: true`, the update service, whose first act
  is to rewrite the line. If that boot never gets as far as init, the
  one boot's flags stay for the next: the line is only ever one whole
  state or the other. Not there: the x86_64 image keeps its arguments
  in limine.conf, which this does not write (the service says so);
  nothing cancels waiting flags short of setting them again.
- **A command that takes a while must say so while it runs.** A
  command's value is shown when its line is done, which is the wrong
  moment for the only sign of life. `note TEXT` writes a line now
  (the shell's console; a program without one, its log), and a
  download to a file reports through `httpcmds.on_progress`, which the
  shell draws as one line rewritten in place. Both are hooks a program
  with a console sets, like `confirm`'s: the commands do not know what
  a console is.

Found on the way: the drill's profile was the 65th and init kept a bit
per profile in a u64 (128 now); and a command's output is shown when
its line is done, so a question's text must go with the question
(`confirm TEXT`), not before it.

### Which units a machine runs, and where its system is (2026-12-02)

Unit files do not name machines. Three rules decide what runs where,
so that another board or a PC needs drivers and no lists:

- **A unit is for a machine that has its devices.** A driver's unit
  names the device it is given; `init.applicable` is false for a unit
  when a device it must be given is absent, or a unit it must be given
  is itself not for this machine. Such a unit is passed over at boot
  with one line (`not for this machine`), not reported as a failure.
  (Optional gives do not count: the thermal service's are all optional
  and it runs everywhere.)
- **The system's partition is named by the boot's arguments**, not
  guessed: `root=<the partition's own GUID>` (the Pi's `cmdline.txt`;
  a boot loader's command line). The kernel keeps the arguments as
  given and reads only its own keys; `boot_args` hands them to the
  platform capability's holder, root, which passes init that one fact
  (`BootReq.root_part`). A give `{ tag: disk, root: ramblk }` is then
  that partition: init asks every partition service
  (`partitions: true`) this machine has a disk for
  (`PartReq.derive_id`). Found on two disks, it is given from neither.
  `tools/rpi5-sd.sh` writes the argument for the card's moss
  partition.
- **No `root=` is the memory disk, on purpose**: the unit named after
  `root:` is the stand-in, and init says so. That is the QEMU serial
  boot and, later, an installer's own system.

`early: true` starts a unit before the profile's other eager units.
The thermal service has it: it reads nothing from the filesystem, so
the fan is under control before a disk is mounted (and, when the
system volume asks for a passphrase, while it is typed). A saved
policy is to reach it afterwards as a request on its control channel,
from a step that runs once the filesystem is up, as saved network
settings are applied; not built yet.

### The system volume's key (2026-12-02)

The partition the boot names is not handed to the filesystem. Its one
holder is the key service (`user/unlock.zig`, unit `sysvol`), and the
partition is laid out as a megabyte for a sealed key record
(`lib/volkey.zig`: sector 0 and a copy in sector 8) followed by the
filesystem's sectors.

- The record is `usercred`'s, as for a login: a random seed sealed
  under a key made from the passphrase (scrypt, cost 15 = 32 MB for a
  new record, then AEGIS-256). The volume's key is derived from the
  seed, so a passphrase can change without re-encrypting the volume
  (changing it is not built).
- The service asks on the console, not echoed. A record area that is
  all zero is a new volume: the passphrase is asked for twice and the
  record written, copy first. A record is opened; a wrong passphrase
  is asked for again after a second. Anything else there is refused
  and left alone: nothing is wiped to make room.
- The filesystem service gets, through init (`unlock: sysvol` on its
  `root:` give), the 32-byte key as its boot secret and a channel to
  the sectors after the record (`BlkReq.derive`). It cannot read the
  record or write over it, never sees the passphrase, and mossfs's
  format is unchanged. Init holds the key for the moment it passes it
  on, as it has always held the archive's test key.
- Before starting the service init starts whatever seeds the entropy
  pool on this machine (the units given `device: entropy`): a new
  record needs random numbers and `getrandom` is fail-closed.
- **Unattended** is a word in the boot's arguments. Gives may say
  `unattended: true` or `false`; the service is then given the
  archive's `conf/sysvol.pass` instead of the console and logs that
  whoever has the disk can open the volume. It is for a machine that
  must restart alone, and for the drill.
- With no `root=` there is no key service: the stand-in disk gets the
  archive's test key, as before. A memory disk has nothing to protect.

The attended path is the serial row's second and third boots: the
runner names a partition with `root=` and types on the serial line as
a person would (a new passphrase, with an empty one and a mismatch
turned away first; then a wrong one and the right one), and fails the
row if the key service used the archive's passphrase.

The `sysvol` row runs the filesystem drill on a GPT disk the runner
lays out, `root=` naming its system partition, unattended, twice on
the one disk: the first boot writes the record and formats, the second
opens both.

### The SD card driver (2026-12-02)

`user/sdhci.zig` (unit `sd`): an SD card behind a standard SD host
controller, serving the block protocol through `blkserve`, so the card
is derived and partitioned like any disk (`sd-parts`). It resets the
controller, powers the card at 3.3 V, runs the start-up at 400 kHz,
reads the size, widens to four data lines and asks for high speed
(50 MHz, else 25).

- **Programmed I/O, no DMA.** The driver copies each block through the
  controller's data register. The controller is never handed an
  address, so there is nothing to confine and no trust decision for
  the board. The cost is speed and this program's processor time.
- **Polled.** The controller's interrupt is not used; every wait is a
  loop on the status register that yields now and then.
- **Refused:** cards of 2 GB and under (byte addressing). Not done:
  1.8 V signalling and the faster modes that need it; a card changed
  while running.
- The clock the controller divides comes from its capabilities
  register; the unit's `arg` gives it in MHz for a board whose
  controller reports none.
- A device is an `sdhci` by PCI class 0x0805 (`pcisvc`) or by the
  devicetree's `brcm,bcm2712-sdhci` (`dtsvc`).

Drilled in the `blk` row, which now has a 4 GB card on QEMU's
`sdhci-pci` beside the virtio disk: the partition drill runs a second
time on the card (the table written through the driver, both
partitions checked against the whole card, both transports).

## Filesystems and namespaces

Per-process namespaces are pure capability topology (Plan 9 in spirit): a
process's filesystem is the view caps it holds, nothing more, and there is
no path syntax for what lies outside a view.

### The system namespace

There is no global root in moss, so the "filesystem hierarchy" is two
conventions: what the root-of-trust view looks like, and which views are
granted to whom by default. Directories are organized by **lifecycle and
ownership**, never by file type — no /usr-vs-/bin archaeology, no /etc
dumping ground, no shared /tmp (a classic cross-service attack surface that
capability views make unrepresentable).

| Path | Lifecycle | Contents |
|---|---|---|
| `boot/` | immutable, from the boot image | system identity (`boot/etc/`) and boot-time config (`boot/conf/` — init's topology lives at `boot/conf/init.topology`); later: verified/signed |
| `img/` | immutable, content-addressed | program images as `img/<digest>` (SHA-256[0..16] hex) plus a manifest `img/<name>.msh` beside each (digest, grants, gives); installed from `boot/img/` by init at boot, read by msh's `run`; the same layout in a home is the user's own store |
| `conf/` | admin-written, service-read | per-service configuration: `conf/<service>/...` |
| `state/` | service-owned, survives reboot | each service's private mutable state: `state/<service>/` |
| `data/` | user/application payload | the only tree where sharing between services is expected, always via explicit view grants |
| `volatile/` | cleared every boot | per-service scratch: `volatile/<service>/` — the FS service empties it at every mount |
| `home/` | user-owned, survives reboot | one subtree per user, `home/<user>/` — reachable only through the view a session is handed; user settings live at `home/<user>/conf/` |

Default grant policy — the hierarchy *is* the default cap topology: a
service named X conventionally receives `state/X` (rw), `volatile/X` (rw),
and `conf/X` (ro), each as a separate derived view. Services cannot see each
other's state not by discipline but by construction; anything in `data/` is
granted case by case. The root-of-trust view (init's) sees everything.

**As built (Phase 9):** channel caps can carry a *badge* (seL4-style),
minted only by the serving side (chan_mint) and delivered to recv with
every call — one channel serves many scoped clients with unforgeable
identity. A filesystem view is a badged cap into the FS service, whose
badge selects server-side {subtree root, read-only}; derive() mints
narrower views (readOnlyView is derive with ro set), and privilege only
ever shrinks — deriving rw from an ro view yields ro. Path resolution
starts at the view root and strictly descends ("." and ".." are rejected),
so escape is unpronounceable rather than forbidden. The FS service
(userspace) serves a union namespace: boot/ is a read-only MARC archive
granted at spawn (the boot image filesystem — init loads its typed topology
from it); everything else is mossfs on the virtio-blk driver.

### mossfs v2

**As built (mossfs v2):** the disk backend is a copy-on-write block tree
in the ZFS family — `user/mossfs.zig`, a pure std-only library written
against a 4K BlockDev vtable, with the service (`user/fs.zig`) riding the
blk driver's ring transport (flush goes over the sync channel; the reply
is the barrier ack).

- **Never update in place.** All state is reached from a superblock
  through `{addr, xxhash64}` block pointers; every read verifies its
  checksum, so corruption, bit rot, and misdirected or torn writes are
  *detected* — bad bits are never returned (a torn 4K write is 8
  non-atomic sectors: detection-only by design, CoW makes it harmless).
  A transaction group writes a complete new subtree, FLUSHes, writes one
  of 8 rotating superblock slots (full-slot checksum, embedded txg and
  slot index), FLUSHes again. Mount elects the highest-txg slot that
  fully verifies; a torn superblock just loses that slot. Crash = the
  last committed tree, always; there is no fsck because there is nothing
  to fix.
- **Objects, not inodes**: 128-byte dnodes (type, size, mtime, 3 direct +
  1 indirect pointer, level ≤ 4 → 16TB max file) live in the objmap,
  itself a CoW tree keyed by object id. `nlink` is reserved but always 1:
  hardlinks are deferred deliberately — a second dirent to the same
  object would defeat subtree-view exclusivity, and that wants its own
  design pass. Directories are packed 64B dirents (linear within one block; hashed past it since format v4 — below).
- **Symlinks** store their target verbatim and resolve *relative to the
  containing directory* under the same component rules as any path (no
  "..", no absolute targets, 8 follows max, stat/delete/readlink do not
  follow). A link that points outside a view fails at resolution — for
  every view — rather than being a hole.
- **Allocation groups** (format-time size; 128MB on real volumes) each
  own CoW bitmap blocks referenced from a group table with per-group free
  counts: mount reads nothing proportional to volume size, and commit
  cost tracks *dirty groups*, not the volume. Commit assigns addresses in
  a fixpoint (allocations dirty bitmaps, which need addresses; preferring
  already-dirty groups bounds it), then fills, checksums bottom-up, and
  writes. Blocks freed this txg are quarantined until the superblock
  lands.
- **Deletes are asynchronous**: delete/truncate detach whole subtrees
  onto a persisted deleting-set object and return; each later txg drains
  a bounded slice, and mount resumes draining — a TB-scale delete cannot
  stall a commit, and crashing mid-delete is handled for free. `sync`
  drains fully, then commits. A slice is 48 frees and has a commit to
  itself, after every operation while anything is left — slow (an
  overwritten 42 MB file is 230 commits) and, as it turned out, load-
  bearing: sharing a txg between slices (2026-12-04, reverted the same
  day) let a truncate and the writes after it land in one txg, which
  the tree rebuild had never seen. It dropped those writes and freed
  the old root a second time; the Pi's next update failed its SHA-256
  and the volume was no longer to be trusted. No test had read a file
  back after emptying and rewriting it at that size. The rebuild is
  right for it now (a node wholly past the cut has no old content and
  is not freed there; a child past the cut is a hole and then takes
  what was written since), and the tests have an **audit**: every
  stored run reached from the superblock's roots and the deleting
  set's entries is marked, none may be marked twice, and the marks
  must equal the bitmaps. Its first run found a leak years old: the
  deleting set, shrinking across one of its own blocks, pushed that
  block onto itself at an offset the truncate then cut off, so the
  entry and the block were lost. Its own cut blocks are now freed on
  the spot (`cutSubtree`). With that in place the batching went back
  in the same day: a txg takes up to 384 of the set's frees (fewer if
  half the working bitmaps are in use; one slice, as before, on a
  volume within a thousand blocks of its reserve, since freed blocks
  count as free at once and cannot be reused until the commit), and
  the quarantine is sorted and asked by binary search. A test drives
  it as the service does, maybeCommit after every operation, six
  rewrites of one file beside another being written and deleted,
  read back and audited each time.
- **Durability is batched**: ops are acknowledged in memory and committed
  in groups (between ops only, never inside one); `FsReq.sync` is the
  explicit barrier. A crash loses recent unsynced acks, never structure.
  (Run QEMU disks with default writeback cache — never `cache=unsafe`,
  which drops the FLUSH barriers the design depends on.)
  A shutdown is not a crash, and until 2026-12-04 it was treated as
  one: a power request had init destroy every unit and exit, the
  filesystem among them, with whatever it had acknowledged since its
  last commit. On the Pi the line that restarted the machine was never
  in the shell's history, and it would have been any file written just
  before `power off`. Init now asks the filesystem to sync (it holds
  the service's root view, having started it) and has the answer
  before anything is destroyed; it says which way that went. The
  shell drill types `exit` to end its first boot and its second finds
  that line in the history, which failed before the change. A write
  the service takes between its answer and its end is still a
  crash's; a service that never answers holds the shutdown.

**Hashed directories (as built, format v4):** a directory that fits one
block is a flat array of 64-byte entries scanned in insertion order —
what every small directory is, and what a v3 volume's directories all
are (it mounts unchanged and is written as v4). The first entry that
would not fit converts the directory to extendible hashing over the
name's xxhash64: block 0 becomes a header {depth, bucket count, a table
of 2^depth bucket block numbers indexed by the hash's top `depth`
bits}; every other block is a bucket {local depth, 63 entries}. Lookup
is one hash, one table read, one bucket scan. A full bucket splits on
its next hash bit, doubling the table when its local depth equals the
global one; buckets are ordinary blocks of the directory object, so
CoW, checksums, and transaction groups cover a split like any write —
the crash sweep across a conversion proves every cut leaves either the
old directory or the new one, never a torn table. Entry index = byte
offset / 64 in both layouts, so removal is one zeroed entry either way.
Listing order is bucket order past one block (nothing may rely on
insertion order there; the shell has `sort-by`). Limit: 512 buckets,
about 32K entries; a two-level table is the evolution.

The protocol grew delete, rename (atomic within a txg; directory moves
across parents are refused pending an ancestry walk), truncate, stat,
symlink/readlink, O_EXCL create, and sync; `volatile/` is emptied at every
mount. Deleting an object invalidates any fd or derived view rooted at it.

Lessons paid for (both found by the host harness, neither by inspection):
an allocation bitmap block can cover more bits than its group owns — the
scan must stop at the group boundary or it silently allocates another
group's blocks; and a block cache must never hold two entries for one
address — freed blocks legitimately re-read during a commit re-enter the
cache, and when a later txg reuses that address, hits can return the stale
entry (cache hits skip checksum verification, so nothing catches it). The
symptom was spectacular: a directory dnode whose size read as 5.7×10¹⁸.

The core is host-testable by construction: the same file runs under
`zig build test` with a RAM BlockDev doing write-sequence recording, crash
injection (a cut after every write, plus torn final writes), corruption
flips, superblock-election checks, and a randomized op sequence mirrored
against an in-memory model. Persistence is proven in QEMU by the fs
check's double-run on one disk image.

### mossfs v3: compression and encryption

**As built (mossfs v3):** a format rev on v2 (no migration; disks
reformat), adding per-block compression and FS-native encryption. The
first consumers of the locked code-sharing model: `lib/lz4.zig` and
`lib/xts.zig` are pure, freestanding-safe static modules, host-tested
against OpenSSL-generated vectors and interop-checked both directions
against the reference LZ4.

- **Sector-granular allocation.** A `BlockPtr` packs
  `[flags u8 | psize u8 | sector u48]` + 8-byte csum; the bitmap bit is
  a 512B sector. Metadata takes one full free bitmap *byte* (8 aligned
  sectors). The per-group free counter counts free **bytes** — an exact
  lower bound on full-block capacity — so fragmentation from data runs
  can never invisibly starve a commit, and the ENOSPC reserve keeps its
  guarantee. Frees and the quarantine are range-aware (overlap-checked):
  a freed 5-sector run and a fresh 3-sector allocation must never
  intersect.
- **A data run starts where the last one ended (format v5,
  2026-12-04).** Through v4 a data block's run (1..7 sectors when it
  compressed, 8 when not) stayed inside its own bitmap byte. So every
  block that compressed left a gap before the next, the service's
  staging joins only runs that touch, and a download went to the drive
  a block a command: the 42 MB kernel image was 8 892 requests on the
  host trace, 11 300 on the Pi, where the drive sat idle half the time
  waiting for the next one. `allocData` now tries the sector after the
  last data run it handed out (`allocAt`: every sector free, none
  quarantined, one bitmap block covering them all), and a run may lie
  across two bitmap bytes. The same image is 1 353 requests and 4.5%
  fewer sectors (the gaps were also space). When the next sectors are
  taken it starts again at a free byte, so the stream has room after
  it; the part-used bytes old runs left are tried first only in a
  group down to an eighth of its bytes free, and last otherwise. A run
  uses at most one free byte (it begins at the start of one, or in a
  byte the run before it made part-used), which is what the write
  gate counts on. Nothing a v3 or v4 volume holds reads differently:
  both mount and are written as v5 from then on. A system older than
  v5 asserts a run sits in one byte when it frees it, so the version
  keeps it from mounting a v5 volume (it says so and serves the boot
  archive only; nothing is wiped). The tests: a stream of blocks of
  every stored length is end to end on the medium and few requests,
  read back after a remount; four files interleaved, rewritten, cut
  and emptied over twelve rounds, read back and audited each time,
  every byte free again once they are deleted; and the audit now also
  holds each group's free count against its bitmap. Not done: holes
  that lie across two bytes are reused only when the stream happens
  to arrive at them; a file's blocks written in one commit are in
  order on the medium, but two files written together interleave;
  the read side still fetches 32 KB at a time and has not been
  measured against the new layout.
- **Compression** (LZ4, data blocks only — file, dir, and symlink
  content; indirect blocks are pointer+MAC soup and stay raw): a 4K block
  is stored compressed only when that saves at least one sector. The
  csum/MAC covers the *stored* plaintext form, so verification always
  precedes decoding; the decoder is additionally output-driven and fully
  bounds-checked (LZ4 is not self-terminating, and stored runs carry
  sector padding — the decoder stops at 4096 output bytes and ignores
  trailing pad).
- **Encryption** (AES-256-XTS per 512B sector, tweak = absolute physical
  sector — the dm-crypt convention; CoW rewrites land at fresh sectors).
  Encrypted classes: object data, indirect blocks, the objmap.
  Plaintext classes: superblocks, group table, bitmaps — so mount and
  allocation work keyless, while every object op (and all background
  work: deleting-set drain, commits, fssvc's volatile-clearing) is gated
  on the key. Encrypted blocks use SipHash-2-4-64 keyed MACs as their
  pointer csums, so a plaintext parent (the SB's objmap-root pointer)
  leaks no plaintext digest. Compress, then encrypt.
- **Key flow**: 256-bit master key → HKDF-SHA256 → XTS key pair + block
  MAC key + SB MAC key. The key arrives capability-shaped: badge-0-only
  `FsReq.set_key` (32 bytes through the view buffer, zeroized after
  reading) before `FsReq.attach_disk`. On encrypted volumes each SB slot
  carries a keyed MAC over the slot; slot election stays keyless
  (xxhash), and `setKey` verifies the elected slot's MAC — a wrong key
  fails there, immediately and cleanly, and an at-rest attacker who
  splices old-but-individually-valid pointers into a superblock is
  caught at the same check. **Security invariant: every pointer is
  protected by a MAC'd parent rooted at the MAC'd superblock** — the
  per-block MAC does not (and need not) bind sector identity; do not
  break the chain when "optimizing" the SB.
- **Auto-format is guarded**: a mount failure formats only a genuinely
  blank disk (all-zero SB region). Garbage, wrong-format, or
  wrong-version disks are never wiped — fssvc logs loudly and serves
  bootfs only, leaving the disk for the operator.
- **Documented residuals** (honesty section): rolling back ≤8 txgs by
  zeroing newer SB slots is undetectable without external anti-rollback
  state, as is whole-disk replay; MAC tags are 64-bit (the format
  constraint — upgrade path is a wider BlockPtr in a future rev);
  plaintext bitmaps/group table leak volume fill and churn patterns;
  AES is the software implementation until FP/SIMD context switching
  lands (ROADMAP), and XTS is tamper-*evident* (with the MAC), not AEAD.

**What a commit needs is still in the cache at the next one
(2026-12-04).** On the Pi a file that was only being written still had
130 reads of 32 KB in every thousand commands, each one waiting for the
writes in flight before it went. Two causes, both found on the host
trace of the same 42 MB image (200 reads a download; none after).
(1) Every block written went into the read cache, and a commit writes
up to 144 data blocks into 96 slots, so each commit pushed out the
object map's leaf, the file's indirect nodes and the bitmaps that the
next one read first. A written data block now takes a slot from the
first third of the cache only, and everything else from the rest.
(2) Freeing a block dropped its cached copy at once, and the commit
frees the group table's leaf when it chooses the new address and reads
it when it fills the new one in: one read a commit by construction.
The copy is dropped when the commit ends instead; a quarantined
block's sectors cannot be written before then, so the copy stays true.
A test writes a file the way the service does, twice over, and allows
no reads but a group's bitmap on first use. Left: a commit is still
two flushes for every 576 KB (150 a download).

**Where the service's time goes (2026-12-04).** With the drive busy a
quarter of the time, what bounds a download is the filesystem service
itself, and nothing said which part. `debug=fs` has it say, every
16 MB written (and at a sync that ends at least 1 MB): the time over
which that was written and how much of it was the service handling
requests; of that, how much taking the writes into the overlay and
how much in commits; and within the commits, compressing,
checksumming, encrypting, allocating, handing runs to the drive (and
how much of that was waiting for one of the seven write slots to come
back), the two barriers, and the rest (walking and rebuilding the
trees, the space maps). The service times each request; the parts of a
block's way out are timed in mossfs (`Spent`) through a clock the
service gives it, so the library still knows no clock of its own and
the host tests run it with none. Without `debug=fs` no clock is read.
Not a gate: no drill requires the lines.

Its first run on the Pi (16 MB of the kernel image, 249 ms in the
service): compressing 126 ms, the barriers 55, to the drive 20,
encrypting 16, checksums 9, taking the writes 4. Half of it was LZ4 at
130 MB/s. The encoder looked at every byte of data that would not
match and compared matches a byte at a time. It now lengthens its
stride by a byte for every 64 since the last match (the reference
encoder's rule), and compares eight bytes at a time. The image a block
at a time on the host: 482 MB/s for 384, and 0.9% more stored, because
a stride can step over the start of a match. Halving the 64 is 650
MB/s for 4% more stored, and again 1 100 for 10%: the first is what a
4 KB block can afford. The decoder and the format are untouched; a
test round-trips 2 000 blocks of noise and repeats mixed at every
length.

**A volume's compression is its own (2026-12-05).** How hard to
compress was one constant in every system. It is a byte in the
superblock now (`Compression`: `normal`, LZ4 at the default stride;
`fast`, the stride of one more byte for every 16, about twice as fast
over mixed data for a tenth more stored; `off`). Every setting stores
the same form and one decoder reads them all, so a change touches
nothing stored: it is for blocks written from then on, and the
commands say so where it is changed. `normal` is zero, what every
earlier volume holds in that byte, and a volume left at `normal`
still says version 5: a build from before the setting reads it, and
would write the superblock back without the byte. A volume set to
anything else says 6 and is closed to such a build, which refuses it
rather than quietly compressing the old way. A value this build does
not know is a volume it does not mount.

Who may change it: the setting is the volume's, not a subtree's, so
the service takes `compression` only through a read-write view of the
whole volume (`kind == .uroot`, not read-only); a view of a home or of
`data/` is refused. The change is committed before the answer.
`fs-compression` asks and sets; `df` says it. For a new volume the
fs unit's arg carries it above the role byte, the way the key
service's arg carries the cost of a new key record.

Storing again: `rewrite { fd, off, len }` has the service read a
stretch of a file and write it back in the one request, so no bytes
cross to the client and no other writer comes between the read and
the write; `recompress PATH` walks a file or a tree with it. A hole
is stored as the zeros it reads as, and the file's modification time
moves. Found on the way: a setting changed with nothing else to write
was never committed, since a commit asked only whether objects were
dirty (`super_dirty`); and one more row in `df` widened its key
column, which four drills matched by its spacing.

The read cache is keyed by masked sector address and holds the logical 4K
plaintext, inserted only after MAC verification — cache hits may skip
verification precisely because inserts never bypass it (the v2
duplicate-entry lesson, restated for packed pointers). The host harness
runs the crash-injection sweep and the randomized model test on both
plaintext and encrypted volumes, plus: wrong-key and SB-splice rejection,
ciphertext-flip fail-closed, compression space accounting, and
hostile-input decoder fuzzing; the OS fs-test runs on an
encrypted+compressed volume end to end, and the disk image was verified
to contain no plaintext (content or names).

### Performance baselines (v3, 2026-09-01, M3 Max)

`zig build bench` (native, hardware AES) and `zig build bench-soft` (AES
feature stripped ≈ today's no-NEON moss userspace) measure primitives and
the core over a RAM device (ReleaseFast, 4K blocks, 8MB file); the fs
check's alice logs whole-stack numbers (IPC + fssvc + mossfs + ring +
blkdrv + virtio, 2KB chunks, 512KB, encrypted volume).

| Primitive (4K blocks) | hw AES | soft AES |
|---|---|---|
| xxhash64 | 7.9 GB/s | 7.0 GB/s |
| SipHash-2-4 MAC | 1.2 GB/s | 1.2 GB/s |
| **AES-256-XTS encrypt / decrypt** (8-wide) | **2.32 / 2.49 GB/s** | **0.12 / 0.13 GB/s** |
| LZ4 compress text / random | 2.3 / 1.2 GB/s | 3.0 / 1.3 GB/s |
| LZ4 decompress text | 5.7 GB/s | 7.1 GB/s |

(The original serial XTS measured 1.48/1.58 GB/s hw; running the AES
cores 8-wide over XTS's independent blocks plus word-wise GF doubling
brought it to 2.3/2.5.)

| mossfs core (RAM dev), write+sync / read | hw AES | soft AES |
|---|---|---|
| plain, compressible | 1421 / 3333 MB/s | 1482 / 3548 MB/s |
| plain, random | 789 / 4946 MB/s | 777 / 4864 MB/s |
| encrypted, compressible | 1187 / 2557 MB/s | 435 / 688 MB/s |
| encrypted, random | 476 / 893 MB/s | **93 / 110 MB/s** |

The JavaScript engine's row (`zig build bench-js`, ReleaseFast on the
host; Octane at its pin under Octane's own harness, scores as it prints
them — a V8 with its JITs scores about 30,000 here, QuickJS about 1,000;
and `tools/bench-small.js`, a small workload of our own timed on the
host and, as the same text in the `jsrun` drill, on the target under
QEMU's emulation):

| Octane (M3 Max) | first row (2026-09-25) | quickening round 1 | round 2 (same day) |
|---|---|---|---|
| Richards | 1,274 | 2,111 | 2,390 |
| DeltaBlue | 1,342 | 2,378 | 2,477 |
| Crypto | 1,061 | 2,256 | 2,383 |
| **geometric mean** | **1,220** | **2,246** | **2,416** |

| bench-small | host (ReleaseFast) | target (`jsrun` under TCG, ReleaseSafe) |
|---|---|---|
| first row | 115 ms | 1,908 ms (16.6×) |
| after the first quickening round | 55 ms | 1,007 ms (18.3×) |
| after the second | 54 ms | 1,161–1,238 ms (22×; two runs — the TCG target moves ±15% run to run, and the host's gain is inside that) |

Whole-stack (encrypted volume, alice's bench through IPC + fssvc +
mossfs + ring + blkdrv + virtio), the full progression on HVF (w/r MB/s,
incompressible / compressible):

| stage | raw | comp |
|---|---|---|
| v3 as first landed (soft AES, Debug userspace, 2KB ops) | 3.6 / 4.1 | 9.6 / 11.2 |
| + hardware AES (FP/SIMD enablement) | 13.4 / 18.6 | 20.6 / 28.4 |
| + transport & build work (below) | **128 / 264** | **275 / 385** |

Even TCG (pure emulation) now reaches 38/54 raw and 44/66 comp. The
transport & build work, in order of what the digging found:

- **Userspace was running Debug.** The single biggest factor (~5x): the
  crypto and FS hot paths live in userspace, and the OS build never got
  an optimize flag. User programs now default to **ReleaseSafe** (every
  bounds/overflow check retained; `-Duser-optimize` overrides), while
  the kernel stays on `-Doptimize`. Fallout fixed en route: ReleaseSafe
  emits `.eh_frame` sections that spilled past the accounted load image
  (discarded in user.ld — the spawn header check caught it as BadImage),
  and deeper inlining of the commit recursion's 4K frames needed 96KB
  user stacks.
- **32K protocol ops**: view buffers are 8 pages (`shm_map` now reports
  the mapped size so services bound IO by the real window) and one
  read/write moves up to 32KB — 16x fewer IPC round trips, and
  block-aligned full writes skip the read-modify-write entirely (a
  `full` flag on the overlay claim skips fetching + decrypting the
  committed block).
- **Coalesced, pipelined block writes**: the blk protocol takes
  64-sector (32K) requests into per-slot 32K driver DMA regions; fssvc
  merges the allocator's mostly-sequential runs into open 32K staging
  slots and keeps up to 7 requests in flight. This is sound because of a
  core invariant now load-bearing: **mossfs orders writes only at
  dev.flush() and never reads back a sector written since the last
  flush except through its cache** — writes between barriers may
  complete in any order.
- **32K readahead** on the read side (slot 0 of the window): sequential
  file reads get the next 7 blocks free; a write overlapping the
  readahead range invalidates it.
- **Commit threshold 96 -> 144 dirty blocks**, so a 512KB stream is one
  txg (one flush pair, not two).
- Ruled out empirically: host fsync behind virtio FLUSH (`cache=unsafe`
  changed nothing — QEMU absorbs flushes for this image cheaply).

Remaining headroom, in likely order: the Debug kernel's syscall/IPC
paths, per-block XTS/MAC call overheads in fssvc's single thread, and
read pipelining beyond one readahead window.

## Developer tooling

**As built (msh + typed introspection):** the developer console is an
ordinary user process wired from exactly four capabilities — nothing about
it is special to the kernel:

- **The console** is a userspace virtio-console driver (`user/cons.zig`,
  device id 3 — the third virtio device class through the same mmio/IRQ/
  DMA grant interface). It serves a raw byte pipe to one client over a
  channel + shared buffer; reads block the driver on the RX interrupt
  (single client, and the kernel channel deliberately refuses recv while
  a reply is pending). Echo and line discipline live in the client.
- **msh** (`user/shell.zig`) holds the console channel, an fs view (the
  same badged view protocol as every service), init's front channel, and
  a spawner cap. Its command set is typed IPC end to end: ls/cat/write/
  mkdir/rm/mv/ln/readlink/stat/df/sync over the fs protocol
  (`user/fsclient.zig` — the client stubs shared with the fs demo roles),
  svc/start/stop over init's protocol, ps/mem over the kernel's
  introspection syscalls. Text exists only at the human boundary.
- **Introspection authority = spawn authority**: domain_list and sysinfo
  are gated on the spawner cap — the right to create domains carries the
  right to see the ledger. domain_list fills the caller's buffer with
  typed `shared.DomainRec` records (state, threads, name, exit code,
  kobj/user used-and-limit) straight from the kernel's accounts; sysinfo
  reports pmem, cores, uptime. domain_stat (per-ctl-cap) also reports
  budgets now, so supervisors can watch their children's consumption.
- **init grew a granted-channel mode** (a spawner hands it its front
  channel; it serves until every client cap dies, then revokes its
  services and exits) plus status/stop requests — a deliberate stop is
  remembered and not restarted; connect doubles as start.
- `zig build run-shell` boots the whole topology with the console on the
  terminal (kernel log in zig-out/shell-kernel.log). The check's shell
  spec boots the same topology with the console on a TCP chardev and
  drives a real scripted session — every response asserted — then
  `exit` must land the usual leak bar (pmem byte-identical, accounts
  zero).

**msh v2 (as built): a structured shell.** The shell took the OS's own
position on interfaces: a pipeline carries *values*, never bytes to be
re-parsed, and text exists only when the final value is rendered for
the human. The language, mshl, is a pure `lib/` module tested on the
host like the filesystem core: values (nothing, bool, int, string,
list, record, table), a small regular grammar (commands with arguments;
`|` pipelines; `> path` as sugar for `| save path`; `let`, `if/else`,
`for`, `while`; `$vars`; `"interpolated ${text}"`; `(sub | pipelines)`;
`[lists]`; `.field`/`.index` access; comparison, boolean, and
arithmetic operators; size units), and the table verbs — `where` (bare
words name columns of the current row, elsewhere they are strings),
`sort-by`, `select`, `get`, `first`/`last`, `reverse`, `len`, `keys`,
`lines`. msh is the interpreter's *host*: it maps command names to
typed IPC and returns values — `ls` is a name/type/size/mtime table
(one stat per entry through the view), `stat`/`df`/`mem` are records,
`ps`/`svc`/`nodes` are tables, `tree` draws a subtree, `cat`/`open`
read a file, `write`/`save` write rendered text. Unknown names fall
through to the interpreter's error. The line editor (`user/lineedit.zig`)
owns the console between commands: history, cursor keys, ctrl-a/e/k/u/l,
and tab completion — command names in command position, otherwise
paths, listing the prefix's directory through the view and marking
directories with `/`. Memory is two static arenas in msh's BSS: a
per-line arena reset before every line and a persistent region into
which `let` deep-copies its values (a fixed-buffer allocator; msh's
manifest budget covers it). Field access is parsed as a postfix glued
to a primary rather than as a token, so bare words keep their dots
(`hi.txt`, `10.77.0.1`) while `(stat p).type` and `$row.size` work.
**Programs return values (as built):** a program `run` by msh is handed
an `out` capability — a buffer it writes its result into as an mshl
*data literal*, the same syntax the strict parser reads (a table is a
list of records; `tableize` turns one back). msh parses it and the
program's value flows into the pipeline; ps and ls render text only
when nobody gave them an `out`. The data syntax is thus the interchange
form everywhere: `to-data`/`from-data` write and read it, `save` of a
`to-data` result is a file `open | from-data` reads back, and a unit
file is the same syntax read by the same parser. `def name [params] {
body }` defines functions whose bodies persist across lines (`$in` is
the pipeline input; parameters bind in a scope that ends with the
call); `source p` runs a script in the session and the startup script
(`conf/msh/startup.msh` on the volume, else the archive's) runs before
the first prompt. A script renders every top-level statement's value as
it goes, the way the prompt does — the first cut rendered only the
last, and a startup script ending in a `def` printed nothing.

**The shell's history is kept, and searched (2026-12-04).** Sixteen
lines in memory were gone at every restart, on a board whose test
loop is a restart. History is now text in the editor (the lines,
oldest first, 16 KB, the oldest making room), and the same text is
what is kept: the shell writes it to `state/msh.history` after a line
that changed it and reads it before the first prompt. The editor
touches no filesystem; the file is in the shell's own view, so a
session's history is in its home and nobody gained a capability. A
line that begins with a space is not remembered, nor one whose first
word the shell names (`passwd`, whose arguments are passphrases). A
shell that cannot write the file says so once and goes on.

Ctrl-R searches as fzf does: every word typed must be in a line with
its letters in order, lines holding the words whole come first, then
the newest; a line is listed once however often it was typed. Enter
takes the match into the editor rather than running it. Where the
matches are drawn depends on the terminal, and the editor cannot know
what it is talking to: moss's own graphical terminal has one active
line and no cursor-up, a serial line ends in whatever the person runs.
So it asks: starting a search writes "go to the right edge; where is
the cursor?" (`CSI 999 C`, `CSI 6 n`), and an answer, which arrives as
keys do, is both the proof that the terminal moves its cursor and its
width. Then the matches are listed under the prompt, each cut to the
width so none wraps and the way back up is a known count. A terminal
that never answers gets the chosen match on the prompt's own line.
Nothing waits for the answer, so there is no timeout to get wrong.

**mshl v3, stage 1 (as built, 2026-09-03): the language core.** The
decisions in ROADMAP's locked table, built on the host first, with the
shell as the only host so far. *Functions are values*: `fn [params]
{ body }` anywhere, `def` as its named form, a block in argument
position as a function of `$it`; `map`, `filter`, `reduce`, `any`,
`all`, `find` take one; a `$var` (or `$rec.field`) with arguments is a
call. A closure snapshots the locals of the function that made it and
points at the *scope* it was defined in, reading names there at call
time — recursion and mutual recursion by name, never a self-pointer in
a value. *Memory is counted, exactly*: a line's arena as before; what
`let`/`def` bind at a top level is a **box** (an arena of its own with
a count; scalars inline, `let y = $x` shares, a record retains the
functions inside it); rebinding drops; a box at zero is freed at the
end of the top-level statement, never mid-statement, because the loop
rebinding a name may still be walking the old value. Frames (params,
captures, locals) are arena memory: a call allocates nothing lasting.
The one cycle — a scope's slots hold its closures, its closures point
at the scope — is collected knowingly: at every reclaim, an unheld
scope whose closures are referenced only from its own slots is freed
(`scopeGarbage`); the tests run under the leak-detecting allocator and
`deinit` must return every byte. msh's boxes come from a 1 MB chunk
pool (`lib/pool.zig`: first fit, marks cleared on free) — the first
freeing allocator in moss userspace. *Strong, dynamic typing*:
conditions take bools, `==` and `<` take one type, `+` never converts;
`str`, `int` (a result) and `type` are the conversions; strings are
validated UTF-8 with `len` in code points and `bytes` is its own type
(`to-bytes`, `from-bytes` → result). *Failure is a value*: `ok`/`err`
results, `?` unwinds to the enclosing function (an internal flag and
`Error.Runtime`, so the public error set did not change), `try { }`
turns a failing host command into an `err` with its message — the
bridge until host commands have signatures. *`match`* with patterns
over literals, bare words (the enumeration story), `ok`/`err`, lists
with `..$rest`, open records with `{ name }` shorthand, guards; the
exhaustiveness check is at parse time and deliberately blunt (a
catch-all, both result arms, or both bools). *Modules*: `use path`
evaluates a file in a fresh scope and returns its bindings as a record;
the scope lives while any of its functions does; no global namespace.
Two decisions taken while building: `?` at the prompt is an error, not
a print (nothing to return to); a one-line match arm is a pipeline, so
a bare word there is a command, as everywhere else — quote it. The
shell drill's language lines in QEMU (closures, `match` on a result
and on `try`, `?` inside a function, a module written to the volume
and `use`d, a typed error, a UTF-8 `len`) and seventeen host tests
cover it; the line editor had been dropping every byte above 0x7e, so
no UTF-8 could ever be typed — found by the drill's `"héllo" | len`.

**mshl v3, stage 2 (as built, 2026-09-03): a script is a program.**
`mshrun` (`user/mshrun.zig`) is an image like `ls`: it takes its world
over the boot channel — one view, an argument (the script's path in
that view), a console and an `out` when msh runs it — and evaluates
the script with the file commands as its entire host. Those commands
moved out of the shell into `user/fscmds.zig`, parameterized by a
resolver (msh: its view plus mounted shares; mshrun: its one view), so
the two hosts cannot drift. The rules: with an `out` the last value is
the result and nothing is rendered (a program returns a value); without
one every statement's value is rendered to the console or, as a unit,
to the log a line at a time; an error is exit 1 with `mshrun: path:
message`. A unit file gained `script: path`, which init hands over as
the argument text, so a script is a unit — eager, `oneshot`, `after`,
`essential` all apply, and a drill step can be a script (the archive's
`script-hello` unit runs `scripts/hello.msh` from a read-only view of
`boot/` in the system profile and the shell drill requires its log
line). The manifest `mshrun.msh` gives `fs: ""` — the whole filesystem
the shell holds, writable — and a narrower copy in a store is a script
confined to one directory. Not done: a script spawned on another node
(`rspawn` takes a catalog number and carries no argument text) waits
for the fabric surface, stage 4.

**mshl v3, stage 3a (as built, 2026-09-03): sockets as values.** The
language gained a value kind, the **handle**: a capability the host
holds for the program, with a kind, a number and a drop callback, in a
counted box like a closure — born on the dead list, kept by a binding,
released (drop called once) when the last reference goes, at the end of
that statement. `user/netcmds.zig` is the first host surface built to
the language's rules: `connect`, `listen`, `accept`, `send`, `recv`,
`close`, `status` on a network view, every outcome the network decides
a *result* (`err refused`, `err closed`, `err "timed out"`) rather than
a failed line, socket and listener handles whose drop is `tcp_close`.
Addresses parse in `shared.parseAddr` (dotted v4 mapped, v6 with one
`::`, host-tested). Waiting is polling with a tick's sleep, bounded;
doorbells are the next step. `mshrun` gained the `bootfs` grant (a
script read from the archive, no view needed) and the `net` cap; msh
offers the same commands when its unit gives it a view (the system
shell's does not). The network drill's third step is a script run from
the archive with nothing but a network view: the wire echo, then
listen–connect–accept over loopback in one program (the loopback
handshake completes inside `connect`), then a closed peer and a
refused destination as `err` values — it passed on the first boot.

**mshl v3, stage 3b (as built, 2026-09-04): the stack upgraded.** TCP
in netsvc is windowed now: a 4 KB send ring per socket (`tcp_send`
queues whole or answers `would_block` — a partial send would tear a
message for every client that assumes all-or-nothing, and they all
do), segments of the peer's MSS (the SYN option parsed, 1440 announced)
sent while the peer's advertised window has room, cumulative ACKs
freeing the ring, an 8 KB receive buffer whose free space is the
window we advertise. Retransmission is per connection with backoff
(200 ms doubling to 3.2 s, eight retries) and resends whichever is the
oldest unacknowledged thing — SYN, first in-flight segment, FIN. A
closed connection lingers in the stack, unaddressable, until its FIN
is acknowledged, so a program may close and move on and its last bytes
still arrive. Tables grew to 32 sockets, 16 views, backlogs of 8. The
loopback lesson held and gained a corollary: an emit runs the peer,
whose ACK runs our input, which wants to send more — `tcpOutput` is
guarded per socket so the nested call returns to the outer loop. The
language's network commands wait on a doorbell now, one notification
per host hung on every socket, instead of ticking. Bug found: giving
the socket table a non-zero default (the MSS) moved 400 KB of it from
`.bss` into the image, past the stage (then 256 KB) init loads images
through, which reports "image missing from the boot archive" for one
that does not fit — so the table is zero-initialized and `sockAlloc`
sets the defaults, and a misleading message has a story behind it.

**mshl v3, stage 3c (as built, 2026-09-04): HTTP.** Two pure modules
carry the format — `lib/http.zig` (requests and responses parsed
incrementally out of bytes, `incomplete` until the head and the body
it announces are all there; formatting with `Content-Length` and
`Connection: close`; URLs with IPv6 literals in brackets) and
`lib/json.zig` (the data subset out, objects as records and arrays as
lists in, `\u` escapes and surrogate pairs, floats refused because the
language has none) — and `user/httpcmds.zig` moves the bytes over the
network commands' raw socket operations. `http-read` and `http-write`
are the primitives; `http-serve $listener $handler [n]` is the loop, with
a handler as an ordinary function of the request record and its return
value deciding the response (a record is explicit, a string is text,
data is JSON; a failing handler is a 500 and the server goes on) — one
thread, since 2026-10-08 an event loop over up to eight open connections
(it was one connection at a time; for handlers that must run
concurrently, the worker-pool `serve` hands each socket to a worker whose
handler may itself call `http-read`/`http-write`);
`fetch URL [opts]` is the client, address-only hosts. `to-json` and
`from-json` joined the language. One request per connection, no
keep-alive, no chunked transfer: what a script needs, not a proxy.
The network drill's script serves four pages that the check itself
fetches through a slirp port forward — text, JSON, a POST echoed with
a custom header, a 404 — and `fetch`es from a canned server the host
runs as a slirp `guestfwd` command. Two bugs found by the drill: a
script that serves forever must say so *before* serving, and `mshrun`
had been printing a script's rendering only at its end — it streams
each statement's output now (`evalScriptEach`); and with clients
asleep on doorbells nobody called `netsvc`, so its retransmission scan
never ran and a lost SYN was never resent — the service has a clock
now (a kernel timer on its interrupt notification, ten ticks — a
second, as it turned out; one tick since the clock arc). Also
fixed on the way: a closed connection freed as soon as its own FIN
was acknowledged left the peer's FIN unanswered, and slirp retransmitted
it at us for a minute; a lingering socket now waits for the peer's FIN
too, or two seconds. And the shell itself, with the interpreter and
the file, network and HTTP hosts compiled in, passed 256 KB of code and
stopped loading — "image missing from the boot archive" again — so the
loader stage is 512 KB (128 pages) and, since a stage is one shared
buffer, `shm_max_pages` went from 64 to 128.

**mshl v3, stage 4a (as built, 2026-09-04): the bulk transport and
remote stages.** A shared-memory cap attached to a badged call does not
cross the fabric; its *contents* do now. The caller's fabric maps the
cap as the session's buffer and tells the peer its size in the
`call_req`; the peer makes a twin and attaches it to the exported
channel with the caller's own words, so the service sees an ordinary
`attach_buf`. Every forwarded call is preceded by `fw_bulk` frames
carrying what changed in the caller's buffer since the last exchange,
every reply by `fw_bulk_resp` frames carrying what the service changed
in the twin, each side diffing against a shadow of what the other
holds — a call costs the bytes that moved. Frames are capped at the
network view's page (4 KB sealed), the peer's receive buffer grew to 8
KB, and wire version is 6. A session's death crosses as `fw_release`:
the peer drops the export — channel, twin, and a spawned child's
control cap, so the child dies and its memory returns. On top of it,
`x | remote NODE { … }`: `mshrun` in a remote-stage role, spawned by
the fabric, served one `run` — script text and input as a data
literal in, the value as a data literal out — and closures remember
their source so a block can be shipped. Three bugs, all found by the
fabric-login drill's new script. The diff's run scan ended one byte
short after a quiet gap and re-scanned that byte forever, spinning the
serve thread and silencing the node until its peer dropped it —
`peerFailed` now names every reason in its log line, because "peer
lost" without a cause cost an hour. The fabric kept every spawned
child's control cap, so a finished stage kept its 4 MB reserved and
the second spawn was refused with a bare `no_space` — the kernel now
logs a refused spawn's cause (`QuotaExceeded`), the export holds the
control cap and drops it on release. And half a megabyte of static
shadow memory pushed the drill's fabric service — spawned with the 1
MB default — past its budget once a child's pages were charged up the
chain to it: shadows are shared-memory pages made on attach and freed
on release, and a fabric service has an explicit budget (4 MB / 16 MB)
in its unit and in the kernel drill, because *it pays for the children
it spawns*. Along the way: `match` arm bodies are statements (an `if`
in an arm was parsed as a command and its `>` as a redirect), and
init's unit table grew to 48.

**Users, stage 4 (as built, 2026-09-04): one home, wherever you log
in.** A user's home stays on the node where it was born; a session
elsewhere reaches it through a lease. The manager where the user logs
in fetches the record (cached with `home: <node>`), unseals it, asks
the home's manager for a challenge, signs the nonce with the identity
key, and — on the lease cap the challenge came with, through a buffer
the bulk transport carries — hands over the signature; verified under
the record's public key, and with no session or lease holding the
home, the answer is a rw view of the home's ciphertext directory. The
session's home service is spawned *locally* with that view as backing
and the key derived from the identity: the key never leaves the node
where the passphrase was typed, the home's node ships only ciphertext,
and every mossfs block crosses as one proxied exchange. One server per
home: a lease refuses a local login and a local session refuses a
lease; the lease dies with its cap (logout, or the node). No fallback
home: a login whose home node is unreachable fails and says so — a
second home that silently diverges is the worst outcome. Decided with
the user: this is the model, a local block cache in the home service
is the performance step (the lease makes the cache exclusive, so it
needs no coherence), and moving a home is an administrative action to
come. The drill proves it with a wiped disk: alice writes on node 2,
node 2 forgets everything, alice reads it back on node 2 from node 1.
Two bugs found, one of them old. The fabric answered control requests
with token-less replies, which the kernel delivers to the *oldest*
parked caller — with a remote stage's call parked, the session
manager's `lookup` answer landed on it (a `FabResp.num` read as
`RunResp.refused`); every fabric reply now carries its request's
token, and the rule is in HACKING. And a node hosting both remote
stages and remote homes ran out of the fabric's eight sessions and
exports; both are sixteen. Also: the session manager's badge-death
handler and lease table, and `usersvc`'s gate now admits `attach_buf`
on a lease cap and nothing else there.

**Users, stage 4b (as built, 2026-09-04): the remote home's speed.**
Measured first: a cold 64 KB read from a remote home took 55 ms, one
fabric exchange per 4 KB block. Two changes and a measurement in the
gate. The home service's backing layer keeps a **read-ahead window**:
a miss fetches a whole 32 KB window aligned to its size, later blocks
in it are served from memory, and writes go through it (patched, or
the window dropped) — sound because the lease makes this service the
volume's only writer. And the transport carries a window in one
exchange: netsvc's `tcp_send`/`tcp_recv` take 32 KB (a view attaches
8 pages), the send ring is 32 KB and the receive buffer 64 KB, the
fabric's frame cap and bulk chunk follow (32 KB frames, 64 KB peer
receive buffers), 16 sockets per service, budgets raised where the
network runs (8 MB). The same read is 4 ms now; the warm read and the
deferred write about 2 ms; the fabric-login drill prints all three on
every gate run. Two bugs paid for it. Resetting a socket or a peer by
struct literal built the 96 KB record on the stack and overflowed the
thread; the buffers live in arrays beside their tables now. And the
empty 64 KB receive buffer advertised a window of 65536, which a
16-bit field cannot hold — the checked cast panicked netsvc silently
and every client saw `peer_dead`; the window is capped at 65535. Also
in this step: `now` and `sleep` as shared host commands, and the
language pools call frames per line (a `map` of ten thousand made ten
thousand frames from the arena and ran out at a 64 KB `join`).

**mshl v3, stage 5a (as built, 2026-09-04): a tree-sitter grammar.**
`tools/tree-sitter-mshl/` describes the language for editors: the same
decisions the interpreter makes, made by GLR and precedence instead of
by hand — a stage headed by a bare word is a command (dynamic
precedence over reading the word as a string), one headed by a
variable with arguments is a call, `where` takes an expression, and a
`.` glued to a primary is field access even though `.` may begin a word
(an immediate token with lexical precedence beats a longer word; with
whitespace before it, `.hidden` is a word). Statements are separated,
never adjacent — a rule that must not match the empty string, so the
list is non-empty and blocks hold an optional one. The corpus is
recorded parses (`tree-sitter test -u`) read and corrected: the first
recording had every argument of a command as its own statement, because
a generator error hidden behind a grep left the previous parser in
place. Every `.msh` file in the repository parses clean, and the
highlight query covers keywords, operators, variables, commands,
fields and keys. Not in the gate: the grammar is host tooling, checked
with `tree-sitter test`; the rule that a syntax change updates it is
in HACKING.

**mshl v3, stage 5b (as built, 2026-09-04): the formatter.**
`tools/mshfmt.zig` is the first tool on the grammar: the generated
`parser.c` and the host's tree-sitter runtime (`libtree-sitter.a`,
`brew install tree-sitter`; `-Dtree-sitter=PREFIX` elsewhere) linked
into a hosted Zig program through `@cImport`. It does not pretty-print
from the tree; it walks the tree's leaves in source order — atomic
nodes (strings, variables, numbers, keys, comments) copied whole — with
the count of line breaks before each, and emits them with two decisions
per leaf: whether a line break survives (the author's do, capped at one
blank line; the leaf then indents by bracket depth) and whether a space
goes before it (by the kinds of the two neighbours: none inside `()` and
`[]`, spaces inside `{ }`, none around a glued `.`, before `?`, `,`,
`;`). The one rule that looks across leaves is alignment: in a record
written one field per line, a run of one-line fields on consecutive
lines — each with the line to itself — pads its keys to the longest, as
gofmt does; a multi-line field, a blank line or a comment ends the run.
A file with an error node is left alone. The tests format, format
again, and compare the S-expressions of both parses; `zig build
fmt-test` adds `--check` over every `.msh` under `boot/`, found by
walking, so a file that is not formatted fails the step and a new one
cannot be forgotten. Not in the gate (host tooling; needs the runtime),
but part of finishing a change to anything under `boot/`.

**mshl v3, stage 5c (as built, 2026-09-04): lint.** `tools/mshlint.zig`
shares the parser with the formatter (`tools/mshtree.zig`: the C
runtime behind a few helpers — kind, text, field, positions) and adds
the one analysis a language server will need too: scopes. A scope is a
function body (`def`, `fn`, a block argument) or the file; a block
under `if`, `for`, `while`, `try` or a match arm is not one, because at
run time it binds in the enclosing frame. Each scope is collected
first — every `let`, `def`, `for` name, pattern binding and record
shorthand anywhere in it, with function bodies skipped — then checked:
a `$x` or a `$x` inside a string resolves up the chain, counting a use
on the binding it finds; none anywhere is "not bound", and a use in the
same scope that starts before every `let` of that name there is "used
before" (across scopes order is not checked: `def f { $x }` is fine
with `let x` after it, which is how closures resolve). The implicit
names (`it`, `in`, `acc`, `req`) are bound in every function scope and
the file's. Unused is reported only for a `let` in a function: a file's
top level is what `use` exports. The `match` check is the parser's
exhaustiveness rule transcribed (catch-all; `ok _` and `err _`; `true`
and `false`; guards never count) plus the arm after a catch-all;
duplicate record keys and a `def` over a builtin name (the list is
`lib/mshl.zig`'s, imported) round out the language checks. The one
host-specific check is the unit file: under `conf/units/` and
`conf/session/`, a top-level key `parseUnit` does not read, because
init ignores unknown keys and a misspelled `image:` is a unit that
silently never starts. Diagnostics are `path:line:col: message`, sorted,
exit 1 if any; `--stdin NAME` for editors. `zig build lint-test` runs
its tests and the lint over the tree.

**mshl v3, stage 5d (as built, 2026-09-04): the language server.**
`tools/mshls.zig` is the lint and the formatter behind the Language
Server Protocol: stdio, `Content-Length` frames, JSON-RPC parsed into
`std.json.Value` and answered with typed structs through the
stringifier. Documents are synced whole (a script is small; analysis
is a parse and one walk) and re-analyzed per request rather than
cached — simpler, and fast enough that nothing else is worth it yet.
Every query starts from the lint's `Analysis`: diagnostics are its
diagnostics with byte ranges turned into line/UTF-16 positions and its
severities (an error is what would fail when the line runs); hover and
definition look up the reference or binding under the cursor (a `$x`,
a `$x` in a string, a command naming a `def`) and describe it from its
binding — the `let` line, the `def` header up to the body, what an
implicit name is — or, failing that, say "builtin" for a builtin's
name; symbols are the file scope's `let`s and `def`s; completion is
`Analysis.visible` at the cursor (innermost first, each name once) and
then the builtins; formatting is `mshfmt.format` as one edit over the
whole document, none when unchanged, none when the text does not
parse. The server is a struct that takes one message and appends its
replies to a buffer, so the tests are the protocol itself (framing
checked, JSON parsed back) with no transport; `main` is the frame
reader. Not built: rename, references, incremental sync, semantic
tokens — the tree-sitter highlights cover the last, and the rest wait
for an editor to ask.

**mshl v3, stage 6 (as built, 2026-09-04): shapes, signatures,
results, floats, the library.** The residuals of stage 1, closed
together because they are one idea: the boundary is where a type is
checked. *Shapes* are a value kind and a small grammar of their own —
type names, bare words as an enumeration's members, `[S]`, open
records `{ k: S }`, `ok S` / `err S`, `S | S`, `$Name` — written after
a `let name:`, a parameter, a `->`, a `match` subject, or the word
`shape`; the checker (`Interp.mismatch`) walks value and shape
together and names the first thing that does not fit by path
(`e.size is x, not int`, `t[0].name`, `r (ok)`). Checked where they
run and nowhere earlier; a `$Name` in an annotation resolves in the
closure's own scope (captured like any name) and a shape *value*
never carries one (`shape` resolves them when it evaluates).
`match v: S` checks the subject and then that the arms *cover* S
before any arm is tried — words by literal, `bool` by both literals,
results side by side, records by case splitting on the first field a
pattern names (the first cut asked one pattern to cover every field,
which refused `{ a: dir } / { a: file }` over `{ a: dir | file }`; the
split is the textbook one, and the two-field counter-example is in the
tests). *Signatures*: a host says, per command, its parameters, its
input and its answer as shapes (`Host.signature`), and the
interpreter checks the arguments and the input before the call and
the answer after it, blaming the host for the latter ("the host's
slip, not yours"); `mshl.shapeOf(T)` derives a shape from a Zig type
at compile time — struct to open record, enum to a union of words,
slice to `[S]`, `?T` to `S | nothing` — and `mshl.toValue` builds the
value from the same type, so `fscmds.Stat`, `Df`, the shell's `Proc`,
`Svc`, `Node`, `Mem` and the protocol's error enums are each declared
once; `signature NAME` hands the record back with its shapes as shape
values (`ls data? | check (signature ls).returns`); the builtins carry
signatures in a table of their own (`builtin_sigs`), checked at the
call the same way — which retired the hand-written argument checks in
the dispatcher — and rendered on an editor's hover (`first [count?:
int] (input: list) -> list`). *Results*: every
command whose outcome the world decides answers `ok v` / `err word`,
the word from the protocol's own enumeration (`shared.FsErr`, `NetErr`,
`FabErr`, `@tagName`), through new error-reporting variants in
`fsclient` (`fsListR` and kin) so the word is the service's, not a
guess; misuse is the signature's typed error; infrastructure that did
not answer is still `fail`. The prompt renders a top-level `ok` as
what it holds and an `err` as `err word`; `try` passes a result
through unchanged (it was wrapping `ok (err x)`); `use` reads a
result. *Floats* are a second number in a two-level tower with the first
(added 2026-09-06): two ints stay an int, but a float on either side
of an operator promotes the int and the result is float (`1 + 1.5`,
`7 / 2.0`), and `==` crosses the two by value; a shape annotation stays
strict, so `let x: float = 5` is still a mismatch (the lint now flags a
literal against a primitive shape without running). `float`/`int`
convert explicitly, `round`/`floor`/`ceil` round; floats are lexed by a
fraction or an exponent so `1.2.3` and `10.77.0.1` stay words, rendered
with a fraction always (`3.0`) and in exponent form when huge or tiny,
data and JSON on both sides. *The library*: `lib/msh/*.msh` — host-tested
through the interpreter's test host, packed into the archive as
`lib/` — is installed into the store by init beside the images — the text under its digest,
a manifest `{ source: "<digest>" }` — and `use name` (no `/`, no
`.msh`) asks the host for `module name`, which reads the shell's own
store then the system's, verifies the blob against the digest, and
evaluates it; `install name` copies a module like a program; `run`
gives a program the system store when its manifest says `{ tag: store
}` (mshrun's does). The grammar, formatter, lint and language server
learned the syntax (`typed_name` aliases the key token so `x:` keeps
its colon; the lint skips exhaustiveness when a shape is present; a
`:` leaf glues to its subject). Decisions taken while building: the
`shape` keyword takes *one* term (`shape (a | b)`), because a greedy
union read `check shape int | len` as the enumeration `int | "len"`
and silently ate the stage — a delimited annotation position takes a
bare union; a word spelt like a type name renders quoted (`"int"`) or
it would read back as the type, while `true`/`false`/`null` render bare
in a shape since they are words there; a bare word or number before
the match colon is one token (`dir:`, `5:`) and is split by the
interpreter, but the tools' grammar wants a variable or parentheses.
A function value alone in a stage with pipeline input is called with
it (`[1, 2] | $m.sum`): there was no other way to call a function of
no parameters reached through a record, and `$f` by itself stays the
value. In Zig, `shapeOf` and `resultShape` build their slices at
compile time and refuse a runtime call, so a host keeps its shapes in
container constants. Two runner lessons: the console tap was a 64 KB
buffer whose reader thread quietly stopped when it filled, so once
the scripted session said more than that every later step looked
like a shell that hung on a line it had in fact answered — the tap is
4 MB now and an overflow is a named failure, a failed step prints what
the console said on one line and keeps the whole transcript beside the
kernel log (a raw carriage return in that dump hid an answer behind
its echo, and a grep that read only the echo's line made an answered
step look like a hang twice); and a userspace panic exited with 255 and no
word, which reads the same way from a console, so msh and mshrun log
the panic message first. The shell drill grew a dozen steps (a result matched on
its word, a wrong argument refused by a signature, a float, an
annotated `let`, an uncovered enumeration, `use math` from the store,
a script that `use`s it under `mshrun`) and the login drill installs
a module into a home.

**mshl v3, stage 3d (as built, 2026-09-04): keep-alive and chunked
transfer.** `lib/http.zig` frames a body three ways now — a length,
chunked (decoded in place of the sizes and trailers, `len` still the
bytes consumed as sent so the next request is found behind it), or
the close — and every parsed message says `keep`: HTTP/1.1 unless
`Connection: close`, HTTP/1.0 only with `keep-alive`, never after a
body that ran to the close; 204, 304 and 1xx end with their head.
What is written always carries a length and the Connection header the
caller decides. In `user/httpcmds.zig`, `serve` answers every request
a connection carries: bytes past the end of one request wait in a
per-socket leftover (eight slots of a receive's size, static, since the
interpreter's arena is a line's) so pipelined requests parse whole,
and the connection ends when the peer says close, a handler's record
says `close: true`, the count runs out, or it sits idle three seconds
— the wait is `Net.recvSomeFor`, a kernel timer (`timer_arm`) ringing
the host's doorbell with a bit of its own beside netsvc's, and since
that bit may still be latched from the last arming, a wake counts as
the timeout only once the clock agrees. `fetch` keeps up to four idle
connections by address and port; a kept connection the peer closed
while it sat answers nothing, which is the one case worth a single
retry on a fresh connection (the drill's canned server, a `printf`,
does exactly that). The network drill's server now serves seven
requests over six connections — the runner pipelines two on one and
sends a chunked POST on another — and the script fetches twice.

**Networking, UDP (as built, 2026-09-04).** Datagrams joined the stack
as the first step toward name resolution: a table of eight UDP sockets
in netsvc, each a bound port, a doorbell and a queue of eight datagrams
kept with their sources; `udp_bind` (0 for an ephemeral port; a
filtered view may bind only so, and hears only from its one allowed
peer), `udp_send` with the destination address in the view buffer
ahead of the bytes (a request carries three words, and an address is
two), `udp_recv` answering the source the same way; UDP socket numbers
start at 1000 so `watch` and `tcp_close` serve both kinds. The
checksum is the pseudo-header sum TCP uses with protocol 17 and a
zero folded to 0xffff; loopback goes straight back into `udpInput`,
as TCP's does. `shared.formatAddr` renders an address as text (dotted
for v4-mapped, RFC 5952 `::` for the longest zero run) so a datagram's
`from` is a string a script can match. In the language: `udp-bind`,
`udp-send`, `udp-recv` (a `{ from, port, data }` record), `close` and
`status` on a `udp` handle. The network drill's script sends to a
bound port from an ephemeral one over `::1` and `10.0.2.15` and
answers back.

**Networking, names (as built, 2026-09-04).** Three pieces on top of
UDP. `lib/dns.zig` is the wire format and nothing else — build a
query (recursion desired, an OPT record announcing 1232 bytes), parse
a message (labels, compression pointers with a hop limit and no
forward references, the question echoed, records raw with their
offset so a CNAME can be read), gather the addresses for a name
following a CNAME chain within the answer with the smallest TTL, and
build an authoritative response — host-tested against hand-written
packets. The resolver lives in netsvc, which has the timers, the
clock and the sockets: a lookup asks the current resolver for AAAA
and A at once (two ids stepping through the id space from a boot-time
seed, one source port chosen at boot), the tick resends after half a
second and moves to the next resolver after two tries, a REFUSED or
SERVFAIL moves on at once, and the lookup finishes when both questions
are answered or the last resolver gave up — with what came, or
`nxdomain`, `refused`, `timeout`; answers are cached by TTL (bounded
to an hour, a minute for a negative one) in sixteen slots. The
protocol is `resolve` (the name in the buffer; answers a lookup
number a `watch` can ring) and `resolve_check` (the addresses in the
buffer, or the error, freeing the lookup); any view may resolve, since
a name is a question and the allowlist judges the address that comes
of it. Resolvers come from the unit's settings file — `conf/net.msh`,
delivered by init's new `file:` give, the `secret` mechanism for bytes
that are not secret (kept, not wiped, up to 2 KB) — `::1` first for
the node's own dnsd, then slirp's forwarder. `dnsd` (`user/dnsd.zig`)
is that server: one zone from `conf/dns.msh` given the same way, UDP
53 on its own network view, A or AAAA by the address's family,
NXDOMAIN in the zone, REFUSED outside it. In the language: `resolve`,
and a name wherever an address goes; `Net.connectHost` tries the
addresses in order with a bounded attempt (a kernel timer on the
doorbell, as the timed receive) while more remain. Found by the
one-off wire test the gate cannot run: with a public name answering
two IPv6 and two IPv4 addresses and slirp routing only IPv4, connect
by name sat through the stack's whole retransmission run per IPv6
address and the drill's hang watchdog fired — the bounded attempt is
the fix, and dnsd answering NXDOMAIN for every unknown name had kept
the resolver from ever asking slirp, hence REFUSED outside the zone;
and `fetch` had taken its socket from a single-address connect and
keyed its pool by that address, so it never got past the first IPv6
answer — it connects through the whole list now and keys the pool by
the host as written. With those three, the test fetched a public
page by name: status 200, chunked and keep-alive, from a real server,
in about a second — the arc's two stages meeting.

**The clock (as built, 2026-09-05).** Built ahead of TLS, whose
certificate checks want the time, and small by design. The kernel
keeps one number, the Unix time at which the cycle counter read zero,
and where it came from: `kernel/clock.zig`; the port reads the
real-time clock once at boot through a HAL entry
(`arch.platform.rtcSeconds` — on aarch64 the PL031 found in the device
tree by compatible string, its data register mapped live and read
once; on x86_64 the loader's date-at-boot response — firmware's clock
through UEFI, the modern path, the CMOS ports being legacy — plus the
seconds since boot from the TSC), and two
syscalls expose it: `clock_get`, for anyone, since reading time is not
authority, and `clock_set` behind a new `clock` capability, the grant
a unit asks for by name. Userspace adds its own cycle count
(`usys.wallMs`). The time service (`user/clock.zig`) is SNTP both
ways — `lib/sntp.zig` builds and reads the packets and turns a round
trip into an offset and a delay, `choose` takes the median of the best
half — asking each configured server (names resolve) four times and
setting the clock by the winner, refusing an offset over a day, asking
every thirty seconds until it knows the time and hourly after; and it
answers SNTP on UDP 123 so a node learns the time from a peer. Its
loop is one doorbell over two datagram sockets, and while its own
question is out it keeps answering others — which is how the drill
syncs a node from itself over loopback (offset 0, delay 0, four
samples). `lib/civil.zig` is Hinnant's days-from-civil arithmetic and
ISO 8601 text, round-tripped across four thousand years of dates in
its test; `date` in the language answers the record or `err
no_clock`. Two things the tests caught: an NTP fraction converted by
truncation lost a millisecond each way (rounded now), and a signed
year zero-padded by `std.fmt` prints with a plus sign. One thing the
first boot caught: a "never synced" sentinel of `minInt(i64)`
overflowed the first subtraction, and the service's panic — logged
now, thanks to the earlier lesson — said so in one line. And the wire
check found the day's largest bug, older than the day: the kernel
tick is a tenth of a second, and `sleep` and `timer_arm` count ticks,
but the language's `sleep`, and every timed wait written this day —
HTTP's idle and stall limits, the bounded connect attempt, the SNTP
reply wait, netsvc's own retransmission scan ("every tenth of a
second", armed for ten ticks) — had assumed ten milliseconds, so each
was ten times what it said (a 3 s idle was 30, a 1.5 s attempt 15, and
one silent IPv6 address cost an SNTP sync eight seconds). `usys.tick_ms`
and `msToTicks` are the single conversion now; every caller speaks
milliseconds; the scan runs every tick.

**The clock, part two (as built, 2026-09-05): what it changed.** The
re-evaluation the clock arc promised, done as code where a decision
had been a workaround. mossfs had stamped every change with seconds
since boot — `fs.zig`'s `nowSec` was the cycle counter over its rate
— so a file written a minute into day two sorted before one written an
hour into day one; it stamps wall seconds now, and 0 when the system
does not know the time, the same "unknown" the archive's files always
reported. The log had no time at all: one `stamp` in `kernel/log.zig`
now leads every line, the kernel's and a unit's alike — `03:14:22.123`
once the clock is known, `+12.345` seconds since boot before — and the
runner's `readLog` removes stamps before matching, so no marker
changed and a `grep` on a kept log still sees the time (the guest and
vmnode drills caught the case missed on the first pass: a guest's line
arrives inside the host VMM's stamped line, `19:27:50 [vmm] guest|
+0.502 [info ] …`, so both stamps must go); the calendar
moved to `shared/civil.zig` for the kernel's sake (lib/ cannot see
shared, and http.zig takes its Date text from the host instead).
HTTP responses carry `Date` when the clock is known. And the clock
became the fabric's: `clock-cluster` runs in the system profile, node
1 serving SNTP from its RTC and every node asking for it — by *name*,
`node1.moss.test` (2026-09-09), asking again every ten seconds until the
first answer since a peer may still be booting; the fabric-login drill
requires node 2 to have synced from node 1 (the `fabric` drill is the
kernel's own driver — no init, no units — which the first cut of this
check forgot).

**Fabric node names (2026-09-09).** The cluster addressed its nodes by
literal — `10.77.0.N` in the clock's settings, the fabric's own transport
by node id. Now the cluster profiles run `dnsd-cluster`, a name server
beside the clock, serving the static node-name zone (`conf/dns.msh`:
`node1`/`node2` under `moss.test`, each its `10.77.0.N` A record and
`fdcc::N` AAAA); the cluster network view (`net-cluster`) points every
node's resolver at its own dnsd on loopback (`::1`), so a name resolves
without a slirp gateway (there is none on the fabric segment). Each node
runs its own dnsd over the shared static zone — a deployment-wide hosts
file, served, not a dynamic membership map (that would learn addresses
from the fabric's member view — a later step). The proof rode an existing
path: the SNTP sync's server became `node1.moss.test`, and because the
clock retries resolution every ten seconds until it syncs, the
boot-ordering race (dnsd not up when the clock first asks) resolves
itself; the flogin drill's cross-node sync now goes by name end to end.

**The dynamic node map (2026-09-09): names track membership.** The later
step above. `dnsd-cluster` is now handed a fabric front channel
(`give: { tag: fabric, unit: fabsvc }`), and a `nodeN.moss.test` query
consults fabsvc's live membership instead of a hardcoded list: an up
member answers `10.77.0.N`/`fdcc::N` — built directly as the OS's address
words by the same convention netsvc assigns itself (`nodeIp4`,
`fdcc::<node>`), so `fdcc::10`'s hex-vs-decimal trap never arises — a
member the node has seen but that is now down is NXDOMAIN, and a node the
fabric has never heard of falls through to whatever the static zone says.
So a name appears when its node joins and stops resolving when it leaves,
across whatever set of nodes is actually up — no zone edit. `node1` stays
in the static zone as the bootstrap seed name (a joiner resolves its seed
before it is a member of anything, and the plain net-drill `dnsd`, which
has no fabric, still needs it); every other `nodeN` is left to the
overlay. The query fabsvc answers is `member_state{node}` → a single word
(2 up, 1 down, 0 unknown), deliberately *not* the buffer-based `members`
listing: `fab_buf` is one shared global that every client's `attach_buf`
overwrites, so a third concurrent reader (dnsd, beside usersvc and the
shell) would race it — a word reply needs no buffer and cannot. The proof
(the flogin drill): `node2.moss.test`, removed from the static zone,
resolves on node 2 only because node 2 is a live member of its own
fabric — `fabname: node2 -> fdcc::2 10.77.0.2` in the log, a joiner-side
oneshot the runner checks. What stood: liveness on monotonic
time, certificates without expiry (a node with no RTC cannot judge
one), records without expiry, the resolver's monotonic TTLs, shares
that end with the session — the roadmap entry says why for each.

**TLS, the client (as built, 2026-09-05).** `lib/tls.zig` wraps the
standard library's TLS 1.3 client (`std.crypto.tls.Client`) so that
nothing in it touches a socket, a clock or an entropy source: a
`Transport` is two function pointers (send every byte; receive some),
the wall clock and 240 random bytes are handed in, and the trust roots
are a `Certificate.Bundle` built from PEM text by our own loop (the
library's loader wants an OS file). The client's `Reader`/`Writer`
seams made this a hundred lines: a `stream` that receives into the
reader's buffer and a `drain` that sends the writer's; the `.bundle`
option wants an `Io` and a lock the client only reaches to fetch a
missing root from the OS, which never happens off one — the lock is
uncontended and the `Io` is `undefined`, and the comment says so. A
session owns four record-sized buffers (the two the client asserts on
its wire side, its own read buffer, a 4 KB write buffer), so
`user/tlscmds.zig` keeps a table of four sessions and the roots' arena
in a buffer mapped on first use, and answers for `send`/`recv`/
`status`/`close` on its own handles before the socket commands do;
`fetch https://` goes through a `Conn` that is a socket or a session.
The roots reach a program as a *file given under a tag* — `{ tag:
roots, file: tls/roots.pem }` — a new delivery: init copies the archive
file into a shared buffer of its own (a u64 length, then the bytes)
and gives the cap, since the 2 KB `file:` delivery is for settings.
The gate proves it against `openssl s_server -www` on the host, the
certificate for `tls.moss.test` (the drill's zone maps it to slirp's
host address) signed by a root only the drill trusts; the wire was
proved once by hand against example.com and cloudflare with the
Mozilla bundle. What it took to get there, each a lesson: a TLS 1.3
server's first records after the handshake are session tickets that
yield no application data, and a `read` that took an empty fill for
end of stream ended every response at zero bytes; the client with its
cipher suites and certificate parsing is 450 KB of ReleaseSafe code,
which put msh past the 512 KB program stage (the shared-buffer cap
went to 256 pages, the stage to 1 MB); the `net` profile ran no `rngd`,
so the first handshake found an unseeded pool (`no_entropy` — the
profile has it now, and the drill's QEMU an entropy device); and the
handshake — hybrid key share, a certificate chain on the stack — needs
more than the 96 KB user stack, which faulted 27 KB below its floor
(256 KB now, eagerly mapped, sixteen domains at most).

**TLS, the server (as built, 2026-09-05).** The standard library ships
no TLS server, so `lib/tls.zig` grows one — TLS 1.3 only, written on
the same primitives the client is (`tls.hkdfExpandLabel`, the AEAD and
hash suites, `Certificate.der`), over the same `Transport` and `Wire`
adapters, so it too touches no socket, clock or entropy. One key
exchange (x25519), the three IANA AEAD suites chosen from what the
client offers, a certificate chain and an ECDSA P-256 or Ed25519 key
loaded from PEM into an `Identity` (SEC1 and PKCS#8 both parsed); no
client certificates, no resumption, no HelloRetryRequest — a client
with no x25519 share is refused. The handshake is one function
generic over the negotiated suite: read the ClientHello, derive the
handshake secrets, write ServerHello + an encrypted flight
(EncryptedExtensions, Certificate, CertificateVerify signing the
transcript, Finished), then read and verify the client Finished.
Application records dispatch on the AEAD alone, since all three share a
12-byte nonce and 16-byte tag. In the language it is `tls-listen PORT`
(a TCP listener the host presents as a `tls-listener`) with `accept`
and `serve` shaking hands over it — httpcmds runs its accept/read/
handle/write loop over a `Conn` that is a plain socket or a tls
connection, so a handler is the same ordinary function either way, and
`http-read`/`http-write`/`serve`/`accept` type-check against a
`one_of` of the plain and tls kinds (tlscmds owns `accept`'s
signature). The identity reaches the program as a tagged-file
certificate and a `secret` key, the same capability shapes as the
roots. The gate proves it the hard way: `openssl s_client` connects to
the drill's server through a slirp forward, verifies the chain against
the drill's root, and reads the page — an independent implementation
on the other end, the mirror of the client's `openssl s_server`. Two
lessons on the way there: openssl negotiates a SHA-384 suite where our
own client took SHA-256, so a CertificateVerify buffer sized for the
32-byte transcript overflowed on the 48-byte one; and a listener made
by `tls-listen` must be hung on the network doorbell (`n.watch`) like
any other, or `accept` sleeps forever while the client waits — the
handshake deadlock reads on the wire as "shutdown while in init".
Not built beyond the client's list: client certificates, resumption,
revocation, and RSA server keys.

**DNS over TLS (as built, 2026-09-06).** The resolver in `netsvc` is
event-driven and non-blocking; a TLS handshake is a blocking,
multi-round-trip exchange, and pumping one inside netsvc would either
starve the stack or demand reentrant event processing. So DoT is a
separate program, `dotd`, shaped exactly like `dnsd`: one thread, one
query at a time. It binds UDP 53 on its view, which makes it an
ordinary local resolver as far as netsvc is concerned — point
`conf/net.msh`'s `resolvers` at `::1` and the existing forwarding path
carries queries to it, no netsvc change at all. For each datagram it
opens a TLS 1.3 connection (the `lib/tls.zig` client over its own TCP
socket, verifying the upstream against the roots its unit gave and the
wall clock), frames the query as DNS-over-TCP does — a two-byte length
then the message — reads the reply the same way, and sends it back. It
never parses the DNS; it moves opaque messages, so it is purely the
resolver's private path out. The gate's upstream is `tools/dot-
responder.zig`, moss's own TLS server (again `lib/tls.zig`) run over
stdio by a QEMU `guestfwd ... -cmd`, answering a fixed zone from
`lib/dns.zig`'s `buildResponse`; the `dot` drill points netsvc at dotd
and watches a name only that responder knows resolve to its address.
The lesson this arc paid for was in the responder, not the forwarder:
`std.Io.Reader.readVec` returning zero is transient, not end of stream
(only `error.EndOfStream` is a close), and a transport that took the
first zero for a close aborted the handshake on its very first read —
the moss socket API says `closed` explicitly, but a raw byte reader
does not. Not built: keep-alive (a fresh connection per query),
DNS-over-HTTPS, and a resolver that speaks DoT itself rather than
through dotd.

**Assets, updated in a running system (as built, 2026-09-06).** Trust
roots expire and rotate, and timezone and locale databases will follow;
baking them into the read-only archive would mean a rebuild to change
one. So the archive became a *seed*, and `assets/` a new filesystem
tier (a top-level tier is fixed at format, so it is in `std_hierarchy`
beside `img/` and `home/`, not something a program may `mkdir`). At
first boot init lays every archive entry under `assets/` into the tier,
skipping ones already present so an update survives reboots — the same
installer pass that content-addresses programs into `img/`
(`installAssets` beside `installImages`, sharing one attached buffer:
the first cut attached a second buffer to the same view and every write
silently failed, because a view holds one). A program reads its asset
from a view it holds and reloads when the file's mtime *or* size changes
— mtime alone is second-grained, so a bundle swapped within the same
second as the read would be missed, and size catches the common case;
`fsclient.readWhole` is the no-allocator read a service uses. The
authority to update is nothing new: a read-write view of the path. dotd
and the msh TLS hosts both moved their trust roots off a spawn-time
capability onto `assets/tls/roots.pem` this way; the `dot` drill proves
the whole loop — seed, resolve over TLS, overwrite the roots with a
root that does not vouch for the upstream, and watch the next resolve
turn untrusted with no restart. This is the one way reference data ships
and updates; a package manager, if it ever comes, would sit on top of
it, not replace it.

**Locale formatting from CLDR (as built, 2026-09-09).** The locale
database the assets note foretold. Numbers, dates and money read
differently in every place — `1,234.56` / `1.234,56` / `1 234,56`,
`$1,234.56` / `1.234,56 €` / `￥1,235`, `Sep 9, 2026` / `2026年9月9日` — and
that knowledge is Unicode CLDR's, ~50 MB of it. moss carries a distilled
slice: `lib/locale.zig` is a pure, freestanding, host-tested formatter
over a compact 1 KB blob (`assets/locale/cldr.db`) holding, per locale,
the number symbols and grouping/fraction rules, month and day names, am/pm
markers, the CLDR date/time patterns, and a small currency table. It
parses the blob with no allocator (borrowing its bytes) and renders CLDR
patterns straight — a run of a letter is a field of that width, quotes and
non-ASCII bytes like 年月日 pass through — so the 12-hour-with-a-marker vs
24-hour clock, the month names, and the field order all follow the locale.
Region tags fall back to language (`de-AT` → de-DE), and JPY's zero
fraction digits come from CLDR's supplemental data, not a guess.

The pipeline stays hermetic. `third_party/cldr/*.json` are faithful
projections of CLDR 48.2.0 — a few hundred bytes each, every value
verbatim; `tools/cldrgen` distills them into the blob (parsing the CLDR
number patterns into structured fields, and reusing `lib/locale`'s own
serializer so writer and reader cannot drift), run offline as `zig build
cldrgen` like `mkfont`. The blob is seeded into the assets tier and read
the same self-owned, live-reload way trust roots are: `user/localecmds.zig`
holds a read-only `assets/locale` view (given under `{ tag: locale }`),
loads `cldr.db`, and reloads it when the file's mtime or size changes — so
the auto-updater dropping a fresher database in takes effect with no
restart. It adds the shell/script commands `fmt-number`, `fmt-int`,
`fmt-money`, `fmt-date`, `fmt-time`, and `locales`, compiled into mshrun
(no service — the formatter is pure and the data is small). The GUI login
clock, which had hardcoded English month names, now reads `fmt-time` /
`fmt-date`. The `locale` drill boots the fs stack from a lone view give
(lazily, like fontcli), formats the four launch locales, and asserts the
groupings; the `gsession`/`gisession`/`guishell` drills still pass with
the localized clock. The four launch locales are en-US, de-DE, fr-FR,
ja-JP; more, plurals, and relative time are a schema extension away.

**A shared locale service (as built, 2026-09-10).** The formatter began
as a per-process library: each program parsed `cldr.db` itself and held its
own default locale, so a locale choice in one program (the settings app)
never reached another (the top-bar clock). `user/localesvc.zig` centralises
it into a system service, the way fontsvc centralises type — it parses the
CLDR db once (through the `assets/locale` view, live-reloaded when the
updater swaps it), holds the session's current locale, and formats numbers,
integers, money, dates and times on request. `user/localecmds.zig` is now a
thin client: `fmt-*` marshal the value and locale tag over the service's
request buffer and read the formatted string back, and `sessionlocale`
sets the service's default — so one push drives the whole session's
formatting at once. The client model is fontsvc's exactly: a client
`register`s for a badged channel and attaches its own buffer, keyed by
badge so concurrent clients (a greeter's clock and a settings sample) never
trample one buffer; the `.locale` cap changed from a read-only view into
the service channel, and the service holds the view instead. A typed
message carries only its tag plus three payload words, so the format
request packs `kind`, the tag length and the width/currency length into one
`meta` word beside the value (the same four-word ceiling that shaped
statfs). The service logs the applied locale on a push (a durable trace,
and what a drill keys on). Every locale consumer — the `locale` drill, the
auto-updater, the top bar, the greeters, the settings app — now formats
through the one service; formatting output is unchanged (still the pure
`lib/locale`), so the drills pass verbatim.

**The locale auto-updater (as built, 2026-09-09).** The mechanism that
keeps the database fresh — and moss's first service that reaches the
internet on a timer. `user/localeupd.zig` is the dotd model turned around:
where dotd *reads* trust roots from a view, this *writes* a locale database
into one. On a schedule it fetches a fresher `cldr.db` from a configured
upstream over TLS (the same `lib/tls` client dotd uses — roots loaded from
the assets view and hot-reloaded, certificates dated by the wall clock),
validates it by parsing it (`lib/locale`, so a truncated or garbage blob is
refused and the good one kept), and, if it differs from what is installed,
writes it to a temp file and renames it over `assets/locale/cldr.db` — an
atomic swap a reader never catches half-written. The consumers reload on
mtime/size, so the new data flows out with no restart and no coordination.
It fetches the *pre-built blob* (cldrgen's output, served upstream), never
raw CLDR — no megabytes of JSON parsed on-device. Config
(`conf/locale.msh`, read from the boot data buffer like clock's): the
upstream URL, the certificate name (the upstream is reached by IP, so the
name is separate), the roots path, and `interval` — 0 fetches once and
exits, > 0 loops on a `timer_arm` notification every that-many seconds. It
is not in the `system` profile: a test OS has no real CLDR upstream, so it
runs only in its drill (and a deployment adds it with a real endpoint).

The `localeupd` drill is the assets-swap loop end to end, the way the `dot`
drill is for trust roots: `openssl s_server -WWW` serves a rel-bumped
fixture blob (`tools/testdata/cldr-fixture.db`, cldrgen with `--rel`) over
TLS on the host, the guest reaches it through slirp as 10.0.2.2, and the
updater fetches, validates, installs, and logs `installed CLDR
48.2.0-upd` — a release string only the fetched blob carries, so the log
proves the new bytes came off the wire and landed in the tier.

**Concurrency, stage 1: workers (as built, 2026-09-06).** The language
has no threads — shared mutable interpreter state is the race the model
refuses. Concurrency is *domains*: `spawn { handler }` starts a worker
(an mshrun run with arg 2, `serveWorker`) in its own domain behind a
typed channel, and `x | call $w` sends `x` and gets the handler's value
back — the handler runs there with `$in = x`, and one worker answers
many calls. The channel and a shared buffer are the remote stage's exact
shape: a small `WorkReq`/`WorkResp` carries lengths, the value is an
mshl data literal in the buffer. Only data crosses (the `remote` rule);
captures do not, so a block sees `$in` and nothing of the caller's
scope. The handler runs as a *function* (`fn { src }` called with `$in`)
so a `?` inside it returns the err's own value as the call's `err`,
never an "unhandled err" — a bad number to `spawn { (int $in)? * 2 }`
comes back as the call's err, a good one `ok`. A worker is a handle like
a socket: dropping it at the end of the statement, or `close $w`,
destroys its domain totally (crash-only), so a script's exit kills its
live workers and leaves no orphan; `status $w` is `alive` or `closed`,
and every teardown meets the leak bar.

A worker is also its caller's *filesystem agent*. Before the handler,
the caller derives a **fresh** view from its own — a new badge, read
write — and hands the cap over `attach_view`; the worker attaches its
own shared buffer to that badge and serves its handler's fs commands
through it. The fresh badge matters: a view holds one attached buffer,
so a *shared* badge would make the worker's buffer displace the
caller's and quietly break the caller's own reads (the shell lost
`open data/l.msh` to exactly this before the fix). This is the first
cap to cross the worker channel; passing an arbitrary open handle (a
socket handed to a worker) is the residual. The shell drill spawns a
worker that `stat`s a file through its view and checks the size comes
back.

Workers are not the interactive shell's alone: any mshl host that holds
a spawner may `spawn`, so a *script* offloads work too. `run mshrun`
grants the child a spawner (the shell delegating its own authority, as
init does), and the finding, staging and verifying of a program image
— the shared step `run` and a worker both need — moved to `progload`,
which the shell's `run` and mshrun's worker loader now both call over
their own stores. mshrun cannot read its own grants, so it *probes* for
a spawner (a spawn-gated `sysinfo` on the fixed slot) and offers
`spawn`/`call` only when the probe answers. Two sizings had to give:
`max_domains` went 16 → 32 (a script spawning up to four workers, itself
a child of the shell, is nested spawning 16 could not host, ~48K more
static kernel memory), and a spawner-holding `run` child gets 20M rather
than 8M — room for its workers plus the transient overlap while a
finished worker's memory is still being reclaimed by the reaper (the
QuotaExceeded the shell itself paid for at 24M). A boot-time script
*cannot* stage a worker: the program store is installed post-boot, after
units spawn — so scripts-with-workers are a post-boot capability, proven
by the shell drill running one through `run mshrun`.

**Concurrency, stage 3a: parallel workers (as built, 2026-09-07).**
`call` is a synchronous rendezvous — the kernel parks the caller until
the worker replies — so a script that only `call`s runs its workers one
at a time. Parallelism splits the call: `x | dispatch $w` writes the
input and sends `WorkReq.dispatch`, to which the worker replies `.ok`
*before* running the handler, so the caller does not block on the work
— it goes on to dispatch other workers while this one computes. The
result waits in the worker's buffer for `await $w`, which sends
`collect` and reads it back. Two workers dispatched before either is
awaited run at once, each in its own domain on its own core; `await`
joins them in turn. This needs no new kernel primitive — it is the
existing call/recv/reply, with the worker choosing to answer the
dispatch early and stash its result. One unclaimed result at a time:
`dispatch` on a busy worker, or `call` on a dispatched one, is refused;
`await` with nothing outstanding is an err, not a hang. `select` (the
first of many to finish, via `notify_bind`) and a concurrent `serve`
build on this.

Two limits grew to make room for the language's own weight. Every
program image is copied through a *stage* — an shm buffer — into the
child; msh, now carrying every command module (files, net, TLS, HTTP,
fabric, workers) and the whole mshl interpreter, crossed 1M. So the
stage went 256 → 384 pages (`loader.default_pages`), and the kernel's
`shm_max_pages` with it (256 → 384): the ceiling on any one shm object
existed precisely for the program stage, and the stage had outgrown it.
Each shm object's page table grew by the same factor; the cost is a few
kilobytes per live buffer.

**Concurrency, stage 3b: race — the first of many (as built, 2026-09-07).**
`await` joins one worker; `race $workers` returns whichever of a list
finishes first, so a script can collect results in completion order
rather than dispatch order. The mechanism is the approved cooperative
one: a single doorbell notification the caller holds and hands to each
worker (a notification cap over the worker channel, `attach_bell`, with
the worker's slot as its bit). A worker rings the doorbell with its bit
the moment a dispatch finishes; `race` waits on the doorbell
(`notify_wait`) until one of the workers it was given has rung, and
returns that worker for the caller to `await`. A `ready_mask` remembers
bits seen but not yet collected, so bells that arrive together are not
lost. `await` was routed through the same doorbell (not a bare blocking
collect) so that every completion's bell is consumed by exactly one of
the two — otherwise a bell from a finished-and-collected run could
linger in the notification and make a later `race` on a reused slot fire
early. No kernel primitive was added: `notify_wait` already returns
immediately when bits are latched and blocks otherwise, which is exactly
a doorbell. This is the "cooperative select" of the model, over workers;
the same doorbell, bound into a serving recv with `notify_bind`, is how
a concurrent `serve` over many sources will wait.

Two more name collisions were paid for here, both because the shell's
verbs and the worker verbs share one namespace: `start` was already the
service-start command (so async dispatch is `dispatch`), and `select`
was already the table's column projection (so the first-of-many is
`race`). The lesson is that a new worker verb must be checked against
every host command module, not just the workers'.

**Concurrency, stage 2: publish/lookup (as built, 2026-09-07, same-node
first).** A worker can be offered to the pool: `publish SERVICE $w`
hands the worker's channel (our client end) to the fabric under a
service id — a small number, like `rspawn`'s catalog, in the fixed
`ServiceId` space rather than a string, so the fabric wire is unchanged
— and `lookup NODE SERVICE` gets a channel back wrapped as a `service`
handle that `call` drives with its own buffer, speaking the same
`WorkReq` the worker already serves. A published worker is reached only
through `lookup` (a direct `call`/`dispatch` errs — its buffer is now
the looker-up's), one client at a time. The cross-node hop is the
existing machinery: the fabric's `forwardCall` already turns a call's
attached shm cap into a proxied session buffer with a twin on the
service's node (this is how `remote` ships a script and its input), so a
looked-up service's `call` proxies the same way — nothing new on the
wire. The fabric-login drill proves it end to end: node 1 publishes a
doubling worker as service 3 and stays alive, node 2 looks it up and
calls it with 21, and its request crosses the wire to node 1's worker
and 42 comes back — a script as a pool service, reached from another
node. (The publisher self-guards the boot-time race: the program store
installs post-boot, so it retries the spawn until img/ is ready, then
publishes and sleeps.) One command was mis-gated: a fabric-only script
with no spawner could not `lookup`, because mshrun turned the worker
commands on only for a spawner; now it turns them on for a spawner OR a
fabric, and each command self-guards (spawn needs the spawner, lookup
the fabric). Multiple clients work: the fabric-login drill opens two sessions to the
one published service and calls them alternately with different inputs,
and each answer is correct. It works even over the shared per-export
buffer because every call carries its own length and the worker reads
exactly that many bytes, and the diff shipped for a call patches that
range — so a session's data is always right where the worker looks, no
matter what a prior session left beyond it. The one case this does not
cover is *simultaneous* calls to the same service: two fabric jobs
writing that one export buffer at the same instant would race. Making
that safe means a buffer per caller session on the service's node
(rather than per export) — correct by construction, but a change whose
only failure mode is a race the deterministic drills cannot reproduce,
so it is deferred rather than made blind. The other standing limit: a
published worker dies with the script that spawned it, so a durable
service needs a host that outlives the request.

**Concurrency, stage 2: durable service units, `dial`, and names (as
built, 2026-09-07).** A published worker's life is its script's; a
durable service should not be. The answer is the one the system already
had at a smaller radius: a *unit*. A service is `conf/units/<name>.msh`,
and init starts it, keeps it up (crash-only restart on a budget), and
stops it only when told — its life is init's, not any caller's. mshrun
grew a service mode (arg 3): after setup it does not run its script once,
it serves `WorkReq` on its boot channel with the script pinned as the
handler, until init stops or restarts it — the worker serve loop given a
fixed handler instead of one over the wire.

`dial NAME` reaches it locally: init `connect_named` looks the unit up by
name, lazily starts it, and hands back the channel, wrapped as the same
callable `service` handle `lookup` produces (`x | call $s`). `dial NODE
NAME` reaches one on another node: the fabric carries a `remote_connect`
to the peer, whose fabsvc (holding its own init's front channel, given
`{ tag: init, self: true }`) asks *its* init to connect the unit and
exports the channel back — the remote-spawn path, but connecting a
supervised unit rather than spawning a raw image, so the service's life
is the hosting node's init. Starting a service on a peer takes the peer's
spawn authority, signed into its certificate. The fabric-login drill
dials the `doubler` unit on node 1 from node 2 and 7 comes back 14; no
keep-alive loop anywhere — the sleep-loop the publish drill needed was an
artifact of launching a service as a script-spawned worker rather than a
unit. (One bug: a fabric-only script with no spawner could not `lookup`
until mshrun turned the worker commands on for a spawner *or* a fabric,
each command self-guarding.)

The identity is a *name*, not a number, end to end. `dial`, `publish`
and `lookup` take a string (up to 16 bytes, two words, carried in the
request and every fabric frame that once held a service number); the
fabric's published registry is not a separate table but a flag and a
name on the exports table already there — a published service *is* an
export that carries a name — so there is no `fab_max_services`, and the
count of services a node can offer is bounded by the exports it already
has, not a second, smaller, arbitrary limit. `start NAME`, `stop NAME`
and `svc` moved off numbers too: init gained `stop_named` and a `list`
that fills a buffer with a `UnitRec` per unit it knows, so `svc` shows
the whole supervised set (filter with `where state == up`) rather than a
hardcoded pair. With nothing left using it, the `ServiceId` enum was
deleted. The native session manager rode the change (it publishes and
looks itself up as `"usersvc"`, proven still cross-node by the flogin
drill), as did the Phase-5 init demo (`connect_named`) and the
fabric-security drill's `"calc"`. This is what the fabric's own header
meant by "init at a larger radius": the same verbs, the node just an
address, the service just a name.

**Networking: a socket handed to another view (as built, 2026-09-07).**
A socket in netsvc is owned by a badge — the net-view client that opened
it — and `sockOf(badge, idx)` gates every operation on that ownership.
`handoff(sock)` moves ownership: netsvc reassigns the socket to a fresh
view badge, mints a channel cap to that view, and hands it back; the
socket keeps its number and its whole connection (the send/receive rings
are per-socket and global, so nothing is copied — only the owning badge
changes). Whoever holds the returned cap owns exactly that socket and
nothing else, and the caller's own view can no longer touch it — so the
cap *is* the authority, with no badge to guess. This is the mechanism
for a socket to cross to another domain: a server will hand an accepted
connection to a worker, which serves it while the server goes back to
accept. The net drill proves the primitive: the echo client connects,
hands the socket to a fresh view, watches its old view refused, and
echoes on the new view. The new owner re-`watch`es the socket for its
own doorbell (the handoff clears the old bell).

A worker can now be handed a socket. `x | call $w` already takes data;
when `x` is a socket handle instead, workcmds hands the socket off (the
socket's value carries its net view as the handle's context and the
number as its id), gives the worker the resulting view cap over a new
`attach_net`, and sends a `serve { idx }` — and the worker runs its
handler with `$in` a socket for that number on its own net view, so the
handler's `recv`/`send` work the connection. The caller's socket handle
is consumed (closed) since the socket has moved. Workers gained a net
view the way they already had a filesystem view; the net-drill script
(now holding a spawner) proves it: it accepts a loopback connection,
hands it to a `spawn`ed worker whose handler echoes on it, and reads its
own bytes back — "socket to worker ok".

And `dispatch` a socket rather than `call` it, and the serve is
concurrent: the worker's `serve` became async like `dispatch` — it acks
at once, runs its handler on the socket, and rings the doorbell when
done — so a server hands each accepted connection to its own worker with
`socket | dispatch $w` and goes back to accept, and `await`/`race` reaps
whoever finishes. `call` a socket is now just that plus an immediate
`await`. The net drill accepts two connections, dispatches each to its
own worker before awaiting either, and reads both echoes back —
"concurrent serve ok", worker per connection. What the deterministic
drill cannot show is that the two are served at the *same instant*: it
proves each connection gets its own worker and its own answer, not the
timing, since forcing genuine overlap is the same unreproducible thing
as the simultaneous-call race. The structure is the point — a slow
handler on one connection no longer blocks accepting the next.

**Concurrency: a built-in `serve` over a worker pool (as built,
2026-09-07).** The accept-and-dispatch pattern above became a command:
`serve $listener { handler } [count]` accepts connections and hands each
to a fresh worker running the handler block (with `$in` the socket), up
to `max_workers` serving at once, reaping finished workers to make room
for more, and draining the rest before it returns the number served.
The reaping is the same doorbell `race`/`await` use: when the pool is
full the accept loop waits on it for any worker to finish (its handler
returned, so its response is already sent), tears that worker down, and
spawns a fresh one for the next connection. It lives in `workcmds` (which
already imports `netcmds`), because it needs both a spawner and a net
view — the listener handle carries its view as the handle's context — and
it drives the raw handoff directly (`startServeRaw`), so a long accept
loop makes no per-connection interpreter handle. The deliberate design
choice is a worker *per connection* bounding concurrency, not a fixed
set of workers reused across connections: `handoff` mints a *fresh* net
view per socket, so a reused worker would re-`attach_net` a new view on
every connection and leak the previous one — whereas a per-connection
worker attaches exactly one view, torn down with its domain when it is
reaped. The old request-level HTTP server kept its own name, `http-serve`
(it belongs beside `http-read`/`http-write`, does its own parsing and
keep-alive, and handles TLS listeners a raw handoff cannot); the new
`serve` is plain-socket and worker-level, and a worker's handler may
itself speak HTTP. The net drill runs five connections through a pool of
four — proving the fill-then-reuse path, not just one worker each — and
reads all five echoes back: "pool serve ok".

### The gate (as built, 2026-09-03)

`zig build check` builds one kernel per drill and boots each under QEMU
(`tools/runner.zig`), scoring serial markers. Two things make it a
harder gate than "every test once, Debug": the kernel-heavy drills
(sched, domain, ipc, sandbox, fs, users) boot **a second time under a
ReleaseSafe kernel** — the `+rs` rows, separate logs and disks — because
the optimizer reorders and merges what a Debug build leaves in source
order, so a data race or a non-volatile system-register read shows up
there and nowhere else (the first optimized boot found one: see "Zig
conventions"); and the runner takes `--repeat N` (`-Dsoak=N`), running
each drill N times and stopping at the first failure with its log kept,
because the bugs that matter most here — a one-in-four teardown race, a
one-in-eighty recv hang — are only visible under repetition. `--only
a,b` (`-Donly=…`) runs a subset without rebuilding anything else. The
whole gate is about two minutes; `-Doptimize=ReleaseSafe` runs all 22
drills optimized (they pass; the IPC benchmark runs ~3x faster per core
under TCG that way, and its three-core scaling drops to ~1x — the
syscall is no longer the bottleneck the lock contention hides behind).

## Networking

**The card and the stack (2026-11-30):** `user/nic.zig` is everything the
service knows about a network card — open, MAC, send one Ethernet frame,
poll for the frames that arrived, acknowledge the interrupt — a tagged
union with one arm per kind of card (virtio-net, and the Raspberry Pi
5's GEM). The driver runs in the service's own domain, which holds the
device capability. `net.zig` below that line names no device.

**Temperature and the fan (2026-12-01):** one service, `thermal`, owns
the SoC's temperature sensor and the fan, and holds the policy between
them, because the fan exists for nothing else. It is given the sensor,
the PWM block, the bus driver (asked `ready`, never `master`: a PWM
block reads no memory) and one pin; the numbers are the board's
devicetree's, as constants. It answers `SensorReq` and nothing else, so a capability to it is the
right to read and nothing more.
The pin driver gained `function`: a pin's holder may hand it to one of
RP1's peripherals (functions 0..4), which is how the fan's line becomes
the PWM block's.

**RP1's clocks have an owner (2026-12-01):** the first boot of the
thermal service read the temperature and the fan's speed and drove
nothing: every PWM register took its value and the fan's line read low
sixteen times of sixteen, the fan flat out at 23 C. The bootloader
leaves the PWM block's clock stopped. `rp1clocks` holds RP1's clock
block and hands out single clocks as `rp1pins` hands out pins: init
asks `derive { clock }` for a unit's `{ tag: devclock, unit:
rp1-clocks, clock: 18 }` (the binding's number) and the holder may run
that clock at a rate or stop it; a dead holder's clock is stopped. Only
clocks in its table are handed out, each taken whole from the 50 MHz
crystal; it does not touch RP1's PLLs. Lesson: a register that reads
back what was written says nothing about whether the block is clocked;
read the pin.

**The firmware has one driver (2026-12-01):** `vcfw` holds the mailbox
to the Pi's firmware and a single page for messages (`dma_alloc`, its
physical address below 4 GB or the program does not serve; written out
and dropped from the cache around each exchange, as the firmware reads
behind the caches). It polls the mailbox, one tag per message. Its
protocol (`FwReq`) asks for the processor's clock and the core voltage
and answers in numbers; a firmware message never crosses a channel.
Why this program is trusted as the kernel is, and that it alone is:
ROADMAP's DMA-trust decision. Setting the clock is on a second
endpoint (badge 1) that the program exports to init at start; a unit
gets it only by `control: true` in its file, and the thermal service
is the one that does. It holds the policy: load from `sysinfo` under
an introspect grant, temperature from its own sensor.

**What a machine measures is one protocol (2026-12-02):** `SensorReq`
is a list of named readings, each a kind (volts, amps, watts, degrees,
rpm, percent) and an amount in millionths (`sample`, then `name` and
`read` by index into that sample; `source` names the driver). Whatever
driver holds the measuring hardware answers it on its own channel,
beside its own protocol if it has one: the request tags sit in a range
of their own (`0x5057_0000`). A consumer's unit file gives it each
driver as `{ tag: sensors, unit: <driver>, index: N }` and its code
names no hardware; `sensors [KIND]` in the shell is the first, a table
of name, kind, value, unit and from. On the Pi two drivers answer: the
thermal service (the SoC's temperature, the fan's speed and duty) and
`vcfw` (the power chip's rails, each rail's watts and their total, and
the chip's own temperature, all through the firmware as text). It
began the day before as a power-only protocol beside a thermal one
that answered exactly one temperature and one fan; a laptop does not
fit that, and the two became one before anything else was written
against either. A battery driver or a processor's energy counters
would answer the same.

**The network service answers before it has a lease (2026-12-02):**
it used to wait, before its first `recv`, for every DHCP interface to
bind and every gateway to answer for its address (ten seconds at
most), so that no client's first packet was the one to find no
address. That also meant nothing was answered: init, asking for a view
to give the next unit, sat for the whole wait, and on a board whose
lease is slow every later unit started ten seconds late. Now the
service serves at once and keeps a "settling" state with the same
conditions and deadline. A view, a buffer, an interface's status or
bell are answered immediately; `tcp_listen`, `tcp_connect`,
`udp_bind`, `udp_send`, `resolve` and `ping` are held (deferred
replies, six at most of the channel's eight) and answered in order
when settling ends. Clients keep the guarantee and change nothing.
Paid for: with a caller held, a reply with no token goes to whichever
caller was received first, not the one just received; every reply is
now by token. And a gate run interrupted from outside leaves QEMU and
its helpers holding the drills' ports: the next run's rows fail with
empty logs.

**The link to RP1 rests when idle (2026-12-02):** `pciebrcm` advertises
and enables the L1 link state at the root port and then at RP1, as
Linux does on this board by default. It found this by measurement
first: the board's rails read about 0.5 W over Raspberry Pi OS's, and
the cable, the NVMe HAT and RP1's clocks were each ruled out on the
board before the source was read for what else differs. Lesson: a
bootloader hands over a machine set up to boot, not to idle; what an
operating system does once after boot (resting links, stopping unused
clocks, suspending transceivers) is invisible in a driver that only
makes the device work.

**One file per driver, one per protocol (2026-12-01):** each kind of
card is a file under `user/nic/` (`virtio.zig`, `gem.zig`); `nic.zig`
keeps the union and what the arms share. The stack, which had grown to
3,100 lines in `net.zig`, is under `user/net/` along the sections it
already had — `serve` (views and the request loop), `conf`, `iface`,
`dhcp`, `arp`, `ndp`, `ip`, `udp`, `tcp`, `resolver`, `addr`, `util`,
and `clients` (the drill's other roles) — and `net.zig` is the entry
point. A function another file calls is `pub` and named for its file
(`dhcp.start`, `tcp.output`); the rest stay private. The split was
made by a script over the section markers and changed no behaviour;
the state is still module-level variables, now each in the file that
owns it, and the files still reach into each other's (`iface.ifaces`
from most of them) — narrowing that is not done.

**A card on a board (2026-12-01):** the Pi's Ethernet needs three things
virtio-net does not, each a capability in the unit file rather than
something the driver reaches for: the driver of the bus it sits behind
(`bus`, asked `ready` and then `master`), one pin (`pin`, the PHY's
reset — a channel to `rp1pins` badged for pin 32, not the pin block),
and DMA pages the kernel grants RP1 through its IOMMU because this
domain holds an RP1 device. Lesson: a device that is not cache-coherent
cannot share a cache line with the CPU for words both write; four GEM
descriptors do. The driver is written so that nothing depends on such a
word: transmit never reads "used" back and never wraps; receive gives
descriptors back only a whole cache line at a time, when the
controller cannot be in it (it first scanned the whole ring and
accepted a lost frame, which the interrupt turned into half of them;
see "RP1's interrupts"). QEMU models no cache and catches none of this.

**A lease after the link comes up (2026-12-03):** on the Pi a lease
always arrived 7.2 s after the link. Measured rather than guessed
(the controller's own counters and the destination of every received
frame, logged once a second after link-up, since removed): every
question left the controller, nothing was received damaged or
dropped, and until the lease the only frames arriving were to the
bridge group address. The switch was running its spanning-tree
exchange on the new port and forwarding nothing else, for between 4
and 5 seconds. The client had asked at 0, 1, 3 and 7 s, doubling from
the start, so its longest gap sat where the port opened. It now asks
once a second for the first eight questions and doubles after that;
the lease came 5.2 s after the link. What is left of those seconds is
the switch's. A question that goes unanswered is logged, the first is
not. Lesson: a link that is up is not yet a network; and a driver's
log line must fit its buffer (the first diagnostic image dropped its
"received" line whole, being 130 characters into 120).

**As built (Phase 10):** the net service is one userspace process holding
the virtio-net driver and a deliberately tiny dual-stack TCP/IP: ARP (v4)
and NDP/ICMPv6 (v6) resolve the slirp gateways at startup; TCP was
stop-and-wait (one unacked segment per socket) until the mshl v3 network
step below made it windowed; receive was in-order until the 2026-10-08
performance round (below) kept out-of-order segments; there is no
congestion control — enough for the fabric protocol and a script's, not
an RFC museum.

**Performance round (2026-10-08): two seconds that were not the
network's.** Measured first, with the drills as the workload. acid3's
180 KB document body took 4.7 s on a loopback that moves megabytes in
milliseconds: one segment dropped for want of room, and every segment
behind it in the window — 23 of them — thrown away as out-of-order, so
the peer's whole window was sent twice after its retransmit timer. The
receive side now keeps out-of-order segments where they belong in the
64 KB buffer (up to eight ranges per socket, touching ranges merged,
absorbed into the in-order run the moment the gap fills; a range that
would not fit is dropped and counted); the body takes 4 ms. The first
version placed a kept segment at its distance from the *window's* start
rather than past the unread in-order run at the buffer's front — fine
while the reader keeps up (rx_len 0, the acid3 case), and under a slow
reader an overwrite of bytes not yet read: the full gate's webfab drill
had the fabric's stream corrupted and both nodes' network units down.
Keep the one bar: a buffering change runs the whole gate, not the drill
that motivated it. Then every
first page load, in every web drill, waited 2.5 s between connecting and
the first header byte, with no retransmit anywhere — and the client's
wake path looked guilty. Timestamps at both ends settled it in one run:
the fixture server accepted the connection 2.5 s after it arrived, but
had waited only 2 ms in `accept` — it had been sitting in the *previous*
connection's 3 s keep-alive idle wait, one connection at a time, and
the previous connection was the drill script's own parked `fetch`. The
server is now an event loop: a new `tcp_poll` request answers readiness
(readable, peer closed, acceptable) without consuming anything, the
listener and every open connection hang on the one bell, and `http-serve`
serves whichever connection has a request in turn while kept ones wait
out their idle time without holding the listener (a pipelined pair
arrives in one segment, so a connection whose leftover holds a request
counts as readable; a TLS session's already-read record bytes count
too). The web drill's first page went from 2663 ms to 158 ms. Two
lessons, both already on the wall: measure before theorizing (the 2.5 s
was neither the network nor the client), and instrument *both* ends of a
stall — a server-side timestamp pair cost ten lines and ended an hour of
wrong theories about doorbells. Each socket now carries counters
(segments, bytes, no-room drops, out-of-order drops, retransmits) and
logs a one-line story at close when any of them is nonzero.

**The same round, under the page: the tick and the zeroing.** With the
network out of the way the browser's navigation still cost 390 ms
between one page's load and the next page's first line, and the log had
nothing in the gap. The broker destroys the old page domain, waits for
its death polling every 10 ms, then spawns the new one. Measured: the
wait took 200 ms for two polls — because the kernel tick was 100 ms and
every sleep rounds up to a tick, so a 10 ms poll slept 100; and the spawn
took 230 ms, of which 190 was zeroing the page domain's 117 MB image
(114 MB of it arenas in .bss) at 650 MB/s — a byte at a time, because the
kernel is built without NEON and compiler-rt's memset is a byte loop
there (memcpy is not: the same image's 3 MB copy ran at 5 GB/s). The
tick is 10 ms now (`timer.ticks_per_second`, with the CPU-budget period
and the timer-arm cap expressed in it, and every raw `sleep(n)` in
userspace rewritten in milliseconds, since each one meant 100 ms × n);
and pages are zeroed with `dc zva` behind the HAL (`arch.cpu.zeroPages`,
optional: a port without it gets the plain store), 2.5 GB/s under the
hypervisor; the kernel's other whole-frame zeroings — a shared-memory
object at creation, a DMA window, the boot archive's frames, a guest's
RAM — go through the same `pmem.zeroPages` rather than their own
`@memset`. The gap is 166 ms; the whole gate got faster with the tick
(ipc 5.4 s → 1.6 s, net 9 s → 3.6 s), the CPU-budget drill's "three and
a half periods" had to be written in period ticks rather than as 35.
What was left of the gap was the spawn mapping 117 MB it will mostly
never touch.

**The .bss is populated as it is touched (2026-10-08).** On a port whose
HAL says `arch.mmu.demand_zero` (aarch64; x86_64 says no until its
page-fault path is wired), spawn maps only what the blob fills — text
and data, 3 MB for the page domain — and charges the rest of the image
to the domain's memory account whole, so admission is exactly what it
was: a budget that cannot host the image refuses the spawn. The pages
past `load_size` are mapped on first touch with a zero frame: from EL0,
the translation fault lands in `domain.faultIn` before anything calls
it a fault (the access is retried); from the kernel, the user-range
checks that precede every copy (`userRangeOk` / `userRangeWritable`)
populate the lazy pages in the range first, because a kernel store into
an unmapped page would be an EL1 abort a caller could provoke. Two
threads taking the same fault serialize on a per-domain lock and the
second finds the page present. The IOMMU shares a domain's tables and a
DMA into an unmapped page is a refused transaction, not a fault to fill,
so a domain is populated whole the moment a device cap reaches it. At
teardown the frames mapped are freed and credited one by one as before
and the pages never touched are credited by count, so the leak bar
(every account back to zero) holds unchanged. The page domain's spawn is
~5 ms; the browser's navigation gap is 44 ms (393 at the start of the
round), and a page that touches 20 MB of its 117 holds 20.

**An idle core steals (2026-10-08).** The CPU-budget drill then failed
under the parallel gate with its greedy domain at 957‰ of a core where it
had 1940 the run before: placement is round-robin at wake and a running
thread never moves, so two spinners placed on one core shared it while
the neighbour sat idle. `scheduleLocked`, finding nothing of its own and
about to idle, now takes a ready thread off another core's queue
(`stealLocked`) — one without affinity, placeable here, within budget;
the victim's and the thread's locks are tried, never waited for, since
wake holds a thread and then takes a queue and two idle cores may eye
each other. The dump counts steals. The drill reads 1938‰ under load.

**Where a woken thread goes (2026-12-09).** It went to the next core
in rotation, whatever was there, so that threads would migrate and
the SMP paths be exercised. Two things followed. A call to a service
and the reply to it each crossed to another core three times in four,
that core woken by an interrupt to run a thread whose partner had
been on this one. And the rotation is one counter for the machine, so
whether a program's calls crossed or stayed was settled by how its
wakes fell against everyone else's, and stayed settled: the browser's
drill, a few hundred calls to the font service a frame, took 8
seconds or 35, the same way for the whole run, and so did every
drill that draws. It was found as a drill that failed one run in
four, was first taken for a fault in msh (a bisect named a commit
that had nothing to do with it), then for emulation.

Now `enqueueOn` chooses. A thread woken by one that is handing over
to it (`wakeHere`: a caller about to block for the reply, a server
answering the caller that waits) goes on this core, behind the waker:
it runs when the waker blocks, or at the waker's return from the
system call, and no other core is woken. Any other wake goes to the
core the thread last ran on if that is idle, else to any idle core,
else to its last core, and only then round the rotation. Idle is a
guess, read without the core's lock. Handing over keeps a caller and
its service on one core, which is right while they take turns and
wrong once one of them has work of its own, so the tick parts them:
a core with a thread waiting behind one that is running asks an idle
core to come and take it (an idle core that is kicked now looks for
work, which it did only on its way to becoming idle). That bounds the
wait at a tick, 10 ms.

Measured under load: `browser` 8 s in nine runs of nine (was 8 or
34 to 39). The two drills with two machines in them, `webfab` and
`webexit`, still take anything from 4 s to 15, which this did not
change and whose cause has not been looked for. The aarch64 drills
together take 430 to 440 s where they took 460. Under KVM nothing changed,
which is the caveat: the cost was an interrupt to a sleeping core,
which emulation makes very slow and hardware does not, so on a real
machine this is a smaller gain, of cache warmth and wake latency, and
not measured. What is given up: threads migrate less, so the SMP
paths are exercised by steals and the tick and no longer by every
wake.

**What a stopped core was doing (2026-12-09).** A core that stalls
has interrupts masked and cannot be asked, and the watchdog's report
named the thread it ran and nothing else. Now a spinlock's word is
one more than the core that holds it, and each core keeps two notes
(`lock.waiting`, `lock.taken`): the lock it is waiting for and the
lock it took last, each with the address it asked from. The report
prints them (`lock: core 0 WAITS for … held by core 1; …`), which is
the chain of who waits for whom, and `pmem.scan` adds how far a
search for frames in a row had got. The notes are kept only once
every core is up (`lock.watched`): before that a core may not know
which it is. The first stall it met read as three cores in a row
behind one search, described in ROADMAP; the two locks in it are held
for less now (`createShmBy` takes its frames with the lock let go,
`allocContiguous` begins where memory does). Lessons: (1) "a core
stalled" with a thread's name sent the reading to that thread's
service for two months; the lock chain took one failure to read.
(2) The runner already saved every core's PC at a failure
(`<name>-vcpus.txt`); it said the holder was still in its loop,
which is what told a crawl from a deadlock. (3) Under emulation,
time with interrupts masked is not like other time, so a section
that is merely long on hardware is a stopped machine in a drill.

**A reserved core is the owner's when the spawn answers
(2026-12-09).** The x86_64 `cpu` drill failed about one run in ten
with one sample of 350 wrong, and had been put down to load. Made to
say which sample and what was running, it said the first, and
'greedy' on core 3: a thread that was on the core before it was
reserved. A reservation only marked the core. Whoever was there left
at its next switch, and with nothing queued behind it there was no
next switch: it left when one of the owner's threads arrived. So
`reserveCores` tells each core to reschedule at once, a running
thread that may not be on its core leaves even when nothing is
waiting (`mayStay`), and `domain.spawn` waits until the cores run
the owner or nothing. Forty-four runs of forty-four. Lesson: a drill
that fails with a count should fail with the first instance; this
one had been called a flake for two months on a number.

**What the faster machine shook loose: the VM torn down under its vCPUs
(2026-10-08).** The guest drill then failed: the guest powered off
cleanly, its vCPU 0 thread called exit(0), and the other vCPU threads
— scheduled sooner now — re-entered the guest after the teardown had
freed its RAM, took stage-2 faults, logged "guest faulted" and exited
134, which became the domain's exit code. The review pass had named the
race: `vm.destroy` waited only for `running == 0`, which is also zero
between two guest entries of a thread still inside `vm_run`. Now a VM
is pinned for the whole `run` call (a `runners` count), `destroy` sets
`destroying` first, wakes any vCPU idle in its wfi wait, and waits for
the runners to leave; `run` refuses to enter the guest again and answers
`.none`, which the VMM reads as "the VM is gone" and ends the thread
quietly — as it does any exit after it has seen the power-off. The pin
rides on the thread too (`Thread.pin`): a vCPU thread killed while
blocked in that wait is freed in place, its kernel stack never unwound,
and the scheduler releases the pin as it releases a cap in transit —
without that the nodevm drill's teardown spun forever. And a domain's
exit code is the first exit's or fault's (`claimExit`): a straggler's
later exit does not rewrite the story.

**The engine only when there is something to run (2026-10-09).** The
page host now stamps its own setup (`script: setup N ms: interfaces,
window natives, storage proxies, prelude, rest`, by a wall clock the
embedder hands it) and the numbers said where the fixture's front page
spent 162 of its 633 ms with no script on it: the VM, 91 interfaces
with their 340 natives, the storage proxies, a 47 KB prelude — 4 ms on
the host's own core, 30-40× that under TCG, which is what the gate and
`run-gui` both run. A document with no `script` element, no handler
attribute, no `javascript:` URL and no frame (`needsScripts`) now never
brings the engine up; the twenty places that already asked
`scripts_up` cover a page without one. The fixture's front page now
loads in 42 ms with 2 in "scripts" (633 and 162 before, on the same
drill), and the gate is 187 s (202). A page with scripts pays as
before — Acid3's setup line under TCG reads 107 ms: interfaces 29,
window natives 3, storage proxies 24, prelude 49 — all of it real work
at TCG's ratio (a probe compile of `var x = 1` is 4 µs on the host,
so there is no fixed cost to shave): the levers left are doing less of
it per page (a snapshot of the set-up realm) or running the machine
faster.

**The tick's other tenant.** The compositor converted a window's tick
request to kernel ticks with its own `/ 100` — missed by the 10 ms
commit's sweep of raw sleeps — so every ticking window woke ten times
as often as it asked (a 40 ms page tick at 10 ms, the bar's second at
100 ms). It uses `msToTicks` now. Two of thirteen browser runs that
day went silent after a click — no line after a triple-click, no re-
render after a load, and no hang dump even after minutes, which is the
signature of core 0's tick dying, since core 0 keeps time and the hang
deadline is a sleeping thread. Two instruments came out of it before
the cause: every core now watches the others' tick counts from its own
tick and, on three seconds of silence, names the core and its thread
and prints the dumps itself (`timer.watchCores`); and a GUI drill's
failure now comes with every vCPU's registers over QMP
(`info registers -a`, `zig-out/check/<drill>-vcpus.txt`), the one view
into a guest that went quiet — a spin with interrupts masked is a PC
that never moves.

**The machine itself, ten times faster (2026-10-09).** The setup
numbers' 25× host-to-device ratio was TCG's, and TCG is what the gate
and `run-gui` both ran — the only HVF boot was `run-hvf`, with no disk,
and an old note said the filesystem service went silent under it. The
runner takes `--hvf` now (`zig build -Dhvf check`, `run-gui -Dhvf`):
`-cpu host`, and QEMU's emulated GIC with an ITS
(`kernel-irqchip=off,its=on`), because the hardware vGIC has no ITS and
puts every device on four shared INTx lines — which found the real
"silent" bug: the GPU and input services never acknowledged their
interrupt line, having only ever run with MSI-X, where an LPI needs no
ack; under a level line the kernel masks it until the driver's
`irq_ack`, so the first interrupt was the last (they ack now, like the
block and network drivers). The kernel binds one notification per
line, so with the hardware vGIC a profile with more than four devices
still loses one to `Busy`; shared lines are a residual (ROADMAP). Under
HVF 78 of 83 drills pass and five are skipped by name — four need EL2,
and `pan`, where HVF reports PAN and then lets the access through. The
graphical seat drill runs in 0.6 s (4.4 under TCG), fs 1.0 (3.0), the
browser 6.4 (18.0), the page drill 10.9 (26.8). TCG stays the gate:
deterministic, and the one with a hypervisor.

**A frame the window never sees half-painted (2026-10-09).** Clicking
Google's search box flashed white. The page painted straight into the
one pixel buffer it shares with the window — first stroke the white
fill, then the boxes — and the window blits that buffer whenever it
re-renders, which a click makes it do; a re-render during the 50–400 ms
repaint showed the fill. The host now gives a page two buffers of the
viewport (`attach_back`, the same size as `attach_pixels`): a paint
goes into the one the window is not showing, and the `commit` names
the one to show (its `x`); a scroll takes the rows it keeps from the
shown buffer into the other and paints the band. No copy, no flag the
window has to poll, and the second buffer costs the shared-memory
account one more viewport for the visible page only — a hidden tab has
no buffer at all. A static back buffer in the page was tried first: at
9 MB of .bss it did not fit the page's budget, which is charged for the
whole lazily populated .bss at spawn.

**A page's stack, and what sat on it (2026-10-09).** Submitting the
search crashed the page: a data abort 496 bytes under its 512 KB
stack. The fault dump named one PC (`Lexer.next`); the new user frame
chain (`userBacktrace`, HACKING) named the whole recursion — 361
frames of `parsePrimary → parseLeftHandSide → parseArguments →
parseAssignment → parseBinary → parseUnary → …`, Google's script
nesting calls sixty deep at ~3.3 KB a level — and, outermost,
`umain` holding a 235 KB frame and `present` 74 KB. The 235 KB was
`page_fonts = FaceFonts.init(…)`: a 230 KB struct returned by value
travels through a temporary on the caller's stack, and `umain` never
returns, so the temporary lived as long as the page (`initIn` now
builds it in place). The 74 KB was WOFF's inflate window, inlined from
`loadFontFaces` into `present` and so on the stack under every
script's parse (`noinline`). The parser then got 190 KB of 512; it
gets a megabyte less 2 KB now (`stack_pages` 256, the budget 118 MB),
and refuses nesting past `max_depth` (160 levels, a SyntaxError
"too much nesting") rather than overflowing: ~530 KB at the measured
cost, with the lexer's 3 KB frame and a runtime stub compile's callers
left over. Then the results page: Google's scripts navigate twice
(`sei=`, then `sg_ss=`), the second answered by a redirect to a
2026-byte opaque path that answers 404 — its bot wall, and ours to show
honestly. Showing it found two more things: the app's page-event
record held 512 bytes of URL, so the leaf saw a URL the page did not
show and reloaded the cut one every 800 ms (2048 now, the system's
URL size); and the host's 20 KB per-request scratch had no room for a
redirect's URL work after a 16 KB head (`url_work`, 8 KB more). Every
refusal on the way is named now: a redirect that does not parse,
resolve or fit, a request that does not fit, the server's status with
the URL, and each navigation's source (a script, a form, a link).
The 2048-byte records and the host's 8 KB of URL work grew `mshrun` by
64 KB, and the gate's guest node refused every worker spawn: the
worker's 8 MB budget had held mshrun's 8252 KB image with 4 KB to
spare — and so had init's 8 MB default for a unit without a budget key,
which refused four more drills' scripts. The worker is 8.5 MB now and
the default 9, with the sum beside each (HACKING, "budgeted to the
edge").

**A field in the page, edited by the chrome's rules (2026-10-09).**
Next on Google's box: no caret, and none of the desktop's text rules —
a click did not place anything, Ctrl-W did nothing. The page's fields
appended bytes and took Backspace, nothing more (stage 7 said so), and
the Web app forwarded only printable keys to the page, never the
control codes. The page now edits a field with the toolkit's editor —
`ui.text.EditorOf(2048)`, the chrome's `Editor` made generic over its
capacity (64 bytes holds a URL, not a query), with a `multiline` mode
for a textarea whose paste keeps its line breaks — and the chrome's key
table, moved from `user/widgets.zig` to `user/textkeys.zig` so both
share the one mapping of seat keys and Emacs codes to commands. The
editor is seeded from the DOM when focus lands (a Tab selects all, as
browsers do; a click puts the caret at the code-point boundary nearest
the pointer, a second click in 450 ms takes the word, a third the
line, a drag extends) and written back after every edit, when the
page's scripts hear `input`; a script that changes the value behind it
reseeds the editor at the next key. The painter draws what the page
tells it (`paint.Caret`: the selection's run, the caret's offset, the
pixels the text is scrolled left by so the caret stays in the box,
whether the bar shows): a bar of the text's colour, one pixel at 16 px
and wider with the font. It blinks every 530 ms on the host's clock —
the page asks for a `wake` like a script's timer — and the blink
repaints only the field's box, in place, into the frame the window
shows: no white fill precedes it, so the one-buffer flash cannot
return, and the alternative was a copy of the whole frame every half
second. The clipboard stays the window's: Copy and Cut in a field send
the selection up as a `selection` event marked for the clipboard
(never a password's), and Paste travels down as a `paste` command
with the text (a slot in the host's command queue, like a find's). The
page drill types, kills, yanks, clicks, double-clicks, pastes and
copies in the fixture's form, and watches the caret's black pixels
go, and come back, through the ticks.

The ABI is IPv6-native: addresses are always 128 bits (two words), IPv4
rides v4-mapped, and there is no v4-only path to fossilize. Local
destinations (own addresses, ::1, 127/8) short-circuit through the stack,
so same-node processes speak real TCP without touching the wire. Network
access is a badged view (same idiom as filesystems): filtered views carry a
one-destination outbound allowlist and may not listen, ping, or derive —
allowlist-shaped network access as the sandbox default. Blocking ops are
polled (would_block); rings are the future wakeup path. Lessons paid for:
on loopback, emit-is-synchronous means all TCP bookkeeping must precede
emission; virtio config space must be read at aligned offsets; and severing
an IRQ binding must also mask the line or a level-triggered device storms
into the void.

## GUI text editing and keyboard ownership

Plain Tab belongs to the focused window: the GUI runtime traverses widgets,
Shift-Tab traverses backwards, and the terminal forwards Tab to msh for
completion. Alt-Tab is reserved by the compositor, including when only one
window exists; trusted focus still cannot be cycled away. No protocol change:
`shared/keyboard.zig` names the private seat bytes, tracks both sides of
Shift/Control/Option/Command independently, handles releases and device repeat,
and maps shifted US punctuation. Navigation uses private bytes outside ASCII
so Ctrl-S, Ctrl-T and Ctrl-Q cannot collide with arrow keys. The terminal
translates arrows, Home, End and Delete to VT sequences one byte per console
read, and drops unsupported GUI actions instead of inserting them as UTF-8.

Fields use `lib/ui/text.zig` (then `shared/textedit.zig`): bounded insertion at a caret, replacement of
selected text, arrows/Home/End, Shift selection, Option-arrow word movement,
Command-arrow endpoints and Command-A select all. Ctrl-A/E/B/F/H/D provide
Emacs-style movement/deletion; Ctrl-K/U/W kill to end/start/previous word and
Ctrl-Y yanks the last kill within that field. Clicking positions the caret;
dragging extends a selection. The runtime draws selection highlighting and
scrolls the visible text horizontally to keep the caret inside the field.
UTF-8 seeds truncate and edit on code-point boundaries; the keyboard remains
US ASCII and word motion currently uses spaces, not Unicode word rules.
Password fields remain masked, and their kill buffer stays local to the field.
Clipboard and undo/redo landed on 2026-09-12. `clipboard.zig` registers a
client lazily through the explicitly granted `clip` capability, with a private
one-page transfer buffer; Settings, Files, and Demo share their session's
clipboard service with Terminal. Command-C/X/V (and Ctrl-C/X/V in fields)
copy/cut/paste; cut deletes only after a successful copy. Secret fields refuse
copy/cut, including their Control aliases, but permit paste. Command-Z and
Command-Shift-Z undo/redo; Ctrl-Z also undoes, while Ctrl-Y remains local yank.
A field keeps 32 bounded snapshots in each direction, restoring text and
selection (the document editor's history is its own: see "medit's editing
core"). Contiguous typing is grouped until navigation/focus changes; paste
is one transaction. A new edit clears redo. Paste validates UTF-8, flattens
newlines/tabs for single-line fields, and truncates at code-point boundaries.
Clipboard service client mappings are reclaimed on badge death, and its badge
counter no longer stops after 250 lifetime registrations. Its 64 concurrent
client records and the field's existing 64-byte text capacity remain limits.
Double-click word selection, IME input and grapheme-cluster movement remain
future work.

Lesson: routing Tab according to the number of surfaces made completion and
form navigation change when another window opened. Ownership must be stable.
The two-window focus drill asserts plain Tab delivery as well as Alt-Tab
switching; the login drill edits a username through modifier chords, and the
terminal drill uses arrow/Delete editing followed by Tab completion to exit.
Host tests cover UTF-8 deletion, selection replacement at capacity, kill/yank
and literal clipboard bytes overlapping private key codes. The terminal drill
paces navigation actions: injecting the next chord before the device queue
replenishes can drop a key, even though QMP acknowledged the injection.

## The kernel's object tables

Domains, threads, channels, notifications, shared-memory objects and
timers each live in one flat table (`kernel/tables.zig`). A table is
never grown and never moved: an object's address is its identity and
a free slot is found by a scan, under that table's lock. What changed
on 2026-12-07 is where the sizes come from. They were constants
chosen for the drills, and the first real board filled the domain
table before anyone had signed in. Now each table has a static floor
(the old constant), and at boot, once memory is known and before
anything has taken a slot, a machine is given one floor for every
2 GB it has, up to sixteen, from the frame allocator. A machine too
small for more, or one where the frames are not to be had, runs on
the floors.

Two things had been sized by a table and could not follow it up. The
tick took every due sleeper, and every evicted thread, into an array
on its stack as long as the thread table; it now takes a hand's worth
(128) at a time. And the reaper told a domain's watcher of a death by
setting the bit of the dead domain's slot in a 64-bit word, which held
the table to 64; no watcher read the bit (init and root look at their
units when woken), so it now says only that one is gone.

The ceiling that remains is the address-space tag: slot plus one, in
eight bits on aarch64 as the kernel programs it, so 248 domains.

Lesson: a limit that exists for the test harness's convenience is
found by the first machine that is not the harness, and found late,
by whatever happened to start last. The per-domain budgets are the
limits that mean something; these tables are a backstop and should
never be what a person runs into.

## Graphics: the display server

**Configurable outputs (2026-09-12).** Settings → Displays enumerates modes
from `GpuReq.output_mode`, previews one for 15 seconds, and persists only a
confirmed mode in the user's `conf/display.msh`. The dock reads that confirmed
preference on session startup. The deadline lives in gpusvc, not the dialog:
its timer remains armed even if Settings dies or no clients request ticks.
Preview, confirmation and explicit rollback require the separate
`display_control` endpoint; ordinary display holders can query modes and draw
surfaces, but cannot change the output. Trusted login focus also refuses
output changes. gpusvc mints the endpoint and returns it only in the boot
`go` acknowledgement; init retains that export and a unit's `control: true`
grant selects it. The GUI session manager delegates it to session init,
which gives it to Settings and the dock. Dead/restarted services release
init's exported endpoint. Adding the grant exposed init's silent eight-entry
truncation: it now allows sixteen and rejects an overflowing unit explicitly.

The virtio backend consumes scanout 0's preferred geometry from
`GET_DISPLAY_INFO` and exposes seven tested virtual-mode candidates from
1024×768 to 1920×1200, plus a usable host-preferred geometry if different.
This is a backend catalog, not a Settings-owned resolution menu. A physical
GPU driver will need EDID/timing enumeration and hardware validation behind
this interface; EDID parsing, refresh-rate selection, hotplug and multiple
outputs are not implemented yet. The current maximum is a Moss backing and
mapping budget, not a QEMU monitor limit. The regression QEMU arguments
advertise 1280×1024 to keep the pixel drills stable.

**The monitor's own word (2026-09-16).** The desktop booted at whatever
size the host window happened to be and remembered one resolution per
user, whichever monitor was attached; the user wanted the highest
resolution on boot and a preference that survives a change of monitor.
Both are what EDID is for. gpusvc negotiates `VIRTIO_GPU_F_EDID` and
reads the base block (`lib/edid.zig`, pure and host-tested): the maker's
three letters, product code and serial become the monitor's identity
(`RHT-1234-00000000` is QEMU's), the name descriptor its label, and the
first detailed timing its native mode — for a fixed-pixel panel, the
highest it shows. The native mode is the boot mode (the host geometry
stays the fallback for a seat without EDID, known as `seat-WxH`), and
`GpuReq.output_monitor` publishes the identity, which `display-info`
carries to scripts. The preference lives in the user's home as
`conf/display-<monitor>.msh`: Settings saves under the monitor it is
looking at, the dock restores the file for the monitor it finds and
falls back to the old `conf/display.msh` once. QEMU synthesizes an
EDID whose native mode is the window's configured size, so the virtual
seat and real hardware take one path — and `run-gui` now asks for a
1920×1200 window, which is why the desktop comes up at the Mac's
highest mode without a visit to Settings. A real GPU driver will
validate its timings behind the same boundary; that, refresh rates,
hotplug and multiple outputs remain. *Found on the way:* a longer
Displays label wrapped and shifted the resolution list under the
drill's clicks; the monitor got its own line.

Width, height and stride are runtime state. The driver reserves bounded DMA
backing for its maximum mode, alternates host resource IDs, attaches and
selects the new resource before releasing the old one, and retains the old
scanout if resource creation/attachment/selection is refused. Surface shared
memory permits the same maximum area; compositor budgets cover that backing
and client mappings. On a successful switch, existing surfaces are clamped,
stale pointer gestures are discarded, and each receives a retained kind-7
output event. Shared frames recreate their buffers with bounded geometry;
terminal content reflows, and desktop bars independently resize without
stealing focus. Hidden windows remain hidden and saved zoom geometry is
clamped before a later restore.

Validation includes mode bounds on the host, refusal of mode changes over an
ordinary display cap in the GPU drill, and the composed desktop's real
Settings flow: larger/smaller modes with a terminal still running, a Settings
process stopped during preview, timed rollback, and reading the confirmed
preference before reopening Settings. QMP screenshots cover both 1920×1080
and 1024×768 and the return to the default geometry.

**A second way out: a frame buffer the firmware shows (2026-12-07,
the Raspberry Pi 5; drawn on no machine yet).** The display server
keeps its backing and everything above it; only the last step differs.
Where virtio-gpu is told "transfer this rectangle, flush it", here the
rectangle is copied from the backing into the buffer, 32 bits as they
are or packed to 5-6-5. Which way is chosen by what the unit file gave
(a `gpu` device, or a `framebuffer` device and the firmware's driver),
never by trying one and falling to the other.

The buffer is a device kind of its own, `framebuffer`: memory rather
than registers, no interrupt, one holder. On the Pi 5 the firmware's
picture is fixed before the kernel starts (ROADMAP has what was read
about it), so there is one mode and the output protocol's mode list
has one entry. The firmware's driver (`vcfw`) answers `FwReq.screen`
with the size, the bytes in a row, the address and the length, as
numbers; the bytes in a row are believed over the depth the firmware
claims. The display server holds that address and length against the
device it was given and draws only when they agree: the device was
registered from a fact of the board, not from the firmware's answer
(ROADMAP, decided 2026-12-07, and why).

**Stage 1: virtio-gpu and a scanout (as built, 2026-09-07).** The M3's
aarch64 QEMU virt boot brings no framebuffer — only x86's Limine boot
does, which `kernel/fbcon.zig` rides — so on the development machine
virtio-gpu is the only way to a pixel at all, and it is a userspace
driver like every other device (`user/gpusvc.zig`, virtio device type
16, `1af4:1050`, brought up through the same transport as blk/net/cons:
device cap over the boot channel, IRQ-as-notification, DMA grant). The
deliberate shape — decided before any code, because a GUI is the goal
and the invariants would be expensive to retrofit — is that **the
console does not own the framebuffer; a display server does, reached
over a channel.** That single choice pays for three things at once:
supervision (a GPU fault kills and restarts one crash-only domain, not
the system), fabric-transparency (a surface is a channel, so a remote
surface is just `dial NODE display` — no new mechanism), and an mshl GUI
layer later (surfaces are the substrate a declarative toolkit renders
into). Stage 1 builds the driver and proves the 2D path end to end;
the surface protocol clients drive is the next stage.

Bring-up is the virtio-gpu control queue speaking its command set:
negotiate (VERSION_1 + ACCESS_PLATFORM behind the SMMU, no optional
features), set up the control virtqueue, then `GET_DISPLAY_INFO`,
`RESOURCE_CREATE_2D` (a B8G8R8X8 host resource), `RESOURCE_ATTACH_BACKING`,
`SET_SCANOUT`, `TRANSFER_TO_HOST_2D` and `RESOURCE_FLUSH` — each a
two-descriptor chain (the command device-readable, a response
device-writable) submitted one at a time and waited on the device's
interrupt. The one wrinkle is the framebuffer's size: 1024×768×4 is 768
pages, past `dma_alloc`'s 16-page cap, so the backing is a scatter-gather
list of chunks — which is exactly what `ATTACH_BACKING` takes (an array
of `{addr, length}` entries). A solid fill needs no cross-chunk offset
arithmetic (every chunk holds the same pattern); glyph rendering will,
when the terminal — the first surface client — arrives.

The drill proves it **both** ways, the verification decision for the
whole arc. Deterministic, in the gate's serial-marker model: gpusvc
confirms the device returned OK to every command and reads its own
backing back before it logs `gpu: scanout up` — the driver drove the
device correctly and the memory is coherent. And real pixels: the test
runner learned a minimal QMP-over-TCP client (`tools/runner.zig`), so
once the marker appears it `screendump`s the scanout and asserts the
centre pixel is exactly the fill colour (`0x3399CC` written as
B8G8R8X8 reads back as RGB `51,153,204` — the byte order maps through
with no fudge). The device drill boots a full system under a new `gpu`
profile: gpusvc is the profile's one essential eager unit, and after
holding the scanout up a moment for the screendump it exits, so the
boot ends on a clean shutdown and the usual leak check. Extending
`DeviceKind` for this (gpu at 16, input at 18 — the sparse virtio
type numbers) meant the kernel's `device_register` had to validate a
kind by enum membership (`std.enums.fromInt`) rather than a numeric
range, since `@enumFromInt` over a gap is illegal behaviour.

**Stage 2: the surface protocol (as built, 2026-09-07).** This is the
seam the whole arc turns on made real — `gpusvc` stops being a
self-contained drill and becomes a *server* clients drive over a channel
(`shared.GpuReq`/`GpuResp`, the display cap tag). `create_surface` hands
back a surface id, its size, and a shm cap — a pixel buffer the client
maps and draws XRGB into; `commit{surface, rect}` copies that damage
rectangle from the surface into the scanout's framebuffer and flushes it
to the host. The copy is the isolation boundary: the client scribbles its
own buffer, never the device's DMA memory or the scanout, and a future
compositor arbitrating many surfaces is an evolution of this same
protocol, not a rewrite — which is what makes it a GUI foundation rather
than a console with a framebuffer under it. It is also why the display
is reachable over a channel at all: a channel is fabric-transparent, so a
remote surface will be `dial NODE display` with no new mechanism.

Committing a rect is where Stage 1's deferred cross-chunk arithmetic
lands. The surface buffer is one contiguous shm (the framebuffer's size,
300 pages — under `shm_max_pages`, since only *DMA* allocations carry the
16-page cap), but the scanout's backing is the 19-chunk scatter-gather
list, so `fbWrite` walks a linear framebuffer offset across chunk
boundaries, and commit copies the rect row by row through it. At this
stage the transfer to the host was still the whole framebuffer per commit
(correctness only needs the damage rect to bound the *copy*, which it
does); per-rect transfer landed later — see "per-rect composition" under
the compositor. The drill proves it with
a client (`user/gpucli.zig`): it fills the surface with one colour and
commits the full rect, then paints a centred 200×120 rectangle in a
second colour and commits only that rect. The host screendumps the result
and asserts the centre pixel is the second colour and a corner is the
first — the surface path, a full commit, and a partial damage-rect commit
all at once. The client is the drill's essential unit and pulls the
display server up through a `unit` give, so its exit ends the boot
cleanly; the next stage is the terminal, a surface client that renders a
glyph grid.

**Stage 2: the terminal (as built, 2026-09-07).** The first real surface
client: `user/term.zig` keeps a character grid and renders it into a
surface from gpusvc — the userspace analog of the kernel's framebuffer
console, but an ordinary program drawing into a surface, so it coexists
with any other graphical client rather than owning the screen. It has a
cursor, wraps at the right edge, and scrolls when it reaches the bottom;
text is the shared 8×16 font. That font moved out of the kernel
(`kernel/font/console8x16.zig` → `shared/font8x16.zig`, re-exported as
`shared.font8x16`) so the kernel's `fbcon` and the terminal draw the same
glyphs from one source — the ROADMAP's "font as a shared asset." Rendering
is a `writeText(bytes)` over the grid, so wiring a console channel and a
keyboard so the shell runs here (the graphical seat, stage 4) will only
have to feed it bytes. The drill renders a demo of more lines than fit,
forcing a scroll, and leaves the cursor bottom-left; the host screendumps
and checks the cursor cell is a solid white block (font-independent, so a
deterministic anchor), the text region has glyph pixels, and a blank cell
stayed black — glyphs, scroll, cursor, and no bleed, all at once.

**Stage 3: input (as built, 2026-09-07).** The other half of a console is
the keyboard, and it is another userspace virtio driver on the same
recipe: `user/inputsvc.zig` drives virtio-input (device type 18,
`1af4:1052`). It posts device-writable buffers on the event queue and
reads back `virtio_input_event`s — `{type, code, value}` — decoding key
presses (`EV_KEY`, value 1). The one thing that cannot be faked in the
deterministic gate is real input, so this is where the runner's QMP grew
its second verb: `input-send-event` injects key presses into the virtio
keyboard from the host. The drill boots inputsvc, which posts its buffers
and says `input: ready`; the runner then injects `h` then `i`, and the
driver logs the evdev keycodes (35 and 23) as it decodes them and exits
once it has the expected count — so the clean shutdown is itself the proof
the events crossed. Routing these events to the terminal, so the shell
reads the keyboard on the graphical console, is the seat (stage 4); this
stage proves the device and the decode.

**Stage 4: the graphical seat (as built, 2026-09-07).** The pieces meet:
a session runs on the graphical console, reading the keyboard and writing
the screen through nothing but the ordinary console protocol. The join is
that the terminal serves `ConsReq` — the very interface the virtio-console
driver serves — so a client that speaks it (a shell) runs on the terminal
with no change: `write` renders as glyphs, `read` returns keystrokes. In
serve mode `term` holds a surface from the display server, and a session
binds `term` as its console. (Input was later unified: `term` no longer
holds its own `inputsvc` channel — it reads the keyboard through the
*compositor's* `next_input`, so it is an ordinary compositor client that
receives keys only while its surface holds focus. That is what lets a
terminal coexist with other windows on the one display and keyboard —
the groundwork for an interactive session launched from a GUI login, and
it moves every input path through the one focus-routing point.) The seat is
wired entirely as `unit` gives — the session pulls up the terminal, which
pulls up the display server and the keyboard — so init starts and
supervises the whole tree from one dependency. The drill's session is a
small stand-in shell (`user/gsh.zig`) rather than the full msh, but it is
a real console loop (prompt, read a line echoing each key, run it); the
host types `hi⏎` over QMP, and the line travels keyboard → inputsvc →
terminal → session (logged `gsh: line hi`) and back out to the screen,
which the screendump confirms has glyphs. And the real msh binds the same
`ConsReq`, so it runs here with no shell change at all: a `gseat` profile
boots the actual shell (`msh.msh`'s wiring, only its console coming from
the terminal instead of a virtio-console) on mossfs over the block device.
That drill types `echo hi` then `exit` on the virtual keyboard; the
screendump shows msh's banner, its `msh>` prompt, the echoed command and
its `hi` output, and `exit` (read from the keyboard) makes the real shell
exit and end the boot — the developer shell, running on the graphical
console. The one piece left is the interactive `zig build run` window
(`-display cocoa` and the device flags), which lives in the arch build
sections (the Framework 16).

*Lesson paid for here (a one-in-eight hang under load):* `notifyBind`
means "wake my `recv` on this notification's signal" — and a serve loop
that treats the resulting `interrupted` as a generic retry **must drain
the notification**, or a still-latched bit re-fires the instant it loops
back and spins forever, starving the core (its per-CPU timer stops
ticking — the tell in `sched.debugDump`, which grew per-thread `park`/
affinity and per-core evict/throttled counts while this was chased).
gpusvc had inherited the `notifyBind` from the drivers it was modelled on
(cons/blk/inputsvc) — but those *serve the device from `recv`* and do
drain; gpusvc serves a channel protocol and waits on the device IRQ
directly (`notifyWait` in `submitCmd`), so it must not bind the IRQ to
its `recv` at all. The seat's higher commit rate and multi-domain load
made the race likely; the simpler gpu/term drills almost never hit it.

**Stage 5: the compositor (as built, 2026-09-08).** The surface protocol
was built for this from the start, and now the display server delivers on
it: many surfaces, each with a position and a stacking order, composited
onto the scanout. `create_surface` gained a rect — `{xy, wh}` places and
sizes the surface (a zero size still means the whole scanout at the
origin, the single-window case that keeps `term`/`gpucli` unchanged);
later surfaces stack above earlier ones. `commit` no longer copies one
surface straight to the framebuffer — it recomposites: paint the ground,
then blit every surface bottom to top (each row through `fbWrite`, clipped
to the scanout), then transfer and flush. It began as a full recompose
per commit — the simple, correct choice; per-rect composition (below) and
focus, input routing, the focus cue, and the trusted path all followed.
The drill opens two
overlapping windows — red at (40,40), green at (200,150) — and the host
screendumps and checks each region: red where only the first covers,
green where only the second does, green again in the overlap (it was
created later, so it wins), and the ground where neither reaches. A
compositor in one screendump. It cost one ceiling: init's `max_units`
went 48 → 64, since the arc's units (display server, terminal, keyboard,
their seat and drill clients) crossed the old bound.

**Stage 5, focus and input routing (as built, 2026-09-08).** A compositor
that shows many windows must also decide which one the keyboard reaches —
so the compositor takes the keyboard. When the seat gives gpusvc a `keys`
channel (the `compositor` unit does; the plain `gpusvc` for the
display-only drills does not), gpusvc reads inputsvc itself and owns
focus: `create_surface` gives the new surface focus, `GpuReq.next_input`
returns the next keystroke tagged with the focused surface, and Alt-Tab is
absorbed by the compositor to cycle focus rather than reaching a client.
The cycle visits windows only once any exist — titleless resident chrome
(bar, dock) is skipped, the rule `focusTopmost` already applied, with the
same fallback for a display of raw titleless surfaces such as this drill's
— and switching to a minimized window restores it (unhide, raise, wake the owner to repaint),
the dock pill's restore by keyboard; before that (fixed 2026-09-16) the
cycle could land on a hidden window or the bar and keystrokes vanished.
Routing input through the display server (Wayland's shape, not X's) means
a client only ever sees the keys sent to it while it holds focus — the
compositor is the single point that reads the device and steers it. The
drill opens two windows and, since the second is created last, it starts
focused; the host types `a`, Tab, Alt-Tab, `b`, and the client confirms `a`
and plain Tab reached the second window and `b` the first (Alt-Tab moved
focus between them). At first the compositor served one input reader synchronously
(`next_input` blocked on the keyboard), which stalled every other client
until that read completed; the deferred-reply rework (below) lifted that,
and a trusted path for the login window followed.

**Stage 5, the focus cue (as built, 2026-09-08).** Focus you cannot see
is focus you cannot trust, so the compositor draws a yellow border just
inside the focused surface's edges — but only when it holds a keyboard
(the display-only drills have no focus to show). The cue is composited
_last_, on top of every surface, so a focused window that overlaps others
wears an unbroken border in the overlap too; the drill's two windows
overlap by design (A at x40..340, B at x200..500), and after Tab moves
focus to A its border sits over B in the shared strip, while B's own
strip (x>340) stays unbordered green — which is what the screendump
asserts. **Lesson (paid for here):** filling a span reaches the
framebuffer's scatter-gather chunks 256 words at a time, and the chunk
size came from `@min(remaining, buf.len)` against a comptime length —
which narrows the result type to just fit that bound, so the following
`take * fb_bpp` overflowed the narrow type and tripped a Debug safety
panic. gpusvc's panic handler exits silently (255), and a supervised
domain's faults are delivered to its supervisor rather than logged, so
the symptom was a compositor that vanished mid-composite with no fault
line — invisible until the panic handler was made to log its message. The
same `@min`-narrowing bite had already cost a `@as(u64, pages) * 4096`
earlier in this file; annotate the `@min` result `: usize` when its
product feeds an offset.

**Stage 5, the trusted path (as built, 2026-09-08).** A login prompt is
only safe if the user can tell the real one from a hostile window
painted to look like it, and if the passphrase they type cannot be read
by anyone but the login. Both are the compositor's job, because it is the
one process that owns the scanout and the keyboard. Three mechanisms,
each small:

- _Per-client identity._ The compositor had none — every client shared
  one display channel (badge 0). A client proves the boot-provisioned
  trust token over `attach_trusted` and the compositor mints it a badged
  channel (`chanMint`, the fs/net/fabric idiom) to drive instead; every
  surface made over it is owned by that badge and flagged the login
  surface. A wrong or absent token is refused — the hostile client stays
  badge 0.
- _Keystroke isolation._ Each surface records its owner badge, and
  `next_input` returns a key only to the owner of the _focused_ surface.
  A client reading the keyboard while another's window has focus gets
  nothing back — a keystroke for one window never reaches another, and
  the passphrase stays with the login. (Every pre-existing client is
  badge 0 and owns its own focused surface, so nothing changed for them.)
- _An unspoofable indicator + secure attention._ A strip along the very
  top of the scanout is painted last of all, after even the focus
  border, so no client surface can draw over it; it is a distinct secure
  colour only while the focused surface is the login surface. And a
  non-trusted surface may not steal focus from the login surface — a
  hostile client cannot pull the keyboard (or the indicator) away from a
  prompt the user is answering.

The gating token is a boot-provisioned shared secret (an archive file the
seat gives both the compositor and the greeter, staged through a `buf`
and read via `boot.Setup.secret()` — the same shape as the fabric root
seed). A pure capability would be tidier, but the kernel has no
cap-identity compare and no receive-on-any for a private trusted channel
served alongside the public one, so the token is the pragmatic authority;
possession of it is the right to make the login surface. The drill
(profile `trust`, `user/trustcli.zig`) runs a greeter (good token → login
surface, focused, secure strip, receives the typed key) beside a hostile
client (no token → refused the trusted path; its twenty keyboard reads
all come back empty — "fake blind" — while never stealing focus). The
runner types one key and checks the verdict logs, the absence of any
leak, and the secure strip in a screendump. One coupling to remember:
the compositor is single-threaded, so while the greeter blocks reading
the keyboard the hostile client's requests queue behind it — the drill
must type the key before waiting on any of the hostile client's logs, or
it deadlocks (the synchronous `next_input` = one reader limitation, again).

**A login greeter's window controls are inert (as built, 2026-09-11).** The
greeter is an ordinary `gui { trusted: true }` window, so the runtime draws
it the same macOS titlebar as every other window — three traffic-light dots.
But there is no dock or task switcher at the login, so a closed or minimized
greeter could never be brought back: dismissing it is a dead end. So a
trusted window's dots are disabled — drawn grey (like macOS's dimmed
controls, and like an unfocused window's chrome, rather than a loud
absence) and inert: a press on any of them is swallowed, neither firing the
control nor starting a titlebar drag. The `guishell`/`guishellro` drills now
click the greeter's close dot before signing in and assert it did not close
(no `gui: closed`), so a regression that re-enabled the control would fail
the login round trip loudly.

**Stage 5, per-rect composition (as built, 2026-09-08).** A commit
carries a damage rect, and until now it was ignored — every commit
recomposed the whole scanout and DMA'd all of it to the host. Now
compositing is expressed in rectangles: a `Rect`, an `intersect`, and
three primitives — `fillRect` (ground/strip), `blitRect` (a surface's
overlap with a rect), and a rect-clipped focus border — over which the
one `compositeRect(clip)` recomposes just `clip` and ships just `clip`
(`TRANSFER_TO_HOST_2D` and `RESOURCE_FLUSH` now take the rect, the
transfer's backing offset being the rect's scanline offset since the
scatter-gather backing is laid out as the linear resource). A commit
translates its surface-local damage to the scanout, clips it to the
surface, and recomposes only that; the full-scanout `composite()` is the
same function over the whole framebuffer, kept for the events a single
rect can't capture — bring-up, a focus switch (the cue moves and the
secure strip can flip), and a destroy (it uncovers what was beneath). The
correctness rule the per-rect path rests on: pixels outside `clip` are
never touched, so the host keeps the value it already holds — which is
only right if some earlier full composite established the whole scanout.
So the **first** commit is a full composite (it lays the ground across
the scanout, exactly as before); every commit after it stays bounded to
its damage. The win shows directly in the gpu drill, which commits a
full-surface fill and then a small centred rect and checks the area
outside the rect is untouched — now that outside genuinely is never
re-shipped. Watch the `@min`-narrowing trap once more: the border width
`bw = @min(focus_border, …)` narrows to a type that just fits the border,
and `2 * bw` overflows it — the third time this exact bite has been paid
in this file, so `bw` is annotated `: usize`.

**Stage 5, concurrent input readers (as built, 2026-09-08).** Reading the
keyboard is a blocking call to inputsvc, and the compositor made it on the
serve loop — so a single client sitting in `next_input` froze the whole
display server, and every other client's request queued behind it. (Both
the trusted path and per-rect drills had to tiptoe around this.) The fix
is the standard event-loop shape (fabric and blk already use it): a
dedicated **reader thread** does the blocking read, pushes each key into a
single-producer/single-consumer ring, and rings a **doorbell** notification
bound to the serve loop's recv; the serve loop **parks** each `next_input`
(remembers its reply token) and, woken by the doorbell, hands each key to
the parked reader that owns the focused surface. Now any number of clients
can have a read outstanding and the loop never blocks. Tab is still
absorbed here (it cycles focus, reaches no client); a key with no reader
on the focused surface stays buffered in the ring, delivered when one
parks — never handed elsewhere. Binding a doorbell to recv is the same
move the earlier livelock warned about, but safe here for the reason the
warning gives: the loop *drains* it (`notifyWait` + dispatch) on every
`interrupted`, and it is a software signal, not a latched device IRQ that
re-fires — the device IRQ stays unbound, waited on directly in `submitCmd`.

The bug this shook out was latent all along: every reply used
`replyTyped` with **token 0**, which the kernel routes to the *oldest*
outstanding call. While reads completed synchronously that was always the
one call in flight, so it was correct by accident. The moment a read is
parked, a later commit's token-0 reply lands on the parked reader instead
— it answered the reader with a commit's `ok`, and the committer hung
forever. The readers drill (a client parks a read while another commits
in a loop and must reach "done") caught it deterministically; the cure is
to reply to every request by *its* token, never 0, now that several calls
can be in flight at once. The drill also stands as the regression guard: on
the old synchronous compositor the parked read would wedge the mover, and
the boot would hang instead of finishing.

### Pointer input

**The tablet driver (as built, 2026-09-09).** The whole input stack was
keyboard-only; a mouse is the biggest missing UI primitive. The device
choice is a **virtio tablet** (`virtio-tablet-pci`), not a mouse: a tablet
reports *absolute* position (EV_ABS, 0..32767 per axis), so there is no
pointer acceleration or warp to model — the position maps straight to the
scanout. A tablet is a second `virtio-input` device beside the keyboard,
and the device model already carries it: root enumerates every PCI device
and hands init all of them, and init files devices by kind at the next
free index, so two `input` devices land at `input[0]` (keyboard) and
`input[1]` (tablet) with no kernel change — a unit addresses the tablet
with `give { device: input, index: 1 }`. `inputsvc` grew two pointer modes
beside its two keyboard ones (one binary, the device the unit gives decides
which it is): a **pointer serve** mode reads the tablet and answers
`PtrReq.read` with the current absolute position and button bitmask (bit0
left), and a **pointer drill** mode logs frames. It accumulates EV_ABS
position and EV_KEY buttons across an event group and, on EV_SYN, pushes a
frame into a small ring that **coalesces pure moves but never a button
change** — a fast click (down then up) between two reads is preserved,
while a stream of moves collapses to the latest, so the reader is never
flooded and never misses a press. The raw device range (0..32767) crosses
the wire unscaled; the compositor, which knows the display geometry, does
the scaling and hit-testing. Drilled (`ptr`): the host moves the cursor to
the tablet's centre and clicks over QMP (`input-send-event` `abs`+`btn`),
and the driver logs the frame at 16384 and the press.

**The cursor and routing (as built, 2026-09-09).** The compositor owns the
cursor, as it owns focus. Given a `ptr` channel (a second inputsvc, the
`compositor-ptr` unit), it runs a **second reader thread** beside the
keyboard's — the same shape, its own SPSC ring, ringing the same input
doorbell the serve loop already drains. Each frame scales the tablet's
0..32767 to the scanout, and the cursor is a small arrow the compositor
draws **last in `compositeRect`** — over every surface and even the secure
strip, since it is the compositor's own (trusted) pixels. A move recomposits
only the union of the rectangle the cursor left and the one it entered, so
it is cheap. Routing follows the display server's rule (Wayland's shape):
a **button change, or a move while a button is held (a drag), goes to the
surface *under the cursor*** — hit-tested topmost-by-z — not the focused
one, and a press also gives that surface focus (click-to-focus). A bare
move only slides the cursor; a hovering pointer never wakes a client. The
event reuses `next_input`'s parked-reader machinery (delivered to the hit
surface's owner) and rides the existing `GpuResp.input` reply, now a
tagged event — `kind` 0 a key (the character in `arg`), `kind` 1 a pointer
event (surface-local x/y and the button bitmask packed into `arg`, since a
message payload is only three words). Drilled (`pointer`): the host moves
the cursor over a client's window and clicks; the client confirms the
routed event landed on its surface at the right local coordinates
(150,99 — the window's centre), and a screendump confirms the arrow drawn
there over the window's fill.

**Clickable mshl widgets (as built, 2026-09-09).** The last piece makes the
declarative GUI runtime pointer-driven. `renderTree` already lays each
widget out top-to-bottom; now it records each focusable's clickable box
(the button box, the field's value box) alongside its id. `next_input`
became a tagged event, and the input loop handles a pointer press: it
hit-tests the widget box under the surface-local click, focuses it, and —
for a button — fires it, exactly as Enter does (so `update` runs on the
same coarse event, still a pure function). A release or a click on empty
space just keeps waiting; the runtime re-renders only when focus or state
changes, as before. Nothing about the app changes — the same
`view`/`update` counter now responds to clicks as well as the keyboard.
Drilled (`guiclick`): the runtime logs each widget's scanout centre, and
the host clicks "increment" then "quit" (over the pointer-capable
compositor); the counter reaches `count=1` by click alone. With that,
pointer input runs the whole stack — tablet → inputsvc → compositor cursor
and hit-test → routed event → the mshl widget under it.

**Movable windows, stage 1 of the desktop (as built, 2026-09-09).** The
compositor could stack surfaces but never restack or move them — their
x/y and z were frozen at creation, so a "window" could not be dragged or
brought to front. This is the window-management foundation. The compositor
gained `move_surface { surface, xy }` (its owner repaints the vacated and
newly-covered rects only, clamped to the scanout) and raises the surface a
pointer press lands on to the front (a click brings its window forward,
like a desktop); `max_surfaces` went 4 → 16. The mshl runtime turned its
decorative titlebar into a real one: three macOS traffic-light dots (close
/ minimize / maximize) at the left, the title centred, and the rest a drag
handle — a titlebar drag sends `move_surface` (the window follows the
cursor, the grab point staying under it), the red dot closes the window,
minimize/maximize are stubs for now. A `width` and an `at { x, y }` on the
`gui` spec let a desktop lay several narrower windows out instead of one
centred one.

Two gaps surfaced and closed on the way. First, **every ordinary GUI
client reached the compositor unbadged (badge 0)** — fine for one window,
but two windows then shared an owner and the compositor misrouted one's
input to the other. So a client now `register`s once for a
uniquely-badged channel (the same mint the trusted login earns, but badges
2..), and its surfaces and input reader are keyed by that badge. Second,
**a fast drag dropped pointer events — a button release above all** —
because the compositor delivered a pointer event only if a reader was
parked at that instant and dropped it otherwise, and a window would stick
to the cursor when its release vanished. The first cut left an
undeliverable event at the ring's head and stopped draining until that
client re-parked — which turned out to be a worse bug (see below), so the
compositor now drains the ring unconditionally and **queues** what it
cannot deliver onto the target surface, one small FIFO per surface (moves
coalesce onto the tail; every button transition is kept), flushing one per
re-park. A stale focus border (a new window took
focus but the old window's yellow cue was never repainted over) closed by
laying the whole ground again on the next commit after a surface is
created. The `desktop` drill is the repo's first multi-window scene: two
processes open a window each on one pointer-capable compositor, and the
host raises one by clicking its titlebar, drags it by the titlebar (the
runtime logs where it lands), and closes both by their red dots — move,
raise, and close, proven end to end.

**The top bar, stage 2 of the desktop (as built, 2026-09-09).** A resident
macOS-style menu bar pinned at the top: menu titles at the left, a live
clock and date at the right. `gui { bar: true, … }` selects a distinct
render and loop in the runtime (chrome-less, pinned, no titlebar), leaving
the window path untouched; its `view(state)` returns `{ left, right }` of
`{kind:menu}` / `{kind:label}` items, the clock a `label` reading
`fmt-time` refreshed by the tick. Windows open below a reserved top strut,
so the bar is never covered. The hard part was the dropdown: moss surfaces
are opaque, so a menu that overlays windows cannot be an overlay inside the
bar — it is its own **second surface**, created below the menu title when
clicked and destroyed on a selection, a click elsewhere, or Escape. The bar
process now drives two surfaces on one input stream — pointer events carry
the surface id (added to the runtime's event), so a click routes to the bar
or the popup by which surface it landed on — and the popup is drawn by
briefly retargeting the shared primitives at its buffer. A selected item
fires `update(state, { menu, item })`; the topbar app's "Log Out" returns
`done`, ending the session. The `topbar` drill opens the system menu (the
runtime logs the dropdown's geometry so the click is exact) and selects
Log Out — the bar renders, the menu opens a real popup surface, the item
fires `update`, and the bar exits, all end to end.

**The dock, stage 3 of the desktop (as built, 2026-09-10).** A resident
macOS-style dock pinned at the *bottom*: a centred row of rounded app
pills, each of which **launches** its app on a click. `gui { dock: true }`
selects a third render/loop in the runtime (`runDock`, a sibling of the
top bar's `runBar`); `view(state)` returns `{ items: [ { title, unit,
running? } ] }`, and clicking a pill fires `update(state, { item, unit })`.
The launch itself is the point: an app is a *unit*, and a GUI process that
holds init's front channel (`{ tag: init, self: true }`) can ask init to
start one. mshrun now wires that cap through to the worker commands (it was
being dropped), and a new `launch NAME` command sends init a
`connect_named` and lets go — fire-and-forget, unlike `dial`, which keeps a
callable handle. init starts the unit; the unit's own `{ tag: display,
session: true }` give opens its surface on the compositor; the dock never
talks to it. So the dock's `update` is just `launch $ev.unit`, and a real
second process — a movable window from stage 1 — appears. The launched
app is marked *running* (a primary-filled pill with a dot), state the app
threads through `view`. Escape ends the dock (and, since the dock is the
session's essential unit, the session) — which meant teaching the keyboard
map Escape (linux keycode 1 → ASCII 27); that also lit up the top bar's
until-now-dead Escape-to-dismiss. The `dock` drill clicks the Alpha pill
(the runtime logs each pill's centre so the click is exact), waits for the
launched window to come up, closes it, and presses Escape to shut down
clean. Two things fit this to moss's grain: launching reuses init's
ordinary lazy-start path (no new "spawn a window" syscall — a launched app
is a supervised unit like any other, `connect_named` ignoring the boot
profile so a lazy unit starts on demand), and a dead app is init's to
reap, not the dock's — closing the launched window leaves the dock
untouched. Owed next: the dock does not yet clear *running* when an app it
launched exits (that needs the dock to watch the app's domain); today
*running* means "launched from here this session".

**Settings, stage 4 of the desktop — capability-gated system settings (as
built, 2026-09-10).** The post-login shell became a two-pane settings app
(`boot/scripts/gui-shell.msh`): a **you** pane editing this user's own
appearance (scale/theme/contrast/colours, saved to the home layer and
pushed live as before) and a **system** pane showing the system default
locale, editable only by an administrator. Two mechanisms landed under it.

*The admin gate.* moss had no notion of a privileged user — `usercred` is
identity-only, and every session got the same caps. Stage 4 adds one
policy bit: a user entry in `system.msh` may carry `admin: true`; `apply`
writes it into the user's record (alongside the budget — a policy field,
not an identity one), and at login the session manager reads it. An admin's
GUI session is handed a **read-write** view of the system settings tier
(`conf/app`); everyone else's is read-only — the only difference between an
admin session and any other is the writability of that one cap. The manager
holds `conf/app` read-write itself now (it did read-only before) and
derives the per-session view read-only unless the user is an admin *and* the
session is graphical (a console session, whose manager still holds it
read-only, cannot escalate). So "may this user change the system defaults?"
is answered by whether they hold a writable cap, nothing more.

*Reaching the tier from a script.* mshrun gained a small `sysconf-*`
command group (`user/confcmds.zig`) over the one `conf` view a unit or
session was handed: `sysconf-read NAME` and `sysconf-write NAME TEXT` read
and write `conf/app/<name>.msh`, and `sysconf-admin` reports whether the
view is writable. That last is the honest capability check — it asks the fs
service, over `statfs`, whether the view is read-only (the service tracks it
per badge); there is no admin flag in the script to spoof, only the cap. To
carry the read-only bit, `statfs` folded `encrypted` and `read_only` into
one `flags` word — a typed message holds only its tag plus three payload
words, and a fourth field overflowed it (a paid-for lesson: the four-word
IPC is a hard ceiling on a message's fields). The settings app reads the
system locale with `sysconf-read locale` and, as an admin, writes it with
`sysconf-write`; the write logs its outcome to the kernel log from Zig,
because a GUI script runs its writes inside its event loop where mshl
discards a statement's value — the shell cannot echo the result itself.

*Locked keys.* `lib/settings.merge` already took a locked-key list but every
real caller passed none. fontsvc now reads a `locked: [ ... ]` list from its
system font layer and honours it in every per-user merge, so a key the
system locks cannot be overridden by a user's home layer. `boot/conf/font.msh`
locks `theme` (an org mandate for the dark theme): the drill has the user set
theme=light and apply it, and the effective appearance the font service
reports is still `dark high-contrast cb-safe` — contrast and colours (both
unlocked) took, the theme did not.

The `guishell` drill drives it end to end: alice (an admin) logs in, the
shell reports `settings: admin=true`, the appearance apply proves the theme
lock held, and changing + saving the system locale writes the tier
(`sysconf: saved locale`) — a write an ordinary user's read-only view would
have refused.

**Stage 4b, part 1 — a per-user locale (as built, 2026-09-10).** The
you-pane gained a locale preference: the user cycles among the shipped
locales and a live sample renders a date and a number in the choice
(`fmt-date`/`fmt-number` called straight from the view, the way the login
clock is). "apply" saves it to the home layer (`conf/locale.msh`) alongside
the appearance and pushes it with `sessionlocale`, which sets this session's
default locale for bare `fmt-*` — so it parallels the font-scale push
exactly. The session manager forwards a locale cap to each GUI session
(like the display and font caps) so the shell can format; `sessionlocale`
sets the shared locale service's default. The `guishell` drill cycles the
user's locale to de-DE and confirms `locale: de-DE` after apply. This became
truly *session-wide* when the locale turned into a shared service (see "A
shared locale service" above): a push now reaches every process on the
session's localesvc, not just the one that made it.

**Stage 4b, the rest (as built, 2026-09-10).** Two finishing touches. (1)
*Locked keys shown non-editable.* The font service now reports which
appearance axes the system layer locks — the `locked` list it already reads
for the merge is packed into byte 3 of the `appearance` reply's flag word
(bit per axis) — and the settings app renders a locked control (theme, here)
as a muted label, not a button, so it is visibly not editable rather than a
button whose press is quietly ignored. (2) *The non-admin path, proven.* A
`guishellro` drill reuses the guishell profile but the host signs in as bob,
who has no `admin: true`: his session's conf view is read-only, so the shell
reports `settings: admin=false` and renders the system pane read-only. bob's
panel has no write controls at all — the gate is the cap, not a checked
button — so there is nothing for him to be refused; the refusal lives one
layer down, where a read-only view denies a write (the fs drill's ground).
Between alice (guishell) and bob (guishellro) both sides of the admin gate
are now exercised.

**The composed desktop (as built, 2026-09-10) — the end product.** The four
desktop pieces (movable windows, the top bar, the dock, the settings app),
each built and drilled in isolation, are now assembled into one running
desktop: the post-login GUI session (`conf/sessiongui/`, the `guishell`
profile) went from a single settings window to a full desktop. The session
runs, together on the one shared compositor/fontsvc/localesvc, the **top
bar** and the **dock** (both `profiles: [session]` → eager at login) and
launches app **windows** on demand. Nothing new in the kernel or the session
machinery made this possible — it is purely composition of what already
existed: a session is a mode-3 init running the units in its template dir,
and those units already knew how to take forwarded caps (`session: true`) and
the session init's own front channel (`init: self`).

Roles: the **top bar** is the session's persistent identity and the owner of
its appearance — at login it reads the user's home `conf/font.msh` /
`conf/locale.msh` and pushes them, so the whole desktop (its own clock
included, which reads the shared session locale) renders in the user's
choices; its system menu's "Settings…" runs `launch "settings"` over the
session init's front channel, and "Log Out" reverts to the system defaults
and exits. It is the session's one **essential** unit, so its exit tears the
whole session down. The **dock** (eager, non-essential) launches the settings
app and a demo window — session units that are *lazy* (no `profiles:`), so
they exist in the session's unit set but start only when the dock's `launch`
issues a `connect_named` for them. The **settings app** and **demo window**
are ordinary non-essential app windows; closing one ends only that app.

Two things the composition taught, both paid for on the drill: a mode-3
session's whole memory budget is the user's record budget, and it must cover
*every* concurrent unit — four mshrun processes (bar, dock, settings, demo)
overflowed the old 12 MB, so the session budget went to 96 MB and each unit's
to 16 MB (a spawn refused with `QuotaExceeded` is the signature); and a unit
`script:` path is capped at 24 bytes (covered below).

**But that record budget is only real if the session MANAGER can host it (as
built, 2026-09-11).** A session is a domain nested under `usersvc-guishell`
(the manager that opened it), and memory charges propagate up the parent
chain — so the session, and every window it launches under it, are all
bounded by the *manager's* budget, whichever ancestor limit is tightest.
The manager was left at `{ user: 40mb }` (with `kobj` defaulting to a tiny
1 MB), well under the 96 MB / 4 MB the session record grants — so once one
GUI app was up (a mshrun runtime, font buffers, a window surface), opening a
second was refused with `QuotaExceeded`, which read to the user as "only one
window opens at a time." The managers (`usersvc-guishell`, `usersvc-gui`)
are now `{ kobj: 8mb, user: 112mb }` — comfortably above the grant they
forward — and root's interactive/drill budgets went to 192 MB user / 48 MB
kobj (of 512 MB RAM) so the whole tree has room. The rule: **a session
manager's budget must exceed the per-session grant it hands out, in both
memory and kobj** (kobj is easy to forget — omit it from a unit budget and
it silently defaults to 1 MB).

But the manager was only half of it, and the noisier half hid the real
cause. The tightest limit was the *session domain's own* budget — the one
the user's credential record grants — and on a hand-run desktop it was a
stale **12 MB**, not the 96 MB the config says. Records are created by the
`apply` tool from `conf/system.msh` and written per user under
`conf/users/`; `apply` **skipped a user that already existed**, so a record
first written on an early boot (before the budget was raised) kept its old
12 MB forever, and `run-gui` reuses its disk so that record persisted.
`apply` now *refreshes* an existing record's policy (budget + admin) from
the config, keeping its crypto — a budget change reaches an already-created
account on the next boot without recreating it (which would drop the home).
The kernel's spawn-refusal log now dumps the whole account chain
(`quota <domain>: user used/limit, kobj used/limit`) so the binding limit
— which domain, memory or kobj — is unambiguous; that one addition is what
finally pinned this after two wrong guesses. It never showed up in the
harness because the drill makes a fresh disk every run, so `apply` always
wrote the current 96 MB and two or three apps fit; only a persistent
hand-run session carried the stale record. The `guishell` drill now
launches a second app (Files) beside the settings window and asserts it
stays running — and with alice's config budget temporarily cut to 12 MB it
reproduces the exact `QuotaExceeded` (`user 10732/12288 KB`), so the guard
is real.

A separate `script:` cap: a unit path is 24 bytes, so `scripts/desktop-topbar.msh` (26)
silently truncated to `…topbar.m` and failed to open — the session scripts
are `dtopbar.msh` / `ddock.msh`. The `guishell` drill is now the full
integration test: sign in, the bar + dock come up in the user's scale, the
dock launches a window and the settings app (admin-editable for alice), and
the top bar's menu logs out — login, a multi-process session sharing all
three services, launching, and teardown, end to end. `guishellro` runs the
same for bob (non-admin: settings read-only) plus a font-scale round trip;
two more bob drills share its opening: `display` (live resolution changes
with expiry rollback and the saved mode) and `largetext` (3x text on
1024x768, with the Editor's menus). They were one drill until 2026-09-16:
chained, it ran 47s on an idle M3 against the kernel's 60s HANG watchdog
and had tripped it twice under load. `run-gui -Dgui-profile=guishell`
boots the desktop to play with by hand.

**The runner runs drills in parallel (as built, 2026-09-16).** The gate's
wall time was the sum of its drill times — 337 s of drills, 337 s of wall
— because the build already ran in parallel and `tools/runner.zig` ran
one QEMU at a time. Now `main` collects the jobs, sorts them longest
first (a spec's timeout is the only duration hint), and a pool of worker
threads takes them from a shared cursor; `--jobs N` (build: `-Djobs=N`)
sets the width, default a quarter of the host's cores, at most 4 — a
QEMU is 4 vCPUs of TCG. What pinned the runner to one at a time was
host state, not the drills: every host TCP port (QMP, the cluster hub,
console sockets, the net drill's port forwards and openssl servers) was
a constant. Each worker thread is now a *port slot*: slot 0 keeps the
historical numbers (31901..31914), slot s adds s×20, and every port is a
function of the thread-local slot, so a drill's QEMU and host servers
never collide with another worker's. The exception surfaced on the first
parallel gate: two ports are dialed *by the guest* (`net-drill.msh`
fetches `10.0.2.2:31910`, `locale.msh` names `:31912`), so they cannot
move with the slot; `localeupd` failed with "refused" from a worker in
slot 1. Those two stay fixed and the `net`/`localeupd` drills hold a
mutex for their run — a few seconds of serialization, not worth a
guest-side port plumbing. Logs, disks and screenshots were
already per drill name. The allocator became the thread-safe
`smp_allocator` (nothing was ever freed; that is unchanged). `-Dsoak`
keeps its meaning: the repeats of one label run back to back in one
worker. The summary line reports wall time, drill time and the width.
*Lesson:* the 60 s hang watchdog is wall-clock; under contention a drill
that ran 47 s alone can trip it, which is why the desktop drills were
split first (above) and why `-Djobs=1` is the flake-hunt mode — a hang
seen only at width 3 is a real hang or a drill too close to the edge,
and the dump says which.

**Nodes, stages 2 and 3: the desktop is a node, and can start one (as
built, 2026-09-18).** Stage 1 listed the fabric from a drill machine;
the desktop's own session had no fabric cap and no fabric. Now the
guishell session manager holds `{ tag: fabric, unit: fabsvc }`, which
pulls the fabric stack up on every desktop boot (fabsvc → fabroot →
net-cluster; the guishell machine is node 1 and the seed, so nothing
waits on a peer), and hands the service's channel to every GUI
session — Nodes and Files' Network sidebar see the cluster — and to an
administrator's session also `sysinit`: the machine's init, its front
channel, so an app there can start and stop the machine's units. A
session's own `init` is only the session's. `machine-launch NAME`,
`machine-unit-up NAME` and `machine-unit-stop NAME` in workcmds go to
that channel when a session has it, and to the app's own init when it
does not, which for a system unit is the machine's; each logs its
outcome. The unit-list buffer they read grew to two pages: the machine's
init has 105 units and one page holds 64, so a unit past the page was
"down" for ever.

The unit is `vmnode`: the VMM with `grant: [hypervisor]` — a grant init
parses now (the system init only; a session's is refused and logged),
carried by a spawn flag the kernel honours only when the spawner holds
the cap itself (root gets it from the kernel and passes it to init, so a
boot without a hypervisor has no VMM to start) — with the machine's
second NIC and second entropy device passed through. Its budget is the
guest's 128 MB plus the VMM's own; init's slice went to 256 MB and
root's to 320 to hold that beside the desktop. The Nodes app's Start is
`machine-launch vmnode`; the guest boots a whole moss in about a second
and a half, joins the fabric as node 2 (the table goes to two rows, the
Check answers with the guest's uptime), and Stop destroys the VMM and
the VM with it. Run sends a line of msh to the selected peer the same
way Check does and shows the value. `run-gui` and the desktop drills
boot the three NICs and two entropy devices this needs: two NICs on a
hub (the cluster segment; the second is the guest's) and one on QEMU's
user network, so the cluster unit takes `index: 0` and the optional
`index: 2`.

The guest node runs on ONE vCPU, and that is a decision with a bug
behind it. A four-vCPU guest under a busy host can start a fresh thread
on a null stack — the guest's fabsvc faults at its worker trampoline's
first instruction with SP_EL0 = 0 (`far=0xfffffffffffffff0`), the guest
kernel panics, and the node never joins. Seen 3/3 from the desktop,
1/3 in the `vmnode` drill under three parallel drills, never with one
vCPU, and — the mark of a timing bug — never once anything touched the
guest's switch path: a log line in the thread-start path, a flag
compare in the scheduler, or a trace-ring record per switch each made
it vanish (8/8, 6/6). A diagnostic showed every new thread handed a
valid stack pointer, so the pointer is lost between the kernel's read
of the start block and the thread's first user instruction; the one
interleaving that yields entry valid and stack zero is two cores
running the same fresh thread (the second reads the entry before the
first zeroes the block and the stack after). Not found in the
scheduler's enqueue/pick or the hypervisor's entry stub by reading. The
`vmnode` drill keeps four vCPUs (it asserts them); the `nodevm` drill
and the desktop use one. ROADMAP carries the recipe.

**Nodes, stage 1: the fabric has a face (as built, 2026-09-17).** The
fabric has been real since phase 11 — nodes join, publish services,
dial each other, run stages on each other — and none of it was visible
from a desktop. Nodes is the window onto it. `node-rows SELECTED` is
the whole membership the fabric service knows: this machine and every
peer it has heard from, each with whether it is reachable and how much
memory it last reported, plus the facts about the selected one (its
number, whether it is us, up, free memory). The existing `net-rows`
could not serve: it hides this machine and hides peers that have gone
away, which is exactly what a machine list must show.

The app is a table over that, refreshed every two seconds, with a panel
beneath it and a Check button. Check is the point: the membership is
gossip, and a node the fabric remembers is not the same as a node that
answers, so Check runs `remote NODE { now }` — the fabric spawns an
mshrun stage on that machine, runs one command there, and brings the
value back — and reports the peer's own uptime. `remote` now logs one
line per call (`fab: remote node=1 ok=true`): a domain spawned on
another machine is rare and expensive enough to say out loud, and it is
what the drill watches. The GUI's own per-event remote path calls
`runRemote` directly and stays quiet.

Two things the app taught. A window is sized to its content once, when
it opens, so a panel that appears on selection falls outside it — the
detail panel is drawn always, its text changing, the way Activity keeps
its buttons and disables them. And mshl's `int` answers a *result*, so
`(str (int $x))` renders "ok 3": the conversion builtins are fallible
and their results need unwrapping (`(int $x)?`), which every other
script in the tree already did. The `nodes` drill is two machines on
one fabric: node 1 seeds it, node 2 runs the app, the table must list
both, and Check must make node 1 run a stage. A machine with no fabric
cap says so and shows nothing — which is what the desktop's own session
shows today, since a lone machine is not a fabric.

**Console, the log viewer (as built, 2026-09-17).** Every debugging
session on this machine ended in the serial file; a desktop that cannot
show its own log is not finished either. The read side did not exist:
`log` is a syscall that writes a line to the console, and nothing kept
it. The kernel keeps it now — `log.print` appends every line it writes,
kernel's and domains', to a 128 KiB ring under the same lock, indexed
by the count of bytes ever written — and `log_read(introspect, from,
buf, len)` copies from an offset, at most 2 KiB a call and whole lines
(the last partial line waits for the next call), returning where the
copy started and where the head is, so a reader resumes where it left
off and can tell when the ring dropped what it never read (it resumes
at the first whole line kept). The gate is the introspect cap: reading
what every domain printed is introspection of the whole machine, the
same authority as the ledger, and a session's init grants it only to an
administrator. The copy goes through a kernel buffer, never through a
user pointer under the log lock.

Userspace mirrors the ring in `workcmds` (64 KiB, keyed by the same
offsets, pulled on every call unless paused) and scans it into rows:
`log-rows FILTER PAUSED` gives `{ id: offset, cells: [time, source,
message], text }` for the lines containing FILTER, the newest 400,
oldest first, with a summary of what the window holds; the kernel's own
lines (`[info ]`) show as source `kernel`. The Console app is the
smallest of the desktop's: a field, Filter, Clear (which renumbers the
field's id so the runtime reseeds it empty), Pause / Resume, the table,
and the selected row's whole line beneath it. Two runtime additions
carried it: a list's `tail: true` scrolls to the newest row whenever
rows arrive and otherwise leaves the scroll alone, so a paused log can
be read; and the app's own notes (`console: up`, `console: filter`,
`console: paused`) are logged on change, never per tick — a line logged
per call is a new line per call, and the table would never settle. The
`console` drill filters the boot log to the font service (four lines of
forty-six), pauses, selects, closes; guishell opens Console as alice,
guishellro sees the grant refused for bob and the table say so.

**Activity, the task manager (as built, 2026-09-17).** A desktop with
no way to see what is running, or to stop something that will not stop
itself, is not finished. Activity is an mshl app (`scripts/activity.msh`,
launched from Applications, not docked, like a utility) over two new
`workcmds` commands. `unit-rows SORT SELECTED` is the table: init's unit
list joined with the app catalog, so an application shows under its
display name and icon and a service under its unit name, with State
(Running, Stopped, Crashed with the exit code, Not running), CPU, Memory
(used of budget), Threads and Restarts, sorted by the column asked for
(costs descending, ties by name) and refreshed by a one-second tick; it
also answers the selected unit's facts (present, up, window title) so the
script never searches rows. `unit-stop NAME` is init's `stop_named`:
destroy the domain, do not restart. The buttons — Show Window (the dock's
`restore_titled`), Launch, Force Quit — follow the selection, and Force
Quit opens a one-line confirm row in place before the kill. What the
table shows is what runs, ran, or can be launched: every app, and a
service once it has been up; a unit file nobody started is not activity
(the system init knows a hundred).

The scope is the capability model's, not a policy: the app's init cap is
its own session's front channel, so it sees that session's units and can
stop only those. Another user's apps and the system's services are not
hidden from it; they are not there. And the resource numbers come the
same way — init already holds every unit's ctl cap, and `domain_stat`
grew a *resource view* (x1 = 1) returning the live thread count and the
domain's lifetime CPU cycles beside the memory words, so init turns two
readings into a rate over its own interval, the way top does, with no
introspect grant anywhere. (The first cut read the kernel's budget-period
permille; it needs a CPU budget to tick and read zero for everything.)
`UnitRec` carries the new fields, appended: memory used and limit, CPU
permille, the last exit code, threads, stopped-by-request, has-an-app.

Two toolkit pieces came with it. A `list` widget's column headers are
clickable: the click fires the list's event with `col` set (and no row),
and a `sort:` field on the list marks the sorted column with a small
triangle; `selected: ID` pins the selection to a row by id, so a live
table whose rows reorder keeps the highlight on the same item, not the
same index. And the window runtime announces its widgets' centres again
whenever the focusable set changes (a confirm row appearing), not only at
`gui: ready`, so a host driving the pointer finds new buttons. The
`activity` drill boots the app beside a plain window, selects that
window's row by the order the table logs, force-quits it through the
confirm step, and reads init's `stopped by request` and the table's
`running=false` before closing with Cmd-W. Found on the way: the table
built over the evaluation arena ran the 512 KiB pool dry under the
system init's hundred units (the 30 KB catalog buffer is static now,
and the never-started filter made the table honest as well as small);
an mshl `match` arm written `nothing` never matched the absent value
(the word was a string; fixed later that day), so the selected-row
lookup moved into Zig; and the runner put the new drill in the disk-backed QEMU group by
mistake, so QEMU never started and the failure left no log — a kind's
group decides its devices *and* its disk.

**Activity's machine panel, and the tick that was ten times too fast
(same day).** The first version read 18% of a core while the desktop
sat idle, and the user's eye was right that its numbers changed far
more often than once a second. The app asked the compositor for a
1000 ms tick; the compositor arms one timer at the shortest period any
client asked for — the bar's 100 ms, for prompt menu state — and then
handed *every* fire to *every* ticking client. So a window asking for a
second re-rendered ten times a second, and the cost was all its own
paint. Each reader now counts the timer's fires toward its own period
and is woken only when it reaches it. Above the table there is now the
machine itself, btop-style: a CPU history chart with one load bar per
core beneath it, a memory history chart with used-of-total, and the core
count and uptime in the header. The numbers come through the same door
as the rest: `InitRequest.stats` asks the app's own init, which reads
`sysinfo`'s new buffer form with its spawner — the memory totals, the
core count, uptime, the cycle counter and its rate, and a busy-cycle
count per core (`sched.busyCycles`, charged in `chargeRun` for anything
but the idle thread) — coarse machine facts that name no domain. The
`sys-stats` command turns two readings into per-core loads over the
interval and keeps a sixty-sample history of the machine's CPU and
memory for the charts. Two toolkit widgets carry it: `chart` (a filled
history graph with a quarter grid, title and current reading, red past
80%) and `meter` (label, bar, percentage; one row per value for the
cores), and a row can be `align: "top"` so two panels of unequal height
share a top edge instead of centring.

**The System tab (same day).** Under the panel, two tabs: Session, the
table above, and System — every domain on the machine as a tree (root,
init, the services under it, a session's init and its apps under the
session manager), with id, state, CPU over the interval, memory and
kernel-object use of budget, and threads; a parent's CPU and memory
include its children's, because that is how the kernel's accounts
cascade. It is read-only: the ctl caps are init's. The rows come from
`domain-list` through a new `domain-rows` command, and `DomainRec` grew
two appended fields for it, the parent's id (the tree) and the domain's
lifetime CPU cycles (a rate over any interval; the budget-period permille
it already carried only ticks for a domain with a CPU budget). The tab
strip is a new `tabs` widget over the toolkit's tab-strip painter (no
close glyphs; a click fires the list event shape with `col` = the tab's
index, and the runtime logs each tab's centre for a drill).

Who may see the ledger is the point. The unit asks for the `introspect`
grant, and a *session* init honours that grant only when the session
manager marked the session as an administrator's (a bit in the init's
argument, set from the same `admin` policy bit that makes the system
settings writable); for anyone else the grant is refused with a log line
and the tab says the System view needs an administrator's session. The
system init honours it as written, which is how the `activity` drill
reaches the tab. Found on the way: `mshl.toValue` given a pointer to an
array — a string literal such as `""` — went through `x.*` to the array
branch, which sliced it back to a pointer to an array, and so on at
runtime until the stack ran out; the pointer branch now coerces an array
pointer to a slice, and a test feeds it literals. (The first suspect, the
command's 30 KB of working arrays on the stack, moved to statics on the
way; a 256 KB user stack — 512 KB for the interpreter hosts since 2026-09-18 — does not leave a host command that much.)

**The arc's debt, paid (same day).** Seven things the arc left behind,
struck the same day. `DomainRec`'s cpu word is `cpu_budget` (limit and
partition only; the budget-period spend it carried read zero without a
budget, and `cpu_total` is the spend). A `cap_kind` syscall says what a
capability is, so mshrun's probe of slot 2 no longer takes an introspect
cap for a spawner and stages workers it cannot spawn; `workcmds` reads
the ledger through whichever it has. The `guishellro` drill opens
Activity as bob and reads the session init's refusal and the tab's
"needs an administrator's session". `appearance_changed` (above) makes
the work-area wait a backstop. HACKING says what a host command may put
on the stack. And the `nothing` arm that never matched: `null` was the
only spelling of the absent value the parser knew, so a `nothing` arm
was the *string* "nothing"; `nothing` is the absent literal in code now
(data files keep `null`), with a test. The dock's per-pill poll was a
stale comment, not a cost.

**Network settings, stage 1: interfaces (as built, 2026-09-17).** The
network service drove one NIC through module-level state — one device,
one MAC, one address per family, the gateway's MAC in two globals —
chosen at compile time by the unit's argument; a settings page had
nothing to ask and nothing to set, and a laptop's second NIC nowhere to
go. The service now drives every `device: net` it is given (the second
and later `optional: true`, so one unit file fits every machine) as an
interface table: queues, MAC, addresses with prefixes, gateways,
resolvers and a neighbour cache each, with the stack above shared.
Output is routed by prefix — on-link takes it, else the first gateway of
the family — and the next hop's MAC comes from the interface's cache,
asked for by ARP or neighbour solicitation on a miss (the frame is
dropped; the protocol above retries, which TCP's retransmit and DNS's
retry already do). A connection keeps the address it was made with. The
mode (slirp or cluster) is now the first interface's *default*; the
settings file, keyed by MAC, and the control endpoint configure the
rest: `iface_count`, `iface_status` for any view, `iface_configure` for
the control view alone, minted at start and handed to init with `ready`
like the compositor's, reached by `{ tag: net_control, unit: net,
control: true }` (a new cap tag, appended). In the language,
`net-ifaces` and `net-configure`. The `netconf` drill boots two NICs on
two user networks, configures the second statically over the control
endpoint, echoes on both segments and takes the second down.

Found on the way: the neighbour cache's "asked N ms ago" throttle
compared against a zero that meant "never", and at boot the millisecond
clock itself is under 500, so the first ARP was never sent and the
service waited for a reply that could not come — the sentinel is -1
now. A unit's script path is capped at 24 bytes and the drill's first
name was 25 (the archive lookup fails on the truncated name; the cap is
an old lesson, relearned). A script variable with a hyphen in its name
is a subtraction, and the formatter helpfully spaces it out. And a
destination on no link goes to the default gateway and fails slowly,
which is right; the drill's first draft expected a fast refusal.

**Network settings, stage 2: DHCP (as built, 2026-09-17).** Every
interface asks for a lease unless told otherwise, the first NIC's slirp
mode included — QEMU's user network serves DHCP and hands out 10.0.2.15
first, so every existing drill sees the address it always did while the
service now earns it. The client is the RFC 2131 half a host needs and
lives beside the interface table: DISCOVER broadcast from 0.0.0.0 with
the BROADCAST flag set (an interface with no address can hear a
broadcast answer; `ip4Input` also accepts the address being offered),
the first OFFER's address REQUESTed, the ACK's address, mask, router,
resolvers and lease applied; T1 renews by unicast, T2 rebinds by
broadcast, expiry takes the address away and starts over; backoff from
one second to sixteen, on the tick. Replies are picked off in the IP
input before the socket layer (UDP to port 68 is the interface's, not a
socket's) and requests are built raw, because the socket layer has no
interface to speak for and no address to speak from. The service waits
for the first interface's lease before serving (ten seconds at most),
which keeps the "resolve the gateways before anyone asks" promise the
slirp boot always had. A lease's resolvers come after the settings'
explicit ones, so the drills' `::1` (dnsd) still answers first. The
`netconf` drill sees both NICs leased at boot, replaces the second's
lease with a static address, takes it down, and leases it again.

**Network settings, stage 3: persisted, and in Settings (as built,
2026-09-17).** The last three stages of the arc landed as one, since
the persistence is only exercised by the page that writes it. The
system boot's network unit reads `conf/app/net.msh` over an optional
`conf` view (optional: a boot without a disk skips it), the drills' net
unit too; the session manager hands every GUI session the network
service's view, for the status, and an administrator's session the
control endpoint — the same admin bit that makes the system settings
writable — and Settings takes both as optional session caps, so the
same unit file serves alice and bob. Settings itself is tabbed now,
Personal, Displays and Network, over the `tabs` widget; the Displays
button became a tab and its preview flow follows the window as an
action. The Network tab lists the interfaces (`net-ifaces`, whose rows
carry list cells now), shows the selected one's MAC, lease and
resolvers, switches DHCP / Static with a second tab strip as a
segmented control, seeds the static fields from the live address
(field ids carry the interface index, so a new selection reseeds), and
Apply runs `net-configure` live then writes every interface's entry
with `sysconf-write`, synced. The `netconf` drill gained a disk and a
second run: the script writes the file the way Settings does and the
second boot brings net1 up static from it. The `guishell` drill applies
a static address as alice (the service reconfigures, `sysconf: saved
net`); `guishellro` checks bob has no Apply.

Three ceilings were hit on the way, each silent until made to speak.
The system init's user budget (64 MB) ran out once every GUI boot also
ran the network unit, refusing the next app's spawn (96 MB now). The
filesystem service's derived-view table (32) was not the one, but it
logs when full now (64). The kernel's table of shared-memory objects
(64, machine-wide: the scanout, a surface per window, a font and
locale buffer per GUI client, a buffer per view attach and per document
handoff, the network service's) was: a document handoff's buffer was
refused with a bare `no_space` and the Files window's note was the only
trace — the refusal is logged with the ledger and a one-time dump of
the holders now, the table is 128, and the byte account went to 128 MB
beside it. The refusal surfaced far from its cause through three
processes; the document handoff logs its reason now, the broker logs
each of its refusal points, and a list logs every click with the two
clocks and rows a double-click compares (that log found the click was
fine and the refusal was elsewhere). Also learned: a script's `echo`
inside a GUI `update` is discarded, so a diagnostic there says nothing;
log from the Zig command instead. And mshl gained `merge` — `$state |
merge { tab: 2 }` — because a state record with sixteen fields rebuilt
in every event arm overflowed the statement arena (1 MiB) before it
overflowed the reader — and doubling that arena grew every mshrun's
image past the smallest worker and unit budgets (4 MB), which refused
spawns across four drills; the smaller script was the fix, not the
bigger arena.

**Two NICs in the window, and a list that sizes to its rows (same
day).** The interactive desktop had no NIC at all (`-nic none`), so the
new Network tab said there were none; it boots with two now, net0 on
the cluster segment and net1 leased from QEMU's user network — and the
first such boot showed net1 `off`, since cluster mode configured only
the first NIC (any further one leases now, in either mode). Then the
tab showed one row: the interface list was 96px tall, one row plus a
header at 1×, and net1 sat behind a scrollbar nobody reads for a
two-row table. Lists take `auto: true` now — the box sizes itself to
its rows, `h` the most it may take — with measure and paint sharing
the rule so the layout reserves what is drawn; the guishell drills boot
two NICs and assert the list counts both.

**The tab bar is chrome (same day).** A tab strip inset like any
widget — a gap above it, a gap either side — read as a control inside
the page rather than the thing that picks the page. A `tabs` strip
that is the first child of the window's root column with `bar: true`
is painted by the frame now: flush under the titlebar, edge to edge,
a rule beneath, and the padded body (the selected page) begins below
it. Settings uses it. The strip stays outside the body's scroll
viewport, so it never scrolls away, and it is still the first
focusable, so a drill's Tab order did not move; measure and paint
both account for its height. The body is the root record with its
first child dropped, built in place for the render (a record is two
slices, so no allocation).

**Quit before Force Quit (same day).** A task manager that can only
kill is a blunt one: an editor with unsaved work deserves to be asked.
The compositor gained `close_titled`: the window with that title has its
owner handed the `close_window` key — the one the red dot and Cmd-W
already send, through the menu-key slot `pumpFocus` delivers from — and
the app decides what happens next (the editor prompts, a plain window
ends). Only the display-control badge may ask, so Activity holds the
session's `display_control` cap like the bar and the dock; a trusted
surface is never asked, and a window with a key already queued answers
busy. The `quit-window TITLE` command is the mshl face of it, and
Activity's Quit button asks by the unit's window title, enabled only for
a running unit that has one; Force Quit stays, with its confirm row, for
what will not go. The `activity` drill now quits Alpha, which closes
itself, and force-quits Beta; both drill windows carry an `app:` record
for their titles.

**Per-unit history (same day).** The last of the follow-ons: a History
column in the Session table, a sparkline of each unit's last sixty CPU
readings. The history is the app's to keep — `unit-rows` holds a ring
per unit name between calls, so a restarted unit keeps its line — and
the list widget draws any cell that is a list of numbers as a sparkline
(one bar per permille sample on the row's ground, newest at the right,
the danger colour past 80%), which is the whole of the toolkit change.
Sorting the column sorts by CPU.

**Shut down and restart (as built, 2026-09-16).** The system menu had
Log Out and no way to end the machine; the machine also had none — an
interactive boot powered off only when its app exited, and a root task
whose init died restarted it. Now the menu reads Applications… | About,
Settings… | Log Out, Restart, Shut Down (declarative bar items accept
`"-"` as a rule between groups), and the last two are one request that
climbs the tree it lives in. The bar runs `power "shutdown"|"restart"`,
a `workcmds` command over the session's own init front channel;
`InitRequest.power` makes *any* init reply `powering`, revoke its units
and exit with a power code (241 off, 242 restart — above every drill's
own codes). The session init's exit code reaches the session manager,
which forwards the same request to its init through the `init: self`
give it now holds; the system init does the same and exits; the root
task, which used to restart a dying init once before giving up, passes
a power code straight up; and the kernel answers root's exit — PSCI
SYSTEM_OFF, or SYSTEM_RESET through the new `arch.power.systemReset`
(0xCF9 on the x86_64 port). A drill's harness accepts the power-off code
as a clean end and turns a restart into a reset, which the runner's
-no-reboot makes an exit; the `power` and `restart` drills choose each
item from the menu by label (the bar now logs every popup item's row).
Found on the way, twice: the first run rebooted straight back to the
greeter — root revived init — and, before that, the popup's rows below
the bar's height painted black, because the popup painter retargeted
the frame's pixels and size but kept the bar's clip; `wf.retarget`
moves the clip with them and restores all three together.

**A failed resize is recoverable (2026-09-17).** `recreateFocused` left
the old surface valid on failure but not the geometry: the caller had
already written the new `win_*`, so a client that painted again indexed
past the buffer it kept, and the terminal's answer was to exit the
user's shell on a transient shm refusal at 1920×1200. The frame now
remembers the live surface's geometry when it maps it and puts `win_*`
back to it when a recreate fails (a maximize flip is undone too, and an
output change re-clamps the kept surface onto the new output), so
`.resize_failed` means "repaint" everywhere: the terminal, the chooser
and the mshl runtime keep their windows and say so in the log; the
editor lost its hand-rolled restore. The terminal also forgets a
gesture in flight on an output change or a focus loss, since the
release it was waiting for will never come.

**Typed keys during a paste (2026-09-17).** A paste larger than the 4 KiB
key ring drained into it at every turn of the serve loop, so a key typed
meanwhile — or a whole arrow sequence — found no room and vanished
without a word. The drain now leaves 32 bytes of headroom for typed
input (the paste waits for the shell; the keystroke must not), and a
key the ring still cannot take is counted and logged once per burst.

**Compositor bookkeeping after a review (2026-09-17).** Four small
things a read-through of `gpusvc.zig` turned up, fixed together. A mode
switch emptied every surface's pending-event queue but left
`pointer_capture` and `hover_surface` pointing at the old layout, so a
drag that straddled the switch kept delivering to a window that had
moved; both now reset with the queues and the next pointer event starts
afresh. A client that crashed while a menu had raised the titleless bar
over it left focus stranded on the bar (the bar's later `menu_restore` is
refused because the menu token moved on), until the user clicked;
`reapClient` now hands focus to the topmost application whenever the
survivor it finds focused is titleless untrusted chrome. The cursor's
one-pixel writer indexed the backing by `fb_w` while every other writer
uses `fb_stride`; they agree today (stride is width × 4) and now cannot
disagree. And the cursor's resting position was a literal centre of a
1280×1024 scanout; it is now centred on whatever scanout boots.

**Minimize and restore (as built, 2026-09-10).** The amber traffic-light
was a stub since stage 1 (it logged "minimize (not yet)"); it now hides the
window, and the app's dock pill brings it back. A minimized window is not
destroyed — it stops compositing but keeps its buffer and its process — so
minimize is a new compositor state, not a teardown. The compositor gained
three requests. `set_visible { surface, visible }` (owner-only) toggles a
surface's `hidden` flag: hiding drops focus to the topmost *visible*
surface and recomposits (the window's area returns to the ground); showing
raises and refocuses it. `set_title { surface, a, b }` (owner-only) names a
surface with up to 16 bytes, sent once right after `create_surface`, so a
window can be found again by name. `restore_titled { a, b }` finds the
surface with that title, shows + raises + focuses it, and **wakes its
owner** — a new `kind` 3 input event delivered to the owner's parked
reader — so the app clears its minimized state and repaints. `hidden`
surfaces are skipped everywhere they must be: compositing, `focusTopmost`,
and the pointer hit-test.

The window runtime wires it to the traffic-light: the amber dot sends
`set_visible false`, sets a local `minimized` flag, and keeps looping
(ignoring ticks while hidden — nothing is on screen to update); a `kind` 3
restore event clears the flag and re-renders. The dock is the restore
trigger. `restore_titled` is *not* owner-gated — any display client may
ask, but it only shows and focuses an existing surface, never creates or
hides one, so it cannot spy — which lets the dock, a different process,
restore an app it does not own. A new `restore-window TITLE` mshl command
sends it (over the shared display cap) and returns `ok`/error; the dock's
`update` is now `match (restore-window $ev.title) { ok _ => …; _ => launch
$ev.unit }`, so a pill click restores a running window (unhiding a
minimized one, or just raising a visible one) and falls back to launching
when nothing by that title is up. The pill's title is therefore the window
title the compositor keys on, so the two must match — the settings window
is titled "Settings" to match its pill (it was "moss settings"). The
runtime's per-click log went from "dock: launch" to the neutral "dock:
activate", since a click no longer always launches.

The `guishell` drill exercises the round trip: after the demo window opens
it clicks the amber dot (the runtime logs the traffic-light centres, like
it logs widgets, so the click is exact), confirms `gui: minimized`, clicks
the Demo pill again, and confirms `gui: restored` with no new `gui: ready`
— the running window came back rather than a fresh one launching. One
subtlety worth keeping: because the retained buffer is what reappears, a
restore needs no cooperation from the app for the *pixels* — the wake event
is for the app to resume its own logic (a clock that paused while hidden),
not to redraw. Owed next: a wallpaper (the ground is a solid fill).

**The pill as a switch, and pills for what runs (as built, 2026-09-24).**
Two things the user expected of the dock. A pill's click on a running
app *toggles* its window now — `toggle_titled`: hidden, it comes back
as a restore; in front, it hides (the owner hears a `kind` 5 and parks
as after the amber dot); behind others, it comes forward. "In front"
is the frontmost visible titled window, not the focused one — the
click itself focused and raised the dock, which is titleless. And an
app that is not on the dock gets a pill while it runs: the dock's
view is `(apps | where dock) + (apps | where running | where dock ==
false)`, so Activity from the launcher adds a seventh pill on the next
tick and it goes when the app exits — the same live poll of init's
catalog the running dot uses, no dock state. The `guishell` drill
hides and restores the demo through its pill, then launches Activity,
counts seven pills, toggles it through the new one, closes it and
counts six. Four things the gate found on the way. The first hide
never reached the demo: `wakeReader` handed an event only to a
*parked* reader and dropped it otherwise, and the app had just
re-rendered for its focus change — a wake with nobody parked is kept
on the surface (`wake_kind`) and delivered by `pumpFocus` on the next
park, like `output_dirty`. Then the dock-pill-click flake itself, a
drill a gate since 2026-09-17, showed its log one more time — the
compositor raised the dock on the press, the dock never logged the
click — and with the pieces in hand it read at once: a pointer event
for a busy surface is queued on it (`pendPush`), and the queue was
flushed only from the pointer path, never when the owner *parked*, so
a click landing in the dock's once-a-second tick render waited for
the mouse to move again, which a QMP drill never does. `next_input`
flushes now — after the keys, not before: the first version put a
queued click ahead of letters typed before it, and the console drill's
Filter fired on "fo". Nine drills in a row under load where one in
eighty had failed — and then one more failure with the same log two
gates later, so that was a hole but not the only one. The dock fires
on a press it believes follows a release (`ptr_down`), so a release
lost anywhere disarms the next click; the per-surface queue holds
eight and drops the oldest on overflow. The compositor now logs a
press it had to queue and every queued event it flushes, and the dock
a press it ignored for a held button: the next occurrence names its
cause. It did not need to: a review pass the same evening read it off
the code. The dock and the top bar recreate their surface on a font or
output change; `destroySurface` clears the surface's record, pending
pointer queue included — a release queued while the dock was busy
launching goes with it — and the dock's `ptr_down` stayed true, so
every press after was "the button still held" and no click. Both
flaking drills change the font scale. The chrome resets `ptr_down`
when it recreates its surface now; the park-time flush, which turned
out to be a no-op (`dispatchPointer` already flushed first and last),
is gone. "In front" was first "the topmost
titled window", which hid Settings under a terminal that had not named
itself yet; it is the topmost surface that is neither chrome (the two
struts) nor a dialog. And two drills clicked a pill to *give a window
focus* — after a dock restart, after an editor closed — which a toggle
now hides: one waits on the top bar's word instead, and for the other
the compositor hands focus back when a surface that holds it declares
itself a strut, since chrome never keeps the keyboard.

**A review pass (2026-09-24).** Three reviewers over the day's diff,
findings verified against the code before any was acted on. Fixed:
adoption-agency clones shared one attribute list with the element they
were remade from (`setAttr` on one rewrote the other) — a copy per
clone; `layout.in_progress` dangled across a navigation into the OOM
handler — cleared on success and at the arena reset; `toggle_titled`
let any client hide any window — the control badge only, and a hidden
window takes its dialog with it; a raise from behind woke the owner
with a "restored"; the editor did not know `kind` 5; a POST was re-sent
after a stall on a parked connection (the server may have taken it) —
only a GET retries after a stall; the queue folding scanned past loads
and resizes; a dead page kept its parked socket; a find scrolled without
an idle to follow; a scroll to a fractional offset blitted rows a
half-pixel from the band. Made quick: the hover hit test was a pass
over all fragments per inline box (10⁸ compares a mouse move on a long
article) — one pass over fragments now; the glyph cache was a 512-entry
list scanned per glyph and cleared whole when full, which an article's
few sizes of two faces filled every scroll — an open-addressed table of
4096; a text run stops rasterizing past the clip's right edge; a line
outside the clip band paints nothing; the width caches are chunked like
the lists they index; one idle fetches four pictures and asks for
another. Tidied: one title lookup and one "show window" for restore,
toggle and close; one `windowByTitle` for the two mshl commands;
`DoubleClick` over `MultiClick`; the dock reads the catalog once per
render; comments that had drifted onto the wrong declarations. Left as
noted: the host holds its lock through a TLS handshake (the GUI thread
spins meanwhile) — a real seam to open next.

**The page that went grey as it scrolled (2026-09-24).** The user
scrolled the Persona article and most of the page turned the page's
background grey, one band of content at the bottom. The host could not
show it (`WEBSHOT_SCROLL` paints a band the same way and looked the
same before and after), so the target did, a screendump after one
wheel notch: the rows the scroll had moved were blank, the band right.
The painter's first act is the canvas's background, `fillAll` — which
ignores the clip; a band repaint painted the whole viewport grey and
then content inside the band. Every scroll since the band repaint
landed did this; the earlier scroll tests read timings, not pixels.
A `fillRect` over the canvas (the toolkit clips it) and a unit test
that paints under a clip into a canvas of sentinel pixels and expects
them untouched. *Lesson (again):* look at the screendump — a scroll
that is fast and wrong reads as fast.

**The infobox that spilled its box (2026-09-24).** The user's Firefox
beside ours: an article's infobox drew its border at 22em and laid its
cells out 100 px wider, the title bar, picture and caption past the
right edge. Two table rules were missing. A replaced box limited by a
percentage — `img { max-width: 100% }`, the web's way of letting a
picture shrink to its column — contributes no minimum width of its
own, so a 330px picture no longer forces a 22em table's columns past
it; and a table specified narrower than its columns' minimums widens
its own box to them (and overflows its container, as browsers let it)
instead of drawing a border its cells spill past. Both have unit
tests. What is left is honest: the same infobox holds a route map
that Firefox collapses through
`.client-js .collapsible.collapsed > tbody > tr:not(:first-child)`,
a rule that applies only once MediaWiki's script swaps the document's
`client-nojs` class for `client-js` — we run no script yet, so we
render the no-JS page, map expanded, box widened to hold it. That gap
is the JavaScript stage's. `webshot` gained `WEBSHOT_TABLE=box`
(every cell's min and max and the columns') and `WEBSHOT_SUB=box`
(a subtree), and its dump prints a box's `min-width`, `max-width`,
`white-space` and text.

**Maximize (as built, 2026-09-10).** The green traffic-light, a stub since
stage 1, now maximizes the window to fill the work area — full width, from
just below the top bar's strut down to just above the dock — and a second
press restores it to its previous geometry (the runtime remembers it).
moss surfaces are fixed-size at create, so a resize is a destroy + recreate
of the surface at the new geometry — which the runtime already does for
close/open, so maximize reuses `closeSurface` + `openSurface`; the recreated
surface re-takes focus and the front, and the title is re-set. The work
area is computed the same way the dock sizes itself (`dockHeight`, from the
UI font role and paddings at the current scale, so it matches the real
dock), and the maximized window stops above it so the dock stays visible.
The runtime re-logs the traffic-light centres after the resize (they move
with the window) so a host can find the green dot again to restore; the
`guishell` drill maximizes the demo window, confirms `gui: maximized`, then
clicks the dot at its new position and confirms `gui: unmaximized`.

**Window snapping (as built, 2026-09-11).** Flinging a window's titlebar to
a screen edge tiles it: the left edge fills the left half of the work area,
the right edge the right half, the top maximizes — the Aero-Snap / macOS
gesture. It rides the existing drag: on release the runtime takes the
cursor's scanout position (the window origin plus the release point within
it — valid throughout a drag, since the window brackets the cursor even when
its own motion clamps at an edge) and, if it lands in an edge band
(`snap_edge`, 24 px), resizes to that region. The resize is the same
destroy + recreate maximize uses, and it reuses maximize's saved-geometry
slot: a snap remembers the floating geometry (only when coming *from*
floating, so re-snapping between halves keeps the original), and the green
traffic-light un-snaps back to it. A trusted (login) window never snaps, and
a release in mid-screen still just moves the window. The `desktop` drill
drags a window to the left, right, and top edges and confirms
`gui: snapped left`, `gui: snapped right`, and `gui: maximized`.

**Three frame seams closed (2026-09-17).** The chrome's half of the
application-menu protocol — reading the active menu and its title,
invoking an item, handing focus back — sat in the window frame beside an
application's own half (`setMenuProfile`), although only the top bar and
the launcher call it and the invoke/restore requests need the
`display_control` grant no ordinary window holds. It is `user/menuctl.zig`
now; the frame keeps what every window needs. The windowed terminal mapped
fontsvc's coverage atlas a second time for its grid, next to the frame's
mapping of the same pages for the title (two mapping windows, and two
places that could disagree about its width); `wf.atlasView()` lends the
frame's mapping, and the console terminal, which has no frame, still maps
its own. And there were three double-click windows — the titlebar's 400
ms in cycles, the editor's 333 ms in cycles, the toolkit's 500 ms — for
one gesture; `usys.nowMs()` is the one clock, and
`ui.pointer.double_click_ms` the one window, everywhere.

**A shared window frame (as built, 2026-09-11).** All of the above — the
titlebar and its traffic-light dots, dragging, edge-snapping, minimize /
maximize, focus dimming — plus the surface lifecycle (create / commit /
move / resize / destroy) and the drawing primitives and system font that
paint them, now live in `user/windowframe.zig`, not inside the mshl GUI
runtime. It is module state, not a struct, because a process drives one
window at a time (a transient popup swaps the buffer in place), matching
how the runtime was already written. A client draws only its CONTENT into
`contentRect()` (the area below the titlebar) and routes pointer events
through `onPointer(ev, title)`, which returns what the frame did — `.content`
(a press for the client to hit-test), `.close`, `.minimized`, `.moved`,
`.resized(zone)` — the frame having already done any surface move or
destroy+recreate itself. `guicmds` is the frame's first client (its content
is a widget tree); the terminal is the second (its content is a glyph grid),
so the two share one implementation of the chrome rather than duplicating
the drag/snap/focus logic. Pure refactor: every GUI drill passed unchanged.

**A windowed terminal (as built, 2026-09-11).** `user/term.zig` gained a
third mode (arg 2, beside full-screen arg 0 and the screendump demo arg 1):
it opens a surface through the shared window frame and renders its glyph
grid into `contentRect()` rather than the whole scanout. The grid drawing
gained an offset+extent (`gox`/`goy`/`grid_w`/`grid_h`) so every cell, the
cursor block, clear and scroll address the content area under the titlebar;
scroll became a rectangular per-row copy. The main loop handles the frame's
pointer/focus/repaint events alongside console requests: a `.close` or a failed
resize ends the process, `.resized` re-lays-the-grid and repaints, a
compositor repaint or focus-change event redraws the chrome. It serves the
same `ConsReq` (write/read) a shell already speaks, so the windowed terminal
is wired like the serial and graphical-seat shells — `console = unit
gui-term` — and needs no shell change; the standalone `terminal` drill
(profile `terminal`, units `gui-tshell` + `gui-term`) types a command and
`exit`, and the desktop dock gained a Terminal pill that launches the
session's own `terminal` unit (`conf/sessiongui/terminal.msh` + `sterm.msh`,
a full msh in a window on the user's home). *Lesson (paid for twice):* the
check runner was **sequential** then — one QEMU at a time — so a drill
that hung was never starved by "concurrent" drills; there was no
contention to blame (since 2026-09-16 the runner runs several at once —
see "The runner runs drills in parallel" below — and `-Djobs=1` is how to
take contention off the table before reading a hang). When `guishellro` hung after adding the Terminal pill, the honest read was
the kernel dump (all threads idle, root never `.dying`) and the trace ring,
not a starvation story — and the hang turned out to be a **stale marc
archive** during active editing (the pill referenced a session unit the
packed archive did not yet carry). A rebuilt tree is green; the earlier
"raise the watchdog / widen the timeouts" reflex was reverted, because the
watchdog was never the problem.

**Window lifetime (2026-09-12).** Windowed input no longer waits inside a
shell `ConsReq.read`. A reader thread relays compositor events through an
acknowledged mailbox and a bound notification; the main thread alone owns
GUI state and rendering. Console reads defer their reply token until a
queued byte is available. Close, move, selection, scrollback and repaint
therefore keep working while the shell runs a command or after it exits.
The bounded 4 KiB keyboard queue does not block window events. The desktop
drill exits msh, waits for its running indicator to clear, closes the
remaining terminal window and then opens Files.
The Files/list drills wait for a complete geometry log line before parsing;
`gui: ready` precedes widget diagnostics and is not a geometry barrier.

**Scrollback and a real text model (as built, 2026-09-11).** Stage 1's
terminal drew glyphs straight to pixels — it kept no text, and rendered a
shell's escape sequences (`\r`, `\x1b[C/D/K/J/H`) as garbage boxes. Stage 2
replaced that with a MODEL: a fixed ring of logical lines (the text between
hard newlines) plus the active line a shell's line editor rewrites in place,
and a small VT parser that folds those escapes into edits of the model
(cursor left/right, erase-to-EOL, erase-screen, home). A renderer soft-wraps
the model to the current column count and paints only the visible viewport,
drawing the cursor from the active line's column. Two payoffs fall out of a
width-independent model: SCROLLBACK is just keeping old lines plus a view
offset — inputsvc now maps Page Up/Down to two private control bytes
(`0x1e`/`0x1f`) the terminal intercepts (they never reach the shell), paging
the viewport and snapping back to the bottom when a key is typed; and REFLOW
(Stage 3, below) is a re-render at the new width, never a pixel reflow. The
active line's cursor is tracked as a logical column, so `\x1b[nD` lands the
cursor correctly even across a soft wrap — better than a real terminal for
the width-agnostic editor. The `terminal` drill fills past the viewport,
pages to the top (`term: scroll at-top`) and back to following
(`term: scroll following`). The full-screen console seat (the graphical
login shell) shares the model, so it gained scrollback too.

**Resize reflow (as built, 2026-09-11).** Because the model is
width-independent, reflow is not a pixel operation: when the window resizes
(the green maximize dot, or an edge snap), the frame recreates the surface
and the terminal re-fits the grid and re-renders the same logical lines at
the new column count — long lines re-wrap, short lines un-wrap, and the
scrollback survives intact (the `terminal` drill maximizes and pages back to
the top to prove it). No `ConsReq` size event was added: nothing adapts its
output to the terminal width — `msh`'s table renderer sizes columns from
content, and its line editor is width-agnostic (the terminal tracks the
cursor as a logical column, so editing stays correct across a wrap without
the editor knowing the width). A size event is the right hook the day a
width-aware program (a pager, a columnated `ls`) arrives; until then it
would be an API with no caller.

**A clipboard and copy/paste (as built, 2026-09-11).** Copy/paste needs
shared state between apps, so it is a service reached as a capability —
`clipsvc`, the same shape as fontsvc/localesvc: a client `register`s for a
badged channel, attaches its own byte buffer, then `set`s the one clipboard
value from it or `get`s it back. clipsvc holds pure state (no caps of its
own); it is lazy and init-supervised, pulled up by whoever holds the `clip`
give. It is instantiated **per session** (a `conf/sessiongui/clipsvc.msh`
beside the system one), so a copy is private to a user's session rather than
leaking across users. The terminal is its first client. Selection is a mouse
drag over the grid, tracked in MODEL coordinates (logical line + byte
offset) so it survives scrolling and reflow; releasing the drag copies the
selected text (lines joined by `\n`) to the clipboard, and a **middle-click
pastes** — the classic X11 gesture, chosen because inputsvc delivers keys as
single bytes with no Ctrl modifier, so Ctrl-Shift-V is not available. A
paste is queued and drained one byte per `read`, exactly as if typed (and
snaps the view to the bottom). Content pointer events route separately from
the frame's: the terminal owns a drag that starts in the grid (selection)
and hands the frame a drag that starts in the titlebar (move/snap/dots),
each keeping its owner until the button releases — because `windowframe`'s
`onPointer` only surfaces the initial content press, not the moves and
releases a selection needs. The drill drag-selects the banner line,
middle-clicks to paste it, and checks the pasted byte count equals the
copied one.

**A higher-resolution scanout — 1280×1024 (as built, 2026-09-10).** The
scanout grew from 1024×768 to 1280×1024 for more desktop room. The size
lives in two constants — gpusvc's `fb_w`/`fb_h` (the resource it creates and
the backing it allocates) and the runtime's `scanout_w`/`scanout_h` (window
layout) — plus the `run-gui` device's `xres`/`yres`; the drills' screendump
asserts are mostly relative (`img.w/2`, or a fixed app-window position), and
the pointer/click helpers convert scanout→tablet through named `scanout_w`/
`scanout_h`, so they followed. Three limits had to move with it, all paid
for on the first run: a full-scanout surface is now 1280 pages, so
`ipc.shm_max_pages` went 768→1280 and the global `shm_account` 16→64 MB (a
maximized window is ~5 MB, and several surfaces plus the font atlas share
that pool); and — the subtle one — the framebuffer's scatter-gather backing
is one address-space mapping per chunk, and at the old 16-page `dma_alloc`
cap 1280 pages meant 80 chunks, past a domain's `max_mappings` (64), so the
compositor ran out of mapping windows before it could map its keyboard and
surfaces. Raising the `dma_alloc` per-call cap to 64 pages makes the
framebuffer 20 chunks (20 mappings), well clear of the cap with room for
surfaces — bigger DMA chunks, not a bigger mapping table.

**Cascading overlapping windows (as built, 2026-09-11).** Every GUI app
that does not name an `at:` opens where the runtime centres it — so the file
explorer and the settings window both asked for the same spot, and the
second landed within a dozen pixels of the first, all but hiding it. It read
as "only one window opens at a time" (both were up; one sat squarely behind
the other). The fix is a **cascade** in the compositor: when a client sets
`gpu_place_cascade` on `create_surface`, `cascadePlace` nudges the origin by
28px steps off any visible surface it would land right on top of, stopping
before it runs off the scanout. The client owns window position (it drives
`create_surface` and, on a drag, `move_surface`), so the compositor cannot
silently move a window without desyncing the client's hit-testing — the
`created` reply now carries the origin it actually placed the window at, and
the runtime adopts it as its `win_x`/`win_y`. The flag is opt-in: only
movable app windows set it (they adopt the reply), while menus and the
single-window test clients place exactly. A full-scanout window never
cascades (the off-scanout guard stops it at once), so maximise still fills.
Windows the client places at distinct spots — the desktop drill's Alpha and
Beta — are far apart and never trigger it. The `cascade` drill is the guard:
two windows both open centred and it confirms they land at least a titlebar
apart, then closes both by their traffic-light dots.

**A busy client must not wedge the pointer ring (as built, 2026-09-11).**
Opening one app, then a second from the dock, would leave the second never
launching — no window, no running dot — on real hardware, though every
drill launched several apps fine. The cause was the pointer dispatch's
"leave the undeliverable event at the ring's head until the client
re-parks" rule. When you click a dock pill, the dock is handed the press,
then blocks for tens of milliseconds in the `launch` (init spawns and wires
a whole domain) with no reader parked. The click's *release* arrives during
that window, cannot be delivered, and pins the head of the 64-slot ring —
so nothing drains. A real mouse pours a steady stream of motion events into
the ring while it travels to the next pill (a high-poll mouse easily fills
64 slots in those milliseconds), and `ptrRingPush` drops on a full ring —
so the *next* click's button event is silently lost. QMP could never
reproduce it: the monitor delivers input far too slowly to fill the ring
inside a launch, so the harness always saw the release drain and the next
click land. The fix drains the ring unconditionally and, when a client has
no reader, queues the event on the target surface (a small per-surface FIFO
that coalesces consecutive moves but keeps every button transition),
delivering one per re-park. The ring can no longer wedge or overflow, so no
click is dropped; a busy client still catches up to the whole gesture — a
whole press-then-release that lands while it launches still arrives in
order — the moment it parks again. Raising and focusing on a press are the
compositor's own bookkeeping, so they now happen immediately, before the
per-client delivery, whether or not the client is ready.

**The dock clears a pill when its app exits (as built, 2026-09-10).** Stage
3 left *running* as dock state set at launch and never cleared — the dock
had no signal that a launched app had gone. Rather than teach the dock to
watch each app's domain (a cap it does not hold), the pill's dot is now
*polled live* against init's own truth. A new `unit-up NAME` mshl command
(`user/workcmds.zig`, reachable from a program that holds init's front
channel) asks init for its unit list — the same `list` request `svc`
renders — and reads that unit's `up` bit; init already reports a unit whose
domain has died as down, so this is the honest "is the app still running".
(Until 2026-09-17 the `list` and `apps` queries read liveness differently
— `list` counted a dying domain as up and `apps` as down, so the dock's
dot and the launcher could disagree for a beat; one `liveUp` now answers
both: up means the domain is alive, and a stat that fails is down. The
same pass made the unit-table cap loud everywhere: a session unit past
`max_units` was dropped silently where the system loader logged it.)
The dock's `view` calls `unit-up` per pill and a `tick: 200` re-renders
every second (the same clock-refresh path the top bar uses; 200 ms until
2026-09-16, when the per-poll shared-buffer churn was found), so the dot
lights when the app comes up and clears on its own when it exits — no
teardown signal has to reach the dock, and it is correct across a crash as
much as a clean exit. The dock's `update` no longer threads any *running*
state; it is derived, not remembered. `renderDock` logs a pill's state only
when it flips (`dock: running <unit>=<bool>`), so the change is observable
without spamming every tick; the `guishell` drill launches the demo (the
dot lights), then closes it and confirms the dot clears.

**Refresh fairness (2026-09-12).** Consuming a compositor input reply keeps
its reader's tick subscription; only disconnect or an ordinary untimed
read removes it. Previously every pointer/key event removed the reader
and could disarm/restart the shared timer, postponing the dock refresh.
Ticks that arrive while a client is rendering coalesce into one pending
tick. Due refresh and queued input alternate, so neither continuous input
nor slow rendering can starve the other. The reader drill checks a tick
survives a gap with no parked read; guishell closes Demo while continuously
moving over the dock and requires its indicator to clear without another
click. Minimized windows remain running and retain their indicators.

**A subtler focus cue — dimmed chrome (as built, 2026-09-10).** The focus
cue had been the compositor painting a thick yellow border around the
focused surface (stage 5). It read as loud and web-like on the composed
desktop, so it is replaced by the macOS convention: the focused window
shows full-colour chrome (red/amber/green traffic lights, a crisp title);
an unfocused window dims its own — the dots go a uniform grey, the title
muted. The border is gone entirely. Because a window draws its own chrome
(the compositor owns focus), the compositor must tell a window when its
focus changes: a new `kind` 4 input event (arg 1 = focused, 0 = not),
delivered by `pumpFocus` to the owner's parked reader whenever the focused
surface changes — a click, a new window, a minimize, a restore, or a Tab
switch. `pumpFocus` runs after every request and after the input doorbell,
diffing each surface's real focus against what its owner was last told
(`Surface.notified_focus`, seeded true to match a client's assumption that
a fresh window is focused, so a window that opens *behind* the focus is the
one told to dim). A window busy at the instant focus changes has no parked
reader; its state stays pending and is flushed the moment it re-parks. The
window runtime tracks `win_focused` and redraws its titlebar accordingly;
the `desktop` drill (two real windows) asserts the one losing focus logs
`gui: unfocused`, and the `focus` drill keeps proving the routing itself
(its plain solid-colour windows have no chrome to dim, so its old
border-pixel screendump assertion is retired). Raw input clients that only
want keystrokes (`focuscli`, `readercli`, `trustcli`) now filter to `kind`
0, since the compositor delivers ticks, restores, and focus changes on the
same channel — a keystroke is no longer the only thing a `next_input` can
return.

### The UI toolkit: lib/ui (as built, 2026-09-16)

The GUI's pure logic is a library now, `lib/ui`, with the same standing as
`lib/mshl` or `lib/font`: allocation-free, freestanding-safe, host-tested
by `zig build test`, imported by every graphical program as
`@import("mosslib").ui`. It holds what a widget *is* rather than how it is
painted: geometry and the spacing/control tokens (`geometry`), the greedy
row flow and drift-free proportional tracks a view is laid out with
(`flow`), pixel scroll state with focus reveal (`scroll`), double-click
timing (`pointer`), the bounded single-line text editor with its undo
history (`text`), tab-strip and breadcrumb layout models (`tabs`,
`breadcrumbs`), application search scoring (`search`), the icon catalog
with its compile-time SVG decoder and distance-field rasterizer (`icons`,
`iconpath`, the vendored Phosphor and Moss artwork beside them), and the
rounded window shape the compositor and the frame must agree on (`shape`).

Where the line is drawn, and why. Before this, all of it lived in
`shared/`, the wire-contract module, because that was the one place both
a program and a host test could import — and a review found `shared/`
turning into a toolkit: single-consumer layout code in the ABI, every
mshrun paying for icon path data, the net drill's budget raised to fit.
`lib/` cannot import `shared/` (nor the reverse): both are leaf modules,
which is what makes them compile identically everywhere. So the toolkit
must not know the wire. Key *bytes* are wire — inputsvc, the compositor
and every application agree on `shared/keyboard.zig` — so the text editor
takes a semantic `text.Command` (`.home`, `.select_word_left`,
`.kill_to_end`, `.{ .insert = 'a' }` …) and the one place that owns the
keyboard, `user/textkeys.zig` (since 2026-10-09; `user/widgets.zig`
before, and still the chrome's binding), maps bytes to commands, Emacs
control codes included — for the chrome's fields and a web page's alike. Menu profiles and their enabled-bit masks are wire with the
compositor; display modes are wire with the kernel; both stay in
`shared/`. App manifests name icons by catalog name: the wire record
(`shared/apps.zig`) checks only that a name is present, and init checks it
against the catalog it can see through `lib/ui`. Painting stays the
frame's: `user/windowframe.zig` owns the surface, the glyph metrics from
fontsvc and the palette; `user/widgets.zig` and `user/tabstrip.zig` are
the user-side binding that draws the toolkit's rectangles with the
frame's brushes. The frame's `Rect` *is* the toolkit's.

**Stage 2, the canvas (same day).** Painting is toolkit work too now.
`canvas.Canvas` is XRGB pixels with a clip rectangle and a vertical
scroll translation, and the primitives (`fillRect`, `fillRoundRect` with
feathered corners, `fillDot`, `panel`, `strokeRect`, `blend`) that were
the frame's — moved verbatim, so every pixel the desktop drills compare
is unchanged. `typeface.Typeface` is what a painter may ask of text: a
vtable of measure, metrics (line, ascent) and draw; the frame implements
it over fontsvc's glyph runs and its shared atlas (with the bitmap
fallback), and `typeface.Fixed` implements it over 8×16 cells for the
host, so a test can find ink where a label was painted. `palette` is
the semantic token set and its resolver, with a test that every one of
the eight theme/contrast/colour combinations keeps ink legible on its
ground. `paint` holds the widget painters — `button`, `field`,
`tabStrip`/`tabStripHit`, `controlHeight` — as functions of a `Brush`
(canvas, typeface, palette, icon cache, icon size) and a model, with
pixel tests: a primary button's fill, edge and rounded corner; a
disabled button's muted ink; a focus ring's colour and thickness; a
field's inverted selection and caret; the strip's underline and close
target. `icons.Cache` is the per-size mask cache that used to be the
frame's.

The frame kept what is genuinely its own: the surface, the glyph atlas,
the chrome, and — deliberately — its pixel pointer, size, clip and
offset as plain variables, because popups (the menu bar's, the
launcher's) retarget them to paint into another surface. `wf.cv()`
builds a `Canvas` over that state per use, the old primitive names
forward to it, and `wf.brush()` hands a painter everything at once.
`user/widgets.zig` and `user/tabstrip.zig` shrank to bindings: a
`Button.draw` is `ui.paint.button(wf.brush(), …)`. One trick in the
typeface: fontsvc's glyph blits go through the frame's `blendPx`, so
`faceDraw` swaps the painter's canvas in as the frame's target state
for the call and restores it — the frame paints into whatever canvas a
painter holds.

**Struts: the work area is one published fact (2026-09-16).** Every
process used to rebuild the desktop work area — what a maximized or
snapped window fills, where a new window is centred — from its own
font snapshot: the frame's `workArea` hard-coded a 34 px top strut plus
the bar's private padding, `guicmds`' `sizeToContent` did the sum
again with different margins, `snapZoneAt` used the constant, and the
dock's height was derived in two places. Four copies of one guess, and
they disagreed with the real bars after a font-scale change (a
maximize then overlapped the dock until the window was reopened) and
at large text (the snap band sat above the bar's real bottom). Now the
bar and the dock declare the edge they reserve to the compositor
(`set_strut` over the seat's control endpoint, re-declared whenever
they resize; a strut dies with its surface), and `work_area` answers
the area between them. The frame's `workArea()` is that query, with
the whole scanout as the answer when there is no bar; the constants
and the dock-height helper left the frame for guidock.zig, the one
file that lays the dock out (since 2026-10-09; they sat in guicmds
for a while). The first full gate found the one ordering this creates:
the bar re-declares its strut a tick after its metrics change, and
Settings reopening itself right after a font Apply centred against the
old strut, so its position drifted by a few pixels across a scale round
trip. The bar and the dock are the same runtime as the window, so
`sizeToContent` knows what they will declare and waits for the
compositor's answer to match before placing; the compositor logs every
strut change. The wait is a backstop since 2026-09-17: a font push
(`sessionfont`) now asks the compositor for `appearance_changed`, which
wakes every parked reader with a tick, so the bar and the dock re-read
their metrics and re-declare within the round trip instead of on their
own next tick (the dock's is a second away — a loaded parallel gate once
exceeded the old 320 ms wait and Settings centred 8 px low). The
backstop is 600 ms and logs `gui: work area unsettled` when it runs
out; `gui: placed` logs the work area used. *Lesson:* when the same number is
derived in four places, none of them is the source of truth; find who
actually owns the fact and have everyone ask — and expect one ordering
race the old lockstep hid.

**Two small decisions from the review (2026-09-16).** The seat's
output-control endpoint is one badge held by the bar, the dock and
Settings alike, and the compositor keys per-client state by badge, so
nothing stopped a second holder from parking a `next_input` on it and
overwriting the first's token — the shared-buffer race by another name.
The compositor now refuses surface and reader operations on the control
badge (the comp drill probes it), and the ABI comment says what the
endpoint is: per-session chrome authority, not an admin one. And the
kernel owns its largest-shared-buffer bound again: `shm_max_pages` had
become `shared.display.max_pages`, so a display catalog entry sized a
static kernel table (64 entries, ~1.15 MB) with no diff to the kernel;
it is a kernel constant with a compile-time assert against the catalog,
and a domain that runs out of mapping windows logs it — the class of
silent limit that has cost days before.

*Found the same afternoon, by hand:* a terminal maximized after a live
switch to 1920×1200 wore a title bar 1280 wide over a 1920-wide black
grid. The title was centred at 960, so the frame knew its width; only
the bar's fill stopped short — the frame's clip rectangle. It started
life at the boot constant 1280×1024 and was reset only by clients that
call `clipReset` each render; the terminal never does, because it blits
its grid straight into the surface, so its chrome had painted through a
stale clip since the day outputs became configurable. The frame now
resets the clip whenever it maps a surface — a new surface *is* a
whole-window clip — and the display drill maximizes the live terminal
at 1920 and probes a title-bar pixel past the old width against one
before it (run once with the fix removed: the probe fails). *Lesson:* a
default that happens to equal the only size the system ever had is a
constant waiting to become a bug; the resize was the tell.

**Stage 3, the tree layout (same day).** How a declarative view — rows,
columns, sections, splits, scroll viewports and leaves — measures and
places itself is `layout.Engine(Tree)`: the algorithm over a *node
interface*, generic over whatever tree a program has. The mshl runtime
plugs in its record tree (`MshlTree` in guicmds: `kind`, `children`,
`gap`, `flex`, the split and scroll accessors, and the leaf, viewport,
section and divider callbacks); a test plugs in a struct tree and
asserts placements — a row wrapping into uniform lines with children
centred on them, flex tracks sharing the width left by fixed children
without drift, sections inset inside a panel, a split stacking when
the right pane would be too narrow, a scroll node measuring as its
viewport, and a nested tree whose paint pass returns exactly what its
measure pass predicted. Leaves (label, button, field, list, icon,
breadcrumbs) and the scroll viewport keep their painters in the runtime,
because they own runtime state — edit buffers, list scroll and
selection, scroll owners, focus targets; everything about *where*
things go is the engine's, and the old `drawSplit` is gone because the
engine paints the divider through a callback like everything else.

**Heights flow down as an offer (2026-09-17).** The engine laid out by
width alone: a node reported the height it needed and a window was
sized to its content, so a maximized window's table kept its 300 px and
scrolled inside a room it could have filled. Now `avail_h` travels with
`avail_w` — the height a node *may* take, 0 meaning "your natural
height". A column measures its fixed children natural and splits what
is left of its offer among the children that `grow` (a weight, like
`flex` across a row), never below their natural height; rows and splits
hand their offer through; a section keeps its inset; a list or a chart
offered more than its own height stretches to it. The window sizes
itself with no offer, as before, then its root viewport offers its
content height when it paints — so the same script fills a maximized
window and sits at its natural size otherwise, and the initial size is
still the content's. The tree interface gained `grow` and an `avail_h`
on the leaf and child callbacks; a test offers a column spare height
and checks the growing child takes exactly the remainder. Activity's
two tables `grow`, and its drill maximizes the window and checks the
table was laid out again.

With that, the runtime stopped knowing one application. It used to
synthesize the Files app's events from private knowledge of
`explorer.msh` — the `files` menu profile's Up, Refresh, Home, Lock,
Leave and Open items became events named `up`, `refresh`, `places`,
`lock`, `leave` and `files`, the breadcrumb was found by the id
`location`, the list by `files` — and it ran the application launcher
when a bar item's *label* was the string "Applications…". Now the
script declares the binding (`bindings: { up, lock, leave, refresh,
home, open, location }` beside `menus: "files"`; an unbound item is
disabled) and a bar item is a string (an event for the script) or a
record `{ text, action }` whose action the runtime performs
(`launcher`). Renaming a label cannot break the desktop any more.

**The epoch, second version (same day).** A GUI window is a host command
that runs for minutes inside one statement of the script that opened
it, rendering thousands of trees, so it collects between renders. The
first version (2026-09-12) made each collection safe by walking every
suspended caller's frame and re-pinning its values around `reclaim`,
which needed the interpreter to track an "active frame" chain for one
caller and still missed one case: an argument evaluated but not yet
bound — `(pair (fn [x] {…}) (gui {…}))` — was freed under `pair`. The
interpreter's contract is that a box dropped to zero lives until the
statement that dropped it ends; the epoch now honours it directly.
`begin` detaches the interpreter's pending dead list, so per-render
collections see only boxes the epoch itself let go; `deinit` collects
once more keeping the returned value (which the caller's `let` has yet
to retain), then hands the pending list back for the statement's end.
The exception is the window's *own* inline arguments (its view closure,
a handle): nothing else can reference an inline argument, and a window
reopened a hundred times in one `while` must not queue a hundred view
ASTs for the loop's end — so those leave the pending list at `begin`
and are retired at `deinit`, which the existing "reopening large inline
views" test enforces. The frame-pinning code and the active-frame chain
are gone; a third test hands a fresh handle as a sibling argument
across an epoch and checks it is still open. *Lesson:* when a
collector needs to know what its caller is doing, the fix is rarely to
look harder at the caller; it is to stop collecting what was never
yours.

**Checkpoints only after an evaluated turn (2026-09-17).** The
checkpoint that copies the live state and tree out of scratch and
resets it ran at the top of every loop iteration, including the ones
a hover, a drag or a focus flip produces, which evaluate no script
at all: the tree was copied twice for nothing on every pointer move,
a peak of two trees in the 512 KiB pool. The three loops (window, bar,
dock) now carry an `evaluated` flag set by the initial view, a tick
refresh and an event's update/view, and checkpoint only when it is
set; a hover turn re-renders the tree it already has. The bar keeps
its extra rule that an open popup, which borrows the tree, defers the
checkpoint until it closes.

**The runtime split (same day).** `guicmds.zig` had grown to 2,800
lines: the window runtime, the widget painters, the top bar with its
popup menus, and the dock, in one file. The desktop chrome is its own
now — `guibar.zig` (the bar, its popups and the menu protocol) and
`guidock.zig` (the pills and the running dots) — each importing the
runtime for the helpers it shares (the paint wrappers, `strField`,
`declareStrut`, the log and control handles), with a dependency surface
of two dozen names and nothing pointing back except the two entry
points and the bar's padding. The runtime keeps the window loop, the
tree adapter, the leaf painters and the input loop. What this is not
yet: list rows and breadcrumbs are still painted by the runtime, the
window chrome by the frame, and the input loop is one function.

### Shared GUI layout and visual foundations

The first toolkit polish pass keeps the declarative mshl view/update model,
capability grants, and surface-based architecture intact. `lib/ui` (then `shared/gui.zig`) owns common
spacing and control metrics plus an allocation-free row flow algorithm.
`guicmds` measures a tree without creating fields, list state, or focus targets,
then paints using the same layout rules. Rows center children vertically on
uniform-height lines, wrap in declaration order and constrain oversized children to their allocation; text is ellipsized
and painting is horizontally clipped to that allocation. `gap` (0–64 pixels)
controls row/column spacing. A `section` groups children on the semantic surface
with a shared inset and border; nested text uses its actual surface background.
These are data-only widget properties, so remote views use the same path.

Window chrome and widgets share a quieter neutral light/dark palette. Blue
marks actions and focus; high contrast and colorblind-safe resolution remain
available. Buttons have hover/pressed feedback and activate on release inside
their target; `disabled: true` renders an inert button and excludes it from
keyboard traversal. GUI windows opt into `gpu_pointer_tracking` on surface
creation: kind-6 events carry scanout coordinates, hover moves coalesce, and a
press captures delivery through release. The frame converts coordinates when
it reads the event, so a queued move cannot become stale when the window moves.
An outside point clears hover on leave. Other surface clients retain their
existing input behavior. Closing Settings is an ordinary action, not a
red destructive button. The `gui` demo is now a component gallery (actions and text input),
and Settings groups appearance and system defaults using the same primitives.
Run `zig build run-gui -Dgui-profile=gui` for the gallery.

**Adaptive viewports (2026-09-12).** Every ordinary GUI tree is enclosed in an
implicit vertical viewport below the chrome, bounded by the actual window
height. Explicit `{ kind: "scroll", id, h, child }` viewports nest inside it
(`lines: N` in place of `h`: room for N lines of body text at the scale in
force, 2026-12-10).
Their pixel offsets belong to the runtime and persist by ID across redraws;
measurement remains side-effect-free. Scroll extents are recomputed and
clamped after layout changes. The raster boundary translates logical Y
coordinates before clipping, preserving partially visible glyphs and panels;
focus targets and list hit-testing use the same transform. Hidden portions
cannot receive pointer clicks. Scrollbars appear only on overflow and their
tracks page on click. Wheel deltas survive the input/compositor queues without
being coalesced into motion or acquiring focus/capture. Lists consume wheel
input first, then the deepest viewport under the pointer, bubbling to parents
at an edge. Page Up/Down and Home/End scroll the focused viewport outside text
fields; arrows scroll when a list does not own them. Tab/Shift-Tab and editing
reveal focused controls through their ancestor viewports. Free scrolling is
preserved on ordinary redraws. Focus follows a copied widget ID when a new
view reorders controls, rather than inheriting an unrelated positional index.

Rows accept positive `flex` weights to divide remaining width after fixed
children; overfull rows retain their wrapping behavior. Labels opt into
word-wrapping with `wrap: true`, with UTF-8 character-boundary fallback for
long words. Narrow splits stack their panes instead of allocating the right
pane zero width. Settings uses a flexible heading and wrapped descriptions;
the component gallery demonstrates a nested editing viewport.
The gallery drill checks cross-field clipboard transfer, cut/undo,
paste/undo/redo, nested focus reveal, and password copy/cut refusal. The
Settings drill reaches 3x text at 1024x768, uses Shift-Tab to reveal Close,
scrolls through actual virtio wheel input, changes resolution live, and
restores its starting scale. Screenshots complement the functional assertions.
An initial character-by-character wrapping implementation made font-service
round trips dominate redraw time; boundary-aware binary search now finds line
breaks with logarithmically many measurements. Repeated-action tests wait for
a committed redraw rather than assuming that a fixed delay applied the edit.

The runtime has 64 focus targets and 15 concurrent explicit scroll slots,
with scroll IDs limited to 64 bytes. Slots for removed viewports are reclaimed
before allocating new ones; duplicate scroll IDs are rejected. General grid tracks, additional controls, and a complete
desktop-wide visual migration remain open. The row algorithm has
host tests for wrapping, exact fits, oversize children, and zero-width bounds;
the GUI/desktop drills exercise the shared runtime in QEMU, including disabled
focus traversal, canceling a press over another button, and drag/snapping.

Lesson: delivering hover without pointer capture exposed the existing drag
assumption that every frame stays over the moving window. Capturing the gesture
and retaining scanout coordinates fixes both target loss and queued-coordinate
staleness; adding sleeps to the drag driver would only hide the problem. The trace then
exposed a second bug: both pointer queues allowed the first mouse-down frame
to be overwritten by a subsequent move with the same button mask. A titlebar
press could arrive over a traffic-light control instead. Both queues now keep
the first frame of each button state and coalesce only subsequent moves; a
shared host test fixes that rule for presses and releases. A separate desktop
teardown race was caused by init's status-list handler setting `u.up = false`
when the dock polled a just-exited top bar. Supervision subsequently skipped
that essential unit and never shut down the session. Listing now reports a
local liveness value without consuming the supervisor's death transition.

**Switches, grids and sheets (2026-10-08).** Three things every
settings page and every confirm step had been faking with buttons and
rows. A `{ kind: "toggle" | "checkbox", id, label, on, disabled }` is a
switch (a pill with a knob) or a box with a mark whose state the *app*
owns: a click, Enter or Space fires `{ id }` and `update` flips `on` in
its state — the runtime keeps no toggle state at all, so the view is the
whole truth of the control and the same tree renders on a remote viewer.
The painter is the toolkit's (`ui.paint.toggle`, pixel-tested like the
button): on is the primary fill with the knob or mark in the primary
ink, off the raised surface with the knob in the text colour, so the
state is read from the fill *and* the knob's side, never from colour
alone; focus thickens the outline, hover lifts the fill, disabled mutes
everything. A toggle is as tall as a button so the two share a line.
Settings' "Theme: dark" / "Contrast: normal" / "Colors: default" buttons
became "Light theme", "High contrast" and "Colourblind-safe colours"
switches (the managed theme a disabled one), with the ids they had.

`{ kind: "grid", cols: 3 | [1, 2], gap, children }` is the engine's
fourth container: fixed column tracks — equal, or weighted like a row's
flex — filled left to right then down, each row as tall as its tallest
cell measured at its track's width; `align: "top"` on the grid keeps a
row's cells on one top edge. A child narrower than its track sits at
the start unless it says `align: "center"` or `"end"` — and that same
key moves a narrow child inside a row's flex track or a column's width,
so a dialog's buttons sit at the right and a form's Apply under its
fields without a spacer widget. Host tests fix the arithmetic (tracks,
weights, alignment, measure = paint).

A dialog is data in the view, like everything else: `view` returns its
root with `dialog: { id, title, cancel, w, children… }` and the runtime
paints a modal sheet — a scrim (`Canvas.dim`, a blend over the content
area) and a raised panel with the window's outline, centred, the title
in the title role, any node inside — over the body. While it is up only
the dialog's widgets can take focus or a click (the body's are dropped
from the focus list for the render), Escape fires `cancel` if the dialog
names one, the wheel does nothing to the body, and the app closes it by
leaving it out of the next view. Opening moves the focus to the dialog's
first control and remembers the widget that had it; closing hands it
back, so Enter on "Delete all…", Escape, Enter again, Tab, Enter is the
whole confirm round trip from one button. The gallery (`gui`) grew a
switches-in-a-grid section and a destructive action that asks first;
its drill flips the three switches with Space and Enter, cancels the
sheet with Escape, reopens and confirms it, and the final state line
carries all of it.

*Found by the first screenshot:* the sheet rendered, the drill passed,
and the focused Keep button wore no ring. The dialog's widgets are
recorded *after* the body's and then moved to the front of the focus
list, so while they painted their index was the body's count plus
theirs, and `nfoc == sel_focus` never matched. The focus, hover and
press indices are shifted by the body's count for the dialog's paint
and restored after. *Lesson:* a list that is reordered after it is
built must be painted as if it were already in its final order — or
every comparison made during the build is against the wrong index.

**One button painter, and widget lifetime by render (2026-10-08).** Two
drifts from the review list. The runtime's `drawButton` had painted
beside the toolkit's `paint.button` since the split — hover, press, the
danger variant and the soft top highlight lived only in guicmds — so
`ButtonStyle` grew `hovered`, `pressed`, `danger` and `pill`, with pixel
tests (hover lifts the fill, a press sinks it only while the pointer is
over it, danger carries its own ink, a pill has no outline), and
`drawButton` became a binding. The dock's launchers are the same painter
in its pill style, so the dock wears whatever theme the windows do.

The per-widget runtime state — edit buffers, list scroll and selection,
breadcrumb selection — is keyed by id in fixed tables (16 fields, 8
lists, 16 breadcrumb trails). Those tables used to fill silently: a
ninth field shared the first slot with whatever was there, and nothing
said so. Now every entry remembers the render it was last painted in
(`render_serial`), which is its lifetime: present in the latest render,
or absent and *evictable* when its table is full. A newcomer takes a
free slot, else the longest-absent entry (logged: `gui: field X evicted
for Y`), and only when every entry is in the view right now does it
fall back to sharing the first slot — logged by name. Nothing is
reclaimed while there is room, so a field hidden behind another tab
keeps its half-typed text as before. Every other limit the runtime has
— the focus list, the scroll viewports, a duplicate scroll id, the tab
strips — logs `gui: limit: <what> (<id>)` at the point it is hit; the
window's failure message now says to read that line instead of naming
six possibilities. *Lesson (the third time this repo has paid for it):*
a fixed table that falls back silently is a bug waiting for the view
that grows; name the fallback where it happens.

**The visual system carried to the edges (2026-10-08).** What was
still painted on its own: the top bar's popup rows (their own band and
ink arithmetic), the dock's pills (fixed above), the compositor's
ground (a slate constant), and the resident chrome's palette (resolved
once at start, so a contrast change reached the bar and the dock only
when they restarted, and an open window only when reopened). Now the
popup's rows are `paint.menuItem`/`menuSeparator` (pixel-tested: the
selected band inset from the edges, the muted disabled row, the
shortcut at the right), the palette carries a `desktop` token — the
slate the desktop always wore in the dark theme, a lighter grey in the
light one, the extreme at high contrast — and the bar declares it to
the compositor (`set_ground`, control-badge only, probed by the comp
drill) with its strut and again whenever the appearance changes. The appearance tick that already woke every
parked reader now makes each of them ask fontsvc for the palette
(`refreshAppearance` says whether it changed): the bar repaints and
re-declares the ground, the dock repaints, and every open window
repaints its chrome and widgets live. The guishellro drill flips High
contrast, applies, and probes the bar, the dock and the ground for
pure black, then flips it back and probes for the slate and the
surface grey — one pass over the whole desktop at the palette's
extreme. Found by its first screenshot: at high contrast the raised
surface *is* the ground, so the outline-less pills vanished; a pill
keeps its outline when the palette has no raised surface to show it
with. Kept as it was, on purpose: the terminal's grid is white on
black at every theme — a terminal's own convention, as on every
other desktop — while its window chrome follows the theme like any
window's.

**Menus beyond the profiles (2026-10-08).** The global bar showed the
focused application's menus from a fixed catalog of typed profiles
(editor, terminal, files, picker, generic), validated by the
compositor: a client declares a profile and an enabled mask, the bar
reads the snapshot and invokes an item by its key, the compositor
routes the key to the owner only if the profile offers it and the mask
enables it. An application's own menus keep that shape — the decision
that the compositor validates every invocation stands — with one more
profile, `custom`, whose items are *application keys*: 32 codes above
the registry's own (`shared.menus.appItemKey(i)`, 180..211), in the
same action table as the catalog's keys, so `allows` and the mask work
unchanged. What the catalog cannot know, the labels, the app publishes
to the compositor for its surface — `set_menu_title` (a slot, 16
bytes) and `set_menu_item` (an index, its slot, key and the slot it
opens, 32 bytes of label in two parts) — packed into the three payload
words a message has, the way window titles always travelled; the bar
reads them back by the snapshot's token (`menu_slot`, `menu_item`) and
owns its copy, so a popup never borrows wire data. A catalog profile
published afterwards clears the schema; the comp drill publishes a
title and a two-part label, reads them back, and checks a disabled
application key is refused and a catalog key is not the custom
profile's.

In mshl the spec says `menus: { File: [ { text, id, disabled }, "-",
{ text, items: [ … ] } ] }` — each key a menu, each entry an item that
fires `{ id }` from the bar like a button, a rule, or a nested menu
one level deep (a header item pointing at another slot) — and the
runtime assigns the keys by table index, publishes once per surface
(a surface id can be reused by the next window of the same process:
the frame forgets what it published when a surface closes, found when
Settings reopened itself with empty menus), and maps a key back to
the item's id. The generic Window menu follows the app's own. The bar
grew the three things the ROADMAP asked for. Popups are two levels
now — the dropdown and one submenu beside it, created *without
activation* so the dropdown keeps the keyboard (a focused submenu was
dismissing its parent: a popup losing focus is how a click elsewhere
closes the menus, and a new surface is told "not focused" on creation
unless it took the focus). Rows beyond the room scroll: the popup is
sized to the room, `first` is the top row shown, arrow strips above
and below say there is more, End/Home/arrows keep the selection in
view, the wheel and the strips scroll a row. Right opens the selected
row's submenu (else the next menu), Left closes it (else the previous
menu), Escape closes the submenu first. The rows are the toolkit's
(`paint.menuItem` with a caret for a submenu row). Settings declares
its own menu with a nested Appearance submenu and a disabled item; the
guishellro drill opens it, opens the submenu, picks High contrast and
sees the runtime fire the switch's id and the compositor accept the
key; the standalone bar's script carries a 40-row menu and its drill
presses End (the popup scrolls, logged) and Enter on the last row.
Out of scope, said so: shortcut hints for custom items (the catalog's
are text the bar shows; an app's chords are its own to handle), menus
nested deeper than one level, and items that change while a window is
open (the schema is the spec's; a dynamic item is a window's view).

**Shortcut hints, and the light theme validated (2026-10-08).** A custom
menu item may say `shortcut: "Cmd S"`: the hint travels as a third part
of the item (16 bytes, `part_shortcut`) and the bar shows it at the
row's right like the catalog's. It is more than text when it names a
chord the registry already produces (`shared.menus.shortcutKey`: Cmd S,
Shift Cmd S, Cmd O, Cmd N, Cmd F): the window fires the item when that
key byte arrives, so the hint is the truth. Chords a text field owns
(Cmd C/V/X/Z/A) are never claimed. Settings' "Apply changes" says Cmd S
and the guishellro drill presses it. The drills' system config locked
the theme, so the light theme had never been driven; the lock moved to
`colors` (the lock itself is what the config demonstrates, Settings
shows any locked axis as "(managed)" and disabled through one
`locked` helper), and the guishellro appearance pass is four passes
now — high contrast, back, light theme, back — probing the bar, the
dock and the ground for the palette's values each time. The light
theme's first full screenshot needed no fix.

**List rows and breadcrumbs, the last painters out of the runtime
(2026-10-08).** `paint.listHeader` (titles, the sorted one marked, the
rule), `paint.listRow` (the selection band, a leading icon, text cells
left or right-aligned, a sparkline cell as bars), `paint.listScrollbar`
and `paint.breadcrumbs` with `crumbPlace`/`breadcrumbHit` (one flow the
painter, the hit test and the geometry log share) are the toolkit's,
pixel-tested, as functions of columns, cells and labels. The runtime
keeps what only it has: the list's scroll and selection state, the clip
to the viewport, the hit boxes, and the extraction of cells from the
script's rows (a sparkline's samples are copied out of the mshl list
into a stack buffer, 120 at most). The meter and the chart followed
the same evening (`paint.meters`, `paint.chart`, pixel-tested: the
fill to the reading, danger past 80%, the caption; the panel, the
grid, bars at the right edge). The review pass the next day found what
the sentence "nothing a `gui` window paints is painted in guicmds any
more" still missed: the text field (a second field painter beside the
toolkit's, with its own inset and selection colours), the scroll
viewport's bar (its own thumb beside `listScrollbar`), and the wrapped
label's line breaker. All three are the toolkit's now (`paint.field`
with a `secret` style and a named inset the caret hit-test shares,
`paint.scrollbar`, `paint.wrapText` host-tested on a fixed face), as
are the button's natural size and a menu row's width, so no layout
re-derives a painter's insets. The same pass moved the dock's geometry
into guidock (where the struts paragraph above had claimed it was),
named the bar's height once, named every capacity the chrome used to
truncate silently (pills, bar menus, menu rows, grid tracks, breadcrumb
parts, wrapped lines, lists on screen), made the list table's full
fallback share its first slot untouched like the field table's, and
replaced the dialog's index-shifting (the body's widgets recorded then
moved aside) with not recording them at all while a sheet is up. The
wire's appearance and role enums are checked against the toolkit's at
compile time at the frame, the one sanctioned boundary.

**Menus that follow the state, and nest as deep as they need
(2026-10-08).** The custom schema was the spec's and so fixed for the
window's life; now a view's root may carry `menus: {…}` of the same
shape, the menus for *that* render — labels, enabled items and whole
menus follow the state ("High contrast ✓" once it is on). The runtime
builds the table from the view each render and compares it with what
it published; a change publishes again (every slot, so a schema with
fewer menus clears the rest, and a `part_truncate` message marks the
items from an index on unused, so one that shrank leaves no stale
rows) and the compositor bumps the bar's token, which re-reads.
Nothing is published when nothing changed, so the compare is what a
hover costs. A view with menus makes the window a custom-menu one
even when its spec declared none. Nesting goes three deep (a header's
slot, its header's slot, eight slots in all) and the bar holds four
popup levels: a row with a submenu opens the next level beside its
own at any depth, Right/Enter open, Left/Escape close the deepest,
a click on a row deeper closes what was beyond it first. Settings'
view carries its menus with a Text size menu inside Appearance; the
guishellro drill sees the marked label after the flip and picks
Larger, then Smaller, three levels down.

Found by the first run: a press on a submenu row that does not close
the menus (it opens the next level) gave that popup the focus — the
compositor focuses what is pressed — and the dropdown read its loss
as a click elsewhere. The two-level flow had passed only because its
submenu presses always selected, closing everything before the focus
event was read. A submenu is a surface that never takes the focus,
not even on a press: `gpu_no_focus` on creation (the compositor skips
the click-to-focus for it, still raises it), and the dropdown keeps
the keyboard at every depth. *Lesson:* a popup's "lost focus means
dismiss" rule holds only if nothing of your own can take the focus;
say so to the compositor instead of guessing from event order.

### msh's memory inside a statement (as built, 2026-12-08)

Until this, a statement's memory was one arena, given back when the
statement ended: `fib 24` took 8 MB, a 5,000-item list built in a loop
650 MB, and a script's `while true` grew until its megabyte was gone.
Now a call, and a turn of a loop, has memory of its own (`Interp.enter`
and `leave`, `lib/mshl.zig`).

The rule it rests on: a value is never changed once made, so nothing
old points at anything new. A region is a mark on a bump stack
(`Stack`); leaving it copies out the one thing that outlives it and
moves the mark back. For a call that is its answer; for a turn it is
the frame's locals; for an error it is the message and the `err` a `?`
carries. The copy (`lift`) takes only what lies between the mark and
the top, found by address, and does not look inside anything older:
an answer that is an argument handed back is not copied at all. There
are two stacks and a region takes the one its parent is not on, so the
answer is copied straight onto the top of the parent's before the
region's own is released. The stacks take their pieces from the line's
allocator and keep them, since a fixed-buffer allocator gives nothing
back; a piece that must grow tries to grow in place first. A string
or a list large enough to begin a piece of its own (4 KB and up) is
not copied at all: the piece changes hands, to the parent's stack or
to the line, and whatever else was in it is looked into where it lies.

A loop that binds a name again each turn leaves the old value on the
parent's stack every time. When what has piled up since the loop began
is more than twice what was live at the last squeeze (plus 32 KB), the
frame's locals are copied to the other stack and back (`compact`): the
cost is amortised against the allocation that made the garbage.
`reduce` does the same for what it carries from item to item. At the
top level there is no frame: a `let` there is a box, as before.

Boxes used to wait for the statement's end, which meant every block
written as an argument inside a loop (each is a closure in a box), and
every handle nobody kept, stayed until then. Each box now carries the
count at which it was made (`born`), and the end of a call or a turn
frees the boxes made during it that nothing holds (`pickDead`,
`freePicked`), having first held what the survivors name: the
functions in the answer, or in the frame's locals (remembered per
local as none or some, so a large list of numbers is walked once).
All of the answer is walked for that, old parts too. And a value can
point *into* a box: `map { { kind: "page", id: $t.id } }` answers
records whose `kind` is the text in the block's own tree and whose
`id` is in what the block captured. So the boxes about to go are part
of what the copy treats as new, and a box's memory is the
interpreter's own small arena (`BoxArena`) because it has to say
whether an address is inside it. An older box still waits for the
statement's end: something older may be reading it, as `for v in $l {
let l = … }` is.

### msh: a call that is a function's last act (as built, 2026-12-09)

`callLazy` is a loop. `callOnce` runs one function: frame, region,
body. The body is evaluated by `evalTail`, which follows the part of
it whose value is the function's (the last statement of a block,
either branch of an `if`, the arm a `match` takes, the last stage of
a pipeline) and, when what it finds there is a call of a function,
does not make it: it answers the call (`tailTo`: the function, its
input, its arguments, as a list) with `tail_asked` set. `callOnce`
leaves the region with that list as its answer, so it is copied out
like any other; the loop unpacks it and goes round. Everything else
is evaluated by `evalNode` as before, which never asks: a call under
`try`, `?`, an operator or an argument is never the last act. The
list carried from one round to the next is squeezed in the caller's
region as `reduce`'s carried value is.

The stack a waiting call costs was measured for this and was not what
was thought: 14 to 22 KB a level where the cap's comment said about
one, so the cap of 200 allowed 4 MB of a 512 KB stack. Where it went:
a function with every case of a switch in it keeps room for all of
them (`evalNode` 1.8 KB), a `return switch` keeps an answer per case,
and a payload captured by value is a copy. The hot path is now small
functions that take pointers and return directly, at 8 to 11 KB a
level. The bound is the stack: a host gives the address it may not
pass in a call, and the interpreter compares its own frame against
it.

Lessons: (1) a count is not a measure; the cap was written from a
number nobody had taken. (2) An optimisation that moves memory
between two pools needs the way back: pieces handed from one stack
to the other stayed there as spares, and the giver asked the line
for more each turn. No test held a loop that carried a large value to
a bound; one does now.

### msh: adding to a list without copying it (as built, 2026-12-09)

Values are immutable and lists are slices, so `$xs + [$x]` was a new
allocation and a copy. Nothing needs to change for the longer list to
share the shorter one's storage: a slice says where it starts and how
long it is, and one that starts in the same place and is longer does
not disturb the other. The interpreter remembers the last few buffers
it gave room to (`Grow`: start, capacity, and the length of the
longest value made in it). `l + r` writes `r` after `l` and answers
the longer slice when `l` is that longest value and there is room;
otherwise it makes a new buffer with room. Two values grown from one
(`$a + [3]`, `$a + [4]`) therefore differ: the second finds it is not
the longest and gets a buffer of its own. A remembered buffer is
forgotten when its memory is released.

The part that took the thought is where the buffer lives. A buffer
in a turn's own region is copied out whole when the turn ends, which
is the cost that was to be avoided. From the innermost region one
other region can be allocated in, the one that is waiting for it: it
is on the other stack and nothing is above it. So where an added-to
value is known to be kept by the waiting region, the buffer is made
there (`carry`), and what is appended is copied over as an answer
would be (`lift`), since a buffer in the older region may not hold
pointers into the newer: a loop's `let xs = $xs + …`, the arguments
of a tail call, and `reduce`'s block, whose call is made flat in the
item's region so that the region waiting is the one that keeps the
answer. Anywhere else it is not known that the answer is kept, and a
buffer made in a caller's region for an answer the caller drops
would pile up there with nothing to squeeze it out; so anywhere else
a new buffer is the current region's. At the top level a name's value
is a box, and the room is in the box.

Lessons: (1) squeezing a loop's leftovers copied each list to its
exact length, which took its room away, so the next item made a new
buffer, which made garbage, which brought the next squeeze: the whole
list every turn, by a different road (10 s for 20,000 items). A copy
keeps the room. (2) The same pattern in a region where nobody keeps
the answer is a leak into the caller; it is the caller's syntax, not
the value, that says whether it is kept.

### msh: the line's memory, joined (as built, 2026-12-09)

The line's allocator on moss is a fixed buffer: it gives memory out
and takes nothing back. The interpreter's two stacks therefore kept
every piece they were done with, to use again, and used one again
only for a request no larger than the piece. A list that grows asks
for a larger piece each time; each smaller one stayed, useless to the
next. Measured on a 3,000-item list: twenty-one pieces, 1.1 MB, for
150 KB of items.

`Lumps` is one store for both stacks. Free pieces are kept by
address, and a piece given back is joined to the free piece before
it, after it, or both; a request is cut from the smallest free piece
that holds it. Sizes are whole grains of 4 KB, so what is left of a
cut is nothing or a piece. Memory is asked of the line 64 KB at a
time so that a piece coming back has neighbours to join, and on a
fixed buffer one slab lies against the next, so slabs join too.

It is also an allocator in its own right, for a buffer that grows
and is then copied out: `settle` gathers a list in it. A growing
array list frees each size it has been, which a stack cannot take
back and this can.

What it does not change: growing by copying needs the old buffer and
the new at once, and squeezing a loop's leftovers copies what is live
to the other stack and back. A list built an item at a time still
costs three to four times what it holds at its worst moment.

A host command with a loop of its own (`http-serve`: a request each
time round) is the one place the interpreter cannot see where a round
ends, so the host says: `it.round()` before, `it.roundEnd(r)` after,
`it.roundFailed(r)` on the way out of an error. It is a region like a
call's, with no answer to copy out, and the boxes made in it that
nothing holds go with it. Nothing made in a round may be kept past
it, which for `http-serve` meant only moving the per-request work
into a function of its own: what it keeps between requests (the open
connections, bytes read past a request) was already the host's.

Lessons: (1) a region must not be left with anything pointing into it,
and the things that did were not values: the error message, the value
a `?` is unwinding with, and a frame's own lists, which now live in
the line's memory. (2) Rounding a stack piece up to a power of two is
what makes a list that grows a little each turn reuse its piece, and
past a megabyte it is what doubles a statement's cost, so it stops
there. (3) In a test build released memory is overwritten with 0xaa at
once: a stale value then fails the test that made it, not one run in a
thousand on a Pi. The same for a freed function's box, which the
testing allocator would otherwise let a stale value go on using.
(4) Three faults the host tests did not show and the drills did, all
in the browser and the fixture web server. The stacks refused an
allocation aligned past 16 bytes (a page-aligned buffer), which read
as out of memory with the heap a third full. Moving a piece whole and
then not looking into the rest of it left its neighbours' pointers
behind. And freeing a block's box at the end of the call that wrote
it left the answer pointing at the block's own text: the browser's
view lost its `kind: "page"` and so its page. Each has a host test
now; the last was found by logging every box freed early and seeing
that all of them were blocks written as arguments. (5) "Nothing old
points at anything new" is true of values and not of a host: a
window's widgets come back in a list the host keeps in a static
buffer, holding functions made a moment before. (6) What is not fixed by this is a pipeline: each
stage's whole answer lives until the statement ends, and that is the
next step's (one iterable, pulled from the end).

### msh: answers written in place, and stack by the piece (as built, 2026-12-09)

**Where the time went.** `perf` on the benchmark put most of a small
calculation in two instructions: a 32-byte load of an answer just
handed back. `Error!Value` is 48 bytes and is returned through
memory; the callee writes its parts (a tag, eight bytes of payload,
an error code) and the caller reads the whole with one wide load,
which cannot be forwarded from several narrow stores and waits for
them to land. A model of the evaluator with nothing else in it
measured 7.6 ns a node that way and 3.2 ns writing through a
pointer, and the width of a value made almost no difference (40 or
24 bytes), so the value was left as it is.

So the hot path writes answers where they are wanted. `evalInto(n,
out)` is the evaluator; `evalNode` is a wrapper for the callers that
are not hot. The same for a block, `if`, the operators, a pipeline, a
call (`callInto`, `callOnce`, `callBody`, `evalTail`), a pipeline's
items (`pullInto`, `Walk.nextInto`, `outAt`) and the copying-out at a
region's end (`leaveKeepingAt`, `liftIn`, which changes a value where
it is). A call's input goes by address. On an error `out` holds
nothing that may be used. The one rule to keep: never write `out.* =
f(out.*)` in one step, since the result is begun before the argument
is read (`true and 1` answered `true` until this was seen).

**What else was on the path.** A call site keeps which verb its name
is (`Call.verb`, an index into `builtin_sigs`, found the first time
the call is made); `builtin` takes the index, and its fifty
comparisons are of a byte against constants (`vid("str")` is worked
out when the file is compiled, and a verb missing from the table does
not build). A function of the program's is still looked for first on
every call, since a name can be bound at any moment. `Allocator.alloc`
fills what it returns with 0xaa in a build with safety on, which moss
ships: `rawAlloc` here goes round that for the arguments of a call, a
record's fields, a list's items and what `lift` copies. Clearing an
array list does the same, so a frame's lists are shortened, not
cleared.

**The stack.** A waiting call cost 8 to 11 KB and costs 1 to 4: the
answers no longer sit in every frame on the way, and `builtin`, whose
one function held 13.4 KB for every verb at once, is nine functions
(`verbs1` to `verbs9`), the largest 3 KB. Then `callInto` compares its
frame with the floor of the stack it is on, and below it calls
`callDeeper`: a piece is taken from `Host.stack`, the call is made on
it (`onStack`, eight instructions of assembly for each of the two
architectures, the only ones in the language), and the piece is kept
ready until the outermost call returns, so a recursion that crosses
the edge a thousand times asks once. Each piece keeps
`Limits.stack_reserve` back at its bottom, as the floor does on the
program's own stack, for the commands a function may run there; the
pieces double from 256 KB to 2 MB so that what is kept back is a
small part of a deep recursion and a shallow one costs little. The
lowest word of a piece is a mark, checked when the piece comes back:
nothing below a piece faults. On moss a piece is a shared buffer
(`usys.deep_stack`): the kernel already lets a domain put a thread's
stack where it likes, and a buffer is the one kind of memory a domain
can ask for after it has started. A static buffer would have been
reserved against every script's budget at its start, which is what
raising the stack would have done and why neither was.

Lessons: (1) Measure before choosing. The plan was name lookup and
the size of a value; the profile said copies, and a twenty-line model
confirmed it before anything was changed. (2) A naked function
declared `noreturn` is believed: the optimizer dropped everything
after the call to it, and execution ran on into the function again.
It passed in a debug build and jumped into the stack in an optimized
one, so the interpreter's tests are worth running both ways when
assembly is involved. (3) `%` in Zig's inline assembly is an escape;
a register is `%%rbp`. (4) A build runner's "failed command" line is
printed for a step that wrote to stderr; the exit code is what says
whether it failed. (5) Two bounds on the same thing should be set so
the one with the better message is met first: a recursion without end
ran out of the line's memory (350 bytes a level) before it ran out of
stack, and said so in words that did not mention recursion.

### msh: a pipeline pulled from its end (as built, 2026-12-08)

`range | map | filter | reduce` over a million items held three
million-item lists at once. Now the stages that can wait do: `range`,
`map`, `filter`, `where`, `take-while`, `skip-while` and `first N`
answer a `Seq`, a recipe (a source and the steps over it), and nothing
is worked out until something walks it.

A recipe is a value and is never changed by being walked: where a walk
has got to is the walker's (`Iter`), made where the walk starts. That
is Elixir's `Stream`, and it is what keeps the rest of the interpreter
true: a recipe is copied out of a region, held, compared for identity
and boxed like any other value, and walking it twice does the work
twice. A cursor that advanced would have been a value that changes.

Who walks: the consumers (`reduce`, `each`, `len`, `find`, `any`,
`all`, `join`, `first` with no count, `for`) and `settle`, which makes
the list whole. `settle` is called wherever a value stops being piped:
`let`, a literal's items, an argument, an operand, a field read, a
`match` subject, a statement run only for what it does, a top-level
statement's value, and what a host is handed (`callValue` settles; the
interpreter's own calls use `callLazy`, which is how a function whose
last statement is a pipeline hands it on unmade). So a host, `render`
and the data writers never see one.

Each item a walk asks for has a region of its own (`Walk`), left when
the next is asked for; what is kept of it (`out`) is copied to the
walker's. A filtering step gives back each item it turns away before
asking for the next, or a filter that passes one in ten thousand would
hold ten thousand. With step 2's regions under it, this is what makes
a pipeline's cost one item and not its length.

`where` takes an expression, not a function, and reads an item's
fields by bare name. Over a recipe its condition is made into a
closure and the row is handed to the call (`call_row`).

A file is a source of the same kind (`Seq.lines`). The host gives a
function that fills a buffer from an offset (`Source.read`) and the
interpreter cuts the lines, gathering one that lies across two pieces
in the item's own memory. Nothing is kept open between pieces:
`read-lines` opens, reads and closes for each, three calls where one
would do, so that a walk given up after five lines (`first 5`, a
`find`, an error) has nothing to close. A recipe has no end-of-walk
hook, and this is why it needs none.

A connection is the source that breaks the rule a recipe rests on: it
cannot be walked twice. `recv-lines` is still a recipe (the socket's
handle, which the recipe holds so the socket is not closed under it),
and the state that a re-walkable source would not need lives in the
host: a segment brings several lines, a pipeline takes one, and the
rest (`carries` in `user/netcmds.zig`, by connection) is what the next
reader gets first, `recv` as well as `recv-lines`. So the host cuts
these lines and hands them over one at a time (`Source.next`), where
for a file the interpreter cuts them from pieces it can ask for again.
The first sketch read pieces as a file's are read, and `recv-lines |
first` would have thrown away every line that arrived with the first.

A connection's bytes are the same source with a smaller item
(`recv-bytes`: an int a byte). The segment a byte came in is kept
whole and handed out by moving a position, not the bytes. The item
is an int and not a block of bytes because the point is to take a
message apart: `chunk N` makes lists of N ints from any source, and a
list of ints is what `match` already destructures, literals and
`..$rest` included. No new pattern syntax was needed for byte streams,
only hex literals to write the patterns in.

Bits within a byte are fields by width (`bits [8, 4, 4, 16]`), a verb
that answers a list, so the patterns stay the list patterns. Putting
widths inside `match` itself (Erlang's `<<kind:4, chan:4>>`) would
have been a second pattern language for one kind of value. The
operators are infix words parsed where `+` and `*` are (`bitWord`);
the lexer already reads `bit-and` as one word.

The verbs that seemed to need every item need different things.
`uniq` needs what it has met, which must outlast every item's region
and belongs to no region a walk can reach (a region two levels up
cannot be allocated in while one between is open): it is kept in a
box nothing holds (`scratchBox`), which the end of the walker's call
or turn frees like any other unheld box. The box is the heap's; what
is in it is the line's memory, in power-of-two blocks that come back
to a list when the box is freed and go out again to the next that
asks (`Pieces`): the pool that holds a program's named values is a
megabyte in 256-byte chunks, and a set of what has been met should
be bounded by what a line may use, not by that. Two things follow
from the blocks being the line's. Nothing can point into such a box,
so it is left out of the copy-out check that other boxes about to go
need. And when the host resets the line with one not yet freed (the
last statement's), the box forgets its blocks instead of freeing
them into memory that is no longer there. `last N` and `sort | first
N` need N items, kept in an array made before the loop's mark and
squeezed as `reduce`'s carried value is. That `first` after `sort`
changes what `sort` holds is decided where the walk starts (`iterOf`
sees a `take` over a `sort`), which only a recipe makes possible: an
eager `sort` has answered before `first` is read.

Lessons: (1) `try list.append(self.arena, try w.out(item))` takes the
allocator before `out` has left the item's region: the list's buffer
went onto the item's stack and the answer came out as 0xaa. Zig
evaluates arguments left to right; the allocator is a value read at
that moment. (2) A walker's state must be made before the loop's
mark, or squeezing out a loop's leftovers takes the walker with them.
(3) A statement in the middle of a function is there for what it
does: unmade and unread, a `map` there would never have run, so a
block makes what it drops. (4) Laziness moves an error to where the
list is made, and `try { xs | map { … } }` still catches it because
`try` makes what it is given.

### Pictures: a second broker, and a viewer that holds one file (as built, 2026-12-09)

The first application whose input is not text. Three things had to
exist, and none of them is the application.

**A picture reaches it as a document.** Files hands a text file to
the Editor through the selected-document broker (`filepicker`): the
broker is given a fresh view of the file's folder and the file's
name, and the Editor gets an endpoint that reads and writes that one
file. A picture goes the same way through the same program run a
second time (`picturebroker`, `arg: 2`). It is a second broker and
not a second kind of document in one, because a broker has one queue
and one receiver, and whoever holds the receiver takes what is next:
the viewer decodes files from anywhere, and its receiver must not be
able to take a text document on its way to the Editor. In picture
mode the broker does not load the file (a document buffer is 256 KiB
and a photograph is megabytes): it checks that it is a regular file
of at most 48 MB that begins as a PNG, a JPEG or a GIF does, and
serves it in pieces (`read_at`). It decodes nothing; it holds a
read-only view of the home, and the decoder is the viewer's. Files
picks the broker by the file's name (`view-file` or `edit-file`), and
the broker looks at the file.

**The viewer is the script runner with memory for pixels.** A decoded
picture is four bytes a pixel, and a script has a megabyte. The
runtime does the work (`user/guipicture.zig`): it polls the receiver
on the GUI loop's tick, reads the file into the top of a region,
decodes from the bottom (lib/image), and keeps a window's worth of
scaled pixels above what the decoder left. The script is told a
picture came and asks what it is (`picture-info`); an `image` leaf
draws it. The region is the root file's to declare
(`picture_region_bytes`): `user/pictures.zig` is `mshrun` built again
with 72 MB of it, so only the viewer reserves it, where a region in
`mshrun` itself would have been charged to every script that runs.

**What it holds.** `documents` (the picture broker's receiver), the
display and the fonts. No view, no network, no spawner.

Scaling: shown smaller, a screen pixel is the average of up to
sixteen of the picture's, spread over the ones it covers; shown
larger, it is the one it falls in. The result is kept until the
picture, the leaf's size, the zoom or the place changes.

Lessons: (1) A unit file naming an image that is not in
`shared.ImageId` is dropped without a word, and the failure shows up
as "could not start" in another program: the list in `build.zig` and
the enum are two places, and `init` says nothing of a unit it could
not read. (2) A region reserved at spawn is a budget question before
it is a memory one: 160 MB did not fit a session's 360, and 72 does;
the size of a picture that can be shown is what the session's budget
leaves. (3) A window is sized by what its view first answers, so a
view that grows when its content arrives leaves the content below
the fold: the picture's place is in the tree from the start.
(4) `write` showed a bytes value as the words `<bytes: 114>`; it
writes the bytes now, which is how the drill makes its picture.
(5) The launcher's refusal said "could not start" and not what init
had answered; it says now.

### Help: the documentation in a page that reaches nothing (as built, 2026-12-09)

The pages under `docs/` were already read in two places from one
source: the site, and `help` at a shell. Help is the third, and the
one the Markdown reader's own comment had promised ("shown inside the
system by its web engine").

A `page` leaf is a page domain, and the program that shows it is its
broker: every resource the page asks for, it asks the broker for.
`webhost.local` is a hook in that broker, asked before the network:
given a URL, it may answer the bytes itself. Help's is
`helpcmds.serve`, which answers `http://docs.moss.internal/NAME` with
`docs/NAME.md` (from the read-only `docs` view every session is
handed) through `markdown.toHtml`, wrapped in a page with one style
sheet that follows the session's light or dark. A link between pages
is relative, so the page resolves it against that address and asks
the broker again. The host name is made up and nothing resolves it:
Help is given no network view, and a URL that is not its own goes to
a connection that cannot be made. A page host used to refuse to start
without a network view; one that answers its pages itself now may.

The window is a script (`scripts/help.msh`): two lists from
`help-pages`, a field whose phrase `help-search` looks for in every
page's source, and the page. When a link is followed inside the page
the leaf reports the new URL and `help-page-of` turns it back into a
page, so the list's selection follows.

What it costs is what a page costs: the page domain's image reserves
118 MB whatever it shows, so Help's budget is 148 MB of a session's
360, and it cannot be open beside the browser (256). A native reader
of Markdown would be a tenth of that and would draw tables and code
worse; the choice was for the pages as they are on the site.

Lessons: (1) "the page host is not set up" was the whole of what a
page that could not start said, and only to the script, as an event
few scripts show; a leaf that cannot get its page now says why in the
log, once. (2) Two checks said "pages need a network" (`available`
and `unavailableReason`), and relaxing one left the other: the
message did not change, which is how it was found. (3) The drill for
an application that is one unit file is eight edits in five files
(option, option list twice, profile enum, kernel worker, runner kind,
spec and driver, unit), and a script that makes them must match each
place exactly: two half-applied runs left `build.zig` naming an
option twice. (4) Two arrays in a file every script runner carries
are 1.3 MB in every script: on x86_64 a `run` from a shell, whose
budget is twelve megabytes, was refused for room, and the gate found
it where the aarch64 drills had not. They are a buffer taken when a
program is given the documentation, and by nobody else. The viewer's
region had been kept out of the runner for this reason a few hours
before; the lesson did not carry to the next file. (5) The picture
steps added to the `guishell` drill clicked the Files pill to bring
Files forward when Files was already in front, which puts it away:
one run in several under load, when the windows had settled in the
other order. The drill reads which window the top bar says is active
before it clicks.

### Software Update: the console's update, in a window (as built, 2026-12-09)

Updating was the serial console's alone, and for reasons that are the
design: the update service is a unit of the machine's init, a session's
init has no such unit, and a session's files are a home and not the
system volume. None of that changed. What an application in a session
needed was already handed to an administrator's session for the Nodes
application: the machine's init (`sysinit`). The update commands
(`update-verify`, `update-digest`, `update-apply`, the boot flags) now
ask that init for the service when the program holds it, and their own
init otherwise; so in an administrator's session they reach the
service, and in anyone else's they ask the session's init, which has
none, and answer the sentence they always did.

The rest is what the console's `update` does, with the window's own
places. The files are fetched into a folder of the home (`updates/`),
and the service is handed a read-only view of that folder, as it is
handed `state/update` at the console: the service reads the manifest,
the signature and the files itself, and trusts nothing the window
says. What is running comes from the boot archive (`build-info`),
since a session cannot read the system volume. The server's address
is a system setting (`sysconf-write "update"`), which only an
administrator's session can write; the console's `update-server`
writes the same setting and reads it when its own file is absent.
Restarting is asked of the session's own init, which refuses anyone
but an administrator.

A step that takes time is a turn of its own. `gui` waited for input
after every draw, so a click that began a download left the window
unchanged until the download ended. A state with `again: true` is
drawn and then `update` is called at once (`{ id: "again" }`): the
script is a small machine (checking, fetching each file, applying)
that says what it is about to do before it does it.

The flow is written twice, in `boot/conf/msh/update.msh` and in
`scripts/softupdate.msh`. Making it one module was weighed and left:
the console's `update` is how the Pi is updated, the Pi has no other
door, and the window is the newer and less proven of the two.

Lessons: (1) The top of the system volume takes no new folders, and a
home does: `mkdir` answered `denied` and the script had thrown the
answer away, so the failure surfaced two steps later as a file that
could not be opened. (2) The window grew when an offer's list of
changes arrived and its headline scrolled away, the Pictures lesson
again a few hours on; what changes size has a place of one height.
(3) A name beginning with a dot is not a file's name here. (4) "Either
place sets it for both" was true of an address set from then on and
false of the one already set: the Pi's had been set at the console
weeks before, in the console's own file, and the window on the first
machine it ran on showed no server (the user, the same evening). The
drill had typed the address into the window, so it could not have
met this; the case that mattered was the machine that already
existed. `apply`, which keeps the settings at every start, carries
the console's file to the setting when the setting is absent, and
the console reads the setting first.
(5) Maximized on the Pi, the window was a band at the top of an empty
screen, and Files did not use the height it was given either (the
user's photographs). The layout engine had the means, `grow`, and two
gaps: a container offered more than it needed reported its natural
height, so nothing could be put at the bottom, and a `scroll` area
took no offer. A column now takes what it is offered (a growing empty
one is the gap that pins the rest to the bottom, a growing section is
a panel to the bottom), a `scroll` grows, and Files, Nodes, Settings'
lists and this window say what grows. No drill had ever looked at a
window of ours at any size but the one it opened at, except Activity's;
the `updgui` drill maximizes and checks where the buttons went.

**Where the files go (2026-12-10, found by the user on the Pi:
"fetch: writing the file failed").** The window fetched into the
administrator's home. A home is 8 MB and the Pi's image is 53: it
could never have worked on a real machine, and the drill did not
know, because it ran the window as a unit of the machine with the
system volume under it. The staging folder is now a capability
(`CapTag.staging`): init hands the users service a view of
`state/update`, the users service hands a view of that to an
administrator's desktop session and to no other, and the window's
unit takes it as its whole filesystem (`{ tag: view, session:
staging }`, a new form of give: the session's capability of one tag
handed on under another). Software Update no longer holds the home
at all. It says how much room there is and refuses an update that
does not fit before fetching a byte. The `guishell` drill now opens
the window in alice's session, saves a server and checks: the check
fails at the server, having found its folder. Lesson: a drill that
runs a session's program outside a session tests the program and not
what the session hands it; the gap was written down as open the day
the window landed and was the bug.

### A home as large as the disk, and a limit for each user (as built, 2026-12-10)

Every home was 8 MB, on any disk. The number was the test device's
size the day home volumes landed (2026-09-03), kept as a constant, and
this document said of it "reported, not enforced" when it was the size
the volume was formatted at and so a wall. The first thing to meet it
was a system image on the Pi. The user's decision: a home defaults to
the remaining space; a limit can be set when a user is made, the same
way at first boot and afterwards.

**The size is a limit, not a reservation.** A home is a mossfs volume
in a file, and the file holds what was written. So the volume's size
is the user's `disk` budget when their record has one and otherwise
the whole of the system volume; several homes can each be "the whole
disk" at once, and what they share is its free space. `df` in a home
never says more than the system volume has, and a write to a home is
refused as no-space when the system volume is at its last 8 MB: a
refusal a program can read, in place of a device that fails under a
commit. Not done: a home's freed blocks are not given back to the
system volume (no discard through a file), and a home is never made
smaller.

**Growing (`mossfs.Fs.grow`).** A volume's size was fixed at format:
the group table, the count of groups and the bitmap of a last group
cut short all say it. Growing writes everything the larger volume
needs past the old end, where nothing committed reaches: the bitmaps
of the new groups, a whole new group table, and new copies of the old
bitmap blocks that must say something different. Then one superblock
names the new table, size and count. Before it lands the old
superblock stands and the new blocks lie in sectors the old volume
calls used; after, it is the new volume. The old bitmap blocks that
change are the ones over the freed tail of the last group and the
ones over the blocks this turns into garbage (the old table, and the
old copies of those bitmap blocks themselves, a chain followed until
it closes), so nothing leaks at any cut. Tests: six shapes of growth
(a cut group, a group's edge, one group, an end off a multiple of 8,
a table gaining a level, a table under a root) plain and encrypted,
audited against the bitmaps and then filled past the old size; power
lost at every write of a grow, torn and clean, 1 of 2 outcomes each
time and audited; and a sparse 8 GB device to take the table past one
root and grow it again. `format` builds a large volume's bitmaps a
byte at a time now, not a bit.

**One way to make a user.** There were two (`enroll` for the first
user, `apply` for a description's) with the sealing written twice and
the budget parsed in three places, and none after first boot. Now:
`SessReq.add_user { name, pass, policy }`, answered by one function
(`makeUser`, which `apply` calls too). The unbadged holder may ask
while there is no user, and gets an administrator; an administrator's
session may ask at any time; nobody else. `policy` carries the disk
limit and the administrator bit. `enroll` (first-boot window),
the console's first-user questions and `user-add` (a session) are
that request; `user-limit` (`set_disk`) changes the limit, which the
home takes at its next opening. The home service is told the limit as
its start argument, the way a session is told its user's name.

**The bug this found: a file past 256 MB damaged itself.** Before
publishing I ran the Pi's case once at its scale (a 16 MB home grown
to 100 GB on a 128 GB disk, under KVM) and the grow failed: the
system volume gave back a hole where the home's new group table had
been written. It was not the grow. `origFileNodePtr`, which a commit
uses to find the old copy of a node it is rebuilding, walked the old
tree with `d % ptrs_per_block` and no check that the old tree was
tall enough to have that node at all. In the commit where a file's
tree gains a level, the first node of the new part does not exist in
the old tree; the walk wrapped and answered the node 256 places
back. The new node was built from a copy of it, sharing its
children, and the old one was freed while the tree still pointed at
it. A few commits later its sectors were handed out again. So any
file written past 256 MB (two levels to three), or past 64 GB, was
damaged near its start, some commits after the write that did it.
`origObjmapNodePtr` had the same walk: the 8,193rd object on a volume
would have done it to the first 32 objects, the root directory among
them. Nothing had written a file that large or made that many files:
the largest thing on any volume was a 53 MB system image, and a home
was 8 MB. A home is now a file of gigabytes, which is why it showed.
Both walks refuse a node the old tree could not hold. Tests that fail
without the fix: a file taken across each edge and churned, audited;
the object map taken past 8,192; a near-and-far write pattern, every
block read back; and the Pi's case itself as a host test (a volume in
a file of another volume, 16 MB to 100 GB, every read held against
what was written).

Lessons: (0) Run the real case at the real size once before it goes
to the real machine. The drill's 16 MB to 24 MB passed, the host
tests passed, the gate was green, and the Pi would have been told
"NOT grown" at its next sign-in, by a three-month-old bug two layers
down. (1) A constant with a comment saying it does not matter is
worth one grep before it ships to a real disk. The design note was
written from the comment and not from the code. (2) `makeUser` took a
name and built the path; `apply`'s view is `conf/`, not `conf/users/`,
and the drill's users were made where no login looked. It takes the
path. (4) The first grow read its new table back to count free
space after the superblock was written; when that read failed the
volume had grown and said it had not. Nothing after the superblock
may fail. (3) A leak "cleaned up in the next transaction" was the first
design for the old table's blocks; a crash sweep with an audit would
have failed it, which is why the chain is closed inside the one
superblock write instead.

### What a volume was told is on the medium within two seconds (as built, 2026-12-10)

The user set a time zone, the machine was restarted, and it was back
on UTC. The zone is a 30-byte file in the home. A volume committed
when 144 blocks were dirty, or at a `sync`; a home is synced when its
session ends; and nothing else ever made a small write durable. A
saved setting waited in memory for the next large write or the
sign-out. A restart from the serial console (which is how I had told
the user to install that update), another administrator's restart, or
a loss of power took everything every open home had been told since
sign-in. The system volume was the same, with init's sync before a
power-off as its only barrier: a crash took whatever small writes had
come since the last large one, however old.

Now the filesystem service binds a notification and, after an
operation that leaves the volume holding something uncommitted, arms
it for two seconds; when it rings the service commits and disarms it.
No periodic wake-up: an idle volume has no bell. A home's commit is a
write to a file of the system volume, which is then bound by its own
bell. `guishellro` waits for bob's home to say it committed his zone
without his signing out. I cannot see the Pi and did not reproduce
the loss there; this is the only path I found by which a saved
setting does not survive, and it was certain to lose it for that
sequence.

**Open homes at power-off (the same day, asked for by the user).** A
restart from the machine's own init destroyed open sessions without
their homes being asked to sync, so the last two seconds of a home
could still go. The homes are the users service's and nobody else can
reach them, so init asks it (`SessReq.settle`) before it syncs the
system volume and before anything is destroyed; the service syncs
each open home and answers. The sessions are not ended, only made
whole. The `login` drill ends that way now: bob writes a file and
stays signed in, alice turns the machine off, and the log has "1 open
home committed before the power went" ahead of the system volume's
own commit. Writing that drill found that `power` in an
administrator's console session had never reached the machine: only
the screen's sessions were listened to for it, and four of the users
service's unit files did not hand it its init to ask. Both fixed.
Not done: the settled homes are not read back after a restart by any
drill (the commit itself is mossfs's, tested there).

Lesson: "durable at logout" was written down as the home's contract
in September and read as a feature. It is a statement that nothing
is durable before logout. A contract about durability needs a number
of seconds in it.

### Sizes, written one way (as built, 2026-12-10)

Files told the user their disk had "104857600 KB available". Each
place that showed a size divided for itself: Files in KB, Activity in
whole MB, downloads in tenths of MB, `ls` with a truncating formatter
of its own. `shared/size.zig` is now the one writer (`format`) and the
one reader (`parseKb`, which a typed limit such as `20gb` goes
through): the largest unit that leaves 1 or more, three figures at
most, rounded to the nearest, and what rounds up to the next unit
written in it. `fmt-size` gives it to scripts, in every program that
runs one; `df` answers bytes (`free`, `total`) beside the old `_kb`
pair. Files, Software Update, Activity, `ls` and download progress
use it. The log does too (asked for by the user the same day), which
is why the file is in `shared`: the kernel writes its memory map with
it. A formatted line takes a size as `{f}` with `sizes.fmt(bytes)`.
Converted: what describes a thing (a disk, a card, a partition, RAM,
a home, the store's free space, an update's files, a page's body).
Left exact, in KB: what is held against a limit to find a fault (a
domain's quota at a refused spawn, the shared-memory account, an
out-of-memory report, a stack's high-water mark, the page engine's
memory accounts, the write tallies). `8 MB` for 8,252 KB of an 8,192
KB budget is the wrong answer to the question those lines exist for.
Not done: the decimal mark is a full stop in every locale.

### The kept log, and Logs (as built, 2026-12-10)

Asked for by the user because there is no console channel from the
dev machine to the Pi: when something went wrong there, there was
nothing to show. The Console app read the kernel's ring, live, and the
ring is in memory: a crash, a hang and a power cycle took the evidence.
Then, the same day: "a complete logging lifecycle", limits by age and
size, old logs compressed, room left to send logs to another machine
later, and "keep this pleasant to use and tidy".

**Who owns what.** A new service, `logkeep` (`user/logkeep.zig`), is
the one reader of the ring for keeping and the one writer of
`state/log` on the system volume. Its unit gives it `introspect` (the
existing `log_read` path; no new syscall) and a read-write view of
that one folder, nothing else of the filesystem and no network. It
runs in the profiles with a system volume of the machine's own
(`serial`, the Pi's; `guishell`, the desktop's); the view is optional,
so a boot whose volume does not come up starts it and it says once
that nothing is kept. Nothing falls back to memory. The kernel is not
in the path and was not changed: a panic's tail is not kept, and that
is said in every place that describes the keeping.

Reading: two capabilities, both following `staging`'s pattern. `logs`
(CapTag 47) is a read-only view of `state/log`, which init hands the
users service and the users service derives for an administrator's
graphical session alone; the session's init derives one per unit (a
view has one holder's buffer). `logctl` (CapTag 48) is the keeper's
control endpoint: the keeper mints a badged copy of its boot channel
and hands it to init with `ready` (`takeExport`, as the network
service does), and the users service passes it to the same sessions.
Deletion and the limits are requests to the keeper over it; the
session never holds a writable view of the folder. Init keeps the
unbadged channel and asks `flush` in `shutdown()`, after the users
service has committed the homes and before the filesystem's last
commit, so a restart from the menu loses none of the boot; the
restart drill's first boot is read back with init's
`power request: restart` line in it.

**The lifecycle.** Written (once a second, or when a 64 KB batch
fills; from the ring's first byte at start, with a line saying how
many bytes the ring had already dropped, if any); trimmed (a boot
holds `max_boot`: its first half in segment 0, then segments of a
quarter, the newest two kept, numbered 1 to 99 round, each header
naming the one before it so a reader orders them and sees a gap); let
go (at start, on each new segment, every ten minutes and when the
limits change: past `keep_boots`, older than `keep_days`, or the folder
past `max_total`, oldest first, never the current boot, never an
undated boot by age); forgotten on request. `lib/logkeep.zig` holds
the names, the record format, `place` (segments) and `forget` (the
limits), host-tested.

**The format** (version 1, plain text): a header line per segment,
`# moss-log 1 boot= seg= after= first= build= board= started=`, then
`seq +uptime wall [source] message`. The ring's stamp is either the
time since boot (`+12.345`, before the clock is known) or the wall
clock's time of day; the keeper turns each into both, taking a time
of day on the day that puts it just before the moment it read it
(`upMs`), which is exact while the ring holds less than a day. Boot
and sequence number are a cursor: a shipper to another machine would
be a domain of its own with a network capability the keeper does not
have, reading the kept folder read-only (`logs`) from where it left
off. The kernel's lines carry their level; a program's line has no
level, and none is invented.

**The limits** live in `state/log/limits.msh`, written by the keeper
alone (beside, then renamed; a leftover is settled at start). The
brief was `conf/app/log.msh` through `sysconf-write`; the keeper would
then need a view of `conf/app`, which holds `wifi.msh` with the saved
networks' keys, and there is no narrower give for one file. The
session reads the file through `logs` (`log-limits`) and changes it
through `logctl` (`log-limits-set`), whose values are clamped by the
same `clamp` the keeper uses. Defaults 8 boots, 30 days, 2 MB a boot,
16 MB in all; at most 100, 3650, 64 MB, 1 GB.

**Compression was not built.** mossfs compresses every block it writes
with LZ4 unless the volume's compression is `off` (`fs-compression`),
so a log file is already stored about as LZ4 would store it; a second
LZ4 pass by the keeper would save almost nothing on the disk and add a
container format, a crash-safe rewrite and a decompressing reader. The
sizes the limits count are of the text, which over-counts the disk.

**Reading** (`user/logread.zig`, moved out of `workcmds`): `log-rows`
gains optional `boot` and `source` and answers the sources present;
`log-boots`, `log-text`, `log-limits`, `log-limits-set`, `log-forget`
are new. A kept boot is scanned once per change of (boot, size,
filter, source), only the newest 300 matching lines held (it was 400). The scans'
memory (two row stores and a 256 KB text ring) is a shared-memory
region made on first use: in .bss it would be charged to every script
runner at spawn, and the interpreter's box pool is 1 MB in all.
`log-text` is what Copy and Save use: the newest whole lines that fit
(the clipboard client takes 4 KB; the Save dialog 256 KB), a kept
boot's header first when saving.

**Logs** is the Console app renamed (the unit file stays
`console.msh`: drills and a user's own `conf/units/` name it), with a
split: boots and sources on the left, the table and the line below on
the right, Copy line, Copy shown and Save… (through the picker: the
app holds no view of the home) under it, the kept use and Forget… and
Limits… under the boots, each with a sheet. Drills: `restart` now
boots its disk twice: the second boot's alice opens Logs, picks boot
1 (136 lines), filters to the Restart that ended it, saves it through
the Save dialog and forgets it through the keeper; `guishell` copies a
line as alice and sees the kept log; `guishellro` sees bob handed
neither the grant nor the kept log on a disk that has one.

Found on the way: Logs ended "out of memory" in `guishell` on its first
render, with the render scratch (512 KB) "full" and a 768 KB request
refused. The scratch was an arena over a fixed buffer, and an arena's
nodes grow by half again: a render that used about 300 KB had asked
for nodes summing to the whole buffer. The buffer is a bump allocator
already and is reset whole after each render, so it is used directly
now (`guieval.Epoch`): the same 136-row view peaks at 125 KB, not 247.
A row costs about 1 KB on a window's first render and half that after,
so the table holds 300 rows (it held 400), and the selected line is
kept in the state when it is clicked rather than found among the rows
at every render. The users service's unit had sixteen gives, init's
limit; a seventeenth made the unit invalid and the desktop never came
up (`max_gives` is 20 now). Every application written in msh logs as
`mshrun`, so the source picker does not tell one from another.

### The kept log: trouble at once, whole boots saved, names, zones (as built, 2026-12-10)

The finishing round on the kept log, agreed with the user.

**Trouble is written at once.** A line was on the disk up to three
seconds after it was logged: up to a second for the keeper's batch,
then up to two for the filesystem's commit bell. The keeper now reads
the ring four times a second (a read that finds it where it was is one
call and nothing else), still writes once a second, and when it reads
a line that says something went wrong it writes at once and asks the
filesystem to commit (`sync` on its own view: what `shutdown()` and a
saved document already use; any view may ask). "Something went wrong"
is only what the system already says reliably (`logkeep.isTrouble`,
tested against lines from the drills' logs): the kernel's `[warn ]`
and `[error]` (a fault and the killing, its frames, an SMMU refusal),
the kernel's `spawn by X refused:`, init's `unit died`, `essential
unit exited`, `drill step failed`, `step failed`, a program's `: out
of memory`, and `gui: update crashed`. A unit that is closed exits 0
and ran out of restarts the same way as one that failed, so init now
says which: `init: unit failed (exit N) and has no restarts left` for a
non-zero exit (trouble), the old line for exit 0 (not). Programs'
own warnings carry no level in the ring and are not matched. `Pace`
bounds it: one forced commit each 250 ms, eight in ten seconds, then
the usual pace until the window has passed, said once.

No kernel change: the ring has a doorbell only for the console's
owner (the UART driver claims it), and a second claimant is not what
it is for. The windows are therefore: a trouble line about 250 ms
plus a write and a commit; any other line up to about three seconds
and a quarter. Measured, not just argued: `gboom` kills the machine
one second after its window's update crashes, and its second boot
reads the crash back from the first's kept log; with the forced commit
turned off (`burst = 0`) the same drill read "no".

**A whole boot saved.** The Save dialog's 256 KB is the file picker's
buffer (`shared/filepicker.zig`, `max_bytes`), the size of one
document moved through it. The picker now also takes `append` (the
same client, the document it saved last, its end; `last` commits):
`log-save` saves an 8 KB first part through the dialog, then the rest
256 KB at a time, so a boot of any size is never held whole by the
app or the picker. The app still holds no view of the home and the
session none writable of `state/log`; the picker still writes only
the file the user chose. Parts after the first are not one
replacement: a stop in the middle leaves what was written. A line cut
short in the middle of a character is written with `?`, as the
picker saves UTF-8 only. Saved text is UTC, and its first line says
so.

**Names.** A domain's name is the image header's, which the kernel
reads from the stage its spawner hands it. The stage is the spawner's
to fill, so init now writes a script unit's own name there
(`nameDomain`): the parent names the child as it chose its image, and
a program cannot name itself. The log's sources are `console`,
`topbar`, `calculator` rather than `mshrun`; workers a script spawns
are still `mshrun`. Nothing in the drills read the old source.

**Zones.** The locale service answers `at` (an instant's offset and
abbreviation in the session's zone, the `now` reply for another
time); Logs is handed the locale channel and shows each time on the
session's clock, asking once per hour of log, and names the zone in
the column's title. Records and saved files stay UTC.

### The kept ring: a boot's end recovered after a reset (as built, 2026-12-10)

The kept log lost what the machine did after the keeper's last write:
a panic's own lines, the second or so before a hang. A userspace keeper
cannot keep what is logged after it stops. The kernel can keep it in
memory, as long as the memory outlives the boot: pstore's idea.

**What the kernel does.** It still only appends to its own log, in its
own memory; it never writes a disk. `print` feeds every byte to a line
assembler, and each whole line is appended, framed, to a half of the
*kept ring* (shared/keptring.zig): `len u16 | sum u16 | pos u64 |
text`, `pos` being the line's place in the live log (bytes written
before it, monotonic from boot), the sum a 16-bit Fletcher. The header
carries magic, version, size, a random boot `nonce`, a generation, the
flags (`panicked` with the seconds since boot, `clean_stop`), `tail`
and `head`, and a check over the fields that do not change. Appending
moves `tail` past the records it overwrites, writes the bytes, then
moves `head`: a stop at any instruction leaves a valid prefix. Two
halves: each boot writes the one the previous boot did not, so the
previous ring stays in place, read-only, until released. No new lock:
the append happens under the log's own spinlock, already held by
`print`; the cost is a copy and a sum per line.

At boot, before the allocator runs, the kernel takes the port's range
(`platform.Info.kept_ring`, the one HAL addition; the port has already
reserved it), picks the newest valid half (`pick`), walks it
(`Walk`: every read bounded, a record that does not check ends the
walk, its offset reported), begins its own half in the other, copies
in the lines logged so far, and says what it found in one line. The
walker is host-tested against garbage, truncated regions, heads out of
range, lengths past the end, wrapped rings, and a last record torn at
every byte. On a panic or a requested stop the kernel sets the flag
and cleans the region from the caches (`cpu.cleanToMemory`, `dc cvac`
on aarch64; x86's caches are coherent with a reset).

**The ABI**, one selector on `log_read`'s fifth argument, same
`introspect` authority, no new capability: 0 the live log, unchanged;
1 the previous boot's records from position `from`, as `pos text`
lines; 2 a `keptring.Info`; 3 release (zero) the previous records.

**What the keeper does.** At start it asks for the info. If the ring
holds a previous boot, it looks for it by nonce in the newest kept
boot's newest segment header (format 2 adds `nonce=`), takes the
`pos` of that segment's last record (format 2 records are
`seq@pos …`), and appends the ring's records past it: as they are
after a clean stop; between two `[logkeep] recovered:` lines after any
other, so the boot is listed as "ended by a panic" or "stopped
unexpectedly". A boot it never saw (one that stopped before the
keeper started) becomes a boot of its own, numbered before the
current one, `recovered=1` in its header; boot numbers are the
folder's, not the machine's. Then it commits and releases the ring.
The limits apply as to any boot, and a recovered boot is at most one
ring (128 KB).

The coordinator asked for the kept `seq` to be the kernel's sequence.
The kernel's own position is better: it is already what `log_read`
returns as `start` for the live log, so the keeper knows every live
line's position without a new kernel counter, and it is the ring
records' `pos` too. Format 2 keeps the keeper's line count as `seq`
(what `lines` is) beside it. No file per boot.

**Per port, as found** (each in QEMU, with the boot line as evidence):
- aarch64 `virt`: a reset reloads the image and the tree at the
  bottom of RAM and leaves the rest. The range is the top 256 KB of
  RAM below 4 GB. The `restart` drill's second boot: "previous ring:
  found 8772 bytes, 146 records … at 0x5ffc0000, stopped cleanly",
  the keeper adding 9 lines; Logs then counts 146 lines of boot 1,
  each once.
- x86_64 OVMF and Limine: the first choice, the top of usable memory
  below 4 GB, moved between boots (0x1db70000, then 0x1db90000: the
  firmware lays the top of low memory out a little differently each
  time). 32 MB into the first usable region of 64 MB or more is the
  same place each boot and survives: "found 9999 bytes, 174 records …
  at 0x3780000".
- Raspberry Pi 5: not testable from here. The range is the top of RAM
  below 4 GB, refused (with the reason in the line) if firmware's
  reservations, the tree or the image overlap it. Whether the
  bootloader leaves RAM alone across a reset, and whether the last
  lines before a reset not asked for (no cache clean) reach memory,
  is what the line will say.

**`panic=reset`**, a boot argument, default off on every image: after
printing, a panic resets the machine instead of halting its core. The
loop guard: when the previous boot panicked less than 60 s after it
began, this boot halts on a panic (and says so at boot), so a machine
that panics early every time does not reset forever
(`keptring.resetAllowed`, host-tested).

**Drills.** `restart` is now one QEMU across the reset (`warm`: the
runner reads the second boot's log after the first's pass line), and
asserts the ring was found, stopped cleanly, the keeper added only
lines it did not have (each init's `power request: restart` twice, not
four times; the kernel's reset line once). `keptring` (aarch64 and
x86_64) boots three times: a panic before userspace (the keeper never
sees it; the next boot makes it boot 1 from the ring alone), then a
panic ten seconds in (halted by the guard; the runner resets it over
QMP), then a check that both are in the kept log and marked.

**Cost.** 256 KB of RAM reserved on a port that keeps a ring. Released
records are zeroed but their half is not given back to the allocator:
the next boot writes it, and the leak bar measures free memory across
a drill, which a release in the middle would change.

Found on the way: a panic halts only the core that panics; the other
cores run on (the `keptring` drill's second boot kept running its
check after "core halted"). `waitLogN` failed every drill at the first
"KERNEL PANIC" even where a panic is the point; it now respects
`panic_is_failure`.

### How full a home is (as built, 2026-12-10)

Asked for by the user: "display home usage as a percentage. maybe a
bar in the files app?" A home's size less its free space is not what
it holds: with no limit its size is the disk's, and its free space is
never reported as more than the disk has left, which other homes and
the system use too. So the filesystem service reports what the volume
itself has in use (its own blocks, bookkeeping included) in the
unused bits of `statfs`'s flags, `df` answers it as `used`, and Files
shows "60 KB used, 5.1 MB available" over a bar of used against used
plus available. Not done: an administrator cannot see another user's
use (a home's use is known to its own service, which runs only while
its user is signed in); a new home shows a few megabytes used before
anything is put in it (its bitmaps).

### Permissions: what each application can reach (as built, 2026-12-10)

The sixth and last of the applications the user chose. On another
system this is a list of switches: what a program asked to be allowed,
out of everything it could otherwise try. Here there is nothing a
program could try. It reaches what it holds, it holds what its unit
file says, and the session's init made that so when it started it.
So the window has nothing to enforce and nothing to guess: it asks
the init that did the handing.

`InitRequest.unit_grants { index }` answers one unit as an mshl
record: the kernel grants its unit file names, and each give with how
it came (`session`, `unit`, `fs`, `init`), which one, whether it can
write, and whether the session had it to give. `unit-grants` is the
command; the script turns each give into a sentence ("Your whole
home: read and change every file in it"; "One document at a time: the
one you open with it").

What it shows that a list of switches cannot: that the list is
whole. Files' reach includes the home; Pictures' is one picture at a
time; Calculator's is the screen and the clipboard and no file at
all. And what was asked for and not given (`held: false`) is listed
apart: for a user who is not an administrator, Software Update asked
for the machine's init and did not get it.

It does not change anything. A grant is the system's description of
the program; changing it is editing a unit file, an administrator's
act on the system volume, and a per-user override of it is a design
(what a user may take away from a program, and how the program is
told) that this window does not settle by having a switch.

Not done: grants made while a program runs (a document handed over
by the picker, a share accepted) are not in the unit file and are
not shown; the machine's own units (drivers, services) are not
listed, only the session's; nothing can be changed.

### Disks: what there is, read and not changed (as built, 2026-12-10)

The fifth of the applications the user chose. It shows three things,
each from the domain that owns it, and changes none:

  - **the system volume**: its size, what is free, whether it is
    encrypted. `df`, through a view of the settings layer that
    cannot write. A unit file can now ask for a session's view
    read-only (`{ tag: view, session: conf, ro: true }`); before, a
    program that wanted the volume's size through that view would
    have been handed the settings to change with it.
  - **the disks and their partitions**: `disks`. The machine's init
    holds each partition service's channel already (it asks them for
    partitions on its units' behalf), so it answers
    `disk_info { disk, slot }` by asking the service and relaying
    three numbers. Only the machine's init does; a session's own
    refuses. No channel to a disk is handed out by it. The partition
    service gained `disk` (the whole disk's size, and whether it has
    a table).
  - **each user's limit**: `user-list`, the session manager's.

**Not in it, on purpose: unlock, format, partition.** Each is a
write to a whole disk or a partition, and the question each raises is
who holds that disk while it is written and what happens to whoever
held it before (a filesystem service is the one writer of its
partition, invariant 11). The installer answers it for one case by
being a unit of its own that is given the whole disk and nothing
else. A window that formats is a second answer and should be decided
as one, not arrive as a button.

Drills: `update`, whose disk is a card's (a boot partition and a
volume), lists it and checks both partitions' kinds, the boot
partition's place and size; `guishell` opens the window and finds
the volume and both users' rows.

Not done: a partition's name and which one the system volume is;
a home's use against its limit; disks the system has no partition
service for; anything that writes.

### Calculator: arithmetic that is right (as built, 2026-12-10)

The fourth of the applications the user chose, with one instruction:
"We should be careful with the calc because it'll need to be correct.
I remember reading articles about how androids calculator is much
more accurate than ios."

**No floating point.** `lib/calc.zig` keeps every value as a fraction
of two whole numbers of any size (the standard library's big
integers; its own fraction on top, in lowest terms with a positive
denominator). Sums, differences, products, quotients and whole powers
of fractions are fractions, so nothing is rounded while a sum is
worked out. `0.1 + 0.2` is `0.3`, `1/3*3` is `1`, `1e20 + 1 - 1e20`
is `1`.

**Writing the answer** is the one place a number is shortened, and it
is not rounded there either. Digits come from long division; every
digit written is a digit of the value. A value that ends is written
whole. One that repeats is found by a remainder coming round again
and written with the repeat in brackets (`0.(3)`, `0.1(6)`,
`3.(142857)`), which is the whole value too; the repeat is said to
begin as early as it does (`0.(09)`, not `0.0(90)`). One too long
for the room is cut and ends in `…`.

**Roots, logarithms and trigonometry** (the same day, second pass).
Their answers are not fractions, and computing them to some digits
and then calculating on with those digits is how a calculator comes
to say `√2 × √2 = 1.9999999999999998`. They are done the way
Android's calculator does them, in two layers.

*A symbolic layer keeps common answers exact.* A value is `q × irr`:
an exact fraction times one of `1`, `π`, `√n` (n whole, its small
square factors taken into `q`), `e^r` and `ln r` (r a fraction, above
1 and not a power of anything smaller: `ln 8` is `3 ln 2`,
`ln(1/2)` is `-ln 2`), or a tree, the expression that makes it.
Arithmetic simplifies where the kinds allow and otherwise builds a
tree: `√2·√8 = √16 = 4`, `e^a·e^b = e^(a+b)`, `2π + 3π = 5π`, a power
of a fraction is exact when the root is (`(-8)^(1/3) = -2`), `ln e^5
= 5`, `e^(ln 5) = 5`, `log x = ln x / ln 10` (so `log 1000 = 3`),
`sin`, `cos`, `tan` of a multiple of π/6 or π/4 come from a table,
and `asin`, `acos`, `atan` of the table's values go back to multiples
of π. A fraction to a fractional power that is not exact is kept as
`e^(c ln b)` and recognised again, so `(2^(1/3))^3` and
`2^(1/3)·2^(2/3)` are `2`. A tree equal in structure to another adds
to it (`sin 1 - sin 1 = 0`). The window shows these exact forms under
the digits (`2√2`, `3π/4`, `e^3`).

*A tree is turned into digits by interval arithmetic.* Each node is
worked out as a pair of binary fractions `m·2^e`, one at most the
value and one at least it, each kept to `p` significant bits and
rounded the safe way: low ends down, high ends up. `exp` reduces by
`k ln 2` and sums its Taylor series; `ln` writes `x = f·2^E` with
`3/4 ≤ f < 3/2` and sums `2 atanh((f-1)/(f+1))`; `sin` and `cos`
reduce by quarter turns of π and sum their series at one point of the
interval, then widen by the interval's width (neither moves faster
than its angle); `atan` halves its argument with `atan x = 2 atan(x /
(1 + √(1+x²)))` and sums the alternating series; `asin`, `acos`,
`tan` come from those; `π` is Machin's `16 atan(1/5) - 4 atan(1/239)`
and `ln 2` is `2 atanh(1/3)`. Every series is summed in fixed point,
a low and a high sum, with a bound on the rest added: twice the next
term where the terms are positive and at most halve, the next term
itself where they alternate and fall. Each bound is written beside
its loop.

Why intervals and not what Boehm's constructive reals do (each
operation works out how many digits its arguments must give it):
there every operation carries its own error analysis, and one wrong
one gives a wrong digit with nothing to show for it. Here each
primitive only has to be right about its own interval, which is a
local and checkable claim, and the answer checks itself: whatever
went into it, the value is between the two ends. A step that is
less careful than it could be costs digits, which are found missing
and asked for again with twice the bits; it never costs a wrong one.

*Writing.* The two ends are written in decimal, cut; where they agree
on the figures asked for, those digits are the value's, and are
shown followed by `…`, as a long fraction is. If not, the bits are
doubled, up to `max(4 × first, 4096)`. A value that sits on a digit
boundary the symbolic layer did not catch (`sin(1)^2 + cos(1)^2`,
exactly 1) never settles; after the last try it is written as the
shortest decimal between the two ends and marked `≈` (`approx`), the
one answer whose digits are not promised. A division by an interval
that holds zero, or a root or logarithm of one that reaches below it,
is retried the same way and, still undecided at the end, refused as
`cannot_tell` rather than guessed. Bounds: `e^r` with `|r|` past
100,000 is `too_large`, as is any end past `iv_max_bits` (2^40 bits)
either way, a value nearer zero than `max_bits` bits where a function
would work in that many more (`sin(2^-(10^7))`), and
an interval that at the last try is still too wide for one digit
(`e^10000 + 1 - e^10000`: the 1 is 14,000 bits below the rest);
trigonometry of angles past 2^20000; trees deeper than 400. A
fraction goes in with as many bits after the point as the others
have in all, so `sin(10^5000)` is worked from the right angle.

**Tests.** 2,500 expressions made at random and worked out with
Python's `fractions.Fraction`, which shares no code with this
(`tools/calc-fixture.py`): the answer must be the same fraction, and
when written whole and read back must be the same number. The two
languages each apply their own order of operations to the same
tokens, so precedence is held to Python's. They agreed at the first
run. Cut answers are held, digit by digit, against one big division.
The size of a value is bounded (400,000 bits) and a power is checked
against the bound before it is worked out: `9^9^9` is refused, not
attempted.

The irrational part is held to Python's `decimal` at 160 digits
(`tools/calc-irrational-fixture.py`; mpmath is not on the machine).
Roots, `exp`, `ln` and `log10` are decimal's own; π is the
Gauss-Legendre iteration, sin and cos their series after whole turns
of 2π, atan and asin Newton's method on those, so none is made the
way this file makes it, and the script checks them against each other
(Machin, sin² + cos² = 1, 4 atan 1 = π) before it writes anything.
446 expressions (46 chosen, 400 random over every function inside its
domain) to 50 figures must be the start of the reference's 60 cut
digits; 320 single function values must lie inside the interval at
64, 128 and 256 bits, which must narrow each time. Beside them: sixty
sums that must come out as exact fractions, the `≈` cases, every
refusal, and the hard values' time.

**Whole powers too large to be exact** (third pass, the same day).
`(1 + 1/1e9)^1e9` was refused as `too_large`: a fraction to a whole
power is worked out exactly, and that one has billions of digits. Its
first thirty are no harder to have than `e`'s. A whole power whose
exact answer would pass `max_bits` (or whose exponent does not fit a
u32) is now kept as the power, a `.powi` node, when the exponent fits
an i64, and worked out as an interval by repeated squaring, outward
rounding at each step (about log2 n bits more than the answer, which
the doubling loop supplies). A negative base takes its sign from the
squaring; a negative exponent is one over the power. The same holds
for `(q·√n)^k` and `(q·π)^k`; powers of e keep their own bound.
Small powers stay exact fractions (`2^10 = 1024`, `(2/3)^3 = 8/27`).
The interval engine's magnitude bound is its own, `iv_max_bits` =
2^40 bits either way (two exponents' sum stays far inside an i64),
not `max_bits`; so `9^9^9` is `4.28124773175747048036987115930…e+369693099`
in 2 ms, and `2^(10^7)` is `9.04981730636080030139640266770…e+3010299`,
both against Python's `decimal`. Writing such a value never builds
its integer: an interval past `max_bits` is divided by an interval
power of ten (`decScaled`) and the shift added to the exponent; the
`≈` path does the same. Still refused: an exponent past an i64
(`2^(2^70)`), a magnitude past 2^40 bits (`9^9^9^9`, `pi^(10^12)`).
`10^(10^6)` is exactly on a digit's edge and comes out `≈ 1e+1000000`,
honest but not the `1e+1000000` it is.

**The window** keeps the sum as text and asks `calc` for its value.
An answer is carried forward as the sum that made it, in brackets,
never as the digits it was shown with: a third carried forward and
multiplied by three is 1. `guishell` presses that out on the keys.

Rebuilt the same day (the user: "We should also improve the
calculator display"). At the top, one panel, every line at its
right: the last sum, small and muted; the field the sum is written
in; the answer in the new `display` text role (36 logical pixels, the
title family); and a line on how exact it is (`exactly 1/3`, `exactly
π`, "It goes on: every digit shown is right.", or why a sum is
refused). The answer `shrink`s: too wide for one line of the display
role it is drawn in the title role, then in body text, wrapped, and it
keeps the height of one display line either way, so the keys never
move as it changes; a 30-figure answer is two body lines at most,
which fit. Below, a 5-column grid of keys that fill their cells:
three rows of functions (`inv` turns `sin cos tan ln log` into `asin
acos atan exp 10^x`; `π √ x² ^ ( ) ° e`, and `ans`, the last answer
as its sum), then digits raised, operators accented, `C`, `Del` and
`Copy` quiet, `=` the primary fill. A function key writes its name and
a bracket (`sin(`); a key that begins a value (a function, `√`, `π`,
`e`, `(`, `ans`) pressed after one (a digit, `)`, `π`, `e`, `%`, `°`)
writes a `×` first, so 2 then π is `2×π`: `calc` itself takes no
multiplication by juxtaposition, deliberately. Beside the keys, the
history: the last eight sums and answers, newest first, a `list`; a
row pressed brings its *sum* back into the field. Maximized, the grid
grows (every row taller, every key filling it) and the history takes
the height beside it. `guishell` presses `0.1+0.2`, `1÷3` then `×3`,
`1÷0`, `√2×√2 = 2` and `π`, takes the screenshot with π cut to 30
figures and five sums in the history, presses the fourth row and `=`
(`1÷3 = 0.(3)` again), maximizes and checks `=` moved down with the
grid, then types `sqrt(8)/sqrt(2)`.

What the toolkit gained for it, each a general option documented in
`gui.md`: a **`display` font role** (a fourth `FontRole`, served by
fontsvc at `display` in `font.msh`, so the accessibility scale and a
user's layer apply to it like the others); a label's **`shrink`**
(above) and, wrapped, its lines aligned by its `align`; a button's
**`fill`** (as wide as its place and as tall as any height offered
beyond its own) and two **variants**, `quiet` (flat, the surface
colour) and `accent` (raised, the label in the accent colour); a
field's **`align: "end"`** (text that fits sits at the right end; the
click that places the caret subtracts the same shift, `paint.fieldShift`);
and a **grid that grows**: with `grow` on the grid it takes the height
it is offered and shares the extra evenly among its rows, offering each
cell its row's height. A grid without `grow` is never offered height,
so every existing grid lays out as it did (host test in `layout.zig`).
The shared glyph atlas has no eviction; the display role at 1.5× (54
pixels) took the guishell session's shelves to row 178 of 512.

Lessons: (1) msh strings have no `\u{…}` escape; a key labelled
`u{00f7}` was the result, found by the drill not finding the key.
The characters themselves go in the script. (2) msh has no way to
take a character off a string; the delete key is a command
(`calc-back`) because of it, which is a gap in the language and not
a design.

Lessons from the second pass: (3) the rule first written for `≈`,
"the shortest decimal both ends round to", wrote `tan(atan(3.7))` as
`≈ 4`: at one figure both ends do round to 4. The rule that is right
is the shortest decimal *between* the ends; the decimal fixture
found it. (4) A series summed with a fixed number of bits after the
point loses a value that is itself tiny: `sin(π·10^-2000)` came out
`≈ 0`. `sin`, `atan` and `ln` near 1 now take as many more bits as
their argument has leading zeros. (5) `ln(10^100000)` took 3.6 s:
looking for it as a perfect power ran Newton's root for 46 primes on
a 332,000-bit number, and then the exact form wrote all 100,001
digits out to find it too long. Numbers past 8,192 bits are not
searched and long exact forms are not written. (6) Working each end
of an interval alone ran four series per logarithm; one series over
the interval (every term rises with the argument) halved the tests'
time. (7) The symbolic layer is products of one kind: `ln 2 + ln 3`
is a tree, so `e^(ln 2 + ln 3)` is `≈ 6`, not 6.

Lessons from the window: (8) a list's `w` is a width in pixels unless
the list `fit`s; the history's `w: 3` and `w: 2` were three and two
pixels, and every cell was an ellipsis. (9) A list's selection is an
index: with each new sum at the top, the band stayed on the row that
had been pressed and marked a different sum. The history's `key`
changes with every sum, which puts the selection back on the newest.

Not done: a sum of different kinds is a tree, so `ln 2 + ln 3` is not
`ln 6` and `(√2 + √3)^2 - 2√6` is `≈ 5`; no degree mode (`°` after a
number instead); the history is the window's alone and goes when it
closes; the display's exactness line can wrap to two lines at a
large text scale with a long fraction, and a third line would scroll
the window (none of the drills run the Calculator at 1.0× or 2×); an
answer's decimal mark and the keypad's are a full stop in every
locale, and a comma is refused.

### Exact numbers in msh (as built, 2026-12-10)

The user, after the Calculator: "it'd be awesome if we can make those
functions available to msh so we can perform exact math in
scripts/programs as well. since the OS is integrated I feel like this
should be possible". The design was put to the user and accepted
before it was built. Pure computation: no capability, no service,
nothing in the kernel. The language learns a value and its operators
(`lib/mshl.zig`); the commands that make and take one apart are in
`lib/mshexact.zig`, registered by every host through
`user/calccmds.zig`; the arithmetic is `lib/calc.zig`'s, shared with
`calc` and not copied.

**The value.** `Value.exact` is a slice of bytes: `calc.flatten` of a
`calc.Val`, with no pointer in it (each big integer as a sign, a limb
count and its limbs; a tree in prefix order). `calc.unflatten` makes
the value again. The alternative, a `Val` held by pointer, has big
integers and a tree of nodes behind it, and every place msh copies or
lifts a value (`liftIn`, `dupValue`, a box, a moved stack piece, a
compaction) would have had to follow it. Bytes are lifted exactly as
`bytes` are, by the same branch, so nothing new can dangle; `Value`
stays 40 bytes. The cost is that every operation unflattens its
operands and flattens its answer. Text (the sum, re-parsed) was the
other candidate; flat bytes are linear to read and write where a long
decimal is quadratic to parse, and text is still had where it is
wanted: `calc.source` writes the sum that makes a value, which is
what `to-data` saves. A fraction is in lowest terms, so one fraction
is always the same bytes; `valueEql` (and so `uniq`, `group-by`)
compares bytes, which is exact for fractions and "the same
expression" otherwise, and a whole number is one item with the int it
equals (`calc.flatInt` reads it from the bytes, making nothing).

**Where the work happens.** Each operator, conversion and command
makes a scratch arena on the interpreter's heap (`exactScratch`),
works in it, copies only the flattened answer into the line's memory
(`exactValue`), and lets it go. Nothing a script holds points into a
scratch. A loop of 1,000 and one of 10,000 turns of exact sums,
comparisons and `str` peak at the same heap (126,768 and 126,792
bytes; the test holds them within 64 KB).

**A value is checked when it is made.** `calc` finds a division by a
value that cannot be told from zero when it writes the answer. A
script's value is kept, so `exactValue` first runs `calc.check`: a
tree is worked out once as an interval, more bits until no step needs
to know more than it can. `1/(sin(1)^2 + cos(1)^2 - 1)` is refused
when it is made, as `calc` refuses it; `sin(1)^2 + cos(1)^2 - 1`
passes (its interval is there, about zero) and writes `≈ 0`.

**The float rule.** `exact` takes an int or text; a float is refused,
and a float on either side of an operator with an exact number is an
error, both with one message that says to write the number as text
(`exact "0.1"`) or to make the exact number a float with `float`. A
float is not the decimal it was written as, and by the time a command
sees `0.1` the lexer has made it the double; the language does not
hand a command a literal's source text, and was not taught to.
Converting silently would be exact arithmetic on the wrong number,
which is the error this exists to remove.

**Comparisons are right or refuse.** `calc.compare`: two fractions by
cross-multiplying; otherwise the sign of the difference, which is
exact when the two are of one kind (`π/2 - π/3` is `π/6`) and
otherwise worked out as an interval with more bits until it is on one
side of zero, up to 4,096 bits (about 1,200 digits). Equal values that
are not seen to be equal never come down on a side, and the line fails
saying it cannot tell. Byte-equal values are equal without working.
`match` arms that are ints compare as `==` does; `sort` and `sort-by`
compare through the interpreter (`orderOf`), a failure kept by the
comparator and raised after the sort. `int`, `float`, `round`,
`floor`, `ceil` (`calc.toWhole`, `calc.toFloat`) are decided by both
ends of an interval going to the same answer, and refused on an edge
not seen; the double is the nearest, ties to even, from a fraction by
one division with its remainder. `round`, `floor`, `ceil` of an exact
number answer an exact number (a float gives a float, an int an int);
`int` makes the int, an `err` for one that is not whole, as for text.

**Bounds.** A fraction past `max_bits` (400,000 bits) is refused by
the library as before. A kept value is also refused past 256 KB of
bytes or 2,000 nodes counted each time they are reached
(`calc.max_flat_nodes`): a tree is a DAG in memory, `x * x` shares its
child, and squaring an expression twenty times would be a million
nodes written out. A tree deeper than 400 is refused by `mkNode` as
before. Each is an msh error that says to write the value out with
`exact-write` and start again from its digits; the tests drive a
fraction squared, an expression squared and an expression summed a
root at a time into each bound.

**Cost** (ReleaseSafe, x86_64 laptop, 10,000 turns): adding a tenth
8.8 ms against 0.6 ms for ints or floats; `x * a * 7 / 3` 18.5 ms;
comparing two fractions 2.6 ms against 0.5 ms; `√2` against a fraction
28 ms (an interval each time); `str` of `1/7` 14 ms; `1/n` summed for
n to 2,000, whose denominators reach hundreds of digits, 127 ms.

**Tests.** `lib/calc.zig`: kept values round-trip through bytes and
through text for 25 values of every kind, squaring an expression hits
the node bound; `compare` exact, of one kind, by intervals, and
refusing; `toWhole` in four modes including `e^100` and edges;
`toFloat` against Zig's own constants, ties, subnormals, the largest
double, overflow. `lib/mshl.zig`, seven tests: construction and the
float refusal; every operator with promotion and refusals; comparisons
incl. one that cannot tell, `match`, `sort`, `uniq`; `str`, `type`,
conversions, shapes, data round trip; the lifetime cases (a `let` at
the prompt used on later lines, returned from a `def`, captured by a
closure, in a list and a record that outlive the line, through a
pipe and `reduce`, ten thousand turns of a loop, all released at the
end under the testing allocator's leak check); the bounds; a long
loop's peak heap. The `login` drill types six lines of it at a real
console. Every example in `docs/arithmetic.md`, `docs/msh-values.md`
and the fourteen command pages is run by the documentation test, which
runs the exact commands now.

Lessons: (1) `let x = exact "1/3"` is a syntax error: `let` takes an
expression, and a command in one goes in brackets. So does a command
followed by an operator: `exact-pow 2 3 == 8` reads `==` as an
argument. Every example was written wrong once. (2) A value that
divided by an undecided zero was made without complaint and failed
only when shown, as `<exact: cannot be written>` at the prompt: the
library only finds out when it writes. Hence `calc.check` at every
made value. (3) The documentation test runs a page's examples on a
host of its own, which had none of the shell's commands; the exact
commands were moved into `lib/` so the examples that teach them are
run, and `cmdref`, which finds a family's commands by the quoted words
in its source, was given `lib/mshexact.zig` as a second source for
Arithmetic. (4) A repeat is written only when it fits in the figures:
`1/7` to four figures is `0.1428…`, which a page had promised as
`0.(142857)`. (5) Fourteen new command names change what
Tab does: `ex` alone completed to `exit`, and now stops at `ex`,
since `exact` and its family begin with it. The `terminal` drill typed
`ex` and Tab and hung, on both machines; it types `exi` now. A user
used to `ex` Tab will meet the same.

Not done: plain decimals in a script are floats, and whether they
should be exact by default is the user's decision, not taken (ROADMAP);
two equal expressions of different kinds are not seen equal; `sort`
of exact numbers allocates per comparison; `to-json` refuses an exact
number (JSON's numbers are read as doubles); an exact number past
what can be written (`e^10000 + 1 - e^10000`) is kept and shows as
`<exact: cannot be written>`, `str` failing on it; the linter and the
tree-sitter grammar do not know `exact` as a shape name (it parses as
a word, which the linter leaves to the runtime), since regenerating
the grammar needs a CLI that is not installed here.

### Users: the accounts, in a window (as built, 2026-12-10)

The third of the applications the user chose. What an administrator
could do to accounts was two commands in a shell; the rest was a file
and a restart.

**The requests.** Three more to the session manager, beside
`add_user` and `set_disk`: `users` (a table; every user to an
administrator, one's own row to anyone else), `set_admin`, and
`remove_user` (the record, the standing shares, the home). The rules
are the manager's: a machine keeps one administrator, nobody removes
themselves, a user who is signed in is not removed. `set_disk` and
`set_admin` are one function that rewrites a record's policy and
keeps its identity.

**The commands** are one module, `user/acctcmds.zig`: `user-list`,
`user-add`, `user-limit`, `user-admin`, `user-remove`, `passwd`, for
the shell in a terminal and for a window's script alike, answering
`ok` or `err` with one word. The shell had its own copies of three of
them with its own words, and a script had a fourth with sentences;
they are gone. The first-boot window's `enroll` keeps its sentences
and shares the options' parsing.

**The window** (`scripts/users.msh`) holds the session's channel to
the manager and the display: no files, no network. Three tabs for an
administrator (the list with the selected user's panel, add a user,
your passphrase), two for anyone else. Removing takes two presses of
a button that says the second time what it will do.

Drills: `login` runs every command from an administrator's shell and
from bob's (who is told only of himself, and no to the rest), with
the three refusals; `guishell` adds a user with a 16 MB limit in the
window, makes them an administrator, and removes them at the second
press and not the first.

Lessons: (1) `try { command }` answers the command's own result, not
a result holding it. I had written `ok $r => (match $r { ok … })`
twice: in this window, where the inner match had no arm and the
window died on its first success, and the day before in the top bar,
where a default arm hid it and the system's default time zone was
never applied at sign-in. Fixed in both. (2) A window is sized by the
page it opens on, so the taller Add page scrolled inside a short
window and the drill's clicks at its logged positions went nowhere.
Every page lives in one scroll of a set height. (3) The command was
`users` until the reference refused it: `help users` is the guide.

Not done: an administrator cannot set another user's passphrase (a
user who forgets theirs cannot be helped, and their home could not be
opened anyway: the passphrase seals the key); no window shows how
much of its limit a home has used; the console's system shell has no
session and so none of these commands; removal is not undoable and
has no grace period.

### Calendar (as built, 2026-12-10)

The clock on the top bar is pressed for the month. The bar had menus
and labels; it has a third kind of item, a button, which fires the
event a menu item does with its id for both words, and the bar's
script launches Calendar for `clock`. Calendar is a lazy session
application that holds the locale service and the display and no
filesystem.

The month's shape is `month-of`'s to say, not the script's: the
session's zone decides what today is, and the locale decides the
names and where a week begins, so the command asks the locale
service for both (`now`, and a new `names`) and does the arithmetic
with `shared.civil`. The script lays seven columns out and steps the
month. The week's first day is not in the locale data the system
carries (CLDR's weekData): Sunday for a short list of regions, Monday
otherwise.

Not done: events; picking a date for another program; a week's first
day from data; the row with today in it is taller than the others
(today is a button, the rest are labels); the bar's button has no
hover or pressed look.

### Notices: the service, and how it knows who is posting (as built, 2026-12-10)

The first of six rounds of a notification system (the rest are in
ROADMAP's Open list). This round is the service, its protocol and its
commands; nothing draws a notice yet.

**Who owns what.** Each graphical session has one notice service
(`user/noticesvc.zig`, unit `noticesvc` in the session template): it
owns the user's list, what is in it, who posted each, the answers
waited for, and the history in the home. It is a unit of the session's
init, lazy (the first unit file that gives it starts it), and dies with
the session. A program posts through the `notices` capability, an end
of the service's channel; the top bar, from round 2, reads and answers
through `noticectl`, the control end. No other domain is involved: the
kernel carries the calls and knows nothing of notices.

**Who posted it: the introduction.** Before this, a service could not
tell its clients apart. Init handed every client of a unit the same
unbadged `chan_b`; services minted anonymous badges at a client's
`register`; and `InitRequest.connect_named` let anything holding the
session's init (most session units do) fetch any unit's channel by
name. So a notice could carry only the sender's word for where it came
from, and a program the user never allowed to post could post anyway.

A unit file may now say `named: true`. Init then never hands that
unit's own channel to anyone:

- A unit give of it (`{ tag: notices, unit: noticesvc }` in unit X's
  file) is made by an introduction. Init calls the service, on the
  service's own channel, `IntroReq.introduce` with X's unit name (24
  bytes in three words); the service mints a badge of its channel, files
  it under that name, and replies with the end; init gives X the end and
  drops its copy. `control: true` is `introduce_control`: a control end,
  also named. (`giveIntroduced` in user/init.zig.)
- `connect_named` for it is refused (`denied`), with a line in the log:
  `dial`, `launch`, `start`, and the dock's launching all ask that way,
  and the asker cannot be named (init's front channel is one unbadged
  end shared by every unit that holds it).
- The root-partition stand-in give, the one other path that handed a
  unit's raw channel, refuses a named unit.

On the service's side, badge 0 is init's: only init holds the unbadged
end, so only init can introduce. The service accepts `IntroReq` on
badge 0 and nothing else there, and serves `NoticeReq` only on badges it
minted and filed; an unknown badge is refused (`not_named`). The tags
of `IntroTag` are large constants so a service may also take its own
requests from init on badge 0 without the two colliding.

Why it cannot be forged: the name is the one init read the unit's file
under, not anything the unit says; the end is minted per introduction
and handed to that unit's boot channel only; init keeps no copy; and a
domain not given the service has no end of it at all and cannot get one
by name. A program can hand its end to another domain it spawns (a
`run` program, a worker), which then posts as the same unit: that is
delegation by the holder, the capability model's own rule, and the
scripts the Terminal runs post as `terminal` for the same reason.

What else could adopt it, by adding `named: true` to its unit file and
reading badge 0 as introductions: the clipboard (which today cannot say
which program pasted), the document and picture brokers (which mint
per-client badges but cannot say whose), and any service a later
permission prompt needs to name. Only the notice service is converted
in this round.

A drill-only unit in a session template needed a way to exist only in a
drill: a unit may say `drill: true`, and a session init keeps such units
only when its session manager says the session is a drill's (the
manager's `arg` 0x400, passed down as the session init's bit 10). Only
the notices drill's session manager says so.

**The protocol** (`shared.NoticeReq`/`NoticeResp`). Each end first
attaches a buffer, where text crosses both ways: a send in a compact
binary form (lib/notice.zig `encode`/`decode`: a version, the urgency,
the button count, the progress and expiry, then length-prefixed texts),
and lists answered as mshl data the commands parse. A poster's end:
`send` (answers the id, and whether a key updated one in place),
`list` (its own live notices), `clear` (an id, a key, or all its own),
`wait` (held until the notice is answered, dismissed, cleared or
expired, or a timeout). The control end: `rows` (every live notice),
`seen`, `dismiss`, `press` (a button's id, which answers the poster's
wait), and `changes`. A request on the wrong kind of end is
`not_yours`; every refusal carries a `Refusal` the commands put in
words.

**Learning of a change.** The service keeps a change count, bumped by
anything a reader would see (a post, an update, read, answered, gone,
a program's buttons dying). `changes { since, timeout_ms }` answers
`{ serial, unread, live }` at once when the count is not `since` or the
timeout is 0, else holds the call until it is or the timeout passes.
The bar's Zig side ticks every 100 ms: asking `changes` with timeout 0
each tick costs one register-only call and learns of a notice within a
tick; or a thread of its own can hold the call and wake at the change
itself. Either puts a banner up well inside 200 ms. The bar then reads
`rows`. (A shared page with the count in it would cost nothing to read,
but would be a second, writable channel to the service's state; one
small call a tick is cheap enough.)

**Held calls.** The kernel keeps at most eight callers of a channel
unanswered. A service that holds waits must leave room for init's
introductions and everyone's ordinary requests, so the service holds
five at most (two waits a poster, one `changes` a control end) and
refuses the sixth with `busy`. Every reply names its caller's token: the
first run of the drill sent a token-0 reply to the control end's
`attach_buf`, which the kernel gave to the oldest pending caller, the
poster's held wait; the poster read `done` as an answer it did not know
and the control end saw the service as gone. The rule was in HACKING's
sharp edges already; it is now kept by a `cur_token` set at every
`recv`.

**The list** (`lib/notice.zig`, host-tested). Limits are refusals with
reasons, never cuts: title 1 to 80 bytes, body 400, icon and key 32,
three buttons of 24-byte labels and ids (distinct), UTF-8 without C0 or
C1 controls, progress 0 to 1, expiry up to a week, `critical` from an
application refused (the `system` kind may, for the hub). 20 live
notices a sender (by unit name, so a restarted program keeps its
count); a token bucket of 10, refilled at 2 a second on the monotonic
clock, spent by every send that passes the checks (an update by key
included); 200 notices kept in all, the oldest no longer live dropped
first, and a full list of live ones refuses (`full`). A key updates the
sender's live notice with that key in place, same id, unread again. The
states: live, cleared (by the poster), dismissed, answered (with the
button's index), expired. Times are the wall clock when the machine
knows it (the history outlives the boot), else the boot's.

**A poster that exits.** The end init made for it is its alone, so its
death is the badge's: the kernel reports `client_dead` with the badge
(DESIGN, Client identities). The service drops the end, any waits on it
(the caller is gone), and its notices' buttons: they stay in the list,
without buttons, since nobody would hear a press, and `press` on one is
refused (`sender_gone`).

**History.** The session init gives the service `{ tag: view, fs:
"state/notices", ro: false, mkdir: true }`: a view of that one folder of
the home, made if missing. (That give form already existed; no new
derived session view was needed.) The whole list is written, as mshl
data, to `history.tmp` and renamed over `history.msh` on the service's
250 ms tick after a change; the home commits within two seconds and at
sign-out (`usersvc` syncs the home before it lets it go). Read back at
start through the strict data parser, every field checked as a send is;
a file that fails anywhere is refused whole (an empty list, one log
line, the file renamed `history.bad`). A notice read back has no live
end, so no buttons. A program with the home read-write (Terminal,
Files) can edit the file; accepted for now (ROADMAP).

**Commands** (`user/noticecmds.zig`, in the shell and mshrun):
`notice-send`, `notice-ask`, `notice-list`, `notice-clear`;
`notice-rows`, `notice-press`, `notice-dismiss`, `notice-seen`,
`notice-changes`. `notice-ask` answers `ok BUTTON-ID`, or `err` with a
word (`dismissed`, `expired`, `timed-out`, `cleared`, `gone`) or a
refusal's sentence; its wait ends with `gone` if the service dies,
since a call to a dead channel returns. An option a command does not
know is refused, so a script cannot pass an `origin`. Without the
capability each fails with a sentence naming it; nothing falls back to
printing or logging.

Given `notices` now: Terminal (whose shell is the host of what a user
types or sources: those post as `terminal`), Calendar (reminders,
round 6) and Software Update (an update ready or done). Not to
everything: Files, the Editor, the browser have nothing to say yet.

**The drill** (`notices`, a profile of its own): a front door with no
form signs in three times (alice, alice, bob) through a session manager
that marks its sessions a drill's. In each, `noticecheck` (drill-only,
eager, essential: its end is the session's) posts and lists (origin
`app noticecheck`), is refused an `origin` option, updates by key, is
refused by each limit with its reason, a burst by the rate and the
21st live notice by the cap, then asks four questions; `noticepress`
(control end only, no `notices`) fails to post, is refused `dial` and
`launch` of the service by name, presses the first question's button
and dismisses the second (waiting on `changes`, not polling); the third
expires and the fourth times out. One notice is kept; alice's second
session finds it with no buttons; bob's list is empty. The pass line's
leak bar covers the three sessions' teardown.

Lessons: init's `logLine` copied a prefix longer than its 96-byte line
past the line's end and the session's init died of it on the first
run; it now cuts the prefix as `warnLine` did.

Not built (later rounds): the bar's bell, list and banners, and a
compositor layer for them (round 2); a terminal notice when a long
command ends, and a Settings tab (round 3); the machine's hub (network, a failed unit, a full
home, heat) with critical notices; delivery across the fabric; notices
at a time, with Clock and Calendar reminders. The service starts lazily;
it will start with the session once timed notices need it awake.

### Notices on the screen: the bell, banners, and the top layer (as built, 2026-12-10)

Round 2 of the notification system: what the user sees. The user's
words: a banner "should be hidden after the timeout and allow us to see
them", and "an indicator for how many notifications there are".

**Who owns what.** The top bar process is the notice service's one
display client. Its unit file gives it `{ tag: noticectl, unit:
noticesvc, control: true }` (introduced by name, like every end of the
service), and nothing else new; it already held the seat's control
endpoint (`display_control`). The bell, the banners and the list are
drawn by the bar's Zig side (`user/barnotices.zig`), not by an msh
`gui {}` app: a script's `update` runs on events, not ticks, and a
banner must appear within a tick and time out by itself. The rules of
which banner shows and for how long are `lib/noticeview.zig`,
host-tested. The bar's give pulls the service up with the session, so
it is in effect eager now.

**The compositor's top layer.** gpusvc had one z order: any later or
raised window covered any surface. A surface may now be put in the top
layer by `GpuReq.top_layer { surface }`, and only through the control
endpoint. An ordinary client asking is refused (code 25, with a log
line), as is a request for a titled window, a dialog or the login
surface (22): never quietly made an ordinary surface. (A flag on
`create_surface` could not carry this: the control endpoint is
call/reply only and owns no surfaces, so the bar creates the surface on
its ordinary channel and then asks for the layer through the control
endpoint, naming it, as `set_strut` and `menu_bar` do.) A top-layer
surface:

- stacks above every ordinary surface whatever is raised (the stacking
  key is the layer, then z), and among its layer by z;
- is never focused (`top_layer` sets `no_focus`, and focus fallbacks and
  the window list skip it);
- takes pointer input on its own area only: the hit test is the same,
  so a click beside a banner reaches the window under it;
- is **not shown at all while a trusted surface is up** (the login
  form): not composited and not hit. A banner can never cover the
  trusted prompt or sit beside it looking like part of it; the secure
  strip is unchanged.

Dialogs, struts, dragging and resizing windows, the dock and the menus
are untouched: none of them is in the layer. The bar's dropdowns and the
launcher stay ordinary surfaces: they take the focus (a dropdown closes
when it loses it, the launcher is typed into), and the layer never
focuses. They can still be covered by a window that opens while they
are up, which closes them by taking the focus; noted, not moved.

**The bell.** The rightmost item of the bar, by the clock: an icon
drawn for moss in the Phosphor manner (`lib/ui/branding/bell.svg`; the
subset carried has no bell, and nothing is fetched) and the number of
live notices, in the accent colour while any are unread, muted when all
are seen, none when the list is empty. Its place is logged as
`topbar: button bell cx= cy=` and its count as `topbar: notices n= unread=`
when it changes.

**Learning of a change.** On each of the bar's 100 ms ticks (and at
most once per 90 ms otherwise) it asks `changes(serial, 0)`: one call
answered from the count. When the serial moved it reads `rows`, parses
them into fixed entries (200 at most; a scratch arena reset per read),
hands the rows to the banner rules and redraws. A banner is up within
a tick of the send. Nothing grows per notice: the entries, the three
banner slots and the list are fixed, and the bar's notice memory (the
entries and the arena, about 1.2 MB) is a shared buffer it makes when it
first has a service, not static memory, which every program built from
the script runner would have been charged for at spawn.

**Banners** (`lib/noticeview.zig`). A notice the bar has not seen, of
urgency `normal` or above, gets a banner unless the list is open; `low`
never does, and what is already in the list when the bar starts (the
history) does not. Three at most, newest on top, the rest queued in
arrival order. Five seconds each, fifteen for a banner with buttons
(a question wants an answer; the first gate run also showed five was
less than a loaded machine took to deliver a click); `critical` stays. The pointer over a
banner stops its time, and it has at least 1.5 s left when the pointer
leaves. The chosen update rules: a notice updated in place by its key
whose banner is showing is redrawn where it is and its time is not
restarted; one whose banner has gone is shown again only if its urgency
rose to `normal` or above or it gained buttons (a question should be
seen), not for a progress that moved. A notice that leaves the list
loses its banner at once. A banner is a top-layer surface, made
`no_focus` and `no_activate`; when the stack shifts, banners of the same
size are moved, not made again. Its parts: the origin's name and icon
(from the unit's `app {}` record by the name the service stamped; a unit
with none shows its unit name and the bell), how long ago, a close
cross, the notice's icon and title, two lines of body cut with an
ellipsis, a progress bar, and the buttons while the poster lives. The
cross hides the banner only (the notice stays, unread); a button is
`press` (answering the asker) and hides it; a click elsewhere on it
opens or raises the application as the dock does (`restore_titled`,
else a start through the session's init), marks the notice read and
hides the banner. If the compositor refuses the layer, banners are not
shown at all and the log says so once: a banner any window can cover is
not a banner.

**The list.** A popup under the bell, like the menus: it takes the
focus, so Escape or a click elsewhere (its focus lost) closes it, and
opening a menu closes it. As tall as its entries, up to the work area,
then the wheel scrolls. Newest first, each entry as a banner shows it
with three lines of body and a cross that dismisses the notice; "Clear
all" dismisses each one through the service; "No notices" when empty.
Opening it marks everything seen (`seen 0`) and takes every banner down;
notices that arrive while it is open appear in it and do not banner.
A click on an entry opens its application and closes the list.

**When the service is not there.** A bar not given `noticectl` (the
drills' own top bars) has no bell, said once. If a call fails, the bar
says once that the service has gone, takes its banners and list down,
shows a muted bell with no number, and stops asking: no spin, no crash.
The bar cannot get a new end: an end is made by init's introduction,
and init cannot tell which unit is asking on its front channel (one
unbadged end shared by every unit). A front channel badged per unit
would let init re-introduce a unit to a restarted service on request,
authorised by its unit file; that is the clean fix and is left open
(ROADMAP).

**Something real posts.** Software Update posts (key `update`) when a
check finds a newer version and when one is installed and needs a
restart. No button: a notice's button answers a program waiting in
`notice-ask`, and the window waits for nobody; its own Restart button
is the way.

**Drill.** The `notices` row now has the real bar: in alice's first
session and bob's, `noticecheck` posts a notice and the runner sees the
banner's line and geometry, then the banner's hide line with the count
unchanged; a `notice-ask`'s banner button is clicked at its logged
place and the asker gets `ok go`; the bell is clicked, the list has the
three notices, one is cleared by its cross and the rest by Clear all,
the count goes, Escape closes the list. Each is done at the session's
scale (1.5) and at 1.0 (`sessionfont`, as Settings does); pictures of
the banners and the list at both are kept as
`zig-out/check/notices-{banner,list}-{1.5,1.0}x.ppm`. The `comp` row
checks that an ordinary client and a titled window are refused the top
layer and chrome is granted it.

Lessons: the first drill's "the count stays" check read from before
the bar had caught up with an earlier clear, and a later one raced the
script's next post; the drill waits for the banner itself and the
script lets a tick pass. Granting the layer to a probe surface the
`comp` client reused for later focus checks broke those checks: the
probe is its own now. Under a loaded gate a banner's button was
clicked after a screenshot, and the click came after the banner's time:
the drill clicks first now, and a question's banner stays fifteen
seconds. And `guishell` failed to parse a dock pill it had logged: the
runner's `readLog` kept two copies of the whole log per poll and never
let either go, and the notices drill's long log, polled beside it, ran
the runner short until a read came back empty. The raw copy is freed
now, and the notices drill's polling reads free their own.

### Notices: do not disturb, muting, and the Terminal's long command (as built, 2026-12-10)

Round 3 of the notification system: preferences, and the first notice
the system posts on its own account for the user, the Terminal's.

**Who owns each preference.** The notice service decides what is shown,
so do not disturb and the muted sources are its own: kept in its own
folder beside the history (`state/notices/prefs.msh`, the same strict
reading and write-by-rename; a file it cannot read is the defaults, one
line, the file kept as `prefs.bad`), and changed only by a request on
one of its ends. Not in `conf/`: any application with the home
read-write could rewrite a file there and the service would not know it
changed. (The history and prefs files are still editable by such an
application between sessions; the service reads them only at start.
Recorded with the history's residual.) The long-command threshold is
the Terminal's, since the Terminal decides when to post: `notify_after`
in `conf/terminal.msh` of the shell's view (the home), merged over a
schema default of 10 s by lib/settings.zig, read when a long command
ends so a change holds from the next command.

**The banner stamp.** The rule of what may banner is decided once, in
the service (`notice.mayBanner`): `critical` always (it pierces do not
disturb and a mute; only the system may post it), `low` never,
`normal` unless do not disturb is on or its source is muted. Every row
the control end reads carries `banner` and `muted`; lib/noticeview.zig
banners a new row only when stamped, takes a banner down when its stamp
is withdrawn (do not disturb turned on, the source muted), and does not
banner after the fact when the stamp comes back. The bar no longer
looks at urgency to decide; it still uses it for how long a banner
stays. A muted source's notices are left out of the unread count
(`Prefs.counts`) unless critical, so the bell does not show them as new.
The poster is not told it is muted: a `notice-ask` from it still waits,
and its question is in the list.

**A third kind of end.** Settings needs to set preferences, and the
control end would have given it far more: every notice's text, pressing
a button for the user, dismissing one alone. The introduction mints
ends per unit, so the service mints a third kind: a unit give with
`prefs: true` is `IntroReq.introduce_prefs`, filed as a preferences end
(`noticeprefs`, CapTag 51). What each kind may ask is one table,
`notice.endMay`, host-tested: the preferences end gets `prefs`,
`set_quiet`, `mute`, `sources` (names and counts, no text) and
`dismiss_all`; the control end gets those and its own; a poster gets
neither. A `prefs: true` give naming a service that does not introduce
its clients is not made (a warning; never the raw channel). The
commands ask the control end's questions on the preferences end when
that is all a program holds, and the service refuses them (`not_yours`,
with a line naming the end): the rule is said once, in the service.
The `changes` answer grew a fourth fact (do not disturb) and a message
has three words, so unread and live share one (`counts`) and `flags`
holds quiet. The bar's list header gained the do-not-disturb switch
(control end, `set_quiet`), and the bell is drawn struck through while
it is on (`lib/ui/branding/bell-slash.svg`, the bell with a stroke, no
download). The Permissions app words the new tag.

**Settings' tab.** Notifications: the switch, each source by its app
record's name and icon (the unit's name without one; the `apps` catalog
through the init Settings already holds) with its live count and a
Muted switch, the Terminal's threshold as a five-step strip (off, 5,
10, 30, 60 s; written to `conf/terminal.msh` with the file's other keys
kept), and Clear all. The sources list is a `scroll` of five lines, so
the window, sized by its first tab, has no scrollbar at 1.0x.

**The long command: who knows what.** The shell (user/shell.zig) knows
the command, when it began and ended and how (an error line, or an
`err` answer). It holds the `notices` end (the Terminal unit's give).
The window is the terminal emulator's (`term`, unit `sterm`), a
separate domain the shell reaches only through its console channel.
Two paths were open: the shell asks the console, or the shell writes a
"finished" record in-band (an OSC 133/777 sequence) and the emulator
posts. The second would give `sterm` the `notices` capability and let
any program that writes to the terminal forge such a notice by printing
bytes. The first adds no capability: `ConsReq.focused` asks the
console whether its window has the focus, answered by `term` in a
window (from the focus events it already gets) and refused by every
console without one (uart, virtio-console, usbhid, inputsvc, the
passphrase form, the full-screen seat). The shell, after a line typed
at its prompt (only `repl`: a sourced script's inner commands and a
unit's script never pass there), when it holds `notices`, the line took
at least the threshold (0: never) and the console answers "not
focused", posts "Finished: COMMAND" with how long and the error, each
fitted by `notice.fitText` (controls to spaces, bad bytes to `?`, cut on
a character boundary with an ellipsis) since the service refuses rather
than cuts, under a key unique per completion. A refusal is logged once.
No `notices` (the serial shell) or no answer (no window): nothing, and
nothing said, since nobody asked. A program run in the Terminal can
already post as `terminal` with the shell's delegated end, so it could
post a lookalike; it gains nothing new. Clicking the notice raises the
Terminal through the bar's existing open-the-origin path.

**Drill sets.** The new row needed session units of its own, and
`drill: true` units were kept in every drill session. A unit may now
say `drill: N` (1 to 3; `true` is 1), and the session manager's `arg`
bits 10-11 name the set its sessions keep (0x400 the notices drill's,
0x800 this one's), passed down unchanged to the session's init.

**The drill** (`noticeprefs`, the notices kernel with a profile of its
own: a row that reuses a variant's kernel, as `serial+gicv2` does, so
the kernel is untouched). alice signs in twice. `prefcheck` holds
`notices` and `noticeprefs`; it is refused `rows` and `press` on the
preferences end (the service's line names it); with do not disturb on,
its notice is counted, the bell logs `quiet=on` and no banner comes;
muted, its notices are listed with unread 0 and no banner; with
neither, one banners. Settings is opened, its Notifications tab
clicked at its logged place, do not disturb turned on and prefcheck
muted there; its text made 1.0 in its Personal tab (Smaller twice,
Apply), and do not disturb turned off at that size; the bar follows
each. The
Terminal gets a two-second threshold typed at its prompt; `sleep 3000`
with it focused posts nothing (`msh: a long command ended in the
focused window`); `sleep 9000` then Alt-Tab to Settings posts one
notice, stamped `terminal`, whose banner's body is clicked and brings
the Terminal back. The second session's service reads do not disturb
and the mute back and its bar comes up struck through. Pictures:
`zig-out/check/noticeprefs-*.ppm`.

Lessons: the first drill expected one unread of two with the second
muted; both were the muted source's, and a mute is of a source, not a
notice, so neither counts. A new profile is not enough for a drill to
boot: `apply` and `rngd` list the profiles they run under, and a
profile missing from them boots to "system up" and nothing else. The source rows drew nothing:
a `map` over widget records whose fields all match makes a *table*, and
the toolkit took only a list as `children`; it takes a table's rows now
(`tableChildren` in user/guicmds.zig, a fixed pool refilled per ask), so
any view built by `map` works. The five tabs did not fit Settings at
640 px at 1.5x (the fifth was never laid out); it is 760 px wide now.
A scale set with `sessionfont` does not reach Settings, which puts the
user's saved scale in force when it starts: the drill makes the text
smaller in Settings' own Personal tab and applies it, as a person does.
And a terminal window counts as focused from the start (no focus event
comes for the first), so the drill does not wait for one.

Found on the way, in the drill runner: the offset a warm drill's
second run reads its log from (`log_skip`) was one variable for the
whole runner, and drills run several at a time. While restart's second
boot ran, every drill beside it read its own log from restart's
offset, mostly nothing; and keptring's end set it to 0 under restart.
The first full gate of this round failed twenty x86_64 rows at once,
restart hung among them, because the new row moved keptring and
restart side by side. It is per worker thread now. And the x86_64
`login` row's `run ps` from the home's store was refused: its session
manager had the default 1 MB of kernel memory, measured with `ps` at
968 KB used before this round and 976 after (each session's init one
page-table page more, from the larger tables of tags), and the child
needs about 50. The manager's unit now says `kobj: 2mb`.

Not built (later rounds): quiet hours on a schedule; a hub for the
machine's own notices (round 4, below); notices across the fabric;
notices at a time.

### Notices: the machine's hub, and its sources (as built, 2026-12-11)

Round 4: the facts the system owns reach the signed-in user's list,
and no system service holds a capability into anyone's session.

**Who owns what.** A machine notice is owned by the unit that knows the
fact: the network service knows whether the machine is connected, init
knows that a unit failed, the thermal service knows the heat. The hub
(`noticehub`, user/noticehub.zig; lib/hub.zig is its logic,
host-tested) owns only the set: at most 64 machine notices, each a
notice (lib/notice.zig's `Spec`, the same limits and wire) with an
audience (`everyone` or `admins`), a sequence number (the hub's change
count when it was posted or replaced) and an origin the hub stamps.
A key replaces the source's row under it with a new number (sessions
read a new fact); `withdraw` by key removes it; an expiry removes it by
itself. Per source: ten at once then two a second, twenty live. No
buttons and no progress: nobody in a session is listening to the hub.

**Three capabilities.** `hubpost` (52): a source's end, introduced by
the unit's name exactly as a session's `notices` is (the hub is
`named: true`, so init holds its channel alone and `dial noticehub` is
refused). `hubwatch` (53) with `control: true`: the issuer, which mints
read-only subscriptions, each for one audience, and reads every row; the
session manager holds it. `hubfeed` (54): a session's way to its
subscription, an end of the session manager's own channel badged
`hubfeed_badge0 + slot`, which may ask `SessReq.hub_watch` and nothing
else; the manager answers with a subscription minted for the user's
audience from the record it read at sign-in. The audience is the
subscription's badge: nothing a session says can widen it, and the hub
never sends an `admins` row to an `everyone` subscription (`hub.sees`,
one rule; drilled with bob). A third tag rather than handing the
session the subscription directly: the session must be able to ask for
another when the hub is started again, and only the manager knows the
audience.

**Subscribe, not push.** The session's notice service asks `changes
{since}` on its 250 ms tick (answered at once with nonce, serial and the
live count it sees) and `rows {since}` when it moved: the rows it sees
above the cursor, and the sequence numbers of every live one, so a
withdrawn or expired notice is learnt by its absence. Each new row
becomes a notice of origin `system` named by its source
(`Store.putMachine`): listed, counted, bannered, quieted and muted by
the same stamp as any. A number the store already holds in any state
is not taken again, so a dismissal holds; a key replaces the source's
live machine notice in place; a live one whose number is no longer live
at the hub is cleared (`clearMachine`). The cursor and each notice's
number are kept in the history (`hub_nonce`, `hub_serial`, `hub`;
absent in an older file is 0), so alice's next session on the same
start of the hub goes on where the last left off: what was withdrawn
while she was away is gone, what she dismissed stays dismissed, and a
row at or below the cursor that the bounded list has since dropped is
not brought back. An application named like a system source cannot
clear, replace or wait on a machine notice (`origin` and `hub` are part
of every sender match now).

**A start of the hub.** Each start draws a nonce (random bytes when the
pool is seeded, mixed with the clocks; it need only differ). A session
that sees another nonce drops every machine notice it holds
(`dropMachine`) and reads from 0: a number reused by a later start is
never taken for one already seen. When the hub is started again every
end of the old one is dead, and two paths bring them back, both through
init, which alone may introduce:

- `InitRequest.reintroduce {tag, index}`: init answers a unit with its
  own end of a named service again, as its unit file gives it. Init
  knows who asks by the badge of the end of its channel it handed that
  unit: a unit given any named service now gets an end of init's channel
  badged with its place in the unit table (`unitBadge`); every other unit
  keeps the plain end (badge 0, which `reintroduce` refuses), so no
  kernel badge is spent where it is not used. This is the round-2
  residual's "front channel badged per unit", built for the units that
  need it. Init's receive loops now take `client_dead` for those badges.
- The session manager, finding its issuer end dead on a `hub_watch`,
  asks init `reintroduce` and issues again; the session's service,
  finding its subscription dead, asks the manager again. The `hub-*`
  commands do the same for a script's `hubpost` (when the program holds
  its init). A Zig source (the network or thermal service) holds no
  init: it says once that the hub has gone and posts nothing more until
  it is itself started again (recorded in Open).

`reintroduce` also starts a stopped hub (it is an ordinary `ensureUp`),
which is how the drill restarts it: `unit-stop noticehub`, then the
door's next `hub-send`.

**The sources.** Network (user/net/serve.zig): after each tick, whether
some interface has its link and an address, through lib/hub.zig's
`Presence` (said once it has held two seconds; no "lost" before a first
connection): "Connected to the network" (`net0 has the address
10.0.2.15.`, or for the wireless card the network's name, fitted, never
a passphrase), everyone, key `net`, gone after two minutes; and "The
network is lost", no expiry, key `net`, each replacing the other.
Unit failed (init): every death with a code other than 0 (restarted, or
out of restarts and left down), administrators, key `fail-UNIT`, the
count of failures in the body, critical once it is left stopped. Init
starts the hub like any unit, so it introduces *itself* (`init`) the
first time it has something to say while the hub is up; until then up
to eight failures wait (a unit's newest replaces its older), and go when
the hub comes up (`activate` flushes). Init calls the hub, a leaf that
calls nobody, and the hub cannot hold it: a dead hub answers
`peer_dead`. A crash loop is one notice updated by key; one refused as
too fast leaves the rest for the next failure. A session's init has no
hub and posts nothing. Heat (user/thermal.zig, the Pi's): `heatGauge`,
warm at the fan's last step (75 C, normal) and critical where the
service holds the processor at its least clock (85 C, until 80), the
warning re-armed under 70; withdrawn when cool. Home nearly full: the
home's accounting is per session (each session's home filesystem
service), so this is the session's own notice service's, not the hub's:
it asks `statfs` on its own view of the home every 30 s and posts a
`system` notice from `home` at 90% (normal) and 97% (critical), re-armed
two points under each (`homeGauge`), cleared when there is room. The
home filesystem service could not post itself: it is started by the
session manager before the session's init exists, and only that init
introduces a poster to the session's notice service.

**The bar.** A row whose origin is `system` is named by what posted it
(`noticeview.systemOrigin`: Network, System, Temperature, Storage, else
the unit's name) and never looked up among the session's applications,
where a unit of the same name could be found; a click on it opens
nothing. The banner's log line says `from the system: NAME`.

**Commands.** `hub-send`, `hub-withdraw`, `hub-rows` (in the notice
family, user/noticecmds.zig), for a system unit given the hub. The
Permissions app words the three tags.

**The drill** (`noticehub`, the notices kernel with a profile of its
own, a slirp NIC). The door (a system unit: `hubpost`, `hubwatch`
control, a network view, init) waits for the network service's
"Connected"; posts for everyone, for administrators, a critical one, a
quiet one and one withdrawn at once; is refused an unknown audience, a
button and an 81-byte title; starts `hubcrash`, which fails fifteen
seconds later and once more after its one restart. alice's first
session lists them as `system` notices with their sources; init's
failure banners as "System" (pictured); with do not disturb on the quiet
one's stamp is off and the critical one's on; it dismisses the quiet one;
the second failure makes init's notice critical and its banner shows
again through do not disturb, or, still showing, now stays (pictured); the list is pictured at 1.5 and
1.0. The door withdraws "Everyone sees this"; alice's second session has
it gone and the dismissed one still dismissed. The door stops the hub,
is introduced again and posts "After a restart" as #1 of the new start;
bob's session subscribes through the manager, which init introduces
again, and sees that and no notice for administrators. Pictures:
`zig-out/check/noticehub-*.ppm`.

Lessons: a machine notice that is already there when a session starts
gets no banner, by the bar's rule for whatever is there when it starts
(round 2): the session's service reads the hub within a tick and the
bar's first read is a race with it, so the drill's banners come from a
unit that fails after the desktop is up, not from the rows posted before
sign-in. A showing banner whose notice was updated in place to critical
kept its normal five seconds (round 2's "in place, the time not
restarted"): it stays now, as a critical one does (lib/noticeview.zig,
host-tested); found when the drill's second failure landed while the
first's banner was up. And the home's notice fired in the first
run of every graphical drill: a home with no limit of its own is as
large as the volume it is on, and the drills' 32 MB disk was 92% full
(the program store); it said so truthfully, and broke every drill that
counts notices. The drills' disk is 64 MB now. The home's figure is the
room left to it (free over total), not what it holds: what a user can
still write is what "nearly full" is about. And the `serial` row lost
`uart` from `ps`: the shell read sixteen domains at most, and the hub
was the seventeenth; it reads 128. A durable channel (init keeping the hub's serving side across
restarts so its ends survive) was considered and refused: init would be
both the side's keeper and a caller, and a call is not interruptible, so
a hub dying with init's post in hand would hold init, and with it the
machine, for good.

### Notices across the fabric (as built, 2026-12-11)

Round 5: another machine's facts reach this machine's sessions, and
only when this machine asked. Agreed with the user: subscribe, not
push; a resumable cursor; the node named by the receiving side; no
buttons across; critical lowered unless trusted.

**Who owns what.** The machine's hub still owns its set, now with
another node's rows in it beside its own (`Row.node`, `Row.rseq`: the
node it came from and its number at that node's hub). A new system unit,
the hub's link service (`hublink`, user/hublink.zig), owns the decision
of which nodes this machine follows and what it exports, as its own
settings (`state/hublink/links.msh`, lib/hub.zig `LinkConf`, written
beside and renamed as the notice service writes its preferences),
changed only by asking it. It is the one domain that speaks to other
machines about notices, and it holds what that needs and no more: the
hub's issuer end (`hubwatch`, `control: true`), the fabric, its folder,
and its init (to be introduced to the hub again after the hub restarts).
The hub was not made the owner: it would have needed the fabric (a
channel that can spawn remotely), it would have blocked its own posters
on a slow peer, and it would have parsed another machine's text in the
domain that holds every session's notices. A domain that a malformed
peer can crash is the link, which restarts and resumes.

**The relay, and the node's name.** The issuer mints a *relay* end per
followed node (`issue_relay {node, admins}`): the node and the audience
here are fixed in the end, and the hub stamps that node on every row
put on it (`relay_post`). The link service mints it for the node it
looked up through the fabric (`lookup {node, "noticehub"}`), whose
session the fabric bound by node id after checking that node's
certificate. So the node a notice names comes from the fabric's
authenticated peer, by way of a capability, and never from anything the
other machine wrote; a row read from another node's door carries no node
at all (the door never hands out a row the exporter took from a third
node: `Hub.sees(.remote)` is `node == 0`, drilled in the host tests),
because a third node's name could only be the exporter's word. Relay
puts are not rate-limited (the other hub held its sources to its rate)
but are held to 16 live rows per node, and to 8 nodes.

**The door, and what is exported.** The link service mints the hub's
*door* (`issue_door`) and publishes it to the pool as `noticehub`. A
follower opens it (`open`) and is handed a `remote` end of its own: two
followers never share an attached buffer (an export is one channel, and
a hub end keeps one buffer; a door that hands out ends is the fix for
the shared-buffer lesson of the session manager's views). The hub keeps
one export mode (`set_export`, the issuer's: `off`, `everyone`,
`admins`; `off` until the link service says otherwise, `everyone` by
the link's default), and every remote end reads what it says *now*:
turning it off refuses every follower at its next look
(`not_exported`), whatever ends they hold, which unpublishing could not
have done (the fabric has no unpublish, and a remote holder's copy of an
export would outlive one).

**The cursor beside the rows.** The follower's cursor (`Follow`: that
hub's nonce and the change count read up to) is kept by this machine's
hub, per node, beside the rows it describes, and handed back with every
relay minted for that node. That is the one place where it is true: if
the link service restarts, the rows and cursor are both still there and
it goes on, renumbering nothing; if this machine's hub restarts, both
are gone together and the link reads from 0. The link's steps are pure
(lib/hub.zig `relayBegin`, `relayRows`) over a two-call sink (`put`,
`sync`), host-tested against a real `Hub` with a sink that drops the
link before the sync: `relay_post` is idempotent by `(node, rseq)`, so
rows put before a lost sync are not put twice; `relay_sync {nonce,
serial, live}` removes what is no longer live there (withdrawn, or gone
by that hub's clock, which is not this one's: a relayed row has no
expiry here) and moves the cursor; a sync under another nonce drops the
node's rows first, and the link sends one with nothing live as soon as
it sees a new nonce, so no row of the old start outlives it and a put
under a nonce the hub was not told of is refused (`stale`). A follower
refused by an exporter that stopped sharing syncs with nothing live and
a cursor of 0: the rows go, and sharing again brings them back whole.

**Critical, buttons, clocks.** `relayUrgency`: critical from another
node is normal here unless the follow says `critical: true` (default
no). Machine notices carry no buttons or progress, so nothing else is
lost; a session notice would lose its buttons (not built: below).
Expiry stays with the exporting hub (no shared clock).

**Sessions need nothing new.** They read this machine's hub as before;
`readRows` takes `node` (absent: 0, an older hub), and the notice
service lists such a row with origin `{ kind: node, name, node }`
(`Store.putMachine` takes the node, and a key replaces only the same
node's). Muting goes by `sourceId`: `net@node2`, which no unit's name can
be, so muting node 2's network leaves this machine's (`max_source`, 34
bytes, for the muted list). The bar names a node's row "Network on node
2" (`noticeview.originLabel`) and logs `from node 2: ...`.

**Commands.** `hub-follow NODE {audience, critical}`, `hub-unfollow`,
`hub-follows` (each node's state: connecting, connected, unreachable,
refused; its cursor, its live count, the last error in words) and
`hub-export [MODE]`, in the notice family, reaching the link service by
name through the machine's init (`sysinit` in an administrator's
session, else the program's own init): holding the machine's init is
the administrator's authority, as for the update commands. Every client
holds the same channel (init hands out one), so the link keeps no
buffer per client: the list is written into the buffer that comes with
the request.

**The drill** (`noticefab`, the notices kernel, two nodes; node 1 with a
screen). Node 2's hand is a durable script node 1's door reaches by name
through the fabric. Node 2 posts a battery running low (the stand-in for
a power source: there is no battery driver, and one would post through
`hubpost` the same way), one for its administrators and a critical one;
node 1, following nothing, gets nothing; follows node 3, which is not
there, and `hub-follows` says unreachable and why; follows node 2 and
gets its rows for everyone stamped node 2, the critical one normal, the
administrators' not at all, and node 2's own network notice. alice's
session lists them by node, and a job that finishes on node 2 while she
is signed in (`backupjob`, a new notice every five seconds once the door
says go) shows a banner "backupjob on node 2" (pictured, with the list).
Then: a withdrawal there removes the row here; trusted, the critical one
is critical; the link service stopped and started again finds its
follow in its folder and the cursor in the hub, and renumbers nothing;
node 2's hub stopped and started drops its rows here and reads afresh,
once; node 2 exporting nothing takes them away and sharing again brings
them back; unfollowed, what node 2 posts does not come.

**A user's own sessions on other nodes: not built.** The fabric has the
authentication primitive (a session manager signs a challenge with the
user's identity key, which it holds while that user is signed in, and
another verifies it under the record's public key: the home lease,
`home_lease_label`), so a per-user feed could be offered with proof on
both ends. What is missing is the second session: one home per user,
served by one session (the locked "Homes across the fabric" decision: a
lease refuses a local login and a local session refuses a lease), so a
user has at most one session in the whole fabric and there is nobody on
another node to hear from. The design for when there can be is in
ROADMAP Open ("Notices, round 5").

Lessons: the fabric carries a session buffer of at most
`fab_bulk_pages` (8 pages, 32 KB): the first cut attached 16, the peer
refused the call as a failed one, and the link reported it as "the link
dropped while reading" and reconnected every two seconds, forever. The
link now attaches before it reads and says which failed, and its remote
buffer is the fabric's size (so an export of more than about fifty long
notices at once is refused `too_big`: Open). The drill's first check
that a restart of the link brought nothing twice counted every row of
node 2's and failed: node 2's job withdrew its last notice meanwhile,
and its network notice goes after two minutes; a count of a node's rows
is not a fact about duplicates, a count per title is. The session
template's drill sets were two bits, all three used (notices,
noticeprefs, noticehub): they are three now (`usersvc` arg bits
10-12). The cluster's network unit posts as `net-cluster`, named
"Network" by `systemOrigin`'s prefix rule, so the bar says "Network on
node 2" without a table of nodes' unit names. Measured: the whole drill
takes about 35 s on either port; a followed row is in the session's
list within a second of its post.

### Notices set for later, the Clock, and update checks (as built, 2026-12-11)

Round 6, the last of the notice rounds: a notice can be set for a later
time; a Clock app's timers and alarms are such notices; and an
administrator may have the machine say, once a day, that an update is
available. Agreed with the user: the time lives in the notice service,
not in the app that asked; the service is eager and keeps what is
waiting in the home; a notice whose time passed while the session was
down comes late and says so; the same identity and limits discipline
as every other notice; repeats only daily, weekdays and weekly;
automatic update checks a setting, off by default.

**Who owns what.** The session's notice service owns the plan
(lib/noticetime.zig `Plan`, host-tested): what is waiting, from whom,
when. A poster's end may `schedule` (a notice in lib/notice.zig's wire
form after a 16-byte header: how, the repeat, the flags, the snooze, a
date and time or a wait), and list, cancel and switch its own
(`scheduled`, `cancel`, `enable`); the control end lists, cancels and
switches every one (`notice.endMay`). The sender is the end's name, as
for every notice: a script cannot set one as another program. When one
is due the service puts it in the list as that sender's
(`Store.putScheduled`: origin `app`, not rate-limited and not held to
the 20 live, since what may be set is held to 50 waiting a sender and
200 in all when it is set). The sender may have exited long before.

**Two clocks.** A wait (`notice-in`) is monotonic: `due_mono`, against
which the tick compares, so setting the wall clock does not move it.
It also carries the wall time it is due, which is what the file keeps
(worked out again from the monotonic clock at each write), since a
monotonic clock does not outlive the session. A time of day
(`notice-at`) is kept as a local time (`local`: the Unix second the
same date and time would be in UTC) and its instant (`due`), which
`localToUnix` works out in the user's zone: the offset fourteen hours
either side of the local time gives two candidates, the one that maps
back is it; in the hour a change of offset repeats, the earlier; in the
hour it skips, the instant by the offset before (02:30 that never was
comes at 03:30). The tick compares `due` with the wall clock, so a
clock set forward past it brings it (late), one set back leaves it
waiting, and a repeat that came is set for its next local time after
now (`advance`), so setting the clock back after an alarm does not
bring it twice. A repeat missed several times comes once.

**The zone is the locale service's.** The notice service is given the
session's `locale` end (optional: without it a time of day is refused
with the reason, `no_zone`, and a wait still works). It asks the zone's
offset at an instant (`LocaleReq.at`, which existed for the log
viewer) when it works an instant out, and once a second what the zone
is (`now`); when the name changes, every time of day is worked out
again (`rezone`), and one that is then past comes at once, as with a
clock set forward. The service is not handed a time zone database of
its own: one domain decides what the session's zone is.

**Late.** A notice that comes more than a minute after its time
(signed out, the clock set past it) carries when it was due
(`Notice.late`, in the history and on the control end's rows). The bar
draws "was due 7:00 AM" where "5 min" would be (`noticeview.dueText`),
the time as the session's locale and zone write it: `LocaleReq.fmt`
for a date or time now takes an instant (`arg`, 0 for now), and so do
`fmt-time` and `fmt-date`. A notice that comes at the session's start
is held until the bar has read the rows once (or ten seconds), so it
banners rather than being taken for one that was already there.

**The service's own buttons.** A notice set for later has no buttons
of its program's (refused, `sched_shape`): nobody may be there to hear
them, and the agreed rule is that a button answers a live sender. It
may instead ask for the service's own (`Notice.owned`): `Snooze N min`
and `Dismiss` (`snooze: N`, 1 to 60), or `Dismiss` alone. A press on
one is carried out by the service, the poster gone or not: `dismiss`
dismisses (`Store.press` makes an owned `dismiss` a dismissal, not an
answer), `snooze` answers it and sets a one-off copy N minutes on, from
the same sender, held to its limit (`Plan.snooze`). The rows offer
owned buttons whatever the poster's end is doing; they survive the
history (`owned`, `snooze`, `alarm`, `late` in each kept notice, absent
in older files).

**Alarms and do not disturb.** An alarm breaks through do not disturb,
as on other systems; whether a notice is one is not the poster's word.
A give `{ tag: notices, unit: noticesvc, alarms: true }` makes init
introduce the unit with `IntroReq.introduce_alarms`, and the service
files that end as a poster that may set alarms; `alarm: true` from any
other end is refused (`not_alarm`). The banner stamp (`mayBanner`)
lets a normal alarm through quiet, not through a mute: the user named
that application. Today only the Clock's file says it.

**Persistence.** `state/notices/scheduled.msh`, beside the history and
written the same way (a temporary, then renamed; one the service
cannot read is kept as `scheduled.bad` and nothing is waiting). It is
written before the answer to `schedule`, `cancel` and `enable`, not on
the next tick: the drill's first run lost a notice set just before the
session ended, which the tick would have written a quarter of a second
later. The service is eager now (`profiles: [session]`): it was started
by the top bar's give before, which was eager in practice, but a notice
set for later must not depend on another unit's file to come.

**The Clock** (`clockapp`, boot/scripts/clock.msh): three tabs, each a
region of the same height in lines, so the window that is sized around
the first is right for each at every scale. Clock: the time, the date,
the zone. Timer: minutes and seconds or a preset; a running timer is
the notice keyed `timer` (`notice-in`, `dismiss`, `alarm`), and the
time left is the service's (`left` in `notice-scheduled`), so the
window shows what will happen and not its own count. Pause cancels it
and keeps the time left in the window's state; Resume sets it again.
Alarms: each is a notice keyed `alarm-N` (`notice-at`, a repeat,
`snooze: 10`, `alarm`), listed from the service, with a switch
(`notice-enable`) and a delete (`notice-cancel`). One source of truth:
the Clock keeps no file. Its unit holds the display, the locale, its
init (to open Settings for the zone) and the notice service with
`alarms: true`, and nothing else. Its icon is drawn for the project
(`branding/clock.svg`): the Phosphor subset has no clock and nothing is
fetched.

**Update checks.** The capability to ask the update server is what
Software Update's unit holds: the session's network, the assets (an
https server's roots), the system settings, the staging folder and the
machine's init (the update service judges the manifest's signature).
A background check needed a domain that runs while the window is
closed, so the smallest honest shape is a session unit, `updcheck`
(boot/scripts/updcheck.msh), holding exactly those gives and the notice
service, and no display: no domain was given network access it did not
have, and nothing that installs. It is eager and `oneshot` (run once
more if it fails, never the session's end): in a session that is not
an administrator's, or with the setting off, it says so and ends; with
it on, it wakes hourly, and when `update-due` says a check is due (none
yet, or a day since; a last check later than now is not waited out:
lib/update.zig `autoCheckDue`, host-tested) fetches the manifest and
its signature into `state/update/auto`, asks the update service whether
it would take it, and when it is newer asks "Update available:
VERSION" with a button, Open Software Update, which it waits for an
hour at a time (the same key, so the banner is not shown again), and
launches Software Update on a press. When it last checked is kept
beside (`auto/checked.msh`). The switch is Software Update's (the
setting `update` gains `auto`, an administrator's to write, and the
console's `update-server` keeps it); turning it on launches the
checker. Drills never set it: every session's checker says "automatic
checks are off" and ends, which the `noticetime` row reads.

**Calendar reminders were not built.** Calendar shows a month and has
no events; building events to hang reminders on would be building a
calendar. The reminders' shape is ready (a notice set for later keyed
by the event, replaced when the event moves, cancelled when it goes);
they are recorded in ROADMAP Open.

**The drill** (`noticetime`, the notices kernel, drill set 5, both
architectures): a script sets a notice three seconds on and ends, and
it comes as the script's, with a banner; one set and cancelled never
comes; a poster sees only its own and cannot cancel another's; one set
for a time of day six seconds on comes on time; a weekday alarm is
listed by the control end; an alarm from a unit without `alarms: true`
and a wait or time that is not one are refused with their reasons; with
do not disturb on, the Clock's Timer tab is clicked, six seconds typed
and started, the window closed, and the timer's notice comes with a
banner through quiet and its Dismiss, the service's, works with the
Clock gone; the Clock's alarm is added and listed; the Clock is looked
at at 1.5 and 1.0; and what the first session left comes in the second,
with the alarms still waiting. The late marking, repeats, zones (a
summer-time change, a zone moved), the clock set either way, the
limits, own-only cancel, the file and its refusals, and snooze are the
host tests'; nothing in a drill waits real minutes.

Lessons:
- A state change that a client may end the session right after must be
  on the disk before the client is answered. The tick-and-dirty-flag
  writer the history uses was fine for a list that is also on the
  screen; for a promise to do something later it lost the promise.
- "Eager because someone else's file pulls it up" is an accident, not
  a property. A service whose job includes acting with nobody asking
  says `profiles: [session]` itself.
- The x86_64 `nodevm` row asks for 128 MB of contiguous frames for its
  guest in a 512 MB machine whose one large region also holds the
  kernel and its 73 MB archive (with the guest's archive inside). This
  round's megabyte of scripts and pages tipped it: `vm_create` answered
  `no_space` (the guest's monitor now says which error, it said only
  "refused"). The row has 768 MB now; the margin was never measured.
- The `notices` row clicked a banner's button at the first place the
  bar logged it; a notice posted just as the text scale changed is laid
  out at the old scale and again at the new one tens of milliseconds
  later, so the click missed (twice in this round's gates). The runner
  now waits a moment and clicks where the bar last said.
- A notice's buttons and its sender's liveness were one rule; an owned
  button (the service's) is a second, small one, and it is the service
  that carries it out. Letting a gone sender's buttons stay "pressable"
  would have pretended an answer nobody heard.

### The Terminal's drawing, the prompt's keys, scripts by path (as built, 2026-12-10)

A round of fixes from using the desktop on the Pi: the Terminal drew
slowly enough to watch, Alt-Tab and the dock did not bring a window
forward, `run` found nothing in the Terminal, and the prompt lacked the
word keys.

**What the Terminal's drawing cost, measured.** `term` keeps a tally
of each burst of output (from the first write after the shell last
asked for a key to the next time it asks): writes, renders, frames
committed, damage committed, rows and cells painted, font-service
calls. It is always counted; one line a burst is logged when the boot
says `debug=term` (the `terminal` drill does). The drill's workloads,
aarch64 under TCG on the dev machine (counts transfer to the Pi; the
milliseconds do not):

| Workload | Before | After |
|---|---|---|
| a 40-row table (`range 0 40 \| map {…}`) | 86 writes, 86 renders, 86 frames, 132.8 MB damage, 28,112 cells, 338 ms | 3 writes, 2 renders, 2 frames, 1.5 MB, 346 cells, 15 ms |
| one key typed into the Ctrl-R search over 50 lines | 31 writes, 31 frames, 47.9 MB damage, ~7,400 cells, ~116 ms | 1 write, 1 frame, 59 KB (one row), ~10 cells, 1 ms |
| five keys into that search | 155 frames, 239 MB, 36,900 cells, 581 ms | 5 frames, 0.8 MB, 143 cells, 7 ms |
| one key echoed at the prompt | 1 frame, 1.5 MB, ~240 cells, 6 ms | 1 frame, 59 KB, ~6 cells, 1 ms |

Glyphs were never the problem: the cache keyed by byte served every
glyph after the first boot of each (0 font calls a burst). What
dominated was that **every write repainted every cell and committed the
whole window**, and that the writers wrote in small pieces: the shell's
line editor wrote each piece of a redraw separately (the search list:
31 writes a key), msh's `printText` wrote each line and then its
`\r\n` separately, and `mshrun` and `ls` wrote their text **one byte a
message**. Three fixes, each where the cost was:

- *The writers.* The line editor gathers what one batch of keys draws
  and writes it once (`put`/`flush`, user/lineedit.zig; a host test
  pins it); `tty.text` writes text in pieces as large as the console
  takes, and msh, `mshrun` and `ls` use it.
- *The terminal paints only what changed.* It remembers each row as
  painted (its text, the selected cells, the cursor) and a render works
  every visible row out from the model and paints only those that
  differ; the commit names those rows (the compositor already
  recomposed only a commit's damage). A glyph is clipped to its own
  row, since a row is now painted alone. Anything that makes the screen
  unknown (a new surface, a resize, the chrome redrawn) paints it all.
  Scrolling still repaints every row: a scroll is a change to every
  row, and a blit would need the compositor's help.
- *A frame at most every 16 ms.* The first write after a quiet spell
  is drawn at once (a key's echo waits for nothing); writes within the
  next 16 ms are folded into one frame, drawn when the timer (the
  kernel's 10 ms tick, on the notification the input reader already
  rings) fires or the shell asks for a key, whichever is first. The
  full-screen console seat (mode 0) has no timer and draws each write;
  it is a drill's seat, not the desktop's.

**Lesson.** A message is the unit of cost across a domain boundary, and
a drawing client pays for each one with a frame. Batch at the writer,
damage at the painter, pace at the frame: any one alone would have left
the other two visible on the Pi.

**The prompt's keys** (user/lineedit.zig, host-tested): Ctrl-W and
Alt-Backspace cut the word before the cursor, Alt-D the word after,
Ctrl-U to the start (it emptied the whole line), Ctrl-K to the end,
Ctrl-Y puts the last cut back; Ctrl-Left/Right and Alt-B/F move by
words; Ctrl-D deletes under the cursor and does nothing on an empty
line; Ctrl-P/N walk the history. A word is a run of non-spaces, the
desktop fields' rule. On a serial console the user's terminal sends
these as `Esc b`, `Esc [1;5D` and the like; in the Terminal window the
seat's private word keys (`word_left`, `delete_word`, and a new
`delete_word_right`, which the decoder now makes of Alt-B/F/D and
Ctrl-Left/Right too) become the same bytes at the terminal boundary
(`shared.keyboard.terminal`). The desktop's fields take Alt-D as
`kill_word_right`.

| Key | Before | After |
|---|---|---|
| Ctrl-W, Alt-Backspace | nothing (Alt-Backspace dropped by the Terminal) | cut word before |
| Alt-D | nothing | cut word after |
| Ctrl-U | emptied the whole line | cut to the start |
| Ctrl-K, Ctrl-A/E, Home/End, Ctrl-L, Ctrl-R, Up/Down | as now | unchanged |
| Ctrl-Y | nothing | put back the last cut |
| Ctrl-Left/Right, Alt-B/F, Alt-Left/Right | one character, or nothing | a word |
| Ctrl-D | nothing | delete under the cursor; nothing on an empty line (as before) |
| Ctrl-P/N | only inside the search | history, as Up/Down |

**Scripts by path.** A command name that holds a `/` or ends in `.msh`,
when no command or function answers to it, is taken by msh for a script
in its view and run as `run mshrun PATH WORDS…` (its own domain and
budget); `source` stays the in-shell form. The language and grammar
already read such a word as a name; nothing in them changed, and the
lint does not flag it (it does not judge command names). The words
after the path reach the script as `$args`, a list of strings (empty in
a unit's script and a sourced one). They travel in a new boot message,
`arg_text` (a buffer handed with the message, at most 1024 bytes,
NUL-separated words), which also carries any path longer than the 24
bytes `arg` holds: `run` used to cut a path at 24 bytes without a word,
and a unit's `script:` likewise. Its `in_view` flag says the path is
one a person named in the caller's view, and `mshrun` then reads it
there only; a unit's `script:` keeps archive-first.

**`run` in the Terminal.** The Terminal's unit gave its shell no
system store, so `run`, `use NAME`, `install` and now a typed script
found nothing and answered a bare `err not_found`. The unit has the
store; `mshlint` refuses a session's shell unit without one; and a
`run` that finds nothing still answers `err not_found` but says on the
console which stores were looked in and whether the system's was given.

**Alt-Tab and the dock.** Alt-Tab moved the keyboard to the next window
and left it where it was in the stack: a covered window took the keys
unseen. It now brings it forward (`showWindow`: raise, focus, its dialog
in front), skipping surfaces that take no keys and the top layer, and
logs `comp: switch to TITLE`. The order is still the slots': the
compositor is handed keys, never the Alt key's release, so there is no
moment to commit a most-recently-used walk. The dock's pill did nothing
for the Terminal because **the Terminal never named its window**: the
pill's `toggle-window Terminal` found no window titled so, and the dock
fell back to `launch`, which for a running app raises nothing. It names
itself now (which also lets Alt-Tab reach it and its menus take the
bar). A toggle logs which branch it took and why (`in front: …,
focused: …`), and a toggle naming no window says so.

**Software Update's window (2026-12-10).** On the Pi (1.0x, 1920x1080)
it opened with a gap of empty space in the middle and, after a check,
the server's box cut off at the bottom with a scrollbar on the window.
The window is sized by its first content; the headline then grew a line
(a real version, `2026.12.10.0455-4fd5629`, wraps "… is running. The
server has nothing newer." at 720 px) above a status region of a fixed
150 px. The region was in pixels, so it was six lines of dead space at
1.0x and three at 2.0x. Now the headline and what is said under it share
one scroll region sized in lines (`lines: 5`, a new key on `scroll`:
N lines of body text at the scale in force), so the window's height no
longer depends on the state: the drills' window at 1.0x is 402 px where
it was 490, and a long change list or error scrolls inside the region.
The cause was the app's layout plus a general one (pixel heights do
not follow the text scale); the other apps' fixed `h:` heights (lists
in Disks, Logs, Users, Permissions, Settings, Calendar, Calculator) were
not converted or looked at scale by scale in this round.

### The drawing path, measured and made cheaper (as built, 2026-12-11)

Part 1 of the display work the user asked for after the Pi's desktop
felt slow (part 2, a userspace driver for the Pi's display controller,
is a later round; no 3D GPU work). Everything here is the software
path, on every machine: what the windows draw, what the compositor
recomposes, and what reaches the screen.

**Measured first.** `debug=gfx` (init: every unit that draws, the
compositor and each unit given a display; the user manager now hands
the boot's `debug=` names to each session's init, which before saw
none) turns on three tallies, counted always and said only then:

- the compositor's `gfx: burst` line per burst (first frame after a
  quiet spell to 300 ms without one): frames, whole-screen recomposes,
  pixels composed, of which ground and copied from surfaces (more
  blitted than composed is overdraw), pixels shipped to the scanout,
  commits (rectangle / whole surface), microseconds composing and
  shipping; and `gfx: causes`, the pixels per reason (commit, cursor,
  move, focus, raise, create, destroy, show, top, ground, mode);
- each window's `wf: frame` line: render time from the event, the
  diff's time, pixels committed and in how many rectangles;
- the Terminal's existing `term: burst`.

The new `gfx` row (alice's desktop on the guishell kernel) drives one
workload at a time, sums the lines each left, writes
`zig-out/check/gfx-table.txt` and asserts bounds on every workload: no
whole-screen recompose, and at most a set number of pixels composed.
Its scanout is 1280x1024 at 1.5x; under TCG the counts carry to the Pi
and the microseconds do not.

| Workload | Before: frames, full, px composed (blitted) | After |
|---|---|---|
| idle desktop, 3 s | 6, 0, 430,080 (430,080) | 3, 0, 10,240 |
| pointer, 16 moves over the desktop | 20, 0, 516,436 | 19, 0, 39,436 |
| pointer, 16 moves over windows | 20, 0, 311,581 | 19, 0, 16,538 |
| Settings: a tab | 5, 0, 1,651,827 | 5, 0, 578,144 |
| Terminal: 10 keys | 12, 0, 371,360 (599,360) | 12, 0, 236,192 |
| Terminal: 80 lines of output | 18, 0, 1,022,880 (1,615,680) | 15, 0, 598,944 |
| a notice's banner (and the command typed) | 45, 1, 3,481,792 (4,819,066) | 39, 0, 1,495,008 |
| a window dragged, 6 steps | 17, 0, 2,949,322 (5,220,100) | 22, 0, 2,486,960 |
| Alt-Tab | 8, 3, 5,213,120 (5,729,920) | 5, 0, 1,774,528 |
| Editor: 11 keys | 16, 0, 8,373,760 (14,727,360) | 24, 0, 109,568 |
| the bell's list | 10, 3, 5,417,184 (7,056,303) | 9, 0, 1,083,488 |

Pixels shipped equal pixels composed in every row (each recomposed
rectangle is shipped). Every burst of the run was followed by
`gfx: verify clean`.

**What the numbers said, and what changed.**

- *Whole-screen recomposes for things that change no pixel.* A focus
  change recomposed the whole screen (the compositor has drawn no
  focus cue since windows dim their own chrome), and a raise did again:
  a click on another window, Alt-Tab and the bell's list were 3 full
  screens each. A new surface reset `laid_ground`, so its first commit
  (from whatever client came next) recomposed the screen; destroy,
  hide, show, a dock toggle and the top layer did too. Now a restack
  recomposes the raised surface's footprint (and its dialog's), a
  destroy or hide what it covered, a show what it now covers; the one
  compositor pixel that follows focus, the secure strip, and the top
  layer that hides while a login surface is up, are kept in step by
  `syncTrust` after every request and input batch, which recomposes the
  strip (or the top-layer surfaces) only when what they should show
  changed. Whole-screen recomposes are left for the first frame, a
  ground change and a mode change.
- *Overdraw.* Each rectangle painted the ground and then every surface
  under it bottom to top (the Editor's keys: 14.7M pixels copied to
  compose 8.4M). `composeRect` now cuts the rectangle along every
  surface's edges (and a rounded window's corner lines) into cells that
  lie wholly inside or outside each surface, paints each cell from the
  topmost surface that hides everything under it, and paints runs of
  cells with the same plan as one rectangle. Rounded corners still
  blend over what is under them (those cells start lower). Blitted now
  equals composed but for those corners.
- *Windows committed what they had not changed.* The widget runtime,
  the bar and the dock paint their whole window each turn and committed
  it whole: the bar and the dock 1280x64 every second while idle, the
  Editor its whole window per key. `wf.commitSurface` now hashes the
  surface in 64x16 tiles (`ui.damage`, host-tested: sixteen 32-bit
  lanes of `(lane ^ px) * K`, so a change to one pixel cannot hash the
  same) and commits only the rectangles whose tiles changed, band by
  band, at most four, else their box; nothing when nothing changed. A
  new surface, size or buffer commits whole; a refused commit or a
  `commitRect` (the Terminal's rows) forgets the hashes. Painting is
  unchanged: the saving is the compositor's and the screen's.
- *The pointer.* Each pointer frame recomposed the bounding box of the
  arrow's old and new place, a band across the screen when the pointer
  jumped, and a batch of frames did it once per frame. Now moves only
  move the position; once the batch (or the request) is handled
  `flushCursor` recomposes where the arrow was shown and where it is:
  one rectangle when they are near (their box under 4,096 px: a ship
  costs more than that many pixels recomposed), two when they are not.
  The 516k pixels of the before column were the bar's and dock's
  whole-surface ticks plus those bounding boxes.
- *The scanout copy on a plain frame buffer (the Pi).* `copyOut`
  wrote one volatile 32-bit store a pixel, which the compiler may
  neither widen nor merge, into memory the kernel maps uncached but
  gathering. It is a `memcpy` a row now (16-bit screens pack a piece
  of a row in ordinary memory, then copy). Never read back. And the
  backing's chunk for an offset is found by division, not by walking
  ~36 chunks per row of every blit.

*Found by the self-check.* In the first gate the check said 81,920
stale pixels at the dock's place: the dock had created its surface and
not yet committed it, and the check composed its blank buffer where the
screen showed the ground. Any partial recompose there did the same (a
new window flashed black for a frame). A surface is now shown only from
its first commit, which composes it whole. And because a client may be
drawing into its buffer as the check looks, a check that finds a
difference looks again after another 300 ms quiet (the client's commit
is composed in between) and only then calls it stale; the first look
puts the bands back as they were.

**Measured and left alone.** Userspace already builds ReleaseSafe with
NEON (FP state is saved per thread), so no vector unit was to be
turned on. The window drag is the largest workload left (2.5M pixels
for six steps: each step recomposes the union of where the window was
and is; inherent to software composition of an opaque moving window).
The Terminal's scrolling paints few rows per frame thanks to the 16 ms
pacing (26 rows for 80 lines of output), so scrolling by moving pixel
rows was not done. A Settings tab is a new page: its 580k pixels are
real. The widget runtime still re-renders its whole window on every
event (Settings' tab: ~100 ms under TCG, almost all script and layout);
only the commit got smaller. The dock re-renders every second to find
nothing changed. Under QEMU each shipped rectangle is two synchronous
virtio commands, now the larger part of a small frame's time.

**Pi-specific, reasoned and not run.** The firmware's frame buffer is
mapped Normal non-cacheable (`UserPerms.framebuffer`), so wide
sequential stores gather; the `memcpy` gives the compiler those
stores. How the buffer is obtained and its mode are unchanged.

**Lesson.** The expensive thing was rarely the pixel work asked for;
it was work nobody asked for: whole screens recomposed for a focus
change that moves no pixel, windows recommitted unchanged, layers
painted under opaque ones. A self-check that recomposes everything and
compares is what makes cutting work safe: every partial-update change
here was run against it.

### The Pi's display hardware (as found, and a probe, 2026-12-11)

Part 2 of the display work: a userspace driver for the Pi 5's display
controller, for a hardware pointer, a page flip instead of a copy, and
then real modes. No 3D (V3D) work. This section is what was read
first, what was built (a read-only probe, run on no board yet), and
why the plan in ROADMAP (Open, "The Pi's display controller") is
staged as it is.

**What the screen is today.** `dtsvc` registers the firmware's frame
buffer as a `framebuffer` device at a fixed place (the last 8 MB below
1 GB; `registerScreen`), `vcfw` answers `FwReq.screen` from the
mailbox, and `gpusvc` in its plain mode checks the two agree and
copies each finished rectangle into it (`plainStart`, `copyOut`). The
mode list has one entry, the firmware's size (gpusvc's display
protocol answers index 0 only), which is why Settings offers 1920x1080
alone. The board's own answer (ROADMAP, 2026-12-07): 1920x1080, 3840
bytes a row, so **16 bits a pixel** (the image's config.txt does not
say `framebuffer_depth=32`): every copied pixel is also packed to
5-6-5.

**What the firmware will do without a driver: no bigger picture.** The
firmware's engineers (raspberrypi/firmware#1904) say the Pi 5's
firmware picture is the bootloader's diagnostic screen, kept "for test
purposes": its size is 640x480, 720p or 1080p and is not
configurable; `framebuffer_depth` and `framebuffer_swap` are the only
config.txt keys it still honours; the firmware-side display driver
(the one `hdmi_group`/`hdmi_mode`/`hdmi_cvt`, and the firmware-KMS tags,
would drive) "has never been supported on pi5". The tree's
`firmwarekms` node (`raspberrypi,rpi-firmware-kms-2712`) is that
unsupported path. So a 4K or 1440p firmware frame buffer by
configuration is not to be had, and nothing was built for it.
Circle's notes on this board agree (no configuration in config.txt,
the application cannot set the resolution). Not confirmed: whether the
mailbox's `GET_EDID_BLOCK` (0x00030020) answers on the Pi 5; the probe
asks it.

**The hardware (BCM2712, the devicetree in tools/testdata/rpi5, and
Linux 7.3's vc4 driver, which supports this chip):**

| Block | Node | Registers | Interrupt |
|---|---|---|---|
| HVS (compositor, "generation 6") | `/hvs@107c580000` | 0x10_7c58_0000, 0x1a000 (display list memory from +0x4000) | three end-of-frame lines on the L2 controller at 0x7c502000 |
| pixel valve 0 / 1 | `/soc@107c000000/pixelvalve@7c410000`, `@7c411000` | 0x10_7c41_0000 / 0x10_7c41_1000, 0x100 | GIC SPI 101 / 110 |
| HDMI 0 / 1 | `hdmi@7c701400`, `hdmi@7c706400` | nine ranges each (core, DVP, PHY, RM, packet, metadata, CSC, CEC, HD) | HPD and CEC on the L2 controller at 0x7d510600 |
| DDC (EDID) | `i2c@7d508200`, `i2c@7d508280` | `brcm,brcmstb-i2c` | via 0x7d508380 |

All are `status = "disabled"` (the firmware's word to Linux). HVS
channel n feeds pixel valve n, valve n feeds HDMI n (vc4_crtc.c's
bcm2712 data). The clocks are the firmware's (`raspberrypi,
firmware-clocks`): the HVS takes 4 (core) and 16 (disp), the HDMI
blocks 13 (m2mc) and 14 (pixel-bvb). Linux sets them through the
mailbox clock interface; there is no PLL to program from here. The HVS
sits behind `iommu@5200` (its `iommus`), one of the three Broadcom
IOMMUs the kernel owns (`bcmiommu`), which at boot logs its state
(`iommu: bcm2712 /axi/iommu@5200: ... bypass=...`). Two steppings of
the HVS (version 0x53, C; 0x54, D) put the per-channel registers in
different places; `lib/hvs.zig` has both. For scale, Linux's pieces:
vc4_hvs.c 1,817 lines, vc4_plane.c 2,620, vc4_crtc.c 1,542, vc4_kms.c
1,194, vc4_hdmi.c 3,519, vc4_hdmi_phy.c 1,205 (all generations; the
HDMI and its PHY are the bulk of a mode set).

**What the firmware leaves, and why that is the valuable fact.** At
hand-off the HVS is running a display list the firmware wrote in the
first 32 words of its memory (vc4's `HVS_BOOTLOADER_DLIST_END`), with
one plane reading the frame buffer, a pixel valve producing the
timing and an HDMI encoder sending it. Linux tells the firmware to let
go (`NOTIFY_DISPLAY_DONE`) and tears all of it down for a full mode
set. A moss driver can instead **adopt** it: write a new display list
elsewhere in the memory and point the channel at it (`lptrs`, which
the HVS takes at the next frame: vc4's `vc4_hvs_install_dlist`). That
is a page flip, and a second plane is a hardware pointer, with no
clock, PHY or encoder touched. Whether the firmware's HDMI mode is
1080p (the monitor scaling it) or already 2160p (the HVS scaling the
1080p plane) is not known, and decides how far adoption alone goes:
in the second case a 4K desktop is a 3840x2160 plane, not a mode set.

**Built: the probe, read-only by the page tables.**
- `mmio_map` takes a flag, `mmio_read_only`: the device's pages are
  mapped without write permission (a new `UserPerms.device_ro` on both
  ports). A store faults the program and never reaches the device.
  The kernel does not decide who may only look; a program asks, and
  the page tables hold it to that.
- Two device kinds, `hvs` and `pixelvalve`, registered by `dtsvc` from
  the nodes above (paths checked against the board's blob). Their
  interrupts are not taken. Registering touches no register.
- `vcfw` answers two more questions, numbers only: `FwReq.clock`
  (state, rate and maximum of any firmware clock) and `FwReq.edid`
  (24 bytes of an EDID block per call, from the firmware's
  `GET_EDID_BLOCK`). It still sets no display clock.
- `hvsprobe` (user/hvsprobe.zig, unit hvsprobe.msh): in no profile and
  given by no unit, so no boot starts it; at the machine's shell
  `call (dial hvsprobe)?` starts it and asks for one look. It asks the
  firmware for the four display clocks and the EDID (logged as hex and
  decoded by `lib/edid.zig`); reads the HVS only if the firmware does
  not say its clock is off and its version is one it knows; logs the
  global registers, each channel's control/status/list pointers, and
  for a running channel its display list word by word and decoded
  (`lib/hvs.zig`: format, order, read size, shown size and place,
  address as the HVS sees it, bytes a row); counts frames over half a
  second for the refresh; and last, after three seconds in which the
  log keeper writes all of that, reads the pixel valve behind each
  running channel, and only that one, with a warning line first
  saying that a stop there means the block was not clocked. It
  answers a short record and stays up (exiting would read to init as
  a failure). The decoder is host-tested against display lists built
  the way vc4's `vc6_plane_mode_set` writes them, the register
  offsets against vc4_regs.h's constants for both steppings, and the
  answer against the shell's data reader. Not run on a board.
- No HDMI register is read: the HDMI blocks' clocks and power are not
  known to be on (Linux powers the block before it reads it), and a
  read of an unclocked block can stop the machine.

**Lesson (from reading, before any code).** The question "can the
firmware give a bigger frame buffer" had a two-line answer from the
firmware's engineers that saved a config experiment with no recovery.
And the most useful thing on the board is not a register map but its
state: the pipeline already runs, so the first driver is an adoption,
and the first program is one that looks.

### Time zones (as built, 2026-12-09)

Every date and time the system showed was UTC. A zone is now the
session's, as its locale is, and held in the same place.

**The data** is the IANA time zone database, and not a table of
offsets: a zone's offset is a fact about a zone and an instant.
`tools/tz-project.py` reads the compiled database of the machine it is
run on (TZif: for each zone its changes, and a POSIX rule for the
years after the last) and writes `assets/locale/tz.db`: 313 zones (the
ones `zone1970.tab` lists, and UTC), changes from 1970, 194 KB. It is
a manual refresh, like the locale data's, and the gate reads only
what it wrote.

**The reader** is `shared/tz.zig`: `Zone.at(unix)` is the last change
at or before the instant, or the rule when the instant is past every
change the file holds. The rule is the whole POSIX TZ grammar the
database uses (`CST6CDT,M3.2.0,M11.1.0`, `<+0330>-3:30`, summer across
the new year, a turn at 3 a.m.). It is tested against a second
implementation: the same script writes what Python's `zoneinfo` says
for every zone at 14,544 instants (either side of a sample of each
zone's changes, either side of the turns the rule makes in 2045 and
2070, and the seasons of years between), and the host test wants the
same answer for each. They agreed at the first run. A file cut short
anywhere is refused whole.

**The service.** The locale service holds the session's zone beside
its locale (`set_zone`), reads `tz.db` beside `cldr.db`, and applies
the zone to the instant before it formats a date or a time, so
everything that formats through it follows. `sessionzone`,
`timezones` and `time-now` are the commands. The top bar's script puts
the user's zone in force at sign-in (their `conf/timezone.msh`, else
the system's `timezone` setting, else UTC) and takes it out at
sign-out. Settings has a Date & Time tab: a search over the names, the
zone for oneself, and for an administrator the system's default.

Not done: what does not go through the locale service is still UTC
(file dates in a listing, the machine's log, the serial console). The
zone is the service's, and the service is one for the machine, as the
session's locale already was: two sessions at once would share it.

Lessons: (1) The drill's host could not find the row to click after
the search, because a list's geometry was logged only when the
window's widgets moved, and a search leaves the list where it was
with other rows in it. The count of each list's rows is part of what
is announced now. (2) Paging: the names are more than the client's
one-page buffer holds, so the service answers from the nth zone on
and the command asks until it gets none.

### GUIs in mshl

The console arc gave the substrate — surfaces, a compositor, keyboard
routing. The point of it is that a GUI should be written in mshl, not
zig, and the model (chosen once the substrate worked) is **a GUI as a
service with a pure `update`/`view` split**: the app is two mshl
functions — `view(state)` returns a declarative widget tree (an ordinary
record), `update(state, event)` returns the next state — and a runtime
owns the surface, renders the view, routes input, and threads state
forward. The app has no loop and never blocks. Everything that crosses
between app and runtime is *data* — the view tree, an event `{id}`, the
state — so the same app runs with its renderer on another node unchanged
(the fabric's "remote" rule holds), it is supervised and crash-only
(restart re-derives from state), and the view is declarative. Handlers
are *not* closures in the tree: a closure can't cross the fabric, so
behavior is the one `update` function keyed by the event's id. This is
the Elm Architecture, or a BEAM GenServer with a render function.

**Stage 1 (as built, 2026-09-08).** `gui` is a hosted mshl command
(`user/guicmds.zig`), wired into mshrun beside `net`/`fs`/`http` and
offered only when the host holds a `display` cap — exactly how the other
drivers are exposed. `gui { init, view, update }` opens a surface on the
compositor and runs the loop *in zig* (so the mshl app has none): render
`view state`, wait for a key, and on a fire call `update state {id}`,
thread the returned state, re-render; a state with `done: true` closes
the window and `gui` answers with the final state. The runtime calls the
app's mshl closures in-process through `Interp.callValue` — the same
entry `map`/`reduce` use — and builds the event record in the interp's
arena. Rendering is client-side: the runtime rasterises the tree into the
surface's shm with the shared 8×16 font (as the terminal does), a single
column of `label` and `button` widgets, the focused button highlighted.
Input is keyboard-only (no pointer yet): Tab moves focus between the
buttons, Enter fires the focused one. Plain Tab is always delivered to the focused window; Alt-Tab cycles
surfaces. Widget traversal therefore works with any number of windows. The drill (profile `gui`, `boot/scripts/gui-demo.msh`) is a
counter written entirely in mshl — `view` shows `count: N` and two
buttons, `update` matches on `$ev.id`; the host types Enter/Tab/Enter, the
count reaches 1, and mshrun logs the final value. A GUI, defined in mshl,
with no zig in the app.

**Stage 2 (as built, 2026-09-08).** A `field` widget — a text input, and
with it the first form. The tension a text field creates against a pure
`update` is: who owns the half-typed text? Not the app — calling `update`
per keystroke would make it manage edit buffers in its state, and drown
the "coarse event" idea. So the *runtime* owns the live text: a small
table of edit buffers keyed by field id (seeded from the field's `value`
on first sight, `secret: true` renders it masked). Typing edits the
focused field's buffer and re-renders; the buffers reach the app only
when a button fires, in the event's `fields` record — `{ id: "login",
fields: { user: "alice", pass: "secret" } }`. So `update` still sees a
submit, not keystrokes, and stays a pure function of coarse events; the
field defaults still come from state (the view seeds them), so the app
owns the committed data and the runtime owns only the ephemeral edit.
Tab moves focus across fields and buttons; Enter fires a button or
advances past a field. The drill (profile `guilogin`,
`boot/scripts/gui-login.msh`) is a login form written entirely in mshl:
two fields (the password masked) and a button, `update` matching the
credentials out of `$ev.fields`. The host types a username, Tab, a
password, then submits; the app accepts `alice`/`secret` and logs
`who=alice` — proof the typed text crossed to `update` intact.

**Forms, as a hand expects them (as built, 2026-09-24).** Two habits
from every other desktop, asked for by name. Clicks on a field in quick
succession widen the selection — the second selects the run of like
characters under the pointer (`wikipedia` in a URL, or the `://`
between words), the third the line, the fourth everything; a field is
one line, so the last two agree — through `ui.pointer.MultiClick`,
the list rows' double-click generalized to a count, and the editor's
`selectWordAt` and `selectLine`. And Enter in a field submits its
form: the runtime fires the next button after the field in focus order
(wrapping), which is what a `submit:` binding would have named; a form
with no button advances the focus as before, and a field's own
`submit:` still wins. The drills' shared sign-in presses Enter in the
password field now, and the browser drill replaces the address bar
with a triple-click. The web page's own inputs were another matter —
no caret or selection, typing appended — until 2026-10-09, when they
took the same editor and the same key table ("A field in the page",
above).

**Stage 3 (as built, 2026-09-08).** The GUI login on the trusted path —
the vision's "users log in via the GUI", made safe. The two halves were
already built: the trusted-path compositor (a client proves the boot
token over `attach_trusted`, earns a badged channel whose surfaces are
the login surface, wears the secure strip, and has the keyboard to
itself) and the mshl login form. Stage 3 joins them with one spec flag:
`gui { trusted: true, ... }`. When set, the runtime — given the same
boot token as a `secret` — calls `attach_trusted` before opening its
surface and drives everything (create, commit, `next_input`) over the
minted channel instead of the shared display; so the login form's
surface *is* the trusted surface. Everything else about the app is
unchanged: the same declarative `view`, the same pure `update` reading
`$ev.fields`. Only the flag and the token differ, and a client without
the token is refused (`gui` fails), which is the gate. The drill (profile
`gtrust`, `boot/scripts/gui-tlogin.msh`) renders the login form, the host
screendumps and checks the compositor's secure strip is lit at the top of
the scanout — the unspoofable proof this is the real login — then signs
in and confirms the app accepted the credentials. A login prompt written
in mshl, on a path a hostile window cannot spoof or eavesdrop.

**Stage 4 (as built, 2026-09-08).** A real session behind the login —
the front door actually opens. Where the credentials went was the
question: not into the pure `update` (a login is a side effect, and
`update` reads no caps), and not per-keystroke. The answer follows the
model's own grain — the `gui` form *collects* the credentials and
returns them in its final state, and the script then does one more step:
`login`. So authentication is an ordinary pipeline action after the
form, a `login NAME PASS` hosted command (`user/sesscmds.zig`, offered
when the host holds a `sess` cap) that hands the name and passphrase to
the session manager over `SessReq.login`. usersvc unseals the identity,
spawns a session domain under the user's budgets with a view of their
home, and the command runs it to completion (`wait`) and answers `ok {
who }`. Only data crosses — the name and the passphrase — and the key
never leaves usersvc. The greeter is thus a thin trusted front end: the
trusted-path form for input, `login` for the effect, nothing hardcoded.

The drill (profile `gsession`, `boot/scripts/gui-session.msh`) stands up
the whole users volume stack (the encrypted volume, `apply` writing the
records, usersvc in serve mode) *and* the graphical stack in one boot —
the heaviest yet. The host types the real user (`alice` / `alice-pass`,
which is why the keymap and the runner learned `-`), the form's
credentials reach `login`, and the log tells the story: `apply: created
user alice`, `usersvc: session opened for alice`, the session proving
`nothing above the home is nameable` and computing its effective
settings, `usersvc: session closed for alice`, and the greeter's `gui:
session ok who=alice`. A login prompt written in mshl, on the trusted
path, opening a real authenticated session on the user's home.

The session here is the console-less verifier (it does its home I/O and
exits); the *interactive* session is the next stage.

**Stage 5 (as built, 2026-09-08).** The front door opens onto a real
shell. Login now carries a console: `SessReq.login` takes an attached
cap, and with it `authenticate` spawns the interactive session (an init
instance running msh on that console) instead of the verifier. The
greeter holds a graphical terminal (`console = unit termsvc`) and hands
its `ConsReq` cap to `login`; the session's msh runs on it, so the shell
renders on the terminal's surface and reads the keyboard through it —
and because the terminal is now a compositor client (the input
unification above), the greeter's login form and the shell's terminal
coexist on the one display: the form is focused while you type
credentials, and when it closes on submit, focus falls to the terminal
(`focusTopmost`) so the shell has the keyboard. The form's own Tab stays
its own — a trusted surface never yields focus to `cycleFocus` (secure
attention). Two bugs were paid for getting here. One was the same token-0
reply hazard as the compositor: making `wait` *deferred* (a helper thread
replies when the session dies, so the manager keeps serving the session's
own calls and does not deadlock) left a second call outstanding, and
usersvc's `reply` answered the *oldest* pending — the session's
`attach_buf` reply landed on the parked `wait`, so the shell hung in
setup; usersvc now replies to each caller's own token. The other was
prosaic: a script path is passed in the 24-byte arg, so a 25-byte name
was silently truncated and not found — names for `script:` units stay
short. The drills: `lconsole` proves the mechanics with a plain `login`
(no GUI); `gisession` is the whole path — the trusted mshl login form,
then msh on the graphical terminal, `echo hi` and `exit` typed on the
virtual keyboard. A login prompt written in mshl, on a trusted path,
opening a real interactive shell on the user's home.

**Stage 6 (as built, 2026-09-08).** `update` crash-isolated in a worker
domain — invariant 1 (let-it-crash) for a GUI app. Today the runtime
calls `update`/`view` in-process through `Interp.callValue`, so a blow-up
in the app's `update` (a runaway, or any raised error) takes down the
whole display runtime — we watched it happen: an error propagated out of
`callValue` and the greeter's script died. Opt in with `gui { isolate:
true }` and the runtime runs `update` in a *separate* mshrun worker
domain (the same worker machinery `spawn`/`call` use, `user/workcmds.zig`)
— only data crosses, exactly the GUI-as-a-service rule, so nothing is
lost by the move. The runtime reconstructs `update`'s source (its
`Closure.params` + `.src` body) as a small script that reads `$in` —
`let state = $in.state; let ev = $in.ev; <body>` — spawns the worker once
on first use, and per fired event `call`s it with a `{ state, ev }`
record. A call that does not return a value — the worker *raised* (it ran
and errored, still alive) or its whole domain *crashed* (a fault) — is
handled the same way: log it, tear the worker down, spawn a fresh one
(a runaway leaves the old worker's heap spent, so it is never reused),
drop the offending event, and keep the last good state. The runtime lives
on. Two paid-for lessons. First, the worker's reply is wrapped in an
ok/err *result* envelope by the worker protocol; a new `workcmds.callConn`
returns the *unwrapped* value and keeps "raised" and "crashed" distinct
from a clean value (the older `call` folds a crash into an err result).
Second — and this bit generally — an **empty record could not cross the
worker channel**: `writeData` renders `{}`, but the strict data parser
read `{}` back as an empty *block* (→ `nothing`), so any value carrying an
empty record (here an event with no fields) failed to re-parse with "the
input is not data". Data has no blocks, so `parseData` now reads `{}` as
the empty record — an empty record round-trips, on the worker channel and
anywhere data is serialized. The drill (profile `gboom`,
`boot/scripts/gui-boom.msh`): an isolated GUI whose "boom" button's
`update` runs away in unbounded self-recursion; the host fires it, the
runtime logs `update crashed — recovering`, then the host fires
"increment" and the app reaches `count=1` — proof the runtime survived
and `update` still works — and the kernel's leak bar (pmem byte-identical,
shm at zero) proves the discarded worker was reclaimed clean.

**Stage 7 (as built, 2026-09-09).** The post-login GUI shell — what the
front door opens *onto*, made graphical. Stage 5's interactive session
ran msh on a terminal; here the session's whole UI is a GUI, rendered
through the shared font service, running as the logged-in user in their
own session domain. The honest model was the one chosen: the graphical
shell runs *in the user's session domain*, not in a system service, so
the per-user isolation the session model already gives (home view,
budgets, `nothing above the home is nameable`) holds for the desktop too
— a compromised shell is the user's problem, confined to the user's
domain, and the trusted-path login above it is untouched.

The mechanism reuses the session machinery whole. The GUI front door's
session manager (`usersvc-guishell`) is `users` in serve mode as before,
but it now *holds a display and a font cap*. That single fact makes every
session it opens graphical: `spawnSession` sees a display and picks the
`init` image (not the verifier) in mode 3, passes a one-bit flag in the
spawn arg (`3 | (1 << 8)`) telling init "this is a GUI session", and
forwards the display and font caps into the new domain. init reads the
flag and, instead of the console session template (`conf/session/`),
loads the GUI one (`conf/sessiongui/`) — a unit that runs mshrun on
`scripts/gui-shell.msh`, a minimal desktop (a `gui { }` with a "log out"
button) given the forwarded display and font. The login form and the
session's shell are thus two GUIs on the one compositor, exactly as the
terminal case: the trusted form is focused while you type, closes on
submit, and the session shell's fresh surface takes focus
(`createSurface` gives a new surface focus when no *trusted* surface
holds it) so its logout button has the keyboard. `login` blocks in the
greeter until the shell's `update` returns `done: true`, which closes the
window, exits mshrun, unwinds the session domain, and lets `login` report
who signed in — the same unwind as a console session, no new teardown
path. The drill (profile `guishell`, `boot/scripts/gui-shell.msh`): the
host signs in as the real `alice`, waits for the session shell's own
second `gui: ready`, presses Enter to fire the focused logout, and the
log tells it whole — `usersvc: session opened for alice`, `init: session
for alice`, the shell's `gui: ready` then `gui: shell exited`, `usersvc:
session closed for alice`, and the greeter's `gui: session ok who=alice`,
then clean shutdown. Nothing new was needed in the compositor or the GUI
runtime; the shell is a GUI service like any other, and the session
domain is where a user's own software has always belonged.

**Stage 7b — automatic per-user font scale on login (as built,
2026-09-09).** The per-user font-scale *push* mechanism landed earlier
(fontsvc's `reconfigure` merges a user's font layer over the system one,
a `fontscale` drill proving it with a stand-in client); what it waited on
was a post-login GUI that runs *as the user* to drive it. Stage 7 is that
GUI, so the loop closes: the GUI session applies the logged-in user's own
font preference for the life of the session, and reverts it on logout —
automatically, no app or template author asking for it, the accessibility
scale where it belongs.

Two small pieces, each in the user's own session domain (never the
sensitive session-key custodian). First, a **home skeleton**: a fresh
home has no config of its own, so on first login the session's init
(mode 3, holding the home's rw view) copies the archive's `conf/skel/*`
into the home's `conf/` for any file it lacks — today `conf/font.msh`, a
`{ scale: 1.5 }` starter (larger type, an accessibility-forward default a
user can lower). An existing file is never touched: the user's own choice
always wins, and the copy is a first-run event, not a per-login one.
Second, the **push itself** is an ordinary step in the session shell's
mshl, the same grain as `login`: a new `sessionfont TEXT` hosted command
(offered by the GUI runtime, `user/guicmds.zig`, when it holds a font
cap) pushes a font layer to fontsvc via `reconfigure`; an empty push
reverts. The shell script reads its own `conf/font.msh` with `cat` and
pushes it *before* the window opens — the runtime's font metrics are read
lazily on the first render (`fontReady`), so the shell comes up already at
the user's scale — then reverts with a bare `sessionfont` after the
window closes, so the next login (a different user, or the greeter) starts
from the system default. The push shares the GUI runtime's own fontsvc
request buffer; a small refactor split the buffer-attach
(`ensureFontBuf`) out of `fontReady` so either the push or the first
render can bring it up.

The drill (profile `guishell`, extended) now watches the scale ride the
session: `fontsvc: up (ui 16px, scale 1.00)`, then on login `init: seeded
home config conf/font.msh` and `fontsvc: reconfigured (ui 24px, scale
1.50)` *before* the shell's own `gui: ready`, then on logout `fontsvc:
reconfigured (ui 16px, scale 1.00)`. The per-user accessibility scale,
read from the user's home, applied to the whole session's type, and
unwound with the session — the honest end of the font arc's per-user work.

**Stage 7c — the settings UI (as built, 2026-09-09).** The post-login
shell, until now a single "log out" button, becomes a small settings
desktop: the user adjusts the accessibility text scale and it takes
effect. It is still a pure mshl GUI, and the pure-`update` rule (no caps
in `update`) shapes the interaction exactly as `login` did — the panel's
`update` only changes state (smaller/larger step the scale ±0.25, clamped
to [1.0, 3.0]; apply and log out set a done flag with an action), and the
side effects are pipeline steps *after* the GUI returns. On "apply" the
script does two ordinary commands — `save "conf/font.msh" { scale }` into
the user's own home (a data record rendered to msh, the same layer format
fontsvc reads) and `sessionfont (cat "conf/font.msh")?` to push it live —
then *recurses* (`def panel [scale]` calling itself with the new scale),
reopening the panel at the new size, so the change is visible immediately
and the session stays up. "log out" reverts the layer (a bare
`sessionfont`) and falls out of the recursion, ending the shell. So the
whole loop — read the saved scale (`from-data (cat …) | get "scale"`),
adjust, persist, apply live, repeat — is a dozen lines of mshl over the
`gui`, `save`, `cat` and `sessionfont` primitives that already existed;
no new machinery. Persist and apply are the same file: `save` writes it,
`cat` reads it back for the push, so a session's setting outlives the
session (the next login's auto-scale reads it), and the live push resizes
the running session's type at once.

The `guishell` drill now drives the round trip end to end: sign in as
alice, watch the shell auto-apply her saved scale on login (`fontsvc:
reconfigured (ui 24px, scale 1.50)`), press *smaller* then *apply* and
watch the new scale persist and push (`(ui 20px, scale 1.25)`) with the
panel reopening at it, then log out and watch it revert (`(ui 16px, scale
1.00)`). A settings UI written in mshl, editing the user's own home,
applied through the one shared font service.

**Rendering pass (as built, 2026-09-08).** The first look was honest but
crude — a 400×240 window marooned on a 640×480 scanout, 1-bit 8×16 glyphs
blitted 1:1 and then nearest-neighbour-upscaled by the viewer into hard
blocks. Three changes, no new font asset. (1) The compositor's scanout
went to **1024×768** (`fb_w`/`fb_h`), so there are more real pixels and the
viewer scales less; the framebuffer is now 768 DMA pages, and a
full-scanout *surface* (the terminal's, gpucli's) is 768 pages too — which
overran the kernel's `shm_max_pages` (384), so that cap rose to 768 (a
full scanout is the largest single shared buffer the system hands out).
(2) The GUI font is drawn at **2× crisp** (`drawGlyph`): each source pixel
becomes a solid 2×2 block — a bigger 16×32 cell, sharp, reusing the one
bitmap font. Two smoothing passes were tried and rejected first: EPX/
Scale2x (a sprite scaler that rounds *every* corner, including a letter's
intended square ones — blobby) and bilinear grayscale AA (soft edges, but
at this size it just reads blurry). A 1-bit bitmap has no detail to
smooth *into*; the honest choices are crisp-blocky or a real larger/vector
font (a later arc), and crisp is what a pixel font should be. (3) A
real **layout**: a centred 680×460 window, a title with a rule under it,
consistent padding and line spacing, and widget chrome — buttons are
padded outlined boxes (filled and brightly outlined when focused, a quiet
fill otherwise), fields a label over a full-width outlined value box with
a cursor. The terminal, which sizes itself to the scanout, and every
graphical drill's pixel checks were updated to the new geometry. Real
grayscale-antialiased type is still a later arc; this is the bounded pass
that makes the GUI look intentional.

**Theming and accessibility (as built, 2026-09-09).** The rendering pass
made the GUI look intentional but hardcoded its colours; this makes the
look a *theme* — a set of semantic tokens, not scattered literals — and
turns colour into an accessibility surface. The mshl GUI runtime
(`user/guicmds.zig`) now draws from a `Palette` of roles (bg, surface,
raised-surface, text, muted text, title, border, focus, primary +
primary-ink, danger + danger-ink, field, and the border/focus
thicknesses), resolved from three *composable* appearance axes: theme
(dark default / light), contrast (normal / high) and colours (default /
colourblind-safe). They combine — dark + high-contrast + colourblind-safe
is a real, distinct palette. High contrast pushes the ground and ink to
the extremes and bolds the outlines and the focus ring; colourblind-safe
swaps the accent and danger hues to the Okabe-Ito set (blue vs vermillion,
distinguishable across the common CVDs — no red/green cue), and meaning is
never carried by colour alone: a control's raised shape and its label say
what it is too. Widgets got depth without gradients — a button is a filled
box with a one-shade-lighter top edge and a one-shade-darker bottom edge
(`shade` scales the fill's channels), a border, and, when focused, a
bright ring; a `variant` field gives it semantic colour (primary = the
accent, danger = destructive, else the neutral surface), so the login
form's "sign in" and the settings "apply" read as the primary action and
"log out" as the destructive one. The renderer also grew a small layout
engine — `column` stacks, `row` flows left-to-right, buttons auto-size to
their label — over the old single-column walk.

Where the palette comes from is the honest part: fontsvc, already the
appearance authority (it owns the accessibility *scale* and merges the
system + per-user settings layers), now also parses the appearance axes
from that same `conf/font.msh` layer and serves them (`FontReq.appearance`
→ the packed flags). guicmds queries it as each window opens and resolves
its palette, so a user's theme and their high-contrast / colourblind-safe
switches are *system-wide* (every GUI, the greeter included) and ride the
same per-user push the font scale does — set them in your `conf/font.msh`
and the next login (or a live `sessionfont` push) recolours the whole
session.

The settings desktop drives all of it. The post-login shell's panel grew
an *appearance* section — theme, contrast and colours, each a button that
cycles its axis — beside the text-scale controls, laid out in `row`
groups. "apply" writes the whole appearance (`to-data { scale, theme,
contrast, colours }`, so the hyphenated `cb-safe` is quoted and
round-trips) to the user's home and pushes it live, and the panel reopens
recoloured; the accessibility switches persist for the next login. One
bug surfaced the layered-settings contract: `lib/settings.merge` keeps the
*system* layer's keys and lets a user override them, so a key the user
sets but the system layer never declared is dropped — the theme toggled
in the panel but reverted on apply until `theme`/`contrast`/`colors` were
added to the system `conf/font.msh` too. The `guishell` drill now drives
the appearance round trip: sign in, turn contrast high and colours
cb-safe, apply, and a screendump confirms the reopened window's ground is
pure black (the Okabe-Ito accent lighting the "apply" button) before
logging out.

**Fixes from driving it by hand (2026-09-09).** Three things the drills
missed but a person found in `run-gui`. (1) The settings panel overflowed
the fixed 460-px window (the "apply"/"log out" row fell off the bottom);
the window now *sizes to its content* — a measuring pass lays the tree out
with the pixel-writing primitives suppressed (`measuring`), and the
surface is created at that height, clamped to the scanout and re-centred,
before it opens. (2) Repeatedly applying settings crashed the VM to a
clean exit: each apply reopens the panel (the `def panel` recursion), and
`closeSurface` destroyed the compositor surface but never *unmapped its
pixel buffer or dropped its cap*, so a ~1.25-MB mapping leaked per reopen
until the shell's shm quota was spent, `openSurface` failed, and the
essential shell exited — taking the interactive session down with it. Now
close unmaps and drops; the `guishell` drill cycles apply several times so
a regression trips it. (3) There was no cursor: `run-gui` handed the guest
only a keyboard, and the guishell profile used the keyboard-only
compositor. The post-login shell now runs on the pointer-capable
compositor (`compositor-ptr`), and a virtio tablet rides along in both
`run-gui` and the drill — so clicks route to widgets, keyboard-driven
tests still pass, and an idle cursor stays hidden (no screendump noise).

**The settings shell's memory (2026-09-09).** The surface-buffer leak
above was real but not the whole story: freeing it, the shell still fell
over after ~7 applies with `mshrun: out of memory` — the interpreter's,
not the compositor's. Two causes, both from a GUI that *reopens*
repeatedly. First, the shell looped by **recursion** (`def panel … panel
…`), and a never-returning tail call keeps every prior frame's scope
alive, so the call chain and its bindings grew without bound; it is now a
`while` loop that reads the saved appearance each pass, so a pass's state
is dead once it ends. Second — the deeper one — the GUI runtime's own
event loop never **reclaimed** the per-render view trees: each render
calls `view` and builds a fresh widget tree, and mshl retains escaping
values in reference-counted boxes that are only swept at statement
boundaries — but a `gui` call is one long statement, so the dead trees
piled up across every render of every panel until the box heap was spent.
The runtime now calls `it.reclaim()` at the top of each render, draining
the previous frame's garbage; that bounds *any* long-running GUI (a
counter clicked a thousand times, a shell reopened all afternoon), not
just this one. A drill that cycles apply a dozen times guards it.

**Rounded widgets and a live clock (as built, 2026-09-09).** Two things a
person asked for after living with the flat look: softer shapes and a
login that shows the time. The renderer grew anti-aliased rounded
rectangles — `fillRoundRect` fills the straight bands solid and feathers
each corner's quarter-disc with `blendPx` (coverage = `r + 0.5 − dist`, a
~1px edge), and `panel` draws a rounded fill inside a rounded border of a
given thickness, its inner corners AA against the border, the outer
against the ground. Buttons and fields are `panel`s now (radius 10 / 8);
focus is one mechanism with the border — a bright, thicker ring plus a
one-shade lift of the fill (still a double cue, never colour alone) — and
a hair of top highlight stands in for the old hard depth bars. Spacing
opened up a little. The window itself stays square (its surface is opaque,
so rounding it would only paint the ground colour into the corners); the
rounding is on the controls, where it reads.

The clock needed the display loop to wake without input, which it never
did — `next_input` parks forever in the compositor. So the protocol grew
`next_input_tick { ms }`: the reader also asks for a periodic tick, and if
no real input arrives the compositor answers with a `kind` 2 event so the
client re-renders. The compositor rides its existing input doorbell — a
kernel timer (`timer_arm`) signals `key_bell` with a distinct bit (2), the
serve loop reads the latched bits from `notify_wait` and, on the tick bit,
hands a tick to every ticking reader with a parked token and retains a
coalesced pending tick for busy clients; the timer is
armed only while some reader wants ticks (the shortest period any asks)
and disarmed when none do, so an idle compositor never wakes. The mshl
`gui` spec gained `tick: <ms>` (or `true` → 1s); on a tick the runtime
recomputes the *view* from the unchanged state (no `update`), so a `view`
that reads `(date)` refreshes on its own — a live GUI with no busy-wait.
Local apps only (a remote view would need a round trip per tick). The
front door (`gui-session.msh`) now shows a big `HH:MM:SS` over a `Sep 9,
2026` date above the fields; the time comes from `(date)` (the RTC read at
boot, no cap needed), month names from a small `match` in the script
because the `date` record carries only numeric parts and a bare ISO
string — a locale-agnostic source (CLDR) is stashed for later. The
`gsession`/`gisession`/`guishell` drills still drive the login green with
the clock ticking under them; the widget hit-boxes do not move because the
clock is a label and the column lays out by height, not width.

**The fabric GUI (as built, 2026-09-09).** The payoff of the GUI-as-a-
service model: a GUI can run on another node. Because an mshl GUI is a
pure `update`/`view` over a declarative tree, the whole app is data — the
view tree that comes out, the event id that goes in — so it ships across
the fabric with nothing lost. `gui { …, node: N }` makes the runtime a
pure *viewer*: it reconstructs the app (update + view) as one worker
script that reads `$in = { state, ev, apply }` and returns `{ state, tree
}` — the same trick the crash-isolation path already used for `update`
alone, now covering `view` too — and runs it on node N over the fabric
(`fabcmds.runRemote`, the very code the `remote` command uses) once per
event. The viewer holds no app logic: it renders the tree that comes
back, routes input, threads the returned state, and on a dropped round
trip keeps the last good frame (let-it-crash across the wire). The window
sizes and the initial view still work locally because the app closures
*are* present locally — the definition lives in the script and is shipped
to execute elsewhere, exactly as a `remote` block is.

The drill (`fabgui`) is the repo's first display on a fabric node: node 1
is the proven `flogin` fabric host (it accepts remote stages), node 2
boots the new `fabgui` profile — a fabric client with the graphical
devices — and runs a counter whose `node: 1` puts its state, update and
view on node 1. The app script waits for the mesh (a `remote 1` probe
retried like the fabric drill's) before opening the window, so the window
appearing already proves the join and the first remote view. The runner
presses increment twice and quit over QMP; each event round-trips to node
1 and the final `fabgui: done count=2` — the count computed on node 1 —
comes back to node 2. A GUI you cannot tell is remote.

The stage is *persistent*: opened once when the window opens and reused
for every event, so node 1's log shows a single `remote spawn request
served … remote stage up` for the whole session rather than one per
event. `mshrun`'s remote-stage loop no longer exits after its one answer
(a one-shot `remote` caller still ends it by tearing the session down —
`peer_dead`); it resets its arena per run, so runs do not accumulate.
`fabcmds.Stage` (open / call / close) spawns the stage once, re-sends the
(small, unchanging) app script with each event's input on the kept
session, and the fabric proxies that session across calls the same way a
remote home's does. If the node is unreachable when the window opens, the
runtime falls back to running the app in-process — its closures are
present locally — a graceful degradation. The domain spawn on the host is
paid once, not per keystroke.

**Cross-node notifications: a signal primitive (as built, 2026-09-09).**
The fabric could move state and calls; it could not, until now, let one
node *wake* another. The primitive is a `signal`: `(signal)` creates one
(a mshl handle over a kernel notification cap the runtime holds), `wait`
blocks on it and returns the bits that woke it, and `notify NODE NAME
BITS` rings it from anywhere in the mesh. A signal is named on the fabric
by the same `publish` the concurrency arc already had — `publish` is
overloaded on its argument's shape (a worker handle publishes a channel,
a signal handle publishes a notification), so a waiter does `let s =
(signal); publish "evt" $s; wait $s` and any node fires `notify 1 "evt"
5`. The wake is a single one-way wire frame — `fw_notify` (frame type 22,
wire version bumped 6→7), `[a][b][bits]` three little-endian words, no
reply and no ack. `fabsvc` on the naming node holds the published
signal's notification cap in its `Export` (a new `notif` field); when
`fw_notify` lands it does `findPublished(name)` and signals a copy of
that cap, so the sender's `wait` returns with the bits. Fire-and-forget
by design: like a doorbell, a lost ring is simply not heard — there is no
shared clock to assume and nothing to retransmit. Local `notify` (same
node) skips the wire and signals the export directly, so the primitive
reads the same whether the waiter is here or across the mesh.

The drill (`fabsignal`) is a two-node exchange with no display and no
console: node 1 (profile `fabsig`, the fabric seed) publishes `"evt"` and
blocks in `wait`; node 2 (profile `fabsigtx`) joins over the socket and
fires `notify 1 "evt" 5` forty times over ~20s, so the first frame to
land wakes node 1 — its log shows `fabsig: woke bits=5` four milliseconds
after node 2 reports the join, then a clean essential-unit shutdown. The
`notify NODE NAME BITS` argument packing reuses a single `FabReq` word
(`packNodeBits`: 16-bit node, 48-bit bits), so the request stays within
the three-word payload the fabric control channel already carried.

**The system font service (as built, 2026-09-08).** The bitmap font was
the ceiling on how the GUI could look; real type meant a vector-font
stack, and the shape it took is a *service every text program goes
through* — so type is consistent and, crucially, scaled in one place
(accessibility, the thing Linux fumbles because every toolkit scales on
its own). Three pieces. (1) `lib/font.zig` — a from-scratch rasterizer,
pure and host-tested: it parses the SFNT tables (`head`/`maxp`/`hhea`/
`hmtx`/`cmap`/`loca`/`glyf`, or `CFF `), decodes both outline flavours —
TrueType (`glyf`, simple + composite, quadratic Béziers) and
OpenType/PostScript (`CFF ` Type2 charstrings, cubic Béziers) — and fills
either with one 4× supersampled non-zero-winding scanline rasterizer into
an 8-bit coverage bitmap. Every format converges here — WOFF (zlib) and
WOFF2 (Brotli + a glyf/loca transform, lib/woff2.zig over lib/brotli.zig)
are additive container front-ends that normalize to the SFNT it reads. (2)
`user/fontsvc.zig` — the service: it scans the boot archive's assets/fonts
tier and registers every `.ttf` it finds by its family name (from the
`name` table) into a **font registry** — the bundled IBM Plex Sans, Mono
and Serif (OFL), and any font dropped there; no filesystem needed, so it
runs in any profile. It owns the effective font settings (a family name
and a base size per role, plus a scale factor), and rasterizes glyphs on
demand into a **shared coverage atlas** — a client attaches a request/response buffer, maps the atlas
once, and `layout`s each string; fontsvc shapes it, caches each glyph in
the atlas, and writes the glyph run (pen positions + atlas rects +
metrics) back into the buffer. **Per-client buffers (2026-09-10):** the
buffer was a single global, so a second client's `attach_buf` unmapped and
repointed it and the first client's next `layout` read a stale, foreign
buffer and faulted — the race behind the `desktop` drill's flake (its two
windows are the only two GUI processes sharing one fontsvc, and under load
their requests interleaved). fontsvc now keys each buffer by the badge the
client invokes with: a GUI client `register`s (like the compositor) for a
fresh badge (2..) so its buffer is its own; an unregistered client keeps
badge 0, one shared slot — the single-client legacy (the terminal, a
drill), unchanged. It never draws: rendering stays
client-side, so the trusted path is untouched and a glyph bitmap is all
that crosses. (3) The mshl GUI runtime is the first client — it lays out
proportionally (measured widths size the buttons and fields), blits each
glyph's coverage from the atlas over its own background with its own
colour, and falls back to the bitmap font when no `font` cap is present.
The login form and the counter now render in real IBM Plex Sans, crisp
and anti-aliased. The terminal is the second client: a monospace grid, so
it does not want proportional layout — it takes the mono role's advance
and line height as the cell size, fetches each byte's glyph from fontsvc
once (caching it locally by codepoint, so a warmed console does no IPC per
character), and blits coverage at fixed cells. So the shell console — the
post-login seat — is real IBM Plex Mono too, at the same scale as
everything else, with the same bitmap fallback.

The effective sizes and the accessibility scale are data, not constants:
fontsvc reads `conf/font.msh` (the system settings layer) at startup —
parsed with mshl and run through `lib/settings.merge`, the same substrate
every other program's settings use — for the per-role base sizes and a
single `scale`. Every size is multiplied by `scale`, and because all text
goes through fontsvc and the GUI lays out from the *scaled* metrics, one
`scale: 1.5` resizes the whole UI at once and the layout reflows to match
(bigger buttons, wider fields, taller rows) — the system-wide
accessibility knob, the thing Linux never manages because each toolkit
scales on its own. The same file names a font family per role
(`ui_family`, `title_family`, `mono_family`); since fontsvc registers
whatever `.ttf` is under assets/fonts by family name, installing a font is
dropping the file there and naming it here — the system's typographic
personality is data, not code (a serif title, say, next to a sans body).
On a real system with a disk that directory is on the filesystem, not just
the archive: `fontsvc` in filesystem mode (`arg 1` + a fonts-dir view)
lists it and reads each `.ttf` off mossfs, so a font a user drops there
persists and loads with no OS rebuild (the diskless default reads the
bundled families from the archive instead), and a `rescan` request picks
up a font added since start-up with no restart at all — install is live.
The `gboom` drill renders through a filesystem-mode fontsvc (families log
tagged `(fs)`); the `fontrescan` drill installs a font at runtime — a
client copies a `.ttf` into the fonts directory and calls `rescan`, and
the new family registers on the spot. A paid-for lesson from that drill:
init parses each unit file into an arena it resets before the next, and
the mshl parser *copies* quoted strings into it — so a quoted give path
like `fs: "assets/fonts"` dangled once enough units pushed the reuse past
it (bare words slice the persistent archive and were fine); init now
copies every kept give string into a pool that outlives the parse. The per-user layer plugs into the same `merge` call (a
user's `home/<user>/conf/font.msh` over the system one), and a session now
pushes it. **The per-user scale push (as built, 2026-09-09).** fontsvc is a
singleton — one atlas, one effective scale — so a per-user scale is the
logged-in user's scale applied to the shared service for the life of their
session. fontsvc keeps the system layer's text and gains a `reconfigure`
request: a client stages the user's `font.msh` in the request buffer and
fontsvc merges it over the system layer (the same `lib/settings.merge`,
locked keys and all) and re-applies scale, sizes and families; an empty
push reverts to the system layer alone (logout). New sizes just produce new
atlas entries on a client's next layout, so the change is picked up with no
invalidation. Because a user overriding only `scale` keeps the system's
sizes, `scale: 1.5` over a system `ui: 16` yields an effective 24 px — and
every client that lays out through fontsvc renders larger, which is the
accessibility knob made personal. Drilled (`fontscale`): a session-stand-in
(`fontpush`, the same idiom as the `fontrescan` client) reads a user's font
layer, pushes it, reads back the ui role's size (24 px), then reverts on
logout (back to 16 px) — fontsvc logs each reconfigure. Wiring this into the
automatic login flow — usersvc or the session pushing on sign-in — waits on
a post-login GUI that renders through fontsvc to show it (today post-login
is the bitmap-fallback terminal); the mechanism is proven and ready for it.

Paid-for lessons: a service reached by a `unit:` give
must still run init's boot handshake (answer `go`) even if it takes no
caps, or init deems it unwired; and the rasterizer's `top` is the bitmap's
signed device-y offset from the baseline (negative above), so the client
*adds* it — subtracting scattered every glyph off the line.

**Font scale and geometry (2026-09-12).** Windowframe snapshots each role's
pixel size, line height and ascent together, and sends that explicit device
size for layout. Fontsvc rounds the effective size before both metrics and
rasterization; an explicit device size is not scaled a second time. This
prevents a global scale change from drawing new-sized glyphs into cached
old-sized controls. Settings refreshes its snapshot before measuring each
reopened window; the atlas remains mapped once instead of leaking a mapping
per Apply. Existing ordinary windows and terminal grids keep a consistent
size snapshot until reopened, rather than changing glyph size underneath
their geometry or glyph caches.

The resident dock and top bar refresh their snapshots on render and recreate
their surfaces and hit boxes when metrics change. The compositor's
`gpu_no_activate` creation flag lets this resident chrome resize without
stealing focus from Settings. The desktop drill applies 1.5 -> 1.0 -> 1.5 in
one Settings process, checks geometry returns to its original position and
captures both sizes. Window sizing centres and clamps content inside the
work area between the scaled top bar and dock. The font drill compares implicit and explicit layout
at the scaled size to catch double application of scale.

**Font client lifetime (2026-09-12).** Client records grow in page-sized
slabs, with independent request buffers keyed by the kernel-authenticated
badge. A last-endpoint `client_dead` unmaps that buffer, clears its record
and releases an empty slab. Fontsvc and the compositor drop their local
minted endpoint after replying with a copy: retaining it prevents the
kernel from ever observing the client's death. Both now use monotonic u64
identities without the old 250-registration lifetime ceiling. The 2026-09-16
review found clipsvc and localesvc — the same register/attach client model
— still keeping their copies: clipsvc's `client_dead` branch was
unreachable and localesvc had none (and still the 8-client, 250-badge
ceilings). Both now drop the copy, reclaim on death (`… client reclaimed`
in the log) and size their tables for concurrent clients. *Lesson:* a fix
to a shared pattern has to visit every copy of the pattern. Windowframe
commits buffer setup only after a successful attach, allowing a failed
allocation to be retried; the terminal grid registers independently from
its frame. The fontscale drill keeps 16 clients attached with distinct
buffers and checks glyph output across 1024 registrations.

This removes fontsvc's eight-client limit, not the kernel's bounded
resource pools: currently 64 shared-memory objects systemwide, 64 mappings
per domain, and 256 live badges systemwide. Those pools and quotas still
bound simultaneous use; exiting clients return their resources. General
kernel pool growth is separate from service lifetime management.

**Font formats (WOFF as built, 2026-09-08).** The formats are additive
front-ends that converge on the SFNT the parser already reads: a `toSfnt`
step normalises the input before `Font.parse`. WOFF is the first — a
zlib-per-table wrapper: `toSfnt` reads the WOFF directory and decompresses
each table (via `std.compress.flate`, which compiles freestanding) into a
reassembled SFNT; an SFNT input is returned untouched, so only a
compressed font costs anything. fontsvc keeps a decompress heap for the
result (a `Font` borrows its bytes).

**OTF/CFF (as built, 2026-09-08).** OpenType/PostScript fonts carry their
outlines not as `glyf`/`loca` but as a `CFF ` table: a compact structure of
INDEXes (Name, Top DICT, String, Global Subrs, CharStrings) and DICTs
(operator-follows-operands key/value blocks) whose glyphs are Type2
charstrings — a little stack machine of moveto/lineto/curveto ops with
**cubic** Béziers, hint operators, and subroutine calls (`callsubr`/
`callgsubr`, biased indices into a shared subr INDEX). `Font.parse` now
accepts a `CFF ` table (no `glyf`): `parseCff` walks the INDEXes and the
Top/Private DICTs down to the three INDEXes the interpreter needs
(CharStrings, global subrs, local subrs), and `rasterize` dispatches to a
Type2 interpreter (`execCharstring`) that emits an all-on-curve outline —
cubics flattened by `flattenCubic`, everything else identical to the glyf
path, so **one** scanline fill serves both. Non-CID only (a single Top +
Private DICT); CID-keyed fonts (FDArray/FDSelect) return `Unsupported`, a
later refinement. Width operands (which the first stack-clearing op may
carry) are detected and dropped — advances come from `hmtx`. `toSfnt`
already passed `OTTO` through untouched, so an OTF drops straight in. The
`fontrescan` drill now installs *two* real fonts live — IBM Plex Serif
(WOFF/zlib) and Source Code Pro (OTF/CFF) — covering both container
front-ends end to end; a host test also parses+rasterizes a hand-built
minimal CFF (a Type2 square) as a fast regression. WOFF2 (Brotli + table
transforms) is the remaining front-end.

**Brotli decoder (WOFF2 stage 1, as built, 2026-09-08).** WOFF2's tables
are a raw Brotli stream, so WOFF2 needs a Brotli decompressor — a large one,
with no equivalent in std. `lib/brotli.zig` is a from-scratch RFC 7932
decoder: an LSB-first bit reader, canonical prefix codes decoded through a
bit-reversed lookup table (Brotli packs codes LSB-first, unlike Deflate — a
puff.c-style MSB walk silently mis-decodes same-length symbols, the bug that
cost the most here), the full meta-block machinery (block-type/count
switching, literal/distance context maps with RLE + inverse-MTF, the
insert-and-copy command split via the cell-position table, the distance
ring buffer and its roll compensation), and the 122 KB static dictionary +
121 word transforms for dictionary references. It is a straight-through
decoder: the decompressed size is known (WOFF2 states it), so the output
buffer is the window and there is no ring-buffer wrap or resumable state.
The fixed tables (dictionary, context lookup, transforms) are RFC-defined
data lifted verbatim from the reference (MIT, `lib/brotli/LICENSE`); the
logic is independent. Validated by fuzzing 70 corpora (empty, tiny, binary,
random, text, CSS, font bytes, a real WOFF2) across every quality level
against the reference `brotli`, plus committed vectors (dictionary, copy,
store paths). Freestanding-safe (arena over a caller heap), so fontsvc can
use it directly.

**WOFF2 (as built, 2026-09-08).** `lib/woff2.zig` sits on the Brotli decoder
and completes the container: parse the WOFF2 header + table directory (with
its UIntBase128 and 255UInt16 compact integers and the 63-entry known-tag
table), Brotli-decompress the concatenated table data, and reverse the
`glyf`/`loca` transform. That transform is the substance: the outlines are
split across seven sub-streams (contour counts, per-contour point counts,
point flags, the coordinate triplet stream, composite data, an explicit-bbox
bitmap + values, and instructions), and reconstruction walks them per glyph —
decoding the triplet-packed coordinates, re-encoding standard `glyf` flags +
delta runs, computing the bbox where the font omitted it (simple glyphs),
sizing composites from their component flags — then rebuilds `loca` from the
resulting glyph offsets. Untransformed tables are copied; the rare `hmtx`
transform is refused. The reassembled SFNT flows into the same `Font.parse`.
`toSfnt` gained an allocator (used only here); fontsvc passes a reset-per-font
scratch heap, and `.woff2` is a recognised font extension, so a WOFF2 dropped
in the fonts dir installs like any other. Validated hard: every glyph of two
real fonts — Source Code Pro (296 glyphs) against a fontTools reference, and
IBM Plex Sans (1025 glyphs, 485 of them composites) against the original TTF —
rasterizes byte-identically; the reconstructed `glyf` even matches the
declared `origLength`. The `fontrescan` drill now installs all three
front-ends live (WOFF, OTF/CFF, WOFF2), each registering its family.

What's left for the arc: richer layout, subpixel, and the fabric-remote
GUI the data-only design already allows. (Pointer input, the per-user
scale push, and TrueType hinting have landed.)

**TrueType hinting, stage 1 — the interpreter (as built, 2026-09-09).**
A glyph's outline, scaled to a small pixel size and filled, blurs its
stems across pixel boundaries; the crispness real type has at UI sizes
comes from *hinting* — a bytecode program, shipped in the font, that
grid-fits the outline so stems land on whole pixels. moss reads real
fonts (IBM Plex Mono/Sans both carry hint programs), so the honest thing
is to run them: `lib/tthint.zig` is a from-scratch TrueType instruction
interpreter. It is a stack machine over 26.6 fixed-point pixel
coordinates with the full graphics state (projection/freedom/dual
vectors, three reference points, three zone pointers, a super-round
state, loop counter, minimum distance, cut-ins, delta base/shift), a
storage area, a scaled control-value table (CVT), user-defined functions,
and two point zones (the glyph and the twilight scratch zone). Stage 1 is
the VM and the two size-independent/per-size programs it runs: `fpgm`
(once, to define functions) and `prep` (per size, to set the graphics
state and scale the CVT). Essentially the whole instruction set is
implemented — pushes, the stack ops, arithmetic and logic in 26.6,
rounding in every mode, control flow (IF/ELSE/JMPR/JROT/JROF),
FDEF/CALL/LOOPCALL, storage and CVT reads/writes, the graphics-state
setters, measurement (GC/MD/MPPEM), the point-movement family
(MDAP/MIAP/MDRP/MIRP/IP/SHP/IUP/…) and deltas — because a called function
uses any of it. Two decisions shape the design. First, **hinting is
best-effort**: any malformed program, unimplemented corner, or bound
overrun returns `error.Hint`, and the caller (stage 2) simply keeps the
unhinted outline — so rendering never breaks and the opcode set can grow
under real fonts. Second, **`maxp` is not trusted**: real fonts routinely
under-report (IBM Plex Mono declares maxFunctionDefs=0 while its fpgm
defines functions, and maxSizeOfInstructions=3 while glyphs carry 58+
instruction bytes), so the stack, storage, function table and twilight
zone are provisioned from generous minimums, not the font's claims. The
paid-for bug was in MINDEX: it must move the k-th stack element to the
top (net −1, for the popped index), but an extra decrement made it net
−2, and IBM Plex Mono's prep — which threads values through deep
MINDEX/ROLL/IF chains to pick a CVT value for the current ppem —
desynced the stack and tripped a SWAP underflow a hundred instructions
later. Verified two ways: a synthetic fpgm+prep unit test (push,
arithmetic, RCVT/WCVTP, storage, IF, FDEF/CALL, rounding) with asserted
results, and a real-program smoke test running IBM Plex Mono's own
`fpgm`+`prep` (extracted as small vectors) clean across every UI ppem
(8–48).

**TrueType hinting, stage 2 — glyph fitting, wired (as built,
2026-09-09).** The visible half: run each glyph's own program and
rasterize the *fitted* outline. `rasterizeHinted` loads a simple glyph's
points in font units (composites fall back — they are the accented
letters, not the stems that matter), scales them to 26.6, appends the
four phantom points (the horizontal pair carrying the side bearing and
advance from `hmtx`, the vertical pair the bbox top/bottom), builds the
glyph zone and hands it to the interpreter's `hintGlyph`, which restarts
from the graphics state prep left and runs the glyph's instructions —
moving points onto the grid, the glyph program calling IUP itself to drag
the untouched points along. The fitted 26.6 points come back, convert to
pixel coordinates, and flow into the *same* scanline fill the unhinted
path uses — a small refactor split `fillOutline` out of `rasterize` so
both feed it, the hinted path passing points already in pixels (scale 1).
The advance stays the linear one, so grid-fitting changes the glyph's
shape, never the layout. Every failure path — a composite, an
unimplemented opcode, a bound overrun — returns `error.Hint` and the
caller keeps the plain fill, so a font moss cannot fully hint still
renders.

fontsvc drives it: a small cache holds one prepared hinter per (family,
device ppem) — dear to build (it runs fpgm+prep), cheap to reuse across
every glyph at that size — each in its own backing heap, evicting the
oldest when full. A glyph is hinted when its family carries a program,
else filled plain. Verified end to end both ways: a host test rasterizes
IBM Plex Mono's `H` hinted and unhinted at 16px and asserts the hinted
bitmap has strictly fewer mid-grey (anti-aliased-edge) pixels — the
measurable signature of stems snapped to whole pixels — and the running
system proves it live, the `term` drill asserting `fontsvc: hinting 'IBM
Plex Mono' at 15px` while both bundled hinted families (Mono and Sans)
grid-fit clean across every UI size (15/16/22/24px) with no drill
regressing. Real type, from the font's own instructions, at moss's sizes.

**Smoother proportional text (as built, 2026-09-10).** Once the scanout
went to 1280×1024 and the window is shown on a Retina 2× display, the
grid-fit look — crisp but a touch digital — was worth trading for shape
fidelity on the *proportional* UI text (the macOS approach: minimal
hinting, heavy AA). Two changes. The rasterizer's supersampling went 4→8
per axis (16→64 samples/pixel), so curve edges carry a finer coverage
gradient; glyphs are cached in the atlas, so it is a one-time cost per
glyph and size. And fontsvc now hints only the **mono** role — the
terminal, where snapped stems and even spacing matter (and the `term`
drill's hinting assertion lives) — while the `ui` and `title` roles render
*unhinted*, their outlines following the true curve for the AA to smooth.
The hinting interpreter and stage-2 fitting stay exactly as built; only
which roles ask for them changed. Open for the arc: subpixel, the
fabric-remote GUI.

**A scrollable list and a two-pane split (as built, 2026-09-10).** The
widget set (label/button/field/row/column) had no way to show more items
than fit, which a file explorer needs, so two widgets landed. A **`list`**
is a viewport of a fixed pixel height (`h`) over its `rows` (each `{id,
cells}`), with optional `cols` (`{title, w}`) for a header and column
layout: it clips its rows to the viewport, draws a proportional scrollbar
when the rows overflow, highlights the selected row, and truncates a cell
that overruns its column with an ellipsis. A **`split`** places a
fixed-width `left` node beside a `right` node that fills the rest, divided
by a hairline — the sidebar layout. Two pieces of machinery made the list
work against the immediate-mode renderer. First, a **clip rectangle** the
drawing primitives honour (`putPx`/`fillRect`/`blendPx`), reset to the
whole window each render and narrowed to the viewport while rows are drawn,
so a partial bottom row is cut cleanly rather than spilling. Second, the
list's **interaction state — scroll offset and selection — is owned by the
runtime and keyed by the widget's id** (like a text field's edit buffer,
in `ListState`), with a `key` that resets scroll/selection when the
content changes (a new directory), so the mshl app stays declarative: it
emits the rows, the runtime remembers where the user is in them. A list is
one focusable (its rows never eat the 16-focusable budget); a click hit-
tests to a row (a reclick opens it), the scrollbar pages, and — once arrow
keys were added to the keymap (evdev up/down → private control bytes) — the
selection moves by key with the view scrolling to keep it visible, Enter
opening it. Selection follows the selection *only when it moves* (a click
or arrow), never on a plain render, so a free scroll (the scrollbar) is not
clamped back. A list fires `{id, row, activated}` — `activated` true for
Enter or a reclick (open), false for a plain selection — and the app maps
`row` to its data. The `listdemo` drill drives it end to end: arrow the
selection down past the viewport (proving it auto-scrolls) and Enter to
open the row it lands on. **Lesson (paid for here):** a value a `view`
builds with `map` lives in the interpreter's *call scopes*, which `reclaim`
collects between renders — so a list whose rows are `map`-generated and
held across renders has its backing overwritten (a corrupt tree, a
vanishing widget). Rows from a literal or from a command like `ls` (which
dupes into the bump arena) are stable; the file explorer builds its rows
from `ls`, so it is unaffected, but a `map`-in-`view` that is retained is a
trap until the interpreter promotes such results out of the call scope.

**The file explorer, local (as built, 2026-09-10).** A two-pane explorer
written in mshl (`boot/scripts/explorer.msh`): a **Locations** sidebar (Home)
and a file list of the current directory — name, kind, size, directories
first — in a `split`, with an "Up" button, a breadcrumb, and a footer
showing the volume's capability facts. Navigation is state: the app keeps a
`path` string, "Up" is `fs-parent`, opening a folder appends the child; a
row's activation only navigates if the target lists as a directory (it
tries `fs-rows` on it and stays put on an error), so a file open is a
no-op rather than a broken path. The rows come from a new Zig command,
**`fs-rows [path]`** (`user/fscmds.zig`): it does the `ls` listing, sorts
directories first then by name, and returns `{id, cells, icon}` rows with
display strings (plain names, Folder/File/Link kinds, and human sizes like
`2.1 KB`) — built with arena strings so the list widget can hold them across
renders, the point the stage-1 lesson made. The footer reads `df`, which
gained a **`read_only`** field (the bit was already on the `statfs` wire,
just never surfaced to a script) beside `encrypted` — so the explorer
states, from the filesystem itself, whether the volume is encrypted and
whether this view is read-only, the capability facts a browser should show.
An `fs-parent PATH` command (a pure string op) backs "Up". The standalone
`explorer` drill boots it over a read-write view of the disk root, clicks
the first folder, opens it, and closes — the app reporting a non-empty
path proves the click, activation, and descent. The desktop dock gained a
**Files** pill (a lazy session unit, `conf/sessiongui/explorer.msh`, over
the session's own home view), so it launches like Settings and Demo.

**Native medit and selected-document picker (2026-09-12).** `user/medit.zig`
is a tabbed text editor using the shared window frame, font roles,
semantic colors, icons, clipboard, and native controls in `user/widgets.zig`.
The desktop launches it as **Editor**. `lib/editor.zig` adapts medit's line
buffer and Unicode-width logic (source revision recorded in `lib/medit/`),
without SDL, host filesystem APIs, dynamic grammars, or a language server.
Selection, visual-column movement, word navigation, grouped typing, find,
undo/redo, and saved-state tracking are independent of the UI. An edit is
all-or-nothing: allocation failure leaves the live document intact. A
reclaiming pool supports sustained editing, and every tab's undo and redo
stacks draw on one 2 MiB budget (`editor.Budget`, 2026-09-17: it was 2 MiB
per stack per tab against the one 8 MiB pool, so a handful of busy tabs
could starve the document itself). Over budget, the oldest step in the whole
window goes first, whichever tab holds it, so the tab being edited keeps
its recent history and an idle tab pays; the newest step is never the
one evicted. Documents are valid UTF-8,
without NULs, up to 256 KiB and 8192 lines. Existing line endings and trailing
newlines survive load/save, and Enter copies
the local line ending and indentation. The current clipboard transport is limited to
4 KiB; an oversized cut is refused without deleting the selection.

**medit's editing core, brought up to date (2026-12-01).** The first import
took medit's buffer as it stood in September and Moss wrote the rest: an
edit rebuilt the whole document (snapshot the text, concatenate, reload)
and undo kept up to 64 whole-document copies. medit has since made its
buffer cheap to edit and grown the commands an editor is used for; this
round takes both. What is still not taken is listed in ROADMAP's Open
list under "medit, the rest".

*The buffer* (`lib/medit/buffer.zig`, medit `627837c`) stores a terminator
per line. LF, CRLF and a bare CR each end a line and the line never
contains it, so the renderer, the cursor and the search stopped knowing
about `\r`, and a file that mixes terminators — an HL7 v2 batch, CR
between segments and LF between messages — shows a segment per line and
saves byte for byte. A line break typed or pasted takes the terminator of
the line it lands on. Edits are line splices: the cost of a keystroke is
the line it is on. `lib/medit/README.md` lists what Moss changed from
upstream and why; the two that matter are that undo is not in the buffer,
and that every splice does all its allocating before it moves a byte.

*History* (`lib/editor.zig`) records the splices. One record serves both
directions — undoing an insert removes exactly its text, undoing a delete
puts it back — so an op moves between the undo and redo stacks without its
text being copied, and a step costs its text plus a 136-byte record
rather than a copy of the document: the host test that used to keep 64 of
512 edits keeps all 512 in a thirtieth of the budget. A command's splices
share a group and undo as one step, and the step remembers the selection
on both sides of it, so undo puts the selection back as it was. Typing
merges into the previous step up to 64 bytes. "Modified" is the undo depth
compared with the depth at the last save, not a comparison with a kept
copy of the saved text: undoing back to the saved state clears it, and
evicting the steps that led back there makes it permanent. Replacing a
selection is two splices that must both happen or neither: the text goes
in first and the old range, pushed along by it, comes out after, because
taking an insert back out needs no memory (the line it split still has
room for its tail) and putting a delete back would. Multi-splice commands
(a comment toggle over forty lines) are not rolled back if memory runs out
partway: what was done is one undo step and the footer says that Undo
takes it back. The
allocation-failure sweep in the host tests covers both claims.

*The commands*, all medit's and all one undo step: brackets and quotes
bring their pair, a closer already there is stepped over, an opener wraps
a selection, Backspace in an empty pair takes both, and Enter between a
bracket pair opens an indented block (pairs close only before whitespace,
a closer or the line's end, and a quote never pairs beside a word
character, so `don't` types as written; pasted text is never paired);
Alt-Up/Down move the selected lines, Shift-Cmd-D duplicates them,
Shift-Cmd-K deletes them; Tab indents a selection that spans lines and
Shift-Tab dedents; Cmd-/ comments the selected lines at their common
indent or uncomments them, with the syntax chosen by the document's name
(`editor.commentFor`: medit's language table less everything but the
markers, plus `#` for `.msh`); Home goes to the first character and then
column 0; a triple click takes the line, and a drag after a double or
triple click extends by word or line. Search is smart-case (exact only
when the query has an uppercase letter), opens seeded with a one-line
selection and reports its match count; Alt-Cmd-F, or Tab from the find
field, shows a replace field — Enter replaces the selected match and
selects the next (the first press only selects, so what will change is
seen), Cmd-Enter replaces every match as one step. The footer names the
cursor line's terminator when it is CR or CRLF.

The chords are new seat keys (`shared/keyboard.zig`: 173–175, 178–179,
212–213) and the menu items are the editor profile's Edit menu
(`shared/menus.zig`), so the compositor validates a menu invocation of
"Delete Line" the way it validates Save; the line commands are disabled
while a search field has the keyboard, and Toggle Comment while the
document's name has no comment syntax. The editor drill drives move,
duplicate, replace-all, a pair and a comment by chord and checks the
saved file's digest.

Lesson: `std.ArrayList.clearRetainingCapacity` writes `undefined` over
the items it drops in a safe build. A function that returns `list.items`
and then clears the list hands its caller poison — medit's `takeChanges`
does (its default build is ReleaseFast, where the write is skipped). The
first host test that folded the taken log found it. Hand out a list the callee no
longer writes (here: swap two lists).

The editor has **no filesystem view**. The session's `filepicker` unit owns
its home view and draws Open/Save dialogs with folder browsing and filename
entry. `shared/filepicker.zig` exposes a register/attach/open/save/save-as
protocol: there is no client-supplied path parameter. Each registered,
badged channel remembers only its selected document; save cannot target an
unselected name. Client records grow in quota-backed pages and reclaim their
mappings/selection on channel death. A candidate Open uses a fresh channel;
the editor adopts it only after the complete file loads successfully. New and
Open create independent tabs, keeping prior document channels. Save As requires
explicit confirmation
before replacing an existing file. A cancelled dialog preserves the buffer
and its original authority. The listing transport currently returns at most
2048 bytes of names; the picker warns when the listing may be incomplete,
and filename entry remains available.

`user/editorfile.zig` stages an exclusive sibling file, writes and flushes
its contents, renames it over the destination, then flushes the replacement.
The original file is never opened for truncation. A failed final flush is
reported as uncertain and keeps the editor dirty. Reviewing this path found
that rename could mutate directory overlays before a later allocation
failure; mossfs now restores its pre-operation overlays on rename failure.
Host fault-injection and torn-write/remount tests cover replacement rollback
and old-or-new durability. The editor transfers its already-serialized buffer
into saved-state tracking after success, avoiding an allocation failure after
the disk write. Closing a dirty tab requires Save, Discard, or Cancel. Closing
the window
confirms every dirty tab before removing any; Cancel retains all tabs, even
those already marked Discard during that confirmation sequence. Shared surface
recreation retains the old backing store until its
replacement is allocated, allowing the editor to retain unsaved text on a
failed resize. The boot unit table now accommodates 128 entries (98 are
packed with these two new units).

Shortcuts: Cmd+N/O/S, Cmd+Shift+S (Save As), Cmd+F, Cmd+W (close tab),
Shift+Cmd+W (close window), Ctrl+Tab/Shift+Ctrl+Tab (next/previous tab); Cmd+C/X/V/A,
Cmd+Z/Shift+Cmd+Z; Shift+arrows, Option+arrows, Cmd+arrows, and Emacs-style
Ctrl+A/E/B/F/P/N/D/K/Y. Tab inserts spaces to a four-column stop; Shift+Tab
moves to toolbar controls. Find uses Enter for next, Shift+Tab for previous,
and Escape to return to editing. Pointer selection, double-click words,
vertical wheel scrolling, horizontal caret following, and live text scaling
use the same model positions. Syntax highlighting, LSP, remote-file handoff,
external-edit conflict detection, and session restoration remain follow-ons.
The `editor` QEMU drill checks real keyboard editing, clipboard, save/reopen
content hashes, Save As cancellation, preservation of the original on New,
128 registered-client teardown cycles, unselected-save refusal, and dirty-close
cancellation/discard, with normal quota/leak
teardown checks.

**Terminal title-font initialization (2026-09-15).** The windowed terminal
registered its shared frame font client but initialized only its separate mono
grid client. Consequently every fresh Terminal title used the bitmap fallback,
even while shell text and other applications used system fonts. Startup now
attaches the frame atlas and snapshots font metrics/appearance before drawing
chrome and computing the grid origin. The two request buffers remain separate.
The terminal and composed-desktop drills assert both clients are ready, and
capture the rendered title; missing-font environments retain their fallback.

**Rounded floating windows (2026-09-15).** Ordinary frames request the
opt-in `gpu_rounded` surface shape: a bounded 12-pixel corner radius with
integer subpixel coverage shared by frame borders and the compositor. The
compositor blends only corner pixels over the real underlying scene, preserving
its row-copy fast path elsewhere. Pointer hit testing skips fully transparent
corner pixels. Clients cannot read underlying pixels or acquire new authority.
The frame paints matching border arcs after content, without adding padding;
maximized/snapped windows and desktop bars remain rectangular. Document pickers
use floating geometry independently of their parent window's zoom state.

**Subtle window outlines (2026-09-15).** Shared window chrome paints a
one-pixel neutral outline after application content, with a stronger edge for
the active window and a quieter edge for inactive windows. Light/dark palettes
supply the colors; high contrast uses its existing two-pixel, full-contrast
outline. The pass ignores content clipping/scroll transforms and adds no
layout inset, preserving flush document tabs and gutters. It is tied to the
surface that drew chrome, so resident bars and titleless launcher/popups do
not inherit window borders. Partial terminal commits also refresh the edge.

**Edge-aligned Editor and title-bar zoom (2026-09-15).** Editor's tab strip
starts immediately below the title bar and spans the window width. The line
number gutter/document viewport meets the strip and status bar without outer
padding; text keeps its internal gutter spacing. Shared window chrome toggles
maximize/restore on two title-bar clicks within 400 ms and four screen pixels.
Dragging or clicking controls/content cancels the sequence; trusted windows
retain inert zoom controls. Both the green control and double click use the
same work-area geometry and saved floating bounds. QEMU checks isolated clicks,
double-click maximize/restore, preserved geometry, and Editor input afterward.

**Resident GUI lifetime, application discovery, and navigation (2026-09-12).**
A disappearing dock was traced to `scripts/ddock.msh: out of memory` in the
interactive kernel log; the top bar later failed the same way.
`Interp.reclaim()` collected reference-counted boxes,
but each refresh still allocated strings, records and callback frames in the
script's fixed 2 MiB arena. `user/guieval.zig` now brackets GUI loops with
resettable evaluation epochs backed by the reclaiming heap. It pins callback
roots and suspended caller frames, snapshots state/tree before releasing the
previous epoch, and rebuilds hit boxes before using borrowed strings again.
Functions and capability handles in escaping values stay retained. The host
stress test runs 10,000 refreshes with the actual 2 MiB arena and 512 KiB heap,
checks suspended/returned closures, and verifies complete handle/chunk cleanup.
A second test repeatedly reopens large inline views, ensuring closed views
release their ASTs before the next window allocates its callbacks.
Dock, top bar, and ordinary GUI windows share this lifetime discipline.

A persistent session dock ignores Escape; only the standalone dock drill
opts into dismissal. The unit has bounded restart supervision. Both dock and
launcher discover applications through the session init's typed, paginated
catalog. The unit manifest's `app` record declares name, description, icon,
window title, dock preference and order; the unit filename remains the stable
launch identity. Executable headers stay about executable loading: one image
can host several distinct applications. Service units without metadata stay
out of the catalog. Metadata is bounded, validated, and copied into owned
storage, never interpreted as capabilities or a command to execute.

Cmd+Space and Moss > Applications open `user/applauncher.zig`, a transient
surface owned by the top bar, independent of the dock process. Search matches
all words case-insensitively across names/descriptions, ranking name matches
first. Results show icons, descriptions and running indicators. Arrows or
Ctrl+N/P select, Enter launches/restores, and Escape or outside focus dismisses.
The compositor routes the shortcut only to its registered resident bar and
blocks it on trusted input surfaces. Launch uses the existing session init
capability; catalog entries grant no new authority. The overlay uses the same
font roles, colors and text input model as other native controls.

Editor uses its global menus and keyboard shortcuts instead of a duplicate
button toolbar. Files likewise uses File/Go/Window menus. The shared declarative
`breadcrumbs` widget renders a wrapping path, with clickable ancestors and
Left/Right/Home/End plus Enter navigation after Tab focus. Every destination
is a canonical prefix of the current view-relative path. Root means the
current capability root; it never pops or widens the view. Read-only View and
Leave View remain explicit Go actions (Shift+Cmd+L and Alt+Cmd+L). Remote
breadcrumbs retain the selected peer and do not turn remote names into local
filesystem authority.

**Files handoff and shared tabs (2026-09-12).** `lib/ui/tabs.zig` (then `shared/tabs.zig`) owns
allocation-free strip geometry, selection reveal, overflow arrows and hit
regions; `user/tabstrip.zig` renders themed, font-scaled labels, dirty dots,
close buttons and the selected underline. Editor's dynamically allocated tabs
own separate buffers, history, caret/selection, horizontal/vertical scroll,
Find state, status and document channels. All model and strip capacity is
reserved before publishing a new tab. Resource exhaustion preserves existing
edits. A Files handoff replaces only an untouched startup placeholder;
explicit New/Open always adds a tab. Terminal session multiplexing is separate.

Files' `edit-file` binding in `user/documentlaunch.zig` derives a fresh parent
view from the currently browsed capability and offers it with the selected
basename to the broker. The broker validates the text before launch, retains
its own filesystem buffer and exact basename, and exposes only load/save on
that document. Atomic replacement needs sibling-file authority, which stays
inside the broker; Editor never receives directory access. The filesystem
enforces read-only restrictions and explicit revocation of the selected view.
Save As changes the
selected authority only after the user-mediated save succeeds. Remote Files
listings currently lack a file-content handoff and report that limitation.

The offer/commit/claim protocol avoids leaking prepared selections when launch
fails: only the offering client can commit/cancel its ticket, and sender death
reclaims uncommitted entries. Committed entries survive sender shutdown and
remain available across an Editor crash until claimed or session teardown.
Only the separate `documents` receiver capability (exported control endpoint)
can claim them. Editor reserves tab capacity before claiming. Session Editor
has no view grant; the editor drill alone receives a test view to exercise
foreign-ticket rejection, prepared-request reclamation, committed-request
survival, exact-file read-only enforcement, explicit view revocation, reused
parent-badge isolation and single delivery. The desktop drill opens two files into one Editor and saves/reopens across app restart;
model tests cover per-tab state, cancelled window close and allocation failure.

**A service never calls on a stranger's cap (2026-09-16).** The review
of this range found the broker's one blocking hazard: `offer` arrives
with a cap the client says is a parent view, and the broker *calls* on
it (`attach_buf`, then the load). Caps are unforgeable but not
self-describing — the broker could not tell a view from any other
channel, and every registered client holds one of the broker's own
endpoints (the `registered` reply). Hand that back as the "view" and the
broker calls itself: the kernel parks the caller until the server
receives, the server is the thread now parked, and every Open, Save and
handoff in the session hangs, with client deaths never collected. Any
app with the ordinary picker grant could do it. Two fixes, layered. The
kernel now refuses the self-call: each `recv` from userspace records the
receiving domain on the channel (`Channel.server`, identity only), and a
`call` from that same domain returns `Errno.self_call` instead of
blocking — a service handed one of its own endpoints gets an error, and
so does any other service with the same shape. And the broker checks
before it calls: a new syscall `chan_same(a, b)` says whether two caps
name one channel (identity only; comparing two caps you hold reveals
nothing you do not hold), and `offerDocument` accepts a parent view only
if it is an endpoint of the same channel as the home view granted at
setup — the filesystem service's — so the broker never blocks on a
channel it does not already trust. The editor drill's handoff probe
offers the sender's own broker endpoint (refused, and the next real
offer still answered) and calls a badge minted on its own setup channel
(refused by the kernel). *Lesson:* a cap from a client is authority the
client chose to give, not a promise about what is on the other end;
before blocking on it, prove what it is. *Rule (HACKING):* a service
blocks only on caps it was granted at setup or has checked with
`chan_same` against one.

**The dialog is its own process; the broker never waits on a human
(2026-09-16).** The broker used to draw the Open/Save chooser itself,
inside its serve loop: while a dialog was up, every other client's save,
load and Files handoff waited, and so did client-death reaping — "Open
in Editor" in Files froze Files until the Editor's dialog was dismissed.
Now the broker is headless. The dialog is `user/chooser.zig`, a unit the
broker starts through init (`connect_named "chooser"`, so it needs the
`init` self-give and nothing else new) on the first Open. Identity is a
handshake: the broker mints a private badge on its own channel and hands
it over in the one call it ever makes on the chooser (`hello` — a unit
init just started for it, not a client-supplied cap). Only that badge may
pull jobs, because an application posing as the chooser could otherwise
"choose" a path the user never picked and have the Editor load it. From
then on the chooser initiates everything: `chooser_ready` parks at the
broker until an Open or Save As arrives, the application's own call is
parked by token meanwhile, the dialog runs on the chooser's own home-view
grant, and `chooser_done` carries the path back — its reply is the next
job. No capability crosses after `hello`; the chooser returns a string
and the broker loads or saves through its view, as before. Jobs queue
(four; beyond that `busy`, which the Editor already words), a client's
death drops its queued jobs and orphans the one in flight, and the
chooser's death answers the in-flight job "cancelled" and relaunches for
the rest. Every broker reply goes by token now, as the rule says.

The split exposed one thing the single process had for free: stacking.
Files' handoff raises the Editor (`restore_titled`), and with the dialog
in another process that raise buried the panel under the very window it
was blocking — a frozen Editor with its dialog hidden behind it. So the
compositor learned dialogs: `gpu_dialog` on `create_surface` marks a
panel for *the surface that had focus as it was created* (the Editor,
the instant before Cmd-O's dialog appears — no protocol had to name it).
Raising the owner re-raises its dialog over it, and a dock restore of the
owner focuses the dialog instead of the blocked window; other
applications' windows still come in front of both — app-modal, a panel
serving one window, not a system-modal sheet over everything (the first
cut pinned dialogs above every window and the drill's next click on a
Files row hit the dialog instead).

Committed handoffs also expire now (`queued_offer_ttl_s`, 10 s; the
editor drill's broker runs with 1 s so a probe can watch it): an offer
the Editor never claims — it exited between Files' connect and the
enqueue, or crashed before its first poll — used to pin a filesystem view
slot, a 65-page buffer and a client record forever, and then some much
later Editor launch would silently open that file. The broker checks ages
on every message it receives; no timer, since a stale offer harms nobody
until the next request. The desktop drill proves the point of all this:
with the Editor's Open dialog up, Files hands over a document and the
broker queues it before the dialog is dismissed; Escape then lets the
Editor claim it. The editor drill's probe commits an offer, sleeps past
the TTL, and finds `take` empty.

Lesson: a path string is not a document grant. Files' current view may be
narrower or read-only compared with the chooser's home view; resolving a handed
off name against that home would silently widen authority. Keep the selected
view with the broker, and publish tabs only after the entire load succeeds. The
lifetime probes also found two filesystem cleanup bugs: revoked view slots
were skipped on client death, and surviving children retained a reusable
parent badge. Cleanup now releases revoked slots and orphans surviving direct
children before reusing the parent identity, so an unrelated later client
cannot inherit authority to revoke them. The Files-close/save drill also exposed
keyboard focus falling back to the raised menu bar while its labels still
showed Editor. Compositor fallback now prefers a surviving application over
titleless resident chrome, retaining titleless-only and trusted boot surfaces.
Independently retained views survive creator exit; root retains explicit
revocation authority.

**Global application menus and Moss branding (2026-09-12).** The resident
bar now shows the Moss mark, the active application's name, and its menus.
Editor publishes File/Edit/Window; Terminal publishes Edit/Window; Files
publishes File/Go/Window through `gui { menus: "files", … }`; other
scripted windows expose Window actions.
The document picker temporarily publishes its own Cancel command. Menu
commands reuse the same application handlers as keyboard shortcuts, including
the editor's unsaved-document confirmation. Editor Undo/Redo and selection
commands reflect current availability; disabled entries remain visible.

`shared/menus.zig` is the allocation-free, typed catalog of built-in menu
profiles and command IDs. A client publishes a profile and enabled-action
mask for its own surface. The compositor supplies a snapshot token, name,
and profile to the bar; it accepts an invocation only through the explicitly
granted `display_control` channel and only for an enabled, offered command.
Tokens expire on application focus changes, surface incarnation changes,
title changes, and availability changes. A slot reused by another window
cannot inherit an old menu target. Titleless resident chrome and dropdowns
retain the last active application; trusted focus suppresses application
menus and rejects invocation. One validated command can queue for a busy
client, and is delivered before focus notifications. The bar receives the
control grant through its unit manifest, just as Settings receives output
control. This is a built-in catalog, not yet an arbitrary application menu
schema; adding a profile is a shared-library change. The action bits a
client's enabled mask and the compositor's check share come from one
explicit key table in the same file (2026-09-17; they were a hand-kept
range switch that also minted bits for backspace, enter and escape, keys
no menu carries), and the menu-only codes — Minimize, Enclosing Folder,
Refresh, Home — are registered in `shared/keyboard.zig` beside the chords
they travel with rather than declared twice; a test checks every table
entry is carried by some catalog and no dead key has a bit.

Popups own copied labels rather than borrowing a transient mshl view. They
render separators, disabled entries, shortcut hints, and a selection highlight.
Pointer hover highlights entries and switches open menu headings.
Arrow keys navigate and switch menus; Home/End select the first/last enabled
entry; Enter invokes and Escape restores application focus. F10 or Control-F2
enters the menu bar through a compositor-registered, incarnation-checked bar
surface. Outside clicks dismiss the popup without reclaiming focus from the
new target. The bar polls menu state at 100 ms, but repaints only changes and the
once-per-second clock; at large text scales it removes
the date and then the clock when necessary, preserving app commands. Compact separators keep every built-in command visible at 3× text; popup
width and placement are clamped to the output.

The original mark is the canonical vector `lib/ui/branding/moss.svg`, with
usage and provenance in the adjacent README. It is a rounded lowercase m with
a leaf, rendered through the same antialiased path rasterizer as the Phosphor
icons. The system menu retains its text name while presenting the mark alone.
It follows text scale and the current foreground palette, without an external
bitmap or font dependency.

The `comp` drill exercises denied unprivileged calls, disabled/unknown actions,
stale focus and recycled-surface tokens, and bounded command queuing. The
`largetext` drill exercises actual Editor menus at 3× text on 1024×768,
keyboard Open, picker focus restoration, Undo/Redo, outside-click dismissal,
and dirty Close cancellation/discard, with screenshots of the bar and popups.
The admin desktop drill exercises Files Open/Enclosing Folder/Refresh and
Window Minimize, dock restoration, and Close.

**Symbolic icons and window controls (2026-09-12).** The shared catalog in
`lib/ui/icons.zig` uses Phosphor Regular's rounded 16-unit strokes on its
256-unit grid. Twelve unmodified SVGs and their MIT license are vendored in
`lib/ui/phosphor/`, pinned to the upstream commit recorded there; the license
also ships in the boot archive. `lib/ui/iconpath.zig` decodes this bounded
SVG subset at compile time, flattening curves to line segments with 0.125
source-unit tolerance. There is no runtime SVG parser, font dependency, or
icon service. Semantic names (folder, file, home, settings, terminal, grid,
up, refresh, lock, back, network, close) and the corresponding upstream
names both work; unknown names fall back to text.

Buttons and dock items accept `icon: "name"`; `icon_only: true` hides text
while retaining the declared label/title and dock event. Lists share the
catalog. Icons scale proportionally to the UI font snapshot: the default
20px becomes 30px at 1.5× and 60px at 3×. Decorative nodes such as
`{kind: "icon", name: "folder", size: 32}` specify base-size units (12–64),
so 32 becomes 96px at 3×. Measurement and painting use the same size. Dock
pills share available width proportionally when necessary, truncating labels
so every launcher remains on screen. Coverage masks cache the last size per
icon (up to 64px, about 48 KiB per GUI process); larger sizes render
uncached, without a size ceiling. Keep this cache small: windowframe is linked
into shell workers too, and the original 432 KiB cache exhausted the network
drill's aggregate worker quota. Its parent-plus-four-worker budget is now
24 MiB (was 20), accounting for the larger shared executable as well as the
bounded cache; quota and teardown checks remain enabled. Colors remain
theme-dependent at paint time.
Traffic lights independently retain their 18–26px diameter and padded,
non-overlapping hit targets, including in terminals. Host coverage/scaling
checks and QEMU screenshots exercise 1×, 1.5×, and 3× at narrow resolutions.

**Explorer polish (2026-09-12).** Files uses a 960px window, a compact
Locations/Network section, a separate location line, Refresh, and a quiet
item-count/volume footer. The shared frame supplies Close. Empty folders,
missing peers, and listing errors have explicit placeholders. Shared lists
accept proportional `fit` columns, right alignment, optional folder/file
icons, and `active` selection state; unfocused selection is subdued. Name,
Kind and Size therefore fit together at both supported font scales instead
of fixed columns hiding Size beyond the viewport. Local view depth survives
Home and Network switches. List activation requires two clicks on the same
row within 500ms; content changes and keyboard navigation clear that
history. A previous click must not turn a later selection into navigation.
Host tests cover track rounding and click timing; the explorer and network
drills exercise navigation and frame close, with desktop screenshots at
1x and 1.5x checked for layout.

**Capability-scoped views in the explorer (as built, 2026-09-10).** The
filesystem's standout feature — a view is a capability you can narrow and
hand off — is now something you *do* in the explorer. "Open read-only"
derives a narrower, read-only sub-view rooted at the current folder and
makes it the explorer's active view: you are now browsing inside that
capability, the crumb reads `[scoped]`, the footer flips to read-only, and
"Up" cannot climb above the sub-view's root — you cannot escape what you
were handed. "Leave view" revokes it and restores the parent. The mechanism
is a **view stack in mshrun**: `view_chan`/`view_buf` always point at the
active view, and three commands (added to `fscmds` as optional host hooks,
so the one place that lists fs commands still owns them) drive it —
`fs-derive PATH [ro]` mints the sub-view (`fsDeriveBadged`), attaches its
buffer, pushes the parent, and switches to it; `fs-leave` revokes
(`fsRevoke` against the parent, with the derived badge), frees the derived
buffer and cap, and pops; `fs-derived` reports the depth. The read-only
flag is monotone in the service (a read-only view cannot derive a
read-write child), so this is a real capability boundary, not a UI toggle.
The `explorer` drill opens a folder, mints a read-only sub-view of it, and
confirms at close that it is inside a derived view (`depth=1`) whose volume
reports read-only (`ro=yes`) even though the base disk view is read-write —
the narrowing is genuine, not faked. Still local — browsing a remote node's
files (the chosen end goal) is the arc's next, larger stage.

**Remote file listing over the fabric (as built, 2026-09-10).** Browsing
another node's disk needs no new kernel or fabric machinery — it is a named
service over the existing dial/call transport. A per-node **browse service**
(`boot/scripts/browse.msh`, unit `browse`) is given a *read-only* view of its
disk (`{tag: view, ro: true}`) plus `{fabric, unit: fabsvc}`, and publishes
itself under the name `"browse"`; its whole body is `match (fs-rows ($in |
get "path")) { ok $r => $r; _ => [] }` — it answers a call carrying a `path`
with that folder's arena-stable `{id, cells}` rows, the same shape the local
explorer's list already renders. A client on another node (`browse-cli.msh`)
`dial`s the node by number and `call`s the service; the rows come back inline
over the fabric session buffer (a directory page fits well under the 32 KB
bulk limit). The 2-node **`browse`** drill proves the round trip: node 1
reports "node 2 root has 8 entries" — a real remote directory read, gated by
a read-only capability at the source. Two lessons paid for here: (1) any
profile whose units certify a fabric identity **must include `rngd`** —
`getrandom` is fail-closed until the virtio-rng pool is seeded, so a profile
missing it makes `certifySecret` spin its 50×100ms retry and time out at 5s,
and the fabric unit silently never wires; (2) the 24-byte unit script-path
field truncates without complaint (`scripts/browse-client.msh` → `…client.ms`
→ "not in the boot archive"), so unit script names must stay short.

**Remote browse in the explorer GUI (as built, 2026-09-11).** The explorer
became fabric-aware without a second script. Its Places sidebar gained a
**Network** section listing the live peers, and selecting one browses that
node's files in the right pane — the same two-pane UI whether the rows are
local or a node away. Two new commands back it, both in `workcmds` (the
module that already holds the fabric channel): **`net-rows`** asks
`FabReq.members` for the membership and returns one `{id, cells}` row per
live peer other than this node (id = the node number, cells = its label and
free space); **`browse-rows NODE PATH`** dials that node's `browse` service
and calls it with the path, returning the folder's rows. Both build their
rows in the interpreter arena — the same contract `fs-rows` keeps — so the
view can hold them across the per-render reclaim; a `map`-built list could
not. The members buffer is attached to `fabsvc` once and reused (the view
calls `net-rows` every render, and `fabsvc` does not unmap a prior
`attach_buf`, so re-attaching each frame would leak a mapping there — the
explorer is the sole members client, since `dnsd` uses the race-free
`member_state` query instead), and the dialed browse service is cached by
node, so switching nodes dials once and re-listing on navigation costs a
single call. The `netbrowse` drill is the end-to-end proof: two nodes, node
1 (`browsehost`) serving its files and node 2 (`netbrowse`) running the
explorer with a fabric cap and the graphical devices; the runner clicks the
one peer in the Network sidebar and reads back "node=1 rows=8" — node 2's
GUI listed node 1's disk over a certified fabric link. One design change
fell out of it: `workcmds` is now **always wired** (each command already
self-guards on the capability it needs, so `spawn` without a spawner or
`browse-rows` without a fabric fails with a clear message, not an "unknown
command"), which lets the *same* explorer script run local-only — where
`net-rows` simply returns no peers — or networked, rather than forking into
two scripts.

## The web

The browser arc (ROADMAP, "A web browser") begins here; each stage adds
its "as built" below.

**Stage 0, fixtures and the wire (as built, 2026-09-18).** Every web
drill fetches from moss itself: two `mshrun` units under profile `web`,
`webfix` (`http-serve` on loopback 8080) and `webfix-tls` (`tls-listen`
on 8443, presenting `lib/tls/moss-web-server.pem`, a certificate for
`www.moss.test` signed by the same test root the system trusts through
`assets/tls/roots.pem`; dnsd's zone already resolves `www` to `::1`).
Each holds a read-only view of `boot/web/` and nothing else of the
filesystem, and answers from an explicit page table — a request names a
page or gets a 404, so the view cannot be walked. The drill script
(`web-script`, essential and oneshot) fetches a page plain, a page over
TLS, and a missing page, retrying the first fetch while the servers
come up; its exit ends the boot. The conformance corpora live under
`tools/testdata/web/` with a README of pins and licences; nothing reads
them yet. `shared/web.zig` waits for its first consumer.

Three things the first row found, none of them about the web. The
filesystem service's archive index was **forty entries** (`max_boot`)
against an archive of 238: init reads the archive with `marcFind` and
the kernel embeds it whole, so units, scripts and images were never
affected — only a *view* under `boot/` saw the truncation, and the
first unit to ask for one (`fs: boot/web`) was refused with a derive
failure; `ls boot/conf/units` had been listing a sixth of them all
along. It is 256 now, and `parseBoot` logs when the archive outgrows
it. Second, `fetch https://` called from inside a script function
faulted 4 KB below the stack base in ECDSA's DER parse: the TLS
handshake needs more than 120 KB of stack on its own, and the
interpreter's frames for a `def` and a `match` beneath it were the
rest of 256 KB. The first fix, 512 KB for every domain, failed eight
drills at once: every budget sized to the old stack — the shell's
workers, the fabric's remote stage, the guest kernel's fabsvc — refused
its spawn. So the stack is the image's to declare: the header's unused
`version` word is `stack_pages` now (0 = the default 64), msh and mshrun
ask for 128 through `usys.imageHeaderStack`, and nothing else moved
except the budgets that host mshrun — its image alone spans 3.6 MB, so
a worker, a remote stage and the default unit budget are 8 MB, not 4,
and the shells that hold five workers at once (the system shell, a
session's, the windowed terminal's, the net drill's script) are 32 MB
(40 MB since the page host joined `mshrun`, stage 5 of the web),
not 24 — the second gate found each of them 2 MB short. The fault dump
says "N bytes below the stack base: a stack overflow"
when that is what it sees, and the spawn-refusal dump prints the
child's own request first, since every parent in that chain was far
from its limit. Third, a `file:` or `secret:` give travels
through the unit's shared buffer, so a unit that takes a certificate
must also take `{ tag: buf, shm: 1 }`; the TLS fixture failed to wire
until it did. *Lesson:* the first row of a new arc is worth running
before any of the arc's code exists — it is the cheapest way to find
the limits the arc will lean on.

**Stage 1, URL, encoding, and fetch (as built, 2026-09-18).** Two
libraries and a grown-up client. `lib/web/url.zig` is the URL
Standard's basic parser written as the spec reads: one loop over the
input bytes with the spec's pointer (a state steps it back to reprocess
in a new state, EOF included, forward one, or to -1 to start over; after
a run, EOF ends the loop and anything else advances) and a `switch` on
the twenty states, the percent-encode sets as one predicate, hosts by
the host parser (opaque hosts for non-special schemes; domains
percent-decoded, lowercased where ASCII, punycoded per label under
`xn--`, then the ends-in-a-number check and the IPv4 parser with its
hex and octal parts; IPv6 with the compress index and the embedded
IPv4 tail, serialized with the longest zero run collapsed), and a `Url`
that owns nothing but slices of the caller's allocator. The corpus test
reads `urltestdata.json` with `std.json`, compares `href` and every
getter, and prints the count: **875 of 893**. The eighteen that
disagree all want UTS46 — case folding and normalization of non-Latin
letters, which needs the mapping table — and the test asserts the
floor so a change cannot lose one silently; `verbose` lists them.
`lib/web/encoding.zig` is the Encoding Standard's front door: labels
to the three encodings this file decodes (UTF-8, windows-1252 as the
web's latin1 and the fallback, UTF-16 both ways; the others answer
null), the BOM, the charset of a Content-Type, the HTML prescan over
the first 1024 bytes (`<meta charset>`, `http-equiv=content-type`
with its `content`, comments and tags skipped, a UTF-16 label there
meaning UTF-8 as the standard says), and `detect` in the standard's
order.

`fetch` was a one-shot: one request, the whole body in memory under
256 KB, no redirects, no compression. Now a `FetchOpts` record is
parsed once and a loop drives it: the URL parsed by the new library
(an IPv6 literal handed to the network without its brackets), the
request formatted with `Accept-Encoding: gzip, deflate` when the body
will be decoded in memory, one exchange on a kept connection with the
one retry on a fresh one, then the redirect rule — 301/302/303/307/308
with a Location resolved against the current URL, a 303 or a
redirected POST retried as a GET without its body, a change of origin
dropping `Authorization` and `Cookie`, ten hops by default — and the
answer with `url` and `redirects`. Two exchanges exist. The in-memory
one is the old path with the caller's `max` and a `head_only` flag
(`parseResponseLimit`), then `decodeBody`: gzip through `std.compress.
flate` with a static window (a host command's frame stays small), deflate
tried as zlib then raw, the output drained under `max + 1` so a bomb is
refused, and the coding headers dropped from what the script sees. The
streaming one (`to: PATH`) parses only the head (`http.parseHead`),
opens a `FileSink` through the host's filesystem context (`httpcmds.fs`,
set by mshrun and msh), and writes every received piece straight from
the network buffer into the view's buffer — a Content-Length counted
down, a to-the-close body until the close, or a chunked body through a
`Dechunker` that decodes sizes, data, the CRLF after each chunk and the
trailers as they arrive; a redirect's body is drained with no file
made; the connection is kept only when the framing said where the
message ended. The server side learned the same two things: a handler's
`body: { file: PATH, repeat: N }` is sent as a head with the file's
length (times N) and a Content-Type from the name, then the file read
from the view in `fs_max_io` pieces and sent as they come, never whole
— `repeat` being the fixture server's way to a 3 MB body from a 400
byte file — and a HEAD request gets the head of whatever the handler
answered, its Content-Length intact.

What the drill found. A command's declared answer is a structural
shape with no optional fields, so the streamed answer carries `body:
nothing` (the shape grew a `string | bytes | nothing` alternative) and
`url` and `redirects` joined the shape rather than riding as extras.
`get` on a record errors on a missing field — the drill asks `keys |
any` to check a header is gone. A run argument is 24 bytes, so the
wget is a module, not a program: `let web = (use web)`, then `$web.save
URL PATH`. And `lib/brotli` wants its output size up front (WOFF2 knows
it, HTTP does not), so `br` is not asked for until the decoder grows a
growable output. The 3.3 MB stream runs in about a second and a half
each way, plain and over TLS, in a unit whose 16 MB is mostly mshrun's
own image.

**Stage 2, HTML for the shell (as built, 2026-09-18).** The parser is
three files with the standard's own seams. `tokenizer.zig` is §13.2.5
as a `switch` over eighty states with the spec's phrasing kept —
consume, reconsume, emit — and two departures: characters are emitted
as runs (the tree builder cuts a run into whitespace, NUL and text
where a mode cares, so the per-character dispatch the spec describes
costs one comparison per byte), and the character reference states run
to completion in one step, the named table (`entities.zig`, generated
from the standard's `entities.json` by `tools/mkentities.py`, sorted for
binary search) probed longest-first with the legacy no-semicolon forms
and the attribute-value exception. Two tokens can be pending at once
(a run of characters flushed ahead of a tag, and the EOF behind a
comment the end of input finished), which a one-slot queue lost — the
corpus's `FOO<!-- BAR --!>` family found it. `html.zig` is §13.2.6: a
`Parser` with the stack of open elements and the list of active
formatting elements as index lists, the insertion modes as functions
that call one another the way the spec's "reprocess" does, the
insertion place as a `{ parent, before }` the foster-parenting rule
computes, the adoption agency written from the spec's numbered steps,
and foreign content with the SVG case table and the foreign attribute
split (`xlink:href` becomes a prefix and a local name on a foreign
element, and stays one attribute on an HTML one). `dom.zig` is the
tree: one node list, links as indices, attributes and text as
growable lists beside a node — no pointers, so an insertion cannot
dangle anything, except a Zig pointer into the node list held across a
node creation, which the template element's contents fragment found on
the first run.

The corpus test parses every `.dat` block (document or fragment in its
context, scripting as the block says) and serializes the tree in the
corpus's notation; **1791 of 1791** agree, and **7028 of 7028**
tokenizer runs. The first run agreed on 1728, and the sixty-three that
did not all came from one fact: the standard removed the "in select"
insertion mode in 2025 (customizable select), so `<select>` parses as
an ordinary element with `option` and `optgroup` rules of its own,
`select` joined the default scope list, and a `selectedcontent`
element shows a clone of its select's chosen option — the html5lib
corpus of June 2026 says so, and the parser now does too. The rest
were the comment queue above, the first newline after `<pre>` and
`<textarea>` (noted, never dropped), `</p>` and `</br>` breaking out of
foreign content, and the fragment case wrongly seeding the tokenizer's
last start tag (so `</script>` inside a script fragment ended it, which
the standard says it must not).

`selectors.zig` parses a selector list into compounds and combinators
and matches right to left, the way engines do; `:has()` takes a
relative selector anchored at the candidate. `text.zig` walks text
nodes with the block elements breaking lines, `pre` verbatim, the
silent elements skipped. `user/webcmds.zig` puts the three in both
shells; a parsed tree crosses the language as records and lists and
comes back the same way (`fromData` rebuilds a DOM from a tree), so a
selector runs as well over what `html-parse` returned as over the
markup. The commands run in the caller's process by the arc's rule —
parsers may, executors may not.

The stage's own lesson was the program stage: mshrun grew past 1.5 MB
with the parser and the entity table, `stage.load` refused it, and
init said "image missing from the boot archive" — the loader's one
answer for five refusals. It records why now, and init logs it.

The parallel gate found one more, in the network stack. The drill
refuses the 3 MB body when fetched whole (the head's Content-Length is
past the cap) and closes the connection; the client's socket lingers
two seconds acknowledging and dropping what still arrives, then is
freed — and from then on the server's segments matched no socket and
were dropped in silence. The fixture server is one thread in a loop:
it kept retransmitting with backoff, and the next request waited
behind it until the client's ten seconds ran out. Alone, the server
finished inside the two seconds; three drills at a time, it did not.
The stack now does what TCP says: a segment for a connection it does
not have is answered with a reset (RFC 793 §3.4, a reset never
answered with one), the server's socket dies on receiving it, its
next send fails, and the handler loop moves on. *Lesson:* a stack that
drops what it does not understand makes every peer's stall look like
the network's; the reset is how a peer learns it is talking to nobody.

**Stage 3, CSS (as built, 2026-09-18).** Four libraries. `css.zig` is
Syntax Level 3 as written: the tokenizer over bytes with the spec's
"would start an identifier/number" lookaheads, names and strings
returned as slices of the source unless an escape forces a copy, and
the parser's entry points over a token list — a stylesheet, a list of
rules, one rule, one declaration, the 2021 declaration list, the
nesting-era block contents that tries a declaration and falls back to a
qualified rule (a top-level `{}` beside other values makes it a rule),
one component value and a list. The corpus runner serializes both
sides into the corpus's JSON notation and compares text: 135 of 149;
the fourteen left want the `~=`-family match tokens (delims for a
decade) and the whitespace and semicolons an older "parse a
declaration" kept. `color.zig` holds sRGB channels as computed rather
than rounded, because Level 4 serializes what was computed (`hsl()`
gives `rgb(31.875, …)`), and matches 1782 of 1822 colour cases; the
forty left are grey `hwb()` values whose sixth decimal the corpus
rounds up where IEEE rounds down, which no formula I tried reproduces.
`media.zig` evaluates a query list against an `Env` the session fills
(the viewport and the appearance axes: `prefers-color-scheme: dark` is
the theme, `prefers-contrast: more` the contrast). `style.zig` is the
cascade: `parseSheet` turns a sheet into rules — one per complex
selector, carrying its specificity, sharing the block's longhand
declarations with shorthands expanded as they are read — with `@media`
blocks flattened or dropped for the env and `@supports` decided by
whether the property parses here; `compute` walks the document,
gathers every matching rule's declarations with (origin, importance,
specificity, order), takes the winner per property, and derives the
computed value against the parent's: font-size first, since every
`em` below hangs on it. An invalid value is dropped when the sheet is
parsed, not when the winner is applied — the first version applied
the winner and fell back to the initial value when it failed to
parse, so `display: bogus` beat the user-agent's `display: block`, and
the test caught it.

The shell got two commands: `html-style SELECTOR` (computed values as
records, for a desktop viewport in the light theme — the page domain
will use the session's) and `css-parse`. The first run of the drill's
`html-style` ended in "out of memory": the cascade of a four-element
page cost 986 KB of a 1 MB line heap. Measured by phase, the
user-agent sheet's 1002 tokens (56 KB of data) cost 237 KB — every
identifier grew an `ArrayList` from nothing one byte at a time, the
token list doubled its way up, and an arena frees nothing — and every
rule's block was re-tokenized from its text. Source slices for names
and strings, one pre-sized token list, blocks parsed from their
values by flattening them back into tokens, and the user-agent sheet
parsed once per process into its own heap brought the sheet to 69 KB
of tokens and the whole cascade well inside the line. *Lesson:* an
arena makes growth free to write and dear to run; measure with a
fixed buffer, where every doubling shows.

**Stage 4, layout and paint (as built, 2026-09-18).** `layout.zig` is
CSS 2.1's visual formatting model in 1700 lines, host-tested to the
pixel. The box tree first: one box per element that generates one
(`display: none` and `contents` generate none, replaced elements are
atomic inlines, a text node is a text box carrying its parent's style),
anonymous blocks wrapped around each run of inline-level children where
a block container mixes both, and — the case a simplification is
tempting — a block inside an inline splitting the inline into pieces
around it, the pieces sharing node and style and the block hoisted to
the enclosing block container (§9.2.1.1). Blocks then lay out top down:
widths solved from the containing block with `auto` margins centring,
top and bottom margins collapsed between siblings and through parents
that hold nothing (a `Margin` keeps its largest positive and most
negative part, as the spec adds them), floats placed by the nine rules
(a later left float sits right of every earlier one it overlaps
vertically or below it — the rule that puts Acid1's "pluot?" under
"the way" and not in the gap beside it) and recorded per block
formatting context so lines shorten around them and `clear` finds
their bottoms, shrink-to-fit widths from min-content and max-content
measures, and absolutely positioned boxes laid out last against their
containing blocks. Inline content is collected into items (text runs
with white-space already processed, spaces, inline-box open and close
edges with their padding and borders, atomic inlines, markers) and
filled greedily into line boxes at spaces, each line's height from the
tallest aligned box with `vertical-align` shifting baselines,
`text-align` spending the slack (`justify` across the line's spaces),
and an outside list marker placed left of the first line. Text is
measured through a `Fonts` vtable with three calls — advance, metrics,
draw — that the page domain will fill with its typefaces and that
`FixedFonts` fills on the host with a cell half the font size wide and
a solid block a pixel inside it, so a reftest that differs differs in
layout, never in a glyph. `paint.zig` walks the tree in the spec's
order (a block's background and border, its in-flow children, its
floats, its lines' inline backgrounds, then text and atomics) with
`overflow` clipping a box's children to its padding box, the root's or
body's background propagated to the canvas, and positioned boxes
painted around the flow by `z-index`; the scroll offset is subtracted
at paint, so scrolling is a repaint.

The tests are reftests, the WPT model: `tools/testdata/web/reftests`
holds pairs, `NAME.html` and `NAME-ref.html`, that must paint the same
pixels, the reference reaching the picture by simpler means (fixed
sizes, absolute positions, no floats). Seventeen agree and all must.
The last is Acid1: W3C's CSS1 box-model page byte for byte, against a
reference in which every box is placed by hand at the coordinates CSS
1 gives it, worked out from the page's em values on paper, not from
the engine. It agreed to the pixel on the fourth try; the three tries
before it were bugs, each of a kind that no smaller fixture had asked
about. `em` border widths were resolved against the initial 16px font
instead of the element's — the body's `.5em` border came out 8px, and
with 16px more of border the right-floated `dd` no longer fitted beside
the `dt` and dropped a row. Anonymous blocks took their parent's whole
computed style, `padding` and `position` included, so the inline run
inside the absolutely positioned `#bar` of the reference was itself
"absolute" and never laid out, and in the test page it was indented by
its parent's padding; an anonymous box now has initial values with only
the inherited properties copied. And the block-inside-inline case (a
`form { display: inline }` around two paragraphs) had been an
inline-block "because a reader notices it least", which put "bang" and
"whimper" on one line; splitting the inline is a hundred lines and the
reader notices nothing. Two more came from the smaller pairs: a text box
carries its parent's style, so the text of a `position: absolute` span
tested as out-of-flow and vanished (whether a box is a float or
positioned is now decided by its kind as well), and a float between two
blocks was gathered into an anonymous block that held nothing in flow,
"collapsed through", and was positioned as empty without ever placing
it. *Lessons:* (1) a reference derived by hand from the spec is the
only reftest that can find a bug the engine and its author share; the
sixteen pairs written beside the engine all passed once the harness
did. (2) Any box that borrows another box's style — text, anonymous —
must be exempted from every property that is not inherited, and the
exemption belongs in one predicate, not at each use.

**Stage 5, the page domain and the broker (as built, 2026-09-18).**
The seam first, because the kernel's IPC decided its shape. A channel
has a serving end and a calling end; a call blocks until the server
replies, and a server can hold several calls open and answer each by
its token. A page must both take commands and ask for bytes, and it
may hold one capability. If it *served* commands, its fetches would
need a second channel to a broker that is not the program blocked in
the command — so the page holds the calling end, and only calls: for
its buffers (a data buffer for URLs, chunks and dumps, the viewport
pixels, a pack of font files), for the `next` command, which the host
parks by token until it has one, for `open` and `read` on a URL, and
with each event. The host only serves. A page that dies is heard as
its badge's `client_dead` on the very next receive; a host that wants
several pages mints a badge each. `webpage.zig` is the domain: a
static 20 MB arena that every navigation resets and that is the
page's whole memory budget (a program's memory here is its image's
static size, charged at spawn — there is no growing heap for the
kernel to refuse later), `lib/font` parsing the packed faces and
rasterizing into a bounded glyph cache, the parser, cascade, layout
and painter of the last three stages over the granted pixels, a hit
test that walks the DOM up to a link, hover reported when the link
under the pointer changes, a click on the same element the press
landed on navigating, scrolling as a repaint at the new offset. Out of
memory is logged and exits; the host sees the death. `webhost.zig` is
the host and the broker in one module: `spawn` mints a badge, spawns
with it and creates the buffers; `step` receives one message, does
what it can itself — attaches, opens, reads, parks a `next` — and
reports an event or a death to the program; `send` queues a command
and answers a parked page at once. The broker is plain by design:
one connection per open, redirects followed on the host's side so a
page never sees a hop, `http` and `https` only, no content coding
requested (inflating belongs in the page's domain, a later stage), a
24 MB cap, a 10 s stall limit, chunked and length framing decoded as
the bytes arrive into the page's buffer — and a read fills its 256 KB
chunk before answering, which turned ten thousand round trips for a
large document into a hundred. `webpagecli` and `mshrun`'s
`web-render` are its two callers.

The drill found three things in a day, none of them in the web. The
kernel's `spawn` granted a calling end with badge 0: the manifest has
carried a badge field since init learned to spawn services, init's
path set it, the syscall path never did — every child spawned by a
user program answered under no identity. A host that created its
channel and dropped the unbadged calling end at once found the side
closed for good, the first page's call reported as a dead client
before it was served: a side whose last capability goes is closed, so
a host keeps one calling end of its own until teardown. And a host
with a page parked on `next` that replied to an attach without a
token answered the parked call instead: with deferred replies in use,
every reply names its caller. A fourth was the fixture's: `web-render`
took three seconds in the `web` drill because the script's earlier
`fetch` had left a kept-alive connection the single-threaded fixture
server was waiting on for its idle window, so the broker's new
connection queued behind it. *Lessons:* (1) when a protocol has one
side that serves, read the kernel's IPC rules before drawing the
arrows — the page-as-caller shape fell out of them, and it is also
the one where a page holds the least. (2) A hang with `pending=1` and
the server in `recv` in the dump says the reply went to the wrong
caller or to nobody; the dump had the answer before any theory did.
(3) A static buffer in a program every shell spawns five of is paid
five times: the host's 220 KB in `mshrun` tipped the shells' 32 MB by
38 KB, found by logging every spawn's usage on both trees, not by
arithmetic — the shells are 40 MB now.

**Stage 6, the window (as built, 2026-09-18).** The browser is an
ordinary mshl window and the page domain is an ordinary leaf, and the
whole stage is making those two sentences true. The GUI runtime's loop
blocks in one place, a `call` to the compositor for the next input,
and the kernel cannot interrupt a blocked call — only a `recv`. So the
pages are served from a second thread that does nothing but
`webhost.step` and move what it hears into module state (title, URL,
load state, hover text, a death) behind the host's lock; the GUI loop,
which ticks every 40 ms while a page lives, blits any fresh commit on
its render and hands each queued event to `update` through the same
`fired` path a button uses, so the app never knows a thread exists.
The leaf itself follows the scroll slot: a table keyed by leaf id,
allocated on first sight, marked seen per render, reaped before the
paint of any tree that no longer names it — `host.destroy` in the
reap — and reaped wholesale when the `gui` call returns. Its rect is
the page's viewport: `sync` compares the rect to what the page has and
sends `resize` (the seam's one new command: the page unmaps its
pixels, asks `attach_pixels` again for the buffer the host made at the
new size, and lays out afresh from the arena mark after its parse); a
`visible: false` leaf measures nothing and resizes its page to 0 × 0,
so a hidden tab keeps its document and holds no pixels. Painting is a
row copy from the page's buffer into the surface under a clip narrowed
to the leaf — the invariant that a page paints inside its rect and
nowhere else is a clip rectangle, and the drill screendumps a page
that paints a fake address bar to prove it. Input is the reverse map:
a press, release or tracked move inside the rect becomes a `pointer`
command in page coordinates, the wheel a `scroll`, printable keys and
arrows a `key` while the page has focus; Tab and the window's keys stay
the window's.

Around it, three things the desktop lacked. A session app could reach
neither trust roots nor fonts: a session's `{ tag: view }` is its home,
and the session manager forwarded no view of the assets tier — so the
`assets` cap tag exists now, the manager gives it to every GUI session,
`mshrun` takes it before it wires TLS and the page host, and both read
from it (`tls/roots.pem`, `fonts/…`). The language would not add a list
and a table, and `map` over the tab records yields a table, so a view
could not put its literal chrome beside its mapped page leaves; `+`
joins them as rows now. And the budgets: a page domain is 28 MB, a
session record's grant was 96 MB and the manager hosting it 112, so a
session is 160 MB and its host 192. The app is a hundred lines of pure
functions: tabs, an active id, a `gen` per tab that renumbers the
address field when the page reports its final URL (a field keeps its
own text by id), a `nav` nonce for reload, a verdict line — `https`
means the broker verified the certificate against the roots, since
there is no unverified TLS here.

The drill found four things after the first render: the page host was
wired in `mshrun` before the assets view was taken, so the pages got
the home view with an `assets/` prefix, found no fonts and laid out in
fixed cells — every glyph a block, plain in the screendump; the glyph
baseline sign (`lib/font` gives a bitmap's top *from* the baseline,
negative above it, and the toolkit adds it; the page subtracted it, and
every letter with an ascender sat a line high); a hidden leaf that
measures nothing still costs its column a gap, so the second tab grew
the window by six pixels into a scrollbar (the pages share a gap-less
column now); and `children:` takes a list, not the table `map` makes —
`([] + $pages)` — which the runtime should learn to accept.
*Lessons:* (1) look at the picture: three of the four were visible in
one screendump that the pixel assertions had already passed. (2) When a
loop blocks in a call, the only way to serve a second channel is a
second thread; put the thread behind one lock and one queue and let
the loop keep its shape.

**Stage 7, using it (as built, 2026-09-18).** Forms are where the
page domain first had to hold state of its own: the value a user
types, a box ticked, a radio chosen, and a focused element for the
keyboard. All of it lives in the DOM — a typed value is the input's
`value` attribute, a tick is `checked`, a pick is `selected` — so the
painter, which draws every control itself (a page has no toolkit),
reads what it paints from the tree, and submitting a form is a walk of
the tree: every successful control form-urlencoded, sent as a query
for GET or a body for POST through the broker, which learned to send
a body and to follow a redirected POST as a GET. That decision found
the stage's first bug: the DOM keeps the slices it is given, and the
page's single arena reset to a mark after the parse on every relayout,
so a typed value pointed at a stack buffer and the attribute list
grown after the parse was freed under it. The page has two arenas now
— the document's, which holds the bytes, the tree, the sheets and
every later edit until the next navigation, and the layout's, reset
whole on every relayout — and nothing borrowed crosses between them.
The keyboard is a focus ring the page keeps (Tab and Shift-Tab over
links and controls in document order, Enter and Space to activate,
Escape handed to the chrome by the runtime), and the page reports the
focused element's kind and rect, which is what the drill uses to fill
a form it cannot see. Find is a scan of the laid-out fragments, a
highlight per match, the shown one scrolled into view; a selection is
a drag over fragments, its text reported and taken by the window's
Copy to the session clipboard. Zoom is the root font size, seeded
from the user's scale; the appearance reaches the page's media
queries. A download is the page declining: a resource whose type it
will not show is left unread and reported, the app fetches it over
its own network view, and `save-as` opens the picker's Save dialog —
the same text-document broker the editor saves through, so a download
is the user's grant and, for now, UTF-8 text. History is two lists per
tab and a file; bookmarks are data in the home.

The drill drove the form from the keyboard, and the second bug was in
the host between the two: typing outran a page that relays out per
keystroke, the host's four-deep command queue filled, and the Tab at
the end of the word was dropped without a word — sixty-four deep now,
and a drop is logged. The third was the app's: it took the page's
final URL into its state, the leaf's `url` changed, and the runtime
loaded it again; the runtime now asks nothing of a page whose reported
URL is what the leaf says. The fourth was the drill's, twice: page
events reach `update` one per tick, so a click right after a page's
news raced the app's state (the drill waits for the app's own sign,
the renumbered address field), and a click during the re-render an
event caused lost its focus (the drill waits for the render).
*Lessons:* (1) a document that can be edited needs its own arena,
separate from anything that is rebuilt from it. (2) A queue that
drops must say so; the silence cost an hour. (3) In a drill, wait for
the effect in the app, not the cause in the page.

**Stage 8, images and web fonts (as built, 2026-09-18).** The
decoders are one library, `lib/image.zig`, and its corpus is generated
rather than vendored: `tools/mkimages.sh` asks ImageMagick for
twenty-nine files — PNG in every colour type and depth, palettes,
transparency, Adam7; GIF plain, interlaced and transparent; JPEG
baseline and progressive with restart markers and every subsampling —
and their raw RGBA references, and the host test decodes each against
its reference (JPEG within a tolerance, since no two decoders round
alike). PNG rides std's flate; GIF is an LZW reader; JPEG is the whole
of Annex F and G that a page meets — Huffman and progressive scans
with successive approximation, restart intervals, chroma upsampled
linearly so a gradient does not step. The layout learned two things
it had no word for: an `Images` provider, asked per `img` node for a
`Bitmap` or its declared size, and each `Font`'s computed family
list, so the page's font provider can pick by name. The page domain
does the rest without a new capability: `@font-face` rules come out
of the cascade as `Sheet.font_faces`, each is fetched through the
broker at load, inflated from WOFF or WOFF2 to SFNT (the header says
the size) and parsed by `lib/font` into a face chosen before the
packed generics; pictures are fetched for the `img`s laid out within
a screen of the viewport, on load and on scroll, decoded into a
bounded store (64 pictures, 6 MB decoded, 2 MB a file) and relaid out
only when a decoded size differs from the declared one.

The stage's bugs were mostly not in the stage. The cascade rejected a
font-family list that opened with a quoted name — `"Plex Serif",
serif` — as a whole, so the paragraph the drill was meant to see in a
web font was sans, which only the screendump showed: the drill now
waits for the page's own word that a glyph of the web face was drawn.
The download turn then died of memory in the GUI runtime: the render
scratch was an arena over the box pool it shares with the state
snapshots, and after a page's worth of events the pool refused a
22 KB run with three quarters of its chunks free — fragmentation,
which the pool now reports as the run it wanted against the run it
had. The scratch is a static buffer of its own now, contiguous, freed
whole each turn. That change moved a symbol, and the browser began
dying of "unreachable" in the fixed-buffer allocator's resize, whose
bounds check saw garbage: the page-serving thread's stack was 64 KB
in a program whose TLS fetches run on that thread, and the kernel's
own note (`user_stack_pages`) says a handshake alone wants more than
120 KB. It had been overflowing into whatever the linker placed
below it — a flate window before, the scratch's allocator after — and
the measured high-water mark was 233 KB. The stack is 512 KB, painted
so `reapAll` logs how deep it went, and the serving loop checks a
canary after every step and exits rather than run on corrupt statics.
`mshrun`'s panic line carries the fault address and a walk of the
frame chain now; `nm -n` and `objdump -d -l` on the build's
`mshrun.elf` turned the first "unreachable" into a file and line.
The last bill came from the gate: a 512 KB stack and a 512 KB scratch
are static, charged to every `mshrun` on the system, and the shells
that host workers are budgeted to the edge, so two drills refused a
worker. The web host paid: its sixty-four-deep command queue carried
a 2 KB URL buffer per entry per page, 720 KB a host and two hosts an
image; a queued `load` or `find` keeps its text in one slot per page
now (a newer one supersedes the queued one, which was the semantics
anyway), and the image is a megabyte smaller than before the stage.
*Lessons:* (1) a thread that fetches over TLS needs the same stack as
a main thread that does — size every thread stack by its deepest
caller, paint it, and log the high-water mark. (2) A symptom that
moves when unrelated code changes is memory corruption from a
neighbour; look at the symbol table's neighbours before the code. (3)
A pixel assertion that passes is not the picture: the font bug was in
plain sight in the screendump. (4) A static array in `mshrun` is paid
for by every mshrun and every budget that hosts one; read the BSS
after adding one, and look for what can shrink first.

**First real sites (as built, 2026-09-18).** Eight stages of drills
had never opened a page outside the fixtures, and the first attempt
from the desktop was "Cannot open" for every site. The kernel log of
that run said `connect` and nothing more, so the first change was the
broker saying why (`webhost: page N: URL: timeout`), and the second
was reproducing the desktop without a window: `tools/guidrive.py`
boots the run-gui command line headless and drives it over QMP the
way the runner does. A packet capture on the leased NIC then showed
DHCP and nothing else — no DNS query ever left through it. In cluster
addressing the fabric NIC is broadcast-delivery (no ARP on the hub),
and the on-link check had claimed every destination for such an
interface, so the route for 10.0.2.3 was the hub. On-link is the
prefix check for every interface now, and the guishell drill's
`netroute` unit connects through the leased NIC to an echo server QEMU
serves there. The next site died of a `threadlocal` scratch buffer in
the encoding prescan: a user program has no thread-local storage, and
the first page whose head the prescan read dereferenced a null TLS
base. Then google resolved to eight AAAA records the resolver kept and
eight A records it dropped at its cap, on a lease with no v6 route;
the resolver orders the family it can route first and alternates.
Then Wikipedia read a box id out of freed memory: a line's fragments
were sliced once while the spans appended for its inline boxes grew
the same list. And then Wikipedia ran out of a 28 MB page twice —
pictures decoded into the document arena, and 3900 nodes asking 10 MB
of an 8 MB layout arena that cannot take back what a doubling list
leaves — so pictures have a store and a per-picture scratch, the
layout lists are pre-sized from the node count, a page is 44 MB, and
the budgets above it moved with it. The trust roots were the last
wall: the system trusted the drills' test CA alone, and the seed is
that CA followed by the Mozilla bundle now. And the window's own
memory moved: `mshrun`'s pool of retained values held the browser's
spec, state and two turn snapshots at 1668 of 2048 chunks before its
first action and filled on the second tab (a pool occupancy line,
`gui: pool N chunks busy after ACTION`, found that in one run) — the
pool is 4096 chunks. That half megabyte tipped the shell drill,
whose `ps` at the failing step (a temporary drill line, the fastest
instrument there is) showed the shell 1.5 MB from its budget with two
idle workers alive: the kernel charges a child's image at spawn, not
its limit, so what binds is the parent's room against the image. The
shells host 48 MB now and a `run` child 24, and a spawn refused right
after a child's exit is retried for a second, as the web host already
did, because a reaped child's charge comes back late. example.com, google and
Wikipedia open; Wikipedia paints as its inline styles alone, because
`<link rel=stylesheet>` is not fetched yet. *Lessons:* (1) a fixture
drill proves the seam, not the world; the first real site is a test
the arc must run before it calls a stage done. (2) A failure that only
says its code costs a capture and a reproduction; log the reason at
the site that knows it. (3) Nothing a user program links may be
`threadlocal`. (4) A fixed buffer needs pre-sized lists, or a bigger
arena than the bytes it will keep.

**First real sites, made quick (as built, 2026-09-18).** "Incredibly
slow" is not a bug report until it is a number, so the first change
was timing: the broker logs each open's resolve+connect, handshake and
head and each body's size and time, the page logs every phase of a
load, and the resolver logs every lookup. The numbers said the network
stack, not the engine: the engine parsed, styled, laid out and painted
example.com in under 100 ms and Wikipedia's 3900 nodes in 200. A first
page cost 2.8 s, of which 1.9 s was one name lookup — the cluster
stack lists the node's own name server first, the desktop profile does
not run it, and every lookup waited out two tries there before asking
slirp's resolver. A silent resolver is left alone for thirty seconds
now, and the wait between tries is 250 ms; loopback was going to get
one try, until the dot drill's forwarder there, which answers over TLS
in 330 ms, said no. The first packet to a freshly leased resolver or
gateway was dropped while ARP ran, because the lease binds after the
boot-time neighbour warm-up; a lease warms its own. And Wikipedia's
body stalled five seconds in two loads of three: our TCP advertised a
window of 384 bytes when the page read slower than the site sent, and
never told the sender the room was back, so the sender waited for its
persist timer — a read that reopens a window under one segment sends
the update at once. The rest was first-use parsing moved off the first
page: the user-agent sheet at the page's start, the trust roots when
the host comes up. *Lessons:* (1) measure before touching; the engine
was innocent. (2) A protocol's receiver has obligations too — a window
update is not optional. (3) A rule true of loopback is not true of
what listens there.

**Stage 9, external stylesheets (as built, 2026-09-18).** A `Loader`
is the cascade's one new seam: given an `href` and the URL it is
relative to, the sheet's text and its resolved URL, or nothing. With
one, `collectDocumentSheetsLoading` walks `<link>`s beside `<style>`s
in document order, checks `rel` as a token list (`stylesheet` present,
`alternate` absent), `disabled` and `media`, and places each fetched
sheet's `@import`s before it, three deep, every sheet and the font
faces it declares carrying their own base URL. The page's loader goes
through the broker with a cache per page, so the recollection a theme
change causes pays no network. The first real bundle said the parser
was the problem: Wikipedia's 198 KB of CSS needed 13 MB, because the
spec's shape — consume blocks as component values, then re-flatten
each body to tokens to parse its declarations — held the token stream
three times over, and the arena could take none of it back. The parser
has a direct mode now: `parseStylesheetDirect` parses a rule body in
place from the token stream, a `@media` or `@supports` body as rules,
any other as items, and only declaration values are ever materialised;
its lists grow on shared stacks and are copied out exact. That halved
the bundle to 5 MB, still not something a page should keep, so the
page parses each sheet through the layout arena, empty at that point
and reset before layout anyway, and keeps a deep copy — `cloneSheet`,
447 KB for the bundle — in the document arena, one sheet at a time
through a `Keep` hook that copies before the scratch is reset (a
parent is kept before its imports parse). On the way, `list-style`'s
shorthand expansion was found handing the cascade a slice of a stack
array; the fixtures had never used the shorthand, Wikipedia's bundle
does. *Lessons:* (1) a parse's intermediates and its result belong in
different arenas; measure the ratio before choosing where. (2) A
`&.{v}` handed to something that keeps it is a bug the type system
will not catch; keep values through the arena. (3) The first real
input for a library is worth more than its conformance corpus for
finding what the corpus never exercised.

**Stage 9, flexbox (as built, 2026-09-18).** A flex container takes
the block path with one branch: `layoutFlexContents`. Its children
are made items at build time — an inline element is blockified (its
own inline content wrapped), each run of text becomes an anonymous
block, whitespace between items is nothing, a float is an ordinary
item, an absolute stays out of flow — and the algorithm is Level 1's
in order: a base size per item from `flex-basis`, else the main size
property, else the content (a row item's max-content, a column item's
height laid out at the width it will get); a hypothetical size
clamped by min and max, where a flex item's `min-width: auto` is the
content's min-content and no larger than its specified size (which
`preferredWidths` cannot say, since it answers the specified width,
so `contentWidths` asks the contents alone); lines broken greedily
under `flex-wrap`; the flexible lengths loop freezing what clamping
violated and redistributing; every item laid out at its main size for
its cross size; `align-content` over the lines when the container's
cross size is definite; `justify-content` with auto margins taking
the free space first; `align-self` over `align-items`, stretch giving
a row item the line's height and laying a column item out again at
the line's width; `order` as a stable sort; the reverse directions
mirrored at placement. Laying an item out twice is what the engine had
never done, and it found two things: forgetting the first layout's
fragments by removing them from the global list shifted the indexes
every other line holds into it, so a block ended up with its ancestor's
atomic fragment and painting recursed until the stack ran out — a
fragment is marked dead now, and every scan skips it; and a box pointer
held across an append into the box list (the wrapping of an item's own
inlines) wrote the blockified kind into freed memory. Ten reftests
pair each feature with floats and absolutes; Wikipedia's front page
put its columns side by side. *Lessons:* (1) an index into a growing
list is a promise never to remove from it. (2) A pointer into an
`ArrayList` dies at the next append; fetch again after anything that
can grow the list. (3) The first layout algorithm that lays out twice
audits everything the first layout recorded.

**Stage 9, the second real sites (as built, 2026-09-23).** The user
opened Wikipedia and Google in the desktop and saw Wikipedia's globe
missing while Google's logo showed, CJK as boxes, a "□Search□"
button, Wikipedia's type half again too big beside Google's, and
Google's "Gmail Images" painted four times, each copy a little further
along. Every one reproduced on the host first, with a new tool:
`zig build webshot -- URL OUT.ppm [W] [H] [ZOOM%]` runs the page
domain's pipeline (linked sheets, `@font-face`, pictures, style,
layout, paint, the same system faces) on the Mac, fetching through
`curl` into `zig-out/webshot-cache` so a rerun is offline, with
`WEBSHOT_DUMP=needle` (box subtrees by id/class) and
`WEBSHOT_FRAG=text` (the fragments carrying a string and the lines
that reach them); headless Chrome with the same User-Agent is the
reference picture. What they were: (1) *The globe*: a replaced element
was always an inline-block, and one blockified — absolutely positioned
here — took the block path, which sized its height from children it
does not have: 0. Replaced elements are now block boxes when their
display is, and every path (block, absolute, flex item, shrink-to-fit)
sizes them by `replacedSize` — the CSS size, one dimension completing
the other by the picture's ratio (or the size attributes' before it
arrives), else the natural size, min/max width keeping the ratio; a
picture's pixels are CSS pixels. A block picture that had not arrived
counted as an empty block and collapsed through (the browser drill's
`img { display: block }` caught that). HTML's `width`/`height` moved
into the cascade as *presentational hints* — author-level declarations
under every author rule, so `height: auto` beats them as it does in
every browser — with `bgcolor`, `align`, `valign`, `nowrap`, `<body
text>`, `<font color size face>`, an image's `border`/`hspace`/`vspace`
and a table's `border`; an attribute's value reaches a declaration only
when it cannot close one. (2) *Gmail ×4*: measuring a container's
preferred widths collects its inline items, which lays each atomic
child out for real — and each measurement appended another set of line
boxes to it. Laying out an atomic that was laid out before now purges
its subtree first; purging walks the subtree's own lines (their
fragments die), not the whole fragment list; absolutes register once
(`addAbsolute`) instead of being removed and re-added. The absolutes
loop iterated a slice captured before nested absolutes appended to the
list, so an absolute inside an absolute was never laid out; it walks
by index now. (3) *Sizes*: `rem` was of a fixed 16 px, so
`html { font-size: 62.5% }` did nothing and Wikipedia's `1.4rem` text
was 22 px, not 14 — `compute` now sets `root_font_size` from the root
element's computed size. And "zoom" was text zoom: the page's
`root_font_size` scaled by the user's UI scale, so rem-sized sites
grew and px-sized ones did not. Zoom is a device-pixel ratio now,
`style.px_scale`: every absolute length, the font-size and border-width
keywords, the initial size and a picture's natural size are scaled;
media queries and viewport units see the viewport in CSS pixels (the
page divides its `Env`), and a zoom change re-reads the sheets since
`@media` may decide differently. (4) *Custom properties*: Wikipedia's
colours, borders and positions are all `var(--…)`. A `--name`
declaration is kept as written (`Declared.custom`, `Declaration.name`);
one with `var()` anywhere is `pending`, unchecked — a shorthand stands
for each of its longhands (found by expanding `initial`) with its own
name recorded. At computed-value time each element's custom properties
are its parent's list (shared) plus its own winners (a new list, their
own `var()`s substituted there), then every pending winner is
substituted — the fallback after the comma, a depth bound for cycles —
and a shorthand expanded again for the longhand it stands for; what
fails is `unset`, as the spec's invalid-at-computed-value-time says.
Substitution goes through a 16 KB stack-fallback scratch per element.
(5) *Selectors*: `a, a:active, a:focus { color: … }` was dropped whole
because `:active` did not parse, and so was any list with a
pseudo-element. Interaction states (`:hover`, `:focus`, `:visited`,
`:target`…) and the pseudo-elements now parse and match nothing;
`:lang()`, `:required`/`:optional`, `:read-only`/`:read-write` and
`:placeholder-shown` match statically. (6) *Controls*: a `button` was
a replaced element whose label was its raw text content — the
newlines around its icon drew as boxes. It is an inline-block whose
content lays out like any box's, its face from the UA sheet; inputs,
selects and textareas are styled boxes too (Chrome's UA borders,
backgrounds, paddings and 13.333 px), so a page's `border: 0;
background: transparent` takes, and the painter only sets the value or
label in the content box; a text field is `size` characters wide;
`input[type=hidden]` is `display: none`. (7) *Lines*: the line box
counted `vertical-align`'s shift with the wrong sign, for text and
atomics alike, so a 44 px field with `vertical-align: middle` sat 36 px
down its line. (8) *Text*: `lib/web/fonts.zig` is the page's font
provider now (the page domain's `PageFonts` moved there so `webshot`
shares it): a code point the chosen face lacks is found in the other
system faces in order, and the host packs a third one, Droid Sans
Fallback (Apache-2.0, 4 MB, Han, kana and Hangul) under
`assets/fallback/` — not `assets/fonts/`, where fontsvc would register
it as a family; default-ignorable format characters (direction marks,
joiners, the soft hyphen) take no room; and bold is synthesized — every
face shipped is a regular one — by drawing each glyph again a pixel or
more to the right (a pixel takes the most coverage of its copies) and
widening the advance by as much. Wikipedia's front page now matches
Chrome's layout to the pixel row for its language grid, its search row
and its panels; Google's bar paints once, with its Sign in button (the
selector fix revealed it). Nine host tests pin the fixes. *Not yet:*
tables (Google's search form is one), `background-image` and SVG (the
Wikipedia wordmark and every sprite), `border-radius`, `calc()`, and
the scripts that need shaping or bidi (Arabic, Hebrew, the Indic
scripts) — still boxes. *Lessons:* (1) a tool that renders the real
page on the host in a second, beside a reference browser's picture,
turned a boot-and-squint loop into a diff; build it before the second
round, not the fifth. (2) A measurement that lays out for real must be
idempotent, or every caller that measures twice leaves a copy behind.
(3) "Zoom" that scales only some units is a bug that looks like a site
being odd; the unit of zoom is the CSS pixel.

**Stage 9, tables, backgrounds and SVG (as built, 2026-09-23).** The
same afternoon, the gaps the first round listed. *Tables*: CSS 2.1
§17's auto layout. At box building, a table, row group or row drops
the whitespace between its parts; a run of cells outside a row gets an
anonymous row, and a run of table parts outside a table an anonymous
table (so `display: table-cell` columns sit side by side); cells are
block boxes now, columns make none. `tableGrid` lists the rows in
visual order (header groups, bodies and bare rows, footers) and places
each cell in slots by `colspan` and `rowspan` (0 to the end);
`columnWidths` takes each column's min and max from its single-span
cells (a fixed width raising both) and then spreads a spanning cell's
excess; a `width` percentage claims a share. An auto-width table
shrinks to fit (`tableWidths`, which a percentage column widens until
it gets its share and the rest their maximum — Google's search form is
a 25% / auto / 25% table); `distributeColumns` gives percentage columns
their share, then the rest between min and max or past max by weight.
Cells are laid out at their widths, rows are as tall as their tallest
single-row cell (a `rowspan` cell's excess to its last row), each cell
is moved into place as tall as its rows with its content aligned by
`vertical-align`, and rows and groups take the geometry their cells
cover so their backgrounds paint. `border-spacing` (the `cellspacing`
hint), `cellpadding` and a bordered table's cell borders are hints;
`border-collapse: collapse` is zero spacing (the borders are not yet
merged). Captions sit on top. *Quirks*: Hacker News has no doctype.
The parser always knew the mode; now a quirks document gets the
Standard's extra UA rule (a table resets `font-size`, `line-height`,
`white-space`, `text-align` — so `<center>` does not centre cell text)
and the line height quirk (a line whose text is all inside inline
boxes, or a picture alone, is only as tall as what it holds: the
strut is dropped). *Backgrounds*: `background-image` (the url layer of
several, else a linear gradient), `-position`, `-size` (`cover`,
`contain`, lengths), `-repeat`, the `background` and
`background-position` shorthands in full; the declaring sheet's URL
rides the cascade (`Candidate.base` → `Computed.background_base`) so a
sheet-relative `url()` resolves against the sheet. Paint places the
picture in the padding box, tiles it, clips to the border box; linear
gradients (angles, `to` sides, stop positions, repeating) are painted
per pixel; `border-radius` rounds backgrounds and a one-colour border
ring with an anti-aliased edge; translucent backgrounds blend (they
were painted opaque). The page fetches background pictures near the
viewport like `img`s, keyed by the URL they resolve to and found at
paint by the style's slices (rebound by resolving when a sheet re-read
makes new ones). *SVG*: `lib/svg.zig`, a runtime renderer — an XML
tree, simple `<style>` rules, presentation and `style` attributes,
transforms, every path command (arcs included), the basic shapes,
`use`/`symbol`, nested viewports that clip (Wikipedia's sprite sheet
bled the Wikiquote logo into the wordmark until they did), strokes as
oriented quads with round joins, fills non-zero or even-odd with five
sub-scanlines and exact horizontal coverage, into 8-bit premultiplied
RGBA (the sprite at 150% did not fit the page's 6 MB picture scratch
in floats). Gradient fills paint their stops' mean; clip paths and
masks are not applied. An SVG picture is rasterized at the zoom, and
`Bitmap.density` says so, so it paints pixel for pixel. An outermost
inline `<svg>` in HTML is a replaced element whose picture is its own
markup (`html.serializeOuter`) drawn at its box's size in its colour,
with CSS `fill` (new, inherited) as its root fill; one with a viewBox
and no size fills its containing block's width (CSS 2.1 §10.3.2's
suggestion — Google's apps grid is 24 px because its link is). Pictures
now scale bilinearly (premultiplied) instead of nearest. *Smaller*:
`data:` URLs decode in the page (`url.decodeData`, percent and base64);
empty fields show their `placeholder`; a closed `<dialog>` and a closed
`<details>`' content are hidden (Wikipedia's no-JS fundraising dialog
showed its back arrow); shrink-to-fit for inline-blocks and absolutes
mixed border-box preferred widths with content-box space, so every
padded one was too wide by its padding and borders. Wikipedia's front
page now has its wordmark, search icon and language arrow from the
sprite; Google's search form, rounded Sign in and apps grid match
Chrome's; Hacker News reads like Hacker News. Twelve more host tests,
two for `lib/svg`. *Not yet:* CSS grid (Wikipedia's article skin is a
grid, and stacks), `calc()`, masks, clip paths, `border-collapse`'s
merged borders. *Lessons:* (1) quirks mode is not a curiosity: a
famous site without a doctype renders wrong without it. (2) A sprite
sheet is many pictures; a renderer that does not clip viewports paints
the neighbours in. (3) Budget a rasterizer's working memory against the
largest picture a real site sends, at the zoom the user actually uses.

**Stage 9, grid and the modern cascade (as built, 2026-09-23).** A
sweep of real sites against headless Chrome — a Wikipedia article,
GitHub, the Python docs, DuckDuckGo, lite CNN — found what the next
layer of the web needs. *Grid*: Level 1's core. Track lists of lengths,
percentages, `fr`, `auto`, `min-content`/`max-content`, `minmax()`,
`fit-content()` and `repeat()` (counted, `auto-fill`, `auto-fit` whose
empty tracks collapse), named lines, `grid-template-areas`; placement by
line, negative line, span, name and area, the rest by the auto-placement
cursor (row or column flow, `dense`), the implicit grid growing as it
must; track sizing — fixed tracks, intrinsic ones from their items'
min/max-content (spanning items spread over what they span), growth to
limits, then `fr` shares with the inflexible-track loop, or `auto`
tracks stretching when there is no `fr`; items laid out at their area's
width (stretched or shrink-to-fit and aligned by `justify-self`/
`-items`), rows sized from the laid-out heights, items aligned or
stretched by `align-self`/`-items`; `justify-content` over the columns;
grid containers' preferred widths from the same sizing. A grid's
children become items exactly as a flex container's. Wikipedia's
Vector skin lays out as three columns. *`calc()`*, `min()`, `max()`,
`clamp()`: evaluated at computed-value time to `px + %`, a `Mix` that
is a new variant of the length unions (layout resolves the percentage);
`min`/`max`/`clamp` over comparable terms. *Cascade layers*: GitHub's
whole reset lives in `@layer primer-css-base {…}`, which the direct
parser read as a declaration block; `@layer` (and `@container`, taken
against the viewport, and `@scope`) now parse as rule lists, each rule
records its layer by order of first mention, and `Candidate.rank` (now
`u128`) puts layers between origin and specificity — unlayered above,
reversed for `!important`; presentational hints sit in the lowest layer.
*Masks*: Wikipedia's Codex icons are `background-color: currentColor`
shown through an SVG `mask-image`; `mask-image`, `-position`, `-size`,
`-repeat`, the `mask` shorthand and the `-webkit-` spellings cascade,
the page fetches masks like backgrounds, and paint shows the background
colour through the mask's alpha (an element whose mask has not arrived
shows nothing, as in browsers). *Transforms*: translations
(`translate*()`, a matrix's offsets) move a box after layout, the rest
parse and are not applied — `top:50%; transform:translateY(-50%)`
centring works. *Logical properties* map to physical ones (left to
right, horizontal): margins, paddings, insets, borders, sizes, radii,
and their two-sided shorthands (`margin-inline-start` indented the
Python docs' nested lists). *Selectors, faster*: GitHub's cascade took
3.8 s on the Mac (so tens under emulation): every element against
~20,000 rules, a class tokenizer per test, descendant selectors testing
every ancestor. Rules are indexed by their subject compound's id, else a
class, else a tag, else an attribute name; an element gathers its
buckets in rule order; a 256-bit ancestor Bloom filter (tags, ids,
classes) rejects a rule whose ancestor compounds need something absent;
`hasClass` is a substring search with boundaries; each custom-property
list gets a hash index on first lookup. 3.8 s → 66 ms, pixels
identical. *Layout fixes*: `flex: 1 1 0` was dropped whole for its
unitless zero basis (GitHub's sidebar wrapped under the content); while
measuring intrinsic widths a percentage `width`/`max-width` is `auto`/
`none` (a `max-width:100%` inline-block inside a flex item measured 0
and GitHub's file names vanished); breaking a line at a space keeps the
inline boxes that close right after it on that line (lite CNN's links
underlined the rest of the line), and a trailing space just inside a
closing box comes off; a list item whose content starts with a block
gets its marker on its first line; list bullets are painted as shapes
(the ◦ and ▪ glyphs are in no shipped face); text honours
`visibility: hidden` (Sphinx's `¶`). Seventeen host tests. *Lessons:*
(1) an at-rule the parser does not know is not harmless: it swallowed a
design system's entire reset. (2) Profile before guessing — two
plausible fixes (attribute buckets, custom-property maps) moved nothing;
the sampler named the class tokenizer at once. (3) Percentages in a
measurement are the classic cycle; the spec's answer (treat them as
auto) is what every engine does.

**Stage 9, fitting real pages in a page's memory (as built,
2026-09-23).** The host renderer has all the memory it wants; the page
domain has fixed arenas, and on the desktop the Wikipedia article and
GitHub died "out of memory". `WEBSHOT_PAGE=1` makes webshot parse sheets
through a fixed scratch into a kept arena as the page does, and
temporary probes charged each phase its growth. What they found, in
order: (1) `Computed` had grown to 1,776 bytes (the `calc` variant made
every length 24), times every node — styles are now *interned*: each
element computes into a temporary and points at a shared copy (a hash
over the fields that usually differ, `std.meta.eql` to confirm), with
font-family lists interned first so equal styles compare equal; a
30,000-node page has a few thousand distinct styles. (2) A 700 KB
stylesheet parses in ~20× its size; with a keeper, a sheet over 64 KB
is parsed in pieces cut at top-level rule boundaries — or inside a
wrapping `@layer`/`@media`/`@supports`/`@container` block, closed at a
piece's end and reopened at the next's (GitHub's primer-react sheet is
one 300 KB layer) — sharing one layer registry kept where the rules
are. (3) The document cannot change yet (no script), so a rule whose
selector needs an id, class, tag, attribute or `[attr=value]` that
appears nowhere in it is dropped as it is parsed (quirks mode folds
case): GitHub keeps 3.4 MB of rules, not 4.6 — revisit when scripts
arrive. (4) Custom properties are a chain of scopes: an element that
changes some variables gets a node of just those over its parent's
(with a hash index when large), and one that changes nothing — the
same declaration, or the same substituted value — shares its parent's;
`var()` resolution's temporaries go through a scratch reset per element
(claimed on first use, since the shell's `html-style` runs in a 1 MB
line heap). The first cut of that concatenated the changed list for
each `var()`-bearing variable, quadratic on `<html>`'s thousands.
(5) Preferred widths are cached per box for a layout, and measuring an
inline container's widths takes an atomic child's preferred widths
instead of laying it out (a hidden GitHub menu cost 2.8 MB of repeated
nested measurement). (6) Layout reserves one box per node (pages make
~0.87), not 1.25. (7) The page's two 12 MB arenas became one 24 MB
region used from both ends — the document bumping up (growing its last
allocation in place), layout bumping down — so a page fails only when
both together outgrow it: GitHub keeps ~11 MB of document, the article
needs ~9 MB of layout. On the way the narrow GitHub layout showed two
more gaps: `@media (width<=calc(48rem - .02px))` (media lengths take
math functions now) and a column flex item's automatic minimum height
(its content; `flex: 1 1 0` in an indefinite column had made the file
list 0 tall). Wikipedia's front page and article, GitHub, Google and
Hacker News all load in the desktop now; the Python docs (30,000 nodes,
98,000 px) still need over 20 MB of layout and die — the next lever is a
smaller `Box`. *Lessons:* (1) measure memory where it is spent, not
where it is suspected — twice a plausible fix (attribute buckets, a
custom-property map) moved nothing while the probe named the phase at
once. (2) Pointer equality is a cheap test for sharing only once the
pointers are canonical. (3) An intrinsic-size measurement that lays
out for real is an allocation multiplier by nesting depth.

**Enter goes (2026-09-23).** The user typed wikipedia.org into the
desktop's address field, pressed Enter, and watched "Loading" for a
minute: Enter in a toolkit field only advanced focus, the arrow button
was the only way to go, and a new tab with no URL started in the
`loading` state with nothing asked for. Fields take `submit: ID` now —
Enter presses that button (the address field's Go, the find field's
Find) — and an empty tab is `empty`, saying what to do. Fixing it
stopped the greeter: the change added 4 KB to `mshrun`, whose image
sat 2 KB under the 2 MB program stage; the stage is 3 MB. *Lesson:* a
status line must never say "Loading" for something not requested; the
user reads it as the system's promise.

**Scrolling and loading, made quick (as built, 2026-09-23).** The
user's next word was "horrendous": a wheel notch took 40–70 ms of
repaint under emulation and, every few notches, 650–720 ms — and the
log said `command queue full; scroll dropped`. Four things, measured
on Wikipedia's article page in the headless desktop
(`tools/guidrive.py`). (1) A scroll repainted the whole viewport. Now
`scrollBy` moves the rows it keeps (`copyForwards`/`copyBackwards`
from the shown buffer into the one being painted, since 2026-10-09 —
the same buffer before that) and paints only the band that came in, the
canvas clipped to it — the painter skips text fragments, rounded
rects, gradients and bitmap rows outside the clip, and `fonts.draw` a
glyph outside it — with a full paint only for a jump of a viewport or
more. A twelve-notch scroll is 45–53 ms a band (372 or 186 of 520
rows, 17–44 glyphs rasterized, the commit under a millisecond); the
host paints the same band in 0 ms, so what remains is the emulated
cost of blending pixels and of rasterizing glyphs at a size the cache
has not seen. (2) The spikes were pictures: the scroll handler fetched
every `img` within three viewports, each over a fresh TLS handshake,
inside the scroll. The host sends `idle` — once, after 250 ms with no
input, from the app's timer tick (`guipage.tick`) — and the page loads
pictures then; a scroll only paints. (3) Input the page had not taken
was dropped: the host's queue holds 64 commands, a wheel under a
slow repaint (with a pointer move between notches) filled it, and the
page landed short of where the wheel went. `sendLocked` scans the queue now: a scroll adds into a queued
scroll, a pointer move replaces the queued move, a second `idle` is
not queued, and a press or release stops the scan so a click stays
where it was. (4) Every resource opened a connection: `formatRequest`
was passed `keep = false` and sent `Connection: close`, so no server
ever kept one. It sends keep-alive now; a page parks the connection a
finished response leaves (keyed scheme|host|port, for 8 s), the next
open on the same key reuses it, and when the server had let it go — a
send failure, or a close with no bytes before the head — the request
goes again on a fresh one, the same hop. Wikipedia's article: 9.4 s →
5.9 s to load (its pictures 5.2 s → 2.1 s), `reused connection, head
33 ms` where a handshake had been 60–600. The first gate caught the
retry counting the hop down from zero (the drill's fixture server had
closed the parked connection before the images page): an integer
overflow in `mshrun`, the retry is no hop now. What still dominates a
load under emulation: the first resolve (1.4 s), a TLS handshake per
new host, sheet parsing (0.9–1.7 s for Wikipedia's) and cascade+layout
(0.3–0.9 s). *Lessons:* scrolling is the one path a browser must never
do slow work on — fetches belong to idle time, never to an input
handler; and a queue that drops input under load must fold it instead,
because the wheel has already moved.

**The reload loop (2026-09-24).** The user typed wikipedia.org, clicked
English, and watched the two pages load in turn forever. Reproduced in
the headless desktop with that exact URL (typing
`https://www.wikipedia.org` did not loop — the difference was the
redirect). The `page` leaf's runtime, `guipage.sync`, loads when the
leaf's URL is neither what the page reports nor what it last
commanded; the app adopts the URL the page reports (a redirect's final
one, a clicked link's) into the leaf without a `nav` bump, and the
commanded URL stayed the typed `http://wikipedia.org`. A link click
made the page report `title`, `url`, `load` — the app takes one page
event a tick, and the render for `title` synced a leaf still saying
`www.wikipedia.org/` against a page already reporting
`en.wikipedia.org/wiki/Main_Page`: neither matched, so it loaded the
old one; then the app adopted the new one and the same test loaded
that, twenty milliseconds after each `load done`. The fix is one
rule: a leaf whose URL the page reports is the commanded URL from
then on. The browser drill now reaches about.html through the three
redirect hops and follows its Back link with Tab and Enter, then
watches three seconds for another `url` report (the step fails on the
old runtime). *Lesson:* a widget with two sources of truth for the
same value — what the app says and what the thing reports — must
record which it is following, or a one-event lag between them is a
loop.

**A 1.2 MB article, and where a page's memory went (2026-09-24).**
Persona (series) on Wikipedia killed its page: `out of memory while
laying it out (document 20538 KB and layout 2451 KB of 24576 KB)`. The
host renderer reproduced it, so `webshot`'s page mode grew a census —
the DOM's node count and list capacities, text and attribute buffers,
the computed styles, the box and fragment lists, and a histogram of
every layout allocation by size — and the census said the page was
mostly waste. 17,815 nodes: the DOM took 16.4 MB for 1.2 MB of markup,
the layout 26.7 MB for 15,824 boxes. The node list, the box list and
the fragment list grow by doubling, and a page's arenas are bump
regions that cannot take back the buffer a doubling leaves behind: the
box list outgrew its reserve once and the fragment list (56,418
fragments, 3.2 a node, against a reserve of 1.25) three times, 11.6 MB
of dead buffers in the layout arena alone, and the node list's dead
buffers were a third of the DOM. Every attribute list and text buffer
did the same in small. The three lists are `store.Chunked` now
(`lib/web/store.zig`): fixed chunks appended on demand, never
reallocated — nothing dead, at most one chunk spare, and an element
that never moves, which is the pointer stability the parser and the
layout each lost a day to (a box pointer across an append, a node
pointer across a create). A fresh element takes the tokenizer's exact
attribute list as its own instead of copying it (the tokenizer's
`Attr` is the DOM's), and the tokenizer reuses one attribute list tag
after tag. DOM 16.4 → 7.4 MB, layout 26.7 → 17.4 MB — and the rest is
real: boxes of 272 B, fragments of 64 B, the width caches, the line
layout's working lists, 1.1 KB a box. A page that size still needs 29
MB, so the region is 40 MB (it was 24, sized when 4,000 nodes was a
big page): the page is 60 MB, the Web window 136 for two, a session
224, its manager 256, init 320, root 384. The gate found the shell's
1 MB line heap next: `html-style` runs the cascade there, and 512-node
chunks (76 KB each) tipped it — chunks are 128 nodes, 256 boxes, 512
fragments. `Computed` has grown to 1768 B, interned, so it costs 2 MB
here; worth watching. The article loads in 7.3 s on the target now.
*Lesson:* a list that grows inside a bump arena is a list that costs
twice; and measure by census before sizing anything — the budget was
raised only once the census said what was left was real.

**The same page in the desktop (2026-09-24, the same afternoon).** The
user opened it in `run-gui`, maximized, and the page died again: `out
of memory while laying it out (document 11565 KB and layout 29391 KB
of 40960 KB; viewport 1872x777 at 150%)` — the session's font scale
seeds the page at 1.5×, and the headless runs had been at a smaller
window. The host census at that viewport and scale said 23 MB. The
"how far the layout got" line added for the occasion never printed,
which located the fault: the cascade, before layout. And the host's
histogram had already shown the difference — hundreds of list growths
"grown in place", because a bump allocator can extend its most recent
allocation, while the page's layout arena grows *downward* and its
`resize` refused every growth: each became a fresh block and a dead
one, 756 growths of ~12 KB blocks in the cascade alone. The arena's
`remap` now grows the newest block by moving it down (`copyForwards`
over the overlap), which keeps the arena as dense as the host's; the
page loads maximized in 7.4 s, and every successful load logs the
region's use. *Lesson:* an allocator that cannot grow its last block
turns every list into a quadratic one; and a host model of a target's
memory is only as good as the allocator it models — the histogram's
"grown in place" column was the tell.

**Stage 11a, scripts meet the page (as built, 2026-09-25).** The
engine (`lib/js`) links into the page domain, and a page's `<script>`s
run. The bindings are `lib/web/script.zig`, host-tested like the rest
of `lib/web`: one comptime table (`interfaces`) names each interface,
its parent, methods, attributes and constants — EventTarget, Node,
Document, DocumentFragment, DocumentType, CharacterData, Text, Comment,
Element, HTMLElement, HTMLInputElement, HTMLAnchorElement,
DOMTokenList, Event, CustomEvent, UIEvent, MouseEvent, KeyboardEvent —
and `Page.init` walks it once to build the prototype chain and the
constructors on the global, so adding a member is one row and one
native. A node's wrapper is an object of a new engine class `dom`
whose internal slot is the node's index, made on first touch and kept
in a table the collector traces through `Vm.embedder_roots`, so
identity holds (`a === a.parentNode.firstChild`) and listeners live on
the wrapper as a symbol-keyed flat array of (type, callback, flags).
Events dispatch by the DOM's phases over the wrappers that exist — a
node no script has touched has no listeners — with the window (the
global object, an EventTarget) at the top of the path; `preventDefault`
on a click keeps the page from following the link or toggling the box
(the page asks `Page.click` before it acts). `querySelector` is
`lib/web/selectors`; `innerHTML` parses through the fragment parser
into the document's own arena and adopts the nodes by copy; a mutation
sets a dirty bit the page reads after every script and click to lay
out again (`relayout(true)`, sheets re-read because a script may add a
`<style>`). Timers, intervals, animation frames and `queueMicrotask`
queue in the page (`runDue(now)`, `nextDue()`) — the loop that runs
them when nothing else is happening is stage 11b; the engine's job
queue is the microtask queue and drains after every script, listener
and timer. `console` goes to the page's log as `webpage: console: …`;
an uncaught exception or syntax error is one log line and the next
script still runs. The parser runs with scripting on, so `<noscript>`
is raw text. In `present`, the scripts run after the parse and before
the first layout, as the parser would have run them, then
`DOMContentLoaded` and `load` fire, so `web-render` hands back the
document as the scripts left it — the `web` drill's `app.html` fixture
(an external `app.js` and an inline script building a list, a `load`
listener marking the body) is the integration test.

Memory, three ways. The page's image grew from 6.5 to 14 MB with the
engine in it, and the drills' 16 MB test disk no longer held the
program store and the web drill's two 4 MB streamed downloads
(`fetch: writing the file failed` — nothing to do with the web): it is
32 MB. The page's statics grew by the engine's 8 MB cell heap and 8 MB
bookkeeping heap to 70.5 MB, past the kernel loader's 64 MB sanity
bound on an image header (`BadImage`, seen as `spawn refused: bad_arg`
with no chain to log): the bound is 128 MB, and the budgets are the
page 76 MB, `Web` 168 for two, a session 256, its manager 288. And the
engine's own bring-up cost 7.5 MB of the 8 MB bookkeeping heap before
any script ran: the value stack (256K values, 2 MB) and the frame list
(20,000 frames) are the runner's sizes, so `Vm.initWith` takes
`Limits` and the page asks for 64K values and 4,000 frames; and
`lib/heapalloc` rounded every block over 4 KB to a power of two (a 1.2
MB table cost 2 MB), so its 1.5× ladder now runs to 1 MB. Bring-up is
2.5 MB, and the load line reports `scripts N, errors N, script heap N
KB` beside the arenas. One engine leak found by the bindings' tests:
`Object.prototype.toString` with a string `Symbol.toStringTag` went
through a UTF-8 conversion that grew a list inside a 160-byte stack
buffer, fell back to the heap when the list asked for twice the text,
and never freed — the conversion now sizes first and allocates once.
*Lessons:* (1) an image that grows changes three budgets at once —
the disk it is stored on, the header bound that admits it, and the
spawner's grant; when a spawn is refused with no quota chain in the
log, the refusal came before the chain existed. (2) An engine sized for
a runner is not sized for a page: measure the bring-up before the first
script (the load line does now). (3) A size-class allocator's ladder
has to reach the sizes the program actually asks for, or the classes
above the ladder are the waste.

**Stage 11b, the clock (as built, 2026-09-25).** A page holds one
capability and only calls: it cannot wait on a timer and on its host
at once. So the host keeps the clock. When a script leaves a timer,
interval or animation frame pending, the page reports `wake` with the
delay to the next one (0 for a frame) and parks on `next` as always;
the host records the moment and, on its own tick, answers a due wake
with the new `tick` command, which folds in the queue like `idle`. The
page runs what is due (`Page.runDue`), drains the microtasks, lays out
again if the document changed, and reports the next wake. The
browser's runtime ticks every 40 ms while a page is alive
(`guipage.tick`, which already sends `idle`), so frames run at 25 a
second and a 10 ms interval fires every 40 — the tick's grain is the
clock's, by design: a page cannot make the desktop busier than the
loop that hosts it. A headless `web-render` is its page's clock too:
after `load` it sleeps until each wake is due, ticks, serves the page
until it parks again, and gives up after two seconds of wall time — a
page that builds itself after `load` (the fixture's timer, frame and
self-stopping interval) is handed back built, and one that never
settles is handed back as it stands. Found on the way: a script's
whole run shares the shell's 1 MB line heap, and `html-select` rebuilt
the document in it on every call — eight selections from one rendered
page filled it. The rebuild goes in scratch now (an arena over the box
pool, gone with the call) and only the matches stay, copied.
*Lesson:* when the thing that cannot hold a clock is the one that
needs it, the party that can answers on its own tick, and the wire
carries a delay, not a deadline — the two clocks never have to agree.

**Stage 11c, the CSSOM for `style`, computed style and geometry (as
built, 2026-09-25).** `element.style` is a `CSSStyleDeclaration` over
the element's `style` attribute and nothing else: reads parse the
attribute with the CSS parser (`lib/web/css`, `parseBlockContents`) into
declarations, writes rebuild the attribute text — `name: value
!important;` per declaration — and mark the page dirty like any other
mutation, so the cascade sees the change on the next layout and the
attribute is the one source of truth (the object is cached on the
wrapper, so `el.style === el.style`). Its members are `cssText`,
`length`, `item`, `getPropertyValue`, `getPropertyPriority`,
`setProperty`, `removeProperty`, and a camelCase accessor for each of
ninety-odd properties in one comptime list (`css_properties`, with
`camelCase` computed at compile time and one getter and setter
instantiated per name, so `backgroundColor` is a row, not a function).
`getComputedStyle(el)` is the same object flagged read-only, whose reads
go through the host's `computed` hook: the page answers from its
`Styles` with `lib/web/style.propertyText`, which puts the cascade's
values into CSS text (lengths in px, colours as `rgb()`, keywords as
spelled) for the properties a script asks about — display, position,
colours, fonts, sizes, margins, paddings, borders, insets, flex — and
null for the rest, which fall back to the inline declaration or "".
Geometry is the host's too: `getBoundingClientRect`, `getClientRects`,
`offsetWidth/Height/Top/Left`, `clientWidth/Height` go through the
`rect` hook, and the page flushes layout first when the document is
dirty (a browser does the same on such a read), then answers the box
in CSS pixels relative to the viewport — the layout's device pixels
divided by the zoom, the scroll taken off. `window.scrollTo/scrollBy`,
`scrollIntoView` and `scrollX/Y` go the other way through the `scroll`
hook and `Page.setScroll`, which the page calls on every scroll. The
fixture sets a colour from script, measures a box and reads a computed
display; the drill reads them back from the rendered document.

**Stage 11d, the network from a page (as built, 2026-09-25).** `fetch`
and `XMLHttpRequest` reach the same broker the page's own loads do,
through one `Host.request` hook: the page opens the URL on its channel
as it opens a picture's, reads the chunks whole into the caller's
scratch (4 MB cap; a 404 is an answer with a body, only the broker's
refusals fail), and the bindings turn it into a `Response` (`ok`,
`status`, `statusText`, `url`, `headers.get` for the content type,
`text()` and `json()` as promises whose natives close over the body
through the function's data slot) or into the XHR's `readyState`,
`status`, `responseText`, `response` (parsed for `responseType =
"json"`), `responseURL`, with `readystatechange`, `load`, `error` and
`loadend` fired at the request object — an EventTarget instance — and
its `on…` handlers called first. Same-origin only, decided in the
bindings against the document's URL (`url.origin` of both; a
cross-origin `fetch` rejects with a TypeError, a cross-origin `open`
throws SyntaxError) — CORS is a later stage, and until it lands the
broker never sees a page's cross-origin request at all. The request is
synchronous underneath: the page holds one capability, so a fetch
blocks the page until the body is in, and a slow server is a slow
script; the promise resolves at the next microtask checkpoint like any
other, so a page cannot tell — except by the clock. The fixture fetches
a page of its own origin, is refused another origin, and reads a 404
through XHR; the drill finds all three in the rendered document.

**Stage 11e, modules, history, navigation and forms (as built,
2026-09-26).** `<script type="module">` runs: the engine's module
loader (`Vm.host_load`) is the page's — a specifier resolved against
the importing module's URL (or the document's), fetched through the
same hook a classic `src` is, named by its URL without fragment so a
resource is one module however it is reached; an inline module is
named after the document with a fragment per script so its imports
resolve there; bare specifiers are not modules here. Module scripts are
deferred, so they run after the classic ones in document order, and a
module's promise is checked after the jobs drain — a failed import is
one log line like any uncaught error. `location.href = …`, `assign`,
`replace`, `reload` and `history.go(0)` navigate through the host's
`navigate` hook, and the page takes the navigation once the script is
done (a page cannot tear its own document down under a running
script): the URL is kept, the load happens in `afterScript`, or after
`present` when a script asked during load. A change of fragment only
is not a navigation: `location.hash = x` updates the URL and fires
`hashchange`. `history.pushState`/`replaceState` keep a stack of
entries in the page (same-origin URLs, the state values traced as
roots); `back`, `forward` and `go` move within it, update `location`
and fire `popstate` with the entry's state; past the page's own
entries they do nothing — the host's history is the host's. Whenever
the URL or the title changes under script, the `changed` hook tells
the host and the page reports the `url`/`title` events, so the address
bar and the tab follow `pushState` and `document.title`. Forms:
`HTMLFormElement` with `action`, `method`, `elements`, `length`,
`submit()` (the host submits, no event), `requestSubmit()` (the
`submit` event first) and `reset()`; a control's `form`; a select's
`value`, `selectedIndex` and `options`; `document.forms/images/links/
scripts`. The page fires `submit` (cancelable) before it submits a
form the user activated, `input` as the user types, `input` and
`change` when a box or option is toggled; `el.click()` on a link or
control does what a pointer click does when no listener prevents it.
The fixture imports a module of two files, pushes and pops a history
entry, and keeps a submit for itself; the drill reads the marks.

**Stage 11f, CORS and storage (as built, 2026-09-26).** A script's
request may cross origins now, and the broker decides: the page puts
its origin after the body in the `open` message (`flags` bits 32..47
carry its length), the broker sends it as the `Origin` header, and
admits the answer only if `Access-Control-Allow-Origin` is `*` or names
that origin — the simple CORS case (no credentials, no preflight); any
other answer is closed unread and refused as `policy`, with a log line
naming the header it saw. Same-origin requests carry no origin and are
admitted as before; a `null` origin (a page not from a URL) can request
nothing. The check is the host's because the host is the party the
page cannot lie to: a page cannot forge its origin, since the broker
knows the URL it loaded. `localStorage` is the host's too: per-origin
records of (origin, key, value) in one 128 KB buffer per host, one
record per live key (a write replaces, a remove drops, `clear` sweeps
the origin), 32 KB of keys and values per origin, past which `setItem`
throws `QuotaExceededError`. The origin is the page's URL as the host
recorded it from the page's own `url` event, not a word in the
request. The store lives as long as the host: the browser's pages
share one across a session and the headless `web-render`'s across a
script's run (the drill renders the fixture twice and finds the visit
count at two); it is not written to disk yet — persistence under the
home is the next cut, once the runtime holds a view for it.
`sessionStorage` is the page's own list, gone with the document, 256
KB at most. Named access (`localStorage.foo`) is not there: the
bindings have no exotic objects yet, so it is `getItem`/`setItem`.

**Stage 11g, the switch and the disk (as built, 2026-09-26).** Scripts
are on by default and off per site: the `Site` panel of the Web window
shows the origin's verdict and a button that blocks or allows scripts
there, the user's list lives in `state/browser/noscript.msh` in the
home, and above it the administrator's policy in `conf/app/web.msh`
(`{ scripts: "on" | "off", allow: [origins], deny: [origins] }` — deny
wins, then allow, then the user's list, then the default), read through
the session's conf view when the unit has one (an optional give: the
`browser` drill's manager hands out none, and the app runs without a
policy). The verdict travels as a field of the page leaf (`scripts:`),
the runtime sends the new `scripts` command before the load it applies
to, and the page domain parses the next document with scripting off —
`<noscript>` shows, nothing runs — so the sandbox, not the window, is
where the switch takes effect. The webpagecli drill loads the fixture
app with scripts off and on and reads both documents back. And
`localStorage` reached the disk: the browser runtime hands the host the
program's own view (a session app's home) as the store's directory,
`state/browser/storage/`, one file per origin named by a hash of it;
an origin's records are read on its first touch and its file rewritten
on every change, so a page's storage is there at the next boot. The
headless `web-render` stays in memory. Found on the way: the fabric
service's 16 MB budget, which pays for the shells it spawns on a peer,
was tipped by the storage buffers in every `mshrun`'s two hosts (the
`flogin` drill: `spawn by fabric refused: QuotaExceeded`, the quota
chain in the log naming it in one line) — 32 MB now, and a note in the
unit that an mshrun is 8 MB of statics and growing. And a shell fact
the host tests could not show: inside a `gui` view, a `fn` closure that
passes the view's *parameter* (`$state`) to a `def` failed on the
device with `unknown variable $state`, while a `let` copied from it
(`let policy = $state.policy`) passes fine — the same code ran on the
host. The browser script binds what a closure needs to lets first;
the difference is filed under the shell's runtime, not understood.

**Stage 11h, keys and sheets (as built, 2026-09-26).** A key the page
gets goes to the script first: `keydown` at the focused element (else
the body), `keypress` for a character, `keyup` — a `KeyboardEvent`
with `key`, `code`, `keyCode`, `charCode`, the modifier flags (none
yet: the console carries no modifiers) — and a listener's
`preventDefault` keeps the page from typing, moving focus or scrolling
for it. The DOM's names for a plain byte are the library's
(`keyFromByte`: Enter, Tab, Backspace, Escape, the printable ASCII with
`KeyA`/`Digit1` codes); the page's own codes above 127 (`shared.
keyboard`: the arrows, Home, End, Delete, Page Up/Down, back-tab) are
named by the page (`keyNamed`), so the library never learns the wire.
`document.styleSheets` is the `<style>` and `<link rel=stylesheet>`
elements as `CSSStyleSheet` objects (`href` resolved, `ownerNode`,
`media`, `disabled` over the attribute, `cssRules` parsed from a
`<style>`'s text into plain rule objects with `selectorText`,
`style.cssText`, `type` and `cssText`; a `<link>`'s rules are the
page's, not here, so its list is empty), and `insertRule`/`deleteRule`
rewrite a `<style>`'s text rule by rule, which marks the page dirty
so the cascade takes it at the next layout. Snapshots, like every
list the bindings hand out. The webpagecli drill sends a key with
scripts on and finds it in the document; the web drill reads the
sheet count and a rule's selector back.

**Stage 11i, observers, handlers, and the Acid3 number (as built,
2026-09-26).** `MutationObserver` watches the DOM through the
bindings' own primitives: every attribute write, child insertion or
removal and text change goes through `Page.setAttr`, `insertNode`,
`detachNode` and `setText`, which tell each observation that covers
the node (its target, or an ancestor with `subtree`) and queue a
record; the first record queues one delivery microtask (a native the
page keeps rooted), which hands each observer its records — so a
framework that batches its work on a microtask sees the batch, not
the keystrokes. `takeRecords` and `disconnect` do what they say.
Event handler attributes and properties run: `onclick="…"` is compiled
once into a function of `event` and cached on the wrapper under its
text, `el.onclick = f` replaces it, the body's `onload` answers for
the window's `load`, and a handler returning false prevents the
default — Acid3 starts from `<body onload="update()">`, which is how
this got built. `document.write` while a parser-inserted script runs
puts its markup right after the script, parsed as the parser would
have parsed it there, and is refused with a log line from anywhere
else. Named storage access (`localStorage.foo`) is a `Proxy` the
bindings make with the language's own `Proxy` at install time — the
bindings have no exotic objects, the engine has — over each store,
so a name is an item and the interface's members still win.

The Acid3 test is the stage's number, measured, never asserted:
`tools/fetch-acid3.sh` fetches the web-platform-tests copy at a pinned
commit into `tools/testdata/acid3` (ignored by git), the build packs it
into the archive under `web/acid3/` when it is there, the fixture
server serves it (`text/xml` and `application/xhtml+xml` where the test
expects them), and the new `acid3` drill renders it in a page domain
with `web-render`'s new `{ settle: 30000, select: "#result" }` — a
budget for the test's timer chain, and only the result element handed
back, since the whole page's tree would not fit the script's line heap
(the page selects on its own side now: `Dump.selected` carries a
selector, and the host parses a fragment) — and prints
`script: acid3 N/100`; without the files it prints that it was
skipped. The bindings' host tests run the same page on a fake clock
that jumps to each timer, so the number is in the fast loop too:
**41/100 on the host, 25/100 on the target** within the 30 s settle
under emulation (the tests that wait for iframes retry for five
seconds each, and there is no iframe here). The first target runs died
of the document arena at 40 MB, twice: `innerHTML` parsed every
fragment into the document's arena with a node store and a tokenizer
of its own each time (a thousand sets, a thousand of them) — parsed in
scratch and adopted by copy now — and the relayout after every script
recollected the stylesheets into the same arena on every tick, since
a page that had just mutated might have touched a `<style>`: the
bindings keep a separate `sheets_dirty`, set only when a stylesheet
element, its text or its rules change, and the page recollects only
then (or when the sheets were never read). The kernel's drill watchdog
is per drill (`systemDrillWithin`): Acid3 gets two minutes. *Lessons:*
(1) a bump arena that lives as long as the document turns every
"parse and copy" into a leak; anything a script can call in a loop
must parse in scratch. (2) "Recollect the sheets when the DOM changed"
is the wrong granularity once scripts change the DOM a thousand times
a second; the dirty bit has to say what changed. (3) A conformance
number needs a way to run in the fast loop: the host run found the
memory bug's absence in seconds, the target run found the number.

**Stage 11j, several documents per page (as built, 2026-09-26).** Half
of Acid3 runs in a second document: the iframe's `contentDocument`
(its `empty.html`, emptied and rebuilt by each test), documents a
script makes through `document.implementation.createDocument`, and
their `defaultView.getComputedStyle`. The bindings now hold a list of
documents per page: index 0 the page's own, the rest made on demand —
an iframe's or object's on first `contentDocument` (its `src` fetched
through the host and parsed as the page's document was, an empty one
when there is nothing to fetch), a script's through `createDocument`
(XML-flavoured: names keep their case), `createHTMLDocument` and
`createDocumentType`. Each lives in an arena of its own over the
bookkeeping heap and dies with the page. A wrapper's slot names its
document beside its node; the wrapper table is keyed by both; and
every native switches the page's current document to its `this`
node's before it reads anything — a one-line getter that read the
document before the switch (`p.doc.get(try thisNode(...))`) read the
old document with the new node's index, which the fast loop caught as
an assertion in the node store. A node argument from another document
is adopted by copy, as the DOM adopts across documents (identity does
not survive, which no test here minds). Only the page's own document
marks the page dirty; the others are never laid out — so
`getComputedStyle` on one of them runs the cascade itself, in scratch,
with the user-agent sheet the host lends (`Host.ua_sheet`), which is
what the selector tests measure their `z-index` by. Every entry from
the embedder resets to the page's document; a dispatch switches to
its target's. Also in this round: `createElement` and
`createElementNS` validate names (INVALID_CHARACTER_ERR for a `<`, a
null byte or a leading digit), a qualified name keeps its prefix, and
the engine's null-read TypeError names the property it was reading
(`Cannot read properties of undefined (reading 'x')`), which turned a
list of identical failures into a list of missing members. Acid3:
**57/100 on the host, 32/100 on the target.**

**Stage 11k, Traversal, Range and the DOM's exceptions (as built,
2026-09-26).** `DOMException` is a constructor on the window whose
instances carry `name`, `message` and the legacy `code`, with the
`*_ERR` constants on the constructor and the prototype; every refusal
the bindings make is one now (`throwDom(.HierarchyRequestError, …)`),
so `e.code == 3` holds where a script checks it. `document.write` into
a document, `appendChild` of a second element to a document, text
under a document: HierarchyRequestError, as the DOM's insertion
validity says. `NodeIterator` and `TreeWalker` (`createNodeIterator`,
`createTreeWalker`, `NodeFilter`'s constants, `whatToShow`, a filter
function or an `acceptNode` object, InvalidStateError when a filter
runs itself) follow the DOM standard's algorithms — traverse,
traverse children, traverse siblings, next and previous — with one
concession to Acid3's second test: a node the filter removed from the
tree is still returned when accepted, but the iterator stays where the
removal's pre-removing steps left it, and a filter that removed the
reference continues from the moved reference rather than the detached
node. `Range` (`createRange`, `new Range`) keeps its boundary points
as (container, offset) with the DOM's comparison of boundary points
(`compareBoundaryPoints`, `comparePoint`, `isPointInRange`,
`intersectsNode`); `deleteContents`, `extractContents` and
`cloneContents` are one algorithm over the first partially contained
child, the contained children and the last, recursing into a sub-range
for a partially contained element; `insertNode` splits a text start
and moves only the end of a collapsed range past what it put in;
`surroundContents`, `cloneRange`, `toString`. Ranges and iterators are
live: the DOM primitives (`insertNode`, `detachNode`, `replaceData`,
`splitText`) move every range's points and every iterator's reference
as the standard says, which is what the "ranges under mutations" tests
check. `CharacterData` got `substringData`, `appendData`,
`insertData`, `deleteData`, `replaceData` (offsets in UTF-16 units,
the DOM's), `Text.splitText`, and `Node` got `normalize`,
`isSameNode`, `isEqualNode`. `createEvent` knows the event interface
names (`UIEvents`, `HTMLEvents`, `MouseEvents`, …) and the created
event has `initEvent`, `initUIEvent`, `initCustomEvent`. Collections
answer to names (`document.forms.login`, `form.elements.q`), a frame
whose `src` is a picture or plain text gets a document around it,
`label.htmlFor` reflects `for`, `input.type` is lowercase. A bug the
fast loop found: `Document.walk`'s `next` yields elements only (as the
parser's callers want), so a range's `toString`, `normalize`, tree
order and the surround check walked past every text node — `step`
yields all. Acid3: **73/100 on the host, 43/100 on the target** within
its settle.

**Stage 11l, the Acid3 round (as built, 2026-09-28).** The round that
went down Acid3's failing list. The table DOM: `HTMLTableElement`
(`caption`/`tHead`/`tFoot` read and set, `tBodies`, `rows` in the
standard's order — head, bodies and loose rows, foot — `create*`/
`delete*`, `createTBody`, `insertRow`/`deleteRow` with the index rules
and `IndexSizeError`), `HTMLTableSectionElement`, `HTMLTableRowElement`
(`rowIndex`, `sectionRowIndex`, `cells`, `insertCell`/`deleteCell`)
and `HTMLTableCellElement` (`cellIndex`); `wrap` picks the interface
from the tag through `htmlInterfaceFor`. Forms: an input's `value` is
the **dirty value** — what a script set, kept on the wrapper as a
hidden `__value`, never an attribute (`defaultValue` is the attribute;
`Page.controlValue` gives the page the value a submission should send);
`checked` is likewise state, but state the cascade and the painter must
see, so it lives in the DOM node (`dom.Flags.checked_set/checked`,
`Document.isChecked/setChecked`) and the `checked` attribute is only
the default (`defaultChecked`): `:checked` reads the state and matches
only checkboxes, radios and selected options, the page's own toggling
and its submission read it too. A radio checked unchecks its group
(same name, same form or document); `select.add(option, before)`,
`remove`, `selectedIndex` set, `option.defaultSelected/selected/value/
text/index`; `click()` on a control has the activation behaviour: a
box toggles and fires `change`, a radio checks, a submit button fires
its form's `submit` (then the host's submission). Reflections:
`httpEquiv`, `content`, `alt`, and `data`/`src` resolved against the
document. Frames: an inserted iframe, object, image, link or script
gets a `load` event from the loop's next turn (`pending_loads`, drained
by `runDue`, due at once for `nextDue`) and `frame.src = …` reloads;
`document.open()` on a frame document empties it and gathers what
`write` adds until `close()` parses the text whole and adopts the tree
(`DocumentType` gained `publicId`/`systemId`); a node adopted into
another document keeps its wrapper (`adoptArg` re-points it, so the
script's reference is the adopted node); `<script src="data:…">`
decodes in the bindings. `createElementNS` enforces the standard's
namespace rules (a prefix needs a namespace, `xml:` its own, `xmlns`
and its namespace together) and elements in namespaces beside HTML,
SVG and MathML keep their URI (`dom.Namespace.other`, the node's
`ns_uri`; `prefix`/`localName` split the qualified name). Two SVG
interfaces (`SVGRectElement`'s lengths as `SVGAnimatedLength`,
`SVGTextContentElement.getNumberOfChars`). `img.width/height` come
from the box in the page and, in a frame, from the cascade's lengths.
`sheet.cssRules` is **live** through a Proxy the bindings run at
startup over the getter (the same move as the storages): a list kept
across `insertRule` shows the new rule. Media queries gained `color`
and `monochrome` with their `min-`/`max-` forms and Level 4's rule that
an unknown feature makes its query false, `not` or no `not`, while the
other queries of the comma list still count; a frame's cascade uses
the frame's own viewport — its owner's box in the page, 0×0 when the
page hides it — so `@media (max-width: 1em)` holds in a hidden frame.
`cursor` is a computed property with the CSS3 keywords. *Bugs found:*
the cascade's **ancestor bloom filter** collected every compound left
of a child/descendant combinator as an ancestor with a sticky flag, so
in `#div1 ~ div div + div > div` the `#div1` (a sibling of an ancestor)
was required among the ancestors and the rule never matched an element
the selector matched under `querySelector` — the flag is per compound
now (`A B ~ C` puts A above C; `A ~ B C` does not). `surroundContents`
exempted the range's own boundary nodes from the partial-containment
check and so wrapped a range that started in one comment and ended in
another; only text nodes are exempt. A native firing `change` went
through the page-level entry, which resets to the page's document —
`changeHere` stays in the current one (the same class as `clickHere`).
The host test's `computed` fake gave `block` for everything; it runs
the real cascade over the test document now, which is how Acid3's test
0 (`:last-child` recomputed after a removal) passes on the host, and
one older expectation moved from the fake's answer to the cascade's.
The target reached the host's number only after two more fixes the
drill's new failure list named (the `acid3` drill now asks the page for
the harness's `log` through `web-render`'s `{ eval: SOURCE }`, a third
dump kind — `Dump.eval`, the expression's completion value as text —
so the target's misses are printed, not guessed): the page domain never
handed the bindings its user-agent sheet, so every frame cascade
answered nothing; and the cascades' scratch arenas came from the 16 MB
script-meta heap, whose size classes never return a big block to the
region, so three hundred of them ran it dry (`script: out of memory`
at test 37) — `Host.scratch` now lends the layout region's top, a
stack a native pops before it returns. Acid3: **99/100 on the host,
99/100 on the target** within its settle. The one left, test 80, wants a frame's XHTML scripts to run
in the frame's own global with its parent as `parent` — the engine has
one realm, so frame scripts do not run at all yet — and XML
well-formedness and namespace errors to stop them.

**Real sites with scripts on (as built, 2026-09-28).** The Acid3
number said the DOM's corners were right; this round pointed the
engine at fifteen real front pages and fixed what they hit, on the
host first. `webshot` gained `WEBSHOT_SCRIPTS=1`: the page's scripts
run before layout, as the page domain runs them — the same engine over
the same heap sizes, the bindings' hooks answered from webshot's own
pipeline (a layout on demand for `getBoundingClientRect` and
`getComputedStyle`, scripts and requests from the curl cache) — and
settle on a fake clock; every console line and uncaught error prints
with the script-meta and cell-heap sizes beside it, and
`WEBSHOT_VERBOSE=1` adds a line per compile (functions, instructions,
property sites, positions, with their bytes) and, at the end, the
bookkeeping heap's live bytes by size and by the source line that
asked (a side table keyed by block address, symbolized through the
standard library). An uncaught error now names its throw site —
`script:line:col` and sixty characters of source either side, from the
error's recorded position and the code's kept text — which turned
every "Cannot read properties of undefined" into the member it was.
*What the sweep found, in the order it was fixed.* (1) Five sites ran
the 16 MB bookkeeping heap dry with 6 MB live: `lib/heapalloc` kept
every block in the size class it was born in, so a compile's arena
chunks (1, 2, 4, 8 MB, freed together) sat in their classes while the
next compile's chunk found the region full. The allocator was
rewritten: classes up to 4 KB, exact-sized blocks above that which
coalesce with free neighbours, and a block freed at the top lowers the
top. (2) The compile's transient half — the AST, the analysis, the
tables while they grow — no longer touches that heap at all:
`compiler.Options.scratch` (and `vm.compile_scratch`, for eval and
modules) takes the embedder's scratch, the page's layout stack, and
the code keeps exact-size copies. (3) A rest parameter, or any
parameter bound by a pattern, had no register: the compiler gave one
only to simple parameters, so the binding stayed unresolved, was
looked up by name at run time, and landed on a captured outer binding
of the same name — `function(...e)` beside `const e` — which broke
Apple's memoize helper and read as "is not a function". (4) Wikipedia's
module registry, a thousand keys added one at a time, cost five
megabytes: every shape past eight properties built a lookup table of
all its keys on first use, one per key added. An object past 32
properties keeps its own table now (`dictionary_threshold`), tables
start at 16. (5) Inline caches were 72 bytes at ten thousand sites per
300 KB of source and outweighed the instructions: the second entry
moved out of line (`IcMore`, made when a site sees a second shape),
the epoch to 32 bits — 56 bytes a site. (6) A Map keyed by a
concatenated string hashed a rope by walking units it did not have.
(7) A module's text was held three times (the loader's copy, the
record's, the code's); the record's goes once compiled. (8) Real pages
never collected: the collector runs at safe points only at native
depth zero, and a page's work is all callbacks — jobs, timers,
listeners, module bodies (coroutines) — so GitHub filled its region
with nothing live. `Vm.callRooted` runs a callback from an entry point
that holds no unrooted cell as top-level code does, module bodies
start the same way, and `newobj`/`newarr`/`closure`/`class` are safe
points too, since a bundle's top level is straight-line code that
reaches neither a back jump nor a return. (9) What the scripts asked
for and did not find, answered by a prelude in JavaScript
(`lib/web/script_prelude.zig`, run at a page's start over three
natives — the URL parser, the clock, the current script): `URL` and
`URLSearchParams`, `performance`, `btoa`/`atob`, `TextEncoder`/
`TextDecoder`, `Headers`/`Request`/`Response`, `AbortController`,
`Blob`/`File`/`FormData`, `DOMParser`, `customElements`, the observers
(an intersection observer reports every target visible once, so lazy
pictures load), `crypto`, a `WebSocket` and a `Worker` that never come
up, `Image`/`Audio`/`Option`, `CSS`, `screen`, `DOMMatrix`, the
navigator's and the document's remaining members (`cookie` as an
in-memory jar, `currentScript`, `fonts`), `dataset` (a Proxy over the
`data-*` attributes), `NodeList`/`HTMLCollection` and the element
interfaces the table does not name as aliases, `Element.animate`, an
`Intl` that formats plainly; natively, `HTMLScriptElement`,
`HTMLTemplateElement.content` (the `content` reflection on every
element had shadowed it), `HTMLMetaElement`, import maps
(`<script type="importmap">`, exact and prefix entries) and
`import.meta.url`. (10) The page's script heaps grew to what the sites
need — 16 MB of cells, 32 MB of bookkeeping — which took the page to
108 MB and the chain above it with it (a browser keeps two pages: 240
MB; its session 344; the user's record 312; init 376), and the program
stage to 4 MB since the page image passed 3 MB. *Where it stands:*
Wikipedia (both pages), Python's docs, MDN, lobste.rs, Stack Overflow,
Reddit, Google, Rust, Hacker News, DuckDuckGo run their scripts with no
uncaught error on the host; on the device Wikipedia's article loads in
5.9 s (scripts 0.3 s, pictures 2.9 s), Hacker News in 1.4 s, Python's
docs in 1.6 s (scripts 1.3 s), DuckDuckGo in 4.0 s (31 scripts, 2.5 s,
11.6 MB of script heap), each with no script error. GitHub, the BBC,
the Guardian and Apple still run out of the 32 MB: their bundles cost
about ten bytes of bookkeeping per byte of source — instructions,
property sites, positions, a function record per function, the text
kept for `toString` — and most of those functions never run. *Lessons:*
attribute memory by the caller before slimming anything (the per-site
table found the shapes' tables and the module copies in minutes, where
size histograms only said "many 10 KB blocks"); a throw site in every
error message is worth more than any amount of guessing about which
member a minified bundle wanted; and safe points must sit where a
program allocates, not only where it loops or returns.

**Lazy compilation and a conservative collector (as built,
2026-09-28).** What the real sites asked for next, done the way the
big engines do it. *Functions compile on their first call.* A script's
compile still parses and analyses the whole text — the analysis must
know what every inner function captures — but a plain function, an
arrow, a method or an accessor that is eligible becomes a **stub**: a
code record with what a function object needs before a call (kind,
strictness, name, length, the source span, the module) and no body
(`CodeData.lazy`). Constructors, field initializers, static blocks,
anything with a direct `eval` or `with` in or above it, a function in
a parameter default (the runtime chain there holds the body's
environment, which the static scopes do not), an arrow that says
`super`, and a function the source calls on the spot (`(function
() {…})()`, `.call(this)`) compile with their script. The first call —
`pushFrame`, or a generator's start — runs `compiler.compileLazy`: the
stub's text is parsed again from its start (a declaration through the
declaration grammar, so `function* yield() {}` still parses; a method
from its parameter list, `params_start`), analysed as code whose outer
names resolve against the closure's *runtime* environment chain the
way eval code resolves its caller's, and emitted into the stub's own
record in place, so every closure of the function shares the result.
The runtime chain answers three ways now (`resolveRuntime`): a slot,
absent (a global, as the eager compile would have said, not a dynamic
lookup), or unknown (a `with` or an eval'd environment: dynamic); an
import slot reads through its cell (`ScopeInfo.imports`), a named
function expression's own name is recognised by its scope's shape (one
const, non-lexical binding: assignment to it is silent in sloppy code),
and the names compare as atoms, since a Latin-1 read of them lost every
`#℘` (892 test262 files, before the fix). An arrow's `this` is the
chain's captured one or the global. `TEST262_EAGER=1` and `JS_EAGER=1`
compile everything up front, for bisecting. Ten to fifteen thousand
functions per site stay stubs; the fraction that runs is compiled
again on call, one to five megabytes of source per site. *The
collector reads the native stack.* Safe points ran only at native
depth zero, and `callRooted` covered the page's own entry points, but
a native such as `forEach` calling module factories in a loop still
ran without a collection until the region was gone. The heap now keeps
one bit per sixteen bytes saying where a cell starts (`cell_map`),
spills the callee-saved registers into a local (`spillRegisters`, on
both ports), and scans every word from the collector's frame up to the
frame that made the VM (`stack_hi`, set in `Vm.initWith`): a word that
is a cell's address, or points into a small cell (a Zig local may
hold a function's data with the object itself dead in a register),
keeps the cell. Safe points therefore fire at any depth, and `alloc`
collects once when the region is gone and tries again (`rescue`),
which is safe for the same reason. Under `TEST262_GC_STRESS` the
scanned collector passes what the exact one did. Two heap policies
changed with it: the low-room rule counts bytes taken from the top
since the last collection (a free-list reuse costs no room) and
collects once half of what is left has gone — the old rule collected
at every safe point once the top passed seven eighths, which the top
never recrosses, and GitHub spent 24 s in collections — and a dead
large cell (an array's outgrown store, a flattened string) is used
again by the next large request that fits, where before it was gone
for good and the script drill's bench ran an 8 MB heap out. *Where it
stands:* on the host, the Guardian runs its 17 scripts clean (6.7 MB of
bookkeeping, 17 MB before), DuckDuckGo 7.8 MB (11.5), MDN 3.8 (5.4),
Wikipedia's article 2.9 (3.5); GitHub runs to the end with two errors
of its own scripts' making (30 MB, twelve thousand stubs); the BBC and
Apple sit at the 32 MB edge and still run out. test262 is unchanged:
language 22,724 of 23,726, built-ins 18,059 of 23,821. *What the
bookkeeping heap holds now* is the runtime's data rather than code:
objects' out-of-line property slots and tables, then stubs (256 bytes
each, a slimmer record would halve that), then the scripts' text kept
for `toString` and for compiling the stubs.

**On the device, and what an old disk taught (as built, 2026-09-28).**
The lazy engine went to the target next, through `tools/guidrive.py`
against a headless `run-gui` (QEMU with `-display none`, QMP on a
port, the serial log in a file): sign in, open Web, type a URL, wait
for the page domain's `loaded` line. *What the first pass found.*
DuckDuckGo died with "out of memory compiling": the compile's scratch
was a standard arena on the page's layout stack, whose chunks double
(1, 2, 4, 8 MB — three times the peak) and whose chunk list, kept on
the same stack *above* the chunks, stopped the stack taking them back
in order. `lib/js/scratch.zig` replaced it: fixed 512 KB chunks
(`compiler.scratch_chunk`; a stub's compile takes eight bytes per
source byte, 16 KB at least), an intrusive header per chunk so a
stack child returns them newest-first, grow-in-place for the last
allocation — and then the scratch left the page region altogether:
`Page.runSource`, eval and handler attributes compile with no
`scratch`, so the chunks come from the script's bookkeeping heap,
which gives fixed-size blocks back whole. The Guardian, which the
first sweep never reached, loaded in 41 s — and `WEBSHOT_PAGE=1`,
taught to attribute the layout arena by allocating site (the same
side table the bookkeeping heap uses), put its layout at 167 MB on
the host: 662,518 dead fragments (every `resetLines` of a re-laid box
left its old fragments in the arena), a quarter of a million
transient lists (the items, pending floats and open-stack of each
inline layout; flex lines; measurement passes; `spanFragments`'s
seen-list), and `moveBox` duplicating a box's child list per move
(41,670 times). The layout keeps a 2 MB scratch stack now
(`Layout.scratch_fba`, mark and release around each inline layout,
flex layout, measurement and span walk, falling back to the arena
when a pass outgrows it and counting how often), `resetLines` marks
the subtree's fragments dead and truncates the fragment store when
they are the tail — or compacts it (`compactFragments`: every line's
`first_frag` rewritten by a prefix count of the dead) once dead ones
are past half of a store over 4,096 — and `moveBox` walks the child
list in place. The Guardian's layout is 6 MB, Wikipedia's article 9
(13.5 before), GitHub's 3.8. `HTMLLinkElement` landed (`href`
resolved, `rel`, `as`, `media`, `crossOrigin`, `integrity`,
`disabled`) for GitHub's favicon script, and a script's out-of-memory
error now names which heap is full. *Where it stands on the device:*
Wikipedia's article in 6.3 s (scripts 0.3 s), DuckDuckGo 4.6 s (31
scripts, 3.1 s), the Guardian 41 s (scripts 15.3 s, layout 10.6 s,
pictures 12.8 s; document 17 MB, layout 15 MB of 40), GitHub 24 s
(scripts 6.7 s; document 19 MB) with one script out of memory — the
document arena never frees, which is the page region's next lever.
*The old disk.* Then the desktop booted on the disk `run-gui` had kept
since the eleventh, and the Web window's Go did nothing: the log had
the action and the field re-rendered, and no page. Two runs' logs
differed in one line — the old disk's window laid out no page leaf —
and the leaf's host had refused it with the one message every failure
of its setup shared, "the webpage image is not in the store". Named,
the refusal was a manifest that did not parse; sized, it was 0 bytes;
and the store, asked to say what it did each boot, said 52 writes had
failed with 0 of 64 MB free. The chain: `img/` is content-addressed
and nothing ever removed an image, so a disk reused across builds
kept every build's 46; when it filled, the new build's images could
not be written, and a manifest rewrite — truncate in place, then
write — left the truncation. Four things changed. Init prunes the
store *before* installing (the digests this build names are computed
first; anything else 32-hex under `img/`, and any `.new` a
replacement left behind, goes), replaces a manifest by writing beside
it and renaming over it and only when its text changed, and logs one
line per boot — images installed, stale removed, manifests rewritten,
writes failed, MB free (a changed program on a kept disk: 1, 1, 1, 0).
The page host names which step refused. A directory listing's bound
went from 2 KB to 24 KB (`shared.fs_list_max`): the store's own
listing had not fit for weeks. And the filesystem: the delete that
should have freed the disk was refused with `no_space`, because
`dirRemove` zeroes its entry through the gated `writeObj`, and the
gate — the free total against a 96-block reserve — had let the
reserve go: every write in a txg passed it with the *same* free count,
since the overlay allocates at commit, so a burst promised more than
the disk had and the commit took it all. `hasRoom` now subtracts what
the txg has promised (`pendingBlocks`: dirty data blocks and dnode
leaves), the reserve is 160 (a txg's metadata over the promised
data), and removal goes through the ungated write — a full volume
takes a delete, commits it, and takes writes again, which a host test
proves by filling one. The disk that was at zero cannot be recovered
(a delete needs a commit; a commit needs blocks); `run-gui` makes a
fresh one when none exists. *And the gate.* The browser drill failed
once under three drills at once: the second tab's URL arrived empty
because the window was busy for 700 ms after opening the tab, the
click on its field waited in the compositor's per-surface queue, and
the letters typed after it — held in the key ring — were delivered
first when the window parked. Keys for a busy surface join that
surface's queue now (`PendEv` is a key or a pointer event; the queue
holds 64), behind the pointer events that preceded them. *Lessons:*
name a refusal at the point it happens — a catch-all message cost the
first hour and three theories, and the named chain took ten minutes;
a copy-on-write filesystem's reserve must count what is promised, not
only what is free, or it is no reserve; a content-addressed store
needs a collector from its first day; and a queue per input device is
two orders, so a busy client sees one.

**The 32 MB edge: bookkeeping pressure, a loop, and the preparse (as
built, 2026-09-28).** The BBC and Apple, the two front pages still
running out of the 32 MB bookkeeping heap, were the next mandate, and
webshot's census — taught to capture four frames per allocation site,
since the nearest was the standard library's own `rawAlloc` — named
the first thing at once: 12 MB of the BBC's 32 were regular
expressions' programs, thousands of them, each with its parse tree,
alive because nothing had asked the collector to run. The cell heap
was a fifth used; the collector's only triggers were the cell heap's,
and what a dead object owns in the bookkeeping heap — its property
slots and tables, a RegExp's program — comes back only when it is
collected. *Bookkeeping pressure collects now:* `Vm.meta` is the
embedder's allocator counted (`Heap.counted`), every byte the runtime
takes through it adds to `foreign_since`, and past a stride (an eighth
of the heap: `Limits.meta_stride`) the next safe point collects. A
compile holds the collector off meanwhile (`Heap.hold`): the code cells
it has made sit in scratch lists the stack scan does not read, which
the exhaustion rescue had been able to hit all along. *The loop.* With
the BBC no longer dying of memory it ran forever, and the page host has
no budget; webshot got one (`WEBSHOT_STEPS`, 300 million), the
`RangeError` it throws could not be described past the budget (the
description runs code), and the VM got `on_budget`, a hook the page
host uses to log the frames innermost first. They named axios's
`toFlatObject`, whose prototype walk `e = !1 !== r && k(e)` never
reached `Object.prototype` — because the compiler put the assignment's
value straight into the local's register, so the staged `&&` wrote
`true` there before `k(e)` read it, and the walk climbed
`Boolean.prototype` for ever. An assignment whose value mentions the
local it assigns now goes through a temporary (the declaration path
already checked; the assignment path did not). *The preparse.* Apple's
466 KB analytics bundle still would not compile: its tree took 14 MB of
scratch (118,000 nodes of 80 bytes: 33 bytes of tree per byte of
source), and the heap, fragmented by then into free runs of a few KB,
had no 512 KB chunk to give with 17 MB free. The parser now does what
the big engines do: a function that will compile on its first call is
parsed, summarised, and dropped. The summary is the scope analysis run
over the function alone under a root that declares nothing
(`scope.Summary`): every name that resolves nowhere is one the body
reaches for, and the enclosing analysis resolves those from the
function's scope as the references would have, marking captures; the
flags say whether it used `this`, `super` or `new.target` (an arrow's
belong to its enclosing method). The tree goes back to the chunk arena
by a mark taken before the body (`ChunkArena.mark`/`reset`) — before
the `}` is passed, since the token after it is lexed into the arena —
and what the lexer cooked (a private name's `#`, an escaped
identifier) is copied out from under the reset and back in after it,
the class's list of referenced private names living outside the arena
for the same reason. Kept: the outermost function of a lazy compile,
class parts, a function called on the spot (the source after it says,
as the compiler's rule did), one with `eval` or `with` in it, an arrow
that says `super`; and a dropped body the compiler wants after all — a
function in a parameter default, a dynamic ancestor — is parsed again
from its source under the scope it was analysed in (`Compiler.reparse`;
the first version analysed it under the emitter's current scope, the
body's, and twenty test262 files found the parameter default's function
reading the body's `var x`). The analytics bundle compiles in 2 MB of
scratch; the locale switcher's 7 MB became 512 KB. Two more limits
showed then: the heap's flat list of every cell needed a 915 KB
contiguous block the fragmented heap could not give, so the cell heap
read as full with ten megabytes free — the sweep walks the region now,
cells end to end each saying its size, and the list is gone — and the
compile's chunks are 64 KB, small enough to find room in a heap that
has been in use a while. *Where it stands on the host:* the BBC runs
its 54 scripts in 394 ms with one error of the site's own (a style
target its bootstrap cannot find), 26 MB of bookkeeping live, 19,130
bodies dropped; Apple runs its 13 in 249 ms with two of its own, 16 MB
live, 12,171 dropped. test262 is unchanged: language 22,724 of 23,726,
built-ins 18,059 of 23,821. *GitHub, further along.* With the two edge
sites running, GitHub — which had stopped at its eighth script on the
committed tree too, of bookkeeping — now runs that script far enough to
fill the cell heap: 16.3 MB of live cells, real ones (the census with
the stack scan off crashes, as it should; the region walk counts only
marked cells). The page's cell heap is 24 MB now (webshot's default
with it), the page 116 MB, and the chain above it eight more at each
step: browser and `webpagecli` 256, session managers 360, the users'
records 328, init 392, root 400. Three smaller things from the same
log: the page host's `EventTarget` methods take a missing receiver as
the window (a bare `addEventListener(...)`, or a patched method's
`t.call(this, …)` from one — a [Global] interface's operations do; the
error had read "Illegal invocation" since the first real sites), each
"Illegal invocation" names the receiver it wanted, the prelude's
`AbortSignal` is a native `EventTarget` re-pointed at its prototype,
and a rescue that found nothing to free does not run again until 64 KB
has been allocated since — a full heap ran a whole collection per
refused allocation and GitHub spent five minutes in them. GitHub now
reaches 17.6 MB of cells and fills the 32 MB bookkeeping heap instead;
its census says where the next levers are: module sources held twice
(the record's copy and the code's, 6 MB), property tables and slots
(6 MB), the code of 1,495 lazily compiled functions (4 MB), regular
expressions (2 MB). *On the device* (a fresh disk, the headless
desktop): Apple's front page loads in 17.0 s (scripts 13.0 s; 13
scripts, one error of its own, 14 MB of script heap), GitHub in 42.6 s
(scripts 24.7 s, layout 5.2 s, pictures 7.3 s; its eight scripts run,
the bookkeeping heap full at 32 MB as on the host), Wikipedia's article
in 4.8 s (scripts 0.9 s). The BBC crashes, and the log says exactly
how: the page domain now logs each script fetched with the document
arena's fill beside it, and the arena stood at 4.6 MB after the last of
34 fetches, then at 40.9 MB ten seconds later when the next script
asked — the ten seconds the site's runtime ran with real-time timers,
the node count flat at 2,171. A periodic DOM update fills an arena
that never frees; the host never sees it because its clock is fake and
settles in fourteen ticks. That is the document arena's next lever,
named and measured (a fetched body's list now gives back its slack —
up to as much again, for the page's life — which was the smaller
half of the same picture). *Lessons:* a collector must feel every heap it
frees into, not only the one it allocates from; an execution budget
with a frame dump is the tool that turns "it hangs" into a line number;
a sound summary of a dropped body is exactly the analysis already
written, run once more under an empty root; and every refusal message
should say what it wanted.

**A document store that frees (as built, 2026-09-28).** The BBC's
crash on the device, with the arena at 40 MB and the node count flat,
got a census of its own: the page domain now counts the document
arena's allocations by the return address that asked and by size, and
prints the top sites when the arena runs out; `objdump -d -l` on the
page image names them. Two sites held 34 MB in 1,400 blocks of 25 to
50 KB: `Document.createText` and `script.rewriteSheet` — a CSS-in-JS
library inserting rules into one `<style>` element 1,382 times in ten
seconds, each insert rewriting the whole sheet text into the arena
twice. *The document arena is a heap now.* `lib/heapalloc` over the
region's lower part (`doc_heap`), the layout stack still growing down
from the top and the two meeting where they meet (`setHi` keeps the
heap's end at the stack's bottom): a text set again, an attribute list
regrown, a fetched script compiled (`Host.release`: the code keeps its
own copy) give their bytes back, and the sheet rewrite fills its one
text node in place. *And it reclaims.* A wrapper was a root for as long
as the page lived, so every node a script ever touched stayed; now a
wrapper is a root while its node is in the page's tree, and a detached
node's wrapper lives only as long as a script holds it — the collector
frees it, and a `.dom` finalizer (`Vm.dom_finalizer`) drops the map
entry. Between tasks, once the document heap has grown past a mark
(8 MB, then twice what stayed live), the page domain calls
`Page.reclaim`: a collection first, then a mark of the main document's
nodes — everything under the document node, the whole detached tree of
every node a live DOM-backed object names (a wrapper, a style, a class
list, a sheet, a traversal; found by walking the cell heap for `.dom`
objects), the current script, observers' targets, and what the host
holds (its focus, a pressed control: `Host.roots`) — and a sweep
(`Document.sweep`) that gives an unmarked node's text and attribute
lists back, frees its strings when the node owns them
(`Flags.owns_strings`: a node a script made, adopted from a fragment
parse or cloned owns its name, attribute names and values and
namespace URI; a parser's node shares its strings with the token stream
and static names, and keeps them), puts the slot on a free list `add`
draws from first, and tells the host (`Host.swept`: a decoded picture
by that id goes). Three tests in `script.zig` hold it: 300 rewrites of
a div reclaim 590 nodes while a subtree a script holds, an in-tree
expando and a listener survive, and the slots are reused; and the
`webpage` drill's new fixture (`churn.html`, 200 renders of a thousand
nodes on a 1 ms interval, the drill client granting the page's wakes)
lives through twenty megabytes, the log showing each reclaim return
to the same 4,232 KB and 22,032 slots. *What it took to get there:*
the clone path shared string slices between an original and its copy,
which the sweep would have freed under one of them (clones own copies
now); the first mark used the tree walker's element-only `next` and
missed every text node and the root of a held subtree; the drill's
timers never ran, because a page asks its host for a wake and the drill
client never granted one (`tickWakes`, as the desktop's host does); and
a log line that formatted the heap's report into a slice of the buffer
it printed into met `@memcpy`'s alias check. *Where it stands:* the BBC
loads on the device in 21.7 s, all 54 scripts, the document heap at
5 MB where the arena had overflowed 40. *Lessons:* a census by return
address, symbolized after the fact, finds a device-only fill in one
run; a wrapper's lifetime is its node's tree membership or a script's
reference, never the page's; and string ownership must be a bit on the
record, not a convention.

**Packed sources (as built, 2026-09-28).** GitHub's census had 6 MB of
module text in the bookkeeping heap: the text a script's code keeps for
`Function.prototype.toString` and for compiling its stubs on first
call. `bytecode.Source` keeps a text of 16 KB or more packed now — LZ4
(`lib/lz4`, mossfs's) in 16 KB blocks, a block that would not shrink
stored raw and marked so — and hands it out by the span asked for. A
lazy compile gets a `view`: the blocks from the one holding the
function's start through the one holding its end and a kilobyte after
(the token after the closing brace, the source right after it that says
whether it is called on the spot), unpacked into the compile's scratch,
and returned to the parser as a slice of the full length whose pointer
is the buffer's less the first block's offset — so every position in
the tree, the code and the errors stays absolute, and nothing is read
outside the unpacked run: `Parser.initAt` starts the lexer at the
function without the hashbang look at byte zero. `toString` copies its
span (`slice`); an error's snippet reads through a block-sized stack
buffer (`read`); line and column stream the blocks up to the position
(`lineCol`). The compiler carries the plain text it is compiling
(`Compiler.text`: the script's, or the unpacked span's) for its own
looks at the source. A small text stays plain and answers the same
calls. Minified code packs about two to one in 16 KB blocks (GitHub's
module text 6 MB to 3.4); the unpacking costs a lazy compile one or two
blocks. *And the shape tables.* The other 6 MB of GitHub's census were
the object model's lookup tables — 8,220 of them, one per shape past
sixteen properties on its first lookup. An object built one property at
a time passes through one shape per property, each looked up once on
the way (the next assignment asks whether the key exists), and every
one of those intermediate shapes built a table it never used again. A
shape counts the lookups it answers by walking its chain and builds its
table on the fourth (`Shape.lookups`, `object.table_after`); the tables
left GitHub's top sites, and its eight scripts run with 2.9 MB of
bookkeeping to spare where the heap was full. *Lessons:* absolute
positions survive a partial buffer when the slice's pointer carries the
offset; the alternative — a base offset in every position — touches
every line of the parser; and a cache built on first use is built for
every shape on the road to the one that is used.

**Realms, and the frames that run (as built, 2026-09-28).** The engine
had one realm: one set of intrinsics, one global, and a frame's
document got a plain object standing in for a window and never ran a
script — Acid3's test 80, and every embedded iframe. *The engine.* A
realm (§9.3) is a record now (`vm.Realm`: the intrinsics, the global,
the global lexical record and its epoch), the VM keeps the *current*
realm's in the fields it always had — the hundreds of natives that read
`vm.intrinsics.x` read the current realm's — and `switchRealm` swaps
them (`stashRealm` writes the live state back to the record it belongs
to, then loads the other's). A function records the realm it was made
in (`FunctionData.realm`, null for "the current one"), and a frame
records the caller's (`Frame.realm`): `pushFrame` switches to the
callee's, `popFrame` restores the caller's, the two native call paths
switch around the native, and a resumed coroutine's frame does the
same. `createRealm` builds a second set of intrinsics into the live
fields (`realm.createIntrinsics`, split from the shared atoms and
well-known symbols) and hands the record back; `globalOf(r)` answers
with the live global for the current realm, whose record is stale until
a switch. The collector traces the live state and every other realm's
record. *The page.* A frame's document gets a realm of its own
(`Page.realmFor`): its interface prototypes and constructors in a table
of its own (`Ifaces`; `protosOf`/`ctorsOf` pick the current document's,
the page's document keeping the page's arrays), the window installed on
the fresh global with `parent` the owner document's window, `top` the
page's and `frameElement` the frame, then the document's scripts run
there (`runScriptsIn`), and `contentWindow`, `defaultView` and
`frames[i]` answer with the realm's global. A script in a frame that
calls `parent.notify(...)` calls into the page's realm and back. And
an XHTML frame is held to XML's rules by a small well-formedness check
(`xmlWellFormed`: tags balance and nest, attributes are quoted,
entities are named or numeric, comments and CDATA sections close): a
document that is not well-formed shows an error page and runs nothing,
and one whose root is not in the XHTML namespace is not HTML, so its
`<script>` is not a script — test 80's other two thirds. *Acid3 is
100/100 on the host.* *Found on the way:* a realm's record is written
only on a switch, so reading `realms[0].global` before any switch read
garbage (`defaultView` was undefined for a moment); the intrinsics
tracer had to keep tracing the shared atoms and symbols; a coroutine's
resumed frame needed its realm too; and the host tests' 8 MB cell heap
could not hold Acid3's six frame realms (24 MB now, the page's size).
*Residuals:* a frame realm lives for the page (a realm's global is a
root); a frame's `location` is only its `href`; the HTML tree builder
still builds an XHTML document.

**Stage 12, a page on another node (as built, 2026-10-06).** The
fabric decided the shape before a line was written: a remote channel
carries four words and one attached buffer of at most eight pages,
shipped as a byte diff against a shadow each way per call; shared
memory never crosses; a forwarded call parked past three seconds fails
and drops the peer link; channel caps cross but a remote spawn makes
its child a *server* under an 8 MB manifest, and a page is a *client*
that needs 116. So the page is spawned on its node by a durable native
service there, `webnode` (`user/webnode.zig`, reached by `dial NODE
"webnode"` through that node's init like the file browser's `browse`),
which embeds the ordinary host (`webhost.Host`) in a *relay mode*
(`Host.relay`): the page's buffers are local, its `next` parks there,
its fonts are the node's own, but an `open`, a `read` or a `storage`
call is held (`Page.pending`, the reply token kept) and recorded for
the window, and an event is recorded too (`Page.out`, a 16 KB FIFO of
records), a `commit` becoming damage (`Page.dmg`) and a `dumped` event
holding the page's call until the text has streamed. The window dials,
says `hello` with its session buffer (the fabric makes the twin and
hands it to the relay with that call: `relayAttach` maps it and mints
the page's key), and *polls*: `pump` carries the queued commands and
the broker's answers down in the buffer and brings the page's records
up (`relayPump` = `relayApply` then `relayDrain`), with `more` when the
buffer filled first; nothing ever parks, and an idle window asks every
30 ms. The protocol is `shared/web.zig`'s `RelayReq`/`RelayResp` and
the `Rec` records with a writer and reader both ends share (`shrink`
for a chunk whose length is known only after the broker read into it).
Pixels: the page commits its whole viewport, so the relay keeps a
shadow of the frame the window last got and ships runs of rows that
differ (`relayDrain`, step 3), each run gathered and LZ4-packed into
the room left — halving the run until it fits, raw when a single row
packs worse than it is — and the window decodes into its own pixel
buffer and bumps the page's commit count. The first frame of a 938×520
fixture crossed in two polls, 45 KB of 1.95 MB. On the window's side a
remote page is a `Page` with `remote` set (`spawnRemote`): the same
queue and `send`, the same `resize` (a fresh local buffer and a queued
command), the same `destroy` (a `bye`, under the lock throughout). One
pump thread per host (`pumpMain`, on a 256 KB stack of the host's own,
since the broker's TLS handshakes run on it) polls every remote page in
turn: `packCommand` turns the queue into records, the owed `Feed` goes
first, a `read` the page asked for is answered by `brokerRead` straight
into the record, the call is made with the lock released, and what came
back is played by `remoteRecord` — `open` through `brokerOpenFrom`
(under the lock, as the serving thread brokers), `storage` through
`storageOp` (the page's path and the relay's now share it), pixels into
the buffer. Events were the lesson of the first run: the pump cannot
call the host's channel as the page would — the kernel answers
`self_call` to a call on a channel the caller's own domain serves — so
it notes the event on the record under the lock and posts it
(`postEvent`), ringing a notification bound to the serving thread,
whose `recvMsg` returns `interrupted` and `step` hands the posted event
over exactly as a local page's (`takePosted` first, every step). A
relay whose window stops polling destroys the page after 15 s
(`relayStale`, a clock thread in `webnode`); a window whose relay stops
answering marks the page dead and the host program hears a death. The
GUI side is small: the `page` leaf's `node:` (a leaf whose node changed
gets a fresh page there, `guipage.slotFor`), `page-info`'s `node`, and
the Web app's "Render on" list in the Site panel over `net-rows`, with
the policy's `render:` as the default. The `webfab` drill is the proof
the roadmap asked for, with a twist that proves the broker stayed home:
node 2 serves the fixtures on its own stack, and the page on node 2
reaches them only through node 1's broker across the hub. What the
run found beyond the self-call: the boot-watch worker is in the one
kernel both nodes boot, so a two-node drill's hang deadline covers the
whole drive (`systemDrillWithin("webfab", 240)`); an `echo` in a GUI's
`update` is not a log line; a list must be tall enough for its second
row before a drill can click it. And the full gate found the first
cut's cost: the relay FIFOs, the LZ4 scratch and the pump's stack were
statics of the host, two hosts live in every mshrun, and the image
grew from 7.3 to 8.3 MB — past the 8 MB a script unit and the fabric's
remote stage spawn under, so seven unrelated drills failed on
`QuotaExceeded`. They are mapped on demand now (`mapPages`: when a
window attaches to a relay's page, when a host first hosts a remote
page), and an mshrun that does neither pays 77 KB. Residuals are in
ROADMAP's stage 12 entry.

**Stage 12, the exit node (as built, 2026-10-06).** The symmetric
half: `webexit` (`user/webexit.zig`) is a durable service dialed by
name that holds a node's network view and trust roots and brokers for
windows elsewhere, so a tab browses through a peer. The window's side is
one field: a broker `Client` with `exit` set routes `brokerOpenFrom`,
`brokerRead` and `brokerCancel` to the exit (`setExit` dials, attaches
a session buffer and says `hello`; a page's `destroy` says `bye`), and
nothing above the broker knows — the page, the relay of a remote page,
a script's `moss:net` all fetch as before. The fabric's call limit
shaped the protocol as it shaped the relay's: a fetch stalls for
seconds and a remote call held that long drops the peer link, so the
exit's `open` and `read` *start* the work on the client's worker
thread (one per client, a deep stack for the TLS handshake) and answer
`pending`; the window polls every 10 ms for `opened`, `refused` or
`chunk`, up to 20 s, and the texts and bytes ride the session buffer
(the request's URL, body and origin down; the final URL and content
type, or a chunk, up). The workers broker one at a time under the
host's lock, where the broker's scratch lives. A client whose window
stops asking for 20 s is dropped by the exit's clock. The `webexit`
drill is the proof with a twist that proves the route: node 2 serves
the fixtures on its own loopback as `www.moss.test`, a name node 1's
resolver answers with *its* loopback, where nothing listens — the tab's
direct load fails, and through node 2's exit it loads (105 ms). The GUI
is the "Fetch via" list beside "Render on" in the Site panel, both
stacked and two rows tall: two lists in a `row` were laid out where
their logged geometry was not, and a panel that outgrew the window
(sized once, at creation) put its last rows past the body's clip, where
a click is refused — the second list's rows sat 19 px short of the
window's bottom and took nothing. The exit is a trusted proxy by
construction: it does the TLS handshake with its own roots and the
window takes its word, which is what a unit file on that node means.

**Stage 9, fixed positioning and Acid2 (as built, 2026-10-07).** Fixed
boxes: the containing block is the root (`containingBlockFor`), whose
height is the viewport's for an absolute, so a fixed box is laid out in
viewport coordinates and `Layout.has_fixed` is set; the painter paints
every positioned box from the global list through `paintPositioned`,
which drops the scroll for a fixed subtree (`layout.inFixed`); the hit
test takes the scroll and tests a fixed subtree against the viewport;
and the page host repaints the viewport whole on a scroll when a fixed
box exists, since its rows no longer move rigidly. `background-attachment`
is a property now, and a layer's positioning area (`Painter.Area`) is
the viewport for `fixed` — the tiles start from the viewport's origin
and the gradient's geometry is the viewport's — painted inside the box
as before. An `<object>` is replaced only once its picture decoded
(`isReplaced` asks the host's images; the page host fetches an object's
`data` as it does an `img`'s `src`), and falls back to its content
otherwise, which Acid2's nested objects rely on. The harness grew
`renderForTestWith` (pictures through `TestImages`, which decodes `data:`
URLs; `scroll_to` an id, whole pixels) and the Acid2 test, which prints
the differing pixel count and writes both renders as PPMs under zig-out
when they differ — the loop that found every item below, with the
reference's pixels as the spec. The paint order became CSS 2.1 Appendix
E's (`paintFlow` in three phases per stacking box: block backgrounds,
floats, inline content; a control or a picture is atomic at the
backgrounds phase). Layout: `max-height` before `min-height`; margins
collapsing through an empty block carry its descendants' collapsed
bottoms (`collapsedBottom` after `positionEmptyBlock`), a percentage
height against an auto-height parent is auto for collapsing
(`heightIsAuto`), and clearance follows §9.5.2 — the hypothetical border
edge with every margin collapsed is held against the floats, and the
box's own top margin is spent inside the clearance, which may be
negative; `Box.rel_dx/rel_dy` record what relative positioning and
`transform` moved, and the flow's cursor ignores them; a float's
shrink-to-fit width subtracts its own extras from the border-box
preferred widths (the absolute path already did); an empty block
places its floats by its own width. Style: a `data:` stylesheet link
decodes without a loader; a second colour in a `background` layer makes
the declaration invalid; transparent borders paint nothing; and
`css.serializeIdent` escapes identifiers when a prelude becomes text
again — `\.parser` is a type selector named `.parser`, `second\ two` one
attribute value, and `m\argin` (a hex escape, U+000A) an unknown
property, which is what Acid2's parser line checks. Seven reftests
vendor the fixes; Acid2 itself is fetched.

**Stage 9, sticky, scroll containers and the positioned layer (as
built, 2026-10-07).** Layout leaves a sticky box where the flow put it
(`relative` alone moves at layout now) and sets `Layout.has_sticky`;
`stickyOffset(l, id, scroll_y)` is the offset of the moment: the
scrollport is the viewport or the nearest scroll container ancestor
(`isScrollContainer`: `overflow-y` scroll or auto, not the root), the
box is held at its `top` inset of it, no further than its containing
block's content bottom leaves room for its margin box, and `bottom`
symmetrically; `flowOffset` sums a box's and its ancestors' sticky
offsets less the scroll of every container above, which the hit test
subtracts beside the fixed subtree's scroll. A container's offset is
`Box.scroll_top`: the page host keeps them by node (`Page.scrolls`, a
small table) and sets them on the boxes after every layout, clamped to
`scrollMax` — the scrollable extent (`scrollExtent`, the lowest
descendant box, fixed ones aside) past the padding box; the wheel
(`scrollWheel`) walks up from the element under the pointer's last
position and the innermost container that can still move takes it, the
page scrolls otherwise; a script's `scrollTop` goes through the new
`element_scroll` host hook. The painter paints a box's content as a
unit (`paintContent`): the positioned layer collected first
(`collectLayer`: relatively positioned and sticky block-level boxes of
the unit's flow, not entering a float, a clipping box or another
positioned box, plus the absolutes the unit clips — `clipAncestor`, the
first overflow box between an absolute and its containing block — or
every unclipped one for the root), sorted by z-index then box id (build
order is tree order), the negative ones painted before the flow's three
phases and the rest after, the scroll offset applied to all of it, and
a 6px thumb for a scroll container. The global absolutes loop is gone:
`paintWith` paints the root. A clipping box in the flow paints its whole
content at the backgrounds phase (nothing of it can interleave with its
surroundings). `scrollBy` repaints whole when a sticky box exists, as
for a fixed one. Residuals are in ROADMAP's stage 9 entry: one offset
axis in the painter, so containers scroll vertically only.

**Stage 9, layers: transforms, opacity and clip paths (as built,
2026-10-07).** The painter gained an x offset: `Painter.dx` is what the
canvas's left edge is in document x, subtracted wherever a document x
becomes a canvas x (fills, clips, text, pictures, gradients, controls,
tints), the twin of `scroll` for y — so a painter can target a buffer
that starts anywhere, which is what a layer needs and what horizontal
scrolling will need. A layer box (`layout.isLayerBox`: opacity in (0,
1), a transform beyond translations, a clip shape) paints through
`paintLayered`: the subtree's bounds (`paintBounds`, every descendant
box's border box) are mapped through the box's affine (`transformOf`:
the functions in order about `transform-origin`, CSS's matrix
convention), clamped to the canvas's clip, and mapped back through the
inverse to the part of the source that matters; that part is painted
twice into scratch buffers (`Options.scratch`), over black and over
white, with a copy of the painter whose canvas is the layer, whose
`dx`/`scroll` place the layer's origin and whose `layer_root` is the
box (so its own `paintBox` paints plainly); the alpha of a pixel is one
minus the mean channel difference, its colour the black render divided
by it; and each destination pixel is mapped back, sampled at the
nearest layer pixel, tested against the clip shape in document
coordinates (`clipInside`: inset with a radius, circle, ellipse, polygon
by even-odd crossings), and blended with the alpha times the opacity.
Nearest sampling is deliberate for now: integer scales and quarter turns
are pixel-exact, which the reftests rely on. A layer box is a stacking
context in the positioned-layer sense: `collectLayer` lists it, the
flow phases skip it, `clipAncestor` gives it every absolutely
positioned descendant (past the containing block too), and its own
`paintContent` collects them. Style: `Computed.transform_fns` is the
function list (`TransformFn`) when any function is not a translation,
else empty with `translate` the sum as before (`transformOf` in
style.zig replaces `translationOf`); `transform_origin`; `clip_path`
(`ClipPath`). The page host hands the painter its picture scratch as
the layers' memory (`paintOpts`), reset per paint; a layer over a
million pixels paints plainly.

**Stage 9, transitions, animations and `:hover` (as built,
2026-10-07).** The document carries interaction state (`hovered`,
`active`, `focused`); `:hover` and `:active` match the chain from that
element up, `:focus` the element, `:focus-within` its chain; a sheet
whose selectors use any of them is `interactive`, and the page host
restyles on a pointer move that changes the element under it (or a
press) only then. The cascade gained `transition-property/-duration/
-delay/-timing-function` as lists and `animation-*` for one animation,
both with shorthands parsed by what each token can be (a time is the
duration then the delay, a timing name or function the timing, the rest
the property or the name), `TimingFn.at` (Bézier by bisection on x),
`@keyframes` into `Sheet.keyframes` (offsets from `from`/`to`/percent
lists, each block's declarations expanded as a rule's), `interpolate`
(a fresh `Computed` whose interpolable fields are lerped, discrete ones
switched at the half, a transform list lerped function by function when
the shapes match) and `applyKeyframe` (a frame's declarations over a
base). `lib/web/animate.zig` is the engine, pure and tested on the host
with the real cascade: `snapshot` copies the computed style of every
element with a transition before the arena goes; `onRestyle` holds the
cascade's new values against the snapshot per transitionable property
and starts a transition from the old value — from the value a running
one shows, retargeted — and starts or stops an animation by the
element's `animation-name`; `apply` writes the moment's values into the
styles, each a fresh `Computed` in the frame's arena, and says whether
anything still runs. Ends are kept in fixed slots as full `Computed`
copies (a transition's ends outlive the restyle that made them). The
page host owns the clock: `scheduleWake` asks for a wake 16 ms out while
anything runs, `tick` restyles, and a restyle that started something
asks for its first frame. A frame is a whole restyle and layout. Three
things the device found that the host did not: the engine's fixed slots
held computed styles whose defaults are not zero, 400 KB of data
segment that took the page image past its 4 MB staging buffer (the
slots are `undefined` now, with `used` flags beside them); the page
host's `resetLayout` left `page.styles` pointing into the poisoned
arena on the load path, which the snapshot was the first to read; and a
snapshot taken from the *animated* styles restarted every transition
from its shown value each frame, so it converged and never arrived —
the page keeps `base_styles` (the cascade's) for the engine and
`styles` (the animated copy) for layout.

**Stage 9, the WPT subsets (as built, 2026-10-07).** `tools/fetch-wpt.sh`
reads `tools/testdata/web/wpt-reftests.txt`, fetches each test at the
pin, extracts the `rel=match` and stylesheet links and the pictures it
names (BSD `sed` has no alternation: `grep -oE` does the extracting) and
fetches those beside it, `../reference/` landing under the module's
parent. The harness (`paint.zig`, "the WPT reftest subsets, counted")
walks `tools/testdata/wpt/css-*`, skips tests with scripts or a
`reftest-wait`, finds the reference through `matchRef`, renders both at
800×600 through `renderForTestWith` with `RenderOpts.dir` — a
`DirLoader` feeding `collectDocumentSheetsLoading` the linked sheets by
relative path, absolute `/fonts/` and `/css/` paths unread since the
Ahem face is built into `FixedFonts` (`isAhem`: a square the font size
wide and tall, ascent 0.8 and descent 0.2, `p` and `É` their halves, a
space blank, no inset) — and prints a count per module. The first run
was 56/64, 3/17 and 2/8; the fixes it drove are in ROADMAP's entry
(CDATA around an XHTML sheet, transformed containing blocks, per-axis
overflow clipping, relative percentage insets and `calc()` against
indefinite heights, relative inline boxes moving their fragments and
split-out blocks, `overflow-clip-margin`), and the run ends at 61/64,
8/17 and 4/8 with each miss named.

## JavaScript

The decision row "JavaScript" (2026-09-24) fixes the shape: `lib/js/` is
our own engine, ES2023, a library with no authority of its own that a
domain embeds; no machine code, ever, in a page; compliance is
test262's numbers per directory, fetched at a pinned commit and run by
`zig build test262`. The arc's stages are in ROADMAP under "A web
browser", stage 10.

**Stage 10a, the lexer and parser (as built, 2026-09-24).** `lexer.zig`
is the lexical grammar: tokens scanned under the ordinary goal with the
parser asking for `rescanRegExp` and `rescanTemplateContinuation` when
the syntactic context knows better (a `/` is division after an
expression and a regular expression before one; a `}` closes a block
or continues a template); every token carries whether a line
terminator preceded it, which is what automatic semicolon insertion and
the restricted productions read; identifiers, strings and templates
are cooked into the arena (escapes decoded, lone surrogates kept as
WTF-8 for the string layer), numbers in every radix with separators and
BigInt suffixes, legacy octal forms flagged for strict code to refuse,
Annex B's HTML-like comments in script code, hashbangs. `ast.zig` is
the tree: nodes in the arena carrying their source position; patterns
are nodes of their own. `parser.zig` is the syntactic grammar with its
early errors: recursive descent, binary operators by precedence
climbing (`??` refusing to mix with `||`/`&&` unparenthesized), the
cover grammars as the specification does them — a parenthesized
expression reinterpreted as arrow parameters, an object or array
literal reinterpreted as an assignment target, a `{ a = 1 }` remembered
until a pattern claims it or the enclosing expression ends. Context
travels in the parser's flags and is saved and restored around every
function and class: strict mode, `yield` and `await` as keywords,
where `super` and `new.target` may appear, what `break` and `continue`
may reach, a scope stack for lexical redeclaration (var hoisting
through blocks, a body's names against its parameters, a catch
parameter, Annex B's tolerated duplicate plain functions in sloppy
blocks, a module's top level where functions are lexical), private
names checked against their class's declarations when the body ends,
`yield`/`await` counted so a parameter list can be refused for holding
one, module exports each once and each naming a declaration.

The number: `zig build test262` over `test/language` (23,726 files at
commit `7ab7fafa`), every file judged by its front matter — a
`negative: phase: parse` file passes when refused in every mode it
would run in, any other when it parses (sloppy and strict, or as a
module) — 23,043 agree (97.1%). Of the 683 that do not: 113 are
regular-expression bodies the lexer does not yet validate (the RegExp
compiler's stage), 124 are the Unicode identifier tables approximated
by ranges, and the rest are proposals beyond ES2023 — explicit
resource management (`using`), `import defer`, decorators' `accessor`,
source-phase imports — which count as misses rather than being hidden.
An afternoon from an empty directory to that number is what the
reference corpus makes possible: every fix was a failing file's front
matter, read, and the count is the claim.

**Stage 10b, the engine that runs (as built, 2026-09-25).** The rest of
`lib/js/`, ~13,000 lines, in the order a value travels. `value.zig`:
JavaScriptCore's NaN-boxing — a double stored offset by 2^49 so its top
sixteen bits are never zero or 0xFFFE, an int32 under 0xFFFE, a cell as
its 48-bit pointer, `undefined`/`null`/`true`/`false` as small numbers
no allocation produces, a hole (`empty`) as zero for array holes and
the temporal dead zone; a double that is a small integer stays an int32
so counters never touch the FPU. `heap.zig`: cells in a region the
embedder hands over (a page will give part of its own), each starting
with a `Cell` header naming its kind and size class; allocation is a
free-list pop or a bump, and **collection runs only at the
interpreter's safe points** — backward jumps and returns at native
depth zero, where every live value is in a register window, a frame or
an intrinsic — so built-ins hold values in Zig locals freely; the mark
walks explicit roots (intrinsics, the global lexical record, frames and
their windows, handlers, the exception, the embedder's), the sweep
returns dead cells to size-class free lists and finalizes the ones with
off-heap bookkeeping (a shape's transition table, a code's data, an
atom's table entry). The moving nursery the design promised is the next
step: the write barrier every store goes through is a no-op today and
is where old-to-young pointers will be remembered. `string.zig`:
Latin-1 or UTF-16 by content, ropes for concatenation flattened on first
read (memoized in place), atoms for property keys interned in a weak
table. `object.zig`: hidden classes — a `Shape` is the ordered map of
keys to slots shared by every object that got its properties the same
way, a transition per added key, a dictionary shape of the object's own
once it deletes or changes attributes; the first four slots inline,
then an overflow vector; arrays keep dense elements while they stay
dense. The internal methods are the specification's, under its names,
with the exotic objects (arrays and their `length`, arguments objects,
string wrappers) handled where they differ.

`scope.zig` is the compiler's first pass: every function, block, catch
clause and class gets a scope listing what it declares, every
identifier reference is resolved once so a binding used from an inner
function is marked captured, and a function with a direct `eval` or a
`with` is marked dynamic. `compiler.zig` then gives an uncaptured
binding a register and a captured one a slot in an environment cell
(`Env`, one per scope instance, chained; addressed by hops and slot
resolved at compile time), and only a function that itself contains
`eval` resolves its own references by name — its ancestors keep their
bindings in named environments (the eval may ask for them) but their
own references stay static. The instruction set (`bytecode.zig`) is a
register machine: one 64-bit word per instruction, three 16-bit
operands, jumps absolute, property and global sites carrying an inline
cache. `finally` is compiled once and reached through a completion
register (normal, throw, return, or a numbered jump), so a `break` or
`return` crossing it sets the register and jumps in, and the block's
tail dispatches; a for-of body runs under a handler that closes the
iterator on the way out. Script and eval code thread a completion
register through statements as §14's UpdateEmpty does, which is what
`eval("try { 1 } finally { 2 }")` reads. Classes are a constructor
function, a prototype, methods installed non-enumerable, fields
gathered into one initializer function the constructor runs after
`this` exists, private names as fresh symbols invisible to reflection,
computed keys evaluated once into the class scope. Sloppy functions with
simple parameters that use `arguments` keep their parameters in
environment slots so the mapped arguments object can alias them.

`interp.zig` runs frames on one register stack: a JS-to-JS call pushes
a frame and continues the same loop (JS recursion depth is the stack's,
not the machine's; a native calling back into JS re-enters `run` with an
entry frame), exceptions unwind through a handler stack frame by frame,
a property read with a cached shape is a compare and a slot load, a
global read with the global object's shape and the lexical record's
epoch likewise. `vm.zig` holds the realm's state and the abstract
operations (`toPrimitive`, `toNumber`, `toPropertyKey`, `isLessThan`,
`ordinaryDefineOwnProperty`, `arraySetLength`, iteration, calling);
`realm.zig` the intrinsics, atoms and well-known symbols; `builtins/`
Object, Function (including `Function(...)` compiled on the spot), Array
(generic over array-likes with dense fast paths, species), String (over
UTF-16 units, the regexp-taking methods delegating to the pattern's
symbol methods), Number (exact decimal digits of a double through a
small big-integer for `toFixed`/`toExponential`/`toPrecision`,
non-decimal radixes to round-trip precision), Boolean, Symbol, Math,
JSON, Error and the native errors with `cause`, Reflect, the global
functions and Annex B's `escape`/`unescape`/HTML methods, the array and
string iterators. A step budget (backward jumps, calls, native loop
steps) turns a runaway script into a `RangeError` for the embedder.
`tools/js.zig` runs scripts on the host; `tools/test262.zig` now
*executes* the corpus: harness and includes in a fresh realm, sloppy
and strict, negative phases and types judged, async files by what they
print, `TEST262_GC_STRESS` collecting at every safe point.

The numbers (commit `7ab7fafa`): `test/language` 13,905/23,725 (58.6%;
statements 5,195/9,347, expressions 6,683/11,101, arguments-object
146/263, eval-code 118/347, block-scope 145/145, asi 102/102,
function-code 215/217, statementList 80/80, types 108/113);
`test/built-ins` 9,262/23,821 (Object 3,166/3,411, Array 2,826/3,082,
String 1,061/1,223, Function 458/509, Number 335/340, Math 311/327,
Reflect 141/153, JSON 119/165, the URI functions and parseInt/parseFloat
complete); `test/annexB` 654/1,086. What is missing is what the stages
say: generators and async (2,700 language files throw "not supported
yet"), modules (600 module-code files and 1,000 dynamic-import files),
RegExp matching (1,765 of RegExp's 1,879), BigInt, Proxy, Map/Set/Weak*,
Promise, Date, typed arrays, Temporal (4,605 files, not on any stage),
`$262.createRealm`; and in this stage's own area: the exact Unicode
identifier tables (124 identifier files), eval's early errors around a
parameter named `arguments` (~40 eval-code files), `Iterator.prototype`
(ES2025), a few `toString` source-text forms for class members.

*Lessons the stress mode paid for.* Every one of these was a crash
found in an hour by `JS_GC_STRESS=1` (collect at every safe point,
poison freed cells), not by reasoning: (1) a swept cell put on a free
list a second time by the next sweep — the sweep must skip cells
already free (`Kind.free`), or two live objects share memory a million
instructions later; (2) accessor pairs lived in untraced `bytes` cells,
so getters died at the next collection — a kind of its own; (3) an
environment's scope table is owned by the code that compiled it, and a
closure made inside `eval` outlives the eval's code — environments now
hold their code cell; (4) the for-in enumerator's target was behind a
pointer, not a value, and never marked — iterator payloads share a
traced head. Two more were plain: the frame list must never reallocate
(the interpreter keeps pointers into it across nested calls), and eval
code's hop count to a runtime environment counts every compile-time
environment above it, not just the function's. And one that was not a
bug but a discipline: the interpreter test suite runs twice, the second
time under stress, so a missing root fails the unit tests, not a page.

**Stage 10c, coroutines and modules (as built, 2026-09-25).** Generators,
async functions, async generators and modules, on one mechanism: a
frame that must outlive its activation is copied to a `CoroutineData`
cell — the register window, the handler stack, pc, environment, `this`
— and copied back onto the register stack on resumption, so a suspended
body needs no stack of its own and the interpreter's one loop runs it
(`interp.suspendFrame`/`resumeCoroutine`). The compiler emits `genstart`
after a generator's parameters are bound (the generator object is
created then, reading `prototype` at that moment as §27.5.3.1 says), and
`yield`/`await` as a suspension whose resumption lands a value and a
kind (next, throw, return) in two registers, followed by a dispatch the
compiler writes out: a throw resumption rethrows there, a return
resumption returns *through* the enclosing `finally` blocks and
iterator closes — the same unwinding `return` uses, which is why
`generator.return()` runs finally blocks for free. `yield*` is a loop in
the compiled code around one `ystep` instruction forwarding the
resumption to the inner iterator's next/throw/return; `for await` uses
`iterstep`/`iterresult` with an `await` between and closes its iterator
with an awaited `return`. Async functions are the same coroutine driven
by promise reactions: `await` resolves its operand to a promise before
suspending (so a throwing `then` getter throws at the `await`), the
continuation resumes the frame with the settled value and kind, and the
body's completion settles the function's promise. Async generators add
a request queue (§27.6.3) drained as the body yields; sync iterables
under `for await` are wrapped by %AsyncFromSyncIteratorPrototype%.
`builtins/promise.zig` is §27.2 as written — states, reaction records,
resolving functions sharing an already-resolved flag, thenable jobs,
`then`/`catch`/`finally`, `all`/`allSettled`/`any`/`race`/`try`/
`withResolvers` — on the VM's job queue; a native that must remember
something (a reaction, a capability) closes over a record through its
function object's data slot, which `Vm.current_native` hands it.

Modules (`module.zig`): a source text module record holds its import
and export entries as ParseModule lists them; the body compiles like an
async function whose prologue creates the module environment,
instantiates its hoisted functions and then suspends at `modinit` —
that suspension is InitializeEnvironment, run for every module of the
graph at link time before any evaluation, so a cyclic import can call a
function declared later in the cycle. An import binding is an
`ImportCell` in the importer's own slot pointing at the exporter's slot
(or at a namespace), read by `getimport`: always the current value, the
live binding; `ResolveExport` follows indirect and star exports with
the specification's ambiguity rules and every indirect export is
resolved at link time. Namespace objects are exotic (`Class.namespace`)
over the sorted resolvable export names, read live. Evaluation is a
depth-first walk that starts every dependency in order and, when one
suspended at a top-level await, waits for the pending ones together
before running the body — a synchronous sibling after an async
dependency is not held up. `import()` links and evaluates through the
host's loader and resolves with the namespace, rejecting on every
failure; `import.meta` is a null-prototype object the host may fill.
The host (`Vm.host_load`) is the only thing that turns a specifier into
text: the runners resolve relative to the referrer's directory and
canonicalize the path, which is what makes a cycle one record instead
of an endless chain of `./././`.

The numbers moved to: `test/language` 22,102/23,725 (93.2%; statements
8,997/9,347, expressions 10,489/11,101, class 4,261/4,367, generators
260/266 and 283/290, async-function 74/74 and 93/93, async-generator
297/301 and 616/623, for-await-of 1,232/1,234, module-code 583/599,
dynamic-import 836/1,005 — the `import.defer`/`import.source`
proposals and import attributes count as misses); `test/built-ins`
10,089/23,821 (Promise 637/732, GeneratorPrototype 61/61,
AsyncGeneratorPrototype 48/48, AsyncFromSyncIteratorPrototype 38/38);
`test/annexB` 654/1,086. Two things the stage taught: a module body
must complete with `undefined`, not the script completion value the
compiler threads for eval — a body whose last statement was a promise
chain resolved the module's own promise with a promise that waited on
the module, a deadlock no test but `import()` of oneself would show;
and an empty module still needs an environment, or there is nothing
for its importers' cells to point at.

**Stage 10d, the rest of the language's objects (as built, 2026-09-25).**
Regular expressions are our own engine (`lib/js/regexp.zig`): a parser
for the ES2023 pattern grammar that also accepts what Annex B does in
non-`u` mode (unbalanced braces, octal-ish escapes, `\c` in classes)
and validates literals at parse time so a bad pattern is an early
error; a compiler to a small instruction set — character and class
tests, splits, counted loops (`rep_init`/`rep_top`/`rep_enter`/`rep_end`
with the empty-iteration check and capture clearing the specification's
RepeatMatcher does), backreferences, lookahead and lookbehind (the
latter compiled to match backwards), a `star` fast path that eats a
greedy run of single-character matches and leaves one backtrack entry
for the whole range; and a backtracking matcher over UTF-16 code units
(code points under `u`/`v`) with an explicit backtrack stack rather than
recursion, lookaround barriers, and a step budget — a pathological
pattern raises `RangeError` instead of hanging the page. Property
escapes, identifier classes, case folding and the full case mappings
come from `lib/js/unicode.bin`, Unicode 17.0.0 distilled by
`tools/ucdgen.zig` from the UCD files `tools/fetch-ucd.sh` pins (a
directory of named tables — ranges, pairs, full mappings — read in
place, 248 KB); the lexer's identifier tests moved onto it.
`builtins/regexp.zig` is §22.2 over that: `lastIndex`, sticky and
global, the `d` indices, named groups, `Symbol.match`/`matchAll`/
`replace`/`search`/`split` with the species and `flags` protocol,
`GetSubstitution` with `$<name>`, `RegExp.escape`.

Map, Set, WeakMap and WeakSet (`builtins/map.zig`) keep an
insertion-ordered entry list — a JS array of key/value pairs the
collector already knows how to trace, deletions as holes — indexed by a
hash table under SameValueZero (`-0` normalized to `+0`); iterators walk
the list by index, which is what gives the specification's behaviour
for entries added or removed mid-iteration, and a cleared collection
leaves its iterators finished. The ES2025 set methods (`union`,
`intersection`, `difference`, `symmetricDifference`, `isSubsetOf`,
`isSupersetOf`, `isDisjointFrom`) read the argument through GetSetRecord
and return plain Sets; `Map.groupBy` and the upsert proposal's
`getOrInsert`/`getOrInsertComputed` are there because test262 counts
them. The weak collections hold their keys strongly for now (ephemerons
are the nursery's stage) but enforce CanBeHeldWeakly. Proxy
(`builtins/proxy.zig`) is §10.5 trap by trap with every invariant check
against the target, revocation, and callability inherited from the
target so a function proxy is `typeof "function"`. BigInt
(`builtins/bigint.zig`) is a heap cell of limbs (`Kind.bigint`, no
children to trace) over `std.math.big` — operands viewed in place,
results copied to fresh cells — with the literal parsed at first
execution, the mixed comparisons against doubles done by sign, bit
length and then the mantissa, `asIntN`/`asUintN` by modulus, and the
step-limit on exponent and shift sizes. Date (`builtins/date.zig`) is
§21.4.1's calendar arithmetic as written (Day, YearFromTime, MakeDay,
MakeDate, TimeClip, all in doubles so ±8.64e15 ms round-trips), the
Date Time String Format parser plus the `toString`/`toUTCString` forms
for `Date.parse`, every getter and setter (coercing every argument
before checking for an invalid date, as the specification orders), and
the string formats; local time is UTC until a host offers a zone, and
`Date.now` reads `Vm.host_now` (the runners install the real clock, an
embedder without one gets the epoch).

The suites this stage targeted went to: RegExp 1,681/1,879 (the
`unicodeSets` string properties and `\q{}`, and the ES2025 regexp
modifiers `(?i:)`, are the misses), RegExpStringIteratorPrototype 17/17,
String 1,213/1,223, Map 202/204, Set 381/383, WeakMap 140/141, WeakSet
84/85, Proxy 274/311 (the rest need `$262.createRealm`), BigInt 76/77,
Date 583/594 (`toTemporalInstant` is Temporal's), Reflect 153/153,
identifiers 268/268 and literals 536/536 (Unicode identifier tables),
annexB 717/1,086. Overall: `test/language` 22,659/23,726 (95.5%; expressions 10,667/11,102, statements 9,043/9,347), `test/built-ins`
13,914/23,821 (what remains is typed arrays, ArrayBuffer and DataView
— 2,500 files — Temporal's 4,605, Iterator helpers 636, and cross-realm
tests), annexB 717/1,086. Under `TEST262_GC_STRESS` every one of the new
suites passes what it passes without it.

Bugs the suites found, none in the new code's own tests: `this` inside
an arrow function at a script's top level was the arrow's caller's
`this` — the compiler resolved a global-level arrow's `this` to the
frame's, and every `forEach(() => this, thisArg)` on the global lied
(now a `ldgthis` that loads the global object, `undefined` in a
module); ordinary [[Set]] skipped the receiver's own-property check
when the walk began elsewhere, so a proxy target's missing key was
created without the receiver's `defineProperty` trap seeing it; the
array element store's fast path trusted a flag (`proto_has_indexes`)
nothing ever set, so an array whose prototype was a proxy took the fast
path past the trap — the flag is now raised when an array's prototype
leaves the intrinsic chain or an index lands on `Array.prototype` or
`Object.prototype`; `++`/`--` on a BigInt tried to add a Number; and
comparing a BigInt with a double above 2^63 shifted a mantissa into a
fixed four-limb buffer (the runner aborted on the first such test — a
stale `test262` binary hid the fix for a full run, the second time a
stale binary cost an hour: rebuild *both* runners). The lesson that
generalizes: a fast path guarded by a flag needs a test that raises the
flag, or the flag is a comment.

**Stage 10d, continued: buffers, typed arrays, DataView and Atomics
(as built, 2026-09-25).** An ArrayBuffer (`builtins/arraybuffer.zig`)
keeps its bytes in the bookkeeping allocator, not the collected region
— a page's buffers can be large and are never moved — and frees them
when the collector finalizes the object; a resizable buffer allocates
its maximum up front so resizing never moves bytes, and a detached or
immutable one is a flag every view reads through the buffer object it
holds, so `$262.detachArrayBuffer` (the runner's), `transfer`,
`transferToImmutable` and `resize` are seen by every view at once
(the immutable-buffers proposal is implemented because test262's
typed-array suites drive their argument factories through it).
SharedArrayBuffer is the same object with a flag: there is one agent,
so "shared" changes only which prototype and which checks apply.
Typed arrays (`builtins/typedarray.zig`) are `Class.typed_array` with a
buffer, byte offset, length or length-tracking flag and element kind;
the integer-indexed exotic object's internal methods are hooks in the
VM's [[Get]]/[[Set]]/[[HasProperty]]/[[Delete]]/[[DefineOwnProperty]]/
[[OwnPropertyKeys]] walks keyed on CanonicalNumericIndexString (an
atom that round-trips through ToNumber and ToString, or `-0`), so
`ta["1.5"]` and `ta[-0]` are the absent properties the specification
says and never reach the prototype chain. Elements are raw bits read
and written through `readRaw`/`writeRaw` with the conversions of
§7.1 (ToInt8 ... ToUint8Clamp, the IEEE casts including binary16 for
Float16Array, BigInt's low 64 bits in two's complement); %TypedArray%
and the twelve constructors share one native keyed by kind, `from`/`of`
and the species machinery validate their results as the specification
does (in bounds, not immutable when they will be written, long enough,
same content type). `Uint8Array`'s base64 and hex methods write what
they decoded before a SyntaxError, as the proposal requires. DataView
reads and writes with explicit endianness over the same raw
conversions. Atomics (`builtins/atomics.zig`) is every operation as an
ordinary read-modify-write with the specification's validations;
`wait` reports `not-equal` or `timed-out` at once because no other
agent can ever notify, and `notify` finds no waiters.

The suites: TypedArray 1,453/1,453, TypedArrayConstructors 714/738
(the rest need `$262.createRealm`), ArrayBuffer 220/221,
SharedArrayBuffer 103/104, DataView 559/561, Uint8Array 70/70,
ArrayIteratorPrototype 27/27, Atomics 271/389 (the rest need
`$262.agent`, a second thread of execution). `test/built-ins` 17,420/23,821 (73.1%, from 13,914),
`test/language` 22,724/23,726 (95.8%). Under `TEST262_GC_STRESS` the new suites pass
what they pass without it.

The bug the harness found: `continue` inside any `for...of` closed the
loop's own iterator — the unwinder that emits iterator closes for the
loops a `break` or labeled `continue` leaves treated the target loop's
own record like the ones being left, so `continue` called
`iterator.return()` and then `next` on a finished record. Arrays, whose
iterators have no `return`, hid it until the resizable-buffer harness
ran nested `for...of` loops with `continue` over constructors whose
iterator records were then marked done — "is not a function" on the
eleventh constructor. A one-line condition in `unwindTo` fixes it and
the interpreter's own test table now has the nested-loop case.

**Stage 10d, last part: the Iterator constructor and the iterator
helpers (as built, 2026-09-25).** `builtins/iterhelpers.zig` is §27.1.3
of ES2025 — `Iterator` (abstract: constructing it directly is a
TypeError, subclassing it is the point), `Iterator.from` with
%WrapForValidIteratorPrototype% around anything that is not already an
Iterator, the `constructor` and `@@toStringTag` accessors whose setter
ignores the prototype itself, and `map`, `filter`, `take`, `drop`,
`flatMap`, `reduce`, `toArray`, `forEach`, `some`, `every`, `find` —
plus the proposals test262 counts alongside them: `Iterator.concat`,
`Iterator.zip` and `zipKeyed` with their `shortest`/`longest`/`strict`
modes and padding, `chunks` and `windows`, `includes` and `join`, and
`Symbol.dispose`. A helper is the specification's generator over an
abstract closure written as a native state machine (`Class.iterator_helper`,
its slots traced): `next` runs one step to the next yield and refuses
re-entry while executing, `return` performs the closure's abrupt
completion — closing the inner iterator then the outer for `flatMap`,
every open iterator in reverse for `zip`, nothing for a `concat` that
has opened nothing yet — and a step that throws completes the helper
for good. The argument checks happen before the underlying iterator's
`next` is read and close it on failure, as the 2025 text orders. The
suite: Iterator 653/654 (the last needs `$262.createRealm`), the same
under GC stress. Overall: `test/built-ins` 18,059/23,821 (75.8%),
`test/language` 22,724/23,726 (95.8%).

**Stage 10e, the first embedding: `jsrun` (as built, 2026-09-25).**
The engine ran only on the host until now; this is the day it ran in
a domain. `user/jsrun.zig` is a script domain in the page domain's
exact shape: spawned with one capability — a badged calling end of the
host's channel — it asks for its data buffer, finds the source there,
runs it over two static heaps (8 MB of JavaScript values, the
collector's region; 12 MB of bookkeeping behind a bump allocator that
frees only its last block, the residual the stage names), sends each
`print` line back through the buffer, and reports the completion
value's text or the uncaught exception's, then exits; a script that
outgrows its heap or faults dies alone and its host hears the badge's
`client_dead`. The seam is `shared/js.zig`, three messages. The host
is `user/jshost.zig`, a hundred lines against the thousand of the web
host because a script fetches nothing: spawn from a staged image with
limits (32 MB of user memory, 2 MB of kernel objects), serve the
attach, the lines and the ending, destroy. `js-run SOURCE` in
`mshrun` (`user/jscmds.zig`) stages the `jsrun` image from the
program store as `web-render` stages `webpage`, and answers with
`{ value, lines }` or an error result carrying the reason; the `jsrun`
drill runs five programs — classes with private fields, a Map, a sort;
a throw; a syntax error; a recursion without end, which is the
engine's own `RangeError` and not the domain's death; a second run
after the first, the host's channel kept open between them.

Two things the first boot taught. The engine's compiler recorded its
last error in a `threadlocal`, which HACKING's list already forbids
for anything a user program links: with no thread-local storage set
up, the store landed at the TLS base and the domain died of a data
abort at address 0x10 on its first syntax error — found by
symbolizing the fault's `elr` against the image, as the recipe says.
And the boot archive's packer capped a file at 16 MB, which the guest
kernel image — an archive inside an archive, since the guest node
carries every program too — crossed once `jsrun` joined; the cap is
64 MB now. Memory is what the stage bought: a page's script will run
in the page domain's own heap next (stage 11), and `jsrun`'s modules
over its capabilities are the other half of the decision row.

**Stage 10e, capabilities as modules (as built, 2026-09-25).** The
decision row's other half: a program gets exactly what its domain
holds, and it gets it as modules. `js-run SOURCE { fs: DIR, module:
true }` derives a view of DIR from the shell's own view for the one
run (`fs-derive`'s primitive; the derived cap goes with the run) and
lends it to the script domain, which still holds nothing but its
channel: the `moss:fs` module's `read`, `write`, `list`, `stat` and
`exists` are natives that call back to the host through the seam
(`fs_read`, `fs_write`, `fs_list`, `fs_stat` in `shared/js.zig`), and
the host answers through that view and nothing wider — a path with
`..` in it is refused before it reaches the filesystem, so the drill's
`read('../fs.key')` finds nothing. The module itself is synthesized
text over a hidden frozen global (`__moss_fs`), which is the same
authority under another name; a program lent no view finds no
`moss:fs` at all, and the resolution error names the specifier. A
relative import is a file of the lent view, resolved against the
importing module as the host runner resolves against a directory,
which makes a program and its helpers a directory the user hands
over. `module: true` runs the source as a module — `import`, `export`,
top-level `await`; the completion value is then empty and a rejection
of the module's promise is the uncaught exception — and `console`
(`log`, `info`, `debug`, `warn`, `error`) joins `print` as the
output. What `moss:fs` does not do is as deliberate: no paths outside
the lent directory, no other view, no network; the network view will
come as a module over the web host's broker, the one place fetches
are already policed. And the lesson of stage 5 was paid once more,
at once: the host's first draft kept a 256 KB scratch for file
contents in `mshrun`'s static memory, and the `flogin` drill's remote
spawn on node 1 was refused for room — a static buffer in a program
every shell spawns is paid by every shell. The data buffer the script
shares is where a file's bytes must land anyway, so it is the read
target, the write source and the list's workspace, and the host keeps
a path.

**Stage 10e, the network as a module (as built, 2026-09-25).** The
web host's broker was written for pages: `open` and `read` took a
page id, read the URL out of that page's buffer and replied on the
host's wire. Lending the network to a script domain meant one of two
things — a second broker in the script host (a static buffer in
`mshrun`, paid by every shell, and a second place fetches are
policed) or the same broker with a client-independent face. It is the
second: `webhost.Client` is the broker's state for one client (the
open resource, the parked connection and its key), a `Page` embeds
one, and `brokerOpen(client, url, post, body, tag)` /
`brokerRead(client, out, tag)` / `brokerCancel` / `dropParked` are the
broker as functions of a client that return what they found —
`OpenOut` (a refusal code, or status with the final URL and content
type in the broker's own buffers) and `ReadOut` (a chunk's length and
end) — for the caller to put on its wire. The page's `open` and `read`
are ten-line wrappers over them now; the web, webpage and browser
drills are the proof that nothing moved. `js-run SOURCE { net: true
}` asks the shell's page host (set up on first use, `webrender.
ensureHost`) and lends it to the run: the script domain's `moss:net`
has one export, `fetch(url, { method, body })`, whose `net_open`,
`net_read` and `net_cancel` are the page seam's `open`, `read` and
`cancel` under other names, answered by the broker for the run's own
`Client` (kept in the script host, 33 KB), so a program's fetches
follow redirects, reuse a parked connection and are refused by the
same rules and the same network view as a page's — the drill's second
fetch reuses the first's connection, as the log says. `fetch` returns
a promise of `{ ok, status, url, type, text }` with the body gathered a
chunk at a time through the data buffer, which is what keeps a 24 MB
resource off the script host's static memory. A program lent no
network finds no `moss:net`.

**Stage 10e, the bench row (as built, 2026-09-25).** Octane's
Richards, DeltaBlue and Crypto under Octane's own harness, fetched at
a pin by `tools/fetch-octane.sh` the way test262 is (BSD-licensed
Google code is fetched, never vendored), run ReleaseFast by `zig build
bench-js` through the host runner with `tools/benchjs-driver.js` as
the harness's runner: Richards 1,274, DeltaBlue 1,342, Crypto 1,061, a
geometric mean of 1,220 — the class of a good interpreter (QuickJS is
near 1,000; V8's JITs are near 30,000), with quickening and inline-cache
work still ahead, which is what the row is for. ReleaseSafe scores the
same within noise (1,360 / 1,330 / 1,157): the interpreter is not
bounds-check bound, its time is in dispatch and property access. The
target half is `tools/bench-small.js`, a workload of our own (calls,
objects, a Map, string building, array pipelines) so it can be inlined
in the `jsrun` drill as the same text: 115 ms on the host, 1,908 ms in
a script domain under QEMU's TCG (the user image is ReleaseSafe), a
16.6× emulation ratio, logged by the drill and checked only for its
values. `Date.now` in a script domain is the cycle counter's
milliseconds since boot — monotonic, no syscall, no capability — which
is the clock a script measuring itself needs; a wall clock would be a
capability, and the domain holds none.

**Stage 10e, the first quickening round (as built, 2026-09-25).** The
row's first use: a `sample` of the bench binary, then the five things
it named, each measured. (1) Dispatch: the loop's one `switch` was a
single indirect jump every instruction, and the two lines that fetched
and dispatched took 28% of all samples. Zig's labeled `switch` with
`continue :label value` compiles into a jump per handler — threaded
code, the classic remedy — so every handler that falls through now
ends by fetching the next instruction and jumping straight to its
case (a trace run falls back to the loop top, where the trace line
prints). Alone this took the mean from 1,220 to 1,788. (2)
`Array.prototype.pop` set `length` through the array length setter,
whose shrink path listed every own key into an allocated list to find
sparse indexes — on every pop, for arrays that had none; a dense array
skips the scan. (3) An element store past the dense part went the slow
way — through the whole [[Set]] and [[DefineOwnProperty]] chain — for
every append at the capacity and for every digit array Crypto fills
from the top down (`r[i + n] = this[i]`); the store fast path now
grows the dense part in place, holes up to the index, while the gap is
under 1,024 slots (the same bound `defineElement` uses, 8 KB of holes
at most), and a plain object's integer keys are dense elements too.
Crypto: 1,061 to 2,256. (4) A constructor's `this.x = v` added a
property through the same slow chain each time: the store site now
caches the add — the shape before, the shape after, the slot — valid
while `Objects.proto_epoch` is unchanged, an epoch every structural
change to any object that is some object's prototype bumps (objects are
marked as prototypes when first used as one, and a prototype that
already carries integer keys raises the has-indexes flag at that
moment). (5) Property reads keep a second cache entry for a site that
sees two shapes (Richards's task classes), and `==` handles two ints,
two objects and a nullish side inline. The safe-point check and the
`this` coercion are inlined. Numbers: Richards 1,274 to 2,111,
DeltaBlue 1,342 to 2,378, Crypto 1,061 to 2,256, the mean 1,220 to
2,246 (+84%); `bench-small` 115 ms to 55 ms on the host and 1,908 ms to
1,007 ms on the target. test262 is unchanged to the file, under GC stress
too. What the row says now: the interpreter's own time is 80% of the
profile — dispatch, register moves and the call sequence (`pushFrame`
is 7%) — and property misses are under 3%; the next round is the call
path and register-to-register traffic (superinstructions, `mov`
elision), not the object model.

**Stage 10e, a heap for the bookkeeping (as built, 2026-09-25).** The
script domain's bookkeeping allocator was a bump heap that freed only
its last block, so a long run leaked its own shapes, atoms and list
growth until it died. `lib/heapalloc.zig` replaces it: a
general-purpose allocator over one region — size classes from 32 bytes
to 4 KB in steps of 1.5×, then powers of two up to the region, each
with an intrusive free list, so a block freed is a block reused by the
next allocation of its class and never lost; a 16-byte header before
every payload names the block's start and class, which is what lets
`free` find its list from a pointer of any alignment; and the newest
block, at the region's top, grows in place into a larger class by
taking the bytes after it, the one thing the bump heap did well (a
list being built grows without a copy). It passes the standard
library's allocator suite (alignment up to half a page, shrink,
realloc) and its own tests, and `jsrun` runs on it. The measurement
that came with it: the collector's mark stack was a fresh list each
collection, which the bump heap extended in place and a real heap
copies at every class step — the mark stack is kept between
collections now, in `Heap`, which helps every embedder. On the target
the allocator is within the run-to-run variance of the bump heap it
replaced (an A/B under TCG: 1,007 and 1,187 ms bump, 1,181 to 1,343 ms
heap, the same workload). What it does not do yet: return large blocks
to a coalescing pool (a class's blocks stay that class's), which is
fine for a heap whose peak is what it is charged for anyway.

**Stage 10e, the second quickening round (as built, 2026-09-25).** This
round was the compiler's: an opcode histogram of one Richards run
(`JS_TRACE` piped through `sort | uniq -c`) beside the profile. Of 30
million instructions, 6 million were `ldthis` — one before every
`this.x`, seven million property reads in all. A function that uses
`this` and is not an arrow or a derived constructor now loads it once
into a register the body keeps (`FuncState.this_reg`), and every `this`
operand is that register: 6 million instructions became 1.4 million,
one per call. `mov` was next: `var i = 0` compiled to a load and a
move (`var` initializers were excluded from the register-targeting
`let` already had, for no reason that survives a look); `total += x`
loaded the variable into a temporary, added, and moved back, and is
`add r, r, x` now; `i++` as a statement or a loop update was five
instructions (load, ToNumeric, increment, store, the unused value) and
is `inc r, r`. `x == null` was a load and a compare, and is one
`isnullish` (the `undefined` identifier counts when it is the global's;
a local of that name shadows it). Each of the register peepholes has
the same guard, learned the hard way: the operand may not mention the
binding. `x += (x = 3)` must read the old `x` first, so writing the
register straight from the operator is only right when the operator's
right side cannot touch it; `var p = [p, 1]` built straight into `p`'s
register put the array inside itself; and the same aliasing had been
there since the `let` fast path — `let z = [z]` built the array into
the register the TDZ check reads, and the check saw an array, not the
hole, and missed its ReferenceError. A conservative `mentions(expr,
name)` (any node kind it does not know says yes) gates all three; the
interp cases keep each of those programs. Together: Richards 2,111 to
2,390, DeltaBlue 2,378 to 2,477, Crypto 2,256 to 2,383, the mean 2,246
to 2,416 (run to run the mean moves about 2%; the TCG target's
bench-small, at 1.2 s, sits inside its own ±15% and shows nothing
either way — the host row is the instrument). One thing tried and
taken out: fusing a compare with the
branch after it inside the interpreter (peek at the next instruction,
take the branch there) measured within noise of not doing it —
threaded dispatch already makes the second jump predictable, and the
peek costs what it saves. What remains in the profile is the call
sequence itself (`pushFrame` at 8%: the frame record, the argument
copy, the register clear) and the calls into natives; the object model
is out of the picture. Twice the first row's mean, in a day, with
test262 unchanged to the file.

**Stage 10's residuals, the round (as built, 2026-10-07).** What the
test262 numbers moved on, and how each piece is built. *Eval:* a sloppy
direct eval's `var`/function bindings are `.unresolved` in the eval root
(resolved by name at run time; `.global` only for a global or indirect
eval), `declvar`/`declfunc` carry a deletable bit, the eval's own scope
is no longer a variable environment (`ScopeInfo.is_function` is false
for `.eval`; `is_params` marks a parameter-expression scope) so
`declareVar` walks to the caller's, and `CodeData.eval_vars`/`eval_funcs`
feed `interp.evalDeclarationCheck` — EvalDeclarationInstantiation's
conflict and CanDeclareGlobal checks — before `runScript`; the `eval`
instruction's top `c` bit says the call sits in a parameter expression,
where the function's own environment is already on the chain and the
parameter scope below it is what may not be shadowed (`arguments`
included for a non-arrow function). *Weak references:* `heap.WeakHooks`
— after the mark stack drains, the ephemeron hook marks the values of
live keys and the collector drains again, to the fixpoint; the clear
hook then empties dead entries, WeakRef targets and registry cells
before the sweep. A weak collection's entry list is traced with
`Objects.traceKeepingElements` (the array and its vector stay, the pairs
are weighed by the pass); `Vm.weak_objects` lists the live weak maps,
sets, refs and registries (pruned by the clear pass), `Vm.kept` is
KeepDuringJob (cleared per job in `runJobs`), and `cleanup_pending` runs
`weakref.runCleanups` once the queue drains. *Modules:*
`Import.type_attr` and the export forms' `type_attr` from the parser (an
unknown key is refused when the module loads, as test262 expects, not at
parse); `Module.request_types` make (specifier, type) the request key;
`createJson` builds a synthetic record — one `default` slot in an Env of
its own, status evaluated, its promise resolved — remembered under the
name with a `json` tag; `import(spec, { with })` evaluates the options
as EvaluateImportCall step 7 says. *Realms:* `$262.createRealm()` makes
a realm, installs `$262` on its global (natives born there switch to it
when called) and returns to the caller's; `Vm.functionRealm` walks bound
functions and proxies, and `prototypeFromConstructor` maps the default
intrinsic to the constructor's realm field by field. *RegExp:* a
`.modifiers` node scopes the parser's and the compiler's flags,
`Class.ignore_case` and the anchors' and `\b`'s `a` operand carry the
rule in force (the matcher no longer reads the program's flags);
`GroupName.path` records each named group's alternation path so two of a
name coexist when a disjunction keeps them apart, `nbackref` resolves
`\k<name>` over a `name_sets` entry at match time, and the groups object
keeps the participating one; the `v` flag's class sets are a grammar of
their own (`parseClassV`: a `ClassSet` of ranges and strings; union,
intersection and subtraction never mixed, a range never an operand,
`\q{}`, properties of strings from `unicode.stringProperty`, negation
refused where strings may be, ClassSetSyntaxCharacter and the doubled
punctuators refused), and a set with strings compiles to the
alternation the specification orders — longest strings first, then the
code points, the empty string last. *Unicode data:* `tools/fetch-ucd.sh`
fetches `emoji-sequences.txt` and `emoji-zwj-sequences.txt` (published
beside the UCD, under `Public/<version>/emoji/`), `ucdgen` writes a
`<property>/r` range table and a `<property>/s` string table per
property of strings (RGI_Emoji the union of the six), and
`sc=Unknown`/`scx=Unknown` as the complement of every script. *The
floors:* `tools/test262.zig` holds a count per top-level directory; a
whole, unfiltered run below it exits 1. Numbers: test/language
22,950/23,726 (96.7%), test/built-ins 18,489/23,821 (77.6%), annexB
768/1,086.

## Distribution: the fabric

**No single system image.** Sprite/MOSIX/OpenSSI-style transparency fails on
physics: latency and partial failure must be legible to software. Moss ships
explicit-but-ergonomic distribution instead: cap delegation across nodes,
remote channels, remote spawn.

Each node runs a userspace **fabric service**: membership, channel proxying,
remote spawn. A unit file, a sandbox manifest, and a remote-spawn request are
the same artifact — the fabric is init at a larger radius, adding placement
and cap proxying. Membership/consensus/discovery live in userspace where they
can iterate without touching the kernel.

MCU-class devices (no MMU) never run the kernel; they run a tiny leaf-node
runtime speaking Moss protocols over serial/USB/network and appear in the pool
as typed channels.

**As built (Phase 11 fabric v0 + dynamic membership, wire v2):** each
node's fabric service serves one channel; peers speak a versioned wire
protocol over TCP (frames [len][type][ver]; a version-mismatched peer is
dropped loudly). A *remote channel* is a badged cap on the local fabric
service: badged calls forward verbatim as call_req frames and return the
peer's reply words — the same four typed message words that cross local
channels, so remote services are indistinguishable to callers (the
remote-echo server literally runs unmodified CalcRequest-serving code).
Remote spawn ships {image, arg} to the peer, which spawns under a local
manifest and proxies the child's channel back.

**Membership is dynamic**: a node joins by dialing any seed
(connect_peer); the hello_ack carries the acker's member view — gossip at
join — and member_up/down broadcasts keep everyone current. The mesh
converges without coordination via one rule: **the lower node id dials a
learned member** (the joiner's dial to its seed is the bootstrap
exception); a fresh hello from a node already tracked replaces the stale
peer entry, which is exactly the rejoin path. **Liveness never assumes a
shared clock**: each node heartbeats on its own poll tick, and a peer
that goes silent — or whose socket errors, or to whom a frame cannot be
sent — becomes a membership down event immediately and is broadcast.
Heartbeats carry free-memory adverts; remote_spawn{node=0} places on the
least-loaded live member and reports where the spawn landed. Sessions
are keyed by node id (never peer slot), so a slot recycled by rejoin can
never misroute a stale remote channel — calls to a rebooted peer fail
cleanly instead (its rsessions died with it).

Lessons paid for: a failed *send* must update membership on the spot —
the first cut only marked the peer struct dead, so a vanished node was
never gossiped down and the death stage hung; and a best-effort ping must
treat would_block as "skip" (a healthy peer mid-stop-and-wait exchange is
not dead) while hard errors fail the peer. Test-harness note: mcast
socket netdevs do not deliver between QEMU processes on this macOS host,
so the 3-node check's L2 segment is a hub inside node 1's QEMU (hubport
netdevs bridging its NIC to two socket listeners) — and the runner
relaunches node 2 after its drill poweroff, so the check proves join,
gossip (node 3's own full-mesh view), placement, death detection with no
call in flight, rejoin, and respawn on the rejoined node.

**Fabric security (as built, wire v4: per-node identities).** Before
any of this, port 7100 was the one ambient-authority hole in the system:
anyone on the segment could join, lie in gossip, read everything, and —
worst — send fw_spawn_req, which the receiver executed with its spawner
capability: code execution by packet. v3 closed it with a shared cluster
key (mutual HMAC challenge-response, sealed transport); v4 replaces the
shared key with identities, keeping the transport.

*Trust artifacts* (`lib/fabcert.zig`, pure and host-tested): the cluster
has one **root of trust**, an Ed25519 keypair whose public half — the
cluster key — every node is configured with (public material, not a
secret). Each node has its own Ed25519 **identity**, and a
**certificate** the root signed over {node id, identity key,
authorization flags, image mask, serial}. A **revocation** is a
root-signed {node, minimum serial}. Signatures are domain-separated by
label so no artifact can be replayed as another.

*Custody*: the root key lives in **fabroot** (fabric role 3), a separate
domain — the code-sharing decision's "a capability service holds the
secret" made literal. It certifies identity *public* keys handed to it
and signs revocations; it never sees a node's identity seed. fabsvc
generates its keypair from a seed (set_identity, zeroized after the
copy), exports the public key, and installs the certificate the root
returns (set_cert — verified under the cluster key and checked to name
this node and this key, so a mis-issued certificate fails at boot, not
at the first handshake). The boot driver is the out-of-band channel
between the two services; neither sees the other's secret, and the
fabric is **fail-closed** until both steps are done.

*Handshake*: signed ephemeral Diffie-Hellman. hello carries the node id,
a nonce, a fresh X25519 ephemeral key, and the certificate; hello_ack
answers with the acceptor's, plus an identity-key signature over the
transcript {wire version, both ids, both nonces, both ephemeral keys,
both certificates}; auth is the dialer's signature over the same bytes
under a different label. Each side verifies the peer's certificate
under the cluster key (the id must match the claim; the serial must
clear every revocation it holds) and the signature under the certified
key. Session keys come from HKDF(X25519 shared secret, both nonces) —
identity keys only ever sign, so a stolen identity key cannot decrypt
past sessions — and every later frame travels fw_sealed as before. The
certificate is checked before anything else changes on the acceptor, so
a stranger claiming a live peer's id cannot evict it.

*Authorization is the certificate*: membership gossip (member_up/down
and the join-time member view) is believed only from a peer whose
certificate carries the gossip flag (its own liveness and load are
always taken — it speaks for itself); a spawn request needs the spawn
flag and that image's bit, and a refusal is a typed `denied`, not a
timeout. *Revocation* is applied where it lands (live peers below the
bar are dropped, membership updated), gossiped once to every peer (a
record already held is not re-broadcast, which bounds the flood), and
enforced at every later handshake. A compromised node is thus a
revocable identity; it returns only with a fresh key and a fresh
certificate at a serial that clears the bar. No cluster rekey exists,
because no cluster secret exists.

The check's fabric drill proves each claim from the nodes' own logs: an
imposter whose certificate comes from a different root is refused; node
3's certificate has no spawn authority and its spawn is refused on
certificate grounds; node 1 revokes node 3 mid-life, node 2 receives the
revocation by gossip and cuts its own link, and node 3's rejoin attempts
are refused at the handshake.

Threat-model honesty:
- Identity seeds are handed in by the boot driver each boot from fixed
  test material; persisting a node's seed in `state/fabric/` on the
  encrypted volume is the evolution, and nothing in the protocol cares
  where the seed comes from. The root seed in the check is likewise a
  fixed constant every node's boot driver knows — a test artifact; the
  architecture (root key only in fabroot, fabsvc never sees it) is what
  the drill exercises.
- Certificates carry no expiry: no protocol may assume a shared clock,
  so revocation serials are the only clock. Live nodes learn a
  revocation by gossip; a node that was down while one circulated learns
  it at its next join (both handshake sides hand the newcomer every
  record they hold). Records live in memory, so a whole-cluster restart
  forgets them until the root re-issues — persisting them beside the
  identity seed is part of the same `state/fabric/` evolution.
- Handshake nonces and ephemeral keys are 16/32 bytes from getrandom
  (the kernel pool seeded by the virtio-rng driver — see Entropy under
  Drivers). attach_net probes the pool and refuses the network with
  no_entropy while it is unseeded, the same fail-closed gate as a
  missing certificate; a refusal after that exits the service rather
  than handshaking with weak material.
- The plaintext-vs-sealed gate drops any peer that sends plaintext
  outside the handshake; a burned counter on a would_block ping is
  rolled back so the streams never desync.

**The promise kept (as built):** a channel across the network is a
slower channel, in both directions. An *export* is a local channel a
node has made reachable by peers under a small id — a remotely spawned
child's channel, or any channel cap a caller attached to a call or a
server attached to a reply; the other node binds a badged *session* to
(node, export) and hands out the badge as an ordinary channel cap. A
cap that crossed the wire calls back through the reverse proxy, which
the drill proves by handing a local service to a remote child. Many
exchanges are in flight per link: a forwarded call parks its caller
under the kernel's reply token, responses are matched by sequence
number, and a peer's death or a timeout fails every exchange on that
link with the error sentinel. Nobody pumps the fabric: it arms a timer
notification for its clock and a netsvc doorbell (`watch`) on every
socket, on one bound notification that interrupts its recv. Inbound
calls run on a worker pool; the serve thread alone touches peers and
the wire — workers own only their job record and ring the serve thread
when the result is in.

Lesson paid for: the first cut served inbound calls inline, and the
moment a capability crossed the wire the remote callee called back
through the fabric that was blocked calling it — a deadlock that the
timeout turned into a dropped peer. A proxy that makes blocking calls
on behalf of others needs more than one thread; that is why user
domains can create threads now.

**Identity across boots (as built):** under the system boot, init
looks for `state/fabric/identity.seed` through the root-of-trust view;
absent, the seed is born from the kernel pool and written there, the
public key is certified by fabroot and the certificate kept beside it;
present, seed and certificate are restored and fabroot is not needed
at all. fabsvc keeps the revocations it accepts in the same state (a
file of records, rewritten whole) and reloads them at boot. Re-enrolling
a node is deleting its state; the shell check boots one volume twice to
prove both paths. The archive holds only the root of trust's seed (test
material) — no node secret is handed in any more.

v0 honesty notes that remain: node id → 10.77.0.N addressing is static
(dynamic addressing is a separate concern), shm caps do not cross nodes
(by design: no cross-machine shared memory) and notifications do not
yet; the multi-node drill's nodes have no disk and take kernel-composed
test seeds.

A teardown lesson from wiring the fabric into the shell boot: an shm
cap delivered to a service is unref'd by *that service's* teardown, so
one buffer handed to two services against a single ref underflows the
refcount at the second teardown. Every service gets its own staging
buffer; and finishTeardown's bare assert became a named panic (domain,
kobj and user balances) so the next leak says who.

**Published services (as built, 2026-09-03):** `publish{service}` with
a channel cap attached makes that channel an export remembered under a
`ServiceId` (only a local holder of the fabric channel may publish; a
request from the wire arrives badged and is forwarded, never
interpreted); `lookup{node, service}` asks that node for the export
behind the id (`lookup_req`/`lookup_ack`, wire version 5) and binds a
session badge to it, handing back an ordinary channel cap — a lookup
of one's own node answers with a copy of the export. Any certified
member may look a service up: the service is the authority boundary,
by badge. The fabric drill has node 1 publish its calc service and
node 3, with no spawn authority, reach it; the session manager uses
the same path for fabric logins. A system boot is node-parameterized
now — `node: boot` in a unit takes the boot's node id (root passes it
to init in its argument's high bits) into the program's argument and
its certification, and `certify.seeds` has init dial the seeds once
certified — so the cluster units serve any node, not node 1 alone.

## Users and sessions

**As built (stage 1, 2026-09-03):** a user is not a kernel concept. The
kernel has domains, budgets and capabilities; users, sessions, settings
and logins are userspace composition of those, and every piece is a unit
with a manifest and a drill (`users` test) like everything else.

- **A user is a key.** A user record — `conf/users/<name>.msh`, an
  mshl data literal like a unit file, admin-written — holds an Ed25519
  identity's public key, a scrypt salt and cost, the identity's 32-byte
  seed **sealed** under a passphrase-derived key (AEGIS-256), and the
  session's budgets. No uid, no group, no mode bits, no password hash to
  compare: logging in is unsealing the seed and checking that the key it
  regenerates is the one on record (`lib/usercred.zig`, pure and
  host-tested). The KDF cost lives in the record, so a deployment picks
  its own; the drill uses ln 11 (2 MiB) so the custodian's domain stays
  small, and the custodian refuses a record whose cost it cannot pay.
- **A session is a domain tree.** `usersvc` (`user/users.zig` role 1)
  is the session manager and key custodian: it holds a view of the
  records (ro), the `home/` tier (rw), the system settings layer (ro)
  and spawn authority. `SessReq.login` (name and passphrase through the
  client's attached buffer, wiped after use) authenticates and spawns a
  session under the record's budgets — kobj, user memory, CPU share —
  handed exactly two capabilities: a rw view of `home/<name>` and the
  settings view. The unlocked identity stays in the manager for the
  session's lifetime (custody: the session never sees its seed) and is
  wiped on `wait`/`logout`, which destroy the domain — total, transitive
  teardown is the whole logout. Every refusal (unknown user, wrong
  passphrase, unparsable record) is one answer after a pause.
- **Storage is isolated by view, and by key.** `home/` is a hierarchy
  tier (fssvc creates it on format and upgrades older volumes), and
  each user's home is **its own encrypted mossfs volume** kept in one
  file there, `home/<name>/vol`. The volume's key is derived from the
  unlocked identity (HKDF over the seed, `usercred.homeKey`), so the
  same identity always opens the same volume and nothing else can. At
  login the manager spawns a **home filesystem service** for the
  session — `user/fs.zig` role 4, the same service over a file-backed
  block device (one view read or write per sector run; past the file's
  end reads as zeros, so a fresh file is a blank disk) — stages the key
  to it as a secret, and hands the session a view of that service's
  root. The system volume only ever holds ciphertext; the plaintext
  exists in one domain, spawned for the session and destroyed with it.
  A home volume has the lifecycle tiers at the user's radius (`conf/`
  is the user settings layer, `img/` the user's own program store), and
  its root is the user's to shape. A session's filesystem *is* that view:
  the other homes, the credential store and the system settings are
  unnameable from inside it, not forbidden (`..` is `bad_path`,
  `conf/users/...` is `not_found`). Logout is a durability barrier —
  the manager syncs the volume before destroying its service — and
  sharing between users, when it arrives, is a derived view handed
  over: delegation, not ACLs.
- **Settings are data in layers.** The system layer is
  `conf/<svc>.msh` (here `conf/app/editor.msh`), the user layer
  `home/<user>/conf/<svc>.msh`; a program merges the two for its own
  keys with `lib/settings.zig`, and its schema says which keys are
  **locked** — a locked key keeps the system value whatever the user
  layer says, so a setting a user may not change is not overridable
  rather than merely discouraged. Both layers are mshl read by the same
  strict parser as unit files and user records: one syntax for config,
  shell and (later) automation. No settings daemon.
- **No root.** Administrative authority is holding the caps: the
  records view and the home tier are `usersvc`'s; `apply` writes
  records through a rw view of `conf/`. There is no setuid, no sudo,
  and no ambient home directory.

**The desired state (as built, 2026-09-03):** `conf/system.msh` — the
archive's copy as the default, the volume's taking precedence — lists
the users (name, a bootstrap passphrase, budgets, the seal's kdf cost)
and the system settings layer; `apply` (users role 2) makes the volume
match it idempotently: a user with a record is kept as is (the
passphrase is used only to create a record that does not exist), a
settings file is rewritten only when it differs, and every action is a
row of the table it returns. It is the first step of the users and
login profiles and a program the shell runs (`run apply`): a unit file
saying `run: true` becomes a manifest in the store under the unit's
name, and `run` honors a manifest's `arg` and a `bootfs` grant. A
fresh disk boots to a multi-user system with no manual step.

The drill (`profile=users`): `apply` creates alice's and bob's records
from the archive's desired state (seeds and salts from the kernel
pool) and the system settings file; the driver then has the wrong passphrase and an unknown user
refused, opens both sessions at once, waits for each to exit clean, and
through its own read-only view of `home/` finds each home to be one
file — the volume — in which the session's plaintext appears nowhere.
Each session proved from inside that nothing above its home is nameable
and computed its effective settings: theme from the user layer, tab
width from the system, telemetry locked. Alice logs in again and her
session finds its earlier work: the volume reopened with the key her
login derived. A further session is logged out early. The leak bar
holds after all of it.

Lessons paid for (home volumes): fssvc refuses to create top-level
entries because a volume root's children are the hierarchy — and every
home session died at its first `mkdir` until that rule was scoped to
the system volume. And a file written through msh and left unsynced was
gone on the next login: the manager had destroyed the home service
before its last transaction group committed. Crash-only holds — nothing
was damaged — but a logout is not a crash, so it syncs first.

Lessons paid for: the drill first died at exit 210 — `createShm` had
no free slot. The kernel's shared-buffer pool was 16 objects, and a
filesystem view's buffer stays pinned by fssvc's mapping after its
client domain dies, so two users' worth of views drained it (pool now
64; since then a view's death is reported to the service — see
"Client identities" under IPC — and it unmaps the buffer, so sessions
may come and go without bound). And a
program's static KDF work area is BSS mapped at spawn, so it sizes
every role's domain — budgets in unit files and records must include
it.

**Console login (as built, 2026-09-03):** the `login` boot profile
puts a login prompt on every console. A seat is a virtio-console
device — two `virtio-serial-pci` devices are two seats; the boot setup
files several devices of one kind in arrival order and a unit picks one
with `index:` (`cons1` is the console driver on device 1), and a program
can be handed several caps of one tag the same way (`{ tag: console,
unit: cons1, index: 1 }`). `usersvc` runs one thread per console:
prompt, passphrase (never echoed), then the same `authenticate` the
protocol uses, under one lock — the KDF work area and the session table
are shared. A session opened at a console is **an init instance** (mode
3): the manager spawns `init` under the record's budgets with spawn
authority and the archive, and hands it the console, the home view and
the settings view over the boot channel. That init loads its units from
`conf/units/` in the home — the user's own topology — or, when there
are none, the archive's `conf/session/` template (msh on the session's
console with the home as its whole filesystem and the session's own
init for service control); views it gives derive from the home, and
`{ tag: X, session: true }` hands a unit one of the session's own caps.
Node init, session init and fabric placement are one orchestrator at
three radii, as the orchestration decision says. The user's `exit` ends
msh, the essential unit, so init shuts the session down; the manager
sees the domain die, wipes the key, rebinds its console buffer and
prompts again — the seat is free. msh's fabric is optional now (a
session has none). **Programs in a session (2026-09-03):** msh consults
two stores — its own, `img/` in the filesystem it holds (the home's,
empty until the user fills it), then the system's, a read-only view of
the system `img/` the manager hands every session as the `store` cap —
and `install NAME` copies a program from the system store into the
user's own, image verified against its digest, after which `run` finds
the user's copy first. Manifests travel with images (`img/<name>.msh`),
so `run` no longer needs `boot/` in its view. The `login` drill drives both consoles over
TCP: a refused passphrase, alice and bob in at once, each home the
whole filesystem (`..` is an error, the other's files unnameable), both
shells visible from either, alice out and back in to find her file,
then both out; the manager's drill flag ends the boot when every seat
has had a session and none is open.

Lessons paid for: `after:` steps started regardless of profile — the
users drill's driver came up under the login profile the moment the
admin step finished, and its exit shut the system down. A step now
starts only under a profile it lists, which every drill unit states
explicitly. The console device keeps DMAing into its posted receive
buffers after its driver's domain is revoked at shutdown; the SMMU
refuses each write (`C_BAD_STE`) and the log shows the refusals — the
design working, not a fault to chase.

**Sharing (as built, 2026-09-03):** a session derives a view of a path
in its home — `derive` now answers with the view's badge as well as the
cap — and offers it under a name to one user over its own badged
channel to the manager (minted at spawn with the session's slot as the
badge: requests name their caller by badge, and a session's badge may
only share while the unbadged channel the drills hold may open and end
sessions). The manager keeps the cap in an offer table until the
target's session accepts, when the cap crosses to it and the manager
drops its copy; msh mounts it as `@name` and routes any `@`-prefixed
path to that view. `unshare` revokes the view at the source through
the owner's root view (`FsReq.revoke`, allowed from the root or the
view that derived the badge): the service marks the slot revoked, so
every call fails whoever holds a copy, and reuses it only once
client_dead says the last cap is gone — a stale cap can never alias
the next view minted there. Offers live while the owner's session
does. Lesson paid for: the manager used to hand each session a *copy*
of its own settings-layer and store views — the same badge, hence the
same one attached buffer on the service, so a second session's attach
replaced the first's and a dead session's buffer lingered until the
manager died. A view handed to a session is derived for that session.

**Fabric logins (as built, 2026-09-03):** a record is safe to copy —
a public key and a seed sealed under the passphrase — so the same
identity can log in on any node. A session manager holding a fabric
channel publishes a badged copy of its channel to the pool under
`ServiceId.usersvc` (the badge admits exactly one request, `record`);
a login for a user with no local record asks every live member in
turn — `members`, then `lookup` for its session manager — and pulls
the record 24 bytes a chunk through the proxied channel, caches it in
`conf/users/`, and unseals it locally. The home is born on the node of
the session, keyed from the same identity; a remote home would need a
bulk transport across the wire, which the view protocol (data through
an attached buffer) does not have. The `flogin` drill: two system
boots on one segment, both with disks, node 1 applying the users and
publishing, node 2 joining through its seed and logging alice in on
its console.

What this does not do, deliberately: standing shares that survive a
logout (offers are per session, in memory), fabric logins (stage 3,
with the desired-state `apply` tool and the installer), any source of
programs but the system store (a user's own
store is filled by `install` alone), a capacity a home volume
actually enforces (it reports 8 MB; the file grows on demand within the
system volume), and MULTIPORT virtio-console (more seats on one
device) — the seat model is the same either way.

## Security posture

- W^X unconditional, NX everywhere, separate address spaces per domain,
  kernel/user page-table hygiene from the start.
- No ambient authority anywhere; all power arrives via manifests.
- **Side-channel honesty:** capabilities stop architectural leaks, not
  microarchitectural ones. Stance: per-domain address spaces, no cross-domain
  SMT sharing, and seL4-style time partitioning as a later opt-in for
  sensitive domains. We do not claim caps fix Spectre.

## Platform and boot

The interrupt controller is whichever the devicetree names: a GICv3
(QEMU `virt`, with its ITS) or a GICv2 (the Raspberry Pi 5's GIC-400;
`virt` under `gic-version=2`, which is how the gate's `+gicv2` rows
exercise it). `gic.zig` holds both behind one set of calls and a
boot-time flag; its windows are mapped from the tree's `reg`, translated
through the enclosing buses' `ranges` (`dt.regsOf`), not from constants.
On a v2 there is no ITS (devices interrupt on INTx) and no virtual CPU
interface this port drives (no guests). The lesson of putting it in:
three callers had been leaning on the fixed addresses without saying so
— the SMMU enabling its lines before the distributor was initialised,
the boot path's unconditional ICC_SRE_EL2, and the VMM's guest
devicetree, which described no controller at all.

A board fixes two things at build time and nothing else: where RAM
starts (so where the image is linked and runs) and the console UART the
kernel prints on before it has parsed a devicetree. `-Dboard=virt|rpi5`
writes them as linker symbols ahead of the port's one linker script;
`board.zig` and the boot assembly's first page table read them. Cores
(by MPIDR affinity, the boot core index 0), memory, firmware's reserved
regions and the interrupt controller come from the tree. The Raspberry
Pi 5 kernel (`zig build -Dboard=rpi5 rpi5-boot` assembles its boot
partition in `zig-out/rpi5-boot/`) differs from the QEMU one in those
symbols only.

Devices are found by programs, never by the kernel. A PCI endpoint is
found, placed and registered by `pcisvc`. A device the platform
describes outside any bus — the console UART, an SoC's generator — is
found in the firmware's devicetree by `dtsvc`, which root hands the
`platform` capability: it maps the blob read-only (`devicetree_map`)
and registers what it has a driver for (`platform_register`). The
kernel reads the tree only for what it cannot run without, and vets
every registration (not RAM, not a device it drives itself, whole
pages, a free shared interrupt line). Both arrive at init as
device capabilities filed by kind and reach a driver through its unit
file (`{ tag: device, device: uart }`); a platform device has one MMIO
range and one interrupt, no configuration page, and no DMA identity.
The serial console is `user/uart.zig` on that capability. The kernel
prints its log on that PL011 only until the driver claims it
(`console_claim`); after that the device has one writer, the driver,
which reads the kernel's log ring and prints it between the shell's
output, and the kernel writes the UART again only if the driver dies
or to panic. A machine with no storage
driver runs mossfs on `user/ramblk.zig`, chosen by the boot profile in
the `fs` unit's own give list, never as a silent fallback.

Entropy has one door, the `entropy` capability, and a driver per
source behind it: rngd on virtio-rng, `rng200` on the Raspberry Pi 5's
SoC generator (a platform device, polled). A hardware source is fed
through `lib/rnghealth.zig` — SP 800-90B's repetition-count and
adaptive-proportion tests, with a startup run — before a byte of it
reaches the pool, and a source that fails seeds nothing: getrandom
stays fail-closed. The lesson from bringing it up: output that differs
from call to call proves the pool is keyed, not that the source is
random — the raw output has to be taken off the machine and measured,
across more than one power-on (`start rng200-dump`, `tools/rngstat.py`).

First target: aarch64 on QEMU `virt` (GICv3, generic timer, PSCI, virtio),
chosen because Hypervisor.framework makes the edit-compile-boot loop
near-native on the Apple Silicon dev machine and the platform has essentially
zero legacy. The HAL boundary was a promise until 2026-09-04, when it
became a directory; the x86_64 (UEFI-era only) port is what tests it.

### The HAL (as built, 2026-09-04)

`kernel/arch.zig` is the whole of what the generic kernel knows about
the machine: one `switch (builtin.cpu.arch)` selecting a port directory
(`kernel/arch/aarch64/`), and a list of names every port provides —
`cpu` (interrupt masking, the per-core pointer, the cycle counter,
halt), `trap` (vectors, the frame and its argument/result slots),
`thread` (the saved-register context, vector state, the switch, the
trampoline, the drop to user mode), `mmu` (kernel and user page tables,
`switchUser`, `publishTables`), `uaccess`, `intc` (line interrupts:
enable, disable, acknowledge, end, kick a core), `msi` (message
interrupts and their doorbell), `timer` (the tick source), `power`,
`smp`, `iommu`, `vm`, `platform` (what firmware says: memory, the
PCIe host, the boot arguments; `initInterrupts`, `initIommu`, the INTx
line of a slot and pin) and `console`. Only the selected port is
analyzed, so nothing of another architecture reaches a binary: the
selection is Zig's lazy analysis, not a build flag. `-Darch` picks the
target and the linker script (`kernel/arch/<arch>/linker.ld`).

The rules of the boundary: generic code imports `arch.zig` and never a
file under `arch/`; a port may call up into the generic kernel, but
only through the C-ABI entry points its assembly names
(`kmain`, `trapHandler`'s callees, `schedThreadStart`/`schedThreadRun`,
`secondaryEntry`) and the public API of the generic modules (the trap
path dispatches `syscall.dispatch`, `irq.deliver`, `timer.handleIrq`,
`sched.preemptIfNeeded`; a secondary core calls `sched.registerCpu`).
Names on the generic side are neutral — a thread carries `user_root`
and an `asid`, a domain `user_root_pa`, a lock saves an
`arch.cpu.IrqState` — and the port's names stay in the port (TTBR0,
DAIF, the GIC's SPIs and the ITS's LPIs are `arch.intc` lines and
`arch.msi` messages outside it). The devicetree parser stays a
library (`lib/dt.zig`, host-tested); `arch/aarch64/platform.zig` is
what reads it.

What the extraction found: the boundary had been honest in spirit —
no generic module had grown a dependency the port could not answer —
but it lived in eleven files' inline assembly and three modules'
private copies of `mrs daif` / `msr daif`. The scheduler alone held
the context-switch and FP stubs, the per-core register with its EL2
special case, the user-space switch and the cycle counter; the domain
loader held the `eret`; the syscall dispatcher named x0..x8 by index in
120 places (they are frame *slots* now — the port maps a slot to a
register). Nothing changed behaviour: the gate is the proof, every
drill byte-identical in what it logs.

What a port must bring, learned from writing the interface down:
a boot entry that lands in `kmain` with the MMU on and the kernel
in its high half; a trap frame with seven argument slots and eight
result slots (the IPC syscalls return five words plus a cap, a badge
and a token); an interrupt id space with a contiguous range of line
interrupts and one of message interrupts (the generic `irq.zig` keeps
one binding table per range); a per-core tick; a cycle counter with a
constant frequency (CPU budgets are in cycles); a way for user code to
read that counter without a syscall (userspace benchmarks and timeouts
rely on it); and an IOMMU whose translation is the domain's own page
tables (the DMA-grant design assumes device address == the driver's
virtual address). The hypervisor is the one optional piece: a port
without one answers `NotHost` from `vm.create` and the drills that
need it are not built for it.

### The x86_64 port, stage 1 (as built, 2026-09-04)

`kernel/arch/x86_64/` boots the generic kernel to "boot complete" on
the boot core under KVM: Limine (base revision 5) on OVMF, the memory
map, the port's own page tables, the allocator, the scheduler's
per-core registration, thread contexts, and ACPI power-off. No
interrupts, no user mode, one core — those are the port's next stages,
and `zig build -Darch=x86_64 run` says so in its log.

Boot: the kernel is an ELF linked in the top 2 GB (`0xffffffff80000000`,
the "kernel" code model, red zone off), loaded by Limine from a FAT
volume QEMU synthesizes from a build directory (`fat:ro:` on virtio-blk
— no image tooling), with OVMF's x86_64 code flash read-only and a
scratch copy of its variable store. The requests live in
`.limine_requests` between the start and end markers the linker script
keeps in order inside `.data`; the loader fills the responses in and
lands in `_start` in long mode, paging on, interrupts off, on a stack
of its own. `_start` builds this port's coarse direct map — 1 GB pages
for the first 64 GB at `kvirt_offset` (`0xffff800000000000`, PML4 slot
256) beside the loader's kernel mapping (slot 511, copied) — moves onto
the image's stack and calls `kmain`; from then on every
`mem.physToPtr` works, as on aarch64 after its boot L1. `platform.discover`
copies what the port keeps out of the loader's memory (the map, the
command line, the RSDP, the TSC frequency, the CPU list) through the
loader's own direct map (every response pointer carries its HHDM
offset); `mmu.init` rebuilds the tables — the direct map as 2 MB pages
RW/NX, the ACPI regions 4K, the image 4K W^X from the linker symbols
and the loader's physical base — and `activate` loads CR3. The image is
not inside the direct map here, which is why the kernel's own
reservation moved from kmain into each port's `platform.reserved`.

The CPU module: RFLAGS.IF for masking, `rdgsbase`/`wrgsbase` for the
per-core pointer (CR4.FSGSBASE, with the MSR as the fallback the
hardware this port targets never takes), the TSC for cycles with the
frequency the loader measured (CPUID.15H as the fallback, a panic
without either: budgets are in cycles), HLT to idle. x2APIC is on (the
MP request asks; the loader enables it). The trap frame is the 256-stub
IDT's: registers, vector, error code, the CPU's five words; syscall
slots are fixed now — rdi, rsi, rdx, r10, r8, r9, r12, r13, the number
in rax — so the userspace stubs and the port agree before either
exists. The GDT is the port's (kernel code/data, user data/code in the
order `sysret` wants, a TSS slot per core for later). Thread contexts
are the SysV callee-saved set plus rsp with a trampoline return address
on a fresh stack; vector state is the FXSAVE area (XSAVE when userspace
gains AVX). Power-off is ACPI S5: the FADT's PM1a_CNT and the sleep type
read straight out of the DSDT's `_S5_` package (the one AML shape
firmware emits for it), no interpreter — QEMU's q35 exits on it.

Lessons paid for: a `pub const` array holding the Limine end marker was
materialized in `.rodata` *before* the real start marker in `.data`,
and the loader takes the last start and the first end marker, so the
window was empty and the base revision tag went unhonoured — the
values are spelled out at their one placement now. Zig's self-hosted
x86_64 backend assumes SSE and cannot build a soft-float, no-vector
kernel (it failed selecting `fpext` and encoding `movups`); the kernel
executable asks for LLVM. The 256 IDT stubs are one comptime string and
need a raised branch quota. `-drive=…` is not a QEMU spelling; the
file argument is a separate word.

### The x86_64 port, stage 2: interrupts and every core (as built, 2026-09-04)

The local APIC in x2APIC mode (`lapic.zig`: every register an MSR, the
loader having enabled x2APIC on every core at the MP request's asking):
the spurious vector at 0xff, the LVT lines masked, the timer in
TSC-deadline mode — one MSR write per period, the TSC the loader
measured as the clock, so the tick is `rdtsc + interval` into
IA32_TSC_DEADLINE and nothing is calibrated (on a CPU without that
mode — QEMU's TCG — the same timer in one-shot mode, its clock
calibrated against the TSC once at boot; see "under TCG" below).
End-of-interrupt is one
MSR write; an IPI is one (`intc.kick`: the resched vector 0xf1 to the
core's APIC id). Interrupt ids are vectors, so delivery needs no
translation: lines are 32 + the GSI (I/O APIC redirection entries,
programmed at `enableLine` with the MADT overrides' polarity and
trigger for ISA lines and level/low for PCI's, all to the boot core),
messages are vectors 128..223 handed out by `msi.route` (the data word
a device writes is the vector; the doorbell is the LAPIC's page with
the boot core's id in the address), the tick 0xf0. The trap handler's
one branch — vector ≥ 32 — is the interrupt path: the tick, the kick
(only there for the preempt), a bound line or message, EOI before any
context switch, `sched.preemptIfNeeded`, exactly as on aarch64.

The other cores are the loader's (`smp.zig`): Limine parks them and
releases one at a `goto_address` store. The port brings them up one at
a time — allocate a stack, publish it and the index in globals, store
the address, wait for the online count — and the trampoline loads the
kernel's CR3 and the new stack in one asm block (the loader's stack is
unmapped under our tables, and any spill between the two would fault),
then `secondaryEntry` does what the boot core did: its GDT/IDT/CR4,
`sched.registerCpu`, the local APIC, the timer, interrupts on, HLT.
The parked cores' memory is the loader's reclaimable region, which the
port keeps reserved. The scheduler drill runs on all four cores under
KVM: pins pinned, migrants migrating, the mortal reaped, in 12 seconds
of a 17-second gate.

The gate now runs the port's drills: `zig build -Darch=x86_64 check`
builds panic, fault and sched for the target and the runner (`--arch
x86_64`) composes a boot directory per drill — Limine's `BOOTX64.EFI`,
the ELF, a `limine.conf` carrying the drill's boot arguments — and
launches OVMF on it; a drill's markers differ only where the port's
fault dump does (`pass_x86`). Host tests run as always.

Lessons paid for: the IDT assumed stub `v` at `base + 16·v`, but the
label before the first stub was not itself aligned, so every gate
pointed a few bytes into the wrong stub, the frame lost a push, and
the first interrupt on every core panicked on a vector that did not
fit in 32 bits — the fix is `.balign 16` before the label, and the
lesson that a table of fixed-pitch stubs needs its base aligned as
strictly as its entries. Finding it needed a backtrace: the panic
handler now walks the frame-pointer chain and prints the return
addresses on both ports (`llvm-addr2line -f -e moss-kernel.elf` reads
them), because one address into a Debug build's cold panic blocks
names the wrong function.

### The x86_64 port, stage 3: user mode (as built, 2026-09-04)

Every core keeps a block at its GS base (`trap.CpuLocal`): the
scheduler's per-core pointer at offset 0 — `thisCpu` is `mov %gs:0`,
one instruction, no FSGSBASE needed after all — the current thread's
kernel stack top, a scratch word for the syscall entry, its TSS (rsp0
= that same kernel stack, for interrupts from ring 3) and its GDT
(kernel code and data, user data and code in the order `sysret`
derives them, the TSS). The GS base is the block in the kernel and 0
in user mode; `swapgs` at every crossing, both ways — the trap common
path tests the frame's CS for ring 3 on entry and exit, the syscall
entry and exit do it unconditionally.

`syscall` lands in `__syscall_entry` with IF, TF, DF and AC masked
(SFMASK): swap GS, stash the user rsp, take the kernel stack from the
block, and push a frame in the trap frame's shape (ss, rsp, rflags
from r11, cs, rip from rcx, a zero error code, vector 0x80, the
registers) so `syscall.dispatch` sees one shape from both ports; the
handler marks the thread in a syscall, dispatches, clears the mark and
takes the preempt-or-die safe point, exactly the aarch64 SVC path;
`sysretq` leaves. The scheduler tells the port the kernel stack of
every user thread it switches to (`arch.thread.setKernelStack`, a
no-op on aarch64 where SP_EL1 is that stack already). Entering user
mode is an `iretq` to ring 3 with IF set, the five entry arguments in
rdi, rsi, rdx, rcx, r8 so `umain` is a plain C function, and the
stack aligned as the ABI wants at a function's first instruction (16
bytes minus 8: the missing return address). A fault in ring 3 goes to
the domain's supervisor as a message — the vector and error code, the
address (CR2 for a page fault), the pc — else the domain dies, the
same two outcomes as aarch64's. SMAP is the door to user memory:
`stac`/`clac` around the copies, AC masked at every entry, and a
kernel touch outside the window is a page fault the dump names ("refused
(SMAP)"). CR4 also gains OSFXSR/OSXMMEXCPT (SSE in user mode), SMEP,
PGE (kernel pages survive CR3 loads); CR0.EM off, MP on.

TLB shootdown is by IPI: every CR3 load flushes the non-global entries
(no PCIDs yet), so a core can only hold a user tree it is running at
that moment — `switchUser` records it — and `unmapUserPages` sends the
flush vector to exactly those cores and waits for their acks before
the caller frees a frame; senders serialize on a lock so the acks are
theirs. Tearing a tree down needs none: by then no core runs it.

Userspace's seam is `user/usys.zig`: the syscall instruction and its
slots by port (`syscall` with rax the number, rcx and r11 the
instruction's own; the results come back in the argument slots, slot 0
the errno on both), the cycle counter (`rdtsc`; its rate from a new
ungated syscall, `cycle_hz`, cached — the TSC's rate is the loader's
measurement, not a register), the barrier drivers use around virtio
rings (`mfence`), and the image header stanza every program now takes
from `usys.imageHeader("name")` instead of carrying its own copy. The
IPC drill's vector-state probe has an x86 body (the sixteen xmm
registers) and passes: FXSAVE at the switch keeps them.

Lessons paid for: `.word` is 4 bytes on ARM and 2 on x86, so the
shared header stanza put every field off by two — every image was
BadImage until the field became `.4byte`. The syscall dispatcher read
its number as "slot 8", which is x8 on aarch64 and nothing on x86;
the frame has a `syscallNumber` now. And the one that took the frame
dump: user threads came back from their first sleep to a #GP with
error code 0x18 at the kernel's own `iretq` — the return frame's SS
was 0x18 with ring 0 bits, where the thread had left through
`sysretq`. Intel's SYSRET ORs the RPL into the SS selector it derives
from STAR; AMD's does not; the base in STAR carries RPL 3 already
(0x13, as Linux does), so CS is 0x23 and SS 0x1b on either. The fault
report prints the words at the faulting stack pointer now, because
a refused return names itself there.

### The x86_64 port, stage 4: PCIe (as built, 2026-09-04)

The PCIe host comes from ACPI: the ECAM base and bus range from the
MCFG, the window BARs may be placed in from the host bridge's
resources in the DSDT — the largest 32-bit DWordMemory descriptor above
the first megabyte, read as bytes (type 0x87, length, resource type,
min, max, length), no interpreter, as the S5 package is — and INTx
lines by the conventional slot swizzle onto GSIs 16..23, which nothing
uses: the enumerator programs MSI-X. The one addition the enumerator
needed is the data word: an ITS takes an event id (0) where the local
APIC takes the vector, so `device_register` answers a fourth word,
`arch.msi.data(intid)`, and pcisvc writes it into the MSI-X entry
beside the doorbell address. Nothing else changed: the kernel's device
table, the window capabilities, `dma_alloc` (device address = physical
address without an IOMMU, as the aarch64 port without its SMMU), the
virtio drivers, the filesystem, the network stack, the fabric — every
drill that needs a device passed the first time it ran: rng, blk, fs
and net, then shell, users, login, the three-node fabric and the
fabric login. The x86_64 gate is nineteen drills, everything but the
aarch64 hypervisor's three and the SMMU's, in three minutes under KVM.

The runner routes every drill's boot arguments through the port-aware
base builder (the loader's config carries them on x86_64, `-append` on
aarch64) and labels each node of a multi-node drill, since each gets
its own boot directory and variable store.

### The x86_64 port, stage 5: the IOMMU (as built, 2026-09-04)

VT-d in scalable mode with first-stage translation (`vtd.zig`): the
IOMMU walks the page tables of the domain that holds a device's
capability — the very PML4 the CPU uses — so device address == the
driver's virtual address, as the SMMU gives the aarch64 port. First-
stage walks require the user bit, so the kernel half is out of a
device's reach by construction, and a page the driver was not given
is "not present" to the device as to the driver. The structures: a
root table whose bus-0 entry names one scalable-mode context table,
and a PASID directory and a PASID table per device slot — a request
without a PASID is looked up at PASID 0 of the requester's own table,
so that entry *is* the binding (first-stage, DID = the domain's ASID,
FLPTPTR = the domain's root) and an unbound device has no present
context entry. The first design shared one table and gave device `i`
the RID_PASID `i + 1`; that only works on an IOMMU with ECAP.RPS, and
QEMU 11 stopped honouring the field (every such request is PASID 0,
and a present context entry whose PASID 0 is not valid faults 0x5b),
so the isolation moved from the PASID number to the table. Thirty-two
frames at boot buy it. Attach fills the PASID entry then the context entry
and invalidates (context cache by device, PASID cache and PASID-IOTLB
by PASID) through the invalidation queue — scalable mode allows no
register-based invalidation — with a wait descriptor whose status word
the kernel polls; detach clears both and invalidates the same way;
`invalidateAsid` is a domain-selective IOTLB invalidation. Faults land
in the one recording register and raise an MSI whose vector the port
allocates like a device's; the handler reads the record (the page
address, the source id, the reason), releases it and counts, the
same statistics the smmu drill reads on either port. Devices' MSI
writes never meet the translation: QEMU (as the architecture) routes
the interrupt address range to the interrupt path, so no doorbell
mapping matters here. The IOMMU comes from the DMAR's first DRHD;
QEMU is asked for `intel-iommu,scalable-mode=on,fsts=on` (QEMU 11's
names; 10 spelled them `x-scalable-mode` / `x-flts` and is no longer
supported), placed before the devices it fronts. Every drill runs through it — the
whole gate, twenty now, with the smmu drill's rogue refused on its
write to a kernel page and every honest DMA translated.

Lessons paid for: the drill handed the rogue a "kernel physical
address" computed as `mem.virtToPhys` of an image variable, which on
this port (the image outside the direct map) produced a user-half
address that VT-d refused as non-canonical — the right answer for the
wrong reason. `mem.virtToPhys` is image-aware now, through a new HAL
name, `arch.imagePhys`, and the rogue targets the canary's real page.
And a reason code with no name in the table is worth a second look:
0x80 was the clue.

### The x86_64 port, stage 6a: the hypervisor's core (as built, 2026-09-04)

AMD-V (`svm.zig`), the counterpart of the EL2 host: a VMCB per vCPU,
nested paging (the NPT is an x86 table with the user bit — what nested
walks are, and what VT-d's first stage can walk too, so a passed-through
device's DMA will reach guest memory by the same tables), and every
way out of the guest intercepted: host interrupts, CPUID, HLT, port
I/O, MSRs, the hypercall (`vmmcall`), the SVM instructions themselves,
shutdown; a nested-paging fault on memory the VM was not given is the
VMM's MMIO exit. The core's own state is what the architecture saves
for the host (`VM_HSAVE_PA`) plus a `vmsave` of its segment state at
`trap.init`, reloaded after every exit; the entry stub keeps the host's
callee-saved registers in the vCPU and moves the fourteen guest
registers the VMCB does not carry. Around a run: the VMM thread's
vector state saved and the guest's restored (FXSAVE, as at a switch),
`clgi`/`stgi`, and the host interrupt that ended a run taken on the
spot (`sti; nop; cli`) so a tick preempts the VMM's thread as it would
anyone's. The guest's local APIC is emulated here through its x2APIC
MSRs — the vGIC's role: ID, SVR, TPR, EOI, the LVTs, the ICR (an IPI
pends the vector on the target vCPU) and IA32_TSC_DEADLINE; a
deadline is watched at the host's tick and the timer's vector pended
when it passes, so the guest's tick is coarse — a hundred
milliseconds, the host's period — which is what the aarch64 port's
descheduled vCPU gets too. Delivery is the VMCB's virtual-interrupt
request (V_IRQ with the vector, V_IGN_TPR): the CPU takes it when the
guest's IF allows and clears the request, and the next pending vector
goes in at the next entry. CPUID is the host's with the vCPU's id,
x2APIC and TSC-deadline present, MONITOR and SVM absent.

What the guest sees at entry is the loader's state a moss kernel
expects: long mode, paging on, flat 64-bit segments (CS 0x28, data
0x30), PAE and SSE enabled in CR4, EFER with SVME forced (VMRUN
requires it; a read of EFER hides it). `vm_set` grew two words for
this port — the guest's page tables and its stack, since a 64-bit
guest cannot take its first instruction without either — and the VMM
builds the bare guest's identity map (2 MB pages at the top of its
RAM) before entering it. Port I/O is a new pair of exit kinds
(`pio_read`/`pio_write`); the VMM answers the serial port's data
register as the console, its line-status register as always ready,
and the ACPI PM1a control register with SLP_EN as the power-off. The
bare-metal guest for this port (`guest/hello_x86.zig`) is the aarch64
one's twin: its own GDT and one IDT gate, x2APIC on through the MSRs,
a TSC-deadline tick, three ticks over the serial port, `vmmcall` with
the PSCI power-off id the VMM already answers. The vm drill passes
under nested KVM.

Lessons paid for: the VMCB's 64-bit intercept word sits at offset 12,
unaligned — an `extern struct` field padded it to 16 and the comptime
offset asserts caught it before hardware did. And VINTR is not an
intercept to hold: it fires the moment the guest can take the virtual
interrupt, before delivery, so a handler that merely re-enters spins
forever (ten million entries, one tick) — the request delivers by
itself, and V_IRQ clearing is how the hypervisor learns it did.

### The x86_64 port, stage 6b: the moss kernel as a guest, passthrough (as built, 2026-09-04)

The VMM is the guest's loader, as on aarch64 — but there the guest
kernel is an Image with a devicetree, and here it is the Limine
protocol (`user/vmm.zig`, `loadMossGuestX86`). The VMM copies the
ELF's segments into guest RAM at their link address, builds the guest's
first page tables (the image, and the higher-half direct map at the
same offset the real loader uses), scans the image for the protocol's
request markers, and answers each request the kernel makes: the memory
map (usable RAM, and the image, tables, ACPI and stacks as loader
reservations), the HHDM offset, the executable's addresses, the command
line (the drill's boot arguments, as on aarch64), the RSDP, the TSC
frequency (the host's, since the TSC is not scaled), the bootloader's
name, and the MP response. ACPI is synthesized, the same tables the
port reads on hardware: an RSDP and XSDT, a FADT with the PM1a control
port the VMM already answers as power-off and a DSDT carrying `_S5_`
and the host bridge's memory window, a MADT with the vCPUs' local
APICs and no I/O APIC, and an MCFG placing the emulated ECAM. The MP
response parks the secondary vCPUs the way the loader parks cores:
one VMM thread per AP polls its `goto_address`, and when the kernel
writes it the thread sets the vCPU's entry, page tables and stack
(`vm_set`) and brings it online (`vm_cpu_on`) — the same PSCI
mechanics the aarch64 VMM answers by hypercall, driven by memory here.
The guest kernel boots as it does on hardware, four cores up, and the
entry it hands its stack is a higher-half address: the first attempt
passed the guest-physical one and triple-faulted at its first push.

Nested-paging faults are instructions to finish. The decoder in
`svm.zig` takes the instruction's bytes from the exit when the CPU
provides them and otherwise fetches them through the guest's own page
tables (nested KVM offers no decode assist), and knows what a driver
compiles to: moves in both directions and from an immediate, the zero-
and sign-extending loads, `test` and `cmp` against memory, and the
ALU read-modify-writes (`or`, `and`, `add`, `sub`, `xor` on a memory
operand). The address is the fault's, so only the width and the other
operand are decoded. A read completes at the next `vm_run` with the
VMM's value: into the register, or through the ALU into RFLAGS — and a
read-modify-write yields its write as the very next exit, before the
guest runs again, so the two halves are one instruction to the guest.
The first form the drill demanded was not a move: LLVM folded
`pcisvc`'s volatile load of the header-type byte into `testb
$0x7f,(%rax)`, and a decoder that stopped at `mov` reported it as
undecodable. The undecodable ones are logged with their bytes — the
way the decoder learns the next form.

Passthrough is the stage-5 machinery pointed at the guest: the NPT is
the device's first-stage table in VT-d (`attachStage2`, domain id
`0x800 | vm`), so a device the VMM hands over addresses guest-physical
memory directly, and the device's interrupt — its MSI-X vector on the
host, programmed by the host's enumerator — is bound to the VM and
delivered as the vector the guest expects for the slot's INTx line,
48 plus the platform's swizzle. The guest has no I/O APIC: the MADT
does not name one, its line enables and masks are no-ops, and the
injected vector is the line. Masking is the host's business, and the
host's line is a message, so there is nothing to re-enable; interrupt
remapping is not needed for this. The guest's enumerator sees the
device's real configuration space with virtual BARs (sized from the
real one, placed by the guest) and no BAR for the MSI-X table, so it
falls back to INTx — which exposed a mismatch that had been harmless
on the host: `pci.register` routed a message interrupt for every
device on x86_64, because the local APIC routes them for any device
where aarch64 needs an ITS, and the kernel's idea of the device's
interrupt (vector 128) parted from the enumerator's (INTx). The
guest's rngd waited on 128 while the host injected 49. The fix is a
word from the enumerator: `device_register` carries an `msix` bit,
and a message interrupt is routed only when the enumerator can reach
the MSI-X table; a device without one keeps its INTx line, on both
architectures. The second bug was VT-d's: the PASID entry's address
width describes the second-stage table, which first-stage translation
never walks, so it was left zero — and QEMU derives its "is this DMA
address canonical" limit from that field for first-stage too. Zero
means 30 bits; every DMA above 1 GB, which is where guest RAM begins,
was refused as non-canonical (fault 0x80) while the smmu drill, whose
buffers sit lower, passed. The port sets it to 48 bits.

Two more lessons from the run loop. A `vmrun` with the host's
interrupts disabled never sees the INTR intercept fire, since the
core does not take the interrupt that would cause the exit: the BSP,
spinning for its APs, ran on forever with the VMM's poller threads
never scheduled. The entry stub now runs the guest under `clgi; sti`
and returns through `cli; stgi`, so a host interrupt ends the run and
is taken as soon as GIF is set again. And an instruction the decoder
finished must advance `rip` by the bytes it decoded, not the bytes it
fetched — the fetch takes fifteen.

The guest drill (the moss kernel with four vCPUs, its own PCIe and
ACPI, powering itself off through the PM1a port) and the vmnode drill
(a NIC and an entropy device passed through, the guest joining the
fabric as node 2 and serving a remote spawn) pass under nested KVM;
the port's gate is all twenty-three drills — and, since the day
after, the six `+rs` rows as well: the ReleaseSafe kernel passed them
on the port unchanged, so both gates are the same twenty-nine rows.
Still owed: AMD-Vi for the machines that have it, PCIDs, and an I/O
APIC and MSI-X for guests when a guest needs more than a line per
device.

### The framebuffer console (as built, 2026-09-04)

A real machine has a screen where QEMU has a serial port, so the log
is drawn as well as sent: `kernel/fbcon.zig`, generic, fed by the
port's console `write` after the serial bytes go out. The port's
platform reports the framebuffer firmware left (`Info.framebuffer`:
Limine's response on x86_64 — the GOP mode, 1280x800x32 under OVMF
with QEMU's standard VGA; aarch64's devicetree boot brings none and
the field stays null), and the port's mmu maps it: write-combining on
x86_64, which is PAT entry 1 — `trap.init` reprograms IA32_PAT on
every core so that PWT alone means WC, the other seven entries at
their reset values — so stores stream and a screenful costs a memcpy,
where an uncached mapping would make each scroll a visible pause. The
console attaches right after the kernel's tables are live; the lines
before that reach the serial port only.

Character cells are the unit. The font is an 8x16 bitmap of printable
ASCII rasterized from Departure Mono, a pixel font that lands on that
grid at its native 12 px without anti-aliasing to lose (SIL Open Font
License 1.1; the notice and license sit beside it in `kernel/font/`,
`tools/mkfont.py` regenerates it); three candidates were rendered and
looked at before choosing. A shadow of the text (rows by columns of
bytes) lets a scroll compare each old/new character and redraw only changed
cells — no reads of the framebuffer, which through a WC mapping are uncached
and slow, and no second pixel buffer to size to the mode. The log is UTF-8 and the
font is ASCII, so a multibyte sequence is gathered and drawn as one
stand-in — a hyphen for the dashes, an angle bracket for an arrow,
`?` for the rest — after the first screenshot showed the em dash in
the PCIe line as three question marks. Writes take a spinlock with
IRQs masked and a bounded spin: a core that panics while another holds
the lock drops its line on the screen rather than hanging, since the
serial port already has it.

Verification was by looking: QEMU's monitor `screendump` of the panic
drill (the boot log and the panic, legible) and of the sched drill
mid-run (a scrolled screenful, every row where it should be). The
panic drill asserts the console's attach line on x86_64. A native regression
also compares scroll output pixel-for-pixel with moving the rendered image,
including padded pitch, a one-row console and repeated empty scrolls.

The gate found what the eye could not. With the console on, the users,
login and fabric drills stalled for a minute at a time while the
kernel-only drills kept their times, and counters in the console put
the minute inside its own writes: a scroll that cost 2.6 ms at attach
cost five seconds later — five microseconds a store, the price of a
store that leaves the VM. The framebuffer had moved. `pcisvc`, the
user-space enumerator, assigned every BAR from the window's base as it
does on the devicetree machine where firmware assigns none; on UEFI
firmware had assigned them all, the display's among them, and the
kernel went on drawing at the address the loader gave it while QEMU
had re-homed the memory behind the BAR. Every store went to nothing,
slowly. The kernel-only drills never start `pcisvc`, which is why the
screenshots were fine. `pcisvc` now keeps a firmware placement that
lies inside the window and allocates only for BARs firmware left empty
— the right rule on both machines, and the console's attach line now
prints the address so the next move shows. Under TCG the console is
the gate's single largest cost: a scroll is a million emulated stores,
and the x86_64 gate there went from about four minutes to under six;
under KVM it is unchanged.

### The x86_64 port: the loader's requests lead the image (2026-09-05)

A merge that added two programs and five configuration files to the
boot archive stopped every x86_64 drill at the first line of the
kernel: "the loader does not speak Limine base revision 5". Nothing
in the merge touched the boot. What had moved was the archive's
layout. Limine finds the protocol's markers by scanning the loaded
image from its base in 8-byte steps, resetting at a start marker and
stopping at the first end marker it meets — and the host kernel's
archive carries the guest kernel, an ELF with markers of its own,
inside `.rodata`, ahead of the real requests in `.data`. Those copies
had been skipped only because the archive happened to leave them at
addresses no 8-byte step lands on; the new files shifted the archive
by a few bytes, a copy came into step, and the loader answered the
guest kernel's requests inside the blob and left the host's untouched.
The requests now come first: their own section and load segment at
the image base, mapped read-only once the kernel's tables are up (the
loader wrote its answers before the kernel ran; the kernel only reads
them), so the scan ends at the real end marker before it reaches
anything that resembles one. The lesson generalizes: an image that
embeds another image of the same kind must not let the embedded copy
be found first by a scanner that stops at the first match.

### The x86_64 port under TCG (as built, 2026-09-04)

The port grew up under KVM, and the first boot under QEMU's own
emulation (`-Dtcg`, the runner's `--tcg`: no `-accel kvm`) panicked at
the timer — TCG's `max` CPU has no TSC-deadline mode, nor PCIDs, nor
next-RIP save in its SVM, three things every real x86 of the last
decade has. TCG matters because it is the only way the x86_64 gate
runs on the Apple-silicon machine the project grew up on, and because
`-cpu max` there is the CPU model with the most features QEMU can
offer at all. So the port does without those three where it must. The
tick falls back to the local APIC timer in one-shot mode: the APIC's
clock is calibrated against the TSC over 20 ms once, on the boot core
(`lapic.calibrateTimer`; QEMU's runs at 1 GHz), and every tick is one
write of the initial-count register instead of the deadline MSR — the
same vector, the same handler, `lapic.tsc_deadline` deciding at
`initCore`. The hypervisor no longer requires next-RIP save: the exits
whose instruction has a fixed length (CPUID and RDMSR/WRMSR two bytes,
HLT one, VMMCALL three — compilers prefix none of them) are stepped by
hand when the VMCB does not say (`nextRip`), and port I/O carries its
own next RIP in EXITINFO2 either way. Nested paging and VGIF TCG has,
and with those the three hypervisor drills pass under emulation — the
moss guest and its passed-through devices included. All twenty-nine
rows pass under TCG on the Framework; the KVM gate is the fast one, and
what the box runs by default. PCIDs are the third absence, and the
reason they are still owed: this host's Linux hides PCID from KVM
guests as well (INVPCID shows, PCID does not), so no machine to hand
can exercise a tagged TLB, and an unverified TLB-tagging scheme is not
one to ship. The design is written down in ROADMAP for the day a host
can test it.

### AMD64 revalidation on the Framework (2026-10-19)

Running the port again after the ARM-only development stretch exposed
three independent assumptions that compilation had not checked:

- A fresh FXSAVE area cannot be all zero. FXRSTOR restores the x87
  control word and MXCSR along with the registers; zero unmasks every
  exception, including the precision exception from an ordinary inexact
  division. Font rendering stopped at `divss`, and JavaScript failed the
  same way. Fresh thread and vCPU state now has x87 control `0x037f`
  and MXCSR `0x1f80`, with register contents still clear. The IPC probe
  checks the initial MXCSR masks as well as vector survival across switches.
- Image sizes differ between ports. The AMD64 mshrun image was 8,159,232
  bytes before its 512 KB stack, already over an 8 MB child budget when
  combined. Init's default, local workers, shell children and remote
  stages now allow 12 MB. The kernel's fabric-root helper allows 2 MB,
  and the VM-node fabric service has the same explicit 16 MB budget as
  the ordinary fabric drill. Accounting still charges actual allocations
  through the parent chain; a larger limit does not allocate it in advance.
- On x86 QEMU exposes both firmware VGA and the virtio GPU. An unqualified
  QMP screendump captures VGA, which stayed at 1280x800 while the desktop
  rendered at 1280x1024 or changed resolution. The runner names its GPU
  `moss-gpu` and selects that device when capturing pixels. The editor
  also validates screenshot dimensions before sampling its window corners,
  so a display mismatch reports a failure instead of aborting the gate.

The native x86 host tests found a fourth issue before boot: Zig's native
assembler rejected a named register inside the collector's memory operand.
The spill uses a literal RAX base, constrained to its output pointer; RAX
is caller-saved, leaving the callee-saved roots intact. Both Debug and
ReleaseSafe host suites pass with that spelling.

At this checkpoint, the complete gates finished at 80/83 on AMD64 KVM
and 82/83 on aarch64 TCG; every ReleaseSafe kernel row passed on both.
The residual browser memory exhaustion, Settings placement race and shared
remote-page failure led to the follow-up repairs described below.
All three AMD64 failures reproduce with one runner worker. Native host
Debug and ReleaseSafe each pass 345 tests with three optional fixture
skips; shell tooling passes 20. These results do not establish native
Framework device support.

The lesson is a validation requirement: cross-compilation establishes
neither a port's runtime state nor the host tools' native-backend behavior.
Keep both architecture gates and both native host optimization modes in
the validation matrix. The recovery story and remaining emulator compatibility work are tracked
in ROADMAP's Landed and Open lists.

### Framework residual repairs (2026-10-20)

AMD64 now uses the existing demand-zero contract for image BSS. Spawn
charges the entire image against the user budget, while untouched pages
consume no frames. Non-present user data faults alone call `domain.faultIn`;
protection and instruction-fetch faults still terminate the domain. The
x86 page-table presence walk allocates nothing. Publishing a new present
entry reloads local CR3 without a synchronous shootdown: non-present entries
are not cached in the x86 TLB, and an IPI rendezvous can deadlock concurrent
fault handlers with interrupts masked. Kernel user copies touch lazy ranges;
DMA grants still populate all lazy pages before attaching the device.
The domain drill checks a denied page-table allocation rolls the frame back,
repeated faults allocate once, a cross-page copy touches both pages, DMA
population consumes the reservation once, and teardown returns every frame.
This lets the browser's second tab fit the existing 512 MB machine without
changing its budget or the quota/leak assertions.

Chrome replacement keeps the old top-bar or dock surface alive while opening
the replacement, transfers the compositor's strut to that new surface, then
destroys the old one. Settings cannot mistake the temporary absence of a
strut for a settled work area. No readiness delay or wire protocol changed;
the existing scale round-trip drill checks placement and chrome pixels.

Packet captures found the fabric timeout below the relay: TCP's sliding
window could emit more packets than the NIC's eight TX descriptors. `wireTx`
silently refused the excess, but `tcpOutput` advanced `snd_nxt` anyway. A
32 KB burst then recovered one missing segment per 200 ms timeout, exceeding
the fabric's three-second call deadline on fast KVM. TX admission now returns
through Ethernet, IP and TCP; a refused packet stays queued, and descriptor
completion/ticks retry it. FIN waits behind queued data. Loopback still
advances sequence bookkeeping before synchronous delivery/ACK. The lesson
is that a queued write is not a transmitted packet: a larger ring or deadline
would hide the accounting error, and slower TCG execution had hidden it too.
The `webfab` runner retains both nodes' packet captures for future failures.
The net drill now compares 32 KB wire and loopback transfers, exceeding the
eight-descriptor TX ring while checking synchronous delivery too.

A second, shared close race let a browser process exit while its pump was
inside a relay call. `destroy` now waits, releasing the host lock, until the
pump finishes IPC and record replay, sends the deferred goodbye and releases
the page slot. Broker cancellation follows replay too: cancelling earlier
would let a replayed open recreate resources after cleanup. Host deinit
stops the pump and waits for its final access before freeing host resources;
the pump stack remains mapped until domain exit because its thread still
returns through it. The page's "reaped" note follows destruction, and the
remote node must report close before logout. The existing watchdog remains.

The full ARM64 sweep then caught a session-wait handoff race in the
ReleaseSafe kernel row: the helper replied to Alice's wait before clearing
`wait_active`, so her caller could issue Bob's wait on another core and
receive "busy". The helper now snapshots its session and reply token,
finishes cleanup, releases the worker slot, then replies using that snapshot.
The next request may replace shared handoff fields as soon as it is accepted.
The existing users drill's consecutive waits exercise the boundary; refusals
now include their code in its diagnostic log. The lesson is that an IPC reply
publishes completion to the caller before the replying syscall returns.

`tools/validate.py` provides repeatable native, TCG smoke and full dual-port
runs with preflight checks and separate timestamped evidence directories.
It probes KVM acceleration and forbids fallback with `-Drequire-kvm` in
the AMD64 full gate, and records firmware hashes, tool versions, revision,
dirty state and commands, and preserves failed status while running the other
port. GitHub Actions defines native AMD64 Debug/ReleaseSafe and hosted TCG
smoke on both ports per change, manual run and weekly. The smoke image is
Ubuntu 26.04 with distro QEMU 10.2/OVMF and checksum-verified Limine 12.9.3.
Build and execution share `tools/check_filter.zig`: base names include their
ReleaseSafe row and explicit `+rs` names select only that row. Filtered checks
compile only selected kernels; interactive shell/login targets retain their
own dependencies. This avoids compiling both full 83-kernel sets (about 91 MB
per AMD64 variant) on a hosted smoke runner with limited disk and CPU.
A separately enabled dedicated AMD KVM runner can perform both full gates on
main and weekly; that job remains disabled pending hardware. Provisioning is
documented in tools/README.

Validation of the initial recovery: **83/83 AMD64 KVM and 83/83
ARM64 TCG**, four drills at a time, including all six ReleaseSafe rows.
Browser, chrome scale round trips and remote-page rendering/closure each
passed three isolated repetitions on each port. Users passed three per mode
on AMD64 and five per mode on ARM64. Native Debug and ReleaseSafe each pass
345 tests (three optional fixture skips); shell tooling passes 20 and the
validation helper passes five integration checks. The fast TCG smoke passes
10/10 rows on each port, using compositor pixel assertions.

The interactive `gui` drill also runs in TCG smoke. QEMU traces exposed
`virtio_input_queue_full` exactly around the second select-all: raw modifier
and A frames were dropped, producing either `MossxMossx` or a literal trailing
`v`. Buffered semantic traces confirmed the editor never received select-all;
this was input admission, not clipboard replacement. The gallery now opts into
`trace_input: true`: completed renders log a numbered acknowledgement with
no key or field contents. The driver waits for each semantic input's render,
then checks the same exact final state, password protection and two dialog
round trips. A wrong final state fails immediately. Raw QEMU key/overflow
traces remain in the evidence.

The acknowledgement run also exposed why the guest fell behind: after the
firmware console filled, every log line repainted a full screen while the
logger masked interrupts, about 0.9 seconds under AMD64 TCG. Waiting for each
render made that cost cross the existing 60-second watchdog. Console scrolls
now repaint only changed character cells, retaining every log line and the
same memory bound. The native pixel comparison covers the optimization; the
QEMU sequence still uses the original queues and watchdog. A QMP reply means
emulator acceptance, not guest consumption; harnesses must observe progress,
and kernel diagnostics must avoid needless MMIO under an interrupt lock.

The original full-gate metadata, source hashes and per-node captures are in
`zig-out/validation/20261020T124145.622370Z-full/`. The queue-overflow trace is
in `zig-out/validation/tcg-edit-overflow/`, and the acknowledged run before
the console fix in `zig-out/validation/tcg-edit-ack-before-console/`.
The final follow-up gates pass **83/83 AMD64 KVM and 83/83 ARM64 TCG**;
`zig-out/validation/20261020T140520.962134Z-full/` retains the final ARM64
run and an `amd64-final/` revalidation after sharing the build filter.
Native Debug and ReleaseSafe pass 347 tests with three optional fixture
skips; shell tooling passes 20 and validation-helper integration passes five.
The repaired AMD64 TCG gallery passes three repetitions alongside ReleaseSafe
storage, about 10 seconds per gallery run with no input-queue overflow. Expanded
TCG smoke passes 11/11 rows on each port, retained in
`zig-out/validation/20261020T144353.897429Z-smoke/`.

Boot contract (Phase 0): the bootable artifact is a raw arm64 Image (Linux
boot protocol) objcopy'd from the kernel ELF, which is kept for symbols and
debugging. The 64-byte Image header in `kernel/arch/aarch64/boot.zig` requests loading at
RAM base + `0x80000` (the link address, `0x40080000`); QEMU honors the
protocol by placing the DTB in RAM (observed at `0x48000000`) and passing its
physical address in `x0`, entering with MMU/caches off. QEMU `virt` provides
*no* DTB for plain ELF loads — that is why the Image header exists. Only core
0 runs at boot (secondaries arrive via PSCI in Phase 2).

The kernel links in the high half (39-bit VAs; TTBR1 space at
`0xffffff8000000000`, direct map virt = phys + that offset — see
`kernel/mem.zig`). The boot assembly parks non-zero cores, clears BSS, builds
one coarse L1 table (1GB blocks; shared by TTBR0-identity and TTBR1 since
both index identically), enables the MMU, and jumps to `kmain` high. `kmain`
then rebuilds TTBR1 from the devicetree's memory map with 4K-granular W^X
over the kernel image and disables TTBR0 walks (TCR.EPD0), dropping the
identity map.

**EL2 host (as built, 2026-09-02).** Entered at EL2 (`virtualization=on`),
the boot assembly first makes the core a VHE host — `HCR_EL2.E2H|TGE|RW`,
`ICC_SRE_EL2` — and nothing else changes: under E2H every EL1-named
system register the kernel writes (SCTLR, TCR, TTBRx, MAIR, VBAR, ELR,
SPSR, ESR, FAR, CPACR, CNTKCTL, CNTP_*) names its EL2 counterpart, the
`*E1` TLB invalidations apply to the EL2&0 regime, EL0 traps straight
to EL2 under TGE, and `eret` to EL0 works as before. Two things are
decided at run time: the PSCI conduit (HVC at EL1, SMC as the host — an
HVC would trap to ourselves; the SMC is spelled as an encoding because
the assembler wants an EL3 target) and the tick's line (CNTP at EL1 is
PPI 30; the same CNTP names reach the hypervisor physical timer at EL2,
PPI 26). Secondaries arrive at EL2 too and take the same path. Entered
at EL1 the kernel runs there unchanged; the whole check runs as the EL2
host under TCG (`-cpu cortex-a76`, which has VHE — the A72 does not).

HVF cannot host it: Apple's nested virtualization exposes an EL2
without VHE (ID_AA64MMFR1.VH = 0; the E2H bit reads back clear), and a
high-half kernel has no TTBR1 at a non-VHE EL2. `run-hvf` therefore
boots at EL1 as before; guests are a TCG-only affair until real
hardware. The move to a v8.2 CPU model also brought PAN; it is on (see
"Kernel model" and `kernel/arch/aarch64/uaccess.zig`).

## Virtual machines

**As built (2026-09-02, first cut).** `kernel/arch/aarch64/vm.zig` runs an EL1 guest
in its own stage-2 world; a userspace VMM owns it through the
**hypervisor capability**. `vm_create(hyp, pages)` allocates contiguous
frames (charged to the VMM's user account), builds a stage-2 table
(39-bit IPA, three levels, 4K pages, charged to its kernel-object
account) mapping them at IPA 0x40000000, and maps the same frames into
the VMM (unowned) so it can load the guest; `vm_set` names the entry
point; `vm_run` runs until an exit and reports it in x1..x5. A `vm` cap
is the object; dropping the last one (or teardown) waits for a run in
flight, invalidates the VMID's TLB entries, and returns tables and RAM.

Entering a guest is what VHE makes cheap: the guest's EL1 state goes in
through the `_EL12`/`_EL02` names (registers the host never uses for
itself), VTTBR_EL2 points at the VM's tables, the vGIC list registers
carry whatever is pending, HCR_EL2 drops TGE and raises VM (plus
IMO/FMO/AMO, DC so stage-1-off memory is still cacheable, TWI, TSC), and
an `eret` to EL1h lands in the guest. The host's callee-saved registers
are parked in the vCPU first. Every exception the guest raises arrives
at the host's ordinary vector table as "from a lower EL": the trap
handler sees the core's `vcpu` pointer set and hands the frame to
`vm.guestExit`, which restores the host's HCR before anything else,
saves the guest (GPRs from the frame, EL1 registers, ICH state), decides
the exit — a stage-2 data abort becomes `mmio_read`/`mmio_write` with
the decoded size, register and IPA (HPFAR + FAR); WFI, HVC, a trapped
SMC (the little PSCI we speak: VERSION answered in place, SYSTEM_OFF an
exit); a host interrupt is handled right there (`trap.handleIrq`,
scheduler and all, on the VMM thread's kernel stack) and reported as
`interrupted` — and then **rewrites the frame** so the trap's own `eret`
returns into `__guest_resume` at EL2h, which restores the parked host
context and returns from `__guest_enter`. A pending MMIO read completes
on the next `vm_run`, whose argument is the value.

The guest's clock is the virtual timer: CNTVOFF 0, CNTV_* live in the
EL1 registers, and its interrupt (PPI 27) fires physically at the host,
which masks the timer (IMASK) so the line drops and marks the vCPU;
the next entry puts a pending virtual PPI 27 into a free ICH_LR, and
the guest's ICC accesses — virtual under IMO — take it from there. No
distributor is emulated: list-register injection needs none, and a
guest that only uses the CPU interface (ours) never touches GICD/GICR.
The vector unit is saved around a run; the host's per-core pointer moved
to TPIDR_EL2 because TPIDR_EL1 is the one register VHE does not redirect
and a guest owns it — found the first time a guest exited with the
host's pointer nulled.

The drill: `user/vmm.zig` takes the hypervisor cap and the boot archive,
builds an 8M VM, copies `img/guest-hello` (`guest/hello.zig`: a
bare-metal EL1 program with its own vectors, linked at the RAM base,
raw binary) into it and runs the loop: UART stores (IPA 0x09000000)
become `guest>` log lines, WFI sleeps a tick, PSCI power-off ends it.
The guest says hello, counts three ticks, powers off; the VMM exits 0
only then.

**A moss kernel as a guest (as built, 2026-09-02).** The VMM's second
mode loads `img/moss-guest` — the same kernel, built to boot the
`guest` profile from its own archive (which lacks only the guest kernel
itself), packed into the host's archive — by the Linux Image protocol at
RAM+0x80000, writes it a flattened devicetree (memory, `chosen`
bootargs, PSCI with `method = "hvc"`, and for a pool node the PCIe host
below), and emulates what a kernel boot touches: a PL011 whose data
register becomes `guest|` log lines, and the GICv3 distributor and one
redistributor as a plain register file (writes remembered, reads given
back, WAKER reporting the core awake) — enough for a guest that takes
its interrupts through the (virtual) CPU interface, which needs no
distributor semantics for list-register injection. PSCI over HVC is
answered in the hypervisor like the trapped SMC: VERSION, SYSTEM_OFF an
exit, CPU_ON refused with INVALID_PARAMETERS so the guest's SMP
bring-up stops at one core without complaint. The EL1 kernel ticks on
the virtual timer (PPI 27) precisely so that a hypervisor can hand it
the real one; a vCPU idling in WFI sleeps in the kernel on a per-VM
notification that timer fires and device interrupts signal (`vm.run`
loops; the VMM never sees the idle).

**Device passthrough and the pool node (as built, 2026-09-02).** The
VMM's third mode is handed devices over its boot channel and presents
them to the guest on an emulated PCIe bus (ECAM at IPA 0x3f000000, a
32-bit MMIO window, INTx base SPI 3 in the guest's devicetree): config
space reads come from the real device's config page (the cap's), the
command register is read-only, only the virtio BAR exists and it is
virtual — sized from the real one, placed by the guest — and when the
guest writes its address the VMM calls `vm_attach_device`. That maps
the BAR's pages into the guest's stage 2 (device attributes), binds
the device's SMMU stream to **stage 2** (`smmu.attachStage2`: STE
config 0b110, VTTB = the VM's tables, VMID = the VM's, S2R recording
faults), and routes the device's LPI into the guest (`irq.bindGuest`
→ `vm.injectSpi`: a pending bit, the VM's notification, an SGI to the
core running the vCPU; the next entry puts the virtual SPI in a free
list register, no duplicate while the guest holds one — a virtio driver
drains its device anyway). The guest sees wired INTx (its devicetree's
INTx rotation, the same formula its kernel uses) while the real device
keeps the host's MSI-X: the guest's transport sees the capability
enabled and points config and queues at vector 0, whose message the
host routed to an LPI. The MSI write is DMA too, so the ITS doorbell
page is in every VM's stage 2 at itself. The guest kernel's DMA
addresses are IPAs (it finds no SMMU in its devicetree), which is
exactly what stage 2 translates: a passed-through device reaches the
guest's memory and nothing else. The `vmnode` test: node 1 comes up on
the machine's first NIC and entropy device; the VMM gets the second of
each; the guest, told `node=2`, runs the same joiner path a physical
node does, joins node 1, and a remote spawn placed on it answers an
RPC. One box, two pool nodes.

Lessons, each bought by a symptom: (1) VMPIDR_EL2 must be set — a
kernel guest parks every core but affinity 0, and it read the physical
core the VMM thread landed on. (2) HCR_EL2.DC forces the guest's stage
1 off; the high-half kernel entry became an address-size fault on a
"physical" address of 0xffffff80.... (3) Masking a fired virtual timer
with IMASK needs the host to lift the mask once the guest has moved its
compare value — a kernel rearms the countdown and never rewrites the
control register — and to do it at *exit*, on the core the timer lives
on: the first cut unmasked at entry only, and the vCPU's idle wait
blocked with the timer masked, four ticks in sixty seconds. (4) SP_EL0
must be restored on entry: a guest interrupted in user code otherwise
resumes on the VMM's user stack — two services died at PC 0 at once,
and a struct copied by value lost a field. (5) The guest's vector
registers are per-vCPU state; the VMM's own NEON between runs clobbered
them mid-memcpy. (6) QEMU's virtio completes a request synchronously
with the kick, so a passthrough can *seem* to work with no interrupt
path at all; the LPI-to-SPI injection was proven only by a driver that
waited.

**Several vCPUs (as built, 2026-09-02).** A VM has up to four vCPUs,
each a `Vcpu` with its own registers, EL1 state, vGIC state (VMCR,
AP1R0, list registers), pending timer/SGI/SPI bits, notification for
its idle wait, and vector registers; `vm_run` names the vCPU. vCPU 0
runs first. PSCI CPU_ON from the guest resets the target vCPU with the
requested entry and context in x0, marks it online, answers SUCCESS to
the caller and hands the caller a `cpu_on` exit — the VMM starts a
thread that runs `vm_run` for the new vCPU (the guest's own SMP
bring-up then sees it check in, exactly as a physical secondary does:
same `_secondary_start`, same devicetree-less loop until CPU_ON says
INVALID_PARAMETERS). Each vCPU reads its index as MPIDR Aff0
(VMPIDR_EL2). SGIs: the virtual CPU interface has no SGI generation,
so a guest write to ICC_SGI1R_EL1 traps (EC 0x18); the hypervisor
decodes the target list (bit i = Aff0 i, IRM = all but self), pends the
SGI on each targeted vCPU, wakes an idle one and kicks a running one
with a host SGI, and the next entry fills a list register. Device SPIs
go to vCPU 0, as a moss guest routes them. The redistributor shadow in
the VMM is per vCPU. One thing the second core exposed: a vCPU's
virtual timer lives in whichever core's CNTV registers it was last
loaded into, and another vCPU may take that core, so the timekeeper's
tick watches every descheduled vCPU's deadline and pends its timer
when it passes. Another: CNTHCTL_EL2 as written for the host's own
EL0 (E2H layout bits 0,1) does not let a *guest's* EL1/EL0 read the
physical counter; EL1PCTEN (bit 10) does, and a user program's
`cycles()` inside the guest was the first to trap. Both VM drills
boot the moss guest on four cores; the pool node got faster for it.
Guests run under TCG only: HVF's nested EL2 has no VHE.

**PSCI is the VMM's (as built, 2026-09-02).** A guest's firmware
interface — on this architecture PSCI: VERSION, CPU_ON, SYSTEM_OFF —
is not answered by the kernel any more. An HVC, and a trapped SMC,
reach the VMM as `hvc`/`smc` exits carrying x0..x3, and the next
`vm_run`'s resume value becomes the guest's x0, the same completion
path an MMIO load uses. The kernel keeps one mechanism, `vm_cpu_on`:
reset a vCPU at an entry with a context in x0 and mark it online. The
VMM decides what CPU_ON means (a vCPU quota, a thread of its own),
what power-off means (the VM ends), and what to say to everything else
(NOT_SUPPORTED). This restores the interposition ideal at the VM
boundary — the monitor is the authority — and it is what portability
wants: PSCI over HVC is ARM's spelling of "start this processor at
this address"; x86 spells it INIT/SIPI through a local APIC the VMM
emulates, RISC-V spells it SBI over `ecall`. A port changes the exit
decoder's few lines, not policy in the kernel, and a foreign guest's
further requests (suspend, affinity, reset) land in a program that can
be changed without touching the kernel.

## Zig conventions

- Version pinned in `build.zig.zon`; bumps are deliberate, standalone commits.
- `build.zig` is the entire build: kernel, userspace, images, QEMU targets.
- Kernel code avoids FP/SIMD (enforced by disabled target features): CPACR
  resets with FP trapped and trap handlers won't save vector state.
- All Zig code runs with the MMU on: boot.zig enables it (coarse map) before
  jumping to kmain, so compiled code never touches Device-typed memory where
  unaligned accesses fault. Pre-MMU work is confined to the hand-written,
  aligned assembly in boot.zig — keep it that way, or bring `strict_align`
  back.
- `shared/` may not import kernel or userspace code and may not allocate; it
  must compile for every target including `thumb-freestanding` leaf nodes.
- Kernel code allocates only through the quota-accounted kernel allocator —
  no hidden allocation, no global general-purpose heap.
- Assembly may only call `export`/`callconv(.c)` functions, never a
  Zig-calling-convention function or function pointer: Zig's unspecified
  convention is free to add hidden parameters (and does, in Debug builds —
  an error-trace pointer in x0). The thread trampoline learned this the hard
  way; entry points reached from asm go through C-ABI shims like
  `schedThreadRun`.
- An `asm` expression without `volatile` is a pure function of its inputs
  to the optimizer: it may be moved past other code, merged with an
  identical read, or hoisted. That is right for constants (CNTFRQ,
  CurrentEL, ID registers) and wrong for anything the machine changes
  under you — DAIF, the per-core pointer in TPIDR, ESR/FAR, TCR — which
  must be `asm volatile`. Lesson paid for (2026-09-03), found the day a
  ReleaseSafe kernel first ran the suite: `lockIrqSave`'s `mrs daif` was
  moved *after* its `msr daifset`, so every unlock restored interrupts
  masked; core 0 took not a single interrupt after boot while the
  secondaries (whose idle path unmasked explicitly) ticked on, and the
  Debug kernel — which never reorders — had hidden it for the project's
  whole life. The gate now runs the kernel-heavy drills under a
  ReleaseSafe kernel as well (`+rs` in the check output).

**Domain slot reservation during spawn (2026-09-12).** A full gate caught a
latent concurrent-spawn race in the non-GUI `flogin` drill: `init` faulted
in the first `mapUserPageTagged` page-table walk with a zero root physical
address. `allocSlot` held a lock while selecting a slot but left its state
`unused` until the entire image was mapped. A second spawner could therefore
reserve and zero the same Domain while the first was building it. Slots now
enter `constructing` under the slot lock, with their parent recorded there,
and return to `unused` only after failed-spawn cleanup finishes. Parent
revocation and final child publication/thread enqueue share that lock: a
child cannot become live after its dying parent's subtree walk, and a
constructing child delays parent-account reclamation until rollback. Image
mapping and rollback remain outside the lock. The domain drill deterministically
reserves two unfinished domains, checks distinct identities, then exercises
rollback/reuse and early core-reservation/bad-image failures under its existing
byte-identical pmem and zero-quota gate. The lesson is to reserve identity
before exposing a construction window; protecting only the slot search does
not protect its lifetime.
