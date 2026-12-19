//! The TodoMVC corpus: real framework-built apps (React, Preact, Vue,
//! Svelte, Lit, Angular, jQuery, Backbone, plain ES5/ES6, web
//! components), as their projects ship them prebuilt, loaded through the
//! same `Page` machinery the page domain runs and driven the way a user
//! drives them — focus, typing as key and input events, Enter, clicks,
//! double-clicks, the filter links — then asserted on the DOM they
//! leave. The apps are vendored under `third_party/todomvc/` (see its
//! README for what, from which commit, and their licences).
//!
//! Each app runs twice: plainly, and under stress — a collection and a
//! `Page.reclaim()` between every task, the timing that hid this week's
//! board crashes from the hand-written tests. `TODOMVC_GC_STRESS=1`
//! also collects at every safe point inside them (`Heap.stress`, as
//! `TEST262_GC_STRESS` does for test262); `TODOMVC_ONLY=name` runs one
//! app; `TODOMVC_VERBOSE=1` prints each page's console.
const std = @import("std");
const dom = @import("dom.zig");
const html = @import("html.zig");
const script = @import("script.zig");
const js = @import("../js.zig");
const heapalloc = @import("../heapalloc.zig");
const stylelib = @import("style.zig");
const url = @import("url.zig");
const layout = @import("layout.zig");

/// The viewport the apps are laid out for.
const env_view: stylelib.Env = .{ .width = 1024, .height = 768 };

const NodeId = dom.NodeId;
const Page = script.Page;

const root_dir = "third_party/todomvc";
const origin = "http://todomvc.test";

/// What one app is, beyond the shared TodoMVC markup.
const App = struct {
    /// Its directory under `third_party/todomvc/`.
    dir: []const u8,
    /// The page, under the directory.
    index: []const u8 = "index.html",
    /// It keeps its todos in `localStorage`: a reload brings them back.
    /// None of this commit's apps does (TodoMVC 2.0 keeps them in
    /// memory); the reload is still made, and must come back empty.
    persists: bool = false,
    /// The "All" filter link's href (most say `#/`, jQuery and Lit
    /// `#/all`).
    all_href: []const u8 = "#/",
    /// It lists the newest todo first (the plain ES6 one does).
    newest_first: bool = false,
    /// Where its parts are: TodoMVC's class names, unless it says
    /// otherwise (the web-components one is Speedometer's variant).
    sel: Sel = .{},
};

/// How to find a part of the app: by class, or by tag name.
const Find = struct {
    class: ?[]const u8 = null,
    tag: ?[]const u8 = null,
};

const Sel = struct {
    new_todo: Find = .{ .class = "new-todo" },
    list: Find = .{ .class = "todo-list" },
    item: Find = .{ .tag = "li" },
    label: Find = .{ .tag = "label" },
    toggle: Find = .{ .class = "toggle" },
    destroy: Find = .{ .class = "destroy" },
    edit: Find = .{ .class = "edit" },
    count: Find = .{ .class = "todo-count" },
    clear: Find = .{ .class = "clear-completed" },
    filters: Find = .{ .class = "filters" },
    /// The class an item has while done; null: the app shows it some
    /// other way (its box is still checked).
    completed: ?[]const u8 = "completed",
    editing: []const u8 = "editing",
};

/// What the page domain would be for one load: files from the app's
/// directory, a `localStorage` that outlives the load, the console.
const Host = struct {
    a: std.mem.Allocator,
    app: App,
    /// The store, shared by every load of the same run (a reload).
    store: *Store,
    /// The tab's `sessionStorage`, the host's too (this load's only).
    session: ?Store = null,
    lines: std.ArrayList(u8) = .empty,
    errors: u32 = 0,
    served: std.ArrayList([]u8) = .empty,
    navigated: std.ArrayList(u8) = .empty,
    /// A script's click() on a link, not prevented: the host follows it.
    activated: std.ArrayList(NodeId) = .empty,
    doc: ?*dom.Document = null,
    /// The host's focus: where typed keys go. A click or a script's
    /// `focus()` moves it.
    focus: ?NodeId = null,

    /// The page's own URL (a sheet's base).
    page_url: []const u8 = "",
    /// The user-agent sheet, parsed once per load.
    ua_arena: ?std.heap.ArenaAllocator = null,
    ua: ?stylelib.Sheet = null,

    fn focused(ctx: *anyopaque, id: ?NodeId) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.focus = id;
    }

    /// The cascade over the document as it is now, with its linked
    /// sheets read from the app's directory: what the page would lay
    /// out.
    fn cascade(h: *Host, a: std.mem.Allocator) !stylelib.Styles {
        const doc = h.doc orelse return error.NoDocument;
        if (h.ua == null) {
            h.ua_arena = std.heap.ArenaAllocator.init(h.a);
            h.ua = try stylelib.parseSheet(h.ua_arena.?.allocator(), stylelib.ua_sheet, .user_agent, env_view);
        }
        const loader: stylelib.Loader = .{ .ctx = h, .fetch = loadSheet };
        const sheets = try stylelib.collectDocumentSheetsLoading(a, doc, env_view, h.ua.?, loader);
        return stylelib.compute(a, doc, sheets, env_view);
    }

    fn loadSheet(ctx: *anyopaque, href: []const u8, base: ?[]const u8) ?stylelib.Loader.Loaded {
        const h: *Host = @ptrCast(@alignCast(ctx));
        var ar = std.heap.ArenaAllocator.init(h.a);
        defer ar.deinit();
        const b = url.parse(ar.allocator(), base orelse h.page_url, null) catch return null;
        const u = url.resolve(ar.allocator(), href, &b) catch return null;
        const abs = u.href(ar.allocator()) catch return null;
        const text = h.serveFile(abs) orelse return null;
        // The sheet keeps its URL: a copy the host frees with the load.
        const kept = h.a.dupe(u8, abs) catch return null;
        h.served.append(h.a, kept) catch {
            h.a.free(kept);
            return null;
        };
        return .{ .text = text, .url = kept };
    }

    /// `getComputedStyle`: the property from the cascade.
    fn computed(ctx: *anyopaque, id: NodeId, name: []const u8, buf: []u8) ?[]const u8 {
        const h: *Host = @ptrCast(@alignCast(ctx));
        var ar = std.heap.ArenaAllocator.init(h.a);
        defer ar.deinit();
        const styles = h.cascade(ar.allocator()) catch return null;
        if (id >= styles.computed.len) return null;
        return stylelib.propertyText(styles.get(id), name, buf);
    }

    fn deinit(h: *Host) void {
        if (h.session) |*x| x.deinit();
        if (h.ua_arena) |*ar| ar.deinit();
        for (h.served.items) |t| h.a.free(t);
        h.served.deinit(h.a);
        h.lines.deinit(h.a);
        h.navigated.deinit(h.a);
        h.activated.deinit(h.a);
    }

    /// The file a URL names under the app's directory, or null.
    fn serveFile(h: *Host, abs_url: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, abs_url, origin ++ "/")) return null;
        const end = std.mem.indexOfAny(u8, abs_url, "?#") orelse abs_url.len;
        const path = abs_url[origin.len + 1 .. end];
        if (path.len == 0 or std.mem.indexOf(u8, path, "..") != null) return null;
        var pbuf: [512]u8 = undefined;
        const full = std.fmt.bufPrint(&pbuf, root_dir ++ "/{s}", .{path}) catch return null;
        const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, h.a, .limited(4 << 20)) catch return null;
        h.served.append(h.a, text) catch {
            h.a.free(text);
            return null;
        };
        return text;
    }

    fn log(ctx: *anyopaque, level: script.Level, text: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        if (level == .err) h.errors += 1;
        h.lines.appendSlice(h.a, @tagName(level)) catch {};
        h.lines.append(h.a, ':') catch {};
        h.lines.appendSlice(h.a, text) catch {};
        h.lines.append(h.a, '\n') catch {};
    }

    fn fetch(ctx: *anyopaque, abs_url: []const u8) ?[]const u8 {
        const h: *Host = @ptrCast(@alignCast(ctx));
        return h.serveFile(abs_url);
    }

    fn request(ctx: *anyopaque, _: std.mem.Allocator, abs_url: []const u8, _: bool, _: []const u8, _: []const u8, out: *script.Response) bool {
        const h: *Host = @ptrCast(@alignCast(ctx));
        out.url = abs_url;
        const text = h.serveFile(abs_url) orelse {
            out.status = 404;
            out.content_type = "text/plain";
            out.body = "no such file";
            return true;
        };
        out.status = 200;
        out.content_type = contentType(abs_url);
        out.body = text;
        return true;
    }

    /// Every element is a nominal box: these apps measure nothing.
    fn rect(_: *anyopaque, id: NodeId) ?[4]f64 {
        return .{ 8, 8 + 30 * @as(f64, @floatFromInt(id)), 100, 20 };
    }

    fn navigate(ctx: *anyopaque, abs_url: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.navigated.appendSlice(h.a, abs_url) catch {};
        h.navigated.append(h.a, ';') catch {};
    }

    fn activate(ctx: *anyopaque, id: NodeId) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.activated.append(h.a, id) catch {};
    }

    fn storage(ctx: *anyopaque, op: script.StorageOp, session: bool, key: []const u8, value: []const u8, buf: []u8) script.StorageResult {
        const h: *Host = @ptrCast(@alignCast(ctx));
        if (session) {
            if (h.session == null) h.session = .{ .a = h.a };
            return h.session.?.op(op, key, value, buf);
        }
        return h.store.op(op, key, value, buf);
    }
};

