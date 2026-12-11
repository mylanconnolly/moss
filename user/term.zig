//! The terminal: a surface client that renders a character grid onto the
//! display server's scanout — the userspace analog of the kernel's
//! framebuffer console, but a normal program drawing into a surface it
//! got from gpusvc, so it coexists with any other graphical client.
//!
//! It keeps a real text MODEL, not just pixels: a ring of logical lines
//! (the text between hard newlines) plus the line currently being built.
//! A small VT parser folds the escape sequences a shell's line editor and
//! `msh` emit (CR, LF, cursor left/right, erase-to-EOL, erase-screen,
//! home) into edits of that model, and a renderer soft-wraps the model to
//! the current column count and paints the visible viewport. Because the
//! model is width-independent, SCROLLBACK is just keeping old lines and a
//! view offset (page up/down), and REFLOW on resize is a re-render at the
//! new width — no pixels are ever reflowed.
//!
//! Modes (the low byte of the role arg): 0 = the console seat (a
//! full-scanout surface the terminal owns, serving a shell); 1 = a demo
//! that renders enough to scroll and holds for a screendump; 2 = a
//! windowed terminal (the shared frame's chrome + a shell behind it),
//! launched from the desktop dock.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const wf = @import("windowframe.zig");
const font = shared.font8x16;

