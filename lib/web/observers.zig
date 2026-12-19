//! The two observers a page reads its own layout through: an
//! `IntersectionObserver` (W3C Intersection Observer) and a
//! `ResizeObserver` (CSS Resize Observer 1). Written from the
//! specifications.
//!
//! The interfaces are JavaScript (`source`, run before the prelude for
//! the page's own window); what they need of the layout is two natives
//! over one host hook, `script.Host.boxes`: for each observed element,
//! where its box is in the viewport, what the boxes between it and its
//! observer's root clip it to, and the root's own area (`BoxAnswer`;
//! `boxes.zig` answers from a `layout.Layout`). Nothing here lays out:
//! the page host calls `Page.updateObservers` once per rendering
//! opportunity — after a layout, a scroll, a resize — and the answers
//! read the layout it has just made. That step runs the resize
//! observers' loop (deliver, lay out again if a callback changed the
//! document, deliver the deeper targets, report what is left) and then
//! computes every intersection observation, queuing the entries whose
//! threshold index or `isIntersecting` changed for a task that delivers
//! them, never inside `observe`. Its cost is the number of observed
//! targets (one host call for all of them) plus, after a new layout, one
//! pass over the boxes to find theirs.
const std = @import("std");
const js = @import("../js.zig");
const dom = @import("dom.zig");
const script = @import("script.zig");
const Vm = js.vm.Vm;
const Value = js.value.Value;
const Error = js.vm.Error;
const NodeId = dom.NodeId;
const Page = script.Page;

/// One element the observers want placed, and the element its
/// intersection is measured against (null: the viewport).
pub const BoxQuery = struct { target: NodeId, root: ?NodeId = null };

/// What the host's layout says of a `BoxQuery`, in CSS pixels relative
/// to the viewport.
pub const BoxAnswer = struct {
    /// The target has a box (it is connected and displayed).
    rendered: bool = false,
    /// Its border box (the union of its boxes, as `getBoundingClientRect`).
    border: [4]f64 = .{ 0, 0, 0, 0 },
    /// Its principal box's border-box size; zero for a non-replaced inline.
    size: [2]f64 = .{ 0, 0 },
    /// Its content box: x and y from its padding box's top left, then its
    /// width and height (zero for a non-replaced inline).
    content: [4]f64 = .{ 0, 0, 0, 0 },
    /// What the scrolling and clipping boxes between the target and the
    /// root clip it to (null: none does), and whether those clips do not
    /// even meet one another.
    clip: ?[4]f64 = null,
    clip_empty: bool = false,
    /// The target is under the root in the containing-block chain (always,
    /// for the viewport).
    in_root: bool = false,
    /// The root's area: the viewport, or the root element's padding box
    /// when it clips its content and its border box otherwise. Null when
    /// the root has no box.
    root: ?[4]f64 = null,
};

/// A `rootMargin`: top, right, bottom, left, each a length and whether it
/// is a percentage (of the root's height for top and bottom, its width
/// for the sides).
pub const Margin = [4][2]f64;

/// One target's intersection with its root (Intersection Observer §3.2.8,
/// "run the update intersection observations steps", steps 2–10).
pub const Seen = struct {
    intersecting: bool = false,
    target: [4]f64 = .{ 0, 0, 0, 0 },
    inter: [4]f64 = .{ 0, 0, 0, 0 },
    /// The root intersection rectangle, the margin applied.
    root: ?[4]f64 = null,
};

/// The rectangle two rectangles share, edges included: two that only
/// touch share a line (§3.2.5 "compute the intersection" is edge-
/// inclusive, so a zero-height sentinel at the viewport's edge is seen).
pub fn edgeIntersect(a: [4]f64, b: [4]f64) ?[4]f64 {
    const x0 = @max(a[0], b[0]);
    const y0 = @max(a[1], b[1]);
    const x1 = @min(a[0] + a[2], b[0] + b[2]);
    const y1 = @min(a[1] + a[3], b[1] + b[3]);
    if (x1 < x0 or y1 < y0) return null;
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

fn marginLen(m: [2]f64, of: f64) f64 {
    return if (m[1] != 0) m[0] * of / 100 else m[0];
}

/// The root's area grown (or, negative, shrunk) by the margin.
pub fn withMargin(r: [4]f64, m: Margin) [4]f64 {
    const top = marginLen(m[0], r[3]);
    const right = marginLen(m[1], r[2]);
    const bottom = marginLen(m[2], r[3]);
    const left = marginLen(m[3], r[2]);
    return .{ r[0] - left, r[1] - top, r[2] + left + right, r[3] + top + bottom };
}

pub fn intersection(a: BoxAnswer, m: Margin) Seen {
    var s: Seen = .{};
    if (a.root) |r| s.root = withMargin(r, m);
    if (!a.rendered) return s;
    s.target = a.border;
    if (!a.in_root or a.clip_empty) return s;
    const root = s.root orelse return s;
    var r = a.border;
    if (a.clip) |c| r = edgeIntersect(r, c) orelse return s;
    r = edgeIntersect(r, root) orelse return s;
    s.inter = r;
    s.intersecting = true;
    return s;
}

/// The page's side: the update step's entry into the interfaces, and
/// whether any observer has a target (else the host need not call).
pub const State = struct {
    update_fn: Value = Value.undefined_,
    /// Some observer observes something.
    active: bool = false,
    /// How many (observer, target) pairs there are, for a host's numbers.
    targets: u32 = 0,
    /// An `observe` since the last update: the next rendering opportunity
    /// must run the update even if nothing was laid out or scrolled.
    want: bool = false,
};

pub fn trace(s: *const State, m: *js.heap.Marker) void {
    m.markValue(s.update_fn);
}

/// Install the interfaces on the page's window (before the prelude,
/// whose stand-ins are then left for the frames' windows).
pub fn install(p: *Page) Error!void {
    const vm = p.vm;
    const n = try vm.newObject();
    _ = try vm.defineNative(n, "hook", 1, natHook);
    _ = try vm.defineNative(n, "want", 1, natWant);
    _ = try vm.defineNative(n, "intersect", 1, natIntersect);
    _ = try vm.defineNative(n, "sizes", 1, natSizes);
    _ = try vm.defineNative(n, "task", 1, natTask);
    try vm.defineValue(vm.global, "__observers", n.asValue(), .default);
    p.runSource(source, "the observers");
}

/// The update step (the page's `updateObservers`).
pub fn update(p: *Page) Error!void {
    p.obs.want = false;
    if (!p.obs.active or !p.vm.isCallable(p.obs.update_fn)) return;
    _ = try p.vm.callRooted(p.obs.update_fn, p.vm.global.asValue(), &.{});
}

inline fn pageOf(vm: *Vm) *Page {
    return @ptrCast(@alignCast(vm.host_data.?));
}

fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undefined_;
}

fn num(v: Value) f64 {
    return if (v.isNumber()) v.asNumber() else 0;
}

fn natHook(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    pageOf(vm).obs.update_fn = arg(args, 0);
    return Value.undefined_;
}

/// The task the page's scripts run as (`script.Task`), set around the
/// intersection callbacks' delivery so a change they make is named as
/// theirs; answers the task before.
fn natTask(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    comptime std.debug.assert(@intFromEnum(script.Task.intersection_callback) == 7);
    const p = pageOf(vm);
    const was = p.task;
    const k = arg(args, 0);
    if (k.isNumber()) p.task = std.enums.fromInt(script.Task, @as(u8, @intFromFloat(@min(@max(0, k.asNumber()), 255)))) orelse was;
    return Value.fromInt(@intFromEnum(was));
}

