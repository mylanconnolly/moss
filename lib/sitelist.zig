//! Lists of known-bad sites, the pure part: what a downloaded list's
//! lines say, how each entry becomes a 64-bit key, the compiled file a
//! list is kept as, and the question "is this host (or URL) on it".
//! The service that fetches, keeps and answers is `user/sitecheck.zig`;
//! everything here is host-tested and allocation-free on the lookup
//! path.
//!
//! A list is compiled once, when it arrives: every entry is normalised
//! (lowercased, no trailing dot, ASCII only: a name in Unicode is
//! skipped and counted, its punycode form is what lists carry), hashed
//! with SipHash-2-4 under a key drawn for that compilation, and the
//! hashes sorted with duplicates dropped. The file is a fixed header and
//! that array. A question hashes the few keys a host or URL yields and
//! looks each one up by interpolation search, which on uniformly spread
//! hashes finds a key in two or three probes where a binary search takes
//! twenty-one at two million entries; no scan, no allocation.
//!
//! How an entry matches depends on the list's format, never on the
//! entry:
//!   hosts    `0.0.0.0 host` / `127.0.0.1 host`: that exact host.
//!   domains  one name a line: that name and every name under it.
//!   adblock  `||host^` rules only, as domains; anything else (paths,
//!            options, exceptions, cosmetic rules) is skipped, counted.
//!   urls     one URL a line: host and path (and query), matched as
//!            Safe Browsing forms its candidates: the URL itself, the
//!            path without its query, and the path's leading folders.
//! A suffix match stops at two labels: `a.b.evil.example` asks
//! `a.b.evil.example`, `b.evil.example` and `evil.example`, never
//! `example`. There is no public-suffix list here, so `co.uk` would be
//! asked of `evil.co.uk` too; no list carries such an entry, and one
//! that did would be the list's mistake, said by its entry count.

const std = @import("std");
const mshl = @import("mshl.zig");

const Sip = std.crypto.auth.siphash.SipHash64(2, 4);

pub const max_host = 253;
/// The longest line a list may have; a longer one is skipped, counted.
pub const max_line = 4096;
/// The most keys one question yields for one list.
pub const max_keys = 8;
/// How many labels a suffix match looks at, at most (the host itself is
/// always asked).
const max_suffix_labels = 6;

pub const Format = enum(u8) { hosts = 0, domains = 1, adblock = 2, urls = 3 };
pub const Category = enum(u8) { malware = 0, phishing = 1, scam = 2, threat = 3, other = 4 };
pub const Match = enum(u8) { exact = 0, suffix = 1, url = 2 };

pub fn matchOf(f: Format) Match {
    return switch (f) {
        .hosts => .exact,
        .domains, .adblock => .suffix,
        .urls => .url,
    };
}

// ------------------------------------------------------------- names

fn isV6Char(c: u8) bool {
    return std.ascii.isHex(c) or c == ':' or c == '.';
}

/// A host as lists and questions are compared: lowercase ASCII, no
/// trailing dot, labels of 1..63 letters, digits, `-` or `_`, at most
/// 253 bytes; an IPv6 literal (bare or in brackets) is kept as its
/// lowercase text. Null for anything else (a Unicode name, a `*`, a
/// path): the caller skips it.
pub fn normHost(in: []const u8, out: *[max_host]u8) ?[]const u8 {
    var s = std.mem.trim(u8, in, " \t\r");
    if (s.len > 0 and s[0] == '[') {
        if (s.len < 3 or s[s.len - 1] != ']') return null;
        s = s[1 .. s.len - 1];
        if (std.mem.indexOfScalar(u8, s, ':') == null) return null;
    }
    if (s.len > 0 and s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    if (s.len == 0 or s.len > max_host) return null;
    if (std.mem.indexOfScalar(u8, s, ':') != null) {
        for (s, 0..) |c, i| {
            if (!isV6Char(c)) return null;
            out[i] = std.ascii.toLower(c);
        }
        return out[0..s.len];
    }
    var label: usize = 0;
    for (s, 0..) |c, i| {
        if (c == '.') {
            if (label == 0) return null;
            label = 0;
        } else if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            label += 1;
            if (label > 63) return null;
        } else return null;
        out[i] = std.ascii.toLower(c);
    }
    return out[0..s.len];
}

fn isIpLiteral(host: []const u8) bool {
    if (std.mem.indexOfScalar(u8, host, ':') != null) return true;
    for (host) |c| if (!std.ascii.isDigit(c) and c != '.') return false;
    return true;
}

/// Names a hosts file maps to itself, which are not entries.
fn hostsNoise(h: []const u8) bool {
    const words = [_][]const u8{ "localhost", "localhost.localdomain", "local", "broadcasthost", "ip6-localhost", "ip6-loopback", "ip6-localnet", "ip6-mcastprefix", "ip6-allnodes", "ip6-allrouters", "ip6-allhosts", "0.0.0.0" };
    for (words) |w| if (std.mem.eql(u8, h, w)) return true;
    return false;
}

// ----------------------------------------------------------- URLs

/// A URL taken apart for matching: the host (normalised) and the path
/// with its query (no fragment; "/" when it has none).
pub const UrlParts = struct { host: []const u8, path: []const u8 };

/// `scheme://[user@]host[:port]/path?query#frag`, or the same without
/// a scheme. The port and userinfo are dropped, as Safe Browsing does.
pub fn splitUrl(in: []const u8, host_out: *[max_host]u8) ?UrlParts {
    var s = std.mem.trim(u8, in, " \t\r");
    if (std.mem.indexOf(u8, s, "://")) |i| s = s[i + 3 ..];
    if (std.mem.indexOfScalar(u8, s, '#')) |i| s = s[0..i];
    const path_at = std.mem.indexOfAny(u8, s, "/?") orelse s.len;
    var auth = s[0..path_at];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |i| auth = auth[i + 1 ..];
    // The port: after the last colon outside brackets.
    if (auth.len > 0 and auth[0] == '[') {
        if (std.mem.indexOfScalar(u8, auth, ']')) |close| auth = auth[0 .. close + 1];
    } else if (std.mem.indexOfScalar(u8, auth, ':')) |c| {
        if (std.mem.indexOfScalarPos(u8, auth, c + 1, ':') == null) auth = auth[0..c];
    }
    const host = normHost(auth, host_out) orelse return null;
    var path = s[path_at..];
    if (path.len == 0) path = "/" else if (path[0] == '?') return .{ .host = host, .path = "/" };
    return .{ .host = host, .path = path };
}

// ------------------------------------------------------------ hashing

pub const Key = [Sip.key_length]u8;

