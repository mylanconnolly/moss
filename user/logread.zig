//! The machine's log, read for a script: the Logs app's table, its list
//! of boots, and the text it copies and saves.
//!
//! Two places to read from:
//!   - this boot's log, live: the kernel's ring, pulled with `log_read`
//!     (the introspect grant) into a ring of our own keyed by the same
//!     offsets;
//!   - an earlier boot's, as the log keeper (user/logkeep.zig) kept it
//!     on the system volume: the `logs` view, read-only, which the users
//!     service hands an administrator's session alone.
//!
//! Neither is a file the script can name: `log-rows`, `log-boots` and
//! `log-text` read them and answer rows, a list and text. A kept boot
//! can be 2 MiB; it is scanned once per change of what is asked for and
//! only the newest matching lines (400 rows, or the text's limit) are
//! held, never the whole of it.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const fsc = @import("fsclient.zig");
const mosslib = @import("mosslib");
const keep = mosslib.logkeep;
const mshl = mosslib.mshl;
const Value = mshl.Value;

/// The kept log, when this program was handed it (`logs`); 0 = not.
var kept_chan: u64 = 0;
var kept_buf: [*]u8 = undefined;

/// The keeper's control endpoint (`logctl`), when handed: forget a boot,
/// set the limits. 0 = not.
var ctl: u64 = 0;

pub fn setupCtl(cap: u64) void {
    ctl = cap;
}

pub fn setupKept(cap: u64) void {
    if (cap == 0) return;
    kept_chan = cap;
    kept_buf = @ptrFromInt(fsc.attachBuf(cap).va);
}

const max_rows = 300;
const cell_max = 200;
/// The most of one line held: the kernel's lines are at most 1 KB.
const line_max = 1024;
/// What a copy or a save takes at most: the Save dialog's limit.
pub const text_max = 256 << 10;

// ------------------------------------------------------------ live ring
const live_size = 64 << 10;
var live_text: [live_size]u8 = undefined;
var live_head: u64 = 0; // the offset after the last byte held
var live_first: u64 = 0; // the offset of the first whole line held
var live_gap = false; // the kernel dropped lines we never saw
var live_pulled = false;
var pull_buf: [2048]u8 = undefined;

fn livePull(introspect: u64) void {
    var guard: usize = 0;
    while (guard < 64) : (guard += 1) {
        const r = usys.logRead(introspect, live_head, &pull_buf) orelse return;
        if (r.n == 0) return;
        if (r.start > live_head) {
            // The ring moved past us: what we hold is stale, start over.
            live_gap = live_pulled;
            live_first = r.start;
            live_head = r.start;
        }
        for (pull_buf[0..r.n]) |c| {
            live_text[live_head % live_size] = c;
            live_head += 1;
        }
        if (live_head - live_first > live_size) {
            // Our ring is smaller than the kernel's: drop whole lines.
            var f = live_head - live_size;
            while (f < live_head and live_text[f % live_size] != '\n') f += 1;
            live_first = @min(f + 1, live_head);
        }
        if (r.start + r.n >= r.head) break;
    }
    live_pulled = true;
}

/// Every whole line held, oldest first, to `v.line(off, text)`.
fn scanLive(v: anytype) void {
    var lb: [line_max]u8 = undefined;
    var off = live_first;
    while (off < live_head) {
        var n: usize = 0;
        var len: usize = 0;
        while (off + len < live_head) : (len += 1) {
            const c = live_text[(off + len) % live_size];
            if (c == '\n') break;
            if (n < lb.len) {
                lb[n] = c;
                n += 1;
            }
        }
        if (off + len >= live_head) break; // a partial last line: not yet
        v.line(off, lb[0..n]);
        off += len + 1;
    }
}

// ------------------------------------------------------------ kept boots
const max_segs = 8;
const Boot = struct {
    n: u32,
    segs: [max_segs]u32 = undefined,
    sizes: [max_segs]u64 = undefined,
    /// Each segment's header: its first record's number, and the
    /// segment before it.
    firsts: [max_segs]u64 = undefined,
    afters: [max_segs]u32 = undefined,
    nsegs: usize = 0,
    size: u64 = 0,
    start_ms: u64 = 0,
    /// The last record's number: how many lines the boot wrote.
    lines: u64 = 0,
    /// How it ended, when the keeper recovered its end from the kernel's
    /// kept ring after a stop that was not asked for ("" otherwise).
    stopped: [24]u8 = undefined,
    stopped_len: usize = 0,
    /// Lines were dropped between two segments (the boot passed max_boot).
    gap: bool = false,
    current: bool = false,
};
const max_boots = 128;
var boots: [max_boots]Boot = undefined;
var nboots: usize = 0;
var names: [16 << 10]u8 = undefined;

