//! Minimal flattened devicetree (FDT) parsing. Pure code over a byte
//! buffer — no MMIO, no allocation — shared by its two readers and run
//! in host-side unit tests: the kernel (RAM, cores, the interrupt
//! controller, the PCIe host bridge, the SMMU: what it needs to run at
//! all) and dtsvc, the userspace enumerator (the devices: a node by its
//! compatible or its path, with its registers and interrupt).

const std = @import("std");

pub const MemRegion = struct {
    base: u64,
    size: u64,
};

/// The PCIe host bridge: the kernel enumerates its bus 0 at boot and
/// mints one device capability per endpoint (see pci.zig).
pub const Reg = struct { base: u64, size: u64 };

pub const PcieHost = struct {
    ecam_base: u64,
    ecam_size: u64,
    mmio_base: u64,
    mmio_size: u64,
    /// SPI number (not intid) of INTA for slot 0.
    intx_base: u32,
};

/// The interrupt controller's two windows: the distributor, and the
/// redistributors (v3) or the CPU interface (v2).
pub const Gic = struct {
    version: enum { v2, v3 },
    dist: Reg,
    cpu: Reg,
};

pub const Smmu = struct {
    base: u64,
    size: u64,
    irqs: [4]u32,
};

pub const Error = error{
    BadMagic,
    Truncated,
    Malformed,
    TooManyRegions,
};

const magic: u32 = 0xd00dfeed;

const tok_begin_node: u32 = 1;
const tok_end_node: u32 = 2;
const tok_prop: u32 = 3;
const tok_nop: u32 = 4;
const tok_end: u32 = 9;

