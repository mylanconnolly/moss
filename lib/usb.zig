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

test "the HID usages through LANG2 have their Linux codes" {
    try testing.expectEqual(@as(u16, 30), hid.keyCode(0x04)); // a
    try testing.expectEqual(@as(u16, 86), hid.keyCode(0x64)); // the ISO key
    try testing.expectEqual(@as(u16, 127), hid.keyCode(0x65)); // Menu
    try testing.expectEqual(@as(u16, 183), hid.keyCode(0x68)); // F13
    try testing.expectEqual(@as(u16, 89), hid.keyCode(0x87)); // Ro
    try testing.expectEqual(@as(u16, 124), hid.keyCode(0x89)); // Yen
    try testing.expectEqual(@as(u16, 92), hid.keyCode(0x8a)); // Henkan
    try testing.expectEqual(@as(u16, 94), hid.keyCode(0x8b)); // Muhenkan
    try testing.expectEqual(@as(u16, 122), hid.keyCode(0x90)); // Hangul (LANG1)
    try testing.expectEqual(@as(u16, 123), hid.keyCode(0x91)); // Hanja (LANG2)
    try testing.expectEqual(@as(u16, 0), hid.keyCode(0x92));
}

// QEMU's USB keyboard, as it answers (hw/usb/dev-hid.c).
const kbd_device = [_]u8{ 18, 1, 0x00, 0x02, 0, 0, 0, 8, 0x27, 0x06, 0x01, 0x00, 0x00, 0x00, 1, 2, 3, 1 };
const kbd_config = [_]u8{
    9, 2,    34,   0,    1, 1, 7, 0xa0, 50,
    9, 4,    0,    0,    1, 3, 1, 1,    0,
    9, 0x21, 0x11, 0x01, 0, 1, 0x22, 0x3f, 0,
    7, 5,    0x81, 3,    8, 0, 10,
};

/// The human-interface class (keyboards and mice): its "boot"
/// protocol, the fixed reports every such device can be asked to give
/// so a program need not read the device's own description of its
/// reports (HID 1.11, appendix B).
pub const hid = struct {
    pub const class = 3;
    /// An interface that can speak the boot protocol; its protocol
    /// then says which kind it is.
    pub const subclass_boot = 1;
    pub const protocol_keyboard = 1;
    pub const protocol_mouse = 2;

    /// Class requests, to the interface. `setProtocol(.., 0)` chooses
    /// the boot protocol; `setIdle(.., 0)` asks for a report only
    /// when something changed.
    pub fn setProtocol(interface: u8, protocol: u8) Setup {
        return .{ .request_type = 0x21, .request = 0x0b, .value = protocol, .index = interface, .length = 0 };
    }
    pub fn setIdle(interface: u8, rate: u8) Setup {
        return .{ .request_type = 0x21, .request = 0x0a, .value = @as(u16, rate) << 8, .index = interface, .length = 0 };
    }

    /// The key codes (Linux's, which the rest of the system uses) of
    /// the eight modifier bits of a keyboard report's first byte:
    /// left control, shift, alt, meta, then the right four.
    pub const modifiers = [8]u16{ 29, 42, 56, 125, 97, 54, 100, 126 };

    const keys = [_]u8{
        30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44, // a-z
        2,  3,  4,  5,  6,  7,  8,  9,  10, 11, // 1-9, 0
        28, 1,   14,  15,  57,  12,  13,  26,  27,  43,  43,  39,  40,  41,  51, 52, 53, 58, // enter .. caps lock
        59, 60,  61,  62,  63,  64,  65,  66,  67,  68,  87,  88, // F1-F12
        99, 70,  119, 110, 102, 104, 111, 107, 109, 106, 105, 108, 103, // print screen .. up
        69, 98,  55,  74,  78,  96,  79,  80,  81,  75,  76,  77,  71,  72,  73, 82, 83, // the number pad
        86, 127, // the ISO key beside left Shift, Menu
        116, 117, // power, keypad =
        183, 184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194, // F13-F24
        134, 138, 130, 132, 128, 129, 131, 137, 133, 135, 136, // open .. find
        113, 115, 114, 0, 0, 0, 121, 0, // mute, volume, keypad comma
        // The international and language keys (0x87..0x91), as Linux
        // names them: Ro, Katakana/Hiragana, Yen, Henkan, Muhenkan,
        // keypad Japanese comma; Hangul and Hanja (LANG1, LANG2).
        89, 93, 124, 92, 94, 95, 0, 0, 0, 122, 123,
    };

    /// The key code of a keyboard report's key (a usage of the
    /// keyboard page, through LANG2, 0x91); 0 for none this knows, and
    /// for the "too many keys" markers (1 to 3).
    pub fn keyCode(usage: u8) u16 {
        if (usage < 4 or usage - 4 >= keys.len) return 0;
        return keys[usage - 4];
    }

    /// A boot keyboard's report: the modifier bits, a byte unused,
    /// and up to six keys held. `Keyboard` remembers the last and
    /// says what changed.
    pub const Keyboard = struct {
        last: [8]u8 = @splat(0),

        pub const Change = struct { code: u16, down: bool };

        /// What changed between the last report and this one, into
        /// `out` (at most 20: eight modifiers, six keys let go, six
        /// pressed). A report that says too many keys are held
        /// changes nothing.
        pub fn feed(k: *Keyboard, report: []const u8, out: *[20]Change) []Change {
            if (report.len < 8) return out[0..0];
            for (report[2..8]) |u| if (u >= 1 and u <= 3) return out[0..0];
            var n: usize = 0;
            for (modifiers, 0..) |code, bit| {
                const was = k.last[0] >> @intCast(bit) & 1;
                const is = report[0] >> @intCast(bit) & 1;
                if (was != is) {
                    out[n] = .{ .code = code, .down = is != 0 };
                    n += 1;
                }
            }
            for (k.last[2..8]) |u| {
                if (u == 0 or std.mem.indexOfScalar(u8, report[2..8], u) != null) continue;
                const code = keyCode(u);
                if (code == 0) continue;
                out[n] = .{ .code = code, .down = false };
                n += 1;
            }
            for (report[2..8]) |u| {
                if (u == 0 or std.mem.indexOfScalar(u8, k.last[2..8], u) != null) continue;
                const code = keyCode(u);
                if (code == 0) continue;
                out[n] = .{ .code = code, .down = true };
                n += 1;
            }
            @memcpy(&k.last, report[0..8]);
            return out[0..n];
        }
    };

    /// A boot mouse's report: buttons (bit 0 left, 1 right, 2
    /// middle), how far it moved each way since the last, and for
    /// most a fourth byte, the wheel.
    pub const Mouse = struct {
        buttons: u8,
        dx: i8,
        dy: i8,
        wheel: i8,

        pub fn parse(report: []const u8) ?Mouse {
            if (report.len < 3) return null;
            return .{
                .buttons = report[0] & 7,
                .dx = @bitCast(report[1]),
                .dy = @bitCast(report[2]),
                .wheel = if (report.len >= 4) @bitCast(report[3]) else 0,
            };
        }
    };
};

