//! The WPT testharness runner (`zig build wpt -- [dom/nodes ...]`): the
//! Web Platform Tests' script tests — the DOM, events, custom elements,
//! shadow trees, the script element, timers, innerHTML — run by the page
//! engine (`lib/web/script.zig`) on the host as the page domain runs a
//! page, over the tree `tools/fetch-wpt.sh testharness` fetches at its
//! pin into tools/testdata/wpt-th (never vendored).
//!
//! Each test file runs in a child process of this tool (a crash or a
//! hang takes down one file, not the run): its document parsed into a
//! `lib/heapalloc` heap as on the board, the page's own sizes
//! (`web.budget`: document, cells, bookkeeping), the scripts run with
//! `/resources/…` and relative URLs served from the fetched tree (no
//! network), our own `testharnessreport.js` (below) reporting every
//! subtest, and the event loop driven on a fake clock — promise jobs
//! after each task, the clock jumped to the next timer when idle and
//! moved a microsecond by every read (`childNow`) — until the harness
//! completes. The harness's own timeout (10 s of page time) is what a
//! test that waits for ever meets; a file still running after
//! WPT_TIMEOUT seconds of wall time (60, five times that under stress)
//! gets SIGALRM, prints the scripts' frames and is counted as a hang.
//! WPT_STEPS bounds a file's script steps (millions; 1,000).
//!
//! `.html` files that load testharness.js are tests (a reftest or a
//! support page is not); `.any.js` and `.window.js` run in the window
//! wrapper WPT's server would make (`// META: script=` included, a
//! `global=` without the window skipped), each `variant` separately.
//! What needs a server we cannot be from files — a `.sub.` substitution,
//! a `.py` handler, `pipe=`, a WebSocket, another host — or WebDriver
//! (`testdriver.js`), or an XML parser (`.xhtml`), is skipped and
//! counted as skipped.
//!
//! Counts print per directory: files run, subtests passed, failed,
//! timed out and not run, files whose harness errored, files skipped,
//! crashed and hung. The floors (tools/testdata/web/wpt-testharness.txt,
//! like test262's) are the passes a directory may not drop below and the
//! crashes and hangs it may not exceed; a whole, unfiltered run of a
//! directory checks them (under GC stress only a crash fails a run).
//!
//! WPT_VERBOSE=1 prints every failing subtest and why (=2 also each
//! skip and each file's script errors); WPT_FILTER=s runs only paths
//! containing `s`;
//! WPT_JOBS=n runs n files at once (the cores by default);
//! WPT_GC_STRESS=1 collects at every allocation and collects and
//! reclaims the document (`Page.reclaim`) between every two tasks —
//! slow; a missing root or a bad free shows up as a crash.
//! `wpt --one PATH` runs one file in this process and prints what the
//! harness said (the child's side; handy under a debugger), its console
//! too with WPT_CHILD_VERBOSE=1. A page under tools/testdata/wpt-th/
//! scratch/ is served like any test: the quickest way to ask a question.
const std = @import("std");
const mosslib = @import("mosslib");
const web = mosslib.web;
const js = mosslib.js;
const dom = web.dom;
const script = web.script;
const heapalloc = mosslib.heapalloc;

var io: std.Io = undefined;

const root_path = "tools/testdata/wpt-th";
const floors_path = "tools/testdata/web/wpt-testharness.txt";
const origin = "http://wpt.test";

/// The directories a run with no arguments covers (what the fetch takes).
const default_dirs = [_][]const u8{
    "dom/nodes",
    "dom/events",
    "dom/ranges",
    "dom/collections",
    "dom/lists",
    "custom-elements",
    "shadow-dom",
    "html/semantics/scripting-1/the-script-element",
    "html/semantics/scripting-1/the-template-element",
    "html/webappapis/timers",
    "html/webappapis/microtask-queuing",
    "html/dom/elements/global-attributes",
    "domparsing",
};

/// Served for `/resources/testharnessreport.js`: every subtest's status,
/// name and message, then the harness's, as console lines the host
/// reads (console.log kept from before any test can replace it). Our
/// own text, in place of WPT's file of that name.
const report_js =
    \\(function () {
    \\  var log = console.log.bind(console);
    \\  function s(v) { return v === undefined || v === null ? "" : String(v); }
    \\  setup({ output: false });
    \\  add_completion_callback(function (tests, status) {
    \\    for (var i = 0; i < tests.length; i++) {
    \\      var t = tests[i];
    \\      log("\u0001WPT " + JSON.stringify(["T", t.status, s(t.name), s(t.message)]));
    \\    }
    \\    log("\u0001WPT " + JSON.stringify(["H", status.status, s(status.message)]));
    \\  });
    \\})();
    \\
