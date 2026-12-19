//! The network commands an mshl host offers when it holds a network
//! view: sockets as values. `connect ADDR PORT` and `listen PORT` make
//! handles; `accept`, `send`, `recv`, `close` and `status` take them.
//! Datagrams: `udp-bind PORT` (0: any) makes a `udp` handle,
//! `udp-send $u ADDR PORT DATA` sends one, `udp-recv $u` answers the
//! next as `{ from, port, data }`; `close` takes those too.
//! A handle nobody keeps is closed by the interpreter's reclaim, and a
//! bound one when its last binding goes — the capability drops at the
//! last use, and netsvc sees the close. Every command that can fail by
//! the network's doing answers a result (`ok v` / `err reason`) rather
//! than failing the line: the network is the first host surface built
//! the way the language decisions say.
//!
//! Waiting is by doorbell: one notification the host hands netsvc as
//! every socket's bell (`watch`), slept on between tries. netsvc rings
//! it on any change — data, a connection to accept, the peer closing,
//! a retransmission giving up — so a wait costs nothing while nothing
//! happens and ends the moment something does.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const syscmds = @import("syscmds.zig");
const mshl = @import("mosslib").mshl;
const wifinets = @import("mosslib").wifinets;
const wpa = @import("mosslib").wpa;
const Value = mshl.Value;