fn contentType(abs_url: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, abs_url, "?#") orelse abs_url.len;
    const p = abs_url[0..end];
    if (std.mem.endsWith(u8, p, ".js")) return "text/javascript";
    if (std.mem.endsWith(u8, p, ".css")) return "text/css";
    if (std.mem.endsWith(u8, p, ".html")) return "text/html";
    if (std.mem.endsWith(u8, p, ".json")) return "application/json";
    return "application/octet-stream";
}

/// `localStorage` for one origin, kept across loads.
const Store = struct {
    a: std.mem.Allocator,
    items: std.ArrayList([2][]u8) = .empty,

    fn deinit(s: *Store) void {
        for (s.items.items) |kv| {
            s.a.free(kv[0]);
            s.a.free(kv[1]);
        }
        s.items.deinit(s.a);
    }

    fn op(s: *Store, o: script.StorageOp, key: []const u8, value: []const u8, buf: []u8) script.StorageResult {
        var found: ?usize = null;
        for (s.items.items, 0..) |kv, i| if (std.mem.eql(u8, kv[0], key)) {
            found = i;
        };
        switch (o) {
            .get => {
                const i = found orelse return .none;
                const v = s.items.items[i][1];
                if (v.len > buf.len) return .none;
                @memcpy(buf[0..v.len], v);
                return .{ .text = buf[0..v.len] };
            },
            .set => {
                if (key.len + value.len > 64 << 10) return .quota;
                const v = s.a.dupe(u8, value) catch return .quota;
                if (found) |i| {
                    s.a.free(s.items.items[i][1]);
                    s.items.items[i][1] = v;
                } else {
                    const k = s.a.dupe(u8, key) catch return .quota;
                    s.items.append(s.a, .{ k, v }) catch return .quota;
                }
                return .ok;
            },
            .remove => {
                if (found) |i| {
                    const kv = s.items.orderedRemove(i);
                    s.a.free(kv[0]);
                    s.a.free(kv[1]);
                }
                return .ok;
            },
            .clear => {
                for (s.items.items) |kv| {
                    s.a.free(kv[0]);
                    s.a.free(kv[1]);
                }
                s.items.clearRetainingCapacity();
                return .ok;
            },
            .key_at => {
                const n = std.fmt.parseInt(usize, key, 10) catch return .none;
                if (n >= s.items.items.len) return .none;
                const k = s.items.items[n][0];
                if (k.len > buf.len) return .none;
                @memcpy(buf[0..k.len], k);
                return .{ .text = buf[0..k.len] };
            },
            .length => return .{ .count = @intCast(s.items.items.len) },
            .cookie_enabled => return .{ .count = 0 },
            .cookie_get => return .{ .text = buf[0..0] },
            .cookie_set => return .ok,
            .usage => return .{ .count = 0 },
        }
    }
};

fn env(name: []const u8) ?[]const u8 {
    return std.testing.environ.getPosix(name);
}

var fake_now: f64 = 0;
/// The incremental layouts the apps' steps checked, and the subtrees
/// they copied (`Load.checkLayout`).
var layout_checks: usize = 0;
var layout_copied: usize = 0;
fn now() f64 {
    return fake_now;
}

