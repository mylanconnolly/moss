//! Tests for bcm43.zig against a model of the chip: the SDIO card's
//! function 1 as a window onto a backplane with a table of cores, core
//! wrappers, memory that takes a firmware, and, once the "processor"
//! is released over a correct image, a firmware that answers control
//! messages on function 2.
//!
//! The model is written from the same reading of the Linux driver as
//! the code it tests, so what it proves is that the driver is
//! consistent with that reading (the sequences complete, the frames
//! parse, nothing is sent the specification forbids). Whether the
//! reading is right is the board's to say.

const std = @import("std");
const sdio = @import("sdio.zig");
const bcm43 = @import("bcm43.zig");
const testing = std.testing;

const cc_base: u32 = 0x1800_0000;
const d11_base: u32 = 0x1800_1000;
const arm_base: u32 = 0x1800_2000;
const sd_base: u32 = 0x1800_5000;
const wrap_off: u32 = 0x0010_0000;
const erom_base: u32 = 0x1810_9000;
const ram_base: u32 = 0x198000;
const ram_size: u32 = 0xc8000;

fn comp(id: u16, rev: u8, nmw: u32, nsw: u32) [2]u32 {
    return .{ (0x4bf << 20) | (@as(u32, id) << 8) | 1, (@as(u32, rev) << 24) | (nsw << 19) | (nmw << 14) | 1 };
}

/// The table of cores: two with a slave wrapper (the address
/// descriptors follow at once), two with a master port first; one
/// region described by a size word, one too large to count, and a
/// core with no ports that is passed over.
const erom = blk: {
    var t: [40]u32 = @splat(0xf);
    var n: usize = 0;
    const add = struct {
        fn f(tt: *[40]u32, nn: *usize, words: []const u32) void {
            for (words) |w| {
                tt[nn.*] = w;
                nn.* += 1;
            }
        }
    }.f;
    add(&t, &n, &comp(0x800, 49, 0, 1));
    add(&t, &n, &.{ cc_base | 0x05, (cc_base + wrap_off) | 0x85 });
    add(&t, &n, &comp(0x812, 54, 1, 0));
    add(&t, &n, &.{ 0x0000_0003, d11_base | 0x05, (d11_base + wrap_off) | 0xc5 });
    add(&t, &n, &comp(0x135, 0, 0, 0)); // no ports: not a core to keep
    add(&t, &n, &comp(0x83e, 2, 1, 0));
    // A 16 KiB region first (not counted), then one whose size is a
    // descriptor of its own, then the registers and the wrapper.
    add(&t, &n, &.{ 0x0000_0103, 0x0020_0025, 0x0030_0035, 0x0001_0000, arm_base | 0x05, (arm_base + wrap_off) | 0xc5 });
    add(&t, &n, &comp(0x829, 21, 0, 1));
    add(&t, &n, &.{ sd_base | 0x05, (sd_base + wrap_off) | 0x85 });
    add(&t, &n, &.{0xf});
    break :blk t;
};

const Frame = struct { len: usize = 0, bytes: [bcm43.frame_max]u8 = undefined };

const Key = struct { set: bool = false, key: [16]u8 = @splat(0), ea: [6]u8 = @splat(0), rsc_set: bool = false, rsc_hi: u32 = 0, rsc_lo: u16 = 0, algo: u32 = 0 };
const wpa = @import("wpa.zig");
const ap_wpa2 = [6]u8{ 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x01 };
const ap_open = [6]u8{ 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x02 };

