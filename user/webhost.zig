//! Hosting page domains, and brokering their fetches: the one module
//! behind every program that shows or renders a page — the drill's
//! client, `mshrun`'s `web-render`, and the browser to come. A `Host`
//! serves one channel; each page it spawns gets a badged calling end
//! of it and nothing else, so a page's whole world is what this module
//! answers: its buffers, the next command, the bytes behind a URL
//! (opened here over the host's own network view and trust roots,
//! never the page's), and an `ok` for each event it reports.
//!
//! The broker is deliberately plain in this first form: one connection
//! per open, redirects followed here, `http` and `https` only, no
//! content coding asked for (the page would have to inflate it in its
//! own domain — a later stage), a size cap, and a 10 s stall limit.
//! No cache yet. The cookie jar and the pages' storage are this
//! module's too, kept in `webstore` (user/webstore.zig): the `Cookie`
//! header goes on each hop of a page's request here, every `Set-Cookie`
//! is taken here, and both are decided from the document this host
//! served the page (`Page.doc`), never from what a page says it is.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const usys = @import("usys.zig");
const netcmds = @import("netcmds.zig");
const tlscmds = @import("tlscmds.zig");
const fsc = @import("fsclient.zig");
const webfetch = @import("webfetch.zig");
const webstore = @import("webstore.zig");
const http = mosslib.http;
const web = mosslib.web;
const nq = mosslib.web.netqueue;
const wire = shared.web;
const Net = netcmds.Net;

pub const max_pages = 8;
pub const PageId = u8;

/// A host may serve its pages from one thread while another thread
/// commands them (a window's GUI loop blocks on the compositor). The
/// lock covers the host's state; the blocking receive is outside it.
pub const Lock = struct {
    held: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn acquire(l: *Lock) void {
        while (l.held.cmpxchgWeak(false, true, .acquire, .monotonic) != null) usys.yield();
    }
    pub fn release(l: *Lock) void {
        l.held.store(false, .release);
    }
};

/// A page's memory account, 452 MB since 2026-12-19: the bound on what
/// a page holds. Since 2026-12-20 a page's arenas (`web.budget`) are
/// reserved, not charged at spawn: a page is charged its image, its
/// stack and the few MB of statics it commits at spawn (8 MB), and then
/// what its regions commit as they grow, which this account (and every
/// account above it) bounds: a commit past it is refused, an error the
/// page handles (a script's out of memory, a picture not decoded),
/// never its death (DESIGN, "Committed memory"). The number is the one
/// that held the arenas whole (442.5 MB with the image, the stack and
/// headroom: DESIGN, "A page's memory map"), kept as the ceiling while
/// the budgets above are reconsidered (ROADMAP). Before 2026-12-18 it
/// was 84 MB of arenas sized for the sites that had died of them:
/// Wikipedia's front page of its pictures and a 3900-node layout
/// (2026-09-18), a 1.2 MB article of a 24 MB region (2026-09-24).
pub const page_user_kb: u64 = 452 << 10;
/// A connection key: scheme|host|port, a host name's worst case.
pub const conn_key_max = 320;
pub const page_kobj_kb: u64 = 2 << 10;
/// Relay mode: the records a page produces between the window's polls
/// (events, its fetch and storage requests) wait here.
const out_bytes: usize = 16 << 10;
/// The most raw pixel bytes in one shipped piece (LZ4's input cap, and
/// the scratch each side keeps for it).
const lz_max: usize = 60_000;
/// How often the window polls a remote page that has nothing in flight.
const pump_idle_ms: u64 = 30;
/// The pump thread's stack (the broker's TLS handshakes run on it).
const pump_stack_pages: u64 = 64;
/// A remote page the window has not polled for this long is dead to
/// the relay (the window's node went away without a `bye`).
pub const relay_stale_ms: u64 = 15_000;

const stall_ms: u64 = 10_000;
/// A page's requests' news waits at most this long behind its input: a
/// frame (`web.eventloop.frame_ms`).
const news_every_ms: u64 = 16;
/// A body slower than this gets a line in the log.
const slow_body_ms: u64 = 250;
const max_redirects = 10;
const head_max = 16 << 10;
/// The longest URL fetched: a site's bundle loader names a few hundred
/// chunks in one query (Reddit, 2026-12-17: one over 2 KB came back
/// refused and its components never ran).
pub const url_max = 8 << 10;
/// Room for a request's line and headers past its URL: 4 KB, and 8 KB for
/// its `Cookie` header (`webstore.cookieHeader` stops short of more).
const request_max = url_max + (12 << 10);
const url_work = 8 << 10;

pub const Conn = union(enum) {
    plain: u64,
    tls: tlscmds.Conn,

    fn send(c: Conn, n: *Net, bytes: []const u8) ?[]const u8 {
        return switch (c) {
            .plain => |s| n.sendAll(s, bytes),
            .tls => |t| tlscmds.sendAll(t, bytes),
        };
    }
    fn recvFor(c: Conn, n: *Net, ms: u64) Net.RecvFor {
        return switch (c) {
            .plain => |s| n.recvSomeFor(s, ms),
            .tls => |t| tlscmds.recvSomeFor(t, ms),
        };
    }
    /// `recvFor` taking no more than `max` bytes (a TLS read is one
    /// record's worth, 4 KB at most, already).
    fn recvUpTo(c: Conn, n: *Net, max: usize, ms: u64) Net.RecvFor {
        return switch (c) {
            .plain => |s| n.recvUpToFor(s, max, ms),
            .tls => |t| tlscmds.recvSomeFor(t, ms),
        };
    }
    pub fn close(c: Conn, n: *Net) void {
        switch (c) {
            .plain => |s| n.closeRaw(s),
            .tls => |t| tlscmds.close(t),
        }
    }
};

/// A resource a page has open: the connection, the framing left to
/// read, and the body bytes that arrived with the head.
const Resource = struct {
    conn: Conn,
    framing: http.Framing,
    remaining: usize = 0,
    chunks: Chunked = .{},
    stash: [shared.net_max_recv]u8 = undefined,
    stash_len: usize = 0,
    stash_off: usize = 0,
    served: usize = 0,
    done: bool = false,
    opened_ms: u64 = 0,
    got_bytes: usize = 0,
    /// The response allows the connection to carry another request.
    keep: bool = false,
};

/// Chunked transfer coding, decoded as bytes arrive.
const Chunked = struct {
    state: enum { size, data, crlf, trailer } = .size,
    remaining: usize = 0,
    line: [96]u8 = undefined,
    line_len: usize = 0,
    done: bool = false,

    const Fed = struct { consumed: usize, produced: usize, failed: bool };

    /// Decode from `in` into `out`, stopping when either is spent.
    fn feed(d: *Chunked, in: []const u8, out: []u8) Fed {
        var i: usize = 0;
        var o: usize = 0;
        while (i < in.len and !d.done) {
            switch (d.state) {
                .size => {
                    const ch = in[i];
                    i += 1;
                    if (ch != '\n') {
                        if (d.line_len == d.line.len) return .{ .consumed = i, .produced = o, .failed = true };
                        d.line[d.line_len] = ch;
                        d.line_len += 1;
                        continue;
                    }
                    var l: []const u8 = d.line[0..d.line_len];
                    d.line_len = 0;
                    if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
                    if (std.mem.indexOfScalar(u8, l, ';')) |semi| l = l[0..semi];
                    const size = std.fmt.parseInt(usize, std.mem.trim(u8, l, " \t"), 16) catch return .{ .consumed = i, .produced = o, .failed = true };
                    if (size == 0) d.state = .trailer else {
                        d.remaining = size;
                        d.state = .data;
                    }
                },
                .data => {
                    if (o == out.len) return .{ .consumed = i, .produced = o, .failed = false };
                    const len = @min(d.remaining, @min(in.len - i, out.len - o));
                    @memcpy(out[o .. o + len], in[i .. i + len]);
                    i += len;
                    o += len;
                    d.remaining -= len;
                    if (d.remaining == 0) d.state = .crlf;
                },
                .crlf => {
                    const ch = in[i];
                    i += 1;
                    if (ch == '\n') d.state = .size else if (ch != '\r') return .{ .consumed = i, .produced = o, .failed = true };
                },
                .trailer => {
                    const ch = in[i];
                    i += 1;
                    if (ch != '\n') {
                        if (d.line_len < d.line.len) {
                            d.line[d.line_len] = ch;
                            d.line_len += 1;
                        }
                        continue;
                    }
                    const empty = d.line_len == 0 or (d.line_len == 1 and d.line[0] == '\r');
                    d.line_len = 0;
                    if (empty) d.done = true;
                },
            }
        }
        return .{ .consumed = i, .produced = o, .failed = false };
    }
};

/// A command waiting for a page's next `next`.
pub const Command = union(enum) {
    load: []const u8,
    scroll: i64,
    pointer: struct { kind: wire.PointerKind, x: u32, y: u32 },
    key: struct { code: u32, ch: u32, word: u64 = 0 },
    /// A dump: the whole document, or the elements `select` matches.
    dump: struct { what: wire.Dump, select: []const u8 = "" },
    resize: struct { w: u32, h: u32 },
    /// Find `text` (empty clears), showing match `index`.
    find: struct { text: []const u8, index: u32 },
    /// Insert `text` into the page's focused field (the clipboard's).
    paste: []const u8,
    zoom: u32,
    theme: u64,
    idle,
    /// Time passed: the page runs its due timers and frames.
    tick,
    /// Scripts on or off for the loads that follow.
    scripts: bool,
    stop,
    /// Back or Forward within the document's own entries.
    traverse: i64,
    /// Another page of the origin changed its `localStorage`: the next
    /// of the page's events waiting in `webstore`.
    storage_event,
};

/// A queued command. The text a `load` or `find` carries lives in the
/// page's own slot for that kind (a newer one supersedes what was queued,
/// so one slot each is enough — sixty-four URL buffers a page once made
/// a host 720 KB, and every mshrun carries two hosts).
const Queued = struct {
    cmd: Command,
    /// A scroll's serial and whether the window shows it already
    /// (`sendScroll`); 0 and false for one sent with `send`.
    serial: u32 = 0,
    shown: bool = false,
    /// When it was queued (ms): input waiting since (`inputWait`).
    at: u64 = 0,
};

/// Rows above and below the viewport the window keeps in a page's buffer
/// for an asynchronous scroll (`wire.HostResp.pixels.over`): half a view
/// each way, at most `over_budget_px` pixels for both sides of a buffer
/// (4 MB: 273 rows each way at 1920 wide). The buffers are the window's
/// allocation, charged to it, handed to the page as before.
pub const over_budget_px: u64 = 1 << 20;

pub fn overRows(w: u32, h: u32) u32 {
    return wire.tileRows(w, h, over_budget_px);
}

/// A scroll the window sent and the page has not acknowledged (its
/// `tile` names the last serial it took): what the window shows past the
/// page's own offset.
pub const LayersNext = struct {
    state: mosslib.web.scroll.PinnedState,
    n: usize,
    layers: [mosslib.web.scroll.max_layers]mosslib.web.scroll.Layer,
};

pub const PendingScroll = struct { serial: u32, dy: i64, shown: bool, at: u64 };
const text_slots = 4; // 0: the queued load's URL, 1: the queued find's text, 2: a dump's selector, 3: a paste's text

/// `x.* = .{}` for a large record, field by field, without the literal.
/// A literal of a large struct with any non-zero default is a copy of a
/// constant of its whole size in the image: a Host (`reset`, `deinit`)
/// was a 1.1 MB template in the constants of every image that hosts
/// pages (mshrun, pictures, webexit, webpagecli, webnode) and a Page
/// 137 KB more, 5.8 MB of the published image by 2026-12-20 (the eight
/// pages' records doubled it). Each field takes its default; a large
/// array of records, or a large record, is reset element by element;
/// a field with no default is left for the caller.
pub fn resetDefaults(comptime T: type, x: *T) void {
    inline for (@typeInfo(T).@"struct".fields) |f| {
        const info = @typeInfo(f.type);
        if (comptime @sizeOf(f.type) > 4096 and info == .array and @typeInfo(info.array.child) == .@"struct") {
            for (&@field(x, f.name)) |*e| resetDefaults(info.array.child, e);
        } else if (comptime @sizeOf(f.type) > 4096 and info == .@"struct" and info.@"struct".layout == .auto) {
            resetDefaults(f.type, &@field(x, f.name));
        } else if (f.default_value_ptr) |dp| {
            const d: *const f.type = @ptrCast(@alignCast(dp));
            @field(x, f.name) = d.*;
        }
    }
}

pub const Page = struct {
    used: bool = false,
    dead: bool = false,
    badge: u64 = 0,
    ctl: u64 = 0,
    data_shm: u64 = 0,
    data_va: u64 = 0,
    data_len: usize = 0,
    px_shm: u64 = 0,
    px_va: u64 = 0,
    /// The second pixel buffer: the page paints into the one the window
    /// is not showing, and its commit names the one to show (`front`).
    back_shm: u64 = 0,
    back_va: u64 = 0,
    front: u8 = 0,
    w: u32 = 0,
    h: u32 = 0,
    parked: ?u64 = null,
    /// Commands waiting for the page's `next`: typing outruns a page
    /// that relays out per key, so the queue is deep, and a drop is said.
    queue: [64]Queued = undefined,
    qlen: usize = 0,
    texts: [text_slots][2048]u8 = undefined,
    text_len: [text_slots]usize = @splat(0),
    /// The broker's state for this page: what it has open and parks.
    client: Client = .{},
    // What the page reported, kept for the host program.
    title: [256]u8 = undefined,
    title_len: usize = 0,
    url: [2048]u8 = undefined,
    url_len: usize = 0,
    /// The URL of the document this host served the page: the final
    /// URL of its last navigation that opened a document (`open` with
    /// `open_look`), empty after one that failed (an error page) or
    /// before any. The origin storage and cookies answer for is this
    /// one's (`docOrigin`), never the page's `url` report.
    doc: [url_max]u8 = undefined,
    doc_len: usize = 0,
    /// The document's `Referrer-Policy`, as its answer said.
    doc_policy: web.framing.Policy = .default,
    /// The page's frames' documents, by the slot the page numbers them
    /// with (`wire.Req.doc`; 0 is `doc`): the final URL of each frame
    /// navigation this host opened and admitted, and the slot of the
    /// document it was opened in. Requests the page makes for a frame
    /// are answered for this record, never for an origin the page names.
    /// A new top-level document clears them.
    frames: [wire.max_frames]FrameRec = @splat(.{}),
    /// The next navigation is the user's (a `load` the window sent),
    /// not the page's own (a link, a form, a script): same-site for
    /// cookies whatever the document before it.
    nav_user: bool = false,
    hover: [2048]u8 = undefined,
    hover_len: usize = 0,
    load_state: wire.LoadState = .loading,
    load_code: u64 = 0,
    extent: u64 = 0,
    /// Why the page ended, in its last word (`ended`) or the host's own
    /// (`watchdog`); empty: it died without one.
    end_reason: [200]u8 = undefined,
    end_len: usize = 0,
    /// Since when the page has had a command and not asked for the next
    /// (ms; 0: waiting for one), which command, and when it last called
    /// the host at all: `watchdog` stops a page silent past its limit.
    busy_since: u64 = 0,
    busy_cmd: []const u8 = "",
    heard_ms: u64 = 0,
    /// When the page last asked for a command (`next` or `poll`): input
    /// queued after it has waited since it was queued; input queued
    /// before, since this (`inputWait`).
    asked_ms: u64 = 0,
    commits: usize = 0,
    /// Rows above and below the viewport in the pixel buffers (0: none:
    /// a page relayed to another node, or a hidden one).
    over: u32 = 0,
    /// The tile of the frame shown (`wire.Event.tile`), and the one the
    /// next commit shows.
    tile: wire.Tile = .{ .y = 0, .serial = 0, .above = 0, .below = 0, .ground = 0xffffff, .now = false },
    tile_next: ?wire.Tile = null,
    /// The window's scrolls the page has not acknowledged, oldest first,
    /// and the serial of the last sent.
    pend: [32]PendingScroll = undefined,
    n_pend: usize = 0,
    scroll_serial: u32 = 0,
    /// What the window must know to scroll without the page
    /// (`wire.Event.scrolling`): its scroll containers, whether a wheel
    /// listener may cancel, whether a key listener may take a key.
    scrollers: [16]wire.Scroller = undefined,
    n_scrollers: usize = 0,
    scrollers_cut: bool = false,
    wheel_cancels: bool = false,
    keys_listened: bool = false,
    /// The focused element's kind, as the page last said (empty: none).
    focus_kind: [16]u8 = undefined,
    focus_kind_len: usize = 0,
    /// The pinned layers' atlas (`wire.layerRows` rows a half, one half
    /// a pixel buffer, by its index; 0: none), in `lay_n` segments (each
    /// one shared buffer holding that segment of both halves), and the
    /// frame's layers: those of the frame shown, and those the next
    /// commit shows.
    lay_shm: [wire.layer_segs_max]u64 = @splat(0),
    lay_va: [wire.layer_segs_max]u64 = @splat(0),
    lay_n: usize = 0,
    lay_rows: u32 = 0,
    layers: [mosslib.web.scroll.max_layers]mosslib.web.scroll.Layer = undefined,
    n_layers: usize = 0,
    layer_state: mosslib.web.scroll.PinnedState = .none,
    layers_next: ?LayersNext = null,
    /// Why its pixel buffers could not be had (empty: they were).
    buf_why: [96]u8 = undefined,
    buf_why_len: usize = 0,
    /// When the page last acknowledged a scroll of the window's (ms), and
    /// how long the scrolls it took had waited (for the window's line).
    caught_up_at: u64 = 0,
    catch_n: u64 = 0,
    catch_sum: u64 = 0,
    catch_worst: u64 = 0,
    /// The last commit: what the page said its command cost it (us,
    /// from the command's arrival; 0 when it did not time one) and when
    /// it arrived here (cycles), for the window's frame log.
    commit_work_us: u32 = 0,
    commit_at: u64 = 0,
    dumped_len: usize = 0,
    dumped_cut: bool = false,
    /// The last download's URL and type, a selection's text, the focused
    /// element's kind: whichever event came last with text.
    note: [2048]u8 = undefined,
    note_len: usize = 0,
    note2_len: usize = 0,
    found_count: u64 = 0,
    found_index: u64 = 0,
    focus_rect: u64 = 0,
    /// When the page asked to be woken (its next timer), or null.
    wake_at: ?u64 = null,
    /// When the page was last told of its requests' news, or last found
    /// to have none: news older than a frame goes before its input. And
    /// whether the last answer to a `poll` was news.
    news_ms: u64 = 0,
    news_last: bool = false,
    // Relay mode: this host serves the page for a window on another
    // node (stage 12). The request the page is parked on until the
    // window's broker answers it; the records the window has not taken;
    // the viewport rows it has not seen (against a shadow of the frame
    // it last got, so a hover ships a few rows, not the page); a dump
    // on its way; the window's session buffer (the fabric's twin here).
    pending: Pending = .none,
    pending_token: u64 = 0,
    /// The records FIFO, `out_bytes` mapped when the window attaches.
    out_va: u64 = 0,
    out_len: usize = 0,
    dmg: ?Rect = null,
    dmg_row: u32 = 0,
    dump_off: usize = 0,
    twin_va: u64 = 0,
    twin_len: usize = 0,
    shadow_va: u64 = 0,
    shadow_len: usize = 0,
    key: u64 = 0,
    last_pump_ms: u64 = 0,
    /// Window side: the page lives on another node.
    remote: ?Remote = null,

    /// The page's news has waited a frame (`news_every_ms`) behind its
    /// input.
    fn newsOverdue(p: *const Page) bool {
        return p.heard_ms -| p.news_ms >= news_every_ms;
    }

    /// The page was told of its news (`told`), or has none waiting.
    fn newsGiven(p: *Page, told: bool) void {
        p.news_ms = p.heard_ms;
        if (told) p.news_last = true;
    }

    pub fn titleText(p: *const Page) []const u8 {
        return p.title[0..p.title_len];
    }
    pub fn urlText(p: *const Page) []const u8 {
        return p.url[0..p.url_len];
    }
    pub fn hoverText(p: *const Page) []const u8 {
        return p.hover[0..p.hover_len];
    }
    /// The last text-bearing event's text (a download's URL, a
    /// selection, a focused element's kind).
    pub fn noteText(p: *const Page) []const u8 {
        return p.note[0..p.note_len];
    }
    /// A download's type, after its URL.
    pub fn noteType(p: *const Page) []const u8 {
        return p.note[p.note_len .. p.note_len + p.note2_len];
    }
    /// The page's pixels, XRGB rows of `w`: the buffer its last commit
    /// named.
    pub fn pixels(p: *const Page) []const u32 {
        const va = p.frontVa();
        if (va == 0) return &.{};
        return @as([*]const u32, @ptrFromInt(va))[@as(usize, p.w) * p.over .. @as(usize, p.w) * (p.over + p.h)];
    }
    /// The atlas half of the frame shown (none: no segment).
    pub fn atlas(p: *const Page) mosslib.web.scroll.Atlas {
        if (p.lay_n == 0) return .{};
        const half: u64 = if (p.front == 1 and p.back_va != 0) 1 else 0;
        var a: mosslib.web.scroll.Atlas = .{ .n_segs = p.lay_n, .seg_rows = wire.layerSegRows(p.w), .w = p.w, .rows = p.lay_rows };
        for (0..p.lay_n) |k| {
            const sr: u64 = wire.layerSegRowsOf(p.w, p.lay_rows, k);
            a.segs[k] = @ptrFromInt(p.lay_va[k] + half * @as(u64, p.w) * sr * 4);
        }
        return a;
    }

    /// The whole tile of the frame shown: `over` rows, the viewport,
    /// `over` rows.
    pub fn tilePixels(p: *const Page) []const u32 {
        const va = p.frontVa();
        if (va == 0) return &.{};
        return @as([*]const u32, @ptrFromInt(va))[0 .. @as(usize, p.w) * (p.h + 2 * p.over)];
    }
    /// What the window shows past the page's own offset: the scrolls it
    /// sent that the page has not taken yet and that the window may show
    /// (`shown`).
    pub fn shownAhead(p: *const Page) i64 {
        var d: i64 = 0;
        for (p.pend[0..p.n_pend]) |e| if (e.shown) {
            d += e.dy;
        };
        return d;
    }
    /// Since when input has waited for the page (ms; 0: none waits): the
    /// oldest queued command, or the page's last ask if it came later.
    pub fn inputWait(p: *const Page, now: u64) u64 {
        if (p.dead) return 0;
        // The user's own: a wheel, the pointer, a key, a paste, a find, a
        // load (not the host's `tick` or `idle`).
        var since: ?u64 = null;
        for (p.queue[0..p.qlen]) |q| switch (q.cmd) {
            .scroll, .pointer, .key, .paste, .find, .load => {
                since = q.at;
                break;
            },
            else => {},
        };
        // A scroll the window showed and the page has not taken.
        for (p.pend[0..p.n_pend]) |e| if (e.shown) {
            since = @min(since orelse e.at, e.at);
            break;
        };
        const t = since orelse return 0;
        return now -| @max(t, p.asked_ms);
    }
    /// The shown buffer's address (0 when the page has none).
    pub fn frontVa(p: *const Page) u64 {
        return if (p.front == 1 and p.back_va != 0) p.back_va else p.px_va;
    }
    /// The last dump, as it sits in the page's data buffer (valid until
    /// the page's next message).
    pub fn dumped(p: *const Page) []const u8 {
        return @as([*]const u8, @ptrFromInt(p.data_va))[0..p.dumped_len];
    }
    pub fn data(p: *const Page) []u8 {
        return @as([*]u8, @ptrFromInt(p.data_va))[0..p.data_len];
    }
    fn outBuf(p: *const Page) []u8 {
        if (p.out_va == 0) return &.{};
        return @as([*]u8, @ptrFromInt(p.out_va))[0..out_bytes];
    }
};

/// A viewport rect.
pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

/// Relay mode: the call of the page's that waits for the window's
/// answer (its broker opens and reads, its storage; a dump streams out
/// before the page may overwrite its buffer).
pub const Pending = enum { none, open, read, storage, dump };

/// Window side: the broker's answer owed to the relay's page, carried
/// in the next poll.
const Feed = union(enum) {
    none,
    /// The final URL then the content type, in `feed_text`.
    opened: struct { status: u64, url_len: usize, ct_len: usize },
    refused: wire.RefuseCode,
    s_ok,
    s_none,
    s_count: u64,
    /// A storage value or key, `len` bytes in `feed_text`.
    s_text: usize,
    s_refused: wire.RefuseCode,
};

