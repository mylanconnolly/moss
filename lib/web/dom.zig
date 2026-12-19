//! The document tree the HTML parser builds and everything above it
//! reads: nodes in one arena-backed list addressed by index (no
//! pointers, no cycles — it serializes, and a subtree is a number), the
//! tree links as indices, an element's attributes as a list beside it,
//! text as a growable buffer the parser appends to. A `Document` owns
//! its nodes through the allocator it was given and frees nothing
//! piecemeal: the arena that made it drops it whole.
const std = @import("std");
const store = @import("store.zig");

pub const Error = error{OutOfMemory};

/// A node's index. Node 0 is always the document.
pub const NodeId = u32;
pub const document_id: NodeId = 0;

/// `other`: an element made by script in a namespace the parser never
/// produces (its URI is the node's `ns_uri`).
pub const Namespace = enum(u8) { html, svg, mathml, other };

/// Element state that is not an attribute: a checkbox or radio's
/// checkedness once the user or a script has set it (the `checked`
/// attribute is only the default until then).
/// `freed`: the slot was reclaimed (`sweep`) and waits in `free_ids`;
/// nothing reaches it until `add` hands it out again.
/// `owns_strings`: the node's name, attribute names and values and
/// namespace URI are its own allocations (a node a script made, or one
/// adopted from a fragment parse), freed with it; a parser's node shares
/// its strings with the token stream and static names.
/// `ce`: the element's custom element state (HTML §4.13: "undefined"
/// or "uncustomized" is `none` — which of the two a name tells — then
/// `custom` once upgraded or constructed, `failed` when that threw).
/// `script_started`: a script element's "already started" (it ran, or
/// will run, once). `shadow_closed`: a shadow root's mode is closed.
/// `popover_open`: the popover is showing (HTML §6.12, `showPopover`).
pub const Flags = packed struct(u16) { checked_set: bool = false, checked: bool = false, freed: bool = false, owns_strings: bool = false, ce: CeState = .none, script_started: bool = false, shadow_closed: bool = false, popover_open: bool = false, _pad: u7 = 0 };

pub const CeState = enum(u2) { none, custom, failed, precustomized };

/// HTML §4.13.2: a valid custom element name — a lowercase ASCII
/// letter first, a hyphen somewhere, no uppercase ASCII, and none of
/// the hyphenated names SVG and MathML already use.
pub fn validCustomName(name: []const u8) bool {
    if (name.len < 2 or name[0] < 'a' or name[0] > 'z') return false;
    var hyphen = false;
    for (name) |c| {
        if (c == '-') hyphen = true;
        if (c >= 'A' and c <= 'Z') return false;
        // HTML's valid element local name (whatwg/html#7991): after an
        // ASCII letter, anything but NUL, whitespace, `/` and `>`.
        switch (c) {
            0, '\t', '\n', 0x0c, '\r', ' ', '/', '>' => return false,
            else => {},
        }
    }
    if (!hyphen) return false;
    const reserved = [_][]const u8{ "annotation-xml", "color-profile", "font-face", "font-face-src", "font-face-uri", "font-face-format", "font-face-name", "missing-glyph" };
    for (reserved) |r| if (std.mem.eql(u8, r, name)) return false;
    return true;
}

/// The elements that may host a shadow root (DOM §4.2.14 "attach a
/// shadow root" step 3): a valid custom element name, or one of these.
pub fn validShadowHost(n: *const Node) bool {
    if (n.kind != .element or n.namespace != .html) return false;
    if (validCustomName(n.name)) return true;
    const names = [_][]const u8{ "article", "aside", "blockquote", "body", "div", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "main", "nav", "p", "section", "span" };
    for (names) |x| if (std.mem.eql(u8, x, n.name)) return true;
    return false;
}

/// Selectors 4 `:defined`: an element whose custom element state is
/// "uncustomized" or "custom" — anything but a valid custom element
/// name not (yet) upgraded, or one whose construction failed.
pub fn isDefined(d: *const Document, id: NodeId) bool {
    const n = d.get(id);
    return switch (n.flags.ce) {
        .custom => true,
        .failed, .precustomized => false,
        .none => !(n.namespace == .html and validCustomName(n.name)),
    };
}

pub const Kind = enum(u8) { document, doctype, element, text, comment, fragment };

pub const Attr = struct {
    name: []const u8,
    value: []const u8,
    /// A foreign attribute's prefix and namespace (`xlink:href` on an
    /// SVG element); null for the ordinary case.
    prefix: ?[]const u8 = null,
};

pub const QuirksMode = enum(u8) { no_quirks, limited_quirks, quirks };

