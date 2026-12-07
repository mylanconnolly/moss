//! USB as its devices describe themselves: the descriptors a device
//! answers with, the eight-byte request that asks for them, and the
//! names for what they say. No hardware here: a host controller's
//! driver (user/xhci.zig) moves the bytes and this reads them.
//!
//! From the Universal Serial Bus Specification 2.0, chapter 9: the
//! standard requests (9.4), and the device, configuration, interface
//! and endpoint descriptors (9.6).

const std = @import("std");

/// How fast a device talks, as the port it is on found it.
pub const Speed = enum(u8) {
    unknown = 0,
    /// 12 Mb/s.
    full = 1,
    /// 1.5 Mb/s: keyboards and mice, mostly.
    low = 2,
    /// 480 Mb/s.
    high = 3,
    /// 5 Gb/s.
    super = 4,
    /// 10 Gb/s.
    super_plus = 5,

    pub fn text(s: Speed) []const u8 {
        return switch (s) {
            .unknown => "an unknown speed",
            .full => "full speed (12 Mb/s)",
            .low => "low speed (1.5 Mb/s)",
            .high => "high speed (480 Mb/s)",
            .super => "SuperSpeed (5 Gb/s)",
            .super_plus => "SuperSpeed+ (10 Gb/s)",
        };
    }

    /// The largest packet of the control endpoint before the device
    /// has said its own. A full-speed device may have 8, 16, 32 or
    /// 64: 8 is asked for first, and its descriptor's eighth byte says.
    pub fn firstPacket(s: Speed) u16 {
        return switch (s) {
            .low, .full, .unknown => 8,
            .high => 64,
            .super, .super_plus => 512,
        };
    }
};

/// The request every control transfer opens with.
pub const Setup = extern struct {
    /// Bit 7: the data comes from the device. Bits 5-6: 0 a standard
    /// request, 1 a class's, 2 a vendor's. Bits 0-4: 0 to the device,
    /// 1 an interface, 2 an endpoint.
    request_type: u8,
    request: u8,
    value: u16 align(1),
    index: u16 align(1),
    length: u16 align(1),

    pub fn bytes(s: Setup) [8]u8 {
        var b: [8]u8 = undefined;
        b[0] = s.request_type;
        b[1] = s.request;
        std.mem.writeInt(u16, b[2..4], s.value, .little);
        std.mem.writeInt(u16, b[4..6], s.index, .little);
        std.mem.writeInt(u16, b[6..8], s.length, .little);
        return b;
    }

    pub fn in(s: Setup) bool {
        return s.request_type & 0x80 != 0;
    }
};

pub const req_get_descriptor = 6;
pub const req_set_configuration = 9;

pub const desc_device = 1;
pub const desc_configuration = 2;
pub const desc_string = 3;
pub const desc_interface = 4;
pub const desc_endpoint = 5;

/// Ask for a descriptor: `kind` and which one of that kind, `len`
/// bytes at most. `lang` only for a string (0x0409, US English, is
/// the one every device has).
pub fn getDescriptor(kind: u8, which: u8, lang: u16, len: u16) Setup {
    return .{ .request_type = 0x80, .request = req_get_descriptor, .value = @as(u16, kind) << 8 | which, .index = lang, .length = len };
}

/// Put the device in configuration `value` (its configuration
/// descriptor's own number for itself): its endpoints work from then.
pub fn setConfiguration(value: u8) Setup {
    return .{ .request_type = 0x00, .request = req_set_configuration, .value = value, .index = 0, .length = 0 };
}

/// What a device says of itself (18 bytes).
pub const Device = struct {
    /// The USB version it follows, binary-coded: 0x0200 is 2.00.
    usb: u16,
    /// 0 here means each interface says its own.
    class: u8,
    subclass: u8,
    protocol: u8,
    /// The control endpoint's largest packet. A SuperSpeed device
    /// gives the power of two (9: 512).
    max_packet0: u8,
    vendor: u16,
    product: u16,
    release: u16,
    /// Which strings name the maker, the product and its serial
    /// number; 0 for none.
    i_maker: u8,
    i_product: u8,
    i_serial: u8,
    configurations: u8,

    pub const size = 18;

    pub fn parse(b: []const u8) ?Device {
        if (b.len < size or b[0] < size or b[1] != desc_device) return null;
        return .{
            .usb = std.mem.readInt(u16, b[2..4], .little),
            .class = b[4],
            .subclass = b[5],
            .protocol = b[6],
            .max_packet0 = b[7],
            .vendor = std.mem.readInt(u16, b[8..10], .little),
            .product = std.mem.readInt(u16, b[10..12], .little),
            .release = std.mem.readInt(u16, b[12..14], .little),
            .i_maker = b[14],
            .i_product = b[15],
            .i_serial = b[16],
            .configurations = b[17],
        };
    }
};

