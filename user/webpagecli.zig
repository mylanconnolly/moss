//! The page-domain drill's client: a native host that spawns page
//! domains and drives them the way a window would. It loads the
//! fixture's front page through its own broker and checks the page
//! painted it (the heading's colour is in the pixels), finds the link
//! by sweeping the pointer down the page until the page reports a
//! hover, clicks it and sees the second page's commit land with its
//! title and URL, asks for the document and reads it back; then it
//! spawns a second page and sends it after a resource larger than a
//! page's arena, and sees that page die of it while the first page
//! still scrolls; then it tears everything down and exits clean, which
//! the kernel's leak bar checks.
const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const netcmds = @import("netcmds.zig");
const tlscmds = @import("tlscmds.zig");
const loader = @import("loader.zig");
const webhost = @import("webhost.zig");
const wire = shared.web;
const mosslib = @import("mosslib");

comptime {
    asm (usys.imageHeaderStack("webpagecli", 128));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(msg: []const u8, _: ?usize) noreturn {
    webhost.warnf(glog, "webpagecli: panic: {s}", .{msg});
    usys.exit(255);
}

var glog: u64 = 0;
var net: netcmds.Net = undefined;
var host: webhost.Host = undefined;
var stage: loader.Stage = undefined;

const front = "http://www.moss.test:8080/";
const boom = "http://www.moss.test:8080/boom";
const heading: u32 = 0x336699; // index.html's h1 colour

fn fail(comptime why: []const u8, code: u64) noreturn {
    _ = usys.warn(glog, "webpagecli: FAIL: " ++ why);
    usys.exit(code);
}

fn demand(ok: bool, comptime why: []const u8, code: u64) void {
    if (!ok) fail(why, code);
}

/// Serve the host until `page` reports a load's end, or dies. Up to
/// `steps` messages: a page that never finishes fails the drill.
const Outcome = enum { done, failed, dead };

fn waitLoad(id: webhost.PageId, steps: usize) Outcome {
    var n: usize = 0;
    while (n < steps) : (n += 1) {
        switch (host.step()) {
            .event => |e| if (e.page == id and e.kind == .load) {
                const st = std.enums.fromInt(wire.LoadState, e.a) orelse .failed;
                if (st == .done) return .done;
                if (st == .failed) return .failed;
            },
            .dead => |d| if (d == id) return .dead,
            .failed => |err| {
                webhost.warnf(glog, "webpagecli: channel failed: {s}", .{@tagName(err)});
                fail("the host channel failed", 20);
            },
            .idle => return .dead,
            else => {},
        }
    }
    fail("a load never ended", 21);
}

/// Load, retrying while the fixture server is still coming up (the
/// broker refuses with `connect` or `resolve`).
fn loadPage(id: webhost.PageId, url: []const u8) void {
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) {
        demand(host.send(id, .{ .load = url }), "send load", 22);
        switch (waitLoad(id, 4000)) {
            .done => return,
            .dead => fail("the page died loading", 23),
            .failed => {
                const p = host.page(id);
                const code = std.enums.fromInt(wire.RefuseCode, p.load_code);
                if (code == null or (code.? != .connect and code.? != .resolve)) {
                    webhost.warnf(glog, "webpagecli: load failed with code {d}", .{p.load_code});
                    fail("the load failed", 24);
                }
                usys.sleepMs(500);
            },
        }
    }
    fail("the fixture never answered", 25);
}

/// One message served, or — the page parked with nothing queued — its
/// timer's tick sent when it is due (a page whose only work is its
/// timers or a frame owed waits on a wake: the window's thread ticks it
/// in the browser; nothing else here does).
fn stepTicking(id: webhost.PageId, code: u32) void {
    const p = host.page(id);
    if (p.parked != null and p.qlen == 0) {
        if (host.wakeDelay(id)) |d| {
            if (d > 0) usys.sleepMs(@min(d, 30));
            host.tickWakes();
        } else usys.sleepMs(5);
        if (host.page(id).parked != null and host.page(id).qlen == 0) return;
    }
    switch (host.step()) {
        .dead => fail("the page died", code),
        .failed, .idle => fail("the host stopped", code + 1),
        else => {},
    }
}

/// Serve what the page says after a command until it asks for the next.
fn serveUntilParked(id: webhost.PageId) void {
    var n: usize = 0;
    while (n < 400) : (n += 1) {
        switch (host.step()) {
            .dead => fail("the page died", 72),
            .failed, .idle => fail("the host stopped", 73),
            .served => if (host.page(id).parked != null) return,
            else => {},
        }
    }
    fail("the page never parked again", 74);
}

/// Serve until `page` reports event `kind`.
fn waitEvent(id: webhost.PageId, kind: wire.Event, steps: usize) void {
    var n: usize = 0;
    while (n < steps) : (n += 1) {
        switch (host.step()) {
            .event => |e| if (e.page == id and e.kind == kind) return,
            .dead => |d| if (d == id) fail("the page died", 26),
            .failed, .idle => fail("the host stopped", 27),
            else => {},
        }
    }
    fail("an event never came", 28);
}

/// Serve the page (its timers ticked) until its title starts with
/// `prefix`, at most 60 s.
fn waitTitle(id: webhost.PageId, comptime prefix: []const u8, code: u32) void {
    const t0 = usys.nowMs();
    while (usys.nowMs() - t0 < 60_000) {
        if (std.mem.startsWith(u8, host.page(id).titleText(), prefix)) return;
        stepTicking(id, code + 100);
    }
    webhost.warnf(glog, "webpagecli: the title is \"{s}\", waiting for \"{s}\"", .{ host.page(id).titleText(), prefix });
    fail("the title never came", code);
}

/// Scroll a page that overflows its strip, and see the repaint land.
fn scrollAndCommit(id: webhost.PageId, dy: i64) void {
    const before = host.page(id).commits;
    demand(host.send(id, .{ .scroll = dy }), "send scroll", 54);
    waitEvent(id, .commit, 100);
    demand(host.page(id).commits == before + 1, "no commit after the scroll", 55);
}

fn countColour(id: webhost.PageId, colour: u32) usize {
    var n: usize = 0;
    for (host.page(id).pixels()) |w| if (w & 0xffffff == colour) {
        n += 1;
    };
    return n;
}