;

// ------------------------------------------------------------ the child

/// One file's run, in this process: the page set up as the page domain
/// sets it up, the harness's lines printed to stdout.
const Child = struct {
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    doc_heap: heapalloc.Allocator,
    meta_heap: heapalloc.Allocator,
    region: []u8,
    vm: js.vm.Vm = undefined,
    page: script.Page = undefined,
    doc: *dom.Document = undefined,
    ua: web.style.Sheet = undefined,
    /// The clock's jumps (ms); see `childNow`.
    now: f64 = 0,
    done: bool = false,
    verbose: bool = false,
    out: std.ArrayList(u8) = .empty,
    /// The wrapper document of an `.any.js`/`.window.js` test, served
    /// for its own URL.
    wrapper: ?[]const u8 = null,
    wrapper_path: []const u8 = "",
};

var child: *Child = undefined;

/// The page's clock, fake and deterministic: it jumps to the next timer
/// when the loop is idle, and every read moves it a microsecond on, so
/// a test that spins until the clock moves ends. Not the wall clock:
/// under GC stress a wall clock ran the harness's own timeout out on
/// tests that pass, and the counts would depend on the machine.
fn childNow() f64 {
    child.now += 0.001;
    return child.now;
}

fn childLog(_: *anyopaque, level: script.Level, text: []const u8) void {
    const c = child;
    if (std.mem.startsWith(u8, text, "\x01WPT ")) {
        c.out.appendSlice(c.gpa, text[5..]) catch {};
        c.out.append(c.gpa, '\n') catch {};
        if (std.mem.startsWith(u8, text[5..], "[\"H\"")) c.done = true;
        return;
    }
    if (c.verbose or level == .err) {
        // Script errors and console lines go to stderr: the parent shows
        // them with WPT_VERBOSE=2.
        std.debug.print("{s}: {s}\n", .{ @tagName(level), text[0..@min(text.len, 600)] });
    }
}

/// A URL of this origin to its path in the fetched tree (no query, no
/// fragment); null for another origin.
fn localPath(abs_url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, abs_url, origin ++ "/")) return null;
    const rest = abs_url[origin.len + 1 ..];
    const end = std.mem.indexOfAny(u8, rest, "?#") orelse rest.len;
    return rest[0..end];
}

fn serve(path: []const u8) ?[]const u8 {
    const c = child;
    if (std.mem.eql(u8, path, "resources/testharnessreport.js")) return report_js;
    if (c.wrapper) |w| if (std.mem.eql(u8, path, c.wrapper_path)) return w;
    if (std.mem.indexOf(u8, path, "..") != null) return null;
    return c.root.readFileAlloc(io, path, c.gpa, .limited(16 << 20)) catch null;
}

fn childFetch(_: *anyopaque, abs_url: []const u8) ?[]const u8 {
    const path = localPath(abs_url) orelse return null;
    return serve(path);
}

fn contentType(path: []const u8) []const u8 {
    const types = [_][2][]const u8{
        .{ ".html", "text/html" },              .{ ".htm", "text/html" },         .{ ".js", "text/javascript" },
        .{ ".css", "text/css" },                .{ ".json", "application/json" }, .{ ".xml", "text/xml" },
        .{ ".xhtml", "application/xhtml+xml" }, .{ ".svg", "image/svg+xml" },     .{ ".png", "image/png" },
        .{ ".txt", "text/plain" },
    };
    for (types) |t| if (std.mem.endsWith(u8, path, t[0])) return t[1];
    return "application/octet-stream";
}

fn childRequest(_: *anyopaque, a: std.mem.Allocator, abs_url: []const u8, post: bool, body: []const u8, req_origin: []const u8, out: *script.Response) bool {
    _ = post;
    _ = body;
    _ = req_origin;
    out.url = abs_url;
    const path = localPath(abs_url) orelse {
        out.refused = "no network in the WPT runner";
        return false;
    };
    const text = serve(path) orelse {
        out.status = 404;
        out.content_type = "text/plain";
        out.body = "not found";
        return true;
    };
    out.status = 200;
    out.content_type = contentType(path);
    out.body = a.dupe(u8, text) catch return false;
    return true;
}

