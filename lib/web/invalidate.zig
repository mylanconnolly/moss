//! Style invalidation: from what a script (or the pointer) changed, which
//! elements may compute a different style, so a restyle cascades those
//! (`style.restyle`) and leaves the rest as they were; and which changes
//! can move a box whatever the styles say, so a host knows when it may
//! keep its layout.
//!
//! The sheets are read once per list into `Deps`: for every class, id,
//! attribute name and state pseudo-class a selector mentions, where in
//! the selector it stands relative to the subject — in the subject's own
//! compound (`subj`: the element itself restyles), left of a child or
//! descendant combinator (`desc`: its subtree), left of a sibling
//! combinator (`sib`: its following siblings; `sibdesc`: and theirs), or
//! inside `:has()` (no bound short of the document). A change is a
//! `Change` record the script layer logs as it mutates the document
//! (the class tokens an attribute change added or took away carried as
//! a small Bloom filter); `mark` turns a list of them into a byte per
//! node (`style.Mark`) and a `Plan` that says what fell back to a broad
//! restyle and why, so the next round knows what is still broad.
//!
//! Insertions and removals restyle the nodes they bring and, when the
//! sheets have sibling combinators or structural pseudo-classes, the
//! parent's children; `:empty` the parent; `dir=auto` ancestors their
//! own direction. A record that names no node (a rewrite of the whole
//! document, a node reclaimed) and every change at all once a sheet has
//! `:has()` keyed by it, restyle everything.
const std = @import("std");
const dom = @import("dom.zig");
const selectors = @import("selectors.zig");
const style = @import("style.zig");
const css = @import("css.zig");

const NodeId = dom.NodeId;
const Document = dom.Document;
const Mark = style.Mark;

/// 256 bits of hashed keys (`bloomAdd`).
pub const KeyBloom = [4]u64;

fn keyHash(kind: u8, name: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x696e76);
    h.update(&.{kind});
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < name.len) {
        const n = @min(buf.len, name.len - i);
        h.update(std.ascii.lowerString(buf[0..n], name[i .. i + n]));
        i += n;
    }
    return h.final();
}

/// Add a key (`.` class, `#` id), case folded.
pub fn bloomAdd(b: *KeyBloom, kind: u8, name: []const u8) void {
    const h = keyHash(kind, name);
    b[(h >> 6) & 3] |= @as(u64, 1) << @intCast(h & 63);
    b[(h >> 14) & 3] |= @as(u64, 1) << @intCast((h >> 8) & 63);
}

fn bloomHasHash(b: KeyBloom, h: u64) bool {
    return b[(h >> 6) & 3] & (@as(u64, 1) << @intCast(h & 63)) != 0 and b[(h >> 14) & 3] & (@as(u64, 1) << @intCast((h >> 8) & 63)) != 0;
}

/// The class tokens one value has and the other lacks, both ways (an id
/// both values): what a `class` or `id` change can match differently.
pub fn tokenChange(b: *KeyBloom, kind: u8, old: []const u8, new: []const u8) void {
    if (kind == '#') {
        if (std.mem.eql(u8, old, new)) return;
        if (old.len > 0) bloomAdd(b, '#', old);
        if (new.len > 0) bloomAdd(b, '#', new);
        return;
    }
    const sep = " \t\r\n\x0c";
    var it = std.mem.tokenizeAny(u8, old, sep);
    while (it.next()) |t| if (!hasToken(new, t)) bloomAdd(b, '.', t);
    it = std.mem.tokenizeAny(u8, new, sep);
    while (it.next()) |t| if (!hasToken(old, t)) bloomAdd(b, '.', t);
}

fn hasToken(list: []const u8, t: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\r\n\x0c");
    while (it.next()) |x| if (std.mem.eql(u8, x, t)) return true;
    return false;
}

/// One change to the document, as the script layer logs it.
pub const Change = struct {
    kind: Kind = .other,
    /// The element changed; for an insertion or removal, the parent;
    /// for a text change, the text node (or the element whose text was
    /// set); for a state change, the element that has it now.
    node: NodeId = 0,
    /// The node inserted or removed (0: not said); for a state change,
    /// the element that had it before (0: none).
    child: NodeId = 0,
    /// A removal: the sibling that followed the node (0: none, or not
    /// known when `next_known` is false).
    next: NodeId = 0,
    next_known: bool = false,
    name_buf: [32]u8 = undefined,
    name_len: u8 = 0,
    /// A `class` or `id` change: the tokens it added or took away; null
    /// when not known (every class key is then asked).
    keys: ?KeyBloom = null,

    pub const Kind = enum { attribute, inserted, removed, text, value, checked, defined, shadow_root, focus, hover, active, title, other };

    pub fn name(c: *const Change) []const u8 {
        return c.name_buf[0..c.name_len];
    }

    pub fn setName(c: *Change, n: []const u8) void {
        const k = @min(n.len, c.name_buf.len);
        for (n[0..k], 0..) |ch, i| c.name_buf[i] = std.ascii.toLower(ch);
        c.name_len = @intCast(k);
    }
};

/// Where a key stands in the selectors that mention it.
pub const F = struct {
    pub const subj: u8 = 1;
    pub const desc: u8 = 2;
    pub const sib: u8 = 4;
    pub const sibdesc: u8 = 8;
    pub const has: u8 = 16;
};

const KeyEntry = struct { h: u64, flags: u8 };

/// What a list of sheets' selectors depend on (see the file's comment).
pub const Deps = struct {
    /// `.class`, `#id`, `aname` (attribute), `:state`, lowercased.
    keys: std.StringHashMapUnmanaged(u8) = .empty,
    /// The class and id keys with their hashes, for a change's filter.
    classes: std.ArrayList(KeyEntry) = .empty,
    ids: std.ArrayList(KeyEntry) = .empty,
    class_all: u8 = 0,
    id_all: u8 = 0,
    /// `:nth-*`, `:first-child` and kin; `:empty`.
    structural: u8 = 0,
    empty: u8 = 0,
    /// The states a form control's attributes or value decide
    /// (`:checked`, `:disabled`, `:placeholder-shown`, `:link`…).
    form: u8 = 0,
    sibling: bool = false,
    /// The places of every compound left of a sibling combinator (`sib`,
    /// `sibdesc`): what an insertion or removal restyles after it.
    sib_union: u8 = 0,
    has: bool = false,
    /// Where the compounds holding a `:has()` stand (`F`), and whether one
    /// looks at siblings (`:has(+ x)`, `:has(~ x)`, or a sibling inside).
    has_outer: u8 = 0,
    has_sibling: bool = false,
    /// Each compound holding a `:has()`: what else it asks of its element
    /// and where it stands, so a change finds the elements whose `:has()`
    /// may answer differently.
    has_anchors: std.ArrayList(Anchor) = .empty,
    /// A `content` reads an attribute (`attr()`).
    attr_content: bool = false,

    /// `args`: the `:has()`'s argument; `sibling`: it looks at siblings.
    pub const Anchor = struct { simples: []const selectors.Simple, f: u8, args: []const selectors.Complex = &.{}, sibling: bool = false };

    pub fn build(a: std.mem.Allocator, sheets: []const style.Sheet) error{OutOfMemory}!Deps {
        var d: Deps = .{};
        for (sheets) |sh| for (sh.rules) |r| {
            try d.complex(a, r.selector, null);
            if (!d.attr_content) for (r.declarations) |decl| if (decl.prop == .content) {
                switch (decl.value) {
                    .values, .pending => |vs| if (readsAttr(vs)) {
                        d.attr_content = true;
                    },
                    else => {},
                }
            };
        };
        var it = d.keys.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            if (k[0] == '.') try d.classes.append(a, .{ .h = keyHash('.', k[1..]), .flags = e.value_ptr.* });
            if (k[0] == '#') try d.ids.append(a, .{ .h = keyHash('#', k[1..]), .flags = e.value_ptr.* });
        }
        return d;
    }

    fn readsAttr(vs: []const css.Value) bool {
        for (vs) |v| switch (v) {
            .function => |f| if (std.ascii.eqlIgnoreCase(f.name, "attr") or readsAttr(f.values)) return true,
            .block => |b| if (readsAttr(b.values)) return true,
            else => {},
        };
        return false;
    }

    fn put(d: *Deps, a: std.mem.Allocator, kind: u8, n: []const u8, f: u8) error{OutOfMemory}!void {
        var buf: [128]u8 = undefined;
        if (n.len + 1 > buf.len) {
            // Too long to key: every such key counts as any.
            if (kind == '.') d.class_all |= f;
            if (kind == '#') d.id_all |= f;
            return;
        }
        buf[0] = kind;
        _ = std.ascii.lowerString(buf[1 .. n.len + 1], n);
        const key = buf[0 .. n.len + 1];
        if (d.keys.getPtr(key)) |p| {
            p.* |= f;
        } else try d.keys.put(a, try a.dupe(u8, key), f);
        if (kind == '.') d.class_all |= f;
        if (kind == '#') d.id_all |= f;
    }

    /// A complex selector's keys; `forced` (inside a pseudo-class's
    /// argument) is the place of the compound holding it.
    fn complex(d: *Deps, a: std.mem.Allocator, c: selectors.Complex, forced: ?u8) error{OutOfMemory}!void {
        const comps = c.compounds;
        if (comps.len == 0) return;
        const last = comps.len - 1;
        for (comps, 0..) |comp, i| {
            if (comp.combinator) |cb| if (cb == .next_sibling or cb == .subsequent_sibling) {
                d.sibling = true;
            };
            var f: u8 = undefined;
            if (i == last) {
                f = F.subj;
            } else {
                const right = comps[i + 1].combinator orelse .descendant;
                if (right == .descendant or right == .child) {
                    f = F.desc;
                } else {
                    f = F.sib;
                    for (comps[i + 2 ..]) |cc| if (cc.combinator) |cb| if (cb == .descendant or cb == .child) {
                        f = F.sibdesc;
                    };
                }
            }
            if (forced) |outer| {
                // Inside `:is()` and kin: the outer compound's place, and
                // anything left of the inner subject anywhere about it.
                f = if (i == last) outer else outer | F.desc | F.sib | F.sibdesc;
            }
            d.sib_union |= f & (F.sib | F.sibdesc);
            for (comp.simples) |sm| try d.simple(a, sm, f, comp.simples);
        }
    }

    fn simple(d: *Deps, a: std.mem.Allocator, sm: selectors.Simple, f: u8, siblings: []const selectors.Simple) error{OutOfMemory}!void {
        switch (sm) {
            .class => |v| try d.put(a, '.', v, f),
            .id => |v| try d.put(a, '#', v, f),
            .attr => |at| try d.put(a, 'a', at.name, f),
            .type => |v| if (!std.mem.eql(u8, v, "*")) try d.put(a, 't', v, f),
            .pseudo => |ps| switch (ps) {
                .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type, .nth_child, .nth_last_child, .nth_of_type, .nth_last_of_type => {
                    d.structural |= f;
                    switch (ps) {
                        .nth_child, .nth_last_child => |nth| _ = nth,
                        else => {},
                    }
                },
                .empty => d.empty |= f,
                .hover => try d.put(a, ':', "hover", f),
                .active => try d.put(a, ':', "active", f),
                .focus => try d.put(a, ':', "focus", f),
                .focus_within => try d.put(a, ':', "focus-within", f),
                .defined => try d.put(a, ':', "defined", f),
                .checked, .disabled, .enabled, .required, .optional, .read_write, .read_only, .placeholder_shown, .popover_open, .link, .lang => d.form |= f,
                .not, .is, .where => |list| for (list) |inner| try d.complex(a, inner, f),
                .has => |list| {
                    d.has = true;
                    d.has_outer |= f;
                    var sib = false;
                    for (list) |inner| {
                        if (inner.relative) |rc| if (rc == .next_sibling or rc == .subsequent_sibling) {
                            sib = true;
                        };
                        for (inner.compounds) |cc| if (cc.combinator) |cb| if (cb == .next_sibling or cb == .subsequent_sibling) {
                            sib = true;
                        };
                    }
                    if (sib) d.has_sibling = true;
                    try d.has_anchors.append(a, .{ .simples = siblings, .f = f, .args = list, .sibling = sib });
                    for (list) |inner| try d.complex(a, inner, f | F.has);
                },
                // The host is featureless to its tree's rules but a
                // compound of its own here: its keys restyle what its
                // rules reach (its tree, below it).
                .host => |l| if (l) |list| for (list) |inner| try d.complex(a, inner, f | F.desc),
                .host_context => |list| for (list) |inner| try d.complex(a, inner, f | F.desc | F.sibdesc),
                // The slotted element is the subject; the rest of the
                // compound is the slot's, above it in the flat tree.
                .slotted => |list| for (list) |inner| try d.complex(a, inner, f | F.desc),
                else => {},
            },
            else => {},
        }
    }

    fn get(d: *const Deps, kind: u8, n: []const u8) u8 {
        var buf: [128]u8 = undefined;
        if (n.len + 1 > buf.len) return 0;
        buf[0] = kind;
        _ = std.ascii.lowerString(buf[1 .. n.len + 1], n);
        return d.keys.get(buf[0 .. n.len + 1]) orelse 0;
    }
};

