//! The wireless networks a machine joins by itself: the settings file
//! that lists them, and the choice among those in range.
//!
//! The file (`conf/app/wifi.msh` on the system volume, so it is under
//! the volume's encryption and nothing is joined before the volume is
//! opened):
//!
//!   { networks: [
//!     { name: "Home", key: "64 hexadecimal digits" }
//!     { name: "Cafe" }
//!     { name_hex: "c3a9", key: "…" }
//!   ] }
//!
//! `key` is the key the network's passphrase makes with its name
//! (`wpa.pmkFromPassphrase`), not the passphrase: it opens this
//! network and says nothing of where else the passphrase is used. An
//! entry without one is an open network. A name with a byte the
//! file's strings would not carry as written is given in hexadecimal.
//!
//! Who writes it: whoever holds the system settings writable (the
//! owner's shell, `wifi-join` and `wifi-forget`). The network service
//! holds them read-only and is told when to read again.

const std = @import("std");
const mshl = @import("mshl.zig");
const wifista = @import("wifista.zig");

pub const key_len = 32;
pub const max_saved = 16;
/// The file is never longer.
pub const max_text = 4096;

pub const Saved = struct {
    ssid: [32]u8 = @splat(0),
    ssid_len: u8 = 0,
    key: ?[key_len]u8 = null,
    /// Not in the file: the network turned this key down, so it is not
    /// tried again until the list is read again.
    refused: bool = false,

    pub fn name(s: *const Saved) []const u8 {
        return s.ssid[0..s.ssid_len];
    }
};

pub const List = struct {
    items: [max_saved]Saved = @splat(.{}),
    n: usize = 0,

    pub fn slice(l: *List) []Saved {
        return l.items[0..l.n];
    }

    pub fn find(l: *List, ssid: []const u8) ?*Saved {
        for (l.slice()) |*s| if (std.mem.eql(u8, s.name(), ssid)) return s;
        return null;
    }

    /// Add the network or replace its key; false when the list is full.
    pub fn put(l: *List, ssid: []const u8, key: ?[key_len]u8) bool {
        if (ssid.len == 0 or ssid.len > 32) return false;
        const s = l.find(ssid) orelse blk: {
            if (l.n == max_saved) return false;
            l.n += 1;
            break :blk &l.items[l.n - 1];
        };
        s.* = .{ .ssid_len = @intCast(ssid.len), .key = key };
        @memcpy(s.ssid[0..ssid.len], ssid);
        return true;
    }

    /// False when it was not there.
    pub fn remove(l: *List, ssid: []const u8) bool {
        for (l.slice(), 0..) |*s, i| {
            if (!std.mem.eql(u8, s.name(), ssid)) continue;
            std.mem.copyForwards(Saved, l.items[i .. l.n - 1], l.items[i + 1 .. l.n]);
            l.n -= 1;
            l.items[l.n] = .{};
            return true;
        }
        return false;
    }

    /// Forget every key held here.
    pub fn wipe(l: *List) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&l.items));
        l.* = .{};
    }

    /// The saved network to join, of those a scan found: the one heard
    /// loudest that is protected the way its entry says and whose key
    /// has not been turned down.
    pub fn pick(l: *List, nets: []const wifista.Net) ?*Saved {
        var best: ?*Saved = null;
        var best_rssi: i16 = std.math.minInt(i16);
        for (nets) |*n| {
            if (n.ssid_len == 0) continue;
            const s = l.find(n.name()) orelse continue;
            if (s.refused) continue;
            const fits = if (s.key != null) n.security == .wpa2 else n.security == .open;
            if (!fits) continue;
            if (best == null or n.rssi > best_rssi) {
                best = s;
                best_rssi = n.rssi;
            }
        }
        return best;
    }
};

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

/// Read the file's text. An entry that is not well formed is passed
/// over; null when the text is not a record at all.
pub fn parse(text: []const u8, out: *List) ?void {
    out.wipe();
    if (text.len == 0) return;
    var scratch: [32 << 10]u8 = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    var ctx: u8 = 0;
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&ctx), .call = noHost });
    const v = it.parseData(text) catch return null;
    if (v != .record) return null;
    const list = v.record.get("networks") orelse return;
    if (list != .list) return null;
    for (list.list) |item| {
        if (item != .record) continue;
        var ssid: [32]u8 = undefined;
        var ssid_len: usize = 0;
        if (item.record.get("name")) |nv| {
            if (nv != .str or nv.str.len == 0 or nv.str.len > 32) continue;
            ssid_len = nv.str.len;
            @memcpy(ssid[0..ssid_len], nv.str);
        } else if (item.record.get("name_hex")) |nv| {
            if (nv != .str or nv.str.len == 0 or nv.str.len > 64 or nv.str.len % 2 != 0) continue;
            ssid_len = nv.str.len / 2;
            _ = std.fmt.hexToBytes(ssid[0..ssid_len], nv.str) catch continue;
        } else continue;
        var key: ?[key_len]u8 = null;
        if (item.record.get("key")) |kv| {
            if (kv != .str or kv.str.len != key_len * 2) continue;
            var k: [key_len]u8 = undefined;
            _ = std.fmt.hexToBytes(&k, kv.str) catch continue;
            key = k;
        }
        _ = out.put(ssid[0..ssid_len], key);
    }
}

/// Whether a name can stand in the file as a quoted string as it is.
fn plain(name: []const u8) bool {
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == ' ' or c == '-' or c == '_' or c == '.' or c == '+' or c == '@' or c == '\'';
        if (!ok) return false;
    }
    return true;
}

