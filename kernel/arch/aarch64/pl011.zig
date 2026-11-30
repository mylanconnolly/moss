//! The console PL011: boot logging and panic output, polled. Which UART
//! (and the clock behind its baud rate) is the board's to say
//! (board.zig) — the kernel prints before it has read a devicetree.
//!
//! On first use: a UART firmware left enabled and transmitting is used
//! as it is — the Pi 5's bootloader logs on this one, and the clock it
//! divides is not the 9.216 MHz the devicetree's `clk_uart` claims
//! (setting 115200 from that figure turned the first boot's log into
//! noise). Only a UART found disabled is set to 115200 8N1 from the
//! board's clock; QEMU's model transmits whatever the divisors say.
//!
//! This lives in the kernel only for boot logging and panic output; real
//! serial ownership moves to a userspace driver in Phase 7.

const board = @import("board.zig");
const mem = @import("../../mem.zig");

const baud = 115200;

const dr = 0x00;
const fr = 0x18;
const ibrd = 0x24;
const fbrd = 0x28;
const lcrh = 0x2c;
const cr = 0x30;

const fr_busy: u32 = 1 << 3;
const fr_txff: u32 = 1 << 5;

// Accessed through the direct map: Zig code only ever runs with the MMU on.
fn reg(off: usize) *volatile u32 {
    return @ptrFromInt(mem.kvirt_offset + board.uartPhys() + off);
}

var ready = false;

fn setup() void {
    ready = true;
    const control = reg(cr).*;
    if (control & 0x101 == 0x101) return; // UARTEN | TXE: firmware's line settings stand
    // Let a character in flight finish (bounded: a UART that was never
    // enabled may report anything).
    var spins: u32 = 0;
    while (reg(fr).* & fr_busy != 0 and spins < 1_000_000) : (spins += 1) {}
    reg(cr).* = 0;
    // Divisor in 64ths: clock / (16 * baud), rounded.
    const div = (board.uartClock() * 8 / baud + 1) / 2;
    reg(ibrd).* = @intCast(div >> 6);
    reg(fbrd).* = @intCast(div & 0x3f);
    reg(lcrh).* = 0x70; // 8 bits, FIFOs on (written after the divisors: it latches them)
    // Interrupt masks stay as found: the userspace console driver owns them.
    reg(cr).* = control | 0x301; // UARTEN | TXE | RXE
}

/// The page of physical address space the console UART's registers
/// are in: the one device a driver may claim the console with.
pub fn page() u64 {
    return mem.alignDown(board.uartPhys(), mem.page_size);
}

/// The baud divisor as the UART holds it, in 64ths (for the boot log:
/// with the baud rate, it says what clock the UART really runs on).
pub fn divisor() u32 {
    return (reg(ibrd).* << 6) | (reg(fbrd).* & 0x3f);
}

pub fn putByte(byte: u8) void {
    if (!ready) setup();
    while (reg(fr).* & fr_txff != 0) {}
    reg(dr).* = byte;
}

pub fn write(bytes: []const u8) void {
    for (bytes) |byte| {
        if (byte == '\n') putByte('\r');
        putByte(byte);
    }
}