pub const AdoptedSheet = struct { scope: NodeId, sheet: u32 };

pub const Node = struct {
    kind: Kind,
    parent: ?NodeId = null,
    first_child: ?NodeId = null,
    last_child: ?NodeId = null,
    prev: ?NodeId = null,
    next: ?NodeId = null,
    /// Elements: the local name (lowercased for HTML; as adjusted for
    /// foreign content). Doctypes: the name.
    name: []const u8 = "",
    namespace: Namespace = .html,
    attrs: std.ArrayList(Attr) = .empty,
    /// Text and comments: the data. Doctypes: unused.
    text: std.ArrayList(u8) = .empty,
    /// Doctypes only.
    public_id: ?[]const u8 = null,
    system_id: ?[]const u8 = null,
    /// Elements in the `other` namespace: its URI.
    ns_uri: ?[]const u8 = null,
    flags: Flags = .{},
    /// A `template` element's contents: a fragment node that is not one
    /// of the element's children.
    template_contents: ?NodeId = null,
    /// A shadow host's shadow root (an element), or a shadow root's host
    /// (a fragment that is a shadow root): DOM §4.8. A shadow root is not
    /// one of its host's children; its children are the shadow tree.
    shadow: ?NodeId = null,
    /// A shadow root's init (DOM §4.8): kept on the node, not on its
    /// wrapper, which a collection may drop while the host lives.
    shadow_init: ShadowInit = .{},
};

/// `attachShadow`'s dictionary, and whether the parser made the root
/// (`<template shadowrootmode>`, which `attachShadow` may take over).
pub const ShadowInit = packed struct(u8) { delegates_focus: bool = false, clonable: bool = false, serializable: bool = false, manual: bool = false, declarative: bool = false, _: u3 = 0 };