pub const Fdt = struct {
    blob: []const u8,
    struct_off: u32,
    strings_off: u32,

    pub fn parse(blob_ptr: [*]const u8) Error!Fdt {
        const header = blob_ptr[0..40];
        if (be32(header[0..4]) != magic) return Error.BadMagic;
        const total_size = be32(header[4..8]);
        if (total_size < 40) return Error.Truncated;
        return .{
            .blob = blob_ptr[0..total_size],
            .struct_off = be32(header[8..12]),
            .strings_off = be32(header[12..16]),
        };
    }

    pub fn totalSize(self: Fdt) usize {
        return self.blob.len;
    }

    /// Collect the "reg" entries of every top-level node named "memory" or
    /// "memory@...", under the root's own #address-cells / #size-cells
    /// (2 and 2 on QEMU virt; a Raspberry Pi 5 tree may say 2 and 1).
    pub fn memoryRegions(self: Fdt, out: []MemRegion) Error![]MemRegion {
        var count: usize = 0;
        var depth: i32 = 0;
        var in_memory_node = false;
        var ac: u32 = 2;
        var sc: u32 = 1;
        var pos: usize = self.struct_off;

        while (true) {
            const tok = try self.word(&pos);
            switch (tok) {
                tok_begin_node => {
                    const name = try self.nodeName(&pos);
                    depth += 1;
                    if (depth == 2) {
                        in_memory_node = std.mem.eql(u8, name, "memory") or
                            std.mem.startsWith(u8, name, "memory@");
                    }
                },
                tok_end_node => {
                    if (depth == 2) in_memory_node = false;
                    depth -= 1;
                    if (depth < 0) return Error.Malformed;
                    if (depth == 0) return out[0..count];
                },
                tok_prop => {
                    const len = try self.word(&pos);
                    const name_off = try self.word(&pos);
                    const data = try self.bytes(&pos, len);
                    const name = try self.string(name_off);
                    if (depth == 1 and data.len == 4) {
                        const v = be32(data[0..4]);
                        if (std.mem.eql(u8, name, "#address-cells")) {
                            if (v == 0 or v > 2) return Error.Malformed;
                            ac = v;
                        } else if (std.mem.eql(u8, name, "#size-cells")) {
                            if (v == 0 or v > 2) return Error.Malformed;
                            sc = v;
                        }
                    }
                    if (in_memory_node and depth == 2 and std.mem.eql(u8, name, "reg")) {
                        const stride = (ac + sc) * 4;
                        var off: usize = 0;
                        while (off + stride <= data.len) : (off += stride) {
                            const size = cells(data[off + ac * 4 ..], sc);
                            if (size == 0) continue; // a placeholder firmware did not fill
                            if (count == out.len) return Error.TooManyRegions;
                            out[count] = .{ .base = cells(data[off..], ac), .size = size };
                            count += 1;
                        }
                    }
                },
                tok_nop => {},
                tok_end => return out[0..count],
                else => return Error.Malformed,
            }
        }
    }

    /// Memory firmware keeps for itself: the header's memory reservation
    /// block, and every child of /reserved-memory with a fixed `reg`
    /// (one sized but not placed is the OS's to allocate, and moss does
    /// not). As many as fit in `out`.
    pub fn reservedRegions(self: Fdt, out: []Reg) []Reg {
        var count: usize = 0;
        // The reservation block: (address, size) pairs of 64 bits, ended
        // by a pair of zeroes.
        var rpos: usize = be32(self.blob[16..20]);
        if (rpos < 40) rpos = self.blob.len; // no block
        while (rpos + 16 <= self.blob.len and count < out.len) : (rpos += 16) {
            const base = be64(self.blob[rpos..][0..8]);
            const size = be64(self.blob[rpos + 8 ..][0..8]);
            if (base == 0 and size == 0) break;
            if (size == 0) continue;
            out[count] = .{ .base = base, .size = size };
            count += 1;
        }
        var depth: i32 = 0;
        var in_reserved = false;
        var ac: u32 = 2;
        var sc: u32 = 1;
        var pos: usize = self.struct_off;
        while (count < out.len) {
            const tok = self.word(&pos) catch break;
            switch (tok) {
                tok_begin_node => {
                    const name = self.nodeName(&pos) catch break;
                    depth += 1;
                    if (depth == 2) in_reserved = std.mem.eql(u8, name, "reserved-memory");
                },
                tok_end_node => {
                    if (depth == 2) in_reserved = false;
                    depth -= 1;
                    if (depth <= 0) break;
                },
                tok_prop => {
                    const len = self.word(&pos) catch break;
                    const name_off = self.word(&pos) catch break;
                    const data = self.bytes(&pos, len) catch break;
                    const name = self.string(name_off) catch break;
                    if (!in_reserved) continue;
                    // The reserved-memory node's cells govern its children.
                    if (depth == 2 and data.len == 4) {
                        if (std.mem.eql(u8, name, "#address-cells")) ac = be32(data[0..4]);
                        if (std.mem.eql(u8, name, "#size-cells")) sc = be32(data[0..4]);
                    }
                    if (depth == 3 and std.mem.eql(u8, name, "reg")) {
                        const stride = (ac + sc) * 4;
                        if (stride == 0) continue;
                        var off: usize = 0;
                        while (off + stride <= data.len and count < out.len) : (off += stride) {
                            const size = cells(data[off + ac * 4 ..], sc);
                            if (size == 0) continue; // a placeholder firmware fills in or leaves
                            out[count] = .{ .base = cells(data[off..], ac), .size = size };
                            count += 1;
                        }
                    }
                },
                tok_nop => {},
                else => break,
            }
        }
        return out[0..count];
    }

    /// The MPIDR affinity of every core (`reg` of each /cpus child whose
    /// device_type is "cpu"), in tree order. As many as fit in `out`.
    pub fn cpus(self: Fdt, out: []u64) []u64 {
        var count: usize = 0;
        var depth: i32 = 0;
        var in_cpus = false;
        var ac: u32 = 2;
        var is_cpu = false;
        var reg: ?[]const u8 = null;
        var pos: usize = self.struct_off;
        while (true) {
            const tok = self.word(&pos) catch break;
            switch (tok) {
                tok_begin_node => {
                    const name = self.nodeName(&pos) catch break;
                    depth += 1;
                    if (depth == 2) in_cpus = std.mem.eql(u8, name, "cpus");
                    if (depth == 3) {
                        is_cpu = false;
                        reg = null;
                    }
                },
                tok_end_node => {
                    if (depth == 3 and in_cpus and is_cpu and count < out.len) {
                        if (reg) |r| {
                            if (r.len >= ac * 4 and ac > 0) {
                                out[count] = cells(r, ac);
                                count += 1;
                            }
                        }
                    }
                    if (depth == 2 and in_cpus) break;
                    depth -= 1;
                    if (depth <= 0) break;
                },
                tok_prop => {
                    const len = self.word(&pos) catch break;
                    const name_off = self.word(&pos) catch break;
                    const data = self.bytes(&pos, len) catch break;
                    const name = self.string(name_off) catch break;
                    if (!in_cpus) continue;
                    if (depth == 2 and data.len == 4 and std.mem.eql(u8, name, "#address-cells")) ac = be32(data[0..4]);
                    if (depth == 3) {
                        if (std.mem.eql(u8, name, "device_type")) is_cpu = std.mem.startsWith(u8, data, "cpu\x00");
                        if (std.mem.eql(u8, name, "reg")) reg = data;
                    }
                },
                tok_nop => {},
                else => break,
            }
        }
        return out[0..count];
    }

    /// The PCIe host bridge (pci-host-ecam-generic): its ECAM window, the
    /// 32-bit non-prefetchable MMIO range BARs are placed in, and the SPI
    /// the first INTx line maps to (QEMU virt rotates INTA..D per slot
    /// from there). Null when the tree has none.
    pub fn pcieHost(self: Fdt) ?PcieHost {
        var out: PcieHost = .{ .ecam_base = 0, .ecam_size = 0, .mmio_base = 0, .mmio_size = 0, .intx_base = 3 };
        var depth: i32 = 0;
        var pos: usize = self.struct_off;
        var is_pcie = false;
        var found = false;
        while (true) {
            const tok = self.word(&pos) catch return null;
            switch (tok) {
                tok_begin_node => {
                    _ = self.nodeName(&pos) catch return null;
                    depth += 1;
                    if (depth == 2) is_pcie = false;
                },
                tok_end_node => {
                    if (depth == 2 and is_pcie and out.ecam_size > 0 and out.mmio_size > 0) found = true;
                    depth -= 1;
                    if (depth <= 0 or found) break;
                },
                tok_prop => {
                    const len = self.word(&pos) catch return null;
                    const name_off = self.word(&pos) catch return null;
                    const data = self.bytes(&pos, len) catch return null;
                    const name = self.string(name_off) catch return null;
                    if (depth != 2) continue;
                    if (std.mem.eql(u8, name, "compatible")) {
                        is_pcie = std.mem.indexOf(u8, data, "pci-host-ecam-generic") != null;
                    } else if (std.mem.eql(u8, name, "reg") and data.len >= 16) {
                        out.ecam_base = be64(data[0..8]);
                        out.ecam_size = be64(data[8..16]);
                    } else if (std.mem.eql(u8, name, "ranges")) {
                        // 7 cells per entry: pci hi, pci addr (2), cpu addr
                        // (2), size (2); space code 2 = 32-bit memory.
                        var off: usize = 0;
                        while (off + 28 <= data.len) : (off += 28) {
                            const hi = be32(data[off..][0..4]);
                            if ((hi >> 24) & 3 == 2 and out.mmio_size == 0) {
                                out.mmio_base = be64(data[off + 12 ..][0..8]);
                                out.mmio_size = be64(data[off + 20 ..][0..8]);
                            }
                        }
                    } else if (std.mem.eql(u8, name, "interrupt-map") and data.len >= 40) {
                        // First entry: child addr (3), child int (1), parent
                        // phandle (1), parent addr (2), spec (type, number, flags).
                        if (be32(data[28..32]) == 0) out.intx_base = be32(data[32..36]);
                    }
                },
                tok_nop => {},
                else => break,
            }
        }
        return if (found) out else null;
    }

    /// The SMMUv3 (arm,smmu-v3): its register window and the four SPIs
    /// (eventq, priq, cmdq-sync, gerror). Null when the tree has none.
    pub fn smmu(self: Fdt) ?Smmu {
        var out: Smmu = .{ .base = 0, .size = 0, .irqs = @splat(0) };
        var depth: i32 = 0;
        var pos: usize = self.struct_off;
        var is_smmu = false;
        var found = false;
        while (true) {
            const tok = self.word(&pos) catch return null;
            switch (tok) {
                tok_begin_node => {
                    _ = self.nodeName(&pos) catch return null;
                    depth += 1;
                    if (depth == 2) is_smmu = false;
                },
                tok_end_node => {
                    if (depth == 2 and is_smmu and out.size > 0) found = true;
                    depth -= 1;
                    if (depth <= 0 or found) break;
                },
                tok_prop => {
                    const len = self.word(&pos) catch return null;
                    const name_off = self.word(&pos) catch return null;
                    const data = self.bytes(&pos, len) catch return null;
                    const name = self.string(name_off) catch return null;
                    if (depth != 2) continue;
                    if (std.mem.eql(u8, name, "compatible")) {
                        is_smmu = std.mem.indexOf(u8, data, "arm,smmu-v3") != null;
                    } else if (std.mem.eql(u8, name, "reg") and data.len >= 16) {
                        out.base = be64(data[0..8]);
                        out.size = be64(data[8..16]);
                    } else if (std.mem.eql(u8, name, "interrupts") and data.len >= 48) {
                        for (0..4) |i| {
                            if (be32(data[i * 12 ..][0..4]) == 0) out.irqs[i] = be32(data[i * 12 + 4 ..][0..4]) + 32;
                        }
                    }
                },
                tok_nop => {},
                else => break,
            }
        }
        return if (found) out else null;
    }

    /// The reg window of the first node, at any depth, whose compatible
    /// list names `compat`, as a CPU-physical address.
    pub fn findReg(self: Fdt, compat: []const u8) ?Reg {
        var out: [1]Reg = undefined;
        const found = self.regsOf(&.{compat}, &out) orelse return null;
        return if (found.len > 0) found[0] else null;
    }

    /// The interrupt controller: a GICv3 (distributor, redistributors)
    /// or a GICv2 (distributor, CPU interface). Null when the tree names
    /// neither.
    pub fn gic(self: Fdt) ?Gic {
        var out: [2]Reg = undefined;
        if (self.regsOf(&.{"arm,gic-v3"}, &out)) |r| {
            if (r.len == 2) return .{ .version = .v3, .dist = r[0], .cpu = r[1] };
        }
        if (self.regsOf(&.{ "arm,gic-400", "arm,cortex-a15-gic" }, &out)) |r| {
            if (r.len == 2) return .{ .version = .v2, .dist = r[0], .cpu = r[1] };
        }
        return null;
    }

    /// The `reg` entries (as many as fit in `out`) of the first node, at
    /// any depth, whose compatible list holds one of `compats` exactly —
    /// translated to CPU-physical addresses through every enclosing bus's
    /// `ranges`, under each bus's own #address-cells / #size-cells. Null
    /// when no node matches or the match has no reg.
    pub fn regsOf(self: Fdt, compats: []const []const u8, out: []Reg) ?[]Reg {
        var info: Found = .{};
        return self.scan(.{ .compats = compats }, out, &info);
    }

    /// A device node as an enumerator needs it: its first `reg` entry as
    /// a CPU-physical range, and its first interrupt when that is a GIC
    /// shared peripheral interrupt (`interrupts = <0 n flags>` is
    /// interrupt id n + 32).
    pub const Device = struct {
        base: u64,
        size: u64,
        intid: ?u32,
        /// The node's compatible list as the tree holds it (strings,
        /// each nul-terminated); empty when it has none.
        compatible: []const u8,
        /// The node's `local-mac-address`, when it has one of six
        /// bytes: a network card's address, where the firmware knows it
        /// and the card does not.
        mac: ?[6]u8 = null,
        /// The node's `phandle`, when it has one: how other nodes name it.
        phandle: ?u32 = null,
        /// The first phandle of the node's `iommus` (the IOMMU its DMA
        /// goes through, for an IOMMU whose `#iommu-cells` is 0, as the
        /// Pi 5's are), when it has one.
        iommu: ?u32 = null,

        /// Whether the node's compatible list holds `name` exactly.
        pub fn is(d: Device, name: []const u8) bool {
            var it = std.mem.splitScalar(u8, d.compatible, 0);
            while (it.next()) |entry| if (std.mem.eql(u8, entry, name)) return true;
            return false;
        }
    };

    /// What `scan` reports about the node it matched, beyond its regs.
    const Found = struct { spi: ?u32 = null, compatible: []const u8 = "", mac: ?[6]u8 = null, phandle: ?u32 = null, iommu: ?u32 = null };

    /// What `scan` looks for: a node by compatible (`compats`), by
    /// `path`, or (`iommu`) one whose `iommus` names that phandle; and
    /// the `nth` such node, from 0.
    const Want = struct {
        compats: []const []const u8 = &.{},
        path: ?[]const u8 = null,
        iommu: ?u32 = null,
        nth: usize = 0,
    };

    /// The first node whose compatible list holds one of `compats`.
    pub fn deviceByCompatible(self: Fdt, compats: []const []const u8) ?Device {
        var out: [1]Reg = undefined;
        var info: Found = .{};
        const found = self.scan(.{ .compats = compats }, &out, &info) orelse return null;
        if (found.len == 0) return null;
        return device(found[0], info);
    }

    fn device(r: Reg, info: Found) Device {
        return .{ .base = r.base, .size = r.size, .intid = info.spi, .compatible = info.compatible, .mac = info.mac, .phandle = info.phandle, .iommu = info.iommu };
    }

    /// The `nth` node (from 0, in the tree's order) whose `iommus` names
    /// the IOMMU with phandle `phandle`: the devices whose DMA goes
    /// through it, as the tree describes them. Null past the last.
    pub fn iommuMaster(self: Fdt, phandle: u32, nth: usize) ?Device {
        var out: [1]Reg = undefined;
        var info: Found = .{};
        const found = self.scan(.{ .iommu = phandle, .nth = nth }, &out, &info) orelse return null;
        if (found.len == 0) return null;
        return device(found[0], info);
    }

    /// The node at `path` ("/soc@107c000000/serial@7d001000": every
    /// component the node's full name, unit address included).
    pub fn deviceByPath(self: Fdt, path: []const u8) ?Device {
        var out: [1]Reg = undefined;
        var info: Found = .{};
        const found = self.scan(.{ .path = path }, &out, &info) orelse return null;
        if (found.len == 0) return null;
        return device(found[0], info);
    }

    /// The console the firmware names: /chosen `stdout-path`, less any
    /// ":options", resolved through /aliases when it is not a path. A
    /// slice of the blob. Null when the tree names none.
    pub fn stdoutPath(self: Fdt) ?[]const u8 {
        const raw = self.stringProp("chosen", "stdout-path") orelse return null;
        const name = raw[0 .. std.mem.indexOfScalar(u8, raw, ':') orelse raw.len];
        if (name.len == 0) return null;
        if (name[0] == '/') return name;
        return self.stringProp("aliases", name);
    }

    /// A string property of a top-level node (nul-terminated in the
    /// tree; returned without the nul).
    fn stringProp(self: Fdt, node: []const u8, prop: []const u8) ?[]const u8 {
        var depth: i32 = 0;
        var in_node = false;
        var pos: usize = self.struct_off;
        while (true) {
            const tok = self.word(&pos) catch return null;
            switch (tok) {
                tok_begin_node => {
                    const name = self.nodeName(&pos) catch return null;
                    depth += 1;
                    if (depth == 2) in_node = std.mem.eql(u8, name, node);
                },
                tok_end_node => {
                    if (depth == 2) in_node = false;
                    depth -= 1;
                    if (depth <= 0) return null;
                },
                tok_prop => {
                    const len = self.word(&pos) catch return null;
                    const name_off = self.word(&pos) catch return null;
                    const data = self.bytes(&pos, len) catch return null;
                    const name = self.string(name_off) catch return null;
                    if (in_node and depth == 2 and std.mem.eql(u8, name, prop) and data.len > 0) {
                        return data[0 .. std.mem.indexOfScalar(u8, data, 0) orelse data.len];
                    }
                },
                tok_nop => {},
                else => return null,
            }
        }
    }

    /// The walk behind `regsOf` and the device lookups: the first node
    /// matching by compatible (when `path` is null) or the node at
    /// `path`.
    fn scan(self: Fdt, want_: Want, out: []Reg, info: *Found) ?[]Reg {
        const compats = want_.compats;
        const path = want_.path;
        var skip = want_.nth;
        // What the node at each depth declares for its children (the
        // spec's defaults until it says otherwise), and its own pending
        // match: a node's properties come in any order, so the verdict
        // waits for its end.
        const Level = struct {
            ac: u32 = 2,
            sc: u32 = 1,
            ranges: ?[]const u8 = null,
            match: bool = false,
            reg: ?[]const u8 = null,
            interrupts: ?[]const u8 = null,
            mac: ?[6]u8 = null,
            compatible: []const u8 = "",
            phandle: ?u32 = null,
            iommu: ?u32 = null,
            /// Where in `path` this node's name ends, when the node and
            /// every ancestor match the path so far.
            path_end: ?usize = null,
        };
        var levels: [16]Level = @splat(.{});
        var depth: usize = 0;
        var pos: usize = self.struct_off;
        while (true) {
            const tok = self.word(&pos) catch return null;
            switch (tok) {
                tok_begin_node => {
                    const name = self.nodeName(&pos) catch return null;
                    depth += 1;
                    if (depth >= levels.len) return null;
                    levels[depth] = .{};
                    if (path) |want| {
                        // The root is "" and stands for the path's start;
                        // below it, "/name" must follow where the parent
                        // left off, and the whole path must be used up.
                        if (depth == 1) {
                            levels[1].path_end = 0;
                        } else if (levels[depth - 1].path_end) |from| {
                            const rest = want[from..];
                            if (rest.len > name.len and rest[0] == '/' and std.mem.startsWith(u8, rest[1..], name) and
                                (rest.len == name.len + 1 or rest[name.len + 1] == '/'))
                            {
                                levels[depth].path_end = from + 1 + name.len;
                                levels[depth].match = from + 1 + name.len == want.len;
                            }
                        }
                    }
                },
                tok_end_node => {
                    if (depth == 0) return null;
                    const node = levels[depth];
                    candidate: {
                        if (!node.match) break :candidate;
                        if (skip != 0) {
                            skip -= 1;
                            break :candidate;
                        }
                        const reg = node.reg orelse return null;
                        const parent = levels[depth - 1];
                        const stride = (parent.ac + parent.sc) * 4;
                        if (stride == 0) return null;
                        var n: usize = 0;
                        var off: usize = 0;
                        while (off + stride <= reg.len and n < out.len) : (off += stride) {
                            var addr = cells(reg[off..], parent.ac);
                            const size = cells(reg[off + parent.ac * 4 ..], parent.sc);
                            // Up through each enclosing bus: the node at
                            // depth k maps its children's addresses into
                            // its parent's space.
                            var k = depth - 1;
                            var ok = true;
                            while (k >= 2) : (k -= 1) {
                                addr = translate(levels[k].ranges, levels[k].ac, levels[k - 1].ac, levels[k].sc, addr) orelse {
                                    ok = false;
                                    break;
                                };
                            }
                            if (!ok) return null;
                            out[n] = .{ .base = addr, .size = size };
                            n += 1;
                        }
                        if (node.interrupts) |irq| {
                            if (irq.len >= 12 and be32(irq[0..4]) == 0) info.spi = be32(irq[4..8]) + 32;
                        }
                        info.compatible = node.compatible;
                        info.mac = node.mac;
                        info.phandle = node.phandle;
                        info.iommu = node.iommu;
                        return out[0..n];
                    }
                    depth -= 1;
                    if (depth == 0) return null;
                },
                tok_prop => {
                    const len = self.word(&pos) catch return null;
                    const name_off = self.word(&pos) catch return null;
                    const data = self.bytes(&pos, len) catch return null;
                    const name = self.string(name_off) catch return null;
                    if (depth == 0) continue;
                    const node = &levels[depth];
                    if (std.mem.eql(u8, name, "compatible")) {
                        node.compatible = data;
                        if (path == null) {
                            var it = std.mem.splitScalar(u8, data, 0);
                            while (it.next()) |entry| {
                                for (compats) |c| {
                                    if (std.mem.eql(u8, entry, c)) node.match = true;
                                }
                            }
                        }
                    } else if (std.mem.eql(u8, name, "reg")) {
                        node.reg = data;
                    } else if (std.mem.eql(u8, name, "ranges")) {
                        node.ranges = data;
                    } else if (std.mem.eql(u8, name, "interrupts")) {
                        node.interrupts = data;
                    } else if (std.mem.eql(u8, name, "phandle") and data.len == 4) {
                        node.phandle = be32(data[0..4]);
                    } else if (std.mem.eql(u8, name, "iommus") and data.len >= 4) {
                        node.iommu = be32(data[0..4]);
                        if (want_.iommu) |want| {
                            var o: usize = 0;
                            while (o + 4 <= data.len) : (o += 4) {
                                if (be32(data[o..][0..4]) == want) node.match = true;
                            }
                        }
                    } else if (std.mem.eql(u8, name, "local-mac-address") and data.len == 6) {
                        node.mac = data[0..6].*;
                    } else if (std.mem.eql(u8, name, "#address-cells") and data.len == 4) {
                        node.ac = be32(data[0..4]);
                    } else if (std.mem.eql(u8, name, "#size-cells") and data.len == 4) {
                        node.sc = be32(data[0..4]);
                    }
                },
                tok_nop => {},
                else => return null,
            }
        }
    }

    /// The /chosen bootargs string (QEMU -append), if present.
    pub fn bootargs(self: Fdt) ?[]const u8 {
        var depth: i32 = 0;
        var in_chosen = false;
        var pos: usize = self.struct_off;
        while (true) {
            const tok = self.word(&pos) catch return null;
            switch (tok) {
                tok_begin_node => {
                    const name = self.nodeName(&pos) catch return null;
                    depth += 1;
                    if (depth == 2) in_chosen = std.mem.eql(u8, name, "chosen");
                },
                tok_end_node => {
                    if (depth == 2) in_chosen = false;
                    depth -= 1;
                    if (depth <= 0) return null;
                },
                tok_prop => {
                    const len = self.word(&pos) catch return null;
                    const name_off = self.word(&pos) catch return null;
                    const data = self.bytes(&pos, len) catch return null;
                    const name = self.string(name_off) catch return null;
                    if (in_chosen and std.mem.eql(u8, name, "bootargs") and data.len > 0) {
                        // Nul-terminated.
                        var n: usize = 0;
                        while (n < data.len and data[n] != 0) n += 1;
                        return data[0..n];
                    }
                },
                tok_nop => {},
                else => return null,
            }
        }
    }

    fn word(self: Fdt, pos: *usize) Error!u32 {
        if (pos.* + 4 > self.blob.len) return Error.Truncated;
        const v = be32(self.blob[pos.*..][0..4]);
        pos.* += 4;
        return v;
    }

    fn bytes(self: Fdt, pos: *usize, len: u32) Error![]const u8 {
        if (pos.* + len > self.blob.len) return Error.Truncated;
        const data = self.blob[pos.*..][0..len];
        pos.* = std.mem.alignForward(usize, pos.* + len, 4);
        return data;
    }

    fn nodeName(self: Fdt, pos: *usize) Error![]const u8 {
        const start = pos.*;
        const end = std.mem.indexOfScalarPos(u8, self.blob, start, 0) orelse
            return Error.Truncated;
        pos.* = std.mem.alignForward(usize, end + 1, 4);
        return self.blob[start..end];
    }

    fn string(self: Fdt, off: u32) Error![]const u8 {
        const start = self.strings_off + off;
        if (start >= self.blob.len) return Error.Truncated;
        const end = std.mem.indexOfScalarPos(u8, self.blob, start, 0) orelse
            return Error.Truncated;
        return self.blob[start..end];
    }
};

