//! The filesystem commands every mshl host shares — msh and mshrun —
//! over the view protocol: each turns a typed reply into a value (a
//! table, a record, a string, nothing) and never text parsed out of a
//! service. The host says where a path lives (`Fs.resolve`: one view,
//! or a view plus mounted shares), which channel `sync`/`df` talk to,
//! and which stores `use name` may read a module from.
//!
//! Every command has a SIGNATURE (`signature`): its arguments, its
//! input and its answer as shapes, the answer's derived from the
//! protocol types it is built from (`Stat`, `Df`, `shared.FsErr`) so the
//! declared shape and the value cannot drift. What the filesystem
//! decides — a path that is not there, a view that is read-only — is a
//! RESULT (`ok v` / `err not_found`), the error a word from the
//! protocol's own enumeration; misuse (a wrong argument) is a typed
//! error the interpreter raises from the signature before the call.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const fsc = @import("fsclient.zig");
const loader = @import("loader.zig");
const mshl = @import("mosslib").mshl;
const sizes = @import("shared").sizes;
const Value = mshl.Value;
const Shape = mshl.Shape;
const Param = mshl.Param;
const Signature = mshl.Signature;

/// Where a path lives: a view's channel and buffer, and the path in it.
pub const Target = struct { chan: u64, buf: [*]u8, path: []const u8 };

/// A program store: a view whose root is an `img/` directory.
pub const Store = struct { chan: u64, buf: [*]u8, name: []const u8 };

pub const Fs = struct {
    resolve: *const fn (it: *mshl.Interp, path: []const u8) mshl.Error!Target,
    /// The channel `sync` and `df` address (the host's main view).
    root: u64,
    /// A host-provided, capability-scoped selected-document handoff.
    edit: ?*const fn (u64, [*]u8, []const u8) ?[]const u8 = null,
    /// The same for a picture, to the viewer.
    show: ?*const fn (u64, [*]u8, []const u8) ?[]const u8 = null,
    /// The stores `use NAME` consults, in order (the user's own, then
    /// the system's); absent ones are null.
    stores: []const ?Store = &.{},
    // Capability-scoped views, when the host supports them. `derive` mints
    // a narrower (subtree, optionally read-only) view of the *current* view
    // and makes it the active one — `fs-derive`; `leave` revokes it and
    // restores the parent — `fs-leave`; `depth` is how many are stacked —
    // `fs-derived`. Null host = the commands say the host cannot scope views.
    derive: ?*const fn (it: *mshl.Interp, path: []const u8, ro: bool) mshl.Error!bool = null,
    leave: ?*const fn (it: *mshl.Interp) mshl.Error!bool = null,
    depth: ?*const fn () usize = null,
};

// ------------------------------------------------------------ the shapes
//
// What the commands answer, as Zig types: the value is built from the
// same definition (`toValue`) the shape is derived from (`shapeOf`).

/// One entry, as `stat` answers and `ls` lists.
pub const Stat = struct { name: []const u8, type: shared.FsType, size: i64, mtime: i64 };
/// `df`.
/// `free` and `total` are bytes, what `fmt-size` takes; the `_kb`
/// pair is the older spelling, kept for the scripts that use it.
/// `used` is what the volume itself holds. For a home with no limit
/// `total` is the whole disk and `free` what the disk has left, which
/// other homes use too: `used` is this one's alone.
pub const Df = struct { used: i64, free: i64, total: i64, free_kb: i64, total_kb: i64, encrypted: bool, read_only: bool, compression: shared.FsCompression };
/// `recompress`.
pub const Recompressed = struct { files: i64, kb: i64 };
const recompress_result = mshl.resultShape(mshl.shapeOf(Recompressed), fs_err);
const compression_shape = mshl.shapeOf(shared.FsCompression);
const compression_result = mshl.resultShape(compression_shape, fs_err);

const fs_err = mshl.shapeOf(shared.FsErr);
const stat_result = mshl.resultShape(mshl.shapeOf(Stat), fs_err);
const ls_result = mshl.resultShape(mshl.shapeOf([]const Stat), fs_err);
const text_result = mshl.resultShape(.string, fs_err);
const done_result = mshl.resultShape(.nothing, fs_err);
const lines_result = mshl.resultShape(.{ .list_of = &.string }, fs_err);
const module_err = blk: {
    const alts = [_]Shape{ .{ .word = "not_a_module" }, .{ .word = "bad_digest" }, fs_err };
    break :blk Shape{ .one_of = &alts };
};
const module_result = mshl.resultShape(.string, module_err);
const df_shape = mshl.shapeOf(Df);
/// `digest`'s answer: a file's size and SHA-256, as hex.
const Digest = struct { size: i64, sha256: []const u8 };
const digest_result = mshl.resultShape(mshl.shapeOf(Digest), fs_err);
const path_param = Param{ .name = "path", .shape = .string };