/// The control endpoint's largest packet from the first eight bytes
/// of a device descriptor, which is all a full-speed device can be
/// asked for before it is known. Null when they are not the start of
/// one or the size is not one a device may have.
pub fn packet0(first8: []const u8, speed: Speed) ?u16 {
    if (first8.len < 8 or first8[1] != desc_device) return null;
    const m = first8[7];
    return switch (speed) {
        .super, .super_plus => if (m == 9) 512 else null,
        else => switch (m) {
            8, 16, 32, 64 => m,
            else => null,
        },
    };
}

pub const Interface = struct {
    number: u8,
    alternate: u8,
    endpoints: u8,
    class: u8,
    subclass: u8,
    protocol: u8,
};

pub const Transfer = enum(u2) { control = 0, isochronous = 1, bulk = 2, interrupt = 3 };

pub const Endpoint = struct {
    /// Bit 7: towards the host. Bits 0-3: its number.
    address: u8,
    transfer: Transfer,
    max_packet: u16,
    /// How often an interrupt endpoint is asked, in the unit its
    /// speed uses (9.6.6).
    interval: u8,

    pub fn in(e: Endpoint) bool {
        return e.address & 0x80 != 0;
    }
    pub fn number(e: Endpoint) u4 {
        return @truncate(e.address);
    }
};

/// One thing in a configuration descriptor's run of descriptors.
pub const Item = union(enum) {
    interface: Interface,
    endpoint: Endpoint,
    /// Anything else (a class's own: HID's, a hub's), whole.
    other: []const u8,
};

/// A configuration: its nine-byte header and the interface, endpoint
/// and class descriptors that follow it in one run.
pub const Configuration = struct {
    /// What `setConfiguration` is given to choose it.
    value: u8,
    interfaces: u8,
    /// Bit 6: it has its own power supply.
    attributes: u8,
    /// What it may draw from the bus, in 2 mA units.
    max_power: u8,
    /// The whole run, the header included; `total` says how long the
    /// device says it is, which is what to ask for when this is cut.
    total: u16,
    rest: []const u8,

    pub fn parse(b: []const u8) ?Configuration {
        if (b.len < 9 or b[0] < 9 or b[1] != desc_configuration) return null;
        const total = std.mem.readInt(u16, b[2..4], .little);
        if (total < 9) return null;
        return .{
            .total = total,
            .interfaces = b[4],
            .value = b[5],
            .attributes = b[7],
            .max_power = b[8],
            .rest = b[b[0]..@min(b.len, total)],
        };
    }

    pub fn items(c: Configuration) Items {
        return .{ .b = c.rest };
    }
};

/// Walks a run of descriptors. Stops at one that is cut or says a
/// length that cannot be: a device's word for how long its own data
/// is does not get to move this past the end.
pub const Items = struct {
    b: []const u8,
    at: usize = 0,

    pub fn next(it: *Items) ?Item {
        if (it.at + 2 > it.b.len) return null;
        const len: usize = it.b[it.at];
        if (len < 2 or it.at + len > it.b.len) return null;
        const d = it.b[it.at .. it.at + len];
        it.at += len;
        switch (d[1]) {
            desc_interface => if (len >= 9) return .{ .interface = .{
                .number = d[2],
                .alternate = d[3],
                .endpoints = d[4],
                .class = d[5],
                .subclass = d[6],
                .protocol = d[7],
            } },
            desc_endpoint => if (len >= 7) return .{ .endpoint = .{
                .address = d[2],
                .transfer = @enumFromInt(d[3] & 3),
                .max_packet = std.mem.readInt(u16, d[4..6], .little) & 0x7ff,
                .interval = d[6],
            } },
            else => {},
        }
        return .{ .other = d };
    }
};

/// A string descriptor (UTF-16, little-endian) as UTF-8 into `out`;
/// what does not fit is left off, and what is not a character is "?".
pub fn string(b: []const u8, out: []u8) []const u8 {
    if (b.len < 2 or b[1] != desc_string) return out[0..0];
    const end = @min(b.len, b[0]) & ~@as(usize, 1);
    var n: usize = 0;
    var i: usize = 2;
    while (i + 2 <= end) : (i += 2) {
        var cp: u21 = std.mem.readInt(u16, b[i..][0..2], .little);
        if (cp >= 0xd800 and cp < 0xdc00 and i + 4 <= end) {
            const lo = std.mem.readInt(u16, b[i + 2 ..][0..2], .little);
            if (lo >= 0xdc00 and lo < 0xe000) {
                cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                i += 2;
            }
        }
        if (cp >= 0xd800 and cp < 0xe000) cp = '?';
        const need = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
        if (n + need > out.len) break;
        _ = std.unicode.utf8Encode(cp, out[n..]) catch {
            out[n] = '?';
            n += 1;
            continue;
        };
        n += need;
    }
    return out[0..n];
}