const Model = struct {
    f0: [256]u8 = @splat(0),
    f1: [32]u8 = @splat(0),
    wr_word: u32 = 0,
    ram: []u8,
    vector: [4]u8 = @splat(0),
    present: bool = true,
    alp_after: u32 = 2,
    clk_reads: u32 = 0,
    sr_capable: bool = true,
    arm_ioctl: u32 = 0x01,
    cpu_free: bool = true,
    told_max: ?u8 = null,
    blank_id: bool = false,
    arm_reset: u32 = 0,
    d11_ioctl: u32 = 0,
    d11_reset: u32 = 1,
    bank: u32 = 0,
    pmu_control: u32 = 0,
    chipctl_addr: u32 = 0,
    intstatus: u32 = 0,
    hostintmask: u32 = 0,
    mailbox_data: u32 = 0,
    version_told: u32 = 0,
    acks: u32 = 0,
    naks: u32 = 0,
    // The firmware.
    want_fw: []const u8 = &.{},
    want_nv: []const u8 = &.{},
    running: bool = false,
    start_tried: u32 = 0,
    host_seq: u8 = 255,
    my_seq: u8 = 0,
    credit: u8 = 8,
    queue: [8]Frame = @splat(.{}),
    q_head: usize = 0,
    q_len: usize = 0,
    rd_at: usize = 0,
    up: bool = false,
    clm: [8192]u8 = undefined,
    clm_len: usize = 0,
    clm_begun: bool = false,
    clm_ended: bool = false,
    sent: Frame = .{},
    event_mask: [18]u8 = @splat(0),
    scan_asked: bool = false,
    /// A second access point with the WPA2 one's name, louder and
    /// open: what a firmware given the name alone would try, and fail.
    decoy: bool = false,
    /// Joins asked for by name alone, and by address.
    joins_by_name: u32 = 0,
    joins_by_address: u32 = 0,
    /// The next this many joins by address are said to have failed.
    refuse_joins: u32 = 0,
    // The station side: what was set for a join, and an access point
    // that does the reference handshake of wpa.zig's tests.
    wsec: u32 = 0,
    wpa_auth: u32 = 0xffff,
    wpaie: [40]u8 = undefined,
    wpaie_len: usize = 0,
    pm: u32 = 99,
    roam_off: u32 = 0,
    join_asked: ?u8 = null,
    ev_flags: u16 = 0,
    ev_addr: [6]u8 = @splat(0),
    joined_to: u8 = 0,
    disassocs: u32 = 0,
    handshook: bool = false,
    keys: [4]Key = @splat(.{}),
    /// Send the first handshake message before the join's event.
    eapol_first: bool = false,
    w_buf: [bcm43.frame_max]u8 = undefined,
    w_len: usize = 0,
    sent_n: u32 = 0,
    bad_frames: u32 = 0,
    mac: [6]u8 = .{ 0x2c, 0xcf, 0x67, 0x10, 0x20, 0x30 },
    /// Corrupt the next frame's length check.
    corrupt_next: bool = false,
    /// Answer the next control message with the wrong request id first.
    stale_first: bool = false,

    pub fn ready(m: *Model) u8 {
        return if (m.running) 0x06 else 0x02;
    }
    pub fn tick(_: *Model, _: u32) void {}

    fn window(m: *Model) u32 {
        return (@as(u32, m.f1[0x0a] & 0x80) << 8) | (@as(u32, m.f1[0x0b]) << 16) | (@as(u32, m.f1[0x0c]) << 24);
    }

    pub fn regRead(m: *Model, func: u3, addr: u32) u8 {
        if (func == 0) return m.f0[addr & 0xff];
        if (func != 1) return 0;
        if (addr >= 0x10000) {
            const r = addr - 0x10000;
            if (r == 0x0e) {
                var v = m.f1[0x0e];
                m.clk_reads += 1;
                if (!m.present) return v;
                if (v & 0x1b != 0 and m.clk_reads > m.alp_after) v |= 0x40;
                if (v & 0x12 != 0 and m.running) v |= 0xc0;
                return v;
            }
            return m.f1[r & 31];
        }
        const a = m.window() | (addr & 0x7fff);
        return @truncate(m.bpRead(a & ~@as(u32, 3)) >> @intCast(8 * (a & 3)));
    }

    pub fn regWrite(m: *Model, func: u3, addr: u32, value: u8) void {
        if (func == 0) {
            m.f0[addr & 0xff] = value;
            return;
        }
        if (func != 1) return;
        if (addr >= 0x10000) {
            m.f1[(addr - 0x10000) & 31] = value;
            if (addr == 0x1000e) m.clk_reads = 0;
            return;
        }
        const a = m.window() | (addr & 0x7fff);
        if (a < 4) {
            m.vector[a] = value;
            return;
        }
        if (a >= ram_base and a < ram_base + ram_size) {
            m.ram[a - ram_base] = value;
            return;
        }
        const shift: u5 = @intCast(8 * (a & 3));
        m.wr_word = (m.wr_word & ~(@as(u32, 0xff) << shift)) | (@as(u32, value) << shift);
        if (a & 3 == 3) m.bpWrite(a & ~@as(u32, 3), m.wr_word);
    }

    fn bpRead(m: *Model, a: u32) u32 {
        if (!m.present) return 0xffff_ffff;
        if (a < 4) return std.mem.readInt(u32, &m.vector, .little);
        if (a >= ram_base and a < ram_base + ram_size) return std.mem.readInt(u32, m.ram[a - ram_base ..][0..4], .little);
        if (a >= erom_base and a < erom_base + erom.len * 4) return erom[(a - erom_base) / 4];
        return switch (a) {
            cc_base + 0x00 => if (m.blank_id) 0xffff_ffff else 0x1406_4345, // 4345 rev 6, four cores, AXI
            cc_base + 0xac => 0,
            cc_base + 0xfc => erom_base,
            cc_base + 0x600 => m.pmu_control,
            cc_base + 0x604 => 24,
            cc_base + 0x650 => m.chipctl_addr,
            cc_base + 0x654 => if (m.chipctl_addr == 3 and m.sr_capable) 0x4 else 0,
            arm_base + 0x04 => 0x01,
            arm_base + 0x40 => m.bank,
            arm_base + 0x44 => 99, // one bank of 100 x 8 KiB
            arm_base + wrap_off + 0x408 => m.arm_ioctl,
            arm_base + wrap_off + 0x800 => m.arm_reset,
            d11_base + wrap_off + 0x408 => m.d11_ioctl,
            d11_base + wrap_off + 0x800 => m.d11_reset,
            sd_base + 0x20 => m.intstatus,
            sd_base + 0x24 => m.hostintmask,
            sd_base + 0x4c => m.mailbox_data,
            else => 0,
        };
    }

    fn bpWrite(m: *Model, a: u32, v: u32) void {
        switch (a) {
            cc_base + 0x600 => m.pmu_control = v,
            cc_base + 0x650 => m.chipctl_addr = v,
            arm_base + 0x40 => m.bank = v,
            arm_base + wrap_off + 0x408 => {
                m.arm_ioctl = v;
                m.cpuMaybe();
            },
            arm_base + wrap_off + 0x800 => {
                m.arm_reset = v & 1;
                m.cpuMaybe();
            },
            d11_base + wrap_off + 0x408 => m.d11_ioctl = v,
            d11_base + wrap_off + 0x800 => m.d11_reset = v & 1,
            sd_base + 0x20 => m.intstatus &= ~v,
            sd_base + 0x24 => m.hostintmask = v,
            sd_base + 0x40 => {
                if (v == 2) m.acks += 1;
                if (v == 1) m.naks += 1;
            },
            sd_base + 0x48 => m.version_told = v,
            else => {},
        }
    }

    /// The processor runs from the moment it is out of reset, clocked
    /// and not held.
    fn cpuMaybe(m: *Model) void {
        const free = m.arm_reset == 0 and m.arm_ioctl & 0x20 == 0 and m.arm_ioctl & 1 != 0;
        if (free and !m.cpu_free) m.cpuStart();
        m.cpu_free = free;
    }

    /// The processor let go: the firmware runs if it is the firmware,
    /// where it should be, with its settings above it.
    fn cpuStart(m: *Model) void {
        m.start_tried += 1;
        if (m.want_fw.len == 0) return;
        if (!std.mem.eql(u8, m.ram[0..m.want_fw.len], m.want_fw)) return;
        if (!std.mem.eql(u8, &m.vector, m.want_fw[0..4])) return;
        if (!std.mem.eql(u8, m.ram[ram_size - m.want_nv.len ..], m.want_nv)) return;
        m.running = true;
        m.mailbox_data = (4 << 16) | 0x2 | 0x8;
        m.intstatus |= 0x80;
    }

    // Function 2: frames.

    /// Function 2 is a pipe: a frame may come in more than one
    /// command (whole blocks, then the rest).
    pub fn runWrite(m: *Model, func: u3, addr: u32, part: []const u8, incr: bool) bool {
        if (func != 2) {
            for (part, 0..) |b, i| m.regWrite(func, if (incr) addr + @as(u32, @intCast(i)) else addr, b);
            return true;
        }
        if (m.w_len + part.len > m.w_buf.len) {
            m.bad_frames += 1;
            m.w_len = 0;
            return true;
        }
        @memcpy(m.w_buf[m.w_len..][0..part.len], part);
        m.w_len += part.len;
        const whole: usize = std.mem.readInt(u16, m.w_buf[0..2], .little);
        if (m.w_len < ((whole + 3) & ~@as(usize, 3))) return true;
        const buf = m.w_buf[0..m.w_len];
        m.w_len = 0;
        if (!m.running or addr < 0x8000 or m.window() != cc_base or buf.len < 12 or buf.len % 4 != 0) {
            m.bad_frames += 1;
            return true;
        }
        const len: usize = std.mem.readInt(u16, buf[0..2], .little);
        const chk = std.mem.readInt(u16, buf[2..4], .little);
        const room: u8 = if (m.told_max) |t| t -% buf[4] else 1;
        if (@as(u16, @intCast(len)) ^ chk != 0xffff or len > buf.len or buf.len - len > 3 or buf[4] != m.host_seq or
            buf[7] != 12 or room == 0 or room & 0x80 != 0)
        {
            m.bad_frames += 1;
            return true;
        }
        m.host_seq +%= 1;
        const payload = buf[12..len];
        switch (buf[5] & 0xf) {
            0 => m.controlIn(payload),
            2 => {
                @memcpy(m.sent.bytes[0..payload.len], payload);
                m.sent.len = payload.len;
                m.sent_n += 1;
                // The access point's side of the handshake.
                if (payload.len > 18 and std.mem.readInt(u16, payload[16..18], .big) == 0x888e and std.mem.eql(u8, payload[4..10], &ap_wpa2)) {
                    const body = payload[18..];
                    if (std.mem.eql(u8, body, &wpa.unhex(wpa.ref_m2))) m.pushEapol(&wpa.unhex(wpa.ref_m3));
                    if (std.mem.eql(u8, body, &wpa.unhex(wpa.ref_m4))) m.handshook = true;
                }
            },
            else => m.bad_frames += 1,
        }
        return true;
    }

    fn controlIn(m: *Model, p: []const u8) void {
        if (p.len < 16) {
            m.bad_frames += 1;
            return;
        }
        const cmd = std.mem.readInt(u32, p[0..4], .little);
        const len: usize = std.mem.readInt(u32, p[4..8], .little);
        const flags = std.mem.readInt(u32, p[8..12], .little);
        if (16 + len != p.len) {
            m.bad_frames += 1;
            return;
        }
        const body = p[16..];
        var out: [1600]u8 = undefined;
        @memcpy(out[0..p.len], p);
        var status: i32 = 0;
        const set = flags & 2 != 0;
        if (cmd == bcm43.c_get_var and !set) {
            const name = std.mem.sliceTo(body, 0);
            const answer = out[16..][0..len];
            @memset(answer, 0);
            if (std.mem.eql(u8, name, "ver")) {
                const v = "wl0: Jan  1 2026 00:00:00 version 7.45.999 (model) FWID 01-0\n";
                @memcpy(answer[0..@min(v.len, len)], v[0..@min(v.len, len)]);
            } else if (std.mem.eql(u8, name, "cur_etheraddr")) {
                if (len >= 6) @memcpy(answer[0..6], &m.mac) else status = -14;
            } else status = -23;
        } else if (cmd == bcm43.c_set_var and set) {
            const name = std.mem.sliceTo(body, 0);
            const value = body[@min(name.len + 1, body.len)..];
            if (std.mem.eql(u8, name, "clmload")) {
                status = m.clmIn(value);
            } else if (std.mem.eql(u8, name, "event_msgs")) {
                @memcpy(m.event_mask[0..@min(value.len, 18)], value[0..@min(value.len, 18)]);
            } else if (std.mem.eql(u8, name, "wsec") and value.len == 4) {
                m.wsec = std.mem.readInt(u32, value[0..4], .little);
            } else if (std.mem.eql(u8, name, "wpa_auth") and value.len == 4) {
                m.wpa_auth = std.mem.readInt(u32, value[0..4], .little);
            } else if (std.mem.eql(u8, name, "roam_off") and value.len == 4) {
                m.roam_off = std.mem.readInt(u32, value[0..4], .little);
            } else if (std.mem.eql(u8, name, "wpaie") and value.len <= 40) {
                @memcpy(m.wpaie[0..value.len], value);
                m.wpaie_len = value.len;
            } else if (std.mem.eql(u8, name, "wsec_key")) {
                const idx = if (value.len == 164) std.mem.readInt(u32, value[0..4], .little) else 99;
                if (idx > 3 or std.mem.readInt(u32, value[4..8], .little) != 16) status = -2 else {
                    m.keys[idx] = .{
                        .set = true,
                        .key = value[8..24].*,
                        .ea = value[156..162].*,
                        .algo = std.mem.readInt(u32, value[112..116], .little),
                        .rsc_set = std.mem.readInt(u32, value[132..136], .little) != 0,
                        .rsc_hi = std.mem.readInt(u32, value[140..144], .little),
                        .rsc_lo = std.mem.readInt(u16, value[144..146], .little),
                    };
                }
            } else if (std.mem.eql(u8, name, "escan")) {
                if (value.len == 72 and std.mem.readInt(u32, value[0..4], .little) == 1 and value[50] == 2) m.scan_asked = true else status = -2;
            } else status = -23;
        } else if (cmd == bcm43.c_up and set) {
            m.up = true;
        } else if ((cmd == bcm43.c_set_infra or cmd == bcm43.c_set_auth) and set and len == 4) {
            // Nothing to keep: infrastructure, open authentication.
        } else if (cmd == bcm43.c_set_pm and set and len == 4) {
            m.pm = std.mem.readInt(u32, body[0..4], .little);
        } else if (cmd == bcm43.c_set_ssid and set and (len == 36 or len == 52)) {
            const n: usize = std.mem.readInt(u32, body[0..4], .little);
            const name = body[4..][0..@min(n, 32)];
            const rsn_ok = m.wsec == 4 and m.wpa_auth == 0x80 and std.mem.eql(u8, m.wpaie[0..m.wpaie_len], &wpa.rsn_ie);
            var which: u8 = if (std.mem.eql(u8, name, "moss-test-ap") and rsn_ok) 1 else if (std.mem.eql(u8, name, "open cafe") and m.wsec == 0 and m.wpa_auth == 0 and m.wpaie_len == 0) 2 else 0;
            if (len == 52) {
                // One access point: its address, and one channel word,
                // the one its scan result carried.
                m.joins_by_address += 1;
                const ap = if (which == 2) ap_open else ap_wpa2;
                const channel: u16 = if (which == 2) 6 else 36;
                if (!std.mem.eql(u8, body[36..42], &ap) or std.mem.readInt(u32, body[44..48], .little) != 1 or
                    std.mem.readInt(u16, body[48..50], .little) != (0xe000 | (channel + 6))) which = 0;
            } else {
                m.joins_by_name += 1;
                // The loudest of that name is the decoy, and it will
                // not have a station that asks for WPA2.
                if (m.decoy and which == 1) which = 0;
            }
            if (len == 52 and m.refuse_joins > 0) {
                m.refuse_joins -= 1;
                which = 0;
            }
            m.join_asked = which;
        } else if (cmd == bcm43.c_disassoc and set) {
            m.joined_to = 0;
            m.disassocs += 1;
        } else if (cmd == bcm43.c_get_bss_info and !set and len >= 300) {
            const answer = out[16..][0..len];
            @memset(answer, 0);
            if (m.joined_to == 0) status = -1 else {
                const n = bssInfo(answer[4..], if (m.joined_to == 1) ap_wpa2 else ap_open, if (m.joined_to == 1) "moss-test-ap" else "open cafe", 36, -48, m.joined_to == 1);
                std.mem.writeInt(u32, answer[0..4], @intCast(n), .little);
            }
        } else if (cmd == bcm43.c_get_rate and !set and len >= 4) {
            // 433.5 Mb/s: one stream of 802.11ac, 80 MHz, a short guard.
            std.mem.writeInt(u32, out[16..20], if (m.joined_to == 0) 0 else 867, .little);
        } else status = -23;

        if (m.stale_first) {
            m.stale_first = false;
            var stale = out;
            std.mem.writeInt(u32, stale[8..12], (flags & 0xffff) | (@as(u32, 0x7777) << 16), .little);
            m.push(0, stale[0..p.len]);
        }
        std.mem.writeInt(u32, out[8..12], flags | @as(u32, if (status != 0) 1 else 0), .little);
        std.mem.writeInt(u32, out[12..16], @bitCast(status), .little);
        m.push(0, out[0..p.len]);
        // A join's outcome follows its acknowledgement: the event,
        // the link, and for a WPA2 network the handshake's first frame.
        if (m.join_asked) |which| {
            m.join_asked = null;
            m.joined_to = which;
            m.handshook = false;
            if (which == 0) {
                m.pushEventFrom(0, 3, 0, @splat(0));
            } else {
                const ap = if (which == 1) ap_wpa2 else ap_open;
                if (which == 1 and m.eapol_first) m.pushEapol(&wpa.unhex(wpa.ref_m1));
                m.pushEventFrom(16, 0, 1, ap);
                m.pushEventFrom(0, 0, 0, ap);
                if (which == 1 and !m.eapol_first) m.pushEapol(&wpa.unhex(wpa.ref_m1));
            }
        }
        // A scan's results follow its acknowledgement, if the host
        // asked to be told of them.
        if (m.scan_asked) {
            m.scan_asked = false;
            if (m.event_mask[69 / 8] & (1 << (69 % 8)) != 0) {
                if (m.decoy) m.pushScanResult(.{ 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x09 }, "moss-test-ap", 11, -20, false);
                m.pushScanResult(.{ 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x01 }, "moss-test-ap", 36, -48, true);
                m.pushScanResult(.{ 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x02 }, "open cafe", 6, -71, false);
                m.pushEvent(69, 0, &.{});
            }
        }
    }

    fn clmIn(m: *Model, v: []const u8) i32 {
        if (v.len < 12) return -14;
        const flag = std.mem.readInt(u16, v[0..2], .little);
        const kind = std.mem.readInt(u16, v[2..4], .little);
        const n: usize = std.mem.readInt(u32, v[4..8], .little);
        if (flag >> 12 != 1 or kind != 2 or n > 1400 or 12 + n > v.len) return -2;
        if (flag & 2 != 0) {
            if (m.clm_begun) return -2;
            m.clm_begun = true;
        } else if (!m.clm_begun) return -2;
        if (m.clm_ended) return -2;
        @memcpy(m.clm[m.clm_len..][0..n], v[12..][0..n]);
        m.clm_len += n;
        if (flag & 4 != 0) m.clm_ended = true;
        return 0;
    }

    /// An event frame: the data header, an Ethernet header of the
    /// firmware's type, Broadcom's header, the event, its data.
    /// A frame from the access point: one of the handshake's.
    pub fn pushEapol(m: *Model, body: []const u8) void {
        var f: [400]u8 = @splat(0);
        f[0] = 0x20;
        @memcpy(f[4..10], &m.mac);
        @memcpy(f[10..16], &ap_wpa2);
        std.mem.writeInt(u16, f[16..18], 0x888e, .big);
        @memcpy(f[18..][0..body.len], body);
        m.push(2, f[0 .. 18 + body.len]);
    }

    /// An event with no data, its flags and whose it is given.
    pub fn pushEventFrom(m: *Model, kind: u32, status: u32, flags: u16, from: [6]u8) void {
        m.ev_flags = flags;
        m.ev_addr = from;
        m.pushEvent(kind, status, &.{});
        m.ev_flags = 0;
        m.ev_addr = @splat(0);
    }

    pub fn pushEvent(m: *Model, kind: u32, status: u32, data: []const u8) void {
        var f: [1200]u8 = @splat(0);
        f[0] = 0x20;
        const e = f[4..];
        std.mem.writeInt(u16, e[26..28], m.ev_flags, .big);
        @memcpy(e[48..54], &m.ev_addr);
        @memcpy(e[6..12], &m.mac);
        std.mem.writeInt(u16, e[12..14], 0x886c, .big);
        e[19..22].* = .{ 0x00, 0x10, 0x18 };
        std.mem.writeInt(u16, e[22..24], 1, .big);
        std.mem.writeInt(u16, e[24..26], 2, .big);
        std.mem.writeInt(u32, e[28..32], kind, .big);
        std.mem.writeInt(u32, e[32..36], status, .big);
        std.mem.writeInt(u32, e[44..48], @intCast(data.len), .big);
        @memcpy(e[72..][0..data.len], data);
        m.push(1, f[0 .. 4 + 72 + data.len]);
    }

    fn pushScanResult(m: *Model, bssid: [6]u8, ssid: []const u8, channel: u8, rssi: i16, wpa2: bool) void {
        var d: [400]u8 = @splat(0);
        const n = bssInfo(d[12..], bssid, ssid, channel, rssi, wpa2);
        std.mem.writeInt(u32, d[0..4], @intCast(12 + n), .little);
        std.mem.writeInt(u32, d[4..8], 109, .little);
        std.mem.writeInt(u16, d[8..10], 0x1234, .little);
        std.mem.writeInt(u16, d[10..12], 1, .little);
        m.pushEvent(69, 8, d[0 .. 12 + n]);
    }

    /// A frame for the host: `payload` on `channel`, the header's
    /// payload offset two past the header to prove it is read.
    pub fn push(m: *Model, channel: u8, payload: []const u8) void {
        const f = &m.queue[(m.q_head + m.q_len) % m.queue.len];
        const doff = 14;
        const len = doff + payload.len;
        std.mem.writeInt(u16, f.bytes[0..2], @intCast(len), .little);
        std.mem.writeInt(u16, f.bytes[2..4], ~@as(u16, @intCast(len)) ^ @as(u16, if (m.corrupt_next) 0x10 else 0), .little);
        m.corrupt_next = false;
        f.bytes[4] = m.my_seq;
        m.my_seq +%= 1;
        f.bytes[5] = channel;
        f.bytes[6] = 0;
        f.bytes[7] = doff;
        f.bytes[8] = 0;
        f.bytes[9] = m.host_seq +% m.credit;
        m.told_max = f.bytes[9];
        @memset(f.bytes[10..14], 0);
        @memcpy(f.bytes[doff..][0..payload.len], payload);
        f.len = len;
        m.q_len += 1;
        m.intstatus |= 0x40;
    }

    /// Frames sent as one, as the firmware does unasked: a descriptor
    /// of the room each takes (padded to 16), then the superframe.
    pub fn pushGlom(m: *Model, channels: []const u8, payloads: []const []const u8) void {
        var desc: [64]u8 = undefined;
        var sup: [1900]u8 = @splat(0);
        var at: usize = 0;
        for (channels, payloads, 0..) |ch, p, i| {
            const lead: usize = if (i == 0) 12 else 0;
            const sub = sup[at + lead ..];
            const len = 12 + p.len;
            std.mem.writeInt(u16, sub[0..2], @intCast(len), .little);
            std.mem.writeInt(u16, sub[2..4], ~@as(u16, @intCast(len)), .little);
            sub[4] = m.my_seq +% @as(u8, @intCast(i));
            sub[5] = ch;
            sub[7] = 12;
            sub[9] = m.host_seq +% m.credit;
            @memcpy(sub[12..][0..p.len], p);
            const room = (lead + len + 15) & ~@as(usize, 15);
            std.mem.writeInt(u16, desc[2 * i ..][0..2], @intCast(room), .little);
            at += room;
        }
        m.push(0x83, desc[0 .. 2 * channels.len]);
        // push() leaves two bytes between header and payload; the
        // superframe's own header is the 12 its first room allows for.
        m.push(3, sup[14..at]);
        const f = &m.queue[(m.q_head + m.q_len - 1) % m.queue.len];
        @memcpy(f.bytes[12..at], sup[12..at]);
        f.bytes[7] = 12;
        std.mem.writeInt(u16, f.bytes[0..2], @intCast(at), .little);
        std.mem.writeInt(u16, f.bytes[2..4], ~@as(u16, @intCast(at)), .little);
        f.len = at;
        m.my_seq +%= @intCast(channels.len - 1);
    }

    pub fn fifoRead(m: *Model, func: u3, addr: u32, buf: []u8) bool {
        @memset(buf, 0);
        if (func != 2 or addr != 0x8000 or m.window() != cc_base) return false;
        if (m.q_len == 0) return true;
        const f = &m.queue[m.q_head];
        const n = @min(buf.len, f.len - @min(m.rd_at, f.len));
        @memcpy(buf[0..n], f.bytes[m.rd_at..][0..n]);
        m.rd_at += buf.len;
        if (m.rd_at >= f.len) {
            m.rd_at = 0;
            m.q_head = (m.q_head + 1) % m.queue.len;
            m.q_len -= 1;
        }
        return true;
    }
};