fn natWant(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const n = arg(args, 0);
    p.obs.targets = if (n.isNumber()) @intFromFloat(@min(@max(0, n.asNumber()), std.math.maxInt(u32))) else 0;
    p.obs.active = p.obs.targets > 0;
    if (p.obs.active) p.obs.want = true;
    return Value.undefined_;
}

/// Ask the host about `qs` (the ones `ok` marks; the rest stay unrendered).
fn ask(p: *Page, qs: []const BoxQuery, ok: []const bool, out: []BoxAnswer) Error!void {
    @memset(out, .{});
    const f = p.host.boxes orelse return;
    const a = p.vm.meta;
    var cq: std.ArrayList(BoxQuery) = .empty;
    defer cq.deinit(a);
    for (qs, ok) |q, k| if (k) try cq.append(a, q);
    if (cq.items.len == 0) return;
    const ca = try a.alloc(BoxAnswer, cq.items.len);
    defer a.free(ca);
    @memset(ca, .{});
    f(p.host.ctx, cq.items, ca);
    var j: usize = 0;
    for (ok, 0..) |k, i| if (k) {
        out[i] = ca[j];
        j += 1;
    };
}

fn pushRect(vm: *Vm, o: *js.object.Object, r: [4]f64) Error!void {
    for (r) |x| try vm.arrayPush(o, Value.fromF64(x));
}

/// `intersect([target, root, m0, u0, m1, u1, m2, u2, m3, u3, …])`: per
/// pair, 14 numbers: intersecting, the target's rect, the intersection
/// rect, the root bounds, whether there are root bounds.
fn natIntersect(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const a = vm.meta;
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(a);
    try vm.listFromArrayLike(arg(args, 0), &list);
    const n = list.items.len / 10;
    const qs = try a.alloc(BoxQuery, n);
    defer a.free(qs);
    const ok = try a.alloc(bool, n);
    defer a.free(ok);
    const ans = try a.alloc(BoxAnswer, n);
    defer a.free(ans);
    for (0..n) |i| {
        const item = list.items[i * 10 ..][0..10];
        const t = script.mainElement(p, item[0]);
        var root: ?NodeId = null;
        var root_ok = true;
        if (!item[1].isNullish()) {
            root = script.mainElement(p, item[1]);
            root_ok = root != null;
        }
        ok[i] = t != null and root_ok;
        qs[i] = .{ .target = t orelse 0, .root = root };
    }
    try ask(p, qs, ok, ans);
    const out = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(out.cell());
    for (0..n) |i| {
        const item = list.items[i * 10 ..][0..10];
        var m: Margin = undefined;
        for (0..4) |k| m[k] = .{ num(item[2 + 2 * k]), num(item[3 + 2 * k]) };
        // A root that is not an element of the page (another document's)
        // has no bounds the page can give.
        if (!ok[i] and !item[1].isNullish()) ans[i].root = null;
        const s = intersection(ans[i], m);
        try vm.arrayPush(out, Value.fromF64(if (s.intersecting) 1 else 0));
        try pushRect(vm, out, s.target);
        try pushRect(vm, out, s.inter);
        try pushRect(vm, out, s.root orelse .{ 0, 0, 0, 0 });
        try vm.arrayPush(out, Value.fromF64(if (s.root != null) 1 else 0));
    }
    return out.asValue();
}

/// `sizes([target, …])`: per target, 8 numbers: rendered, the border
/// box's width and height, the content box (x, y, width, height), and the
/// target's depth in the flat tree.
fn natSizes(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const a = vm.meta;
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(a);
    try vm.listFromArrayLike(arg(args, 0), &list);
    const n = list.items.len;
    const qs = try a.alloc(BoxQuery, n);
    defer a.free(qs);
    const ok = try a.alloc(bool, n);
    defer a.free(ok);
    const ans = try a.alloc(BoxAnswer, n);
    defer a.free(ans);
    for (list.items, 0..) |v, i| {
        const t = script.mainElement(p, v);
        ok[i] = t != null;
        qs[i] = .{ .target = t orelse 0 };
    }
    try ask(p, qs, ok, ans);
    const out = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(out.cell());
    const doc = p.main_doc;
    for (0..n) |i| {
        const r = ans[i];
        try vm.arrayPush(out, Value.fromF64(if (r.rendered) 1 else 0));
        try vm.arrayPush(out, Value.fromF64(r.size[0]));
        try vm.arrayPush(out, Value.fromF64(r.size[1]));
        try pushRect(vm, out, r.content);
        var depth: f64 = 0;
        if (ok[i]) {
            var cur: ?NodeId = qs[i].target;
            while (cur) |c| : (cur = doc.flatParent(c)) depth += 1;
        }
        try vm.arrayPush(out, Value.fromF64(depth));
    }
    return out.asValue();
}