/// Pixels of a colour inside a viewport rect (x, y, w, h).
fn countColourIn(id: webhost.PageId, colour: u32, r: [4]u64) usize {
    const p = host.page(id);
    const px = p.pixels();
    var n: usize = 0;
    var y = r[1];
    while (y < r[1] + r[3] and y < p.h) : (y += 1) {
        var x = r[0];
        while (x < r[0] + r[2] and x < p.w) : (x += 1) if (px[y * p.w + x] & 0xffffff == colour) {
            n += 1;
        };
    }
    return n;
}

/// Serve until the page reports focus on the control named `name`;
/// its viewport rect.
fn waitFocus(id: webhost.PageId, name: []const u8) [4]u64 {
    var n: usize = 0;
    while (n < 400) : (n += 1) {
        switch (host.step()) {
            .event => |e| if (e.page == id and e.kind == .focus and std.mem.eql(u8, host.page(id).noteText(), name)) return wire.unpackRect(e.b),
            .dead => |d| if (d == id) fail("the page died", 76),
            .failed, .idle => fail("the host stopped", 77),
            else => {},
        }
    }
    fail("the focus never landed", 78);
}

/// One key, taken by the page before the next.
fn pressKey(id: webhost.PageId, ch: u8) void {
    demand(host.send(id, .{ .key = .{ .code = ch, .ch = ch } }), "send key", 79);
    serveUntilParked(id);
}

fn typeKeys(id: webhost.PageId, text: []const u8) void {
    for (text) |ch| pressKey(id, ch);
}

/// The portal fixture's chevron colour, and the most of it a frame may
/// hold: the chevron is 14x8 and turns (a scale or a garbage transform
/// would multiply it).
const chev_orange: u32 = 0xff7700;
const chev_most: usize = 300;

/// Run the page's frames for `ms`, checking each for the chevron.
fn watchChevron(id: webhost.PageId, ms: u64, comptime what: []const u8) void {
    const pd = host.page(id);
    const t0 = usys.nowMs();
    while (usys.nowMs() - t0 < ms) {
        const n = countColour(id, chev_orange);
        if (n > chev_most) {
            webhost.warnf(glog, "webpagecli: portal: {d} chevron pixels in a frame " ++ what, .{n});
            fail("the portal's chevron was drawn larger than itself", 188);
        }
        host.tickWakes();
        if (pd.parked == null) serveUntilParked(id);
        usys.sleepMs(10);
    }
}

/// The pointer over the globe's links `from` to `to`, a frame check
/// after each.
/// `still`: nothing is animating, and a hover must start nothing (the
/// chevron's transform did not change) — the board's giant chevron was
/// a transition a hover started from a stale copy of it.
fn hoverGlobe(id: webhost.PageId, from: usize, to: usize, comptime what: []const u8, still: bool) void {
    var i = from;
    while (i < to) : (i += 1) {
        const x: u32 = @intCast(300 + 70 * i + 35);
        demand(host.send(id, .{ .pointer = .{ .kind = .move, .x = x, .y = 23 } }), "send move", 193);
        serveUntilParked(id);
        if (still and host.wakeDelay(id) != null) fail("a hover over the globe started an animation (" ++ what ++ ")", 197);
        watchChevron(id, 120, what);
    }
}

/// Serve the page's frames until it wants none, at most `ms`.
fn settleFrames(id: webhost.PageId, ms: u64) void {
    const pd = host.page(id);
    const t0 = usys.nowMs();
    while (usys.nowMs() - t0 < ms and host.wakeDelay(id) != null) {
        if (host.wakeDelay(id)) |w| if (w > 0) usys.sleepMs(@min(w, 30));
        host.tickWakes();
        if (pd.parked == null) serveUntilParked(id);
    }
}

/// Whether the frame shown is what a whole paint of the same layout
/// shows: an empty find paints the viewport whole.
var shown_copy: [1000 * 600]u32 = undefined;
fn sameAsWhole(id: webhost.PageId) bool {
    const px = host.page(id).pixels();
    const n = @min(px.len, shown_copy.len);
    @memcpy(shown_copy[0..n], px[0..n]);
    demand(host.send(id, .{ .find = .{ .text = "", .index = 0 } }), "send find", 194);
    waitEvent(id, .found, 200);
    serveUntilParked(id);
    const now = host.page(id).pixels();
    var differ: usize = 0;
    for (shown_copy[0..n], now[0..n]) |a, b| if (a != b) {
        differ += 1;
    };
    if (differ > 0) webhost.warnf(glog, "webpagecli: portal: {d} pixels differ from a whole paint", .{differ});
    return differ == 0;
}

/// A click at a viewport point.
fn click(id: webhost.PageId, x: u64, y: u64) void {
    demand(host.send(id, .{ .pointer = .{ .kind = .down, .x = @intCast(x), .y = @intCast(y) } }), "send down", 80);
    serveUntilParked(id);
    demand(host.send(id, .{ .pointer = .{ .kind = .up, .x = @intCast(x), .y = @intCast(y) } }), "send up", 81);
    serveUntilParked(id);
}

/// Whether the focused field's value is `expect`.
fn fieldIs(id: webhost.PageId, comptime expect: []const u8) bool {
    // The field's own value: since 2026-12-17 typing no longer writes
    // the `value` attribute, which stays the field's default.
    demand(host.send(id, .{ .dump = .{ .what = .field } }), "send dump", 82);
    waitEvent(id, .dumped, 100);
    return std.mem.eql(u8, host.page(id).dumped(), expect);
}

