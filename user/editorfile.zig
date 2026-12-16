//! Text-file IO through an explicitly granted directory view. No ambient paths.
//! Saves stage a sibling with O_EXCL, flush its contents, then use the service's
//! atomic rename-replace and durability barrier. The destination is never opened
//! for writing or truncated. An unsuccessful final barrier is explicitly uncertain.
const std = @import("std");
const shared = @import("shared");
const fs = @import("fsclient.zig");
const usys = @import("usys.zig");

pub const max_bytes = 256 * 1024;
pub const max_path = 256;
pub const Error = error{
    BadPath,
    NotFound,
    ReadOnly,
    NoSpace,
    NotText,
    TooLarge,
    NotFile,
    Unavailable,
    TemporaryFileBusy,
    CommitUncertain,
    NotPicture,
};

pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.BadPath => "Use a relative path within this folder.",
        error.NotFound => "The file or its folder was not found.",
        error.ReadOnly => "This folder is read-only.",
        error.NoSpace => "There is not enough space to save this file.",
        error.NotText => "This file is not valid UTF-8 text.",
        error.TooLarge => "The editor supports files up to 256 KB.",
        error.NotFile => "Choose a regular file, not a folder or symbolic link.",
        error.Unavailable => "The filesystem is unavailable. Your edits are still here.",
        error.TemporaryFileBusy => "Unable to reserve a temporary file. Try saving again.",
        error.CommitUncertain => "The file was replaced, but its disk flush failed. Keep your edits and retry.",
        error.NotPicture => "This file is not a PNG, JPEG or GIF picture.",
    };
}

fn convert(err: shared.FsErr) Error {
    return switch (err) {
        .denied => error.ReadOnly,
        .not_found => error.NotFound,
        .no_space => error.NoSpace,
        .bad_path => error.BadPath,
        .exists => error.TemporaryFileBusy,
        else => error.Unavailable,
    };
}

/// Reject empty/absolute paths, traversal, control bytes and oversized names.
/// The view service independently resolves intermediate symlinks within its root.
pub fn validatePath(path: []const u8) Error!void {
    if (path.len == 0 or path.len > max_path or !std.unicode.utf8ValidateSlice(path)) return error.BadPath;
    for (path) |byte| if (byte < 0x20 or byte == 0x7f) return error.BadPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 56 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.BadPath;
    }
}

pub fn validateText(data: []const u8) Error!void {
    if (data.len > max_bytes) return error.TooLarge;
    if (!mostlyUtf8(data)) return error.NotText;
}