pub const command_names = [_][]const u8{ "ls", "tree", "cat", "open", "read-lines", "write", "append", "save", "stat", "mkdir", "rm", "mv", "ln", "readlink", "sync", "df", "fs-compression", "recompress", "source", "module", "fs-rows", "fs-parent", "fs-derive", "fs-leave", "fs-derived", "edit-file", "view-file", "fmt-size", "digest" };

// `fs-rows` returns rows ready for the GUI `list` widget: `{ id, cells, icon }`
// where cells are display strings (name, friendly kind, human size), directories first then alphabetical. Built with
// arena strings so a GUI can hold the rows across renders (unlike a
// `map`-built value, which lives in a reclaimed call scope).
const rows_result = mshl.resultShape(.list, fs_err);
const edit_result = mshl.resultShape(.nothing, .string);

/// The signature of a file command; null when the name is not one.
pub fn signature(name: []const u8) ?Signature {
    if (is(name, "edit-file") or is(name, "view-file")) return .{ .params = &.{path_param}, .ret = edit_result };
    if (is(name, "ls")) return .{ .params = &.{.{ .name = "path", .shape = .string, .optional = true }}, .ret = ls_result };
    if (is(name, "tree")) return .{ .params = &.{.{ .name = "path", .shape = .string, .optional = true }}, .rest = .any, .ret = .string };
    if (is(name, "cat") or is(name, "open")) return .{ .params = &.{path_param}, .ret = text_result };
    if (is(name, "read-lines")) return .{ .params = &.{path_param}, .ret = lines_result };
    if (is(name, "write") or is(name, "append")) return .{ .params = &.{ path_param, .{ .name = "text" } }, .ret = done_result };
    if (is(name, "save")) return .{ .params = &.{ path_param, .{ .name = "text", .optional = true } }, .input = .{ .optional = .any }, .ret = done_result };
    if (is(name, "stat")) return .{ .params = &.{path_param}, .ret = stat_result };
    // `digest PATH`: the file's size and SHA-256, read a piece at a
    // time (any bytes, any size), through this program's own view.
    if (is(name, "digest")) return .{ .params = &.{path_param}, .ret = digest_result };
    if (is(name, "mkdir") or is(name, "rm")) return .{ .params = &.{path_param}, .ret = done_result };
    if (is(name, "mv")) return .{ .params = &.{ .{ .name = "from", .shape = .string }, .{ .name = "to", .shape = .string } }, .ret = done_result };
    if (is(name, "ln")) return .{ .params = &.{ path_param, .{ .name = "target", .shape = .string } }, .ret = done_result };
    if (is(name, "readlink")) return .{ .params = &.{path_param}, .ret = text_result };
    if (is(name, "sync")) return .{ .ret = done_result };
    if (is(name, "df")) return .{ .ret = df_shape };
    if (is(name, "fmt-size")) return .{ .params = &.{.{ .name = "bytes", .shape = .int, .optional = true }}, .input = .{ .optional = .int }, .ret = .string };
    // `fs-compression` says the volume's setting; `fs-compression fast`
    // (normal, fast, off) sets it, for what is written from then on.
    if (is(name, "fs-compression")) return .{ .params = &.{.{ .name = "to", .shape = compression_shape, .optional = true }}, .ret = compression_result };
    // `recompress PATH`: store a file, or every file under a
    // directory, again under the volume's present setting.
    if (is(name, "recompress")) return .{ .params = &.{path_param}, .ret = recompress_result };
    if (is(name, "fs-rows")) return .{ .params = &.{.{ .name = "path", .shape = .string, .optional = true }}, .ret = rows_result };
    // `fs-parent PATH` → the parent view-path ("" at the root); a pure
    // string op the explorer uses for its "Up" button.
    if (is(name, "fs-parent")) return .{ .params = &.{path_param}, .ret = .string };
    // Capability-scoped views (a host that supports them):
    if (is(name, "fs-derive")) return .{ .params = &.{ path_param, .{ .name = "ro", .shape = .bool, .optional = true } }, .ret = .bool };
    if (is(name, "fs-leave")) return .{ .ret = .bool };
    if (is(name, "fs-derived")) return .{ .ret = .int };
    if (is(name, "source")) return .{ .params = &.{path_param}, .ret = done_result };
    if (is(name, "module")) return .{ .params = &.{.{ .name = "name", .shape = .string }}, .ret = module_result };
    return null;
}

fn errWord(it: *mshl.Interp, e: shared.FsErr) mshl.Error!Value {
    return it.mkResult(false, .{ .str = @tagName(e) });
}

fn errName(it: *mshl.Interp, word: []const u8) mshl.Error!Value {
    return it.mkResult(false, .{ .str = word });
}

fn okv(it: *mshl.Interp, v: Value) mshl.Error!Value {
    return it.mkResult(true, v);
}

