//! CSS filter functions over a premultiplied surface (Filter Effects 1
//! §13, "Shorthands defined in terms of filter primitives"): what
//! `filter` does to an element's rendering and `backdrop-filter`
//! (Filter Effects 2 §3) to what is behind it. The painter renders the
//! element (or copies the backdrop) into a `Surface`, `apply` runs the
//! functions in the order written, and the painter composites the result
//! through the element's clip, opacity and transform.
//!
//! A pixel is `0xAARRGGBB` with the colour premultiplied by alpha. The
//! colour functions are the spec's colour matrices and transfer
//! functions, applied to the unpremultiplied colour in sRGB (as browsers
//! apply the shorthands) and clamped after each function, as the
//! primitives' 8-bit results are. `blur()` is the spec's approximation
//! of a Gaussian (§15.11, `feGaussianBlur`, as SVG 1.1 gives it): three
//! successive box blurs of size d = ⌊s·3·√(2π)/4 + ½⌋ along each axis,
//! for odd d centred, for even d two of size d offset half a pixel
//! either way and one of size d + 1 centred. Outside the surface is
//! transparent black (the element's own filter, §15.11's edge mode
//! `none`) or the edge pixel repeated (a backdrop, whose edge Chrome
//! extends, `Edge.clamp`). A large deviation blurs a reduced copy —
//! the surface averaged over k×k blocks, blurred with s/k, and
//! stretched back bilinearly — so the cost is the surface's size, not
//! its size times the radius: k is the power of two that brings s/k
//! under `reduce_above` (8), which keeps the result within about 3% of the
//! exact passes' (the averaging is itself a blur of deviation k/√12,
//! folded into the remainder; the test below measures it). The passes
//! are running sums, so their cost does not grow with the radius either;
//! the reduction cuts the pixels they run over by k².
//!
//! Written from the specifications alone; no other engine's code was
//! read.
const std = @import("std");
const style = @import("style.zig");
const color = @import("color.zig");

pub const Surface = struct {
    px: []u32,
    w: usize,
    h: usize,
};

pub const Edge = enum { transparent, clamp };

/// The deviation past which a blur works on a reduced copy.
pub const reduce_above: f64 = 8;

/// How far a filter list can move ink past what it is given: left, top,
/// right, bottom, in pixels (a blur's reach is three deviations; a
/// shadow's its offset and its blur's reach). The painter grows the
/// surface by this so the blur has room to spread.
pub fn outset(fns: []const style.FilterFn) [4]f64 {
    var o: [4]f64 = .{ 0, 0, 0, 0 };
    for (fns) |f| switch (f) {
        .blur => |sd| {
            const r = reach(sd);
            for (&o) |*v| v.* += r;
        },
        .drop_shadow => |ds| {
            // The shadow of what the functions before made.
            const r = reach(ds.blur / 2);
            o[0] += @max(0, r - ds.dx);
            o[2] += @max(0, r + ds.dx);
            o[1] += @max(0, r - ds.dy);
            o[3] += @max(0, r + ds.dy);
        },
        else => {},
    };
    return o;
}

/// How far three box blurs for deviation `sd` reach (a little past the
/// boxes' own half-widths, three deviations in all).
pub fn reach(sd: f64) f64 {
    if (sd <= 0) return 0;
    return @ceil(sd * 3) + 1;
}

/// The block a list's blurs reduce by (1: none): a part of a surface
/// that starts on a multiple of it from the surface's corner blurs to the
/// same pixels as the whole surface does there.
pub fn grid(fns: []const style.FilterFn) usize {
    var g: usize = 1;
    for (fns) |f| switch (f) {
        .blur => |sd| g = @max(g, reduction(sd)),
        .drop_shadow => |ds| g = @max(g, reduction(ds.blur / 2)),
        else => {},
    };
    return g;
}

fn reduction(sd: f64) usize {
    var k: usize = 1;
    while (sd / @as(f64, @floatFromInt(k)) > reduce_above and k < 16) k *= 2;
    return k;
}