fn endsWith(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

export fn umain(log_h: u64, chan_h: u64, _: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    demand(setup.has(.net) and setup.has(.view), "the unit lacks a network view or a filesystem view", 160);
    const view = setup.cap(.view);
    const view_buf: [*]u8 = @ptrFromInt(fsc.attachBuf(view).va);
    // The spawner is slot 2 (log, channel, then the grants in order).
    const slot2: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });
    demand((usys.capKind(slot2) orelse .none) == .spawner, "no spawner", 161);
    stage = loader.Stage.init(loader.Stage.default_pages) orelse fail("no stage", 162);
    if (!stage.load(blob_va, blob_len, .webpage)) {
        webhost.warnf(glog, "webpagecli: webpage image: {s}", .{loader.Stage.last_refusal});
        fail("the page image did not stage", 163);
    }
    net = netcmds.Net.init(setup.cap(.net));
    tlscmds.setRootsView(view, view_buf);
    host.reset(glog, slot2, &net);
    demand(host.init(), "no channel", 164);
    if (host.loadFonts(view, view_buf)) _ = usys.warn(glog, "webpagecli: fonts packed for the pages") else _ = usys.log(glog, "webpagecli: no fonts; pages lay out with cells");

    // 1. A page loads the front page and paints it. The viewport is a
    // short strip, so the page overflows it and scrolling is real.
    const a = host.spawn(stage.handle, 640, 100) orelse fail("spawn refused", 165);
    loadPage(a, front);
    const pa = host.page(a);
    demand(std.mem.eql(u8, pa.titleText(), "moss fixture: home"), "front page title", 30);
    demand(std.mem.eql(u8, pa.urlText(), front), "front page url", 31);
    demand(pa.commits >= 1, "no commit after load", 32);
    const painted = countColour(a, heading);
    webhost.logf(glog, "webpagecli: front page painted, {d} heading pixels, extent {d}", .{ painted, pa.extent });
    demand(painted > 20, "the heading was not painted in its colour", 33);
    demand(countColour(a, 0xffffff) > 640 * 100 / 2, "the page background is not white", 34);
    demand(pa.extent > 100, "the front page does not overflow the strip", 29);

    // 2. Scroll the strip down the page (a commit follows), then find the
    // link by hovering down the strip, and click it.
    scrollAndCommit(a, 100);
    // The scroll is over when the input goes quiet: until the `idle` a
    // pointer move only says where the pointer is (a hover in the
    // middle of a scroll restyled the page and redrew the app's window).
    demand(host.send(a, .idle), "send idle", 181);
    var settle: usize = 0;
    while (settle < 100) : (settle += 1) {
        switch (host.step()) {
            .dead => fail("the page died on idle", 182),
            .failed, .idle => fail("the host stopped", 37),
            .served => if (pa.parked != null) break,
            .event, .stale => {},
        }
    }
    var link_y: ?u32 = null;
    var y: u32 = 0;
    while (y < 100 and link_y == null) : (y += 3) {
        demand(host.send(a, .{ .pointer = .{ .kind = .move, .x = 60, .y = y } }), "send move", 35);
        // The page answers a move with a hover only when the link under
        // the pointer changed; serve until it asks for the next command.
        var n: usize = 0;
        while (n < 100) : (n += 1) {
            switch (host.step()) {
                .event => |e| if (e.page == a and e.kind == .hover) {
                    if (endsWith(pa.hoverText(), "/about.html")) link_y = y;
                },
                .dead => fail("the page died hovering", 36),
                .failed, .idle => fail("the host stopped", 37),
                .served => if (pa.parked != null) break,
                .stale => {},
            }
        }
    }
    const ly = link_y orelse fail("no link found by hovering", 38);
    webhost.logf(glog, "webpagecli: link at y={d}", .{ly});
    demand(host.send(a, .{ .pointer = .{ .kind = .down, .x = 60, .y = ly } }), "send down", 39);
    demand(host.send(a, .{ .pointer = .{ .kind = .up, .x = 60, .y = ly } }), "send up", 40);
    demand(waitLoad(a, 4000) == .done, "the click's load did not end", 41);
    demand(endsWith(pa.urlText(), "/about.html"), "the click did not navigate", 42);
    demand(std.mem.eql(u8, pa.titleText(), "moss fixture: about"), "second page title", 43);
    demand(pa.commits >= 2, "no commit for the second page", 44);
    _ = usys.log(glog, "webpagecli: clicked through to the second page");

    // 3. The document, read back.
    demand(host.send(a, .{ .dump = .{ .what = .html } }), "send dump", 45);
    waitEvent(a, .dumped, 100);
    demand(!pa.dumped_cut and std.mem.indexOf(u8, pa.dumped(), "<h1>About the fixtures</h1>") != null, "the dump lacks the heading", 46);

    // 3b. Scripts off: the fixture app loads without its script's marks;
    // on again, with them.
    const app = "http://www.moss.test:8080/app.html";
    demand(host.send(a, .{ .scripts = false }), "send scripts off", 56);
    loadPage(a, app);
    demand(host.send(a, .{ .dump = .{ .what = .html } }), "send dump", 57);
    waitEvent(a, .dumped, 100);
    demand(std.mem.indexOf(u8, pa.dumped(), "data-loaded") == null, "scripts ran while off", 58);
    demand(std.mem.indexOf(u8, pa.dumped(), "Scripts are off.") != null, "noscript content was not shown with scripts off", 59);
    demand(host.send(a, .{ .scripts = true }), "send scripts on", 60);
    loadPage(a, app);
    demand(host.send(a, .{ .dump = .{ .what = .html } }), "send dump", 61);
    waitEvent(a, .dumped, 100);
    demand(std.mem.indexOf(u8, pa.dumped(), "data-loaded=\"complete\"") != null, "scripts did not run when on again", 62);
    // A key goes to the script before the page acts on it.
    demand(host.send(a, .{ .key = .{ .code = 0, .ch = 'k' } }), "send key", 63);
    demand(host.send(a, .{ .dump = .{ .what = .html } }), "send dump", 64);
    waitEvent(a, .dumped, 100);
    demand(std.mem.indexOf(u8, pa.dumped(), "data-key=\"k/KeyK\"") != null, "the key did not reach the script", 65);
    _ = usys.log(glog, "webpagecli: scripts off and on ok");

    // 3c. A page that re-renders on a timer: twenty megabytes of
    // document through a page that reclaims at eight. It lives, because
    // the page reclaims what it no longer shows (the log says how much).
    // The host keeps the pages' clock (`tickWakes`): the page asks to be
    // woken for its timers, and this loop grants every wake as it comes.
    loadPage(a, "http://www.moss.test:8080/churn.html");
    var churn_tries: usize = 0;
    while (true) : (churn_tries += 1) {
        demand(churn_tries < 400, "the churning page never finished", 66);
        usys.sleepMs(20);
        host.tickWakes();
        demand(host.send(a, .{ .dump = .{ .what = .eval, .select = "document.title" } }), "send eval", 67);
        waitEvent(a, .dumped, 2000);
        if (std.mem.startsWith(u8, pa.dumped(), "churned ")) break;
    }
    demand(std.mem.eql(u8, pa.dumped(), "churned 1000"), "the last render is not what shows", 68);
    _ = usys.log(glog, "webpagecli: the churning page lived through twenty megabytes");

    // 4. A page that reads more than its arena dies of it; nothing else does.
    const b = host.spawn(stage.handle, 640, 100) orelse fail("second spawn refused", 47);
    demand(host.send(b, .{ .load = boom }), "send boom", 48);
    switch (waitLoad(b, 20000)) {
        .dead => {
            // And said why first: the window shows its last word.
            const why = host.endText(b);
            webhost.logf(glog, "webpagecli: its last word: {s}", .{why});
            demand(std.mem.indexOf(u8, why, "out of memory") != null, "the page that ran out of memory did not say so", 198);
            _ = usys.log(glog, "webpagecli: the page that read past its arena died, as it should");
        },
        .done => fail("the boom page loaded", 49),
        .failed => {
            webhost.logf(glog, "webpagecli: boom refused with code {d}", .{host.page(b).load_code});
            fail("the boom page was refused instead of dying", 50);
        },
    }
    host.destroy(b);
    // The first page is untouched: it still scrolls and commits.
    demand(pa.extent > 100, "the second page does not overflow the strip", 51);
    scrollAndCommit(a, 40);
    scrollAndCommit(a, -40);

    // 4. A scroll container takes the wheel over it until its end, then
    // the page scrolls; a sticky header holds the top of the viewport
    // while its containing block has room, and goes with it after.
    loadPage(a, "http://www.moss.test:8080/scroll.html");
    demand(countColour(a, 0xff0000) == 0, "the container's tail shows before any scroll", 61);
    demand(host.send(a, .{ .pointer = .{ .kind = .move, .x = 50, .y = 30 } }), "send move over the container", 62);
    scrollAndCommit(a, 340);
    demand(countColour(a, 0xff0000) > 0, "the container did not scroll to its tail", 63);
    demand(countColour(a, 0x000080) > 0, "the sticky header is not at the top", 64);
    scrollAndCommit(a, 340);
    demand(countColour(a, 0x000080) > 0, "the sticky header did not stick while the page scrolled", 65);
    demand(countColour(a, 0xff0000) == 0, "the container did not scroll away with the page", 66);
    scrollAndCommit(a, 400);
    demand(countColour(a, 0x000080) == 0, "the sticky header outlived its containing block", 67);
    _ = usys.log(glog, "webpagecli: the container scrolled and the header stuck");

    // 4b. A long page with a fixed header and a sticky side menu that
    // scrolls, in a viewport of its own: scrolled down in steps (each
    // moves the shown rows and paints what came into view and what
    // does not move with the page), it shows exactly what a whole
    // paint at the same place shows — the same page scrolled back up
    // and down again a viewport and more at a time, which paints whole.
    {
        const c = host.spawn(stage.handle, 800, 480) orelse fail("spawn refused for the long page", 175);
        loadPage(c, "http://www.moss.test:8080/long.html");
        demand(host.page(c).extent > 4000, "the long page is not long", 176);
        demand(host.send(c, .{ .pointer = .{ .kind = .move, .x = 600, .y = 240 } }), "send move over the long page", 177);
        serveUntilParked(c);
        var total: i64 = 0;
        for (0..15) |i| {
            const dy: i64 = 23 + @as(i64, @intCast(i % 4)) * 11;
            scrollAndCommit(c, dy);
            total += dy;
        }
        const banded = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(host.page(c).pixels()));
        scrollAndCommit(c, -total);
        scrollAndCommit(c, total);
        const whole = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(host.page(c).pixels()));
        demand(banded == whole, "a page scrolled in steps does not show what a whole paint shows", 178);
        host.destroy(c);
        webhost.logf(glog, "webpagecli: the long page scrolled {d} px in steps, as painted whole", .{total});
    }

    // 5. `:hover` restyles the page, and a transition runs on the host's
    // ticks: the box grows from 100 to 200 px over a second of wakes,
    // seen part-way and at its end.
    loadPage(a, "http://www.moss.test:8080/anim.html");
    demand(countColour(a, 0xff0000) == 100 * 20, "the box is not 100 px wide at rest", 68);
    demand(host.send(a, .{ .pointer = .{ .kind = .move, .x = 50, .y = 10 } }), "send move over the box", 69);
    serveUntilParked(a);
    var mid = false;
    const t0 = usys.nowMs();
    while (usys.nowMs() - t0 < 3000) {
        if (host.wakeDelay(a)) |d| if (d > 0) usys.sleepMs(@min(d, 30));
        host.tickWakes();
        if (pa.parked == null) serveUntilParked(a);
        const red = countColour(a, 0xff0000);
        if (red > 100 * 20 and red < 200 * 20) mid = true;
        if (red == 200 * 20) break;
        if (host.wakeDelay(a) == null) usys.sleepMs(20);
    }
    demand(mid, "the width never showed a value between its ends", 70);
    demand(countColour(a, 0xff0000) == 200 * 20, "the transition did not end at 200 px", 71);
    _ = usys.log(glog, "webpagecli: the hover transition ran to its end");

    // 6. A field edits by the chrome's rules: Tab focuses the name field,
    // typing fills it, Ctrl-W kills the word before the caret, the
    // arrows move it, Ctrl-A/Ctrl-K/Ctrl-Y are the Emacs line kills, a
    // click puts the caret where the pointer is, a second click takes
    // the word, a paste inserts at the caret, Copy sends the selection
    // to the window for the clipboard; the caret is a bar of the text's
    // colour that blinks on the host's ticks.
    loadPage(a, "http://www.moss.test:8080/form.html");
    const kb = shared.keyboard;
    demand(host.send(a, .{ .key = .{ .code = '\t', .ch = '\t' } }), "send tab", 83);
    const box = waitFocus(a, "name");
    webhost.logf(glog, "webpagecli: the name field at {d},{d} size {d}x{d}", .{ box[0], box[1], box[2], box[3] });
    demand(box[2] > 20 and box[3] > 8, "the field's rect is empty", 84);
    typeKeys(a, "hello world");
    demand(fieldIs(a, "hello world"), "typing did not fill the field", 85);
    pressKey(a, 23); // Ctrl-W
    demand(fieldIs(a, "hello "), "Ctrl-W did not kill the word", 86);
    pressKey(a, kb.left);
    pressKey(a, kb.left);
    pressKey(a, 'X');
    demand(fieldIs(a, "hellXo "), "the arrows did not move the caret", 87);
    pressKey(a, 1); // Ctrl-A
    pressKey(a, 11); // Ctrl-K
    demand(fieldIs(a, ""), "Ctrl-A, Ctrl-K did not clear the line", 88);
    pressKey(a, 25); // Ctrl-Y
    demand(fieldIs(a, "hellXo "), "Ctrl-Y did not yank the line back", 89);
    // The caret: black inside the field (the border is grey, the ring
    // outside) with nothing typed is the bar — on, then off, then on.
    pressKey(a, 1);
    pressKey(a, 11);
    const inside: [4]u64 = .{ box[0] + 3, box[1] + 3, box[2] -| 6, box[3] -| 6 };
    demand(countColourIn(a, 0x000000, inside) > 0, "no caret in the empty field", 90);
    var seen_off = false;
    var seen_on = false;
    const t_blink = usys.nowMs();
    while (usys.nowMs() - t_blink < 4000 and !(seen_off and seen_on)) {
        if (host.wakeDelay(a)) |d| if (d > 0) usys.sleepMs(@min(d, 30));
        host.tickWakes();
        if (pa.parked == null) serveUntilParked(a);
        const bar = countColourIn(a, 0x000000, inside);
        if (!seen_off and bar == 0) seen_off = true;
        if (seen_off and bar > 0) seen_on = true;
        if (host.wakeDelay(a) == null) usys.sleepMs(20);
    }
    demand(seen_off, "the caret never blinked off", 91);
    demand(seen_on, "the caret never came back", 92);
    pressKey(a, 25);
    // A click at the field's left edge puts the caret first; two in a
    // row select the word there.
    click(a, box[0] + 4, box[1] + box[3] / 2);
    pressKey(a, 'Z');
    demand(fieldIs(a, "ZhellXo "), "the click did not place the caret first", 93);
    click(a, box[0] + 4, box[1] + box[3] / 2);
    click(a, box[0] + 4, box[1] + box[3] / 2);
    pressKey(a, 'Q');
    demand(fieldIs(a, "Q "), "the double click did not select the word", 94);
    demand(host.send(a, .{ .paste = "pasted" }), "send paste", 95);
    serveUntilParked(a);
    demand(fieldIs(a, "Qpasted "), "the paste did not insert at the caret", 96);
    pressKey(a, kb.select_all);
    demand(host.send(a, .{ .key = .{ .code = kb.copy, .ch = kb.copy } }), "send copy", 97);
    var copied = false;
    var steps: usize = 0;
    while (steps < 400 and !copied) : (steps += 1) {
        switch (host.step()) {
            .event => |e| if (e.page == a and e.kind == .selection) {
                demand(e.b == 1, "the field's copy is not marked for the clipboard", 98);
                demand(std.mem.eql(u8, pa.noteText(), "Qpasted "), "the copied text is not the selection", 99);
                copied = true;
            },
            .dead, .failed, .idle => fail("the page stopped before the copy", 100),
            else => {},
        }
    }
    demand(copied, "Copy sent no selection", 101);
    _ = usys.log(glog, "webpagecli: the field edits by the chrome's rules and its caret blinks");

    // 7. Wikipedia's portal on the board (2026-12-15), written small:
    // icons from a tall SVG sprite drawn through ten clip paths, within
    // the page's own picture scratch; and a button whose script adds a
    // class to the body, which must open the hidden list below it — the
    // page restyled, laid out again, taller, and painted — through the
    // portal's own transitions over a list as long as its (8,700 px),
    // to the end; then a scroll through the open list. The page's log
    // says what the click, the animation and the scroll cost (the
    // drill's runner wants the click's and the animation's lines).
    {
        const d = host.spawn(stage.handle, 1000, 600) orelse fail("spawn refused for the portal", 180);
        loadPage(d, "http://www.moss.test:8080/portal.html");
        const pd = host.page(d);
        const green = countColour(d, 0x22aa44);
        webhost.logf(glog, "webpagecli: portal: {d} sprite pixels, extent {d}", .{ green, pd.extent });
        demand(green > 500, "the portal's sprite icons were not drawn", 181);
        const extent0 = pd.extent;
        // Tab past the globe's ten links (before the button, as on the
        // portal) to the button.
        const btn = blk: {
            var tabs: usize = 0;
            while (tabs < 12) : (tabs += 1) {
                demand(host.send(d, .{ .key = .{ .code = '\t', .ch = '\t' } }), "send tab", 182);
                waitEvent(d, .focus, 400);
                if (std.mem.eql(u8, pd.noteText(), "button")) break :blk wire.unpackRect(pd.focus_rect);
            }
            fail("the portal's button never took the focus", 195);
        };
        // Its lower half: where the hidden list's links lay over it.
        click(d, btn[0] + btn[2] / 2, btn[1] + btn[3] - 4);
        var opened = false;
        const t_open = usys.nowMs();
        while (usys.nowMs() - t_open < 4000) {
            if (pd.extent > extent0 + 2000 and countColour(d, 0xaa22cc) > 1000) {
                opened = true;
                break;
            }
            if (host.wakeDelay(d)) |w| if (w > 0) usys.sleepMs(@min(w, 30));
            host.tickWakes();
            if (pd.parked == null) serveUntilParked(d);
            if (host.wakeDelay(d) == null) usys.sleepMs(20);
        }
        webhost.logf(glog, "webpagecli: portal: after the click, extent {d}, {d} list pixels", .{ pd.extent, countColour(d, 0xaa22cc) });
        demand(opened, "the portal's button did not open its list", 183);
        // The rest of the opening: the list's whole height, then no
        // frame wanted (the animation's line is said then).
        const t_full = usys.nowMs();
        var commits_open = pd.commits;
        while (usys.nowMs() - t_full < 6000 and !(pd.extent > extent0 + 8000 and host.wakeDelay(d) == null)) {
            if (host.wakeDelay(d)) |w| if (w > 0) usys.sleepMs(@min(w, 30));
            host.tickWakes();
            if (pd.parked == null) serveUntilParked(d);
            if (host.wakeDelay(d) == null) usys.sleepMs(20);
        }
        commits_open = pd.commits - commits_open;
        webhost.logf(glog, "webpagecli: portal: opened to extent {d} in {d} ms after the click, {d} commits after the first", .{ pd.extent, usys.nowMs() - t_open, commits_open });
        demand(pd.extent > extent0 + 8000, "the portal's list did not open to its length", 184);
        // The board (2026-12-15): with the list open, hovers over the
        // globe's links drew a giant chevron over the page. Each hover
        // now: every frame's chevron no bigger than a chevron, and the
        // settled frame what a whole paint makes of it; then the list
        // closed with hovers in its transition, and opened again.
        demand(countColour(d, chev_orange) > 40, "the portal's chevron was not drawn", 187);
        hoverGlobe(d, 0, 5, "with the list open", true);
        demand(sameAsWhole(d), "the portal's frames after hovers differ from a whole paint", 189);
        // Its top edge: the open list lies over its lower half.
        click(d, btn[0] + btn[2] / 2, btn[1] + 3);
        hoverGlobe(d, 5, 10, "while the list closes", false);
        settleFrames(d, 3000);
        demand(pd.extent < extent0 + 100, "the portal's button did not close its list", 196);
        demand(sameAsWhole(d), "the portal's closed frame differs from a whole paint", 190);
        click(d, btn[0] + btn[2] / 2, btn[1] + btn[3] - 4);
        hoverGlobe(d, 0, 4, "while the list opens", false);
        settleFrames(d, 4000);
        demand(pd.extent > extent0 + 8000, "the portal's list did not open again", 191);
        demand(sameAsWhole(d), "the portal's reopened frame differs from a whole paint", 192);
        webhost.logf(glog, "webpagecli: portal: hovers over the globe with the chevron turning and turned drew it its own size, and every settled frame was a whole paint's", .{});
        // A scroll through the open list, the way a wheel does it; the
        // gesture's line comes with the idle after it.
        var k: usize = 0;
        while (k < 12) : (k += 1) {
            demand(host.send(d, .{ .scroll = 100 }), "send scroll", 185);
            serveUntilParked(d);
        }
        demand(host.send(d, .idle), "send idle", 186);
        serveUntilParked(d);
        host.destroy(d);
        _ = usys.log(glog, "webpagecli: the portal's sprite drew and its button opened the list");
    }

    // 8. The world's scripts (2026-12-15): Korean, Armenian, Georgian,
    // Amharic, Tifinagh, Ol Chiki, Thai and the African Latin letters,
    // each from its script's face, attached on first use through the
    // host. The page's own count of boxes says only its one Hebrew word
    // (the runner reads that line); here, that the lines painted.
    {
        const e = host.spawn(stage.handle, 800, 480) orelse fail("spawn refused for the scripts", 190);
        loadPage(e, "http://www.moss.test:8080/scripts.html");
        const ink = countColour(e, 0x2244aa);
        webhost.logf(glog, "webpagecli: scripts: {d} ink pixels", .{ink});
        demand(ink > 400, "the scripts' lines were not painted", 191);
        // Tibetan, Syriac, Thaana, Syloti Nagri and N'Ko in their faces
        // (2026-12-16), and the Urdu line, by its lang, in Nastaliq: each
        // face the host read for the page.
        const Face = mosslib.script.Face;
        for ([_]Face{ .tibetan, .syriac, .thaana, .syloti_nagri, .nko, .nastaliq }) |f| {
            if (host.face_shm[@intFromEnum(f)] == 0) {
                webhost.logf(glog, "webpagecli: scripts: no {s} face was read", .{@tagName(f)});
                fail("a script face the scripts page needs was not read", 193);
            }
        }
        webhost.logf(glog, "webpagecli: scripts: Tibetan, Syriac, Thaana, Syloti Nagri, N'Ko and Nastaliq faces read for the page", .{});
        host.destroy(e);
    }

    // 9. The named families (2026-12-17): no page before this one named
    // Arial or its kin, so the host has read none of their faces; the
    // families page names each family in each style, and each face is
    // read for it — Arimo for Arial, Tinos for serif.
    {
        const F = mosslib.web.families.Face;
        var read_before: usize = 0;
        for (host.family_shm) |c| read_before += @intFromBool(c != 0);
        // long.html's serif is Tinos: that one face may be read already.
        demand(read_before <= 1, "a family's face was read for a page that named none", 194);
        const e = host.spawn(stage.handle, 800, 600) orelse fail("spawn refused for the families", 195);
        loadPage(e, "http://www.moss.test:8080/families.html");
        const ink = countColour(e, 0x2244aa);
        var read: usize = 0;
        for (host.family_shm) |c| read += @intFromBool(c != 0);
        webhost.logf(glog, "webpagecli: families: {d} ink pixels, {d} of {d} faces read", .{ ink, read, F.count });
        demand(ink > 400, "the families' lines were not painted", 196);
        demand(read == F.count, "a family's face the families page names was not read", 197);
        host.destroy(e);
    }

    // 10. Requests that do not block the page (2026-12-18): the slow
    // server answers every resource 200 ms late, a process a connection
    // (tools/delay-responder.zig). A loader inserting ten bundles, each
    // fetching three answers, is forty requests: one after another,
    // eight seconds; side by side (six at a time to one server, as
    // HTTP/1.1 browsers allow), about one and a half. The pictures page
    // is eleven: 2.2 s one after another. The bounds are generous (a
    // loaded host), and still well under the serial times.
    {
        const e = host.spawn(stage.handle, 800, 480) orelse fail("spawn refused for the slow pages", 200);
        const t_pics = usys.nowMs();
        loadPage(e, "http://10.0.2.100:9003/pics.html");
        const pics_ms = usys.nowMs() - t_pics;
        webhost.logf(glog, "webpagecli: slow: the pictures page (11 resources, 200 ms each) loaded in {d} ms", .{pics_ms});
        demand(pics_ms < 1600, "the slow pictures page loaded one resource after another", 201);
        const t1 = usys.nowMs();
        loadPage(e, "http://10.0.2.100:9003/loader.html");
        var n: usize = 0;
        while (n < 20000 and !std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: loader done")) : (n += 1) {
            switch (host.step()) {
                .dead => fail("the loader page died", 202),
                .failed, .idle => fail("the host stopped", 203),
                else => {},
            }
        }
        const loader_ms = usys.nowMs() - t1;
        webhost.logf(glog, "webpagecli: slow: the loader page (10 bundles of 3 fetches, 200 ms each) done in {d} ms: \"{s}\"", .{ loader_ms, host.page(e).titleText() });
        demand(std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: loader done"), "the loader never finished", 204);
        demand(loader_ms < 5000, "the loader's bundles and fetches went one after another", 205);

        // Bodies at the wire's speed (2026-12-20). A page that is never
        // idle — a 10 ms timer task again and again — with the pointer
        // moving over it all the while loads a 900 KB inserted script and
        // reads a 600 KB answer as a stream. Before, the host held 64 KB
        // of each and told the page of them only when no input waited:
        // the board's script took 46 s, and here neither ever came.
        demand(host.send(e, .{ .load = "http://10.0.2.100:9003/busy.html" }), "send load", 206);
        const t_busy = usys.nowMs();
        var moves: usize = 0;
        while (usys.nowMs() - t_busy < 20_000) {
            const title = host.page(e).titleText();
            if (std.mem.startsWith(u8, title, "moss fixture: busy done") or std.mem.startsWith(u8, title, "moss fixture: busy failed")) break;
            if (host.page(e).qlen == 0) {
                moves += 1;
                _ = host.send(e, .{ .pointer = .{ .kind = .move, .x = @intCast(100 + moves % 200), .y = 40 } });
            }
            stepTicking(e, 207);
        }
        const busy_ms = usys.nowMs() - t_busy;
        webhost.logf(glog, "webpagecli: busy: {d} pointer moves over {d} ms: \"{s}\"", .{ moves, busy_ms, host.page(e).titleText() });
        demand(std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: busy done"), "a busy page's bodies did not come while the pointer moved", 209);

        // One task of three seconds while a 3 MB answer comes: the host
        // reads it meanwhile, so the page has it moments after.
        demand(host.send(e, .{ .load = "http://10.0.2.100:9003/spin.html" }), "send load", 216);
        const t_spin = usys.nowMs();
        while (usys.nowMs() - t_spin < 20_000 and !std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: spin done")) {
            stepTicking(e, 217);
        }
        webhost.logf(glog, "webpagecli: spin: \"{s}\"", .{host.page(e).titleText()});
        demand(std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: spin done"), "the spinning page's answer never came", 219);

        // A document streamed in (2026-12-20): fifty chunks of 600
        // elements, each with a sheet link and a style block and a
        // script that reads the layout, inserted as they arrive. The
        // page's lines say what the forced layouts cost (a joined sheet
        // restyled everything and laid out from scratch, before).
        demand(host.send(e, .{ .load = "http://10.0.2.100:9003/stream.html" }), "send load", 220);
        const t_stream = usys.nowMs();
        while (usys.nowMs() - t_stream < 120_000 and !std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: stream done")) {
            stepTicking(e, 221);
        }
        webhost.logf(glog, "webpagecli: stream: \"{s}\" ({d} ms by the drill's clock)", .{ host.page(e).titleText(), usys.nowMs() - t_stream });
        demand(std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: stream done: 50 chunks"), "the streamed page did not take its fifty chunks", 223);

        // Observers once a frame (2026-12-20): 3,000 observed items, a
        // timer restyling one every 30 ms and adding one every 300, and
        // four seconds of scrolling and pointer moves over them. The
        // page's `observers updated` line, said at the idle, is the
        // number; here, that their entries came.
        loadPage(e, "http://10.0.2.100:9003/observe.html");
        const t_obs = usys.nowMs();
        var sent: usize = 0;
        while (usys.nowMs() - t_obs < 4000) {
            if (host.page(e).qlen == 0) {
                sent += 1;
                _ = if (sent % 3 == 0) host.send(e, .{ .scroll = 120 }) else host.send(e, .{ .pointer = .{ .kind = .move, .x = @intCast(50 + sent % 300), .y = 200 } });
            }
            stepTicking(e, 224);
        }
        demand(host.send(e, .idle), "send idle", 226);
        // The page is never idle (its timers): served a while, not until
        // it parks.
        const t_idle = usys.nowMs();
        while (usys.nowMs() - t_idle < 500) {
            stepTicking(e, 228);
        }
        webhost.logf(glog, "webpagecli: observe: {d} commands: \"{s}\"", .{ sent, host.page(e).titleText() });
        demand(std.mem.indexOf(u8, host.page(e).titleText(), " intersections") != null and std.mem.indexOf(u8, host.page(e).titleText(), " 0 intersections") == null, "the observed page's intersections never came", 227);
        host.destroy(e);
    }

    // 11. Frames (2026-12-19): a page of www.moss.test frames a widget of
    // another origin ([::1]) invisibly; the widget checks that its own
    // document, origin, referrer and the platform's answers have the
    // shapes browsers give, and the two talk by messages and a port; the
    // documents whose X-Frame-Options or frame-ancestors forbid it are
    // not shown, and a frame removed is closed. The page's title says
    // how it went; the host's record of the widget's frame is its own.
    {
        const e = host.spawn(stage.handle, 800, 480) orelse fail("spawn refused for the frames", 210);
        loadPage(e, "http://www.moss.test:8080/frames.html");
        var n: usize = 0;
        while (n < 20000 and !std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: frames ok") and !std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: frames fail")) : (n += 1) {
            switch (host.step()) {
                .dead => fail("the frames page died", 211),
                .failed, .idle => fail("the host stopped", 212),
                else => {},
            }
        }
        const pe = host.page(e);
        webhost.logf(glog, "webpagecli: frames: \"{s}\"; the host's frame 1 is {s}", .{ pe.titleText(), if (pe.frames[1].live) pe.frames[1].urlText() else "(none)" });
        demand(std.mem.eql(u8, pe.titleText(), "moss fixture: frames ok"), "the frames page found something wrong", 213);
        demand(pe.frames[1].live and std.mem.startsWith(u8, pe.frames[1].urlText(), "http://[::1]:8080/widget.html?k=abc"), "the host did not record the widget's frame as its own document", 214);
        host.destroy(e);
    }

    // 12. A frame shown (2026-12-20): a visible frame of another origin
    // is laid out at its element's box and painted there; its timer
    // changes it and the page's picture changes only there (the frame
    // painted by damage is what a whole paint shows); a click on its
    // button and keys in its field are the frame's alone — the frame's
    // messages arrive at the page, and the page's own capturing
    // listeners hear nothing.
    {
        const e = host.spawn(stage.handle, 800, 480) orelse fail("spawn refused for the shown frame", 230);
        loadPage(e, "http://www.moss.test:8080/frameclick.html");
        waitTitle(e, "moss fixture: frame ticked", 231);
        const pe = host.page(e);
        webhost.logf(glog, "webpagecli: frame shown: \"{s}\"", .{pe.titleText()});
        demand(std.mem.eql(u8, pe.titleText(), "moss fixture: frame ticked 400x200"), "the shown frame's window is not its element's size, or the page heard its input", 232);
        // Its background where its box is, the page's beside it.
        const px = pe.pixels();
        const at = struct {
            fn f(p: []const u32, px_x: usize, px_y: usize) u32 {
                return if (px_y * 800 + px_x < p.len) p[px_y * 800 + px_x] & 0xffffff else 0;
            }
        }.f;
        webhost.logf(glog, "webpagecli: frame shown: pixels {x:0>6} in the frame, {x:0>6} beside it, {x:0>6} on its button", .{ at(px, 45, 250), at(px, 445, 250), at(px, 100, 90) });
        demand(at(px, 45, 250) == 0x2060c0, "the frame's document is not painted in its box", 233);
        demand(at(px, 445, 250) == 0xffffff, "the frame painted outside its box", 234);
        demand(at(px, 100, 90) == 0xffcc00, "the frame's button is not painted", 235);
        demand(sameAsWhole(e), "the frame's changes painted by damage differ from a whole paint", 236);
        // Its button, clicked.
        click(e, 40 + 20 + 60, 60 + 20 + 20);
        waitTitle(e, "moss fixture: frame clicked", 237);
        demand(std.mem.eql(u8, host.page(e).titleText(), "moss fixture: frame clicked"), "the page heard the frame's click, or the message was wrong", 238);
        // Its field, focused by a click and typed into.
        click(e, 40 + 20 + 50, 60 + 100 + 12);
        pressKey(e, 'o');
        pressKey(e, 'k');
        waitTitle(e, "moss fixture: frame typed ok", 239);
        webhost.logf(glog, "webpagecli: frame shown: \"{s}\"", .{host.page(e).titleText()});
        demand(std.mem.eql(u8, host.page(e).titleText(), "moss fixture: frame typed ok"), "the page heard the keys typed into its frame", 240);
        // The idle's line says what the frame's layouts cost.
        demand(host.send(e, .idle), "send idle", 241);
        serveUntilParked(e);
        host.destroy(e);
    }

    // A frame's own pictures and a list that scrolls in it (2026-12-21):
    // framepics.html frames framepic.html across www.moss.test and
    // [::1]. The frame's picture and background are fetched as the frame
    // (their URLs are the frame's), decoded into the page's store and
    // painted at their places in the frame; the picture's `load` and
    // `decode()` reach the frame's script; the wheel over the frame's list
    // scrolls the list alone, and the frame hears its `scroll`.
    {
        const e = host.spawn(stage.handle, 800, 480) orelse fail("spawn refused for the frame's pictures", 250);
        loadPage(e, "http://www.moss.test:8080/framepics.html");
        // The load's picture passes, or an idle after the frame came.
        var tries: usize = 0;
        while (!std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: frame pic") and tries < 50) : (tries += 1) {
            demand(host.send(e, .idle), "send idle", 251);
            serveUntilParked(e);
            const tw = usys.nowMs();
            while (usys.nowMs() - tw < 100 and !std.mem.startsWith(u8, host.page(e).titleText(), "moss fixture: frame pic")) stepTicking(e, 252);
        }
        waitTitle(e, "moss fixture: frame pic", 253);
        webhost.logf(glog, "webpagecli: frame pictures: \"{s}\"", .{host.page(e).titleText()});
        demand(std.mem.eql(u8, host.page(e).titleText(), "moss fixture: frame pic 64x48 true"), "the frame's picture's load, size or decode() was wrong", 254);
        settleFrames(e, 500);
        const px = host.page(e).pixels();
        const at = struct {
            fn f(p: []const u32, px_x: usize, px_y: usize) u32 {
                return if (px_y * 800 + px_x < p.len) p[px_y * 800 + px_x] & 0xffffff else 0;
            }
        }.f;
        const orange = countColourIn(e, 0xff8800, .{ 40 + 20, 60 + 20, 64, 48 });
        const orange_all = countColour(e, 0xff8800);
        const blue = countColourIn(e, 0x2266ff, .{ 40 + 20, 60 + 100, 64, 48 });
        webhost.logf(glog, "webpagecli: frame pictures: {d} picture pixels at its place ({d} in all), {d} background pixels, {x:0>6} at the list's top", .{ orange, orange_all, blue, at(px, 40 + 200 + 10, 60 + 20 + 10) });
        demand(orange == 64 * 48, "the frame's picture is not painted at its place in the frame", 255);
        demand(orange_all == 64 * 48, "the frame's picture is painted somewhere else too", 256);
        demand(blue == 64 * 48, "the frame's background picture is not painted", 257);
        demand(at(px, 40 + 200 + 10, 60 + 20 + 10) == 0xcc0000, "the frame's list does not start at its top", 258);
        // The wheel over the list: the list scrolls, nothing else.
        demand(host.send(e, .{ .pointer = .{ .kind = .move, .x = 40 + 200 + 10, .y = 60 + 20 + 10 } }), "send move", 259);
        serveUntilParked(e);
        demand(host.send(e, .{ .scroll = 60 }), "send scroll", 260);
        serveUntilParked(e);
        waitTitle(e, "moss fixture: frame scrolled", 261);
        webhost.logf(glog, "webpagecli: frame pictures: \"{s}\"", .{host.page(e).titleText()});
        demand(std.mem.eql(u8, host.page(e).titleText(), "moss fixture: frame scrolled 60"), "the frame's list did not scroll by the wheel's 60", 262);
        settleFrames(e, 300);
        const px2 = host.page(e).pixels();
        // Its first block (100 rows) now shows 40, the second below it.
        demand(at(px2, 40 + 200 + 10, 60 + 20 + 30) == 0xcc0000, "the list scrolled more than the wheel's 60", 263);
        demand(at(px2, 40 + 200 + 10, 60 + 20 + 50) == 0x0000cc, "the list's second block did not come up 60 rows", 264);
        demand(countColourIn(e, 0xff8800, .{ 40 + 20, 60 + 20, 64, 48 }) == 64 * 48, "the frame's picture moved with its list", 265);
        demand(sameAsWhole(e), "the frame's list painted by damage differs from a whole paint", 266);
        // Its form posts: the frame navigates with the body (the host
        // opens it as a POST of the frame's), and its new document tells
        // the parent what the server received.
        click(e, 40 + 20 + 10, 60 + 160 + 10);
        waitTitle(e, "moss fixture: frame posted", 267);
        webhost.logf(glog, "webpagecli: frame pictures: \"{s}\"", .{host.page(e).titleText()});
        demand(std.mem.eql(u8, host.page(e).titleText(), "moss fixture: frame posted POST word=moss"), "the frame's form was not posted with its body", 268);
        host.destroy(e);
    }

    _ = usys.log(glog, "webpagecli: page domains ok");
    host.deinit();
    usys.exit(0);
}
