//! The `page` leaf's machinery for the GUI runtime: page domains as
//! declarative widgets. A `{ kind: "page", id, url, nav, visible }`
//! leaf in the view tree spawns a page domain the first time its id
//! is seen, navigates it when `url` (or the `nav` nonce) changes,
//! gives it a viewport-sized pixel buffer while it is visible and
//! takes it back when it is not, and reaps the domain when the leaf
//! is gone from the tree — lifetime is the tree's, like a scroll slot,
//! so a closed tab is a dead domain and the window's exit takes every
//! page with it. The runtime blits the page's pixels inside the leaf's
//! rect and nowhere else, and routes the pointer, wheel and keys inside
//! that rect to the page.
//!
//! The pages are served on a thread of their own, since the GUI loop
//! blocks on the compositor; what the pages report (title, url, load,
//! hover, a death) queues here and the loop, ticking, turns each into a
//! coarse event for the app's `update`.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const usys = @import("usys.zig");
const webhost = @import("webhost.zig");
const tlscmds = @import("tlscmds.zig");
const progload = @import("progload.zig");
const loader = @import("loader.zig");
const fscmds = @import("fscmds.zig");
const netcmds = @import("netcmds.zig");
const clip = @import("clipboard.zig");
const wire = shared.web;

pub const max_slots = webhost.max_pages;

pub const Slot = struct {
    used: bool = false,
    seen: bool = false,
    id: [64]u8 = undefined,
    id_len: usize = 0,
    page: webhost.PageId = 0,
    /// The node hosting the page (0: this one); a leaf naming another
    /// gets a fresh page there.
    node: u64 = 0,
    /// The node whose network the page's fetches leave through (0:
    /// this one), as last told to the host.
    exit: u64 = 0,
    /// The URL last commanded, and the `nav` nonce it was commanded under.
    url: [2048]u8 = undefined,
    url_len: usize = 0,
    nav: i64 = 0,
    loaded_once: bool = false,
    /// The viewport the page was last given (0 × 0 hidden).
    w: u32 = 0,
    h: u32 = 0,
    /// The rect it was painted at this render (surface-local, and the
    /// screen row of its top), for routing input.
    x: usize = 0,
    y: usize = 0,
    sy: isize = 0,
    /// The page's commit count at the last blit: a newer one is dirty.
    blitted: usize = 0,
    /// Where the last render blitted the page: the clip it was blitted
    /// under and the scroll offset of its viewport, and the render it
    /// was in. A frame the page commits between renders is blitted
    /// there alone (`guicmds`), the window's other pixels as they are.
    blit_render: u32 = 0,
    blit_clip: [4]usize = .{ 0, 0, 0, 0 },
    blit_offset_y: isize = 0,
    /// Why its page ended, shown where the page was (empty: alive).
    ended: [200]u8 = undefined,
    ended_len: usize = 0,
    /// What the page was last told: its zoom, the appearance, the find,
    /// whether scripts run, its navigations' HTTPS mode.
    scripts: ?bool = null,
    https: ?mosslib.web.https_first.Mode = null,
    zoom: u32 = 0,
    theme: u64 = std.math.maxInt(u64),
    find: [256]u8 = undefined,
    find_len: usize = 0,
    find_nav: i64 = 0,
    find_sent: bool = false,
    /// The last Back/Forward within the document sent (`step_nav`).
    step_nav: i64 = 0,
    /// When the page was last commanded, and whether it has been told
    /// the input went quiet since (once).
    last_cmd_ms: u64 = 0,
    idle_sent: bool = true,
    /// The last selection the page reported (what Copy takes).
    sel: [2048]u8 = undefined,
    sel_len: usize = 0,
    logged_x: usize = 0,
    logged_y: usize = 0,
    logged_w: u32 = 0,
    logged_h: u32 = 0,
    /// The asynchronous scroll (`scroll`): where the window shows the
    /// page now (document pixels; null: where the page is), a smooth
    /// move's start, end and moment, and a wheel the page was asked
    /// about (a listener may cancel it) and until when it is waited for.
    shown_y: ?f64 = null,
    anim_from: f64 = 0,
    anim_to: f64 = 0,
    anim_t0: u64 = 0,
    animating: bool = false,
    wheel_moved: bool = false,
    ask_serial: u32 = 0,
    ask_until: u64 = 0,
    /// The window moved what it shows since the last blit.
    moved: bool = false,
    /// This gesture's numbers, said when the input goes quiet.
    as: AsyncStats = .{},
    /// The page has left the user's input waiting `busy_after_ms` or
    /// more: the leaf says so over its foot (`busyChanged`).
    busy: bool = false,
    /// When the window last said it showed ground (`sayGround`), and the
    /// reason the page has no buffer, said once.
    ground_said_ms: u64 = 0,
    buf_said: bool = false,
    buf_why: [96]u8 = undefined,
    buf_why_len: usize = 0,

    pub fn idText(s: *const Slot) []const u8 {
        return s.id[0..s.id_len];
    }
    pub fn urlText(s: *const Slot) []const u8 {
        return s.url[0..s.url_len];
    }

    fn touched(s: *Slot) void {
        s.last_cmd_ms = usys.nowMs();
        s.idle_sent = false;
    }
};

pub var slots: [max_slots]Slot = @splat(.{});

/// An asynchronous scroll's numbers, for the line the window says when
/// the input goes quiet (`tick`).
pub const AsyncStats = struct {
    steps: u64 = 0,
    px: u64 = 0,
    /// The blits that showed a move before the page's frame: their cost.
    moves: u64 = 0,
    move_us: u64 = 0,
    worst_move_us: u64 = 0,
    /// Rows shown as the page's ground (past the tile), in pixels.
    ground_px: u64 = 0,
    /// Wheels a listener was asked about, and those it let time run out.
    asked: u64 = 0,
    timed_out: u64 = 0,
    /// Wheels over a scroll container, left to the page.
    to_page: u64 = 0,
    /// Moved frames composed with the pinned layers held still, and
    /// those shown where the page has them (layers owed, or pinned
    /// content over the whole view).
    composed: u64 = 0,
    held: u64 = 0,
    /// Frames shown ahead of the page, and those of them with any row of
    /// ground (past the tile's sides).
    moved_frames: u64 = 0,
    ground_frames: u64 = 0,
};

/// A page that has left the user's input waiting this long is shown as
/// busy (a script running: scrolling still works, a click waits).
pub const busy_after_ms: u64 = 5000;