fn childComputed(_: *anyopaque, id: dom.NodeId, name: []const u8, buf: []u8) ?[]const u8 {
    const c = child;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const env: web.style.Env = .{ .width = 800, .height = 600 };
    const sheets = web.style.collectDocumentSheetsWith(a, c.doc, env, c.ua) catch return null;
    const styles = web.style.compute(a, c.doc, sheets, env) catch return null;
    if (id >= styles.computed.len) return null;
    return web.style.propertyText(styles.get(id), name, buf);
}

fn childScratch(_: *anyopaque) std.mem.Allocator {
    return child.gpa;
}

fn childNavigate(_: *anyopaque, abs_url: []const u8) void {
    if (child.verbose) std.debug.print("navigate: {s} (not followed)\n", .{abs_url});
}

var child_up = false;

/// The wall-clock bound ran out: where the scripts were (the innermost
/// frames, best effort: this runs in a signal handler), then the
/// signal's own death, which the parent counts as a hang.
fn onAlarm(_: std.posix.SIG) callconv(.c) void {
    if (child_up) {
        const vm = &child.vm;
        std.debug.print("wpt: hung; {d} steps; frames, innermost first:\n", .{vm.steps});
        var i: usize = vm.frames.items.len;
        var shown: usize = 0;
        while (i > 0 and shown < 12) : (shown += 1) {
            i -= 1;
            const f = vm.frames.items[i];
            const d = f.code.data;
            if (d.source) |src| {
                const lc = src.lineCol(d.posOf(f.pc));
                std.debug.print("  at {s}:{d}:{d}\n", .{ src.name[0..@min(src.name.len, 120)], lc[0], lc[1] });
            } else std.debug.print("  at (native)\n", .{});
        }
    }
    const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.ALRM, &dfl, null);
    std.posix.raise(.ALRM) catch {};
}

/// Run `path` (a test URL's path: `dom/nodes/x.html`, `x.any.html?v`).
fn runOne(gpa: std.mem.Allocator, path_q: []const u8, stack_top: usize) !u8 {
    const cwd = std.Io.Dir.cwd();
    const root = cwd.openDir(io, root_path, .{}) catch {
        std.debug.print("wpt: cannot open {s}: run tools/fetch-wpt.sh testharness\n", .{root_path});
        return 2;
    };
    const stress = std.c.getenv("WPT_GC_STRESS") != null;
    const c = try gpa.create(Child);
    const doc_buf = try gpa.alignedAlloc(u8, .@"16", mosslib.web.budget.document_and_layout);
    const meta_buf = try gpa.alignedAlloc(u8, .@"16", mosslib.web.budget.script_bookkeeping);
    c.* = .{
        .gpa = gpa,
        .root = root,
        .doc_heap = heapalloc.Allocator.init(doc_buf),
        .meta_heap = heapalloc.Allocator.init(meta_buf),
        .region = try gpa.alignedAlloc(u8, .@"16", mosslib.web.budget.script_cells),
        .verbose = std.c.getenv("WPT_CHILD_VERBOSE") != null,
    };
    child = c;
    const qpos = std.mem.indexOfScalar(u8, path_q, '?') orelse path_q.len;
    const path = path_q[0..qpos];
    // The document: the file, or the wrapper of a script test.
    var markup: []const u8 = undefined;
    if (std.mem.endsWith(u8, path, ".any.html") or std.mem.endsWith(u8, path, ".window.html")) {
        const js_path = try std.fmt.allocPrint(gpa, "{s}.js", .{path[0 .. path.len - 5]});
        const src = root.readFileAlloc(io, js_path, gpa, .limited(16 << 20)) catch {
            std.debug.print("wpt: cannot read {s}\n", .{js_path});
            return 2;
        };
        c.wrapper = try wrapperFor(gpa, js_path, src);
        c.wrapper_path = path;
        markup = c.wrapper.?;
    } else {
        markup = root.readFileAlloc(io, path, gpa, .limited(16 << 20)) catch {
            std.debug.print("wpt: cannot read {s}\n", .{path});
            return 2;
        };
    }
    const doc_a = c.doc_heap.allocator();
    c.doc = try web.html.parse(doc_a, markup, .{ .scripting = true });
    c.ua = try web.style.parseSheet(gpa, web.style.ua_sheet, .user_agent, .{ .width = 800, .height = 600 });
    const meta = c.meta_heap.allocator();
    try c.vm.initWith(c.region, meta, .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = meta_buf.len / 8 });
    c.vm.heap.stack_hi = stack_top;
    child_up = true;
    c.vm.heap.stress = stress;
    c.vm.host_now = childNow;
    // A budget (backward jumps and calls) per file, so a script that
    // never ends names itself: WPT_STEPS in millions (1,000).
    const steps_m: u64 = if (std.c.getenv("WPT_STEPS")) |v| std.fmt.parseInt(u64, std.mem.span(v), 10) catch 1000 else 1000;
    c.vm.step_limit = steps_m * 1_000_000;
    var dummy: u8 = 0;
    try c.page.init(&c.vm, c.doc, meta, .{ .ctx = @ptrCast(&dummy), .log = childLog, .fetch = childFetch, .request = childRequest, .computed = childComputed, .navigate = childNavigate, .ua_sheet = &c.ua, .scratch = childScratch });
    // The tests throw on purpose; the caught-exception log is the board's.
    c.page.log_caught = false;
    c.page.setViewport(800, 600);
    const href = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ origin, path_q });
    try c.page.setUrl(href);
    c.page.runScripts();
    // The loop: tasks while any are due, the clock moved to the next
    // timer when none is; at most ten minutes of page time.
    var turns: usize = 0;
    // Detached nodes go back as the page domain gives them back: when the
    // document's heap or the bookkeeping heap (frames' and made documents
    // live there) passes its mark, the next mark twice what stayed.
    var doc_mark: usize = 8 << 20;
    var meta_mark: usize = 8 << 20;
    while (!c.done and turns < 1_000_000) : (turns += 1) {
        if (stress) {
            _ = c.page.reclaim();
        } else if (c.doc_heap.live >= doc_mark or c.meta_heap.live >= meta_mark) {
            _ = c.page.reclaim();
            doc_mark = @max(8 << 20, c.doc_heap.live * 2);
            meta_mark = @max(8 << 20, c.meta_heap.live * 2);
        }
        const due = c.page.nextDue() orelse break;
        if (due > c.now) c.now = due;
        if (c.now > 600_000) break;
        _ = c.page.runDue(c.now);
    }
    if (stress) _ = c.page.reclaim();
    var w = std.Io.File.stdout().writer(io, &.{});
    try w.interface.writeAll(c.out.items);
    if (!c.done) try w.interface.writeAll("[\"I\"]\n");
    try w.interface.flush();
    return 0;
}

