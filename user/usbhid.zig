//! USB keyboards and mice: the driver of the human-interface class.
//!
//! It owns no hardware. A USB host controller's driver owns the
//! controller and every ring; this program is given, for each
//! controller, a channel held to the interfaces of class 3 of one
//! protocol and may start those, send them the class's own requests
//! and wait for their reports (`UsbReq`). Of a drive on the same
//! controller it can ask and touch nothing.
//!
//! One program, run twice: the keyboards' driver (`arg` 0) holds the
//! keyboard interfaces and the mice's (`arg` 2) the mouse ones, as
//! the virtio keyboard and tablet each have a driver of their own. So
//! the mice's driver cannot read what is typed, and each serves one
//! protocol to one reader.
//!
//! What it does with them. Every keyboard and mouse that can speak
//! the class's "boot" protocol (nearly all) is put in it, so the
//! reports have a fixed shape and the device's own description of
//! them need not be read. A keyboard's report is turned into the keys
//! that went down and came up (evdev codes, `lib/usb.zig`'s table) and
//! served as the virtio keyboard's driver serves them, to the seat's
//! keyboard service (`KbdReq`: `setup` with a buffer, then `read`);
//! what a key means, and that a held key repeats, is keysvc's. Its
//! `leds` lights every keyboard's lights (a SET_REPORT each). A
//! mouse's report says how far
//! it moved; the pointer protocol (`PtrReq`) is a position in
//! 0..32767 each way, so the position is kept here, moved by each
//! report and held inside the range.
//!
//! Threads: one for each controller, which waits in the controller's
//! driver for the next report and files it; the first, which serves
//! this program's own channel and holds a reader's `read` open (by
//! its token) until there is something for it. A report filed rings a
//! bell the first is bound to.
//!
//! A keyboard pulled out with keys held says they came up (its last
//! report against an empty one), so nothing stays held in keysvc.
//!
//! Not done: a device that speaks only its own report format (some
//! gaming mice, every touchpad and tablet).
//!
//! `arg` 3 is the mice's half as the drill runs it (profile `usbhid`):
//! QEMU's mouse on its controller, moved and clicked. The keyboards'
//! half is this program serving (`arg` 0) to keysvc in its drill mode.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const usb = @import("mosslib").usb;
const hid = usb.hid;

comptime {
    asm (usys.imageHeader("usbhid"));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(250);
}

var log_h: u64 = 0;
var bell: u64 = 0;

fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

// ------------------------------------------------- what is shared
//
// Filed by the controllers' threads, taken by the first: under one
// lock, held for a few instructions.

var lock_word: u32 = 0;
fn lock() void {
    while (@cmpxchgWeak(u32, &lock_word, 0, 1, .acquire, .monotonic) != null) usys.yield();
}
fn unlock() void {
    @atomicStore(u32, &lock_word, 0, .release);
}

/// Raw key events (`shared.kbdEvent`) not yet read.
var keys: [256]u32 = undefined;
var keys_head: usize = 0;
var keys_tail: usize = 0;

const Frame = struct { x: u32, y: u32, buttons: u32 };
var frames: [64]Frame = undefined;
var frames_head: usize = 0;
var frames_tail: usize = 0;
/// Where the pointer is, in the pointer protocol's range, and how far
/// one step of a mouse moves it: a screen 1920 wide is 17 of the
/// range a pixel, so a step is about a pixel there.
var at_x: i32 = 16384;
var at_y: i32 = 16384;
const step = 17;
var last_buttons: u32 = 0;
var before_buttons: ?u32 = null;

/// For the drill, and for whoever looks: what has been opened and seen.
var n_keyboards: u32 = 0;
var n_mice: u32 = 0;

/// Caller holds the lock.
fn fileKey(code: u16, down: bool, device: u8) void {
    const next = (keys_tail + 1) % keys.len;
    if (next == keys_head) return; // full: dropped
    keys[keys_tail] = shared.kbdEvent(code, down, device);
    keys_tail = next;
}
var first_key: [16]bool = @splat(false);

