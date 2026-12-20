//! The web's seam: the protocol between a page domain (`webpage`, the
//! one place untrusted content runs) and its host — the program that
//! spawned it, which is also its fetch broker. A page holds exactly one
//! capability, a badged calling end to its host, so every message here
//! is the page's call and the host's reply: the page asks for its
//! buffers, asks for the next command, opens and reads resources by
//! URL, and reports events. A host never calls a page; it answers, and
//! parks a `next` until it has a command. Pixels are the boundary: the
//! page paints into the buffer the host granted and reports the rect
//! it changed; what the host does with those pixels is the host's.
//!
//! Wire rules as everywhere in shared/: a message is a tag and up to
//! three words; text and bytes ride in the page's data buffer, named by
//! offset and length.
const std = @import("std");

/// The spawn argument that tells `webpage` to serve a host on its
/// channel (no boot handshake: the channel and what arrives on it are
/// its whole world).
pub const page_arg: u64 = 7;

/// The data buffer's size: URLs, resource chunks and document dumps
/// pass through it, so a chunk is at most this.
pub const data_pages: u64 = 64;

/// The largest resource a host serves a page, and the largest document
/// a page keeps: past it a page is refused, or dies of its own arena.
pub const max_resource: u64 = 24 << 20;

/// `open`'s flag for a navigation: the page reads the type before the
/// body and leaves a body that is not a document unread (it reports a
/// download, which the window fetches on its own terms). So a length
/// past `max_resource` refuses such an open only for a document
/// (`isDocumentType`); a large file is still offered as a download.
pub const open_look: u64 = 1 << 1;

/// `open`'s flag for a picture: the broker asks for the image types the
/// engine decodes and not for a document. An image host that sees a
/// request willing to take HTML sends its viewer page instead of the
/// file (a post's picture came back as a redirect to a page, 2026-12-17).
pub const open_image: u64 = 1 << 2;

/// A type a page shows as a document (HTML, XHTML, any text, or none
/// said): what a navigation reads; anything else is a download. The
/// page and its broker decide by this one rule.
pub fn isDocumentType(ct: []const u8) bool {
    const mime = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, ct, ';')) |i| ct[0..i] else ct, " ");
    return mime.len == 0 or std.ascii.eqlIgnoreCase(mime, "text/html") or std.ascii.eqlIgnoreCase(mime, "application/xhtml+xml") or std.ascii.startsWithIgnoreCase(mime, "text/");
}

test "a navigation reads a document and offers anything else" {
    try std.testing.expect(isDocumentType(""));
    try std.testing.expect(isDocumentType("text/html; charset=utf-8"));
    try std.testing.expect(isDocumentType("Text/Plain"));
    try std.testing.expect(isDocumentType("application/xhtml+xml"));
    try std.testing.expect(!isDocumentType("application/octet-stream"));
    try std.testing.expect(!isDocumentType("application/zip"));
    try std.testing.expect(!isDocumentType("image/png"));
}

pub const PageReq = union(enum(u64)) {
    /// The page's data buffer: the reply carries the shm cap.
    attach_data: void,
    /// The viewport's pixel buffer (XRGB, `w` × `h`); the reply carries
    /// the cap, or `none` for a host that wants no pixels.
    attach_pixels: void,
    /// The viewport's second pixel buffer, the same size: the page paints
    /// into one while the window shows the other, and each `commit` names
    /// the one to show. `none` from a host with one buffer to give; the
    /// page then paints in place.
    attach_back: void,
    /// The fonts the page may rasterize: a buffer of font files (see
    /// `FontPack`), or `none` when the host has none to give.
    attach_fonts: void,
    /// The next command; the host parks the call until it has one.
    next: void,
    /// Open the resource at data[off..off+len] (an absolute URL).
    /// `flags`: bit 0 = POST, with a body of `(flags >> 8) & 0xffffff`
    /// bytes following the URL in the data buffer (form-urlencoded);
    /// bits 32..47 = the length of the page's origin following the body,
    /// for a script's cross-origin request: the broker sends `Origin`
    /// and admits the answer only if `Access-Control-Allow-Origin` does.
    /// Bit 1 (`open_look`): a navigation's look, see there.
    open: struct { off: u64, len: u64, flags: u64 },
    /// Per-origin storage (`localStorage`), kept by the host under a
    /// quota: `op` is a `StorageOp`; the key is data[0..key_len], the
    /// value data[key_len..key_len+value_len]; for `key_at`, `key_len`
    /// is the index. The origin is the page's, as the host knows it.
    storage: struct { op: u64, key_len: u64, value_len: u64 },
    /// The next chunk of the open resource, at most `max` bytes, into
    /// data[0..].
    read: struct { max: u64 },
    /// Drop the open resource.
    cancel: void,
    /// Something happened; `kind` is an `Event`, text (when the event
    /// carries one) at data[0..a].
    event: struct { kind: u64, a: u64, b: u64 },
    /// A script's face (`lib/script`'s `Face`, by its number), the first
    /// time the page's text needs it: `fonts` with the cap of a buffer
    /// holding the one file (`len` bytes, the host's own copy, mapped by
    /// every page of the host that asks), or `none`.
    attach_face: struct { face: u64 },
    /// A named family's face (`lib/web/families`' `Face`, by its index:
    /// Arimo Bold for `font: bold 16px Arial`), the first time a style
    /// asks for it: `fonts` with the cap of a buffer holding the file, as
    /// `attach_face`, or `none`.
    attach_family: struct { face: u64 },
    /// The next command if one is queued, else `none` at once: a page
    /// with work of its own (a load's deferred scripts, timers due,
    /// pictures) looks for input between its tasks without waiting.
    poll: void,
    /// The atlas the page paints its pinned layers into (fixed boxes,
    /// stuck sticky ones: `Event.layers`), with at least `rows` rows in
    /// each of its two halves (one a pixel buffer, by the buffer's index)
    /// as far as `layerRows` gives: segment `seg` of it, `pixels` with `h`
    /// the rows a half in all and `over` a segment's (`layerSegRows`; the
    /// last may have fewer), or `none`. An ask for more rows than the
    /// atlas has makes it again (the page maps every segment anew).
    attach_layers: struct { rows: u64, seg: u64 },
    /// Start a request and go on without waiting for it: the URL, body
    /// and origin as `open` lays them out (a script's own headers after
    /// them: `fetchHeadersLen`), `flags` as `open`'s plus a
    /// `netqueue.Priority` in bits 48..50 and `fetch_detached` (bit 51).
    /// Reply `started` with the request's id; `refused` with `busy` when
    /// the page has as many at the host as it may (it keeps the rest and
    /// starts them as these end), or with why; `none` from a host that
    /// serves no request this way (a relay, an exit's client, a host's
    /// own addresses: the page opens and reads as before). What comes of
    /// it is news the page hears in answer to `poll` or `next`
    /// (`HostResp.fetches`) and takes with `fetch_take`.
    fetch_start: struct { off: u64, len: u64, flags: u64 },
    /// What request `id` has that the page has not taken: its head the
    /// first time (the final URL, then the content type), then up to `max`
    /// body bytes after it in data[0..], and whether it is over. `wait` =
    /// 1: park the call until there is something (a script that must have
    /// the answer now: a synchronous XMLHttpRequest, a script element
    /// whose turn it is). Reply `taken`.
    fetch_take: struct { id: u64, max: u64, wait: u64 },
    /// The page is done with request `id` (an abort, a response dropped
    /// unread, a navigation): the host closes its connection and forgets
    /// it. `keep` = 1: the request goes on to its end at the host, the
    /// answer thrown away there (a `keepalive` fetch past a navigation).
    fetch_drop: struct { id: u64, keep: u64 },
};

