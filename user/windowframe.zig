//! The window frame: the chrome and the surface every graphical window
//! shares — a macOS-style titlebar (three traffic-light dots, a centred
//! title, the rest a drag handle), dragging, edge-snapping, minimize /
//! maximize, focus dimming — plus the drawing primitives and the system
//! font that paint it. It owns the compositor surface (create / commit /
//! move / resize / destroy), so a client only draws CONTENT into the area
//! below the titlebar (`contentRect`) and routes pointer events through
//! `onPointer`, which returns what the frame did (a drag, a snap, a close).
//!
//! Clients include the mshl widget runtime, terminal glyph grid, native text
//! editor, and capability document picker.
//! Because a process drives one window at a time (a transient popup swaps
//! the buffer in place), the frame is module state, not a struct — matching
//! how `guicmds` was written before the split.

const std = @import("std");
const shared = @import("shared");
const ui = @import("mosslib").ui;
const textrun = @import("mosslib").textrun;
const grapheme = @import("mosslib").grapheme;
const usys = @import("usys.zig");
const font = shared.font8x16;

// The channels a window drives. `display` is the compositor (surface
// protocol + input); `chan` is the channel a session actually drives — the
// display, or the badged/trusted channel earned from register/attach.
pub var display: u64 = 0;
pub var chan: u64 = 0;
pub var log_h: u64 = 0;
var trust_token: u64 = 0; // the trusted-path token, if the host was given one

// The system font service, when the host holds one: text is laid out and
// rasterized there (a shared coverage atlas), so text renders in the real
// family at the accessibility scale. Without it the built-in bitmap font
// (drawn 2x crisp) is the fallback — see `strW`/`drawStr`.
var font_chan: u64 = 0;
var font_buf: [*]u8 = undefined; // our request/response buffer (shm)
var font_buf_len: usize = 0;
var atlas: [*]const u8 = undefined; // fontsvc's coverage atlas (mapped ro)
var atlas_w: usize = 0;

/// The atlas mapping, for a window that draws its own text beside the
/// frame's (the terminal grid): one mapping window per process, not one
/// per font client. Null until `fontReady` has mapped it.
pub const AtlasView = struct { px: [*]const u8, w: usize };
pub fn atlasView() ?AtlasView {
    if (atlas_w == 0) return null;
    return .{ .px = atlas, .w = atlas_w };
}
var font_ok = false; // fontsvc is attached and usable
pub const n_roles = 4;
var role_line: [n_roles]usize = @splat(0);
var role_asc: [n_roles]usize = @splat(0);
var role_px: [n_roles]u64 = @splat(0);

/// Wire the frame to its caps once: the compositor, the log, the
/// trusted-path token (from a `secret` give, if any), and the font service.
/// Registers with fontsvc for a badged request buffer so several text
/// clients on one service do not trample a single shared slot.
pub fn setup(display_cap: u64, log: u64, secret: []const u8, font_cap: u64) void {
    title_click = null;
    display = display_cap;
    log_h = log;
    font_chan = font_cap;
    if (secret.len >= 8) trust_token = std.mem.readInt(u64, secret[0..8], .little);
    if (font_chan != 0) {
        // A refused registration must never attach to another client's
        // legacy badge-0 buffer.
        font_chan = registerFont();
    }
}

/// Ask the font service for a channel badged with a unique client id.
fn registerFont() u64 {
    return switch (usys.callTypedCap(shared.FontReq, shared.FontResp, font_chan, .register, 0)) {
        .ok => |ok| switch (ok.rep) {
            .registered => if (ok.cap != 0) ok.cap else 0,
            else => 0,
        },
        .err => 0,
    };
}

// ------------------------------------------------------------ geometry

const fsw = font.width; //  8, source
const fsh = font.height; // 16, source
pub const gw = fsw * 2; // 16, the bitmap cell width
pub const gh = fsh * 2; // 32, the bitmap cell height

pub const win_w_default = 680;
pub var scanout_w: usize = 1280;
pub var scanout_h: usize = 1024;
pub const win_h_min = 220;
pub var win_h_max: usize = 976; // leave a margin top+bottom

pub var win_w: usize = win_w_default;
pub var win_x: usize = (1280 - win_w_default) / 2;
pub var win_h: usize = 460;
pub var win_y: usize = (1024 - 460) / 2;

// A macOS-style titlebar: three traffic-light dots (close / minimize /
// maximize) at the left, the title centred, and the rest a drag handle.
var dot_r: usize = 9; // scales with the UI font snapshot
const tl_close: u32 = 0x00ff_5f57; // red
const tl_min: u32 = 0x00fe_bc2e; // amber
const tl_max: u32 = 0x0028_c840; // green
pub var title_h: usize = 0; // set each render; the drag-handle band height
pub var dots_cx: [3]usize = @splat(0);
pub var dots_cy: usize = 0;
// Whether this window holds focus (the compositor tells us with a `kind` 4
// event). An unfocused window dims its chrome — grey traffic lights, a
// muted title — the desktop's focus cue. A fresh window opens focused.
pub var win_focused = true;

/// Whether a focus event is about the window as it is now. A window
/// that is resized is a new surface made before the old one is let
/// go, and the old one's "you lost the keyboard" can arrive after:
/// taken as the window's, it left the chrome grey for good (seen on
/// the Raspberry Pi 5, maximizing a terminal).
pub fn focusIsOurs(surface: u64) bool {
    return surface == 0 or surf == 0 or surface == surf;
}
// A trusted (login greeter) window: its traffic lights are drawn but
// disabled — a login must not be closed, minimized or maximized, because
// nothing could bring it back (there is no dock or task switcher at the
// login). The dots stay for visual consistency but read as inert (grey).
pub var win_trusted = false;
// Maximize (the green traffic-light) is a toggle: it fills the work area
// (below the top bar, above the dock) and remembers the window's previous
// geometry to restore on a second press. Surfaces are fixed-size, so the
// resize is a destroy + recreate of the surface at the new geometry.
pub var maximized = false;
var saved_x: usize = 0;
var saved_y: usize = 0;
var saved_w: usize = 0;
var saved_h: usize = 0;
// A drag in progress, and where in the window it was grabbed.
pub var dragging = false;
var drag_grab_x: usize = 0;
var drag_grab_y: usize = 0;
var drag_start_x: usize = 0;
var drag_start_y: usize = 0;
var drag_moved = false;
var title_click: ?struct { at: u64, x: usize, y: usize, surface: u64 } = null; // `at` in ms
fn distance(a: usize, b: usize) usize {
    return @max(a, b) - @min(a, b);
}
pub var ptr_down = false; // previous pointer button state (edge detection)
pub var pending_dot: ?usize = null; // a traffic-light pressed, awaiting release

// Measuring pass: lay a client's content out to find its height without
// drawing (the surface is sized from it before it is created). `measuring`
// suppresses the pixel-writing primitives; sizes still compute from the
// font metrics.
pub var measuring = false;

// ----------------------------------------------------------- the palette
//
// A GUI's look is a set of SEMANTIC tokens, not scattered literals, so the
// same widget code renders every theme. The tokens are resolved from three
// composable appearance axes (theme dark/light, contrast normal/high,
// colours default/colourblind-safe) served by fontsvc from the settings
// layer — so a user's choice (and the high-contrast / colourblind-safe
// accessibility switches) reaches every GUI system-wide. Colours are
// 0x00RRGGBB (XRGB, read straight by a screendump).

pub const Palette = ui.Palette;
pub const shade = ui.palette.shade;
/// The wire's appearance enums (fontsvc's flags) to the toolkit's, by value.
/// The wire's appearance enums and the toolkit's are two types that must
/// agree value for value (the toolkit cannot import the wire): this is
/// the sanctioned boundary, and it checks them at compile time.
fn sameEnum(comptime A: type, comptime B: type) void {
    const a = @typeInfo(A).@"enum".fields;
    const b = @typeInfo(B).@"enum".fields;
    if (a.len != b.len) @compileError(@typeName(A) ++ " and " ++ @typeName(B) ++ " differ");
    for (a, b) |fa, fb| {
        if (!std.mem.eql(u8, fa.name, fb.name) or fa.value != fb.value) @compileError(@typeName(A) ++ " and " ++ @typeName(B) ++ " differ at " ++ fa.name);
    }
}
comptime {
    sameEnum(shared.Theme, ui.palette.Theme);
    sameEnum(shared.Contrast, ui.palette.Contrast);
    sameEnum(shared.ColorMode, ui.palette.ColorMode);
    sameEnum(shared.FontRole, ui.typeface.Role);
}
pub fn resolveTheme(theme: shared.Theme, contrast: shared.Contrast, cmode: shared.ColorMode) Palette {
    return ui.palette.resolve(@enumFromInt(@intFromEnum(theme)), @enumFromInt(@intFromEnum(contrast)), @enumFromInt(@intFromEnum(cmode)));
}

// The live palette, refreshed from fontsvc before each render.
pub var pal: Palette = resolveTheme(.dark, .normal, .default);

pub var px: [*]volatile u32 = undefined; // the mapped surface, win_w*win_h
pub var surf: u64 = 0;
var surf_cap: u64 = 0; // the surface buffer's shm cap (freed on close)
var surf_va: u64 = 0; // its mapped address (unmapped on close)