comptime {
    asm (usys.imageHeader("term"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// XRGB / B8G8R8X8 words: white text on a black ground, a blue wash under a
// selection.
const fg: u32 = 0x00FF_FFFF;
const bg: u32 = 0x0000_0000;
const sel_bg: u32 = 0x0026_507a;

const gw = font.width; // 8, the bitmap cell (fallback)
const gh = font.height; // 16

// Private control bytes inputsvc sends for page up / down: the terminal
// intercepts them for scrollback and never forwards them to the shell.
const pg_up: u8 = 0x1e;
const pg_dn: u8 = 0x1f;

var px: [*]volatile u32 = undefined;
var stride: usize = 0; // pixels per scanline
var cols: usize = 0;
var rows: usize = 0;
var pxw: usize = 0;
var pxh: usize = 0;
// The grid occupies a RECTANGLE of the surface: [gox, gox+grid_w) x
// [goy, goy+grid_h), in surface pixels (stride = surface width). Full
// screen (the console seat) sets it to the whole surface; a windowed
// terminal sets it to the frame's content area, below the titlebar.
var gox: usize = 0;
var goy: usize = 0;
var grid_w: usize = 0;
var grid_h: usize = 0;

// The cell size: the bitmap 8x16 by default, or the system mono font's
// advance and line height once fontsvc is attached.
var cellw: usize = gw;
var cellh: usize = gh;

var windowed = false; // mode 2: commit through the frame, not the raw surface

// ------------------------------------------------------------ text model
//
// Logical lines are stored in a fixed ring; `total` counts every line ever
// committed (monotonic), and the ring holds the last min(total, scrollback)
// of them. The active line is the one being built — a shell's line editor
// rewrites it in place (CR + overwrite + erase-to-EOL), so it is mutable
// until a '\n' commits it.
//
// A program may also draw under the line it is on and come back to it
// (the shell's history search lists its matches there): `CSI n A` takes
// the cursor back up over lines already committed, and each one it
// passes stops being the active line and waits in `below`, in order,
// still shown. Going down again ('\n', `CSI n B`) puts them back;
// `CSI J` forgets the ones below the cursor. So the active line is
// always the cursor's, the ring is always what is above it, and a
// terminal that is only ever written downward never has a row in
// `below` at all. It answers `CSI 6n` (where is the cursor) so that
// such a program knows it can, and how wide the window is.

const scrollback = 1000; // logical lines kept
const line_cap = 640; // bytes per logical line (msh's 512 edit line + a prompt, or a soft break)

var lines: [scrollback][line_cap]u8 = undefined;
var line_len: [scrollback]u16 = @splat(0);
var total: usize = 0; // logical lines committed ever

var act: [line_cap]u8 = @splat(' ');
var act_len: usize = 0; // written extent of the active line
var act_cur: usize = 0; // cursor column within the active line

const below_cap = 24; // rows a program can leave under its cursor
var below: [below_cap][line_cap]u8 = undefined;
var below_len: [below_cap]u16 = @splat(0);
var below_n: usize = 0;
/// The ring's first line cannot move back when the cursor does: the
/// slot an older line had may have been written over since.
var ring_floor: usize = 0;

var clear_base: usize = 0; // logical-line index the last screen-clear (2J) put at the viewport top
var scroll_off: usize = 0; // display rows scrolled up from the live bottom (0 = following)

// VT parser state.
var esc: enum { none, esc, csi } = .none;
var csi_n: usize = 0;

fn firstVisible() usize {
    return @max(total - @min(total, scrollback), ring_floor);
}

/// The model's last line: the active one, or the last row under it.
fn lastLine() usize {
    return total + below_n;
}
fn endPos() Pos {
    return .{ .line = lastLine(), .off = modelLine(lastLine()).len };
}

/// The cursor up a line: the active line waits below, and the line
/// committed last is the active one again. False at the top of what
/// can be reached (the ring's start, a cleared screen's top, or more
/// rows below than are kept).
fn cursorUp() bool {
    if (total <= firstVisible() or total <= clear_base or below_n == below_cap) return false;
    ring_floor = firstVisible();
    var k = below_n;
    while (k > 0) : (k -= 1) {
        below[k] = below[k - 1];
        below_len[k] = below_len[k - 1];
    }
    const n: u16 = @intCast(@min(act_len, line_cap));
    @memcpy(below[0][0..n], act[0..n]);
    below_len[0] = n;
    below_n += 1;
    total -= 1;
    const back = bytesAt(total);
    @memcpy(act[0..back.len], back);
    act_len = back.len;
    return true;
}

/// The cursor down a line that is already there. False when the
/// active line is the last.
fn cursorDown() bool {
    if (below_n == 0) return false;
    const col = act_cur;
    const next_len = below_len[0];
    var next: [line_cap]u8 = undefined;
    @memcpy(next[0..next_len], below[0][0..next_len]);
    below_n -= 1;
    for (0..below_n) |k| {
        below[k] = below[k + 1];
        below_len[k] = below_len[k + 1];
    }
    commitLine();
    @memcpy(act[0..next_len], next[0..next_len]);
    act_len = next_len;
    act_cur = col;
    return true;
}

/// `CSI 6n`: where the cursor is, said as a terminal says it, into
/// what the window's reader takes as typed. The column is never past
/// the window's edge, so a program that went as far right as it could
/// first is told the width. Only a window has a queue to say it into;
/// the full-screen console says nothing, and its reader shows one
/// match on the prompt's line as before.
fn sayCursor() void {
    if (!windowed or cols == 0) return;
    var seq: [24]u8 = undefined;
    const row = @min(rows, @max(@as(usize, 1), rows -| below_n));
    const s = std.fmt.bufPrint(&seq, "\x1b[{d};{d}R", .{ row, @min(act_cur + 1, cols) }) catch return;
    for (s) |b| queueKey(b);
    // Once: a drill's sign that a program asked and was answered.
    if (!said_once) _ = usys.log(said_log, "term: said where the cursor is");
    said_once = true;
}
var said_log: u64 = 0;
var said_once = false;

// ---------------------------------------------------------------- the tally
//
// What a burst of output costs: from the first write after the shell last
// asked for a key to the next time it asks. Always counted (a few adds);
// said in the log, one line a burst, only when this program was told to
// say everything (`debug=term`), the way the fs service says its tallies.
const Tally = struct {
    writes: u64 = 0, // ConsReq.write calls from the client
    bytes: u64 = 0,
    renders: u64 = 0, // passes over the model
    frames: u64 = 0, // commits to the compositor
    damage_px: u64 = 0, // pixels those commits named as changed
    rows_drawn: u64 = 0, // grid rows painted
    cells: u64 = 0, // glyph cells painted
    font_calls: u64 = 0, // layout requests to the font service (cache misses)
    began_ms: u64 = 0,
};
var tally: Tally = .{};
var tally_open = false;

fn tallyWrite(n: usize) void {
    if (!tally_open) {
        tally = .{ .began_ms = usys.nowMs() };
        tally_open = true;
    }
    tally.writes += 1;
    tally.bytes += n;
}

/// The client asked for a key: the burst is over. Said when debugging.
fn tallyEnd() void {
    if (!tally_open) return;
    tally_open = false;
    if (!usys.debugOn()) return;
    var l: [200]u8 = undefined;
    _ = usys.log(said_log, std.fmt.bufPrint(&l, "term: burst {d} writes {d} bytes, {d} renders, {d} frames, {d} KB damage, {d} rows {d} cells drawn, {d} font calls, {d} ms", .{
        tally.writes,      tally.bytes,      tally.renders, tally.frames, tally.damage_px * 4 / 1024,
        tally.rows_drawn, tally.cells, tally.font_calls, usys.nowMs() -| tally.began_ms,
    }) catch "term: burst");
}

fn lenAt(li: usize) usize {
    return line_len[li % scrollback];
}

fn bytesAt(li: usize) []const u8 {
    return lines[li % scrollback][0..lenAt(li)];
}

/// Display rows a logical line of `len` bytes occupies at the current
/// width — at least one (an empty line still shows as a blank row).
fn wrapRows(len: usize) usize {
    if (cols == 0) return 1;
    if (len == 0) return 1;
    return (len + cols - 1) / cols;
}

/// Commit the active line into the ring and start a fresh active line.
fn commitLine() void {
    const slot = total % scrollback;
    const n: u16 = @intCast(@min(act_len, line_cap));
    @memcpy(lines[slot][0..n], act[0..n]);
    line_len[slot] = n;
    total += 1;
    act_len = 0;
    act_cur = 0;
}

/// A printable byte at the cursor: overwrite (and extend) the active line.
fn putActive(b: u8) void {
    if (act_cur >= line_cap) {
        // A logical line longer than the buffer: soft-break so nothing is
        // lost, then keep going on a fresh line.
        commitLine();
    }
    act[act_cur] = b;
    act_cur += 1;
    if (act_cur > act_len) act_len = act_cur;
}

fn writeByte(b: u8) void {
    switch (esc) {
        .esc => {
            esc = if (b == '[') .csi else .none;
            csi_n = 0;
            return;
        },
        .csi => {
            if (b >= '0' and b <= '9') {
                csi_n = csi_n * 10 + (b - '0');
                return;
            }
            esc = .none;
            const n = if (csi_n == 0) 1 else csi_n;
            switch (b) {
                'A' => for (0..n) |_| {
                    const col = act_cur;
                    if (!cursorUp()) break;
                    act_cur = col;
                },
                'B' => for (0..n) |_| {
                    if (!cursorDown()) break;
                },
                'n' => if (csi_n == 6) sayCursor(),
                'C' => act_cur = @min(act_cur + n, line_cap - 1), // cursor right
                'D' => act_cur -= @min(n, act_cur), // cursor left
                'K' => act_len = act_cur, // erase to end of line
                // Erase: the whole screen (2: frame the viewport below
                // all prior lines), or from the cursor down.
                'J' => {
                    below_n = 0;
                    if (csi_n == 2) clear_base = total else act_len = @min(act_len, act_cur);
                },
                'H' => act_cur = 0, // cursor home (paired with 2J; the redraw follows)
                else => {},
            }
            return;
        },
        .none => {},
    }
    switch (b) {
        '\n' => {
            if (cursorDown()) act_cur = 0 else commitLine();
        },
        '\r' => act_cur = 0,
        0x1b => esc = .esc,
        0x08 => act_cur -= @min(@as(usize, 1), act_cur), // backspace: move left
        '\t' => {
            var next = (act_cur / 8 + 1) * 8;
            if (next <= act_cur) next = act_cur + 1;
            while (act_cur < next) putActive(' ');
        },
        else => if ((b >= 0x20 and b < 0x7f) or b >= 0x80) putActive(b),
    }
}

fn writeText(s: []const u8) void {
    for (s) |b| writeByte(b);
}

// ------------------------------------------------ selection, copy & paste
//
// A selection is a pair of model positions (logical line, byte offset) — a
// mouse drag sets it, the render highlights it, and releasing the drag
// copies its text to the clipboard service. Middle-click pastes: the
// clipboard text is queued and drained one byte per read, exactly as if it
// were typed. Positions are model coordinates, so a selection survives
// scrolling and reflow.

const Pos = struct { line: usize, off: usize };

fn posLE(a: Pos, b: Pos) bool {
    return a.line < b.line or (a.line == b.line and a.off <= b.off);
}
fn posLT(a: Pos, b: Pos) bool {
    return a.line < b.line or (a.line == b.line and a.off < b.off);
}

var sel_on = false;
var sel_a: Pos = .{ .line = 0, .off = 0 }; // anchor
var sel_b: Pos = .{ .line = 0, .off = 0 }; // moving end

fn selLo() Pos {
    return if (posLE(sel_a, sel_b)) sel_a else sel_b;
}
fn selHi() Pos {
    return if (posLE(sel_a, sel_b)) sel_b else sel_a;
}
fn inSel(line: usize, off: usize) bool {
    if (!sel_on) return false;
    const p = Pos{ .line = line, .off = off };
    return posLE(selLo(), p) and posLT(p, selHi());
}

/// The active line is stored at logical index `total`; every committed
/// line is below it. Return the bytes of a line by model index.
fn modelLine(li: usize) []const u8 {
    if (li < total) return bytesAt(li);
    if (li == total) return act[0..act_len];
    const k = li - total - 1;
    return if (k < below_n) below[k][0..below_len[k]] else "";
}

// The clipboard service (clipsvc), reached through the `clip` give.
var clip_chan: u64 = 0;
var clip_buf: [*]u8 = undefined;
var clip_buf_len: usize = 0;
var clip_ok = false;

fn setupClip() void {
    if (clip_chan == 0) return;
    switch (usys.callTypedCap(shared.ClipReq, shared.ClipResp, clip_chan, .register, 0)) {
        .ok => |ok| if (ok.rep == .registered and ok.cap != 0) {
            clip_chan = ok.cap;
        },
        .err => return,
    }
    const sh = usys.shmCreate(4); // 16 KB transfer buffer
    if (sh.err != .ok) return;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return;
    clip_buf = @ptrFromInt(m.data[0]);
    clip_buf_len = m.data[1] * 4096;
    switch (usys.callTypedCap(shared.ClipReq, shared.ClipResp, clip_chan, .attach_buf, sh.data[0])) {
        .ok => |ok| clip_ok = ok.rep == .ok,
        .err => {},
    }
}

/// Retained scrollback can evict the start (or all) of a selection while a
/// menu is open. Never treat a recycled ring slot as the originally selected text.
fn selectionBounds() ?struct { lo: Pos, hi: Pos } {
    if (!sel_on) return null;
    var lo = selLo();
    var hi = selHi();
    if (hi.line < firstVisible() or lo.line > lastLine()) return null;
    if (lo.line < firstVisible()) lo = .{ .line = firstVisible(), .off = 0 };
    if (hi.line > lastLine()) hi = endPos();
    lo.off = @min(lo.off, modelLine(lo.line).len);
    hi.off = @min(hi.off, modelLine(hi.line).len);
    return if (posLT(lo, hi)) .{ .lo = lo, .hi = hi } else null;
}

/// Copy the current selection's text into the clipboard; returns the byte
/// count (0 if nothing/no clipboard). Lines are joined with '\n'.
fn copySelection() usize {
    if (!clip_ok) return 0;
    const selected = selectionBounds() orelse return 0;
    const lo = selected.lo;
    const hi = selected.hi;
    var n: usize = 0;
    var li = lo.line;
    while (li <= hi.line and n < clip_buf_len) : (li += 1) {
        const lb = modelLine(li);
        const from = if (li == lo.line) @min(lo.off, lb.len) else 0;
        const to = if (li == hi.line) @min(hi.off, lb.len) else lb.len;
        var c = from;
        while (c < to and n < clip_buf_len) : (c += 1) {
            clip_buf[n] = lb[c];
            n += 1;
        }
        if (li < hi.line and n < clip_buf_len) {
            clip_buf[n] = '\n';
            n += 1;
        }
    }
    switch (usys.callTyped(shared.ClipReq, shared.ClipResp, clip_chan, .{ .set = .{ .len = n } }, 0)) {
        .ok => {},
        .err => return 0,
    }
    return n;
}

// A paste feeds the clipboard's bytes to the shell one read at a time, as
// if typed.
var paste_buf: [16 << 10]u8 = undefined;
var paste_len: usize = 0;
var paste_pos: usize = 0;

fn pasteFromClip(log_h: u64) void {
    if (!clip_ok) return;
    const len = switch (usys.callTyped(shared.ClipReq, shared.ClipResp, clip_chan, .get, 0)) {
        .ok => |rep| switch (rep) {
            .data => |d| @min(@as(usize, @intCast(d.len)), paste_buf.len),
            else => return,
        },
        .err => return,
    };
    @memcpy(paste_buf[0..len], clip_buf[0..len]);
    paste_len = len;
    paste_pos = 0;
    scroll_off = 0; // a paste snaps the view back to the bottom, like typing
    var l: [40]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "term: pasted {d} bytes", .{len}) catch "term: pasted");
}

// -------------------------------------------------------- system font (fontsvc)
// When the terminal is given a `font` cap it renders in the real mono
// family at the effective scale: each byte's glyph is fetched from fontsvc
// once and cached locally by codepoint, then blitted from the shared atlas
// at fixed monospace cells.
var font_chan: u64 = 0;
var font_buf: [*]u8 = undefined;
var font_buf_len: usize = 0;
var mono_px: u64 = 0;
var fatlas: [*]const u8 = undefined;
var fatlas_w: usize = 0;
var font_ok = false;
var ascent: usize = 0;
const mono_role: u64 = @intFromEnum(shared.FontRole.mono);
const Gc = struct { have: bool = false, ax: u16 = 0, ay: u16 = 0, w: u16 = 0, h: u16 = 0, left: i16 = 0, top: i16 = 0 };
var gcache: [128]Gc = @splat(.{});

fn fontReady() void {
    if (font_chan == 0) return;
    // The terminal grid and frame each own a separate request buffer.
    const registered = usys.callTypedCap(shared.FontReq, shared.FontResp, font_chan, .register, 0);
    font_chan = switch (registered) {
        .ok => |v| if (v.rep == .registered and v.cap != 0) v.cap else return,
        .err => return,
    };
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        return;
    }
    const attached = switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .attach_buf, sh.data[0])) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
    _ = usys.capDrop(sh.data[0]);
    if (!attached) {
        _ = usys.shmUnmap(m.data[0]);
        return;
    }
    font_buf = @ptrFromInt(m.data[0]);
    font_buf_len = m.data[1] * 4096;
    // The atlas is one shared mapping per process: windowed, the frame
    // has already mapped it (windowedMain readies the frame first), so
    // the grid borrows that view rather than mapping it a second time;
    // the console terminal has no frame and maps its own.
    if (wf.atlasView()) |v| {
        fatlas = v.px;
        fatlas_w = v.w;
    } else {
        const at = switch (usys.callTypedCap(shared.FontReq, shared.FontResp, font_chan, .atlas, 0)) {
            .ok => |ok| ok,
            .err => return,
        };
        if (at.cap == 0 or at.rep != .atlas) return;
        const am = usys.shmMap(at.cap);
        _ = usys.capDrop(at.cap);
        if (am.err != .ok) return;
        fatlas = @ptrFromInt(am.data[0]);
        fatlas_w = shared.unpackHi(at.rep.atlas.wh);
    }
    switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .{ .metrics = .{ .role = mono_role } }, 0)) {
        .ok => |rep| switch (rep) {
            .metrics => |mm| {
                mono_px = mm.px;
                cellh = @intCast(mm.line);
                ascent = @intCast(mm.ascent);
            },
            else => return,
        },
        .err => return,
    }
    const w = layoutOne('0'); // a probe: the mono advance is the cell width
    if (w == 0 or cellh == 0) return;
    cellw = w;
    font_ok = true;
}