/// The interfaces. `N` is the natives above, taken off the window at
/// once. Each observer keeps its state under a private symbol; the
/// window keeps the observers that observe something (`ios`, `ros`) and
/// the intersection observers with entries queued (`pending`).
pub const source =
    \\(function (N) {
    \\  var g = window, E = g.Element;
    \\  var later = g.setTimeout, cons = g.console;
    \\  var S = Symbol('observer');
    \\  var def = function (o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); };
    \\  var getters = function (P, keys) { keys.forEach(function (k) { Object.defineProperty(P, k, { enumerable: true, configurable: true, get: function () { var s = this && this[S]; if (!s) throw new TypeError('Illegal invocation'); return s[k]; } }); }); };
    \\  var tag = function (C, name) { Object.defineProperty(C.prototype, Symbol.toStringTag, { value: name, configurable: true }); };
    \\  var rect = function (x, y, w, h) { var C = g.DOMRectReadOnly; return C ? new C(x, y, w, h) : { x: x, y: y, width: w, height: h, top: y, left: x, right: x + w, bottom: y + h }; };
    \\  var stateOf = function (o) { var s = o && o[S]; if (!s) throw new TypeError('Illegal invocation'); return s; };
    \\  var isElement = function (t) { return !!t && typeof t === 'object' && t.nodeType === 1; };
    \\  // An exception in one callback is reported and the next still runs.
    \\  var report = function (e) { later(function () { throw e; }, 0); };
    \\  var now = function () { return g.performance ? g.performance.now() : 0; };
    \\  var ios = [], ros = [], pending = [], ioTask = false;
    \\  var want = function () { var n = 0, k; for (k = 0; k < ios.length; k++) n += ios[k][S].regs.length; for (k = 0; k < ros.length; k++) n += ros[k][S].obs.length; N.want(n); };
    \\  var drop = function (l, o) { var i = l.indexOf(o); if (i >= 0) l.splice(i, 1); };
    \\
    \\  // ---- IntersectionObserver
    \\  var marginOf = function (text) {
    \\    var parts = String(text).trim().split(/\s+/);
    \\    if (parts.length === 1 && parts[0] === '') parts = [];
    \\    if (parts.length === 0) parts = ['0px'];
    \\    if (parts.length > 4) throw new DOMException("Failed to construct 'IntersectionObserver': Extra text found at the end of rootMargin.", 'SyntaxError');
    \\    var m = parts.map(function (p) {
    \\      var r = /^([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(px|%)$/i.exec(p);
    \\      if (!r) throw new DOMException("Failed to construct 'IntersectionObserver': rootMargin must be specified in pixels or percent.", 'SyntaxError');
    \\      return [parseFloat(r[1]), r[2] === '%' ? 1 : 0];
    \\    });
    \\    if (m.length === 1) m = [m[0], m[0], m[0], m[0]];
    \\    else if (m.length === 2) m = [m[0], m[1], m[0], m[1]];
    \\    else if (m.length === 3) m = [m[0], m[1], m[2], m[1]];
    \\    return m;
    \\  };
    \\  var thresholdsOf = function (t) {
    \\    var l = t === undefined ? [0] : (t !== null && typeof t === 'object' && typeof t[Symbol.iterator] === 'function') ? Array.from(t) : [t];
    \\    l = l.map(function (x) {
    \\      x = Number(x);
    \\      if (!isFinite(x)) throw new TypeError("Failed to construct 'IntersectionObserver': The provided double value is non-finite.");
    \\      if (x < 0 || x > 1) throw new RangeError("Failed to construct 'IntersectionObserver': Threshold values must be numbers between 0 and 1");
    \\      return x;
    \\    });
    \\    l.sort(function (a, b) { return a - b; });
    \\    return l.length ? l : [0];
    \\  };
    \\  var IO = function IntersectionObserver(callback, options) {
    \\    if (!new.target) throw new TypeError("Failed to construct 'IntersectionObserver': Please use the 'new' operator, this DOM object constructor cannot be called as a function.");
    \\    if (typeof callback !== 'function') throw new TypeError("Failed to construct 'IntersectionObserver': The callback provided as parameter 1 is not a function.");
    \\    var o = options == null ? {} : options;
    \\    var root = o.root === undefined ? null : o.root;
    \\    if (root !== null && !isElement(root) && !(root instanceof g.Document)) throw new TypeError("Failed to construct 'IntersectionObserver': Failed to read the 'root' property from 'IntersectionObserverInit': The provided value is not of type '(Document or Element)'.");
    \\    def(this, S, { cb: callback, root: root, m: marginOf(o.rootMargin === undefined ? '0px' : o.rootMargin), th: Object.freeze(thresholdsOf(o.threshold)), regs: [], q: [] });
    \\  };
    \\  var IOP = IO.prototype;
    \\  Object.defineProperty(IOP, 'root', { enumerable: true, configurable: true, get: function () { return stateOf(this).root; } });
    \\  Object.defineProperty(IOP, 'rootMargin', { enumerable: true, configurable: true, get: function () { return stateOf(this).m.map(function (v) { return v[0] + (v[1] ? '%' : 'px'); }).join(' '); } });
    \\  Object.defineProperty(IOP, 'scrollMargin', { enumerable: true, configurable: true, get: function () { stateOf(this); return '0px 0px 0px 0px'; } });
    \\  Object.defineProperty(IOP, 'thresholds', { enumerable: true, configurable: true, get: function () { return stateOf(this).th; } });
    \\  Object.defineProperty(IOP, 'delay', { enumerable: true, configurable: true, get: function () { stateOf(this); return 0; } });
    \\  Object.defineProperty(IOP, 'trackVisibility', { enumerable: true, configurable: true, get: function () { stateOf(this); return false; } });
    \\  IOP.observe = function observe(target) {
    \\    var s = stateOf(this);
    \\    if (!isElement(target)) throw new TypeError("Failed to execute 'observe' on 'IntersectionObserver': parameter 1 is not of type 'Element'.");
    \\    for (var i = 0; i < s.regs.length; i++) if (s.regs[i].t === target) return;
    \\    // Not yet computed: the first update always queues an entry.
    \\    s.regs.push({ t: target, i: -1, x: false });
    \\    if (ios.indexOf(this) < 0) ios.push(this);
    \\    want();
    \\  };
    \\  IOP.unobserve = function unobserve(target) {
    \\    var s = stateOf(this);
    \\    if (!isElement(target)) throw new TypeError("Failed to execute 'unobserve' on 'IntersectionObserver': parameter 1 is not of type 'Element'.");
    \\    s.regs = s.regs.filter(function (r) { return r.t !== target; });
    \\    if (!s.regs.length) drop(ios, this);
    \\    want();
    \\  };
    \\  IOP.disconnect = function disconnect() {
    \\    var s = stateOf(this);
    \\    s.regs = []; s.q = [];
    \\    drop(ios, this); drop(pending, this);
    \\    want();
    \\  };
    \\  IOP.takeRecords = function takeRecords() { var s = stateOf(this); var q = s.q; s.q = []; return q; };
    \\  tag(IO, 'IntersectionObserver');
    \\  def(g, 'IntersectionObserver', IO);
    \\
    \\  var IOE = function IntersectionObserverEntry(init) {
    \\    if (!new.target) throw new TypeError("Failed to construct 'IntersectionObserverEntry': Please use the 'new' operator, this DOM object constructor cannot be called as a function.");
    \\    var i = init == null ? {} : init;
    \\    var R = function (r) { r = r || {}; return rect(+r.x || 0, +r.y || 0, +r.width || 0, +r.height || 0); };
    \\    def(this, S, { time: +i.time || 0, rootBounds: i.rootBounds ? R(i.rootBounds) : null, boundingClientRect: R(i.boundingClientRect), intersectionRect: R(i.intersectionRect), isIntersecting: !!i.isIntersecting, intersectionRatio: +i.intersectionRatio || 0, target: i.target || null });
    \\  };
    \\  getters(IOE.prototype, ['time', 'rootBounds', 'boundingClientRect', 'intersectionRect', 'isIntersecting', 'intersectionRatio', 'target']);
    \\  tag(IOE, 'IntersectionObserverEntry');
    \\  def(g, 'IntersectionObserverEntry', IOE);
    \\  var ioEntry = function (time, r, n, ratio, target) {
    \\    var e = Object.create(IOE.prototype);
    \\    def(e, S, { time: time, rootBounds: r[n + 13] ? rect(r[n + 9], r[n + 10], r[n + 11], r[n + 12]) : null, boundingClientRect: rect(r[n + 1], r[n + 2], r[n + 3], r[n + 4]), intersectionRect: rect(r[n + 5], r[n + 6], r[n + 7], r[n + 8]), isIntersecting: r[n] === 1, intersectionRatio: ratio, target: target });
    \\    return e;
    \\  };
    \\  // §3.2.8: every target of every observer, measured in one call; an
    \\  // entry where the threshold index or isIntersecting changed.
    \\  var updateIO = function () {
    \\    if (!ios.length) return;
    \\    var list = [], k, j, s;
    \\    for (k = 0; k < ios.length; k++) {
    \\      s = ios[k][S];
    \\      var root = s.root instanceof g.Document ? null : s.root, m = s.m;
    \\      for (j = 0; j < s.regs.length; j++) list.push(s.regs[j].t, root, m[0][0], m[0][1], m[1][0], m[1][1], m[2][0], m[2][1], m[3][0], m[3][1]);
    \\    }
    \\    var r = N.intersect(list), time = now(), n = 0, queued = false;
    \\    for (k = 0; k < ios.length; k++) {
    \\      var o = ios[k];
    \\      s = o[S];
    \\      for (j = 0; j < s.regs.length; j++, n += 14) {
    \\        var reg = s.regs[j], isect = r[n] === 1;
    \\        var ta = r[n + 3] * r[n + 4], ia = r[n + 7] * r[n + 8];
    \\        var ratio = isect ? (ta > 0 ? Math.min(1, ia / ta) : 1) : 0;
    \\        var idx = 0;
    \\        if (isect) { idx = s.th.length; for (var t = 0; t < s.th.length; t++) if (s.th[t] > ratio) { idx = t; break; } }
    \\        if (idx === reg.i && isect === reg.x) continue;
    \\        reg.i = idx; reg.x = isect;
    \\        s.q.push(ioEntry(time, r, n, ratio, reg.t));
    \\        if (pending.indexOf(o) < 0) pending.push(o);
    \\        queued = true;
    \\      }
    \\    }
    \\    if (queued && !ioTask) { ioTask = true; later(deliverIO, 0); }
    \\  };
    \\  // §3.2.4 "notify intersection observers": a task, each observer's
    \\  // queue handed to its callback.
    \\  var deliverIO = function () {
    \\    ioTask = false;
    \\    // 7: script.Task.intersection_callback (a change it makes is named).
    \\    var was = N.task(7);
    \\    try { deliverIOs(); } finally { N.task(was); }
    \\  };
    \\  var deliverIOs = function () {
    \\    var list = pending;
    \\    pending = [];
    \\    for (var k = 0; k < list.length; k++) {
    \\      var o = list[k], s = o[S];
    \\      if (!s.q.length) continue;
    \\      var q = s.q;
    \\      s.q = [];
    \\      try { s.cb.call(o, q, o); } catch (e) { report(e); }
    \\    }
    \\  };
    \\
    \\  // ---- ResizeObserver
    \\  var boxes = ['content-box', 'border-box', 'device-pixel-content-box'];
    \\  var RO = function ResizeObserver(callback) {
    \\    if (!new.target) throw new TypeError("Failed to construct 'ResizeObserver': Please use the 'new' operator, this DOM object constructor cannot be called as a function.");
    \\    if (typeof callback !== 'function') throw new TypeError("Failed to construct 'ResizeObserver': The callback provided as parameter 1 is not a function.");
    \\    def(this, S, { cb: callback, obs: [], active: [], skipped: [] });
    \\  };
    \\  var ROP = RO.prototype;
    \\  ROP.observe = function observe(target, options) {
    \\    var s = stateOf(this);
    \\    if (!isElement(target)) throw new TypeError("Failed to execute 'observe' on 'ResizeObserver': parameter 1 is not of type 'Element'.");
    \\    var box = options == null || options.box === undefined ? 'content-box' : String(options.box);
    \\    if (boxes.indexOf(box) < 0) throw new TypeError("Failed to execute 'observe' on 'ResizeObserver': The provided value '" + box + "' is not a valid enum value of type ResizeObserverBoxOptions.");
    \\    s.obs = s.obs.filter(function (b) { return b.t !== target; });
    \\    // lastReportedSizes starts at -1×-1: every target's first update
    \\    // reports, a 0×0 or undisplayed one too (as Chrome does).
    \\    s.obs.push({ t: target, box: box, w: -1, h: -1 });
    \\    if (ros.indexOf(this) < 0) ros.push(this);
    \\    want();
    \\  };
    \\  ROP.unobserve = function unobserve(target) {
    \\    var s = stateOf(this);
    \\    if (!isElement(target)) throw new TypeError("Failed to execute 'unobserve' on 'ResizeObserver': parameter 1 is not of type 'Element'.");
    \\    s.obs = s.obs.filter(function (b) { return b.t !== target; });
    \\    s.active = s.active.filter(function (a) { return a.o.t !== target; });
    \\    s.skipped = s.skipped.filter(function (b) { return b.t !== target; });
    \\    if (!s.obs.length) drop(ros, this);
    \\    want();
    \\  };
    \\  ROP.disconnect = function disconnect() {
    \\    var s = stateOf(this);
    \\    s.obs = []; s.active = []; s.skipped = [];
    \\    drop(ros, this);
    \\    want();
    \\  };
    \\  tag(RO, 'ResizeObserver');
    \\  def(g, 'ResizeObserver', RO);
    \\  var illegal = function () { throw new TypeError('Illegal constructor'); };
    \\  var ROS = function ResizeObserverSize() { illegal(); };
    \\  getters(ROS.prototype, ['inlineSize', 'blockSize']);
    \\  tag(ROS, 'ResizeObserverSize');
    \\  def(g, 'ResizeObserverSize', ROS);
    \\  var ROE = function ResizeObserverEntry() { illegal(); };
    \\  getters(ROE.prototype, ['target', 'contentRect', 'borderBoxSize', 'contentBoxSize', 'devicePixelContentBoxSize']);
    \\  tag(ROE, 'ResizeObserverEntry');
    \\  def(g, 'ResizeObserverEntry', ROE);
    \\  var size = function (i, b) { var z = Object.create(ROS.prototype); def(z, S, { inlineSize: i, blockSize: b }); return z; };
    \\  var dpr = function () { return g.devicePixelRatio || 1; };
    \\  // The observed box's size from a target's 8 numbers at `n`.
    \\  var sizeOf = function (b, r, n) {
    \\    if (b.box === 'border-box') return [r[n + 1], r[n + 2]];
    \\    if (b.box === 'device-pixel-content-box') return [Math.round(r[n + 5] * dpr()), Math.round(r[n + 6] * dpr())];
    \\    return [r[n + 5], r[n + 6]];
    \\  };
    \\  var roEntry = function (t, v) {
    \\    var e = Object.create(ROE.prototype);
    \\    def(e, S, { target: t, contentRect: rect(v[3], v[4], v[5], v[6]), borderBoxSize: Object.freeze([size(v[1], v[2])]), contentBoxSize: Object.freeze([size(v[5], v[6])]), devicePixelContentBoxSize: Object.freeze([size(Math.round(v[5] * dpr()), Math.round(v[6] * dpr()))]) });
    \\    return e;
    \\  };
    \\  // §3.4.2 "gather active resize observations at depth": a changed
    \\  // target deeper than `depth` is active, any other changed one skipped.
    \\  var gather = function (depth) {
    \\    var list = [], k, j, s, any = false;
    \\    for (k = 0; k < ros.length; k++) { s = ros[k][S]; for (j = 0; j < s.obs.length; j++) list.push(s.obs[j].t); }
    \\    var r = N.sizes(list), n = 0;
    \\    for (k = 0; k < ros.length; k++) {
    \\      s = ros[k][S];
    \\      s.active = []; s.skipped = [];
    \\      for (j = 0; j < s.obs.length; j++, n += 8) {
    \\        var b = s.obs[j], z = sizeOf(b, r, n);
    \\        if (z[0] === b.w && z[1] === b.h) continue;
    \\        if (r[n + 7] > depth) { s.active.push({ o: b, v: r.slice(n, n + 8) }); any = true; } else s.skipped.push(b);
    \\      }
    \\    }
    \\    return any;
    \\  };
    \\  // §3.4.4 "broadcast active resize observations": each observer's
    \\  // entries to its callback; the shallowest depth delivered.
    \\  var broadcast = function () {
    \\    var shallowest = Infinity, list = ros.slice();
    \\    for (var k = 0; k < list.length; k++) {
    \\      var o = list[k], s = o[S];
    \\      if (!s.active.length) continue;
    \\      var entries = [];
    \\      for (var j = 0; j < s.active.length; j++) {
    \\        var a = s.active[j], z = sizeOf(a.o, a.v, 0);
    \\        entries.push(roEntry(a.o.t, a.v));
    \\        a.o.w = z[0]; a.o.h = z[1];
    \\        if (a.v[7] < shallowest) shallowest = a.v[7];
    \\      }
    \\      s.active = [];
    \\      try { s.cb.call(o, entries, o); } catch (e) { report(e); }
    \\    }
    \\    return shallowest;
    \\  };
    \\  // HTML's "update the rendering", the resize observers' part: deliver,
    \\  // and while that changed something deeper, deliver again (each
    \\  // gather reads a layout made again if a callback dirtied the page).
    \\  var updateRO = function () {
    \\    if (!ros.length) return;
    \\    var depth = 0;
    \\    while (gather(depth)) depth = broadcast();
    \\    for (var k = 0; k < ros.length; k++) if (ros[k][S].skipped.length) {
    \\      var msg = 'ResizeObserver loop completed with undelivered notifications.';
    \\      var ev = new g.Event('error', { cancelable: true });
    \\      def(ev, 'message', msg); def(ev, 'filename', ''); def(ev, 'lineno', 0); def(ev, 'colno', 0); def(ev, 'error', null);
    \\      g.dispatchEvent(ev);
    \\      if (!ev.defaultPrevented) cons.error(msg);
    \\      break;
    \\    }
    \\  };
    \\  N.hook(function () { updateRO(); updateIO(); });
    \\})((function () { var n = window.__observers; delete window.__observers; return n; })());
;

// ------------------------------------------------------------------ tests

const html = @import("html.zig");
const style = @import("style.zig");
const layout = @import("layout.zig");
const boxes = @import("boxes.zig");

test "observers: the source is one balanced script" {
    var depth: i32 = 0;
    for (source) |c| {
        if (c == '{') depth += 1;
        if (c == '}') depth -= 1;
    }
    try std.testing.expectEqual(@as(i32, 0), depth);
}

test "observers: an intersection is edge-inclusive and the margin grows the root" {
    const zero: Margin = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    // A zero-height sentinel on the viewport's bottom edge is seen.
    const edge: BoxAnswer = .{ .rendered = true, .border = .{ 0, 300, 100, 0 }, .in_root = true, .root = .{ 0, 0, 400, 300 } };
    try std.testing.expect(intersection(edge, zero).intersecting);
    // One pixel below it is not, until the margin reaches it.
    var below = edge;
    below.border[1] = 301;
    try std.testing.expect(!intersection(below, zero).intersecting);
    const m: Margin = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 10, 1 }, .{ 0, 0 } }; // 10% of 300 below
    const s = intersection(below, m);
    try std.testing.expect(s.intersecting);
    try std.testing.expectEqual(@as(f64, 330), s.root.?[3]);
    // Clipped away by a container between it and the root: not seen.
    var clipped = edge;
    clipped.border = .{ 0, 100, 100, 50 };
    clipped.clip = .{ 0, 0, 100, 40 };
    try std.testing.expect(!intersection(clipped, zero).intersecting);
    clipped.clip = .{ 0, 0, 100, 120 };
    const c = intersection(clipped, zero);
    try std.testing.expect(c.intersecting);
    try std.testing.expectEqual(@as(f64, 20), c.inter[3]);
}