/// A big-endian value of `n` cells; of a wider one, the low 64 bits.
fn cells(data: []const u8, n: u32) u64 {
    var v: u64 = 0;
    for (0..n) |i| v = (v << 32) | be32(data[i * 4 ..][0..4]);
    return v;
}

/// A child-bus address through one bus's `ranges`: absent, the bus does
/// not translate (null); empty, it is the identity.
fn translate(ranges: ?[]const u8, child_ac: u32, parent_ac: u32, child_sc: u32, addr: u64) ?u64 {
    const r = ranges orelse return null;
    if (r.len == 0) return addr;
    const stride = (child_ac + parent_ac + child_sc) * 4;
    var off: usize = 0;
    while (off + stride <= r.len) : (off += stride) {
        const child = cells(r[off..], child_ac);
        const parent = cells(r[off + child_ac * 4 ..], parent_ac);
        const size = cells(r[off + (child_ac + parent_ac) * 4 ..], child_sc);
        if (addr >= child and addr - child < size) return parent + (addr - child);
    }
    return null;
}

fn be32(b: *const [4]u8) u32 {
    return std.mem.readInt(u32, b, .big);
}

fn be64(b: *const [8]u8) u64 {
    return std.mem.readInt(u64, b, .big);
}

test "parses memory regions from a synthetic FDT" {
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    const w = struct {
        fn word(list: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, v, .big);
            try list.appendSlice(alloc, &buf);
        }
        fn str(list: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
            try list.appendSlice(alloc, s);
            try list.append(alloc, 0);
            while (list.items.len % 4 != 0) try list.append(alloc, 0);
        }
    };

    // Strings block: "reg" at 0, "#address-cells" at 4, "#size-cells" at 19,
    // "compatible" at 31, "interrupts" at 42.
    const strings = "reg\x00#address-cells\x00#size-cells\x00compatible\x00interrupts\x00ranges\x00interrupt-map\x00";

    // Header (40 bytes), then struct block, then strings block.
    try blob.appendSlice(a, &[_]u8{0} ** 40);
    const struct_off: u32 = 40;

    try w.word(&blob, a, tok_begin_node);
    try w.str(&blob, a, ""); // root node name
    try w.word(&blob, a, tok_prop); // #address-cells = 2
    try w.word(&blob, a, 4);
    try w.word(&blob, a, 4);
    try w.word(&blob, a, 2);
    try w.word(&blob, a, tok_prop); // #size-cells = 2
    try w.word(&blob, a, 4);
    try w.word(&blob, a, 19);
    try w.word(&blob, a, 2);
    try w.word(&blob, a, tok_begin_node);
    try w.str(&blob, a, "memory@40000000");
    try w.word(&blob, a, tok_prop); // reg = <0x40000000 0x20000000>
    try w.word(&blob, a, 16);
    try w.word(&blob, a, 0);
    try w.word(&blob, a, 0);
    try w.word(&blob, a, 0x40000000);
    try w.word(&blob, a, 0);
    try w.word(&blob, a, 0x20000000);
    try w.word(&blob, a, tok_end_node);
    // A PCIe host bridge: ECAM at 0x4010000000, a 32-bit MMIO window at
    // 0x10000000, INTA of slot 0 on SPI 3.
    try w.word(&blob, a, tok_begin_node);
    try w.str(&blob, a, "pcie@10000000");
    try w.word(&blob, a, tok_prop); // compatible = "pci-host-ecam-generic"
    try w.word(&blob, a, 22);
    try w.word(&blob, a, 31);
    try w.str(&blob, a, "pci-host-ecam-generic");
    try w.word(&blob, a, tok_prop); // reg = <0x40 0x10000000 0 0x10000000>
    try w.word(&blob, a, 16);
    try w.word(&blob, a, 0);
    try w.word(&blob, a, 0x40);
    try w.word(&blob, a, 0x10000000);
    try w.word(&blob, a, 0);
    try w.word(&blob, a, 0x10000000);
    try w.word(&blob, a, tok_prop); // ranges = <0x02000000 0 0x10000000 0 0x10000000 0 0x2eff0000>
    try w.word(&blob, a, 28);
    try w.word(&blob, a, 53);
    for ([_]u32{ 0x02000000, 0, 0x10000000, 0, 0x10000000, 0, 0x2eff0000 }) |c| try w.word(&blob, a, c);
    try w.word(&blob, a, tok_prop); // interrupt-map = <0 0 0 1 phandle 0 0 0 3 4>
    try w.word(&blob, a, 40);
    try w.word(&blob, a, 60);
    for ([_]u32{ 0, 0, 0, 1, 0x8002, 0, 0, 0, 3, 4 }) |c| try w.word(&blob, a, c);
    try w.word(&blob, a, tok_end_node);
    try w.word(&blob, a, tok_end_node);
    try w.word(&blob, a, tok_end);

    const strings_off: u32 = @intCast(blob.items.len);
    try blob.appendSlice(a, strings);

    // Patch the header.
    std.mem.writeInt(u32, blob.items[0..4], magic, .big);
    std.mem.writeInt(u32, blob.items[4..8], @intCast(blob.items.len), .big);
    std.mem.writeInt(u32, blob.items[8..12], struct_off, .big);
    std.mem.writeInt(u32, blob.items[12..16], strings_off, .big);

    const fdt = try Fdt.parse(blob.items.ptr);
    var regions: [4]MemRegion = undefined;
    const found = try fdt.memoryRegions(&regions);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(u64, 0x40000000), found[0].base);
    try std.testing.expectEqual(@as(u64, 0x20000000), found[0].size);

    const host = fdt.pcieHost().?;
    try std.testing.expectEqual(@as(u64, 0x40_1000_0000), host.ecam_base);
    try std.testing.expectEqual(@as(u64, 0x1000_0000), host.ecam_size);
    try std.testing.expectEqual(@as(u64, 0x1000_0000), host.mmio_base);
    try std.testing.expectEqual(@as(u64, 0x2eff_0000), host.mmio_size);
    try std.testing.expectEqual(@as(u32, 3), host.intx_base);
    try std.testing.expect(fdt.smmu() == null);
}