// A clip rectangle the drawing primitives honour, so a scrollable list can
// paint rows into a viewport and have anything past its edges cut rather
// than spilling over the window. Reset to the whole window each render.
// Layout coordinates remain nonnegative; scrolling translates only at the
// raster boundary, before clipping. This handles partially visible glyphs.
pub var draw_offset_y: isize = 0;
pub fn screenY(y: usize) isize {
    return @as(isize, @intCast(y)) + draw_offset_y;
}
pub fn clipY(y: usize) usize {
    return @intCast(@max(0, screenY(y)));
}
pub var clip_x0: usize = 0;
pub var clip_y0: usize = 0;
pub var clip_x1: usize = 1280;
pub var clip_y1: usize = 1024;
pub fn clipReset() void {
    draw_offset_y = 0;
    clip_x0 = 0;
    clip_y0 = 0;
    clip_x1 = win_w;
    clip_y1 = win_h;
}
fn inClip(x: usize, y: usize) bool {
    return x >= clip_x0 and x < clip_x1 and y >= clip_y0 and y < clip_y1;
}

/// The toolkit canvas over the current surface and clip state. The
/// frame's pixel pointer, size, clip and scroll offset stay its own
/// variables (popups retarget them), so the canvas is built per use.
pub fn cv() ui.Canvas {
    if (measuring) return ui.Canvas.empty;
    return .{ .px = @volatileCast(px), .w = win_w, .h = win_h, .offset_y = draw_offset_y, .clip_x0 = clip_x0, .clip_y0 = clip_y0, .clip_x1 = clip_x1, .clip_y1 = clip_y1 };
}
var brush_canvas: ui.Canvas = .{};
/// The icons' masks (152 KB): reserved (`usys.reserved`) and committed
/// the first time a program draws an icon; refused, each icon is drawn
/// from its strokes instead (the same pixels, more slowly).
var icon_cache: ui.icons.Cache align(4096) linksection(usys.reserved) = .{};
var icon_once: usys.Once = .{};
var icon_refused = false;
fn iconCache() ?*ui.icons.Cache {
    if (icon_refused) return null;
    icon_once.ensure(std.mem.asBytes(&icon_cache)) catch {
        icon_refused = true;
        return null;
    };
    return &icon_cache;
}
/// Paint into another surface for a while (a popup, an overlay): the
/// pixel pointer, size AND clip move together, and come back together.
pub const Target = struct { px: [*]volatile u32, w: usize, h: usize, clip: [4]usize, offset_y: isize };
pub fn retarget(new_px: [*]volatile u32, w: usize, h: usize) Target {
    const saved: Target = .{ .px = px, .w = win_w, .h = win_h, .clip = .{ clip_x0, clip_y0, clip_x1, clip_y1 }, .offset_y = draw_offset_y };
    px = new_px;
    win_w = w;
    win_h = h;
    clipReset();
    return saved;
}
pub fn restoreTarget(t: Target) void {
    px = t.px;
    win_w = t.w;
    win_h = t.h;
    clip_x0 = t.clip[0];
    clip_y0 = t.clip[1];
    clip_x1 = t.clip[2];
    clip_y1 = t.clip[3];
    draw_offset_y = t.offset_y;
}
/// Everything a toolkit painter needs from this frame: the canvas, the
/// font service as a typeface, the live palette and the icon cache.
/// Valid until the next `brush()`: the canvas snapshot is one static, so
/// a painter that keeps a brush across a nested `brush()` sees the
/// later clip. Take one per paint, after the clip is set.
pub fn brush() ui.Brush {
    brush_canvas = cv();
    return .{ .canvas = &brush_canvas, .face = face(), .pal = &pal, .icons = iconCache(), .icon_px = iconSize() };
}
/// A brush whose `.ui` role is `role` (the title role for a wrapped
/// heading, the display role for a readout): the toolkit's text helpers
/// measure in `.ui`.
pub fn brushFor(role: u64) ui.Brush {
    var b = brush();
    if (role != R_UI and role < n_roles) b.face = roleFace(role);
    return b;
}

pub fn fillAll(word: u32) void {
    cv().fillAll(word);
}
pub fn putPx(x: usize, logical_y: usize, word: u32) void {
    cv().put(x, logical_y, word);
}
pub fn fillRect(x: usize, y: usize, w: usize, h: usize, word: u32) void {
    cv().fillRect(x, y, w, h, word);
}
/// A `thick`-pixel outline around the rect (x, y, w, h).
/// A filled rectangle with rounded, anti-aliased corners.
pub fn fillRoundRect(x: usize, y: usize, w: usize, h: usize, r_in: usize, word: u32) void {
    cv().fillRoundRect(x, y, w, h, r_in, word);
}
/// A filled, anti-aliased disc — a traffic-light dot.
pub fn fillDot(cx: usize, cy: usize, r: usize, word: u32) void {
    cv().fillDot(cx, cy, r, word);
}
/// A rounded panel with a rounded border of thickness `bw`.
pub fn panel(x: usize, y: usize, w: usize, h: usize, r: usize, fill: u32, border: u32, bw: usize) void {
    cv().panel(x, y, w, h, r, fill, border, bw);
}
/// Blend `fg` over the pixel at (x, y) by coverage `cov` (0..255).
pub fn blendPx(x: usize, logical_y: usize, fg: u32, cov: u32) void {
    cv().blend(x, logical_y, fg, cov);
}

/// Draw one glyph at (cx, cy), scaled 2x crisp: each source pixel becomes
/// a solid 2x2 block — no smoothing, so the letterforms stay sharp. The
/// whole 16x32 cell is painted, `on` pixels `fg` and the rest `bg`.
fn drawGlyph(cx: usize, cy: usize, ch: u8, fg: u32, bg: u32) void {
    if (measuring) return;
    const g: usize = if (ch < font.first or ch > font.last) 0 else ch - font.first;
    const bmp = font.glyphs[g];
    var sy: usize = 0;
    while (sy < fsh) : (sy += 1) {
        const bits = bmp[sy];
        var sx: usize = 0;
        while (sx < fsw) : (sx += 1) {
            const word = if (bits & (@as(u8, 0x80) >> @intCast(sx)) != 0) fg else bg;
            const ox = cx + sx * 2;
            const oy = cy + sy * 2;
            putPx(ox, oy, word);
            putPx(ox + 1, oy, word);
            putPx(ox, oy + 1, word);
            putPx(ox + 1, oy + 1, word);
        }
    }
}

/// Draw a string at (x, y) with a foreground and background colour, one
/// 16x32 glyph cell per character, clipped to the window (bitmap fallback).
/// The bitmap face has ASCII only: a cluster beyond it is a `?` in as
/// many cells as the cluster is wide (lib/grapheme.zig), so a string
/// measures (`strW`) and draws in the same cells, one per character
/// rather than one per byte.
fn drawTextBitmap(x: usize, y: usize, s: []const u8, fg: u32, bg: u32) void {
    var i: usize = 0;
    var col: usize = 0;
    while (i < s.len) {
        const c = grapheme.next(s, i);
        const ascii = c.len == 1 and s[i] < 0x80;
        const cells: usize = if (ascii) 1 else c.width;
        for (0..cells) |k| {
            const cx = x + (col + k) * gw;
            if (cx + gw > win_w or y + gh > win_h) return;
            drawGlyph(cx, y, if (ascii) s[i] else if (k == 0) '?' else ' ', fg, bg);
        }
        col += cells;
        i += c.len;
    }
}

fn bitmapW(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = grapheme.next(s, i);
        n += if (c.len == 1 and s[i] < 0x80) 1 else c.width;
        i += c.len;
    }
    return n * gw;
}

// ------------------------------------------------ system font (fontsvc)

pub const R_UI: u64 = @intFromEnum(shared.FontRole.ui);
pub const R_TITLE: u64 = @intFromEnum(shared.FontRole.title);
pub const R_DISPLAY: u64 = @intFromEnum(shared.FontRole.display);

/// Attach our request/response buffer to fontsvc, once. Both rendering
/// (glyph runs) and the per-user layer push (`applyUserLayer`) stage
/// through it, so either path may bring it up first.
fn ensureFontBuf() bool {
    if (font_chan == 0) return false;
    if (font_buf_len != 0) return true;
    const sh = usys.shmCreate(2); // room for the glyph run of a line
    if (sh.err != .ok) return false;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        return false;
    }
    const attached = switch (usys.callTypedCap(shared.FontReq, shared.FontResp, font_chan, .attach_buf, sh.data[0])) {
        .ok => |ok| ok.rep == .ok,
        .err => false,
    };
    _ = usys.capDrop(sh.data[0]);
    if (!attached) {
        _ = usys.shmUnmap(m.data[0]);
        return false;
    }
    font_buf = @ptrFromInt(m.data[0]);
    font_buf_len = m.data[1] * 4096;
    return true;
}

/// Push the logged-in user's font layer to the shared font service for the
/// life of this session — the per-user accessibility scale, merged over
/// the system layer centrally so every text client follows it. An empty
/// layer reverts to the system default (logout). Metrics are read lazily
/// by `fontReady` (on the first render), so a push before a window opens
/// is reflected.
pub fn applyUserLayer(text: []const u8) void {
    if (!ensureFontBuf()) return;
    const n = @min(text.len, font_buf_len);
    if (n > 0) @memcpy(font_buf[0..n], text[0..n]);
    _ = usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .{ .reconfigure = .{ .len = n } }, 0);
}

pub fn fontReady() void {
    if (font_chan == 0) return;
    if (!ensureFontBuf()) return;
    if (atlas_w == 0) {
        const at = switch (usys.callTypedCap(shared.FontReq, shared.FontResp, font_chan, .atlas, 0)) {
            .ok => |ok| ok,
            .err => return,
        };
        if (at.cap == 0 or at.rep != .atlas) return;
        const am = usys.shmMap(at.cap);
        _ = usys.capDrop(at.cap);
        if (am.err != .ok) return;
        atlas = @ptrFromInt(am.data[0]);
        atlas_w = shared.unpackHi(at.rep.atlas.wh);
    }
    _ = refreshFontMetrics();
}