pub const Net = struct {
    chan: u64,
    buf: [*]u8 = undefined,
    attached: bool = false,
    /// The doorbell every socket of this host rings.
    bell: u64 = 0,
    /// The service's control endpoint, when this program holds it
    /// (`net_control`): `net-configure` goes over it. 0 = none.
    control: u64 = 0,
    control_buf: [*]u8 = undefined,
    control_attached: bool = false,
    /// The saved wireless networks' file, for a host that holds the
    /// system's settings writable: `wifi-join` then saves what it
    /// joined, and `wifi-saved` and `wifi-forget` work.
    wifi_store: ?WifiStore = null,
    /// A line typed at the host's console and not shown, into `out`:
    /// its length. For a passphrase; a host with no console has none.
    ask_hidden: ?*const fn (prompt: []const u8, out: []u8) usize = null,
    /// A view used from more than one thread (a page host's fetch
    /// workers, each a `Net` of its own over this view with a bell of its
    /// own): the view has one buffer, so every operation that writes or
    /// reads it holds this lock across its call, and a receive copies
    /// what came into `stash` before letting go — the bytes are the
    /// caller's until its own next receive. Null: one thread, as ever.
    buf_lock: ?*std.atomic.Value(bool) = null,
    stash: ?[*]u8 = null,

    pub fn lockBuf(n: *Net) void {
        const l = n.buf_lock orelse return;
        while (l.cmpxchgWeak(false, true, .acquire, .monotonic) != null) usys.yield();
    }
    pub fn unlockBuf(n: *Net) void {
        const l = n.buf_lock orelse return;
        l.store(false, .release);
    }
    /// What a receive brought, `len` bytes in the view's buffer: the
    /// caller's copy (under the lock, still held).
    fn received(n: *Net, len: usize) []const u8 {
        if (n.stash) |st| {
            @memcpy(st[0..len], n.buf[0..len]);
            return st[0..len];
        }
        return n.buf[0..len];
    }

    pub const WifiStore = struct {
        /// The file's text into `out` (none yet: ""); null when it
        /// cannot be read.
        read: *const fn (out: []u8) ?[]const u8,
        write: *const fn (text: []const u8) bool,
    };

    pub fn init(chan: u64) Net {
        return .{ .chan = chan };
    }

    fn attachControl(n: *Net) bool {
        if (n.control_attached) return true;
        if (n.control == 0) return false;
        const s = usys.shmCreate(1);
        if (s.err != .ok) return false;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) return false;
        n.control_buf = @ptrFromInt(m.data[0]);
        switch (usys.callTyped(shared.NetReq, shared.NetResp, n.control, .attach_buf, s.data[0])) {
            .ok => |rep| if (rep != .ok) return false,
            .err => return false,
        }
        n.control_attached = true;
        return true;
    }

    pub fn attach(n: *Net) bool {
        if (n.attached) return true;
        const s = usys.shmCreate(shared.net_buf_pages);
        if (s.err != .ok) return false;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) return false;
        n.buf = @ptrFromInt(m.data[0]);
        switch (usys.callTyped(shared.NetReq, shared.NetResp, n.chan, .attach_buf, s.data[0])) {
            .ok => |rep| if (rep != .ok) return false,
            .err => return false,
        }
        const b = usys.notifyCreate();
        if (b.err != .ok) return false;
        n.bell = b.data[0];
        n.attached = true;
        return true;
    }

    /// Hang the bell on a socket, then sleep on it whenever an operation
    /// answers would_block.
    pub fn watch(n: *Net, sock: u64) void {
        _ = usys.callTyped(shared.NetReq, shared.NetResp, n.chan, .{ .watch = .{ .sock = sock } }, n.bell);
    }

    // Interfaces.

    /// How many interfaces the service drives; null when it cannot be asked.
    pub fn ifaceCount(n: *Net) ?u64 {
        if (!n.attach()) return null;
        return switch (usys.callTyped(shared.NetReq, shared.NetResp, n.chan, .iface_count, 0)) {
            .ok => |rep| switch (rep) {
                .num => |q| q.n,
                else => null,
            },
            .err => null,
        };
    }

    /// One interface's status; null when there is no such interface.
    pub fn ifaceStatus(n: *Net, i: u64) ?shared.IfaceStatus {
        if (!n.attach()) return null;
        n.lockBuf();
        defer n.unlockBuf();
        switch (usys.callTyped(shared.NetReq, shared.NetResp, n.chan, .{ .iface_status = .{ .iface = i } }, 0)) {
            .ok => |rep| if (rep != .ok) return null,
            .err => return null,
        }
        return shared.IfaceStatus.decode(n.buf[0..shared.IfaceStatus.size]);
    }

    /// Ring this view's bell when an interface changes (an address
    /// bound or lost, the link up or down).
    pub fn watchIfaces(n: *Net) void {
        if (!n.attach()) return;
        _ = usys.callTyped(shared.NetReq, shared.NetResp, n.chan, .iface_watch, n.bell);
    }

    /// Whether any interface has an address.
    pub fn anyIfaceUp(n: *Net) bool {
        for (0..n.ifaceCount() orelse 0) |i| {
            const st = n.ifaceStatus(i) orelse continue;
            if (st.flags & shared.IfaceStatus.flag_up != 0) return true;
        }
        return false;
    }

    pub fn wait(n: *Net) void {
        _ = usys.notifyWait(n.bell);
    }

    // Raw operations for other host surfaces (HTTP): sockets by number,
    // waiting on the bell, outcomes as the protocol's errors.

    pub const Outcome = union(enum) { sock: u64, failed: []const u8 };

    /// Connect and wait for the handshake, as long as the stack tries.
    pub fn connectRaw(n: *Net, words: [2]u64, port: u64) Outcome {
        return n.connectRawFor(words, port, null);
    }

    /// Connect, waiting at most `ms` milliseconds for the handshake
    /// (null: until the stack gives up); a timeout answers "timed_out"
    /// and the attempt is closed.
    pub fn connectRawFor(n: *Net, words: [2]u64, port: u64, ms: ?u64) Outcome {
        if (!n.attach()) return .{ .failed = "cannot attach a buffer to the network view" };
        const rep = ncall(n, .{ .tcp_connect = .{ .ip_hi = words[0], .ip_lo = words[1], .port = port } }) orelse return .{ .failed = "the network service did not answer" };
        const sock = switch (rep) {
            .num => |x| x.n,
            .net_err => |e| return .{ .failed = errName(e.code) },
            .ok => return .{ .failed = "unexpected reply" },
        };
        n.watch(sock);
        const bit_timeout: u64 = 2;
        const start = syscmds.nowMs();
        if (ms) |t| _ = usys.timerArm(n.bell, usys.msToTicks(t), bit_timeout);
        defer if (ms != null) {
            _ = usys.timerArm(n.bell, 0, bit_timeout);
        };
        var why: []const u8 = "refused";
        while (true) {
            const st = ncall(n, .{ .tcp_status = .{ .sock = sock } }) orelse break;
            const code = switch (st) {
                .num => |x| x.n,
                else => break,
            };
            // Established, or already past it: a peer that answered and
            // closed before this poll (close_wait) is a connection too.
            if (code == @intFromEnum(shared.TcpState.established) or code == @intFromEnum(shared.TcpState.close_wait)) return .{ .sock = sock };
            if (code == @intFromEnum(shared.TcpState.closed)) break;
            const w = usys.notifyWait(n.bell);
            if (ms) |t| {
                if (w.err == .ok and (w.data[0] & bit_timeout) != 0 and syscmds.nowMs() - start >= @as(i64, @intCast(t))) {
                    why = "timed_out";
                    break;
                }
            }
        }
        _ = ncall(n, .{ .tcp_close = .{ .sock = sock } });
        return .{ .failed = why };
    }

    /// Wait for a connection on a listener.
    pub fn acceptRaw(n: *Net, l: u64) Outcome {
        while (true) {
            const rep = ncall(n, .{ .tcp_accept = .{ .sock = l } }) orelse return .{ .failed = "the network service did not answer" };
            switch (rep) {
                .num => |x| {
                    n.watch(x.n);
                    return .{ .sock = x.n };
                },
                .net_err => |e| if (e.code != @intFromEnum(shared.NetErr.would_block)) return .{ .failed = errName(e.code) },
                .ok => {},
            }
            n.wait();
        }
    }

    /// What a recv or accept on the socket would find right now; null
    /// when the service does not answer or the socket is not ours.
    pub fn pollRaw(n: *Net, s: u64) ?Poll {
        const rep = ncall(n, .{ .tcp_poll = .{ .sock = s } }) orelse return null;
        return switch (rep) {
            .num => |x| .{
                .readable = (x.n & shared.poll_readable) != 0,
                .closed = (x.n & shared.poll_closed) != 0,
                .acceptable = (x.n & shared.poll_acceptable) != 0,
            },
            else => null,
        };
    }
    pub const Poll = struct { readable: bool, closed: bool, acceptable: bool };

    /// Send everything, waiting for room; null on success.
    pub fn sendAll(n: *Net, s: u64, data: []const u8) ?[]const u8 {
        var off: usize = 0;
        while (off < data.len) {
            const len = @min(piece, data.len - off);
            n.lockBuf();
            @memcpy(n.buf[0..len], data[off .. off + len]);
            const rep_or = ncall(n, .{ .tcp_send = .{ .sock = s, .len = len } });
            n.unlockBuf();
            const rep = rep_or orelse return "the network service did not answer";
            switch (rep) {
                .num => |x| off += x.n,
                .net_err => |e| {
                    if (e.code != @intFromEnum(shared.NetErr.would_block)) return errName(e.code);
                    n.wait();
                },
                .ok => {},
            }
        }
        return null;
    }

    pub const Recv = union(enum) { data: []const u8, closed, failed: []const u8 };

    /// Wait for data; what arrives lives in the view buffer until the
    /// next operation, so copy it out.
    pub fn recvSome(n: *Net, s: u64) Recv {
        while (true) {
            {
                n.lockBuf();
                defer n.unlockBuf();
                const rep = ncall(n, .{ .tcp_recv = .{ .sock = s, .len = shared.net_max_recv } }) orelse return .{ .failed = "the network service did not answer" };
                switch (rep) {
                    .num => |x| return .{ .data = n.received(x.n) },
                    .net_err => |e| {
                        if (e.code == @intFromEnum(shared.NetErr.closed)) return .closed;
                        if (e.code != @intFromEnum(shared.NetErr.would_block)) return .{ .failed = errName(e.code) };
                    },
                    .ok => {},
                }
            }
            n.wait();
        }
    }

    pub const RecvFor = union(enum) { data: []const u8, closed, failed: []const u8, timeout };

    /// Like recvSome, giving up after `ms` milliseconds with nothing
    /// received: a kernel timer rings the bell with a bit of its own.
    /// The bit may still be latched from an earlier arming, so a wake
    /// counts as the timeout only once the clock agrees.
    pub fn recvSomeFor(n: *Net, s: u64, ms: u64) RecvFor {
        return n.recvUpToFor(s, shared.net_max_recv, ms);
    }

    /// recvSomeFor with a ceiling on how much (a caller filling a
    /// buffer of its own).
    pub fn recvUpToFor(n: *Net, s: u64, max: usize, ms: u64) RecvFor {
        const want: u64 = @min(@max(max, 1), shared.net_max_recv);
        const bit_timeout: u64 = 2; // netsvc rings bit 1
        if (usys.timerArm(n.bell, usys.msToTicks(ms), bit_timeout) != .ok) return .{ .failed = "no timer for the network view" };
        defer _ = usys.timerArm(n.bell, 0, bit_timeout);
        const start = syscmds.nowMs();
        const limit_ms: i64 = @intCast(ms);
        while (true) {
            n.lockBuf();
            const rep = ncall(n, .{ .tcp_recv = .{ .sock = s, .len = want } }) orelse {
                n.unlockBuf();
                return .{ .failed = "the network service did not answer" };
            };
            switch (rep) {
                .num => |x| {
                    defer n.unlockBuf();
                    return .{ .data = n.received(x.n) };
                },
                .net_err => |e| {
                    n.unlockBuf();
                    if (e.code == @intFromEnum(shared.NetErr.closed)) return .closed;
                    if (e.code != @intFromEnum(shared.NetErr.would_block)) return .{ .failed = errName(e.code) };
                },
                .ok => n.unlockBuf(),
            }
            const w = usys.notifyWait(n.bell);
            if (w.err == .ok and (w.data[0] & bit_timeout) != 0 and syscmds.nowMs() - start >= limit_ms) return .timeout;
        }
    }

    pub fn closeRaw(n: *Net, s: u64) void {
        _ = ncall(n, .{ .tcp_close = .{ .sock = s } });
    }

    // Datagrams, raw.

    pub fn udpBindRaw(n: *Net, port: u64) Outcome {
        if (!n.attach()) return .{ .failed = "cannot attach a buffer to the network view" };
        const rep = ncall(n, .{ .udp_bind = .{ .port = port } }) orelse return .{ .failed = "the network service did not answer" };
        return switch (rep) {
            .num => |x| blk: {
                n.watch(x.n);
                break :blk .{ .sock = x.n };
            },
            .net_err => |e| .{ .failed = errName(e.code) },
            .ok => .{ .failed = "unexpected reply" },
        };
    }

    /// Send one datagram; null on success, else the reason.
    pub fn udpSendRaw(n: *Net, s: u64, to: [2]u64, port: u64, data: []const u8) ?[]const u8 {
        if (data.len > shared.udp_max) return "a datagram is at most 1452 bytes";
        n.lockBuf();
        defer n.unlockBuf();
        putWords(n.buf[0..16], to);
        @memcpy(n.buf[shared.udp_hdr .. shared.udp_hdr + data.len], data);
        const rep = ncall(n, .{ .udp_send = .{ .sock = s, .port = port, .len = data.len } }) orelse return "the network service did not answer";
        return switch (rep) {
            .num => null,
            .net_err => |e| errName(e.code),
            .ok => "unexpected reply",
        };
    }

    pub const Dgram = struct { from: [2]u64, port: u64, data: []const u8 };
    pub const RecvDgram = union(enum) { datagram: Dgram, failed: []const u8 };

    /// Wait for the next datagram; its bytes live in the view buffer
    /// until the next operation.
    pub fn udpRecvRaw(n: *Net, s: u64) RecvDgram {
        while (true) {
            const rep = ncall(n, .{ .udp_recv = .{ .sock = s, .len = shared.udp_max } }) orelse return .{ .failed = "the network service did not answer" };
            switch (rep) {
                .num => |x| return .{ .datagram = .{
                    .from = getWords(n.buf[0..16]),
                    .port = (@as(u64, n.buf[16]) << 8) | n.buf[17],
                    .data = n.buf[shared.udp_hdr .. shared.udp_hdr + x.n],
                } },
                .net_err => |e| if (e.code != @intFromEnum(shared.NetErr.would_block)) return .{ .failed = errName(e.code) },
                .ok => {},
            }
            n.wait();
        }
    }

    /// The next datagram if one is waiting, else null (no waiting).
    pub fn udpTryRecvRaw(n: *Net, s: u64) ?Dgram {
        const rep = ncall(n, .{ .udp_recv = .{ .sock = s, .len = shared.udp_max } }) orelse return null;
        return switch (rep) {
            .num => |x| .{
                .from = getWords(n.buf[0..16]),
                .port = (@as(u64, n.buf[16]) << 8) | n.buf[17],
                .data = n.buf[shared.udp_hdr .. shared.udp_hdr + x.n],
            },
            else => null,
        };
    }

    /// Sleep on the bell until it rings or `ms` milliseconds pass; true
    /// when the time ran out (the timer's bit, confirmed by the clock).
    pub fn waitFor(n: *Net, ms: u64) bool {
        const bit_timeout: u64 = 2;
        if (usys.timerArm(n.bell, usys.msToTicks(ms), bit_timeout) != .ok) {
            n.wait();
            return false;
        }
        defer _ = usys.timerArm(n.bell, 0, bit_timeout);
        const start = syscmds.nowMs();
        const w = usys.notifyWait(n.bell);
        return w.err == .ok and (w.data[0] & bit_timeout) != 0 and syscmds.nowMs() - start >= @as(i64, @intCast(ms));
    }

    // Names.

    pub const Resolved = struct { words: [shared.resolve_max][2]u64 = undefined, n: usize = 0, ttl: u32 = 0 };
    pub const ResolveOut = union(enum) { addresses: Resolved, failed: []const u8 };

    /// The addresses of a name, through the service's resolver.
    pub fn resolveRaw(n: *Net, name: []const u8) ResolveOut {
        if (!n.attach()) return .{ .failed = "cannot attach a buffer to the network view" };
        if (name.len == 0 or name.len > 255) return .{ .failed = "bad" };
        n.lockBuf();
        @memcpy(n.buf[0..name.len], name);
        const started_or = ncall(n, .{ .resolve = .{ .len = name.len } });
        n.unlockBuf();
        const started = started_or orelse return .{ .failed = "the network service did not answer" };
        const id = switch (started) {
            .num => |x| x.n,
            .net_err => |e| return .{ .failed = errName(e.code) },
            .ok => return .{ .failed = "unexpected reply" },
        };
        n.watch(id);
        while (true) {
            {
                n.lockBuf();
                defer n.unlockBuf();
                const rep = ncall(n, .{ .resolve_check = .{ .lookup = id } }) orelse return .{ .failed = "the network service did not answer" };
                switch (rep) {
                    .num => |x| {
                        var out = Resolved{ .n = @min(x.n, shared.resolve_max) };
                        for (0..out.n) |i| out.words[i] = getWords(n.buf[i * 16 .. i * 16 + 16]);
                        const t = n.buf[x.n * 16 .. x.n * 16 + 4];
                        out.ttl = (@as(u32, t[0]) << 24) | (@as(u32, t[1]) << 16) | (@as(u32, t[2]) << 8) | t[3];
                        return .{ .addresses = out };
                    },
                    .net_err => |e| if (e.code != @intFromEnum(shared.NetErr.would_block)) return .{ .failed = errName(e.code) },
                    .ok => {},
                }
            }
            n.wait();
        }
    }

    /// An address, or a name resolved to its addresses.
    pub fn addressesOf(n: *Net, text: []const u8) ResolveOut {
        if (shared.parseAddr(text)) |w| {
            var out = Resolved{ .n = 1 };
            out.words[0] = w;
            return .{ .addresses = out };
        }
        return n.resolveRaw(text);
    }

    /// How long one address of several gets before the next is tried
    /// (a route that is not there — IPv6 behind slirp — would otherwise
    /// cost the stack's whole retransmission run per address).
    pub const attempt_ms: u64 = 1500;

    /// Connect to a host given as an address or a name, trying each
    /// address in turn — a bounded attempt each while others remain,
    /// the last as long as the stack tries.
    pub fn connectHost(n: *Net, host: []const u8, port: u64) Outcome {
        return n.connectHostFor(host, port, null);
    }

    /// `connectHost` with every address's attempt bounded by `ms`, the
    /// last one's too (null: as `connectHost`). A try that must not cost
    /// the stack's whole retransmission run — the browser's https try
    /// before an http fallback — names its bound.
    pub fn connectHostFor(n: *Net, host: []const u8, port: u64, ms: ?u64) Outcome {
        const r = switch (n.addressesOf(host)) {
            .addresses => |x| x,
            .failed => |m| return .{ .failed = m },
        };
        var last: []const u8 = "refused";
        for (r.words[0..r.n], 0..) |w, i| {
            const bounded = i + 1 < r.n;
            const bound: ?u64 = if (ms) |t| (if (bounded) @min(t, attempt_ms) else t) else if (bounded) attempt_ms else null;
            switch (n.connectRawFor(w, port, bound)) {
                .sock => |s| return .{ .sock = s },
                .failed => |m| last = m,
            }
        }
        return .{ .failed = last };
    }
};

