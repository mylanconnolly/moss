//! A site's `localStorage` (and a tab's `sessionStorage`), the pure
//! parts: one origin's items in memory, and the log its file is.
//!
//! The page host (user/webstore.zig) owns every `Store` and every file;
//! a page reaches them only through its one channel, by operation, and
//! the host names the origin from its own record of the page's
//! document. This file knows nothing of either: it is the table and the
//! bytes, host-tested.
//!
//! **The table.** The HTML Standard's Storage interface (§12.2.1): a
//! list of key/value pairs whose order is the user agent's but stable
//! while the number of keys does not change. Here it is the order the
//! keys were first set (as Chrome and Firefox show it): `items` holds
//! them densely, an overwrite keeps its place, a removal closes the gap.
//! `index` maps a key to its place, so `getItem`, `setItem` and
//! `removeItem` never scan, and `key(n)` is an array read. The quota
//! counts the UTF-8 bytes of keys and values (`quota`, 5 MiB: what a
//! browser grants an origin, which they count in UTF-16 code units —
//! ASCII text gets the same five million characters here, text outside
//! Latin fewer).
//!
//! **The file.** A log of checksummed records after a header naming
//! the origin:
//!
//!     "MOSSLS1\n"  u16 origin length  origin
//!     record*:     u32 length of op+payload  u32 CRC-32 of op+payload
//!                  u8 op  payload
//!     op 1 set:    u32 key length  key  value
//!     op 2 remove: key
//!     op 3 clear:  (nothing)
//!
//! Replay stops at the first record that is short or whose checksum
//! does not match: a write torn by a crash or a power cut leaves the
//! state of the last whole record, and `Replayed.good` tells the writer
//! where to cut the tail before it appends again. A snapshot is the same
//! format with one `set` per item; the host writes it to a new file and
//! renames it over the old (compaction), so a crash during compaction
//! leaves the old log whole.
const std = @import("std");

/// An origin's bytes of keys and values (UTF-8).
pub const quota: usize = 5 << 20;

pub const magic = "MOSSLS1\n";

pub const Op = enum(u8) { set = 1, remove = 2, clear = 3 };

pub const Error = error{ Quota, OutOfMemory };

pub const Item = struct { key: []u8, value: []u8 };

