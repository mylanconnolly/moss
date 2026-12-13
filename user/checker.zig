//! The Editor's side of the msh checker (`user/mshcheck.zig`): a copy of
//! the text goes out, problems or completion candidates come back.
//! Authority is the `check` give in the Editor's unit file; without it
//! there is no checking and no completion, and the Editor says so rather
//! than read msh in its own domain.
//!
//! Nothing here may hold up typing. The call to the checker is made by a
//! worker thread of the Editor's: the window's thread hands it a request
//! (`submit`) and goes back to its keys; the answer is picked up on a
//! later turn of the window's loop (`take`), and one the Editor no longer
//! wants (the text moved on) is dropped by its sequence number. A checker
//! that hangs holds only the worker. A checker that died is asked for
//! again (`CapTag.again`: init gives this unit's own `check` give once
//! more, starting a fresh checker) at the next request, and not before:
//! a text that makes it fault makes it fault once per request, never in
//! a loop.
const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const proto = shared.check;

/// The `check` give: the checker this Editor was started with, or the
/// one init gave again. The worker's alone once `start` has run.
pub var authority: u64 = 0;
/// The `again` give: an end of init's that answers `reintroduce` for
/// this unit's own gives, and nothing else. 0: a dead checker stays
/// dead for this Editor.
pub var again: u64 = 0;

pub const Kind = enum(u8) { check, complete };

pub const Status = enum(u8) {
    ok,
    /// No checker was given.
    unavailable,
    /// The checker's domain ended (it faulted, or was stopped), and no
    /// new one could be had for this request. The next request asks
    /// init for one again.
    lost,
    too_large,
    out_of_memory,
    refused,
};

pub const Answer = struct {
    seq: u64 = 0,
    kind: Kind = .check,
    status: Status = .ok,
    /// The text as it was sent: what the answer's offsets are into.
    text: []const u8 = "",
    /// `check`: the problems.
    records: []const proto.Record = &.{},
    more: bool = false,
    /// `complete`: the candidates, best first, of `total`; the bytes a
    /// chosen one replaces; what the word is (`complete.Context`).
    candidates: []const proto.Candidate = &.{},
    total: u64 = 0,
    start: usize = 0,
    end: usize = 0,
    context: u8 = 0,
    /// A new checker was started for this request (the last had died).
    restarted: bool = false,
};

const idle: u8 = 0;
const busy: u8 = 1;
const done: u8 = 2;
/// Who has the request and the answer: the window's thread while
/// `idle` or `done`, the worker while `busy`.
var state = std.atomic.Value(u8).init(idle);
var bell: u64 = 0;
var running = false;
var worker_stack: [64 * 1024]u8 align(16) = undefined;

/// The request, written by the window's thread before it hands it over.
var staging: [proto.text_max]u8 = undefined;
var req_kind: Kind = .check;
var req_lang: proto.Language = .msh;
var req_len: usize = 0;
var req_cursor: usize = 0;
var req_seq: u64 = 0;
var submitted_at: u64 = 0;
var answer: Answer = .{};

/// The worker's: its badged channel and the buffer lent to the checker.
var chan: u64 = 0;
var va: u64 = 0;
/// The last call found the checker gone: the next asks init again.
var need_new = false;

/// Start the worker. False when there is nothing to start it for.
pub fn start() bool {
    if (running) return true;
    if (authority == 0) return false;
    const n = usys.notifyCreate();
    if (n.err != .ok) return false;
    bell = n.data[0];
    if (usys.threadCreate(worker, 0, &worker_stack) != .ok) return false;
    running = true;
    return true;
}

pub fn available() bool {
    return running;
}

/// No request is out: one may be submitted.
pub fn ready() bool {
    return running and state.load(.acquire) == idle;
}

/// How long the request that is out has been out, in ms (0 if none).
pub fn outFor() u64 {
    if (state.load(.acquire) != busy) return 0;
    return usys.nowMs() -| submitted_at;
}

/// Hand the worker a request: a copy of `text`, what it is (msh, or a
/// unit file: the Editor's to say, by the document's path), and for
/// `complete` the byte the cursor is at. Its sequence number, or null
/// when one is already out (ask again later) or the text is too large.
pub fn submit(kind: Kind, lang: proto.Language, text: []const u8, cursor: usize) ?u64 {
    if (!ready() or text.len > proto.text_max) return null;
    @memcpy(staging[0..text.len], text);
    req_kind = kind;
    req_lang = lang;
    req_len = text.len;
    req_cursor = @min(cursor, text.len);
    req_seq += 1;
    submitted_at = usys.nowMs();
    state.store(busy, .release);
    _ = usys.notifySignal(bell, 1);
    return req_seq;
}