/// The shared commands: ls, tree, cat/open, write, save, stat, mkdir,
/// rm, mv, ln, readlink, sync, df, source, module. null = not one of
/// these. Arguments arrive checked against `signature`.
pub fn call(fs: *const Fs, it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    const a = it.arena;
    if (is(name, "edit-file")) {
        const edit = fs.edit orelse return try errName(it, "Opening in Editor is unavailable in this session.");
        const target = try fs.resolve(it, args[0].str);
        if (edit(target.chan, target.buf, target.path)) |why| return try errName(it, why);
        return try okv(it, Value.nothing);
    }
    if (is(name, "view-file")) {
        const show = fs.show orelse return try errName(it, "Opening in Pictures is unavailable in this session.");
        const target = try fs.resolve(it, args[0].str);
        if (show(target.chan, target.buf, target.path)) |why| return try errName(it, why);
        return try okv(it, Value.nothing);
    }
    if (is(name, "ls")) return try lsTable(fs, it, if (args.len > 0) args[0].str else "");
    if (is(name, "fs-rows")) return try fsRows(fs, it, if (args.len > 0) args[0].str else "");
    if (is(name, "fs-parent")) {
        const p = args[0].str;
        const cut = std.mem.lastIndexOfScalar(u8, p, '/') orelse return .{ .str = "" };
        return .{ .str = try a.dupe(u8, p[0..cut]) };
    }
    if (is(name, "fs-derive")) {
        const d = fs.derive orelse return it.fail("fs-derive: this program cannot scope views", .{});
        const ro = args.len > 1 and args[1] == .bool and args[1].bool;
        return .{ .bool = try d(it, args[0].str, ro) };
    }
    if (is(name, "fs-leave")) {
        const l = fs.leave orelse return it.fail("fs-leave: this program cannot scope views", .{});
        return .{ .bool = try l(it) };
    }
    if (is(name, "fs-derived")) {
        const dp = fs.depth orelse return .{ .int = 0 };
        return .{ .int = @intCast(dp()) };
    }
    if (is(name, "tree")) {
        var path: []const u8 = "";
        var depth: usize = 8;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const s = try pathArg(it, args[i]);
            if (is(s, "--depth") and i + 1 < args.len) {
                // A depth below nothing is nothing: it was cast as it
                // came, and a negative one ended the program.
                depth = @intCast(@max(0, try intOf(it, args[i + 1])));
                i += 1;
            } else path = s;
        }
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, if (path.len == 0) "." else path);
        try text.append(a, '\n');
        try treeInto(fs, it, &text, path, "", depth);
        return .{ .str = text.items };
    }
    if (is(name, "cat") or is(name, "open")) {
        return switch (try readFileR(fs, it, args[0].str)) {
            .text => |t| try okv(it, .{ .str = t }),
            .err => |e| try errWord(it, e),
        };
    }
    if (is(name, "read-lines")) {
        // The file's lines as a list still to be made: whether it can
        // be read is answered now, and its text is read a piece at a
        // time as the lines are asked for, never all of it.
        const t = try fs.resolve(it, args[0].str);
        switch (fsc.fsStatR(t.chan, t.buf, t.path)) {
            .ok => |st| if (st.typ == @intFromEnum(shared.FsType.dir)) return try errWord(it, .denied),
            .err => |e| return try errWord(it, e),
        }
        lines_source = .{ .ctx = @ptrCast(@constCast(fs)), .read = readPiece };
        return try okv(it, try it.linesOf(&lines_source, .{ .str = try a.dupe(u8, args[0].str) }));
    }
    if (is(name, "write")) {
        // Bytes are written as they are: shown as text they were the
        // words "<bytes: 114>", and a script could not make a file
        // that was not text.
        if (args[1] == .bytes) return try doneResult(it, try writeFileR(fs, it, args[0].str, args[1].bytes));
        var text: std.ArrayList(u8) = .empty;
        try mshl.renderInline(args[1], a, &text);
        return try doneResult(it, try writeFileR(fs, it, args[0].str, text.items));
    }
    if (is(name, "append")) {
        var text: std.ArrayList(u8) = .empty;
        if (args[1] == .bytes) try text.appendSlice(a, args[1].bytes) else try mshl.renderInline(args[1], a, &text);
        const t = try fs.resolve(it, args[0].str);
        return try doneResult(it, appendFileR(t.chan, t.buf, t.path, text.items));
    }
    if (is(name, "save")) {
        // `x | save path`, or the redirect form (path, rendered text).
        var text: std.ArrayList(u8) = .empty;
        if (args.len >= 2) {
            try mshl.renderInline(args[1], a, &text);
        } else if (input) |v| {
            try mshl.render(v, a, &text);
        } else return it.fail("save: nothing to save", .{});
        return try doneResult(it, try writeFileR(fs, it, args[0].str, text.items));
    }
    if (is(name, "stat")) {
        const path = args[0].str;
        const t = try fs.resolve(it, path);
        return switch (fsc.fsStatR(t.chan, t.buf, t.path)) {
            .ok => |st| try okv(it, try statRecord(it, baseName(path), st)),
            .err => |e| try errWord(it, e),
        };
    }
    if (is(name, "digest")) {
        const t = try fs.resolve(it, args[0].str);
        switch (fsc.fsStatR(t.chan, t.buf, t.path)) {
            .ok => |st| if (st.typ == @intFromEnum(shared.FsType.dir)) return try errWord(it, .denied),
            .err => |e| return try errWord(it, e),
        }
        const fd = switch (fsc.fsOpen(t.chan, t.buf, t.path, 0)) {
            .fd => |f| f,
            .err => |e| return try errWord(it, e),
        };
        defer fsc.fsClose(t.chan, fd);
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        var off: u64 = 0;
        while (true) {
            const n = fsc.fsReadAt(t.chan, fd, off, shared.fs_max_io) orelse return try errWord(it, .io);
            if (n == 0) break;
            h.update(t.buf[0..n]);
            off += n;
        }
        var sum: [32]u8 = undefined;
        h.final(&sum);
        const hex = std.fmt.bytesToHex(sum, .lower);
        return try okv(it, try mshl.toValue(a, Digest{ .size = @intCast(off), .sha256 = try a.dupe(u8, &hex) }));
    }
    if (is(name, "mkdir")) {
        const t = try fs.resolve(it, args[0].str);
        return try doneResult(it, fsc.fsMkdirR(t.chan, t.buf, t.path));
    }
    if (is(name, "rm")) {
        const t = try fs.resolve(it, args[0].str);
        return switch (fsc.fsDelete(t.chan, t.buf, t.path)) {
            .ok => try okv(it, .nothing),
            .err => |e| try errWord(it, e),
        };
    }
    if (is(name, "mv")) {
        const from = try fs.resolve(it, args[0].str);
        const to = try fs.resolve(it, args[1].str);
        if (from.chan != to.chan) return it.fail("mv: both paths must be in the same filesystem", .{});
        return try doneResult(it, fsc.fsRenameR(from.chan, from.buf, from.path, to.path));
    }
    if (is(name, "ln")) {
        const t = try fs.resolve(it, args[0].str);
        return try doneResult(it, fsc.fsSymlinkR(t.chan, t.buf, t.path, args[1].str));
    }
    if (is(name, "readlink")) {
        const t = try fs.resolve(it, args[0].str);
        return switch (fsc.fsReadlinkR(t.chan, t.buf, t.path)) {
            .ok => |n| try okv(it, .{ .str = try a.dupe(u8, t.buf[0..@min(n, 256)]) }),
            .err => |e| try errWord(it, e),
        };
    }
    if (is(name, "sync")) return try doneResult(it, fsc.fsSyncR(fs.root));
    // `fmt-size BYTES`: a count of bytes as a person reads it. Here
    // because every program that runs a script has these commands,
    // whatever else it was handed; it asks nothing of the filesystem.
    if (is(name, "fmt-size")) {
        const v = if (args.len > 0) args[0] else (input orelse return it.fail("fmt-size: a number of bytes expected", .{}));
        if (v != .int) return it.fail("fmt-size: a number of bytes expected, got a {s}", .{v.typeName()});
        return .{ .str = try sizes.alloc(a, @intCast(@max(v.int, 0))) };
    }
    if (is(name, "df")) {
        const st = fsc.fsStatfs(fs.root) orelse return it.fail("df: the filesystem did not answer", .{});
        return try mshl.toValue(a, Df{ .used = @intCast(st.used_blocks * 4096), .free = @intCast(st.free_blocks * 4096), .total = @intCast(st.total_blocks * 4096), .free_kb = @intCast(st.free_blocks * 4), .total_kb = @intCast(st.total_blocks * 4), .encrypted = st.encrypted, .read_only = st.read_only, .compression = st.compression });
    }
    if (is(name, "fs-compression")) {
        if (args.len > 0) {
            const to = std.meta.stringToEnum(shared.FsCompression, args[0].str) orelse return it.fail("fs-compression: normal, fast or off", .{});
            switch (fsc.fsCompressionR(fs.root, to)) {
                .ok => {},
                .err => |e| return try errWord(it, e),
            }
            // Said where it is changed: the setting is for new writes.
            try it.out.appendSlice(a, "what is already stored stays as it is; `recompress PATH` stores a file or a tree again\n");
        }
        const st = fsc.fsStatfs(fs.root) orelse return it.fail("fs-compression: the filesystem did not answer", .{});
        return try okv(it, try mshl.toValue(a, st.compression));
    }
    if (is(name, "recompress")) {
        var done: Recompressed = .{ .files = 0, .kb = 0 };
        var bytes: u64 = 0;
        if (recompressInto(fs, it, args[0].str, &done, &bytes, 16)) |e| return try errWord(it, e);
        done.kb = @intCast(bytes / 1024);
        return try okv(it, try mshl.toValue(a, done));
    }
    if (is(name, "source")) {
        const text = switch (try readFileR(fs, it, args[0].str)) {
            .text => |t| t,
            .err => |e| return try errWord(it, e),
        };
        _ = try it.evalScript(text, &it.out); // its output joins this line's
        return try okv(it, .nothing);
    }
    if (is(name, "module")) return try moduleText(fs, it, args[0].str);
    return null;
}