/// The page WPT's server makes for a script test (`x.any.js` served as
/// `x.any.html`): the harness, the `META: script=` files, the test.
fn wrapperFor(gpa: std.mem.Allocator, js_path: []const u8, src: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const name = js_path[(std.mem.lastIndexOfScalar(u8, js_path, '/') orelse 0) + 1 ..];
    try out.appendSlice(gpa, "<!doctype html>\n<meta charset=utf-8>\n");
    var it = std.mem.splitScalar(u8, src, '\n');
    var title_done = false;
    var scripts: std.ArrayList([]const u8) = .empty;
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (!std.mem.startsWith(u8, line, "// META:")) {
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            break;
        }
        const kv = std.mem.trim(u8, line[8..], " ");
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = kv[0..eq];
        const v = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "title")) {
            try out.print(gpa, "<title>{s}</title>\n", .{v});
            title_done = true;
        } else if (std.mem.eql(u8, k, "script")) try scripts.append(gpa, v);
    }
    if (!title_done) try out.print(gpa, "<title>{s}</title>\n", .{name});
    try out.appendSlice(gpa, "<script>\nself.GLOBAL = { isWindow: function () { return true; }, isWorker: function () { return false; }, isShadowRealm: function () { return false; } };\n</script>\n");
    try out.appendSlice(gpa, "<script src=\"/resources/testharness.js\"></script>\n<script src=\"/resources/testharnessreport.js\"></script>\n");
    for (scripts.items) |s| try out.print(gpa, "<script src=\"{s}\"></script>\n", .{s});
    try out.print(gpa, "<div id=log></div>\n<script src=\"{s}\"></script>\n", .{name});
    return out.items;
}

// ------------------------------------------------------------ the parent

const Kind = enum { html, any_js, window_js };

const Test = struct {
    /// The URL's path under the tree (a query for a variant).
    url_path: []const u8,
    /// The directory it is tallied under (an argument).
    dir: usize,
    skip: ?[]const u8 = null,
    result: Result = .{},
};

const Status = enum { pending, ok, harness_error, harness_timeout, incomplete, crashed, hung, skipped };

const Result = struct {
    status: Status = .pending,
    pass: usize = 0,
    fail: usize = 0,
    timeout: usize = 0,
    notrun: usize = 0,
    /// The failing subtests and the harness's message, for WPT_VERBOSE.
    detail: []const u8 = "",
    stderr: []const u8 = "",
};

