//! Image staging for spawners. The kernel holds no image table: a spawner
//! copies the program it wants to run out of the boot archive (granted
//! read-only at spawn; later: an `img/` view on disk) into a shared
//! buffer, and spawn() copies from that buffer into the child. One
//! stage per spawner, reused for every spawn — the kernel's copy is
//! complete when spawn returns, so the stage is free again immediately.
//! Static linking makes this the whole loader: no relocation, no symbol
//! resolution, nothing in the kernel but a copy.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");

/// The content address of an image: hex of SHA-256(bytes)[0..16].
pub fn digestHex(bytes: []const u8) [shared.img_digest_hex_len]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    var out: [shared.img_digest_hex_len]u8 = undefined;
    const digits = "0123456789abcdef";
    for (sum[0 .. shared.img_digest_hex_len / 2], 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 15];
    }
    return out;
}

pub const Stage = struct {
    handle: u64,
    va: u64,
    bytes: u64,

    /// The shm ceiling (64 pages = 256K) — comfortably above the largest
    /// image (fabric, ~140K carrying its own crypto).
    /// 1 MB: msh with its interpreter, file, network, HTTP and TLS hosts
    /// is ~900 KB of ReleaseSafe code (TLS 1.3 with its cipher suites and
    /// certificate parsing is 450 KB of it); a stage too small reports
    /// "image missing from the boot archive".
    // 768 (3 MB): the biggest program image must fit in the stage it is
    // copied through — msh was ~1.05 MB with every command module and the
    // interpreter (384 pages), mshrun crossed 1.5 MB on 2026-09-18 when
    // the HTML parser and its 2231 named character references joined it,
    // and sat 2 KB under 2 MB on 2026-09-23 with the web engine's grid,
    // tables and SVG in it, so a 4 KB change stopped the greeter. Bounded
    // by ipc.shm_max_pages (2250), far above.
    /// The page image passed 3 MB when its scripts' prelude landed
    /// (2026-09-28: 3,152,712 bytes against 768 pages' 3,145,728).
    /// x86_64's Pictures (the script runner with the picture decoders)
    /// passed 4 MB on 2026-12-13 (4,230,344 bytes against 1024 pages'
    /// 4,194,304) with binary downloads, and Files could not open a
    /// picture: 1280 pages (5 MB).
    /// Since 2026-12-19 a stage is as large as the largest image it has
    /// held, not a constant: it starts at `default_pages` (1 MB) and
    /// `grow`s to fit what is loaded into it, up to the most one shared
    /// buffer may be. The constant had been raised five times (384, 768,
    /// 1024, 1280, 1408 pages) as images grew, each time after some
    /// program stopped loading, and every program that hosts another
    /// kept the whole of it in frames for life: twenty hosts at 5.5 MB
    /// on a 512 MB machine. Now only a host that has loaded a large
    /// image holds a large stage.
    pub const default_pages: u64 = 256;
    /// The most a stage may be: one shared buffer's bound.
    pub const max_pages: u64 = shared.display.shm_buffer_pages;

    /// Why the last `load` refused, for the caller's log: a stage too
    /// small once read as "image missing" for a day.
    pub var last_refusal: []const u8 = "";

    pub fn init(pages: u64) ?Stage {
        const s = usys.shmCreate(pages);
        if (s.err != .ok) {
            last_refusal = @tagName(s.err);
            return null;
        }
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) {
            last_refusal = @tagName(m.err);
            _ = usys.capDrop(s.data[0]);
            return null;
        }
        return .{ .handle = s.data[0], .va = m.data[0], .bytes = m.data[1] * 4096 };
    }

    /// Make the stage hold at least `want` bytes, keeping its first
    /// `keep`: a new, larger buffer takes the old one's place (the handle
    /// and address change: callers read them after staging, never
    /// before). False when one buffer may not be that large or none can
    /// be had; the stage is then as it was.
    pub fn grow(self: *Stage, want: u64, keep: u64) bool {
        if (want <= self.bytes) return true;
        var pages = (want + 4095) / 4096;
        if (pages > max_pages) {
            last_refusal = "larger than one shared buffer may be";
            return false;
        }
        // Room to spare, so a slightly larger image next time is not a
        // new buffer again.
        pages = @min(max_pages, pages + pages / 8);
        var next = init(pages) orelse return false;
        const n = @min(keep, self.bytes);
        if (n > 0) @memcpy(next.slice(n), self.slice(n));
        _ = usys.shmUnmap(self.va);
        _ = usys.capDrop(self.handle);
        self.* = next;
        return true;
    }

    /// Copy catalog image `id` out of a boot archive into the stage.
    /// Refuses an entry that is missing, oversized, not a MOSS image, or
    /// whose self-declared name disagrees with the catalog — a mislabeled
    /// archive is caught here, not by running the wrong program.
    pub fn load(self: *Stage, blob_va: u64, blob_len: u64, id: shared.ImageId) bool {
        const blob = @as([*]const u8, @ptrFromInt(blob_va))[0..blob_len];
        const image = shared.marcFind(blob, shared.imagePath(id)) orelse {
            last_refusal = "not in the archive";
            return false;
        };
        if (!self.grow(image.len, 0)) return false;
        if (image.len < @sizeOf(shared.UserImageHeader)) {
            last_refusal = "too small to be an image";
            return false;
        }
        var hdr: shared.UserImageHeader = undefined;
        @memcpy(@as([*]u8, @ptrCast(&hdr))[0..@sizeOf(shared.UserImageHeader)], image[0..@sizeOf(shared.UserImageHeader)]);
        if (hdr.magic != shared.UserImageHeader.expected_magic) {
            last_refusal = "not a MOSS image";
            return false;
        }
        const want = @tagName(id);
        const have = hdr.nameSlice();
        if (have.len != want.len) {
            last_refusal = "named for another program";
            return false;
        }
        for (have, want) |a, b| {
            if (a != b) {
                last_refusal = "named for another program";
                return false;
            }
        }
        const dst = @as([*]u8, @ptrFromInt(self.va))[0..image.len];
        @memcpy(dst, image);
        return true;
    }

    /// The staged bytes (for a loader that filled the stage itself).
    pub fn slice(self: *Stage, len: usize) []u8 {
        return @as([*]u8, @ptrFromInt(self.va))[0..len];
    }

    /// Content-addressed check: the staged image must hash to the name
    /// it was loaded under, and carry a MOSS header. Anything else is
    /// refused before it can run.
    pub fn verify(self: *Stage, len: usize, digest: []const u8) bool {
        if (len < @sizeOf(shared.UserImageHeader) or len > self.bytes) return false;
        const bytes = self.slice(len);
        const hdr: *align(1) const shared.UserImageHeader = @ptrCast(bytes.ptr);
        if (hdr.magic != shared.UserImageHeader.expected_magic) return false;
        const have = digestHex(bytes);
        return std.mem.eql(u8, &have, digest);
    }
};
