//! The kept ring: the kernel's log, framed, in memory a warm reset does
//! not clear, so the next boot can recover what the last one wrote,
//! a panic's own lines among them. The kernel only ever appends here,
//! in its own memory; it never writes a disk. The log keeper reads the
//! previous boot's records under `introspect` and keeps the ones it had
//! not kept.
//!
//! Everything in the region at boot is untrusted input: whatever was
//! there before (a previous moss, another system, firmware's scribbles,
//! a torn write). `pick` and `Walk` bound every read; the host tests
//! feed them garbage.
//!
//! The region is two halves. Each boot writes the half the previous
//! boot did not, so the previous ring stays where it is until it is
//! released (zeroed) or the boot after this one takes its half.
//!
//!   half: | Header (64 bytes) | ring bytes (half_size - 64) |
//!   record: | len u16 | sum u16 | pos u64 | len bytes of text |
//!
//! `pos` is the line's place in the kernel's live log: the count of
//! bytes the log had written before it, monotonic from boot. With the
//! boot's `nonce` it names a line: what a reader resumes from.
//!
//! Update order (a stop at any instruction leaves a valid prefix): to
//! append, first move `tail` past the oldest records the new one
//! overwrites, then write the record's bytes, then move `head`. A stop
//! before `head` moves leaves the record unwritten as far as a reader
//! is concerned; one after `tail` moved leaves fewer old records. Both
//! are prefixes of what was kept. `head` and `tail` are 8-byte aligned
//! stores of a 64-bit word: atomic on every port.

const std = @import("std");

pub const magic: u64 = 0x474e_4952_5353_4f4d; // "MOSSRING", little-endian
pub const version: u32 = 1;
pub const half_size: usize = 128 << 10;
pub const header_size: usize = 64;
pub const ring_size: usize = half_size - header_size;
pub const region_size: usize = 2 * half_size;
pub const record_head: usize = 12;
/// A line longer than this is cut (the kernel's are at most 1 KB).
pub const max_text: usize = 2048;

pub const Flags = struct {
    /// The boot ended in a panic, `panic_s` seconds after it began.
    pub const panicked: u32 = 1;
    /// The boot asked to be reset or powered off: it stopped cleanly.
    pub const clean_stop: u32 = 2;
};

pub const Header = extern struct {
    magic: u64,
    version: u32,
    size: u32,
    nonce: u64,
    /// One more than the previous boot's: which half is the newest.
    gen: u64,
    flags: u32,
    /// Seconds after boot the panic came (with `Flags.panicked`).
    panic_s: u32,
    tail: u64,
    head: u64,
    /// A check over magic, version, size, nonce and gen (the fields that
    /// do not change while the boot runs).
    hsum: u32,
    _pad: [4]u8 = .{ 0, 0, 0, 0 },

    pub fn sumOf(h: *const volatile Header) u32 {
        var s: u32 = 0x9e37_79b9;
        for ([_]u64{ h.magic, h.version, h.size, h.nonce, h.gen }) |w| {
            s = (s ^ @as(u32, @truncate(w))) *% 0x0100_0193;
            s = (s ^ @as(u32, @truncate(w >> 32))) *% 0x0100_0193;
        }
        return s;
    }
};

comptime {
    std.debug.assert(@sizeOf(Header) == header_size);
}

/// The 16-bit check of a record: a Fletcher sum over its length, its
/// position and its text.
pub fn recordSum(len: u16, pos: u64, text_bytes: []const u8) u16 {
    var a: u32 = 0;
    var b: u32 = 0;
    const lb = [2]u8{ @truncate(len), @truncate(len >> 8) };
    for (lb) |c| {
        a = (a + c) % 255;
        b = (b + a) % 255;
    }
    var pb: [8]u8 = undefined;
    std.mem.writeInt(u64, &pb, pos, .little);
    for (pb) |c| {
        a = (a + c) % 255;
        b = (b + a) % 255;
    }
    for (text_bytes) |c| {
        a = (a + c) % 255;
        b = (b + a) % 255;
    }
    return @intCast((b << 8) | a);
}

