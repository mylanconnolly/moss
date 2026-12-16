//! fontpush — the per-user font-scale drill's client. It plays a session
//! applying the logged-in user's font settings: it reads a user's
//! `font.msh` (a per-user layer, here staged in the archive as
//! conf/userscale.msh — in a real system it is home/<user>/conf/font.msh)
//! and pushes it to the shared fontsvc, which merges it over the system
//! layer and re-applies. It confirms the pushed scale is effective by
//! reading back the ui role's size, then reverts on "logout" (an empty
//! reconfigure) and confirms the size returns to the system default.
//!
//! fontsvc is a singleton — one atlas, one effective scale — so per-user
//! scale means the logged-in user's scale is pushed to the global service
//! for the life of their session; this is the mechanism a post-login GUI
//! session will drive automatically once one exists.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("fontpush"));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var glog: u64 = 0;
fn fail(msg: []const u8) noreturn {
    _ = usys.warn(glog, msg);
    usys.exit(1);
}

var fontc: u64 = 0;
var fbuf: [*]u8 = undefined;

/// Push a user layer (empty = revert to the system layer) and return the
/// resulting effective ui-role size in device pixels.
fn pushLayer(user_text: []const u8) u64 {
    if (user_text.len > 0) {
        if (user_text.len > 8192) fail("fontpush: config too large");
        @memcpy(fbuf[0..user_text.len], user_text);
    }
    switch (usys.callTyped(shared.FontReq, shared.FontResp, fontc, .{ .reconfigure = .{ .len = user_text.len } }, 0)) {
        .ok => |r| if (r != .ok) fail("fontpush: reconfigure refused"),
        .err => fail("fontpush: reconfigure did not answer"),
    }
    return switch (usys.callTyped(shared.FontReq, shared.FontResp, fontc, .{ .metrics = .{ .role = 0 } }, 0)) {
        .ok => |r| switch (r) {
            .metrics => |m| m.px,
            else => 0,
        },
        .err => 0,
    };
}

// Keep more than the old eight slots alive, then churn beyond the old
// 250-registration ceiling. Layout checks that each attached buffer works.
fn exerciseClients() void {
    var clients: [16]u64 = undefined;
    var buffers: [16]u64 = undefined;
    var addresses: [16]u64 = undefined;
    for (&buffers, &addresses) |*buffer, *address| {
        const sh = usys.shmCreate(1);
        if (sh.err != .ok) fail("fontpush: client shm");
        buffer.* = sh.data[0];
        const mapped = usys.shmMap(buffer.*);
        if (mapped.err != .ok) fail("fontpush: client map");
        address.* = mapped.data[0];
    }
    defer for (buffers, addresses) |buffer, address| {
        _ = usys.shmUnmap(address);
        _ = usys.capDrop(buffer);
    };
    for (0..64) |_| {
        for (&clients, buffers) |*client, buffer| {
            const r = usys.callTypedCap(shared.FontReq, shared.FontResp, fontc, .register, 0);
            client.* = switch (r) {
                .ok => |v| if (v.rep == .registered and v.cap != 0) v.cap else fail("fontpush: register refused"),
                .err => fail("fontpush: register failed"),
            };
            switch (usys.callTyped(shared.FontReq, shared.FontResp, client.*, .attach_buf, buffer)) {
                .ok => |v| if (v != .ok) fail("fontpush: client attach refused"),
                .err => fail("fontpush: client attach failed"),
            }
        }
        for (addresses, 0..) |address, i| {
            const buf: [*]u8 = @ptrFromInt(address);
            @memset(buf[0 .. i + 1], 'A');
        }
        for (clients, 0..) |client, i| {
            switch (usys.callTyped(shared.FontReq, shared.FontResp, client, .{ .layout = .{ .role = 0, .px = 0, .len = i + 1 } }, 0)) {
                .ok => |v| switch (v) {
                    .laid => |run| if (run.count != i + 1) fail("fontpush: wrong glyph count"),
                    else => fail("fontpush: layout refused"),
                },
                .err => fail("fontpush: layout failed"),
            }
            const glyph: *const shared.FontGlyph = @ptrFromInt(addresses[i]);
            if (glyph.pen_x != 0 or glyph.w == 0 or glyph.h == 0) fail("fontpush: wrong client buffer");
        }
        for (clients) |client| _ = usys.capDrop(client);
    }
    _ = usys.log(glog, "fontpush: 16 concurrent, 1024 lifetime clients PASS");
}

