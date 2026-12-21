//! The `image` leaf's machinery for the GUI runtime: the picture a
//! viewer was handed, decoded and drawn.
//!
//! A picture arrives as a document from the picture broker (Files
//! offers it; this program holds the broker's receiver as its
//! `documents`). It is read in pieces into memory that is this
//! program's alone, decoded there (lib/image: PNG, JPEG, GIF), and an
//! `image` leaf in the view draws it, scaled to the leaf. The script
//! never holds the bytes or the pixels: it is told that a picture
//! came (`{ id: "picture", kind: "picture", text: NAME }`) and asks
//! what it is (`picture-info`).
//!
//! The memory is a region of the image's own, as large as the program
//! that is built with it says (`picture_region_bytes` in the root
//! file; the plain `mshrun` has none and takes no pictures). A decoded
//! picture is four bytes a pixel, which no script's own memory holds,
//! and a region in every script runner would be reserved against every
//! script's budget; so the viewer is the runner built again with a
//! region, and only it pays for one. Decoding a file from anywhere is
//! the riskiest thing the desktop does with one: it happens here, in
//! a program that holds a receiver for pictures and nothing else of
//! the user's.
const std = @import("std");
const root = @import("root");
const shared = @import("shared");
const mosslib = @import("mosslib");
const image = mosslib.image;
const usys = @import("usys.zig");
const Document = @import("document.zig").Client;
const guipage = @import("guipage.zig");

const region_bytes: usize = if (@hasDecl(root, "picture_region_bytes")) root.picture_region_bytes else 0;
/// Reserved (`usys.reserved`): committed for the picture being shown,
/// given back when the next is taken, so the viewer is charged for the
/// picture it shows, not the largest it could (DESIGN, "Committed
/// memory"). A commit refused is the picture refused, in words.
var region: [region_bytes]u8 align(4096) linksection(usys.reserved) = undefined;
var region_bits: [mosslib.commit.Region.bitsFor(region_bytes)]u64 = undefined;
var reg: mosslib.commit.Region = undefined;
var reg_up = false;
/// The most of the region the drawing cache commits: a 4K window's
/// pixels (3840 x 2400).
const cache_max_px: usize = 3840 * 2400;

/// The broker's receiver (this program's `documents`), or 0.
pub var receiver: u64 = 0;
pub var log_h: u64 = 0;

pub const Info = struct {
    present: bool = false,
    ok: bool = false,
    name: [256]u8 = undefined,
    name_len: usize = 0,
    w: u32 = 0,
    h: u32 = 0,
    bytes: u64 = 0,
    format: []const u8 = "",
    why: []const u8 = "",

    pub fn nameText(i: *const Info) []const u8 {
        return i.name[0..i.name_len];
    }
};
pub var info: Info = .{};
/// Counts pictures taken: a leaf's cache is a picture's, not a name's.
var generation: u64 = 0;
var rgba: []const u8 = &.{};

/// What was last drawn, kept: a redraw of the same picture at the same
/// size and place copies rows and does not scale again.
const Cache = struct {
    generation: u64 = 0,
    w: usize = 0,
    h: usize = 0,
    zoom: u32 = 0,
    px: u32 = 0,
    py: u32 = 0,
    bg: u32 = 0,
    pixels: []u32 = &.{},
};
var cache: Cache = .{};

var last_poll: u64 = 0;

/// Called from the GUI loop's tick: is there a picture waiting?
pub fn tick() void {
    if (receiver == 0 or region_bytes == 0) return;
    const now = usys.cycles();
    const hz = usys.cycleHz();
    if (last_poll != 0 and (now -% last_poll) < hz / 5) return;
    last_poll = now;
    var doc = (Document.take(receiver) catch return) orelse return;
    defer doc.deinit();
    load(&doc);
    guipage.pushFor("picture", .picture, @intFromBool(info.ok), info.nameText());
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var l: [160]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, fmt, args) catch "pictures: (a long line)");
}

fn refuse(why: []const u8) void {
    info.ok = false;
    info.why = why;
    rgba = &.{};
    say("pictures: refused {s}: {s}", .{ info.nameText(), why });
}

