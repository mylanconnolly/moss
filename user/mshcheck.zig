//! mshcheck — reads a copy of a document's text and says what is wrong
//! with it as msh (`mshl.check`, and for a text that parses the lint's
//! rules, `lib/lint.zig`: unbound and unused names, calls that cannot be
//! right, dead or missing arms ...), or what could be written at a place
//! in it (`lib/complete.zig`), for the Editor. A document the Editor says is
//! a unit file (`Language.unit`, by its path) is also checked against the
//! unit table (`shared.units`: keys init does not read, values of the
//! wrong kind or outside their set) and completes from it (keys, tags,
//! images, grants, booleans). It is its own domain so that
//! whatever the reading meets cannot cost an unsaved edit: the text the
//! Editor is holding lives only in the Editor's domain (the document
//! service keeps nothing between saves), and before this the parse would
//! have run there. A fault here ends this domain; the Editor's call comes
//! back refused, it says that checking stopped, and asks init for a
//! fresh checker at its next request (`CapTag.again`).
//!
//! It holds its own channel, the log, and the names of the programs on
//! the stores (`CapTag.programs`: names-only views, 0 the user's own
//! img/, 1 the system's): their listing, never a file in them. A client
//! registers for a badged channel and attaches a buffer of
//! `check.buf_pages` pages (the clipboard's model); a request reads the
//! text from the start of that buffer and writes the answer's records at
//! `check.records_at`. The reading's memory is a fixed region reset for
//! each request, and the parse is bounded in depth and in tokens read
//! (`mshl.max_nesting`, the check's budget), so a text can neither take
//! it past its stack nor keep it busy.

const std = @import("std");
const shared = @import("shared");
const ml = @import("mosslib");
const mshl = ml.mshl;
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const proto = shared.check;
const C = ml.complete.For(mshl);
const Lint = ml.lint.For(mshl);
const Units = shared.units.Reader(mshl);

/// The parse nests by recursion: 64 levels cost 128 KB in a ReleaseSafe
/// build and five times that in Debug (mshl's host test measures it).
const stack_pages = 256;

comptime {
    asm (usys.imageHeaderStack("mshcheck", stack_pages));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(msg: []const u8, _: ?usize) noreturn {
    _ = usys.warn(glog, msg);
    usys.exit(255);
}

var glog: u64 = 0;
/// arg 1 (the editor drill's unit only): a text holding `#!fault-drill`
/// makes this domain fault while checking it, and one holding
/// `#!fault-complete` while completing in it.
var fault_drill = false;

/// What one request may use: the 236 KB host test file takes 7.6 MB.
/// Reserved (`usys.reserved`; DESIGN, "Committed memory"): committed as
/// a request's work grows into it and given back past a step after it
/// (`arenaDone`), so the checker holds what its largest recent request
/// needed rather than the 12 MB it was charged at spawn until
/// 2026-12-21. A refused commit is the request's `out_of_memory`.
var arena_mem: [12 << 20]u8 align(4096) linksection(usys.reserved) = undefined;
var arena_bits: [ml.commit.Region.bitsFor(arena_mem.len)]u64 = undefined;
var arena_reg: ?ml.commit.Region = null;

fn arena() ml.commit.Bump {
    if (arena_reg == null) arena_reg = usys.reservedRegion(&arena_mem, &arena_bits);
    return ml.commit.Bump.init(&arena_reg.?, arena_mem.len);
}

/// After a request: what it grew past a step goes back.
fn arenaDone() void {
    if (arena_reg) |*r| _ = r.trim(0, r.mem.len);
}

const Client = struct { used: bool = false, badge: u64 = 0, va: u64 = 0, pages: u64 = 0 };
var clients: [8]Client = @splat(.{});
var next_badge: u64 = 2;

fn clientFor(badge: u64) ?*Client {
    for (&clients) |*c| if (c.used and c.badge == badge) return c;
    return null;
}

fn fail(chan: u64, code: proto.Error) void {
    _ = usys.replyTyped(proto.Resp, chan, .{ .failed = .{ .code = @intFromEnum(code) } }, 0);
}

/// A real fault (a store to an unmapped page, as a bug in the reading
/// would make), not an orderly exit: the drill's proof that a checker
/// that faults costs the Editor nothing.
fn faultOnPurpose(what: []const u8) void {
    var b: [80]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&b, "mshcheck: faulting on purpose (the drill, {s})", .{what}) catch "mshcheck: faulting on purpose");
    @as(*volatile u8, @ptrFromInt(0x18)).* = 1;
}