/// Snapshot metrics together; layout uses these same pixel sizes until
/// the owner has an opportunity to lay out its controls again.
pub fn refreshFontMetrics() bool {
    if (font_chan == 0 or atlas_w == 0) return false;
    var lines = role_line;
    var ascents = role_asc;
    var sizes = role_px;
    for (0..n_roles) |role| {
        switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .{ .metrics = .{ .role = role } }, 0)) {
            .ok => |rep| switch (rep) {
                .metrics => |mm| {
                    lines[role] = @intCast(mm.line);
                    ascents[role] = @intCast(mm.ascent);
                    sizes[role] = mm.px;
                },
                else => return false,
            },
            .err => return false,
        }
    }
    const changed = !font_ok or !std.mem.eql(usize, &lines, &role_line) or !std.mem.eql(usize, &ascents, &role_asc) or !std.mem.eql(u64, &sizes, &role_px);
    role_line = lines;
    role_asc = ascents;
    role_px = sizes;
    font_ok = true;
    return changed;
}

pub fn fontOk() bool {
    return font_ok;
}

/// Refresh the palette from fontsvc's effective appearance (theme +
/// accessibility), so a window follows the system/user settings and a live
/// change is picked up when it next opens. A no-op without a font service —
/// the compiled-in dark default stands.
/// True when the palette changed, so a resident loop can repaint (and
/// the bar re-declare the desktop ground) on the appearance tick.
pub fn refreshAppearance() bool {
    if (font_chan == 0) return false;
    switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .appearance, 0)) {
        .ok => |rep| switch (rep) {
            .appearance => |ap| {
                const next = resolveTheme(shared.apTheme(ap.flags), shared.apContrast(ap.flags), shared.apColors(ap.flags));
                const changed = !std.meta.eql(next, pal);
                pal = next;
                return changed;
            },
            else => {},
        },
        .err => {},
    }
    return false;
}

/// Report the effective appearance flags fontsvc is applying (theme,
/// contrast, colours, and which axes the system layer locks), for a
/// settings app to display. 0 without a font service.
pub fn appearanceFlags() u64 {
    if (font_chan == 0) return 0;
    return switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .appearance, 0)) {
        .ok => |rep| switch (rep) {
            .appearance => |ap| ap.flags,
            else => 0,
        },
        .err => 0,
    };
}

/// Lay out `s` in `role` through fontsvc: the glyph run lands in `font_buf`
/// and the pen width is returned (0 on failure). Leaves the run in the
/// buffer for a following `blitRun` — no `layout` may intervene.
fn fontLayout(role: u64, s: []const u8) struct { w: usize, count: usize } {
    const len = @min(s.len, font_buf_len);
    @memcpy(font_buf[0..len], s[0..len]);
    return switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .{ .layout = .{ .role = role, .px = role_px[role], .len = len } }, 0)) {
        .ok => |rep| switch (rep) {
            .laid => |l| .{ .w = shared.unpackHi(l.pen), .count = @intCast(l.count) },
            else => .{ .w = 0, .count = 0 },
        },
        .err => .{ .w = 0, .count = 0 },
    };
}

/// Blit the glyph run currently in `font_buf` (from `fontLayout`) at pen
/// origin `x0` and baseline `by`, blending each glyph's coverage as `fg`.
fn blitRun(x0: usize, by: usize, count: usize, fg: u32) void {
    if (measuring) return;
    const run: [*]const shared.FontGlyph = @ptrCast(@alignCast(font_buf));
    for (0..count) |i| {
        const g = run[i];
        var r: usize = 0;
        while (r < g.h) : (r += 1) {
            const arow = (@as(usize, g.atlas_y) + r) * atlas_w + g.atlas_x;
            var c: usize = 0;
            while (c < g.w) : (c += 1) {
                const cov = atlas[arow + c];
                if (cov == 0) continue;
                const dx = @as(i64, @intCast(x0)) + g.pen_x + g.left + @as(i64, @intCast(c));
                const dy = @as(i64, @intCast(by)) + g.top + @as(i64, @intCast(r));
                if (dx < 0 or dy < 0) continue;
                blendPx(@intCast(dx), @intCast(dy), fg, cov);
            }
        }
    }
}

/// The pixel width of `s` in `role`.
pub fn strW(role: u64, s: []const u8) usize {
    if (font_ok) return fontLayout(role, s).w;
    return bitmapW(s);
}

/// The line height of `role` (row-to-row advance).
pub fn lineOf(role: u64) usize {
    return if (font_ok) role_line[role] else gh;
}

/// Draw `s` at content position (x, y_top) in `role`. Over the font path
/// text blends over the already-painted background (`bg` ignored); the
/// bitmap fallback paints `bg` behind each cell.
pub fn drawStr(x: usize, y_top: usize, role: u64, s: []const u8, fg: u32, bg: u32) void {
    if (font_ok) {
        const l = fontLayout(role, s);
        blitRun(x, y_top + role_asc[role], l.count, fg);
    } else {
        drawTextBitmap(x, y_top, s, fg, bg);
    }
}

/// Draw one cluster (or a short run) of `s` in `role` fitted to a box `w`
/// pixels wide at (x, y_top): a grid's cell or cells. Laid out at the
/// role's size, centred when it is narrower; laid out again smaller (in
/// proportion, never under half size) when it is wider, so a glyph from
/// a fallback face (a Korean syllable in two mono cells, a Devanagari
/// conjunct in one) never spills into the next cell. Left to right: a
/// grid keeps its text in logical order.
pub fn drawStrFit(x: usize, y_top: usize, w: usize, role: u64, s: []const u8, fg: u32, bg: u32) void {
    if (!font_ok) return drawTextBitmap(x, y_top, s, fg, bg);
    const lrole = shared.layoutRole(role, .ltr);
    const size = role_px[role];
    var l = fontLayoutPx(lrole, size, s);
    if (l.w > w and w > 0 and size > 0) l = fontLayoutPx(lrole, @max(size / 2, size * w / l.w), s);
    blitRun(x + (w -| l.w) / 2, y_top + role_asc[role], l.count, fg);
}

fn fontLayoutPx(role: u64, size: u64, s: []const u8) struct { w: usize, count: usize } {
    const len = @min(s.len, font_buf_len);
    @memcpy(font_buf[0..len], s[0..len]);
    return switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .{ .layout = .{ .role = role, .px = size, .len = len } }, 0)) {
        .ok => |rep| switch (rep) {
            .laid => |l| .{ .w = shared.unpackHi(l.pen), .count = @intCast(l.count) },
            else => .{ .w = 0, .count = 0 },
        },
        .err => .{ .w = 0, .count = 0 },
    };
}

/// Draw `s` in `role`, truncated with an ellipsis to fit `maxw` pixels.
pub fn drawStrTrunc(x: usize, y: usize, role: u64, s: []const u8, maxw: usize, fg: u32, bg: u32) void {
    const c = cv();
    face().drawTrunc(&c, x, y, roleOf(role), s, maxw, fg, bg);
}

// The frame as a toolkit typeface: measurement and glyph runs from
// fontsvc (or the bitmap fallback), painted into whatever canvas the
// painter holds — for widgets, the one `brush()` built over the surface.
fn roleOf(role: u64) ui.typeface.Role {
    return @enumFromInt(@as(u8, @intCast(role)));
}
/// A face's context says which frame role its `.ui` is: the ordinary
/// face maps roles one to one; the title face (`brushFor(R_TITLE)`)
/// measures and draws `.ui` in the title role, so a toolkit text helper
/// that works in `.ui` serves a heading too (and so on for each role).
fn frameRole(ctx: *anyopaque, role: ui.typeface.Role) u64 {
    const base: *const u8 = @ptrCast(ctx);
    return if (role == .ui) base.* else @intFromEnum(role);
}
fn faceMeasure(ctx: *anyopaque, role: ui.typeface.Role, s: []const u8) usize {
    return strW(frameRole(ctx, role), s);
}
fn faceMetrics(ctx: *anyopaque, role: ui.typeface.Role) ui.typeface.Metrics {
    const r: u64 = frameRole(ctx, role);
    return .{ .line = lineOf(r), .ascent = if (font_ok) role_asc[r] else gh * 3 / 4 };
}
fn faceDraw(ctx: *anyopaque, canvas: *const ui.Canvas, x: usize, y_top: usize, role: ui.typeface.Role, s: []const u8, fg: u32, bg: u32) void {
    // Paint into the painter's canvas: swap it in as the frame's target
    // state for the duration, since glyph blits go through blendPx.
    const saved = .{ px, win_w, win_h, draw_offset_y, clip_x0, clip_y0, clip_x1, clip_y1, measuring };
    px = @ptrCast(canvas.px);
    win_w = canvas.w;
    win_h = canvas.h;
    draw_offset_y = canvas.offset_y;
    clip_x0 = canvas.clip_x0;
    clip_y0 = canvas.clip_y0;
    clip_x1 = canvas.clip_x1;
    clip_y1 = canvas.clip_y1;
    measuring = canvas.w == 0;
    defer {
        px = saved[0];
        win_w = saved[1];
        win_h = saved[2];
        draw_offset_y = saved[3];
        clip_x0 = saved[4];
        clip_y0 = saved[5];
        clip_x1 = saved[6];
        clip_y1 = saved[7];
        measuring = saved[8];
    }
    drawStr(x, y_top, frameRole(ctx, role), s, fg, bg);
}
/// The cluster stops of `s` from fontsvc's run: a stop where each
/// cluster's first glyph sits (`pen_x` is the pen there; a glyph's own
/// offset is in its bitmap's edge), and the end at the run's width.
/// Without fontsvc, the bitmap font's cells (one per byte).
fn faceStops(ctx: *anyopaque, role: ui.typeface.Role, s: []const u8, out: []textrun.Stop) []textrun.Stop {
    if (out.len == 0) return out;
    const r = frameRole(ctx, role);
    var n: usize = 0;
    if (!font_ok) {
        var i: usize = 0;
        while (i <= s.len and n < out.len) : (i += 1) {
            out[n] = .{ .at = @intCast(i), .x = @floatFromInt(i * gw) };
            n += 1;
        }
        return out[0..n];
    }
    const l = fontLayout(r, s);
    const run: [*]const shared.FontGlyph = @ptrCast(@alignCast(font_buf));
    // A line of both directions: the stops of its logical prefixes, each
    // the width of the clusters before it wherever they are drawn.
    if (runIsBidi(run[0..l.count])) {
        var cells: [512]textrun.Cell = undefined;
        const v = runVisual(run[0..l.count], s.len, l.w, &cells);
        return v.logicalStops(out);
    }
    out[0] = .{ .at = 0, .x = 0 };
    n = 1;
    for (run[0..l.count]) |g| {
        if (n + 1 >= out.len) break;
        if (g.cluster > out[n - 1].at and g.cluster < s.len) {
            out[n] = .{ .at = g.cluster, .x = @floatFromInt(g.pen_x) };
            n += 1;
        }
    }
    out[n] = .{ .at = @intCast(s.len), .x = @floatFromInt(l.w) };
    return out[0 .. n + @intFromBool(s.len > 0)];
}
fn runIsBidi(run: []const shared.FontGlyph) bool {
    for (run) |g| if (g.level & 1 == 1 or g.flags & shared.glyph_flag_rtl != 0) return true;
    return false;
}

