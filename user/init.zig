//! The init service: capability wiring + channel activation + supervision,
//! driven by UNIT FILES. An ordinary restartable process — no special
//! kernel status.
//!
//! Every program init can start is a unit: `conf/units/<name>.msh` in the
//! boot archive, an mshl data literal naming the image, its budget and
//! spawn grants, and `give` lines — what it is handed over its boot
//! channel before `go`: a device (from the caps root forwarded to init),
//! another unit's channel (activating that unit first — capability
//! wiring IS the dependency model; there is no ordering anywhere), a
//! shared buffer, a secret from the archive, a filesystem view, a network
//! view, init's own front channel. `start: eager` units start at boot;
//! everything else starts when something asks for it (channel
//! activation). `essential: true` means the system follows this unit's
//! exit. `certify` runs the fabric's certification against a root of
//! trust unit. `install: true` installs the program store through the
//! filesystem unit once it is up.
//!
//! Supervision is one-for-one with a restart budget and backoff: a death
//! notification interrupts init's blocked recv, the dead unit is respawned
//! and re-wired, and dependents holding init's front channel re-request
//! their dependency. Modes (x2): 0 = the Phase 5 demo (a worker drives
//! lazily-started services), 1 = the flap drill, 2 = the system boot,
//! 3 = a user SESSION: the same orchestrator at another radius. The
//! session manager hands it the user's home view, console and settings
//! view over the boot channel; its units come from `conf/units/` in the
//! home (the user's own) or the archive's `conf/session/` template, views
//! it gives derive from the home, and `{ tag: console, session: true }`
//! hands a unit one of the session's own caps.
//!
//! Grant layout (insert order log→chan→spawner): log in x0, the boot
//! channel from root in x1 (device caps arrive on it), spawner at slot 2.

const std = @import("std");
const shared = @import("shared");
const unit_table = shared.units;
const mosslib = @import("mosslib");
const ui = @import("mosslib").ui;
const usys = @import("usys.zig");
const loader = @import("loader.zig");
const fsc = @import("fsclient.zig");
const boot = @import("boot.zig");
const mshl = @import("mosslib").mshl;
const notice = @import("mosslib").notice;
const hubclient = @import("hubclient.zig");

comptime {
    asm (usys.imageHeader("init"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const spawner: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });

// ------------------------------------------------------------------ units

// Includes lazy GUI services as well as the drill profiles in the archive.
const max_units = 256;
const max_gives = unit_table.max_gives;

const GiveKind = enum { unit, device, shm, secret, file, file_cap, view, netview, pin, clock, reset, part, usb_class, root, bootpart, self_init, session_cap };

const Give = struct {
    tag: shared.CapTag,
    kind: GiveKind,
    name: []const u8 = "", // unit name, device name, archive path, fs path
    control: bool = false,
    /// `prefs: true` beside a named unit: its preferences end, narrower
    /// than control (`IntroReq.introduce_prefs`). Only a `named: true`
    /// service mints one; for any other unit the give is not made.
    prefs: bool = false,
    /// `alarms: true` beside a named unit: a poster's end that may also
    /// set alarms (`IntroReq.introduce_alarms`: the notice service lets
    /// that end's notices set for later break through do not disturb).
    alarms: bool = false,
    pages: u64 = 1,
    ro: bool = true,
    allow: u32 = 0, // netview: a one-destination allowlist (v4), 0 = none
    port: u64 = 0,
    mkdir: bool = false, // view: create the directory first (idempotent)
    /// `names: true` on a view (`fs:` or a session's): names only, the
    /// folder's listing and nothing else (`shared.derive_names`).
    names: bool = false,
    /// Which of several: the i-th device of a kind, or the index the
    /// receiver files the cap under (a program handed two consoles).
    index: u64 = 0,
    /// `optional: true`: a give that cannot be made (a second NIC the
    /// machine does not have, a settings view on a boot with no disk)
    /// is skipped, not fatal — the program sees the tag absent.
    optional: bool = false,
    /// `unlock: UNIT` on a `root:` give: when the boot named a
    /// partition, it is UNIT (the key service) that holds it, and the
    /// receiver gets the volume's key and the sectors after the key
    /// record.
    unlock: []const u8 = "",
    /// `unattended: true|false`: made only on a boot whose arguments
    /// say `unattended`, or only on one that does not.
    when_unattended: ?bool = null,
    /// `profiles: [...]`: made only under these boot profiles (bit per
    /// shared.BootProfile; 0 = any). `except: [...]`: not under these.
    /// How one unit takes a different dependency on a different machine
    /// — the filesystem's disk is the memory disk under `serial`.
    only: u128 = 0,
    except: u128 = 0,
    /// `late: true`: not made when the unit starts but once the system
    /// is up (and at each start after), over a channel only this init
    /// holds the other end of (`CapTag.late`). For a dependency that
    /// must not hold up the receiver's start: the screen's display
    /// driver waits on the system volume, whose passphrase the screen
    /// itself is asked for.
    late: bool = false,
};

/// When a give is made at all: every kind of give reads these, a
/// secret or a file as much as a capability. (Secrets once took a path
/// that read none of them, and a passphrase meant for unattended boots
/// was handed over on every boot: 2026-12-02, found on the Pi.)
fn giveConditions(give: *Give, gr: anytype) void {
    if (giveKey(gr, .optional)) |ov| give.optional = ov.asBool();
    if (giveKey(gr, .unattended)) |ov| give.when_unattended = ov.asBool();
    give.only = profileMask(giveKey(gr, .profiles));
    give.except = profileMask(giveKey(gr, .except));
    if (giveKey(gr, .late)) |lv| give.late = lv.asBool();
}

/// A list of boot profile names as a bit per shared.BootProfile.
fn profileMask(v: ?mshl.Value) u128 {
    const list = v orelse return 0;
    if (list != .list) return 0;
    var mask: u128 = 0;
    for (list.list) |item| {
        const pn = str(item) orelse continue;
        if (std.meta.stringToEnum(shared.BootProfile, pn)) |bp| mask |= @as(u128, 1) << @intCast(@intFromEnum(bp));
    }
    return mask;
}

fn parseV4(s: []const u8) ?u32 {
    var v: u32 = 0;
    var octets: usize = 0;
    var cur: u32 = 0;
    var have = false;
    for (s) |c| {
        if (c == '.') {
            if (!have) return null;
            v = (v << 8) | cur;
            octets += 1;
            cur = 0;
            have = false;
        } else if (c >= '0' and c <= '9') {
            cur = cur * 10 + (c - '0');
            if (cur > 255) return null;
            have = true;
        } else return null;
    }
    if (!have or octets != 3) return null;
    return (v << 8) | cur;
}

const Certify = struct {
    root: []const u8,
    node: u64,
    flags: u64,
    /// Where the identity lives across boots (seed + certificate files).
    state: []const u8,
    /// Members to dial once certified (this node's own id is skipped).
    seeds: [4]u64 = @splat(0),
    nseeds: usize = 0,
};

/// The boot's node id (`node=N` in the boot arguments, through root's
/// argument), 0 when none was given; units saying `node: boot` take it.
var boot_node: u64 = 0;

fn nodeId() u64 {
    return if (boot_node == 0) 1 else boot_node;
}

const Unit = struct {
    name: []const u8,
    image: shared.ImageId,
    app: ?shared.apps.Record = null,
    arg: u64 = 0,
    kobj_kb: u64 = 1 << 10,
    // 12 MB: mshrun (the biggest image) with its 512K stack and a working
    // heap. It was 4 MB, sized when the stack was 256K; the web drill's
    // script unit was refused at spawn the day the stack grew. Then 8 MB
    // held aarch64 mshrun's 8252 KB (2328 loaded + 5412 of lazy .bss +
    // 512 of stack, charged whole at spawn) with 4 KB to spare, and a
    // 64 KB growth of its statics refused every unit without a budget
    // key (2026-10-09; HACKING, "budgeted to the edge"). The AMD64 image
    // plus its stack exceeds 8 MB outright: 12 MB leaves room on either
    // port; units with larger needs still declare their own budget.
    user_kb: u64 = 12 << 10,
    /// CPU budget in permille of one core per period (0 = none of its
    /// own) and a partition: cores reserved for this unit alone.
    cpu_permille: u64 = 0,
    cores: u64 = 0,
    flags: u64 = shared.SpawnFlags.grant_log,
    gives: [max_gives]Give = undefined,
    ngives: usize = 0,
    max_restarts: u64 = 0,
    /// `restart: { period: S }`: a life that lasted S seconds earns
    /// the budget back, so `max` counts deaths in a row that each came
    /// within S seconds of their start (a crash loop), not every death
    /// since the boot. 0: the budget is the boot's, and never refills.
    restart_period_ms: u64 = 0,
    /// When it was last started (`usys.nowMs`), for `restart_period_ms`.
    started_ms: u64 = 0,
    /// `instead: NAME`: out of restarts and left down, init starts that
    /// unit in its place, once: what the machine shows when the thing
    /// it stood on cannot be brought back (the sign-in screen's "it
    /// stopped" page). Chosen in the unit file, said in the log.
    instead: []const u8 = "",
    /// Eager under these profiles (bit per shared.BootProfile).
    profiles: u128 = 0,
    essential: bool = false,
    install: bool = false,
    /// `partitions: true`: a partition service (`PartReq`), one of
    /// those asked for the partition the boot named as the system's.
    partitions: bool = false,
    /// `early: true`: among the profile's eager units, started before
    /// the rest — for what must not wait on the others (the fan's
    /// control must not wait for a passphrase to be typed).
    early: bool = false,
    /// `once: true`: started at a boot whose arguments were for that
    /// boot only, whatever the profile: the unit that puts the
    /// standing arguments back.
    once: bool = false,
    /// One-shot (a step): exit 0 starts the units that wait on it
    /// (`after: name`); a non-zero exit takes the system down, unless
    /// the unit has a restart budget, and then it is run again.
    oneshot: bool = false,
    after: []const u8 = "",
    /// `trial: NAME`: started only at a boot whose arguments say
    /// `try=NAME` and are for that boot alone (`once`), and only once the
    /// update service has put the standing ones back on the disk: a
    /// trial never runs at a boot that could repeat (DESIGN, "The Pi's
    /// display controller, stage 2": the recovery's first layer).
    trial: []const u8 = "",
    /// `not_with: [NAME, ...]` (or one NAME): never up at the same time
    /// as those units (either is refused while the other runs): programs
    /// that must not hold one device at once (the display probe and the
    /// display driver; the driver's trials and its standing unit). A
    /// trial this boot names wins over a unit it excludes: that unit is
    /// not started at this boot, whichever is asked for first.
    not_with: [8][]const u8 = @splat(""),
    n_not_with: usize = 0,
    /// `display: NAME`: this unit is that display (`flip`, the Pi's
    /// display driver): started only at a boot whose arguments choose
    /// it (`display=NAME`) or choose none. `display=firmware` is the
    /// explicit choice of the firmware's picture: no unit says it, so
    /// no display driver starts.
    display: []const u8 = "",
    /// `guard: PATH` (a file under the filesystem's root, in a view the
    /// unit is given): the unit writes it before what could leave the
    /// machine unusable and removes it once it has confirmed that it
    /// works. A start that finds it there means the last start never
    /// confirmed: the unit is not started, the log and the
    /// administrators are told, and it stays down until a person
    /// removes the file. An explicit, recorded decision (DESIGN, "The
    /// standing display"), not a fallback: what is used instead is
    /// whatever needs no such unit (`guard_note` says what).
    guard: []const u8 = "",
    /// What the machine does without the unit, for the notice (`the
    /// firmware's display is used`).
    guard_note: []const u8 = "",
    /// A refusal by `display`, a trial's `not_with` or `guard` said once.
    display_said: bool = false,
    guard_said: bool = false,
    /// `script: path`: handed over as the argument text (mshrun reads
    /// the script at that path in its view).
    script: []const u8 = "",
    certify: ?Certify = null,
    /// `named: true`: the service is told who each client is. Its own
    /// channel never leaves this init: a unit file's give of it is an
    /// end the service mints for that unit when init introduces it by
    /// name (`IntroReq`), and asking for it by name is refused.
    named: bool = false,
    /// `drill: true` (or `drill: N`, 1 to 7): a unit of the session
    /// template that exists only in a session the session manager
    /// opened for that drill set (`true` is set 1). 0: an ordinary unit.
    drill: u3 = 0,
    // The instance.
    ctl: u64 = 0,
    chan_b: u64 = 0,
    control_cap: u64 = 0,
    up: bool = false,
    stopped: bool = false,
    /// A step that ran and finished: not run again by what it follows.
    done: bool = false,
    /// Its device had nothing in it (it exited `exit_no_medium`: an
    /// empty card slot), or what it serves from had nothing: left down,
    /// not a failure, no restart and no notice, and passed over as a
    /// unit not for this machine is. Asked for by name, it is tried
    /// again (a card put in since).
    no_medium: bool = false,
    activating: bool = false,
    restarts: u64 = 0,
    /// The last death's exit code, for the unit list (a crash loop shows
    /// its code beside its restart count).
    last_exit: u64 = 0,
    /// How many times it failed (died with a code other than 0) since
    /// this init started it first: what the machine notice says.
    failures: u64 = 0,
    /// The previous `list`'s reading of the domain's lifetime CPU cycles
    /// and when it was taken, so the next reports a rate over the gap.
    cpu_total: u64 = 0,
    cpu_at: u64 = 0,
    /// Its `late` channel, this init's end (a give marked `late: true`).
    late_b: u64 = 0,
    late_made: bool = false,
    /// A trial's refusal said once.
    trial_said: bool = false,
    buf_h: u64 = 0, // its `buf` shm cap, if a give created one
    buf_va: u64 = 0, // ... mapped here (secrets are staged through it)
    identity_restored: bool = false,
};

/// Reserved (`usys.reserved`; DESIGN, "Committed memory"): committed a
/// step at a time as units are loaded (`roomForUnit`), so init holds
/// the units it has, not room for 256 (876 KB at spawn until
/// 2026-12-21). A refused commit leaves that unit out, said in the log.
var units: [max_units]Unit align(4096) linksection(usys.reserved) = undefined;
var units_bits: [mosslib.commit.Region.bitsFor(std.mem.alignForward(usize, @sizeOf([max_units]Unit), 4096))]u64 = undefined;
var units_reg: ?mosslib.commit.Region = null;
var nunits: usize = 0;
var glog: u64 = 0;
var stage: loader.Stage = undefined;
var boot_va: u64 = 0;
var boot_len: u64 = 0;
var front_a: u64 = 0;
var front_b: u64 = 0;
var devices: [boot.max_device_kinds][boot.max_index]u64 = @splat(@splat(0)); // device caps by kind, from root
var entropy_cap: u64 = 0;
/// The partition the boot's arguments name as the system's (`root=`).
var root_part: ?[16]u8 = null;
/// The boot's arguments were for this boot only (`once`): the units
/// that say `once: true` are started, to put the standing ones back.
var once_boot = false;
/// How much the units say (shared.LogLevel): `quiet` makes it warnings
/// only, and a unit the boot named in `debug=` (by its own name or its
/// image's, or "all") is told to say everything. A session's init is a
/// unit like any other and passes its own level down the same way.
var quiet: bool = false;
var debug_units: [boot.max_debug_units][24]u8 = @splat(@splat(0));
var n_debug_units: usize = 0;
/// The trials this boot's arguments name (`try=NAME`).
var try_units: [boot.max_try_units][24]u8 = @splat(@splat(0));
var n_try_units: usize = 0;
/// The display the boot's arguments choose (`display=NAME`), or empty.
var display_choice: [24]u8 = @splat(0);
/// The update service has said the standing arguments are back on the
/// disk (null: not asked yet).
var flags_settled: ?bool = null;
/// The eager units have been started: late gives are made from here.
var system_up = false;

fn levelOf(u: *const Unit) shared.LogLevel {
    if (usys.debugOn()) return .debug;
    for (debug_units[0..n_debug_units]) |*d| {
        const name = std.mem.sliceTo(d, 0);
        if (std.mem.eql(u8, name, "all") or std.mem.eql(u8, name, u.name) or std.mem.eql(u8, name, @tagName(u.image))) return .debug;
        if (std.mem.eql(u8, name, "gfx") and drawsPixels(u)) return .debug;
    }
    return if (quiet) .warn else .info;
}

/// `debug=gfx` names every unit that draws: the display server (whatever
/// unit runs it: `compositor`, `screen`, …) and each unit given a display
/// channel. They tally what a frame cost and say it (DESIGN, "The
/// drawing path"); everything else stays at its level.
fn drawsPixels(u: *const Unit) bool {
    if (u.image == .gpusvc) return true;
    for (u.gives[0..u.ngives]) |g| if (g.tag == .display) return true;
    return false;
}
/// ... and say `unattended`.
var unattended = false;
// Session mode: the home view (views derive from it), the session's own
// caps by tag (handed on with `session: true`), and the unit files read
// from the home (they must outlive the parser's arena).
var session_mode = false;
var session_home: u64 = 0;
var session_gui = false; // the session runs a GUI shell (a display cap was forwarded)
var session_admin = false; // an administrator's session: `introspect` grants are honoured
/// A session opened for a drill, and which set (1 to 7): its template's
/// units of that `drill:` set are kept. In any other session they are
/// not units at all.
var session_drill: u3 = 0;
var session_home_buf: [*]u8 = undefined;
var session_caps: [shared.cap_tag_count]u64 = @splat(0);
/// This init's own buffer on a session's filesystem views (`docs`,
/// `assets`), attached when the first unit is given one: deriving a
/// view names its path through the deriver's buffer.
var session_view_bufs: [shared.cap_tag_count]?[*]u8 = @splat(null);
var session_text: [32 << 10]u8 = undefined;
var session_text_len: usize = 0;
/// The boot profile's bit: `after` steps start only under a profile they list.
var profile_bit: u128 = 0;

// The unit parser's memory: a small arena, reset per file. Reserved,
// committed as a file's parse grows into it.
var heap: [256 << 10]u8 align(4096) linksection(usys.reserved) = undefined;
var heap_bits: [mosslib.commit.Region.bitsFor(heap.len)]u64 = undefined;
var heap_reg: mosslib.commit.Region = undefined;
var fba: mosslib.commit.Bump = undefined;
var interp: mshl.Interp = undefined;
var host_ctx: u8 = 0;

// A unit is parsed into `fba`, which is reset before the next unit — but a
// Unit keeps string slices (give names, fs paths, script) that must
// outlive the parse. Bare words slice the (persistent) archive, but the
// mshl parser copies *quoted* strings into `fba`, so those would dangle;
// copy every kept string into this never-reset pool.
var strpool: [32 << 10]u8 = undefined;
var strpool_used: usize = 0;
fn poolDup(s: []const u8) []const u8 {
    if (s.len == 0 or strpool_used + s.len > strpool.len) return s;
    const dst = strpool[strpool_used .. strpool_used + s.len];
    @memcpy(dst, s);
    strpool_used += s.len;
    return dst;
}

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const Value, _: ?Value) mshl.Error!?Value {
    return null;
}

