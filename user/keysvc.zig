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
//! The layouts come from `assets/keyboard/layouts.db` (tools/kbdgen.zig,
//! from the X keyboard data credited in third_party/xkeyboard-config/,
//! third_party/xorgproto/ and third_party/libX11/), a file of the boot archive under the
//! `layouts` tag: the passphrase that opens the system volume is typed
//! on them before any volume is open. Which of them the seat types with,
//! the repeat, the Compose key and the filters are settings: the
//! system's (conf/keyboard.msh, the archive's copy, the list that
//! applies before anyone signs in) and a session's, pushed over the
//! control endpoint (`keyboard_control`, `KeyCtlReq`: badge 2) when
//! someone signs in and reverted when they leave. Control-Alt-Space
//! cycles the list; each change of layout is told to the compositor as
//! an event of its own (`layout_changed`), so the secure strip a trusted
//! surface wears can say which layout types.
//!
//! `arg` 1 is the USB drill (profile `usbhid`): no compositor; it says
//! what the host typed, sets the Caps Lock light, and passes when a
//! held key has repeated.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const keymap = shared.keyboard.keymap;
const mshl = @import("mosslib").mshl;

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

// ------------------------------------------------------------ settings

/// The layouts database, when the unit gave it and it reads.
var db: ?keymap.Db = null;
/// The layouts the seat types with (the session's list), and each one's
/// companion for shortcuts: the seat points into these.
var slots: [keymap.max_layouts]keymap.Layout = undefined;
var comps: [keymap.max_layouts]keymap.Layout = undefined;

/// What a settings layer says: layouts by their index in the database.
const Settings = struct {
    list: [keymap.max_layouts]u8 = @splat(0xff),
    n: usize = 0,
    delay: u64 = 400,
    interval: u64 = 33,
    repeat_on: bool = true,
    compose: u16 = 0,
    sticky: bool = false,
    slow: u64 = 0,
    bounce: u64 = 0,
};
/// The system's, kept for `revert`.
var system: Settings = .{};

/// Apply settings to the seat: its layouts (the one typing stays when it
/// is still in the list), repeat, Compose key, filters. Caller holds the
/// lock.
fn applySettings(st: Settings) void {
    var keep: [keymap.name_bytes]u8 = undefined;
    const cur = seat.layout().nameStr();
    const keep_len = cur.len;
    @memcpy(keep[0..keep_len], cur);
    var ptrs: [keymap.max_layouts]*const keymap.Layout = undefined;
    var cptrs: [keymap.max_layouts]*const keymap.Layout = undefined;
    var n: usize = 0;
    if (db) |d| for (st.list[0..st.n]) |idx| {
        if (idx >= d.n) continue;
        d.load(idx, &slots[n]);
        ptrs[n] = &slots[n];
        cptrs[n] = &slots[n];
        if (!slots[n].latin) {
            const want = slots[n].companionStr();
            if (d.find(want)) |ci| {
                d.load(ci, &comps[n]);
                cptrs[n] = &comps[n];
            } else cptrs[n] = &keymap.us;
        }
        n += 1;
    };
    if (n == 0) {
        ptrs[0] = &keymap.us;
        cptrs[0] = &keymap.us;
        n = 1;
    }
    seat.setLayouts(ptrs[0..n], cptrs[0..n], keep[0..keep_len]);
    seat.delay = st.delay;
    seat.interval = @max(st.interval, 10);
    seat.repeat_on = st.repeat_on;
    seat.compose_key = st.compose;
    seat.setFilters(.{ .sticky = st.sticky, .slow = st.slow, .bounce = st.bounce });
    seat.changed.layout = true;
}

fn layoutIndex(name: []const u8) ?u8 {
    const d = db orelse return null;
    return if (d.find(name)) |i| @intCast(i) else null;
}

var conf_mem: [16 << 10]u8 = undefined;
fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