/// One network's record as the firmware gives it; its length.
fn bssInfo(b: []u8, bssid: [6]u8, ssid: []const u8, channel: u8, rssi: i16, wpa2: bool) usize {
    const rsn = [_]u8{ 0x30, 20, 1, 0, 0x00, 0x0f, 0xac, 4, 1, 0, 0x00, 0x0f, 0xac, 4, 1, 0, 0x00, 0x0f, 0xac, 2, 0x0c, 0 };
    // Its "HT capabilities" and "VHT capabilities", their contents
    // unread: an 802.11ac access point.
    const caps = [_]u8{45} ++ [_]u8{26} ++ [_]u8{0} ** 26 ++ [_]u8{191} ++ [_]u8{12} ++ [_]u8{0} ** 12;
    const ies_len: usize = 2 + ssid.len + (if (wpa2) rsn.len else 0) + caps.len;
    std.mem.writeInt(u32, b[0..4], 109, .little);
    std.mem.writeInt(u32, b[4..8], @intCast(128 + ies_len), .little);
    @memcpy(b[8..14], &bssid);
    std.mem.writeInt(u16, b[16..18], if (wpa2) 0x0411 else 0x0401, .little);
    b[18] = @intCast(ssid.len);
    @memcpy(b[19..][0..ssid.len], ssid);
    std.mem.writeInt(u16, b[72..74], 0xe000 | @as(u16, channel + 6), .little); // 5 GHz, 80 MHz wide, by its centre
    std.mem.writeInt(u16, b[78..80], @bitCast(rssi), .little);
    b[81] = 1;
    b[88] = channel;
    std.mem.writeInt(u16, b[116..118], 128, .little);
    std.mem.writeInt(u32, b[120..124], @intCast(ies_len), .little);
    b[128] = 0;
    b[129] = @intCast(ssid.len);
    @memcpy(b[130..][0..ssid.len], ssid);
    if (wpa2) @memcpy(b[130 + ssid.len ..][0..rsn.len], &rsn);
    @memcpy(b[128 + ies_len - caps.len ..][0..caps.len], &caps);
    return 128 + ies_len;
}

