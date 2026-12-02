//! The Raspberry Pi 5 SoC's reset lines (`brcm,brcmstb-reset`): the one
//! owner of the block, handing out single lines.
//!
//! The block holds the reset of many parts of the SoC, among them all
//! three PCIe bridges. A driver that needs one of them is not given the
//! block: it is given a channel to this program that names its one
//! line, and can put that hardware in reset, let it out, or ask which,
//! and nothing else. The lines this program will hand out are a short
//! list (`lines`), not whatever number is asked for: holding RP1's
//! bridge in reset would take the board's Ethernet, pins and fan with
//! it, and nothing has a reason to.
//!
//!   - The supervisor (the unbadged channel) asks `derive { line }` and
//!     gets a channel badged for it, for the unit whose file asked
//!     (`{ tag: devreset, unit: soc-reset, reset: 43 }`).
//!   - A line has one holder at a time.
//!   - When the holder's last cap dies the line is left as it is. A
//!     bridge whose driver died stays as that driver left it; pulling
//!     it into reset under a device driver still talking to it would
//!     be the worse surprise.
//!
//! Register layout from the vendor kernel's drivers/reset/
//! reset-brcmstb.c: lines in banks of 32, each bank a set register, a
//! clear register and a status register (0x18 apart), written with the
//! line's bit.

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("brcmreset"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// Where the block starts in the page the device capability maps (the
/// devicetree's reset-controller@1504318).
const block_off = 0x318;
const sw_init_set = 0x00;
const sw_init_clear = 0x04;
const sw_init_status = 0x08;
const bank_size = 0x18;

/// The lines handed out: 43, the external PCIe link's bridge.
const lines = [_]u64{43};
var held: [lines.len]bool = @splat(false);

var base: u64 = 0;

fn reg(line: u64, which: u64) *volatile u32 {
    return @ptrFromInt(base + block_off + (line >> 5) * bank_size + which);
}

fn bit(line: u64) u32 {
    return @as(u32, 1) << @intCast(line & 0x1f);
}

fn indexOf(line: u64) ?usize {
    for (lines, 0..) |l, i| {
        if (l == line) return i;
    }
    return null;
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.soc_reset);
    if (dev_h == 0) usys.exit(169);
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    _ = usys.log(log_h, "brcmreset: the SoC's reset lines held; handing out the external PCIe bridge's (43) and no other");

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            if (r.badge != 0 and r.badge <= lines.len) held[r.badge - 1] = false;
            continue;
        }
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.ResetReq, r.data) orelse {
            reply(chan_h, .refused);
            continue;
        };
        if (r.badge == 0) {
            switch (req) {
                .derive => |q| {
                    const i = indexOf(q.line) orelse {
                        reply(chan_h, .refused);
                        continue;
                    };
                    if (held[i]) {
                        reply(chan_h, .refused);
                        continue;
                    }
                    const minted = usys.chanMint(chan_h, i + 1);
                    if (minted.err != .ok) {
                        reply(chan_h, .refused);
                        continue;
                    }
                    held[i] = true;
                    _ = usys.replyTyped(shared.ResetResp, chan_h, .ok, minted.data[1]);
                    _ = usys.capDrop(minted.data[1]);
                },
                else => reply(chan_h, .refused),
            }
            continue;
        }
        // A line's holder: the badge is the line, never a word in the
        // message.
        if (r.badge > lines.len or !held[r.badge - 1]) {
            reply(chan_h, .refused);
            continue;
        }
        const line = lines[r.badge - 1];
        switch (req) {
            .assert => {
                reg(line, sw_init_set).* = bit(line);
                reply(chan_h, .ok);
            },
            .deassert => {
                reg(line, sw_init_clear).* = bit(line);
                reply(chan_h, .ok);
            },
            .status => reply(chan_h, .{ .held = .{ .in_reset = @intFromBool(reg(line, sw_init_status).* & bit(line) != 0) } }),
            .derive => reply(chan_h, .refused),
        }
    }
}

fn reply(chan_h: u64, resp: shared.ResetResp) void {
    _ = usys.replyTyped(shared.ResetResp, chan_h, resp, 0);
}