/// `fetch_start`'s flag: nobody will take the answer (a beacon, a
/// `keepalive` request the page let go): the host reads it to its end
/// and keeps none of it.
pub const fetch_detached: u64 = 1 << 51;

pub fn fetchPriority(flags: u64) u3 {
    return @truncate(flags >> 48);
}

/// `fetch_start`'s bits 52..63: the length of a script's own request
/// headers ("name: value" lines, CRLF between), after the origin in the
/// data buffer. The host keeps only what a page may set.
pub fn fetchHeadersLen(flags: u64) u12 {
    return @truncate(flags >> 52);
}

/// `HostResp.taken`'s `info`: the head's lengths when it rides in this
/// answer, how the request stands, why it failed, how long it waited in
/// the host's queue before going on the wire.
pub const Taken = struct {
    head: bool = false,
    url_len: u16 = 0,
    type_len: u12 = 0,
    end: End = .more,
    /// For `failed`: a `RefuseCode`.
    code: u8 = 0,
    /// The final URL is not the one asked for (a redirect led there).
    redirected: bool = false,
    queued_ms: u16 = 0,

    pub const End = enum(u2) { more = 0, done = 1, failed = 2 };

    pub fn pack(t: Taken) u64 {
        return @as(u64, t.url_len) | (@as(u64, t.type_len) << 16) | (@as(u64, @intFromEnum(t.end)) << 28) | (@as(u64, @intFromBool(t.head)) << 30) | (@as(u64, @intFromBool(t.redirected)) << 31) | (@as(u64, t.code) << 32) | (@as(u64, t.queued_ms) << 48);
    }

    pub fn unpack(v: u64) Taken {
        return .{ .url_len = @truncate(v), .type_len = @truncate(v >> 16), .end = std.enums.fromInt(End, @as(u2, @truncate(v >> 28))) orelse .failed, .head = (v >> 30) & 1 != 0, .redirected = (v >> 31) & 1 != 0, .code = @truncate(v >> 32), .queued_ms = @truncate(v >> 48) };
    }
};

pub fn takenStatus(status: u64) u16 {
    return @truncate(status);
}
pub fn takenHeadersLen(status: u64) usize {
    return @intCast((status >> 16) & 0xffff);
}
/// With the end: how long (ms, at most 65535) the host had had it when
/// the page took it.
pub fn takenHeldMs(status: u64) u64 {
    return (status >> 48) & 0xffff;
}

test "a take's word packs and unpacks" {
    const t: Taken = .{ .head = true, .url_len = 4000, .type_len = 300, .end = .failed, .code = 9, .redirected = true, .queued_ms = 1234 };
    try std.testing.expectEqual(t, Taken.unpack(t.pack()));
    try std.testing.expectEqual(@as(u3, 5), fetchPriority(@as(u64, 5) << 48 | fetch_detached | 1));
}