const Value = mshl.Value;

fn archive() []const u8 {
    return @as([*]const u8, @ptrFromInt(boot_va))[0..boot_len];
}

/// Read every conf/units/*.msh in the archive into `units`.
/// Is this unit up right now? `up` is init's bookkeeping, set at spawn
/// and cleared when superviseDeaths reaps; between the death and the
/// reap the domain is dying or dead, and every query (the `svc` table,
/// the dock's running dot, the launcher) reports that the same way
/// rather than each with its own reading. Stat only observes; it does
/// not consume the death superviseDeaths still has to handle.
fn liveUp(u: *const Unit) bool {
    if (!u.up) return false;
    if (u.ctl == 0) return true;
    const st = usys.domainStat(u.ctl);
    return st.err == .ok and st.data[0] == @intFromEnum(shared.DomainState.alive);
}

/// Room in the unit table for one more; says so in the log when not.
/// A unit silently dropped past the cap is a service that never comes
/// up with nothing to explain why.
fn roomForUnit(path: []const u8) bool {
    if (nunits >= max_units) {
        warnLine("init: TOO MANY UNITS; ignoring ", path);
        return false;
    }
    if (units_reg == null) {
        const bytes: [*]align(4096) u8 = @ptrCast(&units);
        units_reg = usys.reservedRegion(bytes[0..std.mem.alignForward(usize, @sizeOf([max_units]Unit), 4096)], &units_bits);
        units_reg.?.step = 64 << 10;
    }
    units_reg.?.ensureLow((nunits + 1) * @sizeOf(Unit)) catch {
        warnLine("init: no memory for another unit; ignoring ", path);
        return false;
    };
    return true;
}

fn loadUnits() void {
    var it = shared.marcIter(archive());
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, shared.unit_dir) or !std.mem.endsWith(u8, e.path, shared.unit_ext)) continue;
        if (!roomForUnit(e.path)) continue;
        const name = e.path[shared.unit_dir.len .. e.path.len - shared.unit_ext.len];
        fba.reset();
        const v = interp.parseData(e.data) catch {
            warnLine("init: unit file refused: ", name);
            continue;
        };
        if (parseUnit(name, v)) |u| {
            units[nunits] = u;
            nunits += 1;
        } else {
            warnLine("init: unit file invalid: ", name);
        }
    }
}

// A unit file's keys are read through the table (shared/units.zig) and
// nowhere else: each accessor takes only a name the table has, and the
// check below fails this build when the table has a name never read here
// (a key the lint and the Editor would accept and init would ignore).
fn unitKey(r: mshl.Record, comptime k: unit_table.Unit) ?Value {
    return r.get(@tagName(k));
}
fn giveKey(r: mshl.Record, comptime k: unit_table.Give) ?Value {
    return r.get(@tagName(k));
}
fn appKey(r: mshl.Record, comptime k: unit_table.App) ?Value {
    return r.get(@tagName(k));
}
fn budgetKey(r: mshl.Record, comptime k: unit_table.Budget) ?Value {
    return r.get(@tagName(k));
}
fn restartKey(r: mshl.Record, comptime k: unit_table.Restart) ?Value {
    return r.get(@tagName(k));
}
fn certifyKey(r: mshl.Record, comptime k: unit_table.Certify) ?Value {
    return r.get(@tagName(k));
}
comptime {
    @setEvalBranchQuota(20_000_000);
    const src = @embedFile("init.zig");
    for (.{ .{ unit_table.Unit, "unitKey" }, .{ unit_table.Give, "giveKey" }, .{ unit_table.App, "appKey" }, .{ unit_table.Budget, "budgetKey" }, .{ unit_table.Restart, "restartKey" }, .{ unit_table.Certify, "certifyKey" } }) |pair| {
        if (unit_table.unread(pair[0], src, pair[1])) |missing| @compileError("the unit table (shared/units.zig) has `" ++ missing ++ "`, which init never reads through " ++ pair[1]);
    }
    // And the reverse: the unit parser reads no key by a bare string.
    for ([_][2][]const u8{ .{ "fn giveConditions(", "\n}\n" }, .{ "fn parseUnit(", "\nfn str(" } }) |region| {
        const from = std.mem.indexOf(u8, src, region[0]).?;
        const to = std.mem.indexOfPos(u8, src, from, region[1]).?;
        if (std.mem.indexOf(u8, src[from..to], ".get(\"") != null) @compileError("a unit file key read by a bare string in " ++ region[0] ++ "...): read it through the unit table's accessors");
    }
    // `display:`'s words are the displays a boot may choose.
    const bootflags = @import("mosslib").bootflags;
    std.debug.assert(unit_table.displays.words.len == bootflags.displays.len);
    for (unit_table.displays.words, bootflags.displays) |w, d| std.debug.assert(std.mem.eql(u8, w.name, d));
}

fn parseUnit(name: []const u8, v: Value) ?Unit {
    if (v != .record) return null;
    const r = v.record;
    const image_name = str(unitKey(r, .image)) orelse return null;
    const image = std.meta.stringToEnum(shared.ImageId, image_name) orelse return null;
    var u: Unit = .{ .name = name, .image = image };
    if (unitKey(r, .app)) |app| {
        if (app != .record) return null;
        for (app.record.keys) |key| if (!shared.apps.knownKey(key)) return null;
        const pinned = if (appKey(app.record, .dock)) |value| blk: {
            if (value != .bool) return null;
            break :blk value.bool;
        } else false;
        const order = if (appKey(app.record, .order)) |value| blk: {
            const number = int(value) orelse return null;
            if (number < 0 or number > 65535) return null;
            break :blk @as(u32, @intCast(number));
        } else @as(u32, 1000);
        const icon = str(appKey(app.record, .icon)) orelse return null;
        if (ui.icons.parse(icon) == null) return null; // a catalog name (lib/ui/icons)
        u.app = shared.apps.Record.init(name, str(appKey(app.record, .name)) orelse return null, str(appKey(app.record, .description)) orelse return null, icon, str(appKey(app.record, .window)) orelse return null, pinned, order) orelse return null;
    }
    if (unitKey(r, .arg)) |a| u.arg = @intCast(int(a) orelse 0);
    // `node: boot`: the program's node id is the boot's — arg becomes
    // role | node << 8 (netsvc's and fabsvc's shape), and a certify
    // block names this node.
    var node_boot = false;
    if (unitKey(r, .node)) |nd| {
        if (nd == .str and std.mem.eql(u8, nd.str, "boot")) {
            node_boot = true;
            u.arg = (u.arg & 0xff) | (nodeId() << 8);
        }
    }
    if (unitKey(r, .cores)) |cs| {
        if (cs == .list) {
            for (cs.list) |c| {
                if (int(c)) |n| {
                    if (n >= 0 and n < 64) u.cores |= @as(u64, 1) << @intCast(n);
                }
            }
        }
    }
    if (unitKey(r, .budget)) |b| {
        if (b == .record) {
            if (budgetKey(b.record, .kobj)) |k| u.kobj_kb = @intCast(@divTrunc(int(k) orelse 0, 1024));
            if (budgetKey(b.record, .user)) |k| u.user_kb = @intCast(@divTrunc(int(k) orelse 0, 1024));
            // cpu: 500 (permille of one core) or "50%".
            if (budgetKey(b.record, .cpu)) |k| {
                if (int(k)) |n| {
                    u.cpu_permille = @intCast(@max(n, 0));
                } else if (str(k)) |txt| {
                    if (txt.len > 1 and txt[txt.len - 1] == '%') {
                        var pct: u64 = 0;
                        for (txt[0 .. txt.len - 1]) |ch| {
                            if (ch >= '0' and ch <= '9') pct = pct * 10 + (ch - '0');
                        }
                        u.cpu_permille = pct * 10;
                    }
                }
            }
        }
    }
    if (unitKey(r, .grant)) |g| {
        if (g == .list) for (g.list) |item| {
            // A grant the table does not have is passed over, as ever.
            const gn = std.meta.stringToEnum(unit_table.Grant, str(item) orelse continue) orelse continue;
            switch (gn) {
                .log => u.flags |= shared.SpawnFlags.grant_log,
                .spawner => u.flags |= shared.SpawnFlags.grant_spawner,
                .bootfs => u.flags |= shared.SpawnFlags.grant_bootfs,
                // The machine's ledger (every domain's name and costs) is
                // an administrator's to see: a session init grants it only
                // when the session manager marked the session as an admin's.
                .introspect => if (!session_mode or session_admin) {
                    u.flags |= shared.SpawnFlags.grant_introspect;
                } else warnLine("init: introspect grant refused (not an administrator's session): ", name),
                .clock => u.flags |= shared.SpawnFlags.grant_clock,
                // The hypervisor (a VMM unit): the machine's, never a session's.
                .hypervisor => if (!session_mode) {
                    u.flags |= shared.SpawnFlags.grant_hypervisor;
                } else warnLine("init: hypervisor grant refused (a session): ", name),
            }
        };
    }
    if (unitKey(r, .give)) |g| {
        if (g == .list) for (g.list) |item| {
            if (item != .record) continue;
            if (u.ngives == max_gives) {
                warnLine("init: too many capability grants in ", name);
                return null;
            }
            const gr = item.record;
            // A secret is bytes, not a capability: no tag. A file is the
            // same delivery for bytes that are not secret (a settings
            // record from the archive), kept rather than wiped.
            if (giveKey(gr, .secret)) |x| {
                u.gives[u.ngives] = .{ .tag = .buf, .kind = .secret, .name = poolDup(str(x) orelse continue) };
                giveConditions(&u.gives[u.ngives], gr);
                u.ngives += 1;
                continue;
            }
            if (giveKey(gr, .file)) |x| {
                // With a tag, the file is a capability of its own: a
                // mapped buffer (any size) under that tag.
                if (giveKey(gr, .tag)) |t| {
                    const tag = std.meta.stringToEnum(shared.CapTag, str(t) orelse continue) orelse continue;
                    u.gives[u.ngives] = .{ .tag = tag, .kind = .file_cap, .name = str(x) orelse continue };
                } else u.gives[u.ngives] = .{ .tag = .buf, .kind = .file, .name = poolDup(str(x) orelse continue) };
                giveConditions(&u.gives[u.ngives], gr);
                u.ngives += 1;
                continue;
            }
            const tag = std.meta.stringToEnum(shared.CapTag, str(giveKey(gr, .tag)) orelse continue) orelse continue;
            var give: Give = .{ .tag = tag, .kind = .unit, .control = if (giveKey(gr, .control)) |cv| cv.asBool() else false, .prefs = if (giveKey(gr, .prefs)) |pv| pv.asBool() else false, .alarms = if (giveKey(gr, .alarms)) |av| av.asBool() else false };
            if (giveKey(gr, .unit)) |x| {
                give.name = poolDup(str(x) orelse continue);
                // `pin: N` beside a unit: one pin of that pin driver.
                if (giveKey(gr, .pin)) |pn| {
                    give.kind = .pin;
                    give.port = @intCast(@max(int(pn) orelse continue, 0));
                }
                // `part: N` beside a unit: one partition of the disk
                // that partition service reads.
                if (giveKey(gr, .part)) |pn| {
                    give.kind = .part;
                    give.port = @intCast(@max(int(pn) orelse continue, 0));
                }
                // `reset: N` beside a unit: one line of that reset driver.
                if (giveKey(gr, .reset)) |rn| {
                    give.kind = .reset;
                    give.port = @intCast(@max(int(rn) orelse continue, 0));
                }
                // `class: N` beside a unit: the interfaces of one USB
                // class on that host controller's driver (3: keyboards
                // and mice), or with 0 only what is plugged in, to read.
                // `protocol: N` with it: only that protocol of the
                // class (class 3's 1: keyboards, 2: mice).
                if (giveKey(gr, .class)) |cn| {
                    give.kind = .usb_class;
                    give.port = @intCast(@max(int(cn) orelse continue, 0) & 0xff);
                    if (giveKey(gr, .protocol)) |pn| give.port |= (@as(u64, @intCast(@max(int(pn) orelse continue, 0) & 0xff)) << 8) | (1 << 16);
                }
                // `clock: N` beside a unit: one clock of that clock driver.
                if (giveKey(gr, .clock)) |cn| {
                    give.kind = .clock;
                    give.port = @intCast(@max(int(cn) orelse continue, 0));
                }
            } else if (giveKey(gr, .boot)) |x| {
                // `boot: UNIT`: the firmware's boot partition on the
                // disk that holds the system partition the boot named.
                // UNIT is only what the give is written beside (the
                // same name a `root:` give carries); with no partition
                // named there is no such thing, and the give fails.
                give.kind = .bootpart;
                give.name = poolDup(str(x) orelse continue);
            } else if (giveKey(gr, .root)) |x| {
                // `root: UNIT`: the partition the boot named as the
                // system's; when it named none, UNIT's disk.
                give.kind = .root;
                give.name = poolDup(str(x) orelse continue);
            } else if (giveKey(gr, .device)) |x| {
                give.kind = .device;
                give.name = poolDup(str(x) orelse continue);
            } else if (giveKey(gr, .shm)) |x| {
                give.kind = .shm;
                give.pages = @intCast(int(x) orelse 1);
            } else if (giveKey(gr, .fs)) |x| {
                give.kind = .view;
                give.name = poolDup(str(x) orelse continue);
                if (giveKey(gr, .ro)) |ro| give.ro = ro.asBool();
                if (giveKey(gr, .mkdir)) |mk| give.mkdir = mk.asBool();
                if (giveKey(gr, .names)) |nm| give.names = nm.asBool();
            } else if (giveKey(gr, .netview)) |x| {
                give.kind = .netview;
                give.name = poolDup(str(x) orelse continue);
                if (giveKey(gr, .allow)) |al| give.allow = parseV4(str(al) orelse "") orelse continue;
                if (giveKey(gr, .port)) |pt| give.port = @intCast(int(pt) orelse 0);
            } else if (giveKey(gr, .self) != null) {
                give.kind = .self_init;
            } else if (giveKey(gr, .session)) |sv| {
                give.kind = .session_cap;
                // `session: true` hands on the session's capability of
                // this tag; `session: staging` hands on its `staging`
                // under this tag (a program whose whole filesystem is
                // that one folder).
                if (str(sv)) |from| give.name = poolDup(from);
                // `ro: true` on a session's view: a view of that view
                // that cannot write (a program that reads the system
                // volume's size through the settings view, and is not
                // to have the settings to change).
                give.ro = if (giveKey(gr, .ro)) |rv| rv.asBool() else false;
                // `names: true`: a view of it that lists its folder and
                // does nothing else (the checker, completing programs).
                if (giveKey(gr, .names)) |nm| give.names = nm.asBool();
            } else continue;
            if (giveKey(gr, .index)) |ix| give.index = @intCast(@max(int(ix) orelse 0, 0));
            if (giveKey(gr, .unlock)) |x| give.unlock = poolDup(str(x) orelse continue);
            giveConditions(&give, gr);
            u.gives[u.ngives] = give;
            u.ngives += 1;
        };
    }
    if (unitKey(r, .restart)) |rs| {
        if (rs == .record) {
            if (restartKey(rs.record, .max)) |m| u.max_restarts = @intCast(@max(int(m) orelse 0, 0));
            if (restartKey(rs.record, .period)) |p| u.restart_period_ms = @as(u64, @intCast(@max(int(p) orelse 0, 0))) * 1000;
        }
    }
    if (unitKey(r, .instead)) |a| u.instead = poolDup(str(a) orelse "");
    if (unitKey(r, .profiles)) |pl| {
        if (pl == .list) for (pl.list) |item| {
            const pn = str(item) orelse continue;
            if (std.meta.stringToEnum(shared.BootProfile, pn)) |bp| u.profiles |= @as(u128, 1) << @intCast(@intFromEnum(bp));
        };
    }
    if (unitKey(r, .essential)) |e| u.essential = e.asBool();
    if (unitKey(r, .oneshot)) |e| u.oneshot = e.asBool();
    if (unitKey(r, .after)) |a| u.after = poolDup(str(a) orelse "");
    if (unitKey(r, .trial)) |a| u.trial = poolDup(str(a) orelse "");
    if (unitKey(r, .not_with)) |a| switch (a) {
        .str => |one| {
            u.not_with[0] = poolDup(one);
            u.n_not_with = 1;
        },
        .list => |l| for (l) |item| {
            if (u.n_not_with == u.not_with.len) break;
            u.not_with[u.n_not_with] = poolDup(str(item) orelse continue);
            u.n_not_with += 1;
        },
        else => {},
    };
    if (unitKey(r, .display)) |a| u.display = poolDup(str(a) orelse "");
    if (unitKey(r, .guard)) |a| u.guard = poolDup(str(a) orelse "");
    if (unitKey(r, .guard_note)) |a| u.guard_note = poolDup(str(a) orelse "");
    if (unitKey(r, .script)) |sc| u.script = poolDup(str(sc) orelse "");
    // `words: [word, ...]`: words for the script (its `$args`), after
    // the path, NUL-separated as a shell hands a script its words.
    if (unitKey(r, .words)) |al| if (al == .list and u.script.len > 0) {
        var line: [256]u8 = undefined;
        var n: usize = 0;
        if (u.script.len <= line.len) {
            @memcpy(line[0..u.script.len], u.script);
            n = u.script.len;
            for (al.list) |item| {
                const w = str(item) orelse continue;
                if (n + 1 + w.len > line.len) break;
                line[n] = 0;
                @memcpy(line[n + 1 .. n + 1 + w.len], w);
                n += 1 + w.len;
            }
            const d = poolDup(line[0..n]);
            if (n > u.script.len and d.ptr != @as([*]const u8, &line)) u.script = d;
        }
    };
    if (unitKey(r, .install)) |e| u.install = e.asBool();
    if (unitKey(r, .partitions)) |e| u.partitions = e.asBool();
    if (unitKey(r, .early)) |e| u.early = e.asBool();
    if (unitKey(r, .once)) |e| u.once = e.asBool();
    if (unitKey(r, .named)) |e| u.named = e.asBool();
    if (unitKey(r, .drill)) |e| u.drill = switch (e) {
        .int => |n| @intCast(std.math.clamp(n, 0, 7)),
        else => @intFromBool(e.asBool()),
    };
    if (unitKey(r, .certify)) |c| {
        if (c == .record) {
            var flags: u64 = 0;
            if (certifyKey(c.record, .gossip)) |x| if (x.asBool()) {
                flags |= shared.fab_flag_gossip;
            };
            if (certifyKey(c.record, .spawn)) |x| if (x.asBool()) {
                flags |= shared.fab_flag_spawn;
            };
            u.certify = .{
                .root = poolDup(str(certifyKey(c.record, .root)) orelse return null),
                .node = if (node_boot) nodeId() else @intCast(int(certifyKey(c.record, .node)) orelse 1),
                .flags = flags,
                .state = str(certifyKey(c.record, .state)) orelse "state/fabric",
            };
            if (certifyKey(c.record, .seeds)) |sl| {
                if (sl == .list) for (sl.list) |sv| {
                    if (u.certify.?.nseeds == 4) break;
                    if (int(sv)) |n| {
                        u.certify.?.seeds[u.certify.?.nseeds] = @intCast(@max(n, 0));
                        u.certify.?.nseeds += 1;
                    }
                };
            }
        }
    }
    return u;
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .str) x.str else null;
}

fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return if (x == .int) x.int else null;
}

fn unitByName(name: []const u8) ?*Unit {
    for (units[0..nunits]) |*u| {
        if (std.mem.eql(u8, u.name, name)) return u;
    }
    return null;
}

// ------------------------------------------------------------ activation

/// Make sure a unit is up (starting it, and whatever it needs, first).
fn ensureUp(u: *Unit) bool {
    if (u.up) {
        // Never hand out a channel to a corpse: a death we have not yet
        // processed shows up here as a dead instance.
        const st = usys.domainStat(u.ctl);
        if (st.err == .ok and st.data[0] != @intFromEnum(shared.DomainState.dead)) return true;
        u.up = false;
        if (u.control_cap != 0) {
            _ = usys.capDrop(u.control_cap);
            u.control_cap = 0;
        }
        u.restarts += 1;
    }
    if (u.activating) return false; // a dependency cycle in the unit files
    return activate(u);
}

/// The system volume, for the filesystem service: its key (staged
/// through the unit's buffer as any secret is, replacing one given
/// before) and a channel to its sectors, both from the key service,
/// which holds the partition and asks for the passphrase. This call
/// returns when the passphrase has been typed.
fn giveUnlocked(u: *Unit, g: Give) bool {
    const svc = unitByName(g.unlock) orelse return false;
    if (u.buf_va == 0) return false;
    // A new key record needs random numbers: whatever seeds the pool on
    // this machine starts first.
    for (units[0..nunits]) |*e| {
        if (e.up or e.activating or !applicable(e, 0)) continue;
        for (e.gives[0..e.ngives]) |eg| {
            if (eg.kind == .device and std.mem.eql(u8, eg.name, "entropy")) {
                _ = ensureUp(e);
                break;
            }
        }
    }
    if (!ensureUp(svc)) return false;
    var key: [32]u8 = undefined;
    defer @memset(&key, 0);
    inline for (.{ shared.VolReq.key_lo, shared.VolReq.key_hi }, 0..) |req, half| {
        switch (usys.callTyped(shared.VolReq, shared.VolResp, svc.chan_b, req, 0)) {
            .ok => |rep| switch (rep) {
                .words => |w| {
                    std.mem.writeInt(u64, key[half * 16 ..][0..8], w.a, .little);
                    std.mem.writeInt(u64, key[half * 16 + 8 ..][0..8], w.b, .little);
                },
                else => {
                    warnLine("init: the system volume was not opened; its key service is unit ", g.unlock);
                    return false;
                },
            },
            .err => return false,
        }
    }
    const dst: [*]volatile u8 = @ptrFromInt(u.buf_va);
    for (key, 0..) |b, i| dst[i] = b;
    if (!boot.give(u.chan_b, .{ .secret = .{ .off = 0, .len = key.len } }, 0)) return false;
    switch (usys.callTypedCap(shared.VolReq, shared.VolResp, svc.chan_b, .disk, 0)) {
        .ok => |ok| {
            if (ok.cap == 0) return false;
            const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
            _ = usys.capDrop(ok.cap);
            return given;
        },
        .err => return false,
    }
}

/// A channel to the partition with this GUID, asked of every partition
/// service this machine has a disk for; 0 when none has it, or when
/// more than one does (a copied disk: which is meant is not guessed).
/// The partition service that answered for the system partition, the
/// last time it was asked for.
var root_parts: ?*Unit = null;

/// A channel to the firmware's boot partition on the disk the system
/// partition is on: the first partition of that kind in its table. 0
/// when the boot named no system partition, or that disk has none.
fn bootPartition() u64 {
    const id = root_part orelse return 0;
    if (root_parts == null) {
        const probe = rootPartition(id);
        if (probe != 0) _ = usys.capDrop(probe);
    }
    const p = root_parts orelse return 0;
    if (!ensureUp(p)) return 0;
    const n = switch (usys.callTyped(shared.PartReq, shared.PartResp, p.chan_b, .count, 0)) {
        .ok => |rep| switch (rep) {
            .count => |c| c.n,
            else => return 0,
        },
        .err => return 0,
    };
    for (0..n) |i| {
        switch (usys.callTyped(shared.PartReq, shared.PartResp, p.chan_b, .{ .info = .{ .index = i } }, 0)) {
            .ok => |rep| switch (rep) {
                .info => |x| if (x.kind != 1) continue,
                else => continue,
            },
            .err => return 0,
        }
        return switch (usys.callTypedCap(shared.PartReq, shared.PartResp, p.chan_b, .{ .derive = .{ .index = i } }, 0)) {
            .ok => |ok| ok.cap,
            .err => 0,
        };
    }
    return 0;
}

fn rootPartition(id: [16]u8) u64 {
    const req: shared.PartReq = .{ .derive_id = .{
        .lo = std.mem.readInt(u64, id[0..8], .little),
        .hi = std.mem.readInt(u64, id[8..16], .little),
    } };
    var found: u64 = 0;
    var where: []const u8 = "";
    for (units[0..nunits]) |*p| {
        if (!p.partitions or !applicable(p, 0)) continue;
        if (!ensureUp(p)) continue;
        switch (usys.callTypedCap(shared.PartReq, shared.PartResp, p.chan_b, req, 0)) {
            .ok => |ok| {
                if (ok.cap == 0) continue;
                if (found != 0) {
                    warnLine("init: the system partition named at boot is on two disks; using neither. The second: ", p.name);
                    _ = usys.capDrop(ok.cap);
                    _ = usys.capDrop(found);
                    return 0;
                }
                found = ok.cap;
                where = p.name;
                root_parts = p;
            },
            .err => {},
        }
    }
    if (found == 0) {
        _ = usys.warn(glog, "init: the system partition named at boot (root=) is on no disk this machine has a driver for");
    } else logLine("init: the system partition named at boot is on ", where);
    return found;
}

// ------------------------------------------------------------ trials

fn hasLate(u: *const Unit) bool {
    for (u.gives[0..u.ngives]) |g| if (g.late and giveApplies(g)) return true;
    return false;
}

/// Make a unit's late gives over its late channel (`Give.late`): each
/// as `giveOne` makes a give, to that channel instead of the unit's
/// boot channel. An optional one that cannot be made is skipped (a
/// trial not named by this boot), as at a start.
fn makeLate(u: *Unit) void {
    if (u.late_made or u.late_b == 0) return;
    u.late_made = true;
    for (u.gives[0..u.ngives]) |g| {
        if (!g.late or !giveApplies(g)) continue;
        const boot_chan = u.chan_b;
        u.chan_b = u.late_b;
        const ok = giveOne(u, g);
        u.chan_b = boot_chan;
        if (ok) {
            logLine("init: late give made to unit ", u.name);
        } else if (g.optional) {
            logLine("init: optional late give skipped: ", g.name);
        } else warnLine("init: late give failed: ", g.name);
    }
}

fn tryNamed(name: []const u8) bool {
    for (try_units[0..n_try_units]) |*t| if (std.mem.eql(u8, std.mem.sliceTo(t, 0), name)) return true;
    return false;
}

/// A trial unit (`trial: NAME`) starts only when the boot's arguments
/// name it, are for this boot alone, and the update service has written
/// the standing ones back and read them back: so the boot after this
/// one, however this one ends (a black screen, a hang, the power), is
/// an ordinary one.
fn trialAllowed(u: *Unit) bool {
    if (!tryNamed(u.trial)) {
        if (!u.trial_said) logLine("init: a trial, not started: this boot's arguments do not name it (try=NAME): ", u.name);
        u.trial_said = true;
        return false;
    }
    if (!once_boot) {
        if (!u.trial_said) warnLine("init: try= on a boot whose arguments are not for that boot alone (no `once`); the trial is not started, it could repeat: ", u.name);
        u.trial_said = true;
        return false;
    }
    if (flags_settled == null) flags_settled = askSettled();
    if (!flags_settled.?) {
        if (!u.trial_said) warnLine("init: the standing boot arguments are not back on the disk; the trial is not started, it could repeat: ", u.name);
        u.trial_said = true;
        return false;
    }
    if (!u.trial_said) warnLine("init: TRIAL for this boot only (try= with `once`; the standing arguments are back on the disk): starting unit ", u.name);
    u.trial_said = true;
    return true;
}

/// Ask the unit that puts the standing arguments back (`once: true`)
/// for the flags as they now stand on the disk: settled when they are
/// no longer for one boot. It answers after its settling is done (it
/// settles before it serves).
fn askSettled() bool {
    const svc = for (units[0..nunits]) |*o| {
        if (o.once and applicable(o, 0)) break o;
    } else return false;
    if (!ensureUp(svc)) return false;
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return false;
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return false;
    defer _ = usys.shmUnmap(m.data[0]);
    switch (usys.callTyped(shared.WorkReq, shared.WorkResp, svc.chan_b, .attach_buf, sh.data[0])) {
        .ok => {},
        .err => return false,
    }
    const b: [*]u8 = @ptrFromInt(m.data[0]);
    const ask = "\"flags\"";
    @memcpy(b[0..ask.len], ask);
    const n = switch (usys.callTyped(shared.WorkReq, shared.WorkResp, svc.chan_b, .{ .call = .{ .len = ask.len } }, 0)) {
        .ok => |rep| switch (rep) {
            .value => |v| v.len,
            else => return false,
        },
        .err => return false,
    };
    const text = b[0..@min(n, 4096)];
    return std.mem.indexOf(u8, text, "pending: false") != null;
}

/// Whether one unit's `not_with` names the other, either way round.
fn excludes(a: *const Unit, b: *const Unit) bool {
    for (a.not_with[0..a.n_not_with]) |name| if (std.mem.eql(u8, name, b.name)) return true;
    for (b.not_with[0..b.n_not_with]) |name| if (std.mem.eql(u8, name, a.name)) return true;
    return false;
}

/// Will this trial run at this boot (named, `once`, the standing
/// arguments back on the disk)? Asks the update service once, as
/// `trialAllowed` does.
fn trialWillRun(o: *const Unit) bool {
    if (o.trial.len == 0 or !tryNamed(o.trial) or !once_boot) return false;
    if (flags_settled == null) flags_settled = askSettled();
    return flags_settled.?;
}

/// A unit that must not run beside another (`not_with`), either way;
/// and one a trial of this boot excludes, whether or not that trial is
/// up yet: the trial is what this boot is for (the standing display
/// driver is not started at a boot that tries one of the driver's
/// trials, whichever is asked for first).
fn aloneAllowed(u: *Unit) bool {
    if (u.trial.len == 0) for (units[0..nunits]) |*o| {
        if (o == u or !excludes(u, o) or !trialWillRun(o)) continue;
        if (!u.display_said) {
            logLine("init: not started at this boot: a trial its arguments name excludes it (not_with): ", u.name);
            logLine("init:   the trial: ", o.name);
        }
        u.display_said = true;
        return false;
    };
    for (u.not_with[0..u.n_not_with]) |name| {
        if (unitByName(name)) |o| if (liveUp(o)) {
            warnLine("init: not started while a unit it excludes runs (not_with): ", u.name);
            return false;
        };
    }
    for (units[0..nunits]) |*o| {
        if (o == u or !liveUp(o)) continue;
        for (o.not_with[0..o.n_not_with]) |name| if (std.mem.eql(u8, name, u.name)) {
            warnLine("init: not started while a unit that excludes it runs (not_with): ", u.name);
            return false;
        };
    }
    return true;
}

/// A display's unit (`display: NAME`) starts only at a boot whose
/// arguments choose that display (`display=NAME`) or choose none.
fn displayAllowed(u: *Unit) bool {
    const chosen = std.mem.sliceTo(&display_choice, 0);
    if (chosen.len == 0 or std.mem.eql(u8, chosen, u.display)) return true;
    if (!u.display_said) {
        var line: [160]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "init: not started: this boot's arguments choose display={s}, and the unit is display {s}: ", .{ chosen, u.display }) catch "init: not started: this boot's arguments choose another display: ";
        logLine(text, u.name);
    }
    u.display_said = true;
    return false;
}

/// A guarded unit (`guard: PATH`) starts only while its file is not
/// there. Found, or not to be looked for (no filesystem, a read that
/// fails other than "not found"): not started, said in the log, and
/// the administrators told once (a machine notice, as a failure is).
fn guardAllowed(u: *Unit) bool {
    const found: ?bool = blk: {
        if (session_mode) break :blk null;
        const fs = unitByName("fs") orelse break :blk null;
        if (!ensureUp(fs) or fs.buf_va == 0) break :blk null;
        switch (fsc.fsOpen(fs.chan_b, @ptrFromInt(fs.buf_va), u.guard, 0)) {
            .fd => |fd| {
                fsc.fsClose(fs.chan_b, fd);
                break :blk true;
            },
            .err => |e| break :blk if (e == .not_found) false else null,
        }
    };
    if (found == false) return true;
    if (!u.guard_said) {
        u.guard_said = true;
        if (found == null) {
            warnLine("init: NOT STARTED: its guard file could not be looked for (no filesystem, or a read that failed): ", u.name);
        } else {
            warnLine("init: NOT STARTED: its last start was never confirmed (its guard file is still there): ", u.name);
            warnLine("init:   remove the file to start it again (at the machine's shell, rm and the path): ", u.guard);
            if (u.guard_note.len != 0) warnLine("init:   meanwhile ", u.guard_note);
        }
        tellHeld(u, found == true);
    }
    return false;
}

