//! The resolver: names to addresses over the interfaces' resolvers, with a cache.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const shared = @import("shared");
const usys = @import("../usys.zig");
const mosslib = @import("mosslib");
const dns = mosslib.dns;
const addr = @import("addr.zig");
const dhcp = @import("dhcp.zig");
const serve = @import("serve.zig");
const udp = @import("udp.zig");
const util = @import("util.zig");

// Names: a lookup asks the configured resolvers, in order, for AAAA
// and A at once (two ids), retries on the tick, and answers when both
// came back or the last resolver gave up on it. Answers are cached
// by their TTL (a name that does not exist for a minute). The
// resolver's own port is one UDP port chosen at boot; what arrives on
// it is a DNS reply or nothing.

const max_lookups = 8;
pub const max_resolvers = 4;
const cache_len = 16;
// Four tries of 250 ms: a second per resolver before the next is asked
// and this one is left alone — a forwarder over TLS under load (the dot
// drill's, 644 ms) or a cold recursive lookup must not be given up on,
// while a name server that is not there costs a second once in thirty.
const lookup_tries = 4;
// 250 between tries: a resolver answers in tens of milliseconds, and the
// first query to one just leased may be dropped while its MAC is asked
// for, so the wait is what such a lookup pays once (2026-09-18).
const lookup_wait_ms: i64 = 250;
const negative_ttl_s: u32 = 60;
const max_ttl_s: u32 = 3600;

pub var resolvers: [max_resolvers]addr.Addr = undefined;
pub var n_resolvers: usize = 0;
/// A resolver that answered nothing through a lookup's tries is left
/// alone until this time: the desktop's cluster stack lists the node's
/// own name server first, which its profile does not run, and every
/// new host paid a second of silence before slirp's resolver was asked
/// (2026-09-18). Reset with the list.
pub var resolver_silent_until: [max_resolvers]i64 = @splat(0);
const resolver_silence_ms: i64 = 30_000;

/// The first resolver at or after `from` that is not being left alone
/// (the last one is always asked, so a lookup can still fail honestly).
pub fn isLoopback(a: addr.Addr) bool {
    if (addr.isV4Mapped(a)) return (addr.v4Of(a) >> 24) == 127;
    return addr.eq(a, addr.fromWords(0, 1));
}

fn liveResolver(from: usize) usize {
    const now = nowMs();
    var i = from;
    while (i + 1 < n_resolvers and (resolver_silent_until[i] > now or !resolverListens(resolvers[i]))) i += 1;
    return i;
}

/// A resolver at one of this stack's own addresses is delivered to
/// here, to a socket bound to port 53 — and when none is, there is
/// nothing to wait for: the desktop lists the node's name server the
/// profile does not run, and the first lookup of every 30 s paid a
/// second of silence to find that out (2026-09-24).
fn resolverListens(r: addr.Addr) bool {
    if (!dhcp.isLocalAddr(r)) return true;
    for (&udp.udps) |*u| if (u.used and u.lport == 53) return true;
    return false;
}
pub var resolver_port: u16 = 0;

const Lookup = struct {
    used: bool = false,
    badge: u64 = 0,
    bell: u64 = 0,
    name: [dns.max_name]u8 = undefined,
    name_len: usize = 0,
    /// The AAAA and A queries in flight: ids, and which have answered.
    ids: [2]u16 = .{ 0, 0 },
    got: [2]bool = .{ false, false },
    nx: bool = false,
    /// The last resolver refused, or could not, answer.
    declined: bool = false,
    /// The resolver refused the name by its filter: an extended DNS
    /// error saying so, or an answer of only 0.0.0.0 / ::.
    blocked: bool = false,
    resolver: usize = 0,
    tries: u32 = 0,
    sent_at: i64 = 0,
    started_ms: i64 = 0,
    addrs: [shared.resolve_max][2]u64 = undefined,
    n: usize = 0,
    /// The answers by family as they came (AAAA, then A), merged into
    /// `addrs` when the lookup finishes: the family with a way out first,
    /// the two alternating, so eight AAAA records ahead of eight A
    /// records cannot leave a client with nothing it can reach (google,
    /// 2026-09-18: every address it tried was v6 on a v4-only lease).
    by_family: [2][shared.resolve_max][2]u64 = undefined,
    n_by_family: [2]usize = .{ 0, 0 },
    ttl: u32 = max_ttl_s,
    done: bool = false,
    err: ?shared.NetErr = null,

    fn nameSlice(l: *const Lookup) []const u8 {
        return l.name[0..l.name_len];
    }
};