const Host = sdio.TestCard(Model);
const Chip = bcm43.Chip(Host);

const Sink = struct {
    events: u32 = 0,
    datas: u32 = 0,
    last: [256]u8 = undefined,
    last_len: usize = 0,

    pub fn event(s: *Sink, p: []const u8) void {
        s.events += 1;
        s.keep(p);
    }
    pub fn data(s: *Sink, p: []const u8) void {
        s.datas += 1;
        s.keep(p);
    }
    fn keep(s: *Sink, p: []const u8) void {
        s.last_len = @min(p.len, s.last.len);
        @memcpy(s.last[0..s.last_len], p[0..s.last_len]);
    }
};

const Rig = struct {
    model: Model,
    host: Host,
    chip: Chip,
    fw: []u8,
    nv: [512]u8,
    nv_len: usize,

    const settings =
        \\# a board's settings
        \\manfid=0x2d0
        \\boardtype=0x06e4
        \\
        \\  ccode=GB   # not a comment: part of the value, as Linux keeps it
        \\boardflags3=0x44200100
        \\not a setting
        \\RAW1=dropped
        \\
    ;

    fn make(fw_len: usize) !*Rig {
        const r = try testing.allocator.create(Rig);
        const ram = try testing.allocator.alloc(u8, ram_size);
        @memset(ram, 0);
        r.fw = try testing.allocator.alloc(u8, fw_len);
        var prng = std.Random.DefaultPrng.init(fw_len);
        prng.random().bytes(r.fw);
        r.model = .{ .ram = ram };
        r.host = .{ .dev = &r.model };
        const nv = bcm43.nvram(settings, &r.nv).?;
        r.nv_len = nv.len;
        r.model.want_fw = r.fw;
        r.model.want_nv = r.nv[0..r.nv_len];
        return r;
    }

    fn free(r: *Rig) void {
        testing.allocator.free(r.model.ram);
        testing.allocator.free(r.fw);
        testing.allocator.destroy(r);
    }

    fn up(r: *Rig) !void {
        try r.chip.attach(&r.host);
        var scratch: [600]u8 = undefined;
        try r.chip.download(r.fw, settings, &scratch);
        try r.chip.start();
    }
};