/// What the folder holds, oldest boot first.
fn listBoots() void {
    nboots = 0;
    if (kept_chan == 0) return;
    const n = fsc.fsList(kept_chan, kept_buf, "") orelse return;
    const k = @min(n, names.len);
    @memcpy(names[0..k], kept_buf[0..k]);
    var it = std.mem.splitScalar(u8, names[0..k], '\n');
    while (it.next()) |name| {
        const p = keep.parseName(name) orelse continue;
        const b = bootFor(p.boot) orelse continue;
        if (p.seg) |sg| {
            if (b.nsegs == max_segs) continue;
            const st = fsc.fsStat(kept_chan, kept_buf, name) orelse continue;
            const i = b.nsegs;
            b.segs[i] = sg;
            b.sizes[i] = st.size;
            b.firsts[i] = 0;
            b.afters[i] = 0;
            // The header, from the file's first bytes.
            if (readAt(name, 0, 256)) |head| {
                const line = head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
                b.firsts[i] = std.fmt.parseInt(u64, keep.headerField(line, "first") orelse "0", 10) catch 0;
                b.afters[i] = std.fmt.parseInt(u32, keep.headerField(line, "after") orelse "0", 10) catch 0;
            }
            b.nsegs += 1;
            b.size += st.size;
        } else {
            var tb: [32]u8 = undefined;
            const t = fsc.readWhole(kept_chan, kept_buf, name, &tb) orelse continue;
            b.start_ms = std.fmt.parseInt(u64, std.mem.trim(u8, t, " \n"), 10) catch 0;
        }
    }
    // Drop a boot with no segment (its start alone), and order each
    // boot's segments by their first record, and the boots.
    var w: usize = 0;
    for (boots[0..nboots]) |b| {
        if (b.nsegs == 0) continue;
        boots[w] = b;
        w += 1;
    }
    nboots = w;
    for (boots[0..nboots]) |*b| {
        var i: usize = 1;
        while (i < b.nsegs) : (i += 1) {
            var j = i;
            while (j > 0 and b.firsts[j - 1] > b.firsts[j]) : (j -= 1) {
                std.mem.swap(u32, &b.segs[j - 1], &b.segs[j]);
                std.mem.swap(u64, &b.sizes[j - 1], &b.sizes[j]);
                std.mem.swap(u64, &b.firsts[j - 1], &b.firsts[j]);
                std.mem.swap(u32, &b.afters[j - 1], &b.afters[j]);
            }
        }
        b.gap = b.segs[0] != 0;
        for (1..b.nsegs) |s| if (b.afters[s] != b.segs[s - 1]) {
            b.gap = true;
        };
        // The last record's number, from the newest segment's end.
        const last = b.nsegs - 1;
        var nb: [40]u8 = undefined;
        const tail_len = @min(b.sizes[last], 1200);
        if (readAt(keep.segName(&nb, b.n, b.segs[last]), b.sizes[last] - tail_len, tail_len)) |tail| {
            const body = std.mem.trimEnd(u8, tail, "\n");
            const from = if (std.mem.lastIndexOfScalar(u8, body, '\n')) |nl| nl + 1 else 0;
            b.lines = keep.parseLine(body[from..]).seq orelse b.firsts[last] -| 1;
            // The keeper's last word on a boot whose end it recovered.
            const end_mark = "[logkeep] recovered: end; the boot ended ";
            if (std.mem.lastIndexOf(u8, body, end_mark)) |m| {
                const rest = body[m + end_mark.len ..];
                const why: []const u8 = if (std.mem.startsWith(u8, rest, "by a kernel panic")) "ended by a panic" else "stopped unexpectedly";
                @memcpy(b.stopped[0..why.len], why);
                b.stopped_len = why.len;
            }
        }
    }
    std.mem.sort(Boot, boots[0..nboots], {}, struct {
        fn lt(_: void, x: Boot, y: Boot) bool {
            return x.n < y.n;
        }
    }.lt);
    // The newest is this boot's when the keeper runs: unless both it and
    // the clock say when they started and those are not the same boot.
    if (nboots > 0) {
        const b = &boots[nboots - 1];
        b.current = true;
        const c = usys.clockGet();
        if (b.start_ms != 0 and c.source != .none) {
            const d = if (b.start_ms > c.boot_epoch_ms) b.start_ms - c.boot_epoch_ms else c.boot_epoch_ms - b.start_ms;
            if (d > 60_000) b.current = false;
        }
    }
}

/// Up to `len` bytes of a kept file from `off`, in the view's buffer.
fn readAt(name: []const u8, off: u64, len: u64) ?[]const u8 {
    const fd = switch (fsc.fsOpen(kept_chan, kept_buf, name, 0)) {
        .fd => |f| f,
        .err => return null,
    };
    defer fsc.fsClose(kept_chan, fd);
    const got = fsc.fsReadAt(kept_chan, fd, off, len) orelse return null;
    return kept_buf[0..got];
}

fn bootFor(n: u32) ?*Boot {
    for (boots[0..nboots]) |*b| if (b.n == n) return b;
    if (nboots == max_boots) return null;
    boots[nboots] = .{ .n = n };
    nboots += 1;
    return &boots[nboots - 1];
}

fn findBoot(id: []const u8) ?*const Boot {
    const n = std.fmt.parseInt(u32, id, 10) catch return null;
    for (boots[0..nboots]) |*b| if (b.n == n) return b;
    return null;
}