/// A glyph run as cells in display order (`textrun.Visual.fromRun`).
fn runVisual(run: []const shared.FontGlyph, len: usize, w: usize, out: []textrun.Cell) textrun.Visual {
    const R = struct {
        fn at(r: []const shared.FontGlyph, i: usize) textrun.Visual.RunGlyph {
            return .{ .x = @floatFromInt(r[i].pen_x), .cluster = r[i].cluster, .rtl = r[i].level & 1 == 1 };
        }
    };
    const rtl = run.len > 0 and run[0].flags & shared.glyph_flag_rtl != 0;
    return textrun.Visual.fromRun(len, @floatFromInt(w), rtl, run.len, run, R.at, out);
}

/// `s` as displayed: fontsvc's run (one bidi paragraph, in display
/// order) as cells. Without fontsvc, the bitmap font's cells, left to
/// right.
fn faceVisual(ctx: *anyopaque, role: ui.typeface.Role, s: []const u8, out: []textrun.Cell) textrun.Visual {
    if (!font_ok) {
        var n: usize = 0;
        while (n < s.len and n < out.len) : (n += 1) out[n] = .{ .start = @intCast(n), .end = @intCast(n + 1), .x0 = @floatFromInt(n * gw), .x1 = @floatFromInt((n + 1) * gw) };
        return .{ .cells = out[0..n], .len = s.len, .width = @floatFromInt(s.len * gw) };
    }
    const l = fontLayout(frameRole(ctx, role), s);
    const run: [*]const shared.FontGlyph = @ptrCast(@alignCast(font_buf));
    return runVisual(run[0..l.count], s.len, l.w, out);
}
const face_vtable: ui.Typeface.VTable = .{ .measure = faceMeasure, .metrics = faceMetrics, .draw = faceDraw, .stops = faceStops, .visual = faceVisual };
var face_ctx: u8 = R_UI;
var role_face_ctx: [n_roles]u8 = .{ 0, 1, 2, 3 };
pub fn face() ui.Typeface {
    return .{ .ctx = @ptrCast(&face_ctx), .vtable = &face_vtable };
}
fn roleFace(role: u64) ui.Typeface {
    return .{ .ctx = @ptrCast(&role_face_ctx[role]), .vtable = &face_vtable };
}

// ------------------------------------------------------------ the chrome

/// The content area below the titlebar: what a client may draw into.
pub const Rect = ui.Rect;
pub fn contentRect() Rect {
    return .{ .x = 0, .y = title_h, .w = win_w, .h = if (win_h > title_h) win_h - title_h else 0 };
}

var chrome_surface: u64 = 0;

/// Draw the titlebar: a raised bar, three traffic-light dots at the left,
/// the title centred, a bottom rule. The bar (minus the dots) is a drag
/// handle; the dots are close / minimize / maximize. Sets `title_h`,
/// `dots_cx`/`dots_cy` for the input router and the geometry log.
pub fn drawChrome(title: []const u8) void {
    drawChromeAs(title, false);
}

// ------------------------------------------------------------ the header
//
// An application may fill the title row itself: tabs, a path, a search
// field, beside the window dots (ROADMAP queued item 7). The row is still
// the frame's: it draws the bar, the rule and the dots, sets `title_h`,
// and keeps every pixel of the row that no widget claimed a drag handle
// (a double click there maximizes). The application paints into the
// rect `drawChromeHeader` answers and says, each render, which parts of
// it are widgets (`holdHeader`): a press there comes back as `.content`,
// like a press below the row. The window's name is not drawn (the
// header says what the window shows) but it is still the surface's
// title, set by `setSurfaceTitle`: the top bar and the dock name the
// window by it, never by anything painted.
//
// A trusted window (the sign-in greeter, the passphrase form) has no
// header: `drawChromeHeader` draws the plain frame and answers null, and
// `holdHeader` is ignored, so nothing but the frame ever draws in that
// row and every press there is the frame's.
//
// A header full of controls still leaves the window something to grab:
// `headerGrab()` of the row is never a widget's (the program lays out in
// `headerRoom() - headerGrab()`, and goes under the title row when that
// is too little).

/// The room a header has: right of the dots, inset from the window's
/// right edge, the title row's full height. Zero-wide when this render
/// drew no header.
var header_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
/// The parts of the header that are widgets, surface-local, this render.
const max_holds = 16;
var holds: [max_holds]Rect = undefined;
var nholds: usize = 0;
var header_refusal_said = false;

/// The plain frame's bar with the title left out, and the header's rect
/// for the application to fill; null (and the plain frame, title and
/// all) for a trusted window, which has no header.
pub fn drawChromeHeader(title: []const u8) ?Rect {
    if (win_trusted) {
        drawChrome(title);
        if (!header_refusal_said and !measuring) {
            header_refusal_said = true;
            _ = usys.warn(log_h, "wf: a trusted window has no header; the plain frame is drawn");
        }
        return null;
    }
    drawChromeAs(title, true);
    return header_rect;
}

/// The header's content takes the unfocused look the title had: while
/// the window is not in front, everything painted between
/// `beginHeaderLook` and `endHeaderLook` (the application's tabs, path,
/// fields) wears `ui.palette.unfocused` — muted ink, a neutral underline
/// on the selected tab. The palette is swapped, not the painters: every
/// widget a header can hold reads its ink from `pal`, so none is missed.
pub fn beginHeaderLook() ?ui.Palette {
    if (win_focused) return null;
    const saved = pal;
    pal = ui.palette.unfocused(pal);
    return saved;
}
pub fn endHeaderLook(saved: ?ui.Palette) void {
    if (saved) |p| pal = p;
}

/// Claim part of the header for a widget: a press there is the
/// application's (`.content`), not a drag. Clipped to the header, so a
/// claim never reaches the dots; ignored without a header (and so on a
/// trusted window). Claims last until the next `drawChrome*`.
pub fn holdHeader(r: Rect) void {
    if (header_rect.w == 0 or measuring) return;
    const x0 = @max(r.x, header_rect.x);
    const x1 = @min(r.x + r.w, header_rect.x + header_rect.w);
    const y1 = @min(r.y + r.h, header_rect.y + header_rect.h);
    if (x1 <= x0 or y1 <= r.y) return;
    if (nholds == max_holds) return;
    holds[nholds] = .{ .x = x0, .y = r.y, .w = x1 - x0, .h = y1 - r.y };
    nholds += 1;
}

fn held(x: usize, y: usize) bool {
    for (holds[0..nholds]) |r| if (ui.geometry.contains(r, x, y)) return true;
    return false;
}

/// A point in the title row (surface-local) that is a drag handle: the
/// middle of the widest stretch of the header no widget claimed, or of
/// the row right of the dots when there is no header. What a host that
/// drives the pointer grabs to move the window or double-clicks to
/// maximize it, rather than guessing a spot that may be a tab.
pub fn grabPoint() [2]usize {
    const left = dots_cx[2] + dot_r + 12;
    const right = win_w -| 12;
    var best_x0 = left;
    var best_x1 = @max(left, right);
    if (header_rect.w > 0) {
        best_x1 = best_x0;
        var x = left;
        while (x < right) {
            var next = right;
            var blocked_until: ?usize = null;
            for (holds[0..nholds]) |r| {
                if (r.x <= x and x < r.x + r.w) blocked_until = @max(blocked_until orelse 0, r.x + r.w);
                if (r.x > x) next = @min(next, r.x);
            }
            if (blocked_until) |b| {
                x = b;
                continue;
            }
            if (next - x > best_x1 - best_x0) {
                best_x0 = x;
                best_x1 = next;
            }
            x = next;
        }
    }
    return .{ (best_x0 + best_x1) / 2, title_h / 2 };
}

/// The dots' size and centres, from the UI font snapshot.
fn placeDots() void {
    dot_r = std.math.clamp(lineOf(R_UI), 20, 28) / 2 - 1;
    const dot_gap = 2 * (dot_r + 5) + 2;
    const first_cx = 16 + dot_r;
    for (0..3) |i| dots_cx[i] = first_cx + i * dot_gap;
}
fn headerLeft() usize {
    return dots_cx[2] + dot_r + ui.space.large;
}
/// How wide a header would be at the window's present width and text
/// scale: what an application that decides between a header and a row
/// of its own measures against before it draws.
pub fn headerRoom() usize {
    placeDots();
    return win_w -| (headerLeft() + ui.space.medium);
}

