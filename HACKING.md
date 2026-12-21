# Hacking on moss

The practical companion to [ROADMAP.md](ROADMAP.md) (what was decided) and
[DESIGN.md](DESIGN.md) (how it works). This file is about getting things
done without rediscovering the sharp edges.

## Build & run

- Zig is **pinned** (0.16.0, `mise.toml` + `build.zig.zon`). Version bumps
  are deliberate, standalone commits — kernel code touches the parts of the
  language that churn.
- `zig build` produces `zig-out/bin/moss-kernel.bin` (a raw arm64 Image;
  the `.elf` sits beside it for symbols) plus every user program. User
  programs build ReleaseSafe by default (`-Duser-optimize` overrides);
  the kernel follows `-Doptimize` (Debug default — ReleaseFast kernel is
  untested territory). Benchmark numbers are meaningless from a Debug
  userspace; that mistake cost a 5x mystery once.
- `zig build check` is the gate: every drill in build.zig's `variants` list under QEMU plus host unit
  tests, then the kernel-heavy drills once more under a **ReleaseSafe
  kernel** (the `+rs` rows), several drills at a time (`-Djobs=N`,
  default half the idle cores, 3 to 8; `-Djobs=1` for flake hunts). Run it before
  committing. Logs land in `zig-out/check/` (`<name>-1.log`,
  `<name>+rs-1.log`). `-Donly=fs,ipc+rs` runs just those; `-Dsoak=10`
  runs each test ten times and stops at the first failure, leaving its
  log (also copied to `<label>-failed.log`, which a rerun does not
  overwrite) — the way to chase an intermittent one. `-Doptimize=ReleaseSafe`
  runs the whole suite optimized.