pub const HostResp = union(enum(u64)) {
    ok: void,
    none: void,
    data_buf: struct { pages: u64 },
    /// A viewport `w` × `h`; the buffer is `over` rows taller above and
    /// below it (`w` × (`h` + 2 × `over`), the viewport `over` rows down):
    /// the tile an asynchronous scroll shows (`Event.tile`).
    pixels: struct { w: u64, h: u64, over: u64 = 0 },
    fonts: struct { len: u64 },
    /// The resource is open: its status, and at data[0..] the final URL
    /// (after redirects) then the content type, by length.
    opened: struct { status: u64, url_len: u64, type_len: u64 },
    refused: struct { code: u64 },
    /// `len` bytes at data[0..]; `done` is a `ChunkEnd`.
    chunk: struct { len: u64, done: u64 },
    /// A count (a storage's length).
    count: struct { n: u64 },
    /// `len` bytes at data[0..]: a storage value or key.
    text: struct { len: u64 },
    // Commands, in answer to `next`.
    /// Navigate to the URL at data[off..off+len].
    load: struct { off: u64, len: u64 },
    /// Time passed (the `wake` the page asked for): run what is due.
    tick: void,
    /// Whether the pages loaded from now on run their scripts (`on` = 1).
    scripts: struct { on: u64 },
    /// Scroll by `dy` document pixels (an i64). `serial` names it (the
    /// page acknowledges the last it took in its `tile`); `shown` = 1:
    /// the window moved the page's tile already (an asynchronous scroll),
    /// so the page's `wheel` listeners hear it and cannot cancel it.
    scroll: struct { dy: u64, serial: u64 = 0, shown: u64 = 0 },
    /// The pointer: `kind` is a `PointerKind`, at viewport (x, y).
    pointer: struct { kind: u64, x: u64, y: u64 },
    /// A key: `code` its legacy byte (an action, a control code,
    /// printable ASCII; 0 for a character beyond ASCII), `ch` the
    /// character it types (a code point; 0 when it types none), and
    /// `word` the whole key event word (`shared.keyboard.Event`: its
    /// physical key, modifiers and phase; 0 from a window that has
    /// none). A word with `code` and `ch` 0 is a key that types nothing
    /// (a release, a modifier alone, a dead key pending): the page's
    /// keyup and its lone modifiers.
    key: struct { code: u64, ch: u64, word: u64 = 0 },
    /// Write the document out into the data buffer (`what` is a `Dump`);
    /// the page answers with a `dumped` event.
    /// `what` is a `Dump`; for `selected`, the selector is data[0..len].
    dump: struct { what: u64, len: u64 },
    /// The viewport is now `w` × `h`: the page asks `attach_pixels`
    /// again for the new buffer (0 × 0 = hidden: no buffer, no paint;
    /// the document stays) and lays out afresh.
    resize: struct { w: u64, h: u64 },
    /// Find the text at data[0..len] (empty clears): highlights every
    /// match, scrolls to the `index`th, and answers with `found`.
    find: struct { len: u64, index: u64 },
    /// Insert the text at data[0..len] into the focused field: the
    /// session's clipboard, which the page never sees itself — a paste
    /// is the window's grant, like a download is the host's.
    paste: struct { len: u64 },
    /// Text zoom, in percent of the page's own sizes.
    zoom: struct { percent: u64 },
    /// Nothing has happened for a while: a good time for the work that
    /// can wait (pictures near the viewport).
    idle: void,
    /// The session's appearance: `flags` bit 0 = dark, bit 1 = high
    /// contrast (the page's `prefers-color-scheme` and forced colours).
    theme: struct { flags: u64 },
    stop: void,
    /// Back or Forward over the document's own entries: a step of
    /// `delta` (an i64) within them fires `popstate` and loads nothing;
    /// the page answers with a `url` event (`UrlKind.traverse`), or with
    /// none when it has no entry there.
    traverse: struct { delta: u64 },
    /// `fetch_start`'s answer: the request's id.
    started: struct { id: u64 },
    /// `fetch_take`'s answer: `len` body bytes at data[0..] (after the
    /// head's URL, type and headers when `info` says the head rides
    /// here), `info` a packed `Taken`, `status` the HTTP status in its
    /// low 16 bits with the head and the headers' length above
    /// (`takenStatus`, `takenHeadersLen`): the answer's headers the
    /// host lets the script read, "name: value" lines.
    taken: struct { len: u64, info: u64, status: u64 },
    /// In answer to `poll` or `next` when no command waits: the page's
    /// requests with news (a head, bytes, their end) by slot, bit `id &
    /// 0xff`: the page takes each with `fetch_take`.
    fetches: struct { mask: u64 },
    /// A `storage` event for the page's window (HTML §12.2.4): another
    /// document of the origin changed its `localStorage`. data[0..]
    /// holds the other document's URL, the key, the old value and the
    /// new one, by these lengths (`urlkey`: the URL's in its low 32
    /// bits, the key's above; `values`: the old value's low, the new
    /// one's high); `flags` bit 0: the key is null (a `clear`), bit 1:
    /// the old value is null, bit 2: the new one is.
    storage_event: struct { urlkey: u64, values: u64, flags: u64 },
};

pub const Event = enum(u64) {
    /// The document's title, as text.
    title = 1,
    /// The document's URL (the final one), as text; `b` is a `UrlKind`
    /// in its low byte and the page's index in its own entries above.
    url = 2,
    /// `a` is a `LoadState`; for `failed`, `b` is a `RefuseCode` or an
    /// HTTP status.
    load = 3,
    /// The pixels changed in the rect (x, y) = unpack(a), (w, h) = unpack(b).
    /// A page commits its whole viewport, and its `x` is the buffer the
    /// frame is in (0 the first, 1 the `attach_back` one): the window
    /// shows that one and the page paints the next frame into the other.
    commit = 4,
    /// The pointer is over a link whose URL is the text (empty = none).
    hover = 5,
    /// The dump is in data[0..a]; `b` = 1 when it was cut to fit.
    dumped = 6,
    /// The document's laid-out height in pixels (`a`) — what a host may
    /// scroll through.
    extent = 7,
    /// The resource opened is not a document: its URL is data[0..a] and
    /// its type data[a..a+b]; the page left it unread for the host to
    /// save (a download is the host's grant, never the page's write).
    download = 8,
    /// A find: `a` matches, the `b`th shown (0-based; a = 0 for none).
    found = 9,
    /// The text selected by a drag, data[0..a]; `b` = 1 when it is a
    /// field's selection copied or cut with the keyboard, for the
    /// clipboard now (the page holds no clipboard).
    selection = 10,
    /// The focused element changed: its kind name is data[0..a] (empty
    /// for none); `b` packs its viewport rect as (x, y) in the high and
    /// (w, h) in the low word, each pair 16 bits.
    focus = 11,
    /// More of the work that waits for quiet remains (pictures near the
    /// viewport past one idle's budget): another `idle` is welcome.
    want_idle = 12,
    /// The page's scripts have a timer or an animation frame due in `a`
    /// ms (0 = now): a `tick` then, please. The page cannot wait on a
    /// clock and its host at once, so the host keeps the clock.
    wake = 13,
    /// The page is about to end, and why, in data[0..a] (a panic, out
    /// of memory): its last word, for the window to show where the page
    /// was. A page that dies without one (a fault) is said to have
    /// stopped without a word.
    ended = 14,
    /// The tile of the frame the next `commit` shows (or, `b` bit 63 set,
    /// of the frame shown now): `a` = the viewport's scroll offset
    /// (document pixels, bits 0-39) and the serial of the last `scroll`
    /// the page took (bits 40-63); `b` = how many rows above the viewport
    /// (bits 48-62) and below it (bits 32-47) hold the document as it is,
    /// and the page's ground, 0xRRGGBB (bits 0-23), which the window
    /// shows past them. See `packTile`.
    tile = 15,
    /// What the window must know to scroll without the page: data[0..a]
    /// holds `a / 16` scroll containers (`packScroller`: a wheel over one
    /// is the page's), and `b` bit 0 says a `wheel` listener that is not
    /// passive may cancel a scroll (the window asks the page first), bit
    /// 1 that a key listener may take a key (the window leaves the keys
    /// to the page).
    scrolling = 16,
    /// The frame's pinned layers (`b` bits 0-7 a `PinnedState`, bit 63
    /// set: of the frame shown, at once; else of the next commit's):
    /// data[0..a] holds `a / layer_bytes` records (`packLayer`), painted
    /// into the atlas half of the frame's buffer. The window composes the
    /// tile under them when it moves it, and holds them still.
    layers = 17,
};

