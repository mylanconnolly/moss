//! The desktop's dock: a resident strip along the bottom edge whose pills
//! launch the session's applications and restore their windows, with a
//! running dot polled from init. A `gui { dock: true }` app in mshl runs
//! here. Split out of guicmds.zig, which keeps the window runtime, the
//! widget painters and the input loop.
const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mshl = @import("mosslib").mshl;
const ui = @import("mosslib").ui;
const wf = @import("windowframe.zig");
const core = @import("guicmds.zig");
const R_UI = core.R_UI;
const Value = core.Value;
const declareStrut = core.declareStrut;
const fillAll = core.fillAll;
const fillDot = core.fillDot;
const fillRect = core.fillRect;
const iconLabelWidth = core.iconLabelWidth;
const isDone = core.isDone;
const pal = core.pal;
const strField = core.strField;

/// The dock's geometry, the one place it is derived: a pill is a toolkit
/// button (`controlHeight`), the dock pads it top and bottom and wears a
/// rule against the desktop. `settledWorkArea` asks here.
pub const dock_vpad = 8;
pub fn pillHeight() usize {
    return ui.paint.controlHeight(wf.brush());
}
pub fn dockHeight() usize {
    return pillHeight() + 2 * dock_vpad + pal.border_w;
}

// ----------------------------------------------------------- the dock

const dock_hpad = 16;
const dock_gap = 10;

const DockHit = struct { unit: []const u8, title: []const u8, running: bool = false, bx: usize, bw: usize };
var dock_items: [12]DockHit = undefined;
var dock_nitems: usize = 0;
/// The palette changed at the last tick and the dock has not yet said
/// it repainted in it.
var appearance_changed = false;
var dock_running_known = false; // false until the first render logs a baseline

/// Draw the dock — a resident bottom bar of app buttons (rounded pills),
/// laid out centred across the width. An item is
/// `{ title, unit, running? }`; a running app gets the primary fill and a
/// dot below it. Each pill's hit box is recorded for the click router.
fn renderDock(tree: Value) void {
    dock_nitems = 0;
    fillAll(pal.surface);
    fillRect(0, 0, wf.win_w, pal.border_w, pal.border); // the rule against the desktop
    if (tree != .record) return;
    const items: []const Value = if (tree.record.get("items")) |iv| (if (iv == .list) iv.list else &.{}) else &.{};
    var total: usize = 0;
    var n: usize = 0;
    for (items) |item| {
        if (item != .record) continue;
        total += iconLabelWidth(item.record, "title") + 2 * dock_hpad;
        n += 1;
    }
    const natural_width = total;
    const gaps = (n -| 1) * dock_gap;
    const available = wf.win_w -| (2 * dock_gap + gaps);
    const fitted = @min(natural_width, available);
    total = fitted + gaps;
    var before: usize = 0;
    const pill_h = pillHeight();
    const py = if (wf.win_h > pill_h) (wf.win_h - pill_h) / 2 else 0;
    var x: usize = if (wf.win_w > total) (wf.win_w - total) / 2 else dock_gap;
    for (items) |item| {
        if (item != .record) continue;
        const r = item.record;
        const title = strField(r, "title");
        const unit = strField(r, "unit");
        const running = core.boolField(r, "running", false);
        const natural = iconLabelWidth(r, "title") + 2 * dock_hpad;
        const w = ui.flow.trackWidth(fitted, natural_width, before, natural);
        before += natural;
        // A pill is the toolkit's button in its pill style — the same
        // painter as every window's buttons, so the dock wears the theme
        // the windows do; a running app's pill takes the primary fill.
        ui.paint.button(wf.brush(), .{ .x = x, .y = py, .w = w, .h = pill_h }, strField(r, "title"), ui.icons.parse(strField(r, "icon")), .{ .primary = running, .pill = true });
        if (running and wf.win_h > 4) fillDot(x + w / 2, wf.win_h - 4, 2, pal.primary);
        if (dock_nitems == dock_items.len) core.warnLimit("dock pills", dock_items.len, unit);
        if (dock_nitems < dock_items.len) {
            // Log a pill's running state only when it flips (never the
            // first render's baseline), so a launch lights the dot and an
            // exit clears it observably (the view reads `apps` each tick,
            // whose running flag is init's live reading) without spamming
            // every tick.
            if (dock_running_known and dock_items[dock_nitems].running != running) {
                var rb: [64]u8 = undefined;
                _ = usys.log(core.log_h, std.fmt.bufPrint(&rb, "dock: running {s}={}", .{ unit, running }) catch "dock: running");
            }
            dock_items[dock_nitems] = .{ .unit = unit, .title = if (strField(r, "window").len > 0) strField(r, "window") else title, .running = running, .bx = x, .bw = w };
            dock_nitems += 1;
        }
        x += w + dock_gap;
    }
    dock_running_known = true;
}