fn fileMouse(m: hid.Mouse) void {
    lock();
    defer unlock();
    at_x = std.math.clamp(at_x + @as(i32, m.dx) * step, 0, 32767);
    at_y = std.math.clamp(at_y + @as(i32, m.dy) * step, 0, 32767);
    // The wheel rides in the high byte of the buttons, as the virtio
    // pointer's driver sends it.
    const buttons: u32 = @as(u32, m.buttons) | @as(u32, @as(u8, @bitCast(m.wheel))) << 8;
    const f: Frame = .{ .x = @intCast(at_x), .y = @intCast(at_y), .buttons = buttons };
    // A move after a move with the same buttons replaces it; a press
    // or release, and the frame it happened at, is never replaced.
    if (frames_head != frames_tail) {
        const last = (frames_tail + frames.len - 1) % frames.len;
        if (shared.pointerCanCoalesce(before_buttons, frames[last].buttons, buttons)) {
            frames[last] = f;
            return;
        }
    }
    const next = (frames_tail + 1) % frames.len;
    if (next == frames_head) return; // full: dropped
    before_buttons = last_buttons;
    last_buttons = buttons;
    frames[frames_tail] = f;
    frames_tail = next;
}

// ------------------------------------------- a controller's thread

const Kind = enum { keyboard, mouse };
/// Which this program is the driver of.
var mine: Kind = .keyboard;
const Open = struct {
    id: u64 = 0,
    kind: Kind = .keyboard,
    live: bool = false,
    seen: bool = false,
    keyboard: hid.Keyboard = .{},
};

const Controller = struct {
    cap: u64 = 0,
    open: [8]Open = @splat(.{}),
    stack: [32 << 10]u8 align(16) = undefined,
};
var controllers: [2]Controller = .{ .{}, .{} };