/// How broad the broadest fallback a `mark` took was.
pub const Breadth = enum(u8) { none, self, siblings, ancestors, subtree, full };

/// What `mark` decided.
pub const Plan = struct {
    /// Restyle everything (`style.compute`), and why.
    full: bool = false,
    /// The broadest restyle any change asked for, and the change.
    broadest: Breadth = .none,
    why: []const u8 = "",
    /// Some change moves a box whatever the styles say (text, a node
    /// inserted where it shows, a picture's source…), and which.
    layout: bool = false,
    layout_why: []const u8 = "",
    /// Elements inserted where they would show: a relayout unless their
    /// own style says `display: none` (`laysOut`).
    inserted: [16]NodeId = undefined,
    n_inserted: usize = 0,
    /// Nodes marked, and changes that asked for nothing at all.
    marked: usize = 0,
    inert: usize = 0,
    /// The subtree mark nearest the root (its depth) and what set it: the
    /// restyle's real breadth.
    top_depth: usize = std.math.maxInt(usize),
    top_why: []const u8 = "",
    changes: usize = 0,

    fn broaden(p: *Plan, b: Breadth, why: []const u8) void {
        if (@intFromEnum(b) > @intFromEnum(p.broadest)) {
            p.broadest = b;
            p.why = why;
        }
    }

    fn needLayout(p: *Plan, why: []const u8) void {
        if (!p.layout) p.layout_why = why;
        p.layout = true;
    }

    /// Whether the plan's insertions ask for a relayout once the new
    /// styles say how the inserted elements display.
    pub fn laysOut(p: *const Plan, styles: *const style.Styles) bool {
        for (p.inserted[0..p.n_inserted]) |id| {
            if (id >= styles.computed.len) return true;
            if (styles.computed[id].display != .none) return true;
        }
        return false;
    }
};

/// Attributes the layout reads off an element itself (sizes, spans,
/// a list's numbering, a control's state), or that change which
/// element a slot takes: a change to one moves boxes whatever the
/// styles say.
const layout_attrs = [_][]const u8{ "width", "height", "colspan", "rowspan", "span", "start", "value", "reversed", "type", "size", "cols", "rows", "src", "srcset", "sizes", "alt", "data", "poster", "open", "checked", "selected", "multiple", "placeholder", "label", "slot", "name", "dir", "lang", "hidden", "align", "valign", "nowrap", "border", "cellpadding", "cellspacing", "hspace", "vspace", "face", "color", "bgcolor", "text", "background", "disabled", "readonly", "required", "contenteditable", "max", "min", "low", "high", "optimum" };
/// Attributes whose change restyles the element's subtree, not only
/// itself: a table's cells read its `cellpadding` and `border`; `lang`
/// and `disabled` (a fieldset's) and `contenteditable` are matched up
/// the tree.
const subtree_attrs = [_][]const u8{ "cellpadding", "border", "lang", "disabled", "contenteditable", "dir" };

fn inList(list: []const []const u8, n: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, n)) return true;
    return false;
}

/// Elements the layout draws from their own attributes and state.
fn isReplacedLike(doc: *const Document, id: NodeId) bool {
    const n = doc.get(id);
    if (n.kind != .element) return false;
    if (n.namespace == .svg or n.namespace == .mathml) return true;
    const names = [_][]const u8{ "img", "input", "textarea", "select", "option", "optgroup", "canvas", "video", "iframe", "object", "embed", "picture", "source", "progress", "meter", "audio", "ol", "li", "td", "th", "col", "colgroup", "table", "details", "summary", "slot" };
    for (names) |x| if (doc.isHtml(id, x)) return true;
    return false;
}

/// Whether `id` could have a box in `styles`' layout: in the flat tree,
/// with no `display: none` on it or above it. A node `styles` does not
/// know (new since) could.
pub fn rendered(doc: *const Document, styles: *const style.Styles, id: NodeId) bool {
    var q: ?NodeId = id;
    var first = true;
    while (q) |x| : (q = doc.flatParent(x)) {
        if (x == dom.document_id) return true;
        if (x >= styles.computed.len) return true;
        const c = styles.computed[x];
        if (c == styles.placeholder) {
            // Not reached by the cascade: outside the flat tree (or a
            // text node's own slot, which inherits).
            if (doc.get(x).kind == .element) return false;
        } else if (c.display == .none and (first or doc.get(x).kind == .element)) return false;
        first = false;
    }
    return true;
}

/// What a host keeps of the list of sheets its cascade was made from:
/// each sheet's entry in the sheet cache (`sheetcache.Cache.serials`)
/// and the shadow roots it styles.
pub const SheetList = struct {
    serials: []const u32 = &.{},
    scopes: []const []const NodeId = &.{},

    pub fn of(a: std.mem.Allocator, sheets: []const style.Sheet, serials: []const u32) error{OutOfMemory}!SheetList {
        const sc = try a.alloc([]const NodeId, sheets.len);
        for (sheets, sc) |s, *o| o.* = try a.dupe(NodeId, s.scopes);
        return .{ .serials = try a.dupe(u32, serials), .scopes = sc };
    }
};

/// How the sheets changed since the styles were made: the list then,
/// the list now, the keys dropped rules waited for that appeared (their
/// entries were filtered again: `sheetcache.Cache.appeared`), and the
/// subtrees the changes put keys in (null: too many to list).
pub const SheetDiff = struct {
    old: SheetList,
    new: []const style.Sheet,
    new_serials: []const u32,
    appeared: []const []const u8,
    roots: ?[]const NodeId,
};

/// Mark the nodes `changes` may restyle (`marks`, one byte per node,
/// zeroed by the caller) against `old`, the styles before them, and
/// with `sheets` what a new list of sheets may (`deps` is the new
/// list's then). A null list (the log overflowed) restyles everything.
pub fn mark(deps: *const Deps, doc: *const Document, old: *const style.Styles, changes: ?[]const Change, sheets: ?SheetDiff, marks: []u8) Plan {
    var p: Plan = .{};
    const list = changes orelse {
        p.full = true;
        p.broaden(.full, "too many changes to list");
        p.needLayout("too many changes to list");
        return p;
    };
    p.changes = list.len;
    var m: Marker = .{ .deps = deps, .doc = doc, .old = old, .marks = marks, .p = &p };
    if (sheets) |sd| {
        m.sheetsChanged(sd);
        if (p.full) return p;
    }
    for (list) |*c| {
        const before = p.marked;
        const layout_before = p.layout;
        m.one(c);
        if (p.full) return p;
        if (p.marked == before and p.layout == layout_before) p.inert += 1;
    }
    return p;
}

/// A rule's subject, as a joined sheet's invalidation asks it: a key an
/// element must have to match (its id, else a class, else an attribute's
/// name, else its tag), `:root`, or nothing to go by.
const SubjectKey = union(enum) {
    none,
    root,
    key: struct { kind: u8, name: []const u8 },
};