/// A flattened tree assembled in a test: nodes and properties in call
/// order, the strings block built as names are first used.
const TestTree = struct {
    a: std.mem.Allocator,
    body: std.ArrayList(u8) = .empty,
    strings: std.ArrayList(u8) = .empty,
    blob: std.ArrayList(u8) = .empty,

    fn deinit(t: *TestTree) void {
        t.body.deinit(t.a);
        t.strings.deinit(t.a);
        t.blob.deinit(t.a);
    }

    fn word(t: *TestTree, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .big);
        try t.body.appendSlice(t.a, &buf);
    }

    fn pad(t: *TestTree) !void {
        while (t.body.items.len % 4 != 0) try t.body.append(t.a, 0);
    }

    fn begin(t: *TestTree, name: []const u8) !void {
        try t.word(tok_begin_node);
        try t.body.appendSlice(t.a, name);
        try t.body.append(t.a, 0);
        try t.pad();
    }

    fn end(t: *TestTree) !void {
        try t.word(tok_end_node);
    }

    fn prop(t: *TestTree, name: []const u8, data: []const u8) !void {
        var needle: [64]u8 = undefined;
        @memcpy(needle[0..name.len], name);
        needle[name.len] = 0;
        const off = std.mem.indexOf(u8, t.strings.items, needle[0 .. name.len + 1]) orelse blk: {
            const at = t.strings.items.len;
            try t.strings.appendSlice(t.a, needle[0 .. name.len + 1]);
            break :blk at;
        };
        try t.word(tok_prop);
        try t.word(@intCast(data.len));
        try t.word(@intCast(off));
        try t.body.appendSlice(t.a, data);
        try t.pad();
    }

    fn propCells(t: *TestTree, name: []const u8, values: []const u32) !void {
        var buf: [64]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u32, buf[i * 4 ..][0..4], v, .big);
        try t.prop(name, buf[0 .. values.len * 4]);
    }

    fn finish(t: *TestTree) !Fdt {
        try t.word(tok_end);
        try t.blob.appendSlice(t.a, &[_]u8{0} ** 40);
        // The reservation block: one entry (0x20000000 + 64K), then the
        // terminating pair.
        var rsv: [32]u8 = @splat(0);
        std.mem.writeInt(u64, rsv[0..8], 0x2000_0000, .big);
        std.mem.writeInt(u64, rsv[8..16], 0x1_0000, .big);
        try t.blob.appendSlice(t.a, &rsv);
        const struct_off: u32 = @intCast(t.blob.items.len);
        try t.blob.appendSlice(t.a, t.body.items);
        const strings_off: u32 = @intCast(t.blob.items.len);
        try t.blob.appendSlice(t.a, t.strings.items);
        std.mem.writeInt(u32, t.blob.items[0..4], magic, .big);
        std.mem.writeInt(u32, t.blob.items[4..8], @intCast(t.blob.items.len), .big);
        std.mem.writeInt(u32, t.blob.items[8..12], struct_off, .big);
        std.mem.writeInt(u32, t.blob.items[12..16], strings_off, .big);
        std.mem.writeInt(u32, t.blob.items[16..20], 40, .big);
        return Fdt.parse(t.blob.items.ptr);
    }
};