pub fn hashText(key: *const Key, text: []const u8) u64 {
    var out: [8]u8 = undefined;
    Sip.create(&out, text, key);
    return std.mem.readInt(u64, &out, .little);
}

/// host ++ path, hashed without joining them in memory.
fn hashHostPath(key: *const Key, host: []const u8, path: []const u8) u64 {
    var st = Sip.init(key);
    st.update(host);
    st.update(path);
    var out: [8]u8 = undefined;
    st.final(&out);
    return std.mem.readInt(u64, &out, .little);
}

// ------------------------------------------------------------ parsing

/// What one line of a list came to.
pub const LineOut = struct {
    /// Entries this line gave (a hosts line may name several).
    entries: usize = 0,
    /// The line held something, and not something this format takes.
    skipped: bool = false,
};

fn stripComment(line: []const u8) []const u8 {
    const hash = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
    return std.mem.trim(u8, line[0..hash], " \t\r");
}

/// The entries of one line, each handed to `emit` as its hash.
pub fn parseLine(fmt: Format, key: *const Key, line_in: []const u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), u64) void) LineOut {
    var out: LineOut = .{};
    var hb: [max_host]u8 = undefined;
    switch (fmt) {
        .hosts => {
            const line = stripComment(line_in);
            if (line.len == 0) return out;
            var it = std.mem.tokenizeAny(u8, line, " \t");
            const first = it.next() orelse return out;
            const addressed = isIpLiteral(first);
            var rest_seen = false;
            while (it.next()) |tok| {
                if (!addressed) return .{ .skipped = true };
                rest_seen = true;
                const h = normHost(tok, &hb) orelse {
                    out.skipped = true;
                    continue;
                };
                if (hostsNoise(h)) continue;
                emit(ctx, hashText(key, h));
                out.entries += 1;
            }
            if (!rest_seen) {
                // A line of one word: a host list without addresses.
                if (addressed) return out;
                const h = normHost(first, &hb) orelse return .{ .skipped = true };
                if (hostsNoise(h)) return out;
                emit(ctx, hashText(key, h));
                out.entries += 1;
            }
        },
        .domains => {
            var line = stripComment(line_in);
            if (line.len == 0 or line[0] == '!') return out;
            if (std.mem.startsWith(u8, line, "*.")) line = line[2..] else if (line[0] == '.') line = line[1..];
            const h = normHost(line, &hb) orelse return .{ .skipped = true };
            emit(ctx, hashText(key, h));
            out.entries = 1;
        },
        .adblock => {
            const line = std.mem.trim(u8, line_in, " \t\r");
            if (line.len == 0 or line[0] == '!' or line[0] == '[' or line[0] == '#') return out;
            if (!std.mem.startsWith(u8, line, "||") or line[line.len - 1] != '^') return .{ .skipped = true };
            const h = normHost(line[2 .. line.len - 1], &hb) orelse return .{ .skipped = true };
            emit(ctx, hashText(key, h));
            out.entries = 1;
        },
        .urls => {
            const line = std.mem.trim(u8, line_in, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == '!') return out;
            const u = splitUrl(line, &hb) orelse return .{ .skipped = true };
            emit(ctx, hashHostPath(key, u.host, u.path));
            out.entries = 1;
        },
    }
    return out;
}

/// A list compiled as it streams in: lines cut out of whatever chunks
/// arrive, each entry's hash appended to `out` (memory the caller
/// owns: the service's build space), then sorted and made unique.
pub const Compiler = struct {
    fmt: Format,
    key: Key,
    out: []u64,
    n: usize = 0,
    /// Entries of `out` usable now: all of it, or what `grow` has made
    /// room for (a reserved region committed as the list grows).
    room: usize,
    /// Make `out[0..entries]` usable; false when refused (the compile
    /// then overflows, and `refused` says why).
    grow: ?*const fn (entries: usize) bool = null,
    refused: bool = false,
    lines: u64 = 0,
    skipped: u64 = 0,
    /// Lines longer than `max_line`, skipped (and in `skipped`).
    overlong: u64 = 0,
    /// Entries that did not fit in `out`: the list is too large for the
    /// room it was given, and the compile is refused.
    overflow: bool = false,
    line: [max_line]u8 = undefined,
    line_len: usize = 0,
    in_overlong: bool = false,

    pub fn init(fmt: Format, key: Key, out: []u64) Compiler {
        return .{ .fmt = fmt, .key = key, .out = out, .room = out.len };
    }

    /// A compiler whose `out` is made usable as it fills (`grow`), a
    /// step of `grow_entries` at a time.
    pub fn initGrown(fmt: Format, key: Key, out: []u64, grow: *const fn (entries: usize) bool) Compiler {
        return .{ .fmt = fmt, .key = key, .out = out, .room = 0, .grow = grow };
    }

    pub const grow_entries = 32 << 10;

    fn put(c: *Compiler, h: u64) void {
        if (c.n == c.room) {
            const want = @min(c.out.len, c.room + grow_entries);
            if (want == c.room) {
                c.overflow = true;
                return;
            }
            if (!c.grow.?(want)) {
                c.overflow = true;
                c.refused = true;
                return;
            }
            c.room = want;
        }
        c.out[c.n] = h;
        c.n += 1;
    }

    fn endLine(c: *Compiler) void {
        c.lines += 1;
        if (c.in_overlong) {
            c.in_overlong = false;
            c.overlong += 1;
            c.skipped += 1;
        } else {
            const r = parseLine(c.fmt, &c.key, c.line[0..c.line_len], c, put);
            if (r.skipped) c.skipped += 1;
        }
        c.line_len = 0;
    }

    pub fn feed(c: *Compiler, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const piece = rest[0 .. nl orelse rest.len];
            if (!c.in_overlong) {
                if (c.line_len + piece.len > max_line) {
                    c.in_overlong = true;
                } else {
                    @memcpy(c.line[c.line_len .. c.line_len + piece.len], piece);
                    c.line_len += piece.len;
                }
            }
            if (nl) |i| {
                c.endLine();
                rest = rest[i + 1 ..];
            } else break;
        }
    }

    /// The last line (one with no newline), then sort and drop the
    /// duplicates: the number of distinct entries, in `out[0..n]`.
    pub fn finish(c: *Compiler) usize {
        if (c.line_len > 0 or c.in_overlong) c.endLine();
        const a = c.out[0..c.n];
        std.sort.pdq(u64, a, {}, std.sort.asc(u64));
        var w: usize = 0;
        for (a, 0..) |h, i| {
            if (i > 0 and h == a[w - 1]) continue;
            a[w] = h;
            w += 1;
        }
        c.n = w;
        return w;
    }
};

// ------------------------------------------------------------- lookup