fn putWords(out: []u8, w: [2]u64) void {
    for (0..8) |i| out[i] = @truncate(w[0] >> @intCast((7 - i) * 8));
    for (0..8) |i| out[8 + i] = @truncate(w[1] >> @intCast((7 - i) * 8));
}

fn getWords(b: []const u8) [2]u64 {
    var w: [2]u64 = .{ 0, 0 };
    for (0..8) |i| w[0] |= @as(u64, b[i]) << @intCast((7 - i) * 8);
    for (0..8) |i| w[1] |= @as(u64, b[8 + i]) << @intCast((7 - i) * 8);
    return w;
}

const piece = shared.net_max_send;

pub fn ncallPub(n: *Net, req: shared.NetReq) ?shared.NetResp {
    return ncall(n, req);
}
pub fn errNamePub(code: u64) []const u8 {
    return errName(code);
}
fn ncall(n: *Net, req: shared.NetReq) ?shared.NetResp {
    return switch (usys.callTyped(shared.NetReq, shared.NetResp, n.chan, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

/// The protocol's error, as the word a script matches on.
fn errName(code: u64) []const u8 {
    const e = std.enums.fromInt(shared.NetErr, code) orelse return "error";
    return @tagName(e);
}

/// A socket's state, as `status` answers it.
pub const SockState = enum { closed, listening, connecting, handshaking, established, peer_closed, bound };

/// What `udp-recv` answers.
pub const Datagram = struct { from: []const u8, port: i64, data: mshl.Value };

fn stateName(st: u64) []const u8 {
    const state: SockState = switch (st) {
        @intFromEnum(shared.TcpState.closed) => .closed,
        @intFromEnum(shared.TcpState.listen) => .listening,
        @intFromEnum(shared.TcpState.syn_sent) => .connecting,
        @intFromEnum(shared.TcpState.syn_rcvd) => .handshaking,
        @intFromEnum(shared.TcpState.established) => .established,
        @intFromEnum(shared.TcpState.close_wait) => .peer_closed,
        else => .closed,
    };
    return @tagName(state);
}

// ---------------------------------------------------------- signatures

const Shape = mshl.Shape;
const net_err = blk: {
    const alts = [_]Shape{ mshl.shapeOf(shared.NetErr), .{ .word = "error" } };
    break :blk Shape{ .one_of = &alts };
};
const socket: Shape = .{ .kind = "socket" };
/// What `send` and `recv` take: a socket, or a tls connection (tlscmds
/// answers for those).
const stream = blk: {
    const alts = [_]Shape{ socket, .{ .kind = "tls" } };
    break :blk Shape{ .one_of = &alts };
};
const listener: Shape = .{ .kind = "listener" };
const sock_result = mshl.resultShape(socket, net_err);
const listener_result = mshl.resultShape(listener, net_err);
const sent_result = mshl.resultShape(.int, net_err);
const recv_result = mshl.resultShape(.bytes, net_err);
const data_shape = blk: {
    const alts = [_]Shape{ .string, .bytes };
    break :blk Shape{ .one_of = &alts };
};
const any_handle_state = mshl.shapeOf(SockState);
const udp: Shape = .{ .kind = "udp" };
const udp_result = mshl.resultShape(udp, net_err);
const datagram_shape = blk: {
    const fields = [_]Shape.Field{ .{ .key = "from", .shape = .string }, .{ .key = "port", .shape = .int }, .{ .key = "data", .shape = .bytes } };
    break :blk Shape{ .record_of = &fields };
};
const datagram_result = mshl.resultShape(datagram_shape, net_err);
const addresses_result = mshl.resultShape(.{ .list_of = &.string }, net_err);

pub fn signature(name: []const u8) ?mshl.Signature {
    const is = std.mem.eql;
    if (is(u8, name, "connect")) return .{ .params = &.{ .{ .name = "host", .shape = .string }, .{ .name = "port", .shape = .int } }, .ret = sock_result };
    if (is(u8, name, "resolve")) return .{ .params = &.{.{ .name = "name", .shape = .string }}, .ret = addresses_result };
    if (is(u8, name, "listen")) return .{ .params = &.{.{ .name = "port", .shape = .int }}, .ret = listener_result };
    if (is(u8, name, "accept-connection")) return .{ .params = &.{.{ .name = "listener", .shape = listener, .optional = true }}, .input = .{ .optional = listener }, .ret = sock_result };
    if (is(u8, name, "send")) return .{ .params = &.{ .{ .name = "socket", .shape = stream }, .{ .name = "data", .shape = data_shape } }, .ret = sent_result };
    if (is(u8, name, "recv")) return .{ .params = &.{ .{ .name = "socket", .shape = stream, .optional = true }, .{ .name = "max", .shape = .int, .optional = true } }, .input = .{ .optional = stream }, .ret = recv_result };
    if (is(u8, name, "recv-lines")) return .{ .params = &.{.{ .name = "socket", .shape = stream, .optional = true }}, .input = .{ .optional = stream }, .ret = .{ .list_of = &.string } };
    if (is(u8, name, "recv-bytes")) return .{ .params = &.{.{ .name = "socket", .shape = stream, .optional = true }}, .input = .{ .optional = stream }, .ret = .{ .list_of = &.int } };
    if (is(u8, name, "close")) return .{ .params = &.{.{ .name = "handle", .shape = .handle, .optional = true }}, .input = .{ .optional = .handle }, .ret = .nothing };
    if (is(u8, name, "status")) return .{ .params = &.{.{ .name = "handle", .shape = .handle, .optional = true }}, .input = .{ .optional = .handle }, .ret = any_handle_state };
    if (is(u8, name, "udp-bind")) return .{ .params = &.{.{ .name = "port", .shape = .int }}, .ret = udp_result };
    if (is(u8, name, "udp-send")) return .{ .params = &.{ .{ .name = "socket", .shape = udp }, .{ .name = "addr", .shape = .string }, .{ .name = "port", .shape = .int }, .{ .name = "data", .shape = data_shape } }, .ret = sent_result };
    if (is(u8, name, "udp-recv")) return .{ .params = &.{.{ .name = "socket", .shape = udp, .optional = true }}, .input = .{ .optional = udp }, .ret = datagram_result };
    // `net-ifaces` lists the service's interfaces — `{ index, name, mac,
    // mode, up, address, prefix, gateway, address6, prefix6, gateway6,
    // resolvers, time_servers, rx, tx }` each — and `net-configure INDEX { mode,
    // address, gateway, address6, gateway6, resolvers }` applies a
    // configuration live (the control cap is the authority; without it
    // the command answers `err not allowed`).
    if (is(u8, name, "net-ifaces")) return .{ .ret = .list };
    // `net-admin`: whether this program may configure interfaces (it holds
    // the control cap) — a settings page shows its fields only then.
    if (is(u8, name, "net-admin")) return .{ .ret = .bool };
    if (is(u8, name, "net-configure")) return .{ .params = &.{ .{ .name = "index", .shape = .int }, .{ .name = "config", .shape = .record } }, .ret = .result };
    // Name resolution's resolvers: `net-resolver` says what is chosen,
    // who is asked now, and the filtering presets on offer;
    // `net-resolver-set CHOICE [ADDRESSES]` (the control cap) chooses
    // — `dhcp`, `quad9`, `cloudflare-malware`, or `custom` with the
    // addresses — live, for the whole machine.
    if (is(u8, name, "net-resolver")) return .{ .ret = resolver_info_shape };
    if (is(u8, name, "net-resolver-set")) return .{ .params = &.{ .{ .name = "choice", .shape = .string }, .{ .name = "addresses", .shape = .{ .list_of = &.string }, .optional = true } }, .ret = resolver_set_result };
    // Wi-Fi, on a machine whose network service drives a wireless
    // card. `wifi` answers `{ state, network, channel, standard,
    // width_mhz, rate_mbps, access_point, interface, address, why }`
    // (the standard and width as of the join, the rate the card is
    // sending at this moment: it moves with the signal); `wifi-scan` looks (a second or so)
    // and lists `{ name, signal, channel, security, id }`, the
    // strongest first, one row a name; `wifi-join NAME [PASSPHRASE]`
    // joins and waits for the outcome (no passphrase: the saved key,
    // or it is asked for and not shown; "" says the network is open),
    // and saves the network where this program holds the system's
    // settings; `wifi-leave`. Those three need the control cap, as
    // `net-configure` does. `wifi-saved` lists `{ name, protected }`,
    // `wifi-forget NAME` takes one away.
    if (is(u8, name, "wifi")) return .{ .ret = .result };
    if (is(u8, name, "wifi-scan")) return .{ .ret = .result };
    if (is(u8, name, "wifi-heard")) return .{ .ret = .list };
    if (is(u8, name, "wifi-join")) return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "passphrase", .shape = .string, .optional = true } }, .ret = .result };
    if (is(u8, name, "wifi-leave")) return .{ .ret = .result };
    if (is(u8, name, "wifi-saved")) return .{ .ret = .result };
    // How the card is being driven (its bus, what wakes the service)
    // and what it has counted, as text.
    if (is(u8, name, "wifi-tally")) return .{ .ret = .result };
    if (is(u8, name, "wifi-forget")) return .{ .params = &.{.{ .name = "name", .shape = .string }}, .ret = .result };
    return null;
}

