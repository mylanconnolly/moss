//! The msh checker's protocol (`user/mshcheck.zig`, reached as the
//! `check` give). The Editor hands it a copy of a document's text and
//! gets back what is wrong with it, by byte position; the checker holds
//! nothing of the Editor's but that copy, so a fault while parsing ends
//! the checker's domain and never the one holding the unsaved text.
//!
//! As with the clipboard, a client `register`s for a badged channel and
//! attaches its own buffer (`buf_pages`): the text goes at its start, and
//! the answer's records at `records_at`.
const std = @import("std");

/// The largest text checked: the Editor's largest document.
pub const text_max: usize = 256 * 1024;
/// At most this many problems come back (`mshl.max_problems`).
pub const max_records: usize = 64;
/// A message is cut to this many bytes, on a character's edge.
pub const msg_bytes: usize = 118;

/// One problem: bytes `start..end` of the text, how bad, and why.
pub const Record = extern struct {
    start: u32,
    end: u32,
    /// 0 an error, 1 a warning (`mshl.Severity`).
    severity: u8,
    len: u8,
    msg: [msg_bytes]u8,
};

comptime {
    std.debug.assert(@sizeOf(Record) == 128);
}

pub const records_at: usize = text_max;
pub const buf_pages: u64 = (text_max + max_records * @sizeOf(Record) + 4095) / 4096;

/// The language a text is checked as. Only msh so far.
pub const Language = enum(u64) { msh = 1 };

pub const Req = union(enum(u64)) {
    /// -> registered (+ a channel badged for this client).
    register: void,
    /// + a shm cap of `buf_pages` pages: this client's buffer.
    attach_buf: void,
    /// Check buf[0..len] as `lang`. -> checked.
    check: struct { len: u64, lang: u64 },
};

pub const Resp = union(enum(u64)) {
    ok: void,
    registered: void,
    /// `count` records at `records_at`; `more` is set when the check
    /// found more than fit.
    checked: struct { count: u64, more: u64 },
    failed: struct { code: u64 },
};

pub const Error = enum(u64) {
    bad_request = 1,
    no_buffer = 2,
    too_large = 3,
    /// The text needs more memory to read than the checker has: it is
    /// not known to be sound, and not known to be broken.
    out_of_memory = 4,
    no_badge = 5,
    full = 6,
    unknown_language = 7,
};