/// Window side: a page hosted on another node — the dialed session and
/// its buffer, and what the broker owes the page.
pub const Remote = struct {
    chan: u64 = 0,
    node: u64 = 0,
    buf_va: u64 = 0,
    buf_len: usize = 0,
    page_id: u64 = 0,
    key: u64 = 0,
    feed: Feed = .none,
    feed_text: [4096]u8 = undefined,
    /// The page asked for a chunk of this many bytes.
    want_read: ?u64 = null,
    /// The relay said more waits: poll again at once.
    more: bool = false,
    /// The pump owns the buffer through both IPC and record replay.
    /// Destroy waits (`closing`) until it releases that ownership.
    pumping: bool = false,
    closing: bool = false,
    dead: bool = false,

    fn buf(r: *const Remote) []u8 {
        return @as([*]u8, @ptrFromInt(r.buf_va))[0..r.buf_len];
    }
};

/// A client's link to an exit node's broker.
pub const Exit = struct {
    chan: u64 = 0,
    node: u64 = 0,
    buf_va: u64 = 0,
    buf_len: usize = 0,
    id: u64 = 0,
    key: u64 = 0,
    /// A read is under way there (its chunk lands in the buffer).
    reading: bool = false,

    fn buf(x: *const Exit) []u8 {
        return @as([*]u8, @ptrFromInt(x.buf_va))[0..x.buf_len];
    }
};

/// A broker client's state: the resource it has open and the
/// connection it parks between requests. A page has one; a script
/// domain lent the network has one.
/// A resource this program answers for itself, with no network: what
/// `local` gave for a URL. The bytes are the giver's and stay as they
/// are until the next open.
pub const Local = struct { bytes: []const u8, ct: []const u8, status: u64 = 200 };
/// A host that serves some addresses itself says so here (Help serves
/// the documentation that ships with the system): asked before the
/// network is, for every URL a page opens. Null: this is not one of
/// mine, and the network (if this program has one) is asked.
pub var local: ?*const fn (url: []const u8) ?Local = null;

pub const Client = struct {
    open: ?Resource = null,
    /// The last open was refused because the network service had no
    /// socket for this program (`no_space`: every socket open, or this
    /// program's share of them): a request may wait for one to close
    /// and try again (`webfetch`), where any other refusal is the page's.
    no_socket: bool = false,
    /// What is left of a local resource being read.
    local_left: ?[]const u8 = null,
    /// The fetches leave through a peer's `webexit` (stage 12's other
    /// half): the dialed session and its buffer, and the client this
    /// one is there.
    exit: ?Exit = null,
    /// A connection kept open after a response that allowed it, for the
    /// next request to the same host (a site's pictures came one fresh
    /// TLS handshake each, ~400 ms under emulation, 2026-09-23).
    kept: ?Conn = null,
    /// The parked connection's scheme|host|port — written when a
    /// connection opens (it is the resource's until `finish` parks it),
    /// so a reuse test always pairs with `kept != null`.
    kept_key: [conn_key_max]u8 = undefined,
    kept_key_len: usize = 0,
    kept_ms: u64 = 0,
    /// The most this client's body may be: the page-resource cap for a
    /// page (what it holds whole), a download's own limit for a
    /// download, which holds no whole body (lib/download.zig).
    limit: u64 = wire.max_resource,
    /// The last body passed `limit` (its read failed for that).
    over: bool = false,
    /// The next open is a look (`wire.open_look`): a navigation, which
    /// reads the type before the body and leaves a body that is not a
    /// document unread, reporting it as a download. A length past
    /// `limit` refuses such an open only for a document. Cleared by the
    /// open it is for.
    look: bool = false,
    /// The next open is a picture's (`wire.open_image`).
    image: bool = false,
    /// HTTPS first, the browser's mode for this client (its page leaf's
    /// `https`): a navigation to an `http://` URL that
    /// `web.https_first.decideFor` does not exempt — the first hop and
    /// every redirect — is tried over https first, and loaded as it is
    /// only when the try fails to connect, fails TLS or does not
    /// answer; the fallback is logged, remembered for the host's life,
    /// and left in `fallback` for the app to say. `off` for every other
    /// client: nothing else that fetches through a broker is upgraded.
    https_mode: web.https_first.Mode = .off,
    /// The next navigation's first hop is the user's explicit `http://`
    /// (typed, a bookmark): under `upgrade` loaded as asked, never
    /// upgraded (`strict` tries it too). Its redirects are upgraded as
    /// any. Consumed by the next look.
    exact_next: bool = false,
    /// The host whose https try failed in the last navigation (empty:
    /// none), for the app's status line; cleared by the next look.
    fallback: [256]u8 = undefined,
    fallback_len: usize = 0,
    /// The next open is a page's: what its cookies and its CORS are
    /// decided by, from the host's own record of the page (`jarReq`).
    /// Null (a download, the window's own fetch, an exit's client): no
    /// cookies are sent or kept. Cleared by the open it is for.
    jar: ?JarReq = null,
    /// A document's answer (a navigation's, a frame's): its
    /// `X-Frame-Options` and `Content-Security-Policy` values, kept for
    /// the framing check the open makes (`frameVerdict`), and its
    /// `Referrer-Policy` (null: none said).
    xfo: [128]u8 = undefined,
    xfo_len: usize = 0,
    has_xfo: bool = false,
    csp: [2048]u8 = undefined,
    csp_len: usize = 0,
    resp_policy: ?web.framing.Policy = null,
    /// The next open is the CORS preflight (Fetch §4.8) of a script's
    /// cross-origin request: an `OPTIONS` asking for these header names
    /// ("a,b", lowercased; may be empty), without cookies or the script's
    /// headers; its answer is judged by `netqueue.preflightAllows` and
    /// the connection closed. Cleared by the open it is for; how long the
    /// answer may be kept is left in `preflight_max_age`.
    preflight: ?[]const u8 = null,
    preflight_max_age: u32 = 0,

    pub fn fallbackHost(c: *const Client) []const u8 {
        return c.fallback[0..c.fallback_len];
    }
};

/// A frame's document as the host recorded it (`Page.frames`).
pub const frame_url_max = 4096;
pub const FrameRec = struct {
    url: [frame_url_max]u8 = undefined,
    len: usize = 0,
    parent: u4 = 0,
    live: bool = false,
    policy: web.framing.Policy = .default,

    pub fn urlText(f: *const FrameRec) []const u8 {
        return f.url[0..f.len];
    }
};

/// What a page's request is, for its cookies and its CORS: all of it
/// the host's own record, never a word of the page's but the request's
/// kind (a navigation, a script's request) and its credentials mode.
pub const JarReq = struct {
    /// The top-level document's URL as the host served it (a
    /// navigation's initiator; empty: none yet, or an opaque one).
    top: [2048]u8 = undefined,
    top_len: usize = 0,
    /// That document's origin (empty: opaque).
    origin: [512]u8 = undefined,
    origin_len: usize = 0,
    nav: bool = false,
    user: bool = false,
    /// A script's request: same-origin or CORS, decided here.
    cors: bool = false,
    /// The document the request is made for (the page's own or one of
    /// its frames', by the host's record): its URL, for `Referer` and
    /// `Sec-Fetch-Site`; empty for an opaque one.
    src: [2048]u8 = undefined,
    src_len: usize = 0,
    /// A frame's navigation (`Sec-Fetch-Dest: iframe`), and what a
    /// subresource is for.
    frame_nav: bool = false,
    dest: wire.Dest = .empty,
    image: bool = false,
    policy: web.framing.Policy = .default,
    creds: u64 = wire.creds_include,
    /// A script's `mode: "no-cors"` request, or a beacon: a cross-origin
    /// answer is not held to CORS and goes to the page opaque.
    no_cors: bool = false,

    pub fn topUrl(j: *const JarReq) []const u8 {
        return j.top[0..j.top_len];
    }
    pub fn srcUrl(j: *const JarReq) []const u8 {
        return j.src[0..j.src_len];
    }
    pub fn originText(j: *const JarReq) []const u8 {
        return j.origin[0..j.origin_len];
    }
};

/// The bound on an https try's TCP connect and on each receive of its
/// handshake (the browser's HTTPS first): a site with nothing on 443
/// costs this, not the stack's retransmission run, before its http.
pub const https_try_ms: u64 = 3_000;

/// An event of a remote page, posted by the pump for `step`; `kind`
/// null means the page died.
const Posted = struct { page: PageId, kind: ?wire.Event, a: u64, b: u64 };

/// What one served message amounted to, for the host program's loop.
pub const Step = union(enum) {
    /// Housekeeping the host handled itself (an attach, an open, a read).
    served: PageId,
    /// The page reported an event; its state is updated.
    event: struct { page: PageId, kind: wire.Event, a: u64, b: u64 },
    /// The page died (its budget, a fault, a panic).
    dead: PageId,
    /// A message about a page already destroyed (its badge's death,
    /// delivered after the fact): nothing to do.
    stale,
    /// Nothing to serve: no live page.
    idle,
    /// The channel itself failed.
    failed: shared.Errno,
};