/// Why a file cannot run here, or null: what needs a server feature
/// files cannot give, WebDriver, or an XML parser.
fn skipReason(path: []const u8, src: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, path, ".sub.") != null) return "server substitution (.sub.)";
    if (std.mem.endsWith(u8, path, ".xhtml") or std.mem.endsWith(u8, path, ".xht") or std.mem.endsWith(u8, path, ".svg")) return "XML document";
    if (std.mem.indexOf(u8, path, ".https.") != null) return "https server";
    if (std.mem.indexOf(u8, path, ".h2.") != null) return "HTTP/2 server";
    if (std.mem.indexOf(u8, path, ".www.") != null) return "another host";
    if (std.mem.indexOf(u8, path, "-manual.") != null) return "manual";
    if (std.mem.indexOf(u8, src, "/resources/testdriver.js") != null) return "WebDriver (testdriver.js)";
    if (std.mem.indexOf(u8, src, ".sub.js") != null or std.mem.indexOf(u8, src, ".sub.html") != null) return "server substitution (.sub.)";
    if (std.mem.indexOf(u8, src, "pipe=") != null) return "server pipe";
    if (std.mem.indexOf(u8, src, "WebSocket(") != null) return "WebSocket";
    if (std.mem.indexOf(u8, src, "get_host_info") != null) return "another host";
    // A `.py` handler named in a URL.
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, ".py")) |at| : (i = at + 3) {
        if (at + 3 < src.len) switch (src[at + 3]) {
            '"', '\'', '?', '`', ')' => return "server handler (.py)",
            else => {},
        };
    }
    return null;
}

/// The skip reason of the first local script a test loads (`src="…js"`
/// or `// META: script=`) that needs what files cannot give; WPT's own
/// `/resources/` are not scanned (testharness.js names `.py` handlers).
fn helperSkipReason(gpa: std.mem.Allocator, root: std.Io.Dir, path: []const u8, src: []const u8) !?[]const u8 {
    const dir = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
    var i: usize = 0;
    while (true) {
        const a = std.mem.indexOfPos(u8, src, i, "src=\"");
        const b = std.mem.indexOfPos(u8, src, i, "META: script=");
        const at = if (a != null and (b == null or a.? < b.?)) a.? + 5 else if (b) |bb| bb + 13 else break;
        const end = std.mem.indexOfAnyPos(u8, src, at, "\"\n\r ") orelse break;
        i = end;
        const ref = src[at..end];
        if (!std.mem.endsWith(u8, ref, ".js") or std.mem.indexOf(u8, ref, "://") != null) continue;
        const rel = if (ref[0] == '/') try gpa.dupe(u8, ref[1..]) else try normalize(gpa, dir, ref);
        if (std.mem.startsWith(u8, rel, "resources/")) continue;
        const text = root.readFileAlloc(io, rel, gpa, .limited(4 << 20)) catch continue;
        if (skipReason(rel, text)) |why| return why;
    }
    return null;
}

/// `dir/ref` with `.` and `..` resolved.
fn normalize(gpa: std.mem.Allocator, dir: []const u8, ref: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, dir, '/');
    while (it.next()) |s| try parts.append(gpa, s);
    var rt = std.mem.tokenizeScalar(u8, ref, '/');
    while (rt.next()) |s| {
        if (std.mem.eql(u8, s, ".")) continue;
        if (std.mem.eql(u8, s, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(gpa, s);
    }
    return std.mem.join(gpa, "/", parts.items);
}

/// Each variant's query (`<meta name=variant content=?x>`, or
/// `// META: variant=?x`), or one empty one.
fn variantsOf(gpa: std.mem.Allocator, src: []const u8, script_test: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (script_test) {
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, "// META:")) continue;
            const kv = std.mem.trim(u8, line[8..], " \r");
            if (std.mem.startsWith(u8, kv, "variant=")) try out.append(gpa, kv[8..]);
        }
    } else {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, src, i, "name=\"variant\"")) |at| : (i = at + 1) {
            const tag_end = std.mem.indexOfScalarPos(u8, src, at, '>') orelse break;
            const tag_start = std.mem.lastIndexOfScalar(u8, src[0..at], '<') orelse continue;
            const tag = src[tag_start..tag_end];
            const ci = std.mem.indexOf(u8, tag, "content=\"") orelse continue;
            const v_start = ci + 9;
            const v_end = std.mem.indexOfScalarPos(u8, tag, v_start, '"') orelse continue;
            try out.append(gpa, tag[v_start..v_end]);
        }
    }
    if (out.items.len == 0) try out.append(gpa, "");
    return out.items;
}