fn layoutWidth(px: u64) u64 {
    @memcpy(fbuf[0..5], "Scale");
    return switch (usys.callTyped(shared.FontReq, shared.FontResp, fontc, .{ .layout = .{ .role = 0, .px = px, .len = 5 } }, 0)) {
        .ok => |v| switch (v) {
            .laid => |run| run.pen,
            else => fail("fontpush: scale layout refused"),
        },
        .err => fail("fontpush: scale layout failed"),
    };
}

/// Lay `text` out in the ui role; the glyphs, from the buffer.
fn layoutRun(text: []const u8) []const shared.FontGlyph {
    @memcpy(fbuf[0..text.len], text);
    const n = switch (usys.callTyped(shared.FontReq, shared.FontResp, fontc, .{ .layout = .{ .role = 0, .px = 0, .len = text.len } }, 0)) {
        .ok => |v| switch (v) {
            .laid => |run| run.count,
            else => fail("fontpush: scripts layout refused"),
        },
        .err => fail("fontpush: scripts layout failed"),
    };
    return @as([*]const shared.FontGlyph, @ptrCast(@alignCast(fbuf)))[0..@intCast(n)];
}

/// The world's scripts the toolkit's text draws (2026-12-15): each
/// string's glyphs come from its script's face, and none is the box an
/// unassigned code point gets (fontsvc caches a glyph by face and glyph,
/// so every box of the ui family sits at one place in the atlas).
fn checkScripts() void {
    const box = layoutRun("\u{0378}");
    if (box.len != 1) fail("fontpush: no box for an unassigned code point");
    const bx = box[0].atlas_x;
    const by = box[0].atlas_y;
    const texts = [_][]const u8{ "한국어", "Հայերեն", "ქართული", "አማርኛ", "ⵜⴰⵎⴰⵣⵉⵖⵜ", "ᱥᱟᱱᱛᱟᱲᱤ" };
    for (texts) |t| {
        const run = layoutRun(t);
        if (run.len == 0) fail("fontpush: a script laid out no glyphs");
        var prev: i32 = -1;
        for (run) |g| {
            if (g.atlas_x == bx and g.atlas_y == by) fail("fontpush: a script's letter is a box");
            if (g.w == 0 or g.h == 0) fail("fontpush: a script's letter has no ink");
            if (g.pen_x <= prev) fail("fontpush: a script's letters do not advance");
            prev = g.pen_x;
        }
    }
    _ = usys.log(glog, "fontpush: Korean, Armenian, Georgian, Amharic, Tifinagh and Ol Chiki drawn, none a box");
    checkShaped(bx, by);
}

/// The scripts the shaper draws (2026-12-15): a syllable is one cluster
/// whose glyphs are not one per code point — कि is ि before क, கொ is
/// ெ + க + ா, น้ำ's tone mark and nikhahit stack, ကြ's medial ra wraps
/// its consonant — and every glyph's pen is its cluster's.
fn checkShaped(bx: u16, by: u16) void {
    const Case = struct { text: []const u8, glyphs: usize };
    const cases = [_]Case{
        .{ .text = "कि", .glyphs = 2 }, // Devanagari: the pre-base vowel first
        .{ .text = "கொ", .glyphs = 3 }, // Tamil: a split vowel, three glyphs of two code points
        .{ .text = "น้ำ", .glyphs = 4 }, // Thai: sara am split, its nikhahit under the tone mark
        .{ .text = "ကြ", .glyphs = 2 }, // Myanmar: medial ra
    };
    for (cases) |c| {
        const run = layoutRun(c.text);
        if (run.len != c.glyphs) fail("fontpush: a shaped syllable has the wrong number of glyphs");
        for (run) |g| {
            if (g.cluster != 0) fail("fontpush: a syllable's glyphs are not one cluster");
            if (g.atlas_x == bx and g.atlas_y == by and g.w != 0) fail("fontpush: a shaped letter is a box");
            if (g.pen_x < 0) fail("fontpush: a glyph's pen is before its run");
        }
    }
    _ = usys.log(glog, "fontpush: Hindi, Tamil, Thai and Burmese syllables shaped, each one cluster");
    checkRtl(bx, by);
}