pub fn dropSock(ctx: *anyopaque, _: []const u8, id: u64) void {
    const n: *Net = @ptrCast(@alignCast(ctx));
    carryDrop(carryKey(false, id)); // the number may be used again
    _ = ncall(n, .{ .tcp_close = .{ .sock = id } });
}

// ------------------------------------------------ a connection by line
//
// `recv-lines` answers a connection's lines as they are asked for. A
// connection is read onward only: what arrives after the last line
// taken (the rest of the segment it came in) cannot be asked for
// again, so it is kept here, by connection, and is what the next
// `recv-lines` or `recv` on that connection gets first.

const carry_max = 4096;
const max_carries = 8;
const Carry = struct {
    used: bool = false,
    key: u64 = 0,
    /// What is kept is `buf[pos..len]`: a reader that takes a byte at
    /// a time moves `pos`, and does not move the bytes.
    pos: usize = 0,
    len: usize = 0,
    buf: [carry_max]u8 = undefined,

    fn bytes(c: *const Carry) []const u8 {
        return c.buf[c.pos..c.len];
    }
};
var carries: [max_carries]Carry = @splat(.{});

pub fn carryKey(tls: bool, id: u64) u64 {
    return (@as(u64, @intFromBool(tls)) << 63) | id;
}

pub fn carryOf(key: u64) ?*Carry {
    for (&carries) |*c| if (c.used and c.key == key) return c;
    return null;
}

pub fn carryDrop(key: u64) void {
    if (carryOf(key)) |c| c.used = false;
}

fn carryKeep(key: u64, bytes: []const u8) bool {
    if (bytes.len > carry_max) return false;
    for (&carries) |*c| if (!c.used) {
        c.* = .{ .used = true, .key = key, .len = bytes.len };
        @memcpy(c.buf[0..bytes.len], bytes);
        return true;
    };
    return false;
}

/// What a connection held back for the next reader, as `recv` answers
/// it; null when there is nothing.
pub fn carried(it: *mshl.Interp, key: u64) mshl.Error!?Value {
    const c = carryOf(key) orelse return null;
    c.used = false;
    return try okResult(it, .{ .bytes = try it.arena.dupe(u8, c.bytes()) });
}

pub const More = union(enum) { data: []const u8, closed, failed: []const u8 };

/// The connection's next line, without its end (a `\n`, or `\r\n` as
/// the line protocols send); the last one whether or not it has an
/// end; null when the peer has closed and nothing is left.
pub fn nextLine(it: *mshl.Interp, key: u64, ctx: *anyopaque, id: u64, more: *const fn (ctx: *anyopaque, id: u64) More) mshl.Error!?Value {
    var line: std.ArrayList(u8) = .empty;
    var held: [carry_max]u8 = undefined;
    while (true) {
        var chunk: []const u8 = undefined;
        if (carryOf(key)) |c| {
            const kept = c.bytes();
            @memcpy(held[0..kept.len], kept);
            chunk = held[0..kept.len];
            c.used = false;
        } else switch (more(ctx, id)) {
            .data => |d| chunk = d,
            .closed => return if (line.items.len > 0) .{ .str = line.items } else null,
            .failed => |m| return it.fail("recv-lines: {s}", .{m}),
        }
        const nl = std.mem.indexOfScalar(u8, chunk, '\n') orelse {
            try line.appendSlice(it.arena, chunk);
            continue;
        };
        try line.appendSlice(it.arena, chunk[0..nl]);
        const rest = chunk[nl + 1 ..];
        if (rest.len > 0 and !carryKeep(key, rest)) return it.fail("recv-lines: more connections are being read by line at once than this program can hold ({d})", .{max_carries});
        if (line.items.len > 0 and line.items[line.items.len - 1] == '\r') line.items.len -= 1;
        return .{ .str = line.items };
    }
}

/// The connection's next byte, as an int; null when the peer has
/// closed and nothing is left. A segment is taken in whole and handed
/// out a byte at a time from what is kept.
pub fn nextByte(it: *mshl.Interp, key: u64, ctx: *anyopaque, id: u64, more: *const fn (ctx: *anyopaque, id: u64) More) mshl.Error!?Value {
    if (carryOf(key)) |c| {
        const b = c.buf[c.pos];
        c.pos += 1;
        if (c.pos == c.len) c.used = false;
        return .{ .int = b };
    }
    switch (more(ctx, id)) {
        .data => |d| {
            if (d.len > 1 and !carryKeep(key, d[1..])) return it.fail("recv-bytes: more connections are being read at once than this program can hold ({d})", .{max_carries});
            return .{ .int = d[0] };
        },
        .closed => return null,
        .failed => |m| return it.fail("recv-bytes: {s}", .{m}),
    }
}

var line_source: mshl.Source = undefined;
var byte_source: mshl.Source = undefined;

fn nextSocketByte(ctx: *anyopaque, it: *mshl.Interp, arg: Value) mshl.Error!?Value {
    const s = try sockArg(it, arg, "recv-bytes", "socket");
    return nextByte(it, carryKey(false, s), ctx, s, moreFromSocket);
}

fn moreFromSocket(ctx: *anyopaque, id: u64) More {
    const n: *Net = @ptrCast(@alignCast(ctx));
    while (true) {
        {
            n.lockBuf();
            defer n.unlockBuf();
            const rep = ncall(n, .{ .tcp_recv = .{ .sock = id, .len = carry_max } }) orelse return .{ .failed = "the network service did not answer" };
            switch (rep) {
                .num => |x| return if (x.n == 0) .closed else .{ .data = n.received(x.n) },
                .net_err => |e| {
                    if (e.code == @intFromEnum(shared.NetErr.closed)) return .closed;
                    if (e.code != @intFromEnum(shared.NetErr.would_block)) return .{ .failed = errName(e.code) };
                },
                .ok => {},
            }
        }
        n.wait();
    }
}

fn nextSocketLine(ctx: *anyopaque, it: *mshl.Interp, arg: Value) mshl.Error!?Value {
    const s = try sockArg(it, arg, "recv-lines", "socket");
    return nextLine(it, carryKey(false, s), ctx, s, moreFromSocket);
}

/// Hand a connected socket to a fresh net view; the reply's cap is a
/// channel to that view, which owns the socket by the same number. Used
/// to give a socket to a worker (its net view becomes the handoff view).
pub fn handoff(n: *Net, sock: u64) ?u64 {
    switch (usys.callTypedCap(shared.NetReq, shared.NetResp, n.chan, .{ .handoff = .{ .sock = sock } }, 0)) {
        .ok => |ok| return if (ok.rep == .ok and ok.cap != 0) ok.cap else null,
        .err => return null,
    }
}

/// Wrap an existing socket number on view `n` as a `socket` handle — for
/// a worker adopting a handed-off socket (id keeps its number on the
/// handoff view).
pub fn socketValue(it: *mshl.Interp, n: *Net, id: u64) mshl.Error!Value {
    return it.newHandle("socket", id, n, dropSock);
}

fn errResult(it: *mshl.Interp, msg: []const u8) mshl.Error!Value {
    const r = try it.arena.create(mshl.Result);
    r.* = .{ .ok = false, .val = .{ .str = msg } };
    return .{ .result = r };
}

fn okResult(it: *mshl.Interp, v: Value) mshl.Error!Value {
    const r = try it.arena.create(mshl.Result);
    r.* = .{ .ok = true, .val = v };
    return .{ .result = r };
}