/// Lay one byte out in the mono role: cache its glyph in `gcache[b]` and
/// return its advance (the pen width of a one-glyph run).
fn layoutOne(b: u8) usize {
    if (font_buf_len == 0) return 0;
    tally.font_calls += 1;
    font_buf[0] = b;
    return switch (usys.callTyped(shared.FontReq, shared.FontResp, font_chan, .{ .layout = .{ .role = mono_role, .px = mono_px, .len = 1 } }, 0)) {
        .ok => |rep| switch (rep) {
            .laid => |l| blk: {
                if (l.count >= 1 and b < gcache.len) {
                    const run: [*]const shared.FontGlyph = @ptrCast(@alignCast(font_buf));
                    const g = run[0];
                    gcache[b] = .{ .have = true, .ax = g.atlas_x, .ay = g.atlas_y, .w = g.w, .h = g.h, .left = g.left, .top = g.top };
                }
                break :blk shared.unpackHi(l.pen);
            },
            else => 0,
        },
        .err => 0,
    };
}

fn glyphOf(b: u8) ?Gc {
    if (b >= gcache.len) return null;
    if (!gcache[b].have) _ = layoutOne(b);
    return if (gcache[b].have) gcache[b] else null;
}

// ------------------------------------------------------------- rendering
//
// Cell (col, row) is grid-relative: pixel origin (gox + col*cellw,
// goy + row*cellh). Everything clips to the grid rectangle.