/// Check the client's text and write the records. The answer, or why not.
fn checkText(c: *Client, len: usize, lang: proto.Language) union(enum) { done: struct { count: usize, more: bool }, refused: proto.Error } {
    if (len > proto.text_max) return .{ .refused = .too_large };
    const buf: [*]u8 = @ptrFromInt(c.va);
    const text = buf[0..len];
    if (fault_drill and std.mem.indexOf(u8, text, "#!fault-drill") != null) faultOnPurpose("checking");
    var fba = arena();
    defer arenaDone();
    const out: [*]proto.Record = @ptrCast(@alignCast(buf + proto.records_at));
    var problems = mshl.check(fba.allocator(), text) catch |e| switch (e) {
        error.OutOfMemory => return .{ .refused = .out_of_memory },
        else => return .{ .refused = .bad_request },
    };
    // A unit file that reads as msh is then read as init reads it. Its
    // parse errors come first: what does not parse has no keys to check.
    if (lang.isUnit() and problems.len == 0) {
        problems = Units.check(fba.allocator(), text, .{ .session = lang == .session_unit }) catch return .{ .refused = .out_of_memory };
    }
    // An msh text that parses has the lint's rules run over it (unbound
    // names, calls, unused names, arms ...). The parse's memory is not
    // needed by then: the lint reads the text again in all of the region.
    if (lang == .msh and problems.len == 0) {
        fba.reset();
        const found = Lint.lint(fba.allocator(), text, .{ .path = "", .max = proto.max_records + 1 }) catch {
            // The parse fitted and the lint's reading did not: said, so a
            // document without marks is never taken for one found sound.
            write(out, 0, .{ .start = 0, .end = 0, .severity = .warn, .msg = "the deeper checks were not made: this text needs more memory to read than the checker has" });
            return .{ .done = .{ .count = 1, .more = false } };
        };
        const n = @min(found.len, proto.max_records);
        for (found[0..n], 0..) |p, i| write(out, i, .{ .start = p.start, .end = p.end, .severity = if (p.severity == .err) .err else .warn, .msg = p.msg });
        return .{ .done = .{ .count = n, .more = found.len > n } };
    }
    const n = @min(problems.len, proto.max_records);
    for (problems[0..n], 0..) |p, i| write(out, i, p);
    return .{ .done = .{ .count = n, .more = problems.len > n } };
}

/// Record `i` of the answer, from one problem.
fn write(out: [*]proto.Record, i: usize, p: mshl.Problem) void {
    var r: proto.Record = .{ .start = @intCast(p.start), .end = @intCast(p.end), .severity = @intFromEnum(p.severity), .len = 0, .msg = undefined };
    const m = proto.cut(p.msg, proto.msg_bytes);
    @memcpy(r.msg[0..m.len], m);
    r.len = @intCast(m.len);
    out[i] = r;
}

// ------------------------------------------------------------ programs

/// The stores' names-only views (`CapTag.programs`), each with its own
/// buffer; 0 when not given.
const Store = struct { chan: u64 = 0, buf: u64 = 0, own: bool };
var stores = [2]Store{ .{ .own = true }, .{ .own = false } };
/// The programs last listed, and when: a store changes when a program
/// is installed, so the list is read again after a while, not per word.
var program_names: [16 << 10]u8 = undefined;
var programs: [512]ml.complete.Program = undefined;
var program_count: usize = 0;
var listed_at: ?u64 = null;
const relist_ms = 5000;

fn attach(s: *Store) bool {
    if (s.buf != 0) return true;
    const sh = usys.shmCreate(shared.fs_buf_pages);
    if (sh.err != .ok) return false;
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return false;
    switch (usys.callTyped(shared.FsReq, shared.FsResp, s.chan, .attach_buf, sh.data[0])) {
        .ok => |rep| if (rep != .ok) {
            _ = usys.shmUnmap(m.data[0]);
            return false;
        },
        .err => {
            _ = usys.shmUnmap(m.data[0]);
            return false;
        },
    }
    s.buf = m.data[0];
    return true;
}

