//! A Wi-Fi station: what sits between a FullMAC chip's library and a
//! network stack. It scans and keeps what it found, joins a network by
//! name, does the WPA2 handshake (`wpa.zig`) with the frames the chip
//! hands up and installs the keys it yields, notices the link going,
//! and tries again when it was the network that went.
//!
//! It issues no register access and knows no bus. Today it speaks to
//! `bcm43.zig`'s chip (the Raspberry Pi 5's) and takes that firmware's
//! events as they are; a second chip family is where the handful of
//! calls it makes (`join`, `leave`, `currentBss`, `installKey`,
//! `sendData`, `poll`, a scan) become an interface.
//!
//! Nothing here blocks for long or keeps time: the caller says what
//! time it is on every call, and supplies the random bytes a handshake
//! needs. A frame that arrives while a command to the chip is being
//! answered cannot be handed up (there is nobody to hand it to), so
//! it is counted and dropped; the handshake's own frames are kept.

const std = @import("std");
const bcm43 = @import("bcm43.zig");
const wpa = @import("wpa.zig");

pub const State = enum(u8) { idle = 0, joining = 1, handshake = 2, joined = 3 };

/// Why the station is idle, when it did not start that way.
pub const Why = enum(u8) {
    none = 0,
    /// No network of that name answered.
    not_found = 1,
    /// The handshake did not complete: the passphrase is wrong, or
    /// the network turned this station away.
    refused = 2,
    /// It was joined and the network went.
    lost = 3,
    /// Asked to leave.
    left = 4,
    /// The network wants something this station does not do (not
    /// WPA2 with a passphrase, or open when a passphrase was given).
    unsupported = 5,
    /// The chip stopped answering or refused a command.
    chip = 6,
    /// What the network announced and what it sent in the handshake
    /// differ: something between changed one of them.
    tampered = 7,
};

pub const Security = enum(u8) { open = 0, wpa2 = 1, other = 2 };

pub const Net = struct {
    bssid: [6]u8 = @splat(0),
    ssid: [32]u8 = @splat(0),
    ssid_len: u8 = 0,
    channel: u8 = 0,
    /// The firmware's word for the channel, handed back to join it.
    chanspec: u16 = 0,
    rssi: i16 = 0,
    security: Security = .open,

    pub fn name(n: *const Net) []const u8 {
        return n.ssid[0..n.ssid_len];
    }
};

pub fn securityOf(b: bcm43.Bss) Security {
    if (b.element(0x30)) |ie| {
        const n = wpa.Network.parse(ie) orelse return .other;
        return if (n.usable()) .wpa2 else .other;
    }
    return if (b.capability & (1 << 4) != 0) .other else .open;
}

pub const max_nets = 24;
const join_ms = 15_000;
const handshake_ms = 10_000;
const scan_ms = 10_000;
const retry_ms = 5_000;
const bus_errors_max = 8;
/// How many more times an access point that was heard is asked when
/// the firmware says the join failed, and how long between.
const asks_more = 2;
const ask_again_ms = 300;
/// How long what a scan heard is taken as what is there.
const fresh_ms = 30_000;