test "a device under a bus is found at its CPU-physical address" {
    // The Raspberry Pi 5's shape: the interrupt controller and the debug
    // UART sit under a one-cell bus whose ranges lift them above 64 GB.
    var t: TestTree = .{ .a = std.testing.allocator };
    defer t.deinit();
    try t.begin("");
    try t.propCells("#address-cells", &.{2});
    try t.propCells("#size-cells", &.{2});
    // Memory under 2/2 cells with an entry firmware left empty; cores
    // numbered in MPIDR Aff1; firmware's own memory at the bottom, and a
    // pool that is sized but not placed.
    try t.begin("memory@0");
    try t.prop("device_type", "memory\x00");
    try t.propCells("reg", &.{ 0, 0, 0, 0x3f800000, 0, 0, 0, 0, 1, 0, 0, 0x80000000 });
    try t.end();
    try t.begin("cpus");
    try t.propCells("#address-cells", &.{1});
    try t.propCells("#size-cells", &.{0});
    for ([_]u32{ 0x000, 0x100, 0x200, 0x300 }) |mpidr| {
        try t.begin("cpu");
        try t.prop("device_type", "cpu\x00");
        try t.propCells("reg", &.{mpidr});
        try t.end();
    }
    try t.begin("l2-cache");
    try t.propCells("reg", &.{0x999});
    try t.end();
    try t.end();
    try t.begin("reserved-memory");
    try t.propCells("#address-cells", &.{2});
    try t.propCells("#size-cells", &.{1});
    try t.begin("atf@0");
    try t.propCells("reg", &.{ 0, 0, 0x80000 });
    try t.end();
    try t.begin("linux,cma");
    try t.propCells("size", &.{0x4000000});
    try t.end();
    try t.begin("nvram@0");
    try t.propCells("reg", &.{ 0, 0, 0 });
    try t.end();
    try t.end();
    try t.begin("chosen");
    try t.prop("stdout-path", "serial10:115200n8\x00");
    try t.end();
    try t.begin("aliases");
    try t.prop("serial0", "/soc@107c000000/serial@7d000000\x00");
    try t.prop("serial10", "/soc@107c000000/serial@7d001000\x00");
    try t.end();
    try t.begin("soc@107c000000");
    try t.prop("compatible", "simple-bus\x00");
    try t.propCells("#address-cells", &.{1});
    try t.propCells("#size-cells", &.{1});
    try t.propCells("ranges", &.{ 0, 0x10, 0, 0x80000000 });
    try t.begin("interrupt-controller@7fff9000");
    try t.prop("compatible", "arm,gic-400\x00");
    try t.propCells("reg", &.{ 0x7fff9000, 0x1000, 0x7fffa000, 0x2000, 0x7fffc000, 0x2000, 0x7fffe000, 0x2000 });
    try t.end();
    // reg before compatible: a node's properties come in any order.
    try t.begin("serial@7d001000");
    try t.propCells("reg", &.{ 0x7d001000, 0x200 });
    try t.prop("compatible", "arm,pl011-axi\x00arm,pl011\x00arm,primecell\x00");
    try t.propCells("interrupts", &.{ 0, 121, 4 });
    try t.end();
    try t.end();
    // A bus without ranges translates nothing: its children have no
    // CPU-physical address.
    try t.begin("i2c@0");
    try t.propCells("#address-cells", &.{1});
    try t.propCells("#size-cells", &.{0});
    try t.begin("rtc@68");
    try t.prop("compatible", "arm,pl031\x00");
    try t.propCells("reg", &.{0x68});
    try t.end();
    try t.end();
    try t.end();
    const fdt = try t.finish();

    const g = fdt.gic().?;
    try std.testing.expect(g.version == .v2);
    try std.testing.expectEqual(@as(u64, 0x10_7fff_9000), g.dist.base);
    try std.testing.expectEqual(@as(u64, 0x1000), g.dist.size);
    try std.testing.expectEqual(@as(u64, 0x10_7fff_a000), g.cpu.base);
    try std.testing.expectEqual(@as(u64, 0x2000), g.cpu.size);

    const uart = fdt.findReg("arm,pl011").?;
    try std.testing.expectEqual(@as(u64, 0x10_7d00_1000), uart.base);
    try std.testing.expectEqual(@as(u64, 0x200), uart.size);
    var regions: [4]MemRegion = undefined;
    const ram = try fdt.memoryRegions(&regions);
    try std.testing.expectEqual(@as(usize, 2), ram.len);
    try std.testing.expectEqual(@as(u64, 0), ram[0].base);
    try std.testing.expectEqual(@as(u64, 0x3f80_0000), ram[0].size);
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), ram[1].base);
    try std.testing.expectEqual(@as(u64, 0x8000_0000), ram[1].size);

    var ids: [8]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{ 0x000, 0x100, 0x200, 0x300 }, fdt.cpus(&ids));

    var kept: [4]Reg = undefined;
    const reserved = fdt.reservedRegions(&kept);
    try std.testing.expectEqual(@as(usize, 2), reserved.len);
    try std.testing.expectEqual(@as(u64, 0x2000_0000), reserved[0].base); // the reservation block
    try std.testing.expectEqual(@as(u64, 0x1_0000), reserved[0].size);
    try std.testing.expectEqual(@as(u64, 0), reserved[1].base); // atf@0
    try std.testing.expectEqual(@as(u64, 0x8_0000), reserved[1].size);

    // The console the firmware names, through /aliases, and the node at
    // that path: its registers and its SPI as an interrupt id.
    const console = fdt.stdoutPath().?;
    try std.testing.expectEqualStrings("/soc@107c000000/serial@7d001000", console);
    const at = fdt.deviceByPath(console).?;
    try std.testing.expectEqual(@as(u64, 0x10_7d00_1000), at.base);
    try std.testing.expectEqual(@as(u64, 0x200), at.size);
    try std.testing.expectEqual(@as(?u32, 153), at.intid);
    try std.testing.expect(at.is("arm,pl011") and at.is("arm,primecell") and !at.is("arm,pl01"));
    // A path names one node exactly: not a prefix of a name, not a
    // parent, not a sibling.
    try std.testing.expect(fdt.deviceByPath("/soc@107c000000/serial@7d00") == null);
    try std.testing.expect(fdt.deviceByPath("/soc@107c000000/serial@7d001000/x") == null);
    try std.testing.expect(fdt.deviceByPath("/serial@7d001000") == null);
    // By compatible, with the interrupt.
    const by_compat = fdt.deviceByCompatible(&.{"arm,pl011"}).?;
    try std.testing.expectEqual(@as(u64, 0x10_7d00_1000), by_compat.base);
    try std.testing.expectEqual(@as(?u32, 153), by_compat.intid);

    // Compatible entries match whole, not by prefix.
    try std.testing.expect(fdt.findReg("arm,pl01") == null);
    try std.testing.expect(fdt.findReg("arm,pl031") == null);
}