/// The least of the header a program leaves to the frame: however full
/// a title row is of controls, this much of it stays a drag handle (and
/// a double click there maximizes), three control heights at the text
/// scale in force. A program that fills its header measures against
/// `headerRoom() - headerGrab()`, and puts what does not fit in a row of
/// its own under the title row instead (the runtime does: `gui: header
/// … under the title row`).
pub fn headerGrab() usize {
    return 3 * ui.paint.controlHeight(brush());
}

fn drawChromeAs(title: []const u8, header: bool) void {
    if (!measuring) chrome_surface = surf;
    nholds = 0;
    header_rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    title_h = lineOf(R_TITLE) + 2 * 14;
    // A header holds controls: the row is tall enough for one with room
    // above and below (at every text scale the title line is the taller,
    // but the rule is the control's, not the coincidence).
    if (header) title_h = @max(title_h, ui.paint.controlHeight(brush()) + 2 * ui.space.small);
    fillRect(0, 0, win_w, title_h, pal.surface);
    fillRect(0, title_h, win_w, pal.border_w, pal.border);
    dots_cy = title_h / 2;
    placeDots();
    // Focused: the macOS red/amber/green. Unfocused: all three a uniform
    // grey, and the title muted — the window visibly does not hold the
    // keyboard, without a loud border. A trusted login window's controls
    // are disabled (it cannot be closed/minimized/maximized), so its dots
    // are always grey — visibly inert, like macOS's dimmed controls.
    const lit = win_focused and !win_trusted;
    const c_close = if (lit) tl_close else pal.border;
    const c_min = if (lit) tl_min else pal.border;
    const c_max = if (lit) tl_max else pal.border;
    fillDot(dots_cx[0], dots_cy, dot_r, c_close);
    fillDot(dots_cx[1], dots_cy, dot_r, c_min);
    fillDot(dots_cx[2], dots_cy, dot_r, c_max);
    if (header) {
        header_rect = .{ .x = headerLeft(), .y = 0, .w = headerRoom(), .h = title_h };
        return;
    }
    if (title.len > 0) {
        const tw = strW(R_TITLE, title);
        const after_dots = dots_cx[2] + dot_r + 12;
        const centered = if (win_w > tw) (win_w - tw) / 2 else 0;
        const tx = @max(centered, after_dots);
        const t_ink = if (win_focused) pal.title else pal.text_muted;
        drawStr(tx, (title_h - lineOf(R_TITLE)) / 2, R_TITLE, title, t_ink, pal.surface);
    }
}

/// Which traffic-light dot (0 close, 1 min, 2 max) surface-local (lx, ly)
/// lands on, or null. A little slop makes the small targets forgiving.
fn hitDot(lx: usize, ly: usize) ?usize {
    for (dots_cx, 0..) |cx, i| {
        const dx = @abs(@as(i64, @intCast(lx)) - @as(i64, @intCast(cx)));
        const dy = @abs(@as(i64, @intCast(ly)) - @as(i64, @intCast(dots_cy)));
        if (dx <= dot_r + 5 and dy <= dot_r + 5) return i;
    }
    return null;
}

// ---------------------------------------------------- surface + input

// The badged channel earned from `register`, cached for the process's life.
var client_chan: u64 = 0;

/// Register with the compositor for a uniquely-badged channel; 0 if it does
/// not support it (then we stay badge 0, fine for a single window).
fn registerClient() u64 {
    return switch (usys.callTypedCap(shared.GpuReq, shared.GpuResp, display, .register, 0)) {
        .ok => |ok| switch (ok.rep) {
            .registered => if (ok.cap != 0) ok.cap else 0,
            else => 0,
        },
        .err => 0,
    };
}

/// Register for a badged channel and drive it — an ordinary window, so the
/// compositor tells this process's surfaces and input apart from other
/// windows'. Cached across opens. Falls back to badge 0 if unsupported.
pub fn useOrdinaryChannel() void {
    _ = refreshOutput();
    chan = display;
    const fresh = client_chan == 0;
    if (client_chan == 0) client_chan = registerClient();
    if (client_chan != 0) chan = client_chan;
    if (fresh and client_chan != 0) askRichKeys();
}

/// Claim the trusted path: present the token and switch `chan` to the badged
/// channel the compositor mints, so surfaces made over it are the login
/// surface. False if there is no token or the compositor refuses.
pub fn attachTrusted() bool {
    _ = refreshOutput();
    chan = display;
    if (trust_token == 0) return false;
    switch (usys.callTypedCap(shared.GpuReq, shared.GpuResp, display, .{ .attach_trusted = .{ .token = trust_token } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .trusted => {
                if (ok.cap == 0) return false;
                chan = ok.cap;
                askRichKeys();
                return true;
            },
            else => return false,
        },
        .err => return false,
    }
}

/// Open the window's surface at (win_x, win_y, win_w, win_h). `cascade` asks
/// the compositor to nudge the window off any it would land on — for the
/// FIRST open of a fresh window only; a resize re-open (snap, maximize)
/// wants exact placement, or the compositor could shift a snapped window
/// off its edge.
pub var pointer_tracking = false;
/// Desktop bars opt out; maximized/snapped windows meet their work-area edges.
pub var rounded = true;
/// A dialog window: created with gpu_dialog, so the compositor keeps it
/// above ordinary windows (the chooser sets this).
pub var dialog = false;
pub fn openSurface(cascade: bool) bool {
    return openSurfaceFocused(cascade, true);
}

pub fn openSurfaceFocused(cascade: bool, activate: bool) bool {
    menu_surface = 0;
    menu_items_surface = 0; // the new surface may reuse the old id: publish again
    // And its id, buffer address and size may all be the old one's: what
    // was committed to that one says nothing about this one.
    damage.forget();
    surface_visible = true;
    const flags: u64 = (if (rounded and !maximized) shared.gpu_rounded else @as(u64, 0)) | (if (cascade) shared.gpu_place_cascade else @as(u64, 0)) | (if (pointer_tracking) shared.gpu_pointer_tracking else @as(u64, 0)) | (if (activate) @as(u64, 0) else shared.gpu_no_activate) | (if (dialog) shared.gpu_dialog else @as(u64, 0));
    const cs = switch (usys.callTypedCap(shared.GpuReq, shared.GpuResp, chan, .{ .create_surface = .{ .xy = shared.packPair(@intCast(win_x), @intCast(win_y)), .wh = shared.packPair(@intCast(win_w), @intCast(win_h)), .flags = flags } }, 0)) {
        .ok => |ok| ok,
        .err => return false,
    };
    surf = switch (cs.rep) {
        .created => |c| blk: {
            // The compositor may have nudged the window off another it would
            // have covered (cascade); adopt where it actually landed so
            // hit-testing, the logged dot/widget coordinates and later drags
            // all speak the same position.
            win_x = shared.unpackHi(c.xy);
            win_y = shared.unpackLo(c.xy);
            break :blk c.surface;
        },
        else => return false,
    };
    // Where it landed, against the work area it was placed in: a window
    // made (opened, resized, re-made for a new output) past the bars or
    // the screen's edge is one a person must move before they can read
    // it. Said in the log, which the drills fail on, at both text scales
    // (the `+1x` rows: the Pi's 1.0x at 1920x1080 is where windows were
    // wrong). The bars sit outside the work area by design: not windows.
    if (rounded) sayPlacement();
    if (cs.cap == 0) return false;
    const m = usys.shmMap(cs.cap);
    if (m.err != .ok) {
        _ = usys.capDrop(cs.cap);
        return false;
    }
    surf_cap = cs.cap;
    surf_va = m.data[0];
    px = @ptrFromInt(m.data[0]);
    surf_geom = .{ .x = win_x, .y = win_y, .w = win_w, .h = win_h };
    // A new surface is a whole-window clip. Clients that never call
    // clipReset (the terminal blits its grid straight into px) painted
    // their chrome through the boot-time 1280x1024 clip after a resize:
    // a maximized terminal at 1920x1200 had a title bar 1280 wide.
    clipReset();
    return true;
}

/// `wf: window outside the work area` when the window just made is not
/// wholly inside it.
fn sayPlacement() void {
    const wa = workArea();
    if (win_x >= wa.x and win_y >= wa.y and win_x + win_w <= wa.x + wa.w and win_y + win_h <= wa.y + wa.h) return;
    var l: [128]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "wf: window outside the work area: {d},{d} {d}x{d} in {d},{d} {d}x{d}", .{ win_x, win_y, win_w, win_h, wa.x, wa.y, wa.w, wa.h }) catch "wf: window outside the work area");
}

/// Draw after content so edge-aligned tabs, scrolling and partial terminal
/// paints cannot erase the outline. Surface identity excludes resident bars
/// and temporary titleless overlays that share this renderer.
fn drawWindowBorder() void {
    if (measuring or surf == 0 or chrome_surface != surf) return;
    const bw = @min(pal.border_w, @min(win_w / 2, win_h / 2));
    const ink = if (win_focused) pal.window_border else pal.border;
    // Surface-local coordinates deliberately bypass content clip/scroll state.
    const shape = ui.shape;
    const radius = if (rounded and !maximized) shape.radius(win_w, win_h) else 0;
    for (0..bw) |i| {
        @memset(px[i * win_w + radius .. (i + 1) * win_w - radius], ink);
        @memset(px[(win_h - 1 - i) * win_w + radius .. (win_h - i) * win_w - radius], ink);
    }
    for (radius..win_h - radius) |y| {
        @memset(px[y * win_w .. y * win_w + bw], ink);
        @memset(px[(y + 1) * win_w - bw .. (y + 1) * win_w], ink);
    }
    // The compositor anti-aliases the outer silhouette against the actual
    // windows behind us. Paint a matching inner arc, never fake a desktop
    // color into corner pixels. Repeated partial commits are idempotent.
    for (0..radius) |y| {
        for (0..radius) |x| {
            const inner = if (x >= bw and y >= bw)
                shape.coverage(x - bw, y - bw, win_w - 2 * bw, win_h - 2 * bw, radius -| bw)
            else
                0;
            if (inner >= 128) continue;
            px[y * win_w + x] = ink;
            px[y * win_w + win_w - 1 - x] = ink;
            px[(win_h - 1 - y) * win_w + x] = ink;
            px[(win_h - 1 - y) * win_w + win_w - 1 - x] = ink;
        }
    }
}

