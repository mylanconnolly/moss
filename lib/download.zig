//! A browser download's pure parts, host-tested: where a part of a
//! streamed text may be cut, what a file is called before the user
//! names it, and the sentences a download ends with. The download
//! itself is the window's broker's job (user/guidownload.zig); the
//! bytes reach the chosen file through the document broker, which
//! saves UTF-8 text a part at a time and checks every part, so a
//! part must never end inside a character.
const std = @import("std");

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

/// What to call a download before the user names it in the Save
/// dialog: the URL's last path segment without its query or fragment,
/// with only the bytes a file name may hold; "download" when the URL
/// names none.
pub fn suggestName(url: []const u8, out: []u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |at| rest = rest[at + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "?#")) |at| rest = rest[0..at];
    const slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return copyName("download", out);
    const seg = rest[slash + 1 ..];
    var n: usize = 0;
    for (seg) |c| {
        if (n == out.len or n == 56) break;
        if (c < 0x20 or c == 0x7f or c == '\\' or c == ':') continue;
        out[n] = c;
        n += 1;
    }
    // A name made only of dots is no name.
    if (n == 0 or std.mem.trim(u8, out[0..n], ".").len == 0) return copyName("download", out);
    return out[0..n];
}

fn copyName(name: []const u8, out: []u8) []const u8 {
    const n = @min(name.len, out.len);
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
    if (is(u8, code, "too_large")) return "the file is larger than the browser fetches (24 MB).";
    if (is(u8, code, "policy")) return "the browser's policy does not allow it.";
    if (is(u8, code, "protocol")) return "the site's answer could not be read.";
    if (is(u8, code, "memory")) return "the browser ran out of room for the request.";
    return "the site could not be reached.";
}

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
    try std.testing.expectEqualStrings("ab", suggestName("https://x.test/a\\b", &b));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("long", suggestName("https://x.test/longname.txt", &small));
}

test "the sentences a refusal ends with" {
    try std.testing.expectEqualStrings("the site's name was not found.", refusalSentence("resolve"));
    try std.testing.expectEqualStrings("the site could not be reached.", refusalSentence("anything"));
    try std.testing.expect(progressDue(0, 600, 500));
    try std.testing.expect(!progressDue(400, 600, 500));
}
