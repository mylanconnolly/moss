//! The kernel's object tables, sized once at boot from the machine's
//! memory.
//!
//! Domains, threads, channels, notifications, shared-memory objects
//! and timers each live in a flat table that is never grown and never
//! moved: an object's address is its identity, and its slot is found
//! by a scan. The sizes used to be constants chosen for the drills.
//! The first real board (a Raspberry Pi 5 with thirty drivers and a
//! desktop on top, 2026-12-07) filled the domain table before anyone
//! had signed in.
//!
//! Each table keeps a static floor (what the constants were), which
//! is what a small machine uses and what stands before memory is
//! known. `scale` says how many times the floor a machine of a given
//! size gets, and `sized` hands back a zeroed table of that many
//! slots from the frame allocator, or the floor itself when the
//! machine is small or the frames are not to be had. It is called
//! once, before anything has taken a slot: the tables do not move
//! under a live object.

const std = @import("std");
const mem = @import("mem.zig");
const pmem = @import("pmem.zig");

/// One floor for every 2 GB, rounded to nearest, from 1 to 16.
pub fn scale(total_bytes: u64) usize {
    const mb = total_bytes >> 20;
    return @intCast(std.math.clamp((mb + 1024) / 2048, 1, 16));
}

/// A table of `want` slots of T, every slot `.{}`; `floor` when that
/// is as many, or when the memory is not there.
pub fn sized(comptime T: type, floor: []T, want: usize) []T {
    if (want <= floor.len) return floor;
    const pages = (want * @sizeOf(T) + mem.page_size - 1) / mem.page_size;
    const pa = pmem.allocContiguous(pages) orelse return floor;
    const table: [*]T = @ptrFromInt(mem.physToVirt(pa));
    for (table[0..want]) |*slot| slot.* = .{};
    return table[0..want];
}
