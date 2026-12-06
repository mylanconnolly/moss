//! The network card, as the network stack sees it: something with a MAC
//! address that sends an Ethernet frame, hands back the frames that
//! arrived, and raises an interrupt. Everything else in `net.zig` — ARP,
//! IP, TCP, DHCP, the views — is the stack and names no device.
//!
//! One arm per kind of card, each in a file of its own under `nic/`. The card's driver runs inside the network
//! service's domain: that domain holds the device capability, so the card
//! has one owner, and a frame crosses no channel on its way to the stack.
//! (A driver in a domain of its own, behind a frame ring, is the other
//! shape; this interface is where it would attach.)
//!
//! What an arm provides:
//!   open(dev_h, notif, aux)  bring the card up, bind its interrupt to
//!                       the notification (a card with none says so,
//!                       `polled`, and the stack's clock runs at the
//!                       kernel's tick for it); exits the service when
//!                       it cannot
//!   mac                 the card's address
//!   send(frame)         queue one frame; false when the card has no room
//!                       (the stack keeps the data and tries again)
//!   poll(ctx, onFrame)  hand over every frame that has arrived, give
//!                       their buffers back, reclaim finished sends
//!   ack()               acknowledge the interrupt
//!
//! `frame` is always a whole Ethernet frame, destination address first,
//! no checksum trailer; anything a card wants around it (virtio-net's
//! header) stays in its arm.

const shared = @import("shared");
const usys = @import("usys.zig");
pub const VirtioNet = @import("nic/virtio.zig").VirtioNet;
pub const Gem = @import("nic/gem.zig").Gem;
pub const Wifi = @import("nic/bcmwifi.zig").Wifi;
pub const wifi = @import("nic/bcmwifi.zig");

pub const Counters = struct {
    rx_frames: u64 = 0,
    tx_frames: u64 = 0,
    /// Polls that found the receive ring entirely used: the card had
    /// nowhere to put the next frame until this poll (a dropped frame
    /// shows as a retransmission, not here).
    rx_ring_full: u64 = 0,
    /// Polls that found the card saying it had a frame and no buffer
    /// to put it in: frames were lost. (Only a card that says so.)
    rx_no_buffer: u64 = 0,
    /// Descriptors the driver passed over: not one whole frame, or a
    /// length that cannot be.
    rx_skipped: u64 = 0,
    /// The card's own tally, for one that keeps it: frames it received
    /// whole, frames that arrived damaged (check sequence, symbol,
    /// alignment, length), and frames it took off the wire and had
    /// nowhere to put. `rx_frames` short of `mac_good` with the other
    /// two at zero is a loss between the card and the driver; all
    /// three agreeing while a connection saw holes puts the loss
    /// before the card.
    mac_good: u64 = 0,
    mac_damaged: u64 = 0,
    mac_no_room: u64 = 0,
};

/// What a card on a board needs besides its own device, each a
/// capability the service was given or 0.
pub const Aux = struct {
    log: u64 = 0,
    /// The driver of the bus the card sits behind (`BusReq`).
    bus: u64 = 0,
    /// The PHY's reset pin (`PinReq`).
    pin: u64 = 0,
    /// A Wi-Fi card's pins (`PinReq`): its power, then the clock,
    /// command and four data lines to its controller.
    wifi_pins: [7]u64 = @splat(0),
    /// The boot archive, where a card's firmware is.
    archive: []const u8 = &.{},
};