/// Whether any shown page's busy state changed since the last check
/// (the window renders again to show or hide its note), said in the log.
pub fn busyChanged() bool {
    const now = usys.nowMs();
    var changed = false;
    for (&slots) |*s| {
        if (!s.used or s.w == 0) continue;
        host.lock.acquire();
        const wait = host.page(s.page).inputWait(now);
        host.lock.release();
        const busy = wait >= busy_after_ms;
        if (busy == s.busy) continue;
        s.busy = busy;
        changed = true;
        if (busy) webhost.logf(log_h, "page {s}: busy: the user's input has waited {d} ms (a script is running); said over its foot", .{ s.idText(), wait }) else webhost.logf(log_h, "page {s}: answering again", .{s.idText()});
    }
    return changed;
}

/// How long the window waits for a page whose non-passive wheel listener
/// may cancel a scroll before it scrolls anyway (and says so): what a
/// browser's compositor waits for its main thread, give or take.
const wheel_ask_ms: u64 = 150;
/// A smooth wheel step: an ease-out over this long, restarted from where
/// it is by each notch (the notches add up).
const smooth_ms: u64 = 120;

/// What a page reported, for the app: `{ id, kind, text, code }`.
pub const Event = struct {
    id: [64]u8 = undefined,
    id_len: usize = 0,
    kind: Kind,
    code: u64 = 0,
    /// As long as a URL may be (the page's and the host's buffers): a
    /// 2026-byte URL cut to 512 here left the app showing a URL the page
    /// did not, so the leaf reloaded the cut one (Google's bot wall,
    /// 2026-10-09).
    text: [2048]u8 = undefined,
    text_len: usize = 0,

    /// `picture` is not a page's: a viewer was handed one (`guipicture`),
    /// and the news travels the same way.
    /// `fallback` is the broker's, not the page's: the host a
    /// navigation's https try failed for, loaded over http instead.
    pub const Kind = enum { title, url, load, hover, crashed, unavailable, download, found, selection, focus, picture, fallback };

    pub fn idText(e: *const Event) []const u8 {
        return e.id[0..e.id_len];
    }
    pub fn textOf(e: *const Event) []const u8 {
        return e.text[0..e.text_len];
    }
};

/// Reserved (`usys.reserved`): committed by the first news queued, so
/// a program that hosts no page and shows no picture holds none of it.
/// Refused, the news is dropped, as when the queue is full.
var events: [32]Event align(4096) linksection(usys.reserved) = undefined;
var events_once: usys.Once = .{};
var ev_head: usize = 0;
var ev_tail: usize = 0;
var ev_lock: webhost.Lock = .{};

// ------------------------------------------------------------ the host

var spawner: u64 = 0;
/// The fabric, for pages hosted on other nodes (0: none).
var fab: u64 = 0;
var net: ?*netcmds.Net = null;
var view: u64 = 0;
var view_buf: [*]u8 = undefined;
var view_is_assets = false;
var stores: []const ?fscmds.Store = &.{};
var log_h: u64 = 0;
/// The page host: reserved (`usys.reserved`), committed when the first
/// page is hosted (`ensureHost`), so of the msh programs only those that
/// host a page are charged for it (1.2 MB: eight pages' records). Every
/// use of it is behind `host_ready`.
var host_mem: [std.mem.alignForward(usize, @sizeOf(webhost.Host), 4096)]u8 align(4096) linksection(usys.reserved) = undefined;
pub const host: *webhost.Host = @ptrCast(&host_mem);
var host_ready = false;
var stage: ?loader.Stage = null;
var staged = false;
var thread_up = false;
/// The serving thread's stack. The broker fetches on this thread, and a
/// TLS handshake alone needs >120 KB of it (kernel/domain.zig sizes the
/// main stacks by the same lesson): at 64 KB the first https page
/// overflowed the array into whatever the linker placed below it — once
/// the GUI epoch's allocator, so the browser died of "unreachable" in a
/// resize with the wrong buffer bounds (2026-09-18). The stack is
/// painted at start so `stackHighWater` can report how much was used.
const thread_stack_size = 512 << 10;
const stack_paint: u8 = 0xa5;
/// Reserved (`usys.reserved`), committed when the thread is made: only a
/// program that hosts a page has it.
var thread_stack: [thread_stack_size]u8 align(4096) linksection(usys.reserved) = undefined;
var thread_stack_once: usys.Once = .{};

/// How deep the serving thread's stack has ever been, in bytes.
pub fn stackHighWater() usize {
    if (!thread_up) return 0;
    var i: usize = 0;
    while (i < thread_stack.len and thread_stack[i] == stack_paint) : (i += 1) {}
    return thread_stack.len - i;
}

pub fn setup(spawner_cap: u64, n: *netcmds.Net, view_chan: u64, buf: [*]u8, assets_view: bool, s: []const ?fscmds.Store, log: u64, fabric: u64) void {
    spawner = spawner_cap;
    fab = fabric;
    net = n;
    view = view_chan;
    view_buf = buf;
    view_is_assets = assets_view;
    stores = s;
    log_h = log;
}

/// Where the pages' `localStorage` persists: a folder of the program's
/// own view, named by the window (`gui { storage }`). Kept here and
/// handed to the host each time it is set up: `Host.reset` starts it
/// over, and until 2026-12-13 it wiped a folder given before the first
/// page, so no page's storage ever reached the disk.
var storage_view: u64 = 0;
var storage_buf: [*]u8 = undefined;
var storage_dir: [128]u8 = undefined;
var storage_dir_len: usize = 0;
pub fn setStorageDir(view_chan: u64, buf: [*]u8, dir: []const u8) void {
    storage_view = view_chan;
    storage_buf = buf;
    storage_dir_len = @min(dir.len, storage_dir.len);
    @memcpy(storage_dir[0..storage_dir_len], dir[0..storage_dir_len]);
    if (host_ready) host.setStorageDir(storage_view, storage_buf, storage_dir[0..storage_dir_len]);
}

/// Whether the broker is up (a page has been hosted): a download is a
/// job of the same broker (`guidownload`).
/// The browser's third-party cookie setting (its page leaves' `cookies`
/// key), for the host's every page; kept until the host is up.
var cookie_policy: @import("webstore.zig").CookiePolicy = .block_third;
pub fn setCookiePolicy(word: []const u8) void {
    const p = @import("webstore.zig").CookiePolicy.parse(word);
    cookie_policy = p;
    if (host_ready) host.setCookiePolicy(p);
}

/// How many cookies the site of the document in a page leaf has (the
/// Site panel's line).
pub fn cookieCount(s: *Slot) usize {
    if (!host_ready) return 0;
    var buf: [2048]u8 = undefined;
    host.lock.acquire();
    const p = host.page(s.page);
    const n = @min(p.doc_len, buf.len);
    @memcpy(buf[0..n], p.doc[0..n]);
    host.lock.release();
    return host.cookieCountFor(buf[0..n]);
}