/// Store again every file at or under `path_arg`; the first refusal
/// stops it. Links are left: what they name is reached by its own path.
fn recompressInto(fs: *const Fs, it: *mshl.Interp, path_arg: []const u8, done: *Recompressed, bytes: *u64, depth: usize) ?shared.FsErr {
    const t = fs.resolve(it, path_arg) catch return .bad_path;
    const st = switch (fsc.fsStatR(t.chan, t.buf, t.path)) {
        .ok => |s| s,
        .err => |e| return e,
    };
    if (st.typ == @intFromEnum(shared.FsType.symlink)) return null;
    if (st.typ == @intFromEnum(shared.FsType.dir)) {
        if (depth == 0) return .bad_path;
        const count = switch (fsc.fsListR(t.chan, t.buf, t.path)) {
            .ok => |n| n,
            .err => |e| return e,
        };
        const names = it.arena.dupe(u8, t.buf[0..count]) catch return .no_space;
        var split = std.mem.splitScalar(u8, names, '\n');
        while (split.next()) |name| {
            if (name.len == 0) continue;
            var full: [256]u8 = undefined;
            const fl = joinPath(&full, path_arg, name);
            const sub = it.arena.dupe(u8, full[0..fl]) catch return .no_space;
            if (recompressInto(fs, it, sub, done, bytes, depth - 1)) |e| return e;
        }
        return null;
    }
    const fd = switch (fsc.fsOpen(t.chan, t.buf, t.path, 0)) {
        .fd => |f| f,
        .err => |e| return e,
    };
    defer fsc.fsClose(t.chan, fd);
    var off: u64 = 0;
    while (true) {
        const n = switch (fsc.fsRewriteR(t.chan, fd, off)) {
            .ok => |n| n,
            .err => |e| return e,
        };
        if (n == 0) break;
        off += n;
    }
    done.files += 1;
    bytes.* += off;
    return null;
}

