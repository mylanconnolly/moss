//! A document's style sheets, parsed once each. A page whose scripts
//! read layout as they change the tree (`getBoundingClientRect` after an
//! insertion) is laid out again for each read, and every such layout
//! read the sheets again from their text: Reddit's front page holds 61
//! sources and 707 KB of CSS, and re-reading them was 27 ms of a forced
//! layout's 62 on the host and about half of the 270-480 ms each cost
//! on the Pi 5 (2026-12-17).
//!
//! A sheet source (`style.forEachSource`: a `<style>`'s text, a fetched
//! link's, a constructed sheet's) is keyed by what it is — its text, its
//! URL, whether its `@import`s are fetched, its origin — and parsed into
//! an `Entry` of its own the first time it is seen, unfiltered, the parse
//! deep-copied out of the scratch (`style.cloneSheet`) into the entry's
//! arena. The same text again (each shadow root's copy of a component's
//! `<style>`, the same constructed sheet adopted by the document and by
//! shadow roots, the next collection) is that entry.
//!
//! What the cascade gets is a filtered view of each entry: only the
//! rules whose ids, classes, tags and attributes the document has
//! (`style.filterSheet`; the cascade is a third faster for it on
//! Reddit). What the document has is kept here too (`keys`) and grown
//! from what changed — the subtrees a change touched (`Changed.roots`),
//! not the whole tree — and a key a filtered-out rule waited for that
//! appears marks only the entries that dropped such a rule for filtering
//! again; no text is parsed again for it. A key is never taken out (an
//! element that goes leaves its classes counted): a kept rule that can
//! no longer match costs the cascade a look, never a wrong style.
//!
//! A collection with no source changed and no entry to filter again
//! answers the list it made last, as it is: a forced layout after a
//! change to an element's class costs the walk of that element's keys.
//! An entry no collection uses any more is freed at once (a sheet a
//! script rewrites leaves no generations behind); a change of the
//! environment (the viewport's size, the appearance: `@media` is decided
//! at parse time) parses everything again.
const std = @import("std");
const style = @import("style.zig");
const dom = @import("dom.zig");

const Sheet = style.Sheet;
const Env = style.Env;
const NodeId = dom.NodeId;
const Document = dom.Document;
const Error = style.Error;

/// What changed in the tree since the last collection, for the keys:
/// nothing, everything (a walk of the whole document), or the subtrees
/// under these nodes.
pub const Changed = union(enum) {
    none,
    all,
    roots: []const NodeId,
};

/// What one collection did, for a host's log line.
pub const Report = struct {
    /// The last list answered as it was: nothing to do.
    reused: bool = false,
    sources: u32 = 0,
    /// Sources found parsed, and parsed now (with their bytes).
    hits: u32 = 0,
    parsed: u32 = 0,
    parsed_bytes: usize = 0,
    /// Entries filtered again for a key that appeared.
    refiltered: u32 = 0,
    /// Elements whose keys were read.
    keyed: u32 = 0,
    evicted: u32 = 0,

    /// "kept as they were" or "61 sources: 59 known, 2 parsed (12 KB),
    /// 1 filtered again, 1 let go; 340 elements read for keys", and
    /// whether a script changed a sheet (`changed`).
    pub fn describe(r: Report, changed: bool, buf: []u8) []const u8 {
        const why = if (changed) "a sheet changed; " else "";
        if (r.reused) return std.fmt.bufPrint(buf, "{s}kept as they were; {d} elements read for keys", .{ why, r.keyed }) catch buf[0..0];
        return std.fmt.bufPrint(buf, "{s}{d} sources: {d} known, {d} parsed ({d} KB), {d} filtered again, {d} let go; {d} elements read for keys", .{ why, r.sources, r.hits, r.parsed, r.parsed_bytes / 1024, r.refiltered, r.evicted, r.keyed }) catch buf[0..0];
    }
};