/// Every record of a kept boot, oldest first, to `v.line(seq, text)`,
/// with a line of our own where segments were dropped, and each
/// segment's header to `v.header(text)`. False when a file could not
/// be read.
fn scanKept(b: *const Boot, v: anytype) bool {
    var carry: [line_max]u8 = undefined;
    var carry_len: usize = 0;
    var lineno: u64 = 0;
    for (b.segs[0..b.nsegs], b.sizes[0..b.nsegs], 0..) |sg, size, i| {
        if ((i == 0 and sg != 0) or (i > 0 and b.afters[i] != b.segs[i - 1])) {
            v.line(0, "0 +0.000 - [logkeep] Lines are missing here: this boot's log passed its limit (max_boot), and its start and its newest lines were kept.");
        }
        if (@hasField(@TypeOf(v.*), "stop")) {
            if (v.stop) return true;
        }
        var nb: [40]u8 = undefined;
        const fd = switch (fsc.fsOpen(kept_chan, kept_buf, keep.segName(&nb, b.n, sg), 0)) {
            .fd => |f| f,
            .err => return false,
        };
        defer fsc.fsClose(kept_chan, fd);
        var off: u64 = 0;
        while (off < size) {
            const got = fsc.fsReadAt(kept_chan, fd, off, @min(shared.fs_max_io, size - off)) orelse return false;
            if (got == 0) break;
            const chunk = kept_buf[0..got];
            var a: usize = 0;
            while (a < chunk.len) {
                const nl = std.mem.indexOfScalarPos(u8, chunk, a, '\n');
                const end = nl orelse chunk.len;
                const piece = chunk[a..end];
                if (nl != null and carry_len == 0) {
                    lineno += 1;
                    give(v, lineno, piece[0..@min(piece.len, line_max)]);
                } else {
                    const room = carry.len - carry_len;
                    const take = @min(room, piece.len);
                    @memcpy(carry[carry_len .. carry_len + take], piece[0..take]);
                    carry_len += take;
                    if (nl != null) {
                        lineno += 1;
                        give(v, lineno, carry[0..carry_len]);
                        carry_len = 0;
                    }
                }
                a = if (nl) |p| p + 1 else chunk.len;
            }
            off += got;
        }
        // A segment ends at a line: anything left is a line cut short.
        if (carry_len > 0) {
            lineno += 1;
            give(v, lineno, carry[0..carry_len]);
            carry_len = 0;
        }
    }
    return true;
}

fn give(v: anytype, lineno: u64, text: []const u8) void {
    if (text.len > 0 and text[0] == '#') return v.header(text);
    v.line(keep.parseLine(text).seq orelse lineno, text);
}

// ------------------------------------------------------------ sources
const max_sources = 64;
const Sources = struct {
    names: [max_sources][32]u8 = undefined,
    lens: [max_sources]u8 = undefined,
    n: usize = 0,

    fn add(s: *Sources, line: []const u8) void {
        const src = keep.parseLine(line).source;
        if (src.len == 0 or src.len > 32) return;
        for (0..s.n) |i| if (std.mem.eql(u8, s.names[i][0..s.lens[i]], src)) return;
        if (s.n == max_sources) return;
        @memcpy(s.names[s.n][0..src.len], src);
        s.lens[s.n] = @intCast(src.len);
        s.n += 1;
    }

    fn value(s: *const Sources, a: std.mem.Allocator) mshl.Error!Value {
        const out = try a.alloc(Value, s.n);
        for (0..s.n) |i| out[i] = .{ .str = try a.dupe(u8, s.names[i][0..s.lens[i]]) };
        std.mem.sort(Value, out, {}, struct {
            fn lt(_: void, x: Value, y: Value) bool {
                return std.mem.order(u8, x.str, y.str) == .lt;
            }
        }.lt);
        return .{ .list = out };
    }
};

// ------------------------------------------------------------ rows
/// The newest matching lines of one scan, copied: a kept boot's are
/// read once per change of what is asked and answered from here.
const slot_max = 512;
const Rows = struct {
    text: [max_rows][slot_max]u8 = undefined,
    lens: [max_rows]u16 = undefined,
    offs: [max_rows]u64 = undefined,
    next: usize = 0,
    n: usize = 0,
    total: usize = 0,
    matched: usize = 0,
    sources: Sources = .{},
    filter: []const u8 = "",
    source: []const u8 = "",

    fn reset(r: *Rows, filter: []const u8, source: []const u8) void {
        r.next = 0;
        r.n = 0;
        r.total = 0;
        r.matched = 0;
        r.sources.n = 0;
        r.filter = filter;
        r.source = source;
    }

    pub fn header(_: *Rows, _: []const u8) void {}

    pub fn line(r: *Rows, off: u64, text: []const u8) void {
        r.total += 1;
        r.sources.add(text);
        if (!keep.matches(text, r.filter, r.source)) return;
        r.matched += 1;
        const len = @min(text.len, slot_max);
        @memcpy(r.text[r.next][0..len], text[0..len]);
        r.lens[r.next] = @intCast(len);
        r.offs[r.next] = off;
        r.next = (r.next + 1) % max_rows;
        if (r.n < max_rows) r.n += 1;
    }

    fn value(r: *const Rows, a: std.mem.Allocator) mshl.Error!Value {
        const rows = try a.alloc(Value, r.n);
        const start = if (r.n < max_rows) 0 else r.next;
        for (0..r.n) |i| {
            const k = (start + i) % max_rows;
            const text = try a.dupe(u8, r.text[k][0..r.lens[k]]);
            const p = keep.parseLine(text);
            const cells = try a.alloc(Value, 3);
            cells[0] = .{ .str = try localTime(a, p) };
            cells[1] = .{ .str = p.source };
            cells[2] = .{ .str = p.message[0..@min(p.message.len, cell_max)] };
            rows[i] = try mshl.toValue(a, .{
                .id = try std.fmt.allocPrint(a, "{d}", .{r.offs[k]}),
                .cells = Value{ .list = cells },
                .text = text,
            });
        }
        return .{ .list = rows };
    }
};