fn subjectKey(simples: []const selectors.Simple) SubjectKey {
    var best: SubjectKey = .none;
    var rank: u8 = 0;
    for (simples) |sm| {
        const r: u8, const k: SubjectKey = switch (sm) {
            .id => |v| .{ 5, .{ .key = .{ .kind = '#', .name = v } } },
            .class => |v| .{ 4, .{ .key = .{ .kind = '.', .name = v } } },
            .attr => |at| .{ 3, .{ .key = .{ .kind = 'a', .name = at.name } } },
            .type => |v| if (std.mem.eql(u8, v, "*")) continue else .{ 2, .{ .key = .{ .kind = 't', .name = v } } },
            .pseudo => |p| switch (p) {
                .root => .{ 1, .root },
                else => continue,
            },
            else => continue,
        };
        if (r > rank) {
            rank = r;
            best = k;
        }
    }
    return best;
}

/// The first element child of the document.
fn rootElement(doc: *const Document) ?NodeId {
    var c = doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = doc.get(cid).next) if (doc.get(cid).kind == .element) return cid;
    return null;
}

/// A 4096-bit filter of hashed keys, two bits a key.
fn bigAdd(b: *[64]u64, h: u64) void {
    b[(h >> 6) & 63] |= @as(u64, 1) << @intCast(h & 63);
    b[(h >> 18) & 63] |= @as(u64, 1) << @intCast((h >> 12) & 63);
}

fn bigHas(b: *const [64]u64, h: u64) bool {
    return b[(h >> 6) & 63] & (@as(u64, 1) << @intCast(h & 63)) != 0 and b[(h >> 18) & 63] & (@as(u64, 1) << @intCast((h >> 12) & 63)) != 0;
}