const CacheEntry = struct {
    used: bool = false,
    name: [dns.max_name]u8 = undefined,
    name_len: usize = 0,
    addrs: [shared.resolve_max][2]u64 = undefined,
    n: usize = 0,
    err: ?shared.NetErr = null,
    expires_ms: i64 = 0,
};

pub var lookups: [max_lookups]Lookup = @splat(.{});
var cache: [cache_len]CacheEntry = @splat(.{});
var next_query_id: u16 = 0;

pub fn nowMs() i64 {
    const hz = usys.cycleHz();
    if (hz == 0) return 0;
    return @intCast(usys.cycles() / (hz / 1000));
}

pub fn lookupOf(badge: u64, idx: u64) ?*Lookup {
    if (idx < shared.lookup_base or idx - shared.lookup_base >= max_lookups) return null;
    const l = &lookups[idx - shared.lookup_base];
    if (!l.used or l.badge != badge) return null;
    return l;
}

pub fn lookupRing(l: *Lookup) void {
    if (l.bell != 0) _ = usys.notifySignal(l.bell, 1);
}

fn cacheFind(name: []const u8) ?*CacheEntry {
    const now = nowMs();
    for (&cache) |*c| {
        if (!c.used) continue;
        if (now >= c.expires_ms) {
            c.used = false;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(c.name[0..c.name_len], name)) return c;
    }
    return null;
}

/// Forget every answer: the resolvers changed, and an answer from the
/// ones before must not outlive them (a name a filter refuses would
/// otherwise resolve for as long as its TTL).
pub fn cacheClear() void {
    cache = @splat(.{});
}

fn cachePut(l: *const Lookup) void {
    var slot: ?*CacheEntry = null;
    var oldest: i64 = std.math.maxInt(i64);
    for (&cache) |*c| {
        if (!c.used) {
            slot = c;
            break;
        }
        if (c.expires_ms < oldest) {
            oldest = c.expires_ms;
            slot = c;
        }
    }
    const c = slot orelse return;
    const ttl_s: u32 = if (l.err != null) negative_ttl_s else @max(@min(l.ttl, max_ttl_s), 1);
    c.* = .{ .used = true, .name_len = l.name_len, .addrs = l.addrs, .n = l.n, .err = l.err, .expires_ms = nowMs() + @as(i64, ttl_s) * 1000 };
    @memcpy(c.name[0..l.name_len], l.nameSlice());
}

pub fn resolverInit() void {
    resolver_port = @intCast(49152 + (usys.cycles() % 16000));
    next_query_id = @truncate(usys.cycles() >> 8);
}

fn queryId() u16 {
    next_query_id +%= 0x9e37; // a stride that walks the space
    if (next_query_id == 0) next_query_id = 1;
    return next_query_id;
}

/// Send the queries the lookup still lacks to its current resolver.
fn lookupSend(l: *Lookup) void {
    if (l.resolver >= n_resolvers) return; // the list shrank under a reconfigure
    const types = [_]dns.Type{ .aaaa, .a };
    for (types, 0..) |t, k| {
        if (l.got[k]) continue;
        l.ids[k] = queryId();
        var q: [512]u8 = undefined;
        const n = dns.buildQuery(&q, l.ids[k], l.nameSlice(), t) catch continue;
        udp.emit(resolver_port, resolvers[l.resolver], 53, q[0..n]);
    }
    l.sent_at = nowMs();
}