/// The program names on the stores: a manifest `img/NAME.msh` is a
/// program (or a module) called NAME. The user's own first.
fn listPrograms() []const ml.complete.Program {
    const now = usys.nowMs();
    if (listed_at) |t| if (now -% t < relist_ms) return programs[0..program_count];
    listed_at = now;
    program_count = 0;
    var used: usize = 0;
    for (&stores) |*s| {
        if (s.chan == 0 or !attach(s)) continue;
        const buf: [*]u8 = @ptrFromInt(s.buf);
        const n = fsc.fsList(s.chan, buf, "") orelse continue;
        var names = std.mem.splitScalar(u8, buf[0..@min(n, shared.fs_list_max)], '\n');
        while (names.next()) |entry| {
            if (!std.mem.endsWith(u8, entry, shared.img_manifest_ext)) continue;
            const name = entry[0 .. entry.len - shared.img_manifest_ext.len];
            if (name.len == 0 or program_count == programs.len or used + name.len > program_names.len) continue;
            @memcpy(program_names[used .. used + name.len], name);
            programs[program_count] = .{ .name = program_names[used .. used + name.len], .own = s.own };
            program_count += 1;
            used += name.len;
        }
    }
    return programs[0..program_count];
}

/// The editor drill's proof that what this domain holds of the store is
/// its names and nothing else: a manifest will not open, a folder below
/// will not be derived, and the listing still comes.
fn probeNamesOnly() void {
    const s = &stores[1];
    if (s.chan == 0 or !attach(s)) return;
    const buf: [*]u8 = @ptrFromInt(s.buf);
    const opened = fsc.fsOpen(s.chan, buf, "hello.msh", 0);
    const open_refused = opened == .err and opened.err == .denied;
    if (opened == .fd) fsc.fsClose(s.chan, opened.fd);
    const deeper = fsc.fsDerive(s.chan, buf, "sub", false);
    if (deeper) |d| _ = usys.capDrop(d);
    const listed = listPrograms().len;
    listed_at = null;
    var b: [120]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&b, "mshcheck: names-only store: open {s}, derive {s}, {d} programs listed", .{
        if (open_refused) "refused" else "ALLOWED",
        if (deeper == null) "refused" else "ALLOWED",
        listed,
    }) catch "mshcheck: names-only store");
}

// ---------------------------------------------------------- completion

const Completed = union(enum) {
    done: struct { count: usize, total: usize, start: usize, end: usize, context: ml.complete.Context },
    refused: proto.Error,
};

/// What could be written at `cursor` in the client's text: candidates,
/// best first, written as records.
fn completeText(c: *Client, len: usize, cursor: usize, lang: proto.Language) Completed {
    if (len > proto.text_max or cursor > len) return .{ .refused = .too_large };
    const buf: [*]u8 = @ptrFromInt(c.va);
    const text = buf[0..len];
    if (fault_drill and std.mem.indexOf(u8, text, "#!fault-complete") != null) faultOnPurpose("completing");
    var fba = arena();
    defer arenaDone();
    // A unit file completes from the unit table alone: its keys and the
    // words they take. Unit names (`unit:`, `after:`) are not offered:
    // nothing this domain holds lists them (DESIGN, "The Editor knows
    // unit files").
    const r = if (lang.isUnit())
        C.unit(fba.allocator(), text, cursor, shared.units, .{ .max = proto.max_candidates }) catch return .{ .refused = .out_of_memory }
    else
        C.complete(fba.allocator(), text, cursor, .{ .programs = listPrograms(), .max = proto.max_candidates }) catch return .{ .refused = .out_of_memory };
    const out: [*]proto.Candidate = @ptrCast(@alignCast(buf + proto.records_at));
    for (r.items, 0..) |cand, i| {
        var rec: proto.Candidate = .{ .label = undefined, .doc = undefined, .label_len = 0, .doc_len = 0, .kind = @intFromEnum(cand.kind), .family = cand.family };
        const l = proto.cut(cand.label, proto.label_bytes);
        const d = proto.cut(cand.doc, proto.doc_bytes);
        @memcpy(rec.label[0..l.len], l);
        @memcpy(rec.doc[0..d.len], d);
        rec.label_len = @intCast(l.len);
        rec.doc_len = @intCast(d.len);
        out[i] = rec;
    }
    return .{ .done = .{ .count = r.items.len, .total = r.total, .start = r.start, .end = r.end, .context = r.context } };
}