pub const Store = struct {
    items: std.ArrayListUnmanaged(Item) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Bytes of keys and values held.
    used: usize = 0,
    /// Quota for this store (`quota` unless a test or a caller says).
    limit: usize = quota,

    pub fn deinit(s: *Store, a: std.mem.Allocator) void {
        for (s.items.items) |it| {
            a.free(it.key);
            a.free(it.value);
        }
        s.items.deinit(a);
        s.index.deinit(a);
        s.* = .{ .limit = s.limit };
    }

    pub fn len(s: *const Store) usize {
        return s.items.items.len;
    }

    pub fn get(s: *const Store, key: []const u8) ?[]const u8 {
        const i = s.index.get(key) orelse return null;
        return s.items.items[i].value;
    }

    pub fn keyAt(s: *const Store, n: usize) ?[]const u8 {
        if (n >= s.items.items.len) return null;
        return s.items.items[n].key;
    }

    /// Whether `key` = `value` fits under the quota, counting what the
    /// key holds now as freed.
    pub fn fits(s: *const Store, key: []const u8, value: []const u8) bool {
        const old: usize = if (s.get(key)) |v| key.len + v.len else 0;
        return s.used - old + key.len + value.len <= s.limit;
    }

    /// Set `key` to `value` (copied). The old value, if there was one,
    /// is handed back for the caller to free with `a` (a `storage`
    /// event's `oldValue`); a key first set goes last in the order.
    pub fn set(s: *Store, a: std.mem.Allocator, key: []const u8, value: []const u8) Error!?[]u8 {
        if (!s.fits(key, value)) return error.Quota;
        const v = try a.dupe(u8, value);
        if (s.index.get(key)) |i| {
            const it = &s.items.items[i];
            const old = it.value;
            s.used = s.used - old.len + v.len;
            it.value = v;
            return old;
        }
        errdefer a.free(v);
        const k = try a.dupe(u8, key);
        errdefer a.free(k);
        try s.items.ensureUnusedCapacity(a, 1);
        try s.index.put(a, k, @intCast(s.items.items.len));
        s.items.appendAssumeCapacity(.{ .key = k, .value = v });
        s.used += k.len + v.len;
        return null;
    }

    /// Remove `key`; its old value (the caller's to free), or null.
    pub fn remove(s: *Store, a: std.mem.Allocator, key: []const u8) ?[]u8 {
        const i = s.index.get(key) orelse return null;
        _ = s.index.remove(key);
        const it = s.items.orderedRemove(i);
        // The keys after it moved up one place.
        for (s.items.items[i..], i..) |x, j| s.index.putAssumeCapacity(x.key, @intCast(j));
        s.used -= it.key.len + it.value.len;
        a.free(it.key);
        return it.value;
    }

    pub fn clear(s: *Store, a: std.mem.Allocator) void {
        const limit = s.limit;
        s.deinit(a);
        s.limit = limit;
    }

    /// Apply one logged operation (replay): a set past the quota (a
    /// file written under a larger one) is skipped, not fatal.
    pub fn apply(s: *Store, a: std.mem.Allocator, op: Op, payload: []const u8) error{OutOfMemory}!void {
        switch (op) {
            .set => {
                if (payload.len < 4) return;
                const kl = std.mem.readInt(u32, payload[0..4], .little);
                if (kl > payload.len - 4) return;
                const old = s.set(a, payload[4 .. 4 + kl], payload[4 + kl ..]) catch |e| switch (e) {
                    error.Quota => return,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                if (old) |o| a.free(o);
            },
            .remove => if (s.remove(a, payload)) |o| a.free(o),
            .clear => s.clear(a),
        }
    }
};

// ------------------------------------------------------------ the file

pub fn headerLen(origin: []const u8) usize {
    return magic.len + 2 + origin.len;
}

pub fn writeHeader(out: []u8, origin: []const u8) usize {
    @memcpy(out[0..magic.len], magic);
    std.mem.writeInt(u16, out[magic.len..][0..2], @intCast(origin.len), .little);
    @memcpy(out[magic.len + 2 ..][0..origin.len], origin);
    return headerLen(origin);
}

/// A record's whole length for an op with this payload.
pub fn recordLen(payload_len: usize) usize {
    return 8 + 1 + payload_len;
}

/// A `set` record's length.
pub fn setLen(key: []const u8, value: []const u8) usize {
    return recordLen(4 + key.len + value.len);
}

/// Write a record into `out` (exactly `recordLen` bytes): the op, then
/// the payload's parts in order (a set: the key's length, the key, the
/// value).
pub fn writeRecord(out: []u8, op: Op, parts: []const []const u8) usize {
    var n: usize = 0;
    for (parts) |p| n += p.len;
    std.mem.writeInt(u32, out[0..4], @intCast(n + 1), .little);
    out[8] = @intFromEnum(op);
    var at: usize = 9;
    for (parts) |p| {
        @memcpy(out[at .. at + p.len], p);
        at += p.len;
    }
    std.mem.writeInt(u32, out[4..8], std.hash.Crc32.hash(out[8..at]), .little);
    return at;
}

/// A record's first nine bytes (length, checksum, op) for parts written
/// after it as they are: a 5 MB value goes to the file without a copy.
pub fn recordHead(op: Op, parts: []const []const u8) [9]u8 {
    var h: [9]u8 = undefined;
    var n: usize = 0;
    var crc = std.hash.Crc32.init();
    crc.update(&.{@intFromEnum(op)});
    for (parts) |p| {
        n += p.len;
        crc.update(p);
    }
    std.mem.writeInt(u32, h[0..4], @intCast(n + 1), .little);
    std.mem.writeInt(u32, h[4..8], crc.final(), .little);
    h[8] = @intFromEnum(op);
    return h;
}

pub fn writeSet(out: []u8, key: []const u8, value: []const u8) usize {
    var kl: [4]u8 = undefined;
    std.mem.writeInt(u32, &kl, @intCast(key.len), .little);
    return writeRecord(out, .set, &.{ &kl, key, value });
}

/// The bytes a snapshot of `s` takes (header and one set per item).
pub fn snapshotLen(s: *const Store, origin: []const u8) usize {
    var n = headerLen(origin);
    for (s.items.items) |it| n += setLen(it.key, it.value);
    return n;
}

pub const Replayed = struct {
    /// The file was this origin's log (a file of another origin, one
    /// whose name's hash collided, or no log at all reads as false).
    ours: bool,
    /// Bytes of the file that are whole records: where the next append
    /// goes, past a torn tail.
    good: usize,
    records: usize,
};

/// Replay `bytes` (a whole file) into `s`, which should be empty.
pub fn replay(s: *Store, a: std.mem.Allocator, origin: []const u8, bytes: []const u8) error{OutOfMemory}!Replayed {
    const hl = headerLen(origin);
    if (bytes.len < hl or !std.mem.eql(u8, bytes[0..magic.len], magic)) return .{ .ours = false, .good = 0, .records = 0 };
    const ol = std.mem.readInt(u16, bytes[magic.len..][0..2], .little);
    if (ol != origin.len or !std.mem.eql(u8, bytes[magic.len + 2 .. hl], origin)) return .{ .ours = false, .good = 0, .records = 0 };
    var at = hl;
    var n: usize = 0;
    while (at + 9 <= bytes.len) {
        const l = std.mem.readInt(u32, bytes[at..][0..4], .little);
        if (l == 0 or l > bytes.len - at - 8) break;
        const body = bytes[at + 8 .. at + 8 + l];
        if (std.hash.Crc32.hash(body) != std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little)) break;
        const op = std.enums.fromInt(Op, body[0]) orelse break;
        try s.apply(a, op, body[1..]);
        at += 8 + l;
        n += 1;
    }
    return .{ .ours = true, .good = at, .records = n };
}