test "the Pi 5's tree: what goes through each of its three IOMMUs" {
    // The vendor tree (tools/testdata/rpi5, PIN): the board the display
    // driver's confinement is built for. `iommu@5200` fronts the HVS
    // and nothing else the tree describes; `iommu@5100` the video
    // decoder and the ISP back end; `iommu@5280` RP1's camera and
    // display blocks (and, proven on the board, its Ethernet and USB).
    const blob align(8) = @embedFile("rpi5_dtb").*;
    if (blob.len == 0) return error.SkipZigTest; // not fetched
    const fdt = try Fdt.parse(&blob);
    const Want = struct { path: []const u8, masters: []const []const u8 };
    const cases = [_]Want{
        .{ .path = "/axi/iommu@5200", .masters = &.{"brcm,bcm2712-hvs"} },
        .{ .path = "/axi/iommu@5100", .masters = &.{ "brcm,bcm2712-hevc-dec", "raspberrypi,pispbe" } },
        .{ .path = "/axi/iommu@5280", .masters = &.{ "raspberrypi,rp1-cfe", "raspberrypi,rp1-cfe", "raspberrypi,rp1dsi", "raspberrypi,rp1dsi", "raspberrypi,rp1vec", "raspberrypi,rp1dpi" } },
    };
    for (cases) |c| {
        const iommu = fdt.deviceByPath(c.path).?;
        try std.testing.expect(iommu.is("brcm,bcm2712-iommu"));
        var n: usize = 0;
        while (fdt.iommuMaster(iommu.phandle.?, n)) |d| : (n += 1) {
            if (n >= c.masters.len or !d.is(c.masters[n])) {
                std.debug.print("{s}: master {d} at {x}: {s}\n", .{ c.path, n, d.base, d.compatible });
                return error.UnexpectedMaster;
            }
            try std.testing.expectEqual(iommu.phandle.?, d.iommu.?);
        }
        try std.testing.expectEqual(c.masters.len, n);
    }
    const hvs = fdt.deviceByCompatible(&.{"brcm,bcm2712-hvs"}).?;
    try std.testing.expectEqual(@as(u64, 0x10_7c58_0000), hvs.base);
    try std.testing.expectEqual(fdt.deviceByPath("/axi/iommu@5200").?.phandle.?, hvs.iommu.?);
    // The pixel valves' vertical blank interrupts go to the GIC
    // directly (SPI 0x65 and 0x6e, level), not through the display's
    // L2 controller at 0x7c502000 as the HVS's own lines do: the
    // display driver is given them with the valves (dtsvc).
    const pv0 = fdt.deviceByPath("/soc@107c000000/pixelvalve@7c410000").?;
    const pv1 = fdt.deviceByPath("/soc@107c000000/pixelvalve@7c411000").?;
    try std.testing.expect(pv0.is("brcm,bcm2712-pixelvalve0") and pv1.is("brcm,bcm2712-pixelvalve1"));
    try std.testing.expectEqual(@as(u64, 0x10_7c41_0000), pv0.base);
    try std.testing.expectEqual(@as(u64, 0x10_7c41_1000), pv1.base);
    try std.testing.expectEqual(@as(?u32, 32 + 0x65), pv0.intid);
    try std.testing.expectEqual(@as(?u32, 32 + 0x6e), pv1.intid);
}