fn doneResult(it: *mshl.Interp, out: fsc.Outcome(void)) mshl.Error!Value {
    return switch (out) {
        .ok => try okv(it, .nothing),
        .err => |e| try errWord(it, e),
    };
}

/// `use NAME`: a path (a `/` in it, or `.msh` at its end) is a file in
/// the view; a bare name is a module in a store — `NAME.msh` there is
/// a manifest `{ source: "<digest>" }` and the text is the blob of that
/// name, verified against the digest (the name IS the content, as for
/// programs). The user's own store is consulted before the system's.
pub fn moduleText(fs: *const Fs, it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.endsWith(u8, name, ".msh")) {
        return switch (try readFileR(fs, it, name)) {
            .text => |t| try okv(it, .{ .str = t }),
            .err => |e| try errWord(it, e),
        };
    }
    for (fs.stores) |maybe| {
        const st = maybe orelse continue;
        var mpath: [64]u8 = undefined;
        if (name.len + shared.img_manifest_ext.len > mpath.len) return it.fail("use: name too long", .{});
        @memcpy(mpath[0..name.len], name);
        @memcpy(mpath[name.len .. name.len + shared.img_manifest_ext.len], shared.img_manifest_ext);
        const mp = mpath[0 .. name.len + shared.img_manifest_ext.len];
        const manifest = switch (try readFileViaR(it, st.chan, st.buf, mp)) {
            .text => |t| t,
            .err => continue,
        };
        const v = try it.parseData(manifest);
        if (v != .record) return try errName(it, "not_a_module");
        const src = v.record.get("source") orelse return try errName(it, "not_a_module");
        if (src != .str or src.str.len != shared.img_digest_hex_len) return try errName(it, "not_a_module");
        const text = switch (try readFileViaR(it, st.chan, st.buf, src.str)) {
            .text => |t| t,
            .err => |e| return try errWord(it, e),
        };
        const have = loader.digestHex(text);
        if (!std.mem.eql(u8, &have, src.str)) return try errName(it, "bad_digest");
        return try okv(it, .{ .str = text });
    }
    return try errName(it, "not_found");
}