/// One load of an app: its document on a `heapalloc` heap and the
/// script engine's bookkeeping on another, the sizes the page domain
/// gives them, so a free of what a heap never gave faults here as on
/// the board.
const Load = struct {
    a: std.mem.Allocator,
    stress: bool,
    host: Host,
    markup: []u8,
    doc_buf: []align(16) u8,
    doc_heap: heapalloc.Allocator,
    meta_buf: []align(16) u8,
    meta_heap: heapalloc.Allocator,
    region: []align(16) u8,
    vm: js.vm.Vm,
    doc: *dom.Document,
    page: Page,
    url_buf: [256]u8 = undefined,
    /// The last cascade (`styles`), kept until the page changes.
    style_arena: std.heap.ArenaAllocator = undefined,
    styled: ?stylelib.Styles = null,
    /// The incremental layout's check (`checkLayout`): the layouts made
    /// from the one before as the app is driven, each compared box for
    /// box with one from scratch; in an arena of their own.
    lay_arena: ?std.heap.ArenaAllocator = null,
    last_layout: ?*layout.Layout = null,
    lay_fonts: layout.FixedFonts = .{},

    fn open(l: *Load, a: std.mem.Allocator, app: App, store: *Store, stress: bool) !void {
        var pbuf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, root_dir ++ "/{s}/{s}", .{ app.dir, app.index });
        try l.openMarkup(a, app, store, stress, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1 << 20)));
    }

    /// A load of `markup` (the load owns it) at the app's URL.
    fn openMarkup(l: *Load, a: std.mem.Allocator, app: App, store: *Store, stress: bool, markup: []u8) !void {
        l.a = a;
        l.stress = stress;
        l.host = .{ .a = a, .app = app, .store = store };
        l.markup = markup;
        l.styled = null;
        l.lay_arena = null;
        l.last_layout = null;
        l.doc_buf = try a.alignedAlloc(u8, .@"16", 16 << 20);
        l.doc_heap = heapalloc.Allocator.init(l.doc_buf);
        l.meta_buf = try a.alignedAlloc(u8, .@"16", 32 << 20);
        l.meta_heap = heapalloc.Allocator.init(l.meta_buf);
        l.region = try a.alignedAlloc(u8, .@"16", 24 << 20);
        l.doc = try html.parse(l.doc_heap.allocator(), l.markup, .{ .scripting = true });
        l.host.doc = l.doc;
        try l.vm.initWith(l.region, l.meta_heap.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = l.meta_buf.len / 8 });
        l.vm.host_now = now;
        l.vm.step_limit = 2_000_000_000;
        if (stress and env("TODOMVC_GC_STRESS") != null) l.vm.heap.stress = true;
        try l.page.init(&l.vm, l.doc, l.meta_heap.allocator(), .{
            .ctx = &l.host,
            .log = Host.log,
            .fetch = Host.fetch,
            .request = Host.request,
            .rect = Host.rect,
            .navigate = Host.navigate,
            .activate = Host.activate,
            .storage = Host.storage,
            .focused = Host.focused,
            .computed = Host.computed,
        });
        l.page.setViewport(1024, 768);
        const page_url = try std.fmt.bufPrint(&l.url_buf, origin ++ "/{s}/{s}", .{ app.dir, app.index });
        l.host.page_url = page_url;
        try l.page.setUrl(page_url);
        l.page.log_caught = false;
    }

    fn close(l: *Load) void {
        if (l.lay_arena) |*la| la.deinit();
        l.lay_arena = null;
        l.last_layout = null;
        if (l.styled != null) l.style_arena.deinit();
        l.styled = null;
        l.page.deinit();
        l.vm.deinit();
        l.host.deinit();
        l.a.free(l.region);
        l.a.free(l.meta_buf);
        l.a.free(l.doc_buf);
        l.a.free(l.markup);
    }

    /// Between tasks: under stress, a collection and a reclaim.
    fn between(l: *Load) void {
        if (!l.stress) return;
        l.vm.heap.collect();
        _ = l.page.reclaim();
    }

    /// Run the page's scripts, then its loop until it is quiet.
    /// `TODOMVC_EVENTS=1` logs every user event the page hears first.
    fn start(l: *Load) void {
        if (env("TODOMVC_EVENTS") != null) l.page.runSource(
            \\['focus','blur','focusin','focusout','keydown','keyup','beforeinput','input','change','click','dblclick','hashchange','popstate'].forEach(function (t) {
            \\  window.addEventListener(t, function (e) { var x = e.target; console.log('event ' + t + ' at ' + (x && x.nodeType === 1 ? x.tagName + '.' + x.className : String(x)) + (x && 'value' in x ? ' value=' + JSON.stringify(x.value) : '') + ' active=' + (document.activeElement && document.activeElement.tagName + '.' + document.activeElement.className)); }, true);
            \\});
        , "events");
        l.page.runScripts();
        l.between();
        l.settle();
    }

    /// The loop: every task due within a second of page time, each on
    /// its own turn, the clock jumping to it.
    fn settle(l: *Load) void {
        const until = fake_now + 1000;
        var turns: usize = 0;
        while (l.page.nextDue()) |due| : (turns += 1) {
            if (due > until or turns > 10_000) break;
            fake_now = @max(fake_now + 1, due);
            _ = l.page.runDue(fake_now);
            l.between();
        }
        fake_now += 16;
        l.checkLayout() catch |e| std.debug.panic("todomvc: the incremental layout check failed: {s}", .{@errorName(e)});
    }

    /// The page as it is now laid out from the layout before
    /// (`layout.layoutDocumentFrom`) and from scratch, compared box for
    /// box: every user step of every app is a change the incremental
    /// layout must follow.
    fn checkLayout(l: *Load) !void {
        if (l.stress or timing) return;
        if (l.lay_arena == null) l.lay_arena = std.heap.ArenaAllocator.init(l.a);
        const a = l.lay_arena.?.allocator();
        const st = try a.create(stylelib.Styles);
        st.* = try l.host.cascade(a);
        const inc = try layout.layoutDocumentFrom(a, l.doc, st, l.lay_fonts.fonts(), null, 1024, 768, l.last_layout);
        const fresh = try layout.layoutDocumentWith(a, l.doc, st, l.lay_fonts.fonts(), null, 1024, 768);
        var buf: [600]u8 = undefined;
        if (layout.firstDifference(inc, fresh, &buf)) |d| {
            std.debug.print("todomvc {s}: the incremental layout differs from scratch: {s}\n", .{ l.host.app.dir, d });
            return error.TestUnexpectedResult;
        }
        layout_checks += 1;
        layout_copied += inc.inc.reused;
        l.last_layout = inc;
    }

    // ------------------------------------------------- what a user does

    /// The host moves the focus (a click on it, Tab): the page fires
    /// the focus events.
    fn setFocus(l: *Load, id: ?NodeId) void {
        l.host.focus = id;
        l.page.moveFocus(id);
        l.between();
    }

    /// The field the user clicks into to type.
    fn focusOn(l: *Load, id: NodeId) !void {
        try l.click(id);
        if (l.host.focus != id) {
            std.debug.print("todomvc {s}: a click did not focus the field\n", .{l.host.app.dir});
            return error.TestUnexpectedResult;
        }
    }

    /// What the page host lets a click focus (`isFocusable` there).
    fn hostFocusable(l: *Load, id: NodeId) bool {
        const d = l.doc;
        if (d.get(id).kind != .element) return false;
        if (d.isHtml(id, "a")) return d.hasAttr(id, "href");
        return d.isHtml(id, "input") or d.isHtml(id, "button") or d.isHtml(id, "select") or d.isHtml(id, "textarea");
    }

    /// Type `text` into the focused field as the page host does: for
    /// each character keydown (and keypress), beforeinput, the value
    /// changed, input, keyup.
    fn typeText(l: *Load, text: []const u8) !void {
        const f = l.host.focus orelse return error.NoFocus;
        for (text) |c| {
            const k = script.keyFromByte(c);
            if (l.page.fireKeyDown(f, k)) {
                if (l.page.fireBeforeInput(f, k.key, "insertText")) {
                    const old = l.doc.controlValue(f) orelse "";
                    const next = try l.a.alloc(u8, old.len + 1);
                    defer l.a.free(next);
                    @memcpy(next[0..old.len], old);
                    next[old.len] = c;
                    try l.doc.setControlValue(f, next);
                    l.page.fireTextInput(f, k.key, "insertText");
                }
            }
            l.page.fireKeyUp(f, k);
            l.between();
        }
        l.settle();
    }

    /// Select the field's text and delete it, as Ctrl-A then Backspace.
    fn clearField(l: *Load) !void {
        const f = l.host.focus orelse return error.NoFocus;
        const k = script.keyFromByte(8);
        if (l.page.fireKeyDown(f, k)) {
            if (l.page.fireBeforeInput(f, null, "deleteContentBackward")) {
                try l.doc.setControlValue(f, "");
                l.page.fireTextInput(f, null, "deleteContentBackward");
            }
        }
        l.page.fireKeyUp(f, k);
        l.between();
        l.settle();
    }

    /// Enter in the focused field: keydown, then (not prevented) the
    /// field commits its value and its form, if any, is submitted
    /// implicitly; keyup.
    fn pressEnter(l: *Load) !void {
        const f = l.host.focus orelse return error.NoFocus;
        const k = script.keyFromByte('\n');
        if (l.page.fireKeyDown(f, k)) {
            l.page.commitField(f);
            l.between();
            var up = l.doc.get(f).parent;
            while (up) |u| : (up = l.doc.get(u).parent) if (l.doc.isHtml(u, "form")) {
                if (l.page.fireSubmit(u)) return error.FormWouldSubmit;
                break;
            };
        }
        l.between();
        if (l.host.focus) |now_focus| l.page.fireKeyUp(now_focus, k);
        l.between();
        l.settle();
    }

    /// A click as the page host makes one: the event (the page toggles
    /// a box itself), then (not prevented) the focus moves to what
    /// takes it and a link is followed.
    fn click(l: *Load, id: NodeId) !void {
        return l.clickCounted(id, 1);
    }

    /// The press moves the focus, then the click (`count` in a quick
    /// succession); a link not prevented is followed.
    fn clickCounted(l: *Load, id: NodeId, count: u32) !void {
        var target: ?NodeId = id;
        while (target) |t| : (target = l.doc.flatParent(t)) if (l.hostFocusable(t)) break;
        if (target != l.host.focus) l.setFocus(target);
        const go_on = l.page.clickCounted(id, count);
        l.between();
        if (go_on) if (l.linkOf(id)) |href| try l.follow(href);
        l.settle();
    }

    /// Two clicks 120 ms apart, then `dblclick`, as the page host makes
    /// a double click of them.
    fn dblclick(l: *Load, id: NodeId) !void {
        try l.click(id);
        fake_now += 120;
        try l.clickCounted(id, 2);
        _ = l.page.dblclick(id);
        l.between();
        l.settle();
    }

    fn linkOf(l: *Load, from: NodeId) ?[]const u8 {
        var id = from;
        while (true) {
            if (l.doc.isHtml(id, "a")) if (l.doc.getAttr(id, "href")) |href| return href;
            id = l.doc.flatParent(id) orelse return null;
        }
    }

    /// A link the user followed: a fragment of this document is the
    /// page's own (no load), anything else would load.
    fn follow(l: *Load, href: []const u8) !void {
        if (!l.page.followFragment(href)) return error.LinkWouldLoad;
        l.between();
    }

    // ---------------------------------------------- what the user sees

    /// The first element `f` names in shadow-including tree order under
    /// `root` (into the components, as a user's eye goes).
    fn find(l: *Load, root: NodeId, f: Find) ?NodeId {
        var w = l.doc.shadowWalk(root);
        while (w.next()) |id| {
            if (id != root and l.matches(id, f)) return id;
        }
        return null;
    }

    fn matches(l: *Load, id: NodeId, f: Find) bool {
        if (l.doc.get(id).kind != .element) return false;
        if (f.tag) |t| if (!std.mem.eql(u8, l.doc.get(id).name, t)) return false;
        if (f.class) |c| if (!hasClass(l.doc, id, c)) return false;
        return true;
    }

    fn mustFind(l: *Load, root: NodeId, f: Find) !NodeId {
        return l.find(root, f) orelse {
            std.debug.print("todomvc {s}: no element {s}{s}\n", .{ l.host.app.dir, f.tag orelse "", f.class orelse "" });
            return error.TestUnexpectedResult;
        };
    }

    /// The element with `id`, shadow trees included.
    fn byId(l: *Load, id: []const u8) ?NodeId {
        var w = l.doc.shadowWalk(dom.document_id);
        while (w.next()) |n| if (l.doc.get(n).kind == .element) if (l.doc.getAttr(n, "id")) |v| if (std.mem.eql(u8, v, id)) return n;
        return null;
    }

    fn sel(l: *Load) Sel {
        return l.host.app.sel;
    }

    /// The list's items as the user sees them: its `li`s that are
    /// connected and not hidden.
    fn items(l: *Load, out: []NodeId) ![]NodeId {
        const list = l.find(dom.document_id, l.sel().list) orelse return out[0..0];
        var n: usize = 0;
        var w = l.doc.shadowWalk(list);
        while (w.next()) |id| {
            if (id == list or !l.matches(id, l.sel().item)) continue;
            if (l.hidden(id)) continue;
            if (n == out.len) return error.TooManyItems;
            out[n] = id;
            n += 1;
        }
        return out[0..n];
    }

    /// The cascade as the page would lay out now: made again only when
    /// the page says its document or sheets changed (as the page host
    /// asks `takeDirty`).
    fn styles(l: *Load) !*const stylelib.Styles {
        const dirty = l.page.takeDirty();
        const sheets_dirty = l.page.takeSheetsDirty();
        if (l.styled == null or dirty or sheets_dirty) {
            if (l.styled) |_| l.style_arena.deinit();
            l.styled = null;
            l.style_arena = std.heap.ArenaAllocator.init(l.a);
            l.styled = try l.host.cascade(l.style_arena.allocator());
        }
        return &l.styled.?;
    }

    /// Not rendered: `display: none` by the cascade — the app's own
    /// sheets, linked, inline and adopted — on it or a flat-tree
    /// ancestor, or a host child no slot takes.
    fn hidden(l: *Load, from: NodeId) bool {
        const st = l.styles() catch return false;
        var id: ?NodeId = from;
        while (id) |i| : (id = l.doc.flatParent(i)) {
            if (i == dom.document_id) return false;
            if (l.doc.get(i).kind != .element) continue;
            if (i < st.computed.len and st.get(i).display == .none) return true;
        }
        // Climbing ended short of the document: not in the flat tree.
        return true;
    }

    /// The items' labels, joined with '|'.
    fn listText(l: *Load, buf: []u8) ![]const u8 {
        var ids: [16]NodeId = undefined;
        var w = std.Io.Writer.fixed(buf);
        for (try l.items(&ids), 0..) |li, i| {
            if (i > 0) try w.writeByte('|');
            const label = try l.mustFind(li, l.sel().label);
            var ar = std.heap.ArenaAllocator.init(l.a);
            defer ar.deinit();
            const t = try l.doc.textContent(label, ar.allocator());
            try w.writeAll(std.mem.trim(u8, t, " \n\t"));
        }
        return w.buffered();
    }

    /// The footer's count as shown, spaces folded ("2 items left").
    fn countText(l: *Load, buf: []u8) ![]const u8 {
        const c = l.find(dom.document_id, l.sel().count) orelse return "";
        if (l.hidden(c)) return "";
        var ar = std.heap.ArenaAllocator.init(l.a);
        defer ar.deinit();
        const t = try l.doc.textContent(c, ar.allocator());
        var w = std.Io.Writer.fixed(buf);
        var it = std.mem.tokenizeAny(u8, t, " \n\t");
        var first = true;
        while (it.next()) |word| {
            if (!first) try w.writeByte(' ');
            first = false;
            try w.writeAll(word);
        }
        return w.buffered();
    }

    /// The list shows these titles, given in the order they were added.
    fn expectList(l: *Load, want: []const []const u8) !void {
        var wbuf: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&wbuf);
        for (0..want.len) |i| {
            if (i > 0) try w.writeByte('|');
            try w.writeAll(want[if (l.host.app.newest_first) want.len - 1 - i else i]);
        }
        var buf: [512]u8 = undefined;
        const got = try l.listText(&buf);
        if (!std.mem.eql(u8, got, w.buffered())) {
            std.debug.print("todomvc {s}: list is \"{s}\", want \"{s}\" at {s}\n{s}", .{ l.host.app.dir, got, w.buffered(), l.page.url, l.host.lines.items });
            l.dump();
            return error.TestUnexpectedResult;
        }
    }

    /// The list's markup, for a failure's report.
    fn dump(l: *Load) void {
        var ar = std.heap.ArenaAllocator.init(l.a);
        defer ar.deinit();
        var out: std.ArrayList(u8) = .empty;
        const list = l.find(dom.document_id, l.sel().list) orelse return;
        html.serialize(ar.allocator(), l.doc, list, &out) catch return;
        std.debug.print("{s}\n", .{out.items[0..@min(out.items.len, 4000)]});
    }

    fn expectCount(l: *Load, want: []const u8) !void {
        var buf: [128]u8 = undefined;
        // React's and Preact's say "3 items left!".
        const got = std.mem.trimEnd(u8, try l.countText(&buf), "!");
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("todomvc {s}: count is \"{s}\", want \"{s}\"\n{s}", .{ l.host.app.dir, got, want, l.host.lines.items });
            return error.TestUnexpectedResult;
        }
    }

    /// The shown item whose label reads `title`.
    fn item(l: *Load, title: []const u8) !NodeId {
        var ids: [16]NodeId = undefined;
        for (try l.items(&ids)) |li| {
            const label = l.find(li, l.sel().label) orelse continue;
            var ar = std.heap.ArenaAllocator.init(l.a);
            defer ar.deinit();
            const t = try l.doc.textContent(label, ar.allocator());
            if (std.mem.eql(u8, std.mem.trim(u8, t, " \n\t"), title)) return li;
        }
        std.debug.print("todomvc {s}: no item \"{s}\" shown\n{s}", .{ l.host.app.dir, title, l.host.lines.items });
        return error.TestUnexpectedResult;
    }

    fn filterLink(l: *Load, href: []const u8) !NodeId {
        const filters = try l.mustFind(dom.document_id, l.sel().filters);
        var w = l.doc.shadowWalk(filters);
        while (w.next()) |id| if (l.doc.isHtml(id, "a")) if (l.doc.getAttr(id, "href")) |h| if (std.mem.eql(u8, h, href)) return id;
        std.debug.print("todomvc {s}: no filter link {s}\n", .{ l.host.app.dir, href });
        return error.TestUnexpectedResult;
    }

    fn expectClean(l: *Load) !void {
        if (l.host.errors != 0 or l.page.script_errors != 0) {
            std.debug.print("todomvc {s}: {d} error lines, {d} script errors\n{s}", .{ l.host.app.dir, l.host.errors, l.page.script_errors, l.host.lines.items });
            return error.TestUnexpectedResult;
        }
    }
};