/// The machine's memory when a page has loaded: free (less what is
/// promised) and promised, for the drills' accounts (DESIGN,
/// "Committed memory").
fn sayMachine() void {
    const S = shared.SysStats;
    var words: [S.head_words + 16]u64 = undefined;
    const r = usys.sysStats(spawner, &words);
    if (r.err != .ok or r.data[0] < S.head_words) return;
    webhost.logf(log_h, "pages: the machine has {d} KB free past {d} KB promised", .{ words[S.free_bytes] / 1024, words[S.promised_bytes] / 1024 });
}

pub fn hostReady() bool {
    return host_ready;
}

/// Whether this program can host pages at all (a spawner and a net view).
pub fn available() bool {
    if (spawner == 0) return false;
    const n = net orelse return false;
    // With a network to fetch over, or with pages of its own to give.
    return n.chan != 0 or webhost.local != null;
}

/// Why a page cannot be hosted, for the app's event: the step of
/// `ensureHost` that refused, named (every one read as "the webpage
/// image is not in the store" until 2026-09-28, when a desktop booted
/// on an old disk showed that message for a stale image).
pub fn unavailableReason() []const u8 {
    if (spawner == 0) return "this program holds no spawner";
    // A program that answers its pages itself (Help) needs no network
    // for them, and a page of its that asks for anything else is
    // refused where the connection would be made.
    if ((net == null or net.?.chan == 0) and webhost.local == null) return "this program holds no network view";
    return host_refusal;
}

var host_refusal: []const u8 = "the page host is not set up";
var refusal_buf: [160]u8 = undefined;

/// Keep the reason (a copy: the loader's may live in a call scope) and
/// log it when it changes, not at every render that asks again.
fn refuse(why: []const u8) bool {
    const n = @min(why.len, refusal_buf.len);
    const changed = !std.mem.eql(u8, host_refusal, why[0..n]);
    @memcpy(refusal_buf[0..n], why[0..n]);
    host_refusal = refusal_buf[0..n];
    if (changed) webhost.logf(log_h, "page host: {s}", .{host_refusal});
    return false;
}

fn ensureHost(it: *mshl.Interp) bool {
    if (!available()) return false;
    if (!host_ready) {
        if (usys.memCommit(&host_mem).err != .ok) return refuse("no memory for the page host (its commit was refused)");
        host.reset(log_h, spawner, net.?);
        host.tiles = true; // the window scrolls without its pages
        if (!host.init()) return refuse("no channel for the pages");
        if (storage_view != 0 and storage_dir_len > 0) host.setStorageDir(storage_view, storage_buf, storage_dir[0..storage_dir_len]);
        host.setCookiePolicy(cookie_policy);
        if (view != 0) _ = host.loadFontsFrom(view, view_buf, if (view_is_assets) "" else "assets/");
        tlscmds.warmRoots(); // before the first page's handshake
        host_ready = true;
    }
    if (stage == null) stage = loader.Stage.init(loader.Stage.default_pages) orelse {
        webhost.logf(log_h, "page host: the program stage was refused ({s})", .{loader.Stage.last_refusal});
        return refuse("no memory for the program stage");
    };
    if (!staged) {
        _ = progload.loadImage(it, "webpage", stores, &stage.?) orelse return refuse(progload.last_refusal);
        staged = true;
    }
    if (!thread_up) {
        thread_stack_once.ensure(&thread_stack) catch return refuse("no memory for the page thread's stack");
        @memset(&thread_stack, stack_paint);
        if (usys.threadCreate(serve, 0, &thread_stack) != .ok) return refuse("no thread for the pages");
        thread_up = true;
    }
    return true;
}

/// The serving thread: every message a page sends, forever; what the
/// app must hear is queued.
fn serve(_: u64) callconv(.c) void {
    while (true) {
        const step = host.step();
        if (thread_stack[0] != stack_paint or thread_stack[64] != stack_paint) {
            // Past the end: whatever lies below the array is corrupt now.
            webhost.logf(log_h, "page thread: stack overflow ({d} KB); exiting", .{thread_stack.len / 1024});
            usys.exit(254);
        }
        switch (step) {
            .idle, .failed => usys.sleepMs(20),
            .event => |e| {
                const p = host.page(e.page);
                // A navigation the broker loaded over http because its
                // https try failed: said before the page's own news of
                // it (its URL, its load), so the app has the reason
                // when the http URL arrives. Never silent.
                var fb_buf: [256]u8 = undefined;
                const fb = host.takeFallback(e.page, &fb_buf);
                if (fb.len > 0) {
                    push(e.page, .fallback, 0, fb);
                    if (slotOfPage(e.page)) |i| webhost.logf(log_h, "page {s}: {s} has no working HTTPS; loaded without it", .{ slots[i].idText(), fb });
                }
                switch (std.enums.fromInt(wire.Event, @intFromEnum(e.kind)) orelse .commit) {
                    .title => {
                        push(e.page, .title, 0, p.titleText());
                        if (slotOfPage(e.page)) |i| webhost.logf(log_h, "page {s}: title \"{s}\"", .{ slots[i].idText(), p.titleText() });
                    },
                    .url => {
                        // The code says how the URL came (`UrlKind` in the
                        // low byte, the page's index in its own entries
                        // above): the app builds its history of them.
                        push(e.page, .url, e.b, p.urlText());
                        const how = std.enums.fromInt(wire.UrlKind, @as(u8, @truncate(e.b))) orelse .document;
                        if (slotOfPage(e.page)) |i| webhost.logf(log_h, "page {s}: url \"{s}\" ({s} {d})", .{ slots[i].idText(), p.urlText(), @tagName(how), e.b >> 8 });
                    },
                    .load => {
                        push(e.page, .load, e.b | (e.a << 32), "");
                        if (slotOfPage(e.page)) |i| webhost.logf(log_h, "page {s}: load {s} {d}", .{ slots[i].idText(), @tagName(std.enums.fromInt(wire.LoadState, e.a) orelse .failed), e.b });
                        if (e.a == @intFromEnum(wire.LoadState.done)) sayMachine();
                    },
                    .hover => push(e.page, .hover, 0, p.hoverText()),
                    .download => {
                        push(e.page, .download, 0, p.noteText());
                        if (slotOfPage(e.page)) |i| webhost.logf(log_h, "page {s}: download {s}", .{ slots[i].idText(), p.noteText() });
                    },
                    .found => {
                        push(e.page, .found, e.a | (e.b << 32), "");
                        if (slotOfPage(e.page)) |i| webhost.logf(log_h, "page {s}: found {d} showing {d}", .{ slots[i].idText(), e.a, e.b });
                    },
                    .selection => {
                        if (slotOfPage(e.page)) |i| {
                            const s = &slots[i];
                            s.sel_len = @min(p.noteText().len, s.sel.len);
                            @memcpy(s.sel[0..s.sel_len], p.noteText()[0..s.sel_len]);
                        }
                        // A field's selection copied or cut with the
                        // keyboard is for the clipboard now (`b` = 1,
                        // kept in the code's high word; `take` sets it
                        // on the GUI thread); a drag's waits for Copy.
                        push(e.page, .selection, e.a | (e.b << 32), p.noteText());
                    },
                    .focus => push(e.page, .focus, e.b, p.noteText()),
                    // The page wants another idle: the next tick sends one
                    // unless input arrives first.
                    .want_idle => if (slotOfPage(e.page)) |i| {
                        slots[i].idle_sent = false;
                        slots[i].last_cmd_ms = 0;
                    },
                    // A frame of a page on screen: the window is woken to
                    // show it now, not at its next tick.
                    .commit => if (slotOfPage(e.page)) |i| if (slots[i].w > 0) if (on_frame) |wake| wake(),
                    else => {},
                }
            },
            .dead => |d| {
                // Never silent: the log and the page's place say why
                // (its last word, the watchdog's, or that it gave none).
                const why = host.endText(d);
                if (slotOfPage(d)) |i| {
                    const s = &slots[i];
                    webhost.logf(log_h, "page {s}: crashed: {s}", .{ s.idText(), why });
                    s.ended_len = @min(why.len, s.ended.len);
                    @memcpy(s.ended[0..s.ended_len], why[0..s.ended_len]);
                }
                push(d, .crashed, 0, why);
            },
            .served, .stale => {},
        }
    }
}