/// Whether the list does anything (a `blur(0)` or `brightness(1)` alone
/// leaves the pixels as they are, but still makes a stacking context).
pub fn isIdentity(fns: []const style.FilterFn) bool {
    for (fns) |f| switch (f) {
        .blur => |sd| if (sd > 0) return false,
        .brightness, .contrast, .saturate, .opacity => |v| if (v != 1) return false,
        .grayscale, .invert, .sepia => |v| if (v != 0) return false,
        .hue_rotate => |d| if (@mod(d, 360) != 0) return false,
        .drop_shadow => return false,
    };
    return true;
}

pub const Error = error{OutOfMemory};

/// Run the functions over the surface in order. `scratch` lends the
/// working memory (a row, a reduced copy, a second surface for a blur's
/// vertical passes or a shadow) and gets it back before this returns.
pub fn apply(scratch: std.mem.Allocator, s: Surface, fns: []const style.FilterFn, current: color.Color, edge: Edge) Error!void {
    var i: usize = 0;
    while (i < fns.len) {
        switch (fns[i]) {
            .blur => |sd| {
                try blur(scratch, s, sd, edge);
                i += 1;
            },
            .drop_shadow => |ds| {
                try dropShadow(scratch, s, ds.dx, ds.dy, ds.blur, ds.color orelse current);
                i += 1;
            },
            else => {
                // A run of colour functions, in one pass over the pixels.
                var j = i;
                while (j < fns.len and fns[j] != .blur and fns[j] != .drop_shadow) j += 1;
                colorRun(s, fns[i..j]);
                i = j;
            },
        }
    }
}

// --------------------------------------------------------------- colour

/// A colour function as a 3×4 matrix over (r, g, b, 1) and a factor on
/// alpha (`opacity()`).
const Mat = struct { m: [3][4]f64, alpha: f64 = 1 };

fn matrixOf(f: style.FilterFn) Mat {
    const id: [3][4]f64 = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 } };
    switch (f) {
        .brightness => |a| return .{ .m = .{ .{ a, 0, 0, 0 }, .{ 0, a, 0, 0 }, .{ 0, 0, a, 0 } } },
        .contrast => |a| {
            const o = 0.5 - 0.5 * a;
            return .{ .m = .{ .{ a, 0, 0, o }, .{ 0, a, 0, o }, .{ 0, 0, a, o } } };
        },
        .invert => |a| {
            const k = 1 - 2 * a;
            return .{ .m = .{ .{ k, 0, 0, a }, .{ 0, k, 0, a }, .{ 0, 0, k, a } } };
        },
        .opacity => |a| return .{ .m = id, .alpha = a },
        .grayscale => |a| {
            const g = 1 - a;
            return .{ .m = .{
                .{ 0.2126 + 0.7874 * g, 0.7152 - 0.7152 * g, 0.0722 - 0.0722 * g, 0 },
                .{ 0.2126 - 0.2126 * g, 0.7152 + 0.2848 * g, 0.0722 - 0.0722 * g, 0 },
                .{ 0.2126 - 0.2126 * g, 0.7152 - 0.7152 * g, 0.0722 + 0.9278 * g, 0 },
            } };
        },
        .sepia => |a| {
            const g = 1 - a;
            return .{ .m = .{
                .{ 0.393 + 0.607 * g, 0.769 - 0.769 * g, 0.189 - 0.189 * g, 0 },
                .{ 0.349 - 0.349 * g, 0.686 + 0.314 * g, 0.168 - 0.168 * g, 0 },
                .{ 0.272 - 0.272 * g, 0.534 - 0.534 * g, 0.131 + 0.869 * g, 0 },
            } };
        },
        .saturate => |sv| return .{ .m = .{
            .{ 0.213 + 0.787 * sv, 0.715 - 0.715 * sv, 0.072 - 0.072 * sv, 0 },
            .{ 0.213 - 0.213 * sv, 0.715 + 0.285 * sv, 0.072 - 0.072 * sv, 0 },
            .{ 0.213 - 0.213 * sv, 0.715 - 0.715 * sv, 0.072 + 0.928 * sv, 0 },
        } },
        .hue_rotate => |deg| {
            const r = deg * std.math.pi / 180;
            const c = @cos(r);
            const sn = @sin(r);
            return .{ .m = .{
                .{ 0.213 + c * 0.787 - sn * 0.213, 0.715 - c * 0.715 - sn * 0.715, 0.072 - c * 0.072 + sn * 0.928, 0 },
                .{ 0.213 - c * 0.213 + sn * 0.143, 0.715 + c * 0.285 + sn * 0.140, 0.072 - c * 0.072 - sn * 0.283, 0 },
                .{ 0.213 - c * 0.213 - sn * 0.787, 0.715 - c * 0.715 + sn * 0.715, 0.072 + c * 0.928 + sn * 0.072, 0 },
            } };
        },
        .blur, .drop_shadow => return .{ .m = id },
    }
}