/// The answers into `addrs`: the family the stack can route first
/// (v6 when it has a v6 way out, else v4), then alternating.
fn lookupOrder(l: *Lookup) void {
    const v6_first = dhcp.route(addr.fromWords(0x2001_0db8_0000_0000, 1)) != null;
    const first: usize = if (v6_first) 0 else 1;
    var take: [2]usize = .{ 0, 0 };
    l.n = 0;
    var fam = first;
    while (l.n < shared.resolve_max) {
        const other = 1 - fam;
        if (take[fam] < l.n_by_family[fam]) {
            l.addrs[l.n] = l.by_family[fam][take[fam]];
            take[fam] += 1;
            l.n += 1;
        } else if (take[other] >= l.n_by_family[other]) break;
        fam = other;
    }
}

fn lookupFinish(l: *Lookup) void {
    lookupOrder(l);
    if (l.n == 0 and l.err == null) l.err = if (l.blocked) .blocked else if (l.nx) .nxdomain else if (l.declined) .refused else if (l.got[0] or l.got[1]) .nxdomain else .timeout;
    // One line per lookup: how long, from which resolver — a slow page
    // starts here more often than not.
    util.logf("netsvc: resolved {s}: {d} address(es){s}{s} in {d} ms from resolver {d}", .{ l.nameSlice(), l.n, if (l.err != null) " " else "", if (l.err) |e| @tagName(e) else "", nowMs() - l.started_ms, l.resolver });
    l.done = true;
    cachePut(l);
    lookupRing(l);
}

/// A reply on the resolver's port: match it to a lookup by id and
/// resolver, take its addresses, and finish the lookup when both
/// questions are answered.
pub fn dnsInput(src: addr.Addr, sport: u16, msg: []const u8) void {
    if (sport != 53) return;
    var scratch: [4 << 10]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fba.allocator();
    const r = dns.parse(a, msg) catch return;
    for (&lookups) |*l| {
        if (!l.used or l.done) continue;
        if (!addr.eq(src, resolvers[l.resolver])) continue;
        const k: usize = if (r.id == l.ids[0] and !l.got[0]) 0 else if (r.id == l.ids[1] and !l.got[1]) 1 else continue;
        if (!std.ascii.eqlIgnoreCase(r.qname, l.nameSlice())) return; // not our question
        // A filter's refusal, said in the answer: whatever the rcode,
        // the name is blocked, not missing (RFC 8914).
        if (dns.filteredBy(r)) l.blocked = true;
        switch (r.rcode) {
            .ok => {
                const found = dns.addressesFor(a, msg, r, l.nameSlice()) catch return;
                // A sinkhole's answer: 0.0.0.0 or ::, no address at all.
                if (dns.allUnspecified(found.words)) {
                    l.blocked = true;
                    l.got[k] = true;
                    if (l.got[0] and l.got[1]) lookupFinish(l);
                    return;
                }
                for (found.words) |w| {
                    if (l.n_by_family[k] == shared.resolve_max) break;
                    l.by_family[k][l.n_by_family[k]] = w;
                    l.n_by_family[k] += 1;
                    l.n += 1; // "something came" for the resolver walk
                }
                if (found.words.len > 0) l.ttl = @min(l.ttl, found.ttl);
            },
            .nxdomain => l.nx = true,
            else => {
                // Refused, or a server that cannot: this resolver is not
                // the one to ask — the next one, now.
                if (l.n == 0 and l.resolver + 1 < n_resolvers) {
                    l.resolver += 1;
                    l.tries = 0;
                    l.got = .{ false, false };
                    lookupSend(l);
                    return;
                }
                l.declined = true;
            },
        }
        l.got[k] = true;
        if (l.got[0] and l.got[1]) lookupFinish(l);
        return;
    }
}

