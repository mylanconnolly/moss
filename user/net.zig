//! Networking, by x2:
//!   1 "netsvc"  — a network card (`nic.zig`, one driver per kind of
//!                 card under `nic/`) and a deliberately tiny dual-stack
//!                 TCP/IP in one userspace process. The ABI is IPv6-native
//!                 (every address is 128 bits; IPv4 rides v4-mapped), and
//!                 the wire speaks both families: ARP for v4, NDP/ICMPv6
//!                 for v6. TCP has a bounded sliding send window, queued
//!                 output under NIC backpressure, bounded out-of-order
//!                 receive and MSS negotiation — enough for the fabric,
//!                 not an RFC museum. Network access is a badged view;
//!                 filtered views hold a one-destination outbound allowlist
//!                 and may not listen or derive. Local destinations (own
//!                 addresses, ::1, 127/8) short-circuit through the stack.
//!   2 "echosrv" — listens on :7777 (family-agnostic), serves two
//!                 connections, echoing until each close.
//!   3 "echocli" — loopback TCP over v4-mapped AND over IPv6, wire TCP to
//!                 the slirp guestfwd echo, and an ICMPv6 ping of the v6
//!                 gateway as the v6 wire proof.
//!   4 "boxed"   — filtered view allowing only the wire echo destination:
//!                 that works; v4 gateway, v6 gateway, loopback, listen,
//!                 and derive are all refused.
//!
//! This file is the entry point; the service is under `net/`:
//!   serve     network views and the loop that answers their requests
//!   conf      the settings files, and applying a configuration
//!   iface     the interfaces, their neighbour caches, frames to and
//!             from the card
//!   dhcp      the DHCP client
//!   arp, ndp  finding a neighbour's address (v4, v6) and ICMPv6
//!   ip        datagrams of both families, routing, loopback
//!   udp, tcp  sockets
//!   resolver  names to addresses
//!   addr      the 128-bit address form; util: byte order, checksums,
//!             the log line
//!   clients   the drill's other roles (2-4 above)

const usys = @import("usys.zig");
const boot = @import("boot.zig");
const clients = @import("net/clients.zig");
const conf = @import("net/conf.zig");
const iface = @import("net/iface.zig");
const serve = @import("net/serve.zig");
const util = @import("net/util.zig");

comptime {
    asm (usys.imageHeader("net"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// The device arrives over the boot channel (BootReq cap{device}).
export fn umain(log_h: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    // arg: low byte = role; byte 1 = cluster node id (0 = slirp mode).
    switch (arg & 0xff) {
        1 => {
            util.glog = log_h;
            // The control endpoint: a channel badged control_badge, handed
            // to the supervisor with `ready`; whoever holds it may
            // configure interfaces. Everyone else gets a network view.
            const control = usys.chanMint(chan_h, serve.control_badge);
            if (control.err != .ok) usys.exit(168);
            const setup = boot.takeExport(chan_h, control.data[1]);
            _ = usys.capDrop(control.data[1]);
            iface.takeDevices(&setup);
            // The boot archive, when this unit is granted it: where a
            // card's firmware is.
            if (blob_va != 0) iface.nic_aux.archive = @as([*]const u8, @ptrFromInt(blob_va))[0..blob_len];
            conf.readSettings(setup.data());
            conf.readPersisted(&setup);
            serve.hub_end.chan = setup.cap(.hubpost);
            serve.netsvc(log_h, chan_h, (arg >> 8) & 0xff);
        },
        2 => clients.echosrv(log_h, boot.take(chan_h).cap(.net)),
        3 => clients.echocli(log_h, boot.take(chan_h).cap(.net)),
        4 => clients.boxed(log_h, boot.take(chan_h).cap(.net)),
        else => usys.exit(250),
    }
}