// -------------------------------------------------------------- tests

const tst = std.testing;

test "sitestore: order of first setting, overwrite in place, removal closes the gap" {
    const a = tst.allocator;
    var s: Store = .{};
    defer s.deinit(a);
    _ = try s.set(a, "a", "1");
    _ = try s.set(a, "b", "two");
    const old = (try s.set(a, "a", "one")).?;
    defer a.free(old);
    try tst.expectEqualStrings("1", old);
    try tst.expectEqual(@as(usize, 2), s.len());
    try tst.expectEqualStrings("a", s.keyAt(0).?);
    try tst.expectEqualStrings("b", s.keyAt(1).?);
    try tst.expectEqualStrings("one", s.get("a").?);
    _ = try s.set(a, "c", "3");
    a.free(s.remove(a, "a").?);
    try tst.expectEqualStrings("b", s.keyAt(0).?);
    try tst.expectEqualStrings("c", s.keyAt(1).?);
    try tst.expectEqualStrings("3", s.get("c").?);
    try tst.expect(s.keyAt(2) == null);
    try tst.expectEqual(@as(usize, 1 + 3 + 1 + 1), s.used);
    try tst.expect(s.remove(a, "zz") == null);
}

test "sitestore: the quota counts keys and values, and an overwrite frees the old" {
    const a = tst.allocator;
    var s: Store = .{ .limit = 10 };
    defer s.deinit(a);
    _ = try s.set(a, "k", "123456789");
    try tst.expectError(error.Quota, s.set(a, "j", "1"));
    // The same key, a value as long: fits (the old one is freed).
    a.free((try s.set(a, "k", "abcdefghi")).?);
    try tst.expectError(error.Quota, s.set(a, "k", "abcdefghij"));
    s.clear(a);
    try tst.expectEqual(@as(usize, 0), s.used);
    try tst.expectEqual(@as(usize, 10), s.limit);
}

test "sitestore: a store of many keys is found without a scan" {
    const a = tst.allocator;
    var s: Store = .{};
    defer s.deinit(a);
    var kb: [16]u8 = undefined;
    for (0..2000) |i| _ = try s.set(a, try std.fmt.bufPrint(&kb, "k{d}", .{i}), "v");
    a.free(s.remove(a, "k0").?);
    try tst.expectEqualStrings("k1", s.keyAt(0).?);
    try tst.expectEqualStrings("k1999", s.keyAt(1998).?);
    try tst.expectEqualStrings("v", s.get("k1500").?);
}