const Entry = struct {
    key: u64,
    len: usize,
    /// A serial of its own, for the wanted map (entries come and go).
    serial: u32,
    parsed: std.heap.ArenaAllocator,
    sheets: []const Sheet = &.{},
    /// The filtered views, made again only when a key it waited for
    /// appeared (`stale`); in an arena of their own.
    view: std.heap.ArenaAllocator,
    views: []const Sheet = &.{},
    filtered: bool = false,
    /// The last collection that used it.
    used: u32 = 0,
};

pub const Cache = struct {
    /// Where everything lives (each entry in arenas over it).
    gpa: std.mem.Allocator,
    env: ?Env = null,
    entries: std.ArrayList(*Entry) = .empty,
    next_serial: u32 = 1,
    gen: u32 = 0,
    /// Every key the document has had since `keys` was built (`DocKeys`),
    /// and the keys dropped rules wait for, each with the serials of the
    /// entries that dropped such a rule (an entry since gone is skipped).
    keys_arena: ?std.heap.ArenaAllocator = null,
    keys: style.DocKeys = .{},
    keys_built: bool = false,
    wanted: std.StringHashMapUnmanaged(Waiters) = .empty,
    /// The keys a dropped rule waited for that the last changes brought
    /// (`DocKeys.key` form), for a host to restyle where they came
    /// (`web.invalidate.SheetDiff`). In the keys arena.
    appeared: std.ArrayList([]const u8) = .empty,
    /// Some entry is to be filtered again (a key it waits for appeared).
    stale: bool = false,
    /// The last list, in its own arena (the list and scoped copies).
    list_arena: ?std.heap.ArenaAllocator = null,
    sheets: []const Sheet = &.{},
    /// The entry each sheet of the list is a view of (its serial; 0 for
    /// the user-agent sheet), for a host to tell which sheets a new list
    /// added, dropped or filtered again (`web.invalidate.sheetChanges`).
    serials: []const u32 = &.{},
    /// The user-agent sheet the list starts with (its address).
    ua_rules: usize = 0,
    last: Report = .{},
    /// Totals, for a host's line at the end of a load.
    total: Report = .{},

    const Waiters = struct { first: u32, more: std.ArrayList(u32) = .empty };

    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Cache) void {
        c.dropEntries();
        c.entries.deinit(c.gpa);
        if (c.keys_arena) |*k| k.deinit();
        if (c.list_arena) |*l| l.deinit();
        c.* = .{ .gpa = c.gpa };
    }

    fn dropEntries(c: *Cache) void {
        for (c.entries.items) |e| freeEntry(c.gpa, e);
        c.entries.clearRetainingCapacity();
        // The wanted keys named entries that are gone.
        c.resetKeysArena();
    }

    /// The keys and the wanted map gone.
    fn resetKeysArena(c: *Cache) void {
        if (c.keys_arena) |*k| k.deinit();
        c.keys_arena = null;
        c.keys = .{};
        c.keys_built = false;
        c.wanted = .empty;
        c.appeared = .empty;
    }

    fn freeEntry(gpa: std.mem.Allocator, e: *Entry) void {
        e.parsed.deinit();
        e.view.deinit();
        gpa.destroy(e);
    }

    fn keysAlloc(c: *Cache) std.mem.Allocator {
        if (c.keys_arena == null) c.keys_arena = std.heap.ArenaAllocator.init(c.gpa);
        return c.keys_arena.?.allocator();
    }

    /// Bytes the entries hold (parsed and views), for a log.
    pub fn bytes(c: *const Cache) usize {
        var n: usize = 0;
        for (c.entries.items) |e| n += e.parsed.queryCapacity() + e.view.queryCapacity();
        return n;
    }

    /// Grow the document's keys by what changed, noting entries waiting
    /// for one that appeared. True when any did.
    fn noteChanges(c: *Cache, doc: *const Document, changed: Changed) Error!void {
        const all = [_]NodeId{dom.document_id};
        const roots: []const NodeId = if (!c.keys_built) &all else switch (changed) {
            .none => return,
            .all => &all,
            .roots => |r| r,
        };
        c.appeared.clearRetainingCapacity();
        if (!c.keys_built) c.keys.fold = doc.quirks == .quirks;
        c.keys_built = true;
        const Noting = struct {
            c: *Cache,
            a: std.mem.Allocator,
            fn put(n: @This(), kind: u8, name: []const u8, lower: bool) Error!bool {
                var buf: [256]u8 = undefined;
                const kk = style.DocKeys.key(&buf, kind, name, lower) orelse return false;
                if (n.c.keys.set.contains(kk)) return false;
                try n.c.keys.set.put(n.a, try n.a.dupe(u8, kk), {});
                if (n.c.wanted.get(kk)) |ws| {
                    try n.c.appeared.append(n.a, n.c.keys.set.getKey(kk).?);
                    n.c.stale = true;
                    n.c.unfilter(ws.first);
                    for (ws.more.items) |serial| n.c.unfilter(serial);
                }
                return false;
            }
        };
        const a = c.keysAlloc();
        for (roots) |root| {
            if (root >= doc.nodes.len) continue;
            var it = doc.shadowWalk(root);
            while (it.next()) |id| {
                if (doc.get(id).kind != .element) continue;
                c.last.keyed += 1;
                try style.DocKeys.elementKeys(doc, id, c.keys.fold, Noting{ .c = c, .a = a }, Noting.put);
            }
        }
    }

    /// The entry with `serial`, if it is still here, to be filtered again.
    fn unfilter(c: *Cache, serial: u32) void {
        for (c.entries.items) |e| if (e.serial == serial) {
            e.filtered = false;
        };
    }

    /// The document's sheets for `env`, the user-agent sheet `ua` first:
    /// the last list when no source changed (`sources_changed`) and no
    /// entry waits to be filtered again, else a new one from the entries
    /// (parsing only sources not seen). `scratch` takes each parse, and
    /// `reset` (when given) is called after each parsed piece is kept,
    /// so the scratch can start over. The list is valid until the next
    /// call.
    pub fn collect(c: *Cache, scratch: std.mem.Allocator, doc: *const Document, env: Env, ua: Sheet, loader: ?style.Loader, changed: Changed, sources_changed: bool, reset: ?*const fn () void) Error![]const Sheet {
        c.last = .{};
        defer c.addTotals();
        if (try c.noteAndStand(doc, env, ua, changed, sources_changed)) {
            c.last.reused = true;
            return c.sheets;
        }
        return c.rebuild(scratch, doc, env, ua, loader, reset);
    }

    /// Grow the keys by what changed and say whether the last list
    /// stands as it is — what `collect` would answer without parsing or
    /// filtering anything — so a host can keep what it laid out in its
    /// scratch when it does. `collect` after it takes `.none` for the
    /// changes (they are noted) and the same `sources_changed`.
    pub fn stands(c: *Cache, doc: *const Document, env: Env, ua: Sheet, changed: Changed, sources_changed: bool) Error!bool {
        c.last = .{};
        const ok = try c.noteAndStand(doc, env, ua, changed, sources_changed);
        if (ok) {
            c.last.reused = true;
            c.addTotals();
        }
        return ok;
    }

    fn noteAndStand(c: *Cache, doc: *const Document, env: Env, ua: Sheet, changed: Changed, sources_changed: bool) Error!bool {
        const env_same = if (c.env) |e| std.meta.eql(e, env) else false;
        if (env_same) try c.noteChanges(doc, changed) else {
            // Noted now, so a change is not lost to the rebuild's walk.
            try c.noteChanges(doc, changed);
            return false;
        }
        return !sources_changed and !c.stale and c.list_arena != null and c.ua_rules == @intFromPtr(ua.rules.ptr);
    }

    fn rebuild(c: *Cache, scratch: std.mem.Allocator, doc: *const Document, env: Env, ua: Sheet, loader: ?style.Loader, reset: ?*const fn () void) Error![]const Sheet {
        const env_changed = if (c.env) |e| !std.meta.eql(e, env) else true;
        if (env_changed) {
            // `@media` was decided for the old one: everything again.
            const keep_keys = c.keys_built;
            const keys_arena = c.keys_arena;
            const keys = c.keys;
            c.keys_arena = null;
            c.dropEntries();
            if (keep_keys) {
                c.keys_arena = keys_arena;
                c.keys = keys;
                c.keys_built = true;
            }
            c.env = env;
        }
        c.stale = false;
        c.gen +%= 1;
        // The old list goes; its views stay with their entries.
        if (c.list_arena) |*l| l.deinit();
        c.list_arena = std.heap.ArenaAllocator.init(c.gpa);
        const list_a = c.list_arena.?.allocator();
        // Texts and scope lists for this walk only.
        var walk_arena = std.heap.ArenaAllocator.init(c.gpa);
        defer walk_arena.deinit();
        var ctx: Walking = .{ .c = c, .scratch = scratch, .list_a = list_a, .env = env, .loader = loader, .reset = reset };
        try ctx.list.append(list_a, ua);
        try ctx.serials.append(list_a, 0);
        try style.forEachSource(scratch, walk_arena.allocator(), doc, env, loader, &ctx, Walking.add);
        // What this collection did not use goes.
        var i: usize = 0;
        while (i < c.entries.items.len) {
            const e = c.entries.items[i];
            if (e.used != c.gen) {
                freeEntry(c.gpa, e);
                _ = c.entries.swapRemove(i);
                c.last.evicted += 1;
            } else i += 1;
        }
        c.sheets = ctx.list.items;
        c.serials = ctx.serials.items;
        c.ua_rules = @intFromPtr(ua.rules.ptr);
        return c.sheets;
    }

    fn addTotals(c: *Cache) void {
        const l = c.last;
        if (l.reused) c.total.reused = true;
        c.total.sources += l.sources;
        c.total.hits += l.hits;
        c.total.parsed += l.parsed;
        c.total.parsed_bytes += l.parsed_bytes;
        c.total.refiltered += l.refiltered;
        c.total.keyed += l.keyed;
        c.total.evicted += l.evicted;
    }

    fn find(c: *Cache, key: u64, len: usize) ?*Entry {
        for (c.entries.items) |e| if (e.key == key and e.len == len) return e;
        return null;
    }

    /// An entry filtered (again) against the keys, its dropped rules'
    /// keys noted as waited for by it.
    fn filter(c: *Cache, e: *Entry) Error!void {
        _ = e.view.reset(.retain_capacity);
        const va = e.view.allocator();
        var w = style.Wanted.init(va);
        const views = try va.alloc(Sheet, e.sheets.len);
        for (e.sheets, views) |s, *v| v.* = try style.filterSheet(va, s, &c.keys, &w);
        e.views = views;
        e.filtered = true;
        const ka = c.keysAlloc();
        var it = w.keys.set.keyIterator();
        while (it.next()) |k| {
            const gop = try c.wanted.getOrPut(ka, k.*);
            if (!gop.found_existing) {
                gop.key_ptr.* = try ka.dupe(u8, k.*);
                gop.value_ptr.* = .{ .first = e.serial };
            } else if (gop.value_ptr.first != e.serial and std.mem.indexOfScalar(u32, gop.value_ptr.more.items, e.serial) == null) try gop.value_ptr.more.append(ka, e.serial);
        }
    }

    const Walking = struct {
        c: *Cache,
        scratch: std.mem.Allocator,
        list_a: std.mem.Allocator,
        env: Env,
        loader: ?style.Loader,
        reset: ?*const fn () void,
        list: std.ArrayList(Sheet) = .empty,
        serials: std.ArrayList(u32) = .empty,
        /// The entry being parsed, for `keepFn`.
        parsing: ?*Entry = null,

        fn keepFn(ctx: *anyopaque, sheet: Sheet) Error!Sheet {
            const w: *Walking = @ptrCast(@alignCast(ctx));
            const kept = try style.cloneSheet(w.parsing.?.parsed.allocator(), sheet);
            if (w.reset) |r| r();
            return kept;
        }

        fn add(w: *Walking, src: style.Source) Error!void {
            const c = w.c;
            c.last.sources += 1;
            var h = std.hash.Wyhash.init(0);
            h.update(src.text);
            h.update(src.base orelse "");
            h.update(&.{ @intFromBool(src.base != null), @intFromBool(src.imports), @intFromEnum(src.origin) });
            const key = h.final();
            const e = c.find(key, src.text.len) orelse blk: {
                const e = try c.gpa.create(Entry);
                e.* = .{ .key = key, .len = src.text.len, .serial = c.next_serial, .parsed = std.heap.ArenaAllocator.init(c.gpa), .view = std.heap.ArenaAllocator.init(c.gpa) };
                c.next_serial +%= 1;
                if (c.next_serial == 0) c.next_serial = 1;
                errdefer freeEntry(c.gpa, e);
                w.parsing = e;
                defer w.parsing = null;
                const keep: style.Keep = .{ .ctx = @ptrCast(w), .a = e.parsed.allocator(), .keep = keepFn };
                e.sheets = try style.parseSource(w.scratch, src, w.env, w.loader, keep);
                try c.entries.append(c.gpa, e);
                c.last.parsed += 1;
                c.last.parsed_bytes += src.text.len;
                break :blk e;
            };
            if (e.filtered) {
                c.last.hits += 1;
            } else {
                if (e.used != 0) c.last.refiltered += 1;
                try c.filter(e);
            }
            e.used = c.gen;
            if (src.scopes.len == 0) {
                try w.list.appendSlice(w.list_a, e.views);
                for (e.views) |_| try w.serials.append(w.list_a, e.serial);
            } else {
                const scopes = try w.list_a.dupe(NodeId, src.scopes);
                for (e.views) |v| {
                    var s = v;
                    s.scopes = scopes;
                    try w.list.append(w.list_a, s);
                    try w.serials.append(w.list_a, e.serial);
                }
            }
        }
    };
};