pub fn lsTable(fs: *const Fs, it: *mshl.Interp, path_arg: []const u8) mshl.Error!Value {
    const a = it.arena;
    const t = try fs.resolve(it, path_arg);
    const path = t.path;
    const count = switch (fsc.fsListR(t.chan, t.buf, path)) {
        .ok => |n| n,
        .err => |e| return try errWord(it, e),
    };
    const names = try a.dupe(u8, t.buf[0..count]);
    var rows: std.ArrayList(Stat) = .empty;
    var split = std.mem.splitScalar(u8, names, '\n');
    while (split.next()) |name| {
        if (name.len == 0) continue;
        var full: [256]u8 = undefined;
        const fl = joinPath(&full, path, name);
        const st = fsc.fsStat(t.chan, t.buf, full[0..fl]) orelse continue;
        try rows.append(a, try statOf(it, name, st));
    }
    // An empty listing is still a table with the columns.
    if (rows.items.len == 0) return try okv(it, .{ .table = .{ .cols = &.{ "name", "type", "size", "mtime" }, .rows = &.{} } });
    return try okv(it, try mshl.toValue(a, @as([]const Stat, rows.items)));
}

/// A byte count as a person reads it, in the interpreter's arena.
fn humanSize(a: std.mem.Allocator, bytes: i64) mshl.Error![]const u8 {
    return sizes.alloc(a, @intCast(@max(bytes, 0)));
}

/// Directories before files, then case-sensitive by name — a stable order
/// so the explorer's list does not jump around between listings.
fn lessStat(_: void, x: Stat, y: Stat) bool {
    const xd = x.type == .dir;
    const yd = y.type == .dir;
    if (xd != yd) return xd;
    return std.mem.lessThan(u8, x.name, y.name);
}

/// The `fs-rows` command — see the note by `command_names`.
pub fn fsRows(fs: *const Fs, it: *mshl.Interp, path_arg: []const u8) mshl.Error!Value {
    const a = it.arena;
    const t = try fs.resolve(it, path_arg);
    const path = t.path;
    const count = switch (fsc.fsListR(t.chan, t.buf, path)) {
        .ok => |n| n,
        .err => |e| return try errWord(it, e),
    };
    const names = try a.dupe(u8, t.buf[0..count]);
    var stats: std.ArrayList(Stat) = .empty;
    var split = std.mem.splitScalar(u8, names, '\n');
    while (split.next()) |name| {
        if (name.len == 0) continue;
        var full: [256]u8 = undefined;
        const fl = joinPath(&full, path, name);
        const st = fsc.fsStat(t.chan, t.buf, full[0..fl]) orelse continue;
        try stats.append(a, try statOf(it, name, st));
    }
    std.sort.insertion(Stat, stats.items, {}, lessStat);
    const out = try a.alloc(Value, stats.items.len);
    for (stats.items, 0..) |st, i| {
        const isdir = st.type == .dir;
        const dname = st.name;
        const size = if (isdir) "\u{2014}" else try humanSize(a, st.size); // — for a folder
        const cells = try a.alloc(Value, 3);
        cells[0] = .{ .str = dname };
        cells[1] = .{ .str = if (isdir) "Folder" else if (st.type == .file) "File" else "Link" };
        cells[2] = .{ .str = size };
        const keys = try a.alloc([]const u8, 3);
        keys[0] = "id";
        keys[1] = "cells";
        keys[2] = "icon";
        const vals = try a.alloc(Value, 3);
        vals[0] = .{ .str = st.name };
        vals[1] = .{ .list = cells };
        vals[2] = .{ .str = if (isdir) "folder" else "file" };
        out[i] = .{ .record = .{ .keys = keys, .vals = vals } };
    }
    return try okv(it, .{ .list = out });
}

pub fn treeInto(fs: *const Fs, it: *mshl.Interp, text: *std.ArrayList(u8), path_arg: []const u8, indent: []const u8, depth: usize) mshl.Error!void {
    const a = it.arena;
    if (depth == 0) return;
    const t = try fs.resolve(it, path_arg);
    const path = t.path;
    const count = fsc.fsList(t.chan, t.buf, path) orelse return;
    const names = try a.dupe(u8, t.buf[0..count]);
    var total: usize = 0;
    var split = std.mem.splitScalar(u8, names, '\n');
    while (split.next()) |n| {
        if (n.len > 0) total += 1;
    }
    var i: usize = 0;
    split = std.mem.splitScalar(u8, names, '\n');
    while (split.next()) |name| {
        if (name.len == 0) continue;
        i += 1;
        const last = i == total;
        var full: [256]u8 = undefined;
        const fl = joinPath(&full, path, name);
        const st = fsc.fsStat(t.chan, t.buf, full[0..fl]);
        try text.appendSlice(a, indent);
        try text.appendSlice(a, if (last) "└── " else "├── ");
        try text.appendSlice(a, name);
        if (st) |s| {
            if (s.typ == @intFromEnum(shared.FsType.dir)) {
                try text.appendSlice(a, "/\n");
                const sub = try std.mem.concat(a, u8, &.{ indent, if (last) "    " else "│   " });
                try treeInto(fs, it, text, full[0..fl], sub, depth - 1);
                continue;
            }
            if (s.typ == @intFromEnum(shared.FsType.symlink)) try text.appendSlice(a, " -> ?");
        }
        try text.append(a, '\n');
    }
}