/// How a host controller (xHCI) driver lays out the memory the
/// controller reads and writes, and the sizes the specification gives
/// each structure (xHCI 1.2: 6.1 the table of device contexts, 6.2 the
/// contexts, 6.4 the rings, 6.5 the event ring's table, 4.20 the
/// scratch pages), so that a check can say every structure the
/// controller may read lies inside what was granted for it. Contexts
/// are 32 bytes, or 64 where the controller's HCCPARAMS1 says (CSZ).
pub const xhci = struct {
    pub const page = 4096;
    pub const trb = 16;
    /// A ring is one page of entries, the last a link back to the first.
    pub const ring_entries = page / trb;

    /// A device context: the slot's and 31 endpoints'.
    pub fn deviceContextBytes(ctx_size: u64) u64 {
        return 32 * ctx_size;
    }
    /// An input context: the input control context, then a device
    /// context's 32.
    pub fn inputContextBytes(ctx_size: u64) u64 {
        return 33 * ctx_size;
    }
    /// The table of device contexts: entry 0 (the scratch list) and
    /// one per slot enabled (CONFIG.MaxSlotsEn).
    pub fn dcbaaBytes(slots_enabled: u64) u64 {
        return (slots_enabled + 1) * 8;
    }
    /// The event ring's table: 16 bytes a segment.
    pub fn erstBytes(segments: u64) u64 {
        return segments * 16;
    }
    /// The list of scratch pages: 8 bytes each.
    pub fn scratchListBytes(pages: u64) u64 {
        return pages * 8;
    }
    /// Where in its page the driver puts the scratch list (after the
    /// event ring's table, 64-byte aligned as the spec asks).
    pub const scratch_list_at = 256 * 8;
    /// Where the context the controller is told of a device with (an
    /// input context) is read for endpoint context `dci` (1..31): one
    /// past it, after the input control context.
    pub fn inputEndpointAt(ctx_size: u64, dci: u64) u64 {
        return (dci + 1) * ctx_size;
    }

    /// The driver's own layout fits: true when, with contexts of
    /// `ctx_size` bytes, `slots_enabled` slots and `scratch` pages,
    /// every structure is inside its page.
    pub fn layoutFits(ctx_size: u64, slots_enabled: u64, scratch: u64) bool {
        if (ctx_size != 32 and ctx_size != 64) return false;
        return dcbaaBytes(slots_enabled) <= page and
            erstBytes(1) <= scratch_list_at and
            scratch_list_at + scratchListBytes(scratch) <= page and
            inputContextBytes(ctx_size) <= page and
            deviceContextBytes(ctx_size) <= page and
            ring_entries * trb == page;
    }
};