/// conf/keyboard.msh: `{ layouts: [us, de], repeat_delay: 400,
/// repeat_interval: 33, repeat: true, compose: none | rmeta | menu |
/// caps, sticky_keys: false, slow_keys: 0, bounce_keys: 0 }`. A key it
/// does not say keeps `base`'s value; a layout the database does not
/// have is said and left out.
fn parseSettings(text: []const u8, base: Settings) Settings {
    var st = base;
    var fba = std.heap.FixedBufferAllocator.init(&conf_mem);
    const a = fba.allocator();
    var ctx: u8 = 0;
    var it = mshl.Interp.init(a, a, .{ .ctx = @ptrCast(&ctx), .call = noHost });
    const v = it.parseData(text) catch {
        _ = usys.warn(log_h, "keysvc: conf/keyboard.msh is not data: the system's settings are the built-in ones");
        return st;
    };
    if (v != .record) return st;
    if (v.record.get("layouts")) |l| if (l == .list) {
        st.n = 0;
        for (l.list) |item| {
            const name = if (item == .str) item.str else continue;
            const idx = layoutIndex(name) orelse {
                say("keysvc: no layout {s} in the database: left out", .{name});
                continue;
            };
            if (st.n == keymap.max_layouts) break;
            st.list[st.n] = idx;
            st.n += 1;
        }
    };
    if (v.record.get("repeat_delay")) |x| if (x == .int and x.int >= 100 and x.int <= 2000) {
        st.delay = @intCast(x.int);
    };
    if (v.record.get("repeat_interval")) |x| if (x == .int and x.int >= 10 and x.int <= 500) {
        st.interval = @intCast(x.int);
    };
    if (v.record.get("repeat")) |x| st.repeat_on = x.asBool();
    if (v.record.get("compose")) |x| if (x == .str) {
        st.compose = composeCode(x.str) orelse st.compose;
    };
    if (v.record.get("sticky_keys")) |x| st.sticky = x.asBool();
    if (v.record.get("slow_keys")) |x| if (x == .int and x.int >= 0 and x.int <= 2000) {
        st.slow = @intCast(x.int);
    };
    if (v.record.get("bounce_keys")) |x| if (x == .int and x.int >= 0 and x.int <= 2000) {
        st.bounce = @intCast(x.int);
    };
    return st;
}

fn composeCode(name: []const u8) ?u16 {
    if (std.mem.eql(u8, name, "none")) return 0;
    if (std.mem.eql(u8, name, "rmeta")) return keymap.code.rmeta;
    if (std.mem.eql(u8, name, "menu")) return keymap.code.menu;
    if (std.mem.eql(u8, name, "caps")) return keymap.code.caps;
    return null;
}

/// The settings a session pushed, as they stand (for `KeyCtlReq`'s
/// field-by-field pushes, which start from the system's).
var session: Settings = .{};
/// Events made and not yet read, oldest first.
var ring: [512]u64 = undefined;
var ring_head: usize = 0;
var ring_tail: usize = 0;
/// The lights the seat shows, as last sent to the drivers.
var leds_sent: ?u8 = null;

/// Caller holds the lock.
fn file(out: *const keymap.Out) void {
    for (out.events()) |w| push(w);
    noteLayout();
}
fn push(w: u64) void {
    const next = (ring_tail + 1) % ring.len;
    if (next == ring_head) return; // full: the newest go
    ring[ring_tail] = w;
    ring_tail = next;
}
/// A change of layout (the chord, the menu, a session's list) is an
/// event of its own to the compositor: its secure strip says which
/// layout types. Caller holds the lock.
fn noteLayout() void {
    if (!seat.changed.layout) return;
    seat.changed.layout = false;
    push((keymap.Event{ .action = keymap.action.layout_changed, .im = seat.layout().im }).pack());
    layout_said = false;
}
var layout_said = true;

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
            if (usys.debugOn()) sayActions(&out);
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

/// With `debug=keysvc`: each action a chord made, and each layout
/// change, for a drill to read (never a character: what is typed is not
/// the log's).
fn sayActions(out: *const keymap.Out) void {
    for (out.events()) |w| {
        const e = keymap.Event.unpack(w);
        if (e.action != 0 and e.phase == .press) say("keysvc: key {d} made action {d}", .{ e.code, e.action });
    }
    if (seat.changed.layout) say("keysvc: now typing {s}", .{seat.layout().nameStr()});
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
        if (r.badge == control_badge) {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            control(chan_h, r.token, r.data);
            _ = usys.notifySignal(bell, 1);
            continue;
        }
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
            .focus => |f| {
                lock();
                seat.cancel();
                // A trusted surface: no Compose until the focus leaves.
                const was = seat.compose_off;
                seat.compose_off = f.trusted != 0;
                unlock();
                if (was != (f.trusted != 0)) say("keysvc: {s}", .{if (f.trusted != 0) "a trusted surface has the keys: no Compose key" else "the Compose key is back"});
                _ = usys.replyTypedTo(shared.KeyResp, chan_h, .ok, 0, r.token);
            },
            .state => _ = usys.replyTypedTo(shared.KeyResp, chan_h, state(), 0, r.token),
        }
    }
}