/// Whether a script test's `// META: global=` includes the window.
fn forWindow(src: []const u8) bool {
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "// META:")) continue;
        const kv = std.mem.trim(u8, line[8..], " \r");
        if (!std.mem.startsWith(u8, kv, "global=")) continue;
        var g = std.mem.splitScalar(u8, kv[7..], ',');
        while (g.next()) |name| {
            const n = std.mem.trim(u8, name, " ");
            if (std.mem.eql(u8, n, "window") or std.mem.eql(u8, n, "default")) return true;
        }
        return false;
    }
    return true;
}

const Pool = struct {
    tests: []Test,
    next: std.atomic.Value(usize) = .init(0),
    exe: []const u8,
    timeout_s: u32,
    progress: std.atomic.Value(usize) = .init(0),
};

fn worker(pool: *Pool) void {
    const a = std.heap.smp_allocator;
    while (true) {
        const i = pool.next.fetchAdd(1, .monotonic);
        if (i >= pool.tests.len) return;
        const t = &pool.tests[i];
        if (t.skip != null) {
            t.result.status = .skipped;
            continue;
        }
        var tbuf: [16]u8 = undefined;
        const ts = std.fmt.bufPrint(&tbuf, "{d}", .{pool.timeout_s}) catch "60";
        const r = std.process.run(a, io, .{ .argv = &.{ pool.exe, "--one", t.url_path, ts }, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(16 << 20) }) catch {
            t.result.status = .crashed;
            t.result.stderr = "could not run the child";
            continue;
        };
        t.result = judge(a, r);
        const n = pool.progress.fetchAdd(1, .monotonic) + 1;
        if (n % 200 == 0) std.debug.print("wpt: {d} files run\n", .{n});
    }
}

fn judge(a: std.mem.Allocator, r: std.process.RunResult) Result {
    var res: Result = .{ .stderr = r.stderr };
    switch (r.term) {
        .exited => |code| if (code != 0) {
            res.status = .crashed;
            return res;
        },
        .signal => |sig| {
            res.status = if (sig == .ALRM) .hung else .crashed;
            return res;
        },
        else => {
            res.status = .crashed;
            return res;
        },
    }
    var detail: std.ArrayList(u8) = .empty;
    res.status = .incomplete;
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch continue;
        const arr = switch (parsed.value) {
            .array => |x| x.items,
            else => continue,
        };
        if (arr.len == 0 or arr[0] != .string) continue;
        const tag = arr[0].string;
        if (std.mem.eql(u8, tag, "T") and arr.len >= 4 and arr[1] == .integer) {
            const name = if (arr[2] == .string) arr[2].string else "";
            const msg = if (arr[3] == .string) arr[3].string else "";
            switch (arr[1].integer) {
                0 => res.pass += 1,
                2 => res.timeout += 1,
                3 => res.notrun += 1,
                else => res.fail += 1,
            }
            if (arr[1].integer != 0) {
                const what = switch (arr[1].integer) {
                    1 => "FAIL",
                    2 => "TIMEOUT",
                    3 => "NOTRUN",
                    else => "PRECONDITION_FAILED",
                };
                detail.print(a, "    {s} {s}: {s}\n", .{ what, name[0..@min(name.len, 200)], msg[0..@min(msg.len, 300)] }) catch {};
            }
        } else if (std.mem.eql(u8, tag, "H") and arr.len >= 3 and arr[1] == .integer) {
            const msg = if (arr[2] == .string) arr[2].string else "";
            res.status = switch (arr[1].integer) {
                0 => .ok,
                2 => .harness_timeout,
                else => .harness_error,
            };
            if (arr[1].integer != 0) detail.print(a, "    HARNESS {s}: {s}\n", .{ if (arr[1].integer == 2) "TIMEOUT" else "ERROR", msg[0..@min(msg.len, 400)] }) catch {};
        }
    }
    res.detail = detail.items;
    return res;
}

const Tally = struct {
    files: usize = 0,
    pass: usize = 0,
    fail: usize = 0,
    timeout: usize = 0,
    notrun: usize = 0,
    errored: usize = 0,
    harness_timeouts: usize = 0,
    incomplete: usize = 0,
    skipped: usize = 0,
    crashed: usize = 0,
    hung: usize = 0,
};

const Floor = struct { dir: []const u8, pass: usize, crashed: usize };