- **The `+1x` rows: the Pi's desktop.** Every GUI drill runs a session
  at the home skeleton's 1.5× text on QEMU's 1280×1024 monitor; the
  Raspberry Pi 5 runs 1.0× on 1920×1080, and windows went wrong only
  there. A `+1x` row (`guishell+1x`, both ports; build.zig's
  `onex_variants`) boots the same drill as the Pi gets both: an archive
  whose `conf/skel/font.msh` is `boot/conf/skel/font-1x.msh` (packed by
  `mkmarc --base`, the one difference), so the user's saved scale is
  1.0 from the first login and the top bar pushes it to fontsvc as it
  does a Pi user's; and a GPU whose EDID says 1920×1080 (the runner's
  `gpuDevice()`), which the compositor boots at. No application knows.
  In the runner, `onex` is true for the row, `screenW()`/`screenH()`
  are the boot output (`scanout_w`/`h`, which `clickScanout` divides
  by, follow them), and `sessionFontLine()` is the scale line to wait
  for. A drill that runs as a `+1x` row reads every position from the
  log (`gui: widget`, `gui: dots`, `dock: item`, `topbar: button`, a
  unit's own `[name] gui: dots` through `unitDots`) and every size from
  those functions, never 1280, 1024 or 1.5 written down; a drill whose
  steps depend on the scale (`guishellro` steps 1.0→1.5→1.0 there) or
  on the boot mode (`display`'s wider mode is 1920×1200 there) says so
  with `onex`. Screenshots are named for the row (`shotPath`:
  `settings+1x.ppm`), since a row and its twins run at once. To add a
  row: its name in `onex_variants`, then run it and the plain row.
- **Layout faults fail every drill** (`layoutFault` in the runner, at
  both scales): `wf: window outside the work area` (the window frame,
  when a window it makes is not wholly between the bars) and `gui:
  squeezed <kind> "<label>" needs N px, given M` (the widget runtime,
  when a button, switch or one-line label is painted narrower than its
  content). A label that may be long and is meant to be cut belongs
  in a `wrap: true` label or a list, not a one-line label.
- `-Darch=x86_64` builds the x86_64 port (VT-d as the IOMMU, AMD-V as
  the hypervisor, the log on the framebuffer as well as the serial
  port) — the kernel ELF and every program. `zig build
  -Darch=x86_64 run` boots it on OVMF + Limine (KVM when the host has
  it, else TCG) from a directory QEMU exposes as a FAT volume; it wants
  Limine's `BOOTX64.EFI` (`-Dlimine=DIR`, default the host's share dir)
  and the x86_64 OVMF images beside QEMU (`-Dovmf`, `-Dovmf-vars`).
  `zig build -Darch=x86_64 check` runs every drill and the
  six `+rs` rows on the port the same way, plus the host tests; add
  `-Dtcg` to leave KVM out (QEMU's own emulation — slower, the CPU
  model `max` with what TCG has: no TSC-deadline timer, no PCIDs, no
  next-RIP save in SVM — and the way the x86_64 gate runs on an
  Apple-silicon host); the
  runner's `--arch x86_64` composes a boot directory per drill under
  `zig-out/check/esp-<name>/`. Syscall ABI on x86_64: rax = number,
  rdi rsi rdx r10 r8 r9 r12 r13 the argument and result slots (rcx and
  r11 are the instruction's); the kernel's `frame.arg(i)`/`set(i)` and
  `syscallNumber()` are the same on both ports.
- `zig build -Dhvf check` (and `run-gui -Dhvf`): the aarch64 drills under
  Hypervisor.framework instead of TCG — `-cpu host`, QEMU's emulated GIC
  with an ITS (`kernel-irqchip=off,its=on`; the hardware vGIC has no ITS
  and puts every device on four shared INTx lines, which the kernel binds
  one device each), no EL2, so the runner skips vm/guest/vmnode/nodevm,
  and `pan` (HVF reports PAN and lets the access through).
  Ten to twenty times the speed: the graphical seat drill 0.6 s (4.4 under
  TCG), fs 1.0 (3.0). TCG stays the gate — deterministic, and the one with
  a hypervisor; HVF is how a drill is seen at the speed a user would run
  it, and how run-gui should be driven by hand.
- Interactive boots: `run` (TCG), `run-hvf` (Apple Silicon acceleration),
  `run-blk` (adds a scratch virtio disk), `run-net` (slirp + a guestfwd
  echo at 10.0.2.100:9000), `run-cluster` (two nodes on a socket segment),
  and `run-shell` — your terminal becomes msh, no flags needed (type
  `help`; kernel log lands in zig-out/shell-kernel.log; the `exit`
  command powers the machine off — Ctrl-C goes to the guest, not QEMU).

## Validating both ports

Use `python3 tools/validate.py host` for native Debug and ReleaseSafe,
`python3 tools/validate.py smoke` for both ports under TCG, and
`python3 tools/validate.py full` for the complete AMD64 KVM and ARM64 TCG
gates. Python 3.11+ is required. The runtime modes default to two drill
workers (`--jobs 1` for isolation). They check Zig, QEMU, loader and
firmware first; `full` also probes actual KVM acceleration and nested AMD-V.
Each invocation retains metadata, commands, timings, build output, serial
logs, pixel captures and packet captures in a fresh timestamped directory
under `zig-out/validation/`. A failed phase stays failed while the other
architecture still runs. The helper serializes invocations: the gates share
ports and `zig-out/check`. Do not run a raw gate alongside it.

The underlying commands remain `zig build -Darch=x86_64 check` and
`zig build check`; archive the first port's evidence before the second.
`zig build test` and `zig build test -Doptimize=ReleaseSafe` exercise the
native host compiler: cross-compiling on a Mac does not cover Zig's native
x86 backend. See [tools/README.md](tools/README.md#repeatable-validation)
for hosted native/TCG CI and optional full KVM runner provisioning. Smoke
includes compositor pixels and the interactive gallery. The gallery uses
`trace_input: true` to log a render sequence acknowledgement after each
semantic key; the runner waits for it before sending the next chord. QMP
acceptance does not mean the guest drained its bounded input queue. The
trace contains sequence numbers, never keystrokes or field contents.
The gallery's raw QEMU input/overflow trace is `gui-qmp-keys.log`.
For AMD64 failures, a user-mode SIMD exception at ordinary arithmetic
can mean bad initial MXCSR masks, not unsupported instructions. A
1280x800 QMP capture while virtio-gpu logs 1280x1024 can mean the wrong
display was captured. A spawn refusal can be the child's own image
plus stack exceeding its budget even when the parent's ledger has
plenty of room. Check those before changing a timeout or a global pool.
The `webfab` drill keeps `webfab-node1.pcap` and `webfab-node2.pcap`:
a transmit-ring refusal must leave TCP bytes queued, rather than advancing
`snd_nxt` past a packet the NIC never accepted. Hardware acceleration can
make a burst outrun descriptor completion even when TCG hides it.

## Adding things

**A syscall**: number + doc in `shared/lib.zig` (`Syscall` enum) → dispatch
arm + implementation in `kernel/syscall.zig` (args are `frame.arg(0..6)`,
results `frame.set(i, v)` — slots the port maps to registers) → wrapper in `user/usys.zig`. Anything
that names a kernel object goes through a capability lookup — no syscall
takes a raw object id. A syscall that reads a user buffer checks
`userRangeOk`; one that WRITES a user buffer checks `userRangeWritable`
(text and the granted blob are read-only to EL1 too — a kernel store there
is a panic the caller provoked). The check and the copy both sit between
`domain.uaccessEnter(d)` and `uaccessLeave`: the check backs the .bss
pages in the range or refuses ones the domain decommitted (`fault`), and
the pin is what an `shm_unmap` or a `mem_decommit` on another core waits
for before it unmaps — a copy whose check ran outside the pin can be
left writing into a page that is gone, an EL1 abort.

**A user program**: new file in `user/` opening with
`comptime { asm (usys.imageHeader("name")); }` (the MOSS header and
the entry, generated per port; the name is the child's domain name and
must match the catalog) and the `uPanic` handler copied from any
existing one; `umain(log handle, channel handle, arg, boot archive va,
boot archive len)` is a C function — the kernel places the arguments
per the port's ABI (x0..x4 / rdi..r8). A large static the program
grows into (a heap, an arena, a decoder's work area) is marked
`linksection(usys.reserved)`, page-aligned and whole pages: the image
then declares it reserved (the header's `commit_size`), spawn charges
none of it, and the program commits it as it uses it — a
`mosslib.commit.Region` over it (`usys.reservedRegion`) and an
allocator that grows through it (`heapalloc.initBacked`,
`js.vm.Limits.backing`, `commit.Bump`, `pool.Grown`), or
`usys.Once` / `usys.memCommit` for a table, stack or cache used whole
the first time a program needs it. A touch of a reserved page never
committed kills the program (`shared.exit_uncommitted`, "touched
uncommitted memory" in the log). Every page spawn does commit is
promised a frame (DESIGN, "Committed memory: every committed page
promised"), so a static of the ordinary .bss costs the machine a frame
from spawn whether it is touched or not: anything over a few tens of
KB that only some runs of the program use belongs in the reserve. A
static's literal must be all zero (`.{}` with a non-zero default puts
it in the image's bytes), and so must a big record's reset: assign it
field by field (`webhost.resetDefaults`), never `x.* = .{…}`, which is
a copy of a constant of its whole size in the image. Nothing else in a program is
port-specific: `usys.cycles()`/`cycleHz()` for the clock,
`usys.barrier()` between a virtio ring write and the doorbell →
add to `user_progs` in `build.zig` and to the `shared.ImageId` catalog,
both by name (nothing is order-coupled: the image becomes `img/<name>`
in the boot archive). To spawn it from userspace, stage it with
`loader.Stage.load(...)` from the granted archive and pass the stage's
shm handle to `usys.spawn`; kernel boot drivers use `img(.name)`.

**A board device** (anything in the devicetree that is not on a PCI
bus): a row in `user/dtsvc.zig`'s `known` table (its `compatible`, the
`shared.DeviceKind` it becomes — add one if it is a new kind and let
`sysPlatformRegister` accept it — and whether its driver takes the
interrupt), a driver program that receives it as
`setup.device(.kind)` and maps it with `usys.mmioMap`, and a unit file
giving it `{ tag: device, device: kind }`. Nothing in the kernel
changes: it does not know what the device is. `lib/dt.zig` is the
parser (host-tested; `zig test lib/dt.zig`); to check a lookup against
a real board, fetch its blob (`tools/fetch-rpi5-dtb.sh`) and
`dtc -I dtb -O dts` it.

**A unit** (anything init starts): a file `boot/conf/units/<name>.msh` —
an mshl record with `image`, optional `arg`/`budget` (`kobj`, `user`,
`cpu` in permille of a core or `"25%"`)/`cores` (a partition)/`grant`/`restart` (`{ max: N, period: S }`: a life of S seconds refills it)/`instead` (the unit started in its place when it is out of restarts)/`words` (a `script`'s `$args`),
`give` lines (`{ tag: device, device: blk }`, `{ tag: disk, unit: blk }`,
`{ tag: disk, unit: blk-parts, part: 1 }` for one partition of a disk,
`{ tag: devreset, unit: soc-reset, reset: 43 }` for one reset line (as `pin:` and `clock:` are one pin and one clock),
`{ tag: disk, root: ramblk }` for the partition the boot's `root=` names (the named unit's disk when it names none; with `unlock: sysvol`, that partition's volume key and sectors from the key service),
`{ tag: bus, unit: pcie-rp1 }` for the driver of the bus a device sits behind (`BusReq`: ready, bus mastering, arming and acknowledging the device's interrupt),
`{ tag: disk, boot: blk }` for the firmware's boot partition beside that system partition (no stand-in: with no `root=` the give fails),
`{ tag: trust, file: conf/update.key }` for a file of the archive as a buffer of its own under a tag (here whose updates the update service takes; `profiles:` / `except:` on a give choose between two by boot profile),
`{ tag: buf, shm: 1 }`, `{ secret: conf/x.key }` (a `secret:` or `file:` give is copied through the unit's `buf`, which must be listed too), `{ tag: view, fs: p,
ro: true }`, `{ tag: net, netview: net }`, `{ tag: init, self: true }`,
`{ tag: console, session: true }` for one of a session's own caps; add
`index: 1` to pick the second device of a kind or to file a cap as the
receiver's second of that tag), and `profiles: [system, ...]` (the
profiles under which the unit starts at boot — there is no `start:`
key; a unit with no `profiles` starts only when something `give`s its
channel or an `after:` step names it) / `essential: true`
/ `certify` (with `seeds: [..]`, members the fabric dials once
certified) / `node: boot` (the boot's `node=N` becomes the program's
node: arg = role | node << 8, and the certification names it) /
`install` / `partitions: true` (a partition service init asks for the `root=` partition) / `early: true` (started before the profile's other eager units) / `run: true` (the unit is also a program the shell can `run`
under its name: init writes a manifest for it into the store) as
needed — added to the boot-file list in
`build.zig`. A step that starts `after:` another must list the
`profiles` it belongs to, or it never starts. The program takes
it all with `boot.take`. A run tool's unit file becomes its manifest in
the store (`img/<name>.msh`: digest, `grant`, `give`; `fs: arg` = the
run argument) when init installs the images. Services reachable by
`connect` are units named after `shared.ServiceId`.

**A graphical application**: add an explicit `app` block to its session
unit (`boot/conf/sessiongui/<unit>.msh`, or the user's `conf/units/`):

```msh
app: {
  name: "Editor"
  description: "Create and edit text documents in tabs"
  icon: file-text
  window: "Editor"
  dock: true
  order: 50
}
```

The unit filename is the launch identity, bounded to 16 ASCII letters,
digits, hyphens or underscores. The required display fields are bounded
UTF-8: `name` 48 bytes, `description` 128, `icon` 24 (an existing symbolic
icon), and `window` 16 (the compositor's restore title). Empty values,
control bytes and overlong values are refused, not truncated. `dock`
defaults to false; `order` defaults to 1000 and accepts 0–65535. Metadata
belongs to the unit because several apps may share one executable image.
Units without it remain services and are omitted from application discovery.
A give may be `optional: true` — a device the machine lacks (`{ tag:
device, device: net, index: 1, optional: true }`), a settings view on a
boot with no disk — and is then skipped with a log line rather than
failing the unit; the program sees the tag absent. A give may also be
`unattended: true` or `false`: made only on a boot whose arguments say
`unattended`, or only on one that does not. A service's control
endpoint (the compositor's `display_control`, the network service's
`net_control`) is minted by the service, handed to init with `ready`,
and given on with `{ tag: …, unit: …, control: true }`.
A view give (`fs:` or `session:`) with `names: true` is names only:
the folder's listing and nothing else (`shared.derive_names`, refused
by the filesystem service for every other request) — the msh
checker's `{ tag: programs, session: store, names: true, index: 1 }`.
A unit that may need a plain service again after that service's
domain ended (the Editor and its checker) holds `{ tag: again, self:
true }`: an end of init's channel badged for it on which init answers
`reintroduce` (the unit's own `{ unit: ... }` give, from the instance
that is up, started for it if need be) and refuses everything else;
the Editor's `user/checker.zig` is the pattern.
A service that must know WHICH unit is calling says `named: true` in
its own unit file (the notice service does): init then keeps its
channel to itself, refuses `connect_named` for it (`dial`, `launch`,
`start`), and makes each give of it by introducing the receiving unit
to the service by name (`IntroReq` on badge 0, the one end only init
holds); the service mints an end, files the badge under that name,
and init hands the end on. Such a service reads badge 0 as init and
serves only badges it minted, and replies to everything by its recv
token (it holds waits). A unit that should exist only in a drill's
session says `drill: true` (set 1) or `drill: N` (1 to 7) and is kept
only in a session whose manager's `arg` bits 10-12 name that set
(0x400 `usersvc-notices`, 0x800 `usersvc-noticeprefs`, 0xC00
`usersvc-noticehub`, 0x1000 `usersvc-noticefab`, 0x1400
`usersvc-noticetime`). A give with
`prefs: true` asks a named service for its preferences end
(`introduce_prefs`), as `control: true` asks for its control end, and
`alarms: true` for a poster's end that may set alarms
(`introduce_alarms`: the notice service's, for the Clock). A drill unit
may be lazy (no `profiles`) and started by the drill's eager one with
`launch` (`timepost`, `noticepress`). A new profile also needs its
name in `shared.BootProfile`. A
drill row may reuse another variant's kernel with its own profile
(`noticeprefs` on `notices`, in build.zig beside the `+gicv2` rows);
its profile must also be in `apply`'s and `rngd`'s `profiles:`. A
two-node drill (`noticefab`, `browse`, `fabsignal`) has a runner
function of its own that boots both QEMUs on one segment (node 1
listens, node 2 connects) and reads node 1's log; node 2's script is
reached from node 1 by name through the fabric (`dial 2 NAME`), which
is how one script sequences both machines.
Keys for hardware that is tried before it is trusted (the Pi's
display driver, DESIGN "The Pi's display controller, stage 2" and "The
standing display"):
`trial: NAME` starts a unit only at a boot whose arguments say
`try=NAME` and `once`, after the `once` unit (sysupdate) answers that
the standing line is back on the disk; `not_with: [A, B]` (eight names
at most) keeps a unit from being up beside those (either way round), and
a trial this boot will run wins over any unit it excludes, up or not;
`display: NAME` starts a unit only at a boot whose arguments choose
that display (`display=NAME`, a settable flag in `lib/bootflags`, whose
`displays` list a new name must join) or choose none; `guard: PATH`
(with `guard_note:` for the notice) keeps a unit down while PATH
exists under the filesystem's root, said in the log and posted to the
administrators: the unit writes PATH before what could leave the
machine unusable and removes it once it has confirmed it works; and a
give marked
`late: true` is made not at the receiver's start but once the system is
up (and at each start after), over a channel only init can call
(`CapTag.late`, read by a thread of the receiver's): for a dependency
that must not hold up the receiver's own start. Each display trial
unit (`hvs`, `hvs565`, `hvsown`, `hvsiommu`, `hvsrefuse`, `hvspoll`)
needs its own optional late `flip` give in screen.msh, its name in the
others' and the standing unit's (`hvsflip`) `not_with`, `hvsflip` in
its own, and its file in build.zig's unit list (`not_with` holds
eight names and the trials' lists are full: a ninth trial means
raising init's `not_with` capacity first, since a name past it is
dropped); a trial that may send the firmware anything is
given `{ tag: firmware, control: true }` and the others are not. A
trial that takes the vertical blank by interrupt (all but `hvspoll`)
is given both pixel valves (`device: pixelvalve`, index 0 and 1,
optional) and declines without them; one that polls says so by arg
bit 7, never by leaving the valves out.
The compositor's top layer (`GpuReq.top_layer`) is granted only on the
seat's control endpoint, to a titleless surface the caller made on its
ordinary channel; it is never focused and is not shown while a trusted
surface is up. The bar's banners are its only users.
Inside a GUI program's `update`, `echo` output is discarded (the runtime
drops the interpreter's output between events), so a diagnostic there
says nothing: log from the Zig command the script calls, or `echo`
after `gui` returns. Machine-wide ceilings a desktop can reach, each
logged when hit: the kernel's shared-memory objects (`max_shms`, 128)
and bytes (`shm_account`, 128 MB), the filesystem's derived views
(`max_views`, 64), a domain's mapping windows (`max_mappings`), and
the system init's user budget (`root.zig`, 96 MB) — a spawn refusal
prints the account chain; a refused shared buffer prints the ledger.
A unit's `grant: [hypervisor]` (a VMM) is parsed by the system init
only and honoured by the kernel only when the spawner holds the cap;
root has it from the kernel. A session app that must start or stop one
of the MACHINE's units (a guest node's VMM) takes `{ tag: sysinit,
session: true, optional: true }` — the session manager passes the
machine's init to an administrator's session — and calls
`machine-launch` / `machine-unit-up` / `machine-unit-stop`; its own
`init` is the session's. Reading init's unit list needs two pages (105
units, 64 per page).
A unit's `grant: [introspect]` (the machine's ledger, `domain_list`;
the machine's log, `log_read`) is honoured by the system init as
written and by a session init only for an administrator's session; a
non-admin session logs the refusal and the unit runs without it
(Activity's System tab and Console say so). Note that Console's own
notes are log lines too: a command that logs on every call would feed
itself a new line per tick, so `log-rows` logs on changes only.
The log's lock also covers the kept ring (kernel/log.zig, the end of
the file): every line is appended there too, framed, under the same
lock, with no allocation and work bounded by the line. Anything added
to the log path keeps that: no lock taken inside it, no logging from
it. A drill that crosses a reset in one QEMU sets `.warm = true`: its
second run reads the log after the first run's pass line.
A new session app also changes one runner constant, `launcher_ready_line`
in `tools/runner.zig` (the launcher logs how many apps it found), and is
listed in `build.zig`'s archive files with its script.
Init's `apps {start}` request fills a supplied shared buffer with
`shared.apps.Record`s and returns `{n,total,next}`; `next:0` completes the
catalog. Reading it never starts an app. Launch still uses `connect_named`
and the unit's existing grants; metadata conveys no additional authority.
Run `zig build fmt-test lint-test ls-test` after changing these manifests.

**A container kind** (how children are placed): `lib/ui/layout.zig`'s
`Engine`, with a test on its struct tree; the mshl runtime's `MshlTree`
adapter in `user/guicmds.zig` maps the record's `kind` to it.

**A widget**: its model — geometry, layout, state, hit arithmetic —
goes in `lib/ui/<name>.zig` with its tests, and its painter goes in
`lib/ui/paint.zig` as a function of a `Brush` (canvas, typeface,
palette, icon cache) and that model, with a pixel test on a
`typeface.Fixed` face (the `Bench` there is the pattern). Register new
modules in `lib/ui.zig`; `zig build test` runs it all on the host with
no QEMU. Toolkit code may import only `std` and its siblings: no
`shared` (the wire), no key bytes, no surface. A program paints it with
`ui.paint.<widget>(wf.brush(), …)` — `user/widgets.zig` is the binding
for native controls, `user/guicmds.zig` for the mshl tree (the desktop
chrome is `user/guibar.zig` and `user/guidock.zig`); if the widget needs
a key, map the byte to a semantic command there (`textkeys.textCommand`
is the pattern: the one table the chrome's fields and a web page's form
fields share, so a rule lands in both).

**A window header** (tabs, a path, a field in the title row beside the
dots): an msh application puts `header:` on its view's root
(`docs/commands/gui.md`, "The header"; the fit rule is there: the
runtime keeps `wf.headerGrab()` of the row free to drag by, and puts a
header that does not fit under the title row, saying so in the log).
A Zig program filling a header leaves `wf.headerGrab()` unclaimed too. A Zig
application on `user/windowframe.zig` calls `wf.drawChromeHeader(title)`
in place of `wf.drawChrome(title)`: it draws the bar and the dots, sets
`title_h`, keeps `title` as the surface's name and answers the rect to
fill (null on a trusted window, which then has the plain frame). Paint
into that rect, and each render call `wf.holdHeader(r)` for every part
that is a widget: a press there comes back from `wf.onPointer` as
`.content`, and everything else in the row drags the window and
double-clicks to maximize it. Hold only what a widget takes
(`ui.paint.tabStripUsed`, `tabstrip.drawInHeader`), not the rect, or
the row cannot be dragged. Log `wf.grabPoint()` with the window's
geometry (the Editor's `editor: frame … grab=X,Y`, the runtime's `gui:
dots … grab=X,Y`): a drill that drags or double-clicks the title row
grabs there, never at the row's middle, which may be a tab. A trusted
surface (`passform`, the `trusted: true` runtime) never calls
`drawChromeHeader`; the runtime refuses a trusted view with a header.

**A service**: serve one channel; scope per-client state by **badge**
(mint scoped caps with `chanMint`, hand them out in replies, drop your
own copy). When the last cap carrying a badge dies, `recv` returns
`client_dead` with the badge: unmap that client's buffer (`shmUnmap`),
free its slot, and only then may the badge be minted again. Blocking is
polled (`would_block`) so one loop serves everyone; a bound notification
(`notifyBind`) can interrupt your blocked `recv` — drain it with
`notifyWait` after every `interrupted` or the latched bits will spin you.

**A shell command**: add an arm to `hostCall` in `user/shell.zig` (or
to `user/fscmds.zig` if it is a file command every mshl host — msh and
mshrun — should have) that turns typed IPC into a `mshl.Value` (a table, record, string, or
nothing — never text parsed out of another service; rendering is the
interpreter's job), and a line to the host's `signature` beside it:
the arguments, the input and the answer as shapes (`mshl.Param`,
`mshl.Signature`), the answer's derived from the Zig type the value is
built from — declare a struct, build the value with `mshl.toValue` and
the shape with `mshl.shapeOf` on the same type (an enum field becomes
`a | b | c`, a slice of structs a table), so the two cannot drift. The
interpreter checks the arguments before the call (so the arm may take
`args[0].str` without looking) and the answer after it. What the
service *decides* — not there, refused, closed — is a result
(`it.mkResult(false, .{ .str = @tagName(e) })`, the word from the
protocol's error enum, and `mshl.resultShape(ok, err)` in the
signature); what is misuse is caught by the signature; what is broken
infrastructure (`the service did not answer`) is `it.fail`. Give it a
page (`zig build cmdref` starts one and writes the index): its first
line of prose is the line completion shows beside it in the Editor,
the shell and mshls (`lib/cmdindex.zig`, also written by `cmdref` and
checked by `zig build test`; never edit it by hand). A command the
shell answers itself and no family's `signature` knows goes in
`command_names` too (the shell's Tab offers the index's commands that
it has). Extend `shell_script` in
`tools/runner.zig` so the scripted console session covers it (`.raw =
true` sends bytes without a newline; an empty `expect` waits for the
prompt only; remember the `?` after a stage that answers a result). A LANGUAGE feature (a verb over
values, syntax, an operator) belongs in `lib/mshl.zig` with a host test
beside it — `zig test lib/mshl.zig` runs in a second, every test under
the leak-detecting allocator, so a value that escapes without being
counted fails the test; the QEMU check is for integration. In the
evaluator's hot path an answer is written through a pointer (`evalInto`,
`callInto`, `pullInto`, `liftIn`), never returned: a returned `Error!Value`
is copied at every step, and that was most of what a calculation cost
(`zig build-exe -OReleaseSafe --dep mshl -Mroot=tools/bench/mshbench.zig
-Mmshl=lib/mshl.zig`, then `perf record` on `tools/bench/msh.txt`, is
how it was found). Never `out.* = f(out.*)` in one step. A new verb
goes in `builtin_sigs` and in one of `verbs1`…`verbs9` as `verb ==
vid("name")`. A host whose scripts may recurse deep gives
`Host.stack` and the three `Limits.stack_*` (see `usys.deep_stack`
and the top of `user/shell.zig`); run the interpreter's tests with
`-OReleaseSafe` too after touching `onStack`. A change to
the *syntax* also changes `tools/tree-sitter-mshl/grammar.js`, with a
corpus entry for it (`tree-sitter generate && tree-sitter test`; record
a new tree with `tree-sitter test -u` and read it before trusting it),
and then `zig build fmt-test lint-test ls-test` — the formatter
compiles the generated parser in (`tools/mshtree.zig`), so a grammar
change is a formatter change, and every `.msh` under `boot/` must still
come out unchanged (a new spacing rule means running
`zig-out/bin/mshfmt` over the tree and reading the diff; a new kind of
token needs its `Leaf.Kind` and a `needSpace` rule, and a test in
`tools/mshfmt.zig`). The lint reads the interpreter's own tree, so a
new `Node` variant is a new arm in `lib/lint.zig`'s `eachKid` (the
switch is exhaustive: the build says so), a new binding form or scope
a line in its `collect` and `check`, and the server's
hover/definition/symbols follow from its `Analysis` (a new binding
kind needs a line in mshls's `describe`). A node the lint must place
(a refusal's bytes are `syntax`'s, but a rule's are the node's) needs
its span: `mk` records the token taken last, `cover(n, start)` a node
made of several. The implicit names a block gets (`it`, `in`, `acc`,
`req`) are `lib/complete.zig`'s list, which the lint and mshls read: a
host that calls a block with new names adds them there.

**Adding a lint rule** (`lib/lint.zig`): a name in `Rule` (stable: the
language server gives it as a diagnostic's code), a line in the
module's comment and in docs/msh-tools.md's table, and the check
itself, in `checkHere` for one node (or `functionScope`/`unused` for a
scope's names), reporting with `l.report(span, severity, rule, ...)`
at the narrowest bytes that are the problem (a name's own, by
`nameSpan`/`varSpan`; a node's, by `spanOf`). An error is what fails
where the line runs; a warning what runs but probably not as meant.
The rule says nothing when it cannot be sure: a name the file binds
twice, a host's command, a `$shape`, anything only running would show.
Host tests in `lib/lint_test.zig` with both kinds of case, the
negatives most (shadowing, closures, names from outside); then `zig
build test`, whose tests lint every `.msh` under `boot/` and
`lib/msh/` and the documentation's transcripts clean (a finding there
is a real mistake to fix, or a page showing the rule on purpose, listed
in `shown_on_purpose`), and `zig build lint-test`. The Editor's checker
and mshls run it with nothing more; keep it inside the walk's bounds
(`max_walk`, the arena handed in) and away from anything a host must
give (a module is read only through `Options.modules`).

**Adding a unit file key** is the table first, then init. Every key a
unit file may have, the kind of value it takes, its closed set of words
(if any), a one-line summary and what init does with a value it cannot
use are `shared/units.zig` (`unit` for the top level, `give`, `app`,
`budget`, `restart`, `certify` for the records in it). Init reads every
key through accessors that take the table's names (`unitKey(r,
.image)`, `giveKey(gr, .unit)` ...: enums made from the table), and a
comptime check over init's own source fails its build when the table
has a name init never reads, or when `parseUnit` reads one by a bare
string. So: add the key to the table (with its kind, summary, words and
`wrong`), then read it in `parseUnit` through the accessor; the lint
(`tools/mshlint.zig`), the Editor's checker (`user/mshcheck.zig`) and
mshls check and complete it from then on with nothing more. A new
closed set made from an enum (`CapTag`, `ImageId`, `BootProfile`,
`DeviceKind`) follows the enum by itself; `display:`'s words are held
to `lib/bootflags.zig`'s `displays` by init's check, and `app:`'s keys
to `shared.apps.metadata_keys` by the table's (a new metadata key goes
there and in `units.app`, with `required` counting the leading ones a
record must carry). `zig build test` checks every unit file under
`boot/conf/` against the table (`lib/units_test.zig`), and `zig build
lint-test` lints them.

A settings record for a
service is a `.msh` file under `boot/conf/` named in `build.zig`'s
archive list and given to the unit with `{ tag: buf, shm: 1 }` and
`{ file: conf/name.msh }` (`setup.data()` is its text; parse it with
`mshl.parseData`); a file too big for that is given under a tag of its
own, `{ tag: roots, file: tls/roots.pem }`, and `setup.file(.roots)`
is its bytes. Reference data a running system reads and updates — trust
roots, and timezone/locale databases to come — is an *asset*: a file
packed into the archive under `assets/` (in `build.zig`'s asset list),
which init seeds into the `assets/` filesystem tier at first boot; a
program reads it from a view it holds (`fsclient.readWhole`) and reloads
when the file's mtime or size changes, so an update in place takes
effect with no restart. A module for the
library is a file under `lib/msh/` named in `build.zig`'s archive
list (packed as `lib/<name>.msh`) with a host test in `lib/mshl.zig`
that `use`s it through the test host (`@embedFile`); init installs it
into the store at boot and `use name` finds it. New `.msh` files
are formatted and lint clean before they are committed; the two test
steps name any that are not. The memory
rules for host code: a host command builds its value in `it.arena` and
never keeps a pointer to one past the call (`it.arena` is the caller's
own memory, given back when the caller's function or loop turn ends,
not when the line does); a command that loops for as long as its
script runs (a server) wraps each time round in `it.round()` and
`it.roundEnd(r)`, or what it makes piles up for as long as it runs;
anything that must outlive the line goes through `setVar` (a box); flags read out of data files
are `Value.asBool()` — `true` and nothing else — because the language
coerces nothing, and a host command that wants a number takes an int,
not text it parses.

**A run tool's result**: build a `mshl.Value` in a `result.Result` arena
and `deliver` it — it lands in msh's `out` buffer as a data literal and
becomes the command's value (a table is a list of records). Render text
only when `deliver` returns false (no `out`: a human is watching).

**A program that needs more than log + one channel** (a driver, a
service, a run tool): call `boot.take(chan_h)` first thing — it serves
the boot channel until `go`, collecting caps by tag (`setup.cap(.mmio)`,
`.view`, `.disk`, ...), secret bytes, and argument text; `tty.attach`
wires the console from it. The spawner gives caps with `boot.giveCap`
(userspace) or `giveCap` (kernel boot drivers); authority caps (log,
spawner, mmio, irq, entropy, introspect) travel in messages like any
other cap. Run tools that need a kernel cap or a view are named in
`run_kinds` in msh until unit files land. The shell check drives a tool
with a `run NAME` step; a driver's device grant is exercised by its own
test (rngd in the rng test).

**A user**: a record `conf/users/<name>.msh` — `key` (Ed25519 public
key, hex), `salt` and `sealed` (the seed under the passphrase, hex),
`kdf: { ln, r, p }` (scrypt cost; the custodian's work area must cover
`128 * 2^ln * r` bytes) and `budget` (kobj/user/cpu, as in a unit).
`lib/usercred.zig` makes and unlocks them; `apply` (users role 2, the
`apply` unit, `run apply` from the shell) writes one from the passphrase
in `conf/system.msh` when no record exists — the desired-state file
(users, budgets, kdf cost, the settings layer; the archive's copy is
the default, the volume's wins). The session manager is the `usersvc` unit; a client
attaches a buffer, sends `SessReq.login` with the name and passphrase in
it, and gets a session id to `wait` on or `logout`. A session is handed
its home view (tag `view`) and the settings layer (tag `conf`); a
program that reads settings merges `conf/<svc>.msh` with
`conf/<svc>.msh` in the home through `lib/settings.zig`, naming its
locked keys. A session's home is an encrypted mossfs volume in
`home/<name>/vol` on the system volume, served by `fs` role 4 (a
file-backed block device: `fileRead`/`fileWrite`/`fileFlush` in
`user/fs.zig`) that the manager spawns per session with the key from
`usercred.homeKey` and syncs before destroying at logout; the check
disk is 16 MB so two homes fit beside the program store. A session
opened at a console is `init` in mode 3: its
units come from `conf/units/` in the home, else `boot/conf/session/`;
`zig build run-login` boots the multi-user system with seat 0 on your
terminal and seat 1 on `nc 127.0.0.1 31905`.

**A big record cannot be reset by a struct literal.** `s.* = .{}` on
a record with a 64 KB buffer inside builds the whole record on the
stack first and overflows the thread; keep buffers in arrays beside
the table (`snd_bufs`, `rx_bufs`, `peer_rx`) and the records small.
And a 16-bit protocol field takes a checked cast: `@intCast(65536)`
in ReleaseSafe is a panic, and a panicking service exits without a
word — the drill saw only `peer_dead`.

**A channel with deferred replies must reply by token.** `reply` with
token 0 answers the oldest parked caller on the channel — on a server
that parks callers (the fabric's forwarded calls), a control reply
without its token lands on some other client. Keep the token from
`recv` and answer with `replyRawTo`.

**A peer dropped**: every `fabsvc: peer lost (…)` line names the
reason (silent, send failed, sealed frame failed authentication, call
timed out, …); a `spawn by X refused: <cause>` line on the kernel log
says why a spawn answered `no_space` (usually `QuotaExceeded`: memory
accounts nest, and a parent pays for its children).

**Looking at the wire**: the `net` check keeps its packets in
`zig-out/check/net.pcap` and the `flogin` check keeps each node's per
boot (`zig-out/check/flogin-node2-1.pcap` …); read them with `tcpdump
-nr FILE`. The manual boots take the same `-object filter-dump` (see the
runner).

**An OS test**: prefer a unit-file drill — a profile in
`shared.BootProfile`, drill units under `boot/conf/units/` (`profiles:
[x]`, `oneshot: true`, `after:` for steps, `essential: true` on the last),
a kernel worker that is just `systemDrill("x")`, and a `Spec` in
`tools/runner.zig` with `.append = "profile=x"`; a non-zero step exit
fails the boot with that code. A step can be a script: `{ image:
mshrun, script: scripts/x.msh, oneshot: true, give: [ { tag: view, fs:
boot, ro: true } ] }` runs it from the archive and its error is the
step's failure. Write a kernel-side driver only when the
test must assert kernel state (log a unique `"<name>-test: PASS ..."`
line, then `psci.systemOff()`; panics are failures). Either way, add
the option to `build.zig` (the `-D` flag, `build_opts`, the `variants`/
`all_test_opts` lists and the guest kernel's option list beside them) and,
for a drill that needs devices, a `Kind` in the runner with its QEMU
arguments (a NIC, entropy, a disk when the drill reads `assets/`).

**An architecture**: a directory `kernel/arch/<name>/` whose `arch.zig`
provides every name `kernel/arch.zig` lists (read that file first: it
is the interface, with the shape of each piece in its doc comment), a
`linker.ld` beside it, and a case in `kernel/arch.zig`'s switch plus
the target query in `build.zig` (`-Darch=<name>`). Start from
`arch/aarch64/`: `cpu.zig`, `thread.zig`, `trap.zig`, `mmu.zig` and
`platform.zig` are the shape; `gic`/`its`/`smmu`/`psci`/`vm` are the
devices behind `intc`/`msi`/`iommu`/`power`/`vm`. The generic kernel
never imports a file under `arch/`, and the port calls up only through
the C-ABI entry points its assembly names and the generic modules'
public API — a port that needs something new from the generic side adds
it to the interface in `kernel/arch.zig`, with a doc comment, not by
reaching around it. Userspace has the same seam to make when a second
architecture arrives: `user/usys.zig` (the `svc` stubs and the counter
reads), the `.text.uhdr` stanza every program carries, the `dmb`
barriers in the virtio drivers, and `user/vmm.zig`.

## Debugging techniques that have paid off

- The JavaScript engine (`lib/js`): `zig build js -- file.js` runs a
  script on the host; `JS_DUMP=1` prints its bytecode, `JS_TRACE=1`
  every instruction with its frame, `JS_GC_STRESS=1` collects at every
  safe point and poisons freed cells — a missing GC root then crashes
  at its cause instead of a million instructions later (that is how the
  accessor cells, the for-in enumerator and eval-made closures' scope
  tables were found). `TEST262_GC_STRESS=1 zig build test262 -- dir`
  does the same over a corpus directory; `TEST262_TRACE=1` prints each
  file before it runs so a crash names its test. A hang in the runner is
  a native loop without `vm.tick()` (the step budget only counts
  backward jumps and calls); find it with `sample <pid>`. A regular
  expression that runs away hits the matcher's own budget instead
  (`RangeError`). The Unicode tables are `lib/js/unicode.bin`, vendored;
  `tools/fetch-ucd.sh` then `zig build ucdgen` regenerates them for a
  new Unicode version (test262's generated property-escape tests encode
  the version they expect); the emoji sequence files behind the
  properties of strings come with the fetch, from `Public/<version>/emoji/`
  beside the UCD. `zig build test262 -- test/language test/built-ins
  test/annexB` asserts the floors in `tools/test262.zig`.

- Where the host tools' native code spends its time, without `perf`
  (the account's `perf_event_paranoid` is 2): `JS_NATIVE_PROFILE=1 zig
  build js -Dframe-pointers -- FILES` (also `WEBSHOT_` and `JSBENCH_`)
  samples the process on `ITIMER_PROF` (1,000 Hz, `*_NATIVE_PROFILE_HZ`;
  the kernel's tick caps it — CPU time is charged per tick, so asking
  for 4,000 got ~920 here, and the report says what it got) into
  `native-profile.txt` (`*_NATIVE_PROFILE_OUT`), and
  `tools/nativeprof.py FILE` symbolises it with `llvm-addr2line -f -i`:
  self time (inlined frames named, `inner < outer`), total time and the
  hottest stacks; `--focus NAME` keeps the samples with NAME on the
  stack, `--callers NAME` says who called into NAME by source line
  (`memset` found the safe build's 0xAA fills), `--folded OUT` writes
  flame-graph input. `-Dframe-pointers` keeps frame pointers in the host
  tools only (without it a sample is its PC alone). Host tools only:
  `tools/nativeprof.zig` is imported from `tools/`, never `lib/`.

- The page engine's DOM-and-script layer (`lib/web/script.zig` and the
  DOM, parser and selectors under it) against WPT's testharness tests:
  `tools/fetch-wpt.sh testharness` fetches them once (a sparse, shallow
  checkout at the pin, 15 MB, into `tools/testdata/wpt-th`, ignored),
  then `zig build wpt` runs the thirteen directories it fetched and
  checks the floors in `tools/testdata/web/wpt-testharness.txt` (~15 s
  on the Framework; `zig build wpt -- shadow-dom dom/events` for some).
  Each file runs in a child process with a fake clock, so a crash or a
  hang is one file's (`crashed`, `hung` — a hang prints the scripts'
  frames). `WPT_VERBOSE=1` lists every failing subtest with its message
  (`=2` adds skips and each file's script errors), `WPT_FILTER=s` runs
  the paths containing `s`, `WPT_JOBS=n` sets the parallelism, and
  `zig-out/bin/wpt --one dom/nodes/x.html 60` runs one file in the
  foreground (`WPT_CHILD_VERBOSE=1` prints its console). A page of your
  own under `tools/testdata/wpt-th/scratch/` is served like any test —
  the fastest way to ask the engine a question. `WPT_GC_STRESS=1`
  collects at every allocation and reclaims the document between every
  two tasks (~8.5 min for six directories); there only a
  crash fails the run. When a fix raises a directory's count, raise its
  floor to the number printed in the same commit; a floor never goes
  down without a sentence in ROADMAP saying why.

- A slow window, measured: boot with `debug=term` (the `terminal` row
  does) and the Terminal logs one `term: burst` line for each burst of
  output — writes, renders, frames, KB of damage, rows and cells
  painted, font calls, milliseconds. Counts transfer between QEMU and
  the Pi; milliseconds do not. The same shape (count at the boundary,
  say it under `debug=`) is how to find what a client pays per message.
  For the whole drawing path, `debug=gfx` (every unit that draws: the
  compositor and each unit given a display; the user manager hands the
  name on to sessions): the compositor's `gfx: burst` (frames, whole-
  screen recomposes, pixels composed / ground / blitted / shipped,
  commits, microseconds per stage) and `gfx: causes`, each window's
  `wf: frame` (render time, changed pixels), and `gfx: verify` — after
  each burst the compositor recomposes the whole screen into a scratch
  and counts pixels that differ from what partial updates left. A
  partial-redraw bug shows as `gfx: verify STALE N px, the first at
  X,Y (where every client was still)`; a difference only under windows
  whose clients were drawing is looked at again, up to ten times, and
  says `(under a client drawing at each of 10 looks)` if it never
  settles. The `gfx` row runs a workload at a time, writes
  `zig-out/check/gfx-table.txt` and asserts the bounds.

- One OS test by hand, without the whole gate: `zig build -D<name>-test`
  then `zig-out/bin/moss-check <name> zig-out/bin/moss-kernel.bin`
  (the runner is installed alongside the kernel). Logs land in
  `zig-out/check/`.
- **A drill's QEMU is watched, not assumed.** Each QEMU's stderr goes
  to `zig-out/check/<log stem>-qemu.err`, and every wait in the runner
  ends through `overdue(spec, n)`: the spec's time, or the drill's
  machines gone — one exited non-zero, or all of them exited — which
  prints `[FAIL] <drill>: QEMU exited (status N) before the drill was
  done; it said: …` after one more read of the log (a guest that
  powered off wrote its last line before QEMU exited). A new wait loop
  uses `overdue`, never its own `n * poll_ms / 1000 > spec.timeout_s`,
  and never `continue`s past a log it cannot read without asking it:
  that was the 96-minute hang of 2026-12-12 (two `zig build check`s
  side by side without `-Dlane`; the second's QEMU could not bind its
  QMP port, exited before opening its log, the runner handshook with
  the first run's QEMU, and the notices drills' step loop skipped the
  missing log forever). Two runs on one machine need a lane each but
  one (`-Dlane=N`); the runner refuses to start when a port of its slots
  is already listened on, and a drill refuses the same before its QEMU
  starts. A lane takes `-Dcopies=K` too (up to 6, lanes 1 to 9): copy
  0 is `zig-out/soak/laneN`, copy k `zig-out/soak/laneN-k`, each with
  slots of its own. Before 2026-12-12 every copy of a lane was given
  `laneN` and the same slots, so `-Dlane=5 -Dcopies=3` ran one copy
  and failed on `ln: File exists`.
- A kernel fault dump prints the top 0x120 bytes of the current thread's
  stack after the registers. An SPSR-looking word (`0x60000345`) there,
  or a stack pointer below the thread's stack, is a stack overflow — a
  Debug kernel spends over a kilobyte per formatted log line, and
  iterating an array by value (`for (arr)`) copies it onto the stack;
  iterate by pointer (`for (&arr) |*b|`). Kernel stacks are 32K.
- QEMU's SMMU/virtio device models explain themselves: add
  `-d guest_errors,unimp -D <file>` (the SMMU's "not allowed yet"
  messages live there) or `-trace 'smmuv3_*' -trace 'smmu_*'` to see
  every translation, event and command.
- A leak bar that fails by exactly one shm page, sometimes: the kernel
  dumps every still-active shared buffer with its page count, refs and
  creating domain (`ipc.dumpShms`) before the panic. A buffer whose
  creator is dead with refs left is a ref that skipped its release —
  look at what that domain was doing when it died (a call with a cap
  attached that nobody received, once).

- **Read the fault dump.** ESR class is decoded for you; `far` is the bad
  address; `elr` locates the code (`objdump -d zig-out/bin/moss-kernel.elf`
  and search). Most bugs in this repo's history fell to the dump alone.
- **A panic prints its backtrace**: the frame-pointer chain as return
  addresses (`!! stack: 0x… 0x…`); feed them to `llvm-addr2line -f -e
  zig-out/bin/moss-kernel.elf` (or the check variant's `.elf` under
  `.zig-cache`). The first address alone is not enough — it lands in
  the cold panic block of a Debug build and addr2line names whatever
  symbol precedes it.
- **A hang dumps itself.** Every system drill (`systemDrill` in
  kernel/main.zig) panics after 60s without shutdown, first printing
  every thread (state, the channel or notification it blocks on, its
  request word and badge), every domain (state, live threads, ctl refs,
  parent) and every bound IRQ line — `sched.debugDump()`,
  `domain.debugDump()`, `irq.debugDump()`. Read the dump before anything
  else: a caller parked on `chan#N` with the server of `chan#N` in recv
  is a dropped reply; a domain `dying` with threads_alive>0 and no
  thread of that name is a lost reap; a manager polling a domain that is
  not in the list was the slot-reuse bug. Wire the same three calls
  into any new driver that waits.
- **The trace ring** (`kernel/trace.zig`): lifecycle events (spawn,
  destroy, reaper signal, domain_stat, every notification signal and
  the path it took) recorded lock-free, printed by the hang watchdog
  after the dumps. When a dump shows the end state but not how it got
  there, add a `trace.record` at the suspect step — it costs nothing in
  the race's window, where a log line would move the race.
- `QEMU -d int -D file` lists every exception with its CPU ("Taking
  exception 5 [IRQ] on CPU 2"): the quickest way to see that one core
  takes no interrupts at all, which is how the non-volatile `mrs daif`
  was found.
- QEMU `-d int -D log` traces exceptions; an ESR of `0x...21` is an
  alignment fault, `0x...04`/`0x...46` translation faults.
- For networking, `-object filter-dump,id=d0,netdev=n0,file=x.pcap` gives a
  pcap per NIC; `tcpdump -r` it. This settled in minutes what serial logs
  could not.
- A **failed build leaves the previous kernel in zig-out** — if a QEMU run
  shows stale behavior, check the build actually succeeded.
- "the loader does not speak Limine base revision 5" on x86_64 with
  nothing changed in the boot: the Limine markers exist more than once
  in the image (the boot archive embeds the guest kernel), and the
  loader's 8-byte-step scan met a copy first. The real requests lead
  the image (their own segment at the base, `kernel/arch/x86_64/linker.ld`);
  `python3`-search the ELF for `f6b8f4b39de7d1ae` — the first hit must
  be at file offset 0x1000.
- A cap inserted after `domain.destroy` walked the cap table is
  orphaned: `destroy` kills threads on other cores by *marking* them
  (they die at their next safe point, having finished the syscall in
  hand), then releases the cap table — so a thread completing
  `shm_create` inserts its cap after the walk, and `finishTeardown` used
  to free the table without a second walk, leaking the buffer's ref
  (the `users` leak-bar flake, ~1 in 8). `finishTeardown` now releases
  any caps still in the table (safe: every thread is dead by then). Any
  syscall that inserts a cap has this shape; the second walk is the
  backstop for all of them.
- A derived view must not outlive the service it came from: a session
  manager that re-derives a standing share's view at each login and then
  drops the cap at logout *after* destroying the home service left the
  service's block device doing DMA into torn-down tables (an IOMMU
  refusal, then a teardown that never finished — only under TCG's
  timing). Revoke and drop such a view through the service while it is
  still alive, before the service is destroyed (`user/users.zig`,
  `close`/`forgetShares`).
- A console that got slow, not wrong: stores to memory nothing backs
  (a moved BAR, an unmapped MMIO range) leave the VM one at a time at
  ~5 µs each and look like a hang. The framebuffer console prints its
  address and a scroll's cost at attach; if the drills with `pcisvc`
  stall while the kernel-only ones do not, a BAR moved.
- A drill that goes silent with no hang dump: core 0 keeps time (sleeper
  wakeups, timers, the hang deadline itself), so a core 0 stuck with
  interrupts masked stops every sleep in the system and the deadline
  with it. Since 2026-10-09 each core watches the others' tick counts
  from its own tick (`timer.watchCores`): three seconds of silence from
  a core prints "core N has not ticked", the thread it was running, and
  the dumps, from the core that noticed (quiet once a panic is in
  progress: the hang dump halts the other cores, and the watchdog
  panicked a second time over that until 2026-10-09). And a QMP-driven drill's
  failure (every driver that connects to QMP sets `fail_qmp`) writes every
  vCPU's registers to `zig-out/check/<drill>-vcpus.txt` and prints the
  PCs — symbolize them with `objdump -d zig-out/bin/moss-kernel.elf`
  (or the user image's `.elf` for an EL0 PC); a PC that is the same in
  two dumps is a spin.
- An EL0 fault dump prints the faulting thread's frame chain under
  the fault line — `user frames (N): …` with the innermost 24 return
  addresses and, past 24, `outermost: …` with the last 8 — walked from
  x29 through the domain's stack and windows (`trap.userBacktrace`).
  A stack overflow's one PC is the leaf; the chain shows the
  recursion and what holds the rest of the stack. Symbolize with
  `nm -n .zig-cache/o/*/<program>.elf` (the newest) and a bisect, or
  `objdump -d -l --start-address=… --stop-address=…` for the line;
  the frame sizes are the prologues (`sub sp, sp, #…`, a `lsl #12`
  pair for a big one), and `objdump -d -l` over a function with a
  huge frame names the line that owns it (a struct returned by value
  into a global is a temporary as big as the struct on the caller's
  stack; an inlined callee's buffers are the caller's frame).
- The kernel takes a log line of up to 256 bytes and refuses a longer
  one (`sysLog`). `usys.log` cuts at 256 and `webhost.logf` prints what
  fits, since 2026-10-09 — before that a line with a long URL in it
  was simply not there, which hid the reload loop it was written to
  show. Put the facts before the URL.
- `zig build test` printing `+- run test w` over the lib tests' output
  and ending with `failed command: …/test --listen=-` is not a failure:
  Zig 0.16's build runner shows any step's stderr under that heading
  (`w` = wrote to stderr), and the lib tests print their measured counts
  there. The exit status is 0. It appears only when the step actually
  reruns — the test step is cached while its inputs are unchanged, so
  the same run can look clean one time and "failed" the next; `touch
  lib/lib.zig` forces a rerun. A real failure has an `error:` line and
  a `N fail`/`N crash` count on the step line. This cost an afternoon
  of chasing a "1-in-3 flake" that was the cache.

## Conventions and invariants (the short list)

- **What is taken from another project's source is credited.** Code,
  tables, constants, test data: if it was read out of someone's source
  tree and lands in moss, it gets a directory under `third_party/` with
  that project's licence text verbatim and a README saying exactly what
  was taken, from which file and release, and where it lives here; the
  site in moss carries a comment pointing back; README's License
  section names the project. Check the licence allows it first, and
  say so in the commit. Matching a program's observable behaviour (an
  oracle's output) needs no licence, but name the project where it was
  the reference. `third_party/harfbuzz/` is the worked example.

- **A window that reads the compositor's input itself reads words.**
  `windowframe.useOrdinaryChannel` and `attachTrusted` ask for rich
  keys (`GpuReq.rich_keys`), so a program that takes `GpuResp.input`
  without `wf.nextInput` (the Terminal's reader thread) gets keys as
  `kind` 8 and must turn them with `wf.keyEvent`, or it types nothing.
  A key that types a character beyond ASCII has `ch` 0 and `cp` set:
  a table keyed on `ch` alone drops it (pass both to
  `textkeys.textCommand`). What a key *means* is keysvc's
  (`lib/keymap.zig`): a new chord goes in `keymap.bound`, matched on
  the letter it is printed with, never in a driver or the compositor.

- **An intermittent drill failure is a bug until its log says
  otherwise.** Read the failing run's kernel log to the end before
  calling it a flake: a watchdog line ("core N has not ticked") or a
  panic after the drill's own message means the kernel stopped, and
  the drill's message is only where it happened to be standing.
  `zig-out/check/<name>-vcpus.txt` has every core's PC and link
  register at the failure; `llvm-nm -n` on the drill's ELF
  (`.zig-cache/o/*/moss-check-<name>.elf`, the aarch64 one) names
  them. A stall's report also says, for each core, the lock it waits
  for, which core holds that, and the lock it took last and from
  where (`lock: core N WAITS for …`; `llvm-nm -n` names the lock,
  `llvm-addr2line -f -e` the place), and how far a search for frames
  in a row had got: read the chain before the threads.
  `-Donly=<name> -Dsoak=N -Djobs=1` reproduces without the
  gate's load, and a failure that reproduces alone is not load;
  `-Donly=<name> -Dsoak=10 -Dcopies=6` is the opposite, sixty runs
  under more load than the gate's in the time of ten, for one that
  shows one time in ten (past six copies of a two-machine drill the
  harness itself starts to miss). The
  same message twice is not the same cause twice: on 2026-11-30 one
  drill name hid a scheduler deadlock and a test race, and fixing the
  first only unmasked the second.
- **A runner waits for the line it reads, never for the line before
  it.** A guest logs one thing as several lines, and between two of
  them it can be put off for milliseconds under load; reading the
  log "now that the first line is in" finds the rest only when some
  sleep happened to cover the gap (the `notices` drill's `find a row
  of the list`, 2026-12-12: the passes that took a picture first never
  failed). Wait for the line itself, and for the whole of it
  (`noticesWaitFrom` only answers once a newline follows): the serial
  reaches the file a byte at a time. To prove such a race, widen the
  guest's gap with a sleep and watch the old runner fail at once. The
  same goes for a click: wait until nothing lies over the place, not
  only until the target says where it is. A banner on its way out
  still takes the press (`comp: press queued surface=N` names whose
  surface got it). And never find a line by its neighbour: every
  domain's lines meet in one serial log, and "the dots line just
  before the terminal's grid line" was Settings' under load (the x86_64
  `display` drill's "maximized screenshot width", 2026-12-12: it
  clicked Settings' maximize dot, which lay on the terminal's text).
  Read a line by its own domain's tag (`[term] gui: dots`). Machines
  in one drill are not timed against each other either: the `fabric`
  drill's node 2 powered off 120 ticks after joining, which under load
  was before node 1 had finished calling it; it now powers off when
  node 1 says it is done (a name published to the pool).
- **The runner's `[ ok ] name 10.1s` is not the drill's time.** It
  counts the runner's polls (100 ms each, in waits) and none of its
  sleeps. A drill's real time is its log's, from `spawning root` to
  `PASS`: the aarch64 `browser` drill printed 8 to 10 s while it ran
  39 s on the x86_64 host, and its 60 s hang deadline, set on the
  printed figure, cut it at a late step under the gate's load (its
  step's words, "the redirect did not land on about.html", hid the
  panic; a failure now says `[note] … the kernel panicked: …` too).
  Size a guest deadline from the log, under load.
- **A .bss page may be given back.** `mem_decommit` leaves a page of
  a domain's lazy range unmapped, uncharged and refused to every touch
  until `mem_commit` (DESIGN, "Committed memory"). Kernel code that
  maps, backs or walks a domain's .bss goes through `domain.faultIn`
  (which refuses such a page) under `lazy_lock`, and anything that lets
  a device translate through a domain's tables calls `domain.bindDma`
  first (it backs what is committed and stops decommits for good). The
  rule for a driver that reserves memory: commit a buffer before its
  address reaches a device. A device's access to a reserved page never
  committed is refused by the IOMMU as a wild one is (the kernel self
  test's `testDeclaredCommit` binds a device to a domain with a reserve
  and checks the committed pages are backed and the rest are not). A
  TLB retirement (`arch.mmu.retireUserPages`, `unmapUserPages`) runs
  with interrupts enabled and no spin lock held: x86_64's waits for
  the other cores' acks. A domain's promise count (`lazy_left`, one
  promise per committed page not yet backed) changes only through
  `pmem.promiseTo` / `unpromiseFrom` / `allocPromisedFrom` /
  `freePromisedTo`, in the same step as `pmem.promised`: never write it
  by hand, or `domain.checkPromises` (the rule the self-test and the
  domain drill check: promised frames = the sum of the domains' counts)
  breaks.
- **Never wait without bound on another core while holding a lock
  with interrupts masked** — that core may be waiting on you, the same
  way (the scheduler's `switching` wait, 2026-11-30). Spin briefly,
  then back out to a state that lets your own side finish.

- **Which domain owns it, by what capability?** Answer that before
  adding a syscall or any kernel code that touches a device or does
  work for a program. The kernel is never in a device's data path
  (ROADMAP invariant 11): a device has one owner, a userspace driver,
  and the kernel's part ends at the capability. A fix that is easiest
  in the kernel, or that mirrors what Unix does (a kernel TTY, a
  write-through-the-kernel call, a global name, an `ioctl`), is the
  wrong shape here however well it works — CLAUDE.md's "The design is
  the point" section has the list and the case that prompted it. The
  console is the worked example: `console_claim` hands the UART to its
  driver and the kernel then only appends to the log ring
  (`kernel/log.zig`); it writes the device again only if the driver
  dies, or to panic.

- Assembly may only call `export`/`callconv(.c)` functions. Zig's
  unspecified convention has hidden parameters in Debug builds.
- A service never `call`s on a cap a client handed it unless it has
  proved what it is: `usys.chanSame(cap, trusted)` against a cap granted
  at setup (the filesystem view, the compositor). A cap is unforgeable
  but not self-describing; a client can hand back one of the service's
  own endpoints, and a call on that would wait for the thread making it.
  The kernel refuses that one case (`Errno.self_call`, from the domain
  recorded at each `recv`), but a stranger's slow channel still blocks
  the caller — the check is the service's job. Paid for by the document
  broker (2026-09-16).
- Kernel lock order, outermost first: notification → channel →
  `domain.slots_lock` → thread → run queue. `domain.spawn` holds
  `slots_lock` (IRQs masked) across the slot's reservation *and* the
  child's first enqueue (`sched.spawn`: pmem, `threads_lock`, the
  thread's lock, the run queue and its SGI), and `releaseSlotIfUnreferenced`
  is reachable under a channel lock through `ipc.releaseCap`. Nothing takes
  `slots_lock` under a thread or run-queue lock, and nothing logs under
  any of them. The hang dump prints `.constructing` slots too: a spawn
  stuck between reservation and publish is the state to look for.
- A service never waits on a human. A dialog lives in its own process
  that *pulls* jobs from the service (a parked call answered when work
  arrives) and reports back with another call; the service defers the
  requesting client's reply by token meanwhile and keeps serving everyone
  else. The document broker and its `chooser` are the model.
- A host command runs on the interpreter's stack, and a user domain's
  stack is 256 KB by default (`user_stack_pages`; an image asks for more in
  its header — `usys.imageHeaderStack`, 512 KB for msh and mshrun) with the interpreter's own frames
  already on it. Keep a command's working set static (a `var` at module
  scope, one build at a time) rather than on the stack — 30 KB of arrays
  in a frame ended Activity's first System tab with a data abort at the
  stack's guard — and never pass `mshl.toValue` a type it cannot take
  (it is recursive per type).
- Nothing a user program links may be `threadlocal`: there is no
  thread-local storage set up, so the first access dereferences a null
  TLS base (a data abort at a small `far`, `0x10`) — the encoding
  prescan's scratch killed the first real web page. Pass a caller's
  buffer instead. `grep -rn threadlocal lib/ shared/ user/` should
  stay empty.
- `tools/guidrive.py` drives a headless `run-gui` over QMP (sign in,
  the Web pill, URLs typed into the address field, a screendump per
  URL): the exact desktop the user runs, without a window. Add
  `-object filter-dump,id=fd,netdev=n2,file=x.pcap` to the QEMU
  command line and `tcpdump -nr x.pcap` says what left the guest.
- A site that renders wrong: reproduce it on the host before booting.
  `zig build webshot -- URL OUT.ppm [W] [H] [ZOOM%]` runs the page
  domain's pipeline (sheets, fonts, pictures, layout, paint) on the
  Mac with the same faces, caching what it fetches under
  `zig-out/webshot-cache`; `WEBSHOT_DUMP=needle` prints box subtrees by
  id/class, `WEBSHOT_FRAG=text` the fragments holding a string,
  `WEBSHOT_SVG=needle` the markup of each inline `<svg>` holding the
  needle as the SVG renderer gets it,
  `WEBSHOT_AT=x,y` / `WEBSHOT_BOX=n` what is at a point or above a box;
  `WEBSHOT_PAGE=1` reproduces the page domain's memory limits;
  `WEBSHOT_DARK=1` is the dark appearance, `WEBSHOT_VH` the viewport's
  height, and `WEBSHOT_CLICK=x,y` (with `WEBSHOT_SCRIPTS=1`) clicks
  where the user did and names the element the hit test gave. The
  reference is headless Chrome with the page's User-Agent: on the
  Mac `"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"`,
  on the Linux machine `/usr/bin/google-chrome-stable` (it is there:
  a day of "no reference browser to compare against" was a day of
  guessing with one installed). Do not judge a rendering by eye: run
  `tools/webref URL --size W×H [--dark] [--click '#id' [--clicks N]]
  [--same-fonts] [--cache DIR]` on a page webshot has cached (`--cache`
  names another cache, for a local fixture: webshot reads it through
  `WEBSHOT_CACHE`). It renders the page in
  both engines offline (both run under `unshare --user --net`, a
  namespace with no interface; Chrome's every request is answered from
  `zig-out/webshot-cache` over `--remote-debugging-pipe` or refused,
  and the report ends with what Chrome's NetLog saw: connect attempts,
  all failed), dumps every element's border box from each
  (`WEBSHOT_GEOM`, `tools/webref-geom.js`), and writes
  `zig-out/webref/NAME/report.txt`: the causes of what differs,
  structural first (a box whose own width or place is wrong, charged
  for the descendants it moved; siblings that differ alike folded into
  their parent; the CSS features Chrome computed there), then text
  (fonts), transforms, elements boxed in one engine only, and the
  requests refused as uncached; `side.png` is moss | Chrome | the
  pixels that differ, the top causes boxed and numbered.
  `--same-fonts` gives Chrome a fontconfig of moss's faces only (the
  system faces and every script face of `assets/fonts/`, its fallbacks
  ranked as moss picks them: Arabic in Plex Sans Arabic, Nastaliq first
  for ur/pnb/skr/ks), which halves the font noise. A fixture page under
  `boot/web/` is compared by seeding the webshot cache with it under its
  `http://www.moss.test:8080/` URL (FNV-1a of the URL names the `.body`
  and `.meta`, as `webshot`'s `fetch` writes them), or simply as a
  `file://` URL: both engines read a file page from disk (a reftest
  under `tools/testdata/web/reftests/` compares this way, and so does a
  page saved from a browser). `--no-scripts` compares the served markup
  (Chrome with script execution disabled, moss without
  `WEBSHOT_SCRIPTS`); `--block PATTERN` (repeatable, `*` wildcards) has
  Chrome refuse a host before anything else sees it — a page's beacons
  can bypass the Fetch interception, so a host that must not be tried
  at all is named here, and the NetLog summary proves it was not;
  `--out DIR` writes somewhere other than `zig-out/webref` (keep a
  private page's renderings out of the tree). `--compare-only` redoes the report
  from the last run. It cannot see paint (colour, `filter`, glyph
  coverage), hover, scrolling, or an animation mid-flight; a missing
  subresource is refused on both sides, never fetched — render the page
  with `zig build webshot` first to cache it. Needs Python's PIL for
  the picture.
- A framework that misbehaves: the TodoMVC corpus
  (`lib/web/todomvc_test.zig`, `third_party/todomvc/`) runs eleven
  framework-built apps through the page host's events on the host;
  `zig build todomvc` runs it alone (`zig build test` runs it too, in
  its own binary). `TODOMVC_ONLY=react` runs one app,
  `TODOMVC_VERBOSE=1` prints its console, `TODOMVC_EVENTS=1` logs every
  user event the page hears with the `activeElement` at the time (the
  first question when an app sits still is which event never came),
  `TODOMVC_GC_STRESS=1` collects at every safe point in the stress runs.
  To add an app: copy its prebuilt output (no build, no package
  manager) under `third_party/todomvc/<name>/` without source maps, put
  its licence in `licenses/` and a row in the README, and add an `App`
  row in `apps` (its "All" link's href, `newest_first`, and `sel` when
  its class names are not TodoMVC's) and a `test "todomvc: <name>"`.
  An engine fault an app finds gets its own `todomvc engine: …` test
  (`expectProbe`: a few lines of markup, an optional `drive` that acts
  as the user, the console expected) — check the expected output in
  headless Chrome on the same probe page first (`--headless=new
  --dump-dom file://…`, under `unshare --user --net`).
- Budgets: the kernel charges a child's *image* (text, data, BSS,
  stack) to the parent chain at spawn and refuses when the parent's room
  is short of it; a child's own limit is its cap, not what it costs
  until it allocates. So a static array added to `mshrun` is paid by
  every shell that hosts one, and the shell drill sits within 2 MB of
  its budget with two idle workers alive. When a spawn is refused, the
  kernel logs the chain; to see what is alive at that point, add a
  temporary `ps` step to the drill's console script and read the
  transcript (kept only when a step fails). A refusal right after a
  child's exit is transient — its charge returns when the reaper is
  done — so a host retries for a moment (`webhost.spawn`, the shell's
  `run`, `workcmds.spawnWorker`).
- A thread's stack is a static array with no guard below it, so an
  overflow corrupts whatever the linker placed next — and the symptom
  moves when unrelated code changes the layout (the browser's serving
  thread overflowed 64 KB into a flate window, then into the GUI
  epoch's allocator, and the panic said "unreachable" in a resize).
  Size a thread stack by its deepest caller (a TLS handshake on it
  wants what a main stack gets, 512 KB), paint it at start and log the
  high-water mark (`guipage.stackHighWater`), and keep a canary check.
  When a user program panics, `mshrun`'s line carries the address and
  the frame chain: `nm -n` on the build's `.zig-cache/o/*/mshrun.elf`
  names the function, `objdump -d -l --start-address=… --stop-address=…`
  the source line. And every static array in `mshrun` is charged to
  every mshrun on the system — the shells' worker hosts are budgeted to
  the edge — so read the BSS (`objdump -h`, `nm -S | sort`) after adding
  one: a 720 KB host struct twice over was what the browser's serving
  stack and render scratch had to be paid for by. The arithmetic is
  the image header's: `load_size` (eager pages) + (`commit_size` −
  `load_size`, the lazily populated .bss committed at spawn; what is
  reserved past it is charged only as it is committed) +
  `stack_pages` × 4 KB, against the spawn's `user` limit — 8252 KB for
  mshrun on 2026-10-09, when a 64 KB growth (page-event records that
  hold a whole URL) met a worker budget of 8 MB with 4 KB to spare and
  refused every remote spawn on the guest node and every unit without
  a budget key (init's default was 8 MB too); `workcmds.worker_user_kb`
  is 8.5 MB now and init's default 9 MB, with the sum written next to
  each. A refusal whose chain
  dump shows every parent with room is the child's own account.
- A variant added to a wire enum or tagged union in `shared/` (`enum(u64)`,
  `union(enum(u64))`: syscalls, `GpuReq`, `InitRequest`, `CapTag`, the
  lot) goes at the END, never inserted or prepended. The tag is the
  variant's ordinal, so an insertion renumbers everything after it —
  harmless in-tree today because every binary recompiles together, but
  the numbers are what the runner's expectations, a fault dump and a
  fabric peer built from another revision see, and appending keeps them
  stable for free. Found in review of a batch that prepended (2026-09-16).
- Architecture-specific code lives under `kernel/arch/<arch>/` and is
  reached only through `kernel/arch.zig` (the HAL). No inline assembly,
  system register, interrupt-controller or page-table-format knowledge
  outside that directory; generic names for generic things (`user_root`,
  `IrqState`, `intc.line_base`), the port's names inside the port.
- `asm volatile` for every read of CPU state that can change (DAIF,
  TPIDR, ESR/FAR, TCR, the counters); plain `asm` only for constants
  (CNTFRQ, CurrentEL, ID registers). A non-volatile read is pure to the
  optimizer and moves: a ReleaseSafe kernel once saved DAIF *after*
  masking it and never took an interrupt on core 0 again. The check runs
  the kernel-heavy drills ReleaseSafe (`+rs`) to keep this honest.
- A record handed between cores (a thread start record, a slot a peer
  will reuse) is freed with ONE store — after everything was read from
  it, with release ordering — never by zeroing the struct: its several
  stores land in any order, and one can land after the next owner's
  write. That was the three-week "SMP guest starts a thread on a null
  stack" bug (DESIGN, Domains). Claim such a slot with an atomic
  exchange, not a scan-then-write.
- The kernel is FP-free by build flags; the scheduler's __fp_save/__fp_restore
  stubs are the only EL1 vector instructions (`.arch_extension` admits
  them). Userspace has NEON + hardware AES; the vector unit is per-thread
  state saved eagerly at context switch. If you write a userspace FP
  probe, make it `inline` — clobbering callee-saved v8-v15 in an outlined
  function makes the compiler's epilogue restore stale values right after
  your asm.
- Scheduler and IPC locks are fine-grained (DESIGN "Locking"): order is
  notification → channel → thread → run queue → sleepers, IRQs masked
  under all of them, and **never log while holding any** (the logger has
  its own lock). Park a thread only through `sched.block(list, slot,
  &obj.lock)` with the object lock held — it releases that lock itself —
  and wake only what you have already unlinked under that same lock.
  Anything a waker checks before giving up (a thread's blocked state, a
  latched bit) must be published under the lock the waker holds before
  the sleeper releases it — recv holds its bound notification's lock
  from the bits peek through the park for exactly this reason.
  Never take a notification or timers/IRQ lock while holding a channel or
  thread lock.
- Enqueueing a thread kicks the target core (SGI); do long-running work
  from a spawned thread, not from kmain's idle context — idle, once
  displaced by non-yielding threads, does not come back.
- A thread killed from another core dies at a **safe point** (syscall
  exit, an interrupt from EL0, block, sleep), never mid-syscall: a
  syscall may hold an object between allocating and publishing it.
  Still, prefer publishing under the lock that teardown takes (the
  window table's `Mapping.state` is the pattern).
- After `finishTeardown` a ctl-governed domain's slot may belong to
  someone else the next instant: read what you need first (the reaper
  learned this by stealing a fresh domain's death watch). A domain is
  `drained` only when its threads are gone AND nobody is inside
  `destroy()` — never reclaim on the thread count alone.
- Sentinels must not collide with valid values (sockets and slots start at
  0; use `0xffff...` or an optional).
- Handle-slot conventions for spawn grants are fixed by insert order in
  `domain.spawn`: log→chan→spawner→entropy→introspect→clock→windows→hypervisor; user
- **The kernel tick is 10 ms** (100 ms until 2026-10-08), and `sleep`
  and `timer_arm` count ticks. Nothing in userspace should count ticks
  by hand: ask in milliseconds through `usys.sleepMs` / `usys.msToTicks`
  (a day's worth of timeouts were ten times their stated length before
  that existed, and every `sleep(1)` meant 100 ms until the tick moved —
  the move converted them all to milliseconds). Every wait rounds up to
  a tick, so a poll loop's cadence is the tick, whatever it asks.
- **A domain's .bss is mapped on first touch** (aarch64). Kernel code
  that touches user memory goes through `userRangeOk` /
  `userRangeWritable`, which populate the pages first; a new path that
  dereferences a user address without them hits an EL1 abort on a page
  no one has touched — a kernel panic, so route it through the checks.
  A device sees a domain's tables directly, hence `populateLazy` before
  `iommu.attach`.
- **Scheduler lock order** is thread → run queue (wake, destroy). The
  idle steal runs the other way and uses `tryLock` for both; anything
  new that holds a queue and wants a thread must do the same.
- **A thread killed while blocked is freed in place**: its kernel stack
  never unwinds, so a `defer` in the syscall it was inside never runs.
  State the kernel must release for it goes on the Thread (`ipc_cap_*`
  for a cap in transit, `pin` for a counter such as a VM's runners) and
  `freeThread` releases it. A domain's exit code is the first exit's
  (`claimExit`); do not assign `exit_code` directly.
  programs hardcode the slots they expect (documented per program).
- The kernel embeds exactly one blob, the boot archive; `spawn` takes an
  shm cap holding a staged image, never an index. An shm mapping refs
  the object until `shm_unmap` or teardown; a service maps a client's
  buffer once per client and unmaps it when the client's badge dies
  (`client_dead`) or a new buffer is attached — and drops the cap handle
  once mapped, since the mapping keeps its own ref. Keep one buffer per
  purpose rather than mapping per operation.
- A channel side whose last cap goes is closed for good, even if the
  side is minted or ref'd again later. A host that creates a channel
  to serve keeps one calling end of its own until teardown; dropping
  it right after `chan_create` reported the first child's call as a
  dead client (the page host, 2026-09-18).
- Once a server holds any call open (a deferred reply, `recv`'s
  token kept), every reply must name its token: a reply without one
  answers the oldest pending caller, which was the parked one. A hang
  whose dump shows the server in `recv` with `pending=1` is this.
- A server that wakes "every parked caller" misses the ones between two
  calls (busy with the last answer): owe them the wake and pay it when
  they park again. The compositor's `appearance_changed` skipped a dock
  caught mid-frame, which then re-declared its strut a second late
  (`wake_owed`, 2026-12-13).
- A cap named at `spawn` keeps its badge (a child spawned with a
  minted end is heard under that badge, and its death is that badge's
  `client_dead`); the syscall dropped it until 2026-09-18.
- Rewriting a small file that must never be empty (a user's record) goes
  through a sibling and `rename`, never truncate-then-write: a write
  that fails after the truncate leaves nothing, and "no record" then
  reads as a missing user (users.zig `replaceFile`, 2026-09-18).
- A tree that can be edited after it is built (the page's DOM) keeps
  the slices it is given and grows with its own allocator: give it an
  arena of its own, separate from anything rebuilt from it (layout),
  and never a stack buffer. And a queue that drops must log the drop
  (the page host's, 2026-09-18).
- A GUI leaf that stands for a process (the `page` leaf) is served on a
  thread of its own; that thread never touches the interpreter — it
  only moves bytes into module state the GUI loop reads on its tick.
  A view's `children:` must be a list: `map` yields a table, so a mapped
  run of children is `([] + $mapped)`.
- `shared/` may not import kernel or user code and may not allocate; it is
  the ABI and compiles for every target.
- Kernel W^X, no ambient authority, no kernel channel bypasses — see the
  invariants section of ROADMAP.md before "optimizing" anything.

## Known scoping notes (deliberate, tracked)

The complete, current list of residuals is ROADMAP.md's **Open** section
(under "Phase 12 and beyond"); these are the ones that change how you
debug.

- Kernel object pools are static: 64 channels, 64 notifications, 64
  shared buffers, 256 client badges (`kernel/ipc.zig`); a domain's
  window holds 64 mappings. If a program exits 210 (attachBuf's
  shmCreate refused), some service is keeping dead clients' buffers:
  it must handle `client_dead` (unmap, free the slot) — every server
  that mints badges gets that recv result, and one that treats every
  non-ok recv as fatal will exit on the first client to leave.
- A service that needs a clock arms a timer notification (`timerArm`);
  one that waits on sockets asks netsvc to `watch` them with its
  notification; bind the notification and the recv is interrupted on
  either. Nothing ticks the fabric any more (`FabReq.poll` is a no-op
  pump kept for compatibility). A server that must call out on a
  caller's behalf holds the caller open by its recv token
  (`replyRawTo`) or runs the blocking call on a worker thread
  (`threadCreate`) — never inline in its serve loop: a callee that
  calls back deadlocks it.
- netsvc listeners keep a 4-deep accept backlog; a SYN past it is
  dropped and the client's SYN retransmit retries. A five-second fabric
  timeout with nothing logged on either side was once an orphaned
  connection from the old one-slot design — if that shape ever returns,
  look at accept before anything else.
- The fabric check is a 3-node dynamic-membership drill: node 1's QEMU
  hosts the L2 hub (hubport netdevs bridging two socket listeners —
  mcast netdevs don't deliver cross-process on macOS), node 2 boots with
  drill=1 and powers off once node 1 publishes `fin` to the pool (it
  has finished calling node 2), and the RUNNER relaunches it when node 1 logs
  the death — the rejoin path is exercised on every check. Debug with
  the per-node logs in zig-out/check/fabric-node*.log plus pcap filters
  per netdev. A fourth node (node 9, badkey=1) is the imposter: its
  certificate comes from a different root of trust and its join must be
  refused by the v4 handshake. Node 3's certificate has no spawn
  authority (its spawn must be `denied`), and node 1 revokes node 3 at
  the end (node 2 must learn it by gossip; node 3's rejoins must be
  refused). Certificate/revocation encoding is `lib/fabcert.zig` — test
  it on the host with `zig test lib/lib.zig`.
- The shell boot is root → init → units (`zig build run-shell` and the
  shell check alike); read `boot/conf/units/` before the kernel when a
  service is missing, and `zig-out/shell-kernel.log` for init's "give
  failed"/"could not wire" lines. The other OS tests keep their kernel
  boot drivers and orchestrate their own topologies.
- Under the system boot a node's fabric identity lives in
  `state/fabric/` (seed + certificate; revocations beside them). A stale
  identity is fixed by deleting that directory; the next boot enrolls a
  fresh one with the root of trust. `zig build run-shell` keeps its
  volume, so it enrolls once.
- The fabric is fail-closed: fabsvc takes its buffer, identity material
  (seed + cluster key, a boot `secret`), and net view over its boot
  channel, then `identity_key` hands its public key back, fabroot
  `issue`s a certificate over it, and `set_cert` installs it — only
  then does it open the network. The kernel helpers `spawnFabroot` /
  `certifyFabric` / `fabRevoke` are the whole flow; `spawnDevice` and
  `spawnFs` are the driver and filesystem equivalents. Wire frames after the handshake are AEGIS-sealed — pcaps
  show ciphertext; to read a session, log on the fabsvc side of the
  seal. Give every service its OWN shm staging buffer: an shm cap handed
  to two services against one ref underflows at the second teardown.
- mossfs v3 (CoW, checksums, txg commits, LZ4 compression, XTS
  encryption) is the disk backend; its core (`user/mossfs.zig`) is a pure
  library over `lib/` static modules, so debug it on the host:
  `zig test --dep mosslib -Mroot=user/mossfs.zig -Mmosslib=lib/lib.zig`
  runs the whole suite including both crash-injection sweeps (RamDev
  records every sector run; each cut point and torn final request must
  remount to a valid pre- or post-txg tree). When a commit-path bug hides
  behind the overlay cache, compare a fresh mount (`t_fs2.mount(dev)`)
  against the live instance — disk right + live wrong means cache
  aliasing, both wrong means the commit wrote it.
- `lib/` modules (lz4, xts) are pure and freestanding-safe: no
  allocators, no OS imports, test vectors generated from reference
  implementations checked in as hex. Test them alone with
  `zig test lib/lib.zig`. New shared code goes here as a static module —
  there is no dynamic loader (locked decision in ROADMAP.md).
- Baselines: `zig build bench` / `zig build bench-soft` print primitive
  and core throughput (numbers recorded in DESIGN.md); alice logs
  whole-stack `bench` lines during every fs check run — watch them for
  regressions.
- The fs check runs on an encrypted+compressed volume: the kernel driver
  stages a fixed key via set_key before attach_disk. Wrong key, missing
  key, or a non-blank non-mossfs disk all degrade fssvc to bootfs-only
  serving with a loud log line — auto-format touches only all-zero disks.
- QEMU disks must keep the default writeback cache; `cache=unsafe` drops
  the FLUSH barriers mossfs's crash consistency depends on.
- `run-shell` keeps `zig-out/shell-disk.img` across runs (the check uses
  a fresh disk). Top-level directories are the hierarchy and cannot be
  made through the protocol; fssvc adds a missing standard tier at mount
  (`fssvc: hierarchy upgraded`), so a new tier needs a `std_hierarchy`
  entry in `user/fs.zig`, nothing else. The boot driver's image-store
  setup warns and continues on any refusal — if `run` says there is no
  index, read `zig-out/shell-kernel.log` first.
- Every QEMU config carries `-device virtio-rng-device` (and
  `force-legacy=false`, now in the common args): rngd is part of the
  base system. getrandom is fail-closed — a service that needs random
  bytes must start after rngd has seeded (boot drivers use `spawnRngd`,
  which blocks on `rng.isSeeded()`), and fabsvc refuses attach_net with
  no_entropy otherwise. `-Drng-test` is the drill; `rand` in msh is the
  quickest manual poke.
- EL2 host rules: the per-core pointer is TPIDR_EL2 at EL2 (TPIDR_EL1 is
  the one register VHE does not redirect, and a guest owns it); guest
  EL1 registers are reached by encoding (`S3_5_Cn_Cm_op2`, the EL1
  register's encoding with op1=5) because the assembler gates the
  `_EL12` names behind a v8.1 target; stage-2 registers need the
  `el2vmsa` assembler feature (set on the kernel target). Anything that
  runs while a core is in a guest must first restore HCR_EL2 (vm.guestExit
  does, before anything else).
- User memory is touched ONLY through `kernel/arch/aarch64/uaccess.zig`
  (`copyFromUser`/`copyToUser`/`withUserBuffer`), after the syscall's
  range check: PAN is armed everywhere else and a stray dereference of
  a user pointer is a kernel fault ("privileged access to user memory
  refused"). No PAN toggling anywhere else, and never hold a window
  across a log call or a block; no cap transfer across nodes beyond
  spawn-time grants. All recorded in DESIGN.md "as built" sections.

## The console font

`kernel/font/console8x16.zig` is generated: `tools/mkfont.py
DepartureMono-Regular.otf > kernel/font/console8x16.zig` (Pillow with
FreeType on the host) rasterizes Departure Mono at its native 12 px onto
the 8x16 grid. It is a Modified Version under the SIL Open Font License
(`kernel/font/OFL-1.1.txt`); keep the notice with it. To see the
console, boot a drill's ESP under QEMU with `-monitor unix:PATH,server,nowait`
and send `screendump FILE.ppm` to the socket — the gate only asserts
that the console attached (the panic drill's x86_64 marker).