/// Commit what this frame changed. The program has painted its whole
/// window (the widget runtime, the bar and the dock draw everything
/// every time); the compositor is told only about the parts that came
/// out different from the last commit, found by comparing a hash of each
/// tile with the one it had then (`ui.damage`). A frame that changed
/// nothing commits nothing; a new surface, a new size or a swapped
/// buffer commits the whole window.
pub fn commitSurface() bool {
    drawWindowBorder();
    const t0 = usys.cycles();
    const key: ui.damage.Key = .{ .surface = surf, .buffer = @intFromPtr(px), .w = win_w, .h = win_h };
    var rects: [ui.damage.max_rects]ui.damage.Rect = undefined;
    const pxs: [*]const u32 = @ptrCast(@volatileCast(px));
    const n = damage.diff(key, pxs, &rects);
    const diff_cycles = usys.cycles() - t0;
    var changed: usize = 0;
    var ok = true;
    var shown = true;
    for (rects[0..n]) |r| {
        changed += r.w * r.h;
        switch (usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .commit = .{ .surface = surf, .xy = shared.packPair(@intCast(r.x), @intCast(r.y)), .wh = shared.packPair(@intCast(r.w), @intCast(r.h)) } }, 0)) {
            .ok => |rep| if (rep != .ok) {
                shown = false;
            },
            .err => ok = false,
        }
    }
    // A refused commit leaves the compositor showing something else:
    // the next frame commits the whole window again.
    if (!ok or !shown) damage.forget();
    if (usys.debugOn()) {
        const hz = @max(usys.cycleHz() / 1_000_000, 1);
        const render_us = if (frame_began != 0) (t0 -| frame_began) / hz else 0;
        frame_began = 0;
        var l: [160]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "wf: frame surface={d} {d}x{d} render_us={d} diff_us={d} changed={d} rects={d}", .{ surf, win_w, win_h, render_us, diff_cycles / hz, changed, n }) catch "wf: frame");
    }
    return ok;
}

/// The tile hashes of the last commit (see commitSurface).
var damage: ui.damage.Tracker = .{};
comptime {
    std.debug.assert(ui.damage.max_w >= shared.display.max_w and ui.damage.max_h >= shared.display.max_h);
}
/// When the frame now being committed began to be drawn (the cycle
/// counter), set by a program that wants its render time in the
/// `wf: frame` line (`debug=gfx`); 0 = not said.
pub var frame_began: u64 = 0;

/// Ship only part of the surface (surface-local pixels) — what a client
/// changed inside its content area. The border is drawn again first: a
/// client's content area runs under it (the terminal's rows do).
pub fn commitRect(x: usize, y: usize, w: usize, h: usize) bool {
    drawWindowBorder();
    // The tile hashes no longer say what the compositor shows: a row
    // committed here and later put back as it was would hash as the old
    // commit did and never be committed again.
    damage.forget();
    return switch (usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .commit = .{ .surface = surf, .xy = shared.packPair(@intCast(x), @intCast(y)), .wh = shared.packPair(@intCast(w), @intCast(h)) } }, 0)) {
        .ok => true,
        .err => false,
    };
}

pub fn closeSurface() void {
    menu_surface = 0;
    menu_items_surface = 0; // the next surface may reuse this id; publish again
    releaseSurface(surf, surf_va, surf_cap);
    surf_va = 0;
    surf_cap = 0;
}

fn releaseSurface(id: u64, va: u64, handle: u64) void {
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .destroy_surface = .{ .surface = id } }, 0);
    // Free the surface buffer's mapping and cap — a window that reopens (the
    // settings panel recurses on each apply, a resize destroys + recreates)
    // would otherwise leak a ~win_w*win_h*4 mapping per open.
    if (va != 0) _ = usys.shmUnmap(va);
    if (handle != 0) _ = usys.capDrop(handle);
}

/// Replace resident chrome without exposing an absent strut to windows
/// opening concurrently. The compositor transfers the edge to the new
/// surface before the old surface (and its buffer) is released.
pub fn replaceStrutSurface(control: u64, edge: u64) bool {
    const old_id = surf;
    const old_va = surf_va;
    const old_cap = surf_cap;
    const old_px = px;
    const old_geom = surf_geom;
    surf = 0;
    surf_va = 0;
    surf_cap = 0;
    if (openSurfaceFocused(false, false)) {
        const installed = switch (usys.callTyped(shared.GpuReq, shared.GpuResp, control, .{ .set_strut = .{ .surface = surf, .edge = edge, .size = win_h } }, 0)) {
            .ok => |rep| rep == .ok,
            .err => false,
        };
        if (installed) {
            releaseSurface(old_id, old_va, old_cap);
            return true;
        }
    }
    closeSurface();
    surf = old_id;
    surf_va = old_va;
    surf_cap = old_cap;
    px = old_px;
    surf_geom = old_geom;
    return false;
}

/// Ask the compositor to move this window's surface to (nx, ny).
pub fn moveSurface(nx: usize, ny: usize) void {
    if (surf == 0) return;
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .move_surface = .{ .surface = surf, .xy = shared.packPair(@intCast(nx), @intCast(ny)) } }, 0);
}

/// Name this window's surface so the dock can restore it by title.
pub fn setSurfaceTitle(title: []const u8) void {
    if (surf == 0) return;
    const w = shared.strToWords(title);
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .set_title = .{ .surface = surf, .a = w[0], .b = w[1] } }, 0);
}

var menu_surface: u64 = 0;
var menu_profile: shared.menus.Profile = .generic;
var menu_enabled: u64 = 0;
/// Publish current action availability. Re-created surfaces are republished.
/// (The chrome's side of the protocol — reading the active menu, invoking
/// an item, restoring focus — is `menuctl.zig`; no ordinary window needs it.)
fn menuCall(channel: u64, req: shared.GpuReq) ?shared.GpuResp {
    return switch (usys.callTyped(shared.GpuReq, shared.GpuResp, channel, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}
pub fn setMenuProfile(profile: shared.menus.Profile, enabled: u64) void {
    if (surf == 0) return;
    const mask = enabled & shared.menus.offered(profile);
    if (menu_surface == surf and menu_profile == profile and menu_enabled == mask) return;
    const rep = menuCall(chan, .{ .set_menu = .{ .surface = surf, .profile = @intFromEnum(profile), .enabled = mask } }) orelse return;
    if (rep == .ok) {
        menu_surface = surf;
        menu_profile = profile;
        menu_enabled = mask;
    }
}
/// An application's own menus (the `custom` profile): the slot titles and
/// the items, published to the compositor for this surface once per
/// surface (a re-created surface is published again), before
/// `setMenuProfile(.custom, mask)`. Labels longer than 16 bytes go in two
/// parts, titles are 16 bytes.
pub const MenuItemSpec = struct { menu: u8, key: u8, sub: u8, label: []const u8, shortcut: []const u8 = "" };
var menu_items_surface: u64 = 0;
/// The menus changed while the window is open: publish again at the
/// next `publishMenu`.
pub fn republishMenu() void {
    menu_items_surface = 0;
}
/// Set when the compositor refused part of the last publication (a
/// caller past the schema's bounds); the runtime names it in the log.
pub var menu_publish_refused = false;
pub fn publishMenu(titles: []const []const u8, items: []const MenuItemSpec) bool {
    if (surf == 0 or menu_items_surface == surf) return false;
    const half = shared.menus.label_bytes / 2;
    menu_publish_refused = false;
    // Every slot, so a republished schema with fewer menus clears the rest.
    for (0..shared.menus.max_menus) |slot| {
        const t: []const u8 = if (slot < titles.len) titles[slot] else "";
        const w = shared.strToWords(t[0..@min(t.len, shared.menus.title_bytes)]);
        note(menuCall(chan, .{ .set_menu_title = .{ .meta = shared.menus.packSlot(surf, @intCast(slot)), .a = w[0], .b = w[1] } }));
    }
    for (items, 0..) |item, i| {
        const first = item.label[0..@min(item.label.len, half)];
        const w0 = shared.strToWords(first);
        note(menuCall(chan, .{ .set_menu_item = .{ .meta = shared.menus.packItemMeta(.{ .surface = @intCast(surf), .index = @intCast(i), .part = 0, .menu = item.menu, .key = item.key, .sub = item.sub }), .a = w0[0], .b = w0[1] } }));
        if (item.label.len > half) {
            const rest = item.label[half..@min(item.label.len, shared.menus.label_bytes)];
            const w1 = shared.strToWords(rest);
            note(menuCall(chan, .{ .set_menu_item = .{ .meta = shared.menus.packItemMeta(.{ .surface = @intCast(surf), .index = @intCast(i), .part = 1, .menu = item.menu, .key = item.key, .sub = item.sub }), .a = w1[0], .b = w1[1] } }));
        }
        if (item.shortcut.len > 0) {
            const w2 = shared.strToWords(item.shortcut[0..@min(item.shortcut.len, shared.menus.shortcut_bytes)]);
            note(menuCall(chan, .{ .set_menu_item = .{ .meta = shared.menus.packItemMeta(.{ .surface = @intCast(surf), .index = @intCast(i), .part = shared.menus.part_shortcut, .menu = item.menu, .key = item.key, .sub = item.sub }), .a = w2[0], .b = w2[1] } }));
        }
    }
    if (items.len < shared.menus.max_app_items) {
        note(menuCall(chan, .{ .set_menu_item = .{ .meta = shared.menus.packItemMeta(.{ .surface = @intCast(surf), .index = @intCast(items.len), .part = shared.menus.part_truncate, .menu = 0, .key = 0, .sub = 0 }), .a = 0, .b = 0 } }));
    }
    menu_items_surface = surf;
    menu_surface = 0; // the `set_menu` that follows is the publication's commit
    return true;
}
fn note(rep: ?shared.GpuResp) void {
    if (rep == null or rep.? != .ok) menu_publish_refused = true;
}
/// Minimize (hide) or restore (show) this window's surface. The amber
/// traffic-light hides it; the compositor drops focus to the window behind
/// and its buffer is kept, so a `restore_titled` from the dock brings it
/// straight back.
pub var surface_visible = true;
pub fn setSurfaceVisible(visible: bool) void {
    surface_visible = visible;
    if (surf == 0) return;
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .set_visible = .{ .surface = surf, .visible = @intFromBool(visible) } }, 0);
}