// ------------------------------------------------------------------ tests

const html = @import("html.zig");

const Fixture = struct {
    /// On the heap: the document holds its allocator.
    arena: *std.heap.ArenaAllocator,
    doc: *Document,
    ua: Sheet,
    env: Env = .{ .width = 800, .height = 600, .dark = false },

    fn init(src: []const u8) !Fixture {
        const ar = try std.testing.allocator.create(std.heap.ArenaAllocator);
        ar.* = std.heap.ArenaAllocator.init(std.testing.allocator);
        var f: Fixture = .{ .arena = ar, .doc = undefined, .ua = undefined };
        const a = f.arena.allocator();
        f.doc = try html.parse(a, try std.mem.concat(a, u8, &.{ "<!DOCTYPE html>", src }), .{});
        f.ua = try style.parseSheet(a, style.ua_sheet, .user_agent, f.env);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        std.testing.allocator.destroy(f.arena);
    }

    fn byId(f: *Fixture, id: []const u8) NodeId {
        var w = f.doc.walk(dom.document_id);
        while (w.next()) |n| if (f.doc.get(n).kind == .element) if (f.doc.getAttr(n, "id")) |v| if (std.mem.eql(u8, v, id)) return n;
        unreachable;
    }

    fn color(f: *Fixture, sheets: []const Sheet, id: []const u8) !@import("color.zig").Color {
        const st = try style.compute(f.arena.allocator(), f.doc, sheets, f.env);
        return st.get(f.byId(id)).color;
    }
};