/// A page with a real layout behind it: the cascade and `layout` over the
/// document (FixedFonts), laid out again when a script changed it, and
/// `boxes.Cache` answering the observers.
const Harness = struct {
    arena: std.heap.ArenaAllocator,
    region: []u8,
    vm: *Vm,
    doc: *dom.Document,
    page: Page,
    lines: std.ArrayList(u8) = .empty,
    l: ?*layout.Layout = null,
    gen: u64 = 0,
    layouts: u64 = 0,
    cache: boxes.Cache = .{},
    requests: u32 = 0,
    scroll_y: f64 = 0,
    width: f64 = 400,
    height: f64 = 300,
    /// Scroll containers' offsets, applied to their boxes after a layout.
    scrolls: [4]struct { node: NodeId, top: f64 } = undefined,
    n_scrolls: usize = 0,

    fn open(markup: []const u8) !*Harness {
        const ta = std.testing.allocator;
        const h = try ta.create(Harness);
        h.* = .{ .arena = std.heap.ArenaAllocator.init(ta), .region = undefined, .vm = undefined, .doc = undefined, .page = undefined };
        h.region = try ta.alloc(u8, 16 << 20);
        h.vm = try ta.create(Vm);
        try h.vm.init(h.region, ta);
        h.doc = try html.parse(h.arena.allocator(), markup, .{ .scripting = true });
        try h.page.init(h.vm, h.doc, ta, .{ .ctx = h, .log = log, .boxes = answer, .element_scroll = elementScroll, .request = request });
        try h.page.setUrl("http://feed.test/");
        h.page.log_caught = false;
        h.page.setViewport(@intFromFloat(h.width), @intFromFloat(h.height));
        h.page.runScripts();
        return h;
    }

    fn close(h: *Harness) void {
        const ta = std.testing.allocator;
        h.page.deinit();
        h.vm.deinit();
        ta.destroy(h.vm);
        ta.free(h.region);
        h.lines.deinit(ta);
        h.arena.deinit();
        ta.destroy(h);
    }

    fn log(ctx: *anyopaque, level: script.Level, text: []const u8) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        const ta = std.testing.allocator;
        if (level != .log) h.lines.appendSlice(ta, @tagName(level)) catch {};
        if (level != .log) h.lines.append(ta, ':') catch {};
        h.lines.appendSlice(ta, text) catch {};
        h.lines.append(ta, '\n') catch {};
    }

    fn layoutNow(h: *Harness) void {
        if (!h.page.takeDirty() and h.l != null) return;
        const a = h.arena.allocator();
        const env: style.Env = .{ .width = h.width, .height = h.height };
        const sheets = style.collectDocumentSheets(a, h.doc, env) catch return;
        const st = a.create(style.Styles) catch return;
        st.* = style.compute(a, h.doc, sheets, env) catch return;
        var fixed: layout.FixedFonts = .{};
        h.l = layout.layoutDocument(a, h.doc, st, fixed.fonts(), h.width, h.height) catch return;
        h.gen += 1;
        h.layouts += 1;
        h.applyScrolls();
    }

    fn boxOf(h: *Harness, node: NodeId) ?layout.BoxId {
        const l = h.l orelse return null;
        for (0..l.boxes.len) |i| if (l.boxes.get(i).node == node and l.boxes.get(i).kind != .text) return @intCast(i);
        return null;
    }

    fn applyScrolls(h: *Harness) void {
        const l = h.l orelse return;
        for (h.scrolls[0..h.n_scrolls]) |s| if (h.boxOf(s.node)) |b| {
            l.box(b).scroll_top = s.top;
            if (s.top > 0) l.has_scrolled = true;
        };
    }

    fn answer(ctx: *anyopaque, qs: []const BoxQuery, out: []BoxAnswer) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        h.layoutNow();
        const l = h.l orelse return;
        h.cache.answer(h.arena.allocator(), l, h.gen, .{ .scroll_y = h.scroll_y, .width = h.width, .height = h.height }, qs, out);
    }

    /// A feed's next part, whatever was asked for: four posts and the
    /// part after them (as a site's server answers its partial loader).
    fn request(ctx: *anyopaque, _: std.mem.Allocator, abs_url: []const u8, _: bool, _: []const u8, _: []const u8, out: *script.Response) bool {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        h.requests += 1;
        out.url = abs_url;
        out.status = 200;
        out.content_type = "text/html";
        out.body =
            \\<div class="post" style="height:300px">a post</div><div class="post" style="height:300px">a post</div>
            \\<div class="post" style="height:300px">a post</div><div class="post" style="height:300px">a post</div>
            \\<feed-part slot="load-after" src="/part?after=more" style="display:block;height:40px"></feed-part>
        ;
        return true;
    }

    fn elementScroll(ctx: *anyopaque, id: NodeId, set: ?f64) f64 {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        for (h.scrolls[0..h.n_scrolls]) |*s| if (s.node == id) {
            if (set) |v| s.top = v;
            h.applyScrolls();
            return s.top;
        };
        if (set) |v| {
            h.scrolls[h.n_scrolls] = .{ .node = id, .top = v };
            h.n_scrolls += 1;
            h.applyScrolls();
            return v;
        }
        return 0;
    }

    /// A rendering opportunity, as a page host makes one: laid out, the
    /// observers updated, then the task that delivers their entries.
    fn frame(h: *Harness) void {
        h.layoutNow();
        h.page.updateObservers();
        _ = h.page.runDue(h.page.now());
    }

    fn scrollTo(h: *Harness, y: f64) void {
        h.scroll_y = y;
        h.page.setScroll(0, y);
        h.frame();
    }

    fn run(h: *Harness, src: []const u8) !void {
        const out = h.page.evalText(src, std.testing.allocator) orelse return;
        defer std.testing.allocator.free(out);
        if (std.mem.startsWith(u8, out, "error:")) {
            std.debug.print("eval: {s}\n", .{out});
            return error.TestUnexpectedResult;
        }
    }

    /// The lines logged since the last call.
    fn take(h: *Harness) ![]u8 {
        const t = try h.arena.allocator().dupe(u8, h.lines.items);
        h.lines.clearRetainingCapacity();
        return t;
    }
};