/// A pinned layer on the wire (`Event.layers`): where it is on the
/// frame's viewport, the window offsets it holds still over, and whether
/// it is held as it was painted (a backdrop filter).
/// `in_place`: its pixels are the frame's own where they are (opaque);
/// `under_h`: the rows of what is under it kept in the atlas.
pub const WireLayer = struct { x: i32, y: i32, w: u32, h: u32, lo: f64, hi: f64, in_place: bool, under_h: u32 };
pub const layer_bytes = 40;

pub fn packLayer(l: WireLayer, out: *[layer_bytes]u8) void {
    std.mem.writeInt(i32, out[0..4], l.x, .little);
    std.mem.writeInt(i32, out[4..8], l.y, .little);
    std.mem.writeInt(u32, out[8..12], l.w, .little);
    std.mem.writeInt(u32, out[12..16], l.h, .little);
    std.mem.writeInt(u64, out[16..24], @bitCast(l.lo), .little);
    std.mem.writeInt(u64, out[24..32], @bitCast(l.hi), .little);
    std.mem.writeInt(u64, out[32..40], @as(u64, @intFromBool(l.in_place)) | (@as(u64, l.under_h) << 1), .little);
}

pub fn unpackLayer(in: *const [layer_bytes]u8) WireLayer {
    return .{ .x = std.mem.readInt(i32, in[0..4], .little), .y = std.mem.readInt(i32, in[4..8], .little), .w = std.mem.readInt(u32, in[8..12], .little), .h = std.mem.readInt(u32, in[12..16], .little), .lo = @bitCast(std.mem.readInt(u64, in[16..24], .little)), .hi = @bitCast(std.mem.readInt(u64, in[24..32], .little)), .in_place = std.mem.readInt(u64, in[32..40], .little) & 1 != 0, .under_h = @truncate(std.mem.readInt(u64, in[32..40], .little) >> 1) };
}

/// A page's layer atlas is made of segments, each one shared buffer
/// holding that segment of both halves; a half has at most this many.
pub const layer_segs_max = 4;
/// A layer atlas's strips are this many rows (`web.scroll.strip_rows`).
pub const layer_strip_rows = 32;

/// The rows a half of one segment of a `w`-wide layer atlas: both halves
/// within one shared buffer (`display.shm_buffer_pages`), a whole number
/// of strips: 576 at 1920 wide, 1152 at 1000.
pub fn layerSegRows(w: u32) u32 {
    if (w == 0) return 0;
    const fit = @import("display.zig").shm_buffer_pages * 4096 / (4 * @as(u64, w) * 2);
    return @intCast(fit / layer_strip_rows * layer_strip_rows);
}

/// The rows a half of a `w` x `h` page's layer atlas has when the page
/// asks for `want`: `want` in whole strips, at most two views (pinned
/// boxes as much as a view, translucent: their pixels and what is under
/// them) and `layer_segs_max` segments — 1,792 rows at 1920x902, in four
/// segments, 27.5 MB for both halves; what a page's pinned boxes need, it
/// asks (a header alone, one strip: 0.5 MB). Until 2026-12-20 every
/// atlas was one buffer, 600 rows a half at 1920 wide, and a translucent
/// sidebar beside a header did not fit.
pub fn layerRows(w: u32, h: u32, want: u64) u32 {
    if (w == 0 or h == 0) return 0;
    const most = @min(2 * @as(u64, h), @as(u64, layer_segs_max) * layerSegRows(w)) / layer_strip_rows * layer_strip_rows;
    const strips = (want + layer_strip_rows - 1) / layer_strip_rows;
    return @intCast(@min(most, strips * layer_strip_rows));
}

/// The rows a half of segment `k` of an atlas of `rows` a half.
pub fn layerSegRowsOf(w: u32, rows: u32, k: usize) u32 {
    const sr = layerSegRows(w);
    if (sr == 0) return 0;
    const start = @as(u64, sr) * k;
    if (start >= rows) return 0;
    return @intCast(@min(@as(u64, sr), rows - start));
}

/// How many segments an atlas of `rows` a half has.
pub fn layerSegs(w: u32, rows: u32) usize {
    const sr = layerSegRows(w);
    if (sr == 0) return 0;
    return (rows + sr - 1) / sr;
}

