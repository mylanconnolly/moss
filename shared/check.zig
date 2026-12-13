//! The msh checker's protocol (`user/mshcheck.zig`, reached as the
//! `check` give). The Editor hands it a copy of a document's text and
//! gets back what is wrong with it, by byte position, or what could be
//! written at a place in it (completion); the checker holds nothing of
//! the Editor's but that copy, so a fault while reading it ends the
//! checker's domain and never the one holding the unsaved text.
//!
//! As with the clipboard, a client `register`s for a badged channel and
//! attaches its own buffer (`buf_pages`): the text goes at its start, and
//! the answer's records at `records_at`. One request at a time: the
//! buffer is the request's until its answer comes back.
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

/// At most this many candidates come back from one completion: every
/// command and keyword fits, with the names in scope and the programs.
pub const max_candidates: usize = 512;
/// A candidate's name and line are cut to these, on a character's edge
/// (every command's name is shorter; the longest summary is 87 bytes).
pub const label_bytes: usize = 32;
pub const doc_bytes: usize = 90;

/// One completion candidate (`lib/complete.zig`'s `Candidate`).
pub const Candidate = extern struct {
    label: [label_bytes]u8,
    doc: [doc_bytes]u8,
    label_len: u8,
    doc_len: u8,
    /// `complete.Kind`.
    kind: u8,
    /// A command's family (`complete.index.families`), or 0xff.
    family: u8,
    _pad: [2]u8 = .{ 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(Candidate) == 128);
}

pub const records_at: usize = text_max;
const answer_bytes: usize = @max(max_records * @sizeOf(Record), max_candidates * @sizeOf(Candidate));
pub const buf_pages: u64 = (text_max + answer_bytes + 4095) / 4096;

/// The language a text is checked as: msh, or a unit file (msh data
/// that init reads, checked and completed against shared/units.zig as
/// well). Which one a document is, is the Editor's to say, from the
/// document's path (`units.isUnitPath`); the checker never guesses from
/// the text. A session's unit file is told apart (`session_unit`): a
/// session's init refuses what the system's grants.
pub const Language = enum(u64) {
    msh = 1,
    unit = 2,
    session_unit = 3,

    pub fn isUnit(l: Language) bool {
        return l == .unit or l == .session_unit;
    }
};

pub const Req = union(enum(u64)) {
    /// -> registered (+ a channel badged for this client).
    register: void,
    /// + a shm cap of `buf_pages` pages: this client's buffer.
    attach_buf: void,
    /// Check buf[0..len] as `lang`. -> checked.
    check: struct { len: u64, lang: u64 },
    /// What could be written at byte `cursor` of buf[0..len] as `lang`.
    /// -> completed.
    complete: struct { len: u64, cursor: u64, lang: u64 },
};

pub const Resp = union(enum(u64)) {
    ok: void,
    registered: void,
    /// `count` records at `records_at`; `more` is set when the check
    /// found more than fit.
    checked: struct { count: u64, more: u64 },
    /// `count` candidates at `records_at`, best first. `total` is how
    /// many matched, with the context (`complete.Context`) above bit 56
    /// (`packTotal`); `span` is the bytes a chosen one replaces: its
    /// start, and its end above bit 32.
    completed: struct { count: u64, total: u64, span: u64 },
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

/// `completed.total`'s two halves.
pub fn packTotal(total: u64, context: u8) u64 {
    return (total & 0x00ff_ffff_ffff_ffff) | (@as(u64, context) << 56);
}
pub fn totalOf(word: u64) u64 {
    return word & 0x00ff_ffff_ffff_ffff;
}
pub fn contextOf(word: u64) u8 {
    return @intCast(word >> 56);
}

/// `s` cut to at most `max` bytes, on a UTF-8 character's edge.
pub fn cut(s: []const u8, max: usize) []const u8 {
    var m = @min(s.len, max);
    while (m > 0 and m < s.len and s[m] & 0xc0 == 0x80) m -= 1;
    return s[0..m];
}