/// New window origin during a drag: `cur + (local - grab)`, clamped so the
/// window stays on the scanout. Signed math because a leftward/upward drag
/// makes the delta negative.
fn dragOrigin(cur: usize, local: usize, grab: usize, max_pos: usize) usize {
    const np = @as(i64, @intCast(cur)) + (@as(i64, @intCast(local)) - @as(i64, @intCast(grab)));
    if (np < 0) return 0;
    if (np > @as(i64, @intCast(max_pos))) return max_pos;
    return @intCast(np);
}

/// An input event routed to our surface: a key (kind 0, `ch`), a pointer
/// event (kind 1, surface-local `x`/`y` and button bitmask `btn`), a tick
/// (kind 2), a restore (kind 3), or a focus change (kind 4).
///
/// A key (kind 0) carries `ch`, the legacy byte (an action, a control
/// code, printable ASCII; 0 for a character beyond ASCII), and with it
/// `cp`, the character it types (0 when it types none: a chord, an
/// action), `code` the physical key (evdev), `mods` and `phase` (press
/// or repeat). A key that is neither — a release, a modifier alone, a
/// dead key pending — is kind 8, and only a window that set
/// `want_key_events` is given it (the web page host's keyup).
pub const Event = struct {
    kind: u64,
    surface: u64 = 0,
    ch: u8 = 0,
    x: usize = 0,
    y: usize = 0,
    btn: u64 = 0,
    screen_x: ?usize = null,
    screen_y: ?usize = null,
    cp: u21 = 0,
    code: u16 = 0,
    mods: shared.keyboard.Mods = .{},
    phase: shared.keyboard.Phase = .press,
    /// The whole key event word (0 for a key from a legacy byte).
    word: u64 = 0,
};

/// Kind 8 events (releases, modifiers alone, a dead key pending) are
/// handed to this window too; otherwise `nextInput` reads past them.
pub var want_key_events = false;

/// Ask the compositor for key events as words (`GpuReq.rich_keys`) on
/// the channel this window drives: done once a channel is chosen.
fn askRichKeys() void {
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .rich_keys = .{ .on = 1 } }, 0);
}

// When > 0, the client asked for a live clock: read input with a tick so
// the loop wakes every `tick_ms` even with no input, and re-renders.
pub var tick_ms: u64 = 0;

/// The next input event routed to our surface, or null if the channel died.
pub fn nextInput() ?Event {
    while (true) {
        const ev = nextInputRaw() orelse return null;
        if (ev.kind == 8 and !want_key_events) continue;
        return ev;
    }
}

pub fn keyEvent(surface: u64, w: u64) Event {
    const e = shared.keyboard.Event.unpack(w);
    const ch = e.legacy();
    const cp: u21 = if (e.text()) |t| t else 0;
    const typed = e.phase != .release and (ch != 0 or cp != 0);
    return .{ .kind = if (typed) 0 else 8, .surface = surface, .ch = ch, .cp = cp, .code = e.code, .mods = e.mods, .phase = e.phase, .word = w };
}

fn nextInputRaw() ?Event {
    const rep = if (tick_ms > 0)
        usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .next_input_tick = .{ .ms = tick_ms } }, 0)
    else
        usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .next_input, 0);
    return switch (rep) {
        .ok => |r| switch (r) {
            .input => |v| if (v.kind == 8) keyEvent(v.surface, v.arg) else .{
                .kind = if (v.kind == 6) 1 else v.kind,
                .surface = v.surface,
                .ch = @intCast(v.arg & 0xff),
                .cp = if (v.kind == 0 and v.arg >= 32 and v.arg < 127) @intCast(v.arg) else 0,
                .x = if (v.kind == 7) shared.unpackHi(v.arg) else if (v.kind == 6) shared.ptrX(v.arg) -| win_x else shared.ptrX(v.arg),
                .y = if (v.kind == 7) shared.unpackLo(v.arg) else if (v.kind == 6) shared.ptrY(v.arg) -| win_y else shared.ptrY(v.arg),
                .screen_x = if (v.kind == 6) shared.ptrX(v.arg) else null,
                .screen_y = if (v.kind == 6) shared.ptrY(v.arg) else null,
                .btn = shared.ptrBtn(v.arg),
            },
            else => .{ .kind = 0, .ch = 0 },
        },
        .err => null,
    };
}

/// Drop the input the compositor queued for this window while it held
/// no reader (`GpuReq.drop_input`): what was typed and clicked while it
/// was busy. Answers how many keys and pointer events went, or null if
/// the compositor did not answer.
pub const Dropped = struct { keys: u64, pointer: u64 };
pub fn dropInput() ?Dropped {
    return switch (usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .drop_input, 0)) {
        .ok => |r| switch (r) {
            .dropped => |d| .{ .keys = d.keys, .pointer = d.pointer },
            else => null,
        },
        .err => null,
    };
}

// ------------------------------------------------------------ snapping

/// The desktop work area a maximized window fills: between the struts the
/// top bar and the dock declared to the compositor (`work_area`), one
/// published fact rather than a guess rebuilt here from this process's
/// font snapshot — which drifted from the real bars after a scale change
/// and at large text. Without a compositor answer (no display): the
/// whole scanout.
pub const Geom = struct { x: usize, y: usize, w: usize, h: usize };
pub fn workArea() Geom {
    if (display != 0) {
        switch (usys.callTyped(shared.GpuReq, shared.GpuResp, display, .work_area, 0)) {
            .ok => |r| switch (r) {
                .work => |w| return .{ .x = shared.unpackHi(w.xy), .y = shared.unpackLo(w.xy), .w = shared.unpackHi(w.wh), .h = shared.unpackLo(w.wh) },
                else => {},
            },
            .err => {},
        }
    }
    return .{ .x = 0, .y = 0, .w = scanout_w, .h = scanout_h };
}

// Window snapping: dragging the cursor to a screen edge, then releasing,
// resizes the window to fill that half (left/right) or the whole work area
// (top) — the Aero-Snap / macOS-tile gesture.
pub const SnapZone = enum { none, left, right, max };
const snap_edge = 24;
fn snapZoneAt(cx: usize, cy: usize) SnapZone {
    if (cx < snap_edge) return .left;
    if (cx + snap_edge >= scanout_w) return .right;
    if (cy < workArea().y + snap_edge) return .max; // up to the top bar
    return .none;
}
fn snapRegion(zone: SnapZone) Geom {
    const wa = workArea();
    const half = wa.w / 2;
    return switch (zone) {
        .left => .{ .x = wa.x, .y = wa.y, .w = half, .h = wa.h },
        .right => .{ .x = wa.x + half, .y = wa.y, .w = wa.w - half, .h = wa.h },
        .max, .none => wa,
    };
}

// ---------------------------------------------------- pointer routing

/// What `onPointer` did with an event — the client re-renders or ends
/// accordingly and logs the matching `gui:` line (so the chrome logging
/// stays in one place, the client, exactly as before the split).
pub const Ptr = union(enum) {
    none, // nothing user-visible happened
    content: Event, // a press in the content area — client hit-tests widgets
    close, // the red dot: end the window
    minimized, // the amber dot: surface hidden, client stays parked
    moved, // a drag ended in place — client logs "gui: <title> moved to"
    resized: SnapZone, // snap/maximize done — client re-renders; .none = unmaximized (restored)
    resize_failed, // a resize's surface recreate failed — client ends (fatal)
};