fn load(doc: *Document) void {
    generation += 1;
    cache = .{};
    rgba = &.{};
    info = .{ .present = true };
    // The last picture's memory goes back before this one's is taken.
    if (!reg_up) {
        reg = usys.reservedRegion(&region, &region_bits);
        reg_up = true;
    }
    _ = reg.reset(0);
    // The file's bytes go at the top of the region, read a piece at a
    // time; the decoder works from the bottom up. When it is done the
    // bytes are not needed, and the top is the drawing cache's.
    var total: u64 = 0;
    var got: usize = 0;
    var piece: [shared.picker.max_bytes]u8 = undefined;
    const first = doc.readAt(0, &piece) catch |e| return refuse(reason(e));
    total = first.total;
    info.name_len = @min(doc.name_len, info.name.len);
    @memcpy(info.name[0..info.name_len], doc.name[0..info.name_len]);
    info.bytes = total;
    if (total == 0 or total > region_bytes / 2) return refuse("This picture is too large to open.");
    const file = region[region_bytes - @as(usize, @intCast(total)) ..];
    reg.ensureHigh(region_bytes - file.len) catch return refuse("There is not enough memory to open this picture.");
    @memcpy(file[0..first.len], piece[0..first.len]);
    got = first.len;
    while (got < file.len) {
        const r = doc.readAt(got, &piece) catch |e| return refuse(reason(e));
        if (r.len == 0) break;
        const n = @min(r.len, file.len - got);
        @memcpy(file[got .. got + n], piece[0..n]);
        got += n;
    }
    if (got != file.len) return refuse("The picture changed while it was being read.");
    const kind = image.sniff(file) orelse return refuse("This file is not a PNG, JPEG or GIF picture.");
    info.format = switch (kind) {
        .png => "PNG",
        .jpeg => "JPEG",
        .gif => "GIF",
    };
    var fba = mosslib.commit.Bump.init(&reg, region_bytes - file.len);
    const img = image.decode(fba.allocator(), file) catch |e| return refuse(switch (e) {
        error.OutOfMemory => if (reg.last_refusal != null) "There is not enough memory to show this picture." else "This picture is too large to show.",
        error.BadImage => "This picture is damaged and cannot be shown.",
        error.Unsupported => "This kind of picture is not supported.",
    });
    info.w = img.w;
    info.h = img.h;
    // The cache needs a window's worth of pixels above what the
    // decoder left in use.
    const used = std.mem.alignForward(usize, fba.end, 16);
    const room: usize = @min((region_bytes - used) / 4, cache_max_px);
    if (room < 64 * 64) return refuse("This picture is too large to show.");
    reg.commitRange(used, room * 4) catch return refuse("There is not enough memory to show this picture.");
    cache.pixels = @as([*]u32, @ptrCast(@alignCast(region[used..].ptr)))[0..room];
    rgba = img.rgba;
    info.ok = true;
    say("pictures: showing {s} {d}x{d} {s}", .{ info.nameText(), info.w, info.h, info.format });
}

fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.NotPicture => "This file is not a PNG, JPEG or GIF picture.",
        error.FileTooLarge => "This picture is too large to open (48 MB maximum).",
        error.FileNotFound => "This file is no longer available.",
        error.NotFile => "This is not a regular file.",
        else => "The picture could not be read.",
    };
}

/// How the picture sits in a leaf `w` by `h`: the zoom in permille of
/// its own size (0 asks for the whole picture, never enlarged), and
/// where its top left corner goes (`pan` 0 to 1000 across whatever
/// does not fit).
pub const Placing = struct { zoom: u32, pan_x: u32, pan_y: u32 };

/// The zoom that shows the whole picture in `w` by `h`, in permille.
pub fn fitZoom(w: usize, h: usize) u32 {
    if (!info.ok or info.w == 0 or info.h == 0) return 1000;
    const zx = w * 1000 / info.w;
    const zy = h * 1000 / info.h;
    return @intCast(std.math.clamp(@min(zx, zy), 1, 1000));
}