test "a layer packs and unpacks; an atlas's segments each fit one shared buffer" {
    const l: WireLayer = .{ .x = 3, .y = -40, .w = 1920, .h = 64, .lo = 150, .hi = 654.5, .in_place = true, .under_h = 149 };
    var b: [layer_bytes]u8 = undefined;
    packLayer(l, &b);
    try std.testing.expectEqual(l, unpackLayer(&b));
    try std.testing.expectEqual(@as(u32, 576), layerSegRows(1920));
    try std.testing.expectEqual(@as(u32, 1792), layerRows(1920, 902, 1_000_000));
    try std.testing.expectEqual(@as(u32, 32), layerRows(1920, 902, 20));
    try std.testing.expectEqual(@as(u32, 1024), layerRows(1000, 520, 1_000_000));
    for ([_][2]u32{ .{ 1920, 1200 }, .{ 1920, 902 }, .{ 1000, 520 }, .{ 640, 2000 }, .{ 3840, 2160 } }) |wh| {
        const rows = layerRows(wh[0], wh[1], 1 << 20);
        const n = layerSegs(wh[0], rows);
        try std.testing.expect(n <= layer_segs_max);
        var total: u64 = 0;
        for (0..n) |k| {
            const sr = layerSegRowsOf(wh[0], rows, k);
            total += sr;
            const pages = (@as(u64, wh[0]) * sr * 2 * 4 + 4095) / 4096;
            try std.testing.expect(pages <= @import("display.zig").shm_buffer_pages);
        }
        try std.testing.expectEqual(@as(u64, rows), total);
    }
}

/// Rows above and below a `w` x `h` viewport a page's tile may have:
/// half a view each way, at most `budget_px` pixels for both sides, and
/// never so many that one buffer passes what one shared object may be
/// (`display.shm_buffer_pages`): the sides take what the viewport
/// leaves under it, none when it leaves nothing. A maximized window's
/// 1920x902 leaf with 273 rows each way asked 2,715 pages of a bound of
/// 2,250, was refused in silence, and the page was never shown (the
/// board, 2026-12-18).
pub fn tileRows(w: u32, h: u32, budget_px: u64) u32 {
    if (w == 0 or h == 0) return 0;
    const fit_rows = @import("display.zig").shm_buffer_pages * 4096 / (4 * @as(u64, w));
    const spare = if (fit_rows > h) (fit_rows - h) / 2 else 0;
    return @intCast(@min(@min(h / 2, budget_px / (2 * @as(u64, w))), spare));
}

test "a tile's buffer fits one shared object" {
    const bound = @import("display.zig").shm_buffer_pages;
    for ([_][2]u32{ .{ 1920, 902 }, .{ 1920, 694 }, .{ 1920, 1080 }, .{ 1920, 1200 }, .{ 1000, 520 }, .{ 986, 472 }, .{ 1920, 658 }, .{ 640, 2000 } }) |wh| {
        const o = tileRows(wh[0], wh[1], 1 << 20);
        const pages = (@as(u64, wh[0]) * (wh[1] + 2 * @as(u64, o)) * 4 + 4095) / 4096;
        try std.testing.expect(pages <= bound);
    }
    try std.testing.expectEqual(@as(u32, 0), tileRows(1920, 1200, 1 << 20));
    try std.testing.expectEqual(@as(u32, 149), tileRows(1920, 902, 1 << 20));
    try std.testing.expectEqual(@as(u32, 236), tileRows(986, 472, 1 << 20));
}

pub const Tile = struct { y: u64, serial: u32, above: u32, below: u32, ground: u32, now: bool };

pub fn packTile(t: Tile) [2]u64 {
    return .{
        (t.y & 0xff_ffff_ffff) | (@as(u64, t.serial & 0xff_ffff) << 40),
        (@as(u64, @intFromBool(t.now)) << 63) | (@as(u64, @min(t.above, 0x7fff)) << 48) | (@as(u64, @min(t.below, 0xffff)) << 32) | (t.ground & 0xff_ffff),
    };
}

pub fn unpackTile(a: u64, b: u64) Tile {
    return .{ .y = a & 0xff_ffff_ffff, .serial = @intCast(a >> 40), .above = @intCast((b >> 48) & 0x7fff), .below = @intCast((b >> 32) & 0xffff), .ground = @intCast(b & 0xff_ffff), .now = (b >> 63) != 0 };
}

/// A scroll container, for `Event.scrolling`: its box in document
/// pixels (in the viewport's when `fixed`), two words.
pub const Scroller = struct { x: u32, y: u64, w: u32, h: u32, fixed: bool };

pub fn packScroller(s: Scroller) [2]u64 {
    return .{ (@as(u64, s.x & 0xffff) << 48) | (@as(u64, s.w & 0xffff) << 32) | s.h, (s.y & 0x7fff_ffff_ffff_ffff) | (@as(u64, @intFromBool(s.fixed)) << 63) };
}

pub fn unpackScroller(w0: u64, w1: u64) Scroller {
    return .{ .x = @intCast(w0 >> 48), .w = @intCast((w0 >> 32) & 0xffff), .h = @truncate(w0), .y = w1 & 0x7fff_ffff_ffff_ffff, .fixed = (w1 >> 63) != 0 };
}

test "a tile and a scroller pack and unpack" {
    const t: Tile = .{ .y = 123456789, .serial = 0xabcdef, .above = 451, .below = 300, .ground = 0x1b1c1d, .now = true };
    const w = packTile(t);
    try std.testing.expectEqual(t, unpackTile(w[0], w[1]));
    const s: Scroller = .{ .x = 20, .y = 98765, .w = 400, .h = 300, .fixed = true };
    const v = packScroller(s);
    try std.testing.expectEqual(s, unpackScroller(v[0], v[1]));
}

pub const ThemeFlags = struct {
    pub const dark: u64 = 1;
    pub const high_contrast: u64 = 2;
};

/// A rect packed into a word: x, y, w, h as 16 bits each.
pub fn packRect(x: u64, y: u64, w: u64, h: u64) u64 {
    return ((x & 0xffff) << 48) | ((y & 0xffff) << 32) | ((w & 0xffff) << 16) | (h & 0xffff);
}
pub fn unpackRect(v: u64) [4]u64 {
    return .{ (v >> 48) & 0xffff, (v >> 32) & 0xffff, (v >> 16) & 0xffff, v & 0xffff };
}