fn colorRun(s: Surface, fns: []const style.FilterFn) void {
    var mats: [16]Mat = undefined;
    const n = @min(fns.len, mats.len);
    for (fns[0..n], 0..) |f, k| mats[k] = matrixOf(f);
    for (s.px[0 .. s.w * s.h]) |*p| {
        const v = p.*;
        const a8 = v >> 24;
        if (a8 == 0) continue;
        var a: f64 = @as(f64, @floatFromInt(a8)) / 255;
        // Unpremultiplied, in [0, 1].
        var c: [3]f64 = .{
            @min(1, @as(f64, @floatFromInt((v >> 16) & 0xff)) / 255 / a),
            @min(1, @as(f64, @floatFromInt((v >> 8) & 0xff)) / 255 / a),
            @min(1, @as(f64, @floatFromInt(v & 0xff)) / 255 / a),
        };
        for (mats[0..n]) |m| {
            var o: [3]f64 = undefined;
            for (0..3) |r| o[r] = std.math.clamp(m.m[r][0] * c[0] + m.m[r][1] * c[1] + m.m[r][2] * c[2] + m.m[r][3], 0, 1);
            c = o;
            a = std.math.clamp(a * m.alpha, 0, 1);
        }
        const ai: u32 = @intFromFloat(@round(a * 255));
        if (ai == 0) {
            p.* = 0;
            continue;
        }
        const af: f64 = @as(f64, @floatFromInt(ai)) / 255;
        var out: u32 = ai << 24;
        inline for (.{ 16, 8, 0 }, 0..) |sh, k| out |= @as(u32, @intFromFloat(@round(c[k] * af * 255))) << sh;
        p.* = out;
    }
}

// ----------------------------------------------------------------- blur