/// Called on the serving thread when a shown page commits a frame: the
/// runtime wakes its own loop with it (`GpuReq.wake_reader`).
pub var on_frame: ?*const fn () void = null;

fn push(page: webhost.PageId, kind: Event.Kind, code: u64, text: []const u8) void {
    const slot = slotOfPage(page) orelse return;
    pushFor(slots[slot].idText(), kind, code, text);
}

pub fn pushFor(id: []const u8, kind: Event.Kind, code: u64, text: []const u8) void {
    ev_lock.acquire();
    defer ev_lock.release();
    if (ev_tail -% ev_head == events.len) return; // full: the newest news is dropped
    events_once.ensure(std.mem.asBytes(&events)) catch return;
    const e = &events[ev_tail % events.len];
    e.* = .{ .kind = kind, .code = code };
    e.id_len = @min(id.len, e.id.len);
    @memcpy(e.id[0..e.id_len], id[0..e.id_len]);
    e.text_len = @min(text.len, e.text.len);
    @memcpy(e.text[0..e.text_len], text[0..e.text_len]);
    ev_tail +%= 1;
}

/// The next queued page event, if any (the GUI loop drains on each tick).
pub fn take() ?Event {
    ev_lock.acquire();
    defer ev_lock.release();
    if (ev_head == ev_tail) return null;
    const e = events[ev_head % events.len];
    ev_head +%= 1;
    // The clipboard client has one buffer and one channel, used from
    // the GUI thread: a selection marked for it is set here, not on the
    // serving thread that queued it.
    if (e.kind == .selection and (e.code >> 32) == 1 and e.text_len > 0) _ = clip.set(e.textOf());
    return e;
}

fn slotOfPage(page: webhost.PageId) ?usize {
    for (slots, 0..) |s, i| if (s.used and s.page == page) return i;
    return null;
}

// ------------------------------------------------------------- the slots

/// Any page alive: the GUI loop ticks while one is.
pub fn live() bool {
    for (slots) |s| if (s.used) return true;
    return false;
}

/// A page whose commit is newer than its last blit.
pub fn dirty() bool {
    for (&slots) |*s| if (slotDirty(s)) return true;
    return false;
}

/// This slot's page, shown, has committed since its last blit.
pub fn slotDirty(s: *const Slot) bool {
    if (!s.used or s.w == 0) return false;
    if (s.moved) return true;
    host.lock.acquire();
    const c = host.page(s.page).commits;
    host.lock.release();
    return c != s.blitted;
}

/// When a page's spawn here was last refused (0: not, or a page has
/// closed since), how long before it is asked again, and what the leaf
/// says meanwhile.
var spawn_refused_at: u64 = 0;
const spawn_retry_ms: u64 = 5000;
const spawn_refused_why = "there is no room for another page: this session's memory account is full (close a tab, or another app)";

pub fn slotById(id: []const u8) ?*Slot {
    for (&slots) |*s| if (s.used and std.mem.eql(u8, s.idText(), id)) return s;
    return null;
}

/// The slot for a leaf id: the one it has, or a fresh page — on this
/// node, or hosted by `node`'s relay over the fabric (a leaf whose
/// node changed gets a fresh page there, reloaded). Null when the id
/// is already in this tree (a duplicate), when no page can be hosted,
/// or when the table is full.
pub fn slotFor(it: *mshl.Interp, id: []const u8, node: u64) ?*Slot {
    if (slotById(id)) |s| {
        if (s.seen) {
            last_refusal = "the same page id twice in one tree";
            return null;
        }
        if (s.node == node) {
            s.seen = true;
            return s;
        }
        webhost.logf(log_h, "page {s}: moving from node {d} to node {d}", .{ s.idText(), s.node, node });
        host.destroy(s.page);
        spawn_refused_at = 0;
        s.* = .{};
    }
    if (!ensureHost(it)) {
        last_refusal = unavailableReason();
        return null;
    }
    for (&slots) |*s| if (!s.used) {
        const page = if (node == 0) local: {
            // A refused spawn is not asked again at once: the tree is
            // built every frame, and a refusal for room (a session
            // whose account two pages fill) was asked fifty times a
            // second, each with the kernel's account dump in the log,
            // until the machine answered nothing else (the Pi,
            // 2026-12-18). It is asked again after a wait, or as soon as
            // a page here is closed.
            if (spawn_refused_at != 0 and usys.nowMs() -% spawn_refused_at < spawn_retry_ms) {
                last_refusal = spawn_refused_why;
                return null;
            }
            break :local host.spawn(stage.?.handle, 0, 0) orelse {
                spawn_refused_at = @max(usys.nowMs(), 1);
                last_refusal = spawn_refused_why;
                return null;
            };
        } else blk: {
            if (fab == 0) {
                last_refusal = "this program holds no fabric";
                return null;
            }
            break :blk host.spawnRemote(fab, node, 0, 0) orelse {
                last_refusal = "the page could not be hosted on that node";
                return null;
            };
        };
        s.* = .{ .used = true, .seen = true, .page = page, .node = node, .id_len = @min(id.len, s.id.len) };
        @memcpy(s.id[0..s.id_len], id[0..s.id_len]);
        if (node != 0) webhost.logf(log_h, "page {s}: hosted on node {d}", .{ s.idText(), node });
        return s;
    };
    last_refusal = "too many pages at once";
    return null;
}