pub const LoadState = enum(u64) { loading = 0, done = 1, failed = 2 };

/// How a reported URL came: a document loaded (a redirect's final URL
/// with it), or a change within the document — an entry pushed (a
/// script's `pushState`, a fragment), the current one rewritten
/// (`replaceState`), a step through its entries (`history.back()`, the
/// host's `traverse`). Only `document` is a new page; none is a load.
pub const UrlKind = enum(u8) { document = 0, push = 1, replace = 2, traverse = 3 };

pub fn packUrlKind(kind: UrlKind, index: u64) u64 {
    return @as(u64, @intFromEnum(kind)) | (index << 8);
}

pub const PointerKind = enum(u64) { move = 0, down = 1, up = 2 };

/// What a dump carries: the whole document as markup, or only the
/// elements a selector matches (their outer markup, one after another)
/// — a host that wants one part of a big page pays for that part; or
/// the value of a script expression the host sends (`eval`: data[0..len]
/// is the source, the dump its completion value as text — a headless
/// render asking the page what its scripts concluded); or the focused
/// field's value (`field`: what the user typed there, which markup does
/// not carry — the `value` attribute is only the field's default).
pub const Dump = enum(u64) { html = 0, selected = 1, eval = 2, field = 3 };

pub const ChunkEnd = enum(u64) { more = 0, done = 1, failed = 2 };

/// Why a broker refused to open a URL.
pub const RefuseCode = enum(u64) {
    bad_url = 1,
    scheme = 2,
    resolve = 3,
    connect = 4,
    protocol = 5,
    too_large = 6,
    redirects = 7,
    busy = 8,
    policy = 9,
    memory = 10,
    /// A storage write past the origin's quota.
    quota = 11,
    /// A frame's navigation answered by a document that may not be
    /// shown there (`X-Frame-Options`, CSP `frame-ancestors`).
    framing = 12,
};

/// `PageReq.storage` operations. The origin is never the page's word:
/// the host names it from the document it served the page.
/// - `get`: `text` when the value fits the data buffer, else `count`
///   with its length, which the page then reads by `get_from` (the
///   offset in `value_len`, the key in data[0..key_len]).
/// - `set_more`: a piece of a value longer than the buffer (data[0..
///   value_len]), held by the host until the `set` that ends it; any
///   other operation drops what is held.
/// - `usage`: the origin's bytes of keys and values (`count`).
/// - `cookie_get`: the document's cookies as `document.cookie` reads
///   them (`text`); `cookie_set`: one assignment, data[0..value_len];
///   `cookie_enabled`: `count` 1 when cookies are kept at all.
pub const StorageOp = enum(u64) { get = 0, set = 1, remove = 2, clear = 3, key_at = 4, length = 5, set_more = 6, get_from = 7, usage = 8, cookie_get = 9, cookie_set = 10, cookie_enabled = 11 };

/// `PageReq.storage`'s `op` bit for the tab's `sessionStorage` rather
/// than the origin's `localStorage`.
pub const storage_session: u64 = 1 << 8;

/// `open` and `fetch_start`'s bit for a script's own request (fetch,
/// XMLHttpRequest): the host decides same-origin or CORS itself, from
/// the document it served the page, and applies the credentials mode
/// (`open_creds`); a subresource or a navigation goes without it.
pub const open_cors: u64 = 1 << 3;
/// Bits 4-5: the request's credentials mode (Fetch §2.2.5):
/// `creds_same_origin` (the default), `creds_omit`, `creds_include`.
pub const open_creds_shift: u6 = 4;
/// Bit 6: a script's request in `mode: "no-cors"` (Fetch §2.2.5), or a
/// beacon: a cross-origin answer is not held to CORS, and reaches the
/// page opaque (`taken_opaque`): no status, URL, headers or body.
pub const open_no_cors: u64 = 1 << 6;
/// `taken`'s `status` bit 32: the answer is opaque to the page (a
/// cross-origin no-cors one, Fetch §3.1.4's "opaque filtered response").
pub const taken_opaque: u64 = 1 << 32;
pub const creds_same_origin: u64 = 0;
pub const creds_omit: u64 = 1;
pub const creds_include: u64 = 2;

/// Frames (2026-12-19). A page's documents are numbered by the page:
/// 0 its own (the top-level document), 1..15 its frames' (a slot the
/// page reuses when a frame goes). The `off` word of `open` and
/// `fetch_start` (an offset below 2^32) carries in its high bits which
/// document a request is made for (`Req.doc`); the host answers for that
/// document only as it recorded it — the URL of the frame navigation it
/// opened itself — and never takes the page's word for an origin. A
/// frame's navigation is an `open` with `Req.frame_nav`: `target` the
/// slot it fills, `doc` its parent. `policy` is the request's referrer
/// policy (`web.framing.Policy`; 0 the default) and `dest` what a
/// subresource is for (`Sec-Fetch-Dest`).
pub const Req = packed struct(u32) {
    doc: u4 = 0,
    target: u4 = 0,
    policy: u3 = 0,
    dest: Dest = .empty,
    frame_nav: bool = false,
    _: u18 = 0,

    pub fn of(off: u64) Req {
        return @bitCast(@as(u32, @truncate(off >> 32)));
    }
    /// The offset word with `r` in its high half.
    pub fn put(r: Req, off: u64) u64 {
        return (off & 0xffff_ffff) | (@as(u64, @as(u32, @bitCast(r))) << 32);
    }
};
pub const Dest = enum(u2) { empty = 0, script = 1, style = 2, font = 3 };
pub const max_frames: usize = 16;
/// `storage`'s `op` bits 16..19: the document asking (as `Req.doc`).
pub const storage_frame_shift: u6 = 16;