test "observers: the first update tells each target its true state, in a task" {
    const h = try Harness.open(
        \\<body style="margin:0"><div id=a style="height:50px"></div><div style="height:1000px"></div><div id=b style="height:50px"></div><div id=c style="display:none"></div>
        \\<script>
        \\  var seen = [];
        \\  var io = new IntersectionObserver(function (es, o) {
        \\    console.log('cb ' + (o === io) + ' ' + es.map(function (e) { return e.target.id + ':' + e.isIntersecting + ':' + e.intersectionRatio + ':' + e.boundingClientRect.top + ':' + (e.rootBounds && e.rootBounds.height) + ':' + (e instanceof IntersectionObserverEntry); }).join(' '));
        \\  });
        \\  ['a', 'b', 'c'].forEach(function (id) { io.observe(document.getElementById(id)); });
        \\  io.observe(document.getElementById('a'));
        \\  console.log('sync ' + io.takeRecords().length);
        \\</script>
    );
    defer h.close();
    try std.testing.expectEqualStrings("sync 0\n", try h.take());
    // The update queues; the callback waits for the task.
    h.layoutNow();
    h.page.updateObservers();
    try std.testing.expectEqualStrings("", try h.take());
    _ = h.page.runDue(h.page.now());
    try std.testing.expectEqualStrings("cb true a:true:1:0:300:true b:false:0:1050:300:true c:false:0:0:300:true\n", try h.take());
    // Nothing changed: nothing more.
    h.frame();
    try std.testing.expectEqualStrings("", try h.take());
    // takeRecords hands over the queue: the task then has nothing.
    h.scroll_y = 900;
    h.page.setScroll(0, 900);
    h.page.updateObservers();
    try h.run("console.log('taken ' + io.takeRecords().map(function (e) { return e.target.id + ':' + e.isIntersecting; }).join(' '))");
    _ = h.page.runDue(h.page.now());
    try std.testing.expectEqualStrings("taken a:false b:true\n", try h.take());
}

