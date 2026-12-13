//! The boot handshake every program starts with: serve the boot channel
//! until `go`, collecting capabilities by tag, secret bytes, and
//! argument text (shared.BootReq). Whoever spawned us holds the caps and
//! decides what we get; we only learn what each one is FOR.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");

pub const max_secret = 256;
/// The most argument text a program is handed (`arg_text`): a path and
/// the words after it.
pub const max_arg = 1024;
pub const max_data = 2048;
/// Device caps are filed by DeviceKind value, which is sparse (gpu=16,
/// input=18), so the array is indexed up to the highest kind.
pub const max_device_kinds = shared.device_kind_count;
/// How many caps of one tag (or devices of one kind) a program can be
/// handed: the cap message's `kind` word is the index for ordinary
/// tags; devices are filed by kind and take the next free index.
pub const max_index = 8;
pub const max_debug_units = 8;
pub const max_try_units = 2;

pub const Setup = struct {
    caps: [shared.cap_tag_count][max_index]u64 = @splat(@splat(0)),
    /// Device caps filed by kind (a program may be handed several).
    devices: [max_device_kinds][max_index]u64 = @splat(@splat(0)),
    buf_va: u64 = 0, // the `buf` cap, mapped
    buf_pages: u64 = 0,
    secret_buf: [max_secret]u8 = @splat(0),
    secret_len: usize = 0,
    data_buf: [max_data]u8 = @splat(0),
    data_len: usize = 0,
    arg_buf: [max_arg]u8 = @splat(0),
    /// The argument path is one a user named in the caller's view.
    arg_in_view: bool = false,
    /// The partition the boot named as the system's, if it named one.
    root_part: ?[16]u8 = null,
    /// ... and that the boot is unattended.
    unattended: bool = false,
    /// ... and that its arguments are for this boot only.
    once: bool = false,
    /// To init: the boot said `quiet`, and the names it gave `debug=`.
    quiet: bool = false,
    debug_units: [max_debug_units][24]u8 = @splat(@splat(0)),
    n_debug_units: usize = 0,
    /// To init: the names the boot gave `try=` (a trial for this boot).
    try_units: [max_try_units][24]u8 = @splat(@splat(0)),
    n_try_units: usize = 0,
    /// To init: the display the boot chose (`display=NAME`), or empty.
    display_choice: [24]u8 = @splat(0),
    arg_len: usize = 0,

    pub fn cap(s: *const Setup, tag: shared.CapTag) u64 {
        return s.caps[@intFromEnum(tag)][0];
    }

    /// The i-th cap of a tag (a program handed two consoles, say).
    pub fn capAt(s: *const Setup, tag: shared.CapTag, i: usize) u64 {
        return if (i < max_index) s.caps[@intFromEnum(tag)][i] else 0;
    }

    pub fn has(s: *const Setup, tag: shared.CapTag) bool {
        return s.cap(tag) != 0;
    }

    /// A file given under a tag (`{ tag: cert, file: tls/server.pem }`):
    /// a shared buffer holding a u64 length then the bytes, mapped here
    /// and left mapped — the slice is the program's for good. Null when
    /// nothing was given under the tag or the buffer is malformed.
    pub fn file(s: *const Setup, tag: shared.CapTag) ?[]const u8 {
        const h = s.cap(tag);
        if (h == 0) return null;
        const m = usys.shmMap(h);
        if (m.err != .ok) return null;
        const base: [*]const u8 = @ptrFromInt(m.data[0]);
        const len = std.mem.readInt(u64, base[0..8], .little);
        if (8 + len > m.data[1] * 4096) return null;
        return base[8 .. 8 + len];
    }

    pub fn device(s: *const Setup, kind: shared.DeviceKind) u64 {
        return s.devices[@intFromEnum(kind)][0];
    }

    pub fn deviceAt(s: *const Setup, kind: shared.DeviceKind, i: usize) u64 {
        return if (i < max_index) s.devices[@intFromEnum(kind)][i] else 0;
    }

    /// The path argument: the first word of the argument text.
    pub fn arg(s: *const Setup) []const u8 {
        const all = s.arg_buf[0..s.arg_len];
        return all[0 .. std.mem.indexOfScalar(u8, all, 0) orelse all.len];
    }

    /// The words after the path, NUL-separated (empty for none).
    pub fn argWords(s: *const Setup) []const u8 {
        const all = s.arg_buf[0..s.arg_len];
        const at = std.mem.indexOfScalar(u8, all, 0) orelse return "";
        return all[at + 1 ..];
    }

    pub fn secret(s: *const Setup) []const u8 {
        return s.secret_buf[0..s.secret_len];
    }

    pub fn data(s: *const Setup) []const u8 {
        return s.data_buf[0..s.data_len];
    }

    /// Wipe the secret once it has been used.
    pub fn wipeSecret(s: *Setup) void {
        @memset(&s.secret_buf, 0);
        s.secret_len = 0;
    }
};

