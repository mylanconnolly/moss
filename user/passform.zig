//! A console that is a form: what the system volume's key service asks,
//! on a screen, on the trusted path.
//!
//! The key service (user/unlock.zig) asks for the volume's passphrase
//! on every console it is given, and a console is a protocol: text is
//! written to it and a line comes back. On a serial line that is all
//! there is to it. On a screen it was a terminal window, which anything
//! could have drawn, and which stayed open when the asking was over.
//! This is the screen's console instead: the last thing written with no
//! line end is the question, shown beside a field that paints dots; the
//! lines written before it are what the service had to say (the
//! passphrase was wrong; there is no volume yet); Enter sends the field
//! back as a typed line. The window is a trusted surface, as the login
//! form is: its keys reach nobody else, and nothing without the boot's
//! token can put one up.
//!
//! It holds a display, a font and the token, and nothing of the volume:
//! the passphrase passes through to the one channel it serves and is
//! wiped behind. It owns no device. When the service says it is done
//! (`ConsReq.done`) the window comes down and the program ends.
//!
//! Two threads, as the terminal has: one waits on the compositor for
//! input and hands each event over; the first serves the channel and
//! owns everything drawn. A reader's `read` is held by its token until
//! a line is ready; `take` answers at once.

const std = @import("std");
const shared = @import("shared");
const ui = @import("mosslib").ui;
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const wf = @import("windowframe.zig");
const widgets = @import("widgets.zig");

comptime {
    asm (usys.imageHeader("passform"));
}
pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var glog: u64 = 0;

// ------------------------------------------------------- what was written

const text_cap = 160;
const Line = struct { buf: [text_cap]u8 = undefined, len: usize = 0 };
/// The two lines said last, oldest first, and the line being written:
/// with no line end yet, that one is the question.
var said: [2]Line = .{ .{}, .{} };
var asking: Line = .{};
/// A line was sent and no question has come since: the service is at
/// work (stretching a passphrase takes seconds).
var busy = false;

fn wrote(text: []const u8) void {
    for (text) |ch| switch (ch) {
        '\r' => {},
        '\n' => {
            if (asking.len != 0) {
                said[0] = said[1];
                said[1] = asking;
            }
            asking.len = 0;
        },
        else => if (ch >= 0x20 and asking.len < text_cap) {
            asking.buf[asking.len] = ch;
            asking.len += 1;
        },
    };
    if (asking.len != 0) busy = false;
}

// ------------------------------------------------------------- the line

var edit: ui.text.Editor = .{};
/// The line on its way to the reader, with its line end.
var out: [ui.text.Editor.capacity + 1]u8 = undefined;
var out_len: usize = 0;
var out_at: usize = 0;

fn send() void {
    if (busy or asking.len == 0 or out_len != 0) return;
    @memcpy(out[0..edit.len], edit.buf[0..edit.len]);
    out[edit.len] = '\r';
    out_len = edit.len + 1;
    out_at = 0;
    // Nothing of it stays in the field, or in what the field keeps
    // for a yank.
    @memset(std.mem.asBytes(&edit), 0);
    edit = .{};
    busy = true;
    // The question is answered: the line end that follows it is not
    // something the service said.
    asking.len = 0;
}

/// Up to `max` bytes of the line into the reader's buffer.
fn give(dst: [*]volatile u8, max: usize) usize {
    const n = @min(max, out_len - out_at);
    for (0..n) |i| dst[i] = out[out_at + i];
    out_at += n;
    if (out_at == out_len) {
        @memset(&out, 0);
        out_len = 0;
        out_at = 0;
    }
    return n;
}

// ------------------------------------------------------------ the window

var open = false;
var field_rect: wf.Rect = undefined;
var button_rect: wf.Rect = undefined;
const title = "moss";

fn draw() void {
    _ = wf.refreshAppearance();
    wf.clipReset();
    wf.fillAll(wf.pal.bg);
    wf.drawChrome(title);
    const area = wf.contentRect();
    const gap: usize = 16;
    const line = wf.lineOf(wf.R_UI);
    const h = line + 20;
    const x = area.x + 2 * gap;
    const w = area.w -| (4 * gap);
    var y = area.y + 2 * gap;
    wf.drawStrTrunc(x, y, wf.R_UI, "The system volume", w, wf.pal.text, wf.pal.bg);
    y += line + gap;
    for (said) |s| {
        if (s.len == 0) continue;
        wf.drawStrTrunc(x, y, wf.R_UI, s.buf[0..s.len], w, wf.pal.text_muted, wf.pal.bg);
        y += line + 6;
    }
    y += gap;
    const question = std.mem.trimEnd(u8, asking.buf[0..asking.len], ": ");
    wf.drawStrTrunc(x, y, wf.R_UI, if (busy) "One moment." else question, w, wf.pal.text, wf.pal.bg);
    y += line + 8;
    field_rect = .{ .x = x, .y = y, .w = w, .h = h };
    ui.paint.field(wf.brush(), field_rect, &edit, .{ .focused = !busy, .secret = true });
    y += h + gap;
    const bw = @min(w, wf.strW(wf.R_UI, "Continue") + 48);
    button_rect = .{ .x = x + w - bw, .y = y, .w = bw, .h = h };
    widgets.Button.draw(button_rect, "Continue", "", false, true, busy or asking.len == 0);
    _ = wf.commitSurface();
}