test "observers: thresholds crossed as the page scrolls, and a root margin" {
    const h = try Harness.open(
        \\<body style="margin:0"><div style="height:600px"></div><div id=t style="height:100px"></div><div style="height:1000px"></div>
        \\<script>
        \\  var io = new IntersectionObserver(function (es) { es.forEach(function (e) { console.log('t ' + e.isIntersecting + ' ' + e.intersectionRatio + ' ' + e.intersectionRect.height); }); }, { threshold: [1, 0, 0.5] });
        \\  io.observe(document.getElementById('t'));
        \\  var near = new IntersectionObserver(function (es) { es.forEach(function (e) { console.log('near ' + e.isIntersecting + ' ' + e.rootBounds.height); }); }, { rootMargin: '0px 0px 100%' });
        \\  near.observe(document.getElementById('t'));
        \\  console.log(io.thresholds.join(',') + ' ' + near.rootMargin);
        \\</script>
    );
    defer h.close();
    try std.testing.expectEqualStrings("0,0.5,1 0px 0px 100% 0px\n", try h.take());
    h.frame();
    // 600 px down: out of the viewport (300) but inside its margin (600).
    try std.testing.expectEqualStrings("t false 0 0\nnear true 600\n", try h.take());
    h.scrollTo(320); // 20 px of 100 in view: past 0, short of 0.5
    try std.testing.expectEqualStrings("t true 0.2 20\n", try h.take());
    h.scrollTo(330); // 30 px: the same threshold index, so nothing
    try std.testing.expectEqualStrings("", try h.take());
    h.scrollTo(360); // 60 px: past 0.5
    try std.testing.expectEqualStrings("t true 0.6 60\n", try h.take());
    h.scrollTo(450); // all of it
    try std.testing.expectEqualStrings("t true 1 100\n", try h.take());
    h.scrollTo(0);
    try std.testing.expectEqualStrings("t false 0 0\n", try h.take());
    // The options are checked as the specification says.
    try h.run(
        \\var errs = [];
        \\try { new IntersectionObserver(function () {}, { rootMargin: '10' }); } catch (e) { errs.push(e.name); }
        \\try { new IntersectionObserver(function () {}, { rootMargin: '1px 2px 3px 4px 5px' }); } catch (e) { errs.push(e.name); }
        \\try { new IntersectionObserver(function () {}, { threshold: 1.5 }); } catch (e) { errs.push(e.name); }
        \\try { new IntersectionObserver(5); } catch (e) { errs.push(e.name); }
        \\try { io.observe({}); } catch (e) { errs.push(e.name); }
        \\console.log(errs.join(' ') + ' ' + new IntersectionObserver(function () {}, { rootMargin: '5px 10%' }).rootMargin);
    );
    try std.testing.expectEqualStrings("SyntaxError SyntaxError RangeError TypeError TypeError 5px 10% 5px 10%\n", try h.take());
}

test "observers: unobserve and disconnect stop the entries" {
    const h = try Harness.open(
        \\<body style="margin:0"><div id=a style="height:50px"></div><div id=b style="height:50px"></div><div style="height:1000px"></div>
        \\<script>
        \\  var io = new IntersectionObserver(function (es) { console.log(es.map(function (e) { return e.target.id + ':' + e.isIntersecting; }).join(' ')); });
        \\  io.observe(document.getElementById('a'));
        \\  io.observe(document.getElementById('b'));
        \\</script>
    );
    defer h.close();
    h.frame();
    try std.testing.expectEqualStrings("a:true b:true\n", try h.take());
    try h.run("io.unobserve(document.getElementById('a'))");
    h.scrollTo(500);
    try std.testing.expectEqualStrings("b:false\n", try h.take());
    // Queued, then disconnected: the queue goes too.
    h.scroll_y = 0;
    h.page.setScroll(0, 0);
    h.page.updateObservers();
    try h.run("io.disconnect(); console.log('left ' + io.takeRecords().length)");
    _ = h.page.runDue(h.page.now());
    h.scrollTo(500);
    try std.testing.expectEqualStrings("left 0\n", try h.take());
    try std.testing.expect(!h.page.observing());
}

test "observers: a target in a shadow tree, and an element root that scrolls" {
    const h = try Harness.open(
        \\<body style="margin:0"><x-host id=host style="display:block"></x-host>
        \\<div id=box style="height:100px; overflow:auto"><div style="height:300px"></div><div id=inner style="height:20px"></div><div style="height:300px"></div></div>
        \\<script>
        \\  var root = document.getElementById('host').attachShadow({ mode: 'open' });
        \\  root.innerHTML = '<div style="height:400px"></div><div id=deep style="height:10px"></div>';
        \\  var deep = root.getElementById('deep');
        \\  var box = document.getElementById('box'), inner = document.getElementById('inner');
        \\  var say = function (name) { return function (es) { es.forEach(function (e) { console.log(name + ' ' + e.isIntersecting + ' ' + e.intersectionRect.height + ' ' + (e.rootBounds && e.rootBounds.top)); }); }; };
        \\  new IntersectionObserver(say('deep')).observe(deep);
        \\  new IntersectionObserver(say('inner-in-box'), { root: box }).observe(inner);
        \\  new IntersectionObserver(say('inner-in-view')).observe(inner);
        \\  new IntersectionObserver(say('host-in-box'), { root: box }).observe(document.getElementById('host'));
        \\</script>
    );
    defer h.close();
    h.frame();
    // The shadow tree's div is 400 px down (out of a 300 px viewport);
    // `inner` is 300 px into a 100 px scroller at 410: clipped away for the
    // viewport even once it scrolls into it, out of view for its root; the
    // host is not under the scroller at all.
    try std.testing.expectEqualStrings("deep false 0 0\ninner-in-box false 0 410\ninner-in-view false 0 0\nhost-in-box false 0 410\n", try h.take());
    h.scrollTo(200);
    try std.testing.expectEqualStrings("deep true 10 0\n", try h.take());
    // The scroller scrolls 250: `inner` sits at 50..70 of its 100.
    try h.run("box.scrollTop = 250");
    h.frame();
    try std.testing.expectEqualStrings("inner-in-box true 20 210\ninner-in-view true 20 0\n", try h.take());
}