test "the settings text becomes what the firmware reads" {
    var out: [512]u8 = undefined;
    const nv = bcm43.nvram(Rig.settings, &out).?;
    const want = "manfid=0x2d0\x00boardtype=0x06e4\x00ccode=GB   # not a comment: part of the value, as Linux keeps it\x00boardflags3=0x44200100\x00boardrev=0xff\x00";
    try testing.expectEqualSlices(u8, want, nv[0..want.len]);
    try testing.expect(nv.len % 4 == 0);
    // Zeros to a word boundary (one at least), then the length in
    // words with its complement above it.
    const padded = nv.len - 4;
    try testing.expect(padded > want.len and padded - want.len <= 4);
    for (nv[want.len..padded]) |b| try testing.expectEqual(@as(u8, 0), b);
    const token = std.mem.readInt(u32, nv[padded..][0..4], .little);
    try testing.expectEqual(@as(u32, @intCast(padded / 4)), token & 0xffff);
    try testing.expectEqual(~(token & 0xffff) & 0xffff, token >> 16);

    try testing.expect(bcm43.nvram("# nothing\n\n", &out) == null);
    var small: [16]u8 = undefined;
    try testing.expect(bcm43.nvram(Rig.settings, &small) == null);
    // A board's own revision is kept, not added to.
    const own = bcm43.nvram("boardrev=0x1101\n", &out).?;
    try testing.expectEqualSlices(u8, "boardrev=0x1101\x00", own[0..16]);
    try testing.expect(std.mem.indexOf(u8, own, "0xff") == null);
}

test "a chip is found: its identity, its cores, its memory, its processor held" {
    const r = try Rig.make(64);
    defer r.free();
    try r.chip.attach(&r.host);
    const c = &r.chip;
    try testing.expectEqual(@as(u16, 0x4345), c.id);
    try testing.expectEqual(@as(u8, 6), c.rev);
    try testing.expectEqual(cc_base, c.cc.base);
    try testing.expectEqual(@as(u8, 49), c.cc.rev);
    try testing.expectEqual(arm_base, c.arm.base);
    try testing.expectEqual(arm_base + wrap_off, c.arm.wrap);
    try testing.expectEqual(sd_base, c.sdiod.base);
    try testing.expectEqual(d11_base + wrap_off, c.d11.wrap);
    try testing.expectEqual(cc_base, c.pmu.base);
    try testing.expectEqual(ram_size, c.ram_size);
    // Clocked, out of reset, halted; the radio's core still in reset.
    try testing.expectEqual(@as(u32, 0x21), r.model.arm_ioctl);
    try testing.expectEqual(@as(u32, 0), r.model.arm_reset);
    try testing.expectEqual(@as(u32, 1), r.model.d11_reset);
    try testing.expectEqual(@as(u32, 0), r.model.start_tried);
    try testing.expectEqual(@as(u8, 1), r.model.f1[0x1f] & 1);
    try testing.expectEqual(@as(u8, 2), r.model.f0[0xf1] & 2);
    try testing.expectEqual(@as(u32, 2 << 13), r.model.pmu_control);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}