/// Fill the whole grid rectangle with the background.
fn clearRect() void {
    var y: usize = 0;
    while (y < grid_h) : (y += 1) {
        const base = (goy + y) * stride + gox;
        var x: usize = 0;
        while (x < grid_w) : (x += 1) px[base + x] = bg;
    }
}

/// Blit one glyph into cell (col, row). The cell's row is assumed already
/// cleared, so this only lays down coverage, and nothing is drawn outside
/// that row: a row is repainted alone, and must not leave marks in the
/// rows beside it.
fn drawGlyphAt(col: usize, row: usize, b: u8) void {
    tally.cells += 1;
    const row_top = goy + row * cellh;
    const row_end = @min(row_top + cellh, goy + grid_h);
    if (font_ok) {
        const g = glyphOf(b) orelse return;
        const baseline = row_top + ascent;
        var r: usize = 0;
        while (r < g.h) : (r += 1) {
            const dy = @as(i64, @intCast(baseline)) + g.top + @as(i64, @intCast(r));
            if (dy < @as(i64, @intCast(row_top))) continue;
            const uy: usize = @intCast(dy);
            if (uy >= row_end) break;
            const arow = (@as(usize, g.ay) + r) * fatlas_w + g.ax;
            var c: usize = 0;
            while (c < g.w) : (c += 1) {
                const cov: u32 = fatlas[arow + c];
                if (cov == 0) continue;
                const dx = @as(i64, @intCast(gox + col * cellw)) + g.left + @as(i64, @intCast(c));
                if (dx < @as(i64, @intCast(gox))) continue;
                const ux: usize = @intCast(dx);
                if (ux >= gox + grid_w) continue;
                px[uy * stride + ux] = cov << 16 | cov << 8 | cov;
            }
        }
        return;
    }
    const gi: usize = if (b < font.first or b > font.last) 0 else b - font.first;
    const bitmap = font.glyphs[gi];
    for (0..gh) |gy| {
        if (row * cellh + gy >= grid_h) break;
        const bits = bitmap[gy];
        const base = (goy + row * cellh + gy) * stride + gox + col * cellw;
        inline for (0..gw) |gx| {
            if (col * cellw + gx < grid_w and (bits & (@as(u8, 0x80) >> gx) != 0)) px[base + gx] = fg;
        }
    }
}

/// Fill cell (col, row) with a solid word (selection wash / cursor).
fn fillCell(col: usize, row: usize, word: u32) void {
    var y: usize = 0;
    while (y < cellh and row * cellh + y < grid_h) : (y += 1) {
        const base = (goy + row * cellh + y) * stride + gox + col * cellw;
        var x: usize = 0;
        while (x < cellw and col * cellw + x < grid_w) : (x += 1) px[base + x] = word;
    }
}

/// The background across one whole row of the grid.
fn clearRow(row: usize) void {
    var y: usize = 0;
    while (y < cellh and row * cellh + y < grid_h) : (y += 1) {
        const base = (goy + row * cellh + y) * stride + gox;
        @memset(@as([*]u32, @volatileCast(px))[base .. base + grid_w], bg);
    }
}

// ----------------------------------------------------- what is on screen
//
// Each row of the grid as it was last painted: its text, the selected
// cells, the cursor. A render works out each row anew from the model and
// paints only those that differ, and the commit names only the rows it
// painted. Before this (2026-12-10) every write repainted every cell and
// shipped the whole window: a keystroke in the history search was 31 of
// those, 48 MB of damage. A row too wide to remember is always painted.

const max_rows = 256;
const max_cols = 512;
const no_col: u16 = 0xffff;
const Shown = struct {
    len: u16 = 0,
    sel_lo: u16 = 0, // selected cells [sel_lo, sel_hi)
    sel_hi: u16 = 0,
    cursor: u16 = no_col,
    text: [max_cols]u8 = undefined,

    fn same(a: *const Shown, b: *const Shown) bool {
        return a.len == b.len and a.sel_lo == b.sel_lo and a.sel_hi == b.sel_hi and a.cursor == b.cursor and
            std.mem.eql(u8, a.text[0..a.len], b.text[0..b.len]);
    }
};
var shown: [max_rows]Shown = @splat(.{});
/// False: what is on screen is not known (a new surface, a resize, the
/// chrome redrawn), and the next render paints every row.
var shown_ok = false;
/// The rows the last render painted, [damage_lo, damage_hi); and whether
/// it cleared the whole grid (its margins too).
var damage_lo: usize = 0;
var damage_hi: usize = 0;
var damage_all = false;

fn forgetShown() void {
    shown_ok = false;
}

/// Row `vr` as it should look: text b[from..to] of logical line `li`.
fn wantRow(want: *Shown, li: usize, b: []const u8, from: usize, to: usize) void {
    const n = @min(to - from, max_cols);
    want.len = @intCast(n);
    @memcpy(want.text[0..n], b[from .. from + n]);
    want.sel_lo = 0;
    want.sel_hi = 0;
    if (sel_on) {
        var c: usize = 0;
        while (c < n and !inSel(li, from + c)) c += 1;
        if (c < n) {
            var e = c;
            while (e < n and inSel(li, from + e)) e += 1;
            want.sel_lo = @intCast(c);
            want.sel_hi = @intCast(e);
        }
    }
}

/// Paint row `vr` as `want` says, unless it already looks so.
fn paintRow(vr: usize, want: *const Shown) void {
    if (shown_ok and vr < max_rows and shown[vr].same(want)) return;
    tally.rows_drawn += 1;
    if (!damage_all) clearRow(vr);
    var c: usize = want.sel_lo;
    while (c < want.sel_hi) : (c += 1) fillCell(c, vr, sel_bg);
    for (want.text[0..want.len], 0..) |ch, i| drawGlyphAt(i, vr, ch);
    if (want.cursor != no_col) fillCell(want.cursor, vr, fg);
    if (vr < max_rows) shown[vr] = want.*;
    if (damage_hi == damage_lo) {
        damage_lo = vr;
        damage_hi = vr + 1;
    } else {
        damage_lo = @min(damage_lo, vr);
        damage_hi = @max(damage_hi, vr + 1);
    }
}

var last_top: usize = 0; // for logging
var last_w: usize = 0;

fn publishMenu() void {
    if (!windowed) return;
    const menu = shared.menus;
    var enabled = menu.offered(.terminal);
    if (!clip_ok or selectionBounds() == null) enabled &= ~menu.bit(shared.keyboard.copy);
    if (!clip_ok) enabled &= ~menu.bit(shared.keyboard.paste);
    if (firstVisible() == total and act_len == 0) enabled &= ~menu.bit(shared.keyboard.select_all);
    wf.setMenuProfile(.terminal, enabled);
}

/// Global menu actions are terminal operations, never shell input bytes.
fn menuKey(ch: u8, log_h: u64) bool {
    switch (ch) {
        shared.keyboard.copy => {
            _ = copySelection();
        },
        shared.keyboard.paste => {
            pasteFromClip(log_h);
            drainPaste();
            render();
            push();
        },
        shared.keyboard.select_all => {
            sel_a = .{ .line = firstVisible(), .off = 0 };
            sel_b = endPos();
            sel_on = posLT(sel_a, sel_b);
            render();
            push();
        },
        shared.keyboard.close_window, shared.keyboard.close_all => {
            wf.closeSurface();
            usys.exit(0);
        },
        shared.menus.minimize => {
            wf.setSurfaceVisible(false);
        },
        else => return false,
    }
    return true;
}