/// Text is UTF-8 with no NUL, allowing a few bytes that are not UTF-8 —
/// at most one in sixteen: an old file's Latin-1 letters, a stray byte
/// from a tool. The Editor keeps such a byte as it is, shows it as
/// U+FFFD, and saves it back unchanged (2026-12-16; before, one such
/// byte refused the file). A picture, an archive or a program has NULs
/// or far more than that, and is still not text.
pub fn mostlyUtf8(data: []const u8) bool {
    if (std.mem.indexOfScalar(u8, data, 0) != null) return false;
    var bad: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        if (data[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(data[i]) catch 0;
        if (n == 0 or i + n > data.len or !std.unicode.utf8ValidateSlice(data[i .. i + n])) {
            bad += 1;
            i += 1;
        } else i += n;
    }
    return bad * 16 <= data.len;
}

/// Whether the start of a file (`head`, which may end inside a
/// character) could be text: no NUL, and UTF-8 but for an incomplete
/// sequence at its very end. How a file too large to load is told
/// apart from one that is not text at all, so that a picture, an
/// archive or a program says "not text" and not "too large for the
/// Editor", which would mean it could be opened if it were smaller.
pub fn headIsText(head: []const u8) bool {
    if (std.mem.indexOfScalar(u8, head, 0) != null) return false;
    var end = head.len;
    // At most three bytes of a sequence the head cut short.
    var back: usize = 0;
    while (end > 0 and back < 3 and head[end - 1] & 0xc0 == 0x80) : (back += 1) end -= 1;
    if (end > 0 and head[end - 1] >= 0xc0) {
        const lead = head[end - 1];
        const need: usize = if (lead & 0xe0 == 0xc0) 2 else if (lead & 0xf0 == 0xe0) 3 else if (lead & 0xf8 == 0xf0) 4 else 0;
        if (need > back + 1) end -= 1 else end = head.len;
    } else end = head.len;
    return mostlyUtf8(head[0..end]);
}

/// What a staged part is: text, checked as a document is, or bytes,
/// written as they come (`shared.picker.SaveKind`).
pub const PartKind = enum { text, bytes };

/// What a picture broker asks of a file before it offers it: a regular
/// file, not larger than a picture may be, that begins as a PNG, a JPEG
/// or a GIF does. Nothing is decoded here: the broker holds the user's
/// home, and a picture's decoder belongs in the program that shows it.
pub fn checkPicture(chan: u64, buf: [*]u8, path: []const u8) Error!u64 {
    try validatePath(path);
    if (chan == 0) return error.Unavailable;
    const st = switch (fs.fsStatR(chan, buf, path)) {
        .ok => |value| value,
        .err => |err| return convert(err),
    };
    if (st.typ != @intFromEnum(shared.FsType.file)) return error.NotFile;
    if (st.size > shared.picker.max_picture_bytes) return error.TooLarge;
    var head: [8]u8 = @splat(0);
    const n = try readPiece(chan, buf, path, 0, &head);
    const png = n >= 8 and std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n");
    const jpeg = n >= 3 and head[0] == 0xff and head[1] == 0xd8 and head[2] == 0xff;
    const gif = n >= 6 and (std.mem.eql(u8, head[0..6], "GIF87a") or std.mem.eql(u8, head[0..6], "GIF89a"));
    if (!png and !jpeg and !gif) return error.NotPicture;
    return st.size;
}

/// Up to `dst.len` bytes of a file from `off`: how many there were.
pub fn readPiece(chan: u64, buf: [*]u8, path: []const u8, off: u64, dst: []u8) Error!usize {
    const fd = switch (fs.fsOpen(chan, buf, path, 0)) {
        .fd => |value| value,
        .err => |err| return convert(err),
    };
    defer fs.fsClose(chan, fd);
    var got: usize = 0;
    while (got < dst.len) {
        const want = @min(shared.fs_max_io, dst.len - got);
        const n = fs.fsReadAt(chan, fd, off + got, want) orelse return error.Unavailable;
        if (n > want) return error.Unavailable;
        if (n == 0) break;
        @memcpy(dst[got .. got + n], buf[0..n]);
        got += n;
    }
    return got;
}

/// `dst` is scratch storage: failure can alter it, so only replace the document
/// after success. `buf` is this view's attached fs_buf_pages shared buffer.
pub fn load(chan: u64, buf: [*]u8, path: []const u8, dst: []u8) Error![]const u8 {
    try validatePath(path);
    if (chan == 0) return error.Unavailable;
    const st = switch (fs.fsStatR(chan, buf, path)) {
        .ok => |value| value,
        .err => |err| return convert(err),
    };
    if (st.typ != @intFromEnum(shared.FsType.file)) return error.NotFile;
    if (st.size > @min(dst.len, max_bytes)) {
        // Too large either way; but a file that is not text is said to
        // be that, whatever its size.
        var head: [512]u8 = undefined;
        const n = readPiece(chan, buf, path, 0, &head) catch return error.TooLarge;
        return if (headIsText(head[0..n])) error.TooLarge else error.NotText;
    }
    const fd = switch (fs.fsOpen(chan, buf, path, 0)) {
        .fd => |value| value,
        .err => |err| return convert(err),
    };
    defer fs.fsClose(chan, fd);
    const capacity = @min(dst.len, max_bytes);
    var off: usize = 0;
    while (true) {
        // Probe one byte beyond capacity to catch growth after stat as well.
        const want = @min(shared.fs_max_io, capacity - off + 1);
        const n = fs.fsReadAt(chan, fd, off, want) orelse return error.Unavailable;
        if (n > want) return error.Unavailable;
        if (n == 0) break;
        if (n > capacity - off) return error.TooLarge;
        @memcpy(dst[off .. off + n], buf[0..n]);
        off += n;
    }
    try validateText(dst[0..off]);
    return dst[0..off];
}

/// On success the replacement is durable. On any failure keep the document
/// dirty. CommitUncertain means replacement succeeded but durability is unknown.
/// A crashed process may leave a .medit-* staging file; we never adopt or delete
/// another process's staging file. Save As overwrite confirmation belongs to UI.
pub fn save(chan: u64, buf: [*]u8, path: []const u8, data: []const u8) Error!void {
    try validatePath(path);
    try validateText(data);
    var temporary: [max_path]u8 = undefined;
    const reserved = try reserve(chan, buf, path, ".medit-", &temporary);
    const fd = reserved.fd;
    const temp = reserved.temp;
    defer fs.fsClose(chan, fd);
    var replaced = false;
    defer if (!replaced) {
        _ = fs.fsDelete(chan, buf, temp);
    };
    var off: usize = 0;
    while (off < data.len) {
        const end = @min(data.len, off + shared.fs_max_io);
        @memcpy(buf[0 .. end - off], data[off..end]);
        switch (usys.callTyped(shared.FsReq, shared.FsResp, chan, .{ .write = .{ .fd = fd, .off = off, .len = end - off } }, 0)) {
            .ok => |rep| switch (rep) {
                .num => |written| if (written.n != end - off) return error.Unavailable,
                .fs_err => |err| return convert(std.enums.fromInt(shared.FsErr, err.code) orelse .io),
                else => return error.Unavailable,
            },
            .err => return error.Unavailable,
        }
        off = end;
    }
    switch (fs.fsSyncR(chan)) {
        .ok => {},
        .err => |err| return convert(err),
    }
    switch (fs.fsRenameR(chan, buf, temp, path)) {
        .ok => replaced = true,
        .err => |err| return convert(err),
    }
    switch (fs.fsSyncR(chan)) {
        .ok => {},
        .err => return error.CommitUncertain,
    }
}

/// An exclusive new sibling of `path`, named `prefix` and a token, in
/// `out`: the file a save writes before it is renamed over the name.
/// The volume must be writable and `path`, if it is there, a file.
fn reserve(chan: u64, buf: [*]u8, path: []const u8, prefix: []const u8, out: *[max_path]u8) Error!struct { fd: u64, temp: []const u8 } {
    if (chan == 0) return error.Unavailable;
    const volume = fs.fsStatfs(chan) orelse return error.Unavailable;
    if (volume.read_only) return error.ReadOnly;
    switch (fs.fsStatR(chan, buf, path)) {
        .ok => |st| if (st.typ != @intFromEnum(shared.FsType.file)) return error.NotFile,
        .err => |err| if (err != .not_found) return convert(err),
    }
    const parent_len = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
    @memcpy(out[0..parent_len], path[0..parent_len]);
    const token = usys.cycles();
    for (0..16) |attempt| {
        const suffix = std.fmt.bufPrint(out[parent_len..], "{s}{x}-{x}", .{ prefix, token, attempt }) catch return error.BadPath;
        const temp = out[0 .. parent_len + suffix.len];
        switch (fs.fsOpen(chan, buf, temp, 3)) {
            .fd => |value| return .{ .fd = value, .temp = temp },
            .err => |err| if (err != .exists) return convert(err),
        }
    }
    return error.TemporaryFileBusy;
}

/// A save written in parts whose name is taken only at the end: an
/// empty exclusive sibling of `path` (its name into `out`), which the
/// parts are added to with `append` and which `commitStaged` renames
/// over `path` — so a save stopped in the middle (cancelled, failed,
/// its writer gone) leaves nothing under the name, and `discard`
/// removes the sibling. The prefix says whose it is.
pub fn stage(chan: u64, buf: [*]u8, path: []const u8, out: *[max_path]u8) Error![]const u8 {
    try validatePath(path);
    const reserved = try reserve(chan, buf, path, ".saving-", out);
    fs.fsClose(chan, reserved.fd);
    return reserved.temp;
}

/// The staged file becomes `path`, durably: flushed, renamed over the
/// name (replacing a file there, which the user confirmed in the
/// dialog), flushed again. A failed rename leaves the sibling for the
/// caller to discard; a failed last flush is CommitUncertain.
pub fn commitStaged(chan: u64, buf: [*]u8, temp: []const u8, path: []const u8) Error!void {
    try validatePath(path);
    switch (fs.fsSyncR(chan)) {
        .ok => {},
        .err => |err| return convert(err),
    }
    switch (fs.fsRenameR(chan, buf, temp, path)) {
        .ok => {},
        .err => |err| return convert(err),
    }
    switch (fs.fsSyncR(chan)) {
        .ok => {},
        .err => return error.CommitUncertain,
    }
}

/// Remove a staged file that will not be committed.
pub fn discard(chan: u64, buf: [*]u8, temp: []const u8) bool {
    if (chan == 0 or temp.len == 0) return false;
    return fs.fsDelete(chan, buf, temp) == .ok;
}

/// Add a part to the end of an existing file (a large save's later
/// parts, a staged save's), and commit when `last`. The file must be a
/// file already. A `text` part is checked as a document is; a `bytes`
/// part (a staged save begun as bytes) only for its size.
pub fn append(chan: u64, buf: [*]u8, path: []const u8, data: []const u8, last: bool, kind: PartKind) Error!void {
    try validatePath(path);
    switch (kind) {
        .text => try validateText(data),
        .bytes => if (data.len > max_bytes) return error.TooLarge,
    }
    if (chan == 0) return error.Unavailable;
    const st = switch (fs.fsStatR(chan, buf, path)) {
        .ok => |st| st,
        .err => |err| return convert(err),
    };
    if (st.typ != @intFromEnum(shared.FsType.file)) return error.NotFile;
    const fd = switch (fs.fsOpen(chan, buf, path, 0)) {
        .fd => |value| value,
        .err => |err| return convert(err),
    };
    defer fs.fsClose(chan, fd);
    var off: usize = 0;
    while (off < data.len) {
        const end = @min(data.len, off + shared.fs_max_io);
        switch (fs.fsWriteAtR(chan, buf, fd, st.size + off, data[off..end])) {
            .ok => {},
            .err => |err| return convert(err),
        }
        off = end;
    }
    if (last) switch (fs.fsSyncR(chan)) {
        .ok => {},
        .err => return error.CommitUncertain,
    };
}

test "editor file paths stay relative and text stays valid" {
    try validatePath("notes/hello world.txt");
    try validatePath("日記.txt");
    try std.testing.expectError(error.BadPath, validatePath(&([_]u8{'a'} ** 57)));
    for ([_][]const u8{ "", "/home/note", "../note", "notes/../note", "notes/./note", "notes//note", "notes/", "a\x00b", "a\nb", "\xff" }) |path| {
        try std.testing.expectError(error.BadPath, validatePath(path));
    }
    try validateText("Hello, 世界\n");
    try validateText("");
    try std.testing.expectError(error.NotText, validateText("a\x00b"));
    try std.testing.expectError(error.NotText, validateText("\xc0\x80"));
    try std.testing.expectError(error.NotText, validateText("\xf0\x9f"));
    try std.testing.expectError(error.TooLarge, validateText(&([_]u8{'a'} ** (max_bytes + 1))));
    // A Latin-1 file: a few bytes that are not UTF-8 are still text.
    try validateText("Caf\xe9 au lait, cr\xe8me br\xfbl\xe9e: the menu of an old file, written before UTF-8 was the rule here.\n");
    try std.testing.expectError(error.NotText, validateText("\xe9\xe8\xfb\xe9 short"));
}

test "the head of a file says whether it could be text" {
    try std.testing.expect(headIsText("Hello, 世界\n"));
    try std.testing.expect(headIsText(""));
    // Cut inside a character: still text.
    try std.testing.expect(headIsText("Gr\xc3"));
    try std.testing.expect(headIsText("a\xe4\xb8"));
    try std.testing.expect(headIsText("a\xf0\x9f\x98"));
    // A picture, an archive, a program: not text.
    try std.testing.expect(!headIsText("\x89PNG\r\n\x1a\n\x00\x00"));
    try std.testing.expect(!headIsText("PK\x03\x04\x14\x00"));
    try std.testing.expect(!headIsText("\x7fELF\x02\x01\x01\x00\x00"));
    try std.testing.expect(!headIsText("a\xff b"));
    try std.testing.expect(!headIsText("a\xc3 b"));
    // A lone continuation byte at the end is not a cut character.
    try std.testing.expect(!headIsText("ab\x80"));
}