const control_badge: u64 = 2;

fn state() shared.KeyResp {
    lock();
    defer unlock();
    const l = seat.layout();
    var flags: u64 = 0;
    if (seat.filters.sticky) flags |= shared.key_flag_sticky;
    if (seat.filters.slow != 0) flags |= shared.key_flag_slow;
    if (seat.filters.bounce != 0) flags |= shared.key_flag_bounce;
    if (!seat.repeat_on) flags |= shared.key_flag_repeat_off;
    const word: u64 = @as(u64, seat.active) | @as(u64, seat.n_layouts) << 8 | flags << 16 | @as(u64, seat.latched) << 32 | @as(u64, seat.locked) << 40;
    return .{ .state = .{ .word = word, .name = shared.strToWords(l.nameStr()[0..@min(l.name_len, 8)])[0], .label = shared.strToWords(l.labelStr()[0..@min(l.label_len, 8)])[0] } };
}

fn layoutReply(l: *const keymap.Layout) shared.KeyResp {
    const w = shared.strToWords(l.nameStr());
    return .{ .layout = .{ .a = w[0], .b = w[1], .label = shared.strToWords(l.labelStr()[0..@min(l.label_len, 8)])[0] } };
}

/// The control endpoint's requests (`KeyCtlReq`): answered at once.
fn control(chan_h: u64, token: u64, data: [4]u64) void {
    const req = shared.decodeMsg(shared.KeyCtlReq, data) orelse {
        _ = usys.replyTypedTo(shared.KeyResp, chan_h, .{ .key_err = .{ .code = 1 } }, 0, token);
        return;
    };
    const bad: shared.KeyResp = .{ .key_err = .{ .code = 2 } };
    const rep: shared.KeyResp = switch (req) {
        .state => state(),
        .layout_at => |q| blk: {
            lock();
            defer unlock();
            if (q.index >= seat.n_layouts) break :blk bad;
            break :blk layoutReply(seat.layouts[q.index].?);
        },
        .available_at => |q| blk: {
            const d = db orelse break :blk bad;
            if (q.index >= d.n) break :blk bad;
            var l: keymap.Layout = undefined;
            d.load(q.index, &l);
            break :blk layoutReply(&l);
        },
        .select => |q| blk: {
            lock();
            if (q.index >= seat.n_layouts) {
                unlock();
                break :blk bad;
            }
            seat.select(q.index);
            noteLayout();
            var name: [keymap.name_bytes]u8 = undefined;
            const cur = seat.layout().nameStr();
            @memcpy(name[0..cur.len], cur);
            unlock();
            say("keysvc: the session chose {s}", .{name[0..cur.len]});
            break :blk .ok;
        },
        .set_layouts => |q| blk: {
            var st = session;
            st.n = 0;
            for (0..8) |i| {
                const idx: u8 = @truncate(q.list >> @intCast(i * 8));
                if (idx == 0xff) break;
                if (db == null or idx >= db.?.n) break :blk bad;
                st.list[st.n] = idx;
                st.n += 1;
            }
            if (st.n == 0) break :blk bad;
            session = st;
            lock();
            applySettings(session);
            noteLayout();
            unlock();
            sayLayouts("the session's");
            break :blk .ok;
        },
        .set_repeat => |q| blk: {
            session.delay = std.math.clamp(q.delay, 100, 2000);
            session.interval = std.math.clamp(q.interval, 10, 500);
            session.repeat_on = q.on != 0;
            lock();
            seat.delay = session.delay;
            seat.interval = session.interval;
            seat.repeat_on = session.repeat_on;
            unlock();
            say("keysvc: repeat after {d} ms then every {d} ms{s}", .{ session.delay, session.interval, if (session.repeat_on) "" else " (off)" });
            break :blk .ok;
        },
        .set_compose => |q| blk: {
            if (q.code != 0 and q.code != keymap.code.rmeta and q.code != keymap.code.menu and q.code != keymap.code.caps) break :blk bad;
            session.compose = @intCast(q.code);
            lock();
            seat.compose_key = session.compose;
            seat.cancel();
            unlock();
            say("keysvc: the Compose key is {s}", .{switch (session.compose) {
                0 => "none",
                keymap.code.rmeta => "Right Meta",
                keymap.code.menu => "Menu",
                else => "Caps Lock",
            }});
            break :blk .ok;
        },
        .set_filters => |q| blk: {
            session.sticky = q.sticky != 0;
            session.slow = @min(q.slow, 2000);
            session.bounce = @min(q.bounce, 2000);
            lock();
            seat.setFilters(.{ .sticky = session.sticky, .slow = session.slow, .bounce = session.bounce });
            unlock();
            say("keysvc: filters: sticky {s}, slow {d} ms, bounce {d} ms", .{ if (session.sticky) "on" else "off", session.slow, session.bounce });
            break :blk .ok;
        },
        .revert => blk: {
            session = system;
            lock();
            applySettings(system);
            // The system's first types again (the login screen's).
            seat.select(0);
            noteLayout();
            unlock();
            sayLayouts("the system's");
            break :blk .ok;
        },
    };
    _ = usys.replyTypedTo(shared.KeyResp, chan_h, rep, 0, token);
}