/// A log of `ops` for the crash sweep: what the file is after each.
fn buildLog(a: std.mem.Allocator, origin: []const u8, ends: *std.ArrayList(usize)) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var hb: [64]u8 = undefined;
    try out.appendSlice(a, hb[0..writeHeader(&hb, origin)]);
    try ends.append(a, out.items.len);
    const steps = [_]struct { op: Op, k: []const u8, v: []const u8 }{
        .{ .op = .set, .k = "a", .v = "1" },
        .{ .op = .set, .k = "b", .v = "two" },
        .{ .op = .set, .k = "a", .v = "uno" },
        .{ .op = .remove, .k = "b", .v = "" },
        .{ .op = .clear, .k = "", .v = "" },
        .{ .op = .set, .k = "c", .v = "three" },
    };
    for (steps) |st| {
        var rb: [64]u8 = undefined;
        const n = switch (st.op) {
            .set => writeSet(&rb, st.k, st.v),
            .remove => writeRecord(&rb, .remove, &.{st.k}),
            .clear => writeRecord(&rb, .clear, &.{}),
        };
        try out.appendSlice(a, rb[0..n]);
        try ends.append(a, out.items.len);
    }
    return out.toOwnedSlice(a);
}

fn render(a: std.mem.Allocator, s: *const Store) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.items.items) |it| {
        try out.appendSlice(a, it.key);
        try out.append(a, '=');
        try out.appendSlice(a, it.value);
        try out.append(a, ';');
    }
    return out.toOwnedSlice(a);
}

test "sitestore: a log torn at every byte replays to the state of its last whole record" {
    const a = tst.allocator;
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(a);
    const log = try buildLog(a, "https://example.test", &ends);
    defer a.free(log);
    // The state after each whole record, from replaying exactly it.
    var states: std.ArrayList([]u8) = .empty;
    defer {
        for (states.items) |x| a.free(x);
        states.deinit(a);
    }
    for (ends.items) |e| {
        var s: Store = .{};
        defer s.deinit(a);
        const r = try replay(&s, a, "https://example.test", log[0..e]);
        try tst.expect(r.ours);
        try tst.expectEqual(e, r.good);
        try states.append(a, try render(a, &s));
    }
    try tst.expectEqualStrings("c=three;", states.items[states.items.len - 1]);
    // Every cut, and every cut with its last byte flipped: the state is
    // that of the last record wholly before the cut.
    for (0..log.len + 1) |cut| {
        for ([_]bool{ false, true }) |flip| {
            if (flip and cut == 0) continue;
            const torn = try a.dupe(u8, log[0..cut]);
            defer a.free(torn);
            if (flip) torn[cut - 1] ^= 0x5a;
            var s: Store = .{};
            defer s.deinit(a);
            const r = try replay(&s, a, "https://example.test", torn);
            var want: usize = 0;
            for (ends.items, 0..) |e, i| if (e <= cut and !(flip and e == cut and i > 0)) {
                want = i;
            };
            if (cut < ends.items[0] or (flip and cut == ends.items[0])) {
                try tst.expect(!r.ours or r.records == 0);
                continue;
            }
            const got = try render(a, &s);
            defer a.free(got);
            try tst.expectEqualStrings(states.items[want], got);
            try tst.expectEqual(ends.items[want], r.good);
        }
    }
}

test "sitestore: another origin's file is not read as ours" {
    const a = tst.allocator;
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(a);
    const log = try buildLog(a, "https://example.test", &ends);
    defer a.free(log);
    var s: Store = .{};
    defer s.deinit(a);
    const r = try replay(&s, a, "https://other.test", log);
    try tst.expect(!r.ours);
    try tst.expectEqual(@as(usize, 0), s.len());
}

test "sitestore: a snapshot replays to the same items in the same order" {
    const a = tst.allocator;
    var s: Store = .{};
    defer s.deinit(a);
    _ = try s.set(a, "z", "last");
    _ = try s.set(a, "a", "first");
    const buf = try a.alloc(u8, snapshotLen(&s, "o"));
    defer a.free(buf);
    var at = writeHeader(buf, "o");
    for (s.items.items) |it| at += writeSet(buf[at..], it.key, it.value);
    try tst.expectEqual(buf.len, at);
    // The streamed head is the head `writeSet` makes.
    var kl: [4]u8 = undefined;
    std.mem.writeInt(u32, &kl, 1, .little);
    const head = recordHead(.set, &.{ &kl, "z", "last" });
    try tst.expectEqualSlices(u8, buf[headerLen("o")..][0..9], &head);
    var t: Store = .{};
    defer t.deinit(a);
    _ = try replay(&t, a, "o", buf);
    try tst.expectEqualStrings("z", t.keyAt(0).?);
    try tst.expectEqualStrings("first", t.get("a").?);
}