test "an xHCI's structures, with 32- and 64-byte contexts" {
    // 32-byte contexts.
    try std.testing.expectEqual(@as(u64, 1024), xhci.deviceContextBytes(32));
    try std.testing.expectEqual(@as(u64, 1056), xhci.inputContextBytes(32));
    // 64-byte (the Pi 5's RP1 says so): 2048 and 2112, each inside a page.
    try std.testing.expectEqual(@as(u64, 2048), xhci.deviceContextBytes(64));
    try std.testing.expectEqual(@as(u64, 2112), xhci.inputContextBytes(64));
    // The last endpoint context of an input context ends at its end.
    try std.testing.expectEqual(xhci.inputContextBytes(64), xhci.inputEndpointAt(64, 31) + 64);
    try std.testing.expectEqual(xhci.inputContextBytes(32), xhci.inputEndpointAt(32, 31) + 32);
    // The table for 16 slots: 17 entries.
    try std.testing.expectEqual(@as(u64, 136), xhci.dcbaaBytes(16));
    try std.testing.expectEqual(@as(u64, 16), xhci.erstBytes(1));
    try std.testing.expectEqual(@as(u64, 256), xhci.ring_entries);
    // The Pi's: 16 slots, 2 scratch pages; QEMU's: up to 64, none.
    try std.testing.expect(xhci.layoutFits(64, 16, 2));
    try std.testing.expect(xhci.layoutFits(32, 16, 0));
    // The most scratch pages the driver takes, and one too many for the
    // list's half page.
    try std.testing.expect(xhci.layoutFits(64, 16, 256));
    try std.testing.expect(!xhci.layoutFits(64, 16, 257));
    // 512 slots would not fit the table's page; 255 does.
    try std.testing.expect(xhci.layoutFits(64, 255, 2));
    try std.testing.expect(!xhci.layoutFits(64, 512, 2));
    try std.testing.expect(!xhci.layoutFits(48, 16, 2));
}

test "a boot keyboard's reports say which keys went down and came up" {
    var k: hid.Keyboard = .{};
    var out: [20]hid.Keyboard.Change = undefined;
    // Left shift and 'a' pressed.
    var c = k.feed(&.{ 0x02, 0, 0x04, 0, 0, 0, 0, 0 }, &out);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    try std.testing.expectEqual(hid.Keyboard.Change{ .code = 42, .down = true }, c[0]);
    try std.testing.expectEqual(hid.Keyboard.Change{ .code = 30, .down = true }, c[1]);
    // 'a' held, 'b' joins it: only 'b' is new.
    c = k.feed(&.{ 0x02, 0, 0x04, 0x05, 0, 0, 0, 0 }, &out);
    try std.testing.expectEqual(@as(usize, 1), c.len);
    try std.testing.expectEqual(hid.Keyboard.Change{ .code = 48, .down = true }, c[0]);
    // Too many keys: nothing changes, and nothing is forgotten.
    c = k.feed(&.{ 0x02, 0, 1, 1, 1, 1, 1, 1 }, &out);
    try std.testing.expectEqual(@as(usize, 0), c.len);
    // Everything let go.
    c = k.feed(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, &out);
    try std.testing.expectEqual(@as(usize, 3), c.len);
    try std.testing.expect(!c[0].down and c[0].code == 42);
    // A short report is not one.
    try std.testing.expectEqual(@as(usize, 0), k.feed(&.{ 0, 0, 4 }, &out).len);
    try std.testing.expectEqual(@as(u16, 28), hid.keyCode(0x28));
    try std.testing.expectEqual(@as(u16, 103), hid.keyCode(0x52));
    try std.testing.expectEqual(@as(u16, 0), hid.keyCode(0xff));
}

test "a boot mouse's report" {
    const m = hid.Mouse.parse(&.{ 0x05, 0xff, 0x02, 0x01 }).?;
    try std.testing.expectEqual(@as(u8, 5), m.buttons);
    try std.testing.expectEqual(@as(i8, -1), m.dx);
    try std.testing.expectEqual(@as(i8, 2), m.dy);
    try std.testing.expectEqual(@as(i8, 1), m.wheel);
    try std.testing.expectEqual(@as(i8, 0), hid.Mouse.parse(&.{ 0, 1, 1 }).?.wheel);
    try std.testing.expect(hid.Mouse.parse(&.{ 0, 1 }) == null);
}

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