const Marker = struct {
    deps: *const Deps,
    doc: *const Document,
    old: *const style.Styles,
    marks: []u8,
    p: *Plan,
    /// What the marks being set are for (`Plan.top_why`).
    why: []const u8 = "",
    /// The node the change at hand inserted or removed (0: none said),
    /// and the one a `:has()` is asked about.
    child: NodeId = 0,
    moved: ?NodeId = null,
    moved_from: NodeId = 0,

    fn set(m: *Marker, id: NodeId, bits: u8) void {
        if (id >= m.marks.len) return; // new: cascaded anyway
        if (m.marks[id] & bits == bits) return;
        if (m.marks[id] == 0) m.p.marked += 1;
        m.marks[id] |= bits;
        if (bits & Mark.subtree != 0) {
            var depth: usize = 0;
            var q = m.doc.flatParent(id);
            while (q) |x| : (q = m.doc.flatParent(x)) {
                depth += 1;
                if (depth >= m.p.top_depth) return;
            }
            m.p.top_depth = depth;
            m.p.top_why = m.why;
        }
    }

    fn full(m: *Marker, why: []const u8) void {
        m.p.full = true;
        m.p.broaden(.full, why);
        m.p.needLayout(why);
    }

    /// A key's places applied at `e`.
    fn apply(m: *Marker, e: NodeId, f: u8, why: []const u8) void {
        m.why = why;
        if (f == 0) return;
        if (f & F.has != 0) m.hasChange(e);
        if (f & F.subj != 0) {
            m.set(e, Mark.self);
            m.p.broaden(.self, why);
        }
        if (f & F.desc != 0) {
            m.set(e, Mark.subtree);
            m.p.broaden(.subtree, why);
        }
        if (f & (F.sib | F.sibdesc) != 0) {
            var s = m.doc.get(e).next;
            while (s) |sid| : (s = m.doc.get(sid).next) {
                if (m.doc.get(sid).kind != .element) continue;
                m.set(sid, if (f & F.sibdesc != 0) Mark.subtree else Mark.self);
            }
            m.p.broaden(if (f & F.sibdesc != 0) .subtree else .siblings, why);
        }
    }

    /// A new list of sheets against the one the styles were made with:
    /// a shadow tree's sheet that joined or left restyles its host's
    /// subtree; a document's, everything; an entry filtered again (its
    /// new rules need a key that appeared in `roots`) those subtrees,
    /// what follows them when a sibling rule may reach, and what a
    /// `:has()` may see of them.
    fn sheetsChanged(m: *Marker, sd: SheetDiff) void {
        const old = sd.old;
        var i: usize = 0;
        var j: usize = 0;
        while (i < old.serials.len or j < sd.new.len) {
            if (i < old.serials.len and j < sd.new.len and old.serials[i] == sd.new_serials[j] and std.mem.eql(NodeId, old.scopes[i], sd.new[j].scopes)) {
                i += 1;
                j += 1;
                continue;
            }
            // The old one further on in the new list: this new one joined.
            const later = i < old.serials.len and for (j + 1..sd.new.len) |k| {
                if (sd.new_serials[k] == old.serials[i] and std.mem.eql(NodeId, old.scopes[i], sd.new[k].scopes)) break true;
            } else false;
            if (j < sd.new.len and (i >= old.serials.len or later)) {
                if (sd.new[j].scopes.len == 0) m.documentSheetJoined(&sd.new[j]) else m.sheetAt(sd.new[j].scopes);
                j += 1;
            } else {
                m.sheetAt(old.scopes[i]);
                i += 1;
            }
            if (m.p.full) return;
        }
        if (sd.appeared.len == 0) return;
        // A rule let in needs a key that appeared, which only the
        // subtrees the changes touched have: each element there with
        // one is restyled as the key's place in the new rules says.
        const roots = sd.roots orelse return m.full("rules a key let in, the keys from too many places");
        for (roots) |r| {
            if (r >= m.doc.nodes.len) continue;
            var it = m.doc.shadowWalk(r);
            while (it.next()) |x| {
                if (m.doc.get(x).kind != .element) continue;
                style.DocKeys.elementKeys(m.doc, x, m.doc.quirks == .quirks, Asking{ .m = m, .x = x, .appeared = sd.appeared }, Asking.ask) catch {};
                if (m.p.full) return;
            }
        }
    }

    const Asking = struct {
        m: *Marker,
        x: NodeId,
        appeared: []const []const u8,
        fn ask(q: Asking, kind: u8, name: []const u8, lower: bool) style.Error!bool {
            var buf: [256]u8 = undefined;
            const kk = style.DocKeys.key(&buf, kind, name, lower) orelse return false;
            for (q.appeared) |ap| if (std.mem.eql(u8, ap, kk)) {
                const f = switch (kind) {
                    'v' => q.m.deps.get('a', name[0 .. std.mem.indexOfScalar(u8, name, '=') orelse name.len]),
                    else => q.m.deps.get(kind, name),
                };
                q.m.apply(q.x, f | F.subj, "rules a new key let in");
            };
            return false;
        }
    };

    /// A document's sheet that joined: what it can restyle is the
    /// elements its rules' subjects can match, found by the subject's
    /// key — its id, a class, an attribute's name or its tag — and their
    /// descendants through inheritance (`style.restyle` cascades the
    /// children of a style that changed). A streamed page's every chunk
    /// brings a `<style>` and a `<link>` (one of each 50 times on the
    /// board's soft navigation, each a whole restyle and a layout from
    /// scratch, 2026-12-20). A rule whose subject has no key (`*`,
    /// `:root`'s kin, a lone pseudo-class) or a sheet that declares faces
    /// or keyframes restyles everything, as before. Browsers do the same
    /// (Blink's style sheet invalidation analysis: a new sheet's rules
    /// invalidate by their rightmost compound's id, class or tag).
    fn documentSheetJoined(m: *Marker, sh: *const style.Sheet) void {
        m.why = "a document's sheet joined: its rules' subjects";
        if (sh.font_faces.len > 0 or sh.keyframes.len > 0) return m.full("a document's sheet with faces or keyframes joined");
        // The subjects' keys, hashed into a filter: a false hit restyles
        // an element more, never one less.
        var bloom: [64]u64 = @splat(0);
        var root = false;
        for (sh.rules) |r| {
            const comps = r.selector.compounds;
            if (comps.len == 0) continue;
            switch (subjectKey(comps[comps.len - 1].simples)) {
                .none => return m.full("a joined sheet's rule whose subject has no key"),
                .root => root = true,
                .key => |k| bigAdd(&bloom, keyHash(k.kind, k.name)),
            }
        }
        if (root) if (rootElement(m.doc)) |re| m.set(re, Mark.self);
        var w = m.doc.shadowWalk(dom.document_id);
        while (w.next()) |x| {
            if (m.doc.get(x).kind != .element) continue;
            style.DocKeys.elementKeys(m.doc, x, true, Hit{ .m = m, .x = x, .bloom = &bloom }, Hit.ask) catch {};
        }
        m.p.broaden(.self, "a document's sheet joined: its rules' subjects");
    }

    const Hit = struct {
        m: *Marker,
        x: NodeId,
        bloom: *const [64]u64,
        fn ask(q: Hit, kind: u8, name: []const u8, lower: bool) style.Error!bool {
            _ = lower;
            if (kind == 'v') return false;
            if (!bigHas(q.bloom, keyHash(kind, name))) return false;
            q.m.set(q.x, Mark.self);
            return true;
        }
    };

    /// A shadow tree's sheet that joined or left: what it can match is
    /// its tree's elements, its host (`:host`) and what is slotted into
    /// the host (`::slotted`); a document's sheet, anything.
    fn sheetAt(m: *Marker, scopes: []const NodeId) void {
        m.why = "a shadow tree's sheet";
        if (scopes.len == 0) return m.full("a document's sheet joined or left");
        for (scopes) |root| {
            if (root >= m.doc.nodes.len or !m.doc.isConnected(root)) continue;
            const host = m.doc.get(root).shadow orelse continue;
            m.set(host, Mark.self);
            var c = m.doc.get(host).first_child;
            while (c) |cid| : (c = m.doc.get(cid).next) if (m.doc.get(cid).kind == .element) m.set(cid, Mark.self);
            var w = m.doc.walk(root);
            while (w.next()) |x| if (m.doc.get(x).kind == .element) m.set(x, Mark.self);
        }
        m.p.broaden(.subtree, "a shadow tree's sheet joined or left: its tree");
    }

    /// A change at `e` a `:has()` may see: the elements it can be asked
    /// from are `e` and its ancestors, when each `:has()` stands in its
    /// selector's subject and looks only down. Otherwise (a `:has()` left
    /// of a combinator, or one that looks at siblings) everything.
    fn hasChange(m: *Marker, e: NodeId) void {
        m.hasChangeOf(e, null);
    }

    /// The same for a node inserted or removed under `e`: a `:has()` that
    /// looks only down can answer differently only if the node, or
    /// something in it, or `e` (`:empty`) meets its argument's subject.
    fn hasChangeOf(m: *Marker, e: NodeId, node: ?NodeId) void {
        m.moved = node;
        m.moved_from = e;
        defer m.moved = null;
        const d = m.deps;
        // The elements a `:has()` asked at may see `e`: `e` and its
        // ancestors, and (when one looks at siblings) the elements
        // before each of those. Each that meets the rest of a compound
        // holding a `:has()` is restyled as that compound's place says.
        var q: ?NodeId = e;
        var depth: usize = 0;
        while (q) |x| : (q = m.doc.shadowParent(x)) {
            depth += 1;
            if (depth > 512) return m.full("a :has() over a tree too deep");
            if (m.doc.get(x).kind != .element) continue;
            m.anchorsAt(x);
            if (d.has_sibling) {
                var s = m.doc.get(x).prev;
                while (s) |sid| : (s = m.doc.get(sid).prev) if (m.doc.get(sid).kind == .element) m.anchorsAt(sid);
            }
            if (m.p.full) return;
        }
        m.p.broaden(.ancestors, "a :has() over the change: its ancestors");
    }

    fn anchorsAt(m: *Marker, x: NodeId) void {
        for (m.deps.has_anchors.items) |an| {
            if (!selectors.meetsCompound(m.doc, x, an.simples)) continue;
            if (m.moved) |node| if (!an.sibling and !m.argMeets(m.moved_from, node, an.args)) continue;
            m.apply(x, (an.f & ~F.has) | F.subj, "a :has() over the change");
        }
    }

    /// Whether `node`, something in it, or its parent meets the subject
    /// compound of one of `args`.
    fn argMeets(m: *Marker, parent: NodeId, node: NodeId, args: []const selectors.Complex) bool {
        for (args) |c| {
            if (c.compounds.len == 0) return true;
            const subj = c.compounds[c.compounds.len - 1].simples;
            if (selectors.meetsCompound(m.doc, parent, subj)) return true;
            var w = m.doc.shadowWalk(node);
            if (m.doc.get(node).kind == .element and selectors.meetsCompound(m.doc, node, subj)) return true;
            while (w.next()) |x| if (selectors.meetsCompound(m.doc, x, subj)) return true;
        }
        return false;
    }

    /// Every child of `parent` (an insertion or removal there can change
    /// which sibling or structural rule each matches).
    fn children(m: *Marker, parent: NodeId, f: u8, why: []const u8) void {
        m.why = why;
        if (f == 0) return;
        if (f & F.has != 0) m.hasChange(parent);
        var s = m.doc.get(parent).first_child;
        while (s) |sid| : (s = m.doc.get(sid).next) {
            if (m.doc.get(sid).kind != .element) continue;
            m.set(sid, if (f & (F.desc | F.sibdesc) != 0) Mark.subtree else Mark.self);
        }
        m.p.broaden(if (f & (F.desc | F.sibdesc) != 0) .subtree else .siblings, why);
    }

    /// `dir=auto` (and `bdi`) ancestors read their text's direction.
    fn autoDirs(m: *Marker, from: NodeId) void {
        var q: ?NodeId = from;
        var depth: usize = 0;
        while (q) |x| : (q = m.doc.get(x).parent) {
            depth += 1;
            if (depth > 256) break;
            if (m.doc.get(x).kind != .element) continue;
            const auto = if (m.doc.getAttr(x, "dir")) |v| std.ascii.eqlIgnoreCase(v, "auto") else m.doc.isHtml(x, "bdi");
            if (auto) m.set(x, Mark.self);
        }
    }

    /// The tree around a node inserted into or removed from `parent`:
    /// `element`, whether it was an element (a text or comment changes
    /// only `:empty` and `dir=auto`); `from`, the first sibling after
    /// where it is or was (null: not known, every child).
    fn structure(m: *Marker, parent: NodeId, element: bool, from: ?NodeId, known: bool) void {
        const d = m.deps;
        if (d.has) m.hasChangeOf(parent, if (m.child != 0 and m.child < m.doc.nodes.len) m.child else null);
        if (d.empty != 0) m.apply(parent, d.empty, ":empty on the parent");
        m.autoDirs(parent);
        if (!element) return;
        // `:nth-child()` and kin count siblings both ways.
        m.children(parent, d.structural, "a structural pseudo-class over the parent's children");
        // A sibling combinator: what follows it.
        if (d.sib_union != 0) {
            m.why = "a sibling combinator over what follows";
            const bits: u8 = if (d.sib_union & F.sibdesc != 0) Mark.subtree else Mark.self;
            var s: ?NodeId = if (known) from else m.doc.get(parent).first_child;
            while (s) |sid| : (s = m.doc.get(sid).next) {
                if (m.doc.get(sid).kind != .element) continue;
                m.set(sid, bits);
            }
            m.p.broaden(if (bits == Mark.subtree) .subtree else .siblings, "a sibling combinator over what follows");
        }
    }

    fn one(m: *Marker, c: *const Change) void {
        m.why = @tagName(c.kind);
        m.child = c.child;
        const doc = m.doc;
        const d = m.deps;
        const e = c.node;
        if (e >= doc.nodes.len) return m.full("a change to a node gone");
        switch (c.kind) {
            .other => return m.full("a change no record describes"),
            .title => {},
            .attribute => {
                const n = c.name();
                var f: u8 = 0;
                if (std.mem.eql(u8, n, "class")) {
                    f = if (c.keys) |b| keysFlags(d.classes.items, b) else d.class_all;
                } else if (std.mem.eql(u8, n, "id")) {
                    f = if (c.keys) |b| keysFlags(d.ids.items, b) else d.id_all;
                } else {
                    f = d.get('a', n);
                    if (std.mem.eql(u8, n, "style")) f |= F.subj;
                    if (inList(&layout_attrs, n)) f |= F.subj | d.form;
                    if (inList(&subtree_attrs, n)) f |= F.desc;
                }
                m.apply(e, f, "an attribute's selectors");
                // Boxes the attribute moves whatever the styles say.
                if (doc.get(e).kind == .element and rendered(doc, m.old, e)) {
                    const lays = std.mem.eql(u8, n, "style") or std.mem.eql(u8, n, "class") or std.mem.eql(u8, n, "id");
                    if (!lays and (inList(&layout_attrs, n) or isReplacedLike(doc, e) or d.attr_content)) m.p.needLayout("an attribute the layout reads");
                }
            },
            .value, .checked => {
                m.apply(e, F.subj | d.form, "a control's state");
                if (rendered(doc, m.old, e)) m.p.needLayout("a control's value or state");
            },
            .defined => m.apply(e, d.get(':', "defined"), ":defined"),
            .shadow_root => {
                m.set(e, Mark.subtree);
                m.p.broaden(.subtree, "a shadow root attached");
                if (rendered(doc, m.old, e)) m.p.needLayout("a shadow root attached");
            },
            .inserted => {
                if (c.child != 0 and c.child < doc.nodes.len) {
                    const ck = doc.get(c.child).kind;
                    if (ck == .comment or ck == .doctype) return;
                    m.set(c.child, Mark.subtree);
                    m.structure(e, ck == .element, doc.get(c.child).next, true);
                    if (!rendered(doc, m.old, e)) return;
                    if (ck == .element) {
                        if (m.p.n_inserted == m.p.inserted.len) {
                            m.p.needLayout("elements inserted where they show");
                        } else {
                            m.p.inserted[m.p.n_inserted] = c.child;
                            m.p.n_inserted += 1;
                        }
                    } else m.p.needLayout("text inserted where it shows");
                } else {
                    // Which node is not said: the parent's subtree.
                    m.set(e, Mark.subtree);
                    m.p.broaden(.subtree, "an insertion that names no node");
                    m.structure(e, true, null, false);
                    if (rendered(doc, m.old, e)) m.p.needLayout("nodes inserted where they show");
                }
            },
            .removed => {
                var had_box = true;
                if (c.child != 0 and c.child < doc.nodes.len) {
                    const ck = doc.get(c.child).kind;
                    if (ck == .comment or ck == .doctype) return;
                    m.set(c.child, Mark.gone);
                    if (c.child < m.old.computed.len) {
                        const cs = m.old.computed[c.child];
                        if (ck == .element and (cs == m.old.placeholder or cs.display == .none)) had_box = false;
                    }
                }
                const was_element = c.child == 0 or c.child >= doc.nodes.len or doc.get(c.child).kind == .element;
                m.structure(e, was_element, if (c.next_known and c.next != 0) c.next else null, c.next_known);
                if (had_box and rendered(doc, m.old, e)) m.p.needLayout("a node removed where it showed");
            },
            .text => {
                const n = doc.get(e);
                const parent = if (n.kind == .text) (n.parent orelse return) else e;
                if (n.kind != .text) {
                    // An element's text set: its children replaced.
                    m.structure(parent, true, null, false);
                } else {
                    if (d.empty != 0) m.apply(parent, d.empty, ":empty on the parent");
                    m.autoDirs(parent);
                }
                if (rendered(doc, m.old, parent)) m.p.needLayout("text changed where it shows");
            },
            .hover, .active => {
                const key: []const u8 = if (c.kind == .hover) "hover" else "active";
                const f = d.get(':', key);
                if (f == 0) return;
                m.chains(c.node, c.child, f, false, ":hover or :active");
            },
            .focus => {
                const f = d.get(':', "focus");
                if (f != 0) {
                    if (c.node != 0) m.apply(c.node, f, ":focus");
                    if (c.child != 0) m.apply(c.child, f, ":focus");
                }
                const fw = d.get(':', "focus-within");
                if (fw != 0) m.chains(c.node, c.child, fw, true, ":focus-within");
            },
        }
    }

    /// The elements whose state changed when it moved from `was` to
    /// `now`: each in one chain of ancestors and not the other.
    fn chains(m: *Marker, now: NodeId, was: NodeId, f: u8, shadow: bool, why: []const u8) void {
        _ = shadow;
        var a_buf: [512]NodeId = undefined;
        var b_buf: [512]NodeId = undefined;
        const a = chainOf(m.doc, now, &a_buf) orelse return m.full("a state chain too deep");
        const b = chainOf(m.doc, was, &b_buf) orelse return m.full("a state chain too deep");
        for (a) |x| if (std.mem.indexOfScalar(NodeId, b, x) == null) m.apply(x, f, why);
        for (b) |x| if (std.mem.indexOfScalar(NodeId, a, x) == null) m.apply(x, f, why);
    }
};