pub fn beginRender() void {
    for (&slots) |*s| s.seen = false;
}

/// Reap the pages whose leaves are gone: `present(id)` says whether the
/// tree about to be painted still names one.
pub fn reap(present: *const fn (id: []const u8) bool) void {
    for (&slots) |*s| if (s.used and !present(s.idText())) {
        host.destroy(s.page);
        spawn_refused_at = 0;
        webhost.logf(log_h, "page {s}: reaped", .{s.idText()});
        s.* = .{};
    };
}

pub fn reapAll() void {
    for (&slots) |*s| if (s.used) {
        host.destroy(s.page);
        spawn_refused_at = 0;
        webhost.logf(log_h, "page {s}: reaped", .{s.idText()});
        s.* = .{};
    };
    if (thread_up) webhost.logf(log_h, "page thread: stack high-water {d} of {d} KB", .{ stackHighWater() / 1024, thread_stack.len / 1024 });
}

/// What a leaf says beyond its URL: the text zoom (percent), the
/// session's appearance, and a find (its text and a nonce that asks
/// for the next match).
pub const Extras = struct {
    zoom: u32 = 100,
    theme: u64 = 0,
    find: []const u8 = "",
    find_nav: i64 = 0,
    /// A step through the document's own entries (-1 Back, 1 Forward),
    /// sent when `step_nav` changes: popstate, no load.
    step: i64 = 0,
    step_nav: i64 = 0,
};

/// The rest of a leaf's word, after `sync`.
pub fn syncExtras(s: *Slot, x: Extras) void {
    if (x.zoom != s.zoom) {
        s.zoom = x.zoom;
        _ = host.send(s.page, .{ .zoom = x.zoom });
    }
    if (x.theme != s.theme) {
        s.theme = x.theme;
        _ = host.send(s.page, .{ .theme = x.theme });
    }
    const changed = !std.mem.eql(u8, s.find[0..s.find_len], x.find) or x.find_nav != s.find_nav;
    if (changed or (!s.find_sent and x.find.len > 0)) {
        s.find_len = @min(x.find.len, s.find.len);
        @memcpy(s.find[0..s.find_len], x.find[0..s.find_len]);
        s.find_nav = x.find_nav;
        s.find_sent = true;
        _ = host.send(s.page, .{ .find = .{ .text = s.find[0..s.find_len], .index = @intCast(@max(0, x.find_nav)) } });
        s.touched(); // a find scrolls to its match: pictures there follow on idle
    }
    if (x.step_nav != s.step_nav) {
        s.step_nav = x.step_nav;
        if (x.step != 0) {
            webhost.logf(log_h, "page {s}: steps {d} through its own history", .{ s.idText(), x.step });
            _ = host.send(s.page, .{ .traverse = x.step });
            s.touched();
        }
    }
}

/// The last selection a page reported, for the clipboard.
pub fn selectionOf(s: *Slot) []const u8 {
    return s.sel[0..s.sel_len];
}

/// What the page domain holds, for a "Site" view: its memory against
/// its budget, in KB, and whether it is alive.
pub const Info = struct { used_kb: u64 = 0, limit_kb: u64 = 0, alive: bool = false, node: u64 = 0, exit: u64 = 0 };

pub fn info(s: *Slot) Info {
    host.lock.acquire();
    defer host.lock.release();
    const p = host.page(s.page);
    if (!p.used or p.dead) return .{ .node = s.node, .exit = s.exit };
    // A remote page's memory is its node's business; it is alive while
    // its relay answers.
    if (p.remote != null) return .{ .alive = true, .node = s.node, .exit = s.exit };
    if (p.ctl == 0) return .{ .exit = s.exit };
    const st = usys.domainStat(p.ctl);
    if (st.err != .ok) return .{ .exit = s.exit };
    return .{ .used_kb = st.data[3] >> 32, .limit_kb = st.data[3] & 0xffff_ffff, .alive = st.data[0] != @intFromEnum(shared.DomainState.dead), .exit = s.exit };
}

/// Bring a page to what its leaf says: the exit its fetches leave
/// through, the viewport (a hidden leaf has none), then the URL and
/// `nav` nonce.
/// `https`: the app's HTTPS mode for the page's navigations (see
/// `webhost.Client.https_mode`); `exact`: the load `nav` commands is
/// the user's explicit `http://` (under `upgrade`, loaded as asked).
pub fn sync(s: *Slot, url: []const u8, nav: i64, w: u32, h: u32, scripts: bool, exit: u64, https: mosslib.web.https_first.Mode, exact: bool) void {
    // A page that ended takes the next load (Reload) in a fresh domain
    // in the same slot: the dead one cannot take a command.
    if (s.ended_len > 0 and nav != s.nav and s.node == 0) if (stage) |st| {
        host.destroy(s.page);
        spawn_refused_at = 0;
        if (host.spawn(st.handle, 0, 0)) |page| {
            webhost.logf(log_h, "page {s}: a fresh page domain after the last one stopped", .{s.idText()});
            const keep = s.*;
            s.* = .{ .used = true, .seen = keep.seen, .page = page, .id_len = keep.id_len, .x = keep.x, .y = keep.y, .sy = keep.sy };
            @memcpy(s.id[0..s.id_len], keep.id[0..keep.id_len]);
        }
    };
    // The exit goes before the load that fetches through it. A dial
    // that fails leaves the page fetching from here, and says so.
    if (s.exit != exit) {
        if (exit != 0 and fab == 0) {
            webhost.logf(log_h, "page {s}: no fabric to fetch through node {d}", .{ s.idText(), exit });
        } else if (host.setExit(s.page, fab, exit)) {
            webhost.logf(log_h, "page {s}: fetching through node {d}", .{ s.idText(), exit });
        } else webhost.logf(log_h, "page {s}: could not fetch through node {d}", .{ s.idText(), exit });
        s.exit = exit;
    }
    // Scripts on or off goes before the load it applies to.
    if (s.scripts != scripts) {
        s.scripts = scripts;
        _ = host.send(s.page, .{ .scripts = scripts });
    }
    if (s.https != https) {
        s.https = https;
        host.setHttpsMode(s.page, https);
    }
    if (s.w != w or s.h != h) {
        if (host.resize(s.page, w, h)) {
            s.w = w;
            s.h = h;
            s.blitted = 0;
        }
    }
    // The `nav` nonce is the load command; the URL is where it goes. A
    // leaf whose URL changed and whose `nav` did not is the app taking
    // in a URL the page reported (a redirect's final one, a clicked
    // link's, a script's `pushState` or `history.back()`): the page's
    // own, never a reason to load. The URL alone once decided, matched
    // against the one URL the page reports now — but the app takes one
    // page event a tick, so a leaf lags the page by every report not yet
    // taken: a redirect then a link loaded the old page again
    // (wikipedia.org → English, 2026-09-24, patched by matching the
    // latest report), and a script's pushState then back reported two
    // URLs inside one render, the leaf reached the first after the page
    // had left it, and each load ran the script again, for ever (app.html,
    // 2026-12-13: 550 loads a minute). Every app that drives a page —
    // the browser, Help — bumps `nav` for each load it means.
    const first = !s.loaded_once;
    if (url.len > 0 and (nav != s.nav or first)) {
        s.url_len = @min(url.len, s.url.len);
        @memcpy(s.url[0..s.url_len], url[0..s.url_len]);
        webhost.logf(log_h, "page {s}: the leaf loads (nav {d}>{d} first={} url {d} bytes) {s}", .{ s.idText(), s.nav, nav, first, url.len, s.urlText() });
        s.nav = nav;
        s.loaded_once = true;
        host.setExactNext(s.page, exact);
        _ = host.send(s.page, .{ .load = s.urlText() });
        s.touched();
    } else if (!std.mem.eql(u8, s.urlText(), url)) {
        s.url_len = @min(url.len, s.url.len);
        @memcpy(s.url[0..s.url_len], url[0..s.url_len]);
    }
}