/// The answer, once it has come; valid until `release`.
pub fn take() ?*const Answer {
    if (!running or state.load(.acquire) != done) return null;
    return &answer;
}

/// Done with the answer: the next request may go.
pub fn release() void {
    if (state.load(.acquire) == done) state.store(idle, .release);
}

// ------------------------------------------------------------- worker

fn worker(_: u64) callconv(.c) void {
    while (true) {
        _ = usys.notifyWait(bell);
        if (state.load(.acquire) != busy) continue;
        run();
        state.store(done, .release);
    }
}

fn close() void {
    if (va != 0) _ = usys.shmUnmap(va);
    if (chan != 0) _ = usys.capDrop(chan);
    chan = 0;
    va = 0;
}

/// The checker's channel died under a call.
fn gone() Status {
    close();
    need_new = true;
    return .lost;
}

/// Ask init for this Editor's `check` give again: a checker that is up
/// (started for this if the last one died).
fn askAgain() bool {
    if (again == 0) return false;
    switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, again, .{ .reintroduce = .{ .tag = @intFromEnum(shared.CapTag.check), .index = 0 } }, 0)) {
        .ok => |ok| {
            if (ok.rep != .connected or ok.cap == 0) {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                return false;
            }
            if (authority != 0) _ = usys.capDrop(authority);
            authority = ok.cap;
            return true;
        },
        .err => return false,
    }
}

fn connect() Status {
    if (chan != 0 and va != 0) return .ok;
    if (need_new) {
        if (!askAgain()) return .lost;
        need_new = false;
        answer.restarted = true;
    }
    if (authority == 0) return .unavailable;
    switch (usys.callTypedCap(proto.Req, proto.Resp, authority, .register, 0)) {
        .ok => |ok| {
            if (ok.rep != .registered or ok.cap == 0) return .refused;
            chan = ok.cap;
        },
        .err => {
            need_new = true;
            return .lost;
        },
    }
    const sh = usys.shmCreate(proto.buf_pages);
    if (sh.err != .ok) {
        close();
        return .out_of_memory;
    }
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        close();
        return .out_of_memory;
    }
    va = m.data[0];
    switch (usys.callTyped(proto.Req, proto.Resp, chan, .attach_buf, sh.data[0])) {
        .ok => |rep| if (rep != .ok) {
            close();
            return .refused;
        },
        .err => return gone(),
    }
    return .ok;
}

fn failure(code: u64) Status {
    return switch (std.enums.fromInt(proto.Error, code) orelse .bad_request) {
        .too_large => .too_large,
        .out_of_memory => .out_of_memory,
        else => .refused,
    };
}

fn run() void {
    answer = .{ .seq = req_seq, .kind = req_kind, .text = staging[0..req_len] };
    answer.status = connect();
    if (answer.status != .ok) return;
    const buf: [*]u8 = @ptrFromInt(va);
    @memcpy(buf[0..req_len], staging[0..req_len]);
    const lang = @intFromEnum(req_lang);
    const req: proto.Req = switch (req_kind) {
        .check => .{ .check = .{ .len = req_len, .lang = lang } },
        .complete => .{ .complete = .{ .len = req_len, .cursor = req_cursor, .lang = lang } },
    };
    switch (usys.callTyped(proto.Req, proto.Resp, chan, req, 0)) {
        .ok => |rep| switch (rep) {
            .checked => |c| {
                if (req_kind != .check) return refuse();
                const recs: [*]const proto.Record = @ptrCast(@alignCast(buf + proto.records_at));
                answer.records = recs[0..@min(c.count, proto.max_records)];
                answer.more = c.more != 0;
            },
            .completed => |c| {
                if (req_kind != .complete) return refuse();
                const cands: [*]const proto.Candidate = @ptrCast(@alignCast(buf + proto.records_at));
                answer.candidates = cands[0..@min(c.count, proto.max_candidates)];
                answer.total = proto.totalOf(c.total);
                answer.context = proto.contextOf(c.total);
                // The span is the checker's word: kept inside the text.
                answer.start = @min(@as(usize, @truncate(c.span & 0xffff_ffff)), req_len);
                answer.end = @min(@max(@as(usize, @truncate(c.span >> 32)), answer.start), req_len);
            },
            .failed => |f| answer.status = failure(f.code),
            else => refuse(),
        },
        .err => answer.status = gone(),
    }
}

fn refuse() void {
    answer.status = .refused;
}