fn chainOf(doc: *const Document, start: NodeId, buf: []NodeId) ?[]const NodeId {
    if (start == 0 or start >= doc.nodes.len) return buf[0..0];
    var n: usize = 0;
    var q: ?NodeId = start;
    while (q) |x| : (q = doc.shadowParent(x)) {
        if (doc.get(x).kind != .element) continue;
        if (n == buf.len) return null;
        buf[n] = x;
        n += 1;
    }
    return buf[0..n];
}

fn keysFlags(entries: []const KeyEntry, b: KeyBloom) u8 {
    var f: u8 = 0;
    for (entries) |e| if (bloomHasHash(b, e.h)) {
        f |= e.flags;
    };
    return f;
}

// ------------------------------------------------------------ properties

/// The computed values no layout reads: a change of these alone repaints
/// and moves nothing (the layout's boxes keep their places and take the
/// new styles, `layout.restyleBoxes`). Checked against layout.zig by
/// the test below: none of them is named there.
pub const paint_fields = [_][]const u8{
    "color",               "placeholder_color", "background_color",  "background_image",      "background_base",
    "background_position", "background_size",   "background_repeat", "background_attachment", "border_color",
    "outline_width",       "outline_style",     "outline_color",     "outline_offset",        "text_decoration",
    "z_index",             "object_fit",        "column_rule_width", "column_rule_style",     "column_rule_color",
    "fill",                "transform_origin",  "transform_fns",     "clip_path",             "opacity",
    "visibility",          "cursor",            "mask_image",        "mask_base",             "mask_position",
    "mask_size",           "mask_repeat",       "border_radius",     "transition_property",   "transition_none",
    "transition_duration", "transition_delay",  "transition_timing", "customs",
    // What a filter does (that there is one is `has_filter`: a
    // containing block, so a filter that comes or goes lays out again),
    // and how a scroll container snaps and chains its scrolls.
    "filter",              "backdrop_filter",   "scroll_snap_axis",  "scroll_snap_strict",    "scroll_snap_align",
    "scroll_snap_always",  "overscroll",
};

/// The first node of `changed` (whose style `style.restyle` changed from
/// `old` to `new`) whose change can move a box: a style that differs in
/// more than what paints, a generated box that came, went or changed
/// that way, on a node that has or will have a box. Null: the layout
/// stands, its boxes needing only their new styles.
pub fn layoutChange(doc: *const Document, old: *const style.Styles, new: *const style.Styles, changed: []const NodeId) ?NodeId {
    for (changed) |id| {
        if (id >= old.computed.len) continue; // new: its insertion says
        if (!rendered(doc, old, id) and !rendered(doc, new, id)) continue;
        const o = old.computed[id];
        const n = new.computed[id];
        if (o == old.placeholder) return id;
        if (o != n and !paintOnly(o, n)) return id;
        for ([_]selectors.PseudoElement{ .before, .after }) |pe| {
            const po = old.pseudoOf(id, pe);
            const pn = new.pseudoOf(id, pe);
            if ((po == null) != (pn == null)) return id;
            if (po) |x| if (x != pn.? and !paintOnly(x, pn.?)) return id;
        }
    }
    return null;
}

/// Whether `new` differs from `old` only in what paints (`paint_fields`).
pub fn paintOnly(old: *const style.Computed, new: *const style.Computed) bool {
    var x = old.*;
    inline for (paint_fields) |f| @field(x, f) = @field(new.*, f);
    return style.computedEql(&x, new);
}

// ------------------------------------------------------------------ tests

const html = @import("html.zig");
const test_env: style.Env = .{ .width = 1000, .height = 800, .dark = false };

/// A page parsed with its sheets and styled, for a change to be made to
/// and restyled after.
const Fixture = struct {
    a: std.mem.Allocator,
    doc: *Document,
    sheets: []const style.Sheet,
    cascade: style.Cascade,
    deps: Deps,
    old: style.Styles,

    fn init(a: std.mem.Allocator, src: []const u8) !Fixture {
        const doc = try html.parse(a, src, .{});
        // Unfiltered, as the page's kept sheets are once a key a dropped
        // rule waits for appears (the sheet cache reads them again then).
        var list: std.ArrayList(style.Sheet) = .empty;
        try list.append(a, try style.parseSheet(a, style.ua_sheet, .user_agent, test_env));
        var w = doc.walk(dom.document_id);
        while (w.next()) |id| if (doc.isHtml(id, "style")) {
            try list.append(a, try style.parseSheet(a, try doc.textContent(id, a), .author, test_env));
        };
        const sheets = list.items;
        const cascade = try style.Cascade.of(a, sheets);
        return .{ .a = a, .doc = doc, .sheets = sheets, .cascade = cascade, .deps = try Deps.build(a, sheets), .old = try style.computeWith(a, doc, &cascade, test_env) };
    }

    fn byId(f: *const Fixture, want: []const u8) NodeId {
        var w = f.doc.walk(dom.document_id);
        while (w.next()) |id| if (f.doc.getAttr(id, "id")) |v| if (std.mem.eql(u8, v, want)) return id;
        unreachable;
    }

    fn byTag(f: *const Fixture, tag: []const u8) NodeId {
        var w = f.doc.walk(dom.document_id);
        while (w.next()) |id| if (f.doc.isHtml(id, tag)) return id;
        unreachable;
    }

    const Result = struct { plan: Plan, stats: style.RestyleStats, changed: []const NodeId, before: style.Styles };

    /// Restyle for `changes` and check the result node for node against
    /// a cascade from scratch; the plan and what the restyle did.
    fn restyle(f: *Fixture, changes: []const Change) !Result {
        const marks = try f.a.alloc(u8, f.doc.nodes.len);
        @memset(marks, 0);
        const plan = mark(&f.deps, f.doc, &f.old, changes, null, marks);
        var stats: style.RestyleStats = .{};
        var changed: std.ArrayList(NodeId) = .empty;
        const new = if (plan.full) try style.computeWith(f.a, f.doc, &f.cascade, test_env) else try style.restyle(f.a, f.doc, &f.cascade, test_env, &f.old, marks, &changed, &stats);
        const fresh = try style.computeWith(f.a, f.doc, &f.cascade, test_env);
        var w = f.doc.flatWalk(dom.document_id);
        while (w.next()) |id| {
            if (!style.computedEql(new.get(id), fresh.get(id))) {
                std.debug.print("node {d} ({s}) restyled differs from a fresh cascade\n", .{ id, f.doc.get(id).name });
                return error.TestUnexpectedResult;
            }
            for ([_]selectors.PseudoElement{ .before, .after }) |pe| {
                const x = new.pseudoOf(id, pe);
                const y = fresh.pseudoOf(id, pe);
                try std.testing.expect((x == null) == (y == null));
                if (x) |xx| try std.testing.expect(style.computedEql(xx, y.?));
            }
        }
        const before = f.old;
        f.old = new;
        return .{ .plan = plan, .stats = stats, .changed = changed.items, .before = before };
    }
};

fn attrChange(doc: *Document, id: NodeId, n: []const u8, value: []const u8) !Change {
    var c: Change = .{ .kind = .attribute, .node = id };
    c.setName(n);
    if (std.mem.eql(u8, n, "class") or std.mem.eql(u8, n, "id")) {
        var b: KeyBloom = .{ 0, 0, 0, 0 };
        tokenChange(&b, if (n[0] == 'c') '.' else '#', doc.getAttr(id, n) orelse "", value);
        c.keys = b;
    }
    try doc.setAttr(id, n, value);
    return c;
}

test "invalidate: a document's sheet that joins restyles what its rules' subjects can match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a,
        \\<style>p { color: red } .meta { margin: 1px }</style>
        \\<div id=d><p id=p1 class=meta>a <em>b</em></p><p id=p2>c</p><span id=s class=other>d</span></div>
    );
    const old_serials = try a.alloc(u32, f.sheets.len);
    for (old_serials, 0..) |*s, i| s.* = @intCast(i + 1);
    const old_list = try SheetList.of(a, f.sheets, old_serials);
    // A chunk's <style>: a rule for `.meta` under `.k5`, one for `#s`.
    var with = try a.alloc(style.Sheet, f.sheets.len + 1);
    @memcpy(with[0..f.sheets.len], f.sheets);
    with[f.sheets.len] = try style.parseSheet(a, ".k5 .meta { color: blue } #s { color: green }", .author, test_env);
    const new_serials = try a.alloc(u32, with.len);
    @memcpy(new_serials[0..old_serials.len], old_serials);
    new_serials[old_serials.len] = 99;
    try f.doc.setAttr(f.byId("d"), "class", "k5");
    const cascade = try style.Cascade.of(a, with);
    const deps = try Deps.build(a, with);
    const marks = try a.alloc(u8, f.doc.nodes.len);
    @memset(marks, 0);
    // (The class on #d is its own change, `.k5` left of a combinator.)
    var cls: Change = .{ .kind = .attribute, .node = f.byId("d") };
    cls.setName("class");
    const plan = mark(&deps, f.doc, &f.old, &.{cls}, .{ .old = old_list, .new = with, .new_serials = new_serials, .appeared = &.{}, .roots = &.{} }, marks);
    try std.testing.expect(!plan.full);
    try std.testing.expect(marks[f.byId("p1")] != 0);
    try std.testing.expect(marks[f.byId("s")] != 0);
    // Not a `.meta`, not `#s`: left alone by the sheet.
    try std.testing.expectEqual(@as(u8, 0), marks[f.byId("p2")]);
    var stats: style.RestyleStats = .{};
    const new = try style.restyle(a, f.doc, &cascade, test_env, &f.old, marks, null, &stats);
    const fresh = try style.computeWith(a, f.doc, &cascade, test_env);
    var w = f.doc.flatWalk(dom.document_id);
    while (w.next()) |id| try std.testing.expect(style.computedEql(new.get(id), fresh.get(id)));
    // A rule whose subject has no key: everything.
    with[f.sheets.len] = try style.parseSheet(a, "* { color: blue }", .author, test_env);
    @memset(marks, 0);
    const all = mark(&deps, f.doc, &f.old, &.{}, .{ .old = old_list, .new = with, .new_serials = new_serials, .appeared = &.{}, .roots = &.{} }, marks);
    try std.testing.expect(all.full);
}