/// The box sizes of the three passes for deviation `sd`: each pass's
/// window as offsets [lo, hi] about the pixel.
fn boxes(sd: f64) [3][2]isize {
    const d: isize = @intFromFloat(@floor(sd * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
    if (d <= 1) return .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    if (@mod(d, 2) == 1) {
        const r = @divTrunc(d - 1, 2);
        return .{ .{ -r, r }, .{ -r, r }, .{ -r, r } };
    }
    const h = @divTrunc(d, 2);
    return .{ .{ -h, h - 1 }, .{ -h + 1, h }, .{ -h, h } };
}

/// A Gaussian blur of deviation `sd` (in surface pixels), in place.
pub fn blur(scratch: std.mem.Allocator, s: Surface, sd: f64, edge: Edge) Error!void {
    if (sd <= 0 or s.w == 0 or s.h == 0) return;
    const k = reduction(sd);
    if (k == 1) return blurExact(scratch, s, sd, edge);
    // Reduced: average k×k blocks, blur what is left of the deviation
    // (the averaging contributed k/√12 of it), stretch back.
    const kf: f64 = @floatFromInt(k);
    const box_sd = kf / @sqrt(12.0);
    const rest = @sqrt(@max(0, sd * sd - box_sd * box_sd)) / kf;
    const rw = (s.w + k - 1) / k;
    const rh = (s.h + k - 1) / k;
    const small = try rawSlice(u32, scratch, rw * rh);
    defer rawFree(u32, scratch, small);
    reduce(s, .{ .px = small, .w = rw, .h = rh }, k, edge);
    try blurExact(scratch, .{ .px = small, .w = rw, .h = rh }, rest, edge);
    const cols = try rawSlice(StretchCol, scratch, s.w);
    defer rawFree(StretchCol, scratch, cols);
    stretch(.{ .px = small, .w = rw, .h = rh }, s, k, cols);
}

/// A blur that works on a reduced copy, stopped before the stretch:
/// what `blur` would stretch back to `s`'s size (`Reduced.rows` gives any
/// rows of that, the same pixels `blur` makes there). Null when the blur
/// does not reduce (`list` is not one blur, or its deviation is small).
/// The reduced surface is `out`'s, at most `s`'s pixels over k².
pub const Reduced = struct {
    small: Surface,
    k: usize,
    /// The full surface's size.
    w: usize,
    h: usize,

    /// Rows [y0, y1) of the stretched surface into `out` (w wide), with
    /// the column table from `scratch`.
    pub fn rows(r: Reduced, scratch: std.mem.Allocator, y0: usize, y1: usize, out: []u32) Error!void {
        const cols = try rawSlice(StretchCol, scratch, r.w);
        defer rawFree(StretchCol, scratch, cols);
        stretchRows(r.small, .{ .px = out, .w = r.w, .h = y1 - y0 }, r.k, cols, y0);
    }
};

/// The reduced size of a single reducing blur over a `w`×`h` surface
/// (null: `fns` is not that).
pub fn reducedSize(fns: []const style.FilterFn, w: usize, h: usize) ?[3]usize {
    if (fns.len != 1) return null;
    const sd = switch (fns[0]) {
        .blur => |v| v,
        else => return null,
    };
    if (sd <= 0) return null;
    const k = reduction(sd);
    if (k == 1) return null;
    return .{ (w + k - 1) / k, (h + k - 1) / k, k };
}

/// `s` reduced and blurred into `out` (`reducedSize` pixels), as `blur`
/// does before it stretches.
pub fn blurReduced(scratch: std.mem.Allocator, s: Surface, fns: []const style.FilterFn, edge: Edge, out: []u32) Error!Reduced {
    const sd = fns[0].blur;
    const k = reduction(sd);
    const kf: f64 = @floatFromInt(k);
    const box_sd = kf / @sqrt(12.0);
    const rest = @sqrt(@max(0, sd * sd - box_sd * box_sd)) / kf;
    const small: Surface = .{ .px = out, .w = (s.w + k - 1) / k, .h = (s.h + k - 1) / k };
    reduce(s, small, k, edge);
    try blurExact(scratch, small, rest, edge);
    return .{ .small = small, .k = k, .w = s.w, .h = s.h };
}

fn blurExact(scratch: std.mem.Allocator, s: Surface, sd: f64, edge: Edge) Error!void {
    const bx = boxes(sd);
    if (bx[2][1] - bx[2][0] == 0) return;
    const row = try rawSlice(u32, scratch, @max(s.w, s.h));
    defer rawFree(u32, scratch, row);
    for (0..s.h) |y| {
        const line = s.px[y * s.w .. (y + 1) * s.w];
        for (bx) |b| boxLine(line, row[0..s.w], b, edge);
    }
    // Down the columns: every column at once, a row at a time, into a
    // second surface and back (the passes ping-pong).
    const tmp = try rawSlice(u32, scratch, s.w * s.h);
    defer rawFree(u32, scratch, tmp);
    const sums = try rawSlice(V4, scratch, s.w);
    defer rawFree(V4, scratch, sums);
    var src = s.px;
    var dst = tmp;
    for (bx) |b| {
        boxColumns(src, dst, s.w, s.h, b, edge, sums);
        const t = src;
        src = dst;
        dst = t;
    }
    // Three passes: the result is in `tmp`.
    @memcpy(s.px[0 .. s.w * s.h], src[0 .. s.w * s.h]);
}

/// A pixel's four channels, widened for sums.
const V4 = @Vector(4, u32);

fn widen(v: u32) V4 {
    const b: @Vector(4, u8) = @bitCast(v);
    return b;
}

/// Sums over a window of `size` back to a pixel: each channel times
/// 2¹⁶ / size, rounded (within a sixteenth of a level for the windows a
/// blur uses, at most 63 wide: `reduce_above` keeps them so).
fn narrow(sum: V4, inv: u32) u32 {
    const q = (sum * @as(V4, @splat(inv)) + @as(V4, @splat(1 << 15))) >> @splat(16);
    const c: @Vector(4, u8) = @intCast(@min(q, @as(V4, @splat(255))));
    return @bitCast(c);
}

fn recip(size: u64) u32 {
    return @intCast((@as(u64, 1) << 16) / size);
}

/// One box pass along a line, window [b[0], b[1]] about each pixel.
fn boxLine(line: []u32, out: []u32, b: [2]isize, edge: Edge) void {
    const n: isize = @intCast(line.len);
    const inv = recip(@intCast(b[1] - b[0] + 1));
    var sum: V4 = @splat(0);
    // The window for x = 0.
    var i = b[0];
    while (i <= b[1]) : (i += 1) sum += widen(at(line, i, n, edge));
    for (0..line.len) |xu| {
        const x: isize = @intCast(xu);
        out[xu] = narrow(sum, inv);
        sum += widen(at(line, x + b[1] + 1, n, edge));
        sum -= widen(at(line, x + b[0], n, edge));
    }
    @memcpy(line, out[0..line.len]);
}

fn at(line: []const u32, i: isize, n: isize, edge: Edge) u32 {
    if (i >= 0 and i < n) return line[@intCast(i)];
    return switch (edge) {
        .transparent => 0,
        .clamp => line[@intCast(std.math.clamp(i, 0, n - 1))],
    };
}

fn addPx(sum: *[4]u64, v: u32, sign: i2) void {
    if (v == 0) return;
    inline for (0..4) |c| {
        const ch: u64 = (v >> (24 - 8 * c)) & 0xff;
        if (sign > 0) sum[c] += ch else sum[c] -= ch;
    }
}

fn avg(sum: [4]u64, inv: u64) u32 {
    var out: u32 = 0;
    inline for (0..4) |c| {
        const v = (sum[c] * inv + (@as(u64, 1) << 31)) >> 32;
        out |= @as(u32, @intCast(@min(255, v))) << (24 - 8 * c);
    }
    return out;
}

/// One box pass down every column: `dst` row y is the window of `src`
/// rows [y + b[0], y + b[1]].
fn boxColumns(src: []const u32, dst: []u32, w: usize, h: usize, b: [2]isize, edge: Edge, sums: []V4) void {
    const n: isize = @intCast(h);
    const inv = recip(@intCast(b[1] - b[0] + 1));
    @memset(sums, @splat(0));
    var i = b[0];
    while (i <= b[1]) : (i += 1) if (rowAt(i, n, edge)) |r| addRow(sums, src[r * w .. (r + 1) * w], true);
    for (0..h) |yu| {
        const y: isize = @intCast(yu);
        const out = dst[yu * w .. (yu + 1) * w];
        for (out, sums[0..w]) |*o, sv| o.* = narrow(sv, inv);
        if (rowAt(y + b[1] + 1, n, edge)) |r| addRow(sums, src[r * w .. (r + 1) * w], true);
        if (rowAt(y + b[0], n, edge)) |r| addRow(sums, src[r * w .. (r + 1) * w], false);
    }
}

fn rowAt(i: isize, n: isize, edge: Edge) ?usize {
    if (i >= 0 and i < n) return @intCast(i);
    return switch (edge) {
        .transparent => null,
        .clamp => @intCast(std.math.clamp(i, 0, n - 1)),
    };
}

fn addRow(sums: []V4, row: []const u32, add: bool) void {
    if (add) {
        for (row, sums[0..row.len]) |v, *sv| sv.* += widen(v);
    } else {
        for (row, sums[0..row.len]) |v, *sv| sv.* -= widen(v);
    }
}

/// `small` as the k×k block averages of `s` (a block past the edge
/// counts what is outside as transparent, or, clamped, only what is in).
fn reduce(s: Surface, small: Surface, k: usize, edge: Edge) void {
    for (0..small.h) |by| for (0..small.w) |bx| {
        var sum: V4 = @splat(0);
        var count: u64 = 0;
        for (by * k..@min(s.h, by * k + k)) |y| for (bx * k..@min(s.w, bx * k + k)) |x| {
            sum += widen(s.px[y * s.w + x]);
            count += 1;
        };
        const div: u64 = if (edge == .clamp) @max(1, count) else k * k;
        small.px[by * small.w + bx] = narrow(sum, recip(div));
    };
}

/// `s` as `small` stretched k times, bilinearly between block centres.
/// A column's taps and weight depend on x alone: worked out once per
/// column into `cols` (the arithmetic per pixel as before, hoisted),
/// not once per pixel.
fn stretch(small: Surface, s: Surface, k: usize, cols: []StretchCol) void {
    stretchRows(small, s, k, cols, 0);
}

/// `s` as the rows [first, first + s.h) of `small` stretched k times to
/// the full size (`stretch` is all of them).
fn stretchRows(small: Surface, s: Surface, k: usize, cols: []StretchCol, first: usize) void {
    const kf: f64 = @floatFromInt(k);
    const mw: f64 = @floatFromInt(small.w - 1);
    const mh: f64 = @floatFromInt(small.h - 1);
    for (cols[0..s.w], 0..) |*c, x| {
        const fx = std.math.clamp((@as(f64, @floatFromInt(x)) + 0.5) / kf - 0.5, 0, mw);
        const x0: usize = @intFromFloat(@floor(fx));
        c.* = .{ .x0 = @intCast(x0), .x1 = @intCast(@min(small.w - 1, x0 + 1)), .t = @intFromFloat(@round((fx - @floor(fx)) * 256)) };
    }
    for (0..s.h) |yr| {
        const y = first + yr;
        const fy = std.math.clamp((@as(f64, @floatFromInt(y)) + 0.5) / kf - 0.5, 0, mh);
        const y0: usize = @intFromFloat(@floor(fy));
        const y1 = @min(small.h - 1, y0 + 1);
        const ty: u32 = @intFromFloat(@round((fy - @floor(fy)) * 256));
        const r0 = small.px[y0 * small.w ..][0..small.w];
        const r1 = small.px[y1 * small.w ..][0..small.w];
        const out = s.px[yr * s.w ..][0..s.w];
        for (out, cols[0..s.w]) |*o, c| {
            const a = lerp(r0[c.x0], r0[c.x1], c.t);
            const b = lerp(r1[c.x0], r1[c.x1], c.t);
            o.* = lerp(a, b, ty);
        }
    }
}

const StretchCol = struct { x0: u32, x1: u32, t: u32 };

/// Working memory a pass writes whole before it reads it: taken raw, as
/// `Allocator.alloc` in a safe build fills every byte with 0xAA first (a
/// pass over a blurred layer's whole surface for nothing).
fn rawSlice(comptime T: type, a: std.mem.Allocator, n: usize) Error![]T {
    const bytes = a.rawAlloc(n * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    const ptr: [*]T = @ptrCast(@alignCast(bytes));
    return ptr[0..n];
}

fn rawFree(comptime T: type, a: std.mem.Allocator, v: []T) void {
    a.rawFree(std.mem.sliceAsBytes(v), .of(T), @returnAddress());
}

fn lerp(a: u32, b: u32, t: u32) u32 {
    if (a == b) return a;
    const q = (widen(a) * @as(V4, @splat(256 - t)) + widen(b) * @as(V4, @splat(t)) + @as(V4, @splat(128))) >> @splat(8);
    const c: @Vector(4, u8) = @intCast(q);
    return @bitCast(c);
}

// ---------------------------------------------------------- drop shadow

/// `drop-shadow()`: the surface's alpha in the shadow's colour, blurred
/// (a radius, half of it the deviation, as `box-shadow`'s), moved by the
/// offset, under the surface (Filter Effects 1 §13.10).
fn dropShadow(scratch: std.mem.Allocator, s: Surface, dx: f64, dy: f64, radius: f64, c: color.Color) Error!void {
    const sh = try scratch.alloc(u32, s.w * s.h);
    defer scratch.free(sh);
    const ca = c.a;
    for (s.px[0 .. s.w * s.h], sh) |v, *o| {
        const a: f64 = @as(f64, @floatFromInt(v >> 24)) / 255 * ca;
        if (a <= 0) {
            o.* = 0;
            continue;
        }
        const ai: u32 = @intFromFloat(@round(a * 255));
        o.* = (ai << 24) | (@as(u32, @intFromFloat(@round(c.r * a))) << 16) | (@as(u32, @intFromFloat(@round(c.g * a))) << 8) | @as(u32, @intFromFloat(@round(c.b * a)));
    }
    try blur(scratch, .{ .px = sh, .w = s.w, .h = s.h }, radius / 2, .transparent);
    const ox: isize = @intFromFloat(@round(dx));
    const oy: isize = @intFromFloat(@round(dy));
    const w: isize = @intCast(s.w);
    const h: isize = @intCast(s.h);
    for (0..s.h) |yu| for (0..s.w) |xu| {
        const sx = @as(isize, @intCast(xu)) - ox;
        const sy = @as(isize, @intCast(yu)) - oy;
        if (sx < 0 or sy < 0 or sx >= w or sy >= h) continue;
        const shadow = sh[@intCast(sy * w + sx)];
        if (shadow == 0) continue;
        const p = &s.px[yu * s.w + xu];
        p.* = over(p.*, shadow);
    };
}

/// Premultiplied `top` over `bottom`.
pub fn over(top: u32, bottom: u32) u32 {
    const ta = top >> 24;
    if (ta == 255) return top;
    if (ta == 0 and top == 0) return bottom;
    const k = 255 - ta;
    var out: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |sh| {
        const t = (top >> sh) & 0xff;
        const b = (bottom >> sh) & 0xff;
        const v: u32 = @min(255, t + (b * k + 127) / 255);
        out |= v << sh;
    }
    return out;
}

// ---------------------------------------------------------------- tests

fn testSurface(a: std.mem.Allocator, w: usize, h: usize) !Surface {
    const px = try a.alloc(u32, w * h);
    @memset(px, 0);
    return .{ .px = px, .w = w, .h = h };
}

test "filter: a blur keeps the ink and spreads it as a Gaussian does" {
    const a = std.testing.allocator;
    const s = try testSurface(a, 101, 1);
    defer a.free(s.px);
    s.px[50] = 0xffffffff;
    // Rows only: a one-row surface's vertical passes see a single row.
    // Clamped above and below: the vertical passes leave the row as it
    // is, the horizontal ones spread it, symmetric and falling away.
    try blurExact(a, s, 5, .clamp);
    try std.testing.expect(s.px[50] >> 24 >= s.px[53] >> 24);
    try std.testing.expect(s.px[53] >> 24 >= s.px[60] >> 24);
    try std.testing.expectEqual(s.px[45] >> 24, s.px[55] >> 24);
}

test "filter: blur of a flat surface with clamped edges changes nothing" {
    const a = std.testing.allocator;
    const s = try testSurface(a, 40, 30);
    defer a.free(s.px);
    @memset(s.px, 0xff336699);
    try blur(a, s, 3, .clamp);
    for (s.px) |v| try std.testing.expectEqual(@as(u32, 0xff336699), v);
    try blur(a, s, 20, .clamp);
    for (s.px) |v| try std.testing.expectEqual(@as(u32, 0xff336699), v);
}

test "filter: a reduced blur agrees with the exact one within a few levels" {
    const a = std.testing.allocator;
    const w = 240;
    const h = 200;
    const exact = try testSurface(a, w, h);
    defer a.free(exact.px);
    const fast = try testSurface(a, w, h);
    defer a.free(fast.px);
    for ([_]f64{ 12, 40 }) |sd| {
        // A white square on transparent, off the reduction's grid.
        @memset(exact.px, 0);
        @memset(fast.px, 0);
        for (70..131) |y| for (83..157) |x| {
            exact.px[y * w + x] = 0xffffffff;
            fast.px[y * w + x] = 0xffffffff;
        };
        try blurExact(a, exact, sd, .transparent);
        try blur(a, fast, sd, .transparent);
        var worst: u32 = 0;
        for (exact.px, fast.px) |e, f| {
            const ea = e >> 24;
            const fa = f >> 24;
            worst = @max(worst, if (ea > fa) ea - fa else fa - ea);
        }
        // Out of 255: about 3%.
        std.testing.expect(worst <= 8) catch |e| {
            std.debug.print("blur({d}): reduced differs from exact by {d}\n", .{ sd, worst });
            return e;
        };
    }
}

test "filter: the colour functions" {
    const a = std.testing.allocator;
    const s = try testSurface(a, 1, 1);
    defer a.free(s.px);
    const cases = [_]struct { f: style.FilterFn, in: u32, out: u32 }{
        .{ .f = .{ .invert = 1 }, .in = 0xff000000, .out = 0xffffffff },
        .{ .f = .{ .invert = 0.5 }, .in = 0xffffffff, .out = 0xff808080 },
        .{ .f = .{ .grayscale = 1 }, .in = 0xffff0000, .out = 0xff363636 },
        .{ .f = .{ .brightness = 0.5 }, .in = 0xffffffff, .out = 0xff808080 },
        .{ .f = .{ .brightness = 2 }, .in = 0xff808080, .out = 0xffffffff },
        .{ .f = .{ .contrast = 0 }, .in = 0xff102030, .out = 0xff808080 },
        .{ .f = .{ .opacity = 0.5 }, .in = 0xffffffff, .out = 0x80808080 },
        .{ .f = .{ .saturate = 0 }, .in = 0xff00ff00, .out = 0xffb6b6b6 },
        .{ .f = .{ .hue_rotate = 360 }, .in = 0xff123456, .out = 0xff123456 },
        .{ .f = .{ .sepia = 0 }, .in = 0xff123456, .out = 0xff123456 },
        // Premultiplied in and out: a half-transparent white inverted is
        // a half-transparent black.
        .{ .f = .{ .invert = 1 }, .in = 0x80808080, .out = 0x80000000 },
    };
    for (cases) |cs| {
        s.px[0] = cs.in;
        try apply(a, s, &.{cs.f}, color.Color.rgb(0, 0, 0), .transparent);
        std.testing.expectEqual(cs.out, s.px[0]) catch |e| {
            std.debug.print("{s}: {x} -> {x}, want {x}\n", .{ @tagName(cs.f), cs.in, s.px[0], cs.out });
            return e;
        };
    }
}

test "filter: a drop shadow lands under the ink at its offset" {
    const a = std.testing.allocator;
    const s = try testSurface(a, 20, 20);
    defer a.free(s.px);
    for (2..6) |y| for (2..6) |x| {
        s.px[y * 20 + x] = 0xff00ff00;
    };
    try apply(a, s, &.{.{ .drop_shadow = .{ .dx = 8, .dy = 8, .blur = 0, .color = color.Color.rgb(255, 0, 0) } }}, color.Color.rgb(0, 0, 0), .transparent);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), s.px[3 * 20 + 3]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), s.px[11 * 20 + 11]);
    try std.testing.expectEqual(@as(u32, 0), s.px[17 * 20 + 17]);
}