/// The window, when there is first something to ask. False: the
/// compositor will not make this a trusted surface, and a passphrase is
/// not asked for on any other kind.
fn show() bool {
    if (open) return true;
    wf.fontReady();
    if (!wf.attachTrusted()) return false;
    wf.win_trusted = true;
    wf.win_focused = true;
    wf.maximized = false;
    wf.win_w = @min(620, wf.scanout_w);
    wf.win_h = @min(360, wf.scanout_h);
    wf.win_x = (wf.scanout_w - wf.win_w) / 2;
    wf.win_y = (wf.scanout_h - wf.win_h) / 2;
    if (!wf.openSurface(false)) return false;
    wf.setSurfaceTitle(title);
    open = true;
    if (usys.threadCreate(inputReader, 0, &input_stack) != .ok) usys.exit(187);
    return true;
}

// ------------------------------------------------------------- the input

var input_bell: u64 = 0;
var input_ack: u64 = 0;
var input_ready = std.atomic.Value(bool).init(false);
var input_event: ?wf.Event = null;
var input_stack: [16384]u8 align(16) = undefined;

fn inputReader(_: u64) callconv(.c) void {
    while (true) {
        input_event = wf.nextInput();
        input_ready.store(true, .release);
        _ = usys.notifySignal(input_bell, 1);
        _ = usys.notifyWait(input_ack);
    }
}

fn pump() void {
    if (!input_ready.load(.acquire)) return;
    const taken = input_event;
    input_ready.store(false, .release);
    _ = usys.notifySignal(input_ack, 1);
    const ev = taken orelse usys.exit(0); // the compositor is gone
    switch (ev.kind) {
        0 => switch (ev.ch) {
            13, 10 => send(),
            else => if (!busy) {
                if (widgets.textCommand(ev.ch, ev.cp)) |cmd| edit.apply(cmd);
            },
        },
        1 => switch (wf.onPointer(ev, title)) {
            .content => |pos| {
                if (widgets.contains(button_rect, pos.x, pos.y)) send();
            },
            else => {},
        },
        4 => if (wf.focusIsOurs(ev.surface)) {
            wf.win_focused = ev.ch != 0;
        },
        3 => wf.setSurfaceVisible(true),
        7 => _ = wf.outputChanged(ev, title, false),
        255 => usys.exit(0),
        else => {},
    }
    draw();
}

// ------------------------------------------------------------- serving

export fn umain(log_h: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    _ = arg;
    glog = log_h;
    var setup = boot.take(chan_h);
    wf.setup(setup.cap(.display), log_h, setup.secret(), setup.cap(.font));
    setup.wipeSecret();
    const bell = usys.notifyCreate();
    const ack = usys.notifyCreate();
    if (bell.err != .ok or ack.err != .ok) usys.exit(187);
    input_bell = bell.data[0];
    input_ack = ack.data[0];
    if (usys.notifyBind(input_bell) != .ok) usys.exit(187);

    var buf_va: u64 = 0;
    var buf_len: u64 = 0;
    // A `read` held open: answered by its token when a line is ready.
    var waiting: ?struct { token: u64, max: u64 } = null;
    var asked: usize = 0;
    while (true) {
        if (open) pump();
        if (waiting) |w| if (out_at != out_len) {
            const n = give(@ptrFromInt(buf_va), @intCast(@min(w.max, buf_len)));
            waiting = null;
            _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = n } }, 0, w.token);
        };
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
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
                    const m = usys.shmMap(r.cap);
                    if (m.err == .ok) {
                        if (buf_va != 0) _ = usys.shmUnmap(buf_va);
                        buf_va = m.data[0];
                        buf_len = m.data[1] * 4096;
                    }
                    _ = usys.capDrop(r.cap);
                }
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .ok, 0, r.token);
            },
            .write => |w| {
                if (buf_va == 0 or w.len > buf_len) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 2 } }, 0, r.token);
                    continue;
                }
                const src: [*]const u8 = @ptrFromInt(buf_va);
                const was = asking.len;
                wrote(src[0..w.len]);
                if (!show()) {
                    _ = usys.warn(glog, "passform: the compositor refused a trusted surface; the passphrase is not asked for on this screen");
                    usys.exit(188);
                }
                draw();
                // Each question, once it is up: a drill's cue to type.
                if (was == 0 and asking.len != 0) {
                    asked += 1;
                    var l: [48]u8 = undefined;
                    _ = usys.log(glog, std.fmt.bufPrint(&l, "passform: asking {d}", .{asked}) catch "passform: asking");
                }
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = w.len } }, 0, r.token);
            },
            .take => |q| {
                if (buf_va == 0 or q.max == 0 or waiting != null) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                const n = give(@ptrFromInt(buf_va), @intCast(@min(q.max, buf_len)));
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .n = .{ .n = n } }, 0, r.token);
            },
            .read => |q| {
                if (buf_va == 0 or q.max == 0 or waiting != null) {
                    _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                waiting = .{ .token = r.token, .max = q.max };
            },
            // The passphrase form is not a window anyone runs commands in.
            .focused => _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 4 } }, 0, r.token),
            // No log is written here.
            .zone => {
                if (r.cap != 0) _ = usys.capDrop(r.cap);
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 4 } }, 0, r.token);
            },
            .done => {
                _ = usys.replyTypedTo(shared.ConsResp, chan_h, .ok, 0, r.token);
                @memset(std.mem.asBytes(&edit), 0);
                @memset(&out, 0);
                if (open) wf.closeSurface();
                _ = usys.log(glog, "passform: done; the form is down");
                usys.exit(0);
            },
        }
    }
}