test "invalidate: a class on a leaf restyles the leaf alone, one on a list's parent its subtree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator(),
        \\<style>.on { color: red } .open .item { color: blue } .x + .y { margin-left: 3px } li { list-style: none }</style>
        \\<ul id=list><li id=a class=item>a</li><li id=b class="item x">b</li><li id=c class="item y">c</li></ul><p id=p>p</p>
    );
    // A leaf's class that only its own compound names.
    var r = try f.restyle(&.{try attrChange(f.doc, f.byId("a"), "class", "item on")});
    try std.testing.expectEqual(Breadth.self, r.plan.broadest);
    try std.testing.expect(!r.plan.layout);
    // The leaf alone (its text takes its box's style).
    try std.testing.expectEqual(@as(usize, 1), r.stats.cascaded);
    try std.testing.expectEqual(@as(usize, 1), r.stats.changed);
    // A class a descendant compound names: the subtree.
    r = try f.restyle(&.{try attrChange(f.doc, f.byId("list"), "class", "open")});
    try std.testing.expectEqual(Breadth.subtree, r.plan.broadest);
    // A sibling rule's key: the following siblings.
    r = try f.restyle(&.{try attrChange(f.doc, f.byId("b"), "class", "item")});
    try std.testing.expect(r.stats.changed >= 1);
    // A class no rule names, and an aria attribute: nothing at all.
    r = try f.restyle(&.{ try attrChange(f.doc, f.byId("p"), "class", "nothing-styles-me"), try attrChange(f.doc, f.byId("p"), "aria-label", "x") });
    try std.testing.expectEqual(@as(usize, 2), r.plan.inert);
    try std.testing.expectEqual(@as(usize, 0), r.plan.marked);
    try std.testing.expect(!r.plan.layout);
}

test "invalidate: a script into <head>, a comment, an unseen subtree lay nothing out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator(),
        \\<html><head><title>t</title></head><body><div id=hidden style="display:none"><span>x</span></div><div id=shown>y</div></body></html>
    );
    const head = f.byTag("head");
    const s = try f.doc.createElement(.html, "script");
    f.doc.appendChild(head, s);
    const cm = try f.doc.createComment("c");
    f.doc.appendChild(f.byId("shown"), cm);
    const t = try f.doc.createText("more");
    f.doc.appendChild(f.byId("hidden"), t);
    const r = try f.restyle(&.{ .{ .kind = .inserted, .node = head, .child = s }, .{ .kind = .inserted, .node = f.byId("shown"), .child = cm }, .{ .kind = .inserted, .node = f.byId("hidden"), .child = t } });
    try std.testing.expect(!r.plan.layout);
    try std.testing.expect(!r.plan.laysOut(&f.old));
    // A script inserted into the body: styled `display: none`, no layout.
    const body = f.byTag("body");
    const s2 = try f.doc.createElement(.html, "script");
    f.doc.appendChild(body, s2);
    const r2 = try f.restyle(&.{.{ .kind = .inserted, .node = body, .child = s2 }});
    try std.testing.expect(!r2.plan.layout);
    try std.testing.expect(!r2.plan.laysOut(&f.old));
    // A div inserted into the body is laid out.
    const d = try f.doc.createElement(.html, "div");
    f.doc.appendChild(body, d);
    const r3 = try f.restyle(&.{.{ .kind = .inserted, .node = body, .child = d }});
    try std.testing.expect(r3.plan.laysOut(&f.old));
    // Its text inside the hidden div, set again: nothing to lay out.
    var tc: Change = .{ .kind = .text, .node = t };
    tc.name_len = 0;
    const r4 = try f.restyle(&.{tc});
    try std.testing.expect(!r4.plan.layout);
}

test "invalidate: an inherited colour stops where a child's own rule wins; a hover restyles its chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator(),
        \\<style>.warm { color: red } .own { color: green } .card:hover .t { color: blue } .card:hover { background: #eee }</style>
        \\<div id=root><div id=mid><p class=own id=own><b>x</b><i>y</i></p><p id=plain><b>z</b></p></div></div>
        \\<div class=card id=c1><span class=t>one</span></div><div class=card id=c2><span class=t>two</span></div>
    );
    const r = try f.restyle(&.{try attrChange(f.doc, f.byId("root"), "class", "warm")});
    // The own-coloured paragraph's children are not visited: its style
    // came out the same.
    for (r.changed) |id| try std.testing.expect(id != f.byId("own"));
    // The hover moves from one card to the next: colours and grounds.
    f.doc.hovered = f.byId("c1");
    _ = try f.restyle(&.{.{ .kind = .hover, .node = f.byId("c1"), .child = 0 }});
    f.doc.hovered = f.byId("c2");
    const h = try f.restyle(&.{.{ .kind = .hover, .node = f.byId("c2"), .child = f.byId("c1") }});
    try std.testing.expect(!h.plan.layout);
    for (h.changed) |id| try std.testing.expect(paintOnly(h.before.get(id), f.old.get(id)));
    try std.testing.expect(h.stats.changed >= 4);
}

test "invalidate: insertions and removals under :nth-child and + rules restyle the siblings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator(),
        \\<style>li:nth-child(odd) { color: red } li:first-child + li { margin-top: 4px } ul:empty { height: 9px }</style>
        \\<ul id=list><li id=one>1</li><li id=two>2</li><li id=three>3</li></ul><ul id=e></ul>
    );
    const li = try f.doc.createElement(.html, "li");
    f.doc.insertBefore(f.byId("list"), li, f.byId("one"));
    _ = try f.restyle(&.{.{ .kind = .inserted, .node = f.byId("list"), .child = li }});
    const two = f.byId("two");
    f.doc.detach(two);
    _ = try f.restyle(&.{.{ .kind = .removed, .node = f.byId("list"), .child = two }});
    const li2 = try f.doc.createElement(.html, "li");
    f.doc.appendChild(f.byId("e"), li2);
    _ = try f.restyle(&.{.{ .kind = .inserted, .node = f.byId("e"), .child = li2 }});
}

test "invalidate: the paint-only properties are ones the layout proper never names" {
    const src = @embedFile("layout.zig");
    // Named in layout.zig only by its helpers for the painter and the
    // hit test (`isLayerBox`, `paintBounds`, `hittable`,
    // `transformedRect`, `isZItem`) and for scrolling (`snapScroll`).
    const ok = [_][]const u8{ "opacity", "transform_fns", "transform_origin", "scroll_snap_axis", "scroll_snap_strict", "scroll_snap_align", "clip_path", "visibility", "z_index", "outline_width", "outline_offset", "outline_style", "color", "background_color", "customs", "filter", "backdrop_filter" };
    inline for (paint_fields) |name| {
        const used = std.mem.indexOf(u8, src, "style." ++ name) != null or std.mem.indexOf(u8, src, "st." ++ name) != null;
        if (used) {
            var allowed = false;
            for (ok) |o| if (std.mem.eql(u8, o, name)) {
                allowed = true;
            };
            if (!allowed) {
                std.debug.print("layout.zig reads {s}\n", .{name});
                return error.TestUnexpectedResult;
            }
        }
    }
}