/// Is this unit for this machine: does every device it must be given
/// exist, and is every unit it must be given for this machine too? A
/// driver's unit names its device, so a machine without the device has
/// no use for the unit or for what is built on it; that is not a
/// failure.
fn applicable(u: *const Unit, depth: u32) bool {
    if (depth > 8) return true; // a cycle is activation's to report
    if (u.no_medium) return false;
    for (u.gives[0..u.ngives]) |g| {
        if (g.optional) continue;
        if ((g.only != 0 and g.only & profile_bit == 0) or g.except & profile_bit != 0) continue;
        if (g.when_unattended) |want| if (want != unattended) continue;
        switch (g.kind) {
            .device => {
                if (std.mem.eql(u8, g.name, "entropy")) continue;
                const kind = std.meta.stringToEnum(shared.DeviceKind, g.name) orelse return false;
                if (g.index >= boot.max_index or devices[@intFromEnum(kind)][g.index] == 0) return false;
            },
            .unit, .pin, .clock, .reset, .part, .usb_class => {
                const dep = unitByName(g.name) orelse continue;
                if (!applicable(dep, depth + 1)) return false;
            },
            else => {},
        }
    }
    return true;
}

/// A unit that runs a script is named after the unit, not the script
/// runner: its lines in the log are `[calculator]`, not `[mshrun]`. The
/// kernel takes a domain's name from the image header in the stage the
/// spawner hands it, and the stage is init's: the parent names the
/// child, as it chose its image. A program cannot name itself.
fn nameDomain(u: *const Unit) void {
    if (u.script.len == 0 or u.name.len == 0) return;
    const off = @offsetOf(shared.UserImageHeader, "name");
    const field = stage.slice(off + 16)[off..][0..16];
    @memset(field, 0);
    const n = @min(u.name.len, 16);
    @memcpy(field[0..n], u.name[0..n]);
}

/// Spawn a unit and wire it: stage the image, spawn with its grants and
/// budget, hand it every `give` over its boot channel, go, then the
/// post-boot steps (certification, the store install).
fn activate(u: *Unit) bool {
    if (u.trial.len != 0 and !trialAllowed(u)) return false;
    if (u.display.len != 0 and !displayAllowed(u)) return false;
    if (!aloneAllowed(u)) return false;
    if (u.guard.len != 0 and !guardAllowed(u)) return false;
    u.activating = true;
    defer u.activating = false;
    if (!stage.load(boot_va, boot_len, u.image)) {
        warnLine("init: cannot stage the image for unit ", u.name);
        warnLine("init:   the image is ", loader.Stage.last_refusal);
        return false;
    }
    nameDomain(u);
    const ch = usys.chanCreate();
    if (ch.err != .ok) return false;
    const r = usys.spawnCpu(spawner, stage.handle, u.arg, ch.data[0], u.flags | shared.SpawnFlags.chan_side_a, usys.kbLimits(u.kobj_kb, u.user_kb), usys.cpuBudget(u.cpu_permille, u.cores));
    _ = usys.capDrop(ch.data[0]); // the unit owns its serving side alone
    if (r.err != .ok) {
        _ = usys.capDrop(ch.data[1]);
        warnLine("init: spawn refused for unit ", u.name);
        return false;
    }
    if (u.ctl != 0) _ = usys.capDrop(u.ctl);
    if (u.chan_b != 0) _ = usys.capDrop(u.chan_b);
    u.ctl = r.data[0];
    u.chan_b = ch.data[1];

    var ok = true;
    for (u.gives[0..u.ngives]) |g| {
        if (!ok) break;
        if ((g.only != 0 and g.only & profile_bit == 0) or g.except & profile_bit != 0) continue;
        if (g.when_unattended) |want| if (want != unattended) continue;
        if (g.late) continue; // made once the system is up: `makeLate`
        ok = giveOne(u, g);
        if (!ok and g.optional) {
            logLine("init: optional give skipped: ", @tagName(g.kind));
            ok = true;
        } else if (!ok) warnLine("init: give failed: ", @tagName(g.kind));
    }
    if (ok and u.certify != null) {
        ok = certifySecret(u);
        if (!ok) warnLine("init: certify secret failed for unit ", u.name);
    }
    if (ok and u.script.len > 0) {
        // Whole, however long (a path past 24 bytes goes in a buffer).
        ok = boot.giveArg(u.chan_b, u.script, false);
        if (!ok) warnLine("init: could not hand over the script path of unit ", u.name);
    }
    if (ok and levelOf(u) != .info) {
        ok = boot.give(u.chan_b, .{ .log_level = .{ .level = @intFromEnum(levelOf(u)) } }, 0);
    }
    // A unit with late gives gets the channel they will come over: its
    // serving end; this init keeps the other (no one else can call it).
    if (u.late_b != 0) {
        _ = usys.capDrop(u.late_b);
        u.late_b = 0;
    }
    u.late_made = false;
    if (ok and hasLate(u)) {
        const lc = usys.chanCreate();
        ok = lc.err == .ok;
        if (ok) {
            ok = boot.giveCap(u.chan_b, .late, lc.data[0]);
            _ = usys.capDrop(lc.data[0]);
            if (ok) u.late_b = lc.data[1] else _ = usys.capDrop(lc.data[1]);
        }
    }
    // The user manager hands the boot's `debug=` names on to each
    // session's init, so a name reaches the units a session starts too
    // (`debug=gfx` names the session's windows).
    if (ok and u.image == .users) {
        for (debug_units[0..n_debug_units]) |*d| {
            const w = shared.strToWords(std.mem.sliceTo(d, 0));
            ok = ok and boot.give(u.chan_b, .{ .debug_unit = .{ .a = w[0], .b = w[1], .c = w[2] } }, 0);
        }
    }
    if (ok) {
        if (u.control_cap != 0) _ = usys.capDrop(u.control_cap);
        u.control_cap = 0;
        const ready = usys.callRaw(u.chan_b, shared.encodeMsg(shared.BootReq, .go), 0);
        ok = ready.err == .ok and (shared.decodeMsg(shared.BootResp, ready.data) orelse .refused) == .ok;
        if (ok) u.control_cap = ready.cap else if (ready.cap != 0) {
            _ = usys.capDrop(ready.cap);
        }
    }
    if (!ok) {
        warnLine("init: could not wire unit ", u.name);
        _ = usys.domainDestroy(u.ctl);
        return false;
    }
    u.up = true;
    u.stopped = false;
    u.started_ms = usys.nowMs();
    if (u.certify != null and !certifyFinish(u)) {
        warnLine("init: certification failed for unit ", u.name);
    }
    if (u.install) installStore(u);
    if (u.restarts == 0) logLine("init: started unit ", u.name);
    // Started again once the system is up: its late gives now.
    if (system_up and u.late_b != 0) makeLate(u);
    // The hub is up: what failed before it goes to it now.
    if (u.image == .noticehub and u.named and !session_mode) flushFailures();
    return true;
}

fn giveOne(u: *Unit, g: Give) bool {
    switch (g.kind) {
        .unit => {
            const dep = unitByName(g.name) orelse return false;
            // A unit this machine has no device for is not started to
            // find that out.
            if (!applicable(dep, 0)) return false;
            if (!ensureUp(dep)) return false;
            if (dep.named) return giveIntroduced(u, g, dep);
            if (g.prefs or g.alarms) {
                warnLine("init: a `prefs: true` or `alarms: true` give names a service that does not introduce its clients: ", g.name);
                return false;
            }
            const endpoint = if (g.control) dep.control_cap else dep.chan_b;
            if (endpoint == 0) return false;
            // A network service's endpoints are views, each one holder's
            // buffer and sockets: every unit is given one of its own
            // (DESIGN, "One view, one holder").
            if (g.tag == .net or g.tag == .net_control) {
                const own = boot.netDerive(endpoint) orelse {
                    warnLine("init: the network service would not give a view of its own to ", u.name);
                    return false;
                };
                defer _ = usys.capDrop(own);
                return boot.giveCapAt(u.chan_b, g.tag, g.index, own);
            }
            return boot.giveCapAt(u.chan_b, g.tag, g.index, endpoint);
        },
        .device => {
            // `device: entropy` is the one non-PCI "device": the kernel
            // pool's seeding authority.
            if (std.mem.eql(u8, g.name, "entropy")) {
                if (entropy_cap == 0) return false;
                return boot.giveCap(u.chan_b, g.tag, entropy_cap);
            }
            const kind = std.meta.stringToEnum(shared.DeviceKind, g.name) orelse return false;
            if (g.index >= boot.max_index) return false;
            const cap = devices[@intFromEnum(kind)][g.index];
            if (cap == 0) return false;
            return boot.giveDevice(u.chan_b, cap, @intFromEnum(kind));
        },
        .shm => {
            const s = usys.shmCreate(g.pages);
            if (s.err != .ok) return false;
            if (g.tag != .buf) {
                // Nothing to stage through it: the unit's copy is the only one.
                const gave = boot.giveCap(u.chan_b, g.tag, s.data[0]);
                _ = usys.capDrop(s.data[0]);
                return gave;
            }
            const m = usys.shmMap(s.data[0]);
            if (m.err != .ok) return false;
            // A restarted unit gets a fresh buffer; the last life's goes.
            if (u.buf_va != 0) _ = usys.shmUnmap(u.buf_va);
            if (u.buf_h != 0) _ = usys.capDrop(u.buf_h);
            u.buf_h = s.data[0];
            u.buf_va = m.data[0];
            return boot.giveCap(u.chan_b, g.tag, s.data[0]);
        },
        .file_cap => {
            // The file as a buffer of its own: a u64 length, then the
            // bytes; the unit maps it (boot.Setup.file) and keeps it.
            const bytes = shared.marcFind(archive(), g.name) orelse {
                warnLine("init: not in the archive: ", g.name);
                return false;
            };
            const pages = (8 + bytes.len + 4095) / 4096;
            const s = usys.shmCreate(pages);
            if (s.err != .ok) return false;
            const m = usys.shmMap(s.data[0]);
            if (m.err != .ok) {
                _ = usys.capDrop(s.data[0]);
                return false;
            }
            const dst: [*]u8 = @ptrFromInt(m.data[0]);
            std.mem.writeInt(u64, dst[0..8], bytes.len, .little);
            @memcpy(dst[8 .. 8 + bytes.len], bytes);
            _ = usys.shmUnmap(m.data[0]);
            const gave = boot.giveCap(u.chan_b, g.tag, s.data[0]);
            _ = usys.capDrop(s.data[0]);
            return gave;
        },
        .secret, .file => {
            const bytes = shared.marcFind(archive(), g.name) orelse {
                warnLine("init: not in the archive: ", g.name);
                return false;
            };
            const limit: usize = if (g.kind == .secret) boot.max_secret else boot.max_data;
            if (u.buf_va == 0 or bytes.len > limit) return false;
            const dst: [*]volatile u8 = @ptrFromInt(u.buf_va);
            for (bytes, 0..) |b, i| dst[i] = b;
            if (g.kind == .secret) return boot.give(u.chan_b, .{ .secret = .{ .off = 0, .len = bytes.len } }, 0);
            return boot.give(u.chan_b, .{ .data = .{ .off = 0, .len = bytes.len } }, 0);
        },
        .view => {
            // A session's views derive from its home; the system's from
            // the filesystem unit's root view.
            var chan: u64 = session_home;
            var buf: [*]u8 = session_home_buf;
            if (!session_mode) {
                const fs = unitByName("fs") orelse return false;
                if (!ensureUp(fs) or fs.buf_va == 0) return false;
                chan = fs.chan_b;
                buf = @ptrFromInt(fs.buf_va);
            }
            const path = g.name;
            if (g.mkdir) {
                // Whatever of the path is above it, too.
                mkdirp(chan, buf, path);
                if (!fsc.fsMkdir(chan, buf, path)) return false;
            }
            const derived = if (g.names) fsc.fsDeriveNames(chan, buf, path) else fsc.fsDerive(chan, buf, path, g.ro);
            const view = derived orelse {
                warnLine("init: view derive failed: ", path);
                return false;
            };
            const ok = boot.giveCapAt(u.chan_b, g.tag, g.index, view);
            _ = usys.capDrop(view);
            return ok;
        },
        .netview => {
            const net = unitByName(g.name) orelse return false;
            if (!ensureUp(net)) return false;
            const words = if (g.allow != 0) shared.v4Words(g.allow) else [2]u64{ 0, 0 };
            switch (usys.callTypedCap(shared.NetReq, shared.NetResp, net.chan_b, .{
                .derive = .{ .ip_hi = words[0], .ip_lo = words[1], .port = if (g.allow != 0) g.port else 0 },
            }, 0)) {
                .ok => |ok| {
                    if (ok.cap == 0) return false;
                    const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
                    _ = usys.capDrop(ok.cap);
                    return given;
                },
                .err => return false,
            }
        },
        .pin => {
            const pins = unitByName(g.name) orelse return false;
            if (!ensureUp(pins)) return false;
            switch (usys.callTypedCap(shared.PinReq, shared.PinResp, pins.chan_b, .{ .derive = .{ .pin = g.port } }, 0)) {
                .ok => |ok| {
                    if (ok.cap == 0) return false;
                    const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
                    _ = usys.capDrop(ok.cap);
                    return given;
                },
                .err => return false,
            }
        },
        .part => {
            const parts = unitByName(g.name) orelse return false;
            if (!ensureUp(parts)) return false;
            switch (usys.callTypedCap(shared.PartReq, shared.PartResp, parts.chan_b, .{ .derive = .{ .index = g.port } }, 0)) {
                .ok => |ok| {
                    if (ok.cap == 0) return false;
                    const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
                    _ = usys.capDrop(ok.cap);
                    return given;
                },
                .err => return false,
            }
        },
        .root => {
            const id = root_part orelse {
                // No partition named: the unit file's stand-in, said so.
                const dep = unitByName(g.name) orelse return false;
                if (dep.named) return false;
                logLine("init: the boot names no system partition (root=); the system's disk is unit ", g.name);
                if (!ensureUp(dep)) return false;
                return dep.chan_b != 0 and boot.giveCapAt(u.chan_b, g.tag, g.index, dep.chan_b);
            };
            if (g.unlock.len != 0) return giveUnlocked(u, g);
            const cap = rootPartition(id);
            if (cap == 0) return false;
            const given = boot.giveCapAt(u.chan_b, g.tag, g.index, cap);
            _ = usys.capDrop(cap);
            return given;
        },
        .bootpart => {
            const cap = bootPartition();
            if (cap == 0) {
                _ = usys.log(glog, "init: no boot partition beside the system partition (or the boot named none); not given");
                return false;
            }
            const given = boot.giveCapAt(u.chan_b, g.tag, g.index, cap);
            _ = usys.capDrop(cap);
            return given;
        },
        .usb_class => {
            const host = unitByName(g.name) orelse return false;
            if (!applicable(host, 0) or !ensureUp(host)) return false;
            switch (usys.callTypedCap(shared.UsbReq, shared.UsbResp, host.chan_b, .{ .derive = .{ .class = g.port } }, 0)) {
                .ok => |ok| {
                    if (ok.cap == 0) return false;
                    const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
                    _ = usys.capDrop(ok.cap);
                    return given;
                },
                .err => return false,
            }
        },
        .reset => {
            const resets = unitByName(g.name) orelse return false;
            if (!applicable(resets, 0) or !ensureUp(resets)) return false;
            switch (usys.callTypedCap(shared.ResetReq, shared.ResetResp, resets.chan_b, .{ .derive = .{ .line = g.port } }, 0)) {
                .ok => |ok| {
                    if (ok.cap == 0) return false;
                    const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
                    _ = usys.capDrop(ok.cap);
                    return given;
                },
                .err => return false,
            }
        },
        .clock => {
            const clocks = unitByName(g.name) orelse return false;
            if (!ensureUp(clocks)) return false;
            switch (usys.callTypedCap(shared.ClockReq, shared.ClockResp, clocks.chan_b, .{ .derive = .{ .clock = g.port } }, 0)) {
                .ok => |ok| {
                    if (ok.cap == 0) return false;
                    const given = boot.giveCapAt(u.chan_b, g.tag, g.index, ok.cap);
                    _ = usys.capDrop(ok.cap);
                    return given;
                },
                .err => return false,
            }
        },
        .self_init => {
            // A unit given a service that is told who its clients are
            // gets an end of this channel badged for it alone, so it can
            // ask for its end of that service again by `reintroduce`
            // (the service was started again) and be known by the
            // badge. Every other unit gets the plain end: a badge is a
            // kernel table entry, spent only where it is used.
            // `{ tag: again, self: true }`: an end that asks one thing,
            // `reintroduce`, for this unit's own gives (a service of its
            // started afresh after its end died): nothing else this init
            // answers, not a unit by name and not a stop.
            if (g.tag == .again) {
                const end = usys.chanMint(front_a, unitBadge(u) | again_badge);
                if (end.err != .ok) return false;
                defer _ = usys.capDrop(end.data[1]);
                return boot.giveCap(u.chan_b, g.tag, end.data[1]);
            }
            if (!introducedTo(u)) return boot.giveCap(u.chan_b, g.tag, front_b);
            const minted = usys.chanMint(front_a, unitBadge(u));
            if (minted.err != .ok) return false;
            defer _ = usys.capDrop(minted.data[1]);
            return boot.giveCap(u.chan_b, g.tag, minted.data[1]);
        },
        .session_cap => {
            const from: shared.CapTag = if (g.name.len > 0) (std.meta.stringToEnum(shared.CapTag, g.name) orelse return false) else g.tag;
            const cap = session_caps[@intFromEnum(from)];
            if (cap == 0) return false;
            // A filesystem view has one holder's buffer: every unit
            // gets a view of its own derived from the session's, or
            // two of them (two terminals asking for help, two
            // browsers reading the trust roots) read each other's
            // requests. Every view: until 2026-12-11 the settings view
            // (`conf`) was handed on whole when writable, and from
            // round 6 the update checker, started with the session,
            // attached its buffer to it beside the top bar's; the bar
            // read the system's time zone through the checker's buffer,
            // got nothing, and the session showed UTC. A derived view
            // is never wider than the session's (the service keeps a
            // read-only view read-only); the documentation, the assets
            // and the logs are read-only whatever the give says.
            if (fsViewTag(from)) {
                const i = @intFromEnum(from);
                if (session_view_bufs[i] == null) session_view_bufs[i] = @ptrFromInt(fsc.attachBuf(cap).va);
                const ro = g.ro or g.tag == .docs or g.tag == .assets or from == .logs;
                const derived = if (g.names) fsc.fsDeriveNames(cap, session_view_bufs[i].?, "") else fsc.fsDerive(cap, session_view_bufs[i].?, "", ro);
                const own = derived orelse return false;
                defer _ = usys.capDrop(own);
                return boot.giveCapAt(u.chan_b, g.tag, g.index, own);
            }
            // The network likewise: a view is one holder's buffer and
            // sockets. Handed on whole (until 2026-12-11), Settings, the
            // Browser, Software Update and its checker all held one view,
            // and the last to attach a buffer owned it: the others' sends
            // went out carrying its bytes (the Browser's TLS records to
            // the update server) and their answers landed in its memory.
            if (from == .net or from == .net_control) {
                const own = boot.netDerive(cap) orelse {
                    warnLine("init: the network service would not give a view of its own to ", u.name);
                    return false;
                };
                defer _ = usys.capDrop(own);
                return boot.giveCap(u.chan_b, g.tag, own);
            }
            return boot.giveCap(u.chan_b, g.tag, cap);
        },
    }
}