fn hasClass(d: *const dom.Document, id: NodeId, cls: []const u8) bool {
    const v = d.getAttr(id, "class") orelse return false;
    var it = std.mem.tokenizeAny(u8, v, " \t\r\n\x0c");
    while (it.next()) |t| if (std.mem.eql(u8, t, cls)) return true;
    return false;
}

/// The whole session: add three, complete one, filter, edit, delete,
/// clear completed, reload.
fn runApp(app: App, stress: bool) !void {
    if (env("TODOMVC_ONLY")) |only| if (!std.mem.eql(u8, only, app.dir)) return;
    const checks0 = layout_checks;
    const copied0 = layout_copied;
    defer if (!stress and !timing) std.debug.print("todomvc {s}: {d} incremental layouts compared with layouts from scratch, 0 differ ({d} subtrees copied)\n", .{ app.dir, layout_checks - checks0, layout_copied - copied0 });
    const a = std.testing.allocator;
    var store: Store = .{ .a = a };
    defer store.deinit();
    const l = try a.create(Load);
    defer a.destroy(l);
    fake_now = 0;
    try l.open(a, app, &store, stress);
    // The collector reads the native stack up to the embedder's entry.
    l.vm.heap.stack_hi = @frameAddress();
    var open = true;
    defer if (open) l.close();
    l.start();
    defer if (env("TODOMVC_VERBOSE") != null) std.debug.print("todomvc {s}:\n{s}", .{ app.dir, l.host.lines.items });

    const s = app.sel;
    // Three todos, typed and entered.
    const input = try l.mustFind(dom.document_id, s.new_todo);
    try l.focusOn(input);
    for ([_][]const u8{ "buy milk", "walk the dog", "write tests" }) |t| {
        try l.typeText(t);
        try l.pressEnter();
    }
    try l.expectList(&.{ "buy milk", "walk the dog", "write tests" });
    try l.expectCount("3 items left");
    try std.testing.expectEqualStrings("", l.doc.controlValue(input) orelse "");

    // The second one done.
    try l.click(try l.mustFind(try l.item("walk the dog"), s.toggle));
    {
        const li = try l.item("walk the dog");
        if (s.completed) |c| try std.testing.expect(hasClass(l.doc, li, c));
        try std.testing.expect(l.doc.isChecked(try l.mustFind(li, s.toggle)));
        if (s.completed) |c| try std.testing.expect(!hasClass(l.doc, try l.item("buy milk"), c));
        try std.testing.expect(!l.doc.isChecked(try l.mustFind(try l.item("buy milk"), s.toggle)));
        try l.expectCount("2 items left");
    }

    // The filters.
    try l.click(try l.filterLink("#/active"));
    try l.expectList(&.{ "buy milk", "write tests" });
    try l.click(try l.filterLink("#/completed"));
    try l.expectList(&.{"walk the dog"});
    try l.click(try l.filterLink(app.all_href));
    try l.expectList(&.{ "buy milk", "walk the dog", "write tests" });

    // Edit one: double-click its label, retype, Enter.
    try l.dblclick(try l.mustFind(try l.item("buy milk"), s.label));
    {
        const li = try l.item("buy milk");
        try std.testing.expect(hasClass(l.doc, li, s.editing));
        const edit = try l.mustFind(li, s.edit);
        if (l.host.focus != edit) try l.focusOn(edit);
        try l.clearField();
        try l.typeText("buy oat milk");
        try l.pressEnter();
        try l.expectList(&.{ "buy oat milk", "walk the dog", "write tests" });
        try std.testing.expect(!hasClass(l.doc, try l.item("buy oat milk"), s.editing));
    }

    // Delete one; clear the completed one.
    try l.click(try l.mustFind(try l.item("write tests"), s.destroy));
    try l.expectList(&.{ "buy oat milk", "walk the dog" });
    try l.expectCount("1 item left");
    try l.click(try l.mustFind(dom.document_id, s.clear));
    try l.expectList(&.{"buy oat milk"});
    try l.expectCount("1 item left");
    try l.expectClean();

    // Reload, with the same `localStorage`: what was stored comes back;
    // an app that keeps its todos in memory starts empty.
    l.close();
    open = false;
    try l.open(a, app, &store, stress);
    open = true;
    l.vm.heap.stack_hi = @frameAddress();
    l.start();
    if (app.persists) {
        try l.expectList(&.{"buy oat milk"});
        try l.expectCount("1 item left");
    } else try l.expectList(&.{});
    try l.expectClean();
}