/// The font buffer: `count` files, each a `[]u8` of `len` bytes, packed
/// as a header of little-endian u32s (count, then each length) and the
/// files in order. The first is the sans face, the second the mono.
pub const FontPack = struct {
    pub const max_files = 4;

    pub fn headerLen(count: usize) usize {
        return 4 * (1 + count);
    }

    /// Slice file `i` out of a pack, or null past the end.
    pub fn file(pack: []const u8, i: usize) ?[]const u8 {
        if (pack.len < 4) return null;
        const count = std.mem.readInt(u32, pack[0..4], .little);
        if (i >= count or count > max_files) return null;
        if (pack.len < headerLen(count)) return null;
        var off = headerLen(count);
        for (0..count) |k| {
            const len = std.mem.readInt(u32, pack[4 + 4 * k ..][0..4], .little);
            if (off + len > pack.len) return null;
            if (k == i) return pack[off .. off + len];
            off += len;
        }
        return null;
    }

    /// Start a pack for `count` files in `out`; the files follow in order
    /// via `put`. Returns the offset the first file goes at.
    pub fn begin(out: []u8, count: usize) ?usize {
        if (count > max_files or out.len < headerLen(count)) return null;
        std.mem.writeInt(u32, out[0..4], @intCast(count), .little);
        return headerLen(count);
    }

    pub fn put(out: []u8, i: usize, off: usize, bytes: []const u8) ?usize {
        if (off + bytes.len > out.len) return null;
        std.mem.writeInt(u32, out[4 + 4 * i ..][0..4], @intCast(bytes.len), .little);
        @memcpy(out[off .. off + bytes.len], bytes);
        return off + bytes.len;
    }
};

// ------------------------------------------------------------ the relay
//
// A page on another node (stage 12 of the browser arc). Node 2 runs a
// durable `webnode` service that hosts the page domain there, in the
// host code's relay mode; node 1's window dials it by name and drives
// it by polling: a `pump` call carries the commands and resource bytes
// the page is owed in the session buffer, and the reply carries what
// the page produced since — its events, its fetch and storage requests
// (the broker stays on node 1: a page on node 2 still holds nothing),
// and LZ4-packed rows of the viewport rect it repainted. Nothing parks:
// a remote call held longer than the fabric's timeout drops the peer
// link, so the relay answers at once and the window polls while a page
// is busy. Each side reads and writes the one 32 KB session buffer the
// fabric ships as a byte diff; both directions are *records* in it.

/// The service unit's name on the fabric (`dial NODE "webnode"`).
pub const relay_name = "webnode";

pub const RelayReq = union(enum(u64)) {
    /// Spawn a page here with a `w` × `h` viewport; the call carries the
    /// session buffer cap (the fabric makes its twin). Reply `page`.
    hello: struct { w: u64, h: u64, flags: u64 },
    /// data[0..len] holds host→relay records; the reply's data holds
    /// relay→host records. `key` is the page's key from `page`.
    pump: struct { page: u64, len: u64, key: u64 },
    /// Destroy the page.
    bye: struct { page: u64, key: u64 },
};

pub const RelayResp = union(enum(u64)) {
    page: struct { id: u64, key: u64 },
    /// `len` bytes of records at data[0..]; `more` = 1 when the relay
    /// has more to send than fit (poll again at once).
    out: struct { len: u64, more: u64 },
    refused: struct { code: u64 },
};

/// Why a relay refused: no page slot, no memory, an unknown page.
pub const RelayRefuse = enum(u64) { full = 1, memory = 2, unknown = 3, spawn = 4 };

/// A record in the session buffer: a tag, a u16 length, the payload.
pub const Rec = enum(u8) {
    // host → relay: the commands (as `HostResp` answers `next`)
    load = 1, // url
    scroll = 2, // i64
    pointer = 3, // kind u8, x u16, y u16
    key = 4, // code u32, ch u32, word u64
    dump = 5, // what u8, selector
    resize = 6, // w u16, h u16
    find = 7, // index u32, text
    zoom = 8, // percent u16
    theme = 9, // flags u64
    idle = 10,
    tick = 11,
    scripts = 12, // on u8
    stop = 13,
    paste = 14, // text
    traverse = 15, // delta i64
    // host → relay: the broker's answers to the page's requests
    opened = 20, // status u16, url_len u16, url, content type
    refused = 21, // code u8
    chunk = 22, // done u8, bytes
    s_ok = 23,
    s_none = 24,
    s_count = 25, // n u32
    s_text = 26, // bytes
    s_refused = 27, // code u8
    // relay → host: what the page did
    event = 40, // kind u8, a u64, b u64, text
    pixels = 41, // x u16, y u16, w u16, rows u16, raw_len u32, lz4 (or raw when raw_len == payload)
    open = 42, // flags u64, url_len u16, body_len u16, url, body, origin
    read = 43, // max u32
    cancel = 44,
    storage = 45, // op u8, key_len u16, key, value
    dump_part = 46, // off u32, bytes (a dump's text, into the host's buffer)
};

pub const rec_head = 3;

/// Append records to a buffer; `fail` is set when one did not fit (the
/// caller sends what fit and tries again).
pub const RecWriter = struct {
    buf: []u8,
    len: usize = 0,
    /// Where the record last begun starts (for `shrink`).
    last: usize = 0,

    pub fn room(w: *const RecWriter) usize {
        return w.buf.len -| (w.len + rec_head);
    }

    /// Reserve a record of `n` payload bytes: the payload slice to fill,
    /// or null when it does not fit.
    pub fn begin(w: *RecWriter, tag: Rec, n: usize) ?[]u8 {
        if (n > 0xffff or w.len + rec_head + n > w.buf.len) return null;
        w.last = w.len;
        w.buf[w.len] = @intFromEnum(tag);
        std.mem.writeInt(u16, w.buf[w.len + 1 ..][0..2], @intCast(n), .little);
        const out = w.buf[w.len + rec_head .. w.len + rec_head + n];
        w.len += rec_head + n;
        return out;
    }

    /// The record last begun turned out shorter: `actual` payload bytes.
    pub fn shrink(w: *RecWriter, actual: usize) void {
        std.mem.writeInt(u16, w.buf[w.last + 1 ..][0..2], @intCast(actual), .little);
        w.len = w.last + rec_head + actual;
    }

    pub fn put(w: *RecWriter, tag: Rec, payload: []const u8) bool {
        const out = w.begin(tag, payload.len) orelse return false;
        @memcpy(out, payload);
        return true;
    }

    /// Two or three parts in one record.
    pub fn put2(w: *RecWriter, tag: Rec, a: []const u8, b: []const u8) bool {
        const out = w.begin(tag, a.len + b.len) orelse return false;
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len..], b);
        return true;
    }
    pub fn put3(w: *RecWriter, tag: Rec, a: []const u8, b: []const u8, c: []const u8) bool {
        const out = w.begin(tag, a.len + b.len + c.len) orelse return false;
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len .. a.len + b.len], b);
        @memcpy(out[a.len + b.len ..], c);
        return true;
    }
};