/// How long a lookup waits for its resolver before the next try. A
/// resolver on this machine is a forwarder (dotd: every answer of its
/// costs a TLS handshake upstream, 500 ms and more on the board's
/// network), so its waits double: asked at 0, 250, 750 and 1750 ms and
/// given until 3750, where a name server on the wire has a second. At
/// a second, the forwarder under load lost its lookups to the next
/// resolver in the list, in the clear, or answered half of one (the dot
/// drill at eight drills at once, 2026-12-15: AAAA without A, then
/// NXDOMAIN from slirp's resolver).
fn lookupWait(l: *const Lookup) i64 {
    if (l.resolver < n_resolvers and isLoopback(resolvers[l.resolver])) return lookup_wait_ms << @intCast(@min(l.tries, 3));
    return lookup_wait_ms;
}

/// On the tick: resend what is overdue, move on to the next resolver,
/// give up.
pub fn lookupScan() void {
    const now = nowMs();
    for (&lookups) |*l| {
        if (!l.used or l.done) continue;
        if (now - l.sent_at < lookupWait(l)) continue;
        l.tries += 1;
        // Every resolver gets its tries, loopback too: the dot drill's
        // forwarder there answers over TLS in 330 ms, which one try of
        // 250 would have abandoned (2026-09-18).
        if (l.tries < lookup_tries) {
            lookupSend(l);
            continue;
        }
        // Silent through its tries: left alone for a while.
        if (!l.got[0] and !l.got[1] and l.resolver < n_resolvers) resolver_silent_until[l.resolver] = now + resolver_silence_ms;
        if (l.resolver + 1 < n_resolvers and l.n == 0) {
            l.resolver = liveResolver(l.resolver + 1);
            l.tries = 0;
            l.got = .{ false, false };
            lookupSend(l);
            continue;
        }
        lookupFinish(l); // with what came, or a timeout
    }
}

pub fn opResolve(v: *serve.NetView, badge: u64, len: u64) shared.NetResp {
    if (v.buf == 0 or len == 0 or len > dns.max_name) return serve.nerr(.bad);
    const name = @as([*]const u8, @ptrFromInt(v.buf))[0..len];
    var probe: [dns.max_name + 8]u8 = undefined;
    _ = dns.encodeName(&probe, 0, name) catch return serve.nerr(.bad);
    var slot: ?*Lookup = null;
    for (&lookups) |*l| if (!l.used) {
        slot = l;
        break;
    };
    const l = slot orelse return serve.nerr(.no_space);
    l.* = .{ .used = true, .badge = badge, .name_len = len, .started_ms = nowMs() };
    @memcpy(l.name[0..len], name);
    if (cacheFind(name)) |c| {
        l.addrs = c.addrs;
        l.n = c.n;
        l.err = c.err;
        l.done = true;
    } else if (n_resolvers == 0) {
        l.err = .no_resolver;
        l.done = true;
    } else {
        l.resolver = liveResolver(0);
        lookupSend(l);
    }
    return .{ .num = .{ .n = shared.lookup_base + (@intFromPtr(l) - @intFromPtr(&lookups[0])) / @sizeOf(Lookup) } };
}

pub fn opResolveCheck(v: *serve.NetView, badge: u64, idx: u64) shared.NetResp {
    const l = lookupOf(badge, idx) orelse return serve.nerr(.bad);
    if (!l.done) return serve.nerr(.would_block);
    defer {
        if (l.bell != 0) _ = usys.capDrop(l.bell);
        l.* = .{};
    }
    if (l.err) |e| return serve.nerr(e);
    if (v.buf == 0) return serve.nerr(.bad);
    const b = @as([*]u8, @ptrFromInt(v.buf));
    for (l.addrs[0..l.n], 0..) |w, i| {
        util.pbe32(b[i * 16 .. i * 16 + 4], @truncate(w[0] >> 32));
        util.pbe32(b[i * 16 + 4 .. i * 16 + 8], @truncate(w[0]));
        util.pbe32(b[i * 16 + 8 .. i * 16 + 12], @truncate(w[1] >> 32));
        util.pbe32(b[i * 16 + 12 .. i * 16 + 16], @truncate(w[1]));
    }
    util.pbe32(b[l.n * 16 .. l.n * 16 + 4], l.ttl);
    return .{ .num = .{ .n = l.n } };
}