test "nothing there, a clock that never comes, a chip this driver does not know" {
    const r = try Rig.make(64);
    defer r.free();
    r.model.present = false;
    try testing.expectError(bcm43.Error.NoClock, r.chip.attach(&r.host));
    try testing.expectEqual(bcm43.Stage.clock, r.chip.stage);

    // The clock comes but the identity reads as all ones.
    r.model = .{ .ram = r.model.ram, .blank_id = true };
    r.host = .{ .dev = &r.model };
    try testing.expectError(bcm43.Error.NoChip, r.chip.attach(&r.host));
    try testing.expectEqual(bcm43.Stage.identity, r.chip.stage);
    try testing.expectEqual(@as(u32, 0xffff_ffff), r.chip.seen);
}

test "firmware is written, started, and answers" {
    const r = try Rig.make(100_003); // not a whole number of words
    defer r.free();
    try r.up();
    const c = &r.chip;
    try testing.expect(r.model.running and c.running);
    try testing.expectEqual(bcm43.Stage.ready, c.stage);
    try testing.expectEqual(@as(u32, 1), r.model.start_tried);
    try testing.expectEqual(@as(u32, 4 << 16), r.model.version_told);
    try testing.expectEqual(@as(u32, 0x2000_00f0), r.model.hostintmask);
    try testing.expectEqual(@as(u8, 0x60), r.model.f1[0x08]);
    try testing.expectEqual(@as(u8, 0xd0), r.model.f1[0x1d]);
    // Able to sleep and wake by itself: the clock forced the other way.
    try testing.expectEqual(@as(u8, 0x02), r.model.f1[0x0e]);
    try testing.expectEqual(@as(u8, 0x06), r.model.f0[0xf0]);

    var sink: Sink = .{};
    var ver: [128]u8 = undefined;
    const n = try c.getVar("ver", &ver, &sink);
    try testing.expect(std.mem.startsWith(u8, ver[0..n], "wl0: Jan  1 2026"));
    try testing.expectEqual(@as(u32, 1), r.model.acks); // the firmware's "ready" taken
    var mac: [6]u8 = undefined;
    try testing.expectEqual(@as(usize, 6), try c.getVar("cur_etheraddr", &mac, &sink));
    try testing.expectEqualSlices(u8, &r.model.mac, &mac);

    // The regulatory table, in four pieces.
    var clm: [4733]u8 = undefined;
    for (&clm, 0..) |*b, i| b.* = @truncate(i * 7);
    try c.loadClm(&clm, &sink);
    try testing.expect(r.model.clm_ended);
    try testing.expectEqualSlices(u8, &clm, r.model.clm[0..r.model.clm_len]);

    try c.setInt(bcm43.c_up, 1, &sink);
    try testing.expect(r.model.up);

    // What the firmware does not have, it says.
    try testing.expectError(bcm43.Error.Refused, c.getVar("nonesuch", &ver, &sink));
    try testing.expectEqual(@as(i32, -23), c.fw_status);
    // An answer to an older question is passed over for the right one.
    r.model.stale_first = true;
    try testing.expectEqual(@as(usize, 6), try c.getVar("cur_etheraddr", &mac, &sink));

    try testing.expectEqual(@as(u32, 0), r.model.bad_frames);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
    try testing.expectEqual(@as(u32, 0), c.rx_gaps);
}

test "frames to and from the network, events, and a frame that cannot be trusted" {
    const r = try Rig.make(4096);
    defer r.free();
    try r.up();
    const c = &r.chip;
    var sink: Sink = .{};
    var mac: [6]u8 = undefined;
    _ = try c.getVar("cur_etheraddr", &mac, &sink);

    var frame: [60]u8 = undefined;
    for (&frame, 0..) |*b, i| b.* = @truncate(i);
    try c.sendData(&frame);
    try testing.expectEqual(@as(u32, 1), r.model.sent_n);
    try testing.expectEqualSlices(u8, &.{ 0x20, 0, 0, 0 }, r.model.sent.bytes[0..4]);
    try testing.expectEqualSlices(u8, &frame, r.model.sent.bytes[4..r.model.sent.len]);

    // One of each coming in; the data frame with a word of padding
    // after its header, which the header says to pass over.
    var in: [200]u8 = undefined;
    in[0..4].* = .{ 0x20, 0, 0, 1 };
    in[4..8].* = .{ 9, 9, 9, 9 };
    for (in[8..], 0..) |*b, i| b.* = @truncate(i + 100);
    r.model.push(2, &in);
    in[3] = 0;
    r.model.push(1, in[0..40]);
    try testing.expectEqual(@as(u32, 2), try c.poll(&sink));
    try testing.expectEqual(@as(u32, 1), sink.datas);
    try testing.expectEqual(@as(u32, 1), sink.events);
    try testing.expectEqual(@as(usize, 36), sink.last_len);
    try testing.expectEqual(@as(u32, 0), try c.poll(&sink));

    // Three frames sent as one, as the firmware does unasked: each
    // comes out as itself.
    r.model.pushGlom(&.{ 1, 2, 1 }, &.{ in[0..40], in[0..120], in[0..60] });
    try testing.expectEqual(@as(u32, 2), try c.poll(&sink));
    try testing.expectEqual(@as(u32, 2), sink.datas);
    try testing.expectEqual(@as(u32, 3), sink.events);
    try testing.expectEqual(@as(usize, 56), sink.last_len);
    try testing.expectEqual(@as(u64, 3), c.glommed);
    try testing.expectEqual(@as(u32, 0), c.glom_lost);

    // The window: the firmware grants eight; the ninth frame waits.
    var sent: u32 = 0;
    while (c.sendData(&frame)) |_| sent += 1 else |e| try testing.expectEqual(bcm43.Error.NoCredit, e);
    try testing.expect(sent >= 1 and sent <= 8);
    r.model.push(2, in[0..40]);
    _ = try c.poll(&sink);
    try c.sendData(&frame);

    // A length that does not match its check: refused, the chip told
    // to drop it, and the next frame read normally.
    r.model.corrupt_next = true;
    r.model.push(2, in[0..40]);
    try testing.expectEqual(@as(u32, 0), try c.poll(&sink));
    try testing.expectEqual(@as(u32, 1), c.bad_frames);
    try testing.expectEqual(@as(u32, 1), r.model.naks);
    r.model.push(2, in[0..40]);
    try testing.expectEqual(@as(u32, 1), try c.poll(&sink));
    try testing.expectEqual(@as(u32, 0), r.model.bad_frames);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}

test "an image that is not the firmware does not start, and that is said" {
    const r = try Rig.make(4096);
    defer r.free();
    try r.chip.attach(&r.host);
    var scratch: [600]u8 = undefined;
    const other = try testing.allocator.dupe(u8, r.fw);
    defer testing.allocator.free(other);
    other[1000] ^= 1;
    try r.chip.download(other, Rig.settings, &scratch);
    try testing.expectEqual(@as(u32, 1), r.model.start_tried);
    try testing.expectError(bcm43.Error.FirmwareDead, r.chip.start());
    try testing.expectEqual(bcm43.Stage.full_clock, r.chip.stage);

    // One too large for the memory is refused before anything is written.
    const huge = try testing.allocator.alloc(u8, ram_size);
    defer testing.allocator.free(huge);
    try testing.expectError(bcm43.Error.NoRoom, r.chip.download(huge, Rig.settings, &scratch));
    try testing.expectError(bcm43.Error.BadSettings, r.chip.download(r.fw, "# empty\n", &scratch));
}