/// One half, as the writer holds it.
pub const Half = struct {
    h: *volatile Header,
    ring: []u8,

    pub fn of(half: []u8) Half {
        return .{ .h = @ptrCast(@alignCast(half.ptr)), .ring = half[header_size..] };
    }

    pub fn begin(self: Half, nonce: u64, gen: u64) void {
        self.h.magic = 0;
        self.h.version = version;
        self.h.size = @intCast(self.ring.len);
        self.h.nonce = nonce;
        self.h.gen = gen;
        self.h.flags = 0;
        self.h.panic_s = 0;
        self.h.tail = 0;
        self.h.head = 0;
        self.h.hsum = Header.sumOf(self.h);
        self.h.magic = magic; // last: a half begun halfway is no half
        self.h.hsum = Header.sumOf(self.h);
    }

    fn put(self: Half, at: u64, bytes: []const u8) void {
        const n = self.ring.len;
        for (bytes, 0..) |c, i| self.ring[@intCast((at +% i) % n)] = c;
    }

    fn get(ring: []const u8, at: u64, out: []u8) void {
        const n = ring.len;
        for (out, 0..) |*c, i| c.* = ring[@intCast((at +% i) % n)];
    }

    /// Append one line (no newline). Cheap: a sum over the line and a
    /// copy; no allocation, no lock of its own (the log's lock is held).
    pub fn append(self: Half, pos: u64, line: []const u8) void {
        const text = line[0..@min(line.len, max_text)];
        const need: u64 = record_head + text.len;
        if (need > self.ring.len) return;
        var tail = self.h.tail;
        const head = self.h.head;
        // Make room: the oldest records go whole.
        while (head + need - tail > self.ring.len) {
            var lb: [2]u8 = undefined;
            get(self.ring, tail, &lb);
            const len = std.mem.readInt(u16, &lb, .little);
            tail += record_head + len;
        }
        if (tail != self.h.tail) self.h.tail = tail;
        var rh: [record_head]u8 = undefined;
        std.mem.writeInt(u16, rh[0..2], @intCast(text.len), .little);
        std.mem.writeInt(u16, rh[2..4], recordSum(@intCast(text.len), pos, text), .little);
        std.mem.writeInt(u64, rh[4..12], pos, .little);
        self.put(head, &rh);
        self.put(head + record_head, text);
        self.h.head = head + need;
    }
};

/// What the region held at boot.
pub const Found = struct {
    half: u1,
    nonce: u64,
    gen: u64,
    flags: u32,
    panic_s: u32,
};

pub const Absent = enum { magic, checksum, version, bounds };

pub const Pick = struct {
    /// The newest valid half, when there is one.
    found: ?Found,
    /// Why neither half was taken, the worse of the two (for the line).
    why: Absent,
};

fn validHeader(half: []const u8) ?Absent {
    const h: *align(1) const Header = @ptrCast(half.ptr);
    if (h.magic != magic) return .magic;
    var copy: Header = undefined;
    @memcpy(std.mem.asBytes(&copy), half[0..header_size]);
    if (Header.sumOf(&copy) != copy.hsum) return .checksum;
    if (copy.version != version) return .version;
    if (copy.size != half.len - header_size) return .bounds;
    if (copy.head < copy.tail or copy.head - copy.tail > copy.size) return .bounds;
    return null;
}

/// Which half the previous boot wrote, if either is whole.
pub fn pick(region: []const u8) Pick {
    if (region.len != region_size) return .{ .found = null, .why = .bounds };
    var best: ?Found = null;
    var why: Absent = .magic;
    for (0..2) |i| {
        const half = region[i * half_size ..][0..half_size];
        if (validHeader(half)) |w| {
            if (@intFromEnum(w) > @intFromEnum(why)) why = w;
            continue;
        }
        const h: *align(1) const Header = @ptrCast(half.ptr);
        if (best == null or h.gen > best.?.gen) best = .{ .half = @intCast(i), .nonce = h.nonce, .gen = h.gen, .flags = h.flags, .panic_s = h.panic_s };
    }
    return .{ .found = best, .why = why };
}