pub fn sockArg(it: *mshl.Interp, v: Value, cmd: []const u8, kind: []const u8) mshl.Error!u64 {
    if (v != .handle or !std.mem.eql(u8, v.handle.kind, kind)) return it.fail("{s}: a {s} expected, got a {s}", .{ cmd, kind, v.typeName() });
    if (v.handle.closed) return it.fail("{s}: the {s} is closed", .{ cmd, kind });
    return v.handle.id;
}

fn portArg(it: *mshl.Interp, v: Value, cmd: []const u8) mshl.Error!u64 {
    if (v != .int or v.int < 1 or v.int > 65535) return it.fail("{s}: a port (1-65535) expected", .{cmd});
    return @intCast(v.int);
}

/// null = not a network command.
fn addrText(a: std.mem.Allocator, bytes: [16]u8) mshl.Error![]const u8 {
    var text: [48]u8 = undefined;
    const w: [2]u64 = .{ std.mem.readInt(u64, bytes[0..8], .big), std.mem.readInt(u64, bytes[8..16], .big) };
    return try a.dupe(u8, shared.formatAddr(&text, w));
}

fn v4Bytes(ip: u32) [16]u8 {
    var b: [16]u8 = @splat(0);
    b[10] = 0xff;
    b[11] = 0xff;
    std.mem.writeInt(u32, b[12..16], ip, .big);
    return b;
}

fn addrBytes(text: []const u8) ?[16]u8 {
    const w = shared.parseAddr(text) orelse return null;
    var b: [16]u8 = undefined;
    std.mem.writeInt(u64, b[0..8], w[0], .big);
    std.mem.writeInt(u64, b[8..16], w[1], .big);
    return b;
}

fn isV4(b: [16]u8) bool {
    for (0..10) |i| if (b[i] != 0) return false;
    return b[10] == 0xff and b[11] == 0xff;
}

/// "a.b.c.d/nn" or "x::y/nn"; a missing prefix is /24 or /64.
fn prefixed(text: []const u8, out: *[16]u8, prefix: *u8) bool {
    const slash = std.mem.indexOfScalar(u8, text, '/');
    out.* = addrBytes(if (slash) |i| text[0..i] else text) orelse return false;
    const v4 = isV4(out.*);
    prefix.* = if (slash) |i| (std.fmt.parseInt(u8, text[i + 1 ..], 10) catch return false) else (if (v4) 24 else 64);
    return prefix.* <= (if (v4) @as(u8, 32) else 128);
}

fn ifaceRows(n: *Net, it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    if (n.chan == 0) return .{ .list = &.{} };
    const count = n.ifaceCount() orelse return it.fail("net-ifaces: the network service is unreachable", .{});
    const rows = try a.alloc(Value, @intCast(@min(count, 8)));
    for (rows, 0..) |*row, i| {
        const st = n.ifaceStatus(i) orelse return it.fail("net-ifaces: no such interface", .{});
        const resolvers = try a.alloc(Value, st.n_resolvers);
        for (resolvers, 0..) |*r, k| r.* = .{ .str = try addrText(a, st.resolvers[k]) };
        const time_servers = try a.alloc(Value, st.n_time_servers);
        for (time_servers, 0..) |*r, k| r.* = .{ .str = try addrText(a, v4Bytes(st.time_servers[k])) };
        var mb: [18]u8 = undefined;
        const mac = std.fmt.bufPrint(&mb, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ st.mac[0], st.mac[1], st.mac[2], st.mac[3], st.mac[4], st.mac[5] }) catch "";
        const up = st.flags & shared.IfaceStatus.flag_up != 0;
        const cells = try a.alloc(Value, 4);
        cells[0] = .{ .str = try a.dupe(u8, st.nameSlice()) };
        cells[1] = .{ .str = if (up and st.mode == .dhcp) "DHCP" else if (st.mode == .dhcp) "DHCP (no lease)" else if (st.mode == .static) "Static" else "Off" };
        cells[2] = .{ .str = if (up and st.ip4 != 0) try addrText(a, v4Bytes(st.ip4)) else "" };
        cells[3] = .{ .str = if (st.gw4 != 0) try addrText(a, v4Bytes(st.gw4)) else "" };
        row.* = try mshl.toValue(a, .{
            .id = try std.fmt.allocPrint(a, "{d}", .{i}),
            .cells = Value{ .list = cells },
            .index = @as(i64, @intCast(i)),
            .name = try a.dupe(u8, st.nameSlice()),
            .mac = try a.dupe(u8, mac),
            .mode = @tagName(st.mode),
            .up = up,
            .address = if (up and st.ip4 != 0) try addrText(a, v4Bytes(st.ip4)) else @as([]const u8, ""),
            .prefix = @as(i64, st.prefix4),
            .gateway = if (st.gw4 != 0) try addrText(a, v4Bytes(st.gw4)) else @as([]const u8, ""),
            .address6 = if (st.flags & shared.IfaceStatus.flag_ip6 != 0) try addrText(a, st.ip6) else @as([]const u8, ""),
            .prefix6 = @as(i64, st.prefix6),
            .gateway6 = if (st.flags & shared.IfaceStatus.flag_gw6 != 0) try addrText(a, st.gw6) else @as([]const u8, ""),
            .resolvers = Value{ .list = resolvers },
            .time_servers = Value{ .list = time_servers },
            .lease = @as(i64, st.lease_s),
            .rx = @as(i64, @intCast(st.rx_frames)),
            .tx = @as(i64, @intCast(st.tx_frames)),
        });
    }
    return .{ .list = rows };
}

// Wi-Fi. Over the control endpoint when this program holds it (it
// may then change what the machine is joined to), over its own view
// to read.