pub const Record = struct { tag: Rec, payload: []const u8 };

/// Walk the records of a buffer; a malformed tail ends the walk.
pub const RecReader = struct {
    buf: []const u8,
    at: usize = 0,

    pub fn next(r: *RecReader) ?Record {
        if (r.at + rec_head > r.buf.len) return null;
        const tag = std.enums.fromInt(Rec, r.buf[r.at]) orelse return null;
        const n = std.mem.readInt(u16, r.buf[r.at + 1 ..][0..2], .little);
        if (r.at + rec_head + n > r.buf.len) return null;
        const p = r.buf[r.at + rec_head .. r.at + rec_head + n];
        r.at += rec_head + n;
        return .{ .tag = tag, .payload = p };
    }
};

// Little-endian field helpers for record payloads.
pub fn putU16(b: []u8, v: u64) void {
    std.mem.writeInt(u16, b[0..2], @intCast(v & 0xffff), .little);
}
pub fn putU32(b: []u8, v: u64) void {
    std.mem.writeInt(u32, b[0..4], @intCast(v & 0xffff_ffff), .little);
}
pub fn putU64(b: []u8, v: u64) void {
    std.mem.writeInt(u64, b[0..8], v, .little);
}
pub fn getU16(b: []const u8) u64 {
    return std.mem.readInt(u16, b[0..2], .little);
}
pub fn getU32(b: []const u8) u64 {
    return std.mem.readInt(u32, b[0..4], .little);
}
pub fn getU64(b: []const u8) u64 {
    return std.mem.readInt(u64, b[0..8], .little);
}

// -------------------------------------------------------- the exit node
//
// A broker on another node (the other half of stage 12): a window's
// fetches leave through a peer's network. Node 2 runs `webexit`, a
// durable service dialed by name; the window says `hello` with a
// session buffer and then asks it to open and read — but a fetch can
// stall past the fabric's call limit, so every call answers at once:
// `open` and `read` *start* the work on the exit's worker for that
// client and reply `pending`, and the window polls for the outcome.
// The texts and bytes ride in the session buffer: a request's URL, body
// and origin down, the final URL and content type or a chunk up.

pub const exit_name = "webexit";

pub const ExitReq = union(enum(u64)) {
    /// Become a client (the call carries the session buffer cap). Reply
    /// `client`.
    hello: void,
    /// Start opening: data[0..6] = url_len, body_len, origin_len (u16
    /// each), then the three texts; `flags` bit 0 = POST. Reply
    /// `pending` (poll for `opened`/`refused`), or `refused` at once.
    open: struct { client: u64, flags: u64, key: u64 },
    /// Start reading up to `max` bytes of the open resource into
    /// data[0..]. Reply `pending` (poll for `chunk`).
    read: struct { client: u64, max: u64, key: u64 },
    /// The outcome of the open or read under way, or `pending` still.
    poll: struct { client: u64, key: u64 },
    /// Drop what is open.
    cancel: struct { client: u64, key: u64 },
    bye: struct { client: u64, key: u64 },
};

pub const ExitResp = union(enum(u64)) {
    client: struct { id: u64, key: u64 },
    pending: void,
    /// The final URL then the content type at data[0..].
    opened: struct { status: u64, url_len: u64, type_len: u64 },
    refused: struct { code: u64 },
    chunk: struct { len: u64, done: u64 },
    ok: void,
};

test "relay records round trip" {
    var buf: [64]u8 = undefined;
    var w: RecWriter = .{ .buf = &buf };
    try std.testing.expect(w.put(.load, "http://a/"));
    try std.testing.expect(w.put(.idle, ""));
    try std.testing.expect(w.put2(.opened, "\x00\x01", "xy"));
    try std.testing.expect(!w.put(.chunk, &[_]u8{0} ** 60)); // does not fit
    const big = w.begin(.chunk, 20).?;
    big[0] = 7;
    w.shrink(1);
    var r: RecReader = .{ .buf = buf[0..w.len] };
    const a = r.next().?;
    try std.testing.expectEqual(Rec.load, a.tag);
    try std.testing.expectEqualStrings("http://a/", a.payload);
    try std.testing.expectEqual(Rec.idle, r.next().?.tag);
    const c = r.next().?;
    try std.testing.expectEqual(Rec.opened, c.tag);
    try std.testing.expectEqualStrings("\x00\x01xy", c.payload);
    const d = r.next().?;
    try std.testing.expectEqual(Rec.chunk, d.tag);
    try std.testing.expectEqualStrings("\x07", d.payload);
    try std.testing.expect(r.next() == null);
}

test "font pack round trip" {
    var buf: [64]u8 = undefined;
    var off = FontPack.begin(&buf, 2).?;
    off = FontPack.put(&buf, 0, off, "abc").?;
    off = FontPack.put(&buf, 1, off, "de").?;
    try std.testing.expectEqualStrings("abc", FontPack.file(buf[0..off], 0).?);
    try std.testing.expectEqualStrings("de", FontPack.file(buf[0..off], 1).?);
    try std.testing.expect(FontPack.file(buf[0..off], 2) == null);
}