/// A give of a `named` service: init introduces the unit to it by the
/// unit's name, on the service's own channel (which only this init
/// holds), and the service mints an end filed under that name. The end
/// goes to the unit; init keeps no copy, so the end's death is the
/// unit's. A unit cannot be introduced as another: the name is the one
/// its unit file was read under, and nothing it sends is consulted.
fn giveIntroduced(u: *Unit, g: Give, dep: *Unit) bool {
    const cap = introduce(u.name, g, dep) orelse return false;
    defer _ = usys.capDrop(cap);
    return boot.giveCapAt(u.chan_b, g.tag, g.index, cap);
}

/// Ask `dep` (a `named: true` service) to mint an end for `name`, of
/// the kind the give says: the end, or null when it would not.
fn introduce(name: []const u8, g: Give, dep: *Unit) ?u64 {
    if (name.len > 24) {
        warnLine("init: a unit's name is too long to be introduced to a service (24 bytes at most): ", name);
        return null;
    }
    const w = shared.strToWords(name);
    const req: shared.IntroReq = if (g.control)
        .{ .introduce_control = .{ .a = w[0], .b = w[1], .c = w[2] } }
    else if (g.prefs)
        .{ .introduce_prefs = .{ .a = w[0], .b = w[1], .c = w[2] } }
    else if (g.alarms)
        .{ .introduce_alarms = .{ .a = w[0], .b = w[1], .c = w[2] } }
    else
        .{ .introduce = .{ .a = w[0], .b = w[1], .c = w[2] } };
    switch (usys.callTypedCap(shared.IntroReq, shared.IntroResp, dep.chan_b, req, 0)) {
        .ok => |ok| {
            if (ok.rep != .introduced or ok.cap == 0) {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                warnLine("init: the service would not take this unit as a client: ", name);
                return null;
            }
            return ok.cap;
        },
        .err => return null,
    }
}

/// The badge of a unit's own end of this init's channel: its place in
/// the unit table, from 1 (0 is the plain end everyone else holds).
fn unitBadge(u: *const Unit) u64 {
    return (@intFromPtr(u) - @intFromPtr(&units[0])) / @sizeOf(Unit) + 1;
}

/// The bit that marks a unit's `again` end (`CapTag.again`): it may
/// ask `reintroduce` and nothing else.
const again_badge: u64 = 1 << 32;

/// Does any give of this unit's name a `named: true` service?
fn introducedTo(u: *const Unit) bool {
    for (u.gives[0..u.ngives]) |g| {
        if (g.kind != .unit) continue;
        const dep = unitByName(g.name) orelse continue;
        if (dep.named) return true;
    }
    return false;
}

/// Is a give made on this boot (its profile and unattended conditions)?
fn giveApplies(g: Give) bool {
    if ((g.only != 0 and g.only & profile_bit == 0) or g.except & profile_bit != 0) return false;
    if (g.when_unattended) |want| if (want != unattended) return false;
    return true;
}

// ------------------------------------------------------------ machine notices
//
// Init knows when a unit fails, and says so to the machine's notice hub
// (user/noticehub.zig) for administrators: one notice per unit, updated
// by its key as the failures count up, so a crash loop is one notice and
// not a flood. Init starts the hub like any unit, so it posts on an end
// it introduces itself to the hub by (as `init`), once the hub is up;
// failures before that wait here, eight at most (the newest of a unit's
// replaces its older one), and go when the hub comes up. A session's
// init has no hub and posts nothing.

/// `held`: not a failure but a guarded unit left down (`guard`): its
/// guard file was found (`down` true) or could not be looked for.
const Failure = struct { unit: *Unit, exit: u64, down: bool, held: bool = false };
var failures_queued: [8]Failure = undefined;
var n_failures_queued: usize = 0;
var hub_end: hubclient.End = .{ .pages = 1 };

fn hubUnit() ?*Unit {
    if (session_mode) return null;
    for (units[0..nunits]) |*u| {
        if (u.image == .noticehub and u.named) return u;
    }
    return null;
}

/// Init's own end of the hub, introduced the first time it is wanted
/// while the hub is up. False while the hub is not up (nothing starts
/// it for this: what gives it to a unit does).
fn hubReady() bool {
    if (hub_end.chan != 0) return true;
    const h = hubUnit() orelse return false;
    if (!liveUp(h)) return false;
    hub_end.chan = introduce("init", .{ .tag = .hubpost, .kind = .unit }, h) orelse return false;
    return true;
}

/// A guarded unit left down (`guardAllowed`): queued as a failure is.
fn tellHeld(u: *Unit, found: bool) void {
    if (session_mode) return;
    const f: Failure = .{ .unit = u, .exit = 0, .down = found, .held = true };
    if (n_failures_queued == failures_queued.len) {
        std.mem.copyForwards(Failure, failures_queued[0 .. n_failures_queued - 1], failures_queued[1..n_failures_queued]);
        n_failures_queued -= 1;
    }
    failures_queued[n_failures_queued] = f;
    n_failures_queued += 1;
    // Unlike a failure (whose unit's dependents bring the hub up soon
    // enough), a unit left down by its guard may be the only reason
    // anything would post at this boot, and the notice is how an
    // administrator learns what the machine chose: the hub is started
    // for it (it is lazy, and starting it is its unit file's business).
    if (hubUnit()) |h| _ = ensureUp(h);
    flushFailures();
}

fn tellFailure(u: *Unit, down: bool) void {
    if (session_mode or u.last_exit == 0) return;
    u.failures += 1;
    const f: Failure = .{ .unit = u, .exit = u.last_exit, .down = down };
    for (failures_queued[0..n_failures_queued]) |*q| {
        if (q.unit == u and !q.held) {
            q.* = f;
            return flushFailures();
        }
    }
    if (n_failures_queued == failures_queued.len) {
        std.mem.copyForwards(Failure, failures_queued[0 .. n_failures_queued - 1], failures_queued[1..n_failures_queued]);
        n_failures_queued -= 1;
    }
    failures_queued[n_failures_queued] = f;
    n_failures_queued += 1;
    flushFailures();
}

/// Post what is queued, oldest first. A hub that has gone is asked for
/// once more (it may have been started again); one that says too fast
/// keeps the rest for the next failure.
fn flushFailures() void {
    var tries: u32 = 0;
    while (n_failures_queued > 0) {
        if (!hubReady()) return;
        const f = failures_queued[0];
        var title_b: [notice.max_title]u8 = undefined;
        var body_b: [notice.max_body]u8 = undefined;
        var key_b: [notice.max_key]u8 = undefined;
        const title = if (f.held)
            std.fmt.bufPrint(&title_b, "{s} was not started", .{f.unit.name}) catch "A service was not started"
        else
            std.fmt.bufPrint(&title_b, "{s} stopped unexpectedly", .{f.unit.name}) catch "A service stopped unexpectedly";
        const body = if (f.held and f.down)
            std.fmt.bufPrint(&body_b, "Its last start never confirmed that it works: {s} is still there, so it stays stopped until that file is removed (rm {s} at the machine's shell).{s}{s}", .{ f.unit.guard, f.unit.guard, if (f.unit.guard_note.len != 0) " Meanwhile " else "", f.unit.guard_note }) catch ""
        else if (f.held)
            std.fmt.bufPrint(&body_b, "Its guard file ({s}) could not be looked for, so it was not started on this boot.", .{f.unit.guard}) catch ""
        else if (f.down)
            std.fmt.bufPrint(&body_b, "It exited with code {d}. It has failed {d} times and is left stopped.", .{ f.exit, f.unit.failures }) catch ""
        else
            std.fmt.bufPrint(&body_b, "It exited with code {d} and was started again. Failures since the machine started: {d}.", .{ f.exit, f.unit.failures }) catch "";
        const key = std.fmt.bufPrint(&key_b, "{s}-{s}", .{ if (f.held) "held" else "fail", f.unit.name }) catch "fail";
        const spec: notice.Spec = .{ .title = title, .body = body, .icon = "activity", .key = key, .urgency = if (f.down and !f.held) .critical else .normal };
        switch (hubclient.post(&hub_end, spec, .admins)) {
            .seq => {},
            .gone => {
                hub_end.reset();
                tries += 1;
                if (tries > 1) return;
                continue;
            },
            .refused => |why| {
                if (why == .too_fast) return;
                warnLine("init: the notice hub refused a unit's notice: ", f.unit.name);
            },
        }
        std.mem.copyForwards(Failure, failures_queued[0 .. n_failures_queued - 1], failures_queued[1..n_failures_queued]);
        n_failures_queued -= 1;
    }
}

/// Session mode: the units are the user's own (`conf/units/` in the
/// home) when there are any, else the archive's template.
fn loadSessionUnits() void {
    const count = fsc.fsList(session_home, session_home_buf, shared.unit_dir[0 .. shared.unit_dir.len - 1]) orelse 0;
    var names: [1024]u8 = undefined;
    const k = @min(count, names.len);
    @memcpy(names[0..k], session_home_buf[0..k]);
    var it = std.mem.splitScalar(u8, names[0..k], '\n');
    while (it.next()) |fname| {
        if (!std.mem.endsWith(u8, fname, shared.unit_ext) or !roomForUnit(fname)) continue;
        var path: [96]u8 = undefined;
        const p = joinPath(@ptrCast(&path), shared.unit_dir[0 .. shared.unit_dir.len - 1], fname);
        const name = fname[0 .. fname.len - shared.unit_ext.len];
        const text = readHome(p) orelse continue;
        const kept_name = keep(name) orelse continue;
        fba.reset();
        const v = interp.parseData(text) catch {
            warnLine("init: unit file refused: ", name);
            continue;
        };
        if (parseUnit(kept_name, v)) |u| {
            if (u.drill != session_drill and u.drill != 0) continue;
            units[nunits] = u;
            nunits += 1;
        } else warnLine("init: unit file invalid: ", name);
    }
    if (nunits > 0) return;
    // No per-user units: fall back to the archive template — the graphical
    // one for a GUI session, the console one otherwise.
    const tmpl_dir = if (session_gui) shared.session_gui_unit_dir else shared.session_unit_dir;
    var ai = shared.marcIter(archive());
    while (ai.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, tmpl_dir) or !std.mem.endsWith(u8, e.path, shared.unit_ext)) continue;
        if (!roomForUnit(e.path)) break;
        const name = e.path[tmpl_dir.len .. e.path.len - shared.unit_ext.len];
        fba.reset();
        const v = interp.parseData(e.data) catch continue;
        if (parseUnit(name, v)) |u| {
            if (u.drill != session_drill and u.drill != 0) continue;
            units[nunits] = u;
            nunits += 1;
        }
    }
}

/// First login into a fresh home: copy the archive's home skeleton
/// (`conf/skel/*`) into the home's `conf/` for any file it lacks, so a new
/// user starts with config of their own — today the per-user font layer.
/// An existing file is never touched: the user's own choice always wins.
fn seedHomeSkel() void {
    var ai = shared.marcIter(archive());
    var made_conf = false;
    while (ai.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, shared.home_skel_dir)) continue;
        const base = e.path[shared.home_skel_dir.len..];
        if (base.len == 0 or std.mem.indexOfScalar(u8, base, '/') != null) continue; // top-level files only
        var pbuf: [96]u8 = undefined;
        if (5 + base.len > pbuf.len) continue;
        @memcpy(pbuf[0..5], "conf/");
        @memcpy(pbuf[5 .. 5 + base.len], base);
        const dest = pbuf[0 .. 5 + base.len];
        switch (fsc.fsOpen(session_home, session_home_buf, dest, 0)) {
            .fd => |fd| {
                fsc.fsClose(session_home, fd); // already there — leave it
                continue;
            },
            .err => {},
        }
        if (!made_conf) {
            _ = fsc.fsMkdir(session_home, session_home_buf, "conf");
            made_conf = true;
        }
        const fd = switch (fsc.fsOpen(session_home, session_home_buf, dest, 1)) {
            .fd => |fd| fd,
            .err => continue,
        };
        _ = fsc.fsWrite(session_home, session_home_buf, fd, e.data);
        fsc.fsClose(session_home, fd);
        logLine("init: seeded home config ", dest);
    }
}

/// Read a whole small file from the home into the persistent text area.
fn readHome(path: []const u8) ?[]const u8 {
    const fd = switch (fsc.fsOpen(session_home, session_home_buf, path, 0)) {
        .fd => |fd| fd,
        .err => return null,
    };
    defer fsc.fsClose(session_home, fd);
    const n = fsc.fsRead(session_home, fd, 4096) orelse return null;
    return keep(session_home_buf[0..n]);
}

fn keep(text: []const u8) ?[]const u8 {
    if (session_text_len + text.len > session_text.len) return null;
    const out = session_text[session_text_len .. session_text_len + text.len];
    @memcpy(out, text);
    session_text_len += text.len;
    return out;
}

/// Before go: the identity secret — the node's seed (restored from its
/// state, or born now from the kernel pool and kept there) plus the
/// root's cluster key — into the unit's buffer.
/// Certified: dial the configured seeds (not ourselves). A seed that
/// is not up yet is retried for a while — the other node may be booting.
fn dialSeeds(u: *Unit) void {
    const c = u.certify.?;
    for (c.seeds[0..c.nseeds]) |seed| {
        if (seed == nodeId()) continue;
        var joined = false;
        for (0..60) |_| {
            switch (usys.callTyped(shared.FabReq, shared.FabResp, u.chan_b, .{ .connect_peer = .{ .node = seed } }, 0)) {
                .ok => |rep| if (rep == .ok) {
                    joined = true;
                    break;
                },
                .err => break,
            }
            usys.sleepMs(500);
        }
        if (joined) logLine("init: joined the fabric via a seed for unit ", u.name) else warnLine("init: could not reach a seed for unit ", u.name);
    }
}

fn certifySecret(u: *Unit) bool {
    const c = u.certify.?;
    const root = unitByName(c.root) orelse return false;
    const fs = unitByName("fs") orelse return false;
    if (!ensureUp(fs) or fs.buf_va == 0 or u.buf_va == 0) return false;
    if (!ensureUp(root) or root.buf_va == 0) return false;
    var seed: [32]u8 = undefined;
    var seed_path: [64]u8 = undefined;
    const sp = joinPath(&seed_path, c.state, "identity.seed");
    if (stateRead(fs, sp, &seed)) {
        u.identity_restored = true;
    } else {
        // Born here, from this node's entropy — never handed in.
        var tries: usize = 0;
        while (usys.getrandom(&seed) != .ok) : (tries += 1) {
            if (tries == 50) return false; // rngd never seeded the pool
            usys.sleepMs(100);
        }
        if (!stateWrite(fs, sp, &seed)) return false;
        u.identity_restored = false;
    }
    switch (usys.callTyped(shared.RootReq, shared.FabResp, root.chan_b, .cluster_key, 0)) {
        .ok => |rep| if (rep != .num) return false,
        .err => return false,
    }
    const dst: [*]volatile u8 = @ptrFromInt(u.buf_va);
    const pk: [*]const volatile u8 = @ptrFromInt(root.buf_va);
    for (0..32) |i| dst[i] = seed[i];
    for (0..32) |i| dst[32 + i] = pk[i];
    @memset(&seed, 0);
    return boot.give(u.chan_b, .{ .secret = .{ .off = 0, .len = 64 } }, 0);
}