test "observers: a resize observer reports sizes, the changed ones, and its loop's limit" {
    const h = try Harness.open(
        \\<body style="margin:0"><div id=a style="width:100px; height:40px; padding:5px; border:2px solid"><div id=kid style="width:10px; height:10px"></div></div><div id=n style="display:none"></div>
        \\<script>
        \\  var a = document.getElementById('a'), kid = document.getElementById('kid');
        \\  var fmt = function (e) { var r = e.contentRect; return e.target.id + ' ' + r.x + ',' + r.y + ',' + r.width + 'x' + r.height + ' border ' + e.borderBoxSize[0].inlineSize + 'x' + e.borderBoxSize[0].blockSize + ' content ' + e.contentBoxSize[0].inlineSize; };
        \\  var ro = new ResizeObserver(function (es, o) { console.log('ro ' + (o === ro) + ' ' + es.map(fmt).join(' | ')); });
        \\  ro.observe(a);
        \\  ro.observe(document.getElementById('n'));
        \\  var bb = new ResizeObserver(function (es) { console.log('bb ' + es.map(fmt).join(' | ')); });
        \\  bb.observe(a, { box: 'border-box' });
        \\</script>
    );
    defer h.close();
    h.frame();
    // Every target's first update reports, the undisplayed one as 0×0.
    try std.testing.expectEqualStrings("ro true a 5,5,100x40 border 114x54 content 100 | n 0,0,0x0 border 0x0 content 0\nbb a 5,5,100x40 border 114x54 content 100\n", try h.take());
    h.frame();
    try std.testing.expectEqualStrings("", try h.take());
    // Padding changes the border box, not the content box: only `bb` hears.
    try h.run("a.style.padding = '10px'");
    h.frame();
    try std.testing.expectEqualStrings("bb a 10,10,100x40 border 124x64 content 100\n", try h.take());
    // A callback that grows the deeper kid: its first size, then the size
    // the callback gave it, delivered in the same update.
    try h.run(
        \\var deeper = new ResizeObserver(function (es) { console.log('kid ' + es[0].contentRect.width); });
        \\deeper.observe(kid);
        \\var grow = new ResizeObserver(function () { kid.style.width = '30px'; });
        \\grow.observe(a);
    );
    h.frame();
    try std.testing.expectEqualStrings("kid 10\nkid 30\n", try h.take());
    // A callback that resizes its own target every time never settles:
    // the loop stops at that depth and says so as an error event.
    try h.run(
        \\deeper.disconnect(); grow.disconnect(); ro.disconnect(); bb.disconnect();
        \\var n = 0;
        \\window.addEventListener('error', function (e) { console.log('error event: ' + e.message); });
        \\var self = new ResizeObserver(function () { n++; a.style.width = (100 + n) + 'px'; });
        \\self.observe(a);
    );
    h.frame();
    try std.testing.expectEqualStrings("error event: ResizeObserver loop completed with undelivered notifications.\nerr:ResizeObserver loop completed with undelivered notifications.\n", try h.take());
    try h.run("console.log('delivered ' + n)");
    try std.testing.expectEqualStrings("delivered 1\n", try h.take());
}

test "observers: a sentinel at the end of a feed loads more as it comes into view" {
    const h = try Harness.open(
        \\<body style="margin:0"><div id=feed><div style="height:250px"></div></div><div id=sentinel></div>
        \\<script>
        \\  var feed = document.getElementById('feed'), loads = 0;
        \\  new IntersectionObserver(function (es) {
        \\    if (!es[es.length - 1].isIntersecting) return;
        \\    loads++;
        \\    var d = document.createElement('div'); d.style.height = '400px'; feed.appendChild(d);
        \\    console.log('load ' + loads);
        \\  }).observe(document.getElementById('sentinel'));
        \\</script>
    );
    defer h.close();
    // In view at first (250 of 300): one load, which pushes it out.
    h.frame();
    try std.testing.expectEqualStrings("load 1\n", try h.take());
    h.frame();
    h.frame();
    try std.testing.expectEqualStrings("", try h.take());
    // Scrolled to the end: the next.
    h.scrollTo(400);
    h.frame();
    try std.testing.expectEqualStrings("load 2\n", try h.take());
    h.scrollTo(800);
    h.frame();
    try std.testing.expectEqualStrings("load 3\n", try h.take());
    // The geometry was found once a layout, not once a target an update.
    try std.testing.expect(h.cache.passes <= h.layouts);
}