export fn umain(log_h: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    _ = blob_va;
    _ = blob_len;
    glog = log_h;
    fault_drill = arg == 1;
    const setup = boot.take(chan_h);
    stores[0].chan = setup.capAt(.programs, 0);
    stores[1].chan = setup.capAt(.programs, 1);
    var said: [96]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&said, "mshcheck: up (program names: own store {s}, system store {s})", .{
        if (stores[0].chan != 0) "listed" else "not given",
        if (stores[1].chan != 0) "listed" else "not given",
    }) catch "mshcheck: up");
    if (fault_drill) probeNamesOnly();

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            if (clientFor(r.badge)) |c| {
                if (c.va != 0) _ = usys.shmUnmap(c.va);
                c.* = .{};
            }
            continue;
        }
        if (r.err != .ok) continue;
        const req = shared.decodeMsg(proto.Req, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            fail(chan_h, .bad_request);
            continue;
        };
        switch (req) {
            .register => {
                const minted = usys.chanMint(chan_h, next_badge);
                if (minted.err != .ok) {
                    fail(chan_h, .no_badge);
                    continue;
                }
                next_badge += 1;
                _ = usys.replyTyped(proto.Resp, chan_h, .registered, minted.data[1]);
                // The reply copied the end; holding ours would keep the
                // badge's side open, and client_dead would never come.
                _ = usys.capDrop(minted.data[1]);
            },
            .attach_buf => {
                if (r.cap == 0 or r.badge < 2) {
                    if (r.cap != 0) _ = usys.capDrop(r.cap);
                    fail(chan_h, .no_buffer);
                    continue;
                }
                const m = usys.shmMap(r.cap);
                _ = usys.capDrop(r.cap);
                if (m.err != .ok or m.data[1] < proto.buf_pages) {
                    if (m.err == .ok) _ = usys.shmUnmap(m.data[0]);
                    fail(chan_h, .no_buffer);
                    continue;
                }
                const c = clientFor(r.badge) orelse blk: {
                    for (&clients) |*free| if (!free.used) {
                        free.* = .{ .used = true, .badge = r.badge };
                        break :blk free;
                    };
                    break :blk null;
                } orelse {
                    _ = usys.shmUnmap(m.data[0]);
                    fail(chan_h, .full);
                    continue;
                };
                if (c.va != 0) _ = usys.shmUnmap(c.va);
                c.va = m.data[0];
                c.pages = m.data[1];
                _ = usys.replyTyped(proto.Resp, chan_h, .ok, 0);
            },
            .check => |q| {
                const c = clientFor(r.badge) orelse {
                    fail(chan_h, .no_buffer);
                    continue;
                };
                if (c.va == 0) {
                    fail(chan_h, .no_buffer);
                    continue;
                }
                const lang = std.enums.fromInt(proto.Language, q.lang) orelse {
                    fail(chan_h, .unknown_language);
                    continue;
                };
                switch (checkText(c, q.len, lang)) {
                    .done => |d| _ = usys.replyTyped(proto.Resp, chan_h, .{ .checked = .{ .count = d.count, .more = @intFromBool(d.more) } }, 0),
                    .refused => |why| fail(chan_h, why),
                }
            },
            .complete => |q| {
                const c = clientFor(r.badge) orelse {
                    fail(chan_h, .no_buffer);
                    continue;
                };
                if (c.va == 0) {
                    fail(chan_h, .no_buffer);
                    continue;
                }
                const lang = std.enums.fromInt(proto.Language, q.lang) orelse {
                    fail(chan_h, .unknown_language);
                    continue;
                };
                switch (completeText(c, q.len, q.cursor, lang)) {
                    .done => |d| _ = usys.replyTyped(proto.Resp, chan_h, .{ .completed = .{
                        .count = d.count,
                        .total = proto.packTotal(d.total, @intFromEnum(d.context)),
                        .span = @as(u64, @intCast(d.start)) | (@as(u64, @intCast(d.end)) << 32),
                    } }, 0),
                    .refused => |why| fail(chan_h, why),
                }
            },
        }
    }
}
