//! The system volume's key: the one holder of the partition the system
//! is on, turning a passphrase into the volume's key (unit `sysvol`).
//!
//! The partition's first megabyte holds a sealed key record
//! (`lib/volkey.zig`); the filesystem lives in the rest. This program
//! is given the whole partition and the console. It reads the record,
//! asks for the passphrase, unseals the volume's key, and then answers
//! the supervisor with two things for the filesystem service: the key,
//! and a channel to the partition's sectors after the record
//! (`BlkReq.derive`) — so the filesystem can neither read the record
//! nor write over it, and never sees a passphrase.
//!
//!   - A partition whose record area is all zero is new: the
//!     passphrase is asked for twice, a random seed is sealed under it,
//!     and the record is written (two copies).
//!   - A record that is there is opened; a wrong passphrase is asked
//!     for again after a pause, for as long as it takes.
//!   - Anything else in the record's place (another volume, a damaged
//!     record with no good copy) is refused and left alone. Nothing is
//!     ever wiped to make room.
//!
//! Unattended: if the unit file hands over a passphrase from the boot
//! archive (init does so only when the boot's arguments say
//! `unattended`), it is used instead of the console, and the log says
//! what that means: whoever has the disk has the passphrase. That is
//! for a machine that must restart with nobody at it, and for the
//! drill.
//!
//! The unit's arg is scrypt's cost for a NEW record (log2 N; 0 = 15,
//! 32 MB and about a tenth of a second on the Pi 5). An existing
//! record carries its own.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const volkey = mosslib.volkey;
const usercred = mosslib.usercred;
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("unlock"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const max_ln = 15;
/// scrypt's work area at the highest cost taken (128 * 2^ln * r, r = 8),
/// and a little for its bookkeeping. Reserved (`usys.reserved`): not
/// charged at spawn; committed for the derivation and given back after
/// it, so the unlocker holds 32 MB only while it derives a key (DESIGN,
/// "Committed memory"). Until 2026-12-20 it was charged for its life.
var kdf_heap: [(128 << max_ln) * 8 + (256 << 10)]u8 align(4096) linksection(usys.reserved) = undefined;

var log_h: u64 = 0;
var part: u64 = 0;
var buf: [*]u8 = undefined;
/// The consoles the passphrase may be typed at (the serial one, a
/// terminal on the screen): asked on all, and the first line finished
/// on any is the answer.
const Console = struct { cap: u64 = 0, buf: [*]u8 = undefined, line: [128]u8 = undefined, n: usize = 0 };
var consoles: [2]Console = .{ .{}, .{} };
var ncons: usize = 0;

fn say(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// The same line, said whatever the level: something failed or was refused.
fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

fn blk(req: shared.BlkReq) bool {
    return switch (usys.callTyped(shared.BlkReq, shared.BlkResp, part, req, 0)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
}

fn readSector(sector: u64, into: *[512]u8) bool {
    if (!blk(.{ .read = .{ .sector = sector, .off = 0, .count = 1 } })) return false;
    @memcpy(into, buf[0..512]);
    return true;
}

fn writeSector(sector: u64, from: *const [512]u8) bool {
    @memcpy(buf[0..512], from);
    return blk(.{ .write = .{ .sector = sector, .off = 0, .count = 1 } });
}

// ------------------------------------------------------------ the console

fn writeTo(c: *Console, text: []const u8) void {
    @memcpy(c.buf[0..text.len], text);
    _ = usys.callTyped(shared.ConsReq, shared.ConsResp, c.cap, .{ .write = .{ .len = text.len } }, 0);
}

fn consWrite(text: []const u8) void {
    for (consoles[0..ncons]) |*c| writeTo(c, text);
}

/// What a console has for us: with one console a read that waits;
/// with more, a look that does not, since a read left waiting on one
/// could not be taken back when the line is finished on another.
/// Null: that console is gone.
fn typed(c: *Console) ?usize {
    const req: shared.ConsReq = if (ncons == 1) .{ .read = .{ .max = 64 } } else .{ .take = .{ .max = 64 } };
    return switch (usys.callTyped(shared.ConsReq, shared.ConsResp, c.cap, req, 0)) {
        .ok => |rep| switch (rep) {
            .n => |r| @min(r.n, 64),
            else => null,
        },
        .err => null,
    };
}

/// A line typed at a console, not echoed. Its length.
fn consLine(prompt: []const u8, out: []u8) usize {
    consWrite(prompt);
    for (consoles[0..ncons]) |*c| c.n = 0;
    while (true) {
        var any = false;
        var i: usize = 0;
        while (i < ncons) {
            const c = &consoles[i];
            const got = typed(c) orelse {
                // This console is gone; the others may still be typed at.
                consoles[i] = consoles[ncons - 1];
                ncons -= 1;
                if (ncons == 0) usys.exit(176); // nobody can type
                continue;
            };
            i += 1;
            if (got != 0) any = true;
            for (c.buf[0..got]) |ch| switch (ch) {
                '\r', '\n' => {
                    const n = @min(c.n, out.len);
                    @memcpy(out[0..n], c.line[0..n]);
                    for (consoles[0..ncons]) |*o| {
                        @memset(&o.line, 0);
                        o.n = 0;
                    }
                    consWrite("\r\n");
                    return n;
                },
                0x7f, 0x08 => c.n -|= 1,
                else => if (ch >= 0x20 and c.n < c.line.len) {
                    c.line[c.n] = ch;
                    c.n += 1;
                },
            };
        }
        if (ncons > 1 and !any) usys.sleepMs(20);
    }
}

fn random(out: []u8) void {
    // Fail-closed until a driver has seeded the pool; the supervisor
    // starts those first.
    var tries: usize = 0;
    while (usys.getrandom(out) != .ok) : (tries += 1) {
        if (tries == 1000) {
            warn("sysvol: no random numbers after ten seconds (no entropy driver seeded the pool); cannot make a key", .{});
            usys.exit(177);
        }
        usys.sleepMs(10);
    }
}

// --------------------------------------------------------------- the key

var key: [32]u8 = undefined;
var have_key = false;
var data_first: u64 = 0;
var data_count: u64 = 0;

/// Everything up to holding the key. False: the partition is not ours
/// to open, said in the log.
fn open(given: []const u8, new_ln: u6) bool {
    const sectors = switch (usys.callTyped(shared.BlkReq, shared.BlkResp, part, .capacity, 0)) {
        .ok => |rep| switch (rep) {
            .capacity => |c| c.sectors,
            else => return false,
        },
        .err => return false,
    };
    if (sectors < volkey.reserved_sectors + 2048) {
        warn("sysvol: the system's partition is {d} sectors, too small for a key record and a volume", .{sectors});
        return false;
    }
    var first: [512]u8 = undefined;
    var copy: [512]u8 = undefined;
    if (!readSector(volkey.record_sectors[0], &first) or !readSector(volkey.record_sectors[1], &copy)) {
        warn("sysvol: the system's partition could not be read", .{});
        return false;
    }
    const got = usys.memCommit(&kdf_heap);
    if (got.err != .ok) {
        warn("sysvol: the key derivation's {d} KB of memory was refused ({s})", .{ kdf_heap.len / 1024, if (got.err == .no_space and got.data[0] == 2) "the machine's frames are promised" else "this program's account is full" });
        return false;
    }
    // Wiped and given back on every way out.
    defer {
        @memset(&kdf_heap, 0);
        _ = usys.memDecommit(&kdf_heap);
    }
    var fba = std.heap.FixedBufferAllocator.init(&kdf_heap);
    var phrase: [128]u8 = undefined;
    defer @memset(&phrase, 0);
    const unattended = given.len != 0;
    if (unattended) {
        warn("sysvol: UNATTENDED: the passphrase comes from the boot archive; whoever has this disk can open the volume", .{});
    } else if (ncons == 0) {
        warn("sysvol: no console to ask for the passphrase on, and the boot is not unattended", .{});
        return false;
    }

    switch (volkey.decodeBoth(&first, &copy)) {
        .other => {
            warn("sysvol: THE SYSTEM'S PARTITION HOLDS SOMETHING THAT IS NEITHER BLANK NOR A KEY RECORD; refusing to touch it", .{});
            return false;
        },
        .blank => {
            var n: usize = given.len;
            if (unattended) {
                @memcpy(phrase[0..n], given);
            } else while (true) {
                consWrite("\r\nThis disk has no system volume yet. Choose the passphrase that will open it.\r\n");
                n = consLine("New passphrase: ", &phrase);
                var again: [128]u8 = undefined;
                defer @memset(&again, 0);
                const m = consLine("Again: ", &again);
                if (n != 0 and n == m and std.mem.eql(u8, phrase[0..n], again[0..m])) break;
                consWrite(if (n == 0) "A passphrase cannot be empty.\r\n" else "Those were not the same.\r\n");
            }
            var seed: [usercred.seed_len]u8 = undefined;
            defer @memset(&seed, 0);
            var salt: [usercred.salt_len]u8 = undefined;
            random(&seed);
            random(&salt);
            const rec = usercred.create(fba.allocator(), &seed, &salt, phrase[0..n], .{ .ln = new_ln, .r = 8, .p = 1 }) catch {
                warn("sysvol: sealing the new key failed", .{});
                return false;
            };
            const sector = volkey.encode(&rec);
            // The copy first: if this stops between the two, the record
            // area is "a record" (the copy), never "blank with a key
            // already in use".
            if (!writeSector(volkey.record_sectors[1], &sector) or !writeSector(volkey.record_sectors[0], &sector) or !blk(.flush)) {
                warn("sysvol: writing the key record failed", .{});
                return false;
            }
            const kp = usercred.Ed25519.KeyPair.generateDeterministic(seed) catch return false;
            key = volkey.volumeKey(kp);
            say("sysvol: a new key record written; the volume's key is sealed under the passphrase", .{});
        },
        .record => |rec| {
            if (rec.kdf.ln > max_ln or rec.kdf.r != 8) {
                warn("sysvol: the key record asks for more memory than this program has (cost {d}, r {d})", .{ rec.kdf.ln, rec.kdf.r });
                return false;
            }
            while (true) {
                var n: usize = given.len;
                if (unattended) @memcpy(phrase[0..n], given) else n = consLine("\r\nPassphrase for the system volume: ", &phrase);
                fba.reset();
                if (usercred.unlock(fba.allocator(), &rec, phrase[0..n])) |kp| {
                    key = volkey.volumeKey(kp);
                    break;
                } else |_| {}
                if (unattended) {
                    warn("sysvol: the boot archive's passphrase does not open this volume", .{});
                    return false;
                }
                usys.sleepMs(1000);
                consWrite("That passphrase does not open the volume.\r\n");
            }
            say("sysvol: the key record opened", .{});
        },
    }
    data_first = volkey.reserved_sectors;
    data_count = sectors - volkey.reserved_sectors;
    have_key = true;
    return true;
}

export fn umain(log: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    log_h = log;
    var setup = boot.take(chan_h);
    part = setup.cap(.disk);
    if (part == 0) usys.exit(169);
    var given_buf: [128]u8 = undefined;
    // The archive's file may end in a newline; the passphrase does not.
    const given_raw = std.mem.trimEnd(u8, setup.secret(), "\r\n");
    const given = given_buf[0..@min(given_raw.len, given_buf.len)];
    @memcpy(given, given_raw[0..given.len]);
    setup.wipeSecret();

    const s = usys.shmCreate(1);
    if (s.err != .ok) usys.exit(172);
    const m = usys.shmMap(s.data[0]);
    if (m.err != .ok) usys.exit(172);
    buf = @ptrFromInt(m.data[0]);
    switch (usys.callTyped(shared.BlkReq, shared.BlkResp, part, .setup, s.data[0])) {
        .ok => {},
        .err => usys.exit(173),
    }
    for (0..consoles.len) |i| {
        const cap = setup.capAt(.console, i);
        if (cap == 0) continue;
        const cs = usys.shmCreate(1);
        const cm = if (cs.err == .ok) usys.shmMap(cs.data[0]) else cs;
        if (cm.err != .ok) usys.exit(174);
        consoles[ncons] = .{ .cap = cap, .buf = @ptrFromInt(cm.data[0]) };
        switch (usys.callTyped(shared.ConsReq, shared.ConsResp, cap, .setup, cs.data[0])) {
            .ok => ncons += 1,
            .err => {},
        }
    }

    const ln: u6 = if (arg & 0xff == 0 or arg & 0xff > max_ln) max_ln else @intCast(arg & 0xff);
    _ = open(given, ln);
    @memset(&given_buf, 0);
    // Nothing more is asked: a console that put a form up for the
    // asking takes it down, and none is held from here on.
    for (consoles[0..ncons]) |*c| {
        _ = usys.callTyped(shared.ConsReq, shared.ConsResp, c.cap, .done, 0);
        _ = usys.capDrop(c.cap);
        @memset(&c.line, 0);
    }
    ncons = 0;

    // The supervisor's questions: the key in two halves, then the
    // filesystem's part of the partition. Refused when there is no key.
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) continue;
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        const req = shared.decodeMsg(shared.VolReq, r.data);
        if (req == null or !have_key or r.badge != 0) {
            _ = usys.replyTyped(shared.VolResp, chan_h, .refused, 0);
            continue;
        }
        switch (req.?) {
            .key_lo => _ = usys.replyTyped(shared.VolResp, chan_h, .{ .words = .{
                .a = std.mem.readInt(u64, key[0..8], .little),
                .b = std.mem.readInt(u64, key[8..16], .little),
            } }, 0),
            .key_hi => _ = usys.replyTyped(shared.VolResp, chan_h, .{ .words = .{
                .a = std.mem.readInt(u64, key[16..24], .little),
                .b = std.mem.readInt(u64, key[24..32], .little),
            } }, 0),
            .disk => switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, part, .{ .derive = .{ .first = data_first, .count = data_count } }, 0)) {
                .ok => |ok| {
                    if (ok.rep != .ok or ok.cap == 0) {
                        _ = usys.replyTyped(shared.VolResp, chan_h, .refused, 0);
                        continue;
                    }
                    _ = usys.replyTyped(shared.VolResp, chan_h, .ok, ok.cap);
                    _ = usys.capDrop(ok.cap);
                },
                .err => _ = usys.replyTyped(shared.VolResp, chan_h, .refused, 0),
            },
        }
    }
}