fn ask(c: *Controller, req: shared.UsbReq) ?shared.UsbResp {
    return switch (usys.callTyped(shared.UsbReq, shared.UsbResp, c.cap, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

fn classRequest(c: *Controller, id: u64, setup: usb.Setup) void {
    // A device may refuse either request (a mouse need not have an
    // idle rate): it is asked and not waited on.
    _ = ask(c, .{ .control = .{ .id = id, .setup = @bitCast(setup.bytes()) } });
}

/// The interfaces of this class are not what they were: open what is
/// new and can speak the boot protocol, forget what has gone.
fn look(c: *Controller) void {
    for (&c.open) |*o| o.seen = false;
    var index: u64 = 0;
    while (index < 32) : (index += 1) {
        const i = switch (ask(c, .{ .iface = .{ .index = index } }) orelse break) {
            .iface => |x| x,
            else => break,
        };
        var known = false;
        for (&c.open) |*o| {
            if (o.live and o.id == i.id) {
                o.seen = true;
                known = true;
            }
        }
        if (known) continue;
        const subclass: u8 = @truncate(i.kind >> 8);
        const protocol: u8 = @truncate(i.kind);
        if (subclass != hid.subclass_boot or i.endpoint == 0) continue;
        const kind: Kind = switch (protocol) {
            hid.protocol_keyboard => .keyboard,
            hid.protocol_mouse => .mouse,
            else => continue,
        };
        if (kind != mine) continue;
        const slot = for (&c.open) |*o| {
            if (!o.live) break o;
        } else continue;
        const number: u8 = @truncate(i.id);
        classRequest(c, i.id, hid.setProtocol(number, 0));
        classRequest(c, i.id, hid.setIdle(number, 0));
        switch (ask(c, .{ .open = .{ .id = i.id } }) orelse continue) {
            .ok => {},
            else => {
                warn("usbhid: a {s} was found and could not be started", .{@tagName(kind)});
                continue;
            },
        }
        slot.* = .{ .id = i.id, .kind = kind, .live = true, .seen = true };
        lock();
        if (kind == .keyboard) n_keyboards += 1 else n_mice += 1;
        unlock();
        // Said for the drill, and so that one board log shows each
        // keyboard and mouse that came up.
        _ = usys.log(log_h, if (kind == .keyboard) "usbhid: a keyboard, in its boot protocol" else "usbhid: a mouse, in its boot protocol");
        if (kind == .keyboard) setLights(c, slot);
    }
    for (&c.open, 0..) |*o, k| {
        if (!o.live or o.seen) continue;
        o.live = false;
        lock();
        // A keyboard pulled out with keys down never says they came
        // up: its last report against an empty one says it for it.
        if (o.kind == .keyboard) {
            var changes: [20]hid.Keyboard.Change = undefined;
            const none: [8]u8 = @splat(0);
            for (o.keyboard.feed(&none, &changes)) |ch| fileKey(ch.code, false, deviceIndex(c, k));
            n_keyboards -= 1;
        } else n_mice -= 1;
        unlock();
    }
    _ = usys.notifySignal(bell, 1);
}

fn reader(which: u64) callconv(.c) void {
    const c = &controllers[which];
    while (true) {
        const next = ask(c, .next) orelse {
            // The controller's driver is gone or restarting.
            usys.sleepMs(500);
            continue;
        };
        switch (next) {
            .changed => look(c),
            .report => |r| {
                const id = r.from & 0xffff_ffff_ffff;
                const len: usize = @intCast(@min(r.from >> 48, 16));
                var bytes: [16]u8 = undefined;
                std.mem.writeInt(u64, bytes[0..8], r.a, .little);
                std.mem.writeInt(u64, bytes[8..16], r.b, .little);
                for (&c.open, 0..) |*o, k| {
                    if (!o.live or o.id != id) continue;
                    switch (o.kind) {
                        .keyboard => {
                            var changes: [20]hid.Keyboard.Change = undefined;
                            const dev = deviceIndex(c, k);
                            lock();
                            for (o.keyboard.feed(bytes[0..len], &changes)) |ch| fileKey(ch.code, ch.down, dev);
                            unlock();
                            if (!first_key[dev % first_key.len]) {
                                first_key[dev % first_key.len] = true;
                                var line: [64]u8 = undefined;
                                _ = usys.log(log_h, std.fmt.bufPrint(&line, "usbhid: first key from keyboard {d}", .{dev}) catch "usbhid: first key");
                            }
                        },
                        .mouse => if (hid.Mouse.parse(bytes[0..len])) |m| fileMouse(m),
                    }
                    _ = usys.notifySignal(bell, 1);
                    break;
                }
            },
            // Refused: this channel is not a holder's. Nothing to wait for.
            else => usys.sleepMs(500),
        }
    }
}

// ------------------------------------------------------- serving

/// A keyboard's number in its events: which controller and which of
/// its slots.
fn deviceIndex(c: *const Controller, slot: usize) u8 {
    const which: usize = if (c == &controllers[1]) 1 else 0;
    return @intCast(which * 8 + slot);
}

/// The lights the seat last asked for, and the last said to have been
/// taken (for the board log: a few times a boot, not every press).
var lights: u64 = 0;
var lights_said: u64 = 0;
var lights_lines: u32 = 0;

/// One keyboard's lights: SET_REPORT, an output report of one byte
/// (bit 0 Num Lock, 1 Caps Lock, 2 Scroll Lock: the order `KbdReq.leds`
/// gives them in).
fn setLights(c: *Controller, o: *const Open) void {
    const number: u8 = @truncate(o.id);
    const setup: usb.Setup = .{ .request_type = 0x21, .request = 0x09, .value = 0x0200, .index = number, .length = 1 };
    const ok = if (ask(c, .{ .control = .{ .id = o.id, .setup = @bitCast(setup.bytes()), .data = lights & 7 } })) |rep| rep == .ok else false;
    if (ok and lights != lights_said and lights_lines < 4) {
        lights_said = lights;
        lights_lines += 1;
        var line: [64]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&line, "usbhid: the lights were set (mask {d})", .{lights}) catch "usbhid: the lights were set");
    } else if (!ok) warn("usbhid: a keyboard refused its lights", .{});
}

var shm_va: u64 = 0;
var shm_len: u64 = 0;
/// A reader's `read` held open: one of keys, one of the pointer.
var key_wait: ?struct { token: u64, max: u64 } = null;
var ptr_wait: ?u64 = null;

fn answerWaiting(chan_h: u64) void {
    lock();
    defer unlock();
    if (key_wait) |w| if (keys_head != keys_tail and shm_va != 0) {
        const dst: [*]volatile u32 = @ptrFromInt(shm_va);
        var n: u64 = 0;
        const limit = @min(w.max, shm_len / 4);
        while (n < limit and keys_head != keys_tail) : (n += 1) {
            dst[n] = keys[keys_head];
            keys_head = (keys_head + 1) % keys.len;
        }
        key_wait = null;
        _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .n = .{ .n = n } }, 0, w.token);
    };
    if (ptr_wait) |token| if (frames_head != frames_tail) {
        const f = frames[frames_head];
        frames_head = (frames_head + 1) % frames.len;
        ptr_wait = null;
        _ = usys.replyTypedTo(shared.PtrResp, chan_h, .{ .moved = .{ .x = f.x, .y = f.y, .buttons = f.buttons } }, 0, token);
    };
}