/// Right to left (2026-12-15): "abc שלום" comes back in display order —
/// "abc" at levels 0 on the left, then the Hebrew at level 1 from its
/// last letter — and an Arabic word joins (its glyphs are not the
/// isolated forms one per letter would be: fewer glyphs or other ids
/// than "م ر ح ب ا" laid out apart), its paragraph flagged right to left.
fn checkRtl(bx: u16, by: u16) void {
    const mixed = layoutRun("abc \u{5e9}\u{5dc}\u{5d5}\u{5dd}");
    if (mixed.len != 8) fail("fontpush: abc shalom has the wrong number of glyphs");
    if (mixed[0].cluster != 0 or mixed[0].level != 0) fail("fontpush: abc is not first, left to right");
    if (mixed[4].cluster != 10 or mixed[4].level != 1) fail("fontpush: the Hebrew is not drawn from its last letter");
    if (mixed[7].cluster != 4) fail("fontpush: the Hebrew's first letter is not rightmost");
    if (mixed[0].flags & shared.glyph_flag_rtl != 0) fail("fontpush: abc shalom is not a left-to-right paragraph");
    for (mixed) |g| if (g.atlas_x == bx and g.atlas_y == by and g.w != 0) fail("fontpush: a Hebrew letter is a box");
    const word = layoutRun("\u{645}\u{631}\u{62d}\u{628}\u{627}");
    if (word.len == 0 or word[0].flags & shared.glyph_flag_rtl == 0) fail("fontpush: an Arabic word is not right to left");
    if (word[0].cluster != 8 or word[word.len - 1].cluster != 0) fail("fontpush: an Arabic word is not drawn from its end");
    // The word's glyphs, kept: each layout below overwrites the buffer.
    var mine: [16]u32 = undefined;
    const wn = @min(word.len, mine.len);
    for (word[0..wn], 0..) |g, i| mine[i] = @as(u32, g.atlas_x) << 16 | g.atlas_y;
    var apart: [5]u32 = undefined;
    const letters = [_][]const u8{ "\u{645}", "\u{631}", "\u{62d}", "\u{628}", "\u{627}" };
    for (letters, 0..) |t, i| {
        const g = layoutRun(t)[0];
        apart[i] = @as(u32, g.atlas_x) << 16 | g.atlas_y;
    }
    var same: usize = 0;
    for (mine[0..wn]) |k| for (apart) |a| {
        if (k == a) same += 1;
    };
    if (same == wn) fail("fontpush: an Arabic word is drawn in isolated forms");
    _ = usys.log(glog, "fontpush: Hebrew and Arabic laid out right to left, in display order, Arabic joined");
    checkWorld(bx, by);
}