/// Hand the page's pixels to the runtime row by row (it knows its
/// surface and clip); false when the page has painted nothing yet, so
/// the runtime shows its own background instead of a black buffer.
/// Why the slot's page ended, while it is dead: the window shows it in
/// the page's place rather than the page's last frame.
pub fn endedText(s: *const Slot) ?[]const u8 {
    if (s.ended_len == 0) return null;
    return s.ended[0..s.ended_len];
}

pub fn blit(s: *Slot, ctx: *anyopaque, row: *const fn (ctx: *anyopaque, index: usize, src: []const u32) void) bool {
    if (s.w == 0 or s.h == 0) return false;
    if (s.ended_len > 0) return false;
    const t0 = usys.cycles();
    host.lock.acquire();
    lock_wait +%= usys.cycles() -| t0;
    const p = host.page(s.page);
    if (p.commits == 0) {
        host.lock.release();
        return false;
    }
    const px = p.pixels();
    if (px.len < @as(usize, s.w) * s.h) {
        host.lock.release();
        return false;
    }
    // Where the window shows the page: its own frame's offset, or ahead
    // of it by the scrolls the page has not taken (`shownY`); rows past
    // what the tile holds are the page's ground.
    const t_move = usys.cycles();
    var d: i64 = if (p.over > 0) @as(i64, @intFromFloat(@round(shownY(s, p)))) - @as(i64, @intCast(p.tile.y)) else 0;
    // Pinned content: composed and held still when the page painted its
    // layers for this frame; the frame where it is while they are owed or
    // when pinned content covers the view; moved with everything when
    // the page could not hold it apart.
    if (d != 0 and (p.layer_state == .stale or p.layer_state == .still)) {
        s.as.held += 1;
        d = 0;
    }
    if (d != 0) {
        // Where the tile holds none of what the window wants, the page's
        // latest frame is shown as it is, never the ground over the
        // whole leaf (a state to say, not to sit in).
        const lo: i64 = -@as(i64, p.tile.above);
        const hi: i64 = @as(i64, s.h) + @as(i64, p.tile.below);
        const good = @max(0, @min(hi, @as(i64, s.h) + d) - @max(lo, d));
        const ground_rows: u64 = @intCast(@as(i64, s.h) - good);
        s.as.moved_frames += 1;
        if (ground_rows > 0) s.as.ground_frames += 1;
        // Rows of ground shown (with layers composed or not); none when the
        // page's frame is shown as it is.
        if (good > 0) s.as.ground_px += ground_rows * s.w;
        if (ground_rows > 0) sayGround(s, p, d, ground_rows);
        if (good == 0) d = 0;
    }
    if (d == 0) {
        for (0..s.h) |index| row(ctx, index, px[index * s.w .. index * s.w + s.w]);
    } else if (p.layer_state == .valid and s.w <= max_compose_w and composeLayers(s, p, d, ctx, row)) {
        s.as.composed += 1;
    } else {
        const tile = p.tilePixels();
        const over: i64 = p.over;
        const hh: i64 = s.h;
        const lo: i64 = -@as(i64, p.tile.above);
        const hi: i64 = hh + @as(i64, p.tile.below);
        const ground = groundRow(p.tile.ground, s.w);
        for (0..s.h) |index| {
            const r = @as(i64, @intCast(index)) + d;
            if (r >= lo and r < hi) {
                const at: usize = @intCast((over + r) * @as(i64, s.w));
                row(ctx, index, tile[at .. at + s.w]);
            } else {
                row(ctx, index, ground);
            }
        }
    }
    if (s.moved) {
        const us = (usys.cycles() -| t_move) / @max(usys.cycleHz() / 1_000_000, 1);
        s.as.moves += 1;
        s.as.move_us += us;
        s.as.worst_move_us = @max(s.as.worst_move_us, us);
        s.moved = false;
    }
    const fresh = s.blitted != p.commits;
    s.blitted = p.commits;
    const work = p.commit_work_us;
    const at = p.commit_at;
    host.lock.release();
    // Under `debug` (`debug=gfx` names every window): a new frame of the
    // page's, what it cost the page, how long it waited for this render
    // and what the copy into the window cost.
    if (fresh and usys.debugOn()) {
        const hz = @max(usys.cycleHz() / 1_000_000, 1);
        webhost.logf(log_h, "page {s}: frame {d}x{d}: page {d} us, waited {d} us, blit {d} us", .{ s.idText(), s.w, s.h, work, (t0 -| at) / hz, (usys.cycles() - t0) / hz });
    }
    return true;
}

/// Cycles the window's thread waited for the host's lock to blit a
/// page, since the last `takeLockWait` (for the `gui: action` line).
var lock_wait: u64 = 0;

pub fn takeLockWait() u64 {
    const w = lock_wait;
    lock_wait = 0;
    return w;
}

/// Why the last `slotFor` gave nothing (for the app's event).
pub var last_refusal: []const u8 = "";