const apps = [_]App{
    .{ .dir = "javascript-es6", .newest_first = true },
    .{ .dir = "javascript-es5" },
    .{ .dir = "jquery", .all_href = "#/all" },
    .{ .dir = "backbone" },
    .{ .dir = "react" },
    .{ .dir = "preact" },
    .{ .dir = "vue" },
    .{ .dir = "svelte" },
    .{ .dir = "lit", .all_href = "#/all" },
    .{ .dir = "angular" },
    .{ .dir = "web-components", .sel = .{
        .new_todo = .{ .class = "new-todo-input" },
        .item = .{ .class = "todo-item" },
        .label = .{ .class = "todo-item-text" },
        .toggle = .{ .class = "toggle-todo-input" },
        .destroy = .{ .class = "remove-todo-button" },
        .edit = .{ .class = "edit-todo-input" },
        .count = .{ .class = "todo-status" },
        .clear = .{ .class = "clear-completed-button" },
        .filters = .{ .class = "filter-list" },
        .completed = null,
    } },
};

test "todomvc: javascript-es6" {
    try runApp(apps[0], false);
}
test "todomvc: javascript-es5" {
    try runApp(apps[1], false);
}
test "todomvc: jquery" {
    try runApp(apps[2], false);
}
test "todomvc: backbone" {
    try runApp(apps[3], false);
}
test "todomvc: react" {
    try runApp(apps[4], false);
}
test "todomvc: preact" {
    try runApp(apps[5], false);
}
test "todomvc: vue" {
    try runApp(apps[6], false);
}
test "todomvc: svelte" {
    try runApp(apps[7], false);
}
test "todomvc: lit" {
    try runApp(apps[8], false);
}
test "todomvc: angular" {
    try runApp(apps[9], false);
}
test "todomvc: web-components" {
    try runApp(apps[10], false);
}