/// Route a pointer event (kind 1). Owns the titlebar: dot press/release
/// (close / minimize / maximize), and the drag → move → edge-snap gesture,
/// doing the surface move / destroy+recreate itself. A press in the content
/// area returns `.content` (with the event) so the client hit-tests its own
/// widgets/grid; a snap or maximize returns `.resized` after the surface is
/// recreated, so the client re-renders into the new buffer. `title` is used
/// only to re-name the recreated surface.
pub fn onPointer(ev: Event, title: []const u8) Ptr {
    const down = ev.btn & 1 != 0;
    const press = down and !ptr_down;
    const release = !down and ptr_down;
    ptr_down = down;
    if (press) {
        if (ev.y < title_h) {
            if (hitDot(ev.x, ev.y)) |d| {
                title_click = null;
                // A login greeter's controls are inert: swallow the press so
                // it neither fires the dot nor drags.
                if (!win_trusted) pending_dot = d; // fire on release if still on it
            } else if (held(ev.x, ev.y)) {
                // A widget in the header: the application's press.
                title_click = null;
                return .{ .content = ev };
            } else {
                dragging = true; // grab the titlebar to move
                drag_grab_x = ev.x;
                drag_grab_y = ev.y;
                drag_start_x = ev.screen_x orelse (win_x + ev.x);
                drag_start_y = ev.screen_y orelse (win_y + ev.y);
                drag_moved = false;
            }
            return .none;
        }
        title_click = null;
        return .{ .content = ev };
    }
    if (down and dragging) {
        const cx = ev.screen_x orelse (win_x + ev.x);
        const cy = ev.screen_y orelse (win_y + ev.y);
        if (distance(cx, drag_start_x) > 4 or distance(cy, drag_start_y) > 4) {
            drag_moved = true;
            title_click = null;
        }
        const nx = if (ev.screen_x) |sx| @min(sx -| drag_grab_x, scanout_w -| win_w) else dragOrigin(win_x, ev.x, drag_grab_x, scanout_w -| win_w);
        const ny = if (ev.screen_y) |sy| @min(sy -| drag_grab_y, scanout_h -| win_h) else dragOrigin(win_y, ev.y, drag_grab_y, scanout_h -| win_h);
        if (nx != win_x or ny != win_y) {
            moveSurface(nx, ny);
            win_x = nx;
            win_y = ny;
        }
        return .none;
    }
    if (release) {
        if (dragging) {
            dragging = false;
            // Snap if the cursor was flung to a screen edge. The cursor's
            // scanout position is the window origin plus the release point
            // within it (valid through a drag: the window brackets the
            // cursor even when clamped).
            const cx = @min(ev.screen_x orelse (win_x + ev.x), scanout_w);
            const cy = @min(ev.screen_y orelse (win_y + ev.y), scanout_h);
            if (!drag_moved and distance(cx, drag_start_x) <= 4 and distance(cy, drag_start_y) <= 4 and ev.y < title_h and hitDot(ev.x, ev.y) == null and !win_trusted) {
                const now = usys.nowMs();
                if (title_click) |last| {
                    if (last.surface == surf and now -| last.at <= ui.pointer.double_click_ms and distance(cx, last.x) <= 4 and distance(cy, last.y) <= 4) {
                        title_click = null;
                        return toggleMaximize(title);
                    }
                }
                title_click = .{ .at = now, .x = cx, .y = cy, .surface = surf };
                return .none;
            }
            title_click = null;
            const zone = snapZoneAt(cx, cy);
            if (zone != .none and !win_trusted) {
                // Remember the floating geometry to restore (the green dot
                // un-snaps), but only when coming from floating — re-snapping
                // keeps the original.
                if (!maximized) {
                    saved_x = win_x;
                    saved_y = win_y;
                    saved_w = win_w;
                    saved_h = win_h;
                }
                const g = snapRegion(zone);
                win_x = g.x;
                win_y = g.y;
                win_w = g.w;
                win_h = g.h;
                maximized = true; // a saved-geometry zoom state
                if (!recreate(title)) return .resize_failed;
                return .{ .resized = zone };
            }
            return .moved;
        } else if (pending_dot) |d| {
            pending_dot = null;
            if (ev.y < title_h and hitDot(ev.x, ev.y) == d) {
                switch (d) {
                    0 => return .close, // red: close the window
                    1 => { // amber: minimize — hide, keep running
                        setSurfaceVisible(false);
                        return .minimized;
                    },
                    else => return toggleMaximize(title),
                }
            }
            return .none;
        }
    }
    return .none;
}

/// Shared by the green control and a title-bar double click.
fn toggleMaximize(title: []const u8) Ptr {
    if (maximized) {
        win_x = saved_x;
        win_y = saved_y;
        win_w = saved_w;
        win_h = saved_h;
        maximized = false;
    } else {
        saved_x = win_x;
        saved_y = win_y;
        saved_w = win_w;
        saved_h = win_h;
        const wa = workArea();
        win_x = wa.x;
        win_y = wa.y;
        win_w = wa.w;
        win_h = wa.h;
        maximized = true;
    }
    if (!recreate(title)) {
        maximized = !maximized; // the flip did not happen; the geometry is already back
        return .resize_failed;
    }
    return .{ .resized = if (maximized) .max else .none };
}

/// The geometry the live surface actually has (what `px` is sized for):
/// a failed resize puts `win_*` back to it, so the client can paint again
/// without indexing past the buffer it kept.
var surf_geom: Geom = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// A resize is a destroy + recreate of the fixed-size surface at the new
/// geometry (exact placement — no cascade), re-taking focus and the front,
/// with the title re-set so the dock can still find it. False if the new
/// surface could not be opened: the old surface remains valid AND `win_*`
/// is back to its geometry — a `.resize_failed` is recoverable, the client
/// just repaints. (The terminal used to exit the user's shell on it.)
fn recreate(title: []const u8) bool {
    return recreateFocused(title, true);
}
fn recreateFocused(title: []const u8, activate: bool) bool {
    // Allocate the replacement before releasing the old backing store. A
    // failed resize must leave the client's document and drawable surface alive.
    const old_surf = surf;
    const old_cap = surf_cap;
    const old_va = surf_va;
    const old_px = px;
    surf = 0;
    surf_cap = 0;
    surf_va = 0;
    if (!openSurfaceFocused(false, activate)) {
        if (surf != 0) closeSurface();
        surf = old_surf;
        surf_cap = old_cap;
        surf_va = old_va;
        px = old_px;
        win_x = surf_geom.x;
        win_y = surf_geom.y;
        win_w = surf_geom.w;
        win_h = surf_geom.h;
        clipReset();
        return false;
    }
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .destroy_surface = .{ .surface = old_surf } }, 0);
    if (old_va != 0) _ = usys.shmUnmap(old_va);
    if (old_cap != 0) _ = usys.capDrop(old_cap);
    if (title.len > 0) setSurfaceTitle(title);
    return true;
}

/// An output change's re-create: the new surface takes the old one's
/// place in the stack and its focus (`take_place`), so the window stays
/// where it was. Until 2026-12-12 it re-took the front and, if this
/// window believed it had the focus, the focus: an output change
/// re-creates every window, and the last to do so won. A window that
/// had been given the focus a moment before (Settings closed its page
/// for the confirmation) came back over Settings' new "Keep this
/// display?", which then ran out its 15 s behind it.
fn replaceInPlace(title: []const u8) bool {
    const old_surf = surf;
    const old_cap = surf_cap;
    const old_va = surf_va;
    const old_px = px;
    surf = 0;
    surf_cap = 0;
    surf_va = 0;
    if (!openSurfaceFocused(false, false)) {
        if (surf != 0) closeSurface();
        surf = old_surf;
        surf_cap = old_cap;
        surf_va = old_va;
        px = old_px;
        win_x = surf_geom.x;
        win_y = surf_geom.y;
        win_w = surf_geom.w;
        win_h = surf_geom.h;
        clipReset();
        return false;
    }
    if (title.len > 0) setSurfaceTitle(title);
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .take_place = .{ .surface = surf, .old = old_surf } }, 0);
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, chan, .{ .destroy_surface = .{ .surface = old_surf } }, 0);
    if (old_va != 0) _ = usys.shmUnmap(old_va);
    if (old_cap != 0) _ = usys.capDrop(old_cap);
    return true;
}

/// Symbolic icons follow the same font snapshot as labels and controls.
pub fn iconSize() usize {
    return scaledIconSize(20);
}
pub fn scaledIconSize(base: usize) usize {
    return ui.icons.scaledSize(base, if (font_ok) @intCast(role_px[R_UI]) else 16);
}
pub fn drawIcon(x: usize, y: usize, size: usize, name: []const u8, ink: u32) void {
    if (measuring) return;
    const icon = ui.icons.parse(name) orelse return;
    const c = cv();
    if (iconCache()) |ic| ic.draw(&c, icon, size, x, y, ink) else ui.icons.Cache.drawUncached(&c, icon, size, x, y, ink);
}

pub fn refreshOutput() bool {
    const info = switch (usys.callTyped(shared.GpuReq, shared.GpuResp, display, .output_info, 0)) {
        .ok => |r| switch (r) {
            .output => |v| v,
            else => return false,
        },
        .err => return false,
    };
    const w = shared.unpackHi(info.wh);
    const h = shared.unpackLo(info.wh);
    if (!shared.display.valid(w, h)) return false;
    const changed = w != scanout_w or h != scanout_h;
    scanout_w = w;
    scanout_h = h;
    win_h_max = h - 48;
    return changed;
}
/// Recreate a window after an output change, retaining title, focus and
/// visibility. Existing content remains the application's responsibility.
pub fn outputChanged(ev: Event, title: []const u8, hidden: bool) bool {
    _ = refreshOutput();
    title_click = null;
    dragging = false;
    ptr_down = false;
    pending_dot = null;
    const area = workArea();
    saved_w = @min(saved_w, area.w);
    saved_h = @min(saved_h, area.h);
    saved_x = @min(saved_x, scanout_w -| saved_w);
    saved_y = @min(saved_y, scanout_h -| saved_h);
    win_w = @min(win_w, area.w);
    win_h = @min(win_h, area.h);
    win_x = @min(ev.x, scanout_w -| win_w);
    win_y = std.math.clamp(ev.y, area.y, area.y + area.h - win_h);
    if (maximized) {
        win_x = area.x;
        win_y = area.y;
        win_w = area.w;
        win_h = area.h;
    }
    if (!replaceInPlace(title)) {
        // The old surface stays; keep it on the (possibly smaller) output.
        win_x = @min(win_x, scanout_w -| win_w);
        win_y = @min(win_y, scanout_h -| win_h);
        moveSurface(win_x, win_y);
        return false;
    }
    setSurfaceTitle(title);
    if (hidden) setSurfaceVisible(false);
    return true;
}