test "sheetcache: a sheet's text is parsed once, however often it is collected" {
    var f = try Fixture.init("<style>p { color: rgb(1, 2, 3) } .gone { color: red }</style><p id=a>t</p>");
    defer f.deinit();
    var c = Cache.init(std.testing.allocator);
    defer c.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const s1 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    try std.testing.expectEqual(@as(u32, 1), c.last.parsed);
    try std.testing.expect((try f.color(s1, "a")).r == 1);
    // Nothing changed: the same list, no work.
    const s2 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, false, null);
    try std.testing.expect(c.last.reused);
    try std.testing.expectEqual(s1.ptr, s2.ptr);
    // A source changed somewhere: the walk again, but the text is known.
    _ = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    try std.testing.expectEqual(@as(u32, 0), c.last.parsed);
    try std.testing.expectEqual(@as(u32, 1), c.last.hits);
    try std.testing.expectEqual(@as(usize, 1), c.entries.items.len);
}

test "sheetcache: the same text in two places is one entry; a rewritten one replaces it" {
    var f = try Fixture.init("<style>#a { color: rgb(5, 0, 0) }</style><style>#a { color: rgb(5, 0, 0) }</style><p id=a>t</p>");
    defer f.deinit();
    var c = Cache.init(std.testing.allocator);
    defer c.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const s = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    try std.testing.expectEqual(@as(u32, 1), c.last.parsed);
    try std.testing.expectEqual(@as(u32, 2), c.last.sources);
    try std.testing.expectEqual(@as(usize, 3), s.len); // ua and two views
    // The second style's text rewritten: one parse, and the old entry
    // still used by the first.
    var w = f.doc.walk(dom.document_id);
    var styles: [2]NodeId = undefined;
    var n: usize = 0;
    while (w.next()) |id| if (f.doc.isHtml(id, "style")) {
        styles[n] = id;
        n += 1;
    };
    const t = f.doc.get(styles[1]).first_child.?;
    f.doc.node(t).text.clearRetainingCapacity();
    try f.doc.node(t).text.appendSlice(f.doc.a, "#a { color: rgb(9, 0, 0) }");
    const s2 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    try std.testing.expectEqual(@as(u32, 1), c.last.parsed);
    try std.testing.expect((try f.color(s2, "a")).r == 9);
    try std.testing.expectEqual(@as(usize, 2), c.entries.items.len);
    // Both rewritten alike: the first text's entry is used by nothing and goes.
    const t0 = f.doc.get(styles[0]).first_child.?;
    f.doc.node(t0).text.clearRetainingCapacity();
    try f.doc.node(t0).text.appendSlice(f.doc.a, "#a { color: rgb(9, 0, 0) }");
    _ = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    try std.testing.expectEqual(@as(u32, 0), c.last.parsed);
    try std.testing.expectEqual(@as(u32, 1), c.last.evicted);
    try std.testing.expectEqual(@as(usize, 1), c.entries.items.len);
}