/// Bring the grid up to date with the model: work out each visible row
/// and paint those that changed (all of them when what is on screen is
/// not known). Does not touch the chrome (that lives outside the grid
/// rectangle). `push` then ships what was painted.
fn render() void {
    tally.renders += 1;
    publishMenu();
    damage_lo = 0;
    damage_hi = 0;
    damage_all = !shown_ok or cols > max_cols or rows > max_rows;
    if (damage_all) clearRect();
    if (cols == 0 or rows == 0) {
        shown_ok = false;
        return;
    }

    // Pass 1: total display rows and the display row the last clear framed.
    var w: usize = 0;
    var clear_dr: usize = 0;
    const vis0 = firstVisible();
    var li = vis0;
    while (li < total) : (li += 1) {
        if (li == clear_base) clear_dr = w;
        w += wrapRows(lenAt(li));
    }
    const committed_dr = w;
    if (clear_base >= total) clear_dr = committed_dr;
    if (clear_base < vis0) clear_dr = 0; // the clear point scrolled out of the ring
    const cursor_sub = if (cols == 0) 0 else act_cur / cols;
    const act_rows = @max(wrapRows(act_len), cursor_sub + 1);
    w += act_rows;
    for (0..below_n) |k| w += wrapRows(below_len[k]);

    // The live top follows the bottom, but right after a clear it frames
    // the cleared point at the top until enough new content overflows.
    const live_top = if (w - clear_dr <= rows) clear_dr else w - rows;
    if (scroll_off > live_top) scroll_off = live_top;
    const top = live_top - scroll_off;
    last_top = top;
    last_w = w;

    // Pass 2: each visible row from the model — the committed lines, then
    // the active line (with the cursor), then the rows under it — and an
    // empty row for any the model does not reach.
    var want: Shown = .{};
    var vr: usize = 0;
    var dr: usize = 0;
    li = vis0;
    // Skip the lines wholly above the view without looking at their text.
    while (li < total) : (li += 1) {
        const n = wrapRows(lenAt(li));
        if (dr + n > top) break;
        dr += n;
    }
    const cursor_dr = committed_dr + cursor_sub;
    while (li <= total + below_n and vr < rows) : (li += 1) {
        const b = if (li < total) bytesAt(li) else if (li == total) act[0..act_len] else below[li - total - 1][0..below_len[li - total - 1]];
        const nsub = if (li == total) act_rows else wrapRows(b.len);
        var sub: usize = 0;
        while (sub < nsub and vr < rows) : (sub += 1) {
            const at = dr + sub;
            if (at < top) continue;
            const from = @min(sub * cols, b.len);
            const to = @min(from + cols, b.len);
            wantRow(&want, li, b, from, to);
            want.cursor = if (at == cursor_dr) @intCast(@min(act_cur % cols, max_cols - 1)) else no_col;
            paintRow(vr, &want);
            vr += 1;
        }
        dr += nsub;
    }
    want = .{};
    while (vr < rows) : (vr += 1) paintRow(vr, &want);
    shown_ok = !(cols > max_cols or rows > max_rows);
}

/// Ship what the last render painted (through the frame when windowed,
/// else the raw surface commit): the rows it changed, or nothing at all
/// when it changed none.
fn push() void {
    dirty = false;
    last_frame_ms = usys.nowMs();
    if (damage_all) {
        damage_all = false;
        if (windowed) winCommit() else _ = commit(pxw, pxh);
        return;
    }
    if (damage_hi == damage_lo) return;
    const y0 = goy + damage_lo * cellh;
    const y1 = @min(goy + damage_hi * cellh, goy + grid_h);
    damage_lo = 0;
    damage_hi = 0;
    tally.frames += 1;
    tally.damage_px += grid_w * (y1 - y0);
    if (windowed) {
        _ = wf.commitRect(gox, y0, grid_w, y1 - y0);
    } else _ = commitRect(gox, y0, grid_w, y1 - y0);
}

// Output arrives in pieces; the window is drawn at most once a frame.
// The first piece after a quiet spell is drawn at once (a key's echo is
// not delayed); the pieces that follow within a frame are folded into
// the next, which the timer or the client's next read brings.
const frame_ms: u64 = 16;
var dirty = false;
var last_frame_ms: u64 = 0;
var timer_armed = false;
const timer_bit: u64 = 2;

/// Output came: draw now if a frame's time has passed, else soon.
fn outputArrived() void {
    dirty = true;
    if (usys.nowMs() -% last_frame_ms >= frame_ms or input_bell == 0) return drawPending();
    if (!timer_armed) {
        timer_armed = usys.timerArm(input_bell, usys.msToTicks(frame_ms), timer_bit) == .ok;
        if (!timer_armed) drawPending();
    }
}

/// Draw what is waiting, if anything is.
fn drawPending() void {
    if (timer_armed) {
        _ = usys.timerArm(input_bell, 0, timer_bit);
        timer_armed = false;
    }
    if (!dirty) return;
    render();
    push();
}

/// Scroll the viewport a page. Returns true (the caller re-renders).
fn scrollBy(up: bool, log_h: u64) void {
    const step = if (rows > 1) rows - 1 else 1;
    if (up) scroll_off += step else scroll_off -= @min(step, scroll_off);
    render();
    push();
    const state = if (scroll_off == 0) "following" else if (last_top == 0) "at-top" else "mid";
    var l: [72]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "term: scroll {s} top={d} of {d}", .{ state, last_top, last_w }) catch "term: scroll");
}

/// Map a display row + column (viewport-relative col, absolute display row)
/// to a model position — the reverse of the render walk. Clamps to the line
/// it lands on. Uses the wrap layout the last render computed.
fn drColToPos(dr: usize, col: usize) Pos {
    var acc: usize = 0;
    const vis0 = firstVisible();
    var li = vis0;
    while (li <= lastLine()) : (li += 1) {
        const b = modelLine(li);
        const nsub = wrapRows(b.len);
        if (dr < acc + nsub) {
            const sub = dr - acc;
            const off = @min(sub * cols + col, b.len);
            return .{ .line = li, .off = off };
        }
        acc += nsub;
    }
    // Past the end: the end of the last line.
    return endPos();
}

/// Map a surface-local pixel (x, y) to a model position.
fn posAt(x: usize, y: usize) Pos {
    if (cols == 0 or rows == 0) return endPos();
    const relx = if (x >= gox) x - gox else 0;
    const rely = if (y >= goy) y - goy else 0;
    var col = relx / cellw;
    if (col >= cols) col = cols - 1;
    var vr = rely / cellh;
    if (vr >= rows) vr = rows - 1;
    return drColToPos(last_top + vr, col);
}

// -------------------------------------------------------------- geometry

/// Recompute the columns and rows for the current grid rectangle.
fn fitGrid() void {
    cols = if (cellw > 0) grid_w / cellw else 0;
    rows = if (cellh > 0) grid_h / cellh else 0;
}