/// Take the whole setup. Exits loudly on a protocol violation: a program
/// that cannot even be handed its world should not run.
pub fn take(chan_h: u64) Setup {
    return takeExport(chan_h, 0);
}
/// Return a service-owned control endpoint only to the boot supervisor.
pub fn takeExport(chan_h: u64, exported: u64) Setup {
    var s: Setup = .{};
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err != .ok) usys.exit(200);
        const req = shared.decodeMsg(shared.BootReq, r.data) orelse {
            _ = usys.replyTyped(shared.BootResp, chan_h, .refused, 0);
            continue;
        };
        var ok = true;
        switch (req) {
            .cap => |c| {
                if (c.tag < shared.cap_tag_count and r.cap != 0) {
                    if (c.tag == @intFromEnum(shared.CapTag.device)) {
                        // Filed by kind, in arrival order.
                        if (c.kind < max_device_kinds) {
                            var i: usize = 0;
                            while (i < max_index and s.devices[c.kind][i] != 0) i += 1;
                            if (i < max_index) s.devices[c.kind][i] = r.cap else ok = false;
                        } else ok = false;
                        s.caps[c.tag][0] = r.cap;
                    } else if (c.kind < max_index) {
                        s.caps[c.tag][c.kind] = r.cap;
                    } else ok = false;
                    if (c.tag == @intFromEnum(shared.CapTag.buf)) {
                        const m = usys.shmMap(r.cap);
                        if (m.err == .ok) {
                            s.buf_va = m.data[0];
                            s.buf_pages = m.data[1];
                        } else ok = false;
                    }
                } else ok = false;
            },
            .secret => |sec| {
                if (s.buf_va == 0 or sec.len > max_secret or sec.off + sec.len > 4096) {
                    ok = false;
                } else {
                    const src: [*]volatile u8 = @ptrFromInt(s.buf_va + sec.off);
                    for (0..sec.len) |i| {
                        s.secret_buf[i] = src[i];
                        src[i] = 0; // the secret now lives only here
                    }
                    s.secret_len = sec.len;
                }
            },
            .data => |dat| {
                if (s.buf_va == 0 or dat.len > max_data or dat.off + dat.len > s.buf_pages * 4096) {
                    ok = false;
                } else {
                    const src: [*]const volatile u8 = @ptrFromInt(s.buf_va + dat.off);
                    for (0..dat.len) |i| s.data_buf[i] = src[i];
                    s.data_len = dat.len;
                }
            },
            .arg => |a| {
                const text = shared.wordsToStr(s.arg_buf[0..24], .{ a.a, a.b, a.c });
                s.arg_len = text.len;
            },
            .arg_text => |a| {
                ok = false;
                if (r.cap != 0) {
                    if (a.len <= max_arg) {
                        const m = usys.shmMap(r.cap);
                        if (m.err == .ok) {
                            if (a.len <= m.data[1] * 4096) {
                                const src: [*]const volatile u8 = @ptrFromInt(m.data[0]);
                                for (0..a.len) |i| s.arg_buf[i] = src[i];
                                s.arg_len = a.len;
                                s.arg_in_view = a.flags & 1 != 0;
                                ok = true;
                            }
                            _ = usys.shmUnmap(m.data[0]);
                        }
                    }
                    _ = usys.capDrop(r.cap);
                }
            },
            .go => {
                _ = usys.replyTyped(shared.BootResp, chan_h, .ok, exported);
                return s;
            },
            .root_part => |p| {
                var id: [16]u8 = undefined;
                @import("std").mem.writeInt(u64, id[0..8], p.lo, .little);
                @import("std").mem.writeInt(u64, id[8..16], p.hi, .little);
                s.root_part = id;
                s.unattended = p.flags & 1 != 0;
                s.once = p.flags & 2 != 0;
            },
            .log_level => |l| {
                // Ours from here on, and for init what its units get
                // unless the boot named them.
                usys.log_level = @import("std").enums.fromInt(shared.LogLevel, l.level) orelse .info;
                s.quiet = usys.log_level == .warn;
            },
            .debug_unit => |u| {
                if (s.n_debug_units < max_debug_units) {
                    _ = shared.wordsToStr(&s.debug_units[s.n_debug_units], .{ u.a, u.b, u.c });
                    s.n_debug_units += 1;
                } else ok = false;
            },
            .try_unit => |u| {
                if (s.n_try_units < max_try_units) {
                    _ = shared.wordsToStr(&s.try_units[s.n_try_units], .{ u.a, u.b, u.c });
                    s.n_try_units += 1;
                } else ok = false;
            },
            .display_choice => |u| {
                _ = shared.wordsToStr(&s.display_choice, .{ u.a, u.b, u.c });
            },
        }
        _ = usys.replyTyped(shared.BootResp, chan_h, if (ok) .ok else .refused, 0);
    }
}