/// Is `h` in the sorted, duplicate-free array? Hashes are spread evenly
/// over the 64-bit range, so the place a value should be is computed
/// rather than halved toward from the ends (an interpolation's first
/// step), and the search gallops out from there: a few probes, all near
/// one another. Any sorted array answers right; one that is not evenly
/// spread only answers slower (a worst case of about 2 log n).
pub fn contains(a: []const u64, h: u64) bool {
    const n = a.len;
    if (n == 0) return false;
    // Where `h` would sit were the hashes perfectly even: a multiply,
    // no divide. The true place is within a few hundred entries of it
    // at millions (the spread of a uniform sample grows as the root of
    // n); a gallop out from the guess brackets it, then halving.
    const guess: usize = @intCast((@as(u128, h) * n) >> 64);
    var lo: usize = undefined; // a[lo] < h, or lo = 0
    var hi: usize = undefined; // a[hi] > h, or hi = n
    const g = a[guess];
    if (g == h) return true;
    if (g < h) {
        lo = guess;
        var step: usize = 1;
        while (true) {
            const at = lo + step;
            if (at >= n) {
                hi = n;
                break;
            }
            const v = a[at];
            if (v == h) return true;
            if (v > h) {
                hi = at;
                break;
            }
            lo = at;
            step *= 2;
        }
        lo += 1;
    } else {
        hi = guess;
        var step: usize = 1;
        while (true) {
            if (step > hi) {
                lo = 0;
                break;
            }
            const at = hi - step;
            const v = a[at];
            if (v == h) return true;
            if (v < h) {
                lo = at + 1;
                break;
            }
            hi = at;
            step *= 2;
        }
    }
    // [lo, hi)
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const v = a[mid];
        if (v == h) return true;
        if (v < h) lo = mid + 1 else hi = mid;
    }
    return false;
}

/// The plain binary search, for the measurement beside it.
pub fn containsBinary(a: []const u64, h: u64) bool {
    var lo: usize = 0;
    var hi: usize = a.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (a[mid] == h) return true;
        if (a[mid] < h) lo = mid + 1 else hi = mid;
    }
    return false;
}

/// What a question is about: a host alone, or a URL's host and path.
pub const Target = struct {
    host: []const u8,
    /// Null when the question named a host only.
    path: ?[]const u8,
    host_buf: [max_host]u8 = undefined,

    /// `host`, or anything with a `/`, `?` or `://` in it as a URL.
    /// Null when no host can be had (a Unicode name: the caller asks
    /// with its punycode form).
    pub fn parse(t: *Target, text: []const u8) bool {
        const s = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.indexOfAny(u8, s, "/?") != null or std.mem.indexOf(u8, s, "://") != null) {
            const u = splitUrl(s, &t.host_buf) orelse return false;
            t.host = u.host;
            t.path = u.path;
            return true;
        }
        t.host = normHost(s, &t.host_buf) orelse return false;
        t.path = null;
        return true;
    }
};

/// The keys `t` yields for a list of match kind `m` under `key`, into
/// `out`; how many.
pub fn keysFor(t: *const Target, m: Match, key: *const Key, out: *[max_keys]u64) usize {
    var n: usize = 0;
    switch (m) {
        .exact => {
            out[0] = hashText(key, t.host);
            n = 1;
        },
        .suffix => {
            out[0] = hashText(key, t.host);
            n = 1;
            if (isIpLiteral(t.host)) return n;
            // The suffixes of two to six labels, shortest first.
            var labels: usize = 1;
            for (t.host) |c| labels += @intFromBool(c == '.');
            var k: usize = 2;
            while (k < labels and k <= max_suffix_labels and n < max_keys) : (k += 1) {
                // The last k labels.
                var dots: usize = 0;
                var i: usize = t.host.len;
                while (i > 0) : (i -= 1) {
                    if (t.host[i - 1] == '.') {
                        dots += 1;
                        if (dots == k) break;
                    }
                }
                out[n] = hashText(key, t.host[i..]);
                n += 1;
            }
        },
        .url => {
            const path = t.path orelse "/";
            const q = std.mem.indexOfScalar(u8, path, '?');
            // The URL as given, the path without its query, then the
            // root and the leading folders.
            out[n] = hashHostPath(key, t.host, path);
            n += 1;
            if (q) |qi| {
                out[n] = hashHostPath(key, t.host, path[0..qi]);
                n += 1;
            }
            const bare = path[0 .. q orelse path.len];
            var i: usize = 0;
            while (i < bare.len and n < max_keys) : (i += 1) {
                if (bare[i] != '/') continue;
                const prefix = bare[0 .. i + 1];
                if (prefix.len == bare.len) break; // the path itself, asked above
                out[n] = hashHostPath(key, t.host, prefix);
                n += 1;
            }
        },
    }
    return n;
}

/// Does a list (its match kind, key and sorted hashes) hold `t`?
pub fn listed(t: *const Target, m: Match, key: *const Key, hashes: []const u64) bool {
    var keys: [max_keys]u64 = undefined;
    const n = keysFor(t, m, key, &keys);
    for (keys[0..n]) |k| if (contains(hashes, k)) return true;
    return false;
}

// --------------------------------------------------------- the file

pub const magic = "MSSL".*;
pub const version: u32 = 1;
/// The header's size: the array starts here.
pub const header_size = 1024;