var disp: u64 = 0;
var surface: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, role: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    disp = setup.cap(.display);
    if (disp == 0) {
        _ = usys.warn(log_h, "term: no display channel");
        usys.exit(169);
    }
    if (setup.has(.font)) font_chan = setup.cap(.font);
    if (setup.has(.clip)) clip_chan = setup.cap(.clip);

    // Mode 2: a WINDOWED terminal — a desktop window (shared frame chrome)
    // serving a shell, launched from the dock. Modes 0/1 are the console
    // seat: a full-scanout surface term owns directly.
    if (role & 0xff == 2) windowedMain(log_h, chan_h);

    const cs = switch (usys.callTypedCap(shared.GpuReq, shared.GpuResp, disp, .{ .create_surface = .{ .xy = 0, .wh = 0 } }, 0)) {
        .ok => |ok| ok,
        .err => usys.exit(180),
    };
    surface = switch (cs.rep) {
        .created => |c| c.surface,
        else => usys.exit(181),
    };
    pxw = shared.unpackHi(cs.rep.created.wh);
    pxh = shared.unpackLo(cs.rep.created.wh);
    if (cs.cap == 0) usys.exit(182);
    const m = usys.shmMap(cs.cap);
    if (m.err != .ok) usys.exit(183);
    px = @ptrFromInt(m.data[0]);
    stride = pxw;
    fontReady(); // sets cellw/cellh (mono metrics) + font_ok; else the 8x16 bitmap
    // The grid fills the whole surface in the console seat.
    gox = 0;
    goy = 0;
    grid_w = pxw;
    grid_h = pxh;
    fitGrid();
    clearRect();

    // Mode 1: the demo (render + hold for a screendump, then end the boot).
    // Mode 0: serve the console — a client writes bytes we render and reads
    // keystrokes we fetch from the compositor (the seat).
    if (role & 0xff == 1) demo(log_h) else serveConsole(log_h, chan_h, false);
}

fn demo(log_h: u64) noreturn {
    _ = usys.log(log_h, "term: rendering");
    writeText("moss graphical console\n");
    // Enough lines to scroll past the bottom whatever the scanout height,
    // so the cursor always ends on the last row (where the drill checks).
    var i: usize = 0;
    var line: [8]u8 = undefined;
    const n_lines = rows + 6;
    while (i < n_lines) : (i += 1) {
        line = .{ 'r', 'o', 'w', ' ', '0' + @as(u8, @intCast((i / 10) % 10)), '0' + @as(u8, @intCast(i % 10)), '\n', 0 };
        writeText(line[0..7]);
    }
    render();
    if (!commit(pxw, pxh)) usys.exit(184);
    _ = usys.log(log_h, "term: rendered");
    usys.sleepMs(4000);
    usys.exit(0);
}

/// The keyboard, from the compositor: kind 0 is a keystroke to the focused
/// surface. Returns {kind, ch}; kind 0xff on channel error.
const Raw = struct { kind: u64, ch: u8 };
fn nextRaw() Raw {
    return switch (usys.callTyped(shared.GpuReq, shared.GpuResp, disp, .next_input, 0)) {
        .ok => |rep| switch (rep) {
            .input => |x| .{ .kind = x.kind, .ch = @intCast(x.arg & 0xff) },
            else => .{ .kind = 0xff, .ch = 0 },
        },
        .err => .{ .kind = 0xff, .ch = 0 },
    };
}

// The GUI must keep pumping even while the shell is busy or has exited.
// A reader relays raw compositor events; the main thread alone owns the
// frame, rendering, selection and console state. A one-event mailbox with
// acknowledgement preserves pointer transitions without a spinning reader.
var input_bell: u64 = 0;
var input_ack: u64 = 0;
var input_ready = std.atomic.Value(bool).init(false);
var input_event: wf.Event = undefined;
var input_stack: [16384]u8 align(16) = undefined;
var key_queue: [4096]u8 = undefined;
var key_head: usize = 0;
var key_tail: usize = 0;

fn inputReader(channel: u64) callconv(.c) void {
    while (true) {
        input_event = switch (usys.callTyped(shared.GpuReq, shared.GpuResp, channel, .next_input, 0)) {
            .ok => |rep| switch (rep) {
                .input => |v| .{ .kind = v.kind, .surface = v.surface, .ch = @intCast(v.arg & 0xff), .x = if (v.kind == 7) shared.unpackHi(v.arg) else shared.ptrX(v.arg), .y = if (v.kind == 7) shared.unpackLo(v.arg) else shared.ptrY(v.arg), .btn = shared.ptrBtn(v.arg) },
                else => .{ .kind = 255 },
            },
            .err => .{ .kind = 255 },
        };
        input_ready.store(true, .release);
        _ = usys.notifySignal(input_bell, 1);
        _ = usys.notifyWait(input_ack);
    }
}

fn queueKey(ch: u8) void {
    if (key_tail -% key_head == key_queue.len) return;
    key_queue[key_tail % key_queue.len] = ch;
    key_tail +%= 1;
}

fn pumpWindow(log_h: u64) void {
    if (!input_ready.load(.acquire)) return;
    const ev = input_event;
    input_ready.store(false, .release);
    _ = usys.notifySignal(input_ack, 1);
    switch (ev.kind) {
        0 => {
            if (menuKey(ev.ch, log_h)) return;
            if (ev.ch == pg_up) return scrollBy(true, log_h);
            if (ev.ch == pg_dn) return scrollBy(false, log_h);
            if (scroll_off != 0) {
                scroll_off = 0;
                render();
                push();
            }
            if (console_keys.feed(ev.ch, false)) |first| {
                const needed = 1 + console_keys.pending.len;
                if (key_queue.len - (key_tail -% key_head) >= needed) {
                    queueKey(first);
                    while (console_keys.pop()) |ch| queueKey(ch);
                    dropping = false;
                } else {
                    noteDropped(log_h, needed);
                    console_keys.pending = ""; // never enqueue half a VT sequence
                }
            }
        },
        1 => routePointer(ev, log_h),
        3 => {
            wf.surface_visible = true;
            repaintWin();
        },
        7 => {
            // The output changed under us: pending pointer events were
            // discarded by the compositor, so a gesture in flight is over.
            resetGestures();
            if (!wf.outputChanged(ev, "Terminal", !wf.surface_visible)) {
                _ = usys.warn(log_h, "term: output resize failed; keeping the window");
                repaintWin();
            } else onResized(log_h);
        },
        4 => if (wf.focusIsOurs(ev.surface)) {
            const was = wf.win_focused;
            wf.win_focused = ev.ch != 0;
            if (!wf.win_focused) resetGestures();
            // What the shell's question (`ConsReq.focused`) will be told.
            if (was != wf.win_focused) _ = usys.log(log_h, if (wf.win_focused) "term: window focused" else "term: window not focused");
            repaintWin();
        },
        255 => usys.exit(0),
        else => {},
    }
    drainPaste();
}

/// Room a paste in progress leaves in the key ring, so a typed key (or a
/// whole VT sequence) still gets in while a large paste drains: the
/// paste waits for the shell, the user's keystroke must not.
const typed_headroom: usize = 32;
fn drainPaste() void {
    while (paste_pos < paste_len and key_tail -% key_head + typed_headroom < key_queue.len) : (paste_pos += 1) {
        queueKey(paste_buf[paste_pos]);
    }
}