/// The dock item under a click (surface-local x), or null.
fn dockItemAt(lx: usize) ?usize {
    for (dock_items[0..dock_nitems], 0..) |d, i| {
        if (lx >= d.bx and lx < d.bx + d.bw) return i;
    }
    return null;
}

/// The `{ item, unit, title }` event a dock click fires into `update`
/// (the app's update restores the window by `title` or launches `unit`).
fn mkDockEvent(it: *mshl.Interp, unit: []const u8, title: []const u8) mshl.Error!Value {
    const keys = try it.arena.alloc([]const u8, 3);
    keys[0] = "item";
    keys[1] = "unit";
    keys[2] = "title";
    const vals = try it.arena.alloc(Value, 3);
    vals[0] = .{ .str = try it.arena.dupe(u8, unit) };
    vals[1] = .{ .str = try it.arena.dupe(u8, unit) };
    vals[2] = .{ .str = try it.arena.dupe(u8, title) };
    return .{ .record = .{ .keys = keys, .vals = vals } };
}

/// The resident dock loop (`gui { dock: true, ... }`): a bottom bar of app
/// buttons, pinned full-width, chrome-less — not a window. view(state)
/// returns `{ items: [ { title, unit, running? } ] }`; clicking a pill
/// fires update(state, { item, unit, title }), whose update restores the
/// app if it is already up (`restore-window $ev.title`) or launches it
/// otherwise (`launch $ev.unit` reaches init through this process's init
/// front channel). `done: true` ends it.
pub fn runDock(it: *mshl.Interp, view: Value, update: Value, init_state: Value, dismissible: bool) mshl.Error!Value {
    const old_rounded = wf.rounded;
    wf.rounded = false;
    defer wf.rounded = old_rounded;
    var epoch: @import("guieval.zig").Epoch = .{};
    try epoch.begin(it, .{ .list = &.{ view, update, init_state } });
    defer epoch.deinit();
    wf.fontReady();
    _ = wf.refreshAppearance();
    wf.useOrdinaryChannel();
    wf.win_w = wf.scanout_w;
    wf.win_h = dockHeight();
    wf.win_x = 0;
    wf.win_y = if (wf.scanout_h > wf.win_h) wf.scanout_h - wf.win_h else 0;
    wf.dragging = false;
    wf.ptr_down = false;
    if (!wf.openSurface(false)) return it.fail("gui: cannot open the dock surface", .{});
    declareStrut(shared.strut_bottom, wf.win_h);
    defer wf.closeSurface();

    var state = init_state;
    var tree = try it.callValue(view, &.{state}, null, null);
    var announced = false;
    var announced_n: usize = 0;
    var evaluated = true;
    while (true) {
        if (evaluated) {
            try epoch.checkpoint(&state, &tree);
            evaluated = false;
        }
        const output_changed = wf.refreshOutput();
        // Its height follows the palette too (the rule is `border_w`,
        // thicker at high contrast): a contrast change alone re-declares.
        if (wf.refreshFontMetrics() or output_changed or dockHeight() != wf.win_h) {
            // A new surface has no queue: a release queued for the old one
            // is gone with it, and a button believed held would ignore
            // every press after — the pill-click flake (2026-09-24).
            wf.ptr_down = false;
            wf.win_w = wf.scanout_w;
            wf.win_h = dockHeight();
            wf.win_y = wf.scanout_h - wf.win_h;
            if (!wf.replaceStrutSurface(core.output_control, shared.strut_bottom)) return it.fail("gui: cannot resize desktop chrome", .{});
            announced = false; // hit boxes moved with the new scale
        }
        renderDock(tree);
        if (!wf.commitSurface()) return it.fail("gui: dock commit failed", .{});
        // Said after the commit, so whoever waits for it (a drill about
        // to photograph the screen) sees the dock already in the new
        // palette: the dock follows an appearance change on its own
        // tick, up to a second after the rest of the desktop.
        if (appearance_changed) {
            appearance_changed = false;
            _ = usys.log(core.log_h, "dock: appearance applied");
        }
        // A pill came or went (an app not on the dock started or exited):
        // the centres moved, so they are announced again.
        if (dock_nitems != announced_n) announced = false;
        if (!announced) {
            announced_n = dock_nitems;
            var lb: [64]u8 = undefined;
            _ = usys.log(core.log_h, std.fmt.bufPrint(&lb, "dock: ready n={d}", .{dock_nitems}) catch "dock: ready n=0");
            // The click router needs each pill's centre; log them so a drill
            // can aim precisely (like the top bar's popup geometry).
            for (dock_items[0..dock_nitems], 0..) |d, i| {
                var ib: [64]u8 = undefined;
                _ = usys.log(core.log_h, std.fmt.bufPrint(&ib, "dock: item {d} cx={d} cy={d}", .{ i, d.bx + d.bw / 2, wf.win_y + wf.win_h / 2 }) catch "dock: item");
            }
            announced = true;
        }
        var fired: ?usize = null;
        var quit = false;
        input: while (true) {
            const ev = wf.nextInput() orelse return it.fail("gui: the display channel closed", .{});
            wf.frame_began = usys.cycles();
            if (ev.kind == 2 or ev.kind == 7) {
                // The appearance tick: the next render wears the new palette.
                if (wf.refreshAppearance()) appearance_changed = true;
                tree = try it.callValue(view, &.{state}, null, null); // tick refresh
                evaluated = true;
                break :input;
            }
            if (ev.kind == 1) {
                const down = ev.btn & 1 != 0;
                const press = down and !wf.ptr_down;
                wf.ptr_down = down;
                if (press and ev.surface == wf.surf) {
                    if (dockItemAt(ev.x)) |idx| {
                        fired = idx;
                        break :input;
                    }
                    // Between pills (the centres move as pills come and go).
                    var lb: [48]u8 = undefined;
                    _ = usys.log(core.log_h, std.fmt.bufPrint(&lb, "dock: press missed x={d}", .{ev.x}) catch "dock: press missed");
                }
                continue :input;
            }
            if (ev.kind == 0 and ev.ch == 27 and dismissible) { // only the standalone drill permits dismissal
                quit = true;
                break :input;
            }
        }
        if (quit) break;
        if (fired) |idx| {
            const unit = dock_items[idx].unit;
            var lb: [64]u8 = undefined;
            _ = usys.log(core.log_h, std.fmt.bufPrint(&lb, "dock: activate {s}", .{unit}) catch "dock: activate");
            const ev = try mkDockEvent(it, unit, dock_items[idx].title);
            state = try it.callValue(update, &.{ state, ev }, null, null);
            tree = try it.callValue(view, &.{state}, null, null);
            evaluated = true;
            if (isDone(state)) break;
        }
    }
    _ = usys.log(core.log_h, "dock: closed");
    return epoch.finish(state);
}