/// The records of a valid half, oldest first. Stops at the first record
/// that does not check (`torn_at` then says where, as an offset from
/// the oldest record): what comes before it is a valid prefix.
pub const Walk = struct {
    ring: []const u8,
    at: u64,
    head: u64,
    start: u64,
    torn_at: ?u64 = null,
    records: u64 = 0,
    bytes: u64 = 0,
    buf: [max_text]u8 = undefined,

    pub fn init(half: []const u8) Walk {
        var copy: Header = undefined;
        @memcpy(std.mem.asBytes(&copy), half[0..header_size]);
        return .{ .ring = half[header_size..], .at = copy.tail, .head = copy.head, .start = copy.tail };
    }

    pub const Rec = struct { pos: u64, text: []const u8 };

    pub fn next(w: *Walk) ?Rec {
        if (w.torn_at != null or w.at >= w.head) return null;
        if (w.head - w.at < record_head) return w.torn();
        var rh: [record_head]u8 = undefined;
        Half.get(w.ring, w.at, &rh);
        const len = std.mem.readInt(u16, rh[0..2], .little);
        const sum = std.mem.readInt(u16, rh[2..4], .little);
        const pos = std.mem.readInt(u64, rh[4..12], .little);
        if (len > max_text or w.head - w.at - record_head < len) return w.torn();
        const text = w.buf[0..len];
        Half.get(w.ring, w.at + record_head, text);
        if (recordSum(len, pos, text) != sum) return w.torn();
        w.at += record_head + len;
        w.records += 1;
        w.bytes += len + 1;
        return .{ .pos = pos, .text = text };
    }

    fn torn(w: *Walk) ?Rec {
        w.torn_at = w.at - w.start;
        return null;
    }
};

/// What a panic with `panic=reset` does when the boot before this one
/// also panicked soon after it began: halt, so a machine that panics
/// early every boot does not reset forever. `guard_s` is how soon.
pub const guard_s: u32 = 60;

pub fn resetAllowed(prev: ?Found) bool {
    const p = prev orelse return true;
    if (p.flags & Flags.panicked == 0) return true;
    return p.panic_s >= guard_s;
}

/// The information `log_read` answers with its `info` selector.
pub const Info = extern struct {
    /// 0 none, 1 found, 2 not kept on this machine.
    state: u32,
    /// With state 0: why (an `Absent`).
    why: u32,
    prev_nonce: u64,
    prev_gen: u64,
    prev_flags: u32,
    prev_panic_s: u32,
    prev_records: u64,
    prev_bytes: u64,
    /// Where the records stopped checking, or all ones when they did not.
    prev_torn_at: u64,
    nonce: u64,
    gen: u64,
};

// ------------------------------------------------------------ tests
const testing = std.testing;

fn freshRegion(a: std.mem.Allocator) ![]u8 {
    const r = try a.alignedAlloc(u8, .@"8", region_size);
    @memset(r, 0);
    return r;
}

test "a half written and read back, round the ring" {
    const a = testing.allocator;
    const r = try freshRegion(a);
    defer a.free(r);
    const w = Half.of(r[half_size..]);
    w.begin(0x1234, 7);
    var pos: u64 = 0;
    var line_buf: [200]u8 = undefined;
    var i: u64 = 0;
    while (i < 5000) : (i += 1) {
        const line = std.fmt.bufPrint(&line_buf, "line {d} {s}", .{ i, "x" ** 40 }) catch unreachable;
        w.append(pos, line);
        pos += line.len + 1;
    }
    const p = pick(r);
    try testing.expect(p.found != null);
    try testing.expectEqual(@as(u1, 1), p.found.?.half);
    try testing.expectEqual(@as(u64, 0x1234), p.found.?.nonce);
    var walk = Walk.init(r[half_size..][0..half_size]);
    var last: ?u64 = null;
    var n: u64 = 0;
    var last_text: [200]u8 = undefined;
    var last_len: usize = 0;
    while (walk.next()) |rec| {
        if (last) |l| try testing.expect(rec.pos > l);
        last = rec.pos;
        n += 1;
        @memcpy(last_text[0..rec.text.len], rec.text);
        last_len = rec.text.len;
    }
    try testing.expect(walk.torn_at == null);
    try testing.expect(n > 1000 and n < 5000);
    try testing.expectEqualStrings("line 4999 " ++ "x" ** 40, last_text[0..last_len]);
}