// ------------------------------------------------------------ local time
/// What the table shows of a line's time: the session's own clock (the
/// locale service says the zone's offset at each instant, asked once an
/// hour of log), the time since boot when the wall clock was not known.
/// The kept records and saved files stay in UTC.
const OffsetAt = struct { hour: i64, offset: i64 };
var offsets: [8]OffsetAt = @splat(.{ .hour = std.math.minInt(i64), .offset = 0 });
var offsets_next: usize = 0;
var zone_abbrev: [16]u8 = undefined;
var zone_abbrev_len: usize = 0;

fn offsetAt(unix: i64) ?i64 {
    const hour = @divFloor(unix, 3600);
    for (offsets) |o| if (o.hour == hour) return o.offset;
    const z = localecmds.zoneAt(unix) orelse return null;
    offsets[offsets_next] = .{ .hour = hour, .offset = z.offset };
    offsets_next = (offsets_next + 1) % offsets.len;
    zone_abbrev_len = z.abbrev_len;
    @memcpy(zone_abbrev[0..z.abbrev_len], z.abbrev[0..z.abbrev_len]);
    return z.offset;
}

fn localTime(a: std.mem.Allocator, p: keep.Parts) mshl.Error![]const u8 {
    var wall_ms: ?i64 = null;
    if (p.wall.len >= 23 and p.wall[10] == 'T') {
        var ib: [20]u8 = undefined;
        @memcpy(ib[0..19], p.wall[0..19]);
        ib[19] = 'Z';
        if (shared.civil.parseIso(&ib)) |secs| {
            const ms = std.fmt.parseInt(i64, p.wall[20..23], 10) catch 0;
            wall_ms = secs * 1000 + ms;
        }
    } else if (p.seq == null) {
        // A live line: its stamp is the time of day, UTC, of today or
        // just before it.
        switch (keep.parseStamp(p.time).stamp) {
            .day_ms => |d| if (usys.wallMs()) |now| {
                const day: u64 = 86_400_000;
                var w = (now / day) * day + d;
                if (w > now + 60_000) w -|= day;
                wall_ms = @intCast(w);
            },
            else => {},
        }
    }
    const w = wall_ms orelse return p.time;
    const off = offsetAt(@divFloor(w, 1000)) orelse return p.time;
    var b: [16]u8 = undefined;
    return try a.dupe(u8, shared.civil.clockText(&b, @intCast(@max(w + off * 1000, 0))));
}

/// The zone the times are shown in: what the locale service last called
/// it, or UTC without one.
fn zoneShown() []const u8 {
    if (!localecmds.on() or zone_abbrev_len == 0) return "UTC";
    return zone_abbrev[0..zone_abbrev_len];
}

const localecmds = @import("localecmds.zig");

/// The scans' memory, made on first use in the one program that reads
/// the log (the Logs app) rather than in every script runner's .bss,
/// which is charged whole at spawn, or in the interpreter's box pool
/// (1 MB for everything a script holds).
const Region = struct {
    live: Rows,
    kept: Rows,
    text: [text_max]u8,
};
var region_ptr: ?*Region = null;

fn region() ?*Region {
    if (region_ptr) |r| return r;
    const pages = (@sizeOf(Region) + 4095) / 4096;
    const s = usys.shmCreate(pages);
    if (s.err != .ok) return null;
    const m = usys.shmMap(s.data[0]);
    _ = usys.capDrop(s.data[0]);
    if (m.err != .ok) return null;
    const r: *Region = @ptrFromInt(m.data[0]);
    r.live.reset("", "");
    r.kept.reset("", "");
    region_ptr = r;
    return r;
}
/// What the kept rows were scanned for: a boot, its size, the filters.
var boots_read_ms: u64 = 0;
var kept_key: [160]u8 = undefined;
var kept_key_len: usize = 0;
var kept_filter: [64]u8 = undefined;
var kept_source: [32]u8 = undefined;


// What was last announced: a line on each change, never per tick (a
// line logged here is itself a line, and a per-tick note would never end).
var started = false;
var last_filter: [64]u8 = undefined;
var last_filter_len: usize = 0;
var last_source: [32]u8 = undefined;
var last_source_len: usize = 0;
var last_boot: [16]u8 = undefined;
var last_boot_len: usize = 0;
var last_paused = false;

fn changed(buf: []u8, len: *usize, now: []const u8) bool {
    const n = @min(now.len, buf.len);
    const was = !std.mem.eql(u8, buf[0..len.*], now[0..n]);
    @memcpy(buf[0..n], now[0..n]);
    len.* = n;
    return was;
}

fn isLive(boot: []const u8) bool {
    return boot.len == 0 or std.mem.eql(u8, boot, "live");
}