const ScanSink = struct {
    found: [4]struct { ssid: [32]u8 = undefined, ssid_len: usize = 0, channel: u8 = 0, rssi: i16 = 0, wpa2: bool = false } = @splat(.{}),
    n: usize = 0,
    done: bool = false,

    pub fn event(s: *ScanSink, frame: []const u8) void {
        const ev = bcm43.parseEvent(frame) orelse return;
        if (ev.kind != bcm43.ev_escan_result) return;
        if (ev.status == bcm43.status_success) {
            s.done = true;
            return;
        }
        const b = bcm43.parseScanResult(ev.data) orelse return;
        const f = &s.found[s.n];
        @memcpy(f.ssid[0..b.ssid.len], b.ssid);
        f.ssid_len = b.ssid.len;
        f.channel = b.channel;
        f.rssi = b.rssi;
        f.wpa2 = if (b.element(0x30)) |ie| (@import("wpa.zig").Network.parse(ie) orelse return).usable() else false;
        s.n += 1;
    }
    pub fn data(_: *ScanSink, _: []const u8) void {}
};

test "a scan: asked for, and the networks come back as events" {
    const r = try Rig.make(4096);
    defer r.free();
    try r.up();
    const c = &r.chip;
    var sink: ScanSink = .{};
    try c.setVar("event_msgs", &bcm43.eventMask(&.{ bcm43.ev_escan_result, bcm43.ev_link }), &sink);
    try testing.expectEqual(@as(u8, 1 << 5), r.model.event_mask[8]);
    try testing.expectEqual(@as(u8, 1), r.model.event_mask[2]);
    try c.setVar("escan", &bcm43.scanRequest(), &sink);
    var polls: u32 = 0;
    while (!sink.done and polls < 10) : (polls += 1) _ = try c.poll(&sink);
    try testing.expect(sink.done);
    try testing.expectEqual(@as(usize, 2), sink.n);
    try testing.expectEqualStrings("moss-test-ap", sink.found[0].ssid[0..sink.found[0].ssid_len]);
    try testing.expectEqual(@as(u8, 36), sink.found[0].channel);
    try testing.expectEqual(@as(i16, -48), sink.found[0].rssi);
    try testing.expect(sink.found[0].wpa2);
    try testing.expectEqualStrings("open cafe", sink.found[1].ssid[0..sink.found[1].ssid_len]);
    try testing.expect(!sink.found[1].wpa2);
    try testing.expectEqual(@as(u32, 0), r.model.bad_frames);

    // Not the firmware's: another type, another mark, cut short.
    var junk: [80]u8 = @splat(0);
    try testing.expect(bcm43.parseEvent(&junk) == null);
    try testing.expect(bcm43.parseEvent(junk[0..40]) == null);
    try testing.expect(bcm43.parseScanResult(junk[0..60]) == null);
}

// ------------------------------------------------------- the station

const wifista = @import("wifista.zig");
const Station = wifista.Station(Host);

fn fixedNonce(out: *[32]u8) bool {
    out.* = wpa.t_snonce;
    return true;
}

const Up = struct {
    frames: u32 = 0,
    last: [64]u8 = undefined,
    fn frame(u: *Up, f: []const u8) void {
        u.frames += 1;
        @memcpy(u.last[0..@min(f.len, 64)], f[0..@min(f.len, 64)]);
    }
};

fn stationRig() !struct { r: *Rig, s: Station } {
    const r = try Rig.make(4096);
    errdefer r.free();
    // The address the reference handshake was made for.
    r.model.mac = wpa.t_spa;
    try r.up();
    var q: Sink = .{};
    try r.chip.setInt(bcm43.c_up, 1, &q);
    const s = try Station.start(&r.chip, fixedNonce);
    return .{ .r = r, .s = s };
}

test "a station joins a WPA2 network: the handshake, both keys, then frames" {
    var rig = try stationRig();
    const r = rig.r;
    defer r.free();
    const s = &rig.s;
    s.chip = &r.chip;
    var up: Up = .{};
    try testing.expectEqualSlices(u8, &wpa.t_spa, &s.mac);
    try testing.expectEqual(@as(u32, 0), r.model.pm);
    try testing.expectEqual(@as(u32, 1), r.model.roam_off);

    // A scan fills the table.
    try s.scan(0);
    var t: u64 = 0;
    while (s.scanning and t < 100) : (t += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expect(!s.scanning);
    try testing.expectEqual(@as(usize, 2), s.n_nets);
    try testing.expectEqualStrings("moss-test-ap", s.nets[0].name());
    try testing.expectEqual(wifista.Security.wpa2, s.nets[0].security);
    try testing.expectEqual(wifista.Security.open, s.nets[1].security);

    // Nothing goes out before the network has taken the station.
    var frame: [60]u8 = @splat(0x55);
    try testing.expect(!s.send(&frame));

    s.join("moss-test-ap", wpa.unhex(wpa.ref_pmk), t);
    try testing.expectEqual(wifista.State.joining, s.state);
    while (s.state != .joined and t < 200) : (t += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);
    try testing.expect(r.model.handshook);
    try testing.expectEqualSlices(u8, &ap_wpa2, &s.bssid);
    try testing.expectEqual(@as(u8, 36), s.channel);

    // The key between the two, to the access point's address; the
    // group key at its own index with the count it had reached.
    const pk = r.model.keys[0];
    try testing.expect(pk.set and pk.algo == 4 and !pk.rsc_set);
    try testing.expectEqualSlices(u8, &wpa.unhex(wpa.ref_tk), &pk.key);
    try testing.expectEqualSlices(u8, &ap_wpa2, &pk.ea);
    const gk = r.model.keys[1];
    try testing.expect(gk.set and gk.rsc_set);
    try testing.expectEqual(@as(u8, 0x10), gk.key[0]);
    try testing.expectEqualSlices(u8, &@as([6]u8, @splat(0)), &gk.ea);
    // The count 09 07 05 03 01 00, lowest byte first.
    try testing.expectEqual(@as(u16, 0x0709), gk.rsc_lo);
    try testing.expectEqual(@as(u32, 0x00010305), gk.rsc_hi);

    // Frames both ways now; the handshake's never reached the stack.
    try testing.expectEqual(@as(u32, 0), up.frames);
    try testing.expect(s.send(&frame));
    var in: [80]u8 = @splat(0);
    in[0] = 0x20;
    in[16] = 0x08;
    r.model.push(2, &in);
    _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(@as(u32, 1), up.frames);

    // A new group key while joined.
    r.model.pushEapol(&wpa.unhex(wpa.ref_g1));
    _ = s.poll(t, &up, Up.frame);
    try testing.expect(r.model.keys[2].set);
    try testing.expectEqual(@as(u8, 0x70), r.model.keys[2].key[0]);
    try testing.expectEqual(wifista.State.joined, s.state);

    // What the link is: the standard and the width as the access
    // point's record gave them, the rate as the chip says it now.
    try testing.expectEqual(bcm43.Standard.ac, s.standard);
    try testing.expectEqual(@as(u8, 80), bcm43.widthMhz(s.chanspec));
    try testing.expectEqual(@as(u32, 867), s.rate());

    // The network goes: said, and joined again after a while, with
    // the same key, the handshake from the start.
    r.model.pushEventFrom(16, 0, 0, ap_wpa2);
    _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.idle, s.state);
    try testing.expectEqual(wifista.Why.lost, s.why);
    try testing.expect(!s.send(&frame));
    _ = s.poll(t + 1000, &up, Up.frame);
    try testing.expectEqual(wifista.State.idle, s.state);
    t += 6000;
    r.model.handshook = false;
    var n: u32 = 0;
    while (s.state != .joined and n < 100) : (n += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);
    try testing.expect(r.model.handshook);

    // Leaving stays left.
    s.leave();
    try testing.expectEqual(wifista.Why.left, s.why);
    try testing.expect(r.model.disassocs >= 1);
    _ = s.poll(t + 60_000, &up, Up.frame);
    try testing.expectEqual(wifista.State.idle, s.state);
    try testing.expect(s.pmk == null);
    try testing.expectEqual(@as(u32, 0), r.model.bad_frames);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}

