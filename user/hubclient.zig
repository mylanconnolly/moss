//! hubclient — a system unit's end of the machine's notice hub
//! (user/noticehub.zig): post a machine notice, withdraw one by its key,
//! read what this end may see. For the sources (the network service,
//! the thermal service, init) and for the `hub-*` commands. The end is
//! the one the unit file gave (`hubpost`), or for init the one it
//! introduced itself by; nothing here names who posts: the hub knows
//! the end.
//!
//! A source never waits for the hub to come back: a post that finds the
//! hub gone says so (`gone`), and the caller decides what that means
//! (init asks for its end again; a service says it once in its log).

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const notice = mosslib.notice;
const hub = mosslib.hub;

pub const End = struct {
    chan: u64 = 0,
    buf: ?[]u8 = null,
    buf_cap: u64 = 0,
    pages: u64 = 4,

    /// The end's buffer, attached to the hub on first use.
    pub fn bufOf(e: *End) ?[]u8 {
        if (e.buf) |b| return b;
        if (e.chan == 0) return null;
        const sh = usys.shmCreate(e.pages);
        if (sh.err != .ok) return null;
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(sh.data[0]);
            return null;
        }
        const ok = switch (usys.callTyped(shared.HubReq, shared.HubResp, e.chan, .attach_buf, sh.data[0])) {
            .ok => |rep| rep == .done,
            .err => false,
        };
        if (!ok) {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            return null;
        }
        e.buf_cap = sh.data[0];
        e.buf = @as([*]u8, @ptrFromInt(m.data[0]))[0 .. e.pages * 4096];
        return e.buf;
    }

    /// Forget the end and its buffer (the hub has gone): the caller may
    /// set a new `chan`.
    pub fn reset(e: *End) void {
        if (e.buf) |b| _ = usys.shmUnmap(@intFromPtr(b.ptr));
        if (e.buf_cap != 0) _ = usys.capDrop(e.buf_cap);
        if (e.chan != 0) _ = usys.capDrop(e.chan);
        e.* = .{ .pages = e.pages };
    }

    pub fn ask(e: *End, req: shared.HubReq) ?shared.HubResp {
        return switch (usys.callTyped(shared.HubReq, shared.HubResp, e.chan, req, 0)) {
            .ok => |r| r,
            .err => null,
        };
    }
};

pub const Posted = union(enum) {
    seq: u64,
    /// The hub refused it, and why (lib/notice.zig `Refusal`).
    refused: notice.Refusal,
    /// No end, or the hub has gone.
    gone,
};

/// Post `spec` for `audience` on `e`.
pub fn post(e: *End, spec: notice.Spec, audience: hub.Audience) Posted {
    const buf = e.bufOf() orelse return .gone;
    const len = notice.encode(spec, buf) orelse return .{ .refused = .too_big };
    const rep = e.ask(.{ .send = .{ .len = len, .audience = @intFromEnum(audience) } }) orelse return .gone;
    return switch (rep) {
        .posted => |p| .{ .seq = p.seq },
        .refused => |r| .{ .refused = std.enums.fromInt(notice.Refusal, r.why) orelse .malformed },
        else => .{ .refused = .malformed },
    };
}

/// Withdraw this end's notice under `key`: how many (0 or 1), or null
/// when the hub has gone.
pub fn withdraw(e: *End, key: []const u8) ?u64 {
    const buf = e.bufOf() orelse return null;
    if (key.len == 0 or key.len > notice.max_key) return 0;
    @memcpy(buf[0..key.len], key);
    const rep = e.ask(.{ .withdraw = .{ .key_len = key.len } }) orelse return null;
    return switch (rep) {
        .done => |d| d.n,
        else => 0,
    };
}

/// What this end may see above `since`, as the hub wrote it (mshl
/// data), valid until the next call on the end; null when gone or
/// refused.
pub fn rows(e: *End, since: u64) ?[]const u8 {
    const buf = e.bufOf() orelse return null;
    return switch (e.ask(.{ .rows = .{ .since = since } }) orelse return null) {
        .data => |d| if (d.len <= buf.len) buf[0..d.len] else null,
        else => null,
    };
}