pub const Document = struct {
    a: std.mem.Allocator,
    /// Chunked: an appended node never moves the others (`store`).
    nodes: store.Chunked(Node, 7) = .{},
    /// Slots a `sweep` reclaimed, for `add` to use again.
    free_ids: std.ArrayList(NodeId) = .empty,
    quirks: QuirksMode = .no_quirks,
    /// Parsed with scripting enabled: `noscript` content is raw text,
    /// and the element is not rendered (HTML §15.3.1).
    scripting: bool = false,
    /// The interaction state a host keeps on the document for the
    /// selectors `:hover`, `:active` and `:focus`: the deepest element
    /// under the pointer, the one pressed, the one focused.
    hovered: ?NodeId = null,
    active: ?NodeId = null,
    focused: ?NodeId = null,
    /// Shadow roots ever attached (none: the flat tree is the node tree).
    shadow_roots: u32 = 0,
    /// Bumped by every change of the tree's shape, or of a `slot` or a
    /// slot's `name`: the flat tree's tables are built again after one.
    tree_epoch: u32 = 0,
    flat: ?*Flat = null,
    /// Constructed stylesheets' texts (`new CSSStyleSheet()`,
    /// `replaceSync`), by index; and which trees adopted which, in order
    /// (`adoptedStyleSheets`; scope 0 is the document, else a shadow
    /// root). The cascade reads both (`style.collectDocumentSheets…`).
    constructed: std.ArrayList(?[]u8) = .empty,
    adopted: std.ArrayList(AdoptedSheet) = .empty,
    /// A text control's value once it is dirty (HTML §4.10.5.4: the
    /// user edited it, or a script set `.value`), by node, in `a`. Until
    /// then the `value` attribute is the value; after, the attribute is
    /// only the default (`defaultValue`), and a framework that rewrites
    /// it on every render does not undo what the user typed.
    values: std.AutoHashMapUnmanaged(NodeId, []u8) = .empty,

    pub fn init(a: std.mem.Allocator) Error!Document {
        var d: Document = .{ .a = a };
        _ = try d.add(.{ .kind = .document });
        return d;
    }

    pub fn node(d: *Document, id: NodeId) *Node {
        return d.nodes.at(id);
    }

    pub fn get(d: *const Document, id: NodeId) *const Node {
        return d.nodes.get(id);
    }

    fn add(d: *Document, n: Node) Error!NodeId {
        if (d.free_ids.pop()) |id| {
            d.nodes.at(id).* = n;
            return id;
        }
        try d.nodes.append(d.a, n);
        return @intCast(d.nodes.len - 1);
    }

    /// Set the bit of every node under `root` (`root` included), and of
    /// every template's contents met on the way.
    pub fn markTree(d: *const Document, root: NodeId, bits: []u8) void {
        // Every kind of node, the root first (`Walker.next` is elements
        // only, and `step` starts below the root).
        bits[root / 8] |= @as(u8, 1) << @intCast(root % 8);
        if (d.get(root).template_contents) |t| if (bits[t / 8] & (@as(u8, 1) << @intCast(t % 8)) == 0) d.markTree(t, bits);
        if (d.get(root).kind == .element) if (d.get(root).shadow) |t| if (bits[t / 8] & (@as(u8, 1) << @intCast(t % 8)) == 0) d.markTree(t, bits);
        var w = d.walk(root);
        while (w.step()) |id| {
            bits[id / 8] |= @as(u8, 1) << @intCast(id % 8);
            if (d.get(id).template_contents) |t| if (bits[t / 8] & (@as(u8, 1) << @intCast(t % 8)) == 0) d.markTree(t, bits);
            // A host's shadow tree lives with it.
            if (d.get(id).kind == .element) if (d.get(id).shadow) |t| if (bits[t / 8] & (@as(u8, 1) << @intCast(t % 8)) == 0) d.markTree(t, bits);
        }
    }

    /// Reclaim every node whose bit is not set: its text and attribute
    /// lists go back to the allocator, the slot waits in `free_ids`, and
    /// `on_freed` hears of it (a host drops what it kept by the id). The
    /// document node itself is never swept. Strings a node names (its
    /// name, an attribute's name and value) may be shared or static and
    /// are left alone.
    pub fn sweep(d: *Document, bits: []const u8, ctx: *anyopaque, on_freed: ?*const fn (ctx: *anyopaque, id: NodeId) void) usize {
        var freed: usize = 0;
        var id: NodeId = 1;
        while (id < d.nodes.len) : (id += 1) {
            if (bits[id / 8] & (@as(u8, 1) << @intCast(id % 8)) != 0) continue;
            const n = d.node(id);
            if (n.flags.freed) continue;
            if (n.flags.owns_strings) {
                // A processing instruction (a comment with a name) owns its target.
                if (n.kind == .element or n.kind == .doctype or (n.kind == .comment and n.name.len > 0)) d.a.free(n.name);
                for (n.attrs.items) |at| {
                    d.a.free(at.name);
                    d.a.free(at.value);
                }
                if (n.ns_uri) |u| d.a.free(u);
                if (n.public_id) |x| d.a.free(x);
                if (n.system_id) |x| d.a.free(x);
            }
            n.text.deinit(d.a);
            n.attrs.deinit(d.a);
            d.resetControlValue(id);
            n.* = .{ .kind = .fragment, .flags = .{ .freed = true } };
            d.free_ids.append(d.a, id) catch {};
            if (on_freed) |f| f(ctx, id);
            freed += 1;
        }
        return freed;
    }

    pub fn createElement(d: *Document, ns: Namespace, name: []const u8) Error!NodeId {
        return d.add(.{ .kind = .element, .name = name, .namespace = ns });
    }

    pub fn createText(d: *Document, data: []const u8) Error!NodeId {
        const id = try d.add(.{ .kind = .text });
        try d.node(id).text.appendSlice(d.a, data);
        return id;
    }

    pub fn createComment(d: *Document, data: []const u8) Error!NodeId {
        const id = try d.add(.{ .kind = .comment });
        try d.node(id).text.appendSlice(d.a, data);
        return id;
    }

    pub fn createDoctype(d: *Document, name: []const u8, public_id: ?[]const u8, system_id: ?[]const u8) Error!NodeId {
        return d.add(.{ .kind = .doctype, .name = name, .public_id = public_id, .system_id = system_id });
    }

    pub fn createFragment(d: *Document) Error!NodeId {
        return d.add(.{ .kind = .fragment });
    }

    pub fn setAttr(d: *Document, id: NodeId, name: []const u8, value: []const u8) Error!void {
        if (d.shadow_roots > 0 and (std.mem.eql(u8, name, "slot") or std.mem.eql(u8, name, "name"))) d.tree_epoch +%= 1;
        const n = d.node(id);
        for (n.attrs.items) |*at| if (std.mem.eql(u8, at.name, name)) {
            // A node that owns its strings gives the old value back (a
            // style attribute set on every frame is the common churn).
            if (n.flags.owns_strings and at.value.ptr != value.ptr) d.a.free(at.value);
            at.value = value;
            return;
        };
        // A node that owns its strings frees the name when it is swept,
        // so the name it keeps is its own copy: callers pass literals
        // ("class", "style", "value") as freely as heap strings. Sweeping
        // a created element whose class a script had set freed the
        // literal and faulted the page (the board, 2026-12-17).
        const kept = if (n.flags.owns_strings) try d.a.dupe(u8, name) else name;
        errdefer if (n.flags.owns_strings) d.a.free(kept);
        try n.attrs.append(d.a, .{ .name = kept, .value = value });
    }

    pub fn getAttr(d: *const Document, id: NodeId, name: []const u8) ?[]const u8 {
        for (d.get(id).attrs.items) |at| if (std.mem.eql(u8, at.name, name)) return at.value;
        return null;
    }

    pub fn removeAttr(d: *Document, id: NodeId, name: []const u8) void {
        if (d.shadow_roots > 0 and (std.mem.eql(u8, name, "slot") or std.mem.eql(u8, name, "name"))) d.tree_epoch +%= 1;
        const n = d.node(id);
        for (n.attrs.items, 0..) |at, i| if (std.mem.eql(u8, at.name, name)) {
            _ = n.attrs.orderedRemove(i);
            if (n.flags.owns_strings) {
                d.a.free(at.name);
                d.a.free(at.value);
            }
            return;
        };
    }

    /// Make a node own its strings — copies of its name, its attributes'
    /// names and values, its namespace and ids, in the document's
    /// allocator — so a value set later frees the one it replaces and a
    /// sweep frees them all. A parsed element's strings are the parser's,
    /// never freed one by one: a script setting its class on every frame
    /// kept every value it ever set (2026-12-18, a host test of an idle
    /// page: 32 bytes a set, a heavy page's thousands of sets a minute).
    pub fn takeStrings(d: *Document, id: NodeId) Error!void {
        const n = d.node(id);
        if (n.flags.owns_strings) return;
        if (n.kind == .element or n.kind == .doctype or (n.kind == .comment and n.name.len > 0)) n.name = try d.a.dupe(u8, n.name);
        for (n.attrs.items) |*at| {
            at.name = try d.a.dupe(u8, at.name);
            at.value = try d.a.dupe(u8, at.value);
        }
        if (n.ns_uri) |u| n.ns_uri = try d.a.dupe(u8, u);
        if (n.public_id) |x| n.public_id = try d.a.dupe(u8, x);
        if (n.system_id) |x| n.system_id = try d.a.dupe(u8, x);
        n.flags.owns_strings = true;
    }

    pub fn hasAttr(d: *const Document, id: NodeId, name: []const u8) bool {
        return d.getAttr(id, name) != null;
    }

    /// Detach `id` from its parent (a no-op when it has none).
    pub fn detach(d: *Document, id: NodeId) void {
        const n = d.node(id);
        const p = n.parent orelse return;
        d.tree_epoch +%= 1;
        const parent = d.node(p);
        if (n.prev) |pv| d.node(pv).next = n.next else parent.first_child = n.next;
        if (n.next) |nx| d.node(nx).prev = n.prev else parent.last_child = n.prev;
        n.parent = null;
        n.prev = null;
        n.next = null;
    }

    pub fn appendChild(d: *Document, parent: NodeId, child: NodeId) void {
        d.detach(child);
        d.tree_epoch +%= 1;
        const p = d.node(parent);
        const c = d.node(child);
        c.parent = parent;
        c.prev = p.last_child;
        c.next = null;
        if (p.last_child) |l| d.node(l).next = child else p.first_child = child;
        p.last_child = child;
    }

    /// Insert `child` into `parent` before `before` (null: at the end).
    pub fn insertBefore(d: *Document, parent: NodeId, child: NodeId, before: ?NodeId) void {
        const b = before orelse return d.appendChild(parent, child);
        d.detach(child);
        d.tree_epoch +%= 1;
        const c = d.node(child);
        const bn = d.node(b);
        c.parent = parent;
        c.next = b;
        c.prev = bn.prev;
        if (bn.prev) |pv| d.node(pv).next = child else d.node(parent).first_child = child;
        bn.prev = child;
    }

    /// Move every child of `from` to the end of `to`, in order.
    pub fn reparentChildren(d: *Document, from: NodeId, to: NodeId) void {
        while (d.node(from).first_child) |c| d.appendChild(to, c);
    }

    pub fn isElement(d: *const Document, id: NodeId, ns: Namespace, name: []const u8) bool {
        const n = d.get(id);
        return n.kind == .element and n.namespace == ns and std.mem.eql(u8, n.name, name);
    }

    pub fn isHtml(d: *const Document, id: NodeId, name: []const u8) bool {
        return d.isElement(id, .html, name);
    }

    /// A checkbox or radio's checkedness: what the user or a script set,
    /// else the `checked` attribute (its default).
    pub fn isChecked(d: *const Document, id: NodeId) bool {
        const n = d.get(id);
        return if (n.flags.checked_set) n.flags.checked else d.hasAttr(id, "checked");
    }

    pub fn setChecked(d: *Document, id: NodeId, on: bool) void {
        const n = d.node(id);
        n.flags.checked_set = true;
        n.flags.checked = on;
    }

    /// A text control's value as the user sees it and a form sends it:
    /// its dirty value, else its `value` attribute (a textarea's
    /// default is its text, the caller's to read).
    pub fn controlValue(d: *const Document, id: NodeId) ?[]const u8 {
        if (d.values.get(id)) |v| return v;
        return d.getAttr(id, "value");
    }

    /// The user or a script set the control's value: it is dirty now,
    /// and keeps a copy of `v`.
    pub fn setControlValue(d: *Document, id: NodeId, v: []const u8) Error!void {
        const kept = try d.a.dupe(u8, v);
        errdefer d.a.free(kept);
        const gop = try d.values.getOrPut(d.a, id);
        if (gop.found_existing) d.a.free(gop.value_ptr.*);
        gop.value_ptr.* = kept;
    }

    /// Back to the default (a form's reset; the node swept).
    pub fn resetControlValue(d: *Document, id: NodeId) void {
        if (d.values.fetchRemove(id)) |kv| d.a.free(kv.value);
    }

    pub fn childCount(d: *const Document, id: NodeId) usize {
        var n: usize = 0;
        var c = d.get(id).first_child;
        while (c) |cid| : (c = d.get(cid).next) n += 1;
        return n;
    }

    /// The concatenated text of a subtree (its descendant text nodes).
    pub fn textContent(d: *const Document, id: NodeId, a: std.mem.Allocator) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try d.appendText(id, a, &out);
        return out.items;
    }

    fn appendText(d: *const Document, id: NodeId, a: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
        const n = d.get(id);
        if (n.kind == .text) return out.appendSlice(a, n.text.items);
        var c = n.first_child;
        while (c) |cid| : (c = d.get(cid).next) try d.appendText(cid, a, out);
    }

    // ------------------------------------------------------ shadow trees

    /// Attach a shadow root to `host` (DOM §4.2.14's "attach a shadow
    /// root"; the caller checked the host may have one): a fragment node
    /// whose `shadow` names the host, and the host's `shadow` it.
    pub fn attachShadow(d: *Document, host: NodeId, closed: bool) Error!NodeId {
        const root = try d.add(.{ .kind = .fragment, .shadow = host });
        d.node(root).flags.shadow_closed = closed;
        d.node(host).shadow = root;
        d.shadow_roots += 1;
        d.tree_epoch +%= 1;
        return root;
    }

    /// Whether `id` is a shadow root.
    pub fn isShadowRoot(d: *const Document, id: NodeId) bool {
        const n = d.get(id);
        return n.kind == .fragment and n.shadow != null;
    }

    /// The root of the tree `id` is in: the document, a shadow root, or
    /// the top of a detached subtree (DOM's "root").
    pub fn treeRoot(d: *const Document, id: NodeId) NodeId {
        var cur = id;
        while (d.get(cur).parent) |p| cur = p;
        return cur;
    }

    /// The node's parent across a shadow boundary: a shadow root's is
    /// its host (DOM's "shadow-including" parent).
    pub fn shadowParent(d: *const Document, id: NodeId) ?NodeId {
        const n = d.get(id);
        if (n.parent) |p| return p;
        if (n.kind == .fragment) return n.shadow;
        return null;
    }

    /// Whether `id` is connected: its shadow-including root is the
    /// document node.
    pub fn isConnected(d: *const Document, id: NodeId) bool {
        var cur: NodeId = id;
        while (d.shadowParent(cur)) |p| cur = p;
        return cur == document_id;
    }

    /// Shadow-including tree order under `root` (the root first), DOM
    /// §4.2.2.1: a host's shadow root and its tree come right after the
    /// host, before the host's children.
    pub fn shadowWalk(d: *const Document, root: NodeId) ShadowWalker {
        return .{ .d = d, .root = root, .cur = root };
    }

    pub const ShadowWalker = struct {
        d: *const Document,
        root: NodeId,
        cur: ?NodeId,
        started: bool = false,

        /// The next node, any kind (the root first).
        pub fn next(w: *ShadowWalker) ?NodeId {
            if (!w.started) {
                w.started = true;
                return w.cur;
            }
            const cur = w.cur orelse return null;
            const d = w.d;
            const n = d.get(cur);
            if (n.kind == .element) if (n.shadow) |sr| {
                w.cur = sr;
                return sr;
            };
            if (n.first_child) |c| {
                w.cur = c;
                return c;
            }
            var up: NodeId = cur;
            while (true) {
                if (up == w.root) break;
                const un = d.get(up);
                if (un.next) |nx| {
                    w.cur = nx;
                    return nx;
                }
                if (un.parent) |p| {
                    up = p;
                    continue;
                }
                // The top of a shadow tree: on to its host's children.
                if (un.kind == .fragment) if (un.shadow) |host| {
                    if (d.get(host).first_child) |c| {
                        w.cur = c;
                        return c;
                    }
                    up = host;
                    continue;
                };
                break;
            }
            w.cur = null;
            return null;
        }
    };

    /// The flat tree (CSS Scoping §2.2, DOM §4.2.2.3): what is rendered.
    /// A shadow host's children there are its shadow root's children; a
    /// slot's are the nodes assigned to it (the host's children whose
    /// `slot` names it — text and an element without one go to the
    /// unnamed slot — each to the first such slot in tree order), or its
    /// own children when none are; a host's child assigned to no slot is
    /// not in it. With no shadow root in the document the flat tree is
    /// the node tree, and every query below answers from the links. A
    /// structural change bumps `tree_epoch`; the next query builds the
    /// tables again (O(nodes)).
    pub const Flat = struct {
        epoch: u32,
        parent: []NodeId,
        first: []NodeId,
        next: []NodeId,
        /// A slottable's assigned slot.
        slot: []NodeId,
    };

    pub const no_node: NodeId = std.math.maxInt(NodeId);

    fn flatTables(d: *const Document) ?*const Flat {
        if (d.shadow_roots == 0) return null;
        const dm: *Document = @constCast(d);
        if (dm.flat) |f| if (f.epoch == d.tree_epoch and f.parent.len == d.nodes.len) return f;
        dm.buildFlat() catch return null;
        return dm.flat;
    }

    fn buildFlat(d: *Document) Error!void {
        const n = d.nodes.len;
        const f: *Flat = if (d.flat) |old| blk: {
            if (old.parent.len != n) {
                d.a.free(old.parent);
                d.a.free(old.first);
                d.a.free(old.next);
                d.a.free(old.slot);
                old.parent = try d.a.alloc(NodeId, n);
                old.first = try d.a.alloc(NodeId, n);
                old.next = try d.a.alloc(NodeId, n);
                old.slot = try d.a.alloc(NodeId, n);
            }
            break :blk old;
        } else blk: {
            const nf = try d.a.create(Flat);
            nf.* = .{ .epoch = 0, .parent = try d.a.alloc(NodeId, n), .first = try d.a.alloc(NodeId, n), .next = try d.a.alloc(NodeId, n), .slot = try d.a.alloc(NodeId, n) };
            d.flat = nf;
            break :blk nf;
        };
        @memset(f.parent, no_node);
        @memset(f.first, no_node);
        @memset(f.next, no_node);
        @memset(f.slot, no_node);
        // Slot assignment, host by host: the first slot of each name in
        // the shadow tree's order.
        var id: NodeId = 0;
        while (id < n) : (id += 1) {
            const h = d.get(id);
            if (h.flags.freed or h.kind != .element) continue;
            const root = h.shadow orelse continue;
            var c = h.first_child;
            while (c) |cid| : (c = d.get(cid).next) {
                const cn = d.get(cid);
                if (cn.kind != .element and cn.kind != .text) continue;
                const want: []const u8 = if (cn.kind == .element) (d.getAttr(cid, "slot") orelse "") else "";
                var w = d.walk(root);
                while (w.next()) |s| {
                    if (!d.isHtml(s, "slot")) continue;
                    if (std.mem.eql(u8, d.getAttr(s, "name") orelse "", want)) {
                        f.slot[cid] = s;
                        break;
                    }
                }
            }
        }
        // The children, parent by parent.
        id = 0;
        while (id < n) : (id += 1) {
            const p = d.get(id);
            if (p.flags.freed) continue;
            switch (p.kind) {
                .element, .document => {},
                // A shadow root's children are its host's.
                .fragment => if (p.shadow != null) continue,
                else => continue,
            }
            var last: NodeId = no_node;
            const link = struct {
                fn one(fl: *Flat, parent: NodeId, child: NodeId, tail: *NodeId) void {
                    fl.parent[child] = parent;
                    if (tail.* == no_node) fl.first[parent] = child else fl.next[tail.*] = child;
                    tail.* = child;
                }
            }.one;
            if (p.kind == .element and p.shadow != null) {
                var c = d.get(p.shadow.?).first_child;
                while (c) |cid| : (c = d.get(cid).next) link(f, id, cid, &last);
                continue;
            }
            if (p.kind == .element and p.namespace == .html and std.mem.eql(u8, p.name, "slot")) {
                // Assigned nodes: the host's children that chose it.
                const root = d.treeRoot(id);
                if (d.isShadowRoot(root)) {
                    const host = d.get(root).shadow.?;
                    var c = d.get(host).first_child;
                    while (c) |cid| : (c = d.get(cid).next) if (f.slot[cid] == id) link(f, id, cid, &last);
                }
                if (last != no_node) continue;
            }
            var c = p.first_child;
            while (c) |cid| : (c = d.get(cid).next) {
                // A host's light children are its slots' to place.
                link(f, id, cid, &last);
            }
        }
        f.epoch = d.tree_epoch;
    }

    /// The parent in the flat tree (null: the document, or a node not
    /// rendered: a host's child no slot takes, a shadow root).
    pub fn flatParent(d: *const Document, id: NodeId) ?NodeId {
        const f = d.flatTables() orelse return d.get(id).parent;
        const p = f.parent[id];
        return if (p == no_node) null else p;
    }

    pub fn flatFirst(d: *const Document, id: NodeId) ?NodeId {
        const f = d.flatTables() orelse return d.get(id).first_child;
        const c = f.first[id];
        return if (c == no_node) null else c;
    }

    pub fn flatNext(d: *const Document, id: NodeId) ?NodeId {
        const f = d.flatTables() orelse return d.get(id).next;
        const c = f.next[id];
        return if (c == no_node) null else c;
    }

    /// The slot a slottable is assigned to, if any.
    pub fn assignedSlot(d: *const Document, id: NodeId) ?NodeId {
        const f = d.flatTables() orelse return null;
        const s = f.slot[id];
        return if (s == no_node) null else s;
    }

    /// The elements (and text) in flat-tree order under `root`, root
    /// excluded: what style and layout walk.
    pub fn flatWalk(d: *const Document, root: NodeId) FlatWalker {
        return .{ .d = d, .root = root, .cur = root };
    }

    pub const FlatWalker = struct {
        d: *const Document,
        root: NodeId,
        cur: ?NodeId,

        pub fn next(w: *FlatWalker) ?NodeId {
            while (true) {
                const id = w.step() orelse return null;
                if (w.d.get(id).kind == .element) return id;
            }
        }

        pub fn step(w: *FlatWalker) ?NodeId {
            const cur = w.cur orelse return null;
            if (w.d.flatFirst(cur)) |c| {
                w.cur = c;
                return c;
            }
            var up: ?NodeId = cur;
            while (up) |u| {
                if (u == w.root) break;
                if (w.d.flatNext(u)) |nx| {
                    w.cur = nx;
                    return nx;
                }
                up = w.d.flatParent(u);
            }
            w.cur = null;
            return null;
        }
    };

    /// The elements in document order under `root` (root excluded).
    pub const Walker = struct {
        d: *const Document,
        root: NodeId,
        cur: ?NodeId,

        pub fn next(w: *Walker) ?NodeId {
            while (true) {
                const id = w.step() orelse return null;
                if (w.d.get(id).kind == .element) return id;
            }
        }

        /// The next node in document order, any kind; template contents
        /// are not children and are not entered.
        pub fn step(w: *Walker) ?NodeId {
            const cur = w.cur orelse return null;
            const n = w.d.get(cur);
            if (n.first_child) |c| {
                w.cur = c;
                return c;
            }
            var up: ?NodeId = cur;
            while (up) |u| {
                if (u == w.root) break;
                const un = w.d.get(u);
                if (un.next) |nx| {
                    w.cur = nx;
                    return nx;
                }
                up = un.parent;
            }
            w.cur = null;
            return null;
        }
    };

    pub fn walk(d: *const Document, root: NodeId) Walker {
        return .{ .d = d, .root = root, .cur = root };
    }
};

