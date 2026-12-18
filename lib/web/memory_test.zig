//! A page's heaps over its life, on the host, as the page domain holds
//! them: the document in a `heapalloc` heap of the page's size, the
//! script engine's cells and bookkeeping in theirs (`web.budget`).
//! A navigation gives everything back; an idle page does not grow.
const std = @import("std");
const heapalloc = @import("../heapalloc.zig");
const budget = @import("budget.zig");
const html = @import("html.zig");
const dom = @import("dom.zig");
const script = @import("script.zig");
const js = @import("../js.zig");
const Vm = js.vm.Vm;

const Heaps = struct {
    doc_buf: []align(16) u8,
    meta_buf: []align(16) u8,
    cells: []align(16) u8,
    doc: heapalloc.Allocator = undefined,
    meta: heapalloc.Allocator = undefined,

    fn init() !Heaps {
        const ta = std.testing.allocator;
        var h: Heaps = .{
            .doc_buf = try ta.alignedAlloc(u8, .@"16", budget.document),
            .meta_buf = try ta.alignedAlloc(u8, .@"16", budget.script_bookkeeping),
            .cells = try ta.alignedAlloc(u8, .@"16", budget.script_cells),
        };
        h.doc = heapalloc.Allocator.init(h.doc_buf);
        h.meta = heapalloc.Allocator.init(h.meta_buf);
        return h;
    }
    fn deinit(h: *Heaps) void {
        const ta = std.testing.allocator;
        ta.free(h.doc_buf);
        ta.free(h.meta_buf);
        ta.free(h.cells);
    }
};

fn quiet(_: *anyopaque, _: script.Level, _: []const u8) void {}

/// One page's life in the heaps: parse, scripts, `turns` turns of its
/// timers at 50 ms (a reclaim every ten, as the page domain's mark
/// would), then the page and its realm gone. The heaps' live bytes after
/// the load, after the turns, and once everything went.
const Life = struct { loaded_doc: usize, loaded_meta: usize, idle_doc: usize, idle_meta: usize, gone_meta: usize };

fn live(h: *Heaps, markup: []const u8, turns: usize, mid: ?*[2]usize) !Life {
    // A navigation: the document heap starts over, as `resetDocument` does.
    h.doc = heapalloc.Allocator.init(h.doc_buf);
    const doc = try html.parse(h.doc.allocator(), markup, .{ .scripting = true });
    const vm = try std.testing.allocator.create(Vm);
    defer std.testing.allocator.destroy(vm);
    try vm.initWith(h.cells, h.meta.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = h.meta_buf.len / 8 });
    var dummy: u8 = 0;
    var page: script.Page = undefined;
    try page.init(vm, doc, h.meta.allocator(), .{ .ctx = @ptrCast(&dummy), .log = quiet });
    try page.setUrl("http://memory.test/");
    page.setViewport(1024, 768);
    page.runScripts();
    _ = page.runDue(page.now());
    _ = page.reclaim();
    var out: Life = .{ .loaded_doc = h.doc.live, .loaded_meta = h.meta.live, .idle_doc = 0, .idle_meta = 0, .gone_meta = 0 };
    var t: usize = 0;
    while (t < turns) : (t += 1) {
        page.fake_now += 50;
        _ = page.runDue(page.now());
        if (t % 10 == 9) _ = page.reclaim();
        if (mid) |m| if (t == turns / 10) {
            m.* = .{ h.doc.live, h.meta.live };
        };
    }
    _ = page.reclaim();
    out.idle_doc = h.doc.live;
    out.idle_meta = h.meta.live;
    page.deinit();
    vm.deinit();
    out.gone_meta = h.meta.live;
    return out;
}

fn heavy() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tools/testdata/web/perf/heavy.html", std.testing.allocator, .limited(1 << 20));
}

test "memory: a navigation gives everything back, and the same page loaded again takes what it took the first time" {
    const markup = heavy() catch return error.SkipZigTest;
    defer std.testing.allocator.free(markup);
    var h = try Heaps.init();
    defer h.deinit();
    const first = try live(&h, markup, 20, null);
    // The realm's death gives the bookkeeping heap back whole.
    try std.testing.expectEqual(@as(usize, 0), first.gone_meta);
    var n: usize = 0;
    while (n < 4) : (n += 1) {
        const again = try live(&h, markup, 20, null);
        try std.testing.expectEqual(@as(usize, 0), again.gone_meta);
        // Within 2% (and 64 KB) of the first load, each heap.
        try std.testing.expect(again.loaded_doc <= first.loaded_doc + first.loaded_doc / 50 + (64 << 10));
        try std.testing.expect(again.loaded_meta <= first.loaded_meta + first.loaded_meta / 50 + (64 << 10));
    }
    h.meta = heapalloc.Allocator.init(h.meta_buf);
}

