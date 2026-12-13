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
    if (std.mem.indexOfScalar(u8, data, 0) != null or !std.unicode.utf8ValidateSlice(data)) return error.NotText;
}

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
    if (st.size > @min(dst.len, max_bytes)) return error.TooLarge;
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

/// Add text to the end of an existing document (a large save's later
/// parts), and commit when `last`. The file must be a file already.
pub fn append(chan: u64, buf: [*]u8, path: []const u8, data: []const u8, last: bool) Error!void {
    try validatePath(path);
    try validateText(data);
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
}