test "dom: a valid custom element name takes any code point but NUL, whitespace, / and > after its letter" {
    // WPT custom-elements/registries/valid-custom-element-names.html
    // (whatwg/html#7991 widened the names from PCENChar).
    try std.testing.expect(validCustomName("a-\x01"));
    try std.testing.expect(validCustomName("a\x02-element"));
    try std.testing.expect(validCustomName("a-$"));
    try std.testing.expect(validCustomName("annotation-xml-custom"));
    try std.testing.expect(validCustomName("a-\u{1F171}"));
    try std.testing.expect(!validCustomName("a- "));
    try std.testing.expect(!validCustomName("a-/"));
    try std.testing.expect(!validCustomName("a->"));
    try std.testing.expect(!validCustomName("a-\x00"));
    try std.testing.expect(!validCustomName("a-B"));
    try std.testing.expect(!validCustomName("1-a"));
    try std.testing.expect(!validCustomName("font-face"));
}

test "dom: the flat tree puts a host's children in its slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    const host = try d.createElement(.html, "x-card");
    d.appendChild(document_id, host);
    const t = try d.createText("hi");
    d.appendChild(host, t);
    const titled = try d.createElement(.html, "b");
    try d.setAttr(titled, "slot", "title");
    d.appendChild(host, titled);
    const lost = try d.createElement(.html, "i");
    try d.setAttr(lost, "slot", "nowhere");
    d.appendChild(host, lost);
    // Before a shadow root, the flat tree is the node tree.
    try std.testing.expectEqual(t, d.flatFirst(host).?);
    const root = try d.attachShadow(host, false);
    const head = try d.createElement(.html, "slot");
    try d.setAttr(head, "name", "title");
    d.appendChild(root, head);
    const body = try d.createElement(.html, "slot");
    d.appendChild(root, body);
    const fallback = try d.createText("none");
    d.appendChild(body, fallback);
    const empty = try d.createElement(.html, "slot");
    try d.setAttr(empty, "name", "empty");
    d.appendChild(root, empty);
    const kept = try d.createText("fallback");
    d.appendChild(empty, kept);
    try std.testing.expectEqual(head, d.flatFirst(host).?);
    try std.testing.expectEqual(host, d.flatParent(head).?);
    try std.testing.expectEqual(titled, d.flatFirst(head).?);
    try std.testing.expectEqual(head, d.assignedSlot(titled).?);
    // The text goes to the unnamed slot, its fallback stays out.
    try std.testing.expectEqual(t, d.flatFirst(body).?);
    try std.testing.expect(d.flatNext(t) == null);
    try std.testing.expect(d.flatParent(lost) == null);
    try std.testing.expectEqual(kept, d.flatFirst(empty).?);
    try std.testing.expect(d.isConnected(kept));
    // A change of `slot` moves it.
    try d.setAttr(lost, "slot", "empty");
    try std.testing.expectEqual(lost, d.flatFirst(empty).?);
    var names: [16][]const u8 = undefined;
    var n: usize = 0;
    var w = d.flatWalk(document_id);
    while (w.next()) |id| : (n += 1) names[n] = d.get(id).name;
    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqualStrings("x-card", names[0]);
    try std.testing.expectEqualStrings("slot", names[1]);
    try std.testing.expectEqualStrings("b", names[2]);
    try std.testing.expectEqualStrings("i", names[5]);
    var sw = d.shadowWalk(document_id);
    var count: usize = 0;
    while (sw.next()) |_| count += 1;
    // document, host, root, 3 slots, 2 fallback texts, then the host's 3 children
    try std.testing.expectEqual(@as(usize, 11), count);
}

