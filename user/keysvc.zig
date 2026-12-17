//! The seat's keyboard service: between the keyboards' drivers and the
//! compositor.
//!
//! The drivers own their devices and say only which key went down or
//! came up (`KbdReq`, a `raw` cap each: index 0 the virtio keyboard's
//! driver, 1 the USB keyboards'). This domain owns what a key means:
//! the layout (levels, Caps Lock), the modifiers, dead keys and Compose,
//! the shortcut table, key repeat (one rate for every keyboard of the
//! seat), the accessibility filters and the lights — all of it
//! `lib/keymap.zig`'s `Seat`, pure and host-tested, which this program
//! runs against the clock. Several keyboards are one seat here.
//!
//! What it serves: the compositor's `keys` cap (`KeyReq`): `read`
//! answers with key events as `shared.keyboard.Event` words, held by
//! its token until there is one, so `focus` (the focus moved: a pending
//! dead key is dropped) is answered meanwhile. No window is ever told a
//! key by this domain: the compositor routes each to the focused
//! window's owner and no one else.
//!
//! Threads: one per driver, blocked in its `read`, filing what it says
//! through the seat; one waiting for the seat's next deadline (a
//! repeat); the first, serving the compositor and setting the lights.
//! The seat is under one lock, held for a key's worth of work.
//!
//! `arg` 1 is the USB drill (profile `usbhid`): no compositor; it says
//! what the host typed, sets the Caps Lock light, and passes when a
//! held key has repeated.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const keymap = shared.keyboard.keymap;

comptime {
    asm (usys.imageHeader("keysvc"));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(250);
}

var log_h: u64 = 0;
/// Rung when there are events for the reader (and lights to set).
var bell: u64 = 0;
/// Rung when the seat may have a new deadline.
var tick_bell: u64 = 0;

fn say(comptime fmt: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

var lock_word: u32 = 0;
fn lock() void {
    while (@cmpxchgWeak(u32, &lock_word, 0, 1, .acquire, .monotonic) != null) usys.yield();
}
fn unlock() void {
    @atomicStore(u32, &lock_word, 0, .release);
}

var seat: keymap.Seat = .init(&keymap.us);
/// Events made and not yet read, oldest first.
var ring: [512]u64 = undefined;
var ring_head: usize = 0;
var ring_tail: usize = 0;
/// The lights the seat shows, as last sent to the drivers.
var leds_sent: ?u8 = null;

/// Caller holds the lock.
fn file(out: *const keymap.Out) void {
    for (out.events()) |w| {
        const next = (ring_tail + 1) % ring.len;
        if (next == ring_head) return; // full: the newest go
        ring[ring_tail] = w;
        ring_tail = next;
    }
}

// --------------------------------------------------------- the drivers

const Source = struct {
    cap: u64 = 0,
    buf: [*]volatile u32 = undefined,
    first_said: bool = false,
    leds_said: bool = false,
    stack: [16 << 10]u8 align(16) = undefined,
};
var sources: [2]Source = .{ .{}, .{} };
const source_names = [_][]const u8{ "the virtio keyboard", "the USB keyboards" };

fn reader(which: u64) callconv(.c) void {
    const src = &sources[which];
    while (true) {
        const n = switch (usys.callTyped(shared.KbdReq, shared.KbdResp, src.cap, .{ .read = .{ .max = 1024 } }, 0)) {
            .ok => |rep| switch (rep) {
                .n => |x| x.n,
                else => 0,
            },
            .err => {
                // The driver is gone or restarting.
                usys.sleepMs(500);
                continue;
            },
        };
        if (n == 0) continue;
        const now = usys.nowMs();
        lock();
        for (0..n) |i| {
            const e = src.buf[i];
            const code: u16 = @truncate(e);
            const down = e >> 16 & 1 != 0;
            var out: keymap.Out = .{};
            seat.feed(code, down, now, &out);
            file(&out);
        }
        unlock();
        if (!src.first_said) {
            src.first_said = true;
            say("keysvc: first key from {s} (code {d})", .{ source_names[which], @as(u16, @truncate(src.buf[0])) });
        }
        _ = usys.notifySignal(bell, 1);
        _ = usys.notifySignal(tick_bell, 1);
    }
}

var ticker_stack: [16 << 10]u8 align(16) = undefined;
fn ticker(_: u64) callconv(.c) void {
    while (true) {
        lock();
        const due = seat.nextDue();
        unlock();
        const d = due orelse {
            _ = usys.notifyWait(tick_bell);
            continue;
        };
        const now = usys.nowMs();
        if (now < d) {
            usys.sleepMs(d - now);
            continue;
        }
        lock();
        var out: keymap.Out = .{};
        seat.tick(now, &out);
        file(&out);
        unlock();
        if (out.n != 0) _ = usys.notifySignal(bell, 1);
    }
}

/// The lights, when the seat's have changed: told to every driver.
fn syncLights() void {
    lock();
    const want = seat.leds();
    seat.changed.leds = false;
    unlock();
    if (leds_sent != null and leds_sent.? == want) return;
    leds_sent = want;
    for (&sources, 0..) |*src, i| {
        if (src.cap == 0) continue;
        const ok = switch (usys.callTyped(shared.KbdReq, shared.KbdResp, src.cap, .{ .leds = .{ .mask = want } }, 0)) {
            .ok => |rep| rep == .ok,
            .err => false,
        };
        if (ok and !src.leds_said) {
            src.leds_said = true;
            say("keysvc: lights {d} acknowledged by {s}", .{ want, source_names[i] });
        }
    }
}

// ------------------------------------------------------------ serving

var shm_va: u64 = 0;
var shm_len: u64 = 0;
var key_wait: ?struct { token: u64, max: u64 } = null;

fn answerWaiting(chan_h: u64) void {
    const w = key_wait orelse return;
    if (shm_va == 0) return;
    lock();
    if (ring_head == ring_tail) {
        unlock();
        return;
    }
    const dst: [*]volatile u64 = @ptrFromInt(shm_va);
    var n: u64 = 0;
    const limit = @min(w.max, shm_len / 8);
    while (n < limit and ring_head != ring_tail) : (n += 1) {
        dst[n] = ring[ring_head];
        ring_head = (ring_head + 1) % ring.len;
    }
    unlock();
    key_wait = null;
    _ = usys.replyTypedTo(shared.KeyResp, chan_h, .{ .n = .{ .n = n } }, 0, w.token);
}

fn serve(chan_h: u64) noreturn {
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(bell);
            syncLights();
            answerWaiting(chan_h);
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) continue;
        const req = shared.decodeMsg(shared.KeyReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.KeyResp, chan_h, .{ .key_err = .{ .code = 1 } }, 0, r.token);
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
                _ = usys.replyTypedTo(shared.KeyResp, chan_h, .ok, 0, r.token);
            },
            .read => |q| {
                if (shm_va == 0) {
                    _ = usys.replyTypedTo(shared.KeyResp, chan_h, .{ .key_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                // One reader; a second read answers the first with nothing.
                if (key_wait) |w| _ = usys.replyTypedTo(shared.KeyResp, chan_h, .{ .n = .{ .n = 0 } }, 0, w.token);
                key_wait = .{ .token = r.token, .max = q.max };
                answerWaiting(chan_h);
            },
            .focus => {
                lock();
                seat.cancel();
                unlock();
                _ = usys.replyTypedTo(shared.KeyResp, chan_h, .ok, 0, r.token);
            },
        }
    }
}