// Every reftest page (tools/testdata/web/reftests), changed a dozen ways
// as a script or the pointer would — a class a rule names toggled, an
// attribute set, the hover moved, an element removed, one inserted —
// each change restyled from the last styles (`style.restyle`) and laid
// out again or kept (`layout.restyleBoxes`), checked node for node and
// box for box against a cascade and a layout from scratch.
test "invalidate: the reftests changed a dozen ways restyle and lay out as from scratch" {
    const layout = @import("layout.zig");
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tools/testdata/web/reftests", .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(io);
    var names_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer names_arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".html")) continue;
        try names.append(names_arena.allocator(), try names_arena.allocator().dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.f);
    var fixed: layout.FixedFonts = .{};
    var compared: usize = 0;
    var kept: usize = 0;
    for (names.items) |name| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const src = try dir.readFileAlloc(io, name, a, .limited(1 << 20));
        var f = try Fixture.init(a, src);
        var l = try layout.layoutDocument(a, f.doc, &f.old, fixed.fonts(), 320, 240);
        var prng = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(0, name));
        const rnd = prng.random();
        // The page's elements and the classes its rules name.
        var els: std.ArrayList(NodeId) = .empty;
        var classes: std.ArrayList([]const u8) = .empty;
        var kit = f.deps.keys.keyIterator();
        while (kit.next()) |k| if (k.*[0] == '.') try classes.append(a, k.*[1..]);
        var round: usize = 0;
        while (round < 12) : (round += 1) {
            els.clearRetainingCapacity();
            var w = f.doc.walk(dom.document_id);
            while (w.next()) |id| if (f.doc.get(id).kind == .element and !f.doc.isHtml(id, "html") and !f.doc.isHtml(id, "head") and !f.doc.isHtml(id, "body")) try els.append(a, id);
            if (els.items.len == 0) break;
            const e = els.items[rnd.uintLessThan(usize, els.items.len)];
            var change: Change = .{};
            switch (round % 5) {
                0, 3 => {
                    const cls = if (classes.items.len > 0) classes.items[rnd.uintLessThan(usize, classes.items.len)] else "x";
                    const cur = f.doc.getAttr(e, "class") orelse "";
                    const next = if (hasToken(cur, cls)) "" else try std.fmt.allocPrint(a, "{s} {s}", .{ cur, cls });
                    change = try attrChange(f.doc, e, "class", next);
                },
                1 => {
                    const was = f.doc.hovered;
                    f.doc.hovered = e;
                    change = .{ .kind = .hover, .node = e, .child = was orelse 0 };
                },
                2 => {
                    const parent = f.doc.get(e).parent orelse continue;
                    const next = f.doc.get(e).next;
                    f.doc.detach(e);
                    change = .{ .kind = .removed, .node = parent, .child = e, .next = next orelse 0, .next_known = true };
                },
                else => {
                    const d = try f.doc.createElement(.html, if (rnd.boolean()) "div" else "span");
                    if (classes.items.len > 0) try f.doc.setAttr(d, "class", classes.items[rnd.uintLessThan(usize, classes.items.len)]);
                    const t = try f.doc.createText("inserted text");
                    f.doc.appendChild(d, t);
                    f.doc.insertBefore(f.doc.get(e).parent.?, d, e);
                    change = .{ .kind = .inserted, .node = f.doc.get(e).parent.?, .child = d };
                },
            }
            const old = f.old;
            const r = f.restyle(&.{change}) catch |err| {
                std.debug.print("{s}: round {d} ({s})\n", .{ name, round, @tagName(change.kind) });
                return err;
            };
            const moves = r.plan.full or r.plan.layout or r.plan.laysOut(&f.old) or layoutChange(f.doc, &old, &f.old, r.changed) != null;
            const fresh = try layout.layoutDocument(a, f.doc, &f.old, fixed.fonts(), 320, 240);
            if (!moves and try layout.restyleBoxes(l, &old, &f.old)) {
                kept += 1;
                var buf: [400]u8 = undefined;
                if (layout.firstDifference(l, fresh, &buf)) |diff| {
                    std.debug.print("{s}: round {d} ({s}), the kept layout: {s}\n", .{ name, round, @tagName(change.kind), diff });
                    return error.TestUnexpectedResult;
                }
            }
            l = fresh;
            compared += 1;
        }
    }
    std.debug.print("invalidate: {d} restyles over the reftests compared with cascades from scratch ({d} layouts kept, each compared box for box)\n", .{ compared, kept });
    try std.testing.expect(compared > 100);
}