pub fn pointer(s: *Slot, kind: wire.PointerKind, x: u32, y: u32) void {
    _ = host.send(s.page, .{ .pointer = .{ .kind = kind, .x = x, .y = y } });
    s.touched();
}

/// A wheel notch (or a key's scroll) over the page, at leaf point
/// (`x`, `y`): when the page keeps a tile and the point is not over one
/// of its scroll containers, the window moves what it shows at once —
/// smoothly, over `smooth_ms` — and tells the page, which paints the new
/// place when it can (an asynchronous scroll: the page may be in a
/// script for seconds). A page with a wheel listener that may cancel is
/// asked first, for `wheel_ask_ms`; a wheel over a scroll container is
/// the page's alone. The page learns only the scroll, as before.
pub fn scroll(s: *Slot, dy: i64, x: u32, y: u32) void {
    s.touched();
    host.lock.acquire();
    const p = host.page(s.page);
    const can = p.over > 0 and p.remote == null and p.commits > 0 and s.ended_len == 0;
    var over_scroller = false;
    if (can) {
        const view_y: i64 = @intFromFloat(@round(shownY(s, p)));
        for (p.scrollers[0..p.n_scrollers]) |sc| {
            const top: i64 = if (sc.fixed) @intCast(sc.y) else @as(i64, @intCast(sc.y)) - view_y;
            if (x >= sc.x and x < sc.x + sc.w and @as(i64, y) >= top and @as(i64, y) < top + @as(i64, sc.h)) over_scroller = true;
        }
        over_scroller = over_scroller or p.scrollers_cut;
    }
    const ask = p.wheel_cancels;
    host.lock.release();
    if (!can or over_scroller) {
        if (can) s.as.to_page += 1;
        _ = host.send(s.page, .{ .scroll = dy });
        return;
    }
    s.as.steps += 1;
    s.as.px += @abs(dy);
    if (ask) {
        // The page may cancel it: asked, and shown only when it answers
        // (its frame) or the wait runs out (`tick`).
        s.as.asked += 1;
        _ = host.sendScroll(s.page, dy, false);
        host.lock.acquire();
        s.ask_serial = p.scroll_serial;
        host.lock.release();
        s.ask_until = usys.nowMs() + wheel_ask_ms;
        return;
    }
    _ = host.sendScroll(s.page, dy, true);
    s.wheel_moved = true;
    s.moved = true;
}

/// Where the window shows slot `s`'s page now (document pixels): the
/// page's own offset plus the scrolls it has not taken, clamped to the
/// document, eased toward that when a wheel moved it. Holding the lock.
fn shownY(s: *Slot, p: *const webhost.Page) f64 {
    const max: f64 = @floatFromInt(p.extent -| s.h);
    const target = std.math.clamp(@as(f64, @floatFromInt(p.tile.y)) + @as(f64, @floatFromInt(p.shownAhead())), 0, @max(0, max));
    const now = usys.nowMs();
    const cur = s.shown_y orelse target;
    if (target != s.anim_to) {
        if (s.wheel_moved) {
            // A notch: from where it shows to the new end, eased.
            s.anim_from = cur;
            s.anim_t0 = now;
            s.animating = true;
        } else {
            // The page moved itself (a script, a find, a load): at once.
            s.animating = false;
        }
        s.anim_to = target;
        s.wheel_moved = false;
    }
    var y = target;
    if (s.animating) {
        const t = @as(f64, @floatFromInt(now -| s.anim_t0)) / @as(f64, @floatFromInt(smooth_ms));
        if (t >= 1) {
            s.animating = false;
        } else {
            const e = 1 - (1 - t) * (1 - t) * (1 - t); // ease-out cubic
            y = s.anim_from + (target - s.anim_from) * e;
        }
    }
    s.shown_y = y;
    return y;
}

/// The window shows ground for some of the leaf's rows: the state that
/// names why, once a second at most.
fn sayGround(s: *Slot, p: *const webhost.Page, d: i64, rows: u64) void {
    const now = usys.nowMs();
    if (now -| s.ground_said_ms < 1000) return;
    s.ground_said_ms = now;
    const want: i64 = @as(i64, @intCast(p.tile.y)) + d;
    webhost.logf(log_h, "page {s}: showing ground for {d} of {d} rows: tile at {d}+{d} good rows (above {d}, below {d}), view wants {d}..{d}, page serial {d}, window serial {d}, buffer {d} of 2, size {d}x{d}{s}", .{ s.idText(), rows, s.h, p.tile.y, p.tile.above + p.tile.below, p.tile.above, p.tile.below, want, want + s.h, p.tile.serial, p.scroll_serial, p.front, s.w, s.h, if (rows >= s.h) "; the page's latest frame is shown instead" else "" });
}

/// Why the slot's page has no buffer to show (null: it has one), said
/// in the log once and in the leaf (`guicmds`).
pub fn bufferWhy(s: *Slot) ?[]const u8 {
    host.lock.acquire();
    defer host.lock.release();
    const why = host.bufferWhy(s.page);
    if (why.len == 0) {
        s.buf_said = false;
        return null;
    }
    s.buf_why_len = @min(why.len, s.buf_why.len);
    @memcpy(s.buf_why[0..s.buf_why_len], why[0..s.buf_why_len]);
    if (!s.buf_said) {
        s.buf_said = true;
        webhost.logf(log_h, "page {s}: {s}; the page cannot be shown", .{ s.idText(), why });
    }
    return s.buf_why[0..s.buf_why_len];
}

/// A page whose shown place is easing toward its end: the window ticks
/// at a frame's rate and blits it each tick.
pub fn animating() bool {
    for (&slots) |*s| if (s.used and s.animating) return true;
    return false;
}

/// The widest view the window composes with pinned layers (the widest
/// display); the row and the strips' places are on the stack.
const max_compose_w = 1920;
/// What a layer set that needs no atlas (opaque boxes held in place)
/// composes from: nothing is read of it.
var no_atlas: [1]u32 = .{0};

/// The moved frame composed (`web.scroll.Compose`): the tile, what is
/// under the pinned boxes where the frame's rows hold them, the layers
/// over them where they stand. False when the layers do not fit the
/// atlas as the page packed them (then everything moves). Holding the lock.
fn composeLayers(s: *Slot, p: *const webhost.Page, d: i64, ctx: *anyopaque, row: *const fn (ctx: *anyopaque, index: usize, src: []const u32) void) bool {
    var origins: [mosslib.web.scroll.max_strips][2]u32 = undefined;
    const ls = p.layers[0..p.n_layers];
    const n = mosslib.web.scroll.pack(ls, s.w, p.lay_rows, &origins) orelse return false;
    var buf: [max_compose_w]u32 = undefined;
    const comp: mosslib.web.scroll.Compose = .{
        .tile = p.tilePixels().ptr,
        .w = s.w,
        .h = s.h,
        .m = p.over,
        .above = p.tile.above,
        .below = p.tile.below,
        .ground = p.tile.ground,
        .s0 = @floatFromInt(p.tile.y),
        .S = @floatFromInt(@as(i64, @intCast(p.tile.y)) + d),
        .layers = ls,
        .atlas = if (p.lay_n > 0) p.atlas() else mosslib.web.scroll.Atlas.single(&no_atlas, s.w, 0),
        .origins = origins[0..n],
    };
    for (0..s.h) |index| {
        comp.row(index, &buf);
        row(ctx, index, buf[0..s.w]);
    }
    return true;
}