/// The timing mode (`TODOMVC_TIMES=N`, `zig build todomvc-bench`): each
/// app's whole session — two loads, the typing, clicks, edits and
/// filters above — run N times without the layout check, the best time
/// printed as the machine's `bench` command prints its rows. The repo's
/// standing framework benchmark: Speedometer's shape, its apps vendored.
var timing = false;

fn monoMs() f64 {
    return @as(f64, @floatFromInt(std.Io.Clock.awake.now(std.testing.io).nanoseconds)) / 1e6;
}

test "todomvc bench: every app" {
    const times_text = env("TODOMVC_TIMES") orelse return;
    const times = std.fmt.parseInt(usize, times_text, 10) catch 3;
    timing = true;
    defer timing = false;
    var total: f64 = 0;
    for (apps) |app| {
        if (env("TODOMVC_ONLY")) |only| if (!std.mem.eql(u8, only, app.dir)) continue;
        var best: f64 = std.math.inf(f64);
        var k: usize = 0;
        while (k < times) : (k += 1) {
            const t0 = monoMs();
            try runApp(app, false);
            best = @min(best, monoMs() - t0);
        }
        total += best;
        std.debug.print("bench: web todomvc-{s} {d:.1} ms\n", .{ app.dir, best });
    }
    std.debug.print("bench: web todomvc-all {d:.1} ms\n", .{total});
}