pub const Host = struct {
    log: u64,
    spawner: u64,
    chan: u64 = 0,
    /// The channel's own calling end, held so the side stays open
    /// between pages (a side whose last cap goes is closed for good).
    chan_b: u64 = 0,
    net: *Net,
    next_badge: u64 = 1,
    pages: [max_pages]Page = @splat(.{}),
    fonts_shm: u64 = 0,
    fonts_va: u64 = 0,
    fonts_len: usize = 0,
    /// The scripts' faces (`mosslib.script.Face`): a read-only view of
    /// the assets tier's `scripts/` alone, with a buffer of its own (so
    /// the serving thread reads through it while the program's other
    /// threads use theirs), and each face read on the first page's ask
    /// into a buffer every page of this host that asks then maps. A host
    /// whose pages never leave Latin reads none.
    face_view: u64 = 0,
    face_view_buf: u64 = 0,
    face_shm: [mosslib.script.Face.count]u64 = @splat(0),
    face_len: [mosslib.script.Face.count]u32 = @splat(0),
    face_tried: [mosslib.script.Face.count]bool = @splat(false),
    /// The named families' faces (`web.families.Face`: Arimo for Arial,
    /// and the rest): a read-only view of `families/` alone, sharing the
    /// scripts' view's buffer (both are read only by the serving
    /// thread), each face read on the first page's ask, as above. A host
    /// whose pages name none of them reads none.
    family_view: u64 = 0,
    family_shm: [web.families.Face.count]u64 = @splat(0),
    family_len: [web.families.Face.count]u32 = @splat(0),
    family_tried: [web.families.Face.count]bool = @splat(false),
    /// The reply token of the call being served.
    cur_token: u64 = 0,
    /// A POST's body, copied out of the page's buffer.
    body: [8192]u8 = undefined,
    /// The URL being opened (redirects rewrite it), the broker's copy.
    url_buf: [url_max]u8 = undefined,
    /// A script request's origin, copied out of the page's buffer.
    origin_buf: [512]u8 = undefined,
    /// HTTPS first's working URLs: the http URL an https try falls back
    /// to, and the https URL being made of it.
    plain_buf: [url_max]u8 = undefined,
    up_buf: [url_max]u8 = undefined,
    /// The hosts whose https try failed while this host lives (a
    /// browser window's session): the next navigation to one goes to
    /// http at once. Memory only.
    fell_back: web.https_first.Remembered(16, 255) = .{},
    /// An exit's content type for the open just answered.
    ct_buf: [256]u8 = undefined,
    /// What sites keep (`localStorage`, `sessionStorage`, the cookie
    /// jar): `webstore`'s, mapped on the first page's need and held for
    /// the host's life — a browser's pages share it, a headless
    /// render's too. Its own lock, a leaf under every other.
    sites: ?*webstore.Sites = null,
    sites_lock: Lock = .{},
    sites_refused: bool = false,
    /// Where the storage persists (a view of the host's own with a
    /// buffer of its own, and a directory under it), or 0: memory only.
    store_view: u64 = 0,
    store_buf: [*]u8 = undefined,
    store_dir: [128]u8 = undefined,
    store_dir_len: usize = 0,
    /// The third-party cookie setting (the browser's Settings).
    cookie_policy: webstore.CookiePolicy = .block_third,
    /// A page is waiting for a command: a good moment to write what its
    /// storage changed — not inside the call that changed it (a page's
    /// `setItem` waited for its origin's file on the board's disk,
    /// inside the portal's click listener, 2026-12-15).
    flush_ready: bool = false,
    lock: Lock = .{},
    /// The broker's own lock: its connections, the parked ones and its
    /// scratch, and every client's state. Taken after `lock` when both
    /// are held; a page's open or read holds only this one while it
    /// waits on the network (`ioUnlocked`), so the window's thread —
    /// which takes `lock` to show a page, to tick it, to send it input —
    /// is not held up by a server. Until 2026-12-15 a page's fetch held
    /// `lock` for its whole handshake and body, and on the board the
    /// window's draw for a page's news waited 110-311 ms behind one.
    broker_lock: Lock = .{},
    /// A hop's head, its request, and the URL work a redirect to a long
    /// URL needs (parse, resolve, href of 2 KB each: Google's bot wall
    /// redirects to a 2026-byte path, 2026-10-09).
    scratch: [head_max + request_max + url_work]u8 = undefined,
    /// Relay mode: pages are served here for windows on other nodes
    /// (the `webnode` service); their opens, reads and storage are
    /// recorded for the window's broker instead of fetched.
    relay: bool = false,
    /// Pages get a tile (`overRows` above and below the viewport): a
    /// window that scrolls without its page asks for it (`guipage`); a
    /// headless host's pages paint their viewport alone.
    tiles: bool = false,
    next_key: u64 = 0x5eed_0f_a_b1e,
    /// LZ4 scratch for the pixel pieces (rows gathered or decoded, then
    /// the packed bytes), mapped when a host first relays or hosts a
    /// remote page — never static: every mshrun carries two hosts, and
    /// the statics of the first cut took the image past the 8 MB a
    /// script unit spawns under (2026-10-06). Pieces are made and taken
    /// under the lock, so one set per host.
    lz_tbl: mosslib.lz4.EncTable = undefined,
    lz_va: u64 = 0,
    /// Window side: the thread that polls the remote pages, started
    /// with the first one, on a stack mapped then (the broker's TLS
    /// handshakes run on it: over 120 KB) and kept for the host's life.
    pump_up: bool = false,
    pump_stack_va: u64 = 0,
    pump_stop: std.atomic.Value(bool) = .init(false),
    pump_done: std.atomic.Value(bool) = .init(false),
    /// What the pump heard from the remote pages, for `step` to hand to
    /// the host program as it hands a local page's events (a thread
    /// cannot call a channel its own domain serves, so the pump cannot
    /// speak as the page would): a queue, and a notification bound to
    /// the serving thread that interrupts its receive.
    notif: u64 = 0,
    bound: bool = false,
    posted: [64]Posted = undefined,
    posted_head: usize = 0,
    posted_tail: usize = 0,
    /// The requests the pages start without waiting (`webfetch`): the
    /// table and its workers, made with the first.
    fx: ?*webfetch.Fetches = null,

    /// Set up in place: a Host is a few hundred KB (each page keeps a
    /// receive stash), so it lives in a program's static memory, never
    /// on a stack.
    pub fn reset(h: *Host, log: u64, spawner: u64, net: *Net) void {
        resetDefaults(Host, h);
        h.log = log;
        h.spawner = spawner;
        h.net = net;
    }

    pub fn init(h: *Host) bool {
        const ch = usys.chanCreate();
        if (ch.err != .ok) return false;
        h.chan = ch.data[0];
        h.chan_b = ch.data[1];
        const n = usys.notifyCreate();
        if (n.err == .ok) h.notif = n.data[0];
        return true;
    }

    /// Persist the pages' storage under `dir` of `view` (the browser's
    /// own folder) and the cookie jar beside it. The host takes a view
    /// of its own of `view`'s root, with its own buffer: the window's
    /// interpreter goes on using `view` and `buf` (`ls`, `rm`) while the
    /// serving thread writes. Without one (refused), memory only.
    pub fn setStorageDir(h: *Host, view: u64, buf: [*]u8, dir: []const u8) void {
        if (h.store_view != 0) return;
        const own = fsc.fsDerive(view, buf, "", false) orelse {
            warnf(h.log, "webhost: storage: no view of its own for the pages' storage; kept in memory", .{});
            return;
        };
        const sh = usys.shmCreate(shared.fs_buf_pages);
        if (sh.err != .ok) {
            _ = usys.capDrop(own);
            return;
        }
        const m = usys.shmMap(sh.data[0]);
        const attached = m.err == .ok and switch (usys.callTyped(shared.FsReq, shared.FsResp, own, .attach_buf, sh.data[0])) {
            .ok => true,
            .err => false,
        };
        if (!attached) {
            if (m.err == .ok) _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            _ = usys.capDrop(own);
            warnf(h.log, "webhost: storage: the view's buffer was refused; kept in memory", .{});
            return;
        }
        h.store_view = own;
        h.store_buf = @ptrFromInt(m.data[0]);
        h.store_dir_len = @min(dir.len, h.store_dir.len);
        @memcpy(h.store_dir[0..h.store_dir_len], dir[0..h.store_dir_len]);
    }

    /// Whatever the pages' storage and the jar changed, written now (a
    /// page goes, the host goes).
    pub fn flushStorage(h: *Host) void {
        h.flush_ready = false;
        if (h.sites) |st| webstore.flush(st, true);
    }

    /// The third-party cookie setting, for every page of the host.
    pub fn setCookiePolicy(h: *Host, p: webstore.CookiePolicy) void {
        if (h.cookie_policy != p) logf(h.log, "webhost: cookies: third-party cookies: {s}", .{p.word()});
        h.cookie_policy = p;
        if (h.sites) |st| webstore.setPolicy(st, p);
    }

    /// Settings: every site that keeps something, by registrable domain.
    pub fn siteRows(h: *Host, rows: []webstore.SiteRow) usize {
        const st = webstore.ensure(h) orelse return 0;
        return webstore.listSites(st, rows);
    }

    /// Settings: a site's data cleared (`site` empty: every site's).
    pub fn clearSiteData(h: *Host, site: []const u8, storage: bool, jar: bool) webstore.Cleared {
        const st = webstore.ensure(h) orelse return .{};
        const c = webstore.clearSite(st, site, storage, jar);
        logf(h.log, "webhost: site data cleared for {s}: {d} storage files, {d} cookies", .{ if (site.len == 0) "every site" else site, c.files, c.cookies });
        return c;
    }

    /// The Site panel: how many cookies the site of `url` has.
    pub fn cookieCountFor(h: *Host, url: []const u8) usize {
        const st = webstore.ensure(h) orelse return 0;
        var hb: [256]u8 = undefined;
        const t = mosslib.web.cookies.target(url, &hb) orelse return 0;
        return webstore.cookieCount(st, t.host);
    }

    /// Read the system faces from a view (`assets/fonts/...` under it)
    /// into a buffer every page is granted. Best effort: a page without
    /// fonts lays out with fixed cells.
    pub fn loadFonts(h: *Host, view: u64, view_buf: [*]u8) bool {
        return h.loadFontsFrom(view, view_buf, "assets/");
    }

    /// The same from a view rooted at `prefix` (an assets view: "").
    pub fn loadFontsFrom(h: *Host, view: u64, view_buf: [*]u8, prefix: []const u8) bool {
        var p0: [64]u8 = undefined;
        var p1: [64]u8 = undefined;
        var p2: [64]u8 = undefined;
        // Sans, mono, then the fallback for Han, kana and Hangul.
        const files = [_][]const u8{
            std.fmt.bufPrint(&p0, "{s}fonts/IBMPlexSans.ttf", .{prefix}) catch return false,
            std.fmt.bufPrint(&p1, "{s}fonts/IBMPlexMono-Regular.ttf", .{prefix}) catch return false,
            std.fmt.bufPrint(&p2, "{s}fallback/DroidSansFallbackFull.ttf", .{prefix}) catch return false,
        };
        const pages: u64 = 1200; // 4.7 MB: the faces are 673 KB + 4.0 MB
        const s = usys.shmCreate(pages);
        if (s.err != .ok) return false;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(s.data[0]);
            return false;
        }
        const buf = @as([*]u8, @ptrFromInt(m.data[0]))[0 .. m.data[1] * 4096];
        var off = wire.FontPack.begin(buf, files.len) orelse return false;
        var got: usize = 0;
        for (files, 0..) |path, i| {
            // readWhole fills the pack in place; only the length is recorded.
            const bytes = fsc.readWhole(view, view_buf, path, buf[off..]) orelse "";
            std.mem.writeInt(u32, buf[4 + 4 * i ..][0..4], @intCast(bytes.len), .little);
            off += bytes.len;
            if (bytes.len > 0) got += 1;
        }
        if (got == 0) {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(s.data[0]);
            return false;
        }
        h.fonts_shm = s.data[0];
        h.fonts_va = m.data[0];
        h.fonts_len = off;
        h.deriveFaceView(view, view_buf, prefix);
        return true;
    }

    /// The faces' views: `<prefix>scripts` and `<prefix>families`, each
    /// read-only, with one buffer of their own between them. Best effort:
    /// without the first, every script the system faces lack is boxes;
    /// without the second, a page's Arial is the next name in its list
    /// (in the end the system face), as in a browser without Arial.
    fn deriveFaceView(h: *Host, view: u64, view_buf: [*]u8, prefix: []const u8) void {
        var pb: [64]u8 = undefined;
        var fb: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "{s}scripts", .{prefix}) catch return;
        const fpath = std.fmt.bufPrint(&fb, "{s}{s}", .{ prefix, web.families.dir }) catch return;
        var views = [2]u64{
            fsc.fsDerive(view, view_buf, path, true) orelse 0,
            fsc.fsDerive(view, view_buf, fpath, true) orelse 0,
        };
        if (views[0] == 0) warnf(h.log, "webhost: no view of {s}: the scripts' faces stay unread", .{path});
        if (views[1] == 0) warnf(h.log, "webhost: no view of {s}: a page's Arial and the rest go unset", .{fpath});
        if (views[0] == 0 and views[1] == 0) return;
        const s = usys.shmCreate(shared.fs_buf_pages);
        const va: u64 = if (s.err != .ok) 0 else blk: {
            const m = usys.shmMap(s.data[0]);
            if (m.err != .ok) {
                _ = usys.capDrop(s.data[0]);
                break :blk 0;
            }
            break :blk m.data[0];
        };
        if (va == 0) {
            for (views) |v| if (v != 0) {
                _ = usys.capDrop(v);
            };
            return;
        }
        for (&views) |*v| if (v.* != 0) {
            if (usys.callTyped(shared.FsReq, shared.FsResp, v.*, .attach_buf, s.data[0]) != .ok) {
                _ = usys.capDrop(v.*);
                v.* = 0;
            }
        };
        _ = usys.capDrop(s.data[0]);
        if (views[0] == 0 and views[1] == 0) {
            _ = usys.shmUnmap(va);
            return;
        }
        h.face_view = views[0];
        h.family_view = views[1];
        h.face_view_buf = va;
    }

    const Read = struct { shm: u64, len: u64 };

    /// A face file from a view into a buffer of its own, read whole.
    fn readFace(h: *Host, v: u64, name: []const u8) ?Read {
        const buf: [*]u8 = @ptrFromInt(h.face_view_buf);
        const st = fsc.fsStat(v, buf, name) orelse {
            warnf(h.log, "webhost: no face {s}", .{name});
            return null;
        };
        if (st.size == 0 or st.size > 8 << 20) return null;
        const s = usys.shmCreate((st.size + 4095) / 4096);
        if (s.err != .ok) return null;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(s.data[0]);
            return null;
        }
        defer _ = usys.shmUnmap(m.data[0]);
        const dst = @as([*]u8, @ptrFromInt(m.data[0]))[0..@intCast(st.size)];
        const got = fsc.readWhole(v, buf, name, dst) orelse {
            _ = usys.capDrop(s.data[0]);
            warnf(h.log, "webhost: face {s} unreadable", .{name});
            return null;
        };
        logf(h.log, "webhost: face {s} read for the pages ({d} KB)", .{ name, got.len / 1024 });
        return .{ .shm = s.data[0], .len = got.len };
    }

    /// A script's face for a page: read on the first ask (once: a face
    /// that cannot be read is not tried again), then the same buffer for
    /// every page that asks. The bytes are charged once, to the shared
    /// buffers' account; a page pays the mapping.
    fn faceFor(h: *Host, n: u64) ?Read {
        if (n >= mosslib.script.Face.count) return null;
        const i: usize = @intCast(n);
        if (h.face_shm[i] != 0) return .{ .shm = h.face_shm[i], .len = h.face_len[i] };
        if (h.face_tried[i] or h.face_view == 0) return null;
        h.face_tried[i] = true;
        const face: mosslib.script.Face = @enumFromInt(i);
        if (face == .han) return null; // in the pack already
        const r = h.readFace(h.face_view, face.file()) orelse return null;
        h.face_shm[i] = r.shm;
        h.face_len[i] = @intCast(r.len);
        return r;
    }

    /// A named family's face for a page (`web.families.Face`, by index),
    /// as `faceFor`.
    fn familyFor(h: *Host, n: u64) ?Read {
        const face = web.families.Face.at(@intCast(@min(n, web.families.Face.count))) orelse return null;
        const i = face.index();
        if (h.family_shm[i] != 0) return .{ .shm = h.family_shm[i], .len = h.family_len[i] };
        if (h.family_tried[i] or h.family_view == 0) return null;
        h.family_tried[i] = true;
        var nb: [32]u8 = undefined;
        const r = h.readFace(h.family_view, face.file(&nb)) orelse return null;
        h.family_shm[i] = r.shm;
        h.family_len[i] = @intCast(r.len);
        return r;
    }

    /// Spawn a page from a staged `webpage` image with a `w` × `h`
    /// viewport (0 × 0 for a headless page). The page's first messages
    /// (its attaches) are served by `step`.
    pub fn spawn(h: *Host, stage_handle: u64, w: u32, height: u32) ?PageId {
        h.lock.acquire();
        defer h.lock.release();
        var idx: usize = 0;
        while (idx < max_pages and h.pages[idx].used) idx += 1;
        if (idx == max_pages) return null;
        const p = &h.pages[idx];
        const badge = h.next_badge;
        h.next_badge += 1;
        const minted = usys.chanMint(h.chan, badge);
        if (minted.err != .ok) return null;
        // A page just destroyed is reaped asynchronously and its memory
        // charged until then; a refusal for room is retried for a moment
        // before it is real.
        var sp = usys.spawn(h.spawner, stage_handle, wire.page_arg, minted.data[1], shared.SpawnFlags.grant_log, usys.kbLimits(page_kobj_kb, page_user_kb));
        var tries: usize = 0;
        while (sp.err == .no_space and tries < 50) : (tries += 1) {
            usys.sleepMs(20);
            sp = usys.spawn(h.spawner, stage_handle, wire.page_arg, minted.data[1], shared.SpawnFlags.grant_log, usys.kbLimits(page_kobj_kb, page_user_kb));
        }
        _ = usys.capDrop(minted.data[1]);
        if (sp.err != .ok) {
            warnf(h.log, "webhost: spawn refused: {s}", .{@tagName(sp.err)});
            return null;
        }
        resetDefaults(Page, p);
        p.used = true;
        p.badge = badge;
        p.ctl = sp.data[0];
        p.w = w;
        p.h = height;
        if (!h.pageBuffers(p)) {
            h.destroyLocked(@intCast(idx));
            return null;
        }
        return @intCast(idx);
    }

    /// A page's data buffer and, for a `w` × `h` viewport, its pixel
    /// buffer (and in relay mode the shadow of the frame the window last
    /// got). False when memory refused; what was made is the caller's to
    /// drop with the page.
    fn pageBuffers(h: *Host, p: *Page) bool {
        if (p.data_va == 0) {
            const d = usys.shmCreate(wire.data_pages);
            if (d.err != .ok) return false;
            const dm = usys.shmMap(d.data[0]);
            if (dm.err != .ok) {
                _ = usys.capDrop(d.data[0]);
                return false;
            }
            p.data_shm = d.data[0];
            p.data_va = dm.data[0];
            p.data_len = dm.data[1] * 4096;
        }
        if (p.w > 0 and p.h > 0) {
            p.tile = .{ .y = 0, .serial = 0, .above = 0, .below = 0, .ground = 0xffffff, .now = false };
            p.tile_next = null;
            p.buf_why_len = 0;
            // The tile's rows above and below, but for a page relayed to
            // another node (its rows ship as the viewport's). A buffer
            // that cannot be had (the account, no frames) is asked again
            // with half the sides, then none: the viewport alone, as
            // before the tile; never nothing in silence.
            var over: u32 = if (h.relay or p.remote != null or !h.tiles) 0 else overRows(p.w, p.h);
            while (true) {
                const why = h.pixelBuffers(p, over) orelse return true;
                const want = over;
                over = if (over > 64) over / 2 else 0;
                if (want == 0) {
                    const said: []const u8 = std.fmt.bufPrint(&p.buf_why, "no buffer of {d}x{d}: {s}", .{ p.w, p.h, why }) catch p.buf_why[0..0];
                    p.buf_why_len = said.len;
                    warnf(h.log, "webhost: page {d}: no buffer of {d}x{d}: {s}; the page cannot be shown", .{ p.badge, p.w, p.h, why });
                    return false;
                }
                warnf(h.log, "webhost: page {d}: no buffer of {d}x{d} (+{d} side rows): {s}; trying {d}{s}", .{ p.badge, p.w, p.h, want, why, over, if (over == 0) " (the viewport alone)" else "" });
            }
        }
        return true;
    }

    /// The two pixel buffers (and a relay's shadow) with `over` side rows;
    /// null when had, else why not, with nothing of them kept.
    fn pixelBuffers(h: *Host, p: *Page, over: u32) ?[]const u8 {
        p.over = over;
        const pages = (@as(u64, p.w) * (p.h + 2 * @as(u64, over)) * 4 + 4095) / 4096;
        if (pages > shared.display.shm_buffer_pages) return "larger than one shared buffer may be";
        const a = mapPages2(pages) orelse return "the first buffer was refused (the account, or no frames)";
        p.px_shm = a[0];
        p.px_va = a[1];
        // The second buffer, so a frame is never shown half-painted.
        const b = mapPages2(pages) orelse {
            h.dropPixels(p);
            return "the second buffer was refused (the account, or no frames)";
        };
        p.back_shm = b[0];
        p.back_va = b[1];
        p.front = 0;
        p.layer_state = .none;
        p.n_layers = 0;
        p.layers_next = null;
        if (h.relay) {
            const sh = mapPages(pages);
            if (sh == 0) {
                h.dropPixels(p);
                return "the relay's shadow was refused";
            }
            p.shadow_va = sh;
            p.shadow_len = pages * 4096;
        }
        return null;
    }

    /// A shared buffer of `pages`, mapped: its cap and address.
    fn mapPages2(pages: u64) ?[2]u64 {
        const sh = usys.shmCreate(pages);
        if (sh.err != .ok) return null;
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(sh.data[0]);
            return null;
        }
        return .{ sh.data[0], m.data[0] };
    }

    fn dropLayers(p: *Page) void {
        dropAtlas(p);
        p.n_layers = 0;
        p.layer_state = .none;
        p.layers_next = null;
    }

    fn dropAtlas(p: *Page) void {
        for (0..p.lay_n) |k| {
            if (p.lay_va[k] != 0) _ = usys.shmUnmap(p.lay_va[k]);
            if (p.lay_shm[k] != 0) _ = usys.capDrop(p.lay_shm[k]);
            p.lay_va[k] = 0;
            p.lay_shm[k] = 0;
        }
        p.lay_n = 0;
        p.lay_rows = 0;
    }

    /// The atlas made (again) with `rows` rows a half, its segments' buffers
    /// all made before the old ones go: false, and the old kept, when one
    /// cannot be had. The layers the window holds were painted into the
    /// old: it holds the frame where it is until the page's next.
    fn makeAtlas(h: *Host, p: *Page, rows: u32) bool {
        var shm: [wire.layer_segs_max]u64 = @splat(0);
        var va: [wire.layer_segs_max]u64 = @splat(0);
        const n = wire.layerSegs(p.w, rows);
        for (0..n) |k| {
            const sr: u64 = wire.layerSegRowsOf(p.w, rows, k);
            const pages = (@as(u64, p.w) * sr * 2 * 4 + 4095) / 4096;
            const lb = mapPages2(pages) orelse {
                for (0..k) |j| {
                    _ = usys.shmUnmap(va[j]);
                    _ = usys.capDrop(shm[j]);
                }
                warnf(h.log, "webhost: page {d}: no atlas of {d}x{d} ({d} segments) for its pinned layers; {s}", .{ p.badge, p.w, rows * 2, n, if (p.lay_n > 0) "it keeps the one it has" else "they move with the page" });
                return false;
            };
            shm[k] = lb[0];
            va[k] = lb[1];
        }
        dropAtlas(p);
        p.lay_shm = shm;
        p.lay_va = va;
        p.lay_n = n;
        p.lay_rows = rows;
        if (p.layer_state == .valid) p.layer_state = .stale;
        p.layers_next = null;
        return true;
    }

    fn dropPixels(h: *Host, p: *Page) void {
        _ = h;
        dropLayers(p);
        if (p.px_va != 0) _ = usys.shmUnmap(p.px_va);
        if (p.px_shm != 0) _ = usys.capDrop(p.px_shm);
        if (p.back_va != 0) _ = usys.shmUnmap(p.back_va);
        if (p.back_shm != 0) _ = usys.capDrop(p.back_shm);
        p.px_va = 0;
        p.px_shm = 0;
        p.back_va = 0;
        p.back_shm = 0;
        p.over = 0;
    }

    /// Why the page has no buffer to show (empty: it has one, or none
    /// was asked).
    pub fn bufferWhy(h: *Host, id: PageId) []const u8 {
        const p = &h.pages[id];
        return p.buf_why[0..p.buf_why_len];
    }

    /// Give a page a new viewport: a fresh pixel buffer of `w` × `h`
    /// (none for 0 × 0, a hidden page), the old one let go here — the
    /// page unmaps its side when it takes the `resize` command and asks
    /// for the new buffer.
    pub fn resize(h: *Host, id: PageId, w: u32, height: u32) bool {
        h.lock.acquire();
        defer h.lock.release();
        return h.resizeLocked(id, w, height);
    }

    fn resizeLocked(h: *Host, id: PageId, w: u32, height: u32) bool {
        const p = &h.pages[id];
        if (!p.used or p.dead) return false;
        if (p.w == w and p.h == height) return true;
        if (p.px_va != 0) _ = usys.shmUnmap(p.px_va);
        if (p.px_shm != 0) _ = usys.capDrop(p.px_shm);
        if (p.back_va != 0) _ = usys.shmUnmap(p.back_va);
        if (p.back_shm != 0) _ = usys.capDrop(p.back_shm);
        if (p.shadow_va != 0) _ = usys.shmUnmap(p.shadow_va);
        dropLayers(p);
        p.px_va = 0;
        p.px_shm = 0;
        p.back_va = 0;
        p.back_shm = 0;
        p.front = 0;
        p.shadow_va = 0;
        p.shadow_len = 0;
        p.dmg = null;
        p.w = w;
        p.h = height;
        // Without pixel buffers (logged, and said in the leaf: `bufferWhy`)
        // the page is still told its size, and lays out with none.
        _ = h.pageBuffers(p);
        return h.sendLocked(id, .{ .resize = .{ .w = w, .h = height } });
    }

    /// Destroy a page's domain and drop everything held for it.
    pub fn destroy(h: *Host, id: PageId) void {
        // What its storage changed reaches the disk before it goes; its
        // sessionStorage and its storage events go with it.
        if (h.sites) |st| {
            webstore.flush(st, true);
            if (h.pages[id].used) webstore.pageGone(st, id, h.pages[id].badge, false);
        }
        h.lock.acquire();
        defer h.lock.release();
        const badge = h.pages[id].badge;
        h.destroyLocked(id);
        // The pump owns its relay buffer through IPC and record replay.
        // Wait without the lock so it can send bye and release the slot
        // before the window's process exits and kills the pump thread.
        while (h.pages[id].used and h.pages[id].badge == badge and h.pages[id].remote != null and h.pages[id].remote.?.closing) {
            h.lock.release();
            usys.sleepMs(10);
            h.lock.acquire();
        }
    }

    fn destroyLocked(h: *Host, id: PageId) void {
        const p = &h.pages[id];
        if (!p.used) return;
        if (p.remote) |*r| {
            // The pump owns the session during IPC and record replay;
            // it finishes destruction before releasing the page slot.
            if (r.pumping) {
                r.closing = true;
                return;
            }
            h.remoteClose(id);
            return;
        }
        h.broker_lock.acquire();
        h.brokerCancel(&p.client);
        h.dropParked(&p.client);
        h.clearExitLocked(&p.client);
        h.broker_lock.release();
        webfetch.dropPage(h, id);
        if (p.ctl != 0) {
            _ = usys.domainDestroy(p.ctl);
            // Its memory comes back when the kernel reaps it, which is
            // after the control cap goes; waiting for the death first
            // keeps a spawn right after this from being refused for room
            // (and retried) in the common case.
            var polls: usize = 0;
            while (polls < 100) : (polls += 1) {
                const st = usys.domainStat(p.ctl);
                if (st.err != .ok or st.data[0] == @intFromEnum(shared.DomainState.dead)) break;
                usys.sleepMs(10);
            }
        }
        if (p.data_va != 0) _ = usys.shmUnmap(p.data_va);
        if (p.data_shm != 0) _ = usys.capDrop(p.data_shm);
        if (p.px_va != 0) _ = usys.shmUnmap(p.px_va);
        if (p.px_shm != 0) _ = usys.capDrop(p.px_shm);
        if (p.back_va != 0) _ = usys.shmUnmap(p.back_va);
        if (p.back_shm != 0) _ = usys.capDrop(p.back_shm);
        if (p.shadow_va != 0) _ = usys.shmUnmap(p.shadow_va);
        dropLayers(p);
        if (p.twin_va != 0) _ = usys.shmUnmap(p.twin_va);
        if (p.out_va != 0) _ = usys.shmUnmap(p.out_va);
        if (p.ctl != 0) _ = usys.capDrop(p.ctl);
        resetDefaults(Page, p);
    }

    pub fn deinit(h: *Host) void {
        for (0..max_pages) |i| h.destroy(@intCast(i));
        webfetch.stop(h);
        // The browser closes: what waits is written, session cookies go.
        if (h.sites) |st| webstore.close(st);
        h.pump_stop.store(true, .release);
        if (h.pump_up) while (!h.pump_done.load(.acquire)) usys.sleepMs(10);
        if (h.fonts_va != 0) _ = usys.shmUnmap(h.fonts_va);
        if (h.fonts_shm != 0) _ = usys.capDrop(h.fonts_shm);
        for (h.face_shm) |c| if (c != 0) {
            _ = usys.capDrop(c);
        };
        for (h.family_shm) |c| if (c != 0) {
            _ = usys.capDrop(c);
        };
        if (h.face_view_buf != 0) _ = usys.shmUnmap(h.face_view_buf);
        if (h.face_view != 0) _ = usys.capDrop(h.face_view);
        if (h.family_view != 0) _ = usys.capDrop(h.family_view);
        if (h.lz_va != 0) _ = usys.shmUnmap(h.lz_va);
        h.lz_va = 0;
        // The pump no longer accesses this host. Its stack stays mapped
        // until domain exit: its final return/thread-exit still uses it.
        if (h.chan_b != 0) _ = usys.capDrop(h.chan_b);
        if (h.chan != 0) _ = usys.capDrop(h.chan);
        if (h.notif != 0) _ = usys.capDrop(h.notif);
        const log, const spawner, const net = .{ h.log, h.spawner, h.net };
        resetDefaults(Host, h);
        h.log = log;
        h.spawner = spawner;
        h.net = net;
    }

    pub fn page(h: *Host, id: PageId) *Page {
        return &h.pages[id];
    }

    /// Map `pages` pages for the host's life (a buffer, a stack).
    fn mapPages(pages: u64) u64 {
        const sh = usys.shmCreate(pages);
        if (sh.err != .ok) return 0;
        const m = usys.shmMap(sh.data[0]);
        _ = usys.capDrop(sh.data[0]); // the mapping keeps its own ref
        return if (m.err == .ok) m.data[0] else 0;
    }

    fn ensureLz(h: *Host) bool {
        if (h.lz_va == 0) h.lz_va = mapPages((2 * lz_max + 4095) / 4096);
        return h.lz_va != 0;
    }
    fn lzIn(h: *Host) []u8 {
        return @as([*]u8, @ptrFromInt(h.lz_va))[0..lz_max];
    }
    fn lzOut(h: *Host) []u8 {
        return @as([*]u8, @ptrFromInt(h.lz_va))[lz_max .. 2 * lz_max];
    }

    fn byBadge(h: *Host, badge: u64) ?PageId {
        for (h.pages, 0..) |p, i| if (p.used and p.badge == badge) return @intCast(i);
        return null;
    }

    /// Queue a command for a page; a page waiting on `next` gets it now.
    pub fn send(h: *Host, id: PageId, cmd: Command) bool {
        h.lock.acquire();
        defer h.lock.release();
        return h.sendLocked(id, cmd);
    }

    fn sendLocked(h: *Host, id: PageId, cmd: Command) bool {
        return h.sendTagged(id, cmd, 0, false);
    }

    /// A scroll the window may show at once (`shown`) or must leave to
    /// the page (a wheel listener may cancel it): named by a serial the
    /// page acknowledges in its `tile`, and remembered until it does.
    pub fn sendScroll(h: *Host, id: PageId, dy: i64, shown: bool) bool {
        h.lock.acquire();
        defer h.lock.release();
        const p = &h.pages[id];
        if (!p.used or p.dead) return false;
        p.scroll_serial = (p.scroll_serial +% 1) & 0xff_ffff;
        if (p.scroll_serial == 0) p.scroll_serial = 1;
        if (p.n_pend == p.pend.len) {
            // The page has taken none of the last 32: the oldest folds
            // into the next (it is shown or not as that one is).
            p.pend[1].dy += p.pend[0].dy;
            for (1..p.n_pend) |i| p.pend[i - 1] = p.pend[i];
            p.n_pend -= 1;
        }
        p.pend[p.n_pend] = .{ .serial = p.scroll_serial, .dy = dy, .shown = shown, .at = usys.nowMs() };
        p.n_pend += 1;
        return h.sendTagged(id, .{ .scroll = dy }, p.scroll_serial, shown);
    }

    /// A scroll left to the page whose wait ran out: the window shows it
    /// now, and the page, when it takes it, may no longer cancel it.
    pub fn showScroll(h: *Host, id: PageId, serial: u32) void {
        h.lock.acquire();
        defer h.lock.release();
        const p = &h.pages[id];
        for (p.pend[0..p.n_pend]) |*e| if (e.serial == serial) {
            e.shown = true;
        };
        for (p.queue[0..p.qlen]) |*q| if (q.cmd == .scroll and q.serial == serial) {
            q.shown = true;
        };
    }

    fn sendTagged(h: *Host, id: PageId, cmd: Command, fold_serial: u32, fold_shown: bool) bool {
        const p = &h.pages[id];
        if (!p.used or p.dead) return false;
        // Input the page has not taken yet folds together: scrolls add up
        // and a pointer move replaces the move before it — a wheel under a
        // slow repaint filled the queue and dropped what came after
        // (2026-09-23).
        if (cmd == .scroll or (cmd == .pointer and cmd.pointer.kind == .move) or cmd == .idle or cmd == .tick) {
            var i = p.qlen;
            while (i > 0) {
                i -= 1;
                const q = &p.queue[i].cmd;
                if (cmd == .scroll and q.* == .scroll and p.queue[i].shown == fold_shown) {
                    q.scroll += cmd.scroll;
                    p.queue[i].serial = fold_serial;
                    return true;
                }
                if (cmd == .pointer and q.* == .pointer and q.pointer.kind == .move) {
                    q.* = cmd;
                    return true;
                }
                if (cmd == .idle and q.* == .idle) return true;
                if (cmd == .tick and q.* == .tick) return true;
                // Anything else in between — a press, a load, a resize, a
                // key — keeps its place: input folds only across input
                // that folds.
                if (q.* != .scroll and q.* != .idle and q.* != .tick and !(q.* == .pointer and q.pointer.kind == .move)) break;
            }
        }
        if (p.qlen == p.queue.len) {
            warnf(h.log, "webhost: page {d}: command queue full; {s} dropped", .{ id, @tagName(cmd) });
            return false;
        }
        // A command's text lives in the page's slot for its kind, not in
        // the caller's memory; a newer load or find supersedes a queued
        // one, which leaves the queue.
        var stored = cmd;
        if (cmd == .load or cmd == .find or cmd == .dump or cmd == .paste) {
            const slot: usize = switch (cmd) {
                .load => 0,
                .find => 1,
                .dump => 2,
                else => 3,
            };
            const text = switch (cmd) {
                .load => |t| t,
                .find => |f| f.text,
                .dump => |d| d.select,
                else => cmd.paste,
            };
            var i: usize = 0;
            while (i < p.qlen) {
                if (std.meta.activeTag(p.queue[i].cmd) == std.meta.activeTag(cmd)) {
                    for (i + 1..p.qlen) |j| p.queue[j - 1] = p.queue[j];
                    p.qlen -= 1;
                } else i += 1;
            }
            p.text_len[slot] = @min(text.len, p.texts[slot].len);
            @memcpy(p.texts[slot][0..p.text_len[slot]], text[0..p.text_len[slot]]);
            stored = switch (cmd) {
                .load => .{ .load = "" },
                .find => |f| .{ .find = .{ .text = "", .index = f.index } },
                .dump => |d| .{ .dump = .{ .what = d.what, .select = "" } },
                else => .{ .paste = "" },
            };
        }
        p.queue[p.qlen] = .{ .cmd = stored, .serial = fold_serial, .shown = fold_shown, .at = usys.nowMs() };
        p.qlen += 1;
        if (p.parked) |token| {
            p.parked = null;
            h.answerNext(id, token);
        }
        return true;
    }

    fn answerNext(h: *Host, id: PageId, token: u64) void {
        const p = &h.pages[id];
        const q = &p.queue[0];
        p.busy_since = usys.nowMs();
        p.busy_cmd = @tagName(q.cmd);
        const rep: wire.HostResp = switch (q.cmd) {
            .load => blk: {
                p.nav_user = true;
                const url_slice = p.texts[0][0..p.text_len[0]];
                const n = @min(url_slice.len, p.data_len);
                @memcpy(p.data()[0..n], url_slice[0..n]);
                break :blk .{ .load = .{ .off = 0, .len = n } };
            },
            .scroll => |dy| .{ .scroll = .{ .dy = @bitCast(dy), .serial = q.serial, .shown = @intFromBool(q.shown) } },
            .pointer => |pt| .{ .pointer = .{ .kind = @intFromEnum(pt.kind), .x = pt.x, .y = pt.y } },
            .key => |k| .{ .key = .{ .code = k.code, .ch = k.ch, .word = k.word } },
            .dump => |d| blk: {
                const text = p.texts[2][0..p.text_len[2]];
                const n = @min(text.len, p.data_len);
                @memcpy(p.data()[0..n], text[0..n]);
                break :blk .{ .dump = .{ .what = @intFromEnum(d.what), .len = n } };
            },
            .resize => |r| .{ .resize = .{ .w = r.w, .h = r.h } },
            .find => |f| blk: {
                const text = p.texts[1][0..p.text_len[1]];
                const n = @min(text.len, p.data_len);
                @memcpy(p.data()[0..n], text[0..n]);
                break :blk .{ .find = .{ .len = n, .index = f.index } };
            },
            .paste => blk: {
                const text = p.texts[3][0..p.text_len[3]];
                const n = @min(text.len, p.data_len);
                @memcpy(p.data()[0..n], text[0..n]);
                break :blk .{ .paste = .{ .len = n } };
            },
            .zoom => |z| .{ .zoom = .{ .percent = z } },
            .theme => |t| .{ .theme = .{ .flags = t } },
            .idle => .idle,
            .tick => .tick,
            .scripts => |on| .{ .scripts = .{ .on = if (on) 1 else 0 } },
            .stop => .stop,
            .traverse => |d| .{ .traverse = .{ .delta = @bitCast(d) } },
            .storage_event => if (h.sites) |st| (webstore.takeEvent(st, id, p.data()) orelse .idle) else .idle,
        };
        // Shift the queue.
        for (1..p.qlen) |i| p.queue[i - 1] = p.queue[i];
        p.qlen -= 1;
        const e = usys.replyTypedTo(wire.HostResp, h.chan, rep, 0, token);
        if (e != .ok) warnf(h.log, "webhost: page {d}: answering {s} with token {x} failed: {s}", .{ id, @tagName(rep), token, @tagName(e) });
    }

    fn isResolveFailure(why: []const u8) bool {
        return std.mem.indexOf(u8, why, "resolve") != null or std.mem.indexOf(u8, why, "nxdomain") != null;
    }

    /// Every reply names its caller: with a page parked on `next`, a
    /// reply without a token would answer the wrong call.
    pub fn reply(h: *Host, rep: wire.HostResp, cap: u64) void {
        _ = usys.replyTypedTo(wire.HostResp, h.chan, rep, cap, h.cur_token);
    }

    /// Serve one message from any page — or hand over what the pump
    /// posted for a remote page, which the pump's notification wakes
    /// this thread for.
    pub fn step(h: *Host) Step {
        // A page is idle and storage is waiting to be written: now,
        // holding no lock the window takes.
        if (h.sites) |st| if (webstore.dirty(st)) {
            webstore.flush(st, h.flush_ready);
            h.flush_ready = false;
        };
        if (h.takePosted()) |e| return e;
        var live = false;
        for (h.pages) |p| if (p.used and !p.dead) {
            live = true;
        };
        if (!live) return .idle;
        if (!h.bound and h.notif != 0) {
            // Bound to this thread, the serving one: `step` runs here only.
            h.bound = usys.notifyBind(h.notif) == .ok;
        }
        const r = usys.recvMsg(h.chan);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(h.notif); // take the bits
            return h.takePosted() orelse .{ .served = 0 };
        }
        h.lock.acquire();
        defer h.lock.release();
        if (r.err == .client_dead) {
            const id = h.byBadge(r.badge) orelse return .stale;
            warnf(h.log, "webhost: page {d} died (badge {d})", .{ id, r.badge });
            h.pages[id].dead = true;
            h.sayUncommitted(id);
            h.broker_lock.acquire();
            h.brokerCancel(&h.pages[id].client);
            h.dropParked(&h.pages[id].client); // a dead page keeps no socket open
            h.broker_lock.release();
            webfetch.dropPage(h, id);
            return .{ .dead = id };
        }
        if (r.err != .ok) {
            warnf(h.log, "webhost: recv failed: {s}", .{@tagName(r.err)});
            return .{ .failed = r.err };
        }
        h.cur_token = r.token;
        const id = h.byBadge(r.badge) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            h.reply(.none, 0);
            return .stale;
        };
        if (r.cap != 0) _ = usys.capDrop(r.cap); // a page sends no caps
        const p = &h.pages[id];
        p.heard_ms = usys.nowMs();
        const req = shared.decodeMsg(wire.PageReq, r.data) orelse {
            h.reply(.none, 0);
            return .{ .served = id };
        };
        switch (req) {
            .attach_data => h.reply(.{ .data_buf = .{ .pages = wire.data_pages } }, p.data_shm),
            .attach_pixels => if (p.px_shm != 0) h.reply(.{ .pixels = .{ .w = p.w, .h = p.h, .over = p.over } }, p.px_shm) else h.reply(.none, 0),
            .attach_back => if (p.back_shm != 0) h.reply(.{ .pixels = .{ .w = p.w, .h = p.h, .over = p.over } }, p.back_shm) else h.reply(.none, 0),
            .attach_layers => |q| {
                // The pinned layers' atlas, made when a page with a tile
                // first has pinned boxes (most pages never ask), as large
                // as they need (`wire.layerRows`: two views at most), and
                // again larger when they need more: segments of shared
                // buffers, two halves each, one a frame. Without it the
                // window moves pinned boxes with the page, as before, and
                // says so.
                if (p.over > 0 and p.px_va != 0) {
                    const rows = wire.layerRows(p.w, p.h, q.rows);
                    if (rows > p.lay_rows) _ = h.makeAtlas(p, rows);
                }
                if (q.seg < p.lay_n) h.reply(.{ .pixels = .{ .w = p.w, .h = p.lay_rows, .over = wire.layerSegRows(p.w) } }, p.lay_shm[q.seg]) else h.reply(.none, 0);
            },
            .attach_fonts => if (h.fonts_shm != 0) h.reply(.{ .fonts = .{ .len = h.fonts_len } }, h.fonts_shm) else h.reply(.none, 0),
            .attach_face => |q| if (h.faceFor(q.face)) |f| h.reply(.{ .fonts = .{ .len = f.len } }, f.shm) else h.reply(.none, 0),
            .attach_family => |q| if (h.familyFor(q.face)) |f| h.reply(.{ .fonts = .{ .len = f.len } }, f.shm) else h.reply(.none, 0),
            .next => {
                h.flush_ready = true;
                p.busy_since = 0;
                p.asked_ms = p.heard_ms;
                // A page with nothing else to do takes its news before it
                // waits (input first, unless the news has waited a frame).
                const m = webfetch.news(h, id);
                if (m != null and (p.qlen == 0 or p.newsOverdue())) {
                    p.newsGiven(true);
                    h.reply(.{ .fetches = .{ .mask = m.? } }, 0);
                } else if (p.qlen > 0) {
                    if (m == null) p.newsGiven(false);
                    h.answerNext(id, r.token);
                } else {
                    p.newsGiven(false);
                    p.parked = r.token;
                }
            },
            // The page looks for input between its own tasks: a command
            // if one waits, else `none` at once. It is working, not
            // waiting: the watchdog counts from here. Its news comes
            // between: input first, but news never waits more than a
            // frame behind a stream of it (the board's pointer moves held
            // a script's body for 46 s, 2026-12-20), and never twice in
            // a row — the page's own tasks and frames have their turn.
            .poll => {
                p.asked_ms = p.heard_ms;
                const m = webfetch.news(h, id);
                if (m != null and !p.news_last and (p.qlen == 0 or p.newsOverdue())) {
                    p.newsGiven(true);
                    h.reply(.{ .fetches = .{ .mask = m.? } }, 0);
                } else if (p.qlen > 0) {
                    if (m == null) p.newsGiven(false);
                    p.news_last = false;
                    h.answerNext(id, r.token);
                } else {
                    if (m == null) p.newsGiven(false);
                    p.news_last = false;
                    p.busy_since = p.heard_ms;
                    p.busy_cmd = "its own tasks";
                    h.reply(.none, 0);
                }
            },
            .open => |o| if (h.relay) h.relayOpen(id, o.off, o.len, o.flags) else {
                h.ioUnlocked();
                defer h.ioDone();
                h.open(id, o.off, o.len, o.flags);
            },
            .read => |rd| if (h.relay) h.relayRead(p, rd.max) else {
                h.ioUnlocked();
                defer h.ioDone();
                h.read(id, rd.max);
            },
            .cancel => {
                if (h.relay) _ = h.outPut(p, .cancel, "", "") else {
                    h.broker_lock.acquire();
                    defer h.broker_lock.release();
                    h.brokerCancel(&p.client);
                }
                h.reply(.ok, 0);
            },
            .storage => |s| if (h.relay) h.relayStorage(p, s.op, s.key_len, s.value_len) else h.storageReq(id, s.op, s.key_len, s.value_len),
            .fetch_start => |q| webfetch.start(h, id, q.off, q.len, q.flags),
            .fetch_take => |q| webfetch.take(h, id, q.id, q.max, q.wait),
            .fetch_drop => |q| webfetch.drop(h, id, q.id, q.keep),
            .event => |e| {
                const kind = std.enums.fromInt(wire.Event, e.kind) orelse {
                    h.reply(.ok, 0);
                    return .{ .served = id };
                };
                h.noteEvent(p, kind, e.a, e.b);
                // In relay mode a dump holds the page's call until the
                // text has streamed to the window.
                if (!(h.relay and h.relayEvent(p, kind, e.a, e.b))) h.reply(.ok, 0);
                return .{ .event = .{ .page = id, .kind = kind, .a = e.a, .b = e.b } };
            },
        }
        return .{ .served = id };
    }

    /// Within `step`, holding `lock`: trade it for the broker's for a
    /// page's open or read, which may wait on the network. The page's
    /// slot cannot go meanwhile (`destroy` takes the broker's lock too).
    fn ioUnlocked(h: *Host) void {
        h.broker_lock.acquire();
        h.lock.release();
    }

    /// And back: the broker's let go before `lock` is taken again (the
    /// order everywhere else is `lock`, then the broker's).
    fn ioDone(h: *Host) void {
        h.broker_lock.release();
        h.lock.acquire();
    }

    // ------------------------------------------------------- storage

    /// The origin of the document this host served page `p` (its
    /// `doc`, recorded from the navigation the host itself opened), into
    /// `buf`; null for an opaque origin (an error page, no document yet,
    /// a scheme with no host). Never the page's word: a page reports its
    /// URL (`url` events: `pushState`, a fragment), and a compromised one
    /// could report anything.
    pub fn docOrigin(p: *const Page, buf: []u8) ?[]const u8 {
        return originOf(p.doc[0..p.doc_len], buf);
    }

    pub fn originOf(url: []const u8, buf: []u8) ?[]const u8 {
        if (url.len == 0) return null;
        var fba = std.heap.FixedBufferAllocator.init(buf);
        // Only the scheme and authority are parsed: the whole of a long
        // URL did not fit the caller's buffer, the parse failed, and a
        // same-origin request with a long query was "of no origin", so
        // cross-origin, so refused for want of a CORS header: a site's
        // own feed request, on the Pi (2026-12-19).
        const u = web.url.parse(fba.allocator(), mosslib.web.cookies.originText(url), null) catch return null;
        const o = u.origin(fba.allocator()) catch return null;
        if (std.mem.eql(u8, o, "null")) return null;
        return o;
    }

    /// The document's URL for what depends on its path (`document.cookie`,
    /// a `storage` event's `url`): the page's own report when it is of
    /// the same origin as the document the host served (`pushState`
    /// moves within an origin), else the host's record.
    pub fn docUrl(p: *const Page) []const u8 {
        return mosslib.web.cookies.documentUrl(p.doc[0..p.doc_len], p.urlText());
    }

    /// The host served page `p` a document from `url` (a navigation's
    /// final URL), or none (`url` empty: an error page, which has an
    /// opaque origin and no storage).
    fn noteDocument(p: *Page, url: []const u8) void {
        p.doc_len = @min(url.len, p.doc.len);
        @memcpy(p.doc[0..p.doc_len], url[0..p.doc_len]);
        p.doc_policy = .default;
        for (&p.frames) |*f| f.live = false;
    }

    /// The URL of the page's document `slot` as the host recorded it
    /// (0: the page's own; a frame's: the navigation it admitted), or
    /// empty for none (an error page, a slot not loaded).
    pub fn docOf(p: *const Page, slot: u4) []const u8 {
        if (slot == 0) return docUrl(p);
        const f = &p.frames[slot];
        return if (f.live) f.urlText() else "";
    }

    /// Whether every document from `slot` up to the top is same-site
    /// with the top (RFC 6265bis §5.2.1: the "site for cookies" of a
    /// nested document is the top's only when the whole chain is).
    fn chainSameSite(p: *const Page, slot: u4) bool {
        const top = p.doc[0..p.doc_len];
        var s = slot;
        var n: usize = 0;
        while (s != 0 and n < wire.max_frames) : (n += 1) {
            const f = &p.frames[s];
            if (!f.live or !mosslib.web.cookies.sameSite(top, f.urlText())) return false;
            s = f.parent;
        }
        return true;
    }

    /// Whether a document from `url` may be shown in frame slot `parent`'s
    /// document and its ancestors, by the answer's headers the client
    /// kept (`Client.xfo`, `Client.csp`).
    fn frameVerdict(p: *const Page, c: *const Client, parent: u4, url: []const u8) web.framing.Verdict {
        var anc: [wire.max_frames + 1][]const u8 = undefined;
        var n: usize = 0;
        var s = parent;
        while (n < wire.max_frames) {
            anc[n] = if (s == 0) p.doc[0..p.doc_len] else p.frames[s].urlText();
            n += 1;
            if (s == 0) break;
            s = p.frames[s].parent;
        }
        const csps = [_][]const u8{c.csp[0..c.csp_len]};
        return web.framing.framing(if (c.has_xfo) c.xfo[0..c.xfo_len] else null, if (c.csp_len > 0) &csps else &.{}, url, anc[0..n]);
    }

    /// Whom a storage operation of document `slot` is for: its origin
    /// (null: opaque), URL and the top-level document's URL (for the
    /// third-party rule), by the host's record. A frame of another site
    /// than the top's gets its storage partitioned by the top's site
    /// (as current browsers do: Chrome, Firefox and Safari key a
    /// third-party frame's storage by the top-level site), under a name
    /// that still groups it with its own site in Settings.
    const StorageWho = struct { origin: ?[]const u8, url: []const u8, top: []const u8 };
    fn storageFor(p: *const Page, slot: u4, obuf: []u8) StorageWho {
        if (slot == 0) return .{ .origin = docOrigin(p, obuf), .url = docUrl(p), .top = "" };
        const url = docOf(p, slot);
        const top = p.doc[0..p.doc_len];
        // The URL is parsed in a scratch of its own (a widget's long
        // query did not fit half the caller's buffer, and its storage
        // was refused, 2026-12-19); the origin is copied out.
        var pb: [8192]u8 = undefined;
        const o_tmp = originOf(url, &pb) orelse return .{ .origin = null, .url = "", .top = top };
        if (o_tmp.len > obuf.len / 2) return .{ .origin = null, .url = "", .top = top };
        @memcpy(obuf[0..o_tmp.len], o_tmp);
        const o = obuf[0..o_tmp.len];
        if (chainSameSite(p, slot)) return .{ .origin = o, .url = url, .top = top };
        var hb: [256]u8 = undefined;
        const t = mosslib.web.cookies.target(top, &hb) orelse return .{ .origin = null, .url = url, .top = top };
        const name = std.fmt.bufPrint(obuf[obuf.len / 2 ..], "{s}/partitioned-by/{s}", .{ o, mosslib.web.cookies.site(t.host) }) catch return .{ .origin = null, .url = url, .top = top };
        return .{ .origin = name, .url = url, .top = top };
    }

    fn storageReq(h: *Host, id: PageId, op_raw: u64, key_len_raw: u64, value_len_raw: u64) void {
        const p = &h.pages[id];
        const d = p.data();
        const o_op = std.enums.fromInt(wire.StorageOp, op_raw & 0xff) orelse return h.refuse(.bad_url);
        // `key_at` names an index and `get_from` an offset where the
        // lengths go; the rest carry a key and a value in the buffer.
        const by_index = o_op == .key_at;
        const key_len: usize = if (by_index) 0 else @intCast(@min(key_len_raw, d.len));
        const value_len: usize = if (o_op == .get_from) 0 else @intCast(@min(value_len_raw, d.len - key_len));
        const arg: u64 = if (by_index) key_len_raw else value_len_raw;
        var out: webstore.Out = undefined;
        var change: ?webstore.Change = null;
        var obuf: [1024]u8 = undefined;
        // The document asking: the page's own, or a frame the host
        // loaded for it (`storageFor`: by the host's record).
        const slot: u4 = @truncate(op_raw >> wire.storage_frame_shift);
        const who = storageFor(p, slot, &obuf);
        const origin = who.origin;
        const st = webstore.ensure(h) orelse return h.refuse(.memory);
        // The key and value are read where they lie: the page waits in
        // this call, and a page that wrote over them meanwhile would
        // only spoil its own write. A key the answer overwrites is done
        // with by then.
        var kbuf: [4096]u8 = undefined;
        const key: []const u8 = if (key_len <= kbuf.len) blk: {
            @memcpy(kbuf[0..key_len], d[0..key_len]);
            break :blk kbuf[0..key_len];
        } else d[0..key_len];
        out = webstore.op(st, .{ .page = id, .badge = p.badge, .origin = origin, .url = who.url, .top = who.top, .page_is_frame = slot != 0 }, op_raw & 0xffff, arg, key, d[key_len .. key_len + value_len], d, &change);
        if (change) |c| h.storageChanged(id, origin.?, c);
        switch (out) {
            .ok => h.reply(.ok, 0),
            .none => h.reply(.none, 0),
            .count => |n| h.reply(.{ .count = .{ .n = n } }, 0),
            .text => |n| h.reply(.{ .text = .{ .len = n } }, 0),
            .refused => |code| h.refuse(code),
        }
    }

    /// A page changed its origin's `localStorage`: every other page of
    /// this host showing a document of that origin hears a `storage`
    /// event (HTML §12.2.4: other documents, never the one that wrote).
    fn storageChanged(h: *Host, from: PageId, origin: []const u8, c: webstore.Change) void {
        const st = h.sites orelse return;
        var to: [max_pages]u8 = undefined;
        var n: usize = 0;
        for (&h.pages, 0..) |*q, i| {
            if (i == from or !q.used or q.dead) continue;
            var ob: [1024]u8 = undefined;
            const o = docOrigin(q, &ob) orelse continue;
            if (!std.mem.eql(u8, o, origin)) continue;
            to[n] = @intCast(i);
            n += 1;
        }
        webstore.notify(st, to[0..n], docUrl(&h.pages[from]), c);
        for (to[0..n]) |i| _ = h.sendLocked(i, .storage_event);
    }

    fn noteEvent(h: *Host, p: *Page, kind: wire.Event, a: u64, b: u64) void {
        _ = h;
        const d = p.data();
        switch (kind) {
            .title => {
                p.title_len = @min(@min(a, d.len), p.title.len);
                @memcpy(p.title[0..p.title_len], d[0..p.title_len]);
            },
            .url => {
                p.url_len = @min(@min(a, d.len), p.url.len);
                @memcpy(p.url[0..p.url_len], d[0..p.url_len]);
            },
            .hover => {
                p.hover_len = @min(@min(a, d.len), p.hover.len);
                @memcpy(p.hover[0..p.hover_len], d[0..p.hover_len]);
            },
            .load => {
                p.load_state = std.enums.fromInt(wire.LoadState, a) orelse .failed;
                p.load_code = b;
            },
            .ended => {
                p.end_len = @min(@min(a, d.len), p.end_reason.len);
                @memcpy(p.end_reason[0..p.end_len], d[0..p.end_len]);
            },
            .commit => {
                p.commits += 1;
                if (p.tile_next) |t| {
                    applyTile(p, t);
                    p.tile_next = null;
                }
                if (p.layers_next) |nx| {
                    applyLayers(p, nx);
                    p.layers_next = null;
                }
                p.commit_work_us = shared.unpackLo(a);
                p.commit_at = usys.cycles();
                // A page names the buffer its frame is in; a remote page's
                // pieces land in the one buffer its window-side record has.
                if (p.remote == null) p.front = @intCast(shared.unpackHi(a) & 1);
            },
            .extent => p.extent = a,
            .dumped => {
                p.dumped_len = @min(a, d.len);
                p.dumped_cut = b != 0;
            },
            .download => {
                p.note_len = @min(@min(a, d.len), p.note.len);
                p.note2_len = @min(@min(b, d.len -| a), p.note.len - p.note_len);
                @memcpy(p.note[0 .. p.note_len + p.note2_len], d[0 .. p.note_len + p.note2_len]);
            },
            .selection, .focus => {
                p.note_len = @min(@min(a, d.len), p.note.len);
                p.note2_len = 0;
                @memcpy(p.note[0..p.note_len], d[0..p.note_len]);
                if (kind == .focus) {
                    p.focus_rect = b;
                    p.focus_kind_len = @min(p.note_len, p.focus_kind.len);
                    @memcpy(p.focus_kind[0..p.focus_kind_len], p.note[0..p.focus_kind_len]);
                }
            },
            .found => {
                p.found_count = a;
                p.found_index = b;
            },
            .want_idle => {}, // the host's runtime answers it, not the record
            .wake => p.wake_at = usys.nowMs() + a,
            .tile => {
                const t = wire.unpackTile(a, b);
                if (t.now) applyTile(p, t) else p.tile_next = t;
            },
            .layers => {
                var nx: LayersNext = .{ .state = std.enums.fromInt(mosslib.web.scroll.PinnedState, @as(u8, @truncate(b))) orelse .smear, .n = 0, .layers = undefined };
                const n = @min(@min(a, d.len) / wire.layer_bytes, nx.layers.len);
                for (0..n) |i| {
                    const wl = wire.unpackLayer(d[i * wire.layer_bytes ..][0..wire.layer_bytes]);
                    nx.layers[i] = .{ .x = wl.x, .y = wl.y, .w = wl.w, .h = wl.h, .lo = wl.lo, .hi = wl.hi, .kind = if (wl.in_place) .in_place else .alpha, .under_h = wl.under_h };
                }
                nx.n = n;
                if (b >> 63 != 0) applyLayers(p, nx) else p.layers_next = nx;
            },
            .scrolling => {
                const n = @min(@min(a, d.len) / 16, p.scrollers.len);
                p.scrollers_cut = a / 16 > n;
                for (0..n) |i| p.scrollers[i] = wire.unpackScroller(std.mem.readInt(u64, d[i * 16 ..][0..8], .little), std.mem.readInt(u64, d[i * 16 + 8 ..][0..8], .little));
                p.n_scrollers = n;
                p.wheel_cancels = b & 1 != 0;
                p.keys_listened = b & 2 != 0;
            },
        }
    }

    /// The frame's layers, and where their strips lie in the atlas (the
    /// page's own packing, `scroll.pack`): a layer list that does not fit
    /// is not the page's, and the window moves everything.
    fn applyLayers(p: *Page, nx: LayersNext) void {
        p.layer_state = nx.state;
        p.n_layers = nx.n;
        @memcpy(p.layers[0..nx.n], nx.layers[0..nx.n]);
        // Where their strips lie is the page's packing (`scroll.pack`),
        // worked out again where they are composed.
        // Layers with pieces in an atlas the window does not have are not
        // the page's (opaque ones in place need none).
        if (nx.state == .valid and p.lay_n == 0) for (p.layers[0..p.n_layers]) |ly| if (ly.pieces() > 0) {
            p.layer_state = .smear;
        };
    }

    /// The page's tile, and with it what of the window's scrolls it took:
    /// those up to its serial are in its offset now.
    fn applyTile(p: *Page, t: wire.Tile) void {
        p.tile = t;
        if (t.serial == 0) return;
        var k: usize = 0;
        while (k < p.n_pend) : (k += 1) {
            // Serials wrap at 24 bits: taken when not ahead of the page's.
            const ahead = (p.pend[k].serial -% t.serial) & 0xff_ffff;
            if (ahead != 0 and ahead < 0x80_0000) break;
        }
        if (k == 0) return;
        const now = usys.nowMs();
        for (p.pend[0..k]) |e| if (e.shown) {
            const w = now -| e.at;
            p.catch_n += 1;
            p.catch_sum += w;
            p.catch_worst = @max(p.catch_worst, w);
        };
        for (k..p.n_pend) |i| p.pend[i - k] = p.pend[i];
        p.n_pend -= k;
        p.caught_up_at = now;
    }

    /// The clock the pages cannot hold: every page whose wake is due gets
    /// a `tick`. A host's loop calls this on its own tick.
    /// Why a page ended, for the window to show where it was: its last
    /// word, or that it gave none.
    pub fn endText(h: *Host, id: PageId) []const u8 {
        const p = &h.pages[id];
        if (p.end_len > 0) return p.end_reason[0..p.end_len];
        return "it stopped without a word (a fault; the log has the kernel's line)";
    }

    /// A page the kernel killed for touching memory it never committed
    /// (its exit code says so, claimed at the fault): its end says that
    /// plainly. A page over its budget is never killed for it: it is
    /// refused the memory it asks for, an error it handles.
    fn sayUncommitted(h: *Host, id: PageId) void {
        const p = &h.pages[id];
        if (p.end_len > 0 or p.ctl == 0) return;
        const st = usys.domainStat(p.ctl);
        if (st.err != .ok or st.data[1] != shared.exit_uncommitted) return;
        const why = "it touched memory it had not committed (a fault in the page, not its budget: a page over its budget is refused memory, not killed)";
        @memcpy(p.end_reason[0..why.len], why);
        p.end_len = why.len;
        warnf(h.log, "webhost: page {d}: {s}", .{ id, why });
    }

    /// Stop every page that has held a command for `limit_ms` without a
    /// call to the host — a loop that never ends, a wait on nothing —
    /// saying so in the log and as the page's end; its death then
    /// reaches the window as any other. A page in a call to the host (a
    /// slow fetch) is the host's to time, not this.
    pub fn watchdog(h: *Host, limit_ms: u64) void {
        h.lock.acquire();
        defer h.lock.release();
        const now = usys.nowMs();
        for (&h.pages, 0..) |*p, i| {
            if (!p.used or p.dead or p.remote != null or p.ctl == 0 or p.busy_since == 0) continue;
            if (webfetch.waiting(h, @intCast(i))) continue;
            const quiet = now -| @max(p.busy_since, p.heard_ms);
            if (quiet < limit_ms) continue;
            const why = std.fmt.bufPrint(&p.end_reason, "it stopped answering: {d} s on a {s} command without a word, so it was stopped", .{ quiet / 1000, p.busy_cmd }) catch "it stopped answering, so it was stopped";
            p.end_len = why.len;
            warnf(h.log, "webhost: page {d}: {s}", .{ i, why });
            p.busy_since = 0;
            _ = usys.domainDestroy(p.ctl);
        }
    }

    pub fn tickWakes(h: *Host) void {
        h.lock.acquire();
        defer h.lock.release();
        const now = usys.nowMs();
        for (&h.pages, 0..) |*p, i| {
            if (!p.used or p.dead) continue;
            const at = p.wake_at orelse continue;
            if (at > now) continue;
            p.wake_at = null;
            _ = h.sendLocked(@intCast(i), .tick);
        }
    }

    /// How long until the page's wake is due (0 = now), or null with none
    /// asked for.
    pub fn wakeDelay(h: *Host, id: PageId) ?u64 {
        h.lock.acquire();
        defer h.lock.release();
        const at = h.pages[id].wake_at orelse return null;
        const now = usys.nowMs();
        return if (at > now) at - now else 0;
    }

    // ------------------------------------------------- the relay (node 2)
    //
    // Relay mode: this host runs pages for a window on another node.
    // The page's calls are served as ever — its buffers are local, its
    // `next` parks here — but an open, a read or a storage operation is
    // recorded for the window's broker and the page's call is held
    // until the window answers; events and repainted rows are recorded
    // too, and the window's polls take them (`relayPump`).

    fn outPut(h: *Host, p: *Page, tag: wire.Rec, a: []const u8, b: []const u8) bool {
        _ = h;
        var w: wire.RecWriter = .{ .buf = p.outBuf(), .len = p.out_len };
        if (!w.put2(tag, a, b)) return false;
        p.out_len = w.len;
        return true;
    }

    fn relayOpen(h: *Host, id: PageId, off_word: u64, len: u64, flags: u64) void {
        const p = &h.pages[id];
        // A relayed page's requests are all its top document's: the
        // window's broker keeps no frame records for it (a residual).
        const off = off_word & 0xffff_ffff;
        const d = p.data();
        if (off > d.len or len > d.len - off or len == 0 or len > 0xffff) return h.refuse(.bad_url);
        const body_len: usize = @intCast(@min((flags >> 8) & 0xffffff, h.body.len));
        const origin_len: usize = @intCast(@min((flags >> 32) & 0xffff, h.origin_buf.len));
        if (off + len + body_len + origin_len > d.len) return h.refuse(.bad_url);
        var head: [12]u8 = undefined;
        wire.putU64(head[0..8], flags);
        wire.putU16(head[8..10], len);
        wire.putU16(head[10..12], body_len);
        if (!h.outPut(p, .open, &head, d[off .. off + len + body_len + origin_len])) return h.refuse(.busy);
        p.pending = .open;
        p.pending_token = h.cur_token;
    }

    fn relayRead(h: *Host, p: *Page, max: u64) void {
        var head: [4]u8 = undefined;
        wire.putU32(&head, @min(max, p.data_len));
        if (!h.outPut(p, .read, &head, "")) return h.chunkReply(0, .failed);
        p.pending = .read;
        p.pending_token = h.cur_token;
    }

    fn relayStorage(h: *Host, p: *Page, op_raw: u64, key_len_raw: u64, value_len_raw: u64) void {
        const d = p.data();
        const o_op = op_raw & 0xff;
        const key_at = o_op == @intFromEnum(wire.StorageOp.key_at);
        const key_len: usize = if (key_at) 0 else @intCast(@min(key_len_raw, d.len));
        const value_len: usize = if (key_at or o_op == @intFromEnum(wire.StorageOp.get_from)) 0 else @intCast(@min(value_len_raw, d.len - key_len));
        var head: [7]u8 = undefined;
        // The op, its session bit as bit 7; the index or offset after.
        head[0] = @intCast((o_op & 0x7f) | (if (op_raw & wire.storage_session != 0) @as(u64, 0x80) else 0));
        wire.putU32(head[1..5], if (o_op == @intFromEnum(wire.StorageOp.get_from)) value_len_raw else key_len_raw);
        wire.putU16(head[5..7], key_len);
        if (!h.outPut(p, .storage, &head, d[0 .. key_len + value_len])) return h.refuse(.busy);
        p.pending = .storage;
        p.pending_token = h.cur_token;
    }

    /// Relay mode: what the page reported, as a record for the window.
    /// True when the page's call stays open (a dump streams first).
    fn relayEvent(h: *Host, p: *Page, kind: wire.Event, a: u64, b: u64) bool {
        const d = p.data();
        switch (kind) {
            .commit => {
                // The page commits its whole viewport; the rows that
                // changed are found against the shadow as they ship.
                p.dmg = .{ .x = 0, .y = 0, .w = p.w, .h = p.h };
                p.dmg_row = 0;
                return false;
            },
            .dumped => {
                p.dump_off = 0;
                p.pending = .dump;
                p.pending_token = h.cur_token;
                return true;
            },
            else => {},
        }
        const n: usize = switch (kind) {
            .title, .url, .hover, .selection, .focus => @intCast(@min(a, d.len)),
            .download => @intCast(@min(a + b, d.len)),
            else => 0,
        };
        var head: [17]u8 = undefined;
        head[0] = @intCast(@intFromEnum(kind));
        wire.putU64(head[1..9], a);
        wire.putU64(head[9..17], b);
        if (!h.outPut(p, .event, &head, d[0..n])) warnf(h.log, "webhost: page {d}: event {s} dropped (the window has not polled)", .{ p.badge, @tagName(kind) });
        return false;
    }

    /// The window's session buffer arrived with its `hello`: map it as
    /// the page's twin and mint the page's key. False: the page dies.
    pub fn relayAttach(h: *Host, id: PageId, twin_cap: u64) ?u64 {
        h.lock.acquire();
        defer h.lock.release();
        const p = &h.pages[id];
        const m = usys.shmMap(twin_cap);
        _ = usys.capDrop(twin_cap);
        if (m.err != .ok) return null;
        p.twin_va = m.data[0];
        p.twin_len = m.data[1] * 4096;
        if (p.out_va == 0) p.out_va = mapPages(out_bytes / 4096);
        if (p.out_va == 0 or !h.ensureLz()) return null;
        h.next_key = (h.next_key ^ usys.nowMs()) *% 0x9E37_79B9_7F4A_7C15 +% p.badge;
        p.key = h.next_key | 1;
        p.last_pump_ms = usys.nowMs();
        return p.key;
    }

    /// Relay mode: one poll from the window — its records applied (the
    /// commands, the broker's answers), then the twin filled with what
    /// the page produced. Null for a page that is not this window's.
    pub const Drained = struct { len: usize, more: bool };

    pub fn relayPump(h: *Host, id: PageId, key: u64, in_len: u64) ?Drained {
        h.lock.acquire();
        defer h.lock.release();
        if (id >= max_pages) return null;
        const p = &h.pages[id];
        if (!p.used or p.key != key or p.twin_va == 0) return null;
        p.last_pump_ms = usys.nowMs();
        const twin = @as([*]u8, @ptrFromInt(p.twin_va))[0..p.twin_len];
        h.relayApply(id, twin[0..@min(in_len, twin.len)]);
        if (p.dead) {
            // The page died: the window hears it as an event and reaps.
            var head: [17]u8 = undefined;
            head[0] = @intFromEnum(wire.Event.load);
            wire.putU64(head[1..9], @intFromEnum(wire.LoadState.failed));
            wire.putU64(head[9..17], @intFromEnum(wire.RefuseCode.memory));
            var w: wire.RecWriter = .{ .buf = twin };
            _ = w.put(.event, &head);
            return .{ .len = w.len, .more = false };
        }
        return h.relayDrain(id);
    }

    pub fn relayBye(h: *Host, id: PageId, key: u64) bool {
        h.lock.acquire();
        defer h.lock.release();
        if (id >= max_pages) return false;
        const p = &h.pages[id];
        if (!p.used or p.key != key) return false;
        h.destroyLocked(id);
        return true;
    }

    /// Relay mode: pages whose window stopped polling are destroyed; the
    /// count destroyed.
    pub fn relayStale(h: *Host) usize {
        h.lock.acquire();
        defer h.lock.release();
        const now = usys.nowMs();
        var n: usize = 0;
        for (&h.pages, 0..) |*p, i| {
            if (!p.used or p.twin_va == 0) continue;
            if (now - p.last_pump_ms < relay_stale_ms) continue;
            warnf(h.log, "webhost: page {d}: its window stopped polling; destroyed", .{i});
            h.destroyLocked(@intCast(i));
            n += 1;
        }
        return n;
    }

    /// Relay mode: the window's records — commands for the page, and the
    /// broker's answers to what the page asked (which release its call).
    fn relayApply(h: *Host, id: PageId, bytes: []const u8) void {
        const p = &h.pages[id];
        var r: wire.RecReader = .{ .buf = bytes };
        while (r.next()) |rec| {
            const pl = rec.payload;
            switch (rec.tag) {
                .load => _ = h.sendLocked(id, .{ .load = pl }),
                .scroll => if (pl.len >= 8) {
                    _ = h.sendLocked(id, .{ .scroll = @bitCast(wire.getU64(pl)) });
                },
                .pointer => if (pl.len >= 5) {
                    _ = h.sendLocked(id, .{ .pointer = .{ .kind = std.enums.fromInt(wire.PointerKind, pl[0]) orelse .move, .x = @intCast(wire.getU16(pl[1..])), .y = @intCast(wire.getU16(pl[3..])) } });
                },
                .key => if (pl.len >= 8) {
                    const word: u64 = if (pl.len >= 16) std.mem.readInt(u64, pl[8..16], .little) else 0;
                    _ = h.sendLocked(id, .{ .key = .{ .code = @intCast(wire.getU32(pl)), .ch = @intCast(wire.getU32(pl[4..])), .word = word } });
                },
                .dump => if (pl.len >= 1) {
                    _ = h.sendLocked(id, .{ .dump = .{ .what = std.enums.fromInt(wire.Dump, pl[0]) orelse .html, .select = pl[1..] } });
                },
                .resize => if (pl.len >= 4) {
                    _ = h.resizeLocked(id, @intCast(wire.getU16(pl)), @intCast(wire.getU16(pl[2..])));
                },
                .find => if (pl.len >= 4) {
                    _ = h.sendLocked(id, .{ .find = .{ .text = pl[4..], .index = @intCast(wire.getU32(pl)) } });
                },
                .paste => _ = h.sendLocked(id, .{ .paste = pl }),
                .zoom => if (pl.len >= 2) {
                    _ = h.sendLocked(id, .{ .zoom = @intCast(wire.getU16(pl)) });
                },
                .theme => if (pl.len >= 8) {
                    _ = h.sendLocked(id, .{ .theme = wire.getU64(pl) });
                },
                .idle => _ = h.sendLocked(id, .idle),
                .tick => _ = h.sendLocked(id, .tick),
                .scripts => if (pl.len >= 1) {
                    _ = h.sendLocked(id, .{ .scripts = pl[0] != 0 });
                },
                .traverse => if (pl.len >= 8) {
                    _ = h.sendLocked(id, .{ .traverse = @bitCast(wire.getU64(pl)) });
                },
                .stop => _ = h.sendLocked(id, .stop),
                .opened => if (p.pending == .open and pl.len >= 4) {
                    const d = p.data();
                    const status = wire.getU16(pl);
                    const url_len: usize = @intCast(@min(wire.getU16(pl[2..]), pl.len - 4));
                    const url = pl[4 .. 4 + url_len];
                    const ct = pl[4 + url_len ..];
                    const un = @min(url.len, d.len);
                    @memcpy(d[0..un], url[0..un]);
                    const cn = @min(ct.len, d.len - un);
                    @memcpy(d[un .. un + cn], ct[0..cn]);
                    h.relayAnswer(p, .{ .opened = .{ .status = status, .url_len = un, .type_len = cn } });
                },
                .refused => if ((p.pending == .open or p.pending == .read) and pl.len >= 1) {
                    h.relayAnswer(p, .{ .refused = .{ .code = pl[0] } });
                },
                .chunk => if (p.pending == .read and pl.len >= 1) {
                    const d = p.data();
                    const n = @min(pl.len - 1, d.len);
                    @memcpy(d[0..n], pl[1 .. 1 + n]);
                    h.relayAnswer(p, .{ .chunk = .{ .len = n, .done = pl[0] } });
                },
                .s_ok => if (p.pending == .storage) h.relayAnswer(p, .ok),
                .s_none => if (p.pending == .storage) h.relayAnswer(p, .none),
                .s_count => if (p.pending == .storage and pl.len >= 4) h.relayAnswer(p, .{ .count = .{ .n = wire.getU32(pl) } }),
                .s_text => if (p.pending == .storage) {
                    const d = p.data();
                    const n = @min(pl.len, d.len);
                    @memcpy(d[0..n], pl[0..n]);
                    h.relayAnswer(p, .{ .text = .{ .len = n } });
                },
                .s_refused => if (p.pending == .storage and pl.len >= 1) h.relayAnswer(p, .{ .refused = .{ .code = pl[0] } }),
                else => {},
            }
        }
    }

    fn relayAnswer(h: *Host, p: *Page, rep: wire.HostResp) void {
        p.pending = .none;
        _ = usys.replyTypedTo(wire.HostResp, h.chan, rep, 0, p.pending_token);
    }

    /// Relay mode: fill the window's twin with what the page produced —
    /// its records in order, a dump's text, then the viewport rows that
    /// differ from the frame the window last got, LZ4-packed. `more`
    /// when the twin filled before it all went.
    fn relayDrain(h: *Host, id: PageId) Drained {
        const p = &h.pages[id];
        var w: wire.RecWriter = .{ .buf = @as([*]u8, @ptrFromInt(p.twin_va))[0..p.twin_len] };
        // 1. The records, whole ones, in order.
        const fifo = p.outBuf();
        var r: wire.RecReader = .{ .buf = fifo[0..p.out_len] };
        var taken: usize = 0;
        while (r.next()) |rec| {
            if (!w.put(rec.tag, rec.payload)) break;
            taken = r.at;
        }
        if (taken > 0) {
            std.mem.copyForwards(u8, fifo[0 .. p.out_len - taken], fifo[taken..p.out_len]);
            p.out_len -= taken;
        }
        if (p.out_len > 0) return .{ .len = w.len, .more = true };
        // 2. A dump on its way: parts into the window's buffer, then the
        // event; the page's call is released when the last part went.
        if (p.pending == .dump) {
            const d = p.data();
            const total = @min(p.dumped_len, d.len);
            while (p.dump_off < total) {
                const n = @min(total - p.dump_off, w.room() -| 4);
                if (n == 0) return .{ .len = w.len, .more = true };
                const out = w.begin(.dump_part, 4 + n).?;
                wire.putU32(out[0..4], p.dump_off);
                @memcpy(out[4..], d[p.dump_off .. p.dump_off + n]);
                p.dump_off += n;
            }
            var head: [17]u8 = undefined;
            head[0] = @intFromEnum(wire.Event.dumped);
            wire.putU64(head[1..9], total);
            wire.putU64(head[9..17], if (p.dumped_cut) 1 else 0);
            if (!w.put(.event, &head)) return .{ .len = w.len, .more = true };
            h.relayAnswer(p, .ok);
        }
        // 3. The pixels: runs of rows that differ from the shadow.
        if (p.dmg) |dmg| {
            if (p.px_va == 0 or p.shadow_va == 0 or h.lz_va == 0 or dmg.w == 0 or dmg.x + dmg.w > p.w or dmg.y + dmg.h > p.h) {
                p.dmg = null;
            } else {
                const lz_in = h.lzIn();
                const lz_out = h.lzOut();
                const px = @as([*]const u8, @ptrFromInt(p.frontVa()));
                const sh = @as([*]u8, @ptrFromInt(p.shadow_va));
                const row_bytes: usize = @as(usize, dmg.w) * 4;
                const max_rows: u32 = @intCast(@max(1, lz_max / row_bytes));
                while (p.dmg_row < dmg.h) {
                    const y0: usize = dmg.y + p.dmg_row;
                    const at0 = (y0 * p.w + dmg.x) * 4;
                    if (std.mem.eql(u8, px[at0 .. at0 + row_bytes], sh[at0 .. at0 + row_bytes])) {
                        p.dmg_row += 1;
                        continue;
                    }
                    // The run of changed rows from here, up to a piece.
                    var n: u32 = 1;
                    while (n < max_rows and p.dmg_row + n < dmg.h) : (n += 1) {
                        const at = ((y0 + n) * p.w + dmg.x) * 4;
                        if (std.mem.eql(u8, px[at .. at + row_bytes], sh[at .. at + row_bytes])) break;
                    }
                    while (true) {
                        const raw = n * row_bytes;
                        for (0..n) |i| {
                            const at = ((y0 + i) * p.w + dmg.x) * 4;
                            @memcpy(lz_in[i * row_bytes .. (i + 1) * row_bytes], px[at .. at + row_bytes]);
                        }
                        const room = w.room() -| 12;
                        if (room == 0) return .{ .len = w.len, .more = true };
                        const packed_len = mosslib.lz4.compress(lz_in[0..raw], lz_out[0..@min(room, lz_out.len)], &h.lz_tbl);
                        const payload: ?[]const u8 = if (packed_len) |pl| lz_out[0..pl] else if (raw <= room) lz_in[0..raw] else null;
                        if (payload) |pl| {
                            const out = w.begin(.pixels, 12 + pl.len).?;
                            wire.putU16(out[0..2], dmg.x);
                            wire.putU16(out[2..4], y0);
                            wire.putU16(out[4..6], dmg.w);
                            wire.putU16(out[6..8], n);
                            wire.putU32(out[8..12], raw);
                            @memcpy(out[12..], pl);
                            for (0..n) |i| {
                                const at = ((y0 + i) * p.w + dmg.x) * 4;
                                @memcpy(sh[at .. at + row_bytes], lz_in[i * row_bytes .. (i + 1) * row_bytes]);
                            }
                            p.dmg_row += n;
                            break;
                        }
                        if (n == 1) return .{ .len = w.len, .more = true };
                        n = (n + 1) / 2;
                    }
                }
                p.dmg = null;
            }
        }
        return .{ .len = w.len, .more = false };
    }

    // ------------------------------------------- remote pages (node 1)
    //
    // Window side: a page hosted by a `webnode` relay on another node.
    // To this host it is a page like any other — commands queue for it,
    // its events reach the host program through `step`, its pixels sit
    // in a buffer here — except that a pump thread carries the queue to
    // the relay in polls and plays what comes back as the page would
    // have: events noted and posted for the serving thread, pixel rows
    // into the buffer, and the page's opens and reads through this
    // host's broker (the relay's node sees no network, only pixels out
    // and bytes in).

    /// Dial `node`'s relay through `fab` and spawn a page there with a
    /// `w` × `h` viewport; null with why in the log.
    pub fn spawnRemote(h: *Host, fab: u64, node: u64, w: u32, height: u32) ?PageId {
        const words = shared.strToWords(wire.relay_name);
        const chan: u64 = switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab, .{ .remote_connect = .{ .node = node, .a = words[0], .b = words[1] } }, 0)) {
            .ok => |ok| switch (ok.rep) {
                .found => ok.cap,
                .fab_err => |e| {
                    warnf(h.log, "webhost: node {d}: dialing {s} refused: {s}", .{ node, wire.relay_name, @tagName(std.enums.fromInt(shared.FabErr, e.code) orelse .refused) });
                    return null;
                },
                else => return null,
            },
            .err => |e| {
                warnf(h.log, "webhost: node {d}: the fabric did not answer: {s}", .{ node, @tagName(e) });
                return null;
            },
        };
        if (chan == 0) return null;
        const sh = usys.shmCreate(shared.fab_bulk_pages);
        if (sh.err != .ok) {
            _ = usys.capDrop(chan);
            return null;
        }
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(sh.data[0]);
            _ = usys.capDrop(chan);
            return null;
        }
        // The cap goes with the hello (the fabric makes its twin on the
        // relay's node and keeps its own reference); the mapping is ours.
        const hello = usys.callTyped(wire.RelayReq, wire.RelayResp, chan, .{ .hello = .{ .w = w, .h = height, .flags = 0 } }, sh.data[0]);
        const page_rep = switch (hello) {
            .ok => |rep| switch (rep) {
                .page => |pg| pg,
                .refused => |rf| {
                    warnf(h.log, "webhost: node {d}: the relay refused a page: {s}", .{ node, @tagName(std.enums.fromInt(wire.RelayRefuse, rf.code) orelse .full) });
                    _ = usys.shmUnmap(m.data[0]);
                    _ = usys.capDrop(chan);
                    return null;
                },
                else => {
                    _ = usys.shmUnmap(m.data[0]);
                    _ = usys.capDrop(chan);
                    return null;
                },
            },
            .err => |e| {
                warnf(h.log, "webhost: node {d}: the relay did not answer the hello: {s}", .{ node, @tagName(e) });
                _ = usys.shmUnmap(m.data[0]);
                _ = usys.capDrop(chan);
                return null;
            },
        };
        h.lock.acquire();
        defer h.lock.release();
        var idx: usize = 0;
        while (idx < max_pages and h.pages[idx].used) idx += 1;
        if (idx == max_pages) {
            h.lock.release();
            _ = usys.callTyped(wire.RelayReq, wire.RelayResp, chan, .{ .bye = .{ .page = page_rep.id, .key = page_rep.key } }, 0);
            h.lock.acquire();
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(chan);
            return null;
        }
        const p = &h.pages[idx];
        const badge = h.next_badge;
        h.next_badge += 1;
        resetDefaults(Page, p);
        p.used = true;
        p.badge = badge;
        p.w = w;
        p.h = height;
        p.remote = .{
            .chan = chan,
            .node = node,
            .buf_va = m.data[0],
            .buf_len = @intCast(m.data[1] * 4096),
            .page_id = page_rep.id,
            .key = page_rep.key,
        };
        if (!h.pageBuffers(p)) {
            h.destroyLocked(@intCast(idx));
            return null;
        }
        if (!h.ensureLz()) {
            h.destroyLocked(@intCast(idx));
            return null;
        }
        if (!h.pump_up) {
            if (h.pump_stack_va == 0) h.pump_stack_va = mapPages(pump_stack_pages);
            const stack: []u8 = if (h.pump_stack_va != 0) @as([*]u8, @ptrFromInt(h.pump_stack_va))[0 .. pump_stack_pages * 4096] else &.{};
            if (stack.len == 0 or usys.threadCreate(pumpMain, @intFromPtr(h), stack) != .ok) {
                warnf(h.log, "webhost: no thread for the remote pages", .{});
                h.destroyLocked(@intCast(idx));
                return null;
            }
            h.pump_up = true;
        }
        logf(h.log, "webhost: page {d}: hosted on node {d} (remote page {d})", .{ idx, node, page_rep.id });
        return @intCast(idx);
    }

    /// Which node hosts the page (0: this one).
    pub fn nodeOf(h: *Host, id: PageId) u64 {
        h.lock.acquire();
        defer h.lock.release();
        const p = &h.pages[id];
        if (!p.used) return 0;
        return if (p.remote) |r| r.node else 0;
    }

    /// Window side: say goodbye to the relay and drop everything held
    /// for a remote page. Under the lock throughout, the goodbye too: a
    /// pump poll slipping in between would race the session's buffer
    /// and find the page gone (it did, 2026-10-06).
    fn remoteClose(h: *Host, id: PageId) void {
        const p = &h.pages[id];
        if (p.remote == null) return;
        const r = &p.remote.?;
        std.debug.assert(!r.pumping);
        h.broker_lock.acquire();
        h.brokerCancel(&p.client);
        h.dropParked(&p.client);
        h.clearExitLocked(&p.client);
        h.broker_lock.release();
        if (!r.dead) _ = usys.callTyped(wire.RelayReq, wire.RelayResp, r.chan, .{ .bye = .{ .page = r.page_id, .key = r.key } }, 0);
        if (r.chan != 0) _ = usys.capDrop(r.chan);
        if (r.buf_va != 0) _ = usys.shmUnmap(r.buf_va);
        if (p.data_va != 0) _ = usys.shmUnmap(p.data_va);
        if (p.data_shm != 0) _ = usys.capDrop(p.data_shm);
        if (p.px_va != 0) _ = usys.shmUnmap(p.px_va);
        if (p.px_shm != 0) _ = usys.capDrop(p.px_shm);
        resetDefaults(Page, p);
    }

    fn pumpMain(arg: u64) callconv(.c) void {
        const h: *Host = @ptrFromInt(arg);
        while (!h.pump_stop.load(.acquire)) {
            var busy = false;
            for (0..max_pages) |i| {
                if (h.pumpOne(@intCast(i))) busy = true;
            }
            if (!busy) usys.sleepMs(pump_idle_ms);
        }
        // Last access to h: deinit may reset it as soon as this publishes.
        h.pump_done.store(true, .release);
    }

    /// One poll of a remote page: the queue and the broker's answers go
    /// down, what came back is played. True when something moved (the
    /// next poll follows at once).
    fn pumpOne(h: *Host, id: PageId) bool {
        h.lock.acquire();
        const p = &h.pages[id];
        if (!p.used or p.remote == null) {
            h.lock.release();
            return false;
        }
        const r = &p.remote.?;
        if (r.dead) {
            h.lock.release();
            return false;
        }
        if (r.closing) {
            h.remoteClose(id);
            h.lock.release();
            return false;
        }
        var w: wire.RecWriter = .{ .buf = r.buf() };
        while (p.qlen > 0) {
            if (!h.packCommand(p, &w)) break;
        }
        var tag_buf: [24]u8 = undefined;
        const tag = std.fmt.bufPrint(&tag_buf, "page {d}", .{id}) catch "page";
        switch (r.feed) {
            .none => {},
            .opened => |o| {
                var head: [4]u8 = undefined;
                wire.putU16(head[0..2], o.status);
                wire.putU16(head[2..4], o.url_len);
                if (w.put2(.opened, &head, r.feed_text[0 .. o.url_len + o.ct_len])) r.feed = .none;
            },
            .refused => |code| if (w.put(.refused, &[_]u8{@intCast(@intFromEnum(code))})) {
                r.feed = .none;
            },
            .s_ok => if (w.put(.s_ok, "")) {
                r.feed = .none;
            },
            .s_none => if (w.put(.s_none, "")) {
                r.feed = .none;
            },
            .s_count => |n| {
                var head: [4]u8 = undefined;
                wire.putU32(&head, n);
                if (w.put(.s_count, &head)) r.feed = .none;
            },
            .s_text => |n| if (w.put(.s_text, r.feed_text[0..n])) {
                r.feed = .none;
            },
            .s_refused => |code| if (w.put(.s_refused, &[_]u8{@intCast(@intFromEnum(code))})) {
                r.feed = .none;
            },
        }
        if (r.want_read) |max| if (r.feed == .none) {
            const n: usize = @intCast(@min(max, w.room() -| 1));
            if (n >= 1024 or n >= max) {
                const out = w.begin(.chunk, 1 + n).?;
                h.broker_lock.acquire();
                const rd = h.brokerRead(&p.client, out[1..], tag);
                h.broker_lock.release();
                out[0] = @intCast(@intFromEnum(rd.end));
                w.shrink(1 + rd.len);
                r.want_read = null;
            }
        };
        const sent = w.len;
        const had_more = r.more;
        r.pumping = true;
        h.lock.release();
        const res = usys.callTyped(wire.RelayReq, wire.RelayResp, r.chan, .{ .pump = .{ .page = r.page_id, .len = sent, .key = r.key } }, 0);
        h.lock.acquire();
        if (r.closing) {
            r.pumping = false;
            h.remoteClose(id);
            h.lock.release();
            return false;
        }
        const out = switch (res) {
            .ok => |rep| switch (rep) {
                .out => |o| o,
                .refused => |rf| blk: {
                    warnf(h.log, "webhost: page {d}: the relay refused the poll: {s}", .{ id, @tagName(std.enums.fromInt(wire.RelayRefuse, rf.code) orelse .unknown) });
                    break :blk null;
                },
                else => null,
            },
            .err => |e| blk: {
                warnf(h.log, "webhost: page {d}: the relay on node {d} is gone: {s}", .{ id, r.node, @tagName(e) });
                break :blk null;
            },
        } orelse {
            // The page is dead to us; the host program hears it as it
            // would a local page's death.
            r.pumping = false;
            r.dead = true;
            p.dead = true;
            h.postEvent(id, null, 0, 0);
            h.lock.release();
            return false;
        };
        r.more = out.more != 0;
        const got = r.buf()[0..@min(out.len, r.buf_len)];
        h.lock.release();
        // The records, without the lock: the buffer is ours between
        // calls, and an event goes through the serving thread, which
        // takes the lock itself.
        var rd: wire.RecReader = .{ .buf = got };
        var played = false;
        while (rd.next()) |rec| {
            played = true;
            h.remoteRecord(id, rec);
        }
        h.lock.acquire();
        defer h.lock.release();
        r.pumping = false;
        if (r.closing) {
            h.remoteClose(id);
            return false;
        }
        return sent > 0 or had_more or played or r.more;
    }

    /// Pack the page's first queued command as a record; false when it
    /// does not fit (it stays queued).
    fn packCommand(h: *Host, p: *Page, w: *wire.RecWriter) bool {
        _ = h;
        const q = &p.queue[0];
        const ok = switch (q.cmd) {
            .load => w.put(.load, p.texts[0][0..p.text_len[0]]),
            .scroll => |dy| blk: {
                var b: [8]u8 = undefined;
                wire.putU64(&b, @bitCast(dy));
                break :blk w.put(.scroll, &b);
            },
            .pointer => |pt| blk: {
                var b: [5]u8 = undefined;
                b[0] = @intCast(@intFromEnum(pt.kind));
                wire.putU16(b[1..3], pt.x);
                wire.putU16(b[3..5], pt.y);
                break :blk w.put(.pointer, &b);
            },
            .key => |k| blk: {
                var b: [16]u8 = undefined;
                wire.putU32(b[0..4], k.code);
                wire.putU32(b[4..8], k.ch);
                std.mem.writeInt(u64, b[8..16], k.word, .little);
                break :blk w.put(.key, &b);
            },
            .dump => |d| w.put2(.dump, &[_]u8{@intCast(@intFromEnum(d.what))}, p.texts[2][0..p.text_len[2]]),
            .resize => |rs| blk: {
                var b: [4]u8 = undefined;
                wire.putU16(b[0..2], rs.w);
                wire.putU16(b[2..4], rs.h);
                break :blk w.put(.resize, &b);
            },
            .find => |f| blk: {
                var b: [4]u8 = undefined;
                wire.putU32(&b, f.index);
                break :blk w.put2(.find, &b, p.texts[1][0..p.text_len[1]]);
            },
            .paste => w.put(.paste, p.texts[3][0..p.text_len[3]]),
            .zoom => |z| blk: {
                var b: [2]u8 = undefined;
                wire.putU16(&b, z);
                break :blk w.put(.zoom, &b);
            },
            .theme => |t| blk: {
                var b: [8]u8 = undefined;
                wire.putU64(&b, t);
                break :blk w.put(.theme, &b);
            },
            .idle => w.put(.idle, ""),
            .tick => w.put(.tick, ""),
            .scripts => |on| w.put(.scripts, &[_]u8{if (on) 1 else 0}),
            .stop => w.put(.stop, ""),
            .traverse => |d| blk: {
                var b: [8]u8 = undefined;
                wire.putU64(&b, @bitCast(d));
                break :blk w.put(.traverse, &b);
            },
            // A page on another node hears no storage events (its relay
            // carries none): the command is taken and dropped there.
            .storage_event => true,
        };
        if (!ok) return false;
        for (1..p.qlen) |i| p.queue[i - 1] = p.queue[i];
        p.qlen -= 1;
        return true;
    }

    /// Play one record from the relay as the page would have acted.
    fn remoteRecord(h: *Host, id: PageId, rec: wire.Record) void {
        const p = &h.pages[id];
        if (p.remote == null) return;
        const r = &p.remote.?;
        const pl = rec.payload;
        var tag_buf: [24]u8 = undefined;
        const tag = std.fmt.bufPrint(&tag_buf, "page {d}", .{id}) catch "page";
        switch (rec.tag) {
            .event => if (pl.len >= 17) {
                const kind = std.enums.fromInt(wire.Event, pl[0]) orelse return;
                const d = p.data();
                const text = pl[17..];
                const n = @min(text.len, d.len);
                h.lock.acquire();
                defer h.lock.release();
                @memcpy(d[0..n], text[0..n]);
                h.postEvent(id, kind, wire.getU64(pl[1..]), wire.getU64(pl[9..]));
            },
            .dump_part => if (pl.len >= 4) {
                const d = p.data();
                const off: usize = @intCast(wire.getU32(pl));
                const bytes = pl[4..];
                if (off < d.len) {
                    const n = @min(bytes.len, d.len - off);
                    @memcpy(d[off .. off + n], bytes[0..n]);
                }
            },
            .pixels => if (pl.len >= 12) {
                const x: usize = @intCast(wire.getU16(pl));
                const y: usize = @intCast(wire.getU16(pl[2..]));
                const w: usize = @intCast(wire.getU16(pl[4..]));
                const rows: usize = @intCast(wire.getU16(pl[6..]));
                const raw: usize = @intCast(wire.getU32(pl[8..]));
                const packed_bytes = pl[12..];
                if (raw == 0 or raw > lz_max or w == 0 or h.lz_va == 0) return;
                h.lock.acquire();
                const lz_in = h.lzIn();
                const got: usize = if (packed_bytes.len == raw) blk: {
                    @memcpy(lz_in[0..raw], packed_bytes);
                    break :blk raw;
                } else mosslib.lz4.decompress(packed_bytes, lz_in[0..raw]) catch 0;
                if (got == raw and p.px_va != 0 and x + w <= p.w and y + rows <= p.h and rows * w * 4 == raw) {
                    const px = @as([*]u8, @ptrFromInt(p.px_va));
                    for (0..rows) |i| {
                        const at = ((y + i) * p.w + x) * 4;
                        @memcpy(px[at .. at + w * 4], lz_in[i * w * 4 .. (i + 1) * w * 4]);
                    }
                    h.postEvent(id, .commit, shared.packPair(@intCast(x), @intCast(y)), shared.packPair(@intCast(w), @intCast(rows)));
                }
                h.lock.release();
            },
            .open => if (pl.len >= 12) {
                const flags = wire.getU64(pl);
                const url_len: usize = @intCast(@min(wire.getU16(pl[8..]), pl.len - 12));
                const body_len: usize = @intCast(@min(wire.getU16(pl[10..]), pl.len - 12 - url_len));
                const url = pl[12 .. 12 + url_len];
                const body = pl[12 + url_len .. 12 + url_len + body_len];
                const origin = pl[12 + url_len + body_len ..];
                h.lock.acquire();
                defer h.lock.release();
                h.broker_lock.acquire();
                defer h.broker_lock.release();
                const look = flags & wire.open_look != 0;
                p.client.look = look;
                p.client.image = flags & wire.open_image != 0;
                p.client.jar = jarReq(p, flags, origin.len > 0);
                switch (h.brokerOpenFrom(&p.client, url, flags & 1 != 0, body, origin, tag)) {
                    .refused => |code| {
                        if (look) noteDocument(p, "");
                        r.feed = .{ .refused = code };
                    },
                    .opened => |op| {
                        if (look and wire.isDocumentType(op.ct)) noteDocument(p, op.url);
                        const un = @min(op.url.len, r.feed_text.len);
                        @memcpy(r.feed_text[0..un], op.url[0..un]);
                        const cn = @min(op.ct.len, r.feed_text.len - un);
                        @memcpy(r.feed_text[un .. un + cn], op.ct[0..cn]);
                        r.feed = .{ .opened = .{ .status = op.status, .url_len = un, .ct_len = cn } };
                    },
                }
            },
            .read => if (pl.len >= 4) {
                h.lock.acquire();
                r.want_read = wire.getU32(pl);
                h.lock.release();
            },
            .cancel => {
                h.lock.acquire();
                h.broker_lock.acquire();
                h.brokerCancel(&p.client);
                h.broker_lock.release();
                r.want_read = null;
                h.lock.release();
            },
            .storage => if (pl.len >= 7) {
                const op_raw: u64 = (pl[0] & 0x7f) | (if (pl[0] & 0x80 != 0) wire.storage_session else 0);
                const arg: u64 = wire.getU32(pl[1..]);
                const klen: usize = @intCast(@min(wire.getU16(pl[5..]), pl.len - 7));
                const key = pl[7 .. 7 + klen];
                const value = pl[7 + klen ..];
                h.lock.acquire();
                defer h.lock.release();
                // The origin is the window's record of the document it
                // fetched for the remote page, as for a page of its own.
                var obuf: [1024]u8 = undefined;
                const origin = docOrigin(p, &obuf);
                const st = webstore.ensure(h) orelse {
                    r.feed = .{ .s_refused = .memory };
                    return;
                };
                var change: ?webstore.Change = null;
                const out = webstore.op(st, .{ .page = id, .badge = p.badge, .origin = origin, .url = docUrl(p) }, op_raw, arg, key, value, &r.feed_text, &change);
                if (change) |c| h.storageChanged(id, origin.?, c);
                r.feed = switch (out) {
                    .ok => .s_ok,
                    .none => .s_none,
                    .count => |n| .{ .s_count = n },
                    .text => |n| .{ .s_text = n },
                    .refused => |code| .{ .s_refused = code },
                };
            },
            else => {},
        }
    }

    /// A remote page's event, as the page's own would have been served:
    /// noted on the record (under the lock, by the pump) and posted for
    /// `step` to hand over; the serving thread is woken.
    fn postEvent(h: *Host, id: PageId, kind: ?wire.Event, a: u64, b: u64) void {
        const p = &h.pages[id];
        if (kind) |k| h.noteEvent(p, k, a, b);
        if (h.posted_tail -% h.posted_head == h.posted.len) {
            warnf(h.log, "webhost: page {d}: event queue full; {s} dropped", .{ id, if (kind) |k| @tagName(k) else "death" });
            return;
        }
        h.posted[h.posted_tail % h.posted.len] = .{ .page = id, .kind = kind, .a = a, .b = b };
        h.posted_tail +%= 1;
        if (h.notif != 0) _ = usys.notifySignal(h.notif, 1);
    }

    fn takePosted(h: *Host) ?Step {
        h.lock.acquire();
        defer h.lock.release();
        if (h.posted_head == h.posted_tail) return null;
        const e = h.posted[h.posted_head % h.posted.len];
        h.posted_head +%= 1;
        if (e.kind) |k| return .{ .event = .{ .page = e.page, .kind = k, .a = e.a, .b = e.b } };
        return .{ .dead = e.page };
    }

    // ------------------------------------------------------- the broker

    fn refuse(h: *Host, code: wire.RefuseCode) void {
        h.reply(.{ .refused = .{ .code = @intFromEnum(code) } }, 0);
    }

    /// A connection's identity for reuse: scheme, host and port.
    pub fn connKey(buf: []u8, target: anytype) []const u8 {
        return std.fmt.bufPrint(buf, "{s}|{s}|{d}", .{ if (target.tls) "https" else "http", target.host, target.port }) catch buf[0..0];
    }

    /// How long a parked connection is trusted before being dropped
    /// unused (servers close idle ones after a few seconds).
    pub const park_ms: u64 = 8_000;

    pub fn dropParked(h: *Host, c: *Client) void {
        dropParkedOn(h.net, c);
    }

    fn mainWork(h: *Host) Work {
        return .{ .net = h.net, .url_buf = &h.url_buf, .scratch = &h.scratch, .plain_buf = &h.plain_buf, .up_buf = &h.up_buf };
    }

    /// OpenOut/ReadOut: what the broker answers, for the caller to put on
    /// its wire. `url` and `ct` are the broker's until its next open.
    /// `headers`: the answer's head (the broker's until its next open), and
    /// whether the host judged it cross-origin for a page's script and
    /// with credentials, for what of it the script may read
    /// (`netqueue.exposedHeaders`).
    /// `opaque`: a cross-origin answer to a no-cors request, which the
    /// page may know only happened (Fetch §3.1.4).
    pub const OpenOut = union(enum) { refused: wire.RefuseCode, opened: struct { status: u64, url: []const u8, ct: []const u8, headers: []const http.Header = &.{}, cross: bool = false, creds: bool = false, @"opaque": bool = false } };
    pub const ReadOut = struct { len: usize, end: wire.ChunkEnd };

    /// Open `url_in` for `c` (a GET, or a POST of `body_in`): redirects
    /// followed, a parked connection tried first, the head parsed; the
    /// body is then read by `brokerRead`. `tag` names the client in the log.
    pub fn brokerOpen(h: *Host, c: *Client, url_in: []const u8, post_in: bool, body_in: []const u8, tag: []const u8) OpenOut {
        return h.brokerOpenFrom(c, url_in, post_in, body_in, "", tag);
    }

    /// `brokerOpen` for a script's cross-origin request: `origin` (the
    /// page's) goes as the `Origin` header, and the answer is admitted
    /// only if its `Access-Control-Allow-Origin` names it or is `*` —
    /// the simple CORS case (no credentials, no preflight).
    pub fn brokerOpenFrom(h: *Host, c: *Client, url_in: []const u8, post_in: bool, body_in: []const u8, origin: []const u8, tag: []const u8) OpenOut {
        var w = h.mainWork();
        return h.openWith(&w, c, url_in, post_in, body_in, origin, &.{}, tag);
    }

    /// `brokerOpenFrom` over a network view and work buffers of the
    /// caller's (`Work`): the serving thread's own (`mainWork`), or a
    /// fetch worker's (`webfetch`), so requests go on side by side.
    /// `extra`: a script's own request headers, checked already
    /// (`netqueue.pageHeaders`): its `Accept` or `Content-Type` in place
    /// of the broker's.
    pub fn openWith(h: *Host, w: *Work, c: *Client, url_in: []const u8, post_in: bool, body_in: []const u8, origin: []const u8, extra: []const http.Header, tag: []const u8) OpenOut {
        c.local_left = null;
        c.no_socket = false;
        // A look is for this open only: whoever wants one sets it each time.
        const look = c.look;
        c.look = false;
        const image = c.image;
        c.image = false;
        // A page's request: its cookies and CORS by the host's record.
        const jr: ?JarReq = c.jar;
        c.jar = null;
        const cors = if (jr) |j| j.cors else false;
        const no_cors = if (jr) |j| j.no_cors else false;
        // A preflight's OPTIONS (Fetch §4.8): no body, no cookies, none
        // of the script's headers; never followed through a redirect.
        const pf: ?[]const u8 = c.preflight;
        c.preflight = null;
        // HTTPS first applies to a navigation (a look) that is a GET of
        // the page's own: never a form's POST (it must not be sent
        // twice), never a script's request or a subresource.
        const mode = c.https_mode;
        const upgrading = mode != .off and look and !post_in and origin.len == 0 and !cors;
        const exact = look and c.exact_next;
        if (look) {
            c.exact_next = false;
            c.fallback_len = 0;
        }
        if (local) |serve| if (serve(url_in)) |l| {
            if (c.open) |*res| {
                res.conn.close(w.net);
                c.open = null;
            }
            c.local_left = l.bytes;
            // The URL is copied: the caller's buffer may carry the answer.
            if (url_in.len > w.url_buf.len) return .{ .refused = .bad_url };
            @memcpy(w.url_buf[0..url_in.len], url_in);
            return .{ .opened = .{ .status = l.status, .url = w.url_buf[0..url_in.len], .ct = l.ct } };
        };
        c.over = false;
        if (c.exit) |*x| {
            // Through an exit the try is the first hop's only: the exit
            // follows the redirects with its own broker.
            if (upgrading and url_in.len <= w.plain_buf.len) switch (web.https_first.decideFor(mode, exact, url_in, w.up_buf)) {
                .upgrade => |u| if (!h.fell_back.has(web.https_first.hostOf(url_in))) {
                    @memcpy(w.plain_buf[0..url_in.len], url_in);
                    w.plain_len = url_in.len;
                    const plain = w.plain_buf[0..url_in.len];
                    logf(h.log, "webhost: {s}: {s}: trying {s} first", .{ tag, plain, u });
                    switch (h.exitOpen(x, u, false, "", "", look, tag)) {
                        .opened => |op| return .{ .opened = op },
                        .refused => |code| switch (code) {
                            .connect, .protocol => {
                                h.noteFallback(w, c, tag, u, "the exit could not reach it over TLS");
                                return h.exitOpen(x, w.plain_buf[0..w.plain_len], false, "", "", look, tag);
                            },
                            else => return .{ .refused = code },
                        },
                    }
                },
                .exempt => {},
            };
            return h.exitOpen(x, url_in, post_in, body_in, origin, look, tag);
        }
        if (c.open) |*res| {
            res.conn.close(w.net);
            c.open = null;
        }
        // The URL is copied: the caller's buffer may carry the answer.
        if (url_in.len == 0 or url_in.len > w.url_buf.len) return .{ .refused = .bad_url };
        @memcpy(w.url_buf[0..url_in.len], url_in);
        var url: []const u8 = w.url_buf[0..url_in.len];
        var post = post_in;
        var body: []const u8 = if (pf != null) "" else body_in;
        const extra_hdrs: []const http.Header = if (pf != null) &.{} else extra;
        var fba = std.heap.FixedBufferAllocator.init(w.scratch);
        var hops: usize = 0;
        // HTTPS first: this hop is the https try of the http URL in
        // `plain_buf` (`trying`), or its try already failed (`fell`).
        var trying = false;
        var fell = false;
        // A parked connection is tried first; when it turns out dead (the
        // server closed it), the request goes again on a fresh one — the
        // same hop, not a redirect (counting it down from zero was the
        // browser drill's first integer overflow, 2026-09-23).
        var retry_fresh = false;
        // A navigation's redirect chain stays same-site, or has left it
        // (RFC 6265bis §5.2.2: a cross-site hop makes the rest so).
        var chain_same = true;
        // `Sec-Fetch-Site` over the chain (Fetch Metadata §2.4: the
        // worst relation any hop had to the initiator).
        var fetch_site: web.framing.Site = .none;
        c.xfo_len = 0;
        c.has_xfo = false;
        c.csp_len = 0;
        c.resp_policy = null;
        while (true) {
            if (hops > max_redirects) return .{ .refused = .redirects };
            fba.reset();
            const a = fba.allocator();
            if (upgrading and !trying and !fell) switch (web.https_first.decideFor(mode, hops == 0 and exact, url, w.up_buf)) {
                .upgrade => |u| if (!h.fell_back.has(web.https_first.hostOf(url))) {
                    @memcpy(w.plain_buf[0..url.len], url);
                    w.plain_len = url.len;
                    @memcpy(w.url_buf[0..u.len], u);
                    url = w.url_buf[0..u.len];
                    trying = true;
                    logf(h.log, "webhost: {s}: {s}: trying {s} first", .{ tag, w.plain_buf[0..w.plain_len], url });
                },
                .exempt => {},
            };
            const target = http.parseUrl(url) orelse return .{ .refused = if (std.mem.indexOf(u8, url, "://") == null) .bad_url else .scheme };
            if (!w.net.attach()) return .{ .refused = .connect };
            var key_buf: [conn_key_max]u8 = undefined;
            const key = connKey(&key_buf, target);
            var reused = false;
            if (c.kept != null and !retry_fresh and usys.nowMs() - c.kept_ms < park_ms and std.mem.eql(u8, c.kept_key[0..c.kept_key_len], key)) {
                reused = true;
            } else dropParkedOn(w.net, c);
            retry_fresh = false;
            // A failure to reach the site says why in the log: the word
            // is the network service's or the TLS client's, and a page
            // only hears a code.
            const t_open = usys.nowMs();
            const conn: Conn = if (reused) blk: {
                const kept = c.kept.?;
                c.kept = null;
                c.kept_key_len = 0;
                break :blk kept;
            } else if (target.tls) switch (tlscmds.openFor(w.net, target.host, target.port, target.host, if (trying) https_try_ms else null)) {
                .conn => |tc| .{ .tls = tc },
                .failed => |why| {
                    logf(h.log, "webhost: {s}: {s}: {s}", .{ tag, url, why });
                    c.no_socket = std.mem.eql(u8, why, "no_space");
                    // A name that does not resolve is the same name over
                    // http: no fallback, no second wait.
                    if (trying and !isResolveFailure(why)) {
                        url = h.fallBack(w, c, tag, url, &trying, &fell, why);
                        continue;
                    }
                    return .{ .refused = if (isResolveFailure(why)) .resolve else .connect };
                },
            } else switch (w.net.connectHost(target.host, target.port)) {
                .sock => |s| .{ .plain = s },
                .failed => |why| {
                    logf(h.log, "webhost: {s}: {s}: {s}", .{ tag, url, why });
                    c.no_socket = std.mem.eql(u8, why, "no_space");
                    return .{ .refused = if (isResolveFailure(why)) .resolve else .connect };
                },
            };
            var req: std.ArrayList(u8) = .empty;
            var host_hdr: [300]u8 = undefined;
            const host_text = if ((target.tls and target.port == 443) or (!target.tls and target.port == 80))
                target.host
            else
                std.fmt.bufPrint(&host_hdr, "{s}:{d}", .{ target.host, target.port }) catch target.host;
            const headers_get = [_]http.Header{
                .{ .name = "Accept", .value = if (image) "image/png,image/jpeg,image/gif,image/svg+xml,image/*;q=0.5" else "text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.5" },
                .{ .name = "Accept-Encoding", .value = "identity" },
                .{ .name = "User-Agent", .value = web.agent.user_agent },
            };
            const headers_post = headers_get ++ [_]http.Header{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }};
            // A page's script request is same-origin or cross-origin by
            // the host's own record of the page's document, each hop
            // afresh (a redirect may cross); the `Origin` sent is that
            // document's. Anything else sends the origin it was given (a
            // script domain lent the network), or none.
            var ob: [1024]u8 = undefined;
            const hop_origin = originOf(url, &ob) orelse "null";
            const cross = if (jr) |*j| cors and !std.mem.eql(u8, hop_origin, if (j.origin_len == 0) "null" else j.originText()) else origin.len > 0;
            const send_origin: []const u8 = if (jr) |*j| (if (cross) (if (j.origin_len == 0) "null" else j.originText()) else "") else origin;
            // The cookies for this hop (none for a request that is not a
            // page's, or that its credentials mode or the third-party
            // setting keeps from them).
            var cookie_buf: [8192]u8 = undefined;
            var jar_ctx: ?webstore.RequestCtx = null;
            if (jr) |*j| if (pf == null) if (webstore.ensure(h)) |_| {
                jar_ctx = .{ .url = url, .top = j.topUrl(), .nav = j.nav, .user = j.user, .chain_same = chain_same, .post = post, .creds = if (cors) j.creds else wire.creds_include, .origin = if (cors) (if (j.origin_len == 0) "null" else j.originText()) else "" };
            };
            const cookie: []const u8 = if (jar_ctx) |jc| webstore.cookieHeader(h.sites.?, jc, &cookie_buf) else "";
            var all: [32]http.Header = undefined;
            var n_hdrs: usize = 0;
            const own = struct {
                fn has(xs: []const http.Header, name: []const u8) bool {
                    for (xs) |x| if (std.ascii.eqlIgnoreCase(x.name, name)) return true;
                    return false;
                }
            };
            // The script's headers, its Accept and Content-Type over the
            // broker's (a redirected POST goes on as a GET: no type).
            for (if (post and pf == null) &headers_post else &headers_get) |d| {
                if (own.has(extra_hdrs, d.name)) continue;
                all[n_hdrs] = if (pf != null and std.ascii.eqlIgnoreCase(d.name, "accept")) .{ .name = "Accept", .value = "*/*" } else d;
                n_hdrs += 1;
            }
            if (send_origin.len > 0) {
                all[n_hdrs] = .{ .name = "Origin", .value = send_origin };
                n_hdrs += 1;
            }
            if (pf) |names| {
                all[n_hdrs] = .{ .name = "Access-Control-Request-Method", .value = if (post) "POST" else "GET" };
                n_hdrs += 1;
                if (names.len > 0) {
                    all[n_hdrs] = .{ .name = "Access-Control-Request-Headers", .value = names };
                    n_hdrs += 1;
                }
            }
            for (extra_hdrs) |x| {
                if (n_hdrs == all.len - 1) break;
                if (!post and std.ascii.eqlIgnoreCase(x.name, "content-type")) continue;
                all[n_hdrs] = x;
                n_hdrs += 1;
            }
            if (cookie.len > 0) {
                all[n_hdrs] = .{ .name = "Cookie", .value = cookie };
                n_hdrs += 1;
            }
            // A page's request says where it comes from: `Referer` by the
            // document's referrer policy (Referrer Policy §8.3, the
            // default strict-origin-when-cross-origin), and the Fetch
            // Metadata headers (§2), all from the host's record of the
            // document the request is for. A navigation the user asked
            // for (typed, a bookmark) has neither referrer nor initiator.
            var ref_buf: [2048]u8 = undefined;
            if (jr) |*j| {
                const user_nav = j.nav and j.user;
                if (!user_nav) fetch_site = web.framing.Site.worst(fetch_site, web.framing.site(j.srcUrl(), url));
                if (!user_nav and j.src_len > 0 and n_hdrs + 5 < all.len) {
                    if (web.framing.referrer(j.policy, j.srcUrl(), url, &ref_buf)) |r| {
                        all[n_hdrs] = .{ .name = "Referer", .value = r };
                        n_hdrs += 1;
                    }
                }
                if (n_hdrs + 4 < all.len) {
                    const navigating = j.nav or j.frame_nav;
                    const dest: []const u8 = if (j.nav) "document" else if (j.frame_nav) "iframe" else if (j.image) "image" else if (j.cors) "empty" else switch (j.dest) {
                        .empty => "empty",
                        .script => "script",
                        .style => "style",
                        .font => "font",
                    };
                    all[n_hdrs] = .{ .name = "Sec-Fetch-Site", .value = if (user_nav) "none" else fetch_site.word() };
                    all[n_hdrs + 1] = .{ .name = "Sec-Fetch-Mode", .value = if (navigating) "navigate" else if (j.cors and !j.no_cors) "cors" else "no-cors" };
                    all[n_hdrs + 2] = .{ .name = "Sec-Fetch-Dest", .value = dest };
                    n_hdrs += 3;
                    if (user_nav) {
                        all[n_hdrs] = .{ .name = "Sec-Fetch-User", .value = "?1" };
                        n_hdrs += 1;
                    }
                }
            }
            const hdrs: []const http.Header = all[0..n_hdrs];
            http.formatRequest(a, &req, if (pf != null) "OPTIONS" else if (post) "POST" else "GET", target.path, host_text, hdrs, body, true) catch {
                logf(h.log, "webhost: {s}: {s}: the request does not fit the scratch ({d} of {d} used at hop {d})", .{ tag, url, fba.end_index, w.scratch.len, hops });
                return .{ .refused = .memory };
            };
            if (conn.send(w.net, req.items)) |_| {
                conn.close(w.net);
                if (reused) {
                    retry_fresh = true;
                    continue;
                }
                if (trying) {
                    url = h.fallBack(w, c, tag, url, &trying, &fell, "the request could not be sent");
                    continue;
                }
                return .{ .refused = .connect };
            }
            // The head, from as many receives as it takes.
            var head_buf = w.scratch[request_max..];
            var got: usize = 0;
            var head: http.Head = undefined;
            var closed = false;
            while (true) {
                // No more than the head buffer has room for: a server whose
                // head and the start of its body were queued together (a
                // slow first receive under load) once came in one 32 KB
                // receive and read as a head longer than 24 KB.
                switch (conn.recvUpTo(w.net, head_buf.len - got, stall_ms)) {
                    .data => |bytes| {
                        if (got + bytes.len > head_buf.len) {
                            conn.close(w.net);
                            logf(h.log, "webhost: {s}: {s}: the head is longer than {f}; it began \"{s}\"", .{ tag, url, shared.sizes.fmt(head_buf.len), std.mem.trimEnd(u8, head_buf[0..@min(got, 48)], "\r\n") });
                            return .{ .refused = .protocol };
                        }
                        @memcpy(head_buf[got .. got + bytes.len], bytes);
                        got += bytes.len;
                    },
                    .closed => closed = true,
                    .failed => {
                        conn.close(w.net);
                        if (reused and got == 0) {
                            logf(h.log, "webhost: {s}: the parked connection failed after {d} ms; a fresh one", .{ tag, usys.nowMs() - t_open });
                            retry_fresh = true;
                            break;
                        }
                        logf(h.log, "webhost: {s}: {s}: no head after {d} bytes (the connection failed)", .{ tag, url, got });
                        if (trying) {
                            url = h.fallBack(w, c, tag, url, &trying, &fell, "the connection failed before an answer");
                            retry_fresh = true;
                            break;
                        }
                        return .{ .refused = .connect };
                    },
                    .timeout => {
                        conn.close(w.net);
                        // A parked connection that answers nothing is retried
                        // on a fresh one for a GET; a POST is not — after a
                        // stall the server may have taken the form, and it
                        // must not be sent twice.
                        if (reused and got == 0 and !post) {
                            logf(h.log, "webhost: {s}: the parked connection stalled {d} ms; a fresh one", .{ tag, usys.nowMs() - t_open });
                            retry_fresh = true;
                            break;
                        }
                        logf(h.log, "webhost: {s}: {s}: no head after {d} bytes (the connection stalled)", .{ tag, url, got });
                        if (trying) {
                            url = h.fallBack(w, c, tag, url, &trying, &fell, "no answer in time");
                            retry_fresh = true;
                            break;
                        }
                        return .{ .refused = .connect };
                    },
                }
                if (closed and got == 0 and reused) {
                    // The server had let the parked connection go.
                    conn.close(w.net);
                    logf(h.log, "webhost: {s}: the parked connection was closed, seen after {d} ms; a fresh one", .{ tag, usys.nowMs() - t_open });
                    retry_fresh = true;
                    break;
                }
                const parsed = http.parseHead(a, head_buf[0..got]) catch |e| {
                    conn.close(w.net);
                    // What came instead, its first bytes made printable.
                    var seen: [48]u8 = undefined;
                    const sn = @min(got, seen.len);
                    for (head_buf[0..sn], seen[0..sn]) |b, *o| o.* = if (b >= 0x20 and b < 0x7f) b else '.';
                    logf(h.log, "webhost: {s}: {s}: the head does not parse: {s} ({d} bytes{s}, starting \"{s}\")", .{ tag, url[0..@min(url.len, 100)], @errorName(e), got, if (reused) " on a reused connection" else "", seen[0..sn] });
                    if (trying) {
                        url = h.fallBack(w, c, tag, url, &trying, &fell, "the answer was not HTTP");
                        retry_fresh = true;
                        break;
                    }
                    return .{ .refused = .protocol };
                };
                if (parsed) |hd| {
                    head = hd;
                    break;
                }
                if (closed) {
                    conn.close(w.net);
                    logf(h.log, "webhost: {s}: {s}: closed before the head ({d} bytes)", .{ tag, url, got });
                    if (trying) {
                        url = h.fallBack(w, c, tag, url, &trying, &fell, "the connection closed before an answer");
                        retry_fresh = true;
                        break;
                    }
                    return .{ .refused = .protocol };
                }
            }
            if (retry_fresh) continue;
            // The hop's `Set-Cookie` lines, kept or not by the same rules
            // its `Cookie` header was made by (a redirect's too: each hop
            // is its own response).
            if (jar_ctx) |jc| {
                var lines: [48][]const u8 = undefined;
                var nl: usize = 0;
                for (head.headers) |hd| if (std.ascii.eqlIgnoreCase(hd.name, "set-cookie") and nl < lines.len) {
                    lines[nl] = hd.value;
                    nl += 1;
                };
                webstore.takeSetCookies(h.sites.?, jc, lines[0..nl]);
            }
            // A preflight's answer (Fetch §4.8 step 7): judged here, its
            // connection let go; a redirect fails it (step 7's "ok
            // status" is 2xx).
            if (pf) |names| {
                conn.close(w.net);
                var hs: [64]nq.Header = undefined;
                const nh = @min(head.headers.len, hs.len);
                for (head.headers[0..nh], hs[0..nh]) |x, *y| y.* = .{ .name = x.name, .value = x.value };
                const with_creds_pf = if (jr) |*j| j.creds == wire.creds_include else false;
                const v = nq.preflightAllows(head.status, hs[0..nh], send_origin, with_creds_pf, post, names);
                if (!v.ok) {
                    logf(h.log, "webhost: {s}: {s}: preflight refused for {s}: {s} (asked for {s} with headers \"{s}\"; answered {d})", .{ tag, url, send_origin, v.why, if (post) "POST" else "GET", names, head.status });
                    return .{ .refused = .policy };
                }
                c.preflight_max_age = v.max_age_s;
                logf(h.log, "webhost: {s}: {s}: preflight allowed headers \"{s}\" for {s}, kept {d} s", .{ tag, url, names, send_origin, v.max_age_s });
                return .{ .opened = .{ .status = head.status, .url = url, .ct = "" } };
            }
            if (head.status >= 300 and head.status < 400) if (http.headerValue(head.headers, "location")) |loc| {
                // A redirect's body is left unread: the connection goes.
                conn.close(w.net);
                const base = web.url.parse(a, url, null) catch {
                    logf(h.log, "webhost: {s}: {s}: redirect from a URL that does not parse", .{ tag, url });
                    return .{ .refused = .bad_url };
                };
                const next = web.url.resolve(a, loc, &base) catch {
                    logf(h.log, "webhost: {s}: {s}: redirect to \"{s}\" does not resolve", .{ tag, url, loc[0..@min(loc.len, 300)] });
                    return .{ .refused = .bad_url };
                };
                const text = next.href(a) catch {
                    logf(h.log, "webhost: {s}: {s}: the redirect's URL does not fit the scratch ({d} of {d} used at hop {d})", .{ tag, url, fba.end_index, w.scratch.len, hops });
                    return .{ .refused = .memory };
                };
                if (text.len > w.url_buf.len) {
                    logf(h.log, "webhost: {s}: {s}: redirect to a {d}-byte URL (the most is {d})", .{ tag, url, text.len, w.url_buf.len });
                    return .{ .refused = .bad_url };
                }
                // An https try sent back over http to the host it was
                // made for is a site without working HTTPS (Chrome's loop
                // rule): the http URL, as it was asked for.
                if (trying and std.ascii.startsWithIgnoreCase(text, "http://") and
                    std.ascii.eqlIgnoreCase(web.https_first.hostOf(text), web.https_first.hostOf(w.plain_buf[0..w.plain_len])))
                {
                    url = h.fallBack(w, c, tag, url, &trying, &fell, "it redirects back to http");
                    continue;
                }
                trying = false;
                fell = false;
                if (jr) |*j| if (j.nav and !j.user) {
                    chain_same = chain_same and (j.top_len == 0 or mosslib.web.cookies.sameSite(j.topUrl(), url));
                };
                @memcpy(w.url_buf[0..text.len], text);
                url = w.url_buf[0..text.len];
                // A redirected POST is followed as a GET, as browsers do.
                post = false;
                body = "";
                hops += 1;
                continue;
            };
            // A body said to be past the limit is refused before it is
            // read: but a look at a file that is not a document goes
            // on, so the page can offer it as a download (a file over
            // the page's cap was never offered until 2026-12-13); the
            // page leaves it unread, and the download has its own limit.
            if (head.framing == .length and head.framing.length > c.limit and
                !(look and !wire.isDocumentType(http.headerValue(head.headers, "content-type") orelse "")))
            {
                conn.close(w.net);
                logf(h.log, "webhost: {s}: {s}: refused: the site says {d} bytes, past the {d} this fetch may take", .{ tag, url, head.framing.length, c.limit });
                return .{ .refused = .too_large };
            }
            // CORS (Fetch §4.9, the CORS check): the host's decision,
            // since it alone knows the page's origin and sees the head.
            // A no-cors request's cross-origin answer is not held to it:
            // it goes to the page opaque (Fetch §4.3 step 4's no-cors
            // case; `opaque` below).
            if (cross and !no_cors) {
                const allow = http.headerValue(head.headers, "access-control-allow-origin") orelse "";
                const trimmed = std.mem.trim(u8, allow, " \t");
                const with_creds = if (jr) |*j| cors and j.creds == wire.creds_include else false;
                const creds_ok = !with_creds or std.mem.eql(u8, std.mem.trim(u8, http.headerValue(head.headers, "access-control-allow-credentials") orelse "", " \t"), "true");
                const origin_ok = std.mem.eql(u8, trimmed, send_origin) or (std.mem.eql(u8, trimmed, "*") and !with_creds);
                if (!origin_ok or !creds_ok) {
                    conn.close(w.net);
                    logf(h.log, "webhost: {s}: {s}: cross-origin answer not allowed for {s} (Access-Control-Allow-Origin: \"{s}\"{s})", .{ tag, url, send_origin, trimmed, if (!creds_ok) ", credentials asked and not allowed" else if (with_creds and std.mem.eql(u8, trimmed, "*")) ", no wildcard with credentials" else "" });
                    return .{ .refused = .policy };
                }
            }
            // A document's answer: what decides whether it may be framed,
            // and its referrer policy, for the open to apply.
            if (jr) |*j| if (j.nav or j.frame_nav) {
                for (head.headers) |hd| {
                    if (std.ascii.eqlIgnoreCase(hd.name, "x-frame-options")) {
                        // Several headers are one list (HTML §7.1.7 step 3).
                        const room = c.xfo.len - c.xfo_len;
                        const sep: []const u8 = if (c.has_xfo) "," else "";
                        if (sep.len + hd.value.len <= room) {
                            @memcpy(c.xfo[c.xfo_len..][0..sep.len], sep);
                            @memcpy(c.xfo[c.xfo_len + sep.len ..][0..hd.value.len], hd.value);
                            c.xfo_len += sep.len + hd.value.len;
                        } else {
                            // Past what is kept: read as DENY (refusing is
                            // the safe way to be wrong).
                            @memcpy(c.xfo[0..4], "DENY");
                            c.xfo_len = 4;
                        }
                        c.has_xfo = true;
                    } else if (std.ascii.eqlIgnoreCase(hd.name, "content-security-policy")) {
                        // Every enforced policy's directives, one list: a
                        // `frame-ancestors` in any of them decides.
                        const sep: []const u8 = if (c.csp_len > 0) ";" else "";
                        if (c.csp_len + sep.len + hd.value.len <= c.csp.len) {
                            @memcpy(c.csp[c.csp_len..][0..sep.len], sep);
                            @memcpy(c.csp[c.csp_len + sep.len ..][0..hd.value.len], hd.value);
                            c.csp_len += sep.len + hd.value.len;
                        } else if (std.ascii.indexOfIgnoreCase(hd.value, "frame-ancestors") != null and c.csp_len + sep.len + 26 <= c.csp.len) {
                            // Too long to keep whole: a frame-ancestors in
                            // it is kept as 'none' (refusing, not guessing).
                            const none = "frame-ancestors 'none'";
                            @memcpy(c.csp[c.csp_len..][0..sep.len], sep);
                            @memcpy(c.csp[c.csp_len + sep.len ..][0..none.len], none);
                            c.csp_len += sep.len + none.len;
                        }
                    } else if (std.ascii.eqlIgnoreCase(hd.name, "referrer-policy")) {
                        if (web.framing.Policy.parseHeader(hd.value)) |rp| c.resp_policy = rp;
                    }
                }
            };
            // Where the time went: the timings are what a slow page is
            // measured by (resolve+connect, the TLS handshake, the head).
            if (reused) {
                logf(h.log, "webhost: {s}: {s}: reused connection, head {d} ms", .{ tag, url, usys.nowMs() - t_open });
            } else if (target.tls) {
                const ot = tlscmds.openTimes(conn.tls);
                logf(h.log, "webhost: {s}: {s}: resolve+connect {d} ms, handshake {d} ms, head {d} ms", .{ tag, url, ot.resolve_connect, ot.handshake, usys.nowMs() -| t_open -| ot.resolve_connect -| ot.handshake });
            } else {
                logf(h.log, "webhost: {s}: {s}: connect+head {d} ms", .{ tag, url, usys.nowMs() - t_open });
            }
            c.open = .{ .conn = conn, .framing = if (head.bodiless) .none else head.framing, .opened_ms = usys.nowMs(), .keep = head.keep };
            @memcpy(c.kept_key[0..key.len], key);
            c.kept_key_len = key.len;
            const res = &c.open.?;
            if (head.bodiless) res.done = true;
            if (res.framing == .length) {
                res.remaining = res.framing.length;
                if (res.remaining == 0) res.done = true;
            }
            const rest = head_buf[head.len..got];
            @memcpy(res.stash[0..rest.len], rest);
            res.stash_len = rest.len;
            // A connection already closed delivers only what is in hand.
            if (closed and res.framing == .none) res.done = rest.len == 0;
            if (closed and res.framing == .chunked) res.done = rest.len == 0;
            return .{ .opened = .{ .status = head.status, .url = url, .ct = http.headerValue(head.headers, "content-type") orelse "", .headers = head.headers, .cross = cross, .creds = if (jr) |*j| cors and j.creds == wire.creds_include else false, .@"opaque" = cross and no_cors } };
        }
    }

    /// An https try failed for a reason a site without HTTPS gives: say
    /// so in the log, remember the host, leave it for the app, and go
    /// back to the http URL in `plain_buf` — the same hop, never
    /// upgraded again (`fell`).
    fn fallBack(h: *Host, w: *Work, c: *Client, tag: []const u8, tried: []const u8, trying: *bool, fell: *bool, why: []const u8) []const u8 {
        h.noteFallback(w, c, tag, tried, why);
        trying.* = false;
        fell.* = true;
        @memcpy(w.url_buf[0..w.plain_len], w.plain_buf[0..w.plain_len]);
        return w.url_buf[0..w.plain_len];
    }

    /// The fallback's word: the log line that says why, the host kept
    /// for the session, the host left on the client for its app.
    fn noteFallback(h: *Host, w: *Work, c: *Client, tag: []const u8, tried: []const u8, why: []const u8) void {
        const plain = w.plain_buf[0..w.plain_len];
        const host = web.https_first.hostOf(plain);
        warnf(h.log, "webhost: {s}: {s} failed ({s}); loading {s} without HTTPS", .{ tag, tried, why, plain });
        h.fell_back.add(host);
        c.fallback_len = @min(host.len, c.fallback.len);
        @memcpy(c.fallback[0..c.fallback_len], host[0..c.fallback_len]);
    }

    /// The browser's HTTPS mode for a page (its leaf's word), and
    /// whether its next navigation is the user's explicit `http://`.
    pub fn setHttpsMode(h: *Host, id: PageId, mode: web.https_first.Mode) void {
        h.lock.acquire();
        defer h.lock.release();
        h.broker_lock.acquire();
        defer h.broker_lock.release();
        h.pages[id].client.https_mode = mode;
    }

    pub fn setExactNext(h: *Host, id: PageId, exact: bool) void {
        h.lock.acquire();
        defer h.lock.release();
        h.broker_lock.acquire();
        defer h.broker_lock.release();
        h.pages[id].client.exact_next = exact;
    }

    /// The host a page's last navigation fell back to http for, taken
    /// once (empty: none) into `out`.
    pub fn takeFallback(h: *Host, id: PageId, out: []u8) []const u8 {
        h.lock.acquire();
        defer h.lock.release();
        h.broker_lock.acquire();
        defer h.broker_lock.release();
        const c = &h.pages[id].client;
        const n = @min(c.fallback_len, out.len);
        @memcpy(out[0..n], c.fallback[0..n]);
        c.fallback_len = 0;
        return out[0..n];
    }

    /// The cookie and CORS context of a page's open, from the host's
    /// record of the page: its document (`doc`), whether the window asked
    /// for this navigation (`nav_user`, taken by it), and of the page's
    /// word only the request's kind and credentials mode. `legacy_cors`:
    /// a page that sent its origin (the older wire) made a script's
    /// request; the origin it sent is not used.
    pub fn jarReq(p: *Page, flags: u64, legacy_cors: bool) JarReq {
        return jarReqFor(p, flags, legacy_cors, .{});
    }

    /// `jarReq` for a request made for document `req.doc` of the page
    /// (a frame's, by the host's record of it: an unknown slot is an
    /// opaque document, with no origin and no cookies).
    pub fn jarReqFor(p: *Page, flags: u64, legacy_cors: bool, req: wire.Req) JarReq {
        var j: JarReq = .{};
        // A frame whose chain leaves the top's site has no site for
        // cookies (`top` empty): every request it makes is third-party.
        if (req.doc == 0 or chainSameSite(p, req.doc)) {
            j.top_len = @min(p.doc_len, j.top.len);
            @memcpy(j.top[0..j.top_len], p.doc[0..j.top_len]);
        }
        const src = if (req.frame_nav) docOf(p, req.doc) else docOf(p, req.doc);
        if (src.len <= j.src.len) {
            @memcpy(j.src[0..src.len], src);
            j.src_len = src.len;
        }
        var ob: [8192]u8 = undefined;
        if (originOf(src, &ob)) |o| if (o.len <= j.origin.len) {
            @memcpy(j.origin[0..o.len], o);
            j.origin_len = o.len;
        };
        j.frame_nav = req.frame_nav;
        j.dest = req.dest;
        j.image = flags & wire.open_image != 0;
        // The request's policy, else its document's (Referrer Policy
        // §8.3: the element's attribute, then the document's).
        const doc_policy = if (req.doc == 0) p.doc_policy else p.frames[req.doc].policy;
        j.policy = if (req.policy != 0) @enumFromInt(req.policy) else doc_policy;
        j.nav = flags & wire.open_look != 0;
        if (j.nav) {
            j.user = p.nav_user;
            p.nav_user = false;
        }
        j.cors = !j.nav and (flags & wire.open_cors != 0 or legacy_cors);
        j.no_cors = j.cors and (flags & wire.open_no_cors != 0 or flags & wire.fetch_detached != 0);
        j.creds = switch ((flags >> wire.open_creds_shift) & 3) {
            wire.creds_omit => wire.creds_omit,
            wire.creds_include => wire.creds_include,
            else => if (j.cors) wire.creds_same_origin else wire.creds_include,
        };
        return j;
    }

    fn open(h: *Host, id: PageId, off_word: u64, len: u64, flags: u64) void {
        const p = &h.pages[id];
        const d = p.data();
        const req = wire.Req.of(off_word);
        const off = off_word & 0xffff_ffff;
        if (req.frame_nav) return h.openFrame(id, req, off, len, flags);
        if (off > d.len or len > d.len - off or len == 0) return h.refuse(.bad_url);
        // A POST's body follows the URL in the data buffer; copied out,
        // since the buffer is about to carry the answer.
        const body_len: usize = @intCast(@min((flags >> 8) & 0xffffff, h.body.len));
        const origin_len: usize = @intCast(@min((flags >> 32) & 0xffff, h.origin_buf.len));
        if (off + len + body_len + origin_len > d.len) return h.refuse(.bad_url);
        @memcpy(h.body[0..body_len], d[off + len .. off + len + body_len]);
        @memcpy(h.origin_buf[0..origin_len], d[off + len + body_len .. off + len + body_len + origin_len]);
        var tag_buf: [24]u8 = undefined;
        const tag = std.fmt.bufPrint(&tag_buf, "page {d}", .{id}) catch "page";
        const look = flags & wire.open_look != 0;
        p.client.look = look;
        p.client.image = flags & wire.open_image != 0;
        p.client.jar = jarReqFor(p, flags, origin_len > 0, req);
        switch (h.brokerOpenFrom(&p.client, d[off .. off + len], flags & 1 != 0, h.body[0..body_len], h.origin_buf[0..origin_len], tag)) {
            .refused => |code| {
                // A navigation that failed shows an error page: an opaque
                // origin, with no storage and no cookies.
                if (look) noteDocument(p, "");
                h.refuse(code);
            },
            .opened => |op| {
                // A navigation that opened a document: what the page
                // shows next is that URL's (a download leaves the page
                // as it was).
                if (look and wire.isDocumentType(op.ct)) {
                    noteDocument(p, op.url);
                    if (p.client.resp_policy) |rp| p.doc_policy = rp;
                }
                // The answer: status, then the final URL and the content
                // type in the data buffer.
                const url_len = @min(op.url.len, d.len);
                @memcpy(d[0..url_len], op.url[0..url_len]);
                const ct_len = @min(op.ct.len, d.len - url_len);
                @memcpy(d[url_len .. url_len + ct_len], op.ct[0..ct_len]);
                h.reply(.{ .opened = .{ .status = op.status, .url_len = url_len, .type_len = ct_len } }, 0);
            },
        }
    }

    /// A frame's navigation (HTML §7.4.2 "navigate" for a child
    /// navigable): the page asks for slot `req.target`'s document from
    /// its document `req.doc`. The host opens it as an `iframe`
    /// navigation from that document, refuses a document whose
    /// `X-Frame-Options` or `frame-ancestors` forbid this place among the
    /// page's documents, and records what it admitted: the page's later
    /// requests for that slot are this URL's. A failure leaves the slot
    /// with no document (an opaque origin).
    fn openFrame(h: *Host, id: PageId, req: wire.Req, off: u64, len: u64, flags: u64) void {
        const p = &h.pages[id];
        const d = p.data();
        if (off > d.len or len > d.len - off or len == 0) return h.refuse(.bad_url);
        if (req.target == 0 or req.target == req.doc) return h.refuse(.bad_url);
        // The parent must be a document the host loaded for this page.
        if (req.doc != 0 and !p.frames[req.doc].live) return h.refuse(.policy);
        // A frame's form posted (its body follows the URL, as an open's
        // does): the navigation is a POST, judged and recorded as any.
        const post = flags & 1 != 0;
        const body_len: usize = if (post) @intCast(@min((flags >> 8) & 0xffffff, h.body.len)) else 0;
        if (off + len + body_len > d.len) return h.refuse(.bad_url);
        @memcpy(h.body[0..body_len], d[off + len .. off + len + body_len]);
        const f = &p.frames[req.target];
        f.live = false;
        var tag_buf: [32]u8 = undefined;
        const tag = std.fmt.bufPrint(&tag_buf, "page {d} frame {d}", .{ id, req.target }) catch "page";
        p.client.look = false;
        p.client.image = false;
        p.client.jar = jarReqFor(p, flags & ~(wire.open_look | wire.open_cors), false, req);
        switch (h.brokerOpenFrom(&p.client, d[off .. off + len], post, h.body[0..body_len], "", tag)) {
            .refused => |code| h.refuse(code),
            .opened => |op| {
                const verdict = frameVerdict(p, &p.client, req.doc, op.url);
                if (verdict != .allowed) {
                    logf(h.log, "webhost: {s}: {s}: not shown in a frame: {s}", .{ tag, op.url[0..@min(op.url.len, 200)], verdict.word() });
                    h.brokerCancel(&p.client);
                    return h.refuse(.framing);
                }
                if (op.url.len <= f.url.len) {
                    @memcpy(f.url[0..op.url.len], op.url);
                    f.len = op.url.len;
                    f.parent = req.doc;
                    f.policy = p.client.resp_policy orelse .default;
                    f.live = true;
                }
                const url_len = @min(op.url.len, d.len);
                @memcpy(d[0..url_len], op.url[0..url_len]);
                const ct_len = @min(op.ct.len, d.len - url_len);
                @memcpy(d[url_len .. url_len + ct_len], op.ct[0..ct_len]);
                h.reply(.{ .opened = .{ .status = op.status, .url_len = url_len, .type_len = ct_len } }, 0);
            },
        }
    }

    fn chunkReply(h: *Host, len: usize, end: wire.ChunkEnd) void {
        h.reply(.{ .chunk = .{ .len = len, .done = @intFromEnum(end) } }, 0);
    }

    pub fn brokerRead(h: *Host, c: *Client, out: []u8, tag: []const u8) ReadOut {
        if (c.local_left) |left| {
            const n = @min(left.len, out.len);
            @memcpy(out[0..n], left[0..n]);
            c.local_left = if (n == left.len) null else left[n..];
            return .{ .len = n, .end = if (n == left.len) .done else .more };
        }
        if (c.exit) |*x| return h.exitRead(x, out, tag);
        return h.readBody(h.net, c, out, tag, .fill);
    }

    /// How a read waits: `fill` the chunk (a page reading a document in
    /// 256 KB pieces makes a hundred calls for a large one, not ten
    /// thousand); `ready`: never wait for the wire — receive only when a
    /// poll says the connection has something (or has closed), at most
    /// once, and stop when what is in hand is spent (`brokerReadReady`);
    /// `some`: wait for the first receive, then stop when what is in hand
    /// is spent (a fetch worker, whose page hears every arrival).
    pub const ReadMode = enum { fill, ready, some };

    /// The body of `c`'s open resource into `out`, over `net`.
    pub fn readBody(h: *Host, net: *Net, c: *Client, out: []u8, tag: []const u8, mode: ReadMode) ReadOut {
        const res: *Resource = if (c.open) |*r| r else return .{ .len = 0, .end = .failed };
        var produced: usize = 0;
        var received = false;
        while (produced < out.len and !res.done) {
            // Bytes in hand first, then the wire.
            var in: []const u8 = res.stash[res.stash_off..res.stash_len];
            if (in.len == 0 and mode == .some and received) break;
            if (in.len == 0 and mode == .ready) {
                if (received) break;
                const ready = switch (res.conn) {
                    .plain => |s| net.pollRaw(s),
                    .tls => |t| tlscmds.poll(t),
                } orelse {
                    logf(h.log, "webhost: {s}: the body's connection is gone", .{tag});
                    finishOn(net, c);
                    return .{ .len = 0, .end = .failed };
                };
                if (!ready.readable and !ready.closed) break;
            }
            if (in.len == 0) {
                received = true;
                switch (res.conn.recvFor(net, stall_ms)) {
                    .data => |bytes| {
                        @memcpy(res.stash[0..bytes.len], bytes);
                        res.stash_off = 0;
                        res.stash_len = bytes.len;
                        in = res.stash[0..bytes.len];
                    },
                    .closed => {
                        // The end of an unframed body; anything else cut short.
                        if (res.framing == .none or (res.framing == .length and res.remaining == 0)) {
                            res.done = true;
                            break;
                        }
                        logf(h.log, "webhost: {s}: the body was cut short (closed, {s} framing)", .{ tag, @tagName(res.framing) });
                        finishOn(net, c);
                        return .{ .len = 0, .end = .failed };
                    },
                    .failed => {
                        logf(h.log, "webhost: {s}: the body's connection failed", .{tag});
                        finishOn(net, c);
                        return .{ .len = 0, .end = .failed };
                    },
                    .timeout => {
                        logf(h.log, "webhost: {s}: the body stalled for {d} ms", .{ tag, stall_ms });
                        finishOn(net, c);
                        return .{ .len = 0, .end = .failed };
                    },
                }
            }
            const room = out[produced..];
            const before = produced;
            switch (res.framing) {
                .length => {
                    const n = @min(@min(in.len, room.len), res.remaining);
                    @memcpy(room[0..n], in[0..n]);
                    res.stash_off += n;
                    res.remaining -= n;
                    produced += n;
                    res.got_bytes += n;
                    if (res.remaining == 0) {
                        res.done = true;
                        // A body that took its time is worth a line (a
                        // window of loss, a slow peer); the quick ones are not.
                        const took = usys.nowMs() - res.opened_ms;
                        if (took >= slow_body_ms) logf(h.log, "webhost: {s}: body {f} in {d} ms", .{ tag, shared.sizes.fmt(res.got_bytes), took });
                    }
                },
                .none => {
                    const n = @min(in.len, room.len);
                    @memcpy(room[0..n], in[0..n]);
                    res.stash_off += n;
                    produced += n;
                },
                .chunked => {
                    const fed = res.chunks.feed(in, room);
                    res.stash_off += fed.consumed;
                    produced += fed.produced;
                    if (fed.failed) {
                        finishOn(net, c);
                        return .{ .len = 0, .end = .failed };
                    }
                    if (res.chunks.done) res.done = true;
                },
            }
            res.served += produced - before;
            if (res.served > c.limit) {
                logf(h.log, "webhost: {s}: the body passed the {d} bytes this fetch may take", .{ tag, c.limit });
                c.over = true;
                finishOn(net, c);
                return .{ .len = 0, .end = .failed };
            }
        }
        const end: wire.ChunkEnd = if (res.done) .done else .more;
        if (res.done) finishOn(net, c);
        return .{ .len = produced, .end = end };
    }

    /// The body's length when the head gave one (`Content-Length`), for
    /// a download's "so much of so much"; null for chunked or unframed.
    pub fn openLength(c: *const Client) ?u64 {
        const res = if (c.open) |*r| r else return null;
        return switch (res.framing) {
            .length => |n| n,
            else => null,
        };
    }

    /// `brokerRead` for a client that must not hold the host's lock
    /// while a slow server makes up its mind (a download, beside the
    /// pages and the window): only what is to hand now — the bytes that
    /// came with the head, then whatever the connection already holds
    /// (asked with a poll, read with the usual stall limit, since a
    /// read begun on a readable connection finishes its record) — and
    /// `.more` with nothing when nothing is. The caller waits outside
    /// the lock and keeps its own stall clock. Every limit of
    /// `brokerRead` holds: the framing, the size cap, a cut-short body.
    pub fn brokerReadReady(h: *Host, c: *Client, out: []u8, tag: []const u8) ReadOut {
        if (c.local_left != null or c.exit != null) return h.brokerRead(c, out, tag);
        return h.readBody(h.net, c, out, tag, .ready);
    }

    /// A finished response: its connection is parked for the next
    /// request when it may be (read to its end, and the server said
    /// keep-alive), else closed.
    fn read(h: *Host, id: PageId, max: u64) void {
        const p = &h.pages[id];
        var tag_buf: [24]u8 = undefined;
        const tag = std.fmt.bufPrint(&tag_buf, "page {d}", .{id}) catch "page";
        const r = h.brokerRead(&p.client, p.data()[0..@min(max, p.data_len)], tag);
        h.chunkReply(r.len, r.end);
    }

    /// Drop what `c` has open (a cancel, a teardown).
    pub fn brokerCancel(h: *Host, c: *Client) void {
        c.local_left = null;
        if (c.exit) |*x| {
            if (x.reading) x.reading = false;
            _ = usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .cancel = .{ .client = x.id, .key = x.key } }, 0);
            return;
        }
        if (c.open) |*res| res.conn.close(h.net);
        c.open = null;
    }

    // ------------------------------------------- the exit node (node 1)
    //
    // Window side: a client whose fetches go through a peer's `webexit`.
    // Every call there answers at once (a fetch may stall past the
    // fabric's call limit), so an open or a read is started and polled
    // for; the serving thread waits here as it would on a socket.

    /// How long an open or a read is waited for at the exit before it
    /// is given up (the exit's own stall limit is shorter).
    const exit_wait_ms: u64 = 20_000;
    const exit_poll_ms: u64 = 10;

    /// Route the page's fetches through `node`'s exit, dialed via `fab`
    /// (what was open is dropped). False with why in the log.
    pub fn setExit(h: *Host, id: PageId, fab: u64, node: u64) bool {
        h.lock.acquire();
        defer h.lock.release();
        h.broker_lock.acquire();
        defer h.broker_lock.release();
        const p = &h.pages[id];
        if (!p.used) return false;
        h.clearExitLocked(&p.client);
        if (node == 0) return true;
        h.brokerCancel(&p.client);
        h.dropParked(&p.client);
        const words = shared.strToWords(wire.exit_name);
        const chan: u64 = switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab, .{ .remote_connect = .{ .node = node, .a = words[0], .b = words[1] } }, 0)) {
            .ok => |ok| switch (ok.rep) {
                .found => ok.cap,
                .fab_err => |e| {
                    warnf(h.log, "webhost: node {d}: dialing {s} refused: {s}", .{ node, wire.exit_name, @tagName(std.enums.fromInt(shared.FabErr, e.code) orelse .refused) });
                    return false;
                },
                else => return false,
            },
            .err => |e| {
                warnf(h.log, "webhost: node {d}: the fabric did not answer: {s}", .{ node, @tagName(e) });
                return false;
            },
        };
        if (chan == 0) return false;
        const sh = usys.shmCreate(shared.fab_bulk_pages);
        if (sh.err != .ok) {
            _ = usys.capDrop(chan);
            return false;
        }
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(sh.data[0]);
            _ = usys.capDrop(chan);
            return false;
        }
        switch (usys.callTyped(wire.ExitReq, wire.ExitResp, chan, .hello, sh.data[0])) {
            .ok => |rep| switch (rep) {
                .client => |cl| {
                    p.client.exit = .{ .chan = chan, .node = node, .buf_va = m.data[0], .buf_len = @intCast(m.data[1] * 4096), .id = cl.id, .key = cl.key };
                    logf(h.log, "webhost: page {d}: fetching through node {d} (exit client {d})", .{ id, node, cl.id });
                    return true;
                },
                else => warnf(h.log, "webhost: node {d}: the exit refused a client", .{node}),
            },
            .err => |e| warnf(h.log, "webhost: node {d}: the exit did not answer the hello: {s}", .{ node, @tagName(e) }),
        }
        _ = usys.shmUnmap(m.data[0]);
        _ = usys.capDrop(chan);
        return false;
    }

    /// Which exit node the page fetches through (0: none).
    pub fn exitOf(h: *Host, id: PageId) u64 {
        h.lock.acquire();
        defer h.lock.release();
        const p = &h.pages[id];
        if (!p.used) return 0;
        return if (p.client.exit) |x| x.node else 0;
    }

    fn clearExitLocked(h: *Host, c: *Client) void {
        _ = h;
        const x = &(c.exit orelse return);
        _ = usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .bye = .{ .client = x.id, .key = x.key } }, 0);
        _ = usys.capDrop(x.chan);
        _ = usys.shmUnmap(x.buf_va);
        c.exit = null;
    }

    fn exitOpen(h: *Host, x: *Exit, url_in: []const u8, post: bool, body: []const u8, origin: []const u8, look_open: bool, tag: []const u8) OpenOut {
        const buf = x.buf();
        if (url_in.len == 0 or url_in.len > h.url_buf.len or 6 + url_in.len + body.len + origin.len > buf.len) return .{ .refused = .bad_url };
        wire.putU16(buf[0..2], url_in.len);
        wire.putU16(buf[2..4], body.len);
        wire.putU16(buf[4..6], origin.len);
        @memcpy(buf[6 .. 6 + url_in.len], url_in);
        @memcpy(buf[6 + url_in.len .. 6 + url_in.len + body.len], body);
        @memcpy(buf[6 + url_in.len + body.len .. 6 + url_in.len + body.len + origin.len], origin);
        x.reading = false;
        const look: u64 = if (look_open) wire.open_look else 0;
        switch (usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .open = .{ .client = x.id, .flags = (if (post) @as(u64, 1) else 0) | look, .key = x.key } }, 0)) {
            .ok => |rep| switch (rep) {
                .pending => {},
                .refused => |rf| return .{ .refused = std.enums.fromInt(wire.RefuseCode, rf.code) orelse .policy },
                else => return .{ .refused = .connect },
            },
            .err => |e| {
                warnf(h.log, "webhost: {s}: the exit on node {d} is gone: {s}", .{ tag, x.node, @tagName(e) });
                return .{ .refused = .connect };
            },
        }
        const started = usys.nowMs();
        while (usys.nowMs() - started < exit_wait_ms) {
            usys.sleepMs(exit_poll_ms);
            switch (usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .poll = .{ .client = x.id, .key = x.key } }, 0)) {
                .ok => |rep| switch (rep) {
                    .pending => continue,
                    .opened => |op| {
                        const un: usize = @intCast(@min(op.url_len, h.url_buf.len));
                        @memcpy(h.url_buf[0..un], buf[0..un]);
                        const cn: usize = @intCast(@min(op.type_len, h.ct_buf.len));
                        @memcpy(h.ct_buf[0..cn], buf[op.url_len .. op.url_len + cn]);
                        logf(h.log, "webhost: {s}: {s}: opened through node {d} in {d} ms", .{ tag, h.url_buf[0..un], x.node, usys.nowMs() - started });
                        return .{ .opened = .{ .status = op.status, .url = h.url_buf[0..un], .ct = h.ct_buf[0..cn] } };
                    },
                    .refused => |rf| return .{ .refused = std.enums.fromInt(wire.RefuseCode, rf.code) orelse .policy },
                    else => return .{ .refused = .connect },
                },
                .err => return .{ .refused = .connect },
            }
        }
        warnf(h.log, "webhost: {s}: the exit on node {d} took too long to open", .{ tag, x.node });
        _ = usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .cancel = .{ .client = x.id, .key = x.key } }, 0);
        return .{ .refused = .connect };
    }

    fn exitRead(h: *Host, x: *Exit, out: []u8, tag: []const u8) ReadOut {
        const buf = x.buf();
        const max = @min(out.len, buf.len);
        switch (usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .read = .{ .client = x.id, .max = max, .key = x.key } }, 0)) {
            .ok => |rep| switch (rep) {
                .pending => {},
                .chunk => |ch| {
                    const n: usize = @intCast(@min(ch.len, max));
                    @memcpy(out[0..n], buf[0..n]);
                    return .{ .len = n, .end = std.enums.fromInt(wire.ChunkEnd, ch.done) orelse .failed };
                },
                else => return .{ .len = 0, .end = .failed },
            },
            .err => |e| {
                warnf(h.log, "webhost: {s}: the exit on node {d} is gone: {s}", .{ tag, x.node, @tagName(e) });
                return .{ .len = 0, .end = .failed };
            },
        }
        const started = usys.nowMs();
        while (usys.nowMs() - started < exit_wait_ms) {
            usys.sleepMs(exit_poll_ms);
            switch (usys.callTyped(wire.ExitReq, wire.ExitResp, x.chan, .{ .poll = .{ .client = x.id, .key = x.key } }, 0)) {
                .ok => |rep| switch (rep) {
                    .pending => continue,
                    .chunk => |ch| {
                        const n: usize = @intCast(@min(ch.len, max));
                        @memcpy(out[0..n], buf[0..n]);
                        return .{ .len = n, .end = std.enums.fromInt(wire.ChunkEnd, ch.done) orelse .failed };
                    },
                    else => return .{ .len = 0, .end = .failed },
                },
                .err => return .{ .len = 0, .end = .failed },
            }
        }
        warnf(h.log, "webhost: {s}: the exit on node {d} took too long to read", .{ tag, x.node });
        return .{ .len = 0, .end = .failed };
    }
};