/// `log-rows FILTER PAUSED [BOOT] [SOURCE]`.
pub fn logRows(it: *mshl.Interp, introspect: u64, log_h: u64, filter_in: []const u8, paused: bool, boot: []const u8, source_in: []const u8) mshl.Error!Value {
    const a = it.arena;
    const filter = filter_in[0..@min(filter_in.len, 64)];
    const source = source_in[0..@min(source_in.len, 32)];
    const empty = try mshl.toValue(a, .{ .rows = Value{ .list = &.{} }, .available = false, .total = @as(i64, 0), .shown = @as(i64, 0), .summary = "", .sources = Value{ .list = &.{} }, .boot = boot, .zone = "UTC" });
    if (introspect == 0) {
        if (!started and log_h != 0) _ = usys.warn(log_h, "console: unavailable (no introspect grant)");
        started = true;
        return empty; // the table's placeholder says why
    }
    var r: *Rows = undefined;
    var summary_buf: [200]u8 = undefined;
    var summary: []const u8 = "";
    if (isLive(boot)) {
        if (!paused) livePull(introspect);
        r = &(region() orelse return it.fail("log-rows: no memory for the log", .{})).live;
        r.reset(filter, source);
        scanLive(r);
        summary = std.fmt.bufPrint(&summary_buf, "{d} of {d} lines{s}{s}", .{ r.n, r.total, if (r.matched > r.n) " (the oldest matches are past the window)" else "", if (live_gap) "; older lines were lost to the ring" else "" }) catch "";
    } else {
        // The folder changes only when a boot begins (and this boot's
        // file as it grows): read it again every few seconds, not on
        // every tick of a window showing a boot that is over.
        const now = usys.nowMs();
        if (findBoot(boot) == null or now -% boots_read_ms > 5000) {
            listBoots();
            boots_read_ms = now;
        }
        const b = findBoot(boot) orelse {
            if (log_h != 0 and changed(&last_boot, &last_boot_len, boot)) logf(log_h, "console: no kept boot {s}", .{boot});
            return try mshl.toValue(a, .{ .rows = Value{ .list = &.{} }, .available = true, .total = @as(i64, 0), .shown = @as(i64, 0), .summary = "That boot's log is no longer kept.", .sources = Value{ .list = &.{} }, .boot = boot, .zone = "UTC" });
        };
        r = &(region() orelse return it.fail("log-rows: no memory for the log", .{})).kept;
        var kb: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "{d}/{d}/{s}/{s}", .{ b.n, b.size, filter, source }) catch "";
        if (!std.mem.eql(u8, key, kept_key[0..kept_key_len])) {
            @memcpy(kept_key[0..key.len], key);
            kept_key_len = key.len;
            // The filters the scan compares with must outlive this call.
            @memcpy(kept_filter[0..filter.len], filter);
            @memcpy(kept_source[0..source.len], source);
            r.reset(kept_filter[0..filter.len], kept_source[0..source.len]);
            if (!scanKept(b, r)) {
                kept_key_len = 0;
                return try mshl.toValue(a, .{ .rows = Value{ .list = &.{} }, .available = true, .total = @as(i64, 0), .shown = @as(i64, 0), .summary = "That boot's log could not be read.", .sources = Value{ .list = &.{} }, .boot = boot, .zone = "UTC" });
            }
        }
        summary = std.fmt.bufPrint(&summary_buf, "{d} of {d} lines of boot {d}{s}{s}", .{ r.n, r.total, b.n, if (r.matched > r.n) " (the oldest matches are past the window)" else "", if (b.gap) "; lines in the middle were not kept (it passed its limit)" else "" }) catch "";
    }
    if (log_h != 0) {
        const boot_changed = changed(&last_boot, &last_boot_len, if (isLive(boot)) "live" else boot);
        const filter_changed = changed(&last_filter, &last_filter_len, filter);
        const source_changed = changed(&last_source, &last_source_len, source);
        if (!started) {
            logf(log_h, "console: up total={d} shown={d}", .{ r.total, r.n });
        } else {
            if (boot_changed) logf(log_h, "console: boot {s} total={d} matched={d} sources={d}", .{ if (isLive(boot)) "live" else boot, r.total, r.matched, r.sources.n });
            if (filter_changed) logf(log_h, "console: filter '{s}' matched={d} shown={d} total={d}", .{ filter, r.matched, r.n, r.total });
            if (source_changed) logf(log_h, "console: source '{s}' matched={d} shown={d} total={d}", .{ source, r.matched, r.n, r.total });
            if (paused != last_paused) _ = usys.log(log_h, if (paused) "console: paused" else "console: resumed");
        }
    }
    started = true;
    last_paused = paused;
    return try mshl.toValue(a, .{
        .rows = try r.value(a),
        .available = true,
        .total = @as(i64, @intCast(r.total)),
        .shown = @as(i64, @intCast(r.n)),
        .summary = try a.dupe(u8, summary),
        .sources = try r.sources.value(a),
        .boot = try a.dupe(u8, boot),
        .zone = try a.dupe(u8, zoneShown()),
    });
}

fn logf(log_h: u64, comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch "console: (line too long)");
}

// ------------------------------------------------------------ boots
var boots_announced: ?usize = null;

