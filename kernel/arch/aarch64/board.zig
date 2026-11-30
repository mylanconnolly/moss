//! What a board fixes at build time, and nothing more: the linker script
//! (build.zig writes the BOARD_* symbols for `-Dboard=`) places the image
//! at the board's RAM base and leaves three words here — which board,
//! and the console the kernel prints on before it has read a devicetree
//! (its address and the clock its baud rate divides). The boot assembly
//! takes the same symbols for its first page table. The interrupt
//! controller, memory, cores and devices are discovered, not listed.

extern const __board_info: [3]u64;

pub const Id = enum(u64) {
    /// QEMU `virt`: RAM at 0x40000000, devices below 1 GB.
    virt = 0,
    /// Raspberry Pi 5 (BCM2712): RAM at 0, devices above 64 GB, the
    /// debug UART (the 3-pin connector) at 0x10_7d00_1000.
    rpi5 = 1,
    _,
};

pub fn id() Id {
    return @enumFromInt(__board_info[0]);
}

pub fn name() []const u8 {
    return switch (id()) {
        .virt => "qemu-virt",
        .rpi5 => "raspberry-pi-5",
        _ => "unknown board",
    };
}

/// The console PL011's physical address.
pub fn uartPhys() u64 {
    return __board_info[1];
}

/// The clock that PL011's baud divisors divide, in Hz.
pub fn uartClock() u64 {
    return __board_info[2];
}