test "sheetcache: a class that appears brings its rule back without a parse" {
    var f = try Fixture.init("<style>p { color: rgb(1, 0, 0) } .on { color: rgb(2, 0, 0) } .other { color: rgb(3, 0, 0) }</style><style>i { color: blue }</style><p id=a>t</p>");
    defer f.deinit();
    var c = Cache.init(std.testing.allocator);
    defer c.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const s1 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    // `.on` and `.other` were left out: no element has them.
    try std.testing.expectEqual(@as(usize, 1), s1[1].rules.len);
    const p = f.byId("a");
    try f.doc.setAttr(p, "class", "on");
    // Only the changed element is read for keys; only the first entry
    // (the one that dropped `.on`) is filtered again; nothing is parsed.
    const s2 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .{ .roots = &.{p} }, false, null);
    try std.testing.expect(!c.last.reused);
    try std.testing.expectEqual(@as(u32, 0), c.last.parsed);
    try std.testing.expectEqual(@as(u32, 1), c.last.refiltered);
    try std.testing.expectEqual(@as(u32, 1), c.last.keyed);
    try std.testing.expect((try f.color(s2, "a")).r == 2);
    // A change that brings no wanted key: the same list.
    try f.doc.setAttr(p, "title", "x");
    _ = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .{ .roots = &.{p} }, false, null);
    try std.testing.expect(c.last.reused);
}

test "sheetcache: a new environment parses again" {
    var f = try Fixture.init("<style>@media (min-width: 900px) { #a { color: rgb(7, 0, 0) } }</style><p id=a>t</p>");
    defer f.deinit();
    var c = Cache.init(std.testing.allocator);
    defer c.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const s1 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, true, null);
    try std.testing.expect((try f.color(s1, "a")).r != 7);
    f.env.width = 1000;
    const s2 = try c.collect(scratch.allocator(), f.doc, f.env, f.ua, null, .none, false, null);
    try std.testing.expectEqual(@as(u32, 1), c.last.parsed);
    try std.testing.expect((try f.color(s2, "a")).r == 7);
}