fn serve(chan_h: u64) noreturn {
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(bell);
            answerWaiting(chan_h);
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) continue;
        if (mine == .mouse) {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            if (shared.decodeMsg(shared.PtrReq, r.data) == null) {
                _ = usys.replyTypedTo(shared.PtrResp, chan_h, .{ .ptr_err = .{ .code = 1 } }, 0, r.token);
                continue;
            }
            // One reader of the pointer; a second answers the first.
            if (ptr_wait) |token| _ = usys.replyTypedTo(shared.PtrResp, chan_h, .{ .ptr_err = .{ .code = 2 } }, 0, token);
            ptr_wait = r.token;
            answerWaiting(chan_h);
            continue;
        }
        const req = shared.decodeMsg(shared.KbdReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .kbd_err = .{ .code = 1 } }, 0, r.token);
            continue;
        };
        switch (req) {
            .setup => {
                if (r.cap != 0) {
                    const m = usys.shmMap(r.cap);
                    if (m.err == .ok) {
                        if (shm_va != 0) _ = usys.shmUnmap(shm_va);
                        shm_va = m.data[0];
                        shm_len = m.data[1] * 4096;
                    }
                    _ = usys.capDrop(r.cap);
                }
                // A new reader (a keyboard service started again) reads
                // from now: what was pressed while there was none is
                // not typed late.
                lock();
                keys_head = keys_tail;
                unlock();
                _ = usys.replyTypedTo(shared.KbdResp, chan_h, .ok, 0, r.token);
            },
            .read => |q| {
                if (shm_va == 0) {
                    _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .kbd_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                // One reader of keys; a second answers the first.
                if (key_wait) |w| _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .n = .{ .n = 0 } }, 0, w.token);
                key_wait = .{ .token = r.token, .max = q.max };
            },
            .leds => |q| {
                lights = q.mask & 7;
                for (&controllers) |*c| {
                    if (c.cap == 0) continue;
                    for (&c.open) |*o| if (o.live and o.kind == .keyboard) setLights(c, o);
                }
                _ = usys.replyTypedTo(shared.KbdResp, chan_h, .ok, 0, r.token);
            },
        }
        answerWaiting(chan_h);
    }
}

/// The drill's mice's half: the host moves the mouse and presses its
/// left button; it says so and stays.
fn drill() noreturn {
    var moved = false;
    var pressed = false;
    while (true) {
        _ = usys.notifyWait(bell);
        lock();
        while (frames_head != frames_tail) {
            const f = frames[frames_head];
            frames_head = (frames_head + 1) % frames.len;
            if ((f.x != 16384 or f.y != 16384) and !moved) {
                moved = true;
                _ = usys.log(log_h, "usbhid: the pointer moved");
            }
            if (f.buttons & 1 != 0 and !pressed) {
                pressed = true;
                _ = usys.log(log_h, "usbhid: the left button was pressed");
            }
        }
        unlock();
    }
}

export fn umain(log: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    log_h = log;
    mine = if (arg & 0xff >= 2) .mouse else .keyboard;
    const setup = boot.take(chan_h);
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(176);
    bell = n.data[0];
    if (usys.notifyBind(bell) != .ok) usys.exit(177);
    for (&controllers, 0..) |*c, i| {
        c.cap = setup.capAt(.usb, i);
        if (c.cap == 0) continue;
        if (usys.threadCreate(reader, i, &c.stack) != .ok) usys.exit(178);
    }
    if (arg & 0xff == 3) drill();
    serve(chan_h);
}