test "a station: the first handshake frame before the join is said, the wrong passphrase, no such network, an open one" {
    var rig = try stationRig();
    const r = rig.r;
    defer r.free();
    const s = &rig.s;
    s.chip = &r.chip;
    var up: Up = .{};
    var t: u64 = 0;

    // The access point's first frame can beat the firmware's word
    // that the join worked: it is kept until then.
    r.model.eapol_first = true;
    s.join("moss-test-ap", wpa.unhex(wpa.ref_pmk), t);
    while (s.state != .joined and t < 100) : (t += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);
    r.model.eapol_first = false;

    // The wrong passphrase: the access point never sends its third
    // message; after a while that is the answer, and it is not tried
    // again on its own.
    var wrong = wpa.unhex(wpa.ref_pmk);
    wrong[0] ^= 1;
    s.join("moss-test-ap", wrong, t);
    var n: u32 = 0;
    while (n < 50) : (n += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.handshake, s.state);
    try testing.expect(!r.model.handshook);
    t += 11_000;
    _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.idle, s.state);
    try testing.expectEqual(wifista.Why.refused, s.why);
    try testing.expect(!s.want and s.pmk == null);
    _ = s.poll(t + 60_000, &up, Up.frame);
    try testing.expectEqual(wifista.State.idle, s.state);

    // No network of that name: said, and looked for again later.
    s.join("nowhere", null, t);
    n = 0;
    while (s.state != .idle and n < 50) : (n += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.Why.not_found, s.why);
    try testing.expect(s.want);
    const joins = s.joins;
    _ = s.poll(t + 6000, &up, Up.frame);
    try testing.expectEqual(joins + 1, s.joins);

    // An open network: joined when the firmware says so.
    t += 10_000;
    s.join("open cafe", null, t);
    n = 0;
    while (s.state != .joined and n < 50) : (n += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);
    try testing.expectEqualSlices(u8, &ap_open, &s.bssid);

    // A passphrase for a network that turns out to be open: refused
    // here, not joined in the clear.
    s.join("open cafe", wpa.unhex(wpa.ref_pmk), t);
    n = 0;
    while (s.state != .idle and n < 50) : (n += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.idle, s.state);
    try testing.expect(s.why == .not_found or s.why == .unsupported);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}

test "a station: of two access points with one name it joins the one it can, by address" {
    var rig = try stationRig();
    const r = rig.r;
    defer r.free();
    const s = &rig.s;
    s.chip = &r.chip;
    var up: Up = .{};
    var t: u64 = 0;

    // The louder of the two is not WPA2 with a passphrase. No scan
    // has been made: the join makes one, then chooses.
    r.model.decoy = true;
    s.join("moss-test-ap", wpa.unhex(wpa.ref_pmk), t);
    try testing.expect(s.seeking);
    while (s.state != .joined and t < 200) : (t += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);
    try testing.expectEqualSlices(u8, &ap_wpa2, &s.bssid);
    try testing.expectEqual(@as(usize, 3), s.n_nets);
    try testing.expectEqual(@as(u32, 0), r.model.joins_by_name);
    try testing.expectEqual(@as(u32, 1), r.model.joins_by_address);

    // Asked for as an open network, the name is there and is not
    // that: the decoy is open, but it is the model's WPA2 one that
    // answers to the name; a name heard only protected another way
    // is said to be so, and not asked for again.
    s.leave();
    t += 40_000;
    r.model.decoy = false;
    s.join("moss-test-ap", null, t);
    var n: u32 = 0;
    while (s.state != .idle and n < 100) : (n += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.Why.unsupported, s.why);
    try testing.expect(!s.want);
    try testing.expectEqual(@as(u32, 0), r.model.joins_by_name);
    try testing.expectEqual(@as(u32, 1), r.model.joins_by_address);

    // What a scan heard is used while it is fresh, and looked for
    // again when it is not.
    s.join("open cafe", null, t + 1000);
    try testing.expect(!s.seeking);
    n = 0;
    while (s.state != .joined and n < 100) : (n += 1) _ = s.poll(t + 1000, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);
    s.leave();
    s.join("open cafe", null, t + 100_000);
    try testing.expect(s.seeking);
    s.leave();
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}

test "a station: more frames than one look takes are taken by the next, with no new word from the chip" {
    var rig = try stationRig();
    const r = rig.r;
    defer r.free();
    const s = &rig.s;
    s.chip = &r.chip;
    var up: Up = .{};
    var t: u64 = 0;
    s.join("moss-test-ap", wpa.unhex(wpa.ref_pmk), t);
    while (s.state != .joined and t < 200) : (t += 1) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.State.joined, s.state);

    var in: [80]u8 = @splat(0);
    in[0] = 0x20;
    in[16] = 0x08;
    for (0..60) |_| r.model.push(2, &in);
    try testing.expectEqual(@as(u32, 50), s.poll(t, &up, Up.frame));
    try testing.expect(r.chip.more);
    try testing.expectEqual(@as(u32, 10), s.poll(t, &up, Up.frame));
    try testing.expectEqual(@as(u32, 0), s.poll(t, &up, Up.frame));
    try testing.expectEqual(@as(u32, 60), up.frames);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}

test "a station: an access point that was heard is asked again when the firmware says no, before anyone is told" {
    var rig = try stationRig();
    const r = rig.r;
    defer r.free();
    const s = &rig.s;
    s.chip = &r.chip;
    var up: Up = .{};
    var t: u64 = 0;

    // No once, then yes: joined, and it never showed as a failure.
    r.model.refuse_joins = 1;
    s.join("moss-test-ap", wpa.unhex(wpa.ref_pmk), t);
    var failed = false;
    while (s.state != .joined and t < 2000) : (t += 10) {
        _ = s.poll(t, &up, Up.frame);
        if (s.state == .idle) failed = true;
    }
    try testing.expectEqual(wifista.State.joined, s.state);
    try testing.expect(!failed);
    try testing.expectEqual(@as(u32, 1), s.join_noes);
    try testing.expectEqual(@as(u32, 3), s.last_no_status);
    try testing.expectEqual(@as(u32, 1), s.joins);
    try testing.expectEqual(@as(u32, 2), r.model.joins_by_address);

    // No every time: three asks, then said, and tried again later as
    // any network that did not answer is.
    s.leave();
    r.model.refuse_joins = 100;
    const asked = r.model.joins_by_address;
    s.join("moss-test-ap", wpa.unhex(wpa.ref_pmk), t);
    while (s.state != .idle and t < 6000) : (t += 10) _ = s.poll(t, &up, Up.frame);
    try testing.expectEqual(wifista.Why.not_found, s.why);
    try testing.expectEqual(asked + 3, r.model.joins_by_address);
    try testing.expect(s.want);
    try testing.expectEqual(@as(u32, 0), r.host.violations);
}