pub const ReadOut = union(enum) { text: []const u8, err: shared.FsErr };

/// A file's text, or the filesystem's reason.
pub fn readFileR(fs: *const Fs, it: *mshl.Interp, path: []const u8) mshl.Error!ReadOut {
    const t = try fs.resolve(it, path);
    return readFileViaR(it, t.chan, t.buf, t.path);
}

pub fn readFileViaR(it: *mshl.Interp, chan: u64, buf: [*]u8, path: []const u8) mshl.Error!ReadOut {
    const fd = switch (fsc.fsOpen(chan, buf, path, 0)) {
        .fd => |f| f,
        .err => |e| return .{ .err = e },
    };
    defer fsc.fsClose(chan, fd);
    var out: std.ArrayList(u8) = .empty;
    var off: u64 = 0;
    while (true) {
        const n = fsc.fsReadAt(chan, fd, off, shared.fs_max_io) orelse return .{ .err = .io };
        if (n == 0) break;
        try out.appendSlice(it.arena, buf[0..n]);
        off += n;
    }
    return .{ .text = out.items };
}

/// A file's text, failing the line when it cannot be read (for a host's
/// own needs — a startup script, a manifest — not for a command).
pub fn readFile(fs: *const Fs, it: *mshl.Interp, path: []const u8) mshl.Error![]const u8 {
    const t = try fs.resolve(it, path);
    return readFileVia(it, t.chan, t.buf, t.path);
}

pub fn readFileVia(it: *mshl.Interp, chan: u64, buf: [*]u8, path: []const u8) mshl.Error![]const u8 {
    return switch (try readFileViaR(it, chan, buf, path)) {
        .text => |t| t,
        .err => |e| it.fail("cannot open {s}: {t}", .{ path, e }),
    };
}

pub fn writeFileR(fs: *const Fs, it: *mshl.Interp, path: []const u8, text: []const u8) mshl.Error!fsc.Outcome(void) {
    const t = try fs.resolve(it, path);
    return writeFileViaR(t.chan, t.buf, t.path, text);
}

/// A file's whole new contents, or the file as it was: never part of
/// each. The text is written to a new file beside the one named and
/// that file is then renamed over it, which the filesystem does as one
/// step. A failure on the way (the volume fills, the view is read-only)
/// removes the new file and leaves the old one untouched, and says
/// which it was. Before 2026-12-08 the old file was overwritten in
/// place and cut to length afterwards, so a write that failed half way
/// left a file part new and part old, and a full volume was "io".
///
/// A link is written through, in place, as before: renaming over it
/// would replace the link and not what it names.
pub fn writeFileViaR(chan: u64, buf: [*]u8, path: []const u8, text: []const u8) fsc.Outcome(void) {
    if (fsc.fsStat(chan, buf, path)) |st| {
        if (st.typ == @intFromEnum(shared.FsType.dir)) return .{ .err = .denied };
        if (st.typ == @intFromEnum(shared.FsType.symlink)) return writeInPlace(chan, buf, path, text);
    }
    // The new file's name: in the same folder, so the rename stays
    // inside it, and short, so a long name does not grow past what a
    // name may be. The counter's low bits keep two writers apart.
    var tmp_buf: [256 + 16]u8 = undefined;
    const dir_len = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    if (dir_len + 12 > 256) return .{ .err = .bad_path };
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.~{x:0>8}", .{ path[0..dir_len], @as(u32, @truncate(usys.cycles())) }) catch return .{ .err = .bad_path };
    const fd = switch (fsc.fsOpen(chan, buf, tmp, 1)) {
        .fd => |f| f,
        .err => |e| return .{ .err = e },
    };
    var failed: ?shared.FsErr = null;
    var off: usize = 0;
    while (off < text.len and failed == null) {
        const n = @min(shared.fs_max_io, text.len - off);
        switch (fsc.fsWriteAtR(chan, buf, fd, off, text[off .. off + n])) {
            .ok => off += n,
            .err => |e| failed = e,
        }
    }
    if (failed == null and !fsc.fsTruncate(chan, fd, text.len)) failed = .io;
    fsc.fsClose(chan, fd);
    if (failed == null) switch (fsc.fsRenameR(chan, buf, tmp, path)) {
        .ok => return .{ .ok = {} },
        .err => |e| failed = e,
    };
    _ = fsc.fsDelete(chan, buf, tmp);
    return .{ .err = failed.? };
}