/// Pictures a test hands the layout, their sizes set as it goes (a
/// picture "arriving").
const SweepImages = struct {
    sizes: std.AutoHashMapUnmanaged(NodeId, [2]u32) = .empty,
    const pixel = [4]u8{ 0, 0, 0, 255 };
    fn get(ctx: *anyopaque, node: NodeId) ?@import("layout.zig").Bitmap {
        const self: *SweepImages = @ptrCast(@alignCast(ctx));
        const s = self.sizes.get(node) orelse return null;
        return .{ .w = s[0], .h = s[1], .rgba = &pixel, .size = .{ @floatFromInt(s[0]), @floatFromInt(s[1]) } };
    }
    const vtable: @import("layout.zig").Images.VTable = .{ .get = get };
    fn images(self: *SweepImages) @import("layout.zig").Images {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
};

/// The declarations the sweep's `style` changes set: what moves boxes.
const sweep_styles = [_][]const u8{
    "padding: 7px",                                  "padding-left: 20%",               "margin-top: 13px",                   "margin: 0 auto; width: 60%",
    "width: 120px",                                  "height: 40px",                    "height: 50%",                        "min-height: 30px",
    "display: none",                                 "display: inline-block",           "display: block",                     "display: inline",
    "display: flex",                                 "display: flex; flex-direction: column", "display: grid; grid-template-columns: 1fr 2fr", "display: table",
    "float: left; width: 50px; height: 20px",        "float: right; width: 30%",        "clear: both",                        "position: absolute; top: 5px; left: 7px",
    "position: absolute; right: 0; bottom: 0; width: 40px", "position: relative; top: 3px; left: -2px", "position: fixed; top: 0; left: 0; right: 0", "position: sticky; top: 0",
    "font-size: 22px",                               "line-height: 30px",               "white-space: nowrap",                "text-align: center",
    "flex-grow: 1",                                  "flex: 0 0 80px",                  "overflow: hidden",                   "border: 3px solid",
    "box-sizing: border-box; width: 100px; padding: 10px", "columns: 2",                "text-transform: uppercase",          "direction: rtl",
    "transform: translate(4px, 6px)",                "color: red",                      "visibility: hidden",                 "list-style-position: inside",
    // A filter, a backdrop filter and `contain: paint` are containing
    // blocks for absolute and fixed descendants: one that comes or goes
    // moves them, though what it paints is the painter's.
    "filter: blur(3px)",                             "backdrop-filter: invert(1)",      "contain: paint",                     "position: absolute; left: 0; right: 0; margin: 0 auto; width: 50px",
    "z-index: 2",                                    "overflow: hidden; border-radius: 9px", "position: absolute; top: 0; bottom: 0; height: 20px; margin: auto 0", "filter: drop-shadow(2px 2px 0 red)",
};

/// What the sweep inserts: blocks, inlines, floats, absolutes, flex and
/// grid items, table rows and cells, list items, pictures.
const sweep_inserts = [_][]const u8{
    "div",  "span",  "p", "float", "abs", "flexitem", "tr", "td", "li", "img", "inlineblock", "text",
};

// Every reftest page changed forty ways — a class toggled, a `style`
// that moves boxes set on a leaf, a node mid-tree or one near the root,
// text edited, blocks, inlines, floats, absolutes, flex and grid items,
// table rows and cells inserted or removed, a picture's size arriving,
// the viewport resized, the root's font size — each restyled from the
// last styles (sometimes a cascade from scratch, every pointer new) and
// laid out from the layout before (`layout.layoutDocumentFrom`), then
// compared box for box with a layout from scratch. Seeded by the file's
// name: a failure names the page, the round and the change, and
// reproduces.
test "invalidate: incremental layout over the reftests changed forty ways matches layout from scratch" {
    const layout = @import("layout.zig");
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tools/testdata/web/reftests", .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(io);
    var names_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer names_arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".html")) continue;
        try names.append(names_arena.allocator(), try names_arena.allocator().dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.f);
    var fixed: layout.FixedFonts = .{};
    var totals: struct { compared: usize = 0, reused: usize = 0, reused_boxes: usize = 0, boxes: usize = 0, widths: usize = 0 } = .{};
    const only = std.testing.environ.getPosix("INC_ONLY");
    for (names.items) |name| {
        if (only) |o| if (std.mem.indexOf(u8, name, o) == null) continue;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const src = try dir.readFileAlloc(io, name, a, .limited(1 << 20));
        var f = try Fixture.init(a, src);
        var imgs: SweepImages = .{};
        var vw: f64 = 320;
        var l = try layout.layoutDocumentWith(a, f.doc, &f.old, fixed.fonts(), imgs.images(), vw, 240);
        var prng = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(7, name));
        const rnd = prng.random();
        var els: std.ArrayList(NodeId) = .empty;
        var texts: std.ArrayList(NodeId) = .empty;
        var classes: std.ArrayList([]const u8) = .empty;
        var kit = f.deps.keys.keyIterator();
        while (kit.next()) |k| if (k.*[0] == '.') try classes.append(a, k.*[1..]);
        var round: usize = 0;
        while (round < 40) : (round += 1) {
            els.clearRetainingCapacity();
            texts.clearRetainingCapacity();
            var w = f.doc.walk(dom.document_id);
            while (w.next()) |id| {
                const nd = f.doc.get(id);
                if (nd.kind == .text and nd.parent != null and !f.doc.isHtml(nd.parent.?, "style")) try texts.append(a, id);
                if (nd.kind == .element and !f.doc.isHtml(id, "html") and !f.doc.isHtml(id, "head") and !f.doc.isHtml(id, "style") and !f.doc.isHtml(id, "body") and !f.doc.isHtml(id, "title") and !f.doc.isHtml(id, "meta")) try els.append(a, id);
            }
            if (els.items.len == 0) break;
            // Leaves, mid-tree and near the root alike: an element by the
            // depth band the round asks for.
            const e = blk: {
                const band = round % 3;
                var tries: usize = 0;
                while (tries < 8) : (tries += 1) {
                    const cand = els.items[rnd.uintLessThan(usize, els.items.len)];
                    var depth: usize = 0;
                    var p = f.doc.get(cand).parent;
                    while (p) |pid| : (p = f.doc.get(pid).parent) depth += 1;
                    const leaf = f.doc.get(cand).first_child == null or f.doc.childCount(cand) == 1;
                    if ((band == 0 and leaf) or (band == 1 and depth >= 4 and !leaf) or (band == 2 and depth <= 3)) break :blk cand;
                }
                break :blk els.items[rnd.uintLessThan(usize, els.items.len)];
            };
            var desc: [160]u8 = undefined;
            var what: []const u8 = "";
            var changes: [2]Change = undefined;
            var nchanges: usize = 1;
            var whole = false;
            const kind = rnd.uintLessThan(usize, 12);
            switch (kind) {
                0 => {
                    const cls = if (classes.items.len > 0) classes.items[rnd.uintLessThan(usize, classes.items.len)] else "x";
                    const cur = f.doc.getAttr(e, "class") orelse "";
                    const next = if (hasToken(cur, cls)) "" else try std.fmt.allocPrint(a, "{s} {s}", .{ cur, cls });
                    changes[0] = try attrChange(f.doc, e, "class", next);
                    what = std.fmt.bufPrint(&desc, "class \"{s}\" on node {d} ({s})", .{ next, e, f.doc.get(e).name }) catch "class";
                },
                1, 2, 3 => {
                    const decl = sweep_styles[rnd.uintLessThan(usize, sweep_styles.len)];
                    changes[0] = try attrChange(f.doc, e, "style", decl);
                    what = std.fmt.bufPrint(&desc, "style \"{s}\" on node {d} ({s})", .{ decl, e, f.doc.get(e).name }) catch "style";
                },
                4 => {
                    if (texts.items.len == 0) continue;
                    const t = texts.items[rnd.uintLessThan(usize, texts.items.len)];
                    const words = [_][]const u8{ "x", "a longer run of words that wraps at a narrow width", "", "  spaced  out  ", "UPPER lower" };
                    const nt = f.doc.node(t);
                    nt.text.clearRetainingCapacity();
                    try nt.text.appendSlice(f.doc.a, words[rnd.uintLessThan(usize, words.len)]);
                    changes[0] = .{ .kind = .text, .node = t };
                    changes[0].name_len = 0;
                    what = std.fmt.bufPrint(&desc, "text of node {d} set to \"{s}\"", .{ t, nt.text.items }) catch "text";
                },
                5 => {
                    const parent = f.doc.get(e).parent orelse continue;
                    const next = f.doc.get(e).next;
                    f.doc.detach(e);
                    changes[0] = .{ .kind = .removed, .node = parent, .child = e, .next = next orelse 0, .next_known = true };
                    what = std.fmt.bufPrint(&desc, "node {d} ({s}) removed", .{ e, f.doc.get(e).name }) catch "removed";
                },
                6, 7 => {
                    const ins = sweep_inserts[rnd.uintLessThan(usize, sweep_inserts.len)];
                    const tag: []const u8 = if (std.mem.eql(u8, ins, "float") or std.mem.eql(u8, ins, "abs") or std.mem.eql(u8, ins, "flexitem") or std.mem.eql(u8, ins, "inlineblock")) "div" else if (std.mem.eql(u8, ins, "text")) "span" else ins;
                    const d = try f.doc.createElement(.html, tag);
                    if (std.mem.eql(u8, ins, "float")) try f.doc.setAttr(d, "style", "float: left; width: 40px; height: 15px");
                    if (std.mem.eql(u8, ins, "abs")) try f.doc.setAttr(d, "style", "position: absolute; top: 2px; left: 3px; width: 20px");
                    if (std.mem.eql(u8, ins, "flexitem")) try f.doc.setAttr(d, "style", "flex: 1 1 30px");
                    if (std.mem.eql(u8, ins, "inlineblock")) try f.doc.setAttr(d, "style", "display: inline-block; width: 25px");
                    if (std.mem.eql(u8, ins, "img")) {
                        try f.doc.setAttr(d, "width", "30");
                        try f.doc.setAttr(d, "height", "20");
                    }
                    if (classes.items.len > 0 and rnd.boolean()) try f.doc.setAttr(d, "class", classes.items[rnd.uintLessThan(usize, classes.items.len)]);
                    if (!std.mem.eql(u8, ins, "img")) {
                        const t = try f.doc.createText("inserted text that is long enough to wrap");
                        f.doc.appendChild(d, t);
                    }
                    const parent = if (rnd.boolean()) e else f.doc.get(e).parent.?;
                    if (parent == e) f.doc.appendChild(e, d) else f.doc.insertBefore(parent, d, e);
                    changes[0] = .{ .kind = .inserted, .node = parent, .child = d };
                    what = std.fmt.bufPrint(&desc, "a {s} inserted into node {d} ({s})", .{ ins, parent, f.doc.get(parent).name }) catch "inserted";
                },
                8 => {
                    const was = f.doc.hovered;
                    f.doc.hovered = e;
                    changes[0] = .{ .kind = .hover, .node = e, .child = was orelse 0 };
                    what = "the hover moved";
                },
                9 => {
                    // A picture's size arrives (or changes) for an img.
                    var w2 = f.doc.walk(dom.document_id);
                    var img: ?NodeId = null;
                    while (w2.next()) |id| if (f.doc.isHtml(id, "img") and rnd.uintLessThan(usize, 3) == 0) {
                        img = id;
                    };
                    nchanges = 0;
                    if (img) |im| {
                        try imgs.sizes.put(a, im, .{ 16 + rnd.uintLessThan(u32, 200), 10 + rnd.uintLessThan(u32, 120) });
                        what = std.fmt.bufPrint(&desc, "a picture's size arrived for node {d}", .{im}) catch "picture";
                    } else {
                        // None: a whole cascade instead (every style new).
                        whole = true;
                        what = "a whole cascade";
                    }
                },
                10 => {
                    const widths = [_]f64{ 320, 200, 480, 321 };
                    vw = widths[rnd.uintLessThan(usize, widths.len)];
                    nchanges = 0;
                    what = std.fmt.bufPrint(&desc, "the viewport resized to {d}", .{vw}) catch "resize";
                },
                else => {
                    const root = f.byTag("html");
                    const sizes = [_][]const u8{ "font-size: 20px", "font-size: 12px", "" };
                    changes[0] = try attrChange(f.doc, root, "style", sizes[rnd.uintLessThan(usize, sizes.len)]);
                    what = "the root's font size";
                },
            }
            if (whole) {
                f.old = try style.computeWith(a, f.doc, &f.cascade, test_env);
            } else if (nchanges > 0) {
                _ = f.restyle(changes[0..nchanges]) catch |err| {
                    std.debug.print("{s}: round {d} ({s}): the restyle failed\n", .{ name, round, what });
                    return err;
                };
            }
            const inc = try layout.layoutDocumentFrom(a, f.doc, &f.old, fixed.fonts(), imgs.images(), vw, 240, l);
            const fresh = try layout.layoutDocumentWith(a, f.doc, &f.old, fixed.fonts(), imgs.images(), vw, 240);
            var buf: [600]u8 = undefined;
            if (layout.firstDifference(inc, fresh, &buf)) |diff| {
                std.debug.print("{s}: round {d} ({s}): the incremental layout differs from scratch: {s}\n", .{ name, round, what, diff });
                if (std.testing.environ.getPosix("INC_DUMP") != null) {
                    for ([2]*layout.Layout{ inc, fresh }, 0..) |lx, which| {
                        for (0..lx.boxes.len) |bi| for (lx.get(@intCast(bi)).lines.items, 0..) |ln, li| {
                            if (ln.frag_count > 0 and ln.first_frag < 12) std.debug.print("  {s}: box {d} line {d} holds {d}..{d}\n", .{ if (which == 0) "inc" else "fresh", bi, li, ln.first_frag, ln.first_frag + ln.frag_count });
                        };
                    }
                    for (0..@max(inc.fragments.len, fresh.fragments.len)) |fi| {
                        const fa = if (fi < inc.fragments.len) inc.fragments.get(fi) else null;
                        const fb = if (fi < fresh.fragments.len) fresh.fragments.get(fi) else null;
                        std.debug.print("  frag {d}: box {?d} {s} \"{s}\" | box {?d} {s} \"{s}\"\n", .{ fi, if (fa) |x| x.box else null, if (fa) |x| @tagName(x.kind) else "", if (fa) |x| x.text[0..@min(x.text.len, 12)] else "", if (fb) |x| x.box else null, if (fb) |x| @tagName(x.kind) else "", if (fb) |x| x.text[0..@min(x.text.len, 12)] else "" });
                    }
                    for (0..inc.boxes.len) |bi| {
                        const bx = inc.get(@intCast(bi));
                        const fx = fresh.get(@intCast(bi));
                        std.debug.print("  box {d}: {s} node {?d} parent {?d} entry {d} same {} match {d} laid {}/{} pos {s} float {s} display {s} at {d},{d} {d}x{d} / {d},{d} {d}x{d}\n", .{ bi, @tagName(bx.kind), bx.node, bx.parent, bx.entry, inc.same[bi].subtree, inc.match[bi], bx.laid_out, fx.laid_out, @tagName(bx.style.position), @tagName(bx.style.float), @tagName(bx.style.display), bx.x, bx.y, bx.w, bx.h, fx.x, fx.y, fx.w, fx.h });
                    }
                    for (0..inc.boxes.len) |bi| {
                        const bx = inc.get(@intCast(bi));
                        const m = inc.match[bi];
                        if (m < l.boxes.len) {
                            const ob = l.get(m);
                            std.debug.print("  box {d}: style {*} padding {any} / old box {d} style {*} padding {any} used {any} attr {s}\n", .{ bi, bx.style, bx.style.padding, m, ob.style, ob.style.padding, ob.padding, if (bx.node) |nd| f.doc.getAttr(nd, "style") orelse "-" else "-" });
                        }
                    }
                    std.debug.print("  absolutes inc:", .{});
                    for (inc.absolutes.items) |ab| std.debug.print(" {d}", .{ab.box});
                    std.debug.print("\n  absolutes fresh:", .{});
                    for (fresh.absolutes.items) |ab| std.debug.print(" {d}", .{ab.box});
                    std.debug.print("\n  absolutes before:", .{});
                    for (l.absolutes.items) |ab| std.debug.print(" {d}", .{ab.box});
                    std.debug.print("\n", .{});
                }
                return error.TestUnexpectedResult;
            }
            totals.compared += 1;
            totals.reused += inc.inc.reused;
            totals.reused_boxes += inc.inc.reused_boxes;
            totals.widths += inc.inc.widths_reused;
            totals.boxes += inc.boxes.len;
            l = inc;
        }
    }
    std.debug.print("invalidate: {d} incremental layouts over the reftests compared with layouts from scratch: {d} subtrees copied, {d} of {d} boxes; {d} intrinsic widths kept\n", .{ totals.compared, totals.reused, totals.reused_boxes, totals.boxes, totals.widths });
    if (only == null) try std.testing.expect(totals.compared > 2000);
}