/// After go: install the certificate — the one kept in state if the
/// identity was restored, else a fresh one from the root of trust over
/// the public key the unit hands back, kept in state for next time.
/// set_cert opens the network (retried while the entropy pool seeds).
fn certifyFinish(u: *Unit) bool {
    const c = u.certify.?;
    const fs = unitByName("fs") orelse return false;
    var cert_path: [64]u8 = undefined;
    const cp = joinPath(&cert_path, c.state, "identity.cert");
    var cert: [shared.fab_cert_len]u8 = undefined;
    const ub: [*]volatile u8 = @ptrFromInt(u.buf_va);
    if (u.identity_restored and stateRead(fs, cp, &cert)) {
        logLine("init: fabric identity restored from state for unit ", u.name);
    } else {
        const root = unitByName(c.root) orelse return false;
        if (!ensureUp(root) or root.buf_va == 0) return false;
        switch (usys.callTyped(shared.FabReq, shared.FabResp, u.chan_b, .identity_key, 0)) {
            .ok => |rep| if (rep != .num) return false,
            .err => return false,
        }
        const pk: [*]const volatile u8 = @ptrFromInt(u.buf_va);
        const rb: [*]volatile u8 = @ptrFromInt(root.buf_va);
        for (0..32) |i| rb[i] = pk[i];
        switch (usys.callTyped(shared.RootReq, shared.FabResp, root.chan_b, .{ .issue = .{
            .node = c.node,
            .flags_serial = c.flags | (1 << 8),
            .image_mask = ~@as(u64, 0),
        } }, 0)) {
            .ok => |rep| if (rep != .num) return false,
            .err => return false,
        }
        for (0..shared.fab_cert_len) |i| cert[i] = rb[i];
        if (!stateWrite(fs, cp, &cert)) return false;
        logLine("init: fabric identity born and certified for unit ", u.name);
    }
    for (0..shared.fab_cert_len) |i| ub[i] = cert[i];
    var attempt: usize = 0;
    while (attempt < 30) : (attempt += 1) {
        switch (usys.callTyped(shared.FabReq, shared.FabResp, u.chan_b, .{ .set_cert = .{ .off = 0, .len = shared.fab_cert_len } }, 0)) {
            .ok => |rep| switch (rep) {
                .ok => {
                    dialSeeds(u);
                    return true;
                },
                .fab_err => |e| {
                    if (e.code != @intFromEnum(shared.FabErr.no_entropy)) return false;
                    usys.sleepMs(100); // rngd is still seeding the pool
                },
                else => return false,
            },
            .err => return false,
        }
    }
    return false;
}

/// Read a whole small file from the root-of-trust view into `out`
/// (exactly out.len bytes, else false).
fn stateRead(fs: *Unit, path: []const u8, out: []u8) bool {
    const buf: [*]u8 = @ptrFromInt(fs.buf_va);
    const fd = switch (fsc.fsOpen(fs.chan_b, buf, path, 0)) {
        .fd => |fd| fd,
        .err => return false,
    };
    defer fsc.fsClose(fs.chan_b, fd);
    const n = fsc.fsRead(fs.chan_b, fd, out.len + 1) orelse return false;
    if (n != out.len) return false;
    @memcpy(out, buf[0..out.len]);
    return true;
}

fn stateWrite(fs: *Unit, path: []const u8, data: []const u8) bool {
    const buf: [*]u8 = @ptrFromInt(fs.buf_va);
    if (!writeFile(fs.chan_b, buf, path, data)) return false;
    return fsc.fsSync(fs.chan_b);
}

fn joinPath(out: *[64]u8, dir: []const u8, name: []const u8) []const u8 {
    const n = @min(dir.len, out.len - name.len - 1);
    @memcpy(out[0..n], dir[0..n]);
    out[n] = '/';
    @memcpy(out[n + 1 .. n + 1 + name.len], name);
    return out[0 .. n + 1 + name.len];
}

/// The program store: derive the root view from a freshly started
/// filesystem unit and install the archive's images.
fn installStore(u: *Unit) void {
    if (u.buf_va == 0) return;
    const view = fsc.fsDerive(u.chan_b, @ptrFromInt(u.buf_va), "", false) orelse return;
    const buf: [*]u8 = @ptrFromInt(fsc.attachBuf(view).va);
    _ = installImages(view, buf);
    installAssets(view, buf);
    _ = usys.capDrop(view);
}

/// Seed the `assets/` tier from the archive: every entry under
/// `assets/` becomes a file at the same path, created only if absent so
/// an updated copy (written into the live filesystem) survives reboots.
/// This is the one way reference data ships with the system and is
/// updated in a running one — a program reads its asset from a view and
/// reloads when the file's mtime advances; no rebuild, no restart.
fn installAssets(view: u64, buf: [*]u8) void {
    var it = shared.marcIter(archive());
    var seeded: u64 = 0;
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, shared.assets_dir)) continue;
        mkdirp(view, buf, e.path); // the tier exists; create nested dirs
        if (fsc.fsStat(view, buf, e.path) == null) {
            if (writeFile(view, buf, e.path, e.data)) seeded += 1;
        }
    }
    if (seeded > 0) {
        _ = fsc.fsSync(view);
        _ = usys.log(glog, "init: seeded the assets tier from the archive");
    }
}

/// Create every directory prefix of `path` (a/b/c.pem -> a, a/b), each
/// idempotently. `path` names a file; its own last component is not a dir.
fn mkdirp(view: u64, buf: [*]u8, path: []const u8) void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |slash| {
        _ = fsc.fsMkdir(view, buf, path[0..slash]); // idempotent; ignore "exists"
        i = slash + 1;
    }
}

// ------------------------------------------------------------ supervision

/// Let go of a unit's domain for good. The kernel keeps a dead
/// domain's slot until the last handle to it is dropped, and a unit
/// that is down to stay (a step that finished, one out of restarts,
/// one stopped by request) kept its handle until it was next started,
/// which for those is never: on the Raspberry Pi 5 the slots ran out
/// with three of them held by the dead, and stopping a unit to make
/// room made none (2026-12-07).
fn letGo(u: *Unit) void {
    if (u.ctl != 0) _ = usys.capDrop(u.ctl);
    u.ctl = 0;
}

/// The session's capabilities that are filesystem views.
fn fsViewTag(t: shared.CapTag) bool {
    return switch (t) {
        // (Not `view`: the session's home, which this init derives from
        // through its own buffer, and hands on only as derived views.)
        .conf, .store, .docs, .assets, .logs, .staging => true,
        else => false,
    };
}

fn clearNoMedium(u: *Unit, depth: u32) void {
    if (depth > 8) return;
    u.no_medium = false;
    for (u.gives[0..u.ngives]) |g| {
        if (g.kind != .unit) continue;
        if (unitByName(g.name)) |dep| clearNoMedium(dep, depth + 1);
    }
}

/// Whether a unit it is given (`{ tag: disk, unit: sd }`) is down for
/// want of a medium, or has just died of it.
fn followsNoMedium(u: *const Unit) bool {
    for (u.gives[0..u.ngives]) |g| {
        if (g.kind != .unit) continue;
        const dep = unitByName(g.name) orelse continue;
        if (dep.no_medium or takeNoMedium(dep)) return true;
    }
    return false;
}

/// A unit found dead with `shared.exit_no_medium` (its slot was
/// empty): left down, said once, no restart and no notice. True when
/// it was.
fn takeNoMedium(u: *Unit) bool {
    if (!u.up or u.ctl == 0 or u.stopped or u.essential) return false;
    // Dying will do: its exit code is set as it exits, and what it
    // served hears it is gone (and may be seen dead first) before its
    // teardown ends.
    const st = usys.domainStat(u.ctl);
    if (st.err != .ok or st.data[0] == @intFromEnum(shared.DomainState.alive)) return false;
    if (st.data[1] != shared.exit_no_medium) return false;
    u.up = false;
    u.last_exit = 0;
    u.cpu_at = 0;
    if (u.control_cap != 0) {
        _ = usys.capDrop(u.control_cap);
        u.control_cap = 0;
    }
    u.no_medium = true;
    logLine("init: nothing in the device to serve (no medium); left down until asked for again: ", u.name);
    letGo(u);
    return true;
}

/// One-for-one supervision with budget + backoff; an essential unit's
/// exit takes the system down with its code.
fn superviseDeaths() void {
    // First whoever found its slot empty, so that what was serving from
    // it, dead in the same breath, is seen to follow it below and not
    // reported as a failure of its own (2026-12-11: a Pi with no card
    // posted "sd stopped unexpectedly" and "sd-parts ..." every boot).
    // And again for each death below: the loop starts units (a step's
    // successor), and one may find its slot empty and die meanwhile
    // (the blk profile with no card: `part-check` started `sd` and
    // `sd-parts` from inside this loop, and both were then reported as
    // failures, exit 240 and 170).
    for (units[0..nunits]) |*u| _ = takeNoMedium(u);
    for (units[0..nunits]) |*u| {
        if (!u.up or u.ctl == 0 or u.stopped) continue;
        const st = usys.domainStat(u.ctl);
        if (st.err != .ok) continue;
        if (st.data[0] != @intFromEnum(shared.DomainState.dead)) continue;
        if (takeNoMedium(u)) continue;
        if (!u.essential and followsNoMedium(u)) {
            // It served from a unit that has nothing in it: it ends
            // with it, said once, and is no failure of its own.
            u.up = false;
            u.last_exit = 0;
            u.cpu_at = 0;
            if (u.control_cap != 0) {
                _ = usys.capDrop(u.control_cap);
                u.control_cap = 0;
            }
            u.no_medium = true;
            logLine("init: what it serves from has no medium; left down with it: ", u.name);
            letGo(u);
            continue;
        }
        u.up = false;
        u.last_exit = st.data[1];
        u.cpu_at = 0;
        if (u.control_cap != 0) {
            _ = usys.capDrop(u.control_cap);
            u.control_cap = 0;
        }
        // A life that lasted its period earns the budget back: what is
        // counted is a crash loop, not a machine that has run for months.
        if (u.restart_period_ms != 0 and usys.nowMs() -| u.started_ms >= u.restart_period_ms) u.restarts = 0;
        if (u.essential) {
            warnLine("init: essential unit exited; shutting down: ", u.name);
            shutdown(st.data[1]);
        }
        if (u.oneshot) {
            if (st.data[1] != 0) {
                // A drill's step ends the boot when it fails. A
                // machine's step (one with a restart budget: the first
                // boot's setup) is run again, and out of budget is
                // left down with what waits on it not started.
                if (u.max_restarts == 0) {
                    var why: [64]u8 = undefined;
                    warnLine(std.fmt.bufPrint(&why, "init: drill step failed (exit {d}): ", .{st.data[1]}) catch "init: drill step failed: ", u.name);
                    shutdown(st.data[1]);
                }
                if (u.restarts >= u.max_restarts) {
                    warnLine("init: step failed and is out of tries; what waits on it is not started: ", u.name);
                    letGo(u);
                    startInstead(u);
                    continue;
                }
                u.restarts += 1;
                usys.sleepMs(100 * u.restarts);
                if (activate(u)) warnLine("init: step failed; running it again: ", u.name);
                continue;
            }
            logLine("init: step done: ", u.name);
            // Before what follows it is started: its slot is the room.
            letGo(u);
            u.done = true;
            for (units[0..nunits]) |*next| {
                if (!next.up and next.ctl == 0 and !next.done and std.mem.eql(u8, next.after, u.name) and next.profiles & profile_bit != 0) {
                    if (!applicable(next, 0)) continue;
                    if (!ensureUp(next)) warnLine("init: step failed to start: ", next.name);
                }
            }
            continue;
        }
        if (u.restarts >= u.max_restarts) {
            // An application that is closed exits 0 and has no restarts:
            // that is not trouble. One that failed says how, so the log
            // keeper (which writes trouble to the disk at once) and a
            // reader can tell the two apart.
            if (u.last_exit != 0) {
                var why: [96]u8 = undefined;
                warnLine(std.fmt.bufPrint(&why, "init: unit failed (exit {d}) and has no restarts left; leaving it down: ", .{u.last_exit}) catch "init: unit failed and has no restarts left; leaving it down: ", u.name);
            } else if (u.max_restarts == 0) {
                // Closed (an app's window) or done: down until it is
                // started again (the dock, the front channel). Until
                // 2026-12-12 this said the unit "exceeded its restart
                // budget", as a warning, for every app closed.
                logLine("init: unit exited (exit 0); down until it is started again: ", u.name);
            } else {
                var why: [96]u8 = undefined;
                warnLine(std.fmt.bufPrint(&why, "init: unit exited (exit 0) after its {d} restarts; leaving it down: ", .{u.restarts}) catch "init: unit exited after its restarts; leaving it down: ", u.name);
            }
            letGo(u);
            tellFailure(u, true);
            startInstead(u);
            continue;
        }
        u.restarts += 1;
        usys.sleepMs(100 * u.restarts); // linear backoff, 100 ms per prior death
        if (activate(u)) {
            warnLine("init: unit died; restarted it (one-for-one): ", u.name);
        }
        tellFailure(u, false);
    }
}

/// A unit left down out of restarts that names one to run `instead`:
/// that one is started, once, and the log says so. What it is is the
/// unit file's choice (the sign-in screen's names a page that says the
/// screen stopped), never a quiet stand-in chosen here.
fn startInstead(u: *Unit) void {
    if (u.instead.len == 0) return;
    const alt = unitByName(u.instead) orelse return warnLine("init: no such unit to start in its place: ", u.instead);
    if (alt.up or alt.done) return;
    warnLine("init: starting in its place, as its unit file says: ", alt.name);
    if (!ensureUp(alt)) warnLine("init: could not start in its place: ", alt.name);
}

/// The system is going down: every unit is destroyed, and then init
/// exits with `code`.
///
/// The filesystem is asked first to put on its medium what it has
/// acknowledged, and answers before anything is destroyed. It commits
/// in groups, between operations, so without this whatever it had
/// taken since its last commit went with its domain: on the Pi the
/// line that restarted the machine was never in the shell's history
/// (2026-12-04), and it would have been any file written just before
/// `power off`. Init holds the service's root view because it started
/// it; it asks as the holder of that, like any client's `sync`.
///
/// A write the service takes after it answers and before it is
/// destroyed is not covered: its writers are still running. That is
/// the same promise a crash gets (recent acknowledgements may be lost,
/// never structure), over a few microseconds.
fn shutdown(code: u64) noreturn {
    // First the homes of whoever is signed in, which only the users
    // service can reach: each is a volume in a file of the system
    // volume, so they are made whole before it is. Until 2026-12-10 a
    // restart that was not a sign-out (the console's, another
    // administrator's) took what an open home had not yet committed.
    if (!session_mode) {
        for (units[0..nunits]) |*u| {
            if (u.image != .users or u.chan_b == 0 or !liveUp(u)) continue;
            switch (usys.callTyped(shared.SessReq, shared.SessResp, u.chan_b, .settle, 0)) {
                .ok => |rep| if (rep != .ok) warnLine("init: the users service would not commit open homes before going down: ", u.name),
                .err => warnLine("init: the users service did not answer before going down: ", u.name),
            }
        }
    }
    // Then the log keeper writes what it has read of the log (this
    // request's lines among it), so the commit below keeps it: a clean
    // restart loses none of the boot's log. It answers `none` when it
    // keeps nothing this boot; that is its own to have said.
    if (!session_mode) if (unitByName("logkeep")) |lk| {
        if (lk.chan_b != 0 and liveUp(lk)) {
            switch (usys.callTyped(shared.LogKeepReq, shared.LogKeepResp, lk.chan_b, .flush, 0)) {
                .ok => {},
                .err => warnLine("init: the log keeper did not answer before going down: ", lk.name),
            }
        }
    };
    if (unitByName("fs")) |fs| {
        if (fs.chan_b != 0 and liveUp(fs)) {
            if (fsc.fsSync(fs.chan_b)) {
                _ = usys.log(glog, "init: the filesystem has committed; going down");
            } else {
                _ = usys.warn(glog, "init: the filesystem did not commit before going down; what it had not written is lost");
            }
        }
    }
    for (units[0..nunits]) |*u| {
        if (u.up and u.ctl != 0) _ = usys.domainDestroy(u.ctl);
    }
    _ = usys.log(glog, "init: all units revoked; exiting");
    usys.exit(code);
}

// ------------------------------------------------------------------ main