/// What a class number means, for a line of a listing.
pub fn className(class: u8) []const u8 {
    return switch (class) {
        0x00 => "says per interface",
        0x01 => "audio",
        0x02 => "communications",
        0x03 => "keyboard, mouse or the like (HID)",
        0x06 => "still images",
        0x07 => "printer",
        0x08 => "storage",
        0x09 => "hub",
        0x0a => "communications data",
        0x0b => "smart card",
        0x0e => "video",
        0xe0 => "wireless",
        0xef => "several things in one",
        0xff => "its maker's own",
        else => "a class this system has no name for",
    };
}

const testing = std.testing;

// QEMU's USB keyboard, as it answers (hw/usb/dev-hid.c).
const kbd_device = [_]u8{ 18, 1, 0x00, 0x02, 0, 0, 0, 8, 0x27, 0x06, 0x01, 0x00, 0x00, 0x00, 1, 2, 3, 1 };
const kbd_config = [_]u8{
    9, 2,    34,   0,    1, 1, 7, 0xa0, 50,
    9, 4,    0,    0,    1, 3, 1, 1,    0,
    9, 0x21, 0x11, 0x01, 0, 1, 0x22, 0x3f, 0,
    7, 5,    0x81, 3,    8, 0, 10,
};

test "a device says what it is" {
    const d = Device.parse(&kbd_device).?;
    try testing.expectEqual(@as(u16, 0x0200), d.usb);
    try testing.expectEqual(@as(u16, 0x0627), d.vendor);
    try testing.expectEqual(@as(u16, 0x0001), d.product);
    try testing.expectEqual(@as(u8, 8), d.max_packet0);
    try testing.expectEqual(@as(u8, 1), d.configurations);
    try testing.expect(Device.parse(kbd_device[0..17]) == null);
    try testing.expect(Device.parse(&kbd_config) == null);

    try testing.expectEqual(@as(?u16, 8), packet0(kbd_device[0..8], .low));
    try testing.expectEqual(@as(?u16, null), packet0(kbd_device[0..8], .super));
    var odd = kbd_device;
    odd[7] = 13;
    try testing.expectEqual(@as(?u16, null), packet0(odd[0..8], .full));
}

test "a configuration: its interface, its class's own descriptor, its endpoint" {
    const c = Configuration.parse(&kbd_config).?;
    try testing.expectEqual(@as(u16, 34), c.total);
    try testing.expectEqual(@as(u8, 1), c.value);
    var it = c.items();
    const i = it.next().?.interface;
    try testing.expectEqual(@as(u8, 3), i.class);
    try testing.expectEqual(@as(u8, 1), i.subclass);
    try testing.expectEqual(@as(u8, 1), i.protocol);
    try testing.expectEqual(@as(u8, 0x21), it.next().?.other[1]);
    const e = it.next().?.endpoint;
    try testing.expect(e.in());
    try testing.expectEqual(@as(u4, 1), e.number());
    try testing.expectEqual(Transfer.interrupt, e.transfer);
    try testing.expectEqual(@as(u16, 8), e.max_packet);
    try testing.expect(it.next() == null);

    // Only the header was read: the total says how much to ask for.
    const head = Configuration.parse(kbd_config[0..9]).?;
    try testing.expectEqual(@as(u16, 34), head.total);
    var none = head.items();
    try testing.expect(none.next() == null);
}

test "a run of descriptors that lies about its lengths is walked no further" {
    var bad = kbd_config;
    bad[9] = 0; // an interface descriptor of no length: would never advance
    var it = Configuration.parse(&bad).?.items();
    try testing.expect(it.next() == null);
    bad = kbd_config;
    bad[27] = 200; // the endpoint says it runs past the end
    it = Configuration.parse(&bad).?.items();
    _ = it.next();
    _ = it.next();
    try testing.expect(it.next() == null);
}

test "the request for a descriptor, and a string read" {
    const s = getDescriptor(desc_string, 2, 0x0409, 255).bytes();
    try testing.expectEqualSlices(u8, &.{ 0x80, 6, 2, 3, 0x09, 0x04, 255, 0 }, &s);
    try testing.expect(getDescriptor(desc_device, 0, 0, 18).in());
    try testing.expect(!setConfiguration(1).in());

    const name = [_]u8{ 12, 3, 'm', 0, 'o', 0, 's', 0, 's', 0, 0xe9, 0 };
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("mossé", string(&name, &out));
    var small: [3]u8 = undefined;
    try testing.expectEqualStrings("mos", string(&name, &small));
    // A lone half of a pair is not a character.
    const lone = [_]u8{ 4, 3, 0x00, 0xd8 };
    try testing.expectEqualStrings("?", string(&lone, &out));
}