fn readFloors(gpa: std.mem.Allocator) ![]Floor {
    var out: std.ArrayList(Floor) = .empty;
    const text = std.Io.Dir.cwd().readFileAlloc(io, floors_path, gpa, .limited(1 << 20)) catch return out.items;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        var f = std.mem.tokenizeAny(u8, line, " \t");
        const dir = f.next() orelse continue;
        const pass = std.fmt.parseInt(usize, f.next() orelse continue, 10) catch continue;
        const crashed = std.fmt.parseInt(usize, f.next() orelse "0", 10) catch 0;
        try out.append(gpa, .{ .dir = dir, .pass = pass, .crashed = crashed });
    }
    return out.items;
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    const gpa = std.heap.smp_allocator;
    var args: std.ArrayList([]const u8) = .empty;
    var ait = std.process.Args.Iterator.init(init.minimal.args);
    while (ait.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    if (args.items.len >= 3 and std.mem.eql(u8, args.items[1], "--one")) {
        // The child: a wall-clock bound of its own (SIGALRM ends it; the
        // parent counts that as a hang).
        const secs: c_uint = if (args.items.len >= 4) std.fmt.parseInt(c_uint, args.items[3], 10) catch 60 else 0;
        if (secs > 0) {
            const act: std.posix.Sigaction = .{ .handler = .{ .handler = onAlarm }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.ALRM, &act, null);
            _ = std.c.alarm(secs);
        }
        return runOne(gpa, args.items[2], @frameAddress());
    }
    const cwd = std.Io.Dir.cwd();
    var root = cwd.openDir(io, root_path, .{}) catch {
        std.debug.print("wpt: cannot open {s}: run tools/fetch-wpt.sh testharness\n", .{root_path});
        return 1;
    };
    defer root.close(io);
    var dirs: std.ArrayList([]const u8) = .empty;
    if (args.items.len > 1) {
        for (args.items[1..]) |a| try dirs.append(gpa, std.mem.trimEnd(u8, a, "/"));
    } else for (default_dirs) |d| try dirs.append(gpa, d);
    const verbose: u8 = if (std.c.getenv("WPT_VERBOSE")) |v| (if (v[0] == '2') 2 else 1) else 0;
    const filter: ?[]const u8 = if (std.c.getenv("WPT_FILTER")) |f| std.mem.span(f) else null;
    const stress = std.c.getenv("WPT_GC_STRESS") != null;
    const timeout_s: u32 = if (std.c.getenv("WPT_TIMEOUT")) |v| std.fmt.parseInt(u32, std.mem.span(v), 10) catch 60 else if (stress) 300 else 60;
    const jobs: usize = if (std.c.getenv("WPT_JOBS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 4 else @max(1, std.Thread.getCpuCount() catch 4);

    // The tests, in path order.
    var tests: std.ArrayList(Test) = .empty;
    for (dirs.items, 0..) |sub, di| {
        var dir = root.openDir(io, sub, .{ .iterate = true }) catch {
            std.debug.print("wpt: cannot open {s}/{s}: run tools/fetch-wpt.sh testharness\n", .{ root_path, sub });
            return 1;
        };
        defer dir.close(io);
        var paths: std.ArrayList([]const u8) = .empty;
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const p = entry.path;
            // Support files live in `resources/` and `support/`.
            if (std.mem.indexOf(u8, p, "resources/") != null or std.mem.indexOf(u8, p, "support/") != null) continue;
            const kind: Kind = if (std.mem.endsWith(u8, p, ".any.js")) .any_js else if (std.mem.endsWith(u8, p, ".window.js")) .window_js else if (std.mem.endsWith(u8, p, ".html") or std.mem.endsWith(u8, p, ".htm") or std.mem.endsWith(u8, p, ".xhtml") or std.mem.endsWith(u8, p, ".xht")) .html else continue;
            _ = kind;
            try paths.append(gpa, try std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub, p }));
        }
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (paths.items) |p| {
            if (filter) |f| if (std.mem.indexOf(u8, p, f) == null) continue;
            const src = root.readFileAlloc(io, p, gpa, .limited(16 << 20)) catch continue;
            const script_test = std.mem.endsWith(u8, p, ".js");
            if (!script_test) {
                // A test is a page that loads the harness.
                if (std.mem.indexOf(u8, src, "/resources/testharness.js") == null) continue;
            } else if (!forWindow(src)) continue;
            const url_base = if (script_test) try std.fmt.allocPrint(gpa, "{s}.html", .{p[0 .. p.len - 3]}) else p;
            var skip = skipReason(p, src);
            // What its own helper scripts need counts too (a helper that
            // loads a `.py` handler); the harness's are not looked at.
            if (skip == null) skip = try helperSkipReason(gpa, root, p, src);
            for (try variantsOf(gpa, src, script_test)) |v| {
                try tests.append(gpa, .{ .url_path = try std.fmt.allocPrint(gpa, "{s}{s}", .{ url_base, v }), .dir = di, .skip = skip });
            }
        }
    }
    const t0 = std.Io.Clock.awake.now(io);
    var pool: Pool = .{ .tests = tests.items, .exe = args.items[0], .timeout_s = timeout_s };
    const n_threads = @min(jobs, @max(1, tests.items.len));
    const threads = try gpa.alloc(std.Thread, n_threads);
    for (threads) |*th| th.* = try std.Thread.spawn(.{}, worker, .{&pool});
    for (threads) |th| th.join();
    const secs = @divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);

    // The tallies, and what verbose asks for.
    const tallies = try gpa.alloc(Tally, dirs.items.len);
    @memset(tallies, .{});
    for (tests.items) |t| {
        const ty = &tallies[t.dir];
        const r = t.result;
        switch (r.status) {
            .skipped => {
                ty.skipped += 1;
                if (verbose >= 2) std.debug.print("  SKIP {s}: {s}\n", .{ t.url_path, t.skip.? });
                continue;
            },
            .crashed => ty.crashed += 1,
            .hung => ty.hung += 1,
            .harness_error => ty.errored += 1,
            .harness_timeout => ty.harness_timeouts += 1,
            .incomplete => ty.incomplete += 1,
            else => {},
        }
        ty.files += 1;
        ty.pass += r.pass;
        ty.fail += r.fail;
        ty.timeout += r.timeout;
        ty.notrun += r.notrun;
        const bad = r.status == .crashed or r.status == .hung or r.status == .incomplete or r.status == .harness_error or r.status == .harness_timeout or r.fail + r.timeout + r.notrun > 0;
        if (verbose >= 1 and bad) {
            std.debug.print("  {s} {s} ({d}/{d})\n", .{ @tagName(r.status), t.url_path, r.pass, r.pass + r.fail + r.timeout + r.notrun });
            std.debug.print("{s}", .{r.detail});
            if (r.status == .crashed or r.status == .hung or verbose >= 2) {
                const tail = r.stderr[r.stderr.len -| 2000..];
                if (tail.len > 0) std.debug.print("    stderr: {s}\n", .{tail});
            }
        }
    }
    var total: Tally = .{};
    for (dirs.items, tallies) |d, ty| {
        std.debug.print("wpt: {s}: {d} files, {d} passed, {d} failed, {d} timed out, {d} not run; {d} harness errors, {d} harness timeouts, {d} incomplete; {d} skipped, {d} crashed, {d} hung\n", .{ d, ty.files, ty.pass, ty.fail, ty.timeout, ty.notrun, ty.errored, ty.harness_timeouts, ty.incomplete, ty.skipped, ty.crashed, ty.hung });
        inline for (std.meta.fields(Tally)) |f| @field(total, f.name) += @field(ty, f.name);
    }
    std.debug.print("wpt: total: {d} files, {d}/{d} subtests passed; {d} skipped, {d} crashed, {d} hung ({d} ms{s})\n", .{ total.files, total.pass, total.pass + total.fail + total.timeout + total.notrun, total.skipped, total.crashed, total.hung, secs, if (stress) ", under GC stress" else "" });
    // The floors: a directory run whole may not pass fewer subtests nor
    // crash or hang in more files than recorded. Under GC stress the
    // biggest files outlast their bound, so only crashes count there.
    var below = false;
    if (stress) {
        if (total.crashed > 0) {
            std.debug.print("wpt: {d} files crashed under GC stress\n", .{total.crashed});
            below = true;
        }
    } else if (filter == null) {
        const floors = try readFloors(gpa);
        for (dirs.items, tallies) |d, ty| for (floors) |f| if (std.mem.eql(u8, f.dir, d)) {
            const bad = ty.crashed + ty.hung;
            if (ty.pass < f.pass or bad > f.crashed) {
                std.debug.print("wpt: {s}: {d} passed, {d} crashed or hung: BELOW the floor of {d} passed, {d} crashed or hung\n", .{ d, ty.pass, bad, f.pass, f.crashed });
                below = true;
            } else std.debug.print("wpt: {s}: {d} passed, floor {d}\n", .{ d, ty.pass, f.pass });
        };
    }
    return if (below) 1 else 0;
}