export fn umain(log_h: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    glog = log_h;
    boot_va = blob_va;
    boot_len = blob_len;
    stage = loader.Stage.init(loader.Stage.default_pages) orelse usys.exit(118);
    heap_reg = usys.reservedRegion(&heap, &heap_bits);
    heap_reg.step = 32 << 10;
    fba = mosslib.commit.Bump.init(&heap_reg, heap.len);
    interp = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&host_ctx), .call = noHost });

    // Root hands over the devices on our boot channel; a session manager
    // hands over the session's world.
    const setup = boot.take(chan_h);
    devices = setup.devices;
    entropy_cap = setup.cap(.entropy);
    root_part = setup.root_part;
    unattended = setup.unattended;
    once_boot = setup.once;
    quiet = setup.quiet;
    debug_units = setup.debug_units;
    n_debug_units = setup.n_debug_units;
    try_units = setup.try_units;
    n_try_units = setup.n_try_units;
    display_choice = setup.display_choice;
    _ = usys.capDrop(chan_h);

    const notif = usys.notifyCreate();
    if (notif.err != .ok) usys.exit(110);
    if (usys.watchDeaths(notif.data[0]) != .ok) usys.exit(111);

    // arg 1: the flapping-service drill instead of the normal topology.
    if (arg == 1) flapDrill(notif.data[0]);

    if (arg & 0xff == 3) {
        session_mode = true;
        session_gui = (arg >> 8) & 1 != 0; // a GUI session (display forwarded)
        session_admin = (arg >> 9) & 1 != 0;
        session_drill = @intCast((arg >> 10) & 7);
        session_home = setup.cap(.view);
        if (session_home == 0) usys.exit(120);
        session_home_buf = @ptrFromInt(fsc.attachBuf(session_home).va);
        inline for (std.enums.values(shared.CapTag)) |t| session_caps[@intFromEnum(t)] = setup.cap(t);
        seedHomeSkel(); // a fresh home gets its config skeleton (the font layer)
        loadSessionUnits();
        logLine("init: session for ", setup.arg());
    } else {
        boot_node = arg >> 16;
        loadUnits();
    }
    const front = usys.chanCreate();
    if (front.err != .ok) usys.exit(112);
    front_a = front.data[0];
    front_b = front.data[1];

    if (arg & 0xff == 2) system(notif.data[0], (arg >> 8) & 0xff);
    if (arg & 0xff == 3) system(notif.data[0], @intFromEnum(shared.BootProfile.session));
    demo(notif.data[0]);
}

/// The system boot: eager units start (pulling in everything they
/// need); init then serves its front channel forever, or until an
/// essential unit exits.
fn system(notif: u64, profile: u64) noreturn {
    _ = usys.log(glog, "init: system boot; starting the profile's eager units");
    // A bit per profile: 128 of them (there were 64 until the 65th
    // profile, 2026-12-03, whose bit was the first one's).
    const bit = @as(u128, 1) << @intCast(profile & 127);
    profile_bit = bit;
    for ([_]bool{ true, false }) |early| for (units[0..nunits]) |*u| {
        if (u.profiles & bit == 0 or u.after.len != 0 or u.early != early) continue;
        if (!applicable(u, 0)) {
            logLine("init: not for this machine (it has no such device): ", u.name);
            continue;
        }
        // A trial this boot does not name is not a failure to start.
        if (u.trial.len != 0 and !tryNamed(u.trial)) {
            u.trial_said = true;
            logLine("init: a trial, not started: this boot's arguments do not name it (try=NAME): ", u.name);
            continue;
        }
        if (!ensureUp(u)) warnLine("init: eager unit failed to start: ", u.name);
    };
    if (once_boot) for (units[0..nunits]) |*u| {
        if (!u.once) continue;
        if (!applicable(u, 0) or !ensureUp(u)) warnLine("init: this boot's arguments were for one boot, and the unit that puts the standing ones back did not start; they stay until it does: ", u.name);
    };
    // The gives that wait for the system: now, to every unit up.
    system_up = true;
    for (units[0..nunits]) |*u| if (liveUp(u) and u.late_b != 0) makeLate(u);
    _ = usys.log(glog, "init: system up");
    while (true) {
        const r = usys.recvMsg(front_a);
        switch (r.err) {
            .interrupted => {
                _ = usys.notifyWait(notif);
                superviseDeaths();
            },
            .ok => handleRequest(front_a, r),
            // A unit's own end of this channel died with it (`unitBadge`).
            .client_dead => {},
            else => usys.exit(117),
        }
    }
}

/// The Phase 5 demo: a worker drives lazily-started services through the
/// front channel; when it finishes, init revokes them and exits clean.
fn demo(notif: u64) noreturn {
    _ = usys.log(glog, "init: up; units loaded, nothing started (lazy)");
    if (!stage.load(boot_va, boot_len, .services)) usys.exit(119);
    const worker = usys.spawn(spawner, stage.handle, 3, front_b, shared.SpawnFlags.grant_log, usys.kbLimits(1 << 10, 4 << 10));
    if (worker.err != .ok) usys.exit(113);
    while (true) {
        const r = usys.recvMsg(front_a);
        switch (r.err) {
            .interrupted => {
                _ = usys.notifyWait(notif);
                superviseDeaths();
                const st = usys.domainStat(worker.data[0]);
                if (st.err == .ok and st.data[0] == @intFromEnum(shared.DomainState.dead)) break;
            },
            .ok => handleRequest(front_a, r),
            .client_dead => {},
            else => usys.exit(114),
        }
    }
    for (units[0..nunits]) |*u| {
        if (u.up and u.ctl != 0) _ = usys.domainDestroy(u.ctl);
    }
    _ = usys.log(glog, "init: worker finished; services revoked; exiting");
    usys.exit(0);
}

fn handleRequest(chan: u64, r: usys.IpcResult) void {
    const req = shared.decodeMsg(shared.InitRequest, r.data) orelse {
        failReply(chan, .bad_arg);
        return;
    };
    // An `again` end asks for its unit's own gives again, and only that.
    if (r.badge & again_badge != 0 and req != .reintroduce) {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        return failReply(chan, .denied);
    }
    switch (req) {
        .apps => |q| {
            if (r.cap == 0) return failReply(chan, .bad_arg);
            const mapped = usys.shmMap(r.cap);
            _ = usys.capDrop(r.cap);
            if (mapped.err != .ok) return failReply(chan, .bad_arg);
            defer _ = usys.shmUnmap(mapped.data[0]);
            if (q.start > nunits) return failReply(chan, .bad_arg);
            const bytes: [*]u8 = @ptrFromInt(mapped.data[0]);
            const capacity = (mapped.data[1] * 4096) / shared.apps.Record.size;
            var total: usize = 0;
            for (units[0..nunits]) |u| if (u.app != null) {
                total += 1;
            };
            var count: usize = 0;
            var index: usize = @intCast(q.start);
            while (index < nunits) : (index += 1) {
                const u = &units[index];
                var record = u.app orelse continue;
                if (count == capacity) break;
                if (liveUp(u)) record.flags |= shared.apps.running;
                record.encode(bytes[count * shared.apps.Record.size ..][0..shared.apps.Record.size]);
                count += 1;
            }
            _ = usys.replyTyped(shared.InitReply, chan, .{ .apps = .{ .n = count, .total = total, .next = if (index == nunits) 0 else index } }, 0);
        },
        .connect_named => |c| {
            var nbuf: [24]u8 = undefined;
            const name = shared.wordsToStr(&nbuf, .{ c.a, c.b, 0 });
            const u = unitByName(name) orelse return failReply(chan, .bad_arg);
            // A service told who its clients are hands out no channel
            // by name: whoever asked could not be named to it. Its
            // clients are the units whose files give it.
            if (u.named) {
                logLine("init: refused the channel by name; its clients are introduced: ", u.name);
                return failReply(chan, .denied);
            }
            // Asked for by name: tried again even if its slot was
            // empty (a card put in since), and so is what it serves from.
            clearNoMedium(u, 0);
            if (!ensureUp(u)) return failReply(chan, .no_space);
            u.stopped = false; // connect doubles as (re)start
            _ = usys.replyTyped(shared.InitReply, chan, .connected, u.chan_b);
        },
        .power => |p| {
            const action: shared.PowerAction = if (p.action == @intFromEnum(shared.PowerAction.restart)) .restart else if (p.action == @intFromEnum(shared.PowerAction.off)) .off else return failReply(chan, .bad_arg);
            // The machine's power is an administrator's. A session's
            // init says no for anyone else, and the session goes on;
            // the session manager, whose word it is, would not pass
            // the request up either. (Any program holding a session's
            // init could restart the machine until 2026-12-08.)
            if (session_mode and !session_admin) {
                logLine("init: power request refused: ", "not an administrator's session");
                return failReply(chan, .denied);
            }
            _ = usys.replyTyped(shared.InitReply, chan, .powering, 0);
            logLine("init: power request: ", if (action == .restart) "restart" else "off");
            shutdown(shared.powerExit(action));
        },
        .unit_grants => |q| {
            if (r.cap == 0) return failReply(chan, .bad_arg);
            const m = usys.shmMap(r.cap);
            _ = usys.capDrop(r.cap);
            if (m.err != .ok) return failReply(chan, .bad_arg);
            defer _ = usys.shmUnmap(m.data[0]);
            if (q.index >= nunits) return failReply(chan, .bad_arg);
            const u = &units[@intCast(q.index)];
            var w: std.Io.Writer = .fixed(@as([*]u8, @ptrFromInt(m.data[0]))[0 .. m.data[1] * 4096]);
            describeGrants(&w, u) catch return failReply(chan, .no_space);
            _ = usys.replyTyped(shared.InitReply, chan, .{ .listed = .{ .n = w.buffered().len } }, 0);
        },
        .disk_info => |q| {
            // The machine's disks are the machine's init's to describe.
            if (session_mode) return failReply(chan, .denied);
            var nth: u64 = 0;
            for (units[0..nunits]) |*p| {
                if (!p.partitions or !applicable(p, 0)) continue;
                if (nth != q.disk) {
                    nth += 1;
                    continue;
                }
                if (!ensureUp(p)) return failReply(chan, .no_space);
                const ask: shared.PartReq = if (q.slot == shared.disk_whole) .disk else .{ .info = .{ .index = q.slot } };
                const info = switch (usys.callTyped(shared.PartReq, shared.PartResp, p.chan_b, ask, 0)) {
                    .ok => |rep| switch (rep) {
                        .info => |i| i,
                        else => return failReply(chan, .bad_arg),
                    },
                    .err => return failReply(chan, .peer_dead),
                };
                if (q.slot != shared.disk_whole) {
                    _ = usys.replyTyped(shared.InitReply, chan, .{ .part = .{ .kind = info.kind, .first = info.first, .sectors = info.sectors } }, 0);
                    return;
                }
                // The disk is named for the unit that drives it: the
                // one this partition service was given as its disk.
                var driver: []const u8 = p.name;
                for (p.gives[0..p.ngives]) |g| {
                    if (g.tag == .disk and g.kind == .unit) driver = g.name;
                }
                const w = shared.strToWords(driver);
                _ = usys.replyTyped(shared.InitReply, chan, .{ .disk = .{ .a = w[0], .b = w[1], .sectors = info.sectors } }, 0);
                return;
            }
            return failReply(chan, .bad_arg);
        },
        .stop_named => |c| {
            var nbuf: [24]u8 = undefined;
            const name = shared.wordsToStr(&nbuf, .{ c.a, c.b, 0 });
            const u = unitByName(name) orelse return failReply(chan, .bad_arg);
            if (u.up and u.ctl != 0) _ = usys.domainDestroy(u.ctl);
            u.up = false;
            letGo(u);
            if (u.control_cap != 0) {
                _ = usys.capDrop(u.control_cap);
                u.control_cap = 0;
            }
            u.stopped = true;
            logLine("init: stopped by request: ", u.name);
            _ = usys.replyTyped(shared.InitReply, chan, .stopped, 0);
        },
        .list => {
            // Fill the caller's buffer with a UnitRec per unit init knows;
            // `svc` renders the table (and filters it with `where`). A
            // unit up but whose domain has died is reported down.
            if (r.cap == 0) return failReply(chan, .bad_arg);
            const m = usys.shmMap(r.cap);
            _ = usys.capDrop(r.cap);
            if (m.err != .ok) return failReply(chan, .bad_arg);
            const buf: [*]u8 = @ptrFromInt(m.data[0]);
            const cap_recs = (m.data[1] * 4096) / shared.UnitRec.size;
            var n: usize = 0;
            for (units[0..nunits]) |*u| {
                if (n == cap_recs) break;
                var rec: shared.UnitRec = .{
                    .name = @splat(0),
                    .up = @intFromBool(liveUp(u)),
                    .restarts = @intCast(u.restarts),
                    .max_restarts = @intCast(u.max_restarts),
                    .exit_code = u.last_exit,
                    .stopped = @intFromBool(u.stopped),
                    .app = @intFromBool(u.app != null),
                };
                // What it costs right now, from the ctl cap init holds.
                if (rec.up != 0 and u.ctl != 0) {
                    const usage = usys.domainUsage(u.ctl);
                    if (usage.err == .ok) {
                        rec.threads = @intCast((usage.data[0] >> 8) & 0xff);
                        rec.kobj_kb = usage.data[2];
                        rec.user_kb = usage.data[3];
                        // The rate since the previous list: cycles spent over
                        // cycles elapsed, as permille of one core (a busy
                        // multi-threaded unit can exceed 1000).
                        const now = usys.cycles();
                        const total = usage.data[1];
                        if (u.cpu_at != 0 and now > u.cpu_at and total >= u.cpu_total) {
                            rec.cpu = (total - u.cpu_total) * 1000 / (now - u.cpu_at);
                        }
                        u.cpu_total = total;
                        u.cpu_at = now;
                    }
                }
                const k = @min(u.name.len, 16);
                @memcpy(rec.name[0..k], u.name[0..k]);
                rec.encode(buf[n * shared.UnitRec.size ..][0..shared.UnitRec.size]);
                n += 1;
            }
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.replyTyped(shared.InitReply, chan, .{ .listed = .{ .n = n } }, 0);
        },
        .stats => {
            // The machine's facts for a task manager: read with this
            // init's spawner into the caller's buffer. A session init
            // answers for the whole machine — memory, cores and load are
            // not a session's secret — but nothing here names a domain.
            if (r.cap == 0) return failReply(chan, .bad_arg);
            const m = usys.shmMap(r.cap);
            _ = usys.capDrop(r.cap);
            if (m.err != .ok) return failReply(chan, .bad_arg);
            const words: [*]u64 = @ptrFromInt(m.data[0]);
            const st = usys.sysStats(spawner, words[0 .. m.data[1] * 4096 / 8]);
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.replyTyped(shared.InitReply, chan, .{ .stats = .{ .n = if (st.err == .ok) st.data[0] else 0 } }, 0);
        },
        .reintroduce => |q| {
            // Who asks is the badge of the end this init handed it,
            // never a word it sent: the plain end (badge 0) is no unit.
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            const which = r.badge & ~again_badge;
            if (which == 0 or which > nunits) return failReply(chan, .denied);
            const u = &units[@intCast(which - 1)];
            for (u.gives[0..u.ngives]) |g| {
                if (g.kind != .unit or @intFromEnum(g.tag) != q.tag or g.index != q.index or !giveApplies(g)) continue;
                const dep = unitByName(g.name) orelse break;
                if (!dep.named) {
                    // A plain service's channel, as the give made it at
                    // the start: the same authority again, from the
                    // instance that is up now (started for this if the
                    // last one died). Not a control end, not a network
                    // view: those are made otherwise.
                    if (g.control or g.tag == .net or g.tag == .net_control) break;
                    // A service that is down by request (`stop`), or
                    // one whose comebacks are its unit file's restart
                    // budget, is not started because a client asked:
                    // it comes back by that policy alone (the seat's
                    // keyboard service, which the compositor asks for
                    // while it is gone), and until then the answer is
                    // no. One with no budget (the Editor's checker) is
                    // started for its client, as before.
                    if (!liveUp(dep) and (dep.stopped or dep.max_restarts != 0)) return failReply(chan, .bad_state);
                    if (!applicable(dep, 0) or !ensureUp(dep) or dep.chan_b == 0) return failReply(chan, .no_space);
                    _ = usys.replyTyped(shared.InitReply, chan, .connected, dep.chan_b);
                    logLine("init: gave its service again: ", u.name);
                    return;
                }
                if (!ensureUp(dep)) return failReply(chan, .no_space);
                const cap = introduce(u.name, g, dep) orelse return failReply(chan, .denied);
                _ = usys.replyTyped(shared.InitReply, chan, .connected, cap);
                _ = usys.capDrop(cap);
                logLine("init: introduced again to its service: ", u.name);
                return;
            }
            logLine("init: refused to introduce again (its unit file gives no such service): ", u.name);
            return failReply(chan, .denied);
        },
        .install => {
            if (r.cap == 0) return failReply(chan, .bad_arg);
            const n = installImages(r.cap, @ptrFromInt(fsc.attachBuf(r.cap).va));
            _ = usys.replyTyped(shared.InitReply, chan, .{ .installed = .{ .n = n } }, 0);
        },
    }
}