/// A finished response: its connection is parked for the next request
/// when it may be (read to its end, and the server said keep-alive),
/// else closed.
pub fn finishOn(net: *Net, c: *Client) void {
    if (c.open) |*res| {
        if (res.done and res.keep and res.framing != .none) {
            if (c.kept) |k| k.close(net);
            c.kept = res.conn;
            c.kept_ms = usys.nowMs();
        } else {
            res.conn.close(net);
            c.kept_key_len = 0;
        }
    }
    c.open = null;
}

pub fn dropParkedOn(net: *Net, c: *Client) void {
    if (c.kept) |k| k.close(net);
    c.kept = null;
    c.kept_key_len = 0;
}

/// What an open works in: the network view it goes over, the URL and
/// its redirects, the head and request, HTTPS first's two URLs. The
/// serving thread's are the host's own (`Host.mainWork`); a fetch
/// worker has its own (`webfetch`), so its open needs no lock but the
/// view's buffer's.
pub const Work = struct {
    net: *Net,
    url_buf: []u8,
    scratch: []u8,
    plain_buf: []u8,
    up_buf: []u8,
    plain_len: usize = 0,
};

pub const work_scratch = head_max + request_max + url_work;

/// A line that does not fit is cut at the buffer, not dropped.
pub fn logf(log: u64, comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    _ = usys.log(log, w.buffered());
}

/// The same line, said whatever the level: something failed or was refused.
pub fn warnf(log: u64, comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    _ = usys.warn(log, w.buffered());
}