/// What a compiled list says about itself, before its array.
pub const Header = struct {
    count: u64 = 0,
    key: Key = @splat(0),
    format: Format = .domains,
    category: Category = .other,
    /// When it was fetched, Unix seconds.
    fetched_s: i64 = 0,
    lines: u64 = 0,
    skipped: u64 = 0,
    /// A check over the array (Wyhash of its bytes, seeded by `count`).
    check: u64 = 0,
    url: [256]u8 = @splat(0),
    url_len: u16 = 0,
    etag: [128]u8 = @splat(0),
    etag_len: u8 = 0,
    modified: [64]u8 = @splat(0),
    modified_len: u8 = 0,

    pub fn urlText(h: *const Header) []const u8 {
        return h.url[0..h.url_len];
    }
    pub fn etagText(h: *const Header) []const u8 {
        return h.etag[0..h.etag_len];
    }
    pub fn modifiedText(h: *const Header) []const u8 {
        return h.modified[0..h.modified_len];
    }
    pub fn setUrl(h: *Header, s: []const u8) void {
        h.url_len = @intCast(@min(s.len, h.url.len));
        @memcpy(h.url[0..h.url_len], s[0..h.url_len]);
    }
    pub fn setEtag(h: *Header, s: []const u8) void {
        h.etag_len = if (s.len <= h.etag.len) @intCast(s.len) else 0;
        @memcpy(h.etag[0..h.etag_len], s[0..h.etag_len]);
    }
    pub fn setModified(h: *Header, s: []const u8) void {
        h.modified_len = if (s.len <= h.modified.len) @intCast(s.len) else 0;
        @memcpy(h.modified[0..h.modified_len], s[0..h.modified_len]);
    }

    pub fn encode(h: *const Header, out: *[header_size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..4], &magic);
        std.mem.writeInt(u32, out[4..8], version, .little);
        std.mem.writeInt(u64, out[8..16], h.count, .little);
        @memcpy(out[16..32], &h.key);
        out[32] = @intFromEnum(h.format);
        out[33] = @intFromEnum(h.category);
        out[34] = h.etag_len;
        out[35] = h.modified_len;
        std.mem.writeInt(u16, out[36..38], h.url_len, .little);
        std.mem.writeInt(i64, out[40..48], h.fetched_s, .little);
        std.mem.writeInt(u64, out[48..56], h.lines, .little);
        std.mem.writeInt(u64, out[56..64], h.skipped, .little);
        std.mem.writeInt(u64, out[64..72], h.check, .little);
        @memcpy(out[128..384], &h.url);
        @memcpy(out[384..512], &h.etag);
        @memcpy(out[512..576], &h.modified);
        // The header's own check, over everything before it.
        std.mem.writeInt(u64, out[header_size - 8 ..][0..8], std.hash.Wyhash.hash(0x4d53534c, out[0 .. header_size - 8]), .little);
    }

    pub fn decode(b: *const [header_size]u8) ?Header {
        if (!std.mem.eql(u8, b[0..4], &magic)) return null;
        if (std.mem.readInt(u32, b[4..8], .little) != version) return null;
        if (std.mem.readInt(u64, b[header_size - 8 ..][0..8], .little) != std.hash.Wyhash.hash(0x4d53534c, b[0 .. header_size - 8])) return null;
        var h: Header = .{};
        h.count = std.mem.readInt(u64, b[8..16], .little);
        h.key = b[16..32].*;
        h.format = std.enums.fromInt(Format, b[32]) orelse return null;
        h.category = std.enums.fromInt(Category, b[33]) orelse return null;
        h.etag_len = @min(b[34], 128);
        h.modified_len = @min(b[35], 64);
        h.url_len = @min(std.mem.readInt(u16, b[36..38], .little), 256);
        h.fetched_s = std.mem.readInt(i64, b[40..48], .little);
        h.lines = std.mem.readInt(u64, b[48..56], .little);
        h.skipped = std.mem.readInt(u64, b[56..64], .little);
        h.check = std.mem.readInt(u64, b[64..72], .little);
        h.url = b[128..384].*;
        h.etag = b[384..512].*;
        h.modified = b[512..576].*;
        return h;
    }
};

/// The check a header carries for its array.
pub fn arrayCheck(a: []const u64) u64 {
    return std.hash.Wyhash.hash(a.len, std.mem.sliceAsBytes(a));
}

/// An array read back from a file is the one its header describes:
/// the count, the check, and strictly increasing (what the search
/// relies on). A file cut short or written over in part fails here and
/// is never answered from.
pub fn verify(h: *const Header, a: []const u64) bool {
    if (a.len != h.count) return false;
    if (arrayCheck(a) != h.check) return false;
    if (a.len > 1) for (1..a.len) |i| if (a[i] <= a[i - 1]) return false;
    return true;
}

// ----------------------------------------------------- kept on disk

/// A list's file name (`<name>.list`), and the one it is written as
/// before it takes that name (`<name>.new`).
pub fn fileName(buf: *[max_name + 8]u8, name: []const u8, temp: bool) []const u8 {
    const ext: []const u8 = if (temp) ".new" else ".list";
    const n = @min(name.len, max_name);
    @memcpy(buf[0..n], name[0..n]);
    @memcpy(buf[n .. n + ext.len], ext);
    return buf[0 .. n + ext.len];
}

/// Write a compiled list so that a crash at any point leaves either the
/// generation before it or this one, whole, under `<name>.list`: the
/// header and array go to `<name>.new` (made afresh), that is committed,
/// and only then renamed over the old file, and committed again. `fs`
/// gives `remove(path)`, `create(path) ?Fd`, `write(fd, off, bytes)
/// bool`, `close(fd)`, `rename(from, to) bool` and `sync() bool`.
pub fn writeList(fs: anytype, name: []const u8, h: *const Header, a: []const u64) bool {
    var tb: [max_name + 8]u8 = undefined;
    var fb: [max_name + 8]u8 = undefined;
    const tmp = fileName(&tb, name, true);
    const final = fileName(&fb, name, false);
    fs.remove(tmp);
    const fd = fs.create(tmp) orelse return false;
    var hb: [header_size]u8 = undefined;
    h.encode(&hb);
    var ok = fs.write(fd, 0, &hb);
    const bytes = std.mem.sliceAsBytes(a);
    var off: usize = 0;
    while (ok and off < bytes.len) {
        const n = @min(bytes.len - off, 64 << 10);
        ok = fs.write(fd, header_size + off, bytes[off .. off + n]);
        off += n;
    }
    fs.close(fd);
    if (!ok or !fs.sync()) {
        fs.remove(tmp);
        return false;
    }
    if (!fs.rename(tmp, final)) {
        fs.remove(tmp);
        return false;
    }
    return fs.sync();
}

/// Read `<name>.list` into `out` and verify it: its header, then the
/// array against the header's check. Null for a file that is missing,
/// cut short, too large for `out`, or not what its header says; a list
/// that does not verify is never answered from. `fs` gives `read(path,
/// off, dst) ?usize` (0 at the end).
/// `grow`, when given, makes `out[0..count]` usable once the header has
/// said how many entries there are (false: the list is not read).
pub fn readList(fs: anytype, name: []const u8, out: []u64, grow: ?*const fn (entries: usize) bool) ?Header {
    var fb: [max_name + 8]u8 = undefined;
    const final = fileName(&fb, name, false);
    var hb: [header_size]u8 = undefined;
    const got = fs.read(final, 0, &hb) orelse return null;
    if (got != header_size) return null;
    const h = Header.decode(&hb) orelse return null;
    if (h.count > out.len) return null;
    if (grow) |g| if (!g(@intCast(h.count))) return null;
    const dst = std.mem.sliceAsBytes(out[0..@intCast(h.count)]);
    var off: usize = 0;
    while (off < dst.len) {
        const n = fs.read(final, header_size + off, dst[off..]) orelse return null;
        if (n == 0) return null;
        off += n;
    }
    // Nothing past the array: a longer file is not this header's.
    var extra: [1]u8 = undefined;
    if ((fs.read(final, header_size + dst.len, &extra) orelse return null) != 0) return null;
    if (!verify(&h, out[0..@intCast(h.count)])) return null;
    return h;
}