/// Keys the ring could not take, counted, and said once per burst rather
/// than silently: a dropped key is a bug report waiting to happen.
var dropped_keys: usize = 0;
var dropping = false;
fn noteDropped(log_h: u64, n: usize) void {
    dropped_keys += n;
    if (dropping) return;
    dropping = true;
    var l: [64]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&l, "term: input dropped ({d} bytes so far); the ring is full", .{dropped_keys}) catch "term: input dropped");
}

/// A shell's console over a surface. `windowed_mode` selects how input is
/// pumped (the raw surface vs the frame) and how output is committed. The
/// client (a shell) sees exactly the ConsReq interface the virtio-console
/// driver gives, so it runs here unchanged.
fn serveConsole(log_h: u64, chan_h: u64, windowed_mode: bool) noreturn {
    var out_va: u64 = 0; // the client's console buffer (write source / read sink)
    var out_len: u64 = 0;
    // A parked read: its caller's token, answered when a key arrives.
    // Every reply below goes by token, never token 0 — token 0 means "the
    // oldest pending caller", and while a read is parked that IS the
    // parked read, so a second caller's reply (a write, a refused read)
    // would land on the shell and the real caller would hang. gpusvc paid
    // for this rule first; the terminal serves the same shape.
    var pending_read: u64 = 0;
    _ = usys.log(log_h, "term: console up");
    while (true) {
        if (windowed_mode) {
            if (dirty and usys.nowMs() -% last_frame_ms >= frame_ms) drawPending();
            drainPaste();
            pumpWindow(log_h);
            if (pending_read != 0 and key_head != key_tail) {
                const dst: [*]volatile u8 = @ptrFromInt(out_va);
                dst[0] = key_queue[key_head % key_queue.len];
                key_head +%= 1;
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = 1 } }, 0, pending_read);
                pending_read = 0;
            }
        }
        const r = usys.recvMsg(chan_h);
        if (windowed_mode and r.err == .interrupted) {
            _ = usys.notifyWait(input_bell);
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) continue;
        const req = shared.decodeMsg(shared.ConsReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 1 } }, 0, r.token);
            continue;
        };
        switch (req) {
            .setup => {
                if (r.cap != 0) {
                    const cm = usys.shmMap(r.cap);
                    if (cm.err == .ok) {
                        if (out_va != 0) _ = usys.shmUnmap(out_va);
                        out_va = cm.data[0];
                        out_len = cm.data[1] * 4096;
                    }
                    _ = usys.capDrop(r.cap);
                }
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .ok, 0, r.token);
            },
            .write => |w| {
                if (out_va == 0 or w.len > out_len) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 2 } }, 0, r.token);
                    continue;
                }
                const src: [*]const u8 = @ptrFromInt(out_va);
                tallyWrite(w.len);
                writeText(src[0..w.len]);
                outputArrived();
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = w.len } }, 0, r.token);
            },
            // The window is the shell's as much as this caller's: it stays.
            .done => _ = usys.replyTypedTo(shared.ConsResp, chan_h, .ok, 0, r.token),
            // The terminal shows no log of its own: no times to write.
            .zone => {
                if (r.cap != 0) _ = usys.capDrop(r.cap);
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 4 } }, 0, r.token);
            },
            // Whether the person is looking at this window: the shell
            // asks when a long command ends, to post a notice only if
            // not. A fact about this console's own window, told to the
            // one client that already writes to it. The full-screen
            // seat has no window to be focused or not: refused.
            .focused => {
                if (!windowed_mode) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = @intFromBool(wf.win_focused) } }, 0, r.token);
            },
            .take => |q| {
                if (dirty and usys.nowMs() -% last_frame_ms >= frame_ms) drawPending();
                // What is typed, without waiting: a window's keys only
                // (the full-screen console's come from a read that waits).
                if (!windowed_mode or out_va == 0 or out_len == 0 or q.max == 0) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                var n: u64 = 0;
                if (pending_read == 0 and key_head != key_tail) {
                    const dst: [*]volatile u8 = @ptrFromInt(out_va);
                    dst[0] = key_queue[key_head % key_queue.len];
                    key_head +%= 1;
                    n = 1;
                }
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = n } }, 0, r.token);
            },
            .read => |q| {
                // The client waits for a key: what it wrote is drawn now.
                drawPending();
                tallyEnd();
                // One keystroke, handed to the client's buffer. A shell
                // reads a character at a time, so one per read is its rhythm.
                if (out_va == 0 or out_len == 0 or q.max == 0) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                if (windowed_mode) {
                    if (pending_read != 0) {
                        _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0, r.token);
                    } else pending_read = r.token;
                    continue;
                }
                const ch = consoleKey(log_h);
                const dst: [*]volatile u8 = @ptrFromInt(out_va);
                var n: u64 = 0;
                if (ch != 0 and out_len >= 1) {
                    dst[0] = ch;
                    n = 1;
                }
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = n } }, 0, r.token);
            },
        }
    }
}

var console_keys: shared.keyboard.ConsoleKeys = .{};

/// Translate navigation into VT sequences for the full-screen console.
fn consoleKey(log_h: u64) u8 {
    if (console_keys.pop()) |ch| return ch;
    while (true) {
        const ch = readSeatKey(log_h);
        if (ch == 0) return 0;
        if (console_keys.feed(ch, false)) |byte| return byte;
    }
}

/// Block for one keystroke on the full-screen seat, intercepting the
/// scrollback keys (page up/down) and ignoring non-key events. Snaps the
/// view back to the bottom when a real key is typed. 0 on channel error.
fn readSeatKey(log_h: u64) u8 {
    while (true) {
        const e = nextRaw();
        if (e.kind == 0xff) return 0;
        if (e.kind != 0) continue; // pointer / tick / restore: not a keystroke
        if (e.ch == pg_up) {
            scrollBy(true, log_h);
            continue;
        }
        if (e.ch == pg_dn) {
            scrollBy(false, log_h);
            continue;
        }
        if (scroll_off != 0) {
            scroll_off = 0;
            render();
            push();
        }
        return e.ch;
    }
}

/// The window to the compositor, counted.
fn winCommit() void {
    tally.frames += 1;
    tally.damage_px += pxw * pxh;
    _ = wf.commitSurface();
}

/// Part of the full-screen surface to the compositor: the rows painted.
fn commitRect(x: usize, y: usize, w: usize, h: usize) bool {
    return switch (usys.callTyped(shared.GpuReq, shared.GpuResp, disp, .{ .commit = .{
        .surface = surface,
        .xy = shared.packPair(@intCast(x), @intCast(y)),
        .wh = shared.packPair(@intCast(w), @intCast(h)),
    } }, 0)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
}

fn commit(w: usize, h: usize) bool {
    tally.frames += 1;
    tally.damage_px += w * h;
    return switch (usys.callTyped(shared.GpuReq, shared.GpuResp, disp, .{ .commit = .{
        .surface = surface,
        .xy = shared.packPair(0, 0),
        .wh = shared.packPair(@intCast(w), @intCast(h)),
    } }, 0)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
}

// ------------------------------------------- windowed terminal (desktop)
//
// A desktop terminal: term inside the shared window frame (`wf`), with a
// full `msh` behind it. The frame owns the titlebar / dragging / snapping /
// close; term draws the glyph grid into the frame's content area and serves
// the same ConsReq the console seat does. Launched from the dock.

/// Fit the grid to the frame's content area (below the titlebar).
fn layoutGrid() void {
    forgetShown();
    const cr = wf.contentRect();
    gox = cr.x;
    goy = cr.y;
    grid_w = cr.w;
    grid_h = cr.h;
    fitGrid();
}

/// The traffic-light dot centres in scanout coordinates — the same line the
/// mshl runtime logs, so a host (a drill) can click close/minimize/maximize.
fn logDots(log_h: u64) void {
    var l: [96]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "gui: dots close={d},{d} min={d},{d} max={d},{d}", .{
        wf.win_x + wf.dots_cx[0], wf.win_y + wf.dots_cy,
        wf.win_x + wf.dots_cx[1], wf.win_y + wf.dots_cy,
        wf.win_x + wf.dots_cx[2], wf.win_y + wf.dots_cy,
    }) catch "gui: dots");
}

