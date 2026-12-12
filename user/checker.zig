//! The Editor's side of the msh checker (`user/mshcheck.zig`): a copy of
//! the text goes out, the problems come back. Authority is the `check`
//! give in the Editor's unit file; without it there is no checking, and
//! the Editor says so rather than parse in its own domain.
const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const proto = shared.check;

pub var authority: u64 = 0;
var chan: u64 = 0;
var va: u64 = 0;
/// The checker's channel died (its domain faulted, or was stopped). Init
/// starts a fresh checker for whoever asks next, on a channel of its
/// own; this Editor's give was to the one that is gone, so its checking
/// stays off until it is started again.
pub var lost = false;

pub const Answer = struct {
    records: []const proto.Record,
    more: bool,
};

pub const Failure = error{ Unavailable, CheckerLost, TooLarge, OutOfMemory, Refused };

fn close() void {
    if (va != 0) _ = usys.shmUnmap(va);
    if (chan != 0) _ = usys.capDrop(chan);
    chan = 0;
    va = 0;
}

fn ready() Failure!void {
    if (chan != 0 and va != 0) return;
    if (lost) return error.CheckerLost;
    if (authority == 0) return error.Unavailable;
    switch (usys.callTypedCap(proto.Req, proto.Resp, authority, .register, 0)) {
        .ok => |ok| {
            if (ok.rep != .registered or ok.cap == 0) return error.Refused;
            chan = ok.cap;
        },
        .err => {
            lost = true;
            return error.CheckerLost;
        },
    }
    errdefer close();
    const sh = usys.shmCreate(proto.buf_pages);
    if (sh.err != .ok) return error.OutOfMemory;
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return error.OutOfMemory;
    va = m.data[0];
    switch (usys.callTyped(proto.Req, proto.Resp, chan, .attach_buf, sh.data[0])) {
        .ok => |rep| if (rep != .ok) return error.Refused,
        .err => {
            lost = true;
            return error.CheckerLost;
        },
    }
}

/// Check `text` as msh. The records are valid until the next call.
pub fn check(text: []const u8) Failure!Answer {
    if (text.len > proto.text_max) return error.TooLarge;
    try ready();
    const buf: [*]u8 = @ptrFromInt(va);
    @memcpy(buf[0..text.len], text);
    switch (usys.callTyped(proto.Req, proto.Resp, chan, .{ .check = .{ .len = text.len, .lang = @intFromEnum(proto.Language.msh) } }, 0)) {
        .ok => |rep| switch (rep) {
            .checked => |c| {
                const recs: [*]const proto.Record = @ptrCast(@alignCast(buf + proto.records_at));
                return .{ .records = recs[0..@min(c.count, proto.max_records)], .more = c.more != 0 };
            },
            .failed => |f| return switch (std.enums.fromInt(proto.Error, f.code) orelse .bad_request) {
                .too_large => error.TooLarge,
                .out_of_memory => error.OutOfMemory,
                else => error.Refused,
            },
            else => return error.Refused,
        },
        .err => {
            close();
            lost = true;
            return error.CheckerLost;
        },
    }
}