fn failReply(chan: u64, e: shared.Errno) void {
    _ = usys.replyTyped(shared.InitReply, chan, .{ .failed = .{ .err = @intFromEnum(e) } }, 0);
}

/// A unit's grants and gives as an mshl record (InitRequest.unit_grants):
/// what its unit file asked for, and whether this init had it to give.
fn describeGrants(w: *std.Io.Writer, u: *const Unit) std.Io.Writer.Error!void {
    const app_name: []const u8 = if (u.app) |*a| std.mem.sliceTo(&a.name, 0) else "";
    try w.print("{{ unit: \"{s}\", app: \"{s}\", grants: [", .{ u.name, app_name });
    const F = shared.SpawnFlags;
    inline for (.{ .{ F.grant_log, "log" }, .{ F.grant_spawner, "spawner" }, .{ F.grant_bootfs, "bootfs" }, .{ F.grant_introspect, "introspect" }, .{ F.grant_clock, "clock" }, .{ F.grant_hypervisor, "hypervisor" } }) |g| {
        if (u.flags & g[0] != 0) try w.print("\"{s}\" ", .{g[1]});
    }
    try w.writeAll("], gives: [\n");
    for (u.gives[0..u.ngives]) |g| {
        const by: []const u8 = switch (g.kind) {
            .session_cap => "session",
            .unit => "unit",
            .view => "fs",
            .self_init => "init",
            .netview => "net",
            else => @tagName(g.kind),
        };
        // Which: for what the session hands on, the capability's own
        // name there; for a view, its folder; else the unit or device.
        const of: []const u8 = if (g.kind == .session_cap) (if (g.name.len > 0) g.name else @tagName(g.tag)) else g.name;
        const held = switch (g.kind) {
            .session_cap => blk: {
                const from: shared.CapTag = if (g.name.len > 0) (std.meta.stringToEnum(shared.CapTag, g.name) orelse break :blk false) else g.tag;
                break :blk session_caps[@intFromEnum(from)] != 0;
            },
            else => true,
        };
        // A view's `ro` is its own; a channel is neither.
        const ro = (g.kind == .view or g.kind == .session_cap) and g.ro;
        try w.print("  {{ tag: \"{s}\", by: \"{s}\", of: \"{s}\", ro: {}, held: {} }}\n", .{ @tagName(g.tag), by, of, ro, held });
    }
    try w.writeAll("] }\n");
}

/// Services are units, reached by name.

// ---------------------------------------------------------- image store

/// Every program in the boot archive lands under img/ in the given view
/// as a content-addressed file (skipped when present — the name IS the
/// content), with its manifest beside it: `img/<name>.msh` names the
/// digest and what the program is handed (grant, give — from the
/// archive's unit file of the same name, when there is one). The
/// archive's library (`lib/<name>.msh`, modules a script reaches with
/// `use name`) is installed the same way: the source under its digest,
/// a manifest `{ source: "<digest>" }` beside it. Init is the installer
/// because it holds the archive and the catalog; fssvc knows nothing
/// about programs and msh only reads.
fn installImages(view: u64, buf: [*]u8) u64 {
    const blob = archive();
    if (!fsc.fsMkdir(view, buf, "img")) {
        _ = usys.log(glog, "init: no img/ tier on this volume; store not installed");
        return 0;
    }
    // Every digest this build names — the images, then the library's
    // modules, in the order the loops below visit them — so the store can
    // be pruned of earlier builds' before anything is written: a desktop
    // disk reused across builds kept every build's images (content-
    // addressed, never removed) until it was full, and then nothing of
    // the new build could be installed at all (2026-09-28).
    var nlive: usize = 0;
    inline for (std.enums.values(shared.ImageId)) |id| {
        if (shared.marcFind(blob, shared.imagePath(id))) |image| {
            if (nlive < live_digests.len) {
                live_digests[nlive] = loader.digestHex(image);
                nlive += 1;
            }
        }
    }
    var lit = shared.marcIter(blob);
    while (lit.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, shared.lib_dir) or !std.mem.endsWith(u8, e.path, shared.unit_ext)) continue;
        if (nlive < live_digests.len) {
            live_digests[nlive] = loader.digestHex(e.data);
            nlive += 1;
        }
    }
    const pruned = pruneStore(view, buf, live_digests[0..nlive]);
    var installed: u64 = 0;
    var k: usize = 0;
    inline for (std.enums.values(shared.ImageId)) |id| {
        if (shared.marcFind(blob, shared.imagePath(id))) |image| {
            const digest = if (k < nlive) live_digests[k] else loader.digestHex(image);
            k += 1;
            var path: [4 + shared.img_digest_hex_len]u8 = undefined;
            @memcpy(path[0..4], "img/");
            @memcpy(path[4..], &digest);
            if (fsc.fsStat(view, buf, &path) == null) {
                if (writeFile(view, buf, &path, image)) installed += 1 else store_failed += 1;
            }
            writeManifest(view, buf, @tagName(id), &digest);
        }
    }
    // Units that say `run: true` are programs the shell may run under
    // their unit's name (image, arg, grants, gives): a manifest each,
    // pointing at the image's digest.
    var it = shared.marcIter(blob);
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, shared.unit_dir) or !std.mem.endsWith(u8, e.path, shared.unit_ext)) continue;
        const uname = e.path[shared.unit_dir.len .. e.path.len - shared.unit_ext.len];
        var scratch: [12 << 10]u8 = undefined;
        var sfba = std.heap.FixedBufferAllocator.init(&scratch);
        var mi = mshl.Interp.init(sfba.allocator(), sfba.allocator(), .{ .ctx = @ptrCast(&host_ctx), .call = noHost });
        const v = mi.parseData(e.data) catch continue;
        if (v != .record) continue;
        const runnable = if (unitKey(v.record, .run)) |r| r.asBool() else false;
        if (!runnable) continue;
        const image_name = str(unitKey(v.record, .image)) orelse continue;
        const id = std.meta.stringToEnum(shared.ImageId, image_name) orelse continue;
        if (std.mem.eql(u8, image_name, uname)) continue; // written above, under the image's own name
        const image = shared.marcFind(blob, shared.imagePath(id)) orelse continue;
        const digest = loader.digestHex(image);
        writeManifest(view, buf, uname, &digest);
    }
    // The library: each module's text under its digest, and a manifest
    // naming it as a source.
    it = shared.marcIter(blob);
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.path, shared.lib_dir) or !std.mem.endsWith(u8, e.path, shared.unit_ext)) continue;
        const mname = e.path[shared.lib_dir.len .. e.path.len - shared.unit_ext.len];
        const digest = if (k < nlive) live_digests[k] else loader.digestHex(e.data);
        k += 1;
        var path: [4 + shared.img_digest_hex_len]u8 = undefined;
        @memcpy(path[0..4], "img/");
        @memcpy(path[4..], &digest);
        if (fsc.fsStat(view, buf, &path) == null) {
            if (writeFile(view, buf, &path, e.data)) installed += 1 else store_failed += 1;
        }
        var scratch: [4 << 10]u8 = undefined;
        var sfba = std.heap.FixedBufferAllocator.init(&scratch);
        const a = sfba.allocator();
        const rec: Value = .{ .record = .{ .keys = &.{"source"}, .vals = &.{.{ .str = &digest }} } };
        var out: std.ArrayList(u8) = .empty;
        mshl.writeData(rec, a, &out) catch continue;
        out.append(a, '\n') catch continue;
        var mpath: [64]u8 = undefined;
        const mp = cat3(&mpath, "img/", mname, shared.img_manifest_ext);
        replaceManifest(view, buf, mp, out.items);
    }
    _ = fsc.fsSync(view);
    // One line per boot: what changed, what failed, and the room left. A
    // desktop disk reused across builds keeps every build's images (the
    // store is content-addressed and never pruned) and filled up on
    // 2026-09-28; the writes that failed then went unlogged.
    var line: [160]u8 = undefined;
    const st = fsc.fsStatfs(view);
    _ = usys.log(glog, std.fmt.bufPrint(&line, "init: store: {d} images installed, {d} stale removed, {d} manifests rewritten, {d} writes failed; {f} of {f} free", .{
        installed,
        pruned,
        store_rewritten,
        store_failed,
        shared.sizes.fmt(if (st) |x| x.free_blocks * 4096 else 0),
        shared.sizes.fmt(if (st) |x| x.total_blocks * 4096 else 0),
    }) catch "init: store installed");
    return installed;
}

var store_failed: u64 = 0;
var store_rewritten: u64 = 0;
var live_digests: [256][shared.img_digest_hex_len]u8 = undefined;
var store_names: [shared.fs_list_max]u8 = undefined;

/// Remove from `img/` what this build does not name: the digests of
/// earlier builds' images and modules, and the leftover of a manifest
/// replacement that never finished. Manifests and anything else stay.
fn pruneStore(view: u64, buf: [*]u8, live: []const [shared.img_digest_hex_len]u8) u64 {
    const n = fsc.fsList(view, buf, "img") orelse {
        _ = usys.warn(glog, "init: store: img/ could not be listed");
        return 0;
    };
    const k: usize = @intCast(@min(n, store_names.len));
    @memcpy(store_names[0..k], buf[0..k]);
    var removed: u64 = 0;
    var it = std.mem.splitScalar(u8, store_names[0..k], '\n');
    while (it.next()) |name| {
        const stale = if (name.len == shared.img_digest_hex_len and isHexName(name)) blk: {
            for (live) |d| if (std.mem.eql(u8, &d, name)) break :blk false;
            break :blk true;
        } else std.mem.endsWith(u8, name, ".new");
        if (!stale) continue;
        var path: [96]u8 = undefined;
        const p = cat3(&path, "img/", name, "");
        switch (fsc.fsDelete(view, buf, p)) {
            .ok => removed += 1,
            .err => |e| {
                var lb: [128]u8 = undefined;
                _ = usys.warn(glog, std.fmt.bufPrint(&lb, "init: store: could not remove {s}: {s}", .{ name, @tagName(e) }) catch "init: store: remove failed");
            },
        }
    }
    return removed;
}

fn isHexName(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// A small file's text (a manifest) into `out`; null when absent.
fn readSmall(view: u64, buf: [*]u8, path: []const u8, out: []u8) ?[]const u8 {
    const fd = switch (fsc.fsOpen(view, buf, path, 0)) {
        .fd => |fd| fd,
        .err => return null,
    };
    defer fsc.fsClose(view, fd);
    const n = fsc.fsRead(view, fd, out.len) orelse return null;
    const k: usize = @intCast(@min(n, out.len));
    @memcpy(out[0..k], buf[0..k]);
    return out[0..k];
}

/// Put `data` at `path` without a moment in which the file is empty or
/// half-written: an unchanged file is left alone (the usual boot: the
/// same build again), a changed one is written beside it and renamed
/// over it, which the filesystem does in one step. `writeFile` in place
/// truncates first, and the browser on an old desktop disk found the
/// page image's manifest at 0 bytes: the disk was full, the truncate
/// had gone through and the write had not (2026-09-28).
fn replaceManifest(view: u64, buf: [*]u8, path: []const u8, data: []const u8) void {
    var have: [4096]u8 = undefined;
    if (readSmall(view, buf, path, &have)) |old| if (std.mem.eql(u8, old, data)) return;
    var tmp: [96]u8 = undefined;
    const tp = cat3(&tmp, path, ".new", "");
    if (!writeFile(view, buf, tp, data) or !fsc.fsRename(view, buf, tp, path)) {
        _ = fsc.fsDelete(view, buf, tp);
        store_failed += 1;
        return;
    }
    store_rewritten += 1;
}

/// The manifest is a record like a unit file's, with the image named by
/// its digest: `{ image: "<digest>", grant: [..], give: [..], arg: N,
/// budget: {..} }`.
/// A program without a unit file gets the digest alone — it is handed
/// a log cap and its console, nothing else.
fn writeManifest(view: u64, buf: [*]u8, name: []const u8, digest: *const [shared.img_digest_hex_len]u8) void {
    var scratch: [12 << 10]u8 = undefined;
    var sfba = std.heap.FixedBufferAllocator.init(&scratch);
    const a = sfba.allocator();
    var keys: [5][]const u8 = undefined;
    var vals: [5]Value = undefined;
    keys[0] = "image";
    vals[0] = .{ .str = digest };
    var n: usize = 1;
    var unit_path: [64]u8 = undefined;
    const up = cat3(&unit_path, shared.unit_dir, name, shared.unit_ext);
    if (shared.marcFind(archive(), up)) |text| {
        var mi = mshl.Interp.init(a, a, .{ .ctx = @ptrCast(&host_ctx), .call = noHost });
        if (mi.parseData(text)) |v| {
            if (v == .record) {
                if (unitKey(v.record, .grant)) |g| {
                    keys[n] = "grant";
                    vals[n] = g;
                    n += 1;
                }
                if (unitKey(v.record, .give)) |g| {
                    keys[n] = "give";
                    vals[n] = g;
                    n += 1;
                }
                if (unitKey(v.record, .arg)) |g| {
                    keys[n] = "arg";
                    vals[n] = g;
                    n += 1;
                }
                // The memory the program needs, which the shell's `run`
                // lends out of its own budget (bench's script group).
                if (unitKey(v.record, .budget)) |g| {
                    keys[n] = "budget";
                    vals[n] = g;
                    n += 1;
                }
            }
        } else |_| {}
    }
    const rec: Value = .{ .record = .{ .keys = keys[0..n], .vals = vals[0..n] } };
    var out: std.ArrayList(u8) = .empty;
    mshl.writeData(rec, a, &out) catch return;
    out.append(a, '\n') catch return;
    var mpath: [64]u8 = undefined;
    const mp = cat3(&mpath, "img/", name, shared.img_manifest_ext);
    replaceManifest(view, buf, mp, out.items);
}

fn cat3(out: []u8, a: []const u8, b: []const u8, c: []const u8) []const u8 {
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len .. a.len + b.len], b);
    @memcpy(out[a.len + b.len .. a.len + b.len + c.len], c);
    return out[0 .. a.len + b.len + c.len];
}

fn writeFile(view: u64, buf: [*]u8, path: []const u8, data: []const u8) bool {
    const fd = switch (fsc.fsOpen(view, buf, path, 1)) {
        .fd => |fd| fd,
        .err => return false,
    };
    defer fsc.fsClose(view, fd);
    if (!fsc.fsTruncate(view, fd, 0)) return false;
    var off: usize = 0;
    while (off < data.len) {
        const n = @min(shared.fs_max_io, data.len - off);
        if (!fsc.fsWriteAt(view, buf, fd, off, data[off .. off + n])) return false;
        off += n;
    }
    return true;
}

// ------------------------------------------------------------ flap drill

/// The supervision-restart drill: a service that dies on arrival, every
/// time. The budget bounds the restarts, backoff spaces them out, and when
/// the budget is spent init escalates to ITS supervisor by exiting — root
/// then applies its own policy, and the failure travels up the tree
/// instead of spinning at the bottom.
const flap_budget = 3;
const escalate_code = 77;

fn flapDrill(notif: u64) noreturn {
    _ = usys.log(glog, "init: flap drill — supervising a service that always crashes");
    var restarts: u64 = 0;
    var ctl = spawnFlapper();
    while (true) {
        _ = usys.notifyWait(notif);
        const st = usys.domainStat(ctl);
        if (st.err != .ok) usys.exit(115);
        if (st.data[0] != @intFromEnum(shared.DomainState.dead)) continue;

        if (restarts == flap_budget) {
            _ = usys.warn(glog, "init: flapper exhausted its restart budget; escalating to my supervisor");
            usys.exit(escalate_code);
        }
        restarts += 1;
        usys.sleepMs(100 * restarts); // backoff grows with each death
        _ = usys.capDrop(ctl);
        ctl = spawnFlapper();
        _ = usys.warn(glog, "init: flapper died; restarted (budget shrinking)");
    }
}

fn spawnFlapper() u64 {
    if (!stage.load(boot_va, boot_len, .services)) usys.exit(119);
    const r = usys.spawn(spawner, stage.handle, 4, 0, shared.SpawnFlags.grant_log, usys.kbLimits(1 << 10, 4 << 10));
    if (r.err != .ok) usys.exit(116);
    return r.data[0];
}

// -------------------------------------------------------------- logging

fn logLine(prefix: []const u8, name: []const u8) void {
    if (usys.log_level == .warn) return;
    // A prefix longer than the line is cut, not copied past it (one
    // was, 2026-12-10, and the session's init died of it).
    var line: [160]u8 = undefined;
    const pl = @min(prefix.len, line.len);
    const n = @min(pl + name.len, line.len);
    @memcpy(line[0..pl], prefix[0..pl]);
    @memcpy(line[pl..n], name[0 .. n - pl]);
    _ = usys.log(glog, line[0..n]);
}

/// The same line, said whatever the level: something failed or was refused.
fn warnLine(prefix: []const u8, name: []const u8) void {
    var line: [160]u8 = undefined;
    const pl = @min(prefix.len, line.len);
    const n = @min(pl + name.len, line.len);
    @memcpy(line[0..pl], prefix[0..pl]);
    @memcpy(line[pl..n], name[0 .. n - pl]);
    _ = usys.warn(glog, line[0..n]);
}