// ---------------------------------------------------- an HTTP body, streamed

/// A response body taken as it arrives, by its framing: a length, chunked
/// transfer (sizes and trailers dropped), or to the close. `take` turns
/// raw bytes into body bytes in place (never longer), and says when the
/// body is complete.
pub const BodyStream = struct {
    mode: enum { length, chunked, close } = .close,
    left: u64 = 0,
    /// Chunked: where in the framing the next byte falls.
    state: enum { size, ext, size_lf, data, data_cr, data_lf, trailer, trailer_lf, done } = .size,
    size: u64 = 0,
    size_digits: u8 = 0,
    /// Trailer lines: the length of the one being read.
    trailer_len: u32 = 0,
    done: bool = false,
    bad: bool = false,

    pub fn ofLength(n: u64) BodyStream {
        return .{ .mode = .length, .left = n, .done = n == 0 };
    }
    pub fn chunked() BodyStream {
        return .{ .mode = .chunked };
    }
    pub fn toClose() BodyStream {
        return .{ .mode = .close };
    }

    /// Body bytes out of `buf` (written over it from the front): how
    /// many. Bytes past a finished body are ignored.
    pub fn take(s: *BodyStream, buf: []u8) usize {
        if (s.done or s.bad) return 0;
        switch (s.mode) {
            .close => return buf.len,
            .length => {
                const n: usize = @intCast(@min(s.left, buf.len));
                s.left -= n;
                if (s.left == 0) s.done = true;
                return n;
            },
            .chunked => {},
        }
        var w: usize = 0;
        var i: usize = 0;
        while (i < buf.len and !s.done and !s.bad) {
            const c = buf[i];
            switch (s.state) {
                .size => {
                    if (std.fmt.charToDigit(c, 16)) |d| {
                        if (s.size_digits >= 15) {
                            s.bad = true;
                            break;
                        }
                        s.size = s.size * 16 + d;
                        s.size_digits += 1;
                    } else |_| {
                        if (s.size_digits == 0) {
                            s.bad = true;
                            break;
                        }
                        if (c == '\r') s.state = .size_lf else if (c == ';' or c == ' ' or c == '\t') s.state = .ext else {
                            s.bad = true;
                            break;
                        }
                    }
                    i += 1;
                },
                .ext => {
                    if (c == '\r') s.state = .size_lf;
                    i += 1;
                },
                .size_lf => {
                    if (c != '\n') {
                        s.bad = true;
                        break;
                    }
                    i += 1;
                    if (s.size == 0) {
                        s.state = .trailer;
                        s.trailer_len = 0;
                    } else s.state = .data;
                },
                .data => {
                    const n: usize = @intCast(@min(s.size, buf.len - i));
                    std.mem.copyForwards(u8, buf[w .. w + n], buf[i .. i + n]);
                    w += n;
                    i += n;
                    s.size -= n;
                    if (s.size == 0) s.state = .data_cr;
                },
                .data_cr => {
                    if (c != '\r') {
                        s.bad = true;
                        break;
                    }
                    i += 1;
                    s.state = .data_lf;
                },
                .data_lf => {
                    if (c != '\n') {
                        s.bad = true;
                        break;
                    }
                    i += 1;
                    s.state = .size;
                    s.size = 0;
                    s.size_digits = 0;
                },
                .trailer => {
                    i += 1;
                    if (c == '\r') {
                        s.state = .trailer_lf;
                    } else {
                        s.trailer_len += 1;
                        if (s.trailer_len > 8192) s.bad = true;
                    }
                },
                .trailer_lf => {
                    if (c != '\n') {
                        s.bad = true;
                        break;
                    }
                    i += 1;
                    if (s.trailer_len == 0) {
                        s.state = .done;
                        s.done = true;
                    } else {
                        s.trailer_len = 0;
                        s.state = .trailer;
                    }
                },
                .done => break,
            }
        }
        return w;
    }
};

// ------------------------------------------------------ the sources

pub const max_name = 32;
pub const max_url = 256;
pub const max_licence = 160;

