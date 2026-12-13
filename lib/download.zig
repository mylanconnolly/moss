//! A browser download's pure parts, host-tested: where a part of a
//! streamed save may be cut, how large a download may be, what a file
//! is called before the user names it, and the sentences a download
//! ends with. The download itself is the window's broker's job
//! (user/guidownload.zig); the bytes reach the chosen file through the
//! document broker, a part at a time. A download is saved as bytes,
//! cut anywhere; a part of a save made as text is checked by that
//! broker as a document is, and must never end inside a character.
const std = @import("std");

/// What a staged save's parts are, as the document broker is told
/// (`shared.picker.SaveKind`): text, checked part by part, or bytes.
pub const Kind = enum { text, bytes };

/// The most a download may be. It is not the page-resource cap (24 MB,
/// `shared.web.max_resource`): that bounds what a page holds whole in
/// its arena, and a download holds no whole body anywhere, only a part
/// of 64 KiB at a time. What really bounds a download is the room on
/// the volume it is saved to, and running out of it ends the download
/// with a sentence and nothing kept. This limit is a guard against a
/// body that never ends (a chunked or unframed answer from a broken or
/// hostile server) quietly filling the user's home: well above any file
/// a person downloads to this system today (an installer image is one
/// or two gigabytes), small enough that a runaway stops on its own.
pub const max_bytes: u64 = 4 << 30;
/// `max_bytes` in words, for the sentences.
pub const max_words = "4 GB";

/// How many of `bytes` can go as a part now, for a save of `kind`: a
/// bytes save sends them all; a text save holds back a character cut
/// short at the end (`textCut`).
pub fn partCut(kind: Kind, bytes: []const u8) usize {
    return switch (kind) {
        .bytes => bytes.len,
        .text => textCut(bytes),
    };
}

/// How many of `bytes` can go as a part now: all of them, less an
/// incomplete UTF-8 sequence at the end (at most three bytes), which
/// waits for the bytes after it. Bytes that are not UTF-8 at all are
/// not held back: the document broker refuses the part, which is the
/// answer for a file that is not text.
pub fn textCut(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    // Walk back over at most three continuation bytes to the lead.
    var i: usize = bytes.len;
    var back: usize = 0;
    while (i > 0 and back < 4) {
        i -= 1;
        back += 1;
        const b = bytes[i];
        if (b & 0xc0 == 0x80) continue; // a continuation byte
        const need: usize = if (b & 0x80 == 0) 1 else if (b & 0xe0 == 0xc0) 2 else if (b & 0xf0 == 0xe0) 3 else if (b & 0xf8 == 0xf0) 4 else return bytes.len;
        return if (back < need) i else bytes.len;
    }
    return bytes.len;
}

/// The longest name a suggestion may be: the document broker takes a
/// basename of at most 56 bytes, the longest part of a path the home's
/// views take.
pub const max_name = 56;

/// What to call a download before the user names it in the Save
/// dialog: the URL's last path segment, without its query or fragment,
/// its %-escapes decoded (as a person would read the name), then made
/// safe, since every byte of it is the network's: a path separator
/// (`/` or `\`, which an escape can carry) or `:` becomes `_`; control
/// characters (C0, DEL, C1) go; a byte that is not UTF-8 becomes `_`;
/// leading dots and spaces go (no hidden file, never `.` or `..`), as
/// do trailing spaces; at most `max_name` bytes, cut on a character's
/// boundary and keeping a short extension; "download" when nothing is
/// left. It is only offered: the user names the file in the dialog,
/// and the document broker takes a plain basename and nothing else.
pub fn suggestName(url: []const u8, out: []u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |at| rest = rest[at + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "?#")) |at| rest = rest[0..at];
    const slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return copyName("download", out);
    const seg = rest[slash + 1 ..];
    // Decoded: never longer than the segment, and a URL the browser
    // keeps is at most 2 KB.
    var raw: [2048]u8 = undefined;
    var rn: usize = 0;
    var i: usize = 0;
    while (i < seg.len and rn < raw.len) {
        if (seg[i] == '%' and i + 2 < seg.len) {
            const hi = std.fmt.charToDigit(seg[i + 1], 16) catch 16;
            const lo = std.fmt.charToDigit(seg[i + 2], 16) catch 16;
            if (hi < 16 and lo < 16) {
                raw[rn] = hi * 16 + lo;
                rn += 1;
                i += 3;
                continue;
            }
        }
        raw[rn] = seg[i];
        rn += 1;
        i += 1;
    }
    // Made safe, a character at a time.
    var clean: [2048]u8 = undefined;
    var cn: usize = 0;
    i = 0;
    while (i < rn) {
        const b = raw[i];
        const len: usize = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (len == 0 or i + len > rn or !std.unicode.utf8ValidateSlice(raw[i .. i + len])) {
            clean[cn] = '_'; // not UTF-8
            cn += 1;
            i += 1;
            continue;
        }
        if (len == 1) {
            if (b == '/' or b == '\\' or b == ':') {
                clean[cn] = '_';
                cn += 1;
            } else if (b >= 0x20 and b != 0x7f) {
                clean[cn] = b;
                cn += 1;
            }
        } else if (!(len == 2 and b == 0xc2 and raw[i + 1] < 0xa0)) {
            // Anything but a C1 control (U+0080..U+009F, c2 80..c2 9f).
            @memcpy(clean[cn .. cn + len], raw[i .. i + len]);
            cn += len;
        }
        i += len;
    }
    var name: []const u8 = std.mem.trimStart(u8, clean[0..cn], ". ");
    name = std.mem.trimEnd(u8, name, " ");
    if (name.len == 0) return copyName("download", out);
    const limit = @min(max_name, out.len);
    if (name.len <= limit) return copyName(name, out);
    // Too long: the stem is cut, a short extension kept.
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const ext: []const u8 = if (dot) |d| (if (d > 0 and name.len - d <= 12 and name.len - d < limit) name[d..] else "") else "";
    const stem = name[0 .. name.len - ext.len];
    const keep = charCut(stem, limit - ext.len);
    @memcpy(out[0..keep], stem[0..keep]);
    @memcpy(out[keep .. keep + ext.len], ext);
    return out[0 .. keep + ext.len];
}