// Under stress: a collection and a reclaim between every task.
test "todomvc stress: every app" {
    for (apps) |app| try runApp(app, true);
}

// ------------------------------------------------- the engine's own tests
//
// Each gap an app found, alone: a page of a few lines through the same
// load, its console compared.

/// Load `markup`, run its scripts and loop, let `drive` act as the user,
/// and return the console (the caller frees it).
fn probe(markup: []const u8, drive: ?*const fn (l: *Load) anyerror!void) ![]u8 {
    const a = std.testing.allocator;
    var store: Store = .{ .a = a };
    defer store.deinit();
    const l = try a.create(Load);
    defer a.destroy(l);
    fake_now = 0;
    try l.openMarkup(a, .{ .dir = "probe" }, &store, false, try a.dupe(u8, markup));
    defer l.close();
    l.vm.heap.stack_hi = @frameAddress();
    l.start();
    if (drive) |d| try d(l);
    return a.dupe(u8, l.host.lines.items);
}

fn expectProbe(markup: []const u8, drive: ?*const fn (l: *Load) anyerror!void, want: []const u8) !void {
    const got = try probe(markup, drive);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "todomvc engine: a class's own name is bound before its static fields run" {
    try expectProbe(
        \\<script>
        \\var X = (() => { class e { static a = e; static b = function () { return new e(); }; static { this.c = e; } } return e; })();
        \\console.log(X.a === X, X.c === X, X.b() instanceof X);
        \\let Y = class Z { static q = Z; }; console.log(Y.q === Y);
        \\</script>
    , null,
        \\log:true true true
        \\log:true
        \\
    );
}

test "todomvc engine: a return through a finally leaves the try block's scope first" {
    // Angular's ComponentFactory.create: `try { let c…; return () => c }
    // finally { E(a) }` — the finally read the block's slots for its
    // own names and the page died on an index out of bounds.
    try expectProbe(
        \\<script>
        \\var out = [];
        \\let m1 = 'm1', m2 = 'm2', m3 = 'm3';
        \\function f(t, n) { let a = m1; try { let c = t, u = n; return () => c + u + a; } finally { out.push(m2 + a); } }
        \\out.push(f(1, 2)());
        \\function g(t) { try { let c = t; if (t) return () => c; } finally { out.push(m3); } return null; }
        \\out.push(g(5)());
        \\function h() { for (const k of [1]) { let z = k; try { let y = z; return () => y; } finally { out.push('h' + z); } } }
        \\out.push(h()());
        \\console.log(out.join(' '));
        \\</script>
    , null,
        \\log:m2m1 3m1 m3 5 h1 1
        \\
    );
}

test "todomvc engine: focus() and blur() fire the focus events, and activeElement follows" {
    try expectProbe(
        \\<input id="a"><input id="b"><div id="d" tabindex="0"></div><span id="s"></span>
        \\<div id="host"></div>
        \\<script>
        \\document.querySelectorAll('[id]').forEach(function (e) { window[e.id] = e; }); var log = [];
        \\['focus', 'blur', 'focusin', 'focusout'].forEach(function (t) {
        \\  document.addEventListener(t, function (e) { log.push(t + ':' + e.target.id + ':' + (e.relatedTarget ? e.relatedTarget.id : '-') + ':' + document.activeElement.id + ':' + (e instanceof FocusEvent)); }, true);
        \\});
        \\a.focus(); b.focus(); s.focus(); d.focus(); d.blur();
        \\console.log(log.join(' '));
        \\console.log(document.activeElement === document.body, 'onfocus' in a);
        \\var sr = host.attachShadow({ mode: 'open' }); sr.innerHTML = '<input id="inner">';
        \\sr.getElementById('inner').focus();
        \\console.log(document.activeElement === host, sr.activeElement.id);
        \\</script>
    , null,
        \\log:focus:a:-:a:true focusin:a:-:a:true blur:a:b::true focusout:a:b::true focus:b:a:b:true focusin:b:a:b:true blur:b:d::true focusout:b:d::true focus:d:b:d:true focusin:d:b:d:true blur:d:-::true focusout:d:-::true
        \\log:true true
        \\log:true inner
        \\
    );
}

fn driveCommit(l: *Load) !void {
    const a = l.byId("a") orelse return error.NoElement;
    const b = l.byId("b") orelse return error.NoElement;
    try l.focusOn(a);
    try l.typeText("x");
    try l.pressEnter(); // commits: change
    try l.pressEnter(); // nothing new: no change
    try l.typeText("y");
    try l.focusOn(b); // leaving with a new value: change, then blur
    l.page.runSource("console.log(log.join(' '))", "report");
}

test "todomvc engine: the user's Enter and leaving a field commit it with change" {
    try expectProbe(
        \\<input id="a"><input id="b">
        \\<script>
        \\document.querySelectorAll('[id]').forEach(function (e) { window[e.id] = e; }); var log = [];
        \\a.addEventListener('change', function () { log.push('change:' + a.value); });
        \\a.addEventListener('blur', function () { log.push('blur'); });
        \\a.addEventListener('keydown', function (e) { if (e.key === 'Enter') log.push('enter'); });
        \\</script>
    , driveCommit,
        \\log:enter change:x enter change:xy blur
        \\
    );
}

fn driveBoxes(l: *Load) !void {
    try l.click(l.byId("c") orelse return error.NoElement);
    l.page.runSource("console.log(log.join(' '), c.checked)", "report");
}

test "todomvc engine: a click toggles a checkbox before its listeners hear it, and a prevented one goes back" {
    try expectProbe(
        \\<input type="checkbox" id="c"><input type="checkbox" id="p">
        \\<input type="radio" name="r" id="r1" checked><input type="radio" name="r" id="r2">
        \\<script>
        \\document.querySelectorAll('[id]').forEach(function (e) { window[e.id] = e; }); var log = [];
        \\c.addEventListener('click', function () { log.push('click:' + c.checked); });
        \\c.addEventListener('input', function () { log.push('input:' + c.checked); });
        \\c.addEventListener('change', function () { log.push('change:' + c.checked); });
        \\p.addEventListener('click', function (e) { log.push('pclick:' + p.checked); e.preventDefault(); });
        \\p.addEventListener('change', function () { log.push('pchange'); });
        \\r2.addEventListener('click', function (e) { log.push('r2:' + r1.checked + r2.checked); e.preventDefault(); });
        \\c.click(); p.click(); r2.click();
        \\log.push('after:' + p.checked + ':' + r1.checked + r2.checked);
        \\console.log(log.join(' ')); log = [];
        \\</script>
    , driveBoxes,
        \\log:click:true input:true change:true pclick:true r2:falsetrue after:false:truefalse
        \\log:click:false input:false change:false false
        \\
    );
}

test "todomvc engine: event handler attributes are there before they are set" {
    // Preact names an event `click` only when 'onclick' in the element;
    // Backbone's router listens for hashchange only when 'onhashchange'
    // in window, else it polls.
    try expectProbe(
        \\<script>
        \\var d = document.createElement('div');
        \\console.log('onclick' in d, 'oninput' in document.body, 'onkeydown' in document, 'onhashchange' in window, 'onmessage' in window, d.onclick, window.onpopstate);
        \\var n = 0; d.onclick = function () { n++; }; d.click(); d.onclick = null; d.click(); console.log(n, d.onclick);
        \\var w = 0; window.onhashchange = function () { w++; }; location.hash = 'x'; console.log(w);
        \\</script>
    , null,
        \\log:true true true true true null null
        \\log:1 null
        \\log:1
        \\
    );
}

test "todomvc engine: a MessageChannel and the window's postMessage deliver as tasks" {
    // React's scheduler does its work from a MessageChannel's message;
    // the stub that delivered nothing left the app unrendered.
    try expectProbe(
        \\<script>
        \\var log = [];
        \\var ch = new MessageChannel();
        \\ch.port1.onmessage = function (e) { log.push('port:' + e.data.n + ':' + (e instanceof MessageEvent)); if (e.data.n < 3) ch.port2.postMessage({ n: e.data.n + 1 }); else console.log(log.join(' ')); };
        \\ch.port2.postMessage({ n: 1 });
        \\window.addEventListener('message', function (e) { log.push('win:' + e.data + ':' + (e.source === window) + ':' + e.origin); });
        \\window.postMessage('hi', '*');
        \\window.postMessage('elsewhere', 'http://other.test');
        \\log.push('sync');
        \\</script>
    , null,
        \\log:sync port:1:true win:hi:true:http://todomvc.test port:2:true port:3:true
        \\
    );
}

fn driveFragment(l: *Load) !void {
    const link = l.byId("l") orelse return error.NoElement;
    try l.click(link);
    try l.click(link); // the same fragment again: no entry, no events
    l.page.runSource("console.log(log.join(' '), history.length)", "report");
}

test "todomvc engine: following a link to a fragment is popstate then hashchange, not a load" {
    // React Router's hash history hears only popstate.
    try expectProbe(
        \\<a id="l" href="#/active">active</a>
        \\<script>
        \\var log = [];
        \\addEventListener('popstate', function (e) { log.push('pop:' + e.state + ':' + location.hash); });
        \\addEventListener('hashchange', function (e) { log.push('hash:' + e.oldURL.endsWith('index.html') + ':' + e.newURL.endsWith('#/active')); });
        \\</script>
    , driveFragment,
        \\log:pop:null:#/active hash:true:true 2
        \\
    );
}

fn driveDirty(l: *Load) !void {
    const i = l.byId("u") orelse return error.NoElement;
    try l.focusOn(i);
    try l.typeText("!");
    // React rewrites `defaultValue` on a render: the typing stays.
    l.page.runSource("u.defaultValue = 'rerendered'; console.log(u.value, u.getAttribute('value'))", "report");
}

test "todomvc engine: a control's value and its value attribute are two things once it is dirty" {
    try expectProbe(
        \\<input id="i" value="start"><form id="f"><input id="j" value="dflt"><textarea id="t">text</textarea></form><input id="u" value="typed">
        \\<script>
        \\document.querySelectorAll('[id]').forEach(function (e) { window[e.id] = e; }); i.value = 'set'; i.defaultValue = 'second'; console.log(i.value, i.getAttribute('value'), i.defaultValue);
        \\var k = document.createElement('input'); k.defaultValue = 'a'; console.log(k.value); k.defaultValue = 'b'; console.log(k.value);
        \\j.value = 'x'; t.value = 'y'; console.log(j.value, t.value, t.textContent); f.reset(); console.log(j.value, t.value);
        \\var h = document.createElement('input'); h.type = 'hidden'; h.value = 'v'; console.log(h.getAttribute('value'));
        \\var c = document.createElement('input'); c.type = 'checkbox'; console.log(c.value);
        \\</script>
    , driveDirty,
        \\log:set second second
        \\log:a
        \\log:b
        \\log:x y text
        \\log:dflt text
        \\log:v
        \\log:on
        \\log:typed! rerendered
        \\
    );
}

test "todomvc engine: a text control's selection range" {
    // Preact's edit field: focus(), then setSelectionRange to the end.
    try expectProbe(
        \\<script>
        \\var i = document.createElement('input'); i.value = 'hello';
        \\console.log(i.selectionStart, i.selectionEnd);
        \\i.setSelectionRange(1, 3); console.log(i.selectionStart, i.selectionEnd, i.selectionDirection);
        \\i.setSelectionRange(4, 2, 'backward'); console.log(i.selectionStart, i.selectionEnd, i.selectionDirection);
        \\i.select(); console.log(i.selectionStart, i.selectionEnd);
        \\i.selectionStart = 9; console.log(i.selectionStart, i.selectionEnd);
        \\var c = document.createElement('input'); c.type = 'checkbox'; console.log(c.selectionStart);
        \\try { c.setSelectionRange(0, 0); } catch (e) { console.log(e.name); }
        \\</script>
    , null,
        \\log:5 5
        \\log:1 3 none
        \\log:2 2 backward
        \\log:0 5
        \\log:5 5
        \\log:null
        \\log:InvalidStateError
        \\
    );
}

fn driveDouble(l: *Load) !void {
    try l.dblclick(l.byId("t") orelse return error.NoElement);
    l.page.runSource("console.log(log.join(' '))", "report");
}

test "todomvc engine: a double click is two clicks counted, then dblclick" {
    try expectProbe(
        \\<p id="t">text</p>
        \\<script>
        \\document.querySelectorAll('[id]').forEach(function (e) { window[e.id] = e; }); var log = [];
        \\t.addEventListener('click', function (e) { log.push('click:' + e.detail); });
        \\t.addEventListener('dblclick', function (e) { log.push('dblclick:' + e.detail + ':' + e.bubbles + ':' + (e instanceof MouseEvent)); });
        \\</script>
    , driveDouble,
        \\log:click:1 click:2 dblclick:2:true:true
        \\
    );
}