test "the newest half is the previous boot's" {
    const a = testing.allocator;
    const r = try freshRegion(a);
    defer a.free(r);
    Half.of(r[0..half_size]).begin(1, 5);
    Half.of(r[half_size..]).begin(2, 6);
    try testing.expectEqual(@as(u1, 1), pick(r).found.?.half);
    Half.of(r[0..half_size]).begin(3, 7);
    try testing.expectEqual(@as(u1, 0), pick(r).found.?.half);
}

test "nothing there, or a header that is not one" {
    const a = testing.allocator;
    const r = try freshRegion(a);
    defer a.free(r);
    try testing.expect(pick(r).found == null);
    try testing.expectEqual(Absent.magic, pick(r).why);
    const w = Half.of(r[0..half_size]);
    w.begin(1, 1);
    w.h.gen = 99; // changed after its check was made
    try testing.expectEqual(Absent.checksum, pick(r).why);
    w.begin(1, 1);
    w.h.head = w.h.tail + ring_size + 1;
    try testing.expectEqual(Absent.bounds, pick(r).why);
    w.begin(1, 1);
    w.h.version = 9;
    w.h.hsum = Header.sumOf(w.h);
    try testing.expectEqual(Absent.version, pick(r).why);
    try testing.expect(pick(r[0..100]).found == null);
}

test "a torn last record, torn at every byte, leaves the prefix" {
    const a = testing.allocator;
    const r = try freshRegion(a);
    defer a.free(r);
    const w = Half.of(r[0..half_size]);
    w.begin(5, 1);
    w.append(0, "first line");
    w.append(11, "second line");
    const good_head = w.h.head;
    const before = try a.dupe(u8, r);
    defer a.free(before);
    const last = "the last line, torn";
    // The writer stopped after writing `k` of the last record's bytes,
    // with head moved (the worst case: as if the store reached memory
    // before the bytes did).
    const total = record_head + last.len;
    for (0..total) |k| {
        @memcpy(r, before);
        w.append(23, last);
        // Undo the bytes past k: they never reached memory.
        const ring = r[header_size..half_size];
        for (k..total) |i| ring[@intCast((good_head + i) % ring.len)] = 0xa5;
        var walk = Walk.init(r[0..half_size]);
        var n: u64 = 0;
        while (walk.next()) |_| n += 1;
        try testing.expectEqual(@as(u64, 2), n);
        try testing.expect(walk.torn_at != null);
    }
}

test "garbage, a head outside, a length past the end: never out of bounds" {
    const a = testing.allocator;
    const r = try freshRegion(a);
    defer a.free(r);
    var prng = std.Random.DefaultPrng.init(0x6d6f7373);
    const rand = prng.random();
    for (0..400) |round| {
        rand.bytes(r);
        // Half the time a believable header over random records.
        if (round % 2 == 0) {
            const w = Half.of(r[(round / 2 % 2) * half_size ..][0..half_size]);
            const nonce = rand.int(u64);
            w.h.magic = magic;
            w.h.version = version;
            w.h.size = @intCast(ring_size);
            w.h.nonce = nonce;
            w.h.gen = rand.int(u64);
            w.h.tail = rand.int(u32);
            w.h.head = w.h.tail + rand.uintLessThan(u64, ring_size + 1);
            w.h.hsum = Header.sumOf(w.h);
        }
        const p = pick(r);
        if (p.found) |f| {
            var walk = Walk.init(r[@as(usize, f.half) * half_size ..][0..half_size]);
            var n: usize = 0;
            while (walk.next()) |rec| {
                try testing.expect(rec.text.len <= max_text);
                n += 1;
                if (n > ring_size) return error.TestUnexpectedResult;
            }
        }
    }
    // A truncated region is refused whole.
    try testing.expect(pick(r[0 .. region_size - 1]).found == null);
}

test "panic=reset halts after a boot that panicked early" {
    try testing.expect(resetAllowed(null));
    try testing.expect(resetAllowed(.{ .half = 0, .nonce = 1, .gen = 1, .flags = Flags.clean_stop, .panic_s = 0 }));
    try testing.expect(!resetAllowed(.{ .half = 0, .nonce = 1, .gen = 1, .flags = Flags.panicked, .panic_s = 3 }));
    try testing.expect(resetAllowed(.{ .half = 0, .nonce = 1, .gen = 1, .flags = Flags.panicked, .panic_s = 3600 }));
}