/// The grid's cell geometry in SCANOUT coordinates, so a host (a drill) can
/// aim the pointer at a given cell to select or paste.
fn logGrid(log_h: u64) void {
    var l: [96]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "term: grid ox={d} oy={d} cw={d} ch={d} cols={d} rows={d}", .{
        wf.win_x + gox, wf.win_y + goy, cellw, cellh, cols, rows,
    }) catch "term: grid");
}

/// Repaint the titlebar + the grid and push the whole window.
fn repaintWin() void {
    forgetShown();
    wf.drawChrome("Terminal");
    render();
    damage_all = false;
    dirty = false;
    winCommit();
}

fn windowedMain(log_h: u64, chan_h: u64) noreturn {
    windowed = true;
    said_log = log_h;
    wf.setup(disp, log_h, "", font_chan);
    // The frame and grid are independent font clients. Registering the frame
    // is not enough: attach its atlas/metrics before chrome establishes the
    // title height used by the terminal grid.
    wf.fontReady();
    _ = wf.refreshAppearance();
    wf.useOrdinaryChannel(); // a badged compositor channel, like any window
    wf.win_w = 760;
    wf.win_h = 520;
    wf.win_x = (wf.scanout_w - wf.win_w) / 2;
    wf.win_y = (wf.scanout_h - wf.win_h) / 2;
    if (!wf.openSurface(true)) usys.exit(185);
    // Named, as every window is: the dock finds a running app's window by
    // its title (a pill click raises it) and Alt-Tab switches only to
    // named windows. Untitled, a click on the Terminal's pill launched it
    // again, which raised nothing (2026-12-10).
    wf.setSurfaceTitle("Terminal");
    px = wf.px;
    stride = wf.win_w;
    pxw = wf.win_w;
    pxh = wf.win_h;
    fontReady(); // term's own mono font (the frame's title font is separate)
    var font_log: [80]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&font_log, "term: fonts frame={} grid={}", .{ wf.fontOk(), font_ok }) catch "term: font status");
    // drawChrome sets title_h, which contentRect() (hence layoutGrid's grid
    // origin) depends on — so paint the titlebar BEFORE laying out the grid,
    // or the grid starts at y=0 and overwrites the titlebar.
    setupClip(); // the clipboard service, for copy/paste
    wf.drawChrome("Terminal");
    layoutGrid();
    render();
    if (!wf.commitSurface()) usys.exit(186);
    logDots(log_h);
    logGrid(log_h);
    _ = usys.log(log_h, "gui: ready");
    const bell = usys.notifyCreate();
    const ack = usys.notifyCreate();
    if (bell.err != .ok or ack.err != .ok) usys.exit(187);
    input_bell = bell.data[0];
    input_ack = ack.data[0];
    if (usys.notifyBind(input_bell) != .ok) usys.exit(187);
    if (usys.threadCreate(inputReader, wf.chan, &input_stack) != .ok) usys.exit(187);
    serveConsole(log_h, chan_h, true);
}

// Pointer gesture ownership: a left-drag that starts in the titlebar drives
// the frame (move / snap / dots); one that starts in the content drives a
// text selection. A gesture keeps its owner until the button is released,
// so dragging a selection up over the titlebar does not turn into a move.
var ptr_left = false;
var frame_gesture = false;
var content_gesture = false;
var prev_mid = false;
/// Forget a press in flight: after an output change or a focus loss no
/// release will arrive, and the next press must route afresh.
fn resetGestures() void {
    ptr_left = false;
    frame_gesture = false;
    content_gesture = false;
    prev_mid = false;
}

/// The frame recreated the surface at a new size: re-point at its buffer,
/// refit the grid, REFLOW (re-render the model at the new width) and repaint.
fn onResized(log_h: u64) void {
    px = wf.px;
    stride = wf.win_w;
    pxw = wf.win_w;
    pxh = wf.win_h;
    layoutGrid();
    repaintWin();
    logDots(log_h); // the dots moved with the window
    logGrid(log_h); // and so did the grid cells
    var l: [56]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "term: reflow cols={d} rows={d}", .{ cols, rows }) catch "term: reflow");
}

/// A pointer event in the content area: a left drag selects text (releasing
/// copies it), a middle click pastes the clipboard.
fn onContent(ev: wf.Event, log_h: u64, press: bool, left: bool) void {
    const mid = ev.btn & 4 != 0;
    if (mid and !prev_mid) pasteFromClip(log_h);
    prev_mid = mid;
    if (press) {
        sel_a = posAt(ev.x, ev.y);
        sel_b = sel_a;
        sel_on = true;
        render();
        push();
    } else if (left) { // dragging
        sel_b = posAt(ev.x, ev.y);
        render();
        push();
    } else if (content_gesture) { // release
        sel_b = posAt(ev.x, ev.y);
        const n = copySelection();
        render();
        push();
        var l: [40]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "term: copied {d} bytes", .{n}) catch "term: copied");
    }
}

fn routePointer(ev: wf.Event, log_h: u64) void {
    // The wheel moves the view three rows a step, toward what was
    // said earlier when it turns away from the user.
    const wheel = shared.ptrWheel(ev.btn);
    if (wheel != 0) {
        const by: usize = @as(usize, @abs(wheel)) * 3;
        if (wheel > 0) scroll_off += by else scroll_off -= @min(by, scroll_off);
        render();
        push();
        return;
    }
    const left = ev.btn & 1 != 0;
    const press = left and !ptr_left;
    const in_title = ev.y < wf.title_h;
    ptr_left = left;
    if (press and in_title and !content_gesture) {
        frame_gesture = true;
    } else if (press and !in_title and !frame_gesture) {
        content_gesture = true;
    }
    if (content_gesture) {
        onContent(ev, log_h, press, left);
        if (!left) content_gesture = false;
    } else if (frame_gesture or in_title) {
        switch (wf.onPointer(ev, "Terminal")) {
            .close => {
                _ = usys.log(log_h, "term: window closed");
                usys.exit(0);
            },
            .resize_failed => {
                _ = usys.warn(log_h, "term: resize failed; keeping the window");
                repaintWin();
            },
            .resized => onResized(log_h),
            else => {}, // none / moved / minimized — keep pumping
        }
        if (!left) frame_gesture = false;
    } else {
        onContent(ev, log_h, false, false); // middle-click paste / hover
    }
}