/// The USB drill: what the host types, read here as the compositor
/// would read it. `a` typed; Caps Lock pressed (the light goes on, and
/// the USB driver says the keyboard took it); `b` held until it has
/// repeated four times, then let go.
fn drill() noreturn {
    var typed_a = false;
    var repeats: u32 = 0;
    var said = false;
    var let_go = false;
    while (true) {
        _ = usys.notifyWait(bell);
        syncLights();
        lock();
        while (ring_head != ring_tail) {
            const e = shared.keyboard.Event.unpack(ring[ring_head]);
            ring_head = (ring_head + 1) % ring.len;
            if (e.phase == .press and e.cp == 'a' and !typed_a) {
                typed_a = true;
                say("keysvc: the key a was typed", .{});
            }
            if (e.phase == .repeat and (e.cp == 'b' or e.cp == 'B')) repeats += 1;
            if (e.phase == .release and e.code == 48 and said) let_go = true;
        }
        unlock();
        if (typed_a and repeats >= 4 and !said) {
            said = true;
            say("keysvc: the held key b repeated", .{});
        }
        // The host lets the key go once it has read that: the boot ends
        // then, not while the host is still reading.
        if (let_go) {
            _ = usys.log(log_h, "usbhid-test: PASS");
            usys.exit(0);
        }
    }
}

export fn umain(log: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    const b = usys.notifyCreate();
    if (b.err != .ok) usys.exit(176);
    bell = b.data[0];
    if (usys.notifyBind(bell) != .ok) usys.exit(177);
    const t = usys.notifyCreate();
    if (t.err != .ok) usys.exit(178);
    tick_bell = t.data[0];
    say("keysvc: layout {s}, repeat after {d} ms then every {d} ms", .{ seat.layout().nameStr(), seat.delay, seat.interval });
    var any = false;
    for (&sources, 0..) |*src, i| {
        src.cap = setup.capAt(.raw, i);
        if (src.cap == 0) continue;
        const s = usys.shmCreate(1);
        if (s.err != .ok) usys.exit(179);
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) usys.exit(180);
        src.buf = @ptrFromInt(m.data[0]);
        _ = usys.callTyped(shared.KbdReq, shared.KbdResp, src.cap, .setup, s.data[0]);
        if (usys.threadCreate(reader, i, &src.stack) != .ok) usys.exit(181);
        any = true;
    }
    if (!any) _ = usys.warn(log_h, "keysvc: no keyboard driver was given: nothing will type");
    if (usys.threadCreate(ticker, 0, &ticker_stack) != .ok) usys.exit(182);
    syncLights();
    if (arg & 0xff == 1) drill();
    serve(chan_h);
}
