//! Selected-document authority. Editors receive document endpoints; directory
//! capabilities from the chooser or Files handoff remain inside the broker.
//! Buffer bytes [0..max_bytes] hold document data; name is at name_offset.
pub const max_bytes = 256 * 1024;
pub const name_offset = max_bytes;
pub const pages = 65;
/// A picture broker's documents are not text and are not held whole:
/// the recipient reads one in pieces (`read_at`, at most `max_bytes`
/// each, into the same buffer), up to this much in all.
pub const max_picture_bytes = 48 << 20;
pub const Req = union(enum(u64)) {
    register: void,
    attach_buf: void,
    open: void,
    /// Read the already selected document without another chooser.
    load: void,
    /// Sender buffer name_offset holds one basename; cap is a fresh parent view.
    offer: struct { path_len: u64 },
    /// Commit only after the recipient has been launched successfully.
    enqueue: struct { ticket: u64 },
    cancel_offer: struct { ticket: u64 },
    /// Exported receiver capability only; transfers a selected-document channel.
    take: void,
    /// A picture broker's document only: up to `max` bytes of the
    /// selected file from `off`, into the buffer's data area. The reply
    /// is `bytes`; a text broker refuses it, as a picture broker
    /// refuses `load`, `open` and the saves.
    read_at: struct { off: u64, max: u64 },
    save: struct { len: u64 },
    save_as: struct { len: u64 },
    /// Add `len` bytes (in the buffer's data area, UTF-8 text, or any
    /// bytes for a staged save begun as `bytes`) to the end
    /// of the document this client saved last: how a document larger
    /// than one buffer is saved, its first part with `save_as` (the
    /// dialog) and the rest a part at a time, never held whole. `last`
    /// non-zero has the filesystem commit after it. The parts after the
    /// first are not one replacement: a stop in the middle leaves the
    /// file with the parts written so far.
    append: struct { len: u64, last: u64 },
    /// Chooser only (the badge the broker minted for it in `hello`): wait
    /// for a dialog job. The reply is `job` once an application asks to
    /// open or save; the broker parks this call meanwhile.
    chooser_ready: void,
    /// Chooser only: the user chose a path (path_len bytes at name_offset
    /// in the chooser's buffer) or cancelled (path_len 0). The reply is
    /// the next job, as for chooser_ready.
    chooser_done: struct { path_len: u64 },
    /// Save As for a document that arrives in parts and must not be
    /// seen half-written (a download): the dialog, as for `save_as`,
    /// offering the basename of `name_len` bytes at name_offset (a name
    /// that is not a plain basename is not offered); the reply is `document`
    /// (length 0, the chosen name) or `cancelled`. Nothing is written
    /// under the chosen name yet: the broker makes an empty staging
    /// file beside it, the parts go there with `append`, and the last
    /// one (`last` non-zero) renames it over the name. A failed part
    /// removes the staging file, as do `abandon` and the client's end;
    /// the file under the name, if there was one, is untouched until
    /// the commit. No reach beyond `save_as`: the one name the user
    /// chose, and a sibling the broker names itself.
    ///
    /// `kind` is a `SaveKind`: `text` parts are checked as every
    /// document is (UTF-8, no NUL), `bytes` parts are written as they
    /// come (a download is the server's bytes, whatever they are). The
    /// kind is the calling program's choice, made in its code: it
    /// widens nothing, since the reach is the same one name, and a
    /// file saved as bytes is still refused as a document by `load`,
    /// `open` and an offer unless it is text.
    begin_as: struct { name_len: u64, kind: u64 },
    /// The staged save this client began is not wanted: its staging
    /// file goes. `ok` whether or not one was there.
    abandon: void,
};
/// What a staged save's parts are (`begin_as`).
pub const SaveKind = enum(u64) { text = 0, bytes = 1 };
pub const Resp = union(enum(u64)) {
    registered: void,
    offered: struct { ticket: u64 },
    selected: void,
    empty: void,
    ok: void,
    cancelled: void,
    document: struct { len: u64, name_len: u64, read_only: u64 },
    failed: struct { code: u64 },
    /// A dialog job for the chooser: saving or opening, with the initial
    /// name (name_len bytes at name_offset in the chooser's buffer).
    job: struct { saving: u64, name_len: u64 },
    /// `len` bytes of the file are in the data area; `total` is its
    /// size; its name (name_len bytes) is at name_offset.
    bytes: struct { len: u64, total: u64, name_len: u64 },
};

/// The broker's one call on the chooser, right after init started it: the
/// cap is the broker endpoint minted for the chooser alone. Everything
/// after that the chooser initiates, so the broker never blocks on it.
pub const ChooserReq = union(enum(u64)) {
    hello: void,
};
pub const ChooserResp = union(enum(u64)) {
    ok: void,
    refused: void,
};
pub const Error = enum(u64) {
    unavailable = 1,
    bad_path,
    not_found,
    read_only,
    no_space,
    not_text,
    too_large,
    not_file,
    busy,
    commit_uncertain,
    not_picture,
};