/// A row of the page's ground, `w` wide.
var ground_buf: [4096]u32 = undefined;
var ground_colour: ?u32 = null;
fn groundRow(colour: u32, w: u32) []const u32 {
    if (ground_colour == null or ground_colour.? != colour) {
        @memset(&ground_buf, colour);
        ground_colour = colour;
    }
    return ground_buf[0..@min(w, ground_buf.len)];
}

/// A key that scrolls the document (Space, Page Up/Down, the arrows,
/// Home, End), for an asynchronous scroll when nothing in the page would
/// take it: no element focused and no key listener. Its distance, or
/// null (the page takes the key).
fn keyScroll(s: *Slot, ch: u8) ?i64 {
    const kb = shared.keyboard;
    host.lock.acquire();
    defer host.lock.release();
    const p = host.page(s.page);
    if (p.over == 0 or p.remote != null or p.keys_listened or p.focus_kind_len > 0) return null;
    const h: i64 = s.h;
    const view_at: i64 = @intFromFloat(@round(s.shown_y orelse @as(f64, @floatFromInt(p.tile.y))));
    return switch (ch) {
        kb.up => -40,
        kb.down => 40,
        0x1e => -@divTrunc(h * 9, 10),
        0x1f, ' ' => @divTrunc(h * 9, 10),
        kb.home => -view_at,
        kb.end => @as(i64, @intCast(p.extent)) - view_at,
        else => null,
    };
}

/// A key for the page: its legacy byte, the character it types, and the
/// whole key event word (0 when the window has none); a word alone (`ch`
/// and `cp` 0) is a key that types nothing: a release, a modifier.
pub fn key(s: *Slot, ch: u8, cp: u21, word: u64) void {
    // A key that only scrolls the document takes the wheel's way (its
    // release, a word alone, goes to no one: nothing listens).
    if (ch != 0 or cp == 0) if (keyScroll(s, ch)) |dy| {
        if (dy != 0) scroll(s, dy, 0, 0);
        return;
    };
    _ = host.send(s.page, .{ .key = .{ .code = ch, .ch = cp, .word = word } });
    s.touched();
}

/// Paste into the page's focused field: the clipboard's text goes over
/// the wire (the page holds no clipboard of its own).
pub fn paste(s: *Slot, text: []const u8) void {
    _ = host.send(s.page, .{ .paste = text });
    s.touched();
}

/// How long the input must be quiet before a page is told so.
const idle_after_ms: u64 = 250;

/// Every tick: a page whose input has been quiet for a while is told
/// `idle`, once — its cue for the work that must not slow a scroll
/// (fetching the pictures that came into view).
/// A page silent this long on a command is stopped (`Host.watchdog`).
const page_silence_limit_ms: u64 = 30_000;

pub fn tick() void {
    if (!host_ready) return; // no page yet (and the host not committed)
    host.tickWakes(); // the pages' timers: the host keeps the clock
    host.watchdog(page_silence_limit_ms);
    const now = usys.nowMs();
    for (&slots) |*s| {
        if (!s.used) continue;
        // A wheel the page was asked about: answered (its serial taken),
        // or shown now that the wait ran out — said, never silent.
        if (s.ask_serial != 0) {
            host.lock.acquire();
            const p = host.page(s.page);
            var waiting = false;
            for (p.pend[0..p.n_pend]) |e| if (e.serial == s.ask_serial) {
                waiting = true;
            };
            host.lock.release();
            if (!waiting) {
                s.ask_serial = 0;
            } else if (now >= s.ask_until) {
                host.showScroll(s.page, s.ask_serial);
                webhost.logf(log_h, "page {s}: its wheel listener did not answer in {d} ms; scrolled without it", .{ s.idText(), wheel_ask_ms });
                s.as.timed_out += 1;
                s.ask_serial = 0;
                s.wheel_moved = true;
                s.moved = true;
            }
        }
        if (s.animating) s.moved = true;
        // The gesture's line, once the input is quiet and the page has
        // taken every scroll the window showed (or long after).
        if (s.as.steps + s.as.to_page > 0 and now - s.last_cmd_ms >= idle_after_ms) {
            host.lock.acquire();
            const left = host.page(s.page).n_pend;
            host.lock.release();
            if (left == 0 or now - s.last_cmd_ms >= page_silence_limit_ms) sayAsync(s);
        }
        if (s.idle_sent) continue;
        if (now - s.last_cmd_ms < idle_after_ms) continue;
        s.idle_sent = true;
        _ = host.send(s.page, .idle);
    }
}

/// The gesture's line: what the window did without the page.
fn sayAsync(s: *Slot) void {
    const a = s.as;
    s.as = .{};
    if (a.steps == 0 and a.to_page == 0) return;
    host.lock.acquire();
    const p = host.page(s.page);
    const c = .{ p.catch_n, p.catch_sum, p.catch_worst };
    p.catch_n = 0;
    p.catch_sum = 0;
    p.catch_worst = 0;
    host.lock.release();
    webhost.logf(log_h, "page {s}: the window scrolled {d} px in {d} steps without the page: the tile moved in {d} us a step (worst {d}); the page caught up {d} ms later (worst {d}, {d} steps)", .{ s.idText(), a.px, a.steps, if (a.moves > 0) a.move_us / a.moves else 0, a.worst_move_us, if (c[0] > 0) c[1] / c[0] else 0, c[2], c[0] });
    webhost.logf(log_h, "page {s}: that scroll's window frames: {d} composed with pinned layers held, {d} held where the page had them; {d} of {d} moved frames showed ground, {d} px; {d} asked of a wheel listener ({d} not answered); {d} over a scroller, left to the page", .{ s.idText(), a.composed, a.held, a.ground_frames, a.moved_frames, a.ground_px, a.asked, a.timed_out, a.to_page });
}

/// A page's own state for the app: the state the broker last reported.
pub fn loadState(s: *Slot) wire.LoadState {
    host.lock.acquire();
    defer host.lock.release();
    return host.page(s.page).load_state;
}