/// How many of `s`'s first bytes, at most `max`, end on a character's
/// boundary (`s` is valid UTF-8).
fn charCut(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

fn copyName(name: []const u8, out: []u8) []const u8 {
    const n = charCut(name, out.len);
    @memcpy(out[0..n], name[0..n]);
    return out[0..n];
}

/// Why the broker would not open a URL, in a sentence that finishes
/// "Not saved: …" (the broker's refusal codes, `shared.web.RefuseCode`
/// by name).
pub fn refusalSentence(code: []const u8) []const u8 {
    const is = std.mem.eql;
    if (is(u8, code, "bad_url")) return "the address is not one the browser can fetch.";
    if (is(u8, code, "scheme")) return "only http and https addresses are fetched.";
    if (is(u8, code, "resolve")) return "the site's name was not found.";
    if (is(u8, code, "connect")) return "the site could not be reached.";
    if (is(u8, code, "redirects")) return "the site redirected too many times.";
    if (is(u8, code, "too_large")) return too_large;
    if (is(u8, code, "policy")) return "the browser's policy does not allow it.";
    if (is(u8, code, "protocol")) return "the site's answer could not be read.";
    if (is(u8, code, "memory")) return "the browser ran out of room for the request.";
    return "the site could not be reached.";
}

/// The sentence for a download larger than `max_bytes`, whether the
/// site said so before the body or the body grew past it.
pub const too_large = "the file is larger than the browser downloads (" ++ max_words ++ ").";

/// Whether a progress report is worth sending now: a change of state
/// always is; bytes alone only after `every_ms` since the last.
pub fn progressDue(last_ms: u64, now_ms: u64, every_ms: u64) bool {
    return now_ms -% last_ms >= every_ms;
}

test "a part ends on a character's boundary" {
    try std.testing.expectEqual(@as(usize, 0), textCut(""));
    try std.testing.expectEqual(@as(usize, 5), textCut("hello"));
    // "ü" is c3 bc; cut after c3, the lead waits.
    try std.testing.expectEqual(@as(usize, 2), textCut("Gr\xc3"));
    try std.testing.expectEqual(@as(usize, 4), textCut("Gr\xc3\xbc"));
    // "世" is e4 b8 96.
    try std.testing.expectEqual(@as(usize, 1), textCut("a\xe4"));
    try std.testing.expectEqual(@as(usize, 1), textCut("a\xe4\xb8"));
    try std.testing.expectEqual(@as(usize, 4), textCut("a\xe4\xb8\x96"));
    // "✓"-sized and four-byte: "😀" is f0 9f 98 80.
    try std.testing.expectEqual(@as(usize, 1), textCut("a\xf0\x9f\x98"));
    try std.testing.expectEqual(@as(usize, 5), textCut("a\xf0\x9f\x98\x80"));
    // Not UTF-8: nothing is held back (the broker answers for it).
    try std.testing.expectEqual(@as(usize, 3), textCut("a\x80\x80"));
    try std.testing.expectEqual(@as(usize, 2), textCut("a\xff"));
}

test "every cut of a text joins back to the text" {
    const text = "Grüße, 世界 — moss ✓ 😀 end\n" ** 9;
    var part: usize = 1;
    while (part < 40) : (part += 1) {
        var joined: [text.len]u8 = undefined;
        var sent: usize = 0; // bytes sent as parts
        var off: usize = 0; // bytes arrived
        while (off < text.len) {
            off += @min(part, text.len - off);
            const window = text[sent..off];
            const n = if (off == text.len) window.len else textCut(window);
            try std.testing.expect(std.unicode.utf8ValidateSlice(window[0..n]));
            @memcpy(joined[sent .. sent + n], window[0..n]);
            sent += n;
        }
        try std.testing.expectEqualStrings(text, joined[0..sent]);
    }
}

test "a download's name before the user names it" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("notes.download", suggestName("http://www.moss.test:8080/notes.download", &b));
    try std.testing.expectEqualStrings("a.txt", suggestName("https://x.test/dir/a.txt?x=1#y", &b));
    try std.testing.expectEqualStrings("download", suggestName("https://x.test/", &b));
    try std.testing.expectEqualStrings("download", suggestName("https://x.test", &b));
    try std.testing.expectEqualStrings("download", suggestName("https://x.test/..", &b));
    try std.testing.expectEqualStrings("a_b", suggestName("https://x.test/a\\b", &b));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("long", suggestName("https://x.test/longname.txt", &small));
}

