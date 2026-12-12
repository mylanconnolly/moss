//! mshcheck — reads a copy of a document's text and says what is wrong
//! with it as msh (`mshl.check`), for the Editor. It is its own domain so
//! that whatever the parser meets cannot cost an unsaved edit: the text
//! the Editor is holding lives only in the Editor's domain (the document
//! service keeps nothing between saves), and before this the parse would
//! have run there. A fault here ends this domain; the Editor's call comes
//! back refused and it says that checking stopped.
//!
//! It holds no capability but its own channel and the log. A client
//! registers for a badged channel and attaches a buffer of
//! `check.buf_pages` pages (the clipboard's model); a check reads the
//! text from the start of that buffer and writes the answer's records at
//! `check.records_at`. The parse's memory is a fixed region reset for
//! each check, and the parse is bounded in depth and in tokens read
//! (`mshl.max_nesting`, the check's budget), so a text can neither take
//! it past its stack nor keep it busy.

const std = @import("std");
const shared = @import("shared");
const mshl = @import("mosslib").mshl;
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const proto = shared.check;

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
/// makes this domain fault.
var fault_drill = false;

/// What one parse may use: the 236 KB host test file takes 7.6 MB.
var arena_mem: [12 << 20]u8 align(16) = undefined;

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

/// Check the client's text and write the records. The answer, or why not.
fn checkText(c: *Client, len: usize) union(enum) { done: struct { count: usize, more: bool }, refused: proto.Error } {
    if (len > proto.text_max) return .{ .refused = .too_large };
    const buf: [*]u8 = @ptrFromInt(c.va);
    const text = buf[0..len];
    if (fault_drill and std.mem.indexOf(u8, text, "#!fault-drill") != null) {
        // The editor drill's proof that a checker that faults costs the
        // Editor nothing: a real fault (a store to an unmapped page, as
        // a parser bug would make), not an orderly exit.
        _ = usys.warn(glog, "mshcheck: faulting on purpose (the drill)");
        @as(*volatile u8, @ptrFromInt(0x18)).* = 1;
    }
    var fba = std.heap.FixedBufferAllocator.init(&arena_mem);
    const problems = mshl.check(fba.allocator(), text) catch |e| switch (e) {
        error.OutOfMemory => return .{ .refused = .out_of_memory },
        else => return .{ .refused = .bad_request },
    };
    const out: [*]proto.Record = @ptrCast(@alignCast(buf + proto.records_at));
    const n = @min(problems.len, proto.max_records);
    for (problems[0..n], 0..) |p, i| {
        var r: proto.Record = .{ .start = @intCast(p.start), .end = @intCast(p.end), .severity = @intFromEnum(p.severity), .len = 0, .msg = undefined };
        var m = @min(p.msg.len, proto.msg_bytes);
        while (m > 0 and m < p.msg.len and p.msg[m] & 0xc0 == 0x80) m -= 1;
        @memcpy(r.msg[0..m], p.msg[0..m]);
        r.len = @intCast(m);
        out[i] = r;
    }
    return .{ .done = .{ .count = n, .more = problems.len > n } };
}

export fn umain(log_h: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    _ = blob_va;
    _ = blob_len;
    glog = log_h;
    fault_drill = arg == 1;
    _ = boot.take(chan_h); // nothing but the channel: it reads what it is handed
    _ = usys.log(glog, "mshcheck: up");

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
                if (q.lang != @intFromEnum(proto.Language.msh)) {
                    fail(chan_h, .unknown_language);
                    continue;
                }
                switch (checkText(c, q.len)) {
                    .done => |d| _ = usys.replyTyped(proto.Resp, chan_h, .{ .checked = .{ .count = d.count, .more = @intFromBool(d.more) } }, 0),
                    .refused => |why| fail(chan_h, why),
                }
            },
        }
    }
}