/// The list the seat types with, said once when it changes.
fn sayLayouts(whose: []const u8) void {
    var line: [160]u8 = undefined;
    var n: usize = 0;
    lock();
    for (seat.layouts[0..seat.n_layouts]) |l| {
        const name = l.?.nameStr();
        if (n + name.len + 1 > line.len) break;
        line[n] = ' ';
        @memcpy(line[n + 1 ..][0..name.len], name);
        n += name.len + 1;
    }
    const active = seat.layout().nameStr();
    unlock();
    say("keysvc: {s} layouts:{s}; typing {s}", .{ whose, line[0..n], active });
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
            // The international and language keys, as the drill's
            // host sends them (Ro, Yen, Henkan, Muhenkan, Hangul, Hanja).
            switch (e.code) {
                89, 124, 92, 94, 122, 123 => if (e.phase == .press) say("keysvc: key {d} arrived", .{e.code}),
                else => {},
            }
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
    const ctl = usys.chanMint(chan_h, control_badge);
    if (ctl.err != .ok) usys.exit(175);
    const setup = boot.takeExport(chan_h, ctl.data[1]);
    _ = usys.capDrop(ctl.data[1]);
    // The layouts, then the system's settings over the built-in ones.
    if (setup.file(.layouts)) |bytes| {
        db = keymap.Db.init(bytes) catch blk: {
            _ = usys.warn(log_h, "keysvc: the layouts database does not read: typing on the built-in US layout");
            break :blk null;
        };
        if (db) |d| seat.compose = d.compose;
    } else _ = usys.warn(log_h, "keysvc: no layouts database was given: typing on the built-in US layout");
    if (layoutIndex("us")) |us| {
        system.list[0] = us;
        system.n = 1;
    }
    const conf = setup.data();
    if (conf.len != 0) system = parseSettings(conf, system);
    session = system;
    applySettings(system);
    // The first of the system's list types (the seat starts on US, which
    // a list that has it would otherwise keep: 2026-12-17, a German system
    // typed US at its login screen).
    seat.select(0);
    seat.changed.layout = false;
    sayLayouts("the system's");
    const b = usys.notifyCreate();
    if (b.err != .ok) usys.exit(176);
    bell = b.data[0];
    if (usys.notifyBind(bell) != .ok) usys.exit(177);
    const t = usys.notifyCreate();
    if (t.err != .ok) usys.exit(178);
    tick_bell = t.data[0];
    say("keysvc: repeat after {d} ms then every {d} ms; {d} layouts and {d} Compose sequences in the database", .{ seat.delay, seat.interval, if (db) |d| d.n else 0, seat.compose.count() });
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