test "filter: the outset a list needs" {
    const o = outset(&.{ .{ .blur = 4 }, .{ .drop_shadow = .{ .dx = 10, .dy = -5, .blur = 0, .color = null } } });
    try std.testing.expectEqual(@as(f64, 13), o[0]);
    try std.testing.expect(o[2] >= 13);
    try std.testing.expect(isIdentity(&.{ .{ .blur = 0 }, .{ .brightness = 1 } }));
    try std.testing.expect(!isIdentity(&.{.{ .invert = 1 }}));
}

// What a blur costs (printed, not asserted: the host's load moves it):
// a megapixel surface of noise, the deviations DESIGN quotes.
test "filter: blur, timed per megapixel" {
    const a = std.testing.allocator;
    const w = 1000;
    const h = 1000;
    const s = try testSurface(a, w, h);
    defer a.free(s.px);
    var rng = std.Random.DefaultPrng.init(7);
    for ([_]f64{ 4, 16, 40 }) |sd| {
        for (s.px) |*p| {
            const v = rng.random().int(u8);
            p.* = 0xff000000 | @as(u32, v) << 16 | @as(u32, v) << 8 | v;
        }
        var best: u64 = std.math.maxInt(u64);
        for (0..3) |_| {
            const t0 = std.Io.Clock.awake.now(std.testing.io);
            try blur(a, s, sd, .transparent);
            best = @min(best, @as(u64, @intCast(t0.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds)));
        }
        std.debug.print("filter: blur({d}px) of a megapixel: {d:.1} ms\n", .{ sd, @as(f64, @floatFromInt(best)) / 1e6 });
    }
}