/// `log-boots`: the kept boots, newest first.
pub fn bootList(it: *mshl.Interp, log_h: u64) mshl.Error!Value {
    const a = it.arena;
    if (kept_chan == 0) {
        if (boots_announced == null and log_h != 0) _ = usys.log(log_h, "console: no kept logs (no logs view)");
        boots_announced = 0;
        return .{ .list = &.{} };
    }
    listBoots();
    if (log_h != 0 and boots_announced != nboots) logf(log_h, "console: kept boots={d}", .{nboots});
    boots_announced = nboots;
    const out = try a.alloc(Value, nboots);
    for (0..nboots) |i| {
        const b = &boots[nboots - 1 - i];
        var sb: [32]u8 = undefined;
        const size = shared.sizes.fmt(b.size);
        const size_text = std.fmt.bufPrint(&sb, "{f}", .{size}) catch "";
        var db: [40]u8 = undefined;
        const when: []const u8 = if (b.start_ms != 0) civilText(&db, b.start_ms) else "";
        const stopped = b.stopped[0..b.stopped_len];
        const label = if (when.len > 0)
            try std.fmt.allocPrint(a, "Boot {d}{s}, {s}, {s}{s}{s}", .{ b.n, if (b.current) " (this boot)" else "", when, size_text, if (stopped.len > 0) ", " else "", stopped })
        else
            try std.fmt.allocPrint(a, "Boot {d}{s}, {s}{s}{s}", .{ b.n, if (b.current) " (this boot)" else "", size_text, if (stopped.len > 0) ", " else "", stopped });
        out[i] = try mshl.toValue(a, .{
            .id = try std.fmt.allocPrint(a, "{d}", .{b.n}),
            .boot = @as(i64, b.n),
            .started = @as(i64, @intCast(b.start_ms / 1000)),
            .size = @as(i64, @intCast(b.size)),
            .size_text = try a.dupe(u8, size_text),
            .lines = @as(i64, @intCast(b.lines)),
            .current = b.current,
            .partial = b.gap,
            .stopped = try a.dupe(u8, stopped),
            .label = label,
        });
    }
    return .{ .list = out };
}

// ------------------------------------------------------------ limits
fn sizeOf(v: Value) ?u64 {
    return switch (v) {
        .int => |i| if (i >= 0) @intCast(i) else null,
        .str => |t| if (shared.sizes.parseKb(t)) |kb| kb << 10 else null,
        else => null,
    };
}

/// The limits a record names, over `base`; null when a value is not a
/// count or a size.
fn limitsOf(r: mshl.Record, base: keep.Limits) ?keep.Limits {
    var l = base;
    if (r.get("keep_boots")) |x| {
        if (x != .int or x.int < 0) return null;
        l.keep_boots = @intCast(@min(x.int, 1 << 20));
    }
    if (r.get("keep_days")) |x| {
        if (x != .int or x.int < 0) return null;
        l.keep_days = @intCast(@min(x.int, 1 << 20));
    }
    if (r.get("max_total")) |x| l.max_total = sizeOf(x) orelse return null;
    if (r.get("max_boot")) |x| l.max_boot = sizeOf(x) orelse return null;
    return l;
}

/// What the keeper keeps by: its file in the folder, else the defaults,
/// within their bounds as the keeper takes them.
fn currentLimits(it: *mshl.Interp) keep.Limits {
    var tb: [2048]u8 = undefined;
    const text = fsc.readWhole(kept_chan, kept_buf, keep.limits_name, &tb) orelse return keep.defaults;
    const v = it.parseData(text) catch return keep.defaults;
    if (v != .record) return keep.defaults;
    return keep.clamp(limitsOf(v.record, keep.defaults) orelse keep.defaults).limits;
}

/// `log-limits`.
pub fn limitsValue(it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    if (kept_chan == 0) return try mshl.toValue(a, .{ .available = false, .can_change = false, .summary = "" });
    listBoots();
    const l = currentLimits(it);
    var used: u64 = 0;
    for (boots[0..nboots]) |b| used += b.size;
    const summary = try std.fmt.allocPrint(a, "{f} of {f}, {d} of {d} boots{s}", .{ shared.sizes.fmt(used), shared.sizes.fmt(l.max_total), nboots, l.keep_boots, if (l.keep_days > 0) try std.fmt.allocPrint(a, ", {d} days", .{l.keep_days}) else "" });
    return try mshl.toValue(a, .{
        .available = true,
        .can_change = ctl != 0,
        .keep_boots = @as(i64, l.keep_boots),
        .keep_days = @as(i64, l.keep_days),
        .max_total = @as(i64, @intCast(l.max_total)),
        .max_boot = @as(i64, @intCast(l.max_boot)),
        .max_total_text = try shared.sizes.alloc(a, l.max_total),
        .max_boot_text = try shared.sizes.alloc(a, l.max_boot),
        .used = @as(i64, @intCast(used)),
        .used_text = try shared.sizes.alloc(a, used),
        .boots = @as(i64, @intCast(nboots)),
        .summary = summary,
    });
}