/// One list the service may keep: where it comes from and what it is.
pub const Source = struct {
    name: [max_name]u8 = @splat(0),
    name_len: u8 = 0,
    url: [max_url]u8 = @splat(0),
    url_len: u16 = 0,
    /// The name the server's certificate must carry, when it is not the
    /// URL's host (a fixture reached by its address).
    tls_name: [max_host]u8 = @splat(0),
    tls_name_len: u8 = 0,
    licence: [max_licence]u8 = @splat(0),
    licence_len: u8 = 0,
    format: Format = .domains,
    category: Category = .other,
    enabled: bool = false,
    /// Added by an administrator (kept in the service's own state), not
    /// one of the shipped table's.
    custom: bool = false,
    /// Seconds between fetches; 0: the table's default.
    interval_s: u32 = 0,

    pub fn nameText(s: *const Source) []const u8 {
        return s.name[0..s.name_len];
    }
    pub fn urlText(s: *const Source) []const u8 {
        return s.url[0..s.url_len];
    }
    pub fn licenceText(s: *const Source) []const u8 {
        return s.licence[0..s.licence_len];
    }
    pub fn tlsNameText(s: *const Source) []const u8 {
        return s.tls_name[0..s.tls_name_len];
    }

    pub const Why = enum { ok, no_name, bad_name, no_url, not_https, bad_url, bad_format, bad_category, too_long, bad_text };
    pub const Made = union(enum) { ok: Source, bad: Why };

    /// A source from its parts, checked: a name of letters, digits and
    /// `-` (1..32), an https URL that parses, a known format and
    /// category.
    pub fn make(name: []const u8, url: []const u8, format: []const u8, category: []const u8, licence: []const u8, tls_name: []const u8) Made {
        var s: Source = .{};
        if (name.len == 0) return .{ .bad = .no_name };
        if (name.len > max_name) return .{ .bad = .too_long };
        for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return .{ .bad = .bad_name };
        if (url.len == 0) return .{ .bad = .no_url };
        if (url.len > max_url or licence.len > max_licence or tls_name.len > max_host) return .{ .bad = .too_long };
        if (!std.mem.startsWith(u8, url, "https://")) return .{ .bad = .not_https };
        var hb: [max_host]u8 = undefined;
        const after = url[8..];
        const end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
        if (end == 0 or splitUrl(url, &hb) == null) return .{ .bad = .bad_url };
        for (url) |c| if (c <= ' ' or c >= 0x7f or c == '"' or c == '\\') return .{ .bad = .bad_url };
        // Kept in a settings file as a quoted string: no quote, no
        // backslash, no control byte.
        for (licence) |c| if (c < ' ' or c == '"' or c == '\\') return .{ .bad = .bad_text };
        for (tls_name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return .{ .bad = .bad_text };
        s.format = std.meta.stringToEnum(Format, format) orelse return .{ .bad = .bad_format };
        s.category = std.meta.stringToEnum(Category, category) orelse return .{ .bad = .bad_category };
        s.name_len = @intCast(name.len);
        @memcpy(s.name[0..name.len], name);
        s.url_len = @intCast(url.len);
        @memcpy(s.url[0..url.len], url);
        s.licence_len = @intCast(licence.len);
        @memcpy(s.licence[0..licence.len], licence);
        s.tls_name_len = @intCast(tls_name.len);
        @memcpy(s.tls_name[0..tls_name.len], tls_name);
        return .{ .ok = s };
    }

    /// From a record of a settings file: `{ name, url, format, category,
    /// licence, enabled, interval, tls_name }`.
    pub fn fromRecord(r: mshl.Record) Made {
        const str = struct {
            fn of(rec: mshl.Record, k: []const u8) []const u8 {
                const v = rec.get(k) orelse return "";
                return if (v == .str) v.str else "";
            }
        }.of;
        var res = make(str(r, "name"), str(r, "url"), str(r, "format"), str(r, "category"), str(r, "licence"), str(r, "tls_name"));
        switch (res) {
            .ok => |*s| {
                if (r.get("enabled")) |v| s.enabled = v.asBool();
                if (r.get("interval")) |v| if (v == .int and v.int > 0 and v.int <= std.math.maxInt(u32)) {
                    s.interval_s = @intCast(v.int);
                };
            },
            .bad => {},
        }
        return res;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const test_key: Key = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

fn compileText(fmt: Format, text: []const u8, out: []u64) Compiler {
    var c = Compiler.init(fmt, test_key, out);
    // Fed in awkward pieces, as a network delivers.
    var i: usize = 0;
    var step: usize = 1;
    while (i < text.len) {
        const n = @min(step, text.len - i);
        c.feed(text[i .. i + n]);
        i += n;
        step = step * 3 % 17 + 1;
    }
    _ = c.finish();
    return c;
}

fn isListed(c: *const Compiler, text: []const u8) bool {
    var t: Target = .{ .host = "", .path = null };
    if (!t.parse(text)) return false;
    return listed(&t, matchOf(c.fmt), &c.key, c.out[0..c.n]);
}

test "sitelist: names are normalised, and what is not a name is refused" {
    var b: [max_host]u8 = undefined;
    try testing.expectEqualStrings("evil.example", normHost("Evil.EXAMPLE.", &b).?);
    try testing.expectEqualStrings("xn--bcher-kva.example", normHost("xn--bcher-KVA.example", &b).?);
    try testing.expectEqualStrings("2001:db8::1", normHost("[2001:DB8::1]", &b).?);
    try testing.expect(normHost("bücher.example", &b) == null); // Unicode: its punycode is asked
    try testing.expect(normHost("a..b", &b) == null);
    try testing.expect(normHost(".a", &b) == null);
    try testing.expect(normHost("*.a.example", &b) == null);
    try testing.expect(normHost("a/b", &b) == null);
    try testing.expect(normHost("", &b) == null);
    try testing.expect(normHost("a" ** 64 ++ ".example", &b) == null);
    try testing.expect(normHost(("a" ** 60 ++ ".") ** 5, &b) == null); // over 253
}

test "sitelist: a hosts file maps names to nothing, and those are exact" {
    var out: [64]u64 = undefined;
    const text =
        \\# a comment
        \\127.0.0.1 localhost
        \\::1 localhost ip6-localhost
        \\0.0.0.0 ads.evil.test tracker.evil.test # two on a line
        \\127.0.0.1  Malware.Example.TEST.
        \\0.0.0.0 0.0.0.0
        \\
        \\lonely.example.test
        \\0.0.0.0 bad!name
        \\this is not a hosts line
    ;
    const c = compileText(.hosts, text, &out);
    try testing.expectEqual(@as(usize, 4), c.n);
    try testing.expect(isListed(&c, "ads.evil.test"));
    try testing.expect(isListed(&c, "malware.example.test"));
    try testing.expect(isListed(&c, "https://tracker.evil.test/x?y"));
    try testing.expect(isListed(&c, "lonely.example.test"));
    try testing.expect(!isListed(&c, "sub.ads.evil.test")); // exact only
    try testing.expect(!isListed(&c, "evil.test"));
    try testing.expect(!isListed(&c, "localhost"));
    try testing.expectEqual(@as(u64, 2), c.skipped); // "name!" and the prose line
    try testing.expectEqual(@as(u64, 10), c.lines);
}

test "sitelist: a domain list matches the name and what is under it" {
    var out: [64]u64 = undefined;
    const text = "evil.example\n*.wild.example\n.dot.example\n# note\n!also a note\nbad_entry!\nevil.example\r\n";
    const c = compileText(.domains, text, &out);
    try testing.expectEqual(@as(usize, 3), c.n); // the duplicate dropped
    try testing.expectEqual(@as(u64, 1), c.skipped);
    try testing.expect(isListed(&c, "evil.example"));
    try testing.expect(isListed(&c, "a.b.evil.example"));
    try testing.expect(isListed(&c, "https://x.evil.example:8443/path"));
    try testing.expect(isListed(&c, "deep.wild.example"));
    try testing.expect(isListed(&c, "dot.example"));
    try testing.expect(!isListed(&c, "example"));
    try testing.expect(!isListed(&c, "notevil.example"));
    try testing.expect(!isListed(&c, "evil.example.org"));
}

test "sitelist: adblock rules: ||host^ only, the rest counted" {
    var out: [64]u64 = undefined;
    const text =
        \\[Adblock Plus 2.0]
        \\! Title: a list
        \\||ads.example^
        \\||track.example^$third-party
        \\@@||good.example^
        \\example.com##.banner
        \\/banner/*.gif
        \\||paths.example/x^
    ;
    const c = compileText(.adblock, text, &out);
    try testing.expectEqual(@as(usize, 1), c.n);
    try testing.expectEqual(@as(u64, 5), c.skipped);
    try testing.expect(isListed(&c, "sub.ads.example"));
    try testing.expect(!isListed(&c, "track.example"));
}

test "sitelist: a URL list matches the URL, its path, and its folders" {
    var out: [64]u64 = undefined;
    const text =
        \\# urls
        \\http://evil.example/bins/mozi.m
        \\https://Phish.Example:8443/login/?id=7
        \\https://whole.example/
        \\host.example/dir/
        \\not a url at all
    ;
    const c = compileText(.urls, text, &out);
    try testing.expectEqual(@as(usize, 4), c.n);
    try testing.expectEqual(@as(u64, 1), c.skipped);
    try testing.expect(isListed(&c, "https://evil.example/bins/mozi.m"));
    try testing.expect(isListed(&c, "http://evil.example/bins/mozi.m?x=1#frag"));
    try testing.expect(!isListed(&c, "https://evil.example/bins/other"));
    try testing.expect(!isListed(&c, "evil.example")); // a host alone: only its root
    try testing.expect(isListed(&c, "https://phish.example/login/?id=7"));
    try testing.expect(!isListed(&c, "https://phish.example/login/?id=8"));
    try testing.expect(isListed(&c, "whole.example"));
    try testing.expect(isListed(&c, "https://whole.example/anything/at/all"));
    try testing.expect(isListed(&c, "https://user@host.example/dir/file.exe"));
    try testing.expect(!isListed(&c, "https://host.example/other/file.exe"));
}

test "sitelist: interpolation finds what binary search finds" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    var a: [5000]u64 = undefined;
    for (&a) |*x| x.* = r.int(u64);
    std.sort.pdq(u64, &a, {}, std.sort.asc(u64));
    var n: usize = 0;
    for (a, 0..) |h, i| {
        if (i > 0 and h == a[n - 1]) continue;
        a[n] = h;
        n += 1;
    }
    const s = a[0..n];
    for (s) |h| try testing.expect(contains(s, h) and containsBinary(s, h));
    for (0..20000) |_| {
        const h = r.int(u64);
        try testing.expectEqual(containsBinary(s, h), contains(s, h));
    }
    // Skewed values (not hashes) still answer right, by the fallback.
    var sk: [100]u64 = undefined;
    for (&sk, 0..) |*x, i| x.* = @as(u64, i) * @as(u64, i) * @as(u64, i);
    for (sk) |h| try testing.expect(contains(&sk, h));
    try testing.expect(!contains(&sk, 2));
    try testing.expect(!contains(&.{}, 5));
    try testing.expect(contains(&.{7}, 7));
}

test "sitelist: the header round-trips, and a damaged file is refused" {
    var out: [64]u64 = undefined;
    const c = compileText(.domains, "a.example\nb.example\nc.example\n", &out);
    var h: Header = .{ .count = c.n, .key = c.key, .format = .domains, .category = .phishing, .fetched_s = 1_800_000_000, .lines = c.lines, .skipped = c.skipped, .check = arrayCheck(c.out[0..c.n]) };
    h.setUrl("https://lists.example/phish.txt");
    h.setEtag("\"abc\"");
    h.setModified("Wed, 16 Dec 2026 10:00:00 GMT");
    var b: [header_size]u8 = undefined;
    h.encode(&b);
    const d = Header.decode(&b).?;
    try testing.expectEqualStrings("https://lists.example/phish.txt", d.urlText());
    try testing.expectEqualStrings("\"abc\"", d.etagText());
    try testing.expect(d.category == .phishing and d.count == 3);
    try testing.expect(verify(&d, c.out[0..c.n]));
    var bad = out;
    bad[1] +%= 1;
    try testing.expect(!verify(&d, bad[0..c.n]));
    try testing.expect(!verify(&d, c.out[0 .. c.n - 1]));
    b[100] ^= 1;
    try testing.expect(Header.decode(&b) == null);
}

test "sitelist: a body streamed by length, chunked, and broken" {
    var s = BodyStream.chunked();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const wire = "4;ext=1\r\nabcd\r\n10\r\n0123456789abcdef\r\n0\r\nX-T: 1\r\n\r\nGARBAGE";
    // In pieces of every size.
    var i: usize = 0;
    while (i < wire.len) : (i += 3) {
        var piece: [3]u8 = undefined;
        const n = @min(3, wire.len - i);
        @memcpy(piece[0..n], wire[i .. i + n]);
        const k = s.take(piece[0..n]);
        try got.appendSlice(testing.allocator, piece[0..k]);
    }
    try testing.expect(s.done and !s.bad);
    try testing.expectEqualStrings("abcd0123456789abcdef", got.items);
    var l = BodyStream.ofLength(5);
    var lb = "hello world".*;
    try testing.expectEqual(@as(usize, 5), l.take(&lb));
    try testing.expect(l.done);
    var bad = BodyStream.chunked();
    var bb = "zz\r\n".*;
    _ = bad.take(&bb);
    try testing.expect(bad.bad);
}

test "sitelist: sources are checked as they are read" {
    try testing.expect(Source.make("urlhaus", "http://x.example/l", "hosts", "malware", "", "") == .bad);
    try testing.expect(Source.make("Bad Name", "https://x.example/l", "hosts", "malware", "", "") == .bad);
    try testing.expect(Source.make("ok", "https://x.example/l", "nope", "malware", "", "") == .bad);
    try testing.expect(Source.make("ok", "https:///l", "hosts", "malware", "", "") == .bad);
    const s = Source.make("fixture-a", "https://127.0.0.1:8444/a.txt", "domains", "phishing", "test data", "www.moss.test").ok;
    try testing.expectEqualStrings("www.moss.test", s.tlsNameText());
}

// Hostile input: whatever bytes arrive, compiling never crashes, never
// writes past its room, and every array it leaves is sorted and unique.
test "sitelist: random bytes compile without harm (fuzz)" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var text: [6000]u8 = undefined;
    var out: [256]u64 = undefined;
    const alphabet = "abc.-_:/[]|^#!*\n\r\t 0123456789?@";
    for (0..400) |round| {
        const len = r.uintLessThan(usize, text.len);
        for (text[0..len]) |*ch| ch.* = if (round % 3 == 0) r.int(u8) else alphabet[r.uintLessThan(usize, alphabet.len)];
        inline for (.{ Format.hosts, Format.domains, Format.adblock, Format.urls }) |f| {
            var room: [256]u64 = undefined;
            const cap = r.uintLessThan(usize, room.len);
            var c = Compiler.init(f, test_key, room[0..cap]);
            c.feed(text[0..len]);
            const n = c.finish();
            try testing.expect(n <= cap);
            if (n > 1) for (1..n) |i| try testing.expect(room[i] > room[i - 1]);
            var t: Target = .{ .host = "", .path = null };
            if (t.parse(text[0..@min(len, 300)])) _ = listed(&t, matchOf(f), &test_key, room[0..n]);
        }
        var bs = BodyStream.chunked();
        _ = bs.take(text[0..len]);
    }
    // One line longer than the most a line may be: skipped, counted.
    var big: [max_line + 10]u8 = @splat('a');
    big[big.len - 1] = '\n';
    var c = Compiler.init(.domains, test_key, &out);
    c.feed(&big);
    c.feed("ok.example\n");
    try testing.expectEqual(@as(usize, 1), c.finish());
    try testing.expectEqual(@as(u64, 1), c.overlong);
}

/// A filesystem in memory whose every change can be the last: after
/// `budget` changes it stops (a crash), and the change it stops at may
/// land half-way (a write torn at a random length). What it holds then
/// is what the next boot finds.
const CrashFs = struct {
    files: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    a: std.mem.Allocator,
    budget: usize,
    torn: bool,
    crashed: bool = false,
    rng: std.Random,
    open_path: [64]u8 = undefined,
    open_len: usize = 0,

    fn spend(f: *CrashFs) bool {
        if (f.crashed) return false;
        if (f.budget == 0) {
            f.crashed = true;
            return false;
        }
        f.budget -= 1;
        return true;
    }
    fn deinit(f: *CrashFs) void {
        var it = f.files.iterator();
        while (it.next()) |e| {
            f.a.free(e.key_ptr.*);
            e.value_ptr.deinit(f.a);
        }
        f.files.deinit(f.a);
    }
    fn put(f: *CrashFs, path: []const u8, bytes: []const u8) void {
        var l: std.ArrayList(u8) = .empty;
        l.appendSlice(f.a, bytes) catch unreachable;
        const gop = f.files.getOrPut(f.a, path) catch unreachable;
        if (gop.found_existing) gop.value_ptr.deinit(f.a) else gop.key_ptr.* = f.a.dupe(u8, path) catch unreachable;
        gop.value_ptr.* = l;
    }
    pub fn remove(f: *CrashFs, path: []const u8) void {
        if (!f.spend()) return;
        if (f.files.fetchRemove(path)) |kv| {
            f.a.free(kv.key);
            var v = kv.value;
            v.deinit(f.a);
        }
    }
    pub fn create(f: *CrashFs, path: []const u8) ?usize {
        if (!f.spend()) return null;
        f.put(path, "");
        @memcpy(f.open_path[0..path.len], path);
        f.open_len = path.len;
        return 1;
    }
    pub fn write(f: *CrashFs, _: usize, off: usize, bytes: []const u8) bool {
        const torn_now = f.budget == 0 and f.torn and !f.crashed;
        const keep = if (torn_now) f.rng.uintLessThan(usize, bytes.len + 1) else bytes.len;
        if (!f.spend() and !torn_now) return false;
        const l = f.files.getPtr(f.open_path[0..f.open_len]) orelse return false;
        if (l.items.len < off + keep) l.resize(f.a, off + keep) catch unreachable;
        @memcpy(l.items[off .. off + keep], bytes[0..keep]);
        return !torn_now;
    }
    pub fn close(_: *CrashFs, _: usize) void {}
    pub fn rename(f: *CrashFs, from: []const u8, to: []const u8) bool {
        if (!f.spend()) return false;
        const kv = f.files.fetchRemove(from) orelse return false;
        f.a.free(kv.key);
        f.put(to, kv.value.items);
        var v = kv.value;
        v.deinit(f.a);
        return true;
    }
    pub fn sync(f: *CrashFs) bool {
        return f.spend();
    }
    pub fn read(f: *CrashFs, path: []const u8, off: usize, dst: []u8) ?usize {
        const l = f.files.get(path) orelse return null;
        if (off >= l.items.len) return 0;
        const n = @min(dst.len, l.items.len - off);
        @memcpy(dst[0..n], l.items[off .. off + n]);
        return n;
    }
};

test "sitelist: an update cut off at any step leaves the old list or the new, never a torn one" {
    var prng = std.Random.DefaultPrng.init(11);
    var old_out: [4096]u64 = undefined;
    var new_out: [40000]u64 = undefined;
    var old_text: std.ArrayList(u8) = .empty;
    defer old_text.deinit(testing.allocator);
    var new_text: std.ArrayList(u8) = .empty;
    defer new_text.deinit(testing.allocator);
    for (0..3000) |i| try old_text.print(testing.allocator, "old{d}.example\n", .{i});
    // Large enough that the array takes several writes.
    for (0..30000) |i| try new_text.print(testing.allocator, "new{d}.example\n", .{i});
    const old_c = compileText(.domains, old_text.items, &old_out);
    const new_c = compileText(.domains, new_text.items, &new_out);
    const old_h: Header = .{ .count = old_c.n, .key = old_c.key, .check = arrayCheck(old_out[0..old_c.n]) };
    const new_h: Header = .{ .count = new_c.n, .key = new_c.key, .check = arrayCheck(new_out[0..new_c.n]), .fetched_s = 2 };
    var room: [40000]u64 = undefined;
    // Every crash point of the update, torn and clean.
    var steps: usize = 0;
    while (steps < 16) : (steps += 1) {
        for ([_]bool{ false, true }) |torn| {
            var fs: CrashFs = .{ .a = testing.allocator, .budget = 1000, .torn = false, .rng = prng.random() };
            defer fs.deinit();
            try testing.expect(writeList(&fs, "phish", &old_h, old_out[0..old_c.n]));
            fs.budget = steps;
            fs.torn = torn;
            const done = writeList(&fs, "phish", &new_h, new_out[0..new_c.n]);
            // The next boot: whatever is there must verify, and be one
            // of the two generations.
            const h = readList(&fs, "phish", &room, null) orelse return error.TestUnexpectedResult;
            if (h.fetched_s == 2) {
                try testing.expectEqualSlices(u64, new_out[0..new_c.n], room[0..new_c.n]);
            } else {
                try testing.expect(!done);
                try testing.expectEqualSlices(u64, old_out[0..old_c.n], room[0..old_c.n]);
            }
            if (done) try testing.expect(h.fetched_s == 2);
        }
    }
    // And a file damaged at rest is refused, not answered from.
    var fs: CrashFs = .{ .a = testing.allocator, .budget = 1000, .torn = false, .rng = prng.random() };
    defer fs.deinit();
    try testing.expect(writeList(&fs, "phish", &old_h, old_out[0..old_c.n]));
    try testing.expect(readList(&fs, "phish", &room, null) != null);
    fs.files.getPtr("phish.list").?.items[header_size + 77] ^= 0x10;
    try testing.expect(readList(&fs, "phish", &room, null) == null);
    fs.files.getPtr("phish.list").?.items[header_size + 77] ^= 0x10;
    fs.files.getPtr("phish.list").?.items.len -= 8;
    try testing.expect(readList(&fs, "phish", &room, null) == null);
}