pub const Nic = union(enum) {
    virtio: VirtioNet,
    gem: Gem,
    wifi: Wifi,

    /// Bring up the card behind `dev_h`, a device capability of `kind`.
    pub fn open(kind: shared.DeviceKind, dev_h: u64, notif: u64, aux: Aux) Nic {
        return switch (kind) {
            .net => .{ .virtio = VirtioNet.open(dev_h, notif) },
            .gem => .{ .gem = Gem.open(dev_h, notif, aux) },
            .sdio => .{ .wifi = Wifi.open(dev_h, notif, aux) },
            else => usys.exit(171),
        };
    }

    pub fn mac(n: *const Nic) [6]u8 {
        return switch (n.*) {
            inline else => |*c| c.mac,
        };
    }

    /// Use `mac` on the wire from now on; false when this kind of card
    /// keeps the one it has.
    pub fn setMac(n: *Nic, to: [6]u8) bool {
        return switch (n.*) {
            inline else => |*c| c.setMac(to),
        };
    }

    /// Whether the card has a link; a card with no such notion says yes.
    pub fn link(n: *const Nic) bool {
        return switch (n.*) {
            .gem => |*c| c.link_up,
            .wifi => |*c| c.link(),
            else => true,
        };
    }

    /// How much the card is expected to move, in megabits a second:
    /// what the stack ranks interfaces by when more than one reaches a
    /// destination. A cable's is what its link negotiated. The
    /// wireless card's is what it moves as it is driven today (polled,
    /// a word at a time), not what its radio could do. A virtual card
    /// has no speed of its own and stands as a fast cable.
    pub fn mbps(n: *const Nic) u32 {
        return switch (n.*) {
            .gem => |*c| c.speed_mbps,
            .wifi => 20,
            .virtio => 10_000,
        };
    }

    /// Whether nothing wakes the stack when a frame arrives: the card
    /// raises no interrupt here (the Pi's, when its bus cannot arm
    /// one), and receives when `poll` is called.
    /// The stack then calls it as often as its clock allows.
    pub fn polled(n: *const Nic) bool {
        return switch (n.*) {
            .gem => |*c| !c.irq,
            // With its interrupt too: the clock is what finds a frame
            // the interrupt did not say, until that is known not to
            // happen (the card's tally counts it).
            .wifi => |*c| c.up,
            else => false,
        };
    }

    /// Bring the card's own tally up to date (it is read and cleared).
    pub fn tally(n: *Nic) void {
        switch (n.*) {
            .gem => |*c| c.tally(),
            else => {},
        }
    }

    pub fn counters(n: *const Nic) Counters {
        return switch (n.*) {
            inline else => |*c| c.counters,
        };
    }

    pub fn send(n: *Nic, frame: []const u8) bool {
        return switch (n.*) {
            inline else => |*c| c.send(frame),
        };
    }

    pub fn poll(n: *Nic, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
        switch (n.*) {
            inline else => |*c| c.poll(ctx, onFrame),
        }
    }

    pub fn ack(n: *Nic) void {
        switch (n.*) {
            inline else => |*c| c.ack(),
        }
    }

    /// After `ack`, for a card whose next interrupt waits for `rearm`:
    /// see nic/gem.zig.
    pub fn quietAgain(n: *Nic) void {
        switch (n.*) {
            inline else => |*c| c.quietAgain(),
        }
    }

    /// Whether this card's next interrupt waits for `rearm`.
    pub fn rearms(n: *const Nic) bool {
        return switch (n.*) {
            .gem => |*c| c.irq,
            .wifi => |*c| c.irq,
            else => false,
        };
    }

    pub fn waiting(n: *Nic) bool {
        switch (n.*) {
            inline else => |*c| return c.waiting(),
        }
    }

    pub fn rearm(n: *Nic) void {
        switch (n.*) {
            inline else => |*c| c.rearm(),
        }
    }
};

/// An address from the kernel's generator, marked locally administered
/// and not a group address — the form a made-up address must take.
pub fn randomMac() [6]u8 {
    var mac: [6]u8 = undefined;
    if (usys.getrandom(&mac) != .ok) {
        const r = usys.cycles() *% 0x9e37_79b9_7f4a_7c15;
        mac = .{ @truncate(r), @truncate(r >> 8), @truncate(r >> 16), @truncate(r >> 24), @truncate(r >> 32), @truncate(r >> 40) };
    }
    mac[0] = (mac[0] & 0xfc) | 0x02;
    return mac;
}