fn ask(req: shared.LogKeepReq) ?shared.LogKeepResp {
    return switch (usys.callTyped(shared.LogKeepReq, shared.LogKeepResp, ctl, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

/// `log-forget BOOT|all`.
pub fn forget(it: *mshl.Interp, which: []const u8) mshl.Error!Value {
    if (ctl == 0) return try it.mkResult(false, .{ .str = "log-forget: this program cannot ask the log keeper (an administrator's Logs can)" });
    const n: u64 = if (std.mem.eql(u8, which, "all")) 0 else (std.fmt.parseInt(u32, which, 10) catch return try it.mkResult(false, .{ .str = "log-forget: a boot's id or all expected" }));
    if (which.len > 0 and n == 0 and !std.mem.eql(u8, which, "all")) return try it.mkResult(false, .{ .str = "log-forget: a boot's id or all expected" });
    boots_read_ms = 0;
    kept_key_len = 0;
    return switch (ask(.{ .forget = .{ .boot = n } }) orelse return try it.mkResult(false, .{ .str = "log-forget: the log keeper did not answer" })) {
        .ok => |o| try it.mkResult(true, .{ .int = @intCast(o.n) }),
        .none => try it.mkResult(false, .{ .str = "log-forget: nothing is kept this boot" }),
        .refused => try it.mkResult(false, .{ .str = "log-forget: no such earlier boot is kept (this boot cannot be forgotten)" }),
    };
}

/// `log-limits-set LIMITS`.
pub fn setLimits(it: *mshl.Interp, r: mshl.Record) mshl.Error!Value {
    if (ctl == 0 or kept_chan == 0) return try it.mkResult(false, .{ .str = "log-limits-set: this program cannot ask the log keeper (an administrator's Logs can)" });
    const l = limitsOf(r, currentLimits(it)) orelse return try it.mkResult(false, .{ .str = "log-limits-set: keep_boots and keep_days are counts, max_total and max_boot sizes (\"16mb\")" });
    const c = keep.clamp(l).limits;
    return switch (ask(.{ .set_limits = .{ .counts = @as(u64, c.keep_boots) | @as(u64, c.keep_days) << 32, .max_total_kb = c.max_total >> 10, .max_boot_kb = c.max_boot >> 10 } }) orelse return try it.mkResult(false, .{ .str = "log-limits-set: the log keeper did not answer" })) {
        .ok => try it.mkResult(true, try limitsValue(it)),
        .none => try it.mkResult(false, .{ .str = "log-limits-set: nothing is kept this boot" }),
        .refused => try it.mkResult(false, .{ .str = "log-limits-set: the log keeper refused" }),
    };
}

/// `2026-12-10 18:04 UTC`.
fn civilText(out: []u8, ms: u64) []const u8 {
    const c = shared.civil.fromUnix(@intCast(ms / 1000));
    return std.fmt.bufPrint(out, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{ c.year, c.month, c.day, c.hour, c.minute }) catch "";
}

// ------------------------------------------------------------ text
/// The newest matching whole lines that fit in `limit` bytes, kept in a
/// ring as they are scanned and laid out in order at the end.
const Text = struct {
    buf: []u8,
    limit: usize,
    start: usize = 0,
    len: usize = 0,
    lines: usize = 0,
    matched: usize = 0,
    filter: []const u8,
    source: []const u8,
    /// The first segment's header, for a text that leaves the machine.
    head: [256]u8 = undefined,
    head_len: usize = 0,

    pub fn header(t: *Text, text: []const u8) void {
        if (t.head_len != 0) return;
        t.head_len = @min(text.len, t.head.len);
        @memcpy(t.head[0..t.head_len], text[0..t.head_len]);
    }

    pub fn line(t: *Text, _: u64, text: []const u8) void {
        if (!keep.matches(text, t.filter, t.source)) return;
        t.matched += 1;
        const need = text.len + 1;
        if (need > t.limit) return;
        while (t.len + need > t.limit) {
            // Drop the oldest line.
            var k: usize = 0;
            while (k < t.len and t.buf[(t.start + k) % t.buf.len] != '\n') k += 1;
            k = @min(k + 1, t.len);
            t.start = (t.start + k) % t.buf.len;
            t.len -= k;
            t.lines -= 1;
        }
        for (text) |c| {
            t.buf[(t.start + t.len) % t.buf.len] = c;
            t.len += 1;
        }
        t.buf[(t.start + t.len) % t.buf.len] = '\n';
        t.len += 1;
        t.lines += 1;
    }
};

/// `log-text BOOT FILTER SOURCE LIMIT`.
pub fn logText(it: *mshl.Interp, introspect: u64, boot: []const u8, filter: []const u8, source: []const u8, limit_in: i64) mshl.Error!Value {
    const a = it.arena;
    const limit: usize = @intCast(std.math.clamp(limit_in, 1, text_max));
    if (introspect == 0 and isLive(boot)) return try mshl.toValue(a, .{ .text = "", .lines = @as(i64, 0), .matched = @as(i64, 0), .available = false });
    const reg = region() orelse return it.fail("log-text: no memory for the log", .{});
    var t: Text = .{ .buf = &reg.text, .limit = limit, .filter = filter, .source = source };
    if (isLive(boot)) {
        scanLive(&t);
    } else {
        listBoots();
        const b = findBoot(boot) orelse return try mshl.toValue(a, .{ .text = "", .lines = @as(i64, 0), .matched = @as(i64, 0), .available = false });
        if (!scanKept(b, &t)) return try mshl.toValue(a, .{ .text = "", .lines = @as(i64, 0), .matched = @as(i64, 0), .available = false });
    }
    // A kept boot's text for saving begins with its header, so the file
    // says which boot and build it is; a copy (4 KB at most) does not.
    const head = if (t.head_len > 0 and limit > 4096) t.head[0..t.head_len] else "";
    const out = try a.alloc(u8, head.len + @intFromBool(head.len > 0) + t.len);
    @memcpy(out[0..head.len], head);
    if (head.len > 0) out[head.len] = '\n';
    const body = out[head.len + @intFromBool(head.len > 0) ..];
    for (0..t.len) |i| body[i] = t.buf[(t.start + i) % t.buf.len];
    return try mshl.toValue(a, .{ .text = out, .lines = @as(i64, @intCast(t.lines)), .matched = @as(i64, @intCast(t.matched)), .available = true });
}

// ------------------------------------------------------------ saving
/// A boot's lines (all, or those that pass the filters) through the
/// Save dialog, a part at a time: the dialog opens a staged save and
/// every part is added to it, the last committing, so a boot of any
/// size is saved without being held and a save stopped part-way leaves
/// no part of it under the name. The text is what is kept (UTC), with a first line that
/// says so.
const Saver = struct {
    doc: *Document,
    buf: []u8,
    len: usize = 0,
    started: bool = false,
    stop: bool = false,
    cancelled: bool = false,
    failed: ?anyerror = null,
    lines: u64 = 0,
    bytes: u64 = 0,
    filter: []const u8,
    source: []const u8,

    /// The save is staged (`begin_as`): the dialog, then every part,
    /// the first too, appended to a staging file beside the chosen name,
    /// which the last renames over it. A save that stops part-way (a
    /// failed part, or this program gone) leaves the name as it was and
    /// no part-file: `abandon` here, the broker on a dead endpoint.
    /// Until 2026-12-13 the first part was an ordinary Save As, and a
    /// save stopped after it left a truncated log under the name.
    fn flush(sv: *Saver, last: bool) void {
        if (sv.stop) return;
        if (!sv.started) {
            const ok = sv.doc.beginAs(sv.doc.name[0..sv.doc.name_len], .text) catch |e| {
                sv.failed = e;
                sv.stop = true;
                return;
            };
            sv.started = true;
            if (!ok) {
                sv.cancelled = true;
                sv.stop = true;
                return;
            }
        }
        if (sv.len > 0 or last) {
            sv.doc.append(sv.buf[0..sv.len], last) catch |e| {
                sv.failed = e;
                sv.stop = true;
                sv.doc.abandon();
                return;
            };
        }
        sv.bytes += sv.len;
        sv.len = 0;
    }

    /// The first part is small, so the dialog comes up at once and a
    /// boot of any size is saved in more than one part (which is what
    /// the drills then test); the rest are as large as the buffer.
    const first_part = 8 << 10;

    fn put(sv: *Saver, text: []const u8) void {
        if (sv.stop) return;
        const room = if (sv.started) sv.buf.len else first_part;
        if (sv.len > 0 and sv.len + text.len + 1 > room) sv.flush(false);
        if (sv.stop) return;
        const n = @min(text.len, sv.buf.len - 1);
        @memcpy(sv.buf[sv.len .. sv.len + n], text[0..n]);
        // A line cut short may end inside a character, and the picker
        // saves text: what is not UTF-8 is written as `?`.
        if (!std.unicode.utf8ValidateSlice(sv.buf[sv.len .. sv.len + n])) {
            for (sv.buf[sv.len .. sv.len + n]) |*c| if (c.* >= 0x80 or c.* == 0) {
                c.* = '?';
            };
        }
        sv.len += n;
        sv.buf[sv.len] = '\n';
        sv.len += 1;
    }

    pub fn header(sv: *Saver, text: []const u8) void {
        if (!sv.started and sv.lines == 0) sv.put(text);
    }

    pub fn line(sv: *Saver, _: u64, text: []const u8) void {
        if (!keep.matches(text, sv.filter, sv.source)) return;
        sv.put(text);
        sv.lines += 1;
    }
};

const Document = @import("document.zig").Client;

/// `log-save BOOT FILTER SOURCE NAME`.
pub fn save(it: *mshl.Interp, introspect: u64, picker: u64, boot: []const u8, filter: []const u8, source: []const u8, name: []const u8) mshl.Error!Value {
    if (picker == 0) return try it.mkResult(false, .{ .str = "log-save: this program has no Save dialog" });
    if (introspect == 0 and isLive(boot)) return try it.mkResult(false, .{ .str = "log-save: the machine log needs an administrator's session" });
    var b: ?*const Boot = null;
    if (!isLive(boot)) {
        listBoots();
        b = findBoot(boot) orelse return try it.mkResult(false, .{ .str = "log-save: that boot's log is no longer kept" });
    }
    const reg = region() orelse return it.fail("log-save: no memory for the log", .{});
    var doc = Document.init(picker) catch return try it.mkResult(false, .{ .str = "log-save: the picker did not answer" });
    defer doc.deinit();
    doc.name_len = @min(name.len, doc.name.len);
    @memcpy(doc.name[0..doc.name_len], name[0..doc.name_len]);
    var sv: Saver = .{ .doc = &doc, .buf = &reg.text, .filter = filter, .source = source };
    var first: [200]u8 = undefined;
    const what: []const u8 = if (filter.len > 0 or source.len > 0) "the lines that matched" else "every line kept";
    if (b) |kb| {
        sv.put(std.fmt.bufPrint(&first, "# moss log: boot {d}, {s}. Times are UTC, and since the boot began.", .{ kb.n, what }) catch "# moss log. Times are UTC.");
        if (!scanKept(kb, &sv)) return try it.mkResult(false, .{ .str = "log-save: the kept log could not be read" });
    } else {
        sv.put(std.fmt.bufPrint(&first, "# moss log: this boot as the ring held it (64 KB at most), {s}. Times are UTC, or since the boot began (+).", .{what}) catch "# moss log. Times are UTC.");
        scanLive(&sv);
    }
    sv.flush(true);
    if (sv.cancelled) return try it.mkResult(false, .{ .str = "cancelled" });
    if (sv.failed) |e| return try it.mkResult(false, .{ .str = try std.fmt.allocPrint(it.arena, "log-save: the save failed ({s}); the file was left as it was", .{@errorName(e)}) });
    return try it.mkResult(true, try mshl.toValue(it.arena, .{
        .name = try it.arena.dupe(u8, doc.title()),
        .lines = @as(i64, @intCast(sv.lines)),
        .bytes = @as(i64, @intCast(sv.bytes)),
    }));
}