test "memory: an idle page's timers and observers turn a thousand times and its heaps do not grow" {
    // A feed's idle life: a clock ticking, a list rebuilt (nodes made and
    // dropped), classes toggled, a mutation observer told, a document
    // made and dropped now and then, a timer set and cleared.
    const markup =
        \\<!DOCTYPE html><body><p id=clock></p><ul id=list></ul><div id=box class=a>x</div>
        \\<script>
        \\var n = 0, seen = 0;
        \\var mo = new MutationObserver(function (rs) { seen += rs.length; });
        \\mo.observe(document.body, { childList: true, subtree: true, attributes: true });
        \\setInterval(function () {
        \\  n++;
        \\  document.getElementById('clock').textContent = 'tick ' + n;
        \\  var ul = document.getElementById('list');
        \\  ul.innerHTML = '';
        \\  for (var i = 0; i < 40; i++) { var li = document.createElement('li'); li.className = 'item i' + (i % 3); li.textContent = 'row ' + i + ' of ' + n; ul.appendChild(li); }
        \\  document.getElementById('box').className = n % 2 ? 'a' : 'b';
        \\  if (n % 25 == 0) { var d = document.implementation.createHTMLDocument('t'); d.body.innerHTML = '<p>' + n + '</p>'; }
        \\  var t = setTimeout(function () {}, 1000); clearTimeout(t);
        \\}, 50);
        \\</script>
    ;
    var h = try Heaps.init();
    defer h.deinit();
    var mid: [2]usize = .{ 0, 0 };
    const life = try live(&h, markup, 1000, &mid);
    try std.testing.expectEqual(@as(usize, 0), life.gone_meta);
    // From the hundredth turn to the thousandth: flat, within 64 KB. (A
    // text set with `textContent`, a node made by `createTextNode`, and a
    // parsed element's attribute set again each kept a copy: 665 KB to
    // 1,867 KB over these turns, 2026-12-18.)
    try std.testing.expect(life.idle_doc <= mid[0] + (64 << 10));
    try std.testing.expect(life.idle_meta <= mid[1] + (64 << 10));
}

test "memory: what a node, a style, a box and a sheet cost (printed)" {
    const markup = heavy() catch return error.SkipZigTest;
    defer std.testing.allocator.free(markup);
    var h = try Heaps.init();
    defer h.deinit();
    const style = @import("style.zig");
    const layout = @import("layout.zig");
    const doc = try html.parse(h.doc.allocator(), markup, .{ .scripting = true });
    const vm = try std.testing.allocator.create(Vm);
    defer std.testing.allocator.destroy(vm);
    try vm.initWith(h.cells, h.meta.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = h.meta_buf.len / 8 });
    defer vm.deinit();
    var dummy: u8 = 0;
    var page: script.Page = undefined;
    try page.init(vm, doc, h.meta.allocator(), .{ .ctx = @ptrCast(&dummy), .log = quiet });
    defer page.deinit();
    try page.setUrl("http://memory.test/");
    page.runScripts();
    _ = page.runDue(page.now());
    _ = page.reclaim();
    const doc_bytes = h.doc.live;
    const lay_buf = try std.testing.allocator.alignedAlloc(u8, .@"16", budget.layout);
    defer std.testing.allocator.free(lay_buf);
    var elements: usize = 0;
    for (0..doc.nodes.len) |i| if (doc.get(@intCast(i)).kind == .element) {
        elements += 1;
    };
    var lay = heapalloc.Allocator.init(lay_buf);
    const env: style.Env = .{ .width = 1280, .height = 800 };
    const sheets = try style.collectDocumentSheets(lay.allocator(), doc, env);
    const sheet_bytes = lay.live;
    const st = try lay.allocator().create(style.Styles);
    st.* = try style.compute(lay.allocator(), doc, sheets, env);
    const style_bytes = lay.live - sheet_bytes;
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocument(lay.allocator(), doc, st, fixed.fonts(), 1280, 800);
    const layout_bytes = lay.live - sheet_bytes - style_bytes;
    std.debug.print("memory: {d} nodes ({d} elements): document {d} B a node; sheets {d} KB; styles {d} B an element; layout {d} boxes, {d} B a box\n", .{ doc.nodes.len, elements, doc_bytes / doc.nodes.len, sheet_bytes / 1024, style_bytes / @max(elements, 1), l.boxes.len, layout_bytes / @max(l.boxes.len, 1) });
}