test "a suggested name is made safe: the network chose every byte of it" {
    var b: [64]u8 = undefined;
    // %-escapes are read as a person reads them.
    try std.testing.expectEqualStrings("My report.pdf", suggestName("http://x.test/My%20report.pdf", &b));
    try std.testing.expectEqualStrings("Grüße.txt", suggestName("http://x.test/Gr%C3%BC%C3%9Fe.txt", &b));
    // A separator an escape carries is not one: no path leaves the name.
    try std.testing.expectEqualStrings("_x", suggestName("http://x.test/%2e%2e%2fx", &b));
    try std.testing.expectEqualStrings("_x", suggestName("http://x.test/..%2Fx", &b));
    try std.testing.expectEqualStrings("a_b_c", suggestName("http://x.test/a%5Cb%2Fc", &b));
    try std.testing.expectEqualStrings("C__x", suggestName("http://x.test/C%3A%5Cx", &b));
    // No hidden file, never "." or "..".
    try std.testing.expectEqualStrings("bashrc", suggestName("http://x.test/.bashrc", &b));
    try std.testing.expectEqualStrings("download", suggestName("http://x.test/%2e%2e", &b));
    try std.testing.expectEqualStrings("download", suggestName("http://x.test/%20.%20", &b));
    try std.testing.expectEqualStrings("a b", suggestName("http://x.test/%20a%20b%20%20", &b));
    // Control characters go: C0, DEL, C1, a line break, an escape.
    try std.testing.expectEqualStrings("ab.txt", suggestName("http://x.test/a%00%01%0a%0d%1b%7fb.txt", &b));
    try std.testing.expectEqualStrings("ab", suggestName("http://x.test/a%C2%85%C2%9Fb", &b));
    try std.testing.expectEqualStrings("a\u{a0}b", suggestName("http://x.test/a%C2%A0b", &b));
    // Bytes that are not UTF-8 are not kept as they are.
    try std.testing.expectEqualStrings("a_b", suggestName("http://x.test/a%FFb", &b));
    try std.testing.expectEqualStrings("a__", suggestName("http://x.test/a%E4%B8", &b));
    // The browser drill's hostile name.
    try std.testing.expectEqualStrings("_.huge.bin", suggestName("http://www.moss.test:8081/%2e%2e%2f.huge%01%0a.bin", &b));
    // An escape cut short or not hex is kept as it came.
    try std.testing.expectEqualStrings("a%2", suggestName("http://x.test/a%2", &b));
    try std.testing.expectEqualStrings("a%zz", suggestName("http://x.test/a%zz", &b));
}

test "a long suggested name is cut on a character, keeping its extension" {
    var b: [128]u8 = undefined;
    const got = suggestName("http://x.test/" ++ ("a" ** 70) ++ ".tar.gz", &b);
    try std.testing.expectEqual(@as(usize, max_name), got.len);
    try std.testing.expect(std.mem.endsWith(u8, got, ".gz"));
    // A cut never splits a character: every name is UTF-8.
    const w = suggestName("http://x.test/" ++ ("%E4%B8%96" ** 30), &b);
    try std.testing.expect(std.unicode.utf8ValidateSlice(w));
    try std.testing.expectEqual(@as(usize, 54), w.len);
    // No dot, or an extension too long to keep: the end is cut.
    try std.testing.expectEqual(@as(usize, max_name), suggestName("http://x.test/" ++ ("b" ** 80), &b).len);
    const odd = suggestName("http://x.test/x." ++ ("c" ** 80), &b);
    try std.testing.expectEqual(@as(usize, max_name), odd.len);
    try std.testing.expect(std.mem.startsWith(u8, odd, "x.ccc"));
}

test "a part of a bytes save is cut anywhere, of a text save on a character" {
    try std.testing.expectEqual(@as(usize, 3), partCut(.bytes, "Gr\xc3"));
    try std.testing.expectEqual(@as(usize, 2), partCut(.text, "Gr\xc3"));
    try std.testing.expectEqual(@as(usize, 4), partCut(.bytes, "\x00\xff\xf0\x9f"));
    try std.testing.expectEqualStrings("the file is larger than the browser downloads (4 GB).", refusalSentence("too_large"));
    try std.testing.expectEqual(@as(u64, 4294967296), max_bytes);
}

test "the sentences a refusal ends with" {
    try std.testing.expectEqualStrings("the site's name was not found.", refusalSentence("resolve"));
    try std.testing.expectEqualStrings("the site could not be reached.", refusalSentence("anything"));
    try std.testing.expect(progressDue(0, 600, 500));
    try std.testing.expect(!progressDue(400, 600, 500));
}