test "dom: links, detach, and a walk in document order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    const html = try d.createElement(.html, "html");
    d.appendChild(document_id, html);
    const body = try d.createElement(.html, "body");
    d.appendChild(html, body);
    const p1 = try d.createElement(.html, "p");
    const p2 = try d.createElement(.html, "p");
    d.appendChild(body, p1);
    d.appendChild(body, p2);
    const t = try d.createText("hi");
    d.appendChild(p1, t);
    try d.setAttr(p2, "id", "x");
    try std.testing.expectEqualStrings("x", d.getAttr(p2, "id").?);
    try std.testing.expectEqual(@as(usize, 2), d.childCount(body));
    const before = try d.createElement(.html, "b");
    d.insertBefore(body, before, p2);
    try std.testing.expectEqual(before, d.get(p2).prev.?);
    d.detach(p1);
    try std.testing.expectEqual(before, d.get(body).first_child.?);
    var w = d.walk(document_id);
    var names: [8][]const u8 = undefined;
    var n: usize = 0;
    while (w.next()) |id| : (n += 1) names[n] = d.get(id).name;
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("html", names[0]);
    try std.testing.expectEqualStrings("b", names[2]);
    try std.testing.expectEqualStrings("p", names[3]);
    try std.testing.expectEqualStrings("", try d.textContent(document_id, arena.allocator()));
    try std.testing.expectEqualStrings("hi", try d.textContent(p1, arena.allocator()));
}