test "observers: a feed of web components loads page after page as it is scrolled, and the document hears the scroll" {
    // As a site of web components builds its feed (2026-12-17: Reddit's
    // front page asked for its second page and never a third): the
    // feed's shadow tree slots its "load after" part, `slotchange` hands
    // the part to an observer with a root margin of twice the viewport,
    // and the part, when seen, fetches its source, parses the reply in a
    // template, serializes it with XMLSerializer and puts the posts and
    // the next part in its own place — whose `slotchange` starts over.
    const h = try Harness.open(
        \\<body style="margin:0"><feed-list id=feed><div class=post style="height:300px">a post</div><div class=post style="height:300px">a post</div><div class=post style="height:300px">a post</div><div class=post style="height:300px">a post</div>
        \\<feed-part slot="load-after" src="/part?after=first" style="display:block;height:40px"></feed-part></feed-list>
        \\<script>
        \\  var loads = 0, scrolls = 0, ends = 0, onWindow = 0;
        \\  customElements.define('feed-part', class extends HTMLElement {
        \\    async load() {
        \\      var r = await fetch(this.getAttribute('src'));
        \\      var t = document.createElement('template');
        \\      t.innerHTML = await r.text();
        \\      var frag = document.createDocumentFragment();
        \\      Array.from(t.content.children).forEach(function (c) { frag.appendChild(c); });
        \\      var text = new XMLSerializer().serializeToString(frag).replace(/xmlns="[^"]*html[^"]*"/g, '');
        \\      if (!/^<div  class="post" style="height:300px">a post<\/div>.*<feed-part  slot="load-after" src="\/part\?after=more" style="display:block;height:40px"><\/feed-part>$/.test(text)) throw new Error('serialized: ' + text);
        \\      this.parentNode.insertBefore(frag, this);
        \\      this.remove();
        \\    }
        \\  });
        \\  customElements.define('feed-list', class extends HTMLElement {
        \\    constructor() {
        \\      super();
        \\      var root = this.attachShadow({ mode: 'open' }), self = this;
        \\      root.innerHTML = '<slot></slot><slot name="load-after"></slot>';
        \\      this.io = new IntersectionObserver(function (es) {
        \\        es.forEach(function (e) {
        \\          if (!e.isIntersecting || e.target.started) return;
        \\          e.target.started = true;
        \\          self.io.unobserve(e.target);
        \\          loads++;
        \\          e.target.load().then(function () { console.log('loaded ' + loads + ': ' + document.querySelectorAll('.post').length + ' posts'); }, function (err) { console.log('failed ' + err); });
        \\        });
        \\      }, { rootMargin: window.innerHeight * 2 + 'px' });
        \\      root.querySelector('slot[name=load-after]').addEventListener('slotchange', function (ev) {
        \\        self.io.disconnect();
        \\        ev.target.assignedElements().forEach(function (el) { if (!el.started) self.io.observe(el); });
        \\      });
        \\    }
        \\  });
        \\  document.addEventListener('scroll', function () { scrolls++; });
        \\  document.addEventListener('scrollend', function () { ends++; });
        \\  window.addEventListener('scroll', function (e) { if (e.target === document) onWindow++; });
        \\</script>
    );
    defer h.close();
    // 300 px of view, a margin of 600 above and below: the first part,
    // at 1,200, is out of reach (1,200 > 300 + 600).
    h.frame();
    h.frame();
    try std.testing.expectEqualStrings("", try h.take());
    try std.testing.expectEqual(@as(u32, 0), h.requests);
    // Each scroll brings the next part within the margin: one request,
    // four more posts and a part 1,200 px further down.
    var y: f64 = 400;
    for (1..6) |n| {
        h.scrollTo(y);
        h.frame();
        h.frame();
        const want = try std.fmt.allocPrint(h.arena.allocator(), "loaded {d}: {d} posts\n", .{ n, 4 + 4 * n });
        try std.testing.expectEqualStrings(want, try h.take());
        try std.testing.expectEqual(@as(u32, @intCast(n)), h.requests);
        y += 1200;
    }
    // Nothing more until it is scrolled again.
    h.frame();
    h.frame();
    try std.testing.expectEqual(@as(u32, 5), h.requests);
    // One `scroll` a rendering opportunity, at the document and through
    // it to the window; `scrollend` once the scrolling pauses.
    try h.run("console.log(scrolls + ' ' + onWindow + ' ' + ends)");
    try std.testing.expectEqualStrings("5 5 0\n", try h.take());
    h.scroll_y = y;
    h.page.setScroll(0, y - 50);
    h.page.setScroll(0, y);
    _ = h.page.runDue(h.page.now());
    try h.run("console.log(scrolls + ' ' + ends)");
    try std.testing.expectEqualStrings("6 0\n", try h.take());
    h.page.fake_now += 200;
    _ = h.page.runDue(h.page.now());
    try h.run("console.log(scrolls + ' ' + ends)");
    try std.testing.expectEqualStrings("6 1\n", try h.take());
    try std.testing.expect(h.page.nextDue() == null);
}

test "observers: the feed's part in the cases the window's scroll makes (2026-12-18)" {
    // The window scrolls ahead of the page now (the tile), so the page
    // may next look at its layout thousands of pixels further on, and a
    // part a reply inserted may already be above the view, or inside it,
    // when it is first observed. Each case as IntersectionObserver §3.2.8
    // "run the update intersection observations steps" has it: the first
    // update of a target queues an entry whatever its state (its previous
    // threshold index is -1), and every later one where the state changed.
    const h = try Harness.open(
        \\<body style="margin:0"><div id=top style="height:40px"></div><div style="height:6000px"></div><div id=bottom style="height:40px"></div>
        \\<script>
        \\  var log = function (tag) { return function (es) { console.log(tag + ' ' + es.map(function (e) { return e.target.id + ':' + e.isIntersecting; }).join(' ')); }; };
        \\  // The site's: a root margin of twice the viewport, in pixels; and
        \\  // the same as percentages; and the document as the root.
        \\  var px = new IntersectionObserver(log('px'), { rootMargin: window.innerHeight * 2 + 'px' });
        \\  var pc = new IntersectionObserver(log('pc'), { rootMargin: '200% 0px 200% 0px' });
        \\  var doc = new IntersectionObserver(log('doc'), { root: document });
        \\</script>
    );
    defer h.close();
    h.frame();
    try std.testing.expectEqualStrings("", try h.take());
    // Observed while the view is 3,000 px down: `top` is above the root
    // and its margin (600 px), `bottom` below: both told so, at once.
    h.scrollTo(3000);
    try h.run("px.observe(document.getElementById('top')); px.observe(document.getElementById('bottom')); doc.observe(document.getElementById('bottom'))");
    h.frame();
    try std.testing.expectEqualStrings("px top:false bottom:false\ndoc bottom:false\n", try h.take());
    // A jump of thousands of pixels between two frames, past the margin
    // in one step: the entry comes.
    h.scrollTo(5600);
    try std.testing.expectEqualStrings("px bottom:true\n", try h.take());
    // The document as the root is the viewport: its edge, no margin.
    h.scrollTo(5900);
    try std.testing.expectEqualStrings("doc bottom:true\n", try h.take());
    // A part inserted above the view, inside the margin: seen at once.
    try h.run("var p = document.createElement('div'); p.id = 'part'; p.style.height = '40px'; document.body.insertBefore(p, document.getElementById('bottom')); px.observe(p); pc.observe(p)");
    h.frame();
    try std.testing.expectEqualStrings("px part:true\npc part:true\n", try h.take());
    // Back past the top in one jump: the part and the bottom go out, the
    // top comes in (it is inside the margin above a view at 300).
    h.scrollTo(300);
    // (Observers are told in the order they first observed a target.)
    try std.testing.expectEqualStrings("px top:true bottom:false part:false\ndoc bottom:false\npc part:false\n", try h.take());
}

test "observers: a scroll container's own scroll is its event, not the document's" {
    const h = try Harness.open(
        \\<body style="margin:0"><div id=box style="height:100px;overflow:auto"><div style="height:1000px"></div></div>
        \\<script>
        \\  var log = [];
        \\  var box = document.getElementById('box');
        \\  box.addEventListener('scroll', function (e) { log.push('box ' + box.scrollTop + ' ' + e.bubbles); });
        \\  box.addEventListener('scrollend', function () { log.push('end'); });
        \\  document.addEventListener('scroll', function () { log.push('doc'); });
        \\</script>
    );
    defer h.close();
    h.frame();
    try h.run("box.scrollTop = 40; box.scrollTop = 60; box.scrollBy(0, 0); console.log(log.length)");
    try std.testing.expectEqualStrings("0\n", try h.take());
    _ = h.page.runDue(h.page.now());
    h.page.fake_now += 200;
    _ = h.page.runDue(h.page.now());
    try h.run("console.log(log.join(', '))");
    try std.testing.expectEqualStrings("box 60 false, end\n", try h.take());
}

test "observers: a viewport made smaller owes the window one resize, and innerHeight is the new height" {
    // A browser's second tab: the strip takes 39 px from the page.
    const h = try Harness.open(
        \\<body><script>
        \\  var log = [];
        \\  window.addEventListener('resize', function () { log.push(innerWidth + 'x' + innerHeight); });
        \\</script>
    );
    defer h.close();
    _ = h.page.runDue(h.page.now());
    // The first size the page was told is not a resize.
    try h.run("console.log(log.length, innerHeight)");
    try std.testing.expectEqualStrings("0 300\n", try h.take());
    h.page.setViewport(400, 261);
    h.page.setViewport(400, 261);
    try std.testing.expect(h.page.nextDue() != null);
    _ = h.page.runDue(h.page.now());
    _ = h.page.runDue(h.page.now());
    try h.run("console.log(log.join(', '))");
    try std.testing.expectEqualStrings("400x261\n", try h.take());
    // The same size again owes nothing.
    h.page.setViewport(400, 261);
    _ = h.page.runDue(h.page.now());
    try h.run("console.log(log.length)");
    try std.testing.expectEqualStrings("1\n", try h.take());
}