/// The file's text for a list, in `out`; null when it does not fit.
pub fn format(l: *List, out: []u8) ?[]const u8 {
    var w = std.Io.Writer.fixed(out);
    w.writeAll("# The wireless networks this machine joins by itself (`wifi-join`\n" ++
        "# adds one, `wifi-forget` takes one away). `key` is the key a\n" ++
        "# network's passphrase makes, not the passphrase.\n{ networks: [\n") catch return null;
    for (l.slice()) |*s| {
        if (plain(s.name())) {
            w.print("  {{ name: \"{s}\"", .{s.name()}) catch return null;
        } else {
            w.print("  {{ name_hex: \"{x}\"", .{s.name()}) catch return null;
        }
        if (s.key) |*k| w.print(", key: \"{x}\"", .{k}) catch return null;
        w.writeAll(" }\n") catch return null;
    }
    w.writeAll("] }\n") catch return null;
    return w.buffered();
}

const testing = std.testing;

test "the saved networks: written, read back, changed" {
    var l: List = .{};
    const k1: [key_len]u8 = @splat(0xa5);
    var k2: [key_len]u8 = undefined;
    for (&k2, 0..) |*b, i| b.* = @intCast(i);
    try testing.expect(l.put("Home", k1));
    try testing.expect(l.put("Cafe + Bar", null));
    try testing.expect(l.put("caf\xc3\xa9 \"x\"", k2));
    var text: [max_text]u8 = undefined;
    const t = format(&l, &text).?;
    try testing.expect(std.mem.indexOf(u8, t, "name_hex: \"636166c3a9202278") != null);

    var back: List = .{};
    try testing.expect(parse(t, &back) != null);
    try testing.expectEqual(@as(usize, 3), back.n);
    try testing.expectEqualSlices(u8, &k1, &back.find("Home").?.key.?);
    try testing.expect(back.find("Cafe + Bar").?.key == null);
    try testing.expectEqualSlices(u8, &k2, &back.find("caf\xc3\xa9 \"x\"").?.key.?);

    // A new key for a name replaces the old; a name taken away is gone.
    try testing.expect(back.put("Home", k2));
    try testing.expectEqual(@as(usize, 3), back.n);
    try testing.expectEqualSlices(u8, &k2, &back.find("Home").?.key.?);
    try testing.expect(back.remove("Cafe + Bar"));
    try testing.expect(!back.remove("Cafe + Bar"));
    try testing.expectEqual(@as(usize, 2), back.n);
    try testing.expect(back.find("caf\xc3\xa9 \"x\"") != null);

    // The list is full at its size, and says so.
    var full: List = .{};
    var name: [8]u8 = undefined;
    for (0..max_saved) |i| try testing.expect(full.put(std.fmt.bufPrint(&name, "n{d}", .{i}) catch unreachable, k1));
    try testing.expect(!full.put("one more", null));
    try testing.expect(format(&full, &text) != null);
}

test "the saved networks: a file that is not one, and entries that are not whole" {
    var l: List = .{};
    try testing.expect(parse("", &l) != null);
    try testing.expectEqual(@as(usize, 0), l.n);
    try testing.expect(parse("[1, 2]", &l) == null);
    try testing.expect(parse("{ networks: 4 }", &l) == null);
    try testing.expect(parse("{ other: 1 }", &l) != null);
    try testing.expectEqual(@as(usize, 0), l.n);
    // A short key, a key that is not hexadecimal, no name: each passed over.
    try testing.expect(parse(
        \\{ networks: [
        \\  { name: "short", key: "abcd" }
        \\  { name: "nothex", key: "zz00000000000000000000000000000000000000000000000000000000000000" }
        \\  { key: "0000000000000000000000000000000000000000000000000000000000000000" }
        \\  { name: "good" }
        \\] }
    , &l) != null);
    try testing.expectEqual(@as(usize, 1), l.n);
    try testing.expectEqualStrings("good", l.items[0].name());
}

fn heard(name: []const u8, rssi: i16, security: wifista.Security) wifista.Net {
    var n: wifista.Net = .{ .ssid_len = @intCast(name.len), .rssi = rssi, .security = security };
    @memcpy(n.ssid[0..name.len], name);
    return n;
}

test "the saved networks: which one to join" {
    var l: List = .{};
    const k: [key_len]u8 = @splat(1);
    _ = l.put("Home", k);
    _ = l.put("Open", null);
    _ = l.put("Far", k);

    // The loudest saved one; an unknown louder one is nothing to it.
    const nets = [_]wifista.Net{ heard("Stranger", -20, .open), heard("Far", -80, .wpa2), heard("Home", -50, .wpa2), heard("Home", -60, .wpa2), heard("Open", -70, .open) };
    try testing.expectEqualStrings("Home", l.pick(&nets).?.name());
    try testing.expect(l.pick(&.{}) == null);
    try testing.expect(l.pick(nets[0..1]) == null);

    // A network of a saved name protected another way is not it: a
    // saved open network that now asks for a key, a protected one
    // that now stands open (anyone can stand one up under the name).
    const changed = [_]wifista.Net{ heard("Home", -30, .open), heard("Open", -30, .wpa2), heard("Far", -30, .other) };
    try testing.expect(l.pick(&changed) == null);

    // One whose key was turned down is passed over for the next.
    l.find("Home").?.refused = true;
    try testing.expectEqualStrings("Open", l.pick(&nets).?.name());
}