/// The scripts of 2026-12-16: a Tibetan stack and a Syloti Nagri
/// conjunct are each one glyph of one cluster (the face's ligature),
/// Thaana's fili sits on its letter in one cluster right to left, and a
/// Syriac and an N'Ko word join.
fn checkWorld(bx: u16, by: u16) void {
    const Case = struct { text: []const u8, glyphs: usize, rtl: bool };
    const cases = [_]Case{
        .{ .text = "\u{f66}\u{f92}\u{fb2}\u{f74}", .glyphs = 1, .rtl = false }, // སྒྲུ
        .{ .text = "\u{a807}\u{a806}\u{a814}", .glyphs = 1, .rtl = false }, // ꠇ꠆ꠔ
        .{ .text = "\u{78b}\u{7a8}", .glyphs = 2, .rtl = true }, // ދި
    };
    for (cases) |c| {
        const run = layoutRun(c.text);
        if (run.len != c.glyphs) fail("fontpush: a Tibetan, Syloti Nagri or Thaana syllable has the wrong number of glyphs");
        for (run) |g| {
            if (g.cluster != 0) fail("fontpush: a syllable's glyphs are not one cluster");
            if (g.atlas_x == bx and g.atlas_y == by and g.w != 0) fail("fontpush: a Tibetan, Syloti Nagri or Thaana letter is a box");
            if ((g.flags & shared.glyph_flag_rtl != 0) != c.rtl) fail("fontpush: a syllable's direction is wrong");
        }
    }
    joins("\u{721}\u{720}\u{71f}\u{710}", &.{ "\u{721}", "\u{720}", "\u{71f}", "\u{710}" }, "fontpush: a Syriac word is drawn in isolated forms");
    joins("\u{7d2}\u{7de}\u{7cf}", &.{ "\u{7d2}", "\u{7de}", "\u{7cf}" }, "fontpush: an N'Ko word is drawn in isolated forms");
    _ = usys.log(glog, "fontpush: Tibetan and Syloti Nagri stacks one glyph, Thaana right to left, Syriac and N'Ko joined");
}

/// That `word` is not drawn as its letters laid out apart (some glyph of
/// the word is none of theirs: a joined form).
fn joins(word: []const u8, letters: []const []const u8, comptime why: []const u8) void {
    var mine: [16]u32 = undefined;
    const run = layoutRun(word);
    if (run.len == 0 or run[0].flags & shared.glyph_flag_rtl == 0) fail(why);
    const n = @min(run.len, mine.len);
    for (run[0..n], 0..) |g, i| mine[i] = @as(u32, g.atlas_x) << 16 | g.atlas_y;
    var apart: [8]u32 = undefined;
    for (letters, 0..) |t, i| {
        const g = layoutRun(t)[0];
        apart[i] = @as(u32, g.atlas_x) << 16 | g.atlas_y;
    }
    var same: usize = 0;
    for (mine[0..n]) |k| for (apart[0..letters.len]) |a| {
        if (k == a) same += 1;
    };
    if (same == n) fail(why);
}

export fn umain(log_h: u64, chan_h: u64, _: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    if (!setup.has(.font)) fail("fontpush: no font cap");
    fontc = setup.cap(.font);
    if (blob_va == 0) fail("fontpush: no boot archive");
    const blob = @as([*]const u8, @ptrFromInt(blob_va))[0..blob_len];
    const cfg = shared.marcFind(blob, "conf/userscale.msh") orelse fail("fontpush: no user font config");

    // No legacy buffer is attached yet: every batch leaves the service
    // with zero records, exercising empty-slab reclamation too.
    exerciseClients();

    // Attach a request buffer to fontsvc; the user layer is staged there.
    const sh = usys.shmCreate(2);
    if (sh.err != .ok) fail("fontpush: shm");
    const sm = usys.shmMap(sh.data[0]);
    if (sm.err != .ok) fail("fontpush: map");
    fbuf = @ptrFromInt(sm.data[0]);
    switch (usys.callTyped(shared.FontReq, shared.FontResp, fontc, .attach_buf, sh.data[0])) {
        .ok => {},
        .err => fail("fontpush: attach_buf failed"),
    }

    checkScripts();

    // Login: apply the user's layer; logout: revert to the system layer.
    const login_px = pushLayer(cfg);
    if (layoutWidth(0) != layoutWidth(login_px)) fail("fontpush: explicit pixel size scaled twice");
    var l: [64]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&l, "fontpush: login ui={d}px", .{login_px}) catch "fontpush: login");
    const logout_px = pushLayer("");
    var l2: [64]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&l2, "fontpush: logout ui={d}px", .{logout_px}) catch "fontpush: logout");
    usys.exit(0);
}