fn wcall(n: *Net, req: shared.NetReq) ?shared.NetResp {
    return switch (usys.callTyped(shared.NetReq, shared.NetResp, if (n.control != 0) n.control else n.chan, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

fn wbuf(n: *Net) ?[*]u8 {
    if (n.control != 0) return if (n.attachControl()) n.control_buf else null;
    return if (n.attach()) n.buf else null;
}

const wifi_states = [_][]const u8{ "idle", "joining", "proving the passphrase", "joined" };
const wifi_whys = [_][]const u8{
    "",
    "no network of that name answered",
    "the network did not take the passphrase",
    "the network is gone",
    "left",
    "the network is not protected the way that was asked for",
    "the card failed",
    "the network's handshake did not match what it announced",
};

const wifi_standards = [_][]const u8{ "", "802.11a", "802.11g", "802.11n", "802.11ac" };

fn wifiRead(n: *Net) ?shared.WifiStatus {
    const buf = wbuf(n) orelse return null;
    const rep = wcall(n, .wifi_status) orelse return null;
    if (rep != .ok) return null;
    return shared.WifiStatus.decode(buf[0..shared.WifiStatus.size]);
}

fn wifiStatus(n: *Net, it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    const st = wifiRead(n) orelse return try errResult(it, "this machine's network service drives no Wi-Fi card");
    if (!st.present) return try errResult(it, "the Wi-Fi card did not come up (the log says at which step)");
    var mb: [18]u8 = undefined;
    const ap = std.fmt.bufPrint(&mb, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ st.bssid[0], st.bssid[1], st.bssid[2], st.bssid[3], st.bssid[4], st.bssid[5] }) catch "";
    const joined = st.state == 3;
    var address: []const u8 = "";
    if (n.ifaceStatus(st.iface)) |ifs| {
        if (ifs.flags & shared.IfaceStatus.flag_up != 0 and ifs.ip4 != 0) address = try addrText(a, v4Bytes(ifs.ip4));
    }
    return try okResult(it, try mshl.toValue(a, .{
        .state = if (st.state < wifi_states.len) wifi_states[st.state] else "?",
        .network = try a.dupe(u8, st.ssid[0..st.ssid_len]),
        .protected = st.secured,
        .channel = @as(i64, if (joined) st.channel else 0),
        .standard = if (joined and st.standard < wifi_standards.len) wifi_standards[st.standard] else @as([]const u8, ""),
        .width_mhz = @as(i64, if (joined) st.width_mhz else 0),
        .rate_mbps = @as(f64, if (joined) @as(f64, @floatFromInt(st.rate_half_mbps)) / 2 else 0),
        .access_point = if (joined) try a.dupe(u8, ap) else @as([]const u8, ""),
        .interface = try std.fmt.allocPrint(a, "net{d}", .{st.iface}),
        .address = address,
        .why = if (st.why < wifi_whys.len) wifi_whys[st.why] else "?",
    }));
}

fn wifiScan(n: *Net, it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    if (n.control == 0) return try errResult(it, "not allowed");
    const buf = wbuf(n) orelse return it.fail("wifi-scan: cannot attach a buffer to the control endpoint", .{});
    switch (wcall(n, .wifi_scan) orelse return try errResult(it, "the network service is unreachable")) {
        .ok => {},
        else => return try errResult(it, "this machine has no Wi-Fi card that came up"),
    }
    var count: usize = 0;
    var waited: u32 = 0;
    while (waited < 120) : (waited += 1) {
        usys.sleepMs(100);
        const rep = wcall(n, .wifi_networks) orelse return try errResult(it, "the network service is unreachable");
        if (rep != .num) return try errResult(it, "the scan failed");
        count = @intCast(rep.num.n & 0xffff);
        if (rep.num.n >> 16 == 0) break;
    }
    var nets: [32]shared.WifiNet = undefined;
    const kept = heardNets(buf, count, &nets);
    const rows = try a.alloc(Value, kept);
    for (rows, nets[0..kept], 0..) |*row, w, i| {
        var name: [32]u8 = undefined;
        for (w.ssid[0..w.ssid_len], 0..) |ch, k| name[k] = if (ch >= 0x20 and ch < 0x7f) ch else '?';
        row.* = try mshl.toValue(a, .{
            .id = try std.fmt.allocPrint(a, "{d}", .{i}),
            .name = try a.dupe(u8, name[0..w.ssid_len]),
            .signal = @as(i64, w.rssi),
            .channel = @as(i64, w.channel),
            .security = securityText(w.security),
        });
    }
    return try okResult(it, .{ .list = rows });
}

fn securityText(security: u8) []const u8 {
    return switch (security) {
        0 => "open",
        1 => "WPA2 passphrase",
        else => "not one this system does",
    };
}

/// `wifi-heard`: what the last scan heard, as a list's rows (`id` the
/// network's name, cells its name, protection and signal), without
/// scanning again. For a form: its view is drawn many times and a scan
/// takes seconds, so the form scans once (`wifi-scan`) and draws from
/// this. Empty where there is nothing to say.
fn wifiHeard(n: *Net, it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    const none: Value = .{ .list = &.{} };
    if (n.control == 0) return none;
    const buf = wbuf(n) orelse return none;
    const rep = wcall(n, .wifi_networks) orelse return none;
    if (rep != .num) return none;
    var nets: [32]shared.WifiNet = undefined;
    const kept = heardNets(buf, @intCast(rep.num.n & 0xffff), &nets);
    const rows = try a.alloc(Value, kept);
    for (rows, nets[0..kept]) |*row, w| {
        var name: [32]u8 = undefined;
        for (w.ssid[0..w.ssid_len], 0..) |ch, k| name[k] = if (ch >= 0x20 and ch < 0x7f) ch else '?';
        const cells = try a.alloc(Value, 3);
        cells[0] = .{ .str = try a.dupe(u8, name[0..w.ssid_len]) };
        cells[1] = .{ .str = securityText(w.security) };
        cells[2] = .{ .str = try std.fmt.allocPrint(a, "{d} dBm", .{w.rssi}) };
        row.* = try mshl.toValue(a, .{
            .id = cells[0].str,
            .cells = Value{ .list = cells },
        });
    }
    return .{ .list = rows };
}

/// One row a name, the strongest of its access points first; a network
/// that hides its name is not one to join by name. How many were kept.
fn heardNets(buf: [*]u8, count: usize, nets: *[32]shared.WifiNet) usize {
    var kept: usize = 0;
    for (0..@min(count, nets.len)) |i| {
        const w = shared.WifiNet.decode(buf[i * shared.WifiNet.size ..][0..shared.WifiNet.size]);
        if (w.ssid_len == 0) continue;
        const same = for (nets[0..kept]) |*k| {
            if (k.security == w.security and std.mem.eql(u8, k.ssid[0..k.ssid_len], w.ssid[0..w.ssid_len])) break k;
        } else null;
        if (same) |k| {
            if (w.rssi > k.rssi) k.* = w;
        } else {
            nets[kept] = w;
            kept += 1;
        }
    }
    std.mem.sort(shared.WifiNet, nets[0..kept], {}, struct {
        fn stronger(_: void, x: shared.WifiNet, y: shared.WifiNet) bool {
            return x.rssi > y.rssi;
        }
    }.stronger);
    return kept;
}

/// The saved networks, from the host's file; false when this host
/// holds none or cannot read it.
fn loadSaved(n: *Net, list: *wifinets.List) bool {
    const store = n.wifi_store orelse return false;
    var text: [wifinets.max_text]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    const t = store.read(&text) orelse return false;
    return wifinets.parse(t, list) != null;
}

/// Write the list and have the service read it; why not, when not.
fn storeSaved(n: *Net, list: *wifinets.List) ?[]const u8 {
    const store = n.wifi_store orelse return "this program does not hold the system's settings";
    var text: [wifinets.max_text]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    const t = wifinets.format(list, &text) orelse return "the list does not fit its file";
    if (!store.write(t)) return "the settings file could not be written";
    // The service keeps its own copy; a service given no view of the
    // settings reads it at its next start, if it has one then.
    _ = wcall(n, .wifi_reload);
    return null;
}

/// How the last scan says a network is protected (shared.WifiNet's
/// `security`); null when the scan did not hear it. One name may be
/// on several access points protected differently: the answer is the
/// way this system can join it, if any of them offers one.
fn heardAs(n: *Net, buf: [*]u8, name: []const u8) ?u8 {
    const rep = wcall(n, .wifi_networks) orelse return null;
    if (rep != .num) return null;
    var best: ?u8 = null;
    for (0..@min(rep.num.n & 0xffff, 32)) |i| {
        const w = shared.WifiNet.decode(buf[i * shared.WifiNet.size ..][0..shared.WifiNet.size]);
        if (!std.mem.eql(u8, w.ssid[0..w.ssid_len], name)) continue;
        const rank = [_]u8{ 1, 2, 0 };
        if (best == null or rank[@min(w.security, 2)] > rank[@min(best.?, 2)]) best = w.security;
    }
    return best;
}

/// `pass`: null when none was given (the saved key is used, or the
/// passphrase asked for); "" says the network is open.
fn wifiJoin(n: *Net, it: *mshl.Interp, name: []const u8, pass: ?[]const u8) mshl.Error!Value {
    if (n.control == 0) return try errResult(it, "not allowed");
    if (name.len == 0 or name.len > 32) return try errResult(it, "a network's name is 1 to 32 bytes");
    const buf = wbuf(n) orelse return it.fail("wifi-join: cannot attach a buffer to the control endpoint", .{});

    var list: wifinets.List = .{};
    defer list.wipe();
    const have_list = loadSaved(n, &list);
    var key: ?[wifinets.key_len]u8 = null;
    defer if (key) |*k| std.crypto.secureZero(u8, k);
    var from_saved = false;
    const bad_pass = "a passphrase is 8 to 63 characters";
    if (pass) |p| {
        if (p.len != 0) key = wpa.pmkFromPassphrase(p, name) orelse return try errResult(it, bad_pass);
    } else if (list.find(name)) |s| {
        key = s.key;
        from_saved = true;
    } else {
        const security = heardAs(n, buf, name);
        if (security != null and security.? > 1) return try errResult(it, "that network is protected in a way this system does not do (it does WPA2 with a passphrase)");
        if (security == null or security.? == 1) {
            const ask = n.ask_hidden orelse return try errResult(it, "the network's passphrase is needed: wifi-join NAME PASSPHRASE");
            var typed: [64]u8 = undefined;
            defer std.crypto.secureZero(u8, &typed);
            const len = ask(if (security == null) "passphrase (nothing, for an open network): " else "passphrase: ", &typed);
            if (len == 0 and security != null) return try errResult(it, "no passphrase given");
            if (len != 0) key = wpa.pmkFromPassphrase(typed[0..len], name) orelse return try errResult(it, bad_pass);
        }
    }

    @memcpy(buf[0..name.len], name);
    if (key) |*k| @memcpy(buf[64..][0..k.len], k);
    const rep = wcall(n, .{ .wifi_join = .{ .ssid_len = name.len, .key_len = if (key != null) wifinets.key_len else 0 } });
    @memset(buf[64..128], 0);
    switch (rep orelse return try errResult(it, "the network service is unreachable")) {
        .ok => {},
        .net_err => |e| return try errResult(it, if (e.code == @intFromEnum(shared.NetErr.denied)) "not allowed" else "this machine has no Wi-Fi card that came up"),
        else => return try errResult(it, "bad reply"),
    }
    // The outcome: joined, or said why not. A network that is not
    // there yet is looked for again by the service; that is not
    // waited for here.
    var waited: u32 = 0;
    const why: []const u8 = while (waited < 300) : (waited += 1) {
        usys.sleepMs(100);
        const st = wifiRead(n) orelse return try errResult(it, "the network service is unreachable");
        if (st.state == 3) break "";
        const said = if (st.why < wifi_whys.len) wifi_whys[st.why] else "?";
        if (st.state == 0 and st.why != 0) break said;
        if (st.state == 1 and st.why != 0 and waited > 20) break said;
    } else "no outcome in 30 seconds";
    if (why.len != 0) {
        if (from_saved and std.mem.eql(u8, why, wifi_whys[2])) return try errResult(it, "the network did not take the saved key; `wifi-forget` it, then join again to be asked for its passphrase");
        return try errResult(it, why);
    }
    // Joined: from now on it is joined without asking.
    if (!from_saved and n.wifi_store != null) {
        if (!have_list) return try errResult(it, "joined, and not saved: the saved networks' file could not be read, and is left as it is");
        if (!list.put(name, key)) return try errResult(it, "joined, and not saved: as many networks are saved as the list holds (`wifi-forget` one)");
        if (storeSaved(n, &list)) |e| return try errResult(it, try std.fmt.allocPrint(it.arena, "joined, and not saved: {s}", .{e}));
    }
    return try wifiStatus(n, it);
}

fn wifiSaved(n: *Net, it: *mshl.Interp) mshl.Error!Value {
    if (n.wifi_store == null) return try errResult(it, "this program does not hold the system's settings");
    var list: wifinets.List = .{};
    defer list.wipe();
    if (!loadSaved(n, &list)) return try errResult(it, "the saved networks' file could not be read");
    const rows = try it.arena.alloc(Value, list.n);
    for (rows, list.slice()) |*row, *s| {
        var name: [32]u8 = undefined;
        for (s.name(), 0..) |ch, k| name[k] = if (ch >= 0x20 and ch < 0x7f) ch else '?';
        row.* = try mshl.toValue(it.arena, .{
            .name = try it.arena.dupe(u8, name[0..s.ssid_len]),
            .protected = s.key != null,
        });
    }
    return try okResult(it, .{ .list = rows });
}

fn wifiForget(n: *Net, it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    if (n.wifi_store == null) return try errResult(it, "this program does not hold the system's settings");
    var list: wifinets.List = .{};
    defer list.wipe();
    if (!loadSaved(n, &list)) return try errResult(it, "the saved networks' file could not be read");
    if (!list.remove(name)) return try errResult(it, "no saved network has that name");
    if (storeSaved(n, &list)) |e| return try errResult(it, e);
    return try okResult(it, .{ .str = "forgotten; a network joined now stays joined until it is left" });
}

fn configureIface(n: *Net, it: *mshl.Interp, index: u64, rec: mshl.Record) mshl.Error!Value {
    if (n.control == 0) return try errResult(it, "not allowed");
    if (!n.attachControl()) return it.fail("net-configure: cannot attach a buffer to the control endpoint", .{});
    var cfg: shared.IfaceConfig = .{};
    const modev = rec.get("mode") orelse return try errResult(it, "a mode is required: static, dhcp or off");
    if (modev != .str) return try errResult(it, "a mode is a word");
    cfg.mode = std.meta.stringToEnum(shared.IfaceMode, modev.str) orelse return try errResult(it, "a mode is static, dhcp or off");
    var b: [16]u8 = undefined;
    var p: u8 = 0;
    if (rec.get("address")) |v| if (v == .str and v.str.len > 0) {
        if (!prefixed(v.str, &b, &p) or !isV4(b)) return try errResult(it, "a bad IPv4 address (a.b.c.d/nn)");
        cfg.ip4 = std.mem.readInt(u32, b[12..16], .big);
        cfg.prefix4 = p;
    };
    if (rec.get("gateway")) |v| if (v == .str and v.str.len > 0) {
        const g = addrBytes(v.str) orelse return try errResult(it, "a bad gateway address");
        if (!isV4(g)) return try errResult(it, "a bad gateway address");
        cfg.gw4 = std.mem.readInt(u32, g[12..16], .big);
    };
    if (rec.get("address6")) |v| if (v == .str and v.str.len > 0) {
        if (!prefixed(v.str, &b, &p) or isV4(b)) return try errResult(it, "a bad IPv6 address (x::y/nn)");
        cfg.ip6 = b;
        cfg.prefix6 = p;
    };
    if (rec.get("gateway6")) |v| if (v == .str and v.str.len > 0) {
        const g = addrBytes(v.str) orelse return try errResult(it, "a bad IPv6 gateway");
        if (isV4(g)) return try errResult(it, "a bad IPv6 gateway");
        cfg.gw6 = g;
    };
    if (rec.get("resolvers")) |v| if (v == .list) {
        for (v.list) |item| {
            if (item != .str or cfg.n_resolvers == 4) continue;
            cfg.resolvers[cfg.n_resolvers] = addrBytes(item.str) orelse return try errResult(it, "a bad resolver address");
            cfg.n_resolvers += 1;
        }
    };
    cfg.encode(n.control_buf[0..shared.IfaceConfig.size]);
    return switch (usys.callTyped(shared.NetReq, shared.NetResp, n.control, .{ .iface_configure = .{ .iface = index } }, 0)) {
        .ok => |rep| switch (rep) {
            .ok => try okResult(it, .{ .int = @intCast(index) }),
            .net_err => |e| try errResult(it, switch (std.enums.fromInt(shared.NetErr, e.code) orelse .bad) {
                .denied => "not allowed",
                .bad => "bad configuration or no such interface",
                else => "refused",
            }),
            else => try errResult(it, "bad reply"),
        },
        .err => try errResult(it, "the network service is unreachable"),
    };
}

/// A filtering resolver on offer, as `net-resolver` lists it.
pub const ResolverPresetInfo = struct { choice: []const u8, label: []const u8, addresses: []const []const u8, dot_name: []const u8, blocks_as: []const u8 };
const resolver_info_shape = mshl.shapeOf(ResolverInfo);
const resolver_set_result = mshl.resultShape(.string, .string);

/// What `net-resolver` answers.
pub const ResolverInfo = struct {
    /// `auto` (no choice made: the settings' list, then the leases'),
    /// `dhcp`, `custom`, `quad9`, `cloudflare-malware`.
    choice: []const u8,
    /// Asked now, in order.
    resolvers: []const []const u8,
    /// The settings' own list (what `custom` asks).
    custom: []const []const u8,
    presets: []const ResolverPresetInfo,
};

fn addrList(it: *mshl.Interp, words: []const [16]u8) mshl.Error![]const []const u8 {
    const out = try it.arena.alloc([]const u8, words.len);
    for (words, 0..) |w, i| out[i] = try addrText(it.arena, w);
    return out;
}

fn resolverInfo(n: *Net, it: *mshl.Interp) mshl.Error!Value {
    if (!n.attach()) return it.fail("net-resolver: cannot attach a buffer to the network view", .{});
    const rep = ncall(n, .resolver_status) orelse return it.fail("net-resolver: the network service did not answer", .{});
    if (rep != .ok) return it.fail("net-resolver: the network service refused", .{});
    const st = shared.ResolverStatus.decode(n.buf[0..shared.ResolverStatus.size]) orelse return it.fail("net-resolver: a bad record", .{});
    var presets: [shared.resolver_presets.len]ResolverPresetInfo = undefined;
    for (shared.resolver_presets, 0..) |p, i| presets[i] = .{ .choice = p.choice.word(), .label = p.label, .addresses = p.addrs, .dot_name = p.dot_name, .blocks_as = p.blocks_as };
    return mshl.toValue(it.arena, ResolverInfo{
        .choice = st.choice.word(),
        .resolvers = try addrList(it, st.active[0..st.n_active]),
        .custom = try addrList(it, st.custom[0..st.n_custom]),
        .presets = &presets,
    });
}

fn resolverSet(n: *Net, it: *mshl.Interp, word: []const u8, addrs: ?[]const Value) mshl.Error!Value {
    const choice = shared.ResolverChoice.fromWord(word) orelse return try errResult(it, "a choice is dhcp, custom, quad9 or cloudflare-malware");
    if (n.control == 0) return try errResult(it, "not allowed");
    if (!n.attachControl()) return it.fail("net-resolver-set: cannot attach a buffer to the control endpoint", .{});
    var st: shared.ResolverStatus = .{ .choice = choice };
    if (addrs) |list| for (list) |item| {
        if (item != .str) return try errResult(it, "an address is a string");
        if (st.n_custom == 4) return try errResult(it, "four addresses at most");
        st.custom[st.n_custom] = addrBytes(item.str) orelse return try errResult(it, "a bad resolver address");
        st.n_custom += 1;
    };
    if (choice == .custom and st.n_custom == 0) return try errResult(it, "custom needs the addresses to ask");
    st.encode(n.control_buf[0..shared.ResolverStatus.size]);
    return switch (usys.callTyped(shared.NetReq, shared.NetResp, n.control, .resolver_set, 0)) {
        .ok => |rep| switch (rep) {
            .ok => try okResult(it, .{ .str = choice.word() }),
            .net_err => |e| try errResult(it, errName(e.code)),
            else => try errResult(it, "bad reply"),
        },
        .err => try errResult(it, "the network service is unreachable"),
    };
}

pub fn call(n: *Net, it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    const is = std.mem.eql;
    if (is(u8, name, "net-ifaces")) return try ifaceRows(n, it);
    if (is(u8, name, "net-resolver")) return try resolverInfo(n, it);
    if (is(u8, name, "net-resolver-set")) return try resolverSet(n, it, args[0].str, if (args.len > 1 and args[1] == .list) args[1].list else null);
    if (is(u8, name, "net-admin")) return Value{ .bool = n.control != 0 };
    if (is(u8, name, "wifi")) return try wifiStatus(n, it);
    if (is(u8, name, "wifi-scan")) return try wifiScan(n, it);
    if (is(u8, name, "wifi-heard")) return try wifiHeard(n, it);
    if (is(u8, name, "wifi-join")) {
        if (args.len < 1 or args[0] != .str or (args.len > 1 and args[1] != .str)) return it.fail("wifi-join: NAME and, for a protected network, its PASSPHRASE expected", .{});
        return try wifiJoin(n, it, args[0].str, if (args.len > 1) args[1].str else null);
    }
    if (is(u8, name, "wifi-saved")) return try wifiSaved(n, it);
    if (is(u8, name, "wifi-tally")) {
        const buf = wbuf(n) orelse return it.fail("wifi-tally: cannot attach a buffer to the network service", .{});
        const rep = wcall(n, .wifi_tally) orelse return try errResult(it, "the network service is unreachable");
        if (rep != .num) return try errResult(it, "this machine's network service drives no Wi-Fi card");
        return try okResult(it, .{ .str = try it.arena.dupe(u8, buf[0..@min(rep.num.n, 2048)]) });
    }
    if (is(u8, name, "wifi-forget")) {
        if (args.len < 1 or args[0] != .str) return it.fail("wifi-forget: NAME expected", .{});
        return try wifiForget(n, it, args[0].str);
    }
    if (is(u8, name, "wifi-leave")) {
        if (n.control == 0) return try errResult(it, "not allowed");
        return switch (wcall(n, .wifi_leave) orelse return try errResult(it, "the network service is unreachable")) {
            .ok => try okResult(it, .{ .str = "left" }),
            else => try errResult(it, "this machine has no Wi-Fi card that came up"),
        };
    }
    if (is(u8, name, "net-configure")) {
        if (args.len < 2 or args[0] != .int or args[0].int < 0 or args[1] != .record) return it.fail("net-configure: INDEX and a configuration record expected", .{});
        return try configureIface(n, it, @intCast(args[0].int), args[1].record);
    }
    if (is(u8, name, "connect")) {
        // An address, or a name the service resolves: each address is
        // tried in turn until one answers.
        const port = try portArg(it, args[1], "connect");
        if (!n.attach()) return it.fail("connect: cannot attach a buffer to the network view", .{});
        return switch (n.connectHost(args[0].str, port)) {
            .sock => |s| try okResult(it, try it.newHandle("socket", s, n, dropSock)),
            .failed => |m| try errResult(it, m),
        };
    }
    if (is(u8, name, "resolve")) {
        return switch (n.resolveRaw(args[0].str)) {
            .addresses => |r| blk: {
                const list = try it.arena.alloc(Value, r.n);
                for (r.words[0..r.n], 0..) |w, i| {
                    var text: [40]u8 = undefined;
                    list[i] = .{ .str = try it.arena.dupe(u8, shared.formatAddr(&text, w)) };
                }
                break :blk try okResult(it, .{ .list = list });
            },
            .failed => |m| try errResult(it, m),
        };
    }
    if (is(u8, name, "listen")) {
        if (args.len != 1) return it.fail("listen: PORT expected", .{});
        const port = try portArg(it, args[0], "listen");
        if (!n.attach()) return it.fail("listen: cannot attach a buffer to the network view", .{});
        const rep = ncall(n, .{ .tcp_listen = .{ .port = port } }) orelse return it.fail("listen: the network service did not answer", .{});
        return switch (rep) {
            .num => |x| blk: {
                n.watch(x.n);
                break :blk try okResult(it, try it.newHandle("listener", x.n, n, dropSock));
            },
            .net_err => |e| try errResult(it, errName(e.code)),
            .ok => it.fail("listen: unexpected reply", .{}),
        };
    }
    if (is(u8, name, "accept-connection")) {
        const lv = input orelse (if (args.len > 0) args[0] else return it.fail("accept-connection: a listener expected", .{}));
        const l = try sockArg(it, lv, "accept-connection", "listener");
        while (true) {
            const rep = ncall(n, .{ .tcp_accept = .{ .sock = l } }) orelse return it.fail("accept-connection: the network service did not answer", .{});
            switch (rep) {
                .num => |x| {
                    n.watch(x.n);
                    return try okResult(it, try it.newHandle("socket", x.n, n, dropSock));
                },
                .net_err => |e| if (e.code != @intFromEnum(shared.NetErr.would_block)) return try errResult(it, errName(e.code)),
                .ok => {},
            }
            n.wait();
        }
    }
    if (is(u8, name, "send")) {
        if (args.len != 2) return it.fail("send: SOCKET DATA expected", .{});
        const s = try sockArg(it, args[0], "send", "socket");
        const data: []const u8 = switch (args[1]) {
            .str => |t| t,
            .bytes => |b| b,
            else => return it.fail("send: a string or bytes expected, got a {s}", .{args[1].typeName()}),
        };
        var off: usize = 0;
        while (off < data.len) {
            const len = @min(piece, data.len - off);
            n.lockBuf();
            @memcpy(n.buf[0..len], data[off .. off + len]);
            const rep_or = ncall(n, .{ .tcp_send = .{ .sock = s, .len = len } });
            n.unlockBuf();
            const rep = rep_or orelse return it.fail("send: the network service did not answer", .{});
            switch (rep) {
                .num => |x| off += x.n,
                .net_err => |e| {
                    if (e.code != @intFromEnum(shared.NetErr.would_block)) return try errResult(it, errName(e.code));
                    n.wait(); // the bell rings when an ACK frees room
                },
                .ok => {},
            }
        }
        return try okResult(it, .{ .int = @intCast(off) });
    }
    if (is(u8, name, "recv")) {
        const sv = input orelse (if (args.len > 0) args[0] else return it.fail("recv: a socket expected", .{}));
        const s = try sockArg(it, sv, "recv", "socket");
        if (try carried(it, carryKey(false, s))) |v| return v; // what `recv-lines` read past its last line
        const max: u64 = if (args.len > 1 and args[1] == .int and args[1].int > 0) @min(@as(u64, @intCast(args[1].int)), shared.net_max_recv) else shared.net_max_recv;
        while (true) {
            n.lockBuf();
            const rep = ncall(n, .{ .tcp_recv = .{ .sock = s, .len = max } }) orelse {
                n.unlockBuf();
                return it.fail("recv: the network service did not answer", .{});
            };
            switch (rep) {
                .num => |x| {
                    const got = n.received(x.n);
                    n.unlockBuf();
                    return try okResult(it, .{ .bytes = try it.arena.dupe(u8, got) });
                },
                .net_err => |e| {
                    n.unlockBuf();
                    if (e.code != @intFromEnum(shared.NetErr.would_block)) return try errResult(it, errName(e.code));
                },
                .ok => n.unlockBuf(),
            }
            n.wait();
        }
    }
    if (is(u8, name, "recv-lines")) {
        const sv = input orelse (if (args.len > 0) args[0] else return it.fail("recv-lines: a socket expected", .{}));
        _ = try sockArg(it, sv, "recv-lines", "socket");
        line_source = .{ .ctx = n, .next = nextSocketLine };
        return try it.itemsFrom(&line_source, sv);
    }
    if (is(u8, name, "recv-bytes")) {
        const sv = input orelse (if (args.len > 0) args[0] else return it.fail("recv-bytes: a socket expected", .{}));
        _ = try sockArg(it, sv, "recv-bytes", "socket");
        byte_source = .{ .ctx = n, .next = nextSocketByte };
        return try it.itemsFrom(&byte_source, sv);
    }
    if (is(u8, name, "udp-bind")) {
        const port = args[0].int;
        if (port < 0 or port > 65535) return it.fail("udp-bind: a port (0-65535) expected", .{});
        return switch (n.udpBindRaw(@intCast(port))) {
            .sock => |u| try okResult(it, try it.newHandle("udp", u, n, dropSock)),
            .failed => |m| try errResult(it, m),
        };
    }
    if (is(u8, name, "udp-send")) {
        const u = try sockArg(it, args[0], "udp-send", "udp");
        const port = try portArg(it, args[2], "udp-send");
        const data: []const u8 = switch (args[3]) {
            .str => |t| t,
            .bytes => |b| b,
            else => unreachable,
        };
        if (data.len > shared.udp_max) return it.fail("udp-send: a datagram is at most {d} bytes", .{shared.udp_max});
        const to = switch (n.addressesOf(args[1].str)) {
            .addresses => |r| r.words[0],
            .failed => |m| return try errResult(it, m),
        };
        if (n.udpSendRaw(u, to, port, data)) |m| return try errResult(it, m);
        return try okResult(it, .{ .int = @intCast(data.len) });
    }
    if (is(u8, name, "udp-recv")) {
        const uv = input orelse (if (args.len > 0) args[0] else return it.fail("udp-recv: a udp socket expected", .{}));
        const u = try sockArg(it, uv, "udp-recv", "udp");
        return switch (n.udpRecvRaw(u)) {
            .datagram => |d| blk: {
                var text: [40]u8 = undefined;
                const from = try it.arena.dupe(u8, shared.formatAddr(&text, d.from));
                const data = try it.arena.dupe(u8, d.data);
                break :blk try okResult(it, try mshl.toValue(it.arena, Datagram{ .from = from, .port = @intCast(d.port), .data = .{ .bytes = data } }));
            },
            .failed => |m| try errResult(it, m),
        };
    }
    if (is(u8, name, "close")) {
        const sv = input orelse (if (args.len > 0) args[0] else return it.fail("close: a socket or listener expected", .{}));
        if (sv != .handle) return it.fail("close: a socket or listener expected, got a {s}", .{sv.typeName()});
        if (!sv.handle.closed) {
            carryDrop(carryKey(false, sv.handle.id));
            _ = ncall(n, .{ .tcp_close = .{ .sock = sv.handle.id } });
            it.closeHandle(sv);
        }
        return .nothing;
    }
    if (is(u8, name, "status")) {
        const sv = input orelse (if (args.len > 0) args[0] else return it.fail("status: a socket expected", .{}));
        if (sv != .handle) return it.fail("status: a socket or listener expected, got a {s}", .{sv.typeName()});
        if (sv.handle.closed) return .{ .str = "closed" };
        if (std.mem.eql(u8, sv.handle.kind, "udp")) return .{ .str = "bound" };
        const rep = ncall(n, .{ .tcp_status = .{ .sock = sv.handle.id } }) orelse return it.fail("status: the network service did not answer", .{});
        return switch (rep) {
            .num => |x| .{ .str = stateName(x.n) },
            else => .{ .str = "closed" },
        };
    }
    return null;
}

pub const command_names = [_][]const u8{ "connect", "listen", "accept-connection", "send", "recv", "recv-lines", "recv-bytes", "close", "status", "udp-bind", "udp-send", "udp-recv", "resolve", "net-ifaces", "net-configure", "net-admin", "net-resolver", "net-resolver-set", "wifi", "wifi-scan", "wifi-heard", "wifi-join", "wifi-leave", "wifi-saved", "wifi-forget", "wifi-tally" };