/// Text added at a file's end, the file made if it is not there. Unlike
/// a write this is in place: what was there stays whatever happens,
/// and a failure on the way can leave part of the new text behind it.
pub fn appendFileR(chan: u64, buf: [*]u8, path: []const u8, text: []const u8) fsc.Outcome(void) {
    var at: u64 = 0;
    if (fsc.fsStat(chan, buf, path)) |st| {
        if (st.typ == @intFromEnum(shared.FsType.dir)) return .{ .err = .denied };
        at = st.size;
    }
    const fd = switch (fsc.fsOpen(chan, buf, path, 1)) {
        .fd => |f| f,
        .err => |e| return .{ .err = e },
    };
    defer fsc.fsClose(chan, fd);
    var off: usize = 0;
    while (off < text.len) {
        const n = @min(shared.fs_max_io, text.len - off);
        switch (fsc.fsWriteAtR(chan, buf, fd, at + off, text[off .. off + n])) {
            .ok => off += n,
            .err => |e| return .{ .err = e },
        }
    }
    return .{ .ok = {} };
}

/// One piece of a file for `read-lines`. The file is opened and closed
/// around each piece, so a walk given up half way holds nothing open.
var lines_source: mshl.Source = undefined;
fn readPiece(ctx: *anyopaque, it: *mshl.Interp, arg: Value, off: u64, out: []u8) mshl.Error!usize {
    const fs: *const Fs = @ptrCast(@alignCast(ctx));
    const t = try fs.resolve(it, arg.str);
    const fd = switch (fsc.fsOpen(t.chan, t.buf, t.path, 0)) {
        .fd => |f| f,
        .err => |e| return it.fail("read-lines: {s}: {t}", .{ arg.str, e }),
    };
    defer fsc.fsClose(t.chan, fd);
    const n = fsc.fsReadAt(t.chan, fd, off, @min(out.len, shared.fs_max_io)) orelse return it.fail("read-lines: {s}: io", .{arg.str});
    @memcpy(out[0..n], t.buf[0..n]);
    return n;
}

fn writeInPlace(chan: u64, buf: [*]u8, path: []const u8, text: []const u8) fsc.Outcome(void) {
    const fd = switch (fsc.fsOpen(chan, buf, path, 1)) {
        .fd => |f| f,
        .err => |e| return .{ .err = e },
    };
    defer fsc.fsClose(chan, fd);
    var off: usize = 0;
    while (off < text.len) {
        const n = @min(shared.fs_max_io, text.len - off);
        switch (fsc.fsWriteAtR(chan, buf, fd, off, text[off .. off + n])) {
            .ok => off += n,
            .err => |e| return .{ .err = e },
        }
    }
    if (!fsc.fsTruncate(chan, fd, text.len)) return .{ .err = .io };
    return .{ .ok = {} };
}

pub fn writeFileVia(it: *mshl.Interp, chan: u64, buf: [*]u8, path: []const u8, text: []const u8) mshl.Error!void {
    switch (writeFileViaR(chan, buf, path, text)) {
        .ok => {},
        .err => |e| return it.fail("cannot write {s}: {t}", .{ path, e }),
    }
}

fn statOf(it: *mshl.Interp, name: []const u8, st: fsc.StatOut) mshl.Error!Stat {
    return .{
        .name = try it.arena.dupe(u8, name),
        .type = std.enums.fromInt(shared.FsType, st.typ) orelse return it.fail("stat: {s}: an object of unknown type {d}", .{ name, st.typ }),
        .size = @intCast(st.size),
        .mtime = @intCast(st.mtime),
    };
}

pub fn statRecord(it: *mshl.Interp, name: []const u8, st: fsc.StatOut) mshl.Error!Value {
    return mshl.toValue(it.arena, try statOf(it, name, st));
}

pub fn record(it: *mshl.Interp, keys: []const []const u8, vals: []const Value) mshl.Error!Value {
    return .{ .record = .{ .keys = keys, .vals = try it.arena.dupe(Value, vals) } };
}

pub fn pathArg(it: *mshl.Interp, v: Value) mshl.Error![]const u8 {
    return switch (v) {
        .str => |s| s,
        .int => |i| std.fmt.allocPrint(it.arena, "{d}", .{i}) catch return error.OutOfMemory,
        else => it.fail("path expected, got a {s}", .{v.typeName()}),
    };
}

pub fn intOf(it: *mshl.Interp, v: Value) mshl.Error!i64 {
    return switch (v) {
        .int => |i| i,
        .str => |s| std.fmt.parseInt(i64, s, 10) catch it.fail("number expected, got '{s}'", .{s}),
        else => it.fail("number expected, got a {s}", .{v.typeName()}),
    };
}

pub fn joinPath(out: *[256]u8, dir: []const u8, name: []const u8) usize {
    var n: usize = 0;
    if (dir.len > 0) {
        const d = @min(dir.len, out.len - 1);
        @memcpy(out[0..d], dir[0..d]);
        n = d;
        out[n] = '/';
        n += 1;
    }
    const k = @min(name.len, out.len - n);
    @memcpy(out[n .. n + k], name[0..k]);
    return n + k;
}

pub fn baseName(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0 and path[i - 1] != '/') i -= 1;
    return path[i..];
}

pub fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