/// The spawner's side: hand a cap (tag) or `go` and wait for the ack.
pub fn give(boot_chan: u64, req: shared.BootReq, cap: u64) bool {
    return switch (usys.callTyped(shared.BootReq, shared.BootResp, boot_chan, req, cap)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
}

/// Hand over argument text: in the `arg` message when it fits (24 bytes,
/// one word, not a user's path), else in a buffer of its own
/// (`arg_text`). False when it is longer than max_arg — the caller says
/// so; nothing is cut short.
pub fn giveArg(boot_chan: u64, text: []const u8, in_view: bool) bool {
    if (text.len <= 24 and !in_view and std.mem.indexOfScalar(u8, text, 0) == null) {
        const w = shared.strToWords(text);
        return give(boot_chan, .{ .arg = .{ .a = w[0], .b = w[1], .c = w[2] } }, 0);
    }
    if (text.len > max_arg) return false;
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return false;
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return false;
    const dst: [*]u8 = @ptrFromInt(m.data[0]);
    @memcpy(dst[0..text.len], text);
    _ = usys.shmUnmap(m.data[0]);
    return give(boot_chan, .{ .arg_text = .{ .len = text.len, .flags = @intFromBool(in_view) } }, sh.data[0]);
}

pub fn giveCap(boot_chan: u64, tag: shared.CapTag, cap: u64) bool {
    return give(boot_chan, .{ .cap = .{ .tag = @intFromEnum(tag), .kind = 0 } }, cap);
}

/// A network view of its own, drawn from `net` (a copy of that view's
/// reach, no wider): what a holder of the network hands on, never the
/// view itself. A view has one buffer and one set of sockets; two
/// programs on one view send each other's bytes (DESIGN, "One view,
/// one holder"). Null when the service would not.
pub fn netDerive(net: u64) ?u64 {
    return switch (usys.callTypedCap(shared.NetReq, shared.NetResp, net, .{ .derive = .{ .ip_hi = 0, .ip_lo = 0, .port = 0 } }, 0)) {
        .ok => |ok| if (ok.rep == .ok and ok.cap != 0) ok.cap else blk: {
            if (ok.cap != 0) _ = usys.capDrop(ok.cap);
            break :blk null;
        },
        .err => null,
    };
}

/// Hand over the i-th cap of a tag.
pub fn giveCapAt(boot_chan: u64, tag: shared.CapTag, i: u64, cap: u64) bool {
    return give(boot_chan, .{ .cap = .{ .tag = @intFromEnum(tag), .kind = i } }, cap);
}

/// Hand over a device cap, filed under its kind.
pub fn giveDevice(boot_chan: u64, cap: u64, kind: u64) bool {
    return give(boot_chan, .{ .cap = .{ .tag = @intFromEnum(shared.CapTag.device), .kind = kind } }, cap);
}