pub fn Station(comptime Host: type) type {
    return struct {
        const Self = @This();
        pub const Chip = bcm43.Chip(Host);

        chip: *Chip,
        /// Fills 32 bytes nobody could guess; false when it cannot.
        random: *const fn (*[32]u8) bool,
        mac: [6]u8 = @splat(0),

        state: State = .idle,
        why: Why = .none,
        /// The network asked for, kept so that a lost one is joined
        /// again; `pmk` null for an open one.
        want: bool = false,
        ssid: [32]u8 = @splat(0),
        ssid_len: u8 = 0,
        pmk: ?[wpa.pmk_len]u8 = null,
        bssid: [6]u8 = @splat(0),
        channel: u8 = 0,
        /// The joined network's channel word (its width is in it) and
        /// which 802.11 it is; as of the join.
        chanspec: u16 = 0,
        standard: bcm43.Standard = .unknown,
        sup: wpa.Supplicant = undefined,
        deadline_ms: u64 = 0,
        retry_at_ms: u64 = 0,

        nets: [max_nets]Net = @splat(.{}),
        n_nets: usize = 0,
        scanning: bool = false,
        scan_until_ms: u64 = 0,
        /// A scan is out whose end has not been noted yet.
        scan_open: bool = false,
        /// When the last scan ended; null: none has.
        scanned_ms: ?u64 = null,
        /// Joining, and still looking for which access point.
        seeking: bool = false,
        /// Joining, the firmware said no, and it is to be asked again
        /// at this time (0: not waiting to).
        ask_again_at_ms: u64 = 0,
        asks_left: u8 = 0,
        /// Joins the firmware said had failed, and what it said of
        /// the last: the event's status and reason.
        join_noes: u32 = 0,
        last_no_status: u32 = 0,
        last_no_reason: u32 = 0,
        pend_no_status: u32 = 0,
        pend_no_reason: u32 = 0,

        // Left by the chip's callbacks for `settle`.
        pend_joined: ?[6]u8 = null,
        pend_no_join: bool = false,
        pend_down: bool = false,
        pend_eapol: [512]u8 = undefined,
        pend_eapol_len: usize = 0,

        /// Frames that came while a command was being answered.
        dropped: u64 = 0,
        /// Frames that were not the handshake's before it was done.
        early: u64 = 0,
        joins: u32 = 0,
        /// Looks at the chip that failed on the bus, in all and in a
        /// row; frames for the network that the chip had no room for.
        bus_errors: u32 = 0,
        bus_errors_running: u32 = 0,
        no_room: u64 = 0,
        last_error: ?anyerror = null,
        /// The handshake library's last refusal, for whoever reports.
        last_wpa: ?wpa.Error = null,

        /// With the chip's firmware running and its interface up: the
        /// address, the events, and the settings a station wants.
        pub fn start(chip: *Chip, random: *const fn (*[32]u8) bool) bcm43.Error!Self {
            var s: Self = .{ .chip = chip, .random = random };
            var q: Quiet = .{ .s = &s };
            _ = try chip.getVar("cur_etheraddr", &s.mac, &q);
            try chip.stationEvents(&q);
            // Awake always: no power saving until someone measures
            // what it costs and saves here.
            try chip.setInt(bcm43.c_set_pm, 0, &q);
            // One access point at a time: moving between two of one
            // network is a handshake this station would have to see
            // coming. The firmware is told to stay where it is, and a
            // lost network is joined afresh.
            chip.setVarInt("roam_off", 1, &q) catch |e| if (e != bcm43.Error.Refused) return e;
            return s;
        }

        pub fn linkUp(s: *const Self) bool {
            return s.state == .joined;
        }

        pub fn network(s: *const Self) []const u8 {
            return s.ssid[0..s.ssid_len];
        }

        /// Look for networks. The results replace the last ones as
        /// they come; `scanning` goes false when the chip is done.
        pub fn scan(s: *Self, now_ms: u64) bcm43.Error!void {
            var q: Quiet = .{ .s = s };
            s.n_nets = 0;
            // Said first: the results can begin, and end, before the
            // request's own answer has been read.
            s.scanning = true;
            s.scan_open = true;
            s.scan_until_ms = now_ms + scan_ms;
            s.chip.setVar("escan", &bcm43.scanRequest(), &q) catch |e| {
                s.scanning = false;
                s.scan_open = false;
                return e;
            };
        }

        /// Join the network of this name; `pmk`: the key its
        /// passphrase makes (`wpa.pmkFromPassphrase`), null for an
        /// open network. The outcome is in `state` and `why`, later.
        pub fn join(s: *Self, ssid: []const u8, pmk: ?[wpa.pmk_len]u8, now_ms: u64) void {
            if (ssid.len == 0 or ssid.len > 32) return;
            if (s.state != .idle and !s.seeking) s.drop();
            s.wipe();
            @memcpy(s.ssid[0..ssid.len], ssid);
            s.ssid_len = @intCast(ssid.len);
            s.pmk = pmk;
            s.want = true;
            s.begin(now_ms);
        }

        /// Leave, and stay left.
        pub fn leave(s: *Self) void {
            s.want = false;
            if (s.state != .idle and !s.seeking) s.drop();
            s.seeking = false;
            s.ask_again_at_ms = 0;
            s.wipe();
            s.state = .idle;
            s.why = .left;
        }

        /// Stop asking for a network that is not answering; what was
        /// last said of it stays said. For whoever chooses among
        /// several networks, and would look for another.
        pub fn giveUp(s: *Self) void {
            if (s.state != .idle) return;
            s.want = false;
            s.wipe();
        }

        /// The access point to join: the loudest heard with the
        /// network's name that is protected as the caller said (a key
        /// given: WPA2 with a passphrase; none: open). The choice is
        /// made here because the firmware, given a name alone, takes
        /// the loudest whatever it is: where one name is on two radios
        /// and the louder is WPA3 only, it tried that one and said
        /// the network was not there (Pi 5, 2026-12-06).
        fn target(s: *const Self) ?*const Net {
            var best: ?*const Net = null;
            for (s.nets[0..s.n_nets]) |*n| {
                if (!std.mem.eql(u8, n.name(), s.network())) continue;
                if (n.security != (if (s.pmk != null) Security.wpa2 else Security.open)) continue;
                if (best == null or n.rssi > best.?.rssi) best = n;
            }
            return best;
        }

        fn heard(s: *const Self) bool {
            for (s.nets[0..s.n_nets]) |*n| if (std.mem.eql(u8, n.name(), s.network())) return true;
            return false;
        }

        fn begin(s: *Self, now_ms: u64) void {
            s.pend_joined = null;
            s.pend_no_join = false;
            s.pend_down = false;
            s.pend_eapol_len = 0;
            s.joins += 1;
            // Joining from before the request: its outcome can come
            // with the request's own answer.
            s.state = .joining;
            s.why = .none;
            s.seeking = false;
            s.ask_again_at_ms = 0;
            s.asks_left = asks_more;
            if (s.scanned_ms) |at| if (!s.scanning and now_ms -| at < fresh_ms) {
                if (s.target()) |n| return s.ask(n.*, now_ms);
            };
            // Not heard lately: look first, then choose (`settle`).
            s.seeking = true;
            if (!s.scanning) s.scan(now_ms) catch |e| return s.chipFailed(e);
        }

        fn ask(s: *Self, n: Net, now_ms: u64) void {
            var q: Quiet = .{ .s = s };
            s.deadline_ms = now_ms + join_ms;
            s.chip.join(s.network(), if (s.pmk != null) &wpa.rsn_ie else &.{}, .{ .bssid = n.bssid, .chanspec = n.chanspec }, &q) catch |e| return s.chipFailed(e);
        }

        fn drop(s: *Self) void {
            var q: Quiet = .{ .s = s };
            s.chip.leave(&q) catch |e| {
                s.last_error = e;
            };
        }

        fn wipe(s: *Self) void {
            if (s.state == .handshake or s.state == .joined) s.sup.wipe();
            if (s.pmk) |*k| std.crypto.secureZero(u8, k);
            s.pmk = null;
        }

        fn fail(s: *Self, why: Why, now_ms: u64) void {
            if (s.state == .handshake or s.state == .joined) s.sup.wipe();
            s.state = .idle;
            s.seeking = false;
            s.ask_again_at_ms = 0;
            s.why = why;
            s.retry_at_ms = now_ms + retry_ms;
            // A network that turned the passphrase down will turn it
            // down again; one that was not there may come back.
            if (why != .lost and why != .not_found) {
                s.want = false;
                if (s.pmk) |*k| std.crypto.secureZero(u8, k);
                s.pmk = null;
            }
        }

        fn chipFailed(s: *Self, e: anyerror) void {
            s.last_error = e;
            s.state = .idle;
            s.seeking = false;
            s.ask_again_at_ms = 0;
            s.why = .chip;
            s.want = false;
        }

        /// One whole Ethernet frame out; false when it cannot go now.
        pub fn send(s: *Self, frame: []const u8) bool {
            if (s.state != .joined) return false;
            s.chip.sendData(frame) catch |e| {
                if (e == bcm43.Error.NoCredit) s.no_room += 1 else {
                    s.last_error = e;
                    s.bus_errors += 1;
                }
                return false;
            };
            return true;
        }

        /// Take what the chip has: frames for the stack go to
        /// `onFrame`, everything else is acted on here.
        ///
        /// Returns how many frames the chip handed over. One look
        /// that fails on the bus is not the end of the network: the
        /// card is asked again at the next, and what was lost is sent
        /// again by whoever sent it. `bus_errors_max` in a row is.
        pub fn poll(s: *Self, now_ms: u64, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) u32 {
            const Up = struct {
                s: *Self,
                ctx: @TypeOf(ctx),
                pub fn event(u: *@This(), frame: []const u8) void {
                    u.s.onEvent(frame);
                }
                pub fn data(u: *@This(), frame: []const u8) void {
                    if (u.s.onData(frame)) onFrame(u.ctx, frame);
                }
            };
            var up: Up = .{ .s = s, .ctx = ctx };
            const taken = s.chip.poll(&up) catch |e| blk: {
                s.last_error = e;
                s.bus_errors += 1;
                s.bus_errors_running += 1;
                if (e == bcm43.Error.FirmwareHalted or s.bus_errors_running >= bus_errors_max) {
                    s.chipFailed(e);
                    return 0;
                }
                break :blk 0;
            };
            if (taken != 0) s.bus_errors_running = 0;
            s.settle(now_ms);
            return taken;
        }

        /// The sink while a command is being answered.
        const Quiet = struct {
            s: *Self,
            pub fn event(q: *Quiet, frame: []const u8) void {
                q.s.onEvent(frame);
            }
            pub fn data(q: *Quiet, frame: []const u8) void {
                if (q.s.onData(frame)) q.s.dropped += 1;
            }
        };

        // Called from inside the chip's `poll`: nothing here may talk
        // to the chip (its receive buffer is in use).

        fn onEvent(s: *Self, frame: []const u8) void {
            const ev = bcm43.parseEvent(frame) orelse return;
            switch (ev.kind) {
                bcm43.ev_escan_result => {
                    if (ev.status != bcm43.status_partial) {
                        s.scanning = false;
                        return;
                    }
                    const b = bcm43.parseScanResult(ev.data) orelse return;
                    s.note(b);
                },
                bcm43.ev_set_ssid => {
                    if (s.state != .joining or s.seeking) return;
                    if (ev.status == bcm43.status_success) s.pend_joined = ev.addr else {
                        s.pend_no_join = true;
                        s.pend_no_status = ev.status;
                        s.pend_no_reason = ev.reason;
                    }
                },
                bcm43.ev_link => if (ev.flags & bcm43.event_flag_link == 0) {
                    s.pend_down = true;
                },
                bcm43.ev_deauth, bcm43.ev_deauth_ind, bcm43.ev_disassoc_ind => s.pend_down = true,
                else => {},
            }
        }

        fn note(s: *Self, b: bcm43.Bss) void {
            const slot = for (s.nets[0..s.n_nets]) |*n| {
                if (std.mem.eql(u8, &n.bssid, &b.bssid)) break n;
            } else blk: {
                if (s.n_nets == max_nets) return;
                s.n_nets += 1;
                break :blk &s.nets[s.n_nets - 1];
            };
            slot.* = .{ .bssid = b.bssid, .ssid_len = @intCast(b.ssid.len), .channel = b.channel, .chanspec = b.chanspec, .rssi = b.rssi, .security = securityOf(b) };
            @memcpy(slot.ssid[0..b.ssid.len], b.ssid);
        }

        /// Whether a data frame is the stack's.
        fn onData(s: *Self, frame: []const u8) bool {
            if (frame.len < 14) return false;
            if (std.mem.readInt(u16, frame[12..14], .big) != wpa.ethertype) {
                if (s.state == .joined) return true;
                s.early += 1;
                return false;
            }
            // The handshake's: kept for `settle`. One at a time; the
            // access point sends again what went unanswered.
            if (s.pmk == null or frame.len - 14 > s.pend_eapol.len or s.pend_eapol_len != 0) return false;
            if (s.state != .joining and !std.mem.eql(u8, frame[6..12], &s.bssid)) return false;
            @memcpy(s.pend_eapol[0 .. frame.len - 14], frame[14..]);
            s.pend_eapol_len = frame.len - 14;
            return false;
        }

        /// Act on what the callbacks left, and on the time.
        fn settle(s: *Self, now_ms: u64) void {
            if (s.scanning and now_ms >= s.scan_until_ms) s.scanning = false;
            if (s.scan_open and !s.scanning) {
                s.scan_open = false;
                s.scanned_ms = now_ms;
            }
            if (s.state == .joining and s.seeking and !s.scanning) {
                s.seeking = false;
                if (s.target()) |n| {
                    s.ask(n.*, now_ms);
                } else {
                    // Of that name and protected another way is not
                    // the same as not there, and is not asked again.
                    s.fail(if (s.heard()) .unsupported else .not_found, now_ms);
                }
            }

            if (s.pend_down) {
                s.pend_down = false;
                switch (s.state) {
                    .handshake => s.fail(.refused, now_ms),
                    .joined => s.fail(.lost, now_ms),
                    else => {},
                }
            }
            if (s.pend_no_join) {
                s.pend_no_join = false;
                if (s.state == .joining and !s.seeking and s.ask_again_at_ms == 0) {
                    s.join_noes += 1;
                    s.last_no_status = s.pend_no_status;
                    s.last_no_reason = s.pend_no_reason;
                    // An access point a scan has just heard is there.
                    // The firmware's first try at one does fail (the
                    // Pi 5's did at every start, a second after the
                    // card came up, and joined when asked again), so
                    // it is asked again before anyone is told.
                    if (s.asks_left > 0) {
                        s.asks_left -= 1;
                        s.ask_again_at_ms = now_ms + ask_again_ms;
                    } else s.fail(.not_found, now_ms);
                }
            }
            if (s.pend_joined) |ap| {
                s.pend_joined = null;
                if (s.state == .joining) s.associated(ap, now_ms);
            }
            if (s.pend_eapol_len != 0 and s.state != .joining) {
                const n = s.pend_eapol_len;
                s.pend_eapol_len = 0;
                if (s.state == .handshake or s.state == .joined) s.eapol(s.pend_eapol[0..n], now_ms);
            }
            if (s.state == .joining and s.ask_again_at_ms != 0 and now_ms >= s.ask_again_at_ms) {
                s.ask_again_at_ms = 0;
                if (s.target()) |n| s.ask(n.*, now_ms) else s.fail(.not_found, now_ms);
            }
            switch (s.state) {
                .joining => if (!s.seeking and s.ask_again_at_ms == 0 and now_ms >= s.deadline_ms) {
                    s.drop();
                    s.fail(.not_found, now_ms);
                },
                .handshake => if (now_ms >= s.deadline_ms) {
                    s.drop();
                    s.fail(.refused, now_ms);
                },
                .idle => if (s.want and now_ms >= s.retry_at_ms and (s.why == .lost or s.why == .not_found)) {
                    const why = s.why;
                    s.begin(now_ms);
                    // Still said while trying again.
                    if (s.state == .joining) s.why = why;
                },
                .joined => {},
            }
        }

        /// The rate the chip is sending at now, in half megabits a
        /// second; 0 when not joined or the chip would not say. Asks
        /// the chip, so not from inside its `poll`.
        pub fn rate(s: *Self) u32 {
            if (s.state != .joined) return 0;
            var q: Quiet = .{ .s = s };
            return s.chip.rate(&q) catch 0;
        }

        /// The firmware has associated with the access point `ap`.
        fn associated(s: *Self, ap: [6]u8, now_ms: u64) void {
            var q: Quiet = .{ .s = s };
            s.bssid = ap;
            var buf: [1024]u8 = undefined;
            const bss = (s.chip.currentBss(&buf, &q) catch |e| return s.chipFailed(e)) orelse {
                s.drop();
                return s.fail(.chip, now_ms);
            };
            s.channel = bss.channel;
            s.chanspec = bss.chanspec;
            s.standard = bss.standard();
            const sec = securityOf(bss);
            if (s.pmk) |pmk| {
                // Held to what the network announces: its element is
                // what the third message must repeat.
                const ie = bss.element(0x30);
                if (sec != .wpa2 or ie == null or ie.?.len > 64) {
                    s.drop();
                    return s.fail(.unsupported, now_ms);
                }
                s.sup = wpa.Supplicant.init(pmk, s.mac, ap, ie.?);
                s.state = .handshake;
                s.deadline_ms = now_ms + handshake_ms;
            } else {
                if (sec != .open) {
                    s.drop();
                    return s.fail(.unsupported, now_ms);
                }
                s.state = .joined;
            }
        }

        fn eapol(s: *Self, frame: []const u8, now_ms: u64) void {
            var q: Quiet = .{ .s = s };
            var fresh: [wpa.nonce_len]u8 = undefined;
            // A nonce that might repeat is worse than no network.
            if (!s.random(&fresh)) {
                s.drop();
                return s.fail(.chip, now_ms);
            }
            var out: [wpa.reply_max]u8 = undefined;
            const step = s.sup.input(frame, &fresh, &out) catch |e| {
                s.last_wpa = e;
                switch (e) {
                    // Not ours, or old: passed over.
                    wpa.Error.NotForUs, wpa.Error.Replay, wpa.Error.OutOfOrder => {},
                    wpa.Error.ElementChanged => {
                        s.drop();
                        s.fail(.tampered, now_ms);
                    },
                    wpa.Error.Unsupported => {
                        s.drop();
                        s.fail(.unsupported, now_ms);
                    },
                    // A check that fails before the keys are in is the
                    // wrong passphrase; after, a forgery to ignore.
                    else => if (s.state == .handshake) {
                        s.drop();
                        s.fail(.refused, now_ms);
                    },
                }
                return;
            };
            if (step.reply.len != 0) {
                var f: [14 + wpa.reply_max]u8 = undefined;
                @memcpy(f[0..6], &s.bssid);
                @memcpy(f[6..12], &s.mac);
                std.mem.writeInt(u16, f[12..14], wpa.ethertype, .big);
                @memcpy(f[14..][0..step.reply.len], step.reply);
                s.chip.sendData(f[0 .. 14 + step.reply.len]) catch |e| return s.chipFailed(e);
            }
            if (step.pairwise) |tk| s.chip.installKey(0, &tk, s.bssid, null, &q) catch |e| return s.chipFailed(e);
            if (step.group) |g| s.chip.installKey(g.index, &g.key, null, g.rsc, &q) catch |e| return s.chipFailed(e);
            if (step.done) {
                s.state = .joined;
                s.why = .none;
            }
        }
    };
}