/// Draw the picture into a `w` by `h` leaf, a row at a time through
/// `row(ctx, index, pixels)`. False when there is none to draw.
pub fn draw(w: usize, h: usize, place: Placing, bg: u32, ctx: *anyopaque, row: *const fn (ctx: *anyopaque, index: usize, src: []const u32) void) bool {
    if (!info.ok or w == 0 or h == 0 or w * h > cache.pixels.len) return false;
    const zoom: u32 = if (place.zoom == 0) fitZoom(w, h) else std.math.clamp(place.zoom, 10, 8000);
    if (!(cache.generation == generation and cache.w == w and cache.h == h and cache.zoom == zoom and cache.px == place.pan_x and cache.py == place.pan_y and cache.bg == bg)) {
        scale(w, h, zoom, place.pan_x, place.pan_y, bg);
        cache.generation = generation;
        cache.w = w;
        cache.h = h;
        cache.zoom = zoom;
        cache.px = place.pan_x;
        cache.py = place.pan_y;
        cache.bg = bg;
    }
    for (0..h) |y| row(ctx, y, cache.pixels[y * w ..][0..w]);
    return true;
}

/// The picture at `zoom` permille into the cache. Shown smaller, each
/// screen pixel is the average of up to sixteen of the picture's,
/// spread evenly over the ones it covers; shown larger, it is the one
/// it falls in. A pixel that is not opaque is laid over `bg`.
fn scale(w: usize, h: usize, zoom: u32, pan_x: u32, pan_y: u32, bg: u32) void {
    const iw: usize = info.w;
    const ih: usize = info.h;
    // The picture's size on the screen, and where it starts: centred
    // when it is smaller than the leaf, panned over what overflows.
    const sw = @max(1, iw * zoom / 1000);
    const sh = @max(1, ih * zoom / 1000);
    const ox: isize = if (sw <= w) @intCast((w - sw) / 2) else -@as(isize, @intCast((sw - w) * @min(pan_x, 1000) / 1000));
    const oy: isize = if (sh <= h) @intCast((h - sh) / 2) else -@as(isize, @intCast((sh - h) * @min(pan_y, 1000) / 1000));
    const bg_r = (bg >> 16) & 0xff;
    const bg_g = (bg >> 8) & 0xff;
    const bg_b = bg & 0xff;
    // How many of the picture's pixels one screen pixel covers, and
    // how many of them are read (at most four each way).
    const span = @max(1, 1000 / zoom);
    const taps = @min(span, 4);
    for (0..h) |y| {
        const out = cache.pixels[y * w ..][0..w];
        const ry = @as(isize, @intCast(y)) - oy;
        if (ry < 0 or ry >= sh) {
            @memset(out, bg);
            continue;
        }
        const sy0 = @as(usize, @intCast(ry)) * 1000 / zoom;
        for (out, 0..) |*o, x| {
            const rx = @as(isize, @intCast(x)) - ox;
            if (rx < 0 or rx >= sw) {
                o.* = bg;
                continue;
            }
            const sx0 = @as(usize, @intCast(rx)) * 1000 / zoom;
            var r: usize = 0;
            var g: usize = 0;
            var b: usize = 0;
            var a: usize = 0;
            var n: usize = 0;
            for (0..taps) |ty| {
                const sy = @min(sy0 + ty * span / taps, ih - 1);
                for (0..taps) |tx| {
                    const sx = @min(sx0 + tx * span / taps, iw - 1);
                    const p = rgba[(sy * iw + sx) * 4 ..][0..4];
                    const pa: usize = p[3];
                    r += p[0] * pa;
                    g += p[1] * pa;
                    b += p[2] * pa;
                    a += pa;
                    n += 1;
                }
            }
            // Laid over the ground by how opaque the average is.
            const full = n * 255;
            const rr = (r + bg_r * (full - a)) / full;
            const gg = (g + bg_g * (full - a)) / full;
            const bb = (b + bg_b * (full - a)) / full;
            o.* = 0xff000000 | (@as(u32, @intCast(rr)) << 16) | (@as(u32, @intCast(gg)) << 8) | @as(u32, @intCast(bb));
        }
    }
}
